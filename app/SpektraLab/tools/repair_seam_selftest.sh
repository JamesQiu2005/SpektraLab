#!/bin/bash
# repair_seam_selftest.sh -- builds and runs tools/repair_seam_selftest.swift (修复's seam: where the repairs reach every
# develop), with 2.4.2's own develop stamp beside today's: `enum DevelopStamp` as the 2.4.2 release commit 6ad18046
# ("chore(release): 2.4.2") wrote it in Engine/DevelopedPicture.swift, renamed DevelopStamp242, so the check holds every
# edit without an acting repair to the stamp a 2.4.2 library's kept develops are named by. Then the same checks with one
# rule broken at a time.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
src="$here/Sources"
out="$here/build/tools/repair-seam"
rm -rf "$out"; mkdir -p "$out"
rev=6ad18046
extract() { awk '/^enum DevelopStamp/{f=1} f{print} f&&/^}/{exit}'; }
{ echo "import CryptoKit"; echo "import Foundation"
  git -C "$here" show "$rev:app/SpektraLab/Sources/Engine/DevelopedPicture.swift" | extract | sed 's/^enum DevelopStamp /enum DevelopStamp242 /'
} > "$out/DevelopStamp242.swift"
{ echo "import CryptoKit"; echo "import Foundation"; extract < "$src/Engine/DevelopedPicture.swift"; } > "$out/DevelopStamp.swift"
{ echo "import CoreGraphics"; echo "import Foundation"; awk '/^extension Geometry \{/{f=1} f{print} f&&/^}/{exit}' < "$src/Engine/EngineWire.swift"; } > "$out/CutKey.swift"
grep -q "enum DevelopStamp242" "$out/DevelopStamp242.swift" && grep -q "enum DevelopStamp " "$out/DevelopStamp.swift" \
  || { echo "repair_seam_selftest: the two stamps could not be read"; exit 1; }
files=(Model/Format.swift Model/Localization.swift Model/FeatureFlags.swift Model/FilmParams.swift Model/FrameEdit.swift
       Model/LocalLayers.swift Model/Watermark.swift Model/Adjustments.swift Model/CurveMath.swift Model/Geometry.swift
       Model/FilmEdge.swift Model/LensEdge.swift Model/Stock.swift Model/MaskFrame.swift Engine/HostCut.swift Engine/RepairPass.swift)
sources=()
for f in "${files[@]}"; do sources+=("$src/$f"); done
swiftc -O -parse-as-library "${sources[@]}" "$here/tools/selftest_theme_shim.swift" "$out/DevelopStamp242.swift" "$out/DevelopStamp.swift" "$out/CutKey.swift" \
  "$here/tools/repair_seam_selftest.swift" -o "$out/repair_seam_selftest" 2> "$out/build.log" \
  || { grep -E "error" -A 3 "$out/build.log" | head -40; exit 1; }
"$out/repair_seam_selftest" "$here"
"$out/repair_seam_selftest" "$here" --self-test
