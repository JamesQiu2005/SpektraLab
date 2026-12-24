#!/bin/bash
# trash_check.sh -- the 废纸篓's ways out in the running Debug app (Sources/Mac/Library/MacTrashCheck.swift): Put Back, Delete…
# and Empty Trash…, in a SpektraLab catalog and in a folder opened by itself.
#
#   tools/trash_check.sh [--out DIR] [--app PATH]
#
# The pictures are copies on a small disk image of this run's own: what is deleted goes to that disk's Trash, and with it,
# never to the person's. The app has a scratch home, a defaults suite and a bundle identifier of its own.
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
rm -rf "$out"; mkdir -p "$out/captures"; out=$(CDPATH= cd -- "$out" && pwd)
[[ -x "$app/Contents/MacOS/SpektraLab" ]] || { echo "no app at $app (build Debug first)"; exit 2; }
source "$here/tools/check_app.sh"; check_app_isolate "$app"
home=$(mktemp -d "${TMPDIR:-/tmp}/trash-check-home.XXXXXX"); name="spk-trash-$$"; suite="spk.trash-check.$$"; disk=""
cleanup() {
  [[ -z "$disk" ]] || hdiutil detach -quiet -force "$disk" 2> /dev/null || true
  defaults delete "$suite" > /dev/null 2>&1 || true; rm -f "$HOME/Library/Preferences/$suite.plist"
  rm -rf "$home"; check_app_cleanup 2> /dev/null || true
}
trap cleanup EXIT; trap 'exit 130' INT TERM
hdiutil create -quiet -size 40m -fs APFS -volname "$name" "$home/disk.dmg"
hdiutil attach -quiet -nobrowse "$home/disk.dmg"; disk="/Volumes/$name"
cp "$here/SampleSources/scene_raw_srgb.jpg" "$home/a.jpg"
set +e
CFFIXED_USER_HOME="$home" "$app/Contents/MacOS/SpektraLab" --library real --defaults-suite "$suite" --trash-check "$home/out" \
  --trash-check-file "$home/a.jpg" --trash-check-disk "$disk" --capture-window "$out/captures" --library-check-exit ${extra[@]+"${extra[@]}"} > "$out/run.log" 2>&1
status=$?
set -e
grep '^trash-check:' "$out/run.log" || true
[[ $status -eq 0 ]] || tail -5 "$out/run.log"
exit $status
