// Copyright 2026 Azahar Emulator Project
// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

#include <algorithm>
#include <array>
#include <cerrno>
#include <chrono>
#include <future>
#include <map>
#include <mutex>
#include <shared_mutex>
#include <string_view>
#include <unordered_map>
#include <utility>
#include <vector>
#include <fcntl.h>
#include <fmt/format.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#include "common/file_util.h"
#include "common/hash.h"
#include "common/logging/log.h"
#include "common/thread_worker.h"
#include "video_core/pica/regs_internal.h"
#include "video_core/pica/shader_setup.h"
#include "video_core/renderer_metal/mtl_pipeline_cache.h"
#include "video_core/renderer_metal/mtl_scheduler.h"

namespace Metal {

namespace {

namespace MSL = Pica::Shader::Generator::MSL;
namespace FS = std::filesystem;
using Pica::Shader::Generator::AttribLoadFlags;
using Pica::Shader::Generator::PicaFixedGSConfig;
using Pica::Shader::Generator::PicaVSConfig;
using Clock = std::chrono::steady_clock;
using namespace std::chrono_literals;

bool StopRequested(const std::atomic_bool* stop) {
    return stop && stop->load();
}

constexpr bool IsAppleMSeries(std::string_view name) {
    constexpr std::string_view prefix = "Apple M";
    return name.starts_with(prefix) && name.size() > prefix.size() &&
           name[prefix.size()] >= '0' && name[prefix.size()] <= '9';
}

std::string ProfileName(const PipelineDeviceProfile& profile) {
    return fmt::format("metal4/{}{}{}{}", profile.raster_order_groups,
                       profile.fragment_barycentrics, profile.mesh_shaders,
                       profile.texture_atomics);
}

FS::path WarmupMarkerPath(const FS::path& directory, const ShaderCacheIdentity& identity) {
    const auto scope =
        fmt::format("{}\n{}\n{}\n{}\n{}", identity.content_id, identity.source_version,
                    identity.device_architecture, identity.system_build, identity.profile);
    return directory / "warmup" /
           fmt::format("{:016x}-{:016x}.flag", identity.title_id,
                       Common::ComputeHash64(scope.data(), scope.size()));
}

/// An abandoned warmup leaves a byte on disk. An active process holds the advisory lease, so
/// another process using the same title can take the cold route without mistaking it for a crash.
class WarmupMarker {
public:
    WarmupMarker(const FS::path& file, bool read_only) {
        if (!read_only) {
            std::error_code error;
            FS::create_directories(file.parent_path(), error);
            if (error) {
                return;
            }
        }
        fd = open(file.c_str(), O_NOFOLLOW | O_CLOEXEC | (read_only ? O_RDONLY : O_RDWR | O_CREAT),
                  0600);
        if (fd < 0) {
            return;
        }
        const int mode = read_only ? LOCK_SH : LOCK_EX;
        if (flock(fd, mode | LOCK_NB) != 0) {
            close(std::exchange(fd, -1));
            return;
        }
        struct stat metadata{};
        if (fstat(fd, &metadata) != 0 || !S_ISREG(metadata.st_mode)) {
            close(std::exchange(fd, -1));
            return;
        }
        interrupted = metadata.st_size != 0;
        if (!read_only) {
            const char pending = 1;
            if (pwrite(fd, &pending, 1, 0) != 1 || fsync(fd) != 0) {
                close(std::exchange(fd, -1));
                return;
            }
            clear_on_release = true;
        }
    }

    ~WarmupMarker() {
        if (fd >= 0) {
            if (clear_on_release && (ftruncate(fd, 0) != 0 || fsync(fd) != 0)) {
                LOG_WARNING(Render, "Unable to clear Metal pipeline warmup marker");
            }
            close(fd);
        }
    }

    WarmupMarker(const WarmupMarker&) = delete;
    WarmupMarker& operator=(const WarmupMarker&) = delete;

    bool Acquired() const {
        return fd >= 0;
    }

    bool WasInterrupted() const {
        return interrupted;
    }

private:
    int fd{-1};
    bool interrupted{};
    bool clear_on_release{};
};

PipelineFunction Function(std::string code, std::string_view name, std::string_view entry) {
    return {ShaderSource{std::move(code), std::string(name), {}, {}}, std::string(entry)};
}

/// Structural key for memoizing shader selection. It captures the shader configurations rather
/// than every PICA register, since uniforms and other draw registers change without changing the
/// generated shader. Generating MSL is several orders of magnitude more expensive than comparing
/// these configurations, and Select is called for every draw.
struct PipelineSelectionKey {
    PicaVSConfig vertex;
    std::optional<Pica::Shader::FSConfig> fragment;
    std::optional<PicaFixedGSConfig> fixed_geometry;
    u32 user{};
    GraphicsPipelineKey fixed_state;
    VideoCore::PixelFormat guest_color{};
    bool mesh_order_equivalent{};
    bool has_vertex_setup{};
    bool force_vertex_expansion{};
    bool native_fan_indices{};

    bool operator==(const PipelineSelectionKey&) const = default;
};

template <typename T>
void CombineSelectionHash(u64& hash, const T& value) {
    hash = Common::HashCombine(hash, static_cast<u64>(value));
}

void HashVertexLayout(u64& hash, const PipelineVertexLayout& layout) {
    for (const auto& binding : layout.bindings) {
        CombineSelectionHash(hash, binding.buffer_index);
        CombineSelectionHash(hash, binding.stride);
        CombineSelectionHash(hash, binding.step_rate);
        CombineSelectionHash(hash, binding.step);
    }
    for (const auto& attribute : layout.attributes) {
        CombineSelectionHash(hash, attribute.location);
        CombineSelectionHash(hash, attribute.buffer_index);
        CombineSelectionHash(hash, attribute.offset);
        CombineSelectionHash(hash, attribute.format);
        CombineSelectionHash(hash, attribute.guest_format);
        CombineSelectionHash(hash, attribute.components);
        CombineSelectionHash(hash, attribute.convert_integer_to_float);
    }
}

void HashFixedState(u64& hash, const GraphicsPipelineKey& key) {
    CombineSelectionHash(hash, key.route);
    CombineSelectionHash(hash, key.attachments.color);
    CombineSelectionHash(hash, key.attachments.depth);
    CombineSelectionHash(hash, key.attachments.stencil);
    CombineSelectionHash(hash, key.attachments.samples);
    CombineSelectionHash(hash, key.raster.guest_topology);
    CombineSelectionHash(hash, key.raster.cull_mode);
    CombineSelectionHash(hash, key.raster.primitive);
    CombineSelectionHash(hash, key.raster.index_type);
    CombineSelectionHash(hash, key.raster.flip_viewport);
    CombineSelectionHash(hash, key.raster.rasterization_enabled);
    const auto hash_blend = [&](const PipelineBlendChannel& channel) {
        CombineSelectionHash(hash, channel.source);
        CombineSelectionHash(hash, channel.destination);
        CombineSelectionHash(hash, channel.equation);
        CombineSelectionHash(hash, channel.shader_emulation);
    };
    hash_blend(key.blend.rgb);
    hash_blend(key.blend.alpha);
    CombineSelectionHash(hash, key.blend.logic_op);
    CombineSelectionHash(hash, key.blend.write_mask);
    CombineSelectionHash(hash, key.blend.enabled);
    CombineSelectionHash(hash, key.depth_stencil.depth_compare);
    CombineSelectionHash(hash, key.depth_stencil.stencil_compare);
    CombineSelectionHash(hash, key.depth_stencil.stencil_fail);
    CombineSelectionHash(hash, key.depth_stencil.stencil_pass);
    CombineSelectionHash(hash, key.depth_stencil.stencil_depth_fail);
    CombineSelectionHash(hash, key.depth_stencil.stencil_read_mask);
    CombineSelectionHash(hash, key.depth_stencil.stencil_write_mask);
    CombineSelectionHash(hash, key.depth_stencil.depth_test);
    CombineSelectionHash(hash, key.depth_stencil.depth_write);
    CombineSelectionHash(hash, key.depth_stencil.stencil_test);
    CombineSelectionHash(hash, key.fragment.feedback);
    CombineSelectionHash(hash, key.fragment.shadow);
    CombineSelectionHash(hash, key.fragment.barycentrics);
    CombineSelectionHash(hash, key.fragment.writes_color);
    CombineSelectionHash(hash, key.fragment.writes_depth);
    CombineSelectionHash(hash, key.mesh.object_threads);
    CombineSelectionHash(hash, key.mesh.mesh_threads);
    CombineSelectionHash(hash, key.mesh.max_mesh_threadgroups);
    CombineSelectionHash(hash, key.mesh.payload_bytes);
    HashVertexLayout(hash, key.vertex_layout);
}

u64 SelectionHash(const PipelineSelectionKey& key) {
    u64 hash = key.vertex.Hash();
    hash = Common::HashCombine(hash, key.fragment ? key.fragment->Hash() : 0);
    hash = Common::HashCombine(hash, key.fixed_geometry ? key.fixed_geometry->Hash() : 0);
    CombineSelectionHash(hash, key.user);
    CombineSelectionHash(hash, key.guest_color);
    CombineSelectionHash(hash, key.mesh_order_equivalent);
    CombineSelectionHash(hash, key.has_vertex_setup);
    CombineSelectionHash(hash, key.force_vertex_expansion);
    CombineSelectionHash(hash, key.native_fan_indices);
    HashFixedState(hash, key.fixed_state);
    return hash;
}

std::optional<PipelineSelectionKey> MakeSelectionKey(const PipelineShaderRequest& request) {
    // Programmed geometry selection needs the full invocation state; those draws are uncommon and
    // stay on the uncached path. Keep invalid geometry requests uncached so validation still runs.
    if (request.geometry_setup || request.geometry_config.has_value()) {
        return std::nullopt;
    }
    PipelineSelectionKey key;
    key.fragment = Pica::Shader::FSConfig{request.regs};
    key.fixed_geometry = PicaFixedGSConfig{request.regs};
    if (request.vertex_setup) {
        key.vertex = PicaVSConfig{request.regs, *request.vertex_setup};
        key.has_vertex_setup = true;
    }
    key.user = request.user.raw;
    key.fixed_state = request.fixed_state;
    key.fixed_state.shaders = {};
    key.guest_color = request.guest_color;
    key.mesh_order_equivalent =
        request.order_independent ||
        MSL::PrimitiveCount(key.fixed_state.raster.guest_topology, request.vertex_count) <= 1;
    key.force_vertex_expansion = request.force_vertex_expansion;
    key.native_fan_indices = request.native_fan_indices;
    return key;
}

/// Inputs that actually influence generated MSL. Per-draw depth, cull, flip, blend and attachment
/// state are copied into the pipeline key after selection, so they must not regenerate shaders.
struct PipelineGenerationKey {
    PicaVSConfig vertex;
    std::optional<Pica::Shader::FSConfig> fragment;
    std::optional<PicaFixedGSConfig> fixed_geometry;
    u32 user{};
    VideoCore::PixelFormat guest_color{};
    u32 samples{};
    Pica::PipelineRegs::TriangleTopology guest_topology{Pica::PipelineRegs::TriangleTopology::List};
    PipelineIndexType index_type{PipelineIndexType::None};
    PipelineVertexLayout vertex_layout;
    bool mesh_order_equivalent{};
    bool has_vertex_setup{};
    bool force_vertex_expansion{};
    bool native_fan_indices{};

    bool operator==(const PipelineGenerationKey&) const = default;
};

PipelineGenerationKey MakeGenerationKey(const PipelineSelectionKey& key) {
    PipelineGenerationKey generation;
    generation.vertex = key.vertex;
    generation.fragment = key.fragment;
    generation.fixed_geometry = key.fixed_geometry;
    generation.user = key.user;
    generation.guest_color = key.guest_color;
    generation.samples = key.fixed_state.attachments.samples;
    generation.guest_topology = key.fixed_state.raster.guest_topology;
    generation.index_type = key.fixed_state.raster.index_type;
    generation.vertex_layout = key.fixed_state.vertex_layout;
    generation.mesh_order_equivalent = key.mesh_order_equivalent;
    generation.has_vertex_setup = key.has_vertex_setup;
    generation.force_vertex_expansion = key.force_vertex_expansion;
    generation.native_fan_indices = key.native_fan_indices;
    return generation;
}

u64 SelectionGenerationHash(const PipelineGenerationKey& key) {
    u64 hash = key.vertex.Hash();
    hash = Common::HashCombine(hash, key.fragment ? key.fragment->Hash() : 0);
    hash = Common::HashCombine(hash, key.fixed_geometry ? key.fixed_geometry->Hash() : 0);
    CombineSelectionHash(hash, key.user);
    CombineSelectionHash(hash, key.guest_color);
    CombineSelectionHash(hash, key.samples);
    CombineSelectionHash(hash, key.guest_topology);
    CombineSelectionHash(hash, key.index_type);
    HashVertexLayout(hash, key.vertex_layout);
    CombineSelectionHash(hash, key.mesh_order_equivalent);
    CombineSelectionHash(hash, key.has_vertex_setup);
    CombineSelectionHash(hash, key.force_vertex_expansion);
    CombineSelectionHash(hash, key.native_fan_indices);
    return hash;
}

struct PipelineSelectionEntry {
    PipelineSelectionKey key;
    std::shared_ptr<const PipelineSelection> selection;
};

struct PipelineGenerationEntry {
    PipelineGenerationKey key;
    std::shared_ptr<const PipelineSelection> selection;
};

PipelineSelection MergeSelection(const PipelineSelection& cached,
                                 const PipelineShaderRequest& request) {
    PipelineSelection result = cached;
    const auto& state = request.fixed_state;
    result.key.attachments = state.attachments;
    result.key.blend = state.blend;
    result.key.blend.rgb.shader_emulation = cached.key.blend.rgb.shader_emulation;
    result.key.blend.alpha.shader_emulation = cached.key.blend.alpha.shader_emulation;
    result.key.depth_stencil = state.depth_stencil;
    result.key.raster.cull_mode = state.raster.cull_mode;
    result.key.raster.flip_viewport = state.raster.flip_viewport;
    result.key.raster.rasterization_enabled = state.raster.rasterization_enabled;
    result.build_cache = std::make_shared<PipelineSelection::BuildCache>();
    return result;
}

std::string DecompileFailure(std::string_view stage, const MSL::DecompiledProgram& program) {
    if (program.diagnostics.empty()) {
        return fmt::format("PICA {} generation produced no MSL", stage);
    }
    const auto& first = program.diagnostics.front();
    return fmt::format("PICA {} decompile issue {} at instruction {:x} ({:08x})", stage,
                       static_cast<unsigned>(first.issue), first.offset, first.instruction);
}

bool CopyVertexAttributes(const PipelineVertexLayout& layout, PicaVSConfig& config,
                          MSL::VertexProfile& profile) {
    profile.load_flags.fill(AttribLoadFlags::Float);
    auto& state = config.state;
    if (layout.attributes.size() > state.input_vertex_attributes.size()) {
        return false;
    }
    state.used_input_vertex_attributes = static_cast<u8>(layout.attributes.size());
    for (std::size_t i = 0; i < layout.attributes.size(); ++i) {
        const auto& attribute = layout.attributes[i];
        if (attribute.location >= profile.load_flags.size() || attribute.components == 0 ||
            attribute.components > 4 || attribute.format == MTLVertexFormatInvalid) {
            return false;
        }
        state.input_vertex_attributes[i] = {static_cast<u8>(attribute.location),
                                            static_cast<u8>(attribute.guest_format),
                                            attribute.components};
        if (!attribute.convert_integer_to_float) {
            continue;
        }
        using enum Pica::PipelineRegs::VertexAttributeFormat;
        switch (attribute.guest_format) {
        case BYTE:
        case SHORT:
            profile.load_flags[attribute.location] = AttribLoadFlags::Sint;
            break;
        case UBYTE:
            profile.load_flags[attribute.location] = AttribLoadFlags::Uint;
            break;
        default:
            return false;
        }
    }
    return true;
}

id<MTL4PipelineDataSetSerializer> MakeSerializer(const DeviceContext& context, bool enabled) {
    if (!enabled) {
        return nil;
    }
    auto descriptor = [MTL4PipelineDataSetSerializerDescriptor new];
    descriptor.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
    return [context.GetDevice() newPipelineDataSetSerializerWithDescriptor:descriptor];
}

class TitleCache {
public:
    struct Compilers {
        Compilers(DeviceContext& context, const PipelineCacheOptions& options,
                  id<MTL4PipelineDataSetSerializer> serializer)
            : shaders(context, options.async_shaders ? options.shader_workers : 0, serializer),
              pipelines(context, shaders, options.async_shaders ? options.pipeline_workers : 0,
                        options.max_pipeline_jobs) {}

        void Close() {
            pipelines.Close();
            shaders.Close();
        }

        ShaderCompiler shaders;
        PipelineCompiler pipelines;
    };

    struct Slot {
        std::promise<PipelineBuild> promise;
        std::shared_future<PipelineBuild> future{promise.get_future().share()};
        std::atomic_bool stored{};
    };

    TitleCache(DeviceContext& context, const PipelineCacheOptions& options,
               ShaderCacheIdentity identity, PipelineTitle title)
        : title(std::move(title)), context(context), options(options),
          disk(options.directory, std::move(identity), options.disk_cache),
          serializer(MakeSerializer(context, disk.IsEnabled())),
          main(context, options, serializer),
          requests(options.async_shaders ? std::min(options.pipeline_workers,
                                                    options.max_pipeline_jobs) : 0,
                   "Metaliris draw requests") {}

    std::shared_future<PipelineBuild> Request(const GraphicsPipelineKey& key) {
        if (!requests.NumWorkers()) {
            return {};
        }
        std::lock_guard lock(admission);
        if (retired) {
            return {};
        }
        const auto lease = context.AcquireWork();
        {
            std::lock_guard lookup(mutex);
            if (device_generation == lease.Generation()) {
                if (const auto it = memory.find(key); it != memory.end()) {
                    return it->second->future;
                }
            }
        }
        if (pending_requests >= options.max_pipeline_jobs) {
            return {};
        }
        // Require owns deduplication, archive capture and disk writes. Only immutable
        // pipeline state crosses threads, never guest registers or framebuffer resources.
        std::packaged_task<PipelineBuild()> task([this, key, lease] {
            if (context.GetLeaseStatus(lease) != WorkLeaseStatus::Valid) {
                return PipelineBuild{};
            }
            return Require(key, true, nullptr);
        });
        auto future = task.get_future().share();
        ++pending_requests;
        try {
            requests.QueueWork([this, task = std::move(task)]() mutable {
                task();
                --pending_requests;
            });
        } catch (...) {
            --pending_requests;
            throw;
        }
        return future;
    }

    PipelineBuild Require(const GraphicsPipelineKey& key, bool cacheable,
                          const std::atomic_bool* stop, bool from_disk = false) {
        @autoreleasepool {
            std::shared_lock active(gate);
            if (Canceled(stop)) {
                return {};
            }
            const auto work = context.AcquireWork();
            const u64 generation = work.Generation();
            std::shared_ptr<Slot> slot;
            bool leader;
            {
                std::lock_guard lock(mutex);
                if (device_generation != generation) {
                    memory.clear();
                    device_generation = generation;
                }
                auto [it, inserted] = memory.try_emplace(key);
                if (inserted) {
                    try {
                        it->second = std::make_shared<Slot>();
                    } catch (...) {
                        memory.erase(it);
                        throw;
                    }
                }
                slot = it->second;
                if (from_disk) {
                    // Warmup already validated this recipe. Recompressing it can fill
                    // the writer queue and force disk writes on the calling thread.
                    slot->stored = true;
                }
                leader = inserted;
            }

            if (leader) {
                try {
                    PipelineBuild result;
                    auto& compiler = SelectCompilers(cacheable);
                    const auto lookup = cacheable ? CurrentArchives() : nil;
                    if (!Canceled(stop)) {
                        if (options.async_shaders) {
                            const auto job = compiler.pipelines.Queue(key, lookup);
                            while (!Canceled(stop)) {
                                auto resolved = job.WaitUntil(Clock::now() + 20ms);
                                if (!resolved) {
                                    continue;
                                }
                                if (resolved->GetStatus(context) ==
                                    PipelineBuildStatus::QueueFull) {
                                    result = compiler.pipelines.Build(key, lookup);
                                } else {
                                    result = std::move(*resolved);
                                }
                                break;
                            }
                        } else {
                            result = compiler.pipelines.Build(key, lookup);
                        }
                    }
                    if (Canceled(stop) || context.GetLeaseStatus(work) != WorkLeaseStatus::Valid) {
                        result = PipelineBuild{};
                    }
                    if (result.GetStatus(context) != PipelineBuildStatus::Success) {
                        EraseSlot(key, slot);
                    } else if (cacheable && serializer && result.Captured()) {
                        archive_dirty = true;
                    }
                    slot->promise.set_value(std::move(result));
                } catch (...) {
                    EraseSlot(key, slot);
                    slot->promise.set_exception(std::current_exception());
                }
            }

            while (!Canceled(stop)) {
                if (slot->future.wait_for(20ms) != std::future_status::ready) {
                    continue;
                }
                const auto result = slot->future.get();
                if (context.GetLeaseStatus(work) != WorkLeaseStatus::Valid) {
                    return {};
                }
                if (cacheable && disk.IsEnabled() &&
                    result.GetStatus(context) == PipelineBuildStatus::Success &&
                    !slot->stored.exchange(true)) {
                    QueueStore(key, slot);
                }
                return result;
            }
            return {};
        }
    }

    PipelineWarmup Warmup(const std::atomic_bool& stop,
                          const VideoCore::DiskResourceLoadCallback& callback) {
        PipelineWarmup result;
        if (!disk.IsEnabled()) {
            result.disk_status = ShaderCacheReadStatus::Disabled;
            return result;
        }
        if (Canceled(&stop)) {
            result.canceled = true;
            result.disk_status = ShaderCacheReadStatus::Canceled;
            return result;
        }

        WarmupMarker marker(WarmupMarkerPath(options.directory, disk.Identity()), false);
        if (!marker.Acquired() || marker.WasInterrupted()) {
            result.previous_load_interrupted = marker.WasInterrupted();
            result.disk_status = marker.Acquired() ? ShaderCacheReadStatus::Recovered
                                                   : ShaderCacheReadStatus::IOError;
            return result;
        }

        auto loaded_archives = disk.LoadArchives(context, stop);
        {
            std::lock_guard lock(mutex);
            archives = loaded_archives.archives;
        }
        const auto contents = disk.Load(stop, callback);
        result.disk_status = contents.status;
        if (loaded_archives.status == ShaderCacheReadStatus::Recovered &&
            (contents.status == ShaderCacheReadStatus::Missing ||
             contents.status == ShaderCacheReadStatus::Ready)) {
            result.disk_status = ShaderCacheReadStatus::Recovered;
        }
        const auto count = contents.records.size();
        if (callback && !Canceled(&stop) && count != 0) {
            callback(VideoCore::LoadCallbackStage::Build, 0, count, "Metal shaders and pipelines");
        }

        const auto build = [&](const ShaderCacheRecord& entry) {
            @autoreleasepool {
                if (const auto* pipeline = std::get_if<GraphicsPipelineKey>(&entry)) {
                    return Require(*pipeline, true, &stop, true).GetStatus(context) ==
                           PipelineBuildStatus::Success;
                }
                return Preload(std::get<CachedShaderFunction>(entry), stop);
            }
        };
        const auto concurrency =
            std::min({count, options.pipeline_workers, options.max_pipeline_jobs});
        std::optional<Common::ThreadWorker> warmup_workers;
        std::vector<std::future<bool>> pending;
        const auto enqueue = [&](std::size_t index) {
            std::packaged_task<bool()> task([&, index] { return build(contents.records[index]); });
            auto future = task.get_future();
            warmup_workers->QueueWork([task = std::move(task)]() mutable { task(); });
            return future;
        };
        if (options.async_shaders && concurrency > 1 && !Canceled(&stop)) {
            // Keep only as many recipes in flight as the existing pipeline compiler can run.
            // Results are processed in record order on the caller, including progress callbacks.
            pending.reserve(concurrency);
            warmup_workers.emplace(concurrency, "Metaliris cache warmup");
            for (std::size_t i = 0; i < concurrency; ++i) {
                pending.emplace_back(enqueue(i));
            }
        }

        for (std::size_t i = 0; i < count; ++i) {
            if (Canceled(&stop)) {
                break;
            }
            const auto& entry = contents.records[i];
            const bool success = pending.empty() ? build(entry) : pending[i % pending.size()].get();
            if (Canceled(&stop)) {
                break;
            }
            ++result.completed;
            if (!success) {
                ++result.failed;
                const auto removed = disk.Remove(entry);
                if (removed == ShaderCacheWriteStatus::IOError) {
                    LOG_WARNING(Render, "Unable to discard invalid Metal cache record");
                }
            }
            if (callback) {
                callback(VideoCore::LoadCallbackStage::Build, result.completed, count,
                         "Metal shaders and pipelines");
            }
            if (!pending.empty() && pending.size() < count - i && !Canceled(&stop)) {
                pending[i % pending.size()] = enqueue(i + pending.size());
            }
        }
        result.canceled = Canceled(&stop) || contents.status == ShaderCacheReadStatus::Canceled;
        if (result.canceled) {
            result.disk_status = ShaderCacheReadStatus::Canceled;
        }
        return result;
    }

    ShaderCacheWriteStatus Save(bool retiring) {
        if (retiring) {
            retired = true;
            main.Close();
            std::lock_guard lock(mutex);
            if (transient) {
                transient->Close();
            }
        }

        // Submitted requests enter Require under a shared gate, so drain them first.
        std::lock_guard lock(admission);
        requests.WaitForRequests();
        std::unique_lock active(gate);
        main.pipelines.WaitForIdle();
        if (transient) {
            transient->pipelines.WaitForIdle();
        }
        writer.WaitForRequests();
        if (!disk.IsEnabled()) {
            return ShaderCacheWriteStatus::Disabled;
        }
        if (!serializer || !archive_dirty.load()) {
            return ShaderCacheWriteStatus::Missing;
        }
        const auto status = disk.CommitArchive(context, serializer);
        if (status == ShaderCacheWriteStatus::Saved) {
            archive_dirty = false;
        }
        return status;
    }

    const PipelineTitle title;
    /// Written only while the owning cache holds its title-transition mutex.
    bool warmup_finished{};

private:
    bool Canceled(const std::atomic_bool* stop) const {
        return retired.load() || StopRequested(stop);
    }

    Compilers& SelectCompilers(bool cacheable) {
        if (cacheable || !serializer) {
            return main;
        }
        std::lock_guard lock(mutex);
        if (!transient) {
            transient = std::make_unique<Compilers>(context, options, nil);
            if (retired) {
                transient->Close();
            }
        }
        return *transient;
    }

    NSArray<id<MTL4Archive>>* CurrentArchives() {
        std::lock_guard lock(mutex);
        return archives;
    }

    void EraseSlot(const GraphicsPipelineKey& key, const std::shared_ptr<Slot>& slot) {
        std::lock_guard lock(mutex);
        const auto it = memory.find(key);
        if (it != memory.end() && it->second == slot) {
            memory.erase(it);
        }
    }

    void QueueStore(const GraphicsPipelineKey& key, const std::shared_ptr<Slot>& slot) {
        if (pending_writes.fetch_add(1) >= 32) {
            WriteRecipe(key, *slot);
            return;
        }
        try {
            writer.QueueWork([this, key, slot] { WriteRecipe(key, *slot); });
        } catch (...) {
            pending_writes.fetch_sub(1);
            slot->stored = false;
            LOG_WARNING(Render, "Unable to queue Metal pipeline cache write");
        }
    }

    void WriteRecipe(const GraphicsPipelineKey& key, Slot& slot) noexcept {
        try {
            const auto result = disk.Store(key);
            if (result != ShaderCacheWriteStatus::Saved &&
                result != ShaderCacheWriteStatus::Duplicate) {
                slot.stored = false;
                LOG_WARNING(Render, "Unable to persist Metal pipeline cache record");
            }
        } catch (...) {
            slot.stored = false;
        }
        pending_writes.fetch_sub(1);
    }

    bool Preload(const CachedShaderFunction& cached, const std::atomic_bool& stop) {
        std::shared_lock active(gate);
        if (Canceled(&stop)) {
            return false;
        }
        const auto& function = cached.function;
        ShaderLibrary library;
        if (const auto* source = std::get_if<ShaderSource>(&function.artifact)) {
            library = main.shaders.CompileLibrary(*source);
        } else {
            library = main.shaders.LoadLibrary(std::get<std::vector<u8>>(function.artifact), "");
        }
        auto native = library.GetLibrary(context);
        if (!native) {
            return false;
        }
        const auto name = [[NSString alloc] initWithBytes:function.entry.data()
                                                   length:function.entry.size()
                                                 encoding:NSUTF8StringEncoding];
        return [native.functionNames containsObject:name];
    }

    DeviceContext& context;
    const PipelineCacheOptions& options;
    ShaderDiskCache disk;
    const id<MTL4PipelineDataSetSerializer> serializer;
    Compilers main;
    std::unique_ptr<Compilers> transient;
    std::shared_mutex gate;
    std::mutex mutex;
    std::atomic_bool retired{};
    std::atomic_bool archive_dirty{};
    std::atomic_size_t pending_writes{};
    u64 device_generation{};
    NSArray<id<MTL4Archive>>* archives = nil;
    std::map<GraphicsPipelineKey, std::shared_ptr<Slot>> memory;
    Common::ThreadWorker writer{1, "Metaliris shader cache writer"};
    std::mutex admission;
    std::atomic_size_t pending_requests{};
    Common::ThreadWorker requests;
};

} // Anonymous namespace

struct PipelineCache::State {
    State(DeviceContext& context, PipelineDeviceProfile profile, PipelineCacheOptions options)
        : context(context), profile(profile), options(std::move(options)),
          profile_name(ProfileName(profile)) {}

    std::shared_ptr<TitleCache> NewTitle(PipelineTitle title) {
        auto identity =
            MakeShaderCacheIdentity(context, title.program_id, title.content_id, profile_name);
        return std::make_shared<TitleCache>(context, options, std::move(identity),
                                            std::move(title));
    }

    std::shared_ptr<TitleCache> Current(bool create) {
        std::lock_guard lock(mutex);
        if (!closed && !current && create) {
            current = NewTitle({});
        }
        return current;
    }

    DeviceContext& context;
    const PipelineDeviceProfile profile;
    const PipelineCacheOptions options;
    const std::string profile_name;
    std::mutex transition;
    std::mutex mutex;
    mutable std::mutex selection_mutex;
    mutable std::unordered_map<u64, std::vector<PipelineSelectionEntry>> selections;
    mutable std::size_t selection_entries{};
    mutable std::unordered_map<u64, std::vector<PipelineGenerationEntry>> generations;
    mutable std::size_t generation_entries{};
    std::shared_ptr<TitleCache> current;
    bool closed{};
};

PipelineDeviceProfile PipelineDeviceProfile::Detect(const DeviceContext& context) {
    const auto device = context.GetDevice();
    const bool apple_metal4 =
        [device supportsFamily:MTLGPUFamilyMetal4] && [device supportsFamily:MTLGPUFamilyApple7];
    // Fragment vertex_value reads were unstable on M1 and M4. Correct quaternion signs
    // before interpolation across the M series, including Pro, Max and Ultra variants.
    const bool use_geometry_correction = IsAppleMSeries(device.name.UTF8String);
    if (use_geometry_correction) {
        LOG_INFO(Render, "Using native geometry for quaternion correction on {}",
                 device.name.UTF8String);
    }
    return {.raster_order_groups = static_cast<bool>(device.areRasterOrderGroupsSupported),
            .fragment_barycentrics =
                device.supportsShaderBarycentricCoordinates && !use_geometry_correction,
            .mesh_shaders = apple_metal4,
            .texture_atomics =
                apple_metal4 && device.readWriteTextureSupport != MTLReadWriteTextureTierNone};
}

PipelineCache::PipelineCache(DeviceContext& context, PipelineDeviceProfile profile,
                             PipelineCacheOptions options)
    : state(std::make_unique<State>(context, profile, std::move(options))) {}

PipelineCache::~PipelineCache() {
    Close();
}

std::shared_ptr<const PipelineSelection> PipelineCache::Select(
    const PipelineShaderRequest& request) const {
    const auto& profile = state->profile;
    namespace M = Pica::Shader::Generator::MSL;
    using enum PipelineSelectionStatus;

    auto selection_key = MakeSelectionKey(request);
    std::optional<PipelineGenerationKey> generation_key;
    std::optional<u64> selection_hash;
    if (selection_key) {
        selection_hash = SelectionHash(*selection_key);
        std::lock_guard lock(state->selection_mutex);
        if (const auto it = state->selections.find(*selection_hash);
            it != state->selections.end()) {
            for (const auto& entry : it->second) {
                if (entry.key == *selection_key) {
                    return entry.selection;
                }
            }
        }
        generation_key = MakeGenerationKey(*selection_key);
        const u64 generation_hash = SelectionGenerationHash(*generation_key);
        if (const auto it = state->generations.find(generation_hash);
            it != state->generations.end()) {
            for (const auto& entry : it->second) {
                if (entry.key != *generation_key) {
                    continue;
                }
                auto merged = std::make_shared<const PipelineSelection>(
                    MergeSelection(*entry.selection, request));
                if (state->selection_entries >= 2048) {
                    state->selections.clear();
                    state->selection_entries = 0;
                    state->generations.clear();
                    state->generation_entries = 0;
                }
                state->selections[*selection_hash].push_back({std::move(*selection_key), merged});
                ++state->selection_entries;
                return merged;
            }
        }
    }

    auto result = std::make_shared<PipelineSelection>();
    auto& key = result->key;
    key = request.fixed_state;
    key.shaders = {};
    const bool use_geometry = request.geometry_setup != nullptr;
    if (use_geometry != request.geometry_config.has_value() ||
        (use_geometry && !request.vertex_setup)) {
        result->status = InvalidGeometryProgram;
        result->diagnostic = "Missing input program or invocation state for PICA geometry";
        return result;
    }

    M::FragmentShader fragment;
    try {
        fragment = M::GenerateFragmentShader(
            Pica::Shader::FSConfig{request.regs}, request.user,
            {request.guest_color, key.attachments.samples, profile.raster_order_groups,
             profile.fragment_barycentrics, profile.texture_atomics});
    } catch (const std::invalid_argument& error) {
        result->status = InvalidFragmentState;
        result->diagnostic = error.what();
        return result;
    }
    result->fragment = fragment.requirements;
    key.fragment = {result->fragment.feedback, result->fragment.shadow_storage,
                    result->fragment.fragment_barycentrics, result->fragment.writes_color,
                    result->fragment.writes_depth};
    key.blend.rgb.shader_emulation = result->fragment.emulated_rgb_blend;
    key.blend.alpha.shader_emulation = result->fragment.emulated_alpha_blend;
    key.shaders.fragment =
        Function(std::move(fragment.source), "Metaliris PICA fragment",
                 M::FragmentEntryPoints::Export(M::FragmentEntryPoints::Fragment));
    key.mesh = {};
    const bool lighting = !request.regs.lighting.disable;
    const bool correct_lighting = lighting && !profile.fragment_barycentrics;
    const bool native_fan_indices = request.native_fan_indices && !correct_lighting;
    const auto geometry =
        SelectPipelineGeometry(key.raster, profile, request.vertex_count, use_geometry, lighting,
                               fragment.requirements.feedback == M::FragmentFeedback::TextureCopy,
                               request.order_independent, request.force_vertex_expansion,
                               native_fan_indices);

    using enum M::GeometryPath;
    if (!request.vertex_setup) {
        key.route = PipelineRoute::Vertex;
        key.raster.guest_topology = Pica::PipelineRegs::TriangleTopology::List;
        key.raster.primitive = MTLPrimitiveTypeTriangle;
        key.raster.index_type = PipelineIndexType::None;
        key.shaders.vertex =
            Function(M::GenerateTrivialVertexShader(), "Metaliris interpreted vertex",
                     M::VertexEntryPoints::Export(M::VertexEntryPoints::Vertex));
    } else {
        PicaVSConfig config{request.regs, *request.vertex_setup};
        M::VertexProfile vertex_profile;
        if (geometry == Vertex &&
            !CopyVertexAttributes(key.vertex_layout, config, vertex_profile)) {
            result->diagnostic = "Invalid PICA vertex layout";
            return result;
        }
        auto vertex = M::GenerateVertexShader(*request.vertex_setup, config, vertex_profile);
        if (!vertex) {
            result->diagnostic = DecompileFailure("vertex", vertex);
            return result;
        }
        if (geometry == Vertex) {
            key.route = PipelineRoute::Vertex;
            key.raster.primitive =
                key.raster.guest_topology == Pica::PipelineRegs::TriangleTopology::Strip
                    ? MTLPrimitiveTypeTriangleStrip
                    : MTLPrimitiveTypeTriangle;
            key.shaders.vertex =
                Function(std::move(vertex.source), "Metaliris PICA vertex",
                         M::VertexEntryPoints::Export(M::VertexEntryPoints::Vertex));
        } else {
            key.vertex_layout = {};
            key.raster.index_type = PipelineIndexType::None;
            key.raster.primitive = MTLPrimitiveTypeTriangle;
            key.shaders.transform =
                Function(std::move(vertex.source), "Metaliris PICA vertex",
                         M::VertexEntryPoints::Export(M::VertexEntryPoints::TransformVertices));

            std::string program;
            if (use_geometry) {
                auto configuration = *request.geometry_config;
                configuration.correct_quaternions = correct_lighting;
                auto expanded =
                    M::GenerateProgrammableGeometryShader(*request.geometry_setup, configuration);
                if (!expanded) {
                    result->status = InvalidGeometryProgram;
                    result->diagnostic = DecompileFailure("geometry", expanded);
                    return result;
                }
                program = std::move(expanded.source);
            } else {
                result->indexed_expansion = geometry == Compute &&
                    request.fixed_state.raster.index_type != PipelineIndexType::None;
                const M::FixedGeometryConfig configuration{PicaFixedGSConfig{request.regs}.state,
                                                           key.raster.guest_topology, geometry,
                                                           correct_lighting,
                                                           result->indexed_expansion};
                program = M::GenerateFixedGeometryShader(configuration);
            }
            if (geometry == Mesh) {
                key.route = PipelineRoute::Mesh;
                key.mesh.payload_bytes = 3 * sizeof(M::ExpandedVertex);
                key.shaders.object =
                    Function(program, "Metaliris PICA mesh",
                             M::FixedGeometryEntryPoints::Export(M::FixedGeometryEntryPoints::Object));
                key.shaders.mesh = Function(
                    std::move(program), "Metaliris PICA mesh",
                    M::FixedGeometryEntryPoints::Export(M::FixedGeometryEntryPoints::Mesh));
            } else {
                key.route = PipelineRoute::ComputeExpansion;
                const auto entry =
                    use_geometry
                        ? M::ProgrammableGeometryEntryPoints::Export(
                              M::ProgrammableGeometryEntryPoints::Expand)
                        : M::FixedGeometryEntryPoints::Export(M::FixedGeometryEntryPoints::Expand);
                key.shaders.expand =
                    Function(std::move(program), "Metaliris PICA geometry", entry);
                key.shaders.vertex =
                    Function(M::GenerateExpandedVertexShader(), "Metaliris expanded vertex",
                             M::VertexEntryPoints::Export(M::VertexEntryPoints::ExpandedVertex));
            }
        }
    }
    result->cacheable = request.user.IsCacheable();
    result->build_cache = std::make_shared<PipelineSelection::BuildCache>();
    result->status = Ready;
    if (selection_key) {
        std::lock_guard lock(state->selection_mutex);
        if (state->selection_entries >= 2048) {
            state->selections.clear();
            state->selection_entries = 0;
            state->generations.clear();
            state->generation_entries = 0;
        }
        state->selections[*selection_hash].push_back({std::move(*selection_key), result});
        ++state->selection_entries;
        if (state->generation_entries >= 2048) {
            state->generations.clear();
            state->generation_entries = 0;
        }
        state->generations[SelectionGenerationHash(*generation_key)]
            .push_back({std::move(*generation_key), result});
        ++state->generation_entries;
    }
    return result;
}

PipelineBuild PipelineCache::Require(const GraphicsPipelineKey& key, bool cacheable,
                                     const std::atomic_bool* stop) {
    auto session = state->Current(false);
    if (!session) {
        std::lock_guard transition(state->transition);
        session = state->Current(true);
    }
    return session ? session->Require(key, cacheable, stop) : PipelineBuild{};
}

std::shared_future<PipelineBuild> PipelineCache::Request(const GraphicsPipelineKey& key) {
    auto session = state->Current(false);
    return session ? session->Request(key) : std::shared_future<PipelineBuild>{};
}

PipelineWarmup PipelineCache::SwitchTitle(PipelineTitle title, const std::atomic_bool& stop,
                                          const VideoCore::DiskResourceLoadCallback& callback) {
    @autoreleasepool {
        std::lock_guard transition(state->transition);
        auto current = state->Current(false);
        if (state->closed || stop) {
            return {.disk_status = ShaderCacheReadStatus::Canceled, .canceled = true};
        }
        auto next = current;
        if (current && current->title == title) {
            if (current->warmup_finished) {
                return {.disk_status = ShaderCacheReadStatus::Ready};
            }
        } else {
            next = state->NewTitle(std::move(title));
            if (current) {
                const auto saved = current->Save(true);
                if (saved == ShaderCacheWriteStatus::IOError) {
                    LOG_WARNING(Render, "Unable to save previous Metal title archive");
                }
            }
            std::lock_guard lock(state->mutex);
            state->current = next;
        }
        if (callback) {
            callback(VideoCore::LoadCallbackStage::Prepare, 0, 0, "");
        }
        {
            std::lock_guard lock(state->selection_mutex);
            state->selections.clear();
            state->selection_entries = 0;
            state->generations.clear();
            state->generation_entries = 0;
        }
        auto result = next->Warmup(stop, callback);
        next->warmup_finished =
            !result.canceled && result.disk_status != ShaderCacheReadStatus::IOError;
        if (callback && !result.canceled) {
            callback(VideoCore::LoadCallbackStage::Complete, 0, 0, "");
        }
        return result;
    }
}

PipelineTitle PipelineCache::CurrentTitle() const {
    auto session = state->Current(false);
    return session ? session->title : PipelineTitle{};
}

bool PipelineCache::PreviousLoadInterrupted(const PipelineTitle& title) const {
    if (!state->options.disk_cache || state->options.directory.empty() || !title.IsIdentified()) {
        return false;
    }
    const auto identity = MakeShaderCacheIdentity(state->context, title.program_id,
                                                  title.content_id, state->profile_name);
    if (!identity.IsValid()) {
        return false;
    }
    const WarmupMarker marker(WarmupMarkerPath(state->options.directory, identity), true);
    return marker.Acquired() && marker.WasInterrupted();
}

ShaderCacheWriteStatus PipelineCache::Save() {
    std::lock_guard transition(state->transition);
    auto session = state->Current(false);
    return session ? session->Save(false) : ShaderCacheWriteStatus::Missing;
}

void PipelineCache::Close() {
    std::lock_guard transition(state->transition);
    std::shared_ptr<TitleCache> session;
    {
        std::lock_guard lock(state->mutex);
        state->closed = true;
        session = std::move(state->current);
    }
    if (session && session->Save(true) == ShaderCacheWriteStatus::IOError) {
        LOG_WARNING(Render, "Unable to save Metal pipeline archive");
    }
}

void PipelineCache::Bind(EncodingContext& encoding, const DeviceContext& context,
                         id<MTL4RenderCommandEncoder> encoder, const PipelineBuild& pipeline,
                         const PipelineDrawState& draw,
                         std::span<const PipelineArguments> arguments) {
    if (!encoding.OwnsWork(context.AcquireWork())) {
        throw std::invalid_argument("Metal pipeline encoding context has a different work lease");
    }
    const auto states = pipeline.GetStates(context);
    if (!states || !states->render) {
        throw std::invalid_argument("Metal draw has no complete pipeline for the active title");
    }
    BindGraphicsPipeline(encoder, *states, draw);
    encoding.Retain(states->render);
    encoding.Retain(states->depth_stencil);
    for (const auto& binding : arguments) {
        binding.snapshot.BindRender(encoding, encoder, binding.stages);
    }
}

} // namespace Metal
