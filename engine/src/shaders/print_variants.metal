// print_variants.metal -- the prints with a pass of their own (print_variants.cpp).
#include "spk_fast.h"
#include "overscan.h"

// `PrintDi` in print_variants.cpp, field for field.
struct PrintDi {
    uint w, h, stride, N, n, k;      // n, k: the integral's wavelengths and the curve's knots, where the tables will not do
    float box[6], span[7];
    float p[42];               // `spk_di_encode`'s block (nodes.metal says what is where)
};

// `curve_doubt`'s mark for the interval `spk_curve_ends` reads at v.
SPK_INLINE bool spk_curve_doubt(device const uchar* m, constant float* span, uint c, float v) {
    const float n = span[6], x = clamp((v - span[c]) * span[3u + c], 0.0f, n), edge = n / kEnd;
    const float left = step(x, edge), right = step(n - edge, x);
    const float u = min(mix(x, (x - right * (n - edge)) * kEnd, left + right), n);
    return m[(c * 3u + uint(left + 2.0f * right)) * uint(n) + min(uint(u), uint(n) - 1u)] != 0;
}

// The Digital Intermediate, the negative to 16-bit Cineon codes in one visit: `spk_spectral_epilogue` on
// the film's dyes without its base, `spk_curves` on its inverted neutral curve, and `spk_di_encode`,
// which were three passes and three planes, and a fourth to quantise.
// CANVAS: a film edge's, no film in its holes (`spk_overscan_film_present`).
template<bool STEPS, bool CANVAS>
kernel void spk_di(device const packed_float3* neg [[buffer(0)]], constant PrintDi& P [[buffer(1)]],
                         device const LutCell* lut [[buffer(2)]], device const float2* curve [[buffer(3)]],
                         device ushort4* out [[buffer(4)]],
                         device const float* chd [[buffer(5)]], device const float* base [[buffer(6)]], device const float* ixs [[buffer(7)]],
                         device const float* kx [[buffer(8)]], device const float* kinv [[buffer(9)]], device const float* ky [[buffer(10)]],
                         device const uchar* doubt [[buffer(11)]], device const float* film [[buffer(12)]],
                         uint3 at [[thread_position_in_grid]]) {
    if (at.x >= P.w || at.y >= P.h) return;
    constant float* p = P.p;
    float3 c = float3(neg[at.y * P.w + at.x]);
    if (CANVAS) {
        const float a = film_alpha_near(canvas_to_film(float(at.x), float(at.y), film), film);
        if (a < 1.0f) c = a * c + (1.0f - a) * float3(film[P_HOLE_C], film[P_HOLE_M], film[P_HOLE_Y]);
    }
    float3 a = spk_integral(lut, P.box, P.N, c), y;
    if (STEPS && (spk_curve_doubt(doubt, P.span, 0u, a.x) || spk_curve_doubt(doubt, P.span, 1u, a.y) || spk_curve_doubt(doubt, P.span, 2u, a.z))) {
        a = float3(0.0f);
        for (uint l = 0u; l < P.n; ++l) {
            const float d = c.x * chd[3u * l] + c.y * chd[3u * l + 1u] + c.z * chd[3u * l + 2u] + base[l];
            a += exp2(-d * 3.321928094887362f) * float3(ixs[3u * l], ixs[3u * l + 1u], ixs[3u * l + 2u]);
        }
        a = log10(max(a, 0.0f) + 1e-10f);
        y = float3(interp_channel(kx, kinv, ky, P.k, 0u, a.x), interp_channel(kx, kinv, ky, P.k, 1u, a.y), interp_channel(kx, kinv, ky, P.k, 2u, a.z));
    } else {
        y = spk_curve3_ends(curve, P.span, a);
    }
    const float3 live = float3(p[9], p[10], p[11]);
    const float3 pos = fexp10(y + live) - p[40] * fexp10(live);        // the base is black, at any brightness
    float3 lin = float3(pos.x * p[0] + pos.y * p[3] + pos.z * p[6], pos.x * p[1] + pos.y * p[4] + pos.z * p[7],
                        pos.x * p[2] + pos.y * p[5] + pos.z * p[8]);
    if (p[30] != 0.0f) {
        float3 lms = float3(p[12] * lin.x + p[13] * lin.y + p[14] * lin.z, p[15] * lin.x + p[16] * lin.y + p[17] * lin.z,
                            p[18] * lin.x + p[19] * lin.y + p[20] * lin.z);
        lms = pow(max(lms, 0.0f), 1.0f / 3.0f);
        const float L = 0.2104542553f * lms.x + 0.7936177850f * lms.y - 0.0040720468f * lms.z;
        const float a = 1.9779984951f * lms.x - 2.4285922050f * lms.y + 0.4505937099f * lms.z;
        const float b = 0.0259040371f * lms.x + 0.7827717662f * lms.y - 0.8086757660f * lms.z;
        const float C = sqrt(a * a + b * b), h = atan2(b, a) * 57.29577951308232f;
        const float d = fmod(h - p[33] + 540.0f, 360.0f) - 180.0f, g = clamp((C - p[35]) / (p[36] - p[35]), 0.0f, 1.0f);
        const float w = (abs(d) < p[34] ? 0.5f * (1.0f + cos(3.14159265358979f * d / p[34])) : 0.0f) * g * g * (3.0f - 2.0f * g);
        if (w > 0.0f) {
            const float h2 = (h + w * p[31]) * 0.017453292519943295f, C2 = C * (1.0f + w * (p[32] - 1.0f));
            const float a2 = C2 * cos(h2), b2 = C2 * sin(h2);
            const float3 l = float3(L + 0.3963377774f * a2 + 0.2158037573f * b2, L - 0.1055613458f * a2 - 0.0638541728f * b2,
                                    L - 0.0894841775f * a2 - 1.2914855480f * b2);
            lms = l * l * l;
            lin = float3(p[21] * lms.x + p[22] * lms.y + p[23] * lms.z, p[24] * lms.x + p[25] * lms.y + p[26] * lms.z,
                         p[27] * lms.x + p[28] * lms.y + p[29] * lms.z);
        }
    }
    const float3 code = (p[37] + p[38] * log10(max(lin, 0.0f) * (1.0f - p[41]) + p[41])) / p[39];
    out[at.y * P.stride + at.x] = ushort4(ushort3(clamp(code, 0.0f, 1.0f) * 65535.0f + 0.5f), 65535);
}
typedef decltype(spk_di<false, false>) SpkDi;
template [[host_name("spk_print_di")]] kernel SpkDi spk_di<false, false>;
template [[host_name("spk_print_di_steps")]] kernel SpkDi spk_di<true, false>;
template [[host_name("spk_print_di_canvas")]] kernel SpkDi spk_di<false, true>;
template [[host_name("spk_print_di_steps_canvas")]] kernel SpkDi spk_di<true, true>;

// The contrast mask's analysis for the direct print: `spk_mask_reduce` (contrast_mask.metal), the negative's light
// from its table and not summed over the wavelengths. p: log2(gain / the mid-grey's exposure) a channel, then the
// table's box. m: {W, H, grid w, grid h, the table's side}.
kernel void spk_mask_reduce_table(device const packed_float3* neg [[buffer(0)]], device const LutCell* lut [[buffer(1)]],
                                  constant float* p [[buffer(2)]], constant uint* m [[buffer(3)]], device float* out [[buffer(4)]],
                                  uint3 pos [[thread_position_in_grid]]) {
    const uint W = m[0], H = m[1], gw = m[2], gh = m[3], cy = pos.x / gw, cx = pos.x % gw;
    const uint x0 = (cx * W) / gw, x1 = min(max(((cx + 1u) * W) / gw, x0 + 1u), W);
    const uint y0 = (cy * H) / gh, y1 = min(max(((cy + 1u) * H) / gh, y0 + 1u), H);
    float acc = 0.0f;
    for (uint y = y0; y < y1; ++y)
        for (uint x = x0; x < x1; ++x) {
            const float3 v = max(spk_integral(lut, p + 3, m[4], float3(neg[y * W + x])) * 3.321928094887362f + float3(p[0], p[1], p[2]), -20.0f);
            acc += (v.x + v.y + v.z) * (1.0f / 3.0f);
        }
    out[pos.x] = acc / float((x1 - x0) * (y1 - y0));
}
// Its base: the host's `gaussian` along one axis -- cut at the grid's edge and weighed anew, no reflection.
// m: {grid w, grid h, radius, 0 along x | 1 along y}; k: the radius + 1 weights from the middle out.
kernel void spk_mask_blur(device const float* in [[buffer(0)]], constant uint* m [[buffer(1)]], device const float* k [[buffer(2)]],
                          device float* out [[buffer(3)]], uint3 pos [[thread_position_in_grid]]) {
    const int w = int(m[0]), r = int(m[2]), at = int(pos.x), step = m[3] == 0u ? 1 : w;
    const int c = m[3] == 0u ? at % w : at / w, n = m[3] == 0u ? w : int(m[1]);
    float acc = 0.0f, sum = 0.0f;
    for (int t = max(-c, -r); t <= min(n - 1 - c, r); ++t) {
        acc += k[abs(t)] * in[at + t * step];
        sum += k[abs(t)];
    }
    out[pos.x] = acc / sum;
}

// EDR's weight as it is kept (`print_edr_weight`): one of the blur's three equal channels, its
// root in sixteen bits: its faint end meets a gain of thousands.
kernel void spk_edr_weight_pack(device const packed_float3* in [[buffer(0)]], constant uint* n [[buffer(1)]],
                                device ushort* out [[buffer(2)]], uint3 pos [[thread_position_in_grid]]) {
    if (pos.x < n[0]) out[pos.x] = ushort(sqrt(clamp(in[pos.x][0], 0.0f, 1.0f)) * 65535.0f + 0.5f);
}
