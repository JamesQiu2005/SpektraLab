#!/usr/bin/env python3
"""Grain Softness (`grain_softness_um`, carry commit 1340cae3), through the dylib.

    python3 engine/tests/grain_softness_checks.py [--dylib PATH] [--verbose]

Needs only `build.sh dylib` and numpy; no Python reference. A chart of two greys and two colours side by side, so the
frame has vertical edges, at 4.27 um a pixel (a 45 MP frame of 135), glare, halation and the meter off. Every render is
a session of its own, opened with the delta named, with the three sub-layers and with one (the two grain paths of
`Pipeline::grain_realise`; a black-and-white film always takes the second). What is checked, and how each can fail:

  repeat       the same delta twice is the same picture, byte for byte. Control: without it every identity below
               could be passing by luck or failing by noise.
  zero         `grain_softness_um: 0` is the picture of a delta without the field, byte for byte. At the engine a
               missing field already is 0, so this holds the wire's parse, and **cannot** see a field that acts at 0.
               What can: `--before DYLIB`, an engine built from before the field (1340cae3^, with its own resources
               beside it), whose picture without the field must be this engine's at 0, byte for byte. Run it when the
               grain node changes; the gate's row does not build a second engine.
  below        a softness whose sigma is under the stock's own grain blur (2 um = 0.47 px against 0.65) is the old
               path too: the field acts only where it asks for more blur than the film already has.
  grain off    with `grain_active: false` a softness of 16 um changes nothing, byte for byte.
  softer       16 um (3.75 px) moves the picture, and the grain's deviation (the grained print less the print without
               grain, in the flat interiors) keeps at most 70 % of its standard deviation.
  only grain   the picture under the grain is not blurred. A softer grain prints a slightly different mean (the print
               is not linear in density: the grain-off picture sits further the same way), so each band may move as a
               whole; what may not move is an edge. Each column's mean over every row (which averages the grain
               away), in blocks of four columns, less its band's own interior shift: under 8 of 255 everywhere. The
               bar is shown able to fire: the same measure for the whole picture blurred by the softness's sigma (a
               Gaussian over the grain-off profile, the failure this guards) is far over it.

Every bar compares two renders, or a render and a computed counterfactual, never a stored number, so none moves when a
profile is re-baked.
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from spk_test_paths import add_engine_arguments, engine_options  # noqa: E402

PITCH_UM = 4.27
H, W = 768, 1024                # W is the long edge: film_format_mm = 4.37 (the wire's floor is 3)
QUIET = {"auto_exposure": False, "glare_active": False, "halation_active": False}
SOFT_UM = 16.0
BELOW_UM = 2.0                  # 0.47 px at PITCH_UM; GrainParams::blur is 0.65 px
DEVIATION_DROP = 0.7            # the softened deviation's std at most this share of the stock's own
BLOCK = 4                       # columns averaged together for the edge measure
# Of 255. Measured 2026-11-24: 3.3 with three sub-layers. Not noise (~0.25: 13 of 255 grain over 768 x 4) but the
# bands' own mean shifts (up to ~2-3 of 255 apart on neighbours) crossing over at an edge across the softness's width,
# since the softened deviation there mixes both bands'. The failure it guards, the whole picture blurred, measures ~60.
EDGE_BAR = 8.0
EDGE_MARGIN = 16                # px kept clear of an edge when measuring a flat interior

# Four bands, left to right: a dark grey, a light grey, a skin and a sky (ProPhoto-linear, scene grey 0.184).
BANDS = [(0.184 * 2 ** -1.5,) * 3, (0.184 * 2 ** 1.0,) * 3, (0.45 * 0.41, 0.30 * 0.41, 0.20 * 0.41),
         (0.20 * 0.62, 0.30 * 0.62, 0.55 * 0.62)]
STEP = W // len(BANDS)


def chart() -> np.ndarray:
    img = np.zeros((H, W, 3), np.float32)
    for i, c in enumerate(BANDS):
        img[:, i * STEP:(i + 1) * STEP] = c
    return img


def interiors() -> list[slice]:
    return [slice(i * STEP + EDGE_MARGIN, (i + 1) * STEP - EDGE_MARGIN) for i in range(len(BANDS))]


def edge_excess(moved: np.ndarray, kept: np.ndarray) -> float:
    """Max over blocks of columns and channels of how far a column profile moved, less its band's interior shift."""
    d = moved - kept                                             # (W, 3)
    offset = np.zeros_like(d)
    for i, s in enumerate(interiors()):
        offset[i * STEP:(i + 1) * STEP] = np.median(d[s], axis=0)
    excess = (d - offset).reshape(W // BLOCK, BLOCK, 3).mean(1)
    return float(np.abs(excess).max())


def gaussian_1d(profile: np.ndarray, sigma: float) -> np.ndarray:
    """A Gaussian along the columns, edges clamped (what a whole-picture blur does to the column profile)."""
    r = int(np.ceil(4 * sigma))
    k = np.exp(-0.5 * (np.arange(-r, r + 1) / sigma) ** 2)
    k /= k.sum()
    padded = np.pad(profile, ((r, r), (0, 0)), mode="edge")
    return np.stack([np.convolve(padded[:, c], k, mode="valid") for c in range(profile.shape[1])], axis=1)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--before", type=Path, help="an engine dylib built from before the field (1340cae3^)")
    add_engine_arguments(ap)
    args = ap.parse_args()
    from spk_ctypes import Engine

    img = chart()
    base = {**QUIET, "film_format_mm": PITCH_UM * W / 1000.0}
    renders: dict[str, np.ndarray] = {}
    if args.before:
        # Its own resources: the checkout's `resources` beside the dylib's `build`.
        with Engine(library=args.before, resources=args.before.resolve().parent.parent / "resources") as old:
            for layers in (True, False):
                with old.open(img, {**base, "grain_active": True, "grain_sublayers_active": layers}) as s:
                    rgba, _ = s.render("full")
                renders[f"before{'3' if layers else '1'}"] = rgba[..., :3].astype(np.float64) / 257.0
    with Engine(**engine_options(args)) as engine:
        def render(name: str, delta: dict) -> None:
            with engine.open(img, {**base, **delta}) as s:
                rgba, _ = s.render("full")
            renders[name] = rgba[..., :3].astype(np.float64) / 257.0
        for layers in (True, False):
            tag = "3" if layers else "1"
            g = {"grain_active": True, "grain_sublayers_active": layers}
            render(f"none{tag}", g)
            render(f"again{tag}", g)
            render(f"zero{tag}", {**g, "grain_softness_um": 0.0})
            render(f"below{tag}", {**g, "grain_softness_um": BELOW_UM})
            render(f"soft{tag}", {**g, "grain_softness_um": SOFT_UM})
            render(f"off{tag}", {"grain_active": False, "grain_sublayers_active": layers})
            render(f"offsoft{tag}", {"grain_active": False, "grain_sublayers_active": layers, "grain_softness_um": SOFT_UM})

    failures = 0

    def bar(ok: bool, what: str) -> None:
        nonlocal failures
        print(f"{'ok  ' if ok else 'FAIL'}  {what}")
        failures += 0 if ok else 1

    def same(a: str, b: str) -> tuple[bool, str]:
        d = np.abs(renders[a] - renders[b])
        return bool(np.array_equal(renders[a], renders[b])), f" (max {d.max():.4f} of 255 over {int((d > 0).sum())} values)"

    sigma_px = SOFT_UM / PITCH_UM
    for tag, name in (("3", "three sub-layers"), ("1", "one layer")):
        ok, why = same(f"none{tag}", f"again{tag}")
        bar(ok, f"repeat, {name}: the same delta twice is the same picture" + ("" if ok else why))
        ok, why = same(f"none{tag}", f"zero{tag}")
        bar(ok, f"zero, {name}: softness 0 is the picture without the field" + ("" if ok else why))
        if args.before:
            ok, why = same(f"before{tag}", f"zero{tag}")
            bar(ok, f"zero, {name}: softness 0 is the engine before the field" + ("" if ok else why))
        ok, why = same(f"none{tag}", f"below{tag}")
        bar(ok, f"below, {name}: {BELOW_UM:g} um, under the stock's own blur, is the old path" + ("" if ok else why))
        ok, why = same(f"off{tag}", f"offsoft{tag}")
        bar(ok, f"grain off, {name}: {SOFT_UM:g} um changes nothing" + ("" if ok else why))

        off = renders[f"off{tag}"]
        dev = {k: np.concatenate([(renders[f"{k}{tag}"] - off)[:, s].reshape(-1, 3) for s in interiors()]).std(0).max()
               for k in ("none", "soft")}
        moved = not np.array_equal(renders[f"none{tag}"], renders[f"soft{tag}"])
        bar(moved and dev["soft"] <= DEVIATION_DROP * dev["none"],
            f"softer, {name}: {SOFT_UM:g} um takes the grain's deviation from {dev['none']:.2f} to {dev['soft']:.2f} of 255"
            f" (at most {DEVIATION_DROP:.0%} wanted{'' if moved else '; the picture did not move at all'})")

        profile = {k: renders[f"{k}{tag}"].mean(0) for k in ("none", "soft", "off")}
        e = edge_excess(profile["soft"], profile["none"])
        bar(e < EDGE_BAR, f"only grain, {name}: an edge moves {e:.2f} of 255 beyond its band (under {EDGE_BAR:g} wanted)")
        whole = edge_excess(gaussian_1d(profile["off"], sigma_px), profile["off"])
        bar(whole > 4 * EDGE_BAR, f"only grain, {name}, the bar fires: the whole picture blurred by {sigma_px:.2f} px "
            f"moves an edge {whole:.1f} of 255")

    print(f"\ngrain_softness_checks: {failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
