#!/bin/bash
# setup_tests.sh -- what a Mac needs to build SpektraLab and run every test, looked for one by one: what is missing is
# named with the command that puts it there. Run once after cloning, and again when something is not found.
#
#   tools/setup_tests.sh
#
# It changes one thing: a Python environment with numpy for the engine's checks, in build/tests-venv (nothing is
# installed into the system's Python). Exit 0 when all of it is there.
set -uo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
source "$here/tools/gate/fixtures.sh"
bad=0
ok()   { echo "ok       $1"; }
need() { echo "MISSING  $1"; echo "         $2"; bad=$((bad + 1)); }

[[ "$(uname -m)" == arm64 ]] && ok "Apple silicon" || need "Apple silicon" "the checks are made on, and for, an Apple silicon Mac"
xcode=$(xcodebuild -version 2> /dev/null | sed -n 's/^Xcode \([0-9]*\).*/\1/p')
if [[ -n "$xcode" && "$xcode" -ge 27 ]]; then ok "$(xcodebuild -version | head -1)"
else need "Xcode 27 or later (this Mac: ${xcode:-none selected})" "install it, then: sudo xcode-select -s /Applications/Xcode.app"; fi
if xcrun -sdk macosx metal --version > /dev/null 2>&1; then ok "the Metal toolchain"
else need "the Metal toolchain" "xcodebuild -downloadComponent MetalToolchain"; fi
venv="$here/build/tests-venv"
if ! "$venv/bin/python" -c 'import numpy' 2> /dev/null; then
  echo "         making $venv (numpy)"
  mkdir -p "$here/build"
  python3 -m venv "$venv" && "$venv/bin/python" -m pip install --quiet --disable-pip-version-check numpy
fi
if "$venv/bin/python" -c 'import numpy' 2> /dev/null; then ok "numpy, in build/tests-venv"
else need "numpy, in build/tests-venv" "it is fetched from PyPI: check the network and run this again"; fi
count=$(spk_raws | wc -l | tr -d ' ')
if [[ "$count" -ge 4 ]]; then ok "$count RAW files in $(spk_raw_folder)"
else need "RAW files in $(spk_raw_folder) ($count found, four needed)" "git checkout -- curated_RAW_test (see its README.md)"; fi
if [[ -d "$here/build/DerivedData/Build/Products/Debug-maccatalyst/SpektraLab.app" ]]; then ok "the Debug app is built"
else echo "note     the Debug app is not built yet: ./run.sh builds and opens it (the in-app checks run that build)"; fi
echo
if [[ $bad -eq 0 ]]; then echo "Ready. Next: ./run.sh to build and open the app, then python3 tools/gate.py full"
else echo "$bad missing: see above."; fi
[[ $bad -eq 0 ]]
