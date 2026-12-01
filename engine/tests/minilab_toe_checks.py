#!/usr/bin/env python3
"""A catalogued pair's shadows: the print table's toe guard (core/minilab.hpp), through the dylib.

    python3 engine/tests/minilab_toe_checks.py [--dylib PATH] [--verbose]

Needs only `build.sh dylib` and numpy. Portra 400 on Portra Endura, the default pair and the one
table that ships. What is checked, and how each one can fail:

  ramps      ten colours from -6.5 to -2 EV in quarter stops, grain off: each prints monotone (a
             step down of more than 0.05 of 255 fails). The table alone inverts on six of them.
  black      a grey at -8 .. -5 EV with grain on: its standard deviation stays under 0.5 of 255
             (the optical print's is 0.16 .. 0.32; the table alone prints 2.1).
  floor      the same greys with grain off sit within 0.1 of 255 of the pair's optical print.
  untouched  every patch at or above -2 EV is the table's own print, to the 16-bit code (a red
             that exposes one layer is the last to leave the window: 0.35 of 255 at -2.5 EV).

Each bar is run a second time with `SPK_MINILAB_TOE_GUARD=0` and must fail there (`untouched`
excepted, which compares against that run): a guard that cannot fire is not a guard.
Mac only for now: spk_minilab.comp has not been given the guard, and off Apple this reports a skip.
"""
from __future__ import annotations

import argparse
import os
import subprocess
import sys
import json
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from spk_test_paths import add_engine_arguments, engine_options  # noqa: E402

COLOURS = {"grey": (0.5, 0.5, 0.5), "red": (0.6, 0.1, 0.05), "green": (0.1, 0.5, 0.08),
           "blue": (0.05, 0.1, 0.6), "skin": (0.45, 0.3, 0.2), "foliage": (0.15, 0.25, 0.07),
           "sky": (0.2, 0.3, 0.55), "yellow": (0.6, 0.5, 0.05), "purple": (0.4, 0.1, 0.5),
           "wood": (0.3, 0.2, 0.12)}
EVS = np.arange(-6.5, -1.99, 0.25)
PATCH = 40
# One pixel is 4.27 um: a 45 MP frame of 135, which is where a single grain is largest in a pixel.
PITCH_UM = 4.27
QUIET = {"auto_exposure": False, "glare_active": False, "halation_active": False}

MONOTONE_SLACK = 0.05      # of 255: a quarter stop darker may not print lighter by more
BLACK_STD_BAR = 0.5        # of 255
FLOOR_BAR = 0.1            # of 255
UNTOUCHED_FROM_EV = -2.0


def chart() -> np.ndarray:
    img = np.zeros((len(COLOURS) * PATCH, len(EVS) * PATCH, 3), np.float32)
    for i, c in enumerate(COLOURS.values()):
        c = np.array(c)
        y = 0.288 * c[0] + 0.712 * c[1] + 0.0001 * c[2]     # ProPhoto RGB's luminance row
        for j, ev in enumerate(EVS):
            img[i * PATCH:(i + 1) * PATCH, j * PATCH:(j + 1) * PATCH] = c / y * 0.184 * 2.0 ** ev
    return img


def patches(rgba: np.ndarray) -> np.ndarray:
    """(colours, evs, 3) patch means of a rendered chart, in 16-bit codes."""
    v = rgba[..., :3].astype(np.float64)
    out = np.zeros((len(COLOURS), len(EVS), 3))
    for i in range(len(COLOURS)):
        for j in range(len(EVS)):
            out[i, j] = v[i * PATCH + 8:(i + 1) * PATCH - 8, j * PATCH + 8:(j + 1) * PATCH - 8].reshape(-1, 3).mean(0)
    return out


def measure(options: dict) -> dict:
    from spk_ctypes import Engine
    img = chart()
    fmt = {"film_format_mm": PITCH_UM * img.shape[1] / 1000.0}
    out = {}
    with Engine(**options) as engine:
        with engine.open(img, {**QUIET, **fmt, "grain_active": False}) as s:
            rgba, _ = s.render("full")
        out["chart"] = patches(rgba).tolist()
        size = 768
        black = {}
        for ev in (-8.0, -7.0, -6.0, -5.0):
            frame = np.full((size, size, 3), 0.184 * 2.0 ** ev, np.float32)
            fmt = {"film_format_mm": PITCH_UM * size / 1000.0}
            with engine.open(frame, {**QUIET, **fmt, "grain_active": True}) as s:
                on, _ = s.render("full")
            with engine.open(frame, {**QUIET, **fmt, "grain_active": False}) as s:
                off, _ = s.render("full")
            black[str(ev)] = {"std": float(on[8:-8, 8:-8, :3].astype(np.float64).std((0, 1)).max() / 257.0),
                              "mean": (off[8:-8, 8:-8, :3].astype(np.float64).mean((0, 1)) / 257.0).tolist()}
        out["black"] = black
    return out


def child(options: dict, env: dict) -> dict:
    """The same measurement in a process of its own: the switches are read at engine setup."""
    cmd = [sys.executable, __file__, "--measure"]
    if options.get("library"):
        cmd += ["--library", str(options["library"])]
    if options.get("resources"):
        cmd += ["--resources", str(options["resources"])]
    done = subprocess.run(cmd, env={**os.environ, **env}, capture_output=True, text=True)
    if done.returncode != 0:
        raise RuntimeError(done.stderr.strip() or done.stdout.strip())
    return json.loads(done.stdout.strip().splitlines()[-1])


def grade(m: dict, optical: dict, table: dict | None) -> dict:
    """bar -> list of failures (empty = pass)."""
    fails = {"ramps": [], "black": [], "floor": [], "untouched": []}
    names = list(COLOURS)
    c = np.array(m["chart"]) / 257.0
    for i, name in enumerate(names):
        level = c[i].mean(-1)
        drop = np.diff(level)
        j = int(np.argmin(drop))
        if drop[j] < -MONOTONE_SLACK:
            fails["ramps"].append(f"{name}: {level[j]:.2f} at {EVS[j]:+.2f} EV, {level[j + 1]:.2f} at {EVS[j + 1]:+.2f}")
    for ev, b in m["black"].items():
        if b["std"] > BLACK_STD_BAR:
            fails["black"].append(f"grey {ev} EV: grain {b['std']:.2f} of 255")
        d = float(np.abs(np.array(b["mean"]) - np.array(optical["black"][ev]["mean"])).max())
        if d > FLOOR_BAR:
            fails["floor"].append(f"grey {ev} EV: {d:.2f} of 255 from the optical print")
    if table is not None:
        t = np.array(table["chart"])
        keep = EVS >= UNTOUCHED_FROM_EV - 1e-9
        d = np.abs(np.array(m["chart"])[:, keep] - t[:, keep]).max()
        if d > 0.5:
            fails["untouched"].append(f"a patch at or above {UNTOUCHED_FROM_EV} EV moved by {d:.1f} 16-bit codes")
    return fails


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--measure", action="store_true", help=argparse.SUPPRESS)
    ap.add_argument("--verbose", "-v", action="store_true")
    add_engine_arguments(ap)
    args = ap.parse_args()
    options = engine_options(args)
    if args.measure:
        print(json.dumps(measure(options)))
        return 0
    if sys.platform != "darwin":
        print("minilab_toe_checks: SKIP (the guard is Metal's; spk_minilab.comp does not have it yet)")
        return 0

    guarded = child(options, {})
    table = child(options, {"SPK_MINILAB_TOE_GUARD": "0"})
    optical = child(options, {"SPK_V2_REFERENCE_OPTICAL": "1"})

    failures = 0
    green = grade(guarded, optical, table)
    red = grade(table, optical, None)
    for bar in ("ramps", "black", "floor", "untouched"):
        ok = not green[bar]
        print(f"{'ok  ' if ok else 'FAIL'}  {bar}" + ("" if ok else ": " + "; ".join(green[bar])))
        failures += 0 if ok else 1
        if bar != "untouched":
            fires = bool(red[bar])
            print(f"{'ok  ' if fires else 'FAIL'}  {bar}, the table alone: " +
                  (f"{len(red[bar])} failures, as it must ({red[bar][0]})" if fires
                   else "passes -- this bar cannot fire"))
            failures += 0 if fires else 1
    if args.verbose:
        for ev, b in guarded["black"].items():
            print(f"  grey {ev} EV: grain {b['std']:.3f} (table {table['black'][ev]['std']:.3f}, "
                  f"optical {optical['black'][ev]['std']:.3f})")
    print(f"\nminilab_toe_checks: {failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
