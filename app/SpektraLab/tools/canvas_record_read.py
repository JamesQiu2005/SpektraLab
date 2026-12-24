#!/usr/bin/env python3
"""canvas_record_read.py OUT -- what canvas_record.swift saw of each zoom (OUT/frames.csv, the PHASE lines of
OUT/run.log): per frame, how far the overlay's middle is from the black square's it was laid on, in the screen's
pixels. Reads only; the judge is `--canvas-motion-check`'s own parts."""
import csv
import re
import sys


def main() -> int:
    out = sys.argv[1]
    rows = list(csv.DictReader(open(f"{out}/frames.csv")))
    phases = [(m[1], m[2], float(m[3])) for m in re.finditer(r"PHASE (\w+) (\w+) ([\d.]+)", open(f"{out}/run.log").read())]
    colour = {"repair": "accent", "mask": "red", "watermark": "accent", "compare": "white"}
    for name, way, t0 in phases:
        c, worst, seen, line, times = colour[name], 0.0, 0, [], []
        for r in rows:
            t = float(r["t"]) - t0
            if not -0.02 <= t <= 0.6 or int(r["black_n"]) < 40 or int(r[f"{c}_n"]) < 20:
                continue
            dx = (int(r[f"{c}_x0"]) + int(r[f"{c}_x1"]) - int(r["black_x0"]) - int(r["black_x1"])) / 2
            dy = (int(r[f"{c}_y0"]) + int(r[f"{c}_y1"]) - int(r["black_y0"]) - int(r["black_y1"])) / 2
            if name == "compare":
                # The line is the column with the most white in it (the grip and the labels are white too).
                dx, dy = int(r["line_x"]) + 0.5 - (int(r["black_x0"]) + int(r["black_x1"]) + 1) / 2, 0.0
            if name == "watermark":
                dy = 0.0
            side = int(r["black_x1"]) - int(r["black_x0"]) + 1
            if name == "mask":
                dy -= 2 * side        # the dab was laid that far under the square
            seen += 1
            times.append(t)
            worst = max(worst, abs(dx), abs(dy))
            line.append(f"{t*1000:.0f}ms {dx:+.1f},{dy:+.1f} ({side}px)")
        gaps = [b - a for a, b in zip(times, times[1:])]
        print(f"{name} {way}: {seen} frames, worst {worst:.1f} px, longest gap {1000*max(gaps or [0]):.1f} ms")
        print("   " + "  ".join(line))
    return 0


if __name__ == "__main__":
    sys.exit(main())
