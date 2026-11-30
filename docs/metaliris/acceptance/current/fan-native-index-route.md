# Triangle fans: native index route instead of per-draw transform/expansion

Date: 2026-11-30
Branch: `mtl-4-backend` (uncommitted)
Hardware: Apple M1, macOS 26, Metal 4, validation layer off for the A/B runs
Scene: Mario & Luigi: Dream Team (USA, Rev 1), committed savestate slot 1
(`AZAHAR_LOAD_STATE_SLOT=1`), 601x642 drawable, 60-frame probe windows

## Question

The previous investigation targeted the mesh/object route: each mesh draw runs a
vertex-transform kernel and an expansion kernel in one compute encoder, which also
ends the current render pass. The proposal was to inline the guest vertex shader
into the object/mesh shader so the compute encoder disappears.

## Finding: the mesh route is not used on this device

The M1 supports barycentric coordinates (`barycentrics=1`, `raster_order_groups=1`),
so `SelectGeometryPath` returns the native `Vertex` route for every non-fan draw,
including all lighting draws. Across every 60-frame window of the savestate scene the
probe recorded `mesh=0`: the mesh route never ran. Removing the mesh object's compute
encoder could not have removed the observed per-draw encoders.

The encoder cost comes from **triangle fans**. Metal has no fan topology, so fans fall
back to `ComputeExpansion`: one compute encoder per draw containing the transform
dispatch and the expand dispatch, followed by a render pass break.

Baseline probe, heavy gameplay window (`ms` = wall time between presents, vsync off):

```
frames=1500 draws=18726 vertex=6702 mesh=0 compute_route=12024 fan=11934 other=90 \
  geom=24048 compute_enc=12084 render_enc=12232 copies=0 uploads=0 feedback=0 ms=25.50
frames=1440 draws=22887 vertex=12084 mesh=0 compute_route=10803 fan=10713 other=90 \
  geom=21606 compute_enc=10832 render_enc=10982 copies=0 uploads=0 feedback=0 ms=25.10
```

`geom` is exactly twice `compute_route`: every expansion draw records transform +
expand. `compute_enc` tracks the expansion draws one-for-one. The remaining
`other=90` compute-route draws per window are non-fan (programmable geometry or the
software-vertex batch path) and are not affected by this change.

## Design

Draw guest fans as an indexed triangle list on the existing native `Vertex` route.

- `RasterizerMetal::State::PrepareGeometry` (`mtl_rasterizer.mm`): for a guest fan,
  generate the triangle list `(0, i+1, i+2)` for `i < count-2`, mapping through
  `guest->indices - guest->first` when the guest draw is indexed, and upload it to the
  stream buffer. `geometry.index_count`/`geometry.count` become the index count.
- `PipelineShaderRequest::native_fan_indices` is set for every guest draw;
  `SelectPipelineGeometry` returns `GeometryPath::Vertex` for a fan when it is set.
- `ValidateKey` (`mtl_graphics_pipeline.mm`): the previous "PICA triangle fans require
  native mesh or compute expansion" rejection is removed, because a fan on the vertex
  route now always carries the renderer-generated index buffer.
- `Draw` still early-returns when `PrimitiveCount(Fan, count)` is zero, so the fan path
  is only entered with at least one triangle; the generated list is never empty.

This is the smallest change that removes the encoder: it reuses the existing vertex
pipeline, stage-in layout, uniform binding and indexed draw path. No shader, pipeline
key or descriptor changes are involved.

### Correctness

- Triangle order and winding match the previous expansion exactly:
  `TriangleVertices(Fan)`/`TriangleIndices(Fan)` both emit `(0, i+1, i+2)`, which is
  what the compute expand kernel emitted. Culling, depth order and blending order are
  unchanged.
- The same guest vertex shader, attributes, uniforms and viewport scissor are used;
  only the invocation count changes (once per index instead of once per source vertex).
- Indexed guest fans use the same `- first` remap as the existing indexed vertex path.
- PICA primitive-restart behaviour is unchanged from the expansion path (neither path
  adds restart handling).

### Removed per fan draw

- One compute encoder and the compute-to-render barrier, i.e. the render-pass break.
- Two compute dispatches (transform, expand).
- The `TransformedVertex` and `ExpandedVertex` stream/transient buffers and their
  write/read traffic.

### Cost

The guest vertex shader now runs once per triangle index (`3*(n-2)`) instead of once
per source vertex (`n`): 1.5x for a quad, 1.8x for a 5-vertex fan, approaching 3x for
large fans. Shared vertices are re-shaded. On this scene the removed encoders and
buffer traffic dominate: frame time dropped even though the VS work increased.

## Measurement

Same savestate, same capture frames, vsync disabled for both runs:

| Window | Fan draws | Compute enc. | Render enc. | ms/frame |
|---|---|---|---|---|
| baseline (expansion) | 11,934 | 12,084 | 12,232 | 25.50 |
| baseline (expansion) | 10,713 | 10,832 | 10,982 | 25.10 |
| native index route | 0 | 150 | 300 | 16.71 |
| native index route | 0 | 150 | 300 | 16.70 |

The native run is capped by the emulator's 60 FPS target, so 16.7 ms is an upper bound
on its frame time; the improvement is at least 35% in the heavy window. The `other=90`
compute-route draws remain in both runs and account for the residual compute encoders.
The user ran both builds on the same scene and reported the native route felt smoother.

## Verification

- `zsh docs/metaliris/029/verify.sh <build> <scratch>`: PASS (Metal API validation on),
  covering render passes, feedback, rectangular clear and MSAA resolve.
- `zsh docs/metaliris/028/verify.sh <build> <scratch>`: PASS (contract test; the `rg`
  scan step used the local `grep -iE` shim because ripgrep is not installed).
- `bin/Release/tests "[video_core]"`: 50 cases, 809 assertions, pass.
- Clean rebuild after removing all temporary instrumentation.

## Limitations

- Pixel-exact A/B on this savestate is not possible: the scene animates, and two runs
  of the *same* build differ by as much as the A/B. Frame 120, baseline vs native:
  254,089 differing pixels, max channel delta 27; baseline vs a second baseline run:
  304,757 differing pixels, max delta 36. The frames are structurally identical to the
  eye, but no per-pixel equality claim is made.
- The mesh route remains unused on this hardware; the mesh object-shader inline design
  is therefore not implemented or measured, and is unnecessary for this scene.
- Non-guest (`guest == nullptr`) fan batches still take the mesh/compute route.
- Fan index generation is per draw on the CPU (three `u32` per triangle); its cost was
  not isolated, but it is a stream-buffer memcpy of a few dozen bytes per fan here.
- The A/B runs did not enable `MTL_DEBUG_LAYER`; the validation-enabled run of the
  fixtures (029) passed.

## Files

- `src/video_core/renderer_metal/mtl_rasterizer.mm`
- `src/video_core/renderer_metal/mtl_pipeline_cache.h`
- `src/video_core/renderer_metal/mtl_pipeline_cache.mm`
- `src/video_core/renderer_metal/mtl_graphics_pipeline.mm`
