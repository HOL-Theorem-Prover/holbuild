#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

# `run-theory --call` replays a script to places without a saved state and runs
# a solver entry there, from saved states alone or with the dependency files.

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"
write_simple_project "$tmpdir/project" run-theory-call
cd "$tmpdir/project"
write_action_theorem "$PWD" Parent bool parent_true 'simp[]'
cat > src/TargetScript.sml <<'SML'
Theory Target
Ancestors Parent

val [SOME "tool", SOME "scratch"] =
  map (Option.map OS.Path.file o OS.Process.getEnv) ["HOLBUILD_TOOL_CACHE_DIR", "HOLBUILD_SCRATCH_INPUT"];
val _ = case OS.Process.getEnv "HOLBUILD_TEST_REPLAY_SLEEP" of
    SOME _ => OS.Process.sleep (Time.fromSeconds 60)
  | NONE => ();

structure ScriptTextIO = TextIO;
structure TextIO = struct end;

Theorem first: T /\ (T \/ F)
Proof
  conj_tac
  >- simp[]
  >- cheat
QED

Theorem second: T /\ (F \/ T)
Proof
  conj_tac
  >- simp[]
  >- cheat
QED

val _ = ScriptTextIO.closeIn (ScriptTextIO.openIn "TargetScript.sml");
val _ = Option.app (ScriptTextIO.closeIn o ScriptTextIO.openIn) (OS.Process.getEnv "HOLBUILD_TEST_LATE_FILE");

Theorem third: T
Proof
  simp[]
QED
SML

# It reads nothing but its parent, so a call can keep the state at its place.
cat > src/PlainScript.sml <<'SML'
Theory Plain
Ancestors Parent

Theorem first: T /\ T
Proof
  simp[]
QED

Theorem second: T \/ F
Proof
  simp[]
QED

Theorem gaps: T /\ (T ==> T \/ F) /\ (F \/ T)
Proof
  rpt conj_tac
  >- cheat
  >- (strip_tac >> cheat)
  >- cheat
QED

Theorem list_step: T /\ T
Proof
  CONJ_TAC >>> ROTATE_LT 1 >>> ALLGOALS (ACCEPT_TAC TRUTH)
QED

Theorem each_goal: T /\ (T ==> T)
Proof
  CONJ_TAC >> TRY (ACCEPT_TAC TRUTH) >> DISCH_TAC >> ACCEPT_TAC TRUTH
QED
SML

cat > "$tmpdir/compile.sml" <<SML
use "$SCRIPT_DIR/../../../sml/call_runtime.sml";
structure ProbeTest =
struct
val text = Parse.term_to_string
fun shown {goal = (_, goal), focused} = (if focused then "" else "-") ^ text goal
fun loaded module =
  List.exists (fn id => id = #1 (PolyML.SaveState.getModuleInfo module)) (PolyML.SaveState.showLoadedModules ())
fun await path = if OS.FileSys.access (path, []) then () else (OS.Process.sleep (Time.fromMilliseconds 10); await path)
fun entry ({goals, statement, arguments, emit} : HolbuildCall.input) =
  (if arguments = "load" then Meta.load "noSuchLib" handle Fail _ => () else ();
   emit {checked = false,
         text = text (#2 statement) ^ " | " ^ String.concatWith "," (map shown goals) ^
                (if String.isPrefix "/" arguments then " | " ^ Bool.toString (loaded arguments) else "")};
   if arguments = "fail" then raise Fail "the solver failed" else ();
   if String.isPrefix "await " arguments then await (String.extract (arguments, 6, NONE)) else ())
end;
val (base_id, _) = hd (PolyML.SaveState.showHierarchyWithIds ());
PolyML.SaveState.saveDependentModule
  ("$tmpdir/ProbeTest.pmo", {sigs = [], structs = ["ProbeTest"], functors = [], onStartup = NONE}, [(base_id, "")]);
SML
"$HOLBUILD_BIN" run "$tmpdir/compile.sml" > "$tmpdir/compile.log" 2>&1 || { cat "$tmpdir/compile.log" >&2; exit 1; }

if [[ $(uname) == Linux ]]; then
  cc -shared -fPIC -Wall -Wextra -Werror "$SCRIPT_DIR/../../fixtures/call_io_faults.c" -ldl -o "$tmpdir/call-io-faults.so"
fi

"$HOLBUILD_BIN" build ParentTheory
python3 "$SCRIPT_DIR/check.py" "$HOLBUILD_BIN" "$tmpdir" "$("$HOLBUILD_BIN" buildhol)"
poly --script "$SCRIPT_DIR/late-room.sml" > "$tmpdir/late-room.log" 2>&1 || { cat "$tmpdir/late-room.log" >&2; exit 1; }
require_grep "late-room-left-out" "$tmpdir/late-room.log"
poly --script "$SCRIPT_DIR/last-point.sml" "$tmpdir/last-point" > "$tmpdir/last-point.log" 2>&1 ||
  { cat "$tmpdir/last-point.log" >&2; exit 1; }
require_grep "last-point-read" "$tmpdir/last-point.log"
