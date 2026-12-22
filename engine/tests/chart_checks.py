#!/usr/bin/env python3
"""A generated colour chart through the engine, held to the prints it made when the engine was last proven.

    python3 engine/tests/chart_checks.py [--dylib PATH]      # the check
    python3 engine/tests/chart_checks.py --bake              # write the reference again (see below)

Needs only `build.sh dylib` and numpy: no picture, no Python reference, nothing of one Mac's. This is what lets anyone
who changes the engine see that its colour has not moved. The parity harnesses (`parity_*.py`) still say whether the
engine is *right*, against spektrafilm's own code; they need its checkout, and this does not replace them.

The chart is made here: the 24 patches of a colour checker (published sRGB values, made linear), a grey ramp from -6 to
+4 stops about mid-grey, and twelve saturated hues. Grain, glare, halation and the meter are off, so a patch is flat and
its mean is the tone and colour path alone. Each film below prints on its paper, or is scanned where it is a slide.

  chart      every patch of every pair within BAR of the reference (`fixtures/chart_reference.json`).
  repeat     the same chart twice is the same picture, to the bit.
  sensitive  the same chart 1/50 stop brighter must be *outside* BAR on every pair, or the bar could not see a change.
  flat       a patch's own spread is under a code of 255: the mean is of a flat field.

**Baking.** Only when a change is meant to move the colour, and only with the parity harnesses green on the same engine
(`app/SpektraLab/tools/gate/engine_check.sh` with SPEKTRALAB_REFERENCE_ROOT). Say why in the commit.
"""
from __future__ import annotations

import argparse
import json
import sys
import tempfile
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import spk_ctypes as spk  # noqa: E402
from portra_nc_vc_checks import overlay  # noqa: E402  (the product's profiles over engine/resources)

REFERENCE = Path(__file__).resolve().parent / "fixtures" / "chart_reference.json"
# Of 255. The engine is float32 on the GPU: one Mac repeats to the bit, and two GPU families differ in the last digits
# (the parity bar is 3e-5 of the output, 0.008 of 255). 0.10 leaves an order of magnitude for that, and 1/50 of a stop
# is still over it on every pair (the `sensitive` case).
BAR = 0.10
NUDGE_EV = 0.02
PATCH, COLUMNS = 24, 12

QUIET = {"grain_active": False, "glare_active": False, "halation_active": False, "auto_exposure": False,
         "input_cctf_decoding": False, "input_color_space": "sRGB", "output_color_space": "sRGB",
         "output_cctf_encoding": True}
# One of each path: the catalogued pair (its print table), an optical print, a Fuji pair, a cine print, black and white,
# and a slide scanned.
PAIRS = {
    "Portra 400 on Portra Endura": {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura"},
    "Gold 200 on Supra Endura": {"film_stock": "kodak_gold_200", "print_stock": "kodak_supra_endura"},
    "Pro 400H on Crystal Archive": {"film_stock": "fujifilm_pro_400h", "print_stock": "fujifilm_crystal_archive_typeii"},
    "Vision3 250D on 2383": {"film_stock": "kodak_vision3_250d", "print_stock": "kodak_2383"},
    "Tri-X 400 on Multigrade": {"film_stock": "kodak_tri_x_400", "print_stock": "ilford_multigrade_iv_rc"},
    "Provia 100F, scanned": {"film_stock": "fujifilm_provia_100f", "scan_film": True},
}
# The classic 24-patch checker, sRGB 8-bit.
CHECKER = [(115, 82, 68), (194, 150, 130), (98, 122, 157), (87, 108, 67), (133, 128, 177), (103, 189, 170),
           (214, 126, 44), (80, 91, 166), (193, 90, 99), (94, 60, 108), (157, 188, 64), (224, 163, 46),
           (56, 61, 150), (70, 148, 73), (175, 54, 60), (231, 199, 31), (187, 86, 149), (8, 133, 161),
           (243, 243, 242), (200, 200, 200), (160, 160, 160), (122, 122, 121), (85, 85, 85), (52, 52, 52)]


def colours() -> np.ndarray:
    v = np.array(CHECKER, float) / 255.0
    checker = np.where(v <= 0.04045, v / 12.92, ((v + 0.055) / 1.055) ** 2.4)
    ramp = np.repeat((0.184 * 2.0 ** np.linspace(-6, 4, 12))[:, None], 3, axis=1)
    h = np.arange(12) * 30.0
    hues = np.stack([np.clip(np.abs((h / 60.0 + o) % 6.0 - 3.0) - 1.0, 0.02, 1.0) for o in (0.0, 4.0, 2.0)], axis=1) * 0.4
    return np.concatenate([checker, ramp, hues]).astype(np.float32)


def chart() -> np.ndarray:
    c = colours()
    rows = len(c) // COLUMNS
    return np.repeat(np.repeat(c.reshape(rows, COLUMNS, 3), PATCH, axis=0), PATCH, axis=1)


def patches(rgba: np.ndarray) -> tuple[np.ndarray, float]:
    """Each patch's mean and the largest deviation inside one, of 255, its outer quarter left out."""
    v = rgba[..., :3].astype(np.float64) / 257.0
    m = PATCH // 4
    cells = [v[r * PATCH + m:(r + 1) * PATCH - m, c * PATCH + m:(c + 1) * PATCH - m].reshape(-1, 3)
             for r in range(v.shape[0] // PATCH) for c in range(COLUMNS)]
    return np.array([x.mean(0) for x in cells]), max(float(x.std(0).max()) for x in cells)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--dylib", type=Path)
    ap.add_argument("--bake", action="store_true")
    args = ap.parse_args()
    failures = 0

    def bar(ok: bool, what: str) -> None:
        nonlocal failures
        print(f"{'ok  ' if ok else 'FAIL'}  {what}")
        failures += 0 if ok else 1

    img, made = chart(), {}
    reference = {} if args.bake else json.loads(REFERENCE.read_text())["pairs"]
    with tempfile.TemporaryDirectory() as tmp:
        res = overlay(tmp)
        with (spk.Engine(library=args.dylib, resources=res) if args.dylib else spk.Engine(resources=res)) as engine:
            def render(delta: dict, ev: float = 0.0) -> np.ndarray:
                with engine.open(img * np.float32(2.0 ** ev), {**QUIET, **delta}) as s:
                    return s.render("full")[0]
            for name, delta in PAIRS.items():
                rgba = render(delta)
                got, spread = patches(rgba)
                made[name] = np.round(got, 4).tolist()
                bar(spread < 1.0, f"{name}: flat patches (largest deviation {spread:.3f} of 255)")
                bar(np.array_equal(rgba, render(delta)), f"{name}: the same chart twice is the same picture")
                want = got if args.bake else np.array(reference.get(name, np.full_like(got, np.nan)))
                off = np.abs(got - want)
                at = np.unravel_index(int(np.nanargmax(off)) if np.isfinite(off).any() else 0, off.shape)
                bar(bool((off <= BAR).all()), f"{name}: {len(got)} patches, the furthest {off[at]:.4f} of 255 from the reference"
                    f" (patch {at[0]}, {'RGB'[at[1]]}; bar {BAR})")
                nudged = np.abs(patches(render(delta, NUDGE_EV))[0] - want).max()
                bar(bool(nudged > BAR), f"{name}: {NUDGE_EV} stop brighter is seen ({nudged:.3f} of 255)")
    if args.bake and not failures:
        REFERENCE.parent.mkdir(exist_ok=True)
        lines = ",\n".join(f'  {json.dumps(k)}: {json.dumps(v)}' for k, v in made.items())
        REFERENCE.write_text('{"about": "chart_checks.py --bake: each patch\'s mean R G B, of 255", "pairs": {\n' + lines + "\n}}\n")
        print(f"baked {REFERENCE}")
    print(f"chart_checks: {failures} failures")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
