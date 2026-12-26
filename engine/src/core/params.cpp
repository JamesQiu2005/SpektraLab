#include "params.hpp"

#include "camera_filters.hpp"
#include "halation_psf.hpp"

#include <cmath>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <initializer_list>
#include <sstream>
#include <unordered_map>

namespace spk {

namespace {

constexpr FieldType F = FieldType::Float;
constexpr FieldType B = FieldType::Bool;
constexpr FieldType S = FieldType::Str;
constexpr FieldType I = FieldType::Int;
constexpr Layer SHOOT = Layer::Shoot;
constexpr Layer PRINT = Layer::Print;

// service/schema.py::LIVE_MUTABLE -- deliberately short. API-SPEC §1 verified
// these three specifically; everything else gets a rebuild, which measured
// 18.8 ms against a 190 ms reprint, so the conservative default is nearly free.
bool is_live(const char* name) {
    // RFC-020 §4's three execution fields, and they belong here for the same
    // reason the others do: a change that cannot move a pixel must not cost a
    // pipeline rebuild. This is also what `parity_render`'s strip axis leans
    // on -- it flips `strip_rows` between renders in one session, so a field
    // that quietly needed a rebuild would show up as that loop slowing down
    // rather than as a failure.
    if (std::strcmp(name, "striped") == 0 || std::strcmp(name, "strip_rows") == 0 ||
        std::strcmp(name, "strip_budget_bytes") == 0) return true;
    return std::strcmp(name, "print_exposure") == 0 || std::strcmp(name, "m_filter_shift") == 0 ||
           std::strcmp(name, "y_filter_shift") == 0 || std::strcmp(name, "preflash_exposure") == 0 ||
           std::strcmp(name, "preflash_y_filter_shift") == 0 || std::strcmp(name, "preflash_m_filter_shift") == 0 ||
           std::strcmp(name, "filter_shift_scale") == 0;
}

const SchemaField kFields[] = {
    {"film_stock",               "film.info.stock",                       S, SHOOT, false, 0, 0, false},
    {"print_stock",              "print.info.stock",                      S, PRINT, false, 0, 0, false},
    {"exposure_compensation_ev", "camera.exposure_compensation_ev",       F, SHOOT, true, -8.0, 8.0, false},
    {"auto_exposure",            "camera.auto_exposure",                  B, SHOOT, false, 0, 0, false},
    // RFC-015 §3. Immediately after `auto_exposure`, which is where the Python
    // schema declares it too — `parity_schema.py` compares the two tables in
    // order, not as sets.
    {"auto_exposure_method",     "camera.auto_exposure_method",           S, SHOOT, false, 0, 0, false},
    // 3…300 since 2026-11-11 (the oracle's 4…200): 8×10 sheet film is 245 mm long, a square
    // picture on 8mm 3.68 (API-SPEC §20; `parity_schema.py` records the divergence).
    {"film_format_mm",           "camera.film_format_mm",                 F, SHOOT, true, 3.0, 300.0, false},
    {"lens_blur_um",             "camera.lens_blur_um",                   F, SHOOT, true, 0.0, 200.0, false},
    {"halation_active",          "film_render.halation.active",           B, SHOOT, false, 0, 0, false},
    {"halation_amount",          "film_render.halation.halation_amount",  F, SHOOT, true, 0.0, 4.0, false},
    {"halation_boost_ev",        "film_render.halation.boost_ev",         F, SHOOT, true, 0.0, 8.0, false},
    {"grain_active",             "film_render.grain.active",              B, SHOOT, false, 0, 0, false},
    {"grain_sublayers_active",   "film_render.grain.sublayers_active",    B, SHOOT, false, 0, 0, false},
    {"dir_couplers_active",      "film_render.dir_couplers.active",       B, SHOOT, false, 0, 0, false},
    {"dir_couplers_amount",      "film_render.dir_couplers.amount",       F, SHOOT, true, 0.0, 4.0, false},
    {"density_curve_gamma",      "film_render.density_curve_gamma",       F, SHOOT, true, 0.2, 4.0, false},
    {"input_color_space",        "io.input_color_space",                  S, SHOOT, false, 0, 0, false},
    {"input_cctf_decoding",      "io.input_cctf_decoding",                B, SHOOT, false, 0, 0, false},
    {"geometry_crop_x",          "io.geometry.crop_x",                    F, SHOOT, true, 0.0, 1.0, false},
    {"geometry_crop_y",          "io.geometry.crop_y",                    F, SHOOT, true, 0.0, 1.0, false},
    {"geometry_crop_w",          "io.geometry.crop_w",                    F, SHOOT, true, 1e-4, 1.0, false},
    {"geometry_crop_h",          "io.geometry.crop_h",                    F, SHOOT, true, 1e-4, 1.0, false},
    {"geometry_rotation_deg",    "io.geometry.rotation_deg",              F, SHOOT, true, -45.0, 45.0, false},
    {"geometry_quarter_turns",   "io.geometry.quarter_turns",             I, SHOOT, true, 0, 3, false},
    {"geometry_flip_h",          "io.geometry.flip_h",                    B, SHOOT, false, 0, 0, false},
    {"geometry_flip_v",          "io.geometry.flip_v",                    B, SHOOT, false, 0, 0, false},
    {"print_exposure",           "enlarger.print_exposure",               F, PRINT, true, 0.05, 20.0, true},
    {"m_filter_shift",           "enlarger.m_filter_shift",               F, PRINT, true, -1.0, 1.0, true},
    {"y_filter_shift",           "enlarger.y_filter_shift",               F, PRINT, true, -1.0, 1.0, true},
    {"c_filter_neutral",         "enlarger.c_filter_neutral",             F, PRINT, true, 0.0, 200.0, false},
    {"m_filter_neutral",         "enlarger.m_filter_neutral",             F, PRINT, true, 0.0, 200.0, false},
    {"y_filter_neutral",         "enlarger.y_filter_neutral",             F, PRINT, true, 0.0, 200.0, false},
    {"preflash_exposure",        "enlarger.preflash_exposure",            F, PRINT, true, 0.0, 1.0, true},
    {"enlarger_illuminant",      "enlarger.illuminant",                   S, PRINT, false, 0, 0, false},
    {"glare_active",             "print_render.glare.active",             B, PRINT, false, 0, 0, false},
    {"scanner_white_correction", "scanner.white_correction",              B, PRINT, false, 0, 0, false},
    {"scanner_black_correction", "scanner.black_correction",              B, PRINT, false, 0, 0, false},
    {"scanner_lens_blur",        "scanner.lens_blur",                     F, PRINT, true, 0.0, 20.0, false},
    {"output_color_space",       "io.output_color_space",                 S, PRINT, false, 0, 0, false},
    {"output_cctf_encoding",     "io.output_cctf_encoding",               B, PRINT, false, 0, 0, false},
    {"scan_film",                "io.scan_film",                          B, PRINT, false, 0, 0, false},
    {"extended_dynamic_range",   "print_render.edr_enabled",              B, PRINT, false, 0, 0, false},
    // RFC-020 §4's striped execution -- three fields, and the split is the
    // point: `striped` is the switch, `strip_rows` the height (0 = the engine's
    // policy decides, §7), and the budget is accepted and varied by nothing
    // yet. They sit here, between `extended_dynamic_range` and
    // `preview_long_edge`, because that is where `parity_schema.py` inserts
    // every entry of its NATIVE_ONLY table -- the oracle's own last field is
    // `preview_long_edge`, and the native extensions go immediately before it
    // in that table's order. Appending them after it is a FAIL there, and it
    // is a FAIL that reads as a rename or a moved path.
    // `SchemaField` is positional: has_range, lo, hi, live. All three are
    // `live` -- switching modes cannot move a pixel, so requiring a rebuild
    // would be the schema lying -- and `striped` is the one row whose range is
    // absent rather than zero-width.
    {"striped",                  "settings.striped",                     B, PRINT, false, 0, 0, true},
    {"strip_rows",               "settings.strip_rows",                  I, PRINT, true, 0.0, 16384.0, true},
    {"strip_budget_bytes",       "settings.strip_budget_bytes",          I, PRINT, true, 0.0, 8e9, true},
    // RFC-024's virtual contrast mask. Native-only like the strip fields, so
    // they sit in the same place for the same reason -- before
    // `preview_long_edge`, in `parity_schema.py`'s NATIVE_ONLY order. PRINT
    // layer: a mask edit reprints the cached negative and never re-develops it
    // (RFC-024 §8). Not live, because the analysis is prepared per run and a
    // rebuild is the cheap, honest default.
    {"contrast_mask_active",     "print_render.contrast_mask.active",     B, PRINT, false, 0, 0, false},
    {"contrast_mask_highlights", "print_render.contrast_mask.highlights", F, PRINT, true, 0.0, 3.0, false},
    {"contrast_mask_shadows",    "print_render.contrast_mask.shadows",    F, PRINT, true, 0.0, 3.0, false},
    {"contrast_mask_core",       "print_render.contrast_mask.core",       F, PRINT, true, 0.0, 3.0, false},
    // Scale 0.002-0.12, the user's decision of 2026-09-24: below ~4/preview
    // long edge the live tier caps the analysis grid and the canvas stops
    // matching the export, and 0.25 cost 161 ms per live edit (host Gaussian).
    {"contrast_mask_scale",      "print_render.contrast_mask.scale",      F, PRINT, true, 0.002, 0.12, false},
    {"contrast_mask_scheme",     "print_render.contrast_mask.scheme",     S, PRINT, false, 0, 0, false},
    // RFC-023's Scene Latitude Mapping, native-only and in the same place for
    // the same reason. SHOOT layer: the gain sits before the film, so an edit
    // re-develops the negative. The knees and rooms are the *resolved* curve
    // (RFC-023 §8.3) -- `spk_scene_latitude` solves them from the UI's
    // pull-backs -- and a room of 0 turns that side off exactly.
    {"scene_latitude_active",         "camera.scene_latitude.active",         B, SHOOT, false, 0, 0, false},
    {"scene_latitude_norm",           "camera.scene_latitude.norm",           S, SHOOT, false, 0, 0, false},
    {"scene_latitude_highlight_knee", "camera.scene_latitude.highlight_knee", F, SHOOT, true, -24.0, 24.0, false},
    {"scene_latitude_highlight_room", "camera.scene_latitude.highlight_room", F, SHOOT, true, 0.0, 24.0, false},
    {"scene_latitude_shadow_knee",    "camera.scene_latitude.shadow_knee",    F, SHOOT, true, -24.0, 24.0, false},
    {"scene_latitude_shadow_room",    "camera.scene_latitude.shadow_room",    F, SHOOT, true, 0.0, 24.0, false},
    {"scene_latitude_rolloff",        "camera.scene_latitude.rolloff",        F, SHOOT, true, 1.0, 4.0, false},
    {"scene_latitude_max_lift",       "camera.scene_latitude.max_lift",       F, SHOOT, true, 0.25, 12.0, false},
    // RFC-025's decoupled effect strengths, native-only and placed like the
    // rest. `halation_amount` and `dir_couplers_amount` were on the wire
    // already; these are the three the switches could not reach. Scatter is
    // `HalationParams::scatter_amount`, which `halation_active` used to be the
    // only way to turn off -- and it is a mix weight, so above 1 it sharpens.
    {"halation_scatter_amount",  "film_render.halation.scatter_amount",   F, SHOOT, true, 0.0, 1.0, false},
    {"grain_softness_um",        "film_render.grain.softness_um",         F, SHOOT, true, 0.0, 16.0, false},
    {"grain_amount",             "film_render.grain.amount",              F, SHOOT, true, 0.0, 2.0, false},
    // RFC-034: the range is the *veil's* range, not halation's. The paper's own
    // glare is 0.03 percent of the illuminant before the field's own /100 --
    // the reference's calibration sweep never asks for more than 0.4 percent --
    // so a ceiling of 4 is a whisper and a slider that ends there cannot be
    // seen at all. 30 is 0.9 percent: a veil that lifts the frame by about 4
    // counts out of 255 and moves a third of its pixels by more than 4.
    {"glare_amount",             "print_render.glare.amount",             F, PRINT, true, 0.0, 30.0, false},
    // RFC-028's Digital Intermediate, native-only and placed like the rest.
    // PRINT layer: it replaces the paper and reads the cached negative.
    {"digital_intermediate",     "io.digital_intermediate",               B, PRINT, false, 0, 0, false},
    {"digital_intermediate_blue_compensation", "io.digital_intermediate_blue_compensation",
                                                                          B, PRINT, false, 0, 0, false},
    // RFC-032/031: overscan and the date back. Native-only, placed
    // before `preview_long_edge` like every native field. SHOOT layer: both
    // are exposure on the negative, so an edit re-develops it.
    {"overscan_active",          "film_render.overscan.active",           B, SHOOT, false, 0, 0, false},
    {"overscan_format",          "film_render.overscan.format",           S, SHOOT, false, 0, 0, false},
    {"overscan_mode",            "film_render.overscan.mode",             S, SHOOT, false, 0, 0, false},
    {"overscan_camera_seed",     "film_render.overscan.camera_seed",      I, SHOOT, true, 0.0, 2147483647.0, false},
    {"overscan_frame_seed",      "film_render.overscan.frame_seed",       I, SHOOT, true, 0.0, 2147483647.0, false},
    {"overscan_fog",             "film_render.overscan.fog",              F, SHOOT, true, 0.0, 4.0, false},
    {"overscan_leaks",           "film_render.overscan.leaks",            F, SHOOT, true, 0.0, 4.0, false},
    {"overscan_edge_text",       "film_render.overscan.edge_text",        S, SHOOT, false, 0, 0, false},
    {"overscan_f_number",        "film_render.overscan.f_number",         F, SHOOT, true, 0.0, 64.0, false},
    {"overscan_gate",            "film_render.overscan.gate",             S, SHOOT, false, 0, 0, false},
    {"overscan_holes",           "film_render.overscan.holes",            S, SHOOT, false, 0, 0, false},
    {"date_imprint_active",      "film_render.date_imprint.active",       B, SHOOT, false, 0, 0, false},
    {"date_imprint_text",        "film_render.date_imprint.text",         S, SHOOT, false, 0, 0, false},
    {"date_imprint_placement",   "film_render.date_imprint.placement",    S, SHOOT, false, 0, 0, false},
    {"date_imprint_ev",          "film_render.date_imprint.exposure_ev",  F, SHOOT, true, -2.0, 8.0, false},
    {"date_imprint_style",       "film_render.date_imprint.style",        S, SHOOT, false, 0, 0, false},
    {"date_imprint_size",        "film_render.date_imprint.size",         F, SHOOT, true, 0.4, 3.0, false},
    {"date_imprint_corner",      "film_render.date_imprint.corner",       S, SHOOT, false, 0, 0, false},
    {"date_imprint_inset_x",     "film_render.date_imprint.inset_x",      F, SHOOT, true, 0.0, 30.0, false},
    {"date_imprint_inset_y",     "film_render.date_imprint.inset_y",      F, SHOOT, true, 0.0, 30.0, false},
    // The film with its anti-halation layer taken off (a cine negative with
    // the remjet removed is the case that has a name). Native-only, placed like
    // the rest. It overrides the profile's `antihalation` tag with `no`, the
    // preset no stock in the catalogue carries; false is the film's own layer,
    // exactly. SHOOT: the halo is exposure on the negative.
    {"antihalation_removed",     "film_render.halation.antihalation_removed", B, SHOOT, false, 0, 0, false},
    // The frame number the edge print carries; 0 = the frame seed's draw.
    // Native-only, SHOOT, after `antihalation_removed` (parity_schema reads
    // the two tables in order).
    {"overscan_frame_number",    "film_render.overscan.frame_number",     I, SHOOT, true, 0.0, 99.0, false},
    // What a strip scan shows past the film's long edges. Native-only, SHOOT,
    // after `overscan_frame_number`.
    {"overscan_carrier",         "film_render.overscan.carrier",          S, SHOOT, false, 0, 0, false},
    // A half-frame pair on one strip, and its second frame's date. Native-only,
    // SHOOT, after `overscan_carrier`.
    {"overscan_pair",            "film_render.overscan.pair",             B, SHOOT, false, 0, 0, false},
    {"date_imprint_text_b",      "film_render.date_imprint.text_b",       S, SHOOT, false, 0, 0, false},
    // The shooting data printed beside the frame as well as the date (1.3.1).
    // Native-only, SHOOT, after `date_imprint_text_b`.
    {"date_imprint_data_text",   "film_render.date_imprint.data_text",    S, SHOOT, false, 0, 0, false},
    // A pair's second frame's Scene Placement (RFC-023 on a pair). Native-only,
    // SHOOT, after `date_imprint_text_b`.
    {"scene_latitude_split",            "camera.scene_latitude.split",            F, SHOOT, true, 0.0, 1.0, false},
    {"scene_latitude_b_active",         "camera.scene_latitude.b_active",         B, SHOOT, false, 0, 0, false},
    {"scene_latitude_b_highlight_knee", "camera.scene_latitude.b_highlight_knee", F, SHOOT, true, -24.0, 24.0, false},
    {"scene_latitude_b_highlight_room", "camera.scene_latitude.b_highlight_room", F, SHOOT, true, 0.0, 24.0, false},
    {"scene_latitude_b_shadow_knee",    "camera.scene_latitude.b_shadow_knee",    F, SHOOT, true, -24.0, 24.0, false},
    {"scene_latitude_b_shadow_room",    "camera.scene_latitude.b_shadow_room",    F, SHOOT, true, 0.0, 24.0, false},
    // The CC a unit of `y_filter_shift` / `m_filter_shift` is. Native-only:
    // the two shifts are the oracle's fields and keep its -1..1, which on a
    // pack of ~55/65 CC is a twentieth of a stop end to end. Default 1, so a
    // request that does not name it renders exactly as the reference does.
    // Live, as the shifts are: it changes the print's light and nothing else.
    {"filter_shift_scale",     "enlarger.filter_shift_scale",          F, PRINT, true, 1.0, 60.0, true},
    // Flash filtration is already in CC. It does not follow the main pack's scale.
    {"preflash_y_filter_shift", "enlarger.preflash_y_filter_shift", F, PRINT, true, -40.0, 40.0, true},
    {"preflash_m_filter_shift", "enlarger.preflash_m_filter_shift", F, PRINT, true, -40.0, 40.0, true},
    // The lens's colour filter (B&W research, 2026-10-07). Native only. SHOOT:
    // it changes the light the negative is made of.
    {"camera_filter",            "camera.filter",                         S, SHOOT, false, 0, 0, false},
    // The stops a recorded highlight is taken to have been clipped by, for the
    // back-reflection halo only (a film with no anti-halation layer). Native
    // only, SHOOT, after `camera_filter`. Every film with a layer ignores it.
    {"halation_headroom_ev",     "film_render.halation.headroom_ev",      F, SHOOT, true, 0.0, 8.0, false},
    // The Decode curve (API-SPEC §17): a table of the scene's tone before the
    // film, on Scene Latitude's stop axis. Native only, SHOOT, after
    // `halation_headroom_ev`. "" = off.
    {"scene_curve",              "camera.scene_curve",                    S, SHOOT, false, 0, 0, false},
    // `scan_hdr` (2026-11-06; API-SPEC §19): a slide's
    // HDR scan, per dye layer (`core/scan_hdr.hpp`). Native-only, after
    // `scene_curve`. The headroom and the stretch move the film's curves, so
    // SHOOT; the output scale is the scan's gain, PRINT. `grain_seed` holds one
    // realisation of the grain across renders (0 = a fresh one each, today's),
    // SHOOT. Every default is a bypass.
    {"scan_hdr_headroom",        "io.scan_hdr_headroom",                  F, SHOOT, true, 0.0, 16.0, false},
    {"scan_hdr_stretch",         "io.scan_hdr_stretch",                   B, SHOOT, false, 0, 0, false},
    {"scan_hdr_output_scale",    "io.scan_hdr_output_scale",              F, PRINT, true, 0.0625, 1.0, false},
    {"grain_seed",               "settings.film_seed",                    I, SHOOT, true, 0.0, 2147483647.0, false},
    // API-SPEC §21 (2026-11-09; in this engine 2026-11-11):
    // leaks in the picture, the MZ-S data line, 120 from 65 mm cine film, the
    // full-width 135 frame's falloff, and the lens (diffusion filter and
    // aberrations). Native-only, SHOOT, not live, after `grain_seed` in
    // one fixed order; every default renders byte for byte as before.
    {"diffusion_filter_active",          "camera.diffusion_filter.active",          B, SHOOT, false, 0, 0, false},
    {"diffusion_filter_family",          "camera.diffusion_filter.filter_family",   S, SHOOT, false, 0, 0, false},
    {"diffusion_filter_strength",        "camera.diffusion_filter.strength",        F, SHOOT, true, 0.0, 2.0, false},
    {"diffusion_filter_spatial_scale",   "camera.diffusion_filter.spatial_scale",   F, SHOOT, true, 0.25, 4.0, false},
    {"diffusion_filter_halo_warmth",     "camera.diffusion_filter.halo_warmth",     F, SHOOT, true, -1.5, 1.5, false},
    {"diffusion_filter_core_intensity",  "camera.diffusion_filter.core_intensity",  F, SHOOT, true, 0.0, 4.0, false},
    {"diffusion_filter_core_size",       "camera.diffusion_filter.core_size",       F, SHOOT, true, 0.25, 4.0, false},
    {"diffusion_filter_halo_intensity",  "camera.diffusion_filter.halo_intensity",  F, SHOOT, true, 0.0, 4.0, false},
    {"diffusion_filter_halo_size",       "camera.diffusion_filter.halo_size",       F, SHOOT, true, 0.25, 4.0, false},
    {"diffusion_filter_bloom_intensity", "camera.diffusion_filter.bloom_intensity", F, SHOOT, true, 0.0, 4.0, false},
    {"diffusion_filter_bloom_size",      "camera.diffusion_filter.bloom_size",      F, SHOOT, true, 0.25, 4.0, false},
    {"lens_aberrations_active",  "camera.lens_aberrations.active",              B, SHOOT, false, 0, 0, false},
    {"lens_field_curvature_um",  "camera.lens_aberrations.field_curvature_um",  F, SHOOT, true, 0.0, 120.0, false},
    {"lens_astigmatism_um",      "camera.lens_aberrations.astigmatism_um",      F, SHOOT, true, -120.0, 120.0, false},
    {"lens_field_exponent",      "camera.lens_aberrations.field_exponent",      F, SHOOT, true, 1.0, 4.0, false},
    {"lens_sharp_radius",        "camera.lens_aberrations.sharp_radius",        F, SHOOT, true, 0.0, 0.8, false},
    {"lens_coma_um",             "camera.lens_aberrations.coma_um",             F, SHOOT, true, -150.0, 150.0, false},
    {"lens_spherical_amount",    "camera.lens_aberrations.spherical_amount",    F, SHOOT, true, 0.0, 0.6, false},
    {"lens_spherical_um",        "camera.lens_aberrations.spherical_um",        F, SHOOT, true, 10.0, 400.0, false},
    {"lens_lateral_ca_r",        "camera.lens_aberrations.lateral_ca_r",        F, SHOOT, true, -3.0, 3.0, false},
    {"lens_lateral_ca_b",        "camera.lens_aberrations.lateral_ca_b",        F, SHOOT, true, -3.0, 3.0, false},
    {"lens_loca_um",             "camera.lens_aberrations.loca_um",             F, SHOOT, true, 0.0, 30.0, false},
    {"lens_loca_sign",           "camera.lens_aberrations.loca_sign",           S, SHOOT, false, 0, 0, false},
    {"lens_loca_highlight_gate", "camera.lens_aberrations.loca_highlight_gate", F, SHOOT, true, 0.0, 1.0, false},
    {"leak_kind",                "film_render.leak.kind",                       S, SHOOT, false, 0, 0, false},
    {"leak_amount",              "film_render.leak.amount",                     F, SHOOT, true, 0.0, 4.0, false},
    {"leak_rate",                "film_render.leak.rate",                       F, SHOOT, true, 0.0, 1.0, false},
    {"leak_front",               "film_render.leak.front",                      F, SHOOT, true, -1.0, 1.0, false},
    {"date_imprint_data_placement", "film_render.date_imprint.data_placement",  S, SHOOT, false, 0, 0, false},
    {"date_imprint_data_leader",    "film_render.date_imprint.data_leader",     S, SHOOT, false, 0, 0, false},
    {"overscan_perforation",     "film_render.overscan.perforation",            S, SHOOT, false, 0, 0, false},
    {"overscan_falloff",         "film_render.overscan.falloff",                F, SHOOT, true, 0.0, 1.5, false},
    // RFC-052 §6.4 (API-SPEC §23): the stamp of the session's scene layers,
    // whose planes and gains `spk_set_scene_layers` hands over. Native-only,
    // SHOOT (a layer is exposure on the negative), not live, after
    // `overscan_falloff`. "" = none: the node is not dispatched.
    {"scene_layers",             "camera.scene_layers",                         S, SHOOT, false, 0, 0, false},
    // API-SPEC §21.8 (2026-11-15): the leak's own seed. Native-only, SHOOT, not
    // live, default 0 (the camera's and the frame's draws, byte for byte as
    // before), after `scene_layers`. An engine that has it also makes
    // `leak_kind = spot` on every format (and, 2026-11-15 to -16, knew `leak_kind = edge`, now `leak_edge`).
    {"leak_seed",                "film_render.leak.seed",                       I, SHOOT, true, 0.0, 2147483647.0, false},
    // API-SPEC §21.9 (2026-11-16): the edge burn's own strength, beside the
    // leak's kind rather than one of them. Native-only, SHOOT, not live,
    // default 0 (none: byte for byte as before), after `leak_seed`. It shares
    // the leak's seed, rate, front share and jitter; `leak_amount` is the kind's.
    {"leak_edge",                "film_render.leak.edge",                       F, SHOOT, true, 0.0, 4.0, false},
    {"negative_hue",             "print_render.negative_hue",             B, PRINT, false, 0, 0, false},
    // The app's *preview resolution*: the `live` tier's long edge, and so the
    // size every interactive edit renders at. PRINT layer, because it is a
    // decision about the canvas rather than about the film -- but it is one of
    // the few print-layer fields that still invalidates a cached negative: the
    // live tier's was made at the old size, and `spk_set_params` drops that
    // tier's state when this changes.
    {"preview_long_edge",        "io.preview_long_edge",                  I, PRINT, true, 800.0, 8192.0, false},};

const SchemaField* find_field(const std::string& name) {
    for (const SchemaField& f : kFields) if (name == f.name) return &f;
    return nullptr;
}

// --- the dotted-path binding -------------------------------------------
// One switch over the 39 declared paths, rather than reflection. It is more
// typing than a field-offset table and it is what makes `parity_schema.py`
// able to prove the two sides agree: a path this does not know is a build
// error here and a test failure there, never a silently ignored slider.

double* float_slot(Params& p, const std::string& path) {
    if (path == "camera.exposure_compensation_ev") return &p.camera.exposure_compensation_ev;
    if (path == "camera.film_format_mm") return &p.camera.film_format_mm;
    if (path == "camera.lens_blur_um") return &p.camera.lens_blur_um;
    if (path == "film_render.halation.halation_amount") return &p.film_render.halation.halation_amount;
    if (path == "film_render.halation.boost_ev") return &p.film_render.halation.boost_ev;
    if (path == "film_render.halation.headroom_ev") return &p.film_render.halation.headroom_ev;
    if (path == "film_render.dir_couplers.amount") return &p.film_render.dir_couplers.amount;
    if (path == "film_render.density_curve_gamma") return &p.film_render.density_curve_gamma;
    if (path == "io.geometry.crop_x") return &p.io.geometry.crop_x;
    if (path == "io.geometry.crop_y") return &p.io.geometry.crop_y;
    if (path == "io.geometry.crop_w") return &p.io.geometry.crop_w;
    if (path == "io.geometry.crop_h") return &p.io.geometry.crop_h;
    if (path == "io.geometry.rotation_deg") return &p.io.geometry.rotation_deg;
    if (path == "enlarger.print_exposure") return &p.enlarger.print_exposure;
    if (path == "enlarger.m_filter_shift") return &p.enlarger.m_filter_shift;
    if (path == "enlarger.y_filter_shift") return &p.enlarger.y_filter_shift;
    if (path == "enlarger.filter_shift_scale") return &p.enlarger.filter_shift_scale;
    if (path == "enlarger.c_filter_neutral") return &p.enlarger.c_filter_neutral;
    if (path == "enlarger.m_filter_neutral") return &p.enlarger.m_filter_neutral;
    if (path == "enlarger.y_filter_neutral") return &p.enlarger.y_filter_neutral;
    if (path == "enlarger.preflash_exposure") return &p.enlarger.preflash_exposure;
    if (path == "enlarger.preflash_y_filter_shift") return &p.enlarger.preflash_y_filter_shift;
    if (path == "enlarger.preflash_m_filter_shift") return &p.enlarger.preflash_m_filter_shift;
    if (path == "scanner.lens_blur") return &p.scanner.lens_blur;
    if (path == "print_render.contrast_mask.highlights") return &p.print_render.contrast_mask.highlights;
    if (path == "print_render.contrast_mask.shadows") return &p.print_render.contrast_mask.shadows;
    if (path == "print_render.contrast_mask.core") return &p.print_render.contrast_mask.core;
    if (path == "print_render.contrast_mask.scale") return &p.print_render.contrast_mask.scale;
    if (path == "camera.scene_latitude.highlight_knee") return &p.camera.scene_latitude.highlight_knee;
    if (path == "camera.scene_latitude.highlight_room") return &p.camera.scene_latitude.highlight_room;
    if (path == "camera.scene_latitude.shadow_knee") return &p.camera.scene_latitude.shadow_knee;
    if (path == "camera.scene_latitude.shadow_room") return &p.camera.scene_latitude.shadow_room;
    if (path == "camera.scene_latitude.rolloff") return &p.camera.scene_latitude.rolloff;
    if (path == "camera.scene_latitude.max_lift") return &p.camera.scene_latitude.max_lift;
    if (path == "camera.scene_latitude.split") return &p.camera.scene_latitude.split;
    if (path == "camera.scene_latitude.b_highlight_knee") return &p.camera.scene_latitude.b_highlight_knee;
    if (path == "camera.scene_latitude.b_highlight_room") return &p.camera.scene_latitude.b_highlight_room;
    if (path == "camera.scene_latitude.b_shadow_knee") return &p.camera.scene_latitude.b_shadow_knee;
    if (path == "camera.scene_latitude.b_shadow_room") return &p.camera.scene_latitude.b_shadow_room;
    if (path == "film_render.halation.scatter_amount") return &p.film_render.halation.scatter_amount;
    if (path == "film_render.grain.softness_um") return &p.film_render.grain.softness_um;
    if (path == "film_render.grain.amount") return &p.film_render.grain.amount;
    if (path == "film_render.overscan.fog") return &p.film_render.overscan.fog;
    if (path == "film_render.overscan.leaks") return &p.film_render.overscan.leaks;
    if (path == "film_render.overscan.f_number") return &p.film_render.overscan.f_number;
    if (path == "film_render.date_imprint.exposure_ev") return &p.film_render.date_imprint.exposure_ev;
    if (path == "film_render.date_imprint.size") return &p.film_render.date_imprint.size;
    if (path == "film_render.date_imprint.inset_x") return &p.film_render.date_imprint.inset_x;
    if (path == "film_render.date_imprint.inset_y") return &p.film_render.date_imprint.inset_y;
    if (path == "print_render.glare.amount") return &p.print_render.glare.amount;
    if (path == "io.scan_hdr_headroom") return &p.io.scan_hdr_headroom;
    if (path == "io.scan_hdr_output_scale") return &p.io.scan_hdr_output_scale;
    // API-SPEC §21
    if (path == "camera.diffusion_filter.strength") return &p.camera.diffusion_filter.strength;
    if (path == "camera.diffusion_filter.spatial_scale") return &p.camera.diffusion_filter.spatial_scale;
    if (path == "camera.diffusion_filter.halo_warmth") return &p.camera.diffusion_filter.halo_warmth;
    if (path == "camera.diffusion_filter.core_intensity") return &p.camera.diffusion_filter.core_intensity;
    if (path == "camera.diffusion_filter.core_size") return &p.camera.diffusion_filter.core_size;
    if (path == "camera.diffusion_filter.halo_intensity") return &p.camera.diffusion_filter.halo_intensity;
    if (path == "camera.diffusion_filter.halo_size") return &p.camera.diffusion_filter.halo_size;
    if (path == "camera.diffusion_filter.bloom_intensity") return &p.camera.diffusion_filter.bloom_intensity;
    if (path == "camera.diffusion_filter.bloom_size") return &p.camera.diffusion_filter.bloom_size;
    if (path == "camera.lens_aberrations.field_curvature_um") return &p.camera.lens_aberrations.field_curvature_um;
    if (path == "camera.lens_aberrations.astigmatism_um") return &p.camera.lens_aberrations.astigmatism_um;
    if (path == "camera.lens_aberrations.field_exponent") return &p.camera.lens_aberrations.field_exponent;
    if (path == "camera.lens_aberrations.sharp_radius") return &p.camera.lens_aberrations.sharp_radius;
    if (path == "camera.lens_aberrations.coma_um") return &p.camera.lens_aberrations.coma_um;
    if (path == "camera.lens_aberrations.spherical_amount") return &p.camera.lens_aberrations.spherical_amount;
    if (path == "camera.lens_aberrations.spherical_um") return &p.camera.lens_aberrations.spherical_um;
    if (path == "camera.lens_aberrations.lateral_ca_r") return &p.camera.lens_aberrations.lateral_ca_r;
    if (path == "camera.lens_aberrations.lateral_ca_b") return &p.camera.lens_aberrations.lateral_ca_b;
    if (path == "camera.lens_aberrations.loca_um") return &p.camera.lens_aberrations.loca_um;
    if (path == "camera.lens_aberrations.loca_highlight_gate") return &p.camera.lens_aberrations.loca_highlight_gate;
    if (path == "film_render.leak.amount") return &p.film_render.leak.amount;
    if (path == "film_render.leak.rate") return &p.film_render.leak.rate;
    if (path == "film_render.leak.front") return &p.film_render.leak.front;
    if (path == "film_render.leak.edge") return &p.film_render.leak.edge;
    if (path == "film_render.overscan.falloff") return &p.film_render.overscan.falloff;
    return nullptr;
}

bool* bool_slot(Params& p, const std::string& path) {
    if (path == "camera.auto_exposure") return &p.camera.auto_exposure;
    if (path == "film_render.halation.active") return &p.film_render.halation.active;
    if (path == "film_render.halation.antihalation_removed")
        return &p.film_render.halation.antihalation_removed;
    if (path == "film_render.grain.active") return &p.film_render.grain.active;
    if (path == "film_render.grain.sublayers_active") return &p.film_render.grain.sublayers_active;
    if (path == "film_render.dir_couplers.active") return &p.film_render.dir_couplers.active;
    if (path == "io.input_cctf_decoding") return &p.io.input_cctf_decoding;
    if (path == "io.geometry.flip_h") return &p.io.geometry.flip_h;
    if (path == "io.geometry.flip_v") return &p.io.geometry.flip_v;
    if (path == "print_render.negative_hue") return &p.print_render.negative_hue;
    if (path == "print_render.glare.active") return &p.print_render.glare.active;
    if (path == "print_render.edr_enabled") return &p.print_render.edr_enabled;
    if (path == "scanner.white_correction") return &p.scanner.white_correction;
    if (path == "scanner.black_correction") return &p.scanner.black_correction;
    if (path == "io.output_cctf_encoding") return &p.io.output_cctf_encoding;
    if (path == "io.scan_film") return &p.io.scan_film;
    if (path == "io.scan_hdr_stretch") return &p.io.scan_hdr_stretch;
    if (path == "io.digital_intermediate") return &p.io.digital_intermediate;
    if (path == "io.digital_intermediate_blue_compensation")
        return &p.io.digital_intermediate_blue_compensation;
    if (path == "settings.striped") return &p.settings.striped;
    if (path == "print_render.contrast_mask.active") return &p.print_render.contrast_mask.active;
    if (path == "camera.scene_latitude.active") return &p.camera.scene_latitude.active;
    if (path == "camera.scene_latitude.b_active") return &p.camera.scene_latitude.b_active;
    if (path == "film_render.overscan.active") return &p.film_render.overscan.active;
    if (path == "film_render.overscan.pair") return &p.film_render.overscan.pair;
    if (path == "film_render.date_imprint.active") return &p.film_render.date_imprint.active;
    if (path == "camera.diffusion_filter.active") return &p.camera.diffusion_filter.active;
    if (path == "camera.lens_aberrations.active") return &p.camera.lens_aberrations.active;
    return nullptr;
}

std::string* str_slot(Params& p, const std::string& path) {
    if (path == "film.info.stock") return &p.film_stock;
    if (path == "print.info.stock") return &p.print_stock;
    if (path == "io.input_color_space") return &p.io.input_color_space;
    if (path == "enlarger.illuminant") return &p.enlarger.illuminant;
    if (path == "io.output_color_space") return &p.io.output_color_space;
    if (path == "camera.auto_exposure_method") return &p.camera.auto_exposure_method;
    if (path == "camera.filter") return &p.camera.filter;
    if (path == "camera.scene_curve") return &p.camera.scene_curve;
    if (path == "camera.scene_layers") return &p.camera.scene_layers;
    if (path == "camera.scene_latitude.norm") return &p.camera.scene_latitude.norm;
    if (path == "print_render.contrast_mask.scheme") return &p.print_render.contrast_mask.scheme;
    if (path == "film_render.overscan.format") return &p.film_render.overscan.format;
    if (path == "film_render.overscan.mode") return &p.film_render.overscan.mode;
    if (path == "film_render.overscan.edge_text") return &p.film_render.overscan.edge_text;
    if (path == "film_render.date_imprint.text") return &p.film_render.date_imprint.text;
    if (path == "film_render.date_imprint.text_b") return &p.film_render.date_imprint.text_b;
    if (path == "film_render.date_imprint.data_text") return &p.film_render.date_imprint.data_text;
    if (path == "film_render.date_imprint.placement") return &p.film_render.date_imprint.placement;
    if (path == "film_render.date_imprint.style") return &p.film_render.date_imprint.style;
    if (path == "film_render.date_imprint.corner") return &p.film_render.date_imprint.corner;
    if (path == "film_render.overscan.gate") return &p.film_render.overscan.gate;
    if (path == "film_render.overscan.holes") return &p.film_render.overscan.holes;
    if (path == "film_render.overscan.carrier") return &p.film_render.overscan.carrier;
    if (path == "camera.diffusion_filter.filter_family") return &p.camera.diffusion_filter.filter_family;
    if (path == "camera.lens_aberrations.loca_sign") return &p.camera.lens_aberrations.loca_sign;
    if (path == "film_render.leak.kind") return &p.film_render.leak.kind;
    if (path == "film_render.date_imprint.data_placement") return &p.film_render.date_imprint.data_placement;
    if (path == "film_render.date_imprint.data_leader") return &p.film_render.date_imprint.data_leader;
    if (path == "film_render.overscan.perforation") return &p.film_render.overscan.perforation;
    return nullptr;
}

int* int_slot(Params& p, const std::string& path) {
    if (path == "io.geometry.quarter_turns") return &p.io.geometry.quarter_turns;
    if (path == "io.preview_long_edge") return &p.io.preview_long_edge;
    if (path == "settings.strip_rows") return &p.settings.strip_rows;
    if (path == "settings.strip_budget_bytes") return &p.settings.strip_budget_bytes;
    if (path == "film_render.overscan.camera_seed") return &p.film_render.overscan.camera_seed;
    if (path == "film_render.overscan.frame_seed") return &p.film_render.overscan.frame_seed;
    if (path == "film_render.overscan.frame_number") return &p.film_render.overscan.frame_number;
    if (path == "settings.film_seed") return &p.settings.film_seed;
    if (path == "film_render.leak.seed") return &p.film_render.leak.seed;
    return nullptr;
}

const char* type_name(FieldType t) {
    switch (t) {
        case FieldType::Float: return "float";
        case FieldType::Bool: return "bool";
        case FieldType::Str: return "str";
        case FieldType::Int: return "int";
    }
    return "?";
}

}  // namespace

bool is_known_exposure_method(const std::string& method) {
    // The three legacy meters are the Python reference's own and their
    // arithmetic does not change (RFC-015 §3); the four intents are §2.3.
    return method == "center_weighted" || method == "average" || method == "median" ||
           method == "balanced" || method == "center" ||
           method == "protect_highlights" || method == "protect_shadows";
}

bool is_known_contrast_mask_scheme(const std::string& scheme) { return scheme == "gaussian"; }

bool is_known_scene_latitude_norm(const std::string& norm) {
    return norm == "power" || norm == "y" || norm == "max";
}

bool parse_scene_curve(const std::string& text, std::vector<float>& table, size_t& n, std::string& error) {
    table.clear();
    n = 0;
    if (text.empty()) return true;
    const char* p = text.c_str();
    while (*p) {
        char* end = nullptr;
        const double v = std::strtod(p, &end);
        if (end == p || !std::isfinite(v) || v < 0.0 || v > 1.0) {
            error = "'scene_curve' must be comma-separated numbers in 0..1";
            table.clear();
            return false;
        }
        table.push_back(float(v));
        p = end;
        if (*p == ',') ++p;
        else if (*p) {
            error = "'scene_curve' must be comma-separated numbers in 0..1";
            table.clear();
            return false;
        }
    }
    if (table.size() % kSceneCurveRows != 0 || table.size() / kSceneCurveRows < 2) {
        error = "'scene_curve' must hold five rows of at least two samples (rgb, luma, r, g, b)";
        table.clear();
        return false;
    }
    n = table.size() / kSceneCurveRows;
    return true;
}

bool is_known_camera_filter(const std::string& name) {
    if (name.empty()) return true;
    for (const CameraFilter& f : kCameraFilters) if (name == f.name) return true;
    return false;
}

const std::vector<SchemaField>& schema_fields() {
    // Never destroyed: read by a render, which may still run while `exit()` tears the statics down (colour.cpp).
    static const auto& v = *new const std::vector<SchemaField>(std::begin(kFields), std::end(kFields));
    return v;
}

Json transport_schema() {
    // A default tree, so the schema's default annotation *is* the engine's
    // default rather than being re-decided here (API-SPEC §4).
    Params defaults;
    Json fields = Json::array();
    for (const SchemaField& f : kFields) {
        Json entry = Json::object();
        entry.set("name", Json(std::string(f.name)));
        entry.set("path", Json(std::string(f.path)));
        entry.set("type", Json(std::string(type_name(f.type))));
        entry.set("layer", Json(std::string(f.layer == Layer::Shoot ? "shoot" : "print")));
        switch (f.type) {
            case FieldType::Float: entry.set("default", Json(*float_slot(defaults, f.path))); break;
            case FieldType::Bool: entry.set("default", Json(*bool_slot(defaults, f.path))); break;
            case FieldType::Str: entry.set("default", Json(*str_slot(defaults, f.path))); break;
            case FieldType::Int: entry.set("default", Json(double(*int_slot(defaults, f.path)))); break;
        }
        entry.set("live", Json(is_live(f.name)));
        if (f.has_range) {
            Json r = Json::array();
            r.push(Json(f.lo));
            r.push(Json(f.hi));
            entry.set("range", std::move(r));
        }
        fields.push(std::move(entry));
    }
    Json out = Json::object();
    out.set("schema_version", Json(double(1)));
    out.set("fields", std::move(fields));
    return out;
}

bool validate_delta(const Json& delta, std::string& error, std::string& param) {
    if (!delta.is_object()) { error = "params_delta must be an object"; param.clear(); return false; }
    for (const auto& kv : delta.fields()) {
        const SchemaField* f = find_field(kv.first);
        if (!f) { error = "unknown parameter '" + kv.first + "'"; param = kv.first; return false; }
        const Json& v = kv.second;
        // A JSON bool is not a number, and the reference rejects it explicitly
        // for a float field rather than letting `true` become 1.0.
        const bool wrong =
            (f->type == FieldType::Float && !v.is_number()) ||
            (f->type == FieldType::Int && !v.is_number()) ||
            (f->type == FieldType::Bool && !v.is_bool()) ||
            (f->type == FieldType::Str && !v.is_string());
        if (wrong) {
            error = "'" + kv.first + "' expects " + type_name(f->type);
            param = kv.first;
            return false;
        }
        // A closed set of names is not a range, so `has_range` cannot express
        // it; this, `contrast_mask_scheme` and `scene_latitude_norm` are the enumerated strings.
        if (kv.first == "camera_filter" && !is_known_camera_filter(v.as_string())) {
            error = "'camera_filter' = '" + v.as_string() +
                    "' is not a camera filter ('' for none, w8, w11, w12, w15, w21, w25, w47, w58)";
            param = kv.first;
            return false;
        }
        if (kv.first == "auto_exposure_method" && !is_known_exposure_method(v.as_string())) {
            error = "'auto_exposure_method' = '" + v.as_string() +
                    "' is not an exposure method (balanced, center, protect_highlights, "
                    "protect_shadows, center_weighted, average, median)";
            param = kv.first;
            return false;
        }
        if (kv.first == "contrast_mask_scheme" && !is_known_contrast_mask_scheme(v.as_string())) {
            error = "'contrast_mask_scheme' = '" + v.as_string() + "' is not a scheme (gaussian)";
            param = kv.first;
            return false;
        }
        if (kv.first == "scene_curve") {
            std::vector<float> table;
            size_t n = 0;
            if (!parse_scene_curve(v.as_string(), table, n, error)) { param = kv.first; return false; }
        }
        // API-SPEC §21: the new enumerated strings (2026-11-09).
        {
            struct Enum { const char* field; const char* names; std::initializer_list<const char*> ok; };
            static const Enum kEnums[] = {
                {"diffusion_filter_family", "black_pro_mist, pro_mist, glimmerglass, cinebloom",
                 {"black_pro_mist", "pro_mist", "glimmerglass", "cinebloom"}},
                {"lens_loca_sign", "purple, green", {"purple", "green"}},
                {"leak_kind", "off, auto, band, wash, spot", {"off", "auto", "band", "wash", "spot"}},
                {"date_imprint_data_placement", "gap, perfs", {"gap", "perfs"}},
                {"overscan_perforation", "none, ks65", {"none", "ks65"}},
            };
            for (const Enum& en : kEnums) {
                if (kv.first != en.field) continue;
                bool ok = false;
                for (const char* name : en.ok) ok = ok || v.as_string() == name;
                if (!ok) {
                    error = "'" + kv.first + "' = '" + v.as_string() + "' is not one of (" + en.names + ")";
                    param = kv.first;
                    return false;
                }
            }
        }
        if (kv.first == "scene_latitude_norm" && !is_known_scene_latitude_norm(v.as_string())) {
            error = "'scene_latitude_norm' = '" + v.as_string() +
                    "' is not a norm (power, y, max)";
            param = kv.first;
            return false;
        }
        if (f->has_range) {
            const double d = v.as_double();
            if (!(d >= f->lo && d <= f->hi)) {
                error = "'" + kv.first + "'=" + std::to_string(d) + " is outside [" +
                        std::to_string(f->lo) + ", " + std::to_string(f->hi) + "]";
                param = kv.first;
                return false;
            }
        }
    }
    return true;
}

bool delta_needs_rebuild(const Json& delta) {
    for (const auto& kv : delta.fields()) if (!is_live(kv.first.c_str())) return true;
    return false;
}

bool delta_touches_shoot(const Json& delta) {
    for (const auto& kv : delta.fields()) {
        const SchemaField* f = find_field(kv.first);
        if (f && f->layer == Layer::Shoot) return true;
    }
    return false;
}

void apply_delta(Params& params, const Json& delta) {
    for (const auto& kv : delta.fields()) {
        const SchemaField* f = find_field(kv.first);
        if (!f) continue;
        if (kv.first == "film_stock" || kv.first == "print_stock") continue;  // the caller loads profiles
        switch (f->type) {
            case FieldType::Float: if (double* s = float_slot(params, f->path)) *s = kv.second.as_double(); break;
            case FieldType::Bool: if (bool* s = bool_slot(params, f->path)) *s = kv.second.as_bool(); break;
            case FieldType::Str: if (std::string* s = str_slot(params, f->path)) *s = kv.second.as_string(); break;
            case FieldType::Int: if (int* s = int_slot(params, f->path)) *s = kv.second.as_int(); break;
        }
    }
}

Json read_params(const Params& params) {
    Params& p = const_cast<Params&>(params);   // the slot lookups are read-only here
    Json out = Json::object();
    for (const SchemaField& f : kFields) {
        switch (f.type) {
            case FieldType::Float: out.set(f.name, Json(*float_slot(p, f.path))); break;
            case FieldType::Bool: out.set(f.name, Json(*bool_slot(p, f.path))); break;
            case FieldType::Str: out.set(f.name, Json(*str_slot(p, f.path))); break;
            case FieldType::Int: out.set(f.name, Json(double(*int_slot(p, f.path)))); break;
        }
    }
    return out;
}

// --- digest ------------------------------------------------------------

namespace {

void set3(double dst[3], double a, double b, double c) { dst[0] = a; dst[1] = b; dst[2] = c; }
void set2(double dst[2], double a, double b) { dst[0] = a; dst[1] = b; }

}  // namespace

// `params_builder._HALATION_PRESETS`, keyed by (use, antihalation). sigma_h is
// set by the base material and halation_strength by the antihalation layer;
// the user-facing amounts stay at 1.0 on top.
//
// Not in the anonymous namespace: `spk_set_params` applies a delta without a
// fresh digest, so a session that flips `antihalation_removed` has to run this
// again. That is also why it starts from the struct's own defaults -- an
// unknown tag "leaves the defaults", and on a second call the defaults would
// otherwise be whatever the first call wrote.
void apply_halation_preset(Params& p) {
    if (p.film.info.support != "film") return;
    const HalationParams defaults;
    for (int c = 0; c < 3; ++c) {
        p.film_render.halation.halation_strength[c] = defaults.halation_strength[c];
        p.film_render.halation.halation_first_sigma_um[c] = defaults.halation_first_sigma_um[c];
    }
    p.film_render.halation.back_reflection = false;
    const std::string& use = p.film.info.use;
    const std::string ah = p.film_render.halation.antihalation_removed ? std::string("no")
                                                                       : p.film.info.antihalation;
    // 2.0 (the owner's decision, 2026-10-23, after 1.3.4 kept it CineStill's
    // own): a film with no layer is a film with no layer. A profile tagged `no`
    // (CineStill 800T) and any film whose layer is switched off
    // (`antihalation_removed`) take the same back-reflection optics and the
    // same headroom. The base geometry (120 um acetate) and the per-layer
    // strengths are CineStill's -- the one stock they were measured on; a film
    // whose own stack differs would want its own (GPT Astra's study, section 5).
    // 1.3.x keeps the Gaussian `no` preset for the switch (release-1.3.4).
    const double sigma = use == "cine" ? 50.0 : 65.0;
    double s0, s1, s2;
    if (ah == "strong") { s0 = 0.015; s1 = 0.005; s2 = 0.0; }
    else if (ah == "weak") { s0 = 0.08; s1 = 0.02; s2 = 0.0; }
    else if (ah == "no") { s0 = kBackReflectionStrength[0]; s1 = kBackReflectionStrength[1]; s2 = kBackReflectionStrength[2]; }
    else return;   // an unknown tag leaves the defaults, as the dict lookup does
    if (use != "still" && use != "cine") return;
    set3(p.film_render.halation.halation_first_sigma_um, sigma, sigma, sigma);
    set3(p.film_render.halation.halation_strength, s0, s1, s2);
    // No layer at all: the rear face of the base is a mirror, and the halo is
    // its geometry (`HalationParams::back_reflection`), not a Gaussian guess.
    p.film_render.halation.back_reflection = ah == "no";
}

namespace {

void apply_film_specifics(Params& p) {
    DirCouplersParams& dc = p.film_render.dir_couplers;
    if (p.film.info.is_positive()) {
        set3(dc.gamma_samelayer_rgb, 0.12, 0.08, 0.06);
        set2(dc.gamma_interlayer_r_to_gb, 0.12, 0.06);
        set2(dc.gamma_interlayer_g_to_rb, 0.08, 0.06);
        set2(dc.gamma_interlayer_b_to_rg, 0.06, 0.06);
    } else {
        set3(dc.gamma_samelayer_rgb, 0.336, 0.319, 0.273);
        set2(dc.gamma_interlayer_r_to_gb, 0.353, 0.302);
        set2(dc.gamma_interlayer_g_to_rb, 0.154, 0.353);
        set2(dc.gamma_interlayer_b_to_rg, 0.168, 0.226);
    }
    apply_halation_preset(p);
    if (p.film.info.stock == "fujifilm_velvia_100") {
        set3(dc.gamma_samelayer_rgb, 0.108, 0.072, 0.054);
        set2(dc.gamma_interlayer_r_to_gb, 0.108, 0.054);
        set2(dc.gamma_interlayer_g_to_rb, 0.072, 0.054);
        set2(dc.gamma_interlayer_b_to_rg, 0.054, 0.054);
    } else if (p.film.info.stock == "fujifilm_provia_100f") {
        set3(dc.gamma_samelayer_rgb, 0.156, 0.104, 0.078);
        set2(dc.gamma_interlayer_r_to_gb, 0.156, 0.078);
        set2(dc.gamma_interlayer_g_to_rb, 0.104, 0.078);
        set2(dc.gamma_interlayer_b_to_rg, 0.078, 0.078);
    }
}

}  // namespace

bool digest(Params& p, const Json& neutral_filters, std::string& error) {
    (void)error;
    // `apply_database_neutral_print_filters`: print stock -> illuminant ->
    // film stock -> (c, m, y). A missing entry leaves the defaults, which is
    // what the reference does after printing a warning.
    if (p.settings.neutral_print_filters_from_database) {
        const Json& by_film = neutral_filters.at(p.print.info.stock).at(p.enlarger.illuminant);
        // An alias film (`load_profile`) prints with its base's pack: it is the
        // base's emulsion, and the pack belongs to the dyes.
        const Json& own = by_film.at(p.film.info.stock);
        const Json& row = own.is_array() || p.film.info.base_stock.empty()
                              ? own : by_film.at(p.film.info.base_stock);
        if (row.is_array() && row.items().size() == 3) {
            p.enlarger.c_filter_neutral = row.items()[0].as_double();
            p.enlarger.m_filter_neutral = row.items()[1].as_double();
            p.enlarger.y_filter_neutral = row.items()[2].as_double();
        }
    }

    if (p.settings.preview_mode) {
        p.enlarger.lens_blur = 0.0;
        p.film_render.dir_couplers.diffusion_size_um = 0.0;
        p.film_render.grain.active = false;
        p.film_render.grain.particle_area_um2 = 0.0;
        p.film_render.grain.blur = 0.0;
        p.print_render.glare.blur = 0.0;
        p.camera.lens_blur_um = 0.0;
        p.scanner.lens_blur = 0.0;
        set2(p.scanner.unsharp_mask, 0.0, 0.0);
    }

    apply_film_specifics(p);

    if (p.debug.lut_mode) {
        p.debug.deactivate_spatial_effects = true;
        p.debug.deactivate_stochastic_effects = true;
        p.camera.auto_exposure = false;
        p.camera.exposure_compensation_ev = 0.0;
        p.enlarger.print_exposure_compensation = false;
        p.enlarger.print_exposure = 1.0;
        p.film_render.halation.boost_ev = 0.0;
        p.scanner.white_correction = false;
        p.scanner.black_correction = false;
        set2(p.scanner.unsharp_mask, 0.0, 0.0);
    }

    if (p.debug.deactivate_spatial_effects) {
        p.film_render.halation.active = false;
        set3(p.film_render.halation.scatter_core_um, 0.0, 0.0, 0.0);
        set3(p.film_render.halation.scatter_tail_um, 0.0, 0.0, 0.0);
        set3(p.film_render.halation.halation_first_sigma_um, 0.0, 0.0, 0.0);
        p.film_render.dir_couplers.diffusion_size_um = 0.0;
        p.film_render.grain.blur = 0.0;
        p.film_render.grain.blur_dye_clouds_um = 0.0;
        // Only the blur half of micro_structure is spatial; [1] is the field's
        // sigma in nm and is not this flag's to touch.
        p.film_render.grain.micro_structure[0] = 0.0;
        p.print_render.glare.blur = 0.0;
        p.camera.lens_blur_um = 0.0;
        p.enlarger.lens_blur = 0.0;
        p.enlarger.diffusion_filter.active = false;
        p.camera.diffusion_filter.active = false;
        p.camera.lens_aberrations.active = false;
        p.scanner.lens_blur = 0.0;
        set2(p.scanner.unsharp_mask, 0.0, 0.0);
    }

    if (p.debug.deactivate_stochastic_effects) {
        p.film_render.grain.active = false;
        p.print_render.glare.active = false;
    }
    return true;
}

bool init_params(const std::string& resources_dir, const std::string& film_stock,
                 const std::string& print_stock, const Json& neutral_filters,
                 Params& out, std::string& error) {
    if (!load_profile(resources_dir, film_stock, out.film, error)) return false;
    if (!load_profile(resources_dir, print_stock, out.print, error)) return false;
    // RFC-028: the DI's printing density is the film's own paper's. A film
    // with none named (the positives, which the DI ignores) falls back to the
    // session's paper so the profile is always loadable.
    const std::string di_paper = out.film.info.target_print.empty() ? print_stock
                                                                     : out.film.info.target_print;
    if (!load_profile(resources_dir, di_paper, out.di_paper, error)) return false;
    out.film_stock = out.film.info.stock.empty() ? film_stock : out.film.info.stock;
    out.print_stock = out.print.info.stock.empty() ? print_stock : out.print.info.stock;
    return digest(out, neutral_filters, error);
}

}  // namespace spk
