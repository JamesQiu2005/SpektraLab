#!/bin/bash
# edit_presets_check.sh -- 编辑's Presets and the Edit Combinations' rename in the running app (DESIGN 2.5.0 §6;
# Sources/Mac/Edit/MacEditPresetsCheck.swift says what each phase holds).
#
#   tools/edit_presets_check.sh [--out DIR] [--app PATH] [--keep] [--self-test]
#
# Three launches on one scratch home (CFFIXED_USER_HOME) and one defaults suite of its own (deleted on every exit), on
# copies of two pictures of the tree's (a develop writes a sidecar):
#   first    -- 2.1.4's look-presets.json laid in beside the library first (an older library's combinations), no
#               edit-presets.json (a missing file);
#   relaunch -- after two presets a newer SpektraLab made are added to edit-presets.json (a version 2 entry, and one
#               holding a group this build does not know: a later build's, "grain");
#   damaged  -- after edit-presets.json is made garbage.
# --self-test runs the first phase once per rule of the apply left out (`--edit-presets-check-break frame|export|groups`:
# the page's frame not checked, trap 34's export not checked, every group replaced), and once with the star not drawn
# (`star`: the rows keep the stars they first drew), and passes when each is red. A run
# that prints nothing new for 150 s is killed and red.
set -euo pipefail
app_args=()
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$here/build/edit-presets-check"; app="$here/build/DerivedData/Build/Products/Debug-maccatalyst/SpektraLab.app"; keep=0; selftest=0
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

home=$(mktemp -d "${TMPDIR:-/tmp}/edit-presets-home.XXXXXX")
suite="spk.edit-presets-check.$(basename "$home")"
pid=""
cleanup() {
  [[ -n "$pid" ]] && kill "$pid" 2> /dev/null || true
  defaults delete "$suite" > /dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/$suite.plist"
  [[ -n "${bundle:-}" ]] && { defaults delete "$bundle" > /dev/null 2>&1 || true; }
  if [[ $keep -eq 1 ]]; then echo "home kept: $home"; else rm -rf "$home"; fi
  check_app_cleanup
}
trap cleanup EXIT INT TERM

bundle=$(defaults read "$app/Contents/Info.plist" CFBundleIdentifier)
# fresh: the home as the first phase wants it, emptied first (each self-test run starts from it too).
fresh() {
  rm -rf "$home"; mkdir -p "$home"
  root="$home/Library/Application Support/$bundle"
  mkdir -p "$root" "$home/in"
  cp "$here/tools/persisted_2.1.4/look-presets.json" "$root/look-presets.json"
  cp "$here/SampleSources/overscan/plain_bund.jpg" "$home/in/A-plain_bund.jpg"
  cp "$here/SampleSources/overscan/plain_street.jpg" "$home/in/B-plain_street.jpg"
  defaults delete "$suite" > /dev/null 2>&1 || true
  # The column's layout is the app's own domain (`AdjustLayout`, as its neighbours'), the isolated copy's id: a run
  # before this one's fold is not this one's.
  defaults delete "$bundle" > /dev/null 2>&1 || true
}
rm -rf "$out/first" "$out/relaunch" "$out/damaged"
fresh

# run <phase> [args…]: one launch; its exit code. Polls its log and kills the app when it goes silent.
run() {
  local phase=$1; shift
  local log="$out/$phase.log"
  mkdir -p "$out/$phase"
  CFFIXED_USER_HOME="$home" "$bin" --library real --defaults-suite "$suite" "$@" \
    --capture-window "$out/$phase/captures" --edit-presets-check "$out/$phase" --edit-presets-phase "$phase" ${app_args[@]+"${app_args[@]}"} > "$log" 2>&1 &
  pid=$!
  local size=0 quiet=0
  while kill -0 "$pid" 2> /dev/null; do
    sleep 1
    local now; now=$(wc -c < "$log")
    if [[ $now -ne $size ]]; then size=$now; quiet=0; else quiet=$((quiet + 1)); fi
    if [[ $quiet -ge 150 ]]; then echo "edit-presets-check: FAIL $phase silent for 150 s: killed"; kill "$pid" 2> /dev/null || true; fi
  done
  local code=0; wait "$pid" || code=$?
  pid=""
  grep "^edit-presets-check:" "$log" || true
  return $code
}

start=$(date +%s)
if [[ $selftest -eq 1 ]]; then
  caught=0; total=0
  for broken in frame export groups star; do
    total=$((total + 1))
    fresh; rm -rf "$out/first"
    code=0; run first --import "$home/in" --edit-presets-check-break "$broken" > "$out/self-test-$broken.txt" || code=$?
    if [[ $code -ne 0 ]]; then caught=$((caught + 1)); echo "  caught  $broken:"; grep "FAIL" "$out/self-test-$broken.txt" | sed 's/^/      /'
    else echo "  NOT CAUGHT  $broken"; fi
  done
  echo "edit-presets-check self-test: $caught of $total broken rules caught, $(( $(date +%s) - start )) s"
  [[ $caught -eq $total ]]; exit $?
fi
set +e
run first --import "$home/in"; s1=$?
# Two presets a newer SpektraLab made, added the way a newer build would write them.
python3 - "$root/edit-presets.json" <<'PY'
import json, sys, uuid
p = sys.argv[1]
o = json.load(open(p))
base = o["presets"][0]
newer = dict(base, id=str(uuid.uuid4()).upper(), name="From 2.7", version=2, aFieldOfTheFuture={"n": 3})
lut = dict(base, id=str(uuid.uuid4()).upper(), name="With grain", groups=["light", "grain"], grain={"amount": 0.8})
o["presets"].insert(1, newer)
o["presets"].append(lut)
json.dump(o, open(p, "w"), sort_keys=True)
PY
run relaunch; s2=$?
printf '{"version": 1, "presets": [ not json' > "$root/edit-presets.json"
run damaged; s3=$?
set -e
echo "edit-presets-check: ran $(( $(date +%s) - start )) s, first exit $s1, relaunch exit $s2, damaged exit $s3"
[[ $s1 -eq 0 && $s2 -eq 0 && $s3 -eq 0 ]]
