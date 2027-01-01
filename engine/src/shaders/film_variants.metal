// film_variants.metal -- the grain that `film_direct.metal`'s develop pass does not draw where it stands, in one visit to
// the clean negative (`film_variants.cpp` says which that is), and what the frame's own maximum does to the exposure.
//
// Every one of the node's grains is one sum: (1 - k) clean + k (own blur of the clean + the draws, each under the blur it
// goes through). An amount k that is not 1 needs the clean density and the grained one's neighbours at once; a dye
// cloud's blur belongs to one sub-layer of one channel, so that sub-layer is drawn by itself; Grain Softness blurs the
// draws and not the picture. The node wrote a plane for each step of that: here the draws are made into a tile, which
// is what a draw keyed on the frame's pixel allows, and blurred there.
#include "grain_draw.h"

constant int kPacks = 5, kTaps = 6;

// The draws come as **signals**: the particles of some sub-layers of one channel, with one blur of their own. Four go
// side by side, a pack: that is what one call of the random generator makes, and at 45 MP on 35 mm it is all of it (red,
// green, blue's two fine sub-layers, blue's coarse one with its cloud). A pack for each clouded sub-layer was 18.6 ms
// there.
struct FilmGrain {
    uint w, h, fw, x0, y0;                  // the plane; the frame it is in and where
    uint seed, levels, from, packs, soft, wide;   // the packs a tile holds, [from, packs); soft: the clean density has its own blur
    uint cw, ch, cp;                        // the wide draws' half-size sum, as `Blur::HalfSum` stores it
    float amount;
    float own[3];
    float span[7], level[9];
    float micro[2], base[3];                // the micro-structure's field, and the density it multiplies besides the picture's
    uint kind[kPacks], r[kPacks];           // 0: particles; 1: the micro-structure
    uint channel[kPacks * 4], table[kPacks * 4];
    float carry[kPacks * 4];                // how much of the clean density goes under the signal's blur with it; 0 and
    float on[kPacks * 4];                   // no taps where a pack has fewer than four
    float taps[kPacks * kTaps * 4];         // from the centre out, 4 signals a tap
};

// What pack g draws at one pixel, before its blurs.
SPK_INLINE float4 spk_grain_value(float3 d, uint pixel, uint g, constant FilmGrain& P, device const float2* mean, device const packed_half4* dev) {
    if (P.kind[g] == 0u) {
        const uint4 r = philox4x32_10(uint4(pixel, 0x6772u, g, 0u), uint2(P.seed, 0u));
        float4 out = float4(0.0f);
        for (uint s = 0u; s < 4u; ++s) {
            const uint q = 4u * g + s, c = P.channel[q], t = P.table[q];
            if (P.on[q] == 0.0f) break;
            out[s] = spk_grain_drawn(P.carry[q] * d[c], d[c], c, t, r[s], P.span, P.level, P.levels, mean, dev);
        }
        return out;
    }
    // A lognormal field of mean 1 times the density, less the density: the field over the picture's own density and not
    // over the drawn one, whose product with a field this narrow (under 0.09) is a second-order remainder.
    const uint4 r = philox4x32_10(uint4(pixel, 0x6D73u, 0u, 0u), uint2(P.seed, 0u));
    const float2 q = sqrt(-2.0f * fast::log(float2(u01(r.x), u01(r.y)))), t = 6.283185307179586f * float2(u01(r.z), u01(r.w));
    const float3 z = float3(q.x * fast::cos(t.x), q.x * fast::sin(t.x), q.y * fast::cos(t.y));
    return float4((exp(P.micro[0] + P.micro[1] * z) - 1.0f) * (d + float3(P.base[0], P.base[1], P.base[2])), 0.0f);
}
SPK_INLINE uint spk_grain_place(int x, int y, constant FilmGrain& P) { return (uint(y) + P.y0) * P.fw + uint(x) + P.x0; }
SPK_INLINE float3 spk_grain_unpack(float4 v, uint g, constant FilmGrain& P) {
    float3 a = float3(0.0f);
    for (uint s = 0u; s < 4u; ++s) a += select(float3(0.0f), float3(v[s]), uint3(0u, 1u, 2u) == uint3(P.channel[4u * g + s]));
    return a;
}

constant float kUp[4] = {0.25573757106324374f, 0.16695958532041283f, 0.06550438063379789f, 0.011798462982545622f};
SPK_INLINE float3 spk_grain_wide(device const packed_float3* c, constant FilmGrain& P, int x, int y) {    // `spk_pyr_up`'s reads
    const int cp = int(P.cp), cw = int(P.cw) + 2 * cp;
    const int cx = (x >> 1) + cp, cy = (y >> 1) + cp, sx = (x & 1) ? 1 : -1, sy = (y & 1) ? 1 : -1;
    const int4 ox = int4(cx, cx + sx, cx - sx, cx + 2 * sx), oy = int4(cy, cy + sy, cy - sy, cy + 2 * sy) * cw;
    float3 a = float3(0.0f);
    for (int v = 0; v < 4; ++v)
        a += kUp[v] * (kUp[0] * float3(c[oy[v] + ox[0]]) + kUp[1] * float3(c[oy[v] + ox[1]]) +
                       kUp[2] * float3(c[oy[v] + ox[2]]) + kUp[3] * float3(c[oy[v] + ox[3]]));
    return 4.0f * a;
}

SPK_INLINE float4 spk_lane(threadgroup const packed_float3& v) { return float4(float3(v), 0.0f); }
SPK_INLINE float4 spk_lane(threadgroup const half4& v) { return float4(v); }
SPK_INLINE void spk_lane(threadgroup half4& at, float4 v) { at = half4(v); }
SPK_INLINE void spk_lane(threadgroup packed_float3& at, float4 v) { at = packed_float3(v.xyz); }

// T: the tile's side. R: the widest of the packs' blurs. V: what a tile keeps: packed_float3 for the plain grain, whose
// draws are the nodes' own and are held to them, or half4 for split signals -- a density's 1 in 2,048, a noise
// far under a draw's (13 ms at 45 MP for a pack of four, 14 in float4). 'reflect' at the plane's edges, draws and all, as a blur of
// the drawn plane reads it.
template<int T, int R, typename V>
kernel void spk_film_grain_visit(device const packed_float3* clean [[buffer(0)]], constant FilmGrain& P [[buffer(1)]],
                                 device packed_float3* out [[buffer(2)]], device const float2* mean [[buffer(3)]],
                                 device const packed_half4* dev [[buffer(4)]], device const packed_float3* wide [[buffer(5)]],
                                 uint3 gid [[threadgroup_position_in_grid]], uint ti [[thread_index_in_threadgroup]]) {
    constexpr int S = T + 2 * R;
    threadgroup V src[S * S];
    threadgroup V mid[S * T];
    const int w = int(P.w), h = int(P.h), x0 = int(gid.x) * T, y0 = int(gid.y) * T;
    const int tx = int(ti) % T, ty = int(ti) / T, x = x0 + tx, y = y0 + ty;
    float3 sum = float3(0.0f);
    for (uint g = P.from; g < P.packs; ++g) {
        const int r = int(P.r[g]);
        constant float* k = P.taps + g * uint(kTaps * 4);
#define SPK_TAP(t) float4(k[4 * (t)], k[4 * (t) + 1], k[4 * (t) + 2], k[4 * (t) + 3])
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (int i = int(ti); i < S * S; i += T * T) {
            const int sx = i % S - R, sy = i / S - R;
            if (max(max(-sx, sx - T + 1), max(-sy, sy - T + 1)) > r) continue;
            const int px = spk_reflect(x0 + sx, w), py = spk_reflect(y0 + sy, h);
            // Past the plane by more than itself: a tile that hangs over the far corner; nothing reads it.
            if (px < 0 || py < 0 || px >= w || py >= h) continue;
            spk_lane(src[i], spk_grain_value(float3(clean[py * w + px]), spk_grain_place(px, py, P), g, P, mean, dev));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        // The centre and the first pair in one expression, as `spk_film_grain_blur` has them: the compiler makes a
        // multiply-add of the first product there, and of the second when the pair is added in a statement of its own,
        // which was the last bit of 0.2 % of the values.
        for (int i = int(ti); i < S * T; i += T * T) {
            const int o = (i / T) * S + i % T + R;
            float4 a = r == 0 ? SPK_TAP(0) * spk_lane(src[o])
                              : SPK_TAP(0) * spk_lane(src[o]) + SPK_TAP(1) * (spk_lane(src[o - 1]) + spk_lane(src[o + 1]));
            for (int t = 2; t <= r; ++t) a += SPK_TAP(t) * (spk_lane(src[o - t]) + spk_lane(src[o + t]));
            spk_lane(mid[i], a);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        const int o = (ty + R) * T + tx;
        float4 a = r == 0 ? SPK_TAP(0) * spk_lane(mid[o])
                          : SPK_TAP(0) * spk_lane(mid[o]) + SPK_TAP(1) * (spk_lane(mid[o - T]) + spk_lane(mid[o + T]));
        for (int t = 2; t <= r; ++t) a += SPK_TAP(t) * (spk_lane(mid[o - t * T]) + spk_lane(mid[o + t * T]));
        sum += spk_grain_unpack(a, g, P);
    }
    if (x >= w || y >= h) return;
    const float3 d = float3(clean[y * w + x]);
    if (P.wide != 0u) sum += spk_grain_wide(wide, P, x, y);
    if (P.soft != 0u) {
        const float q[5] = {P.own[2], P.own[1], P.own[0], P.own[1], P.own[2]};
        for (int v = 0; v < 5; ++v)
            for (int u = 0; u < 5; ++u)
                sum += q[v] * q[u] * float3(clean[spk_reflect(y + v - 2, h) * w + spk_reflect(x + u - 2, w)]);
    }
    out[y * w + x] = packed_float3((1.0f - P.amount) * d + P.amount * sum);
}
typedef decltype(spk_film_grain_visit<24, 2, half4>) SpkVisit;
#define SPK_VISIT(NAME, R, V)                                                                                   \
    template [[host_name("spk_film_grain_visit_" NAME)]] kernel SpkVisit spk_film_grain_visit<24, R, V>;        \
    template [[host_name("spk_film_grain_visit_" NAME "_16")]] kernel SpkVisit spk_film_grain_visit<16, R, V>;  \
    template [[host_name("spk_film_grain_visit_" NAME "_8")]] kernel SpkVisit spk_film_grain_visit<8, R, V>;
SPK_VISIT("2", 2, packed_float3)
SPK_VISIT("3", 3, packed_float3)
SPK_VISIT("5", 5, packed_float3)
SPK_VISIT("2s", 2, half4)
SPK_VISIT("3s", 3, half4)
SPK_VISIT("5s", 5, half4)
#undef SPK_VISIT

// One pack's draws halved, for a blur no tile holds (`spk_pyr_down` of a plane of them, without the plane). Past the
// plane's edges the draws are what the node's blur has there: mirrored (`which[2]`, its FIR), or the edge's own (its
// recursion). `which[1]`: the micro-structure's pack too, when that is under the same wide blur (kPacks: none).
constant int kHT = 16, kHF = 2 * 16 + 6;
kernel void spk_film_grain_half(device const packed_float3* clean [[buffer(0)]], constant FilmGrain& P [[buffer(1)]],
                                device packed_float3* out [[buffer(2)]], device const float2* mean [[buffer(3)]],
                                device const packed_half4* dev [[buffer(4)]], constant uint* which [[buffer(5)]],
                                uint3 gid [[threadgroup_position_in_grid]], uint ti [[thread_index_in_threadgroup]]) {
    threadgroup packed_float3 src[kHF * kHF];
    threadgroup packed_float3 mid[kHF * kHT];
    const int w = int(P.w), h = int(P.h), fx = 2 * (int(gid.x) * kHT - int(P.cp)) - 3, fy = 2 * (int(gid.y) * kHT - int(P.cp)) - 3;
    for (int k = int(ti); k < kHF * kHF; k += kHT * kHT) {
        int x = fx + k % kHF, y = fy + k / kHF;
        if (which[2] != 0u) { x = spk_reflect(x, w); y = spk_reflect(y, h); }
        x = clamp(x, 0, w - 1); y = clamp(y, 0, h - 1);     // a mirror's too, where the tile is past all that is kept
        const float3 d = float3(clean[y * w + x]);
        const uint pixel = spk_grain_place(x, y, P);
        float3 v = spk_grain_unpack(spk_grain_value(d, pixel, which[0], P, mean, dev), which[0], P);
        if (which[1] < uint(kPacks)) v += spk_grain_value(d, pixel, which[1], P, mean, dev).xyz;
        src[k] = packed_float3(v);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (int k = int(ti); k < kHF * kHT; k += kHT * kHT) {
        const int o = (k / kHT) * kHF + 2 * (k % kHT) + 3;
        float3 a = float3(0.0f);
        for (int t = 0; t < 4; ++t) a += kUp[t] * (float3(src[o - t]) + float3(src[o + 1 + t]));
        mid[k] = packed_float3(a);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const int tx = int(ti) % kHT, ty = int(ti) / kHT, x = int(gid.x) * kHT + tx, y = int(gid.y) * kHT + ty;
    const int cw = int(P.cw + 2u * P.cp), ch = int(P.ch + 2u * P.cp), o = (2 * ty + 3) * kHT + tx;
    if (x >= cw || y >= ch) return;
    float3 a = float3(0.0f);
    for (int t = 0; t < 4; ++t) a += kUp[t] * (float3(mid[o - t * kHT]) + float3(mid[o + (1 + t) * kHT]));
    out[y * cw + x] = packed_float3(a);
}

// --- what the frame's maximum decides (`spk_boost`, then `spk_highlight_headroom`), in place -------------------------
struct FilmLift { uint n, boost, headroom; float b[4], p[7]; };
SPK_INLINE float spk_step01(float t) { t = clamp(t, 0.0f, 1.0f); return t * t * (3.0f - 2.0f * t); }
kernel void spk_film_lift(device packed_float3* raw [[buffer(0)]], constant FilmLift& L [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    if (i >= L.n) return;
    float3 v = float3(raw[i]);
    const float m0 = max(v.x, max(v.y, v.z));
    // Most of a frame is under both thresholds: read, and not written.
    if (m0 <= L.b[0] && L.headroom == 0u) return;
    if (L.boost != 0u) {
        const float3 dx = (v - L.b[0]) * L.b[1];
        v = select(v + L.b[3] * (exp(L.b[2] * dx) - L.b[2] * dx - 1.0f), v, v <= L.b[0]);
    }
    if (L.headroom != 0u) {
        const float m = max(v.x, max(v.y, v.z));
        if (m > 0.0f) {
            const float lm = log2(m);
            const float s = spk_step01((lm + log2(L.p[0]) - L.p[1]) * L.p[2]) * spk_step01((lm + log2(L.p[4]) - L.p[5]) * L.p[6]);
            if (s == 0.0f && L.boost == 0u) return;
            v *= exp2(L.p[3] * s);
        }
    }
    raw[i] = packed_float3(v);
}
