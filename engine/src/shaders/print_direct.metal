// print_direct.metal -- the print, the scan and the output as two passes over the negative.
//
// The nodes this stands for, in their order: the print (`spk_minilab` or `spk_print_fused`, or neither
// for a scanned film), the black/white correction, the glare, the gamut, the unsharp mask and the
// encode. They were seven full-frame passes with six planes between them. Here the first pass is
// everything a pixel does alone, up to the output's linear RGB, and the second is the unsharp mask and the encode.
//
// The first pass has two forms. `spk_print_read` (and `..._hue`) reads the scan, the correction and the
// gamut from one table, and what a cell does not hold to half a code goes the long way, gathered per
// group; `spk_print_xyz` does each step for itself. Both have a film edge's form (`_canvas`) and a contrast
// mask's (`_mask`). EDR has a second pass of its own (`spk_print_edr`), whose doubtful pixels the nodes
// print; a scanner's blur goes between the two; the Digital Intermediate is `print_variants.metal`'s.
//
// `print_direct.cpp` says when it runs and fills every table; SPK_PRINT_NODES=1 is the nodes.
#include "spk_fast.h"
#include "print_variants.h"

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
    uint NF, NW, scanN;                     // the finished print's two tables (`spk_print_table`), their sides; the scan's wavelengths
    float boxF[6], trust;
    uint loose;                             // whether the first pass leaves three floats a pixel, for a blur between the two
    uint partX, partY;                      // where the finish's own part of the output begins
    PrintVariants v;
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
#define SPK_HUE_ATAN2(y, x) fast::atan2(y, x)
#define SPK_HUE_SQRT(v) fast::sqrt(v)
#include "negative_hue.h"
#include "overscan.h"

// The print's veil: `spk_lognormal_field` and its blur. A draw is one uniform number through the
// lognormal's inverse (`glare_table`, print_direct.cpp: the grain table's axis), four to a random block.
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
// The veil is drawn and blurred once, on a square of 512 that joins itself at its edges, and kept
// (`glare_tile`, print_direct.cpp). A picture reads it one square at a time, each from a place in it that
// the picture's seed and the square's own number choose: no period, and another picture another veil. Its
// neighbours' correlation -- a third, one pixel over -- is lost along the squares' edges and nowhere else.
// Drawing the nine round every pixel was 2 to 3 of a 45 MP print's 23 ms.
constant uint kVeil = 512u;
SPK_INLINE float spk_glare_field(uint2 at, constant PrintDirect& P, device const half* tile) {
    const uint2 p = at + uint2(P.x0, P.y0);
    const uint2 q = (p + spk_pcg4d(uint4(p / kVeil, 201u, P.seed)).xy) % kVeil;
    return float(tile[q.y * kVeil + q.x]);
}
kernel void spk_veil_draw(device const float* t [[buffer(0)]], device half* out [[buffer(1)]], uint3 at [[thread_position_in_grid]]) {
    const uint4 r = spk_pcg4d(uint4(at.x >> 2, 0u, 200u, 1u));
    out[at.x] = half(spk_glare_draw(r[at.x & 3u], t));
}
// m: {radius, axis}; k: its weights from the middle out.
kernel void spk_veil_blur(device const half* in [[buffer(0)]], constant uint* m [[buffer(1)]], constant float* k [[buffer(2)]],
                          device half* out [[buffer(3)]], uint3 pos [[thread_position_in_grid]]) {
    const uint x = pos.x % kVeil, y = pos.x / kVeil;
    float a = k[0] * float(in[pos.x]);
    for (uint i = 1u; i <= m[0]; ++i) {
        const uint2 lo = m[1] == 0u ? uint2((x + kVeil - i) % kVeil, y) : uint2(x, (y + kVeil - i) % kVeil);
        const uint2 hi = m[1] == 0u ? uint2((x + i) % kVeil, y) : uint2(x, (y + i) % kVeil);
        a += k[i] * (float(in[lo.y * kVeil + lo.x]) + float(in[hi.y * kVeil + hi.x]));
    }
    out[pos.x] = half(a);
}

SPK_INLINE bool spk_in_gate(float2 st, device const float* film) {
    const float s = st.x - film[P_GS0], t = st.y - film[P_GT0], w = film[P_GW], adv = film[P_PAIR_ADV];
    return t >= 0.0f && t <= film[P_GH] && ((s >= 0.0f && s <= w) || (adv > 0.0f && s >= adv && s <= adv + w));
}

// --- the first pass: one pixel of negative -> the output, linear -----------------------------------
//
// One kernel per kind of print (MODE as `PrintDirect::mode`, and 3 the optical one under a contrast mask; HUE its hue), and no threadgroup memory:
// this and the tile below were one kernel first, and it took 47 ms at 45 MP where the two take less
// than half. CANVAS is a film edge's: a kernel of its own, for one test of a flag here cost every picture
// 9 ms at 45 MP. A tile's memory and its threads' registers come out of one store on the chip, and past
// what that holds every pixel pays, whatever the instruction that went over.
template<uint MODE, bool HUE, bool CANVAS>
kernel void spk_print_xyz(device const packed_float3* neg [[buffer(0)]], constant PrintDirect& P [[buffer(1)]],
                          device packed_float3* out [[buffer(2)]],
                          device const LutCell* lutA [[buffer(3)]], device const LutCell* lutB [[buffer(4)]],
                          device const LutCell* lutC [[buffer(5)]],
                          device const float2* paper [[buffer(6)]], device const float2* di [[buffer(7)]],
                          device const float* mask [[buffer(8)]],
                          device const packed_float3* table [[buffer(9)]],
                          device const float* hLayers [[buffer(10)]], constant float* hp [[buffer(11)]],
                          device const float* hGamut [[buffer(12)]], device const float* hMap [[buffer(13)]],
                          device const LutCell* gamutT [[buffer(14)]], device const half* glare [[buffer(15)]],
                          device const float* cmax [[buffer(16)]], device const float* m2x [[buffer(17)]], device const float* m2r [[buffer(18)]],
                          device const float* film [[buffer(19)]], uint3 at [[thread_position_in_grid]]) {
    if (at.x >= P.w || at.y >= P.h) return;
    const uint i = at.y * P.w + at.x;
    float3 c = float3(neg[i]);
    float2 st = float2(0.0f);
    if (CANVAS) {                            // `spk_overscan_film_present`: no film in a hole
        st = canvas_to_film(float(at.x), float(at.y), film);
        const float a = film_alpha_near(st, film);
        if (a < 1.0f) c = a * c + (1.0f - a) * float3(film[P_HOLE_C], film[P_HOLE_M], film[P_HOLE_Y]);
    }
    float3 q = c;                            // what the scanner sees: the paper's dyes, or the film's
    if (MODE != 2u) {
        float3 v = spk_integral(lutA, P.boxA, P.N, c);
        if (MODE == 3u) v += spk_mask_log10(mask, P.v, at.xy, uint2(P.w, P.h));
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
    if (MODE == 2u && P.v.hdr != 0u) q = spk_scan_hdr_layers(q, P.v);
    float3 xyz = fexp10(spk_integral(lutB, P.boxB, P.N, q)) + 1e-10f;
    // On a canvas the hue is the picture's alone (`negative_hue_params`): within the gate's rectangle, or a pair's second.
    if (HUE && (!CANVAS || spk_in_gate(st, film))) xyz = spk_negative_hue_pixel(i, c, xyz, hLayers, hp, hGamut, hMap, P.hueN, P.hueH, P.hueL, P.hueS);
    if (P.bw != 0u) xyz *= clamp(P.bwp[0] * xyz.y + P.bwp[1], 0.0f, 1.0f) / (xyz.y + 1e-10f);
    if (P.glare != 0u) xyz += spk_glare_field(at.xy, P, glare) * float3(P.illum[0], P.illum[1], P.illum[2]);
    float3 rgb = spk_mat_rows(P.xyz2rgb, xyz);
    if (P.gamut != 0u) {
        const float3 r = spk_mat_rows(P.cone, rgb), m = fabs(r);
        const float3 p = sign(r) * float3(fpow(m.x, 0.42f), fpow(m.y, 0.42f), fpow(m.z, 0.42f));
        const float3 u = (spk_mat_rows(P.turn, p) - float3(P.boxG[0], P.boxG[1], P.boxG[2])) * float3(P.boxG[3], P.boxG[4], P.boxG[5]);
        const uint3 cell = uint3(clamp(floor(u), 0.0f, float(P.NG - 2u)));
        // Where the table is not within a code of it (`spk_gamut_trust`), the compression itself.
        if (float(gamutT[(cell.x * P.NG + cell.y) * P.NG + cell.z].pad) > (xyz.y > P.v.white ? P.v.trustWhite : 0.000008f) || any(u < 0.0f) || any(u > float(P.NG - 1u)))
            rgb = spk_cam16(rgb, P, m2x, m2r, cmax);
        else rgb += spk_table(gamutT, P.NG, u);
    }
    if (MODE == 2u) rgb *= P.v.hdrScale;     // after the gamut, which reads absolute lightness
    out[i] = packed_float3(rgb);
}

typedef decltype(spk_print_xyz<0u, false, false>) SpkPrintXyz;
template [[host_name("spk_print_xyz_optical")]] kernel SpkPrintXyz spk_print_xyz<0u, false, false>;
template [[host_name("spk_print_xyz_hue")]] kernel SpkPrintXyz spk_print_xyz<0u, true, false>;
template [[host_name("spk_print_xyz_optical_mask")]] kernel SpkPrintXyz spk_print_xyz<3u, false, false>;
template [[host_name("spk_print_xyz_hue_mask")]] kernel SpkPrintXyz spk_print_xyz<3u, true, false>;
template [[host_name("spk_print_xyz_table")]] kernel SpkPrintXyz spk_print_xyz<1u, false, false>;
template [[host_name("spk_print_xyz_scan")]] kernel SpkPrintXyz spk_print_xyz<2u, false, false>;
template [[host_name("spk_print_xyz_optical_canvas")]] kernel SpkPrintXyz spk_print_xyz<0u, false, true>;
template [[host_name("spk_print_xyz_hue_canvas")]] kernel SpkPrintXyz spk_print_xyz<0u, true, true>;
template [[host_name("spk_print_xyz_optical_mask_canvas")]] kernel SpkPrintXyz spk_print_xyz<3u, false, true>;
template [[host_name("spk_print_xyz_hue_mask_canvas")]] kernel SpkPrintXyz spk_print_xyz<3u, true, true>;
template [[host_name("spk_print_xyz_table_canvas")]] kernel SpkPrintXyz spk_print_xyz<1u, false, true>;
template [[host_name("spk_print_xyz_scan_canvas")]] kernel SpkPrintXyz spk_print_xyz<2u, false, true>;

// --- the second: the unsharp mask, the encode, sixteen bits ----------------------------------------
// The mask's Gaussian straight from the plane, 25 reads: a tile and its two half-passes took longer.
// CANVAS: what the scan sees of the holes goes on after its sharpening (`print_scan_finish`).
template<bool CANVAS>
kernel void spk_print_finish(device const packed_float3* in [[buffer(0)]], constant PrintDirect& P [[buffer(1)]],
                             device ushort4* out [[buffer(2)]], device const float* film [[buffer(3)]],
                             uint3 at [[thread_position_in_grid]]) {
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
    if (CANVAS) o = overscan_light_near(o, canvas_to_film(float(x), float(y), film), film);
    if (P.encode != 0u) {
        o = spk_mat_rows(P.outm, o);
        o = float3(spk_encode(o.x, P.encode - 1u), spk_encode(o.y, P.encode - 1u), spk_encode(o.z, P.encode - 1u));
    }
    out[at.y * P.stride + at.x] = ushort4(ushort3(clamp(o, 0.0f, 1.0f) * 65535.0f + 0.5f), 65535);
}
typedef decltype(spk_print_finish<false>) SpkPrintFinish;
template [[host_name("spk_print_finish_plain")]] kernel SpkPrintFinish spk_print_finish<false>;
template [[host_name("spk_print_finish_canvas")]] kernel SpkPrintFinish spk_print_finish<true>;

// --- the second, for a print in Extended Dynamic Range (print_variants.cpp) ---------------------------
// The same, with the paper's extended curve between the mask and the encode. That curve scales a pixel by
// what its luminance becomes over what it is, and beside a hard edge the mask takes the luminance to
// nearly nothing: there a table's last digit is thousands of codes. A pixel like that is written to
// `doubt` ({how many, their indices}), and the host has the nodes print it.
constant float kTableError = 1e-5f, kDoubtCodes = 4.0f, kDoubtToe = 1.0f;    // of the light a pixel is made of; of 65,535, and under the curve's toe,
                                                                              // up to 66 times as steep as the print
// CANVAS: the holes' light first, and EDR by the weight the picture's light has there (`print_edr_weight`) and the film's own
// presence, as `spk_edr_weighted`.
template<bool CANVAS>
kernel void spk_print_edr(device const packed_float3* in [[buffer(0)]], constant PrintDirect& P [[buffer(1)]],
                                 device ushort4* out [[buffer(2)]], device const float* lut [[buffer(3)]],
                                 device atomic_uint* doubt [[buffer(4)]], constant uint& room [[buffer(5)]],
                                 device const float* film [[buffer(6)]], device const ushort* weight [[buffer(7)]],
                                 uint3 at [[thread_position_in_grid]]) {
    if (at.x >= P.ow || at.y >= P.oh) return;
    const int x = int(at.x + P.ox), y = int(at.y + P.oy), w = int(P.w), h = int(P.h);
    float3 o = float3(in[y * w + x]), light = fabs(o);     // light: what a table's error scales with
    if (P.unsharp != 0u) {
        const float k[5] = {P.ku[2], P.ku[1], P.ku[0], P.ku[1], P.ku[2]};
        float3 a = float3(0.0f), b = a;
        for (int v = 0; v < 5; ++v)
            for (int u = 0; u < 5; ++u) {
                const float3 t = k[v] * k[u] * float3(in[spk_reflect(y + v - 2, h) * w + spk_reflect(x + u - 2, w)]);
                a += t;
                b += k[v] * k[u] * fabs(float3(in[spk_reflect(y + v - 2, h) * w + spk_reflect(x + u - 2, w)]) - o);
            }
        o = (1.0f + P.amount) * o - P.amount * a;
        // An error a pixel shares with those round it is the picture's own, once; what the mask took between
        // them is where one error is left standing against another.
        light = 0.7f * fabs(o) + 2.0f * P.amount * b;
    }
    float k = 1.0f;
    if (CANVAS) {                            // before EDR, as the nodes have it
        const float2 st = canvas_to_film(float(x), float(y), film);
        const float a = film_alpha_near(st, film);
        o = overscan_light_near(o, st, film);
        light *= a;                          // where there is no film there is no print to be off
        k = float(weight[y * w + x]) * (1.0f / 65535.0f);
        k *= k * a;
    }
    constant float* p = P.v.edrP;
    const float Y = p[0] * o.x + p[1] * o.y + p[2] * o.z, dY = kTableError * dot(fabs(float3(p[0], p[1], p[2])), light);
    float slope;
    const float scale = spk_edr_scale(Y, P.v, lut, slope);
    const float3 lit = o * scale, e = CANVAS ? o + (lit - o) * k : lit;
    // EDR's share of the error alone: past the picture's edge, where its weight ends, the print is the plain one.
    const float3 d = k * (kTableError * light * scale + fabs(lit) * fabs(slope - 1.0f) * dY / max(Y, 1e-12f));
    float3 q[3] = {e, e - d, e + d};
    for (int i = 0; i < 3; ++i) {
        if (P.encode != 0u) {
            q[i] = spk_mat_rows(P.outm, q[i]);
            q[i] = float3(spk_encode(q[i].x, P.encode - 1u), spk_encode(q[i].y, P.encode - 1u), spk_encode(q[i].z, P.encode - 1u));
        }
        q[i] = clamp(q[i], 0.0f, 1.0f) * 65535.0f;
    }
    out[at.y * P.stride + at.x] = ushort4(ushort3(q[0] + 0.5f), 65535);
    if (k > 0.0f && (fabs(Y) < 4.0f * dY || any(max(fabs(q[1] - q[0]), fabs(q[2] - q[0])) > (Y < p[5] ? kDoubtToe : kDoubtCodes)))) {
        const uint n = atomic_fetch_add_explicit(doubt, 1u, memory_order_relaxed);
        if (n < room) atomic_store_explicit(doubt + 1u + n, at.y * P.ow + at.x, memory_order_relaxed);
    }
}

typedef decltype(spk_print_edr<false>) SpkPrintEdr;
template [[host_name("spk_print_finish_edr")]] kernel SpkPrintEdr spk_print_edr<false>;
template [[host_name("spk_print_finish_edr_canvas")]] kernel SpkPrintEdr spk_print_edr<true>;

// What the nodes are handed for those pixels: the negative round each, 5 x 5, one patch under another.
SPK_INLINE uint2 spk_patch_place(device const uint* list, constant PrintDirect& P, uint i) {
    const uint n = list[1u + i / 25u], u = i % 5u, v = (i / 5u) % 5u;
    return uint2(uint(spk_reflect(int(n % P.ow + P.ox + u) - 2, int(P.w))), uint(spk_reflect(int(n / P.ow + P.oy + v) - 2, int(P.h))));
}
kernel void spk_patch_gather(device const packed_float3* neg [[buffer(0)]], constant PrintDirect& P [[buffer(1)]],
                             device const uint* list [[buffer(2)]], device packed_float3* out [[buffer(3)]],
                             uint3 pos [[thread_position_in_grid]]) {
    const uint2 at = spk_patch_place(list, P, pos.x);
    out[pos.x] = neg[at.y * P.w + at.x];
}
// The veil the direct pass drew there: the glare node would draw another.
kernel void spk_patch_glare(device const packed_float3* in [[buffer(0)]], constant PrintDirect& P [[buffer(1)]],
                            device const uint* list [[buffer(2)]], device packed_float3* out [[buffer(3)]],
                            device const half* glare [[buffer(4)]], uint3 pos [[thread_position_in_grid]]) {
    const uint2 at = spk_patch_place(list, P, pos.x);
    const float f = spk_glare_field(at, P, glare);
    out[pos.x] = packed_float3(float3(in[pos.x]) + f * float3(P.illum[0], P.illum[1], P.illum[2]));
}
kernel void spk_patch_place_back(device const ushort4* in [[buffer(0)]], constant PrintDirect& P [[buffer(1)]],
                                 device const uint* list [[buffer(2)]], device ushort4* out [[buffer(3)]],
                                 constant uint& stride [[buffer(4)]], uint3 pos [[thread_position_in_grid]]) {
    const uint n = list[1u + pos.x];
    out[(n / P.ow) * P.stride + n % P.ow] = in[(5u * pos.x + 2u) * stride + 2u];
}

// --- the same on a film-edge canvas: what a patch cannot know by itself, by its pixels' places there.
// `spk_overscan_film_present`.
kernel void spk_patch_gather_canvas(device const packed_float3* neg [[buffer(0)]], constant PrintDirect& P [[buffer(1)]],
                                    device const uint* list [[buffer(2)]], device packed_float3* out [[buffer(3)]],
                                    device const float* film [[buffer(4)]], uint3 pos [[thread_position_in_grid]]) {
    const uint2 at = spk_patch_place(list, P, pos.x);
    const float a = film_alpha(canvas_to_film(float(at.x), float(at.y), film), film);
    out[pos.x] = packed_float3(a * float3(neg[at.y * P.w + at.x]) + (1.0f - a) * float3(film[P_HOLE_C], film[P_HOLE_M], film[P_HOLE_Y]));
}
// The picture's print with the negative's hue, and the film round it without.
kernel void spk_patch_gate(device const packed_float3* hued [[buffer(0)]], constant PrintDirect& P [[buffer(1)]],
                           device const uint* list [[buffer(2)]], device packed_float3* out [[buffer(3)]],
                           device const float* film [[buffer(4)]], device const packed_float3* bare [[buffer(5)]],
                           uint3 pos [[thread_position_in_grid]]) {
    const uint2 at = spk_patch_place(list, P, pos.x);
    out[pos.x] = spk_in_gate(canvas_to_film(float(at.x), float(at.y), film), film) ? hued[pos.x] : bare[pos.x];
}
// `spk_overscan_light`, `spk_edr_weighted` and the encode, at a patch's middle.
kernel void spk_patch_finish_canvas(device const packed_float3* in [[buffer(0)]], constant PrintDirect& P [[buffer(1)]],
                                    device const uint* list [[buffer(2)]], device ushort4* out [[buffer(3)]],
                                    device const float* lut [[buffer(4)]], device const float* film [[buffer(5)]],
                                    device const ushort* weight [[buffer(6)]], uint3 pos [[thread_position_in_grid]]) {
    const uint n = list[1u + pos.x], x = n % P.ow + P.ox, y = n / P.ow + P.oy;
    const float2 st = canvas_to_film(float(x), float(y), film);
    float3 o = overscan_light(float3(in[(5u * pos.x + 2u) * 5u + 2u]), st, film);
    float k = float(weight[y * P.w + x]) * (1.0f / 65535.0f), slope;
    k *= k;
    if (k > 0.0f) k *= film_alpha(st, film);
    constant float* p = P.v.edrP;
    o += (o * spk_edr_scale(p[0] * o.x + p[1] * o.y + p[2] * o.z, P.v, lut, slope) - o) * k;
    if (P.encode != 0u) {
        o = spk_mat_rows(P.outm, o);
        o = float3(spk_encode(o.x, P.encode - 1u), spk_encode(o.y, P.encode - 1u), spk_encode(o.z, P.encode - 1u));
    }
    out[(n / P.ow) * P.stride + n % P.ow] = ushort4(ushort3(clamp(o, 0.0f, 1.0f) * 65535.0f + 0.5f), 65535);
}

// --- the same print from one table ------------------------------------------------------------------
//
// From the paper's dyes to the output's light nothing depends on where a pixel is, but for the veil: the
// scan's integral, the black/white correction, the matrices and the gamut's compression are one function
// of three densities. `spk_print_table` is that function on a grid (spk_fast.h's cell), its values the
// signed root of the light so that the shadows are read as finely as the highlights. F is over the dyes'
// densities; W, for a print that comes out of a minilab table, is over that table's own axes, on its own
// nodes, so the table is in it. A cell's pad is what a little more light is worth after the compression --
// the veil comes before it -- and is negative where a read is over `trust` codes from the function itself:
// a pixel there takes the long way. A hue print turns with the negative too, and keeps `spk_print_xyz`.
SPK_INLINE float3 spk_root(float3 v) { return sign(v) * sqrt(fabs(v)); }
SPK_INLINE float3 spk_unroot(float3 v) { return v * fabs(v); }

// g in the table's own cells.
SPK_INLINE float3 spk_minilab_at(device const packed_float3* table, uint n, float3 g) {
    const uint3 a = min(uint3(g), n - 1u), b = min(a + 1u, n - 1u);
    const float3 f = g - float3(a);
    const uint r00 = (a.x * n + a.y) * n, r01 = (a.x * n + b.y) * n, r10 = (b.x * n + a.y) * n, r11 = (b.x * n + b.y) * n;
    const float3 t0 = mix(mix(float3(table[r00 + a.z]), float3(table[r00 + b.z]), f.z), mix(float3(table[r01 + a.z]), float3(table[r01 + b.z]), f.z), f.y);
    const float3 t1 = mix(mix(float3(table[r10 + a.z]), float3(table[r10 + b.z]), f.z), mix(float3(table[r11 + a.z]), float3(table[r11 + b.z]), f.z), f.y);
    return mix(t0, t1, f.x);
}
// The scan's log integral -> the output's linear light.
SPK_INLINE float3 spk_scan_light(float3 log_xyz, float3 veil, constant PrintDirect& P, device const float* m2x, device const float* m2r,
                                 device const float* cmax) {
    float3 xyz = fexp10(log_xyz) + 1e-10f;
    if (P.bw != 0u) xyz *= clamp(P.bwp[0] * xyz.y + P.bwp[1], 0.0f, 1.0f) / (xyz.y + 1e-10f);
    return P.v.hdrScale * spk_cam16(spk_mat_rows(P.xyz2rgb, xyz + veil), P, m2x, m2r, cmax);
}
// The corrected read of such a table at u, in cells: as `spk_table`, but each edge of the grid is bent by its
// own middle and the four round a cell are blended across it. The same cells are read; the surface has no
// step from one to the next, and a third of the error (2026-12-27: over a code in 5 % of the cells, not 13).
// A cell is read as two aligned sixteens: field by field its packed halves were five reads.
SPK_INLINE float3 spk_cell_g(uint4 a) { return as_type<float3>(a.xyz); }
SPK_INLINE float3 spk_cell_ex(uint4 a, uint4 b) { return float3(as_type<half2>(a.w).x, as_type<half2>(a.w).y, as_type<half2>(b.x).x); }
SPK_INLINE float3 spk_cell_ey(uint4 b) { const half2 u = as_type<half2>(b.x), v = as_type<half2>(b.y); return float3(u.y, v.x, v.y); }
SPK_INLINE float3 spk_cell_ez(uint4 b) { const half2 u = as_type<half2>(b.z); return float3(u.x, u.y, as_type<half2>(b.w).x); }
SPK_INLINE float3 spk_edge_table(device const LutCell* L, uint N, float3 u) {
    const float3 i = clamp(floor(u), 0.0f, float(N - 2u)), f = clamp(u - i, 0.0f, 1.0f), r = 1.0f - f, t = 4.0f * f * r;
    const uint3 k = uint3(i);
    device const uint4* p = (device const uint4*)L + 2u * ((k.x * N + k.y) * N + k.z);
    device const uint4* q = p + 2u * N * N;
    const uint n = 2u * N;
    const uint4 p0 = p[0], P0 = p[1], p1 = p[2], P1 = p[3], pN = p[n], PN = p[n + 1u], pM = p[n + 2u], PM = p[n + 3u];
    const uint4 q0 = q[0], Q0 = q[1], q1 = q[2], Q1 = q[3], qN = q[n], QN = q[n + 1u], qM = q[n + 2u];
    const float3 y0 = mix(mix(spk_cell_g(p0), spk_cell_g(p1), f.z), mix(spk_cell_g(pN), spk_cell_g(pM), f.z), f.y);
    const float3 y1 = mix(mix(spk_cell_g(q0), spk_cell_g(q1), f.z), mix(spk_cell_g(qN), spk_cell_g(qM), f.z), f.y);
    const float3 ex = r.y * (r.z * spk_cell_ex(p0, P0) + f.z * spk_cell_ex(p1, P1)) + f.y * (r.z * spk_cell_ex(pN, PN) + f.z * spk_cell_ex(pM, PM));
    const float3 ey = r.x * (r.z * spk_cell_ey(P0) + f.z * spk_cell_ey(P1)) + f.x * (r.z * spk_cell_ey(Q0) + f.z * spk_cell_ey(Q1));
    const float3 ez = r.x * (r.y * spk_cell_ez(P0) + f.y * spk_cell_ez(PN)) + f.x * (r.y * spk_cell_ez(Q0) + f.y * spk_cell_ez(QN));
    return mix(y0, y1, f.x) - (t.x * ex + t.y * ey + t.z * ez);
}
// `spk_integral`, read the same way.
SPK_INLINE float3 spk_integral16(device const LutCell* L, constant float* box, uint N, float3 c) {
    const float3 u = (c - float3(box[0], box[1], box[2])) * float3(box[3], box[4], box[5]);
    const float3 i = clamp(floor(u), 0.0f, float(N - 2u)), f = clamp(u - i, -2.0f, 3.0f), t = max(4.0f * f * (1.0f - f), 0.0f);
    const uint3 k = uint3(i);
    device const uint4* p = (device const uint4*)L + 2u * ((k.x * N + k.y) * N + k.z);
    device const uint4* q = p + 2u * N * N;
    const uint n = 2u * N;
    const uint4 p0 = p[0], P0 = p[1];
    const float3 y0 = mix(mix(spk_cell_g(p0), spk_cell_g(p[2]), f.z), mix(spk_cell_g(p[n]), spk_cell_g(p[n + 2u]), f.z), f.y);
    const float3 y1 = mix(mix(spk_cell_g(q[0]), spk_cell_g(q[2]), f.z), mix(spk_cell_g(q[n]), spk_cell_g(q[n + 2u]), f.z), f.y);
    return mix(y0, y1, f.x) - (t.x * spk_cell_ex(p0, P0) + t.y * spk_cell_ey(P0) + t.z * spk_cell_ez(P0));
}
struct PrintFunction {
    constant PrintDirect& P;
    device const float *chd, *base, *ixs;
    device const packed_float3* table;
    device const float *m2x, *m2r, *cmax;
    uint which;                                                       // 0: F, 1: W
    uint side() const { return which == 0u ? P.NF : P.NW; }
    float3 light(float3 at, float3 veil) const {
        const float3 q = which == 0u ? float3(P.boxF[0], P.boxF[1], P.boxF[2]) + at / float3(P.boxF[3], P.boxF[4], P.boxF[5])
                                     : spk_minilab_at(table, P.side, at * (float(P.side - 1u) / float(P.NW - 1u)));
        return spk_scan_light(spk_integral_exact(chd, base, ixs, P.scanN, q), veil, P, m2x, m2r, cmax);
    }
    float3 root(float3 at) const { return spk_root(light(at, 0.0f)); }
};
SPK_INLINE float3 spk_encode3(float3 v, uint mode) { return float3(spk_encode(v.x, mode), spk_encode(v.y, mode), spk_encode(v.z, mode)); }

kernel void spk_print_table(constant PrintDirect& P [[buffer(0)]], constant uint& which [[buffer(1)]],
                            device const float* chd [[buffer(2)]], device const float* base [[buffer(3)]], device const float* ixs [[buffer(4)]],
                            device const packed_float3* table [[buffer(5)]], device const float* m2x [[buffer(6)]], device const float* m2r [[buffer(7)]],
                            device const float* cmax [[buffer(8)]], device LutCell* out [[buffer(9)]], uint3 pos [[thread_position_in_grid]]) {
    const PrintFunction F = {P, chd, base, ixs, table, m2x, m2r, cmax, which};
    const uint N = F.side(), i = pos.x;
    const float3 at = float3(i / (N * N), (i / N) % N, i % N), top = float(N - 1u);
    const float3 here = F.root(at);
    out[i].g = packed_float3(here);
    for (int a = 0; a < 3; ++a) {
        float3 s = float3(0.0f);
        s[a] = 1.0f;
        out[i].ex[a] = packed_half3(at[a] < top[a] ? half3(0.5f * (here + F.root(at + s)) - F.root(at + 0.5f * s)) : half3(0.0h));
    }
    const float3 middle = min(at + 0.5f, top), light = F.light(middle, 0.0f);
    const float3 veil = 0.002f * float3(P.illum[0], P.illum[1], P.illum[2]), more = spk_mat_rows(P.xyz2rgb, veil);
    const float3 got = F.light(middle, veil) - light;
    const float worth = (more.x + more.y + more.z) > 0.0f ? (got.x + got.y + got.z) / (more.x + more.y + more.z) : 1.0f;
    out[i].pad = half(clamp(worth, 0.001f, 2.0f));
}
kernel void spk_print_table_trust(constant PrintDirect& P [[buffer(0)]], constant uint& which [[buffer(1)]],
                                  device const float* chd [[buffer(2)]], device const float* base [[buffer(3)]], device const float* ixs [[buffer(4)]],
                                  device const packed_float3* table [[buffer(5)]], device const float* m2x [[buffer(6)]], device const float* m2r [[buffer(7)]],
                                  device const float* cmax [[buffer(8)]], device LutCell* t [[buffer(9)]], uint3 pos [[thread_position_in_grid]]) {
    const PrintFunction F = {P, chd, base, ixs, table, m2x, m2r, cmax, which};
    const uint N = F.side(), i = pos.x;
    const float3 at = float3(i / (N * N), (i / N) % N, i % N);
    if (any(at > float(N) - 1.5f)) return;                             // the last corner of an axis begins no cell
    float worst = 0.0f;
    for (int s = 0; s < 9; ++s) {
        const float3 u = at + (s == 8 ? float3(0.5f) : float3(s & 1 ? 0.8f : 0.2f, s & 2 ? 0.8f : 0.2f, s & 4 ? 0.8f : 0.2f));
        float3 a = spk_unroot(spk_edge_table(t, N, u)), b = F.light(u, 0.0f);
        // Paper white under EDR (`print_variants`): half a code there is several after its curve.
        if (P.v.edr != 0u && dot(float3(P.v.edrP[0], P.v.edrP[1], P.v.edrP[2]), b) > 0.95f * P.v.white) worst = INFINITY;
        if (P.encode != 0u) {
            a = spk_encode3(clamp(spk_mat_rows(P.outm, a), 0.0f, 1.0f), P.encode - 1u);
            b = spk_encode3(clamp(spk_mat_rows(P.outm, b), 0.0f, 1.0f), P.encode - 1u);
        }
        const float3 e = fabs(a - b) * 65535.0f;
        worst = max(worst, max(e.x, max(e.y, e.z)));
    }
    if (!(worst <= P.trust)) t[i].pad = -t[i].pad;
}

// The light between the two passes: its signed root, -1/16 to 25/16, on 21 bits a channel -- two thirds
// of three floats' bytes, and one read where they are three. (Sixteen bits were 9 to 15 codes out where
// the unsharp mask takes a lamp's rounding to the black beside it.)
SPK_INLINE uint2 spk_pack_root(float3 s) {
    const uint3 v = uint3(clamp((s + 0.25f) * (1.0f / 1.5f), 0.0f, 1.0f) * 2097151.0f + 0.5f);
    return uint2(v.x | (v.y << 21), (v.y >> 11) | (v.z << 10));
}
SPK_INLINE float3 spk_unpack_light(uint2 v) {
    return spk_unroot(float3(uint3(v.x & 0x1FFFFFu, (v.x >> 21) | ((v.y & 0x3FFu) << 11), v.y >> 10)) * (1.5f / 2097151.0f) - 0.25f);
}

SPK_INLINE void spk_put_root(device uint2* out, uint i, float3 s, constant PrintDirect& P) {
    if (P.loose != 0u) ((device packed_float3*)out)[i] = packed_float3(spk_unroot(s));
    else out[i] = spk_pack_root(s);
}
// The film in front of the enlarger at a canvas's pixel, and where on the strip that is: none of it in a hole (`spk_overscan_film_present`).
SPK_INLINE float3 spk_film_there(float3 c, uint2 at, device const float* film, thread float2& st) {
    st = canvas_to_film(float(at.x), float(at.y), film);
    const float a = film_alpha_near(st, film);
    return a < 1.0f ? a * c + (1.0f - a) * float3(film[P_HOLE_C], film[P_HOLE_M], film[P_HOLE_Y]) : c;
}

constant uint kReadW = 32u, kReadH = 16u;                                // the group `print_direct.cpp` dispatches
struct PrintLong { packed_float3 v; uint at; };                      // the paper's densities, or (at's top bit) the minilab table's axes
// MODE and CANVAS as `spk_print_xyz` has them.
template<uint MODE, bool CANVAS>
kernel void spk_print_read(device const packed_float3* neg [[buffer(0)]], constant PrintDirect& P [[buffer(1)]],
                           device uint2* out [[buffer(2)]],
                           device const LutCell* lutA [[buffer(3)]], device const LutCell* lutB [[buffer(4)]],
                           device const LutCell* lutC [[buffer(5)]],
                           device const float2* paper [[buffer(6)]], device const float2* di [[buffer(7)]],
                           device const LutCell* F [[buffer(8)]], device const packed_float3* table [[buffer(9)]],
                           device const LutCell* W [[buffer(10)]], device const half* veil [[buffer(11)]],
                           device const float* cmax [[buffer(12)]], device const float* m2x [[buffer(13)]], device const float* m2r [[buffer(14)]],
                           device const float* film [[buffer(15)]], device const float* mask [[buffer(16)]],
                           uint3 at [[thread_position_in_grid]], uint lane [[thread_index_in_threadgroup]]) {
    threadgroup PrintLong later[kReadW * kReadH];
    threadgroup atomic_uint waiting;
    if (lane == 0u) atomic_store_explicit(&waiting, 0u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const float3 illum = float3(P.illum[0], P.illum[1], P.illum[2]);
    const uint i = at.y * P.w + at.x;
    if (at.x < P.w && at.y < P.h) {
    float3 c = float3(neg[i]);
    float2 st;
    if (CANVAS) c = spk_film_there(c, at.xy, film, st);
    float3 q = c, g = float3(0.0f);
    float guard = 0.0f;
    if (MODE != 2u) {
        float3 v = spk_integral16(lutA, P.boxA, P.N, c);
        if (MODE == 3u) v += spk_mask_log10(mask, P.v, at.xy, uint2(P.w, P.h));
        if (MODE == 1u) {
            v = P.epPlain != 0u ? v + float3(P.epLog[0], P.epLog[1], P.epLog[2])
                                : log10(max(fexp10(v) * float3(P.ep[0], P.ep[1], P.ep[2]) + float3(P.ep[3], P.ep[4], P.ep[5]), 0.0f) + 1e-10f);
            const float3 pos = spk_curve3_ends(di, P.spanDi, v);
            g = clamp((pos - float3(P.lo[0], P.lo[1], P.lo[2])) * float3(P.inv[0], P.inv[1], P.inv[2]), 0.0f, 1.0f) * float(P.side - 1u);
            guard = 1.0f;
            if (P.lo[4] > 0.0f) {
                guard = clamp(((pos.x + pos.y + pos.z) * (1.0f / 3.0f) - P.lo[1] - P.lo[3]) * P.lo[4], 0.0f, 1.0f);
                guard = guard * guard * (3.0f - 2.0f * guard);
                if (guard < 1.0f) v = spk_integral16(lutC, P.boxA, P.N, c);
            }
        }
        if (guard < 1.0f) {
            v = P.ePlain != 0u ? v + float3(P.eLog[0], P.eLog[1], P.eLog[2])
                               : log10(max(fexp10(v) * float3(P.e[0], P.e[1], P.e[2]) + float3(P.e[3], P.e[4], P.e[5]), 0.0f) * float3(P.e[6], P.e[7], P.e[8]) + 1e-10f);
            q = spk_curve3(paper, P.spanPaper, v);
            if (MODE == 1u && guard > 0.0f) q += guard * (spk_minilab_at(table, P.side, g) - q);
        }
    }
    if (MODE == 2u && P.v.hdr != 0u) q = spk_scan_hdr_layers(q, P.v);
    const bool whole = MODE == 1u && guard >= 1.0f;                   // all of it out of the minilab's table
    device const LutCell* L = whole ? W : F;
    const uint N = whole ? P.NW : P.NF;
    const float3 u = whole ? g * (float(P.NW - 1u) / float(P.side - 1u))
                           : (q - float3(P.boxF[0], P.boxF[1], P.boxF[2])) * float3(P.boxF[3], P.boxF[4], P.boxF[5]);
    const uint3 k = uint3(clamp(floor(u), 0.0f, float(N - 2u)));
    const float worth = float(L[(k.x * N + k.y) * N + k.z].pad);
    if (worth < 0.0f || any(u < 0.0f) || any(u > float(N - 1u))) {
        later[atomic_fetch_add_explicit(&waiting, 1u, memory_order_relaxed)] = {packed_float3(whole ? g : q), at.x | (at.y << 15) | (whole ? 1u << 31 : 0u)};
    } else {
        float3 s = spk_edge_table(L, N, u);
        if (P.glare != 0u) s = spk_root(spk_unroot(s) + (worth * spk_glare_field(at.xy, P, veil)) * spk_mat_rows(P.xyz2rgb, illum));
        spk_put_root(out, i, s, P);
    }
    }
    // The pixels the tables do not hold, together: one in twenty of them spread over a frame had every
    // group of 32 waiting for the long way (16.5 ms at 45 MP; 7.6 without them).
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (lane < atomic_load_explicit(&waiting, memory_order_relaxed)) {
        const PrintLong l = later[lane];
        const uint2 p = uint2(l.at & 0x7FFFu, (l.at >> 15) & 0x7FFFu);
        const float3 v = float3(l.v), q = (l.at >> 31) != 0u ? spk_minilab_at(table, P.side, v) : v;
        const float glare = P.glare != 0u ? spk_glare_field(p, P, veil) : 0.0f;
        spk_put_root(out, p.y * P.w + p.x, spk_root(spk_scan_light(spk_integral(lutB, P.boxB, P.N, q), glare * illum, P, m2x, m2r, cmax)), P);
    }
}
typedef decltype(spk_print_read<0u, false>) SpkPrintRead;
template [[host_name("spk_print_read_optical")]] kernel SpkPrintRead spk_print_read<0u, false>;
template [[host_name("spk_print_read_table")]] kernel SpkPrintRead spk_print_read<1u, false>;
template [[host_name("spk_print_read_scan")]] kernel SpkPrintRead spk_print_read<2u, false>;
template [[host_name("spk_print_read_optical_mask")]] kernel SpkPrintRead spk_print_read<3u, false>;
template [[host_name("spk_print_read_optical_canvas")]] kernel SpkPrintRead spk_print_read<0u, true>;
template [[host_name("spk_print_read_table_canvas")]] kernel SpkPrintRead spk_print_read<1u, true>;
template [[host_name("spk_print_read_scan_canvas")]] kernel SpkPrintRead spk_print_read<2u, true>;
template [[host_name("spk_print_read_optical_mask_canvas")]] kernel SpkPrintRead spk_print_read<3u, true>;

// A hue print turns with the negative between the scan and the gamut, so only the gamut is from a table:
// what the compression adds, as `spk_gamut_table` has it, on edges and half the grid.
kernel void spk_gamut_edges(constant PrintDirect& P [[buffer(0)]], device const float* m2x [[buffer(1)]], device const float* m2r [[buffer(2)]],
                            device const float* cmax [[buffer(3)]], device LutCell* out [[buffer(4)]], uint3 pos [[thread_position_in_grid]]) {
    const uint N = P.NG, i = pos.x;
    const float3 at = float3(i / (N * N), (i / N) % N, i % N);
    const float3 here = spk_gamut_added(at, P, m2x, m2r, cmax);
    out[i].g = packed_float3(here);
    for (int a = 0; a < 3; ++a) {
        float3 s = float3(0.0f);
        s[a] = 1.0f;
        out[i].ex[a] = packed_half3(half3(0.5f * (here + spk_gamut_added(at + s, P, m2x, m2r, cmax)) - spk_gamut_added(at + 0.5f * s, P, m2x, m2r, cmax)));
    }
    out[i].pad = 0.0h;
}
kernel void spk_gamut_edges_trust(constant PrintDirect& P [[buffer(0)]], device const float* m2x [[buffer(1)]], device const float* m2r [[buffer(2)]],
                                  device const float* cmax [[buffer(3)]], device LutCell* t [[buffer(4)]], uint3 pos [[thread_position_in_grid]]) {
    const uint N = P.NG, i = pos.x;
    const float3 at = float3(i / (N * N), (i / N) % N, i % N);
    if (any(at > float(N) - 1.5f)) return;
    float worst = 0.0f;
    for (int s = 0; s < 9; ++s) {
        const float3 u = at + (s == 8 ? float3(0.5f) : float3(s & 1 ? 0.8f : 0.2f, s & 2 ? 0.8f : 0.2f, s & 4 ? 0.8f : 0.2f));
        float3 rgb;
        const float3 added = spk_gamut_added(u, P, m2x, m2r, cmax, rgb), e = fabs(spk_edge_table(t, N, u) - added);
        const float3 slope = min(16.0f, 0.6f * exp2(-0.55f * log2(max(rgb + added, 1e-6f))));
        worst = max(worst, max(max(e.x * slope.x, e.y * slope.y), e.z * slope.z));
    }
    t[i].pad = worst * 65535.0f <= P.trust ? 1.0h : -1.0h;
}
template<bool MASK, bool CANVAS>
kernel void spk_print_read_hue(device const packed_float3* neg [[buffer(0)]], constant PrintDirect& P [[buffer(1)]],
                               device uint2* out [[buffer(2)]],
                               device const LutCell* lutA [[buffer(3)]], device const LutCell* lutB [[buffer(4)]],
                               device const float2* paper [[buffer(5)]], device const LutCell* gamutT [[buffer(6)]],
                               device const float* hLayers [[buffer(7)]], constant float* hp [[buffer(8)]],
                               device const float* hGamut [[buffer(9)]], device const float* hMap [[buffer(10)]], device const half* veil [[buffer(11)]],
                               device const float* cmax [[buffer(12)]], device const float* m2x [[buffer(13)]], device const float* m2r [[buffer(14)]],
                               device const float* film [[buffer(15)]], device const float* mask [[buffer(16)]],
                               uint3 at [[thread_position_in_grid]], uint lane [[thread_index_in_threadgroup]]) {
    threadgroup PrintLong later[kReadW * kReadH];
    threadgroup atomic_uint waiting;
    if (lane == 0u) atomic_store_explicit(&waiting, 0u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (at.x < P.w && at.y < P.h) {
        const uint i = at.y * P.w + at.x;
        float3 c = float3(neg[i]);
        float2 st;
        if (CANVAS) c = spk_film_there(c, at.xy, film, st);
        float3 v = spk_integral16(lutA, P.boxA, P.N, c);
        if (MASK) v += spk_mask_log10(mask, P.v, at.xy, uint2(P.w, P.h));
        v = P.ePlain != 0u ? v + float3(P.eLog[0], P.eLog[1], P.eLog[2])
                           : log10(max(fexp10(v) * float3(P.e[0], P.e[1], P.e[2]) + float3(P.e[3], P.e[4], P.e[5]), 0.0f) * float3(P.e[6], P.e[7], P.e[8]) + 1e-10f);
        float3 xyz = fexp10(spk_integral16(lutB, P.boxB, P.N, spk_curve3(paper, P.spanPaper, v))) + 1e-10f;
        if (P.hueOn != 0u && (!CANVAS || spk_in_gate(st, film))) xyz = spk_negative_hue_pixel(i, c, xyz, hLayers, hp, hGamut, hMap, P.hueN, P.hueH, P.hueL, P.hueS);
        if (P.glare != 0u) xyz += spk_glare_field(at.xy, P, veil) * float3(P.illum[0], P.illum[1], P.illum[2]);
        const float3 rgb = spk_mat_rows(P.xyz2rgb, xyz);
        const float3 r = spk_mat_rows(P.cone, rgb), m = fabs(r);
        const float3 p = sign(r) * float3(fpow(m.x, 0.42f), fpow(m.y, 0.42f), fpow(m.z, 0.42f));
        const float3 u = (spk_mat_rows(P.turn, p) - float3(P.boxG[0], P.boxG[1], P.boxG[2])) * float3(P.boxG[3], P.boxG[4], P.boxG[5]);
        const uint3 k = uint3(clamp(floor(u), 0.0f, float(P.NG - 2u)));
        if (float(gamutT[(k.x * P.NG + k.y) * P.NG + k.z].pad) < 0.0f || xyz.y > P.v.white || any(u < 0.0f) || any(u > float(P.NG - 1u)))
            later[atomic_fetch_add_explicit(&waiting, 1u, memory_order_relaxed)] = {packed_float3(rgb), at.x | (at.y << 15)};
        else spk_put_root(out, i, spk_root(rgb + spk_edge_table(gamutT, P.NG, u)), P);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (lane < atomic_load_explicit(&waiting, memory_order_relaxed)) {
        const PrintLong l = later[lane];
        spk_put_root(out, (l.at >> 15) * P.w + (l.at & 0x7FFFu), spk_root(spk_cam16(float3(l.v), P, m2x, m2r, cmax)), P);
    }
}
typedef decltype(spk_print_read_hue<false, false>) SpkPrintReadHue;
template [[host_name("spk_print_read_hue")]] kernel SpkPrintReadHue spk_print_read_hue<false, false>;
template [[host_name("spk_print_read_hue_mask")]] kernel SpkPrintReadHue spk_print_read_hue<true, false>;
template [[host_name("spk_print_read_hue_canvas")]] kernel SpkPrintReadHue spk_print_read_hue<false, true>;
template [[host_name("spk_print_read_hue_mask_canvas")]] kernel SpkPrintReadHue spk_print_read_hue<true, true>;

// `spk_print_finish` for that plane. The mask's Gaussian by rows and then down them, the rows once a
// group in threadgroup memory: 2.8 ms at 45 MP where 25 reads a pixel were 4.3.
template<bool CANVAS>
kernel void spk_print_finish16(device const uint2* in [[buffer(0)]], constant PrintDirect& P [[buffer(1)]],
                               device ushort4* out [[buffer(2)]], device const float* film [[buffer(3)]],
                               uint3 grid [[thread_position_in_grid]], uint3 l [[thread_position_in_threadgroup]]) {
    threadgroup packed_float3 rows[(kReadH + 4u) * kReadW];
    const uint2 at = grid.xy + uint2(P.partX, P.partY);
    const int x = int(at.x + P.ox), y = int(at.y + P.oy), w = int(P.w), h = int(P.h);
    if (P.unsharp != 0u) {
        const int xs[5] = {spk_reflect(min(x - 2, w + 1), w), spk_reflect(min(x - 1, w + 1), w), spk_reflect(min(x, w + 1), w), spk_reflect(min(x + 1, w + 1), w), spk_reflect(min(x + 2, w + 1), w)};
        for (uint n = l.y; n < kReadH + 4u; n += kReadH) {
            const int r = spk_reflect(min(y - int(l.y) + int(n) - 2, h + 1), h) * w;
            rows[n * kReadW + l.x] = packed_float3(P.ku[0] * spk_unpack_light(in[r + xs[2]]) + P.ku[1] * (spk_unpack_light(in[r + xs[1]]) + spk_unpack_light(in[r + xs[3]])) +
                                                   P.ku[2] * (spk_unpack_light(in[r + xs[0]]) + spk_unpack_light(in[r + xs[4]])));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (at.x >= P.ow || at.y >= P.oh) return;
    float3 o = spk_unpack_light(in[y * w + x]);
    if (P.unsharp != 0u) {
        threadgroup const packed_float3* r = rows + l.y * kReadW + l.x;
        const float3 a = P.ku[0] * float3(r[2u * kReadW]) + P.ku[1] * (float3(r[kReadW]) + float3(r[3u * kReadW])) + P.ku[2] * (float3(r[0]) + float3(r[4u * kReadW]));
        o = (1.0f + P.amount) * o - P.amount * a;
    }
    if (CANVAS) o = overscan_light_near(o, canvas_to_film(float(x), float(y), film), film);
    if (P.encode != 0u) o = spk_encode3(spk_mat_rows(P.outm, o), P.encode - 1u);
    out[at.y * P.stride + at.x] = ushort4(ushort3(clamp(o, 0.0f, 1.0f) * 65535.0f + 0.5f), 65535);
}
typedef decltype(spk_print_finish16<false>) SpkPrintFinish16;
template [[host_name("spk_print_finish16")]] kernel SpkPrintFinish16 spk_print_finish16<false>;
template [[host_name("spk_print_finish16_canvas")]] kernel SpkPrintFinish16 spk_print_finish16<true>;
