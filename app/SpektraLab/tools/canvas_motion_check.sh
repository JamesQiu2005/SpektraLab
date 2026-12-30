#!/bin/bash
# canvas_motion_check.sh -- how the canvas moves, in the running Debug app (Sources/Mac/Canvas/MacCanvasMotionCheck.swift).
#
#   tools/canvas_motion_check.sh [--out DIR] [--app PATH] [--only PARTS] [--self-test] [--pace] [--session] [--record]
#
# With no part named: every part that is judged (bind, anchor, wheel, turn, pan, still, rail, pages). --only bind,wheel runs those.
# --self-test: the overlays handed the end of the move, as SwiftUI's animation hands it; passes when `bind` is red.
# --pace: the display's callbacks through a spring and a spun wheel with each overlay on, the app in front.
# --session: 20 changes of frame, zooms and pans at 100 % on two 45 MP RAWs, with `footprint -p` every half second.
#
# --record: each overlay's zoom from fit to 100 % and back, the window taken at the display's rate from outside
# (tools/canvas_record.swift, needs Screen Recording for this terminal): where the overlay is against the picture's square,
# frame by frame (tools/canvas_record_read.py). It works on any build with the check in it.
#
# The app is a copy with a bundle identifier of its own under a scratch home (tools/check_app.sh), opened in the
# background: never brought to the front, the cursor never moved. `bind` lays its window over the others while it reads what is
# drawn (a covered window's layers are read late), without the app being activated: the keys stay where they are.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$here/build/canvas-motion"; app="$here/build/DerivedData/Build/Products/Debug-maccatalyst/SpektraLab.app"
only=""; record=0; front=0; selftest=0; session=0; extra=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out=$2; shift 2 ;;
    --app) app=$2; shift 2 ;;
    --only) only=$2; shift 2 ;;
    --record) record=1; front=1; only=record; shift ;;
    --pace) front=1; only=pace; shift ;;
    --session) session=1; only=session; shift ;;
    --self-test) selftest=1; only=bind; extra+=(--canvas-motion-break jump); shift ;;
    --) shift; extra+=("$@"); break ;;
    *) echo "unknown: $1"; exit 2 ;;
  esac
done
mkdir -p "$out"; out=$(CDPATH= cd -- "$out" && pwd)
rm -rf "$out/frames" "$out"/{canvas.txt,recording,recorded,frames.csv,run.log,captures}
[[ -x "$app/Contents/MacOS/SpektraLab" ]] || { echo "no app at $app (build Debug first)"; exit 2; }
source "$here/tools/check_app.sh"; check_app_isolate "$app"
start=$(date +%s)
home=$(mktemp -d "${TMPDIR:-/tmp}/canvas-motion-home.XXXXXX")
suite="com.spektralab.check.canvasmotion.$$"
pid=""
cleanup() {
  [[ -n "$pid" ]] && kill "$pid" 2> /dev/null || true
  defaults delete "$suite" > /dev/null 2>&1 || true; rm -f "$HOME/Library/Preferences/$suite.plist"
  [[ -z "${kept:-}" ]] || { rm -rf "$out/canvas_record"; cp -R "$out/." "$kept/" 2> /dev/null || true; }
  rm -rf "$home"
  check_app_cleanup 2> /dev/null || true
}
# A stop from outside (the gate's time limit) ends the app too, through the same cleanup.
trap cleanup EXIT
trap 'exit 130' INT TERM
# The app writes under its scratch home, and what it wrote is copied to --out at the end: opened by `open` it asks for a
# folder of the person's (~/Documents, where this tree is) in its own name, not this shell's, and a write there stands on
# the main thread until somebody answers macOS's question (2026-12-22: ten minutes, silent, twice in one gate run).
kept=$out; out="$home/out"
mkdir -p "$home/in" "$home/Desktop" "$out/captures"
python3 "$here/tools/canvas_chart.py" "$home/in/chart.png"
if [[ $session -eq 1 ]]; then
  source "$here/tools/gate/fixtures.sh"
  raw=$(spk_raw 1) || true
  [[ -f "$raw" ]] || { echo "NOT RUN HERE: session: no RAW in $(spk_raw_folder)"; exit 0; }
  rm "$home/in/chart.png"; cp "$raw" "$home/in/chart-a.${raw##*.}"; cp "$raw" "$home/in/chart-b.${raw##*.}"
fi
[[ $record -eq 0 ]] || swiftc -O -parse-as-library "$here/tools/canvas_record.swift" -o "$out/canvas_record"
args=(--library real --defaults-suite "$suite" --import "$home/in" --canvas-motion-check "$out" --capture-window "$out/captures")
[[ -z "$only" ]] || args+=(--canvas-motion-only "$only")
check_app_open_background "$out/run.log" "CFFIXED_USER_HOME=$home" -- "${args[@]}" ${extra[@]+"${extra[@]}"} || { echo "the app did not start"; exit 2; }
# As a person has it: a window of an app that is not in front is composited late, and SwiftUI cuts its animations. By its
# process id, never by name; the app that was in front has the front back at the end (the owner's rule of 2026-11-16:
# only what times or records takes it).
was=""
if [[ $front -eq 1 ]]; then
  was=$(osascript -e 'tell application "System Events" to unix id of first process whose frontmost is true' 2> /dev/null || true)
  while kill -0 "$pid" 2> /dev/null && ! grep -q "^canvas-motion-check: FRONT" "$out/run.log" 2> /dev/null; do sleep 0.2; done
  osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $pid) to true" > /dev/null 2>&1 || true
fi
if [[ $record -eq 1 ]]; then "$out/canvas_record" "$pid" "$out" || echo "the recorder ended with $?"; fi
: > "$out/footprint.txt"
while kill -0 "$pid" 2> /dev/null; do
  [[ $session -eq 0 ]] || { grep -q "SESSION START" "$out/run.log" && ! grep -q "SESSION END" "$out/run.log" && in=1 || in=0
    mb=$(footprint -p "$pid" 2> /dev/null | sed -n 's/.*Footprint: \([0-9.]*\) \([KMG]B\).*/\1 \2/p' | head -1); [[ -z "$mb" ]] || echo "$in $mb" >> "$out/footprint.txt"; }
  sleep 0.5
done
[[ -z "$was" ]] || osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $was) to true" > /dev/null 2>&1 || true
pid=""
grep "^canvas-motion-check:" "$out/run.log" || true
[[ $record -eq 0 ]] || python3 "$here/tools/canvas_record_read.py" "$out" || true
[[ $session -eq 0 ]] || awk '{ v=$2; if ($3=="GB") v*=1024; if ($1==1) { n++; s+=v; if (v>m) m=v; last=v } } END { printf "footprint -p over the session: %d readings, mean %.0f MB, peak %.0f MB, last %.0f MB\n", n, s/n, m, last }' "$out/footprint.txt"
fails=$(grep -c "^canvas-motion-check: FAIL" "$out/run.log" || true)
echo "ran $(( $(date +%s) - start )) s, $fails failed"
grep -q "^canvas-motion-check: done" "$out/run.log" || { echo "the app ended before the check did"; exit 1; }
if grep -q "^canvas-motion-check: OCCLUDED bind" "$out/run.log"; then
  [[ "$fails" == 0 ]] || exit 1
  echo "canvas-motion: window still covered, bind incomplete"
  exit 3
fi
if [[ $selftest -eq 1 ]]; then [[ "$fails" != 0 ]] && echo "self-test: caught" || { echo "self-test: MISSED"; exit 1; }; exit 0; fi
[[ "$fails" == 0 ]]
