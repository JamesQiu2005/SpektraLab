#!/usr/bin/env python3
"""The film round the picture on the direct passes: a film edge, a date back, a light leak, an edge burn.

`direct_pass_checks.py`'s comparison and its bars, for the pictures that kept the nodes until 2026-12-27. Beside
"it is its nodes" and "0.2 % off is seen", each case must show that the passes ran: `progress.node_times` names
`filming.direct` and `printing.direct`, and none of the nodes' own names. (On the 2.5.0 engine every case is red there.)

    python3 engine/tests/direct_canvas_checks.py [--only TEXT] [--dylib FILE]
"""
from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import direct_pass_checks as direct  # noqa: E402
import spk_ctypes  # noqa: E402
from direct_film_variants_checks import moments  # noqa: E402
from region_checks import BAR, SEED, declare, places, region_render, scene  # noqa: E402

PORTRA = {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura"}
OPTICAL = {"film_stock": "kodak_portra_400", "print_stock": "kodak_supra_endura"}
EDGE = {"overscan_active": True, "overscan_format": "135", "overscan_edge_text": "KODAK PORTRA 400", "overscan_camera_seed": 3,
        "overscan_frame_seed": 5, "overscan_leaks": 1.0}
DATE = {"date_imprint_active": True, "date_imprint_text": "'26 12 27"}
LEAK = {"leak_kind": "band", "leak_seed": 4}
BURN = {"leak_edge": 1.0, "leak_seed": 4}
GRAIN = {"grain_active": True, "grain_seed": 11}      # one draw for both: the nodes read the passes' own table
# name, wire, (w, h), the passes expected of it
BOTH = ("filming.direct", "printing.direct")
CASES = [("a film edge", {**PORTRA, **EDGE}, (2400, 1610), BOTH),
         ("a film edge, optical, black holes, a carrier", {**OPTICAL, **EDGE, "overscan_holes": "black", "overscan_carrier": "black"}, (2400, 1610), BOTH),
         ("a film edge on a hue pair, open carrier", {**PORTRA, "print_stock": "kodak_ultra_endura", **EDGE, "overscan_carrier": "open"}, (2400, 1610), BOTH),
         ("a film edge, upright", {**PORTRA, **EDGE}, (1610, 2400), BOTH),
         ("a film edge on a slide", {"film_stock": "fujifilm_provia_100f", "scan_film": True, **EDGE, "overscan_edge_text": "RDP III"}, (2400, 1610), BOTH),
         ("a film edge, the negative scanned", {**PORTRA, "scan_film": True, **EDGE}, (2400, 1610), BOTH),
         ("Fujifilm's stripes", {**PORTRA, "film_stock": "fujifilm_xtra_400", **EDGE, "overscan_edge_text": "X-TRA 400"}, (2400, 1610), BOTH),
         ("no anti-halation layer", {**OPTICAL, "film_stock": "kodak_vision3_500t", **EDGE, "overscan_edge_text": "800T"}, (2400, 1610), BOTH),
         ("a base that throws everything back", {**PORTRA, **EDGE, "antihalation_removed": True, "halation_headroom_ev": 0.0}, (2400, 1610), BOTH),
         ("120, ks65 holes", {**PORTRA, **EDGE, "overscan_format": "120_6x7", "overscan_perforation": "ks65"}, (2400, 1934), BOTH),
         ("Super 8", {**OPTICAL, **EDGE, "overscan_format": "8_super", "overscan_edge_text": ""}, (2400, 1662), BOTH),
         ("a half-frame pair", {**PORTRA, **EDGE, **DATE, "overscan_format": "135_half", "overscan_pair": True, "date_imprint_text_b": "'26 12 28"}, (2400, 1569), BOTH),
         ("a leak alone", {**PORTRA, **LEAK}, (2400, 1600), BOTH),
         ("an edge burn alone", {**PORTRA, **BURN}, (2400, 1600), BOTH),
         ("a date alone", {**PORTRA, **DATE}, (2400, 1600), BOTH),
         ("a small picture with everything", {**PORTRA, **EDGE, **DATE, **LEAK, **BURN}, (900, 604), BOTH),
         ("all of them", {**PORTRA, **EDGE, **DATE, **LEAK, **BURN, "overscan_falloff": 1.0}, (2400, 1610), BOTH),
         # What another node does between these: whichever way it is rendered, the canvas comes after the highlights' lift and
         # before the lens, and EDR is the picture's alone. EDR's film pass is not held: the negative does not know of a print's
         # switch (the first case is that negative), and EDR takes a pixel outside the output's gamut a hundred times further than
         # its negative moved -- worst 297 here, 284 on the 2.5.0 engine without a film edge.
         ("a film edge under EDR", {**OPTICAL, **EDGE, "extended_dynamic_range": True}, (2400, 1610), BOTH),
         ("a film edge under a lens blur and lifted highlights", {**PORTRA, **EDGE, "lens_blur_um": 12.0, "halation_boost_ev": 2.0}, (2400, 1610), BOTH),
         # The canvas under what film_variants.cpp puts round the passes. "clip" as in direct_film_variants_checks.py: the headroom
         # is for a frame whose lamps a camera clipped.
         ("a film edge under a lens blur", {**PORTRA, **EDGE, "lens_blur_um": 25.0}, (2400, 1610), BOTH),
         ("a film edge under a wide lens blur", {**PORTRA, **EDGE, "lens_blur_um": 90.0}, (2400, 1610), BOTH),
         ("a film edge under a highlight boost", {**PORTRA, **EDGE, "halation_boost_ev": 3.0}, (2400, 1610), BOTH),
         ("a film edge and headroom", {**PORTRA, **EDGE, "antihalation_removed": True, "clip": 2.2}, (2400, 1610), BOTH),
         ("a film edge, halation off", {**PORTRA, **EDGE, "halation_active": False}, (2400, 1610), BOTH),
         ("a film edge, couplers off", {**PORTRA, **EDGE, "dir_couplers_active": False}, (2400, 1610), BOTH),
         ("a film edge on a steep coupler curve", {"film_stock": "fujifilm_velvia_100", "scan_film": True, **EDGE, "overscan_edge_text": "RVP100"}, (2400, 1610), BOTH),
         ("a film edge with 0.8 of the grain", {**PORTRA, **EDGE, **GRAIN, "grain_amount": 0.8}, (2400, 1610), BOTH),
         ("a leak and a date with one layer of grain", {**PORTRA, **LEAK, **DATE, **GRAIN, "grain_sublayers_active": False, "grain_amount": 1.2}, (2400, 1600), BOTH),
         ("a film edge under a scanner blur", {**PORTRA, **EDGE, "scanner_lens_blur": 0.7}, (2400, 1610), BOTH)]


def passes(engine, img, params):
    """The names of what ran."""
    os.environ["SPEKTRALAB_NODE_TIMINGS"] = "1"
    try:
        with engine.open(img, {**direct.OFF, **params}) as s:
            s.render("full")
            return set(s.progress().get("node_times", {}))
    finally:
        os.environ.pop("SPEKTRALAB_NODE_TIMINGS", None)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    ap.add_argument("--dylib")
    args = ap.parse_args()
    failures = 0
    with spk_ctypes.Engine(dylib=args.dylib) as engine:
        for name, params, size, expected in CASES:
            if args.only not in name:
                continue
            params = dict(params)
            img = np.minimum(scene(*size), params.pop("clip", np.inf)).astype(np.float32)
            ran = passes(engine, img, params)
            missing = [p for p in expected if p not in ran]
            # Halation's is there with a film edge, on its lines of type alone (`factory_light`).
            nodes = sorted(p for p in ran if expected and p.startswith("filming.") and p not in ("filming.direct", "filming.expose.halation"))
            failures += bool(nodes)
            if nodes:
                print(f"FAIL  {name}: ran {', '.join(nodes)}")
            failures += bool(missing)
            print(f"{'FAIL' if missing else 'ok  '}  {name}: " + (f"kept the nodes ({', '.join(missing)} did not run)" if missing else "on the direct passes" if expected else f"ran {sorted(ran)}"))
            got = direct.render(engine, img, params)
            off = direct.render(engine, img, {**params, "exposure_compensation_ev": 0.003} if params.get("scan_film") else {**params, "print_exposure": 1.002})
            for what, nodes, worst in (("the film pass", direct.NODES[:1], direct.PASS), ("the print pass", direct.NODES[1:2], direct.PASS),
                                       ("all of it, the blurs too", direct.NODES, direct.WORST)):
                if "EDR" in name and nodes != direct.NODES[1:2]:
                    continue
                want = direct.render(engine, img, params, nodes)
                d, e = np.abs(got - want), np.abs(off - want)
                good = d.max() <= worst and d.mean() <= direct.MEAN
                seen = e.max() > worst or e.mean() > direct.MEAN
                failures += (not good) + (not seen)
                at = np.unravel_index(int(d.max(axis=2).argmax()), d.shape[:2])
                print(f"{'ok  ' if good and seen else 'FAIL'}  {name}: {what} is its nodes -- mean {d.mean():.3f}, worst {d.max()} of 65535 at "
                      f"({at[1]}, {at[0]}) of {d.shape[1]} x {d.shape[0]}, {int((d.max(axis=2) > direct.PASS).sum())} px over {direct.PASS}; "
                      f"0.2 % off reads {e.mean():.2f}, {e.max()}{'' if seen else ' AND PASSES'}", flush=True)
        # Dye clouds under a film edge: the nodes draw those by rejection, another realisation, so what is held is the
        # distribution, in the middle of an even picture (`direct_film_variants_checks.py`, its bars).
        name = "a film edge on a film with dye clouds, Super 8"
        if args.only in name:
            wire = {**OPTICAL, **EDGE, **GRAIN, "overscan_format": "8_super", "overscan_edge_text": "", "grain_amount": 0.8}
            ran = passes(engine, np.full((1662, 2400, 3), 0.18, np.float32), wire)
            took = "filming.direct" in ran and "filming.develop.grain" not in ran
            worst, seen = [0.0] * 4, False
            for level in (0.02, 0.18, 1.2):
                img = np.full((1662, 2400, 3), level, np.float32)
                cut = lambda a: moments(a[a.shape[0] // 2 - 500:a.shape[0] // 2 + 500, a.shape[1] // 2 - 700:a.shape[1] // 2 + 700])
                a, c = cut(direct.render(engine, img, wire)), cut(direct.render(engine, img, {**wire, "grain_amount": 0.85}))
                os.environ["SPK_GRAIN_REJECTION"] = "1"
                try:
                    b = cut(direct.render(engine, img, wire, direct.NODES[:1]))
                finally:
                    os.environ.pop("SPK_GRAIN_REJECTION", None)
                far = [np.abs(a[0] - b[0]) / b[1], np.abs(a[1] / b[1] - 1.0), np.abs(a[2] - b[2]), np.abs(a[3] - b[3])]
                worst = [max(x, float(y.max())) for x, y in zip(worst, far)]
                seen |= bool((np.abs(c[1] / b[1] - 1.0) > 0.03).any())
            good = took and seen and all(x <= y for x, y in zip(worst, (0.02, 0.03, 0.1, 0.03)))
            failures += not good
            print(f"{'ok  ' if good else 'FAIL'}  {name}: {'on the direct passes' if took else 'ran the nodes'}, the nodes' own distribution -- mean within "
                  f"{worst[0]:.4f} of the spread, spread {100 * worst[1]:.2f} %, skew {worst[2]:.3f}, neighbours {worst[3]:.4f}{'' if seen else '; 6 % MORE GRAIN PASSES'}")
        # A region of the frame (API-SPEC section 26) lays its light where the frame has it: until 2026-12-27 the whole leak
        # was laid over each region again, 38,000 codes off, nodes and passes alike.
        declare(engine._lib)
        for name, extra in (("a date", DATE), ("a leak and a burn", {**LEAK, **BURN}),
                            ("a pair's dates and a leak", {**DATE, **LEAK, "date_imprint_text_b": "'26 12 28", "overscan_pair": True, "overscan_format": "135_half"})):
            for w, h in ((3000, 2000), (2000, 3000)):
                if args.only not in f"a region of {name}":
                    continue
                img, wire = scene(w, h), {**direct.OFF, "grain_seed": SEED, **PORTRA, **extra}
                with engine.open(img, wire) as s, engine.open(img, {**direct.OFF, "grain_seed": SEED, **PORTRA}) as bare:
                    whole, plain = (x.render("full")[0].astype(np.int32) for x in (s, bare))
                    worst = seen = 0
                    ys, xs = np.nonzero(np.abs(whole - plain).max(axis=2) > 257)      # and a region that cuts through the light
                    through = ("through it", min(int(np.median(xs)), w - 400), min(int(np.median(ys)), h - 400), 400, 400)
                    for _, x, y, kw, kh in [*places(w, h), through]:
                        part = region_render(engine, s, img, wire, (x, y, kw, kh))[0].astype(np.int32)
                        worst = max(worst, int(np.abs(part - whole[y:y + kh, x:x + kw]).max()))
                        seen = max(seen, int(np.abs(part - plain[y:y + kh, x:x + kw]).max()))
                good = worst <= BAR and seen > 257
                failures += not good
                print(f"{'ok  ' if good else 'FAIL'}  a region of {name}, {w} x {h}: the frame's render, worst {worst} of 65535 (against the frame without it {seen})")
    print(f"\n{failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
