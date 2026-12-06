// SPDX-License-Identifier: GPL-3.0-or-later
// Multi-frame super-resolution for Develop Camera's virtual lenses (35 / 50 mm cut from the 23 mm).
//
// Why: a virtual lens keeps the centre of a 12 MP RAW (a 50 has 2.3 MP left). Google Camera's zoom on the Pixel
// 11 Pro Fold has no more sensor than that either: its own DNG at 2.16x is a 1854 x 1390 crop of the same
// 4000 x 3000 binned RAW (2026-11-30); its 12 MP JPEG is a burst of ~11 frames merged and upscaled. Handheld,
// each frame sees the scene a fraction of a pixel apart, so together they sample it more finely than one can.
//
// How (after Wronski et al. 2019, "Handheld multi-frame super-resolution", simplified):
//  1. Each frame as a half-resolution luminance image (2 x 2 sites summed) over the window all frames share,
//     brightness matched to the reference.
//  2. Alignment, per 64-site tile: a global search on a coarse pyramid level, then per tile coarse to fine
//     (+-2 per level), then Lucas-Kanade to a small fraction of a site; outliers smoothed by a 3 x 3 median.
//  3. The merge, per output pixel (on the straightened, cropped, up to 2x finer grid): each frame's Bayer sites
//     within 2 sites of where that point lies in it, weighted by a Gaussian of their distance, per colour. This is
//     kernel regression, so it demosaics as it merges. A frame whose local green disagrees with the reference's by
//     more than this frame's noise is taken as motion (leaves, water, people) and fades out there: moving things
//     come from the reference alone, so they are never doubled.
//  4. As raw_to_prophoto from there: camera RGB -> ProPhoto, the exposure.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <string>
#include <vector>

#include "raw_common.hpp"
#include "raw_develop.hpp"
#ifdef RAW_BURST_DEBUG
#include <cstdio>
#endif

namespace {
using rawcommon::cfa_colour;
using rawcommon::rows_in_parallel;

constexpr float kMissing = -1.0f;
constexpr int kTile = 32;          // alignment tile, in half-resolution pixels (64 sensor sites)
constexpr int kLevels = 4;         // pyramid: half resolution, then 1/2, 1/4, 1/8 of it
// +- at the coarsest level (x 16 = +-96 sensor sites, the phone's window margin: a hand moves less in a quarter
// second). Wider, a repeating pattern matched a stripe 128 sites off (synthetic burst, 2026-11-30).
constexpr int kGlobalSearch = 6;

struct Img {
    int w = 0, h = 0;
    std::vector<float> p;
    float at(int x, int y) const { return (x < 0 || y < 0 || x >= w || y >= h) ? kMissing : p[size_t(y) * w + x]; }
    // Bilinear, or kMissing if any of the four is missing.
    float sample(float x, float y) const {
        const int ix = int(std::floor(x)), iy = int(std::floor(y));
        const float fx = x - ix, fy = y - iy;
        const float a = at(ix, iy), b = at(ix + 1, iy), c = at(ix, iy + 1), d = at(ix + 1, iy + 1);
        if (a < 0 || b < 0 || c < 0 || d < 0) return kMissing;
        return (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy;
    }
};

Img half(const Img& s) {
    Img o;
    o.w = s.w / 2; o.h = s.h / 2;
    o.p.assign(size_t(o.w) * o.h, kMissing);
    for (int y = 0; y < o.h; ++y)
        for (int x = 0; x < o.w; ++x) {
            const float a = s.at(2 * x, 2 * y), b = s.at(2 * x + 1, 2 * y), c = s.at(2 * x, 2 * y + 1), d = s.at(2 * x + 1, 2 * y + 1);
            if (a >= 0 && b >= 0 && c >= 0 && d >= 0) o.p[size_t(y) * o.w + x] = (a + b + c + d) * 0.25f;
        }
    return o;
}

// Mean absolute difference over a tile of ref at (x0, y0) against frm shifted by (dx, dy); huge if under half valid.
float tile_sad(const Img& ref, const Img& frm, int x0, int y0, int size, int dx, int dy) {
    float sum = 0;
    int n = 0;
    for (int y = y0; y < y0 + size; ++y)
        for (int x = x0; x < x0 + size; ++x) {
            const float a = ref.at(x, y), b = frm.at(x + dx, y + dy);
            if (a < 0 || b < 0) continue;
            sum += std::fabs(a - b);
            ++n;
        }
    return n * 2 >= size * size ? sum / float(n) : 1e30f;
}

// A light blur ([1 4 6 4 1] / 16 each way, sigma ~1) that skips missing pixels. Half-resolution luminance aliases
// fine detail, and aliasing pulls the alignment by tenths of a site (measured on a synthetic burst, 2026-11-30);
// blurred, Lucas-Kanade lands within a few hundredths. The motion test compares blurred frames for the same reason.
Img blur(const Img& s) {
    static const float k[5] = {1, 4, 6, 4, 1};
    Img t = s, o = s;
    for (int y = 0; y < s.h; ++y)
        for (int x = 0; x < s.w; ++x) {
            if (s.at(x, y) < 0) continue;
            float sum = 0, w = 0;
            for (int i = -2; i <= 2; ++i) { const float v = s.at(x + i, y); if (v >= 0) { sum += k[i + 2] * v; w += k[i + 2]; } }
            t.p[size_t(y) * s.w + x] = sum / w;
        }
    for (int y = 0; y < s.h; ++y)
        for (int x = 0; x < s.w; ++x) {
            if (t.at(x, y) < 0) continue;
            float sum = 0, w = 0;
            for (int i = -2; i <= 2; ++i) { const float v = t.at(x, y + i); if (v >= 0) { sum += k[i + 2] * v; w += k[i + 2]; } }
            o.p[size_t(y) * s.w + x] = sum / w;
        }
    return o;
}

float median_of(std::vector<float> v) {
    if (v.empty()) return 0;
    std::nth_element(v.begin(), v.begin() + v.size() / 2, v.end());
    return v[v.size() / 2];
}

// A frame's displacement field: where reference content lies in this frame, in sensor sites, per tile.
struct Field {
    int nx = 0, ny = 0;
    std::vector<float> dx, dy;
    std::vector<float> texture;   // the tile's gradient energy: how much it had to align on
    std::vector<float> level;     // the tile's mean (blurred half-resolution luminance), for its noise
};
}  // namespace

std::vector<float> raw_burst_to_prophoto(const RawInput& in, int& ow, int& oh, std::string& error) {
    const int W = in.w, H = in.h, cfa = in.cfa, gw = in.gw, gh = in.gh;
    if (!in.base || W < 64 || H < 64) { error = "no RAW data"; return {}; }
    if (in.black.size() != 4 || in.neutral.size() != 3 || in.fwd.size() != 9) { error = "incomplete RAW metadata"; return {}; }

    // The frames: the reference (whole sensor) first.
    std::vector<BurstFrame> frames;
    frames.push_back({in.base, 0, 0, W, H, in.rowStride});
    for (const BurstFrame& f : in.burst)
        if (f.base && f.w >= 64 && f.h >= 64 && (f.ox & 1) == 0 && (f.oy & 1) == 0) frames.push_back(f);
    const int nf = int(frames.size());

    // White balance as raw_to_prophoto (the smallest gain 1); saturated sites to the brightest white.
    float g[3];
    for (int c = 0; c < 3; ++c) g[c] = in.neutral[c] > 1e-6f ? 1.0f / in.neutral[c] : 1.0f;
    const float gmin = std::min({g[0], g[1], g[2]}), gmax = std::max({g[0], g[1], g[2]}) / gmin;
    for (float& v : g) v /= gmin;

    // The window every frame covers (the burst frames are windows of the sensor), kept on even sites.
    int rx0 = 0, ry0 = 0, rx1 = W, ry1 = H;
    for (const BurstFrame& f : frames) {
        rx0 = std::max(rx0, f.ox); ry0 = std::max(ry0, f.oy);
        rx1 = std::min(rx1, f.ox + f.w); ry1 = std::min(ry1, f.oy + f.h);
    }
    rx0 = (rx0 + 1) & ~1; ry0 = (ry0 + 1) & ~1;
    rx1 &= ~1; ry1 &= ~1;
    const int RW = rx1 - rx0, RH = ry1 - ry0;
    if (RW < 64 || RH < 64) { error = "the burst's frames do not overlap"; return {}; }

    // Shading x white balance per site of the window (the same for every frame: same sensor, same settings).
    const bool shade = in.shading.size() == size_t(gw) * gh * 4 && gw > 1 && gh > 1;
    std::vector<float> gain(size_t(RW) * RH);
    rows_in_parallel(RH, [&](int r0, int r1) {
        for (int j = r0; j < r1; ++j) {
            const int y = ry0 + j;
            const float sy = float(y) / float(H - 1) * float(gh - 1);
            const int y0 = std::min(int(sy), std::max(0, gh - 2));
            const float fy = sy - float(y0);
            for (int i = 0; i < RW; ++i) {
                const int x = rx0 + i;
                const int col = cfa_colour(cfa, x, y);
                float s = 1;
                if (shade) {
                    const int ch = col == 0 ? 0 : col == 2 ? 3 : ((y & 1) == 0 ? 1 : 2);
                    const float sx = float(x) / float(W - 1) * float(gw - 1);
                    const int x0 = std::min(int(sx), gw - 2);
                    const float fx = sx - float(x0);
                    auto at = [&](int gx, int gy) { return in.shading[(size_t(gy) * gw + gx) * 4 + ch]; };
                    s = (at(x0, y0) * (1 - fx) + at(x0 + 1, y0) * fx) * (1 - fy) + (at(x0, y0 + 1) * (1 - fx) + at(x0 + 1, y0 + 1) * fx) * fy;
                }
                gain[size_t(j) * RW + i] = s * g[col];
            }
        }
    });
    const float white = in.white;
    float invRange[4];
    for (int k = 0; k < 4; ++k) invRange[k] = 1.0f / std::max(1.0f, white - in.black[k]);
    std::vector<float> scale(nf, 1.0f);   // brightness match to the reference
    // Hot pixels (Settings): a property of the sensor, so found once on the reference (the whole sensor) and
    // filled in every frame from that frame's own neighbours.
    const HotPixels hot = in.hotPixels ? find_hot_pixels(in.base, W, H, in.rowStride, in.black) : HotPixels{};
    // A site of frame f at sensor (x, y): its signal, white balanced and shading corrected; false outside.
    // [saturated] (when given) says the site clipped: its value is then gmax (the brightest white), which is right
    // for luminance but not for colour (see the merge).
    auto site = [&](int f, int x, int y, float& v, bool* saturated = nullptr) -> bool {
        if (x < rx0 || y < ry0 || x >= rx1 || y >= ry1) return false;
        const BurstFrame& fr = frames[f];
        const int lx = x - fr.ox, ly = y - fr.oy;
        if (lx < 0 || ly < 0 || lx >= fr.w || ly >= fr.h) return false;
        float raw = reinterpret_cast<const uint16_t*>(fr.base + size_t(ly) * fr.rowStride)[lx];
        if (hot.at(x, y))
            raw = hot_pixel_fill(hot, x, y, [&](int sx, int sy, float& out) {
                const int ax = sx - fr.ox, ay = sy - fr.oy;
                if (ax < 0 || ay < 0 || ax >= fr.w || ay >= fr.h) return false;
                out = reinterpret_cast<const uint16_t*>(fr.base + size_t(ay) * fr.rowStride)[ax];
                return true;
            });
        const int pos = (y & 1) * 2 + (x & 1);
        const float n = (raw - in.black[pos]) * invRange[pos];
        const bool sat = n >= 0.98f;
        if (saturated) *saturated = sat;
        v = sat ? gmax : std::max(0.0f, n) * gain[size_t(y - ry0) * RW + (x - rx0)] * scale[f];
        return true;
    };

    // The reference's noise model (Camera2 SENSOR_NOISE_PROFILE, a site's noise sqrt(S x + O)), the 4 positions
    // averaged: alignment's texture test and the merge's motion test measure against it.
    const std::vector<float>& noise = in.burstNoise.size() == 8 ? in.burstNoise : in.noise;
    float ns = 0, no = 0;
    if (noise.size() == 8) for (int i = 0; i < 4; ++i) { ns += 0.25f * noise[2 * i]; no += 0.25f * noise[2 * i + 1]; }

    // 1. Half-resolution luminance per frame over the window, brightness matched to the reference.
    const int LW = RW / 2, LH = RH / 2;
    std::vector<std::vector<Img>> pyr(nf);
    for (int f = 0; f < nf; ++f) {
        Img L;
        L.w = LW; L.h = LH;
        L.p.assign(size_t(LW) * LH, kMissing);
        rows_in_parallel(LH, [&](int r0, int r1) {
            for (int j = r0; j < r1; ++j)
                for (int i = 0; i < LW; ++i) {
                    float a, b, c, d;
                    const int x = rx0 + 2 * i, y = ry0 + 2 * j;
                    if (site(f, x, y, a) && site(f, x + 1, y, b) && site(f, x, y + 1, c) && site(f, x + 1, y + 1, d))
                        L.p[size_t(j) * LW + i] = a + b + c + d;
                }
        });
        pyr[f].push_back(std::move(L));
    }
    {
        std::vector<float> s0;
        for (size_t i = 0; i < pyr[0][0].p.size(); i += 7) if (pyr[0][0].p[i] >= 0) s0.push_back(pyr[0][0].p[i]);
        const float m0 = median_of(s0);
        for (int f = 1; f < nf; ++f) {
            std::vector<float> s;
            for (size_t i = 0; i < pyr[f][0].p.size(); i += 7) if (pyr[f][0].p[i] >= 0) s.push_back(pyr[f][0].p[i]);
            const float m = median_of(s);
            scale[f] = (m > 1e-6f && m0 > 1e-6f) ? std::clamp(m0 / m, 0.5f, 2.0f) : 1.0f;
            for (float& v : pyr[f][0].p) if (v >= 0) v *= scale[f];
        }
    }
    for (int f = 0; f < nf; ++f)
        for (int l = 1; l < kLevels; ++l) pyr[f].push_back(half(pyr[f][l - 1]));
    std::vector<Img> soft(nf);   // blurred level 0: Lucas-Kanade and the motion test
    rows_in_parallel(nf, [&](int f0, int f1) { for (int f = f0; f < f1; ++f) soft[f] = blur(pyr[f][0]); });

    // 2. Alignment of each frame to the reference.
    const int ntx = (LW + kTile - 1) / kTile, nty = (LH + kTile - 1) / kTile;
    std::vector<Field> field(nf);
    for (int f = 1; f < nf; ++f) {
        const Img& rc = pyr[0][kLevels - 1];
        const Img& fc = pyr[f][kLevels - 1];
        // Global, at the coarsest level, over its centre.
        int gx = 0, gy = 0;
        float best = 1e30f;
        const int cx0 = rc.w / 8, cy0 = rc.h / 8, cs = std::min(rc.w, rc.h) * 3 / 4;
        for (int dy = -kGlobalSearch; dy <= kGlobalSearch; ++dy)
            for (int dx = -kGlobalSearch; dx <= kGlobalSearch; ++dx) {
                // Of near-equal matches (a repeating pattern) the smaller shift: 3 % more cost per coarse pixel.
                const float c = tile_sad(rc, fc, cx0, cy0, cs, dx, dy) * (1.0f + 0.03f * float(std::abs(dx) + std::abs(dy)));
                if (c < best) { best = c; gx = dx; gy = dy; }
            }
        Field& F = field[f];
        F.nx = ntx; F.ny = nty;
        F.dx.assign(size_t(ntx) * nty, 0); F.dy.assign(size_t(ntx) * nty, 0);
        F.texture.assign(size_t(ntx) * nty, 0); F.level.assign(size_t(ntx) * nty, 0);
        rows_in_parallel(nty, [&](int t0, int t1) {
            for (int ty = t0; ty < t1; ++ty)
                for (int tx = 0; tx < ntx; ++tx) {
                    // Coarse to fine, from the global shift.
                    int dx = gx << (kLevels - 1), dy = gy << (kLevels - 1);   // in level-0 pixels
                    for (int l = kLevels - 2; l >= 0; --l) {
                        const Img& rl = pyr[0][l];
                        const Img& fl = pyr[f][l];
                        const int size = std::max(4, kTile >> l);
                        const int x0 = (tx * kTile) >> l, y0 = (ty * kTile) >> l;
                        const int bx = dx >> l, by = dy >> l;
                        int ex = bx, ey = by;
                        float bc = 1e30f;
                        for (int sy = -2; sy <= 2; ++sy)
                            for (int sx = -2; sx <= 2; ++sx) {
                                const float c = tile_sad(rl, fl, x0, y0, size, bx + sx, by + sy);
                                if (c < bc) { bc = c; ex = bx + sx; ey = by + sy; }
                            }
                        dx = ex << l; dy = ey << l;
                    }
                    // Lucas-Kanade at level 0 (blurred), to a fraction of a pixel.
                    const Img& r0 = soft[0];
                    const Img& f0 = soft[f];
                    float ux = float(dx), uy = float(dy);
                    const int x0 = tx * kTile, y0 = ty * kTile;
                    for (int it = 0; it < 10; ++it) {
                        double a11 = 0, a12 = 0, a22 = 0, b1 = 0, b2 = 0, sum = 0;
                        int cnt = 0;
                        // (the smaller eigenvalue of the gradient matrix, below: an edge in one direction only
                        // cannot fix the shift along it, so that is the tile's texture)
                        for (int y = y0; y < std::min(y0 + kTile, LH); ++y)
                            for (int x = x0; x < std::min(x0 + kTile, LW); ++x) {
                                const float c = r0.at(x, y), l = r0.at(x - 1, y), r = r0.at(x + 1, y), u = r0.at(x, y - 1), d = r0.at(x, y + 1);
                                if (c < 0 || l < 0 || r < 0 || u < 0 || d < 0) continue;
                                sum += c; ++cnt;
                                const float w = f0.sample(x + ux, y + uy);
                                if (w < 0) continue;
                                const double ix = 0.5 * (r - l), iy = 0.5 * (d - u), e = w - c;
                                a11 += ix * ix; a12 += ix * iy; a22 += iy * iy; b1 += ix * e; b2 += iy * e;
                            }
                        const double det = a11 * a22 - a12 * a12;
                        if (it == 0) {
                            const double tr = a11 + a22, disc = std::sqrt(std::max(0.0, tr * tr / 4 - det));
                            F.texture[size_t(ty) * ntx + tx] = cnt ? float(std::max(0.0, tr / 2 - disc) / cnt) : 0.0f;
                            F.level[size_t(ty) * ntx + tx] = cnt ? float(sum / cnt) : 0.0f;
                        }
                        if (!(det > 1e-12 * (a11 + a22) * (a11 + a22)) || a11 + a22 <= 0) break;
                        const double sx = -(a22 * b1 - a12 * b2) / det, sy = -(a11 * b2 - a12 * b1) / det;
                        ux += float(std::clamp(sx, -1.0, 1.0));
                        uy += float(std::clamp(sy, -1.0, 1.0));
                        if (std::fabs(sx) < 0.005 && std::fabs(sy) < 0.005) break;
                    }
                    // Half-resolution pixels -> sensor sites.
                    F.dx[size_t(ty) * ntx + tx] = 2 * ux;
                    F.dy[size_t(ty) * ntx + tx] = 2 * uy;
                }
        });
        // The whole frame's shift, by Lucas-Kanade over every pixel at once: lines in different directions together
        // fix it even where no single tile can (twigs against a blown sky: a tile holds one line, which says
        // nothing about the shift along it, and tiles of plain sky nothing at all; a synthetic burst came out with
        // ghost twigs, 2026-11-30). Over a quarter second the hand moves the frame nearly as one.
        float wx = float(gx << (kLevels - 1)), wy = float(gy << (kLevels - 1));   // level-0 pixels
        {
            const Img& r0 = soft[0];
            const Img& f0 = soft[f];
            for (int l = kLevels - 2; l >= 1; --l) {   // refine the coarse search on the way down, whole frame
                const Img& rl = pyr[0][l];
                const Img& fl = pyr[f][l];
                const int bx = int(std::lround(wx)) >> l, by = int(std::lround(wy)) >> l;
                int ex = bx, ey = by;
                float bc = 1e30f;
                const int m = std::min(rl.w, rl.h) / 8, size = std::min(rl.w, rl.h) - 2 * m;
                for (int sy = -2; sy <= 2; ++sy)
                    for (int sx = -2; sx <= 2; ++sx) {
                        const float c = tile_sad(rl, fl, m, m, size, bx + sx, by + sy);
                        if (c < bc) { bc = c; ex = bx + sx; ey = by + sy; }
                    }
                wx = float(ex << l); wy = float(ey << l);
            }
            for (int it = 0; it < 12; ++it) {
                double a11 = 0, a12 = 0, a22 = 0, b1 = 0, b2 = 0;
                for (int y = 2; y < LH - 2; y += 2)
                    for (int x = 2; x < LW - 2; x += 2) {
                        const float c = r0.at(x, y), l = r0.at(x - 1, y), r = r0.at(x + 1, y), u = r0.at(x, y - 1), d = r0.at(x, y + 1);
                        if (c < 0 || l < 0 || r < 0 || u < 0 || d < 0) continue;
                        const float w = f0.sample(x + wx, y + wy);
                        if (w < 0) continue;
                        const double ix = 0.5 * (r - l), iy = 0.5 * (d - u), e = w - c;
                        a11 += ix * ix; a12 += ix * iy; a22 += iy * iy; b1 += ix * e; b2 += iy * e;
                    }
                const double det = a11 * a22 - a12 * a12;
                if (!(det > 1e-12 * (a11 + a22) * (a11 + a22)) || a11 + a22 <= 0) break;
                const double sx = -(a22 * b1 - a12 * b2) / det, sy = -(a11 * b2 - a12 * b1) / det;
                wx += float(std::clamp(sx, -1.0, 1.0));
                wy += float(std::clamp(sy, -1.0, 1.0));
                if (std::fabs(sx) < 0.002 && std::fabs(sy) < 0.002) break;
            }
        }
        // A tile keeps its own shift only where it had texture in two directions (well above the frame's typical
        // tile) and stayed within 1.5 half-resolution pixels of the whole frame's (a rolling shutter, a slight turn
        // of the hand); every other tile takes the whole frame's.
        // Where enough tiles have texture in two directions, their median is the better whole-frame shift (on fine
        // repeating detail the whole-frame estimate was 1-2 sites out; textured tiles within a tenth). Textured =
        // the weaker gradient direction, per pixel, well above what this frame's noise alone gives: a sum of 4 sites
        // has twice a site's noise, the blur leaves ~0.55 of it, a central difference ~0.6 of that.
        auto textured = [&](size_t i) {
            const float x = F.level[i] * 0.25f;   // one site's signal
            const float site = noise.size() == 8 ? std::sqrt(std::max(ns * x + no, 1e-10f)) : 0.004f + 0.01f * x;
            const float g = 2.0f * 0.55f * 0.6f * site;
            return F.texture[i] > 25.0f * g * g;
        };
        {
            std::vector<float> tx2, ty2;
            for (size_t i = 0; i < F.texture.size(); ++i)
                if (textured(i)) { tx2.push_back(F.dx[i] * 0.5f); ty2.push_back(F.dy[i] * 0.5f); }
            // ... but only if they agree (median absolute deviation under 0.35 half-resolution pixels): on detail
            // finer than the sensor resolves, tiles lock onto different repeats and their median means nothing.
            if (tx2.size() >= 6) {
                const float mx = median_of(tx2), my = median_of(ty2);
                std::vector<float> dev;
                for (size_t i = 0; i < tx2.size(); ++i) dev.push_back(std::hypot(tx2[i] - mx, ty2[i] - my));
                if (median_of(dev) < 0.35f && (mx - wx) * (mx - wx) + (my - wy) * (my - wy) < 4 * 4) { wx = mx; wy = my; }
            }
            for (size_t i = 0; i < F.texture.size(); ++i) {
                const bool tex = textured(i);
                const float ox = F.dx[i] * 0.5f - wx, oy = F.dy[i] * 0.5f - wy;   // F is in sensor sites
                if (!tex || ox * ox + oy * oy > 1.5f * 1.5f) { F.dx[i] = 2 * wx; F.dy[i] = 2 * wy; }
            }
        }
        // A tile that locked onto the wrong thing (repeated texture) stands out from its neighbours.
        Field sm = F;
        for (int ty = 0; ty < nty; ++ty)
            for (int tx = 0; tx < ntx; ++tx) {
                std::vector<float> vx, vy;
                for (int j = std::max(0, ty - 1); j <= std::min(nty - 1, ty + 1); ++j)
                    for (int i = std::max(0, tx - 1); i <= std::min(ntx - 1, tx + 1); ++i) {
                        vx.push_back(F.dx[size_t(j) * ntx + i]);
                        vy.push_back(F.dy[size_t(j) * ntx + i]);
                    }
                sm.dx[size_t(ty) * ntx + tx] = median_of(vx);
                sm.dy[size_t(ty) * ntx + tx] = median_of(vy);
            }
        F = std::move(sm);
#ifdef RAW_BURST_DEBUG
        fprintf(stderr, "frame %d: global (%d,%d) coarse, centre tile shift (%.3f, %.3f) sites, scale %.3f\n", f, gx, gy,
                F.dx[size_t(nty / 2) * ntx + ntx / 2], F.dy[size_t(nty / 2) * ntx + ntx / 2], scale[f]);
#endif
    }
    // Where reference content at sensor (x, y) lies in frame f, by the tiles around it.
    auto displacement = [&](int f, float x, float y, float& ddx, float& ddy) {
        const Field& F = field[f];
        const float u = std::clamp((x - rx0) * 0.5f / kTile - 0.5f, 0.0f, float(F.nx - 1));
        const float v = std::clamp((y - ry0) * 0.5f / kTile - 0.5f, 0.0f, float(F.ny - 1));
        const int i0 = std::min(int(u), std::max(0, F.nx - 2)), j0 = std::min(int(v), std::max(0, F.ny - 2));
        const int i1 = std::min(i0 + 1, F.nx - 1), j1 = std::min(j0 + 1, F.ny - 1);
        const float fu = u - i0, fv = v - j0;
        auto bl = [&](const std::vector<float>& a) {
            return (a[size_t(j0) * F.nx + i0] * (1 - fu) + a[size_t(j0) * F.nx + i1] * fu) * (1 - fv) +
                   (a[size_t(j1) * F.nx + i0] * (1 - fu) + a[size_t(j1) * F.nx + i1] * fu) * fv;
        };
        ddx = bl(F.dx); ddy = bl(F.dy);
    };

    // The output frame: raw_to_prophoto's crop (format aspect, then the virtual lens), straightened.
    int cw = W, ch = H;
    if (in.cropAspect > 0) {
        if (float(W) / float(H) > in.cropAspect) cw = int(std::lround(H * in.cropAspect)); else ch = int(std::lround(W / in.cropAspect));
    }
    if (in.zoom > 1.001f) {
        cw = std::max(8, int(std::lround(cw / in.zoom)));
        ch = std::max(8, int(std::lround(ch / in.zoom)));
    }
    const std::vector<float>& dist = in.dist;
    const std::vector<float>& intr = in.intr;
    const bool straighten = dist.size() == 5 && intr.size() == 5 && intr[0] > 0 && intr[1] > 0;
    auto lens = [&](float sx, float sy, float& ox, float& oy) {
        if (!straighten) { ox = sx; oy = sy; return; }
        const float fx = intr[0], fy = intr[1], cx = intr[2], cy = intr[3], s = intr[4];
        const float yi = (sy - cy) / fy, xi = (sx - cx - s * yi) / fx;
        const float r2 = xi * xi + yi * yi;
        const float radial = 1 + dist[0] * r2 + dist[1] * r2 * r2 + dist[2] * r2 * r2 * r2;
        const float xc = xi * radial + dist[3] * 2 * xi * yi + dist[4] * (r2 + 2 * xi * xi);
        const float yc = yi * radial + dist[3] * (r2 + 2 * yi * yi) + dist[4] * 2 * xi * yi;
        ox = fx * xc + s * yc + cx;
        oy = fy * yc + cy;
    };
    // A whole lens (Settings > Multi-frame capture on the 13 / 23 / 104): raw_to_prophoto's trim, so the
    // straightened frame's edges stay on the sensor (and the outermost, noisiest sites are left out). A virtual lens
    // is well inside the sensor and needs none.
    float margin = 0.0f;
    if (in.zoom <= 1.001f) {
        for (; margin < 0.2f; margin += 0.0025f) {
            const float bw = cw * (1 - margin), bh = ch * (1 - margin), bx = (W - bw) / 2, by = (H - bh) / 2;
            bool inside = true;
            for (int i = 0; i <= 64 && inside; ++i) {
                const float f = i / 64.0f;
                const float pts[4][2] = {{bx + f * bw, by}, {bx + f * bw, by + bh}, {bx, by + f * bh}, {bx + bw, by + f * bh}};
                for (const auto& pt : pts) {
                    float ox, oy;
                    lens(pt[0], pt[1], ox, oy);
                    if (ox < 1.0f || oy < 1.0f || ox > W - 2.0f || oy > H - 2.0f) { inside = false; break; }
                }
            }
            if (inside) break;
        }
        margin = std::min(0.25f, margin + 0.012f);
    }
    const float srcW = cw * (1 - margin), srcH = ch * (1 - margin);
    // Up to 2x the sensor's sampling, and no more pixels than the engine takes (or 12 MP): a whole lens already
    // has more sites than that, so it comes out a little under the sensor's sampling, as raw_to_prophoto does.
    const double limit = std::min(double(in.maxPixels), 12.0e6);
    const double sr = std::clamp(std::sqrt(limit / (double(srcW) * srcH)), 0.25, 2.0);
    ow = std::max(1, int(srcW * sr)); oh = std::max(1, int(srcH * sr));
    const float x0 = (W - srcW) / 2, y0 = (H - srcH) / 2, step = srcW / ow;

    // Kernel weights by squared distance (sites). Detail from green alone through a narrow kernel (half of the
    // sensor's sites are green, and a burst fills the gaps between them); colour as differences from green through
    // a wide one, so red and blue (a quarter of the sites each) add no false colour or colour noise. On a
    // synthetic 8-frame burst a narrow kernel for every colour gave green/magenta speckle (2026-11-30). The narrow
    // kernel widens with fewer frames: one frame is plain interpolation.
    constexpr int kLut = 256;
    constexpr float kLutMax = 8.0f;
    const float narrow = nf >= 6 ? 0.5f : nf >= 3 ? 0.6f : 0.75f, wide = 1.1f;
    std::vector<float> kn(kLut + 1), kw(kLut + 1);
    for (int i = 0; i <= kLut; ++i) {
        const float d2 = kLutMax * i / kLut;
        kn[i] = std::exp(-d2 / (2 * narrow * narrow));
        kw[i] = std::exp(-d2 / (2 * wide * wide));
    }
    // The motion test, on the blurred half-resolution luminance (a 2 x 2 sum, so ~4x a site's signal): how far
    // frame f at reference point (sx, sy) may differ from the reference before it counts as motion. Its noise (a
    // blurred sum of 4 sites has about one site's noise; two frames' difference sqrt 2 of it), 2 % of the signal,
    // and the local gradient x 0.15 half-resolution pixels (what a slightly-off alignment moves an edge by; at 0.3
    // a frame a whole site off passed along thin twigs and doubled them).
    // 1 = keep, 0 = motion; ok false where the frame has nothing there.
    auto agreement = [&](int f, float sx, float sy, float ddx, float ddy, bool& ok) {
        const float hx = (sx - rx0 - 1) * 0.5f, hy = (sy - ry0 - 1) * 0.5f;
        const float a = soft[0].sample(hx, hy), b = soft[f].sample(hx + ddx * 0.5f, hy + ddy * 0.5f);
        ok = a >= 0 && b >= 0;
        if (!ok) return 0.0f;
        const float gxv = 0.5f * (soft[0].sample(hx + 1, hy) - soft[0].sample(hx - 1, hy));
        const float gyv = 0.5f * (soft[0].sample(hx, hy + 1) - soft[0].sample(hx, hy - 1));
        const float grad = std::sqrt(gxv * gxv + gyv * gyv);
        const float sigma = noise.size() == 8 ? std::sqrt(std::max(ns * a * 0.25f + no, 1e-10f)) : 0.004f + 0.01f * a;
        const float t = 3.0f * 1.41f * sigma + 0.02f * a + 0.15f * grad;
        const float e = std::fabs(a - b) / t;
        return e <= 1 ? 1.0f : std::exp(-2.0f * (e - 1) * (e - 1));
    };

    // 3. The merge, per output pixel.
    float k[9];
    using rawcommon::kXyzToProPhoto;
    for (int r = 0; r < 3; ++r)
        for (int c = 0; c < 3; ++c)
            k[r * 3 + c] = kXyzToProPhoto[r * 3] * in.fwd[c] + kXyzToProPhoto[r * 3 + 1] * in.fwd[3 + c] + kXyzToProPhoto[r * 3 + 2] * in.fwd[6 + c];
    std::vector<float> outpx(size_t(ow) * oh * 3);
    rows_in_parallel(oh, [&](int v0, int v1) {
        for (int v = v0; v < v1; ++v)
            for (int u = 0; u < ow; ++u) {
                float sx, sy;
                lens(x0 + (u + 0.5f) * step, y0 + (v + 0.5f) * step, sx, sy);
                // Clipped sites: green clips first, and a clipped green read as the brightest white next to red and
                // blue that did not clip made green lines along branches against a bright sky (Pixel Fold,
                // 2026-11-30); deciding per colour whether it clipped made coloured blotches along the edges instead
                // (synthetic test). So colour comes from unclipped sites only, and fades to neutral, smoothly, as the
                // share of clipped sites around the point grows: blown highlights and their edges are white and grey,
                // as on film's shoulder, never green or magenta.
                double tot[3] = {0, 0, 0}, totw[3] = {0, 0, 0};   // wide kernel, per colour, unclipped sites
                double satw[3] = {0, 0, 0};                         // wide kernel weight of clipped sites
                double gn = 0, gnw = 0, gnsat = 0;                  // narrow kernel, green, unclipped / clipped weight
                for (int f = 0; f < nf; ++f) {
                    float fx = sx, fy = sy, rob = 1;
                    if (f > 0) {
                        float ddx, ddy;
                        displacement(f, sx, sy, ddx, ddy);
                        bool ok;
                        rob = agreement(f, sx, sy, ddx, ddy, ok);
                        if (!ok || rob < 0.02f) continue;
                        fx += ddx; fy += ddy;
                    }
                    // Bayer sites are at integer positions; a site's centre is at +0.5.
                    const float cxs = fx - 0.5f, cys = fy - 0.5f;
                    const int ix = int(std::floor(cxs)), iy = int(std::floor(cys));
                    for (int yy = iy - 1; yy <= iy + 2; ++yy)
                        for (int xx = ix - 1; xx <= ix + 2; ++xx) {
                            float val;
                            bool sat;
                            if (!site(f, xx, yy, val, &sat)) continue;
                            const int c = cfa_colour(cfa, xx, yy);
                            const float ddx = float(xx) - cxs, ddy = float(yy) - cys;
                            const float d2 = ddx * ddx + ddy * ddy;
                            if (d2 >= kLutMax) continue;
                            const int li = int(d2 * (kLut / kLutMax));
                            const float w = rob * kw[li];
                            const float wn = c == 1 ? rob * kn[li] : 0.0f;
                            if (sat) { satw[c] += w; gnsat += wn; continue; }
                            tot[c] += w * val;
                            totw[c] += w;
                            if (c == 1) { gn += wn * val; gnw += wn; }
                        }
                }
                // The share of clipped sites here, and the brightness counting them as the brightest white.
                const double satAll = satw[0] + satw[1] + satw[2], unsatAll = totw[0] + totw[1] + totw[2];
                const float clipShare = float(satAll / std::max(1e-9, satAll + unsatAll));
                float all[3];
                for (int c = 0; c < 3; ++c) all[c] = float((tot[c] + satw[c] * gmax) / std::max(1e-9, totw[c] + satw[c]));
                const float gAllFine = (gnw + gnsat) > 0.05 ? float((gn + gnsat * gmax) / (gnw + gnsat)) : all[1];
                // Colour from the unclipped sites (a colour with none takes the all-sites value).
                float cam[3];
                for (int c = 0; c < 3; ++c) cam[c] = totw[c] > 1e-6 ? float(tot[c] / totw[c]) : all[c];
                // Fine green where it has samples close enough; colour carried as differences from the wide green.
                // At a hard edge (fine and wide green far apart) the wide colour belongs half to the other side, so
                // it is carried at less than full strength there: a neutral edge rather than a coloured fringe.
                if (gnw > 0.05 && totw[1] > 1e-6) {
                    const float gFine = float(gn / gnw), gWide = cam[1];
                    const float edge = std::fabs(gFine - gWide) / (0.25f * std::max(gFine, gWide) + 1e-4f);
                    const float keep = 1.0f / (1.0f + edge * edge);
                    cam[0] = std::max(0.0f, gFine + keep * (cam[0] - gWide));
                    cam[2] = std::max(0.0f, gFine + keep * (cam[2] - gWide));
                    cam[1] = gFine;
                }
                // Towards clipping, to neutral: from no clipped sites (full colour) to 15 % of them (grey at the
                // brightness counting clipped sites as white, detail from the fine green).
                if (clipShare > 0) {
                    const float t = std::min(1.0f, clipShare / 0.15f), s = t * t * (3 - 2 * t);
                    const float grey = std::max(gAllFine, 0.0f);
                    for (int c = 0; c < 3; ++c) cam[c] += s * (grey - cam[c]);
                }
                float* d = &outpx[(size_t(v) * ow + u) * 3];
                for (int r = 0; r < 3; ++r) d[r] = std::max(0.0f, k[r * 3] * cam[0] + k[r * 3 + 1] * cam[1] + k[r * 3 + 2] * cam[2]);
            }
    });

    // 4. Exposure, exactly as raw_to_prophoto.
    if ((in.gain > 0 && in.previewMedian > 0) || in.targetMedian > 0) {
        std::vector<float> lum;
        lum.reserve(size_t(ow) * oh / 61 + 1);
        for (size_t i = 0; i < size_t(ow) * oh; i += 61) {
            const float* d = &outpx[i * 3];
            lum.push_back(0.2880f * d[0] + 0.7119f * d[1] + 0.0001f * d[2]);
        }
        std::nth_element(lum.begin(), lum.begin() + lum.size() / 2, lum.end());
        const float med = lum[lum.size() / 2];
        if (med > 1e-6f) {
            const float want = in.gain > 0 && in.previewMedian > 0 ? in.gain * in.previewMedian / med : in.targetMedian / med;
            const float gx = std::clamp(want, 1.0f / 16, 64.0f);
            for (float& x : outpx) x *= gx;
        }
    }
    return outpx;
}
