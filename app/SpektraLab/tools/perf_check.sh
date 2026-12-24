#!/bin/bash
# perf_check.sh -- the waits a person feels in Develop and Edit, and the counts that keep them short, measured in the
# running Debug app (Sources/Mac/Render/MacPerfCheck.swift).
#
#   tools/perf_check.sh [RAW...] [--out DIR] [--app PATH] [--parts open,drag,placement,edit,film,zoom,parts,repair,export|step|late] [--timed]
#                       [--break RULE] [--self-test]
#
# --parts late: a RAW whose black level is answered after its first develop (a DC-S1M2's RW2, given by hand: the fixtures
# carry none), zoomed at once; red with --break late-source.
# RAWs: the photographs, copied into the run's scratch home first (a develop writes a sidecar); default the first two of
# the fixtures' folder (tools/gate/fixtures.sh). The app is a copy with a bundle identifier of the run's own, under a
# scratch home and a defaults suite of its own. A plain run fails on counts only, which hold under any load; --timed
# grades the times too, for `gate.py timing` on a quiet Mac. --self-test puts back each rule the counts hold and passes
# when every one is red. A run silent for 180 s is killed and red.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$here/build/perf-check"; app="$here/build/DerivedData/Build/Products/Debug-maccatalyst/SpektraLab.app"
raws=(); extra=(); selftest=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out=$2; shift 2 ;;
    --app) app=$2; shift 2 ;;
    --parts) extra+=(--perf-check-parts "$2"); shift 2 ;;
    --break) extra+=(--perf-check-break "$2"); shift 2 ;;      # one old rule put back, for a run beside the new
    --timed) extra+=(--perf-check-timed); shift ;;
    --self-test) selftest=1; shift ;;
    -*) echo "unknown: $1"; exit 2 ;;
    *) raws+=("$1"); shift ;;
  esac
done
mkdir -p "$out"; out=$(CDPATH= cd -- "$out" && pwd)
bin="$app/Contents/MacOS/SpektraLab"
[[ -x "$bin" ]] || { echo "no app at $app (build Debug first)"; exit 2; }
source "$here/tools/check_app.sh"; check_app_isolate "$app"
source "$here/tools/gate/fixtures.sh"
if [[ ${#raws[@]} -eq 0 ]]; then
  for n in 1 2; do f=$(spk_raw $n) && raws+=("$f") || true; done
fi
[[ ${#raws[@]} -gt 0 ]] || { echo "perf-check: FAIL no RAW in $(spk_raw_folder)"; exit 2; }

home=""; suite=""; pid=""
cleanup_run() {
  [[ -n "$pid" ]] && kill "$pid" 2> /dev/null || true
  pid=""
  [[ -n "$suite" ]] && { defaults delete "$suite" > /dev/null 2>&1 || true; rm -f "$HOME/Library/Preferences/$suite.plist"; }
  [[ -n "$home" ]] && rm -rf "$home"
  home=""; suite=""
}
trap 'cleanup_run; check_app_cleanup' EXIT INT TERM

run() {
  local dir=$1; shift
  home=$(mktemp -d "${TMPDIR:-/tmp}/perf-check-home.XXXXXX"); suite="spk.perf-check.$(basename "$home")"
  mkdir -p "$home/in" "$dir"
  local k=0 f; for f in "${raws[@]}"; do k=$((k + 1)); cp "$f" "$home/in/$(printf %02d $k)-$(basename "$f")"; done
  local log="$dir/run.log"
  CFFIXED_USER_HOME="$home" "$bin" --library real --defaults-suite "$suite" --import "$home/in" --perf-check "$dir" ${extra[@]+"${extra[@]}"} "$@" > "$log" 2>&1 &
  pid=$!
  local fronted=0 size=0 quiet=0 now said=0 lines
  while kill -0 "$pid" 2> /dev/null; do
    sleep 1
    # In front, by its process id: the display link of a window behind another ticks late.
    if [[ $fronted -eq 0 ]] && grep -q "^perf-check: FRONT" "$log"; then
      osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $pid) to true" > /dev/null 2>&1 &
      fronted=1
    fi
    # Each row as it is made: the gate ends a check that says nothing for 200 s, and a run of every row is longer.
    lines=$(grep -c "^perf-check:" "$log" || true)
    if [[ $lines -gt $said ]]; then grep "^perf-check:" "$log" | sed -n "$((said + 1)),${lines}p" | grep -v FRONT || true; said=$lines; fi
    now=$(wc -c < "$log"); if [[ $now -ne $size ]]; then size=$now; quiet=0; else quiet=$((quiet + 1)); fi
    if [[ $quiet -ge 180 ]]; then echo "perf-check: FAIL silent for 180 s: killed"; kill "$pid" 2> /dev/null || true; fi
  done
  local code=0; wait "$pid" || code=$?
  pid=""
  grep "^perf-check:" "$log" | sed -n "$((said + 1)),\$p" | grep -v FRONT || true
  cleanup_run
  return $code
}

start=$(date +%s); uptime
if [[ $selftest -eq 1 ]]; then
  caught=0; total=0
  for broken in rest-only published-drag whole-zoom cold-neighbours shifted-part stale-placement; do
    total=$((total + 1)); code=0
    case $broken in rest-only|published-drag) part=drag ;; whole-zoom) part=zoom ;; shifted-part) part=parts ;; stale-placement) part=placement ;; *) part=step ;; esac
    run "$out/self-test/$broken" --perf-check-parts $part --perf-check-break "$broken" > "$out/self-test-$broken.txt" || code=$?
    if [[ $code -ne 0 ]] && grep -q FAIL "$out/self-test-$broken.txt"; then caught=$((caught + 1)); echo "  caught  $broken:"; grep FAIL "$out/self-test-$broken.txt" | sed 's/^/      /'
    else echo "  NOT CAUGHT  $broken"; fi
  done
  echo "perf-check self-test: $caught of $total caught, $(( $(date +%s) - start )) s"
  [[ $caught -eq $total ]]; exit $?
fi
code=0; run "$out/run" || code=$?
uptime
echo "perf-check: ran $(( $(date +%s) - start )) s, exit $code"
exit $code
