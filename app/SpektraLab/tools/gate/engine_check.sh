#!/bin/bash
# engine_check.sh -- the engine's gate, for `tools/gate.py area` when a change touches engine/ (AGENTS.md: "Engine parity
# harnesses only when engine inputs, kernels, resources or the render boundary changed").
#
# `engine/build.sh all`, never `dylib` alone: `dylib` leaves dump_json, dump_setup and gpu_smoke as they were, and three
# harnesses then grade a days-old engine green. Then:
#
# - **what any Mac can run**: the generated colour chart against its reference (engine/tests/chart_checks.py), the
#   product's own films, the shadows' toe guard, Grain Softness, the boundary (gpu_smoke) and the math guard. They need
#   numpy: SPEKTRALAB_PYTHON, else build/tests-venv (tools/setup_tests.sh makes it), else a python3 that has it.
# - **the six parity harnesses** (docs/agents/BUILD-AND-TEST.md) against spektrafilm's Python, where
#   SPEKTRALAB_REFERENCE_ROOT (or REF) names its checkout with its .venv. Without one they are said not to have run,
#   which gate.py says again beside its verdict, and which a release is not passed with.
set -uo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
# A whole invocation owns the host slot. Nested engine steps inherit it.
if [[ -n "${SPK_SWARM_SESSION:-}" && -z "${SPK_SWARM_HELD:-}" ]]; then
  exec python3 "$here/tools/gate/swarm.py" run -- /bin/bash "$0" "$@"
fi
repo=$(CDPATH= cd -- "$here/../.." && pwd)
ref=${SPEKTRALAB_REFERENCE_ROOT:-${REF:-}}
[[ -n "$ref" && ! -x "$ref/.venv/bin/python" ]] && { echo "engine_check: FAIL no .venv/bin/python under SPEKTRALAB_REFERENCE_ROOT ($ref)"; exit 2; }
py=""
for c in "${SPEKTRALAB_PYTHON:-}" "$here/build/tests-venv/bin/python" "${ref:+$ref/.venv/bin/python}" python3; do
  if [[ -n "$c" ]] && "$c" -c 'import numpy' 2> /dev/null; then py=$c; break; fi
done
[[ -n "$py" ]] || { echo "engine_check: FAIL no Python with numpy: run tools/setup_tests.sh"; exit 2; }
cd "$repo"
mkdir -p "$here/build"
start=$(date +%s)
engine/build.sh all > "$here/build/engine-check-build.log" 2>&1 || { tail -20 "$here/build/engine-check-build.log"; echo "engine_check: FAIL engine/build.sh all"; exit 1; }
status=0
source "$here/tools/gate/fixtures.sh"
# parity_render and parity_lut compare the two engines on parity_render's synthetic 512-pixel frame.
frame=(--size 512); frame_note=", synthetic 512 px"
if [[ -z "$ref" ]]; then
  spk_not_run "the engine's six parity harnesses" "no checkout of spektrafilm's Python reference (SPEKTRALAB_REFERENCE_ROOT); the colour chart stands in for them"
else
for h in parity_setup parity_schema parity_render parity_session parity_grain parity_lut; do
  t0=$(date +%s)
  args=(); note=""
  if [[ $h == parity_render || $h == parity_lut ]]; then args=(${frame[@]+"${frame[@]}"}); note=$frame_note; fi
  if SPEKTRALAB_REFERENCE_ROOT="$ref" PYTHONPATH="$ref/src:engine/tests" "$ref/.venv/bin/python" "engine/tests/$h.py" ${args[@]+"${args[@]}"} > "$here/build/engine-check-$h.log" 2>&1; then
    echo "engine_check: ok    $h ($(( $(date +%s) - t0 )) s$note)"
  else
    echo "engine_check: FAIL  $h ($(( $(date +%s) - t0 )) s$note): $(tail -1 "$here/build/engine-check-$h.log")"; status=1
  fi
done
fi
# A generated chart on six film and paper pairs, against the prints of the engine the parity harnesses last passed.
t0=$(date +%s)
if "$py" engine/tests/chart_checks.py --dylib engine/build/libspektralab_engine.dylib > "$here/build/engine-check-chart.log" 2>&1; then
  echo "engine_check: ok    chart_checks ($(( $(date +%s) - t0 )) s)"
else
  echo "engine_check: FAIL  chart_checks ($(( $(date +%s) - t0 )) s): $(grep FAIL "$here/build/engine-check-chart.log" | head -1)"; status=1
fi
# The product's own colour negatives (engine/resources_product: Portra 160NC/VC, 400NC/VC): the engine's packs for
# them, the print stage's hue on all 32 pairs, their film edge. Needs only numpy and the dylib built above.
t0=$(date +%s)
if "$py" engine/tests/portra_nc_vc_checks.py --dylib engine/build/libspektralab_engine.dylib \
     > "$here/build/engine-check-portra_nc_vc.log" 2>&1; then
  echo "engine_check: ok    portra_nc_vc_checks ($(( $(date +%s) - t0 )) s)"
else
  echo "engine_check: FAIL  portra_nc_vc_checks ($(( $(date +%s) - t0 )) s): $(tail -1 "$here/build/engine-check-portra_nc_vc.log")"; status=1
fi
# A catalogued pair's shadows (2026-11-20): the print table's toe guard on Portra 400 → Portra Endura, the default pair
# and the one table that ships — the ramps monotone, the grain on black, the floor, and nothing at or above −2 EV moved.
# Each bar is shown red with the guard off by the check itself. Needs only numpy and the dylib built above.
t0=$(date +%s)
if "$py" engine/tests/minilab_toe_checks.py --dylib engine/build/libspektralab_engine.dylib \
     > "$here/build/engine-check-minilab_toe.log" 2>&1; then
  echo "engine_check: ok    minilab_toe_checks ($(( $(date +%s) - t0 )) s)"
else
  echo "engine_check: FAIL  minilab_toe_checks ($(( $(date +%s) - t0 )) s): $(tail -1 "$here/build/engine-check-minilab_toe.log")"; status=1
fi
# Grain Softness (grain_softness_um, 2026-11-23): 0 and a softness under the stock's own blur are the old picture byte
# for byte, grain off is untouched, 16 um softens the grain's deviation and blurs no edge, on both grain paths (the one
# layer is every black-and-white film's). Needs only numpy and the dylib built above. `--before` (an engine built from
# 1340cae3^) is the bar that can see a field acting at 0; it is run by hand, not here.
t0=$(date +%s)
if "$py" engine/tests/grain_softness_checks.py --dylib engine/build/libspektralab_engine.dylib \
     > "$here/build/engine-check-grain_softness.log" 2>&1; then
  echo "engine_check: ok    grain_softness_checks ($(( $(date +%s) - t0 )) s)"
else
  echo "engine_check: FAIL  grain_softness_checks ($(( $(date +%s) - t0 )) s): $(tail -1 "$here/build/engine-check-grain_softness.log")"; status=1
fi
# A region of the frame (API-SPEC §26, 2026-12-22): a part of a render made alone is the whole render's there, at four
# places, on every blur and draw the wire has. Shown red by its own three broken rules (too little context, the region's own
# pitch, the draws a pixel over). Needs only numpy and the dylib built above.
t0=$(date +%s)
if "$py" engine/tests/region_checks.py > "$here/build/engine-check-region.log" 2>&1; then
  code=0
  for rule in halo short pitch draws; do
    "$py" engine/tests/region_checks.py --break $rule --case defaults --case exact > "$here/build/engine-check-region-$rule.log" 2>&1 && { echo "engine_check: FAIL  region_checks --break $rule passed"; code=1; }
  done
  [[ $code -eq 0 ]] && echo "engine_check: ok    region_checks, and red under its four broken rules ($(( $(date +%s) - t0 )) s)" || status=1
else
  echo "engine_check: FAIL  region_checks ($(( $(date +%s) - t0 )) s): $(grep FAIL "$here/build/engine-check-region.log" | head -1)"; status=1
fi
# The direct passes and the coarse blurs against the nodes they stand for; it shows itself red on a 0.2 % exposure.
t0=$(date +%s)
if "$py" engine/tests/direct_pass_checks.py > "$here/build/engine-check-direct_pass.log" 2>&1; then
  echo "engine_check: ok    direct_pass_checks ($(( $(date +%s) - t0 )) s)"
else
  echo "engine_check: FAIL  direct_pass_checks ($(( $(date +%s) - t0 )) s): $(grep FAIL "$here/build/engine-check-direct_pass.log" | head -1)"; status=1
fi
# The cases the direct passes took on 2026-12-27, each against the nodes it stands for: a film edge, a leak, a date and
# an edge burn (canvas), the film side's variants, the print's variants, and the two speed rounds' own rows.
for h in direct_canvas_checks direct_film_variants_checks direct_print_variants_checks direct_film_speed_checks direct_print_speed_checks; do
  t0=$(date +%s)
  if "$py" engine/tests/$h.py > "$here/build/engine-check-$h.log" 2>&1; then
    echo "engine_check: ok    $h ($(( $(date +%s) - t0 )) s)"
  else
    echo "engine_check: FAIL  $h ($(( $(date +%s) - t0 )) s): $(grep FAIL "$here/build/engine-check-$h.log" | head -1)"; status=1
  fi
done
# The kernels compile for the app's floor too. engine/build.sh compiles them for its dylib's macOS (15), the app's
# build for an older one (tools/build_engine_mac.sh, METAL_FLOOR), whose Metal lacks what the newer has: a lambda in
# film_direct.metal passed every row above and stopped the app's build (2026-12-27). The floor is read from that
# script, not kept here. SPK_FLOOR_KERNELS names other files to compile instead: the row red on that kernel as it was.
t0=$(date +%s)
floor=$(sed -n 's/^METAL_FLOOR=\([0-9.]*\).*/\1/p' "$here/tools/build_engine_mac.sh")
floor_dir=$(mktemp -d "${TMPDIR:-/tmp}/spk-floor.XXXXXX")
floor_bad=""
[[ -n "$floor" ]] || floor_bad="no METAL_FLOOR in tools/build_engine_mac.sh"
if [[ -z "$floor_bad" ]]; then
  for m in ${SPK_FLOOR_KERNELS:-engine/src/shaders/*.metal}; do
    xcrun -sdk macosx metal -fmetal-math-mode=safe -fmetal-math-fp32-functions=precise -mmacos-version-min="$floor" -Werror \
      -I engine/src/shaders -c "$m" -o "$floor_dir/$(basename "$m" .metal).air" > "$floor_dir/log" 2>&1 \
      || { floor_bad="$(basename "$m"): $(grep -m1 error: "$floor_dir/log")"; break; }
  done
fi
rm -rf "$floor_dir"
if [[ -z "$floor_bad" ]]; then
  echo "engine_check: ok    the kernels compile for macOS $floor, the app's floor ($(( $(date +%s) - t0 )) s)"
else
  echo "engine_check: FAIL  the kernels for macOS ${floor:-?}, the app's floor: $floor_bad"; status=1
fi
# The 场景 layers' own gates (API-SPEC §23), a region's masks among them.
t0=$(date +%s)
if engine/build/scene_layers_checks engine/resources gates > "$here/build/engine-check-scene_layers.log" 2>&1; then
  echo "engine_check: ok    scene_layers_checks ($(( $(date +%s) - t0 )) s)"
else
  echo "engine_check: FAIL  scene_layers_checks ($(( $(date +%s) - t0 )) s): $(grep FAIL "$here/build/engine-check-scene_layers.log" | head -1)"; status=1
fi
engine/build/gpu_smoke engine/resources/spektralab.metallib > "$here/build/engine-check-gpu_smoke.log" 2>&1 \
  && echo "engine_check: ok    gpu_smoke" || { echo "engine_check: FAIL  gpu_smoke"; status=1; }
engine/tests/check_math_guard.sh > "$here/build/engine-check-math_guard.log" 2>&1 \
  && echo "engine_check: ok    check_math_guard" || { echo "engine_check: FAIL  check_math_guard"; status=1; }
# A quit while a render is running (tools/exit_render_check.swift): a static the exit destroys under the render thread is
# "quit unexpectedly" to a person. Run by hand only until 2026-12-26, when 54 of 60 such quits crashed and no gate had said so.
t0=$(date +%s)
if "$here/tools/exit_render_check.sh" 60 > "$here/build/engine-check-exit_render.log" 2>&1; then
  echo "engine_check: ok    exit_render_check ($(( $(date +%s) - t0 )) s)"
else
  echo "engine_check: FAIL  exit_render_check ($(( $(date +%s) - t0 )) s): $(tail -1 "$here/build/engine-check-exit_render.log")"; status=1
fi
echo "engine_check: $(( $(date +%s) - start )) s, $([[ $status -eq 0 ]] && echo passed || echo FAILED)"
exit $status
