// film_direct.metal -- the film side as five passes: the scene to the developed, grained negative.
//
// The nodes this stands for: the spectral upsample and exposure, halation's scatter and bounces, the
// log and the film's curves, the DIR couplers, and the grain with its blur. The passes over the frame:
// the exposure, its halving, the scatter (with all the halation in it), the couplers' inhibition halved,
// and the develop (with the grain and its blur). What makes it short is what is never written: the
// bounces and the couplers' diffusion (their coarse sums are doubled in the tile that reads them,
// `pyramid.metal`), the log, the density before the couplers, before the grain and before its blur.
//
// Tried for the same work and no faster (45 MP, 2026-12-27): the exposure and its halving in one tile
// (6.6 ms for 6.2), halves in the coarse blurs' tiles (2 of 9 ms, and a code of mean error), a
// preview's four scatter Gaussians in the scatter's tile (1.4 ms slower), and no wait between a
// preview's steps (0.1 ms).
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
    float late;                             // the exposure's gain, given after the halation; `gain` before it
    uint sx, sy, sw, sh;                    // the part of the frame whose exposure is kept past the halation
    uint reach;                             // the widest small Gaussian's radius
    float k2[30], w2[3];                    // a third small scatter Gaussian, where the pixel is that size
    uint quarter;                           // whether the half-size sum has a quarter-size one still to be added
    uint loose;                             // whether the raw exposure is three floats a pixel and not `spk_pack`'s
    float amount;                           // the grain's
    float meter;                            // the light meter's gain, first of all: `node_auto_exposure`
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
    rgb *= P.meter;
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
// The half-size sum's cells under a tile, C x C of them from (cx, cy), with the quarter-size sum doubled
// onto them: `rows` first, then (a barrier later) `cells`. N: the threads.
template<int C, int N>
SPK_INLINE void spk_cells_rows(device const packed_float3* quarter, constant FilmDirect& P, int cx, int cy,
                               threadgroup packed_float3* rows, uint ti) {
    const int cp = int(P.cp), qw = (int(P.cw) + 1) / 2, qh = (int(P.ch) + 1) / 2, sw = qw + 2 * cp, top = (cy >> 1) - 2;
    if (P.quarter == 0u) return;
    for (int k = int(ti); k < (C / 2 + 5) * C; k += N) {
        const int x = cx + k % C, c = x >> 1, s = (x & 1) ? 1 : -1, r = clamp(top + k / C + cp, 0, qh + 2 * cp - 1) * sw + cp;
        // No lambda: the app's kernels are compiled for macOS 14 (build_engine_mac.sh), whose Metal has none.
        const int lo = -cp, hi = qw - 1 + cp;
        rows[k] = packed_float3(kHalf[0] * float3(quarter[r + clamp(c, lo, hi)]) + kHalf[1] * float3(quarter[r + clamp(c + s, lo, hi)]) +
                                kHalf[2] * float3(quarter[r + clamp(c - s, lo, hi)]) + kHalf[3] * float3(quarter[r + clamp(c + 2 * s, lo, hi)]));
    }
}
template<int C, int N>
SPK_INLINE void spk_cells(device const packed_float3* half_, constant FilmDirect& P, int cx, int cy,
                          threadgroup const packed_float3* rows, threadgroup packed_float3* cells, uint ti) {
    const int cp = int(P.cp), cw = int(P.cw) + 2 * cp, ch = int(P.ch) + 2 * cp, top = (cy >> 1) - 2;
    for (int k = int(ti); k < C * C; k += N) {
        const int y = cy + k / C, o = ((y >> 1) - top) * C + k % C, s = (y & 1) ? C : -C;
        float3 a = float3(half_[clamp(y + cp, 0, ch - 1) * cw + clamp(cx + k % C + cp, 0, cw - 1)]);
        if (P.quarter != 0u) a += 4.0f * (kHalf[0] * float3(rows[o]) + kHalf[1] * float3(rows[o + s]) + kHalf[2] * float3(rows[o - s]) + kHalf[3] * float3(rows[o + 2 * s]));
        cells[k] = packed_float3(a);
    }
}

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

// An exposure in 21 bits a channel, 8 bytes a pixel for 12: five of exponent and sixteen of mantissa, so
// 7.6e-6 of the value at worst, from 2^-20 to 2^12 of the scene's white. A film's curve starts at a
// thousandth: what is under the least, at eight stops up on the slider too, develops to the clear base.
constant uint kPackLeast = (127u - 20u) << 16, kPackMost = (1u << 21) - 1u;
SPK_INLINE uint2 spk_pack(float3 v) {
    const uint3 b = (as_type<uint3>(max(v, 0.0f)) + 64u) >> 7;
    const uint3 u = min(select(b - kPackLeast, uint3(0u), b < kPackLeast), kPackMost);
    return uint2(u.x | (u.y << 21), (u.y >> 11) | (u.z << 10));
}
SPK_INLINE float3 spk_unpack(uint2 p) {
    const uint3 u = uint3(p.x & kPackMost, (p.x >> 21) | ((p.y & 0x3FFu) << 11), p.y >> 10);
    return as_type<float3>((u + kPackLeast) << 7);
}
// The raw exposure: a region's is packed where nothing comes between its making and the scatter. The highlights' lift, the canvas with
// its light and the camera's lens work on it as three floats, as a whole frame's always is.
SPK_INLINE float3 spk_raw(device const uint2* raw, uint i, constant FilmDirect& P) {
    return P.loose != 0u ? float3(((device const packed_float3*)raw)[i]) : spk_unpack(raw[i]);
}

// The exposure as a plane. It was made afresh from the scene in the two passes that want it, in their
// tiles: 26 ms at 45 MP for the two, 14 with this and a plane to read.
// PACK: as `spk_pack` has it, else three floats, for the blurs that read a plane.
template<bool PACK>
kernel void spk_film_expose(device const packed_float3* scene [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                            device const packed_float3* lut [[buffer(2)]], device uint* out [[buffer(3)]],
                            uint i [[thread_position_in_grid]]) {
    if (i >= P.w * P.h) return;
    const float3 e = spk_film_raw(float3(scene[i]), P, lut);
    if (PACK) ((device uint2*)out)[i] = spk_pack(e);
    else ((device packed_float3*)out)[i] = packed_float3(e);
}
kernel void spk_film_halve(device const uint2* raw [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                           device packed_float3* out [[buffer(2)]],
                           uint3 gid [[threadgroup_position_in_grid]], uint ti [[thread_index_in_threadgroup]]) {
    SPK_HALVE_FROM(spk_raw(raw, uint(y) * P.w + uint(x), P))
}

// The same, and each group's largest exposure: what `node_boost` and `node_headroom` normalise by, for `spk_film_lift`.
kernel void spk_film_expose_max(device const packed_float3* scene [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                                device const packed_float3* lut [[buffer(2)]], device packed_float3* out [[buffer(3)]],
                                device float* most [[buffer(4)]], uint3 at [[thread_position_in_grid]],
                                uint3 gid [[threadgroup_position_in_grid]], uint3 groups [[threadgroups_per_grid]],
                                uint ti [[thread_index_in_threadgroup]], uint sg [[simdgroup_index_in_threadgroup]],
                                uint sgs [[simdgroups_per_threadgroup]]) {
    threadgroup float part[64];
    float m = -INFINITY;
    if (at.x < P.w && at.y < P.h) {
        const uint i = at.y * P.w + at.x;
        const float3 v = spk_film_raw(float3(scene[i]), P, lut);
        out[i] = packed_float3(v);
        m = max(v.x, max(v.y, v.z));
    }
    m = simd_max(m);
    if (simd_is_first()) part[sg] = m;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (ti != 0u) return;
    for (uint s = 0u; s < sgs; ++s) m = max(m, part[s]);
    most[gid.y * groups.x + gid.x] = m;
}

// --- halation's scatter: two small Gaussians in the tile, the wide ones' sum from half size --------
// One Gaussian of radius K over a tile of T with R round it, its rows and then its columns.
template<int T, int R, int K>
SPK_INLINE float3 spk_small(threadgroup const packed_float3* src, threadgroup packed_float3* mid, constant float* k, uint ti) {
    constexpr int S = T + 2 * R;
    for (int i = int(ti); i < (T + 2 * K) * T; i += T * T) {
        const int o = (i / T + R - K) * S + i % T + R;
        float3 a = v3(k) * float3(src[o]);
        for (int t = 1; t <= K; ++t) a += v3(k + 3 * t) * (float3(src[o - t]) + float3(src[o + t]));
        mid[i] = packed_float3(a);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const int o = int(ti) + K * T;
    float3 a = v3(k) * float3(mid[o]);
    for (int t = 1; t <= K; ++t) a += v3(k + 3 * t) * (float3(mid[o - t * T]) + float3(mid[o + t * T]));
    return a;
}
// A tile's half-size sum is doubled a row and then a column, and the Gaussians share their reads: the
// sixteen reads a pixel of `spk_doubled` were 5 of this pass's 10 ms at 45 MP. T: the tile. R: the widest
// Gaussian's radius, what the tile has round it. THREE: `k2` too (24 MP of 36 mm film: 2.5 px), and
// then one at a time in one Gaussian's memory, because a larger tile saves more than shared reads do.
// PACK: as `spk_pack` has it, else three floats, for a plane that is still to be blurred.
template<int T, int R, bool THREE, bool PACK>
kernel void spk_film_scatter(device const uint2* raw [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                             device uint* out [[buffer(2)]], device const packed_float3* wide [[buffer(3)]],
                             device const packed_float3* wider [[buffer(4)]],
                             uint3 gid [[threadgroup_position_in_grid]], uint ti [[thread_index_in_threadgroup]]) {
    constexpr int S = T + 2 * R, N = T * T, C = T / 2 + 4, kRows = (C / 2 + 5) * C, kSum = kRows + C * C + C * T;
    threadgroup packed_float3 src[S * S];
    threadgroup packed_float3 m0[S * T > kSum ? S * T : kSum];                // the sum's three steps, then a Gaussian's
    threadgroup packed_float3 m1[THREE ? 1 : S * T];
    const int x0 = int(gid.x) * T + int(P.sx), y0 = int(gid.y) * T + int(P.sy), tx = int(ti) % T, ty = int(ti) / T;
    const int cx = x0 / 2 - 2, cy = y0 / 2 - 2;
    threadgroup packed_float3* cells = m0 + kRows;
    threadgroup packed_float3* across = cells + C * C;
    spk_cells_rows<C, N>(wider, P, cx, cy, m0, ti);
    for (int i = int(ti); i < S * S; i += N) {
        const int x = spk_reflect(x0 - R + i % S, int(P.w)), y = spk_reflect(y0 - R + i / S, int(P.h));
        src[i] = packed_float3(spk_raw(raw, uint(y) * P.w + uint(x), P));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    spk_cells<C, N>(wide, P, cx, cy, m0, cells, ti);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (int(ti) < C * T) {
        const int c = ty * C + tx / 2 + 2, s = (tx & 1) ? 1 : -1;
        across[ti] = packed_float3(kHalf[0] * float3(cells[c]) + kHalf[1] * float3(cells[c + s]) + kHalf[2] * float3(cells[c - s]) + kHalf[3] * float3(cells[c + 2 * s]));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const int d = (ty / 2 + 2) * T + tx, s = (ty & 1) ? T : -T;
    float3 sum = 4.0f * (kHalf[0] * float3(across[d]) + kHalf[1] * float3(across[d + s]) + kHalf[2] * float3(across[d - s]) + kHalf[3] * float3(across[d + 2 * s]));
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (THREE) {
        sum += v3(P.w0) * spk_small<T, R, 2>(src, m0, P.k0, ti);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sum += v3(P.w1) * spk_small<T, R, 4>(src, m0, P.k1, ti);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sum += v3(P.w2) * spk_small<T, R, R>(src, m0, P.k2, ti);
    } else {
        for (int i = int(ti); i < S * T; i += N) {
            const int o = (i / T) * S + i % T + R;
            const float3 c = float3(src[o]);
            float3 a = v3(P.k0) * c, b = v3(P.k1) * c;
            for (int t = 1; t <= R; ++t) {
                const float3 p = float3(src[o - t]) + float3(src[o + t]);
                if (t <= 2) a += v3(P.k0 + 3 * t) * p;
                b += v3(P.k1 + 3 * t) * p;
            }
            m0[i] = packed_float3(a);
            m1[i] = packed_float3(b);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        const int o = (ty + R) * T + tx;
        float3 a = v3(P.k0) * float3(m0[o]), b = v3(P.k1) * float3(m1[o]);
        for (int t = 1; t <= 2; ++t) a += v3(P.k0 + 3 * t) * (float3(m0[o - t * T]) + float3(m0[o + t * T]));
        for (int t = 1; t <= R; ++t) b += v3(P.k1 + 3 * t) * (float3(m1[o - t * T]) + float3(m1[o + t * T]));
        sum += v3(P.w0) * a + v3(P.w1) * b;
    }
    const int x = x0 + tx - int(P.sx), y = y0 + ty - int(P.sy);
    if (x >= int(P.sw) || y >= int(P.sh)) return;
    const float3 e = v3(P.mixA) * float3(src[(ty + R) * S + tx + R]) + v3(P.mixB) * sum;
    const uint i = uint(y) * P.sw + uint(x);
    if (PACK) ((device uint2*)out)[i] = spk_pack(e);
    else ((device packed_float3*)out)[i] = packed_float3(e);
}

// What that makes on the frame's four edge lines, before the bounces, halved along the line: the picture's
// replicated edge, which the bounces are blurs of (`spk_pyr_two`'s `rim`).
kernel void spk_film_rim(device const uint2* raw [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                         device packed_float3* rim [[buffer(2)]], device const packed_float3* wide [[buffer(3)]],
                         uint i [[thread_position_in_grid]]) {
    const uint cw = P.cw + 2u * P.cp, ch = P.ch + 2u * P.cp;
    const bool across = i < 2u * cw;
    const uint j = across ? i : i - 2u * cw, line = across ? cw : ch;
    const int at = int(j % line) - int(P.cp), w = int(P.w), h = int(P.h), last = across ? w - 1 : h - 1;
    const bool far = j >= line;
    float3 a = float3(0.0f);
    for (int t = 0; t < 8; ++t) {
        const int s = clamp(2 * at - 3 + t, 0, last);
        const int x = across ? s : far ? w - 1 : 0, y = across ? (far ? h - 1 : 0) : s;
        float3 sum = spk_doubled(wide, P, x, y);
        const int R = int(P.reach);
        for (int v = -R; v <= R; ++v)
            for (int u = -R; u <= R; ++u) {
                const float3 r = spk_raw(raw, uint(spk_reflect(y + v, h)) * P.w + uint(spk_reflect(x + u, w)), P);
                if (abs(u) <= 2 && abs(v) <= 2) sum += v3(P.w0) * v3(P.k0 + 3 * abs(u)) * v3(P.k0 + 3 * abs(v)) * r;
                if (abs(u) <= 4 && abs(v) <= 4) sum += v3(P.w1) * v3(P.k1 + 3 * abs(u)) * v3(P.k1 + 3 * abs(v)) * r;
                sum += v3(P.w2) * v3(P.k2 + 3 * abs(u)) * v3(P.k2 + 3 * abs(v)) * r;
            }
        const float k = kHalf[t < 4 ? 3 - t : t - 4];
        a += k * (v3(P.mixA) * spk_raw(raw, uint(y) * P.w + uint(x), P) + v3(P.mixB) * sum);
    }
    rim[i] = packed_float3(a);
}

// --- the couplers' inhibition, straight to half size ----------------------------------------------
// FROM: what `exposed` is. 0, the exposure with its halation; 1, the same without the bounces, which come
// as their half-size sum; 2, as 0 and packed.
template<int FROM>
SPK_INLINE float3 spk_exposed(device const packed_float3* exposed, device const packed_float3* bounces, constant FilmDirect& P, int x, int y) {
    const uint i = uint(y) * P.w + uint(x);
    if (FROM == 2) return P.late * spk_unpack(((device const uint2*)exposed)[i]);
    const float3 e = float3(exposed[i]);
    return P.late * (FROM == 1 ? v3(P.bounceA) * e + v3(P.bounceB) * spk_doubled(bounces, P, x, y) : e);
}
SPK_INLINE float3 spk_inhibition(float3 raw, constant FilmDirect& P, device const float2* film) {
    float3 c = spk_curve3(film, P.spanFilm, log10(max(raw, 0.0f) + 1e-10f));
    if (P.positive != 0u) c = v3(P.dmax) - c;
    return c.x * v3(P.M) + c.y * v3(P.M + 3) + c.z * v3(P.M + 6);
}
template<int FROM>
kernel void spk_film_inhibit(device const packed_float3* exposed [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                             device const float2* film [[buffer(2)]], device packed_float3* out [[buffer(3)]],
                             device const packed_float3* bounces [[buffer(4)]],
                             uint3 gid [[threadgroup_position_in_grid]], uint ti [[thread_index_in_threadgroup]]) {
    SPK_HALVE_FROM(spk_inhibition(spk_exposed<FROM>(exposed, bounces, P, x, y), P, film))
}
// The same at full size, for couplers with a Gaussian too narrow to halve.
template<int FROM>
kernel void spk_film_inhibit_full(device const packed_float3* exposed [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                                  device const float2* film [[buffer(2)]], device packed_float3* out [[buffer(3)]],
                                  device const packed_float3* bounces [[buffer(4)]], uint3 at [[thread_position_in_grid]]) {
    if (at.x >= P.w || at.y >= P.h) return;
    out[at.y * P.w + at.x] = packed_float3(spk_inhibition(spk_exposed<FROM>(exposed, bounces, P, int(at.x), int(at.y)), P, film));
}

// --- the developed negative ------------------------------------------------------------------------
// One visit to a tile of 32 x 32. COUPLERS: their diffusion as its half-size sum, doubled for the tile a row and then a
// column (sixteen reads for each pixel were 5 ms at 45 MP), else a full plane. GRAIN: the plain grain's draws, and its
// own blur (sigma < 0.84 px: radius 2, scipy's 'reflect' edge) over them: the pixels round the tile are made again for
// it, a quarter more of them, and a grain's draw is its pixel's own; what goes is a plane of the frame's size, written
// and read. KNOTS: the curve's table (`spk_curve3_knots`). Then the amount, `spk_film_grain_visit`'s sum of the clean density and the grained: at 1 it is the grained
// one to the bit. Without GRAIN the clean density is written, by the same statement: what a grain edit restores and
// draws over again is the plane this pass would have had.
constant int kGT = 32, kGS = 32 + 4, kGThreads = 32 * 16;
template<int FROM, bool KNOTS>
SPK_INLINE float3 spk_developed(device const packed_float3* exposed, device const packed_float3* bounces, constant FilmDirect& P,
                                device const float2* developed, int x, int y, float3 held) {
    const float3 v = log10(max(spk_exposed<FROM>(exposed, bounces, P, x, y), 0.0f) + 1e-10f) - held;
    return KNOTS ? spk_curve3_knots((device const float4*)developed, P.spanCoupler, v) : spk_curve3_ends(developed, P.spanCoupler, v);
}
template<int FROM, bool COUPLERS, bool GRAIN, bool KNOTS>
kernel void spk_film_develop(device const packed_float3* exposed [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                             device const float2* developed [[buffer(2)]],
                             device packed_float3* out [[buffer(3)]], device const packed_float3* bounces [[buffer(4)]],
                             device const packed_float3* couplers [[buffer(5)]],
                             device const float2* gMean [[buffer(6)]], device const packed_half4* gDev [[buffer(7)]],
                             device const packed_float3* wider [[buffer(8)]],
                             uint3 gid [[threadgroup_position_in_grid]], uint ti [[thread_index_in_threadgroup]]) {
    threadgroup packed_float3 dens[kGS * kGS];
    threadgroup packed_float3 work[kGS * kGT];
    const int x0 = int(gid.x) * kGT, y0 = int(gid.y) * kGT, w = int(P.ow), h = int(P.oh);
    constexpr int C = kGS / 2 + 5, kRows = (C / 2 + 5) * C;
    // The plane round the developed part is the frame's; only at the frame's own edge does the blur mirror.
    const int fx = x0 - 2 + int(P.ox), fy = y0 - 2 + int(P.oy);
    const int left = (max(fx, 0) >> 1) - 2, top = (max(fy, 0) >> 1) - 2;
    if (COUPLERS) {
        threadgroup packed_float3* cells = dens + kRows;       // the densities' memory, before there are any
        spk_cells_rows<C, kGThreads>(wider, P, left, top, dens, ti);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        spk_cells<C, kGThreads>(couplers, P, left, top, dens, cells, ti);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (int k = int(ti); k < C * kGS; k += kGThreads) {
            const int x = spk_reflect(fx + k % kGS, int(P.w)), s = (x & 1) ? 1 : -1;
            const int c = (k / kGS) * C + clamp((x >> 1) - left, 2, C - 3);
            work[k] = packed_float3(kHalf[0] * float3(cells[c]) + kHalf[1] * float3(cells[c + s]) + kHalf[2] * float3(cells[c - s]) + kHalf[3] * float3(cells[c + 2 * s]));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    // A thread's own pixels first, whose clean density it keeps, then the ring round the tile.
    float3 clean[kGT * kGT / kGThreads];
    for (int n = 0; ; ++n) {
        const int own = int(ti) + n * kGThreads, r = own - kGT * kGT;
        int u, v;
        if (r < 0) { u = own % kGT + 2; v = own / kGT + 2; }
        else if (!GRAIN || r >= kGS * kGS - kGT * kGT) break;
        else if (r < 4 * kGS) { u = r % kGS; v = r / kGS; v += v < 2 ? 0 : kGT; }
        else { const int q = r - 4 * kGS; u = q % 4; u += u < 2 ? 0 : kGT; v = q / 4 + 2; }
        const int ax = x0 - 2 + u, ay = y0 - 2 + v;
        if (ax >= w + 2 || ay >= h + 2) continue;
        const int x = spk_reflect(ax + int(P.ox), int(P.w)), y = spk_reflect(ay + int(P.oy), int(P.h));
        float3 held;
        if (COUPLERS) {
            const int q = ((y >> 1) - top) * kGS + u, s = (y & 1) ? kGS : -kGS;
            held = 4.0f * (kHalf[0] * float3(work[q]) + kHalf[1] * float3(work[q + s]) + kHalf[2] * float3(work[q - s]) + kHalf[3] * float3(work[q + 2 * s]));
        } else {
            held = float3(couplers[uint(y) * P.w + uint(x)]);
        }
        const float3 d = spk_developed<FROM, KNOTS>(exposed, bounces, P, developed, x, y, held);
        if (!GRAIN) {
            if (ax < w && ay < h) out[uint(ay) * P.ow + uint(ax)] = packed_float3(d);
            continue;
        }
        if (r < 0) clean[n] = d;
        dens[v * kGS + u] = packed_float3(spk_grain_pixel(d, (uint(y) - P.oy + P.y0) * P.fw + uint(x) - P.ox + P.x0,
                                                          P.seed, P.grainSpan, P.grainLevel, P.levels, gMean, gDev));
    }
    if (!GRAIN) return;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    // Rows and then columns, the centre and both pairs in one expression: `spk_film_grain_visit`'s order and its
    // multiply-adds, which draws this same grain over a restored negative.
    for (int k = int(ti); k < kGS * kGT; k += kGThreads) {
        const int o = (k / kGT) * kGS + k % kGT + 2;
        work[k] = packed_float3(P.blur[0] * float3(dens[o]) + P.blur[1] * (float3(dens[o - 1]) + float3(dens[o + 1])) +
                                P.blur[2] * (float3(dens[o - 2]) + float3(dens[o + 2])));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (int n = 0; n < kGT * kGT / kGThreads; ++n) {
        const int k = int(ti) + n * kGThreads, x = x0 + k % kGT, y = y0 + k / kGT, o = k + 2 * kGT;
        if (x >= w || y >= h) continue;
        const float3 sum = P.blur[0] * float3(work[o]) + P.blur[1] * (float3(work[o - kGT]) + float3(work[o + kGT])) +
                           P.blur[2] * (float3(work[o - 2 * kGT]) + float3(work[o + 2 * kGT]));
        out[uint(y) * P.ow + uint(x)] = packed_float3((1.0f - P.amount) * clean[n] + P.amount * sum);
    }
}

// The same, a pixel at a time, for what the pass above does not take: no couplers, and a coupler curve on the node's own
// search. COUPLERS: 0 a full plane, 1 its half-size sum, 2 none -- the film's own curve (`developed` is that then). CURVE: 0 the three even grids, 1 cells with a knot in them (`spk_curve3_knots`),
// 2 the node's own search, for an axis that turns back. The grain is `spk_film_grain_visit`'s.
template<int FROM, int COUPLERS, int CURVE>
kernel void spk_film_develop_v(device const packed_float3* exposed [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                               device const float2* developed [[buffer(2)]],
                               device packed_float3* out [[buffer(3)]], device const packed_float3* bounces [[buffer(4)]],
                               device const packed_float3* couplers [[buffer(5)]],
                               device const float* xa [[buffer(6)]], device const float* inv [[buffer(7)]],
                               device const float* ys [[buffer(8)]], constant uint& K [[buffer(9)]],
                               uint3 at [[thread_position_in_grid]]) {
    if (at.x >= P.ow || at.y >= P.oh) return;
    const int x = int(at.x + P.ox), y = int(at.y + P.oy);
    float3 v = log10(max(spk_exposed<FROM>(exposed, bounces, P, x, y), 0.0f) + 1e-10f);
    if (COUPLERS == 1) v -= spk_doubled(couplers, P, x, y);
    if (COUPLERS == 0) v -= float3(couplers[uint(y) * P.w + uint(x)]);
    const float3 d = CURVE == 0 ? spk_curve3_ends(developed, P.spanCoupler, v)
                   : CURVE == 1 ? spk_curve3_knots((device const float4*)developed, P.spanCoupler, v)
                   : float3(interp_channel(xa, inv, ys, K, 0u, v.x), interp_channel(xa, inv, ys, K, 1u, v.y), interp_channel(xa, inv, ys, K, 2u, v.z));
    out[at.y * P.ow + at.x] = packed_float3(d);
}
// The draws alone, over a density some other node made.
kernel void spk_film_grain(device const packed_float3* in [[buffer(0)]], constant FilmDirect& P [[buffer(1)]],
                           device packed_float3* out [[buffer(2)]], device const float2* gMean [[buffer(3)]],
                           device const packed_half4* gDev [[buffer(4)]], uint3 at [[thread_position_in_grid]]) {
    if (at.x >= P.w || at.y >= P.h) return;
    const uint i = at.y * P.w + at.x;
    out[i] = packed_float3(spk_grain_pixel(float3(in[i]), (at.y + P.y0) * P.fw + at.x + P.x0, P.seed, P.grainSpan, P.grainLevel, P.levels, gMean, gDev));
}

typedef decltype(spk_film_expose<true>) SpkExpose;
template [[host_name("spk_film_expose_k")]] kernel SpkExpose spk_film_expose<true>;
template [[host_name("spk_film_expose_p")]] kernel SpkExpose spk_film_expose<false>;
typedef decltype(spk_film_scatter<24, 4, false, true>) SpkScatter;
// Smaller float tiles for constrained pipelines (#224). At 8x8, C == T so all C*T reads still fit.
#define SPK_SCATTER(NAME, T, R, THREE)                                                                              \
    template [[host_name("spk_film_scatter_" NAME "k")]] kernel SpkScatter spk_film_scatter<T, R, THREE, true>;      \
    template [[host_name("spk_film_scatter_" NAME "p")]] kernel SpkScatter spk_film_scatter<T, R, THREE, false>;     \
    template [[host_name("spk_film_scatter_" NAME "p_16")]] kernel SpkScatter spk_film_scatter<16, R, THREE, false>; \
    template [[host_name("spk_film_scatter_" NAME "p_8")]] kernel SpkScatter spk_film_scatter<8, R, THREE, false>;
SPK_SCATTER("3", 24, 3, false)
SPK_SCATTER("4", 24, 4, false)
SPK_SCATTER("8", 24, 8, true)
SPK_SCATTER("9", 22, 9, true)
typedef decltype(spk_film_inhibit<0>) SpkInhibit;
template [[host_name("spk_film_inhibit_p")]] kernel SpkInhibit spk_film_inhibit<0>;
template [[host_name("spk_film_inhibit_b")]] kernel SpkInhibit spk_film_inhibit<1>;
template [[host_name("spk_film_inhibit_k")]] kernel SpkInhibit spk_film_inhibit<2>;
typedef decltype(spk_film_inhibit_full<0>) SpkInhibitFull;
template [[host_name("spk_film_inhibit_full_p")]] kernel SpkInhibitFull spk_film_inhibit_full<0>;
template [[host_name("spk_film_inhibit_full_b")]] kernel SpkInhibitFull spk_film_inhibit_full<1>;
template [[host_name("spk_film_inhibit_full_k")]] kernel SpkInhibitFull spk_film_inhibit_full<2>;
typedef decltype(spk_film_develop<0, true, true, true>) SpkDevelop;
typedef decltype(spk_film_develop_v<0, 0, 0>) SpkDevelopV;
#define SPK_DEVELOP_T(NAME, FROM, KNOTS, n)                                                                                   \
    template [[host_name("spk_film_develop_" NAME "cg" n)]] kernel SpkDevelop spk_film_develop<FROM, true, true, KNOTS>;      \
    template [[host_name("spk_film_develop_" NAME "c" n)]] kernel SpkDevelop spk_film_develop<FROM, true, false, KNOTS>;      \
    template [[host_name("spk_film_develop_" NAME "g" n)]] kernel SpkDevelop spk_film_develop<FROM, false, true, KNOTS>;      \
    template [[host_name("spk_film_develop_" NAME n)]] kernel SpkDevelop spk_film_develop<FROM, false, false, KNOTS>;
#define SPK_DEVELOP(NAME, FROM)                                                                                               \
    SPK_DEVELOP_T(NAME, FROM, false, "") SPK_DEVELOP_T(NAME, FROM, true, "n")                                                 \
    template [[host_name("spk_film_develop_v" NAME "cs")]] kernel SpkDevelopV spk_film_develop_v<FROM, 1, 2>;                 \
    template [[host_name("spk_film_develop_v" NAME "fs")]] kernel SpkDevelopV spk_film_develop_v<FROM, 0, 2>;                 \
    template [[host_name("spk_film_develop_v" NAME "ne")]] kernel SpkDevelopV spk_film_develop_v<FROM, 2, 0>;                 \
    template [[host_name("spk_film_develop_v" NAME "nk")]] kernel SpkDevelopV spk_film_develop_v<FROM, 2, 1>;                 \
    template [[host_name("spk_film_develop_v" NAME "ns")]] kernel SpkDevelopV spk_film_develop_v<FROM, 2, 2>;
SPK_DEVELOP("p", 0)
SPK_DEVELOP("b", 1)
SPK_DEVELOP("k", 2)
