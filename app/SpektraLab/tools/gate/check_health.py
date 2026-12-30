"""A crashed isolated copy never counts as a successfully detected mutant."""
from pathlib import Path
import json
import re
import sys


def crashed_bundle_id(header):
    """A matching path, parent or note is not the crashed process's identifier."""
    match = re.search(rb"(?m)^Identifier:[ \t]+([^\s]+)", header)
    if match:
        return match[1]
    # Apple .ips starts with one JSON metadata line. Some reports carry the
    # bundle only in the second object's bundleInfo, before its thread dumps.
    text = header.decode("utf-8", "replace").lstrip()
    try:
        metadata, end = json.JSONDecoder().raw_decode(text)
    except ValueError:
        return None  # still being written, try again at the next check
    if not isinstance(metadata, dict):
        return None
    bundle = metadata.get("bundleID")
    if bundle is None and isinstance(metadata.get("bundleInfo"), dict):
        bundle = metadata["bundleInfo"].get("CFBundleIdentifier")
    if isinstance(bundle, str):
        return bundle.encode()
    body = text[end:]
    match = re.search(r'"bundleInfo"\s*:\s*\{[^{}]*"CFBundleIdentifier"\s*:\s*"([^"]+)"', body)
    return match[1].encode() if match else None


class Reports:
    def __init__(self, ids, folders=None):
        self.ids = ids
        self.folders = folders or [p / "Library/Logs/DiagnosticReports" for p in (Path.home(), Path("/"))]
        self.before = self.snapshot()
        self.reported = set()

    def snapshot(self):
        result = {}
        for folder in self.folders:
            try:
                for path in folder.iterdir():
                    if path.name.startswith("SpektraLab") and path.suffix in (".ips", ".crash"):
                        try:
                            stat = path.stat()
                            result[path] = (stat.st_ino, stat.st_mtime_ns, stat.st_size)
                        except FileNotFoundError:
                            continue
            except FileNotFoundError:
                continue
            except PermissionError:
                print(f"gate: cannot inspect {folder}", file=sys.stderr)
        return result

    def failed(self):
        if self.reported:
            return True
        if not self.ids.exists():
            return False
        ids = set(self.ids.read_bytes().splitlines())
        for path, signature in self.snapshot().items():
            if self.before.get(path) == signature or path in self.reported:
                continue
            try:
                with path.open("rb") as f:
                    bundle = crashed_bundle_id(f.read(131072))
            except OSError as error:
                print(f"gate: cannot inspect {error}", file=sys.stderr)
                continue
            if bundle in ids:
                self.reported.add(path)
                print(f"gate: isolated app crashed ({path})", file=sys.stderr)
        return bool(self.reported)
