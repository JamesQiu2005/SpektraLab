#!/usr/bin/env python3
"""RFC-032 §27 checks for overscan and the date back. Needs only `build.sh dylib`.

    python3 engine/tests/overscan_checks.py [--dylib path]

Grain and print glare draw fresh seeds per render, so every comparison here
turns them off; what is compared is the overscan's own randomness, which is
seeded. Against an engine from before RFC-032 the first check fails
(`unknown parameter 'overscan_active'`) -- that is the red this was shown.
"""
import argparse, json, os, sys, tempfile
from pathlib import Path
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import spk_ctypes as spk  # noqa: E402

BASE = {"film_stock": "kodak_portra_400", "print_stock": "kodak_supra_endura", "grain_active": False,
        "glare_active": False, "auto_exposure": False}


def frame(w, h, seed=1):
    rng = np.random.default_rng(seed)
    y, x = np.mgrid[0:h, 0:w]
    img = 0.05 + 0.4 * (x / w)[..., None] * np.array([1.0, 0.9, 0.7]) + 0.3 * (y / h)[..., None]
    return (img + 0.02 * rng.standard_normal((h, w, 3))).astype(np.float32)


def render(e, img, extra, tier="live"):
    p = dict(BASE); p.update(extra)
    s = e.open(img, p)
    try:
        rgba, _ = s.render(tier)
    finally:
        s.close()
    return rgba


def decode_dx(rgba, px):
    """Read the DX code back off the render's bottom band, as a reader would:
    find the clock track (5-bar, 23 alternating singles, 3-bar) on one row,
    sample the data track at the clock's module centres. Returns
    (dx_extract, frame, half, parity_ok) for the first complete code, or None."""
    lum = rgba[..., :3].astype(float).mean(-1)
    H = lum.shape[0]
    # rows by distance from the canvas's bottom edge, which is the film's (no
    # carrier past it by default): the clock track below the perforations, the
    # data track at the edge (1.59 and 0.49 mm into the film)
    clock = lum[H - 1 - int(round(1.59 / px))]
    data = lum[H - 1 - int(round(0.49 / px))]

    def threshold(row):
        ink = row[row < 0.9 * 65535]          # the scan's light through a hole is not ink
        return 0.5 * (np.percentile(ink, 98) + np.percentile(ink, 5))
    thr = threshold(clock)
    b = clock > thr
    edges = np.flatnonzero(np.diff(b.astype(int))) + 1
    runs = np.split(np.arange(len(b)), edges)
    for i in range(len(runs) - 25):
        if not b[runs[i][0]]:
            continue
        seg = runs[i:i + 25]
        lens = np.array([len(r) for r in seg], float)
        mod = lens.sum() / 31.0
        if abs(lens[0] - 5 * mod) > 1.3 * mod or abs(lens[-1] - 3 * mod) > 1.1 * mod:
            continue
        if np.any(lens[1:-1] < 0.45 * mod) or np.any(lens[1:-1] > 1.7 * mod):
            continue
        x0 = seg[0][0]
        centres = x0 + (np.arange(31) + 0.5) * mod
        dthr = threshold(data)
        bits = [int(data[int(c)] > dthr) for c in centres]
        if bits[:5] != [1, 0, 1, 0, 1] or bits[28:] != [1, 0, 1]:
            continue
        d = bits[5:28]
        val = lambda a, n: int("".join(map(str, d[a:a + n])), 2)
        parity_ok = sum(d[:21]) % 2 == d[21] and d[0] == d[8] == d[20] == d[22] == 0
        return val(1, 7) * 16 + val(9, 4), val(13, 6), bool(d[19]), parity_ok
    return None


def hole_edges(rgba, px):
    """The perforations' edges as a scan resolves them, read off a render: along
    the row through one row of holes, each edge's 10-90 % width in microns (in
    linear light) and how dark the film just outside the hole is against the
    film 0.25-0.45 mm further off. `px` is mm per pixel."""
    v = rgba[..., :3].astype(float) / 65535.0
    g = np.where(v <= 0.04045, v / 12.92, ((v + 0.055) / 1.055) ** 2.4).mean(-1)
    lit = (g > 0.5 * g.max()).mean(1)
    ys = np.flatnonzero((lit > 0.30) & (lit < 0.52))      # a row of holes: 1.98 mm of light every 4.75
    blk = np.split(ys, np.flatnonzero(np.diff(ys) > 1) + 1)[0]
    yc = int(blk[len(blk) // 2])
    prof = g[yc - 1: yc + 2].mean(0)
    m = max(6, int(round(0.12 / px))); f0, f1 = int(round(0.25 / px)), int(round(0.45 / px))
    widths, rims = [], []
    for x in np.flatnonzero(np.diff((prof > 0.5 * prof.max()).astype(np.int8)) != 0):
        if x < f1 + 2 or x > len(prof) - f1 - 3: continue
        rising = prof[x + 1] > prof[x]
        seg = prof[x - m: x + m + 2] if rising else prof[x - m: x + m + 2][::-1]     # film -> hole
        lo, hi = np.median(seg[:3]), np.median(seg[-3:])
        t = (seg - lo) / (hi - lo)
        cross = lambda q: next(k + (q - t[k]) / (t[k + 1] - t[k]) for k in range(len(t) - 1) if t[k] <= q < t[k + 1])
        widths.append(1000.0 * px * (cross(0.9) - cross(0.1)))
        out = -1 if rising else 1                                                    # the way out of the hole
        e = x if rising else x + 1
        near = min(prof[e + out * k] for k in range(0, max(2, int(round(0.10 / px))) + 1))
        far = np.median([prof[e + out * k] for k in range(f0, f1 + 1)])
        rims.append(near / far)
    return np.array(widths), np.array(rims)


# API-SPEC §25 (2026-11-16): EDR is the picture's alone under a film edge. Each format with its gate's shape, a frame
# far past the print's shoulder above and under its toe below, a dimmer quarter at the left (so EDR moves the picture
# both ways). (format, extra, gate long x short mm)
EDR_FORMATS = (
    ("135", {"overscan_format": "135", "overscan_edge_text": "KODAK PORTRA 400"}, (36.25, 24.3)),
    ("120 ks65", {"overscan_format": "120_6x7", "overscan_perforation": "ks65", "overscan_edge_text": "KODAK PORTRA 400"}, (69.5, 56.0)),
    ("645", {"overscan_format": "120_645", "overscan_edge_text": "KODAK PORTRA 400"}, (56.0, 41.5)),
    ("Super 8", {"overscan_format": "8_super"}, (5.79, 4.01)),
    ("16 mm", {"overscan_format": "16_super"}, (12.35, 7.50)),
)


def edr_frame(long_mm, short_mm, w=1200):
    h = int(round(w * short_mm / long_mm))
    img = np.zeros((h, w, 3), np.float32)
    img[: h // 2] = (9.0, 8.5, 8.0)
    img[h // 2:] = 0.004
    img[:, : w // 3] *= 0.25
    return img


def edr_checks(e, base, check):
    """`node_edr`'s weight, to the bit. So both prints are the nodes': the one without EDR has a direct pass, up to 3 codes
    of 65,535 off them (`direct_canvas_checks.py` holds it), and the one with EDR up to 8 beside its (`direct_print_variants_checks.py`)."""
    os.environ["SPK_PRINT_NODES"] = "1"
    try:
        edr_node_checks(e, base, check)
    finally:
        os.environ.pop("SPK_PRINT_NODES", None)


def edr_node_checks(e, base, check):
    for name, extra, (lg, sh) in EDR_FORMATS:
        img = edr_frame(lg, sh)
        p = {"overscan_active": True, "overscan_holes": "white"}; p.update(extra)
        p0 = dict(p, extended_dynamic_range=False)
        p1 = dict(p, extended_dynamic_range=True)
        off = render(e, img, p0, "full")
        s = e.open(img, dict(BASE, **p1))
        try:
            on, _ = s.render("full")
            g = s.overscan_geometry()                               # (answered once the layout is made)
        finally:
            s.close()
        H, W = on.shape[:2]
        q = g["gates"][0]                                           # the picture's gate, normalised (s, t pairs)
        x0, x1 = min(q[0::2]) * W, max(q[0::2]) * W
        y0, y1 = min(q[1::2]) * H, max(q[1::2]) * H
        mm = g["mm_per_px"]
        margin = int(np.ceil(1.0 / mm))                             # 15 sigma of the weight's 66 µm: its tail is gone
        yy, xx = np.mgrid[0:H, 0:W]
        outside = (xx < x0 - margin) | (xx > x1 + margin) | (yy < y0 - margin) | (yy > y1 + margin)
        # A cine gauge's neighbours above and below are pictures too: its film edge is beside the gate.
        if name in ("Super 8", "16 mm"):
            outside = ((xx < x0 - margin) | (xx > x1 + margin)) & (yy > y0 + margin) & (yy < y1 - margin)
        same = (on[outside] == off[outside]).all(-1)
        check(f"EDR under a film edge, {name}: the film edge and its holes print as without EDR",
              bool(same.all()) and outside.sum() > 1000, f"{int((~same).sum())} of {int(outside.sum())} px differ")
        inner = (xx > x0 + margin) & (xx < x1 - margin) & (yy > y0 + margin) & (yy < y1 - margin)
        moved = (on[inner] != off[inner]).any(-1).mean()
        check(f"EDR under a film edge, {name}: the picture is EDR's", moved > 0.9, f"{moved * 100:.1f}% of the picture moved")
        if base is not None:
            # No ring, no seam: every pixel is its print without EDR and the whole canvas's EDR print (the engine
            # before's) mixed by one weight in [0, 1] -- it lies between the two -- and that weight, read where the two
            # prints differ enough to read it, rises one way from the film edge into the picture across each side
            # of the gate, in the bright half and the dark.
            full = render(base, img, p1, "full").astype(np.int64)
            o, n_ = off.astype(np.int64), on.astype(np.int64)
            lo_, hi_ = np.minimum(o, full) - 1, np.maximum(o, full) + 1
            between = ((n_ >= lo_) & (n_ <= hi_)).all(-1)
            check(f"EDR under a film edge, {name}: every pixel between its print without EDR and its EDR print",
                  bool(between.all()), f"{int((~between).sum())} px outside")
            span = full[..., 1] - o[..., 1]
            k = np.where(np.abs(span) > 200, (n_[..., 1] - o[..., 1]) / np.where(span == 0, 1, span), np.nan)
            bad, seen = [], 0
            reach = int(np.ceil(0.5 / mm))
            cine = name in ("Super 8", "16 mm")
            lines = ([("row", int(y0 + f * (y1 - y0))) for f in (0.25, 0.75)] if cine else
                     [("col", int(x0 + f * (x1 - x0))) for f in np.linspace(0.05, 0.95, 10)])
            for kind, at in lines:
                for edge in ((int(x0), int(x1)) if cine else (int(y0), int(y1))):
                    lo, hi = max(edge - reach, 0), min(edge + reach, W if cine else H)
                    seg = k[at, lo:hi] if cine else k[lo:hi, at]
                    if edge == (int(x1) if cine else int(y1)): seg = seg[::-1]
                    seg = seg[~np.isnan(seg)]
                    if len(seg) < 4: continue
                    seen += 1
                    if np.any(np.diff(seg) < -0.02): bad.append((kind, at, edge))
            check(f"EDR under a film edge, {name}: the mix rises one way from the film edge into the picture (no ring)",
                  not bad and seen > 0, f"{bad} of {seen} read")
        if base is not None:
            b_off = render(base, img, p0, "full")
            check(f"EDR under a film edge, {name}: EDR off is the engine before's, to the bit", np.array_equal(off, b_off))
    img = edr_frame(36.25, 24.3)
    on = render(e, img, {"extended_dynamic_range": True}, "full")
    if base is not None:
        check("EDR without a film edge is the engine before's, to the bit",
              np.array_equal(on, render(base, img, {"extended_dynamic_range": True}, "full")))
    else:
        print("SKIP the byte comparison with the engine before (no --base-dylib)")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dylib", type=Path)
    ap.add_argument("--base-dylib", type=Path, help="the engine before API-SPEC §25, for EDR's byte identity")
    a = ap.parse_args()
    failures = 0

    def check(name, ok, detail=""):
        nonlocal failures
        failures += 0 if ok else 1
        print(f"{'PASS' if ok else 'FAIL'} {name}{(' -- ' + detail) if detail else ''}")

    with spk.Engine(dylib=a.dylib) as e:
        edr_checks(e, spk.Engine(dylib=a.base_dylib) if a.base_dylib else None, check)
        img = frame(1200, 800)
        off = render(e, img, {"overscan_active": False})
        check("off keeps the frame's size", off.shape[:2] == (800, 1200), str(off.shape))

        on = render(e, img, {"overscan_active": True, "overscan_format": "135", "overscan_edge_text": "KODAK PORTRA 400"})
        H, W = on.shape[:2]
        px = 36.25 / 1200                                   # the 135 gate's long edge over the frame (a camera's, measured)
        # the canvas ends at the film's edges: no carrier past them unless one is asked for
        # (1.3.0 showed 0.40 mm of pure black there, 35.8 mm in all: "some random ... pure black
        # strip part that I clearly don't want", the owner, 2026-10-04)
        check("135 canvas spans the film's width and no more", 34.8 < H * px <= 35.2, f"{H * px:.3f} mm")
        check("135 canvas is the frame plus two part-gaps", 36.25 + 1.4 < W * px < 36.25 + 2.0, f"{W * px:.3f} mm")
        # The gate is a camera's (reference_film/135: 0.47-0.67 mm from the
        # perforations, whose inner edge is 4.8 mm in; the canvas starts at the
        # film's edge). A 24.0 mm gate leaves 5.5 mm from the canvas's edge.
        edge_to_gate = (H - 800) / 2 * px
        check("135 gate sits ~0.6 mm inside the perforations", 5.3 < edge_to_gate < 5.45, f"{edge_to_gate:.3f} mm")

        again = render(e, img, {"overscan_active": True, "overscan_format": "135", "overscan_edge_text": "KODAK PORTRA 400"})
        check("same seeds, same film", np.array_equal(on, again))

        other = render(e, img, {"overscan_active": True, "overscan_format": "135", "overscan_edge_text": "KODAK PORTRA 400",
                                "overscan_frame_seed": 2})
        same_shape = other.shape == on.shape
        check("another frame seed moves the film", not same_shape or not np.array_equal(on, other))

        sq = frame(1000, 1000)
        m = render(e, sq, {"overscan_active": True, "overscan_format": "120_6x6", "overscan_edge_text": "KODAK 200"})
        px = 56.0 / 1000
        check("120 canvas spans the film's width and no more", 60.7 < m.shape[0] * px < 61.3, f"{m.shape[0] * px:.2f} mm")

        date = render(e, img, {"date_imprint_active": True, "date_imprint_text": "'26 9 28", "film_format_mm": 36.0,
                                     "date_imprint_ev": 3.5})   # the area checks' EV (see DATE below)
        check("date alone keeps the frame's size", date.shape[:2] == (800, 1200))
        diff = np.abs(date.astype(int) - off.astype(int))[..., :3].sum(-1)
        ys, xs = np.nonzero(diff > 2000)
        check("the date lands lower right", len(xs) > 50 and xs.mean() > 0.6 * 1200 and ys.mean() > 0.7 * 800,
              f"{len(xs)} px at ({xs.mean() if len(xs) else 0:.0f}, {ys.mean() if len(ys) else 0:.0f})")

        try:
            render(e, img, {"overscan_active": True, "striped": True})
            check("striped executor refuses overscan", False, "it rendered")
        except spk.EngineError as err:
            check("striped executor refuses overscan", "striped" in str(err), str(err)[:80])

        try:
            render(e, img, {"overscan_active": True, "overscan_format": "110"})
            check("an unknown format is refused", False, "it rendered")
        except spk.EngineError as err:
            check("an unknown format is refused", "format" in str(err), str(err)[:80])

        # --- RFC-032 §29 -------------------------------------------------------
        S135 = {"overscan_active": True, "overscan_format": "135", "overscan_edge_text": "KODAK PORTRA 400"}
        px = 36.25 / 1200
        dx = decode_dx(on, px)
        check("the DX code reads back as Portra 400 (1277) with good parity",
              dx is not None and dx[0] == 1277 and dx[3], str(dx))
        gold = render(e, img, dict(S135, film_stock="kodak_gold_200"))
        dxg = decode_dx(gold, px)
        # 1548, read back off the real Gold 200 strip in reference_film/135 (the database said 1250)
        check("another stock, another DX number (Gold 200 = 1548)", dxg is not None and dxg[0] == 1548, str(dxg))
        # the DX code is 12.7 mm on Kodak-made film, 14.1 on Fujifilm's X-Tra 400
        xt = render(e, img, dict(S135, film_stock="fujifilm_xtra_400", overscan_edge_text="S-400"))
        dxx = decode_dx(xt, px)
        check("X-Tra 400's own, longer DX code reads back (628)", dxx is not None and dxx[0] == 628, str(dxx))
        # Fujifilm's slides print no bars, and their edge is not Kodak's
        for stock in ("fujifilm_provia_100f", "fujifilm_velvia_100"):
            sl = render(e, img, dict(S135, film_stock=stock, scan_film=True, overscan_edge_text="RVP100"))
            check(f"{stock} prints no DX bars", decode_dx(sl, px) is None)
        # the film edge is the stock's own: the same text on a Fujifilm and a Kodak stock differs
        sq2 = frame(1000, 1000)
        fk = render(e, sq2, dict(S135, overscan_format="120_6x6", overscan_edge_text="PRO400H"))
        ff = render(e, sq2, dict(S135, film_stock="fujifilm_pro_400h", overscan_format="120_6x6", overscan_edge_text="PRO400H"))
        band = lambda r: r[: int(1.9 / (56.0 / 1000)), :, :3].astype(float).mean(-1)
        check("a Fujifilm 120 edge is not Kodak's layout", fk.shape == ff.shape and
              np.abs(band(fk) - band(ff)).mean() > 500, f"{np.abs(band(fk) - band(ff)).mean():.0f}")
        # Fujifilm 120's maker's mark is the host's first word, not the engine's: one word
        # prints none, two print the first before the even numbers and the rest as the name
        # (so a host showing display names of its own draws no real mark)
        F120 = dict(S135, film_stock="fujifilm_pro_400h", overscan_format="120_6x6", overscan_frame_number=2)
        fm = render(e, sq2, dict(F120, overscan_edge_text="FUJI PRO400H"))
        fl = render(e, sq2, dict(F120, overscan_edge_text="ACME PRO400H"))
        f0 = render(e, sq2, dict(F120, overscan_edge_text="PRO400H"))
        d_mark = np.abs(band(fm) - band(f0)); d_name = np.abs(band(fm) - band(fl))
        check("Fujifilm 120: the maker's mark is drawn from the host's first word",
              d_mark.max() > 2000 and (d_mark > 2000).sum() > 40, f"max {d_mark.max():.0f}, {(d_mark > 2000).sum()} px")
        check("Fujifilm 120: another first word is another mark (ACME is not FUJI)",
              d_name.max() > 2000 and 0 < (d_name > 2000).sum() < (d_mark > 2000).sum(),
              f"max {d_name.max():.0f}, {(d_name > 2000).sum()} px of {(d_mark > 2000).sum()}")
        # ... and it is the mark, not the name: changing the first word and changing the
        # rest land in different places along the film. (Another text moves the raster's
        # box, so glyph edges elsewhere shift by a code or two: compare where the bulk is.)
        fr = render(e, sq2, dict(F120, overscan_edge_text="FUJI RDPIII"))
        win = int(4.0 / (56.0 / 1000))
        where = lambda d: int(np.convolve(d.sum(0), np.ones(win), "valid").argmax())
        x_mark, x_first, x_name = where(d_mark), where(d_name), where(np.abs(band(fm) - band(fr)))
        check("Fujifilm 120: the first word is the mark, apart from the name on the film",
              abs(x_first - x_mark) < win and abs(x_name - x_mark) > 2 * win,
              f"mark at x {x_mark}, a changed first word at {x_first}, a changed name at {x_name}")
        check("Fujifilm 120: a text ending in a space is one word, and renders",
              np.array_equal(render(e, sq2, dict(F120, overscan_edge_text="PRO400H ")).shape, f0.shape))
        # A perforation's edge is as soft as a scan shows it, at every size: on the owner's
        # strips (reference_film/135) it takes 44-71 microns to go from 10 % to 90 % of the
        # hole's light, and the film just outside is never darker than half the film nearby.
        # (It was one pixel -- 5 microns on a 6000 px frame -- inside a ring of pure black.)
        for wpx in (1600, 4800):
            big = frame(wpx, int(round(wpx * 24.3 / 36.25)))
            hs = e.open(big, dict(BASE, **S135, preview_long_edge=8192))
            try:
                hr, _ = hs.render("full")
                mm = hs.overscan_geometry()["mm_per_px"]
            finally:
                hs.close()
            wd, rim = hole_edges(hr, mm)
            check(f"a hole's edge is a scan's, not a knife's, on a {wpx} px frame: every edge, both sides of the hole",
                  len(wd) >= 12 and 35.0 <= np.median(wd) <= 75.0 and wd.min() >= 30.0,
                  f"{len(wd)} edges, 10-90 % in {np.median(wd):.0f} um (min {wd.min():.0f})")
            check(f"no dark ring around a hole on a {wpx} px frame", len(rim) >= 12 and rim.min() >= 0.5,
                  f"darkest just outside / the film nearby: min {rim.min():.2f}, median {np.median(rim):.2f}")
        # the reader must be able to say no: a stock with no DX code prints none
        vis = render(e, img, dict(S135, film_stock="kodak_vision3_250d"))
        check("a stock without a DX code prints none (the reader finds nothing)", decode_dx(vis, px) is None)

        # The perforations: the scan's light by default, the print's black on request.
        def perf_values(rgba):
            # the top perforation row's band, between the film edge and the gate
            band = rgba[int(round(2.3 / px)):int(round(4.5 / px)), :, :3].astype(float).mean(-1)
            return np.percentile(band, 99), np.percentile(band, 50)
        hi_light, _ = perf_values(on)
        printed = render(e, img, dict(S135, overscan_holes="black"))
        hi_print, _ = perf_values(printed)
        check("holes = white shows the light through the perforations", hi_light > 0.9 * 65535, f"{hi_light:.0f}")
        check("holes = black leaves them dark", hi_print < 0.25 * 65535, f"{hi_print:.0f}")
        # black holes are still holes: darker than the rebate around them
        bb = printed[int(round(2.3 / px)):int(round(4.5 / px)), :, :3].astype(float)
        bl = bb.mean(-1)
        hole_dark, rebate = np.percentile(bl, 1), np.median(bl)
        check("black holes read: darker than the rebate", hole_dark < 0.5 * rebate,
              f"hole {hole_dark:.0f} vs rebate {rebate:.0f}")

        # A hole is white inside (RFC-032 §30.5); its edges carry the
        # randomness, and no two holes' edges are alike.
        band = on[int(round(2.3 / px)):int(round(4.5 / px)), :, :3].astype(float)
        inner = band[band.min(-1) > 0.98 * 65535]
        check("hole interiors are white", len(inner) > 1000 and np.abs(inner.mean(0) - inner.mean()).max() < 150,
              f"{len(inner)} px, mean {inner.mean(0).round(0) if len(inner) else None}")
        # the cut's shoulder (RFC-032 §31.5) is not the same on every hole: the
        # lift of the black just outside each hole must vary between holes.
        # Measured at 0.015 mm/px and beyond the edge's own softness (a sigma of
        # 17 microns, so 0.06 mm out the hole's light is under 0.1 %), which is
        # the same on every hole and would otherwise dominate; without edge
        # fog, which also lifts the rebate.
        def shoulder(rgba, p):
            b = rgba[int(round(2.3 / p)):int(round(4.5 / p)), :, :3].astype(float)
            lum = b.mean(-1)
            reb = np.median(lum)
            hole = lum > 0.5 * 65535
            grown = hole.copy()
            for _ in range(4):                        # the hole and its soft edge: 0.06 mm
                g = grown.copy()
                g[1:] |= grown[:-1]; g[:-1] |= grown[1:]; g[:, 1:] |= grown[:, :-1]; g[:, :-1] |= grown[:, 1:]
                grown = g
            ring = grown.copy()
            for _ in range(5):                        # the next five pixels out
                g = ring.copy()
                g[1:] |= ring[:-1]; g[:-1] |= ring[1:]; g[:, 1:] |= ring[:, :-1]; g[:, :-1] |= ring[:, 1:]
                ring = g
            ring &= ~grown
            cols = np.flatnonzero(hole.any(0))
            if not len(cols):
                return np.array([])
            groups = np.split(cols, np.flatnonzero(np.diff(cols) > 5) + 1)
            out = []
            for g in groups[1:-1]:                    # whole holes only
                sl = slice(max(0, g[0] - 12), g[-1] + 13)
                out.append(np.clip(lum[:, sl][ring[:, sl]] - reb, 0, None).mean())
            return np.array(out)
        big = frame(2400, 1600)
        sh = shoulder(render(e, big, dict(S135, overscan_fog=0.0), tier="preview"), 36.0 / 2400)
        check("hole edges differ from hole to hole (the cut's shoulder)",
              len(sh) >= 4 and sh.std() / max(sh.mean(), 1e-9) > 0.15, f"{len(sh)} holes, mean lift {np.round(sh, 0)}")

        # Gate families: each renders, and each changes the gate. On a frame
        # of the 645 gate's shape (56 x 41.5), since the frame is the gate.
        img645 = frame(1200, 889)
        sq = render(e, img645, dict(S135, overscan_format="120_645", overscan_gate="square"))
        for fam in ("rounded", "eared", "kicked", "shouldered"):
            r = render(e, img645, dict(S135, overscan_format="120_645", overscan_gate=fam))
            check(f"gate {fam} differs from square", r.shape == sq.shape and not np.array_equal(r, sq))
        for bad, field in (("hexagon", "overscan_gate"), ("light", "overscan_holes")):
            try:
                render(e, img, dict(S135, **{field: bad}))
                check(f"an unknown {field} is refused", False, "it rendered")
            except spk.EngineError as err:
                check(f"an unknown {field} is refused", bad in str(err), str(err)[:80])
        m68 = render(e, sq_img := frame(1520, 1120), dict(S135, overscan_format="120_6x8", overscan_edge_text="KODAK EKTAR 100"))
        check("120_6x8 renders the film's width", 60.7 < m68.shape[0] * (76.0 / 1520) < 61.3 or 60.7 < m68.shape[1] * (76.0 / 1520) < 61.3,
              str(m68.shape))

        # The date back's faces, corners and size, on the frame alone.
        # Placement and size, measured by a threshold on the lit area: held at the
        # 3.5 EV these were written against, so the brighter default (5.5 since
        # 2026-11-11, API-SPEC §21.2) and its glow do not read as a larger date.
        DATE = {"date_imprint_active": True, "date_imprint_text": "'26 10 1", "film_format_mm": 36.0,
                "date_imprint_ev": 3.5}
        def lit(rgba):
            dd = np.abs(rgba.astype(int) - off.astype(int))[..., :3].sum(-1)
            ys, xs = np.nonzero(dd > 2000)
            return len(xs), (xs.mean() if len(xs) else 0), (ys.mean() if len(ys) else 0)
        n_lcd, _, _ = lit(date)
        n_dots, xd, yd = lit(render(e, img, dict(DATE, date_imprint_style="dots")))
        check("dots style draws in the lower right", n_dots > 50 and xd > 0.6 * 1200 and yd > 0.7 * 800, f"{n_dots} px")
        n_tl, xt, yt = lit(render(e, img, dict(DATE, date_imprint_corner="tl")))
        check("corner tl moves the date to the upper left", n_tl > 50 and xt < 0.4 * 1200 and yt < 0.3 * 800,
              f"({xt:.0f}, {yt:.0f})")
        n_big, _, _ = lit(render(e, img, dict(DATE, date_imprint_size=2.0)))
        check("size 2 roughly quadruples the date's area", 2.5 * n_lcd < n_big < 6.0 * n_lcd, f"{n_lcd} -> {n_big}")
        # The date back is part of the camera (RFC-032 §32): placed and turned in
        # the film's frame. A full frame shot turned (portrait) carries the date
        # along the film -- a tall, narrow mark at the picture's lower left,
        # never upright. A half frame held level is portrait with the film
        # running across it, so its date is upright at the lower right.
        def date_box(rgba, base_rgba):
            dd = np.abs(rgba.astype(int) - base_rgba.astype(int))[..., :3].sum(-1)
            ys, xs = np.nonzero(dd > 2000)
            return (xs.min(), xs.max(), ys.min(), ys.max()) if len(xs) else None
        pimg = frame(800, 1200)                     # 24 x 36, turned
        pb = date_box(render(e, pimg, dict(DATE)), render(e, pimg, {"film_format_mm": 36.0}))
        check("a turned full frame carries the date along the film (tall, lower left)",
              pb is not None and (pb[3] - pb[2]) > 2.5 * (pb[1] - pb[0]) and pb[1] < 0.4 * 800 and pb[2] > 0.5 * 1200,
              f"box x {pb[0]}-{pb[1]}, y {pb[2]}-{pb[3]}" if pb else "no date")
        himg = frame(900, 1200)                     # 18 x 24, a half frame held level
        HALF = {"film_format_mm": 24.0, "overscan_format": "135_half"}
        hb = date_box(render(e, himg, dict(DATE, **HALF)), render(e, himg, HALF))
        check("a half frame held level carries the date upright (wide, lower right)",
              hb is not None and (hb[1] - hb[0]) > 2.5 * (hb[3] - hb[2]) and hb[0] > 0.4 * 900 and hb[2] > 0.7 * 1200,
              f"box x {hb[0]}-{hb[1]}, y {hb[2]}-{hb[3]}" if hb else "no date")
        half = render(e, himg, dict(S135, overscan_format="135_half"))
        hpx = 24.0 / 1200
        check("135_half canvas: the film's width across, the frame plus ~1 mm along",
              34.8 < half.shape[0] * hpx <= 35.2 and 18.7 < half.shape[1] * hpx < 19.1,
              f"{half.shape[1] * hpx:.2f} x {half.shape[0] * hpx:.2f} mm")
        # with overscan on, a turned full frame's date also runs along the film
        pov = render(e, pimg, dict(S135))
        pod = date_box(render(e, pimg, dict(S135, **DATE)), pov)
        check("with overscan, a turned full frame's date runs along the film too",
              pod is not None and (pod[3] - pod[2]) > 2.5 * (pod[1] - pod[0]),
              f"box x {pod[0]}-{pod[1]}, y {pod[2]}-{pod[3]}" if pod else "no date")
        dat = render(e, img, dict(S135, date_imprint_active=True, date_imprint_style="data",
                                  date_imprint_text="Av 1/125 F2.8 ISO 200"))
        base = render(e, img, S135)
        dd = np.abs(dat.astype(int) - base.astype(int))[..., :3].sum(-1)
        ys, xs = np.nonzero(dd > 2000)
        gate_x0 = (dat.shape[1] - 1200) / 2
        check("data style prints between frames, outside the picture", len(xs) > 50 and xs.max() < gate_x0 + 2,
              f"{len(xs)} px, x <= {xs.max() if len(xs) else -1}")
        # The owner's frame number (2026-10-03): 0 is the seed's draw, byte for
        # byte; a number set changes the marks on every layout that numbers
        # frames, and two numbers differ from each other.
        for fmt, img_, stock in (("135", img, "kodak_portra_400"), ("120_6x7", frame(725, 900), "kodak_gold_200"),
                                 ("120_6x7", frame(725, 900), "fujifilm_pro_400h")):
            base_ = dict(S135, overscan_format=fmt, film_stock=stock)
            n0 = render(e, img_, base_)
            n0b = render(e, img_, dict(base_, overscan_frame_number=0))
            n7 = render(e, img_, dict(base_, overscan_frame_number=7))
            n8 = render(e, img_, dict(base_, overscan_frame_number=8))
            check(f"frame number 0 is the seeded draw ({stock}, {fmt})", np.array_equal(n0, n0b))
            check(f"frame number 7 changes the edge ({stock}, {fmt})", not np.array_equal(n0, n7))
            check(f"frame numbers 7 and 8 differ ({stock}, {fmt})", not np.array_equal(n7, n8))
        try:
            render(e, frame(1800, 600), S135)
            check("a frame that is not the gate's shape is refused", False, "it rendered")
        except spk.EngineError as err:
            check("a frame that is not the gate's shape is refused", "gate's shape" in str(err), str(err)[:90])
        for fmt, (w, h) in (("135_half", (900, 1200)), ("120_645", (900, 667)), ("120_6x6", (700, 700)), ("120_6x7", (725, 900))):
            try:
                render(e, frame(w, h), {"overscan_active": True, "overscan_format": fmt})
                check(f"a {w} x {h} frame is the {fmt} gate's shape", True)
            except spk.EngineError as err:
                check(f"a {w} x {h} frame is the {fmt} gate's shape", False, str(err)[:90])
        try:
            render(e, img, dict(DATE, date_imprint_style="neon"))
            check("an unknown date style is refused", False, "it rendered")
        except spk.EngineError as err:
            check("an unknown date style is refused", "neon" in str(err), str(err)[:80])

        # A reprint of a film canvas. The print side masks the holes with the
        # layout of the frame it is printing, and one session reprints several:
        # the live tier after the full one has rendered, and any tier after a
        # print-layer edit has rebuilt the pipeline. Every case is compared
        # with a fresh session rendering the same parameters, pixel for pixel.
        # A frame larger than the live tier, so the two tiers' canvases differ.
        big = frame(3000, 2000)

        def reprint_case(name, steps, final):
            s = e.open(big, dict(BASE, **S135))
            try:
                try:
                    out = steps(s)
                except spk.EngineError as err:
                    check(name, False, str(err)[:90])
                    return
            finally:
                s.close()
            want = render(e, big, dict(S135, **final), tier="live")
            check(name, out.shape == want.shape and np.array_equal(out, want), f"{out.shape[:2]}")

        def live_after_full(s):
            s.render("live"); s.render("full")
            return s.render("live", reprint=True)[0]
        reprint_case("the live tier reprints after the full tier has rendered", live_after_full, {})

        def live_edit_after_full(s):
            s.render("live"); s.render("full")
            s.set_params({"print_exposure": 0.7})
            return s.render("live", reprint=True)[0]
        reprint_case("a live print edit reprints after the full tier has rendered", live_edit_after_full,
                     {"print_exposure": 0.7})

        for field, value in (("print_stock", "kodak_portra_endura"), ("scan_film", True),
                             ("digital_intermediate", True), ("extended_dynamic_range", True)):
            def rebuilt(s, field=field, value=value):
                s.render("live")
                s.set_params({field: value})
                return s.render("live", reprint=True)[0]
            reprint_case(f"a reprint after {field} rebuilt the pipeline", rebuilt, {field: value})

        s = e.open(big, dict(BASE, **S135))
        try:
            s.render("live")
            di, _ = s.render_digital_intermediate()
            want = render(e, big, dict(S135, digital_intermediate=True), tier="full")
            check("the Digital Intermediate export of a film canvas", di.shape == want.shape, f"{di.shape[:2]}")
        except spk.EngineError as err:
            check("the Digital Intermediate export of a film canvas", False, str(err)[:90])
        finally:
            s.close()

        # Marks stay where they belong: a long edge text ends before the next
        # frame number, and a date too large or too far inset for the frame
        # stays inside it instead of running off its edge.
        # The 135 slot is 30.1 mm at 1.15 mm caps (~1.16 mm a character with
        # tracking): 26 characters, cut back to the last whole word.
        long_ = render(e, img, dict(S135, overscan_edge_text="KODAK " * 50))
        cut = render(e, img, dict(S135, overscan_edge_text="KODAK KODAK KODAK KODAK"))
        other = render(e, img, dict(S135, overscan_edge_text="KODAK KODAK KODAK KODA"))
        check("a long edge text is cut to the words that fit its slot",
              np.array_equal(long_, cut) and not np.array_equal(long_, other))
        big = render(e, img, dict(DATE, date_imprint_size=3.0, date_imprint_inset_x=0.0, date_imprint_inset_y=0.0))
        far = render(e, img, dict(DATE, date_imprint_inset_x=30.0, date_imprint_inset_y=30.0))
        bare = render(e, img, {"film_format_mm": 36.0})
        for name, r in (("size 3 at inset 0", big), ("inset 30 mm", far)):
            dd = np.abs(r.astype(int) - bare.astype(int))[..., :3].sum(-1)
            ys, xs = np.nonzero(dd > 2000)
            # the lcd face at size 3 is ~3.9 mm tall and ~26 mm wide: all of it in the 36 x 24 frame
            check(f"the date at {name} stays inside the frame", len(xs) > 500 and xs.max() < 1200 - 2 and ys.max() < 800 - 2
                  and (xs.max() - xs.min()) * px > 6.0, f"{len(xs)} px, x {xs.min() if len(xs) else -1}-{xs.max() if len(xs) else -1}")
        # --- the panoramic long formats and the carrier (answer sheet C1-C7) ---
        for fmt, (gl, gs), film_w in (("135_xpan", (65.0, 24.0), 35.0), ("120_6x12", (112.0, 56.0), 61.0),
                                      ("120_6x17", (168.0, 56.0), 61.0)):
            fw = 1200
            fh = int(round(fw * gs / gl))
            pimg_ = frame(fw, fh)
            P = {"overscan_active": True, "overscan_format": fmt, "overscan_edge_text": "KODAK PORTRA 400"}
            r0 = render(e, pimg_, P)
            ppx = gl / fw
            check(f"{fmt} renders the film's width and no more, and the frame along",
                  film_w - 0.25 < r0.shape[0] * ppx < film_w + 0.25 and gl + 1.0 < r0.shape[1] * ppx < gl + 5.0,
                  f"{r0.shape[1] * ppx:.2f} x {r0.shape[0] * ppx:.2f} mm")
            l0 = r0[..., :3].astype(float).mean(-1)
            # ... and what is at the canvas's edge is film -- its rebate, not a band of pure black
            check(f"{fmt} has no black band at its long edges",
                  np.median(l0[0]) > 0.02 * 65535 and np.median(l0[-1]) > 0.02 * 65535,
                  f"{np.median(l0[0]):.0f}, {np.median(l0[-1]):.0f}")
            r = render(e, pimg_, dict(P, overscan_carrier="black"))
            across, along = r.shape[0] * ppx, r.shape[1] * ppx
            check(f"{fmt} with a carrier renders the film's width, its carrier, and the frame along",
                  film_w + 0.5 < across < film_w + 1.0 and gl + 1.0 < along < gl + 5.0, f"{along:.2f} x {across:.2f} mm")
            lum = r[..., :3].astype(float).mean(-1)
            # the outermost rows are the carrier: black on every column, however the scan sits
            check(f"{fmt} shows a black carrier past both long edges when asked",
                  lum[0].max() < 0.02 * 65535 and lum[-1].max() < 0.02 * 65535, f"{lum[0].max():.0f}, {lum[-1].max():.0f}")
            op = render(e, pimg_, dict(P, overscan_carrier="open"))
            lo = op[..., :3].astype(float).mean(-1)
            check(f"{fmt} with an open carrier shows the scan's light there",
                  lo[0].min() > 0.9 * 65535 and lo[-1].min() > 0.9 * 65535, f"{lo[0].min():.0f}, {lo[-1].min():.0f}")
            inner = slice(int(1.5 / ppx), -int(1.5 / ppx))
            check(f"{fmt}: the carrier changes nothing on the film", np.array_equal(r[inner], op[inner]))
            r = r0
            dated = render(e, pimg_, dict(P, date_imprint_active=True, date_imprint_text="'26 10 1"))
            check(f"{fmt} carries no date", np.array_equal(r, dated))
        try:
            render(e, img, dict(S135, overscan_carrier="grey"))
            check("an unknown carrier is refused", False, "it rendered")
        except spk.EngineError as err:
            check("an unknown carrier is refused", "carrier" in str(err), str(err)[:80])
        # The tilt is capped by end travel (0.27 mm of the 0.40 mm carrier): over
        # many frames a 6x17 strip reaches the canvas's edge at a corner at most,
        # never along a length of it. At the old 0.35 degrees it travelled 0.52.
        worst = 0.0
        p617 = frame(1200, 400)
        for seed in range(1, 25):
            rr = render(e, p617, {"overscan_active": True, "overscan_format": "120_6x17", "overscan_frame_seed": seed,
                                  "overscan_carrier": "black"})
            ll = rr[..., :3].astype(float).mean(-1)
            # film in an edge row: a pixel more than half covered by it (the
            # film's own level is the rebate's, read 0.6 mm in from the edge)
            half = 0.5 * np.median(ll[int(0.6 * len(ll) / 61.8)])
            worst = max(worst, (ll[0] > half).mean(), (ll[-1] > half).mean())
        check("6x17 never tilts its film out of the carrier (24 frames)", worst < 0.15, f"{worst:.3f} of an edge row")
        # --- the half-frame pair: two exposures of one gate on one strip, and
        # where the gates are (spk_overscan_geometry) ---------------------------
        def geometry(img_, extra):
            p = dict(BASE); p.update(extra)
            s = e.open(img_, p)
            try:
                r_, _ = s.render("live")
                return r_, s.overscan_geometry()
            finally:
                s.close()
        hw, hh = 450, 600                                   # one half frame, 18 x 24
        adv = int(round(19.0 / (18.0 / hw)))                # the advance, in picture pixels
        both = np.zeros((hh, adv + hw, 3), np.float32)
        both[:, :hw] = frame(hw, hh, 1); both[:, adv:] = 0.6 * frame(hw, hh, 2)
        PAIR = {"overscan_active": True, "overscan_format": "135_half", "overscan_pair": True,
                "overscan_edge_text": "KODAK PORTRA 400"}
        pr, pg = geometry(both, PAIR)
        check("a pair renders one strip with two gates", pg.get("valid") and len(pg["gates"]) == 2, str(pg)[:120])
        ch_, cw_ = pr.shape[:2]
        widths = [(g[2] - g[0]) * cw_ for g in pg["gates"]]
        heights = [(g[7] - g[1]) * ch_ for g in pg["gates"]]
        check("each gate is one half frame on the canvas", all(abs(w_ - hw) < 3 for w_ in widths) and all(abs(h_ - hh) < 3 for h_ in heights),
              f"{widths} x {heights}")
        step = (pg["gates"][1][0] - pg["gates"][0][0]) * cw_
        check("the gates are one advance apart", abs(step - adv) < 2, f"{step:.1f} px for {adv}")
        # the gap between them is unexposed film: as dark as the rebate, and the pictures are not
        lum = pr[..., :3].astype(float).mean(-1)
        gx = int((pg["gates"][0][2] + pg["gates"][1][0]) * 0.5 * cw_)
        gy0, gy1 = int(pg["gates"][0][1] * ch_) + 20, int(pg["gates"][0][7] * ch_) - 20
        inside = lum[gy0:gy1, int(pg["gates"][0][0] * cw_) + 20:int(pg["gates"][0][2] * cw_) - 20].mean()
        check("the gap between the frames is unexposed film", lum[gy0:gy1, gx].mean() < 0.35 * inside,
              f"gap {lum[gy0:gy1, gx].mean():.0f}, picture {inside:.0f}")
        _, sg = geometry(frame(hw, hh), {"overscan_active": True, "overscan_format": "135_half"})
        check("a single frame has one gate", sg.get("valid") and len(sg["gates"]) == 1)
        _, og = geometry(img, {})
        check("no geometry with overscan off", og == {"valid": False}, str(og))
        d0 = render(e, both, dict(PAIR, date_imprint_active=True, date_imprint_text="'26 10 1"))
        d1 = render(e, both, dict(PAIR, date_imprint_active=True, date_imprint_text="'26 10 1", date_imprint_text_b="'26 10 3"))
        dd = np.abs(d1.astype(int) - d0.astype(int))[..., :3].sum(-1)
        ys, xs = np.nonzero(dd > 2000)
        check("the second frame carries its own date, in its own gate",
              len(xs) > 30 and xs.min() > pg["gates"][1][0] * cw_ and xs.max() < pg["gates"][1][2] * cw_,
              f"{len(xs)} px, x {xs.min() if len(xs) else -1}-{xs.max() if len(xs) else -1}")
        for bad, why in ((dict(PAIR, overscan_format="135"), "135_half"), ):
            try:
                render(e, both, bad)
                check("a pair on another format is refused", False, "it rendered")
            except spk.EngineError as err:
                check("a pair on another format is refused", why in str(err), str(err)[:80])
        # The camera turned: the film runs down the picture and the two frames
        # sit one above the other, the first at the top.
        tr, tg = geometry(np.ascontiguousarray(both.transpose(1, 0, 2)), PAIR)
        th_, tw_ = tr.shape[:2]
        tops = sorted(g[1] * th_ for g in tg.get("gates", []))
        check("a turned pair renders two gates, one above the other",
              tg.get("valid") and tg.get("vertical") and len(tops) == 2 and abs((tops[1] - tops[0]) - adv) < 2,
              f"tops {tops} for an advance of {adv}")
        tl = tr[..., :3].astype(float).mean(-1)
        gyt = int((tg["gates"][0][5] + tg["gates"][1][1]) * 0.5 * th_) if len(tops) == 2 else 0
        g0 = tg["gates"][0]
        xs_ = sorted(g0[0::2]); x0_, x1_ = int(xs_[0] * tw_) + 20, int(xs_[-1] * tw_) - 20
        ys_ = sorted(g0[1::2])
        check("the gap of a turned pair is unexposed film",
              tl[gyt, x0_:x1_].mean() < 0.35 * tl[int(ys_[0] * th_) + 20:int(ys_[-1] * th_) - 20, x0_:x1_].mean(),
              f"gap {tl[gyt, x0_:x1_].mean():.0f}")
        # --- a pair's two frames, each with its own Scene Placement and date ----
        BARE = {"film_format_mm": 37.0}
        none = render(e, both, BARE)
        SL = {"scene_latitude_highlight_knee": 0.5, "scene_latitude_highlight_room": 1.0,
              "scene_latitude_shadow_knee": -0.5, "scene_latitude_shadow_room": 1.0}
        SLB = {"scene_latitude_b_highlight_knee": 0.5, "scene_latitude_b_highlight_room": 1.0,
               "scene_latitude_b_shadow_knee": -0.5, "scene_latitude_b_shadow_room": 1.0}
        split = (adv - 0.5 * (adv - hw)) / (adv + hw)            # the middle of the gap
        first = render(e, both, dict(BARE, scene_latitude_active=True, scene_latitude_split=split, **SL))
        second = render(e, both, dict(BARE, scene_latitude_split=split, scene_latitude_b_active=True, **SLB))
        whole = render(e, both, dict(BARE, scene_latitude_active=True, **SL))
        L_, R_ = slice(10, hw - 10), slice(adv + 10, adv + hw - 10)
        d = lambda a, b, s: int(np.abs(a[:, s, :3].astype(int) - b[:, s, :3].astype(int)).max())
        # (a few codes cross the gap: halation and diffusion are the film's, and one piece of film)
        check("the first frame's placement changes the first frame only",
              d(first, none, L_) > 500 and d(first, none, R_) <= 8, f"left {d(first, none, L_)}, right {d(first, none, R_)}")
        check("the second frame's placement changes the second frame only",
              d(second, none, R_) > 500 and d(second, none, L_) <= 8, f"left {d(second, none, L_)}, right {d(second, none, R_)}")
        check("without a split one curve covers the piece", d(whole, none, L_) > 500 and d(whole, none, R_) > 500)
        check("a split frame's own half matches the unsplit curve", d(first, whole, L_) <= 2, f"{d(first, whole, L_)} codes")
        # In strips (RFC-020) a strip is part of the piece: where the second
        # frame starts is a place in the frame, and a strip of a piece held
        # upright is wider than it is tall. Read by its own shape, the second
        # curve fell across the picture instead of along it.
        for held, piece in (("level", both), ("turned", np.ascontiguousarray(both.transpose(1, 0, 2)))):
            placed = dict(BARE, scene_latitude_split=split, scene_latitude_b_active=True, **SLB)
            unstriped = render(e, piece, placed, tier="full")
            for rows in (64, piece.shape[0] // 3 + 1):
                striped = render(e, piece, dict(placed, striped=True, strip_rows=rows), tier="full")
                off = (np.abs(striped[..., :3].astype(int) - unstriped[..., :3].astype(int))
                       if striped.shape == unstriped.shape else None)
                check(f"a {held} pair's second placement in {rows}-row strips is the whole render's",
                      off is not None and int(off.max()) == 0,
                      "shapes differ" if off is None else f"max {int(off.max())} codes, {100 * (off > 0).mean():.1f}% of samples")
        s = e.open(both, dict(BASE, **BARE))
        try:
            s.render("live")
            fl = s.scene_latitude({"region": [0.0, 0.0, hw / (adv + hw), 1.0]})
            fr = s.scene_latitude({"region": [adv / (adv + hw), 0.0, 1.0, 1.0]})
            fa = s.scene_latitude({})
        finally:
            s.close()
        key = lambda f: json.dumps(f.get("scene"), sort_keys=True)
        check("the Fit measures one frame of a pair when given its region",
              key(fl) != key(fr) and key(fl) != key(fa), key(fl)[:90])
        # The date on a pair with no film edge: each frame's own, in its own frame.
        DP = dict(BARE, overscan_format="135_half", overscan_pair=True, date_imprint_active=True)
        d_none = render(e, both, dict(BARE))
        d_two = render(e, both, dict(DP, date_imprint_text="'26 10 1", date_imprint_text_b="'26 10 3"))
        d_one = render(e, both, dict(DP, date_imprint_text="'26 10 1"))
        on = lambda a: np.nonzero(np.abs(a.astype(int) - d_none.astype(int))[..., :3].sum(-1) > 2000)[1]
        x2, x1 = on(d_two), on(d_one)
        check("a pair without a film edge carries a date in each frame",
              len(x2) > 100 and (x2 < hw).sum() > 30 and (x2 >= adv).sum() > 30 and ((x2 >= hw) & (x2 < adv)).sum() == 0,
              f"{len(x2)} px: {(x2 < hw).sum()} left, {(x2 >= adv).sum()} right")
        check("with no second text only the first frame is dated", len(x1) > 30 and (x1 >= adv).sum() == 0 and x1.max() < hw,
              f"{len(x1)} px, x up to {x1.max() if len(x1) else -1}")

        # The lettering itself, against what the owner's strips measure (2026-10-04,
        # You_Still_Fucked_Film_Simulation/): each bar below is red on the 1.3.0 engine.
        def edge(img_, p):
            s = e.open(img_, dict(BASE, overscan_active=True, **p))
            try:
                r, _ = s.render("full")
                mm = s.overscan_geometry()["mm_per_px"]
            finally:
                s.close()
            return r[..., 0].astype(float), mm

        def runs(red, mm, t0, t1, s0=0.0, s1=1e9, join=0.07):
            """Lit stretches along the film in the band t0..t1 (mm), joined across gaps under `join` mm."""
            b = red[int(t0 / mm):int(t1 / mm), int(s0 / mm):min(red.shape[1], int(s1 / mm))]
            col = b.max(0)
            xs = np.flatnonzero(col > 0.5 * col.max())
            return [(a[0] * mm + s0, (a[-1] + 1) * mm + s0) for a in np.split(xs, np.flatnonzero(np.diff(xs) > join / mm) + 1)]

        # Kodak 120 (Gold200_6x7.png, 14.55 px/mm): "KODAK" 7.28 mm long in the extended
        # face, then 2.5 mm of bare film, then "200" 2.75 mm long. 1.3.0 drew 6.9, 1.0, 3.2.
        g, mm = edge(frame(2400, 1934), dict(film_stock="kodak_gold_200", overscan_format="120_6x7",
                                             overscan_edge_text="KODAK 200"))
        words = runs(g, mm, 0.5, 1.6, join=1.0)
        pair = next(((a, b) for a, b in zip(words, words[1:]) if b[0] - a[1] < 6.0 and a[1] - a[0] > 5.0), None)
        check("Kodak 120: the maker's word, a gap, then the stock's words", pair is not None, str(len(words)))
        if pair:
            head, tail = pair
            check("Kodak 120: KODAK is 7.0-7.7 mm long (the film's is 7.28)", 7.0 <= head[1] - head[0] <= 7.7,
                  f"{head[1] - head[0]:.2f} mm")
            check("Kodak 120: 2.2-2.9 mm between KODAK and 200 (the film's is 2.5), not a word space",
                  2.2 <= tail[0] - head[1] <= 2.9, f"{tail[0] - head[1]:.2f} mm")
            check("Kodak 120: 200 is 2.6-3.0 mm long (the film's is 2.75)", 2.6 <= tail[1] - tail[0] <= 3.0,
                  f"{tail[1] - tail[0]:.2f} mm")
        # Fujifilm 120 (Actual_Pro400h.jpg, 14.5 px/mm): caps 1.05 mm, 1.1 with the scan's
        # blur. 1.3.0 drew 1.17 mm with every cell full: 1.33 mm once developed.
        f, mm = edge(frame(2400, 1934), dict(film_stock="fujifilm_pro_400h", overscan_format="120_6x7",
                                             overscan_edge_text="FUJI PRO400H"))
        b = f[int(0.2 / mm):int(2.0 / mm)]
        lit_rows = np.flatnonzero(b.max(1) > 0.5 * b.max())
        cap = (lit_rows[-1] - lit_rows[0] + 1) * mm
        check("Fujifilm 120: the print stands 1.0-1.25 mm tall", 1.0 <= cap <= 1.25, f"{cap:.2f} mm")
        # Fujifilm's 135 slides (actual RDP III.jpg, 31 px/mm): "FUJI RDPIII" is eight glyphs --
        # the III is one -- a character every nine dots (1.03 mm), the words 1.8 mm apart. 1.3.0
        # drew ten runs (three separate I's), 0.88 mm a character, 0.8 mm between the words.
        sl, mm = edge(frame(2400, 1600), dict(film_stock="fujifilm_provia_100f", scan_film=True, overscan_format="135",
                                              overscan_edge_text="FUJI RDPIII", overscan_frame_number=36))
        gl = runs(sl, mm, 0.7, 2.0, 6.0, 34.0, join=0.05)
        check("Fujifilm 135 slide: FUJI RDPIII is eight glyphs, the III one of them", len(gl) == 8, str(len(gl)))
        if len(gl) == 8:
            check("Fujifilm 135 slide: a character every 1.00-1.06 mm (the film's is 1.03)",
                  1.00 <= gl[1][0] - gl[0][0] <= 1.06, f"{gl[1][0] - gl[0][0]:.3f} mm")
            check("Fujifilm 135 slide: the words stand 1.5-2.1 mm apart", 1.5 <= gl[4][0] - gl[3][1] <= 2.1,
                  f"{gl[4][0] - gl[3][1]:.2f} mm")
        # ... and it is printed in dots ("fujifilm ones are dotted and yours are just connected
        # lines", the owner): along a bar of the frame number the ink dips between one dot and
        # the next, every 0.1155 mm, and that beat is the strongest thing in the bar. Bars drawn
        # as rectangles -- 1.3.0, and the first attempt at this -- have no beat there (0.003 and
        # 0.0004 of the ink against 0.006), and something else is stronger.
        band_ = sl[int(0.2 / mm):int(2.0 / mm), int(0.7 / mm):int(4.0 / mm)]
        row = band_[int(np.argmax(band_.sum(1)))]
        lit_ = np.flatnonzero(row > 0.5 * row.max())
        bar = max(np.split(lit_, np.flatnonzero(np.diff(lit_) > 1) + 1), key=len)[3:-3]
        prof = row[bar] / row[bar].mean() - 1.0
        spec = np.abs(np.fft.rfft(prof * np.hanning(len(prof)), 4096)) / len(prof)
        per = mm / np.maximum(np.fft.rfftfreq(4096), 1e-9)          # mm per cycle
        beat = spec[(per > 0.108) & (per < 0.123)].max()
        other = spec[((per > 0.03) & (per < 0.09)) | ((per > 0.16) & (per < 0.6))].max()
        # (0.004: the dots are 0.114 mm across, nearly touching along the film, so the dip is shallow)
        check("Fujifilm 135 slide: the frame number is dots 0.1155 mm apart", beat > 0.004 and beat > 2 * other,
              f"beat {beat:.4f}, strongest elsewhere {other:.4f}")

        # --- the date and the shooting data together, and a date on 120 (1.3.1) ---
        # They were one choice of face, so a 135 frame carried its date or its data and never
        # both, and no 120 format but 645 printed anything ("why data and date cannot be printed
        # at the same time where they should ... Still No Date at all on 120 backs", the owner).
        def changed(a, b):
            return np.abs(a[..., :3].astype(int) - b[..., :3].astype(int)).max(-1) > 2000
        D135 = dict(S135, date_imprint_active=True, date_imprint_text="'26 10 4")
        bare135 = render(e, img, S135)
        d_only = changed(render(e, img, D135), bare135)
        d_both = changed(render(e, img, dict(D135, date_imprint_data_text="1/125 F2.8 A 50mm")), bare135)
        gx = int(0.9 / px)                                  # the gap before the frame, along the film
        check("135: the date alone prints in the frame and nothing between frames",
              d_only[:, gx * 2:].sum() > 200 and d_only[:, :gx].sum() == 0, f"{d_only[:, gx * 2:].sum()}, {d_only[:, :gx].sum()}")
        check("135: with the data asked for, the date is still in the frame",
              np.array_equal(d_both[:, gx * 2:], d_only[:, gx * 2:]), f"{d_both[:, gx * 2:].sum()} px")
        check("135: ... and the data is between the frames, at the same time",
              d_both[:, :gx].sum() > 60, f"{d_both[:, :gx].sum()} px")
        for fmt, (gl, gs) in (("120_645", (56.0, 41.5)), ("120_6x6", (56.0, 56.0)), ("120_6x7", (69.5, 56.0)),
                              ("120_6x8", (76.0, 56.0)), ("120_6x9", (84.0, 56.0))):
            fw = 1200 if gl >= gs else int(round(1200 * gl / gs))
            fh = int(round(fw * gs / gl))
            im_ = frame(fw, fh)
            E120 = {"overscan_active": True, "overscan_format": fmt, "overscan_edge_text": "KODAK PORTRA 400"}
            b0 = render(e, im_, E120)
            dd = changed(render(e, im_, dict(E120, date_imprint_active=True, date_imprint_text="'26 10 4")), b0)
            check(f"{fmt} prints a date, in the margin", dd.sum() > 40, f"{dd.sum()} px")
            both = changed(render(e, im_, dict(E120, date_imprint_active=True, date_imprint_text="'26 10 4",
                                                date_imprint_data_text="1/125 F2.8 A 50mm")), b0)
            check(f"{fmt} prints the data beside it without moving the date",
                  both.sum() > dd.sum() + 60 and (both & dd).sum() == dd.sum(), f"{both.sum()} px against {dd.sum()}")

    # --- CineStill 800T's own edge (the owner's screenshots, 2026-10-23) ---
    # A product profile, so the engine gets the product's profiles laid over its resources.
    # Each bar below is red on the engine before the stock had a layout of its own, which drew
    # Kodak's (name caps 1.22 mm, "13" 1.40 mm tall 0.14 mm in, "12A" 17.5 mm after "12", the
    # name on 120's top band, tan ink).
    with tempfile.TemporaryDirectory() as tmp, spk.Engine(dylib=a.dylib, resources=product_overlay(tmp)) as e:
        CS = dict(BASE, film_stock="cinestill_800t", overscan_active=True, overscan_edge_text="CINESTILL 800T",
                  overscan_frame_number=12, overscan_camera_seed=7, overscan_frame_seed=3)

        def cs_render(img_, fmt):
            s = e.open(img_, dict(CS, overscan_format=fmt))
            try:
                r, _ = s.render("full")
                g = s.overscan_geometry()
            finally:
                s.close()
            return r[..., :3].astype(float) / 257.0, g

        def lit_runs(b, mm, join):
            col = b.max(0)
            xs = np.flatnonzero(col > 0.5 * col.max())
            return [(a_[0] * mm, (a_[-1] + 1) * mm) for a_ in np.split(xs, np.flatnonzero(np.diff(xs) > join / mm) + 1)]

        c, g = cs_render(frame(2400, 1610), "135")
        mm = g["mm_per_px"]
        red = c[..., 0]
        H = red.shape[0]
        # the name band, the film's edge to the perforations
        nb = red[int(0.05 / mm):int(1.85 / mm)]
        rows = np.flatnonzero(nb.max(1) > 0.5 * nb.max())
        cap = (rows[-1] - rows[0] + 1) * mm
        check("CineStill 135: the name's caps stand 1.40-1.62 mm (the strips' 1.47, 1.51 developed)", 1.40 <= cap <= 1.62,
              f"{cap:.2f} mm")
        chars = [r_ for r_ in lit_runs(nb, mm, 0.03) if 1.0 <= r_[1] - r_[0] <= 1.45]
        pitch = float(np.median(np.diff([r_[0] for r_ in chars]))) if len(chars) > 3 else 0.0
        check("CineStill 135: a character every 1.33-1.42 mm (the strips' 1.38)", 1.33 <= pitch <= 1.42, f"{pitch:.3f} mm")
        ink = c[int(0.05 / mm):int(1.85 / mm)][nb > 0.5 * nb.max()]
        hue = ink[ink.sum(1) >= np.percentile(ink.sum(1), 66)].mean(0)
        gr, br = hue[1] / hue[0], hue[2] / hue[0]
        check("CineStill: the print is yellow to orange, G/R 0.65-0.90 and B/R under 0.30 (scans: .59-.97, .16-.35)",
              0.65 <= gr <= 0.90 and br < 0.30, f"({gr:.2f}, {br:.2f})")
        # the number band: "12" standing on the film's edge, then the arrow and "12A" a half frame on
        bb = red[H - int(1.95 / mm):]
        groups = lit_runs(bb, mm, 0.45)
        big = [gr_ for gr_ in groups if 2.6 <= gr_[1] - gr_[0] <= 3.6]
        tall, foot = 0.0, 9.0
        if big:
            nb_ = bb[:, int(big[0][0] / mm):int(big[0][1] / mm)]
            brows = np.flatnonzero(nb_.max(1) > 0.5 * bb.max())
            tall, foot = (bb.shape[0] - brows[0]) * mm, (bb.shape[0] - 1 - brows[-1]) * mm
        check("CineStill 135: the frame number stands 1.65-1.90 mm tall on the film's edge (the strips' 1.78)",
              1.65 <= tall <= 1.90 and foot < 0.10, f"{tall:.2f} mm, {foot:.2f} mm from the edge")
        nxt = [gr_ for gr_ in groups if big and gr_[0] > big[0][1] + 5.0]
        gap = nxt[0][0] - big[0][0] if big and nxt else 0.0
        check("CineStill 135: the arrow and 12A start 18.2-18.6 mm after 12 (18.3 and 18.5 on two rolls)",
              18.2 <= gap <= 18.6, f"{gap:.2f} mm")

        c, g = cs_render(frame(2400, 1934), "120_6x7")
        mm = g["mm_per_px"]
        red = c[..., 0]
        q = g["gates"][0]
        gt, gb = min(q[1::2]) * red.shape[0], max(q[1::2]) * red.shape[0]
        below = red[int(gb) + 2:]
        name = [r_ for r_ in lit_runs(below, mm, 0.6) if 10.0 <= r_[1] - r_[0] <= 12.5]
        check("CineStill 120: the name runs 10.5-12.2 mm along the edge under the frame (the frames' 11.4)",
              len(name) >= 1 and all(10.5 <= r_[1] - r_[0] <= 12.2 for r_ in name),
              str([round(float(r_[1] - r_[0]), 2) for r_ in name]))
        above = red[:int(gt) - 1]
        wedges = [r_ for r_ in lit_runs(above, mm, 0.05) if 3.0 <= r_[1] - r_[0] <= 3.8]
        check("CineStill 120: a wedge 3.2-3.6 mm long by each count above the frame (the frames' 3.4)",
              len(wedges) >= 1 and all(3.2 <= r_[1] - r_[0] <= 3.6 for r_ in wedges),
              str([round(float(r_[1] - r_[0]), 2) for r_ in wedges]))
        if len(wedges) >= 2:
            check("CineStill 120: the counts are 39.0-40.0 mm apart (38.8-39.9 on three frames)",
                  39.0 <= wedges[1][0] - wedges[0][0] <= 40.0, f"{wedges[1][0] - wedges[0][0]:.2f} mm")

    print(f"{failures} failure(s)")
    return 1 if failures else 0


def product_overlay(tmp):
    """engine/resources with the product's profiles laid over it, by symlink (as bw_checks.py does)."""
    engine = Path(__file__).resolve().parents[1]
    res = Path(tmp) / "resources"
    (res / "profiles").mkdir(parents=True)
    for f in (engine / "resources").iterdir():
        if f.name != "profiles":
            os.symlink(f, res / f.name)
    # Vulkan builds keep their compiled kernels beside the staged resources, not in engine/resources.
    staged = os.environ.get("SPEKTRALAB_ENGINE_RESOURCES")
    if staged and (Path(staged) / "vulkan").is_dir() and not (res / "vulkan").exists():
        os.symlink(Path(staged) / "vulkan", res / "vulkan")
    for d in (engine / "resources" / "profiles", engine / "resources_product" / "profiles"):
        for f in d.glob("*.json"):
            dst = res / "profiles" / f.name
            if dst.exists() or dst.is_symlink():
                dst.unlink()
            os.symlink(f, dst)
    return res


if __name__ == "__main__":
    sys.exit(main())
