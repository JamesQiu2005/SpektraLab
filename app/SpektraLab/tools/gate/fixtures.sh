# fixtures.sh -- where the checks' pictures are, for a check script to source: none of them is in a checkout.
#
#   source "$here/tools/gate/fixtures.sh"
#   raw=$(spk_fixture "A7m3/DSC03710.ARW") || echo "not on this Mac"
#
# The camera files are gitignored and kept at a checkout's root in RAW_decode_tests/ (tests/Test_image/, the 1.x
# layout, is read after it), under, in order: SPEKTRALAB_FIXTURES_ROOT (the nightly's variable), this checkout, and the
# main checkout (a worktree's git common directory). The same order as engine/tests/fixtures.py and gate.py's dataset().
# A check that finds nothing says so and exits 2 (not run), never 0 (trap 26).

spk_fixture_roots() {
  local repo common
  repo=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../../.." && pwd)
  common=$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
  [[ -n "${SPEKTRALAB_FIXTURES_ROOT:-}" ]] && echo "$SPEKTRALAB_FIXTURES_ROOT"
  echo "$repo"
  [[ -n "$common" ]] && echo "${common%/.git}"
}

# A checkout beside this one or beside the main checkout (SpektraLab_library: the SDK's schema for the Capture One checks);
# status 1 with nothing printed when neither has it.
spk_sibling() {
  local root
  while IFS= read -r root; do
    if [[ -d "$root/../$1" ]]; then (CDPATH= cd -- "$root/../$1" && pwd); return 0; fi
  done < <(spk_fixture_roots)
  return 1
}

# The first RAW_decode_tests/<rel> or tests/Test_image/<rel> that exists; status 1 with nothing printed when none does.
spk_fixture() {
  local root folder
  while IFS= read -r root; do
    for folder in RAW_decode_tests tests/Test_image; do
      if [[ -e "$root/$folder/$1" ]]; then echo "$root/$folder/$1"; return 0; fi
    done
  done < <(spk_fixture_roots)
  return 1
}
