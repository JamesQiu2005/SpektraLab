#!/bin/bash
# Trash, Put Back, Delete, Empty and linked Capture One in a real Debug app.
# tools/trash_check.sh [--out DIR] [--app PATH] [-- --language ja]
# Use -- --trash-native for actual in-window Delete, Image menu and alert controls.
# All inputs, libraries, defaults, application data and moved originals are
# synthetic and disposable. Never enumerate the user's own Trash.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$here/build/trash-check"; app="$here/build/DerivedData/Build/Products/Debug-maccatalyst/SpektraLab.app"; extra=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out=$2; shift 2 ;;
    --app) app=$2; shift 2 ;;
    --) shift; extra+=("$@"); break ;;
    *) echo "unknown: $1"; exit 2 ;;
  esac
done
mkdir -p "$out/captures"; out=$(CDPATH= cd -- "$out" && pwd)
[[ -x "$app/Contents/MacOS/SpektraLab" ]] || { echo "no app at $app (build Debug first)"; exit 2; }
source "$here/tools/check_app.sh"; check_app_isolate "$app"
temp=$(mktemp -d "${TMPDIR:-/tmp}/trash-check.XXXXXX")
name="spk-trash-$(uuidgen | cut -c1-12)"; suite="spk.trash-check.$name"; disk=""
cleanup() {
  if [[ -n "$disk" ]] && ! hdiutil detach -quiet "$disk"; then
    echo "Could not detach scratch image $disk ($temp)" >&2
    exit 1
  fi
  defaults delete "$suite" > /dev/null 2>&1 || true
  rm -rf "$temp"
  check_app_cleanup 2> /dev/null || true
}
trap cleanup EXIT; trap 'exit 130' INT TERM
mountpoint="/Volumes/$name"
[[ ! -e "$mountpoint" ]]
hdiutil create -quiet -size 300m -fs APFS -volname "$name" "$temp/disk.dmg"
hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$mountpoint" "$temp/disk.dmg"
disk=$mountpoint
python3 - "$disk" <<'PY'
from pathlib import Path
import os, struct, sys, zlib
root = Path(sys.argv[1])
if not root.is_mount() or root.stat().st_dev == Path.home().stat().st_dev:
    raise RuntimeError("an isolated test volume is required")
def chunk(kind, data):
    return struct.pack(">I",len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
rows = b''.join(b'\0' + bytes((x + y) % 256 for x in range(256*3)) for y in range(160))
(root / 'source.png').write_bytes(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR',struct.pack(">IIBBBBB",256,160,8,2,0,0,0)) +
                                  chunk(b'IDAT', zlib.compress(rows)) + chunk(b'IEND', b''))
PY
sips -s format jpeg "$disk/source.png" --out "$disk/a.jpg" >/dev/null
mkdir -p "$temp/captures" "$disk/Home" "$disk/Linked/Session/Capture" "$disk/Linked/Session/Trash"
python3 "$here/tools/variant_c1_fixture.py" "$here/tools/fixtures/capture_one_16_8_schema.sql" \
    "$disk/Linked" "$disk/a.jpg" "$disk/a.jpg"
printf 'synthetic' > "$disk/Linked/Session/Session.cosessiondb"
cp "$disk/a.jpg" "$disk/Linked/Session/Capture/active.jpg"
cp "$disk/a.jpg" "$disk/Linked/Session/Trash/trashed.jpg"
python3 - "$disk/Linked/Variants.cocatalog/Variants.cocatalogdb" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute('UPDATE ZIMAGE SET ZISTRASHED=1 WHERE ZIMAGEUUID=?', ('IMG-C',))
PY
census() { (cd "$disk/Linked" && find . -type f -exec shasum -a 256 '{}' + | LC_ALL=C sort); }
census >"$out/before.sha256"
# A genuine schema 3 fixture, including a legacy Trash member that has no
# trustworthy identity. The first prompt must explain the optional upgrade.
python3 - "$app/Contents/Helpers/spklib-host" "$disk" <<'PY'
import json, sqlite3, shutil, subprocess, sys
from pathlib import Path
root = Path(sys.argv[2])
legacy = root / 'Legacy.spkcatalog'
original = root / 'legacy.jpg'
shutil.copyfile(root / 'a.jpg', original)
with subprocess.Popen([sys.argv[1], '--store', str(root / 'FixtureStore')], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as host:
    if json.loads(host.stdout.readline()).get('event') != 'ready':
        raise RuntimeError('missing helper')
    def call(method, **params):
        print(json.dumps(dict(method=method, id=1, params=params)), file=host.stdin, flush=True)
        return json.loads(host.stdout.readline())['result']
    library = call('library.create', path=str(legacy))['library']
    row = call('images.add', library=library, items=[str(original)], mode='reference')['results'][0]['image']
    call('images.trash', library=library, images=[row], trashed=True)
    call('library.close', library=library)
    call('host.shutdown')
with sqlite3.connect(legacy / 'Library.spkdb') as db:
    db.executescript("DROP TABLE image_identity; DROP TABLE scan_exclusion; ALTER TABLE image DROP COLUMN clock_offset;"
                     " ALTER TABLE variant DROP COLUMN rejected; UPDATE meta SET value='3' WHERE key='schema_version';")
PY
run_app() {
  local log=$1; shift
  # The isolated process exits itself. -W keeps every launch inside the shared lock.
  open -g -n -W --env "CFFIXED_USER_HOME=$disk/Home" --stdout "$temp/$log" --stderr "$temp/$log.stderr" "$app" --args \
    --library real --defaults-suite "$suite" --trash-check "$disk" --capture-window "$temp/captures" \
    --notify-tag "$name" --library-check-exit "$@" ${extra[@]+"${extra[@]}"}
  cp "$temp/$log" "$out/$log"
  cp "$temp/$log.stderr" "$out/$log.stderr"
  ditto "$temp/captures" "$out/captures"
  grep '^trash-check:' "$out/$log" || true
  grep -Eq '^trash-check: [1-9][0-9]* checks, 0 failures$' "$out/$log" || { tail -10 "$out/$log"; return 1; }
}
run_app run.log || {
  census >"$out/after.sha256"
  cmp "$out/before.sha256" "$out/after.sha256"
  exit 1
}
if [[ " ${extra[*]:-} " != *" --trash-native "* ]]; then
  run_app reopen.log --trash-reopen
fi
census >"$out/after.sha256"
cmp "$out/before.sha256" "$out/after.sha256"
echo 'trash-check: linked catalog, session and every original still byte-identical'
