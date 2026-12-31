#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# A build marked --probes-may-follow prints a handle for each failing step and
# each hole, and keeps a state for the points that have one.  An unmarked
# build prints no handle and keeps no state.

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"
store=$tmpdir/cache/checkpoint-store

project=$tmpdir/project
write_simple_project "$project" probe-points

cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";

val accepts = fn (t : tactic) => true;

Theorem step_hole:
  T /\ T
Proof
  conj_tac
  >- simp[]
  >- cheat
QED

Theorem unsplit_hole:
  T
Proof
  SUBGOAL_THEN ``T`` (fn th => cheat)
  >- simp[]
QED

Theorem alternates:
  T
Proof
  SUBGOAL_THEN ``T`` (fn th => ((cheat THEN_LT NTH_GOAL ALL_TAC 1) ORELSE cheat))
  >- simp[]
QED

Theorem revisited:
  T /\ T
Proof
  conj_tac >> SUBGOAL_THEN ``T`` (fn th => cheat) >> simp[]
QED

Theorem listed_holes:
  T /\ T
Proof
  conj_tac >>> ALLGOALS cheat
QED

local
  val closer = simp[]
in
Theorem in_local:
  T
Proof
  SUBGOAL_THEN ``T`` (fn th => cheat) >- closer
QED
Theorem in_local_bare:
  T
Proof
  cheat
QED
end

Theorem tail_hole:
  T /\ T
Proof
  conj_tac >- cheat >- simp[]
QED

Theorem all_goals_hole:
  T /\ T
Proof
  conj_tac >> cheat
QED

Theorem string_open:
  T
Proof
  SUBGOAL_THEN ``T`` (fn th => (print "open"; cheat))
  >- simp[]
QED

Theorem recovered:
  T
Proof
  TRY (FAIL_TAC "recovered") >> simp[]
QED

Theorem string_gap:
  T
Proof
  SUBGOAL_THEN ``T`` (fn th => (print "a\   \"; cheat))
  >- simp[]
QED

Theorem recovered_select:
  T /\ T
Proof
  TRY (conj_tac >- ALL_TAC) >> conj_tac >> simp[]
QED

Theorem op_cheat:
  T
Proof
  (op cheat) >> simp[]
QED

Theorem attributed[simp]:
  T
Proof
  cheat
QED

Theorem commented_hole:
  T
Proof
  (cheat (* todo *))
QED

Theorem built_hole:
  T
Proof
  ALL_TAC >> ACCEPT_TAC (prove (``T``, cheat))
QED

val _ = export_theory();
SML

# The goals split into 3 and each of those into 2; the last theorem's failure is
# reported after its `each:` step is already left.
cat > "$project/src/EachScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Each";

Theorem nested_each:
  (T /\ T) /\ (T /\ T) /\ (T /\ T)
Proof
  (CONJ_TAC >| [ALL_TAC, CONJ_TAC]) >> (CONJ_TAC >> (cheat >> TRY ALL_TAC))
QED

Theorem unwound_each:
  T /\ T
Proof
  (CONJ_TAC >> (FAIL_TAC "no" >> TRY ALL_TAC)) ORELSE (CONJ_TAC >> (FAIL_TAC "no" >> TRY ALL_TAC))
QED

val _ = export_theory();
SML

cat > "$project/src/LScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "L";

Theorem open_select:
  T /\ T
Proof
  conj_tac >- ALL_TAC >- simp[]
QED

val _ = export_theory();
SML

cat > "$project/src/NScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "N";

Theorem no_match:
  T /\ T
Proof
  conj_tac >~ [`F`] >> simp[]
QED

val _ = export_theory();
SML

cat > "$project/src/StScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "St";

val stored = store_thm("stored_cheat", ``T``, cheat);

val _ = export_theory();
SML

cat > "$project/src/FinScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Fin";

Theorem unfinished:
  T
Proof
  ALL_TAC
QED

val _ = export_theory();
SML

cat > "$project/src/OScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "O";

Theorem bad_arg:
  T
Proof
  metis_tac [SPEC ``1`` TRUTH]
QED

val _ = export_theory();
SML

cat > "$project/src/RScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "R";

Theorem nested_arg:
  T /\ T
Proof
  conj_tac >- simp[] >- metis_tac [SPEC ``1`` TRUTH]
QED

val _ = export_theory();
SML

cat > "$project/src/MScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "M";

Theorem first_hole:
  T /\ T
Proof
  conj_tac >- cheat >- simp[]
QED

Theorem second_hole:
  T /\ T
Proof
  conj_tac >- simp[] >- cheat
QED

Theorem plain:
  T
Proof
  simp[]
QED

val _ = export_theory();
SML

cat > "$project/src/IScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "I";

val cheat = FAIL_TAC "rebound cheat";

Theorem rebound_step:
  T
Proof
  cheat
QED

Theorem rebound:
  T
Proof
  SUBGOAL_THEN ``T`` (fn th => cheat)
  >- simp[]
QED

val _ = export_theory();
SML

cat > "$project/src/KScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "K";

val _ = OS.Process.system ("chmod a-w " ^ #points_dir (valOf (!HolbuildProbePoints.config_ref)));

Theorem lost_save:
  T /\ T
Proof
  TRY (conj_tac >> cheat)
QED

val _ = export_theory();
SML

cat > "$project/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "B";

val counter = ref 0;

Theorem ref_then_fail[simp]:
  T
Proof
  (fn g => (counter := 1; NO_TAC g))
QED

val _ = export_theory();
SML

cat > "$project/src/CScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "C";

val seed = ref (valOf (OS.Process.getEnv "PROBE_SEED"));

Theorem seeded:
  T
Proof
  cheat
QED

val _ = export_theory();
SML

cat > "$project/src/DScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "D";

Theorem timed_out:
  T
Proof
  TRY (fn g => let fun loop (n : int) = loop (n + 1) in loop 0 end)
  >> simp[]
QED

val _ = export_theory();
SML

cat > "$project/src/FScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "F";

Theorem choice_fails:
  T /\ T
Proof
  (conj_tac >> NO_TAC) ORELSE (conj_tac >> NO_TAC)
QED

val _ = export_theory();
SML

cat > "$project/src/EScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "E";

Theorem timed_changed:
  T /\ T
Proof
  TRY (conj_tac >> (fn g => let fun loop (n : int) = loop (n + 1) in loop 0 end))
  >> simp[]
QED

val _ = export_theory();
SML

build() {
  local log=$1
  shift
  (cd "$project" && "$HOLBUILD_BIN" build "$@") >"$log" 2>&1
}

handles() { grep -aP '^holbuild probe-point\t' "$1" || true; }
handle_of() { handles "$1" | grep -aP "\tdecl=$2\t"; }
# The one failing point of a proof that fails once.
failed_of() { [[ $(handle_of "$1" "$2" | grep -acP "\tkind=failed\t") == 1 ]] && handle_of "$1" "$2" | grep -aP "\tkind=failed\t"; }
field() { tr '\t' '\n' <<<"$1" | sed -n "s/^$2=//p"; }
generation_file() { echo "$store/$(field "$1" family)/$(field "$1" point).$(field "$1" gen).gen"; }
own_state() { sed -n '1s/^state //p' "$(generation_file "$1")"; }

# Prints EXPR of the ML state the handle's generation holds, loaded as a
# hierarchy from the store.
state_value() {
  local file chain script=$tmpdir/state-value.sml
  file=$(generation_file "$1")
  chain=$(grep '^state ' "$file" | cut -d' ' -f2 | tac | while read -r sha; do
    printf '"%s", ' "$(dirname "$file")/$sha"
  done)
  echo "PolyML.SaveState.loadHierarchy [${chain%, }]; print ($2);" > "$script"
  (cd "$project" && "$HOLBUILD_BIN" run "$script") 2>&1 | tail -n 1
}

# Unmarked: no handle, no state.
build "$tmpdir/unmarked.log" ATheory
require_no_grep 'probe-point' "$tmpdir/unmarked.log"
[[ -z $(find "$store" -name '*.gen' 2>/dev/null) ]] || { echo "unmarked build kept a point state" >&2; exit 1; }

# Marked: every hole has a handle.
lease1=35110615-6c9c-4627-826a-8ff6cf8e833a
lease2=49ef4dc3-3abc-4beb-8e6a-95d61e631e1c
HOLBUILD_PROBE_LEASE=$lease1 build "$tmpdir/marked.log" --force --probes-may-follow ATheory
marked=$tmpdir/marked.log

step=$(handle_of "$marked" step_hole)
[[ $(field "$step" kind) == hole && $(field "$step" state) == saved && -z $(field "$step" note) ]]
[[ $(field "$step" goals) == 1 && $(field "$step" visit) == 1 ]]
[[ -n $(own_state "$step") ]]

# A hole inside a tactic the plan does not split has a handle and no state.
unsplit=$(handle_of "$marked" unsplit_hole)
[[ $(field "$unsplit" kind) == hole && $(field "$unsplit" state) == none && $(field "$unsplit" note) == nested ]]
[[ ! -e $(generation_file "$unsplit") ]]

# Two holes on alternate branches of one tactic each name their own cheat.
[[ $(handle_of "$marked" alternates | wc -l) == 2 ]]
[[ $(handle_of "$marked" alternates | while read -r line; do field "$line" span; done | sort -u | wc -l) == 2 ]]

# A position applied twice has a handle per visit.
[[ $(handle_of "$marked" revisited | while read -r line; do field "$line" visit; done | tr '\n' ' ') == "1 2 " ]]
[[ $(handle_of "$marked" revisited | while read -r line; do field "$line" point; done | sort -u | wc -l) == 2 ]]

# A hole in a list tactic, which the plan builds its own text for, is reached
# on every goal; one in a proof inside local, whose tactics are built in its
# scope, is left as it is and the proof still checks.
[[ $(handle_of "$marked" listed_holes | wc -l) == 2 ]]
[[ $(handle_of "$marked" listed_holes | while read -r line; do field "$line" note; done | sort -u) == nested ]]
[[ $(handle_of "$marked" listed_holes | while read -r line; do field "$line" goals; done | sort -u) == 1 ]]
[[ -z $(handle_of "$marked" in_local) ]]
[[ -z $(handle_of "$marked" in_local_bare) ]]

# A hole is reported for the goals its step applies to, not the tail goals
# beside them, and once per visit of the step.
[[ $(field "$(handle_of "$marked" tail_hole)" goals) == 1 ]]
all_goals=$(handle_of "$marked" all_goals_hole)
[[ $(field "$all_goals" goals) == 2 && $(field "$all_goals" state) == saved ]]
[[ $(handle_of "$marked" all_goals_hole | wc -l) == 1 ]]

# An `open` inside a string is no structure opened: the hole there still has
# its handle.
[[ $(field "$(handle_of "$marked" string_open)" kind) == hole ]]

[[ $(field "$(handle_of "$marked" string_gap)" kind) == hole ]]
[[ $(field "$(handle_of "$marked" op_cheat)" kind) == hole ]]
[[ $(handle_of "$marked" built_hole | wc -l) == 1 ]]
[[ $(field "$(handle_of "$marked" built_hole)" path) == step:1 ]]

# A failure that a TRY recovers is no failing step of the proof.
[[ -z $(handle_of "$marked" recovered) ]]

# A step of a combinator that recovers is no point either.
[[ -z $(handle_of "$marked" recovered_select) ]]

# The log ends with a block holding the handles, for a log cut to keep.
block() { awk '/^holbuild probe-points:$/ {b = 1; next} /^holbuild probe-points-end$/ {b = 0} b' "$1"; }
log=$project/.holbuild/logs/current/probe-points/ATheory/build.log
[[ $(tail -n 1 "$log") == "holbuild probe-points-end" ]]
[[ $(block "$log") == "$(handles "$marked")" ]]

# A step hole in a proof with attributes has a state.
attributed=$(handle_of "$marked" attributed)
[[ $(field "$attributed" state) == saved && -n $(own_state "$attributed") ]]
[[ $(field "$(handle_of "$marked" commented_hole)" state) == saved ]]

# The same source in the same run state is one generation of the point and
# adds no stored state.
gens() { find "$store" -name '*.gen' | wc -l; }
before=$(gens)
HOLBUILD_PROBE_LEASE=$lease2 build "$tmpdir/marked2.log" --force --probes-may-follow ATheory
step2=$(handle_of "$tmpdir/marked2.log" step_hole)
[[ $(field "$step" lease) == "$lease1" && $(field "$step2" lease) == "$lease2" ]]
[[ $(field "$step" point) == "$(field "$step2" point)" && $(field "$step" gen) == "$(field "$step2" gen)" ]]
[[ $(gens) == "$before" ]]
[[ $(state_value "$step" 'Theory.current_theory ()') == A ]]

# A different run state of an unchanged source is a second generation of the
# point, and each generation loads its own state.
PROBE_SEED=one build "$tmpdir/c1.log" --probes-may-follow CTheory
PROBE_SEED=one build "$tmpdir/c2.log" --force --probes-may-follow CTheory
PROBE_SEED=two build "$tmpdir/c3.log" --force --probes-may-follow CTheory
seeded() { handle_of "$tmpdir/c$1.log" seeded; }
[[ $(field "$(seeded 1)" point) == "$(field "$(seeded 2)" point)" && $(field "$(seeded 1)" point) == "$(field "$(seeded 3)" point)" ]]
[[ $(field "$(seeded 1)" gen) == "$(field "$(seeded 2)" gen)" && $(field "$(seeded 1)" gen) != "$(field "$(seeded 3)" gen)" ]]
[[ $(find "$store" -name "$(field "$(seeded 1)" point).*.gen" | wc -l) == 2 ]]
[[ $(state_value "$(seeded 1)" '!seed') == one && $(state_value "$(seeded 3)" '!seed') == two ]]

# A state still loads after the build passed and the file was checked again
# in an edited copy.
cat >> "$project/src/AScript.sml" <<'SML'

Theorem extra:
  T
Proof
  simp[]
QED
SML
build "$tmpdir/edited.log" --force --probes-may-follow ATheory
edited=$(handle_of "$tmpdir/edited.log" step_hole)
[[ $(field "$edited" family) != "$(field "$step" family)" && -n $(own_state "$edited") ]]
[[ $(state_value "$step" 'Theory.current_theory ()') == A && $(state_value "$edited" 'Theory.current_theory ()') == A ]]

# A failing step has a state whatever its proof's attributes, and the state
# holds the ML effects of the steps before the failure.
build "$tmpdir/b.log" --probes-may-follow BTheory && { echo "expected a failure" >&2; exit 1; }
failed=$(handles "$tmpdir/b.log" | head -n 1)
[[ $(field "$failed" kind) == failed && $(field "$failed" state) == saved ]]
[[ $(state_value "$failed" 'Int.toString (!counter)') == 1 ]]

# A proof given to an ML call such as `store_thm` is no part of the proof plan:
# its hole reports nothing and the build passes.
build "$tmpdir/st.log" --probes-may-follow StTheory
[[ -z $(handles "$tmpdir/st.log") ]]

# A structural step that leaves its goals open is a failing step with a state.
build "$tmpdir/l.log" --probes-may-follow LTheory && { echo "expected a failure" >&2; exit 1; }
opened=$(failed_of "$tmpdir/l.log" open_select)
[[ $(field "$opened" kind) == failed && $(field "$opened" state) == saved && -n $(own_state "$opened") ]]
[[ $(field "$opened" note) == after-failure ]]

# A handle inside `each:` steps says how many goals each ran over, outermost
# first; the others say nothing.
[[ -z $(field "$step" each) ]]
build "$tmpdir/each.log" --probes-may-follow EachTheory && { echo "expected a failure" >&2; exit 1; }
holes=$(handle_of "$tmpdir/each.log" nested_each)
[[ $(wc -l <<<"$holes") == 6 ]]
[[ $(while read -r line; do field "$line" each; done <<<"$holes" | sort -u) == 3,2 ]]
unwound=$(failed_of "$tmpdir/each.log" unwound_each)
[[ $(field "$unwound" note) == outer-combinator && $(field "$unwound" each) == 2 ]]
continuation=$(handle_of "$tmpdir/each.log" unwound_each | grep -aP "\tkind=continuation\t")
[[ -z $(field "$continuation" each) ]]

# The counts are no part of a point's name.
python3 - "$(head -n 1 <<<"$holes")" <<'PY'
import hashlib, re, sys
f = dict(field.split("=", 1) for field in sys.argv[1].split("\t")[1:])
goal = re.sub(r"\\(.)", lambda m: {"n": "\n", "t": "\t", "r": "\r"}.get(m[1], m[1]), f["goal"])
sha = lambda text: hashlib.sha256(text.encode()).hexdigest()
name = [f["deps"], f["file"], f["kind"], f["decl"], f["decl_start"], f["path"], f["span"], f["visit"], f["goals"], sha(goal), f["runtime"]]
assert sha("\n".join(name)) == f["point"]
PY

# A selector that matches no goal, and a leaf whose tactic cannot be
# constructed, are failing steps too.
build "$tmpdir/n.log" --probes-may-follow NTheory && { echo "expected a failure" >&2; exit 1; }
unmatched=$(failed_of "$tmpdir/n.log" no_match)
[[ $(field "$unmatched" kind) == failed && $(field "$unmatched" state) == saved ]]
[[ $(field "$unmatched" path) == step:1 && -z $(field "$unmatched" note) ]]
build "$tmpdir/o.log" --probes-may-follow OTheory && { echo "expected a failure" >&2; exit 1; }
unbuilt=$(failed_of "$tmpdir/o.log" bad_arg)
[[ $(field "$unbuilt" kind) == failed && $(field "$unbuilt" note) == construction && $(field "$unbuilt" state) == saved ]]

PYTHONPATH="$HOLBUILD_ROOT/python" python3 - "$project" "$(field "$unmatched" attempt)" "$(field "$unbuilt" attempt)" <<'PY'
import sys
from pathlib import Path

from holbuild_checkout import ProofExecutionOutcome, ProofRun, deducted_proof_time_us

project = Path(sys.argv[1])
logs = project / ".holbuild/logs/current/probe-points"
for theory, run_id, fragment in zip("NO", sys.argv[2:], (b"[`F`]", b"metis_tac [SPEC ``1`` TRUTH]"), strict=True):
    run = ProofRun.from_log((logs / f"{theory}Theory/build.log").read_text(), run_id=run_id)
    assert run is not None
    failed, = (step for step in run.executions if step.outcome is ProofExecutionOutcome.REPORTED_FAILURE)
    source = (project / "src" / f"{theory}Script.sml").read_bytes()
    assert source[failed.start_byte:failed.end_byte] == fragment
    assert deducted_proof_time_us(run.executions, failed.start_byte) == failed.ended_us - failed.began_us
PY

# A proof that ends with goals open is a failing point too, after its last step.
build "$tmpdir/fin.log" --probes-may-follow FinTheory && { echo "expected a failure" >&2; exit 1; }
unfinished=$(failed_of "$tmpdir/fin.log" unfinished)
[[ $(field "$unfinished" kind) == failed && $(field "$unfinished" note) == after-failure && $(field "$unfinished" state) == saved ]]
[[ $(field "$unfinished" path) == step:0 && -n $(field "$unfinished" span) ]]

# A leaf nested in a selector that cannot be constructed names its own position.
build "$tmpdir/r.log" --probes-may-follow RTheory && { echo "expected a failure" >&2; exit 1; }
nested=$(failed_of "$tmpdir/r.log" nested_arg)
[[ $(field "$nested" kind) == failed && $(field "$nested" note) == construction ]]
[[ $(field "$nested" path) == step:2/select/step:0 && $(field "$nested" state) == saved ]]

# Both point states load even when the context checkpoint is skipped.
(cd "$project" && HOLBUILD_CHECKPOINT_EVERY_CONTEXT=0 HOLBUILD_ECHO_CHILD_LOGS=1 \
  "$HOLBUILD_BIN" --json build --probes-may-follow MTheory) >"$tmpdir/m.log" 2>&1
python3 - "$tmpdir/m.log" > "$tmpdir/m.handles" <<'PYTHON'
import json
import sys

with open(sys.argv[1]) as stream:
    for event in map(json.loads, stream):
        if event["event"] == "message":
            print(event["message"])
PYTHON
[[ $(handles "$tmpdir/m.handles" | wc -l) == 2 ]]
for name in first_hole second_hole; do
  [[ $(state_value "$(handle_of "$tmpdir/m.handles" "$name")" 'Theory.current_theory ()') == M ]]
done

# A timeout inside TRY saves at the outer combinator, and the handle says so.
build "$tmpdir/d.log" --probes-may-follow --tactic-timeout 0.5 DTheory && { echo "expected a failure" >&2; exit 1; }
timed=$(handle_of "$tmpdir/d.log" timed_out | head -n 1)
[[ $(field "$timed" state) == none && -z $(field "$timed" gen) && $(field "$timed" note) == outer-combinator ]]

# The handle keeps the point of the failed step; the state holds the outer
# combinator's goal, from which a replay starts.
build "$tmpdir/e.log" --probes-may-follow --tactic-timeout 0.5 ETheory && { echo "expected a failure" >&2; exit 1; }
changed=$(handle_of "$tmpdir/e.log" timed_changed | head -n 1)
[[ $(field "$changed" note) == outer-combinator && $(field "$changed" goals) == 2 ]]
changed_outer=$(handle_of "$tmpdir/e.log" timed_changed | tail -n 1)
[[ $(field "$changed_outer" kind) == continuation && $(field "$changed_outer" state) == saved ]]
[[ $(state_value "$changed_outer" 'Int.toString (length (#goals (valOf (HolbuildProbePoints.saved_point ()))))') == 1 ]]
[[ $(state_value "$changed_outer" 'String.substring (#application (valOf (HolbuildProbePoints.saved_point ())), 0, 3)') == try ]]

# When every alternative of an ORELSE fails, the handle is the last
# alternative's failing step and the state is where the choice started.
build "$tmpdir/f.log" --probes-may-follow FTheory && { echo "expected a failure" >&2; exit 1; }
chosen=$(handle_of "$tmpdir/f.log" choice_fails | head -n 1)
[[ $(field "$chosen" note) == outer-combinator && $(field "$chosen" goals) == 2 ]]
chosen_outer=$(handle_of "$tmpdir/f.log" choice_fails | tail -n 1)
[[ $(field "$chosen_outer" kind) == continuation && $(field "$chosen_outer" state) == saved ]]
[[ $(state_value "$chosen_outer" 'Int.toString (length (#goals (valOf (HolbuildProbePoints.saved_point ()))))') == 1 ]]
[[ $(state_value "$chosen_outer" 'Bool.toString (String.isSubstring "conj_tac" (#application (valOf (HolbuildProbePoints.saved_point ()))))') == true ]]

# A cheat the script rebinds outside the proof keeps the meaning it has there.
build "$tmpdir/i.log" --probes-may-follow ITheory && { echo "expected the rebound cheat to fail the build" >&2; exit 1; }
grep -q 'rebound cheat' "$tmpdir/i.log"

# A hole whose rebound cheat then fails is a point, and the failure of its own
# step another, each with its own state.
rebound_points=$(handle_of "$tmpdir/i.log" rebound_step)
[[ $(wc -l <<<"$rebound_points") == 2 ]]
rebound_hole=$(grep -aP '\tkind=hole\t' <<<"$rebound_points")
rebound_failed=$(grep -aP '\tkind=failed\t' <<<"$rebound_points")
[[ $(field "$rebound_hole" point) != $(field "$rebound_failed" point) ]]
[[ -n $(own_state "$rebound_hole") && -n $(own_state "$rebound_failed") ]]
[[ $(own_state "$rebound_hole") != $(own_state "$rebound_failed") ]]

# A state that cannot be saved ends the build, even inside TRY.
build "$tmpdir/k.log" --probes-may-follow KTheory && { echo "expected a lost save to fail the build" >&2; exit 1; }
chmod -R u+w "$project/.holbuild"
grep -q 'could not record a probe point' "$tmpdir/k.log"

# A marked build that could report no point is refused.
for flag in --no-checkpoint-saves --skip-proof-steps; do
  build "$tmpdir/refused.log" --probes-may-follow "$flag" ATheory && { echo "expected $flag to be refused" >&2; exit 1; }
  grep -q -- '--probes-may-follow' "$tmpdir/refused.log"
done

# Only the build that submits a batch knows it was marked.
build "$tmpdir/refused.log" --remote-exec http://127.0.0.1:1 --attach 0123 --probes-may-follow ATheory && { echo "expected --attach to be refused" >&2; exit 1; }
grep -q -- '--probes-may-follow marks the batch it submits' "$tmpdir/refused.log"
build "$tmpdir/refused.log" --remote-exec http://127.0.0.1:1 --detach --probes-may-follow ATheory && { echo "expected --detach to be refused" >&2; exit 1; }
grep -q -- '--probes-may-follow prints the handles' "$tmpdir/refused.log"

# An impure target and one outside the proof scope are refused, not marked.
cat >> "$project/holproject.toml" <<'TOML'

[actions.GTheory]
impure = true
TOML
cat > "$project/src/GScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "G";
Theorem impure_thm:
  T
Proof
  simp[]
QED
val _ = export_theory();
SML
build "$tmpdir/impure.log" --probes-may-follow GTheory && { echo "expected an impure target to be refused" >&2; exit 1; }
grep -q 'cannot mark the impure action GTheory' "$tmpdir/impure.log"

dep=$tmpdir/dep
write_simple_project "$dep" probe-dep
cat > "$dep/src/HScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "H";
Theorem dep_thm:
  T
Proof
  cheat
QED
val _ = export_theory();
SML
dep_rev=$(init_git_repo "$dep")
cat >> "$project/holproject.toml" <<TOML

[dependencies.probe-dep]
git = "$dep"
rev = "$dep_rev"
TOML
build "$tmpdir/scope.log" --probes-may-follow HTheory && { echo "expected a target outside the proof scope to be refused" >&2; exit 1; }
grep -q 'cannot mark HTheory, outside the proof scope' "$tmpdir/scope.log"

# A log cut through its handle block (a worker caps a log over 64 MiB) has no
# complete block, so a client fails the build instead of printing a gap.
cat > "$tmpdir/block.sml" <<'SML'
val root = valOf (OS.Process.getEnv "HOLBUILD_ROOT");
val _ = OS.FileSys.chDir root;
use "sml/holbuild-script.sml";
structure B = HolbuildBuildExecBase;
val whole = "log\nholbuild probe-points:\nholbuild probe-point\tdecl=a\nholbuild probe-points-end";
val cut = "log\nholbuild probe-points:\nholbuild probe-point\tdecl=a\n\n... [holbuild: truncated 9 bytes of 99-byte build log] ...\nholbuild probe-points-end";
val _ = if B.probe_handle_block whole = SOME ["holbuild probe-point\tdecl=a"] then () else raise Fail "whole block";
val _ = if B.probe_handle_block cut = NONE then () else raise Fail "cut block accepted";
val _ = print "probe block tests passed\n";
SML
"${HOLBUILD_POLY:-poly}" --error-exit --gcthreads=1 < "$tmpdir/block.sml" > "$tmpdir/block.log" 2>&1 || { tail -50 "$tmpdir/block.log" >&2; exit 1; }
require_grep 'probe block tests passed' "$tmpdir/block.log"
