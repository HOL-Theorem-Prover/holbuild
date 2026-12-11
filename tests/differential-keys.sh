#!/usr/bin/env bash
# Builds the same projects with two holbuild binaries, each with its own cold
# cache, and fails on any difference in their key dumps (with the portable and
# with the real toolchain key) or in what they write under .holbuild.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export HOLBUILD_ROOT="$ROOT"
export HOLBUILD_TEST_GLOBAL_CACHE="${HOLBUILD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/holbuild}"
unset HOLBUILD_CACHE

# shellcheck source=lib.sh
source "$ROOT/tests/lib.sh"

if [[ $# -ne 2 ]]; then
  echo "usage: tests/differential-keys.sh BASE_HOLBUILD NEW_HOLBUILD" >&2
  exit 2
fi
BASE_BIN=$(realpath "$1")
NEW_BIN=$(realpath "$2")
TMP=$(make_temp_dir)
trap 'cleanup_temp_dir "$TMP"' EXIT

# Plain .sml modules that reach project modules, HOL theories and HOL
# libraries through loads and qualified names, across directories.
write_plain_sml_project() {
  local project=$1
  write_simple_project "$project" plain-sml
  mkdir -p "$project/src/sub"
  printf 'structure A = struct val x = 1 end\n' > "$project/src/A.sml"
  printf 'structure B = struct val y = A.x + 1 end\n' > "$project/src/sub/B.sml"
  printf 'structure C = struct open listTheory val z = B.y end\n' > "$project/src/C.sml"
  printf 'val _ = load "bossLib";\nstructure D = struct val t = boolLib.TRUTH val c = C.z end\n' > "$project/src/D.sml"
}

capture() {
  local side=$1 bin=$2 project=$3 out=$4
  rm -rf "$project/.holbuild"
  mkdir -p "$out"
  (
    use_case_cache "$TMP/cache-$side"
    cd "$project"
    HOLBUILD_DUMP_KEYS="$out/portable.keys" HOLBUILD_DUMP_KEYS_TOOLCHAIN_KEY=golden-toolchain-v1 "$bin" -j1 build >/dev/null
    HOLBUILD_DUMP_KEYS="$out/real.keys" "$bin" -j1 build >/dev/null
  )
  cp -R "$project/.holbuild/obj" "$project/.holbuild/dep" "$out/"
}

status=0
for fixture in plain_sml_project; do
  project="$TMP/$fixture"
  "write_$fixture" "$project"
  capture base "$BASE_BIN" "$project" "$TMP/base/$fixture"
  capture new "$NEW_BIN" "$project" "$TMP/new/$fixture"
  diff -r -u "$TMP/base/$fixture" "$TMP/new/$fixture" || status=1
done
exit "$status"
