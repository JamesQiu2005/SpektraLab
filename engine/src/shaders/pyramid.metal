// pyramid.metal -- a mixture's wide Gaussians, evaluated on a coarse grid.
//
// A blur of sigma >= 3 px has nothing left above a quarter of the pixel grid's band: the recursion
// that made it at full resolution (`spk_iir_df_acc`) spent a pass per axis per component on 45 MP
// planes to compute a picture that 1/4, 1/16 ... 1/1024 of the samples hold. Here the plane is
// halved down to the level each component needs (sigma / 2^level in [3, 6)), blurred there with a
// kernel fitted so that *halve, blur, double* has the recursion's own frequency response -- not a
// true Gaussian's, which the recursion is 2-10 % away from (L1) -- and the levels are summed on the
// way back up. `pyramid.cpp` holds the fit and what it measures.
//
// Tiles, not threads: each threadgroup reads its pixels once into threadgroup memory and every
// tap is a read of that.
#include "spk_common.h"
#include "spk_fast.h"

// The halving (and doubling) filter: 8 taps, symmetric, sum 1 with both halves. Least squares
// against the aliases of a sigma = 4 px recursion's spectrum. `pyramid.cpp` has the same numbers.
constant float kHalf[4] = {0.25573757106324374f, 0.16695958532041283f, 0.06550438063379789f, 0.011798462982545622f};

SPK_INLINE float3 rd3(device const float* p, uint i) { return float3(p[3u * i], p[3u * i + 1u], p[3u * i + 2u]); }
SPK_INLINE void wr3(device float* p, uint i, float3 v) { p[3u * i] = v.x; p[3u * i + 1u] = v.y; p[3u * i + 2u] = v.z; }

// m: {fine w, fine h, fine pad, coarse w, coarse h, coarse pad}. A plane with a pad stores `pad` more
// cells on every side; past what is stored the edge cell stands for the rest, which is exact: that
// far out the picture's replicated edge is all a cell has under it.
constant int kDownT = 16, kDownF = 2 * 16 + 6;
SPK_INLINE void spk_down_tile(threadgroup packed_float3* src, threadgroup packed_float3* mid, device const uint* m,
                              device float* coarse, uint3 gid, uint ti);
kernel void spk_pyr_down(device const float* fine [[buffer(0)]],
                         device const uint* m [[buffer(1)]],
                         device float* coarse [[buffer(2)]],
                         uint3 gid [[threadgroup_position_in_grid]],
                         uint ti [[thread_index_in_threadgroup]]) {
    threadgroup packed_float3 src[kDownF * kDownF];
    threadgroup packed_float3 mid[kDownF * kDownT];
    const int fp = int(m[2]), fw = int(m[0]) + 2 * fp, fh = int(m[1]) + 2 * fp;
    const int cp = int(m[5]);
    const int jx = int(gid.x) * kDownT, jy = int(gid.y) * kDownT;       // stored coarse cell
    const int fx = 2 * (jx - cp) - 3 + fp, fy = 2 * (jy - cp) - 3 + fp; // stored fine cell of the tile's corner
    for (int k = int(ti); k < kDownF * kDownF; k += kDownT * kDownT) {
        const int x = clamp(fx + k % kDownF, 0, fw - 1), y = clamp(fy + k / kDownF, 0, fh - 1);
        src[k] = packed_float3(rd3(fine, uint(y * fw + x)));
    }
    spk_down_tile(src, mid, m, coarse, gid, ti);
}
// At half size, what the small kernels make of x, and y, a blur of x (`Blur::wide_again`), two planes laid out alike. Each
// is given what it has not had, by a kernel of thirteen cells, `taps`: the middle one, its four neighbours, the four across
// the corner, the four two away, of x's and then of y's. What is to be blurred here is that picture with its edge
// replicated, which neither plane's pad says: past the frame a cell is `rim`'s, the picture's own first and last lines,
// halved along themselves -- the rows above and below, then the columns left and right, each with its pad.
constant int kTwo = 32;
kernel void spk_pyr_two(device const float* fine [[buffer(0)]], device const uint* m [[buffer(1)]],
                        device float* out [[buffer(2)]], device const float* second [[buffer(3)]],
                        device const packed_float3* taps [[buffer(4)]], device const float* rim [[buffer(5)]],
                        uint3 gid [[threadgroup_position_in_grid]], uint ti [[thread_index_in_threadgroup]]) {
    constexpr int S = kTwo + 4, N = kTwo * kTwo / 2;
    threadgroup packed_float3 src[S * S];
    const int fp = int(m[2]), w = int(m[0]), h = int(m[1]), fw = w + 2 * fp, fx = int(gid.x) * kTwo - fp, fy = int(gid.y) * kTwo - fp;
    float3 sum[2] = {0.0f, 0.0f};
    for (int plane = 0; plane < 2; ++plane) {
        // What the small kernels read past the edge is the picture reflected, x's own cells the same; y's is there the
        // value of its last pixel, a quarter of a cell out from its last cell.
        for (int k = int(ti); k < S * S; k += N) {
            const int x = clamp(fx - 2 + k % S, -fp, w - 1 + fp), y = clamp(fy - 2 + k / S, -fp, h - 1 + fp);
            if (plane == 0) {
                src[k] = packed_float3(rd3(fine, uint((spk_reflect(y, h) + fp) * fw + spk_reflect(x, w) + fp)));
                continue;
            }
            const int xi = clamp(x, 0, w - 1), yi = clamp(y, 0, h - 1), at = (yi + fp) * fw + xi + fp;
            const float3 c = rd3(second, uint(at));
            float3 v = c;
            if (x != xi) v += 0.25f * (c - rd3(second, uint(at + (x < 0 ? 1 : -1))));
            if (y != yi) v += 0.25f * (c - rd3(second, uint(at + (y < 0 ? fw : -fw))));
            src[k] = packed_float3(v);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        device const packed_float3* t = taps + 4 * plane;
        for (int i = 0; i < 2; ++i) {
            const int k = int(ti) + i * N;
            threadgroup const packed_float3* s = src + (k / kTwo + 2) * S + k % kTwo + 2;
            sum[i] += float3(t[0]) * float3(s[0]) + float3(t[1]) * (float3(s[-1]) + float3(s[1]) + float3(s[-S]) + float3(s[S])) +
                      float3(t[2]) * (float3(s[-S - 1]) + float3(s[-S + 1]) + float3(s[S - 1]) + float3(s[S + 1])) +
                      float3(t[3]) * (float3(s[-2]) + float3(s[2]) + float3(s[-2 * S]) + float3(s[2 * S]));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    for (int i = 0; i < 2; ++i) {
        const int k = int(ti) + i * N, x = fx + k % kTwo, y = fy + k / kTwo;
        if (x >= w + fp || y >= h + fp) continue;
        if (y < 0 || y >= h || x < 0 || x >= w) {
            const bool across = y < 0 || y >= h;
            const int n = across ? fw : h + 2 * fp;
            sum[i] = rd3(rim, uint((across ? 0 : 2 * fw) + ((across ? y : x) < 0 ? 0 : n) + (across ? x : y) + fp));
        }
        wr3(out, uint((y + fp) * fw + x + fp), sum[i]);
    }
}
SPK_INLINE void spk_down_tile(threadgroup packed_float3* src, threadgroup packed_float3* mid, device const uint* m,
                              device float* coarse, uint3 gid, uint ti) {
    const int cp = int(m[5]), cw = int(m[3]) + 2 * cp, ch = int(m[4]) + 2 * cp;
    const int jx = int(gid.x) * kDownT, jy = int(gid.y) * kDownT;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (int k = int(ti); k < kDownF * kDownT; k += kDownT * kDownT) {
        const int o = (k / kDownT) * kDownF + 2 * (k % kDownT) + 3;
        float3 a = float3(0.0f);
        for (int t = 0; t < 4; ++t) a += kHalf[t] * (float3(src[o - t]) + float3(src[o + 1 + t]));
        mid[k] = packed_float3(a);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const int tx = int(ti) % kDownT, ty = int(ti) / kDownT;
    const int x = jx + tx, y = jy + ty;
    if (x >= cw || y >= ch) return;
    const int o = (2 * ty + 3) * kDownT + tx;
    float3 a = float3(0.0f);
    for (int t = 0; t < 4; ++t) a += kHalf[t] * (float3(mid[o - t * kDownT]) + float3(mid[o + (1 + t) * kDownT]));
    wr3(coarse, uint(y * cw + x), a);
}

// One axis of one component on its own grid: a symmetric kernel per channel, k[0..R] x 3.
// m: {stored w, stored h, R, axis (0 rows across, 1 columns down), 1 = add to `out`}; wt: the
// component's weight, on the second axis. R <= 64.
// A tile is eight lines of 64: eight cells side by side are what a cache line holds, and the columns'
// pass read one cell of each.
constant int kFirL = 64, kFirMaxR = 64, kFirW = 8;
kernel void spk_pyr_fir_x(device const float* in [[buffer(0)]],
                          device const packed_float3* k [[buffer(1)]],
                          device const uint* m [[buffer(2)]],
                          device float* out [[buffer(3)]],
                          uint3 gid [[threadgroup_position_in_grid]],
                          uint ti [[thread_index_in_threadgroup]]) {
    threadgroup packed_float3 line[(kFirL + 2 * kFirMaxR) * kFirW];
    const int w = int(m[0]), h = int(m[1]), R = int(m[2]), S = kFirL + 2 * R;
    const int x0 = int(gid.x) * kFirL + int(m[5]), y0 = int(gid.y) * kFirW + int(m[6]);
    for (int i = int(ti); i < S * kFirW; i += kFirL * kFirW)
        line[i] = packed_float3(rd3(in, uint(min(y0 + i / S, h - 1) * w + clamp(x0 - R + i % S, 0, w - 1))));
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const int x = x0 + int(ti) % kFirL, y = y0 + int(ti) / kFirL;
    if (x >= w || y >= h) return;
    const int o = (int(ti) / kFirL) * S + int(ti) % kFirL + R;
    float3 a = float3(k[0]) * float3(line[o]);
    for (int t = 1; t <= R; ++t) a += float3(k[t]) * (float3(line[o - t]) + float3(line[o + t]));
    wr3(out, uint(y * w + x), a);
}

kernel void spk_pyr_fir_y(device const float* in [[buffer(0)]],
                          device const packed_float3* k [[buffer(1)]],
                          device const uint* m [[buffer(2)]],
                          device float* out [[buffer(3)]],
                          device const float* wt [[buffer(4)]],
                          uint3 gid [[threadgroup_position_in_grid]],
                          uint ti [[thread_index_in_threadgroup]]) {
    threadgroup packed_float3 line[(kFirL + 2 * kFirMaxR) * kFirW];
    const int w = int(m[0]), h = int(m[1]), R = int(m[2]), S = kFirL + 2 * R;
    const int x0 = int(gid.x) * kFirW + int(m[5]), y0 = int(gid.y) * kFirL + int(m[6]);
    for (int i = int(ti); i < S * kFirW; i += kFirL * kFirW)
        line[i] = packed_float3(rd3(in, uint(clamp(y0 - R + i / kFirW, 0, h - 1) * w + min(x0 + i % kFirW, w - 1))));
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const int x = x0 + int(ti) % kFirW, y = y0 + int(ti) / kFirW;
    if (x >= w || y >= h) return;
    const int o = int(ti) + R * kFirW;
    float3 a = float3(k[0]) * float3(line[o]);
    for (int t = 1; t <= R; ++t) a += float3(k[t]) * (float3(line[o - t * kFirW]) + float3(line[o + t * kFirW]));
    a *= float3(wt[0], wt[1], wt[2]);
    const uint i = uint(y * w + x);
    if (m[4] != 0u) a += rd3(out, i);
    wr3(out, i, a);
}

// What the recursion does at the right and bottom edges (`pyramid.cpp`, `EdgeTerm`): per line, three
// readings g_j of its last L cells, laid back over its last M cells by three profiles.
// q: L x 3 (j) x 3 (channel), newest cell first; e: M x 3 x 3, the same way; both from the line's last
// stored cell. m: {stored w, stored h, L, M, axis}; wt: what the lines were weighted by.
kernel void spk_pyr_edge(device const float* in [[buffer(0)]],
                         device const packed_float3* q [[buffer(1)]],
                         device const packed_float3* e [[buffer(2)]],
                         device const uint* m [[buffer(3)]],
                         device const float* wt [[buffer(4)]],
                         device float* out [[buffer(5)]],
                         uint3 tp [[thread_position_in_grid]]) {
    const uint w = m[0], h = m[1], L = m[2], M = m[3], line = tp.x;
    const uint last = m[4] == 0u ? line * w + w - 1u : (h - 1u) * w + line, step = m[4] == 0u ? 1u : w;
    const float3 edge = rd3(in, last);
    float3 g[3] = {float3(0.0f), float3(0.0f), float3(0.0f)};
    for (uint i = 0u; i < L; ++i) {
        const float3 v = rd3(in, last - i * step) - edge;
        for (uint j = 0u; j < 3u; ++j) g[j] += float3(q[3u * i + j]) * v;
    }
    const float3 W = float3(wt[0], wt[1], wt[2]);
    for (uint i = 0u; i < M; ++i) {
        const uint o = last - i * step;
        const float3 a = float3(e[3u * i]) * g[0] + float3(e[3u * i + 1u]) * g[1] + float3(e[3u * i + 2u]) * g[2];
        wr3(out, o, rd3(out, o) + W * a);
    }
}

// A level with no component of its own, whose reader takes the level below with it (`wide_sum`'s `split`).
kernel void spk_pyr_clear(device packed_float3* out [[buffer(0)]], uint i [[thread_position_in_grid]]) { out[i] = packed_float3(0.0f); }
// k: what `in` is weighed by; with a frame in m (as `spk_pyr_down`'s, else nothing) then the three taps of a blur it is
// given as it is read. The pad is then `in`'s edge replicated, read off the line through its last two cells at the
// picture's last pixel, three eighths of a cell out.
kernel void spk_pyr_add(device const packed_float3* in [[buffer(0)]], device const packed_float3* k [[buffer(1)]],
                        device packed_float3* out [[buffer(2)]], device const uint* m [[buffer(3)]],
                        uint i [[thread_position_in_grid]]) {
    float3 v = float3(in[i]);
    if (m[3] != 0u) {
        const int p = int(m[5]), w = int(m[3]), h = int(m[4]), sw = w + 2 * p, x = int(i) % sw - p, y = int(i) / sw - p;
        const bool inside = x > 1 && y > 1 && x < w - 2 && y < h - 2;
        v = 0.0f;
        for (int b = -2; b < 3; ++b) {
            float3 row = 0.0f;
            for (int a = -2; a < 3; ++a) {
                const int cx = x + a, cy = y + b;
                float3 c;
                if (inside) {
                    c = float3(in[(cy + p) * sw + cx + p]);
                } else {
                    const int xi = clamp(cx, 0, w - 1), yi = clamp(cy, 0, h - 1), at = (yi + p) * sw + xi + p;
                    c = float3(in[at]);
                    if (cx != xi) c += 0.375f * (float3(in[at]) - float3(in[at + (cx < 0 ? 1 : -1)]));
                    if (cy != yi) c += 0.375f * (float3(in[at]) - float3(in[at + (cy < 0 ? sw : -sw)]));
                }
                row += float3(k[1 + abs(a)]) * c;
            }
            v += float3(k[1 + abs(b)]) * row;
        }
    }
    out[i] = packed_float3(float3(out[i]) + float3(k[0]) * v);
}

// The sum so far, one level finer, into the finer level's own sum. m as `spk_pyr_down`'s, then
// 1 = add to `fine` (0: the level has no component of its own).
kernel void spk_pyr_up(device const float* coarse [[buffer(0)]],
                       device const uint* m [[buffer(1)]],
                       device float* fine [[buffer(2)]],
                       uint3 tp [[thread_position_in_grid]]) {
    const int fp = int(m[2]), fw = int(m[0]) + 2 * fp;
    const int cp = int(m[5]), cw = int(m[3]) + 2 * cp, ch = int(m[4]) + 2 * cp;
    const uint i = tp.x;
    const int x = int(i) % fw - fp, y = int(i) / fw - fp;
    const int cx = (x >> 1), cy = (y >> 1);
    const int sx = (x & 1) ? 1 : -1, sy = (y & 1) ? 1 : -1;   // the nearer neighbour's side
    // From the fine cell the coarse centres lie at .5, 1.5, 2.5, 3.5 fine cells: own, near, far, farther.
    const int ox[4] = {cx, cx + sx, cx - sx, cx + 2 * sx}, oy[4] = {cy, cy + sy, cy - sy, cy + 2 * sy};
    float3 a = float3(0.0f);
    for (int v = 0; v < 4; ++v) {
        const int r = clamp(oy[v] + cp, 0, ch - 1) * cw;
        float3 b = float3(0.0f);
        for (int u = 0; u < 4; ++u) b += kHalf[u] * rd3(coarse, uint(r + clamp(ox[u] + cp, 0, cw - 1)));
        a += kHalf[v] * b;
    }
    a *= 4.0f;
    if (m[6] != 0u) a += rd3(fine, i);
    wr3(fine, i, a);
}

// The last step, at full resolution: out = a * x + b * (small Gaussians of img + the levels' sum).
// The small ones (sigma < 3) are the engine's own FIR, scipy's 'reflect' edge and all: up to four of
// them, radius <= 9 -- which is every sigma under 3 -- separably in threadgroup memory, where each was two passes over the frame.
// WIDE: there is a levels' sum. m: {w, h, coarse w, coarse h, coarse pad, components, R0..R3};
// k: per component 10 taps x 3 channels from the centre out; wt: per component 3; ab: a (3), b (3).
constant int kFinT = 22, kFinS = 22 + 2 * 9;       // 30 KB: the most a radius of 9 leaves
template<bool WIDE>
kernel void spk_pyr_finish(device const packed_float3* img [[buffer(0)]],
                           device const packed_float3* coarse [[buffer(1)]],
                           constant packed_float3* k [[buffer(2)]],
                           constant packed_float3* wt [[buffer(3)]],
                           constant packed_float3* ab [[buffer(4)]],
                           constant uint* m [[buffer(5)]],
                           device packed_float3* out [[buffer(6)]],
                           uint3 gid [[threadgroup_position_in_grid]],
                           uint ti [[thread_index_in_threadgroup]]) {
    threadgroup packed_float3 src[kFinS * kFinS];
    threadgroup packed_float3 mid[kFinS * kFinT];
    const int w = int(m[0]), h = int(m[1]), n = int(m[5]), T2 = kFinT * kFinT;
    const int x0 = int(gid.x) * kFinT, y0 = int(gid.y) * kFinT;
    const int tx = int(ti) % kFinT, ty = int(ti) / kFinT, x = x0 + tx, y = y0 + ty;
    int most = 0;
    for (int q = 0; q < n; ++q) most = max(most, int(m[6 + q]));
    const int S = kFinT + 2 * most;                    // only as much apron as the widest needs
    float3 sum = float3(0.0f);
    if (n > 0) {
        for (int i = int(ti); i < S * S; i += T2)
            src[i] = img[reflect_index(y0 - most + i / S, h) * w + reflect_index(x0 - most + i % S, w)];
        for (int q = 0; q < n; ++q) {
            const int R = int(m[6 + q]);
            constant packed_float3* kq = k + 10 * q;
            threadgroup_barrier(mem_flags::mem_threadgroup);
            for (int i = int(ti); i < (kFinT + 2 * R) * kFinT; i += T2) {
                const int c = (i / kFinT + most - R) * S + i % kFinT + most;
                float3 a = float3(kq[0]) * float3(src[c]);
                for (int t = 1; t <= R; ++t) a += float3(kq[t]) * (float3(src[c - t]) + float3(src[c + t]));
                mid[i] = packed_float3(a);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            const int c = (ty + R) * kFinT + tx;
            float3 a = float3(kq[0]) * float3(mid[c]);
            for (int t = 1; t <= R; ++t) a += float3(kq[t]) * (float3(mid[c - t * kFinT]) + float3(mid[c + t * kFinT]));
            sum += a * float3(wt[q]);
        }
    }
    if (x >= w || y >= h) return;
    if (WIDE) {                                        // `spk_pyr_up`'s sixteen reads
        const int cp = int(m[4]), cw = int(m[2]) + 2 * cp;
        const int cx = (x >> 1) + cp, cy = (y >> 1) + cp, sx = (x & 1) ? 1 : -1, sy = (y & 1) ? 1 : -1;
        const int4 ox = int4(cx, cx + sx, cx - sx, cx + 2 * sx), oy = int4(cy, cy + sy, cy - sy, cy + 2 * sy) * cw;
        float3 a = float3(0.0f);
        for (int v = 0; v < 4; ++v)
            a += kHalf[v] * (kHalf[0] * float3(coarse[oy[v] + ox[0]]) + kHalf[1] * float3(coarse[oy[v] + ox[1]]) +
                             kHalf[2] * float3(coarse[oy[v] + ox[2]]) + kHalf[3] * float3(coarse[oy[v] + ox[3]]));
        sum += 4.0f * a;
    }
    const int i = y * w + x;
    out[i] = packed_float3(float3(ab[0]) * float3(img[i]) + float3(ab[1]) * sum);
}
typedef decltype(spk_pyr_finish<true>) SpkPyrFinish;
template [[host_name("spk_pyr_finish")]] kernel SpkPyrFinish spk_pyr_finish<true>;
template [[host_name("spk_small_sum")]] kernel SpkPyrFinish spk_pyr_finish<false>;
