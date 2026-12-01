#!/usr/bin/env bash
# A HOL artifact layout the user sets (HOLOBJROOT/HOLSRCROOT, or objroot in
# holproject.local.toml) leaves a theory child's products in its stage and
# its dependencies' where holbuild installed and restored them.  HOLs
# without layouts ignore both.
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
cleanup() { cleanup_temp_dir "$tmpdir"; }
trap cleanup EXIT

write_theory() {
  local project=$1 name=$2 parent=$3
  cat > "$project/src/${name}Script.sml" <<SML
Theory $name
Ancestors $parent

Theorem ${name}_thm:
  T
Proof
  simp[]
QED
SML
}

# Builds A and B, restores both from the cache into an empty project, then
# builds C, whose child loads the restored theories.
check_layout() {
  local label=$1
  shift
  local project=$tmpdir/$label objroot=$tmpdir/$label-objroot
  use_case_cache "$tmpdir/$label-cache"
  mkdir -p "$project/src"
  cat > "$project/holproject.toml" <<TOML
$(write_schema2_prelude)
[project]
name = "layout"

[build]
members = ["src"]
TOML
  if [[ $label == toml ]]; then
    printf 'objroot = "%s"\n' "$objroot" > "$project/holproject.local.toml"
  fi
  write_theory "$project" A bool
  write_theory "$project" B A
  (cd "$project" && env "$@" "$HOLBUILD_BIN" build BTheory) > "$tmpdir/$label-first.log" 2>&1
  rm -rf "$project/.holbuild"
  (cd "$project" && env "$@" "$HOLBUILD_BIN" build BTheory) > "$tmpdir/$label-restore.log" 2>&1
  require_grep "ATheory restored from cache" "$tmpdir/$label-restore.log"
  require_grep "BTheory restored from cache" "$tmpdir/$label-restore.log"
  write_theory "$project" C B
  (cd "$project" && env "$@" "$HOLBUILD_BIN" build CTheory) > "$tmpdir/$label-dependent.log" 2>&1
  if grep -q "CTheory restored from cache" "$tmpdir/$label-dependent.log"; then
    echo "$label: CTheory was not built" >&2
    exit 1
  fi
  if [[ -e $objroot ]]; then
    echo "$label: HOL wrote into the user's objroot:" >&2
    find "$objroot" >&2
    exit 1
  fi
}

check_layout env HOLSRCROOT="$tmpdir/env" HOLOBJROOT="$tmpdir/env-objroot"
check_layout toml
