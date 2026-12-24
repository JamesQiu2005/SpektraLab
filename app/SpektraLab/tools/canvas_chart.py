#!/usr/bin/env python3
"""canvas_chart.py OUT.png [WIDTH HEIGHT] -- a flat grey sRGB picture (6000 x 4000, code 118) with one black square of
1/100 of its width, its middle at (0.52, 0.48): what `--canvas-motion-check` lays each overlay on and reads the
picture's place by (Sources/Mac/Canvas/MacCanvasMotionCheck.swift). Standard library only."""
import struct
import sys
import zlib


def main() -> int:
    out = sys.argv[1]
    w, h = (int(sys.argv[2]), int(sys.argv[3])) if len(sys.argv) > 3 else (6000, 4000)
    half = w // 200
    cx, cy = round(w * 0.52), round(h * 0.48)
    plain = b"\x00" + b"\x76" * (3 * w)
    marked = b"\x00" + b"\x76" * (3 * (cx - half)) + b"\x00" * (6 * half) + b"\x76" * (3 * (w - cx - half))
    raw = b"".join(marked if cy - half <= y < cy + half else plain for y in range(h))

    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
    png += chunk(b"sRGB", b"\x00") + chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b"")
    with open(out, "wb") as f:
        f.write(png)
    return 0


if __name__ == "__main__":
    sys.exit(main())
