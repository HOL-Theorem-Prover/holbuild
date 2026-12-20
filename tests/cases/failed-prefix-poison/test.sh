#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" failed-prefix-poison

write_bad_source() {
  cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";

Theorem poison:
  T /\ T
Proof
  CONJ_TAC >> FAIL_TAC "make failed-prefix checkpoint" >> ACCEPT_TAC TRUTH
QED

val _ = export_theory();
SML
}

write_good_source() {
  cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";

Theorem poison:
  T /\ T
Proof
  CONJ_TAC >> ACCEPT_TAC TRUTH
QED

val _ = export_theory();
SML
}

bad_log=$tmpdir/bad.log
write_bad_source
if (cd "$project" && "$HOLBUILD_BIN" build ATheory) > "$bad_log" 2>&1; then
  echo "expected initial proof failure" >&2
  exit 1
fi
require_grep "make failed-prefix checkpoint" "$bad_log"

fp=$(find "$project/.holbuild/checkpoints" -path '*/.failed/poison_failed_prefix.save' -print -quit)
if [[ -z "$fp" || ! -e "$fp.ok" ]]; then
  echo "expected failed-prefix checkpoint" >&2
  find "$project/.holbuild/checkpoints" -print >&2 || true
  exit 1
fi

# Keep the header well formed but make it disagree with the saved heap.
# The driver should select it, then the child should reject it before salvage.
sed -i 's/^step_count=.*/step_count=999/' "$fp.meta"

write_good_source
retry_log=$tmpdir/retry.log
if ! (cd "$project" && "$HOLBUILD_BIN" build ATheory) > "$retry_log" 2>&1; then
  echo "build failed after poisoned failed-prefix checkpoint; expected automatic recovery" >&2
  cat "$retry_log" >&2
  exit 1
fi
require_grep "from: failed-prefix checkpoint in poison" "$retry_log"
require_grep "discarding failed-prefix checkpoint" "$retry_log"
require_file "$project/.holbuild/obj/src/ATheory.dat"
