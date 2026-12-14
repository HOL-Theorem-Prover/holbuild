#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT

targets=(ReproTopTheory ReproBaseTheory)
fingerprint=$'^fingerprint\tReproBaseTheory\ttheorem\tbase_thm\t[0-9a-f]\\{64\\}\tcheat$'

write_theories() {
  local dir=$1
  mkdir -p "$dir"
  cat > "$dir/ReproBaseScript.sml" <<'SML'
Theory ReproBase

Theorem base_thm:
  T
Proof
  simp []
QED
SML
  cat > "$dir/ReproTopScript.sml" <<'SML'
Theory ReproTop
Ancestors ReproBase

Theorem top_thm:
  T
Proof
  ACCEPT_TAC base_thm
QED
SML
}

reject_cheat() {
  local mode=$1 log=$tmpdir/$1.log
  local -a flags=()
  [[ $mode == plain ]] || flags=("$mode")
  if "$HOLBUILD_BIN" check "${flags[@]}" "${targets[@]}" > "$log" 2>&1; then
    grep -E '^(Repro|fingerprint[[:space:]]+Repro)' "$log" >&2
    echo "check ($mode) accepted the cheated theory" >&2
    exit 1
  fi
  require_grep '^ReproBaseTheory.base_thm: cheat$' "$log"
}

check_fingerprints() {
  reject_cheat --with-fingerprints
  require_grep "$fingerprint" "$tmpdir/--with-fingerprints.log"
  "$HOLBUILD_BIN" check --fingerprint "${targets[@]}" > "$tmpdir/fingerprint.log" 2>&1 ||
    { tail -n 40 "$tmpdir/fingerprint.log" >&2; exit 1; }
  require_grep "$fingerprint" "$tmpdir/fingerprint.log"
}

configure_load() {
  cat >> holproject.toml <<'TOML'

[run]
loads = ["CheckLib"]
TOML
}

for layout in orphaned retained; do
  project=$tmpdir/$layout
  write_simple_project "$project" check-orphaned-objects
  cd "$project"

  # A child directory precedes its parent in the old walk, regardless of
  # filesystem order. The retained directory sorts before the new directory.
  old=src/old
  new=src
  if [[ $layout == retained ]]; then
    old=src/a
    new=src/z
  fi
  write_theories "$old"
  if [[ $layout == retained ]]; then
    configure_load
    cat > "$old/CheckLib.sig" <<'SML'
signature CHECK_LIB = sig end
SML
    cat > "$old/CheckLib.sml" <<'SML'
structure CheckLib :> CHECK_LIB = struct
  open ReproBaseTheory
end
SML
  fi
  "$HOLBUILD_BIN" check "${targets[@]}"
  mkdir -p "$new"
  mv "$old"/*Script.sml "$new/"
  sed -i 's/simp \[\]/cheat/' "$new/ReproBaseScript.sml"
  require_file ".holbuild/obj/$old/ReproBaseTheory.uo"

  if [[ $layout == retained ]]; then
    mv "$old/CheckLib.sml" "$new/"
    write_simple_project "$project" check-orphaned-objects
  else
    rmdir "$old"
  fi
  reject_cheat plain
  check_fingerprints

  if [[ $layout == retained ]]; then
    configure_load
    check_fingerprints
  fi
done
