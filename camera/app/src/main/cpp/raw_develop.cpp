// SPDX-License-Identifier: GPL-3.0-or-later
#include "raw_develop.hpp"

#include <algorithm>
#include <cmath>
#include <limits>
#include <thread>

#include "raw_common.hpp"

namespace {
using rawcommon::cfa_colour;
using rawcommon::kSaturated;
using rawcommon::rows_in_parallel;
// How far the cleanup moves each site to its neighbours' average (clean_sensor_noise).
constexpr float kCleanAmount = 0.5f;

// find_hot_pixels: how far above its brightest same-colour neighbour a site must be, as the larger of
// kHotRange x those neighbours' spread (max - min; about 2.9 noise on a flat patch, more on texture),
// kHotSigma x the frame's dark noise and kHotMinDn sensor levels. Then light from the scene: the 4 touching sites
// (other colours) lit above the ring beyond them by more than kHotLight of the site's excess (a faint point of
// light), or by more than kHotLightSigma x the noise of that difference and kHotBleed of the excess (a bright one,
// strongly coloured; a strong hot pixel's charge bleeds a little into its neighbours, hence the bleed).
// kHotRatio: the excess must also be this many times the brightest neighbour's own signal. A hot pixel's charge is
// the sensor's (dark current), the same on black as on a lit wall, so it shows on dark; glitter, sparkle and
// highlights are the scene's light, and scale with the surface they sit on. The Pixel's RAW is sharp enough for
// a single site of glitter to stand alone (the 23 mm's anti-vandal paint, 2026-12-03 DNG): without this the test
// dimmed one colour of each fleck.
constexpr float kHotRatio = 1.0f;
constexpr float kHotRange = 1.5f;
constexpr float kHotSigma = 6.0f;
constexpr float kHotMinDn = 2.0f;
constexpr float kHotLight = 0.15f;
constexpr float kHotLightSigma = 4.0f;
constexpr float kHotBleed = 0.05f;
}  // namespace

HotPixels find_hot_pixels(const uint8_t* base, int w, int h, int rowStride, const std::vector<float>& black) {
    HotPixels hp;
    hp.w = w; hp.h = h;
    if (!base || w < 16 || h < 16 || black.size() != 4) return hp;
    auto s = [&](int x, int y) {
        return float(reinterpret_cast<const uint16_t*>(base + size_t(y) * rowStride)[x]) - black[(y & 1) * 2 + (x & 1)];
    };

    // 1. The frame's noise in its darker half, per 2x2 position: each sampled site against the mean of its 4 nearest
    //    same-colour neighbours (that difference's spread is the noise x sqrt(1.25)), robustly (median absolute).
    //    Texture only raises it, which makes the test stricter, never looser.
    float sigma[4];
    {
        std::vector<float> lvl[4], dev[4];
        for (int y = 2; y < h - 2; y += 3)
            for (int x = 2; x < w - 2; x += 3) {
                const int pos = (y & 1) * 2 + (x & 1);
                const float m4 = 0.25f * (s(x - 2, y) + s(x + 2, y) + s(x, y - 2) + s(x, y + 2));
                lvl[pos].push_back(m4);
                dev[pos].push_back(std::fabs(s(x, y) - m4));
            }
        for (int p = 0; p < 4; ++p) {
            sigma[p] = 1.0f;
            const size_t n = lvl[p].size();
            if (n < 64) continue;
            std::vector<float> sorted = lvl[p];
            std::nth_element(sorted.begin(), sorted.begin() + n / 2, sorted.end());
            const float darkUpTo = sorted[n / 2];
            std::vector<float> d;
            d.reserve(n / 2 + 1);
            for (size_t i = 0; i < n; ++i) if (lvl[p][i] <= darkUpTo) d.push_back(dev[p][i]);
            std::nth_element(d.begin(), d.begin() + d.size() / 2, d.end());
            sigma[p] = std::max(0.5f, 1.4826f * d[d.size() / 2] / std::sqrt(1.25f));
        }
    }

    // The noise of (4 touching - 4 beyond) / 4: sqrt(8) / 4 of a site's, the 4 positions' average.
    const float litNoise = 0.25f * (sigma[0] + sigma[1] + sigma[2] + sigma[3]) * std::sqrt(8.0f) / 4;

    // 2. The sites (3 from the edge: the ring beyond the touching sites is 3 away).
    hp.mask.assign(size_t(w) * h, 0);
    std::vector<size_t> found(size_t(h), 0);
    rows_in_parallel(h, [&](int y0, int y1) {
        for (int y = std::max(y0, 3); y < std::min(y1, h - 3); ++y)
            for (int x = 3; x < w - 3; ++x) {
                const float v = s(x, y);
                float hi = -1e30f, lo = 1e30f;
                for (int dy = -2; dy <= 2; dy += 2)
                    for (int dx = -2; dx <= 2; dx += 2) {
                        if (!(dx || dy)) continue;
                        const float n = s(x + dx, y + dy);
                        hi = std::max(hi, n);
                        lo = std::min(lo, n);
                    }
                const float excess = v - hi;
                const float need = std::max({kHotRange * (hi - lo), kHotSigma * sigma[(y & 1) * 2 + (x & 1)], kHotMinDn,
                                             kHotRatio * hi});
                if (excess <= need) continue;
                const float touching = s(x - 1, y) + s(x + 1, y) + s(x, y - 1) + s(x, y + 1);
                const float beyond = s(x - 3, y) + s(x + 3, y) + s(x, y - 3) + s(x, y + 3);
                const float lit = 0.25f * (touching - beyond);
                if (lit > kHotLight * excess || lit > std::max(kHotLightSigma * litNoise, kHotBleed * excess)) continue;
                hp.mask[size_t(y) * w + x] = 1;
                ++found[size_t(y)];
            }
    });
    for (size_t n : found) hp.count += n;
    if (hp.count == 0) std::vector<uint8_t>().swap(hp.mask);
    return hp;
}

void clean_sensor_noise(std::vector<float>& m, int w, int h, const std::vector<float>& noise, float amount) {
    if (noise.size() != 8 || w < 8 || h < 8 || m.size() != size_t(w) * h || !(amount > 0)) return;
    // Same-colour neighbours are 2 sites apart. Spatial weights over 5 x 5 of them (sigma 0.7 of them); a site's
    // neighbour counts only while their smoothed signals differ by about its noise or less (range sigma 0.6 noise).
    // "Lighter", jegly's pick on Fold DNGs (2026-11-26): with kCleanAmount 0.5 the 13 mm wall's noise 4.5 -> 3.1
    // levels, the 23 mm painting's texture and the speaker grille kept.
    constexpr int R = 2;
    constexpr float kSpatial = 0.7f, kRange = 0.6f;
    float ws[2 * R + 1][2 * R + 1];
    for (int j = -R; j <= R; ++j)
        for (int i = -R; i <= R; ++i) ws[j + R][i + R] = std::exp(-float(i * i + j * j) / (2 * kSpatial * kSpatial));
    constexpr int kLut = 512;
    constexpr float kLutMax = 8.0f;   // exp(-8) ~ 0: beyond it a neighbour is another surface
    float lut[kLut + 1];
    for (int i = 0; i <= kLut; ++i) lut[i] = std::exp(-kLutMax * float(i) / kLut);
    const std::vector<float> src = m;

    // The guide: each site's 3 x 3 same-colour mean (noise a third), so the range test isn't fooled by noise.
    std::vector<float> guide(src.size());
    rows_in_parallel(h, [&](int y0, int y1) {
        for (int y = y0; y < y1; ++y)
            for (int x = 0; x < w; ++x) {
                const size_t at = size_t(y) * w + x;
                if (src[at] == kSaturated) { guide[at] = kSaturated; continue; }
                float sum = 0;
                int n = 0;
                for (int dy = -2; dy <= 2; dy += 2)
                    for (int dx = -2; dx <= 2; dx += 2) {
                        const int xx = x + dx, yy = y + dy;
                        if (xx < 0 || yy < 0 || xx >= w || yy >= h) continue;
                        const float v = src[size_t(yy) * w + xx];
                        if (v != kSaturated) { sum += v; ++n; }
                    }
                guide[at] = sum / float(n);
            }
    });

    rows_in_parallel(h, [&](int y0, int y1) {
        for (int y = y0; y < y1; ++y)
            for (int x = 0; x < w; ++x) {
                const size_t at = size_t(y) * w + x;
                if (src[at] == kSaturated) continue;
                const int pos = (y & 1) * 2 + (x & 1);
                const float g = guide[at];
                const float sigma = std::sqrt(std::max(noise[2 * pos] * std::max(g, 0.0f) + noise[2 * pos + 1], 1e-12f));
                const float scale = float(kLut) / kLutMax / (2 * kRange * kRange * sigma * sigma);
                float sum = 0, wsum = 0;
                for (int j = -R; j <= R; ++j) {
                    const int yy = y + 2 * j;
                    if (yy < 0 || yy >= h) continue;
                    for (int i = -R; i <= R; ++i) {
                        const int xx = x + 2 * i;
                        if (xx < 0 || xx >= w) continue;
                        const size_t b = size_t(yy) * w + xx;
                        if (src[b] == kSaturated) continue;
                        const float d = guide[b] - g;
                        const float u = d * d * scale;
                        if (u >= kLut) continue;
                        const float wt = ws[j + R][i + R] * lut[int(u)];
                        sum += wt * src[b];
                        wsum += wt;
                    }
                }
                m[at] = src[at] + amount * (sum / wsum - src[at]);   // wsum >= the site's own weight (1)
            }
    });
}

std::vector<float> raw_to_prophoto(const RawInput& in, int& ow, int& oh, std::string& error) {
    const uint8_t* base = in.base;
    const int w = in.w, h = in.h, rowStride = in.rowStride, cfa = in.cfa, gw = in.gw, gh = in.gh;
    const std::vector<float>& black = in.black;
    const float white = in.white;
    const std::vector<float>& neutral = in.neutral;
    const std::vector<float>& fwd = in.fwd;
    const std::vector<float>& shading = in.shading;
    const std::vector<float>& dist = in.dist;
    const std::vector<float>& intr = in.intr;
    const float cropAspect = in.cropAspect;
    const int maxPixels = in.maxPixels;
    const float targetMedian = in.targetMedian;
    if (!base || w < 8 || h < 8) { error = "no RAW data"; return {}; }
    if (black.size() != 4 || neutral.size() != 3 || fwd.size() != 9) { error = "incomplete RAW metadata"; return {}; }
    // White balance gains from the as-shot neutral, the smallest at 1.
    float g[3];
    for (int c = 0; c < 3; ++c) g[c] = neutral[c] > 1e-6f ? 1.0f / neutral[c] : 1.0f;
    const float gmin = std::min({g[0], g[1], g[2]}), gmax = std::max({g[0], g[1], g[2]}) / gmin;
    for (float& v : g) v /= gmin;
    const bool shade = shading.size() == size_t(gw) * gh * 4 && gw > 1 && gh > 1;

    // 1. The mosaic: black subtracted, scaled to white (saturated sites marked -1), the sensor noise cleaned if
    //    asked (in these, the sensor's own units, which its noise model is in), then lens shading and white balance
    //    applied. Saturated sites go to the brightest white so clipped highlights stay neutral.
    //    Hot pixels (Settings) first: the median of their same-colour neighbours instead, in sensor levels.
    const HotPixels hot = in.hotPixels ? find_hot_pixels(base, w, h, rowStride, black) : HotPixels{};
    auto rawAt = [&](int x, int y, float& out) {
        if (x < 0 || y < 0 || x >= w || y >= h) return false;
        out = float(reinterpret_cast<const uint16_t*>(base + size_t(y) * rowStride)[x]);
        return true;
    };
    std::vector<float> m(size_t(w) * h);
    for (int y = 0; y < h; ++y) {
        const auto* row = reinterpret_cast<const uint16_t*>(base + size_t(y) * rowStride);
        for (int x = 0; x < w; ++x) {
            const float b = black[(y & 1) * 2 + (x & 1)];
            const float raw = hot.at(x, y) ? hot_pixel_fill(hot, x, y, rawAt) : float(row[x]);
            const float v = (raw - b) / std::max(1.0f, white - b);
            m[size_t(y) * w + x] = v >= 0.98f ? kSaturated : v;
        }
    }
    clean_sensor_noise(m, w, h, in.noise, kCleanAmount);
    for (int y = 0; y < h; ++y) {
        const float sy = float(y) / float(h - 1) * float(gh - 1);
        const int y0 = std::min(int(sy), gh - 2);
        const float fy = sy - float(y0);
        for (int x = 0; x < w; ++x) {
            const int col = cfa_colour(cfa, x, y);
            float v = m[size_t(y) * w + x];
            if (v == kSaturated) { m[size_t(y) * w + x] = gmax; continue; }
            if (shade) {
                const int ch = col == 0 ? 0 : col == 2 ? 3 : ((y & 1) == 0 ? 1 : 2);
                const float sx = float(x) / float(w - 1) * float(gw - 1);
                const int x0 = std::min(int(sx), gw - 2);
                const float fx = sx - float(x0);
                auto at = [&](int gx, int gy) { return shading[(size_t(gy) * gw + gx) * 4 + ch]; };
                const float s = (at(x0, y0) * (1 - fx) + at(x0 + 1, y0) * fx) * (1 - fy) +
                                (at(x0, y0 + 1) * (1 - fx) + at(x0 + 1, y0 + 1) * fx) * fy;
                v *= s;
            }
            m[size_t(y) * w + x] = std::max(0.0f, v) * g[col];
        }
    }

    // 2. Demosaic (Malvar, He and Cutler 2004), into camera RGB.
    auto M = [&](int x, int y) {
        x = x < 0 ? -x : (x >= w ? 2 * w - 2 - x : x);
        y = y < 0 ? -y : (y >= h ? 2 * h - 2 - y : y);
        return m[size_t(y) * w + x];
    };
    std::vector<float> rgb(size_t(w) * h * 3);
    for (int y = 0; y < h; ++y) {
        for (int x = 0; x < w; ++x) {
            const float c = M(x, y);
            const int col = cfa_colour(cfa, x, y);
            float out[3];
            out[col] = c;
            if (col == 1) {
                // Green site: red and blue, from its row and its column.
                const float horiz = (5 * c + 4 * (M(x - 1, y) + M(x + 1, y)) - (M(x - 2, y) + M(x + 2, y)) -
                                     (M(x - 1, y - 1) + M(x + 1, y - 1) + M(x - 1, y + 1) + M(x + 1, y + 1)) +
                                     0.5f * (M(x, y - 2) + M(x, y + 2))) / 8;
                const float vert = (5 * c + 4 * (M(x, y - 1) + M(x, y + 1)) - (M(x, y - 2) + M(x, y + 2)) -
                                    (M(x - 1, y - 1) + M(x + 1, y - 1) + M(x - 1, y + 1) + M(x + 1, y + 1)) +
                                    0.5f * (M(x - 2, y) + M(x + 2, y))) / 8;
                const int rowColour = cfa_colour(cfa, x + 1, y);   // the non-green colour in this row
                if (rowColour == 0) { out[0] = horiz; out[2] = vert; } else { out[2] = horiz; out[0] = vert; }
            } else {
                const float green = (4 * c + 2 * (M(x - 1, y) + M(x + 1, y) + M(x, y - 1) + M(x, y + 1)) -
                                     (M(x - 2, y) + M(x + 2, y) + M(x, y - 2) + M(x, y + 2))) / 8;
                const float other = (6 * c + 2 * (M(x - 1, y - 1) + M(x + 1, y - 1) + M(x - 1, y + 1) + M(x + 1, y + 1)) -
                                     1.5f * (M(x - 2, y) + M(x + 2, y) + M(x, y - 2) + M(x, y + 2))) / 8;
                out[1] = green;
                out[col == 0 ? 2 : 0] = other;
            }
            float* d = &rgb[(size_t(y) * w + x) * 3];
            d[0] = std::max(0.0f, out[0]); d[1] = std::max(0.0f, out[1]); d[2] = std::max(0.0f, out[2]);
        }
    }
    std::vector<float>().swap(m);

    // 3. Camera RGB -> XYZ D50 (forward matrix) -> linear ProPhoto (D50), one matrix.
    using rawcommon::kXyzToProPhoto;
    float k[9];
    for (int r = 0; r < 3; ++r)
        for (int c = 0; c < 3; ++c)
            k[r * 3 + c] = kXyzToProPhoto[r * 3] * fwd[c] + kXyzToProPhoto[r * 3 + 1] * fwd[3 + c] + kXyzToProPhoto[r * 3 + 2] * fwd[6 + c];

    // 4. The frame: the crop for the format, straightened (Camera2's lens model), scaled to the GPU's limit.
    int cw = w, ch = h;
    if (cropAspect > 0) {
        if (float(w) / float(h) > cropAspect) cw = int(std::lround(h * cropAspect)); else ch = int(std::lround(w / cropAspect));
    }
    // A virtual lens: the centre of that frame. Its edges are well inside the straightened sensor, so the trim below
    // finds no margin and the extra 1.2 % is not taken (it would make a 35 a 35.4).
    const bool zoomed = in.zoom > 1.001f;
    if (zoomed) {
        cw = std::max(8, int(std::lround(cw / in.zoom)));
        ch = std::max(8, int(std::lround(ch / in.zoom)));
    }
    const bool straighten = dist.size() == 5 && intr.size() == 5 && intr[0] > 0 && intr[1] > 0;
    // Where an output point samples the sensor once the lens is straightened (Camera2's LENS_DISTORTION model).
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
    // The trim: the smallest that keeps every edge point of the straightened frame on the sensor (no repeated edge
    // pixels), plus 1.2 % so the sensor's outermost, noisiest pixels (most lens-shading gain) are left out too.
    float margin = 0.0f;
    for (; margin < 0.2f; margin += 0.0025f) {
        const float bw = cw * (1 - margin), bh = ch * (1 - margin), bx = (w - bw) / 2, by = (h - bh) / 2;
        bool inside = true;
        for (int i = 0; i <= 64 && inside; ++i) {
            const float f = i / 64.0f;
            const float pts[4][2] = {{bx + f * bw, by}, {bx + f * bw, by + bh}, {bx, by + f * bh}, {bx + bw, by + f * bh}};
            for (const auto& pt : pts) {
                float ox, oy;
                lens(pt[0], pt[1], ox, oy);
                if (ox < 1.0f || oy < 1.0f || ox > w - 2.0f || oy > h - 2.0f) { inside = false; break; }
            }
        }
        if (inside) break;
    }
    margin = std::min(0.25f, margin + (zoomed ? 0.0f : 0.012f));
    const float srcW = cw * (1 - margin), srcH = ch * (1 - margin);
    double scale = std::min(1.0, std::sqrt(double(maxPixels) / (double(srcW) * srcH)));
    ow = std::max(1, int(srcW * scale)); oh = std::max(1, int(srcH * scale));
    const float x0 = (w - srcW) / 2, y0 = (h - srcH) / 2, step = srcW / ow;
    std::vector<float> outpx(size_t(ow) * oh * 3);
    auto sample = [&](float sx, float sy, float* d) {
        sx = std::clamp(sx, 0.0f, float(w - 1.001f));
        sy = std::clamp(sy, 0.0f, float(h - 1.001f));
        const int ix = int(sx), iy = int(sy);
        const float fx = sx - ix, fy = sy - iy;
        const float* a = &rgb[(size_t(iy) * w + ix) * 3];
        const float* b = a + 3;
        const float* c = a + size_t(w) * 3;
        const float* e = c + 3;
        for (int i = 0; i < 3; ++i)
            d[i] = (a[i] * (1 - fx) + b[i] * fx) * (1 - fy) + (c[i] * (1 - fx) + e[i] * fx) * fy;
    };
    for (int v = 0; v < oh; ++v) {
        for (int u = 0; u < ow; ++u) {
            float sx, sy;
            lens(x0 + (u + 0.5f) * step, y0 + (v + 0.5f) * step, sx, sy);
            float cam[3];
            sample(sx, sy, cam);
            float* d = &outpx[(size_t(v) * ow + u) * 3];
            for (int r = 0; r < 3; ++r) d[r] = std::max(0.0f, k[r * 3] * cam[0] + k[r * 3 + 1] * cam[1] + k[r * 3 + 2] * cam[2]);
        }
    }
    std::vector<float>().swap(rgb);

    // 5. Exposure: the film meter's brightness (see RawInput), or a target median.
    if ((in.gain > 0 && in.previewMedian > 0) || targetMedian > 0) {
        std::vector<float> lum;
        lum.reserve(size_t(ow) * oh / 64 + 1);
        for (size_t i = 0; i < size_t(ow) * oh; i += 61) {
            const float* d = &outpx[i * 3];
            lum.push_back(0.2880f * d[0] + 0.7119f * d[1] + 0.0001f * d[2]);   // ProPhoto Y
        }
        std::nth_element(lum.begin(), lum.begin() + lum.size() / 2, lum.end());
        const float med = lum[lum.size() / 2];
        if (med > 1e-6f) {
            const float want = in.gain > 0 && in.previewMedian > 0 ? in.gain * in.previewMedian / med : targetMedian / med;
            const float gain = std::clamp(want, 1.0f / 16, 64.0f);
            for (float& x : outpx) x *= gain;
        }
    }
    return outpx;
}

void prophoto_to_srgb8(const float* px, int w, int h, uint8_t* rgba, int strideBytes) {
    static const float m[9] = {2.0343589f, -0.7272876f, -0.3070713f, -0.2288214f, 1.2317270f, -0.0029056f,
                               -0.0085555f, -0.1532861f, 1.1618416f};
    for (int y = 0; y < h; ++y) {
        uint8_t* row = rgba + size_t(y) * strideBytes;
        for (int x = 0; x < w; ++x) {
            const float* p = &px[(size_t(y) * w + x) * 3];
            for (int c = 0; c < 3; ++c) {
                float v = m[c * 3] * p[0] + m[c * 3 + 1] * p[1] + m[c * 3 + 2] * p[2];
                v = std::clamp(v, 0.0f, 1.0f);
                v = v <= 0.0031308f ? 12.92f * v : 1.055f * std::pow(v, 1.0f / 2.4f) - 0.055f;
                row[4 * x + c] = uint8_t(v * 255.0f + 0.5f);
            }
            row[4 * x + 3] = 255;
        }
    }
}
