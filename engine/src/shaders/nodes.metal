// nodes.metal -- the pointwise and per-node kernels.
//
// Every body below is transferred verbatim from
// `src/spektrafilm/backends/metal/kernels.py`, where it was held to float32
// storage epsilon against the numba reference. The only change is the
// signature: `mx.fast.metal_kernel` wrapped each body in one at run time from
// `input_names` / `output_names`, and here it is written out so the kernels
// compile with the app instead (RFC-014 §2.3 -- a broken kernel becomes a
// build failure rather than a first-render failure).
//
// `thread_position_in_grid` is declared `uint3` on purpose: it is what the
// bodies say, and keeping the name and the type means the body is a copy
// rather than a transcription.
#include "spk_common.h"

// ``log10(fmax(x * c, 0) + 1e-10)`` -- the guard every log node uses;
// ``c`` may be per channel.
kernel void spk_log10_guarded(device const float* x [[buffer(0)]],
                              device const float* k [[buffer(1)]],
                              device const uint* n [[buffer(2)]],
                              device float* out [[buffer(3)]],
                              uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    if (i >= n[0]) return;
    float v = max(x[i] * k[i % 3u], 0.0f) + 1e-10f;
    out[i] = log10(v);
}

// ``boost_highlights`` with the image-global max reduced on device; the host
// solves for the four constants and passes them in.
kernel void spk_boost(device const float* x [[buffer(0)]],
                      device const float* p [[buffer(1)]],
                      device const uint* n [[buffer(2)]],
                      device float* out [[buffer(3)]],
                      uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    if (i >= n[0]) return;
    float xv = x[i];
    float raw_x0 = p[0], inv_max_raw = p[1], a = p[2], boost_scale = p[3];
    if (xv <= raw_x0) { out[i] = xv; return; }
    float dx = (xv - raw_x0) * inv_max_raw;
    out[i] = xv + boost_scale * (exp(a * dx) - a * dx - 1.0f);
}

// `node_headroom`: the exposure with its clipped highlights given back the
// headroom a digital frame cut off. Per pixel, from its
// brightest channel m (so a red tube clipped in red alone counts), the product
// of two smoothsteps in stops -- near the frame's maximum (the clip), and over
// a floor above mid-grey (a highlight at all) -- and the pixel scaled by
// 2^(headroom * s), all three channels alike so the light keeps its colour.
// Monotonic in m. p = {1/clip, clip_from, clip_inv_span, headroom,
//                      1/mid-grey, floor_from, floor_inv_span}.
static inline float spk_smoothstep01(float t) {
    t = clamp(t, 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
}

kernel void spk_highlight_headroom(device const float* x [[buffer(0)]],
                                device const float* p [[buffer(1)]],
                                device const uint* n [[buffer(2)]],
                                device float* out [[buffer(3)]],
                                uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    if (i >= n[0]) return;
    float3 v = float3(x[3 * i], x[3 * i + 1], x[3 * i + 2]);
    float m = max(v.x, max(v.y, v.z));
    float g = 1.0f;
    if (m > 0.0f) {
        float lm = log2(m);
        float near_clip = spk_smoothstep01((lm + log2(p[0]) - p[1]) * p[2]);
        float over_floor = spk_smoothstep01((lm + log2(p[4]) - p[5]) * p[6]);
        g = exp2(p[3] * near_clip * over_floor);
    }
    out[3 * i] = v.x * g;
    out[3 * i + 1] = v.y * g;
    out[3 * i + 2] = v.z * g;
}

// Per-channel 1-D linear LUT with ``fast_interp`` semantics.
kernel void spk_curves(device const float* x [[buffer(0)]],
                       device const float* xa [[buffer(1)]],
                       device const float* inv [[buffer(2)]],
                       device const float* y [[buffer(3)]],
                       device const uint* meta [[buffer(4)]],
                       device float* out [[buffer(5)]],
                       uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    uint K = meta[0], n = meta[1];
    if (i >= n) return;
    for (uint c = 0u; c < 3u; ++c) out[3u * i + c] = interp_channel(xa, inv, y, K, c, x[3u * i + c]);
}

// `spk_log10_guarded` and the film's `spk_curves`, as one kernel with both of their outputs: the
// log exposure (read again by the couplers) and the developed density. The curve reads the log
// as the float32 the plane holds, so neither value differs from the two-pass form.
// meta: {curve knots, pixels}.
kernel void spk_log_curves(device const float* x [[buffer(0)]],
                           device const float* k [[buffer(1)]],
                           device const float* xa [[buffer(2)]],
                           device const float* inv [[buffer(3)]],
                           device const float* y [[buffer(4)]],
                           device const uint* meta [[buffer(5)]],
                           device float* out_log [[buffer(6)]],
                           device float* out_cmy [[buffer(7)]],
                           uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    uint K = meta[0], n = meta[1];
    if (i >= n) return;
    for (uint c = 0u; c < 3u; ++c) {
        float v = max(x[3u * i + c] * k[c], 0.0f) + 1e-10f;
        float l = log10(v);
        out_log[3u * i + c] = l;
        out_cmy[3u * i + c] = interp_channel(xa, inv, y, K, c, l);
    }
}

// ``x @ M`` for an (H, W, 3) image and a 3x3 matrix, in one pass.
kernel void spk_matmul3(device const float* x [[buffer(0)]],
                        device const float* m [[buffer(1)]],
                        device const uint* n [[buffer(2)]],
                        device float* out [[buffer(3)]],
                        uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    if (i >= n[0]) return;
    float a = x[3u * i], b = x[3u * i + 1u], c = x[3u * i + 2u];
    // row-vector convention: out = x @ M
    out[3u * i]      = a * m[0] + b * m[3] + c * m[6];
    out[3u * i + 1u] = a * m[1] + b * m[4] + c * m[7];
    out[3u * i + 2u] = a * m[2] + b * m[5] + c * m[8];
}

// Hanatos 2025 spectral upsampling, front half: RGB -> (tc, b).
kernel void spk_tc_b(device const float* rgb [[buffer(0)]],
                     device const float* m [[buffer(1)]],
                     device const uint* n [[buffer(2)]],
                     device float* tc [[buffer(3)]],
                     device float* bout [[buffer(4)]],
                     uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    if (i >= n[0]) return;
    float r = rgb[3u * i], g = rgb[3u * i + 1u], bl = rgb[3u * i + 2u];
    float X = m[0] * r + m[1] * g + m[2] * bl;
    float Y = m[3] * r + m[4] * g + m[5] * bl;
    float Z = m[6] * r + m[7] * g + m[8] * bl;
    float b = X + Y + Z;
    float denom = b > 1e-10f ? b : 1e-10f;
    float x = X / denom, y = Y / denom;
    float omx = 1.0f - x;
    float ty = y / (omx > 1e-10f ? omx : 1e-10f);
    float tx = omx * omx;
    tc[2u * i] = clamp(tx, 0.0f, 1.0f);
    tc[2u * i + 1u] = clamp(ty, 0.0f, 1.0f);
    bout[i] = isnan(b) ? 0.0f : b;
}

// Back half: bicubic sample of the tc_lut, scaled back by b.
kernel void spk_lut2d_cubic(device const float* tc [[buffer(0)]],
                            device const float* b [[buffer(1)]],
                            device const float* lut [[buffer(2)]],
                            device const uint* meta [[buffer(3)]],
                            device float* out [[buffer(4)]],
                            uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    uint L = meta[0], n = meta[1];
    if (i >= n) return;
    float scale = (float)(L - 1u);
    float x = tc[2u * i] * scale, y = tc[2u * i + 1u] * scale;
    int xb, yb; float xf, yf;
    base_frac(x, (int)L, xb, xf);
    base_frac(y, (int)L, yb, yf);
    float wx[4] = { mitchell(xf + 1.0f), mitchell(xf), mitchell(xf - 1.0f), mitchell(xf - 2.0f) };
    float wy[4] = { mitchell(yf + 1.0f), mitchell(yf), mitchell(yf - 1.0f), mitchell(yf - 2.0f) };
    float3 acc = float3(0.0f); float wsum = 0.0f;
    for (int a = 0; a < 4; ++a) {
        int xi = safe_index(xb - 1 + a, (int)L);
        for (int bb = 0; bb < 4; ++bb) {
            int yj = safe_index(yb - 1 + bb, (int)L);
            float wgt = wx[a] * wy[bb];
            wsum += wgt;
            uint o = 3u * ((uint)xi * L + (uint)yj);
            acc += wgt * float3(lut[o], lut[o + 1u], lut[o + 2u]);
        }
    }
    if (wsum != 0.0f) acc /= wsum;
    float bv = b[i];
    out[3u * i] = acc.x * bv; out[3u * i + 1u] = acc.y * bv; out[3u * i + 2u] = acc.z * bv;
}

// `spk_tc_b`, `spk_lut2d_cubic` and the exposure's `spk_affine3`, as one kernel. The three were
// consecutive passes over the frame with nothing between them: (tc, b) was written to two planes
// and read straight back, and the reconstruction was written and read back to be multiplied by
// one number. Each value here is formed by the same expressions in the same order, narrowed to
// float32 where a plane used to hold it, so the result is theirs bit for bit.
// st: the exposure's gain (3) then its offset (3). meta: {lut side, pixels}.
kernel void spk_upsample_expose(device const float* rgb [[buffer(0)]],
                                device const float* m [[buffer(1)]],
                                device const float* lut [[buffer(2)]],
                                device const float* st [[buffer(3)]],
                                device const uint* meta [[buffer(4)]],
                                device float* out [[buffer(5)]],
                                uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    uint L = meta[0], n = meta[1];
    if (i >= n) return;
    // spk_tc_b
    float r = rgb[3u * i], g = rgb[3u * i + 1u], bl = rgb[3u * i + 2u];
    float X = m[0] * r + m[1] * g + m[2] * bl;
    float Y = m[3] * r + m[4] * g + m[5] * bl;
    float Z = m[6] * r + m[7] * g + m[8] * bl;
    float b = X + Y + Z;
    float denom = b > 1e-10f ? b : 1e-10f;
    float cx = X / denom, cy = Y / denom;
    float omx = 1.0f - cx;
    float ty = cy / (omx > 1e-10f ? omx : 1e-10f);
    float tx = omx * omx;
    float tc0 = clamp(tx, 0.0f, 1.0f);
    float tc1 = clamp(ty, 0.0f, 1.0f);
    float bv = isnan(b) ? 0.0f : b;
    // spk_lut2d_cubic
    float scale = (float)(L - 1u);
    float x = tc0 * scale, y = tc1 * scale;
    int xb, yb; float xf, yf;
    base_frac(x, (int)L, xb, xf);
    base_frac(y, (int)L, yb, yf);
    float wx[4] = { mitchell(xf + 1.0f), mitchell(xf), mitchell(xf - 1.0f), mitchell(xf - 2.0f) };
    float wy[4] = { mitchell(yf + 1.0f), mitchell(yf), mitchell(yf - 1.0f), mitchell(yf - 2.0f) };
    float3 acc = float3(0.0f); float wsum = 0.0f;
    for (int a = 0; a < 4; ++a) {
        int xi = safe_index(xb - 1 + a, (int)L);
        for (int bb = 0; bb < 4; ++bb) {
            int yj = safe_index(yb - 1 + bb, (int)L);
            float wgt = wx[a] * wy[bb];
            wsum += wgt;
            uint o = 3u * ((uint)xi * L + (uint)yj);
            acc += wgt * float3(lut[o], lut[o + 1u], lut[o + 2u]);
        }
    }
    if (wsum != 0.0f) acc /= wsum;
    float u0 = acc.x * bv, u1 = acc.y * bv, u2 = acc.z * bv;
    // spk_affine3
    out[3u * i] = u0 * st[0] + st[3];
    out[3u * i + 1u] = u1 * st[1] + st[4];
    out[3u * i + 2u] = u2 * st[2] + st[5];
}

// The DIR-coupler correction field, before its spatial diffusion.
kernel void spk_couplers_correction(device const float* cmy [[buffer(0)]],
                                    device const float* m [[buffer(1)]],
                                    device const float* dmax [[buffer(2)]],
                                    device const uint* pos [[buffer(3)]],
                                    device const float* shift [[buffer(4)]],
                                    device const uint* n [[buffer(5)]],
                                    device float* out [[buffer(6)]],
                                    uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    if (i >= n[0]) return;
    float c0 = cmy[3u * i], c1 = cmy[3u * i + 1u], c2 = cmy[3u * i + 2u];
    if (pos[0] != 0u) { c0 = dmax[0] - c0; c1 = dmax[1] - c1; c2 = dmax[2] - c2; }
    float sh = shift[0];
    c0 += sh * c0 * c0; c1 += sh * c1 * c1; c2 += sh * c2 * c2;
    out[3u * i]      = c0 * m[0] + c1 * m[3] + c2 * m[6];
    out[3u * i + 1u] = c0 * m[1] + c1 * m[4] + c2 * m[7];
    out[3u * i + 2u] = c0 * m[2] + c1 * m[5] + c2 * m[8];
}

// The fused spectral integral. 3-in / 3-out, so the wavelength axis never
// needs to exist in memory -- it lives in registers.
kernel void spk_spectral_epilogue(device const float* cmy [[buffer(0)]],
                                  device const float* chd [[buffer(1)]],
                                  device const float* base [[buffer(2)]],
                                  device const float* ixs [[buffer(3)]],
                                  device const float* ep [[buffer(4)]],
                                  device const uint* meta [[buffer(5)]],
                                  device float* out [[buffer(6)]],
                                  uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    uint n = meta[0], nl = meta[1], mode = meta[2];
    if (i >= n) return;
    float c0 = cmy[3u * i], c1 = cmy[3u * i + 1u], c2 = cmy[3u * i + 2u];
    float a0 = 0.0f, a1 = 0.0f, a2 = 0.0f;
    for (uint l = 0u; l < nl; ++l) {
        float d = c0 * chd[3u * l] + c1 * chd[3u * l + 1u] + c2 * chd[3u * l + 2u] + base[l];
        float t = exp2(-d * 3.321928094887362f);
        a0 += t * ixs[3u * l]; a1 += t * ixs[3u * l + 1u]; a2 += t * ixs[3u * l + 2u];
    }
    // epilogue: v = a * gain + offset; mode 0 -> log10(max(v,0)+1e-10); mode 1 -> max(v,0)+1e-10
    float v0 = max(a0 * ep[0] + ep[3], 0.0f) + 1e-10f;
    float v1 = max(a1 * ep[1] + ep[4], 0.0f) + 1e-10f;
    float v2 = max(a2 * ep[2] + ep[5], 0.0f) + 1e-10f;
    if (mode == 0u) { v0 = log10(v0); v1 = log10(v1); v2 = log10(v2); }
    out[3u * i] = v0; out[3u * i + 1u] = v1; out[3u * i + 2u] = v2;
}

// `scan_hdr` (2026-11-06): each layer's density read
// back from the develop's squeezed range -- below its knee's density dk the
// layer is expanded about dk by s, so the clear base goes below zero by the
// layer's lift (a gain on that dye's band, then integrated by
// `spk_spectral_epilogue` as ever). At and above dk the density is copied as it
// is, so a pixel below every knee scans to the same bits as today's.
// hdr = {dk0, s0, dk1, s1, dk2, s2}; n[0] is the pixel count.
kernel void spk_scan_hdr_expand(device const float* cmy [[buffer(0)]],
                                device const float* hdr [[buffer(1)]],
                                device const uint* n [[buffer(2)]],
                                device float* out [[buffer(3)]],
                                uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    if (i >= n[0]) return;
    for (uint c = 0u; c < 3u; ++c) {
        float v = cmy[3u * i + c], dk = hdr[2u * c];
        out[3u * i + c] = v < dk ? dk - (dk - v) * hdr[2u * c + 1u] : v;
    }
}

kernel void spk_print_exposure(device const float* x [[buffer(0)]],
                               device const float* k [[buffer(1)]],
                               device const uint* n [[buffer(2)]],
                               device float* out [[buffer(3)]],
                               device const float* paper_gain [[buffer(4)]],
                               uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    if (i >= n[0]) return;
    const float gain = n[1] ? paper_gain[i / 3u] : 1.0f;
    float raw = exp2(x[i] * 3.321928094887362f) * (k[i % 3u] * gain);
    out[i] = log10(max(raw, 0.0f) + 1e-10f);
}

// Signed power, `colour.algebra.spow`: |v|**p with v's sign kept, so a
// negative code value does not become NaN. The transfer functions below use it
// wherever the reference does and nowhere else -- ProPhoto's and Adobe's
// curves are bare `**` in colour, and matching that includes matching where
// they produce NaN.
inline float spow(float v, float p) {
    float s = v < 0.0f ? -1.0f : (v > 0.0f ? 1.0f : 0.0f);
    return s * pow(fabs(v), p);
}

// The transfer functions, as one kernel over a mode. Mode order matches
// `core/colour.cpp`'s `Cctf` enum: 0 sRGB (and Display P3), 1 ProPhoto RGB,
// 2 Adobe RGB (1998), 3 BT.709/BT.2020, 4 identity (the ACES spaces).
//
// The breakpoints are the reference's exact ones, not the spec's printed
// roundings: the sRGB decode turns at the *encoded* value of 0.0031308
// (0.040449936), and the BT inverse at the encoded value of beta rather than
// 4.5*beta. At exactly 0.04045 the two choices take different branches.
inline float cctf_decode_mode(float v, uint mode) {
    switch (mode) {
        case 0u: return (0.040449936f >= v) ? v / 12.92f : spow((v + 0.055f) / 1.055f, 2.4f);
        case 1u: return (v < 16.0f * (1.0f / 512.0f)) ? v / 16.0f : pow(v, 1.8f);
        case 2u: return pow(v, 563.0f / 256.0f);
        case 3u: {
            const float alpha = 1.099f, beta = 0.018f;
            const float bp = alpha * pow(beta, 0.45f) - (alpha - 1.0f);
            return (bp > v) ? v / 4.5f : spow((v + (alpha - 1.0f)) / alpha, 1.0f / 0.45f);
        }
        default: return v;
    }
}

inline float cctf_encode_mode(float v, uint mode) {
    switch (mode) {
        // Transferred verbatim from `spk_srgb_oetf` in
        // backends/metal/kernels.py -- the one expression on the hot path, so
        // it lives inside the switch rather than in a second kernel that could
        // drift from this one.
        case 0u: return (v <= 0.0031308f) ? 12.92f * v : 1.055f * spow(v, 1.0f / 2.4f) - 0.055f;
        case 1u: return (v < 1.0f / 512.0f) ? v * 16.0f : pow(v, 1.0f / 1.8f);
        case 2u: return pow(v, 256.0f / 563.0f);
        case 3u: {
            const float alpha = 1.099f, beta = 0.018f;
            return (beta > v) ? v * 4.5f : alpha * spow(v, 0.45f) - (alpha - 1.0f);
        }
        default: return v;
    }
}

// The input transfer function, applied once at the door (`decode_input`).
//
// It is at the door and not inside `upsample` for a measured reason: a linear
// auto-exposure gain multiplied into gamma-encoded data is not the same as
// gain-then-decode -- for ProPhoto's 1.8 the effective gain is g**1.8, which
// silently mis-exposed every encoded input.
kernel void spk_cctf_decode(device const float* x [[buffer(0)]],
                            device const uint* meta [[buffer(1)]],
                            device float* out [[buffer(2)]],
                            uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    if (i >= meta[0]) return;
    out[i] = cctf_decode_mode(x[i], meta[1]);
}

// The output transfer function. The matrix is `RGB_to_RGB(x, cs, cs)`'s
// near-identity, recovered on the identity at setup: it is *not* the identity,
// and replacing it with one changes output by 3.8e-4 (AGENTS.md trap 7).
kernel void spk_cctf_encode_matrix(device const float* x [[buffer(0)]],
                                   device const float* m [[buffer(1)]],
                                   device const uint* meta [[buffer(2)]],
                                   device float* out [[buffer(3)]],
                                   uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    if (i >= meta[0]) return;
    uint mode = meta[1];
    float a = x[3u * i], b = x[3u * i + 1u], c = x[3u * i + 2u];
    float v[3] = { a * m[0] + b * m[3] + c * m[6], a * m[1] + b * m[4] + c * m[7], a * m[2] + b * m[5] + c * m[8] };
    for (uint k = 0u; k < 3u; ++k) out[3u * i + k] = cctf_encode_mode(v[k], mode);
}

// `spk_cctf_encode_matrix` and `spk_to_rgba16`, as one kernel: the encoded float frame was
// written only to be read once and quantised. The encode is the kernel above's, the quantisation
// is `spk_to_rgba16`'s expression on the float32 it would have read.
// meta: {pixels, width, row stride in pixels, cctf mode}.
kernel void spk_cctf_to_rgba16(device const float* x [[buffer(0)]],
                               device const float* m [[buffer(1)]],
                               device const uint* meta [[buffer(2)]],
                               device ushort* out [[buffer(3)]],
                               uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    uint n = meta[0], width = meta[1], stride = meta[2], mode = meta[3];
    if (i >= n) return;
    float a = x[3u * i], b = x[3u * i + 1u], c = x[3u * i + 2u];
    float v[3] = { a * m[0] + b * m[3] + c * m[6], a * m[1] + b * m[4] + c * m[7], a * m[2] + b * m[5] + c * m[8] };
    uint row = i / width, col = i % width;
    uint dst = row * stride + col;
    for (uint k = 0u; k < 3u; ++k) {
        float e = cctf_encode_mode(v[k], mode);
        float q = clamp(e, 0.0f, 1.0f);
        out[4u * dst + k] = (ushort)(q * 65535.0f + 0.5f);
    }
    out[4u * dst + 3u] = 65535;
}

// preprocess.geometry -- a transliteration of utils/geometry.py, with the
// pixel coordinates carried as double-floats so an 8k frame's mapping is not
// off by half a pixel.
kernel void spk_geometry_resample_df(device const float* img [[buffer(0)]],
                                     device const float* g [[buffer(1)]],
                                     device const uint* meta [[buffer(2)]],
                                     device float* out [[buffer(3)]],
                                     uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    uint SH = meta[0], SW = meta[1], OH = meta[2], OW = meta[3], turns = meta[4], flips = meta[5];
    if (i >= OH * OW) return;
    uint oy = i / OW, ox = i % OW;
    df fx, fy;
    spk_geometry_source_px(ox, oy, g, OH, OW, turns, flips, fx, fy);
    float w1 = (float)SW - 1.0f, h1 = (float)SH - 1.0f;
    // clamp to edge, then split into an integer base and an exact fraction
    float x0f, y0f, tx, ty;
    if (fx.hi <= 0.0f) { x0f = 0.0f; tx = 0.0f; }
    else if (fx.hi >= w1) { x0f = w1; tx = 0.0f; }
    else { x0f = floor(fx.hi); tx = (fx.hi - x0f) + fx.lo; if (tx < 0.0f) { tx = 0.0f; } if (tx > 1.0f) { tx = 1.0f; } }
    if (fy.hi <= 0.0f) { y0f = 0.0f; ty = 0.0f; }
    else if (fy.hi >= h1) { y0f = h1; ty = 0.0f; }
    else { y0f = floor(fy.hi); ty = (fy.hi - y0f) + fy.lo; if (ty < 0.0f) { ty = 0.0f; } if (ty > 1.0f) { ty = 1.0f; } }
    uint x0 = (uint)x0f, y0 = (uint)y0f;
    uint x1 = min(x0 + 1u, SW - 1u), y1 = min(y0 + 1u, SH - 1u);
    for (uint c = 0u; c < 3u; ++c) {
        float a = img[3u * (y0 * SW + x0) + c], b = img[3u * (y0 * SW + x1) + c];
        float d = img[3u * (y1 * SW + x0) + c], e = img[3u * (y1 * SW + x1) + c];
        float top = a * (1.0f - tx) + b * tx;
        float bot = d * (1.0f - tx) + e * tx;
        out[3u * i + c] = top * (1.0f - ty) + bot * ty;
    }
}

// `ColorReferenceService.black_white_xyz_correction`.
//
// A clipped linear stretch derived from the *Y* channel, applied to all three
// -- so it moves luminance and leaves chromaticity alone. `p` is (m, q) from
// the correction line the host solved from the medium's own black and white.
kernel void spk_bw_correct(device const float* xyz [[buffer(0)]],
                           device const float* p [[buffer(1)]],
                           device const uint* n [[buffer(2)]],
                           device float* out [[buffer(3)]],
                           uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    if (i >= n[0]) return;
    float y = xyz[3u * i + 1u];
    float corrected = clamp(p[0] * y + p[1], 0.0f, 1.0f);
    float scale = corrected / (y + 1e-10f);
    for (uint c = 0u; c < 3u; ++c) out[3u * i + c] = xyz[3u * i + c] * scale;
}

// Extended Dynamic Range master. `p` is the output-space luminance row,
// uniform log2-Y LUT domain, exact-identity toe/shoulder joins, and LUT count.
// The profile's LUT maps the normal print's linear Y to the calibrated EDR Y.
// RGB channels scale together, retaining chromaticity until the gamut stage.
kernel void spk_edr(device const float* rgb [[buffer(0)]],
                    device const float* p [[buffer(1)]],
                    device const float* lut [[buffer(2)]],
                    device const uint* n [[buffer(3)]],
                    device float* out [[buffer(4)]],
                    uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    if (i >= n[0]) return;
    float r = rgb[3u * i], g = rgb[3u * i + 1u], b = rgb[3u * i + 2u];
    float y = max(p[0] * r + p[1] * g + p[2] * b, 0.0f);
    float toe = p[5], shoulder = p[6];
    float mapped = y;
    if (y > 0.0f && (y < toe || y > shoulder)) {
        uint count = max(uint(p[7]), 2u);
        float u = clamp((log2(y) - p[3]) * p[4], 0.0f, 1.0f) * float(count - 1u);
        uint i0 = min(uint(floor(u)), count - 2u);
        float t = u - float(i0);
        mapped = exp2(mix(lut[i0], lut[i0 + 1u], t));
    }
    float scale = mapped / (y + 1e-10f);
    out[3u * i] = r * scale;
    out[3u * i + 1u] = g * scale;
    out[3u * i + 2u] = b * scale;
}

// RFC-028's Digital Intermediate, the last of its three passes. In: the
// positive as log10 per film channel. p: [0..8] film RGB -> working RGB (x @ M),
// [9..11] the live log10 offsets, [12..20] working RGB -> Oklab LMS and
// [21..29] back (M @ v), [30] compensation on, [31] hue rotation (deg),
// [32] chroma scale, [33..36] hue centre, half width, chroma lo/hi,
// [37..39] Cineon white, codes per decade, max code, [40] the positive of
// clear base (subtracted: the base is black), [41] Cineon's black offset.
kernel void spk_di_encode(device const float* y [[buffer(0)]],
                          device const float* p [[buffer(1)]],
                          device const uint* n [[buffer(2)]],
                          device float* out [[buffer(3)]],
                          uint3 thread_position_in_grid [[thread_position_in_grid]]) {
    uint i = thread_position_in_grid.x;
    if (i >= n[0]) return;
    float3 pos = float3(pow(10.0f, y[3u * i] + p[9]),
                        pow(10.0f, y[3u * i + 1u] + p[10]),
                        pow(10.0f, y[3u * i + 2u] + p[11]));
    // The base is black: the same floor on every channel, scaled with the
    // live gain so brightness and the filters never lift it.
    pos -= float3(p[40]) * float3(pow(10.0f, p[9]), pow(10.0f, p[10]), pow(10.0f, p[11]));
    float3 lin = float3(pos.x * p[0] + pos.y * p[3] + pos.z * p[6],
                        pos.x * p[1] + pos.y * p[4] + pos.z * p[7],
                        pos.x * p[2] + pos.y * p[5] + pos.z * p[8]);
    if (p[30] != 0.0f) {
        // Oklab (Ottosson 2020); the window sits on the output hue and fades
        // out below a chroma floor, so greys and every other hue are exact.
        float3 lms = float3(p[12] * lin.x + p[13] * lin.y + p[14] * lin.z,
                            p[15] * lin.x + p[16] * lin.y + p[17] * lin.z,
                            p[18] * lin.x + p[19] * lin.y + p[20] * lin.z);
        lms = pow(max(lms, 0.0f), 1.0f / 3.0f);
        float L = 0.2104542553f * lms.x + 0.7936177850f * lms.y - 0.0040720468f * lms.z;
        float a = 1.9779984951f * lms.x - 2.4285922050f * lms.y + 0.4505937099f * lms.z;
        float b = 0.0259040371f * lms.x + 0.7827717662f * lms.y - 0.8086757660f * lms.z;
        float C = sqrt(a * a + b * b);
        float h = atan2(b, a) * 57.29577951308232f;
        float d = fmod(h - p[33] + 540.0f, 360.0f) - 180.0f;
        float w = abs(d) < p[34] ? 0.5f * (1.0f + cos(3.14159265358979f * d / p[34])) : 0.0f;
        float g = clamp((C - p[35]) / (p[36] - p[35]), 0.0f, 1.0f);
        w *= g * g * (3.0f - 2.0f * g);
        if (w > 0.0f) {
            float h2 = (h + w * p[31]) * 0.017453292519943295f;
            float C2 = C * (1.0f + w * (p[32] - 1.0f));
            a = C2 * cos(h2);
            b = C2 * sin(h2);
            float3 l_ = float3(L + 0.3963377774f * a + 0.2158037573f * b,
                               L - 0.1055613458f * a - 0.0638541728f * b,
                               L - 0.0894841775f * a - 1.2914855480f * b);
            lms = l_ * l_ * l_;
            lin = float3(p[21] * lms.x + p[22] * lms.y + p[23] * lms.z,
                         p[24] * lms.x + p[25] * lms.y + p[26] * lms.z,
                         p[27] * lms.x + p[28] * lms.y + p[29] * lms.z);
        }
    }
    // Kodak's Cineon encode with the black offset (`log_encoding_Cineon`).
    float3 code = (p[37] + p[38] * log10(max(lin, 0.0f) * (1.0f - p[41]) + p[41])) / p[39];
    code = clamp(code, 0.0f, 1.0f);
    out[3u * i] = code.x; out[3u * i + 1u] = code.y; out[3u * i + 2u] = code.z;
}
