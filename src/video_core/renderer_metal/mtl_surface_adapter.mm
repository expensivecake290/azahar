// Copyright 2026 Azahar Emulator Project
// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CATransaction.h>
#include <dispatch/dispatch.h>

#include <atomic>
#include <cmath>
#include <cstdlib>
#include <utility>
#include "common/logging/log.h"
#include "video_core/renderer_metal/mtl_platform.h"
#include "video_core/renderer_metal/mtl_surface_adapter.h"

/// A Qt render view is layer-backed by AppKit with a private QContainerLayer, so assigning a
/// CAMetalLayer to the host view is ignored. Host the Metal layer in a dedicated layer-backed
/// subview instead and let AppKit composite it above the Qt container layer.
@interface MetalirisLayerView : NSView
@end

@implementation MetalirisLayerView

- (CALayer*)makeBackingLayer {
    return [CAMetalLayer layer];
}

- (NSView*)hitTest:(NSPoint)point {
    (void)point;
    return nil;
}

- (BOOL)isOpaque {
    return YES;
}

@end

namespace Metal {
namespace {

double RefreshRate(NSScreen* screen) {
    if (!screen) {
        return 0.;
    }
    NSNumber* display = screen.deviceDescription[@"NSScreenNumber"];
    if (display) {
        if (auto mode = CGDisplayCopyDisplayMode(display.unsignedIntValue)) {
            const double rate = CGDisplayModeGetRefreshRate(mode);
            CGDisplayModeRelease(mode);
            if (std::isfinite(rate) && rate > 0.) {
                return rate;
            }
        }
    }
    return static_cast<double>(std::max<NSInteger>(0, screen.maximumFramesPerSecond));
}

} // Anonymous namespace

struct SurfaceAdapter::State {
    void Disconnect() {
        auto* attached = metal_view;
        if (attached) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            [attached removeFromSuperview];
            [CATransaction commit];
        }

        view = nil;
        metal_view = nil;
        layer = nil;
        owner.reset();
    }

    __weak NSView* view = nil;
    NSView* metal_view = nil;
    CAMetalLayer* layer = nil;
    std::shared_ptr<void> owner;
};

SurfaceAdapter::SurfaceAdapter() : state(std::make_shared<State>()) {}

SurfaceAdapter::~SurfaceAdapter() {
    if ([NSThread isMainThread]) {
        state->Disconnect();
        return;
    }
    const auto cleanup = std::move(state);
    dispatch_async(dispatch_get_main_queue(), ^{
      cleanup->Disconnect();
    });
}

bool SurfaceAdapter::Attach(void* native_view) {
    if (![NSThread isMainThread] || !native_view) {
        return false;
    }
    id candidate = (__bridge id)native_view;
    if (![candidate isKindOfClass:NSView.class]) {
        return false;
    }
    NSView* view = candidate;
    if (state->view == view && state->metal_view && state->metal_view.superview == view &&
        state->metal_view.layer == state->layer) {
        return true;
    }

    state->Disconnect();
    auto* metal_view = [[MetalirisLayerView alloc] initWithFrame:view.bounds];
    metal_view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    metal_view.wantsLayer = YES;
    auto* metal_layer = metal_view.layer;
    if (![metal_layer isKindOfClass:CAMetalLayer.class]) {
        [metal_view removeFromSuperview];
        return false;
    }
    auto owner = RetainLayer((CAMetalLayer*)metal_layer);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [view addSubview:metal_view positioned:NSWindowAbove relativeTo:nil];
    [CATransaction commit];
    state->view = view;
    state->metal_view = metal_view;
    state->layer = (CAMetalLayer*)metal_layer;
    state->owner = std::move(owner);
    return true;
}

std::optional<Frontend::EmuWindow::NativeSurface> SurfaceAdapter::Capture(
    SurfaceOptions options) const {
    if (![NSThread isMainThread]) {
        return std::nullopt;
    }
    Frontend::EmuWindow::NativeSurface result{
        .fullscreen = options.fullscreen,
        .portrait = options.portrait,
        .suspended = options.suspended,
    };
    auto* view = state->view;
    auto* metal_view = state->metal_view;
    if (!view || !metal_view) {
        return result;
    }
    if (metal_view.superview != view || metal_view.layer != state->layer) {
        return std::nullopt;
    }

    auto* window = view.window;
    const auto bounds = [view convertRectToBacking:view.bounds];
    const auto extent = DrawableExtentForBackingSize(bounds.size.width, bounds.size.height);
    const auto scale = window ? window.backingScaleFactor : state->layer.contentsScale;
    if (!extent || !std::isfinite(scale) || scale <= 0. ||
        scale > std::numeric_limits<f32>::max()) {
        return std::nullopt;
    }
    result.handle = state->owner;
    result.width = extent->width;
    result.height = extent->height;
    result.scale = static_cast<f32>(scale);
    result.refresh_rate = RefreshRate(window.screen);
    result.fullscreen |= (window.styleMask & NSWindowStyleMaskFullScreen) != 0;
    result.suspended |= !window || !window.visible || window.miniaturized ||
                        [metal_view isHiddenOrHasHiddenAncestor] || !extent->width;
    return result;
}

bool SurfaceAdapter::Detach() {
    if (![NSThread isMainThread]) {
        return false;
    }
    state->Disconnect();
    return true;
}

} // namespace Metal
