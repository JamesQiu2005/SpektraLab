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
// A grid coarser: 5.9 on level 2, 3.4e-3 / 5e-4; 14.9 on 3, 7e-4 / 7e-5; 25.8 on 4, 1.5e-3 / 1e-4.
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

// sigma / 2^level in [3, 6). Coarser where a component's weight is small was tried twice: 7 ms less at 45 MP and 3.5
// times the mean error on a steep film (Neopan 1600 at 8 mm: 1.78 of 65,535 against 0.51), and on 2026-12-27, by the fit's
// own error times the weight, 5 ms less and the frame's edges further off. Under three cells a sigma the recursion's end
// (`EdgeTerm`) is not smooth on the grid: 45 MP of Portra was 2,055 codes from it at the last rows for 1,437, and a lamp
// on the first row 15 from the nodes for 3.
int level_of(double sigma) {
    const double least = 3.0;
    int l = 1;
    while (l < kMaxLevel && sigma >= least * double(2 << l)) ++l;
    return l;
}
// Taps a side, in cells. 6.5 sigma costs a photograph's worst pixel half as much again (538 codes for
// 702, a steep film at 10 mm), and 9 gives nothing back.
int radius_of(double sigma, int level) { return std::min(kMaxR, int(std::ceil(8.0 * sigma / double(1 << level)))); }

// The fit: k[0..R], sum k[0] + 2 sum k[1..] = 1.
std::vector<double> fit(double sigma, int level) {
    const double d = double(1 << level);
    const int R = radius_of(sigma, level);
    const int n = R + 1, nf = 6 * n;
    double b[4];
    yvv_coeffs(sigma, b);
    // Under the crossover the blur is the FIR and that is what is fitted: the grain's draws alone ask for it
    // (film_variants.cpp). On white noise the spread is the FIR's to 0.2 % at sigma 1.5 and 0.01 % from 2.
    Vec taps;
    const size_t reach = sigma < kSmallSigmaMax ? gaussian_kernel_1d(sigma, 3.0, taps) : 0;
    const auto fir_response = [&](double f) {
        double a = taps[reach];
        for (size_t i = 1; i <= reach; ++i) a += 2.0 * taps[reach + i] * std::cos(kTwoPi * f * double(i));
        return a;
    };
    std::vector<double> Q(size_t(n * n), 0.0), g(size_t(n), 0.0), row(size_t(n), 0.0);
    for (int i = 0; i < nf; ++i) {
        const double nu = 0.5 * (i + 0.5) / nf, f = nu / d;
        double c = 1.0;
        for (int j = 0; j < level; ++j) { const double p = half_response(f * double(1 << j)); c *= p * p; }
        const double h = reach ? fir_response(f) : yvv_response(b, f);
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
            const double whole = d * (double(radius_of(s, l)) + 8.0);   // the kernel's end, and the halvings'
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
                    std::string& error, int top, bool split, const uint32_t* need) {
    int deepest = top;
    for (const Wide& w : wide) deepest = std::max(deepest, w.level);
    struct Level { uint32_t w, h, pad; Image plane, sum; };
    std::vector<Level> lv(size_t(deepest) + 1);
    lv[size_t(top)].w = half.w; lv[size_t(top)].h = half.h; lv[size_t(top)].pad = half.pad;
    lv[size_t(top)].plane = std::move(half.plane);
    lv[size_t(top)].sum = std::move(out.plane);      // onto what is there
    auto make = [&](const Level& l, Image& p) {
        p.w = l.w + 2 * l.pad; p.h = l.h + 2 * l.pad; p.c = 3;
        p.buf = gpu_->alloc(p.bytes(), error);
        return static_cast<bool>(p.buf);
    };
    for (int l = top + 1; l <= deepest; ++l) {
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
    for (int l = deepest; l >= top; --l) {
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
                for (int c = 0; c < 3; ++c) if (k[c] && w.c.sigma[c] >= kSmallSigmaMax) { t[c] = &edge_fitted(w.c.sigma[c], l, n); L = std::max(L, t[c]->L); }
                if (L == 0) return true;   // a FIR has no such end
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
            // The finest level's own blurs only where they are read, in stored cells, and all the way to an
            // edge the recursion's own ending may reach from.
            uint32_t x0 = 0, y0 = 0, x1 = mid.w, y1 = mid.h;
            if (need && l == top) {
                x0 = need[0]; y0 = need[1];
                if (!ends_right_ || need[0] + need[2] + 2 * at.pad + 64 < mid.w) x1 = std::min(mid.w, need[0] + need[2] + 2 * at.pad);
                if (!ends_bottom_ || need[1] + need[3] + 2 * at.pad + 64 < mid.h) y1 = std::min(mid.h, need[1] + need[3] + 2 * at.pad);
            }
            const uint32_t above = y0 > 64 + uint32_t(R) ? y0 - 64 - uint32_t(R) : 0, below = std::min(mid.h, y1 + uint32_t(R));
            const uint32_t m[7] = {mid.w, mid.h, uint32_t(R), 0, add ? 1u : 0u, x0, above}, my[7] = {mid.w, mid.h, uint32_t(R), 0, add ? 1u : 0u, x0, y0};
            if (!gpu_->dispatch_groups("spk_pyr_fir_x",
                                       {gpu::Arg::buf(at.plane.buf), gpu::Arg::buf(kb), gpu::Arg::inline_bytes(m, 7), gpu::Arg::buf(mid.buf)},
                                       (x1 - x0 + 63) / 64, (below - above + 7) / 8, 64, 8, error)) return false;
            if (ends_right_ && !ends(at.plane, mid, full_w, 0, unit)) return false;
            if (!gpu_->dispatch_groups("spk_pyr_fir_y",
                                       {gpu::Arg::buf(mid.buf), gpu::Arg::buf(kb), gpu::Arg::inline_bytes(my, 7), gpu::Arg::buf(at.sum.buf),
                                        gpu::Arg::inline_bytes(wt, 3)},
                                       (x1 - x0 + 7) / 8, (y1 - y0 + 63) / 64, 8, 64, error)) return false;
            if (ends_bottom_ && !ends(mid, at.sum, full_h, 1, wt)) return false;
        }
        at.plane = Image{};
        if (l < deepest) {
            Level& deep = lv[size_t(l + 1)];
            if (split && l == top) {
                // With no component of its own the level is a plane of nothing, and the reader adds to it.
                out.quarter = deep.sum;
                if (!at.sum.buf) {
                    if (!make(at, at.sum)) return false;
                    if (!gpu_->dispatch("spk_pyr_clear", {gpu::Arg::buf(at.sum.buf)}, at.sum.pixels(), error)) return false;
                }
                continue;
            }
            const bool add = static_cast<bool>(at.sum.buf);
            if (!add && !make(at, at.sum)) return false;
            const uint32_t m[7] = {at.w, at.h, at.pad, deep.w, deep.h, deep.pad, add ? 1u : 0u};
            if (!gpu_->dispatch("spk_pyr_up",
                                {gpu::Arg::buf(deep.sum.buf), gpu::Arg::inline_bytes(m, 7), gpu::Arg::buf(at.sum.buf)},
                                at.sum.pixels(), error)) return false;
            deep.sum = Image{};
        }
    }
    const Level& own = lv[size_t(top)];
    out.plane = own.sum; out.w = own.w; out.h = own.h; out.pad = own.pad;
    return true;
}

// A symmetric kernel of five cells with a variance and a fourth moment, both in cells.
void Blur::five(double var, double fourth, double k[3]) {
    k[2] = (fourth - var) / 24.0;
    k[1] = 0.5 * var - 4.0 * k[2];
    k[0] = 1.0 - 2.0 * (k[1] + k[2]);
}
// And one of thirteen on two axes, for a sum of such blurs, which is no product of two: `all` of it, its x^2, its x^4
// and its x^2 y^2. All a bounce of three cells and more sees of a kernel this small.
void Blur::thirteen(double all, double x2, double x4, double x2y2, double k[4]) {
    k[2] = x2y2 / 4.0;
    k[3] = (x4 - x2) / 24.0;
    k[1] = (x2 - 4.0 * k[2] - 8.0 * k[3]) / 2.0;
    k[0] = all - 4.0 * (k[1] + k[2] + k[3]);
}

// A second mixture, of what the first one makes, onto the first one's wide part `sum`. `half` is the picture x, S = `sum`,
// both half size; `taps`: what the small part makes of x and what S is owed for being stored as it is, and what weighs
// them, as `spk_pyr_two` has them; `late`: the same for S's quarter, as `spk_pyr_add` has it. `rim`: that picture's edge
// lines, without that quarter, which `sum` has none of where a component of `wide` is on the half-size grid.
bool Blur::wide_again(HalfSum half, HalfSum& sum, const gpu::BufferRef& rim, const float taps[24], const float late[12],
                      uint32_t full_w, uint32_t full_h, const std::vector<Wide>& wide, std::string& error) {
    bool fine = false;
    for (const Wide& w : wide) fine |= w.level == 1;
    if (fine && sum.quarter.buf) { error = "blur: a sum in two parts has no half-size picture"; return false; }
    HalfSum x = half;
    x.plane.buf = gpu_->alloc(x.plane.bytes(), error);
    const uint32_t m[3] = {half.w, half.h, half.pad};
    if (!x.plane.buf || !gpu_->dispatch_groups("spk_pyr_two",
                                               {gpu::Arg::buf(half.plane.buf), gpu::Arg::inline_bytes(m, 3), gpu::Arg::buf(x.plane.buf),
                                                gpu::Arg::buf(sum.plane.buf), gpu::Arg::inline_bytes(taps, 24), gpu::Arg::buf(rim)},
                                               (x.plane.w + 31) / 32, (x.plane.h + 31) / 32, 32, 16, error)) return false;
    half.plane = Image{};
    if (fine) return wide_sum(std::move(x), full_w, full_h, wide, sum, error, 1, true);
    // None that fine: from its quarter, and nothing is written at half size again (1.1 ms at 45 MP).
    HalfSum q, more;
    q.w = (x.w + 1) / 2; q.h = (x.h + 1) / 2; q.pad = kPad;
    q.plane.w = q.w + 2 * kPad; q.plane.h = q.h + 2 * kPad; q.plane.c = 3;
    q.plane.buf = gpu_->alloc(q.plane.bytes(), error);
    if (!q.plane.buf) return false;
    const uint32_t down[6] = {x.w, x.h, x.pad, q.w, q.h, q.pad}, whole[6] = {0, 0, 0, 0, 0, 0};
    if (!gpu_->dispatch_groups("spk_pyr_down",
                               {gpu::Arg::buf(x.plane.buf), gpu::Arg::inline_bytes(down, 6), gpu::Arg::buf(q.plane.buf)},
                               (q.plane.w + 15) / 16, (q.plane.h + 15) / 16, 16, 16, error)) return false;
    x.plane = Image{};
    if (sum.quarter.buf && !gpu_->dispatch("spk_pyr_add", {gpu::Arg::buf(sum.quarter.buf), gpu::Arg::inline_bytes(late, 12), gpu::Arg::buf(q.plane.buf), gpu::Arg::inline_bytes(down, 6)},
                                           q.plane.pixels(), error)) return false;
    if (!wide_sum(std::move(q), full_w, full_h, wide, more, error, 2)) return false;
    const float one[3] = {1.0f, 1.0f, 1.0f};
    if (sum.quarter.buf && !gpu_->dispatch("spk_pyr_add", {gpu::Arg::buf(sum.quarter.buf), gpu::Arg::inline_bytes(one, 3), gpu::Arg::buf(more.plane.buf), gpu::Arg::inline_bytes(whole, 6)},
                                           more.plane.pixels(), error)) return false;
    sum.quarter = more.plane;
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
