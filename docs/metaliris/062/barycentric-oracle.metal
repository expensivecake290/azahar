// Copyright 2026 Azahar Emulator Project
// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

#include <metal_stdlib>
#include <metal_vertex_value>
using namespace metal;

struct VertexOut {
    float4 position [[position, invariant]];
    float4 primary_color [[user(locn1)]];
    float2 texcoord0 [[user(locn2)]];
    float2 texcoord1 [[user(locn3)]];
    float2 texcoord2 [[user(locn4)]];
    float texcoord0_w [[user(locn5)]];
    float4 normquat [[user(locn6)]];
    float3 view [[user(locn7)]];
    float clip_distances [[clip_distance]] [2];
};

inline VertexOut MakeVertex(uint index) {
    constexpr float2 offsets[] = {float2(0, 0), float2(1, 0), float2(0, 1)};
    const uint triangle = index / 3;
    const uint corner = index % 3;
    const float2 origin = float2(triangle % 16, triangle / 16);
    const float w = 1.0f + float(corner) * 0.5f;
    VertexOut out{};
    out.position = float4(((origin + offsets[corner]) * (2.0f / 16.0f) - 1.0f) * w,
                          0.5f * w, w);
    constexpr float4 quaternions[] = {
        float4(0.5, 0.25, 0.25, 0.875),
        float4(-0.25, -0.5, -0.125, -0.875),
        float4(0.125, 0.25, 0.5, 0.875),
    };
    out.normquat = quaternions[corner];
    out.clip_distances[0] = 1;
    out.clip_distances[1] = 0;
    return out;
}

struct FragmentIn {
    float4 position [[position]];
    float4 primary_color [[user(locn1)]];
    float2 texcoord0 [[user(locn2)]];
    float2 texcoord1 [[user(locn3)]];
    float2 texcoord2 [[user(locn4)]];
    float texcoord0_w [[user(locn5)]];
    vertex_value<float4> normquat [[user(locn6)]];
    float3 view [[user(locn7)]];
    float3 barycentric [[barycentric_coord, center_perspective]];
};

fragment float4 raw_vertex_values(FragmentIn in [[stage_in]]) {
    const float4 q0 = in.normquat.get(vertex_index::first);
    const float4 q1 = in.normquat.get(vertex_index::second);
    const float4 q2 = in.normquat.get(vertex_index::third);
    return float4(q0.x, -q1.y, q2.z, 1);
}

fragment float4 corrected_quaternion(FragmentIn in [[stage_in]]) {
    const float4 q0 = in.normquat.get(vertex_index::first);
    const float4 q1 = in.normquat.get(vertex_index::second);
    const float4 q2 = in.normquat.get(vertex_index::third);
    const float4 normquat = q0 * in.barycentric.x +
        (dot(q0, q1) < 0.0f ? -q1 : q1) * in.barycentric.y +
        (dot(q0, q2) < 0.0f ? -q2 : q2) * in.barycentric.z;
    return normalize(normquat) * 0.5 + 0.5;
}

vertex VertexOut fixture_vertex(uint index [[vertex_id]]) {
    return MakeVertex(index);
}

vertex VertexOut corrected_vertex(uint index [[vertex_id]]) {
    auto out = MakeVertex(index);
    if (index % 3 == 1) {
        out.normquat = -out.normquat;
    }
    return out;
}

struct ReferenceIn {
    float4 position [[position]];
    float4 normquat [[user(locn6)]];
};

fragment float4 quaternion_reference(ReferenceIn in [[stage_in]]) {
    return normalize(in.normquat) * 0.5f + 0.5f;
}
