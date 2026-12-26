#!/bin/bash
# libraw_decode_check.sh -- Settings' RAW decoder (2.4.2): the app's decode (Engine/RawExposure.swift) with LibRaw
# chosen, through the helper the app bundles (vendor/libraw/macos/spkraw-host), with tools/libraw_decode_check.swift, over
# a folder of RAW files: curated_RAW_test/, or $1. The bars are in the .swift.
#
#   tools/libraw_decode_check.sh [samples folder]
#   tools/libraw_decode_check.sh --negative RAW X Y WIDTH HEIGHT  (a known clear border)
#   tools/libraw_decode_check.sh --frame-rewrite SMALLER_RAW LARGER_RAW  (same format, different frames)
#   LIBRAW_CHECK_BREAK_ORIENTATION=1 tools/libraw_decode_check.sh   # LibRaw's picture turned over: every row must fail
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
src="$here/Sources"
out="$here/build/libraw-decode-check"
mkdir -p "$out"
files=(Model/Format.swift Model/Localization.swift Model/FeatureFlags.swift Model/FilmParams.swift Model/FrameEdit.swift Model/LocalLayers.swift Model/Watermark.swift
       Model/Adjustments.swift Model/CurveMath.swift Model/Geometry.swift Model/FilmEdge.swift Model/LensEdge.swift Model/ExportRecipe.swift
       Model/SettingsClipboard.swift Model/Stock.swift Scheduler/DevicePolicy.swift Features/Develop/DevelopLayout.swift
       Engine/SceneLatitude.swift Engine/ScenePlacement.swift Model/HalfFramePair.swift Engine/PrintLayers.swift
       Engine/RawExposure.swift Engine/LibRawDecode.swift Engine/RawNegative.swift Engine/RawNegativeSession.swift Model/EditHistory.swift Engine/NeutralPick.swift
       Engine/DigitalDecode.swift Engine/LensProfile.swift Engine/LensProfileReader.swift Engine/LensCorrection.swift
       Engine/LCPReader.swift Services/LensDatabase.swift Engine/LensResolver.swift Engine/RawBlack.swift)
sources=()
for file in "${files[@]}"; do sources+=("$src/$file"); done
swiftc -O -parse-as-library "${sources[@]}" "$here/tools/raw_known_cameras.swift" "$here/tools/libraw_decode_check.swift" -lsqlite3 -o "$out/libraw_decode_check" \
  2> "$out/build.log" || { grep -E "error" "$out/build.log" | head -30; exit 1; }
if [[ "${1:-}" == --negative ]]; then
  export SPEKTRALAB_RAW_HOST="${SPEKTRALAB_RAW_HOST:-$here/../../vendor/libraw/macos/spkraw-host}"
  exec "$out/libraw_decode_check" "$@"
fi
if [[ "${1:-}" == --frame-rewrite ]]; then
  [[ $# == 3 ]] || { echo "usage: $0 --frame-rewrite SMALLER_RAW LARGER_RAW" >&2; exit 2; }
  exec "$out/libraw_decode_check" "$@"
fi
# Every RAW of curated_RAW_test/ (tools/gate/fixtures.sh), or of the folder given.
source "$here/tools/gate/fixtures.sh"
samples="${1:-$(spk_raw_folder)}"
SPEKTRALAB_RAW_HOST="${SPEKTRALAB_RAW_HOST:-$here/../../vendor/libraw/macos/spkraw-host}" \
  "$out/libraw_decode_check" "$samples" | tee "$out/libraw-decode-check.md"
exit "${PIPESTATUS[0]}"
