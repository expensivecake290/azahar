#include <array>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <span>
#include <stdexcept>
#include <vector>
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_render_manager.h"

using namespace Metal;
using namespace std::chrono_literals;

namespace {

constexpr u32 TestSize = 8;

auto Deadline() {
    return std::chrono::steady_clock::now() + 10s;
}

template <typename Exception, typename T>
bool Throws(T&& callback) {
    try {
        callback();
        return false;
    } catch (const Exception&) {
        return true;
    }
}

id<MTLTexture> Texture(id<MTLDevice> device, MTLPixelFormat format, MTLStorageMode storage,
                       u32 samples = 1) {
    auto descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                         width:TestSize
                                                                        height:TestSize
                                                                     mipmapped:NO];
    if (samples > 1) {
        descriptor.textureType = MTLTextureType2DMultisample;
        descriptor.sampleCount = samples;
    }
    descriptor.storageMode = storage;
    descriptor.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    descriptor.usage = MTLTextureUsageRenderTarget;
    if (storage != MTLStorageModeMemoryless) {
        descriptor.usage |= MTLTextureUsageShaderRead;
    }
    return CheckResource([device newTextureWithDescriptor:descriptor], "Test render attachment");
}

id<MTLRenderPipelineState> BuildPipeline(id<MTLDevice> device, id<MTLLibrary> library,
                                         NSString* fragment, MTLPixelFormat color, u32 samples,
                                         NSString* vertex_name = @"full_triangle",
                                         bool alpha_blending = false) {
    NSError* error = nil;
    auto compiler = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
    compiler = CheckResource(compiler, "Create test render compiler", error);
    auto vertex = [MTL4LibraryFunctionDescriptor new];
    vertex.library = library;
    vertex.name = vertex_name;
    auto pixel = [MTL4LibraryFunctionDescriptor new];
    pixel.library = library;
    pixel.name = fragment;
    auto descriptor = [MTL4RenderPipelineDescriptor new];
    descriptor.vertexFunctionDescriptor = vertex;
    descriptor.fragmentFunctionDescriptor = pixel;
    descriptor.rasterSampleCount = samples;
    if (color != MTLPixelFormatInvalid) {
        descriptor.colorAttachments[0].pixelFormat = color;
    }
    if (alpha_blending) {
        auto attachment = descriptor.colorAttachments[0];
        attachment.blendingState = MTL4BlendStateEnabled;
        attachment.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        attachment.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        attachment.sourceAlphaBlendFactor = MTLBlendFactorOne;
        attachment.destinationAlphaBlendFactor = MTLBlendFactorZero;
    }
    auto pipeline = [compiler newRenderPipelineStateWithDescriptor:descriptor
                                               compilerTaskOptions:nil
                                                             error:&error];
    return CheckResource(pipeline, "Compile test render pipeline", error);
}

std::array<u8, 4> Pixel(id<MTLTexture> texture, u32 x, u32 y) {
    std::array<u8, 4> result{};
    [texture getBytes:result.data()
          bytesPerRow:result.size()
           fromRegion:MTLRegionMake2D(x, y, 1, 1)
          mipmapLevel:0];
    return result;
}

void Triangle(EncodingContext& ctx, id<MTL4RenderCommandEncoder> encoder,
              id<MTLRenderPipelineState> pipeline) {
    [encoder setRenderPipelineState:pipeline];
    [encoder setViewport:MTLViewport{0, 0, TestSize, TestSize, 0, 1}];
    ctx.Retain(pipeline);
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}

void CheckColor(Instance& instance, id<MTLLibrary> library, MemoryBudget budget) {
    id<MTLDevice> device = instance.GetDevice();
    Scheduler scheduler(instance.GetContext());
    MemoryAllocator allocator(device, budget);
    RenderManager manager(instance, scheduler, allocator);
    auto target = Texture(device, MTLPixelFormatRGBA8Unorm, MTLStorageModeShared);
    auto copied = Texture(device, MTLPixelFormatRGBA8Unorm, MTLStorageModeShared);
    RenderPass full{
        .color = {.target = {target}, .load_action = MTLLoadActionClear},
        .area = {0, 0, TestSize, TestSize},
        .width = TestSize,
        .height = TestSize,
        .clear_color = MTLClearColorMake(1, 0, 0, 1),
    };
    id<MTL4RenderCommandEncoder> previous = nil;
    manager.BeginRendering(full);
    manager.RecordDraw(
        [&](EncodingContext&, id<MTL4RenderCommandEncoder> encoder) { previous = encoder; });
    auto same = full;
    same.color.load_action = MTLLoadActionLoad;
    manager.BeginRendering(same);
    manager.RecordDraw([&](EncodingContext&, id<MTL4RenderCommandEncoder> encoder) {
        assert(previous && previous == encoder);
        previous = nil;
    });
    assert(Throws<std::invalid_argument>(
        [&] { manager.CopyForFeedback({target}, {target}, full.area); }));
    manager.CopyForFeedback({target}, {copied}, full.area);
    auto partial = full;
    partial.area = {2, 3, 4, 2};
    partial.clear_color = MTLClearColorMake(0, 1, 0, 1);
    manager.BeginRendering(partial);
    assert(scheduler.Finish({}, Deadline()) == CompletionStatus::Complete);
    const std::array<u8, 4> green = {0, 255, 0, 255};
    const std::array<u8, 4> red = {255, 0, 0, 255};
    for (u32 row = 0; row < TestSize; ++row) {
        for (u32 column = 0; column < TestSize; ++column) {
            const bool area = row >= 3 && row < 5 && column >= 2 && column < 6;
            assert(Pixel(target, column, row) == (area ? green : red));
            assert(Pixel(copied, column, row) == red);
        }
    }

    // A pass whose draw area differs must still continue in the existing native encoder. The
    // scissor and viewport belong to the draw, so both rectangles must survive the merge.
    auto area_target = Texture(device, MTLPixelFormatRGBA8Unorm, MTLStorageModeShared);
    auto area_pipeline = BuildPipeline(device, library, @"solid_color", area_target.pixelFormat, 1);
    RenderPass area_pass{
        .color = {.target = {area_target}, .load_action = MTLLoadActionClear},
        .area = {0, 0, TestSize, TestSize},
        .width = TestSize,
        .height = TestSize,
        .clear_color = MTLClearColorMake(1, 0, 0, 1),
    };
    id<MTL4RenderCommandEncoder> area_encoder = nil;
    const auto draw_area = [&](RenderArea area, bool same_encoder) {
        area_pass.color.load_action = MTLLoadActionLoad;
        area_pass.area = area;
        manager.BeginRendering(area_pass);
        manager.RecordDraw([area, area_pipeline, &area_encoder, same_encoder](
                               EncodingContext& ctx, id<MTL4RenderCommandEncoder> encoder) {
            if (same_encoder) {
                assert(area_encoder && area_encoder == encoder);
            } else {
                area_encoder = encoder;
            }
            [encoder setRenderPipelineState:area_pipeline];
            [encoder setViewport:MTLViewport{0, 0, TestSize, TestSize, 0, 1}];
            [encoder setScissorRect:MTLScissorRect{area.x, area.y, area.width, area.height}];
            ctx.Retain(area_pipeline);
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        });
    };
    manager.BeginRendering(area_pass);
    draw_area({0, 0, 4, 4}, false);
    draw_area({4, 4, 4, 4}, true);
    assert(scheduler.Finish({}, Deadline()) == CompletionStatus::Complete);
    const std::array<u8, 4> blue = {0, 0, 255, 255};
    assert(Pixel(area_target, 0, 0) == blue);
    assert(Pixel(area_target, 3, 3) == blue);
    assert(Pixel(area_target, 4, 4) == blue);
    assert(Pixel(area_target, 7, 7) == blue);
    assert(Pixel(area_target, 4, 3) == red);
    assert(Pixel(area_target, 3, 4) == red);
    // A clear still splits the pass and covers exactly its own rectangle.
    auto area_clear = area_pass;
    area_clear.area = {0, 0, 2, 2};
    area_clear.color.load_action = MTLLoadActionClear;
    area_clear.clear_color = MTLClearColorMake(0, 1, 0, 1);
    manager.BeginRendering(area_clear);
    manager.RecordDraw([&area_encoder](EncodingContext&, id<MTL4RenderCommandEncoder> encoder) {
        assert(area_encoder && area_encoder != encoder);
        area_encoder = encoder;
    });
    assert(scheduler.Finish({}, Deadline()) == CompletionStatus::Complete);
    assert(Pixel(area_target, 0, 0) == green);
    assert(Pixel(area_target, 1, 1) == green);
    assert(Pixel(area_target, 2, 2) == blue);

    if (instance.GetCapabilities().raster_order_groups) {
        auto pipeline = BuildPipeline(device, library, @"ordered_increment", target.pixelFormat, 1);
        full.tile_feedback = true;
        full.clear_color = MTLClearColorMake(0, 0, 0, 1);
        manager.BeginRendering(full);
        manager.RecordDraw([pipeline](EncodingContext& ctx, id<MTL4RenderCommandEncoder> encoder) {
            Triangle(ctx, encoder, pipeline);
            Triangle(ctx, encoder, pipeline);
        });
        assert(scheduler.Finish({}, Deadline()) == CompletionStatus::Complete);
        assert((Pixel(target, 4, 4) == std::array<u8, 4>{2, 0, 0, 255}));
    }
    assert(scheduler.Shutdown(Deadline()));
}

void CheckColorResolve(Instance& instance, u32 samples) {
    const auto device = instance.GetDevice();
    Scheduler scheduler(instance.GetContext());
    MemoryAllocator allocator(device, MemoryBudget(8 * 1024 * 1024));
    RenderManager manager(instance, scheduler, allocator);
    auto samples_tex = Texture(device, MTLPixelFormatRGBA8Unorm, MTLStorageModePrivate, samples);
    auto resolved = Texture(device, MTLPixelFormatRGBA8Unorm, MTLStorageModeShared);
    RenderPass pass{
        .color = {.target = {samples_tex},
                  .resolve = {resolved},
                  .load_action = MTLLoadActionClear,
                  .store_action = MTLStoreActionStoreAndMultisampleResolve},
        .area = {0, 0, TestSize, TestSize},
        .width = TestSize,
        .height = TestSize,
        .samples = samples,
        .clear_color = MTLClearColorMake(0, 0, 1, 1),
    };
    manager.BeginRendering(pass);
    assert(scheduler.Finish({}, Deadline()) == CompletionStatus::Complete);
    assert((Pixel(resolved, 4, 4) == std::array<u8, 4>{0, 0, 255, 255}));

    auto another = Texture(device, MTLPixelFormatRGBA8Unorm, MTLStorageModeShared);
    pass.color.resolve.texture = another;
    pass.color.load_action = MTLLoadActionLoad;
    manager.BeginRendering(pass);
    assert(scheduler.Finish({}, Deadline()) == CompletionStatus::Complete);
    assert((Pixel(another, 4, 4) == std::array<u8, 4>{0, 0, 255, 255}));

    pass.color.target.texture =
        Texture(device, MTLPixelFormatRGBA8Unorm, MTLStorageModeMemoryless, samples);
    assert(Throws<std::invalid_argument>([&] { manager.BeginRendering(pass); }));
    pass.color.load_action = MTLLoadActionClear;
    pass.color.store_action = MTLStoreActionMultisampleResolve;
    pass.clear_color = MTLClearColorMake(1, 0, 0, 1);
    manager.BeginRendering(pass);
    assert(scheduler.Finish({}, Deadline()) == CompletionStatus::Complete);
    assert((Pixel(another, 4, 4) == std::array<u8, 4>{255, 0, 0, 255}));
}

void CheckSampleFeedback(Instance& instance, id<MTLLibrary> library, u32 samples) {
    auto device = instance.GetDevice();
    Scheduler scheduler(instance.GetContext());
    MemoryAllocator allocator(device, MemoryBudget(8 * 1024 * 1024));
    RenderManager manager(instance, scheduler, allocator);
    auto source = Texture(device, MTLPixelFormatRGBA8Unorm, MTLStorageModePrivate, samples);
    auto copy = Texture(device, MTLPixelFormatRGBA8Unorm, MTLStorageModePrivate, samples);
    auto single = Texture(device, MTLPixelFormatRGBA8Unorm, MTLStorageModePrivate);
    RenderPass pass{
        .color = {.target = {source}, .load_action = MTLLoadActionClear},
        .area = {0, 0, TestSize, TestSize},
        .width = TestSize,
        .height = TestSize,
        .samples = samples,
    };
    assert(Throws<std::invalid_argument>(
        [&] { manager.CopyForFeedback({source}, {single}, pass.area); }));
    auto pipeline = BuildPipeline(device, library, @"distinct_color", source.pixelFormat, samples);
    manager.BeginRendering(pass);
    manager.RecordDraw([pipeline](EncodingContext& ctx, id<MTL4RenderCommandEncoder> encoder) {
        Triangle(ctx, encoder, pipeline);
    });
    manager.CopyForFeedback({source}, {copy}, pass.area);

    NSError* error = nil;
    auto compiler = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
    compiler = CheckResource(compiler, "Create MSAA snapshot fixture compiler", error);
    auto function = [MTL4LibraryFunctionDescriptor new];
    function.library = library;
    function.name = @"read_samples";
    auto descriptor = [MTL4ComputePipelineDescriptor new];
    descriptor.computeFunctionDescriptor = function;
    auto reader = [compiler newComputePipelineStateWithDescriptor:descriptor
                                              compilerTaskOptions:nil
                                                            error:&error];
    reader = CheckResource(reader, "Compile MSAA snapshot readback", error);
    const BufferRange range{0, samples * sizeof(u32)};
    auto output = allocator.AllocateBuffer(range.length, MemoryPool::Readback);
    auto lease = output.AcquireGPUAccess(range, BufferAccess::Write);
    scheduler.Record(
        [copy, reader, samples, access = std::move(lease)](EncodingContext& ctx) mutable {
            auto encoder = ctx.RequireComputeEncoder();
            const std::array uses{ResourceUse{copy, BufferAccess::Read, MTLStageDispatch},
                                  ResourceUse{access.GetBuffer(), BufferAccess::Write,
                                              MTLStageDispatch, access.Range()}};
            ctx.Synchronize(encoder, uses);
            auto arguments = [MTL4ArgumentTableDescriptor new];
            arguments.maxTextureBindCount = 1;
            arguments.maxBufferBindCount = 1;
            NSError* error = nil;
            auto table = [ctx.GetCommandBuffer().device newArgumentTableWithDescriptor:arguments
                                                                                 error:&error];
            table = CheckResource(table, "Create MSAA snapshot readback arguments", error);
            [table setTexture:copy.gpuResourceID atIndex:0];
            [table setAddress:access.GetBuffer().gpuAddress atIndex:0];
            [encoder setComputePipelineState:reader];
            [encoder setArgumentTable:table];
            [encoder dispatchThreads:MTLSizeMake(samples, 1, 1)
                threadsPerThreadgroup:MTLSizeMake(samples, 1, 1)];
            ctx.Retain(std::move(access));
            ctx.Retain(table);
            ctx.Retain(reader);
            ctx.EndPass(encoder);
        });
    assert(scheduler.Finish({}, Deadline()) == CompletionStatus::Complete);
    auto read = output.MapRead(range);
    for (u32 sample = 0; sample < samples; ++sample) {
        u32 value;
        std::memcpy(&value, read.Bytes().data() + sample * sizeof(value), sizeof(value));
        assert(value == sample + 1);
    }
}

void CheckDepthStencil(Instance& instance, id<MTLLibrary> library, u32 samples) {
    constexpr auto Format = MTLPixelFormatDepth32Float_Stencil8;
    const auto device = instance.GetDevice();
    Scheduler scheduler(instance.GetContext());
    MemoryAllocator allocator(device, MemoryBudget(8 * 1024 * 1024));
    RenderManager manager(instance, scheduler, allocator);
    auto backing = Texture(device, Format, MTLStorageModePrivate, samples);
    auto resolved = Texture(device, Format, MTLStorageModePrivate);
    const RenderAttachment attachment{
        .target = {backing},
        .resolve = {resolved},
        .load_action = MTLLoadActionClear,
        .store_action = MTLStoreActionStoreAndMultisampleResolve,
    };
    RenderPass pass{
        .depth = attachment,
        .stencil = attachment,
        .area = {0, 0, TestSize, TestSize},
        .width = TestSize,
        .height = TestSize,
        .samples = samples,
        .clear_depth = 1,
    };
    auto pipeline =
        BuildPipeline(device, library, @"distinct_samples", MTLPixelFormatInvalid, samples);
    auto state = [MTLDepthStencilDescriptor new];
    state.depthWriteEnabled = YES;
    state.depthCompareFunction = MTLCompareFunctionAlways;
    auto stencil = [MTLStencilDescriptor new];
    stencil.stencilCompareFunction = MTLCompareFunctionAlways;
    stencil.depthStencilPassOperation = MTLStencilOperationReplace;
    state.frontFaceStencil = stencil;
    state.backFaceStencil = stencil;
    auto depth_stencil =
        CheckResource([device newDepthStencilStateWithDescriptor:state], "test depth state");
    manager.BeginRendering(pass);
    manager.RecordDraw(
        [pipeline, depth_stencil](EncodingContext& ctx, id<MTL4RenderCommandEncoder> encoder) {
            [encoder setDepthStencilState:depth_stencil];
            ctx.Retain(depth_stencil);
            Triangle(ctx, encoder, pipeline);
        });
    manager.EndRendering();

    pass.area = {1, 2, 3, 4};
    pass.clear_depth = 0.5;
    pass.depth.load_action = MTLLoadActionClear;
    pass.stencil.load_action = MTLLoadActionLoad;
    manager.BeginRendering(pass);
    manager.EndRendering();

    constexpr NSUInteger Stride = 256;
    constexpr NSUInteger Plane = Stride * TestSize;
    auto data = allocator.AllocateBuffer(2 * Plane, MemoryPool::Readback);
    auto write = data.AcquireGPUAccess({0, 2 * Plane}, BufferAccess::Write);
    scheduler.Record([resolved, write = std::move(write)](EncodingContext& ctx) mutable {
        auto encoder = ctx.RequireComputeEncoder();
        const auto buffer = write.GetBuffer();
        const std::array uses{
            ResourceUse{resolved, BufferAccess::Read, MTLStageBlit},
            ResourceUse{buffer, BufferAccess::Write, MTLStageBlit, write.Range()},
        };
        ctx.Synchronize(encoder, uses);
        const std::array<MTLBlitOption, 2> aspects = {MTLBlitOptionDepthFromDepthStencil,
                                                      MTLBlitOptionStencilFromDepthStencil};
        for (NSUInteger aspect = 0; aspect < aspects.size(); ++aspect) {
            [encoder copyFromTexture:resolved
                             sourceSlice:0
                             sourceLevel:0
                            sourceOrigin:MTLOriginMake(0, 0, 0)
                              sourceSize:MTLSizeMake(TestSize, TestSize, 1)
                                toBuffer:buffer
                       destinationOffset:aspect * Plane
                  destinationBytesPerRow:Stride
                destinationBytesPerImage:0
                                 options:aspects[aspect]];
        }
        ctx.Retain(std::move(write));
        ctx.EndPass(encoder);
    });
    assert(scheduler.Finish({}, Deadline()) == CompletionStatus::Complete);
    const auto bytes = data.MapRead({0, 2 * Plane});
    for (u32 y = 0; y < TestSize; ++y) {
        for (u32 x = 0; x < TestSize; ++x) {
            f32 depth;
            std::memcpy(&depth, bytes.Bytes().data() + y * Stride + x * sizeof(depth),
                        sizeof(depth));
            const bool cleared = x >= 1 && x < 4 && y >= 2 && y < 6;
            assert(depth == (cleared ? 0.5f : 0.25f));
            assert(bytes.Bytes()[Plane + y * Stride + x] == std::byte{0x55});
        }
    }
}

void BenchmarkAreaContinuation(Instance& instance, id<MTLLibrary> library) {
    if (!std::getenv("METALIRIS_BENCH_AREAS")) {
        return;
    }
    auto device = instance.GetDevice();
    Scheduler scheduler(instance.GetContext());
    MemoryAllocator allocator(device, MemoryBudget(32 * 1024 * 1024));
    RenderManager manager(instance, scheduler, allocator);
    auto target = Texture(device, MTLPixelFormatRGBA8Unorm, MTLStorageModeShared);
    auto pipeline = BuildPipeline(device, library, @"solid_color", target.pixelFormat, 1);
    constexpr u32 Draws = 512;
    const auto start = std::chrono::steady_clock::now();
    for (u32 i = 0; i < Draws; ++i) {
        const RenderArea area{static_cast<u32>(i % 4) * 2, static_cast<u32>((i / 4) % 4) * 2, 2, 2};
        RenderPass pass{
            .color = {.target = {target},
                      .load_action = i ? MTLLoadActionLoad : MTLLoadActionClear},
            .area = area,
            .width = TestSize,
            .height = TestSize,
            .clear_color = MTLClearColorMake(1, 0, 0, 1),
        };
        manager.BeginRendering(pass);
        manager.RecordDraw([area, pipeline](EncodingContext& ctx,
                                            id<MTL4RenderCommandEncoder> encoder) {
            [encoder setRenderPipelineState:pipeline];
            [encoder setViewport:MTLViewport{0, 0, TestSize, TestSize, 0, 1}];
            [encoder setScissorRect:MTLScissorRect{area.x, area.y, area.width, area.height}];
            ctx.Retain(pipeline);
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        });
    }
    manager.EndRendering();
    assert(scheduler.Finish({}, Deadline()) == CompletionStatus::Complete);
    const auto elapsed = std::chrono::duration<double, std::milli>(
                             std::chrono::steady_clock::now() - start)
                             .count();
    std::printf("AREA-BENCH draws=%u ms=%.3f\n", Draws, elapsed);
    assert(scheduler.Shutdown(Deadline()));
}

id<MTLComputePipelineState> BuildKernel(Instance& instance, id<MTLLibrary> library,
                                        NSString* name = @"noop_kernel") {
    auto device = instance.GetDevice();
    NSError* error = nil;
    auto compiler = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
    compiler = CheckResource(compiler, "Create geometry bench compiler", error);
    auto function = [MTL4LibraryFunctionDescriptor new];
    function.library = library;
    function.name = name;
    auto descriptor = [MTL4ComputePipelineDescriptor new];
    descriptor.computeFunctionDescriptor = function;
    auto pipeline = [compiler newComputePipelineStateWithDescriptor:descriptor
                                               compilerTaskOptions:nil
                                                             error:&error];
    return CheckResource(pipeline, "Compile geometry bench kernel", error);
}

void CheckBatchedGeometry(Instance& instance, id<MTLLibrary> library) {
    auto device = instance.GetDevice();
    constexpr auto format = MTLPixelFormatRGBA8Unorm;
    auto target = Texture(device, format, MTLStorageModeShared);
    auto copied = Texture(device, format, MTLStorageModeShared);
    auto pipeline = BuildPipeline(device, library, @"geometry_color", format, 1,
                                  @"geometry_triangle", true);
    auto blue = BuildKernel(instance, library, @"geometry_blue");
    auto red = BuildKernel(instance, library, @"geometry_red");
    auto copy = BuildKernel(instance, library, @"geometry_copy");
    Scheduler scheduler(instance.GetContext());
    MemoryAllocator allocator(device, MemoryBudget(8 * 1024 * 1024));
    RenderManager manager(instance, scheduler, allocator);
    RenderPass pass{
        .color = {.target = {target}, .load_action = MTLLoadActionClear},
        .area = {0, 0, TestSize, TestSize},
        .width = TestSize,
        .height = TestSize,
    };

    id<MTL4ComputeCommandEncoder> first_compute = nil;
    id<MTL4RenderCommandEncoder> first_render = nil;
    std::vector<u32> order;
    const auto record = [&](id<MTLComputePipelineState> kernel, u32 index) {
        const auto make_buffer = [&] {
            return CheckResource([device newBufferWithLength:sizeof(float) * 4
                                                     options:MTLResourceStorageModePrivate |
                                                             MTLResourceHazardTrackingModeUntracked],
                                 "Allocate geometry batch fixture buffer");
        };
        auto buffer = make_buffer();
        auto expanded = make_buffer();
        auto desc = [MTL4ArgumentTableDescriptor new];
        desc.maxBufferBindCount = 2;
        NSError* error = nil;
        auto bindings = [device newArgumentTableWithDescriptor:desc error:&error];
        bindings = CheckResource(bindings, "Allocate geometry batch fixture arguments", error);
        [bindings setAddress:buffer.gpuAddress atIndex:0];
        [bindings setAddress:expanded.gpuAddress atIndex:1];
        auto vertices = [device newArgumentTableWithDescriptor:desc error:&error];
        vertices = CheckResource(vertices, "Allocate geometry draw fixture arguments", error);
        [vertices setAddress:expanded.gpuAddress atIndex:0];
        std::vector<RenderManager::GeometryWork> geometry;
        geometry.emplace_back([&, kernel, index, buffer, bindings](EncodingContext& ctx) {
            auto encoder = ctx.RequireComputeEncoder();
            if (index == 0) {
                first_compute = encoder;
            } else if (index == 1) {
                assert(first_compute && first_compute == encoder);
            }
            order.push_back(index);
            const ResourceUse use{buffer, BufferAccess::Write, MTLStageDispatch};
            ctx.Synchronize(encoder, std::span{&use, 1});
            [encoder setComputePipelineState:kernel];
            [encoder setArgumentTable:bindings];
            [encoder dispatchThreads:MTLSizeMake(1, 1, 1)
                threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
            ctx.Retain(bindings);
            ctx.Retain(kernel);
        });
        // Each expansion reads its own transform. The second expansion and draw can
        // rely on barriers issued for the first, with a fresh pair after the copy.
        geometry.emplace_back([&, index, buffer, expanded, bindings](EncodingContext& ctx) {
            auto encoder = ctx.RequireComputeEncoder();
            order.push_back(index + 5);
            const std::array uses{
                ResourceUse{buffer, BufferAccess::Read, MTLStageDispatch},
                ResourceUse{expanded, BufferAccess::Write, MTLStageDispatch},
            };
            ctx.Synchronize(encoder, uses);
            [encoder setComputePipelineState:copy];
            [encoder setArgumentTable:bindings];
            [encoder dispatchThreads:MTLSizeMake(1, 1, 1)
                threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
            ctx.Retain(copy);
        });
        manager.RecordDrawWithGeometry(
            pass, std::move(geometry),
            [&, index, buffer = expanded, bindings = vertices](EncodingContext& ctx,
                                          id<MTL4RenderCommandEncoder> encoder) {
                if (index == 0) {
                    first_render = encoder;
                } else {
                    assert(first_render && (first_render == encoder) == (index == 1));
                }
                order.push_back(index + 10);
                const ResourceUse use{buffer, BufferAccess::Read, MTLStageVertex};
                ctx.Synchronize(encoder, std::span{&use, 1});
                [encoder setArgumentTable:bindings atStages:MTLRenderStageVertex];
                ctx.Retain(bindings);
                Triangle(ctx, encoder, pipeline);
            });
    };
    record(blue, 0);
    pass.color.load_action = MTLLoadActionLoad;
    manager.BeginRendering(pass);
    manager.RecordDraw([&](EncodingContext&, id<MTL4RenderCommandEncoder> encoder) {
        assert(encoder == first_render);
        order.push_back(20);
    });
    record(red, 1);
    manager.CopyForFeedback({target}, {copied}, pass.area);
    record(blue, 2);
    assert(scheduler.Finish({}, Deadline()) == CompletionStatus::Complete);
    assert((order == std::vector<u32>{0, 1, 5, 6, 10, 20, 11, 2, 7, 12}));
    const auto copied_pixel = Pixel(copied, 4, 4);
    const auto target_pixel = Pixel(target, 4, 4);
    const auto compare = [](const auto& pixel, const std::array<u8, 4>& expected) {
        for (size_t i = 0; i < pixel.size(); ++i) {
            assert(std::abs(int{pixel[i]} - int{expected[i]}) <= 1);
        }
    };
    compare(copied_pixel, {128, 0, 64, 128});
    compare(target_pixel, {64, 0, 160, 128});
    assert(scheduler.Shutdown(Deadline()));
    std::puts("PASS geometry shares native encoders, preserves blend order and drains at copy and "
              "submit");
}

/// Mirror the mesh/object route: one short compute dispatch, then one render pass, per draw.
void BenchmarkDrawAlternation(Instance& instance, id<MTLLibrary> library) {
    if (!std::getenv("METALIRIS_BENCH_ALTERNATION")) {
        return;
    }
    auto device = instance.GetDevice();
    auto kernel = BuildKernel(instance, library);
    auto target = Texture(device, MTLPixelFormatRGBA8Unorm, MTLStorageModeShared);
    auto pipeline = BuildPipeline(device, library, @"solid_color", target.pixelFormat, 1);
    constexpr u32 Draws = 512;
    enum class Mode { Alternating, Batched, DrawsOnly };
    const auto record = [&](Scheduler& scheduler, RenderManager& manager, Mode mode) {
        const auto start = std::chrono::steady_clock::now();
        id<MTL4ComputeCommandEncoder> last_compute = nil;
        id<MTL4RenderCommandEncoder> last_render = nil;
        u32 compute_encoders = 0;
        u32 render_encoders = 0;
        for (u32 i = 0; i < Draws; ++i) {
            const RenderArea area{static_cast<u32>(i % 4) * 2,
                                  static_cast<u32>((i / 4) % 4) * 2, 2, 2};
            auto transform = [&, kernel](EncodingContext& ctx) {
                auto encoder = ctx.RequireComputeEncoder();
                if (encoder != last_compute) {
                    ++compute_encoders;
                    last_compute = encoder;
                }
                [encoder setComputePipelineState:kernel];
                [encoder dispatchThreads:MTLSizeMake(1, 1, 1)
                    threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                ctx.Retain(kernel);
            };
            if (mode == Mode::Alternating) {
                manager.EndRendering();
                scheduler.Record(transform);
            }
            RenderPass pass{
                .color = {.target = {target},
                          .load_action = i ? MTLLoadActionLoad : MTLLoadActionClear},
                .area = area,
                .width = TestSize,
                .height = TestSize,
                .clear_color = MTLClearColorMake(1, 0, 0, 1),
            };
            auto draw = [&, area, pipeline](EncodingContext& ctx,
                                           id<MTL4RenderCommandEncoder> encoder) {
                if (encoder != last_render) {
                    ++render_encoders;
                    last_render = encoder;
                }
                [encoder setRenderPipelineState:pipeline];
                [encoder setViewport:MTLViewport{0, 0, TestSize, TestSize, 0, 1}];
                [encoder setScissorRect:MTLScissorRect{area.x, area.y, area.width, area.height}];
                ctx.Retain(pipeline);
                [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            };
            if (mode == Mode::Batched) {
                std::vector<RenderManager::GeometryWork> geometry;
                geometry.emplace_back(std::move(transform));
                manager.RecordDrawWithGeometry(pass, std::move(geometry), std::move(draw));
            } else {
                manager.BeginRendering(pass);
                manager.RecordDraw(std::move(draw));
            }
        }
        manager.EndRendering();
        assert(scheduler.Finish({}, Deadline()) == CompletionStatus::Complete);
        const auto elapsed = std::chrono::duration<double, std::milli>(
                                 std::chrono::steady_clock::now() - start)
                                 .count();
        std::printf("ALTERNATION-BENCH draws=%u render_encoders=%u compute_encoders=%u ms=%.3f\n",
                    Draws, render_encoders, compute_encoders, elapsed);
        if (mode == Mode::Alternating) {
            assert(compute_encoders == Draws && render_encoders == Draws);
        } else if (mode == Mode::Batched) {
            assert(compute_encoders == 8 && render_encoders == 8);
        }
    };
    for (auto mode : {Mode::Alternating, Mode::Batched, Mode::DrawsOnly}) {
        Scheduler scheduler(instance.GetContext());
        MemoryAllocator allocator(device, MemoryBudget(32 * 1024 * 1024));
        RenderManager manager(instance, scheduler, allocator);
        record(scheduler, manager, mode);
        assert(scheduler.Shutdown(Deadline()));
    }
}

} // Anonymous namespace

int main(int argc, char** argv) {
    @autoreleasepool {
        assert(argc == 2);
        id<MTLDevice> native = MTLCreateSystemDefaultDevice();
        if (!native || ![native supportsFamily:MTLGPUFamilyMetal4]) {
            std::puts("PENDING Metal 4 merge/split, full and partial clears, "
                      "feedback and color/depth/stencil resolves");
            return 2;
        }
        Instance instance(0, false);
        NSError* error = nil;
        auto url = [NSURL fileURLWithPath:@(argv[1])];
        id<MTLLibrary> library;
        if ([url.pathExtension isEqualToString:@"metal"]) {
            auto source = [NSString stringWithContentsOfURL:url
                                                   encoding:NSUTF8StringEncoding
                                                      error:&error];
            source = CheckResource(source, "Load native render fixture source", error);
            auto options = [MTLCompileOptions new];
            options.languageVersion = MTLLanguageVersion4_0;
            options.mathMode = MTLMathModeSafe;
            library = [instance.GetDevice() newLibraryWithSource:source options:options error:&error];
        } else {
            library = [instance.GetDevice() newLibraryWithURL:url error:&error];
        }
        library = CheckResource(library, "Load native render verification library", error);
        MemoryBudget color_budget(8 * 1024 * 1024);
        BenchmarkAreaContinuation(instance, library);
        BenchmarkDrawAlternation(instance, library);
        CheckColor(instance, library, color_budget);
        CheckBatchedGeometry(instance, library);
        assert(color_budget.GetUsage().physical_used == 0);
        const u32 samples = instance.SupportsSampleCount(4) ? 4 : 2;
        assert(instance.SupportsSampleCount(samples));
        CheckColorResolve(instance, samples);
        CheckSampleFeedback(instance, library, samples);
        CheckDepthStencil(instance, library, samples);
        std::puts("PASS Metal 4 render passes, feedback, rectangular clear and "
                  "MSAA resolve");
    }
}
