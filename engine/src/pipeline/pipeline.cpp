#include "pipeline.hpp"
#include "timer.hpp"
#include "halation_psf.hpp"
#ifndef __APPLE__
#include "windows_unported.hpp"
#endif

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <functional>
#include <mutex>
#include <thread>

namespace spk {

// --- the two matrix conventions the kernels use, named so they cannot be
// confused again.
//
// The transferred MSL kernels do not agree with each other, and both spellings
// are correct for the Python call site each came from:
//
//   `spk_tc_b`, `spk_cam16ucs_compress`   out[i] = sum_j m[3i + j] * x[j]
//        -- plain row-major M. Their Python callers pass a matrix that has
//           already been transposed once (`tc_b_matrix` returns
//           `RGB_to_XYZ(eye).T`), so what arrives is plain M.
//
//   `spk_matmul3`, `spk_cctf_encode_matrix`   out[i] = sum_j m[3j + i] * x[j]
//        -- M **transposed**. Their Python callers pass `XYZ_to_RGB(eye)` and
//           `RGB_to_RGB(eye, cs, cs)` straight through, and evaluating those
//           on the identity yields M.T, not M.
//
// Getting this wrong is not a crash and not obviously wrong on screen: it
// shifted the red channel's mean by +0.14 and the blue's by -0.08, which looks
// like a grading decision. Hence two named helpers instead of a comment.
//
// These two live at namespace scope rather than in the anonymous namespace
// below because `spk_output_transform` marshals the same CAM16 block out over
// the ABI and calls them from `engine.cpp` -- one definition of the
// orientation, not two (pipeline.hpp declares them).
void row_major(const Mat3& m, double out[9]) { m.to_row_major(out); }
void transposed(const Mat3& m, double out[9]) { m.transposed().to_row_major(out); }

uint32_t cctf_mode_for(const std::string& cs) {
    if (cs == "sRGB" || cs == "Display P3") return 0;
    if (cs == "ProPhoto RGB") return 1;
    if (cs == "Adobe RGB (1998)") return 2;
    if (cs == "ITU-R BT.709" || cs == "ITU-R BT.2020") return 3;
    return 4;
}

namespace {

constexpr double kMidgray = 0.184;
// RFC-015 §2.3's four intents. `s_hi` and `s_lo` are how far past mid-grey a
// frame may sit before the protect modes act; §2.4 would take them from the
// stock's own shoulder and toe, which needs a calibration set this RFC does
// not have, so v1 uses fixed stops.
constexpr double kProtectHighlightsStops = 2.5;
constexpr double kProtectShadowsStops = 3.5;
constexpr double kProtectHighlightsClampEv = 3.0;   // EV_h is at least EV_b - 3
constexpr double kProtectShadowsClampEv = 2.0;      // EV_s is at most EV_b + 2
// The floor under the sample before any logarithm: twelve stops below
// mid-grey, which no real frame's shadow is and every black border is.
constexpr double kMeterFloor = kMidgray / 4096.0;
// `model/grain.MIN_EFFECTIVE_BLUR_SIGMA` -- a Gaussian narrower than this is
// numerically the identity, so the pass is skipped rather than paid for.
constexpr double kMinEffectiveBlurSigma = 0.4;

void fill3(double dst[3], double v) { dst[0] = dst[1] = dst[2] = v; }

// --- the meter's arithmetic, on the cores there are ------------------------------------------------
//
// The meter reads 1.7 million doubles seven ways, and on one core that was 55 to 100 ms of an opened
// photograph's first picture, more than the picture (2026-12-27). What is spread over the cores is
// each sample's own logarithm or weight; the sums are still taken in the frame's order. Of 42 meters
// (7 of 6 frames) 41 are the plain loops' to the last bit and one is off by that bit, 4e-16 EV.
void spread(size_t n, const std::function<void(size_t, size_t)>& run) {
    const size_t cores = n < 65536 ? 1 : std::min<size_t>(std::max(1u, std::thread::hardware_concurrency()), 12);
    const size_t each = (n + cores - 1) / cores;
    std::vector<std::thread> others;
    for (size_t i = 1; i < cores; ++i)
        others.emplace_back([&run, i, each, n] { run(std::min(n, i * each), std::min(n, (i + 1) * each)); });
    run(0, std::min(n, each));
    for (std::thread& t : others) t.join();
}

// The values at these 0-based ranks of the sorted sample. A double's bits, turned so that they count
// up with it, put it in one of 65,536 bins; only the bins the ranks fall in are looked at again.
std::vector<double> at_ranks(const std::vector<double>& v, const std::vector<size_t>& ranks) {
    constexpr size_t kBins = 65536;
    const auto bin = [](double d) {
        uint64_t b;
        std::memcpy(&b, &d, sizeof b);
        return size_t((b >> 63 ? ~b : b | (uint64_t(1) << 63)) >> 48);
    };
    std::mutex lock;
    std::vector<size_t> count(kBins, 0);
    spread(v.size(), [&](size_t from, size_t to) {
        std::vector<uint32_t> mine(kBins, 0);
        for (size_t i = from; i < to; ++i) ++mine[bin(v[i])];
        std::lock_guard<std::mutex> guard(lock);
        for (size_t b = 0; b < kBins; ++b) count[b] += mine[b];
    });
    std::vector<size_t> where, before;
    for (size_t k : ranks) {
        size_t b = 0, below = 0;
        while (below + count[b] <= k) below += count[b++];
        where.push_back(b);
        before.push_back(below);
    }
    std::vector<uint8_t> wanted(kBins, 0);
    for (size_t b : where) wanted[b] = 1;
    std::vector<std::vector<double>> held(kBins);
    spread(v.size(), [&](size_t from, size_t to) {
        std::vector<std::pair<size_t, double>> mine;
        for (size_t i = from; i < to; ++i) if (const size_t b = bin(v[i]); wanted[b]) mine.emplace_back(b, v[i]);
        std::lock_guard<std::mutex> guard(lock);
        for (const auto& [b, d] : mine) held[b].push_back(d);
    });
    std::vector<double> out;
    for (size_t q = 0; q < ranks.size(); ++q) {
        std::vector<double>& h = held[where[q]];
        const auto at = h.begin() + long(ranks[q] - before[q]);
        std::nth_element(h.begin(), at, h.end());
        out.push_back(*at);
    }
    return out;
}

// The centre-weighted grid: a Gaussian falloff from the centre, sigma 0.2 of the long edge.
std::vector<double> centre_weights(uint32_t sh, uint32_t sw) {
    const double m_edge = double(std::max(sh, sw));
    const double norm_h = double(sh) / m_edge, norm_w = double(sw) / m_edge;
    constexpr double sigma = 0.2;
    std::vector<double> xs(sw), ys(sh), w(size_t(sh) * sw);
    for (size_t j = 0; j < sw; ++j) xs[j] = (double(j) / double(sw) - 0.5) * norm_w;
    for (size_t i = 0; i < sh; ++i) ys[i] = (double(i) / double(sh) - 0.5) * norm_h;
    spread(w.size(), [&](size_t from, size_t to) {
        for (size_t q = from; q < to; ++q) {
            const size_t i = q / sw, j = q % sw;
            w[q] = std::exp(-(xs[j] * xs[j] + ys[i] * ys[i]) / (2.0 * sigma * sigma));
        }
    });
    return w;
}

// The (K, 3) axis and its reciprocal steps, for an axis that is *not* a scaled
// log-exposure -- grain's density axis. `interp_tables`'s `1/dx` with 0 where
// the axis repeats, which is what `fast_interp` does.
void axis_and_inv(const Vec& axis, size_t k, Vec& inv) {
    inv.assign((k - 1) * 3, 0.0);
    for (size_t i = 0; i + 1 < k; ++i)
        for (int c = 0; c < 3; ++c) {
            const double dx = axis[3 * (i + 1) + size_t(c)] - axis[3 * i + size_t(c)];
            inv[3 * i + size_t(c)] = dx != 0.0 ? 1.0 / dx : 0.0;
        }
}

}  // namespace


uint32_t Pipeline::fresh_seed() {
    // splitmix64, so the stochastic grain sampler gets a fresh realisation per
    // render without pulling in a platform RNG. The seeded sampler
    // (`grain_sampler = "exact"`) does not come through here at all.
    rng_state_ += 0x9E3779B97F4A7C15ull;
    uint64_t z = rng_state_;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    z = z ^ (z >> 31);
    return uint32_t(z & 0xFFFFFFFFu);
}

void Pipeline::set_source_long_edge(uint32_t long_edge, uint32_t frame_long_edge) {
    if (long_edge == 0) return;
    source_long_edge_ = long_edge;
    if (frame_long_edge > 0) frame_long_edge_ = frame_long_edge;
    const double long_mm = overscan_wanted() ? overscan_gate_long_mm() : params_.camera.film_format_mm;
    pixel_size_um_ = long_mm * 1000.0 / double(long_edge);
}

bool Pipeline::alloc_like(const Image& img, Image& out, std::string& error) {
    out.h = img.h; out.w = img.w; out.c = img.c;
    out.buf = gpu_->alloc(img.bytes(), error);
    return static_cast<bool>(out.buf);
}

// ---------------------------------------------------------------------------
// build
// ---------------------------------------------------------------------------

bool Pipeline::build(const Params& params, std::string& error) {
    params_ = params;
    const Profile& film = params_.film;
    const Profile& print = params_.print;

#ifndef __APPLE__
    // Keep upstream's default path intact while its new effects await a
    // Windows implementation. Refuse before allocating buffers or rendering
    // a partial result; never silently drop a requested effect.
    if (const char* unported = windows_unported_error(params_)) {
        error = unported;
        return false;
    }
#endif

    // Configurations this build does not implement. The Python core could
    // return None from a node body and let the dispatcher run the numba
    // reference; there is no reference here, so an unsupported configuration
    // must be refused loudly rather than silently rendered differently.
    // RFC-023 §9.2's validity rule, held at the render as well as in the Fit:
    // the two knees must not cross, because the gap between them is the
    // identity core. A client that sends a crossed pair gets a refusal, not a
    // curve that silently picks one branch.
    if (const SceneLatitudeParams& sl = params_.camera.scene_latitude;
        sl.active && sl.highlight_room > 0.0 && sl.shadow_room > 0.0 &&
        !(sl.shadow_knee < sl.highlight_knee)) {
        error = "scene latitude: the shadow knee must lie below the highlight knee";
        return false;
    }
    if (params_.settings.rgb_to_raw_method != "hanatos2025") {
        error = "rgb_to_raw_method '" + params_.settings.rgb_to_raw_method +
                "' is not implemented by the native engine (only hanatos2025)";
        return false;
    }
    if (params_.settings.use_enlarger_lut || params_.settings.use_scanner_lut) {
        error = "the enlarger/scanner LUT approximations are not implemented by the native "
                "engine; it always evaluates the exact spectral integral";
        return false;
    }
    // API-SPEC §21.5: the camera's diffusion filter is the lens pass's on the
    // source (`lens.cpp`, `lens_source`); the enlarger's stays refused.
    if (params_.enlarger.diffusion_filter.active) {
        error = "the enlarger's diffusion filter is not implemented by the native engine";
        return false;
    }
    if (params_.camera.diffusion_filter.active) {
        diffusion::Psf psf;
        if (!diffusion::build_psf(params_.camera.diffusion_filter, psf, error)) return false;
    }
    if (params_.io.crop || params_.io.upscale_factor != 1.0) {
        error = "the legacy io.crop / io.upscale_factor path is not implemented by the native "
                "engine; use io.geometry";
        return false;
    }
    if (params_.settings.grain_sampler != "exact" && params_.settings.grain_sampler != "stochastic") {
        error = "grain_sampler '" + params_.settings.grain_sampler + "' is not implemented "
                "by the native engine (only exact and stochastic)";
        return false;
    }
    if (!colour_->known_cctf(params_.io.output_color_space) ||
        !colour_->has_colourspace(params_.io.output_color_space)) {
        error = "output colour space '" + params_.io.output_color_space + "' is not baked into "
                "this build";
        return false;
    }
    if (!colour_->has_colourspace(params_.io.input_color_space)) {
        error = "input colour space '" + params_.io.input_color_space + "' is not baked into "
                "this build";
        return false;
    }

    // --- the transfer-function modes, as `shaders/nodes.metal` numbers them.
    // `cctf_mode_for` and not a local lambda: the app's output transform asks
    // the same question about both ends of its own conversion, and one
    // definition is what keeps the two answers from drifting.
    input_cctf_mode_ = cctf_mode_for(params_.io.input_color_space);
    output_cctf_mode_ = cctf_mode_for(params_.io.output_color_space);

    // --- the spectral upsampling LUT -------------------------------------
    if (!film_sensitivity(*colour_, *blob_, film, params_.camera, film_sensitivity_, error)) return false;
    {
        // What the film's edge sees: the edge printer, the fog and the date
        // back never pass the lens, so not its colour filter either.
        CameraParams bare = params_.camera;
        bare.filter.clear();
        if (!film_sensitivity(*colour_, *blob_, film, bare, film_sensitivity_edge_, error)) return false;
    }
    {
        const Vec* lut = nullptr;
        size_t side = 0;
        if (!cache_->tc_lut(*colour_, *blob_, film, params_.settings,
                            params_.io.input_gamut_compress, film_sensitivity_, lut, side, error))
            return false;
        baked_.tc_lut_side = side;
        baked_.tc_lut = gpu_->upload_persistent_f32(lut->data(), lut->size(), error);
        if (!baked_.tc_lut) return false;
        tc_lut_host_ = *lut;
    }
    {
        Mat3 m;
        if (!tc_b_matrix(*colour_, *blob_, params_.io.input_color_space,
                         film.info.reference_illuminant, m, error)) return false;
        tc_b_host_ = m;
        double row[9];
        row_major(m, row);   // spk_tc_b's convention
        baked_.tc_b_matrix = gpu_->upload_persistent_f32(row, 9, error);
        if (!baked_.tc_b_matrix) return false;
    }
    // The auto-exposure meter's luminance: `RGB_to_XYZ(image, cs)` with no
    // illuminant adaptation, exactly as `autoexposure._luminance_y` calls it.
    if (!colour_->matrix_RGB_to_XYZ(params_.io.input_color_space, nullptr, "CAT02",
                                    rgb_to_xyz_ae_, error)) return false;

    // --- scan_hdr: a slide's HDR scan (core/scan_hdr.hpp) ------------------
    // 2026-11-06 (PRD/HDR-PORT-PLAN D4). The curves the
    // develop reads, and the scan's table, for a positive film scanned with a
    // headroom or the stretch; otherwise inactive and every table below is the
    // film's own, so a session without the fields builds today's pipeline.
    scan_hdr_ = ScanHdrModel{};
    if (params_.io.scan_film && film.info.is_positive() &&
        (params_.io.scan_hdr_stretch || params_.io.scan_hdr_headroom > 1.0)) {
        ScanHdrModel m;
        m.active = true;
        m.stretch = params_.io.scan_hdr_stretch;
        m.headroom = params_.io.scan_hdr_headroom;
        m.output_scale = params_.io.scan_hdr_output_scale;
        // The scanner's integral on one pixel, with the constants the scan
        // below bakes for the GPU (the same illuminant and normalisation: with
        // `scan_film` the scanned profile is the film and its illuminant the
        // film's viewing one, exactly as the scanner block below chooses).
        Vec illum;
        if (!standard_illuminant(*colour_, *blob_, film.info.viewing_illuminant, illum, error)) return false;
        const Vec& cmfs = colour_->cmfs_1931_2deg();
        double norm = 0.0;
        for (size_t i = 0; i < illum.size(); ++i) norm += illum[i] * cmfs[3 * i + 1];
        SpectralConstants sc;
        prepare_spectral_constants(film.data.channel_density, film.data.base_density, illum, cmfs, norm, sc);
        const ScanXYZ scan_xyz = [](const double cmy[3], const void* ctx, double xyz[3]) {
            const SpectralConstants& k = *static_cast<const SpectralConstants*>(ctx);
            xyz[0] = xyz[1] = xyz[2] = 0.0;
            for (size_t l = 0; l < kNumWavelengths; ++l) {
                double d = k.base_density[l];
                for (int c = 0; c < 3; ++c) d += cmy[c] * k.channel_density[3 * l + size_t(c)];
                const double t = std::exp2(-d * 3.321928094887362);
                for (int c = 0; c < 3; ++c) xyz[c] += t * k.illum_x_sens[3 * l + size_t(c)];
            }
        };
        if (!scan_hdr_lift(film.normalized_curves, scan_xyz, &sc, m, error)) return false;
        if (!scan_hdr_shift(film.data.log_exposure, film.normalized_curves, m, error)) return false;
        scan_hdr_ = std::move(m);
    }
    const Vec& film_curves = scan_hdr_.active ? scan_hdr_.develop : film.normalized_curves;

    // --- film density curves ---------------------------------------------
    const size_t k = film.data.n_exposure;
    double gamma[3];
    fill3(gamma, params_.film_render.density_curve_gamma);
    {
        InterpTables t;
        build_interp_tables(film.data.log_exposure, gamma, film_curves, t);
        baked_.film_curve_k = t.k;
        baked_.film_curve_x = gpu_->upload_persistent_f32(t.x.data(), t.x.size(), error);
        baked_.film_curve_inv = gpu_->upload_persistent_f32(t.inv.data(), t.inv.size(), error);
        baked_.film_curve_y = gpu_->upload_persistent_f32(t.y.data(), t.y.size(), error);
        if (!baked_.film_curve_x || !baked_.film_curve_inv || !baked_.film_curve_y) return false;
    }

    // --- DIR couplers -----------------------------------------------------
    if (params_.film_render.dir_couplers.active) {
        double matrix[9];
        dir_couplers_matrix(params_.film_render.dir_couplers, matrix);
        Vec curves0;
        density_curves_before_dir_couplers(film_curves, film.data.log_exposure, matrix,
                                           film.info.is_positive(), curves0);
        InterpTables t;
        build_interp_tables(film.data.log_exposure, gamma, curves0, t);
        baked_.coupler_curve_x = gpu_->upload_persistent_f32(t.x.data(), t.x.size(), error);
        baked_.coupler_curve_inv = gpu_->upload_persistent_f32(t.inv.data(), t.inv.size(), error);
        baked_.coupler_curve_y = gpu_->upload_persistent_f32(t.y.data(), t.y.size(), error);
        baked_.coupler_matrix = gpu_->upload_persistent_f32(matrix, 9, error);
        baked_.coupler_dmax = gpu_->upload_persistent_f32(film.density_max, 3, error);
        const double shift[1] = {0.0};   // high_exposure_couplers_shift, unused today
        baked_.coupler_shift = gpu_->upload_persistent_f32(shift, 1, error);
        if (!baked_.coupler_curve_x || !baked_.coupler_matrix || !baked_.coupler_dmax ||
            !baked_.coupler_shift) return false;
    }

    // --- grain -------------------------------------------------------------
    if (params_.film_render.grain.active && params_.film_render.grain.sublayers_active) {
        if (film.data.density_curves_layers.empty()) {
            error = "film profile '" + film.info.stock + "' has no density_curves_layers, which "
                    "the sub-layer grain model needs";
            return false;
        }
        // The axis is the normalised curve itself, negated for positive film
        // because the reference negates both the axis and the query to keep
        // `np.interp`'s increasing-x requirement.
        Vec axis = film.normalized_curves;
        if (film.info.is_positive()) for (double& v : axis) v = -v;
        Vec inv;
        axis_and_inv(axis, k, inv);
        // ylay[k][ch * 3 + sl] from density_curves_layers[k][sl][ch].
        Vec ylay(k * 9, 0.0);
        for (size_t i = 0; i < k; ++i)
            for (size_t sl = 0; sl < 3; ++sl)
                for (size_t ch = 0; ch < 3; ++ch)
                    ylay[i * 9 + ch * 3 + sl] = film.data.density_curves_layers[i * 9 + sl * 3 + ch];
        baked_.grain_xa = gpu_->upload_persistent_f32(axis.data(), axis.size(), error);
        baked_.grain_inv = gpu_->upload_persistent_f32(inv.data(), inv.size(), error);
        baked_.grain_ylay = gpu_->upload_persistent_f32(ylay.data(), ylay.size(), error);
        uint32_t streams[9];
        const uint32_t base_seed[3] = {0, 1, 2};
        for (uint32_t ch = 0; ch < 3; ++ch)
            for (uint32_t sl = 0; sl < 3; ++sl) streams[ch * 3 + sl] = base_seed[ch] + sl * 10;
        baked_.grain_streams = gpu_->upload_persistent_u32(streams, 9, error);
        if (!baked_.grain_xa || !baked_.grain_inv || !baked_.grain_ylay || !baked_.grain_streams)
            return false;
    }

    // --- RFC-028: the Digital Intermediate --------------------------------
    // It replaces the paper exactly as `scan_film` does, and `scan_film` wins.
    // A positive has no mask and no paper, so the switch means nothing there.
    di_active_ = params_.io.digital_intermediate && !params_.io.scan_film && !film.info.is_positive();
    minilab_active_ = false;
    minilab_table_ = {};
    minilab_range_[0] = 1e9f; minilab_range_[1] = -1e9f;
    // On every backend since spk_minilab was ported to Vulkan (spk_minilab.comp,
    // tests/gpu_vulkan_minilab.cpp): the catalogued pairs print through their table as on the Mac.
    if (!std::getenv("SPK_V2_REFERENCE_OPTICAL") && !di_active_ && !params_.io.scan_film &&
        !film.info.is_positive() && film.info.channel_model != "monochrome") {
        const std::string key = "minilab|" + film.info.stock + "|" + print.info.stock + "|" + params_.io.output_color_space;
        SetupCache::MinilabHeld held;
        bool have = cache_->minilab_held(key, held);
        if (have && held.side) have = static_cast<bool>(minilab_table_ = cache_->device_table(key));
        if (!have) {
            MinilabTable table;
            if (!cache_->minilab().load(film.info.stock, print.info.stock, params_.io.output_color_space, table, error)) return false;
            held = SetupCache::MinilabHeld{};
            held.side = table.side;
            if (table.side) {
                minilab_table_ = gpu_->upload_persistent(table.values.data(), table.values.size() * sizeof(float), error);
                if (!minilab_table_) return false;
                std::copy(table.lo, table.lo + 3, held.lo);
                std::copy(table.inv_span, table.inv_span + 3, held.inv_span);
                held.least = held.most = table.values.front();
                for (float v : table.values) { held.least = std::fmin(held.least, v); held.most = std::fmax(held.most, v); }
                cache_->keep_device_table(key, minilab_table_, table.values.size() * sizeof(float));
            }
            cache_->keep_minilab(key, held);
        }
        if (held.side) {
            minilab_side_ = held.side;
            std::copy(held.lo, held.lo + 3, minilab_lo_);
            std::copy(held.inv_span, held.inv_span + 3, minilab_inv_);
            minilab_range_[0] = held.least; minilab_range_[1] = held.most;
            minilab_active_ = true;
        }
    }
    if (di_active_ || minilab_active_) {
        if (!di_constants(*colour_, *blob_, params_, tc_lut_host_, baked_.tc_lut_side, tc_b_host_,
                          film_sensitivity_, di_, error, minilab_active_ && !di_active_)) return false;
        const Vec zero(kNumWavelengths, 0.0);
        baked_.di_chd = gpu_->upload_persistent_f32(di_.chd.data(), di_.chd.size(), error);
        baked_.di_zero_base = gpu_->upload_persistent_f32(zero.data(), zero.size(), error);
        baked_.di_ixs = gpu_->upload_persistent_f32(di_.ixs.data(), di_.ixs.size(), error);
        baked_.di_curve_x = gpu_->upload_persistent_f32(di_.curve.x.data(), di_.curve.x.size(), error);
        baked_.di_curve_inv = gpu_->upload_persistent_f32(di_.curve.inv.data(), di_.curve.inv.size(), error);
        baked_.di_curve_y = gpu_->upload_persistent_f32(di_.curve.y.data(), di_.curve.y.size(), error);
        if (!baked_.di_chd || !baked_.di_zero_base || !baked_.di_ixs || !baked_.di_curve_x ||
            !baked_.di_curve_inv || !baked_.di_curve_y) return false;
        if (!spectral_rows(di_.chd, zero, di_.ixs, di_rows_, error)) return false;
    }

    // --- print curves -------------------------------------------------------
    Vec print_curves_host;   // the paper's range, for `negative_hue_` below
    if (!params_.io.scan_film && !di_active_) {
        Vec morphed;
        if (!print_curves_morph(print.data.log_exposure, print.data.model,
                                params_.print_render.density_curves_morph,
                                print.info.is_positive(), morphed, error)) return false;
        double one[3];
        fill3(one, 1.0);
        InterpTables t;
        build_interp_tables(print.data.log_exposure, one, morphed, t);
        baked_.print_curve_k = t.k;
        baked_.print_curve_x = gpu_->upload_persistent_f32(t.x.data(), t.x.size(), error);
        baked_.print_curve_inv = gpu_->upload_persistent_f32(t.inv.data(), t.inv.size(), error);
        baked_.print_curve_y = gpu_->upload_persistent_f32(t.y.data(), t.y.size(), error);
        if (!baked_.print_curve_x || !baked_.print_curve_inv || !baked_.print_curve_y) return false;
        print_curves_host = std::move(morphed);
    }

    // --- the scanner's spectral integral and its illuminant ----------------
    {
        const Profile& scanned = params_.io.scan_film ? film : print;
        const std::string illum_name = params_.io.scan_film ? film.info.viewing_illuminant
                                                            : print.info.viewing_illuminant;
        Vec illum;
        if (!standard_illuminant(*colour_, *blob_, illum_name, illum, error)) return false;
        const Vec& cmfs = colour_->cmfs_1931_2deg();
        double norm = 0.0;
        for (size_t i = 0; i < illum.size(); ++i) norm += illum[i] * cmfs[3 * i + 1];
        SpectralConstants sc;
        prepare_spectral_constants(scanned.data.channel_density, scanned.data.base_density,
                                   illum, cmfs, norm, sc);
        baked_.scan_chd = gpu_->upload_persistent_f32(sc.channel_density.data(), sc.channel_density.size(), error);
        baked_.scan_base = gpu_->upload_persistent_f32(sc.base_density.data(), sc.base_density.size(), error);
        baked_.scan_ixs = gpu_->upload_persistent_f32(sc.illum_x_sens.data(), sc.illum_x_sens.size(), error);
        if (!baked_.scan_chd || !baked_.scan_base || !baked_.scan_ixs) return false;
        if (!spectral_rows(sc.channel_density, sc.base_density, sc.illum_x_sens, scan_rows_, error)) return false;
        if (scan_hdr_.active) {
            double table[6];
            scan_hdr_scan_table(scan_hdr_, table);
            baked_.scan_hdr_table = gpu_->upload_persistent_f32(table, 6, error);
            if (!baked_.scan_hdr_table) return false;
            const double k = scan_hdr_.output_scale;
            const double diag[9] = {k, 0, 0, 0, k, 0, 0, 0, k};
            baked_.scan_hdr_scale = gpu_->upload_persistent_f32(diag, 9, error);
            if (!baked_.scan_hdr_scale) return false;
        }

        // The glare's tint is the viewing illuminant's own XYZ.
        double illum_xyz[3] = {0, 0, 0};
        for (size_t i = 0; i < illum.size(); ++i)
            for (int c = 0; c < 3; ++c) illum_xyz[c] += illum[i] * cmfs[3 * i + size_t(c)];
        for (int c = 0; c < 3; ++c) illum_xyz[c] /= norm;
        baked_.glare_illuminant = gpu_->upload_persistent_f32(illum_xyz, 3, error);
        if (!baked_.glare_illuminant) return false;

        // XYZ -> RGB, adapted to the scan illuminant, evaluated once.
        double illum_xy[2];
        Colour::XYZ_to_xy(illum_xyz, illum_xy);
        Mat3 m;
        if (!colour_->matrix_XYZ_to_RGB(params_.io.output_color_space, illum_xy, "CAT02", m, error))
            return false;
        double row[9];
        transposed(m, row);   // spk_matmul3's convention
        baked_.xyz_to_rgb = gpu_->upload_persistent_f32(row, 9, error);
        if (!baked_.xyz_to_rgb) return false;

        // --- the print's hue, from the negative (core/negative_hue.hpp) ------
        // Every colour negative printed on a colour paper that no calibrated
        // table covers. `SPK_V2_REFERENCE_OPTICAL` stays what the parity
        // harnesses mean by it: the optical print and nothing else.
        // `SPK_NEGATIVE_HUE=0` is the same for this node alone, and `=force`
        // puts it in a catalogued pair's place (the comparison with its table).
        negative_hue_active_ = false;
        // On every backend since spk_negative_hue was ported to Vulkan (spk_negative_hue.comp,
        // tests/gpu_vulkan_negative_hue.cpp); off Apple it runs as its own node after the unfused
        // optical print (`print_spectral`), on the Mac inside `spk_print_fused`.
        {
            const char* sw = std::getenv("SPK_NEGATIVE_HUE");
            const bool off = !params_.io.negative_hue_correction || std::getenv("SPK_V2_REFERENCE_OPTICAL") ||
                             (sw && std::string(sw) == "0");
            const bool force = !off && sw && std::string(sw) == "force";
            if (force && minilab_active_) { minilab_active_ = false; minilab_table_ = {}; }
            // A colour negative on a colour paper, said positively: a black-and-white stock is
            // "bw" here, three layers that record one thing, and has no hue to read.
            std::string hue_error;
            if (!off && !minilab_active_ && !di_active_ && !params_.io.scan_film &&
                !film.info.is_positive() && !print.info.is_positive() &&
                film.info.channel_model == "color" && print.info.channel_model == "color" &&
                // A film this cannot be set up for prints as it always did: the optical print is
                // a complete picture, and a refinement that cannot run is not a reason to refuse it.
                negative_hue_constants(*colour_, *blob_, params_, tc_lut_host_, baked_.tc_lut_side, tc_b_host_,
                                       sc, illum_xy, print_curves_host, negative_hue_, hue_error)) {
                const NegativeHue& nh = negative_hue_;
                negative_hue_layers_ = gpu_->upload_persistent_f32(nh.layers.data(), nh.layers.size(), error);
                negative_hue_gamut_ = gpu_->upload_persistent_f32(nh.gamut.data(), nh.gamut.size(), error);
                negative_hue_map_ = gpu_->upload_persistent_f32(nh.map.data(), nh.map.size(), error);
                if (!negative_hue_layers_ || !negative_hue_gamut_ || !negative_hue_map_) return false;
                negative_hue_active_ = true;
            }
        }
    }

    // --- the output transfer function's near-identity matrix ---------------
    {
        Mat3 m;
        if (!colour_->matrix_RGB_to_RGB(params_.io.output_color_space, params_.io.output_color_space,
                                        "", m, error)) return false;
        double row[9];
        transposed(m, row);   // spk_cctf_encode_matrix's convention
        baked_.output_matrix = gpu_->upload_persistent_f32(row, 9, error);
        if (!baked_.output_matrix) return false;
    }

    // EDR is applied to the completed linear print scan immediately before
    // CCTF encoding. Each print profile carries its measured native-Y ->
    // extended-Y table. No table means no calibrated EDR; never substitute
    // another paper.
    if (params_.print_render.edr_enabled && !params_.io.scan_film && !di_active_) {
        const EdrToneMap& edr = params_.print.data.edr_tone_map;
        if (!edr.available()) {
            error = "print profile '" + params_.print.info.stock + "' has no calibrated EDR tone map";
            return false;
        }
        Mat3 m;
        if (!colour_->matrix_RGB_to_XYZ(params_.io.output_color_space, nullptr, "CAT02", m, error))
            return false;
        const double span = edr.domain_log2_y[1] - edr.domain_log2_y[0];
        const double p[8] = {
            m.m[1][0], m.m[1][1], m.m[1][2],
            edr.domain_log2_y[0], 1.0 / span,
            edr.toe_y, edr.shoulder_y,
            double(edr.target_log2_y.size()),
        };
        baked_.edr_params = gpu_->upload_persistent_f32(p, 8, error);
        baked_.edr_lut = gpu_->upload_persistent_f32(edr.target_log2_y.data(),
                                                     edr.target_log2_y.size(), error);
        if (!baked_.edr_params || !baked_.edr_lut) return false;
    }

    // --- CAM16-UCS ---------------------------------------------------------
    const GamutCompressSpec& og = params_.io.output_gamut_compress;
    if (og.algorithm != "off") {
        if (og.algorithm != "cam16ucs") {
            error = "output gamut compression '" + og.algorithm + "' is not implemented by the "
                    "native engine (only cam16ucs and off)";
            return false;
        }
        const Cam16Setup* cached = nullptr;
        if (!cache_->cam16(*colour_, params_.io.output_color_space, cached, error)) return false;
        cam16_ = *cached;
        double m2x[9], m2r[9];
        row_major(cam16_.m_to_xyz, m2x);   // spk_cam16ucs_compress's convention
        row_major(cam16_.m_to_rgb, m2r);
        baked_.cam16_m2x = gpu_->upload_persistent_f32(m2x, 9, error);
        baked_.cam16_m2r = gpu_->upload_persistent_f32(m2r, 9, error);
        baked_.cam16_cmax = gpu_->upload_persistent_f32(cam16_.c_max_table.data(),
                                                        cam16_.c_max_table.size(), error);
        baked_.cam16_nl = cam16_.l_grid.size();
        baked_.cam16_nh = cam16_.h_grid.size();
        // `scan_hdr`'s HDR rendition keeps the gamut's chroma compression and drops its lightness
        // roll-off: that roll-off is the SDR picture's way to white, and the rendition's white is
        // above it. Below the roll-off's threshold (Ln 0.7 of white) the two are the same. One
        // flag, read by both the fused `spk_xyz_cam16_compress` (the Mac's path) and the unfused
        // `spk_cam16ucs_compress` (`meta[3]` in each).
        baked_.cam16_lightness = og.lightness_compression_active && !(scan_hdr_.active && !scan_hdr_.stretch);
        const double consts[22] = {
            cam16_.F_L, cam16_.N_bb, cam16_.N_cb, cam16_.n, cam16_.z, cam16_.A_w, cam16_.c, cam16_.N_c,
            cam16_.l_grid.front(), cam16_.l_grid.back(),
            cam16_.h_grid.front(), cam16_.h_grid[1] - cam16_.h_grid[0],
            og.knee[0], og.knee[1], og.knee[2],
            og.lightness_compression_active ? og.lightness_compression[0] : 0.0,
            og.lightness_compression_active ? og.lightness_compression[1] : 1.0,
            og.lightness_compression_active ? og.lightness_compression[2] : 1.0,
            cam16_.white_Jp, cam16_.D_rgb[0], cam16_.D_rgb[1], cam16_.D_rgb[2],
        };
        baked_.cam16_k = gpu_->upload_persistent_f32(consts, 22, error);
        if (!baked_.cam16_m2x || !baked_.cam16_m2r || !baked_.cam16_cmax || !baked_.cam16_k)
            return false;
    }

    // --- the black/white scanner references --------------------------------
    bw_active_ = params_.scanner.black_correction || params_.scanner.white_correction;
    if (bw_active_) {
        // `_remove_sRGB_cctf`: the levels are given in sRGB code values, and
        // the correction line works in linear light.
        black_level_ = colour_->cctf_decode(params_.scanner.black_level, "sRGB");
        white_level_ = colour_->cctf_decode(params_.scanner.white_level, "sRGB");
    }

    // The node count the frontend's progress bar divides by. Counted the same
    // way as `len(pipe._topology)`: the nodes that survive pruning.
    node_count_ = 0;
    node_count_ += 1;                                                    // input_cast
    node_count_ += params_.io.input_cctf_decoding ? 1 : 0;               // decode_input
    node_count_ += params_.io.geometry.is_identity() ? 0 : 1;            // geometry
    node_count_ += params_.camera.auto_exposure ? 1 : 0;                 // auto_exposure
    node_count_ += 1;                                                    // crop_rescale
    node_count_ += scene_latitude_wanted() ? 1 : 0;                      // RFC-023
    node_count_ += scene_layers_wanted() ? 1 : 0;                        // RFC-052's 场景 layers
    node_count_ += scene_curve_wanted() ? 1 : 0;                         // the Decode curve
    node_count_ += 1;                                                    // upsample
#ifndef __APPLE__
    node_count_ += 1;                                                    // exposure (Metal: inside upsample)
#endif
    node_count_ += 1;                                                    // boost
    node_count_ += params_.camera.lens_blur_um > 0.0 ? 1 : 0;            // lens_blur
    node_count_ += (params_.film_render.overscan.active || params_.film_render.date_imprint.active ||
                    params_.film_render.leak.kind != "off" || params_.film_render.leak.edge > 0.0) ? 1 : 0;   // overscan (and a leak alone, §21.1; the edge burn, §21.9)
    node_count_ += params_.film_render.overscan.active ? 1 : 0;           // film_present
    node_count_ += params_.film_render.overscan.active ? 1 : 0;           // the scan's view of the holes
    node_count_ += params_.film_render.halation.active ? 1 : 0;          // halation
    node_count_ += 1;                                                    // expose.log
#ifndef __APPLE__
    node_count_ += 1;                                                    // develop.curves (Metal: inside expose.log)
#endif
    node_count_ += params_.film_render.dir_couplers.active ? 1 : 0;      // dir_couplers
    node_count_ += params_.film_render.grain.active ? 1 : 0;             // grain
    if (di_active_) {
        node_count_ += 1;                                                // digital_intermediate
    } else {
    // `spk_print_fused` is the enlarger, the exposure, the curves, the scan and the hue as one node.
    const bool fused = print_fused_wanted() && !contrast_mask_wanted();
    if (!params_.io.scan_film) node_count_ += minilab_active_ ? 1 : (fused ? 1 : 3);            // the printing stage
    node_count_ += (negative_hue_active_ && !fused) ? 1 : 0;             // the print's hue, from the negative
    node_count_ -= fused ? 1 : 0;                                        // ... and the scan below is inside it
    node_count_ += contrast_mask_wanted() ? 1 : 0;                       // RFC-024 analysis
#ifdef __APPLE__
    node_count_ += params_.io.output_gamut_compress.algorithm == "cam16ucs" ? 4 : 5; // scan..gamut
#else
    node_count_ += 5;
#endif
    // `scan_hdr_scale`, after the gamut on either path (`print_linear`).
    node_count_ += (scan_hdr_.active && !scan_hdr_.stretch && scan_hdr_.output_scale != 1.0) ? 1 : 0;
    node_count_ += params_.print_render.edr_enabled && !params_.io.scan_film ? 1 : 0;
    node_count_ += params_.scanner.lens_blur > 0.0 ? 1 : 0;              // scanner_blur
    node_count_ += (params_.scanner.unsharp_mask[0] > 0.0 &&
                    params_.scanner.unsharp_mask[1] > 0.0) ? 1 : 0;      // unsharp
    node_count_ += 1;                                                    // cctf
    }

    built_ = true;
    return true;
}

// ---------------------------------------------------------------------------
// small dispatch helpers
// ---------------------------------------------------------------------------

// **A wavelength no kernel needs to visit.** `prepare_spectral_constants` zeroes every row where
// the film, the paper or the light is undefined -- in all three tables -- and the integral then
// runs over all 81 anyway: density 0, transmittance exactly 1, times a weight of exactly 0, added
// to the sum. `x + 0` is `x`, so those rows change no bit of any result, and Portra 400 through an
// enlarger has 20 of them (380-395 and 705-780 nm), a paper under the scanner 22. This uploads the
// tables without them, in the same order, and the kernels are handed the shorter count.
//
// Only rows zero in *all three* tables: there the density is 0 whatever the pixel holds, so the
// product is +0 for every finite pixel. A row with a zero weight and a live dye would be +0 too,
// but only while its transmittance is finite, and that is not a thing to rest "identical" on.
bool Pipeline::spectral_rows(const Vec& chd, const Vec& base, const Vec& ixs, SpectralRows& out,
                             std::string& error) {
    std::vector<float> c, b, w;
    const size_t rows = base.size();
    for (size_t l = 0; l < rows; ++l) {
        const float cf[3] = {float(chd[3 * l]), float(chd[3 * l + 1]), float(chd[3 * l + 2])};
        const float wf[3] = {float(ixs[3 * l]), float(ixs[3 * l + 1]), float(ixs[3 * l + 2])};
        const float bf = float(base[l]);
        const bool dead = cf[0] == 0.0f && cf[1] == 0.0f && cf[2] == 0.0f && bf == 0.0f &&
                          wf[0] == 0.0f && wf[1] == 0.0f && wf[2] == 0.0f;
        if (dead) continue;
        c.insert(c.end(), cf, cf + 3);
        w.insert(w.end(), wf, wf + 3);
        b.push_back(bf);
    }
    if (b.empty()) {   // nothing defined anywhere: one dead row, so the buffers exist and the sum is 0
        c.assign(3, 0.0f); w.assign(3, 0.0f); b.assign(1, 0.0f);
    }
    out.n = uint32_t(b.size());
    out.chd = gpu_->upload_persistent(c.data(), c.size() * sizeof(float), error);
    out.base = gpu_->upload_persistent(b.data(), b.size() * sizeof(float), error);
    out.ixs = gpu_->upload_persistent(w.data(), w.size() * sizeof(float), error);
    return out.chd && out.base && out.ixs;
}

bool Pipeline::curve_interp(const Image& x, const gpu::BufferRef& xa, const gpu::BufferRef& inv,
                            const gpu::BufferRef& y, size_t k, Image& out, std::string& error) {
    if (!alloc_like(x, out, error)) return false;
    const uint32_t meta[2] = {uint32_t(k), uint32_t(x.pixels())};
    return gpu_->dispatch("spk_curves",
                          {gpu::Arg::buf(x.buf), gpu::Arg::buf(xa), gpu::Arg::buf(inv),
                           gpu::Arg::buf(y), gpu::Arg::inline_bytes(meta, 2), gpu::Arg::buf(out.buf)},
                          x.pixels(), error);
}

bool Pipeline::matmul3(const Image& x, const gpu::BufferRef& m, Image& out, std::string& error) {
    if (!alloc_like(x, out, error)) return false;
    const uint32_t n[1] = {uint32_t(x.pixels())};
    return gpu_->dispatch("spk_matmul3",
                          {gpu::Arg::buf(x.buf), gpu::Arg::buf(m), gpu::Arg::inline_bytes(n, 1),
                           gpu::Arg::buf(out.buf)},
                          x.pixels(), error);
}

bool Pipeline::spectral(const Image& cmy, const gpu::BufferRef& chd, const gpu::BufferRef& base,
                        const gpu::BufferRef& ixs, const double gain[3], const double offset[3],
                        bool log_out, size_t n_lambda, Image& out, std::string& error) {
    if (!alloc_like(cmy, out, error)) return false;
    const float ep[6] = {float(gain[0]), float(gain[1]), float(gain[2]),
                         float(offset[0]), float(offset[1]), float(offset[2])};
    gpu::BufferRef ep_buf = gpu_->upload(ep, sizeof ep, error);
    if (!ep_buf) return false;
    const uint32_t meta[3] = {uint32_t(cmy.pixels()), uint32_t(n_lambda), log_out ? 0u : 1u};
    return gpu_->dispatch("spk_spectral_epilogue",
                          {gpu::Arg::buf(cmy.buf), gpu::Arg::buf(chd), gpu::Arg::buf(base),
                           gpu::Arg::buf(ixs), gpu::Arg::buf(ep_buf),
                           gpu::Arg::inline_bytes(meta, 3), gpu::Arg::buf(out.buf)},
                          cmy.pixels(), error);
}

bool Pipeline::lognormal_field(uint32_t h, uint32_t w, double mean, double std, uint32_t seed,
                               uint32_t stream0, bool per_channel, Image& out, std::string& error) {
    out.h = h; out.w = w; out.c = 3;
    out.buf = gpu_->alloc(out.bytes(), error);
    if (!out.buf) return false;
    const float p[2] = {float(mean), float(std)};
    gpu::BufferRef p_buf = gpu_->upload(p, sizeof p, error);
    if (!p_buf) return false;
    const uint32_t meta[4] = {uint32_t(out.pixels()), seed, stream0, per_channel ? 1u : 0u};
    if (region_) {
        const auto at = region_index(w);
        return gpu_->dispatch("spk_lognormal_field_region",
                              {gpu::Arg::buf(p_buf), gpu::Arg::inline_bytes(meta, 4), gpu::Arg::buf(out.buf),
                               gpu::Arg::inline_bytes(at.data(), 4)},
                              out.pixels(), error);
    }
    return gpu_->dispatch("spk_lognormal_field",
                          {gpu::Arg::buf(p_buf), gpu::Arg::inline_bytes(meta, 4), gpu::Arg::buf(out.buf)},
                          out.pixels(), error);
}

bool Pipeline::device_max(const Image& img, double& out, std::string& error) {
    constexpr size_t groups = 256;
    gpu::BufferRef partials = gpu_->alloc(groups * sizeof(float), error);
    if (!partials) return false;
    const uint32_t n[1] = {uint32_t(img.elements())};
    if (!gpu_->dispatch("spk_reduce_max",
                        {gpu::Arg::buf(img.buf), gpu::Arg::inline_bytes(n, 1), gpu::Arg::buf(partials)},
                        groups * 256, error)) return false;
    // A reduction the host needs the value of is the one place a flush is not
    // optional: `boost_highlights` solves for its constants from the frame's
    // own maximum.
    if (!gpu_->flush(error)) return false;
    float p[groups];
    if (!gpu_->read(partials.get(), 0, p, sizeof p, error)) return false;
    float best = p[0];
    for (size_t i = 1; i < groups; ++i) best = std::fmax(best, p[i]);
    out = double(best);
    return true;
}

bool Pipeline::read_back(const Image& img, std::vector<float>& out, std::string& error) {
    if (!gpu_->flush(error)) return false;
    out.resize(img.elements());
    return gpu_->read(img.buf.get(), 0, out.data(), img.bytes(), error);
}

// ---------------------------------------------------------------------------
// preprocess
// ---------------------------------------------------------------------------

bool Pipeline::node_input_cast(const Image& in, Image& out, std::string& error) {
    Timer t(this, "preprocess.input_cast");
    if (in.c == 3) { out = in; return true; }
    out.h = in.h; out.w = in.w; out.c = 3;
    out.buf = gpu_->alloc(out.bytes(), error);
    if (!out.buf) return false;
    const uint32_t meta[2] = {uint32_t(in.pixels()), in.c};
    return gpu_->dispatch("spk_take_rgb",
                          {gpu::Arg::buf(in.buf), gpu::Arg::inline_bytes(meta, 2), gpu::Arg::buf(out.buf)},
                          in.pixels(), error);
}

bool Pipeline::node_decode_input(const Image& in, Image& out, std::string& error) {
    if (!params_.io.input_cctf_decoding) { out = in; return true; }
    Timer t(this, "preprocess.decode_input");
    if (!alloc_like(in, out, error)) return false;
    const uint32_t meta[2] = {uint32_t(in.elements()), input_cctf_mode_};
    return gpu_->dispatch("spk_cctf_decode",
                          {gpu::Arg::buf(in.buf), gpu::Arg::inline_bytes(meta, 2), gpu::Arg::buf(out.buf)},
                          in.elements(), error);
}

void Pipeline::geometry_constants(const GeometryParams& g, uint32_t in_h, uint32_t in_w, float consts[16],
                                  uint32_t meta[6]) {
    // `utils/geometry.output_size`: the crop in source pixels, rounded, with
    // the quarter turns swapping the axes.
    const uint32_t turns = uint32_t(((g.quarter_turns % 4) + 4) % 4);
    uint32_t oh = uint32_t(std::lround(g.crop_h * double(in_h)));
    uint32_t ow = uint32_t(std::lround(g.crop_w * double(in_w)));
    if (turns % 2 == 1) std::swap(oh, ow);
    oh = std::max(oh, 1u);
    ow = std::max(ow, 1u);
    const uint32_t cw = turns % 2 == 0 ? ow : oh;   // the crop's own frame
    const uint32_t ch = turns % 2 == 0 ? oh : ow;

    const double a = g.rotation_deg * 3.14159265358979323846 / 180.0;
    const double vals[8] = {
        g.crop_w * double(in_w) / double(cw), g.crop_h * double(in_h) / double(ch),
        g.crop_w * double(in_w) / 2.0, g.crop_h * double(in_h) / 2.0,
        (g.crop_x + g.crop_w / 2.0) * double(in_w) - 0.5,
        (g.crop_y + g.crop_h / 2.0) * double(in_h) - 0.5,
        std::cos(a), std::sin(a),
    };
    // Each constant as a (hi, lo) float pair: the kernel carries the pixel
    // mapping as a double-float because a float32 coordinate on an 8k axis is
    // off by half a pixel at the far edge.
    for (int i = 0; i < 8; ++i) {
        consts[2 * i] = float(vals[i]);
        consts[2 * i + 1] = float(vals[i] - double(consts[2 * i]));
    }
    const uint32_t flips = (g.flip_h ? 1u : 0u) | (g.flip_v ? 2u : 0u);
    meta[0] = in_h; meta[1] = in_w; meta[2] = oh; meta[3] = ow; meta[4] = turns; meta[5] = flips;
}

bool Pipeline::node_geometry(const Image& in, Image& out, std::string& error) {
    // The pre-crop long edge is the film's, whatever part of the frame the
    // user kept -- so grain and halation do not coarsen when a crop is
    // applied. Recorded before the identity check, as the reference's node
    // body does, so it is set on both paths.
    //
    // **This is the same inference `run_film` used to make, and it is safe
    // only because `geometry` stays whole-frame in v1** (§4.5): `in` here is
    // the full plane, so `in.h` *is* the frame's height. The moment someone
    // stripes this node, `in` becomes a band, this line becomes the film's
    // pixel pitch, and every micrometre-specified effect downstream --
    // grain, halation, the coupler diffusion, the lens blur -- is silently
    // wrong at every size. It is marked rather than fixed because the fix is
    // to pass the frame's shape in, which is what `film_prefix` already does
    // for the identical line: whoever takes the class off `geometry` should
    // take the shape as a parameter at the same time.
    // A region render's image is a rectangle of the frame, and the pitch is the frame's (region.cpp).
    source_long_edge_ = region_ ? std::max(region_->frame_h, region_->frame_w) : std::max(in.h, in.w);
    // RFC-052 §3: the frame the cut is made of, which the scene layers' node
    // maps its pixels back into. Recorded on both paths, as the edge above is.
    geometry_in_h_ = region_ ? region_->frame_h : in.h;
    geometry_in_w_ = region_ ? region_->frame_w : in.w;
    const GeometryParams& g = params_.io.geometry;
    if (g.is_identity()) { out = in; return true; }
    Timer t(this, "preprocess.geometry");

    float consts[16];
    uint32_t meta[6];
    geometry_constants(g, in.h, in.w, consts, meta);
    gpu::BufferRef g_buf = gpu_->upload(consts, sizeof consts, error);
    if (!g_buf) return false;
    out.h = meta[2]; out.w = meta[3]; out.c = 3;
    out.buf = gpu_->alloc(out.bytes(), error);
    if (!out.buf) return false;
    return gpu_->dispatch("spk_geometry_resample_df",
                          {gpu::Arg::buf(in.buf), gpu::Arg::buf(g_buf),
                           gpu::Arg::inline_bytes(meta, 6), gpu::Arg::buf(out.buf)},
                          out.pixels(), error);
}

bool Pipeline::exposure_sample_y(const Image& in, bool stride, std::vector<double>& Y,
                                 uint32_t& sh, uint32_t& sw, std::string& error) {
    // A strided 256 px sample, gathered on device and read back small. A
    // full-resolution order-0 downscale cost 7.1 s at 45 MP against ~0 ms for
    // a stride, and the meter only ever wanted a sparse view of the frame
    // (AGENTS.md trap 10).
    const uint32_t n = std::max(in.h, in.w);
    const uint32_t step = (stride && n > 256) ? uint32_t(std::ceil(double(n) / 256.0)) : 1u;
    Image small;
    small.h = (in.h + step - 1) / step;
    small.w = (in.w + step - 1) / step;
    small.c = 3;
    small.buf = gpu_->alloc(small.bytes(), error);
    if (!small.buf) return false;
    const uint32_t meta[4] = {in.w, small.h, small.w, step};
    if (!gpu_->dispatch("spk_stride_sample",
                        {gpu::Arg::buf(in.buf), gpu::Arg::inline_bytes(meta, 4), gpu::Arg::buf(small.buf)},
                        small.pixels(), error)) return false;
    std::vector<float> host;
    if (!read_back(small, host, error)) return false;

    // `autoexposure._luminance_y`: the Y row of RGB->XYZ, no adaptation.
    sh = small.h; sw = small.w;
    Y.assign(size_t(sh) * size_t(sw), 0.0);
    spread(Y.size(), [&](size_t from, size_t to) {
    for (size_t i = from; i < to; ++i)
        Y[i] = rgb_to_xyz_ae_.m[1][0] * double(host[3 * i]) +
               rgb_to_xyz_ae_.m[1][1] * double(host[3 * i + 1]) +
               rgb_to_xyz_ae_.m[1][2] * double(host[3 * i + 2]);
    });
    return true;
}

bool Pipeline::legacy_exposure_ev(const std::vector<double>& Y, uint32_t sh, uint32_t sw,
                                  const std::string& method, double& ev, std::string& error) {
    double exposure = 1.0;
    if (method == "average") {
        double sum = 0.0;
        for (double v : Y) sum += v;
        exposure = (sum / double(Y.size())) / kMidgray;
    } else if (method == "median") {
        const size_t m = Y.size();
        const std::vector<double> mid = at_ranks(Y, {(m - 1) / 2, m / 2});
        const double median = m % 2 ? mid[1] : 0.5 * (mid[0] + mid[1]);
        exposure = median / kMidgray;
    } else if (method == "center_weighted") {
        // center_weighted: a Gaussian falloff from the centre, sigma 0.2 of
        // the long edge, normalised to sum 1.
        const std::vector<double> w = centre_weights(sh, sw);
        double mass = 0.0, weighted = 0.0;
        for (size_t i = 0; i < w.size(); ++i) {
            mass += w[i];
            weighted += Y[i] * w[i];
        }
        exposure = (weighted / mass) / kMidgray;
    } else {
        // Unreachable through the wire (`validate_delta` rejects a name this
        // is not) and kept as the meter's own backstop for a `Params` built in
        // code, which is where an unknown name used to be caught.
        error = "auto_exposure_method '" + method + "' is not implemented by the native engine";
        return false;
    }
    ev = -std::log2(exposure);
    // The reference warns and falls back to 0 EV on an all-black frame.
    if (!std::isfinite(ev)) ev = 0.0;
    return true;
}

ExposureEvs Pipeline::exposure_evs_from(const std::vector<double>& raw, uint32_t sh, uint32_t sw) {
    const size_t n = raw.size();
    // `n - 1` below is unsigned; an empty sample has no exposure to report,
    // and the reference's own all-black answer is 0 EV.
    if (n == 0) return ExposureEvs{};
    // The floor is what keeps `ln` finite and stops a black border — the frame
    // edge of a scan, the letterbox of a video grab — from running away with
    // the mean. 0.184 * 2^-12 is twelve stops under mid-grey.
    std::vector<double> y(n);
    spread(n, [&](size_t from, size_t to) { for (size_t i = from; i < to; ++i) y[i] = std::max(raw[i], kMeterFloor); });

    // `P(q)`: the element at 0-based rank k of the sorted sample, **k in exact
    // integer division**. Computing `q/100 * (n-1)` in floating point is the
    // trap this avoids: 0.01 and 0.995 are not representable, and either can
    // land one rank low, which the Python side will not do.
    const auto rank = [&](int q10) { return (size_t(q10) * (n - 1)) / 1000u; };
    const std::vector<double> p = at_ranks(y, {rank(10), rank(50), rank(990), rank(995)});
    const double p1 = p[0], p5 = p[1], p99 = p[2], p995 = p[3];
    std::vector<double> ln(n);
    spread(n, [&](size_t from, size_t to) { for (size_t i = from; i < to; ++i) ln[i] = std::log(y[i]); });
    const std::vector<double> w = centre_weights(sh, sw);

    ExposureEvs out;
    // The trim set: P(1)..P(99) inclusive, by rank. The log mean is what a
    // mid-grey in *stops* means, so it is hardly moved by a small bright
    // region and only needs the trim for the near-black one (RFC-015 §2.2).
    double ln_sum = 0.0;
    size_t count = 0;
    std::thread trimmed([&] {
        double sum = 0.0;
        size_t k = 0;
        for (size_t i = 0; i < n; ++i)
            if (y[i] >= p1 && y[i] <= p99) { sum += ln[i]; ++k; }
        ln_sum = sum;
        count = k;
    });
    // `center` is the same statistic through today's centre-weighted grid:
    // the weights move *where* the mean is taken, not what is trimmed, and
    // they are the same weights `center_weighted` uses.
    double mass = 0.0, weighted = 0.0;
    for (size_t i = 0; i < n; ++i) {
        if (y[i] < p1 || y[i] > p99) continue;
        mass += w[i];
        weighted += ln[i] * w[i];
    }
    trimmed.join();
    out.balanced = -std::log2(std::exp(ln_sum / double(count)) / kMidgray);

    out.center = -std::log2(std::exp(weighted / mass) / kMidgray);

    // The protect modes are **bounds on balanced, not meters of their own**:
    // a frame with nothing at risk comes out at exactly `balanced`, and the
    // clamps stop one specular highlight, or one black border, from deciding
    // the exposure. Their percentiles are over every sample — protection is
    // never trimmed and never centre-weighted (RFC-015 §2.3).
    out.protect_highlights = std::clamp(
        std::log2(kMidgray * std::pow(2.0, kProtectHighlightsStops) / p995),
        out.balanced - kProtectHighlightsClampEv, out.balanced);
    out.protect_shadows = std::clamp(
        std::log2(kMidgray * std::pow(2.0, -kProtectShadowsStops) / p5),
        out.balanced, out.balanced + kProtectShadowsClampEv);
    return out;
}

bool Pipeline::measure_exposure_ev(const Image& in, double& ev, std::string& error, bool stride) {
    const std::string& method = params_.camera.auto_exposure_method;
    if (!is_known_exposure_method(method)) {
        error = "auto_exposure_method '" + method + "' is not implemented by the native engine "
                "(balanced, center, protect_highlights, protect_shadows, center_weighted, "
                "average and median are)";
        return false;
    }

    std::vector<double> Y;
    uint32_t sh = 0, sw = 0;
    if (!exposure_sample_y(in, stride, Y, sh, sw, error)) return false;
    if (method == "center_weighted" || method == "average" || method == "median")
        return legacy_exposure_ev(Y, sh, sw, method, ev, error);

    // One sample, four answers. The node only needs the session's own intent,
    // and computing all four costs one extra log2 and a clamp next to the
    // readback that produced `Y`.
    const ExposureEvs evs = exposure_evs_from(Y, sh, sw);
    if (method == "balanced") ev = evs.balanced;
    else if (method == "center") ev = evs.center;
    else if (method == "protect_highlights") ev = evs.protect_highlights;
    else ev = evs.protect_shadows;
    return true;
}

double ExposureEvs::of(const std::string& method) const {
    if (method == "balanced") return balanced;
    if (method == "center") return center;
    if (method == "protect_highlights") return protect_highlights;
    if (method == "protect_shadows") return protect_shadows;
    if (method == "average") return average;
    if (method == "median") return median;
    return center_weighted;
}

bool Pipeline::measure_meter_evs(const Image& in, ExposureEvs& out, std::string& error) {
    // The node's own upstream nodes, so the meter sees what the node would:
    // decoded, cropped and turned. `node_geometry` records the frame's long
    // edge for the film's pitch, and this is not the frame being rendered,
    // so the pitch state is put back afterwards; the timings are not this
    // render's either.
    const uint32_t saved_long_edge = source_long_edge_;
    const uint32_t saved_geometry_h = geometry_in_h_, saved_geometry_w = geometry_in_w_;
    Progress* const saved_progress = progress_;
    progress_ = nullptr;
    Image cast, decoded, framed;
    const bool ok = node_input_cast(in, cast, error) &&
                    node_decode_input(cast, decoded, error) &&
                    node_geometry(decoded, framed, error);
    geometry_in_h_ = saved_geometry_h;
    geometry_in_w_ = saved_geometry_w;
    source_long_edge_ = saved_long_edge;
    progress_ = saved_progress;
    if (!ok) return false;

    // The whole image, not a stride: this is metered once per frame.
    std::vector<double> Y;
    uint32_t sh = 0, sw = 0;
    if (!exposure_sample_y(framed, /*stride=*/false, Y, sh, sw, error)) return false;
    // Side by side: each is mostly a sum in the frame's order, which is one core's work.
    double weighted = 0.0, average = 0.0, median = 0.0;
    std::string why[3];
    bool good[3] = {};
    std::thread a([&] { good[0] = legacy_exposure_ev(Y, sh, sw, "center_weighted", weighted, why[0]); });
    std::thread b([&] { good[1] = legacy_exposure_ev(Y, sh, sw, "average", average, why[1]); });
    std::thread c([&] { good[2] = legacy_exposure_ev(Y, sh, sw, "median", median, why[2]); });
    out = exposure_evs_from(Y, sh, sw);
    a.join(); b.join(); c.join();
    out.center_weighted = weighted; out.average = average; out.median = median;
    for (int i = 0; i < 3; ++i) if (!good[i]) { error = why[i]; return false; }
    return true;
}

bool Pipeline::node_auto_exposure(const Image& in, Image& out, std::string& error) {
    if (!params_.camera.auto_exposure) { out = in; return true; }
    Timer t(this, "preprocess.auto_exposure");
    // The session's one EV for the frame when it gave one (RFC-015 P.1);
    // otherwise the reference's own stride meter of this input.
    double ev = 0.0;
    if (injected_ev_) ev = *injected_ev_;
    else if (!measure_exposure_ev(in, ev, error)) return false;
    last_ae_ev_ = ev;
    // `matching_scalar`: the gain is narrowed to float32 before it multiplies
    // the frame, exactly as the CPU path narrows it, so the two agree bit for
    // bit rather than nearly.
    const double gain = double(float(std::pow(2.0, ev)));
    if (meter_gain_waits_) { meter_gain_ = float(gain); out = in; return true; }
    double s[3], t0[3];
    fill3(s, gain);
    fill3(t0, 0.0);
    return blur_.affine(in, s, t0, out, error);
}

// ---------------------------------------------------------------------------
// filming.expose
// ---------------------------------------------------------------------------

bool Pipeline::node_upsample(const Image& in, Image& out, std::string& error) {
    Timer t(this, "filming.expose.upsample");
    // Hanatos 2025: RGB -> (tc, b) -> bicubic tc_lut -> * b.
    Image tc;
    tc.h = in.h;
    tc.w = in.w;
    tc.c = 2;
    tc.buf = gpu_->alloc(tc.bytes(), error);
    gpu::BufferRef b = gpu_->alloc(in.pixels() * sizeof(float), error);
    if (!tc.buf || !b) return false;
    const uint32_t n[1] = {uint32_t(in.pixels())};
    if (!gpu_->dispatch("spk_tc_b",
                        {gpu::Arg::buf(in.buf), gpu::Arg::buf(baked_.tc_b_matrix),
                         gpu::Arg::inline_bytes(n, 1), gpu::Arg::buf(tc.buf), gpu::Arg::buf(b)},
                        in.pixels(), error)) return false;
    if (!alloc_like(in, out, error)) return false;
    const uint32_t meta[2] = {uint32_t(baked_.tc_lut_side), uint32_t(in.pixels())};
    return gpu_->dispatch("spk_lut2d_cubic",
                          {gpu::Arg::buf(tc.buf), gpu::Arg::buf(b), gpu::Arg::buf(baked_.tc_lut),
                           gpu::Arg::inline_bytes(meta, 2), gpu::Arg::buf(out.buf)},
                          in.pixels(), error);
}

// The two nodes above as one kernel (`spk_upsample_expose`): 13.6 ms as two at 45 MP, and two
// planes for (tc, b) that existed only between a pair of passes. The gain is narrowed as
// `Blur::affine` narrows it.
bool Pipeline::node_upsample_expose(const Image& in, Image& out, std::string& error) {
    Timer t(this, "filming.expose.upsample");
    const float gain = float(std::pow(2.0, params_.camera.exposure_compensation_ev));
    const float st[6] = {gain, gain, gain, 0.0f, 0.0f, 0.0f};
    gpu::BufferRef st_buf = gpu_->upload(st, sizeof st, error);
    if (!st_buf) return false;
    if (!alloc_like(in, out, error)) return false;
    const uint32_t meta[2] = {uint32_t(baked_.tc_lut_side), uint32_t(in.pixels())};
    return gpu_->dispatch("spk_upsample_expose",
                          {gpu::Arg::buf(in.buf), gpu::Arg::buf(baked_.tc_b_matrix), gpu::Arg::buf(baked_.tc_lut),
                           gpu::Arg::buf(st_buf), gpu::Arg::inline_bytes(meta, 2), gpu::Arg::buf(out.buf)},
                          in.pixels(), error);
}

bool Pipeline::node_exposure(const Image& in, Image& out, std::string& error) {
    Timer t(this, "filming.expose.exposure");
    double s[3], t0[3];
    fill3(s, std::pow(2.0, params_.camera.exposure_compensation_ev));
    fill3(t0, 0.0);
    return blur_.affine(in, s, t0, out, error);
}

// **Not a pointwise node, whatever §4.2's table says.** `device_max(in)` below
// is a reduction over every pixel of the frame, so this node cannot be run on a
// band: each strip would be normalised by its own maximum and the seams would
// be visible wherever the boost is on. The striped executor therefore keeps it
// in a whole-frame stage of its own -- see `film_boost` -- and anyone revisiting
// §4.2's classification should start here. Found by the §6 strip axis, not by
// reading the table.
bool Pipeline::node_boost(const Image& in, Image& out, std::string& error) {
    const HalationParams& hal = params_.film_render.halation;
    if (hal.boost_ev == 0.0) { out = in; return true; }
    Timer t(this, "filming.expose.boost");
    // `boost_highlights`: an exponential lift above a protected level,
    // normalised by the frame's own maximum -- so it is image-global, which is
    // why it cannot be baked into a LUT and why the maximum is reduced here.
    double max_raw = 0.0;
    if (!device_max(in, max_raw, error)) return false;
    if (max_raw == 0.0) {
        double s[3], t0[3];
        fill3(s, 0.0);
        fill3(t0, 0.0);
        return blur_.affine(in, s, t0, out, error);
    }
    const double raw_x0 = std::min(std::max(kMidgray * std::pow(2.0, hal.protect_ev), 0.0), max_raw);
    if (raw_x0 == max_raw) { out = in; return true; }
    const double a = std::pow(28.0, 1.0 - hal.boost_range);
    const double x0 = raw_x0 / max_raw;
    const double denom = std::exp(a * (1.0 - x0)) - a * (1.0 - x0) - 1.0;
    if (denom <= 0.0) {
        error = "invalid highlight-boost parameters: the normalisation denominator is non-positive";
        return false;
    }
    const double kk = (std::pow(2.0, hal.boost_ev) - 1.0) / denom;
    const float p[4] = {float(raw_x0), float(1.0 / max_raw), float(a), float(kk * max_raw)};
    gpu::BufferRef p_buf = gpu_->upload(p, sizeof p, error);
    if (!p_buf) return false;
    if (!alloc_like(in, out, error)) return false;
    const uint32_t n[1] = {uint32_t(in.elements())};
    return gpu_->dispatch("spk_boost",
                          {gpu::Arg::buf(in.buf), gpu::Arg::buf(p_buf), gpu::Arg::inline_bytes(n, 1),
                           gpu::Arg::buf(out.buf)},
                          in.elements(), error);
}

// **The headroom a digital frame clipped off, given back to the negative.** A
// film with no anti-halation layer halates in proportion to the *scene's*
// light, and a lamp a camera clipped at +3.5 EV was +8 or more: its halo is
// that energy times a few tenths of a percent, so a clipped lamp throws almost
// none. Each pixel is scaled by 2^(headroom * s), s the product of two
// smoothsteps of its brightest channel -- within a stop of the frame's own
// maximum (a digital frame's clip is its brightest exposure; Core Image's RAW
// decode rounds a clipped lamp into a dome, so the clip is a band, not a
// value), and over a floor above mid-grey (a dim frame's brightest pixel is not
// a lamp). A face auto-exposure lifted to +2.5 EV on a night frame is three
// stops under the lamps and is left alone.
//
// Here, in the whole-frame stage, because the maximum is a statistic of the
// frame; and before `film_overscan`, because the edge print, fog and date are
// exposures the engine knows exactly and must halate at what they are. Only
// for a film with no layer: every other film is what it always was.
bool Pipeline::node_headroom(const Image& in, Image& out, std::string& error) {
    const HalationParams& hal = params_.film_render.halation;
    if (!(hal.active && hal.back_reflection && hal.headroom_ev > 0.0 && hal.halation_amount > 0.0 &&
          hal.headroom_to_ev > hal.headroom_from_ev)) {
        out = in;
        return true;
    }
    Timer t(this, "filming.expose.headroom");
    double clip = 0.0;
    if (!device_max(in, clip, error)) return false;
    if (!(clip > 0.0)) { out = in; return true; }
    const float p[7] = {float(1.0 / clip), float(kHeadroomClipFromEv),
                        float(1.0 / (kHeadroomClipToEv - kHeadroomClipFromEv)),
                        float(hal.headroom_ev), float(1.0 / kMidgray), float(hal.headroom_from_ev),
                        float(1.0 / (hal.headroom_to_ev - hal.headroom_from_ev))};
    gpu::BufferRef p_buf = gpu_->upload(p, sizeof p, error);
    if (!p_buf) return false;
    if (!alloc_like(in, out, error)) return false;
    const uint32_t n[1] = {uint32_t(in.pixels())};
    return gpu_->dispatch("spk_highlight_headroom",
                          {gpu::Arg::buf(in.buf), gpu::Arg::buf(p_buf), gpu::Arg::inline_bytes(n, 1),
                           gpu::Arg::buf(out.buf)},
                          in.pixels(), error);
}

// --- the sigmas, in one place, because a demand must agree with its node ----
//
// Each of these was the first line of the node below it. They are members now
// because a `Neighbourhood` stage has to know, *before* it runs, whether its
// blur takes the FIR branch and how many rows of context that branch reads --
// and the only way to know is the same arithmetic the node will do. A halo one
// row short is a seam; a `carried` that disagrees with the branch the kernel
// takes is a different picture. Neither has a second place to come from.

double Pipeline::lens_blur_sigma() const {
    // The pitch is live here, not frozen at build time -- which is the whole
    // of the divergence from the Python engine noted in the header.
    return pixel_size_um_ > 0.0 ? params_.camera.lens_blur_um / pixel_size_um_ : 0.0;
}

// API-SPEC §25: how far the picture's edge is softened past its gate's penumbra, in this render's pixels -- the
// spread its light takes between the gate and the print, as the variances of the blurs it goes through: the camera's
// lens blur, halation's scatter (its Gaussian core, and its exponential tail as the exponential's own variance, 2λ²;
// green's, the channel the eye reads an edge by), the base's back-reflection (its first bounce, scaled as
// `halation_blurs` scales it: RFC-034's square root of the amount), and the scanner's blur. Measured on a 135 and a
// 645 edge (2026-11-16): the picture's light falls from 90 % to 10 % over 0.12-0.19 mm at every size, the geometric
// penumbra being 0.02 mm of it; this sum is 66 µm sigma there. What EDR's weight is blurred by (`node_edr`).
double Pipeline::edr_edge_sigma() const {
    if (!(pixel_size_um_ > 0.0)) return 0.0;
    const double lens = lens_blur_sigma(), scanner = scanner_blur_sigma();
    double v = lens * lens + scanner * scanner;
    const HalationParams& hal = params_.film_render.halation;
    if (hal.active) {
        const double px = pixel_size_um_;
        if (hal.scatter_amount > 0.0) {
            const double core = hal.scatter_core_um[1] * hal.scatter_spatial_scale / px;
            const double tail = hal.scatter_tail_um[1] * hal.scatter_spatial_scale / px;
            v += (1.0 - hal.scatter_tail_weight[1]) * core * core + hal.scatter_tail_weight[1] * 2.0 * tail * tail;
        }
        if (hal.halation_amount > 0.0) {
            const double first = hal.halation_first_sigma_um[1] * std::sqrt(hal.halation_amount) * hal.halation_spatial_scale / px;
            v += first * first;
        }
    }
    return std::sqrt(v);
}

double Pipeline::scanner_blur_sigma() const {
    return params_.scanner.lens_blur;
}

double Pipeline::unsharp_sigma() const {
    // Pixels at the *full tier*, scaled to this one, so the sharpening is the
    // same fraction of the frame wherever it runs. See
    // `ScannerParams::unsharp_mask`; the µm-per-tier form was tried first and
    // only reproduced today's sharpening on the one frame size it was anchored
    // to.
    return params_.scanner.unsharp_mask[0] * tier_ratio();
}

double Pipeline::tier_ratio() const {
    return frame_long_edge_ > 0 ? double(source_long_edge_) / double(frame_long_edge_) : 1.0;
}

Pipeline::HalationBlurs Pipeline::halation_blurs() const {
    HalationBlurs out;
    const HalationParams& hal = params_.film_render.halation;
    if (!hal.active) return out;
    const double px = pixel_size_um_;

    // Scatter: a Gaussian core plus an exponential tail, as one accumulated
    // mixture, then mixed back over the original by `scatter_amount`.
    const double s_amount = hal.scatter_amount, s_scale = hal.scatter_spatial_scale;
    double sigma_c[3], lambda_t[3], core_w[3], tail_w[3];
    bool any_scatter = false;
    for (int c = 0; c < 3; ++c) {
        sigma_c[c] = hal.scatter_core_um[c] * s_scale / px;
        lambda_t[c] = hal.scatter_tail_um[c] * s_scale / px;
        core_w[c] = 1.0 - hal.scatter_tail_weight[c];
        tail_w[c] = hal.scatter_tail_weight[c];
        any_scatter |= sigma_c[c] > 0.0 || lambda_t[c] > 0.0;
    }
    // An empty list is the node's own guard, not a convention: it is exactly
    // when `node_halation` would skip the mixture, so a demand reading this
    // cannot ask for context a stage will not use.
    if (s_amount > 0.0 && any_scatter) {
        Blur::Component core{};
        for (int c = 0; c < 3; ++c) {
            core.weight[c] = core_w[c];
            core.sigma[c] = std::max(sigma_c[c], 1e-6);
        }
        out.scatter.push_back(core);
        double tail_lambda[3];
        for (int c = 0; c < 3; ++c) tail_lambda[c] = std::max(lambda_t[c], 1e-6);
        std::vector<Blur::Component> tail;
        Blur::exponential_components(tail_lambda, tail_w, tail);
        out.scatter.insert(out.scatter.end(), tail.begin(), tail.end());
    }

    // Back-reflection: N bounces off the base, each a wider Gaussian, with a
    // geometric decay normalised to sum 1.
    //
    // **`halation_amount` is an area multiplier** (RFC-034, amending RFC-025):
    // it scales the light the base throws back *and* the area that light
    // covers, which is one statement — the halo's own intensity is the film's,
    // and what the number buys is how far it reaches. So every sigma, this one
    // and the bounces built on it, takes its square root. Doubling the number
    // doubles the area; scaling the radius instead would quadruple it, and a
    // slider whose 2 quadrupled the effect is not what "twice the halation"
    // means. 1 is the film's own halo, exactly as before, and 0 is off.
    const double h_amount = hal.halation_amount, h_scale = hal.halation_spatial_scale;
    const double h_radius = std::sqrt(std::max(h_amount, 0.0));
    double sigma_h[3];
    bool any_strength = false, any_sigma = false;
    for (int c = 0; c < 3; ++c) {
        const double a_tot = double(float(hal.halation_strength[c]) * float(h_amount));
        sigma_h[c] = hal.halation_first_sigma_um[c] * h_scale * h_radius / px;
        any_strength |= a_tot > 0.0;
        any_sigma |= sigma_h[c] > 0.0;
    }
    const int N = hal.halation_n_bounces;
    if (hal.back_reflection) {
        // No anti-halation layer: the base's rear face is a mirror and the halo
        // is its geometry -- `halation_psf.hpp`, in units of the base's
        // thickness, which the area multiplier scales as it scales any radius.
        const double d_px = hal.base_thickness_um * h_scale * h_radius / px;
        if (any_strength && d_px > 0.0) {
            for (int k = 0; k < kBackReflectionComponents; ++k) {
                Blur::Component comp{};
                for (int c = 0; c < 3; ++c) {
                    comp.weight[c] = kBackReflectionWeight[k][c];
                    comp.sigma[c] = std::max(kBackReflectionSigmaOverBase[k][c] * d_px, 1e-6);
                }
                out.bounces.push_back(comp);
            }
        }
    } else if (N >= 1 && any_strength && any_sigma) {
        // Braced, not parenthesised: `std::vector<double> decay(size_t(N))`
        // is a function declaration, not a vector (most vexing parse).
        std::vector<double> decay(static_cast<size_t>(N), 0.0);
        double total = 0.0;
        for (int k = 1; k <= N; ++k) {
            decay[size_t(k - 1)] = std::pow(hal.halation_bounce_decay, double(k - 1));
            total += decay[size_t(k - 1)];
        }
        for (double& d : decay) d /= total;
        for (int k = 1; k <= N; ++k) {
            Blur::Component comp{};
            for (int c = 0; c < 3; ++c) {
                comp.weight[c] = decay[size_t(k - 1)];
                comp.sigma[c] = std::max(sigma_h[c] * std::sqrt(double(k)), 1e-6);
            }
            out.bounces.push_back(comp);
        }
    }
    return out;
}

std::vector<Blur::Component> Pipeline::dir_coupler_diffusion() const {
    std::vector<Blur::Component> comps;
    const DirCouplersParams& dcp = params_.film_render.dir_couplers;
    // `active` first, because `node_dir_couplers` returns before the diffusion
    // when it is off: a demand that misses a guard asks a stage for context the
    // stage will not use, and at the crossover it would freeze a stage
    // whole-frame for a blur that never runs.
    if (!dcp.active) return comps;
    if (!(dcp.diffusion_size_um > 0.0)) return comps;
    const double size_px = dcp.diffusion_size_um / pixel_size_um_;
    const double tail_px = dcp.diffusion_tail_um / pixel_size_um_;
    const double wt = dcp.diffusion_tail_weight;
    Blur::Component core{};
    for (int c = 0; c < 3; ++c) { core.weight[c] = 1.0 - wt; core.sigma[c] = size_px; }
    comps.push_back(core);
    double lambda[3], weight[3];
    fill3(lambda, tail_px);
    fill3(weight, wt);
    std::vector<Blur::Component> tail;
    Blur::exponential_components(lambda, weight, tail);
    comps.insert(comps.end(), tail.begin(), tail.end());
    return comps;
}

// **Sequential blurs compose their radii; a mixture's components do not.**
// This is the run's sum rule one level down and it is the same mistake: inside
// one `mixture` the components are alternatives -- `G1 + G2 + ...` of the same
// input, so the widest one's radius is enough -- while two blurs in a row are
// `G_b(G_a(x))`, and the output at row `y` then depends on the input out to
// `R_a + R_b`. `Blur::merge` is the max, for components; `+` is the sum, for
// sequence. Getting this wrong is not visible in the plan and shows up as a
// row of one-LSB differences at each band boundary, which is how the
// `format_medium` case of `parity_render`'s axis found halation.
Blur::Demand Pipeline::film_blurs_demand() const {
    // `lens_blur` is one sigma on three channels, so it is FIR or IIR whole;
    // halation's two mixtures are where the channels can straddle. In order:
    // lens, then halation's scatter, then its bounces -- each reading the
    // previous one's output.
    double sigma[3];
    fill3(sigma, lens_blur_sigma());
    const HalationBlurs hal = halation_blurs();
    const Blur::Demand lens = Blur::demand(sigma);
    const Blur::Demand scatter = Blur::demand(hal.scatter);
    const Blur::Demand bounces = Blur::demand(hal.bounces);
    Blur::Demand d;
    d.carried = lens.carried || scatter.carried || bounces.carried;
    d.halo = lens.halo + scatter.halo + bounces.halo;
    return d;
}

Blur::Demand Pipeline::film_couplers_demand() const {
    // One mixture, so the max over its components is the whole of it.
    return Blur::demand(dir_coupler_diffusion());
}

Blur::Demand Pipeline::print_scan_finish_demand() const {
    // `scanner_blur` then `unsharp`, and again in sequence: unsharp's mask is a
    // second gaussian of the *blurred* image.
    double sigma[3];
    fill3(sigma, scanner_blur_sigma());
    const Blur::Demand scanner = Blur::demand(sigma);
    Blur::Demand d = scanner;
    // `unsharp` blurs only when the amount is positive as well as the sigma,
    // and its sigma is already zero in every case where the ratio has no frame
    // to scale -- but the amount is a second guard and the demand has to read
    // the same one the node does.
    if (params_.scanner.unsharp_mask[1] > 0.0) {
        double usigma[3];
        fill3(usigma, unsharp_sigma());
        d = Blur::demand(usigma);
        d.halo += scanner.halo;
        d.carried = d.carried || scanner.carried;
    }
    return d;
}

bool Pipeline::node_lens_blur(const Image& in, Image& out, std::string& error) {
    const double sigma_px = lens_blur_sigma();
    if (sigma_px <= 0.0) { out = in; return true; }
    Timer t(this, "filming.expose.lens_blur");
    return lens_blurred(in, out, error);
}

// By a mixture of one where that is short (`pyramid.cpp`, or a tile): the two passes of a plane each are SPK_BLUR_EXACT's.
bool Pipeline::lens_blurred(const Image& in, Image& out, std::string& error) {
    Blur::Component whole;
    fill3(whole.weight, 1.0);
    fill3(whole.sigma, lens_blur_sigma());
    if (blur_.pyramid_wanted(in, {whole}) || blur_.small_wanted(in, {whole})) return blur_.mixture(in, {whole}, out, error);
    return blur_.gaussian(in, whole.sigma, out, error);
}

bool Pipeline::node_halation(const Image& in, Image& out, std::string& error) {
    const HalationParams& hal = params_.film_render.halation;
    if (!hal.active) { out = in; return true; }
    Timer t(this, "filming.expose.halation");
    // The sigma arithmetic moved to `halation_blurs` so this node and
    // `film_blurs_demand` cannot disagree about which branch will run; the two
    // blocks below are the same two mixtures, in the same order, with the
    // guards now expressed as "the list is empty".
    const HalationBlurs blurs = halation_blurs();
    Image raw = in;

    if (!blurs.scatter.empty()) {
        // `(1 - s) * raw + s * scattered`, in the mixture's own last pass (`Blur::Mix`).
        Blur::Mix mix;
        mix.x = &raw;
        fill3(mix.a, 1.0 - hal.scatter_amount);
        fill3(mix.b, hal.scatter_amount);
        Image mixed;
        if (!blur_.mixture(raw, blurs.scatter, mixed, error, 3.0, &mix)) return false;
        raw = mixed;
    }

    if (!blurs.bounces.empty()) {
        double a_tot[3], a[3], b[3];
        for (int c = 0; c < 3; ++c) {
            a_tot[c] = double(float(hal.halation_strength[c]) * float(hal.halation_amount));
        }
        if (hal.halation_renormalize) {
            for (int c = 0; c < 3; ++c) {
                a[c] = 1.0 / (1.0 + a_tot[c]);
                b[c] = a_tot[c] / (1.0 + a_tot[c]);
            }
        } else {
            fill3(a, 1.0);
            for (int c = 0; c < 3; ++c) b[c] = a_tot[c];
        }
        Blur::Mix mix;
        mix.x = &raw;
        for (int c = 0; c < 3; ++c) { mix.a[c] = a[c]; mix.b[c] = b[c]; }
        Image mixed;
        if (!blur_.mixture(raw, blurs.bounces, mixed, error, 3.0, &mix)) return false;
        raw = mixed;
    }
    out = raw;
    return true;
}

bool Pipeline::node_expose_log(const Image& in, Image& out, std::string& error) {
    Timer t(this, "filming.expose.log");
    // `black_white_filming_exposure_correction` is 1.0 for negative film and
    // for a print-side scan, which is every configuration the wire can reach
    // today; positive film scanned directly is the one that is not.
    double correction[3];
    fill3(correction, 1.0);
    if (bw_active_ && params_.io.scan_film && params_.film.info.is_positive()) {
        error = "black/white correction on a directly scanned positive film is not implemented "
                "by the native engine";
        return false;
    }
    const float k[3] = {float(correction[0]), float(correction[1]), float(correction[2])};
    gpu::BufferRef k_buf = gpu_->upload(k, sizeof k, error);
    if (!k_buf) return false;
    if (!alloc_like(in, out, error)) return false;
    const uint32_t n[1] = {uint32_t(in.elements())};
    return gpu_->dispatch("spk_log10_guarded",
                          {gpu::Arg::buf(in.buf), gpu::Arg::buf(k_buf), gpu::Arg::inline_bytes(n, 1),
                           gpu::Arg::buf(out.buf)},
                          in.elements(), error);
}

// ---------------------------------------------------------------------------
// filming.develop
// ---------------------------------------------------------------------------

bool Pipeline::node_film_curves(const Image& in, Image& out, std::string& error) {
    Timer t(this, "filming.develop.curves");
    return curve_interp(in, baked_.film_curve_x, baked_.film_curve_inv, baked_.film_curve_y,
                        baked_.film_curve_k, out, error);
}

// `node_expose_log` and `node_film_curves` as one kernel with both outputs (`spk_log_curves`).
bool Pipeline::node_log_and_curves(const Image& in, Image& log, Image& cmy, std::string& error) {
    Timer t(this, "filming.expose.log");
    if (bw_active_ && params_.io.scan_film && params_.film.info.is_positive()) {
        error = "black/white correction on a directly scanned positive film is not implemented "
                "by the native engine";
        return false;
    }
    const float k[3] = {1.0f, 1.0f, 1.0f};   // `node_expose_log`'s correction, which is 1
    gpu::BufferRef k_buf = gpu_->upload(k, sizeof k, error);
    if (!k_buf) return false;
    if (!alloc_like(in, log, error) || !alloc_like(in, cmy, error)) return false;
    const uint32_t meta[2] = {uint32_t(baked_.film_curve_k), uint32_t(in.pixels())};
    return gpu_->dispatch("spk_log_curves",
                          {gpu::Arg::buf(in.buf), gpu::Arg::buf(k_buf), gpu::Arg::buf(baked_.film_curve_x),
                           gpu::Arg::buf(baked_.film_curve_inv), gpu::Arg::buf(baked_.film_curve_y),
                           gpu::Arg::inline_bytes(meta, 2), gpu::Arg::buf(log.buf), gpu::Arg::buf(cmy.buf)},
                          in.pixels(), error);
}

bool Pipeline::node_dir_couplers(const Image& cmy, const Image& log_raw, Image& out,
                                 std::string& error) {
    const DirCouplersParams& dcp = params_.film_render.dir_couplers;
    if (!dcp.active) { out = cmy; return true; }
    Timer t(this, "filming.develop.dir_couplers");
    Image corr;
    if (!alloc_like(cmy, corr, error)) return false;
    const uint32_t pos[1] = {params_.film.info.is_positive() ? 1u : 0u};
    const uint32_t n[1] = {uint32_t(cmy.pixels())};
    if (!gpu_->dispatch("spk_couplers_correction",
                        {gpu::Arg::buf(cmy.buf), gpu::Arg::buf(baked_.coupler_matrix),
                         gpu::Arg::buf(baked_.coupler_dmax), gpu::Arg::inline_bytes(pos, 1),
                         gpu::Arg::buf(baked_.coupler_shift), gpu::Arg::inline_bytes(n, 1),
                         gpu::Arg::buf(corr.buf)},
                        cmy.pixels(), error)) return false;

    const std::vector<Blur::Component> diffusion = dir_coupler_diffusion();
    if (!diffusion.empty()) {
        Image diffused;
        if (!blur_.mixture(corr, diffusion, diffused, error)) return false;
        corr = diffused;
    }

#ifdef __APPLE__
    if (!alloc_like(log_raw, out, error)) return false;
    const uint32_t meta[2] = {uint32_t(baked_.film_curve_k), uint32_t(log_raw.pixels())};
    return gpu_->dispatch("spk_dir_finish", {
        gpu::Arg::buf(log_raw.buf), gpu::Arg::buf(baked_.coupler_curve_x),
        gpu::Arg::buf(baked_.coupler_curve_inv), gpu::Arg::buf(baked_.coupler_curve_y),
        gpu::Arg::inline_bytes(meta, 2), gpu::Arg::buf(out.buf), gpu::Arg::buf(corr.buf)
    }, log_raw.pixels(), error);
#else
    // Vulkan keeps its validated kernels until these fusions are ported there.
    double a[3], b[3];
    fill3(a, 1.0); fill3(b, -1.0);
    Image log_raw_0;
    if (!blur_.lincomb(log_raw, corr, a, b, log_raw_0, error)) return false;
    return curve_interp(log_raw_0, baked_.coupler_curve_x, baked_.coupler_curve_inv,
                        baked_.coupler_curve_y, baked_.film_curve_k, out, error);
#endif
}

// RFC-025's strength, as a mix in density of the grained image over the one
// that went in: `in + k * (grained - in)`. It scales the grain's deviation and
// the blur the node applies alike, which is what "less of this film's grain"
// means; a smaller particle would be a different film. At k = 1 the mix is not
// run, so the default is the node as it always was, and at k = 0 neither is
// the model. Pointwise, so a strip's band mixes exactly as the plane would.
bool Pipeline::node_grain(const Image& in, Image& out, std::string& error) {
    const GrainParams& g = params_.film_render.grain;
    if (!g.active || g.amount <= 0.0) { out = in; return true; }
    if (g.amount == 1.0) return grain_realise(in, out, error);
    Image grained;
    if (!grain_realise(in, grained, error)) return false;
    double a[3], b[3];
    fill3(a, 1.0 - g.amount);
    fill3(b, g.amount);
    return blur_.lincomb(in, grained, a, b, out, error);
}

bool Pipeline::grain_realise(const Image& in, Image& out, std::string& error) {
    const GrainParams& g = params_.film_render.grain;
    Timer t(this, "filming.develop.grain");
    const double px = pixel_size_um_;
    // `grain_sampler = "exact"` pins the realisation so an A/B is meaningful;
    // "stochastic" is the product path, where a fresh grain per render is the
    // honest answer. Either way the *distribution* at every density is the
    // same -- which is what the third moment carries.
    // The run's seed, hoisted to `film_prefix`: one realisation per render, so
    // every strip of a striped run comes from the same grain field.
    const uint32_t seed = film_seed_;
    Image grain;
    // Grain Softness (`grain_softness_um`): where its sigma in film pixels is larger than the stock's own grain blur,
    // only the grain's deviation from the clean density takes it, and the clean density keeps the stock's blur. On
    // both paths: the one-layer path is every black-and-white film's, and the Sub-layers switch's off (until
    // 2026-11-24 it ignored the field, so the ruler moved and the picture did not). False where the field does not act,
    // which leaves each path's own tail, byte for byte.
    const double soft_sigma = g.softness_um > 0.0 ? g.softness_um / px : 0.0;
    auto soften = [&](const Image& grained, bool& done) -> bool {
        done = soft_sigma > g.blur;
        if (!done) return true;
        double one[3], neg[3], sigma[3];
        fill3(one, 1.0);
        fill3(neg, -1.0);
        Image deviation, softened, base = in;
        if (!blur_.lincomb(grained, in, one, neg, deviation, error)) return false;
        fill3(sigma, soft_sigma);
        if (!blur_.gaussian(deviation, sigma, softened, error)) return false;
        if (g.blur > 0.0) {
            fill3(sigma, g.blur);
            if (!blur_.gaussian(in, sigma, base, error)) return false;
        }
        return blur_.lincomb(base, softened, one, one, out, error);
    };
    bool softened = false;
    bool drawn = false;   // by `grain_draw.h`: the base density already off

    if (g.sublayers_active) {
        const size_t k = params_.film.data.n_exposure;
        float lp[36];
        double sigma_particle[3][3];
        bool dye_clouds = false;
        grain_constants(lp, sigma_particle, dye_clouds);
        gpu::BufferRef lp_buf = gpu_->upload(lp, sizeof lp, error);
        if (!lp_buf) return false;

        // The micro-structure multiplies the counts with their base on: those are drawn the old way.
        if (!dye_clouds && !(g.micro_structure[1] * 0.001 / px > 0.05) && !grain_draws(in, lp, 0, seed, grain, drawn, error)) return false;
        if (drawn) {
            // The same distribution from one uniform a channel.
        } else if (!dye_clouds) {
            if (!alloc_like(in, grain, error)) return false;
            const uint32_t meta[4] = {uint32_t(k), uint32_t(in.pixels()),
                                      params_.film.info.is_positive() ? 1u : 0u, seed};
            std::vector<gpu::Arg> args = {
                gpu::Arg::buf(in.buf), gpu::Arg::buf(baked_.grain_xa),
                gpu::Arg::buf(baked_.grain_inv), gpu::Arg::buf(baked_.grain_ylay),
                gpu::Arg::buf(lp_buf), gpu::Arg::buf(baked_.grain_streams),
                gpu::Arg::inline_bytes(meta, 4), gpu::Arg::buf(grain.buf)};
            std::array<uint32_t, 4> at{};
            if (region_) { at = region_index(in.w); args.push_back(gpu::Arg::inline_bytes(at.data(), 4)); }
            if (!gpu_->dispatch(region_ ? "spk_grain_layers_region" : "spk_grain_layers", args,
                                in.pixels(), error)) return false;
        } else {
            // The dye-cloud blur is per (sub-layer, channel), so each
            // sub-layer is drawn on its own, blurred with that sub-layer's
            // per-channel sigma, and accumulated -- which is what the
            // reference's `layer_particle_model(blur_particle=...)` does.
            grain.h = in.h; grain.w = in.w; grain.c = 3;
            grain.buf = gpu_->alloc_zeroed(in.bytes(), error);
            if (!grain.buf) return false;
            for (uint32_t sl = 0; sl < 3; ++sl) {
                Image layer;
                if (!alloc_like(in, layer, error)) return false;
                const uint32_t meta[5] = {uint32_t(k), uint32_t(in.pixels()),
                                          params_.film.info.is_positive() ? 1u : 0u, seed, sl};
                std::vector<gpu::Arg> args = {
                    gpu::Arg::buf(in.buf), gpu::Arg::buf(baked_.grain_xa),
                    gpu::Arg::buf(baked_.grain_inv), gpu::Arg::buf(baked_.grain_ylay),
                    gpu::Arg::buf(lp_buf), gpu::Arg::buf(baked_.grain_streams),
                    gpu::Arg::inline_bytes(meta, 5), gpu::Arg::buf(layer.buf)};
                std::array<uint32_t, 4> at{};
                if (region_) { at = region_index(in.w); args.push_back(gpu::Arg::inline_bytes(at.data(), 4)); }
                if (!gpu_->dispatch(region_ ? "spk_grain_layer_one_region" : "spk_grain_layer_one", args,
                                    in.pixels(), error)) return false;
                double sigma[3];
                for (int ch = 0; ch < 3; ++ch)
                    sigma[ch] = sigma_particle[sl][size_t(ch)] > kMinEffectiveBlurSigma
                              ? sigma_particle[sl][size_t(ch)] : 0.0;
                double one[3];
                fill3(one, 1.0);
                Image accumulated;
                if (!blur_.gaussian(layer, sigma, accumulated, error, 3.0, &grain, one)) return false;
                grain = accumulated;
            }
        }
    } else {
        double density_max[3], n_particles[3];
        const int nsub = std::max(1, g.n_sub_layers);
        float lp[12];
        for (int ch = 0; ch < 3; ++ch) {
            density_max[ch] = params_.film.density_max[ch] + g.density_min[ch];
            n_particles[ch] = px * px / (g.particle_area_um2 * g.particle_scale[ch]);
            if (nsub > 1) n_particles[ch] /= double(nsub);
            lp[4 * ch + 0] = float(g.density_min[ch]);
            lp[4 * ch + 1] = float(density_max[ch]);
            lp[4 * ch + 2] = float(n_particles[ch]);
            lp[4 * ch + 3] = float(g.uniformity[ch]);
        }
        Image scaled;
        {
            float one[36] = {};
            std::memcpy(one, lp, sizeof lp);
            if (!grain_draws(in, one, nsub, seed, scaled, drawn, error)) return false;
        }
        if (!drawn) {
        gpu::BufferRef lp_buf = gpu_->upload(lp, sizeof lp, error);
        const uint32_t streams[3] = {0, 1, 2};
        gpu::BufferRef streams_buf = gpu_->upload_u32(streams, 3, error);
        if (!lp_buf || !streams_buf) return false;
        if (!alloc_like(in, grain, error)) return false;
        const uint32_t meta[3] = {uint32_t(in.pixels()), uint32_t(nsub), seed};
        std::vector<gpu::Arg> args = {gpu::Arg::buf(in.buf), gpu::Arg::buf(lp_buf), gpu::Arg::buf(streams_buf),
                                      gpu::Arg::inline_bytes(meta, 3), gpu::Arg::buf(grain.buf)};
        std::array<uint32_t, 4> at{};
        if (region_) { at = region_index(in.w); args.push_back(gpu::Arg::inline_bytes(at.data(), 4)); }
        if (!gpu_->dispatch(region_ ? "spk_grain_simple_region" : "spk_grain_simple", args,
                            in.pixels(), error)) return false;
        double s[3], t0[3];
        fill3(s, 1.0 / double(nsub));
        for (int c = 0; c < 3; ++c) t0[c] = -g.density_min[c];
        if (!blur_.affine(grain, s, t0, scaled, error)) return false;
        }
        if (!soften(scaled, softened)) return false;
        if (softened) return true;
        if (g.blur > kMinEffectiveBlurSigma) {
            double sigma[3];
            fill3(sigma, g.blur);
            return blur_.gaussian(scaled, sigma, out, error);
        }
        out = scaled;
        return true;
    }

    // --- the sub-layer path's tail: micro-structure, then density_min, then
    // the overall grain blur. The order is the reference's.
    const double blur_px = g.micro_structure[0] / px;
    const double micro_sigma = g.micro_structure[1] * 0.001 / px;
    if (micro_sigma > 0.05) {
        Image field;
        if (!lognormal_field(in.h, in.w, 1.0, micro_sigma, seed, 100, true, field, error)) return false;
        if (blur_px > kMinEffectiveBlurSigma) {
            double sigma[3];
            fill3(sigma, blur_px);
            Image blurred;
            if (!blur_.gaussian(field, sigma, blurred, error)) return false;
            field = blurred;
        }
        Image multiplied;
        if (!alloc_like(grain, multiplied, error)) return false;
        const uint32_t n[1] = {uint32_t(grain.elements())};
        if (!gpu_->dispatch("spk_mul",
                            {gpu::Arg::buf(grain.buf), gpu::Arg::buf(field.buf),
                             gpu::Arg::inline_bytes(n, 1), gpu::Arg::buf(multiplied.buf)},
                            grain.elements(), error)) return false;
        grain = multiplied;
    }
    double s[3], t0[3];
    fill3(s, 1.0);
    for (int c = 0; c < 3; ++c) t0[c] = -g.density_min[c];
    Image shifted = grain;
    if (!drawn && !blur_.affine(grain, s, t0, shifted, error)) return false;
    // Keep the picture's existing blur and apply the larger film-space sigma only to the grain deviation.
    if (!soften(shifted, softened)) return false;
    if (softened) return true;
    if (g.blur > 0.0) {
        double sigma[3];
        fill3(sigma, g.blur);
        return blur_.gaussian(shifted, sigma, out, error);
    }
    out = shifted;
    return true;
}

// ---------------------------------------------------------------------------
// printing
// ---------------------------------------------------------------------------

namespace {






}  // namespace

bool Pipeline::refresh_print_constants(std::string& error) {
    // Every value here changes when a filter shift does, and the filter shifts
    // are live-mutable -- the caller writes them straight onto this pipeline
    // between renders. So they are re-derived per print run, exactly as the
    // reference's node body recomputes them per call.
    if (!print_constants(*colour_, *blob_, params_, tc_lut_host_, baked_.tc_lut_side,
                         print_constants_, error)) return false;

    const SpectralConstants& sc = print_constants_.spectral;
    print_chd_ = gpu_->upload_persistent_f32(sc.channel_density.data(), sc.channel_density.size(), error);
    print_base_ = gpu_->upload_persistent_f32(sc.base_density.data(), sc.base_density.size(), error);
    print_ixs_ = gpu_->upload_persistent_f32(sc.illum_x_sens.data(), sc.illum_x_sens.size(), error);
    if (!print_chd_ || !print_base_ || !print_ixs_) return false;
    if (!spectral_rows(sc.channel_density, sc.base_density, sc.illum_x_sens, print_rows_, error)) return false;

    for (int c = 0; c < 3; ++c) {
        print_gain_[c] = print_constants_.gain[c];
        print_offset_[c] = print_constants_.offset[c];
    }
    log_raw_print_black_.assign(print_constants_.log_raw_black, print_constants_.log_raw_black + 3);
    log_raw_print_white_.assign(print_constants_.log_raw_white, print_constants_.log_raw_white + 3);
    have_print_references_ = true;

    if (!update_bw_references(error)) return false;
    const double bw_gain = print_exposure_bw_gain(params_, y_black_, y_white_,
                                                  black_level_, white_level_);
    for (int c = 0; c < 3; ++c)
        print_exposure_gain_[c] = params_.enlarger.print_exposure * bw_gain;
    return true;
}

void Pipeline::correction_line(double& m, double& q, double& midgray_corrected) const {
    // `_correction_fucntion`: a clipped linear map taking the measured black
    // and white to the requested levels. With only one of the two corrections
    // on, the *other* end is left where the medium puts it.
    double white = white_level_, black = black_level_;
    if (params_.scanner.black_correction && !params_.scanner.white_correction) white = y_white_;
    if (params_.scanner.white_correction && !params_.scanner.black_correction) black = y_black_;
    m = (white - black) / (y_white_ - y_black_ + 1e-10);
    q = black - m * y_black_;
    midgray_corrected = (kMidgray - q) / m;
}

bool Pipeline::update_bw_references(std::string& error) {
    if (!bw_active_) return true;
    if (params_.io.scan_film) {
        if (params_.film.info.is_positive()) {
            error = "black/white correction on a directly scanned positive film is not implemented "
                    "by the native engine";
            return false;
        }
        return true;   // negative film scanned directly is not corrected
    }
    if (params_.print.info.is_positive() || !have_print_references_) return true;

    // The paper's own black and white: develop the two reference exposures on
    // the paper's *raw* curves, then read their Y through the scanner.
    const Profile& print = params_.print;
    const size_t k = print.data.n_exposure;
    // Read the already-narrowed float32 tables once per update, outside the
    // two-pixel calculation. Reconstructing from double setup constants would
    // change the scanner's rounding and the black/white correction.
    float chd[kNumWavelengths * 3], base[kNumWavelengths], ixs[kNumWavelengths * 3];
    if (!gpu_->read(baked_.scan_chd.get(), 0, chd, sizeof chd, error) ||
        !gpu_->read(baked_.scan_base.get(), 0, base, sizeof base, error) ||
        !gpu_->read(baked_.scan_ixs.get(), 0, ixs, sizeof ixs, error)) return false;
    auto develop_and_y = [&](const Vec& log_raw) -> double {
        double cmy[3];
        for (int c = 0; c < 3; ++c) {
            Vec xs(k), ys(k);
            for (size_t i = 0; i < k; ++i) {
                xs[i] = print.data.log_exposure[i];
                ys[i] = print.data.density_curves[3 * i + size_t(c)];
            }
            cmy[c] = interp(log_raw[size_t(c)], xs.data(), ys.data(), k);
        }
        // The scanner's spectral integral on one pixel, with the constants the
        // build already prepared.
        double acc = 0.0;
        for (size_t l = 0; l < kNumWavelengths; ++l) {
            double d = double(base[l]);
            for (int c = 0; c < 3; ++c) d += cmy[c] * double(chd[3 * l + size_t(c)]);
            acc += std::exp2(-d * 3.321928094887362) * double(ixs[3 * l + 1]);   // the Y row
        }
        return std::fmax(acc, 0.0) + 1e-10;
    };
    y_black_ = develop_and_y(log_raw_print_black_);
    y_white_ = develop_and_y(log_raw_print_white_);
    return true;
}

bool Pipeline::node_enlarger_spectral(const Image& in, Image& out, std::string& error) {
    Timer t(this, "printing.expose.enlarger_spectral");
    return spectral(in, print_rows_.chd, print_rows_.base, print_rows_.ixs, print_gain_, print_offset_,
                    /*log_out=*/true, print_rows_.n, out, error);
}

bool Pipeline::node_print_exposure(const Image& in, Image& out, std::string& error) {
    Timer t(this, "printing.expose.print_exposure");
    const float k[3] = {float(print_exposure_gain_[0]), float(print_exposure_gain_[1]),
                        float(print_exposure_gain_[2])};
    gpu::BufferRef k_buf = gpu_->upload(k, sizeof k, error);
    if (!k_buf) return false;
    if (!alloc_like(in, out, error)) return false;
    const uint32_t n[1] = {uint32_t(in.elements())};
    return gpu_->dispatch("spk_print_exposure",
                          {gpu::Arg::buf(in.buf), gpu::Arg::buf(k_buf), gpu::Arg::inline_bytes(n, 1),
                           gpu::Arg::buf(out.buf)},
                          in.elements(), error);
}

bool Pipeline::node_print_curves(const Image& in, Image& out, std::string& error) {
    Timer t(this, "printing.develop.print_curves");
    return curve_interp(in, baked_.print_curve_x, baked_.print_curve_inv, baked_.print_curve_y,
                        baked_.print_curve_k, out, error);
}

// ---------------------------------------------------------------------------
// scanning
// ---------------------------------------------------------------------------

bool Pipeline::node_scan_spectral(const Image& in, Image& out, std::string& error) {
    Timer t(this, "scanning.scan_spectral");
    double gain[3], offset[3];
    fill3(gain, 1.0);
    fill3(offset, 0.0);
    // `log_out = false` returns `max(v, 0) + 1e-10`, which is exactly
    // `10 ** log10(max(v, 0) + 1e-10)` -- the reference's round trip, with the
    // log and the exponent cancelled rather than evaluated.
    if (!scan_hdr_.active)
        return spectral(in, scan_rows_.chd, scan_rows_.base, scan_rows_.ixs, gain, offset,
                        /*log_out=*/false, scan_rows_.n, out, error);
    // `scan_hdr`: each layer read back from the develop's squeezed range (below
    // the clear base past its shoulder) in a pass of its own, then today's
    // integral. The scan's gain stays 1: the output's gamut compression reads
    // absolute lightness, so the rendition is scaled after it
    // (`node_scan_hdr_scale`), never before.
    Image expanded;
    if (!alloc_like(in, expanded, error)) return false;
    // The kernel's bound is a pixel count (it reads three channels a thread).
    // `elements()` would be safe only because `dispatchThreads` launches
    // exactly `pixels()`; this states the bound the kernel means.
    const uint32_t n[1] = {uint32_t(in.pixels())};
    if (!gpu_->dispatch("spk_scan_hdr_expand",
                        {gpu::Arg::buf(in.buf), gpu::Arg::buf(baked_.scan_hdr_table),
                         gpu::Arg::inline_bytes(n, 1), gpu::Arg::buf(expanded.buf)},
                        in.pixels(), error)) return false;
    return spectral(expanded, scan_rows_.chd, scan_rows_.base, scan_rows_.ixs, gain, offset,
                    /*log_out=*/false, scan_rows_.n, out, error);
}

// RFC-028. The negative read in printing density with the base removed per
// wavelength (the existing spectral kernel with a zero base), each channel
// reversed on the film's own neutral curve (the existing curve kernel), then
// one pass for the colour step, the optional blue-sector compensation and the
// Cineon-style log encode. The live print controls arrive as log offsets.
bool Pipeline::node_digital_intermediate(const Image& in, Image& out, std::string& error) {
    Timer t(this, "scanning.digital_intermediate");
    double gain[3], offset[3];
    fill3(gain, 1.0);
    fill3(offset, 0.0);
    Image log_t, positive;
    if (!spectral(in, di_rows_.chd, di_rows_.base, di_rows_.ixs, gain, offset,
                  /*log_out=*/true, di_rows_.n, log_t, error)) return false;
    if (!curve_interp(log_t, baked_.di_curve_x, baked_.di_curve_inv, baked_.di_curve_y,
                      di_.curve.k, positive, error)) return false;
    float p[42];
    di_encode_block(p);
    gpu::BufferRef p_buf = gpu_->upload(p, sizeof p, error);
    if (!p_buf) return false;
    if (!alloc_like(positive, out, error)) return false;
    const uint32_t n[1] = {uint32_t(positive.pixels())};
    return gpu_->dispatch("spk_di_encode",
                          {gpu::Arg::buf(positive.buf), gpu::Arg::buf(p_buf), gpu::Arg::inline_bytes(n, 1),
                           gpu::Arg::buf(out.buf)},
                          positive.pixels(), error);
}

// `spk_di_encode`'s block, for that kernel and for the direct pass (`print_variants.cpp`).
void Pipeline::di_encode_block(float p[42]) const {
    double live[3];
    di_live_offsets(params_, live);
    const bool comp = params_.io.digital_intermediate_blue_compensation;
    for (int i = 0; i < 9; ++i) p[i] = float(di_.matrix[i]);
    for (int i = 0; i < 3; ++i) p[9 + i] = float(live[i]);
    for (int i = 0; i < 9; ++i) p[12 + i] = float(di_.to_lms[i]);
    for (int i = 0; i < 9; ++i) p[21 + i] = float(di_.from_lms[i]);
    p[30] = comp ? 1.0f : 0.0f;
    p[31] = float(di_.blue_delta_deg);
    p[32] = float(di_.blue_kappa);
    p[33] = float(kDiBlueHueCentre);
    p[34] = float(kDiBlueHueHalfWidth);
    p[35] = float(kDiBlueChromaLo);
    p[36] = float(kDiBlueChromaHi);
    p[37] = float(kDiCineonWhite);
    p[38] = float(kDiCineonPerDecade);
    p[39] = float(kDiCineonMax);
    p[40] = float(di_.positive_floor);
    p[41] = float(di_cineon_black_offset());
}

bool Pipeline::node_bw_correction(const Image& in, Image& out, std::string& error) {
    if (!bw_active_) { out = in; return true; }
    if (params_.io.scan_film && !params_.film.info.is_positive()) { out = in; return true; }
    Timer t(this, "scanning.bw_correction");
    // `black_white_xyz_correction`: scale XYZ by the correction the *Y*
    // channel needs, so the correction is a luminance stretch and not a
    // per-channel one.
    double m = 1.0, q = 0.0, midgray_corrected = kMidgray;
    correction_line(m, q, midgray_corrected);
    const float p[2] = {float(m), float(q)};
    gpu::BufferRef p_buf = gpu_->upload(p, sizeof p, error);
    if (!p_buf) return false;
    if (!alloc_like(in, out, error)) return false;
    const uint32_t n[1] = {uint32_t(in.pixels())};
    return gpu_->dispatch("spk_bw_correct",
                          {gpu::Arg::buf(in.buf), gpu::Arg::buf(p_buf), gpu::Arg::inline_bytes(n, 1),
                           gpu::Arg::buf(out.buf)},
                          in.pixels(), error);
}

bool Pipeline::node_glare(const Image& in, Image& out, std::string& error) {
    if (params_.io.scan_film || di_active_) { out = in; return true; }
    const GlareParams& glare = params_.print_render.glare;
    // RFC-025: the strength scales `percent`, so a mean and a spread move
    // together, as a hazier enlarger's would. × 1.0 is exact.
    //
    // RFC-034 adds the other half, on the same rule as halation: the amount is
    // an area multiplier, so the veil's own scale — the blobs the field is
    // made of, `blur` in pixels at the full tier — takes its square root.
    const double percent = glare.percent * glare.amount;
    if (!glare.active || percent <= 0.0) { out = in; return true; }
    Timer t(this, "scanning.glare");
    Image field;
    // `print_seed_`: hoisted to `print_prefix`, one field per render.
    if (!lognormal_field(in.h, in.w, percent, glare.roughness * percent,
                         print_seed_, 200, false, field, error)) return false;
    // Pixels *at the full tier*, scaled to this one: the parameter is a
    // fraction of the frame, not of the film (see `GlareParams::blur`), so the
    // export is exactly what it always was and the canvas is what moves.
    const double ratio = tier_ratio();
    const double radius = std::sqrt(std::max(glare.amount, 0.0));
    if (glare.blur > 0.0) {
        double sigma[3];
        fill3(sigma, glare.blur * ratio * radius);
        Image blurred;
        if (!blur_.gaussian(field, sigma, blurred, error)) return false;
        field = blurred;
    }
    if (!alloc_like(in, out, error)) return false;
    const uint32_t n[1] = {uint32_t(in.elements())};
    return gpu_->dispatch("spk_glare_add",
                          {gpu::Arg::buf(in.buf), gpu::Arg::buf(field.buf),
                           gpu::Arg::buf(baked_.glare_illuminant), gpu::Arg::inline_bytes(n, 1),
                           gpu::Arg::buf(out.buf)},
                          in.elements(), error);
}

// The enlarger on a minilab pair (2026-11-10). The table is the pair's print at the enlarger's rest, and the
// node replaced the whole optical printing stage, so Brightness, Yellow, Magenta and Pre-flash moved nothing
// (measured: 0.000 at every level on Portra 400 / Portra Endura, where the optical path moves mid-grey by
// 0.34 a stop). They act where the enlarger acts -- on the light through the negative, before the table: the
// kernel's epilogue `a * gain + offset`, per channel, at rest {1,1,1,0,0,0} (the picture to the bit).
//
// The numbers are the optical path's own, at mid-grey: `print_constants` at these settings and at rest. A
// channel's gain is the print exposure times the ratio of mid-grey's normalised paper exposure (gain x raw:
// the filters' colour, with the normalisation's brightness taken out as the optical path takes it out); the
// pre-flash is its offset as a share of mid-grey's exposure at rest, carried onto the table's own mid-grey
// exposure. The table's channels are the paper's (`DiConstants::ixs` is the paper's printing density).
bool Pipeline::minilab_enlarger(float ep[6], std::string& error) {
    const EnlargerParams& en = params_.enlarger;
    if (en.print_exposure == 1.0 && en.y_filter_shift == 0.0 && en.m_filter_shift == 0.0 && en.preflash_exposure <= 0.0)
        return true;
    Params rest = params_;
    rest.enlarger.print_exposure = 1.0;
    rest.enlarger.y_filter_shift = rest.enlarger.m_filter_shift = 0.0;
    rest.enlarger.preflash_exposure = 0.0;
    PrintConstants at, base;
    if (!print_constants(*colour_, *blob_, params_, tc_lut_host_, baked_.tc_lut_side, at, error)) return false;
    if (!print_constants(*colour_, *blob_, rest, tc_lut_host_, baked_.tc_lut_side, base, error)) return false;
    // Mid-grey's normalised paper exposure, per channel: gain x sum(10^-d * light * sensitivity).
    auto midgray = [](const PrintConstants& pc, double m[3]) {
        m[0] = m[1] = m[2] = 0.0;
        for (size_t l = 0; l < kNumWavelengths; ++l) {
            const double t = std::pow(10.0, -pc.density_spectral_midgray[l]) * pc.print_illuminant[l];
            if (!std::isfinite(t)) continue;
            for (int c = 0; c < 3; ++c) m[c] += t * pc.paper_sensitivity[3 * l + size_t(c)];
        }
        for (int c = 0; c < 3; ++c) m[c] *= pc.gain[c];
    };
    double m_at[3], m_rest[3];
    midgray(at, m_at);
    midgray(base, m_rest);
    // The table's own mid-grey exposure: the film's dyes above its base, through the paper's printing density.
    double a_mid[3] = {0, 0, 0};
    for (size_t l = 0; l < kNumWavelengths; ++l) {
        const double d = base.density_spectral_midgray[l] - base.spectral.base_density[l];
        const double t = std::pow(10.0, -d);
        if (!std::isfinite(t)) continue;
        for (int c = 0; c < 3; ++c) a_mid[c] += t * di_.ixs[3 * l + size_t(c)];
    }
    const double pe = en.print_exposure;
    for (int c = 0; c < 3; ++c) {
        const double ref = std::fmax(m_rest[c], 1e-12);
        ep[c] = float(pe * m_at[c] / ref);
        ep[3 + c] = float(pe * at.offset[c] / ref * a_mid[c]);
    }
    return true;
}

bool Pipeline::node_minilab(const Image& in, Image& out, std::string& error) {
    Timer t(this, "printing.minilab");
    if (!alloc_like(in, out, error)) return false;
    const uint32_t meta[6] = {uint32_t(in.pixels()), di_rows_.n, uint32_t(di_.curve.k), minilab_side_,
                              print_rows_.n, uint32_t(baked_.print_curve_k)};
    float pe[9];
    for (int c = 0; c < 3; ++c) {
        pe[c] = float(print_gain_[c]);
        pe[3 + c] = float(print_offset_[c]);
        pe[6 + c] = float(print_exposure_gain_[c]);
    }
    float ep[6] = {1, 1, 1, 0, 0, 0};
    if (!minilab_enlarger(ep, error)) return false;
    // The toe guard (core/minilab.hpp): lo[3] its start, lo[4] 1 / its width, both in the table's
    // own log-positive, which is density over Cineon's 0.6. `SPK_MINILAB_TOE_GUARD=0` is the table
    // alone, for the comparison (tests/minilab_toe_checks.py shows its bars red with it).
    float lo_guard[5] = {minilab_lo_[0], minilab_lo_[1], minilab_lo_[2],
                         float(kMinilabToeDensityLo / kDiCineonNegativeGamma),
                         float(kDiCineonNegativeGamma / (kMinilabToeDensityHi - kMinilabToeDensityLo))};
    if (const char* sw = std::getenv("SPK_MINILAB_TOE_GUARD"); sw && std::string(sw) == "0") lo_guard[4] = 0.0f;
#ifndef __APPLE__
    // spk_minilab.comp has not been given the guard yet (it needs the print's seven buffers and
    // a Vulkan run to hold it to Metal): off Apple the table prints alone, as it did.
    const uint32_t meta_table[4] = {meta[0], meta[1], meta[2], meta[3]};
    return gpu_->dispatch("spk_minilab", {
        gpu::Arg::buf(in.buf), gpu::Arg::buf(di_rows_.chd), gpu::Arg::buf(di_rows_.base),
        gpu::Arg::buf(di_rows_.ixs), gpu::Arg::inline_bytes(ep, 6), gpu::Arg::inline_bytes(meta_table, 4),
        gpu::Arg::buf(baked_.di_curve_x), gpu::Arg::buf(baked_.di_curve_inv), gpu::Arg::buf(baked_.di_curve_y),
        gpu::Arg::buf(minilab_table_), gpu::Arg::inline_bytes(minilab_lo_, 3),
        gpu::Arg::inline_bytes(minilab_inv_, 3), gpu::Arg::buf(out.buf)
    }, in.pixels(), error);
#else
    return gpu_->dispatch("spk_minilab", {
        gpu::Arg::buf(in.buf), gpu::Arg::buf(di_rows_.chd), gpu::Arg::buf(di_rows_.base),
        gpu::Arg::buf(di_rows_.ixs), gpu::Arg::inline_bytes(ep, 6), gpu::Arg::inline_bytes(meta, 6),
        gpu::Arg::buf(baked_.di_curve_x), gpu::Arg::buf(baked_.di_curve_inv), gpu::Arg::buf(baked_.di_curve_y),
        gpu::Arg::buf(minilab_table_), gpu::Arg::inline_bytes(lo_guard, 5),
        gpu::Arg::inline_bytes(minilab_inv_, 3), gpu::Arg::buf(out.buf),
        gpu::Arg::buf(print_rows_.chd), gpu::Arg::buf(print_rows_.base), gpu::Arg::buf(print_rows_.ixs),
        gpu::Arg::inline_bytes(pe, 9), gpu::Arg::buf(baked_.print_curve_x),
        gpu::Arg::buf(baked_.print_curve_inv), gpu::Arg::buf(baked_.print_curve_y)
    }, in.pixels(), error);
#endif
}

// The enlarger's filters, as the negative's reading sees them. A filter shift is a
// colour balance: it multiplies each paper layer's exposure, which is the same as
// the layer under it having recorded that much less density -- that much less
// light, through the layer's own contrast. The ratios are the optical path's, at
// mid-grey, exactly as `minilab_enlarger` takes them. At rest: zero.
bool Pipeline::negative_hue_offsets(double out[3], std::string& error) {
    out[0] = out[1] = out[2] = 0.0;
    const EnlargerParams& en = params_.enlarger;
    if (en.y_filter_shift == 0.0 && en.m_filter_shift == 0.0) return true;
    Params rest = params_;
    rest.enlarger.y_filter_shift = rest.enlarger.m_filter_shift = 0.0;
    PrintConstants base;
    if (!print_constants(*colour_, *blob_, rest, tc_lut_host_, baked_.tc_lut_side, base, error)) return false;
    auto midgray = [](const PrintConstants& pc, double m[3]) {
        m[0] = m[1] = m[2] = 0.0;
        for (size_t l = 0; l < kNumWavelengths; ++l) {
            const double t = std::pow(10.0, -pc.density_spectral_midgray[l]) * pc.print_illuminant[l];
            if (!std::isfinite(t)) continue;
            for (int c = 0; c < 3; ++c) m[c] += t * pc.paper_sensitivity[3 * l + size_t(c)];
        }
        for (int c = 0; c < 3; ++c) m[c] *= pc.gain[c];
    };
    double m_at[3], m_rest[3];
    midgray(print_constants_, m_at);   // `refresh_print_constants` ran at the top of this print
    midgray(base, m_rest);
    for (int c = 0; c < 3; ++c)
        out[c] = -std::log10(std::fmax(m_at[c], 1e-30) / std::fmax(m_rest[c], 1e-30)) / negative_hue_.gamma_ref[c];
    return true;
}

bool Pipeline::negative_hue_params(float p[60], std::string& error) {
    const NegativeHue& nh = negative_hue_;
    double offset[3];
    if (!negative_hue_offsets(offset, error)) return false;
    for (int i = 0; i < 60; ++i) p[i] = 0.0f;
    for (int c = 0; c < 3; ++c) {
        p[c] = float(1.0 / nh.neutral[c]);
        p[4 + c] = float(nh.layer_lo[c]);
        p[36 + c] = float(nh.layer_scale[c]);
    }
    p[3] = float(1.0 / kNegativeHueLightness);
    p[7] = float(kNegativeHueWeightFloor);
    for (int i = 0; i < 9; ++i) {
        p[9 + i] = float(nh.scan_to_d65[i]);
        p[18 + i] = float(nh.d65_to_scan[i]);
    }
    for (int c = 0; c < 3; ++c) p[27 + c] = float(offset[c]);
    p[30] = float(kNegativeHueChromaLo);
    p[31] = float(1.0 / (kNegativeHueChromaHi - kNegativeHueChromaLo));
    p[32] = float(kNegativeHueUnreliability);
    p[33] = float(kNegativeHueGamutKnee);
    p[34] = float(nh.gamut_l_lo);
    p[35] = float(double(kNegativeHueGamutLevels - 1) / std::fmax(nh.gamut_l_hi - nh.gamut_l_lo, 1e-6));
    // On a film-edge canvas the hue is the picture's alone. The rebate -- the edge print, the
    // fog, the light through the perforations -- is light no scene produced: there is no colour
    // "that went in" for the reading to return, and the edge print's colour was set against
    // scans of real strips through the optical print (`overscan_checks.py`, CineStill's among
    // them). So outside the gate's rectangle the print is the optical one, to the bit. The
    // rectangle, not the gate's exact outline: its corners and wobble are a fraction of a
    // millimetre, where the picture is already fading into the gate's shadow.
    if (overscan_wanted() && overscan_.valid) {
        const OverscanLayout& L = overscan_;
        p[40] = 1.0f;
        p[41] = float(L.canvas_w);
        p[42] = float(band_row0_);
        p[43] = float(L.px);
        for (int i = 0; i < 4; ++i) p[44 + i] = float(L.A[i]);
        p[48] = float(L.cs); p[49] = float(L.ct); p[50] = float(L.cu); p[51] = float(L.cv);
        p[52] = float(L.gate_s0); p[53] = float(L.gate_t0);
        p[54] = float(L.gate_along); p[55] = float(L.gate_across);
        p[56] = float(L.pair_adv);
    }
    return true;
}

bool Pipeline::node_negative_hue(const Image& negative, const Image& in, Image& out, std::string& error) {
    Timer t(this, "printing.negative_hue");
    const NegativeHue& nh = negative_hue_;
    float p[60];
    if (!negative_hue_params(p, error)) return false;
    gpu::BufferRef p_buf = gpu_->upload(p, sizeof p, error);
    if (!p_buf) return false;
    if (!alloc_like(in, out, error)) return false;
    (void)nh;
    const uint32_t meta[5] = {uint32_t(in.pixels()), kNegativeHueLayerSamples, kNegativeHueGamutHues,
                              kNegativeHueGamutLevels, kNegativeHueMapSide};
    return gpu_->dispatch("spk_negative_hue",
                          {gpu::Arg::buf(negative.buf), gpu::Arg::buf(in.buf),
                           gpu::Arg::buf(negative_hue_layers_), gpu::Arg::buf(p_buf),
                           gpu::Arg::buf(negative_hue_gamut_), gpu::Arg::buf(negative_hue_map_),
                           gpu::Arg::inline_bytes(meta, 5), gpu::Arg::buf(out.buf)},
                          in.pixels(), error);
}

// The optical print as one pass (`spk_print_fused`): the same four kernels' arithmetic, and the
// hue when the pair has it. Not for a minilab pair (its own node), a contrast mask (its epilogue
// reads a grid) or `scan_hdr` (a positive, scanned): those keep the nodes they had.
bool Pipeline::print_fused_wanted() const {
#ifdef __APPLE__
    return !std::getenv("SPK_PRINT_UNFUSED") && !minilab_active_ && !di_active_ && !params_.io.scan_film &&
           !mask_on_ && !scan_hdr_.active;
#else
    return false;
#endif
}

bool Pipeline::node_print_fused(const Image& in, Image& out, std::string& error) {
    Timer t(this, "printing.fused");
    const bool hue = negative_hue_active_;
    float p[60] = {};
    if (hue && !negative_hue_params(p, error)) return false;
    float e[9];
    for (int c = 0; c < 3; ++c) {
        e[c] = float(print_gain_[c]);
        e[3 + c] = float(print_offset_[c]);
        e[6 + c] = float(print_exposure_gain_[c]);
    }
    gpu::BufferRef p_buf = gpu_->upload(p, sizeof p, error);
    gpu::BufferRef e_buf = gpu_->upload(e, sizeof e, error);
    if (!p_buf || !e_buf) return false;
    if (!alloc_like(in, out, error)) return false;
    // Without the hue its tables are never read; any buffer stands in for them.
    const gpu::BufferRef& any = baked_.print_curve_x;
    const uint32_t meta[9] = {uint32_t(in.pixels()), print_rows_.n, uint32_t(baked_.print_curve_k),
                              kNegativeHueLayerSamples, hue ? 1u : 0u, kNegativeHueGamutHues,
                              kNegativeHueGamutLevels, kNegativeHueMapSide, scan_rows_.n};
    return gpu_->dispatch("spk_print_fused",
                          {gpu::Arg::buf(in.buf), gpu::Arg::buf(print_rows_.chd), gpu::Arg::buf(print_rows_.base),
                           gpu::Arg::buf(print_rows_.ixs), gpu::Arg::buf(e_buf),
                           gpu::Arg::buf(baked_.print_curve_x), gpu::Arg::buf(baked_.print_curve_inv),
                           gpu::Arg::buf(baked_.print_curve_y),
                           gpu::Arg::buf(scan_rows_.chd), gpu::Arg::buf(scan_rows_.base),
                           gpu::Arg::buf(scan_rows_.ixs),
                           gpu::Arg::buf(hue ? negative_hue_layers_ : any),
                           gpu::Arg::buf(p_buf), gpu::Arg::buf(hue ? negative_hue_gamut_ : any),
                           gpu::Arg::buf(hue ? negative_hue_map_ : any),
                           gpu::Arg::inline_bytes(meta, 9), gpu::Arg::buf(out.buf)},
                          in.pixels(), error);
}

bool Pipeline::node_xyz_to_rgb(const Image& in, Image& out, std::string& error) {
    Timer t(this, "scanning.xyz_to_rgb");
    return matmul3(in, baked_.xyz_to_rgb, out, error);
}

bool Pipeline::node_edr(const Image& in, Image& out, std::string& error) {
    // No print profile has no measured paper response, so EDR is explicitly
    // disabled for the direct scan path and leaves its legacy output alone.
    if (!params_.print_render.edr_enabled || params_.io.scan_film) { out = in; return true; }
    Timer t(this, "scanning.edr");
    if (!baked_.edr_params || !baked_.edr_lut) { error = "EDR calibration is not available"; return false; }
    if (!alloc_like(in, out, error)) return false;
    const uint32_t n[1] = {uint32_t(in.pixels())};
    // API-SPEC §25 (the owner, 2026-11-16): under a film edge EDR is the picture's only. The print's curve laid on
    // the whole canvas crushed the rebate and ringed every clear hole ("bizarre dark spot around the white keyholes");
    // the edge, the holes and the edge print now print as without EDR, the picture with it, mixed by where the
    // picture's light is: the gate's coverage blurred as the picture's own edge was (`overscan.metal`, §6.8's three
    // steps). Without a film edge the canvas is the picture: `spk_edr` as before, to the bit.
    if (overscan_wanted()) {
        if (!overscan_.valid || in.w != overscan_.canvas_w || in.h != overscan_.canvas_h) {
            error = "overscan: the print does not match this pipeline's overscan layout";
            return false;
        }
        std::vector<float> P;
        overscan_params_block(P);
        gpu::BufferRef pb = gpu_->upload(P.data(), P.size() * sizeof(float), error);
        Image cov, w;
        if (!pb || !alloc_like(in, cov, error)) return false;
        if (!gpu_->dispatch("spk_overscan_picture_weight",
                            {gpu::Arg::buf(pb), gpu::Arg::inline_bytes(n, 1), gpu::Arg::buf(cov.buf)},
                            in.pixels(), error)) return false;
        const double sigma_px = edr_edge_sigma();
        if (sigma_px > 0.0) {
            double sigma[3];
            fill3(sigma, sigma_px);
            if (!blur_.gaussian(cov, sigma, w, error)) return false;
        } else {
            w = cov;
        }
        cov = Image{};
        return gpu_->dispatch("spk_edr_weighted",
                              {gpu::Arg::buf(in.buf), gpu::Arg::buf(baked_.edr_params),
                               gpu::Arg::buf(baked_.edr_lut), gpu::Arg::inline_bytes(n, 1),
                               gpu::Arg::buf(w.buf), gpu::Arg::buf(pb), gpu::Arg::buf(out.buf)},
                              in.pixels(), error);
    }
    return gpu_->dispatch("spk_edr",
                          {gpu::Arg::buf(in.buf), gpu::Arg::buf(baked_.edr_params),
                           gpu::Arg::buf(baked_.edr_lut), gpu::Arg::inline_bytes(n, 1),
                           gpu::Arg::buf(out.buf)},
                          in.pixels(), error);
}

bool Pipeline::node_xyz_gamut(const Image& in, Image& out, std::string& error) {
    Timer t(this, "scanning.xyz_gamut_fused");
    if (!alloc_like(in, out, error)) return false;
    const uint32_t meta[4] = {uint32_t(in.pixels()), uint32_t(baked_.cam16_nl),
                            uint32_t(baked_.cam16_nh), baked_.cam16_lightness ? 1u : 0u};
    return gpu_->dispatch("spk_xyz_cam16_compress", {
        gpu::Arg::buf(in.buf), gpu::Arg::buf(baked_.cam16_m2x),
        gpu::Arg::buf(baked_.cam16_m2r), gpu::Arg::buf(baked_.cam16_cmax),
        gpu::Arg::buf(baked_.cam16_k), gpu::Arg::inline_bytes(meta, 4),
        gpu::Arg::buf(out.buf), gpu::Arg::buf(baked_.xyz_to_rgb)
    }, in.pixels(), error);
}

bool Pipeline::node_gamut_compress(const Image& in, Image& out, std::string& error) {
    if (params_.io.output_gamut_compress.algorithm == "off") { out = in; return true; }
    Timer t(this, "scanning.gamut_compress");
    if (!alloc_like(in, out, error)) return false;
    const uint32_t meta[4] = {uint32_t(in.pixels()), uint32_t(baked_.cam16_nl),
                              uint32_t(baked_.cam16_nh), baked_.cam16_lightness ? 1u : 0u};
    return gpu_->dispatch("spk_cam16ucs_compress",
                          {gpu::Arg::buf(in.buf), gpu::Arg::buf(baked_.cam16_m2x),
                           gpu::Arg::buf(baked_.cam16_m2r), gpu::Arg::buf(baked_.cam16_cmax),
                           gpu::Arg::buf(baked_.cam16_k), gpu::Arg::inline_bytes(meta, 4),
                           gpu::Arg::buf(out.buf)},
                          in.pixels(), error);
}

// `scan_hdr`'s HDR rendition, brought within the output: x `output_scale`
// after the gamut compression (which reads absolute lightness). Linear, so the
// scanner's blur and sharpening after it commute with it. Absent for today's
// scan and for the stretched SDR rendition.
bool Pipeline::node_scan_hdr_scale(const Image& in, Image& out, std::string& error) {
    if (!scan_hdr_.active || scan_hdr_.stretch || scan_hdr_.output_scale == 1.0) { out = in; return true; }
    Timer t(this, "scanning.scan_hdr_scale");
    return matmul3(in, baked_.scan_hdr_scale, out, error);
}

bool Pipeline::node_scanner_blur(const Image& in, Image& out, std::string& error) {
    const double sigma_px = scanner_blur_sigma();
    if (sigma_px <= 0.0) { out = in; return true; }
    Timer t(this, "scanning.scanner_blur");
    double sigma[3];
    fill3(sigma, sigma_px);
    return blur_.gaussian(in, sigma, out, error);
}

bool Pipeline::node_unsharp(const Image& in, Image& out, std::string& error) {
    const double amount = params_.scanner.unsharp_mask[1];
    const double sigma_px = unsharp_sigma();
    if (!(sigma_px > 0.0 && amount > 0.0)) { out = in; return true; }
    Timer t(this, "scanning.unsharp");
    double sigma[3];
    fill3(sigma, sigma_px);
    // `rgb + amount * (rgb - blurred)`, as `(1 + amount) * rgb - amount * blurred`, in the blur's
    // own last pass (`Blur::Mix`).
    Blur::Mix mix;
    mix.x = &in;
    fill3(mix.a, 1.0 + amount);
    fill3(mix.b, -amount);
    return blur_.gaussian(in, sigma, out, error, 3.0, nullptr, nullptr, &mix);
}

bool Pipeline::node_cctf(const Image& in, Image& out, std::string& error) {
    if (!params_.io.output_cctf_encoding) { out = in; return true; }
    Timer t(this, "scanning.cctf");
    if (defer_encode_) {
        // The caller quantises this frame next and will encode it in that pass
        // (`take_pending_encode`, `spk_cctf_to_rgba16`): the frame leaves here linear.
        out = in;
        encode_pending_ = true;
        return true;
    }
    if (!alloc_like(in, out, error)) return false;
    const uint32_t meta[2] = {uint32_t(in.pixels()), output_cctf_mode_};
    return gpu_->dispatch("spk_cctf_encode_matrix",
                          {gpu::Arg::buf(in.buf), gpu::Arg::buf(baked_.output_matrix),
                           gpu::Arg::inline_bytes(meta, 2), gpu::Arg::buf(out.buf)},
                          in.pixels(), error);
}

// ---------------------------------------------------------------------------
// the two runs
// ---------------------------------------------------------------------------

// Fire one node, then evaluate.
//
// The flush is not bookkeeping: a buffer freed by the node that just ran only
// becomes reusable once the work naming it has completed, so without this the
// next node allocates fresh memory and a full-resolution render's footprint
// becomes the sum of every intermediate rather than the two or three live at
// once. Measured at 24 MP: 6.4 s and 3.2 GB batched to the end of the frame,
// 0.4 s evaluating here. It is also where the reference evaluates
// (AGENTS.md trap 5, `mx.eval` at node boundaries).
#define SPK_NODE(call)                                                     \
    do {                                                                   \
        if (progress_ && progress_->cancelled) {                           \
            error = "render cancelled";                                    \
            return false;                                                  \
        }                                                                  \
        if (!(call)) return false;                                         \
        if (!gpu_->flush(error)) return false;                             \
    } while (0)

// The film side, split at the one place RFC-020 §4's strips can cut it: the
// prefix is everything that must see the whole plane (`geometry` changes the
// frame's dimensions, and the pitch fixed beside it is the unit every
// micrometre-specified effect downstream converts with), and the segment is
// what the strips cut, which is dimension-preserving throughout -- `upsample`
// included, which is a lattice resample and not a spatial one.
//
// `frame_h`/`frame_w` are the **frame's**, passed down rather than read off
// `cur` (§4.5 trap 1). Step 4 cannot reach that line with a band -- every node
// is handed a full plane, so `cur.h` *is* the frame's height on every pass --
// so this is plumbing, not a fix. **Plumbed and not yet verified**: step 5 is
// where a band first reaches a node, and where a pitch taken from one would
// first bend every grain size and blur radius in the picture.
bool Pipeline::film_prefix(const Image& in, const FrameShape& frame, Image& cur,
                           std::string& error) {
    Image next;
    SPK_NODE(node_input_cast(in, cur, error));
    SPK_NODE(node_decode_input(cur, next, error)); cur = next;
    SPK_NODE(node_geometry(cur, next, error)); cur = next;
    SPK_NODE(node_auto_exposure(cur, next, error)); cur = next;

    // `preprocess.crop_rescale`: at the shipped defaults its only job is to
    // fix the film's pixel pitch, which every micrometre-specified effect
    // downstream converts with. The pitch is the *pre-crop* long edge's.
    {
        Timer t(this, "preprocess.crop_rescale");
        if (source_long_edge_ == 0) source_long_edge_ = frame.long_edge();
        // RFC-032 §27: with overscan on, the frame *is* the format's gate, so
        // its long edge in millimetres is the format's, not `film_format_mm`.
        const double long_mm = overscan_wanted() ? overscan_gate_long_mm() : params_.camera.film_format_mm;
        pixel_size_um_ = long_mm * 1000.0 / double(source_long_edge_);
    }

    // The film side's one seed for this run (RFC-020 §4.3, trap 4), drawn here
    // rather than inside `node_grain`. Under strips a per-node draw is a
    // different realisation in every pass, and the assembled frame then has a
    // seam at every strip boundary -- measured before this line existed: with
    // the draw still in the node, `strip_rows` above one strip changed the
    // hash on every value of the axis.
    //
    // Drawn under exactly the conditions that used to gate it -- active grain,
    // non-exact sampler -- and in the same order relative to the print side,
    // so the un-striped path's sequence is untouched. That is checked, not
    // assumed: the hash of every un-striped render is byte-identical across
    // this change.
    film_seed_ = draw_film_seed();
    return true;
}

// RFC-052 §6.4's refusal, worded once for the session and the node.
std::string scene_layers_mismatch(const std::string& wire, const SceneLayerSet* held) {
    if (wire.empty() || (held && held->stamp == wire)) return "";
    return "scene_layers: the render's wire names '" + wire + "' but the session holds " +
           (held ? "'" + held->stamp + "'" : std::string("no set")) + " (spk_set_scene_layers)";
}

// RFC-052 §6.4: dispatched whenever the wire names a set, so that a stamp the
// session does not hold is refused by the node rather than skipped; "" is no
// layers, and the node is not in the graph (the bypass is structural, as
// RFC-024's is). Not under `debug.lut_mode`: the print LUT bake stands for the
// paper, as for the Decode curve.
bool Pipeline::scene_layers_wanted() const {
    return !params_.camera.scene_layers.empty() && !params_.debug.lut_mode;
}

uint32_t Pipeline::draw_film_seed() {
    const GrainParams& g = params_.film_render.grain;
    if (!(g.active && params_.settings.grain_sampler != "exact")) return 0x5EEDu;
    // `grain_seed` holds one realisation across renders (a slide's two
    // renditions); 0, the default, is a fresh draw, exactly as before it.
    return params_.settings.film_seed > 0 ? uint32_t(params_.settings.film_seed) : fresh_seed();
}

// The film and print chains, as **stages**: contiguous runs of the same nodes
// the segments used to call inline, in the same order, split at the class
// boundaries (§4.2) because that is where the executor has to convert between a
// band and the plane.
//
// **A stage is not one-in-one-out, and the film chain is why.** The chain
// carries two live intermediates: `log_e_film` and the coupler's output, and
// `node_dir_couplers` takes *both* (`cmy` from `film_curves` and `log_e_film`
// from `expose_log`). So a stage reads and writes a `Chain`, not an `Image`,
// and the executor threads the whole struct -- which also means a crossing
// between a band run and a whole-frame stage has to copy **every live field**,
// not just `cur`. That is a real finding from writing this out rather than a
// complication invented here, and step 6 inherits it.
// What acts on the scene itself, before the film: shared with `film_direct`.
bool Pipeline::scene_nodes(Image& cur, std::string& error) {
    Image next;
    // RFC-023 sits here, before `upsample`: a scalar gain commutes with the
    // spectral reconstruction exactly (§12.2), and this is the band-able
    // stage, so the node strips with it.
    if (scene_latitude_wanted()) { SPK_NODE(node_scene_latitude(cur, next, error)); cur = next; }
    // RFC-052 §6.2: the 场景 layers, after Scene Latitude (whose axis is
    // before Exp. Comp.) and before the Decode curve (whose axis is after it),
    // so a full-mask layer of e stops is Film Exposure + e to both; after the
    // meter, which must not see a layer; before the spectral upsample, which a
    // colour gain does not commute with; before `overscan`, so the rebate and
    // the edge print are untouched. Not dispatched with no stamp on the wire.
    if (scene_layers_wanted()) { SPK_NODE(node_scene_layers(cur, next, error)); cur = next; }
    // The Decode curve: the same axis, the same reasons to sit here.
    if (scene_curve_wanted()) { SPK_NODE(node_scene_curve(cur, next, error)); cur = next; }
    return true;
}

bool Pipeline::film_scale_and_expose(const Chain& in, Chain& out, std::string& error) {
    Image cur = in.cur, next;
    if (!scene_nodes(cur, error)) return false;
#ifdef __APPLE__
    SPK_NODE(node_upsample_expose(cur, next, error)); cur = next;
#else
    SPK_NODE(node_upsample(cur, next, error)); cur = next;
    SPK_NODE(node_exposure(cur, next, error)); cur = next;
#endif
    out = in;
    out.cur = cur;
    return true;
}

bool Pipeline::film_boost(const Chain& in, Chain& out, std::string& error) {
    // **`node_boost` is a stage of its own, and it is not a detail.** It
    // normalises the highlight lift by `device_max(in)` -- the *frame's* own
    // maximum, a reduction over every pixel -- so it is not a pointwise node
    // however §4.2's table classifies it, and on a band it would normalise each
    // strip by that strip's brightest pixel. The §6 axis caught exactly that:
    // with `halation_boost_ev = 3.0`, every strip height produced a different
    // picture from the un-stripped render, at `n = 1` as well as at `n = 180`.
    //
    // It takes §4.6's escape hatch and declares itself whole-frame, which is
    // what P4 prescribes for a node that wants an image-global statistic: the
    // alternative -- taking the maximum from the meter tier, the way auto
    // exposure takes its EV -- is exact by construction and changes the
    // picture, so it is not available to a step whose gate is a hash.
    //
    // **It is its own stage because §4.6's hatch is per node, not per render.**
    // Step 5 wrote `boost` into a stage with `lens_blur` and `halation` because
    // stages were the unit that could be marked whole-frame; step 6 needs those
    // two to be band-able, and a shared stage would freeze them behind a node
    // that can never be striped. Cutting the table at the node is how a
    // per-node hatch is spelled in a stage-based executor, and the runs either
    // side stay contiguous.
    Image cur = in.cur, next;
    SPK_NODE(node_boost(cur, next, error)); cur = next;
    SPK_NODE(node_headroom(cur, next, error)); cur = next;
    out = in;
    out.cur = cur;
    return true;
}

bool Pipeline::film_overscan(const Chain& in, Chain& out, std::string& error) {
    // RFC-032 §27: whole-frame, and after `boost` for the same reason `boost`
    // is its own stage -- metering and the highlight lift are statistics of
    // the *frame*, so they are taken before the canvas exists.
    Image cur = in.cur, next;
    SPK_NODE(node_overscan(cur, next, error)); cur = next;
    out = in;
    out.cur = cur;
    return true;
}

bool Pipeline::film_blurs(const Chain& in, Chain& out, std::string& error) {
    // Class F, resolved per run: `lens_blur` is one sigma on three channels,
    // halation's two mixtures are where a channel can straddle the crossover,
    // and a `carried` demand sends the whole stage back to whole-frame.
    Image cur = in.cur, next;
    SPK_NODE(node_lens_blur(cur, next, error)); cur = next;
    SPK_NODE(node_halation(cur, next, error)); cur = next;
    if (factory_exposure_.buf) {
        // Scene spill and the date's exposure stay in the camera path (`FactoryHalation`).
        FactoryHalation fixed(params_.film_render.halation);
        Image factory;
        if (!node_halation(factory_exposure_, factory, error)) return false;
        const double one[3] = {1, 1, 1};
        if (!blur_.lincomb(cur, factory, one, one, next, error)) return false;
        cur = next;
    }
    factory_exposure_ = Image{};

    out = in;
    out.cur = cur;
    return true;
}

bool Pipeline::film_log_and_curves(const Chain& in, Chain& out, std::string& error) {
    // Produces both of the chain's intermediates: the log-exposed frame and
    // the developed curve output. `log_e_film` is read twice downstream.
#ifdef __APPLE__
    {
        Image log, developed;
        SPK_NODE(node_log_and_curves(in.cur, log, developed, error));
        out = in;
        out.log_e_film = log;
        out.cur = developed;
        return true;
    }
#endif
    Image next;
    SPK_NODE(node_expose_log(in.cur, next, error));
    out = in;
    out.log_e_film = next;
    Image cmy;
    SPK_NODE(node_film_curves(out.log_e_film, cmy, error));
    out.cur = cmy;
    return true;
}

bool Pipeline::film_couplers(const Chain& in, Chain& out, std::string& error) {
    Image next;
    SPK_NODE(node_dir_couplers(in.cur, in.log_e_film, next, error));
    out = in;
    out.cur = next;
    out.log_e_film = Image{}; // DIR was its last consumer; grain only needs CMY.
    return true;
}

bool Pipeline::film_grain(const Chain& in, Chain& out, std::string& error) {
    // Step 5: whole-frame. Its body holds its own dye-cloud blurs, so it is
    // I + F/R and cannot be split by a stage boundary -- grain comes back in
    // step 6 with F and R. See the §9 note in the commit.
    SPK_NODE(node_grain(in.cur, out.cur, error));
    out.log_e_film = Image{};
    return true;
}

bool Pipeline::print_spectral(const Chain& in, Chain& out, std::string& error) {
    Image cur = in.cur, next;
    // RFC-032 §27 before RFC-028: where there is no film the DI encodes the
    // hole's density, not the frame's. `node_overscan_light` (the scan's view
    // of the holes, output RGB) has no DI counterpart yet, so a DI of an
    // overscan canvas carries flat holes without the cut wall.
    if (overscan_wanted()) { SPK_NODE(node_overscan_film_present(cur, next, error)); cur = next; }
    if (di_active_) {
        SPK_NODE(node_digital_intermediate(cur, next, error)); cur = next;
        out = in;
        out.cur = cur;
        return true;
    }
    const Image negative = cur;   // what `node_negative_hue` reads; the caller holds it anyway
    if (print_fused_wanted()) {
        SPK_NODE(node_print_fused(cur, next, error)); cur = next;
        SPK_NODE(node_bw_correction(cur, next, error)); cur = next;
        out = in;
        out.cur = cur;
        return true;
    }
    if (minilab_active_) {
        SPK_NODE(node_minilab(cur, next, error)); cur = next;
    } else if (!params_.io.scan_film) {
        if (mask_on_) { SPK_NODE(node_contrast_mask_epilogue(cur, next, error)); cur = next; }
        else { SPK_NODE(node_enlarger_spectral(cur, next, error)); cur = next; }
        SPK_NODE(node_print_exposure(cur, next, error)); cur = next;
        SPK_NODE(node_print_curves(cur, next, error)); cur = next;
    }
    SPK_NODE(node_scan_spectral(cur, next, error)); cur = next;
    if (negative_hue_active_) { SPK_NODE(node_negative_hue(negative, cur, next, error)); cur = next; }
    SPK_NODE(node_bw_correction(cur, next, error)); cur = next;
    out = in;
    out.cur = cur;
    return true;
}

bool Pipeline::print_glare(const Chain& in, Chain& out, std::string& error) {
    SPK_NODE(node_glare(in.cur, out.cur, error));
    out.log_e_film = Image{};
    return true;
}

bool Pipeline::print_linear(const Chain& in, Chain& out, std::string& error) {
    if (di_active_) { out = in; return true; }   // the DI is already its own encoded output
    Image cur = in.cur, next;
#ifdef __APPLE__
    if (params_.io.output_gamut_compress.algorithm == "cam16ucs") {
        SPK_NODE(node_xyz_gamut(cur, next, error)); cur = next;
    } else
#endif
    {
        SPK_NODE(node_xyz_to_rgb(cur, next, error)); cur = next;
        SPK_NODE(node_gamut_compress(cur, next, error)); cur = next;
    }
    // After the whole if/else, not inside the unfused branch: the Mac's default is the fused one, and a
    // scale placed beside `node_gamut_compress` would never run there.
    SPK_NODE(node_scan_hdr_scale(cur, next, error)); cur = next;
    out = in;
    out.cur = cur;
    return true;
}

bool Pipeline::print_scan_finish(const Chain& in, Chain& out, std::string& error) {
    if (di_active_) { out = in; return true; }   // the DI is already its own encoded output
    Image cur = in.cur, next;
    SPK_NODE(node_scanner_blur(cur, next, error)); cur = next;
    SPK_NODE(node_unsharp(cur, next, error)); cur = next;
    // The scan's view of the holes goes on after the scanner's sharpening, not
    // before it (2026-10-04). Before, the unsharp mask met a step from the
    // rebate to the scan's own light and undershot it: two pixels of pure
    // black around every perforation. On the owner's strips the film just
    // outside a hole is 0.5-1.0 of the film a little further off, never 0 --
    // and the edge's softness is `film_alpha`'s, measured on the same strips.
    if (overscan_wanted()) { SPK_NODE(node_overscan_light(cur, next, error)); cur = next; }
    out = in;
    out.cur = cur;
    return true;
}

bool Pipeline::print_output(const Chain& in, Chain& out, std::string& error) {
    if (di_active_) { out = in; return true; }   // the DI is already its own encoded output
    // Calibrations observe the completed linear print scan. Apply EDR after
    // spatial scanner corrections so those stages cannot bend its joins or
    // reduce its requested tail separation, and immediately before encoding.
    Image cur = in.cur, next;
    SPK_NODE(node_edr(cur, next, error)); cur = next;
    out = in;
    // `cctf` writes into the destination, exactly as it did when it was the
    // segment's last call -- the destination is the caller's `out.cur`, not a
    // scratch buffer, and `node_cctf` allocates it.
    SPK_NODE(node_cctf(cur, out.cur, error));
    return true;
}

// The stage tables, in chain order. `band_able` is the class: step 5 has only
// class P true, and everything else needs the whole plane -- the F/R nodes for
// their halos and carried recurrences, and `film_grain`/`print_glare` because
// they are I + F/R with the blurs inside their bodies.
const Pipeline::Stage Pipeline::kFilmStages[] = {
    {"film_scale_and_expose", StageClass::Pointwise,     &Pipeline::film_scale_and_expose, nullptr},
    {"film_boost",            StageClass::Whole,         &Pipeline::film_boost,            nullptr},
    {"film_overscan",         StageClass::Whole,         &Pipeline::film_overscan,         nullptr},
    {"film_blurs",            StageClass::Neighbourhood, &Pipeline::film_blurs,            &Pipeline::film_blurs_demand},
    {"film_log_and_curves",   StageClass::Pointwise,     &Pipeline::film_log_and_curves,   nullptr},
    {"film_couplers",         StageClass::Neighbourhood, &Pipeline::film_couplers,         &Pipeline::film_couplers_demand},
    {"film_grain",            StageClass::Whole,         &Pipeline::film_grain,            nullptr},
};
const size_t Pipeline::kFilmStageCount = sizeof(kFilmStages) / sizeof(kFilmStages[0]);
const Pipeline::Stage Pipeline::kPrintStages[] = {
    {"print_spectral",    StageClass::Pointwise,     &Pipeline::print_spectral,    nullptr},
    {"print_glare",       StageClass::Whole,         &Pipeline::print_glare,       nullptr},
    {"print_linear",      StageClass::Pointwise,     &Pipeline::print_linear,      nullptr},
    {"print_scan_finish", StageClass::Neighbourhood, &Pipeline::print_scan_finish, &Pipeline::print_scan_finish_demand},
    {"print_output",      StageClass::Pointwise,     &Pipeline::print_output,      nullptr},
};

const char* Pipeline::class_name(StageClass klass) {
    switch (klass) {
        case StageClass::Pointwise: return "pointwise";
        case StageClass::Neighbourhood: return "neighbourhood";
        case StageClass::Whole: return "whole";
    }
    return "?";
}
const size_t Pipeline::kPrintStageCount = sizeof(kPrintStages) / sizeof(kPrintStages[0]);

bool Pipeline::film_segment(const Image& in, Image& out, std::string& error) {
    // The straight-line chain, unchanged in every node and in every order; the
    // stages are the same calls grouped at the class boundaries.
    Chain cur;
    cur.cur = in;
    for (size_t i = 0; i < kFilmStageCount; ++i) {
        Chain next;
        if (!(this->*kFilmStages[i].run)(cur, next, error)) return false;
        cur = next;
    }
    out = cur.cur;
    return true;
}

// §7's one policy call site. Constant body: the caller's requested height, or
// the whole plane when it asked for none. `node_count` and `budget_bytes` are
// parameters and nothing else -- accepted and recorded here so RFC-021 can
// consult them without adding an ABI field, and deliberately not consulted
// yet, because a budget that already varied something would be RFC-021's
// policy landed a release early.
uint32_t Pipeline::choose_strip_height(uint32_t plane_h, uint32_t node_count,
                                       size_t budget_bytes, uint32_t requested_rows) {
    (void)node_count;
    (void)budget_bytes;
    if (plane_h == 0) return 1;
    if (requested_rows == 0 || requested_rows >= plane_h) return plane_h;
    return requested_rows;
}

std::vector<StripSpan> Pipeline::strip_plan(uint32_t plane_h) const {
    const uint32_t rows = choose_strip_height(plane_h, uint32_t(node_count_),
                                              size_t(params_.settings.strip_budget_bytes),
                                              uint32_t(params_.settings.strip_rows));
    std::vector<StripSpan> plan;
    for (uint32_t y = 0; y < plane_h; y += rows) {
        plan.push_back({y, std::min(rows, plane_h - y)});
    }
    return plan;
}

bool Pipeline::run_film_checkpoint(const Image& in, Image& out, Image* restored,
                                   std::optional<double> cached_ev, bool keep_prefix,
                                   const std::function<void(const Image&, double)>& observe,
                                   Progress* progress, std::string& error) {
    struct Cleanup {
        Image& factory; Progress*& progress;
        ~Cleanup() { factory = Image{}; progress = nullptr; }
    } cleanup{factory_exposure_, progress_};
    if (!built_) { error = "pipeline was not built"; return false; }
    progress_ = progress;
    if (progress_) { progress_->total_nodes = node_count_; progress_->fired = 0; }
    constexpr size_t cut = 6;
    if (kFilmStageCount <= cut || kFilmStages[cut].run != &Pipeline::film_grain) {
        error = "pre-grain checkpoint boundary no longer matches the film graph"; return false;
    }
    const auto start = std::chrono::steady_clock::now();
    Chain cur;
    if (restored) {
        cur.cur = std::move(*restored);
        last_ae_ev_ = cached_ev;
        film_seed_ = draw_film_seed();   // the same draw `film_prefix` makes, `grain_seed` included
#ifdef __APPLE__
        const GrainParams& g = params_.film_render.grain;
        if (film_direct_wanted() && g.active && g.amount > 0.0) {
            Timer t(this, "filming.direct");
            Image grained;
            grained.h = cur.cur.h; grained.w = cur.cur.w; grained.c = 3;
            if (take_negative_plane_) grained.buf = take_negative_plane_(grained.bytes());
            negative_in_place_ = static_cast<bool>(grained.buf);
            bool declined = true;
            if (!grain_visit(cur.cur, grained, declined, error)) return false;
            if (!declined) { out = grained; return gpu_->flush(error); }
            negative_in_place_ = false;
        }
#endif
    } else {
        last_ae_ev_.reset();
        MeterGainWait wait(*this);
        if (!film_prefix(in, FrameShape{in.h, in.w}, cur.cur, error)) return false;
        if (film_direct_wanted()) {
            Image scene = cur.cur, before;
            bool declined = true;
            if (!scene_nodes(scene, error) || !film_direct(scene, out, keep_prefix ? &before : nullptr, declined, error)) return false;
            if (!declined) {
                if (observe) observe(before, std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count());
                return true;
            }
        }
        if (!settle_meter_gain(cur.cur, error)) return false;
    }
    for (size_t i = restored ? cut : 0; i < kFilmStageCount; ++i) {
        if (!restored && i == cut && observe) {
            const double prefix_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count();
            observe(cur.cur, prefix_ms);
        }
        Chain next;
        if (!(this->*kFilmStages[i].run)(cur, next, error)) return false;
        cur = next;
    }
    out = cur.cur;
    return true;
}

// The meter's gain is one more factor of the light the film is exposed to, and the direct pass
// multiplies by one already. As a pass of its own it read and wrote the whole frame (4.2 ms at 45 MP)
// and held a second full-size scene through the whole film side. Not where something else reads the
// scene in its own units first (`scene_reads_exposure`).
bool Pipeline::meter_gain_can_wait() const {
    return film_direct_wanted() && !scene_reads_exposure();
}

// The film went to the nodes after all: the gain, as they expect to have had it.
bool Pipeline::settle_meter_gain(Image& scene, std::string& error) {
    if (!meter_gain_waits_) return true;
    meter_gain_waits_ = false;
    double s[3], t0[3];
    fill3(s, double(meter_gain_));
    fill3(t0, 0.0);
    meter_gain_ = 1.0f;
    Image next;
    if (!blur_.affine(scene, s, t0, next, error)) return false;
    scene = next;
    return true;
}

bool Pipeline::run_film(const Image& in, Image& out, Progress* progress, std::string& error) {
    struct Cleanup { Image& image; ~Cleanup() { image = Image{}; } } cleanup{factory_exposure_};

    if (!built_) { error = "pipeline was not built"; return false; }
    progress_ = progress;
    if (progress_) { progress_->total_nodes = node_count_; progress_->fired = 0; }
    last_ae_ev_.reset();

    Image cur;
    MeterGainWait wait(*this);
    if (!film_prefix(in, FrameShape{in.h, in.w}, cur, error)) return false;
    bool declined = true;
    if (film_direct_wanted()) {
        Image scene = cur;
        if (!scene_nodes(scene, error) || !film_direct(scene, out, nullptr, declined, error)) return false;
    }
    if (declined && !settle_meter_gain(cur, error)) return false;
    if (declined && !film_segment(cur, out, error)) return false;
    progress_ = nullptr;
    return true;
}

// The stage walk. This is the shipping topology arriving: a band-able run is
// executed once per strip, a whole-frame stage once for the frame, and the
// crossings between them are where the copies happen -- derived from the kinds,
// so no second place decides a size and `choose_strip_height` stays §7's only
// call site.
bool Pipeline::run_stages_striped(const Stage* stages, size_t count, Chain& chain,
                                  const std::vector<StripSpan>& plan, Progress::StripRun& report,
                                  std::string& error) {
    // **Every stage is resolved for this run before anything is walked.** The
    // class in the table is what the code can do -- a property of the code, the
    // same on every frame -- and the demand is what *these parameters* let it
    // do. The crossings are chosen from the second, so a demand consulted
    // mid-walk would be a crossing chosen after the copy it governs.
    std::vector<bool> band_able(count, false);
    std::vector<uint32_t> halos(count, 0);
    for (size_t i = 0; i < count; ++i) {
        const Stage& st = stages[i];
        const char* resolution = "whole";
        if (st.klass == StageClass::Pointwise) {
            band_able[i] = true;
            resolution = "banded";
        } else if (st.klass == StageClass::Neighbourhood) {
            const Blur::Demand d = (this->*st.demand)();
            band_able[i] = !d.carried;
            halos[i] = d.halo;
            resolution = d.carried ? "swept" : "banded";
        }
        Progress::StripRun::StageRun entry;
        entry.name = st.name;
        entry.stage_class = class_name(st.klass);
        entry.band_able = band_able[i];
        entry.resolution = resolution;
        report.stages.push_back(std::move(entry));
    }

    size_t i = 0;
    while (i < count) {
        if (band_able[i]) {
            size_t j = i;
            uint32_t halo = 0;
            // **The run's halo is the sum, not the widest.** A stage's own rows
            // near the band edge are wrong until its successors have run: for
            // `A(FIR) -> B(P) -> C(FIR)`, C's output on `[y0, y0+rows)` needs
            // its input right on `[y0-R_c, ...+R_c)`, which needs A's output
            // right there, which needs A's *input* on `[y0-R_c-R_a, ...)`. The
            // halos compose along the run. A max would be wrong by
            // `min(R_a, R_c)` rows -- and wrong *only* on an interior band, so a
            // two-strip plan would not see it: which is why the axis runs three
            // or more strips with two F stages in one run.
            while (j < count && band_able[j]) { halo += halos[j]; ++j; }
            for (size_t k = i; k < j; ++k) report.stages[k].halo = halo;
            ++report.runs;
            report.crossings += 2;   // the slice in, the assembly out

            // The plane this run's strips are written back into. **`log_e_film`
            // is assembled too**, because the crossing after this run hands
            // `film_couplers` both fields as planes -- the one place a crossing
            // carries more than `cur`, and the reason `Chain` exists. It is
            // also the extra plane §4.4's nine-plane table does not know about.
            const uint32_t frame_h = chain.cur.h;
            Chain plane_out;
            for (const StripSpan& span : plan) {
                BandRead read;
                Chain band_in;
                if (!band_from(chain.cur, span, halo, read, band_in.cur, error)) return false;
                if (chain.log_e_film.buf &&
                    !band_from(chain.log_e_film, span, halo, read, band_in.log_e_film, error)) return false;

                Chain cur = band_in;
                band_row0_ = read.y0;
                strip_plane_h_ = frame_h;
                for (size_t k = i; k < j; ++k) {
                    Chain next;
                    if (!(this->*stages[k].run)(cur, next, error)) return false;
                    // The halo's precondition, enforced rather than assumed: a
                    // stage that reshaped the band would leave `band_into`
                    // writing rows that no longer mean what `read` says.
                    if (next.cur.buf && (next.cur.h != cur.cur.h || next.cur.w != cur.cur.w ||
                                         next.cur.c != cur.cur.c)) {
                        error = std::string("a band-able stage changed the band's shape: ") +
                                stages[k].name;
                        return false;
                    }
                    cur = next;
                }
                ++report.passes;

                if (!plane_out.cur.buf) {
                    // The shape comes from the **band**, not from the plane the
                    // run is writing into: on the run that *produces*
                    // `log_e_film` there is no plane yet, and taking the width
                    // from an empty image is a zero-length allocation.
                    plane_out.cur.h = frame_h;
                    plane_out.cur.w = cur.cur.w;
                    plane_out.cur.c = cur.cur.c;
                    plane_out.cur.buf = gpu_->alloc(plane_out.cur.bytes(), error);
                    if (!plane_out.cur.buf) return false;
                }
                if (!band_into(cur.cur, read, plane_out.cur, error)) return false;
                if (cur.log_e_film.buf) {
                    if (!plane_out.log_e_film.buf) {
                        plane_out.log_e_film.h = frame_h;
                        plane_out.log_e_film.w = cur.log_e_film.w;
                        plane_out.log_e_film.c = cur.log_e_film.c;
                        plane_out.log_e_film.buf = gpu_->alloc(plane_out.log_e_film.bytes(), error);
                        if (!plane_out.log_e_film.buf) return false;
                    }
                    if (!band_into(cur.log_e_film, read, plane_out.log_e_film, error)) return false;
                }
            }
            band_row0_ = 0;
            strip_plane_h_ = 0;
            chain = plane_out;
            i = j;
        } else {
            // A stage that resolves `"swept"` still runs whole here -- what it
            // reports is *how* it ran whole, and the blurs that did the work
            // fill that in. Everything else leaves the report empty and says
            // nothing, which is the honest answer for a stage with no sweeps in
            // it.
            Blur::SweepReport sweep;
            const bool report_sweep = report.stages[i].resolution == "swept";
            if (report_sweep) blur_.set_sweep_report(&sweep);
            Chain next;
            const bool ok = (this->*stages[i].run)(chain, next, error);
            if (report_sweep) blur_.set_sweep_report(nullptr);
            if (!ok) return false;
            chain = next;
            if (report_sweep) {
                report.stages[i].swept = std::move(sweep.bands);
                report.stages[i].launches = sweep.launches;
            }
            ++i;
        }
    }
    return true;
}

// The striped pass. One pass per strip, and each pass runs the whole segment:
// with every node declaring itself whole-frame (§4.6's escape hatch) a pass has
// no band-local work in it, so this does `n_strips` times the segment's work
// for one frame's output. That redundancy is deliberate -- it is what makes the
// seed hoist testable, since a per-node draw is then a different realisation
// per pass and the assembled picture shows it -- and it is a **scaffold**: the
// shipping shape (§4.4) is strip-outer *within segments*, with whole-frame
// nodes materialised once per run at a segment boundary. Step 5 changes this
// shape; step 4 uses it as a test rig, with the mode off by default so no
// product path pays for it.
// The halo is **clamped at the plane's own edges, never reflected into
// existence**, and that is a precondition of the whole FIR path rather than a
// convenience: `spk_sep_fir_acc` reflects at whatever buffer it is handed, so
// an edge band's buffer edge *is* the plane's edge and its `reflect_index` over
// the smaller `nlim` lands on the same source row the full plane's would, while
// an interior band's kept rows never reflect at all -- their support
// `[y0-R, y0+rows+R)` is inside the buffer by construction. Fill a halo by
// reflecting rows into the buffer instead and the two stops coinciding; the
// kernel would then be exact for the interior bands and quietly wrong at the
// edges, which is the worst of the two ways to be wrong.
bool Pipeline::band_from(const Image& plane, const StripSpan& span, uint32_t halo, BandRead& read,
                         Image& out, std::string& error) {
    read.span = span;
    if (span.rows == 0) { out = Image{}; read.y0 = 0; read.rows = 0; return true; }
    read.y0 = span.y0 > halo ? span.y0 - halo : 0;
    const uint32_t end = std::min(plane.h, span.y0 + span.rows + halo);
    read.rows = end - read.y0;
    out.h = read.rows; out.w = plane.w; out.c = plane.c;
    out.buf = gpu_->alloc(out.bytes(), error);
    if (!out.buf) return false;
    const size_t row = size_t(plane.w) * plane.c;
    if (!gpu_->copy(out.buf.get(), 0, plane.buf.get(), size_t(read.y0) * row * sizeof(float),
                    size_t(read.rows) * row * sizeof(float), error)) return false;
    if (!gpu_->flush(error)) return false;
    return true;
}

bool Pipeline::band_into(const Image& band, const BandRead& read, Image& plane,
                         std::string& error) {
    const StripSpan& span = read.span;
    if (!band.buf || span.rows == 0) return true;
    const size_t row = size_t(plane.w) * plane.c;
    if (band.h != read.rows || band.w != plane.w || band.c != plane.c) {
        error = "a band does not carry the rows it was read with";
        return false;
    }
    if (!gpu_->flush(error)) return false;
    return gpu_->copy(plane.buf.get(), size_t(span.y0) * row * sizeof(float),
                      band.buf.get(), size_t(read.offset()) * row * sizeof(float),
                      size_t(span.rows) * row * sizeof(float), error);
}

bool Pipeline::run_film_striped(const Image& in, Image& out, Progress* progress,
                               std::string& error) {
    if (!built_) { error = "pipeline was not built"; return false; }
    progress_ = progress;
    if (progress_) { progress_->total_nodes = node_count_; progress_->fired = 0; }
    last_ae_ev_.reset();

    Image cur;
    if (!film_prefix(in, FrameShape{in.h, in.w}, cur, error)) return false;

    Chain chain;
    chain.cur = cur;
    Progress::StripRun report;
    report.stage = "film";
    report.plan = strip_plan(cur.h);
    if (!run_stages_striped(kFilmStages, kFilmStageCount, chain, report.plan, report, error)) {
        return false;
    }
    if (progress_) progress_->strips.push_back(std::move(report));
    progress_ = nullptr;
    out = chain.cur;
    return true;
}

bool Pipeline::print_prefix(std::string& error) {
    // The enlarger's cheap constants are re-derived on every print run,
    // because `print_exposure` and the two filter shifts are live-mutable: the
    // service writes them straight onto this pipeline between renders.
    if (!params_.io.scan_film && !di_active_ && !refresh_print_constants(error)) return false;

    // The print side's one seed for this run, on the same terms as the film
    // side's: `node_glare`'s field is a realisation of the *frame*, so a draw
    // per pass would seam it at every boundary. Same gating condition as the
    // draw it replaces, so the sequence is unchanged.
    const GlareParams& glare = params_.print_render.glare;
    print_seed_ = (glare.active && glare.percent * glare.amount > 0.0) ? fresh_seed() : 0u;
    return true;
}

bool Pipeline::print_segment(const Image& cmy, Image& out, std::string& error) {
    Chain cur;
    cur.cur = cmy;
    for (size_t i = 0; i < kPrintStageCount; ++i) {
        Chain next;
        if (!(this->*kPrintStages[i].run)(cur, next, error)) return false;
        cur = next;
    }
    out = cur.cur;
    return true;
}

bool Pipeline::take_pending_encode(gpu::BufferRef& matrix, uint32_t& mode) {
    if (!encode_pending_) return false;
    encode_pending_ = false;
    matrix = baked_.output_matrix;
    mode = output_cctf_mode_;
    return true;
}

bool Pipeline::run_print(const Image& cmy, Image& out, Progress* progress, std::string& error) {
    if (!built_) { error = "pipeline was not built"; return false; }
    encode_pending_ = false;
    progress_ = progress;
    if (pixel_size_um_ <= 0.0) {
        // Every reprint is preceded by the negative that produced its input,
        // so the pitch is always known by the time this runs. Saying so beats
        // silently dividing by zero if that ever stops being true.
        error = "run_print was called before any run_film, so the film's pixel pitch is unknown";
        return false;
    }
    if (!print_prefix(error)) { progress_ = nullptr; return false; }
    if (!prepare_contrast_mask(cmy, error)) { progress_ = nullptr; return false; }
    const bool ok = print_segment(cmy, out, error);
    release_contrast_mask();
    if (!ok) return false;
    if (progress_) progress_->done = true;
    progress_ = nullptr;
    return true;
}

bool Pipeline::run_print_striped(const Image& cmy, Image& out, Progress* progress,
                                 std::string& error) {
    if (!built_) { error = "pipeline was not built"; return false; }
    encode_pending_ = false;
    progress_ = progress;
    if (pixel_size_um_ <= 0.0) {
        error = "run_print was called before any run_film, so the film's pixel pitch is unknown";
        return false;
    }
    if (!print_prefix(error)) { progress_ = nullptr; return false; }
    if (!prepare_contrast_mask(cmy, error)) { progress_ = nullptr; return false; }

    Chain chain;
    chain.cur = cmy;
    Progress::StripRun report;
    report.stage = "print";
    report.plan = strip_plan(cmy.h);
    const bool ok = run_stages_striped(kPrintStages, kPrintStageCount, chain, report.plan, report,
                                       error);
    release_contrast_mask();
    if (!ok) return false;
    if (progress_) { progress_->strips.push_back(std::move(report)); progress_->done = true; }
    progress_ = nullptr;
    out = chain.cur;
    return true;
}

#undef SPK_NODE

}  // namespace spk
