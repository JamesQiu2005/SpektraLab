#!/bin/bash
# stock_perf_check.sh -- one launch of Sources/Mac/MacStockPerfCheck.swift: the film and paper browser's cost, action by
# action, in the running app (Debug or Release), its rows printed as `stock-perf: ROW ...` lines (2.5.0, 2026-11-24).
# tools/stock_perf.py runs it interleaved across builds and film counts and prints the table; run that, not this.
#
#   tools/stock_perf_check.sh [--app PATH] [--films 121|29] [--out DIR] [--break-key FIELD] [--break-card-edit repairs] [RAW-A RAW-B]
#
# --app: default the Debug build at build/DerivedData. --films 29: the film strip narrowed to 2.4.2's 29 films (every
# paper kept: `StockPreviewRules.narrowedForMeasurement`), so the cost of the catalogue's size is a number. RAW-A RAW-B:
# default the two Sony A7 III ARWs of the tests link (24 MP). The app is a copy with a bundle id of the run's own
# (tools/check_app.sh) under a scratch home, never activated; `footprint -p` is read when the app says every card of
# both frames is made. A run that prints nothing for 300 s is killed and red.
#
# Besides the rows the run holds (red when one fails): every action's cards become current; a dust repair and an Edit
# exposure make no card again and leave every card's picture (D4); the card's key moves exactly when what a card is
# rendered from moves, over every leaf of the edit (`MacStockPerfCheck.keyCases`); a card read back from disk and one
# as made are the picture made afresh. --break-key FIELD (a wire field left out of every key) and --break-card-edit
# repairs (the repairs kept in a card's edit, as before D4) and --break-card-edit hdr (Enable HDR never asks the cards
# again, as before 2026-11-25: a slide's card stays unstretched) are its own red runs: each must fail.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
breakkey=""; breakedit=""; capture=0; selftest=0; app="$here/build/DerivedData/Build/Products/Debug-maccatalyst/SpektraLab.app"; films=121; out="$here/build/stock-perf"; raws=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) app=$2; shift 2 ;;
    --films) films=$2; shift 2 ;;
    --out) out=$2; shift 2 ;;
    --break-key) breakkey=$2; shift 2 ;;
    --break-card-edit) breakedit=$2; shift 2 ;;
    --capture) capture=1; shift ;;
    --self-test) selftest=1; shift ;;
    -*) echo "unknown: $1"; exit 2 ;;
    *) raws+=("$1"); shift ;;
  esac
done
if [[ ${#raws[@]} -eq 0 ]]; then
  # The two A7 III frames, from the RAW decode set (tools/gate/fixtures.sh: RAW_decode_tests, wherever this Mac keeps it).
  source "$here/tools/gate/fixtures.sh"
  for f in A7m3/DSC03710.ARW A7m3/DSC03733.ARW; do
    r=$(spk_fixture "$f") || { echo "stock-perf: not run: no $f in RAW_decode_tests (SPEKTRALAB_FIXTURES_ROOT, this checkout, the main checkout; trap 26)"; exit 2; }
    raws+=("$r")
  done
fi
for r in "${raws[@]}"; do [[ -f "$r" ]] || { echo "stock-perf: FAIL no picture at $r (trap 26)"; exit 2; }; done
# 2.4.2's films (spektralab-v2.4.2:app/SpektraLab/Resources/StockCatalog.json), the catalogue before PR #143.
films29="kodak_portra_400,kodak_gold_200,kodak_ektar_100,kodak_vision3_500t,cinestill_800t,fujifilm_pro_400h,kodak_portra_160,kodak_portra_800,kodak_portra_800_push1,kodak_portra_800_push2,kodak_portra_160nc,kodak_portra_160vc,kodak_portra_400nc,kodak_portra_400vc,kodak_ultramax_400,fujifilm_c200,fujifilm_xtra_400,kodak_ektachrome_100,kodak_kodachrome_64,fujifilm_provia_100f,fujifilm_velvia_100,kodak_vision3_50d,kodak_vision3_200t,kodak_vision3_250d,kodak_verita_200d,kodak_tri_x_400,kodak_tmax_100,fujifilm_neopan_acros_100_ii,ilford_hp5_plus_400"
narrow=""
case "$films" in
  121) ;;
  29) narrow=$films29 ;;
  *) echo "--films is 121 or 29"; exit 2 ;;
esac
mkdir -p "$out"; out=$(CDPATH= cd -- "$out" && pwd)
if [[ $selftest -eq 1 ]]; then
  # The check's own red runs: each broken rule must turn the run red, and for its own reason.
  caught=0
  for broken in "--break-key exposure_compensation_ev:key:" "--break-card-edit repairs:repair-edit: no card" \
                "--break-card-edit hdr:key: hdrChoice on"; do
    flag=${broken%%:*}; want=${broken#*:}
    log=$(bash "$0" --app "$app" --out "$out/self-test" $flag "${raws[@]}" 2>&1) && rc=0 || rc=$?
    if [[ $rc -ne 0 ]] && grep -q "^stock-perf: FAIL $want" <<< "$log"; then
      caught=$((caught + 1)); echo "  caught  $flag: $(grep -m1 "^stock-perf: FAIL $want" <<< "$log")"
    else
      echo "  NOT CAUGHT  $flag (exit $rc)"
    fi
  done
  echo "stock-perf self-test: $caught of 3 broken rules caught"
  [[ $caught -eq 3 ]]; exit $?
fi
bin="$app/Contents/MacOS/SpektraLab"
[[ -x "$bin" ]] || { echo "stock-perf: FAIL no app at $app (build it first)"; exit 2; }
source "$here/tools/check_app.sh"; check_app_isolate "$app"
home=$(mktemp -d "${TMPDIR:-/tmp}/stock-perf-home.XXXXXX")
suite="spk.stock-perf.$(basename "$home")"
pid=""
cleanup() {
  [[ -n "$pid" ]] && kill "$pid" 2> /dev/null || true
  defaults delete "$suite" > /dev/null 2>&1 || true; rm -f "$HOME/Library/Preferences/$suite.plist"
  rm -rf "$home"
  check_app_cleanup
}
trap cleanup EXIT INT TERM
# The pictures copied in here first: the app may not open a file on an external volume (it waits in open() on a privacy
# prompt nobody answers, docs/agents/BUILD-AND-TEST.md "Files on a removable volume"), and this Mac's checkouts are on one.
mkdir -p "$home/pictures"; copies=()
for r in "${raws[@]}"; do cp "$r" "$home/pictures/"; copies+=("$home/pictures/$(basename "$r")"); done
# Everything the app reads or writes is in the scratch home too, for the same reason (a launch by LaunchServices answers
# for itself, not for this shell); what it leaves is copied into --out at the end.
run="$home/run"; mkdir -p "$run"
log="$run/run.log"
rm -f "$out/footprint.txt" "$out/report.json" "$out/run.log"
start=$(date +%s)
envs=("CFFIXED_USER_HOME=$home")
[[ -n "$narrow" ]] && envs+=("SPK_STOCK_FILMS=$narrow")
[[ -n "$breakkey" ]] && envs+=("SPK_STOCK_KEY_BREAK=$breakkey")
[[ -n "$breakedit" ]] && envs+=("SPK_STOCK_CARD_EDIT_BREAK=$breakedit")
shots=(); [[ $capture -eq 1 ]] && shots=(--capture-window "$run/captures")
check_app_open_background "$log" "${envs[@]}" -- \
  --library real --defaults-suite "$suite" --stock-perf-check "$run" --stock-perf-pictures "${copies[@]}" ${shots[@]+"${shots[@]}"} \
  || { echo "stock-perf: FAIL the app did not start"; exit 1; }
size=0; quiet=0; read_footprint=0
while kill -0 "$pid" 2> /dev/null; do
  sleep 1
  now=$(wc -c < "$log")
  if [[ $now -ne $size ]]; then size=$now; quiet=0; else quiet=$((quiet + 1)); fi
  if [[ $read_footprint -eq 0 ]] && grep -q "^stock-perf: FOOTPRINT" "$log"; then
    read_footprint=1
    footprint -p "$pid" > "$run/footprint.tmp" 2>&1 || true
    mv "$run/footprint.tmp" "$run/footprint.txt"
  fi
  if [[ $quiet -ge 300 ]]; then echo "stock-perf: FAIL silent for 300 s: killed"; kill "$pid" 2> /dev/null || true; fi
done
pid=""
for f in run.log report.json footprint.txt; do if [[ -f "$run/$f" ]]; then cp "$run/$f" "$out/"; fi; done
if [[ -d "$run/captures" ]]; then rm -rf "$out/captures"; cp -R "$run/captures" "$out/"; fi
log="$out/run.log"
code=1; grep -q "^stock-perf: PASS" "$log" && code=0
grep "^stock-perf:" "$log" || true
# `footprint -p`'s own figure for the resident row: its "phys_footprint" line.
if [[ -f "$out/footprint.txt" ]]; then
  fp=$(grep -m1 -E "phys_footprint:" "$out/footprint.txt" | sed -E 's/.*phys_footprint: *//' || true)
  echo "stock-perf: FOOTPRINT-TOOL ${fp:-unread}"
fi
echo "stock-perf: ran $(( $(date +%s) - start )) s, exit $code"
exit $code
