// overscan.metal -- RFC-032 §26-§27: the film outside the frame, as exposure.
//
// All three kernels read one parameter block `P` (floats; layout in
// `overscan.cpp`, `enum OsP`, which is the single source of the indices).
// Geometry is in film millimetres: `s` along the film, `t` across it, `t = 0`
// at the film's first long edge. A canvas pixel maps to film coordinates
// through the scan registration (a rotation and an offset), so the film --
// gate, perforations, edge print -- can sit a hair off square in the output,
// as it does in a real scan.
#include "overscan.h"

// ① + ② + the fog of ③: raw exposure on the film canvas.
kernel void spk_overscan_canvas(device const float* frame [[buffer(0)]],
                                device const float* P [[buffer(1)]],
                                device const uint* n [[buffer(2)]],
                                device float* out [[buffer(3)]],
                                uint3 tid [[thread_position_in_grid]]) {
    const uint i = tid.x;
    if (i >= n[0]) return;
    const uint cw = uint(P[P_CW]);
    const float2 st = canvas_to_film(float(i % cw), float(i / cw), P);
    const float3 e = canvas_exposure<false>(frame, st, P, float2(0.0f));
    out[3u * i] = e.x;
    out[3u * i + 1u] = e.y;
    out[3u * i + 2u] = e.z;
}

// API-SPEC §21.1: a leak with the film edge off. The frame is laid over the
// format's nominal gate (P_GS0..P_GH, P_PX, P_VERTICAL as the canvas kernel
// samples a frame), each pixel takes its film position, and the leak there
// is added to it. P_CW is the frame's width (the canvas is not banded).
kernel void spk_leak_frame(device const float* frame [[buffer(0)]],
                           device const float* P [[buffer(1)]],
                           device const uint* n [[buffer(2)]],
                           device float* out [[buffer(3)]],
                           uint3 tid [[thread_position_in_grid]]) {
    const uint i = tid.x;
    if (i >= n[0]) return;
    const uint cw = uint(P[P_CW]);
    const float x = float(i % cw), y = float(i / cw), px = P[P_PX];
    float2 st;
    if (P[P_VERTICAL] < 0.5f) st = float2(P[P_GS0] + (x + 0.5f) * px, P[P_GT0] + (y + 0.5f) * px);
    else                      st = float2(P[P_GS0] + (y + 0.5f) * px, P[P_GT0] + P[P_GH] - (x + 0.5f) * px);
    const float3 e = float3(frame[3u * i], frame[3u * i + 1u], frame[3u * i + 2u]) + leak_field(st, P);
    out[3u * i] = e.x;
    out[3u * i + 1u] = e.y;
    out[3u * i + 2u] = e.z;
}

// ③: a rasterised imprint (coverage, canvas-aligned) added as exposure.
// M = {x0, y0, mw, mh, cw, ch, e_r, e_g, e_b}.
kernel void spk_overscan_add_mask(device const float* mask [[buffer(0)]],
                                  device const float* M [[buffer(1)]],
                                  device const uint* n [[buffer(2)]],
                                  device float* canvas [[buffer(3)]],
                                  uint3 tid [[thread_position_in_grid]]) {
    const uint i = tid.x;
    if (i >= n[0]) return;
    const uint mw = uint(M[2]);
    const int x = int(M[0]) + int(i % mw), y = int(M[1]) + int(i / mw);
    if (x < 0 || y < 0 || x >= int(M[4]) || y >= int(M[5])) return;
    const float c = mask[i];
    if (c <= 0.0f) return;
    const uint o = 3u * (uint(y) * uint(M[4]) + uint(x));
    canvas[o] += c * M[6];
    canvas[o + 1u] += c * M[7];
    canvas[o + 2u] += c * M[8];
}

// API-SPEC §25 (2026-11-16): the print's Extended Dynamic Range on the
// picture alone. Under a film edge the canvas is the film: EDR's curve laid on
// all of it crushed the rebate and ringed every clear hole. Two kernels and a
// blur (`Pipeline::node_edr`):
//
//  1. `spk_overscan_picture_weight`: where the picture was exposed -- the gate's
//     coverage, the same `cov` at the same film position (a pair's second
//     exposure, a cine film's neighbours) as `spk_overscan_canvas`, which this
//     must follow statement for statement. Three equal channels, for the blur.
//  2. That coverage blurred by the blurs the picture's own edge went through
//     (the camera's lens blur, halation's scatter core, the scanner's blur), so
//     the weight falls off where the picture's light does: the gate's soft edge
//     as it is seen, not its geometric penumbra alone (a step a pixel wide there
//     was a line on a bright edge and a seam on a dark one).
//  3. `spk_edr_weighted`: that weight times the film's presence (`film_alpha`,
//     after the blur: the holes are the scan's light, laid after its blur with
//     their own measured edge), and the pixel's EDR print mixed over its print
//     without EDR by it -- EDR's to the bit where the weight is 1 (`spk_edr`'s
//     arithmetic, statement for statement), the input untouched where it is 0.
kernel void spk_overscan_picture_weight(device const float* P [[buffer(0)]],
                                        device const uint* n [[buffer(1)]],
                                        device float* out [[buffer(2)]],
                                        uint3 tid [[thread_position_in_grid]]) {
    const uint i = tid.x;
    if (i >= n[0]) return;
    const uint cw = uint(P[P_CW]);
    const float2 st = canvas_to_film(float(i % cw), float(i / cw), P);
    float cov = 0.0f;
    if (P[P_CARRIER] > 1.5f || (st.y >= 0.0f && st.y <= P[P_FILM_W])) {
        float2 sg = st;
        if (P[P_PAIR_ADV] > 0.0f && st.x > P[P_GS0] + 0.5f * (P[P_GW] + P[P_PAIR_ADV])) sg.x -= P[P_PAIR_ADV];
        if (P[P_NB_NEXT] > 0.0f) {
            const float mid = P[P_GS0] + 0.5f * P[P_GW];
            if (st.x > mid + 0.5f * P[P_NB_NEXT])      sg.x -= P[P_NB_NEXT];
            else if (st.x < mid - 0.5f * P[P_NB_PREV]) sg.x += P[P_NB_PREV];
        }
        cov = penumbra(gate_sdf(sg, P), P[P_PENUMBRA]);
    }
    out[3u * i] = cov;
    out[3u * i + 1u] = cov;
    out[3u * i + 2u] = cov;
}

kernel void spk_edr_weighted(device const float* rgb [[buffer(0)]],
                             device const float* p [[buffer(1)]],
                             device const float* lut [[buffer(2)]],
                             device const uint* n [[buffer(3)]],
                             device const float* w [[buffer(4)]],
                             device const float* P [[buffer(5)]],
                             device float* out [[buffer(6)]],
                             uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    if (i >= n[0]) return;
    float r = rgb[3u * i], g = rgb[3u * i + 1u], b = rgb[3u * i + 2u];
    // A blur of ones is one only to its rounding: within a millionth, the picture's (or the edge's) own.
    float k = w[3u * i];
    k = k >= 1.0f - 1e-6f ? 1.0f : k;
    if (k > 1e-6f) {
        const uint cw = uint(P[P_CW]);
        k *= film_alpha(canvas_to_film(float(i % cw), float(i / cw), P), P);
    }
    if (k <= 1e-6f) { out[3u * i] = r; out[3u * i + 1u] = g; out[3u * i + 2u] = b; return; }
    float y = max(p[0] * r + p[1] * g + p[2] * b, 0.0f);
    float toe = p[5], shoulder = p[6];
    float mapped = y;
    if (y > 0.0f && (y < toe || y > shoulder)) {
        uint count = max(uint(p[7]), 2u);
        float u = clamp((log2(y) - p[3]) * p[4], 0.0f, 1.0f) * float(count - 1u);
        uint i0 = min(uint(floor(u)), count - 2u);
        float t = u - float(i0);
        mapped = exp2(mix(lut[i0], lut[i0 + 1u], t));
    }
    float scale = mapped / (y + 1e-10f);
    if (k >= 1.0f) { out[3u * i] = r * scale; out[3u * i + 1u] = g * scale; out[3u * i + 2u] = b * scale; return; }
    out[3u * i] = r + (r * scale - r) * k;
    out[3u * i + 1u] = g + (g * scale - g) * k;
    out[3u * i + 2u] = b + (b * scale - b) * k;
}

// ④: where there is no film -- the perforations, and outside the strip --
// the negative's density goes to the cmy that cancels this film's base, so
// the enlarger or the scanner sees clear light.
kernel void spk_overscan_film_present(device const float* cmy [[buffer(0)]],
                                      device const float* P [[buffer(1)]],
                                      device const uint* n [[buffer(2)]],
                                      device float* out [[buffer(3)]],
                                      uint3 tid [[thread_position_in_grid]]) {
    const uint i = tid.x;
    if (i >= n[0]) return;
    const uint cw = uint(P[P_CW]);
    const float a = film_alpha(canvas_to_film(float(i % cw), float(i / cw), P), P);
    const float3 c = float3(cmy[3u * i], cmy[3u * i + 1u], cmy[3u * i + 2u]);
    const float3 hole = float3(P[P_HOLE_C], P[P_HOLE_M], P[P_HOLE_Y]);
    const float3 r3 = a * c + (1.0f - a) * hole;
    out[3u * i] = r3.x;
    out[3u * i + 1u] = r3.y;
    out[3u * i + 2u] = r3.z;
}

// ⑤: `overscan_light` over the canvas.
kernel void spk_overscan_light(device const float* rgb [[buffer(0)]],
                               device const float* P [[buffer(1)]],
                               device const uint* n [[buffer(2)]],
                               device float* out [[buffer(3)]],
                               uint3 tid [[thread_position_in_grid]]) {
    const uint i = tid.x;
    if (i >= n[0]) return;
    const uint cw = uint(P[P_CW]);
    const float2 st = canvas_to_film(float(i % cw), float(i / cw), P);
    const float3 r3 = overscan_light(float3(rgb[3u * i], rgb[3u * i + 1u], rgb[3u * i + 2u]), st, P);
    out[3u * i] = r3.x;
    out[3u * i + 1u] = r3.y;
    out[3u * i + 2u] = r3.z;
}
