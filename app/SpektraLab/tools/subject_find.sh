#!/bin/bash
# subject_find.sh -- SubjectFinder (PRD-E, RFC-052 §9, M1c) on real photographs: tools/subject_find.swift's header.
#
#   tools/subject_find.sh [--sizes] [files…]
#
# With no files: the tree's SampleSources/scene_raw_srgb.jpg and every RAW of curated_RAW_test/ (each is copied into build/masks-check/fixtures before it is read). macOS, no Xcode project, no app.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
src="$here/Sources"
out="$here/build/masks-check"
mkdir -p "$out"
files=(Model/Format.swift Model/Localization.swift Model/FeatureFlags.swift Model/FilmParams.swift Model/FrameEdit.swift Model/LocalLayers.swift Model/Watermark.swift
       Model/Adjustments.swift Model/CurveMath.swift Model/Geometry.swift Model/FilmEdge.swift Model/LensEdge.swift
       Engine/RawExposure.swift Engine/LibRawDecode.swift Engine/RawProxy.swift Engine/RawProxyName.swift Engine/MaskBaker.swift Engine/MaskStore.swift Engine/SubjectFinder.swift Engine/FaceSelection.swift Engine/PortraitRegions.swift
       Engine/LensProfile.swift Engine/LensProfileReader.swift Engine/LensCorrection.swift Engine/LensResolver.swift Engine/RawBlack.swift Engine/LCPReader.swift Services/LensDatabase.swift)
sources=()
for f in "${files[@]}"; do sources+=("$src/$f"); done
swiftc -O -parse-as-library -lsqlite3 "${sources[@]}" "$here/tools/subject_find.swift" -o "$out/subject_find" 2> "$out/subject-find-build.log" \
  || { grep -E "error" "$out/subject-find-build.log" | head -30; exit 1; }
args=("$@")
if [ ${#args[@]} -eq 0 ] || { [ ${#args[@]} -eq 1 ] && [ "${args[0]}" = "--sizes" ]; }; then
  source "$here/tools/gate/fixtures.sh"
  args+=("$here/SampleSources/scene_raw_srgb.jpg")
  while IFS= read -r f; do args+=("$f"); done < <(spk_raws)
fi
"$out/subject_find" "${args[@]}"
