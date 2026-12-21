// The original spectral, curve and trilinear operations, kept in registers.
//
// lo: [0..2] the table's lower corner, [3] the toe guard's start above it, [4] 1 / its width
// (0 = off). meta: pixels, the DI's wavelengths, its curve K, the table's side, the print's
// wavelengths, the paper curve K. Buffers 13..19 are the optical print's (spk_print_fused's
// pchd, pbase, pixs, e, and the paper's curves), read only under the guard (core/minilab.hpp).
#include "spk_common.h"
kernel void spk_minilab(device const float* cmy [[buffer(0)]],
 device const float* chd [[buffer(1)]], device const float* base [[buffer(2)]],
 device const float* ixs [[buffer(3)]], device const float* ep [[buffer(4)]],
 device const uint* meta [[buffer(5)]], device const float* xa [[buffer(6)]],
 device const float* inv [[buffer(7)]], device const float* y [[buffer(8)]],
 device const float* lut [[buffer(9)]], device const float* lo [[buffer(10)]],
 device const float* inv_span [[buffer(11)]], device float* out [[buffer(12)]],
 device const float* pchd [[buffer(13)]], device const float* pbase [[buffer(14)]],
 device const float* pixs [[buffer(15)]], device const float* pe [[buffer(16)]],
 device const float* pxa [[buffer(17)]], device const float* pinv [[buffer(18)]],
 device const float* py [[buffer(19)]],
 device const float* paper_gain [[buffer(20)]],
 uint3 pos [[thread_position_in_grid]]) {
 uint i=pos.x, gid=i, n=meta[0], nl=meta[1], mode=0u, K=meta[2], S=meta[3];
 if (i>=n) return;
    const float gain = meta[6] ? paper_gain[i] : 1.0f;
    float c0 = cmy[3u * i], c1 = cmy[3u * i + 1u], c2 = cmy[3u * i + 2u];
    float a0 = 0.0f, a1 = 0.0f, a2 = 0.0f;
    for (uint l = 0u; l < nl; ++l) {
        float d = c0 * chd[3u * l] + c1 * chd[3u * l + 1u] + c2 * chd[3u * l + 2u] + base[l];
        float t = exp2(-d * 3.321928094887362f);
        a0 += t * ixs[3u * l]; a1 += t * ixs[3u * l + 1u]; a2 += t * ixs[3u * l + 2u];
    }
    // epilogue: v = a * gain + offset; mode 0 -> log10(max(v,0)+1e-10); mode 1 -> max(v,0)+1e-10
    float v0 = max(a0 * (ep[0] * gain) + (ep[3] * gain), 0.0f) + 1e-10f;
    float v1 = max(a1 * (ep[1] * gain) + (ep[4] * gain), 0.0f) + 1e-10f;
    float v2 = max(a2 * (ep[2] * gain) + (ep[5] * gain), 0.0f) + 1e-10f;
    if (mode == 0u) { v0 = log10(v0); v1 = log10(v1); v2 = log10(v2); }

 float positive[3];
 positive[0]=interp_channel(xa,inv,y,K,0u,v0);
 positive[1]=interp_channel(xa,inv,y,K,1u,v1);
 positive[2]=interp_channel(xa,inv,y,K,2u,v2);
 // The toe guard (lo[3]: its start above the film base's positive, lo[4]: 1 / its width, 0 = off).
 // Where the three layers together sit in the film's toe the table is not consulted: the paper
 // prints the negative itself, as the optical print does. See Pipeline::node_minilab.
 float guard = 1.0f;
 float optical[3] = {0.0f, 0.0f, 0.0f};
 if (lo[4] > 0.0f) {
    float m = (positive[0] + positive[1] + positive[2]) * (1.0f / 3.0f);
    guard = clamp((m - lo[1] - lo[3]) * lo[4], 0.0f, 1.0f);
    if (guard < 1.0f) {
        guard = guard * guard * (3.0f - 2.0f * guard);
        uint pl = meta[4], PK = meta[5];
        float b0 = 0.0f, b1 = 0.0f, b2 = 0.0f;
        for (uint l = 0u; l < pl; ++l) {
            float d = c0 * pchd[3u * l] + c1 * pchd[3u * l + 1u] + c2 * pchd[3u * l + 2u] + pbase[l];
            float t = exp2(-d * 3.321928094887362f);
            b0 += t * pixs[3u * l]; b1 += t * pixs[3u * l + 1u]; b2 += t * pixs[3u * l + 2u];
        }
        // spk_print_fused's expressions: the enlarger, the print exposure, the paper's curves.
        float w0 = log10(max(b0 * pe[0] + pe[3], 0.0f) + 1e-10f);
        float w1 = log10(max(b1 * pe[1] + pe[4], 0.0f) + 1e-10f);
        float w2 = log10(max(b2 * pe[2] + pe[5], 0.0f) + 1e-10f);
        w0 = log10(max(exp2(w0 * 3.321928094887362f) * (pe[6] * gain), 0.0f) + 1e-10f);
        w1 = log10(max(exp2(w1 * 3.321928094887362f) * (pe[7] * gain), 0.0f) + 1e-10f);
        w2 = log10(max(exp2(w2 * 3.321928094887362f) * (pe[8] * gain), 0.0f) + 1e-10f);
        optical[0] = interp_channel(pxa, pinv, py, PK, 0u, w0);
        optical[1] = interp_channel(pxa, pinv, py, PK, 1u, w1);
        optical[2] = interp_channel(pxa, pinv, py, PK, 2u, w2);
    }
 }
 if (guard <= 0.0f) {
    out[3*gid] = optical[0]; out[3*gid + 1u] = optical[1]; out[3*gid + 2u] = optical[2];
    return;
 }
 { // The original lookup's c0/c1/c2 names are deliberately unchanged.
    float fS = (float)(S - 1);
    float c0 = (positive[0] - lo[0]) * inv_span[0];
    float c1 = (positive[1] - lo[1]) * inv_span[1];
    float c2 = (positive[2] - lo[2]) * inv_span[2];
    c0 = clamp(c0, 0.0f, 1.0f) * fS;
    c1 = clamp(c1, 0.0f, 1.0f) * fS;
    c2 = clamp(c2, 0.0f, 1.0f) * fS;

    uint i0 = (uint)floor(c0); uint j0 = (uint)floor(c1); uint k0 = (uint)floor(c2);
    float fx = c0 - (float)i0, fy = c1 - (float)j0, fz = c2 - (float)k0;
    uint i1 = min(i0 + 1u, S - 1u);
    uint j1 = min(j0 + 1u, S - 1u);
    uint k1 = min(k0 + 1u, S - 1u);

    // Row-major (S, S, S, 3): index = ((i*S + j)*S + k)*3 + ch
    uint b00 = ((i0 * S + j0) * S) * 3u;
    uint b01 = ((i0 * S + j1) * S) * 3u;
    uint b10 = ((i1 * S + j0) * S) * 3u;
    uint b11 = ((i1 * S + j1) * S) * 3u;
    uint k0o = k0 * 3u, k1o = k1 * 3u;

    float w0 = 1.0f - fx, w1 = fx;
    float v0 = 1.0f - fy, v1 = fy;
    float u0 = 1.0f - fz, u1 = fz;

    for (uint ch = 0; ch < 3u; ++ch) {
        float c000 = lut[b00 + k0o + ch], c001 = lut[b00 + k1o + ch];
        float c010 = lut[b01 + k0o + ch], c011 = lut[b01 + k1o + ch];
        float c100 = lut[b10 + k0o + ch], c101 = lut[b10 + k1o + ch];
        float c110 = lut[b11 + k0o + ch], c111 = lut[b11 + k1o + ch];
        float c00 = c000 * u0 + c001 * u1;
        float c01 = c010 * u0 + c011 * u1;
        float c10 = c100 * u0 + c101 * u1;
        float c11 = c110 * u0 + c111 * u1;
        float table = (c00 * v0 + c01 * v1) * w0 + (c10 * v0 + c11 * v1) * w1;
        out[3*gid + ch] = guard < 1.0f ? optical[ch] + guard * (table - optical[ch]) : table;
    }
 }
}
