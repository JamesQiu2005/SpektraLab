// film_direct.metal -- the film side as five passes: the scene to the developed, grained negative.
//
// The nodes this stands for: the spectral upsample and exposure, halation's scatter and bounces, the
// log and the film's curves, the DIR couplers, and the grain with its blur. What makes it short is
// what is never written: the bounces and the couplers' diffusion (their half-size sums are read where they are used, `pyramid.metal`),
// the log, the density before the couplers and the density before the grain.
//
// `film_direct.cpp` says when it runs. SPK_FILM_NODES=1 is the nodes.
#include "spk_fast.h"
#include "grain_draw.h"

constant float kHalf[4] = {0.25573757106324374f, 0.16695958532041283f, 0.06550438063379789f, 0.011798462982545622f};

struct FilmDirect {
    uint w, h, cw, ch, cp;                  // the frame; its half-size plane and that plane's pad
    uint side, positive, seed, fw, x0, y0;  // the upsampling table's side; the grain's frame and place in it
    uint ox, oy, ow, oh;                    // the part of the frame that is developed
    uint levels;                            // the grain table's densities
    float gain, tc[9];
    float k0[9], k1[15], w0[3], w1[3];      // the two small scatter Gaussians, 3 channels a tap from the centre out; their weights
    float mixA[3], mixB[3];                 // scatter: a raw + b (sum)
    float bounceA[3], bounceB[3];
    float spanFilm[7], spanCoupler[7];
    float dmax[3], M[9];
    float grainSpan[7], grainLevel[9], blur[3];
};

SPK_INLINE float4 spk_mitchell4(float f) {      // `mitchell` at f + 1, f, f - 1, f - 2
    const float a = f + 1.0f, b = f, c = 1.0f - f, d = 2.0f - f;
    const float2 n = float2(b, c), o = float2(a, d);
    const float2 in = ((7.0f / 6.0f) * n - 2.0f) * n * n + 8.0f / 9.0f;
    const float2 out = (((-7.0f / 18.0f) * o + 2.0f) * o - 10.0f / 3.0f) * o + 16.0f / 9.0f;
    return float4(out.x, in.x, in.y, out.y);
}
// `spk_upsample_expose`: the scene's RGB -> the film's exposure.
SPK_INLINE float3 spk_film_raw(float3 rgb, constant FilmDirect& P, device const packed_float3* lut) {
    constant float* m = P.tc;
    const float3 X = float3(m[0] * rgb.x + m[1] * rgb.y + m[2] * rgb.z, m[3] * rgb.x + m[4] * rgb.y + m[5] * rgb.z,
                            m[6] * rgb.x + m[7] * rgb.y + m[8] * rgb.z);
    const float b = X.x + X.y + X.z, den = max(b, 1e-10f);
    const float omx = 1.0f - X.x / den;
    const float2 tc = clamp(float2(omx * omx, (X.y / den) / max(omx, 1e-10f)), 0.0f, 1.0f) * float(P.side - 1u);
    const int L = int(P.side);
    const int2 at = min(int2(tc), L - 2);
    const float4 wx = spk_mitchell4(tc.x - float(at.x)), wy = spk_mitchell4(tc.y - float(at.y));
    float3 a = float3(0.0f);
    for (int i = 0; i < 4; ++i) {
        device const packed_float3* row = lut + safe_index(at.x - 1 + i, L) * L;
        a += wx[i] * (wy[0] * float3(row[safe_index(at.y - 1, L)]) + wy[1] * float3(row[at.y]) + wy[2] * float3(row[at.y + 1]) +
                      wy[3] * float3(row[safe_index(at.y + 2, L)]));
    }
    a /= (wx.x + wx.y + wx.z + wx.w) * (wy.x + wy.y + wy.z + wy.w);
    return a * (isnan(b) ? 0.0f : b) * P.gain;
}

// The half-size sum under full-resolution pixel (x, y): `spk_pyr_up`'s sixteen reads.
SPK_INLINE float3 spk_doubled(device const packed_float3* c, constant FilmDirect& P, int x, int y) {
    const int cp = int(P.cp), cw = int(P.cw) + 2 * cp;
    const int cx = (x >> 1) + cp, cy = (y >> 1) + cp, sx = (x & 1) ? 1 : -1, sy = (y & 1) ? 1 : -1;   // the pad is 4: never outside
    const int4 ox = int4(cx, cx + sx, cx - sx, cx + 2 * sx), oy = int4(cy, cy + sy, cy - sy, cy + 2 * sy) * cw;
    float3 a = float3(0.0f);
    for (int v = 0; v < 4; ++v)
        a += kHalf[v] * (kHalf[0] * float3(c[oy[v] + ox[0]]) + kHalf[1] * float3(c[oy[v] + ox[1]]) +
                         kHalf[2] * float3(c[oy[v] + ox[2]]) + kHalf[3] * float3(c[oy[v] + ox[3]]));
    return 4.0f * a;
}
SPK_INLINE float3 v3(constant float* p) { return float3(p[0], p[1], p[2]); }

// --- halving, of something made from the full-resolution pixel (`spk_pyr_down`) -------------------
constant int kDT = 16, kDF = 2 * 16 + 6;
SPK_INLINE void spk_halve(threadgroup packed_float3* src, threadgroup packed_float3* mid, constant FilmDirect& P,
                      device packed_float3* out, uint3 gid, uint ti) {
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (int k = int(ti); k < kDF * kDT; k += kDT * kDT) {
        const int o = (k / kDT) * kDF + 2 * (k % kDT) + 3;
        mid[k] = packed_float3(kHalf[0] * (float3(src[o]) + float3(src[o + 1])) + kHalf[1] * (float3(src[o - 1]) + float3(src[o + 2])) +
                               kHalf[2] * (float3(src[o - 2]) + float3(src[o + 3])) + kHalf[3] * (float3(src[o - 3]) + float3(src[o + 4])));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const int tx = int(ti) % kDT, ty = int(ti) / kDT, x = int(gid.x) * kDT + tx, y = int(gid.y) * kDT + ty;
    const int cw = int(P.cw + 2u * P.cp), ch = int(P.ch + 2u * P.cp);
    if (x >= cw || y >= ch) return;
    const int o = (2 * ty + 3) * kDT + tx, r = kDT;
    out[y * cw + x] = packed_float3(kHalf[0] * (float3(mid[o]) + float3(mid[o + r])) + kHalf[1] * (float3(mid[o - r]) + float3(mid[o + 2 * r])) +
                                    kHalf[2] * (float3(mid[o - 2 * r]) + float3(mid[o + 3 * r])) + kHalf[3] * (float3(mid[o - 3 * r]) + float3(mid[o + 4 * r])));
}
#define SPK_HALVE_FROM(expr)                                                                         \
    threadgroup packed_float3 src[kDF * kDF];                                                        \
    threadgroup packed_float3 mid[kDF * kDT];                                                        \
    const int fx = 2 * (int(gid.x) * kDT - int(P.cp)) - 3, fy = 2 * (int(gid.y) * kDT - int(P.cp)) - 3; \
    for (int k = int(ti); k < kDF * kDF; k += kDT * kDT) {                                           \
        const int x = clamp(fx + k % kDF, 0, int(P.w) - 1), y = clamp(fy + k / kDF, 0, int(P.h) - 1); \
        src[k] = packed_float3(expr);                                                                \
    }                                                                                                \
    spk_halve(src, mid, P, out, gid, ti);

// The exposure as a plane. It was made afresh from the scene in the two passes that want it, in their
// tiles: 26 ms at 45 MP for the two, 14 with this and a plane to read.
kernel void spk_film_expose(device const packed_float3* scene [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                            device const packed_float3* lut [[buffer(2)]], device packed_float3* out [[buffer(3)]],
                            uint i [[thread_position_in_grid]]) {
    if (i < P.w * P.h) out[i] = packed_float3(spk_film_raw(float3(scene[i]), P, lut));
}

// --- halation's scatter: two small Gaussians in the tile, the wide ones' sum from half size --------
constant int kST = 24, kSS = 24 + 8;
template<int R>
SPK_INLINE float3 spk_small(threadgroup const packed_float3* src, threadgroup packed_float3* mid, constant float* k, uint ti) {
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (int i = int(ti); i < kSS * kST; i += kST * kST) {
        const int o = (i / kST) * kSS + i % kST + 4;
        float3 a = v3(k) * float3(src[o]);
        for (int t = 1; t <= R; ++t) a += v3(k + 3 * t) * (float3(src[o - t]) + float3(src[o + t]));
        mid[i] = packed_float3(a);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const int o = (int(ti) / kST + 4) * kST + int(ti) % kST;
    float3 a = v3(k) * float3(mid[o]);
    for (int t = 1; t <= R; ++t) a += v3(k + 3 * t) * (float3(mid[o - t * kST]) + float3(mid[o + t * kST]));
    return a;
}
kernel void spk_film_scatter(device const packed_float3* raw [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                             device packed_float3* out [[buffer(2)]], device const packed_float3* wide [[buffer(3)]],
                             uint3 gid [[threadgroup_position_in_grid]], uint ti [[thread_index_in_threadgroup]]) {
    threadgroup packed_float3 src[kSS * kSS];
    threadgroup packed_float3 mid[kSS * kST];
    const int x0 = int(gid.x) * kST, y0 = int(gid.y) * kST;
    for (int i = int(ti); i < kSS * kSS; i += kST * kST) {
        const int x = spk_reflect(x0 - 4 + i % kSS, int(P.w)), y = spk_reflect(y0 - 4 + i / kSS, int(P.h));
        src[i] = raw[uint(y) * P.w + uint(x)];
    }
    float3 sum = v3(P.w0) * spk_small<2>(src, mid, P.k0, ti);
    sum += v3(P.w1) * spk_small<4>(src, mid, P.k1, ti);
    const int tx = int(ti) % kST, ty = int(ti) / kST, x = x0 + tx, y = y0 + ty;
    if (x >= int(P.w) || y >= int(P.h)) return;
    sum += spk_doubled(wide, P, x, y);
    out[uint(y) * P.w + uint(x)] = packed_float3(v3(P.mixA) * float3(raw[uint(y) * P.w + uint(x)]) + v3(P.mixB) * sum);
}

// --- the couplers' inhibition, straight to half size ----------------------------------------------
// BOUNCES: halation's bounces come as their half-size sum, else `exposed` already has them.
template<bool BOUNCES>
SPK_INLINE float3 spk_exposed(device const packed_float3* exposed, device const packed_float3* bounces, constant FilmDirect& P, int x, int y) {
    const float3 e = float3(exposed[uint(y) * P.w + uint(x)]);
    return BOUNCES ? v3(P.bounceA) * e + v3(P.bounceB) * spk_doubled(bounces, P, x, y) : e;
}
SPK_INLINE float3 spk_inhibition(float3 raw, constant FilmDirect& P, device const float2* film) {
    float3 c = spk_curve3(film, P.spanFilm, log10(max(raw, 0.0f) + 1e-10f));
    if (P.positive != 0u) c = v3(P.dmax) - c;
    return c.x * v3(P.M) + c.y * v3(P.M + 3) + c.z * v3(P.M + 6);
}
template<bool BOUNCES>
kernel void spk_film_inhibit(device const packed_float3* exposed [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                             device const float2* film [[buffer(2)]], device packed_float3* out [[buffer(3)]],
                             device const packed_float3* bounces [[buffer(4)]],
                             uint3 gid [[threadgroup_position_in_grid]], uint ti [[thread_index_in_threadgroup]]) {
    SPK_HALVE_FROM(spk_inhibition(spk_exposed<BOUNCES>(exposed, bounces, P, x, y), P, film))
}
// The same at full size, for couplers with a Gaussian too narrow to halve.
template<bool BOUNCES>
kernel void spk_film_inhibit_full(device const packed_float3* exposed [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                                  device const float2* film [[buffer(2)]], device packed_float3* out [[buffer(3)]],
                                  device const packed_float3* bounces [[buffer(4)]], uint3 at [[thread_position_in_grid]]) {
    if (at.x >= P.w || at.y >= P.h) return;
    out[at.y * P.w + at.x] = packed_float3(spk_inhibition(spk_exposed<BOUNCES>(exposed, bounces, P, int(at.x), int(at.y)), P, film));
}

// --- the developed negative ------------------------------------------------------------------------
// COUPLERS: their diffusion as its half-size sum, else a full plane. GRAIN: drawn here; its own small
// blur is the next pass.
template<bool BOUNCES, bool COUPLERS, bool GRAIN>
kernel void spk_film_develop(device const packed_float3* exposed [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                             device const float2* developed [[buffer(2)]],
                             device packed_float3* out [[buffer(3)]], device const packed_float3* bounces [[buffer(4)]],
                             device const packed_float3* couplers [[buffer(5)]],
                             device const float2* gMean [[buffer(6)]], device const float* gDev [[buffer(7)]],
                             uint3 at [[thread_position_in_grid]]) {
    if (at.x >= P.ow || at.y >= P.oh) return;
    const int x = int(at.x + P.ox), y = int(at.y + P.oy);
    const uint i = uint(y) * P.w + uint(x);
    const float3 raw = spk_exposed<BOUNCES>(exposed, bounces, P, x, y);
    const float3 v = log10(max(raw, 0.0f) + 1e-10f) - (COUPLERS ? spk_doubled(couplers, P, x, y) : float3(couplers[i]));
    float3 d = spk_curve3_ends(developed, P.spanCoupler, v);
    if (GRAIN) d = spk_grain_pixel(d, (at.y + P.y0) * P.fw + at.x + P.x0, P.seed, P.grainSpan, P.grainLevel, P.levels, gMean, gDev);
    out[at.y * P.ow + at.x] = packed_float3(d);
}

// The draws alone, over a density some other node made.
kernel void spk_film_grain(device const packed_float3* in [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                           device packed_float3* out [[buffer(2)]], device const float2* gMean [[buffer(3)]],
                           device const float* gDev [[buffer(4)]], uint3 at [[thread_position_in_grid]]) {
    if (at.x >= P.w || at.y >= P.h) return;
    const uint i = at.y * P.w + at.x;
    out[i] = packed_float3(spk_grain_pixel(float3(in[i]), (at.y + P.y0) * P.fw + at.x + P.x0, P.seed, P.grainSpan, P.grainLevel, P.levels, gMean, gDev));
}

// The grain's own blur, sigma < 0.84 px: radius 2, scipy's 'reflect' edge.
kernel void spk_film_grain_blur(device const packed_float3* in [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                                device packed_float3* out [[buffer(2)]], uint3 at [[thread_position_in_grid]]) {
    if (at.x >= P.ow || at.y >= P.oh) return;
    const int x = int(at.x), y = int(at.y), w = int(P.ow), h = int(P.oh);
    const float k[5] = {P.blur[2], P.blur[1], P.blur[0], P.blur[1], P.blur[2]};
    const int xs[5] = {spk_reflect(x - 2, w), spk_reflect(x - 1, w), x, spk_reflect(x + 1, w), spk_reflect(x + 2, w)};
    float3 a = float3(0.0f);
    for (int v = 0; v < 5; ++v) {
        const int r = spk_reflect(y + v - 2, h) * w;
        a += k[v] * (k[0] * float3(in[r + xs[0]]) + k[1] * float3(in[r + xs[1]]) + k[2] * float3(in[r + xs[2]]) +
                     k[3] * float3(in[r + xs[3]]) + k[4] * float3(in[r + xs[4]]));
    }
    out[at.y * P.ow + at.x] = packed_float3(a);
}

typedef decltype(spk_film_inhibit<true>) SpkInhibit;
template [[host_name("spk_film_inhibit_b")]] kernel SpkInhibit spk_film_inhibit<true>;
template [[host_name("spk_film_inhibit_p")]] kernel SpkInhibit spk_film_inhibit<false>;
typedef decltype(spk_film_inhibit_full<true>) SpkInhibitFull;
template [[host_name("spk_film_inhibit_full_b")]] kernel SpkInhibitFull spk_film_inhibit_full<true>;
template [[host_name("spk_film_inhibit_full_p")]] kernel SpkInhibitFull spk_film_inhibit_full<false>;
typedef decltype(spk_film_develop<true, true, true>) SpkDevelop;
template [[host_name("spk_film_develop_bcg")]] kernel SpkDevelop spk_film_develop<true, true, true>;
template [[host_name("spk_film_develop_bc")]] kernel SpkDevelop spk_film_develop<true, true, false>;
template [[host_name("spk_film_develop_bg")]] kernel SpkDevelop spk_film_develop<true, false, true>;
template [[host_name("spk_film_develop_b")]] kernel SpkDevelop spk_film_develop<true, false, false>;
template [[host_name("spk_film_develop_cg")]] kernel SpkDevelop spk_film_develop<false, true, true>;
template [[host_name("spk_film_develop_c")]] kernel SpkDevelop spk_film_develop<false, true, false>;
template [[host_name("spk_film_develop_g")]] kernel SpkDevelop spk_film_develop<false, false, true>;
template [[host_name("spk_film_develop_")]] kernel SpkDevelop spk_film_develop<false, false, false>;
