// Copyright 2026 Azahar Emulator Project
// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <stdexcept>
#include <vector>
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_render_manager.h"

using namespace Metal;
using namespace std::chrono_literals;

namespace {

constexpr u32 Side = 512;

id<MTLRenderPipelineState> Pipeline(id<MTLDevice> device, const std::filesystem::path& path,
                                    NSString* fragment_name) {
    NSError* error = nil;
    auto url = [NSURL fileURLWithPath:@(path.c_str())];
    auto library = [device newLibraryWithURL:url error:&error];
    library = CheckResource(library, "Load generated fragment library", error);
    auto compiler = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
    compiler = CheckResource(compiler, "Create fragment fixture compiler", error);
    auto vertex = [MTL4LibraryFunctionDescriptor new];
    vertex.library = library;
    vertex.name =
        [fragment_name isEqual:@"quaternion_reference"] ? @"corrected_vertex" : @"fixture_vertex";
    auto fragment = [MTL4LibraryFunctionDescriptor new];
    fragment.library = library;
    fragment.name = fragment_name;
    auto descriptor = [MTL4RenderPipelineDescriptor new];
    descriptor.vertexFunctionDescriptor = vertex;
    descriptor.fragmentFunctionDescriptor = fragment;
    descriptor.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
    descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    auto pipeline = [compiler newRenderPipelineStateWithDescriptor:descriptor
                                               compilerTaskOptions:nil
                                                             error:&error];
    return CheckResource(pipeline, "Compile generated fragment pipeline", error);
}

id<MTLTexture> Target(id<MTLDevice> device) {
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:Side
                                                                  height:Side
                                                               mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return CheckResource([device newTextureWithDescriptor:desc], "Allocate fragment target");
}

std::vector<u8> Check(Instance& instance, const std::filesystem::path& dir, NSString* label,
                      const std::vector<u8>& reference = {}) {
    auto device = instance.GetDevice();
    auto pipeline = Pipeline(device, dir / "primitive-oracle.metallib", label);
    std::vector<u8> data(Side * Side * 4);
    std::vector<u8> baseline;
    int mismatches = 0;
    int unstable = 0;
    int worst_absolute_error = 0;
    int unequal_reference = 0;
    for (u32 pass_number = 0; pass_number < 8; ++pass_number) {
        auto target = Target(device);
        Scheduler scheduler(instance.GetContext());
        MemoryAllocator allocator(device, MemoryBudget(8 * 1024 * 1024));
        RenderManager manager(instance, scheduler, allocator);
        const auto deadline = std::chrono::steady_clock::now() + 10s;
        manager.BeginRendering(RenderPass{
            .color = {.target = {target}, .load_action = MTLLoadActionClear},
            .area = {0, 0, Side, Side},
            .width = Side,
            .height = Side,
            .clear_color = MTLClearColorMake(0, 0, 0, 1),
        });
        manager.RecordDraw([=](EncodingContext& ctx, id<MTL4RenderCommandEncoder> encoder) {
            ctx.Retain(pipeline);
            [encoder setRenderPipelineState:pipeline];
            [encoder setViewport:MTLViewport{0, 0, Side, Side, 0, 1}];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:16 * 16 * 3];
        });
        manager.EndRendering();
        if (scheduler.Finish({}, deadline) != CompletionStatus::Complete) {
            throw std::runtime_error("Metal primitive value fixture did not complete");
        }
        [target getBytes:data.data()
             bytesPerRow:Side * 4
              fromRegion:MTLRegionMake2D(0, 0, Side, Side)
             mipmapLevel:0];
        const bool check_constant = [label isEqual:@"raw_vertex_values"];
        for (u32 y = 0; y < 16; ++y) {
            for (u32 x = 0; x < 16; ++x) {
                const u32 pixel = ((y * 32 + 24) * Side + x * 32 + 8) * 4;
                if (check_constant &&
                    (data[pixel] != 128 || data[pixel + 1] != 128 || data[pixel + 2] != 128)) {
                    if (mismatches < 4) {
                        std::printf("Tile %u,%u gave %u,%u,%u\n", x, y, data[pixel],
                                    data[pixel + 1], data[pixel + 2]);
                    }
                    ++mismatches;
                }
            }
        }
        if (!reference.empty()) {
            for (size_t n = 0; n < data.size(); ++n) {
                const int error = std::abs(int{data[n]} - int{reference[n]});
                worst_absolute_error = std::max(error, worst_absolute_error);
                unequal_reference += error > 1;
            }
        }
        if (baseline.empty()) {
            baseline = data;
        } else if (baseline != data) {
            ++unstable;
        }
        if (!scheduler.Shutdown(deadline)) {
            throw std::runtime_error("Metal primitive value fixture shutdown failed");
        }
    }
    std::printf("%s: sample_mismatches=%d changed_buffers=%d max_oracle_error=%d "
                "oracle_components_gt_1=%d\n",
                label.UTF8String, mismatches, unstable, worst_absolute_error, unequal_reference);
    return baseline;
}

} // namespace

int main(int argc, char** argv) {
    @autoreleasepool {
        if (argc != 2) {
            std::fprintf(stderr, "Provide the directory containing primitive-oracle.metallib.\n");
            return EXIT_FAILURE;
        }
        if (!MTLCreateSystemDefaultDevice()) {
            std::puts("PENDING device unavailable");
            return 77;
        }
        Instance instance(0, false);
        std::printf("Device: %s\n", instance.GetDevice().name.UTF8String);
        const auto reference = Check(instance, argv[1], @"quaternion_reference");
        const auto nonzero = std::count_if(reference.begin(), reference.end(),
                                           [](u8 value) { return value > 0 && value < 255; });
        std::printf("Non-extreme oracle components: %td\n", nonzero);
        Check(instance, argv[1], @"raw_vertex_values");
        Check(instance, argv[1], @"corrected_quaternion", reference);
    }
}
