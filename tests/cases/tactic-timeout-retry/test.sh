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

write_manifest() {
  local project=$1
  write_simple_project "$project" retry
  cat >> "$project/holproject.toml" <<'TOML'
tactic_timeout = 1.0
TOML
}

# A step that times out runs once more with half the budget (0.5s here).
# The first call stalls. retry_sleep sets the duration of the second.
write_project() {
  local project=$1 retry_sleep=$2
  write_manifest "$project"
  cat > "$project/src/AScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";

val calls = ref 0;
fun warmup_tac g = (OS.Process.sleep (Time.fromMilliseconds 50); ALL_TAC g);
fun stall_tac g =
  (calls := !calls + 1;
   OS.Process.sleep (Time.fromReal (if !calls = 1 then 3.0 else $retry_sleep));
   ALL_TAC g);

Theorem t:
  T /\\ T
Proof
  warmup_tac >> CONJ_TAC >- (stall_tac >> simp[]) >> simp[]
QED

Theorem u:
  T
Proof
  simp[]
QED

Theorem selected:
  T
Proof
  ALL_TAC >~ [\`T\`] >> simp[]
QED

Theorem selected_then:
  T
Proof
  ALL_TAC >>~- ( [\`T\`], simp[] )
QED

Theorem rollback:
  T
Proof
  (TRY (warmup_tac >> NO_TAC) >> warmup_tac >> NO_TAC) ORELSE
  (TRY (warmup_tac >> NO_TAC) >> simp[])
QED

val _ = export_theory();
SML
}

# (a) A step that stalled once passes on its retry; the proof goes on, and the
# theory's build log records the retry.
write_project "$tmpdir/stalled" 0.0
(cd "$tmpdir/stalled" && "$HOLBUILD_BIN" build --probes-may-follow ATheory) > "$tmpdir/stalled.log" 2>&1 ||
  { cat "$tmpdir/stalled.log" >&2; exit 1; }
require_grep "ATheory built" "$tmpdir/stalled.log"
build_log=$tmpdir/stalled/.holbuild/logs/current/retry/ATheory/build.log
require_grep "^holbuild tactic timeout retry passed: stall_tac (budget 1.0s; retry [0-9.]* ms wall; GC during first attempt [0-9.]* ms)$" "$build_log"
[[ $(grep -c "tactic timeout retry passed" "$build_log") -eq 1 ]] || { cat "$build_log" >&2; exit 1; }
require_grep $'^holbuild slow-proof-step\tt\t[0-9]*\tstep\tok\t[0-9.]*\t1000.000\tstall_tac$' "$build_log"

PYTHONPATH="$HOLBUILD_ROOT/python" python3 - "$tmpdir/stalled/src/AScript.sml" "$build_log" <<'PY'
import sys
from dataclasses import replace
from pathlib import Path

from holbuild_checkout import (
    DeclarationRun, DeclarationTiming, ProofExecutionOutcome, ProofRun,
    deducted_proof_time_us, deducted_script_time_us,
)

script = Path(sys.argv[1]).read_bytes()
log = Path(sys.argv[2]).read_text()
run_id = log.rsplit("\nholbuild proof-executions-v1\t", 1)[1].splitlines()[0]
run = ProofRun.from_log(log, run_id=run_id)
assert run is not None
rollback_start = script.index(b"Theorem rollback:")
steps = tuple(step for step in run.executions if step.start_byte < rollback_start)
assert len(steps) == 13, steps
warmup, _, first, retry, *_ = steps
assert script[warmup.start_byte:warmup.end_byte] == b"warmup_tac"
assert first.outcome is ProofExecutionOutcome.RETRIED
assert retry.outcome is ProofExecutionOutcome.FINISHED
assert first.start_byte == retry.start_byte and first.end_byte == retry.end_byte
assert script[retry.start_byte:retry.end_byte] == b"stall_tac"
assert first.ended_us <= retry.began_us
assert first.ended_us - first.began_us > retry.ended_us - retry.began_us
assert deducted_proof_time_us(steps, retry.start_byte) == sum(
    step.ended_us - step.began_us for step in steps[3:]
)
# An edit at the next theorem only requires the cheap tactic in that proof.
cheap = steps[6]
assert warmup.ended_us - warmup.began_us > cheap.ended_us - cheap.began_us
assert deducted_proof_time_us(steps, script.index(b"Theorem u:")) == sum(
    step.ended_us - step.began_us for step in steps[6:]
)
# One selector application counts. Its earlier matching scan does not.
assert script[steps[8].start_byte:steps[8].end_byte] == b"[`T`]"
selector, body = steps[-2:]
assert script[selector.start_byte:selector.end_byte] == b"[`T`]", selector
edit = script.index(b"simp[]", script.index(b">>~-"))
assert body.start_byte == edit
assert deducted_proof_time_us(steps, edit) == body.ended_us - body.began_us

rolled_back = [step for step in run.executions if step.start_byte >= rollback_start]
fragments = [script[step.start_byte:step.end_byte] for step in rolled_back]
assert fragments == [
    b"warmup_tac", b"NO_TAC", b"warmup_tac", b"NO_TAC", b"warmup_tac", b"NO_TAC", b"simp[]",
], fragments
assert [step.outcome for step in rolled_back] == [
    "discarded", "failed", "discarded", "failed", "discarded", "failed", "finished",
], rolled_back
winner = rolled_back[-1]
assert deducted_proof_time_us(run.executions, rollback_start) == winner.ended_us - winner.began_us

declarations = DeclarationRun.from_log(log, run_id=run_id)
assert declarations is not None
theorem, = (row for row in declarations.timings if row.name == "rollback")
assert theorem.kind == "theorem" and theorem.elapsed_us and theorem.finished
assert theorem.cpu_us is not None and theorem.gc_us is not None
assert 0 <= theorem.gc_us <= theorem.cpu_us
assert deducted_script_time_us(declarations.timings, script.index(b"Theorem t:")) == 0
assert DeclarationRun.from_log(log, run_id=run_id + "-other") is None
assert DeclarationRun.from_log(log.replace("holbuild declaration-timings-end\n", ""), run_id=run_id) is None
assert DeclarationRun.from_log(log.replace("\ttrue\n", "\tunknown\n"), run_id=run_id) is None
wall_only = DeclarationRun.from_log(log.replace("holbuild declaration-cpu-v1\t", "ignored\t"), run_id=run_id)
assert wall_only == replace(
    declarations, timings=tuple(replace(row, cpu_us=None, gc_us=None) for row in declarations.timings)
)
assert DeclarationRun.from_log(log.replace("holbuild declaration-cpu-end", "truncated"), run_id=run_id) == wall_only

local = DeclarationTiming("local", "local@0", 0, 30, 100, True)
termination = DeclarationTiming("definition-with-termination", "recursive", 30, 50, 100, True)
open_decl = DeclarationTiming("open", "Theory", 50, 60, 100, True)
export = DeclarationTiming("export-theory", "export_theory", 60, 70, 100, True)
definition = DeclarationTiming("definition", "ready", 70, 80, 11, True)
named_call = DeclarationTiming("val", "cv_auto_trans", 80, 90, 19, True)
excluded = (local, termination, open_decl, export)
assert deducted_script_time_us(excluded, 15) == 0
assert deducted_script_time_us(excluded + (definition, named_call), 70) == 30
assert deducted_script_time_us(excluded + (definition, named_call), 71) == 19
assert deducted_script_time_us((replace(definition, elapsed_us=None), named_call), 71) == 19
assert deducted_script_time_us((replace(definition, elapsed_us=None), named_call), 70) is None
assert deducted_script_time_us((replace(theorem, finished=False),), 0) is None
assert deducted_script_time_us((replace(definition, finished=False),), 0) is None
assert deducted_script_time_us(None, 0) is None

PY

# Exercise the receipt kinds through a marked build of real declarations.
write_manifest "$tmpdir/timing"
cat > "$tmpdir/timing/src/TimingScript.sml" <<'SML'
Theory Timing
Ancestors arithmetic
Libs numLib

val loader = load;
fun declare_loader () = load "numLib";
val _ = (load "numLib");
val full_quote = ``^(load "numLib"; numSyntax.zero_tm)``;
val short_quote = `^(load "numLib"; numSyntax.zero_tm)`;
val (left, right) = (1, 2);
val SOME found = List.find (fn n => n = left) [left, right];
datatype mode = Enabled | Disabled;
val (Enabled, Result) = (Enabled, 1);
val {mode = Enabled, count} = {mode = Enabled, count = 2};
val {Enabled, short_count} = {Enabled = Enabled, short_count = 2};
fun Enabled x = x;
val (Enabled, after_shadow) = (1, 2);
local
  datatype hidden_mode = HiddenEnabled | HiddenDisabled
in
  datatype visible_mode = datatype hidden_mode
end;
val (HiddenEnabled, replicated) = (HiddenEnabled, 1);
datatype token = Plus | Minus;
infix 6 Plus;
fun (x Plus y) z = x + y + z;
nonfix Plus;
val (Plus, infix_shadow) = (1, 2);
val (encoded, (* source-bytes *) other) = (1, 2);
val (clip_left, (* clipped-comment *) clip_right) = (1, 2);
val (a, (* clipped-controls *) joined) = (1, 2);

Type timing_num = ``:num``
Overload timing_zero = ``0:num``
Inductive timing_zero_rel:
  !n:num. n = 0 ==> timing_zero_rel n
End
CoInductive timing_greatest:
  !n:num. timing_greatest (SUC n) ==> timing_greatest n
End
Definition count_down_def:
  count_down n = if n = 0 then 0 else count_down (n - 1)
Termination
  WF_REL_TAC `measure I` >> simp[]
End

local
  val hidden = 0
in
  val visible = hidden
end;
open Theory;
val _ = export_theory ();
SML
python3 - "$tmpdir/timing/src/TimingScript.sml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
source = path.read_bytes()
prefix = b"(clip_left, (* "
comment = b"x" * (96 - len(prefix)) + "é after the cutoff".encode()
controls = (("x" * 10 + "\u0085") * 8 + "é after the cutoff").encode()
path.write_bytes(source.replace(b"source-bytes", b"\xc3\xa9 \xff\r\n\t\xed\xa0\x80")
                       .replace(b"clipped-comment", comment)
                       .replace(b"clipped-controls", controls))
PY
(cd "$tmpdir/timing" && "$HOLBUILD_BIN" build --probes-may-follow TimingTheory) > "$tmpdir/timing.log" 2>&1 ||
  { cat "$tmpdir/timing.log" >&2; exit 1; }
PYTHONPATH="$HOLBUILD_ROOT/python" python3 - "$tmpdir/timing/src/TimingScript.sml" \
  "$tmpdir/timing/.holbuild/logs/current/retry/TimingTheory/build.log" <<'PY'
import sys
from pathlib import Path

from holbuild_checkout import DeclarationRun, deducted_script_time_us

source = Path(sys.argv[1]).read_bytes()
log = Path(sys.argv[2]).read_text()
run_id = log.rsplit("\nholbuild proof-executions-v1\t", 1)[1].splitlines()[0]
run = DeclarationRun.from_log(log, run_id=run_id)
assert run is not None
expected = {
    "loader": "val",
    "declare_loader": "fun",
    "load": "load",
    "full_quote": "load",
    "short_quote": "load",
    "(left, right)": "val",
    "SOME found": "val",
    "(Enabled, Result)": "val",
    "{mode = Enabled, count}": "val",
    "{Enabled, short_count}": "val",
    "(Enabled, after_shadow)": "val",
    "(HiddenEnabled, replicated)": "val",
    "Plus": "fun",
    "(Plus, infix_shadow)": "val",
    "(encoded, (* é ? ? *) other)": "val",
    "(a, (* " + ("x" * 10 + "?") * 8 + "é...": "val",
    "timing_num": "type",
    "timing_zero": "overload",
    "timing_zero_rel": "inductive",
    "timing_greatest": "coinductive",
    "count_down_def": "definition-with-termination",
    "Theory": "open",
    "export_theory": "export-theory",
}
actual = {row.name: row.kind for row in run.timings}
assert expected.items() <= actual.items(), (expected, actual)
prefix = "(clip_left, (* "
assert actual[prefix + "x" * (96 - len(prefix)) + "..."] == "val"
excluded = tuple(row for row in run.timings if row.name in
                 {"load", "full_quote", "short_quote", "timing_zero"})
assert deducted_script_time_us(excluded, source.index(b"val loader")) == 0
local_start = source.index(b"local\n  val hidden")
local, = (row for row in run.timings if row.start_byte == local_start)
assert local.kind == "local"
change = source.index(b"val visible")
assert local.start_byte < change < local.end_byte
assert deducted_script_time_us(run.timings, source.index(b"CoInductive ")) == 0
assert deducted_script_time_us(run.timings, change) == 0
PY

# A selector whose matching scan itself times out reports its last attempt.
write_manifest "$tmpdir/selector"
cat > "$tmpdir/selector/src/PickerScript.sml" <<'SML'
Theory Picker
Ancestors bool

structure Q =
struct
  open Q
  fun RENAME_TAC patterns goal =
    (OS.Process.sleep (Time.fromSeconds 3); Q.RENAME_TAC patterns goal)
end

Theorem pick:
  T
Proof
  ALL_TAC >~ [`T`] >> simp[]
QED
SML
if (cd "$tmpdir/selector" && "$HOLBUILD_BIN" build --probes-may-follow PickerTheory) >"$tmpdir/selector.log" 2>&1; then
  cat "$tmpdir/selector.log" >&2
  exit 1
fi
require_grep 'tactic timed out after 1.0s while building PickerTheory' "$tmpdir/selector.log"
PYTHONPATH="$HOLBUILD_ROOT/python" python3 - "$tmpdir/selector/.holbuild/logs/current/retry/PickerTheory/build.log" <<'PY'
import sys
from pathlib import Path

from holbuild_checkout import ProofExecutionOutcome, ProofRun, deducted_proof_time_us

log = Path(sys.argv[1]).read_text()
run_id = log.rsplit("\nholbuild proof-executions-v1\t", 1)[1].splitlines()[0]
run = ProofRun.from_log(log, run_id=run_id)
assert run is not None
initial, retry = run.executions[-2:]
assert initial.outcome is ProofExecutionOutcome.RETRIED
assert retry.outcome is ProofExecutionOutcome.REPORTED_FAILURE
assert initial.start_byte == retry.start_byte and initial.end_byte == retry.end_byte
assert deducted_proof_time_us(run.executions, retry.start_byte) == retry.ended_us - retry.began_us
PY

# (b) A step whose retry needs more than half the budget fails as it did
# without the retry: the full budget in the message and in the marker.
write_project "$tmpdir/slow" 0.7
if (cd "$tmpdir/slow" && "$HOLBUILD_BIN" --json build --retain-debug-artifacts ATheory) > "$tmpdir/slow.log" 2>&1; then
  echo "build succeeded although the retry exceeded half the budget" >&2
  cat "$tmpdir/slow.log" >&2
  exit 1
fi
require_grep "tactic timed out after 1.0s while building ATheory: stall_tac" "$tmpdir/slow.log"
require_grep "holbuild tactic timeout after 1.0s: stall_tac" "$tmpdir/slow.log"
require_grep '"kind":"tactic_timeout"' "$tmpdir/slow.log"
if grep -q "tactic timeout retry passed" "$tmpdir/slow.log"; then cat "$tmpdir/slow.log" >&2; exit 1; fi
require_grep $'^holbuild slow-proof-step\tt\t[0-9]*\tstep\tfailed\t[0-9.]*\t1000.000\tstall_tac$' \
  "$tmpdir/slow/.holbuild/logs/current/retry/ATheory/instrumented-failure.log"

for mutation_attempt in 1 2; do
  project=$tmpdir/mutation-$mutation_attempt
  write_manifest "$project"
  use_case_cache "$project/cache"
  cat > "$project/src/MutationScript.sml" <<SML
Theory Mutation
Ancestors arithmetic

val calls = ref 0
fun define_then_stall mutate_on delay g =
  (calls := !calls + 1;
   TextIO.output (TextIO.stdErr, "tactic call " ^ Int.toString (!calls) ^ "\n");
   if !calls >= mutate_on then Datatype \`retry_state = RetryState num\` else ();
   OS.Process.sleep (Time.fromSeconds delay);
   ALL_TAC g)

Theorem timed_definition:
  7 = 7
Proof
  define_then_stall $mutation_attempt 4 >> simp[]
QED
SML
  if (cd "$project" && "$HOLBUILD_BIN" -j1 --json build --retain-debug-artifacts MutationTheory) > "$project/timeout.log" 2>&1; then
    cat "$project/timeout.log" >&2
    echo "mutation on attempt $mutation_attempt unexpectedly built" >&2
    exit 1
  fi
  require_grep "tactic timed out after 1.0s while building MutationTheory: define_then_stall $mutation_attempt 4" "$project/timeout.log"
  require_grep '"kind":"tactic_timeout"' "$project/timeout.log"
  build_log=$project/.holbuild/logs/current/retry/MutationTheory/instrumented-failure.log
  require_grep "^holbuild plan position: 00 step define_then_stall $mutation_attempt 4$" "$build_log"
  require_grep '^7 = 7$' "$build_log"
  [[ $(grep -c '^tactic call ' "$build_log") -eq $mutation_attempt ]] || { cat "$build_log" >&2; exit 1; }
  if [[ -n $(find "$project/.holbuild/checkpoints" -name '*_failed_prefix.save*' -print -quit) ]]; then
    echo "mutation on attempt $mutation_attempt left a failed-prefix checkpoint" >&2
    exit 1
  fi
  sed "s/define_then_stall $mutation_attempt 4/define_then_stall 1 0/" "$project/src/MutationScript.sml" > "$project/fixed.sml"
  mv "$project/fixed.sml" "$project/src/MutationScript.sml"
  (cd "$project" && "$HOLBUILD_BIN" -j1 build MutationTheory) > "$project/fixed.log" 2>&1 ||
    { cat "$project/fixed.log" >&2; exit 1; }
  require_grep "MutationTheory built" "$project/fixed.log"
done
