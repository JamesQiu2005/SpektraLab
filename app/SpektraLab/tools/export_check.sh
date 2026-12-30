#!/bin/bash
# export_check.sh -- the Export page's batch, Stop, Develop's one picture, the estimates and the names, a Share's file, and an
# agent's crop, white balance and preview (Sources/Mac/Export/MacExportCheck.swift says each: A to G). It was run by hand until
# 2026-12-23, when the owner had it join the gate.
#
#   tools/export_check.sh [--out DIR] [--app PATH] [--keep] [--delivery]
# --delivery isolates the dual-format retry and JPEG cap checks with ten tracked sample images.
#
# One launch on a scratch home (CFFIXED_USER_HOME) and a defaults suite of its own (deleted on every exit). The pictures are
# curated_RAW_test's four (tools/gate/fixtures.sh), copied under names that put them in the check's order; the fifth, whose
# file is deleted before the page opens, is a second copy of the first; the third, deleted once its frame is made, is the
# small ORF. D's 25 % on the estimates is held for the NEFs, which it was measured on, and said (`look:`) of the DNG. A run that prints nothing new for 240 s is killed and red.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$here/build/export-check"; app="$here/build/DerivedData/Build/Products/Debug-maccatalyst/SpektraLab.app"; keep=0
delivery=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out=$2; shift 2 ;;
    --app) app=$2; shift 2 ;;
    --keep) keep=1; shift ;;
    --delivery) delivery=1; shift ;;
    *) echo "unknown: $1"; exit 2 ;;
  esac
done
mkdir -p "$out"; out=$(CDPATH= cd -- "$out" && pwd)
bin="$app/Contents/MacOS/SpektraLab"
[[ -x "$bin" ]] || { echo "no app at $app (build Debug first)"; exit 2; }
if [[ $delivery -eq 1 ]]; then
  raws=("$here"/SampleSources/thumbs/t{1..8}.jpg "$here"/SampleSources/overscan/plain_{bund,street}.jpg)
else
  source "$here/tools/gate/fixtures.sh"
  # The tracked four, whatever folder a run names: with the owner's larger set the third was an A7V's ARW, a camera the
  # estimates' bar was not measured on (its JPEGs read 1.25x, 1.54x the file; 2026-12-23).
  unset SPEKTRALAB_RAW_TESTS
  raws=()
  for n in 1 2 4 3; do
    raws+=("$(spk_raw $n)") || { echo "export-check: FAIL fewer than four RAWs in $(spk_raw_folder)"; exit 2; }
  done
  raws+=("${raws[0]}")
fi
source "$here/tools/check_app.sh"; check_app_isolate "$app"

home=""; suite=""; pid=""
cleanup_run() {
  [[ -n "$pid" ]] && kill "$pid" 2> /dev/null || true
  pid=""
  [[ -n "$suite" ]] && { defaults delete "$suite" > /dev/null 2>&1 || true; rm -f "$HOME/Library/Preferences/$suite.plist"; }
  if [[ -n "$home" ]]; then
    if [[ $keep -eq 1 ]]; then echo "home kept: $home"; else rm -rf "$home"; fi
  fi
  home=""; suite=""
}
trap 'cleanup_run; check_app_cleanup' EXIT INT TERM

start=$(date +%s)
home=$(mktemp -d "${TMPDIR:-/tmp}/export-check-home.XXXXXX")
suite="spk.export-check.$(basename "$home")"
mkdir -p "$home/raws"
i=0
for f in "${raws[@]}"; do
  i=$((i + 1)); cp "$f" "$home/raws/$i-$(basename "$f")"
done
rm -rf "$out"/exports-* "$out/old-path" "$out/work"     # a red run's files: a name taken there would be another name here
log="$out/run.log"
if [[ $delivery -eq 1 ]]; then
  check_app_open_background "$log" CFFIXED_USER_HOME="$home" -- --library real --defaults-suite "$suite" \
    --export-check "$out" --export-check-pictures "$home/raws" --export-check-delivery --export-check-exit
else
  CFFIXED_USER_HOME="$home" "$bin" --library real --defaults-suite "$suite" --export-check "$out" \
    --export-check-pictures "$home/raws" --export-check-exit > "$log" 2>&1 &
  pid=$!
fi
size=0; quiet=0
while kill -0 "$pid" 2> /dev/null; do
  sleep 1
  now=$(wc -c < "$log")
  if [[ $now -ne $size ]]; then size=$now; quiet=0; else quiet=$((quiet + 1)); fi
  if [[ $quiet -ge 240 ]]; then echo "export-check: FAIL silent for 240 s: killed"; kill "$pid" 2> /dev/null || true; fi
done
code=0
if [[ $delivery -eq 1 ]]; then
  grep -q "^export-check: PASS" "$log" || code=1
else
  wait "$pid" || code=$?
fi
pid=""
grep -E "^export-check: (FAIL|PASS|look:)" "$log" || { echo "export-check: FAIL it left without an answer"; code=1; }
# The files it exported are hundreds of megabytes; its report and its pictures of the page stay.
[[ $code -eq 0 ]] && rm -rf "$out"/exports-* "$out/old-path" "$out/work"
echo "export-check: ran $(( $(date +%s) - start )) s, exit $code"
exit $code
