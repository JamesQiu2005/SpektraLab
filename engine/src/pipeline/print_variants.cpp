// print_variants.cpp -- the prints that ask for more than the plain one, on the direct passes.
//
// The pass over a pixel is `print_direct.cpp`'s. A variant is either a field of its block and a branch
// inside it (EDR; a slide's HDR scan), or a pass of its own before or between the two (a scanner's blur),
// or instead of them (the Digital Intermediate).
// Each holds its node's arithmetic, and `tests/direct_print_variants_checks.py` holds it to its node.
#include "print_variants.hpp"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "pipeline.hpp"

namespace spk {

namespace {

// `PrintDi` in print_variants.metal, field for field.
struct PrintDi {
    uint32_t w, h, stride, N, n, k;
    float box[6], span[7];
    float p[42];
};

}  // namespace

bool Pipeline::negative_box(const Image& cmy, float& lo, float& hi, uint32_t& side, gpu::BufferRef& film, std::string& error) {
    const float* y = static_cast<const float*>(gpu_->contents(
        (params_.film_render.dir_couplers.active ? baked_.coupler_curve_y : baked_.film_curve_y).get()));
    lo = 1e9f; hi = -1e9f;
    for (size_t i = 0; i < 3 * baked_.film_curve_k; ++i) { lo = std::fmin(lo, y[i]); hi = std::fmax(hi, y[i]); }
    lo -= 0.2f; hi += 0.4f;
    if (!overscan_wanted()) return true;
    // A film-edge canvas: a hole is the negative that cancels the film's base, well under its curves. The box reaches it, and
    // a plain print's table has as many more cells, so that the picture is read from cells the size it was.
    if (!overscan_.valid || cmy.w != overscan_.canvas_w || cmy.h != overscan_.canvas_h) {
        error = "overscan: the negative does not match this pipeline's overscan layout";
        return false;
    }
    std::vector<float> block;
    overscan_params_block(block);
    film = gpu_->upload(block.data(), block.size() * sizeof(float), error);
    if (!film) return false;
    const float bare = hi - lo;
    for (double d : overscan_.hole_cmy) { lo = std::fmin(lo, float(d) - 0.02f); hi = std::fmax(hi, float(d) + 0.02f); }
    side = std::max(side, std::min(uint32_t(std::ceil(48.0f * (hi - lo) / bare)) + 1, 98u));
    return true;
}

// Where `ended_curve`'s grids cannot be read for a curve: an interval is marked (a byte) when the curve there, or
// within `near` of it -- what the value it is read at may be off by -- moves by more than `most` against the grid's
// line, or moves that much over `near` alone. 38 of the catalogue's 116
// films have some, up to a tenth of the 147,456, most of them at the film's base.
bool Pipeline::curve_doubt(const gpu::BufferRef& x, const gpu::BufferRef& y, size_t k, const float span[7], const gpu::BufferRef& curve,
                           float near, float most, gpu::BufferRef& out, std::string& error) {
    const float* xs = static_cast<const float*>(gpu_->contents(x.get()));
    const float* ys = static_cast<const float*>(gpu_->contents(y.get()));
    std::string key = "doubt";
    for (const float* p : {xs, ys}) key.append(reinterpret_cast<const char*>(p), 3 * k * sizeof(float));
    key.append(reinterpret_cast<const char*>(&near), sizeof near).append(reinterpret_cast<const char*>(&most), sizeof most);
    if ((out = cache_->device_table(key))) return true;
    const float* t = static_cast<const float*>(gpu_->contents(curve.get()));
    const size_t n = size_t(span[6]);
    std::vector<uint8_t> m(9 * n + 1, 0);     // and at the end whether any is
    for (size_t c = 0; c < 3; ++c) {
        const double lo = xs[c], w = double(xs[3 * (k - 1) + c]) - lo;
        const double from[3] = {lo, lo, lo + w * (1.0 - 1.0 / 64.0)}, wide[3] = {w, w / 64.0, w / 64.0};
        for (size_t g = 0; g < 3; ++g) {
            const double step = wide[g] / double(n);
            uint8_t* mark = &m[(c * 3 + g) * n];
            const float* line = &t[2 * (c * 3 + g) * n];
            const auto at = [&](double v) { return std::min(std::max((v - from[g]) / step, 0.0), double(n) - 1.0); };
            for (size_t i = 0; i < k; ++i) {
                const double v = xs[3 * i + c];
                if (i + 1 < k) {      // steep: `near` along it is more than `most`
                    const double dx = double(xs[3 * (i + 1) + c]) - v, dy = std::fabs(double(ys[3 * (i + 1) + c]) - ys[3 * i + c]);
                    if (dy > most && dy * near > most * dx && v + dx + near >= from[g] && v - near <= from[g] + wide[g])
                        for (size_t j = size_t(at(v - near)); j <= size_t(at(v + dx + near)); ++j) mark[j] = 1;
                }
                if (v + near < from[g] || v - near > from[g] + wide[g]) continue;
                const double u = std::min(std::max((v - from[g]) / step, 0.0), double(n) - 1e-9);
                const float* o = line + 2 * size_t(u);
                if (std::fabs(o[0] + (u - std::floor(u)) * o[1] - ys[3 * i + c]) > most)
                    for (size_t j = size_t(at(v - near)); j <= size_t(at(v + near)); ++j) mark[j] = 1;
            }
        }
    }
    m.back() = std::find(m.begin(), m.end(), uint8_t(1)) != m.end();
    out = gpu_->upload_persistent(m.data(), m.size(), error);
    if (!out) return false;
    cache_->keep_device_table(key, out, m.size());
    if (std::getenv("SPK_CURVE_LOG")) {
        size_t marked = 0;
        for (uint8_t v : m) marked += v;
        std::fprintf(stderr, "[curve] doubt in %zu of %zu\n", marked, m.size());
    }
    return true;
}

// The Digital Intermediate: no paper, no scan and no output transform, one pass (`spk_print_di`). It reads the
// tables where they are the curve, and sums the integral and searches the knots where they are not (`curve_doubt`):
// read there, five of the catalogue's 116 films were up to 519 codes away, and others 22.
bool Pipeline::print_di(const Image& cmy, const gpu::BufferRef& out, uint32_t stride, std::string& error) {
    PrintDi D{};
    D.w = cmy.w; D.h = cmy.h; D.stride = stride; D.N = 49;
    D.n = di_rows_.n; D.k = uint32_t(di_.curve.k);
    float lo, hi;
    gpu::BufferRef film = di_rows_.chd;
    const bool canvas = overscan_wanted();
    if (!negative_box(cmy, lo, hi, D.N, film, error)) return false;
    for (int c = 0; c < 3; ++c) { D.box[c] = lo; D.box[3 + c] = float(D.N - 1) / (hi - lo); }
    gpu::BufferRef lut, curve, doubt;
    bool good = true;
    if (!ended_curve(baked_.di_curve_x, baked_.di_curve_y, di_.curve.k, D.span, curve, good, error, 1e9)) return false;
    if (!good) { error = "digital intermediate: the film's inverted curve turns back"; return false; }
    if (!curve_doubt(baked_.di_curve_x, baked_.di_curve_y, di_.curve.k, D.span, curve, 2e-5f, 1.5e-4f, doubt, error) ||
        !integral_table(di_rows_, D.box, lut, error, D.N)) return false;
    di_encode_block(D.p);
    // The kernel that can go round such an interval takes 7.6 ms at 45 MP, the one that cannot 4.1.
    const bool steps = static_cast<const uint8_t*>(gpu_->contents(doubt.get()))[9 * size_t(D.span[6])] != 0;
    return gpu_->dispatch_groups(canvas ? (steps ? "spk_print_di_steps_canvas" : "spk_print_di_canvas") : steps ? "spk_print_di_steps" : "spk_print_di",
                                 {gpu::Arg::buf(cmy.buf), gpu::Arg::inline_bytes(&D, 1), gpu::Arg::buf(lut), gpu::Arg::buf(curve),
                                  gpu::Arg::buf(out), gpu::Arg::buf(di_rows_.chd), gpu::Arg::buf(di_rows_.base), gpu::Arg::buf(di_rows_.ixs),
                                  gpu::Arg::buf(baked_.di_curve_x), gpu::Arg::buf(baked_.di_curve_inv), gpu::Arg::buf(baked_.di_curve_y),
                                  gpu::Arg::buf(doubt), gpu::Arg::buf(film)},
                                 (cmy.w + 31) / 32, (cmy.h + 7) / 8, 32, 8, error) && gpu_->flush(error);
}

// What the block says of this print, and how far down the scanner's box of densities has to reach for it.
void Pipeline::print_variants(PrintVariants& V, float& box_lo) const {
    V = PrintVariants{};
    V.hdrScale = 1.0f;
    V.white = 1e9f;
    V.trustWhite = 8e-6f;        // half a code, as everywhere
    if (params_.print_render.edr_enabled && !params_.io.scan_film) {
        V.edr = 1;
        std::memcpy(V.edrP, gpu_->contents(baked_.edr_params.get()), sizeof V.edrP);
        // Paper white is one colour over much of a picture, and the half code the table was off there came out as five:
        // a mean of 1.19 codes where this leaves 0.2. None of it is read from the table; all of the range so took
        // 10-15 ms more at 45 MP.
        V.white = 0.9f * std::exp2(V.edrP[3] + 1.0f / V.edrP[4]);
        V.trustWhite = -1.0f;
    }
    if (scan_hdr_.active) {
        V.hdr = 1;
        std::memcpy(V.hdrT, gpu_->contents(baked_.scan_hdr_table.get()), sizeof V.hdrT);
        if (!scan_hdr_.stretch) V.hdrScale = float(scan_hdr_.output_scale);
        // A density under a layer's knee is read further below it. Less room under the curve for the grain than
        // a print has: it would be stretched with the rest, and past the box the read goes on straight.
        // Not on a canvas, whose box ends at its holes.
        const float lo = overscan_wanted() ? box_lo : box_lo + 0.15f;
        for (int c = 0; c < 3; ++c)
            if (lo < V.hdrT[2 * c]) box_lo = std::fmin(box_lo, V.hdrT[2 * c] - (V.hdrT[2 * c] - lo) * V.hdrT[2 * c + 1]);
    }
}

// The contrast mask (contrast_mask.cpp): its analysis from the table the print reads anyway, its base blurred here
// and not on the host -- which cost a wait for the grid, a Gaussian in doubles on every core and the grid sent back --
// and its gain an addition inside the print's own pass (`spk_mask_log10`).
bool Pipeline::print_mask(const Image& cmy, const gpu::BufferRef& lut, const float box[6], uint32_t side, PrintVariants& V, gpu::BufferRef& base,
                          std::string& error) {
    double sigma = 0.0;
    if (!contrast_mask_plan(cmy.w, cmy.h, sigma, error)) return false;
    V.maskW = mask_gw_; V.maskH = mask_gh_;
    std::memcpy(V.maskP, mask_params_ + 9, sizeof V.maskP);
    float p[9];
    for (int c = 0; c < 3; ++c) p[c] = float(std::log2(double(mask_params_[c]) * double(mask_params_[3 + c])));
    std::memcpy(p + 3, box, 6 * sizeof(float));
    const uint32_t m[5] = {cmy.w, cmy.h, mask_gw_, mask_gh_, side};
    const size_t cells = size_t(mask_gw_) * mask_gh_;
    const int r = std::max(1, int(std::ceil(4.0 * sigma)));
    std::vector<float> k(size_t(r) + 1);
    for (int i = 0; i <= r; ++i) k[size_t(i)] = float(std::exp(-0.5 * double(i * i) / (sigma * sigma)));
    gpu::BufferRef grid = gpu_->alloc(cells * sizeof(float), error), across = gpu_->alloc(cells * sizeof(float), error);
    gpu::BufferRef weights = gpu_->upload(k.data(), k.size() * sizeof(float), error);
    base = gpu_->alloc(cells * sizeof(float), error);
    if (!grid || !across || !weights || !base) return false;
    const uint32_t x[4] = {mask_gw_, mask_gh_, uint32_t(r), 0}, y[4] = {mask_gw_, mask_gh_, uint32_t(r), 1};
    return gpu_->dispatch("spk_mask_reduce_table", {gpu::Arg::buf(cmy.buf), gpu::Arg::buf(lut), gpu::Arg::inline_bytes(p, 9),
                                                    gpu::Arg::inline_bytes(m, 5), gpu::Arg::buf(grid)}, cells, error) &&
           gpu_->dispatch("spk_mask_blur", {gpu::Arg::buf(grid), gpu::Arg::inline_bytes(x, 4), gpu::Arg::buf(weights), gpu::Arg::buf(across)}, cells, error) &&
           gpu_->dispatch("spk_mask_blur", {gpu::Arg::buf(across), gpu::Arg::inline_bytes(y, 4), gpu::Arg::buf(weights), gpu::Arg::buf(base)}, cells, error);
}

// The scanner's own blur, and an unsharp mask wider than the finish reads for itself, between the two
// passes: the nodes' blurs, as they are. Not the coarse grid (`pyramid.cpp`): a region's print does not
// start on that grid's cells, and has to be the whole frame's picture.
bool Pipeline::print_spatial(Image& linear, bool wide_unsharp, std::string& error) {
    const auto pass = [&](double sigma, const Blur::Mix* mix) {
        const double s[3] = {sigma, sigma, sigma};
        Image out;
        if (!blur_.gaussian(linear, s, out, error, 3.0, nullptr, nullptr, mix) || !gpu_->flush(error)) return false;
        linear = out;
        return true;
    };
    if (const double sigma = scanner_blur_sigma(); sigma > 0.0 && !pass(sigma, nullptr)) return false;
    if (!wide_unsharp) return true;
    const double amount = params_.scanner.unsharp_mask[1];
    const Image sharp = linear;
    Blur::Mix mix;
    mix.x = &sharp;
    for (int c = 0; c < 3; ++c) { mix.a[c] = 1.0 + amount; mix.b[c] = -amount; }
    return pass(unsharp_sigma(), &mix);
}

// Under a film edge EDR is the picture's alone (API-SPEC §25), by where the picture's light is: the gate's coverage blurred as
// the picture's own edge was. `node_edr`'s two steps as they are -- the weight's blur is a recursion, and another blur's
// thousandth of a weight is a code of the print. Made before the print's own plane and kept as 16 bits of one channel,
// 138 MB of a 69 MP canvas where the node holds three floats, 825.
bool Pipeline::print_edr_weight(const Image& cmy, const gpu::BufferRef& film, gpu::BufferRef& weight, std::string& error) {
    const uint32_t n[1] = {uint32_t(cmy.pixels())};
    Image cov;
    if (!alloc_like(cmy, cov, error) ||
        !gpu_->dispatch("spk_overscan_picture_weight", {gpu::Arg::buf(film), gpu::Arg::inline_bytes(n, 1), gpu::Arg::buf(cov.buf)},
                        cmy.pixels(), error)) return false;
    if (const double sigma = edr_edge_sigma(); sigma > 0.0) {
        const double s[3] = {sigma, sigma, sigma};
        Image soft;
        if (!blur_.gaussian(cov, s, soft, error) || !gpu_->flush(error)) return false;
        cov = soft;
    }
    weight = gpu_->alloc(cmy.pixels() * sizeof(uint16_t), error);
    return weight && gpu_->dispatch("spk_edr_weight_pack", {gpu::Arg::buf(cov.buf), gpu::Arg::inline_bytes(n, 1), gpu::Arg::buf(weight)},
                                    cmy.pixels(), error) && gpu_->flush(error);
}

// The pixels EDR's finish could not answer for (`spk_print_finish_edr`), printed by the nodes: the
// negative round each, as an image five pixels wide, through the nodes as any other. Where the mask has
// left a pixel nearly no luminance, a table's last digit was thousands of codes (12,798 at worst, in 32 to
// 271 pixels of 3.8 million on the checks' hard-edged frame); the nodes' own digits are the picture.
// More of them than there is room for, or a scanner's blur wider than a patch: the nodes print it all.
//
// On a film-edge canvas a patch is no canvas: the holes are laid into it as it is gathered, the nodes print it as plain film
// -- twice for a pair whose hue is the negative's, which is the picture's alone, and each pixel keeps the one its place
// has -- and the scan's light and EDR by its weight go on by the pixel's place (`spk_patch_finish_canvas`).
bool Pipeline::print_doubtful(const Image& cmy, const gpu::Arg& block, const gpu::BufferRef& list, uint32_t room, bool glare,
                              const gpu::BufferRef& veil, const gpu::BufferRef& film, const gpu::BufferRef& weight, const gpu::BufferRef& out,
                              bool& declined, std::string& error) {
    uint32_t n = 0;
    if (!gpu_->read(list.get(), 0, &n, sizeof n, error)) return false;
    if (std::getenv("SPK_CURVE_LOG")) std::fprintf(stderr, "[edr] %u pixels to the nodes, room for %u\n", n, room);
    if (n == 0) return true;
    if (n > room || scanner_blur_sigma() > 0.0) { declined = true; return true; }
    const bool canvas = overscan_wanted();
    struct Quiet {
        Pipeline& p; Progress* was; bool hue;
        ~Quiet() { p.progress_ = was; p.negative_hue_active_ = hue; p.patching_ = false; }
    } quiet{*this, progress_, negative_hue_active_};
    progress_ = nullptr;      // one node to whoever watches: the direct print
    patching_ = canvas;
    Chain chain, next;
    chain.cur.w = 5; chain.cur.h = 5 * n; chain.cur.c = 3;
    chain.cur.buf = gpu_->alloc(chain.cur.bytes(), error);
    if (!chain.cur.buf ||
        !gpu_->dispatch(canvas ? "spk_patch_gather_canvas" : "spk_patch_gather",
                        {gpu::Arg::buf(cmy.buf), block, gpu::Arg::buf(list), gpu::Arg::buf(chain.cur.buf), gpu::Arg::buf(film)},
                        chain.cur.pixels(), error) ||
        !print_spectral(chain, next, error)) return false;
    if (canvas && negative_hue_active_) {
        Chain bare;
        Image both;
        negative_hue_active_ = false;
        if (!print_spectral(chain, bare, error) || !alloc_like(chain.cur, both, error) ||
            !gpu_->dispatch("spk_patch_gate", {gpu::Arg::buf(next.cur.buf), block, gpu::Arg::buf(list), gpu::Arg::buf(both.buf), gpu::Arg::buf(film),
                                               gpu::Arg::buf(bare.cur.buf)}, both.pixels(), error) || !gpu_->flush(error)) return false;
        next.cur = both;
    }
    chain = next;
    if (glare) {
        Image veiled;
        if (!alloc_like(chain.cur, veiled, error) ||
            !gpu_->dispatch("spk_patch_glare", {gpu::Arg::buf(chain.cur.buf), block, gpu::Arg::buf(list), gpu::Arg::buf(veiled.buf),
                                                gpu::Arg::buf(veil)}, veiled.pixels(), error) || !gpu_->flush(error)) return false;
        chain.cur = veiled;
    }
    Image sharp, lit;
    if (!print_linear(chain, next, error) || !node_unsharp(next.cur, sharp, error) || !gpu_->flush(error)) return false;
    if (canvas)
        return gpu_->dispatch("spk_patch_finish_canvas", {gpu::Arg::buf(sharp.buf), block, gpu::Arg::buf(list), gpu::Arg::buf(out),
                                                          gpu::Arg::buf(baked_.edr_lut), gpu::Arg::buf(film), gpu::Arg::buf(weight)}, n, error) &&
               gpu_->flush(error);
    if (!node_edr(sharp, lit, error)) return false;
    const uint32_t stride = 5;
    gpu::BufferRef codes = gpu_->alloc(size_t(stride) * lit.h * 4 * sizeof(uint16_t), error);
    if (!codes) return false;
    const uint32_t meta[4] = {uint32_t(lit.pixels()), lit.w, stride, output_cctf_mode_};
    const bool ok = params_.io.output_cctf_encoding
        ? gpu_->dispatch("spk_cctf_to_rgba16", {gpu::Arg::buf(lit.buf), gpu::Arg::buf(baked_.output_matrix), gpu::Arg::inline_bytes(meta, 4),
                                                gpu::Arg::buf(codes)}, lit.pixels(), error)
        : gpu_->dispatch("spk_to_rgba16", {gpu::Arg::buf(lit.buf), gpu::Arg::inline_bytes(meta, 3), gpu::Arg::buf(codes)}, lit.pixels(), error);
    return ok && gpu_->dispatch("spk_patch_place_back", {gpu::Arg::buf(codes), block, gpu::Arg::buf(list), gpu::Arg::buf(out),
                                                         gpu::Arg::inline_bytes(&stride, 1)}, n, error) && gpu_->flush(error);
}

}  // namespace spk
