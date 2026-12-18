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
write_simple_project "$project" failed-prefix-timeout-corruption

cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";

fun sleep_tac g = (OS.Process.sleep (Time.fromReal 0.4); ALL_TAC g);

Theorem timeout_prefix:
  T /\ T
Proof
  CONJ_TAC >> sleep_tac >> ACCEPT_TAC TRUTH
QED

val _ = export_theory();
SML

low_log=$tmpdir/low.log
if (cd "$project" && "$HOLBUILD_BIN" build --tactic-timeout 0.1 ATheory) > "$low_log" 2>&1; then
  echo "expected initial tactic timeout" >&2
  exit 1
fi
require_grep "tactic timed out" "$low_log"
fp=$(find "$project/.holbuild/checkpoints" -path '*/.failed/timeout_prefix_failed_prefix.save' -print -quit)
if [[ -z "$fp" || ! -e "$fp.ok" ]]; then
  echo "expected timeout failure to save a failed-prefix checkpoint for the completed prefix" >&2
  find "$project/.holbuild/checkpoints" -print >&2 || true
  exit 1
fi

# The same proof inputs would time out again from the prefix: run it fresh.
same_log=$tmpdir/same.log
if (cd "$project" && "$HOLBUILD_BIN" build --tactic-timeout 0.1 ATheory) > "$same_log" 2>&1; then
  echo "expected the unchanged proof to time out again" >&2
  exit 1
fi
require_grep "not resuming timeout_prefix from its failed-prefix checkpoint: this proof already timed out from it" "$same_log"
require_no_grep "from: failed-prefix checkpoint" "$same_log"

# An edit after the prefix resumes; timing out again there without progress
# marks the prefix for the edited proof too.
sed -i 's/sleep_tac >> ACCEPT_TAC TRUTH/sleep_tac >> ALL_TAC >> ACCEPT_TAC TRUTH/' "$project/src/AScript.sml"
edited_log=$tmpdir/edited.log
if (cd "$project" && "$HOLBUILD_BIN" build --tactic-timeout 0.1 ATheory) > "$edited_log" 2>&1; then
  echo "expected the edited proof to time out" >&2
  exit 1
fi
require_grep "from: failed-prefix checkpoint in timeout_prefix" "$edited_log"
require_grep "this proof timed out again from its failed-prefix checkpoint" "$edited_log"
again_log=$tmpdir/again.log
if (cd "$project" && "$HOLBUILD_BIN" build --tactic-timeout 0.1 ATheory) > "$again_log" 2>&1; then
  echo "expected the edited proof to time out again" >&2
  exit 1
fi
require_grep "not resuming timeout_prefix from its failed-prefix checkpoint" "$again_log"

# A different heavy step budget is a different input too.
heavy_log=$tmpdir/heavy.log
if (cd "$project" && "$HOLBUILD_BIN" build --tactic-timeout 0.1 --heavy-tactic-timeout 3 ATheory) > "$heavy_log" 2>&1; then
  echo "expected the edited proof to time out under a larger heavy budget" >&2
  exit 1
fi
require_grep "from: failed-prefix checkpoint in timeout_prefix" "$heavy_log"

# A larger budget changes the proof inputs, so it resumes.
retry_log=$tmpdir/retry.log
(cd "$project" && "$HOLBUILD_BIN" build --tactic-timeout 2 ATheory) > "$retry_log" 2>&1
require_grep "from: failed-prefix checkpoint in timeout_prefix" "$retry_log"
require_grep "ATheory built" "$retry_log"
require_file "$project/.holbuild/obj/src/ATheory.dat"

# An edit just before the slow step rewinds the restored prefix, and the first
# step run after it times out.  The marked .meta still describes the saved
# prefix, so a later fix resumes from it.
write_salvage() {
  cat > "$project/src/AScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";

fun sleep_tac g = (OS.Process.sleep (Time.fromReal 0.4); ALL_TAC g);

Theorem timeout_prefix:
  T /\\ T
Proof
  CONJ_TAC >> $1
QED

val _ = export_theory();
SML
}
# salvage_build NAME CODE: a build at the low budget, exiting CODE.
salvage_build() {
  local code=0
  (cd "$project" && "$HOLBUILD_BIN" build --tactic-timeout 0.1 ATheory) > "$tmpdir/$1.log" 2>&1 || code=$?
  [[ $code == "$2" ]] || { echo "$1 exited $code, expected $2" >&2; cat "$tmpdir/$1.log" >&2; exit 1; }
}
write_salvage 'ALL_TAC >> sleep_tac >> ACCEPT_TAC TRUTH'
salvage_build salvage-seed 1
write_salvage '(sleep_tac >> ALL_TAC) >> sleep_tac >> ACCEPT_TAC TRUTH'
salvage_build salvage-rewound 1
require_grep "from: failed-prefix checkpoint in timeout_prefix" "$tmpdir/salvage-rewound.log"
require_grep "this proof timed out again from its failed-prefix checkpoint" "$tmpdir/salvage-rewound.log"
write_salvage 'ALL_TAC >> ACCEPT_TAC TRUTH'
salvage_build salvage-fixed 0
require_grep "from: failed-prefix checkpoint in timeout_prefix" "$tmpdir/salvage-fixed.log"
require_grep "ATheory built" "$tmpdir/salvage-fixed.log"
