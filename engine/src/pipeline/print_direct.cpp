// print_direct.cpp -- the host half of `shaders/print_direct.metal`: the negative to 16-bit pixels in
// two passes, the tables they read, and when that is what a print is.
//
// The first pass reads the paper's dyes to the output's light from one table (`spk_print_read_*`,
// `finish_tables`), a hue print its gamut alone. `spk_print_xyz_*`, the pass before that, is left for an
// output without gamut compression and for SPK_PRINT_XYZ=1. The veil is read from a square drawn once
// (`glare_tile`).
//
// A film-edge canvas has kernels of its own (`..._canvas`): the film's absence in the holes is the first
// thing a pixel does, and the scan's light through them the last before the encode.
//
// What a print may ask for beyond the plain one -- EDR, a slide's HDR scan, a contrast mask, a scanner's
// blur, the Digital Intermediate -- is in `print_variants.cpp`. What keeps the nodes: a contrast mask under
// EDR, an unsharp mask no wire asks for, a curve its even grid cannot hold, and an EDR print with more
// pixels its curve cannot be read for than `print_doubtful` has room for. SPK_PRINT_NODES=1 keeps them
// everywhere, for the comparison.
#include <cmath>
#include <cstdlib>

#include "pipeline.hpp"
#include "print_variants.hpp"
#include "timer.hpp"

namespace spk {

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
    uint32_t NF, NW, scanN;
    float boxF[6], trust;
    uint32_t loose, partX, partY;
    PrintVariants v;
};

namespace {

// A slide's HDR scan reads its table over a wider box, and EDR's curve is up to 66 times as steep as the
// print it reads: each has finer tables (8.8 MB one at 65, 29 at 97), for 7 codes of 65,535 where 49 left 20.
constexpr uint32_t kLutSide = 49, kEdrLutSide = 65, kHdrLutSide = 97, kGamutSide = 97, kGamutEdgeSide = 65;
constexpr uint32_t kMaxUnsharpRadius = 2;
constexpr uint32_t kFinishSide = 65, kFinishSideScan = 97;   // `spk_print_table`; a scanned film's densities span further
constexpr float kTrust = 0.5f;                 // codes of 65,535 a table's read may be out before a pixel takes the long way
constexpr uint32_t kVeilSide = 512;
constexpr uint32_t kReadW = 32, kReadH = 16;   // `spk_print_read`'s and `spk_print_finish16`'s group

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
    if (std::getenv("SPK_PRINT_NODES") || mask_on_) return false;
    // (A pair printed by its table takes no mask, here or by the nodes.) The mask's research switches are the host's, and
    // the pixels EDR has the nodes print (`print_doubtful`) would come back without it.
    if (contrast_mask_wanted() && !minilab_active_ &&
        (params_.print_render.edr_enabled || std::getenv("SPEKTRALAB_MASK_GUIDED") || std::getenv("SPEKTRALAB_MASK_POINTWISE") ||
         std::getenv("SPEKTRALAB_MASK_DUMP"))) return false;
    if (params_.io.scan_film && bw_active_ && params_.film.info.is_positive()) return false;   // refused by its node
    // An unsharp mask past the finish's own reads is a pass before it (`print_spatial`). Not one the recursion makes (13
    // codes from its nodes at a sigma of 4), nor under EDR, whose finish then cannot see what the mask took a pixel's
    // luminance to (all 65,535). The wire has no such mask: 0.7 px is every print's.
    if (const double sigma = unsharp_sigma(); sigma > 0.0 && params_.scanner.unsharp_mask[1] > 0.0 &&
        (!Blur::is_fir(sigma) || (params_.print_render.edr_enabled && !params_.io.scan_film && Blur::fir_radius(sigma) > kMaxUnsharpRadius)))
        return false;
    return true;
#endif
}

// The table of one log integral over a box of densities (`spk_integral_table`), kept by its content.
bool Pipeline::integral_table(const SpectralRows& rows, const float box[6], gpu::BufferRef& out, std::string& error, uint32_t side) {
    std::string key = "integral" + std::to_string(side) + "|";
    add_bytes(key, box, 6 * sizeof(float));
    add_bytes(key, gpu_->contents(rows.chd.get()), rows.n * 3 * sizeof(float));
    add_bytes(key, gpu_->contents(rows.base.get()), rows.n * sizeof(float));
    add_bytes(key, gpu_->contents(rows.ixs.get()), rows.n * 3 * sizeof(float));
    if ((out = cache_->device_table(key))) return true;
    const size_t cells = size_t(side) * side * side;
    out = gpu_->alloc_persistent(cells * 32, error);
    if (!out) return false;
    const uint32_t m[2] = {side, rows.n};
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
                           bool& good, std::string& error, double bar) {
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
    good = worst <= bar;    // 1e-4: a tenth of a 1/255 step in density at the one knot that is worst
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

// `spk_glare_field`'s square: the veil's draws, blurred round its edges. Kept by what it is made of; a
// print's own seed only chooses where in it to read.
bool Pipeline::glare_tile(double mean, double spread, double sigma, gpu::BufferRef& out, std::string& error) {
    std::string key = "veil";
    add_bytes(key, &mean, sizeof mean);
    add_bytes(key, &spread, sizeof spread);
    add_bytes(key, &sigma, sizeof sigma);
    if ((out = cache_->device_table(key))) return true;
    constexpr size_t n = size_t(kVeilSide) * kVeilSide;
    gpu::BufferRef draw;
    if (!glare_table(mean, spread, draw, error)) return false;
    Vec k(1, 1.0);
    const size_t r = sigma > 0.0 ? std::min<size_t>(gaussian_kernel_1d(sigma, 3.0, k), kVeilSide - 1) : 0;
    const size_t middle = k.size() / 2;
    std::vector<float> weights(r + 1);
    for (size_t i = 0; i <= r; ++i) weights[i] = float(k[middle + i]);
    gpu::BufferRef a = gpu_->alloc(n * 2, error), b = gpu_->alloc(n * 2, error), w = gpu_->upload(weights.data(), weights.size() * sizeof(float), error);
    out = gpu_->alloc_persistent(n * 2, error);
    if (!a || !b || !w || !out) return false;
    const uint32_t across[2] = {uint32_t(r), 0}, down[2] = {uint32_t(r), 1};
    if (!gpu_->dispatch("spk_veil_draw", {gpu::Arg::buf(draw), gpu::Arg::buf(a)}, n, error) ||
        !gpu_->dispatch("spk_veil_blur", {gpu::Arg::buf(a), gpu::Arg::inline_bytes(across, 2), gpu::Arg::buf(w), gpu::Arg::buf(b)}, n, error) ||
        !gpu_->dispatch("spk_veil_blur", {gpu::Arg::buf(b), gpu::Arg::inline_bytes(down, 2), gpu::Arg::buf(w), gpu::Arg::buf(out)}, n, error)) return false;
    cache_->keep_device_table(key, out, n * 2);
    return true;
}

// `spk_print_table`'s two, for this output, this scan and this paper. `key` has the output, the gamut's
// constants, the box and the scan's rows in it already.
bool Pipeline::finish_tables(PrintDirect& P, float lo, float hi, std::string key, const gpu::BufferRef& cmax, const gpu::BufferRef& m2x,
                             const gpu::BufferRef& m2r, gpu::BufferRef& F, gpu::BufferRef& W, std::string& error) {
    P.scanN = scan_rows_.n;
    P.NF = P.mode == 2 ? kFinishSideScan : kFinishSide;
    P.NW = P.mode != 1 ? 2 : P.side >= 49 ? P.side : 2 * P.side - 1;          // on the minilab table's own nodes: it bends at them
    for (int c = 0; c < 3; ++c) { P.boxF[c] = lo; P.boxF[3 + c] = float(P.NF - 1) / (hi - lo); }
    add_bytes(key, P.boxF, sizeof P.boxF);
    add_bytes(key, &P.v.hdrScale, sizeof P.v.hdrScale);
    add_bytes(key, &P.v.white, sizeof P.v.white);
    add_bytes(key, &P.trust, sizeof P.trust);
    add_bytes(key, gpu_->contents(scan_rows_.base.get()), scan_rows_.n * sizeof(float));
    add_bytes(key, P.xyz2rgb, sizeof P.xyz2rgb);
    add_bytes(key, P.outm, sizeof P.outm);
    add_bytes(key, P.bwp, sizeof P.bwp);
    add_bytes(key, P.illum, sizeof P.illum);
    key += std::to_string(P.bw) + "|" + std::to_string(P.encode) + "|" + std::to_string(P.NF);
    const std::string keyW = key + "|" + params_.film.info.stock + "|" + params_.print.info.stock;
    gpu::BufferRef pb;
    const auto make = [&](uint32_t which, uint32_t n, const std::string& at, gpu::BufferRef& out) {
        if ((out = cache_->device_table(at))) return true;
        const size_t cells = size_t(n) * n * n;
        out = gpu_->alloc_persistent(cells * 32, error);
        if (!pb) pb = gpu_->upload(&P, sizeof P, error);
        if (!out || !pb) return false;
        for (const char* kernel : {"spk_print_table", "spk_print_table_trust"})
            if (!gpu_->dispatch(kernel, {gpu::Arg::buf(pb), gpu::Arg::inline_bytes(&which, 1), gpu::Arg::buf(scan_rows_.chd), gpu::Arg::buf(scan_rows_.base),
                                         gpu::Arg::buf(scan_rows_.ixs), gpu::Arg::buf(P.mode == 1 ? minilab_table_ : scan_rows_.chd), gpu::Arg::buf(m2x),
                                         gpu::Arg::buf(m2r), gpu::Arg::buf(cmax), gpu::Arg::buf(out)}, cells, error)) return false;
        cache_->keep_device_table(at, out, cells * 32);
        return true;
    };
    return make(0, P.NF, key + "|F", F) && (P.mode != 1 || make(1, P.NW, keyW + "|W", W));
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
    if (di_active_) {
        if (!print_di(cmy, out, stride, error)) return false;
        if (progress_) progress_->done = true;
        return true;
    }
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
    P.N = scan_hdr_.active ? kHdrLutSide : params_.print_render.edr_enabled && !params_.io.scan_film ? kEdrLutSide : kLutSide;
    P.NG = kGamutSide; P.trust = params_.print_render.edr_enabled && !params_.io.scan_film ? 0.5f * kTrust : kTrust;    // EDR's curve makes more of an error

    // --- the print ------------------------------------------------------------------------------
    // The negative's box: its curves' own range, and room for the grain.
    float lo, hi;
    const bool canvas = overscan_wanted();
    gpu::BufferRef film_block, weight;
    if (!negative_box(cmy, lo, hi, P.N, film_block, error)) return false;
    const gpu::BufferRef& any = scan_rows_.chd;
    gpu::BufferRef paper = any, di = any, lutA = any, lutB, lutC = any;
    bool good = true;
    for (int c = 0; c < 3; ++c) { P.boxA[c] = lo; P.boxA[3 + c] = float(P.N - 1) / (hi - lo); }
    float blo = lo, bhi = hi;                    // the scanner's: the film itself, or the paper below
    print_variants(P.v, blo);
    if (P.mode != 2) {
        if (!even_curve(baked_.print_curve_x, baked_.print_curve_y, baked_.print_curve_k, P.spanPaper, paper, good, error)) return false;
        if (!good) { declined = true; return true; }
        const float* y = floats(baked_.print_curve_y);
        blo = 1e9f; bhi = -1e9f;
        for (size_t i = 0; i < 3 * baked_.print_curve_k; ++i) { blo = std::fmin(blo, y[i]); bhi = std::fmax(bhi, y[i]); }
        if (P.mode == 1) {
            if (!ended_curve(baked_.di_curve_x, baked_.di_curve_y, di_.curve.k, P.spanDi, di, good, error) ||
                !integral_table(di_rows_, P.boxA, lutA, error, P.N)) return false;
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
        if (!integral_table(print_rows_, P.boxA, P.mode == 1 ? lutC : lutA, error, P.N)) return false;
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
    for (int c = 0; c < 3; ++c) { P.boxB[c] = blo; P.boxB[3 + c] = float(P.N - 1) / (bhi - blo); }
    if (!integral_table(scan_rows_, P.boxB, lutB, error, P.N)) return false;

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
    P.ku[0] = 1.0f;
    if (P.mode != 2) for (int c = 0; c < 3; ++c) P.illum[c] = floats(baked_.glare_illuminant)[c] / 100.0f;
    if (!params_.io.scan_film && glare.active && percent > 0.0) {
        P.glare = 1;
        P.seed = print_seed_;
        const double sigma = glare.blur > 0.0 ? glare.blur * tier_ratio() * std::sqrt(std::max(glare.amount, 0.0)) : 0.0;
        if (!glare_tile(percent, glare.roughness * percent, sigma, veil, error)) return false;
    }

    // --- the output -----------------------------------------------------------------------------
    for (int i = 0; i < 9; ++i) { P.xyz2rgb[i] = floats(baked_.xyz_to_rgb)[i]; P.outm[i] = floats(baked_.output_matrix)[i]; }
    P.encode = params_.io.output_cctf_encoding ? 1 + output_cctf_mode_ : 0;
    bool wide = false;       // a mask past the finish's own 25 reads: a pass before it
    if (const double sigma = unsharp_sigma(); sigma > 0.0 && params_.scanner.unsharp_mask[1] > 0.0) {
        wide = Blur::fir_radius(sigma) > kMaxUnsharpRadius;
        P.unsharp = wide ? 0 : 1;
        P.amount = float(params_.scanner.unsharp_mask[1]);
        half_kernel(sigma, P.ku);
    }
    gpu::BufferRef cmax = any, m2x = any, m2r = any, gamut = any, wholeF = any, wholeW = any;
    bool turned = false;      // a hue print, its gamut from a table (`spk_print_read_hue`)
    bool finished = false;    // the paper's dyes to the output's light from one table (`spk_print_read`)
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
        // SPK_PRINT_XYZ=1: `spk_print_xyz`, which goes the long way inside every group that has one such pixel.
        const bool tables = !std::getenv("SPK_PRINT_XYZ");
        // The box of the scanned densities. On a canvas not down to its holes, which are one density and go the long way:
        // the picture would be read from cells twice the size.
        float flo = blo, fhi = bhi;
        if (P.mode == 2 && canvas) {
            const float* y = floats(params_.film_render.dir_couplers.active ? baked_.coupler_curve_y : baked_.film_curve_y);
            flo = 1e9f; fhi = -1e9f;
            for (size_t i = 0; i < 3 * baked_.film_curve_k; ++i) { flo = std::fmin(flo, y[i]); fhi = std::fmax(fhi, y[i]); }
            flo -= 0.2f; fhi += 0.4f;
            const float from = flo + 0.15f;
            if (P.v.hdr) for (int c = 0; c < 3; ++c)
                if (from < P.v.hdrT[2 * c]) flo = std::fmin(flo, P.v.hdrT[2 * c] - (P.v.hdrT[2 * c] - from) * P.v.hdrT[2 * c + 1]);
        }
        // Every colour print of a colour negative takes the hue's way, its hue off too (SPK_NEGATIVE_HUE=0): a grey
        // is then the same print to the bit, which is what `negative_hue_checks.py` asks of the hue.
        turned = tables && P.mode == 0 && params_.film.info.channel_model == "color";
        finished = tables && !turned;
        if (turned) P.NG = kGamutEdgeSide;
        std::string key = (finished ? "finish" : turned ? "edges" + std::to_string(P.trust) : "gamut") + params_.io.output_color_space + (P.lightness ? "+" : "-");
        add_bytes(key, P.k, sizeof P.k);
        add_bytes(key, P.boxB, sizeof P.boxB);
        add_bytes(key, gpu_->contents(scan_rows_.chd.get()), scan_rows_.n * 3 * sizeof(float));
        add_bytes(key, gpu_->contents(scan_rows_.ixs.get()), scan_rows_.n * 3 * sizeof(float));
        if (finished && !finish_tables(P, flo, fhi, key, cmax, m2x, m2r, wholeF, wholeW, error)) return false;
        // The box: every colour the scanned dyes can make, with room for the glare.
        const std::string box_key = key + "box";
        gpu::BufferRef box = finished ? gpu::BufferRef{} : cache_->device_table(box_key);
        if (!finished) gamut = cache_->device_table(key);
        if (!finished && (!gamut || !box)) {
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
                P.boxG[3 + c] = float((P.NG - 1) / (hi3[c] - lo3[c] + 2 * room));
            }
            const size_t cells = size_t(P.NG) * P.NG * P.NG;
            gamut = gpu_->alloc_persistent(cells * 32, error);
            box = gpu_->upload_persistent(P.boxG, sizeof P.boxG, error);
            gpu::BufferRef pb = gpu_->upload(&P, sizeof P, error);
            if (!gamut || !box || !pb) return false;
            if (!gpu_->dispatch(turned ? "spk_gamut_edges" : "spk_gamut_table", {gpu::Arg::buf(pb), gpu::Arg::buf(m2x), gpu::Arg::buf(m2r), gpu::Arg::buf(cmax), gpu::Arg::buf(gamut)},
                                cells, error)) return false;
            if (!gpu_->dispatch(turned ? "spk_gamut_edges_trust" : "spk_gamut_trust", {gpu::Arg::buf(pb), gpu::Arg::buf(m2x), gpu::Arg::buf(m2r), gpu::Arg::buf(cmax), gpu::Arg::buf(gamut)},
                                cells, error)) return false;
            cache_->keep_device_table(key, gamut, cells * 32);
            cache_->keep_device_table(box_key, box, sizeof P.boxG);
        }
        if (!finished) std::memcpy(P.boxG, floats(box), sizeof P.boxG);
    }

    if (P.v.edr && canvas && !print_edr_weight(cmy, film_block, weight, error)) return false;
    Image linear;
    if (finished || turned) {
        const bool between = wide || scanner_blur_sigma() > 0.0;      // a blur of the light itself, before the finish
        // Or light the packed root ends under (2.4): a slide's HDR scan through its open holes, which the mask takes to the film beside them.
        const bool floats3 = between || (P.v.hdr && canvas) || P.v.edr;
        P.loose = floats3 ? 1 : 0;
        Image light;
        light.w = cmy.w; light.h = cmy.h; light.c = 3;
        light.buf = gpu_->alloc(floats3 ? light.bytes() : cmy.pixels() * 8, error);
        if (!light.buf) return false;
        gpu::BufferRef mask;
        if (P.mode == 0 && contrast_mask_wanted() && !print_mask(cmy, lutA, P.boxA, P.N, P.v, mask, error)) return false;
        if (!canvas) film_block = any;
        const std::vector<gpu::Arg> whole = {
            gpu::Arg::buf(cmy.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(light.buf), gpu::Arg::buf(lutA), gpu::Arg::buf(lutB), gpu::Arg::buf(lutC),
            gpu::Arg::buf(paper), gpu::Arg::buf(di), gpu::Arg::buf(wholeF), gpu::Arg::buf(P.mode == 1 ? minilab_table_ : any),
            gpu::Arg::buf(P.mode == 1 ? wholeW : wholeF), gpu::Arg::buf(veil), gpu::Arg::buf(cmax), gpu::Arg::buf(m2x), gpu::Arg::buf(m2r),
            gpu::Arg::buf(film_block), gpu::Arg::buf(mask ? mask : any)};
        const std::vector<gpu::Arg> hue = {
            gpu::Arg::buf(cmy.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(light.buf), gpu::Arg::buf(lutA), gpu::Arg::buf(lutB),
            gpu::Arg::buf(paper), gpu::Arg::buf(gamut), gpu::Arg::buf(P.hueOn ? negative_hue_layers_ : any), gpu::Arg::inline_bytes(hp, 60),
            gpu::Arg::buf(P.hueOn ? negative_hue_gamut_ : any), gpu::Arg::buf(P.hueOn ? negative_hue_map_ : any),
            gpu::Arg::buf(veil), gpu::Arg::buf(cmax), gpu::Arg::buf(m2x), gpu::Arg::buf(m2r), gpu::Arg::buf(film_block), gpu::Arg::buf(mask ? mask : any)};
        const std::string read = std::string(turned ? "spk_print_read_hue" : P.mode == 2 ? "spk_print_read_scan" : P.mode == 1 ? "spk_print_read_table" : "spk_print_read_optical") +
                                 (mask ? "_mask" : "") + (canvas ? "_canvas" : "");
        if (!gpu_->dispatch_groups(read.c_str(), turned ? hue : whole, (cmy.w + kReadW - 1) / kReadW, (cmy.h + kReadH - 1) / kReadH, kReadW, kReadH, error)) return false;
        if (P.v.edr) {
            linear = light;      // its finish is below
        } else if (floats3) {
            if ((between && !print_spatial(light, wide, error)) ||
                !gpu_->dispatch_groups(canvas ? "spk_print_finish_canvas" : "spk_print_finish_plain",
                                       {gpu::Arg::buf(light.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(out), gpu::Arg::buf(film_block)},
                                       (P.ow + 31) / 32, (P.oh + 7) / 8, 32, 8, error)) return false;
        } else {
            const auto finish = [&](uint32_t x0, uint32_t y0, uint32_t x1, uint32_t y1, bool holes) {
                if (x0 >= x1 || y0 >= y1) return true;
                PrintDirect part = P;
                part.partX = x0; part.partY = y0; part.ow = x1; part.oh = y1;
                return gpu_->dispatch_groups(holes ? "spk_print_finish16_canvas" : "spk_print_finish16",
                                             {gpu::Arg::buf(light.buf), gpu::Arg::inline_bytes(&part, 1), gpu::Arg::buf(out), gpu::Arg::buf(film_block)},
                                             (x1 - x0 + kReadW - 1) / kReadW, (y1 - y0 + kReadH - 1) / kReadH, kReadW, kReadH, error);
            };
            // Most of a canvas is out of its holes' reach, and is finished as a picture without a film edge.
            uint32_t from = 0, to = 0;
            bool columns = false;
            if (!canvas) { if (!finish(0, 0, P.ow, P.oh, false)) return false; }
            else if (!clear_of_holes(from, to, columns)) { if (!finish(0, 0, P.ow, P.oh, true)) return false; }
            else if (columns ? !finish(0, 0, from, P.oh, true) || !finish(from, 0, to, P.oh, false) || !finish(to, 0, P.ow, P.oh, true)
                             : !finish(0, 0, P.ow, from, true) || !finish(0, from, P.ow, to, false) || !finish(0, to, P.ow, P.oh, true)) return false;
        }
        light.buf = {};
        if (!P.v.edr) {
            if (!gpu_->flush(error)) return false;
            if (progress_) progress_->done = true;
            return true;
        }
    } else {
    if (!alloc_like(cmy, linear, error)) return false;
    gpu::BufferRef mask;
    if (P.mode == 0 && contrast_mask_wanted() && !print_mask(cmy, lutA, P.boxA, P.N, P.v, mask, error)) return false;
    const char* kind = mask ? (P.hueOn ? "spk_print_xyz_hue_mask" : "spk_print_xyz_optical_mask")
                     : P.mode == 2 ? "spk_print_xyz_scan" : P.mode == 1 ? "spk_print_xyz_table"
                     : P.hueOn ? "spk_print_xyz_hue" : "spk_print_xyz_optical";
    const std::string first = std::string(kind) + (canvas ? "_canvas" : "");
    if (!canvas) film_block = any;
    if (!gpu_->dispatch_groups(first.c_str(),
            {gpu::Arg::buf(cmy.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(linear.buf),
             gpu::Arg::buf(lutA), gpu::Arg::buf(lutB), gpu::Arg::buf(lutC),
             gpu::Arg::buf(paper), gpu::Arg::buf(di), gpu::Arg::buf(mask ? mask : any),
             gpu::Arg::buf(P.mode == 1 ? minilab_table_ : any),
             gpu::Arg::buf(P.hueOn ? negative_hue_layers_ : any), gpu::Arg::inline_bytes(hp, 60),
             gpu::Arg::buf(P.hueOn ? negative_hue_gamut_ : any), gpu::Arg::buf(P.hueOn ? negative_hue_map_ : any),
             gpu::Arg::buf(gamut), gpu::Arg::buf(veil),
             gpu::Arg::buf(cmax), gpu::Arg::buf(m2x), gpu::Arg::buf(m2r), gpu::Arg::buf(film_block)},
            (cmy.w + 31) / 32, (cmy.h + 7) / 8, 32, 8, error)) return false;
    }
    if ((wide || scanner_blur_sigma() > 0.0) && !print_spatial(linear, wide, error)) return false;
    if (P.v.edr) {     // and the pixels its curve cannot be read for (`print_doubtful`)
        const uint32_t room = uint32_t(size_t(P.ow) * P.oh / 256 + 64), none = 0;
        gpu::BufferRef doubt = gpu_->alloc((size_t(room) + 1) * sizeof(uint32_t), error);
        if (!doubt) return false;
        std::memcpy(gpu_->contents(doubt.get()), &none, sizeof none);
        if (!gpu_->dispatch_groups(canvas ? "spk_print_finish_edr_canvas" : "spk_print_finish_edr",
                {gpu::Arg::buf(linear.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(out), gpu::Arg::buf(baked_.edr_lut),
                 gpu::Arg::buf(doubt), gpu::Arg::inline_bytes(&room, 1), gpu::Arg::buf(film_block), gpu::Arg::buf(canvas ? weight : any)},
                (P.ow + 31) / 32, (P.oh + 7) / 8, 32, 8, error) || !gpu_->flush(error)) return false;
        linear = Image{};
        if (!print_doubtful(cmy, gpu::Arg::inline_bytes(&P, 1), doubt, room, P.glare != 0, veil, film_block, canvas ? weight : any, out,
                            declined, error)) return false;
    } else {
        if (!gpu_->dispatch_groups(canvas ? "spk_print_finish_canvas" : "spk_print_finish_plain",
                {gpu::Arg::buf(linear.buf), gpu::Arg::inline_bytes(&P, 1), gpu::Arg::buf(out), gpu::Arg::buf(film_block)},
                (P.ow + 31) / 32, (P.oh + 7) / 8, 32, 8, error) || !gpu_->flush(error)) return false;
    }
    if (progress_) progress_->done = true;
    return true;
}

}  // namespace spk
