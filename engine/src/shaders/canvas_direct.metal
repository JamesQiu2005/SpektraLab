// canvas_direct.metal -- the film round the picture, on the direct passes (overscan.cpp).
#include "spk_common.h"
#include "overscan.h"

// `spk_overscan_canvas`, not asking for the gate's outline where it is plainly open or plainly shut.
kernel void spk_canvas_lay(device const float* frame [[buffer(0)]], device const float* P [[buffer(1)]], constant float* near [[buffer(2)]],
                           device packed_float3* out [[buffer(3)]], uint3 at [[thread_position_in_grid]]) {
    const uint cw = uint(P[P_CW]);
    if (at.x >= cw || at.y >= uint(P[P_CH])) return;
    out[at.y * cw + at.x] = packed_float3(canvas_exposure<true>(frame, canvas_to_film(float(at.x), float(at.y), P), P, float2(near[0], near[1])));
}

// A mask's coverage, kept as its root, times its light, added where it lies. at: {the mask's w, h, its place in the plane, the plane's w, h}.
kernel void spk_canvas_ink(device const ushort* mask [[buffer(0)]], constant uint* at [[buffer(1)]], constant float* e [[buffer(2)]],
                           device packed_float3* out [[buffer(3)]], uint3 p [[thread_position_in_grid]]) {
    if (p.x >= at[0] || p.y >= at[1]) return;
    const uint x = p.x + at[2], y = p.y + at[3], o = y * at[4] + x;
    if (x >= at[4] || y >= at[5]) return;
    const float c = float(mask[p.y * at[0] + p.x]) * (1.0f / 65535.0f);
    if (c > 0.0f) out[o] = packed_float3(float3(out[o]) + c * c * float3(e[0], e[1], e[2]));
}
kernel void spk_canvas_clear(device float* out [[buffer(0)]], constant uint* n [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    if (i < n[0]) out[i] = 0.0f;
}

// A halated patch onto the exposure, where it lies. to: {patch w, h, x0, y0, the exposure's w}.
kernel void spk_canvas_add(device const packed_float3* patch [[buffer(0)]], constant uint* to [[buffer(1)]], constant float* k [[buffer(2)]],
                           device packed_float3* exposed [[buffer(3)]], uint3 p [[thread_position_in_grid]]) {
    if (p.x >= to[0] || p.y >= to[1]) return;
    const uint o = (p.y + to[3]) * to[4] + p.x + to[2];
    exposed[o] = packed_float3(float3(exposed[o]) + float3(k[0], k[1], k[2]) * float3(patch[p.y * to[0] + p.x]));
}
