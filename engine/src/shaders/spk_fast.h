// spk_fast.h -- what the direct passes (print_direct.metal, film_direct.metal) share.
//
// A direct pass does in one visit to a pixel what a run of nodes did in a plane each. Three things
// make the visit cheap, and each is the node's own value to about float32's rounding:
//
//  * **A spectral integral read from a table of its logarithm.** log10 of sum_l 10^-(d . rho_l) w_l is
//    nearly linear in the three densities d. On a 49^3 grid the straight trilinear read is off by its
//    curvature, always to the same side: 2e-4 on average. Each cell also keeps its own second
//    derivatives, and with t (1 - t) of them taken off the read is within 2e-6 on average and 1.4e-5 at
//    worst (log10; Portra 400 on Endura, 60,000 random densities), with no side.
//  * **A measured curve read from an even grid**, one read, where the knots took a search. Knots that
//    are evenly spaced themselves fall on it, and the read is the curve; others are put on 16,384
//    intervals, where only an interval with a knot inside it differs, by a fraction of its bend. The
//    host measures the worst of them (`even_curve`).
//  * **CAM16's compression as what it adds.** Its knee starts at zero chroma, so it moves every pixel
//    a little and never not at all; but what it adds is smooth in the cones' own compressed responses,
//    turned to their lightness and opponent axes, and is read from a table like the integral's.
#pragma once
#include "spk_common.h"

struct LutCell { packed_float3 g; packed_half3 ex[3]; half pad; };   // 32 bytes: a grid of 49 is 3.8 MB

// The sum itself, which the tables are made with.
SPK_INLINE float3 spk_integral_exact(device const float* chd, device const float* base, device const float* ixs, uint n, float3 c) {
    float3 a = float3(0.0f);
    for (uint l = 0u; l < n; ++l) {
        float d = c.x * chd[3u * l] + c.y * chd[3u * l + 1u] + c.z * chd[3u * l + 2u] + base[l];
        a += exp2(-d * 3.321928094887362f) * float3(ixs[3u * l], ixs[3u * l + 1u], ixs[3u * l + 2u]);
    }
    return log10(max(a, 1e-30f));
}

// The corrected read at u (in cells). Past the box's edge its last cell goes on: straight, without its
// curvature, which is what a logarithm this nearly linear does there -- and the box has room round
// every value a curve or a dye can make, so what is out there is a grain's far tail. (It was the full
// sum, in a function of its own; the call alone, never taken, cost every pixel a share of 3 ms.)
SPK_INLINE float3 spk_table(device const LutCell* L, uint N, float3 u) {
    const float3 i = clamp(floor(u), 0.0f, float(N - 2u));
    const float3 f = clamp(u - i, -2.0f, 3.0f);
    const uint3 k = uint3(i);
    device const LutCell* p = L + ((k.x * N + k.y) * N + k.z);
    device const LutCell* q = p + N * N;
    const float3 a = mix(float3(p[0].g), float3(p[1].g), f.z), b = mix(float3(p[N].g), float3(p[N + 1u].g), f.z);
    const float3 d = mix(float3(q[0].g), float3(q[1].g), f.z), e = mix(float3(q[N].g), float3(q[N + 1u].g), f.z);
    const float3 v = mix(mix(a, b, f.y), mix(d, e, f.y), f.x);
    const float3 t = max(4.0f * f * (1.0f - f), 0.0f);
    return v - (t.x * float3(p->ex[0]) + t.y * float3(p->ex[1]) + t.z * float3(p->ex[2]));
}

// box: lower corner (3), cells per unit (3).
SPK_INLINE float3 spk_integral(device const LutCell* L, constant float* box, uint N, float3 c) {
    return spk_table(L, N, (c - float3(box[0], box[1], box[2])) * float3(box[3], box[4], box[5]));
}

// A (K, 3) curve on an even grid of n intervals a channel, {value, step to the next}: one read.
// span: per channel the first knot, then intervals per unit, then n.
SPK_INLINE float spk_curve(device const float2* t, constant float* span, uint c, float v) {
    const float n = span[6];
    float u = clamp((v - span[c]) * span[3u + c], 0.0f, n);
    uint i = min(uint(u), uint(n) - 1u);
    float2 k = t[c * uint(n) + i];
    return k.x + (u - float(i)) * k.y;
}
// The same where the knots crowd at the ends (the couplers' curve; a minilab pair's inverted neutral
// curve, steep at the film's base): three grids of n intervals a channel, the whole axis and its first
// and last 64ths. Straight-line on purpose: found by a guide and a step over the knots, with the early
// outs that takes, three of these cost 6 ms at 45 MP, and this under one.
constant float kEnd = 64.0f;
SPK_INLINE float spk_curve_ends(device const float2* t, constant float* span, uint c, float v) {
    const float n = span[6], x = clamp((v - span[c]) * span[3u + c], 0.0f, n), edge = n / kEnd;
    const float left = step(x, edge), right = step(n - edge, x);
    const float u = min(mix(x, (x - right * (n - edge)) * kEnd, left + right), n);
    const uint i = min(uint(u), uint(n) - 1u);
    const float2 k = t[(c * 3u + uint(left + 2.0f * right)) * uint(n) + i];
    return k.x + (u - float(i)) * k.y;
}
SPK_INLINE float3 spk_curve3_ends(device const float2* t, constant float* span, float3 v) {
    return float3(spk_curve_ends(t, span, 0u, v.x), spk_curve_ends(t, span, 1u, v.y), spk_curve_ends(t, span, 2u, v.z));
}
// The same three grids for a curve that bends hard between their steps: a cell keeps its value at the left, its slope to
// the knot inside it, where that is and the slope after it, and is the curve wherever a cell holds one knot
// (`knotted_curve`). Twice the bytes of the read above, for the films that one cannot hold. Such a curve can climb a
// density in a hundredth of a stop, where the place in a cell must not lose bits to a count of 16,384: it is taken from
// the cell's own left (span[3 + c] is the step here), with what `v - lo` rounded off.
SPK_INLINE float spk_curve_knots(device const float4* t, constant float* span, uint c, float v) {
    const float n = span[6], step_ = span[3u + c], hi = n * step_;
    const df at = two_sum(v, -span[c]);
    const bool in = at.hi > 0.0f && at.hi < hi;
    const float d = clamp(at.hi, 0.0f, hi), rest = in ? at.lo : 0.0f, x = d / step_, edge = n / kEnd;
    const float left = step(x, edge), right = step(n - edge, x), fine = left + right > 0.0f ? 1.0f / kEnd : 1.0f;
    const float from = right * (n - edge), wide = step_ * fine;
    float i = clamp(floor((x - from) / fine), 0.0f, n - 1.0f);
    float f = (fma(-(from + i * fine), step_, d) + rest) / wide;
    const float by = clamp(floor(f), -i, n - 1.0f - i);    // the count's rounding put it a cell off
    if (by != 0.0f) { i += by; f = (fma(-(from + i * fine), step_, d) + rest) / wide; }
    const float4 k = t[(c * 3u + uint(left + 2.0f * right)) * uint(n) + uint(i)];
    return k.x + min(f, k.z) * k.y + max(f - k.z, 0.0f) * k.w;
}
SPK_INLINE float3 spk_curve3_knots(device const float4* t, constant float* span, float3 v) {
    return float3(spk_curve_knots(t, span, 0u, v.x), spk_curve_knots(t, span, 1u, v.y), spk_curve_knots(t, span, 2u, v.z));
}
SPK_INLINE float3 spk_curve3(device const float2* t, constant float* span, float3 v) {
    return float3(spk_curve(t, span, 0u, v.x), spk_curve(t, span, 1u, v.y), spk_curve(t, span, 2u, v.z));
}

// scipy's 'reflect' for an index less than a plane's size outside it: `reflect_index` without its branches.
SPK_INLINE int spk_reflect(int i, int n) { i = select(i, -i - 1, i < 0); return select(i, 2 * n - 1 - i, i >= n); }

SPK_INLINE float fpow(float x, float p) { return x > 0.0f ? fast::exp2(p * fast::log2(x)) : 0.0f; }
SPK_INLINE float3 fexp10(float3 v) { return fast::exp2(v * 3.321928094887362f); }
