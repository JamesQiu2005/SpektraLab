// film_direct.cpp -- the host half of `shaders/film_direct.metal`: the film side in five passes, and
// when that is what a film is.
//
// Not for a film with something in the middle that needs a plane or the whole frame of its own -- a
// film-edge canvas, a camera lens blur, a highlight boost or headroom -- nor with halation or the
// couplers off, nor for a curve whose axis turns back: those keep the nodes. SPK_FILM_NODES=1 keeps
// them everywhere, for the comparison.
#include <cmath>
#include <cstdlib>
#include <thread>

#include "pipeline.hpp"
#include "timer.hpp"

namespace spk {

namespace {

// `FilmDirect` in film_direct.metal, field for field (every one four bytes).
struct FilmDirect {
    uint32_t w, h, cw, ch, cp;
    uint32_t side, positive, seed, fw, x0, y0;
    uint32_t ox, oy, ow, oh;
    uint32_t levels;
    float gain, tc[9];
    float k0[9], k1[15], w0[3], w1[3];
    float mixA[3], mixB[3];
    float bounceA[3], bounceB[3];
    float spanFilm[7], spanCoupler[7];
    float dmax[3], M[9];
    float grainSpan[7], grainLevel[9], blur[3];
};

// --- `grain_draw.h`'s table -----------------------------------------------------------------------
constexpr int kGrainLevels = 193, kOct = 20, kSub = 32, kHalf = kOct * kSub;

struct Count { double mean, scale; };   // a sub-layer: a Poisson count, times this

// The distribution of the three together, on a grid of a 32nd of its spread: each count's every
// value laid down in turn over what the ones before it made, split between the two nearest cells.
void convolve(const Count l[3], double& x0, double& step, std::vector<double>& f) {
    double var = 0.0;
    for (int i = 0; i < 3; ++i) var += l[i].scale * l[i].scale * l[i].mean;
    step = std::sqrt(var) / 32.0;
    f.assign(1, 1.0);
    x0 = 0.0;
    for (int i = 0; i < 3; ++i) {
        const double m = l[i].mean;
        if (!(m > 0.0)) continue;
        const int k0 = std::max(0, int(std::floor(m - 7.0 * std::sqrt(m) - 3.0)));
        std::vector<double> pmf;
        double p = std::exp(-m + k0 * std::log(m) - std::lgamma(k0 + 1.0));
        for (int k = k0; k <= m || p > 1e-11; ++k) { pmf.push_back(p); p *= m / (k + 1.0); }
        std::vector<double> g(f.size() + size_t(l[i].scale * double(pmf.size() - 1) / step) + 3, 0.0);
        for (size_t k = 0; k < pmf.size(); ++k) {
            const double at = l[i].scale * double(k) / step;
            const size_t j = size_t(at);
            const double hi = pmf[k] * (at - double(j)), lo = pmf[k] - hi;
            double* o = &g[j];
            const double* in = f.data();
            const size_t n = f.size();
            for (size_t q = 0; q < n; ++q) o[q] += lo * in[q];
            for (size_t q = 0; q < n; ++q) o[q + 1] += hi * in[q];
        }
        f.swap(g);
        x0 += l[i].scale * k0;
    }
}

// Its inverse from both ends, less its mean: 2 x (kHalf + 1) values, at p = 2^-(kOct + 1) .. 1/2.
void invert(const std::vector<double>& f, double x0, double step, double mean, float* out) {
    double total = 0.0;
    for (double v : f) total += v;
    const size_t n = f.size();
    const auto p_at = [&](int i) { return std::ldexp(1.0 + double(i % kSub) / kSub, i / kSub - kOct - 1) * total; };
    double c = 0.0;
    for (size_t i = 0, j = 0; i <= size_t(kHalf); ++i) {
        const double p = p_at(int(i));
        while (j < n && c + f[j] < p) c += f[j++];
        const double t = j < n && f[j] > 0.0 ? (p - c) / f[j] : 0.0;
        out[i] = float(x0 + (double(j) - 0.5 + t) * step - mean);
    }
    c = 0.0;
    for (size_t i = 0, j = n; i <= size_t(kHalf); ++i) {
        const double p = p_at(int(i));
        while (j > 0 && c + f[j - 1] < p) c += f[--j];
        const double t = j > 0 && f[j - 1] > 0.0 ? (p - c) / f[j - 1] : 0.0;
        out[size_t(kHalf) + 1 + i] = float(x0 + (double(j) - 0.5 - t) * step - mean);
    }
    // The mean of what is read back, taken out: the table must not lighten a density by its own rounding.
    double sum = 0.0;
    for (int side = 0; side < 2; ++side)
        for (int i = 0; i < kHalf; ++i) {
            const float* v = out + side * (kHalf + 1) + i;
            sum += (p_at(i + 1) - p_at(i)) / total * 0.5 * (double(v[0]) + v[1]);
        }
    for (int i = 0; i < 2 * (kHalf + 1); ++i) out[i] -= float(sum);
}

}  // namespace

bool Pipeline::film_direct_wanted() const {
#ifndef __APPLE__
    return false;
#else
    if (std::getenv("SPK_FILM_NODES") || std::getenv("SPK_BLUR_EXACT") ||
        overscan_wanted() || factory_exposure_.buf || params_.film_render.date_imprint.active ||
        params_.film_render.leak.kind != "off" || params_.film_render.leak.edge > 0.0 || lens_blur_sigma() > 0.0)
        return false;
    const HalationParams& hal = params_.film_render.halation;
    if (!hal.active || hal.boost_ev != 0.0 || !params_.film_render.dir_couplers.active) return false;
    if (hal.back_reflection && hal.headroom_ev > 0.0 && hal.halation_amount > 0.0 && hal.headroom_to_ev > hal.headroom_from_ev) return false;
    if (bw_active_ && params_.io.scan_film && params_.film.info.is_positive()) return false;   // refused by its node
    return true;
#endif
}

// The sub-layer grain's constants, for a pixel this size; and whether they are ones that are drawn
// in one visit -- no dye-cloud blur between the layers, no micro-structure over them.
bool Pipeline::grain_constants(float lp[36], double sigma_particle[3][3], bool& dye_clouds) const {
    const GrainParams& g = params_.film_render.grain;
    const Profile& film = params_.film;
    const size_t k = film.data.n_exposure;
    const double px = pixel_size_um_;
    // dmax per (sub-layer, channel), and the fractions that split the
    // total density between them.
    double dmax_layers[3][3], fractions[3][3], dmin_layers[3][3];
    double dmax_total[3] = {0, 0, 0};
    for (size_t sl = 0; sl < 3; ++sl)
        for (size_t ch = 0; ch < 3; ++ch) {
            dmax_layers[sl][ch] = nanmax(film.data.density_curves_layers.data() + sl * 3 + ch, k, 9);
            dmax_total[ch] += dmax_layers[sl][ch];
        }
    for (size_t sl = 0; sl < 3; ++sl)
        for (size_t ch = 0; ch < 3; ++ch) {
            fractions[sl][ch] = dmax_layers[sl][ch] / dmax_total[ch];
            dmin_layers[sl][ch] = fractions[sl][ch] * g.density_min[ch];
            dmax_layers[sl][ch] += dmin_layers[sl][ch];
        }
    dye_clouds = false;
    for (size_t ch = 0; ch < 3; ++ch)
        for (size_t sl = 0; sl < 3; ++sl) {
            const double area = g.particle_area_um2 * g.particle_scale[ch] * g.particle_scale_layers[sl];
            const double n_particles = px * px * fractions[sl][ch] / area;
            const double od = dmax_layers[sl][ch] / n_particles;
            sigma_particle[sl][ch] = g.blur_dye_clouds_um > 0.0 ? g.blur_dye_clouds_um * std::sqrt(od) : 0.0;
            dye_clouds |= sigma_particle[sl][ch] > 0.4;   // kMinEffectiveBlurSigma
            const size_t col = ch * 3 + sl;
            lp[4 * col + 0] = float(dmin_layers[sl][ch]);
            lp[4 * col + 1] = float(dmax_layers[sl][ch]);
            lp[4 * col + 2] = float(n_particles);
            lp[4 * col + 3] = float(g.uniformity[ch]);
        }
    return true;
}

// `mean` and `dev`, for this film's grain at this pitch: made once (a few ms, on the cores there are)
// and kept by everything it is made of.
bool Pipeline::grain_tables(const float lp[36], int one_layer, float span[7], float level[9], gpu::BufferRef& mean, gpu::BufferRef& dev,
                            std::string& error) {
    constexpr size_t kMean = 4096;
    const size_t k = params_.film.data.n_exposure;
    // The one-layer grain has no layer curves: its densities are the developed curve's.
    const auto floats = [&](const gpu::BufferRef& b) { return static_cast<const float*>(gpu_->contents(b.get())); };
    const float* xa = floats(!one_layer ? baked_.grain_xa : baked_.coupler_curve_y ? baked_.coupler_curve_y : baked_.film_curve_y);
    const float* inv = one_layer ? nullptr : floats(baked_.grain_inv);
    const float* layers = one_layer ? nullptr : floats(baked_.grain_ylay);
    const double sign = !one_layer && params_.film.info.is_positive() ? -1.0 : 1.0;
    // The layers' densities at one density of a channel, as `spk_grain_layers_at` reads them.
    const auto counts = [&](size_t c, double density, Count out[3]) {
        if (one_layer) {
            // `spk_grain_simple`: so many draws of one count, averaged -- one count of their sum.
            const double dmax = lp[4 * c + 1], n = lp[4 * c + 2], u = lp[4 * c + 3];
            const double p = std::min(std::max((density + lp[4 * c]) / dmax, 1e-6), 1.0 - 1e-6), sat = 1.0 - p * u * (1.0 - 1e-6);
            out[0] = {one_layer * n / sat * p, dmax / n * sat / one_layer};
            out[1] = out[2] = {0.0, 0.0};
            return p * dmax;
        }
        const float v = float(sign * density);
        size_t low = 0;
        float t = 0.0f;
        if (v >= xa[(k - 1) * 3 + c]) { low = k - 2; t = 1.0f; }
        else if (v > xa[c]) {
            size_t lo = 0, hi = k;
            while (lo < hi) { const size_t mid = lo + ((hi - lo) >> 1); if (xa[mid * 3 + c] <= v) lo = mid + 1; else hi = mid; }
            low = std::min(std::max(lo, size_t(1)) - 1, k - 2);
            t = (v - xa[low * 3 + c]) * inv[low * 3 + c];
        }
        double sum = 0.0;
        for (size_t l = 0; l < 3; ++l) {
            const size_t col = c * 3 + l;
            const double y0 = layers[low * 9 + col], y1 = layers[(low + 1) * 9 + col];
            const double d = (t == 1.0f ? y1 : y0 + double(t) * (y1 - y0)) + lp[4 * col];
            const double dmax = lp[4 * col + 1], n = lp[4 * col + 2], u = lp[4 * col + 3];
            const double p = std::min(std::max(d / dmax, 1e-6), 1.0 - 1e-6), sat = 1.0 - p * u * (1.0 - 1e-6);
            out[l] = {n / sat * p, dmax / n * sat};
            sum += p * dmax;
        }
        return sum;
    };
    double lo[3], hi[3];
    std::string key = "grain";
    key.append(reinterpret_cast<const char*>(lp), 36 * sizeof(float));
    key.append(reinterpret_cast<const char*>(xa), 3 * k * sizeof(float));
    if (layers) key.append(reinterpret_cast<const char*>(layers), 9 * k * sizeof(float));
    key += (sign < 0 ? "+" : "-") + std::to_string(one_layer);
    span[6] = float(kMean);
    for (size_t c = 0; c < 3; ++c) {
        lo[c] = 1e9; hi[c] = -1e9;
        for (size_t i = 0; i < k; ++i) { lo[c] = std::fmin(lo[c], sign * xa[3 * i + c]); hi[c] = std::fmax(hi[c], sign * xa[3 * i + c]); }
        span[c] = float(lo[c]);
        span[3 + c] = float(kMean / std::fmax(hi[c] - lo[c], 1e-6));
        // Densities evenly by their root, from a little under the clear base: the spread grows as it does.
        const double off = 0.03 - lo[c];
        level[3 * c] = float(off);
        level[3 * c + 1] = float(std::sqrt(0.03));
        level[3 * c + 2] = float((kGrainLevels - 1) / std::fmax(std::sqrt(hi[c] + off) - std::sqrt(0.03), 1e-6));
    }
    mean = cache_->device_table(key);
    dev = cache_->device_table(key + "dev");
    if (mean && dev) return true;
    std::vector<float> m(3 * kMean * 2);
    for (size_t c = 0; c < 3; ++c) {
        Count l[3];
        const double step = (hi[c] - lo[c]) / kMean;
        double a = counts(c, lo[c], l) - lo[c];
        for (size_t i = 0; i < kMean; ++i) {
            const double v = lo[c] + step * double(i + 1), b = counts(c, v, l) - v;
            m[2 * (c * kMean + i)] = float(a - params_.film_render.grain.density_min[c]);
            m[2 * (c * kMean + i) + 1] = float(b - a);
            a = b;
        }
    }
    const size_t row = 2 * (kHalf + 1);
    std::vector<float> d(3 * kGrainLevels * row);
    const auto part = [&](size_t from, size_t by) {
        std::vector<double> f;
        for (size_t n = from; n < 3 * kGrainLevels; n += by) {
            const size_t c = n / kGrainLevels;
            const double root = double(level[3 * c + 1]) + double(n % kGrainLevels) / double(level[3 * c + 2]);
            Count l[3];
            const double centre = counts(c, root * root - double(level[3 * c]), l);
            double x0 = 0.0, step = 0.0;
            convolve(l, x0, step, f);
            invert(f, x0, step, centre, &d[n * row]);
        }
    };
    const size_t cores = std::min<size_t>(std::max(1u, std::thread::hardware_concurrency()), 12);
    std::vector<std::thread> others;
    for (size_t i = 1; i < cores; ++i) others.emplace_back(part, i, cores);
    part(0, cores);
    for (std::thread& t : others) t.join();
    mean = gpu_->upload_persistent(m.data(), m.size() * sizeof(float), error);
    dev = gpu_->upload_persistent(d.data(), d.size() * sizeof(float), error);
    if (!mean || !dev) return false;
    cache_->keep_device_table(key, mean, m.size() * sizeof(float));
    cache_->keep_device_table(key + "dev", dev, d.size() * sizeof(float));
    return true;
}

// `grain_realise`'s draws, by `grain_draw.h`; the base density is off them already. `good` false: not here.
bool Pipeline::grain_draws(const Image& in, const float lp[36], int one_layer, uint32_t seed, Image& out, bool& good, std::string& error) {
    good = false;
#ifndef __APPLE__
    (void)in; (void)lp; (void)one_layer; (void)seed; (void)out; (void)error;
    return true;
#else
    if (std::getenv("SPK_GRAIN_REJECTION")) return true;
    good = true;
    FilmDirect P{};
    gpu::BufferRef mean, dev;
    if (!grain_tables(lp, one_layer, P.grainSpan, P.grainLevel, mean, dev, error)) return false;
    P.w = in.w; P.h = in.h; P.fw = in.w;
    P.levels = kGrainLevels;
    P.seed = seed;
    if (region_) { const auto at = region_index(in.w); P.fw = at[1]; P.x0 = at[2]; P.y0 = at[3]; }
    if (!alloc_like(in, out, error)) return false;
    return gpu_->dispatch_groups("spk_film_grain",
                                 {gpu::Arg::buf(in.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(out.buf), gpu::Arg::buf(mean), gpu::Arg::buf(dev)},
                                 (in.w + 31) / 32, (in.h + 7) / 8, 32, 8, error);
#endif
}

// `scene` is the picture as the film is about to see it: cut, metered, with the scene's own nodes on
// it. `before_grain`: also wanted as a plane (the disk checkpoint). `declined`: nothing was made.
bool Pipeline::film_direct(const Image& scene, Image& out, Image* before_grain, bool& declined, std::string& error) {
    declined = true;
    if (scene.c != 3 || std::min(scene.w, scene.h) < 64) return true;
    FilmDirect P{};
    const auto floats = [&](const gpu::BufferRef& b) { return static_cast<const float*>(gpu_->contents(b.get())); };
    P.w = P.fw = scene.w; P.h = scene.h;
    P.cw = (scene.w + 1) / 2; P.ch = (scene.h + 1) / 2; P.cp = Blur::half_pad();
    P.side = uint32_t(baked_.tc_lut_side);
    P.positive = params_.film.info.is_positive() ? 1 : 0;
    P.gain = float(std::pow(2.0, params_.camera.exposure_compensation_ev));
    for (int i = 0; i < 9; ++i) { P.tc[i] = floats(baked_.tc_b_matrix)[i]; P.M[i] = floats(baked_.coupler_matrix)[i]; }
    for (int c = 0; c < 3; ++c) P.dmax[c] = floats(baked_.coupler_dmax)[c];

    // --- the curves -----------------------------------------------------------------------------
    gpu::BufferRef film, inhibited_curve;
    bool good = true;
    if (!even_curve(baked_.film_curve_x, baked_.film_curve_y, baked_.film_curve_k, P.spanFilm, film, good, error)) return false;
    if (!good) return true;
    if (!ended_curve(baked_.coupler_curve_x, baked_.coupler_curve_y, baked_.film_curve_k, P.spanCoupler, inhibited_curve, good, error)) return false;
    if (!good) return true;

    // --- the grain ------------------------------------------------------------------------------
    const GrainParams& g = params_.film_render.grain;
    const bool any_grain = g.active && g.amount > 0.0;
    gpu::BufferRef gmean = film, gdev = film;
    bool drawn_here = any_grain && g.sublayers_active && g.amount == 1.0 && !before_grain &&
                      !(g.micro_structure[1] * 0.001 / pixel_size_um_ > 0.05) && !(g.softness_um > 0.0 && g.softness_um / pixel_size_um_ > g.blur) &&
                      (!(g.blur > 0.0) || (Blur::is_fir(g.blur) && Blur::fir_radius(g.blur) <= 2)) && !std::getenv("SPK_GRAIN_REJECTION");
    if (drawn_here) {
        double particle[3][3];
        float lp[36];
        bool clouds = false;
        grain_constants(lp, particle, clouds);
        drawn_here = !clouds;
        if (drawn_here && !grain_tables(lp, 0, P.grainSpan, P.grainLevel, gmean, gdev, error)) return false;
        P.seed = film_seed_;
        P.levels = kGrainLevels;
        Vec k;
        const size_t r = g.blur > 0.0 ? gaussian_kernel_1d(g.blur, 3.0, k) : (k.assign(1, 1.0), 0);
        for (size_t i = 0; i < 3; ++i) P.blur[i] = i <= r ? float(k[r + i]) : 0.0f;
    }

    declined = false;
    Timer t(this, "filming.direct");
    // A region develops its picture and what is still to be blurred round it; its exposure and its
    // couplers were made with all the context they reach for.
    P.ow = scene.w; P.oh = scene.h;
    if (region_) {
        const RegionReach r = region_reach();
        const uint32_t m = r.glare + r.finish + r.grain;
        const uint32_t x1 = std::min(region_x_ + scene.w, region_->keep_x + region_->keep_w + m), y1 = std::min(region_y_ + scene.h, region_->keep_y + region_->keep_h + m);
        P.ox = region_->keep_x > region_x_ + m ? region_->keep_x - m - region_x_ : 0;
        P.oy = region_->keep_y > region_y_ + m ? region_->keep_y - m - region_y_ : 0;
        P.ow = x1 - region_x_ - P.ox; P.oh = y1 - region_y_ - P.oy;
        P.fw = region_->frame_w; P.x0 = region_x_ + P.ox; P.y0 = region_y_ + P.oy;
    }
    const size_t half_gx = (P.cw + 2 * P.cp + 15) / 16, half_gy = (P.ch + 2 * P.cp + 15) / 16;
    // What a step let go of can be used again once the GPU is through with it, and at 45 MP that is the
    // peak. Under 8 MP the planes are small and the wait is not: the steps go in one submission.
    const auto settle = [&]() { return scene.pixels() < size_t(2000000) || gpu_->flush(error); };
    const auto half_plane = [&](Blur::HalfSum& s) {
        s.w = P.cw; s.h = P.ch; s.pad = P.cp;
        s.plane.w = P.cw + 2 * P.cp; s.plane.h = P.ch + 2 * P.cp; s.plane.c = 3;
        s.plane.buf = gpu_->alloc(s.plane.bytes(), error);
        return static_cast<bool>(s.plane.buf);
    };

    // --- halation -------------------------------------------------------------------------------
    const HalationParams& hal = params_.film_render.halation;
    const HalationBlurs blurs = halation_blurs();
    Image exposed;
    {
        std::vector<Blur::Component> small;
        std::vector<Blur::Wide> wide;
        Blur::by_reach(blurs.scatter, small, wide);
        bool tile = !wide.empty() && small.size() <= 2;
        float* ks[2] = {P.k0, P.k1};
        float* ws[2] = {P.w0, P.w1};
        P.k0[0] = P.k0[1] = P.k0[2] = P.k1[0] = P.k1[1] = P.k1[2] = 1.0f;
        for (size_t q = 0; tile && q < small.size(); ++q)
            for (int c = 0; c < 3; ++c) {
                Vec k;
                const size_t r = Blur::is_fir(small[q].sigma[c]) ? gaussian_kernel_1d(small[q].sigma[c], 3.0, k) : (k.assign(1, 1.0), 0);
                if (r > (q ? 4u : 2u)) { tile = false; break; }
                for (size_t i = 0; i <= r; ++i) ks[q][3 * i + size_t(c)] = float(k[r + i]);
                ws[q][c] = float(small[q].weight[c]);
            }
        for (int c = 0; c < 3; ++c) { P.mixA[c] = float(1.0 - hal.scatter_amount); P.mixB[c] = float(hal.scatter_amount); }
        Image raw;
        if (!alloc_like(scene, raw, error)) return false;
        if (!gpu_->dispatch("spk_film_expose",
                            {gpu::Arg::buf(scene.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(baked_.tc_lut), gpu::Arg::buf(raw.buf)},
                            scene.pixels(), error)) return false;
        if (tile) {
            Blur::HalfSum half, sum;
            const uint32_t m[6] = {P.w, P.h, 0, P.cw, P.ch, P.cp};
            if (!half_plane(half)) return false;
            if (!gpu_->dispatch_groups("spk_pyr_down",
                                       {gpu::Arg::buf(raw.buf), gpu::Arg::inline_bytes(m, 6), gpu::Arg::buf(half.plane.buf)},
                                       half_gx, half_gy, 16, 16, error)) return false;
            if (!blur_.wide_sum(std::move(half), P.w, P.h, wide, sum, error)) return false;
            if (!alloc_like(scene, exposed, error)) return false;
            if (!gpu_->dispatch_groups("spk_film_scatter",
                                       {gpu::Arg::buf(raw.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(exposed.buf),
                                        gpu::Arg::buf(sum.plane.buf)},
                                       (P.w + 23) / 24, (P.h + 23) / 24, 24, 24, error)) return false;
        } else {
            // A pixel this size, or this film, has the scatter another way.
            exposed = raw;
            if (!blurs.scatter.empty()) {
                Blur::Mix mix;
                mix.x = &exposed;
                for (int c = 0; c < 3; ++c) { mix.a[c] = 1.0 - hal.scatter_amount; mix.b[c] = hal.scatter_amount; }
                Image mixed;
                if (!blur_.mixture(exposed, blurs.scatter, mixed, error, 3.0, &mix)) return false;
                exposed = mixed;
            }
        }
        if (!settle()) return false;
    }
    Blur::HalfSum bounces;
    if (!blurs.bounces.empty()) {
        double a[3], b[3];
        for (int c = 0; c < 3; ++c) {
            const double total = double(float(hal.halation_strength[c]) * float(hal.halation_amount));
            a[c] = hal.halation_renormalize ? 1.0 / (1.0 + total) : 1.0;
            b[c] = hal.halation_renormalize ? total / (1.0 + total) : total;
            P.bounceA[c] = float(a[c]);
            P.bounceB[c] = float(b[c]);
        }
        // A channel the bounces give nothing is a channel they need not blur.
        std::vector<Blur::Component> comps = blurs.bounces;
        for (Blur::Component& comp : comps) for (int c = 0; c < 3; ++c) if (b[c] == 0.0) comp.weight[c] = 0.0;
        std::vector<Blur::Component> small;
        std::vector<Blur::Wide> wide;
        Blur::by_reach(comps, small, wide);
        if (small.empty() && !wide.empty()) {
            Blur::HalfSum half;
            if (!half_plane(half)) return false;
            const uint32_t m[6] = {P.w, P.h, 0, P.cw, P.ch, P.cp};
            if (!gpu_->dispatch_groups("spk_pyr_down",
                                       {gpu::Arg::buf(exposed.buf), gpu::Arg::inline_bytes(m, 6), gpu::Arg::buf(half.plane.buf)},
                                       half_gx, half_gy, 16, 16, error)) return false;
            if (!blur_.wide_sum(std::move(half), P.w, P.h, wide, bounces, error)) return false;
        } else {
            Blur::Mix mix;
            mix.x = &exposed;
            for (int c = 0; c < 3; ++c) { mix.a[c] = a[c]; mix.b[c] = b[c]; }
            Image mixed;
            if (!blur_.mixture(exposed, blurs.bounces, mixed, error, 3.0, &mix)) return false;
            exposed = mixed;
        }
        if (!settle()) return false;
    }
    const bool lazy = static_cast<bool>(bounces.plane.buf);
    const gpu::BufferRef& bounce_buf = lazy ? bounces.plane.buf : exposed.buf;

    // --- the couplers ---------------------------------------------------------------------------
    Blur::HalfSum inhibited;
    Image inhibited_full;
    {
        const std::vector<Blur::Component> diffusion = dir_coupler_diffusion();
        std::vector<Blur::Component> small;
        std::vector<Blur::Wide> wide;
        Blur::by_reach(diffusion, small, wide);
        if (small.empty() && !wide.empty()) {
            Blur::HalfSum half;
            if (!half_plane(half)) return false;
            if (!gpu_->dispatch_groups(lazy ? "spk_film_inhibit_b" : "spk_film_inhibit_p",
                                       {gpu::Arg::buf(exposed.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(film), gpu::Arg::buf(half.plane.buf),
                                        gpu::Arg::buf(bounce_buf)},
                                       half_gx, half_gy, 16, 16, error)) return false;
            if (!blur_.wide_sum(std::move(half), P.w, P.h, wide, inhibited, error)) return false;
        } else {
            if (!alloc_like(exposed, inhibited_full, error)) return false;
            if (!gpu_->dispatch_groups(lazy ? "spk_film_inhibit_full_b" : "spk_film_inhibit_full_p",
                                       {gpu::Arg::buf(exposed.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(film), gpu::Arg::buf(inhibited_full.buf),
                                        gpu::Arg::buf(bounce_buf)},
                                       (P.w + 31) / 32, (P.h + 7) / 8, 32, 8, error)) return false;
            if (!diffusion.empty()) {
                Image diffused;
                if (!blur_.mixture(inhibited_full, diffusion, diffused, error)) return false;
                inhibited_full = diffused;
            }
        }
        if (!settle()) return false;
    }

    // --- the negative ---------------------------------------------------------------------------
    const bool half_couplers = static_cast<bool>(inhibited.plane.buf);
    const bool blur_after = drawn_here && P.blur[0] != 1.0f;
    const auto negative_plane = [&](Image& p, bool last) {
        p.h = P.oh; p.w = P.ow; p.c = 3;
        if (last && take_negative_plane_ && !region_) p.buf = take_negative_plane_(p.bytes());
        negative_in_place_ = last && static_cast<bool>(p.buf);
        if (!p.buf) p.buf = gpu_->alloc(p.bytes(), error);
        return static_cast<bool>(p.buf);
    };
    const std::string kernel = std::string("spk_film_develop_") + (lazy ? "b" : "") + (half_couplers ? "c" : "") + (drawn_here ? "g" : "");
    Image developed;
    if (!negative_plane(developed, !blur_after && !(any_grain && !drawn_here))) return false;
    if (!gpu_->dispatch_groups(kernel.c_str(),
                               {gpu::Arg::buf(exposed.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(inhibited_curve),
                                gpu::Arg::buf(developed.buf), gpu::Arg::buf(bounce_buf),
                                gpu::Arg::buf(half_couplers ? inhibited.plane.buf : inhibited_full.buf),
                                gpu::Arg::buf(gmean), gpu::Arg::buf(gdev)},
                               (P.ow + 31) / 32, (P.oh + 7) / 8, 32, 8, error)) return false;
    if (region_) { region_x_ = P.x0; region_y_ = P.y0; }
    exposed = Image{};
    bounces = Blur::HalfSum{};
    inhibited = Blur::HalfSum{};
    inhibited_full = Image{};
    if (blur_after) {
        if (!negative_plane(out, true)) return false;
        if (!gpu_->dispatch_groups("spk_film_grain_blur",
                                   {gpu::Arg::buf(developed.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(out.buf)},
                                   (P.ow + 31) / 32, (P.oh + 7) / 8, 32, 8, error)) return false;
    } else if (any_grain && !drawn_here) {
        if (before_grain) *before_grain = developed;
        if (!settle()) return false;
        if (!node_grain(developed, out, error)) return false;
    } else {
        if (before_grain) *before_grain = developed;
        out = developed;
    }
    return gpu_->flush(error);
}

}  // namespace spk
