# The remaining non-fan compute route: indexed triangle strips

Date: 2026-11-30
Branch: `mtl-4-backend` (uncommitted)
Hardware: Apple M1, macOS 26, Metal 4
Build: Release arm64, `ENABLE_METAL=ON`, Qt frontend
Scene: Mario & Luigi: Dream Team (USA, Rev 1) cold boot / title screen
(`AZAHAR_LOAD_STATE_SLOT` not set; the temporary profile carrying the gameplay
savestate no longer exists, see Limitations)

## Question

After the fan native-index route, the probe still reported `other=90` non-fan
compute-route draws per 60-frame gameplay window (`compute_route=90`,
`fan=0`). Identify them and decide whether any of them can be removed safely.

## Method

A temporary probe in `RasterizerMetal::State::Draw` logged every draw whose
selected route was not `Vertex`, with:

- selected route, guest topology, primitive, vertex count
- whether the guest draw is indexed and whether the framework's fragment
  feedback is active (`FragmentFeedback`)
- guest VS/GS entry offsets, color/depth physical addresses
- render rectangle and scissor

The probe was removed after the run; nothing in this document depends on it at
runtime.

## What the probe found

In the boot/title run, 6,142 compute-route draws were recorded, and **every
one was the same shape**:

```
COMPUTE route=2 topo=1 prim=3 count=4 guest=1 indexed=1 feedback=0 vs=7fff0000 \
  color=18000000 depth=18300000 rect=0,0 1024x1664 scissor=0,0 960x1280
```

- `route=2` is `PipelineRoute::ComputeExpansion`.
- `topo=1` is `PipelineRegs::TriangleTopology::Strip`.
- Each draw has `count=4` guest vertices, i.e. a quad drawn as one indexed
  triangle strip (two triangles).
- `feedback=0` is `FragmentFeedback::None`; no serial framebuffer feedback.
- `prim=3` is `MTLPrimitiveTypeTriangle`, which `Select` writes for every
  compute-expansion pipeline. `PipelineIndexType` logged as `None` for the same
  reason: the compute branch clears `key.raster.index_type`; the guest draw was
  indexed (`indexed=1`).

Aggregating all 6,142 lines by (route, topology, primitive, count, indexed,
feedback) produced exactly one group: 6,142 × the tuple above.

## Why these are the only candidates

`PipelineCache::Select` is the only producer of a `PipelineShaderRequest`, and
the rasterizer populates it with:

- `programmable_geometry`: false (no `geometry_setup` is ever supplied), so the
  programmable-geometry compute path is dead in this build.
- `force_vertex_expansion`: always false (no caller sets it).
- `order_independent`: always false (no caller sets it).
- `serial_fragment_feedback`: true only when the generated fragment shader
  reports `FragmentFeedback::TextureCopy`.

With those facts, `SelectPipelineGeometry` returns a non-`Vertex` route for a
guest draw only when:

1. the topology is `Strip` and the draw is indexed (the early return, before
   the native fan override), or
2. the fragment shader needs `TextureCopy` feedback (serial per-primitive
   ordering).

A fan with feedback is already excluded by the fan override, and the previous
native-route run had `fan=0` while the 90 remained. The same run reported
`copies=0` and `feedback=0` in the probe counters, and the boot probe observed
no `TextureCopy` draw at all. Case 2 is the only alternative, and nothing in the
measured windows shows feedback or copy activity.

**Conclusion: the 90 non-fan compute-route draws are indexed triangle strips**,
the same class as every compute draw in the boot/title run.

## Why indexed strips take the compute expansion

`PipelineShaderRequest::raster.index_type` is `UInt32` for any indexed guest
draw. PICA's index array has two formats (`regs_pipeline.h`,
`index_array.format`), and `PrepareGuestVertices` reads both, so a guest index
may be a full 32-bit value. PICA treats every index value as data; Metal's
indexed strip primitive restart reserves the maximum value of the index type
(`0xFFFFFFFF` for `MTLIndexTypeUInt32`) as a restart marker. A 32-bit PICA index
of `0xFFFFFFFF` would therefore split the strip on Metal but not on PICA.

The current guard is conservative: it routes **all** indexed strips to the
compute expansion, including the common 16-bit-index case where the uploaded
values are at most `0xFFFF` after the `- first` remap and cannot collide with
the 32-bit restart value.

The expansion path expands each strip into a triangle list in the compute
kernel; `TriangleIndices(Strip)` emits
`(p + (p & 1), p + ((p & 1) ^ 1), p + 2)` for primitive `p`, which is also what
`TriangleVertices(Strip)` produces on the CPU. The expanded list has no
indices, so restart semantics do not apply.

## Can they be removed safely?

Yes, with the same technique already used for fans: generate a triangle-list
index buffer on the CPU and draw it with the native vertex pipeline.

Smallest complete design:

- In `PrepareGeometry`, for a guest indexed strip on the `Vertex` route, emit
  `TriangleVertices(Strip, count, p)` for `p < count - 2`, mapping each source
  position through `guest->indices[position] - guest->first` (the same remap as
  the fan path). Set `geometry.indices` to that list and
  `index_count = count = 3 * (count - 2)`.
- Extend the existing `native_fan_indices` request flag (or rename it to
  `native_topology_indices`) so `SelectPipelineGeometry` returns `Vertex` for an
  indexed strip only when `!programmable_geometry && !serial_fragment_feedback`,
  exactly like the fan override. Keep the current early `Strip && indexed`
  return for the programmable/feedback cases.
- The pipeline's raster primitive must be `MTLPrimitiveTypeTriangle` for the
  generated list rather than `TriangleStrip`; the fan path already draws a
  triangle list with `primitive=Triangle`.

Correctness argument: the generated list is exactly the list the compute
expand kernel writes (`TriangleIndices(Strip)` and `TriangleVertices(Strip)`
agree), the source values are the same remapped guest indices, and triangle
order and winding are unchanged. Because the result is an unindexed-equivalent
triangle list, Metal's restart value is irrelevant. Dynamic state (viewport,
scissor, shader, uniforms) is untouched.

Cost: the guest VS runs once per generated index instead of once per source
vertex. For the observed 4-vertex strips that is 6 invocations instead of 4
(1.5x); the shared-vertex saving is lost.

## Expected benefit

The fan A/B removed 12,024 expansion draws per 60 frames and saved 8.4 ms, or
about 0.70 us per expansion draw (including its two dispatches, encoder and
render-pass break). At the same unit cost:

- 90 draws per 60 frames = 1.5 draws/frame ≈ **1 us/frame**.
- Even if a strip costs ten times a fan draw to expand, the saving stays under
  0.1% of a 16.7 ms frame.

The boot/title run logged 6,142 such draws over several minutes of a scene that
already runs far above the 60 FPS cap, i.e. roughly one strip per frame. The
residual compute encoders are therefore real but not a bottleneck.

## Recommendation

- Identification: indexed triangle strips (4-vertex quads), not feedback and
  not programmable geometry.
- Removal: safe via the triangle-list index route described above; it is a
  small change that mirrors the proven fan route and would take the remaining
  ordinary-guest compute encoders to zero.
- Priority: low. The measured upper bound is on the order of a microsecond per
  frame. The current compute expansion is correct and costs less than 0.1% here,
  so landing the strip route is a structural cleanup, not a speed optimization.
- Do not simply allow native indexed strips without a guard: a 32-bit PICA
  index of `0xFFFFFFFF` is valid data and would trigger Metal primitive
  restart. A guarded native route (16-bit indices, or 32-bit with no
  `0xFFFFFFFF` and `first == 0`) would also be safe and would keep shared
  vertices, but it needs the index width/value check and is more code for the
  same negligible gain.

## Limitations

- The gameplay savestate used for the fan A/B lived in the temporary
  `build-out/user` profile handed over with the app, which is no longer on
  disk. The 90-draw gameplay window could not be re-probed directly this turn.
  The attribution rests on the exhaustive route set above, the boot/title probe
  (6,142 draws, all indexed strips, no feedback), and the previous native run
  counters (`fan=0`, `copies=0`, `feedback=0`).
- Recreating the savestate at the same spot would allow a direct probe showing
  `topo=Strip, indexed=1` for all 90 and a before/after encoder count.
- No code change was landed: the route is safe to remove but the expected gain
  is below measurement noise on the available scene. The temporary probe was
  removed and the build re-verified clean.

## Files

- `src/video_core/renderer_metal/mtl_rasterizer.mm` — probe context and the
  existing fan index generation; probe removed.
- `src/video_core/renderer_metal/mtl_pipeline_cache.h` — `SelectPipelineGeometry`
  and the two non-vertex conditions.
- `src/video_core/renderer_metal/mtl_pipeline_cache.mm` — `Select` request
  population and compute-branch key rewriting.
- `src/video_core/renderer_metal/shader/msl_shader_gen.mm` — `TriangleIndices`
  used by the compute expansion.
- `src/video_core/renderer_metal/shader/msl_shader_gen.h` —
  `TriangleVertices` / `SelectGeometryPath`.
- `src/video_core/pica/regs_pipeline.h` — `index_array.format` and
  `TriangleTopology`.
