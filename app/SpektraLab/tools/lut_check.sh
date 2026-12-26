#!/bin/bash
# lut_check.sh -- the managed LUTs in the running Debug app (Sources/Mac/Edit/MacLUTCheck.swift; DESIGN 2.5.0 §7, traps
# 33 and 34): import with its refusals, two known tables on the page, a tile's copy and a 16-bit Display P3 export (the
# export's pixels held to the table's own arithmetic), Undo, missing and healed, HDR, off and 0 %, with window captures
# in <out>/captures. The app runs under a scratch home (CFFIXED_USER_HOME) and a defaults suite of its own (deleted at the
# end: trap 24), on a copy of one of the tree's pictures -- never the person's library, settings or LUTs.
#
#   tools/lut_check.sh [--out DIR] [--app PATH] [--self-test]
#
# Exit 0 when every step did what it should. About half a minute (seven exports of a small JPEG); a few seconds means
# nothing developed (read run.log before believing it). The zoom's detail is held to the export too, and an import's LUT
# lands only where the page still shows its frame (L7, two copies of the picture). --self-test runs it three times, each
# with a rule broken (`--lut-check-break export|zoom|import`), and passes when each run is red for its own reason.
set -euo pipefail
app_args=()
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$here/build/lut-check"; app="$here/build/DerivedData/Build/Products/Debug-maccatalyst/SpektraLab.app"; selftest=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out=$2; shift 2 ;;
    --app) app=$2; shift 2 ;;
    --self-test) selftest=1; shift ;;
    # The rest goes to the app: `-- --language zh-Hans -ui.scale 150` draws the pages in Chinese at 150 %.
    --) shift; app_args=("$@"); break ;;
    *) echo "unknown: $1"; exit 2 ;;
  esac
done
mkdir -p "$out"; out=$(CDPATH= cd -- "$out" && pwd)
bin="$app/Contents/MacOS/SpektraLab"
[[ -x "$bin" ]] || { echo "no app at $app (build Debug first)"; exit 2; }
source "$here/tools/check_app.sh"; check_app_isolate "$app"

run() {   # run DIR [extra arguments...]
  local dir=$1; shift
  local home; home=$(mktemp -d "${TMPDIR:-/tmp}/lut-check-home.XXXXXX")
  local suite="com.spektralab.check.lut.$$.$RANDOM"
  mkdir -p "$dir/captures" "$home/Desktop" "$home/in"
  if [[ ${1:-} == --strict-lut-check ]]; then
    for n in {01..10}; do cp "$here/SampleSources/overscan/plain_bund.jpg" "$home/in/photo-$n.jpg"; done
    shasum -a 256 "$home"/in/*.jpg > "$dir/inputs"
  else
    # Made 4800 px long, larger than the page's preview, so zooming past it reads a full render's detail (the zoom's
    # step; at 1200 px the preview is the whole picture and there is no detail to hold to the export). A second copy:
    # L7 moves the page to it while an import is on its way.
    sips -Z 4800 "$here/SampleSources/overscan/plain_bund.jpg" --out "$home/in/plain_bund.jpg" > /dev/null
    cp "$home/in/plain_bund.jpg" "$home/in/plain_bund_b.jpg"
  fi
  local status=0
  CFFIXED_USER_HOME="$home" "$bin" --library real --defaults-suite "$suite" --import "$home/in" --lut-interface --lut-check --out "$dir" \
      --capture-window "$dir/captures" "$@" ${app_args[@]+"${app_args[@]}"} > "$dir/run.log" 2>&1 || status=$?
  if [[ ${1:-} == --strict-lut-check ]]; then
    shasum -a 256 -c "$dir/inputs" > "$dir/checksums" || status=1
    [[ -s "$dir/lut-check.json" ]] || status=1
  fi
  defaults delete "$suite" > /dev/null 2>&1 || true
  rm -rf "$home"
  return $status
}

start=$(date +%s)
if [[ $selftest -eq 1 ]]; then
  # Each broken rule must turn the run red, for its own reason: an export without the LUT; the zoom's detail without
  # it (2.5.0 hardening); an import's LUT chosen for a frame the page no longer shows (2.5.0 hardening); and 2026-11-25's
  # review: every LUT missing before the library is read (L8), a missing LUT's reference something for Layer 2 to do
  # (L4), the export's summary read from the library as it is now with Remove allowed under an export (L9).
  caught=0
  for rule in "export:FAIL L2 .*the export's pixels are the table's own arithmetic" "zoom:FAIL L2 .*the zoom's detail against the export" \
              "import:FAIL L7 " "loading:FAIL L8 " "neutral:FAIL L4 a missing LUT's reference" "summary:FAIL L9 "; do
    name=${rule%%:*}; want=${rule#*:}
    status=0; run "$out/self-test-$name" --lut-check-break "$name" || status=$?
    if [[ $status -ne 0 ]] && grep -q "$want" "$out/self-test-$name/run.log"; then
      caught=$((caught + 1)); echo "  caught  $name:"; grep "FAIL" "$out/self-test-$name/run.log" | sed 's/^/      /'
    else
      echo "  NOT CAUGHT  $name (exit $status)"
    fi
  done
  echo "lut-check self-test: $caught of 6 broken rules caught, $(( $(date +%s) - start )) s"
  [[ $caught -eq 6 ]]; exit $?
fi
status=0; run "$out" || status=$?
echo "ran $(( $(date +%s) - start )) s, exit $status"
grep "^lut-check:" "$out/run.log" || true
if [[ $status -eq 0 ]]; then
  strict=$(mktemp -d "$out/strict.XXXXXX")
  run "$strict" --strict-lut-check || status=$?
  grep "^lut-check:" "$strict/run.log" || true
fi
exit "$status"
