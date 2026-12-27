#!/usr/bin/env python3
"""The one version Develop for Linux, Develop for Android and Develop Camera share.

    release_version.py current                 the version in desktop/package.json
    release_version.py next patch < tags.txt   the version to release, given the tags that exist (one per line)
    release_version.py set 1.2.1               write it into every file that carries it

`next`: a version already raised by hand above every develop-v* tag is released as it is; otherwise the highest of
the two is bumped (patch, minor or major). `set` stops, writing nothing, if a file does not hold the version exactly
where it is expected.

Android's versionCode is major * 1000000 + minor * 1000 + patch: what Tauri derives for the editor, written here for
the camera, so the two agree and always rise with the version.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TAG = re.compile(r"develop-v(\d+)\.(\d+)\.(\d+)$")
V = r"\d+\.\d+\.\d+"

# file, pattern (what stays before the version, the version, what stays after), occurrences
PLACES = [
    ("desktop/package.json", rf'(?m)^(  "version": "){V}(")', 1),
    ("desktop/package-lock.json", rf'("name": "spektralab",\n\s*"version": "){V}(")', 2),
    ("desktop/src-tauri/tauri.conf.json", rf'(?m)^(  "version": "){V}(")', 1),
    ("desktop/src-tauri/Cargo.toml", rf'(\[package\]\nname = "develop"\nversion = "){V}(")', 1),
    ("desktop/src-tauri/Cargo.lock", rf'(name = "develop"\nversion = "){V}(")', 1),
    ("desktop/src/windows/Dialogs.tsx", rf"(paths\?\.version \?\? '){V}(')", 1),
    ("camera/app/build.gradle.kts", rf'(versionName = "){V}(")', 1),
]
CAMERA_CODE = ("camera/app/build.gradle.kts", r"(versionCode = )(\d+)")


def fail(message):
    sys.exit(f"release_version: {message}")


def parse(text):
    if not re.fullmatch(V, text):
        fail(f"{text!r} is not a version like 1.2.3")
    parts = tuple(int(p) for p in text.split("."))
    if parts[1] > 999 or parts[2] > 999:
        fail(f"{text}: minor and patch must stay under 1000 (versionCode)")
    return parts


def show(parts):
    return ".".join(map(str, parts))


def current():
    text = (ROOT / "desktop/package.json").read_text(encoding="utf-8")
    found = re.search(rf'(?m)^  "version": "({V})"', text)
    return parse(found.group(1)) if found else fail("no version in desktop/package.json")


def next_version(bump, tags):
    here = current()
    released = [tuple(map(int, m.groups())) for m in map(TAG.search, tags) if m]
    latest = max(released, default=(0, 0, 0))
    if here > latest:
        return here
    major, minor, patch = latest
    return {"major": (major + 1, 0, 0), "minor": (major, minor + 1, 0), "patch": (major, minor, patch + 1)}[bump]


def set_version(parts):
    texts = {}
    for name, pattern, count in PLACES:
        text = texts.get(name) or (ROOT / name).read_text(encoding="utf-8")
        texts[name], n = re.subn(pattern, lambda m: m.group(1) + show(parts) + m.group(2), text)
        if n != count:
            fail(f"{name}: expected the version in {count} place(s), found {n}; nothing written")

    name, pattern = CAMERA_CODE
    code = parts[0] * 1_000_000 + parts[1] * 1_000 + parts[2]
    codes = re.findall(pattern, texts[name])
    if len(codes) != 1:
        fail(f"{name}: expected one versionCode, found {len(codes)}; nothing written")
    if code < int(codes[0][1]):
        fail(f"{name}: versionCode {code} is below the current {codes[0][1]}; nothing written")
    texts[name] = re.sub(pattern, rf"\g<1>{code}", texts[name])

    for name, text in texts.items():
        (ROOT / name).write_text(text, encoding="utf-8")
    print(f"{show(parts)} (versionCode {code}) in {len(texts)} files")


def main(args):
    if args == ["current"]:
        print(show(current()))
    elif len(args) == 2 and args[0] == "next" and args[1] in ("patch", "minor", "major"):
        print(show(next_version(args[1], sys.stdin.read().split())))
    elif len(args) == 2 and args[0] == "set":
        set_version(parse(args[1]))
    else:
        sys.exit(__doc__)


main(sys.argv[1:])
