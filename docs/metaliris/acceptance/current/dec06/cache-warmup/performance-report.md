# Metaliris native Metal 4 shader-cache warmup

Title-cache warmup now keeps multiple Metal pipeline jobs in flight when asynchronous shader compilation is enabled. Previously, the loading thread waited for each recipe before admitting the next one, even with two compiler workers configured. The queue stays within the configured worker and job limits. It reports progress in record order on the loading thread and stops admitting work on cancellation. The production change is confined to [mtl_pipeline_cache.mm](../../../../../../src/video_core/renderer_metal/mtl_pipeline_cache.mm).

## Apple M1 results

| Shader-cache workload | Serial | Bounded concurrency | Warmup reduction |
| --- | ---: | ---: | ---: |
| 64 recipe-cache misses, serial first | 14.91 s | 8.81 s | 41% |
| 64 recipe-cache misses, concurrent first | 14.51 s | 8.89 s | 39% |
| 580 records, existing native archive and warmed system cache | 343 ms | 244 ms | |

All 64 records completed with zero failures in each miss run. Each run used the same sampled Kirby: Planet Robobot recipe structures in a fresh directory with no native archives. Each controlled run used a distinct shader source identity to avoid inheriting the preceding run's system compiler results. The interval covers title-cache loading and compilation. Native archive saves took another 135–146 ms in the miss runs.

The first serial launch took 80.45 seconds for 580 records. Both builds later finished the archive-backed workload in under half a second after the system cache had warmed. The first result had uncontrolled system cache state and was excluded from the speedup estimate.

## Gameplay and correctness

On Apple M1 with macOS 27.2, Kirby's Patched Plains Stage 1 replay matched all 12 composed frames byte-for-byte at 4× internal resolution. Both builds used the same checkpoint, asynchronous shaders, VSync, and MetalFX Spatial off.

| System frame time across 300 samples | Serial warmup build | Bounded warmup build |
| --- | ---: | ---: |
| Median | 32.63 ms | 33.35 ms |
| 95th percentile | 40.98 ms | 46.98 ms |
| 99th percentile | 62.49 ms | 56.47 ms |

These desktop sessions were recorded on different days and the percentiles moved in both directions. The replay verifies the captured output and establishes no steady-gameplay speedup. The optimized 4× replay remained below full emulation speed.

- The Phase 062 fixture passed concurrent work admission, ordered callbacks, cancellation and retry. Metal API Validation on the physical M1 passed native pipeline compilation, archive creation and replay, and GPU draw readback.
- PICA200 passed 50 cases with 809 assertions. CTest passed 66 tests with five audio firmware skips.
- The arm64 Release build used native Metal 4 with Vulkan disabled. The offline Metal Toolchain component was unavailable, so the build reused the existing host shader payloads. The device fixture compiled and exercised the tested shaders on the M1.

The [machine-readable results](results.json) include the timing runs, frame hashes, and source revisions. Git HEAD remained `750b1e080`.
