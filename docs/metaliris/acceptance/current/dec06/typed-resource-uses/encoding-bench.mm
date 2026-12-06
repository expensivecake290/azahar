#include <array>
#include <chrono>
#include <cstdio>
#include <stdexcept>
#include "video_core/renderer_metal/mtl_scheduler.h"

using namespace Metal;

int main() {
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device || ![device supportsFamily:MTLGPUFamilyMetal4]) {
            return 2;
        }
        constexpr std::size_t draw_count = 1024;
        constexpr std::size_t bytes = 256;
        const auto buffer = [device newBufferWithLength:draw_count * bytes
                                                options:MTLResourceStorageModeShared |
                                                        MTLResourceHazardTrackingModeUntracked];
        auto descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                             width:16
                                                                            height:16
                                                                         mipmapped:NO];
        descriptor.storageMode = MTLStorageModePrivate;
        auto texture = [device newTextureWithDescriptor:descriptor];
        auto texel_descriptor = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatR32Uint
                                                                                        width:1
                                                                              resourceOptions:MTLResourceStorageModeShared |
                                                                                              MTLResourceHazardTrackingModeUntracked
                                                                                        usage:MTLTextureUsageShaderRead];
        const auto alignment = [device minimumTextureBufferAlignmentForPixelFormat:MTLPixelFormatR32Uint];
        const auto texel = [buffer newTextureWithDescriptor:texel_descriptor offset:0 bytesPerRow:alignment];
        if (!buffer || !texture || !texel) {
            return 3;
        }
        DeviceContext context(device);
        Scheduler scheduler(context);
        for (int repeat = 0; repeat < 18; ++repeat) {
            for (int variant = 0; variant < 2; ++variant) {
                const bool typed = (repeat + variant) % 2;
                scheduler.Record([=](EncodingContext& encoding) {
                    auto encoder = encoding.RequireComputeEncoder();
                    const auto start = std::chrono::steady_clock::now();
                    for (std::size_t draw = 0; draw < draw_count; ++draw) {
                        const BufferRange range{draw * bytes, bytes};
                        const auto bind = [&](BufferRange view) {
                            return typed ? ResourceUse::ForBuffer(buffer, BufferAccess::Read, MTLStageDispatch, view)
                                         : ResourceUse{buffer, BufferAccess::Read, MTLStageDispatch, view, buffer};
                        };
                        const auto image = [&](id<MTLTexture> view) {
                            return typed ? ResourceUse::ForTexture(view, BufferAccess::Read, MTLStageDispatch)
                                         : ResourceUse{view, BufferAccess::Read, MTLStageDispatch};
                        };
                        const std::array uses{bind(range), bind({range.offset, 64}), bind({range.offset + 64, 64}),
                                              image(texture), image(texel)};
                        encoding.Synchronize(encoder, uses);
                    }
                    const std::chrono::duration<double, std::milli> duration = std::chrono::steady_clock::now() - start;
                    if (repeat >= 2) {
                        std::printf("typed=%d iteration=%d draws=%zu worker_ms=%.6f\n", typed, repeat - 2, draw_count, duration.count());
                    }
                });
                if (scheduler.Finish() != CompletionStatus::Complete) {
                    return 4;
                }
            }
        }
        return !scheduler.Shutdown();
    }
}
