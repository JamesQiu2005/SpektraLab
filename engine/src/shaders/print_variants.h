// print_variants.h -- what a print may ask for beyond the plain one, inside the direct passes' own visit
// to a pixel (print_direct.metal). Each is its node's arithmetic (nodes.metal); `print_variants.cpp` fills
// the block. A print that asks for none of it pays a branch that is never taken.
#pragma once
#include <metal_stdlib>
using namespace metal;

// `PrintVariants` in print_variants.hpp, field for field.
struct PrintVariants {
    uint edr, hdr;
    // Above this luminance the gamut's table may be off its compression by this much, of the encoded range, and no
    // more: EDR's curve is up to 10 times as steep there as what it is laid on.
    float white, trustWhite;
    float edrP[8];             // `spk_edr`'s block: the luminance row, the table's domain, its two joins, its length
    float hdrT[6], hdrScale;   // `spk_scan_hdr_expand`'s table, {dk, s} a layer; the rendition's gain (1: none)
    uint maskW, maskH;         // the contrast mask's grid
    float maskP[7];            // its curve: `mask_delta`'s seven (contrast_mask.metal, p[9] to p[15])
};

// `spk_scan_hdr_expand`: a slide's layers read back below their clear base, before the scan.
inline float3 spk_scan_hdr_layers(float3 v, constant PrintVariants& V) {
    const float3 dk = float3(V.hdrT[0], V.hdrT[2], V.hdrT[4]), s = float3(V.hdrT[1], V.hdrT[3], V.hdrT[5]);
    return select(v, dk - (dk - v) * s, v < dk);
}

// The contrast mask at a pixel, as what it adds to the paper's exposure in log10: the base bilinear from its grid,
// through `mask_delta` (contrast_mask.metal). The node multiplied the light by 2^delta before the pre-flash; so
// does this, the logarithm of that light being what it is added to.
inline float spk_mask_log10(device const float* base, constant PrintVariants& V, uint2 at, uint2 frame) {
    const uint2 g = uint2(V.maskW, V.maskH);
    const float2 u = clamp((float2(at) + 0.5f) * float2(g) / float2(frame) - 0.5f, 0.0f, float2(g - 1u));
    const uint2 a = uint2(u), b = min(a + 1u, g - 1u);
    const float2 t = u - float2(a);
    const float v = mix(mix(base[a.y * g.x + a.x], base[a.y * g.x + b.x], t.x), mix(base[b.y * g.x + a.x], base[b.y * g.x + b.x], t.x), t.y);
    constant float* p = V.maskP;
    float delta = 0.0f;
    if (p[2] != 0.0f && v < p[0]) {
        const float d = p[0] - v;
        delta = d - d * p[1] * rsqrt(p[1] * p[1] + d * d);
    } else if (p[5] != 0.0f && v > p[3]) {
        const float d = v - p[3];
        delta = d * p[4] * rsqrt(p[4] * p[4] + d * d) - d;
    }
    return 0.30102999566f * delta * p[6] * rsqrt(p[6] * p[6] + delta * delta);
}

// `spk_edr`: what a finished pixel of luminance `y` is scaled by, the paper's extended curve over it.
// `slope`: the curve's own there, log over log (1 on its straight middle, 0 past its ends).
inline float spk_edr_scale(float y, constant PrintVariants& V, device const float* lut, thread float& slope) {
    constant float* p = V.edrP;
    slope = 1.0f;
    if (!(y > 0.0f)) return 0.0f;
    float mapped = y;
    if (y < p[5] || y > p[6]) {
        const uint count = max(uint(p[7]), 2u);
        const float r = (log2(y) - p[3]) * p[4], u = clamp(r, 0.0f, 1.0f) * float(count - 1u);
        const uint i = min(uint(u), count - 2u);
        mapped = exp2(mix(lut[i], lut[i + 1u], u - float(i)));
        slope = r > 0.0f && r < 1.0f ? (lut[i + 1u] - lut[i]) * p[4] * float(count - 1u) : 0.0f;
    }
    return mapped / (y + 1e-10f);
}
