"""fixtures.py -- where the harnesses' pictures are: none of them is in a checkout.

    from fixtures import find, roots
    find("A7m3/DSC03710.ARW")      # a Path, or None where this Mac has no such file

The camera files are gitignored and kept at a checkout's root, in `RAW_decode_tests/` (the set the app's checks have
read since 2.4: `raw_samples_check`, `libraw_decode_check`, `lens_check`); `tests/Test_image/`, the 1.x layout
these harnesses were written against, is read after it, for a Mac that still has one. They are looked for under, in
order, `SPEKTRALAB_FIXTURES_ROOT` (the nightly's variable: a main checkout), this checkout and the main checkout (a
worktree's git common directory), as `tools/gate.py`'s `dataset()` and `app/SpektraLab/tools/gate/fixtures.sh` do.

A harness that finds nothing says so and what it ran instead; it never reads a missing file as a pass (trap 26).
"""
from __future__ import annotations

import os
import subprocess
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
FOLDERS = ("RAW_decode_tests", "tests/Test_image")


def roots() -> list[Path]:
    out: list[Path] = []
    if os.environ.get("SPEKTRALAB_FIXTURES_ROOT"):
        out.append(Path(os.environ["SPEKTRALAB_FIXTURES_ROOT"]))
    out.append(REPO)
    common = subprocess.run(["git", "-C", str(REPO), "rev-parse", "--path-format=absolute", "--git-common-dir"],
                            capture_output=True, text=True).stdout.strip()
    if common:
        out.append(Path(common).parent)
    return list(dict.fromkeys(p.resolve() for p in out))


def find(rel: str) -> Path | None:
    """`rel` (`"A7m3/DSC03710.ARW"`, `"_smoke_1mp.tif"`) in the first fixture folder that has it."""
    for root in roots():
        for folder in FOLDERS:
            p = root / folder / rel
            if p.exists():
                return p
    return None


def where() -> str:
    """The folders looked in, for a message."""
    return ", ".join(str(r / f) for r in roots() for f in FOLDERS)
