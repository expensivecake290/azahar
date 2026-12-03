# Metaliris release verification

2026-12-02 · Corrected Revision 12

Release acceptance remains pending. The numbered phases and their required
outputs, dependencies, and reopening triggers are tracked in
[progress.json](../progress.json). The [fixture run index](fixture-runs.json)
records commands, exits, and explicit skips from the existing phase fixtures.
An exit of zero can include an explicitly skipped device or display test.

## December 2 verification

| Check | Result |
| --- | --- |
| Default Qt build | Phase 087 isolated the ARC bridge from the shared Objective-C++ precompiled header. Native Metal and Software-only Qt both built and linked with precompiled headers enabled. The native build passed all 19 MSL 4 payload checks. Both configurations passed 50 PICA200 cases with 809 assertions and 66 CTest cases. Five DSP tests skipped in each. [Compiler failure](../087/reopen-native-pch-before.log) · [Phase 087 retest](../087/reopen-native-pch-after.log) |
| Kirby gameplay | The current native Qt app ran Patched Plains Stage 1 at 1× and 4× with Spatial disabled, accepted movement and attacks, and exported screenshots. In the 4× Spatial-enabled map run, the Metal HUD measured a live pass from 240×320 to 286×382. Recorded CPU frame times cover exploratory runs with different input timing and cache conditions. [Gameplay and timing records](current/dec02/kirby-gameplay.json) |
| Kirby graphics defect | A native Metal 4 fixture reproduced incorrect per-vertex quaternion reads on Apple M1 with macOS 27.2. Phase 062 selects the existing native geometry correction on that configuration. The sampled affected pixel remained steady in 32 consecutive 1× synchronous frames and 32 consecutive 4× asynchronous frames. The 4× validation run reported a slow frame sample, and matched performance and wider device coverage are pending. [Attachment and draw evidence](current/dec02/kirby-guest-attachment-trace.json) · [Failing independent oracle](../062/reopen-barycentric-before.log) · [Native route and cache retest](../062/reopen-barycentric-after.log) |
| Hardware retests | Eleven scoped M1 fixtures passed with Metal API Validation. Coverage included Metal 4 capabilities, packed textures, native PICA readback in both compiler modes, per-sample framebuffer feedback, shared-cache transfers, drawable backpressure, cross-queue synchronization, allocator retirement and stream buffers. The exact M1 dependency retests closed Phase 017. [Desktop result index](current/desktop-results.json) |
| Environment | UDP loopback bind, send and receive passed. The optional FFmpeg build still requires 7.x with libavutil 59. The configure attempt detected libavutil 61.1.101. [Host evidence](current/dec02/host-and-dependencies.log) · [Dependency configure](current/dec02/ffmpeg-configure.log) |

## Apple M1 desktop results

The workspace Qt app opened in Cocoa and Dream Team ran on the physical
Apple M1 under macOS 27.2 (26B5086k). An actual Metal 4 compute submission
returned `0x4d544c34`. The mesh and MetalFX Spatial fixtures both produced
the expected red RGBA pixel. The desktop index records 48 phase fixture
suites with successful hardware runs, including corrected retests.
Thirteen of 92 production phases meet their full acceptance criteria.
The other 79 phases retain 109 pending verification entries.
[Device and pixel tests](current/001-desktop.log) ·
[Desktop index](current/desktop-results.json)

| Check | Result |
| --- | --- |
| Cocoa and screenshots | The Metal 4 app presented Dream Team, opened a secondary window in the synchronous 2× profile, exported 400×480 RGB PNGs to both the portable default and a new nested custom directory, and generated a first-frame trace with API Validation enabled. [Screenshots and capture](current/086-screenshot-path-after.log) |
| Dream Team rendering | Phase 035 corrected native raster Y orientation after an asymmetric guest-memory readback failed. The M1 retest passed with clockwise, counterclockwise and disabled culling in both compilation modes. The broad red region disappeared in two 1× synchronous checkpoint samples taken at different frames. [Failing readback](current/035-viewport-before.log) · [Passing readback](current/068-viewport-after.log) · [Dream Team retest](current/dream-team-viewport-retest.log) |
| Packed colors and sprites | Phase 066 corrected the native RGB565, RGBA4 and RGB5A1 layout. Independent M1 fixtures passed exact packed framebuffer words and sprite RGB/alpha in both compilation modes. The Qt app captured the corrected title, airship sprites and opening battle at 1×. [Failing outputs](current/066-packed-color-before.log) · [Framebuffer](current/066-packed-color-after.log) · [Sprite fixture](current/068-packed-color-after.log) · [Gameplay retest](current/dream-team-packed-color-retest.log) |
| Asynchronous compilation and cache | Phase 058 corrected the real title crash during native asynchronous archive capture. Capturing pipeline creation runs on the existing bounded worker with the synchronous Metal 4 call. Shader-source callbacks and noncapturing pipeline callbacks remain asynchronous. The corrected app rendered with a cold and warm cache at 2× with Spatial and split anaglyph windows, saved Metal pipeline archives, exported an 800×960 PNG and shut down cleanly. [Crash controls](current/058-async-capture-before.log) · [Phase 062 fixture](current/062-async-capture-after.log) · [Dream Team retest](current/dream-team-async-capture-retest.log) |
| Pipeline cache compatibility | Version 2 gives the corrected viewport its own native recipe and archive scope. The native cache fixture rejects a version 1 recipe while preserving its bytes, and creates and replays current archives on the M1. [Version-change record](current/057-viewport-cache-before.log) · [Archive retest](current/060-viewport-cache-after.log) |
| Regressions | The current native and Software-only builds each passed 50 PICA200 cases with 809 assertions and 66 CTest tests. Five audio cases skipped. Historical results of 48/801 and 64 remain below. [PICA200](current/pica-current.log) · [CTest](current/ctest-current.log) · [Software CTest](current/software-ctest.log) |
| Exploratory performance | The 1× cold, synchronous run captured 6,074 CPU system-frame processing samples. p50 was 8.18 ms, p95 35.43 ms, and p99 54.74 ms. The 2× cold and warm captures cover startup and title rendering over different durations. A matched exploration run and GPU, peak memory, energy and thermal baselines remain pending. [1× baseline](current/dream-team-1x-baseline.json) · [2× samples](current/dream-team-2x-exploratory-baseline.json) |
| Opening battle slowdown | Live Metal HUD samples at 1× recorded 30 app FPS and 5.10 ms GPU in airship dialogue, then 20 app FPS and 23.25 ms GPU during the boss reveal with validation enabled. The early battle dialogue returned to 30 app FPS. A matched workload and GPU trace are needed to attribute the slowdown. [On-device samples](current/dream-team-packed-color-retest.log) |

## Reproduced checks

| Check | Evidence |
| --- | --- |
| Native Metal 4 core and arm64 Qt application link, 19 exact compiled MSL 4 payloads, CPU compositor checks, zero-device factory rejection | [Native build and link audit](native.log) |
| Qt main-window startup, local UDP bind, graphics API status and cycling, persisted diagnostic settings, and rejection before Core startup with both render targets headless | [Offscreen Qt fixture](qt-offscreen.log) |
| Canonical disk-cache codec, interrupted writes, eight concurrent writers, and host pipeline publication controls | [Disk-cache fixture](sweep/060.log), [Pipeline fixture](sweep/058.log) |
| Shared screenshot storage and request synchronization with two concurrent callers | [Shared screenshot fixture](sweep/091-shared.log) |
| Qt lifecycle host rejection and physical display probe | [Qt surface fixture](sweep/081.log) |

The native run passed 48 PICA200 cases with 801 assertions and 64 CTest
tests. Five audio tests skipped. DSP LLE vs HLE and DSP LLE Sanity need
`<SDMC>/3ds/dspaudio.cdc`. Both SourceStatus cases and AudioTest-BiquadFilter
need `<SDMC>/3ds/dspfirm.cdc`. Supply the appropriate firmware to the test
SDMC and repeat the existing audio tests. [Audio investigation](audio-investigation.log)

Phase 087 was reopened after the Software-only Qt link failed on
`_OBJC_CLASS_$_CAMetalLayer`. Its existing Apple helper now links QuartzCore
directly when the Metaliris backend is disabled. The system QtGui target
also declares Metal as a framework dependency. The Software-only checks
verify that the Azahar build graph and executable omit the Metaliris
renderer, native device enumeration and Metal 4 command and compiler
references. The native check requires its own complete framework closure
and one ARC Qt bridge. [Original link failure](../087/reopen-release-software-link-failure.log)

## Runtime coverage and host restrictions

The restricted shell process reported an empty Metal inventory, a nil
default device, no `xctrace` recording devices, and zero Cocoa screens.
The shell's direct startup reported invalid HIServices connections and
its LaunchServices probe returned `kLSNoExecutableErr`. The logged-in
desktop runs above exercised native startup, GPU work, screenshots and
presentation. The earlier local UDP restriction no longer reproduced.
[Host probe](native-environment.log) · [LaunchServices app probe](launcher-qt.log)

| Outstanding gate | Required environment and trigger |
| --- | --- |
| Device capabilities, command submission, barriers, residency, argument tables, and lifetime | An arm64 macOS 26+ desktop session exposing an Apple Silicon Metal 4 device. Enable Metal API Validation, run the phase-local fixtures, and compare completion, readback, and lifetime assertions. Reopen the phase that owns a failed invariant. |
| Guest shader and geometry parity, texture and framebuffer behavior, native cache and compilation | Run the recorded command, shader, rasterizer, and cache fixtures on that device. Exercise synchronous and asynchronous work, mesh/object and compute routes, both cache states, and independent PICA200 expected results. Reopen on a wrong result, missing draw, invalid resource use, or stale cache reuse. |
| Cocoa startup, CAMetalLayer presentation, dual screens, Spatial, screenshots, and shutdown | Launch the native Qt app from a logged-in desktop with a screen, matching Qt Base and Multimedia, a Metal 4 GPU, and an available UDP bind. Use available display scale and refresh modes and a device supporting Metal 4 MetalFX Spatial for the Spatial output test. Reopen on a device or surface selection, render, pacing, or lifetime mismatch. |
| Optional Qt video dumping | Configure with FFmpeg 7 and libavutil 59.x. This run found libavutil 61.1.101 and CMake stopped at the version requirement. With the matching SDK and a valid Metal 4 title, test menu and queued startup rejection and confirm no output file is created. [Configure attempt](ffmpeg-configure.log) |

## Gameplay and measurements

A local Dream Team cartridge image was exercised. A local Paper Jam image
was located on December 2 and its native gameplay is pending. Repeat a recorded save
and input sequence through exploration
and movement, then battle and transitions. Preserve the title revision,
save checkpoint, input sequence, OS and SDK builds, GPU model, app
revision, and configuration alongside the captures. Start with Dream
Team at 1×, then use higher internal resolution, Spatial off and on,
empty and warm caches, synchronous and asynchronous compilation, and
the dual-screen, split-window and stereoscopic modes. Repeat applicable
cases for Paper Jam and additional available PICA200 workloads. Compare
representative captures with deterministic fixtures, independently
derived output, or the software renderer.

Record average FPS and p50, p95, and p99 frame times for matched input
segments. Include CPU and GPU frame time, stutters, memory footprint and
peak, allocated and resident GPU resources, pipeline latency and cache
hits, submission overhead and synchronization stalls, pass breaks,
bandwidth, energy and thermal behavior, and the Spatial pass cost where
Instruments or GPU counters expose them. Keep pre- and post-correction
captures on the same hardware and verify output parity after any change.
Repeat the remaining scenarios on the physical GPU and record their
individual outcomes in the phase ledgers.
Vulkan serves as the read-only source reference.
