#!/bin/bash
# print_layout_check.sh -- Print Layout's sheet is what the preview showed and what the plan says: the file's pixels, its
# PPI, its profile, paper white at the plan's edges, the picture an ordinary export's, a batch with Stop and a missing
# original, the print recipes, File mode untouched (DESIGN 2.5.0 §8.2; Sources/Mac/Export/MacPrintLayoutCheck.swift).
#
#   tools/print_layout_check.sh [--out DIR] [--app PATH] [--keep] [--self-test] [--measure]
#
# The app runs under a scratch home (CFFIXED_USER_HOME) and a defaults suite of its own (deleted on every exit), on copies
# of two pictures of the tree's (a develop writes a sidecar). Nothing is posted to the window: the page's own acts are
# called and the page is drawn as the window holds it, so the app is never brought to the front.
# --self-test runs it once per broken rule (`--print-layout-check-break preview|sheet|tag|grid`) and passes when every one is red.
# --measure adds step M (13 x 19 in at 300 and 600 PPI, TIFF and JPEG) and samples `footprint -p` of the app meanwhile.
# A run that prints nothing new for 240 s is killed and red.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$here/build/print-layout-check"; app="$here/build/DerivedData/Build/Products/Debug-maccatalyst/SpektraLab.app"; keep=0; selftest=0; measure=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out=$2; shift 2 ;;
    --app) app=$2; shift 2 ;;
    --keep) keep=1; shift ;;
    --self-test) selftest=1; shift ;;
    --measure) measure=1; shift ;;
    # The rest goes to the app: `-- --language zh-Hans -ui.scale 120` draws the page in Chinese at 120 %.
    --) shift; break ;;
    *) echo "unknown: $1"; exit 2 ;;
  esac
done
passthru=("$@")
mkdir -p "$out"; out=$(CDPATH= cd -- "$out" && pwd)
bin="$app/Contents/MacOS/SpektraLab"
[[ -x "$bin" ]] || { echo "no app at $app (build Debug first)"; exit 2; }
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

# run <dir> [args…]: one launch; its exit code.
run() {
  local dir=$1; shift
  home=$(mktemp -d "${TMPDIR:-/tmp}/print-layout-home.XXXXXX")
  suite="spk.print-layout-check.$(basename "$home")"
  rm -rf "$dir"; mkdir -p "$home/in" "$dir"
  cp "$here/SampleSources/overscan/plain_bund.jpg" "$home/in/a-plain_bund.jpg"
  cp "$here/SampleSources/overscan/plain_street.jpg" "$home/in/b-plain_street.jpg"
  cp "$here/SampleSources/overscan/plain_bund.jpg" "$home/in/c-gone.jpg"
  local log="$dir/run.log"
  local extra=(); [[ $measure -eq 1 ]] && extra=(--print-layout-check-measure)
  CFFIXED_USER_HOME="$home" "$bin" --library real --defaults-suite "$suite" --import "$home/in" \
    --print-layout-check "$dir" "${extra[@]+"${extra[@]}"}" "$@" > "$log" 2>&1 &
  pid=$!
  local size=0 quiet=0 measuring="" peak=0
  while kill -0 "$pid" 2> /dev/null; do
    sleep 0.5
    local now; now=$(wc -c < "$log")
    if [[ $now -ne $size ]]; then size=$now; quiet=0; else quiet=$((quiet + 1)); fi
    if [[ $measure -eq 1 ]]; then
      local mark; mark=$(grep -o "MEASURE [a-z]* [A-Z]* [0-9]*" "$log" | tail -1 || true)
      if [[ $mark == "MEASURE begin"* ]]; then
        [[ $measuring != "${mark#MEASURE begin }" ]] && { measuring="${mark#MEASURE begin }"; peak=0; }
        local fp; fp=$(footprint -p "$pid" 2> /dev/null | awk '/phys_footprint:/ {v=$2; u=$3} END {if (u=="GB") v*=1024; if (u=="KB") v/=1024; print int(v)}' || echo 0)
        [[ -n "$fp" && $fp -gt $peak ]] && peak=$fp
      elif [[ $mark == "MEASURE end"* && -n "$measuring" ]]; then
        local lp; lp=$(footprint -p "$pid" 2> /dev/null | awk '/phys_footprint_peak:/ {v=$2; u=$3} END {if (u=="GB") v*=1024; if (u=="KB") v/=1024; print int(v)}' || echo 0)
        echo "print-layout-check: footprint -p during $measuring PPI: sampled $peak MB at the most; phys_footprint_peak since launch $lp MB" | tee -a "$dir/footprint.txt"
        measuring=""
      fi
    fi
    if [[ $quiet -ge 480 ]]; then echo "print-layout-check: FAIL silent for 240 s: killed"; kill "$pid" 2> /dev/null || true; fi
  done
  local code=0; wait "$pid" || code=$?
  pid=""
  grep "^print-layout-check:" "$log" | grep -v "^print-layout-check: ok " || true
  echo "print-layout-check: $(grep -c "^print-layout-check: ok " "$log" || true) checks ok"
  cleanup_run
  return $code
}

start=$(date +%s)
if [[ $selftest -eq 1 ]]; then
  caught=0; total=0
  for broken in preview sheet tag grid; do
    total=$((total + 1))
    code=0; run "$out/self-test/$broken" --print-layout-check-break "$broken" > "$out/self-test-$broken.txt" || code=$?
    if [[ $code -ne 0 ]]; then caught=$((caught + 1)); echo "  caught  $broken:"; grep "FAIL" "$out/self-test-$broken.txt" | head -8 | sed 's/^/      /'
    else echo "  NOT CAUGHT  $broken"; fi
  done
  echo "print-layout-check self-test: $caught of $total broken rules caught, $(( $(date +%s) - start )) s"
  [[ $caught -eq $total ]]; exit $?
fi
code=0; run "$out/run" "${passthru[@]+"${passthru[@]}"}" || code=$?
echo "print-layout-check: ran $(( $(date +%s) - start )) s, exit $code"
exit $code
