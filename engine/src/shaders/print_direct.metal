// print_direct.metal -- the print, the scan and the output as two passes over the negative.
//
// The nodes this stands for, in their order: the print (`spk_minilab` or `spk_print_fused`, or neither
// for a scanned film), the black/white correction, the glare, the gamut, the unsharp mask and the
// encode. They were seven full-frame passes with six planes between them. Here the first pass is
// everything a pixel does alone, up to the output's linear RGB, and the second is the unsharp mask and the encode.
//
// `print_direct.cpp` says when it runs and fills every table; SPK_PRINT_NODES=1 is the nodes.
#include "spk_fast.h"

struct PrintDirect {
    uint w, h, stride, fw, x0, y0;          // the negative, the output's row stride, the frame's width, the negative's place in it
    uint ox, oy, ow, oh;                    // the output's place in the negative, its size
    uint mode, bw, glare, gamut, unsharp, encode, lightness;   // mode: 0 optical, 1 its table, 2 a scanned film
    uint seed;                              // the glare's draw
    uint N, NG, side;
    uint hueOn, hueN, hueH, hueL, hueS, nl, nh;
    uint epPlain, ePlain;                   // no pre-flash: the epilogues are shifts of the logarithm
    float boxA[6], boxB[6];                 // the negative's box (A and C), the paper's (B)
    float boxG[6];                          // the gamut table's
    float spanPaper[7], spanDi[7];
    float epLog[3], eLog[3];
    float ep[6], e[9], lo[5], inv[3], bwp[2];
    float illum[3], kg[4], ku[4], amount;
    float xyz2rgb[9], outm[9], k[22];
    float cone[9], turn[9], back[9];        // output RGB -> scaled cones; their powers -> the table's axes, and back
    float e_c, fl4;
};

SPK_INLINE float3 spk_mat_rows(constant float* m, float3 v) { return v.x * float3(m[0], m[1], m[2]) + v.y * float3(m[3], m[4], m[5]) + v.z * float3(m[6], m[7], m[8]); }

// `cam16_compress_pixel` (gamut.metal), line for line, but that it returns its input where neither
// compression acts -- the round trip's own answer -- before computing the way back.
SPK_INLINE float3 spk_cam16(float3 rgb, constant PrintDirect& P, device const float* m2x, device const float* m2r,
                        device const float* cmax) {
    constant float* k = P.k;
    const float F_L = k[0], N_bb = k[1], N_cb = k[2], z = k[4], A_w = k[5], c_ = k[6], N_c = k[7];
    const float L_grid0 = k[8], L_grid1 = k[9], h_grid0 = k[10], h_step = k[11];
    const float threshold = k[12], limit = k[13], power_ = k[14];
    const float lc_threshold = k[15], lc_limit = k[16], lc_power = k[17], L_white = k[18];
    const float3 D = float3(k[19], k[20], k[21]);
    float3 X = 100.0f * float3(m2x[0] * rgb.x + m2x[1] * rgb.y + m2x[2] * rgb.z, m2x[3] * rgb.x + m2x[4] * rgb.y + m2x[5] * rgb.z,
                               m2x[6] * rgb.x + m2x[7] * rgb.y + m2x[8] * rgb.z);
    float3 R = D * float3(0.401288f * X.x + 0.650173f * X.y - 0.051461f * X.z, -0.250268f * X.x + 1.204414f * X.y + 0.045854f * X.z,
                          -0.002079f * X.x + 0.048952f * X.y + 0.953127f * X.z);
    float3 s = select(float3(-1.0f), float3(1.0f), R >= 0.0f);
    float3 q = F_L * fabs(R) / 100.0f;
    float3 fR = float3(fpow(q.x, 0.42f), fpow(q.y, 0.42f), fpow(q.z, 0.42f));
    float3 Ra = 400.0f * s * fR / (27.13f + fR) + 0.1f;
    float a = Ra.x - 12.0f * Ra.y / 11.0f + Ra.z / 11.0f, bb = (Ra.x + Ra.y - 2.0f * Ra.z) / 9.0f;
    float hrad = atan2(bb, a);
    float e_t = 0.25f * (cos(hrad + 2.0f) + 3.8f);
    float Ar = (2.0f * Ra.x + Ra.y + Ra.z / 20.0f - 0.305f) * N_bb / A_w;
    float J = 100.0f * (Ar >= 0.0f ? 1.0f : -1.0f) * fpow(fabs(Ar), c_ * z);
    float den = Ra.x + Ra.y + 21.0f * Ra.z / 20.0f;
    float t = den != 0.0f ? (50000.0f / 13.0f * N_c * N_cb * e_t * sqrt(a * a + bb * bb)) / den : 0.0f;
    float C = t > 0.0f ? fpow(t, 0.9f) * sqrt(fabs(J) / 100.0f) * P.e_c : 0.0f;
    float Mp = (1.0f / 0.0228f) * log(1.0f + 0.0228f * C * P.fl4);
    float Jp = 1.7f * J / (1.0f + 0.007f * J);
    float Ln = Jp / L_white;
    bool rolled = P.lightness != 0u && Ln > lc_threshold;
    if (rolled) {
        float lsc = lc_limit - lc_threshold, lx = (Ln - lc_threshold) / lsc;
        Jp = (lc_threshold + lsc * (lx / fpow(1.0f + fpow(lx, lc_power), 1.0f / lc_power))) * L_white;
    }
    const uint nL = P.nl;
    const int nhi = int(P.nh);
    float Li = (min(max(Jp, L_grid0), L_grid1) - L_grid0) / (L_grid1 - L_grid0) * float(nL - 1u);
    int l0 = min(max(int(floor(Li)), 0), int(nL) - 2);
    float lf = Li - float(l0), hi_ = (hrad - h_grid0) / h_step, hfl = floor(hi_), hf = hi_ - hfl;
    int h0 = (int(hfl) % nhi + nhi) % nhi, h1 = (h0 + 1) % nhi;
    float Cmax = (1.0f - lf) * ((1.0f - hf) * cmax[l0 * nhi + h0] + hf * cmax[l0 * nhi + h1]) +
                 lf * ((1.0f - hf) * cmax[(l0 + 1) * nhi + h0] + hf * cmax[(l0 + 1) * nhi + h1]);
    float safe = Cmax > 1e-9f ? Cmax : 1e-9f;
    float d = Mp / safe;
    if (!rolled && !(d > threshold)) return rgb;
    if (d > threshold) {
        float sc = limit - threshold, xk = (d - threshold) / sc;
        d = threshold + sc * (xk / fpow(1.0f + fpow(xk, power_), 1.0f / power_));
    }
    float M_new = (exp(d * safe * 0.0228f) - 1.0f) / 0.0228f;
    float J_new = Jp / (1.7f - 0.007f * Jp);
    float C_new = M_new / P.fl4;
    float A2 = A_w * (J_new >= 0.0f ? 1.0f : -1.0f) * fpow(fabs(J_new) / 100.0f, 1.0f / (c_ * z));
    float sq2 = sqrt(fabs(J_new) / 100.0f);
    float t2 = (sq2 > 0.0f && C_new > 0.0f) ? fpow(C_new / (sq2 * P.e_c), 1.0f / 0.9f) : 0.0f;
    float ca = cos(hrad), sa = sin(hrad), p2 = A2 / N_bb + 0.305f;
    const float p3 = 21.0f / 20.0f;
    float a2 = 0.0f, b2 = 0.0f;
    if (t2 != 0.0f) {
        float p1 = ((50000.0f / 13.0f) * N_c * N_cb * e_t) / t2;
        if (fabs(sa) >= fabs(ca)) {
            b2 = (p2 * (2.0f + p3) * (460.0f / 1403.0f)) /
                 (p1 / sa + (2.0f + p3) * (220.0f / 1403.0f) * (ca / sa) - (27.0f / 1403.0f) + p3 * (6300.0f / 1403.0f));
            a2 = b2 * (ca / sa);
        } else {
            a2 = (p2 * (2.0f + p3) * (460.0f / 1403.0f)) /
                 (p1 / ca + (2.0f + p3) * (220.0f / 1403.0f) - ((27.0f / 1403.0f) - p3 * (6300.0f / 1403.0f)) * (sa / ca));
            b2 = a2 * (sa / ca);
        }
    }
    float3 v = float3(460.0f * p2 + 451.0f * a2 + 288.0f * b2, 460.0f * p2 - 891.0f * a2 - 261.0f * b2,
                      460.0f * p2 - 220.0f * a2 - 6300.0f * b2) / 1403.0f - 0.1f;
    float3 m = fabs(v), base_ = select(float3(0.0f), 27.13f * m / (400.0f - m), m < 400.0f);
    float3 F = (100.0f / F_L) * select(float3(-1.0f), float3(1.0f), v >= 0.0f) *
               float3(fpow(base_.x, 1.0f / 0.42f), fpow(base_.y, 1.0f / 0.42f), fpow(base_.z, 1.0f / 0.42f)) / D;
    float3 Y = float3(1.86206786f * F.x - 1.01125463f * F.y + 0.14918677f * F.z, 0.38752654f * F.x + 0.62144744f * F.y - 0.00897398f * F.z,
                      -0.01584150f * F.x - 0.03412294f * F.y + 1.04996444f * F.z) / 100.0f;
    return float3(m2r[0] * Y.x + m2r[1] * Y.y + m2r[2] * Y.z, m2r[3] * Y.x + m2r[4] * Y.y + m2r[5] * Y.z, m2r[6] * Y.x + m2r[7] * Y.y + m2r[8] * Y.z);
}

// What the compression adds, on the table's grid (spk_fast.h). An axis's correction is the middle of
// the cell against its two ends along that axis.
SPK_INLINE float3 spk_gamut_added(float3 at, constant PrintDirect& P, device const float* m2x, device const float* m2r, device const float* cmax,
                                  thread float3& rgb) {
    const float3 v = float3(P.boxG[0], P.boxG[1], P.boxG[2]) + at / float3(P.boxG[3], P.boxG[4], P.boxG[5]);
    const float3 p = float3(P.back[0] * v.x + P.back[1] * v.y + P.back[2] * v.z, P.back[3] * v.x + P.back[4] * v.y + P.back[5] * v.z,
                            P.back[6] * v.x + P.back[7] * v.y + P.back[8] * v.z);
    const float3 m = fabs(p);
    const float3 R = sign(p) * float3(fpow(m.x, 1.0f / 0.42f), fpow(m.y, 1.0f / 0.42f), fpow(m.z, 1.0f / 0.42f)) *
                     (100.0f / P.k[0]) / float3(P.k[19], P.k[20], P.k[21]) / 100.0f;
    const float3 X = float3(1.86206786f * R.x - 1.01125463f * R.y + 0.14918677f * R.z, 0.38752654f * R.x + 0.62144744f * R.y - 0.00897398f * R.z,
                            -0.01584150f * R.x - 0.03412294f * R.y + 1.04996444f * R.z);
    rgb = float3(m2r[0] * X.x + m2r[1] * X.y + m2r[2] * X.z, m2r[3] * X.x + m2r[4] * X.y + m2r[5] * X.z, m2r[6] * X.x + m2r[7] * X.y + m2r[8] * X.z);
    return spk_cam16(rgb, P, m2x, m2r, cmax) - rgb;
}
SPK_INLINE float3 spk_gamut_added(float3 at, constant PrintDirect& P, device const float* m2x, device const float* m2r, device const float* cmax) {
    float3 rgb;
    return spk_gamut_added(at, P, m2x, m2r, cmax, rgb);
}
// How far each cell's read is from what it stands for, in the output's own encoding: at eight places
// inside it and its middle, times the steepest an output curve is at that light.
kernel void spk_gamut_trust(constant PrintDirect& P [[buffer(0)]], device const float* m2x [[buffer(1)]],
                            device const float* m2r [[buffer(2)]], device const float* cmax [[buffer(3)]],
                            device LutCell* t [[buffer(4)]], uint3 pos [[thread_position_in_grid]]) {
    const uint N = P.NG, i = pos.x;
    const float3 at = float3(i / (N * N), (i / N) % N, i % N);
    float worst = 0.0f;
    if (all(at < float(N - 1u)))
        for (int s = 0; s < 9; ++s) {
            const float3 u = at + (s == 8 ? float3(0.5f) : float3(s & 1 ? 0.8f : 0.2f, s & 2 ? 0.8f : 0.2f, s & 4 ? 0.8f : 0.2f));
            float3 rgb;
            const float3 added = spk_gamut_added(u, P, m2x, m2r, cmax, rgb), e = fabs(spk_table(t, N, u) - added);
            const float3 slope = min(16.0f, 0.6f * exp2(-0.55f * log2(max(rgb + added, 1e-6f))));
            worst = max(worst, max(max(e.x * slope.x, e.y * slope.y), e.z * slope.z));
        }
    t[i].pad = half(min(worst, 1.0f));
}
kernel void spk_gamut_table(constant PrintDirect& P [[buffer(0)]], device const float* m2x [[buffer(1)]],
                            device const float* m2r [[buffer(2)]], device const float* cmax [[buffer(3)]],
                            device LutCell* out [[buffer(4)]], uint3 pos [[thread_position_in_grid]]) {
    const uint N = P.NG, i = pos.x;
    const float3 at = float3(i / (N * N), (i / N) % N, i % N);
    out[i].g = packed_float3(spk_gamut_added(at, P, m2x, m2r, cmax));
    const float3 mid = spk_gamut_added(at + 0.5f, P, m2x, m2r, cmax);
    for (int a = 0; a < 3; ++a) {
        float3 s = float3(0.0f);
        s[a] = 0.5f;
        out[i].ex[a] = packed_half3(half3(0.5f * (spk_gamut_added(at + 0.5f - s, P, m2x, m2r, cmax) + spk_gamut_added(at + 0.5f + s, P, m2x, m2r, cmax)) - mid));
    }
}

// A log integral's table (spk_fast.h). m: {N, wavelengths}; box as there.
kernel void spk_integral_table(device const float* chd [[buffer(0)]], device const float* base [[buffer(1)]],
                               device const float* ixs [[buffer(2)]], constant uint* m [[buffer(3)]],
                               constant float* box [[buffer(4)]], device LutCell* out [[buffer(5)]],
                               uint3 pos [[thread_position_in_grid]]) {
    const uint N = m[0], i = pos.x;
    const float3 lo = float3(box[0], box[1], box[2]), h = 1.0f / float3(box[3], box[4], box[5]);
    const float3 at = float3(i / (N * N), (i / N) % N, i % N);
    out[i].g = packed_float3(spk_integral_exact(chd, base, ixs, m[1], lo + at * h));
    // The cell's curvature at its centre: d2/dc2 log10 I = ln 10 (E[rho^2] - E[rho]^2) under I's own weights.
    const float3 c = lo + (at + 0.5f) * h;
    float3 S = float3(0.0f), A[3] = {S, S, S}, B[3] = {S, S, S};
    for (uint l = 0u; l < m[1]; ++l) {
        const float r[3] = {chd[3u * l], chd[3u * l + 1u], chd[3u * l + 2u]};
        const float3 t = exp2(-(c.x * r[0] + c.y * r[1] + c.z * r[2] + base[l]) * 3.321928094887362f) *
                         float3(ixs[3u * l], ixs[3u * l + 1u], ixs[3u * l + 2u]);
        S += t;
        for (int a = 0; a < 3; ++a) { A[a] += t * r[a]; B[a] += t * (r[a] * r[a]); }
    }
    S = max(S, 1e-30f);
    for (int a = 0; a < 3; ++a) {
        const float3 mean = A[a] / S;
        out[i].ex[a] = packed_half3(half3(2.302585093f * (B[a] / S - mean * mean) * h[a] * h[a] * 0.125f));
    }
}

SPK_INLINE float spk_encode(float v, uint mode) {
    switch (mode) {
        case 0u: return v <= 0.0031308f ? 12.92f * v : 1.055f * fpow(v, 1.0f / 2.4f) - 0.055f;
        case 1u: return v < 1.0f / 512.0f ? v * 16.0f : fpow(v, 1.0f / 1.8f);
        case 2u: return fpow(v, 256.0f / 563.0f);
        case 3u: return 0.018f > v ? v * 4.5f : 1.099f * fpow(v, 0.45f) - 0.099f;
        default: return v;
    }
}

#define SPK_HUE_NO_CANVAS
#define SPK_HUE_CBRT(v) fpow(v, 1.0f / 3.0f)
#define SPK_HUE_EXP10(v) fast::exp2((v) * 3.321928094887362f)
#include "negative_hue.h"

// The print's veil at a pixel: `spk_lognormal_field` and its blur. A pixel's draw is one uniform number
// through the lognormal's inverse (`glare_table`, print_direct.cpp: the grain table's axis), four pixels
// to a random block; and the blur -- half a pixel -- is its nine nearest draws, the ring past them
// weighing 3 in 10,000. The nine are made again for every pixel: no plane, and no tile to keep them in.
constant int kFieldOct = 20, kFieldSub = 32, kFieldHalf = kFieldOct * kFieldSub;
SPK_INLINE float spk_glare_draw(uint r, device const float* t) {
    const float p = max((float(r & 0x7FFFFFFFu) + 0.5f) * 2.3283064365386963e-10f, 4.76837158203125e-07f);
    const uint bits = as_type<uint>(p);
    const int i = min((int(bits >> 23) - 127 + kFieldOct + 1) * kFieldSub + int((bits >> 18) & 31u), kFieldHalf - 1);
    const float w = float(bits & 0x3FFFFu) * (1.0f / 262144.0f);
    device const float* a = t + (r >> 31) * uint(kFieldHalf + 1) + i;
    return mix(a[0], a[1], w);
}
// Jarzynski & Olano, "Hash Functions for GPU Rendering", JCGT 9(3), 2020: enough for a veil of three
// parts in ten thousand, at a fifth of what the grain's Philox takes.
SPK_INLINE uint4 spk_pcg4d(uint4 v) {
    v = v * 1664525u + 1013904223u;
    v.x += v.y * v.w; v.y += v.z * v.x; v.z += v.x * v.y; v.w += v.y * v.z;
    v ^= v >> 16u;
    v.x += v.y * v.w; v.y += v.z * v.x; v.z += v.x * v.y; v.w += v.y * v.z;
    return v;
}
SPK_INLINE float spk_glare_field(uint2 at, constant PrintDirect& P, device const float* t) {
    // The 3 x 3 round a pixel lies in the four 2 x 2 blocks that share the corner nearest it.
    const int2 p = int2(at) + int2(P.x0, P.y0) + 2;                   // off zero, so every block index is positive
    const int2 b0 = (p - 1) >> 1;
    uint4 r[4];
    for (int k = 0; k < 4; ++k) {
        const int2 b = b0 + int2(k & 1, k >> 1);
        r[k] = spk_pcg4d(uint4(uint(b.x), uint(b.y), 200u, P.seed));
    }
    float f = 0.0f;
    for (int v = -1; v <= 1; ++v)
        for (int u = -1; u <= 1; ++u) {
            const int2 q = p + int2(u, v), d = (q >> 1) - b0;
            f += P.kg[abs(u)] * P.kg[abs(v)] * spk_glare_draw(r[d.y * 2 + d.x][(q.y & 1) * 2 + (q.x & 1)], t);
        }
    return f;
}

// --- the first pass: one pixel of negative -> the output, linear -----------------------------------
//
// One kernel per kind of print (MODE as `PrintDirect::mode`, HUE its hue), and no threadgroup memory:
// this and the tile below were one kernel first, and it took 47 ms at 45 MP where the two take less
// than half. A tile's memory and its threads' registers come out of one store on the chip, and past
// what that holds every pixel pays, whatever the instruction that went over.
template<uint MODE, bool HUE>
kernel void spk_print_xyz(device const packed_float3* neg [[buffer(0)]], constant PrintDirect& P [[buffer(1)]],
                          device packed_float3* out [[buffer(2)]],
                          device const LutCell* lutA [[buffer(3)]], device const LutCell* lutB [[buffer(4)]],
                          device const LutCell* lutC [[buffer(5)]],
                          device const float2* paper [[buffer(6)]], device const float2* di [[buffer(7)]],
                          device const packed_float3* table [[buffer(9)]],
                          device const float* hLayers [[buffer(10)]], constant float* hp [[buffer(11)]],
                          device const float* hGamut [[buffer(12)]], device const float* hMap [[buffer(13)]],
                          device const LutCell* gamutT [[buffer(14)]], device const float* glare [[buffer(15)]],
                          device const float* cmax [[buffer(16)]], device const float* m2x [[buffer(17)]], device const float* m2r [[buffer(18)]],
                          uint3 at [[thread_position_in_grid]]) {
    if (at.x >= P.w || at.y >= P.h) return;
    const uint i = at.y * P.w + at.x;
    const float3 c = float3(neg[i]);
    float3 q = c;                            // what the scanner sees: the paper's dyes, or the film's
    if (MODE != 2u) {
        float3 v = spk_integral(lutA, P.boxA, P.N, c);
        float guard = 0.0f;
        float3 pos = float3(0.0f);
        if (MODE == 1u) {
            v = P.epPlain != 0u ? v + float3(P.epLog[0], P.epLog[1], P.epLog[2])
                                : log10(max(fexp10(v) * float3(P.ep[0], P.ep[1], P.ep[2]) + float3(P.ep[3], P.ep[4], P.ep[5]), 0.0f) + 1e-10f);
            pos = spk_curve3_ends(di, P.spanDi, v);
            guard = 1.0f;
            if (P.lo[4] > 0.0f) {
                guard = clamp(((pos.x + pos.y + pos.z) * (1.0f / 3.0f) - P.lo[1] - P.lo[3]) * P.lo[4], 0.0f, 1.0f);
                if (guard < 1.0f) {
                    guard = guard * guard * (3.0f - 2.0f * guard);
                    v = spk_integral(lutC, P.boxA, P.N, c);
                }
            }
        }
        if (guard < 1.0f) {
            v = P.ePlain != 0u ? v + float3(P.eLog[0], P.eLog[1], P.eLog[2])
                               : log10(max(fexp10(v) * float3(P.e[0], P.e[1], P.e[2]) + float3(P.e[3], P.e[4], P.e[5]), 0.0f) * float3(P.e[6], P.e[7], P.e[8]) + 1e-10f);
            q = spk_curve3(paper, P.spanPaper, v);
        }
        if (MODE == 1u && guard > 0.0f) {
            const float3 g = clamp((pos - float3(P.lo[0], P.lo[1], P.lo[2])) * float3(P.inv[0], P.inv[1], P.inv[2]), 0.0f, 1.0f) * float(P.side - 1u);
            const uint3 a = uint3(g), b = min(a + 1u, P.side - 1u);
            const float3 f = g - float3(a);
            const uint n = P.side, r00 = (a.x * n + a.y) * n, r01 = (a.x * n + b.y) * n, r10 = (b.x * n + a.y) * n, r11 = (b.x * n + b.y) * n;
            const float3 t0 = mix(mix(float3(table[r00 + a.z]), float3(table[r00 + b.z]), f.z), mix(float3(table[r01 + a.z]), float3(table[r01 + b.z]), f.z), f.y);
            const float3 t1 = mix(mix(float3(table[r10 + a.z]), float3(table[r10 + b.z]), f.z), mix(float3(table[r11 + a.z]), float3(table[r11 + b.z]), f.z), f.y);
            const float3 print = mix(t0, t1, f.x);
            q = guard < 1.0f ? q + guard * (print - q) : print;
        }
    }
    float3 xyz = fexp10(spk_integral(lutB, P.boxB, P.N, q)) + 1e-10f;
    if (HUE) xyz = spk_negative_hue_pixel(i, c, xyz, hLayers, hp, hGamut, hMap, P.hueN, P.hueH, P.hueL, P.hueS);
    if (P.bw != 0u) xyz *= clamp(P.bwp[0] * xyz.y + P.bwp[1], 0.0f, 1.0f) / (xyz.y + 1e-10f);
    // 1: drawn here; 2: a veil whose blur is wider than its nine draws, made as a plane before.
    if (P.glare != 0u) xyz += (P.glare == 1u ? spk_glare_field(at.xy, P, glare) : glare[3u * i]) * float3(P.illum[0], P.illum[1], P.illum[2]);
    float3 rgb = spk_mat_rows(P.xyz2rgb, xyz);
    if (P.gamut != 0u) {
        const float3 r = spk_mat_rows(P.cone, rgb), m = fabs(r);
        const float3 p = sign(r) * float3(fpow(m.x, 0.42f), fpow(m.y, 0.42f), fpow(m.z, 0.42f));
        const float3 u = (spk_mat_rows(P.turn, p) - float3(P.boxG[0], P.boxG[1], P.boxG[2])) * float3(P.boxG[3], P.boxG[4], P.boxG[5]);
        const uint3 cell = uint3(clamp(floor(u), 0.0f, float(P.NG - 2u)));
        // Where the table is not within a code of it (`spk_gamut_trust`), the compression itself.
        if (float(gamutT[(cell.x * P.NG + cell.y) * P.NG + cell.z].pad) > 0.000008f || any(u < 0.0f) || any(u > float(P.NG - 1u)))
            rgb = spk_cam16(rgb, P, m2x, m2r, cmax);
        else rgb += spk_table(gamutT, P.NG, u);
    }
    out[i] = packed_float3(rgb);
}

typedef decltype(spk_print_xyz<0u, false>) SpkPrintXyz;
template [[host_name("spk_print_xyz_optical")]] kernel SpkPrintXyz spk_print_xyz<0u, false>;
template [[host_name("spk_print_xyz_hue")]] kernel SpkPrintXyz spk_print_xyz<0u, true>;
template [[host_name("spk_print_xyz_table")]] kernel SpkPrintXyz spk_print_xyz<1u, false>;
template [[host_name("spk_print_xyz_scan")]] kernel SpkPrintXyz spk_print_xyz<2u, false>;

// --- the second: the unsharp mask, the encode, sixteen bits ----------------------------------------
// The mask's Gaussian straight from the plane, 25 reads: a tile and its two half-passes took longer.
kernel void spk_print_finish(device const packed_float3* in [[buffer(0)]], constant PrintDirect& P [[buffer(1)]],
                             device ushort4* out [[buffer(2)]], uint3 at [[thread_position_in_grid]]) {
    if (at.x >= P.ow || at.y >= P.oh) return;
    const int x = int(at.x + P.ox), y = int(at.y + P.oy), w = int(P.w), h = int(P.h);
    float3 o = float3(in[y * w + x]);
    if (P.unsharp != 0u) {
        const float k[5] = {P.ku[2], P.ku[1], P.ku[0], P.ku[1], P.ku[2]};
        const int xs[5] = {spk_reflect(x - 2, w), spk_reflect(x - 1, w), x, spk_reflect(x + 1, w), spk_reflect(x + 2, w)};
        float3 a = float3(0.0f);
        for (int v = 0; v < 5; ++v) {
            const int r = spk_reflect(y + v - 2, h) * w;
            a += k[v] * (k[0] * float3(in[r + xs[0]]) + k[1] * float3(in[r + xs[1]]) + k[2] * float3(in[r + xs[2]]) +
                         k[3] * float3(in[r + xs[3]]) + k[4] * float3(in[r + xs[4]]));
        }
        o = (1.0f + P.amount) * o - P.amount * a;
    }
    if (P.encode != 0u) {
        o = spk_mat_rows(P.outm, o);
        o = float3(spk_encode(o.x, P.encode - 1u), spk_encode(o.y, P.encode - 1u), spk_encode(o.z, P.encode - 1u));
    }
    out[at.y * P.stride + at.x] = ushort4(ushort3(clamp(o, 0.0f, 1.0f) * 65535.0f + 0.5f), 65535);
}
