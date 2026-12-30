// negative_hue.h -- the hue of the print, one pixel. The arithmetic of `negative_hue.metal`, which
// says what it is; shared with the direct print pass so there is one of it.
#pragma once
#include "spk_common.h"
#ifndef SPK_HUE_CBRT   // the direct pass brings its own
#define SPK_HUE_CBRT(v) pow(max(v, 0.0f), 1.0f / 3.0f)
#define SPK_HUE_EXP10(v) exp10(v)
#define SPK_HUE_ATAN2(y, x) atan2(y, x)
#define SPK_HUE_SQRT(v) sqrt(v)
#endif

// One layer: density -> (log10 exposure, unreliability), by index into the even table
// (samples, 3, 2). `read_layer` in core/negative_hue.cpp.
SPK_INLINE float2 spk_read_layer(const device float* layers, uint N, uint c, float lo, float scale, float v) {
    float f = clamp((v - lo) * scale, 0.0f, float(N - 1u));
    uint j = min(uint(f), N - 2u);
    float t = f - float(j);
    uint a = (j * 3u + c) * 2u, b = a + 6u;
    return float2(layers[a] + t * (layers[b] - layers[a]), layers[a + 1u] + t * (layers[b + 1u] - layers[a + 1u]));
}

// MSL has no cbrt.
SPK_INLINE float spk_cbrt(float v) { return SPK_HUE_CBRT(v); }

SPK_INLINE float3 spk_oklab_from_xyz(float3 xyz) {
    float l = 0.8189330101f * xyz.x + 0.3618667424f * xyz.y - 0.1288597137f * xyz.z;
    float m = 0.0329845436f * xyz.x + 0.9293118715f * xyz.y + 0.0361456387f * xyz.z;
    float s = 0.0482003018f * xyz.x + 0.2643662691f * xyz.y + 0.6338517070f * xyz.z;
    l = spk_cbrt(l); m = spk_cbrt(m); s = spk_cbrt(s);
    return float3(0.2104542553f * l + 0.7936177850f * m - 0.0040720468f * s,
                  1.9779984951f * l - 2.4285922050f * m + 0.4505937099f * s,
                  0.0259040371f * l + 0.7827717662f * m - 0.8086757660f * s);
}

SPK_INLINE float3 spk_xyz_from_oklab(float3 lab) {
    float l = lab.x + 0.3963377774f * lab.y + 0.2158037573f * lab.z;
    float m = lab.x - 0.1055613458f * lab.y - 0.0638541728f * lab.z;
    float s = lab.x - 0.0894841775f * lab.y - 1.2914855480f * lab.z;
    l = l * l * l; m = m * m * m; s = s * s * s;
    return float3(1.2270138511f * l - 0.5577999807f * m + 0.2812561490f * s,
                  -0.0405801784f * l + 1.1122568696f * m - 0.0716766787f * s,
                  -0.0763812845f * l - 0.4214819784f * m + 1.5861632204f * s);
}

SPK_INLINE float3 spk_mul3(constant float* m, float3 v) {
    return float3(m[0] * v.x + m[1] * v.y + m[2] * v.z,
                  m[3] * v.x + m[4] * v.y + m[5] * v.z,
                  m[6] * v.x + m[7] * v.y + m[8] * v.z);
}

// p: [0..2] 1 / a grey's layer exposures; [3] 1 / the map's lightness; [4..6] each layer's least
//    density; [7] the weight's floor; [9..17] scan XYZ -> D65; [18..26] D65 -> scan XYZ; [27..29] log10 exposure offsets
//    (the enlarger's filters, as the negative sees them); [30] chroma lo; [31] 1 / (chroma hi -
//    lo); [32] unreliability k; [33] gamut knee; [34] gamut L lo; [35] (levels - 1) / (L hi -
//    L lo); [36..38] each layer's index scale; [40] a film-edge canvas: [41] its width, [42] this
//    band's first row, [43] mm per pixel, [44..47] canvas mm -> film mm, [48..49] its offset in
//    film mm, [50..51] the canvas centre, [52..55] the gate (s0, t0, along, across), [56] a pair's advance
//
// One pixel: the negative's three layer densities and the optical print's scanned XYZ in, the
// print's XYZ out. Shared by the node and by the fused print below, so there is one arithmetic.
SPK_INLINE float3 spk_negative_hue_pixel(uint i, float3 negative, float3 optical,
                                     const device float* layers,
                                     constant float* p, const device float* gamut,
                                     const device float* map, uint N, uint nh, uint nl, uint S) {
#ifndef SPK_HUE_NO_CANVAS   // the direct pass never has one, and the test alone cost it 9 ms at 45 MP
    if (p[40] != 0.0f) {
        // A film-edge canvas: outside the picture's gate the print is the optical one.
        // `canvas_to_film` (overscan.metal), on the gate's rectangle.
        uint cw = uint(p[41]);
        float u = (float(i % cw) + 0.5f) * p[43] - p[50];
        float v = (float(i / cw) + p[42] + 0.5f) * p[43] - p[51];
        float s = p[44] * u + p[45] * v + p[48], t = p[46] * u + p[47] * v + p[49];
        bool inside = t >= p[53] && t <= p[53] + p[55] &&
                      ((s >= p[52] && s <= p[52] + p[54]) ||
                       (p[56] > 0.0f && s >= p[52] + p[56] && s <= p[52] + p[56] + p[54]));
        if (!inside) return optical;
    }
#else
    (void)i;
#endif
    float2 r0 = spk_read_layer(layers, N, 0u, p[4], p[36], negative.x);
    float2 r1 = spk_read_layer(layers, N, 1u, p[5], p[37], negative.y);
    float2 r2 = spk_read_layer(layers, N, 2u, p[6], p[38], negative.z);
    float3 e = float3(SPK_HUE_EXP10(r0.x + p[27]) * p[0], SPK_HUE_EXP10(r1.x + p[28]) * p[1], SPK_HUE_EXP10(r2.x + p[29]) * p[2]);
    float esum = e.x + e.y + e.z;
    float3 x65 = spk_mul3(p + 9, optical);
    float3 lab_o = spk_oklab_from_xyz(x65);
    if (!(esum > 0.0f)) return optical;

    // The film's exposure map, inverted: (red share, green share) -> the colour's Oklab (a, b).
    float fx = clamp(e.x / esum, 0.0f, 1.0f) * float(S - 1u), fy = clamp(e.y / esum, 0.0f, 1.0f) * float(S - 1u);
    uint mx = min(uint(fx), S - 2u), my = min(uint(fy), S - 2u);
    float tx = fx - float(mx), ty = fy - float(my);
    uint m00 = (mx * S + my) * 2u, m10 = ((mx + 1u) * S + my) * 2u;
    float2 q00 = float2(map[m00], map[m00 + 1u]), q01 = float2(map[m00 + 2u], map[m00 + 3u]);
    float2 q10 = float2(map[m10], map[m10 + 1u]), q11 = float2(map[m10 + 2u], map[m10 + 3u]);
    float2 qa = q00 + (q01 - q00) * ty, qb = q10 + (q11 - q10) * ty;
    float2 lab_r = qa + (qb - qa) * tx;
    float c_o = SPK_HUE_SQRT(dot(lab_o.yz, lab_o.yz)), c_r = SPK_HUE_SQRT(dot(lab_r, lab_r));
    if (!(c_o > 1e-7f) || !(c_r > 1e-9f)) return optical;

    float c_at_print = c_r * lab_o.x * p[3];
    float t = clamp((c_at_print - p[30]) * p[31], 0.0f, 1.0f);
    float ubar = (e.x * r0.y + e.y * r1.y + e.z * r2.y) / esum;
    float ku = p[32] * ubar;
    float w = (t * t * (3.0f - 2.0f * t) / (1.0f + ku * ku) - p[7]) / (1.0f - p[7]);
    if (!(w > 0.0f)) return optical;

    // The turn toward the reading: a blend of the two directions, renormalised.
    float2 od = lab_o.yz / c_o;
    float2 vd = od + w * (lab_r / c_r - od);
    float vlen = SPK_HUE_SQRT(dot(vd, vd));
    if (!(vlen > 1e-6f)) return optical;
    float a = c_o * vd.x / vlen, b = c_o * vd.y / vlen;

    // The paper's gamut at this lightness and hue, bilinear, hue wrapping.
    float fl = clamp((lab_o.x - p[34]) * p[35], 0.0f, float(nl - 1u));
    uint l0 = min(uint(fl), nl - 2u);
    float tl = fl - float(l0);
    float fh = SPK_HUE_ATAN2(b, a) * (float(nh) / 6.283185307179586f);
    fh -= floor(fh / float(nh)) * float(nh);
    uint h0 = uint(fh) % nh, h1 = (h0 + 1u) % nh;
    float th = fh - floor(fh);
    float g00 = gamut[l0 * nh + h0], g01 = gamut[l0 * nh + h1];
    float g10 = gamut[(l0 + 1u) * nh + h0], g11 = gamut[(l0 + 1u) * nh + h1];
    float ga = g00 + (g01 - g00) * th, gb = g10 + (g11 - g10) * th;
    float cmax = max(ga + (gb - ga) * tl, 1e-4f);
    float un = c_o / cmax, knee = p[33];
    if (un > knee) {
        float x = (un - knee) / (1.0f - knee);
        float kn = knee + (1.0f - knee) * x / SPK_HUE_SQRT(1.0f + x * x);
        float scale = 1.0f - w * (1.0f - kn / un);
        a *= scale; b *= scale;
    }
    return max(spk_mul3(p + 18, spk_xyz_from_oklab(float3(lab_o.x, a, b))), float3(1e-10f));
}

