#!/usr/bin/env python3
"""The print read from tables (print_direct.cpp: `spk_print_read_*`), against the nodes it stands for.

`direct_pass_checks.py` holds the direct passes to their nodes for the pairs a frame usually has. This adds what the
tables of the print brought with them:

  - each kind of print is really printed by the kernel meant for it (`SPK_GPU_TRACE` names every dispatch): red against
    2.5.0, which has none of them;
  - each is its nodes, at most PASS codes of 65,535 anywhere, and a print 0.2 % off is not;
  - the veil, which is drawn on a square and read from random places in it: its mean, its spread and the correlation of
    neighbours are the node's, over a flat field, and it has no period of the square.

    python3 engine/tests/direct_print_speed_checks.py [--dylib path]
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import tempfile
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import spk_ctypes  # noqa: E402
from bw_checks import ENGINE, overlay  # noqa: E402
from direct_pass_checks import MEAN, NODES, PASS, render  # noqa: E402
from region_checks import scene  # noqa: E402

GRADE = json.loads((ENGINE / "resources_product" / "paper_grades.json").read_text())["grades"]["2"]
SRGB = {"output_color_space": "sRGB"}
EDGE = {"overscan_active": True, "overscan_format": "135"}
MASK = {"contrast_mask_active": True, "contrast_mask_highlights": 1.0}
CASES = [
    ("a table pair", "spk_print_read_table", {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura"}, {}),
    ("a table pair in sRGB", "spk_print_read_table", {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura", **SRGB}, {}),
    ("a table pair, dark", "spk_print_read_table", {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura", "exposure_compensation_ev": -3.0}, {}),
    ("a table pair, printed light", "spk_print_read_table", {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura", "print_exposure": 0.6}, {}),
    ("an optical pair, no hue", "spk_print_read_hue", {"film_stock": "kodak_portra_400", "print_stock": "kodak_supra_endura"}, {"SPK_NEGATIVE_HUE": "0"}),
    ("black and white", "spk_print_read_optical", {"film_stock": "kodak_tri_x_400", "print_stock": "ilford_multigrade_iv_rc", "c_filter_neutral": 0.0, **GRADE}, {}),
    ("a hue pair", "spk_print_read_hue", {"film_stock": "kodak_portra_400", "print_stock": "kodak_supra_endura"}, {}),
    ("a hue pair in sRGB", "spk_print_read_hue", {"film_stock": "kodak_portra_400", "print_stock": "kodak_ultra_endura", **SRGB}, {}),
    ("a slide", "spk_print_read_scan", {"film_stock": "fujifilm_provia_100f", "scan_film": True}, {}),
    ("a slide in sRGB", "spk_print_read_scan", {"film_stock": "fujifilm_velvia_100", "scan_film": True, **SRGB}, {}),
    # The prints that ask for more, each of which could be left on `spk_print_xyz` without a picture saying so.
    ("a film edge", "spk_print_read_table_canvas", {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura", **EDGE}, {}),
    ("a hue pair's film edge", "spk_print_read_hue_canvas", {"film_stock": "kodak_portra_400", "print_stock": "kodak_supra_endura", **EDGE}, {}),
    ("a slide's film edge", "spk_print_read_scan_canvas", {"film_stock": "fujifilm_provia_100f", "scan_film": True, **EDGE}, {}),
    ("a contrast mask", "spk_print_read_hue_mask", {"film_stock": "kodak_portra_400", "print_stock": "kodak_supra_endura", **MASK}, {}),
    ("a contrast mask under a film edge", "spk_print_read_hue_mask_canvas", {"film_stock": "kodak_portra_400", "print_stock": "kodak_supra_endura", **MASK, **EDGE}, {}),
    ("a scanner's blur", "spk_print_read_table", {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura", "scanner_lens_blur": 1.2}, {}),
    ("Extended Dynamic Range", "spk_print_read_table", {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura", "extended_dynamic_range": True}, {}),
]


def dispatched(run) -> str:
    """What `run` wrote to stderr, where an engine made under SPK_GPU_TRACE names its kernels."""
    sys.stderr.flush()
    kept = os.dup(2)
    with tempfile.TemporaryFile() as f:
        os.dup2(f.fileno(), 2)
        try:
            run()
        finally:
            os.dup2(kept, 2)
            os.close(kept)
        f.seek(0)
        return f.read().decode(errors="replace")


def veil(engine, nodes):
    """A flat grey's print with the veil, less itself without: 2048 x 1536, the green."""
    img = np.full((1536, 2048, 3), 0.02, np.float32)
    base = {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura", "glare_amount": 20.0}
    flat = render(engine, img, base, nodes)[..., 1]
    return (render(engine, img, {**base, "glare_active": True}, nodes)[..., 1] - flat).astype(np.float64)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dylib", type=Path, default=None)
    a = ap.parse_args()
    failures = 0

    def check(good, text):
        nonlocal failures
        failures += not good
        print(f"{'ok  ' if good else 'FAIL'}  {text}", flush=True)

    img = scene(2000, 1341)              # the 135 gate's shape, for the film edges
    with tempfile.TemporaryDirectory() as tmp:
        res = overlay(tmp)
        os.environ["SPK_GPU_TRACE"] = "1"
        with spk_ctypes.Engine(dylib=a.dylib, resources=res) as traced:
            for name, kernel, params, env in CASES:
                os.environ.update(env)
                said = dispatched(lambda: render(traced, img[:268, :400].copy(), params))
                for k in env:
                    os.environ.pop(k)
                check(f"{kernel} " in said and "spk_print_xyz" not in said, f"{name}: printed by {kernel}")
        os.environ.pop("SPK_GPU_TRACE")
        with spk_ctypes.Engine(dylib=a.dylib, resources=res) as engine:
            for name, _, params, env in CASES:
                os.environ.update(env)
                want = render(engine, img, params, NODES[1:2])
                d = np.abs(render(engine, img, params) - want)
                near = {"exposure_compensation_ev": 0.003} if params.get("scan_film") else {"print_exposure": params.get("print_exposure", 1.0) * 1.002}
                e = np.abs(render(engine, img, {**params, **near}) - want)
                for k in env:
                    os.environ.pop(k)
                seen = e.max() > PASS or e.mean() > MEAN
                check(d.max() <= PASS and d.mean() <= MEAN and seen, f"{name}: is its nodes -- mean {d.mean():.3f}, worst {d.max()} of 65535; "
                      f"0.2 % off reads {e.mean():.2f}, {e.max()}{'' if seen else ' AND PASSES'}")
            got, node = veil(engine, ()), veil(engine, NODES[1:2])
            stats = [(v.mean(), v.std(), np.corrcoef(v[:, 1:].ravel(), v[:, :-1].ravel())[0, 1], np.corrcoef(v[1:].ravel(), v[:-1].ravel())[0, 1]) for v in (got, node)]
            (m, s, x, y), (nm, ns, nx, ny) = stats
            check(abs(m / nm - 1) < 0.01 and abs(s / ns - 1) < 0.02 and abs(x - nx) < 0.02 and abs(y - ny) < 0.02,
                  f"the veil: mean {m:.1f} (the node's {nm:.1f}), spread {s:.1f} ({ns:.1f}), a neighbour's correlation {x:.3f} {y:.3f} ({nx:.3f} {ny:.3f})")
            period = max(abs(np.corrcoef(got[:, 512:].ravel(), got[:, :-512].ravel())[0, 1]), abs(np.corrcoef(got[512:].ravel(), got[:-512].ravel())[0, 1]))
            with engine.open(np.full((1536, 2048, 3), 0.02, np.float32), {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura", "glare_amount": 20.0,
                                                                         "grain_active": False, "auto_exposure": False}) as s:
                one, other = (s.render("full", reprint=r)[0][..., 1].astype(np.float64) for r in (False, True))
            same = abs(np.corrcoef(one.ravel(), other.ravel())[0, 1])
            check(period < 0.02 and same < 0.02, f"the veil: one square's correlation with the next {period:.4f}, one print's with another {same:.4f}")
    print(f"\n{failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
