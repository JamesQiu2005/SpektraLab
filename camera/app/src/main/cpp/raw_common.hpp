// SPDX-License-Identifier: GPL-3.0-or-later
// What the single-frame RAW path (raw_develop.cpp) and the burst path (raw_burst.cpp) share.
#pragma once
#include <algorithm>
#include <cmath>
#include <limits>
#include <thread>
#include <vector>

namespace rawcommon {

// Camera2's CFA arrangements: which colour sits at (x & 1, y & 1). 0 R, 1 G, 2 B.
inline int cfa_colour(int cfa, int x, int y) {
    static const int kLayout[4][4] = {  // [cfa][(y&1)*2 + (x&1)]
        {0, 1, 1, 2},   // RGGB
        {1, 0, 2, 1},   // GRBG
        {1, 2, 0, 1},   // GBRG
        {2, 1, 1, 0},   // BGGR
    };
    return kLayout[cfa & 3][(y & 1) * 2 + (x & 1)];
}

// Marks a saturated site in the mosaic (signals can be a little below 0: noise around black).
constexpr float kSaturated = std::numeric_limits<float>::infinity();

// XYZ D50 -> linear ProPhoto RGB (D50).
constexpr float kXyzToProPhoto[9] = {1.3459433f, -0.2556075f, -0.0511118f, -0.5445989f, 1.5081673f, 0.0205351f,
                                     0.0f, 0.0f, 1.2118128f};

// Rows [0, h) shared among the phone's cores.
template <class F>
void rows_in_parallel(int h, F f) {
    const int n = std::clamp(int(std::thread::hardware_concurrency()), 1, 8);
    std::vector<std::thread> t;
    for (int i = 1; i < n; ++i) t.emplace_back([=] { f(h * i / n, h * (i + 1) / n); });
    f(0, h / n);
    for (auto& x : t) x.join();
}

}  // namespace rawcommon
