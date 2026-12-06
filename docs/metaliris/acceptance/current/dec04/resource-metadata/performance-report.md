# Metaliris native Metal 4 performance report

The descriptor queue now passes each validated native buffer as its own backing allocation. The scheduler can skip the texture-type lookup for those buffer bindings. Texture and texel views continue to resolve their backing through the scheduler, with the existing range validation, residency and stage-scoped barriers.

The M1 Metal System Trace contained 2,290 worker samples in resource synchronization. Of 4,427 Metal worker samples with resolved stacks, 649 included an Objective-C protocol check beneath synchronization. The production change is confined to [mtl_descriptor_update_queue.mm](../../../../../../src/video_core/renderer_metal/mtl_descriptor_update_queue.mm).

## Apple M1 results

Eight alternating Release fixture runs per path measured a median of **1.105 ms before and 0.167 ms after** for CPU encoding of 2,048 disjoint buffer uses on the same scheduler. The fixture also verified GPU overwrite and readback. This measurement covers the buffer-use loop.

| Gameplay workload | Before mean / p50 / p95 / p99 (ms) | After mean / p50 / p95 / p99 (ms) |
| --- | ---: | ---: |
| New Super Mario Bros. 2, settled World 1 map, 4× | 26.77 / 26.48 / 34.99 / 36.76 | 25.70 / 24.52 / 32.19 / 35.99 |
| Kirby: Planet Robobot, Patched Plains Stage 1, 4× | 32.98 / 32.68 / 40.08 / 52.40 | 33.25 / 32.63 / 40.98 / 62.49 |

The timed runs used arm64 Release builds on macOS 27.2, copied shader caches, asynchronous compilation, VSync on and MetalFX Spatial off. Each comparison uses 300 system-frame samples taken after the scheduled frame readbacks, with Metal API Validation and Instruments recording disabled. The separate 1× Mario scaling control was run with the scheduler-cache trial and had a median of 22.87 ms. The map remained below full speed. That run characterizes the workload's resolution sensitivity under the trial build.

## Candidate discarded

I tried caching resource types and backing identities in the scheduler for each submission. The CPU fixture fell from 1.100 ms to 0.088 ms and the Kirby frames matched. In both optimized Kirby runs, p95 rose above the 40.08 ms baseline, first to 41.58 ms and then to 51.90 ms. I restored the scheduler file to its exact pre-trial state. Git history and the earlier renderer improvements were preserved.

## Correctness and verification

- The retained change matched all 12 composed Kirby frames byte-for-byte.
- The settled Mario comparison matched 0 of 12 entire frames and 0 of 12 lower screens. The largest whole-output difference was 116,104 pixels. The map has independently changing animation between presentations. Exact upper-screen phase alignment remains pending.
- Scheduler, descriptor and render fixtures passed Metal API Validation on physical M1 hardware. They covered explicit and inferred texture-buffer aliases, invalid ranges, GPU readback, immutable generations, render feedback and MSAA.
- PICA200 passed 50 cases with 809 assertions. CTest recorded 66 passes and five audio firmware skips.
- The test build linked native Metal frameworks with Vulkan disabled. The offline Metal compiler component was unavailable. Production host shader payloads were unchanged, and the native descriptor and render fixtures compiled their MSL 4 source on the device.

## Remaining verification

Dense Mario coin, particle and Gold Mario effects, Dream Team and Paper Jam still need matched replays. Cold caches, uncapped gameplay, intermediate resolution scales, physical macOS 26 and other Apple Silicon devices remain open. The existing Kirby cache warmup still processed 580 cached records serially and took over one minute in these runs. Post-change GPU timings, encoder counts, bandwidth, peak memory, energy and thermal comparisons remain unmeasured.

The [machine-readable results](results.json) include source and frame hashes, the captured frame-time distributions and the retained validation records. Git HEAD remained `750b1e080`.
