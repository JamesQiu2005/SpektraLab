#!/bin/bash
# build_engine_mac.sh -- the SpektraLab engine (engine/) for the Mac app, which is built with
# Mac Catalyst. The app's only engine build.
#
#   app/SpektraLab/tools/build_engine_mac.sh
#
# Leaves build/engine-macosx/{libspektralab_engine.a, EngineResources/}, which gen_project.py
# links and copies into the app.
#
# It compiles engine/ exactly as engine/build.sh does -- the same sources, -O2, and the kernels
# with safe math (engine/build.sh's trap 1; spk_engine_create refuses a fast-math metallib) --
# only for the *-apple-ios$CATALYST_FLOOR-macabi targets, because a Mac Catalyst app cannot link a plain
# macOS object. Nothing in engine/ is changed for it, and the app calls the engine's own C ABI
# (engine/include/spektralab/spk_engine.h) with nothing in between. The resources are
# engine/build.sh's `bundle_resources`, verbatim.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
# A whole invocation owns the host slot. Nested engine steps inherit it.
if [[ -n "${SPK_SWARM_SESSION:-}" && -z "${SPK_SWARM_HELD:-}" ]]; then
  exec python3 "$here/tools/gate/swarm.py" run -- /bin/bash "$0" "$@"
fi
root=$(cd "$here/../.." && pwd)
eng="$root/engine"
out="$here/build/engine-macosx"   # $PLATFORM_NAME of a Catalyst build
obj="$out/obj"
# Limit cold builds even when invoked outside the overnight scheduler.
workers=${SPK_BUILD_JOBS:-4}
[[ "$workers" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid SPK_BUILD_JOBS" >&2; exit 2; }
rm -rf "$out"; mkdir -p "$obj" "$out/air"

sdk=$(xcrun --sdk macosx --show-sdk-path)
cxx=$(xcrun --sdk macosx --find clang++)
CATALYST_FLOOR=17.0   # Mac Catalyst 17.0 = macOS 14
METAL_FLOOR=14.0
# The app's floor is macOS 14 since 2.4.2 (15 before), which a Mac Catalyst target spells ios17.0-macabi, and
# the kernels are stamped for the same macOS (gen_project.py's MAC_CATALYST_FLOOR moves with these two). Both
# architectures, as the DMG ships: a Release build of the app is universal.
includes=(-I"$eng/include" -I"$eng/src" -I"$eng/src/core" -I"$eng/third_party/metal-cpp")
shopt -s nullglob
sources=("$eng"/src/core/*.cpp "$eng"/src/gpu/*.cpp "$eng"/src/pipeline/*.cpp)
shopt -u nullglob
slices=()
for arch in arm64 x86_64; do
  target=$arch-apple-ios$CATALYST_FLOOR-macabi
  cxxflags=(-target "$target" -isysroot "$sdk" -std=c++20 -O2 -Wall -Wextra)
  mkdir -p "$obj/$arch"
  pids=(); objs=(); first=0; failed=0
  # Bash 3.2 has no wait -n. Keep each compiler's diagnostic with its object.
  reap_first() {
    if ! wait "${pids[$first]}"; then
      echo "FAIL ${objs[$first]}"; cat "${objs[$first]}.log"; failed=1
    fi
    first=$((first + 1))
  }
  for src in "${sources[@]}"; do
    if (( ${#pids[@]} - first >= workers )); then reap_first; fi
    o="$obj/$arch/$(basename "$src" .cpp).o"
    objs+=("$o")
    "$cxx" "${cxxflags[@]}" "${includes[@]}" -c "$src" -o "$o" 2> "$o.log" &
    pids+=($!)
  done
  while (( first < ${#pids[@]} )); do reap_first; done
  [[ $failed == 0 ]] || exit 1
  xcrun --sdk macosx libtool -static -o "$obj/$arch/libspektralab_engine.a" "${objs[@]}" 2>/dev/null
  slices+=("$obj/$arch/libspektralab_engine.a")
done
xcrun lipo -create "${slices[@]}" -output "$out/libspektralab_engine.a"
echo "static lib -> $out/libspektralab_engine.a"

# The kernels: for the app's floor (METAL_FLOOR; engine/build.sh's MACOS_MIN is the dylib's), safe math.
airs=()
for m in "$eng"/src/shaders/*.metal; do
  a="$out/air/$(basename "$m" .metal).air"
  xcrun -sdk macosx metal -fmetal-math-mode=safe -fmetal-math-fp32-functions=precise \
    -mmacos-version-min=$METAL_FLOOR -Werror -c "$m" -o "$a"
  airs+=("$a")
done

res="$out/EngineResources"
mkdir -p "$res"
rsync -a --exclude '*.metallib' --exclude '*.metalar' "$eng/resources/" "$res/"
if [[ -d "$eng/resources_product/profiles" ]]; then
  cp "$eng/resources_product/profiles/"*.json "$res/profiles/"
  cp "$eng/resources_product/NOTICE.md" "$res/PRODUCT_PROFILES_NOTICE.md"
  # the product colour films' neutral packs, which the engine lays under spektrafilm's table
  cp "$eng/resources_product/neutral_print_filters_colour.json" "$res/"
fi
cp "$root/license/SPEKTRAFILM_LICENSE.txt" "$res/LICENSE-PROFILES.txt"   # the CC BY-SA 4.0 notice of the profiles
xcrun -sdk macosx metallib "${airs[@]}" -o "$res/spektralab.metallib"
"$eng/tools/build_metal_archive.sh" "$res/spektralab.metallib" "$res/spektralab.metalar" "$out"
git -C "$root" log -1 --format='%h %cs' -- engine > "$res/ENGINE-COMMIT.txt"
echo "resources  -> $res ($(du -sh "$res" | cut -f1)), engine $(cat "$res/ENGINE-COMMIT.txt")"
