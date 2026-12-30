// params.hpp -- the parameter tree, the transport schema, and delta application.
//
// Two things live here, and keeping them together is deliberate.
//
// `Params` is the port of `runtime/params_schema.RuntimePhotoParams`: the
// whole tree the pipeline reads, with the same defaults. `digest()` is
// `params_builder.digest_params` -- the stock-specific overrides, the halation
// preset, and the debug switches -- and it must run before a pipeline is built,
// exactly as it does today.
//
// The `Schema` half is the port of `service/schema.py`: the **declared,
// versioned subset** that crosses the wire. It is not a serialisation of
// whatever fields the tree happens to have. Every entry carries its layer, and
// that is the whole point: a `shoot`-layer change invalidates the cached
// negative and forces a film-side re-render, a `print`-layer change does not.
// Getting a field's layer wrong is a correctness bug, not a metadata one --
// it would let a shoot-side edit silently reuse a stale negative.
//
// The field table below is the same 45 rows, in the same order, with the same
// names, types, layers and ranges as `service/schema.py::_FIELDS`.
// `engine/tests/parity_schema.py` diffs the two, so a row added on one side
// and not the other is a test failure rather than a slider that does nothing.
#pragma once
#include <string>
#include <vector>

#include "json.hpp"
#include "profile.hpp"

namespace spk {

struct GrainParams {
    bool active = true;
    bool sublayers_active = true;
    double particle_area_um2 = 0.2;
    double particle_scale[3] = {1.6, 1.6, 3.2};
    double particle_scale_layers[3] = {2.0, 1.0, 0.5};
    double density_min[3] = {0.03, 0.03, 0.03};
    double uniformity[3] = {0.97, 0.99, 0.97};
    double blur = 0.65;
    double blur_dye_clouds_um = 1.0;
    double micro_structure[2] = {0.2, 30.0};
    int n_sub_layers = 1;
    /// RFC-025. Native-only: `node_grain`'s output mixed back over its input,
    /// `in + amount * (grained - in)`, in density. 1 is the model's own grain
    /// and skips the mix, so a frame that never sets it is byte for byte what
    /// it was; 0 skips the node's work entirely.
    double amount = 1.0;
    double softness_um = 0.0; // Extra grain-only smoothing, in film micrometres.
};

struct HalationParams {
    bool active = true;
    double scatter_amount = 1.0;
    double scatter_spatial_scale = 1.0;
    /// RFC-034 (amending RFC-025): an **area multiplier** on the back-reflection
    /// halo. It scales the light the base throws back and the area that light
    /// covers together, so every sigma — `halation_first_sigma_um` and the
    /// bounces built on it — takes this value's square root. 1 is the film's
    /// own halo (byte for byte), 2 is twice its area, 0 is off.
    ///
    /// The reference's `halation_amount` scales only the light; see RFC-034 §2
    /// for why this engine deliberately diverges, and `parity_render.py`'s
    /// `expect_divergence` case for how that is held.
    double halation_amount = 1.0;
    /// The film without its anti-halation layer: `apply_halation_preset` reads
    /// the profile's tag as `no`. False is the film as its profile tags it.
    bool antihalation_removed = false;
    double halation_spatial_scale = 1.0;
    double scatter_core_um[3] = {2.2, 2.0, 1.6};
    double scatter_tail_um[3] = {9.3, 9.7, 9.1};
    double scatter_tail_weight[3] = {0.78, 0.65, 0.67};
    double boost_ev = 0.0;
    double boost_range = 0.3;
    double protect_ev = 4.0;
    double halation_strength[3] = {0.05, 0.015, 0.0};
    double halation_first_sigma_um[3] = {65.0, 65.0, 65.0};
    int halation_n_bounces = 3;
    double halation_bounce_decay = 0.5;
    bool halation_renormalize = true;

    /// **The film with no anti-halation layer at all** (`apply_halation_preset`,
    /// tag `no`) takes the back-reflection model instead of the reference's
    /// Gaussian bounces: light the emulsion scatters into the base comes back
    /// off the base's rear face -- Fresnel inside the critical angle, all of it
    /// past it -- and re-exposes the emulsion in a ring at 2 d tan(theta_c)
    /// with a cos^4 tail, summed over the emulsion's re-scatter. The kernel is
    /// a fixed four-Gaussian fit of that integral in units of the base
    /// thickness (`halation_psf.hpp`). False for every film that has a layer,
    /// whose renders are what they always were.
    bool back_reflection = false;
    /// The base's thickness, the one length the back-reflection kernel has.
    /// 120 um is a 35 mm acetate base, and what a CineStill 800T scan measures:
    /// the flat orange band beside a tube light ends at r_c = 1.83 d = 0.21 mm.
    double base_thickness_um = 120.0;
    /// Native-only, **back-reflection only**: how far above what the frame
    /// recorded a highlight is taken to have been, in stops. A digital frame
    /// clips a lamp at +3..+4 EV over mid-grey where the scene had +8..+12, and
    /// the halo is the source's *energy* times a few tenths of a percent, so a
    /// clipped lamp throws almost none. The negative's exposure is lifted by
    /// 2^(headroom * s) before the film edge is laid out (`node_headroom`), s
    /// the product of two smoothsteps of the pixel's brightest channel: within
    /// a stop of the frame's own maximum (`kHeadroomClipFromEv`), and at least
    /// `headroom_from_ev` .. `headroom_to_ev` over mid-grey. The halo and the
    /// film's shoulder both see it. 0 is the recorded frame as it is.
    double headroom_ev = 4.0;
    double headroom_from_ev = 1.5;
    double headroom_to_ev = 2.5;
};

struct DirCouplersParams {
    bool active = true;
    double amount = 1.0;
    double inhibition_samelayer = 1.0;
    double inhibition_interlayer = 1.0;
    double gamma_samelayer_rgb[3] = {0.341, 0.324, 0.273};
    double gamma_interlayer_r_to_gb[2] = {0.355, 0.305};
    double gamma_interlayer_g_to_rb[2] = {0.154, 0.358};
    double gamma_interlayer_b_to_rg[2] = {0.171, 0.225};
    double diffusion_size_um = 20.0;
    double diffusion_tail_um = 200.0;
    double diffusion_tail_weight = 0.06;
};

struct GlareParams {
    bool active = true;
    double percent = 0.03;
    double roughness = 0.7;
    /// **Pixels at the full tier**, and scaled from there at every other tier
    /// (`node_glare`): the blur is the same *fraction of the frame* wherever it
    /// runs, so the export is exactly what it always was and the canvas — the
    /// preview of that export — is what moves to match.
    ///
    /// **Anchored on the output, not on the film, and that is deliberate.** A
    /// tier is not a second scan of the same negative; it is the same scan
    /// previewed at another size, so the honest reference is the scan the user
    /// is comparing against. Expressing this in micrometres of film (divided by
    /// the frame's pitch) was tried first and rejected: a µm constant only
    /// reproduces today's blur at the one resolution it is anchored to —
    /// measured, the unsharp going 0.7 px to 0.5087 on a 6000 px frame and to
    /// 0.1017 on a 1200 px one.
    double blur = 0.5;
    /// RFC-025. Native-only multiplier on `percent` -- and so on the field's
    /// spread too, which is `roughness * percent` -- read where `percent` is.
    ///
    /// RFC-034: an **area multiplier**, on halation's own rule. It scales the
    /// veil's light (`percent`) and the area its blobs cover, so `blur` — in
    /// pixels at the full tier — takes the square root. 1 is the paper's own
    /// glare, byte for byte, and 0 is off.
    ///
    /// **The paper's own glare is a whisper**: `percent` is 0.03, divided by
    /// 100 where the field is added, so 1 is a 3-part-in-10 000 veil — and the
    /// reference's own calibration sweep (`utils/calibration_targets.py`,
    /// `glare_ramp`) only ever asks for 0.02 % to 0.4 %. The app's slider
    /// therefore reaches past ×4; see RFC-034 §3.
    double amount = 1.0;
};

struct DiffusionFilterParams {
    bool active = false;
    std::string filter_family = "black_pro_mist";
    double strength = 0.5;
    double spatial_scale = 1.0;
    double halo_warmth = 0.0;
    double core_intensity = 1.0, core_size = 1.0;
    double halo_intensity = 1.0, halo_size = 1.0;
    double bloom_intensity = 1.0, bloom_size = 1.0;
};

struct PrintCurvesMorphParams {
    bool active = false;
    double gamma_factor = 1.0;
    double gamma_factor_fast = 1.0, gamma_factor_slow = 1.0;
    double gamma_factor_red = 1.0, gamma_factor_green = 1.0, gamma_factor_blue = 1.0;
    double developer_exhaustion = 0.0;
};

// RFC-032 (§26-§27): the film outside the frame. Off by default,
// and off is structural: `film_overscan` is not in the graph, so every render
// without it is byte for byte what it was. Seeds are the randomness RFC-032
// §26.1 requires: the camera seed fixes the machine (gate shape, gate gap,
// frame phase against the perforations, spacing, leak side), the frame seed
// the film advance (过片) and the scan. Film data (edge print layout) is fixed
// per stock and format and needs no seed.
struct OverscanParams {
    bool active = false;
    std::string format = "135";      // 135 | 135_half | 120_645 | 120_6x6 | 120_6x7 | 120_6x8 | 120_6x9
    std::string mode = "strip";      // strip (the whole film width) | filed (a sliver of rebate)
    int camera_seed = 1;
    int frame_seed = 1;
    double fog = 1.0;                // edge fog from the spool, 0 = none
    double leaks = 0.0;              // spool light leaks, 0 = none
    std::string edge_text;           // the manufacturer's edge print; the app decides real vs display names
    double f_number = 0.0;           // EXIF; sets the gate penumbra. 0 = unknown (f/5.6 assumed)
    // RFC-032 §29: the gate's shape family (auto = the camera seed picks one
    // that the format's real cameras have), and what the scan sees through
    // the perforations and past the film's edge: white (a scan's light) or
    // black (a black backing, or a darkroom print of the strip).
    std::string gate = "auto";       // auto | square | rounded | eared | shouldered | kicked
    std::string holes = "white";     // white (a scan: its light) | black (a black backing, or a print)
    // The frame's number as the edge print carries it (owner, 2026-10-03):
    // 0 = the frame seed's draw, as before; 1..99 = this number, on every
    // mark that is the frame's (135: "N" and "NA"; 120: the digit by the
    // triangle, Fujifilm's number). The roll's own counts (Kodak 120's
    // "51/52") are not the frame's and stay seeded.
    int frame_number = 0;
    // What a strip scan shows past the film's long edges: none (nothing --
    // the canvas ends at the film's edge) | black (a carrier, 0.40 mm of it)
    // | open (the scan's light there). `none` is the default since 1.3.1: the
    // black band read as a defect ("some random ... pure black strip part
    // that I clearly don't want", the owner, 2026-10-04).
    std::string carrier = "none";
    // A half-frame pair (135_half, held level): the input carries both
    // pictures, the second starting one advance (19.00 mm) along the film,
    // and the gate is exposed twice on one strip.
    bool pair = false;
    // API-SPEC §21.3 (2026-11-09): the holes a 120 film carries.
    // `none` (every 120 format as before) | `ks65`: 65 mm motion-picture film
    // slit to 120, whose KS perforations survive about 0.98 mm from the new
    // edges and bite into the 56 mm gate. 120 formats only; 135 formats refuse
    // anything but `none`. Hole phase: the frame seed's; the slitter's offset:
    // the camera's.
    std::string perforation = "none";
    // API-SPEC §21.4: the lens's cos^4 falloff inside the gate,
    // times this (1 = cos^4 for the format's lens). Picture only: never fog,
    // leaks or the edge print. 0 = off, byte for byte.
    double falloff = 0.0;
};

// RFC-031: the date back, exposed onto the negative from behind. 135 only by
// the owner's rule; `placement` = frame (lower right, in the picture) or
// rebate (between frames on 135, the lower rebate on 120 -- needs overscan).
struct DateImprintParams {
    bool active = false;
    std::string text;                // already formatted, e.g. "'26 9 28"
    std::string text_b;              // a pair's second frame's date; empty = none on it
    // The shooting data, printed *as well as* the date (1.3.1): between frames
    // on 135, in the margin on 120. Empty = none. `style = data` still prints
    // `text` there alone, as before.
    std::string data_text;
    std::string placement = "frame";
    // 5.5 since 2026-11-11 (was 3.5; 2026-11-10): with the camera
    // imprint's base-scatter glow (API-SPEC §21.2) 3.5 leaves the marks dim
    // and soft; 5.5 gives the owner's MZ-S strip's core and rim hues on Gold 200.
    double exposure_ev = 5.5;        // red-layer exposure above 18 % grey (RFC-031 §3.3)
    // RFC-031 §8 (2026-10-01): three faces of one mechanism. lcd = seven
    // segments, slanted; dots = a dot-matrix date, upright; data = shooting
    // data in a 5x7 face between frames (135) or in the margin (645).
    std::string style = "lcd";       // lcd | dots | data
    double size = 1.0;               // scale on the style's own character height
    std::string corner = "br";       // frame placement: br | bl | tr | tl, in the film's frame (the camera held level)
    double inset_x = 3.0;            // mm from the gate's side to the text (frame placement)
    double inset_y = 2.4;            // mm from the gate's top/bottom to the text (frame placement)
    // API-SPEC §21.2 (2026-11-09): where `data_text` goes. `gap` =
    // between frames, as before, byte for byte | `perfs` = the Pentax MZ-S
    // line: one `|`-separated field per gap between perforations on the top rebate.
    std::string data_placement = "gap";
    // The roll's leader block (MZ-S, before frame 1), `|`-separated, drawn
    // only when `overscan.frame_number` is 1 and `data_placement` is `perfs`.
    std::string data_leader;
};

// API-SPEC §21.1 (2026-11-09): light that reaches the film without
// passing the lens -- a worn seal, an opened back, the 120 window. Exposure
// added on the film in the overscan node, before halation; its colour comes
// from the film's own sensitivity to light through the base (rear) and on the
// emulsion (front). Works with the film edge on or off. `kind = off` is
// structural: nothing is added and no new light is computed.
struct LeakParams {
    // off | auto | band | wash | spot. spot: every format since 2026-11-15 (120 only before). The edge
    // burn was `edge` here on 2026-11-15; since 2026-11-16 it is `edge` below, beside the kind.
    std::string kind = "off";
    double amount = 1.0;             // 0..4, on overscan.fog's scale
    double rate = 1.0;               // 0..1, the chance this frame shows the camera's leak
    double front = -1.0;             // -1 = the camera seed's; 0..1 = the core's share of front light
    // API-SPEC §21.8 (2026-11-15): 0 = the leak's draws are the camera's and the frame's, as before;
    // non-zero seeds both leak streams (camera 21, frame 22) from it, and nothing else in the render moves.
    int seed = 0;
    // API-SPEC §21.9 (2026-11-16): the edge burn's strength, 0..4 on `amount`'s scale; 0 = none. Its own,
    // beside the kind's: a frame can have a band and the edge burn, each at its strength.
    double edge = 0.0;
    // §21.8: replay a camera leak without changing overscan. Zero is a real seed.
    int camera_seed = -1;
    int frame_seed = -1;
};

struct FilmRenderParams {
    double density_curve_gamma = 1.0;
    GrainParams grain;
    HalationParams halation;
    DirCouplersParams dir_couplers;
    GlareParams glare;
    OverscanParams overscan;
    DateImprintParams date_imprint;
    LeakParams leak;
};

// RFC-024: the virtual contrast mask, a neutral spatial gain on the
// enlarger's image exposure before pre-flash and paper development. Off by
// default, and `active = false` leaves the print path's nodes and kernels
// exactly as they were -- the bypass is structural, not a unity gain.
//
// Units are the RFC's: stops of paper exposure relative to the negative's own
// mid-grey through the same enlarger. `highlights` / `shadows` are named for
// the *final print* (RFC-024 §5.1): print highlights are the low projected
// exposures a dense negative gives, and they are raised; print shadows are the
// high ones, and they are lowered. Each is the change the curve makes to a
// base exposure `kContrastMaskReach` stops beyond its knee, so 0 disables that
// branch exactly.
//
// The defaults are placeholders, not recommendations: every control is the
// user's to set, and none is calibrated (RFC-024 §12.5).
struct ContrastMaskParams {
    bool active = false;
    double highlights = 0.0;   ///< stops raised, print-highlight side
    double shadows = 0.0;      ///< stops lowered, print-shadow side
    double core = 1.0;         ///< half-width of the identity core, stops
    double scale = 0.03;       ///< base extractor's sigma, fraction of the long edge
    /// The base extractor, by name. Only "gaussian" (the classic unsharp mask)
    /// is a product scheme: the self-guided filter behaved like the per-pixel
    /// arm at its fixed threshold (RFC-024 §12.4), so it is reachable only
    /// through `SPEKTRALAB_MASK_GUIDED` for research.
    std::string scheme = "gaussian";
};

bool is_known_contrast_mask_scheme(const std::string& scheme);

struct PrintRenderParams {
    GlareParams glare;
    ContrastMaskParams contrast_mask;
    PrintCurvesMorphParams density_curves_morph;
    // Print-layer EDR master toggle. It defaults off so the legacy print
    // path remains byte-identical until the user opts in.
    bool edr_enabled = false;
};

// RFC-023's Scene Latitude Mapping: a pointwise gain before spectral
// upsampling that compresses the scene's two ends onto the medium while an
// identity core stays exactly untouched. The axis is stops relative to the
// metered mid-grey, measured after auto-exposure and before Exp. Comp.
// (RFC-023 §5.1, §15.4). These are the **resolved** knees and rooms: the UI's
// pull-backs are solved into them at commit time (`spk_scene_latitude`) and
// never travel on the wire, so a paper change cannot re-render an old edit
// (§8.3). A side whose room is 0 is off, exactly.
struct SceneLatitudeParams {
    bool active = false;
    std::string norm = "power";     ///< power | y | max -- the scalar the gain is computed on
    double highlight_knee = 2.0;    ///< K_h, stops
    double highlight_room = 0.0;    ///< H_h, stops; 0 = the highlight side is off
    double shadow_knee = -2.0;      ///< K_s, stops
    double shadow_room = 0.0;       ///< H_s, stops; 0 = the shadow side is off
    double rolloff = 2.0;           ///< m, the roll-off order (§5.5)
    double max_lift = 4.0;          ///< L_max, stops: the smooth bound on the shadow lift (§15.5)
    // A half-frame pair: the second frame's own curve. `split` is where the
    // second frame starts along the piece's long edge, as a fraction of it
    // (0 = one frame, one curve). Roll-off, bound and norm are shared.
    double split = 0.0;
    bool b_active = false;
    double b_highlight_knee = 2.0, b_highlight_room = 0.0;
    double b_shadow_knee = -2.0, b_shadow_room = 0.0;
};

bool is_known_scene_latitude_norm(const std::string& norm);
bool is_known_camera_filter(const std::string& name);

// The Decode curve (API-SPEC §17): a tone curve the host draws on the scene
// before the film, as a table. **The axis is stops about the metered mid-grey**,
// as Scene Latitude's is: the unit square's 0…1 is −kSceneCurveStops…
// +kSceneCurveStops on both axes, so the curve's centre is mid-grey and its
// identity is the diagonal. Five rows of `n` samples, in the order the host's
// Edit curve keeps them -- rgb, luma, r, g, b -- each row the curve at i/(n−1),
// in 0…1. Applied luma first (a gain on Y, hue kept), then rgb on each channel,
// then each channel's own, as the Layer 2 pass orders them. "" = off.
constexpr double kSceneCurveStops = 8.0;
constexpr size_t kSceneCurveRows = 5;
/// Parses the wire's text -- `5n` comma-separated numbers in 0…1, n ≥ 2 --
/// into `table` (row-major) and `n`. "" parses to an empty table.
bool parse_scene_curve(const std::string& text, std::vector<float>& table, size_t& n, std::string& error);

// API-SPEC §21.6 (2026-11-09): the lens's character, a pass on
// the source before the film chain (`lens.cpp`), so the rebate, edge print,
// fog, leaks and date never pass it. Sizes are micrometres on the film at the
// frame's corner (h = 1: distance from the source frame's centre over its
// half-diagonal). `active = false` is structural.
struct LensAberrationParams {
    bool active = false;
    double field_curvature_um = 0.0;   // 0..120: isotropic sigma at h = 1
    double astigmatism_um = 0.0;       // -120..120: extra sigma, tangential (> 0) or radial (< 0), at h = 1
    double field_exponent = 2.0;       // 1..4: sigma ~ h^p
    double sharp_radius = 0.0;         // 0..0.8: h below which nothing blurs (smooth knee)
    double coma_um = 0.0;              // -150..150: the comet's length at h = 1; sign = outward / inward
    double spherical_amount = 0.0;     // 0..0.6: the glow's share of the light
    double spherical_um = 60.0;        // 10..400: the glow's radius
    double lateral_ca_r = 0.0;         // -3..3: red's radial scale against green at h = 1, in thousandths
    double lateral_ca_b = 0.0;         // -3..3: the same for blue
    double loca_um = 0.0;              // 0..30: sigma of the defocused channels
    std::string loca_sign = "purple";  // purple (R and B soft) | green (G soft)
    double loca_highlight_gate = 1.0;  // 0 = everywhere, 1 = on highlight edges only
};

struct CameraParams {
    double exposure_compensation_ev = 0.0;
    bool auto_exposure = true;
    /// Which exposure intent the meter follows (RFC-015 §2.3). The default is
    /// the reference's own, and it stays: three of the seven names are the
    /// legacy meters, whose arithmetic the parity harnesses pin.
    std::string auto_exposure_method = "center_weighted";
    double lens_blur_um = 0.0;
    double film_format_mm = 35.0;
    double filter_uv[3] = {0.0, 410.0, 8.0};
    double filter_ir[3] = {0.0, 675.0, 15.0};
    /// A colour filter on the lens, by name (`camera_filters.hpp`: "w8", "w25",
    /// ...; "" = none). It shapes the light the picture is made of and nothing
    /// else: the film's edge print, fog and date back never pass the lens.
    /// The filter factor is given (18 % grey keeps its exposure). Native only.
    std::string filter;
    DiffusionFilterParams diffusion_filter;
    LensAberrationParams lens_aberrations;
    SceneLatitudeParams scene_latitude;
    /// The Decode curve's table, as the wire carries it (`parse_scene_curve`).
    /// Native only; "" = off, and the node is not dispatched.
    std::string scene_curve;
    /// RFC-052 §6.4: the stamp of the scene layers this develop is of -- the
    /// name the host gave `spk_set_scene_layers` for the planes and gains the
    /// session holds. The planes travel by that call, the stamp by the wire, so
    /// a render whose stamp is not the held set's is refused (both named)
    /// rather than developed on the masks of the stroke before. Native only;
    /// "" = no layers, and the node is not dispatched.
    std::string scene_layers;
};

struct EnlargerParams {
    std::string illuminant = "TH-KG3";
    double print_exposure = 1.0;
    bool print_exposure_compensation = true;
    bool normalize_print_exposure = true;
    double y_filter_shift = 0.0, m_filter_shift = 0.0;
    // What one unit of the two shifts is, in the head's own CC units. 1 is
    // the reference's (a shift of 1 is 1 CC on a pack of ~55/65: 0.05 stop
    // at most, nothing a person can see). A host with a -1..1 control sets
    // what its ends mean here; the wire's own range stays the oracle's.
    double filter_shift_scale = 1.0;
    double y_filter_neutral = 55.0, m_filter_neutral = 65.0, c_filter_neutral = 0.0;
    double lens_blur = 0.0;
    DiffusionFilterParams diffusion_filter;
    double preflash_exposure = 0.0;
    double preflash_y_filter_shift = 0.0, preflash_m_filter_shift = 0.0;
};

struct ScannerParams {
    /// **Pixels**, and it stays that way here: `scanner_lens_blur` is on the
    /// wire (range 0…20, print layer), so its unit is the contract's to
    /// change, not this file's. The app never sends it, so nothing in the
    /// product moves either way. See the note on the pixel-unit item.
    double lens_blur = 0.0;
    bool white_correction = false, black_correction = false;
    double white_level = 0.98, black_level = 0.01;
    /// `{sigma, amount}`: the sigma is **pixels at the full tier**, scaled
    /// from there at every other tier exactly like the glare blur above, and
    /// the amount is the unitless gain it always was. See `GlareParams::blur`
    /// for why the reference is the output and not the film.
    double unsharp_mask[2] = {0.7, 0.7};
};

struct GeometryParams {
    double crop_x = 0.0, crop_y = 0.0, crop_w = 1.0, crop_h = 1.0;
    double rotation_deg = 0.0;
    int quarter_turns = 0;
    bool flip_h = false, flip_v = false;

    bool is_identity() const {
        return crop_x == 0.0 && crop_y == 0.0 && crop_w == 1.0 && crop_h == 1.0 &&
               rotation_deg == 0.0 && (quarter_turns % 4) == 0 && !flip_h && !flip_v;
    }
};

// One struct for both specs, but *not* one set of defaults: the input side is
// `InputGamutCompressSpec(active=True, algorithm="xy")` and the output side is
// `OutputGamutCompressSpec(algorithm="cam16ucs", lightness_compression=
// (0.7, 1.0, 2.2))`. Sharing the struct and forgetting that cost a build that
// refused every default configuration with "output gamut compression 'xy' is
// not implemented" -- so the two are constructed by name below.
struct GamutCompressSpec {
    bool active = true;
    std::string algorithm = "xy";              // input: "xy"; output: "cam16ucs" | "off"
    double knee[3] = {0.0, 1.0, 6.0};
    bool lightness_compression_active = false;
    double lightness_compression[3] = {0.7, 1.0, 2.2};

    static GamutCompressSpec input_default() { return GamutCompressSpec{}; }
    static GamutCompressSpec output_default() {
        GamutCompressSpec s;
        s.active = true;
        s.algorithm = "cam16ucs";
        s.lightness_compression_active = true;
        return s;
    }
};

struct IOParams {
    std::string input_color_space = "ProPhoto RGB";
    bool input_cctf_decoding = false;
    /// **The working space** since RFC-018 §5.1. The engine renders into it,
    /// the app grades in it, and the conversion to a display or an export
    /// space happens once, at the end, in the app's own output transform
    /// (`spk_output_transform`).
    ///
    /// It used to read `"sRGB"` while `spk_open` hardcoded Display P3 — a
    /// header and a behaviour that disagreed, which is RFC-018 §4.2. The two
    /// agree now, and the *resolved* space (this default or an explicit
    /// `io.output_color_space` in the delta) is echoed in the `open` reply so
    /// the frontend reads it rather than assuming it.
    std::string output_color_space = "ProPhoto RGB";
    bool output_cctf_encoding = true;
    GamutCompressSpec input_gamut_compress = GamutCompressSpec::input_default();
    GamutCompressSpec output_gamut_compress = GamutCompressSpec::output_default();
    bool crop = false;
    double crop_center[2] = {0.5, 0.5};
    double crop_size[2] = {0.1, 0.1};
    GeometryParams geometry;
    double upscale_factor = 1.0;
    bool negative_hue_correction = true;  // §18: refine an optical colour print from the negative
    bool scan_film = false;
    /// RFC-028: the Digital Intermediate. The negative is read in printing
    /// density with its base removed per wavelength, reversed on the film's
    /// own neutral curve, and written as Cineon-style log. It replaces the
    /// paper exactly as `scan_film` does, and `scan_film` wins if both are set.
    /// Ignored for a positive film, which has no mask and no paper.
    bool digital_intermediate = false;
    /// RFC-028 §10: the optional blue-sector correction of the DI's colour
    /// step. Off by default, by the user's decision of 2026-09-29.
    bool digital_intermediate_blue_compensation = false;
    /// `scan_hdr` (2026-11-06; `core/scan_hdr.hpp`): a
    /// slide scanned with each dye layer's shoulder moved above its own knee
    /// and the layer lifted inside the scan, so its clear base lands at
    /// `scan_hdr_headroom` x today's. 0 (or anything up to 1) is today's scan,
    /// byte for byte. Only a positive film scanned (`scan_film`) has it;
    /// anything else ignores it.
    double scan_hdr_headroom = 0.0;
    /// The SDR rendition: the clear base at the page's white (0.98), the
    /// headroom `0.98 / Y_white` -- the study's H_sdr. Wins over the headroom.
    bool scan_hdr_stretch = false;
    /// The scan's gain, so an HDR rendition above white fits within the
    /// output (1 / H for H's rendition); 1 is today's.
    double scan_hdr_output_scale = 1.0;
    /// The long edge of the `live` tier, i.e. the size every interactive edit
    /// renders at — the app's **preview resolution**, and a user setting.
    /// `engine.cpp` resolves the `live` row of its tier table from here, so
    /// the tier's *size* is data while its *name* stays what the wire
    /// addresses (CONTRACT §1.2.3).
    ///
    /// **The default is the old constant, 1600, and that is what makes this
    /// additive**: a caller that never sends the field renders exactly what it
    /// always rendered, so no parity number moves. What it deliberately does
    /// not do is move auto exposure — `kMeterLongEdge` is its own constant,
    /// and the only place the two meet is the meter's reuse of the live tier
    /// image, which happens only while this field equals it.
    int preview_long_edge = 1600;
};

struct SettingsParams {
    std::string rgb_to_raw_method = "hanatos2025";
    bool apply_hanatos2025_adaptation_window = true;
    bool apply_hanatos2025_adaptation_surface = false;
    double spectral_gaussian_blur = 0.0;
    bool use_enlarger_lut = false;
    bool use_scanner_lut = false;
    int lut_resolution = 17;
    std::string grain_sampler = "stochastic";
    std::string working_precision = "float32";
    int preview_max_size = 640;
    bool preview_mode = false;
    bool neutral_print_filters_from_database = true;

    // RFC-020 §3.1's... no: §4's striped execution, step 4. Three questions
    // that were one field in the first draft, and the split is not cosmetic:
    // a count cannot express "on" (a count is *policy*, and §7 puts policy in
    // `choose_strip_height` inside the engine -- an app picking a number would
    // be RFC-021 leaking into the client a release early), and a height is the
    // quantity RFC-021 actually chooses, because the same count means wildly
    // different working sets on a 24 MP and a 102 MP frame.
    //
    // All three are execution settings, not look settings: the picture is
    // bit-identical either way (§6's gate is the hash), so none of them may
    // invalidate a cached negative or a tier. They are `live` in the schema for
    // that reason -- written straight onto the running pipeline, read by the
    // next render, and no rebuild for a change that cannot move a pixel.
    /// The film's grain realisation (`grain_seed`): 0 draws a
    /// fresh one each render (today's); any other value is that realisation,
    /// so two renders of one frame -- a slide's SDR and HDR renditions
    /// (`scan_hdr`) -- carry the same grain.
    int film_seed = 0;

    bool striped = false;              ///< run the striped executor at all
    int strip_rows = 0;                ///< 0 = let `choose_strip_height` decide
    int strip_budget_bytes = 0;        ///< accepted, recorded, varies nothing yet (§7)
};

struct DebugParams {
    bool deactivate_spatial_effects = false;
    bool deactivate_stochastic_effects = false;
    bool lut_mode = false;
};

struct Params {
    Profile film, print;
    /// The paper whose spectral sensitivity defines the DI's printing density:
    /// the film's own `target_print`, the paper it was balanced for, loaded
    /// whether or not the DI is on so switching to it is a print-layer change.
    /// It is never the session's `print_stock`, which the DI hides.
    Profile di_paper;
    std::string film_stock = "kodak_portra_400";
    std::string print_stock = "kodak_portra_endura";
    FilmRenderParams film_render;
    PrintRenderParams print_render;
    CameraParams camera;
    EnlargerParams enlarger;
    ScannerParams scanner;
    IOParams io;
    SettingsParams settings;
    DebugParams debug;
};

// --- the wire schema ---------------------------------------------------

enum class FieldType { Float, Bool, Str, Int };
enum class Layer { Shoot, Print };

struct SchemaField {
    const char* name;
    const char* path;          // dotted, into Params, as service/schema.py spells it
    FieldType type;
    Layer layer;
    bool has_range;
    double lo, hi;
    bool live;                 // writable onto a live pipeline without a rebuild
};

const std::vector<SchemaField>& schema_fields();

// The `params_schema` reply, identical in shape to the Python service's.
Json transport_schema();

// `validate_delta` -- unknown field, wrong type, out of range. The message is
// the user-facing one; `param` names the offending field.
bool validate_delta(const Json& delta, std::string& error, std::string& param);

// The seven accepted `auto_exposure_method` names: RFC-015 §2.3's four intents
// plus the three legacy meters. The names are checked here rather than at
// render time because `set_params`/`open` is where a user error can still be
// reported as one — the meter used to be the first thing to notice, which
// meant an unknown name surfaced as a failed render long after the edit.
// The meter keeps its own check as a backstop for a `Params` built in code.
bool is_known_exposure_method(const std::string& method);

// True if the delta touches anything outside LIVE_MUTABLE, i.e. needs a
// pipeline rebuild rather than an in-place write.
bool delta_needs_rebuild(const Json& delta);
bool delta_touches_shoot(const Json& delta);

// Writes a validated delta onto a tree in place. Stock fields are skipped:
// they need a profile load and a rebuild, which is the caller's business.
void apply_delta(Params& params, const Json& delta);

// Current resolved values for every declared field -- the `params` block in
// every reply.
Json read_params(const Params& params);

// `params_builder.digest_params`: neutral filters from the database, the
// preview/lut/debug switches, then the stock-specific overrides and the
// halation preset. Must run before a pipeline is built.
bool digest(Params& params, const Json& neutral_filters, std::string& error);

// The halation preset `digest` applies, keyed by the film's `use` and its
// `antihalation` tag (or `no`, under `antihalation_removed`). Exposed because
// `spk_set_params` changes that switch without a digest.
void apply_halation_preset(Params& params);

// `init_params` + `digest`, with the profiles loaded from `resources_dir`.
bool init_params(const std::string& resources_dir, const std::string& film_stock,
                 const std::string& print_stock, const Json& neutral_filters,
                 Params& out, std::string& error);

}  // namespace spk
