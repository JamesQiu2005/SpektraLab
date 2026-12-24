#!/bin/bash
# layer_guard_check.sh -- no freed Core Animation layer is touched while 完善蒙版…'s popover is open and the window is
# captured in both languages (the "memory corruption of free block" of 2026-11-13 to 2026-12-22).
#
#   tools/layer_guard_check.sh [--out DIR] [--app PATH] [--self-test] [--whole]
#
# `MASKS_CHECK_ONLY=find tools/masks_check.sh` with tools/layer_guard.c inserted into the app. Red: a layer touched after
# it was freed (the report's three stacks are printed), or too few layers guarded (the system's layer is another size or
# type: read `-[CALayer init]` again). --self-test puts the checks' old layout back (`SPK_LAYOUT_IN_PLACE`,
# `UIWindow.layoutIfNeeded` under an open popover) and passes when that is red. --whole guards the whole masks check.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$here/build/layer-guard"; selftest=0; whole=0; pass=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out=$2; shift 2 ;;
    --app) pass+=(--app "$2"); shift 2 ;;
    --self-test) selftest=1; shift ;;
    --whole) whole=1; shift ;;
    *) echo "unknown: $1"; exit 2 ;;
  esac
done
mkdir -p "$out" "$here/build/tools"; out=$(CDPATH= cd -- "$out" && pwd)
xcrun clang -dynamiclib -O1 -g -w -target arm64-apple-ios17.0-macabi -isysroot "$(xcrun --sdk macosx --show-sdk-path)" \
  -o "$here/build/tools/layer_guard.dylib" "$here/tools/layer_guard.c"
only=(MASKS_CHECK_ONLY=find); [[ $whole -eq 1 ]] && only=()

# guarded <name> [ENV=...]: one run; 0 when no freed layer was touched and the guard was on them.
guarded() {
  local name=$1; shift
  rm -f "$out/$name.guard"
  env "$@" ${only[@]+"${only[@]}"} SPK_INSERT="$here/build/tools/layer_guard.dylib" SPK_LAYER_GUARD_LOG="$out/$name.guard" \
    bash "$here/tools/masks_check.sh" --out "$out/$name" ${pass[@]+"${pass[@]}"} > "$out/$name.log" 2>&1 || true
  local n; n=$(sed -n 's/^layer-guard: \([0-9]*\) layers guarded.*/\1/p' "$out/$name.guard" | sort -n | tail -1)
  if grep -q "TOUCH AFTER FREE" "$out/$name.guard"; then
    echo "layer-guard: FAIL a freed layer was touched"; sed -n '/TOUCH AFTER FREE/,/^layer-guard: end/p' "$out/$name.guard" | cut -c1-150 | head -60; return 1
  fi
  [[ "${n:-0}" -ge 1000 ]] || { echo "layer-guard: FAIL only ${n:-0} layers were guarded: the guard is not on QuartzCore's layers here"; return 1; }
  grep -q "^masks-check: ok   完善蒙版…: the mask alone" "$out/$name/run1.log" || { echo "layer-guard: FAIL 完善蒙版…'s case did not run"; return 1; }
  if grep -q "^masks-check: FAIL" "$out/$name/run1.log"; then echo "layer-guard: FAIL"; grep "^masks-check: FAIL" "$out/$name/run1.log"; return 1; fi
  echo "layer-guard: ok   $n layers guarded, none touched after it was freed"
}

start=$(date +%s); code=0
if [[ $selftest -eq 1 ]]; then
  if guarded broken SPK_LAYOUT_IN_PLACE=1 > "$out/broken.txt"; then echo "  NOT CAUGHT  layout in place"; code=1
  elif grep -q "a freed layer was touched" "$out/broken.txt"; then echo "  caught  layout in place:"; head -12 "$out/broken.txt"
  else echo "  NOT CAUGHT  layout in place (red for another reason):"; cat "$out/broken.txt"; code=1; fi
else
  guarded run || code=$?
fi
echo "layer-guard: ran $(( $(date +%s) - start )) s, exit $code"
exit $code
