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
write_simple_project "$project" termination-diagnostics
cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";

Definition test_def:
  test n = if n = 0 then 0 else test (n - 1)
Termination
  qexists_tac `measure I` >>
  FAIL_TAC "expected termination failure"
End

val _ = export_theory();
SML

failure_log=$tmpdir/failure.log
if (cd "$project" && "$HOLBUILD_BIN" build ATheory) > "$failure_log" 2>&1; then
  echo "expected termination proof failure" >&2
  exit 1
fi

require_grep "termination: test_def (line " "$failure_log"
require_grep "proof: line " "$failure_log"
require_grep 'fragment: FAIL_TAC "expected termination failure"' "$failure_log"
require_grep "source: .*AScript.sml:8:3-42" "$failure_log"
require_grep "termination condition goal:" "$failure_log"
require_grep "WF" "$failure_log"
require_grep "expected termination failure" "$failure_log"
require_grep "plan position:" "$failure_log"
require_grep "failed tactic top input goal:" "$failure_log"
require_grep "instrumented log:" "$failure_log"

skip_steps_log=$tmpdir/skip-proof-steps.log
if (cd "$project" && "$HOLBUILD_BIN" build --force --skip-proof-steps ATheory) > "$skip_steps_log" 2>&1; then
  echo "expected uninstrumented termination proof failure" >&2
  exit 1
fi
require_grep "expected termination failure" "$skip_steps_log"
if grep -q "plan position:" "$skip_steps_log"; then
  echo "--skip-proof-steps instrumented termination tactic" >&2
  exit 1
fi

success_project=$tmpdir/success-project
write_simple_project "$success_project" termination-success
cat > "$success_project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";

Definition simple_def:
  simple = 1
End

Theorem ordinary_thm:
  T
Proof
  ACCEPT_TAC TRUTH
QED

Definition ignored_def:
  ignored n = n
Termination
  FAIL_TAC "ignored termination tactic ran"
End

Definition test_def:
  test n = if n = 0 then 0 else test (n - 1)
Termination
  WF_REL_TAC `measure I` >> simp[]
End

val _ = export_theory();
SML

plan_log=$tmpdir/termination-plan.log
(cd "$success_project" && "$HOLBUILD_BIN" execution-plan ATheory:test_def) > "$plan_log" 2>&1
require_grep "holbuild proof-ir plan termination ATheory:test_def source=src/AScript.sml (" "$plan_log"
require_grep "WF_REL_TAC" "$plan_log"
ignored_plan_log=$tmpdir/ignored-termination-plan.log
(cd "$success_project" && "$HOLBUILD_BIN" execution-plan ATheory:ignored_def) > "$ignored_plan_log" 2>&1
require_grep "holbuild proof-ir plan termination ATheory:ignored_def source=src/AScript.sml (" "$ignored_plan_log"
require_grep "ignored termination tactic ran" "$ignored_plan_log"

# A theorem must not hide a same-name termination proof from explicit selectors.
selector_project=$tmpdir/selector-project
write_simple_project "$selector_project" termination-success
cat > "$selector_project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
Definition shared_def:
  shared n = if n = 0 then 0 else shared (n - 1)
Termination
  WF_REL_TAC `measure I` >> simp[]
End
Theorem shared_def:
  T
Proof
  ACCEPT_TAC TRUTH
QED
val _ = export_theory();
SML
for selector in ATheory:shared_def ATheory:theorem:shared_def; do
  (cd "$selector_project" && "$HOLBUILD_BIN" execution-plan "$selector") > "$tmpdir/theorem-plan.log" 2>&1
  require_grep "holbuild proof-ir plan ATheory:shared_def source=" "$tmpdir/theorem-plan.log"
  require_grep "ACCEPT_TAC TRUTH" "$tmpdir/theorem-plan.log"
done
(cd "$selector_project" && "$HOLBUILD_BIN" execution-plan ATheory:termination:shared_def) > "$tmpdir/explicit-termination-plan.log" 2>&1
require_grep "holbuild proof-ir plan termination ATheory:shared_def source=" "$tmpdir/explicit-termination-plan.log"
require_grep "WF_REL_TAC" "$tmpdir/explicit-termination-plan.log"

for selector in '' ATheory ':shared_def' 'ATheory:' 'ATheory::shared_def' \
    ':theorem:shared_def' 'ATheory:termination:' 'ATheory:definition:shared_def' \
    'ATheory:theorem:shared_def:extra'; do
  if (cd "$selector_project" && "$HOLBUILD_BIN" execution-plan "$selector") > "$tmpdir/invalid-selector.log" 2>&1; then
    echo "invalid selector '$selector' unexpectedly succeeded" >&2
    exit 1
  fi
  require_grep "invalid execution-plan selector:" "$tmpdir/invalid-selector.log"
  require_grep "expected THEORY:NAME, THEORY:theorem:NAME or THEORY:termination:NAME" "$tmpdir/invalid-selector.log"
done

success_log=$tmpdir/success.log
(cd "$success_project" && "$HOLBUILD_BIN" build --trace-steps ATheory) > "$success_log" 2>&1
require_grep "ATheory built" "$success_log"
trace_child_log="$success_project/.holbuild/logs/current/termination-success/ATheory/build.log"
require_grep "holbuild proof-ir plan theorem=ordinary_thm steps=" "$trace_child_log"
require_grep "holbuild proof-ir before theorem=ordinary_thm" "$trace_child_log"
require_grep "holbuild proof-ir after theorem=ordinary_thm" "$trace_child_log"
require_grep "holbuild proof-ir plan theorem=test_def steps=" "$trace_child_log"
require_grep "holbuild proof-ir before theorem=test_def" "$trace_child_log"
require_grep "holbuild proof-ir after theorem=test_def" "$trace_child_log"
if grep -q "theorem=ignored_def" "$trace_child_log"; then
  echo "HOL invoked an ignored trivial termination tactic" >&2
  exit 1
fi
require_file "$success_project/.holbuild/obj/src/AScript.uo"
require_file "$success_project/.holbuild/obj/src/ATheory.uo"
require_file "$success_project/.holbuild/obj/src/ATheory.dat"
if find "$success_project/.holbuild/checkpoints" -path '*.decls/*/proof_ir_v3*/*/simple_def_context.save' -print -quit | grep -q .; then
  echo "unexpected definition-context checkpoint for non-termination definition" >&2
  exit 1
fi
if ! find "$success_project/.holbuild/checkpoints" -path '*.decls/*/proof_ir_v3*/*/test_def_context.save' -print -quit | grep -q .; then
  echo "missing definition-context checkpoint for successful termination definition" >&2
  exit 1
fi

# Instrumenting a termination proof must not change the exported theory, or
# cache entries from instrumented and --skip-proof-steps builds disagree.
instrumented_dat=$tmpdir/instrumented-ATheory.dat
cp "$success_project/.holbuild/obj/src/ATheory.dat" "$instrumented_dat"
uninstrumented_log=$tmpdir/uninstrumented-success.log
(cd "$success_project" && "$HOLBUILD_BIN" build --force --no-cache --skip-proof-steps ATheory) > "$uninstrumented_log" 2>&1
require_grep "ATheory built" "$uninstrumented_log"
if ! cmp -s "$instrumented_dat" "$success_project/.holbuild/obj/src/ATheory.dat"; then
  echo "instrumented and --skip-proof-steps builds exported different ATheory.dat" >&2
  exit 1
fi

# A definition rejected before HOL runs its Termination tactic prints no goal;
# the previous definition's goal must not be reported for it.
early_project=$tmpdir/early-failure-project
write_simple_project "$early_project" termination-diagnostics
cat > "$early_project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";

Definition first_def:
  first n = if n = 0 then 0 else first (n - 1)
Termination
  WF_REL_TAC `measure I` >> simp[]
End

Definition second_def[holbuild_no_such_attribute]:
  second n = if n = 0 then 0 else second (n - 1)
Termination
  WF_REL_TAC `measure I` >> simp[]
End

val _ = export_theory();
SML

early_log=$tmpdir/early-failure.log
if (cd "$early_project" && "$HOLBUILD_BIN" build ATheory) > "$early_log" 2>&1; then
  echo "expected unknown definition attribute failure" >&2
  exit 1
fi
early_child_log="$early_project/.holbuild/logs/current/termination-diagnostics/ATheory/build.log"
require_grep "holbuild termination condition goal for first_def at " "$early_child_log"
require_grep "holbuild termination definition start for second_def at " "$early_child_log"
if grep -q "termination: first_def" "$early_log"; then
  echo "reported first_def's termination goal for second_def's failure" >&2
  exit 1
fi

# A successful termination must not mask a later ordinary SML failure.
late_project=$tmpdir/late-failure-project
write_simple_project "$late_project" termination-diagnostics
cat > "$late_project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";

Definition first_def:
  first n = if n = 0 then 0 else first (n - 1)
Termination
  WF_REL_TAC `measure I` >> simp[]
End

val _ = raise Fail "expected ordinary failure after termination";

val _ = export_theory();
SML

late_log=$tmpdir/late-failure.log
if (cd "$late_project" && "$HOLBUILD_BIN" build ATheory) > "$late_log" 2>&1; then
  echo "expected ordinary failure after successful termination" >&2
  exit 1
fi
late_child_log="$late_project/.holbuild/logs/current/termination-diagnostics/ATheory/build.log"
require_grep "Saved definition.*first_def" "$late_child_log"
require_grep "expected ordinary failure after termination" "$late_log"
if grep -q "termination: first_def\|termination condition goal:" "$late_log"; then
  echo "reported a completed termination proof for a later ordinary failure" >&2
  exit 1
fi
require_grep "holbuild termination definition end for first_def at " "$late_child_log"

timeout_project=$tmpdir/timeout-project
write_simple_project "$timeout_project" termination-diagnostics
cat > "$timeout_project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";

Definition timeout_def:
  timeout n = if n = 0 then 0 else timeout (n - 1)
Termination
  (fn g => (OS.Process.sleep (Time.fromSeconds 5); ALL_TAC g))
End

val _ = export_theory();
SML

timeout_log=$tmpdir/timeout.log
if (cd "$timeout_project" && "$HOLBUILD_BIN" build --tactic-timeout 1 ATheory) > "$timeout_log" 2>&1; then
  echo "expected termination proof timeout" >&2
  exit 1
fi
require_grep "tactic timed out after 1" "$timeout_log"
require_grep "termination: timeout_def (line " "$timeout_log"
require_grep "plan position:" "$timeout_log"

resume_project=$tmpdir/resume-project
write_simple_project "$resume_project" termination-diagnostics
cat > "$resume_project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib markerLib;
val _ = new_theory "A";

Definition first_def:
  first n = if n = 0 then 0 else first (n - 1)
Termination
  WF_REL_TAC `measure I` >> simp[]
End

val registrations = ref 0;
fun record_registration _ = registrations := !registrations + 1;
val _ = ThmAttribute.register_attribute
  ("resume_test", {localf = record_registration, storedf = record_registration});

val finish_second = CONJ_TAC >- TotalDefn.WF_TAC >> simp [];
fun check_second (equations, induction) =
  if !registrations = 1 andalso
     Term.aconv (Thm.concl equations) (Thm.concl (DB.fetch "-" "second_def")) andalso
     Term.aconv (Thm.concl induction) (Thm.concl (DB.fetch "-" "second_steps")) andalso
     Option.isSome (DefnBase.lookup_userdef ``second``) andalso
     Option.isSome (DefnBase.lookup_indn ``second``) andalso
     not (DB.Unknown = #loc (#2 (valOf (DB.lookup {Thy="-", Name="second_def"})))) andalso
     Term.aconv (boolSyntax.rhs (Thm.concl
       (computeLib.EVAL_CONV ``second 2``))) ``second 2``
  then () else raise Fail "incorrect definition registration";

Definition second_def[nocompute,induction=second_steps,resume_test]:
  second n = if n = 0 then ^(print "second preparation ran\n"; numSyntax.zero_tm) else second (n - 1)
Termination
  (fn g => (print "second termination prefix ran\n"; ALL_TAC g)) >>
  FAIL_TAC "expected second termination failure"
End

val _ = export_theory();
SML

resume_first_log=$tmpdir/resume-first.log
if (cd "$resume_project" && "$HOLBUILD_BIN" build ATheory) > "$resume_first_log" 2>&1; then
  echo "expected second termination proof failure" >&2
  exit 1
fi
require_grep "termination: second_def (line " "$resume_first_log"
require_grep "expected second termination failure" "$resume_first_log"
resume_child_log="$resume_project/.holbuild/logs/current/termination-diagnostics/ATheory/build.log"
require_grep "second termination prefix ran" "$resume_child_log"
require_grep "second preparation ran" "$resume_child_log"
require_file "$(find "$resume_project/.holbuild/checkpoints" -path '*.decls/*/proof_ir_v3*/*/first_def_context.save' -print -quit)"
staged=false
if grep -q 'val complete_definition' "$HOLDIR/src/num/termination/TotalDefn.sig"; then
  staged=true
  failed_heap=$(find "$resume_project/.holbuild/checkpoints" -name 'termination-second_def_failed_prefix.save' -print -quit)
  require_file "$failed_heap"
  rm "$failed_heap.meta"
elif [[ ${HOLBUILD_TEST_REQUIRE_STAGED_TERMINATION:-0} == 1 ]]; then
  echo "the HOL test toolchain does not support staged termination" >&2
  exit 1
fi
rm -rf "$resume_project/.holbuild/checkpoints/termination-diagnostics/src/AScript.sml.decls"

resume_missing_decl_log=$tmpdir/resume-missing-decl-dir.log
if (cd "$resume_project" && "$HOLBUILD_BIN" build ATheory) > "$resume_missing_decl_log" 2>&1; then
  echo "expected second termination proof failure after removing definition checkpoint dirs" >&2
  exit 1
fi
require_grep "from: deps-loaded checkpoint" "$resume_missing_decl_log"
require_grep "termination: second_def (line " "$resume_missing_decl_log"
if grep -q "No such file or directory" "$resume_missing_decl_log"; then
  echo "definition checkpoint save failed to recreate parent dirs" >&2
  exit 1
fi
require_file "$(find "$resume_project/.holbuild/checkpoints" -path '*.decls/*/proof_ir_v3*/*/first_def_context.save' -print -quit)"

resume_second_log=$tmpdir/resume-second.log
if (cd "$resume_project" && "$HOLBUILD_BIN" build ATheory) > "$resume_second_log" 2>&1; then
  echo "expected repeated second termination proof failure" >&2
  exit 1
fi
require_grep "termination: second_def (line " "$resume_second_log"
if ! $staged; then
  require_grep "from: definition-context checkpoint after first_def" "$resume_second_log"
  require_no_grep "from: failed-prefix checkpoint in second_def" "$resume_second_log"
  require_grep "second termination prefix ran" "$resume_child_log"
  exit 0
fi
require_grep "from: failed-prefix checkpoint in second_def" "$resume_second_log"
require_grep "termination condition goal:" "$resume_second_log"
require_no_grep "second termination prefix ran" "$resume_child_log"
require_no_grep "second preparation ran" "$resume_child_log"

resume_source=$resume_project/src/AScript.sml
sed -i 's/FAIL_TAC "expected second termination failure"/qexists_tac `measure I` >>\n  FAIL_TAC "expected advanced termination failure"/' "$resume_source"
repl_log=$tmpdir/resume-repl.log
if (cd "$resume_project" && "$HOLBUILD_BIN" build --repl-on-failure ATheory) > "$repl_log" 2>&1 <<'SML'
val _ = if boolSyntax.is_exists (snd (proofManagerLib.top_goal ())) then raise Fail "initial goal" else print "RESUMED_GOAL\n";
val _ = HOLFlags.set_bflag (Parse.show_types, not (HOLFlags.get_bflag Parse.show_types));
val _ = proofManagerLib.e finish_second;
val _ = (check_second (second_def, second_steps); print "REGISTERED_ONCE\n");
val _ = proofManagerLib.b ();
val _ = ((proofManagerLib.e finish_second; raise Fail "completed twice")
         handle Fail "termination definition is already complete" => print "SECOND_COMPLETION_REJECTED\n");
val _ = OS.Process.exit OS.Process.success;
SML
then
  echo "expected the build exit status to retain its failure" >&2
  exit 1
fi
require_grep "restoring proof-ir prefix with 1 successful leaf steps" "$repl_log"
require_grep "starting HOL repl from failed-prefix checkpoint" "$repl_log"
require_grep "expected advanced termination failure" "$repl_log"
require_grep "RESUMED_GOAL" "$repl_log"
require_grep "REGISTERED_ONCE" "$repl_log"
require_grep "SECOND_COMPLETION_REJECTED" "$repl_log"
require_no_grep "second termination prefix ran" "$resume_child_log"
require_no_grep "second preparation ran" "$resume_child_log"

cp "$resume_source" "$tmpdir/advanced.sml"
sed -i '/qexists_tac `measure I` >>/d' "$resume_source"
rewound_log=$tmpdir/rewound-repl.log
if (cd "$resume_project" && "$HOLBUILD_BIN" build --repl-on-failure ATheory) > "$rewound_log" 2>&1 <<'SML'
val _ = if boolSyntax.is_exists (snd (proofManagerLib.top_goal ())) then print "REWOUND_GOAL\n" else raise Fail "stale termination goal";
val _ = OS.Process.exit OS.Process.success;
SML
then
  echo "expected the rewound termination proof to fail" >&2
  exit 1
fi
require_grep "restoring proof-ir prefix with 2 successful leaf steps" "$rewound_log"
require_grep "REWOUND_GOAL" "$rewound_log"
require_no_grep "second termination prefix ran" "$resume_child_log"
cp "$tmpdir/advanced.sml" "$resume_source"

sed -i 's/FAIL_TAC "expected advanced termination failure"/finish_second/' "$resume_source"
sed -i '/^val _ = export_theory();$/d' "$resume_source"
cat >> "$resume_source" <<'SML'
val _ = check_second (second_def, second_steps);
val _ = export_theory();
SML
resumed_log=$tmpdir/resumed-success.log
(cd "$resume_project" && "$HOLBUILD_BIN" build ATheory) > "$resumed_log" 2>&1
require_grep "restoring proof-ir prefix with 2 successful leaf steps" "$resumed_log"
require_no_grep "second termination prefix ran" "$resume_child_log"
require_no_grep "second preparation ran" "$resume_child_log"
require_no_file "$(find "$resume_project/.holbuild/checkpoints" -name 'second_def_context.save' -print -quit)"

resumed_dat=$tmpdir/resumed-ATheory.dat
cp "$resume_project/.holbuild/obj/src/ATheory.dat" "$resumed_dat"
for mode in stepped native; do
  flags=()
  if [[ $mode == native ]]; then
    flags+=(--skip-proof-steps)
  fi
  (cd "$resume_project" && "$HOLBUILD_BIN" build --force=full --no-cache "${flags[@]}" ATheory) > "$tmpdir/$mode.log" 2>&1
  require_grep "ATheory built" "$tmpdir/$mode.log"
  cmp "$resumed_dat" "$resume_project/.holbuild/obj/src/ATheory.dat"
done

machine_termination_run() (
  cd "$resume_project"
  PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}" python3 - "$HOLBUILD_BIN" "$tmpdir" "$1" <<'PY'
import json
import subprocess
import sys
from pathlib import Path

from machine_plan import load_plan

binary, temp, expected = sys.argv[1:]
code = int(expected)
plan = load_plan(subprocess.check_output([binary, "plan", "--json", "ATheory"], timeout=60))
descriptor = Path(temp) / "termination.descriptor"
descriptor.write_text(next(node["descriptor"] for node in plan["nodes"] if node["target"]))
result = subprocess.run([
    binary, "run-theory", "--descriptor", str(descriptor), "--event-fd", "1", "--force=theory",
], stdout=subprocess.PIPE, text=True, timeout=60)
events = [json.loads(line) for line in result.stdout.splitlines()]
assert result.returncode == code, events
verdict, = [event for event in events if event["type"] == "verdict"]
assert verdict["ok"] == (code == 0), events
if code:
    assert verdict["failure"] == "proof", events
    print(verdict["detail"])
else:
    assert events[-1]["type"] == "outputs", events
PY
)

cp "$tmpdir/advanced.sml" "$resume_source"
suspended_log=$tmpdir/suspended-termination.log
machine_termination_run 1 > "$suspended_log" 2>&1 || { cat "$suspended_log" >&2; exit 1; }
require_grep "expected advanced termination failure" "$suspended_log"
sed -i 's/FAIL_TAC "expected advanced termination failure"/suspend "termination_tc"/; /^val _ = export_theory();$/d' "$resume_source"
cat >> "$resume_source" <<'SML'
Resume second_def[termination_tc]:
  markerLib.RESUME_TAC >> finish_second
QED

Finalise second_def

val _ = check_second (second_def, second_steps);
val _ = export_theory();
SML
machine_termination_run 0 > "$suspended_log" 2>&1 || { cat "$suspended_log" >&2; exit 1; }
require_grep "from: failed-prefix checkpoint in second_def" "$suspended_log"
require_grep "discarding failed-prefix checkpoint after failed resume" "$suspended_log"

fallback_project=$tmpdir/fallback-project
write_simple_project "$fallback_project" termination-diagnostics
fallback_source=$fallback_project/src/AScript.sml
cat > "$fallback_source" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
val original_ind_suffix = !Defn.ind_suffix;

Theorem before_termination:
  T
Proof
  ALL_TAC >> FAIL_TAC "expected theorem failure"
QED

Definition fallback_def[nocompute]:
  fallback n = if n = 0 then 0 else fallback (n - 1)
Termination
  (fn g => (Defn.ind_suffix := "_ineligible_ind"; ALL_TAC g)) >>
  (fn g => (Defn.ind_suffix := original_ind_suffix; ALL_TAC g)) >>
  FAIL_TAC "expected termination failure after the theorem resume"
End
SML
fallback_log=$tmpdir/fallback-repl.log
if (cd "$fallback_project" && "$HOLBUILD_BIN" build ATheory) > "$fallback_log" 2>&1; then
  echo "expected an earlier theorem checkpoint" >&2
  exit 1
fi
require_grep "expected theorem failure" "$fallback_log"
sed -i 's/FAIL_TAC "expected theorem failure"/ACCEPT_TAC TRUTH/' "$fallback_source"
if (cd "$fallback_project" && "$HOLBUILD_BIN" build --repl-on-failure ATheory) > "$fallback_log" 2>&1 <<'SML'
val _ = OS.Process.exit OS.Process.success;
SML
then
  echo "expected a termination failure after completing the theorem" >&2
  exit 1
fi
require_grep "from: failed-prefix checkpoint in before_termination" "$fallback_log"
require_grep "expected termination failure after the theorem resume" "$fallback_log"
require_grep "checkpoint: .*deps_loaded.save" "$fallback_log"
require_grep "loaded checkpoint has no active proof state" "$fallback_log"

sed -i 's/fallback_def\[nocompute\]/fallback_def[holbuild_no_such_attribute]/' "$fallback_source"
if (cd "$fallback_project" && "$HOLBUILD_BIN" build --repl-on-failure ATheory) > "$fallback_log" 2>&1 <<'SML'
val _ = OS.Process.exit OS.Process.success;
SML
then
  echo "expected a definition preparation failure after completing the theorem" >&2
  exit 1
fi
require_grep "from: failed-prefix checkpoint in before_termination" "$fallback_log"
require_grep "holbuild_no_such_attribute" "$fallback_log"
require_grep "checkpoint: .*deps_loaded.save" "$fallback_log"
require_grep "loaded checkpoint has no active proof state" "$fallback_log"

scope_project=$tmpdir/scope-project
write_simple_project "$scope_project" termination-diagnostics
scope_source=$scope_project/src/AScript.sml
cat > "$scope_source" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
val _ = HOLFlags.set_bflag (Parse.show_types, false);
val _ = Theory.register_hook ("termination_test_scope", fn
    TheoryDelta.NewConstant {Name = "scoped", ...} =>
      (print "scoped definition prepared\n";
       HOLFlags.set_bflag (Parse.show_types, true))
  | _ => ());

Definition scoped_def[nocompute]:
  scoped n = if n = 0 then 0 else scoped (n - 1)
Termination
  (fn g => if HOLFlags.get_bflag Parse.show_types then ALL_TAC g
           else raise Fail "expected scoped preparation trace") >>
  FAIL_TAC "expected scoped termination failure"
End

val _ = if HOLFlags.get_bflag Parse.show_types then
          raise Fail "scoped preparation trace leaked past End"
        else ();
val _ = export_theory();
SML
scope_log=$tmpdir/scope.log
if (cd "$scope_project" && "$HOLBUILD_BIN" build ATheory) > "$scope_log" 2>&1; then
  echo "expected a scoped termination failure" >&2
  exit 1
fi
require_grep "expected scoped termination failure" "$scope_log"

sed -i 's/FAIL_TAC "expected scoped termination failure"/(WF_REL_TAC `measure I` >> simp [])/' "$scope_source"
(cd "$scope_project" && "$HOLBUILD_BIN" build ATheory) > "$scope_log" 2>&1 || { cat "$scope_log" >&2; exit 1; }
require_no_grep "from: failed-prefix checkpoint in scoped_def" "$scope_log"
require_grep "scoped definition prepared" "$scope_project/.holbuild/logs/current/termination-diagnostics/ATheory/build.log"
