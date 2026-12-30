#!/bin/bash
# export_preview_check.sh -- the Export page's preview is the picture the page then writes, with Edit's layer, for a
# frame Develop is open on (issue #148; Sources/Mac/Export/MacExportPreviewCheck.swift).
#
#   tools/export_preview_check.sh [--out DIR] [--app PATH] [--keep] [--self-test] [--proof]
# --proof runs the isolated SDR warning, ICC and file-invariance checks only.
#
# The app runs under a scratch home (CFFIXED_USER_HOME) and a defaults suite of its own (deleted on every exit), on a
# copy of a picture of the tree's (a develop writes a sidecar). Nothing of the screen is read: the page is drawn as the
# window holds it, so the app is never brought to the front.
# The R steps (MacExportPreviewRawCheck.swift: a RAW across a change of Settings' RAW decoder, LibRaw run for real) need a
# RAW: curated_RAW_test's smallest (tools/gate/fixtures.sh; --raw names another).
# --self-test runs it once per 2.4.2 behaviour put back (`--export-preview-check-break pass|marks|resolution`, and with a RAW
# `asked|fallback|decoder`) and passes when every one is red; the plain run must be green.
# A run that prints nothing new for 180 s is killed and red.
# After the plain run, a second launch (about 3 s, no pictures): `--export-restart-check` (MacExportCheck.swift, public
# PR #159), a stopped batch's job that returns late never touches the batch begun after it. It had no script before
# 2026-12-01 (trap 16); it was seen red on 2.5.0 before the fix by hand, and --self-test does not break it again.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$here/build/export-preview-check"; app="$here/build/DerivedData/Build/Products/Debug-maccatalyst/SpektraLab.app"; keep=0; selftest=0
raw=""; refused=""; proof=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out=$2; shift 2 ;;
    --app) app=$2; shift 2 ;;
    --keep) keep=1; shift ;;
    --proof) proof=1; shift ;;
    --raw) raw=$2; shift 2 ;;
    --self-test) selftest=1; shift ;;
    # The rest goes to the app: `-- --language zh-Hans -ui.scale 120` draws the pages in Chinese at 120 %.
    --) shift; break ;;
    *) echo "unknown: $1"; exit 2 ;;
  esac
done
passthru=("$@")
# The app starts a check only for an absolute folder: a relative one is made absolute here.
mkdir -p "$out"; out=$(CDPATH= cd -- "$out" && pwd)
bin="$app/Contents/MacOS/SpektraLab"
[[ -x "$bin" ]] || { echo "no app at $app (build Debug first)"; exit 2; }
source "$here/tools/check_app.sh"; check_app_isolate "$app"
# The RAW: the smallest, which LibRaw decodes in a second or two. R8 needs a file LibRaw refuses: an iPhone's ProRAW, where the
# folder has that one.
source "$here/tools/gate/fixtures.sh"
if [[ $proof -eq 0 && -z "$raw" ]]; then
  raw=$(spk_raw_smallest) || { echo "export-preview-check: FAIL no RAW in $(spk_raw_folder)"; exit 2; }
  refused=$(spk_raw_named IMG_9826.DNG) || spk_not_run "export_preview's step R8 (a RAW LibRaw refuses)" "no iPhone ProRAW IMG_9826.DNG in the RAW folder"
fi
[[ $proof -eq 1 || -f "$raw" ]] || { echo "export-preview-check: no RAW at $raw"; exit 2; }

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

# run <dir> [args…]: one launch; its exit code. Polls its log (no `tail -F` left behind) and kills it when silent.
run() {
  local dir=$1; shift
  home=$(mktemp -d "${TMPDIR:-/tmp}/export-preview-home.XXXXXX")
  suite="spk.export-preview-check.$(basename "$home")"
  rm -rf "$dir"; mkdir -p "$home/in" "$dir"
  cp "$here/SampleSources/overscan/plain_bund.jpg" "$home/in/a-plain_bund.jpg"
  local rawarg=()
  if [[ -n "$raw" && " $* " != *" --export-preview-check-only-jpeg "* ]]; then
    local ext="${raw##*.}"; cp "$raw" "$home/in/b-raw.$ext"; rawarg=(--export-preview-check-raw)
    # R8: a file LibRaw refuses (an iPhone's ProRAW), twice under two names (one never asked about, for the missing helper).
    if [[ -n "$refused" ]]; then cp "$refused" "$home/in/c-refused.DNG"; cp "$refused" "$home/in/d-refused.DNG"; fi
  fi
  local log="$dir/run.log"
  CFFIXED_USER_HOME="$home" "$bin" --library real --defaults-suite "$suite" --import "$home/in" \
    --export-preview-check "$dir" "${rawarg[@]+"${rawarg[@]}"}" "$@" > "$log" 2>&1 &
  pid=$!
  local size=0 quiet=0
  while kill -0 "$pid" 2> /dev/null; do
    sleep 1
    local now; now=$(wc -c < "$log")
    if [[ $now -ne $size ]]; then size=$now; quiet=0; else quiet=$((quiet + 1)); fi
    if [[ $quiet -ge 180 ]]; then echo "export-preview-check: FAIL silent for 180 s: killed"; kill "$pid" 2> /dev/null || true; fi
  done
  local code=0; wait "$pid" || code=$?
  pid=""
  grep "^export-preview-check:" "$log" || true
  cleanup_run
  return $code
}

# restart: the stopped batch and its late job; its exit code. The app answers on one line and leaves; one that has not
# answered in 60 s is killed and red, and so is one that left without the line (a build with no such check).
restart() {
  home=$(mktemp -d "${TMPDIR:-/tmp}/export-preview-home.XXXXXX")
  suite="spk.export-preview-check.$(basename "$home")"
  local log="$out/restart.log" code=0 waited=0
  CFFIXED_USER_HOME="$home" "$bin" --library real --defaults-suite "$suite" --export-restart-check > "$log" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2> /dev/null; do
    sleep 1; waited=$((waited + 1))
    if [[ $waited -ge 60 ]]; then echo "export-restart-check: FAIL no answer in 60 s: killed"; kill "$pid" 2> /dev/null || true; fi
  done
  wait "$pid" || code=$?
  pid=""
  if ! grep "^export-restart-check:" "$log"; then echo "export-restart-check: FAIL it left without an answer"; code=1; fi
  cleanup_run
  return $code
}

start=$(date +%s)
if [[ $proof -eq 1 ]]; then
  run "$out/proof" --export-proof-only --export-preview-check-only-jpeg "${passthru[@]+"${passthru[@]}"}"
  exit $?
fi
if [[ $selftest -eq 1 ]]; then
  caught=0; total=0
  # pass and marks are the JPEG's (P, W); asked, fallback and decoder the RAW's (R), run only where a RAW is here.
  breaks=(pass marks resolution); [[ -n "$raw" ]] && breaks+=(asked fallback decoder refusal)
  for broken in "${breaks[@]}"; do
    total=$((total + 1))
    only=(); [[ $broken == pass || $broken == marks || $broken == resolution ]] && only=(--export-preview-check-only-jpeg)
    code=0; run "$out/self-test/$broken" --export-preview-check-break "$broken" "${only[@]+"${only[@]}"}" > "$out/self-test-$broken.txt" || code=$?
    if [[ $code -ne 0 ]]; then caught=$((caught + 1)); echo "  caught  $broken:"; grep "FAIL" "$out/self-test-$broken.txt" | sed 's/^/      /'
    else echo "  NOT CAUGHT  $broken"; fi
  done
  echo "export-preview-check self-test: $caught of $total of 2.4.2's behaviours caught, $(( $(date +%s) - start )) s"
  [[ $caught -eq $total ]]; exit $?
fi
code=0; run "$out/run" "${passthru[@]+"${passthru[@]}"}" || code=$?
restarted=0; restart || restarted=$?
[[ $code -eq 0 ]] && code=$restarted
echo "export-preview-check: ran $(( $(date +%s) - start )) s, exit $code"
exit $code
