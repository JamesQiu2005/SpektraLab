// pyramid.cpp -- `Blur::mixture`'s wide components on a coarse grid (`shaders/pyramid.metal`).
//
// **What it has to equal is the recursion, not the Gaussian.** The Young & van Vliet filter
// `Blur::iir` runs is 2-5 % (L1) from a true Gaussian at the sigmas a frame uses and 10 % at the
// couplers' widest, and every picture this engine has made has that in it. So each coarse kernel is
// fitted to the recursion's own response: with P the halving filter's response,
//     K(nu) * prod_j P(2^j f)^2  ~  H_yvv(f),    nu = 2^level f,
// by least squares over the coarse band, DC held exactly (a flat field stays flat to the bit's
// rounding). Largest error of one component's whole impulse response, over every phase of the grid,
// for an input of amplitude 1 -- L1 / L2, before the component's own weight:
//     sigma 3.2 (level 1)  3.5e-3 / 9e-4      sigma 25.8 (3)  7e-5 / 4e-6
//     sigma 4.6 (1)        4e-4 / 1e-4        sigma 69.9 (4)  8e-6 / 4e-7
//     sigma 14.9 (2)       6e-5 / 4e-6        sigma 127 (5)   1e-5 / 4e-7
// The first row is the recursion's own high-frequency remainder, 0.3 % of whatever a photograph has
// above a quarter of the pixel band.
//
// **The edges.** At the left and top the recursion starts from the edge's own value, which is the
// replicated edge the planes here carry. At the right and bottom its backward sweep starts from the
// forward sweep's *last value* as if it had settled, which it has not: the last few sigma of every
// line are off by up to 7 % of the picture there, and the pictures this engine has made have it. It
// is a rank-3 term (`EdgeTerm`): the forward sweep's three last values, read off the line, and what
// each of them adds back over the line's end. Without it: 4,588 counts of 65,535 at a photograph's
// bottom row.
//
// `SPK_BLUR_EXACT=1` is the recursion, for the comparison.
#include <cmath>
#include <cstdlib>
#include <map>
#include <mutex>
#include <tuple>

#include "blur.hpp"

namespace spk {

namespace {

constexpr double kHalf[4] = {0.25573757106324374, 0.16695958532041283, 0.06550438063379789, 0.011798462982545622};
constexpr uint32_t kPad = 4;       // cells stored past each edge of a coarse plane
constexpr int kMaxR = 64;          // `kFirMaxR`
constexpr int kMaxLevel = 6;          // `Blur::kGrid` is its cell
constexpr double kTwoPi = 6.283185307179586;

double half_response(double f) {
    double a = 0.0;
    for (int k = 0; k < 4; ++k) a += 2.0 * kHalf[k] * std::cos(kTwoPi * f * (k + 0.5));
    return a;
}

double yvv_response(const double b[4], double f) {
    const double c1 = std::cos(kTwoPi * f), s1 = std::sin(kTwoPi * f);
    const double c2 = std::cos(2 * kTwoPi * f), s2 = std::sin(2 * kTwoPi * f);
    const double c3 = std::cos(3 * kTwoPi * f), s3 = std::sin(3 * kTwoPi * f);
    const double re = 1.0 - b[1] * c1 - b[2] * c2 - b[3] * c3, im = b[1] * s1 + b[2] * s2 + b[3] * s3;
    return b[0] * b[0] / (re * re + im * im);
}

// sigma / 2^level in [3, 6). A component of little weight one level coarser was 7 ms less at 45 MP, and
// 3.5 times the mean error on a steep film (Neopan 1600 at 8 mm: 1.78 of 65,535 against 0.51).
int level_of(double sigma) {
    const double least = 3.0;
    int l = 1;
    while (l < kMaxLevel && sigma >= least * double(2 << l)) ++l;
    return l;
}

// The fit: k[0..R], sum k[0] + 2 sum k[1..] = 1.
std::vector<double> fit(double sigma, int level) {
    const double d = double(1 << level);
    const int R = std::min(kMaxR, int(std::ceil(8.0 * sigma / d)));
    const int n = R + 1, nf = 6 * n;
    double b[4];
    yvv_coeffs(sigma, b);
    std::vector<double> Q(size_t(n * n), 0.0), g(size_t(n), 0.0), row(size_t(n), 0.0);
    for (int i = 0; i < nf; ++i) {
        const double nu = 0.5 * (i + 0.5) / nf, f = nu / d;
        double c = 1.0;
        for (int j = 0; j < level; ++j) { const double p = half_response(f * double(1 << j)); c *= p * p; }
        const double h = yvv_response(b, f);
        for (int k = 0; k < n; ++k) row[size_t(k)] = c * (k ? 2.0 : 1.0) * std::cos(kTwoPi * nu * k);
        for (int r = 0; r < n; ++r) {
            g[size_t(r)] += row[size_t(r)] * h / nf;
            for (int k = 0; k <= r; ++k) Q[size_t(r * n + k)] += row[size_t(r)] * row[size_t(k)] / nf;
        }
    }
    for (int r = 0; r < n; ++r) Q[size_t(r * n + r)] += 1e-14;
    // Cholesky, two right-hand sides: the data and the DC constraint.
    for (int r = 0; r < n; ++r)
        for (int c = 0; c <= r; ++c) {
            double v = Q[size_t(r * n + c)];
            for (int k = 0; k < c; ++k) v -= Q[size_t(r * n + k)] * Q[size_t(c * n + k)];
            Q[size_t(r * n + c)] = r == c ? std::sqrt(std::fmax(v, 1e-30)) : v / Q[size_t(c * n + c)];
        }
    auto solve = [&](std::vector<double> v) {
        for (int r = 0; r < n; ++r) { for (int k = 0; k < r; ++k) v[size_t(r)] -= Q[size_t(r * n + k)] * v[size_t(k)]; v[size_t(r)] /= Q[size_t(r * n + r)]; }
        for (int r = n - 1; r >= 0; --r) { for (int k = r + 1; k < n; ++k) v[size_t(r)] -= Q[size_t(k * n + r)] * v[size_t(k)]; v[size_t(r)] /= Q[size_t(r * n + r)]; }
        return v;
    };
    std::vector<double> one(size_t(n), 2.0);
    one[0] = 1.0;
    std::vector<double> x = solve(g);
    const std::vector<double> y = solve(one);
    double sx = 0.0, sy = 0.0;
    for (int k = 0; k < n; ++k) { sx += one[size_t(k)] * x[size_t(k)]; sy += one[size_t(k)] * y[size_t(k)]; }
    const double mu = (1.0 - sx) / sy;
    for (int k = 0; k < n; ++k) x[size_t(k)] += mu * y[size_t(k)];
    return x;
}

// A fit is ~0.3 ms and a slider asks for the same sigmas again: kept, bounded. Never destroyed, lock and all: a render
// may still be here while a quit's `exit()` tears the statics down (colour.cpp, app/SpektraLab/tools/exit_render_check.swift:
// 54 of 60 quits during a render aborted in this lock until 2026-12-26).
const std::vector<double>& fitted(double sigma, int level) {
    static std::mutex& lock = *new std::mutex;
    static auto& kept = *new std::map<std::pair<double, int>, std::vector<double>>;
    std::lock_guard<std::mutex> guard(lock);
    auto it = kept.find({sigma, level});
    if (it != kept.end()) return it->second;
    if (kept.size() > 4096) kept.clear();
    return kept.emplace(std::make_pair(sigma, level), fit(sigma, level)).first->second;
}

// --- the recursion's right/bottom edge ------------------------------------------------------------
//
// With w the forward sweep and x_e the line's last pixel, an unbroken recursion would carry on past
// the edge as w[m] - x_e = sum_j C_j[m] g_j, g_j = w[N-j] - x_e (j = 1..3), C_j the homogeneous
// solutions. The engine's holds w[N-1] instead. The backward sweep of the difference is what the
// picture gains: sum_j E_j[n] g_j. Both the readings g_j (weights h[N-j-n] on the line, h the forward
// impulse response) and the profiles E_j are smooth on the scale of sigma, so both live on the grid.
struct EdgeTerm { int L = 0, M = 0; std::vector<float> q, e; };   // per cell from the last stored: 3 values

// The doubling, `levels` times, of a line of coarse cells (cell c's children are 2c, 2c + 1).
std::vector<double> doubled(std::vector<double> v, int levels) {
    for (int l = 0; l < levels; ++l) {
        const int n = int(v.size());
        std::vector<double> f(size_t(2 * n));
        auto at = [&](int i) { return v[size_t(std::min(std::max(i, 0), n - 1))]; };
        for (int x = 0; x < 2 * n; ++x) {
            const int c = x >> 1, s = (x & 1) ? 1 : -1;
            f[size_t(x)] = 2.0 * (kHalf[0] * at(c) + kHalf[1] * at(c + s) + kHalf[2] * at(c - s) + kHalf[3] * at(c + 2 * s));
        }
        v.swap(f);
    }
    return v;
}

// Coarse values whose doubling is `f` (a whole number of cells long): sampled, then corrected.
std::vector<double> on_grid(const std::vector<double>& f, int level) {
    const int d = 1 << level, n = int(f.size()) / d;
    auto sample = [&](const std::vector<double>& v) {
        std::vector<double> c(size_t(n), 0.0);
        for (int i = 0; i < n; ++i) c[size_t(i)] = 0.5 * (v[size_t(i * d + d / 2 - 1)] + v[size_t(i * d + d / 2)]);
        return c;
    };
    std::vector<double> c = sample(f);
    for (int it = 0; it < 4; ++it) {
        std::vector<double> r = doubled(c, level);
        for (size_t i = 0; i < r.size(); ++i) r[i] = f[i] - r[i];
        const std::vector<double> dc = sample(r);
        for (int i = 0; i < n; ++i) c[size_t(i)] += dc[size_t(i)];
    }
    return c;
}

EdgeTerm edge_term(double sigma, int level, uint32_t fine_n) {
    const int d = 1 << level;
    double b[4];
    yvv_coeffs(sigma, b);
    // The fine axis: n = 0 is `span` px before the line's end, a multiple of a cell from pixel 0.
    uint32_t cells = fine_n;
    for (int l = 0; l < level; ++l) cells = (cells + 1) / 2;                 // the level's logical length
    const int stored_end = int(cells) + int(kPad);                          // one past the last stored cell
    const int back = std::min(int(std::ceil(9.0 * sigma / d)) + 4, stored_end + int(kPad));
    const int first = stored_end - back;                                    // the first cell kept
    const int margin = 8;                                                   // cells, so `doubled`'s clamps are far off
    const int c0 = first - margin, n_cells = back + 2 * margin;
    const int n_fine = n_cells * d;
    const int N = int(fine_n) - c0 * d;                                     // the line's length on this axis
    const int far = N + int(14.0 * sigma) + n_fine;                         // where every transient has died
    EdgeTerm t;
    t.L = t.M = back;
    t.q.assign(size_t(3 * back), 0.0f);
    t.e.assign(size_t(3 * back), 0.0f);
    std::vector<double> h(size_t(n_fine), 0.0);
    for (int i = 0; i < n_fine; ++i) {
        double v = i == 0 ? b[0] : 0.0;
        for (int k = 1; k <= 3 && k <= i; ++k) v += b[k] * h[size_t(i - k)];
        h[size_t(i)] = v;
    }
    for (int j = 1; j <= 3; ++j) {
        std::vector<double> q(size_t(n_fine), 0.0), e(size_t(n_fine), 0.0), delta(size_t(far), 0.0);
        for (int n = 0; n <= N - j && n < n_fine; ++n) q[size_t(n)] = h[size_t(N - j - n)];
        double c1 = j == 1, c2 = j == 2, c3 = j == 3;                       // C_j at N-1, N-2, N-3
        for (int m = N; m < far; ++m) {
            const double c = b[1] * c1 + b[2] * c2 + b[3] * c3;
            c3 = c2; c2 = c1; c1 = c;
            delta[size_t(m)] = (j == 1 ? 1.0 : 0.0) - c;
        }
        double y1 = j == 1, y2 = y1, y3 = y1;
        for (int m = far - 1; m >= 0; --m) {
            const double y = b[0] * delta[size_t(m)] + b[1] * y1 + b[2] * y2 + b[3] * y3;
            y3 = y2; y2 = y1; y1 = y;
            if (m < n_fine) e[size_t(m)] = y;
        }
        const std::vector<double> qc = on_grid(q, level), ec = on_grid(e, level);
        for (int i = 0; i < back; ++i) {                                    // newest first
            const size_t c = size_t(margin + back - 1 - i);
            t.q[size_t(3 * i + j - 1)] = float(qc[c] * d);
            t.e[size_t(3 * i + j - 1)] = float(ec[c]);
        }
    }
    return t;
}

// Never destroyed, as `fitted`'s.
const EdgeTerm& edge_fitted(double sigma, int level, uint32_t n) {
    static std::mutex& lock = *new std::mutex;
    static auto& kept = *new std::map<std::tuple<double, int, uint32_t>, EdgeTerm>;
    std::lock_guard<std::mutex> guard(lock);
    auto it = kept.find({sigma, level, n});
    if (it != kept.end()) return it->second;
    if (kept.size() > 1024) kept.clear();
    return kept.emplace(std::make_tuple(sigma, level, n), edge_term(sigma, level, n)).first->second;
}

}  // namespace

bool Blur::pyramid_wanted(const Image& img, const std::vector<Component>& components) const {
#ifndef __APPLE__
    (void)img; (void)components;
    return false;
#else
    if (std::getenv("SPK_BLUR_EXACT") || img.c != 3) return false;
    double widest = 0.0;
    for (const Component& comp : components)
        for (int c = 0; c < 3; ++c)
            if (comp.weight[c] != 0.0) widest = std::max(widest, comp.sigma[c]);
    // Nothing wide: the FIR path as it was. A plane smaller than the grid it would be put on: too.
    return widest >= kSmallSigmaMax && std::min(img.w, img.h) >= 64;
#endif
}

uint32_t Blur::half_pad() { return kPad; }

uint32_t Blur::reach(const std::vector<Component>& components, double strength, double least) {
    // What the recursion leaves past k sigma, both sides, its largest over sigma 3-130.
    static const double tail[13] = {1, 0.32, 0.11, 2.2e-2, 7.7e-3, 3.1e-3, 6.7e-4, 1.7e-4, 5.8e-5, 2.0e-5, 6.9e-6, 2.2e-6, 6.6e-7};
    uint32_t r = 0;
    for (const Component& comp : components)
        for (int c = 0; c < 3; ++c) {
            const double s = comp.sigma[c], w = comp.weight[c] * strength;
            if (!(s > 0.0) || !(w > 0.0)) continue;
            if (is_fir(s)) { r = std::max(r, fir_radius(s)); continue; }
            const int l = level_of(s), d = 1 << l;
            const double whole = d * (std::min(double(kMaxR), std::ceil(8.0 * s / d)) + 8.0);   // the kernel's end, and the halvings'
            double k = 12.0;
            for (int i = 1; i < 13; ++i)
                if (w * tail[i] <= least) {
                    k = i - 1 + std::log(tail[i - 1] * w / least) / std::log(tail[i - 1] / tail[i]);
                    break;
                }
            r = std::max(r, uint32_t(std::ceil(std::min(whole, k * s + 4.0 * d))));
        }
    return r;
}

void Blur::by_reach(const std::vector<Component>& components, std::vector<Component>& small, std::vector<Wide>& wide) {
    for (const Component& comp : components) {
        Component s = comp;
        bool any_small = false;
        for (int c = 0; c < 3; ++c) {
            if (comp.sigma[c] < kSmallSigmaMax) any_small |= comp.weight[c] != 0.0;
            else s.weight[c] = 0.0;
        }
        if (any_small) small.push_back(s);
        // Channels of one component may straddle a level: each level takes its own, the others 0.
        for (int l = 1; l <= kMaxLevel; ++l) {
            Wide w{l, comp};
            bool any = false;
            for (int c = 0; c < 3; ++c) {
                if (comp.sigma[c] >= kSmallSigmaMax && comp.weight[c] != 0.0 && level_of(comp.sigma[c]) == l) any = true;
                else w.c.weight[c] = 0.0;
            }
            if (any) wide.push_back(w);
        }
    }
}

bool Blur::wide_sum(HalfSum half, uint32_t full_w, uint32_t full_h, const std::vector<Wide>& wide, HalfSum& out,
                    std::string& error) {
    int deepest = 1;
    for (const Wide& w : wide) deepest = std::max(deepest, w.level);
    struct Level { uint32_t w, h, pad; Image plane, sum; };
    std::vector<Level> lv(size_t(deepest) + 1);
    lv[1].w = half.w; lv[1].h = half.h; lv[1].pad = half.pad; lv[1].plane = std::move(half.plane);
    auto make = [&](const Level& l, Image& p) {
        p.w = l.w + 2 * l.pad; p.h = l.h + 2 * l.pad; p.c = 3;
        p.buf = gpu_->alloc(p.bytes(), error);
        return static_cast<bool>(p.buf);
    };
    for (int l = 2; l <= deepest; ++l) {
        Level& f = lv[size_t(l - 1)];
        Level& c = lv[size_t(l)];
        c.w = (f.w + 1) / 2; c.h = (f.h + 1) / 2; c.pad = kPad;
        if (!make(c, c.plane)) return false;
        const uint32_t m[6] = {f.w, f.h, f.pad, c.w, c.h, c.pad};
        if (!gpu_->dispatch_groups("spk_pyr_down",
                                   {gpu::Arg::buf(f.plane.buf), gpu::Arg::inline_bytes(m, 6), gpu::Arg::buf(c.plane.buf)},
                                   (c.plane.w + 15) / 16, (c.plane.h + 15) / 16, 16, 16, error)) return false;
    }

    // --- blur each level, and sum on the way up ------------------------------------------------
    for (int l = deepest; l >= 1; --l) {
        Level& at = lv[size_t(l)];
        for (const Wide& w : wide) {
            if (w.level != l) continue;
            int R = 0;
            const std::vector<double>* k[3] = {nullptr, nullptr, nullptr};
            for (int c = 0; c < 3; ++c) {
                if (w.c.weight[c] == 0.0) continue;
                k[c] = &fitted(w.c.sigma[c], l);
                R = std::max(R, int(k[c]->size()) - 1);
            }
            std::vector<float> table(size_t(3 * (R + 1)), 0.0f);
            for (int c = 0; c < 3; ++c)
                for (size_t i = 0; k[c] && i < k[c]->size(); ++i) table[3 * i + size_t(c)] = float((*k[c])[i]);
            gpu::BufferRef kb = gpu_->upload(table.data(), table.size() * sizeof(float), error);
            const float wt[3] = {float(w.c.weight[0]), float(w.c.weight[1]), float(w.c.weight[2])};
            const float unit[3] = {1.0f, 1.0f, 1.0f};
            // The line ends (`EdgeTerm`), after each axis's own pass and on what that pass read.
            auto ends = [&](const Image& read, Image& onto, uint32_t n, uint32_t axis, const float* by) {
                int L = 0;
                const EdgeTerm* t[3] = {nullptr, nullptr, nullptr};
                for (int c = 0; c < 3; ++c) if (k[c]) { t[c] = &edge_fitted(w.c.sigma[c], l, n); L = std::max(L, t[c]->L); }
                std::vector<float> q(size_t(9 * L), 0.0f), e(size_t(9 * L), 0.0f);
                for (int c = 0; c < 3; ++c)
                    for (int i = 0; t[c] && i < 3 * t[c]->L; ++i) { q[size_t(3 * i + c)] = t[c]->q[size_t(i)]; e[size_t(3 * i + c)] = t[c]->e[size_t(i)]; }
                gpu::BufferRef qb = gpu_->upload(q.data(), q.size() * sizeof(float), error);
                gpu::BufferRef eb = gpu_->upload(e.data(), e.size() * sizeof(float), error);
                if (!qb || !eb) return false;
                const uint32_t me[5] = {read.w, read.h, uint32_t(L), uint32_t(L), axis};
                return gpu_->dispatch("spk_pyr_edge",
                                      {gpu::Arg::buf(read.buf), gpu::Arg::buf(qb), gpu::Arg::buf(eb), gpu::Arg::inline_bytes(me, 5),
                                       gpu::Arg::inline_bytes(by, 3), gpu::Arg::buf(onto.buf)},
                                      axis == 0 ? read.h : read.w, error);
            };
            Image mid;
            if (!kb || !make(at, mid)) return false;
            const bool add = static_cast<bool>(at.sum.buf);
            if (!add && !make(at, at.sum)) return false;
            const uint32_t m[5] = {mid.w, mid.h, uint32_t(R), 0, add ? 1u : 0u};
            if (!gpu_->dispatch_groups("spk_pyr_fir_x",
                                       {gpu::Arg::buf(at.plane.buf), gpu::Arg::buf(kb), gpu::Arg::inline_bytes(m, 5), gpu::Arg::buf(mid.buf)},
                                       (mid.w + 63) / 64, mid.h, 64, 1, error)) return false;
            if (ends_right_ && !ends(at.plane, mid, full_w, 0, unit)) return false;
            if (!gpu_->dispatch_groups("spk_pyr_fir_y",
                                       {gpu::Arg::buf(mid.buf), gpu::Arg::buf(kb), gpu::Arg::inline_bytes(m, 5), gpu::Arg::buf(at.sum.buf),
                                        gpu::Arg::inline_bytes(wt, 3)},
                                       mid.w, (mid.h + 63) / 64, 1, 64, error)) return false;
            if (ends_bottom_ && !ends(mid, at.sum, full_h, 1, wt)) return false;
        }
        at.plane = Image{};
        if (l < deepest) {
            Level& deep = lv[size_t(l + 1)];
            const bool add = static_cast<bool>(at.sum.buf);
            if (!add && !make(at, at.sum)) return false;
            const uint32_t m[7] = {at.w, at.h, at.pad, deep.w, deep.h, deep.pad, add ? 1u : 0u};
            if (!gpu_->dispatch("spk_pyr_up",
                                {gpu::Arg::buf(deep.sum.buf), gpu::Arg::inline_bytes(m, 7), gpu::Arg::buf(at.sum.buf)},
                                at.sum.pixels(), error)) return false;
            deep.sum = Image{};
        }
    }
    out.plane = lv[1].sum; out.w = lv[1].w; out.h = lv[1].h; out.pad = lv[1].pad;
    return true;
}

bool Blur::pyramid(const Image& img, const std::vector<Component>& components, Image& out,
                   std::string& error, double truncate, const Mix* mix) {
    std::vector<Component> small;
    std::vector<Wide> wide;
    by_reach(components, small, wide);
    HalfSum one;
    {
        HalfSum half;
        half.w = (img.w + 1) / 2; half.h = (img.h + 1) / 2; half.pad = kPad;
        half.plane.w = half.w + 2 * kPad; half.plane.h = half.h + 2 * kPad; half.plane.c = 3;
        half.plane.buf = gpu_->alloc(half.plane.bytes(), error);
        if (!half.plane.buf) return false;
        const uint32_t m[6] = {img.w, img.h, 0, half.w, half.h, half.pad};
        if (!gpu_->dispatch_groups("spk_pyr_down",
                                   {gpu::Arg::buf(img.buf), gpu::Arg::inline_bytes(m, 6), gpu::Arg::buf(half.plane.buf)},
                                   (half.plane.w + 15) / 16, (half.plane.h + 15) / 16, 16, 16, error)) return false;
        if (!wide_sum(std::move(half), img.w, img.h, wide, one, error)) return false;
    }

    return finish(img, small, &one, out, error, truncate, mix);
}

bool Blur::small_wanted(const Image& img, const std::vector<Component>& components) const {
#ifndef __APPLE__
    (void)img; (void)components;
    return false;
#else
    if (std::getenv("SPK_BLUR_EXACT") || img.c != 3) return false;
    for (const Component& comp : components)
        for (int c = 0; c < 3; ++c) if (comp.sigma[c] >= kSmallSigmaMax && comp.weight[c] != 0.0) return false;
    return components.size() <= 4;   // `truncate` is 3 everywhere, and 3 x 3 sigma is radius 9
#endif
}

// The full-size step: the small components in one visit to a tile, on the doubled half-size sum when
// there is one, and the mix.
bool Blur::finish(const Image& img, const std::vector<Component>& small, HalfSum* wide, Image& out, std::string& error,
                  double truncate, const Mix* mix) {
    std::vector<float> ks(4 * 10 * 3, 0.0f), ws(4 * 3, 0.0f);
    uint32_t rad[4] = {0, 0, 0, 0};
    bool fits = small.size() <= 4;
    for (size_t q = 0; fits && q < small.size(); ++q)
        for (int c = 0; c < 3; ++c) {
            Vec kv;
            const size_t r = is_fir(small[q].sigma[c]) ? gaussian_kernel_1d(small[q].sigma[c], truncate, kv) : (kv.assign(1, 1.0), 0);
            if (r > 9) { fits = false; break; }
            rad[q] = std::max(rad[q], uint32_t(r));
            for (size_t i = 0; i <= r; ++i) ks[3 * (10 * q + i) + size_t(c)] = float(kv[r + i]);
            ws[3 * q + size_t(c)] = float(small[q].weight[c]);
        }
    if (!fits && !wide) { error = "blur: these components are not a tile's"; return false; }
    float ab[6] = {0, 0, 0, 1, 1, 1};
    const bool own_mix = fits && mix && mix->x->buf.get() == img.buf.get();
    if (own_mix) for (int c = 0; c < 3; ++c) { ab[c] = float(mix->a[c]); ab[3 + c] = float(mix->b[c]); }
    const uint32_t m[10] = {img.w, img.h, wide ? wide->w : 0, wide ? wide->h : 0, wide ? wide->pad : 0,
                            fits ? uint32_t(small.size()) : 0u, rad[0], rad[1], rad[2], rad[3]};
    Image sum;
    if (!alloc_like(img, sum, error)) return false;
    if (!gpu_->dispatch_groups(wide ? "spk_pyr_finish" : "spk_small_sum",
                               {gpu::Arg::buf(img.buf), gpu::Arg::buf(wide ? wide->plane.buf : img.buf), gpu::Arg::inline_bytes(ks.data(), ks.size()),
                                gpu::Arg::inline_bytes(ws.data(), ws.size()), gpu::Arg::inline_bytes(ab, 6),
                                gpu::Arg::inline_bytes(m, 10), gpu::Arg::buf(sum.buf)},
                               (img.w + 21) / 22, (img.h + 21) / 22, 22, 22, error)) return false;
    if (wide) wide->plane = Image{};
    if (!fits)
        for (const Component& comp : small) {   // more or wider than a tile holds: the FIR passes, added on
            Image next;
            double s[3];
            for (int c = 0; c < 3; ++c) s[c] = comp.sigma[c] < kSmallSigmaMax ? comp.sigma[c] : 0.0;
            if (!gaussian(img, s, next, error, truncate, &sum, comp.weight)) return false;
            sum = next;
        }
    if (mix && !own_mix) {
        if (!lincomb(*mix->x, sum, mix->a, mix->b, out, error)) return false;
    } else {
        out = sum;
    }
    if (sweep_report_) { sweep_report_->bands.push_back({0, img.h}); sweep_report_->launches += 1; }
    return img.pixels() < size_t(2000000) || gpu_->flush(error);   // small planes: not worth the wait
}

}  // namespace spk
