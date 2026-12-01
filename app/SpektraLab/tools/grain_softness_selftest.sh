#!/bin/bash
# grain_softness_selftest.sh -- builds and runs tools/grain_softness_selftest.swift (Grain Softness, grain_softness_um,
# carry commit 1340cae3) with the develop stamp and the stock card's key as they were the commit before the field
# existed: `enum DevelopStamp` (Engine/DevelopedPicture.swift) and `enum StockPreviewKey` (Services/StockPreviewRules.swift)
# as 97e27876 wrote them, renamed DevelopStampBefore and StockPreviewKeyBefore, beside today's. At softness 0 every key
# must be the one the app named that picture by before 2.5.0, so no kept develop and no card is made again. Then the same
# checks with one rule broken at a time (--self-test), each of which must fail.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
src="$here/Sources"
out="$here/build/tools/grain-softness"
rm -rf "$out"; mkdir -p "$out"
rev=97e27876   # 1340cae3^: the tree just before grain_softness_um
extract() { awk -v name="$1" '$0 ~ "^enum " name " " {f=1} f{print} f&&/^}/{exit}'; }
{ echo "import CryptoKit"; echo "import Foundation"
  git -C "$here" show "$rev:app/SpektraLab/Sources/Engine/DevelopedPicture.swift" | extract DevelopStamp | sed 's/^enum DevelopStamp /enum DevelopStampBefore /'
  git -C "$here" show "$rev:app/SpektraLab/Sources/Services/StockPreviewRules.swift" | extract StockPreviewKey | sed 's/^enum StockPreviewKey /enum StockPreviewKeyBefore /'
} > "$out/KeysBefore.swift"
{ echo "import CryptoKit"; echo "import Foundation"; extract DevelopStamp < "$src/Engine/DevelopedPicture.swift"; } > "$out/DevelopStamp.swift"
{ echo "import CoreGraphics"; echo "import Foundation"; awk '/^extension Geometry \{/{f=1} f{print} f&&/^}/{exit}' < "$src/Engine/EngineWire.swift"; } > "$out/CutKey.swift"
grep -q "enum DevelopStampBefore" "$out/KeysBefore.swift" && grep -q "enum StockPreviewKeyBefore" "$out/KeysBefore.swift" \
  && grep -q "enum DevelopStamp " "$out/DevelopStamp.swift" \
  || { echo "grain_softness_selftest: the keys could not be read"; exit 1; }
files=(Model/Format.swift Model/Localization.swift Model/FeatureFlags.swift Model/FilmParams.swift Model/FrameEdit.swift
       Model/Watermark.swift Model/LocalLayers.swift Model/Adjustments.swift Model/CurveMath.swift Model/Geometry.swift
       Model/FilmEdge.swift Model/LensEdge.swift Model/Stock.swift Services/StockPreviewRules.swift Services/StockPreviewGrid.swift)
sources=()
for f in "${files[@]}"; do sources+=("$src/$f"); done
swiftc -O -parse-as-library "${sources[@]}" "$here/tools/selftest_theme_shim.swift" "$out/KeysBefore.swift" "$out/DevelopStamp.swift" "$out/CutKey.swift" \
  "$here/tools/grain_softness_selftest.swift" -o "$out/grain_softness_selftest" 2> "$out/build.log" \
  || { grep -E "error" -A 3 "$out/build.log" | head -40; exit 1; }
"$out/grain_softness_selftest" "$here"
"$out/grain_softness_selftest" "$here" --self-test
