"""Diff the C++ transport schema and digested params against the Python service.

RFC-014 keeps the wire unchanged (contract §2), and "unchanged" has to mean
something checkable. This compares, field for field:

  * `params_schema` -- name, path, type, layer, default, live flag, range.
    A row added on one side and not the other is a failure here unless it is a
    named native-product extension with its complete contract pinned below.
  * `read_params` for six stock pairs, which is what every reply carries.
  * the *digested internals* -- the stock-specific DIR-coupler gammas, the
    halation preset, the neutral filter pack from the database, and the
    nanmin/nanmax of each profile's density curves. None of these cross the
    wire, and all of them decide the picture, so the wire cannot show them
    wrong.

Usage: engine/tests/parity_schema.py [--binary path]
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

import numpy as np

from spk_test_paths import add_resource_argument, default_binary, resolve_resources

ENGINE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ENGINE.parent / "src"))

STOCK_PAIRS = [
    ("kodak_portra_400", "kodak_portra_endura"),
    ("kodak_gold_200", "kodak_endura_premier"),
    ("fujifilm_velvia_100", "kodak_portra_endura"),
    ("fujifilm_provia_100f", "kodak_portra_endura"),
    ("kodak_ektachrome_100", "kodak_ektacolor_edge"),
    ("kodak_portra_800", "kodak_portra_endura"),
]


# Divergences from the Python oracle that are **deliberate**, each with the
# reason it is not a break. The shape is `parity_render.py`'s (`lens_blur_um`,
# which the C++ engine implements and the reference prunes) and `AGENTS.md`
# trap 22's: a known difference is written down, named, and checked in both
# directions — a divergence that stops diverging is a failure too, so the list
# cannot go stale.
KNOWN = {
    ("film_format_mm", "range"): (
        [3.0, 300.0],
        "API-SPEC §20 (2026-11-11): the Mac offers 8×10 sheet film, whose image is 245 mm "
        "long, and 8mm, whose gate makes a square picture 3.68 mm; the oracle's 4–200 holds "
        "neither. Only the bounds a request is checked against moved: the field, its path, "
        "layer and meaning (the frame's long edge, which sets the pixel pitch) are the oracle's.",
    ),
    ("output_color_space", "default"): (
        "ProPhoto RGB",
        "RFC-018 §5.1: the declared output default is the *working space*, so that "
        "`core/params.hpp` and `spk_open` stop disagreeing (§4.2 named that "
        "disagreement as a defect — the header said sRGB while the behaviour was "
        "Display P3). The Python oracle still declares sRGB because it is the old "
        "product's schema and nothing regenerates it; what this harness exists to "
        "catch — a rename, a moved path, a changed layer or order — is unchanged. "
        "The wire is still transport 1 / schema 1 and no client reads this default.",
    ),
}

# Product-native fields added after the Python reference was frozen. Keep the
# exception exact: the test still fails on a rename, reordered row, changed
# path/type/layer/default/live/range, or if the Python oracle later gains it.
NATIVE_ONLY = {
    "extended_dynamic_range": {
        "path": "print_render.edr_enabled", "type": "bool", "layer": "print",
        "default": False, "live": False, "range": None,
    },
    # RFC-020 §4's striped execution. Three, not one, and the split is the
    # point: `striped` is the switch, `strip_rows` the height (`0` = the
    # engine's policy decides, per §7), and the budget is accepted and varied
    # by nothing yet. All three are `live` because switching modes cannot move
    # a pixel -- if one of them ever needed a rebuild, that is a schema lie and
    # this table is where it should be visible.
    "striped": {
        "path": "settings.striped", "type": "bool", "layer": "print",
        "default": False, "live": True, "range": None,
    },
    "strip_rows": {
        "path": "settings.strip_rows", "type": "int", "layer": "print",
        "default": 0, "live": True, "range": [0, 16384],
    },
    "strip_budget_bytes": {
        "path": "settings.strip_budget_bytes", "type": "int", "layer": "print",
        "default": 0, "live": True, "range": [0, 8e9],
    },
    # RFC-024's virtual contrast mask: print layer (a mask edit reprints the
    # cached negative), not live (the analysis is prepared per run, and a
    # rebuild is the honest default). `active = false` is the exact bypass.
    "contrast_mask_active": {
        "path": "print_render.contrast_mask.active", "type": "bool", "layer": "print",
        "default": False, "live": False, "range": None,
    },
    "contrast_mask_highlights": {
        "path": "print_render.contrast_mask.highlights", "type": "float", "layer": "print",
        "default": 0.0, "live": False, "range": [0.0, 3.0],
    },
    "contrast_mask_shadows": {
        "path": "print_render.contrast_mask.shadows", "type": "float", "layer": "print",
        "default": 0.0, "live": False, "range": [0.0, 3.0],
    },
    "contrast_mask_core": {
        "path": "print_render.contrast_mask.core", "type": "float", "layer": "print",
        "default": 1.0, "live": False, "range": [0.0, 3.0],
    },
    "contrast_mask_scale": {
        "path": "print_render.contrast_mask.scale", "type": "float", "layer": "print",
        "default": 0.03, "live": False, "range": [0.002, 0.12],
    },
    "contrast_mask_scheme": {
        "path": "print_render.contrast_mask.scheme", "type": "str", "layer": "print",
        "default": "gaussian", "live": False, "range": None,
    },
    # RFC-023 Scene Latitude: the resolved curve, SHOOT layer (it sits before the film).
    "scene_latitude_active": {
        "path": "camera.scene_latitude.active", "type": "bool", "layer": "shoot",
        "default": False, "live": False, "range": None,
    },
    "scene_latitude_norm": {
        "path": "camera.scene_latitude.norm", "type": "str", "layer": "shoot",
        "default": 'power', "live": False, "range": None,
    },
    "scene_latitude_highlight_knee": {
        "path": "camera.scene_latitude.highlight_knee", "type": "float", "layer": "shoot",
        "default": 2.0, "live": False, "range": [-24.0, 24.0],
    },
    "scene_latitude_highlight_room": {
        "path": "camera.scene_latitude.highlight_room", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [0.0, 24.0],
    },
    "scene_latitude_shadow_knee": {
        "path": "camera.scene_latitude.shadow_knee", "type": "float", "layer": "shoot",
        "default": -2.0, "live": False, "range": [-24.0, 24.0],
    },
    "scene_latitude_shadow_room": {
        "path": "camera.scene_latitude.shadow_room", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [0.0, 24.0],
    },
    "scene_latitude_rolloff": {
        "path": "camera.scene_latitude.rolloff", "type": "float", "layer": "shoot",
        "default": 2.0, "live": False, "range": [1.0, 4.0],
    },
    "scene_latitude_max_lift": {
        "path": "camera.scene_latitude.max_lift", "type": "float", "layer": "shoot",
        "default": 4.0, "live": False, "range": [0.25, 12.0],
    },
    # RFC-025's decoupled effect strengths. 1.0 is the model's own strength and
    # the bypass of the new arithmetic, so a frame that never sends them is
    # unchanged.
    "halation_scatter_amount": {
        "path": "film_render.halation.scatter_amount", "type": "float", "layer": "shoot",
        "default": 1.0, "live": False, "range": [0.0, 1.0],
    },
    "grain_softness_um": {
        "path": "film_render.grain.softness_um", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [0.0, 16.0],
    },
    "grain_amount": {
        "path": "film_render.grain.amount", "type": "float", "layer": "shoot",
        "default": 1.0, "live": False, "range": [0.0, 2.0],
    },
    # RFC-034: 30 rather than 4. The paper's own glare is 0.03 percent of the
    # illuminant; nothing at or below 4x it is visible, and the reference's own
    # glare sweep stops at 0.4 percent (13x). See `params.cpp`'s row.
    "glare_amount": {
        "path": "print_render.glare.amount", "type": "float", "layer": "print",
        "default": 1.0, "live": False, "range": [0.0, 30.0],
    },
    # RFC-028's Digital Intermediate: replaces the paper, so print layer; the
    # blue-sector compensation is off by default (the user's decision).
    "digital_intermediate": {
        "path": "io.digital_intermediate", "type": "bool", "layer": "print",
        "default": False, "live": False, "range": None,
    },
    "digital_intermediate_blue_compensation": {
        "path": "io.digital_intermediate_blue_compensation", "type": "bool", "layer": "print",
        "default": False, "live": False, "range": None,
    },
    # RFC-032's overscan and RFC-031's date back (API-SPEC §13).
    # Shoot layer and not live: every mark is exposure
    # on the negative. `overscan_active = false` dispatches nothing.
    "overscan_active": {
        "path": "film_render.overscan.active", "type": "bool", "layer": "shoot",
        "default": False, "live": False, "range": None,
    },
    "overscan_format": {
        "path": "film_render.overscan.format", "type": "str", "layer": "shoot",
        "default": '135', "live": False, "range": None,
    },
    "overscan_mode": {
        "path": "film_render.overscan.mode", "type": "str", "layer": "shoot",
        "default": 'strip', "live": False, "range": None,
    },
    "overscan_camera_seed": {
        "path": "film_render.overscan.camera_seed", "type": "int", "layer": "shoot",
        "default": 1, "live": False, "range": [0, 2147483647],
    },
    "overscan_frame_seed": {
        "path": "film_render.overscan.frame_seed", "type": "int", "layer": "shoot",
        "default": 1, "live": False, "range": [0, 2147483647],
    },
    "overscan_fog": {
        "path": "film_render.overscan.fog", "type": "float", "layer": "shoot",
        "default": 1.0, "live": False, "range": [0.0, 4.0],
    },
    "overscan_leaks": {
        "path": "film_render.overscan.leaks", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [0.0, 4.0],
    },
    "overscan_edge_text": {
        "path": "film_render.overscan.edge_text", "type": "str", "layer": "shoot",
        "default": '', "live": False, "range": None,
    },
    "overscan_f_number": {
        "path": "film_render.overscan.f_number", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [0.0, 64.0],
    },
    "overscan_gate": {
        "path": "film_render.overscan.gate", "type": "str", "layer": "shoot",
        "default": 'auto', "live": False, "range": None,
    },
    "overscan_holes": {
        "path": "film_render.overscan.holes", "type": "str", "layer": "shoot",
        "default": 'white', "live": False, "range": None,
    },
    "date_imprint_active": {
        "path": "film_render.date_imprint.active", "type": "bool", "layer": "shoot",
        "default": False, "live": False, "range": None,
    },
    "date_imprint_text": {
        "path": "film_render.date_imprint.text", "type": "str", "layer": "shoot",
        "default": '', "live": False, "range": None,
    },
    "date_imprint_placement": {
        "path": "film_render.date_imprint.placement", "type": "str", "layer": "shoot",
        "default": 'frame', "live": False, "range": None,
    },
    "date_imprint_ev": {
        "path": "film_render.date_imprint.exposure_ev", "type": "float", "layer": "shoot",
        # 5.5 since 2026-11-11 (was 3.5): the camera imprint's LED glow (API-SPEC §21.2).
        "default": 5.5, "live": False, "range": [-2.0, 8.0],
    },
    "date_imprint_style": {
        "path": "film_render.date_imprint.style", "type": "str", "layer": "shoot",
        "default": 'lcd', "live": False, "range": None,
    },
    "date_imprint_size": {
        "path": "film_render.date_imprint.size", "type": "float", "layer": "shoot",
        "default": 1.0, "live": False, "range": [0.4, 3.0],
    },
    "date_imprint_corner": {
        "path": "film_render.date_imprint.corner", "type": "str", "layer": "shoot",
        "default": 'br', "live": False, "range": None,
    },
    "date_imprint_inset_x": {
        "path": "film_render.date_imprint.inset_x", "type": "float", "layer": "shoot",
        "default": 3.0, "live": False, "range": [0.0, 30.0],
    },
    "date_imprint_inset_y": {
        "path": "film_render.date_imprint.inset_y", "type": "float", "layer": "shoot",
        "default": 2.4, "live": False, "range": [0.0, 30.0],
    },
    # The film without its anti-halation layer: the profile's tag read as
    # `no`. The reference has the preset but no way to ask for it by switch.
    "antihalation_removed": {
        "path": "film_render.halation.antihalation_removed", "type": "bool", "layer": "shoot",
        "default": False, "live": False, "range": None,
    },
    # The frame number the edge print carries; 0 = the frame seed's draw.
    "overscan_frame_number": {
        "path": "film_render.overscan.frame_number", "type": "int", "layer": "shoot",
        "default": 0, "live": False, "range": [0, 99],
    },
    # What a strip scan shows past the film's long edges: none | black | open.
    "overscan_carrier": {
        "path": "film_render.overscan.carrier", "type": "str", "layer": "shoot",
        "default": "none", "live": False, "range": None,
    },
    # A half-frame pair on one strip, and its second frame's date.
    "overscan_pair": {
        "path": "film_render.overscan.pair", "type": "bool", "layer": "shoot",
        "default": False, "live": False, "range": None,
    },
    "date_imprint_text_b": {
        "path": "film_render.date_imprint.text_b", "type": "str", "layer": "shoot",
        "default": '', "live": False, "range": None,
    },
    # The shooting data, printed beside the frame as well as the date.
    "date_imprint_data_text": {
        "path": "film_render.date_imprint.data_text", "type": "str", "layer": "shoot",
        "default": '', "live": False, "range": None,
    },
    # A pair's second frame's Scene Placement.
    "scene_latitude_split": {
        "path": "camera.scene_latitude.split", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [0.0, 1.0],
    },
    "scene_latitude_b_active": {
        "path": "camera.scene_latitude.b_active", "type": "bool", "layer": "shoot",
        "default": False, "live": False, "range": None,
    },
    "scene_latitude_b_highlight_knee": {
        "path": "camera.scene_latitude.b_highlight_knee", "type": "float", "layer": "shoot",
        "default": 2.0, "live": False, "range": [-24.0, 24.0],
    },
    "scene_latitude_b_highlight_room": {
        "path": "camera.scene_latitude.b_highlight_room", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [0.0, 24.0],
    },
    "scene_latitude_b_shadow_knee": {
        "path": "camera.scene_latitude.b_shadow_knee", "type": "float", "layer": "shoot",
        "default": -2.0, "live": False, "range": [-24.0, 24.0],
    },
    "scene_latitude_b_shadow_room": {
        "path": "camera.scene_latitude.b_shadow_room", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [0.0, 24.0],
    },
    # The CC a unit of the two filter shifts is. The shifts are the oracle's
    # and keep its -1..1 (a twentieth of a stop end to end on a ~55/65 pack);
    # the host's control sets what its ends mean. 1 is the reference.
    "filter_shift_scale": {
        "path": "enlarger.filter_shift_scale", "type": "float", "layer": "print",
        "default": 1.0, "live": True, "range": [1.0, 60.0],
    },
    # Direct CC offsets on the preflash pack, independent of the main filter scale.
    "preflash_y_filter_shift": {
        "path": "enlarger.preflash_y_filter_shift", "type": "float", "layer": "print",
        "default": 0.0, "live": True, "range": [-40.0, 40.0],
    },
    "preflash_m_filter_shift": {
        "path": "enlarger.preflash_m_filter_shift", "type": "float", "layer": "print",
        "default": 0.0, "live": True, "range": [-40.0, 40.0],
    },
    # The lens's colour filter, by name ("" = none). The reference has no such
    # stage; `camera_filters.hpp` holds the table.
    "camera_filter": {
        "path": "camera.filter", "type": "str", "layer": "shoot",
        "default": "", "live": False, "range": None,
    },
    # The stops a clipped highlight is given back for the back-reflection halo
    # (a film with no anti-halation layer). The reference's "no" preset is
    # Gaussian bounces and has no such model.
    "halation_headroom_ev": {
        "path": "film_render.halation.headroom_ev", "type": "float", "layer": "shoot",
        "default": 4.0, "live": False, "range": [0.0, 8.0],
    },
    # The Decode curve: a five-row table on Scene Latitude's stop axis (API-SPEC §17).
    # The reference has no such stage.
    "scene_curve": {
        "path": "camera.scene_curve", "type": "str", "layer": "shoot",
        "default": '', "live": False, "range": None,
    },
    # A slide's HDR scan per dye layer (API-SPEC §19, 2026-11-06). The
    # reference has no such scan. Every default is a bypass: today's scan to the bit.
    "scan_hdr_headroom": {
        "path": "io.scan_hdr_headroom", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [0.0, 16.0],
    },
    "scan_hdr_stretch": {
        "path": "io.scan_hdr_stretch", "type": "bool", "layer": "shoot",
        "default": False, "live": False, "range": None,
    },
    "scan_hdr_output_scale": {
        "path": "io.scan_hdr_output_scale", "type": "float", "layer": "print",
        "default": 1.0, "live": False, "range": [0.0625, 1.0],
    },
    # One grain realisation across renders (0 = a fresh one each, the reference's behaviour).
    "grain_seed": {
        "path": "settings.film_seed", "type": "int", "layer": "shoot",
        "default": 0, "live": False, "range": [0, 2147483647],
    },
    # API-SPEC §21: leaks, the MZ-S line, ks65, 135_sprocket's
    # falloff, the camera's diffusion filter and the lens aberrations. The
    # reference has the diffusion filter's struct but never put it on a wire.
    "diffusion_filter_active": {
        "path": "camera.diffusion_filter.active", "type": "bool", "layer": "shoot",
        "default": False, "live": False, "range": None,
    },
    "diffusion_filter_family": {
        "path": "camera.diffusion_filter.filter_family", "type": "str", "layer": "shoot",
        "default": 'black_pro_mist', "live": False, "range": None,
    },
    "diffusion_filter_strength": {
        "path": "camera.diffusion_filter.strength", "type": "float", "layer": "shoot",
        "default": 0.5, "live": False, "range": [0.0, 2.0],
    },
    "diffusion_filter_spatial_scale": {
        "path": "camera.diffusion_filter.spatial_scale", "type": "float", "layer": "shoot",
        "default": 1.0, "live": False, "range": [0.25, 4.0],
    },
    "diffusion_filter_halo_warmth": {
        "path": "camera.diffusion_filter.halo_warmth", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [-1.5, 1.5],
    },
    "diffusion_filter_core_intensity": {
        "path": "camera.diffusion_filter.core_intensity", "type": "float", "layer": "shoot",
        "default": 1.0, "live": False, "range": [0.0, 4.0],
    },
    "diffusion_filter_core_size": {
        "path": "camera.diffusion_filter.core_size", "type": "float", "layer": "shoot",
        "default": 1.0, "live": False, "range": [0.25, 4.0],
    },
    "diffusion_filter_halo_intensity": {
        "path": "camera.diffusion_filter.halo_intensity", "type": "float", "layer": "shoot",
        "default": 1.0, "live": False, "range": [0.0, 4.0],
    },
    "diffusion_filter_halo_size": {
        "path": "camera.diffusion_filter.halo_size", "type": "float", "layer": "shoot",
        "default": 1.0, "live": False, "range": [0.25, 4.0],
    },
    "diffusion_filter_bloom_intensity": {
        "path": "camera.diffusion_filter.bloom_intensity", "type": "float", "layer": "shoot",
        "default": 1.0, "live": False, "range": [0.0, 4.0],
    },
    "diffusion_filter_bloom_size": {
        "path": "camera.diffusion_filter.bloom_size", "type": "float", "layer": "shoot",
        "default": 1.0, "live": False, "range": [0.25, 4.0],
    },
    "lens_aberrations_active": {
        "path": "camera.lens_aberrations.active", "type": "bool", "layer": "shoot",
        "default": False, "live": False, "range": None,
    },
    "lens_field_curvature_um": {
        "path": "camera.lens_aberrations.field_curvature_um", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [0.0, 120.0],
    },
    "lens_astigmatism_um": {
        "path": "camera.lens_aberrations.astigmatism_um", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [-120.0, 120.0],
    },
    "lens_field_exponent": {
        "path": "camera.lens_aberrations.field_exponent", "type": "float", "layer": "shoot",
        "default": 2.0, "live": False, "range": [1.0, 4.0],
    },
    "lens_sharp_radius": {
        "path": "camera.lens_aberrations.sharp_radius", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [0.0, 0.8],
    },
    "lens_coma_um": {
        "path": "camera.lens_aberrations.coma_um", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [-150.0, 150.0],
    },
    "lens_spherical_amount": {
        "path": "camera.lens_aberrations.spherical_amount", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [0.0, 0.6],
    },
    "lens_spherical_um": {
        "path": "camera.lens_aberrations.spherical_um", "type": "float", "layer": "shoot",
        "default": 60.0, "live": False, "range": [10.0, 400.0],
    },
    "lens_lateral_ca_r": {
        "path": "camera.lens_aberrations.lateral_ca_r", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [-3.0, 3.0],
    },
    "lens_lateral_ca_b": {
        "path": "camera.lens_aberrations.lateral_ca_b", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [-3.0, 3.0],
    },
    "lens_loca_um": {
        "path": "camera.lens_aberrations.loca_um", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [0.0, 30.0],
    },
    "lens_loca_sign": {
        "path": "camera.lens_aberrations.loca_sign", "type": "str", "layer": "shoot",
        "default": 'purple', "live": False, "range": None,
    },
    "lens_loca_highlight_gate": {
        "path": "camera.lens_aberrations.loca_highlight_gate", "type": "float", "layer": "shoot",
        "default": 1.0, "live": False, "range": [0.0, 1.0],
    },
    "leak_kind": {
        "path": "film_render.leak.kind", "type": "str", "layer": "shoot",
        "default": 'off', "live": False, "range": None,
    },
    "leak_amount": {
        "path": "film_render.leak.amount", "type": "float", "layer": "shoot",
        "default": 1.0, "live": False, "range": [0.0, 4.0],
    },
    "leak_rate": {
        "path": "film_render.leak.rate", "type": "float", "layer": "shoot",
        "default": 1.0, "live": False, "range": [0.0, 1.0],
    },
    "leak_front": {
        "path": "film_render.leak.front", "type": "float", "layer": "shoot",
        "default": -1.0, "live": False, "range": [-1.0, 1.0],
    },
    "date_imprint_data_placement": {
        "path": "film_render.date_imprint.data_placement", "type": "str", "layer": "shoot",
        "default": 'gap', "live": False, "range": None,
    },
    "date_imprint_data_leader": {
        "path": "film_render.date_imprint.data_leader", "type": "str", "layer": "shoot",
        "default": '', "live": False, "range": None,
    },
    "overscan_perforation": {
        "path": "film_render.overscan.perforation", "type": "str", "layer": "shoot",
        "default": 'none', "live": False, "range": None,
    },
    "overscan_falloff": {
        "path": "film_render.overscan.falloff", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [0.0, 1.5],
    },
    # RFC-052 §6.4 (API-SPEC §23): the stamp of the session's 场景 layers, whose
    # planes `spk_set_scene_layers` hands over. The reference has no layers;
    # "" is none, and the node is not dispatched.
    "scene_layers": {
        "path": "camera.scene_layers", "type": "str", "layer": "shoot",
        "default": '', "live": False, "range": None,
    },
    # API-SPEC §21.8 (2026-11-15): the leak's own seed. The reference has no
    # leaks; 0 is the camera's and the frame's draws, as before.
    "leak_seed": {
        "path": "film_render.leak.seed", "type": "int", "layer": "shoot",
        "default": 0, "live": False, "range": [0, 2147483647],
    },
    # API-SPEC §21.9 (2026-11-16): the edge burn's own strength, beside the
    # leak's kind. The reference has no leaks; 0 is none.
    "leak_edge": {
        "path": "film_render.leak.edge", "type": "float", "layer": "shoot",
        "default": 0.0, "live": False, "range": [0.0, 4.0],
    },
    "negative_hue": {
        "path": "print_render.negative_hue", "type": "bool", "layer": "print",
        "default": True, "live": False, "range": None,
    },
}


def close(a, b, tol=1e-12) -> bool:
    if isinstance(a, bool) or isinstance(b, bool):
        return bool(a) == bool(b)
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return abs(float(a) - float(b)) <= tol * max(1.0, abs(float(a)))
    if isinstance(a, (list, tuple)) and isinstance(b, (list, tuple)):
        return len(a) == len(b) and all(close(x, y, tol) for x, y in zip(a, b))
    return a == b


def check_schema(got: dict) -> int:
    from spektrafilm.service import schema as pyschema

    want = pyschema.transport_schema()
    failures = 0
    if got["schema_version"] != want["schema_version"]:
        print(f"FAIL schema_version: C++ {got['schema_version']}, Python {want['schema_version']}")
        failures += 1

    g = {f["name"]: f for f in got["fields"]}
    w = {f["name"]: f for f in want["fields"]}
    for name in sorted(set(g) | set(w)):
        if name not in g:
            print(f"FAIL field {name!r}: declared by the Python service, missing from the engine")
            failures += 1
            continue
        if name not in w:
            expected = NATIVE_ONLY.get(name)
            actual = {key: g[name].get(key) for key in expected} if expected else None
            if expected is not None and actual == expected:
                print(f"native-only field {name!r}: {expected}")
                continue
            print(f"FAIL field {name!r}: declared by the engine, missing from the Python service")
            failures += 1
            continue
        for key in ("path", "type", "layer", "default", "live", "range"):
            a, b = g[name].get(key), w[name].get(key)
            if close(a, b):
                if (name, key) in KNOWN:
                    expected, _ = KNOWN[(name, key)]
                    print(f"FAIL field {name!r}.{key}: the two sides now agree ({a!r}); "
                          f"the recorded divergence is stale — remove it from KNOWN")
                    failures += 1
                continue
            if (name, key) in KNOWN:
                expected, reason = KNOWN[(name, key)]
                if a != expected:
                    print(f"FAIL field {name!r}.{key}: C++ {a!r} is neither the oracle's {b!r} "
                          f"nor the recorded divergence {expected!r}")
                    failures += 1
                else:
                    print(f"known field {name!r}.{key}: C++ {a!r}, Python {b!r} — {reason}")
                continue
            print(f"FAIL field {name!r}.{key}: C++ {a!r}, Python {b!r}")
            failures += 1

    order_cpp = [f["name"] for f in got["fields"]]
    order_py = [f["name"] for f in want["fields"]]
    for name in NATIVE_ONLY:
        order_py.insert(order_py.index("preview_long_edge"), name)
    if order_cpp != order_py:
        print("FAIL field order differs")
        print(f"     C++:    {order_cpp}")
        print(f"     Python: {order_py}")
        failures += 1
    if not failures:
        print(f"schema: {len(g)} engine fields; Python fields identical plus "
              f"{len(NATIVE_ONLY)} pinned native extension")
    return failures


def python_internals(film_stock: str, print_stock: str):
    from spektrafilm.runtime.params_builder import digest_params, init_params
    from spektrafilm.service import schema as pyschema

    p = digest_params(init_params(film_profile=film_stock, print_profile=print_stock))
    dc = p.film_render.dir_couplers
    hal = p.film_render.halation

    def minmax(profile):
        curves = np.asarray(profile.data.density_curves)
        normalized = curves - np.nanmin(curves, axis=0)
        return list(np.nanmin(curves, axis=0)), list(np.nanmax(normalized, axis=0))

    film_min, film_max = minmax(p.film)
    print_min, print_max = minmax(p.print)
    return pyschema.read_params(p), {
        "dir_couplers.gamma_samelayer_rgb": list(dc.gamma_samelayer_rgb),
        "dir_couplers.gamma_interlayer_r_to_gb": list(dc.gamma_interlayer_r_to_gb),
        "dir_couplers.gamma_interlayer_g_to_rb": list(dc.gamma_interlayer_g_to_rb),
        "dir_couplers.gamma_interlayer_b_to_rg": list(dc.gamma_interlayer_b_to_rg),
        "halation.halation_first_sigma_um": list(hal.halation_first_sigma_um),
        "halation.halation_strength": list(hal.halation_strength),
        "grain.micro_structure": list(p.film_render.grain.micro_structure),
        "scanner.unsharp_mask": list(p.scanner.unsharp_mask),
        "enlarger.c_filter_neutral": float(p.enlarger.c_filter_neutral),
        "enlarger.m_filter_neutral": float(p.enlarger.m_filter_neutral),
        "enlarger.y_filter_neutral": float(p.enlarger.y_filter_neutral),
        "profile.film.type": p.film.info.type,
        "profile.film.use": p.film.info.use,
        "profile.film.antihalation": p.film.info.antihalation,
        "profile.film.reference_illuminant": p.film.info.reference_illuminant,
        "profile.print.viewing_illuminant": p.print.info.viewing_illuminant,
        "profile.film.density_min": film_min,
        "profile.film.density_max": film_max,
        "profile.print.density_min": print_min,
        "profile.print.density_max": print_max,
    }


def check_pairs(got: dict) -> int:
    failures = 0
    # The same KNOWN divergences as `check_schema`, applied to the *resolved*
    # params: `output_color_space` is the same field with the same new default,
    # merely read back per stock pair rather than off the schema.
    announced: set = set()
    for film, print_stock in STOCK_PAIRS:
        key = f"{film}|{print_stock}"
        if key not in got:
            print(f"FAIL {key}: the engine produced no entry")
            failures += 1
            continue
        want_params, want_internals = python_internals(film, print_stock)
        g = got[key]
        for name in sorted(set(g["params"]) | set(want_params)):
            a, b = g["params"].get(name), want_params.get(name)
            if name in NATIVE_ONLY and name not in want_params:
                if a != NATIVE_ONLY[name]["default"]:
                    print(f"FAIL {key} params.{name}: native default {a!r}, "
                          f"expected {NATIVE_ONLY[name]['default']!r}")
                    failures += 1
                continue
            if close(a, b):
                if (name, "default") in KNOWN:
                    print(f"FAIL {key} params.{name}: the two sides now agree ({a!r}); "
                          f"the recorded divergence is stale — remove it from KNOWN")
                    failures += 1
                continue
            entry = KNOWN.get((name, "default"))
            if entry is not None and a == entry[0]:
                if name not in announced:
                    announced.add(name)
                    print(f"known params.{name} ({len(STOCK_PAIRS)} pairs): C++ {a!r}, "
                          f"Python {b!r} — {entry[1]}")
                continue
            print(f"FAIL {key} params.{name}: C++ {a!r}, Python {b!r}")
            failures += 1
        for name in sorted(want_internals):
            a, b = g["internals"].get(name), want_internals[name]
            if not close(a, b):
                print(f"FAIL {key} internals.{name}: C++ {a!r}, Python {b!r}")
                failures += 1
    if not failures:
        print(f"params + internals: {len(STOCK_PAIRS)} stock pairs, identical")
    return failures


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", type=Path, default=default_binary("dump_json"))
    add_resource_argument(ap)
    args = ap.parse_args()
    out = subprocess.run([str(args.binary), str(resolve_resources(args.resources))],
                         check=True, capture_output=True, text=True).stdout
    got = json.loads(out)
    failures = check_schema(got["schema"]) + check_pairs(got["pairs"])
    print(f"\n{failures} failures")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
