#!/bin/bash
# film_off_check.sh -- film simulation off says what it is, in the running app (DESIGN 2.5.0 §9;
# Sources/Mac/Edit/MacFilmOffCheck.swift says what it holds).
#
#   tools/film_off_check.sh [--out DIR] [--app PATH] [--keep] [--self-test]
#
# One launch on a scratch home (CFFIXED_USER_HOME) and a defaults suite of its own (deleted on every exit), on copies of
# two pictures of the tree's (a develop writes a sidecar). --self-test runs it with `--film-off-check-break forget` and
# `--film-off-check-break edge` and passes when both are red. A run that prints nothing new for 150 s is killed and red.
set -euo pipefail
app_args=()
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$here/build/film-off-check"; app="$here/build/DerivedData/Build/Products/Debug-maccatalyst/SpektraLab.app"; keep=0; selftest=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out=$2; shift 2 ;;
    --app) app=$2; shift 2 ;;
    --keep) keep=1; shift ;;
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

# run <dir> [args…]: one launch on a fresh home; its exit code.
run() {
  local dir=$1; shift
  home=$(mktemp -d "${TMPDIR:-/tmp}/film-off-home.XXXXXX")
  suite="spk.film-off-check.$(basename "$home")"
  mkdir -p "$home/in" "$dir"
  cp "$here/SampleSources/overscan/plain_bund.jpg" "$home/in/A-plain_bund.jpg"
  cp "$here/SampleSources/overscan/plain_street.jpg" "$home/in/B-plain_street.jpg"
  local log="$dir/run.log"
  CFFIXED_USER_HOME="$home" "$bin" --library real --defaults-suite "$suite" --import "$home/in" \
    --capture-window "$dir/captures" --film-off-check "$dir" "$@" ${app_args[@]+"${app_args[@]}"} > "$log" 2>&1 &
  pid=$!
  local size=0 quiet=0
  while kill -0 "$pid" 2> /dev/null; do
    sleep 1
    local now; now=$(wc -c < "$log")
    if [[ $now -ne $size ]]; then size=$now; quiet=0; else quiet=$((quiet + 1)); fi
    if [[ $quiet -ge 150 ]]; then echo "film-off-check: FAIL silent for 150 s: killed"; kill "$pid" 2> /dev/null || true; fi
  done
  local code=0; wait "$pid" || code=$?
  pid=""
  grep "^film-off-check:" "$log" || true
  cleanup_run
  return $code
}

start=$(date +%s)
if [[ $selftest -eq 1 ]]; then
  caught=0
  for rule in forget edge; do
    code=0; run "$out/self-test-$rule" --film-off-check-break "$rule" > "$out/self-test-$rule.txt" || code=$?
    if [[ $code -ne 0 ]] && grep -q "FAIL" "$out/self-test-$rule.txt"; then
      caught=$((caught + 1)); echo "  caught  $rule:"; grep "FAIL" "$out/self-test-$rule.txt" | sed 's/^/      /'
    else echo "  NOT CAUGHT  $rule"; fi
  done
  echo "film-off-check self-test: $caught of 2 broken rules caught, $(( $(date +%s) - start )) s"
  [[ $caught -eq 2 ]]; exit $?
fi
code=0; run "$out/run" || code=$?
echo "film-off-check: ran $(( $(date +%s) - start )) s, exit $code"
exit $code
