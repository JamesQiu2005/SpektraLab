// film_variants.cpp -- the host half of `shaders/film_variants.metal`: what goes round `film_direct`'s passes for a film,
// a pixel or a setting they do not hold themselves.
//
//   - the highlight boost and the headroom, from the frame's own maximum (`film_lift`);
//   - a coupler curve that bends hard between the even grid's steps (`knotted_curve`);
//   - every grain but the plain one: an amount that is not 1 (which is what the app sends for 115 of its 116 films, each
//     stock's own granularity), one layer, dye clouds (70 films at 45 MP on 35 mm, every film from half frame down),
//     Grain Softness and the micro-structure (`grain_visit`).
#include <algorithm>
#include <cmath>
#include <cstdlib>

#include "film_tiles.hpp"
#include "halation_psf.hpp"
#include "latitude_fit.hpp"
#include "pipeline.hpp"

namespace spk {

namespace {

using slm::kMidgray;

constexpr double kLeastBlur = 0.4;        // `kMinEffectiveBlurSigma`
// A blur of the draws from here up is made at half size (`Blur::wide_sum`): of white noise that is the full-size blur to
// 0.2 % of its spread, and a tile with room for it was 26 ms a pack at 45 MP, against 7 and the reads.
constexpr double kWideSigma = 1.5;
constexpr int kPacks = 5, kTaps = 6;      // film_variants.metal

// `FilmGrain` and `FilmLift` there, field for field.
struct FilmGrain {
    uint32_t w, h, fw, x0, y0;
    uint32_t seed, levels, from, packs, soft, wide;
    uint32_t cw, ch, cp;
    float amount, own[3];
    float span[7], level[9];
    float micro[2], base[3];
    uint32_t kind[kPacks], r[kPacks];
    uint32_t channel[kPacks * 4], table[kPacks * 4];
    float carry[kPacks * 4], on[kPacks * 4];
    float taps[kPacks * kTaps * 4];
};
struct FilmLift { uint32_t n, boost, headroom; float b[4], p[7]; };

// Two Gaussians one after the other, as one kernel: each as `Blur` cuts it, and what is left under 1e-4 at the ends off.
std::vector<double> folded(double s1, double s2) {
    std::vector<double> out{1.0};
    for (double s : {s1, s2}) {
        if (!(s > 0.0)) continue;
        Vec k;
        const size_t r = gaussian_kernel_1d(s, 3.0, k);
        std::vector<double> next(out.size() + 2 * r, 0.0);
        for (size_t i = 0; i < out.size(); ++i)
            for (size_t j = 0; j <= 2 * r; ++j) next[i + j] += out[i] * k[j];
        out.swap(next);
    }
    if (s1 > 0.0 && s2 > 0.0)     // 3.3 sigma at the least, as wide as these get
        while (out.size() > 2 * size_t(kTaps) - 1 || (out.size() > 3 && out.front() < 1e-4)) { out.erase(out.begin()); out.pop_back(); }
    if (!(s1 > 0.0 && s2 > 0.0)) return out;    // one alone: `Blur`'s own taps, to the bit
    double sum = 0.0;
    for (double v : out) sum += v;
    for (double& v : out) v /= sum;
    return out;
}

}  // namespace

// `most`: each group's largest exposure, as `spk_film_expose_max` left it.
bool Pipeline::film_lift(Image& raw, const gpu::BufferRef& most, size_t count, std::string& error) {
    const HalationParams& hal = params_.film_render.halation;
    if (!gpu_->flush(error)) return false;
    std::vector<float> m(count);
    if (!gpu_->read(most.get(), 0, m.data(), count * sizeof(float), error)) return false;
    float best = m[0];
    for (float v : m) best = std::fmax(best, v);
    FilmLift L{};
    L.n = uint32_t(raw.pixels());
    double most_raw = double(best);
    if (!(most_raw > 0.0)) return true;   // black, or under it: the log reads both as nothing
    if (hal.boost_ev != 0.0) {            // `node_boost`'s constants
        const double raw_x0 = std::min(std::max(kMidgray * std::pow(2.0, hal.protect_ev), 0.0), most_raw);
        if (raw_x0 != most_raw) {
            const double a = std::pow(28.0, 1.0 - hal.boost_range), x0 = raw_x0 / most_raw;
            const double denom = std::exp(a * (1.0 - x0)) - a * (1.0 - x0) - 1.0;
            if (denom <= 0.0) {
                error = "invalid highlight-boost parameters: the normalisation denominator is non-positive";
                return false;
            }
            const double kk = (std::pow(2.0, hal.boost_ev) - 1.0) / denom;
            L.boost = 1;
            L.b[0] = float(raw_x0); L.b[1] = float(1.0 / most_raw); L.b[2] = float(a); L.b[3] = float(kk * most_raw);
            // The lift only grows with its input, so the lifted frame's maximum is the maximum lifted.
            const float dx = (best - L.b[0]) * L.b[1];
            most_raw = double(best + L.b[3] * (std::exp(L.b[2] * dx) - L.b[2] * dx - 1.0f));
        }
    }
    if (headroom_wanted()) {              // `node_headroom`'s
        L.headroom = 1;
        const float p[7] = {float(1.0 / most_raw), float(kHeadroomClipFromEv), float(1.0 / (kHeadroomClipToEv - kHeadroomClipFromEv)),
                            float(hal.headroom_ev), float(1.0 / kMidgray), float(hal.headroom_from_ev),
                            float(1.0 / (hal.headroom_to_ev - hal.headroom_from_ev))};
        for (int i = 0; i < 7; ++i) L.p[i] = p[i];
    }
    if (!L.boost && !L.headroom) return true;
    return gpu_->dispatch("spk_film_lift", {gpu::Arg::buf(raw.buf), gpu::Arg::inline_bytes(&L, 1)}, raw.pixels(), error);
}

bool Pipeline::headroom_wanted() const {
    const HalationParams& hal = params_.film_render.halation;
    return hal.active && hal.back_reflection && hal.headroom_ev > 0.0 && hal.halation_amount > 0.0 && hal.headroom_to_ev > hal.headroom_from_ev;
}

// A curve as `spk_curve3_knots` reads it, and `span` with it. `good` false: an axis that turns back, or knots so close that
// one cell cannot stand for them.
bool Pipeline::knotted_curve(const gpu::BufferRef& x, const gpu::BufferRef& y, size_t k, float span[7], gpu::BufferRef& out,
                             bool& good, std::string& error, bool held) {
    constexpr size_t n = 16384;
    constexpr double kEnd = 64.0;
    const float* xs = static_cast<const float*>(gpu_->contents(x.get()));
    const float* ys = static_cast<const float*>(gpu_->contents(y.get()));
    std::string key = "knots";
    key.append(reinterpret_cast<const char*>(xs), 3 * k * sizeof(float));
    key.append(reinterpret_cast<const char*>(ys), 3 * k * sizeof(float));
    good = true;
    span[6] = float(n);
    for (size_t c = 0; c < 3; ++c) {
        const double w = double(xs[3 * (k - 1) + c]) - double(xs[c]);
        for (size_t i = 1; i < k; ++i) good &= xs[3 * i + c] >= xs[3 * (i - 1) + c];
        good &= w > 0.0;
        span[c] = xs[c];
        span[3 + c] = float(std::fmax(w, 1e-12) / double(n));   // a cell's width, and the cells lie by this float exactly
    }
    if (!good || (out = cache_->device_table(key))) return true;
    if (held) { good = false; return true; }
    std::vector<float> t(3 * 3 * n * 4);
    double worst = 0.0;
    for (size_t c = 0; c < 3; ++c) {
        const double lo = xs[c], w = double(span[3 + c]) * double(n);
        const double from[3] = {lo, lo, lo + w * (1.0 - 1.0 / kEnd)}, wide[3] = {w, w / kEnd, w / kEnd};
        const auto X = [&](size_t i) { return double(xs[3 * i + c]); };
        const auto Y = [&](size_t i) { return double(ys[3 * i + c]); };
        for (size_t g = 0; g < 3; ++g) {
            size_t j = 0;    // the last knot at or before the cell's left
            const double step = wide[g] / double(n);
            for (size_t i = 0; i < n; ++i) {
                const double a = from[g] + step * double(i), b = a + step;
                const auto at = [&](double v, size_t s) {
                    while (s + 2 < k && X(s + 1) <= v) ++s;
                    const double dx = X(s + 1) - X(s);
                    return Y(s) + (dx > 0.0 ? std::min(std::max((v - X(s)) / dx, 0.0), 1.0) : (v > X(s) ? 1.0 : 0.0)) * (Y(s + 1) - Y(s));
                };
                while (j + 2 < k && X(j + 1) <= a) ++j;
                size_t e = j;
                while (e + 1 < k && X(e + 1) < b) ++e;   // the knots inside: j + 1 .. e
                const double ya = at(a, j), yb = at(b, j);
                const auto worst_of = [&](double u, double yk) {
                    double off = 0.0;
                    for (size_t q = j + 1; q <= e; ++q) {
                        const double f = (X(q) - a) / step;
                        off = std::max(off, std::fabs((f <= u ? ya + (u > 0.0 ? f / u : 1.0) * (yk - ya) : yk + (f - u) / (1.0 - u) * (yb - yk)) - Y(q)));
                    }
                    return off;
                };
                double u = 1.0, yk = yb, off = worst_of(1.0, yb);
                for (size_t q = j + 1; q <= e; ++q) {
                    const double f = std::min((X(q) - a) / step, 1.0 - 1e-6), o = worst_of(f, Y(q));
                    if (o < off) { off = o; u = f; yk = Y(q); }
                }
                // Read only where it is the finest: the ends' grids under the whole axis's first and last cells.
                const bool read = g != 0 || (a >= lo + w / kEnd && b <= lo + w * (1.0 - 1.0 / kEnd));
                if (read && step > 4e-6 * w / kEnd) worst = std::max(worst, off);
                float* o = &t[4 * ((c * 3 + g) * n + i)];
                o[0] = float(ya);
                o[1] = float(u > 0.0 ? (yk - ya) / u : 0.0);
                o[2] = float(u);
                o[3] = float(u < 1.0 ? (yb - yk) / (1.0 - u) : 0.0);
            }
        }
    }
    if (std::getenv("SPK_CURVE_LOG")) std::fprintf(stderr, "[curve] knots, k %zu worst %.2e\n", k, worst);
    good = worst <= 1e-4;   // `ended_curve`'s own bar
    if (!good) return true;
    out = gpu_->upload_persistent(t.data(), t.size() * sizeof(float), error);
    if (!out) return false;
    cache_->keep_device_table(key, out, t.size() * sizeof(float));
    return true;
}

// Which draws there are and what each is blurred by. A dye cloud's blur is one sub-layer's in one channel, so a channel's
// sub-layers without one are one signal -- one draw of their sum, by its own table -- and each clouded one another.
bool Pipeline::grain_plan(GrainPlan& G) const {
    const GrainParams& g = params_.film_render.grain;
    const double px = pixel_size_um_;
    G = GrainPlan{};
    if (!(px > 0.0) || std::getenv("SPK_GRAIN_REJECTION")) return false;
    const double soft = g.softness_um > 0.0 ? g.softness_um / px : 0.0;
    G.soft = soft > g.blur;
    G.own = g.blur > 0.0 ? g.blur : 0.0;
    // `grain_realise`: the one-layer grain leaves a blur this small out, the layered one does not.
    G.after = G.soft ? soft : (g.sublayers_active || g.blur > kLeastBlur) ? G.own : 0.0;
    if (G.own > 0.0 && (!Blur::is_fir(G.own) || Blur::fir_radius(G.own) > 2)) return false;   // no wire moves it from 0.65
    if (!g.sublayers_active) {
        G.one_layer = std::max(1, g.n_sub_layers);
        for (int c = 0; c < 3; ++c) {
            float* lp = G.lp + 4 * c;
            lp[0] = float(g.density_min[c]);
            lp[1] = float(params_.film.density_max[c] + g.density_min[c]);
            lp[2] = float(px * px / (g.particle_area_um2 * g.particle_scale[c]) / double(G.one_layer));
            lp[3] = float(g.uniformity[c]);
        }
        G.wide = G.after >= kWideSigma;
        return true;
    }
    double particle[3][3];
    bool clouds = false;
    grain_constants(G.lp, particle, clouds);
    for (auto& row : particle) for (double& s : row) if (!(s > kLeastBlur)) s = 0.0;
    G.wide = G.after >= kWideSigma;
    const auto wide = [&](double cloud) { return cloud > 0.0 && std::sqrt(cloud * cloud + G.after * G.after) >= kWideSigma; };
    if (clouds && !G.wide) {
        // The wide ones first and a pack a sub-layer, whose half-size sums are made one by one; then the rest, four a pack.
        for (int l = 0; l < 3; ++l)
            for (int c = 0; c < 3; ++c)
                if (wide(particle[l][c])) G.signal.push_back({uint8_t(c), uint8_t(1u << l), particle[l][c], l});
        G.wide = !G.signal.empty();
        for (int l = -1; l < 3; ++l)
            for (int c = 0; c < 3; ++c) {
                uint8_t mask = 0;
                for (int s = 0; s < 3; ++s)
                    if (l < 0 ? particle[s][c] == 0.0 : (s == l && particle[s][c] > 0.0 && !wide(particle[s][c]))) mask |= uint8_t(1u << s);
                if (mask) G.signal.push_back({uint8_t(c), mask, l < 0 ? 0.0 : particle[l][c], -1});
            }
    } else if (clouds) {
        // Under a softness this wide the clouds are a few percent of the spread: their variance, by each layer's share.
        for (int c = 0; c < 3; ++c) {
            double v = 0.0, n = 0.0;
            for (int l = 0; l < 3; ++l) {
                const float* lp = G.lp + 4 * (3 * c + l);
                const double share = double(lp[1]) * lp[1] / lp[2];
                v += share * particle[l][c] * particle[l][c];
                n += share;
            }
            G.whole_cloud[c] = n > 0.0 ? std::sqrt(v / n) : 0.0;
        }
    }
    const double micro = g.micro_structure[1] * 0.001 / px;
    if (micro > 0.05) {
        const double field = g.micro_structure[0] / px;
        G.micro = micro;
        G.micro_blur = field > kLeastBlur && field < kWideSigma ? field : 0.0;
    }
    return true;
}

// The grain over a clean developed negative, `node_grain`'s picture. `out` with a plane already is written there.
// `declined`: nothing was made.
bool Pipeline::grain_visit(const Image& in, Image& out, bool& declined, std::string& error) {
    declined = true;
#ifndef __APPLE__
    (void)in; (void)out; (void)error;
    return true;
#else
    const GrainParams& g = params_.film_render.grain;
    GrainPlan G;
    if (in.c != 3 || !grain_plan(G) || (G.wide && std::min(in.w, in.h) < 64)) return true;
    FilmGrain P{};
    P.w = in.w; P.h = in.h; P.fw = in.w;
    if (region_) { const auto at = region_index(in.w); P.fw = at[1]; P.x0 = at[2]; P.y0 = at[3]; }
    P.seed = film_seed_;
    P.amount = float(g.amount);
    P.soft = G.soft ? 1 : 0;
    {
        Vec k;
        const size_t r = G.own > 0.0 ? gaussian_kernel_1d(G.own, 3.0, k) : (k.assign(1, 1.0), 0);
        for (size_t i = 0; i < 3; ++i) P.own[i] = i <= r ? float(k[r + i]) : 0.0f;
    }
    gpu::BufferRef mean, dev;
    const bool split = !G.signal.empty();
    if (!grain_tables(G.lp, G.one_layer, P.span, P.level, mean, dev, error, split ? &G.signal : nullptr)) return false;
    P.levels = uint32_t(kGrainLevels);

    // --- the packs: those whose blur is half-size work, then those a tile holds ----------------------------------
    struct Wide { uint32_t pack; Blur::Component c; };
    std::vector<Wide> wide;
    int R = 0;
    uint32_t pack = 0, lane = 0, with = uint32_t(kPacks);
    const auto put = [&](uint32_t p, uint32_t s, double s1, double s2) {
        const std::vector<double> k = folded(s1, s2);   // under 1.5 both ways: radius 5 (`kTaps`) holds it
        const size_t r = k.size() / 2;
        for (size_t t = 0; t <= r; ++t) P.taps[(p * uint32_t(kTaps) + t) * 4 + s] = float(k[r + t]);
        P.r[p] = std::max(P.r[p], uint32_t(r));
        R = std::max(R, int(r));
    };
    const auto lane_of = [&](uint32_t c, uint32_t table, double carry) {
        const uint32_t q = 4 * pack + lane;
        P.channel[q] = c; P.table[q] = table; P.carry[q] = float(carry); P.on[q] = 1.0f;
    };
    // The picture's own density goes under the blur with its draws (a split signal's table has its part in it), but under
    // Softness, which is the draws' alone: off again there, once a channel.
    bool taken[3] = {!G.soft, !G.soft, !G.soft};
    if (!split) {
        const bool half = G.after >= kWideSigma;
        Wide w{0, {}};
        for (uint32_t c = 0; c < 3; ++c, ++lane) {
            lane_of(c, c, G.soft ? 0.0 : 1.0);
            w.c.weight[c] = 1.0;
            w.c.sigma[c] = std::sqrt(G.after * G.after + G.whole_cloud[c] * G.whole_cloud[c]);
            if (!half) put(0, c, 0.0, G.after);
        }
        if (half) wide.push_back(w);
        pack = 1; lane = 0;
        P.from = half ? 1 : 0;
    }
    int layer = -1;
    for (int c = 0; c < 3 && split; ++c)      // on the signal of sub-layers with no cloud, where a channel has one
        for (int pass = 0; pass < 2 && !taken[c]; ++pass)
            for (GrainPlan::Signal& s : G.signal)
                if (s.c == c && !taken[c] && (pass || s.cloud == 0.0)) { s.carry = -1.0; taken[c] = true; }
    for (size_t i = 0; i < G.signal.size(); ++i) {
        const GrainPlan::Signal& s = G.signal[i];
        if (lane == 4 || (lane && s.layer != layer)) { ++pack; lane = 0; }
        layer = s.layer;
        if (pack >= uint32_t(kPacks)) { error = "grain: more signals than there are packs"; return false; }
        lane_of(s.c, uint32_t(i), s.carry);
        if (s.layer >= 0) {
            if (wide.empty() || wide.back().pack != pack) wide.push_back({pack, {}});
            wide.back().c.weight[s.c] = 1.0;
            wide.back().c.sigma[s.c] = std::sqrt(s.cloud * s.cloud + G.after * G.after);
            P.from = pack + 1;
        } else {
            put(pack, lane, s.cloud, G.after);
        }
        ++lane;
    }
    if (lane) ++pack;
    if (G.micro > 0.0) {
        const double s = std::sqrt(std::log(1.0 + G.micro * G.micro));
        P.micro[0] = float(-0.5 * s * s);
        P.micro[1] = float(s);
        for (int c = 0; c < 3; ++c) P.base[c] = float(g.density_min[c]);
        P.kind[pack] = 1;
        for (uint32_t c = 0; c < 3; ++c) P.channel[4 * pack + c] = c;
        if (G.after >= kWideSigma) with = pack;      // under the one wide blur there is
        else { for (uint32_t c = 0; c < 3; ++c) put(pack, c, G.micro_blur, G.after); ++pack; }
    }
    P.packs = pack;

    const size_t index = (R <= 2 ? 0 : R <= 3 ? 1 : 2) + (split || G.micro > 0.0 ? 3 : 0);
    const auto tile = film_tiles::choose(gpu_, film_tiles::grain[index], error);
    if (!tile.kernel) return error.empty();  // Decline before making any of the wide planes.
    declined = false;
    Blur::HalfSum sum;
    P.cw = (in.w + 1) / 2; P.ch = (in.h + 1) / 2; P.cp = Blur::half_pad();
    P.wide = wide.empty() ? 0 : 1;
    for (const Wide& w : wide) {
        Blur::HalfSum half, one;
        half.w = P.cw; half.h = P.ch; half.pad = P.cp;
        half.plane.w = half.w + 2 * half.pad; half.plane.h = half.h + 2 * half.pad; half.plane.c = 3;
        half.plane.buf = gpu_->alloc(half.plane.bytes(), error);
        if (!half.plane.buf) return false;
        const uint32_t which[3] = {w.pack, with, *std::max_element(w.c.sigma, w.c.sigma + 3) < 3.0 ? 1u : 0u};
        if (!gpu_->dispatch_groups("spk_film_grain_half",
                                   {gpu::Arg::buf(in.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(half.plane.buf), gpu::Arg::buf(mean),
                                    gpu::Arg::buf(dev), gpu::Arg::inline_bytes(which, 3)},
                                   (half.plane.w + 15) / 16, (half.plane.h + 15) / 16, 16, 16, error)) return false;
        std::vector<Blur::Component> none;
        std::vector<Blur::Wide> levels;
        if (*std::max_element(w.c.sigma, w.c.sigma + 3) < 6.0) levels.push_back({1, w.c});
        else Blur::by_reach({w.c}, none, levels);
        if (!blur_.wide_sum(std::move(half), in.w, in.h, levels, one, error)) return false;
        if (sum.plane.buf) {
            const double each[3] = {1.0, 1.0, 1.0};
            Image both;
            if (!blur_.lincomb(sum.plane, one.plane, each, each, both, error)) return false;
            sum.plane = both;
        } else {
            sum = std::move(one);
        }
        if (in.pixels() >= size_t(2000000) && !gpu_->flush(error)) return false;
    }

    if (!out.buf && !alloc_like(in, out, error)) return false;
    const uint32_t T = tile.side;
    return gpu_->dispatch_groups(tile.kernel,
                                 {gpu::Arg::buf(in.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(out.buf), gpu::Arg::buf(mean),
                                  gpu::Arg::buf(dev), gpu::Arg::buf(P.wide ? sum.plane.buf : in.buf)},
                                 (in.w + T - 1) / T, (in.h + T - 1) / T, T, T, error);
#endif
}

}  // namespace spk
