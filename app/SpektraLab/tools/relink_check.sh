#!/bin/bash
# relink_check.sh -- Locate Missing Originals (design/2.5.0/DESIGN.md §3; Sources/Mac/Library/MacRelinkCheck.swift).
#
#   tools/relink_check.sh [--out DIR] [--app PATH] [--keep] [--self-test]
#
# The app runs twice under one scratch home (CFFIXED_USER_HOME), a defaults suite of its own and a copy of the app with a
# bundle identifier of its own (check_app.sh): phase 1 builds a catalog of copies of RAWs of RAW_decode_tests (the main
# checkout's, gitignored), edits, pairs, moves the folders on disk, relinks them, and quits as a crash would right after
# the helper's last write; phase 2 is the relaunch: the journal recovered, every identity read again, a relinked RAW
# developed and exported. Without the RAWs it says SKIPPED and exits 3 (trap 26: a skip is not a pass).
# --self-test runs it with each broken rule (`--relink-check-break frames|verify|all-matching|journal`) and passes when
# every one is red; the plain run must be green.
set -euo pipefail
app_args=()
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$here/build/relink-check"; app="$here/build/DerivedData/Build/Products/Debug-maccatalyst/SpektraLab.app"; keep=0; selftest=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out=$2; shift 2 ;;
    --app) app=$2; shift 2 ;;
    --keep) keep=1; shift ;;
    --self-test) selftest=1; shift ;;
    # The rest goes to the app: `-- --language zh-Hans -ui.scale 150` draws the sheet in Chinese at 150 %.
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
cleanup_home() {
  [[ -n "$pid" ]] && kill "$pid" 2> /dev/null || true
  pid=""
  [[ -n "$suite" ]] && { defaults delete "$suite" > /dev/null 2>&1 || true; rm -f "$HOME/Library/Preferences/$suite.plist"; }
  if [[ -n "$home" ]]; then
    if [[ $keep -eq 1 ]]; then echo "home kept: $home"; else rm -rf "$home"; fi
  fi
  home=""; suite=""
}
trap 'cleanup_home; check_app_cleanup' EXIT INT TERM

# launch <dir> <phase> [args…]: one launch in the current home; its exit code.
launch() {
  local dir=$1 phase=$2; shift 2
  local log="$dir/run-$phase.log"
  CFFIXED_USER_HOME="$home" "$bin" --library real --defaults-suite "$suite" --relink-check "$dir" --relink-check-phase "$phase" \
    --relink-check-files "${raws[@]}" "$@" ${app_args[@]+"${app_args[@]}"} > "$log" 2>&1 &
  pid=$!
  local size=0 quiet=0
  while kill -0 "$pid" 2> /dev/null; do
    sleep 1
    local now; now=$(wc -c < "$log")
    if [[ $now -ne $size ]]; then size=$now; quiet=0; else quiet=$((quiet + 1)); fi
    if [[ $quiet -ge 300 ]]; then echo "relink-check: FAIL phase $phase silent for 300 s: killed"; kill "$pid" 2> /dev/null || true; fi
  done
  local code=0; wait "$pid" || code=$?
  pid=""
  grep "^relink-check:" "$log" || true
  return $code
}

# run <dir> [args…]: phase 1 then phase 2 in one fresh home; red if either is.
run() {
  local dir=$1; shift
  rm -rf "$dir"; mkdir -p "$dir"
  home=$(mktemp -d "${TMPDIR:-/tmp}/relink-home.XXXXXX")
  suite="spk.relink-check.$(basename "$home")"
  local code=0
  launch "$dir" 1 "$@" || code=$?
  if [[ $code -eq 0 ]]; then launch "$dir" 2 "$@" || code=$?; fi
  cleanup_home
  return $code
}

start=$(date +%s)
if [[ ${#raws[@]} -eq 0 ]]; then
  echo "relink-check: SKIPPED (no RAW_decode_tests here: nothing to relink)"; exit 3
fi
if [[ $selftest -eq 1 ]]; then
  caught=0; total=0
  for rule in frames verify all-matching journal; do
    total=$((total + 1))
    code=0; run "$out/self-test/$rule" --relink-check-break "$rule" > "$out/self-test-$rule.txt" 2>&1 || code=$?
    if [[ $code -ne 0 ]]; then
      echo "  caught  $rule:"; grep -h '"FAIL\|FAIL' "$out/self-test/$rule"/run-*.log 2> /dev/null | head -4 | sed 's/^/      /'
      caught=$((caught + 1))
    else
      echo "  NOT CAUGHT  $rule"
    fi
  done
  echo "relink-check self-test: $caught of $total broken rules caught, $(( $(date +%s) - start )) s"
  [[ $caught -eq $total ]]; exit $?
fi
code=0; run "$out/run" || code=$?
echo "relink-check: ran $(( $(date +%s) - start )) s, exit $code, load $(uptime | sed 's/.*load averages*: //')"
exit $code
