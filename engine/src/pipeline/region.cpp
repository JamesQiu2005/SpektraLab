// region.cpp -- the render of a region of the frame (API-SPEC §26).
//
// **What is looked at, not the whole frame.** Zoomed to 1:1 a window shows 2-3 of a frame's 45 MP, and the page's zoom
// rendered all 45: 1.1 s and a 5 GB peak once warm, 3.5 s the first time (`tools/perf_check.sh`, 2026-12-22). A region
// render is the same nodes on a rectangle of the frame, equal to the same rectangle of the whole render within the
// parity bar (`tests/region_checks.py`), because of three things and nothing else:
//
//  - **context**: every blur is handed what it reaches for round the region (`region_reach`), and a region's image
//    starts on `Blur::kGrid`, so that the half-size cells its wide blurs are made on are the whole frame's;
//  - **the frame's own numbers**: the pitch (every micrometre on the wire) is the frame's, never the image's;
//  - **the frame's own draws**: grain and the glare's field are keyed on the frame's pixel (`frame_pixel`, grain.metal).
//
// The context is shed as it is used: each stage is run on what the stages after it still need (`region_crop`), so the
// grain and the print see the picture and a few pixels round it.
#include "pipeline.hpp"

#include <algorithm>
#include <cmath>

namespace spk {

namespace {

// Where a recursive Gaussian on its own is cut, in sigmas (a camera or scanner blur of 3 px and more:
// `Blur::gaussian`): its tail is under float32's last bit there.
constexpr double kReach = 14.0;

// **What a mixture's context leaves out**, of the exposure or of the couplers' density: a hundred-
// thousandth, which is a code of 65,535. A mixture reads as far as its widest component's *weight*
// makes matter (`Blur::reach`), not as far as its sigma: the couplers' 127 px Gaussian carries 1 % of
// them and is cut at under 6 sigmas, where 14 for everything opened 2,200 px a side at 45 MP and this
// opens 1,100. The film's exposure can stand next to a lamp far over it, so what halation leaves out is
// held against a neighbour 200 times as bright; its kernels end before that matters.
//
// Until 2026-12-23 the cut had to be 14 sigmas because of the grain: its counts were Poisson draws, and
// a density one part in a million away took another count at some pixels, thousands of codes over. The
// grain is a continuous function of density now (`grain_draw.h`), and a small difference stays small.
constexpr double kLeftOut = 1e-5, kLamp = 200.0;

uint32_t reach_of(const double sigma[3]) {
    uint32_t r = 0;
    for (int c = 0; c < 3; ++c) {
        if (!(sigma[c] > 0.0)) continue;
        r = std::max(r, Blur::is_fir(sigma[c]) ? Blur::fir_radius(sigma[c], 3.0) : uint32_t(std::ceil(kReach * sigma[c])));
    }
    return r;
}

uint32_t reach_of(double sigma) {
    const double s[3] = {sigma, sigma, sigma};
    return reach_of(s);
}

}  // namespace

std::string Pipeline::region_refusal() const {
#ifndef __APPLE__
    return "a region render is Metal's";
#else
    const HalationParams& hal = params_.film_render.halation;
    if (params_.settings.striped) return "striped";
    if (!params_.io.geometry.is_identity()) return "geometry";                  // the frame is laid out again
    if (overscan_wanted()) return "overscan";
    if (film_lens_wanted()) return "lens";                                      // a pass over the whole source
    if (params_.camera.auto_exposure) return "auto_exposure";                   // the whole frame's meter
    if (hal.boost_ev != 0.0) return "halation_boost_ev";                        // the whole frame's maximum
    if (hal.active && hal.back_reflection && hal.headroom_ev > 0.0 && hal.halation_amount > 0.0 &&
        hal.headroom_to_ev > hal.headroom_from_ev) return "halation_headroom";  // likewise
    if (params_.camera.scene_latitude.split > 0.0) return "scene_latitude_split";   // a pair's frames, by the frame's shape
    if (contrast_mask_wanted()) return "contrast_mask";                         // an analysis of the whole negative
    if (di_active_) return "digital_intermediate";
    return "";
#endif
}

Pipeline::RegionReach Pipeline::region_reach() const {
    RegionReach r;
    // In sequence, so summed: the lens, halation's scatter, its bounces.
    const HalationBlurs hal = halation_blurs();
    std::vector<Blur::Component> bounces = hal.bounces;
    for (Blur::Component& b : bounces)
        for (int c = 0; c < 3; ++c) b.weight[c] *= params_.film_render.halation.halation_strength[c] * params_.film_render.halation.halation_amount;
    r.blurs = reach_of(lens_blur_sigma()) + Blur::reach(hal.scatter, kLamp, kLeftOut) + Blur::reach(bounces, kLamp, kLeftOut);
    // Densities of inhibition, times the wire's amount, twice over: at twice the film's couplers the output's gamut folds
    // and sharpens what is left out (`region_checks.py`, "steep couplers": 2 codes at half of this).
    r.couplers = Blur::reach(dir_coupler_diffusion(), 8.0 * std::max(params_.film_render.dir_couplers.amount, 1.0), kLeftOut);
    const GrainParams& g = params_.film_render.grain;
    if (g.active && g.amount > 0.0 && pixel_size_um_ > 0.0) {
        // Its blurs in sequence at the widest each can be: the dye clouds' (a particle's sigma is under one density's), the
        // micro-structure's field, the grain's own, its softness.
        const double px = pixel_size_um_;
        double cloud = 0.0;
        if (g.sublayers_active && g.blur_dye_clouds_um > 0.0) {
            for (size_t ch = 0; ch < 3; ++ch)
                for (size_t sl = 0; sl < 3; ++sl) {
                    const double area = g.particle_area_um2 * g.particle_scale[ch] * g.particle_scale_layers[sl];
                    // dmax / (fraction * px^2 / area), and dmax / fraction is the channel's whole density: at most 6.
                    cloud = std::max(cloud, g.blur_dye_clouds_um * std::sqrt(6.0 * area / (px * px)));
                }
        }
        const double softness = g.softness_um > 0.0 ? g.softness_um / px : 0.0;
        r.grain = reach_of(cloud) + reach_of(g.sublayers_active ? g.micro_structure[0] / px : 0.0) +
                  reach_of(std::max(double(g.blur), softness));
    }
    const GlareParams& glare = params_.print_render.glare;
    if (glare.active && glare.percent * glare.amount > 0.0 && glare.blur > 0.0)
        r.glare = reach_of(glare.blur * tier_ratio() * std::sqrt(std::max(glare.amount, 0.0)));
    r.finish = reach_of(scanner_blur_sigma());
    if (params_.scanner.unsharp_mask[1] > 0.0) r.finish += reach_of(unsharp_sigma());
    return r;
}

uint32_t Pipeline::region_halo(uint32_t frame_long_edge) {
    // The page's session asks, whose own tier and pitch are another's: put back as they were.
    const double pitch = pixel_size_um_;
    const uint32_t source = source_long_edge_, frame = frame_long_edge_;
    set_source_long_edge(frame_long_edge, frame_long_edge);
    pixel_size_um_ = params_.camera.film_format_mm * 1000.0 / double(std::max(frame_long_edge, 1u));
    const RegionReach r = region_reach();
    pixel_size_um_ = pitch;
    set_source_long_edge(source, frame);
    return r.blurs + r.couplers + r.grain + r.glare + r.finish;
}

// `image` cut to the picture and `margin` round it, held to the frame's edges: a blur mirrors at the edge of what it is
// handed, which is the frame's own edge there and never reached anywhere else. `moves`: the image in hand is this one
// from here on (its left and top in the frame).
// `grid`: a multiple its left and top are held to (`Blur::kGrid`, where a mixture is still to come).
bool Pipeline::region_crop(Image& image, uint32_t margin, bool moves, std::string& error, uint32_t grid) {
    const Region& g = *region_;
    const uint32_t x0 = std::max(region_x_, (g.keep_x > margin ? g.keep_x - margin : 0u) / grid * grid);
    const uint32_t y0 = std::max(region_y_, (g.keep_y > margin ? g.keep_y - margin : 0u) / grid * grid);
    const uint32_t x1 = std::min(region_x_ + image.w, g.keep_x + g.keep_w + margin);
    const uint32_t y1 = std::min(region_y_ + image.h, g.keep_y + g.keep_h + margin);
    if (x1 <= x0 || y1 <= y0) { error = "region: the image does not hold the picture"; return false; }
    if (x1 - x0 != image.w || y1 - y0 != image.h) {
        Image out;
        out.w = x1 - x0; out.h = y1 - y0; out.c = 3;
        out.buf = gpu_->alloc(out.bytes(), error);
        if (!out.buf) return false;
        const uint32_t meta[4] = {image.w, x0 - region_x_, y0 - region_y_, out.w};
        if (!gpu_->dispatch("spk_crop3", {gpu::Arg::buf(image.buf), gpu::Arg::inline_bytes(meta, 4), gpu::Arg::buf(out.buf)},
                            out.pixels(), error) || !gpu_->flush(error)) return false;
        image = out;
    }
    if (moves) { region_x_ = x0; region_y_ = y0; }
    return true;
}

bool Pipeline::run_film_region(const Image& in, const Region& region, Image& out, Progress* progress, std::string& error) {
    struct Cleanup {
        Pipeline& p;
        ~Cleanup() { p.region_ = nullptr; p.progress_ = nullptr; p.factory_exposure_ = Image{}; p.blur_.set_ends(true, true); }
    } cleanup{*this};
    if (!built_) { error = "pipeline was not built"; return false; }
    if (std::string why = region_refusal(); !why.empty()) { error = "region: " + why; return false; }
    progress_ = progress;
    if (progress_) { progress_->total_nodes = node_count_; progress_->fired = 0; }
    last_ae_ev_.reset();
    region_ = &region;
    region_x_ = region.x; region_y_ = region.y;

    Chain chain;
    if (!film_prefix(in, FrameShape{region.frame_h, region.frame_w}, chain.cur, error)) return false;
    // A sampler that draws afresh each render would draw each region of a picture afresh.
    if (params_.settings.grain_sampler != "exact" && params_.settings.film_seed <= 0) film_seed_ = region.seed;
    const RegionReach r = region_reach();
    const auto ends = [&](const Image& image) {
        blur_.set_ends(region_x_ + image.w == region.frame_w, region_y_ + image.h == region.frame_h);
    };
    ends(chain.cur);
    if (film_direct_wanted()) {
        Image scene = chain.cur;
        bool declined = true;
        if (!scene_nodes(scene, error) || !film_direct(scene, out, nullptr, declined, error)) return false;
        if (!declined) return region_crop(out, r.glare + r.finish, true, error);
    }
    for (size_t i = 0; i < kFilmStageCount; ++i) {
        ends(chain.cur);
        Chain next;
        if (!(this->*kFilmStages[i].run)(chain, next, error)) return false;
        chain = next;
        uint32_t left = r.glare + r.finish;
        bool shed = false;
        if (kFilmStages[i].run == &Pipeline::film_blurs) { left += r.couplers + r.grain; shed = true; }
        if (kFilmStages[i].run == &Pipeline::film_couplers) { left += r.grain; shed = true; }
        if (kFilmStages[i].run == &Pipeline::film_grain) shed = true;
        // After `film_blurs` the log exposure is not made yet, and after `film_couplers` it is gone: one image to cut.
        const bool mixture_next = kFilmStages[i].run == &Pipeline::film_blurs;
        if (shed && !region_crop(chain.cur, left, true, error, mixture_next ? Blur::kGrid : 1)) return false;
    }
    out = chain.cur;
    return true;
}

bool Pipeline::run_print_region(const Image& cmy, const Region& region, Image& out, Progress* progress, std::string& error) {
    struct Cleanup {
        Pipeline& p;
        ~Cleanup() { p.region_ = nullptr; p.progress_ = nullptr; }
    } cleanup{*this};
    if (!built_) { error = "pipeline was not built"; return false; }
    if (std::string why = region_refusal(); !why.empty()) { error = "region: " + why; return false; }
    encode_pending_ = false;
    progress_ = progress;
    // A print of a kept negative, by a pipeline that may never have developed one: the pitch is the frame's all the same.
    pixel_size_um_ = params_.camera.film_format_mm * 1000.0 / double(std::max(region.frame_w, region.frame_h));
    region_ = &region;
    const RegionReach r = region_reach();
    const uint32_t margin = r.glare + r.finish;
    region_x_ = region.keep_x > margin ? region.keep_x - margin : 0;
    region_y_ = region.keep_y > margin ? region.keep_y - margin : 0;
    Chain chain;
    chain.cur = cmy;
    // A print edit that moved the glare's or the scanner's reach past what the negative was kept with: developed again.
    const uint32_t want_w = std::min(region.frame_w, region.keep_x + region.keep_w + margin) - region_x_;
    const uint32_t want_h = std::min(region.frame_h, region.keep_y + region.keep_h + margin) - region_y_;
    if (cmy.w != want_w || cmy.h != want_h) {
        error = "region: the negative was kept with another reach (" + std::to_string(cmy.w) + " x " + std::to_string(cmy.h) +
                ", not " + std::to_string(want_w) + " x " + std::to_string(want_h) + ")";
        return false;
    }
    if (!print_prefix(error)) return false;
    if (print_seed_ != 0) print_seed_ = region.seed;
    for (size_t i = 0; i < kPrintStageCount; ++i) {
        Chain next;
        if (!(this->*kPrintStages[i].run)(chain, next, error)) return false;
        chain = next;
        if (kPrintStages[i].run == &Pipeline::print_glare && !region_crop(chain.cur, r.finish, true, error)) return false;
        if (kPrintStages[i].run == &Pipeline::print_scan_finish && !region_crop(chain.cur, 0, true, error)) return false;
    }
    out = chain.cur;
    if (progress_) progress_->done = true;
    return true;
}

}  // namespace spk
