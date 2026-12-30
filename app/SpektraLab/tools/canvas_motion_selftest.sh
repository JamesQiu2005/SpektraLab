#!/bin/bash
# canvas_motion_selftest.sh -- tools/canvas_motion_selftest.swift, built for Mac Catalyst: the clock (CanvasClock.swift) is UIKit's.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd); src="$here/Sources/Features/Develop"
work=$(mktemp -d "${TMPDIR:-/tmp}/canvas-motion-selftest.XXXXXX"); trap 'rm -rf "$work"' EXIT
sdk=$(xcrun --sdk macosx --show-sdk-path)
swiftc -O -D DEBUG -parse-as-library -target "$(uname -m)-apple-ios18.0-macabi" -sdk "$sdk" \
  -Fsystem "$sdk/System/iOSSupport/System/Library/Frameworks" -I "$sdk/System/iOSSupport/usr/lib/swift" -L "$sdk/System/iOSSupport/usr/lib/swift" \
  "$src/CanvasMotion.swift" "$src/CanvasGesture.swift" "$src/CanvasZoom.swift" "$src/CanvasClock.swift" "$here/Sources/Mac/Canvas/MacCanvasMotionCheck.swift" "$here/tools/canvas_motion_selftest.swift" -o "$work/selftest"
"$work/selftest"
