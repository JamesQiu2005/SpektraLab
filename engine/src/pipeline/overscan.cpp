#include <cstdlib>
// overscan.cpp -- RFC-032 §26-§27 (this repo) and RFC-031: the film outside
// the frame, and the date back, as exposure on the negative.
//
// Why here and not in the app: a real overscan is the *same* film as the
// picture -- the gate's shadow, grain in the rebate, halation spilling past
// the frame, edge print and fog that develop like any exposure. So the canvas
// is built on the raw exposure (after metering and boost, before halation),
// and everything downstream runs over it unchanged. RFC-032 §26 records why a
// drawn border cannot pass for one.
//
// Randomness has three levels (§26.1), kept apart on purpose:
//   film data  -- fixed per stock and format: edge print text, its period,
//                 numbering, markers, DX. Deterministic.
//   camera     -- `camera_seed`: the machine. Gate corners and side wobble,
//                 gate-to-emulsion gap (penumbra), where the frame sits on the
//                 perforation grid, frame spacing, which spool side leaks.
//   frame      -- `frame_seed`: the film advance (过片) and the scan. Advance
//                 error, weave, scan rotation/offset, fog and leak realisation,
//                 and (on 120, which is not sprocket-locked) where the edge
//                 numbers land.
// Text is rasterised with CoreText/CoreGraphics.
#ifdef __APPLE__
#include <Accelerate/Accelerate.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>
#else
#include "edge_raster.hpp"   // the imprints off Apple: stb_truetype, a coverage rasteriser
#endif

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>

#include "pipeline.hpp"
#include "spectral.hpp"
#include "timer.hpp"

namespace spk {

namespace {

// Indices into the kernel parameter block; `overscan.metal` mirrors them.
enum OsP : int {
    P_CW = 0, P_CH, P_PX, P_FW, P_FH,
    P_A00, P_A01, P_A10, P_A11, P_CS, P_CT, P_CU, P_CV,
    P_VERTICAL,
    P_GS0, P_GT0, P_GW, P_GH, P_CORNER, P_PENUMBRA,
    P_WOB_A = 20, P_WOB_PH = 32,
    P_FILM_W = 44, P_FOG_AMP, P_FOG_WIDTH, P_FOG_SEED, P_FOG_PERIOD,
    P_FOG_R, P_FOG_G, P_FOG_B,
    P_N_LEAKS = 52,
    P_PERFORATED = 83, P_PERF_PITCH, P_PERF_W, P_PERF_H, P_PERF_EDGE, P_PERF_R, P_PERF_PHASE,
    P_HOLE_C = 90, P_HOLE_M, P_HOLE_Y,
    P_FLARE_AMP = 93, P_FLARE_WIDTH,
    P_GATE_R = 95, P_N_Q = 99, P_Q = 100,
    P_ROUGH_AMP = 180, P_ROUGH_PERIOD, P_ROUGH_SEED,
    P_HOLES_LIGHT = 183, P_LIGHT_R, P_LIGHT_G, P_LIGHT_B,
    P_PERF_SEED = 187, P_LIGHT_FALL, P_LIGHT_DIR,
    P_WALL_T = 190, P_WALL_VS, P_WALL_VT, P_WALL_PAR, P_BASE_R, P_BASE_G, P_BASE_B, P_WALL_GLOW, P_WALL_SCATTER,
    P_CARRIER = 199,
    P_LEAKS = 200,          // up to kMaxLeaks x (s, side, amp, sigma_s, sigma_t)
    P_PAIR_ADV = 260,       // > 0: the same gate exposed again this far along (a half-frame pair)
    // API-SPEC §21 (2026-11-09), after every slot above so
    // nothing moves; each is 0 on every render from before them, and each
    // reader is guarded.
    P_LEAK_KIND = 261, P_LEAK_AMP, P_LEAK_SC, P_LEAK_ST, P_LEAK_EDGE, P_LEAK_SIG_A, P_LEAK_SIG_B,
    P_LEAK_DIR, P_LEAK_TILT, P_LEAK_FRONT, P_LEAK_LAMBDA, P_LEAK_LEN, P_LEAK_CORE,
    P_LEAK_REAR_R = 274, P_LEAK_REAR_G, P_LEAK_REAR_B, P_LEAK_FRONT_R, P_LEAK_FRONT_G, P_LEAK_FRONT_B,
    P_FALLOFF = 280, P_FALLOFF_F, P_FALLOFF_N,
    P_PERF_DT = 283,
    // API-SPEC §21.9 (2026-11-15): the edge burn's own numbers, after every
    // slot above so nothing moves; 0 on every render without it.
    P_EDGE_S = 284,         // 2: each long edge's strength, x the leak's amp
    P_EDGE_L = 286,         // 2: each edge's e-length inward, mm
    P_EDGE_U = 288,         // 2: each edge's undulation, a fraction of its e-length
    P_EDGE_K = 290,         // 2: the undulation's wave numbers along the film, rad/mm
    P_EDGE_PH = 292,        // 4: their phases, edge 0's two then edge 1's
    P_EDGE_JIT = 296, P_EDGE_CORE, P_EDGE_P0, P_EDGE_P1, P_EDGE_PA, P_EDGE_SHIFT, P_EDGE_TAIL, P_EDGE_TLEN,
    // API-SPEC §24 (2026-11-15): the cine gauges (slots 304-310, appended
    // here after every slot above so nothing moves); each is 0 on
    // every other format, and every reader keeps today's arithmetic at 0.
    P_PERF_SHAPE = 304,     // 0: the rounded rectangle (KS); 1: Bell & Howell (a disc cut flat along)
    P_PERF_ROWS,            // 0: a row on each edge; 1: the t-low edge only (Super 8); 2: the t-high edge only (16 mm)
    P_PERF_RMIN, P_PERF_RMAX,   // the hole's corner-radius clamp (0: 0.3 / 0.6 mm, KS)
    P_PERF_JIT,             // the punch's tolerances, x this (0: x 1)
    P_NB_PREV, P_NB_NEXT,   // > 0: the frames before and after, this far along (the same picture again)
    // API-SPEC §21.9 (2026-11-16): the edge burn beside the leak's kind, not one
    // of them -- its own peak (`leak_edge`) and front share. 0 on every render
    // without it, and the kernel reads the P_EDGE_* slots only when > 0.
    P_EDGE_AMP = 311, P_EDGE_FRONT,
    P_COUNT = 313
};
constexpr int kMaxLeaks = 12;
// How far past each long edge of the film a strip scan reaches, mm.
constexpr double kCarrierMM = 0.40;
// A half-frame camera advances 4 perforations between exposures.
constexpr double kPairAdvanceMM = 19.0;
constexpr int kMaxQuads = 8;
// Ilford's 135 print: where its DX code starts, mm past `perf_phase` (see the layout).
constexpr double kIlfordCode = 2.85;
constexpr double kMidGrey = 0.184;

// splitmix64 streams, one per (level, purpose), so adding a draw to one level
// never shifts another level's values.
struct Rng {
    uint64_t s;
    explicit Rng(uint64_t seed) : s(seed) {}
    uint64_t next() {
        s += 0x9E3779B97F4A7C15ull;
        uint64_t z = s;
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
        z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
        return z ^ (z >> 31);
    }
    double uni() { return double(next() >> 11) * (1.0 / 9007199254740992.0); }
    double uni(double a, double b) { return a + (b - a) * uni(); }
    double normal() {
        const double u1 = std::max(uni(), 1e-12), u2 = uni();
        return std::sqrt(-2.0 * std::log(u1)) * std::cos(2.0 * M_PI * u2);
    }
};
uint64_t stream(uint64_t seed, uint64_t level, uint64_t purpose) {
    return (seed * 0x9E3779B97F4A7C15ull) ^ (level << 40) ^ (purpose << 20) ^ 0xD1B54A32D192ED03ull;
}
enum Level : uint64_t { kFilm = 1, kCamera = 2, kFrame = 3 };

struct Format {
    const char* name;
    double film_w;          // across the film, mm
    double across;          // the gate's size across the film, mm
    double along;           // the gate's nominal size along the film, mm (the format's long edge when > across)
    bool perforated;
    const char* families;   // gate families its real cameras have (RFC-032 §29), for gate = auto
};
constexpr Format kFormats[] = {
    // 135: 8 perforations a frame. The gate is a camera's, not ISO's 36 x 24:
    // measured on seven strips in reference_film/135 it is 36.0-36.6 by
    // 24.0-24.8 (means 36.25 x 24.3), 0.47-0.67 mm from the perforations
    // (mean 0.55; a 24.0 gate would leave 0.70). Still 3:2 within 0.6 %.
    {"135",     35.0, 24.3, 36.25, true,  "square"},
    {"135_half", 35.0, 24.0, 18.0, true, "square"},            // half frame: 18 x 24 on 4 perforations, portrait when held level
    {"120_645", 61.0, 56.0, 41.5, false, "eared rounded"},     // ISO 732 nominal width; Mamiya spec frame sizes
    {"120_6x6", 61.0, 56.0, 56.0, false, "kicked square"},
    {"120_6x7", 61.0, 56.0, 69.5, false, "square"},
    {"120_6x8", 61.0, 56.0, 76.0, false, "shouldered"},
    {"120_6x9", 61.0, 56.0, 84.0, false, "square"},
    // The panoramic long formats (answer sheet C1, C5): square gates until an
    // XPan, a GX617 and a Linhof 617 strip are measured. The XPan advances 14
    // perforations (66.5 mm) for its 65 mm gate, counted off the perforations
    // (C8), so the 135 phase and advance error hold.
    {"135_xpan", 35.0, 24.0, 65.0, true, "square"},
    {"120_6x12", 61.0, 56.0, 112.0, false, "square"},
    {"120_6x17", 61.0, 56.0, 168.0, false, "square"},
    // API-SPEC §21.4 (2026-11-09): the Lomography Sprocket Rocket -- 72 mm along
    // and the whole film across. The gate is 36 mm, wider than the 35 mm film,
    // so the film's own edges bound the picture and the perforations are cut
    // through it. The camera counts with a dot, not a pawl: its perforation
    // phase is the frame's, over the whole pitch (`overscan_layout`).
    {"135_sprocket", 35.0, 36.0, 72.0, true, "square"},
    // API-SPEC §24 (2026-11-15; Super 8, 16 mm, 35 mm and 65 mm): motion-
    // picture camera negatives, as a lab's overscan scan shows them. `perforated`
    // stays false (it means "a 135 still layout": its edge print, DX, stripes);
    // their holes are `kCine`'s. Nothing is printed on them.
    {"8_super",   7.976, 5.79, 4.01, false, "rounded"},    // SMPTE 149 film; the owner's reference frame (decided)
    // 16 mm 1R-2994 (single-perf) camera negative, Super 16 (SMPTE 201M "type W")
    // aperture: film 15.95 mm (0.628 in, SMPTE 109); the image 12.35 nominal across
    // (table 1, A), 7.42 +0.15/-0 along (B) -- 7.50, which the owner's scan
    // (research/v2.4.1/16mm_film.png, 122.0 px/mm off its 7.605 mm pitch) measures
    // (12.31 x 7.50 mm; its frame lines 0.09-0.10 mm, where 7.42 would leave 0.19).
    {"16_super",  15.95, 12.35, 7.50, false, "square"},
    {"35_4perf",  35.0, 24.89, 18.67, false, "square"},    // the full (silent / Super 35) camera aperture, 0.980 x 0.735 in
    {"65_5perf",  64.97, 52.63, 23.01, false, "square"},   // 65 mm 5-perf camera aperture, 2.072 x 0.906 in
    {"65_15perf", 64.97, 52.63, 70.41, false, "square"},   // 15-perf, the film running across: 2.772 x 2.072 in
};
constexpr const char* kFormatNames = "135, 135_half, 120_645, 120_6x6, 120_6x7, 120_6x8, 120_6x9, 135_xpan, 120_6x12, 120_6x17, 135_sprocket, "
                                     "8_super, 16_super, 35_4perf, 65_5perf, 65_15perf";
bool is_120(const Format* f) { return f && std::strncmp(f->name, "120_", 4) == 0; }
// The format's normal lens, mm, for `falloff` (API-SPEC §21.4): the Sprocket
// Rocket's own 30 mm; for the others a common standard lens of the format
// (about its diagonal; the XPan's 45, the GX617's 90).
double normal_lens_mm(const std::string& name) {
    static const struct { const char* n; double f; } k[] = {
        {"135", 50.0}, {"135_half", 30.0}, {"135_xpan", 45.0}, {"135_sprocket", 30.0}, {"120_645", 75.0},
        {"120_6x6", 80.0}, {"120_6x7", 90.0}, {"120_6x8", 105.0}, {"120_6x9", 105.0}, {"120_6x12", 90.0},
        {"120_6x17", 90.0}, {"8_super", 7.0}, {"16_super", 15.0}, {"35_4perf", 32.0}, {"65_5perf", 65.0},
        {"65_15perf", 80.0},
    };
    for (const auto& e : k) if (name == e.n) return e.f;
    return 50.0;
}
// API-SPEC §21.3: 65 mm KS perforations (SMPTE 145) on film slit to 120's 61 mm.
constexpr double kKsPitch = 4.75, kKsAlong = 1.981, kKsAcross = 2.794, kKsRadius = 0.51;
constexpr double kKsEdge = 2.97 - (64.97 - 61.0) / 2.0;   // 0.985 mm from the slit edge
// API-SPEC §24: the cine gauges' film. One row each; every number is a constant
// here, so a decision the owner changes is one entry. Sources: SMPTE 149
// (Super 8), BH-1866 (35 mm), SMPTE 145 (65 mm KS, as `ks65`), and
// for 16 mm SMPTE 109 (1R-2994: pitch 0.2994 in = 7.605 mm, the short pitch
// Kodak's 16 mm camera negatives are perforated to; hole 0.0720 in across x
// 0.0500 in along = 1.829 x 1.270 mm, corners 0.010 in = 0.25 mm, 0.0355 in =
// 0.902 mm from the edge) and SMPTE 201M-1996 (the type W image: centred
// 9.00 mm from the reference -- the perforated -- edge, so 2.825 mm to its near
// side). E = an estimate to hold against a real scan.
struct Cine {
    const char* name;
    double pitch, hole_along, hole_across, hole_edge, hole_r;
    int shape;              // 0: KS, a rounded rectangle; 1: Bell & Howell
    // 0: both edges; 1: the t-low edge only -- the picture's right on a film running down it (Super 8);
    // 2: the t-high edge only -- the picture's left (16 mm, as the owner's scan has it)
    int rows;
    int perfs;              // perforations a frame: the advance
    int aspect_long, aspect_short;   // the canvas's named aspect: the frame and a sliver of each neighbour
    double guided;          // > 0: the gate this far from the perforated edge; 0: centred on the film
    double mech;            // the camera's own sizes at this gauge: gate radii, its penumbra and roughness (E)
    double t_tol;           // the gate's place across the film, +- mm (pin-registered) (E)
    double reg;             // the frame's registration on the perforations, +- mm: the camera's (E)
    double adv_err;         // the advance's error, sigma mm: the frame's, and each neighbour's own (E)
    double r_min, r_max, jit;   // the hole's corner-radius clamp and its punch tolerances' scale
    // The owner's decision, 2026-11-12: one frame, no neighbour's picture -- the canvas is one frame's
    // advance along the film, the frame line split between its two ends. Super 8 and 16 mm keep their
    // neighbours' slivers.
    bool single_frame;
    // The hole centred on the frame line, not on the frame: 16 mm's single perforation sits between two
    // pictures (SMPTE 201M; the owner's scan). An even count does this anyway (the frame line midway).
    bool at_line;
};
constexpr Cine kCine[] = {
    // Super 8: one hole a frame, centred on it, on the picture's right; the gate 1.47 from that edge
    {"8_super", 4.234, 1.143, 0.914, 0.51, 0.13, 0, 1, 1, 3, 2, 1.47, 0.25, 0.025, 0.08, 0.02, 0.08, 0.18, 0.5, false, false},
    // 16 mm single-perf (Super 16): one hole a frame at the frame line, on the picture's left; the gate
    // 2.825 from that edge, 0.69 from the other. The canvas 16:9: each neighbour's picture is 0.63 mm
    // of its 8.97 (7.0 %; the owner's scan, itself 16:9, shows 5.9 % above and 7.3 % below).
    {"16_super", 7.605, 1.270, 1.829, 0.902, 0.25, 0, 2, 1, 16, 9, 2.825, 0.35, 0.04, 0.04, 0.015, 0.18, 0.32, 0.75, false, true},
    // 35 mm 4-perf camera negative: Bell & Howell holes (corners eased 0.127), short pitch
    {"35_4perf", 4.740, 1.854, 2.794, 2.01, 0.127, 1, 0, 4, 3, 2, 0.0, 0.5, 0.05, 0.03, 0.01, 0.05, 0.20, 1.0, true, false},
    // 65 mm camera negative: ks65's KS holes and pitch
    {"65_5perf", kKsPitch, kKsAlong, kKsAcross, 2.97, kKsRadius, 0, 0, 5, 20, 9, 0.0, 0.5, 0.05, 0.03, 0.01, 0.3, 0.6, 1.0, true, false},
    {"65_15perf", kKsPitch, kKsAlong, kKsAcross, 2.97, kKsRadius, 0, 0, 15, 4, 3, 0.0, 0.5, 0.05, 0.03, 0.01, 0.3, 0.6, 1.0, true, false},
};
const Cine* find_cine(const Format* f) {
    if (!f) return nullptr;
    for (const Cine& c : kCine) if (std::strcmp(f->name, c.name) == 0) return &c;
    return nullptr;
}
// The camera's scale at a cine gauge smaller than 35 mm: its leak's sizes, fog,
// spool leaks and scan offsets (`small`); 1 on every other format.
double cine_small(const Cine* cine) { return cine ? std::min(1.0, 2.0 * cine->mech) : 1.0; }
// The film's width and the gate's place across it: the first draws of the
// layout's own streams (camera 1, frame 1), shared by the layout and a leak
// with the film edge off so the two agree. A cine film is guided by its
// perforations: its width is the film's, its gate within `t_tol`; the draws are
// made all the same. Every other format: exactly the arithmetic it always had.
void film_and_gate(const Format* fmt, const Cine* cine, double gate_across, Rng& rc, Rng& rf, double& film_w,
                   double& gate_t0) {
    if (!cine) {
        film_w = fmt->film_w + (fmt->perforated ? 0.0 : rc.uni(-0.15, 0.15));
        const double t_off = (fmt->perforated ? rc.uni(-0.10, 0.10) : rc.uni(-0.45, 0.45)) + rf.normal() * 0.025;
        gate_t0 = 0.5 * (film_w - gate_across) + t_off;
        return;
    }
    (void)rc.uni();
    film_w = fmt->film_w;
    const double t_off = rc.uni(-cine->t_tol, cine->t_tol) + rf.normal() * 0.025 * cine_small(cine);
    const double guided = cine->guided <= 0.0 ? 0.5 * (film_w - gate_across)
                        : cine->rows == 2 ? film_w - cine->guided - gate_across : cine->guided;
    gate_t0 = guided + t_off;
}
// API-SPEC §21.1: the leak's peak, stops over 18 % grey at amount 1, and the
// rear light's attenuation on its way to the green- and blue-sensitive
// layers. Fitted on Portra 400 / Supra Endura against Full_roll #2's walk,
// (85,26,11) -> (211,67,2) -> (239,155,42): with the frame's strength draw at
// 0, amount 0.25 prints (101,46,20) at 20 deg, 1 (142,72,27) at 24 deg
// (orange), 4 (168,112,35) at 35 deg (yellow-orange), blue under 40. The
// print's red stops near 170 of 255, so the scan's 240 is out of reach; the
// hue path is what is matched. A front share takes the core to white.
constexpr double kLeakEv0 = 6.0, kLeakRearG = 0.08, kLeakRearB = 0.003;
// API-SPEC §21.9 (2026-11-15): the edge burn, on the leak's light (`kLeakEv0`,
// the same rear and front weights). Every number below was fitted by eye
// against the owner's one sample, a HARMAN 645 frame burnt along both long
// edges (research/467641ad92690ac04ee9457d943677a4.jpg, 21.4 px/mm), on Portra
// 400 / Supra Endura, 2026-11-15 -- none is measured on a real roll.
//   kEdgeBoost   the stronger edge, x the leak's peak: 2^5, so at amount 1 the
//                rim is 2^11 over grey and burns to yellow through the rear light
//   kEdgeWeak*   the other edge, 2^-(0.3 .. 1.8) of it
//   kEdgeLen     the hot part's e-length inward, x the film's width (x 0.75..1.25):
//                0.24 mm on 120, 0.14 mm on 135
//   kEdgeTail*   the paper's (the felt's) scatter beyond it: 2^-7.6 of the rim,
//                3.5 x as long -- what reaches into the picture in places
//   kEdgeUnd*    the undulation of the e-length along the film, x exp(+-(0.3..0.55))
//   kEdgeWave*   its two wavelengths along the film, mm on 120 (x width / 61)
//   kEdgeJit     the strength's swing along the film, +- stops
//   kEdgeCore    the front light's e-length, x the rear's: the burnt rim
//   kEdgeFront*  the front light's share at the very edge (the camera's), 0..0.1
//   kEdgeHoles*  on a perforated film, the light let in at the holes, x the rim's
constexpr double kEdgeBoost = 32.0, kEdgeWeak0 = 0.3, kEdgeWeakSpan = 1.5, kEdgeLen = 0.004;
constexpr double kEdgeTail = 0.005, kEdgeTailLen = 3.5;
constexpr double kEdgeUnd0 = 0.3, kEdgeUndSpan = 0.25;
constexpr double kEdgeWave1Lo = 18.0, kEdgeWave1Hi = 40.0, kEdgeWave2Lo = 5.0, kEdgeWave2Hi = 12.0;
constexpr double kEdgeJit = 0.7, kEdgeCore = 0.5, kEdgeFront0 = 0.0, kEdgeFrontSpan = 0.1;
constexpr double kEdgeHoles0 = 0.02, kEdgeHolesSpan = 0.05;
// The camera's imprint (date back, MZ-S line): the LED's colour temperature,
// its light's attenuation to the green- and blue-sensitive layers through the
// base, and the base's scatter -- a Gaussian core and a wider Gaussian tail
// carrying a share of the light (2026-11-10). Fitted on Gold 200 / Supra
// Endura to the owner's MZ-S strip (new_date_back/, 32.75 px/mm from the
// 4.75 mm pitch): red over the background falls 0.73 / 0.36 / 0.14 / 0.06 of
// the core's at 0.03 / 0.06 / 0.09 / 0.12 mm (edge in, then out); this gives
// 0.72 / 0.36 / 0.13 / 0.03 at date_imprint_ev 6. The edge printer's
// contact print keeps its 0.015 mm.
constexpr double kDateKelvin = 2700.0, kDateRearG = 1.0, kDateRearB = 0.0;
constexpr double kDateCoreMM = 0.018, kDateTailMM = 0.09, kDateTailW = 0.30;
// Fujifilm's factory edge stripes, measured on the owner's X-Tra 400 135_sprocket
// strip (31.5 px/mm), from each film edge: green 2.83 mm (0.33 wide, solid), red
// 3.73 mm (0.65 wide, 19 mm on and 19 off). Which stocks: `edge_stripes_135`.
constexpr double kStripeG = 2.83, kStripeGW = 0.33, kStripeR = 3.73, kStripeRW = 0.65, kStripePeriod = 38.0;
constexpr const char* kGateFamilies[] = {"square", "rounded", "eared", "shouldered", "kicked"};
const Format* find_format(const std::string& name) {
    for (const Format& f : kFormats) if (name == f.name) return &f;
    return nullptr;
}

// --- the film edge, per stock (reference_film/, measured 2026-10-03) --------
// What the manufacturer printed on the rebate before the film left the
// factory: which layout, and the printer's light. Measured on the owner's
// scans of real strips in `reference_film/` the way RFC-032 §29.2 measured
// Kodak: px/mm from the perforation pitch (4.75 mm) on 135 and from the film's
// 61 mm on 120, then cap heights, baselines and pitches in film millimetres.
// A stock with no reference of its own borrows its maker's and says so here;
// a stock not listed keeps the Kodak layout.
enum class Edge135 {
    Kodak,      // DX bars, Helvetica: Gold 200, Portra 160/800, UltraMax 400 (and C200, Kodak-made)
    FujiSlide,  // no bars; Fujifilm's dot faces, bold numbers on both edges, "36 => 12A": RVP50, RDPIII
    FujiNeg,    // 14.1 mm DX bars, condensed numbers on both edges: X-Tra 400
    Cine,       // "EASTMAN 5207 ..." beside one row of perforations, dashes, no bars: Vision3 250D
    Ilford,     // Kodak's two bands turned half a turn: DX bars, the name in a square 5x7 face: HP5 Plus
    CineStill,  // the name alone on one band in a square 5x7 face, "N" and a stepped arrow "NA" on the other, no bars
    FP4,        // INN SITU 2022. Name above, frame and half-frame marks below.
};
enum class Edge120 {
    FujiDual,   // AF3-207U pp. 19, 79. Maker above, number after an outlined arrow below.
    Kodak,      // numbers and the name on one edge, triangles and digits on the other
    Fuji,       // one edge only, 5x7 dots: the maker's mark (the host's), "13 <", the stock, a roll number
    CineStill,  // "13" and a long wedge pointing back at it on one edge; a batch number and the name on the other
    Delta400,   // Good Boy 2018. Independent number and name pitches.
};
// AF3-207U pp.18–20 identifies a layout per gauge. A stock may have
// a diagram for one gauge and no matching template for the other.
enum class GuidePrint { Legacy, Both, Only135, Only120 };
struct EdgeLook {
    const char* stock;
    Edge135 k135;
    Edge120 k120;
    double layer[3];    // the printer's light per layer (red-, green-, blue-sensitive), through 4500 K
    double ev;          // its exposure, stops over 18 % grey
    bool light_numbers; // Kodak layout: regular-weight numbers and name tail (C200)
    const char* code;   // Fuji 120: the code after the stock name ("EFCDCD" on Pro 400H), or ""
    bool stripes = false; // Fujifilm's 135 stripes for a stock whose family does not carry them (see below)
    // Kodak 135: two solid blocks after the name on the top band, cap-high on its baseline
    // (Portra 160NC/VC, 400NC/VC; the owner's 160NC strip, 2026-11-15, 25.8 px/mm from the
    // 4.75 mm pitch): 1.09 mm wide, 0.43 mm apart, the first 0.58 mm after the name's last letter.
    bool name_blocks = false;
    // The maker's print is known: a reference, or a design the owner adopted for the stock. False for
    // every stock this table does not list and unconfirmed rows: their film edge
    // is the film -- base, fog, holes, Fujifilm's stripes, the date back -- with no name, numbers or
    // bars, because a print nobody has seen is not drawn (the owner, 2026-12-21, for 2.5.0's stocks).
    bool print = true;
    GuidePrint guide = GuidePrint::Legacy;
};
// Fujifilm's factory edge stripes (green 2.83 mm, red 3.73 mm from each edge) are the colour
// negatives' edge (the owner, 2026-11-11): every stock with Fujifilm's negative 135 layout carries
// them, so a Fujifilm negative added later needs only its table row; a stock of another family
// carries them only by its own flag. Never the slides' layout (Velvia, Provia, Acros), never 120.
constexpr bool edge_stripes_135(Edge135 family, bool flag) { return family == Edge135::FujiNeg || flag; }
// Colours: the references' marks against their own rebate, as (R, G, B) of
// the brightest third of the ink, normalised to the largest. Kodak negatives
// read tan to peach -- Portra 800 (1, .74, .35), UltraMax (1, .80, .57),
// Portra 160 (1, .82, .43), C200 (1, .77, .51); on 120 Portra 400 (1, .83, .6),
// Ektar (1, .77, .46), Gold (1, .83, .68) -- so their printer exposes all
// three layers, the blue one least. Fujifilm's are yellow to orange (X-Tra
// (1, .95, .57); Pro 400H (1, .78, .21)); its slides orange (RVP (1, .89, .41)
// on 135 and (1, .62, .18) on 120, RDPIII (1, .80, .32) and (1, .65, .25)):
// little or no blue-layer exposure. Kodak's E100 is white (1, .95, .92) and
// Vision3 a bluish white (.86, .86, 1). The weights below are fitted so a
// render through each film lands on those ratios, at the print's white
// (~200 of 255 here, so levels are not matched, only hue).
constexpr EdgeLook kEdgeLooks[] = {
    // Kodak negatives: Gold 200 (135), Portra 160 (135, 120), Portra 800 (135),
    // UltraMax 400 (135), Portra 400, Ektar 100 and Gold 200 (120).
    {"kodak_gold_200",        Edge135::Kodak, Edge120::Kodak, {1.0, 0.40, 0.26}, 5.3, false, ""},
    {"kodak_portra_160",      Edge135::Kodak, Edge120::Kodak, {1.0, 0.40, 0.26}, 5.3, false, ""},
    {"kodak_portra_400",      Edge135::Kodak, Edge120::Kodak, {1.0, 0.40, 0.26}, 5.3, false, ""},
    {"kodak_portra_800",      Edge135::Kodak, Edge120::Kodak, {1.0, 0.40, 0.26}, 5.3, false, ""},
    {"kodak_portra_800_push1", Edge135::Kodak, Edge120::Kodak, {1.0, 0.40, 0.26}, 5.3, false, ""},
    {"kodak_portra_800_push2", Edge135::Kodak, Edge120::Kodak, {1.0, 0.40, 0.26}, 5.3, false, ""},
    {"kodak_ultramax_400",    Edge135::Kodak, Edge120::Kodak, {1.0, 0.40, 0.26}, 5.3, false, ""},
    {"kodak_ektar_100",       Edge135::Kodak, Edge120::Kodak, {1.0, 0.40, 0.26}, 5.3, false, ""},
    // Portra 160NC, 160VC, 400NC, 400VC (the 2006-2011 line; the product's own profiles, from
    // E-190): the owner's 160NC strips, 135 ("KODAK 160NC", ink (1, .83, .60) on both bands) and
    // 120 6x6 ("KODAK 160NC-2", (1, .61, .43): another scanner's balance). Kodak's layout on both,
    // the blocks after the name on 135, and the Kodak negatives' printer light, which renders
    // (1, .72, .45) through 160NC: inside the two strips' spread. The other three have no strip of
    // their own and share 160NC's (the owner: one design for the four).
    {"kodak_portra_160nc",    Edge135::Kodak, Edge120::Kodak, {1.0, 0.40, 0.26}, 5.3, false, "", false, true},
    {"kodak_portra_160vc",    Edge135::Kodak, Edge120::Kodak, {1.0, 0.40, 0.26}, 5.3, false, "", false, true},
    {"kodak_portra_400nc",    Edge135::Kodak, Edge120::Kodak, {1.0, 0.40, 0.26}, 5.3, false, "", false, true},
    {"kodak_portra_400vc",    Edge135::Kodak, Edge120::Kodak, {1.0, 0.40, 0.26}, 5.3, false, "", false, true},
    // E100: the 120 reference (white marks); no 135 reference, so its 135
    // layout stays Kodak's and is unverified.
    {"kodak_ektachrome_100",  Edge135::Kodak, Edge120::Kodak, {1.0, 0.62, 0.70}, 5.7, false, ""},
    // C200 (Fujicolor 200 since Kodak makes it): Kodak's layout and DX (it
    // reads back as Gold 200's part 1), in a regular weight; the 135 reference.
    {"fujifilm_c200",         Edge135::Kodak, Edge120::Kodak, {1.0, 0.33, 0.27}, 5.3, true, ""},
    // X-Tra 400: the 135 reference. Never made in 120.
    {"fujifilm_xtra_400",     Edge135::FujiNeg, Edge120::Fuji, {1.0, 0.72, 0.40}, 5.3, false, ""},
    // Pro 400H: the 120 reference (6x7). **No 135 reference**: its 135 edge
    // borrows X-Tra 400's (Fujifilm's own negative layout), unverified, and with
    // it the stripes; none on 120 (the 6x7 shows none).
    {"fujifilm_pro_400h",     Edge135::FujiNeg, Edge120::Fuji, {1.0, 0.51, 0.025}, 6.0, false, "EFCDCD"},
    // Provia 100F: RDPIII on both 135 and 120 (645).
    {"fujifilm_provia_100f",  Edge135::FujiSlide, Edge120::Fuji, {1.0, 0.10, 0.026}, 6.4, false, ""},
    // Velvia 100: the references are Velvia 50 (RVP50) on 135 and 120 (6x6);
    // the same maker's line, borrowed for Velvia 100.
    {"fujifilm_velvia_100",   Edge135::FujiSlide, Edge120::Fuji, {1.0, 0.20, 0.08}, 5.8, false, ""},
    // Vision3 250D: the 135 reference (5207). The other Vision3 stocks borrow
    // its layout (the same Eastman edge print, their own product number in
    // the host's text), unverified.
    // Tri-X 400 (400TX): the 135 and 120 (645) references. Kodak's layout on
    // both, no DX bars on 135 (none on the strip; `dx_extract_for` has no
    // row), and one emulsion, so the printer's light is the same in all three.
    {"kodak_tri_x_400",       Edge135::Kodak, Edge120::Kodak, {1.0, 1.0, 1.0}, 5.3, true, ""},
    // T-Max 100 (100TMX): the 135 and 120 (6x6) strips in research/B&W_Research/film.
    // Kodak's layout on both, in its bold weight ("7", "KODAK 100TMX"), and no
    // DX bars on the 135 strip, as on Tri-X.
    {"kodak_tmax_100",        Edge135::Kodak, Edge120::Kodak, {1.0, 1.0, 1.0}, 5.3, false, ""},
    // Neopan 100 Acros II: one 135 strip. Fujifilm's dots and no bars, the
    // number and "=> 1A" on the far band as its slides have them, so it takes
    // the slides' layout. Not matched to the strip: the name there is larger
    // (about 1.5 mm caps against the slides' 1.04) and the name's band shows
    // no number. **No 120 reference**: Fujifilm's 120 layout, unverified.
    {"fujifilm_neopan_acros_100_ii", Edge135::FujiSlide, Edge120::Fuji, {1.0, 1.0, 1.0}, 5.8, false, ""},
    // HP5 Plus: one 135 strip. **No 120 reference** (the sheet says only that
    // 120 is "edge numbered 1 to 19"): Kodak's 120 layout, unverified.
    // Two photographed strips (docs/FILM-EDGE-2.5.1.md). Approximate
    // neutral exposure as for HP5, with no transfer of bars or lot codes.
    {"ilford_fp4_plus_125", Edge135::FP4, Edge120::Kodak, {1.0, 1.0, 1.0}, 5.3, false, "", false, false, true, GuidePrint::Only135},
    {"ilford_delta_400", Edge135::Kodak, Edge120::Delta400, {1.0, 1.0, 1.0}, 5.3, false, "", false, false, true, GuidePrint::Only120},
    {"ilford_hp5_plus_400",   Edge135::Ilford, Edge120::Kodak, {1.0, 1.0, 1.0}, 5.3, false, ""},
    {"kodak_vision3_250d",    Edge135::Cine, Edge120::Kodak, {0.58, 0.60, 1.0}, 4.5, false, ""},
    {"kodak_vision3_50d",     Edge135::Cine, Edge120::Kodak, {0.58, 0.60, 1.0}, 4.5, false, ""},
    {"kodak_vision3_200t",    Edge135::Cine, Edge120::Kodak, {0.58, 0.60, 1.0}, 4.5, false, ""},
    {"kodak_vision3_500t",    Edge135::Cine, Edge120::Kodak, {0.58, 0.60, 1.0}, 4.5, false, ""},
    // CineStill 800T (Vision3 500T's emulsion, its own edge print): three 135
    // frames on two rolls and four 120 6x7 frames on two rolls, the owner's
    // screenshots (800t_sample_image/cinestill_800t_xiaohongshu/). Its print
    // reads yellow to orange: (1, .97, .35) clipped on one 135 scan, (1, .75,
    // .16) on the other, (1, .59-.83, .16-.22) on the 120 frames -- the
    // scanners' balance, not the film's; the middle of that is taken.
    {"cinestill_800t",        Edge135::CineStill, Edge120::CineStill, {1.0, 0.45, 0.0}, 6.0, false, ""},
    // FUJIFILM AF3-207U (2005), pp. 18–20, 79. Lettering in EdgeWords,
    // widths, dot faces and exposure from X-Tra 400 / Velvia 100. No
    // guessed DX, batch code or transfer to an undocumented gauge.
    {"fujifilm_pro_160s", Edge135::FujiNeg, Edge120::Fuji, {1.0, 0.72, 0.40}, 5.3, false, "", false, false, true, GuidePrint::Both},
    {"fujifilm_pro_160c", Edge135::FujiNeg, Edge120::Fuji, {1.0, 0.72, 0.40}, 5.3, false, "", false, false, true, GuidePrint::Both},
    {"fujifilm_npl_160", Edge135::FujiNeg, Edge120::Fuji, {1.0, 0.72, 0.40}, 5.3, false, "", false, false, true, GuidePrint::Only120},
    {"fujifilm_pro_800z", Edge135::FujiNeg, Edge120::Fuji, {1.0, 0.72, 0.40}, 5.3, false, "", false, false, true, GuidePrint::Both},
    {"fujifilm_superia_reala", Edge135::FujiNeg, Edge120::Fuji, {1.0, 0.72, 0.40}, 5.3, false, "", false, false, true, GuidePrint::Both},
    {"fujifilm_superia_100", Edge135::FujiNeg, Edge120::Fuji, {1.0, 0.72, 0.40}, 5.3, false, "", false, false, true, GuidePrint::Both},
    {"fujifilm_superia_200", Edge135::FujiNeg, Edge120::Fuji, {1.0, 0.72, 0.40}, 5.3, false, "", false, false, true, GuidePrint::Only135},
    {"fujifilm_true_definition_400", Edge135::FujiNeg, Edge120::Fuji, {1.0, 0.72, 0.40}, 5.3, false, "", false, false, true, GuidePrint::Only135},
    {"fujifilm_superia_xtra_800", Edge135::FujiNeg, Edge120::Fuji, {1.0, 0.72, 0.40}, 5.3, false, "", false, false, true, GuidePrint::Only135},
    {"fujifilm_neopan_400", Edge135::FujiSlide, Edge120::FujiDual, {1.0, 1.0, 1.0}, 5.8, false, "", false, false, true, GuidePrint::Only120},
    {"fujifilm_velvia_50", Edge135::FujiSlide, Edge120::FujiDual, {1.0, 0.20, 0.08}, 5.8, false, "", false, false, true, GuidePrint::Both},
    {"fujifilm_velvia_100f", Edge135::FujiSlide, Edge120::Fuji, {1.0, 0.20, 0.08}, 5.8, false, "", false, false, true, GuidePrint::Both},
    {"fujifilm_astia_100f", Edge135::FujiSlide, Edge120::Fuji, {1.0, 0.20, 0.08}, 5.8, false, "", false, false, true, GuidePrint::Both},
    {"fujifilm_provia_400f", Edge135::FujiSlide, Edge120::FujiDual, {1.0, 0.20, 0.08}, 5.8, false, "", false, false, true, GuidePrint::Both},
    {"fujifilm_64t_type_ii", Edge135::FujiSlide, Edge120::FujiDual, {1.0, 0.20, 0.08}, 5.8, false, "", false, false, true, GuidePrint::Both},
    {"fujifilm_sensia_100", Edge135::FujiSlide, Edge120::Fuji, {1.0, 0.20, 0.08}, 5.8, false, "", false, false, true, GuidePrint::Only135},
    {"fujifilm_sensia_200", Edge135::FujiSlide, Edge120::Fuji, {1.0, 0.20, 0.08}, 5.8, false, "", false, false, true, GuidePrint::Only135},
    {"fujifilm_sensia_400", Edge135::FujiSlide, Edge120::Fuji, {1.0, 0.20, 0.08}, 5.8, false, "", false, false, true, GuidePrint::Only135},
    // p.20 says 1600 in the table and S-1600 in the figure. Keep stripes only.
    {"fujifilm_superia_1600",       Edge135::FujiNeg, Edge120::Fuji, {1.0, 0.72, 0.40}, 5.3, false, "", false, false, false},
};
// Anything else -- Kodachrome, Verita, a stock added later -- has no
// reference, and no print: the film edge without the maker's marks (`print`). The layout and the
// colour below are Kodak's only so that the film's light has a value; nothing is drawn with them.
constexpr EdgeLook kEdgeLookDefault = {"", Edge135::Kodak, Edge120::Kodak, {1.0, 0.40, 0.26}, 5.3, false, "", false, false, false};
const EdgeLook& edge_look_for(const std::string& stock) {
    for (const EdgeLook& e : kEdgeLooks) if (stock == e.stock) return e;
    return kEdgeLookDefault;
}

// --- imprint drawing ops, in film millimetres (s along, t across, t down) ----
struct Op {
    enum Kind { Text, Poly, Circle } kind = Text;   // Circle: pts = {s, t}, radius = size_mm
    std::string text;
    const char* font = "HelveticaNeue-Bold";
    double size_mm = 1.0;       // font size (em), mm
    double s = 0, t = 0;        // baseline start (Text) in film mm
    double rot_deg = 0;         // about (s, t)
    double tracking_mm = 0;
    double skew = 0;            // horizontal shear (seven-segment slant)
    double hscale = 1.0;        // Text: glyphs widened along the baseline (Kodak's wide numerals)
    // Text: `hscale` widens the glyphs' shapes only -- CoreText places them at
    // their own advances, so widened letters close up on each other. With this
    // set the whole line is scaled, advances and tracking with it, and the
    // string is `hscale` times as long (Kodak 120's extended face).
    bool scale_advances = false;
    std::vector<double> pts;    // Poly: s0,t0,s1,t1,... in film mm
    double gain = 1.0;          // this mark's share of the group's exposure (printing variance)
};

struct Group {
    bool factory = true;
    std::vector<Op> ops;
    double exposure[3] = {0, 0, 0};   // raw exposure at full coverage, per layer
    double blur_mm = 0.0;
    // The camera's imprints (2026-11-10): light from the back scatters
    // in the base, so the mask is spread by a second, wider Gaussian carrying
    // this share of the light (the first, `blur_mm`, carries the rest). 0 on
    // the factory's print, whose path is what it always was.
    double tail_mm = 0.0, tail_w = 0.0;
};

// Seven segments, a b c d e f g, as the data back's LCD: glyph units, digit
// height 1, baseline at 0 (y up), no slant (the op carries the shear).
void seven_seg_polys(const std::string& text, double h, double s0, double t0, Op proto,
                     std::vector<Op>& out) {
    static const char* kSeg[10] = {"abcdef", "bc", "abged", "abgcd", "fgbc",
                                   "afgcd", "afgedc", "abc", "abcdefg", "abcdfg"};
    const double w = 0.52 * h, th = 0.14 * h;
    double x = 0.0;
    auto rect = [&](double x0, double y0, double ww, double hh) {
        Op op = proto;
        op.kind = Op::Poly;
        // (x, y) in glyph space with y up from the baseline; t grows downward.
        const double xs[4] = {x0, x0 + ww, x0 + ww, x0};
        const double ys[4] = {y0, y0, y0 + hh, y0 + hh};
        for (int k = 0; k < 4; ++k) {
            const double gx = xs[k] + proto.skew * ys[k];
            op.pts.push_back(s0 + gx);
            op.pts.push_back(t0 - ys[k]);
        }
        out.push_back(op);
    };
    for (char ch : text) {
        if (ch == ' ') { x += 0.45 * h; continue; }
        if (ch == '\'') { rect(x, 0.72 * h, th, 0.28 * h); x += 0.35 * h; continue; }
        if (ch < '0' || ch > '9') { x += 0.45 * h; continue; }
        const char* segs = kSeg[ch - '0'];
        const double gap = 0.6 * th;
        for (const char* p = segs; *p; ++p) {
            switch (*p) {
                case 'a': rect(x + gap, h - th, w - 2 * gap, th); break;
                case 'g': rect(x + gap, 0.5 * h - 0.5 * th, w - 2 * gap, th); break;
                case 'd': rect(x + gap, 0.0, w - 2 * gap, th); break;
                case 'f': rect(x, 0.5 * h + 0.3 * th, th, 0.5 * h - 0.9 * th); break;
                case 'b': rect(x + w - th, 0.5 * h + 0.3 * th, th, 0.5 * h - 0.9 * th); break;
                case 'e': rect(x, 0.6 * th, th, 0.5 * h - 0.9 * th); break;
                case 'c': rect(x + w - th, 0.6 * th, th, 0.5 * h - 0.9 * th); break;
            }
        }
        x += w + 0.28 * h;
    }
}

double seven_seg_width(const std::string& text, double h) {
    double x = 0.0;
    for (char ch : text) {
        if (ch == ' ') x += 0.45 * h;
        else if (ch == '\'') x += 0.35 * h;
        else x += 0.52 * h + 0.28 * h;
    }
    return std::max(0.0, x - 0.28 * h);
}

// A light's per-layer exposure weights through this film: sum(L * T * S_c) /
// sum(L_ref * S_c), then normalised so the largest layer is 1. `rear` zeroes
// the blue-sensitive layer (the yellow filter stops blue from the base side;
// RFC-031 §3.2). `guide` is RFC-031's orange light guide (absorbs 420-570 nm).
void light_weights(const Colour& colour, const Blob& blob, const Vec& sens, const std::string& ref,
                   double kelvin, bool guide, const double t_layer[3], double out[3]) {
    Vec L, Lref;
    std::string err;
    const auto& wl = colour.wavelengths();
    char name[32];
    std::snprintf(name, sizeof name, "BB%.0f", kelvin);
    if (!standard_illuminant(colour, blob, name, L, err) || !standard_illuminant(colour, blob, ref, Lref, err)) {
        out[0] = 1.0; out[1] = 0.5; out[2] = 0.0;   // never reached with shipped resources
        return;
    }
    double num[3] = {0, 0, 0}, den[3] = {0, 0, 0};
    for (size_t i = 0; i < wl.size(); ++i) {
        double f = 1.0;
        if (guide && wl[i] >= 420.0 && wl[i] <= 600.0) f = 1.0 - 0.95 * std::exp(-std::pow((wl[i] - 525.0) / 35.0, 2));
        for (int c = 0; c < 3; ++c) {
            const double s = sens[3 * i + size_t(c)];
            if (!std::isfinite(s)) continue;
            num[c] += L[i] * f * s;
            den[c] += Lref[i] * s;
        }
    }
    // The film's layers are (R, G, B)-sensitive in channel order 0, 1, 2.
    double m = 0.0;
    for (int c = 0; c < 3; ++c) {
        out[c] = den[c] > 0 ? t_layer[c] * num[c] / den[c] : 0.0;
        m = std::max(m, out[c]);
    }
    for (int c = 0; c < 3; ++c) out[c] = m > 0 ? out[c] / m : 0.0;
}


// The camera's imprint light (the date back, the MZ-S line): RFC-031's
// 2700 K LED behind the film through the orange guide, reaching the red- and
// green-sensitive layers through the base and not the blue one behind the
// yellow filter. Reconsidered 2026-11-10 against the owner's MZ-S strip and
// kept: through the guide the green layer gets enough that a dot's core
// over-exposes to yellow-orange (core g/r 0.70 at date_imprint_ev 5.5,
// strip 0.66) while its rim stays orange (0.51, strip 0.52). The leaks'
// daylight rear attenuation {1, 0.08, 0.003} stays red-orange (g/r 0.62 at
// +8 EV): too red for these cores.
void date_light(const Colour& colour, const Blob& blob, const Vec& sens, const std::string& ref, double out[3]) {
    const double t[3] = {1.0, kDateRearG, kDateRearB};
    light_weights(colour, blob, sens, ref, kDateKelvin, true, t, out);
}


// --- the gate's shape (RFC-032 §29) ------------------------------------------
// Each family is what the owner's reference scans show, measured on them
// (research/overscan/小红书找的参考, RFC-032 §29.1). Sides: t- and t+ run
// along the film edges, s- and s+ face the gaps between frames. Every number
// is a range the camera seed draws from: one body's gate is fixed, two bodies
// of one model differ.
void gate_shape(OverscanLayout& L, const std::string& family, bool perforated, Rng& rc) {
    // 6x8 back (measured on the owner's Mamiya 6x8 scan, 11.95 px/mm): the
    // gate is not centred on the film. Its ears reach to 1.17-1.34 mm from
    // the edge the stock name is printed on, and the middle of that side sits
    // back ~1.5 mm, at ~2.7 mm, so the edge print runs in the recess between
    // the ears and the ears' tops reach into its band. The other side keeps
    // ~4 mm of rebate.
    if (family == "shouldered") L.gate_t0 = rc.uni(1.10, 1.35) + (L.gate_t0 - 0.5 * (L.film_w - L.gate_across));
    const double s0 = L.gate_s0, t0 = L.gate_t0, GW = L.gate_along, GH = L.gate_across;
    auto quad = [&](std::initializer_list<double> pts, double round, double sign) {
        if (int(L.quads.size()) >= kMaxQuads) return;
        OverscanLayout::Quad q;
        int k = 0;
        for (double v : pts) q.pts[k++] = v;
        if (k == 6) { q.pts[6] = q.pts[4]; q.pts[7] = q.pts[5]; }   // a triangle (k == 4: an ellipse's cs, ct, rs, rt)
        q.round = round; q.sign = sign;
        L.quads.push_back(q);
    };
    // A cut along a film-edge side, between two ears at the corners: the side
    // stands `depth` proud of the opening. Its ends leave the gate's edge at
    // `ear_a` / `ear_b` mm from the corners and reach full depth `slope` mm
    // further in; `round` softens the inner bend. The slanted edges are
    // carried 1 mm past the gate's edge so the cut has no seam there.
    auto side_cut = [&](bool top, double ear_a, double ear_b, double depth, double slope, double round) {
        const double te = top ? t0 : t0 + GH, out = top ? -1.0 : 1.0;
        const double d_in = depth - round, ext = 1.0;
        const double k = slope / std::max(depth, 1e-3);         // mm along per mm across
        const double sa_in = s0 + ear_a + slope - round, sb_in = s0 + GW - ear_b - slope + round;
        const double sa_out = s0 + ear_a - k * ext + round, sb_out = s0 + GW - ear_b + k * ext - round;
        quad({sa_out, te + out * ext, sb_out, te + out * ext, sb_in, te - out * d_in, sa_in, te - out * d_in},
             round, -1.0);
    };
    // A band below an existing cut, `d0`..`d1` deep, whose ends slant from
    // (ear + a0) at d0 to (ear + a1) at d1: the second, shallower leg of a step.
    auto band_cut = [&](bool top, double ear_a, double ear_b, double d0, double d1, double a0, double a1) {
        const double te = top ? t0 : t0 + GH, out = top ? -1.0 : 1.0;
        quad({s0 + ear_a + a0, te - out * d0, s0 + GW - ear_b - a0, te - out * d0,
              s0 + GW - ear_b - a1, te - out * d1, s0 + ear_a + a1, te - out * d1}, 0.02, -1.0);
    };
    auto radii = [&](double lo, double hi) { for (double& r : L.gate_r) r = rc.uni(lo, hi); };

    L.gate_family = family;
    if (family == "rounded") {
        // 645 rangefinder (RF645): true radii, ~0.5 mm, a little different at each corner.
        const double r = rc.uni(0.42, 0.62);
        for (double& ri : L.gate_r) ri = std::max(0.2, r + rc.uni(-0.08, 0.08));
    } else if (family == "eared") {
        // 645 SLR (645N): both film-edge sides stand ~0.5 mm into the opening
        // between thin ears at the corners, joined by a long concave sweep.
        radii(0.02, 0.08);
        // Measured on the 645N reference: the side sits ~0.55 mm in, and its
        // ends sweep out to sharp tips at the corners over ~1.5-2 mm. The
        // sweep is a circular arc through the tip, tangent to the side at full
        // depth: radius R = (L^2 + depth^2) / (2 depth), centred outside the gate.
        for (bool top : {true, false}) {
            const double te = top ? t0 : t0 + GH, out = top ? -1.0 : 1.0;
            const double depth = rc.uni(0.48, 0.65);
            const double ea = rc.uni(0.0, 0.05), eb = rc.uni(0.0, 0.05);
            const double la = rc.uni(1.5, 2.2), lb = rc.uni(1.5, 2.2);
            quad({s0 + ea + la, te + out * 1.0, s0 + GW - eb - lb, te + out * 1.0,
                  s0 + GW - eb - lb, te - out * depth, s0 + ea + la, te - out * depth}, 0.0, -1.0);
            const double Ra = (la * la + depth * depth) / (2.0 * depth), Rb = (lb * lb + depth * depth) / (2.0 * depth);
            quad({s0 + ea + la, te + out * (Ra - depth), Ra, Ra}, 0.0, -2.0);
            quad({s0 + GW - eb - lb, te + out * (Rb - depth), Rb, Rb}, 0.0, -2.0);
        }
    } else if (family == "shouldered") {
        // The recess is a cut along the t- side between the ears: steep where
        // it leaves an ear (~0.35 of the depth in ~0.4 mm), then a long
        // shallow leg (the rest over ~2.2 mm). The other side is plain.
        radii(0.04, 0.12);
        // the ears' outer corners are worn round (~0.4 mm on the reference)
        L.gate_r[0] = rc.uni(0.28, 0.5);
        L.gate_r[1] = rc.uni(0.28, 0.5);
        const double ea = rc.uni(3.1, 3.8), eb = rc.uni(3.1, 3.8), depth = rc.uni(1.35, 1.6);
        const double steep = rc.uni(0.35, 0.45), knee = rc.uni(0.3, 0.4), leg = rc.uni(2.0, 2.6);
        side_cut(true, ea, eb, knee * depth, steep, 0.03);
        band_cut(true, ea, eb, knee * depth - 0.05, depth, steep - 0.03, steep + leg);
        L.top_recess = depth;
    } else if (family == "kicked") {
        // 6x6 insert: square corners; at two of them the film-edge side kicks
        // out ~0.2 mm over the last ~0.8 mm.
        radii(0.02, 0.10);
        const int first = int(rc.uni(0.0, 4.0)) % 4;
        for (int j = 0; j < 2; ++j) {
            const int c = (first + 2 * j + (rc.uni() < 0.3 ? 1 : 0)) % 4;
            const bool right = c == 1 || c == 2, bottom = c == 2 || c == 3;
            const double sc = right ? s0 + GW : s0, tc = bottom ? t0 + GH : t0;
            const double len = rc.uni(0.6, 1.0), kick = rc.uni(0.14, 0.26);
            const double dir = right ? -1.0 : 1.0, out = bottom ? 1.0 : -1.0;
            quad({sc + dir * len, tc - out * 0.05, sc, tc - out * 0.05, sc, tc + out * kick}, 0.01, 1.0);
        }
    } else {
        // square: 135 bodies, 6x7 and 6x9 rangefinders -- radii from a hair to ~0.3 mm.
        if (perforated) radii(0.10, 0.38); else radii(0.06, 0.32);
    }
    // Burrs and nicks: most gates have one or two, a tenth of a millimetre.
    const int nicks = int(rc.uni(0.0, 2.6));
    for (int k = 0; k < nicks; ++k) {
        const int side = int(rc.uni(0.0, 4.0)) % 4;
        const double sz = rc.uni(0.04, 0.12), pos = rc.uni(0.08, 0.92), sign = rc.uni() < 0.5 ? 1.0 : -1.0;
        double a0, b0, a1, b1, ax, bx;                  // base from (a0,b0) to (a1,b1), apex (ax, bx)
        if (side == 0 || side == 2) {
            const double te = side == 0 ? t0 : t0 + GH, out = (side == 0 ? -1.0 : 1.0) * sign;
            const double sc = s0 + pos * GW;
            a0 = sc - sz; b0 = te; a1 = sc + sz; b1 = te; ax = sc + rc.uni(-0.5, 0.5) * sz; bx = te + out * sz;
        } else {
            const double se = side == 3 ? s0 : s0 + GW, out = (side == 3 ? -1.0 : 1.0) * sign;
            const double tc = t0 + pos * GH;
            a0 = se; b0 = tc - sz; a1 = se; b1 = tc + sz; ax = se + out * sz; bx = tc + rc.uni(-0.5, 0.5) * sz;
        }
        quad({a0, b0, a1, b1, ax, bx}, 0.005, sign);
    }
    L.rough_amp = rc.uni(0.003, 0.009);
    L.rough_period = rc.uni(0.08, 0.20);
    L.rough_seed = uint32_t(rc.next() & 0xFFFFFFu);
}

// --- light leaks in the picture (API-SPEC §21.1) ----------------------
// The leak is the camera's: its seed is the body's bad seal -- the kind under
// `auto`, where along the film it lets light in, which long edge is nearer the
// gap, how wide and how lopsided the band is, its tilt, how much of the light
// lands on the emulsion side. The frame's seed decides whether this frame
// shows it (`rate`, weighted toward the roll's ends when the host sends the
// frame number), how strongly (+-1.5 EV) and a +-1.5 mm wobble. Streams of
// their own (camera 21, frame 22), so no other draw moves; `leak_seed` != 0
// seeds both instead (API-SPEC §21.8, 2026-11-15). Positions are in
// film mm against the layout's gate (`gate_s0`, `gate_along`, `film_w`),
// which with the film edge off is the nominal gate laid over the frame
// (`node_overscan`). Colour: daylight through the base (rear: the red-
// sensitive layer first, the green and blue ones attenuated) and on the
// emulsion (front: all three), through this film's own sensitivity.
//
// The leak's sizes in film mm are a 35 mm or 120 camera's. `leak_scale` is the
// one factor a smaller gauge's camera scales them by (the cine
// `small = min(1, 2 * mech)`, API-SPEC §24): 0.5 on Super 8, 0.7 on 16 mm, 1 on
// every other format, where nothing is multiplied. The edge burn scales with
// the film's own width instead.
double leak_scale(const Format* fmt) { return cine_small(find_cine(fmt)); }

bool leak_layout(OverscanLayout& L, const Params& params, const Format* fmt, const Colour& colour, const Blob& blob,
                 const Vec& sens, std::string& error) {
    const LeakParams& lk = params.film_render.leak;
    const OverscanParams& o = params.film_render.overscan;
    L.leak = OverscanLayout::BigLeak{};
    // API-SPEC §21.9 (2026-11-16): the edge burn is `leak_edge`, beside the
    // kind: on with any kind, or with none (`off`).
    const bool edge_on = lk.edge > 0.0;
    if (lk.kind == "off" && !edge_on) return true;
    if (lk.kind != "off" && lk.kind != "auto" && lk.kind != "band" && lk.kind != "wash" && lk.kind != "spot") {
        error = "leak: unknown kind '" + lk.kind + "' (off, auto, band, wash, spot)";
        return false;
    }
    const bool on120 = is_120(fmt);
    // API-SPEC §21.8 (2026-11-15): a spot is made on every format -- off 120 a
    // pinhole in the shutter curtain or a cracked back, smaller than the window
    // (below). It was refused off 120 until then.
    uint64_t cam = uint64_t(uint32_t(o.camera_seed)), frm = uint64_t(uint32_t(o.frame_seed));
    // `leak_seed` != 0 seeds both of the leak's streams from it, so where it
    // falls, its edge, width, tilt, shape, the +-1.5 EV jitter, the wobble and
    // whether it shows are all the seed's. Bit 31, which no camera or frame seed
    // has (both are 0..2^31-1), keeps its streams apart from every camera's.
    // 0: the camera's and the frame's streams, byte for byte as before. No
    // other stream reads it.
    if (lk.seed != 0) {
        cam = uint64_t(uint32_t(lk.seed)) | (uint64_t(1) << 31);
        frm = cam;
    } else if (lk.camera_seed >= 0 && lk.frame_seed >= 0) {
        // A saved camera leak replaces just streams 21 and 22, never the film edge.
        cam = uint64_t(lk.camera_seed);
        frm = uint64_t(lk.frame_seed);
    }
    Rng rc(stream(cam, kCamera, 21)), rf(stream(frm ^ (cam << 32), kFrame, 22));
    // Every camera draw, always, in one order: changing the kind moves nothing else.
    const double u_kind = rc.uni(), u_pos = rc.uni(), u_edge = rc.uni(), u_width = rc.uni(), u_asym = rc.uni();
    const double u_tilt = rc.uni(), u_front = rc.uni(), u_lambda = rc.uni(), u_dir = rc.uni(), u_len = rc.uni();
    const double u_spot_s = rc.uni(), u_spot_t = rc.uni(), u_spot_r = rc.uni();
    // The window's shape (2026-11-11): drawn after every draw above, so none of them moves.
    const double u_spot_scatter = rc.uni(), u_spot_aspect = rc.uni(), u_spot_angle = rc.uni();
    const double u_spot_rough = rc.uni(), u_spot_phase = rc.uni();
    // The edge burn's (API-SPEC §21.9, 2026-11-15): drawn after every draw
    // above, always, so none of them moves.
    const double u_eg_weak = rc.uni(), u_eg_len0 = rc.uni(), u_eg_len1 = rc.uni();
    const double u_eg_k1 = rc.uni(), u_eg_k2 = rc.uni();
    const double u_eg_ph0 = rc.uni(), u_eg_ph1 = rc.uni(), u_eg_ph2 = rc.uni(), u_eg_ph3 = rc.uni();
    const double u_eg_und0 = rc.uni(), u_eg_und1 = rc.uni(), u_eg_holes = rc.uni(), u_eg_front = rc.uni();
    const double u_show = rf.uni(), u_jit = rf.uni(), u_wob = rf.uni(), u_wob_t = rf.uni();
    // ...and the frame's: where this frame lies along the roll's pattern.
    const double u_eg_shift = rf.uni();

    // `auto` never picks the edge burn: it is `leak_edge`'s alone. `off`: no kind
    // (the edge burn alone).
    int kind = lk.kind == "band" ? 1 : lk.kind == "wash" ? 2 : lk.kind == "spot" ? 3 : 0;
    if (kind == 0 && lk.kind == "auto") kind = on120 ? (u_kind < 0.55 ? 1 : u_kind < 0.85 ? 2 : 3) : (u_kind < 0.65 ? 1 : 2);
    // Whether this frame shows it. The roll weighting (UNCONFIRMED shape):
    // loading leaks frames 0-2, the cassette window 33 on; only with a number.
    const int n = o.frame_number;
    const double roll_w = n <= 0 ? 1.0 : n <= 2 ? 4.0 : n >= 33 ? 3.0 : 1.0;
    if (!(u_show < std::min(1.0, std::clamp(lk.rate, 0.0, 1.0) * roll_w))) return true;

    OverscanLayout::BigLeak& b = L.leak;
    b.kind = kind;
    if (kind > 0) b.amp = std::clamp(lk.amount, 0.0, 4.0) * kMidGrey * std::pow(2.0, kLeakEv0 + (2.0 * u_jit - 1.0) * 1.5);
    if (!(b.amp > 0.0)) b.kind = 0;
    // The edge burn's peak: `leak_edge` on the same scale and the same frame's
    // jitter as the kind's (so `off` + `leak_edge` a is, to the bit, what
    // `leak_kind = edge` at amount a was on 2026-11-15).
    if (edge_on) b.e_amp = std::clamp(lk.edge, 0.0, 4.0) * kMidGrey * std::pow(2.0, kLeakEv0 + (2.0 * u_jit - 1.0) * 1.5);
    if (!(b.e_amp > 0.0)) b.e_amp = 0.0;
    if (b.kind == 0 && b.e_amp == 0.0) return true;
    const double W = L.film_w, along = L.gate_along + L.pair_adv, s_mid = L.gate_s0 + 0.5 * along;
    const double small = leak_scale(fmt);
    const Cine* cine = find_cine(fmt);
    // API-SPEC §24: on a cine gauge the wobble, the band's
    // width and the wash's length are the camera's, at its scale; multiplied
    // only there, so no other format's arithmetic changes.
    double wob = (2.0 * u_wob - 1.0) * 1.5;
    if (cine) wob *= small;
    b.edge = u_edge < 0.5 ? 0 : 1;
    // Brighter at one long edge but across the whole width (both references):
    // the decay length is about the film's width.
    b.lambda = (0.45 + 0.65 * u_lambda) * W;
    b.tilt = std::tan((2.0 * u_tilt - 1.0) * 6.0 * M_PI / 180.0);
    const double camera_front = kind == 1 ? 0.3 + 0.4 * u_front : 0.0;
    b.front = lk.front >= 0.0 ? std::clamp(lk.front, 0.0, 1.0) : camera_front;
    // the edge burn's own: `leak_front` when sent (it is every part's), else the camera's 0-0.1
    b.e_front = lk.front >= 0.0 ? std::clamp(lk.front, 0.0, 1.0) : kEdgeFront0 + kEdgeFrontSpan * u_eg_front;
    if (kind == 1) {
        // A band across the film (the hinge or latch seal): 5-14 mm along
        // (references 10.7 and 7.6), one flank soft and long (the red fringe,
        // ~5 mm on the Portra strip), the other short (~1.6 mm). Its centre
        // within the gate's middle 90 %, so a leak turned on is seen.
        double width = 5.0 + 9.0 * u_width;
        if (cine) width *= small;
        const double asym = 0.2 + 0.6 * u_asym;
        b.sc = s_mid + (2.0 * u_pos - 1.0) * 0.45 * along + wob;
        b.sig_a = 0.5 * asym * width;
        b.sig_b = 0.5 * (1.0 - asym) * width;
        b.dir = u_dir < 0.5 ? -1.0 : 1.0;
        b.core = 0.12 * width;
    } else if (kind == 2) {
        // A graded wash along the film from one end of the frame (the back
        // opened, the roll's ends), falling by e in 3.5-6.5 mm. Full_roll #2
        // climbs from its picture to yellow-orange in ~21 mm: on Portra 400 /
        // Supra Endura that is amount ~0.1 to ~4 of the leak's own hue walk,
        // ~6 stops, so ~5 mm an e. (Until 2026-11-11 this was 8-25 mm, the
        // visible span read as the e-length: at 2^6 over grey a leak is seen
        // ~6.5 e-lengths out, so a wash flooded the frame at amount 1.)
        b.dir = u_dir < 0.5 ? 1.0 : -1.0;
        b.sc = (b.dir > 0 ? L.gate_s0 : L.gate_s0 + along) + wob;
        b.len = 3.5 + 3.0 * u_len;
        if (cine) b.len *= small;
    } else if (kind == 3) {
        // The 120 window: light through the red window and the backing paper
        // behind it. The window's image, 2-4.5 mm across its radius, oval
        // (aspect 0.8-1), its edge straying 14-28 % from a circle (the window's
        // cut and the paper's fibres); hot inside, 2^3 over the leak's peak, so
        // through the film's own sensitivity it goes past red to yellow; and
        // the paper's scatter around it, 2^-3 of the peak at the edge, falling
        // by e in 1-2.5 mm (2026-11-11; it was one round Gaussian, 3-8 mm, at
        // the peak, which printed as a flat disc ~20 mm across).
        //
        // Off 120 (API-SPEC §21.8, 2026-11-15): a pinhole in the shutter
        // curtain or a cracked back, smaller than the window -- 1.5-3.5 mm
        // across its radius (UNCONFIRMED: a first pass, the owner has not
        // judged it), at the camera's scale (`leak_scale`),
        // its scatter and its wobble too. Its centre across the film is in the
        // gate's middle 40 % (0.3-0.7 of `gate_across` from `gate_t0`), so it
        // stays inside the gate and off the perforation rows. The same camera
        // draws as the window's, read through other ranges: a spot off 120 was
        // refused before, so no render that was made moves.
        b.sc = s_mid + (2.0 * u_spot_s - 1.0) * 0.35 * along + wob;
        if (on120) {
            b.st = (0.25 + 0.5 * u_spot_t) * W + (2.0 * u_wob_t - 1.0) * 1.5;
            b.len = 2.0 + 2.5 * u_spot_r;
            b.sig_a = 1.0 + 1.5 * u_spot_scatter;   // the scatter's e-length, mm
        } else {
            b.st = L.gate_t0 + (0.3 + 0.4 * u_spot_t) * L.gate_across + (2.0 * u_wob_t - 1.0) * 1.5 * small;
            b.len = (1.5 + 2.0 * u_spot_r) * small;
            b.sig_a = (1.0 + 1.5 * u_spot_scatter) * small;
        }
        b.sig_b = 0.8 + 0.2 * u_spot_aspect;    // the window's aspect
        b.tilt = M_PI * u_spot_angle;           // its orientation, radians
        b.core = 0.14 + 0.14 * u_spot_rough;    // its edge's departure from a circle
        b.dir = u_spot_phase;                   // the edge's phases
    }
    if (b.e_amp > 0.0) {
        // The edge burn (API-SPEC §21.9): a loosely wound roll -- light past the
        // spool's flanges (120, under the backing paper) or the cassette's felt
        // lip (135) creeps in along BOTH long edges, mostly between the paper
        // and the film's base (rear light: red first), a little on the emulsion
        // right at the edge (front: the burnt yellow-white rim). Continuous along
        // the whole film -- rebate, edge print, gate and the neighbours -- since
        // the roll, not the gate, shadows it. Each edge its own strength and
        // depth; its inner boundary undulates slowly along the film (two waves,
        // the camera's), and so does its strength. The depth scales with the
        // film's width (a fat roll's gap opens with the flange), so a 135 burn
        // is 35/61 of a 120 one. On a perforated film the holes' cut walls let
        // the same light in too, so it lies on the hole rows and between the
        // holes. Fitted by eye against the owner's one sample (a 645 frame,
        // HARMAN, research/467641ad...jpg), 2026-11-15.
        const double weak = std::pow(2.0, -(kEdgeWeak0 + kEdgeWeakSpan * u_eg_weak));
        b.e_str[b.edge] = kEdgeBoost;
        b.e_str[1 - b.edge] = kEdgeBoost * weak;
        b.e_len[0] = kEdgeLen * W * (0.75 + 0.5 * u_eg_len0);
        b.e_len[1] = kEdgeLen * W * (0.75 + 0.5 * u_eg_len1);
        b.e_und[0] = kEdgeUnd0 + kEdgeUndSpan * u_eg_und0;
        b.e_und[1] = kEdgeUnd0 + kEdgeUndSpan * u_eg_und1;
        // Wavelengths along the film, at the film's width's scale too.
        const double gauge = W / 61.0;
        b.e_k[0] = 2.0 * M_PI / ((kEdgeWave1Lo + (kEdgeWave1Hi - kEdgeWave1Lo) * u_eg_k1) * gauge);
        b.e_k[1] = 2.0 * M_PI / ((kEdgeWave2Lo + (kEdgeWave2Hi - kEdgeWave2Lo) * u_eg_k2) * gauge);
        const double ph[4] = {u_eg_ph0, u_eg_ph1, u_eg_ph2, u_eg_ph3};
        for (int k = 0; k < 4; ++k) b.e_ph[k] = 2.0 * M_PI * ph[k];
        b.e_jit = kEdgeJit;
        b.e_core = kEdgeCore;
        // The frame's place on the roll: a frame further on sees another stretch
        // of the same pattern (the frame's own draw, over 300 mm of film).
        b.e_shift = 300.0 * u_eg_shift;
        // The holes: the layout's own when it has them (135, ks65 on 120, a cine
        // gauge's); with the film edge off, a perforated format's 135 rows (2.00 +
        // 2.80 mm) or a cine gauge's own (API-SPEC §24) -- and on a gauge with one
        // row (Super 8, 16 mm) that row's edge only (`perf_rows`, the kernel's).
        if (L.holes || fmt->perforated || cine) {
            const double p0 = L.holes ? L.perf_edge : cine ? cine->hole_edge : 2.00;
            const double ph_ = L.holes ? L.perf_h : cine ? cine->hole_across : 2.80;
            b.e_p0 = p0;
            b.e_p1 = p0 + ph_;
            b.e_pa = kEdgeHoles0 + kEdgeHolesSpan * u_eg_holes;
            if (cine) L.perf_rows = cine->rows;
        }
    }
    const std::string& ref = params.film.info.reference_illuminant;
    const double rear[3] = {1.0, kLeakRearG, kLeakRearB}, front[3] = {1.0, 1.0, 1.0};
    light_weights(colour, blob, sens, ref, 5500.0, false, rear, L.leak_rear_rgb);
    light_weights(colour, blob, sens, ref, 5500.0, false, front, L.leak_front_rgb);
    (void)error;
    return true;
}

}  // namespace

// ---------------------------------------------------------------------------
// Layout: every random choice, once per run, from the seeds.
// ---------------------------------------------------------------------------
bool Pipeline::overscan_wanted() const {
    return params_.film_render.overscan.active && !patching_;
}

double Pipeline::overscan_gate_long_mm() const {
    const Format* f = find_format(params_.film_render.overscan.format);
    // A half-frame pair: the input carries both pictures, the second one
    // advance along, so its long edge is the gate and the advance together.
    if (f && params_.film_render.overscan.pair) return f->along + kPairAdvanceMM;
    return f ? std::max(f->across, f->along) : params_.camera.film_format_mm;
}

void Pipeline::overscan_frame(uint32_t& frame_w, uint32_t& frame_h) const {
    const bool laid = overscan_wanted() && overscan_.valid;
    frame_w = laid ? overscan_.frame_w : 0;
    frame_h = laid ? overscan_.frame_h : 0;
}

bool Pipeline::set_overscan_frame(uint32_t frame_w, uint32_t frame_h, std::string& error) {
    if (!overscan_wanted() || frame_w == 0 || frame_h == 0) return true;
    if (overscan_.valid && overscan_.frame_w == frame_w && overscan_.frame_h == frame_h &&
        overscan_.px == pixel_size_um_ / 1000.0) return true;
    return overscan_layout(frame_w, frame_h, error);
}

bool Pipeline::overscan_layout(uint32_t frame_w, uint32_t frame_h, std::string& error) {
    const OverscanParams& o = params_.film_render.overscan;
    const Format* fmt = find_format(o.format);
    if (!fmt) { error = "overscan: unknown format '" + o.format + "' (" + kFormatNames + ")"; return false; }
    if (o.mode != "strip" && o.mode != "filed") { error = "overscan: unknown mode '" + o.mode + "' (strip, filed)"; return false; }
    bool family_ok = o.gate == "auto";
    for (const char* f : kGateFamilies) family_ok = family_ok || o.gate == f;
    if (!family_ok) { error = "overscan: unknown gate '" + o.gate + "' (auto, square, rounded, eared, shouldered, kicked)"; return false; }
    if (o.holes != "white" && o.holes != "black") { error = "overscan: unknown holes '" + o.holes + "' (white, black)"; return false; }
    if (o.carrier != "none" && o.carrier != "black" && o.carrier != "open") {
        error = "overscan: unknown carrier '" + o.carrier + "' (none, black, open)";
        return false;
    }
    if (o.perforation != "none" && o.perforation != "ks65") {
        error = "overscan: unknown perforation '" + o.perforation + "' (none, ks65)";
        return false;
    }
    const bool ks65 = o.perforation == "ks65";
    if (ks65 && !is_120(fmt)) {
        error = "overscan: perforation 'ks65' is 120 cut from 65 mm cine film; it needs a 120 format, and a 135 format "
                "sets its own holes (overscan_format = '" + o.format + "')";
        return false;
    }
    if (params_.settings.striped) {
        error = "overscan: not supported by the striped executor yet (RFC-032 §27); render with striped = false";
        return false;
    }
    // The frame is the gate: its long edge is the format's, and its shape has
    // to be the gate's, either way up. Any other shape was laid out as if it
    // were, and the picture was cut by the film's width.
    {
        const bool pair = o.pair;
        if (pair && std::string(fmt->name) != "135_half") {
            error = "overscan: a pair is two half frames; overscan_pair needs overscan_format = 135_half";
            return false;
        }
        const double gate_long = pair ? fmt->along + kPairAdvanceMM : std::max(fmt->along, fmt->across);
        const double gate_short = pair ? fmt->across : std::min(fmt->along, fmt->across);
        const double frame_long = std::max(frame_w, frame_h), frame_short = std::max(1u, std::min(frame_w, frame_h));
        const double ratio = (frame_long / frame_short) / (gate_long / gate_short);
        if (std::fabs(ratio - 1.0) > 0.05) {
            char buf[160];
            std::snprintf(buf, sizeof buf, "overscan: a %u x %u frame is not the %s gate's shape (%g x %g); crop the picture to the gate first",
                          frame_w, frame_h, fmt->name, gate_long, gate_short);
            error = buf;
            return false;
        }
    }
    OverscanLayout& L = overscan_;
    L = OverscanLayout{};
    L.format = fmt->name;
    const Cine* cine = find_cine(fmt);                     // API-SPEC §24; null on every other format
    const double small = cine_small(cine);
    L.px = pixel_size_um_ / 1000.0;
    L.frame_w = frame_w;
    L.frame_h = frame_h;
    const double img_w = frame_w * L.px, img_h = frame_h * L.px;
    // The film runs along the image axis whose size is *not* the format's
    // across-the-film size: a portrait 135 frame, a landscape 645, a portrait
    // 6x7 all run vertically. Square frames run horizontally.
    L.vertical = std::fabs(img_w - fmt->across) < std::fabs(img_h - fmt->across) && std::fabs(img_w - img_h) > 1e-6;
    L.gate_along = L.vertical ? img_h : img_w;
    if (o.pair) {
        // Held level the two frames sit side by side; with the camera turned
        // the film runs down the picture and they sit one above the other.
        // Either way the first picture is at the start of the frame.
        L.pair_adv = kPairAdvanceMM;
        L.gate_along -= L.pair_adv;
    }
    L.gate_across = L.vertical ? img_w : img_h;

    const uint64_t cam = uint64_t(uint32_t(o.camera_seed)), frm = uint64_t(uint32_t(o.frame_seed));
    Rng rc(stream(cam, kCamera, 1)), rf(stream(frm ^ (cam << 32), kFrame, 1));

    // --- film and gate ---------------------------------------------------
    // Camera centring + weave. A 120 gate sits up to ~0.5 mm off the film's
    // middle (reference_film/120: rebates of 2.26/3.28, 2.48/2.60, 2.51/2.99,
    // 2.4/3.1 and 1.9/2.64 mm); a 135 gate is held by the perforations, and a
    // cine gate by its pins (`film_and_gate`).
    film_and_gate(fmt, cine, L.gate_across, rc, rf, L.film_w, L.gate_t0);
    L.gate_s0 = 0.0;
    for (int side = 0; side < 4; ++side)
        for (int k = 0; k < 3; ++k) {
            L.wob_a[side][k] = rc.normal() * 0.012 / double(k + 1);
            L.wob_ph[side][k] = rc.uni(0.0, 2.0 * M_PI);
        }
    // The gate sits a fraction of a millimetre in front of the emulsion; its
    // shadow's radius is gap / (2 N). EXIF gives N; f/5.6 when unknown.
    double gate_gap = rc.uni(0.18, 0.40);
    if (cine) gate_gap *= cine->mech;                      // a cine gate sits closer to its film
    const double N = o.f_number > 0.5 ? o.f_number : 5.6;
    L.penumbra = gate_gap / (2.0 * N);

    // --- the gate's shape: its own stream, so a new family never moves the
    // fog, the perforation phase or anything else this camera already draws.
    {
        Rng rg(stream(cam, kCamera, 2));
        std::string family = o.gate;
        if (family == "auto") {
            std::vector<std::string> fams;
            std::string cur;
            for (const char* c = fmt->families;; ++c) {
                if (*c == ' ' || *c == 0) { if (!cur.empty()) fams.push_back(cur); cur.clear(); if (!*c) break; }
                else cur += *c;
            }
            family = fams[size_t(rg.uni(0.0, double(fams.size()))) % fams.size()];
        }
        gate_shape(L, family, fmt->perforated, rg);
        if (cine) {
            // A machined aperture plate at the gauge's own scale: the family's radii, roughness and
            // edge wobble times `mech` (Super 8's rounded 0.42-0.62 mm become 0.105-0.155, SMPTE's
            // 0.13; a still camera's 12 um wobble). Its nicks are drawn and kept on
            // 35 and 65 mm; on a gauge under 35 mm they would be most of a corner, so Super 8 and
            // 16 mm have none (the draws are made all the same).
            for (double& r : L.gate_r) r *= cine->mech;
            L.rough_amp *= cine->mech;
            if (cine->mech < 0.5) L.quads.clear();
            for (auto& side : L.wob_a) for (double& a : side) a *= cine->mech;
        }
    }
    L.holes_light = o.holes == "white";
    L.carrier_open = o.carrier == "open";
    L.carrier_none = o.carrier == "none";

    // --- perforations (135): the frame's place on the grid is the camera's,
    // the advance error is the frame's; sprocket-locked, so it is small.
    L.perforated = fmt->perforated;
    if (L.perforated) {
        L.perf_pitch = 4.75; L.perf_w = 1.98; L.perf_h = 2.80; L.perf_edge = 2.00; L.perf_r = 0.50;
        // A properly behaved camera (owner, 2026-10-03): the frame sits on the
        // perforation grid so the edge print falls inside it -- on Gold 200 and
        // Portra 800 the full-frame number ends at the frame's right edge
        // (perf_phase -3.2) and the name starts 6 mm in. Drawn within +-0.7 mm
        // of that, not across the whole pitch; the advance error stays the frame's.
        L.perf_phase = std::clamp(-3.3 + rc.uni(-0.7, 0.7) + rf.normal() * 0.08, -4.1, -2.6);
        // The Sprocket Rocket winds to a dot in a window, not to a pawl: where
        // its frame lands on the perforations is the frame's, over the whole
        // pitch (API-SPEC §21.4). Its own stream; the draws above are made all the same.
        if (std::strcmp(fmt->name, "135_sprocket") == 0) {
            Rng rs(stream(frm ^ (cam << 32), kFrame, 26));
            L.perf_phase = -rs.uni(0.0, L.perf_pitch);
        }
    }
    L.holes = L.perforated;
    if (cine) {
        // API-SPEC §24: the cine film's own holes, sprocket-locked: the camera's pins hold the frame on
        // them, so the frame line falls midway between two holes (an even count a frame), the hole is
        // centred on the frame (Super 8) or on the frame line (16 mm, `at_line`), give or take the
        // camera's registration (camera 29) and this frame's advance (frame 30). The neighbours, the
        // same picture again, each one advance away with its own error. Streams of their own, after
        // every draw above: nothing else moves.
        Rng rk(stream(cam, kCamera, 29)), rn(stream(frm ^ (cam << 32), kFrame, 30));
        L.holes = true;
        L.cine = true;
        L.perf_pitch = cine->pitch; L.perf_w = cine->hole_along; L.perf_h = cine->hole_across;
        L.perf_edge = cine->hole_edge; L.perf_r = cine->hole_r;
        L.perf_shape = cine->shape; L.perf_rows = cine->rows;
        L.perf_rmin = cine->r_min; L.perf_rmax = cine->r_max; L.perf_jit = cine->jit;
        const double reg = rk.uni(-cine->reg, cine->reg), jitter = rn.normal() * cine->adv_err;
        const double centre = L.gate_s0 + 0.5 * L.gate_along;
        const bool line = cine->at_line || cine->perfs % 2 == 0;
        L.perf_phase = centre - 0.5 * cine->hole_along + (line ? 0.5 * cine->pitch : 0.0) + reg + jitter;
        const double adv = cine->perfs * cine->pitch;
        L.nb_prev = adv + rn.normal() * cine->adv_err;
        L.nb_next = adv + rn.normal() * cine->adv_err;
        if (cine->single_frame) { L.nb_prev = 0.0; L.nb_next = 0.0; }   // drawn, so the stream is as before
    }
    if (ks65) {
        // API-SPEC §21.3: 65 mm KS holes, whole, on both edges of the slit film.
        // 120 is not sprocket-locked, so the phase is the frame's; the
        // slitter's wander shifts both rows alike and is the camera's (one
        // roll per camera, as the engine treats the machine). Streams of their
        // own, so every draw a 120 frame already makes stays where it is.
        L.holes = true;
        L.perf_pitch = kKsPitch; L.perf_w = kKsAlong; L.perf_h = kKsAcross; L.perf_edge = kKsEdge; L.perf_r = kKsRadius;
        Rng rk(stream(cam, kCamera, 23)), rp(stream(frm ^ (cam << 32), kFrame, 24));
        L.perf_dt = rk.uni(-0.25, 0.25);
        L.perf_phase = -rp.uni(0.0, kKsPitch);
    }

    // --- canvas ------------------------------------------------------------
    double margin_along, t_lo, t_hi;
    if (o.mode == "strip") {
        // 135 full frame advances 8 perforations (38 mm) for a 36 mm gate: ~1 mm
        // a side shows. Half frame advances 4 (19 mm) for 18 mm: ~0.5 mm a side.
        margin_along = fmt->perforated ? (fmt->along < 20.0 ? rc.uni(0.40, 0.50) : rc.uni(0.75, 0.95))
                                       : rc.uni(1.3, 2.1) + rf.uni(-0.25, 0.25);
        // With a carrier the scan reaches past the film's long edges and shows
        // it there (answer sheet C2): nothing printed on the film can be cut
        // at any length or tilt, and no sliver of the holes' light shows past
        // the edge. With none (the default) the canvas is the film's width and
        // nothing else: where the scan's tilt carries a corner of it past the
        // film's edge the film is drawn on (overscan.metal), so there is no
        // band and no wedge of anything that is not film. Fixed either way, so
        // every frame's canvas is the same size.
        const double reach = L.carrier_none ? 0.0 : kCarrierMM;
        t_lo = -reach; t_hi = L.film_w + reach;
    } else {
        margin_along = 0.9 + rf.uni(-0.1, 0.1);
        t_lo = L.gate_t0 - 1.1; t_hi = L.gate_t0 + L.gate_across + 1.1;
    }
    if (cine) {
        // The frame and a sliver of each neighbour, the canvas at the gauge's named aspect (Super 8 3:2,
        // 16 mm 16:9); a single-frame gauge's canvas is one frame's advance, the frame line split
        // between its two ends (the owner, 2026-11-12). The draws above are made.
        const bool long_across = fmt->across > fmt->along;
        const double canvas_along = cine->single_frame ? cine->perfs * cine->pitch
                                  : long_across ? L.film_w * cine->aspect_short / cine->aspect_long
                                                : L.film_w * cine->aspect_long / cine->aspect_short;
        margin_along = std::max(0.0, 0.5 * (canvas_along - L.gate_along));
    }
    const uint32_t m_px = uint32_t(std::lround(margin_along / L.px));
    const uint32_t along_px = uint32_t(L.vertical ? frame_h : frame_w) + 2 * m_px;
    const uint32_t across_px = uint32_t(std::lround((t_hi - t_lo) / L.px));
    L.canvas_w = L.vertical ? across_px : along_px;
    L.canvas_h = L.vertical ? along_px : across_px;
    // Snap the across origin so the gate lands on pixel boundaries: with no
    // scan rotation the frame is copied, not resampled.
    const double t_origin = L.gate_t0 - std::round((L.gate_t0 - t_lo) / L.px) * L.px;
    const double s_origin = -double(m_px) * L.px;

    // --- scan registration (per frame): the whole film sits a hair off square.
    // Capped by how far it moves the film's ends, not by an angle (C4): 0.27 mm,
    // the most 6x9 reached at 0.35 degrees. Every format up to 6x9 keeps its
    // 0.35; 6x12 is held to 0.27 and 6x17 to 0.18 -- a long strip in a holder
    // does not sit like a wedge.
    const double half_along = 0.5 * along_px * L.px;
    const double tilt_lim = std::min(0.35, std::asin(std::min(1.0, 0.27 / half_along)) * 180.0 / M_PI);
    L.scan_rot = std::clamp(rf.normal() * 0.14, -tilt_lim, tilt_lim) * M_PI / 180.0;
    double ds = rf.normal() * 0.08, dt = rf.normal() * 0.06;
    if (cine) { ds *= small; dt *= small; }
    const double cu = 0.5 * L.canvas_w * L.px, cv = 0.5 * L.canvas_h * L.px;
    const double c = std::cos(L.scan_rot), sn = std::sin(L.scan_rot);
    // canvas (u, v) -> film (s, t): the scan rotation R, then for a vertical film
    // a quarter turn (s = v, t = -u). A rotation, never a reflection -- a swap
    // of axes would mirror the edge print (it did, once: RFC-032 §27).
    if (!L.vertical) { L.A[0] = c; L.A[1] = -sn; L.A[2] = sn; L.A[3] = c; }
    else             { L.A[0] = sn; L.A[1] = c; L.A[2] = -c; L.A[3] = sn; }
    L.cu = cu; L.cv = cv;
    const double along_c = s_origin + 0.5 * along_px * L.px, across_c = t_origin + 0.5 * across_px * L.px;
    L.cs = along_c + ds;
    L.ct = across_c + dt;

    // --- fog and leaks: the spool's light at the long edges ------------------
    // Edge fog at the very edge, in EV over 18 % grey at fog = 1. A print only
    // leaves its black once the negative has mid-grey-like exposure, so the
    // brown, lifted edges of real overscans (IMG_6472/6474) need about this
    // much; measured by sweeping it (RFC-032 §27).
    const double fog_ev_edge = 0.3;
    L.fog_amp = o.fog > 0 ? o.fog * kMidGrey * std::pow(2.0, fog_ev_edge + rc.uni(-0.4, 0.4)) : 0.0;
    // 135 fogs from the cassette lips (light piping in the base); 120 from the
    // backing paper's edges, which reaches across the whole rebate band.
    L.fog_width = fmt->perforated ? rc.uni(0.8, 1.8) : rc.uni(1.2, 2.6);
    if (cine) L.fog_width = (0.8 + (L.fog_width - 1.2) * (1.0 / 1.4)) * small;   // a perforated film's 0.8-1.8 mm, at its scale
    // Gate flare (the gate's bevel), camera-dependent.
    L.flare_amp = rc.uni(0.10, 0.35);
    L.flare_width = rc.uni(0.03, 0.08);
    L.fog_seed = uint32_t(rf.next() & 0xFFFFFFu);
    L.fog_period = rc.uni(5.0, 11.0);
    // A count per length of film (C6): the same up to 6x9's canvas, more on a
    // longer one, so 171 mm of film is not as clean as 88.
    const double leak_len = std::max(1.0, along_px * L.px / 90.0);
    const int n_leaks = o.leaks > 0 ? std::min(kMaxLeaks, int(std::lround(std::min(6.0, 1.0 + 2.0 * o.leaks) * leak_len))) : 0;
    const int leak_side = rc.uni() < 0.5 ? 0 : 1;
    const double s_lo = s_origin, s_hi = s_origin + along_px * L.px;
    for (int k = 0; k < n_leaks; ++k) {
        OverscanLayout::Leak lk;
        lk.s = rf.uni(s_lo, s_hi);
        lk.side = (rf.uni() < 0.8) ? leak_side : 1 - leak_side;
        lk.amp = o.leaks * kMidGrey * std::pow(2.0, rf.uni(0.5, 2.5));
        lk.sig_s = rf.uni(1.2, 4.0);
        lk.sig_t = rf.uni(0.4, 1.3);
        if (cine) { lk.sig_s *= small; lk.sig_t *= small; }
        L.leaks.push_back(lk);
    }

    // --- light colours, through this film's own sensitivity ----------------
    const std::string& ref = params_.film.info.reference_illuminant;
    const double front[3] = {1.0, 1.0, 1.0};
    const double* edge_t = edge_look_for(params_.film.info.stock).layer;   // the maker's edge printer
    light_weights(*colour_, *blob_, film_sensitivity_edge_, ref, 2800.0, false, front, L.fog_rgb);
    date_light(*colour_, *blob_, film_sensitivity_edge_, ref, L.date_rgb);
    light_weights(*colour_, *blob_, film_sensitivity_edge_, ref, 4500.0, false, edge_t, L.edge_rgb);
    // Fujifilm's red and green factory edge stripes: one layer each (green-
    // sensitive for the green line, red-sensitive for the red), on every 135-
    // gauge format (135, half, XPan, 135_sprocket) for a Fujifilm negative's edge
    // (`edge_stripes_135`; API-SPEC §21.4; the owner, 2026-11-11).
    const EdgeLook& striped = edge_look_for(params_.film.info.stock);
    if (fmt->perforated && edge_stripes_135(striped.k135, striped.stripes)) {
        const double g_t[3] = {0.0, 1.0, 0.0}, r_t[3] = {1.0, 0.0, 0.0};
        L.stripes = true;
        light_weights(*colour_, *blob_, film_sensitivity_edge_, ref, 4500.0, false, g_t, L.stripe_g_rgb);
        light_weights(*colour_, *blob_, film_sensitivity_edge_, ref, 4500.0, false, r_t, L.stripe_r_rgb);
    }
    // API-SPEC §21.4: the lens's falloff over the picture, cos^n with n the
    // camera's (3.8-4.2, about cos^4), times `falloff`.
    if (o.falloff > 0.0) {
        Rng rn(stream(cam, kCamera, 25));
        L.falloff = std::clamp(o.falloff, 0.0, 1.5);
        L.falloff_f = normal_lens_mm(fmt->name);
        L.falloff_n = rn.uni(3.8, 4.2);
    }
    // API-SPEC §21.1: a leak in the picture, on this layout's gate.
    if (!leak_layout(L, params_, fmt, *colour_, *blob_, film_sensitivity_edge_, error)) return false;

    // --- the hole: the cmy that cancels this film's base (least squares) ----
    {
        const Vec& chd = params_.film.data.channel_density;
        const Vec& base = params_.film.data.base_density;
        double AtA[3][3] = {{0}}, Atb[3] = {0};
        for (size_t l = 0; l < base.size(); ++l) {
            const double b = base[l];
            if (!std::isfinite(b)) continue;
            double a[3];
            bool ok = true;
            for (int k = 0; k < 3; ++k) { a[k] = chd[3 * l + size_t(k)]; ok = ok && std::isfinite(a[k]); }
            if (!ok) continue;
            for (int i = 0; i < 3; ++i) {
                Atb[i] += a[i] * (-b);
                for (int j = 0; j < 3; ++j) AtA[i][j] += a[i] * a[j];
            }
        }
        // Solve the 3x3 by Cramer; a degenerate system leaves the hole at zero dye.
        auto det3 = [](double m[3][3]) {
            return m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1]) - m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0]) +
                   m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0]);
        };
        const double D = det3(AtA);
        for (int k = 0; k < 3; ++k) {
            double M[3][3];
            std::memcpy(M, AtA, sizeof M);
            for (int i = 0; i < 3; ++i) M[i][k] = Atb[i];
            L.hole_cmy[k] = std::fabs(D) > 1e-12 ? det3(M) / D : 0.0;
        }
    }

    // --- the scan's view of the holes (RFC-032 §30.5, §31). White holes are
    // the picture's own white; black holes are a black backing. Either way a
    // hole is bounded by a wall of base: the punch shears the top of the base
    // clean and fractures the rest at 3-11 degrees (per hole, in the kernel),
    // and a scan seen a little off-axis shows the wall on the side away from
    // its axis -- a band of thinning base, brown through the orange mask.
    {
        Rng rl(stream(frm ^ (cam << 32), kFrame, 3));
        for (double& c : L.light_rgb) c = L.holes_light ? 1.0 : 0.0;
        L.light_fall = 0.0;
        L.light_dir = 0.0;
        L.perf_seed = uint32_t(rl.next() & 0xFFFFFFu);
        // The cut's shoulder (RFC-032 §31.5): which way the scan leans, how much
        // the black lifts at the edge (2-6 % linear for white holes, less for
        // black ones), and over what distance (0.02-0.035 mm).
        L.wall_t = 0.125;
        const double ang = rl.uni(0.0, 2.0 * M_PI);
        L.wall_tilt[0] = std::cos(ang);
        L.wall_tilt[1] = std::sin(ang);
        L.wall_parallax = 0.0;
        L.wall_glow = L.holes_light ? rl.uni(0.02, 0.06) : rl.uni(0.01, 0.03);
        L.wall_scatter = rl.uni(0.02, 0.035);
        // the base's own colour: its spectral density through the scan's light,
        // in the picture's white balance (the same adaptation as the print)
        const Profile& scanned = params_.io.scan_film ? params_.film : params_.print;
        const Vec& base = params_.film.data.base_density;
        Vec view;
        std::string err;
        const auto& cmfs = colour_->cmfs_1931_2deg();
        if (standard_illuminant(*colour_, *blob_, scanned.info.viewing_illuminant, view, err) && base.size() == view.size()) {
            double xyz[3] = {0, 0, 0}, vxyz[3] = {0, 0, 0}, vy = 0.0;
            for (size_t i = 0; i < view.size(); ++i) {
                const double tr = std::isfinite(base[i]) ? std::pow(10.0, -base[i]) : 1.0;
                for (int k = 0; k < 3; ++k) { xyz[k] += view[i] * tr * cmfs[3 * i + size_t(k)]; vxyz[k] += view[i] * cmfs[3 * i + size_t(k)]; }
                vy += view[i] * cmfs[3 * i + 1];
            }
            for (int k = 0; k < 3; ++k) { xyz[k] /= vy; vxyz[k] /= vy; }
            double vxy[2];
            Colour::XYZ_to_xy(vxyz, vxy);
            Mat3 m;
            if (colour_->matrix_XYZ_to_RGB(params_.io.output_color_space, vxy, "CAT02", m, err))
                for (int r = 0; r < 3; ++r)
                    L.base_rgb[r] = std::clamp(m.m[r][0] * xyz[0] + m.m[r][1] * xyz[1] + m.m[r][2] * xyz[2], 0.0, 1.0);
        }
    }

    L.valid = true;
    return true;
}

void Pipeline::overscan_params_block(std::vector<float>& P) const {
    const OverscanLayout& L = overscan_;
    P.assign(P_COUNT, 0.0f);
    P[P_CW] = float(L.canvas_w); P[P_CH] = float(L.canvas_h); P[P_PX] = float(L.px);
    P[P_FW] = float(L.frame_w); P[P_FH] = float(L.frame_h);
    P[P_A00] = float(L.A[0]); P[P_A01] = float(L.A[1]); P[P_A10] = float(L.A[2]); P[P_A11] = float(L.A[3]);
    P[P_CS] = float(L.cs); P[P_CT] = float(L.ct); P[P_CU] = float(L.cu); P[P_CV] = float(L.cv);
    P[P_VERTICAL] = L.vertical ? 1.0f : 0.0f;
    P[P_GS0] = float(L.gate_s0); P[P_GT0] = float(L.gate_t0);
    P[P_GW] = float(L.gate_along); P[P_GH] = float(L.gate_across);
    P[P_CORNER] = float(L.corner); P[P_PENUMBRA] = float(L.penumbra);
    for (int side = 0; side < 4; ++side)
        for (int k = 0; k < 3; ++k) {
            P[P_WOB_A + side * 3 + k] = float(L.wob_a[side][k]);
            P[P_WOB_PH + side * 3 + k] = float(L.wob_ph[side][k]);
        }
    P[P_FILM_W] = float(L.film_w); P[P_FOG_AMP] = float(L.fog_amp); P[P_FOG_WIDTH] = float(L.fog_width);
    P[P_FOG_SEED] = float(L.fog_seed); P[P_FOG_PERIOD] = float(L.fog_period);
    for (int c = 0; c < 3; ++c) P[P_FOG_R + c] = float(L.fog_rgb[c]);
    P[P_N_LEAKS] = float(std::min<size_t>(L.leaks.size(), kMaxLeaks));
    for (size_t k = 0; k < L.leaks.size() && k < size_t(kMaxLeaks); ++k) {
        const int b = P_LEAKS + 5 * int(k);
        P[b] = float(L.leaks[k].s); P[b + 1] = float(L.leaks[k].side); P[b + 2] = float(L.leaks[k].amp);
        P[b + 3] = float(L.leaks[k].sig_s); P[b + 4] = float(L.leaks[k].sig_t);
    }
    P[P_PERFORATED] = L.holes ? 1.0f : 0.0f;   // the holes, a 135 layout's or ks65's (API-SPEC §21.3)
    P[P_PERF_DT] = float(L.perf_dt);
    if (L.cine) {   // API-SPEC §24; 0 (today's arithmetic) on every other format
        P[P_PERF_SHAPE] = float(L.perf_shape);
        P[P_PERF_RMIN] = float(L.perf_rmin); P[P_PERF_RMAX] = float(L.perf_rmax); P[P_PERF_JIT] = float(L.perf_jit);
        P[P_NB_PREV] = float(L.nb_prev); P[P_NB_NEXT] = float(L.nb_next);
    }
    // the cine row(s): the holes' and, with the film edge off, an edge burn's (0 elsewhere)
    P[P_PERF_ROWS] = float(L.perf_rows);
    if (L.leak.kind > 0 || L.leak.e_amp > 0.0) {
        const OverscanLayout::BigLeak& b = L.leak;
        if (b.kind > 0) {
            P[P_LEAK_KIND] = float(b.kind); P[P_LEAK_AMP] = float(b.amp); P[P_LEAK_SC] = float(b.sc);
            P[P_LEAK_ST] = float(b.st); P[P_LEAK_EDGE] = float(b.edge); P[P_LEAK_SIG_A] = float(b.sig_a);
            P[P_LEAK_SIG_B] = float(b.sig_b); P[P_LEAK_DIR] = float(b.dir); P[P_LEAK_TILT] = float(b.tilt);
            P[P_LEAK_FRONT] = float(b.front); P[P_LEAK_LAMBDA] = float(b.lambda); P[P_LEAK_LEN] = float(b.len);
            P[P_LEAK_CORE] = float(b.core);
        }
        if (b.e_amp > 0.0) {
            // API-SPEC §21.9: the edge burn, beside the kind (its own peak and front share)
            P[P_EDGE_AMP] = float(b.e_amp); P[P_EDGE_FRONT] = float(b.e_front);
            for (int k = 0; k < 2; ++k) {
                P[P_EDGE_S + k] = float(b.e_str[k]); P[P_EDGE_L + k] = float(b.e_len[k]);
                P[P_EDGE_U + k] = float(b.e_und[k]); P[P_EDGE_K + k] = float(b.e_k[k]);
            }
            for (int k = 0; k < 4; ++k) P[P_EDGE_PH + k] = float(b.e_ph[k]);
            P[P_EDGE_JIT] = float(b.e_jit); P[P_EDGE_CORE] = float(b.e_core);
            P[P_EDGE_P0] = float(b.e_p0); P[P_EDGE_P1] = float(b.e_p1); P[P_EDGE_PA] = float(b.e_pa);
            P[P_EDGE_SHIFT] = float(b.e_shift);
            P[P_EDGE_TAIL] = float(kEdgeTail); P[P_EDGE_TLEN] = float(kEdgeTailLen);
        }
        for (int c = 0; c < 3; ++c) {
            P[P_LEAK_REAR_R + c] = float(L.leak_rear_rgb[c]);
            P[P_LEAK_FRONT_R + c] = float(L.leak_front_rgb[c]);
        }
    }
    P[P_FALLOFF] = float(L.falloff); P[P_FALLOFF_F] = float(L.falloff_f); P[P_FALLOFF_N] = float(L.falloff_n);
    P[P_PERF_PITCH] = float(L.perf_pitch); P[P_PERF_W] = float(L.perf_w); P[P_PERF_H] = float(L.perf_h);
    P[P_PERF_EDGE] = float(L.perf_edge); P[P_PERF_R] = float(L.perf_r); P[P_PERF_PHASE] = float(L.perf_phase);
    for (int c = 0; c < 3; ++c) P[P_HOLE_C + c] = float(L.hole_cmy[c]);
    P[P_FLARE_AMP] = float(L.flare_amp); P[P_FLARE_WIDTH] = float(L.flare_width);
    for (int k = 0; k < 4; ++k) P[P_GATE_R + k] = float(L.gate_r[k]);
    const size_t nq = std::min<size_t>(L.quads.size(), kMaxQuads);
    P[P_N_Q] = float(nq);
    for (size_t k = 0; k < nq; ++k) {
        float* q = P.data() + P_Q + 10 * k;
        for (int j = 0; j < 8; ++j) q[j] = float(L.quads[k].pts[j]);
        q[8] = float(L.quads[k].round);
        q[9] = float(L.quads[k].sign);
    }
    P[P_ROUGH_AMP] = float(L.rough_amp); P[P_ROUGH_PERIOD] = float(L.rough_period); P[P_ROUGH_SEED] = float(L.rough_seed);
    P[P_HOLES_LIGHT] = L.holes_light ? 1.0f : 0.0f;
    P[P_CARRIER] = L.carrier_none ? 2.0f : (L.carrier_open ? 1.0f : 0.0f);   // 2: no carrier, the film runs on
    P[P_PAIR_ADV] = float(L.pair_adv);
    for (int c = 0; c < 3; ++c) P[P_LIGHT_R + c] = float(L.light_rgb[c]);
    P[P_PERF_SEED] = float(L.perf_seed); P[P_LIGHT_FALL] = float(L.light_fall); P[P_LIGHT_DIR] = float(L.light_dir);
    P[P_WALL_T] = float(L.wall_t); P[P_WALL_VS] = float(L.wall_tilt[0]); P[P_WALL_VT] = float(L.wall_tilt[1]);
    P[P_WALL_PAR] = float(L.wall_parallax);
    for (int c = 0; c < 3; ++c) P[P_BASE_R + c] = float(L.base_rgb[c]);
    P[P_WALL_GLOW] = float(L.wall_glow); P[P_WALL_SCATTER] = float(L.wall_scatter);
}

// ---------------------------------------------------------------------------
// Imprints: the edge print (film data, placed by the layout) and the date.
// ---------------------------------------------------------------------------
namespace {

void film_to_canvas_px(const OverscanLayout& L, double s, double t, double& x, double& y) {
    // Inverse of canvas -> film: (u, v) = A^-1 ((s, t) - (cs, ct)) + (cu, cv).
    const double a = L.A[0], b = L.A[1], c = L.A[2], d = L.A[3];
    const double det = a * d - b * c;
    const double ds = s - L.cs, dt = t - L.ct;
    const double u = (d * ds - b * dt) / det + L.cu, v = (-c * ds + a * dt) / det + L.cv;
    x = u / L.px;
    y = v / L.px;
}

#ifdef __APPLE__
CFAttributedStringRef make_text(const Op& op, CTFontRef font, double gain) {
    CFStringRef str = CFStringCreateWithCString(nullptr, op.text.c_str(), kCFStringEncodingUTF8);
    CGFloat white[] = {CGFloat(std::clamp(gain, 0.0, 1.0)), 1.0};
    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    CGColorRef col = CGColorCreate(gray, white);
    CFNumberRef kern = CFNumberCreate(nullptr, kCFNumberCGFloatType, &op.tracking_mm);
    const void* keys[] = {kCTFontAttributeName, kCTForegroundColorAttributeName, kCTKernAttributeName};
    const void* vals[] = {font, col, kern};
    CFDictionaryRef attrs = CFDictionaryCreate(nullptr, keys, vals, 3, &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    CFAttributedStringRef as = CFAttributedStringCreate(nullptr, str, attrs);
    CFRelease(attrs); CFRelease(kern); CFRelease(col); CFRelease(gray); CFRelease(str);
    return as;
}

// Rasterise one group into a canvas-aligned coverage bitmap (its bounding box).
bool rasterise(const OverscanLayout& L, const Group& g, std::vector<float>& cov, int& x0, int& y0,
               int& w, int& h) {
    // Bounding box in canvas px from each op's film-space extent (generous for text).
    double xmin = 1e30, ymin = 1e30, xmax = -1e30, ymax = -1e30;
    auto grow = [&](double s, double t) {
        double x, y;
        film_to_canvas_px(L, s, t, x, y);
        xmin = std::min(xmin, x); ymin = std::min(ymin, y); xmax = std::max(xmax, x); ymax = std::max(ymax, y);
    };
    for (const Op& op : g.ops) {
        if (op.kind == Op::Poly) {
            for (size_t k = 0; k + 1 < op.pts.size(); k += 2) grow(op.pts[k], op.pts[k + 1]);
        } else if (op.kind == Op::Circle) {
            grow(op.pts[0] - op.size_mm, op.pts[1] - op.size_mm);
            grow(op.pts[0] + op.size_mm, op.pts[1] + op.size_mm);
        } else {
            const double len = (0.75 * op.size_mm * op.hscale + op.tracking_mm * (op.scale_advances ? op.hscale : 1.0)) *
                               double(op.text.size()) + op.size_mm;
            const double r = op.rot_deg * M_PI / 180.0;
            const double ex = std::cos(r), ey = std::sin(r);
            for (double a : {-0.3 * op.size_mm, len})
                for (double b : {-1.1 * op.size_mm, 0.4 * op.size_mm})
                    grow(op.s + a * ex - b * ey, op.t + a * ey + b * ex);
        }
    }
    const double pad = 3.0 + 3.0 * std::max(g.blur_mm, g.tail_w > 0.0 ? g.tail_mm : 0.0) / L.px;
    x0 = std::max(0, int(std::floor(xmin - pad)));
    y0 = std::max(0, int(std::floor(ymin - pad)));
    const int x1 = std::min(int(L.canvas_w), int(std::ceil(xmax + pad)));
    const int y1 = std::min(int(L.canvas_h), int(std::ceil(ymax + pad)));
    w = x1 - x0; h = y1 - y0;
    if (w <= 0 || h <= 0) return false;

    std::vector<uint8_t> px(size_t(w) * size_t(h), 0);
    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    CGContextRef ctx = CGBitmapContextCreate(px.data(), size_t(w), size_t(h), 8, size_t(w), gray,
                                             kCGImageAlphaNone);
    CGColorSpaceRelease(gray);
    if (!ctx) return false;
    CGContextSetGrayFillColor(ctx, 1.0, 1.0);
    CGContextSetShouldAntialias(ctx, true);
    CGContextSetShouldSmoothFonts(ctx, false);
    // User space = film millimetres, t downward: flip to y-down bitmap pixels,
    // shift to this box, scale to mm, then canvas <- film.
    CGContextTranslateCTM(ctx, 0, h);
    CGContextScaleCTM(ctx, 1, -1);
    CGContextTranslateCTM(ctx, -x0, -y0);
    CGContextScaleCTM(ctx, 1.0 / L.px, 1.0 / L.px);
    CGContextTranslateCTM(ctx, L.cu, L.cv);
    {
        const double a = L.A[0], b = L.A[1], c = L.A[2], d = L.A[3], det = a * d - b * c;
        // (u, v) = Ainv (s, t): CG's (a, b, c, d) maps x' = a x + c y, y' = b x + d y.
        CGContextConcatCTM(ctx, CGAffineTransformMake(d / det, -c / det, -b / det, a / det, 0, 0));
    }
    CGContextTranslateCTM(ctx, -L.cs, -L.ct);

    for (const Op& op : g.ops) {
        CGContextSetGrayFillColor(ctx, std::clamp(op.gain, 0.0, 1.0), 1.0);
        if (op.kind == Op::Poly) {
            CGContextBeginPath(ctx);
            CGContextMoveToPoint(ctx, op.pts[0], op.pts[1]);
            for (size_t k = 2; k + 1 < op.pts.size(); k += 2) CGContextAddLineToPoint(ctx, op.pts[k], op.pts[k + 1]);
            CGContextClosePath(ctx);
            CGContextFillPath(ctx);
            continue;
        }
        if (op.kind == Op::Circle) {
            const double r = op.size_mm;
            CGContextFillEllipseInRect(ctx, CGRectMake(op.pts[0] - r, op.pts[1] - r, 2 * r, 2 * r));
            continue;
        }
        CFStringRef fname = CFStringCreateWithCString(nullptr, op.font, kCFStringEncodingUTF8);
        CTFontRef font = CTFontCreateWithName(fname, op.size_mm, nullptr);
        CFRelease(fname);
        CFAttributedStringRef as = make_text(op, font, op.gain);
        CTLineRef line = CTLineCreateWithAttributedString(as);
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, op.s, op.t);
        CGContextRotateCTM(ctx, op.rot_deg * M_PI / 180.0);
        if (op.scale_advances) CGContextScaleCTM(ctx, op.hscale, 1.0);
        CGContextSetTextMatrix(ctx, CGAffineTransformMakeScale(op.scale_advances ? 1.0 : op.hscale, -1.0));   // t is down; glyphs are up
        CGContextSetTextPosition(ctx, 0, 0);
        CTLineDraw(line, ctx);
        CGContextRestoreGState(ctx);
        CFRelease(line); CFRelease(as); CFRelease(font);
    }
    CGContextRelease(ctx);

    cov.resize(px.size());
    for (size_t i = 0; i < px.size(); ++i) cov[i] = float(px[i]) * (1.0f / 255.0f);
    // The projection's softness (RFC-031 §3.4): a small Gaussian on the mask.
    // Separable, edges extended, through vImage rather than two scalar loops:
    // the edge-print bands are full-width boxes (8,189 x 512 px at the full
    // tier of a 45 MP frame, sigma ~5 px), and the loops cost 95 ms each at
    // -O2 and ~1.2 s each in the Debug build's -O0 -- the whole of "Film Edge
    // is slow" (2026-10-03). vImage is optimised whatever the build setting.
    auto soften = [&](std::vector<float>& cov, double sigma) {
        if (!(sigma > 0.3)) return true;
            const int r = int(std::ceil(3.0 * sigma));
            std::vector<float> k(size_t(2 * r + 1));
            double sum = 0.0;
            for (int i = -r; i <= r; ++i) { k[size_t(i + r)] = float(std::exp(-0.5 * i * i / (sigma * sigma))); sum += k[size_t(i + r)]; }
            for (float& v : k) v = float(v / sum);
            std::vector<float> tmp(cov.size(), 0.0f);
            vImage_Buffer src{cov.data(), vImagePixelCount(h), vImagePixelCount(w), size_t(w) * sizeof(float)};
            vImage_Buffer dst{tmp.data(), vImagePixelCount(h), vImagePixelCount(w), size_t(w) * sizeof(float)};
            const uint32_t taps = uint32_t(2 * r + 1);
            if (vImageConvolve_PlanarF(&src, &dst, nullptr, 0, 0, k.data(), 1, taps, 0.0f, kvImageEdgeExtend)
                    != kvImageNoError ||
                vImageConvolve_PlanarF(&dst, &src, nullptr, 0, 0, k.data(), taps, 1, 0.0f, kvImageEdgeExtend)
                    != kvImageNoError)
                return false;
        return true;
    };
    if (!(g.tail_w > 0.0)) return soften(cov, g.blur_mm / L.px);
    // A camera imprint (2026-11-10): the LED's light through the base,
    // a narrow core (`blur_mm`) and a wider tail carrying `tail_w` of it --
    // the two layers summed here on the host, where the masks are softened.
    std::vector<float> tail = cov;
    if (!soften(cov, g.blur_mm / L.px) || !soften(tail, g.tail_mm / L.px)) return false;
    const float wc = float(1.0 - g.tail_w), wt = float(g.tail_w);
    for (size_t i = 0; i < cov.size(); ++i) cov[i] = wc * cov[i] + wt * tail[i];
    return true;
}

#else
// Off Apple: the same group drawn through edge_raster (stb_truetype glyphs in
// free faces, one coverage rasteriser, a threaded Gaussian): the box, the
// transform, the ops' order and gains and the softening are the Mac's.
bool rasterise(const OverscanLayout& L, const Group& g, std::vector<float>& cov, int& x0, int& y0,
               int& w, int& h) {
    double xmin = 1e30, ymin = 1e30, xmax = -1e30, ymax = -1e30;
    auto grow = [&](double s, double t) {
        double x, y;
        film_to_canvas_px(L, s, t, x, y);
        xmin = std::min(xmin, x); ymin = std::min(ymin, y); xmax = std::max(xmax, x); ymax = std::max(ymax, y);
    };
    for (const Op& op : g.ops) {
        if (op.kind == Op::Poly) {
            for (size_t k = 0; k + 1 < op.pts.size(); k += 2) grow(op.pts[k], op.pts[k + 1]);
        } else if (op.kind == Op::Circle) {
            grow(op.pts[0] - op.size_mm, op.pts[1] - op.size_mm);
            grow(op.pts[0] + op.size_mm, op.pts[1] + op.size_mm);
        } else {
            const double len = (0.75 * op.size_mm * op.hscale + op.tracking_mm * (op.scale_advances ? op.hscale : 1.0)) *
                               double(op.text.size()) + op.size_mm;
            const double r = op.rot_deg * M_PI / 180.0;
            const double ex = std::cos(r), ey = std::sin(r);
            for (double a : {-0.3 * op.size_mm, len})
                for (double b : {-1.1 * op.size_mm, 0.4 * op.size_mm})
                    grow(op.s + a * ex - b * ey, op.t + a * ey + b * ex);
        }
    }
    const double pad = 3.0 + 3.0 * std::max(g.blur_mm, g.tail_w > 0.0 ? g.tail_mm : 0.0) / L.px;
    x0 = std::max(0, int(std::floor(xmin - pad)));
    y0 = std::max(0, int(std::floor(ymin - pad)));
    const int x1 = std::min(int(L.canvas_w), int(std::ceil(xmax + pad)));
    const int y1 = std::min(int(L.canvas_h), int(std::ceil(ymax + pad)));
    w = x1 - x0; h = y1 - y0;
    if (w <= 0 || h <= 0) return false;

    // Film mm (s, t) -> this box's pixels: `film_to_canvas_px` is affine.
    namespace er = spk::edge_raster;
    er::Affine G;
    {
        double ox, oy, sx, sy, tx, ty;
        film_to_canvas_px(L, 0, 0, ox, oy);
        film_to_canvas_px(L, 1, 0, sx, sy);
        film_to_canvas_px(L, 0, 1, tx, ty);
        G.a = sx - ox; G.b = sy - oy; G.c = tx - ox; G.d = ty - oy; G.e = ox - x0; G.f = oy - y0;
    }
    er::Bitmap bm(w, h);
    for (const Op& op : g.ops) {
        const double gain = std::clamp(op.gain, 0.0, 1.0);
        if (op.kind == Op::Poly) { bm.fill_polygon(op.pts, G, gain); continue; }
        if (op.kind == Op::Circle) { bm.fill_ellipse(op.pts[0], op.pts[1], op.size_mm, op.size_mm, G, gain); continue; }
        // The op's own space: (scale the whole line), rotate about its start, put it there.
        er::Affine S, R, T;
        if (op.scale_advances) S.a = op.hscale;
        const double rr = op.rot_deg * M_PI / 180.0;
        R.a = std::cos(rr); R.b = std::sin(rr); R.c = -std::sin(rr); R.d = std::cos(rr);
        T.e = op.s; T.f = op.t;
        std::string why;
        if (!bm.fill_text(op.font, op.size_mm, op.text, op.tracking_mm, op.scale_advances ? 1.0 : op.hscale,
                          S.then(R).then(T).then(G), gain, why))
            std::fprintf(stderr, "spektralab: film edge text: %s\n", why.c_str());
    }
    cov = bm.coverage();
    auto soften = [&](std::vector<float>& c, double sigma) {
        if (!(sigma > 0.3)) return true;
        const int r = int(std::ceil(3.0 * sigma));
        std::vector<float> k(size_t(2 * r + 1));
        double sum = 0.0;
        for (int i = -r; i <= r; ++i) { k[size_t(i + r)] = float(std::exp(-0.5 * i * i / (sigma * sigma))); sum += k[size_t(i + r)]; }
        for (float& v : k) v = float(v / sum);
        er::soften(c, w, h, k);
        return true;
    };
    if (!(g.tail_w > 0.0)) return soften(cov, g.blur_mm / L.px);
    std::vector<float> tail = cov;
    if (!soften(cov, g.blur_mm / L.px) || !soften(tail, g.tail_mm / L.px)) return false;
    const float wc = float(1.0 - g.tail_w), wt = float(g.tail_w);
    for (size_t i = 0; i < cov.size(); ++i) cov[i] = wc * cov[i] + wt * tail[i];
    return true;
}
#endif  // __APPLE__

// A 5x7 dot-matrix face (rows top to bottom, bit 4 = left column): the
// data backs that print shooting data (645N, F5/F6) and the dot-matrix date
// backs use one, and it reads the same at 0.5 mm as at 1 mm.
const uint8_t* glyph5x7(char ch) {
    static const struct { char c; uint8_t r[7]; } kFont[] = {
        {'0', {0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E}}, {'1', {0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E}},
        {'2', {0x0E, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1F}}, {'3', {0x1F, 0x02, 0x04, 0x02, 0x01, 0x11, 0x0E}},
        {'4', {0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02}}, {'5', {0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E}},
        {'6', {0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E}}, {'7', {0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08}},
        {'8', {0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E}}, {'9', {0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C}},
        {'A', {0x0E, 0x11, 0x11, 0x11, 0x1F, 0x11, 0x11}}, {'B', {0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E}},
        {'C', {0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E}}, {'D', {0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C}},
        {'E', {0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F}}, {'F', {0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10}},
        {'G', {0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F}}, {'H', {0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11}},
        {'I', {0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E}}, {'J', {0x07, 0x02, 0x02, 0x02, 0x02, 0x12, 0x0C}},
        {'K', {0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11}}, {'L', {0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F}},
        {'M', {0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11}}, {'N', {0x11, 0x11, 0x19, 0x15, 0x13, 0x11, 0x11}},
        {'O', {0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E}}, {'P', {0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10}},
        {'Q', {0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D}}, {'R', {0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11}},
        {'S', {0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E}}, {'T', {0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04}},
        {'U', {0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E}}, {'V', {0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04}},
        {'W', {0x11, 0x11, 0x11, 0x15, 0x15, 0x15, 0x0A}}, {'X', {0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11}},
        {'Y', {0x11, 0x11, 0x11, 0x0A, 0x04, 0x04, 0x04}}, {'Z', {0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F}},
        {'m', {0x00, 0x00, 0x1A, 0x15, 0x15, 0x11, 0x11}}, {'v', {0x00, 0x00, 0x11, 0x11, 0x11, 0x0A, 0x04}},
        {'s', {0x00, 0x00, 0x0E, 0x10, 0x0E, 0x01, 0x1E}}, {'.', {0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C}},
        {'/', {0x00, 0x01, 0x02, 0x04, 0x08, 0x10, 0x00}}, {'-', {0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00}},
        {'+', {0x00, 0x04, 0x04, 0x1F, 0x04, 0x04, 0x00}}, {':', {0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x0C, 0x00}},
        {'\'', {0x0C, 0x04, 0x08, 0x00, 0x00, 0x00, 0x00}}, {'(', {0x02, 0x04, 0x08, 0x08, 0x08, 0x04, 0x02}},
        {')', {0x08, 0x04, 0x02, 0x02, 0x02, 0x04, 0x08}},
    };
    for (const auto& g : kFont) if (g.c == ch) return g.r;
    if (ch >= 'a' && ch <= 'z') return glyph5x7(char(ch - 'a' + 'A'));
    return nullptr;
}

// Lay `text` out in the 5x7 face: character height h (7 rows), left of the
// baseline at glyph (0, 0), y up; each lit cell becomes a dot (`round`) or a
// square, handed to `emit(x, y, pitch)` at its centre.
template <class Emit>
double dot_matrix(const std::string& text, double h, Emit emit) {
    const double pitch = h / 7.0;
    double x = 0.0;
    for (char ch : text) {
        if (ch == ' ') { x += 4.0 * pitch; continue; }
        const uint8_t* g = glyph5x7(ch);
        if (!g) { x += 4.0 * pitch; continue; }
        for (int row = 0; row < 7; ++row)
            for (int col = 0; col < 5; ++col)
                if (g[row] & (0x10 >> col)) emit(x + (col + 0.5) * pitch, (6 - row + 0.5) * pitch, pitch);
        x += 6.0 * pitch;
    }
    return std::max(0.0, x - pitch);
}

// The DX film-edge bar code (ISO 1007, frame-number version): 31 modules in
// 13 mm. Clock track, nearer the perforations: a 5-module bar, 23 single
// modules alternating from white, a 3-module bar. Data track, at the film's
// edge: start b/w/b/w/b, 23 bits under the clock's singles, stop b/w/b. Bits:
// [0] 0, [1..7] DX part 1, [8] 0, [9..12] DX part 2, [13..18] frame number,
// [19] half frame, [20] 0, [21] parity (set bits before it, mod 2), [22] 0.
// Cross-checked against an independent reader's encoder/decoder
// (lexluthor0304/NegativeConverter `filmEdgeReader.js`, MIT).
void dx_bits(int dx_extract, int frame, bool half, int bits[23]) {
    for (int i = 0; i < 23; ++i) bits[i] = 0;
    const int p1 = (dx_extract >> 4) & 0x7F, p2 = dx_extract & 0xF;
    for (int i = 0; i < 7; ++i) bits[1 + i] = (p1 >> (6 - i)) & 1;
    for (int i = 0; i < 4; ++i) bits[9 + i] = (p2 >> (3 - i)) & 1;
    for (int i = 0; i < 6; ++i) bits[13 + i] = (std::clamp(frame, 0, 63) >> (5 - i)) & 1;
    bits[19] = half ? 1 : 0;
    int sum = 0;
    for (int i = 0; i < 21; ++i) sum += bits[i];
    bits[21] = sum % 2;
}

// DX numbers (part 1 x 16 + part 2) of the stocks we ship, from The Big Film
// Database (dxdatabase, CC BY-SA 4.0) as excerpted by NegativeConverter's
// `dxFilmTable.js`. A stock with no DX code (motion-picture film, Kodachrome
// here) prints no bars -- an empty edge is truer than an invented code.
// Four were read back off the real strips in reference_film/135 instead (by
// the same reader `overscan_checks.py` uses; each code's frame number and
// half-frame bit match the numbers printed beside it, and its parity holds):
// Gold 200 (GB 200-7) 1548 = 96/12, not 1250; Portra 160 1534 = 95/14, not
// 1275; C200 1550 = 96/14, not 625 (Gold 200's part 1: Kodak makes it now);
// X-Tra 400 628 = 39/4, not 626. The rest are the database's, unverified.
int dx_extract_for(const std::string& stock) {
    static const struct { const char* id; int dx; } kDx[] = {
        {"kodak_portra_400", 1277}, {"kodak_portra_800", 1278}, {"kodak_portra_800_push1", 1278},
        {"kodak_portra_800_push2", 1278}, {"kodak_portra_160", 1534}, {"kodak_gold_200", 1548},
        {"kodak_ektar_100", 1307}, {"kodak_ultramax_400", 1313}, {"kodak_ektachrome_100", 382},
        {"fujifilm_c200", 1550}, {"fujifilm_xtra_400", 628}, {"fujifilm_pro_400h", 584},
        {"fujifilm_provia_100f", 557}, {"fujifilm_velvia_100", 523},
        // HP5 Plus: 109/9, from its cartridge code 017534 (the middle four
        // digits are the DX number). The strip shows the code's clock track;
        // its data track is cropped off, so this was not read back.
        {"ilford_hp5_plus_400", 1753},
        // Portra 160NC: 1275 = 79/11, read back off the owner's strip (frame 25, "25A", parity
        // good): Kodak's 79 series, the 1998 Portra 160's number. The database gives the same series
        // for the others: 160VC 1275 and 400NC/400VC 1277 (79/13). Its later rows for the 2006-2008
        // cartridges (1543-1546, 96/7-96/10) were not printed on the strip that was read.
        {"kodak_portra_160nc", 1275}, {"kodak_portra_160vc", 1275},
        {"kodak_portra_400nc", 1277}, {"kodak_portra_400vc", 1277},
    };
    for (const auto& e : kDx) if (stock == e.id) return e.dx;
    return -1;
}

// The 5x7 face as an edge printer's (the Eastman line; Fujifilm's print has
// faces of its own, below): each lit run of cells along a row is one
// rectangle, cells `xscale` times as wide as tall; `bold` widens every stroke
// by one cell to the right. The text's left is at `s0`,
// its baseline at `base_t`, glyphs up (toward smaller t). Returns the width;
// with `out` null it only measures.
double matrix_text(const std::string& text, double cap, double xscale, bool bold, double s0, double base_t,
                   std::vector<Op>* out) {
    const double p = cap / 7.0, cw = p * xscale, ov = 0.02 * p;
    const int ncol = bold ? 6 : 5;
    double x = 0.0;
    for (char ch : text) {
        // an edge printer's 0 has no slash (the date backs' does)
        static const uint8_t kZero[7] = {0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E};
        const uint8_t* g = ch == '0' ? kZero : glyph5x7(ch);
        if (ch == ' ' || !g) { x += 4.0 * cw; continue; }
        for (int row = 0; out && row < 7; ++row) {
            const unsigned bits = bold ? ((unsigned(g[row]) << 1) | g[row]) : g[row];
            const unsigned top = bold ? 0x20u : 0x10u;
            for (int c = 0; c < ncol;) {
                if (!(bits & (top >> c))) { ++c; continue; }
                int e = c;
                while (e < ncol && (bits & (top >> e))) ++e;
                Op op;
                op.kind = Op::Poly;
                const double sa = s0 + x + c * cw - ov, sb = s0 + x + e * cw + ov;
                const double ta = base_t - (7 - row) * p - ov, tb = base_t - (6 - row) * p + ov;
                op.pts = {sa, ta, sb, ta, sb, tb, sa, tb};
                out->push_back(op);
                c = e;
            }
        }
        x += (ncol + 1) * cw;
    }
    return std::max(0.0, x - cw);
}

// Fujifilm's edge print is a dot matrix: one printer, one grid of dots, and
// every mark on the film -- names, numbers, the arrow -- is a pattern of
// those dots. Read off the owner's strips dot by dot (2026-10-04,
// You_Still_Fucked_Film_Simulation/: "actual RDP III.jpg" at 31 px/mm,
// RVP50.png, RDPIII.png, Actual_Pro400h.jpg) by sampling each glyph at the
// dots' centres: the dots are 0.1155 mm apart along the film (a character of
// the names' face every 9 dots = 32 px) and 0.0984 mm across it (nine rows
// and a dot's footprint in 29 px).
//
// Twice it was drawn as something else. First as the date back's 5x7 face
// with the bold made by smearing each cell to the right; then (the first
// 1.3.1 attempt) as bars on a doubled grid -- "fujifilm ones are dotted and
// yours are just connected lines with some pixelated part" (the owner). The
// faces below are the film's own, and each lit dot is drawn as a dot.
constexpr double kDotS = 0.1155, kDotT = 0.0984, kDotFill = 1.2;

struct DotFace {
    int ncol, nrow, advance;                      // glyph cells, and dots from one character to the next
    const char* const* (*glyph)(const std::string& text, size_t& i);   // rows of '#'/'.'; advances i past what it read
};

// The names' face, 7 x 9, strokes one dot wide. F U J I R D P and the
// one-cell III are off the RDP III strip, R V P 5 0 off RVP50.png (the 0 is
// not slashed, U and J turn their corners in two steps, D's stem stands a
// dot in from its serifs); the rest are drawn to the same rules.
const char* const* names_glyph(const std::string& text, size_t& i) {
    struct G { char c; const char* r[9]; };
    static const G k[] = {
        {'A', {"...#...", "..#.#..", ".#...#.", "#.....#", "#.....#", "#######", "#.....#", "#.....#", "#.....#"}},
        {'B', {"######.", "#.....#", "#.....#", "#.....#", "######.", "#.....#", "#.....#", "#.....#", "######."}},
        {'C', {".#####.", "#.....#", "#......", "#......", "#......", "#......", "#......", "#.....#", ".#####."}},
        {'D', {"#####..", ".#...#.", ".#....#", ".#....#", ".#....#", ".#....#", ".#....#", ".#...#.", "#####.."}},
        {'E', {"#######", "#......", "#......", "#......", "#####..", "#......", "#......", "#......", "#######"}},
        {'F', {"#######", "#......", "#......", "#......", "#####..", "#......", "#......", "#......", "#......"}},
        {'G', {".#####.", "#.....#", "#......", "#......", "#..####", "#.....#", "#.....#", "#.....#", ".#####."}},
        {'H', {"#.....#", "#.....#", "#.....#", "#.....#", "#######", "#.....#", "#.....#", "#.....#", "#.....#"}},
        {'I', {".###...", "..#....", "..#....", "..#....", "..#....", "..#....", "..#....", "..#....", ".###..."}},
        {'J', {"....###", ".....#.", ".....#.", ".....#.", ".....#.", ".....#.", "#....#.", ".#..#..", "..##..."}},
        {'K', {"#.....#", "#....#.", "#...#..", "#..#...", "###....", "#..#...", "#...#..", "#....#.", "#.....#"}},
        {'L', {"#......", "#......", "#......", "#......", "#......", "#......", "#......", "#......", "#######"}},
        {'M', {"#.....#", "##...##", "#.#.#.#", "#..#..#", "#..#..#", "#.....#", "#.....#", "#.....#", "#.....#"}},
        {'N', {"#.....#", "##....#", "#.#...#", "#.#...#", "#..#..#", "#...#.#", "#...#.#", "#....##", "#.....#"}},
        {'O', {".#####.", "#.....#", "#.....#", "#.....#", "#.....#", "#.....#", "#.....#", "#.....#", ".#####."}},
        {'P', {"######.", "#.....#", "#.....#", "#.....#", "######.", "#......", "#......", "#......", "#......"}},
        {'Q', {".#####.", "#.....#", "#.....#", "#.....#", "#.....#", "#.....#", "#...#.#", "#....#.", ".####.#"}},
        {'R', {"######.", "#.....#", "#.....#", "#.....#", "######.", "#..#...", "#...#..", "#....#.", "#.....#"}},
        {'S', {".#####.", "#.....#", "#......", "#......", ".#####.", "......#", "......#", "#.....#", ".#####."}},
        {'T', {"#######", "...#...", "...#...", "...#...", "...#...", "...#...", "...#...", "...#...", "...#..."}},
        {'U', {"#.....#", "#.....#", "#.....#", "#.....#", "#.....#", "#.....#", "#.....#", ".#...#.", "..###.."}},
        {'V', {"#.....#", "#.....#", "#.....#", ".#...#.", ".#...#.", "..#.#..", "..#.#..", "...#...", "...#..."}},
        {'W', {"#.....#", "#.....#", "#.....#", "#.....#", "#..#..#", "#..#..#", "#.#.#.#", "##...##", "#.....#"}},
        {'X', {"#.....#", "#.....#", ".#...#.", "..#.#..", "...#...", "..#.#..", ".#...#.", "#.....#", "#.....#"}},
        {'Y', {"#.....#", "#.....#", ".#...#.", "..#.#..", "...#...", "...#...", "...#...", "...#...", "...#..."}},
        {'Z', {"#######", "......#", ".....#.", "....#..", "...#...", "..#....", ".#.....", "#......", "#######"}},
        {'0', {".#####.", "#.....#", "#.....#", "#.....#", "#.....#", "#.....#", "#.....#", "#.....#", ".#####."}},
        {'1', {"...#...", "..##...", ".#.#...", "...#...", "...#...", "...#...", "...#...", "...#...", ".#####."}},
        {'2', {".#####.", "#.....#", "......#", ".....#.", "....#..", "...#...", "..#....", ".#.....", "#######"}},
        {'3', {".#####.", "#.....#", "......#", "......#", "..####.", "......#", "......#", "#.....#", ".#####."}},
        {'4', {".....#.", "....##.", "...#.#.", "..#..#.", ".#...#.", "#....#.", "#######", ".....#.", ".....#."}},
        {'5', {"#######", "#......", "#......", "#......", "######.", "......#", "......#", "#.....#", ".#####."}},
        {'6', {".#####.", "#.....#", "#......", "#......", "######.", "#.....#", "#.....#", "#.....#", ".#####."}},
        {'7', {"#######", "......#", ".....#.", "....#..", "...#...", "...#...", "..#....", "..#....", "..#...."}},
        {'8', {".#####.", "#.....#", "#.....#", "#.....#", ".#####.", "#.....#", "#.....#", "#.....#", ".#####."}},
        {'9', {".#####.", "#.....#", "#.....#", "#.....#", ".######", "......#", "......#", "#.....#", ".#####."}},
        {'-', {".......", ".......", ".......", ".......", ".#####.", ".......", ".......", ".......", "......."}},
        {'+', {".......", "...#...", "...#...", "...#...", "#######", "...#...", "...#...", "...#...", "......."}},
        {'.', {".......", ".......", ".......", ".......", ".......", ".......", ".......", "..##...", "..##..."}},
        {'/', {"......#", ".....#.", ".....#.", "....#..", "...#...", "..#....", ".#.....", ".#.....", "#......"}},
    };
    static const char* const kRoman3[9] = {"#######", ".#.#.#.", ".#.#.#.", ".#.#.#.", ".#.#.#.", ".#.#.#.", ".#.#.#.", ".#.#.#.", "#######"};
    // "III" closing a word is the film's one-cell numeral ("FUJI RDPIII" prints RDP and one glyph)
    if (text.compare(i, 3, "III") == 0 && (i + 3 == text.size() || text[i + 3] == ' ') && i > 0 &&
        text[i - 1] != ' ' && text[i - 1] != 'I') {
        i += 3;
        return kRoman3;
    }
    // "II" standing as a word is one cell too ("FUJI 100 ACROS II", the Acros II strip)
    static const char* const kRoman2[9] = {"#######", ".#...#.", ".#...#.", ".#...#.", ".#...#.", ".#...#.", ".#...#.", ".#...#.", "#######"};
    if (text.compare(i, 2, "II") == 0 && (i + 2 == text.size() || text[i + 2] == ' ') && i > 0 && text[i - 1] == ' ') {
        i += 2;
        return kRoman2;
    }
    const char ch = text[i++];
    const char up = (ch >= 'a' && ch <= 'z') ? char(ch - 'a' + 'A') : ch;
    for (const G& g : k) if (g.c == up) return g.r;
    return nullptr;
}

// The frame numbers' face, 12 x 16, stems three dots wide, the top and bottom
// bars three rows with both corners stepped in twice, the middle bar two.
// 3 and 6 are off the RDP III strip, 4 off RVP50.png, 2 and 7 off RDPIII.png;
// 0, 1, 5, 8, 9 and A are drawn to the same rules, no strip showing them.
const char* const* numbers_glyph(const std::string& text, size_t& i) {
    static const char* const k0[16] = {"..########..", ".##########.", "############", "####....####", "###......###", "###......###",
                                       "###......###", "###......###", "###......###", "###......###", "###......###", "###......###",
                                       "####....####", "############", ".##########.", "..########.."};
    static const char* const k1[16] = {".....###....", "....####....", "...#####....", "..######....", "..######....", ".....###....",
                                       ".....###....", ".....###....", ".....###....", ".....###....", ".....###....", ".....###....",
                                       ".....###....", "..#########.", "..#########.", "..#########."};
    static const char* const k2[16] = {"..########..", ".##########.", "############", "####....####", "###......###", ".........###",
                                       "........####", ".......####.", ".....#####..", "...#####....", "..#####.....", ".####.......",
                                       "####........", "############", "############", "############"};
    static const char* const k3[16] = {"..########..", ".##########.", "############", "####....####", "###......###", ".........###",
                                       "........####", "....#######.", "....#######.", "........####", ".........###", "###......###",
                                       "####....####", "############", ".##########.", "..########.."};
    static const char* const k4[16] = {".......###..", "......####..", ".....#####..", "....######..", "...#######..", "..####.###..",
                                       ".####..###..", "####...###..", "###....###..", "###....###..", "###....###..", "############",
                                       "############", "############", ".......###..", ".......###.."};
    static const char* const k5[16] = {"############", "############", "############", "###.........", "###.........", "###.........",
                                       "##########..", "###########.", "############", "........####", ".........###", "###......###",
                                       "####....####", "############", ".##########.", "..########.."};
    static const char* const k6[16] = {"..########..", ".##########.", "############", "####....####", "###......###", "###.........",
                                       "##########..", "###########.", "############", "####....####", "###......###", "###......###",
                                       "####....####", "############", ".##########.", "..########.."};
    static const char* const k7[16] = {"############", "############", "############", ".........###", ".........###", "........####",
                                       ".......####.", "......####..", "......####..", ".....####...", ".....####...", "....####....",
                                       "....####....", "....####....", "....####....", "....####...."};
    static const char* const k8[16] = {"..########..", ".##########.", "############", "####....####", "###......###", "####....####",
                                       ".##########.", ".##########.", "############", "####....####", "###......###", "###......###",
                                       "####....####", "############", ".##########.", "..########.."};
    static const char* const k9[16] = {"..########..", ".##########.", "############", "####....####", "###......###", "###......###",
                                       "####....####", "############", ".###########", "..##########", ".........###", "###......###",
                                       "####....####", "############", ".##########.", "..########.."};
    static const char* const kA[16] = {"....####....", "...######...", "..########..", ".####..####.", "####....####", "###......###",
                                       "###......###", "###......###", "###......###", "############", "############", "############",
                                       "###......###", "###......###", "###......###", "###......###"};
    static const char* const* const kDigits[10] = {k0, k1, k2, k3, k4, k5, k6, k7, k8, k9};
    const char ch = text[i++];
    if (ch >= '0' && ch <= '9') return kDigits[ch - '0'];
    if (ch == 'A' || ch == 'a') return kA;
    return nullptr;
}

// The half frame's "36A" and X-Tra 400's numbers: 8 x 12, strokes two dots
// wide. 3, 6 and A off the RDP III strip, 4 off RVP50.png, 2 and 7 off
// RDPIII.png; the rest to the same rules.
const char* const* small_numbers_glyph(const std::string& text, size_t& i) {
    static const char* const k0[12] = {".######.", "########", "##....##", "##....##", "##....##", "##....##", "##....##", "##....##",
                                       "##....##", "##....##", "########", ".######."};
    static const char* const k1[12] = {"...##...", "..###...", ".####...", "...##...", "...##...", "...##...", "...##...", "...##...",
                                       "...##...", "...##...", ".######.", ".######."};
    static const char* const k2[12] = {".######.", "########", "##....##", "......##", ".....###", "....###.", "...###..", "..###...",
                                       ".###....", "###.....", "########", "########"};
    static const char* const k3[12] = {".######.", "########", "##....##", "......##", "......##", "..######", "..######", "......##",
                                       "......##", "##....##", "########", ".######."};
    static const char* const k4[12] = {".....###", "....####", "...#####", "..######", ".###.###", "###..###", "###..###", "###..###",
                                       "########", "########", ".....###", ".....###"};
    static const char* const k5[12] = {"########", "########", "##......", "##......", "#######.", "########", "......##", "......##",
                                       "......##", "##....##", "########", ".######."};
    static const char* const k6[12] = {".######.", "########", "##....##", "##......", "##......", "#######.", "########", "##....##",
                                       "##....##", "##....##", "########", ".######."};
    static const char* const k7[12] = {"########", "########", "......##", "......##", ".....###", "....###.", "....##..", "...###..",
                                       "...##...", "...##...", "...##...", "...##..."};
    static const char* const k8[12] = {".######.", "########", "##....##", "##....##", "##....##", ".######.", ".######.", "##....##",
                                       "##....##", "##....##", "########", ".######."};
    static const char* const k9[12] = {".######.", "########", "##....##", "##....##", "##....##", "########", ".#######", "......##",
                                       "......##", "##....##", "########", ".######."};
    static const char* const kA[12] = {"...##...", "..####..", ".######.", "###..###", "##....##", "##....##", "########", "########",
                                       "##....##", "##....##", "##....##", "##....##"};
    static const char* const* const kDigits[10] = {k0, k1, k2, k3, k4, k5, k6, k7, k8, k9};
    const char ch = text[i++];
    if (ch >= '0' && ch <= '9') return kDigits[ch - '0'];
    if (ch == 'A' || ch == 'a') return kA;
    return nullptr;
}

// The roll's length before the arrow ("36"): 3 x 5 dots.
const char* const* tiny_glyph(const std::string& text, size_t& i) {
    static const char* const k[10][5] = {
        {"###", "#.#", "#.#", "#.#", "###"}, {".#.", "##.", ".#.", ".#.", "###"}, {"###", "..#", "###", "#..", "###"},
        {"###", "..#", ".##", "..#", "###"}, {"#.#", "#.#", "###", "..#", "..#"}, {"###", "#..", "###", "..#", "###"},
        {".##", "#..", "###", "#.#", "###"}, {"###", "..#", ".#.", ".#.", ".#."}, {"###", "#.#", "###", "#.#", "###"},
        {"###", "#.#", "###", "..#", "##."}};
    const char ch = text[i++];
    return (ch >= '0' && ch <= '9') ? k[ch - '0'] : nullptr;
}

// Fujifilm's 120 print is the plain 5 x 7 dot matrix (the date back's
// skeleton, zero slashed: sampling "PRO400H" and "145 3" on a 5 x 7 grid
// gives exactly those glyphs, on 7 x 9 it gives mush), with RDP's III as three strokes in one cell.
const char* const* matrix57_glyph(const std::string& text, size_t& i) {
    static char buf[7][6];
    static const char* rows[7];
    // three plain strokes in one cell, no bars across them (the owner, 2026-10-04: "the I in real 120
    // should be just three straight lines without the extending outward side"; RDPIII_645.png)
    static const uint8_t kRoman3[7] = {0x15, 0x15, 0x15, 0x15, 0x15, 0x15, 0x15};
    static const uint8_t kSquareD[7] = {0x1E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x1E};
    const uint8_t* g = nullptr;
    if (text.compare(i, 3, "III") == 0 && (i + 3 == text.size() || text[i + 3] == ' ') && i > 0 &&
        text[i - 1] != ' ' && text[i - 1] != 'I') {
        i += 3;
        g = kRoman3;
    } else {
        const char ch = text[i++];
        g = (ch == 'D' || ch == 'd') ? kSquareD : glyph5x7(ch);
    }
    if (!g) return nullptr;
    for (int r = 0; r < 7; ++r) {
        for (int c = 0; c < 5; ++c) buf[r][c] = (g[r] & (0x10 >> c)) ? '#' : '.';
        buf[r][5] = 0;
        rows[r] = buf[r];
    }
    return rows;
}

constexpr DotFace kFaceNames = {7, 9, 9, names_glyph};
constexpr DotFace kFaceNumbers = {12, 16, 14, numbers_glyph};
constexpr DotFace kFaceSmall = {8, 12, 10, small_numbers_glyph};
constexpr DotFace kFaceTiny = {3, 5, 4, tiny_glyph};
constexpr DotFace kFace57 = {5, 7, 6, matrix57_glyph};

// One dot of the print: a disc `d` mm across at (s, t).
void dot(double s, double t, double d, std::vector<Op>* out) {
    Op op;
    op.kind = Op::Circle;
    op.pts = {s, t};
    op.size_mm = 0.5 * d;
    out->push_back(op);
}

// A pattern of dots: rows of '#', its top-left dot's centre at (s0, t0).
void dot_rows(const char* const* rows, int nrow, int ncol, double s0, double t0, double ps, double pt, double d,
              std::vector<Op>* out) {
    for (int r = 0; r < nrow; ++r)
        for (int c = 0; c < ncol && rows[r][c]; ++c)
            if (rows[r][c] == '#') dot(s0 + c * ps, t0 + r * pt, d, out);
}

// `text` in a dot face: dots `ps` mm apart along the film and `pt` across it,
// each `d` mm across; the ink's left edge at `s0`, its foot on `base_t`,
// glyphs toward smaller t; a word space is `space` dots. A character the face
// lacks takes its place and prints nothing. Returns the ink's length, and
// only measures with `out` null.
double dot_text(const std::string& text, const DotFace& f, double ps, double pt, double d, double space, double s0,
                double base_t, std::vector<Op>* out) {
    double x = 0.0;
    for (size_t i = 0; i < text.size();) {
        if (text[i] == ' ') { x += space * ps; ++i; continue; }
        const char* const* g = f.glyph(text, i);
        if (g && out)
            dot_rows(g, f.nrow, f.ncol, s0 + x + 0.5 * d, base_t - 0.5 * d - (f.nrow - 1) * pt, ps, pt, d, out);
        x += f.advance * ps;
    }
    return std::max(0.0, x - (f.advance - f.ncol + 1) * ps + d);
}

#ifdef __APPLE__
// A Helvetica-family string's advance in film mm, as CoreText lays it out.
double text_width(const char* font, double size_mm, const std::string& text, double tracking_mm, double hscale) {
    Op op;
    op.font = font; op.size_mm = size_mm; op.text = text; op.tracking_mm = tracking_mm;
    CFStringRef fname = CFStringCreateWithCString(nullptr, font, kCFStringEncodingUTF8);
    CTFontRef f = CTFontCreateWithName(fname, size_mm, nullptr);
    CFRelease(fname);
    CFAttributedStringRef as = make_text(op, f, 1.0);
    CTLineRef line = CTLineCreateWithAttributedString(as);
    const double w = CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr);
    CFRelease(line); CFRelease(as); CFRelease(f);
    return w * hscale;
}

#else
// Off Apple: measured in the same free face `rasterise` draws with (edge_raster).
double text_width(const char* font, double size_mm, const std::string& text, double tracking_mm, double hscale) {
    return spk::edge_raster::text_width(font, size_mm, text, tracking_mm) * hscale;
}
#endif  // __APPLE__

// --- the Pentax MZ-S data line (API-SPEC §21.2) -----------------------
// One field per gap between perforations. The face is the 5x7 matrix made
// bold (every stroke a column wider, as the strip's are), its zero unslashed,
// in round dots that overlap along a row and down a column ("beaded"), on a
// narrow cell: measured on the owner's Gold 200 strip, 0.82 mm tall and the
// fields 0.61 (P), 1.25 ([◆]), 1.40 (180), 1.13 (F8) and 1.83 mm (±0.0) long,
// so the columns are 0.6 of the rows' pitch.
// Its own glyphs beside the 5x7 set (not added to it, so no other line
// changes): `±`, `"` and the three metering marks, which the host writes as
// tokens. Multi-segment is the strip's `[◆]`, brackets round a filled
// diamond; centre-weighted (a ring) and spot (a small dot) are drawn to the
// same frame from the manual's icons -- UNCONFIRMED shapes.
enum : char { kMzMulti = 1, kMzCenter = 2, kMzSpot = 3, kMzPlusMinus = 4, kMzSeconds = 5 };
constexpr double kMzColumn = 0.6;

std::string mzs_tokens(std::string s) {
    const struct { const char* from; char to; } k[] = {
        {"{meter:multi}", kMzMulti}, {"{meter:center}", kMzCenter}, {"{meter:spot}", kMzSpot},
        {"\xC2\xB1", kMzPlusMinus}, {"\"", kMzSeconds},
    };
    for (const auto& r : k)
        for (size_t p = s.find(r.from); p != std::string::npos; p = s.find(r.from, p + 1)) s.replace(p, std::strlen(r.from), 1, r.to);
    return s;
}

// A glyph's rows (7, top first; '#' lit), its columns in `ncol`; null for a space.
const char* const* mzs_glyph(char ch, int& ncol) {
    static const char* const kMulti[7] = {"####...#...####", "##....###....##", "##...#####...##", "##..#######..##",
                                          "##...#####...##", "##....###....##", "####...#...####"};
    static const char* const kCenter[7] = {"####.......####", "##....###....##", "##...#...#...##", "##..#.....#..##",
                                           "##...#...#...##", "##....###....##", "####.......####"};
    static const char* const kSpot[7] = {"####.......####", "##...........##", "##.....#.....##", "##....###....##",
                                         "##.....#.....##", "##...........##", "####.......####"};
    static const char* const kPm[7] = {"..##..", "..##..", "######", "..##..", "..##..", "......", "######"};
    static const char* const kSec[7] = {"##.##.", "##.##.", "##.##.", "......", "......", "......", "......"};
    switch (ch) {
        case kMzMulti: ncol = 15; return kMulti;
        case kMzCenter: ncol = 15; return kCenter;
        case kMzSpot: ncol = 15; return kSpot;
        case kMzPlusMinus: ncol = 6; return kPm;
        case kMzSeconds: ncol = 6; return kSec;
        default: break;
    }
    static const uint8_t kZero[7] = {0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E};
    static char buf[7][7];
    static const char* rows[7];
    const uint8_t* g = ch == '0' ? kZero : glyph5x7(ch);
    if (!g) return nullptr;
    for (int r = 0; r < 7; ++r) {
        const unsigned bits = (unsigned(g[r]) << 1) | g[r];          // bold: six columns
        for (int c = 0; c < 6; ++c) buf[r][c] = (bits & (0x20u >> c)) ? '#' : '.';
        buf[r][6] = 0;
        rows[r] = buf[r];
    }
    ncol = 6;
    return rows;
}

// Lays a field out with its ink centred on `s_c` and its foot on `foot_t`
// (glyphs toward smaller t), each dot a disc. Returns the ink's length;
// measures only with `out` null.
double mzs_field(const std::string& text, double h, double s_c, double foot_t, std::vector<Op>* out) {
    // dots 1.2 rows across, so the rows fuse as the strip's do; the ink is h tall
    const double p = h / 7.2, cp = kMzColumn * p, r = 0.6 * p;
    double lo = 1e30, hi = -1e30, x = 0.0;
    std::vector<std::pair<double, double>> dots;
    for (char ch : text) {
        int ncol = 0;
        const char* const* g = ch == ' ' ? nullptr : mzs_glyph(ch, ncol);
        if (!g) { x += 4.0 * cp; continue; }
        for (int row = 0; row < 7; ++row)
            for (int c = 0; c < ncol; ++c)
                if (g[row][c] == '#') {
                    dots.push_back({x + c * cp, (6 - row) * p});
                    lo = std::min(lo, x + c * cp);
                    hi = std::max(hi, x + c * cp);
                }
        x += (ncol + 1) * cp;
    }
    if (dots.empty()) return 0.0;
    const double len = hi - lo + 2.0 * r;
    if (out)
        for (const auto& d : dots) {
            Op op;
            op.kind = Op::Circle;
            op.pts = {s_c - 0.5 * len + r + (d.first - lo), foot_t - r - d.second};
            op.size_mm = r;
            out->push_back(op);
        }
    return len;
}

// The film edge -- the stock's own (`edge_look_for`), measured on the owner's
// strips in reference_film/ (2026-10-03). Until then every stock carried
// Kodak's marks ("we assumed it wrong", the owner, 2026-10-03); now Fujifilm's
// slides, its negatives, Kodak's cine stock and Kodak's own each have their
// layout, and a stock with no reference says whose it borrows (kEdgeLooks).
void imprint_groups(const OverscanLayout& L, const Params& params, double frame_w_mm, double frame_h_mm,
                    std::vector<Group>& out) {
    const OverscanParams& o = params.film_render.overscan;
    const DateImprintParams& d = params.film_render.date_imprint;
    const uint64_t cam = uint64_t(uint32_t(o.camera_seed)), frm = uint64_t(uint32_t(o.frame_seed));
    Rng rf(stream(frm ^ (cam << 32), kFrame, 7));

    const double s_min = L.cs - 0.75 * (L.vertical ? L.canvas_h : L.canvas_w) * L.px;
    const double s_max = L.cs + 0.75 * (L.vertical ? L.canvas_h : L.canvas_w) * L.px;
    const EdgeLook& look = edge_look_for(params.film.info.stock);
    const double e_edge = kMidGrey * std::pow(2.0, look.ev);

    auto group_for = [&](const double rgb[3], double e, double blur_mm) {
        Group g;
        for (int c = 0; c < 3; ++c) g.exposure[c] = rgb[c] * e;
        g.blur_mm = blur_mm;
        return g;
    };
    auto rect = [](double s0, double t0, double s1, double t1) {
        Op op;
        op.kind = Op::Poly;
        op.pts = {s0, t0, s1, t0, s1, t1, s0, t1};
        return op;
    };
    auto helv = [](const char* font, double cap_mm, double cap_per_em, double hscale, double tracking) {
        Op op;
        op.font = font; op.size_mm = cap_mm / cap_per_em; op.hscale = hscale; op.tracking_mm = tracking;
        return op;
    };

    // The edge print has a slot between the numbers; text longer than the
    // slot would run under the next number and over itself. Helvetica's caps
    // average ~0.68 em, so that is the width taken: whole words are dropped
    // from the end until it fits, and the first word is cut if it alone does
    // not. A stock's name fits; this is for a host that sends anything.
    auto fit_edge_text = [](std::string text, double slot_mm, double size_mm, double tracking_mm) {
        const double per_char = 0.68 * size_mm + tracking_mm;
        const size_t max_chars = size_t(std::max(1.0, std::floor(slot_mm / per_char)));
        if (text.size() <= max_chars) return text;
        const size_t cut = text.rfind(' ', max_chars);
        if (cut != std::string::npos && cut > 0) return text.substr(0, cut);
        return text.substr(0, max_chars);
    };
    // The same for the 5x7 face, whose advance is fixed.
    auto fit_matrix_text = [](std::string text, double slot_mm, double cap, double xscale, bool bold) {
        while (!text.empty() && matrix_text(text, cap, xscale, bold, 0, 0, nullptr) > slot_mm) {
            const size_t cut = text.rfind(' ');
            text = (cut != std::string::npos && cut > 0) ? text.substr(0, cut) : text.substr(0, text.size() - 1);
        }
        return text;
    };
    // The same for a dot face.
    auto fit_dots = [](std::string text, double slot_mm, const DotFace& f, double ps, double d, double space) {
        while (!text.empty() && dot_text(text, f, ps, 1.0, d, space, 0, 0, nullptr) > slot_mm) {
            const size_t cut = text.rfind(' ');
            text = (cut != std::string::npos && cut > 0) ? text.substr(0, cut) : text.substr(0, text.size() - 1);
        }
        return text;
    };
    if (L.valid && L.perforated) {
        // Film data on a half-frame grid (4 perforations = 19.00 mm) anchored
        // to the perforations; `n0` is which frame this is.
        // The owner's number when set (`overscan_frame_number`), else the seed's.
        const int n0 = o.frame_number > 0 ? o.frame_number : 1 + int(uint64_t(uint32_t(o.frame_seed)) % 34u);
        const double grid0 = L.perf_phase + 0.62;
        // Discs 0.114 mm across on a 0.1155 x 0.0984 mm grid cover 0.9 of the
        // area a solid mark would (0.74 on 120's larger grid): a band that is all dots is exposed that much
        // more, so the print is as dense as the strip it was measured on.
        const double e_135 = look.k135 == Edge135::FujiSlide ? e_edge * kDotFill : e_edge;
        Group top = group_for(L.edge_rgb, e_135, 0.022);
        Group bot = group_for(L.edge_rgb, e_135, 0.022);
        const double W = L.film_w, kCap = 0.714;                 // Helvetica Neue's cap height per em
        // A dot of Fujifilm's print, mm across: smaller than the dots' spacing,
        // so that the develop spreads it to the 0.145 mm footprint the strips
        // show (a one-dot stroke 5 px wide at 31 px/mm) and no further -- the
        // strokes stay beaded at their edges instead of fusing into bars.
        const double kDot = 0.114;
        const bool fuji_neg = look.k135 == Edge135::FujiNeg;
        const bool ilford = look.k135 == Edge135::Ilford;
        const int dx = (look.k135 == Edge135::Kodak || fuji_neg || ilford) ? dx_extract_for(params.film.info.stock) : -1;
        // The DX code (ISO 1007): 31 modules. Read back off the references it
        // is 12.64-12.78 mm long on Kodak-made film (Gold 200, Portra 160,
        // C200) and 14.1 mm on Fujifilm's X-Tra 400 -- not the 13.0 assumed --
        // and 13.06 mm on Ilford's HP5 Plus.
        const double mod = (fuji_neg ? 14.1 : ilford ? 13.06 : 12.7) / 31.0;
        const double clock_t0 = W - 2.17, data_t0 = W - 0.87, data_t1 = W + 0.10;
        const int m_lo = int(std::floor((s_min - grid0) / 19.0)) - 1, m_hi = int(std::ceil((s_max - grid0) / 19.0)) + 1;
        auto dx_code = [&](double s, int num, bool a_half, std::vector<Op>& dst) {
            if (dx < 0) return;
            // as runs of black modules so neighbours do not seam
            int bits[23];
            dx_bits(dx, std::max(0, num), a_half, bits);
            int clock[31], data[31];
            for (int i = 0; i < 31; ++i) {
                clock[i] = (i < 5 || i >= 28) ? 1 : ((i - 5) % 2);
                data[i] = i < 5 ? (i % 2 == 0) : (i >= 28 ? ((i - 28) % 2 == 0) : bits[i - 5]);
            }
            for (int track = 0; track < 2; ++track) {
                const int* row = track == 0 ? clock : data;
                const double ta = track == 0 ? clock_t0 : data_t0, tb = track == 0 ? data_t0 : data_t1;
                for (int i = 0; i < 31;) {
                    if (!row[i]) { ++i; continue; }
                    int j = i;
                    while (j < 31 && row[j]) ++j;
                    dst.push_back(rect(s + i * mod, ta, s + j * mod, tb + (track == 0 ? 0.01 : 0.0)));
                    i = j;
                }
            }
        };
        // an arrow along the film, pointing the way it winds on
        auto wind_arrow = [&](double a0, double a1, double tc, double head, double half_h) {
            bot.ops.push_back(rect(a0, tc - 0.09, a1 - 0.75 * head, tc + 0.09));
            Op h;
            h.kind = Op::Poly;
            h.pts = {a1 - head, tc - half_h, a1, tc, a1 - head, tc + half_h};
            bot.ops.push_back(h);
        };
        // No print known (`EdgeLook::print`): no name, numbers, arrows or bars; the stripes below stay.
        if (look.print && look.guide != GuidePrint::Only120) for (int m = m_lo; m <= m_hi; ++m) {
            // Kodak's and X-Tra's grids are half a frame on from the perforation
            // the DX code starts at: "18A" under the frame's middle, "19" at its
            // right end (Gold 200, Portra 800; "10A" / "11" on X-Tra 400), with
            // the name inside the frame; the slides put "N" at the left end.
            const double s = grid0 + 19.0 * m + ((look.k135 == Edge135::Kodak || fuji_neg) ? 19.0 : 0.0);
            const int half = 2 * n0 + m;
            const int num = half / 2 - (half < 0 && half % 2 ? 1 : 0);
            const bool a_half = (half % 2) != 0;
            if (look.k135 == Edge135::Kodak) {
                // Measured on Gold 200, Portra 160, Portra 800 and UltraMax 400
                // (and C200): the stock name and the full-frame numbers on the
                // top band, caps 1.18-1.26 mm (1.22) on a baseline 1.48-1.58 mm
                // from the edge (1.53); each number 0.9 mm along from the one
                // under it, the name starting 8.1-8.9 mm after a number. The
                // numerals are wider than Helvetica Bold's (x1.25, every strip).
                // C200 prints them in a regular weight, caps 1.07 mm at 1.69.
                const bool light = look.light_numbers;
                const double cap_t = light ? 1.07 : 1.22, base_t = light ? 1.69 : 1.53;
                // The widened bold numerals are tracked apart (0.25 mm), or the develop
                // blooms "22" into one shape; the strips' "19", "24", "25" keep a gap.
                Op op = helv(light ? "HelveticaNeue" : "HelveticaNeue-Bold", cap_t, kCap, light ? 1.0 : 1.25, light ? 0.04 : 0.25);
                if (!a_half) {
                    op.text = std::to_string(num); op.s = s + 16.9; op.t = base_t; top.ops.push_back(op);
                } else if (!o.edge_text.empty()) {
                    // From the name to the next number at s + 19 + 16.9, less a space.
                    const double s0 = s + (light ? 5.1 : 6.4);
                    Op tx = helv("HelveticaNeue-Bold", cap_t, kCap, 1.0, 0.06);
                    tx.text = fit_edge_text(o.edge_text, 19.0 + 16.9 - (s0 - s) - 2.0, tx.size_mm, 0.06);
                    tx.s = s0; tx.t = base_t;
                    const size_t sp = tx.text.find(' ');
                    if (light && sp != std::string::npos) {
                        // "FUJI" bold, "200" regular, 1.3 mm apart
                        Op rest = tx;
                        rest.font = "HelveticaNeue";
                        rest.text = tx.text.substr(sp + 1);
                        tx.text = tx.text.substr(0, sp);
                        rest.s = s0 + text_width(tx.font, tx.size_mm, tx.text, tx.tracking_mm, 1.0) + 1.3;
                        top.ops.push_back(rest);
                    }
                    top.ops.push_back(tx);
                    if (look.name_blocks && !light) {
                        double b0 = s0 + text_width(tx.font, tx.size_mm, tx.text, tx.tracking_mm, 1.0) + 0.58;
                        for (int k = 0; k < 2; ++k, b0 += 1.09 + 0.43)
                            top.ops.push_back(rect(b0, base_t - cap_t, b0 + 1.09, base_t));
                    }
                }
                // The bottom band: the DX code, then the frame number -- "13"
                // at caps 1.40 mm on a baseline 0.14 mm from the edge, or "12A"
                // at caps 0.90 mm 0.84 mm from it over an arrow 3.6 mm long
                // centred 0.28 mm from it (Gold 200, Portra 160); the number
                // 3.3 mm past the code's end, "12A" 2.6 mm, the arrow 1.8 mm.
                dx_code(s, num, a_half, bot.ops);
                Op nb = helv(light ? "HelveticaNeue" : "HelveticaNeue-Bold", 1.40, kCap, light ? 1.0 : 1.25, light ? 0.03 : 0.25);
                if (a_half) {
                    nb.text = std::to_string(num) + "A";
                    nb.size_mm = 0.90 / kCap; nb.s = s + 15.3; nb.t = W - 0.84;
                    bot.ops.push_back(nb);
                    wind_arrow(s + 14.47, s + 18.07, W - 0.28, 0.6, 0.26);
                } else {
                    nb.text = std::to_string(num);
                    nb.s = s + 16.0; nb.t = W - 0.14;
                    bot.ops.push_back(nb);
                }
            } else if (fuji_neg) {
                // X-Tra 400 (32.0 px/mm): numbers on both bands, the full
                // ones 15.25 mm after a code's start on the bottom band and
                // 15.75 on the top, the A ones after an arrow ("->10A"). They
                // are Fujifilm's dots (0.113 mm apart on this strip's bars),
                // not a condensed Helvetica as drawn until 2026-10-04. The top
                // band also carries the stock's code in the names' face,
                // 5.5 mm into every other half frame ("S-400"); the half
                // frames between carry a batch code ("H74") that is not
                // drawn, since we have one strip and no rule for it. The red
                // and green lines along that strip's perforations are its
                // camera's, not the film's. Its bars and its arrow are dotted
                // on the strip too; they are still drawn solid.
                // One cropped strip: its numbers are the two-dot face on both
                // bands, closer set than the slides' ("10A" 2.7 mm long, a
                // character every 0.9 mm), twelve rows 1.2 mm tall.
                const std::string n = std::to_string(num) + (a_half ? "A" : "");
                const double ps = 0.090;
                dot_text(n, kFaceSmall, ps, kDotT, kDot, 4.0, s + (a_half ? 16.38 : 15.75), 1.60, &top.ops);
                if (a_half && !o.edge_text.empty())
                    dot_text(fit_dots(o.edge_text, 9.8, kFaceNames, kDotS, kDot, 4.0), kFaceNames, kDotS, kDotT, kDot, 4.0,
                             s + 5.5, 1.50, &top.ops);
                dx_code(s, num, a_half, bot.ops);
                dot_text(n, kFaceSmall, ps, kDotT, kDot, 4.0, s + (a_half ? 16.1 : 15.25), a_half ? W - 0.41 : W - 0.31,
                         &bot.ops);
                if (a_half) wind_arrow(s + 14.6, s + 15.85, W - 1.0, 0.55, 0.3);
            } else if (look.k135 == Edge135::FujiSlide) {
                // RVP50 (31.2 px/mm), RDPIII (21.5) and the owner's RDP III
                // strip (31.0): no DX bars, everything in dots. The frame
                // number in the numbers' face on both bands at the same place
                // (16 rows, 51 px of 31 tall; baselines 1.80 mm from the top
                // edge and 0.27 from the bottom one), its left 0.43 mm before
                // a perforation's centre; the stock name in the names' face
                // 16.0-16.3 mm after it (9 rows, a character every nine dots,
                // 1.04 mm; the words ten dots apart); at the half frame, on
                // the bottom band only, "36" (the roll's length, 3 x 5 dots),
                // the arrow and "12A" in the two-dot face, 0.28 mm past its
                // point.
                // +3.5: with the camera's phase pinned (above) the number starts
                // 0-1.5 mm into the frame, as "27" does on RDPIII.png (RVP50.png
                // was shot on a camera loaded half a frame off; Provia's is used).
                const double sn = L.perf_phase + 0.56 + 3.5 + 19.0 * m;
                if (!a_half) {
                    const std::string n = std::to_string(num);
                    dot_text(n, kFaceNumbers, kDotS, kDotT, kDot, 4.0, sn, 1.80, &top.ops);
                    dot_text(n, kFaceNumbers, kDotS, kDotT, kDot, 4.0, sn + 0.1, W - 0.27, &bot.ops);
                    if (!o.edge_text.empty())
                        dot_text(fit_dots(o.edge_text, 21.0, kFaceNames, kDotS, kDot, 10.0), kFaceNames, kDotS, kDotT, kDot,
                                 10.0, sn + 16.0, 1.77, &top.ops);
                } else {
                    const double sa = sn - 19.0;                 // the full frame this half belongs to
                    dot_text("36", kFaceTiny, 0.135, kDotT, kDot, 4.0, sa + 14.75, W - 0.40, &bot.ops);
                    // The arrow is dots too -- 22 across, 12 down, read off the
                    // RDP III strip and RVP50.png: a box two dots thick, open
                    // toward a head whose sides are five or six dots thick and
                    // step two dots a row to a point. It was drawn as a thin
                    // pentagon outline in 0.19 mm strokes ("the arrow is not
                    // correct", the owner, 2026-10-04).
                    static const char* const kArrow[12] = {
                        "#############.........", "###############.......", "##.........######.....", "##...........######...",
                        "##.............######.", "##...............#####", "##...............#####", "##.............######.",
                        "##...........######...", "##.........######.....", "###############.......", "#############.........",
                    };
                    const double foot = W - 0.40;                // the arrow and "12A" stand on one line
                    dot_rows(kArrow, 12, 22, sa + 16.05 + 0.5 * kDot, foot - 0.5 * kDot - 11 * kDotT, kDotS, kDotT, kDot, &bot.ops);
                    dot_text(std::to_string(num) + "A", kFaceSmall, kDotS, kDotT, kDot, 4.0, sa + 18.88, foot, &bot.ops);
                }
            } else if (look.k135 == Edge135::FP4) {
                // Eight holes per designation. The number sits below it,
                // on the frame boundary. A small right wedge precedes "nA".
                if (num < 0 || (o.frame_number == 0 && num > 36)) continue;
                const double sn = s + 38.0;
                const std::string label = std::to_string(num) + (a_half ? "A" : "");
                if (a_half) {
                    Op wedge;
                    wedge.kind = Op::Poly;
                    wedge.pts = {sn - 2.05, W - 1.56, sn - 0.55, W - 1.06, sn - 2.05, W - 0.56};
                    bot.ops.push_back(wedge);
                    matrix_text(label, 0.94, 1.0, false, sn - 0.15, W - 0.59, &bot.ops);
                } else {
                    const double w = matrix_text(label, 1.56, 1.0, true, 0, 0, nullptr);
                    matrix_text(label, 1.56, 1.0, true, sn - w * 0.5, W - 0.28, &bot.ops);
                    matrix_text(fit_matrix_text(o.edge_text, 19.2, 1.50, 1.045, false),
                                1.50, 1.045, false, sn - 7.5, 1.80, &top.ops);
                }
            } else if (ilford) {
                // HP5 Plus (one 135 strip, 29.7 px/mm): what Kodak prints,
                // turned half a turn -- with the picture upright the bars run
                // along the top band and the name reads upside down along the
                // bottom one. So it is laid out here as it reads (`u` from the
                // code's start, `v` from the name's edge) and turned at the end.
                // Measured: the code 13.06 mm long, a 5-module bar first as
                // read, starting 1.89 mm past a perforation's centre, one every
                // 19 mm; the name in a square 5x7 face, caps 1.50 mm on a
                // baseline 1.85 mm from its edge, a character every 1.26 mm,
                // starting 8.7 mm after the start of the code beyond the
                // frame's end; and beside it a batch number ("5847-1...") that
                // is not drawn, since one strip gives no rule for it.
                // ASSUMED: the frame numbers. The strip is cropped through
                // them: what shows is that they stand in the gaps between the
                // codes with their tops 1.95 mm from the edge. Their face (the
                // name's, bold), "N" and "NA" and which gap holds which
                // (Kodak's order, turned) are not measured.
                const double c = L.perf_phase + kIlfordCode + 19.0 * (m + 1);   // where the code starts, in s
                const size_t t0 = top.ops.size(), b0 = bot.ops.size();
                dx_code(0.0, num, a_half, top.ops);
                if (a_half) {
                    matrix_text(std::to_string(num) + "A", 1.20, 1.0, false, 14.9, W - 0.35, &top.ops);
                    if (!o.edge_text.empty())
                        matrix_text(fit_matrix_text(o.edge_text, 26.0, 1.50, 1.0, false), 1.50, 1.0, false, 8.7, 1.85, &bot.ops);
                } else {
                    matrix_text(std::to_string(num), 1.60, 1.0, true, 14.6, W - 0.35, &top.ops);
                }
                auto turn = [&](std::vector<Op>& ops, size_t from) {
                    for (size_t i = from; i < ops.size(); ++i)
                        for (size_t k = 0; k + 1 < ops[i].pts.size(); k += 2) {
                            ops[i].pts[k] = c - ops[i].pts[k];
                            ops[i].pts[k + 1] = W - ops[i].pts[k + 1];
                        }
                };
                turn(top.ops, t0);
                turn(bot.ops, b0);
            } else if (look.k135 == Edge135::CineStill) {
                // CineStill 800T (three frames, two rolls and two cameras;
                // 25.8 and 11.9 px/mm from the 4.75 mm perforation pitch):
                // printed against the perforations, not the camera, so every
                // offset below holds on both rolls to 0.2 mm.
                //   The name band (above the frame): the host's text alone, in
                // a square 5x7 face -- caps 1.47 mm with their tops 0.19 mm
                // from the edge (baseline 1.67), a character every 1.38 mm
                // (cells 0.23 along by 0.21 across), once a frame, starting
                // 6.4 mm before the frame's number. On the strips it runs on
                // across the frame's end ("ESTILL 800T" at one end, "CIN" at
                // the other).
                //   The number band: "N" in a heavy monospaced face, caps 1.78 mm
                // standing on the film's edge, digits 1.63 mm apart, 0.79 mm
                // past a perforation's centre; 18.4 mm on, a stepped arrow
                // (1.59 x 0.97 mm in four tiers to a needle, its foot 0.43 mm
                // from the edge) and "NA" in the same face, caps 1.09 mm,
                // 1.06 mm a character, 0.21 mm after the arrow. No DX bars.
                // The face is Menlo Bold, widened: its footed "1" with the
                // solid wedge flag and its straight-backed "2" are the strip's.
                // Those are the strips' inked sizes; each mark is drawn smaller
                // by what the develop spreads it (~0.05 mm a side at this
                // exposure), so the render measures what the strips do: name
                // caps 1.51, "12" 1.78 tall and 3.17 long (3.22), the arrow
                // 1.63 x 1.03, "12A" 1.12 tall, all within 0.1 mm of them.
                const int f = (m >= 0) ? m / 2 : -((1 - m) / 2);   // floor(m / 2)
                const bool numbered = (m - 2 * f) == 0;
                const double sN = L.perf_phase + 6.34 + 19.0 * (2 * f);
                const int num = n0 + f;
                auto mono = [&](const std::string& tx, double cap, double hs, double s0, double base) {
                    Op op;
                    op.font = "Menlo-Bold"; op.size_mm = cap / 0.729; op.hscale = hs; op.scale_advances = true;
                    op.text = tx; op.s = s0; op.t = base;
                    bot.ops.push_back(op);
                };
                if (numbered) {
                    mono(std::to_string(num), 1.68, 1.28, sN, W - 0.02);
                    if (!o.edge_text.empty())
                        matrix_text(fit_matrix_text(o.edge_text, 36.0, 1.38, 1.16, false), 1.38, 1.16, false, sN - 6.21, 1.64,
                                    &top.ops);
                } else {
                    const double sa = sN + 18.59, tc = W - 0.915;
                    // the arrow's tiers, foot to needle: (end along, half height)
                    static const double kTier[4][2] = {{0.37, 0.455}, {0.80, 0.365}, {1.08, 0.235}, {1.50, 0.094}};
                    double a0 = 0.0;
                    for (const auto& tr : kTier) {
                        bot.ops.push_back(rect(sa + a0, tc - tr[1], sa + tr[0] + 0.01, tc + tr[1]));
                        a0 = tr[0];
                    }
                    mono(std::to_string(num) + "A", 1.00, 1.25, sa + 1.50 + 0.25, W - 0.50);
                }
            } else {
                // Cine (Eastman 5207, 22.8 px/mm): one line beside the bottom
                // perforations -- the host's text in a square 5x7 face, caps
                // 0.88 mm on a baseline 0.47 mm from the edge, 0.70 mm a
                // character -- and a dash (1.16 x 0.22 mm, centred 0.80 from
                // the edge) every 38 mm, 8 perforations. The text starts
                // 10.1 mm after a dash. Its own period is at least 41.5 mm
                // (the strip shows one line and no second); every other dash
                // is assumed. No frame numbers, no bars, nothing on the top band.
                if (half % 2 == 0) {
                    const double sd = s + 2.06;
                    bot.ops.push_back(rect(sd, W - 0.91, sd + 1.16, W - 0.69));
                    if (((half / 2) % 2 + 2) % 2 == 0 && !o.edge_text.empty()) {
                        const std::string tx = fit_matrix_text(o.edge_text, 27.4, 0.88, 0.93, false);
                        matrix_text(tx, 0.88, 0.93, false, sd + 10.1, W - 0.47, &bot.ops);
                    }
                }
            }
        }
        out.push_back(top);
        out.push_back(bot);
        if (L.stripes) {
            // Fujifilm's edge stripes (API-SPEC §21.4), on both edges
            // in the perforation rows: a solid green line and a red one broken
            // every half of 38 mm (one frame, 8 perforations), on the 19 mm
            // grid the rest of the print keeps. The holes are punched through
            // them. Factory print, so scaled by `edge_gain` with the rest.
            Group green = group_for(L.stripe_g_rgb, e_edge, 0.022);
            Group red = group_for(L.stripe_r_rgb, e_edge, 0.022);
            for (int side = 0; side < 2; ++side) {
                auto band_t = [&](double from_edge, double width, double& t0, double& t1) {
                    const double c = side == 0 ? from_edge : W - from_edge;
                    t0 = c - 0.5 * width; t1 = c + 0.5 * width;
                };
                double t0, t1;
                band_t(kStripeG, kStripeGW, t0, t1);
                green.ops.push_back(rect(s_min, t0, s_max, t1));
                band_t(kStripeR, kStripeRW, t0, t1);
                const int k_lo = int(std::floor((s_min - grid0) / kStripePeriod)) - 1;
                const int k_hi = int(std::ceil((s_max - grid0) / kStripePeriod)) + 1;
                for (int k = k_lo; k <= k_hi; ++k) {
                    const double a = grid0 + k * kStripePeriod;
                    red.ops.push_back(rect(a, t0, a + 0.5 * kStripePeriod, t1));
                }
            }
            out.push_back(green);
            out.push_back(red);
        }
    } else if (L.valid && !L.holes) {
        // (ks65, API-SPEC §21.3: 65 mm cine film slit to 120 carries no 120
        // backing-paper-era print; its own margin print is trimmed away.)
        // 120. Not sprocket-locked, so where the marks land relative to the
        // frame is the frame's draw. The print is the film's, at a fixed
        // distance from its edge, whatever the gate (except a shouldered
        // gate's recess, where it runs between the ears).
        const bool dual = look.k120 == Edge120::FujiDual;
        const double e_120 = (look.k120 == Edge120::Fuji || dual) ? e_edge * kDotFill : e_edge;
        Group top = group_for(L.edge_rgb, e_120, 0.038);
        Group bot = group_for(L.edge_rgb, e_120, 0.038);
        if (!look.print || look.guide == GuidePrint::Only135) {
            // No print known (`EdgeLook::print`): the 120 edge is the film alone.
        } else if (look.k120 == Edge120::Delta400) {
            // The centre strip in Good Boy shows numbers 7 through 11.
            // 7 anchors a separate sequence of names on the opposite edge.
            const double first = rf.uni(0.0, 41.0);
            const int n0 = o.frame_number > 0 ? o.frame_number : 1 + int(rf.uni(0.0, 15.0));
            for (int j = int(std::floor((s_min - first) / 41.0)) - 1;
                 j <= int(std::ceil((s_max - first) / 41.0)) + 1; ++j) {
                const int num = n0 + j;
                if (num < 1 || (o.frame_number == 0 && num > 19)) continue;
                const double sn = first + j * 41.0;
                const auto label = std::to_string(num);
                const double w = matrix_text(label, 1.22, 1.0, true, 0, 0, nullptr);
                matrix_text(label, 1.22, 1.0, true, sn - w * 0.5, 1.65, &top.ops);
                Op wedge;
                wedge.kind = Op::Poly;
                wedge.pts = {sn + 6.0, 0.44, sn + 2.5, 1.04, sn + 6.0, 1.64};
                top.ops.push_back(wedge);
            }
            const double origin = first + (7 - n0) * 41.0 + 8.5;
            const auto name = fit_matrix_text(o.edge_text, 18.5, 1.15, 0.98, false);
            for (int j = int(std::floor((s_min - origin) / 68.0)) - 1;
                 j <= int(std::ceil((s_max - origin) / 68.0)) + 1; ++j)
                matrix_text(name, 1.15, 0.98, false, origin + j * 68.0, L.film_w - 0.42, &bot.ops);
        } else if (look.k120 == Edge120::Fuji || dual) {
            // Pro 400H (6x7, 16.3 px/mm; Actual_Pro400h.jpg, 14.5), RVP50
            // (6x6) and RDPIII (645): one edge only, in a 5x7 dot matrix --
            // caps 1.05 mm (16 px of 14.5, a pixel of it the scan's blur), a
            // character every 0.967 mm (14 px), zeros slashed ("PRO4ØØH") --
            // on a baseline ~1.6 mm from the edge. Drawn at 1.15-1.17 mm with
            // every cell a full square until 2026-10-04, the letters stood a
            // tenth too tall and their counters closed in the develop. Every 41.1 mm a frame number, a filled
            // marker pointing back at it 1.45 mm on (2.15 x 1.15 mm, a tail
            // behind the triangle), the stock name 4.95 mm after the marker,
            // and on Pro 400H a code ("EFCDCD", caps 0.86) 13.2 mm after the
            // name. Ending 3.7 mm before each number: the maker's mark before
            // the even ones, a three-digit roll number (525, 145, 076 on the
            // three strips; drawn per frame here) before the odd ones.
            // The maker's mark is the host's, like the name: the first word
            // of `edge_text` when it has more than one ("FUJI PRO400H" prints
            // "FUJI" and "PRO400H"), and none for a single word. The engine
            // prints no maker's name of its own, so a host that shows display
            // names of its own carries none of the real ones.
            std::string maker, name = o.edge_text;
            if (const size_t sp = name.find(' '); sp != std::string::npos) {
                maker = name.substr(0, sp);
                const size_t rest = name.find_first_not_of(' ', sp);
                name = rest == std::string::npos ? std::string() : name.substr(rest);
            }
            // The 120 print's dots are larger and further apart than the 135
            // one's: a character every 0.967 mm (six dots of 0.161) and seven
            // rows 1.05 mm tall (0.148 apart). The code after the name
            // ("EFCDCD") is on the 135 grid: 0.74 mm tall, a character every 0.69.
            const double P = 41.1, ps = 0.161, pt = 0.148, d120 = 0.15, dcode = 0.114;
            auto big = [&](const std::string& tx, double s0, double base, std::vector<Op>* out_ops) {
                return dot_text(tx, kFace57, ps, pt, d120, 4.0, s0, base, out_ops);
            };
            const double roll = rf.uni(0.0, 2.0 * P);
            int n0 = 1 + int(rf.uni(0.0, 14.0));
            const int lot = int(rf.uni(0.0, 1000.0)) % 1000;
            // With a number set, it goes on this frame's mark: the first one
            // along the picture (s >= 0), the rest counting from it.
            if (o.frame_number > 0) n0 = o.frame_number - int(std::ceil(roll / P));
            const double tb = L.top_recess > 0 ? std::max(0.9, L.gate_t0 + L.top_recess - 0.85) : 1.60;
            const int j_lo = int(std::floor((s_min + roll) / P)) - 1, j_hi = int(std::ceil((s_max + roll) / P)) + 1;
            for (int j = j_lo; j <= j_hi; ++j) {
                const double sn = -roll + j * P;
                const int n = n0 + j;
                if (dual) {
                    // AF3-207U pp. 19 and 79 identify this earlier 120 family by
                    // an outlined right arrow between the lower code and number.
                    // Reuse the 41.1 mm pitch and 5x7 dots, not the newer tack.
                    // Leave serials and laboratory letters blank.
                    if (n < 1 || (n > 19 && o.frame_number == 0)) continue;
                    const double base = L.film_w - 0.34;
                    const double w = big(name, 0, 0, nullptr);
                    big(o.edge_text, sn - w - 5.0, tb, &top.ops);
                    big(name, sn - w - 3.6, base, &bot.ops);
                    static const char* const outline[7] = {"##########...", "#.........#..", "#..........#.", "#...........#",
                                                           "#..........#.", "#.........#..", "##########..."};
                    dot_rows(outline, 7, 13, sn - 2.85, base - 0.5 * d120 - 6 * pt, ps, pt, d120, &bot.ops);
                    big(std::to_string(n), sn, base, &bot.ops);
                    continue;
                }
                char lotbuf[8];
                std::snprintf(lotbuf, sizeof lotbuf, "%03d", lot);
                const std::string before = (n % 2 == 0) ? maker :
                    (look.guide == GuidePrint::Legacy ? std::string(lotbuf) : std::string());
                const double wb = before.empty() ? 0.0 : big(before, 0, 0, nullptr);
                if (!before.empty()) big(before, sn - 3.7 - wb, tb, &top.ops);
                if (n < 1) continue;
                const std::string ns = std::to_string(n);
                const double wn = big(ns, sn, tb, &top.ops);
                // The marker is a tack in the same dots, 13 across and 7 down
                // (2.1 x 1.05 mm, as tall as the caps): a needle three dots
                // long, then three steps of three or four dots, each two rows
                // taller (Actual_Pro400h.jpg rows 288-303 at 14.5 px/mm; the
                // dots show on RVP50_6x6.png).
                static const char* const kTack[7] = {"..........###", "......#######", "...##########", "#############",
                                                     "...##########", "......#######", "..........###"};
                const double a = sn + wn + 1.45;
                dot_rows(kTack, 7, 13, a + 0.5 * d120, tb - 0.5 * d120 - 6 * pt, ps, pt, d120, &top.ops);
                if (!name.empty()) {
                    const bool has_code = look.code[0] != 0;
                    const double s0 = a + 4.95;
                    std::string tx = name;
                    const double slot = has_code ? 12.0 : P - 3.7 - 4.5 - (s0 - sn) - 1.0;
                    while (!tx.empty() && big(tx, 0, 0, nullptr) > slot) tx.pop_back();
                    big(tx, s0, tb, &top.ops);
                    if (has_code) dot_text(look.code, kFace57, kDotS, kDotT, dcode, 4.0, s0 + 13.2, tb, &top.ops);
                }
            }
        } else if (look.k120 == Edge120::CineStill) {
            // CineStill 800T (four 6x7 frames, two rolls; ~17.9 px/mm taking
            // the gate as 56 mm across -- the black rebate shows no film edge,
            // so distances from the edges assume the gate is centred). Both
            // bands upright with the picture; the name in a narrow sans (Arial
            // Narrow, x1.13), the numbers in an ordinary one's proportions
            // ("18" 1.55 mm long at caps 1.0: Helvetica Neue's). Caps are drawn
            // ~0.08 mm under the figures below, which the develop puts back:
            //   above the frame, the roll's count: "18" (caps 1.0 mm on a
            // baseline 1.66 mm from the edge) and 0.17 mm after it a solid
            // wedge 3.4 mm long and 1.23 mm tall pointing back at it, centred
            // on the digits, every 39.5 mm (38.8-39.9 on three frames; a
            // fourth, another roll, reads ~41 with its scale less certain);
            //   below it, a four-digit number and the host's name, caps 1.23 mm
            // on a baseline 0.43 mm from the edge: the number, 25.0 mm of bare
            // film (24.4-25.6), the name (11.4 mm), 26.6 mm (26.3-26.9), the
            // number again -- 66.6 mm a period.
            // The number is the roll's batch: 4789 on one roll, 4727 on the
            // other, and those two are all there is, so a frame takes one of
            // them. Not drawn: a dot after one single digit ("9.", once in
            // four frames) and a small "A" seen on one frame.
            auto narrow = [&](const std::string& tx, double cap, double hs, double s0, double base, std::vector<Op>& dst) {
                Op op;
                const bool digits = tx.find_first_not_of("0123456789") == std::string::npos;
                op.font = digits ? "HelveticaNeue" : "ArialNarrow";
                op.size_mm = cap / (digits ? 0.714 : 0.716); op.hscale = hs; op.scale_advances = true;
                op.text = tx; op.s = s0; op.t = base;
                dst.push_back(op);
                return text_width(op.font, op.size_mm, tx, 0.0, hs);
            };
            const double P = 39.5, roll = rf.uni(0.0, P);
            int n0 = 1 + int(rf.uni(0.0, 14.0));
            if (o.frame_number > 0) n0 = o.frame_number - int(std::ceil(roll / P));
            const double tb = L.top_recess > 0 ? std::max(1.2, L.gate_t0 + L.top_recess - 0.85) : 1.66;
            const int j_lo = int(std::floor((s_min + roll) / P)) - 1, j_hi = int(std::ceil((s_max + roll) / P)) + 1;
            for (int j = j_lo; j <= j_hi; ++j) {
                const int n = n0 + j;
                if (n < 1) continue;
                const double sn = -roll + j * P;
                const double wn = narrow(std::to_string(n), 0.92, 1.12, sn, tb, top.ops);
                Op w;
                w.kind = Op::Poly;
                const double a = sn + wn + 0.17, tc = tb - 0.5;
                w.pts = {a, tc, a + 3.35, tc - 0.58, a + 3.35, tc + 0.58};
                top.ops.push_back(w);
            }
            const double Q = 66.6, roll2 = rf.uni(0.0, Q);
            const std::string batch = rf.uni() < 0.5 ? "4789" : "4727";
            const double base = L.film_w - 0.43;
            const int k_lo = int(std::floor((s_min + roll2) / Q)) - 1, k_hi = int(std::ceil((s_max + roll2) / Q)) + 1;
            for (int k = k_lo; k <= k_hi; ++k) {
                const double sb = -roll2 + k * Q;
                const double wb = narrow(batch, 1.15, 1.0, sb, base, bot.ops);
                if (!o.edge_text.empty()) {
                    std::string tx = o.edge_text;
                    while (!tx.empty() && text_width("ArialNarrow", 1.15 / 0.716, tx, 0.0, 1.13) > 20.0) tx.pop_back();
                    narrow(tx, 1.15, 1.13, sb + wb + 25.0, base, bot.ops);
                }
            }
        } else {
            // Kodak (Portra 400, E100, Ektar 100 in 6x6; Gold 200, Portra 160
            // in 6x7): on one edge numbers counting along the roll every
            // ~49.5 mm with the stock name between them (from 10.2-11.3 mm
            // after a number on Portra 400 and Ektar), caps 1.10-1.15 mm on a
            // baseline ~1.55 mm from the edge, the numerals wide (x1.25); on the
            // other, triangles every ~29 mm (27-34 on the strips), 2.05 x
            // 1.12 mm, 0.54-1.70 mm from the edge, every other one followed by
            // a digit (caps 1.15).
            // The lettering, read off Gold200_6x7.png at 14.55 px/mm
            // (2026-10-04, after "the Kodak Gold 200, particularly 120 one
            // still got the text wrong", the owner). The maker's word and the
            // numbers are an extended black face: "KODAK" is 7.28 mm long at
            // caps 1.10 mm, its O 1.72 mm wide, stems 0.41 mm against bars
            // of 0.20, the letters just clear of each other; the numbers and
            // the digit by the triangle 1.2 mm a digit ("52" 2.47 mm, "9"
            // 1.24 mm wide). The stock's own words follow a gap of 2.5 mm --
            // not a word space -- in an ordinary bold: "200" is 2.75 mm,
            // 0.92 a digit. Portra's are lighter (Portra160_6x7.png,
            // Portra_400_6x6.png). Helvetica Neue Bold scaled x1.3 along the
            // line, advances and all, is that face once the develop has
            // spread it (stems 0.41-0.45 mm in a render).
            // Until then it was one string, its shapes widened x1.0-1.25 but
            // not its advances, tracked 0.30 mm to keep the letters apart:
            // "KODAK 200" 11.3 mm long with a word space in it, where the
            // film's is 12.5 mm with the gap, and digits 1.37 mm apart.
            const double kNumTrack = 0.04, kWide = 1.3, kHeadTrack = 0.0, kNameGap = 2.5;
            const double period = 49.5, cap = 1.13, size = cap / 0.714;
            const bool light_tail = params.film.info.stock.find("portra") != std::string::npos;
            const double roll = rf.uni(0.0, period);
            const int n0 = 12 + int(rf.uni(0.0, 40.0));
            // The stock name's baseline sits ~0.85 mm above the gate's edge where
            // it runs: the recess, on a shouldered gate (measured: 1.84 mm from the
            // film's edge on the 6x8 reference), so the ears reach into its band.
            const double t_top = L.top_recess > 0 ? std::max(0.9, L.gate_t0 + L.top_recess - 0.85) : 1.60;
            const double t_bot = L.film_w - 0.54;
            const int j_lo = int(std::floor((s_min + roll) / period)) - 1, j_hi = int(std::ceil((s_max + roll) / period)) + 1;
            for (int j = j_lo; j <= j_hi; ++j) {
                const double s = -roll + j * period;
                Op num;
                num.size_mm = size; num.tracking_mm = kNumTrack; num.hscale = kWide; num.scale_advances = true;
                num.text = std::to_string(n0 + j); num.s = s; num.t = t_top;
                top.ops.push_back(num);
                if (!o.edge_text.empty()) {
                    // The name sits centred between one number and the next,
                    // not at a fixed offset: "KODAK PORTRA 400" (27 mm) runs
                    // 12 mm after "49" and 13 mm before "50" on the 6x6 strip,
                    // "KODAK 200" 17.25 mm after "51" and 17.25 mm before "52"
                    // on Gold200_6x7.png. A fixed 10.8 mm put the short
                    // name at the wrong end of its gap (owner, 2026-10-03).
                    const std::string all = fit_edge_text(o.edge_text, period - 10.8 - 3.0, size, 0.30);
                    const size_t sp = all.find(' ');
                    Op head = num;                         // the maker's word, in the numbers' face
                    head.tracking_mm = kHeadTrack;
                    head.text = all.substr(0, sp);
                    Op tail;
                    tail.scale_advances = true;
                    tail.font = light_tail ? "HelveticaNeue-Medium" : "HelveticaNeue-Bold";
                    tail.size_mm = size; tail.hscale = 1.05; tail.tracking_mm = light_tail ? 0.08 : 0.03;
                    tail.t = t_top;
                    if (sp != std::string::npos) tail.text = all.substr(all.find_first_not_of(' ', sp));
                    const double gap = tail.text.empty() ? 0.0 : kNameGap;
                    const double wnum = text_width(num.font, size, num.text, num.tracking_mm, num.hscale);
                    const double whead = text_width(head.font, size, head.text, head.tracking_mm, head.hscale);
                    const double wtail = tail.text.empty() ? 0.0
                        : text_width(tail.font, size, tail.text, tail.tracking_mm, tail.hscale);
                    head.s = s + wnum + 0.5 * (period - wnum - whead - gap - wtail);
                    top.ops.push_back(head);
                    if (!tail.text.empty()) {
                        tail.s = head.s + whead + gap;
                        top.ops.push_back(tail);
                    }
                }
            }
            const double mark_period = 29.0, mroll = rf.uni(0.0, mark_period);
            const int k_lo = int(std::floor((s_min + mroll) / mark_period)) - 1, k_hi = int(std::ceil((s_max + mroll) / mark_period)) + 1;
            // With a number set, it goes by this frame's triangle: the first
            // numbered one along the picture (s >= 0; every other triangle
            // carries a digit), the rest counting from it, none below 1.
            int k_first = int(std::ceil(mroll / mark_period));
            if (((k_first % 2) + 2) % 2 != 0) ++k_first;
            const double mh = 1.12;
            for (int k = k_lo; k <= k_hi; ++k) {
                const double s = -mroll + k * mark_period;
                Op tri;
                tri.kind = Op::Poly;
                tri.pts = {s, t_bot - mh, s + 1.83 * mh, t_bot - 0.5 * mh, s, t_bot};
                bot.ops.push_back(tri);
                if (((k % 2) + 2) % 2 == 0) {
                    const int digit = o.frame_number > 0 ? o.frame_number + (k - k_first) / 2
                                                         : 1 + ((k / 2) % 9 + 9) % 9;
                    if (digit < 1) continue;
                    Op dg;
                    dg.size_mm = 1.15 / 0.714; dg.hscale = kWide; dg.tracking_mm = kNumTrack; dg.scale_advances = true;
                    dg.text = std::to_string(digit);
                    dg.s = s + 2.8; dg.t = t_bot;
                    bot.ops.push_back(dg);
                }
            }
        }
        out.push_back(top);
        out.push_back(bot);
    }

    // The manufacturer's printing is not uniform: each mark's density varies a
    // little (film data would fix it per roll; the frame's draw stands in).
    // A dot-matrix print's dots are one mark between them: they vary a little
    // each, not as much as one mark from the next.
    for (Group& g : out)
        for (Op& op : g.ops)
            op.gain = op.kind == Op::Circle ? std::clamp(0.92 + 0.03 * rf.normal(), 0.8, 1.0)
                                            : std::clamp(0.80 + 0.2 * rf.uni() + 0.05 * rf.normal(), 0.6, 1.0);

    // The date back (RFC-031 §8): one mechanism -- a light behind the film
    // through a mask. It prints two things, each where a camera put it, and
    // both at once when both are asked for (1.3.1; until then the three faces
    // were one choice, so a frame carried its date or its data, never both --
    // "why data and date cannot be printed at the same time where they should",
    // the owner, 2026-10-04):
    //   the date (`text`, `style` = lcd | dots): in the picture, or between
    //     frames with placement = rebate, on 135 and 135 half frame; in the
    //     film margin beside the frame on 120 (645 to 6x9), where a medium
    //     format back printed it (GA645, Contax 645, 645AFD, Rollei 6008,
    //     GX680) -- until 1.3.1 no 120 format carried a date at all;
    //   the shooting data (`data_text`, or `text` under `style` = data), in
    //     the 5x7 face: between frames on 135 (F5/F6 backs), in the margin on
    //     120 (645N).
    // Nothing on the panoramic formats (answer C7).
    //
    // The back is part of the camera (RFC-032 §32): everything is placed and
    // turned in the *film's* frame -- s along the film, t across it, +t the
    // camera's "down" -- never the picture's. Turn a full-frame camera for a
    // portrait and the date turns with it: it runs along the film, beside the
    // picture, not upright in it. A half-frame camera held level makes a
    // portrait frame with the film running across it, so there the date is
    // upright in the portrait.
    if (!d.active) return;
    const bool data_style = d.style == "data";
    const std::string date_text = data_style ? std::string() : d.text;
    const std::string data_text = data_style ? d.text : d.data_text;
    const bool perfs = d.data_placement == "perfs";   // API-SPEC §21.2; `gap` is the line as it always was
    if (date_text.empty() && data_text.empty()) return;
    const std::string fmt = L.valid ? L.format : (o.format == "135_half" ? std::string("135_half") : std::string("135"));
    const bool is135 = fmt == "135" || fmt == "135_half";
    const bool is120 = fmt == "120_645" || fmt == "120_6x6" || fmt == "120_6x7" || fmt == "120_6x8" || fmt == "120_6x9";
    if (!is135 && !is120) return;
    Group g;
    g.factory = false;
    // The LED's light through the base (2026-11-10, "printed similar to the
    // date back, so some halation on it should also be there ... different
    // mechanisms", the owner): the mask is spread by the base's scatter, a
    // narrow core and a wider tail, not by the edge printer's sharp contact.
    // It is camera exposure, so it also takes the film's own halation.
    const double e = kMidGrey * std::pow(2.0, d.exposure_ev);
    for (int c = 0; c < 3; ++c) g.exposure[c] = L.date_rgb[c] * e;
    g.blur_mm = kDateCoreMM;
    g.tail_mm = kDateTailMM;
    g.tail_w = kDateTailW;
    const double k = std::clamp(d.size, 0.4, 3.0);
    // A face's glyphs, laid out in glyph space (x right, y up from the
    // baseline) and mapped to film mm by `place(x, y) -> (s, t)`.
    auto draw = [&](const std::string& text, const std::string& style, double h, auto place) {
        if (style == "lcd") {
            Op proto;
            proto.skew = std::tan(8.0 * M_PI / 180.0);
            std::vector<Op> segs;
            seven_seg_polys(text, h, 0.0, 0.0, proto, segs);
            for (Op& op : segs) {
                // seven_seg_polys writes (s0 + gx, t0 - gy); undo to glyph space, then place
                for (size_t i = 0; i + 1 < op.pts.size(); i += 2) {
                    double ss, tt;
                    place(op.pts[i], -op.pts[i + 1], ss, tt);
                    op.pts[i] = ss; op.pts[i + 1] = tt;
                }
                g.ops.push_back(op);
            }
            return;
        }
        const bool dots = style == "dots";
        dot_matrix(text, h, [&](double x, double y, double pitch) {
            if (dots) {
                Op c;
                c.kind = Op::Circle;
                double ss, tt;
                place(x, y, ss, tt);
                c.pts = {ss, tt};
                c.size_mm = 0.36 * pitch;
                g.ops.push_back(c);
            } else {
                Op q;
                q.kind = Op::Poly;
                const double hp = 0.5 * pitch * 1.02;
                const double xs[4] = {x - hp, x + hp, x + hp, x - hp}, ys[4] = {y - hp, y - hp, y + hp, y + hp};
                for (int i = 0; i < 4; ++i) {
                    double ss, tt;
                    place(xs[i], ys[i], ss, tt);
                    q.pts.push_back(ss); q.pts.push_back(tt);
                }
                g.ops.push_back(q);
            }
        });
    };
    auto text_width = [&](const std::string& text, const std::string& style, double h) {
        if (style == "lcd") return seven_seg_width(text, h);
        return dot_matrix(text, h, [](double, double, double) {});
    };

    const double gw = L.valid ? L.gate_along : frame_w_mm, gh = L.valid ? L.gate_across : frame_h_mm;
    const double gs = L.valid ? L.gate_s0 : 0.0, gt = L.valid ? L.gate_t0 : 0.0;
    const double gap = L.valid ? std::max(0.6, (L.vertical ? L.canvas_h : L.canvas_w) * L.px - L.gate_along - L.pair_adv) * 0.5 : 0.0;
    if (is120) {
        // One line in the margin beside the frame, reading along the film,
        // ~0.3 mm off the gate, on the side away from the stock name (645N):
        // the data from the frame's leading end, the date ending at its far
        // end, so the two never meet. There is no margin without the film.
        if (!L.valid) return;
        const double h = 0.55 * k;
        const double t_base = gt + gh + 0.30 + h;
        if (!data_text.empty() && !perfs) {   // `perfs` is 135's (API-SPEC §21.2): not drawn here
            const double s0 = gs + 0.08 * gw;
            draw(data_text, "data", h, [&](double x, double y, double& ss, double& tt) { ss = s0 + x; tt = t_base - y; });
        }
        if (!date_text.empty()) {
            const double s0 = gs + 0.92 * gw - text_width(date_text, d.style, h);
            draw(date_text, d.style, h, [&](double x, double y, double& ss, double& tt) { ss = s0 + x; tt = t_base - y; });
        }
        if (g.ops.empty()) return;
        out.push_back(g);
        return;
    }
    // Between frames, rotated, as the F6/MF-28 place data (RFC-033 §5):
    // reading up the film's width, in the gap before the frame -- or, for a
    // date that shares the film with a data line, the gap after it.
    auto between = [&](const std::string& text, const std::string& style, double h, bool after) {
        const double w = text_width(text, style, h);
        const double s_c = after ? gs + gw + L.pair_adv + 0.5 * gap : gs - 0.5 * gap;
        const double t_c = gt + 0.5 * gh + 0.5 * w;
        draw(text, style, h, [&](double x, double y, double& ss, double& tt) { ss = s_c + 0.5 * h - y; tt = t_c - x; });
    };
    const bool data_drawn = !data_text.empty() && L.valid && !perfs;
    if (data_drawn) between(data_text, "data", 0.50 * k, false);
    if (perfs && L.valid && L.perforated && L.perf_pitch > 0.0) {
        // The Pentax MZ-S (API-SPEC §21.2): `|`-separated fields, one per gap
        // between perforations along the camera's top edge (t-), from the
        // perforation at the gate's leading end: field j in the gap after
        // hole i0 + j, i0 the first hole whose leading edge is at or past the
        // gate's start. Centred in each gap (the strip: to half a pixel),
        // the foot 0.76 mm above the gate; 0.82 mm tall at size 1. A field
        // longer than the gap (2.77 mm) loses words, then characters, from
        // its end. The roll's leader block (frame 1 only) takes the gaps
        // before, its last field in the gap that ends at hole i0.
        const double pitch = L.perf_pitch, gap_w = pitch - L.perf_w, ph = L.perf_phase;
        const double h = 0.82 * k, foot = gt - 0.76;
        const int i0 = int(std::ceil((gs - ph) / pitch - 1e-9));
        auto split = [](const std::string& s) {
            std::vector<std::string> f;
            size_t a = 0;
            for (size_t b = s.find('|'); ; b = s.find('|', a)) {
                f.push_back(s.substr(a, b == std::string::npos ? std::string::npos : b - a));
                if (b == std::string::npos) break;
                a = b + 1;
            }
            return f;
        };
        auto fields_at = [&](const std::vector<std::string>& fields, int first_gap) {
            for (size_t j = 0; j < fields.size(); ++j) {
                std::string tx = mzs_tokens(fields[j]);
                while (!tx.empty() && mzs_field(tx, h, 0.0, 0.0, nullptr) > gap_w) {
                    const size_t cut = tx.rfind(' ');
                    tx = (cut != std::string::npos && cut > 0) ? tx.substr(0, cut) : tx.substr(0, tx.size() - 1);
                }
                const double s_c = ph + double(first_gap + int(j)) * pitch + 0.5 * (pitch + L.perf_w);
                mzs_field(tx, h, s_c, foot, &g.ops);
            }
        };
        fields_at(split(data_text), i0);
        if (o.frame_number == 1 && !d.data_leader.empty()) {
            const std::vector<std::string> lead = split(d.data_leader);
            fields_at(lead, i0 - int(lead.size()));
        }
    }
    if (!date_text.empty() && d.placement == "rebate" && L.valid) {
        between(date_text, d.style, 0.55 * k, data_drawn);
    } else if (!date_text.empty()) {
        // In the frame, at the chosen corner of the *film's* frame (the corner
        // as the camera's back sees it, held level), inset from the gate.
        const double h = (d.style == "dots" ? 0.95 : 1.3) * k;
        const double w = text_width(date_text, d.style, h);
        const bool right = d.corner == "br" || d.corner == "tr", bottom = d.corner == "br" || d.corner == "bl";
        // With overscan the layout is already in film mm. The date alone draws
        // on the bare frame, so the film's direction comes from its shape: a
        // full frame taller than wide, or a half frame wider than tall, was
        // shot with the camera turned, and the film runs down the picture
        // (the same quarter turn the overscan layout uses).
        bool turned = false;
        double fs = gs, ft = gt, fw = gw, fh = gh;
        if (!L.valid) {
            turned = fmt == "135_half" ? frame_w_mm > frame_h_mm : frame_h_mm > frame_w_mm;
            fs = 0.0; ft = 0.0;
            fw = turned ? frame_h_mm : frame_w_mm;
            fh = turned ? frame_w_mm : frame_h_mm;
        }
        // Kept inside the frame: a large face or an inset past the frame's
        // middle would otherwise carry the text off its edge. Text wider than
        // the frame starts at its left and is clipped by the gate.
        const double over = (d.style == "lcd" ? h * std::tan(8.0 * M_PI / 180.0) : 0.0) + 0.1;   // the slant, and the blur
        const double s0 = std::clamp(right ? fs + fw - d.inset_x - w : fs + d.inset_x, fs + 0.1, std::max(fs + 0.1, fs + fw - w - over));
        const double base = std::clamp(bottom ? ft + fh - d.inset_y : ft + d.inset_y + h, std::min(ft + h + 0.1, ft + fh - 0.1), ft + fh - 0.1);
        draw(date_text, d.style, h, [&](double x, double y, double& ss, double& tt) {
            const double sf = s0 + x, tf = base - y;
            if (!turned) { ss = sf; tt = tf; }
            else { ss = fh - tf; tt = sf; }       // picture x = across - t, y = s
        });
    }
    if (g.ops.empty()) return;
    out.push_back(g);
}

}  // namespace

// Where the gates are on the canvas the last film run laid out, for a host
// that has to keep its own marks -- a crop overlay, a meter, a print cut per
// gate -- on the picture and off the rebate. Corners are normalised to the
// canvas (0..1, so they hold at every tier), in the order the film sees them:
// (s0, t0), (s1, t0), (s1, t1), (s0, t1). One gate, or two for a pair.
std::string Pipeline::overscan_geometry_json() const {
    const OverscanLayout& L = overscan_;
    if (!overscan_wanted() || !L.valid || L.canvas_w == 0 || L.canvas_h == 0) return "{\"valid\":false}";
    char buf[256];
    std::string s = "{\"valid\":true";
    std::snprintf(buf, sizeof buf, ",\"canvas_w\":%u,\"canvas_h\":%u,\"mm_per_px\":%.9g,\"vertical\":%s,\"format\":\"%s\"",
                  L.canvas_w, L.canvas_h, L.px, L.vertical ? "true" : "false", L.format.c_str());
    s += buf;
    std::snprintf(buf, sizeof buf, ",\"gate_mm\":[%.6g,%.6g],\"penumbra_mm\":%.6g,\"gates\":[", L.gate_along, L.gate_across, L.penumbra);
    s += buf;
    const int n = L.pair_adv > 0.0 ? 2 : 1;
    for (int k = 0; k < n; ++k) {
        const double s0 = L.gate_s0 + k * L.pair_adv, s1 = s0 + L.gate_along, t0 = L.gate_t0, t1 = t0 + L.gate_across;
        const double cs[4] = {s0, s1, s1, s0}, ct[4] = {t0, t0, t1, t1};
        s += k ? ",[" : "[";
        for (int i = 0; i < 4; ++i) {
            double x, y;
            film_to_canvas_px(L, cs[i], ct[i], x, y);
            std::snprintf(buf, sizeof buf, "%s%.9g,%.9g", i ? "," : "", x / L.canvas_w, y / L.canvas_h);
            s += buf;
        }
        s += "]";
    }
    s += "]";
    if (L.cine) {
        // API-SPEC §24: the neighbours' advances, mm; [0, 0] on a single-frame gauge.
        // Present on a cine gauge only, so every other format's JSON is as it was.
        std::snprintf(buf, sizeof buf, ",\"neighbours_mm\":[%.6g,%.6g]", L.nb_prev, L.nb_next);
        s += buf;
    }
    s += "}";
    return s;
}

// API-SPEC §24: the format table itself, with no session, so a host lays out a
// film before it develops with the engine's own numbers -- above all whether a
// cine gauge shows its neighbours, which no host keeps a copy of.
std::string Pipeline::overscan_formats_json() {
    std::string s = "{\"formats\":[";
    char buf[1024];
    bool first = true;
    for (const Format& f : kFormats) {
        std::snprintf(buf, sizeof buf, "%s{\"name\":\"%s\",\"film_mm\":%.9g,\"across_mm\":%.9g,\"along_mm\":%.9g,"
                      "\"perforated\":%s,\"families\":\"%s\"", first ? "" : ",", f.name, f.film_w, f.across, f.along,
                      f.perforated ? "true" : "false", f.families);
        s += buf;
        first = false;
        if (const Cine* c = find_cine(&f)) {
            std::snprintf(buf, sizeof buf, ",\"cine\":{\"pitch_mm\":%.9g,\"hole_along_mm\":%.9g,\"hole_across_mm\":%.9g,"
                          "\"hole_edge_mm\":%.9g,\"hole_r_mm\":%.9g,\"shape\":%d,\"rows\":%d,\"perfs\":%d,\"aspect\":[%d,%d],"
                          "\"guided_mm\":%.9g,\"mech\":%.9g,\"t_tol_mm\":%.9g,\"reg_mm\":%.9g,\"adv_err_mm\":%.9g,"
                          "\"r_min_mm\":%.9g,\"r_max_mm\":%.9g,\"jit\":%.9g,\"neighbours\":%s,\"at_line\":%s}",
                          c->pitch, c->hole_along, c->hole_across, c->hole_edge, c->hole_r, c->shape, c->rows, c->perfs,
                          c->aspect_long, c->aspect_short, c->guided, c->mech, c->t_tol, c->reg, c->adv_err, c->r_min,
                          c->r_max, c->jit, c->single_frame ? "false" : "true", c->at_line ? "true" : "false");
            s += buf;
        }
        s += "}";
    }
    return s + "]}";
}

// ---------------------------------------------------------------------------
// The nodes.
// ---------------------------------------------------------------------------
// The canvas's rows (or, on a film that stands, its columns) that no perforation's light reaches and no edge of the film
// crosses, whole ones: what the scan sees of the film's holes (`overscan_light`) leaves them as they are. In the
// picture's middle, so most of a canvas. The shader's `by_a_hole`, solved for the row.
bool Pipeline::clear_of_holes(uint32_t& from, uint32_t& to, bool& columns) const {
    std::vector<float> P;
    overscan_params_block(P);
    const double w = P[P_FILM_W], px = P[P_PX];
    double lo = 2.0 * px, hi = w - 2.0 * px;
    if (P[P_PERFORATED] > 0.5f) {
        const double jit = P[P_PERF_JIT] > 0.0f ? P[P_PERF_JIT] : 1.0, far = 0.4 + 0.024 + 0.022 * jit + 0.01;
        lo = std::max(lo, double(P[P_PERF_EDGE]) + P[P_PERF_H] + P[P_PERF_DT] + far);
        hi = std::min(hi, w - P[P_PERF_EDGE] - P[P_PERF_H] + P[P_PERF_DT] - far);
    }
    const double cw = P[P_CW], ch = P[P_CH], a = P[P_A10], b = P[P_A11];
    columns = std::fabs(a) > std::fabs(b);
    const double along = columns ? a : b, across = columns ? b : a, n = columns ? cw : ch, m = columns ? ch : cw;
    const double c0 = columns ? P[P_CU] : P[P_CV], c1 = columns ? P[P_CV] : P[P_CU];
    // t = along ((i + 1/2) px - c0) + across ((j + 1/2) px - c1) + ct, for every j of the line
    const double e0 = across * (0.5 * px - c1), e1 = across * ((m - 0.5) * px - c1);
    double y0 = (lo - P[P_CT] - std::min(e0, e1)) / along, y1 = (hi - P[P_CT] - std::max(e0, e1)) / along;
    if (along < 0.0) std::swap(y0, y1);
    const double i0 = std::ceil((y0 + c0) / px + 0.5), i1 = std::floor((y1 + c0) / px - 0.5);
    if (!(i1 - i0 > 64.0) || i1 <= 0.0 || i0 >= n) return false;
    from = uint32_t(std::max(i0, 0.0)); to = uint32_t(std::min(i1, n));
    return true;
}

// How far in from the gate's rectangle everything that shapes the gate has ended and it is simply open, and how far
// out of it neither its light nor its flare reaches, mm: past these `canvas_exposure` need not ask for its outline.
static void gate_margins(const OverscanLayout& L, float near[2]) {
    double wob = 0.0, corner = 0.0, cut = 0.0, add = 0.0;
    for (const auto& side : L.wob_a) wob = std::max(wob, std::fabs(side[0]) + std::fabs(side[1]) + std::fabs(side[2]));
    for (double r : L.gate_r) corner = std::max(corner, r);
    const double s1 = L.gate_s0 + L.gate_along, t1 = L.gate_t0 + L.gate_across;
    for (const OverscanLayout::Quad& q : L.quads) {
        double lo[2] = {1e9, 1e9}, hi[2] = {-1e9, -1e9};
        for (int k = 0; k < 2; ++k)
            if (std::fabs(q.sign) > 1.5) { lo[k] = q.pts[k] - q.pts[2 + k]; hi[k] = q.pts[k] + q.pts[2 + k]; }   // an ellipse
            else for (int v = 0; v < 4; ++v) { lo[k] = std::min(lo[k], q.pts[2 * v + k] - q.round); hi[k] = std::max(hi[k], q.pts[2 * v + k] + q.round); }
        // A cut is as deep as it stands in from the side it stands on; what is added, as far as it stands out.
        if (q.sign < 0) cut = std::max(cut, std::min({hi[0] - L.gate_s0, s1 - lo[0], hi[1] - L.gate_t0, t1 - lo[1]}));
        else add = std::max({add, L.gate_s0 - lo[0], hi[0] - s1, L.gate_t0 - lo[1], hi[1] - t1});
    }
    const double outline = wob + L.rough_amp + 0.02;
    near[0] = float(outline + std::max(corner, cut) + std::max(L.penumbra, 0.02));
    near[1] = float(outline + add + std::max(L.penumbra, L.flare_amp > 0.0 ? 6.0 * L.flare_width : 0.0));
}

// ① + ② and what the spool, the gate and a leak add: the canvas the frame lies on, or the frame itself with a
// leak on it. `direct`, for the film passes: the canvas by `spk_canvas_lay`, and without a film edge `in` is the
// caller's own and takes the light where it is.
// Where the canvas lies, before or without its light: a render from a kept exposure lays none, and its print asks for the
// layout all the same.
bool Pipeline::overscan_place(Image& frame, std::string& error) {
    frame_w_mm_ = (region_ ? region_->frame_w : frame.w) * pixel_size_um_ / 1000.0;
    frame_h_mm_ = (region_ ? region_->frame_h : frame.h) * pixel_size_um_ / 1000.0;
    if (!overscan_wanted()) return true;
    if (!set_overscan_frame(frame.w, frame.h, error)) return false;
    frame.w = overscan_.canvas_w; frame.h = overscan_.canvas_h;
    return true;
}

bool Pipeline::overscan_canvas(const Image& in, Image& canvas, bool direct, std::string& error) {
    const DateImprintParams& di = params_.film_render.date_imprint;
    if (di.active) {
        if (di.style != "lcd" && di.style != "dots" && di.style != "data") {
            error = "date_imprint: unknown style '" + di.style + "' (lcd, dots, data)";
            return false;
        }
        if (di.corner != "br" && di.corner != "bl" && di.corner != "tr" && di.corner != "tl") {
            error = "date_imprint: unknown corner '" + di.corner + "' (br, bl, tr, tl)";
            return false;
        }
        if (di.placement != "frame" && di.placement != "rebate") {
            error = "date_imprint: unknown placement '" + di.placement + "' (frame, rebate)";
            return false;
        }
        if (di.data_placement != "gap" && di.data_placement != "perfs") {
            error = "date_imprint: unknown data_placement '" + di.data_placement + "' (gap, perfs)";
            return false;
        }
    }
    const bool leak_on = params_.film_render.leak.kind != "off" || params_.film_render.leak.edge > 0.0;
    // A region's image is part of the frame (region.cpp): its light is laid out on the frame, and the image is where it
    // starts in it. Laid out on the image, as until 2026-12-27, a zoom to 1:1 showed the whole leak again in its window.
    const uint32_t frame_w = region_ ? region_->frame_w : in.w, frame_h = region_ ? region_->frame_h : in.h;
    frame_w_mm_ = frame_w * pixel_size_um_ / 1000.0;
    frame_h_mm_ = frame_h * pixel_size_um_ / 1000.0;

    if (overscan_wanted()) {
        if (!set_overscan_frame(in.w, in.h, error)) return false;
        std::vector<float> P;
        overscan_params_block(P);
        gpu::BufferRef pb = gpu_->upload(P.data(), P.size() * sizeof(float), error);
        if (!pb) return false;
        canvas.h = overscan_.canvas_h; canvas.w = overscan_.canvas_w; canvas.c = 3;
        // The direct path may have provided the final negative's storage.
        if (!canvas.buf || gpu_->size_bytes(canvas.buf.get()) != canvas.bytes())
            canvas.buf = gpu_->alloc(canvas.bytes(), error);
        if (!canvas.buf) return false;
        const uint32_t n[1] = {uint32_t(canvas.pixels())};
        if (direct) {
            float near[2];
            gate_margins(overscan_, near);
            if (!gpu_->dispatch_groups("spk_canvas_lay",
                                       {gpu::Arg::buf(in.buf), gpu::Arg::buf(pb), gpu::Arg::inline_bytes(near, 2), gpu::Arg::buf(canvas.buf)},
                                       (canvas.w + 31) / 32, (canvas.h + 7) / 8, 32, 8, error)) return false;
        } else if (!gpu_->dispatch("spk_overscan_canvas",
                            {gpu::Arg::buf(in.buf), gpu::Arg::buf(pb), gpu::Arg::inline_bytes(n, 1),
                             gpu::Arg::buf(canvas.buf)},
                            canvas.pixels(), error)) return false;
    } else {
        // The date alone, on the frame: an identity layout over the frame.
        overscan_ = OverscanLayout{};
        OverscanLayout& L = overscan_;
        L.px = pixel_size_um_ / 1000.0;
        L.canvas_w = frame_w; L.canvas_h = frame_h;
        L.A[0] = 1; L.A[1] = 0; L.A[2] = 0; L.A[3] = 1;
        L.cu = 0; L.cv = 0; L.cs = 0; L.ct = 0;
        {
            date_light(*colour_, *blob_, film_sensitivity_edge_, params_.film.info.reference_illuminant, L.date_rgb);
        }
        canvas.h = in.h; canvas.w = in.w; canvas.c = 3;
        canvas.buf = direct ? in.buf : gpu_->alloc(canvas.bytes(), error);   // each pixel is made of itself
        if (!canvas.buf) return false;
        // A leak with the film edge off (API-SPEC §21.1): the format's nominal
        // gate laid over the frame, in film mm, so the leak's place, edge and
        // width are what they would be with the film edge on. The film's
        // width and the gate's place across it are the first draws of the
        // layout's own streams, repeated here, so the two agree to the pixel
        // on a frame cropped to the gate (a 6x8's shouldered gate excepted).
        OverscanLayout N;
        if (leak_on) {
            const OverscanParams& o = params_.film_render.overscan;
            const uint32_t fw = frame_w, fh = frame_h;   // the canvas is not banded
            const Format* fmt = find_format(o.format);
            if (!fmt) { error = "overscan: unknown format '" + o.format + "' (" + kFormatNames + ")"; return false; }
            // With no visible film edge this nominal gate belongs solely to the
            // leak. Replay its offsets too, or the same burn will drift by a few
            // pixels. A visible gate always belongs to the destination (above).
            const auto& lk = params_.film_render.leak;
            const bool saved = lk.seed == 0 && lk.camera_seed >= 0 && lk.frame_seed >= 0;
            const uint64_t cam = uint32_t(saved ? lk.camera_seed : o.camera_seed);
            const uint64_t frm = uint32_t(saved ? lk.frame_seed : o.frame_seed);
            Rng rc(stream(cam, kCamera, 1)), rf(stream(frm ^ (cam << 32), kFrame, 1));
            const bool pair = o.pair && std::strcmp(fmt->name, "135_half") == 0;
            const double gate_long = pair ? fmt->along + kPairAdvanceMM : std::max(fmt->along, fmt->across);
            N.px = gate_long / double(std::max(fw, fh));
            const double img_w = fw * N.px, img_h = fh * N.px;
            N.vertical = std::fabs(img_w - fmt->across) < std::fabs(img_h - fmt->across) && std::fabs(img_w - img_h) > 1e-6;
            N.pair_adv = pair ? kPairAdvanceMM : 0.0;
            N.gate_along = (N.vertical ? img_h : img_w) - N.pair_adv;
            N.gate_across = N.vertical ? img_w : img_h;
            film_and_gate(fmt, find_cine(fmt), N.gate_across, rc, rf, N.film_w, N.gate_t0);
            N.gate_s0 = 0.0;
            N.frame_w = fw; N.frame_h = fh;
            if (!leak_layout(N, params_, fmt, *colour_, *blob_, film_sensitivity_edge_, error)) return false;
        }
        if (N.leak.kind > 0 || N.leak.e_amp > 0.0) {
            std::vector<float> P;
            {
                const OverscanLayout keep = overscan_;
                overscan_ = N;
                overscan_params_block(P);
                overscan_ = keep;
            }
            P[P_CW] = float(in.w);
            if (region_) {   // `spk_leak_frame` counts from the image's first pixel: the gate, from there
                const double dx = region_x_ * N.px, dy = region_y_ * N.px;
                P[P_GS0] = float(N.gate_s0 + (N.vertical ? dy : dx));
                P[P_GT0] = float(N.gate_t0 + (N.vertical ? -dx : dy));
            }
            gpu::BufferRef pb = gpu_->upload(P.data(), P.size() * sizeof(float), error);
            if (!pb) return false;
            const uint32_t n[1] = {uint32_t(canvas.pixels())};
            if (!gpu_->dispatch("spk_leak_frame",
                                {gpu::Arg::buf(in.buf), gpu::Arg::buf(pb), gpu::Arg::inline_bytes(n, 1),
                                 gpu::Arg::buf(canvas.buf)},
                                canvas.pixels(), error)) return false;
        } else if (!direct) {
            double s[3] = {1, 1, 1}, z[3] = {0, 0, 0};
            if (!blur_.affine(in, s, z, canvas, error)) return false;
        }
    }
    return true;
}

// Everything `rasterise` reads, as bytes.
static std::string ink_key(const OverscanLayout& L, const Group& g) {
    std::string key = "ink";
    const auto num = [&](double v) { key.append(reinterpret_cast<const char*>(&v), sizeof v); };
    for (double v : L.A) num(v);
    for (double v : {L.cs, L.ct, L.cu, L.cv, L.px, double(L.canvas_w), double(L.canvas_h), g.blur_mm, g.tail_mm, g.tail_w}) num(v);
    for (const Op& op : g.ops) {
        num(double(op.kind)); num(double(op.text.size())); key += op.text; key += op.font; key += '\n';
        for (double v : {op.size_mm, op.s, op.t, op.rot_deg, op.tracking_mm, op.skew, op.hscale, op.scale_advances ? 1.0 : 0.0, op.gain}) num(v);
        num(double(op.pts.size()));
        for (double v : op.pts) num(v);
    }
    return key;
}

// A mask for the direct passes: the root of its coverage in sixteen bits (the coverage itself was 10 codes of 65,535
// off round a date, whose faintest light is eight times mid grey times next to nothing), and cut along the film where there is no ink for 32 pixels -- a line
// of type is the film's length, and much of it bare film between the words.
bool Pipeline::keep_ink(const std::string& key, const std::vector<float>& cov, const Imprint& box, std::vector<SetupCache::HeldMask>& out, std::string& error) {
    constexpr int kSlab = 32;
    const bool down = box.h > box.w;
    const int len = down ? box.h : box.w;
    std::vector<uint8_t> inked(size_t((len + kSlab - 1) / kSlab), 0);
    for (int y = 0; y < box.h; ++y) {
        const float* row = &cov[size_t(y) * size_t(box.w)];
        for (int x = 0; x < box.w; ++x) if (row[x] > 0.0f) inked[size_t((down ? y : x) / kSlab)] = 1;
    }
    size_t bytes = 0;
    for (size_t a = 0; a < inked.size();) {
        if (!inked[a]) { ++a; continue; }
        size_t b = a;
        while (b < inked.size() && inked[b]) ++b;
        SetupCache::HeldMask m{box.x, box.y, box.w, box.h, {}};
        const int at = int(a) * kSlab, n = std::min(int(b) * kSlab, len) - at;
        (down ? m.y : m.x) += at;
        (down ? m.h : m.w) = n;
        std::vector<uint16_t> part(size_t(m.w) * size_t(m.h));
        for (int y = 0; y < m.h; ++y) {
            const float* row = &cov[size_t(y + m.y - box.y) * size_t(box.w) + size_t(m.x - box.x)];
            for (int x = 0; x < m.w; ++x) part[size_t(y) * size_t(m.w) + size_t(x)] = uint16_t(std::sqrt(std::clamp(row[x], 0.0f, 1.0f)) * 65535.0f + 0.5f);
        }
        m.mask = gpu_->upload_persistent(part.data(), part.size() * sizeof(uint16_t), error);
        if (!m.mask) return false;
        bytes += part.size() * sizeof(uint16_t);
        out.push_back(m);
        a = b;
    }
    cache_->keep_ink(key, out, bytes);
    return true;
}

// ③: the edge print and the date as masks over the canvas `overscan_canvas` laid out: as they are drawn, for the node (`add_imprint`), or
// `held`, for the direct passes (`lay_ink`, `factory_light`).
bool Pipeline::overscan_imprints(bool held, std::vector<Imprint>& out, std::string& error) {
    const DateImprintParams& di = params_.film_render.date_imprint;
    const bool date_only = !overscan_wanted() && di.active;
    // Each group with the layout it is rasterised through: a pair without a
    // film edge draws each frame's date against that frame alone.
    std::vector<Group> groups;
    std::vector<OverscanLayout> placed;
    const bool bare_pair = date_only && params_.film_render.overscan.pair;
    if (bare_pair) {
        // The piece is two 18 x 24 frames along its long edge, the second one
        // advance along; each is a frame of its own to its date back.
        const bool down = overscan_.canvas_h > overscan_.canvas_w;
        const double along = down ? frame_h_mm_ : frame_w_mm_, across = down ? frame_w_mm_ : frame_h_mm_;
        const double hole = across * 18.0 / 24.0, advance = along - hole;
        for (int k = 0; k < 2; ++k) {
            const std::string& text = k == 0 ? di.text : di.text_b;
            if (text.empty()) continue;
            OverscanLayout frame = overscan_;
            (down ? frame.ct : frame.cs) = -double(k) * advance;
            Params pk = params_;
            pk.film_render.date_imprint.text = text;
            std::vector<Group> one;
            imprint_groups(frame, pk, down ? across : hole, down ? hole : across, one);
            for (Group& g : one) { groups.push_back(g); placed.push_back(frame); }
        }
    } else {
        imprint_groups(overscan_, params_, frame_w_mm_, frame_h_mm_, groups);
    }
    // A pair's second frame was its own exposure and carries its own date
    // (answer B20): the same back, one advance along. Drawn by laying the
    // date out against the second gate and keeping only that group.
    if (overscan_wanted() && overscan_.pair_adv > 0.0 && di.active && !di.text_b.empty()) {
        OverscanLayout second = overscan_;
        second.gate_s0 += second.pair_adv;
        Params pb_ = params_;
        pb_.film_render.date_imprint.active = false;
        std::vector<Group> without, with;
        imprint_groups(second, pb_, frame_w_mm_, frame_h_mm_, without);
        pb_.film_render.date_imprint.active = true;
        pb_.film_render.date_imprint.text = di.text_b;
        pb_.film_render.date_imprint.data_text.clear();   // the data line is the first frame's, drawn once
        imprint_groups(second, pb_, frame_w_mm_, frame_h_mm_, with);
        if (with.size() > without.size()) groups.push_back(with.back());
    }
    for (size_t gi = 0; gi < groups.size(); ++gi) {
        const Group& gg = groups[gi];
        std::vector<float> cov;
        const OverscanLayout& on = gi < placed.size() ? placed[gi] : overscan_;
        Imprint m;
        m.factory = gg.factory;
        for (int c = 0; c < 3; ++c) m.exposure[c] = float(gg.exposure[c]);
        std::string key;
        std::vector<SetupCache::HeldMask> masks;
        if (held) key = ink_key(on, gg);
        if (!held || !cache_->ink(key, masks)) {
            if (!rasterise(on, gg, cov, m.x, m.y, m.w, m.h)) continue;
            if (held && !keep_ink(key, cov, m, masks, error)) return false;
        }
        if (!held) {
            m.mask = gpu_->upload(cov.data(), cov.size() * sizeof(float), error);
            if (!m.mask) return false;
            out.push_back(m);
        }
        for (const SetupCache::HeldMask& k : masks) {
            m.x = k.x; m.y = k.y; m.w = k.w; m.h = k.h; m.mask = k.mask;
            out.push_back(m);
        }
    }
    return true;
}

bool Pipeline::add_imprint(const Imprint& m, const Image& to, std::string& error) {
    const float M[9] = {float(m.x - int(region_ ? region_x_ : 0)), float(m.y - int(region_ ? region_y_ : 0)), float(m.w), float(m.h), float(to.w), float(to.h),
                        m.exposure[0], m.exposure[1], m.exposure[2]};
    const uint32_t n[1] = {uint32_t(size_t(m.w) * size_t(m.h))};
    return gpu_->dispatch("spk_overscan_add_mask",
                          {gpu::Arg::buf(m.mask), gpu::Arg::inline_bytes(M, 9), gpu::Arg::inline_bytes(n, 1),
                           gpu::Arg::buf(to.buf)},
                          n[0], error);
}

// A held mask's light onto a plane whose (0, 0) is the canvas's (x0, y0). A place left of or above it wraps, and so
// lies outside the plane like one right of it: the kernel's one test.
bool Pipeline::lay_ink(const Imprint& m, const Image& to, uint32_t x0, uint32_t y0, std::string& error) {
    const uint32_t at[6] = {uint32_t(m.w), uint32_t(m.h), uint32_t(m.x) - x0, uint32_t(m.y) - y0, to.w, to.h};
    return gpu_->dispatch_groups("spk_canvas_ink",
                                 {gpu::Arg::buf(m.mask), gpu::Arg::inline_bytes(at, 6), gpu::Arg::inline_bytes(m.exposure, 3), gpu::Arg::buf(to.buf)},
                                 (at[0] + 31) / 32, (at[1] + 7) / 8, 32, 8, error);
}

// API-SPEC §21.1: a leak runs this node with the film edge off too.
bool Pipeline::overscan_light_wanted() const {
    const auto& f = params_.film_render;
    return overscan_wanted() || f.date_imprint.active || f.leak.kind != "off" || f.leak.edge > 0.0;
}

bool Pipeline::node_overscan(const Image& in, Image& out, std::string& error) {
    factory_exposure_ = Image{};
    if (!overscan_light_wanted()) { out = in; return true; }
    Timer t(this, "filming.expose.overscan");
    Image canvas;
    std::vector<Imprint> ink;
    if (!overscan_canvas(in, canvas, false, error) || !overscan_imprints(false, ink, error)) return false;
    const bool separate = !std::getenv("SPK_V2_REFERENCE_OPTICAL");
    if (separate) {
        const double zero[3] = {0, 0, 0};
        if (!blur_.affine(canvas, zero, zero, factory_exposure_, error)) return false;
    }
    for (const Imprint& m : ink)
        if (!add_imprint(m, separate && m.factory ? factory_exposure_ : canvas, error)) return false;
    out = canvas;
    return true;
}

// The factory's print on the direct passes (`film_direct.cpp`), where it is: its own exposure and its own
// back-return, added to the halated picture. The node makes a plane of it and runs halation's two mixtures
// over the whole canvas; it is a line of type along each edge, so each stretch of ink is halated as a patch
// with the reach of its blurs round it. `share`: what the passes after this one take of `exposed`
// (`P.bounceA`), which this light is over.
bool Pipeline::factory_light(const std::vector<Imprint>& ink, const float share[3], const Image& exposed, std::string& error) {
    FactoryHalation factory(params_.film_render.halation);
    const HalationParams& hal = params_.film_render.halation;
    double peak = 0.0;
    for (const Imprint& m : ink) if (m.factory) for (float e : m.exposure) peak = std::max(peak, double(e));
    if (!(peak > 0.0)) return true;
    // What is left out past a patch is under a millionth of an exposure, five stops and more below a film's toe.
    constexpr double kLeftOut = 1e-6;
    const HalationBlurs blurs = halation_blurs();
    std::vector<Blur::Component> bounces = blurs.bounces;
    for (Blur::Component& b : bounces) for (int c = 0; c < 3; ++c) b.weight[c] *= hal.halation_strength[c];
    const uint32_t reach = Blur::reach(blurs.scatter, peak, kLeftOut) + Blur::reach(bounces, peak, kLeftOut) + 2;
    struct Patch { uint32_t x0, y0, x1, y1; std::vector<const Imprint*> ink; };
    std::vector<Patch> patches;
    for (const Imprint& m : ink) {
        if (!m.factory) continue;
        // Its left and top on the canvas's own half-size cells, as a region's are.
        const auto from = [&](int v) { return (uint32_t(v) > reach ? uint32_t(v) - reach : 0u) / Blur::kGrid * Blur::kGrid; };
        Patch p{from(m.x), from(m.y), std::min(exposed.w, uint32_t(m.x + m.w) + reach), std::min(exposed.h, uint32_t(m.y + m.h) + reach), {&m}};
        for (size_t i = 0; i < patches.size();) {
            const Patch& q = patches[i];
            if (q.x0 >= p.x1 || p.x0 >= q.x1 || q.y0 >= p.y1 || p.y0 >= q.y1) { ++i; continue; }
            p.x0 = std::min(p.x0, q.x0); p.y0 = std::min(p.y0, q.y0); p.x1 = std::max(p.x1, q.x1); p.y1 = std::max(p.y1, q.y1);
            p.ink.insert(p.ink.end(), q.ink.begin(), q.ink.end());
            patches.erase(patches.begin() + long(i));
            i = 0;
        }
        patches.push_back(std::move(p));
    }
    struct Ends { Blur& b; ~Ends() { b.set_ends(true, true); } } ends{blur_};
    for (const Patch& p : patches) {
        Image light, halated;
        light.w = p.x1 - p.x0; light.h = p.y1 - p.y0; light.c = 3;
        light.buf = gpu_->alloc(light.bytes(), error);
        if (!light.buf) return false;
        const uint32_t values[1] = {uint32_t(light.pixels() * 3)};
        if (!gpu_->dispatch("spk_canvas_clear", {gpu::Arg::buf(light.buf), gpu::Arg::inline_bytes(values, 1)}, values[0], error)) return false;
        for (const Imprint* m : p.ink) if (!lay_ink(*m, light, p.x0, p.y0, error)) return false;
        blur_.set_ends(p.x1 == exposed.w, p.y1 == exposed.h);
        if (!node_halation(light, halated, error)) return false;
        const uint32_t to[5] = {light.w, light.h, p.x0, p.y0, exposed.w};
        const float k[3] = {1.0f / share[0], 1.0f / share[1], 1.0f / share[2]};
        if (!gpu_->dispatch_groups("spk_canvas_add",
                                   {gpu::Arg::buf(halated.buf), gpu::Arg::inline_bytes(to, 5), gpu::Arg::inline_bytes(k, 3), gpu::Arg::buf(exposed.buf)},
                                   (light.w + 31) / 32, (light.h + 7) / 8, 32, 8, error)) return false;
    }
    return true;
}

bool Pipeline::node_overscan_film_present(const Image& in, Image& out, std::string& error) {
    if (!overscan_wanted()) { out = in; return true; }
    if (!overscan_.valid || in.w != overscan_.canvas_w || in.h != overscan_.canvas_h) {
        error = "overscan: the negative does not match this pipeline's overscan layout";
        return false;
    }
    Timer t(this, "printing.overscan.film_present");
    std::vector<float> P;
    overscan_params_block(P);
    gpu::BufferRef pb = gpu_->upload(P.data(), P.size() * sizeof(float), error);
    if (!pb || !alloc_like(in, out, error)) return false;
    const uint32_t n[1] = {uint32_t(in.pixels())};
    return gpu_->dispatch("spk_overscan_film_present",
                          {gpu::Arg::buf(in.buf), gpu::Arg::buf(pb), gpu::Arg::inline_bytes(n, 1),
                           gpu::Arg::buf(out.buf)},
                          in.pixels(), error);
}

bool Pipeline::node_overscan_light(const Image& in, Image& out, std::string& error) {
    if (!overscan_wanted()) { out = in; return true; }
    if (!overscan_.valid || in.w != overscan_.canvas_w || in.h != overscan_.canvas_h) {
        error = "overscan: the print does not match this pipeline's overscan layout";
        return false;
    }
    Timer t(this, "printing.overscan.light");
    std::vector<float> P;
    overscan_params_block(P);
    gpu::BufferRef pb = gpu_->upload(P.data(), P.size() * sizeof(float), error);
    if (!pb || !alloc_like(in, out, error)) return false;
    const uint32_t n[1] = {uint32_t(in.pixels())};
    return gpu_->dispatch("spk_overscan_light",
                          {gpu::Arg::buf(in.buf), gpu::Arg::buf(pb), gpu::Arg::inline_bytes(n, 1),
                           gpu::Arg::buf(out.buf)},
                          in.pixels(), error);
}

}  // namespace spk
