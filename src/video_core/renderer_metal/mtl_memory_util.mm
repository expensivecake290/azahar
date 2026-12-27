// Copyright 2026 Azahar Emulator Project
// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

#include <algorithm>
#include <cstdint>
#include <limits>
#include <map>
#include <mutex>
#include <new>
#include <optional>
#include <vector>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include "common/memory_detect.h"
#include "video_core/renderer_metal/mtl_memory_util.h"

namespace Metal {

struct MemoryBudget::State {
    explicit State(u64 limit) : usage{.physical_limit = limit} {}

    std::mutex mutex;
    MemoryUsage usage;
};

MemoryBudget::Reservation::Reservation(std::shared_ptr<State> state, MemoryPool pool, u64 logical,
                                       u64 physical)
    : state(std::move(state)), pool(pool), logical(logical), physical(physical) {}

MemoryBudget::Reservation::Reservation(Reservation&& other) noexcept
    : state(std::move(other.state)), pool(other.pool), logical(other.logical),
      physical(other.physical) {}

MemoryBudget::Reservation& MemoryBudget::Reservation::operator=(Reservation&& other) noexcept {
    if (this != &other) {
        Release();
        state = std::move(other.state);
        pool = other.pool;
        logical = other.logical;
        physical = other.physical;
    }
    return *this;
}

MemoryBudget::Reservation::~Reservation() {
    Release();
}

void MemoryBudget::Reservation::Release() noexcept {
    if (auto retained = std::move(state)) {
        std::scoped_lock lock(retained->mutex);
        retained->usage.logical_used[static_cast<std::size_t>(pool)] -= logical;
        retained->usage.physical_used -= physical;
    }
}

bool MemoryBudget::Reservation::AdjustPhysical(u64 size) {
    if (!state) {
        return false;
    }
    std::scoped_lock lock(state->mutex);
    auto& usage = state->usage;
    const u64 other_reservations = usage.physical_used - physical;
    if (size > usage.physical_limit - other_reservations) {
        return false;
    }
    usage.physical_used = other_reservations + size;
    physical = size;
    return true;
}

MemoryBudget::MemoryBudget(u64 physical_limit) : state(std::make_shared<State>(physical_limit)) {}

std::optional<MemoryBudget::Reservation> MemoryBudget::TryReserve(MemoryPool pool, u64 logical,
                                                                 u64 physical) const {
    const auto index = static_cast<std::size_t>(pool);
    if (index >= static_cast<std::size_t>(MemoryPool::Count) || logical == 0) {
        throw std::invalid_argument("Invalid Metal memory pool or reservation length");
    }
    std::scoped_lock lock(state->mutex);
    auto& usage = state->usage;
    if (logical > std::numeric_limits<u64>::max() - usage.logical_used[index] ||
        physical > usage.physical_limit - usage.physical_used) {
        return std::nullopt;
    }
    usage.logical_used[index] += logical;
    usage.physical_used += physical;
    return Reservation{state, pool, logical, physical};
}

MemoryUsage MemoryBudget::GetUsage() const {
    std::scoped_lock lock(state->mutex);
    return state->usage;
}

bool IsImportableHostRange(std::span<const std::byte> bytes) {
    const auto page_size = Common::GetPageSize();
    const auto address = reinterpret_cast<std::uintptr_t>(bytes.data());
    if (bytes.empty() || !address || page_size == 0 || address % page_size != 0 ||
        bytes.size() % page_size != 0 ||
        bytes.size() > std::numeric_limits<mach_vm_address_t>::max() - address) {
        return false;
    }

    const auto task = mach_task_self();
    mach_vm_address_t region_begin = address;
    mach_vm_size_t region_size{};
    vm_region_basic_info_data_64_t info{};
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    const auto outcome = mach_vm_region(task, &region_begin, &region_size, VM_REGION_BASIC_INFO_64,
                                        reinterpret_cast<vm_region_info_t>(&info), &count, &object);
    if (MACH_PORT_VALID(object)) {
        mach_port_deallocate(task, object);
    }
    constexpr auto protections = VM_PROT_READ | VM_PROT_WRITE;
    if (outcome != KERN_SUCCESS || (info.protection & protections) != protections ||
        region_begin > address || address - region_begin >= region_size) {
        return false;
    }
    return bytes.size() <= region_size - (address - region_begin);
}

struct MemoryAllocator::BufferPool {
    struct Entry {
        MemoryBudget::Reservation reservation;
        id<MTLBuffer> buffer;
        std::size_t physical_size{};
        u64 returned_frame{};
    };
    using Bins = std::map<std::pair<MTLStorageMode, std::size_t>, std::vector<Entry>>;

    static constexpr std::size_t Limit = 256 * 1024 * 1024;
    static constexpr std::size_t LargeBuffer = 16 * 1024;
    static constexpr u64 LargeIdleFrames = 60;
    static constexpr u64 IdleFrames = 120;

    std::mutex mutex;
    Bins bins;
    std::size_t bytes{};
    u64 frame{};

    std::optional<Entry> Take(MTLStorageMode storage, std::size_t size) {
        std::scoped_lock lock(mutex);
        // Prefer an exact fit, then the smallest free backing of the same storage
        // mode. Limit slack to 25% so small draws cannot pin much larger buffers.
        const auto bin = bins.lower_bound({storage, size});
        if (bin == bins.end() || bin->first.first != storage ||
            bin->first.second - size > size / 4) {
            return {};
        }
        auto& entries = bin->second;
        auto entry = std::move(entries.back());
        entries.pop_back();
        bytes -= entry.physical_size;
        if (entries.empty()) {
            bins.erase(bin);
        }
        return entry;
    }

    void Recycle(MTLStorageMode storage, std::size_t size, Entry entry) {
        std::scoped_lock lock(mutex);
        if (entry.physical_size > Limit - bytes) {
            return;
        }
        entry.returned_frame = frame;
        const auto bin = bins.try_emplace({storage, size}).first;
        try {
            bin->second.push_back(std::move(entry));
        } catch (...) {
            if (bin->second.empty()) {
                bins.erase(bin);
            }
            throw;
        }
        bytes += bin->second.back().physical_size;
    }

    void TickFrame() {
        // Take reuses the newest entry. Even a busy size bin can have a long
        // unused prefix after a burst of draws. Release a bounded batch outside
        // the lock so a scene change cannot trigger a large destruction spike.
        std::array<std::optional<Entry>, 64> retired;
        std::size_t count = 0;
        std::scoped_lock lock(mutex);
        ++frame;
        for (auto it = bins.begin(); it != bins.end() && count < retired.size();) {
            auto& entries = it->second;
            // Retire large geometry bursts sooner without churning small draw constants.
            const auto idle_frames = it->first.second >= LargeBuffer ? LargeIdleFrames : IdleFrames;
            auto first_live = entries.begin();
            while (first_live != entries.end() && count < retired.size() &&
                   frame - first_live->returned_frame >= idle_frames) {
                bytes -= first_live->physical_size;
                retired[count++].emplace(std::move(*first_live));
                ++first_live;
            }
            if (first_live != entries.begin()) {
                entries.erase(entries.begin(), first_live);
            }
            if (entries.empty()) {
                it = bins.erase(it);
            } else {
                ++it;
            }
        }
    }

    bool Trim() {
        Bins retired;
        {
            std::scoped_lock lock(mutex);
            retired.swap(bins);
            bytes = 0;
        }
        return !retired.empty();
    }
};

struct MemoryAllocator::BufferState {
    struct Use {
        BufferRange range;
        std::size_t next_free{};
        BufferAccess access{};
        bool gpu{};
    };

    BufferState(MemoryBudget::Reservation reservation, id<MTLBuffer> buffer, std::size_t length,
                std::shared_ptr<BufferPool> pool_owner)
        : reservation(std::move(reservation)), buffer(buffer), length(length),
          storage(buffer.storageMode), pool_owner(std::move(pool_owner)) {}

    ~BufferState() {
        if (!pool_owner) {
            return;
        }
        try {
            // The reservation and bin track the entire backing, even for a smaller lease.
            pool_owner->Recycle(storage, buffer.length,
                                {std::move(reservation), buffer, buffer.allocatedSize});
        } catch (const std::bad_alloc&) {
            // Backing remains releasable even when the reuse list cannot grow.
        }
    }

    MemoryBudget::Reservation reservation;
    const id<MTLBuffer> buffer;
    const std::size_t length;
    const MTLStorageMode storage;
    std::mutex mutex;
    std::vector<Use> uses;
    // Live leases own a 1-based slot number. An empty range marks a reusable slot.
    std::size_t first_free_use{};
    std::size_t cpu_uses{};
    std::shared_ptr<BufferPool> pool_owner;
};

MemoryAllocator::BufferUse::BufferUse(std::shared_ptr<BufferState> state, u64 id)
    : state(std::move(state)), id(id) {}

MemoryAllocator::BufferUse::BufferUse(BufferUse&& other) noexcept
    : state(std::move(other.state)), id(other.id) {}

MemoryAllocator::BufferUse::~BufferUse() {
    if (state && id != 0) {
        std::scoped_lock lock(state->mutex);
        auto& use = state->uses[id - 1];
        state->cpu_uses -= !use.gpu;
        use.range = {};
        use.next_free = std::exchange(state->first_free_use, id);
    }
}

id<MTLBuffer> MemoryAllocator::BufferUse::GetBuffer() const noexcept {
    return state ? state->buffer : nil;
}

MemoryAllocator::Buffer::Buffer(std::shared_ptr<BufferState> state) : state(std::move(state)) {}

std::size_t MemoryAllocator::Buffer::Size() const noexcept {
    return state ? state->length : 0;
}

MTLStorageMode MemoryAllocator::Buffer::StorageMode() const noexcept {
    return state ? state->storage : MTLStorageModePrivate;
}

MemoryAllocator::BufferUse MemoryAllocator::Buffer::Acquire(BufferRange range, BufferAccess access,
                                                            bool gpu) const {
    if (!range.Fits(Size())) {
        throw std::out_of_range("Metal buffer range is outside the allocation");
    }
    if (!gpu && state->storage != MTLStorageModeShared) {
        throw std::logic_error("CPU mapping requires Metal shared storage");
    }
    if (access != BufferAccess::Read && access != BufferAccess::Write &&
        access != BufferAccess::ReadWrite) {
        throw std::invalid_argument("Invalid Metal buffer access");
    }
    if (state->storage == MTLStorageModePrivate) {
        // Private buffers cannot have CPU mappings. The lease still owns the backing, and
        // the scheduler tracks GPU ordering for the submitted range.
        return {state, 0};
    }

    std::scoped_lock lock(state->mutex);
    // GPU-only overlaps are ordered by the scheduler. A GPU lease needs to inspect
    // the range table only while the backing has a live CPU mapping.
    if (!gpu || state->cpu_uses != 0) {
        for (const auto& existing : state->uses) {
            if (!(gpu && existing.gpu) &&
                (existing.access != BufferAccess::Read || access != BufferAccess::Read) &&
                range.Overlaps(existing.range)) {
                throw std::logic_error("Overlapping CPU and GPU Metal buffer access");
            }
        }
    }
    const BufferState::Use use{.range = range, .access = access, .gpu = gpu};
    auto id = state->first_free_use;
    if (id) {
        auto& reused = state->uses[id - 1];
        state->first_free_use = reused.next_free;
        reused = use;
    } else {
        state->uses.push_back(use);
        id = state->uses.size();
    }
    state->cpu_uses += !gpu;
    return {state, id};
}

MemoryAllocator::ReadMap MemoryAllocator::Buffer::MapRead(BufferRange range) const {
    auto use = Acquire(range, BufferAccess::Read, false);
    const auto* bytes = CheckResource(static_cast<const std::byte*>(state->buffer.contents),
                                      "Map Metal buffer for reading");
    return {std::move(use), {bytes + range.offset, range.length}};
}

MemoryAllocator::WriteMap MemoryAllocator::Buffer::MapWrite(BufferRange range) const {
    auto use = Acquire(range, BufferAccess::Write, false);
    auto* bytes = CheckResource(static_cast<std::byte*>(state->buffer.contents),
                                "Map Metal buffer for writing");
    return {std::move(use), {bytes + range.offset, range.length}};
}

MemoryAllocator::GPUBufferAccess MemoryAllocator::Buffer::AcquireGPUAccess(BufferRange range,
                                                                           BufferAccess access) const {
    return {Acquire(range, access, true), range};
}

MemoryAllocator::MemoryAllocator(id<MTLDevice> device, MemoryBudget budget,
                                 std::function<void()> recover_pressure)
    : device(CheckResource(device, "Create Metal memory allocator")), budget(std::move(budget)),
      recover_pressure(std::move(recover_pressure)), pool(std::make_shared<BufferPool>()) {}

void MemoryAllocator::TickFrame() {
    pool->TickFrame();
}

MemoryAllocator::Buffer MemoryAllocator::AllocateBuffer(std::size_t size, MemoryPool pool,
                                                         MTLStorageMode storage) const {
    if (storage != MTLStorageModeShared && storage != MTLStorageModePrivate) {
        throw std::invalid_argument("Unsupported Metal buffer storage mode");
    }
    return Allocate(size, pool, storage, {});
}

MemoryAllocator::Buffer MemoryAllocator::ImportSharedBuffer(std::span<std::byte> bytes,
                                                            std::shared_ptr<void> owner,
                                                            MemoryPool pool) const {
    if (!owner || owner.use_count() == 0 || owner.get() != bytes.data() ||
        !IsImportableHostRange(bytes)) {
        throw std::invalid_argument("Metal host import requires one owned writable VM page range");
    }
    return Allocate(bytes.size(), pool, MTLStorageModeShared, std::move(owner));
}

MemoryAllocator::Buffer MemoryAllocator::Allocate(std::size_t size, MemoryPool pool,
                                                   MTLStorageMode storage,
                                                   std::shared_ptr<void> host_allocation) const {
    if (size == 0 || size > device.maxBufferLength) {
        throw std::out_of_range("Metal buffer length exceeds the device limit");
    }
    const bool cache_transient = !host_allocation && pool == MemoryPool::Transient;
    if (cache_transient) {
        if (auto reused = this->pool->Take(storage, size)) {
            return Buffer{std::make_shared<BufferState>(std::move(reused->reservation),
                                                        reused->buffer, size, this->pool)};
        }
    }
    const MTLResourceOptions options =
        (storage == MTLStorageModeShared ? MTLResourceStorageModeShared : MTLResourceStorageModePrivate) |
        MTLResourceHazardTrackingModeUntracked;
    const u64 estimated_size = host_allocation
                                   ? 0
                                   : std::max<u64>(size, [device heapBufferSizeAndAlignWithLength:size
                                                                                         options:options].size);
    for (int attempt = 0; attempt < 2; ++attempt) {
        if (auto reservation = budget.TryReserve(pool, size, estimated_size)) {
            id<MTLBuffer> buffer = nil;
            if (host_allocation) {
                buffer = [device newBufferWithBytesNoCopy:host_allocation.get()
                                                   length:size
                                                  options:options
                                              deallocator:^(void*, NSUInteger) {
                                                  (void)host_allocation.get();
                                              }];
            } else {
                buffer = [device newBufferWithLength:size options:options];
            }
            if (buffer) {
                const u64 native_size = host_allocation ? 0 : buffer.allocatedSize;
                if (reservation->AdjustPhysical(native_size)) {
                    return Buffer{std::make_shared<BufferState>(
                        std::move(*reservation), buffer, size, cache_transient ? this->pool : nullptr)};
                }
            }
        }
        if (attempt != 0) {
            break;
        }
        const bool reclaimed = this->pool->Trim();
        if (recover_pressure) {
            recover_pressure();
        } else if (!reclaimed) {
            break;
        }
    }
    throw std::bad_alloc();
}

} // namespace Metal
