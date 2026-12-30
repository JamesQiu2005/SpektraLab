// grain_draw.h -- a pixel's grain, a channel from one uniform number.
//
// The model is RFC-002's, `spk_grain_layers` in grain.metal: per channel three sub-layers, each a
// Poisson count of particles at the layer's density times a particle's density. Nothing in a sum of
// three such counts depends on the pixel but the density there, so for one film at one pitch its whole
// distribution is a function of density alone: `grain_table` (film_direct.cpp) convolves the three
// exactly at 193 densities and keeps the inverse of each distribution, and a draw is one uniform
// number read through it. Nine rejection-sampled counts were 36 ms at 45 MP; this is under 3.
//
// What a table keeps of the model, against the model's own moments over 2^22 uniforms: mean to 1e-4
// of the spread, spread to 5e-4, and the skew to 0.5 % -- which is what makes film's shadows and
// highlights grain differently (AGENTS.md trap 8). A seed's realisation is not the old sampler's.
#pragma once
#include "spk_fast.h"

// The inverse distribution's own axis: the uniform number's distance p from the nearer end, by its
// binary logarithm -- which is its bits. kOct octaves of kSub steps a side, so a step is 3 % of p
// from the median out to 4.8 standard deviations.
constant int kGrainOct = 20, kGrainSub = 32, kGrainHalf = kGrainOct * kGrainSub;

// span: the mean's even grid, as a curve's. level: per channel {offset, first root, levels per unit}.
// mean: what the grain leaves of a density on average, less the density. dev: table x level x side x step,
// each entry the four values a draw is read between (this step and the next, at this level and the next).
// The table is read at random, so what a draw costs is the cache lines it touches: as single floats, two a
// channel, those reads were 9 of the develop's 16 ms at 45 MP.
// One draw off its mean: the density's channel, `dev`'s table `t`, the random number.
SPK_INLINE float spk_grain_dev(float v, uint c, uint t, uint r, constant float* level, uint levels, device const packed_half4* dev) {
    const float s = clamp((sqrt(max(v + level[3u * c], 0.0f)) - level[3u * c + 1u]) * level[3u * c + 2u], 0.0f, float(levels - 1u));
    const uint l = min(uint(s), levels - 2u);
    const uint q = r & 0x7FFFFFFFu;
    const float p = max((float(q) + 0.5f) * 2.3283064365386963e-10f, 4.76837158203125e-07f);     // [2^-21, 1/2]
    const uint bits = as_type<uint>(p);
    int i = (int(bits >> 23) - 127 + kGrainOct + 1) * kGrainSub + int((bits >> 18) & 31u);
    float w = float(bits & 0x3FFFFu) * (1.0f / 262144.0f);
    if (i >= kGrainHalf) { i = kGrainHalf - 1; w = 1.0f; }
    const float4 d = float4(dev[((t * (levels - 1u) + l) * 2u + (r >> 31)) * uint(kGrainHalf) + uint(i)]);
    return mix(mix(d.x, d.y, w), mix(d.z, d.w, w), s - float(l));
}
// A density's draw. `base` is the density itself, or what a caller wants of it under its blur. **The one place this sum is
// written**: a develop draws it where it makes the density, and a render restored from the plane before the grain draws it
// over that plane, and the two are one picture to the bit (hdr_bypass_checks.py, direct_film_variants_checks.py).
SPK_INLINE float spk_grain_drawn(float base, float v, uint c, uint t, uint r, constant float* span, constant float* level, uint levels,
                                 device const float2* mean, device const packed_half4* dev) {
    const float n = span[6], u = clamp((v - span[c]) * span[3u + c], 0.0f, n);
    const uint i = min(uint(u), uint(n) - 1u);
    const float2 k = mean[t * uint(n) + i];
    return base + (k.x + (u - float(i)) * k.y) + spk_grain_dev(v, c, t, r, level, levels, dev);
}
SPK_INLINE float3 spk_grain_pixel(float3 density, uint pixel, uint seed, constant float* span, constant float* level, uint levels,
                              device const float2* mean, device const packed_half4* dev) {
    const uint4 r = philox4x32_10(uint4(pixel, 0x6772u, 0u, 0u), uint2(seed, 0u));
    float3 out;
    for (uint c = 0u; c < 3u; ++c) out[c] = spk_grain_drawn(density[c], density[c], c, c, r[c], span, level, levels, mean, dev);
    return out;
}
