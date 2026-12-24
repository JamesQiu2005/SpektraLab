// grain.metal -- film grain and print glare, verbatim from
// `src/spektrafilm/backends/metal/grain.py`.
//
// Grain is the RFC-002 model unchanged: Poisson-thinned particle counts per
// sub-layer, `X ~ Poisson(n / sat * p)`, drawn by an *exact* sampler. Its
// randomness is Philox keyed on (pixel, stream, seed), which is tile-invariant
// -- so a chunked render has no seam in the draws themselves. The *blurs* do
// seam, which is why nothing here tiles (AGENTS.md traps 1 and 9).
#include "spk_common.h"

// A region render's image is a rectangle of the frame: {its width, the frame's width, its left, its top}. The random
// draws are keyed on the *frame's* pixel, so a region's grain is the whole frame's, cut.
inline uint frame_pixel(uint i, device const uint* region) {
    return (i / region[0] + region[3]) * region[1] + (i % region[0] + region[2]);
}

// Fused sub-layer grain: per pixel, 3 channels x 3 sub-layers. ``xa`` is the
// (K, 3) per-channel density axis (negated for positive film, as the
// reference negates both axis and query), ``ylay`` is (K, 9) = [ch*3 + sl].
inline void spk_grain_layers_at(uint i, uint px, device const float* cmy, device const float* xa, device const float* inv, device const float* ylay, device const float* lp, device const uint* streams, device const uint* meta, device float* out) {
    uint K = meta[0], n = meta[1], positive = meta[2], seed = meta[3];
    if (i >= n) return;
    for (uint ch = 0u; ch < 3u; ++ch) {
        float v = cmy[3u * i + ch];
        if (positive != 0u) v = -v;
        // shared search for the three sub-layer columns (fast_interp on a common axis)
        float x0 = xa[ch], xN = xa[(K - 1u) * 3u + ch];
        uint low = 0u; float t = 0.0f; int mode;
        if (v <= x0) mode = 0; else if (v >= xN) mode = 1; else {
            uint idx = search_right(xa, 3u, ch, K, v);
            low = idx - 1u; t = (v - xa[low * 3u + ch]) * inv[low * 3u + ch]; mode = 2;
        }
        float acc = 0.0f;
        for (uint sl = 0u; sl < 3u; ++sl) {
            uint col = ch * 3u + sl;
            float d;
            if (mode == 0) d = ylay[col];
            else if (mode == 1) d = ylay[(K - 1u) * 9u + col];
            else { float y0 = ylay[low * 9u + col], y1 = ylay[(low + 1u) * 9u + col]; d = y0 + t * (y1 - y0); }
            d += lp[4u * col];                       // density_min_layers[sl, ch]
            Rng rng(px, streams[col], seed);
            acc += layer_draw(rng, d, lp[4u * col + 1u], lp[4u * col + 2u], lp[4u * col + 3u]);
        }
        out[3u * i + ch] = acc;
    }
}
kernel void spk_grain_layers(device const float* cmy [[buffer(0)]],
                             device const float* xa [[buffer(1)]],
                             device const float* inv [[buffer(2)]],
                             device const float* ylay [[buffer(3)]],
                             device const float* lp [[buffer(4)]],
                             device const uint* streams [[buffer(5)]],
                             device const uint* meta [[buffer(6)]],
                             device float* out [[buffer(7)]],
                             uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    spk_grain_layers_at(i, i, cmy, xa, inv, ylay, lp, streams, meta, out);
}

// The same on a region of a frame (`frame_pixel`): the draw is the frame's own at that pixel.
kernel void spk_grain_layers_region(device const float* cmy [[buffer(0)]],
                             device const float* xa [[buffer(1)]],
                             device const float* inv [[buffer(2)]],
                             device const float* ylay [[buffer(3)]],
                             device const float* lp [[buffer(4)]],
                             device const uint* streams [[buffer(5)]],
                             device const uint* meta [[buffer(6)]],
                             device float* out [[buffer(7)]],
                             device const uint* region [[buffer(8)]],
                             uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    spk_grain_layers_at(i, frame_pixel(i, region), cmy, xa, inv, ylay, lp, streams, meta, out);
}

// Simple (non-sub-layer) grain: n_sub draws per channel on the density itself.
inline void spk_grain_simple_at(uint i, uint px, device const float* cmy, device const float* lp, device const uint* streams, device const uint* meta, device float* out) {
    uint n = meta[0], nsub = meta[1], seed = meta[2];
    if (i >= n) return;
    for (uint ch = 0u; ch < 3u; ++ch) {
        float d = cmy[3u * i + ch] + lp[4u * ch];     // += density_min
        float acc = 0.0f;
        for (uint sl = 0u; sl < nsub; ++sl) {
            Rng rng(px, streams[ch] + sl * 10u, seed);
            acc += layer_draw(rng, d, lp[4u * ch + 1u], lp[4u * ch + 2u], lp[4u * ch + 3u]);
        }
        out[3u * i + ch] = acc;
    }
}
kernel void spk_grain_simple(device const float* cmy [[buffer(0)]],
                             device const float* lp [[buffer(1)]],
                             device const uint* streams [[buffer(2)]],
                             device const uint* meta [[buffer(3)]],
                             device float* out [[buffer(4)]],
                             uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    spk_grain_simple_at(i, i, cmy, lp, streams, meta, out);
}

// The same on a region of a frame (`frame_pixel`): the draw is the frame's own at that pixel.
kernel void spk_grain_simple_region(device const float* cmy [[buffer(0)]],
                             device const float* lp [[buffer(1)]],
                             device const uint* streams [[buffer(2)]],
                             device const uint* meta [[buffer(3)]],
                             device float* out [[buffer(4)]],
                             device const uint* region [[buffer(5)]],
                             uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    spk_grain_simple_at(i, frame_pixel(i, region), cmy, lp, streams, meta, out);
}

// Lognormal field with linear-space mean m and std s
// (fast_lognormal_from_mean_std). Carries grain's micro-structure clumping and
// the print's veiling glare.
inline void spk_lognormal_field_at(uint i, uint px, device const float* p, device const uint* meta, device float* out) {
    uint n = meta[0], seed = meta[1], stream0 = meta[2], per_channel = meta[3];
    if (i >= n) return;
    float m = p[0], s = p[1];
    float sig = sqrt(log(1.0f + (s * s) / (m * m)));
    float mu = log(m) - 0.5f * sig * sig;
    if (per_channel != 0u) {
        for (uint ch = 0u; ch < 3u; ++ch) { Rng rng(px, stream0 + ch, seed); out[3u * i + ch] = exp(mu + sig * rng.normal()); }
    } else {
        Rng rng(px, stream0, seed);
        float v = exp(mu + sig * rng.normal());
        out[3u * i] = v; out[3u * i + 1u] = v; out[3u * i + 2u] = v;
    }
}
kernel void spk_lognormal_field(device const float* p [[buffer(0)]],
                             device const uint* meta [[buffer(1)]],
                             device float* out [[buffer(2)]],
                             uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    spk_lognormal_field_at(i, i, p, meta, out);
}

// The same on a region of a frame (`frame_pixel`): the draw is the frame's own at that pixel.
kernel void spk_lognormal_field_region(device const float* p [[buffer(0)]],
                             device const uint* meta [[buffer(1)]],
                             device float* out [[buffer(2)]],
                             device const uint* region [[buffer(3)]],
                             uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    spk_lognormal_field_at(i, frame_pixel(i, region), p, meta, out);
}

// One sub-layer's contribution, for all three channels.
//
// The fused `spk_grain_layers` above accumulates the three sub-layers inside
// the kernel, which is what makes grain one dispatch at the shipped defaults.
// It cannot do that when the *dye-cloud* blur is active, because the reference
// blurs each sub-layer's draw before accumulating it
// (`grain.layer_particle_model`, `blur_particle` branch) -- so this emits one
// sub-layer, the host blurs it with that sub-layer's per-channel sigma, and
// the host accumulates.
//
// When it fires: `sigma_particle = blur_dye_clouds_um * sqrt(dmax / n)` above
// 0.4 px. At 35 mm and 45 MP it is 0.29 px and this never runs -- but
// `camera.film_format_mm` goes down to 4 mm on the wire (3 mm since 2026-11-11), and at 4 mm it is
// 0.51 px. Which is exactly why the branch is here rather than an error: an
// unreachable-looking path that the wire can in fact reach.
inline void spk_grain_layer_one_at(uint i, uint px, device const float* cmy, device const float* xa, device const float* inv, device const float* ylay, device const float* lp, device const uint* streams, device const uint* meta, device float* out) {
    uint K = meta[0], n = meta[1], positive = meta[2], seed = meta[3], sl = meta[4];
    if (i >= n) return;
    for (uint ch = 0u; ch < 3u; ++ch) {
        float v = cmy[3u * i + ch];
        if (positive != 0u) v = -v;
        float x0 = xa[ch], xN = xa[(K - 1u) * 3u + ch];
        uint low = 0u; float t = 0.0f; int mode;
        if (v <= x0) mode = 0; else if (v >= xN) mode = 1; else {
            uint idx = search_right(xa, 3u, ch, K, v);
            low = idx - 1u; t = (v - xa[low * 3u + ch]) * inv[low * 3u + ch]; mode = 2;
        }
        uint col = ch * 3u + sl;
        float d;
        if (mode == 0) d = ylay[col];
        else if (mode == 1) d = ylay[(K - 1u) * 9u + col];
        else { float y0 = ylay[low * 9u + col], y1 = ylay[(low + 1u) * 9u + col]; d = y0 + t * (y1 - y0); }
        d += lp[4u * col];
        Rng rng(px, streams[col], seed);
        out[3u * i + ch] = layer_draw(rng, d, lp[4u * col + 1u], lp[4u * col + 2u], lp[4u * col + 3u]);
    }
}
kernel void spk_grain_layer_one(device const float* cmy [[buffer(0)]],
                             device const float* xa [[buffer(1)]],
                             device const float* inv [[buffer(2)]],
                             device const float* ylay [[buffer(3)]],
                             device const float* lp [[buffer(4)]],
                             device const uint* streams [[buffer(5)]],
                             device const uint* meta [[buffer(6)]],
                             device float* out [[buffer(7)]],
                             uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    spk_grain_layer_one_at(i, i, cmy, xa, inv, ylay, lp, streams, meta, out);
}

// The same on a region of a frame (`frame_pixel`): the draw is the frame's own at that pixel.
kernel void spk_grain_layer_one_region(device const float* cmy [[buffer(0)]],
                             device const float* xa [[buffer(1)]],
                             device const float* inv [[buffer(2)]],
                             device const float* ylay [[buffer(3)]],
                             device const float* lp [[buffer(4)]],
                             device const uint* streams [[buffer(5)]],
                             device const uint* meta [[buffer(6)]],
                             device float* out [[buffer(7)]],
                             device const uint* region [[buffer(8)]],
                             uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    spk_grain_layer_one_at(i, frame_pixel(i, region), cmy, xa, inv, ylay, lp, streams, meta, out);
}
