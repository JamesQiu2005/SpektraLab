#!/bin/bash
# batch_develop_check.sh -- Develop with Defaults (DESIGN 2.5.0 §5; Sources/Mac/LibraryUI/MacBatchDevelopCheck.swift).
#
#   tools/batch_develop_check.sh [--out DIR] [--app PATH] [--keep] [--self-test]
#   tools/batch_develop_check.sh --measure FOLDER [--out DIR]     # the memory and the pace over a folder of RAWs
#
# The app runs under a scratch home (CFFIXED_USER_HOME), a defaults suite of its own and a copy of the app with a bundle
# identifier of its own (check_app.sh), on copies of RAWs of RAW_decode_tests (the main checkout's, gitignored): without
# them the check says SKIPPED and exits 3 (trap 26: a skip is not a pass). Nothing of the screen is read.
# --self-test runs it once with `--batch-develop-check-break recheck` (a batch that trusts its first count), then step F
# alone once per defect of 2026-11-25 put back (`stopall`: Stop cancels a person's develops; `stocks`: frames made mid-batch
# take the film current then; `counts`: the line does not add up), and passes when every run is red; the plain run must
# be green. `--only-own [--break RULE]` runs step F alone (a few minutes), to show one rule red or green while working.
# --measure links FOLDER into a catalog read in place, develops the whole of it in one batch, and samples
# `footprint -p` of the app every 5 s beside the app's own samples: <out>/measure/measure.json and footprint.txt.
# A run that prints nothing new for 300 s is killed and red.
set -euo pipefail
app_args=()
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$here/build/batch-develop-check"; app="$here/build/DerivedData/Build/Products/Debug-maccatalyst/SpektraLab.app"; keep=0; selftest=0
measure=""; only_own=0; break_rule=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out=$2; shift 2 ;;
    --app) app=$2; shift 2 ;;
    --keep) keep=1; shift ;;
    --self-test) selftest=1; shift ;;
    --measure) measure=$2; shift 2 ;;
    --only-own) only_own=1; shift ;;
    --break) break_rule=$2; shift 2 ;;
    # The rest goes to the app: `-- --language zh-Hans -ui.scale 150` draws the pages in Chinese at 150 %.
    --) shift; app_args=("$@"); break ;;
    *) echo "unknown: $1"; exit 2 ;;
  esac
done
mkdir -p "$out"; out=$(CDPATH= cd -- "$out" && pwd)
bin="$app/Contents/MacOS/SpektraLab"
[[ -x "$bin" ]] || { echo "no app at $app (build Debug first)"; exit 2; }
source "$here/tools/check_app.sh"; check_app_isolate "$app"

raws=()
common=$(git -C "$here" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
for c in "$here/../../RAW_decode_tests" "${common%/.git}/RAW_decode_tests"; do
  if [[ -f "$c/A7m3/DSC03710.ARW" ]]; then
    raws=("$c/A7m3/DSC03710.ARW" "$c/A7m3/DSC03733.ARW" "$c/Nikon Z6iii/9143972759.nef" "$c/Lumix S1/P2319446.RW2")
    break
  fi
done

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

# run <dir> <log prefix> [args…]: one launch; its exit code.
run() {
  local dir=$1 prefix=$2; shift 2
  home=$(mktemp -d "${TMPDIR:-/tmp}/batch-develop-home.XXXXXX")
  suite="spk.batch-develop-check.$(basename "$home")"
  rm -rf "$dir"; mkdir -p "$dir"
  local log="$dir/run.log"
  CFFIXED_USER_HOME="$home" "$bin" --library real --defaults-suite "$suite" "$@" ${app_args[@]+"${app_args[@]}"} > "$log" 2>&1 &
  pid=$!
  local size=0 quiet=0 tick=0
  while kill -0 "$pid" 2> /dev/null; do
    sleep 1
    tick=$((tick + 1))
    if [[ -n "$measure" && $((tick % 5)) -eq 0 ]]; then
      { echo "$(date +%s) $(footprint -p "$pid" 2> /dev/null | grep -E 'phys_footprint:|Footprint:' | head -1)"; } >> "$dir/footprint.txt" || true
    fi
    local now; now=$(wc -c < "$log")
    if [[ $now -ne $size ]]; then size=$now; quiet=0; else quiet=$((quiet + 1)); fi
    if [[ $quiet -ge 300 ]]; then echo "$prefix: FAIL silent for 300 s: killed"; kill "$pid" 2> /dev/null || true; fi
  done
  local code=0; wait "$pid" || code=$?
  pid=""
  grep "^$prefix:" "$log" || true
  cleanup_run
  return $code
}

start=$(date +%s)
if [[ -n "$measure" ]]; then
  code=0; run "$out/measure" "batch-develop-measure" --batch-develop-measure "$out/measure" --batch-develop-measure-folder "$measure" || code=$?
  echo "batch-develop-measure: ran $(( $(date +%s) - start )) s, exit $code, load $(uptime | sed 's/.*load averages*: //')"
  exit $code
fi
if [[ ${#raws[@]} -eq 0 ]]; then
  echo "batch-develop-check: SKIPPED (no RAW_decode_tests here: nothing to develop)"; exit 3
fi
if [[ $selftest -eq 1 ]]; then
  # recheck: the whole run (B holds it). stopall, stocks, counts (2026-11-25's defects put back): step F alone.
  caught=0; rules="recheck stopall stocks counts"
  for rule in $rules; do
    only=(); [[ $rule != recheck ]] && only=(--batch-develop-check-only own)
    code=0; run "$out/self-test/$rule" "batch-develop-check" --batch-develop-check "$out/self-test/$rule" \
      --batch-develop-check-break "$rule" ${only[@]+"${only[@]}"} --batch-develop-check-files "${raws[@]}" > "$out/self-test-$rule.txt" || code=$?
    if [[ $code -ne 0 ]]; then echo "  caught  $rule:"; grep "FAIL" "$out/self-test-$rule.txt" | sed 's/^/      /'; caught=$((caught + 1))
    else echo "  NOT CAUGHT  $rule"; fi
  done
  echo "batch-develop-check self-test: $caught of 4 broken rules caught, $(( $(date +%s) - start )) s"
  [[ $caught -eq 4 ]]; exit $?
fi
if [[ ${only_own:-0} -eq 1 ]]; then
  code=0; run "$out/own" "batch-develop-check" --batch-develop-check "$out/own" --batch-develop-check-only own \
    ${break_rule:+--batch-develop-check-break "$break_rule"} --batch-develop-check-files "${raws[@]}" || code=$?
  echo "batch-develop-check (step F only${break_rule:+, broken $break_rule}): ran $(( $(date +%s) - start )) s, exit $code"
  exit $code
fi
code=0; run "$out/run" "batch-develop-check" --batch-develop-check "$out/run" ${break_rule:+--batch-develop-check-break "$break_rule"} \
  --batch-develop-check-files "${raws[@]}" || code=$?
echo "batch-develop-check: ran $(( $(date +%s) - start )) s, exit $code"
exit $code
