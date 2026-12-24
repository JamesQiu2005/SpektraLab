// print_direct.cpp -- the host half of `shaders/print_direct.metal`: the negative to 16-bit pixels in
// one pass, and when that is what a print is.
//
// Not for a print with something in the middle that needs a plane of its own -- a contrast mask, a
// film-edge canvas, EDR, `scan_hdr`, a scanner blur, the DI -- or a blur wider than a tile's apron:
// those keep the nodes. SPK_PRINT_NODES=1 keeps them everywhere, for the comparison.
#include <cmath>
#include <cstdlib>

#include "pipeline.hpp"
#include "timer.hpp"

namespace spk {

namespace {

constexpr uint32_t kLutSide = 49, kGamutSide = 97;
constexpr uint32_t kMaxUnsharpRadius = 2;

// `PrintDirect` in print_direct.metal, field for field (every one four bytes).
struct PrintDirect {
    uint32_t w, h, stride, fw, x0, y0;
    uint32_t ox, oy, ow, oh;
    uint32_t mode, bw, glare, gamut, unsharp, encode, lightness;
    uint32_t seed;
    uint32_t N, NG, side;
    uint32_t hueOn, hueN, hueH, hueL, hueS, nl, nh;
    uint32_t epPlain, ePlain;
    float boxA[6], boxB[6];
    float boxG[6];
    float spanPaper[7], spanDi[7];
    float epLog[3], eLog[3];
    float ep[6], e[9], lo[5], inv[3], bwp[2];
    float illum[3], kg[4], ku[4], amount;
    float xyz2rgb[9], outm[9], k[22];
    float cone[9], turn[9], back[9];
    float e_c, fl4;
};

void add_bytes(std::string& key, const void* p, size_t n) { key.append(static_cast<const char*>(p), n); }

void half_kernel(double sigma, float out[4]) {
    Vec k;
    const size_t r = gaussian_kernel_1d(sigma, 3.0, k);
    for (size_t i = 0; i < 4; ++i) out[i] = i <= r ? float(k[r + i]) : 0.0f;
}

}  // namespace

bool Pipeline::print_direct_wanted() const {
#ifndef __APPLE__
    return false;
#else
    if (std::getenv("SPK_PRINT_NODES") || di_active_ || mask_on_ || contrast_mask_wanted() || scan_hdr_.active ||
        overscan_wanted() || params_.print_render.edr_enabled || scanner_blur_sigma() > 0.0)
        return false;
    if (params_.io.scan_film && bw_active_ && params_.film.info.is_positive()) return false;   // refused by its node
    if (params_.scanner.unsharp_mask[1] > 0.0 && unsharp_sigma() > 0.0 &&
        (!Blur::is_fir(unsharp_sigma()) || Blur::fir_radius(unsharp_sigma()) > kMaxUnsharpRadius)) return false;
    return true;
#endif
}

// The table of one log integral over a box of densities (`spk_integral_table`), kept by its content.
bool Pipeline::integral_table(const SpectralRows& rows, const float box[6], gpu::BufferRef& out, std::string& error) {
    std::string key = "integral";
    add_bytes(key, box, 6 * sizeof(float));
    add_bytes(key, gpu_->contents(rows.chd.get()), rows.n * 3 * sizeof(float));
    add_bytes(key, gpu_->contents(rows.base.get()), rows.n * sizeof(float));
    add_bytes(key, gpu_->contents(rows.ixs.get()), rows.n * 3 * sizeof(float));
    if ((out = cache_->device_table(key))) return true;
    const size_t cells = size_t(kLutSide) * kLutSide * kLutSide;
    out = gpu_->alloc_persistent(cells * 32, error);
    if (!out) return false;
    const uint32_t m[2] = {kLutSide, rows.n};
    if (!gpu_->dispatch("spk_integral_table",
                        {gpu::Arg::buf(rows.chd), gpu::Arg::buf(rows.base), gpu::Arg::buf(rows.ixs),
                         gpu::Arg::inline_bytes(m, 2), gpu::Arg::inline_bytes(box, 6), gpu::Arg::buf(out)},
                        cells, error)) return false;
    cache_->keep_device_table(key, out, cells * 32);
    return true;
}

// A (K, 3) curve as `spk_curve` reads it. False when the even grid is not the curve to 2e-5 -- an
// axis that turns back, a knot spacing far under a step -- and then the nodes print.
bool Pipeline::even_curve(const gpu::BufferRef& x, const gpu::BufferRef& y, size_t k, float span[7], gpu::BufferRef& out,
                          bool& good, std::string& error) {
    const float* xs = static_cast<const float*>(gpu_->contents(x.get()));
    const float* ys = static_cast<const float*>(gpu_->contents(y.get()));
    std::string key = "curve";
    add_bytes(key, xs, 3 * k * sizeof(float));
    add_bytes(key, ys, 3 * k * sizeof(float));
    bool even = true;
    for (size_t c = 0; c < 3; ++c) {
        const double lo = xs[c], h = (double(xs[3 * (k - 1) + c]) - lo) / double(k - 1);
        for (size_t i = 0; i < k; ++i) even &= std::fabs(double(xs[3 * i + c]) - (lo + h * double(i))) < 1e-3 * h + 1e-7;
    }
    const size_t kCurve = even ? 16 * (k - 1) : 16384;
    span[6] = float(kCurve);
    for (size_t c = 0; c < 3; ++c) {
        span[c] = xs[c];
        span[3 + c] = float(double(kCurve) / std::fmax(double(xs[3 * (k - 1) + c]) - double(xs[c]), 1e-12));
    }
    good = true;
    if ((out = cache_->device_table(key))) return true;
    std::vector<float> t(3 * kCurve * 2);
    double worst = 0.0;
    for (size_t c = 0; c < 3; ++c) {
        const double lo = xs[c], step = (double(xs[3 * (k - 1) + c]) - lo) / kCurve;
        for (size_t i = 1; i < k; ++i) if (!(xs[3 * i + c] >= xs[3 * (i - 1) + c])) good = false;
        if (!good || !(step > 0.0)) { good = false; return true; }
        size_t j = 0;
        auto at = [&](double v) {
            while (j + 2 < k && double(xs[3 * (j + 1) + c]) <= v) ++j;
            const double x0 = xs[3 * j + c], dx = double(xs[3 * (j + 1) + c]) - x0;
            return dx > 0.0 ? ys[3 * j + c] + std::min(std::max((v - x0) / dx, 0.0), 1.0) * (double(ys[3 * (j + 1) + c]) - ys[3 * j + c]) : double(ys[3 * j + c]);
        };
        double a = at(lo);
        for (size_t i = 0; i < kCurve; ++i) {
            const double b = at(lo + step * double(i + 1));
            t[2 * (c * kCurve + i)] = float(a);
            t[2 * (c * kCurve + i) + 1] = float(b - a);
            a = b;
        }
        for (size_t i = 0; i < k; ++i) {     // the worst of it is at a knot
            const double u = std::min((double(xs[3 * i + c]) - lo) / step, double(kCurve) - 1e-9);
            const size_t n = size_t(u);
            const double v = t[2 * (c * kCurve + n)] + (u - double(n)) * t[2 * (c * kCurve + n) + 1];
            worst = std::fmax(worst, std::fabs(v - ys[3 * i + c]));
        }
    }
    if (std::getenv("SPK_CURVE_LOG")) std::fprintf(stderr, "[curve] k %zu even %d n %zu worst %.2e\n", k, int(even), kCurve, worst);
    good = worst <= 3e-5;
    if (!good) return true;
    out = gpu_->upload_persistent(t.data(), t.size() * sizeof(float), error);
    if (!out) return false;
    cache_->keep_device_table(key, out, t.size() * sizeof(float));
    return true;
}

// The same for `spk_curve_ends`: the whole axis on 16,384 intervals, and its first and last 64ths on
// as many again.
bool Pipeline::ended_curve(const gpu::BufferRef& x, const gpu::BufferRef& y, size_t k, float span[7], gpu::BufferRef& out,
                           bool& good, std::string& error) {
    constexpr size_t n = 16384;
    constexpr double kEnd = 64.0;
    const float* xs = static_cast<const float*>(gpu_->contents(x.get()));
    const float* ys = static_cast<const float*>(gpu_->contents(y.get()));
    std::string key = "ends";
    add_bytes(key, xs, 3 * k * sizeof(float));
    add_bytes(key, ys, 3 * k * sizeof(float));
    good = true;
    span[6] = float(n);
    for (size_t c = 0; c < 3; ++c) {
        const double w = double(xs[3 * (k - 1) + c]) - double(xs[c]);
        for (size_t i = 1; i < k; ++i) good &= xs[3 * i + c] >= xs[3 * (i - 1) + c];
        good &= w > 0.0;
        span[c] = xs[c];
        span[3 + c] = float(double(n) / std::fmax(w, 1e-12));
    }
    if (!good || (out = cache_->device_table(key))) return true;
    std::vector<float> t(3 * 3 * n * 2);
    double worst = 0.0;
    for (size_t c = 0; c < 3; ++c) {
        const double lo = xs[c], w = double(xs[3 * (k - 1) + c]) - lo;
        const double from[3] = {lo, lo, lo + w * (1.0 - 1.0 / kEnd)}, wide[3] = {w, w / kEnd, w / kEnd};
        for (size_t g = 0; g < 3; ++g) {
            size_t j = 0;
            const auto at = [&](double v) {
                while (j + 2 < k && double(xs[3 * (j + 1) + c]) <= v) ++j;
                const double x0 = xs[3 * j + c], dx = double(xs[3 * (j + 1) + c]) - x0;
                const double f = dx > 0.0 ? std::min(std::max((v - x0) / dx, 0.0), 1.0) : (v > x0 ? 1.0 : 0.0);
                return ys[3 * j + c] + f * (double(ys[3 * (j + 1) + c]) - ys[3 * j + c]);
            };
            float* o = &t[2 * ((c * 3 + g) * n)];
            double a = at(from[g]);
            for (size_t i = 0; i < n; ++i) {
                const double b = at(from[g] + wide[g] * double(i + 1) / double(n));
                o[2 * i] = float(a);
                o[2 * i + 1] = float(b - a);
                a = b;
            }
        }
        for (size_t i = 0; i < k; ++i) {     // the worst of it is at a knot, on the grid that is read there
            const double v = double(xs[3 * i + c]);
            const size_t g = v <= lo + w / kEnd ? 1 : v >= lo + w * (1.0 - 1.0 / kEnd) ? 2 : 0;
            // Knots on one another: the curve is a step there, and either side of it is the curve.
            const double u = std::min(std::max((v - from[g]) / wide[g] * double(n), 0.0), double(n) - 1e-9);
            const float* o = &t[2 * ((c * 3 + g) * n + size_t(u))];
            const double r = o[0] + (u - std::floor(u)) * o[1];
            double off = std::fabs(r - ys[3 * i + c]);
            for (size_t q = i; q-- > 0 && v - double(xs[3 * q + c]) < 4e-6 * w;) off = std::min(off, std::fabs(r - ys[3 * q + c]));
            for (size_t q = i + 1; q < k && double(xs[3 * q + c]) - v < 4e-6 * w; ++q) off = std::min(off, std::fabs(r - ys[3 * q + c]));
            worst = std::fmax(worst, off);
        }
    }
    if (std::getenv("SPK_CURVE_LOG")) std::fprintf(stderr, "[curve] ends, k %zu worst %.2e\n", k, worst);
    good = worst <= 1e-4;   // a tenth of a 1/255 step in density at the one knot that is worst
    if (!good) return true;
    out = gpu_->upload_persistent(t.data(), t.size() * sizeof(float), error);
    if (!out) return false;
    cache_->keep_device_table(key, out, t.size() * sizeof(float));
    return true;
}

// `spk_glare_draw`'s table: the lognormal of this mean and spread, inverted from both ends.
bool Pipeline::glare_table(double mean, double spread, gpu::BufferRef& out, std::string& error) {
    constexpr int kOct = 20, kSub = 32, kHalf = kOct * kSub;
    std::string key = "glare";
    add_bytes(key, &mean, sizeof mean);
    add_bytes(key, &spread, sizeof spread);
    if ((out = cache_->device_table(key))) return true;
    const double sigma = std::sqrt(std::log(1.0 + spread * spread / (mean * mean))), mu = std::log(mean) - 0.5 * sigma * sigma;
    std::vector<double> z(size_t(kHalf + 1)), p(size_t(kHalf + 1));
    for (int i = 0; i <= kHalf; ++i) {
        p[size_t(i)] = std::ldexp(1.0 + double(i % kSub) / kSub, i / kSub - kOct - 1);
        double lo = -8.0, hi = 0.0;
        for (int k = 0; k < 60; ++k) { const double m = 0.5 * (lo + hi); (0.5 * std::erfc(-m / std::sqrt(2.0)) < p[size_t(i)] ? lo : hi) = m; }
        z[size_t(i)] = 0.5 * (lo + hi);
    }
    std::vector<float> t(2 * size_t(kHalf + 1));
    double read = 0.0;
    for (int side = 0; side < 2; ++side)
        for (int i = 0; i <= kHalf; ++i) {
            const double v = std::exp(mu + (side ? -1.0 : 1.0) * sigma * z[size_t(i)]);
            t[size_t(side * (kHalf + 1) + i)] = float(v);
            if (i) read += (p[size_t(i)] - p[size_t(i - 1)]) * 0.5 * (v + double(t[size_t(side * (kHalf + 1) + i - 1)]));
        }
    read += p[0] * (double(t[0]) + t[size_t(kHalf + 1)]);   // past its ends the table holds its last value
    for (float& v : t) v = float(v * mean / read);          // the veil's light is its mean: exactly that
    out = gpu_->upload_persistent(t.data(), t.size() * sizeof(float), error);
    if (!out) return false;
    cache_->keep_device_table(key, out, t.size() * sizeof(float));
    return true;
}

bool Pipeline::run_print_direct(const Image& cmy, const gpu::BufferRef& out, uint32_t stride, Progress* progress,
                                bool& declined, std::string& error, const Region* region) {
    if (!built_) { error = "pipeline was not built"; return false; }
    // As `run_print_region`: the pitch is the frame's, by a pipeline that may never have developed one.
    if (region) pixel_size_um_ = params_.camera.film_format_mm * 1000.0 / double(std::max(region->frame_w, region->frame_h));
    if (pixel_size_um_ <= 0.0) {
        error = "run_print was called before any run_film, so the film's pixel pitch is unknown";
        return false;
    }
    declined = false;
    struct Cleanup { Pipeline& p; ~Cleanup() { p.progress_ = nullptr; p.region_ = nullptr; } } cleanup{*this};
    progress_ = progress;
    region_ = region;
    if (region) {
        const RegionReach r = region_reach();
        const uint32_t margin = r.glare + r.finish;
        region_x_ = region->keep_x > margin ? region->keep_x - margin : 0;
        region_y_ = region->keep_y > margin ? region->keep_y - margin : 0;
        const uint32_t want_w = std::min(region->frame_w, region->keep_x + region->keep_w + margin) - region_x_;
        const uint32_t want_h = std::min(region->frame_h, region->keep_y + region->keep_h + margin) - region_y_;
        if (cmy.w != want_w || cmy.h != want_h) {
            error = "region: the negative was kept with another reach (" + std::to_string(cmy.w) + " x " + std::to_string(cmy.h) +
                    ", not " + std::to_string(want_w) + " x " + std::to_string(want_h) + ")";
            return false;
        }
    }
    if (!print_prefix(error)) return false;
    if (region && print_seed_ != 0) print_seed_ = region->seed;
    Timer t(this, "printing.direct");
    const auto floats = [&](const gpu::BufferRef& b) { return static_cast<const float*>(gpu_->contents(b.get())); };

    PrintDirect P{};
    P.w = cmy.w; P.h = cmy.h; P.stride = stride; P.fw = cmy.w;
    P.ow = cmy.w; P.oh = cmy.h;
    if (region) {
        P.fw = region->frame_w; P.x0 = region_x_; P.y0 = region_y_;
        P.ox = region->keep_x - region_x_; P.oy = region->keep_y - region_y_;
        P.ow = region->keep_w; P.oh = region->keep_h;
    }
    P.mode = params_.io.scan_film ? 2 : minilab_active_ ? 1 : 0;
    P.N = kLutSide; P.NG = kGamutSide;

    // --- the print ------------------------------------------------------------------------------
    // The negative's box: its curves' own range, and room for the grain.
    float lo = 1e9f, hi = -1e9f;
    {
        const float* y = floats(params_.film_render.dir_couplers.active ? baked_.coupler_curve_y : baked_.film_curve_y);
        for (size_t i = 0; i < 3 * baked_.film_curve_k; ++i) { lo = std::fmin(lo, y[i]); hi = std::fmax(hi, y[i]); }
        lo -= 0.2f; hi += 0.4f;
    }
    const gpu::BufferRef& any = scan_rows_.chd;
    gpu::BufferRef paper = any, di = any, lutA = any, lutB, lutC = any;
    bool good = true;
    for (int c = 0; c < 3; ++c) { P.boxA[c] = lo; P.boxA[3 + c] = float(kLutSide - 1) / (hi - lo); }
    float blo = lo, bhi = hi;                    // the scanner's: the film itself, or the paper below
    if (P.mode != 2) {
        if (!even_curve(baked_.print_curve_x, baked_.print_curve_y, baked_.print_curve_k, P.spanPaper, paper, good, error)) return false;
        if (!good) { declined = true; return true; }
        const float* y = floats(baked_.print_curve_y);
        blo = 1e9f; bhi = -1e9f;
        for (size_t i = 0; i < 3 * baked_.print_curve_k; ++i) { blo = std::fmin(blo, y[i]); bhi = std::fmax(bhi, y[i]); }
        if (P.mode == 1) {
            if (!ended_curve(baked_.di_curve_x, baked_.di_curve_y, di_.curve.k, P.spanDi, di, good, error) ||
                !integral_table(di_rows_, P.boxA, lutA, error)) return false;
            if (!good) { declined = true; return true; }
            blo = std::fmin(blo, minilab_range_[0]); bhi = std::fmax(bhi, minilab_range_[1]);
            P.ep[0] = P.ep[1] = P.ep[2] = 1.0f;
            if (!minilab_enlarger(P.ep, error)) return false;
            P.epPlain = P.ep[3] == 0.0f && P.ep[4] == 0.0f && P.ep[5] == 0.0f && P.ep[0] > 0.0f && P.ep[1] > 0.0f && P.ep[2] > 0.0f;
            for (int c = 0; c < 3; ++c) P.epLog[c] = P.epPlain ? std::log10(P.ep[c]) : 0.0f;
            for (int c = 0; c < 3; ++c) { P.lo[c] = minilab_lo_[c]; P.inv[c] = minilab_inv_[c]; }
            P.lo[3] = float(kMinilabToeDensityLo / kDiCineonNegativeGamma);
            P.lo[4] = float(kDiCineonNegativeGamma / (kMinilabToeDensityHi - kMinilabToeDensityLo));
            if (const char* sw = std::getenv("SPK_MINILAB_TOE_GUARD"); sw && std::string(sw) == "0") P.lo[4] = 0.0f;
            P.side = minilab_side_;
        }
        if (!integral_table(print_rows_, P.boxA, P.mode == 1 ? lutC : lutA, error)) return false;
        for (int c = 0; c < 3; ++c) {
            P.e[c] = float(print_gain_[c]);
            P.e[3 + c] = float(print_offset_[c]);
            P.e[6 + c] = float(print_exposure_gain_[c]);
        }
        P.ePlain = P.e[3] == 0.0f && P.e[4] == 0.0f && P.e[5] == 0.0f;
        for (int c = 0; c < 3; ++c) {
            const double g = print_gain_[c] * print_exposure_gain_[c];
            if (!(g > 0.0)) P.ePlain = 0; else P.eLog[c] = float(std::log10(g));
        }
        blo -= 0.02f; bhi += 0.02f;
    }
    for (int c = 0; c < 3; ++c) { P.boxB[c] = blo; P.boxB[3 + c] = float(kLutSide - 1) / (bhi - blo); }
    if (!integral_table(scan_rows_, P.boxB, lutB, error)) return false;

    // --- the hue, the correction, the glare -----------------------------------------------------
    float hp[60] = {};
    P.hueOn = negative_hue_active_ ? 1 : 0;
    if (P.hueOn && !negative_hue_params(hp, error)) return false;
    P.hueN = kNegativeHueLayerSamples; P.hueH = kNegativeHueGamutHues;
    P.hueL = kNegativeHueGamutLevels; P.hueS = kNegativeHueMapSide;
    if (bw_active_ && !(params_.io.scan_film && !params_.film.info.is_positive())) {
        double m = 1.0, q = 0.0, mid = 0.0;
        correction_line(m, q, mid);
        P.bw = 1; P.bwp[0] = float(m); P.bwp[1] = float(q);
    }
    const GlareParams& glare = params_.print_render.glare;
    const double percent = glare.percent * glare.amount;
    gpu::BufferRef veil = any;
    P.kg[0] = P.ku[0] = 1.0f;
    if (!params_.io.scan_film && glare.active && percent > 0.0) {
        P.glare = 1;
        P.seed = print_seed_;
        for (int c = 0; c < 3; ++c) P.illum[c] = floats(baked_.glare_illuminant)[c] / 100.0f;
        const double sigma = glare.blur > 0.0 ? glare.blur * tier_ratio() * std::sqrt(std::max(glare.amount, 0.0)) : 0.0;
        if (sigma > 0.0) half_kernel(sigma, P.kg);
        if (sigma < 0.54) {
            const float whole = P.kg[0] + 2.0f * P.kg[1];
            P.kg[0] /= whole; P.kg[1] /= whole;
            if (!glare_table(percent, glare.roughness * percent, veil, error)) return false;
        } else {
            P.glare = 2;
            Image field;
            if (!lognormal_field(cmy.h, cmy.w, percent, glare.roughness * percent, print_seed_, 200, false, field, error)) return false;
            double s3[3] = {sigma, sigma, sigma};
            Image blurred;
            if (!blur_.gaussian(field, s3, blurred, error)) return false;
            veil = blurred.buf;
        }
    }

    // --- the output -----------------------------------------------------------------------------
    for (int i = 0; i < 9; ++i) { P.xyz2rgb[i] = floats(baked_.xyz_to_rgb)[i]; P.outm[i] = floats(baked_.output_matrix)[i]; }
    P.encode = params_.io.output_cctf_encoding ? 1 + output_cctf_mode_ : 0;
    if (const double sigma = unsharp_sigma(); sigma > 0.0 && params_.scanner.unsharp_mask[1] > 0.0) {
        P.unsharp = 1;
        P.amount = float(params_.scanner.unsharp_mask[1]);
        half_kernel(sigma, P.ku);
    }
    gpu::BufferRef cmax = any, m2x = any, m2r = any, gamut = any;
    if (params_.io.output_gamut_compress.algorithm != "off") {
        P.gamut = 1;
        P.lightness = baked_.cam16_lightness ? 1 : 0;
        P.nl = uint32_t(baked_.cam16_nl); P.nh = uint32_t(baked_.cam16_nh);
        for (int i = 0; i < 22; ++i) P.k[i] = floats(baked_.cam16_k)[i];
        P.e_c = std::pow(1.64f - std::pow(0.29f, P.k[3]), 0.73f);
        P.fl4 = std::pow(P.k[0], 0.25f);
        cmax = baked_.cam16_cmax; m2x = baked_.cam16_m2x; m2r = baked_.cam16_m2r;
        // Output RGB -> the cones, adapted and scaled as the forward model takes their 0.42nd power;
        // then the powers -> (lightness, red-green, yellow-blue), CAM16's own three sums.
        static const double m16[9] = {0.401288, 0.650173, -0.051461, -0.250268, 1.204414, 0.045854, -0.002079, 0.048952, 0.953127};
        const float* x = floats(m2x);
        Mat3 cone, turn;
        for (int r = 0; r < 3; ++r)
            for (int c = 0; c < 3; ++c) {
                double v = 0.0;
                for (int j = 0; j < 3; ++j) v += m16[3 * r + j] * double(x[3 * j + c]);
                cone.m[r][c] = v * double(P.k[19 + r]) * double(P.k[0]);
            }
        const double t[9] = {2.0 / 3.05, 1.0 / 3.05, 0.05 / 3.05, 1.0, -12.0 / 11.0, 1.0 / 11.0, 1.0 / 9.0, 1.0 / 9.0, -2.0 / 9.0};
        for (int i = 0; i < 9; ++i) turn.m[i / 3][i % 3] = t[i];
        double row[9];
        transposed(cone, row); for (int i = 0; i < 9; ++i) P.cone[i] = float(row[i]);   // `spk_mat_rows`' convention
        transposed(turn, row); for (int i = 0; i < 9; ++i) P.turn[i] = float(row[i]);
        row_major(turn.inverse(), row); for (int i = 0; i < 9; ++i) P.back[i] = float(row[i]);
        std::string key = "gamut" + params_.io.output_color_space + (P.lightness ? "+" : "-");
        add_bytes(key, P.k, sizeof P.k);
        add_bytes(key, P.boxB, sizeof P.boxB);
        add_bytes(key, gpu_->contents(scan_rows_.chd.get()), scan_rows_.n * 3 * sizeof(float));
        add_bytes(key, gpu_->contents(scan_rows_.ixs.get()), scan_rows_.n * 3 * sizeof(float));
        // The box: every colour the scanned dyes can make, with room for the glare.
        const std::string box_key = key + "box";
        gpu::BufferRef box = cache_->device_table(box_key);
        gamut = cache_->device_table(key);
        if (!gamut || !box) {
            const float *chd = floats(scan_rows_.chd), *base = floats(scan_rows_.base), *ixs = floats(scan_rows_.ixs);
            double lo3[3] = {1e9, 1e9, 1e9}, hi3[3] = {-1e9, -1e9, -1e9};
            const int S = 9;
            for (int n = 0; n < S * S * S; ++n) {
                const double q[3] = {blo + (bhi - blo) * (n / (S * S)) / (S - 1), blo + (bhi - blo) * ((n / S) % S) / (S - 1), blo + (bhi - blo) * (n % S) / (S - 1)};
                double xyz[3] = {0, 0, 0}, p[3];
                for (uint32_t l = 0; l < scan_rows_.n; ++l) {
                    const double v = std::exp2(-(q[0] * chd[3 * l] + q[1] * chd[3 * l + 1] + q[2] * chd[3 * l + 2] + base[l]) * 3.321928094887362);
                    for (int c = 0; c < 3; ++c) xyz[c] += v * ixs[3 * l + size_t(c)];
                }
                double rgb[3];
                for (int c = 0; c < 3; ++c) rgb[c] = xyz[0] * P.xyz2rgb[c] + xyz[1] * P.xyz2rgb[3 + c] + xyz[2] * P.xyz2rgb[6 + c];
                for (int r = 0; r < 3; ++r) {
                    const double v = cone.m[r][0] * rgb[0] + cone.m[r][1] * rgb[1] + cone.m[r][2] * rgb[2];
                    p[r] = std::copysign(std::pow(std::fabs(v), 0.42), v);
                }
                for (int r = 0; r < 3; ++r) {
                    const double v = turn.m[r][0] * p[0] + turn.m[r][1] * p[1] + turn.m[r][2] * p[2];
                    lo3[r] = std::min(lo3[r], v); hi3[r] = std::max(hi3[r], v);
                }
            }
            for (int c = 0; c < 3; ++c) {
                const double room = 0.02 * (hi3[c] - lo3[c]) + 1e-4;
                P.boxG[c] = float(lo3[c] - room);
                P.boxG[3 + c] = float((kGamutSide - 1) / (hi3[c] - lo3[c] + 2 * room));
            }
            const size_t cells = size_t(kGamutSide) * kGamutSide * kGamutSide;
            gamut = gpu_->alloc_persistent(cells * 32, error);
            box = gpu_->upload_persistent(P.boxG, sizeof P.boxG, error);
            gpu::BufferRef pb = gpu_->upload(&P, sizeof P, error);
            if (!gamut || !box || !pb) return false;
            if (!gpu_->dispatch("spk_gamut_table", {gpu::Arg::buf(pb), gpu::Arg::buf(m2x), gpu::Arg::buf(m2r), gpu::Arg::buf(cmax), gpu::Arg::buf(gamut)},
                                cells, error)) return false;
            if (!gpu_->dispatch("spk_gamut_trust", {gpu::Arg::buf(pb), gpu::Arg::buf(m2x), gpu::Arg::buf(m2r), gpu::Arg::buf(cmax), gpu::Arg::buf(gamut)},
                                cells, error)) return false;
            cache_->keep_device_table(key, gamut, cells * 32);
            cache_->keep_device_table(box_key, box, sizeof P.boxG);
        }
        std::memcpy(P.boxG, floats(box), sizeof P.boxG);
    }

    Image linear;
    if (!alloc_like(cmy, linear, error)) return false;
    const char* kind = P.mode == 2 ? "spk_print_xyz_scan" : P.mode == 1 ? "spk_print_xyz_table"
                     : P.hueOn ? "spk_print_xyz_hue" : "spk_print_xyz_optical";
    if (!gpu_->dispatch_groups(kind,
            {gpu::Arg::buf(cmy.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(linear.buf),
             gpu::Arg::buf(lutA), gpu::Arg::buf(lutB), gpu::Arg::buf(lutC),
             gpu::Arg::buf(paper), gpu::Arg::buf(di), gpu::Arg::buf(any),
             gpu::Arg::buf(P.mode == 1 ? minilab_table_ : any),
             gpu::Arg::buf(P.hueOn ? negative_hue_layers_ : any), gpu::Arg::inline_bytes(hp, 60),
             gpu::Arg::buf(P.hueOn ? negative_hue_gamut_ : any), gpu::Arg::buf(P.hueOn ? negative_hue_map_ : any),
             gpu::Arg::buf(gamut), gpu::Arg::buf(veil),
             gpu::Arg::buf(cmax), gpu::Arg::buf(m2x), gpu::Arg::buf(m2r)},
            (cmy.w + 31) / 32, (cmy.h + 7) / 8, 32, 8, error)) return false;
    if (!gpu_->dispatch_groups("spk_print_finish",
            {gpu::Arg::buf(linear.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(out)},
            (P.ow + 31) / 32, (P.oh + 7) / 8, 32, 8, error)) return false;
    if (!gpu_->flush(error)) return false;
    if (progress_) progress_->done = true;
    return true;
}

}  // namespace spk
