#!/bin/bash
# pair_entry_check.sh -- 2.5.0's half-frame pair entry in the running app (Sources/Mac/Layers/MacPairEntryCheck.swift;
# design/2.5.0/DESIGN.md §4): the picker's scopes (a folder, an album, All Images, an empty one, none, the browser's
# filter not applied, paging), Make Half-Frame Pair on one picture, the drop on the empty half (every refusal, a fill
# of a picture never developed as one step of Undo and Redo, two drops racing, an export holding the pair), the canvas
# against the export after the drop (trap 33), and in a second run the pair as the first left it, after a relaunch.
#
# The Debug app runs twice under one scratch home (CFFIXED_USER_HOME: its library, its edit history and the helper's
# store are the scratch's) and one UserDefaults suite of its own (`--defaults-suite`, deleted at the end: trap 24).
# Every picture is a copy.
#
#   tools/pair_entry_check.sh [--out DIR] [--app PATH] [--keep]
#
# Exit 0 when both runs pass; each writes report.json (its `hand` list: what only a hand at the pointer can confirm).
# About a minute on the Mac mini; under fifteen seconds means run 1 never reached its catalog (read run1.log).
set -euo pipefail
app_args=()
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$here/build/pair-entry-check"; app="$here/build/DerivedData/Build/Products/Debug-maccatalyst/SpektraLab.app"; keep=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out=$2; shift 2 ;;
    --app) app=$2; shift 2 ;;
    --keep) keep=1; shift ;;
    # The rest goes to the app: `-- --language zh-Hans -ui.scale 150` draws the pages in Chinese at 150 %.
    --) shift; app_args=("$@"); break ;;
    *) echo "unknown: $1"; exit 2 ;;
  esac
done
# The app starts a check only for an absolute folder: a relative one is made absolute here (2026-11-14).
mkdir -p "$out"; out=$(CDPATH= cd -- "$out" && pwd)
bin="$app/Contents/MacOS/SpektraLab"
[[ -x "$bin" ]] || { echo "no app at $app (build Debug first)"; exit 2; }
# A copy with a bundle identifier of this run's own: the build's preferences are never reachable (tools/check_app.sh).
source "$here/tools/check_app.sh"; check_app_isolate "$app"
home=$(mktemp -d "${TMPDIR:-/tmp}/pair-entry-home.XXXXXX")
suite="spk.pair-entry-check.$(basename "$home")"
rm -rf "$out"; mkdir -p "$out/run1" "$out/run2" "$home/in"
cp "$here/SampleSources/overscan/plain_street.jpg" "$home/in/a.jpg"
cp "$here/SampleSources/overscan/plain_bund.jpg" "$home/in/b.jpg"
start=$(date +%s)
set +e
CFFIXED_USER_HOME="$home" "$bin" --library real --defaults-suite "$suite" --pair-entry-check "$out/run1" \
  --pair-entry-files "$home/in/a.jpg" "$home/in/b.jpg" --library-check-exit ${app_args[@]+"${app_args[@]}"} > "$out/run1.log" 2>&1
s1=$?
s2=1
if [[ $s1 -eq 0 ]]; then
  CFFIXED_USER_HOME="$home" "$bin" --library real --defaults-suite "$suite" --pair-entry-check "$out/run2" \
    --pair-entry-relaunch "$out/run1" --library-check-exit ${app_args[@]+"${app_args[@]}"} > "$out/run2.log" 2>&1
  s2=$?
fi
set -e
grep -h "^variant-check: \(ok\|FAIL\)" "$out/run1.log" "$out/run2.log" 2>/dev/null | sed 's/^variant-check:/pair-entry-check:/' || true
echo "pair-entry-check: run 1 exit $s1, run 2 exit $s2, $(( $(date +%s) - start )) s"
defaults delete "$suite" > /dev/null 2>&1 || true
rm -f "$HOME/Library/Preferences/$suite.plist"
[[ $keep -eq 1 ]] && echo "kept $home" || rm -rf "$home"
[[ $s1 -eq 0 && $s2 -eq 0 ]]
