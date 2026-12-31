// film_direct.cpp -- the host half of `shaders/film_direct.metal`: the film side in five passes, and
// when that is what a film is.
//
// Light laid on the film round the picture or over it -- a film-edge canvas, a leak, a date -- goes on the
// exposure before the scatter, and from there the canvas is the frame (`overscan_canvas`, overscan.cpp).
// What else the passes do not hold themselves goes round them, in `film_variants.cpp`: the highlight boost
// and headroom, the camera's lens blur, a steep or turned coupler curve, every grain but the plain one.
// SPK_FILM_NODES=1 keeps the nodes everywhere, for the comparison.
//
// The exposure with its halation is kept from one render to the next where a slider past it is what
// moves (`exposed_key_`): a 1:1 region of 45 MP is then 5 ms of film for 20.
#include <cmath>
#include <cstdlib>
#include <cstring>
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
    float late;
    uint32_t sx, sy, sw, sh;
    uint32_t reach;
    float k2[30], w2[3];
    uint32_t quarter, loose;
    float amount;
    float meter;
};

// #224: one M2/macOS 14 pipeline allowed fewer than the 576 threads of
// the original tile. T controls both the shader's shared-memory strides and
// the dispatch grid, so the kernel and side must always change together.
struct ScatterTile { const char* kernel; uint32_t side; };
struct ScatterPair { ScatterTile large, compact; };
constexpr ScatterPair scatter_kernels[] = {
    {{"spk_film_scatter_3p", 24}, {"spk_film_scatter_3p_16", 16}},
    {{"spk_film_scatter_4p", 24}, {"spk_film_scatter_4p_16", 16}},
    {{"spk_film_scatter_8p", 24}, {"spk_film_scatter_8p_16", 16}},
    {{"spk_film_scatter_9p", 22}, {"spk_film_scatter_9p_16", 16}},
};

// Metal caches the compiled pipelines on this engine's device. Ask those
// same objects at dispatch too: a CLI render need never have warmed up.
ScatterTile scatter_tile(gpu::Gpu* gpu, const ScatterPair& pair, std::string& error) {
    for (const auto& candidate : {pair.large, pair.compact}) {
        size_t limit = gpu->max_group_threads(candidate.kernel, error);
        if (!limit) return {};
        // Exercise admission even on a device that accepts the larger tile.
        if (std::getenv("SPK_FILM_SMALL_TILES")) limit = std::min<size_t>(limit, 256);
        if (candidate.side * candidate.side <= limit) return candidate;
    }
    return {};  // Neither fits. Use the existing untiled blur before planning the bounces.
}

// --- `grain_draw.h`'s table -----------------------------------------------------------------------
constexpr int kOct = 20, kSub = 32, kHalf = kOct * kSub;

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
            o[0] += lo * in[0];
            for (size_t q = 1; q < n; ++q) o[q] += lo * in[q] + hi * in[q - 1];
            o[n] += hi * in[n - 1];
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

// To the nearest half; below its smallest normal, zero: a deviation of 6e-5 of density is no grain.
uint16_t to_half(float v) {
    uint32_t b;
    std::memcpy(&b, &v, 4);
    const uint32_t sign = (b >> 16) & 0x8000u;
    const int e = int((b >> 23) & 255u) - 112;
    if (e <= 0) return uint16_t(sign);
    if (e >= 31) return uint16_t(sign | 0x7BFFu);
    const uint32_t h = (uint32_t(e) << 10 | ((b >> 13) & 0x3FFu)) + ((b >> 12) & 1u);
    return uint16_t(sign | std::min(h, 0x7BFFu));
}

}  // namespace

void Pipeline::warm_film_scatter() const {
    if (!film_direct_wanted()) return;
    for (const auto& pair : scatter_kernels) {
        std::string ignored;  // As for the seed render, retry on demand if warm-up fails.
        (void)scatter_tile(gpu_, pair, ignored);
    }
}

bool Pipeline::film_direct_wanted() const {
#ifndef __APPLE__
    return false;
#else
    if (std::getenv("SPK_FILM_NODES") || std::getenv("SPK_BLUR_EXACT")) return false;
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
                            std::string& error, const std::vector<GrainPlan::Signal>* signals) {
    constexpr size_t kMean = 4096;
    const size_t k = params_.film.data.n_exposure;
    // The one-layer grain has no layer curves: its densities are the developed curve's.
    const auto floats = [&](const gpu::BufferRef& b) { return static_cast<const float*>(gpu_->contents(b.get())); };
    const float* xa = floats(!one_layer ? baked_.grain_xa : baked_.coupler_curve_y ? baked_.coupler_curve_y : baked_.film_curve_y);
    const float* inv = one_layer ? nullptr : floats(baked_.grain_inv);
    const float* layers = one_layer ? nullptr : floats(baked_.grain_ylay);
    const double sign = !one_layer && params_.film.info.is_positive() ? -1.0 : 1.0;
    // The layers' densities at one density of a channel, as `spk_grain_layers_at` reads them.
    const auto counts = [&](size_t c, double density, Count out[3], uint8_t mask) {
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
            if (!(mask >> l & 1)) { out[l] = {0.0, 0.0}; continue; }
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
    if (signals) for (const GrainPlan::Signal& s : *signals) { key += char('0' + s.c); key += char('0' + s.mask); }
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
    const size_t tables = signals ? signals->size() : 3;
    const auto mask_of = [&](size_t n) { return signals ? (*signals)[n].mask : uint8_t(7); };
    const auto channel_of = [&](size_t n) { return signals ? size_t((*signals)[n].c) : n; };
    std::vector<float> m(tables * kMean * 2);
    for (size_t n = 0; n < tables; ++n) {
        const size_t c = channel_of(n);
        Count l[3];
        // What the grain leaves of the base's density is off it: all of it, or these layers' part.
        double base = params_.film_render.grain.density_min[c];
        if (signals) { base = 0.0; for (size_t s = 0; s < 3; ++s) if (mask_of(n) >> s & 1) base += lp[4 * (3 * c + s)]; }
        const double less = signals ? 0.0 : 1.0, step = (hi[c] - lo[c]) / kMean;
        double a = counts(c, lo[c], l, mask_of(n)) - less * lo[c];
        for (size_t i = 0; i < kMean; ++i) {
            const double v = lo[c] + step * double(i + 1), b = counts(c, v, l, mask_of(n)) - less * v;
            m[2 * (n * kMean + i)] = float(a - base);
            m[2 * (n * kMean + i) + 1] = float(b - a);
            a = b;
        }
    }
    const size_t row = 2 * (kHalf + 1);
    std::vector<float> d(tables * kGrainLevels * row);
    const auto part = [&](size_t from, size_t by) {
        std::vector<double> f;
        for (size_t n = from; n < tables * kGrainLevels; n += by) {
            const size_t q = n / kGrainLevels, c = channel_of(q);
            const double root = double(level[3 * c + 1]) + double(n % kGrainLevels) / double(level[3 * c + 2]);
            Count l[3];
            const double centre = counts(c, root * root - double(level[3 * c]), l, mask_of(q));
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
    // As they are read: a step's own value and the next's, at this level and at the next.
    std::vector<uint16_t> four(tables * size_t((kGrainLevels - 1) * 2 * kHalf * 4));
    for (size_t c = 0, o = 0; c < tables; ++c)
        for (size_t l = 0; l + 1 < size_t(kGrainLevels); ++l)
            for (size_t side = 0; side < 2; ++side)
                for (size_t i = 0; i < size_t(kHalf); ++i, o += 4) {
                    const float* a = &d[(c * kGrainLevels + l) * row + side * size_t(kHalf + 1) + i];
                    four[o] = to_half(a[0]); four[o + 1] = to_half(a[1]);
                    four[o + 2] = to_half(a[row]); four[o + 3] = to_half(a[row + 1]);
                }
    dev = gpu_->upload_persistent(four.data(), four.size() * sizeof(uint16_t), error);
    if (!mean || !dev) return false;
    cache_->keep_device_table(key, mean, m.size() * sizeof(float));
    cache_->keep_device_table(key + "dev", dev, four.size() * sizeof(uint16_t));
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
bool Pipeline::film_direct(const Image& picture, Image& out, Image* before_grain, bool& declined, std::string& error) {
    declined = true;
    Image scene = picture;   // the frame the passes develop: the picture, or the canvas it is laid on
    if (scene.c != 3 || std::min(scene.w, scene.h) < 64) return true;
    FilmDirect P{};
    const auto floats = [&](const gpu::BufferRef& b) { return static_cast<const float*>(gpu_->contents(b.get())); };
    P.w = P.fw = scene.w; P.h = scene.h;
    P.cw = (scene.w + 1) / 2; P.ch = (scene.h + 1) / 2; P.cp = Blur::half_pad();
    P.side = uint32_t(baked_.tc_lut_side);
    P.positive = params_.film.info.is_positive() ? 1 : 0;
    // The exposure's gain is given after the halation, which is linear: the plane that leaves is then every exposure's
    // (`exposed_key_`). Not where something on the way is not in proportion to it (`light_reads_exposure`).
    const float gain = float(std::pow(2.0, params_.camera.exposure_compensation_ev));
    P.gain = light_reads_exposure() ? gain : 1.0f;
    P.meter = meter_gain_;
    P.late = light_reads_exposure() ? 1.0f : gain;
    for (int i = 0; i < 9; ++i) P.tc[i] = floats(baked_.tc_b_matrix)[i];
    const bool couplers = params_.film_render.dir_couplers.active;   // off, their constants were not made
    if (couplers) {
        for (int i = 0; i < 9; ++i) P.M[i] = floats(baked_.coupler_matrix)[i];
        for (int c = 0; c < 3; ++c) P.dmax[c] = floats(baked_.coupler_dmax)[c];
    }

    // --- the curves -----------------------------------------------------------------------------
    gpu::BufferRef film, inhibited_curve;
    bool good = true;
    if (couplers && !even_curve(baked_.film_curve_x, baked_.film_curve_y, baked_.film_curve_k, P.spanFilm, film, good, error)) return false;
    if (!good) return true;
    // The develop pass's curve: the couplers', or with none the film's own.
    const gpu::BufferRef& dev_x = couplers ? baked_.coupler_curve_x : baked_.film_curve_x;
    const gpu::BufferRef& dev_inv = couplers ? baked_.coupler_curve_inv : baked_.film_curve_inv;
    const gpu::BufferRef& dev_y = couplers ? baked_.coupler_curve_y : baked_.film_curve_y;
    char curve = 'e';   // the three even grids; 'k' cells with a knot in them; 's' the node's search
    // The grids' bar is a third of a print curve's: at 1e-4 Ektachrome P1600 was 8 codes from its nodes, the worst of 116
    // films, and at this the worst is 2.
    if (!knotted_curve(dev_x, dev_y, baked_.film_curve_k, P.spanCoupler, inhibited_curve, good, error, true)) return false;
    if (good) curve = 'k';
    else if (!ended_curve(dev_x, dev_y, baked_.film_curve_k, P.spanCoupler, inhibited_curve, good, error, 3e-5)) return false;
    if (!good) {
        curve = 'k';
        if (!knotted_curve(dev_x, dev_y, baked_.film_curve_k, P.spanCoupler, inhibited_curve, good, error)) return false;
        if (!good) { curve = 's'; inhibited_curve = dev_y; }
    }
    // Past the end of the app's ruler, half as many couplers again, such a curve is so nearly upright that the last bit of its
    // axis is more than 8 codes, the node's own search on this pass's planes included (18 at 4x on Ektachrome E100G, 52
    // of 116 films past the bar; and on 10.5 mm of Portra 400, 527 at 1.8x and 42,170 at 2x): those stay on the nodes.
    if (curve != 'e' && couplers && params_.film_render.dir_couplers.amount > 1.5) return true;
    const bool plain = couplers && curve != 's';
    if (!film) film = inhibited_curve;

    // --- the grain ------------------------------------------------------------------------------
    const GrainParams& g = params_.film_render.grain;
    const bool any_grain = g.active && g.amount > 0.0;
    gpu::BufferRef gmean = film, gdev = film;
    GrainPlan grain;
    const bool planned = any_grain && grain_plan(grain), wide_grain = planned && grain.wide;
    // The plain grain -- each channel's particles one draw, under the grain's own blur, at any amount, in three sub-layers
    // or one -- is drawn where the density is made. The rest is `grain_visit`'s.
    const bool drawn_here = plain && planned && !before_grain && grain.signal.empty() && !grain.soft && !grain.wide && !(grain.micro > 0.0);
    if (drawn_here) {
        if (!grain_tables(grain.lp, grain.one_layer, P.grainSpan, P.grainLevel, gmean, gdev, error)) return false;
        P.seed = film_seed_;
        P.levels = kGrainLevels;
        P.amount = float(g.amount);
        Vec k;
        const size_t r = grain.after > 0.0 ? gaussian_kernel_1d(grain.after, 3.0, k) : (k.assign(1, 1.0), 0);
        for (size_t i = 0; i < 3; ++i) P.blur[i] = i <= r ? float(k[r + i]) : 0.0f;
    }

    declined = false;
    Timer t(this, "filming.direct");
    // Light on the film that is not the scene's makes the frame the canvas, from the exposure on.
    const HalationParams& hal = params_.film_render.halation;
    const bool lift = hal.boost_ev != 0.0 || headroom_wanted(), light_on = overscan_light_wanted();
    const uint32_t picture_w = scene.w, picture_h = scene.h;
    if (light_on) {
        if (!overscan_place(scene, error)) return false;
        P.w = P.fw = scene.w; P.h = scene.h;
        P.cw = (scene.w + 1) / 2; P.ch = (scene.h + 1) / 2;
    }
    P.sw = scene.w; P.sh = scene.h;
    // A region develops its picture and what is still to be blurred round it; its exposure and its
    // couplers were made with all the context they reach for.
    P.ow = scene.w; P.oh = scene.h;
    uint32_t couplers_reach = 0;
    if (region_) {
        const RegionReach r = region_reach();
        // Where the grain is not the plain one a density a millionth away can be 25 codes, or a node's own Poisson
        // draws another count: a tenth of what `region_reach` leaves out (240 codes at one pixel in 670,000 without).
        // (The plain grain could do with less, but whether it is that is the coupler curve's to say, which goes from one
        // table to the other along the couplers' slider: its kept plane went with it, 6 ms and then 23.)
        couplers_reach = !any_grain ? r.couplers
                                    : Blur::reach(dir_coupler_diffusion(), 8.0 * std::max(params_.film_render.dir_couplers.amount, 1.0), 1e-6);
        // The grain drawn here is blurred from the frame round it; `grain_visit`'s is given what it reaches.
        const uint32_t m = r.glare + r.finish + (any_grain && !drawn_here ? r.grain : 0);
        const uint32_t x1 = std::min(region_x_ + scene.w, region_->keep_x + region_->keep_w + m), y1 = std::min(region_y_ + scene.h, region_->keep_y + region_->keep_h + m);
        P.ox = region_->keep_x > region_x_ + m ? region_->keep_x - m - region_x_ : 0;
        P.oy = region_->keep_y > region_y_ + m ? region_->keep_y - m - region_y_ : 0;
        if (wide_grain) { P.ox = P.ox / Blur::kGrid * Blur::kGrid; P.oy = P.oy / Blur::kGrid * Blur::kGrid; }   // half-size work to come
        P.ow = x1 - region_x_ - P.ox; P.oh = y1 - region_y_ - P.oy;
        P.fw = region_->frame_w; P.x0 = region_x_ + P.ox; P.y0 = region_y_ + P.oy;
    }
    size_t half_gx = (P.cw + 2 * P.cp + 15) / 16, half_gy = (P.ch + 2 * P.cp + 15) / 16;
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
    const HalationBlurs blurs = halation_blurs();
    // A channel the bounces give nothing is a channel they need not blur.
    std::vector<Blur::Component> bounced = blurs.bounces;
    double a[3] = {1, 1, 1}, b[3] = {0, 0, 0};
    for (int c = 0; c < 3 && !bounced.empty(); ++c) {
        const double total = double(float(hal.halation_strength[c]) * float(hal.halation_amount));
        a[c] = hal.halation_renormalize ? 1.0 / (1.0 + total) : 1.0;
        b[c] = hal.halation_renormalize ? total / (1.0 + total) : total;
        P.bounceA[c] = float(a[c]);
        P.bounceB[c] = float(b[c]);
        for (Blur::Component& comp : bounced) if (b[c] == 0.0) comp.weight[c] = 0.0;
    }
    bool one_sum = false;
    Image exposed;
    Blur::HalfSum bounces;
    std::string kept_key;
    SetupCache::Exposed kept;
    // The edge print's light goes on last, a patch at a time, on three floats.
    bool lettered = false;
    std::vector<Imprint> ink;
    // A region's is the picture on the screen; a whole frame's only a preview's, not a photograph's own size.
    const size_t most_kept = region_ ? SetupCache::kMaxExposedBytes : SetupCache::kMaxExposedBytes / 2;
    bool held = false, in_place = false;
    {
        std::vector<Blur::Component> small;
        std::vector<Blur::Wide> wide;
        Blur::by_reach(blurs.scatter, small, wide);
        bool tile = !wide.empty() && small.size() <= 3;
        size_t reach = 0;
        double var[3][3] = {}, fourth[3][3] = {};   // the small kernels' own moments, cut at three sigma: 3 % under sigma squared
        float* ks[3] = {P.k0, P.k1, P.k2};
        float* ws[3] = {P.w0, P.w1, P.w2};
        const size_t most[3] = {2, 4, 9};
        for (int c = 0; c < 3; ++c) P.k0[c] = P.k1[c] = P.k2[c] = 1.0f;
        for (size_t q = 0; tile && q < small.size(); ++q)
            for (int c = 0; c < 3; ++c) {
                Vec k;
                const size_t r = Blur::is_fir(small[q].sigma[c]) ? gaussian_kernel_1d(small[q].sigma[c], 3.0, k) : (k.assign(1, 1.0), 0);
                if (r > most[q]) { tile = false; break; }
                reach = std::max(reach, r);
                for (size_t i = 1; i <= r; ++i) {
                    var[q][c] += 2.0 * double(i * i) * k[r + i];
                    fourth[q][c] += 2.0 * double(i * i * i * i) * k[r + i];
                }
                for (size_t i = 0; i <= r; ++i) ks[q][3 * i + size_t(c)] = float(k[r + i]);
                ws[q][c] = float(small[q].weight[c]);
            }
        P.reach = uint32_t(reach);
        // The kernel by its radius and how many it takes; a wider apron leaves room for a smaller tile.
        ScatterTile scatter{};
        if (tile) {
            const size_t index = small.size() < 3 ? (reach < 4 ? 0 : 1) : (reach < 9 ? 2 : 3);
            scatter = scatter_tile(gpu_, scatter_kernels[index], error);
            if (!scatter.kernel && !error.empty()) return false;
            tile = scatter.kernel != nullptr;
        }
        for (int c = 0; c < 3; ++c) { P.mixA[c] = float(1.0 - hal.scatter_amount); P.mixB[c] = float(hal.scatter_amount); }
        // **The bounces of the scattered light, without the scattered plane.** Both of halation's steps are
        // blurs, so the scattered light's quarter-size plane, all a bounce needs, is a sum of what is at
        // half size already: the raw exposure's plane and the wide scatter's (`Blur::wide_again`). The
        // small Gaussians, a pixel or three against a bounce's fifteen, are given at half size by their
        // moments: folded into the bounce's own kernel as one Gaussian they were 4e-6 of the light off, which
        // Crystal Archive and Endura Premier, whose darks the last step turns a hundredfold, showed as 94.
        // The bounces are then part of the same half-size sum, and what is written here is the exposure with all its
        // halation: reading the scattered plane back to halve it was 3 ms at 45 MP, and sixteen reads a pixel in each of
        // the two passes after were 5.
        std::vector<Blur::Wide> bounced_wide;
        {
            std::vector<Blur::Component> narrow;
            Blur::by_reach(bounced, narrow, bounced_wide);
            one_sum = tile && narrow.empty() && !bounced_wide.empty();
            // A bounce of a few pixels sees more of the small kernels than their moments (a film without its
            // anti-halation layer, with one of 4: 22 codes of 65,535 at the worst pixel for 5).
            for (const Blur::Wide& s : bounced_wide)
                for (int c = 0; c < 3; ++c) if (s.c.weight[c] != 0.0 && s.c.sigma[c] < 8.0) one_sum = false;
        }
        // What the scattered light's halves are made with (`spk_pyr_two`), and the wide sum's own quarter: that sum is
        // stored as what its doubling makes the blur, so it is owed that and a halving, a variance of 3.974 px and a fourth
        // moment of 44.4; what is at quarter size, the same twice over, 19.87 and 1,135.
        float taps[24] = {}, late[12] = {};
        bool fine_bounce = false;            // one of them on the half-size grid: the wide sum is wanted there, whole
        for (int c = 0; c < 3; ++c) {
            // Of x: all of it, its x^2, x^4 and x^2 y^2, in cells of two pixels.
            double all = 1.0 - hal.scatter_amount, x2 = 0.0, x4 = 0.0, x2y2 = 0.0, k13[4];
            for (size_t q = 0; q < small.size() && q < 3; ++q) {
                const double w = hal.scatter_amount * small[q].weight[c], v = var[q][c] / 4.0;
                all += w; x2 += w * v; x4 += w * fourth[q][c] / 16.0; x2y2 += w * v * v;
            }
            Blur::thirteen(all, x2, x4, x2y2, k13);
            for (int i = 0; i < 4; ++i) taps[3 * i + c] = float(a[c] * k13[i]);
            Blur::thirteen(1.0, 3.974 / 4.0, 44.4 / 16.0, 3.974 * 3.974 / 16.0, k13);
            for (int i = 0; i < 4; ++i) taps[3 * (4 + i) + c] = float(a[c] * hal.scatter_amount * k13[i]);
            double k[3];
            Blur::five(19.87 / 16.0, 1134.7 / 256.0, k);
            late[c] = float(a[c] * hal.scatter_amount);
            for (int i = 0; i < 3; ++i) late[3 * (i + 1) + c] = float(k[i]);
            for (Blur::Wide& s : bounced_wide) {
                fine_bounce |= s.level == 1;
                s.c.weight[c] *= b[c] / std::max(a[c] * a[c] * hal.scatter_amount, 1e-9);
            }
        }
        if (one_sum) for (int c = 0; c < 3; ++c) { P.mixA[c] *= float(a[c]); P.mixB[c] *= float(a[c]); }
        // Past the halation a region needs its picture and what the couplers reach for, not what the
        // bounces did. Its corner stays on the coarse grids' cells, and its size on the grid's steps, so
        // that a slider which moves the reach a little asks for the same plane.
        if (region_ && one_sum) {
            const uint32_t m = (couplers_reach + Blur::kGrid - 1) / Blur::kGrid * Blur::kGrid;
            P.sx = P.ox > m ? (P.ox - m) / Blur::kGrid * Blur::kGrid : 0;
            P.sy = P.oy > m ? (P.oy - m) / Blur::kGrid * Blur::kGrid : 0;
            P.sw = std::min(P.w, P.ox + P.ow + m) - P.sx;
            P.sh = std::min(P.h, P.oy + P.oh + m) - P.sy;
        }
        exposed.w = P.sw; exposed.h = P.sh; exposed.c = 3;
        if (!exposed_key_.empty()) {
            const uint32_t at[6] = {P.w, P.h, P.sx, P.sy, P.sw, P.sh};
            kept_key = exposed_key_;
            for (uint32_t v : at) kept_key += "," + std::to_string(v);
            kept = cache_->exposed(kept_key);
            exposed.buf = kept.plane;
            if (kept.bounces) {
                bounces.w = P.cw; bounces.h = P.ch; bounces.pad = P.cp;
                bounces.plane.w = P.cw + 2 * P.cp; bounces.plane.h = P.ch + 2 * P.cp; bounces.plane.c = 3;
                bounces.plane.buf = kept.bounces;
            }
        }
        held = static_cast<bool>(exposed.buf);
        // Keep the same precision as the whole frame. Packing a wide region
        // before a print edit changed the 1:1 crop by up to 4848 of 65535
        // in perf_check's parts case. Let oversized exposures miss the cache.
        Image raw;
        // --- the exposure, and the light on the film that is not the scene's ----------------------------
        // The nodes' order: the highlights' lift by the picture's own maximum, the canvas and its light, the camera's
        // lens. Those three work on three floats a pixel, throughout.
        if (!held) {
            P.loose = 1;
            raw.w = picture_w; raw.h = picture_h; raw.c = 3;
            raw.buf = gpu_->alloc(raw.pixels() * 12, error);
            if (!raw.buf) return false;
            FilmDirect own = P;                              // over the picture, whatever it is laid on
            own.w = picture_w; own.h = picture_h;
            if (lift) {
                const size_t gx = (picture_w + 31) / 32, gy = (picture_h + 7) / 8;
                const gpu::BufferRef most = gpu_->alloc(gx * gy * sizeof(float), error);
                if (!most || !gpu_->dispatch_groups("spk_film_expose_max",
                                                    {gpu::Arg::buf(picture.buf), gpu::Arg::inline_bytes(&own, 1), gpu::Arg::buf(baked_.tc_lut),
                                                     gpu::Arg::buf(raw.buf), gpu::Arg::buf(most)}, gx, gy, 32, 8, error) ||
                    !film_lift(raw, most, gx * gy, error)) return false;
            } else if (!gpu_->dispatch("spk_film_expose_p",
                                       {gpu::Arg::buf(picture.buf), gpu::Arg::inline_bytes(&own, 1), gpu::Arg::buf(baked_.tc_lut), gpu::Arg::buf(raw.buf)},
                                       raw.pixels(), error)) return false;
            if (light_on) {
                Image canvas;
                if (!overscan_canvas(raw, canvas, true, error) || !overscan_imprints(true, ink, error)) return false;
                for (const Imprint& m : ink) if (!m.factory && !lay_ink(m, canvas, region_ ? region_x_ : 0, region_ ? region_y_ : 0, error)) return false;
                for (const Imprint& m : ink) lettered |= m.factory;
                raw = canvas;
            }
            if (lens_blur_sigma() > 0.0) {
                Image blurred;
                if (!lens_blurred(raw, blurred, error)) return false;
                raw = blurred;
                if (!settle()) return false;
            }
        }
        if (held) {
            // What a slider past the halation did not change: the couplers', the grain's, mostly the exposure's.
        } else if (tile) {
            Blur::HalfSum half, sum;
            if (!half_plane(half)) return false;
            if (!gpu_->dispatch_groups("spk_film_halve",
                                       {gpu::Arg::buf(raw.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(half.plane.buf)},
                                       half_gx, half_gy, 16, 16, error)) return false;
            Blur::HalfSum light = one_sum ? half : Blur::HalfSum{};
            if (!blur_.wide_sum(std::move(half), P.w, P.h, wide, sum, error, 1, !(one_sum && fine_bounce))) return false;
            if (one_sum) {
                const size_t cells = 2 * size_t(P.cw + P.ch + 4 * P.cp);
                gpu::BufferRef rim = gpu_->alloc(cells * 12, error);
                if (!rim || !gpu_->dispatch("spk_film_rim",
                                            {gpu::Arg::buf(raw.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(rim), gpu::Arg::buf(sum.plane.buf)},
                                            cells, error) ||
                    !blur_.wide_again(std::move(light), sum, rim, taps, late, P.w, P.h, bounced_wide, error)) return false;
            }
            // A plane that is going to be kept is written where it is kept.
            const size_t bytes = exposed.pixels() * 12;
            P.quarter = sum.quarter.buf ? 1 : 0;
            in_place = (one_sum || bounced.empty()) && !lettered && keep_exposed_ && !kept_key.empty() && bytes <= most_kept;
            if (in_place) cache_->release_exposed();
            exposed.buf = in_place ? gpu_->alloc_persistent(bytes, error) : gpu_->alloc(bytes, error);
            if (!exposed.buf) return false;
            const uint32_t side = scatter.side;
            if (!gpu_->dispatch_groups(scatter.kernel,
                                       {gpu::Arg::buf(raw.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(exposed.buf),
                                        gpu::Arg::buf(sum.plane.buf), gpu::Arg::buf(sum.quarter.buf ? sum.quarter.buf : sum.plane.buf)},
                                       (P.sw + side - 1) / side, (P.sh + side - 1) / side, side, side, error)) return false;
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
        raw = Image{};
        if (!held && !settle()) return false;
    }
    if (!bounced.empty() && !one_sum && !held) {
        std::vector<Blur::Component> small;
        std::vector<Blur::Wide> wide;
        Blur::by_reach(bounced, small, wide);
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
    if (lettered) {
        const float whole[3] = {1.0f, 1.0f, 1.0f};
        if (!factory_light(ink, lazy ? P.bounceA : whole, exposed, error)) return false;
        if (!settle()) return false;
    }
    ink.clear();
    const size_t size = exposed.pixels() * 12;
    if (!held && keep_exposed_ && !kept_key.empty() && size + (lazy ? bounces.plane.bytes() : 0) <= most_kept) {
        kept = {};
        if (in_place) {
            kept.plane = exposed.buf;
        } else {
            cache_->release_exposed();
            kept.plane = gpu_->alloc_persistent(size, error);
            if (!kept.plane || !gpu_->copy(kept.plane.get(), 0, exposed.buf.get(), 0, size, error)) return false;
        }
        if (lazy) {
            kept.bounces = gpu_->alloc_persistent(bounces.plane.bytes(), error);
            if (!kept.bounces || !gpu_->copy(kept.bounces.get(), 0, bounces.plane.buf.get(), 0, bounces.plane.bytes(), error)) return false;
        }
        cache_->keep_exposed(exposed_owner_, kept_key, kept);
    }
    kept = {};
    if (P.sw != P.w || P.sh != P.h) {
        blur_.set_ends(region_x_ + P.sx + P.sw == region_->frame_w, region_y_ + P.sy + P.sh == region_->frame_h);
        P.w = P.sw; P.h = P.sh; P.cw = (P.w + 1) / 2; P.ch = (P.h + 1) / 2;
        P.ox -= P.sx; P.oy -= P.sy;
        half_gx = (P.cw + 2 * P.cp + 15) / 16; half_gy = (P.ch + 2 * P.cp + 15) / 16;
    }
    const std::string from = lazy ? "b" : "p";
    const gpu::BufferRef& bounce_buf = lazy ? bounces.plane.buf : exposed.buf;

    // --- the couplers ---------------------------------------------------------------------------
    Blur::HalfSum inhibited;
    Image inhibited_full;
    if (couplers) {
        const std::vector<Blur::Component> diffusion = dir_coupler_diffusion();
        std::vector<Blur::Component> small;
        std::vector<Blur::Wide> wide;
        Blur::by_reach(diffusion, small, wide);
        if (small.empty() && !wide.empty()) {
            Blur::HalfSum half;
            if (!half_plane(half)) return false;
            if (!gpu_->dispatch_groups(("spk_film_inhibit_" + from).c_str(),
                                       {gpu::Arg::buf(exposed.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(film), gpu::Arg::buf(half.plane.buf),
                                        gpu::Arg::buf(bounce_buf)},
                                       half_gx, half_gy, 16, 16, error)) return false;
            // Of the narrowest, only the developed part is read (and what its grain's blur and the doubling reach).
            const uint32_t x0 = P.ox / 2 > 4 ? P.ox / 2 - 4 : 0, y0 = P.oy / 2 > 4 ? P.oy / 2 - 4 : 0;
            const uint32_t need[4] = {x0, y0, (P.ox + P.ow) / 2 + 6 - x0, (P.oy + P.oh) / 2 + 6 - y0};
            if (!blur_.wide_sum(std::move(half), P.w, P.h, wide, inhibited, error, 1, plain, need)) return false;
            P.quarter = inhibited.quarter.buf ? 1 : 0;
        } else {
            if (!alloc_like(exposed, inhibited_full, error)) return false;
            if (!gpu_->dispatch_groups(("spk_film_inhibit_full_" + from).c_str(),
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
    const bool half_couplers = static_cast<bool>(inhibited.plane.buf), visited = any_grain && !drawn_here;
    const auto negative_plane = [&](Image& p, bool last) {
        p.h = P.oh; p.w = P.ow; p.c = 3;
        // (A region that `grain_visit` is still to blur has that much round it, which is cut off after.)
        if (last && take_negative_plane_ && !(region_ && visited)) p.buf = take_negative_plane_(p.bytes());
        negative_in_place_ = last && static_cast<bool>(p.buf);
        if (!p.buf) p.buf = gpu_->alloc(p.bytes(), error);
        return static_cast<bool>(p.buf);
    };
    const std::string kernel = plain ? "spk_film_develop_" + from + (half_couplers ? "c" : "") + (drawn_here ? "g" : "") + (curve == 'k' ? "n" : "")
                                     : "spk_film_develop_v" + from + (!couplers ? "n" : half_couplers ? "c" : "f") + curve;
    Image developed;
    if (!negative_plane(developed, !visited)) return false;
    const gpu::BufferRef& coupler_buf = half_couplers ? inhibited.plane.buf : couplers ? inhibited_full.buf : exposed.buf;
    std::vector<gpu::Arg> args = {gpu::Arg::buf(exposed.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(inhibited_curve),
                                  gpu::Arg::buf(developed.buf), gpu::Arg::buf(bounce_buf), gpu::Arg::buf(coupler_buf)};
    const uint32_t knots = uint32_t(baked_.film_curve_k), tall = plain ? 32 : 8;     // the first's tile, 512 threads
    if (plain) args.insert(args.end(), {gpu::Arg::buf(gmean), gpu::Arg::buf(gdev), gpu::Arg::buf(inhibited.quarter.buf ? inhibited.quarter.buf : exposed.buf)});
    else args.insert(args.end(), {gpu::Arg::buf(dev_x), gpu::Arg::buf(dev_inv), gpu::Arg::buf(dev_y), gpu::Arg::inline_bytes(&knots, 1)});
    if (!gpu_->dispatch_groups(kernel.c_str(), args, (P.ow + 31) / 32, (P.oh + tall - 1) / tall, 32, plain ? 16 : 8, error)) return false;
    if (region_) { region_x_ = P.x0; region_y_ = P.y0; }
    exposed = Image{};
    bounces = Blur::HalfSum{};
    inhibited = Blur::HalfSum{};
    inhibited_full = Image{};
    if (before_grain) *before_grain = developed;
    if (visited) {
        if (!settle()) return false;
        if (region_) blur_.set_ends(P.x0 + P.ow == region_->frame_w, P.y0 + P.oh == region_->frame_h);
        bool no_visit = true;
        if (!negative_plane(out, true) || !grain_visit(developed, out, no_visit, error)) return false;
        if (no_visit) {
            out = Image{};
            negative_in_place_ = false;
            if (!node_grain(developed, out, error)) return false;
        }
    } else {
        out = developed;
    }
    return gpu_->flush(error);
}

}  // namespace spk
