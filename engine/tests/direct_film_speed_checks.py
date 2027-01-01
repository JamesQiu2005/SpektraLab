#!/usr/bin/env python3
"""What the film's passes fuse, approximate and keep (film_direct.cpp, pyramid.cpp), at the pitches where they do.

`direct_pass_checks.py` holds the passes to their nodes on 2,400 px of 36 mm film, where a pixel is wide and the scatter's
Gaussians are all small ones. A photograph's own pixels take other kernels: halation in one half-size sum, the bounces made
from it at quarter size, the grain's blur in the develop's tile. So here the frame is cut from 10.5 and 14.4 mm of film,
which is the pitch of 45 and 24 MP, and per case:

  - the render takes those kernels, by their names in SPK_GPU_TRACE, and none of the full-size blurs';
  - the film pass against its nodes, grain and glare off: at most PASS codes of 65,535 anywhere, a mean under MEAN;
  - the same comparison against a render 0.2 % off, which must fail.

At 45 MP itself, that and the frame's last rows against the exact recursion, neither worse than 2.5.0 had them.

And the exposure plane a session keeps for the sliders past the halation (`SetupCache::exposed`): each edit of a run of them
is the render of a session opened with it, every byte, grain on; the exposure slider's third render makes no exposure; and
the edits that change the light are ones a stale plane would show in. With a film edge round the
picture, what is laid on the exposure is changed and changed back.

    python3 engine/tests/direct_film_speed_checks.py [--library DYLIB]
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from pathlib import Path
from unittest.mock import patch

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import spk_ctypes  # noqa: E402
from direct_pass_checks import MEAN, NODES, OFF, PASS, render  # noqa: E402
from region_checks import scene  # noqa: E402

PORTRA = {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura"}
CASES = [("45 MP's pitch", {**PORTRA, "film_format_mm": 10.5}),
         ("24 MP's pitch", {**PORTRA, "film_format_mm": 14.4}),
         ("45 MP's, two stops over", {**PORTRA, "film_format_mm": 10.5, "exposure_compensation_ev": 2.0}),
         ("45 MP's, three times the halation", {**PORTRA, "film_format_mm": 10.5, "halation_amount": 3.0}),
         ("a print film at 45 MP's", {"film_stock": "kodak_vision3_500t", "print_stock": "kodak_2383", "film_format_mm": 10.5}),        # 9 in 2.5.0 as well
         ("the same on Crystal Archive", {"film_stock": "kodak_vision3_500t", "print_stock": "fujifilm_crystal_archive_typeii", "film_format_mm": 10.5}),
         ("45 MP's on Endura Premier", {"film_stock": "kodak_portra_400", "print_stock": "kodak_endura_premier", "film_format_mm": 10.5}),
         ("a print film at 24 MP's", {"film_stock": "kodak_vision3_500t", "print_stock": "kodak_2383", "film_format_mm": 14.4}),
         ("a slide at 45 MP's", {"film_stock": "fujifilm_provia_100f", "scan_film": True, "film_format_mm": 10.5}),
         ("no anti-halation layer", {**PORTRA, "film_format_mm": 10.5, "antihalation_removed": True, "halation_headroom_ev": 0.0})]
FUSED = {"spk_pyr_two", "spk_film_develop_pcg"}                   # with the grain on, at 0.8 of it
# At a photograph's own size, whole: the film pass's worst, and the last 40 rows' and columns' against the exact recursion,
# as 2.5.0 has them. (Its 1,437 is far past 257 and older than these passes: a lamp cut by the frame's edge.)
WHOLE = [("Portra 400, 45 MP", {**PORTRA}, PASS, (1437, 579)),
         ("500T at its small gauge, 45 MP", {"film_stock": "kodak_vision3_500t", "print_stock": "kodak_2383", "film_format_mm": 10.5}, 9, (225, 200)),
         ("Portra 400 on 14.4 mm, 45 MP", {**PORTRA, "film_format_mm": 14.4}, PASS, (339, 238))]
EDGE = {"overscan_active": True, "overscan_format": "135", "halation_active": True}
# What is laid on the exposure, changed and changed back. Every one is on the wire, and so in the key by being there: the
# rows are for the day one is not.
LAID = [{"exposure_compensation_ev": 1.0}, {"overscan_frame_seed": 7}, {"leak_kind": "band"}, {"date_imprint_active": True, "date_imprint_text": "'98 7 14"},
        {"halation_boost_ev": 1.5}, {"lens_blur_um": 20.0}, {"overscan_active": False}]
FULL = {"spk_pyr_finish", "spk_small_sum", "spk_film_grain_blur", "spk_sep_fir", "spk_iir_df"}
EDITS = [{"exposure_compensation_ev": 0.3}, {"exposure_compensation_ev": 0.6}, {"dir_couplers_amount": 1.4}, {"halation_amount": 2.0},
         {"exposure_compensation_ev": -0.5}, {"film_format_mm": 12.0}, {"dir_couplers_amount": 0.5}, {"exposure_compensation_ev": 0.1},
         {"film_stock": "kodak_portra_160"}, {"exposure_compensation_ev": 0.2}, {"geometry_flip_h": True}, {"exposure_compensation_ev": 0.4}]
LIGHT = ("halation_amount", "film_format_mm", "film_stock", "geometry_flip_h")


def traced(params: dict, edits: list, size=(1200, 800)) -> list[set]:
    """The kernels of each render: of the session as opened, then of each edit."""
    out = subprocess.run([sys.executable, __file__, "--trace", repr((params, edits, size))], capture_output=True, text=True,
                         env={**os.environ, "SPK_GPU_TRACE": "1"})
    if out.returncode:
        raise RuntimeError(out.stderr[-2000:])
    return [set(re.findall(r"\[gpu\] (\S+)", part)) for part in out.stderr.split("[render]")[1:]]


def trace(params: dict, edits: list, size=(1200, 800)) -> None:
    img = scene(*size)
    with spk_ctypes.Engine() as engine, engine.open(img, {**OFF, "grain_active": True, "grain_amount": 0.8, **params}) as s:
        for edit in [{}, *edits]:
            if edit:
                s.set_params(edit)
            print("[render]", file=sys.stderr, flush=True)
            s.render("full")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--library")
    ap.add_argument("--trace", help=argparse.SUPPRESS)
    ap.add_argument("--warm-tiles", action="store_true", help=argparse.SUPPRESS)
    args = ap.parse_args()
    if args.library:
        os.environ["SPEKTRALAB_ENGINE_LIBRARY"] = args.library
    if args.warm_tiles:
        with spk_ctypes.Engine() as engine:
            engine.warm_up("kodak_portra_800", "kodak_portra_endura")
            print("[warmed]", file=sys.stderr, flush=True)
            render(engine, scene(1199, 799), {**PORTRA, "film_format_mm": 6.0, "grain_active": True,
                                             "grain_softness_um": 6.0, "grain_seed": 11})
        return 0
    if args.trace:
        trace(*eval(args.trace))  # noqa: S307  its own argument, from `traced`
        return 0
    failures = 0

    def say(good: bool, text: str) -> None:
        nonlocal failures
        failures += not good
        print(f"{'ok  ' if good else 'FAIL'}  {text}")

    # #224: an M2 on macOS 14 refused a 24x24 scatter group while exporting
    # Portra 800 at 3392x5088. Keep the pitch but use partial tiles on both axes.
    warm = subprocess.run([sys.executable, __file__, "--warm-tiles"], check=True, capture_output=True, text=True,
                          env={**os.environ, "SPK_FILM_SMALL_TILES": "1", "SPK_METAL_PIPELINE_LOG": "1"})
    startup, first_frame = warm.stderr.split("[warmed]")
    compiled = re.findall(r"\[metal\] pipeline (\S+).* max_threads=(\d+)", startup)
    expected_tiles = {f"spk_film_scatter_{r}p_16" for r in (3, 4, 8, 9)}
    expected_tiles.update(f"spk_film_grain_visit_{r}_16" for r in ("2", "3", "5", "2s", "3s", "5s"))
    say(expected_tiles <= {name for name, limit in compiled if int(limit) > 0},
        "startup checks every compact scatter and grain pipeline before the first limited export")
    say(len(compiled) == len({name for name, _ in compiled}) and
        not re.search(r"\[metal\] pipeline spk_film_(scatter|grain_visit)_", first_frame),
        "the first frame reuses the warmed film pipelines")
    sample = scene(799, 1199)
    for radius, mm in [(8, 35.0 * 1200 / 5088), (3, 5.4), (4, 5.0), (9, 6.0)]:
        params = {"film_stock": "kodak_portra_800", "print_stock": "kodak_portra_endura",
                  "film_format_mm": mm * 1199 / 1200}
        with spk_ctypes.Engine() as engine:
            normal = render(engine, sample, params)
        for cap, side in [("1", 16), ("128", 8)]:
            with patch.dict(os.environ, {"SPK_FILM_SMALL_TILES": cap}):
                took = traced({**params, "film_format_mm": mm}, [])[0]
                kernel = f"spk_film_scatter_{radius}p_{side}"
                say(kernel in took, f"limited group uses the {side}x{side} radius-{radius} scatter")
                with spk_ctypes.Engine() as engine:
                    compact = render(engine, sample, params)
                say(np.array_equal(normal, compact), f"{kernel}: partial tiles match full")

    # Isolate grain so that a change of scatter path cannot hide a missing pixel
    # or an altered random draw. Couplers off keeps even a plain grain in its own pass.
    for suffix, mm, soft in [("2", 6.0, 0.0), ("3", 6.0, 5.0), ("5", 6.0, 6.0),
                             ("3s", 4.0, 1.0), ("5s", 3.02, 2.0), ("2s", 3.0, 6.0)]:
        # The micro-structure under a wide blur needs a finer pitch than 3 mm on 1200 px.
        grain_sample = scene(6001, 229) if suffix == "2s" else sample
        params = {**PORTRA, "grain_active": True, "grain_seed": 11, "grain_amount": 0.7,
                  "grain_softness_um": soft, "film_format_mm": mm,
                  "halation_active": False, "dir_couplers_active": False}
        with spk_ctypes.Engine() as engine:
            normal = render(engine, grain_sample, params)
        for cap, side in [("1", 16), ("128", 8)]:
            with patch.dict(os.environ, {"SPK_FILM_SMALL_TILES": cap}):
                took = traced(params, [], grain_sample.shape[1::-1])[0]
                with spk_ctypes.Engine() as engine:
                    limited = render(engine, grain_sample, params)
                kernel = f"spk_film_grain_visit_{suffix}_{side}"
                say(kernel in took and np.array_equal(normal, limited),
                    f"{kernel}: seeded grain, including both partial edges, every byte")

    img = scene(2400, 1600)
    with spk_ctypes.Engine() as engine:
        for name, params in CASES:
            pixels = 1200 / 2400                        # the trace's frame is half of this one, at the same pitch
            took = traced({**params, "film_format_mm": params["film_format_mm"] * pixels}, [])[0]
            want = set(FUSED)
            full = {k for k in took if any(k.startswith(f) for f in FULL)}
            if "antihalation_removed" in params:        # its bounces are their own sum
                want = {"spk_film_develop_bcg"}
            if params.get("scan_film"):                 # and a slide's coupler curve has knots in its cells
                want = {"spk_pyr_two", "spk_film_develop_pcgn"}
            say(want <= took and not full, f"{name}: takes {', '.join(sorted(want))}"
                + (f" -- NOT {', '.join(sorted(want - took))}" if want - took else "") + (f" -- AND {', '.join(sorted(full))}" if full else ""))
            direct = render(engine, img, params)
            nodes = render(engine, img, params, NODES[:1])
            off = render(engine, img, {**params, "exposure_compensation_ev": 0.003} if params.get("scan_film")
                         else {**params, "print_exposure": 1.002})
            d, e = np.abs(direct - nodes), np.abs(off - nodes)
            seen = e.max() > PASS or e.mean() > MEAN
            worst = 9 if name == "a print film at 45 MP's" else PASS
            say(d.max() <= worst and d.mean() <= MEAN and seen,
                f"{name}: the film pass is its nodes -- mean {d.mean():.3f}, worst {d.max()} of 65535; 0.2 % off reads "
                f"{e.mean():.2f}, {e.max()}{'' if seen else ' AND PASSES'}")

        small = scene(1200, 800)
        wire = {**OFF, "grain_active": True, "grain_seed": 77, **PORTRA}
        with engine.open(small, wire) as s:
            before = s.render("full")[0]
            for edit in EDITS:
                s.set_params(edit)
                wire.update(edit)
                got = s.render("full")[0]
                with engine.open(small, wire) as fresh:
                    want = fresh.render("full")[0]
                light = next(iter(edit)) in LIGHT
                say(np.array_equal(got, want) and (not light or not np.array_equal(got, before)),
                    f"kept light, {edit}: a fresh session's render, every byte{', and not the last one' if light else ''}")
                before = got
        laid = {**OFF, "grain_active": True, "grain_seed": 77, **PORTRA, **EDGE}
        with engine.open(small, laid) as s:
            base = s.get_params()
            first = s.render("full")[0]
            for amount in (1.2, 1.4, base["dir_couplers_amount"]):      # the light is kept from the second on
                s.set_params({"dir_couplers_amount": amount})
                back = s.render("full")[0]
            say(np.array_equal(back, first), "a film edge, the couplers and back: the first render, every byte")
            for edit in LAID:
                s.set_params(edit)
                there = s.render("full")[0]
                with engine.open(small, {**laid, **edit}) as fresh:
                    want = fresh.render("full")[0]
                s.set_params({k: base[k] for k in edit})
                back = s.render("full")[0]
                say(there.shape != first.shape or not np.array_equal(there, first), f"a film edge, {edit}: another picture")
                say(np.array_equal(there, want) and np.array_equal(back, first), f"a film edge, {edit} and back: a fresh session's, then the first, every byte")

        big = scene(8256, 5504)
        for name, params, worst, edges in WHOLE:
            direct = render(engine, big, params)
            d = np.abs(direct - render(engine, big, params, NODES[:1]))
            say(d.max() <= worst and d.mean() <= MEAN, f"{name}: the film pass is its nodes -- mean {d.mean():.3f}, worst {d.max()} of 65535 (at most {worst})")
            d = np.abs(direct - render(engine, big, params, NODES))
            got = int(d[-40:].max()), int(d[:, -40:].max())
            say(got[0] <= edges[0] and got[1] <= edges[1], f"{name}: the frame's end is no further from the recursion's than 2.5.0's -- bottom {got[0]} "
                f"({edges[0]}), right {got[1]} ({edges[1]}); mean {d.mean():.3f}")

    runs = traced(PORTRA, EDITS[:3] + [{"halation_amount": 2.0}])
    made = [any(k.startswith("spk_film_expose") for k in run) for run in runs]
    say(made == [True, True, False, False, True],
        f"the exposure is made for the opening, the first edit (which keeps it) and the halation, not between: {made}")
    print(f"\n{failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
