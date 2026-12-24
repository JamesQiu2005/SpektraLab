#!/bin/bash
# repair_check.sh -- 修复 in the running Debug app, in three parts.
#
# 1. The feature (Sources/Mac/Layers/MacRepairCheck.swift): a photograph with dust and scratches of known place
#    (tools/repair_dusty.swift, made from SampleSources/scene_raw_srgb.jpg), a repair layer made from the 图层 panel's
#    own 新建修复图层 disc, 自动查找 of each kind against where the defects were laid, a spot and a scratch by hand, delete /
#    Undo / Redo, the export against the canvas with the film and with it off, the eye, repairs.json.
# 2. Its render scheduling (Sources/Mac/Layers/MacRepairBurstCheck.swift; DESIGN 2.5.0 §1, bedrock §2.3 3a) on the
#    first RAW of curated_RAW_test/ (45 MP), with Apple's decoder and with LibRaw: a burst of marks
#    counts no film or paper render while Repair owns the canvas, exactly one on leaving by 胶片's row, by 编辑, by another
#    frame, one for Develop Now; an export mid-burst has the marks; then a relaunch keeps the marks and their Undo and
#    develops them. Renders are the scheduler's count of the jobs it started, not a timing. `footprint -p` is read
#    every half second while the app runs, and its peak inside the burst is printed.
# 3. Where a clone lands (Sources/Mac/Layers/MacRepairPlaceCheck.swift): clones made and their sources dragged by the
#    pointer on a photograph with one marked patch (tools/repair_marked.swift), found again in the develop, in the exported
#    files and on the screen, under each geometry of the picture and of the canvas; on the first RAW with each decoder.
#
#    `-- --repair-place-only WORD` keeps the geometries whose name has WORD in it (`film`: the film edge, and no film);
#    `-- --repair-place-layout BODY/SEED[,…]` runs the film edge in those layouts instead of the check's own.
#
# Each run is under a scratch home (CFFIXED_USER_HOME) and a defaults suite of its own, as a copy with a bundle
# identifier of its own (tools/check_app.sh), never the person's library or settings.
#
#   tools/repair_check.sh [--out DIR] [--app PATH] [--burst-only | --place-only] [--marks N] [--decoder system|libraw|both] [--self-test]
#
# --self-test runs part 2 once per broken rule put back (`--repair-burst-break hold`: every mark developed, as before
# 2.5.0; `ahead`: no clean decode kept on entry; `owner`: the kept decode's one slot kept and dropped whoever's it is, as
# before 2026-11-25 — a quick switch keeps a decode for a closed frame and drops another page's), Apple's decoder only,
# and part 3 once per term of the canvas's mapping dropped (`--repair-place-break crop|turn|flip|straighten|printcrop|film|half`)
# and once with the disc's old reading (`median`: a film edge's print taken for the disc, 2026-12-23),
# and passes when every one of them is caught. `--self-test --break RULE` runs that one alone.
#
# Exit 0 when every step did what it should. Part 1 is a few minutes; part 2 about two for each decoder on a quiet
# Mac. Under a minute means nothing developed (read the run logs before believing it).
set -euo pipefail
app_args=()
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$here/build/repair-check"; app="$here/build/DerivedData/Build/Products/Debug-maccatalyst/SpektraLab.app"
burst_only=0; place_only=0; marks=10; decoders="system libraw"; selftest=0; only_break=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out=$2; shift 2 ;;
    --app) app=$2; shift 2 ;;
    --burst-only) burst_only=1; shift ;;
    --place-only) place_only=1; shift ;;
    --marks) marks=$2; shift 2 ;;
    --decoder) decoders=$2; [[ "$decoders" == both ]] && decoders="system libraw"; shift 2 ;;
    --self-test) selftest=1; burst_only=1; decoders="system"; shift ;;
    --break) only_break=$2; shift 2 ;;
    # The rest goes to the app: `-- --language zh-Hans -ui.scale 150` draws the pages in Chinese at 150 %.
    --) shift; app_args=("$@"); break ;;
    *) echo "unknown: $1"; exit 2 ;;
  esac
done
mkdir -p "$out"; out=$(CDPATH= cd -- "$out" && pwd)
bin="$app/Contents/MacOS/SpektraLab"
[[ -x "$bin" ]] || { echo "no app at $app (build Debug first)"; exit 2; }
source "$here/tools/check_app.sh"; check_app_isolate "$app"
start=$(date +%s)
status=0
homes=()
suites=()
cleanup() {
  for s in "${suites[@]:-}"; do [[ -n "$s" ]] && { defaults delete "$s" > /dev/null 2>&1 || true; rm -f "$HOME/Library/Preferences/$s.plist"; }; done
  for h in "${homes[@]:-}"; do [[ -n "$h" ]] && rm -rf "$h"; done
  rm -f "$out/dusty" "$out/marked"
  check_app_cleanup 2> /dev/null || true
}
trap cleanup EXIT

if [[ $burst_only -eq 0 && $place_only -eq 0 ]]; then
  home=$(mktemp -d "${TMPDIR:-/tmp}/repair-check-home.XXXXXX"); homes+=("$home")
  suite="com.spektralab.check.repair.$$"; suites+=("$suite")
  mkdir -p "$home/Desktop" "$home/in" "$out/captures"
  swiftc -O "$here/tools/repair_dusty.swift" -o "$out/dusty" > "$out/dusty-build.log" 2>&1 || { cat "$out/dusty-build.log"; exit 1; }
  "$out/dusty" "$here/SampleSources/scene_raw_srgb.jpg" "$home/in/dusty_scene.tif" "$out/truth.json"
  set +e
  CFFIXED_USER_HOME="$home" "$bin" --library real --defaults-suite "$suite" --import "$home/in" \
    --repair-check "$out" --repair-truth "$out/truth.json" --capture-window "$out/captures" ${app_args[@]+"${app_args[@]}"} > "$out/run.log" 2>&1
  s=$?
  set -e
  echo "part 1 ran $(( $(date +%s) - start )) s, exit $s"
  grep "^repair-check:" "$out/run.log" || true
  [[ $s -eq 0 ]] || status=1
fi

# Part 2: the 45 MP NEF (the main checkout's; a worktree's git common directory is its .git) and a small JPEG.
source "$here/tools/gate/fixtures.sh"
raw=$(spk_raw 1) || true
[[ -f "$raw" ]] || { echo "part 2: FAIL no RAW in $(spk_raw_folder)"; exit 2; }

# One app run, opened in the background as every check that drives the app is (`check_app_open_background`: never
# brought to the front), `footprint -p` read every half second beside it. Its verdict is its own last line
# ("done, N of N"): `open` hands back no exit status.
run_sampled() {
  local log=$1 fp=$2 dir=$3 home=$4; shift 4
  : > "$fp"
  # LaunchServices sometimes refuses the copy (`open` -10810, seen under `gate.py change` right after part 1's direct
  # run of the same copy, never when run alone): the copy is then started directly, in the background all the same.
  if ! check_app_open_background "$log" "CFFIXED_USER_HOME=$home" -- "$@" ${app_args[@]+"${app_args[@]}"} 2> "$log.open"; then
    echo "open refused the copy ($(tr '\n' ' ' < "$log.open")): started directly"
    CFFIXED_USER_HOME="$home" "$bin" "$@" ${app_args[@]+"${app_args[@]}"} > "$log" 2>&1 &
    pid=$!
  fi
  local inside mb
  while kill -0 "$pid" 2> /dev/null; do
    [[ -f "$dir/burst-start" && ! -f "$dir/burst-end" ]] && inside=1 || inside=0
    mb=$(footprint -p "$pid" 2> /dev/null | sed -n 's/.*Footprint: \([0-9.]*\) \([KMG]B\).*/\1 \2/p' | head -1)
    [[ -n "$mb" ]] && echo "$(date +%s) $inside $mb" >> "$fp"
    sleep 0.5
  done
  local verdict; verdict=$(grep "^repair-burst: done," "$log" | tail -1)
  [[ "$verdict" =~ done,\ ([0-9]+)\ of\ ([0-9]+) ]] && [[ "${BASH_REMATCH[1]}" == "${BASH_REMATCH[2]}" && "${BASH_REMATCH[2]}" != 0 ]]
}
peak() {   # the largest footprint in MB, inside the burst (1) or over the whole run (any)
  awk -v want="$2" '{ v=$3; if ($4=="GB") v*=1024; else if ($4=="KB") v/=1024; if ((want=="any" || $2==want) && v>m) m=v } END { printf "%.0f", m }' "$1"
}

# Part 3's one run: DIR DECODER [a broken term]. The marked photograph and, without a broken term, the RAW.
place_run() {
  local dir=$1 decoder=$2 broken=${3:-}
  rm -rf "$dir"; mkdir -p "$dir/captures"
  local home; home=$(mktemp -d "${TMPDIR:-/tmp}/repair-place-home.XXXXXX"); homes+=("$home")
  local suite="com.spektralab.check.repairplace.$(basename "$dir").$$"; suites+=("$suite")
  mkdir -p "$home/Desktop" "$home/in"
  [[ -x "$out/marked" ]] || swiftc -O "$here/tools/repair_marked.swift" -o "$out/marked" > "$out/marked-build.log" 2>&1 || { cat "$out/marked-build.log"; exit 1; }
  if [[ -n "$broken" ]]; then "$out/marked" "$home/in/a-marked.tif" > /dev/null
  else "$out/marked" "$home/in/a-marked.tif" "$home/in/b-marked.jpg" > /dev/null; cp "$raw" "$home/in/c-$(basename "$raw")"; fi
  defaults write "$suite" settings.rawDecoder "$decoder"
  local more=(); [[ -n "$broken" ]] && more=(--repair-place-break "$broken")
  : > "$dir/run.log"
  if ! check_app_open_background "$dir/run.log" "CFFIXED_USER_HOME=$home" -- --library real --defaults-suite "$suite" --import "$home/in" \
      --window-size 1720x1060 --capture-window "$dir/captures" --repair-place "$dir" ${more[@]+"${more[@]}"} ${app_args[@]+"${app_args[@]}"} 2> "$dir/open.log"; then
    CFFIXED_USER_HOME="$home" "$bin" --library real --defaults-suite "$suite" --import "$home/in" --window-size 1720x1060 --capture-window "$dir/captures" \
      --repair-place "$dir" ${more[@]+"${more[@]}"} ${app_args[@]+"${app_args[@]}"} > "$dir/run.log" 2>&1 &
    pid=$!
  fi
  while kill -0 "$pid" 2> /dev/null; do sleep 0.5; done
  local verdict; verdict=$(grep "^repair-place: done," "$dir/run.log" | tail -1)
  [[ "$verdict" =~ done,\ ([0-9]+)\ of\ ([0-9]+) ]] && [[ "${BASH_REMATCH[1]}" == "${BASH_REMATCH[2]}" && "${BASH_REMATCH[2]}" != 0 ]]
}

if [[ $selftest -eq 1 ]]; then
  caught=0; total=0
  for broken in ${only_break:-crop turn flip straighten printcrop film half median}; do
    case "$broken" in hold|ahead|owner) continue ;; esac
    total=$((total + 1))
    if place_run "$out/self-test-place-$broken" system "$broken"; then echo "  MISSED  $broken"
    elif grep -q "^repair-place: done," "$out/self-test-place-$broken/run.log"; then
      caught=$((caught + 1)); echo "  caught  $broken:"; grep "FAIL" "$out/self-test-place-$broken/run.log" | sed 's/^/      /'
    else echo "  MISSED  $broken (the run did not end)"; fi
  done
  for broken in ${only_break:-hold ahead owner}; do
    case "$broken" in hold|ahead|owner) ;; *) continue ;; esac
    total=$((total + 1))
    dir="$out/self-test-$broken"; rm -rf "$dir"; mkdir -p "$dir"
    home=$(mktemp -d "${TMPDIR:-/tmp}/repair-burst-home.XXXXXX"); homes+=("$home")
    suite="com.spektralab.check.repairburst.st.$broken.$$"; suites+=("$suite")
    mkdir -p "$home/in"
    cp "$raw" "$home/in/a-$(basename "$raw")"
    cp "$here/SampleSources/scene_raw_srgb.jpg" "$home/in/b-scene.jpg"
    set +e
    run_sampled "$dir/run.log" "$dir/footprint.txt" "$dir" "$home" --library real --defaults-suite "$suite" --import "$home/in" \
      --repair-burst "$dir" --repair-marks "$marks" --repair-burst-break "$broken"
    code=$?
    set -e
    if [[ $code -ne 0 ]] && grep -q "^repair-burst: done," "$dir/run.log"; then
      caught=$((caught + 1)); echo "  caught  $broken:"; grep "FAIL" "$dir/run.log" | sed 's/^/      /'
    else
      echo "  MISSED  $broken"
    fi
  done
  echo "repair-check self-test: $caught of $total broken rules caught, $(( $(date +%s) - start )) s"
  [[ $caught -eq $total ]]
  exit $?
fi

if [[ $burst_only -eq 0 ]]; then
  for decoder in $decoders; do
    t=$(date +%s); s=0
    place_run "$out/place-$decoder" "$decoder" || s=1
    echo "part 3 ($decoder) ran $(( $(date +%s) - t )) s, exit $s"
    grep "^repair-place:" "$out/place-$decoder/run.log" || true
    [[ $s -eq 0 ]] || status=1
  done
fi
if [[ $place_only -eq 1 ]]; then echo "ran $(( $(date +%s) - start )) s, exit $status"; exit "$status"; fi

for decoder in $decoders; do
  dir="$out/burst-$decoder"; rm -rf "$dir"; mkdir -p "$dir/run1" "$dir/run2" "$dir/captures"
  home=$(mktemp -d "${TMPDIR:-/tmp}/repair-burst-home.XXXXXX"); homes+=("$home")
  suite="com.spektralab.check.repairburst.$decoder.$$"; suites+=("$suite")
  mkdir -p "$home/in"
  cp "$raw" "$home/in/a-$(basename "$raw")"
  cp "$here/SampleSources/scene_raw_srgb.jpg" "$home/in/b-scene.jpg"
  defaults write "$suite" settings.rawDecoder "$decoder"
  t=$(date +%s)
  set +e
  run_sampled "$dir/run1.log" "$dir/footprint1.txt" "$dir/run1" "$home" --library real \
    --defaults-suite "$suite" --import "$home/in" --capture-window "$dir/captures" --repair-burst "$dir/run1" --repair-marks "$marks"
  s1=$?
  run_sampled "$dir/run2.log" "$dir/footprint2.txt" "$dir/run2" "$home" --library real \
    --defaults-suite "$suite" --repair-burst "$dir/run2" --repair-burst-relaunch "$dir/run1"
  s2=$?
  set -e
  echo "part 2 ($decoder) ran $(( $(date +%s) - t )) s, exits $s1 $s2; footprint -p peak in the burst $(peak "$dir/footprint1.txt" 1) MB, over the run $(peak "$dir/footprint1.txt" any) MB"
  grep "^repair-burst:" "$dir/run1.log" "$dir/run2.log" | sed "s|$dir/||" || true
  [[ $s1 -eq 0 && $s2 -eq 0 ]] || status=1
done
echo "ran $(( $(date +%s) - start )) s, exit $status"
exit "$status"
