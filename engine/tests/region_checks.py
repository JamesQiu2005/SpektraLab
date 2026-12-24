"""API-SPEC §26: a region of the frame is the whole frame's render, cut -- within the parity bar.

A region render hands the nodes a rectangle of the frame and the context its blurs reach for. What it makes has to be
the picture the whole render makes there, or a pan would show a seam and 100 % would not be the export. Compared, per
case and per place (a corner, the far corner, an odd offset in the middle, and two regions that share an edge):

  * the region against the same rectangle of the whole frame's render: worst sample 1 code of 65535, **grain on or off**.
    The grain is an exact Poisson draw, which turns a millionth of a density into another count, thousands of codes over: a
    region whose blurs were cut short shows there first (`--break short`: 6 sigmas, 20-450 pixels in a million);
  * the glare's field is drawn afresh by a whole render, so with glare on the whole is itself a region (all of the
    frame, the same seed); with glare off that region and the ordinary render are held to every byte;
  * a refusal for each wire that reads the whole frame, by its name;
  * with `--old <dylib>`, the ordinary render against the engine before regions, every byte.

`--break` shows that each can fail: `halo` hands a quarter of the context, `short` the 6 sigmas this began with, `pitch` tells the engine the region is the
frame, `draws` moves the region's place in the frame by one pixel.

Usage: `python3 region_checks.py [--long 3000] [--old DYLIB] [--break RULE]`; `--frame FILE W H` reads float32 RGBA.
"""
from __future__ import annotations

import argparse
import ctypes
import json
import sys
import time
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import spk_ctypes  # noqa: E402

BAR = 1          # code of 65535: the quantiser's own
SEED = 4242
U = ctypes.c_uint32


class Region(ctypes.Structure):
    _fields_ = [(n, U) for n in ("frame_width", "frame_height", "x", "y", "width", "height",
                                 "keep_x", "keep_y", "keep_width", "keep_height", "seed")]


def declare(lib):
    lib.spk_region_plan.restype = ctypes.c_int32
    lib.spk_region_plan.argtypes = [ctypes.c_void_p, U, U, ctypes.POINTER(Region), ctypes.POINTER(ctypes.c_char_p)]
    lib.spk_set_region.restype = ctypes.c_int32
    lib.spk_set_region.argtypes = [ctypes.c_void_p, ctypes.POINTER(Region)]


def scene(w: int, h: int) -> np.ndarray:
    """Smooth ground, noise, hard edges and lamps far over white: what the halation and the couplers carry furthest."""
    rng = np.random.default_rng(7)
    yy, xx = np.mgrid[0:h, 0:w].astype(np.float32)
    base = 0.03 + 0.5 * (xx / w) * (1.0 - 0.4 * yy / h)
    a = np.stack([base, base * 0.8 + 0.03, base * 0.6 + 0.05], axis=-1)
    a *= 1.0 + 0.15 * rng.standard_normal(a.shape).astype(np.float32)
    a[(xx.astype(int) // 97 + yy.astype(int) // 131) % 5 == 0] *= 0.08
    for _ in range(60):
        x, y, r = int(rng.integers(0, w)), int(rng.integers(0, h)), int(rng.integers(2, 40))
        a[max(0, y - r):y + r, max(0, x - r):x + r] = rng.uniform(4.0, 40.0)
    return np.ascontiguousarray(np.clip(a, 0.0, None).astype(np.float32))


# (name, delta, what is asked): "exact" every byte; "bar" one code at most, the grain's draws included.
NO_GRAIN, NO_GLARE = {"grain_active": False}, {"glare_active": False}
CASES = [
    # No recursive blur (halation, the couplers' tail): pointwise, grain, glare and FIR blurs.
    ("exact", {"halation_active": False, "dir_couplers_active": False}, "exact"),
    ("exact, no glare", {"halation_active": False, "dir_couplers_active": False, **NO_GLARE}, "exact"),
    ("defaults", {**NO_GRAIN}, "bar"),
    ("small film", {"film_format_mm": 12.0, **NO_GRAIN, **NO_GLARE}, "bar"),
    ("soft blurs", {"scanner_lens_blur": 5.0, "lens_blur_um": 40.0, "halation_amount": 2.0, **NO_GRAIN, **NO_GLARE}, "bar"),
    ("exposed", {"exposure_compensation_ev": 1.5, **NO_GRAIN, **NO_GLARE}, "bar"),
    # Couplers at twice their strength drive this frame's lamps to where the output gamut folds, which sharpens a rounding too.
    ("steep couplers", {"exposure_compensation_ev": 1.5, "dir_couplers_amount": 2.0, **NO_GRAIN, **NO_GLARE}, "bar"),
    ("scan film", {"scan_film": True, **NO_GRAIN, **NO_GLARE}, "bar"),
    ("defaults, grain", {}, "bar"),
    ("small film, grain", {"film_format_mm": 12.0, **NO_GLARE}, "bar"),
    ("simple grain", {"grain_sublayers_active": False, **NO_GLARE}, "bar"),
    ("exposed, grain", {"exposure_compensation_ev": 1.5, "dir_couplers_amount": 2.0, **NO_GLARE}, "bar"),
    # What the catalogue's films and papers turn on, each with the grain.
    ("back reflection", {"antihalation_removed": True, "halation_active": True, "halation_headroom_ev": 0.0, **NO_GLARE}, "bar"),
    ("soft grain", {"grain_softness_um": 16.0, **NO_GLARE}, "bar"),
    ("a slide", {"film_stock": "fujifilm_provia_100f", "scan_film": True, **NO_GLARE}, "bar"),
    ("a slide in HDR", {"film_stock": "fujifilm_velvia_100", "scan_film": True, "scan_hdr_stretch": True, "scan_hdr_headroom": 4.0,
                        "scan_hdr_output_scale": 0.25, **NO_GLARE}, "bar"),
    ("a minilab pair", {"film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura", **NO_GLARE}, "bar"),
    ("an optical pair", {"film_stock": "kodak_portra_400", "print_stock": "kodak_supra_endura", **NO_GLARE}, "bar"),
    ("extended range", {"film_stock": "kodak_portra_400", "print_stock": "kodak_endura_premier", "extended_dynamic_range": True, **NO_GLARE}, "bar"),
    ("a print film", {"film_stock": "kodak_vision3_500t", "print_stock": "kodak_2383", **NO_GLARE}, "bar"),
]

REFUSED = [("geometry", {"geometry_quarter_turns": 1}), ("auto_exposure", {"auto_exposure": True}),
           ("halation_boost_ev", {"halation_boost_ev": 2.0}),
           ("overscan", {"overscan_active": True, "overscan_format": "135"}), ("lens", {"lens_aberrations_active": True}),
           ("halation_headroom", {"antihalation_removed": True, "halation_active": True, "halation_headroom_ev": 3.0}),
           ("scene_latitude_split", {"scene_latitude_split": 0.5}),
           ("contrast_mask", {"contrast_mask_active": True, "contrast_mask_highlights": 1.0}),
           ("digital_intermediate", {"digital_intermediate": True}), ("striped", {"striped": True})]


def places(w: int, h: int):
    kw, kh = min(w // 3, 1400), min(h // 3, 1000)
    return [("near corner", 0, 0, kw, kh), ("far corner", w - kw, h - kh, kw, kh),
            ("middle", (w - kw) // 2 + 13, (h - kh) // 2 + 7, kw, kh),
            ("its neighbour", (w - kw) // 2 + 13 + kw, (h - kh) // 2 + 7, min(kw, w - (w - kw) // 2 - 13 - kw), kh)]


def region_render(engine, planner, frame, delta, keep, rule=None):
    lib, h, w = engine._lib, frame.shape[0], frame.shape[1]
    r = Region(keep_x=keep[0], keep_y=keep[1], keep_width=keep[2], keep_height=keep[3], seed=SEED)
    out = ctypes.c_char_p()
    if lib.spk_region_plan(planner._handle, w, h, ctypes.byref(r), ctypes.byref(out)):
        raise spk_ctypes.EngineError(engine._last_error())
    halo = int(engine._take_json(out)["halo"])
    if rule in ("halo", "short"):
        q = halo // 4 if rule == "halo" else halo * 6 // 14
        x0, y0 = max(0, r.keep_x - q), max(0, r.keep_y - q)
        x1, y1 = min(w, r.keep_x + r.keep_width + q), min(h, r.keep_y + r.keep_height + q)
        r.x, r.y, r.width, r.height = x0, y0, x1 - x0, y1 - y0
    pixels = np.ascontiguousarray(frame[r.y:r.y + r.height, r.x:r.x + r.width])
    if rule == "draws" and r.x > 0:
        r.x -= 1; r.keep_x -= 1
    if rule == "pitch":
        r.frame_width, r.frame_height = r.width, r.height
        r.keep_x -= r.x; r.keep_y -= r.y; r.x = r.y = 0
    with engine.open(pixels, delta) as s:
        if lib.spk_set_region(s._handle, ctypes.byref(r)):
            raise spk_ctypes.EngineError(engine._last_error())
        t = time.perf_counter()
        image = s.render("full")[0]
        ms = (time.perf_counter() - t) * 1e3
        again = s.render("full", reprint=True)[0]
    return image, halo, ms, again


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--long", type=int, default=3000)
    ap.add_argument("--frame", nargs=3)
    ap.add_argument("--old", type=Path)
    ap.add_argument("--case", action="append")
    ap.add_argument("--break", dest="rule", choices=["halo", "short", "pitch", "draws"])
    args = ap.parse_args()
    if args.frame:
        w, h = int(args.frame[1]), int(args.frame[2])
        frame = np.ascontiguousarray(np.fromfile(args.frame[0], np.float32).reshape(h, w, -1)[..., :3])
    else:
        w, h = args.long, args.long * 2 // 3
        frame = scene(w, h)
    print(f"frame {w} x {h}")
    failures = 0

    def check(ok, text):
        nonlocal failures
        failures += 0 if ok else 1
        print(("ok    " if ok else "FAIL  ") + text)

    old = spk_ctypes.Engine(dylib=args.old, resources=args.old.parent.parent / "resources") if args.old else None
    with spk_ctypes.Engine() as engine:
        declare(engine._lib)
        for name, delta, asked in CASES:
            if args.case and name not in args.case:
                continue
            delta = {"auto_exposure": False, "grain_seed": SEED, **delta}
            with engine.open(frame, delta) as planner:
                t = time.perf_counter()
                plain = planner.render("full")[0]
                whole_ms = (time.perf_counter() - t) * 1e3
                whole, _, _, _ = region_render(engine, planner, frame, delta, (0, 0, w, h))
                if delta.get("glare_active") is False:
                    check(np.array_equal(plain, whole), f"{name}: the region that is the whole frame is the render, every byte")
                    if old:
                        with old.open(frame, delta) as s:
                            check(np.array_equal(plain, s.render("full")[0]), f"{name}: the render is the last engine's, every byte")
                for place, x, y, kw, kh in places(w, h):
                    try:
                        image, halo, ms, again = region_render(engine, planner, frame, delta, (x, y, kw, kh), args.rule)
                    except spk_ctypes.EngineError as e:
                        check(False, f"{name}, {place}: {e}")
                        continue
                    cut = whole[y:y + kh, x:x + kw]
                    if image.shape != cut.shape:
                        check(False, f"{name}, {place}: {image.shape} against {cut.shape}")
                        continue
                    d = np.abs(image.astype(np.int32) - cut.astype(np.int32))
                    share, mean = float(np.mean(d.max(axis=2) > BAR)), float(np.mean(image.astype(np.float64) - cut))
                    good = d.max() == 0 if asked == "exact" else d.max() <= BAR
                    check(good and np.array_equal(image, again),
                          f"{name}, {place} {kw} x {kh} ({asked}): worst {d.max()} of 65535, {share * 100:.2f} % of pixels past "
                          f"the bar, mean {mean:+.2f}, halo {halo}, {ms:.0f} ms (whole {whole_ms:.0f})")
        for why, delta in REFUSED:
            try:
                with engine.open(frame, {"auto_exposure": False, **delta}) as s:
                    region_render(engine, s, frame, delta, (0, 0, 200, 200))
                said = "it rendered"
            except spk_ctypes.EngineError as e:
                said = str(e)
            check(said == f"region: {why}", f"refused: {why} ({said})")
    if old:
        old.close()
    print(f"\n{failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
