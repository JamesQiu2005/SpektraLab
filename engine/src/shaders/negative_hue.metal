// negative_hue.metal -- the print's hue, taken from the negative (core/negative_hue.hpp).
//
// One pass over the scanned optical print. Lightness and chroma stay the print's
// own; the hue turns toward the negative's reading by a weight that is zero for a
// near-neutral and falls where a layer has left the straight part of its curve;
// chroma is then held inside the paper's own gamut. A pixel whose weight is zero
// is copied, so greys and everything the reading cannot vouch for are the optical
// print to the bit.
//
// The tables are `core/negative_hue.cpp`'s; the arithmetic is here and only here.
// `engine/tests/negative_hue_checks.py` holds it to its bars end to end, through the dylib.
#include "negative_hue.h"

// meta: pixels, layer samples, hues, levels, map side
kernel void spk_negative_hue(device const float* cmy [[buffer(0)]],
                             device const float* xyz [[buffer(1)]],
                             device const float* layers [[buffer(2)]],
                             constant float* p [[buffer(3)]],
                             device const float* gamut [[buffer(4)]],
                             device const float* map [[buffer(5)]],
                             device const uint* meta [[buffer(6)]],
                             device float* out [[buffer(7)]],
                             uint3 pos [[thread_position_in_grid]]) {
    uint i = pos.x, n = meta[0];
    if (i >= n) return;
    float3 o = spk_negative_hue_pixel(i, float3(cmy[3u * i], cmy[3u * i + 1u], cmy[3u * i + 2u]),
                                      float3(xyz[3u * i], xyz[3u * i + 1u], xyz[3u * i + 2u]),
                                      layers, p, gamut, map, meta[1], meta[2], meta[3], meta[4]);
    out[3u * i] = o.x; out[3u * i + 1u] = o.y; out[3u * i + 2u] = o.z;
}

// The optical print in one pass: the enlarger's integral, the print exposure, the paper's curves
// and the scan -- `spk_spectral_epilogue` (log), `spk_print_exposure`, `spk_curves`,
// `spk_spectral_epilogue` (linear) with every expression as those kernels have it, so the four
// planes between them stay in registers and the result is theirs to the bit -- then the hue, when
// `meta[5]` says so. Measured at 45 MP: 68 ms as five passes, 2026-11-11.
//
// e: [0..2] enlarger gain, [3..5] its offset, [6..8] the print exposure's gain
// meta: pixels, the enlarger's wavelengths, paper curve K, layer samples, hue on, hues, levels,
//       map side, the scan's wavelengths (each integral's own live rows: `Pipeline::spectral_rows`)
kernel void spk_print_fused(device const float* cmy [[buffer(0)]],
                            device const float* pchd [[buffer(1)]],
                            device const float* pbase [[buffer(2)]],
                            device const float* pixs [[buffer(3)]],
                            device const float* e [[buffer(4)]],
                            device const float* cxa [[buffer(5)]],
                            device const float* cinv [[buffer(6)]],
                            device const float* cy [[buffer(7)]],
                            device const float* schd [[buffer(8)]],
                            device const float* sbase [[buffer(9)]],
                            device const float* sixs [[buffer(10)]],
                            device const float* layers [[buffer(11)]],
                            constant float* p [[buffer(12)]],
                            device const float* gamut [[buffer(13)]],
                            device const float* map [[buffer(14)]],
                            device const uint* meta [[buffer(15)]],
                            device float* out [[buffer(16)]],
                            uint3 pos [[thread_position_in_grid]]) {
    uint i = pos.x, n = meta[0], nl = meta[1], CK = meta[2], sl = meta[8];
    if (i >= n) return;
    float c0 = cmy[3u * i], c1 = cmy[3u * i + 1u], c2 = cmy[3u * i + 2u];
    float a0 = 0.0f, a1 = 0.0f, a2 = 0.0f;
    for (uint l = 0u; l < nl; ++l) {
        float d = c0 * pchd[3u * l] + c1 * pchd[3u * l + 1u] + c2 * pchd[3u * l + 2u] + pbase[l];
        float t = exp2(-d * 3.321928094887362f);
        a0 += t * pixs[3u * l]; a1 += t * pixs[3u * l + 1u]; a2 += t * pixs[3u * l + 2u];
    }
    float v0 = log10(max(a0 * e[0] + e[3], 0.0f) + 1e-10f);
    float v1 = log10(max(a1 * e[1] + e[4], 0.0f) + 1e-10f);
    float v2 = log10(max(a2 * e[2] + e[5], 0.0f) + 1e-10f);
    // print exposure
    v0 = log10(max(exp2(v0 * 3.321928094887362f) * e[6], 0.0f) + 1e-10f);
    v1 = log10(max(exp2(v1 * 3.321928094887362f) * e[7], 0.0f) + 1e-10f);
    v2 = log10(max(exp2(v2 * 3.321928094887362f) * e[8], 0.0f) + 1e-10f);
    // the paper's curves
    float q0 = interp_channel(cxa, cinv, cy, CK, 0u, v0);
    float q1 = interp_channel(cxa, cinv, cy, CK, 1u, v1);
    float q2 = interp_channel(cxa, cinv, cy, CK, 2u, v2);
    // the scan
    float s0 = 0.0f, s1 = 0.0f, s2 = 0.0f;
    for (uint l = 0u; l < sl; ++l) {
        float d = q0 * schd[3u * l] + q1 * schd[3u * l + 1u] + q2 * schd[3u * l + 2u] + sbase[l];
        float t = exp2(-d * 3.321928094887362f);
        s0 += t * sixs[3u * l]; s1 += t * sixs[3u * l + 1u]; s2 += t * sixs[3u * l + 2u];
    }
    float3 o = float3(max(s0 * 1.0f + 0.0f, 0.0f) + 1e-10f, max(s1 * 1.0f + 0.0f, 0.0f) + 1e-10f,
                      max(s2 * 1.0f + 0.0f, 0.0f) + 1e-10f);
    if (meta[4] != 0u)
        o = spk_negative_hue_pixel(i, float3(c0, c1, c2), o, layers, p, gamut, map,
                                   meta[3], meta[5], meta[6], meta[7]);
    out[3u * i] = o.x; out[3u * i + 1u] = o.y; out[3u * i + 2u] = o.z;
}
