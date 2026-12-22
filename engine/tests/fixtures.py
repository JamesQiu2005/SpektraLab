"""fixtures.py -- where the harnesses' RAW files are.

    from fixtures import find
    find("A7m3/DSC03710.ARW")      # a Path, or None where the folder has no such file

The folder is the repository's `curated_RAW_test/`, or the one SPEKTRALAB_RAW_TESTS names, as
`app/SpektraLab/tools/gate/fixtures.sh` has it for the app's checks. A file is found by its path there or, failing that,
by its name anywhere in it.

A harness that finds nothing says so and what it ran instead; it never reads a missing file as a pass (trap 26).
"""
from __future__ import annotations

import os
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]


def folder() -> Path:
    return Path(os.environ.get("SPEKTRALAB_RAW_TESTS") or REPO / "curated_RAW_test")


def find(rel: str) -> Path | None:
    root = folder()
    if (root / rel).exists():
        return root / rel
    return next(iter(sorted(root.rglob(Path(rel).name))), None) if root.is_dir() else None


def where() -> str:
    """The folder looked in, for a message."""
    return str(folder())
