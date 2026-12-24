#!/usr/bin/env python3
"""The passes against the nodes they stand for (film_direct.cpp, print_direct.cpp, pyramid.cpp).

A render takes the direct passes where they can hold it; SPK_FILM_NODES, SPK_PRINT_NODES and SPK_BLUR_EXACT ask for the
nodes and the full-size recursion instead. Both are the same arithmetic but for tables and coarse grids whose error is
measured here, in codes of 65,535, grain and glare off (their draws are another realisation of one distribution):

  - the film pass, and the print pass, each against its nodes: at most PASS codes anywhere;
  - everything against everything, the blurs included: a mean under MEAN and nothing past WORST.

Each comparison is made a second time against a render whose print exposure is 0.2 % off, and must fail: a check that
cannot tell those apart could not see a wrong table either.

    python3 engine/tests/direct_pass_checks.py
"""
from __future__ import annotations

import os
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import spk_ctypes  # noqa: E402
from region_checks import scene  # noqa: E402

PASS, MEAN, WORST = 8, 1.0, 257
OFF = {"auto_exposure": False, "grain_active": False, "glare_active": False}
CASES = [("a table pair", {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura"}),
         ("an optical pair", {"film_stock": "kodak_portra_400", "print_stock": "kodak_supra_endura"}),
         ("a hue pair", {"film_stock": "kodak_portra_400", "print_stock": "kodak_ultra_endura"}),
         ("a print film", {"film_stock": "kodak_vision3_500t", "print_stock": "kodak_2383"}),
         ("a slide", {"film_stock": "fujifilm_provia_100f", "scan_film": True}),
         ("exposed two stops", {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura",
                                "exposure_compensation_ev": 2.0})]
NODES = ("SPK_FILM_NODES", "SPK_PRINT_NODES", "SPK_BLUR_EXACT")


def render(engine, img, params, nodes=()):
    for name in NODES:
        os.environ.pop(name, None)
    for name in nodes:
        os.environ[name] = "1"
    try:
        with engine.open(img, {**OFF, **params}) as s:
            return s.render("full")[0][..., :3].astype(np.int32)
    finally:
        for name in NODES:
            os.environ.pop(name, None)


def main() -> int:
    failures = 0
    img = scene(2400, 1600)
    with spk_ctypes.Engine() as engine:
        for name, params in CASES:
            direct = render(engine, img, params)
            off = render(engine, img, {**params, "exposure_compensation_ev": params.get("exposure_compensation_ev", 0.0) + 0.003}
                         if params.get("scan_film") else {**params, "print_exposure": 1.002})
            for what, nodes, worst, mean in (("the film pass", NODES[:1], PASS, MEAN), ("the print pass", NODES[1:2], PASS, MEAN),
                                             ("all of it, the blurs too", NODES, WORST, MEAN)):
                want = render(engine, img, params, nodes)
                d, e = np.abs(direct - want), np.abs(off - want)
                good = d.max() <= worst and d.mean() <= mean
                seen = e.max() > worst or e.mean() > mean
                failures += (not good) + (not seen)
                print(f"{'ok  ' if good and seen else 'FAIL'}  {name}: {what} is its nodes -- mean {d.mean():.3f}, "
                      f"worst {d.max()} of 65535; 0.2 % off reads {e.mean():.2f}, {e.max()}{'' if seen else ' AND PASSES'}")
    print(f"\n{failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
