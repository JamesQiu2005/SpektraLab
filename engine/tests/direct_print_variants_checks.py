#!/usr/bin/env python3
"""The prints that ask for more than the plain one, on the direct pass (print_variants.cpp), against their nodes.

Beside direct_pass_checks.py and by its bars. Each case is shown three things:

  - the print took the direct pass and no other: `printing.direct` is among the render's timed nodes and no node of the
    print is (one that begins the direct pass and gives it up has both), and with SPK_PRINT_NODES=1 it is not there
    (red on 2.5.0, where every one of these printed through the nodes: `--dylib` with that engine's library);
  - the print pass against its nodes, at most PASS codes of 65,535 anywhere, and everything against everything, a mean
    under MEAN and nothing past WORST;
  - the same comparison fails for a render 0.2 % off, and for the plain print of the same picture.

    python3 engine/tests/direct_print_variants_checks.py [--dylib LIB] [name ...]
"""
from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import spk_ctypes  # noqa: E402
from direct_pass_checks import MEAN, NODES, OFF, PASS, WORST  # noqa: E402
from region_checks import scene  # noqa: E402

TABLE = {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura"}
OPTICAL = {"film_stock": "kodak_portra_400", "print_stock": "kodak_supra_endura"}
HUE = {"film_stock": "kodak_portra_400", "print_stock": "kodak_ultra_endura"}
CINE = {"film_stock": "kodak_vision3_500t", "print_stock": "kodak_2383"}
SLIDE = {"film_stock": "fujifilm_provia_100f", "scan_film": True}
EDR = {"extended_dynamic_range": True}
DI = {"digital_intermediate": True}
# Its core shut: at the wire's own, a stop, it moves this frame by half a code, and a mask left out would pass.
MASK = {"contrast_mask_active": True, "contrast_mask_highlights": 1.5, "contrast_mask_shadows": 1.0, "contrast_mask_core": 0.0}
# What a case asks for beyond the plain print: put back, it has to be another picture.
PLAIN = {"extended_dynamic_range": False, "digital_intermediate": False, "contrast_mask_active": False, "scan_hdr_stretch": False,
         "scan_hdr_headroom": 0.0, "scan_hdr_output_scale": 1.0, "scanner_lens_blur": 0.0}
GRAIN = {"grain_active": True, "grain_seed": 11, "film_format_mm": 12.0}     # one realisation: the same negative to both

# A film edge, whose canvas each of them has to print too: its holes, its type, its picture's own place in it.
EDGE = {"overscan_active": True, "overscan_format": "135", "overscan_edge_text": "KODAK PORTRA 400", "overscan_camera_seed": 3,
        "overscan_frame_seed": 5, "overscan_leaks": 1.0, "_size": (2400, 1610)}
PAIR = {**EDGE, "overscan_format": "135_half", "overscan_pair": True, "_size": (2400, 1569)}


def hdr(h):
    return {"scan_hdr_headroom": h, "scan_hdr_output_scale": 1.0 / h}


CASES = [
    ("EDR on a table pair", {**TABLE, **EDR}),
    ("EDR on an optical pair", {**OPTICAL, **EDR}),
    ("EDR on a hue pair", {**HUE, **EDR}),
    ("EDR on a print film", {**CINE, **EDR}),
    ("EDR, exposed two stops", {**TABLE, **EDR, "exposure_compensation_ev": 2.0}),
    ("EDR, a pre-flash and a filter", {**OPTICAL, **EDR, "preflash_exposure": 0.05, "y_filter_shift": 0.5, "filter_shift_scale": 20.0}),
    ("EDR with grain", {**TABLE, **EDR, **GRAIN}),
    ("EDR with grain, underexposed", {**HUE, **EDR, **GRAIN, "exposure_compensation_ev": -2.0}),
    ("a slide stretched to the page's white", {**SLIDE, "scan_hdr_stretch": True}),
    ("a slide's HDR rendition, twice white", {**SLIDE, **hdr(2.0)}),
    ("a slide's HDR rendition, four times", {**SLIDE, "film_stock": "fujifilm_velvia_100", **hdr(4.0)}),
    ("a slide's HDR rendition, sixteen times", {**SLIDE, **hdr(16.0)}),
    ("a slide's HDR rendition with grain", {**SLIDE, **hdr(4.0), **GRAIN}),
    ("a scanner's blur, short", {**TABLE, "scanner_lens_blur": 1.2}),
    ("a scanner's blur, long", {**OPTICAL, "scanner_lens_blur": 6.0}),
    ("a scanner's blur under EDR", {**TABLE, **EDR, "scanner_lens_blur": 2.0}),
    ("the Digital Intermediate", {**TABLE, **DI}),
    ("the Digital Intermediate, its blue kept", {**TABLE, **DI, "digital_intermediate_blue_compensation": True}),
    ("the Digital Intermediate, brighter and filtered", {**OPTICAL, **DI, "exposure_compensation_ev": 2.0, "print_exposure": 0.6,
                                                         "y_filter_shift": 0.5, "filter_shift_scale": 20.0}),
    ("the Digital Intermediate of a cine film with grain", {**CINE, **DI, **GRAIN}),
    ("the Digital Intermediate of a film whose curve steps", {**TABLE, **DI, **GRAIN, "film_stock": "fujifilm_c200",
                                                              "exposure_compensation_ev": -2.0}),
    ("a contrast mask on an optical pair", {**OPTICAL, **MASK}),
    ("a contrast mask on a hue pair, wide", {**HUE, **MASK, "contrast_mask_scale": 0.12}),
    ("a contrast mask, fine, over a pre-flash", {**OPTICAL, **MASK, "contrast_mask_scale": 0.004, "preflash_exposure": 0.05}),
    ("a contrast mask, highlights alone, with grain", {**CINE, **GRAIN, **MASK, "print_stock": "kodak_endura_premier", "contrast_mask_shadows": 0.0}),
    ("a contrast mask on a table pair, which takes none", {**TABLE, **MASK}),
    ("the Digital Intermediate, asked for beside a paper", {**TABLE, "_dedicated": True}),
    ("a film edge under EDR, table pair", {**TABLE, **EDR, **EDGE}),
    ("a film edge under EDR, optical, black holes", {**OPTICAL, **EDR, **EDGE, "overscan_holes": "black", "overscan_carrier": "black"}),
    ("a film edge under EDR, hue pair, open carrier", {**HUE, **EDR, **EDGE, "overscan_carrier": "open"}),
    ("a half-frame pair under EDR", {**HUE, **EDR, **PAIR}),
    ("a film edge under EDR with grain, two stops over", {**TABLE, **EDR, **EDGE, **GRAIN, "exposure_compensation_ev": 2.0}),
    ("a film edge under a scanner's blur, short", {**TABLE, **EDGE, "scanner_lens_blur": 1.2}),
    ("a film edge under a scanner's blur, long", {**HUE, **EDGE, "scanner_lens_blur": 6.0}),
    ("a film edge in the Digital Intermediate", {**TABLE, **DI, **EDGE}),
    ("a film edge in the Digital Intermediate, a stepped curve", {**TABLE, **DI, **EDGE, **GRAIN, "film_stock": "fujifilm_c200"}),
    ("a film edge in the Digital Intermediate, beside a paper", {**OPTICAL, **EDGE, "_dedicated": True}),
    ("a slide's film edge, stretched", {**SLIDE, **EDGE, "scan_hdr_stretch": True}),
    ("a slide's film edge, four times white", {**SLIDE, **EDGE, "film_stock": "fujifilm_velvia_100", **hdr(4.0)}),
    ("a slide's film edge, sixteen times white", {**SLIDE, **EDGE, **hdr(16.0)}),
    ("a film edge under a contrast mask", {**OPTICAL, **MASK, **EDGE}),
    ("a film edge under a contrast mask, hue pair, fine", {**HUE, **MASK, **EDGE, "contrast_mask_scale": 0.004}),
]


def render(engine, img, params, nodes=(), dedicated=False):
    """(pixels, whether the direct print made them). `dedicated`: spk_render_digital_intermediate."""
    for name in NODES:
        os.environ.pop(name, None)
    for name in nodes:
        os.environ[name] = "1"
    os.environ["SPEKTRALAB_NODE_TIMINGS"] = "1"
    try:
        with engine.open(img, {**OFF, **params}) as s:
            if dedicated:
                return s.render_digital_intermediate()[0][..., :3].astype(np.int32), s.progress()["stage"] == "printing.direct"
            out = s.render("full")[0][..., :3].astype(np.int32)
            ran = {n for n in s.progress()["node_times"] if n.startswith(("printing.", "scanning."))}
            return out, ran == {"printing.direct"}
    finally:
        for name in (*NODES, "SPEKTRALAB_NODE_TIMINGS"):
            os.environ.pop(name, None)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dylib", type=Path)
    ap.add_argument("names", nargs="*", help="only the cases whose name holds one of these")
    a = ap.parse_args()
    failures = 0
    frames = {}
    with spk_ctypes.Engine(dylib=a.dylib) as engine:
        for name, params in CASES:
            if a.names and not any(n in name for n in a.names):
                continue
            params = dict(params)
            dedicated = params.pop("_dedicated", False)
            size = params.pop("_size", (2400, 1600))
            if size not in frames:
                frames[size] = scene(*size)
            img = frames[size]
            direct, took = render(engine, img, params, dedicated=dedicated)
            # EDR divides by a luminance the unsharp mask can leave at nearly nothing beside a hard edge, so what the film's
            # own passes differ by (a code or two) is thousands there whoever prints it: 5,300 on 2.5.0, by its print nodes.
            # The second comparison then holds this print to that, and PASS over it, where it is past WORST.
            film_alone = 0
            if params.get("extended_dynamic_range"):
                film_alone = int(np.abs(render(engine, img, params, NODES[1:2], dedicated)[0]
                                        - render(engine, img, params, NODES, dedicated)[0]).max())
            off, _ = render(engine, img, {**params, "exposure_compensation_ev": params.get("exposure_compensation_ev", 0.0) + 0.003}
                            if params.get("scan_film") else {**params, "print_exposure": 1.002 * params.get("print_exposure", 1.0)}, dedicated=dedicated)
            plain = np.abs(direct - render(engine, img, {**params, **PLAIN})[0])
            acts = plain.max() > PASS and plain.mean() > MEAN
            if "takes none" in name:
                acts = not acts
            for what, nodes, worst in (("the print pass", NODES[1:2], PASS), ("all of it, the blurs too", NODES, WORST)):
                want, node_took = render(engine, img, params, nodes, dedicated=dedicated)
                d, e = np.abs(direct - want), np.abs(off - want)
                if worst == WORST and film_alone > WORST:
                    worst = film_alone + PASS
                    what += f" (the film side alone, printed by the nodes: {film_alone})"
                close = d.max() <= worst and d.mean() <= MEAN
                seen = e.max() > worst or e.mean() > MEAN
                good = took and not node_took and close and seen and acts
                failures += not good
                print(f"{'ok  ' if good else 'FAIL'}  {name}: {what} is its nodes -- mean {d.mean():.3f}, worst {d.max()} of 65535; "
                      f"0.2 % off reads {e.mean():.2f}, {e.max()}{'' if seen else ' AND PASSES'}"
                      f"{'' if took else '; THE PRINT TOOK THE NODES'}{'; THE NODES WERE NOT ASKED FOR' if node_took else ''}"
                      f"{'' if acts else f'; IT IS THE PLAIN PRINT, OR NOT WHERE IT SHOULD BE (mean {plain.mean():.2f})'}", flush=True)
    print(f"\n{failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
