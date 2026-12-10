#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir"' EXIT

project=$tmpdir/project
write_simple_project "$project" check-orphaned-objects
cd "$project"

# The old object directory is nested so the old walk places it first
# irrespective of filesystem enumeration order.
mkdir src/old
cat > src/old/ReproBaseScript.sml <<'SML'
Theory ReproBase

Theorem base_thm:
  T
Proof
  simp []
QED
SML
cat > src/old/ReproTopScript.sml <<'SML'
Theory ReproTop
Ancestors ReproBase

Theorem top_thm:
  T
Proof
  ACCEPT_TAC base_thm
QED
SML
targets=(ReproTopTheory ReproBaseTheory)
"$HOLBUILD_BIN" check "${targets[@]}"
mv src/old/*Script.sml src/
rmdir src/old
sed -i 's/simp \[\]/cheat/' src/ReproBaseScript.sml

for mode in plain --with-fingerprints; do
  flags=()
  [[ $mode == plain ]] || flags=("$mode")
  log=$tmpdir/$mode.log
  if "$HOLBUILD_BIN" check "${flags[@]}" "${targets[@]}" > "$log" 2>&1; then
    grep -E '^(Repro|fingerprint[[:space:]]+Repro)' "$log" >&2
    echo "check ($mode) accepted the cheated theory" >&2
    exit 1
  fi
  require_grep '^ReproBaseTheory.base_thm: cheat$' "$log"
done

require_file .holbuild/obj/src/old/ReproBaseTheory.uo
expected=$'^fingerprint\tReproBaseTheory\ttheorem\tbase_thm\t[0-9a-f]*\tcheat$'
require_grep "$expected" "$tmpdir/--with-fingerprints.log"
"$HOLBUILD_BIN" check --fingerprint "${targets[@]}" > "$tmpdir/fingerprint.log" 2>&1
require_grep "$expected" "$tmpdir/fingerprint.log"
