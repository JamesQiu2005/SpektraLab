"""Check a rebuilt spkraw-host against a supported Bayer RAW with known white levels.

    python3 test_sample_bayer.py /path/to/spkraw-host /path/to/photo.NEF ...

Only the independent reference needs rawpy. Supply full-resolution RGBG
Bayer files (at least 256 x 256 visible pixels). No photograph is modified.
"""
import argparse
import json
import subprocess
from pathlib import Path

import rawpy


def check(helper, path):
    def call(*args, error=None):
        result = subprocess.run([helper, "sample-bayer", path, *map(str, args)],
                                stdout=subprocess.PIPE, timeout=60)
        reply = json.loads(result.stdout)
        if error:
            assert result.returncode == 2 and reply["ok"] is False and reply["error"] == error, reply
        else:
            assert result.returncode == 0 and reply["ok"] is True, reply
        return reply

    with rawpy.imread(str(path)) as raw:
        image = raw.raw_image_visible
        height, width = image.shape
        assert min(height, width) >= 256 and raw.color_desc == b"RGBG"
        order = raw.raw_colors_visible[:2, :2].flatten().tolist()
        assert sorted(order) == [0, 1, 2, 3] and raw.camera_white_level_per_channel
        for rect in [(0, 0, 2, 2), (14, 26, 160, 40), (width // 2 * 2 - 256, height // 2 * 2 - 256, 256, 256)]:
            x, y, w, h = rect
            reply = call(*rect)
            assert reply["rect"] == list(rect) and reply["order"] == order
            assert reply["black"] == raw.black_level_per_channel
            assert reply["white"] == raw.camera_white_level_per_channel
            assert reply["samples"] == image[y:y+h, x:x+w].flatten().tolist()
    for bad in [(), (0, 0, 2), (0, 0, 2, 2, 2), (-2, 0, 2, 2), (1, 0, 2, 2),
                (0, 1, 2, 2), (0, 0, 0, 2), (0, 0, 2, 3), (0, 0, 256, 258),
                (0, 0, 2**32, 2), (0, "2x", 2, 2)]:
        call(*bad, error="bad_request")
    for rect in [(width & ~1, 0, 2, 2), (0, height & ~1, 2, 2), (2**32-2, 0, 2, 2)]:
        call(*rect, error="outside")
    print(path.name, "passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("helper", type=Path)
    parser.add_argument("files", nargs="+", type=Path)
    args = parser.parse_args()
    if not __debug__:
        parser.error("Assertions must be enabled")
    for photo in args.files:
        check(args.helper.resolve(), photo.resolve())
