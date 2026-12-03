#!/usr/bin/env bash
# stage-android.sh -- put the engine host and its resources into the Android project.
#
#   engine/build-android.sh            # builds build/android-arm64/{spektralab-host,engine/}
#   desktop/scripts/stage-android.sh   # copies them into src-tauri/gen/android/app (both gitignored there)
#
# The host ships as lib/arm64-v8a/libspektralab_host.so: Android only runs programs from the app's native
# library folder (extracted at install, see the manifest). MainActivity copies assets/engine to app storage.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
src="$repo/build/android-arm64"
app="$repo/desktop/src-tauri/gen/android/app/src/main"
[[ -x "$src/spektralab-host" && -d "$src/engine/vulkan" ]] || { echo "run engine/build-android.sh first" >&2; exit 1; }
kernels=$(ls "$src/engine/vulkan"/*.spv | wc -l)
[[ "$kernels" -eq 65 ]] || { echo "expected 65 kernels in $src/engine/vulkan, found $kernels" >&2; exit 1; }

# Refuse a stale host. It would ship silently: the frontend is rebuilt with every APK (beforeBuildCommand), the
# host only when engine/build-android.sh is rerun, and a host that predates a wire key ignores it without an error
# (an old host given `open.no_film` opens every photograph with the default film).
stale() { echo "stage-android: $1. Run engine/build-android.sh again." >&2; exit 1; }
# What the host is built from (engine/build-android.sh reads these, and the resources it stages).
inputs=(engine/src engine/include engine/host engine/third_party engine/resources engine/resources_product
        engine/CMakeLists.txt engine/host/CMakeLists.txt engine/build-android.sh)
rev="$(cat "$src/spektralab-host.rev" 2>/dev/null || true)"
[[ -n "$rev" && "$rev" != unknown ]] || stale "the host in $src records no commit (built before this check, or outside git)"
git -C "$repo" cat-file -e "$rev^{commit}" 2>/dev/null || stale "the host was built from $rev, which is not in this checkout"
since="$(git -C "$repo" log --oneline "$rev..HEAD" -- "${inputs[@]}")"
[[ -z "$since" ]] || stale "the engine changed after the host was built ($rev):"$'\n'"$since"
# Uncommitted engine edits: each must be older than the host that should contain it.
while IFS= read -r f; do
  if [[ -e "$repo/$f" && "$repo/$f" -nt "$src/spektralab-host" ]]; then stale "$f was edited after the host was built"; fi
done < <(git -C "$repo" diff --name-only HEAD -- "${inputs[@]}"; git -C "$repo" ls-files --others --exclude-standard -- "${inputs[@]}")
# No check for wire-key strings in the binary: clang builds short std::string literals ("no_film") from immediates,
# so a current host has no such text in it either.

mkdir -p "$app/jniLibs/arm64-v8a"
install -m 755 "$src/spektralab-host" "$app/jniLibs/arm64-v8a/libspektralab_host.so"
rm -rf "$app/assets/engine"
mkdir -p "$app/assets"
cp -r "$src/engine" "$app/assets/engine"
echo "staged: jniLibs/arm64-v8a/libspektralab_host.so, assets/engine ($kernels kernels)"
