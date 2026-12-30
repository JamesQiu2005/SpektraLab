#!/usr/bin/env python3
"""The film side's other settings, on the direct passes and not the nodes (film_variants.cpp).

For each: (a) the render took them -- `node_times` names `filming.direct` and no film node; (b) the picture is its
nodes', to `direct_pass_checks.py`'s bars, and a render 0.2 % off is seen. Where the grain is one the nodes draw from the
same table the draws are the same ones, and the grained pictures are held to each other; where the nodes sample each
sub-layer by rejection (dye clouds, micro-structure), or a coarse grid blurs them (Softness from 1.5 px), what is held is their
distribution on flat fields: mean, spread, skew, and how alike neighbours are.

    python3 engine/tests/direct_film_variants_checks.py [--only NAME]
"""
from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import spk_ctypes  # noqa: E402
from direct_pass_checks import MEAN, NODES, PASS, WORST  # noqa: E402
from region_checks import declare, places, region_render, scene  # noqa: E402

BASE = {"auto_exposure": False, "glare_active": False, "grain_active": False, "grain_seed": 11}
PAIR = {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura"}
GRAIN = {"grain_active": True}
SLIDE = {"film_stock": "fujifilm_velvia_100", "scan_film": True}
# "clip": the frame as a camera hands it on, its lamps at 3.5 stops over mid-grey. The headroom is for that frame, and gives
# them 4 stops back; on lamps 40 times over white it gives 640, and the coarse blurs are then 326 codes from the recursion
# under a halo (1.3 on average) -- on the nodes too, which are on the same blurs since 2.5.0 (5 codes from these passes).
CASES = [
    ("lens blur, a tile's", {**PAIR, "lens_blur_um": 25.0}),
    ("lens blur, wide", {**PAIR, "lens_blur_um": 90.0}),
    ("highlight boost", {**PAIR, "halation_boost_ev": 3.0}),
    ("no anti-halation layer, headroom", {**PAIR, "antihalation_removed": True, "clip": 2.2}),
    ("boost and headroom", {**PAIR, "antihalation_removed": True, "halation_boost_ev": 2.0, "clip": 2.2}),
    ("halation off", {**PAIR, "halation_active": False}),
    ("couplers off", {**PAIR, "dir_couplers_active": False}),
    ("couplers off, a slide", {**SLIDE, "dir_couplers_active": False}),
    ("both off", {**PAIR, "halation_active": False, "dir_couplers_active": False}),
    ("both off, lens and boost on", {**PAIR, "halation_active": False, "dir_couplers_active": False, "lens_blur_um": 25.0, "halation_boost_ev": 2.0}),
    ("a steep coupler curve", SLIDE),
    ("the same, couplers at the ruler's end", {**SLIDE, "dir_couplers_amount": 1.5}),
    ("the same on small film", {**SLIDE, "film_format_mm": 9.0}),
    ("grain, half of it", {**PAIR, **GRAIN, "grain_amount": 0.5}),
    ("grain, twice", {**PAIR, **GRAIN, "grain_amount": 2.0}),
    ("grain in one layer", {**PAIR, **GRAIN, "grain_sublayers_active": False, "grain_amount": 1.3}),
    ("grain on a steep curve", {**SLIDE, **GRAIN}),
    ("grain with no couplers", {**PAIR, **GRAIN, "dir_couplers_active": False}),
    ("Grain Softness, a tile's", {**PAIR, **GRAIN, "film_format_mm": 14.0, "grain_softness_um": 8.0, "grain_amount": 0.7}),
]
# (what, delta, image width): a pitch of 4.2, 2, 0.9 and 0.5 um, on flat fields.
SPREADS = [("dye clouds, 45 MP on 35 mm", {"film_format_mm": 12.7}, 3000), ("dye clouds, half of the grain", {"film_format_mm": 12.7, "grain_amount": 0.5}, 3000),
           ("dye clouds, half frame", {"film_format_mm": 6.0}, 3000), ("dye clouds, 16 mm", {"film_format_mm": 3.0}, 3300),
           ("dye clouds under Softness", {"film_format_mm": 6.0, "grain_softness_um": 4.0, "wide": True}, 3000),
           ("Grain Softness of 2 px, halved", {"film_format_mm": 15.0, "grain_softness_um": 10.0, "wide": True}, 3000),
           # The same draws, but the coarse blur's 0.3 % (pyramid.cpp) is of white noise here: pixel for pixel a mean of 1.8 codes
           # and 364 at worst from the recursion, so it is held as a distribution too.
           ("Grain Softness of 4 px, one layer", {"film_format_mm": 12.0, "grain_softness_um": 16.0, "grain_sublayers_active": False, "wide": True}, 3000),
           ("dye clouds under wide Softness", {"film_format_mm": 6.0, "grain_softness_um": 16.0, "wide": True}, 3000),
           ("the micro-structure, Super 8", {"film_format_mm": 3.0}, 6000),
           ("the micro-structure under Softness", {"film_format_mm": 3.0, "grain_softness_um": 6.0, "wide": True}, 6000)]
# A grain-only edit and back on one session, which restores the negative from before its grain: the picture it was, every
# byte. (2.5.0 was 1 code off in 0.35 % of the values at the defaults; hdr_bypass_checks.py asks with halation off.)
BACK = [("plain grain", {}), ("plain grain, halation off", {"halation_active": False}), ("plain grain under a film edge", {"overscan_active": True}),
        ("0.8 of the grain", {"grain_amount": 0.8}), ("one layer", {"grain_sublayers_active": False}), ("dye clouds", {"film_format_mm": 3.0}),
        ("Softness", {"grain_softness_um": 16.0, "film_format_mm": 10.0}), ("a steep curve", SLIDE)]
# A region of the frame against the frame (`region_checks.py`'s bar: 1 code), for the grain it has no case of.
REGIONS = [("dye clouds", {"film_format_mm": 6.0, "grain_amount": 0.8}), ("wide Softness", {"film_format_mm": 6.0, "grain_softness_um": 16.0}),
           ("the micro-structure", {"film_format_mm": 3.0}), ("a steep curve", {**SLIDE, "film_format_mm": 12.0}),
           ("no couplers", {"dir_couplers_active": False, "lens_blur_um": 20.0})]


def render(engine, img, params, nodes=()):
    for name in (*NODES, "SPK_GRAIN_REJECTION"):
        os.environ.pop(name, None)
    for name in nodes:
        os.environ[name] = "1"
    try:
        with engine.open(img, {**BASE, **params}) as s:
            out = s.render("full")[0][..., :3].astype(np.int32)
            return out, sorted(k for k in s.progress()["node_times"] if k.startswith("filming."))
    finally:
        for name in (*NODES, "SPK_GRAIN_REJECTION"):
            os.environ.pop(name, None)


def moments(field):
    """Of a flat field, a channel: mean, spread, skew, and its correlation with the pixel beside, below and two along."""
    f = field.reshape(-1, field.shape[-2], 3).astype(np.float64)
    m = f.mean((0, 1))
    d = f - m
    s = np.sqrt((d ** 2).mean((0, 1)))
    s = np.maximum(s, 1e-9)
    alike = [(a * b).mean((0, 1)) / s ** 2 for a, b in ((d[:, 1:], d[:, :-1]), (d[1:], d[:-1]), (d[:, 2:], d[:, :-2]))]
    return m, s, (d ** 3).mean((0, 1)) / s ** 3, np.array(alike)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    only = ap.parse_args().only
    os.environ["SPEKTRALAB_NODE_TIMINGS"] = "1"
    failures = 0
    lamps = scene(2400, 1600)
    with spk_ctypes.Engine() as engine:
        for name, params in CASES:
            if only not in name:
                continue
            params = dict(params)
            img = np.minimum(lamps, params.pop("clip", np.inf)).astype(np.float32)
            direct, ran = render(engine, img, params)
            off = render(engine, img, {**params, "exposure_compensation_ev": 0.003} if params.get("scan_film")
                         else {**params, "print_exposure": 1.002})[0]
            took = "filming.direct" in ran and len(ran) == 1
            failures += not took
            if not took:
                print(f"FAIL  {name}: ran the nodes -- {', '.join(ran)}")
            for what, nodes, worst in (("the film pass", NODES[:1], PASS), ("all of it, the blurs too", NODES, WORST)):
                want = render(engine, img, params, nodes)[0]
                d, e = np.abs(direct - want), np.abs(off - want)
                good = d.max() <= worst and d.mean() <= MEAN
                seen = e.max() > worst or e.mean() > MEAN
                failures += (not good) + (not seen)
                print(f"{'ok  ' if good and seen else 'FAIL'}  {name}: {what} is its nodes -- mean {d.mean():.3f}, "
                      f"worst {d.max()} of 65535; 0.2 % off reads {e.mean():.2f}, {e.max()}{'' if seen else ' AND PASSES'}")
        for name, params, w in SPREADS:
            if only not in name:
                continue
            # A blur of 8 to 12 px leaves one sample in some 1,500 pixels: taller fields, and the bars its sampling error needs.
            params = dict(params)
            wide = params.pop("wide", False)
            levels, rows, more = (0.02, 0.18, 1.2), 1024 if wide else 256, 1.12 if wide else 1.06
            bars = (0.08, 0.05, 0.15, 0.03) if wide else (0.02, 0.03, 0.1, 0.03)
            flat = np.repeat(np.array(levels, np.float32), rows)[:, None, None] * np.ones((1, w, 3), np.float32)
            wire = {**SLIDE, **GRAIN, "film_stock": "kodak_portra_400", "halation_active": False, "dir_couplers_active": False,
                    "output_cctf_encoding": False, **params}
            got, ran = render(engine, flat, wire)
            want = render(engine, flat, wire, (NODES[0], "SPK_GRAIN_REJECTION"))[0]
            took = ran == ["filming.direct"]
            off = render(engine, flat, {**wire, "grain_amount": more * wire.get("grain_amount", 1.0)})[0]
            worst, seen = [0.0] * 4, False
            for i in range(len(levels)):
                cut = np.s_[rows * i + 64:rows * (i + 1) - 64, 64:-64]
                a, b, c = moments(got[cut]), moments(want[cut]), moments(off[cut])
                far = lambda p, q: (np.abs(p[0] - q[0]) / q[1], np.abs(p[1] / q[1] - 1.0), np.abs(p[2] - q[2]), np.abs(p[3] - q[3]))
                worst = [max(x, float(y.max())) for x, y in zip(worst, far(a, b))]
                seen |= bool((far(c, b)[1] > bars[1]).any())
            good = took and seen and all(x <= y for x, y in zip(worst, bars))
            failures += not good
            print(f"{'ok  ' if good else 'FAIL'}  {name}: the nodes' own distribution -- mean within {worst[0]:.4f} of the spread, spread "
                  f"{100 * worst[1]:.2f} %, skew {worst[2]:.3f}, neighbours {worst[3]:.4f}{'' if seen else '; MORE GRAIN PASSES'}"
                  f"{'' if took else '; ran ' + ', '.join(ran)}")
        os.environ["SPK_CHECKPOINT_TEST_FORCE_ADMISSION"] = "1"     # a frame this small is under what is worth keeping
        for name, params in BACK:
            if only not in f"{name}, edited and back":
                continue
            own = params.get("grain_amount", 1.0)
            with engine.open(lamps[:800, :1200], {**BASE, **PAIR, **GRAIN, **params}) as s:
                first = s.render("full")[0].astype(np.int32)
                worst, moved, ran = 0, 0, set()
                for amount in (0.9, own, 0.6, own):
                    s.set_params({"grain_amount": amount})
                    again = np.abs(s.render("full")[0].astype(np.int32) - first).max()
                    worst, moved = (max(worst, int(again)), moved) if amount == own else (worst, max(moved, int(again)))
                    ran = {k for k in s.progress()["node_times"] if k.startswith("filming.")}
            good = worst == 0 and moved > 257 and ran == {"filming.direct"}      # the last one is the restored negative's
            failures += not good
            print(f"{'ok  ' if good else 'FAIL'}  {name}, edited and back: the picture it was -- worst {worst} of 65535 (edited {moved}; ran {', '.join(sorted(ran))})")
        os.environ.pop("SPK_CHECKPOINT_TEST_FORCE_ADMISSION")
        declare(engine._lib)
        frame = np.ascontiguousarray(lamps[:1200, :2400])
        frame = np.concatenate([frame, frame[:, :2400]], axis=1) if any(only in r[0] for r in REGIONS) else frame
        for name, params in REGIONS:
            if only not in name:
                continue
            wire = {**BASE, **PAIR, **GRAIN, "grain_seed": 0, **params}
            h, w = frame.shape[:2]
            with engine.open(frame, wire) as planner:
                whole = region_render(engine, planner, frame, wire, (0, 0, w, h))[0][..., :3].astype(np.int32)
                worst = 0
                for _, x, y, kw, kh in places(w, h):
                    part = region_render(engine, planner, frame, wire, (x, y, kw, kh))[0][..., :3].astype(np.int32)
                    worst = max(worst, int(np.abs(part - whole[y:y + kh, x:x + kw]).max()))
            failures += worst > 1
            print(f"{'ok  ' if worst <= 1 else 'FAIL'}  {name}: a region is the frame's own pixels -- worst {worst} of 65535 in four places")
    print(f"\n{failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
