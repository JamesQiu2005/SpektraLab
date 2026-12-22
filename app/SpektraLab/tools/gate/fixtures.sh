# fixtures.sh -- sourced (never run) by the checks that need RAW files: where they are, and which one to take.
#
#   source "$here/tools/gate/fixtures.sh"
#   spk_raws [EXT…]              # every RAW, one path a line; with extensions, only those
#   raw=$(spk_raw 1)             # the Nth of them; status 1 and nothing printed when there are fewer
#   raw=$(spk_raw_smallest)      # the quickest to decode
#   raw=$(spk_raw_named X.DNG)   # a file by its name, wherever in the folder; status 1 when it is not there
#   spk_not_run WHAT WHY         # a part that needs what this checkout does not carry: said, and gathered by gate.py
#
# The folder is the repository's own `curated_RAW_test/` (its README.md), so a fresh clone has what the checks need, on
# any Mac and at any path. Anyone's own RAWs may be dropped into it, in folders or not: the decode checks go through all
# of them. SPEKTRALAB_RAW_TESTS names another folder instead (a larger set kept elsewhere). Nothing else is looked at:
# no main checkout, no sibling repository, no path of one Mac's (2026-12-22).
#
# The four files the repository carries come first, in this order, so that a file dropped in never changes which
# picture an in-app check develops: two 45 MP frames (one upright, one across), a 16 MP DNG and a 12 MP ORF.
SPK_RAW_FIRST=(_DSC2663.NEF _DSC2704.NEF R0030032.DNG TG-7_UWAG0002.ORF)

spk_raw_folder() {
  if [[ -n "${SPEKTRALAB_RAW_TESTS:-}" ]]; then echo "$SPEKTRALAB_RAW_TESTS"; return; fi
  (CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../../.." && echo "$(pwd)/curated_RAW_test")
}

# The RAWs by the extensions the checks decode; a folder whose name starts with "_" holds what was made from them.
_spk_raw_all() {
  local dir; dir=$(spk_raw_folder)
  [[ -d "$dir" ]] || return 0
  (cd -- "$dir" && find -L . -type d -name '_*' -prune -o -type f \( -iname '*.arw' -o -iname '*.nef' -o -iname '*.cr2' -o -iname '*.cr3' \
    -o -iname '*.raf' -o -iname '*.rw2' -o -iname '*.orf' -o -iname '*.dng' \) -print | LC_ALL=C sort) | while IFS= read -r f; do echo "$dir/${f#./}"; done
}

spk_raws() {
  local all name f ext want
  all=$(_spk_raw_all)
  [[ -n "$all" ]] || return 0
  { for name in "${SPK_RAW_FIRST[@]}"; do grep -F "/$name" <<< "$all" | head -1 || true; done
    echo "$all"; } | awk '!seen[$0]++' | while IFS= read -r f; do
    if [[ $# -eq 0 ]]; then echo "$f"; continue; fi
    ext=$(tr 'A-Z' 'a-z' <<< "${f##*.}")
    for want in "$@"; do if [[ "$ext" == "$want" ]]; then echo "$f"; fi; done
  done
}

spk_raw() {
  local n=$1 f; shift
  f=$(spk_raws "$@" | sed -n "${n}p")
  [[ -n "$f" ]] && echo "$f"
}

spk_raw_smallest() {
  local f; f=$(spk_raws | while IFS= read -r f; do echo "$(stat -L -f %z "$f") $f"; done | sort -n | sed -n 1p | cut -d' ' -f2-)
  [[ -n "$f" ]] && echo "$f"
}

spk_raw_named() {
  local f; f=$(_spk_raw_all | grep -F "/$1" | sed -n 1p || true)
  [[ -n "$f" ]] && echo "$f"
}

spk_not_run() { echo "NOT RUN HERE: $1: $2"; }
