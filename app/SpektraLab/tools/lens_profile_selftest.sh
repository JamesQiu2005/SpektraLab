#!/bin/bash
# lens_profile_selftest.sh -- compile the app's lens correction (Engine/LensProfile.swift, LensProfileReader.swift,
# LensCorrection.swift) with the two decodes that use it (RawExposure, DigitalDecode) and the model they read, with
# tools/lens_profile_selftest.swift and tools/lens_database_selftest.swift (Adobe's LCPs in the app's lens database,
# Engine/LCPReader.swift, Services/LensDatabase.swift), and run it: the synthetic cases always, the samples over curated_RAW_test/ (or $1),
# each measured case where the folder has a file of its camera -- else it says which did not run.
#
#   tools/lens_profile_selftest.sh [samples folder]
#   LENS_SELFTEST_DISABLE_STEP=1 tools/lens_profile_selftest.sh   # the app's step left out: the Sony and ORF cases must fail
#
# The Olympus / OM System cases (tools/lens_olympus_selftest.swift, issue #144) run on an OM System TG-7 ORF put
# in that folder (CC0 files: raw.pixls.us, "OM System/TG-7/UWAG0002.ORF"), and decode it with LibRaw's helper as libraw_decode_check.sh does.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
src="$here/Sources"
out="$here/build/lens-check"
mkdir -p "$out"
files=(Model/Format.swift Model/Localization.swift Model/FeatureFlags.swift Model/FilmParams.swift Model/FrameEdit.swift Model/LocalLayers.swift Model/Watermark.swift
       Model/Adjustments.swift Model/CurveMath.swift Model/Geometry.swift Model/FilmEdge.swift Model/LensEdge.swift Model/ExportRecipe.swift
       Model/SettingsClipboard.swift Model/Stock.swift Scheduler/DevicePolicy.swift Features/Develop/DevelopLayout.swift
       Engine/SceneLatitude.swift Engine/ScenePlacement.swift Model/HalfFramePair.swift Engine/PrintLayers.swift
       Engine/RawExposure.swift Engine/LibRawDecode.swift Engine/DigitalDecode.swift Engine/LensProfile.swift Engine/LensProfileReader.swift Engine/LensCorrection.swift
       Engine/LCPReader.swift Services/LensDatabase.swift Engine/LensResolver.swift Engine/RawBlack.swift)
sources=()
for file in "${files[@]}"; do sources+=("$src/$file"); done
swiftc -O -D DEBUG -parse-as-library "${sources[@]}" "$here/tools/raw_known_cameras.swift" "$here/tools/lens_profile_selftest.swift" "$here/tools/lens_database_selftest.swift" "$here/tools/lens_resolution_selftest.swift" "$here/tools/lens_olympus_selftest.swift" -lsqlite3 -o "$out/lens_profile_selftest"
# Every RAW of curated_RAW_test/ (tools/gate/fixtures.sh), or of the folder given.
source "$here/tools/gate/fixtures.sh"
samples="${1:-$(spk_raw_folder)}"
SPEKTRALAB_RAW_HOST="${SPEKTRALAB_RAW_HOST:-$here/../../vendor/libraw/macos/spkraw-host}" \
  "$out/lens_profile_selftest" "$samples"
