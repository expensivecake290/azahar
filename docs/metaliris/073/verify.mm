#import <AppKit/AppKit.h>

#include <array>
#include <cassert>
#include <chrono>
#include <cstdio>
#include "core/frontend/emu_window.h"
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_present_window.h"

using namespace Metal;

namespace {

class Window final : public Frontend::EmuWindow {
public:
    using EmuWindow::PublishNativeSurface;

    void PollEvents() override {}
};

void CheckMargins() {
    Layout::FramebufferLayout layout{};
    layout.width = 3420;
    layout.height = 2084;
    layout.top_screen_enabled = true;
    layout.top_screen = {842, 0, 2578, 1042};
    layout.bottom_screen_enabled = true;
    layout.bottom_screen = {1016, 1042, 2405, 2084};
    layout.render_3d_mode = Settings::StereoRenderOption::Off;
    assert(PresentationInset(layout) == 832);
    layout.render_3d_mode = Settings::StereoRenderOption::SideBySide;
    assert(PresentationInset(layout) == 0);
    layout.render_3d_mode = Settings::StereoRenderOption::Off;
    layout.additional_screen_enabled = true;
    layout.additional_screen = {12, 0, 442, 240};
    assert(PresentationInset(layout) == 0);
    layout.additional_screen_enabled = false;
    layout.bottom_screen.right = layout.width - 512;
    assert(PresentationInset(layout) == 448); // Leave a guard texel at the right edge.
    layout.bottom_screen.right = layout.width + 1;
    assert(PresentationInset(layout) == 0);
    layout.bottom_screen_enabled = false;
    layout.top_screen_enabled = false;
    assert(PresentationInset(layout) == 0);
    std::puts("PASS aligned margins, asymmetric layouts, additional screens and stereo fallback");
}

void CheckPresent(bool asynchronous) {
    Window window;
    Instance instance(0, false);
    Scheduler rendering(instance.GetContext());
    MemoryBudget budget(64 * 1024 * 1024);
    MemoryAllocator allocator(instance.GetDevice(), budget);
    RenderManager passes(instance, rendering, allocator);
    PresentWindow present(window, instance, rendering, budget, asynchronous);
    constexpr VideoCore::Extent extent{9, 7};

    std::array<std::optional<PresentWindow::Frame>, PresentWindow::FrameCount> held;
    for (auto& frame : held) {
        frame = present.GetRenderFrame(extent);
        assert(frame && frame->Extent().width == 9 && frame->Texture());
    }
    assert(held[0]->Texture() != held[1]->Texture() && held[0]->Texture() != held[2]->Texture());
    assert(!present.GetRenderFrame(extent, 1, std::chrono::steady_clock::now()));
    // Return one rendered image for reuse and keep a second frame checked out.
    held[1]->Retain(rendering);
    passes.BeginRendering(held[1]->MakePass(MTLClearColorMake(0, 0, 0, 1)));
    passes.EndRendering();
    assert(present.Present(std::move(*held[1]), rendering.Flush()));
    assert(present.WaitPresent(std::chrono::steady_clock::now() + std::chrono::seconds(20)) ==
           CompletionStatus::Complete);
    held[0].reset();
    const auto with_spare = budget.GetUsage().physical_used;
    const auto held_image = held[2]->Texture();
    for (int i = 0; i < 200; ++i) {
        assert(present.GetRenderFrame(extent, 1, std::chrono::steady_clock::now()));
    }
    assert(budget.GetUsage().physical_used < with_spare && held[2]->Texture() == held_image);
    held[0] = present.GetRenderFrame(extent);
    held[1] = present.GetRenderFrame(extent);
    assert(held[0] && held[1] && held[1]->Texture() != held_image);
    assert(!present.GetRenderFrame(extent, 1, std::chrono::steady_clock::now()));
    held = {};
    assert(!present.GetRenderFrame({0, 7}));
    assert(!present.GetRenderFrame(extent, 3));
    assert(!present.Present(std::move(*present.GetRenderFrame(extent)), 0));

    const u32 samples = instance.SupportsSampleCount(4) ? 4 : 1;
    auto frame = present.GetRenderFrame(extent, samples);
    assert(frame && frame->Samples() == samples);
    const auto pass = frame->MakePass(MTLClearColorMake(0.25, 0.50, 0.75, 1));
    assert(pass.color.target.texture && frame->Texture().sampleCount == 1);
    if (samples > 1) {
        assert(pass.color.resolve.texture == frame->Texture() &&
               pass.color.store_action == MTLStoreActionMultisampleResolve);
    }
    frame->Retain(rendering);
    passes.BeginRendering(pass);
    passes.EndRendering();

    constexpr std::size_t pitch = 256;
    const BufferRange range{0, pitch * extent.height};
    auto host = allocator.AllocateBuffer(range.length, MemoryPool::Readback);
    auto source = frame->Texture();
    rendering.Record([host = host.AcquireGPUAccess(range, BufferAccess::Write), source,
                      range](EncodingContext& context) mutable {
        auto encoder = CheckResource([context.GetCommandBuffer() computeCommandEncoder],
                                     "Read the real Metal frame resolve");
        const std::array uses{
            ResourceUse{source, BufferAccess::Read, MTLStageBlit},
            ResourceUse{host.GetBuffer(), BufferAccess::Write, MTLStageBlit, range}};
        context.Synchronize(encoder, uses);
        [encoder copyFromTexture:source
                         sourceSlice:0
                         sourceLevel:0
                        sourceOrigin:MTLOriginMake(0, 0, 0)
                          sourceSize:MTLSizeMake(9, 7, 1)
                            toBuffer:host.GetBuffer()
                   destinationOffset:range.offset
              destinationBytesPerRow:pitch
            destinationBytesPerImage:range.length];
        context.Retain(std::move(host));
        context.EndPass(encoder);
    });
    assert(present.Present(std::move(*frame), rendering.Flush()));
    assert(present.WaitPresent(std::chrono::steady_clock::now() + std::chrono::seconds(20)) ==
           CompletionStatus::Complete);
    {
        const auto read = host.MapRead(range);
        for (u32 y = 0; y < extent.height; ++y) {
            for (u32 x = 0; x < extent.width; ++x) {
                const auto color = read.Bytes().subspan(y * pitch + x * 4, 4);
                assert(std::to_integer<u8>(color[0]) == 191);
                assert(std::to_integer<u8>(color[1]) == 128);
                assert(std::to_integer<u8>(color[2]) == 64);
                assert(std::to_integer<u8>(color[3]) == 255);
            }
        }
    }

    [NSApplication sharedApplication];
    NSWindow* display = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 80, 64)
                                                    styleMask:NSWindowStyleMaskBorderless
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
    display.contentView.wantsLayer = YES;
    CAMetalLayer* layer = [CAMetalLayer layer];
    display.contentView.layer = layer;
    [display orderFront:nil];
    Frontend::EmuWindow::NativeSurface surface{
        .handle = RetainLayer(layer), .width = 17, .height = 11, .scale = 1, .refresh_rate = 60};
    assert(window.PublishNativeSurface(surface, Layout::DefaultFrameLayout(17, 11, false, false)));
    present.NotifySurfaceChanged();
    for (const auto size : {extent, VideoCore::Extent{17, 11}}) {
        auto onscreen = present.GetRenderFrame(size);
        assert(onscreen);
        onscreen->Retain(rendering);
        passes.BeginRendering(onscreen->MakePass(MTLClearColorMake(0, 1, 0, 1)));
        passes.EndRendering();
        assert(present.Present(std::move(*onscreen), rendering.Flush()));
    }
    // Exercise a 1:1 inset frame and a frame whose canvas changed size in flight.
    for (const auto size : {VideoCore::Extent{9, 11}, extent}) {
        auto cropped = present.GetRenderFrame(size);
        assert(cropped);
        cropped->Retain(rendering);
        passes.BeginRendering(cropped->MakePass(MTLClearColorMake(0, 1, 0, 1)));
        passes.EndRendering();
        assert(present.Present(std::move(*cropped), rendering.Flush(),
                               {4, MTLClearColorMake(0.25, 0.5, 0.75, 1)}));
    }
    assert(present.WaitPresent(std::chrono::steady_clock::now() + std::chrono::seconds(20)) ==
           CompletionStatus::Complete);
    assert(layer.drawableSize.width == 17 && layer.drawableSize.height == 11);

    // Black side bars may be supplied by the compositor at native size. A HUD
    // needs the right bar in the drawable. Resizing and custom colors need both.
    const auto present_inset = [&](VideoCore::Extent size, MTLClearColor color) {
        auto cropped = present.GetRenderFrame(size);
        assert(cropped);
        cropped->Retain(rendering);
        passes.BeginRendering(cropped->MakePass(MTLClearColorMake(0, 1, 0, 1)));
        passes.EndRendering();
        assert(present.Present(std::move(*cropped), rendering.Flush(), {4, color}));
        assert(present.WaitPresent(std::chrono::steady_clock::now() + std::chrono::seconds(20)) ==
               CompletionStatus::Complete);
    };
    const auto black = MTLClearColorMake(0, 0, 0, 1);
    present_inset({9, 11}, black);
    const bool right = [layer.contentsGravity isEqualToString:kCAGravityRight];
    assert(layer.drawableSize.width == (right ? 13 : 9) && layer.drawableSize.height == 11);
    assert(layer.backgroundColor && layer.maximumDrawableCount == 3);
    present_inset({9, 11}, MTLClearColorMake(0.25, 0.5, 0.75, 1));
    assert(layer.drawableSize.width == 17);
    present_inset(extent, black);
    assert(layer.drawableSize.width == 17 && layer.drawableSize.height == 11);

    surface.suspended = true;
    assert(window.PublishNativeSurface(surface, Layout::DefaultFrameLayout(17, 11, false, false)));
    present.NotifySurfaceChanged();
    auto final = present.GetRenderFrame(extent);
    assert(final);
    final->Retain(rendering);
    passes.BeginRendering(final->MakePass(MTLClearColorMake(1, 0, 1, 1)));
    passes.EndRendering();
    assert(present.Present(std::move(*final), rendering.Flush()));
    present.Close();
    assert(!present.GetRenderFrame(extent));
    assert(!rendering.GetFault());
    [display orderOut:nil];
    std::printf("PASS physical frame pool, resolve, headless, scaled and matched surface with %s "
                "worker mode\n",
                asynchronous ? "asynchronous" : "synchronous");
}

} // Anonymous namespace

int main() {
    @autoreleasepool {
        auto device = MTLCreateSystemDefaultDevice();
        if (!device || ![device supportsFamily:MTLGPUFamilyMetal4]) {
            std::puts("PENDING physical Metal 4 frame pool, native color resolve, copy/scale and "
                      "worker lifecycle");
            return 2;
        }
        CheckMargins();
        CheckPresent(false);
        CheckPresent(true);
    }
}
