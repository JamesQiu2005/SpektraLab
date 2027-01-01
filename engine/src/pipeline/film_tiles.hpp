// Film tiles share a selection rule, not a device limit. The side fixes the
// shader's shared-memory strides as well as the host dispatch grid (#224).
#pragma once

#include <algorithm>
#include <cstdlib>
#include <cstring>

#include "gpu/gpu.hpp"

namespace spk::film_tiles {

struct Tile { const char* kernel; uint32_t side; };
struct Choices { Tile large, compact, tiny; };

// Keep the same arithmetic below 256 threads too. The general scatter
// blur can round differently, and the grain node can use different draws.
#define SPK_TILES(NAME, T) {{NAME, T}, {NAME "_16", 16}, {NAME "_8", 8}}
inline constexpr Choices scatter[] = {
    SPK_TILES("spk_film_scatter_3p", 24), SPK_TILES("spk_film_scatter_4p", 24),
    SPK_TILES("spk_film_scatter_8p", 24), SPK_TILES("spk_film_scatter_9p", 22),
};
inline constexpr Choices grain[] = {
    SPK_TILES("spk_film_grain_visit_2", 24), SPK_TILES("spk_film_grain_visit_3", 24), SPK_TILES("spk_film_grain_visit_5", 24),
    SPK_TILES("spk_film_grain_visit_2s", 24), SPK_TILES("spk_film_grain_visit_3s", 24), SPK_TILES("spk_film_grain_visit_5s", 24),
};
#undef SPK_TILES

inline Tile choose(gpu::Gpu* gpu, const Choices& options, std::string& error) {
    // Exercise admission on larger devices too. Never raise a real limit.
    const char* cap = std::getenv("SPK_FILM_SMALL_TILES");
    for (auto candidate : {options.large, options.compact, options.tiny}) {
        size_t limit = gpu->max_group_threads(candidate.kernel, error);
        if (!limit) return {};
        if (cap) limit = std::min<size_t>(limit, std::strcmp(cap, "128") == 0 ? 128 : 256);
        if (candidate.side * candidate.side <= limit) return candidate;
    }
    return {};  // The caller has a path through the existing nodes.
}

}  // namespace spk::film_tiles
