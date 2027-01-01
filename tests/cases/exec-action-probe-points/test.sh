#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"
# shellcheck source=../../lib/remote_exec.sh
source "$SCRIPT_DIR/../../lib/remote_exec.sh"

# A worker's marked action ends the log it uploads with the handles of its
# points, once their states are stored, and always uploads a log where it ran.

tmpdir=$(make_temp_dir)
checked_indexes=checkpoint-store/checked-index.lease
server_pid=""
coordinator_pid=""
publish_pid=""
other_fs=""
cleanup() {
  cleanup_pids TERM "$server_pid" "$coordinator_pid" "$publish_pid"
  [[ -z "$other_fs" ]] || cleanup_temp_dir "$other_fs" "$1"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

mkdir "$tmpdir/declaration-timing"
if ! (cd "$tmpdir/declaration-timing" && "$HOLDIR/bin/hol" run --noconfig "$SCRIPT_DIR/declaration-timing.sml") \
  > "$tmpdir/declaration-timing.log" 2>&1; then
  cat "$tmpdir/declaration-timing.log" >&2
  exit 1
fi

control=$tmpdir/cache-control
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server" "$control"
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" marked
write_action_theorem "$project" A bool a_thm 'cheat'
printf '%s\n' 'val _ = print "holbuild proof-execution user message\n";' >> "$project/src/AScript.sml"
write_action_theorem "$project" B bool b_thm "$(printf 'ALL_TAC >> %.0s' {1..86})"'(
  print "holbuild proof-execution failed unexpectedly\nholbuild probe-points-end warning\n";
  FAIL_TAC "marked failure")'
write_action_theorem "$project" C bool c_thm \
  'ALL_TAC >> (fn goal => (Posix.Process.kill (Posix.Process.K_PROC (Posix.ProcEnv.getpid ()), Posix.Signal.kill); ALL_TAC goal))'
exec_action_client action-spec --upload --probes-may-follow ATheory BTheory CTheory > "$tmpdir/batch.txt"
spec_a=$(action_field "$tmpdir/batch.txt" marked:ATheory 4)
spec_b=$(action_field "$tmpdir/batch.txt" marked:BTheory 4)
[[ -n "$spec_a" && -n "$spec_b" ]] || { cat "$tmpdir/batch.txt" >&2; exit 1; }

worker() { run_exec_action_in_worker_dir "$@"; }
discard_workers() {
  local name
  for name in "$@"; do
    cleanup_temp_dir "$tmpdir/worker-$name" 0
    cleanup_temp_dir "$tmpdir/cwd-$name" 0
  done
}
point_generation() {
  block_of "$1" | awk -F '\t' -v kind="$2" '$0 ~ ("\tkind=" kind "\t") && /\tstate=saved\t/ {
    for (i = 1; i <= NF; i++) {
      if ($i ~ /^family=/) family = substr($i, 8)
      if ($i ~ /^point=/) point = substr($i, 7)
      if ($i ~ /^gen=/) gen = substr($i, 5)
    }
    print family "/" point "." gen ".gen"
  }'
}

# Timing hooks preserve the script's logical lines for either action mode.
cat > "$project/src/LocationScript.sml" <<'SML'
Theory Location
Ancestors bool

#(LINE=100)
val first = #(LINE); val second = #(LINE);
(* #(LINE=900) *)
#(LINE=200,20); val third = #(LINE);
#(LINE=0); val zero = #(LINE);
val _ = print ("script-lines: " ^ String.concatWith "," (map Int.toString [first, second, third, zero]) ^ "\n");
SML
for mode in ordinary marked; do
  options=(--check-only)
  if [[ $mode == marked ]]; then options+=(--probes-may-follow); fi
  exec_action_client action-spec --upload "${options[@]}" LocationTheory > "$tmpdir/location-$mode.batch"
  worker "location-$mode" "$(action_field "$tmpdir/location-$mode.batch" marked:LocationTheory 4)"
  expect_exec_action "location-$mode" 0 "status=built"
  if [[ $mode == ordinary ]]; then require_no_grep '^toolchain-exact=' "$tmpdir/location-$mode.result"; fi
  require_grep '^script-lines: 101,101,200,0$' <(log_of "location-$mode")
  discard_workers "location-$mode"
done

base_stamp=$(stat -c '%h %z' "$HOLDIR/bin/hol.state")
HOLBUILD_PROBE_LEASE=31fae0b5-7beb-4730-a417-65d837036cac worker built "$spec_a" --checkout kept
expect_exec_action built 0 "status=built"
[[ $(stat -c '%h %z' "$HOLDIR/bin/hol.state") == "$base_stamp" ]]
toolchain_exact=$(sed -n 's/^toolchain-exact=//p' "$tmpdir/built.result")
expected_toolchain=$(cd "$project" && "$HOLBUILD_BIN" plan --json |
  python3 -c 'import json,sys; print(json.load(sys.stdin)["toolchain"]["exact_key"])')
[[ $toolchain_exact == "$expected_toolchain" ]]
[[ $(log_of built | tail -n 1) == "holbuild probe-points-end" ]]
[[ $(log_of built | tail -n 2 | head -n 1) == $'holbuild probe-point\t'*$'\tstate=saved\t'* ]]
[[ $(log_of built | grep -c $'^holbuild probe-point\t') == 1 ]]

# Both kinds of cache hit report the surviving checked states and zero saves.
exec_action_client action-spec --upload --probes-may-follow --check-only ATheory > "$tmpdir/cached-check.batch"
spec_cached_check=$(action_field "$tmpdir/cached-check.batch" marked:ATheory 4)
built_index=$(printf '%s\n' "$tmpdir/worker-built/$checked_indexes"/checked-*/current)
built_index_bytes=$(stat -c %s "$built_index")
built_host_bytes=$(exec_action_phase_ms built kepthostbytes)
assert_cached_spec() {
  CHECKED_CACHE=$1 CHECKED_CHECKOUT=$2 CHECKED_CACHED_SPEC=$3 CHECKED_CAS=$tmpdir/remote/cas \
    poly --script "$SCRIPT_DIR/cached.sml"
}
for spec in "$spec_a" "$spec_cached_check"; do
  run_exec_action_worker cached "$tmpdir/worker-built" "$spec" "$tmpdir/cwd-built" --checkout kept
  expect_exec_action cached 0 "status=cached"
  require_no_grep '^log=' "$tmpdir/cached.result"
  require_grep "^toolchain-exact=$toolchain_exact$" "$tmpdir/cached.result"
  [[ $(exec_action_phase_ms cached keptfilebytes) == "$(exec_action_phase_ms built keptfilebytes)" ]]
  cached_index_bytes=$(stat -c %s "$built_index")
  [[ $(exec_action_phase_ms cached kepthostbytes) == "$((built_host_bytes - built_index_bytes + cached_index_bytes))" ]]
  [[ $(exec_action_phase_ms cached checkpointsaves) == 0 ]]
  assert_cached_spec "$tmpdir/worker-built" kept "$spec"
done

HOLBUILD_PROBE_LEASE=2a5918a1-5be9-48f2-aa0b-9716363e789e worker failed "$spec_b" --inline-log
expect_exec_action failed 1 "status=failed" "failure=proof"
[[ $(log_of failed | tail -n 1) == "holbuild probe-points-end" ]]
[[ $(block_of failed | grep -c $'^holbuild probe-point\t.*\tkind=failed\t.*\tstate=saved\t') == 1 ]]
[[ $(block_of failed | wc -l) == 1 ]]
log_of failed > "$tmpdir/marked-failure.log"
[[ $(grep -c $'^holbuild proof-execution\t' "$tmpdir/marked-failure.log") == 87 ]]

cat > "$project/src/ReplayScript.sml" <<'SML'
Theory Replay
Ancestors bool

val probe_replay_state = ref 0;
val _ =
  if isSome (OS.Process.getEnv "HOLBUILD_TEST_BEFORE_READ_ONLY") then
    let
      val root = OS.Path.dir (valOf (OS.Process.getEnv "HOLBUILD_CALL_DIR"))
      val light = OS.Path.concat (root, "light/points")
      val points = if OS.FileSys.access (light, []) then light else OS.Path.concat (root, "points")
    in Posix.FileSys.chmod (points, Posix.FileSys.S.flags [Posix.FileSys.S.irusr, Posix.FileSys.S.ixusr]) end
  else ();

Theorem repeated:
  T /\ T
Proof
  ALL_TAC >> conj_tac >>
  (fn g => (probe_replay_state := !probe_replay_state + 1; cheat g))
QED

Theorem changes_state:
  T /\ T
Proof
  NO_TAC ORELSE (ALL_TAC >- (conj_tac >> (probe_replay_state := 10; ALL_TAC)))
QED

Theorem after_failure:
  T
Proof
  simp[]
QED
SML
exec_action_client action-spec --upload --probes-may-follow ReplayTheory > "$tmpdir/replay.batch"
spec_replay=$(action_field "$tmpdir/replay.batch" marked:ReplayTheory 4)
HOLBUILD_PROBE_LEASE=8615a317-7aff-4d47-91ae-26aa82cfb98b worker replay "$spec_replay"
expect_exec_action replay 1 "status=failed" "failure=proof"
block_of replay > "$tmpdir/replay.handles"

cat > "$project/src/PassingScript.sml" <<'SML'
Theory Passing
Ancestors bool

Theorem single_branch:
  T /\ (0 = 0)
Proof
  conj_tac >- simp[] >- simp[]
QED

Theorem branch_chain:
  T /\ (0 = 0)
Proof
  conj_tac >- (ALL_TAC >> simp[]) >- simp[]
QED

Theorem chain_segment:
  T /\ T
Proof
  ALL_TAC >> conj_tac >> ALL_TAC >> simp[]
QED

Theorem each_visit:
  (P ==> P /\ T) /\ (Q ==> Q /\ T)
Proof
  conj_tac >> (strip_tac >> CONJ_TAC >- FIRST_ASSUM ACCEPT_TAC >> ACCEPT_TAC TRUTH)
QED

Theorem each_after_solved:
  T /\ (T /\ T)
Proof
  CONJ_TAC >> (TRY (ACCEPT_TAC TRUTH) >> simp[])
QED

Theorem selected_each:
  T /\ T
Proof
  CONJ_TAC >>~- ([`T`], ACCEPT_TAC TRUTH)
QED

Theorem selected_each_choice:
  T /\ T
Proof
  CONJ_TAC >>~- ([`T`], ACCEPT_TAC TRUTH ORELSE NO_TAC)
QED

Theorem selected_each_cases:
  (T /\ T) /\ (T /\ T)
Proof
  CONJ_TAC >>~- ([`T /\ T`],
    (CONJ_TAC >| [ALL_TAC, ALL_TAC]) >> ACCEPT_TAC TRUTH)
QED

Theorem list_operand:
  T /\ T
Proof
  CONJ_TAC >>> ROTATE_LT 1 >>> ALLGOALS (ACCEPT_TAC TRUTH)
QED

Theorem unsplit:
  T
Proof
  REPEAT (ALL_TAC THEN cheat)
QED
SML
HOLBUILD_TEST_DEPS_BUNDLE_BYTES=1 exec_action_client action-spec --upload --probes-may-follow PassingTheory > "$tmpdir/passing.batch"
spec_passing=$(action_field "$tmpdir/passing.batch" marked:PassingTheory 4)
HOLBUILD_PROBE_LEASE=2048d81c-1c07-4cb9-93f4-ae07fbf10e12 worker passing "$spec_passing"
expect_exec_action passing 0 "status=built"
block_of passing > "$tmpdir/passing.handles"

cat > "$project/src/RecallScript.sml" <<'SML'
Theory Recall
Ancestors A

Theorem recall:
  T
Proof
  cheat
QED
SML
exec_action_client action-spec --upload --check-only --probes-may-follow RecallTheory > "$tmpdir/retained.batch"
spec_retained=$(action_field "$tmpdir/retained.batch" marked:RecallTheory 4)
HOLBUILD_PROBE_LEASE=b0928cb2-9fbd-43ee-8621-c113732595bc worker retained "$spec_retained" --checkout kept
expect_exec_action retained 0 "status=built"
printf '%s\n' "$(block_of retained)" > "$tmpdir/retained.handles"

# A handle from one revision must remain usable through a checked edit.
cat > "$project/src/OverlapScript.sml" <<'SML'
Theory Overlap
Ancestors bool

Theorem prefix:
  T
Proof
  simp[]
QED

Theorem edited:
  T
Proof
  ALL_TAC >> cheat
QED
SML
exec_action_client action-spec --upload --probes-may-follow --checkpoint-seconds 0 \
  OverlapTheory > "$tmpdir/overlap.batch"
spec_overlap=$(action_field "$tmpdir/overlap.batch" marked:OverlapTheory 4)
overlap_checkout=$(printf overlap | sha256sum | cut -d' ' -f1)
HOLBUILD_PROBE_LEASE=87135b47-294b-48b0-9ccd-4fd840ed499e \
  worker overlap "$spec_overlap" --checkout "$overlap_checkout" --cone-records
expect_exec_action overlap 0 "status=built"
block_of overlap > "$tmpdir/overlap.handles"

cat > "$project/src/CheatedScript.sml" <<'SML'
Theory Cheated
Ancestors bool

Theorem cheated:
  T
Proof
  cheat
QED

Theorem after_cheat:
  T
Proof
  simp[]
QED
SML
exec_action_client action-spec --upload --probes-may-follow CheatedTheory > "$tmpdir/cheated.batch"
spec_cheated=$(action_field "$tmpdir/cheated.batch" marked:CheatedTheory 4)
HOLBUILD_PROBE_LEASE=0f3b7c52-6a1e-4f0d-9c55-2d8e1a4b7c90 worker cheated "$spec_cheated"
expect_exec_action cheated 0 "status=built"
block_of cheated > "$tmpdir/cheated.handles"
printf '%s\n' "$spec_cheated" > "$tmpdir/cheated.spec"

# The option and file exclusions are part of the checked ActionSpec.
printf 'test input\n' > "$tmpdir/option-input"
printf 'declared input\n' > "$project/src/before-input.txt"
for option in scratch tool-cache extra-input extra-output; do
  options=()
  case "$option" in
    scratch) options=(--scratch-input "$tmpdir/option-input") ;;
    tool-cache) options=(--tool-cache before-calls) ;;
  esac
  {
    printf '%s\n' 'Theory BeforeInput' 'Ancestors bool' '' "(* $option *)"
    if [[ $option == extra-input ]]; then
      printf '%s\n' 'fun holbuild_extra_deps (_ : string list) = ()' \
        'val _ = holbuild_extra_deps ["before-input.txt"];'
    elif [[ $option == extra-output ]]; then
      printf '%s\n' 'fun holbuild_extra_outputs (_ : string list) = ()' \
        'val _ = holbuild_extra_outputs ["before-output.txt"];'
    fi
    printf '%s\n' 'Theorem input_point:' '  T' 'Proof' '  cheat' 'QED'
    if [[ $option == extra-output ]]; then
      printf '%s\n' 'val _ = TextIO.closeOut (TextIO.openOut "before-output.txt");'
    fi
  } > "$project/src/BeforeInputScript.sml"
  name=before-$option
  exec_action_client action-spec --upload --probes-may-follow "${options[@]}" BeforeInputTheory > "$tmpdir/$name.batch"
  spec=$(action_field "$tmpdir/$name.batch" marked:BeforeInputTheory 4)
  [[ -n $spec ]] || { cat "$tmpdir/$name.batch" >&2; exit 1; }
  HOLBUILD_PROBE_LEASE=763a5197-a698-4f7a-a110-0539fcd9fd44 worker "$name" "$spec"
  expect_exec_action "$name" 0 "status=built"
  block_of "$name" > "$tmpdir/$name.handles"
  printf '%s\n' "$spec" > "$tmpdir/$name.spec"
done

# A different revision of the same script must not reuse the old location.
cp "$project/src/AScript.sml" "$tmpdir/A.original"
cat >> "$project/src/AScript.sml" <<'SML'

Theorem a_changed:
  T
Proof
  simp[]
QED
SML
exec_action_client action-spec --upload --probes-may-follow ATheory > "$tmpdir/changed.batch"
spec_changed=$(action_field "$tmpdir/changed.batch" marked:ATheory 4)
worker changed "$spec_changed"
expect_exec_action changed 0 "status=built"

# A heap for the same script with different dependency outputs still loads.
cp "$project/holproject.toml" "$tmpdir/holproject.original"
printf '%s\n' 'install_dependencies_first = true' >> "$project/holproject.toml"
exec_action_client action-spec --upload --check-only --probes-may-follow RecallTheory > "$tmpdir/replaced-parent.batch"
spec_replaced_parent=$(action_field "$tmpdir/replaced-parent.batch" marked:RecallTheory 4)
HOLBUILD_PROBE_LEASE=7a4378ad-660e-4e9d-a01d-a11eb6c850ca worker replaced-parent "$spec_replaced_parent" --checkout kept
expect_exec_action replaced-parent 0 "status=built"
mv "$tmpdir/A.original" "$project/src/AScript.sml"
exec_action_client action-spec --upload --check-only --probes-may-follow RecallTheory > "$tmpdir/install-first.batch"
spec_install_first=$(action_field "$tmpdir/install-first.batch" marked:RecallTheory 4)
mv "$tmpdir/holproject.original" "$project/holproject.toml"
require_grep '^option install-dependencies-first=true$' "$tmpdir/remote/cas/$spec_install_first"

cp "$HOLBUILD_ROOT/sml/call_runtime.sml" "$tmpdir/call_runtime.sml"
cat > "$tmpdir/compile-call.sml" <<'SML'
use "call_runtime.sml";
structure FleetTest =
struct
  fun inspect ({goals, emit, ...} : HolbuildCall.input) =
    emit {checked = false, text = String.concatWith "," (map (fn {goal = (_, g), focused} =>
      Parse.term_to_string g ^ (if focused then "*" else "")) goals)}
  fun describe ({goals, statement = (_, term), emit, ...} : HolbuildCall.input) =
    emit {checked = false, text = Int.toString (length goals) ^ ":" ^ Parse.term_to_string term}
  val observation = ref 0
  fun observe ({statement = (_, term), arguments, emit, ...} : HolbuildCall.input) =
    let
      val _ =
        case arguments of
            "slow" => OS.Process.sleep (Time.fromSeconds 4)
          | "wait-for-refresh" => OS.Process.sleep (Time.fromSeconds 34)
          | "private" =>
              let
                val input = TextIO.openIn "files/input.save"
                val text = TextIO.inputAll input before TextIO.closeIn input
                val _ = if text = "call input" then () else raise Fail "input was changed by a previous solver"
                val output = TextIO.openOut "files/input.save"
              in TextIO.output (output, "changed"); TextIO.closeOut output end
          | _ => ()
      val text = ref (explode "val _ = (FleetTest.observation := !probe_replay_state; probe_replay_state := 100);")
      fun read () = case !text of [] => NONE | c :: rest => (text := rest; SOME c)
      val _ = PolyML.compiler (read, []) ()
      fun fail_after_save () =
        let
          val directory = valOf (OS.Process.getEnv "HOLBUILD_CALL_DIR")
          val ticket = OS.Path.concat (directory, "before-0")
          val until = Time.+ (Time.now (), Time.fromSeconds 10)
          fun wait () =
            if OS.FileSys.access (ticket, [OS.FileSys.A_READ]) then raise Fail "solver changed the reference"
            else if Time.>= (Time.now (), until) then raise Fail "the checkpoint writer did not finish"
            else (OS.Process.sleep (Time.fromMilliseconds 20); wait ())
        in wait () end
      val _ = if arguments = "mutate-and-fail" then fail_after_save () else ()
    in
      emit {checked = false, text = Int.toString (!observation) ^ ":" ^ Parse.term_to_string term};
      if arguments = "lock-then-fail" then raise Fail "solver changed the reference" else ()
    end
  fun needs_dependency ({arguments, emit, ...} : HolbuildCall.input) =
    let
      val _ = List.app (fn name => OS.FileSys.mkDir
        (OS.Path.concat (valOf (OS.Process.getEnv name), "dependency-fixture"))) ["HOME", "TMPDIR"]
      val (position, path) = Substring.splitl (fn c => c <> #"\n") (Substring.full arguments)
      fun open_signature () = Meta.qquse (Substring.string (Substring.triml 1 path))
      fun found () = emit {checked = false, text = "dependency fixture"}
    in if Substring.string position = "before" then (open_signature (); found ())
       else (found (); open_signature ()) end
  fun run ({goals, arguments, emit, ...} : HolbuildCall.input) =
    let
      val path = "files/input.save"
      val expected = "call input"
      val large = arguments = "write-large-input"
      val input = TextIO.openIn path
      val text = (if large then TextIO.inputN (input, size expected) else TextIO.inputAll input)
                 before TextIO.closeIn input
      val _ = if text = expected andalso (not large orelse OS.FileSys.fileSize path >= 16777216)
              then () else raise Fail "wrong call input"
      fun found () = emit {checked = false, text = "ACCEPT_TAC TRUTH"}
      fun rewrite () =
        let val output = TextIO.openOut path
        in TextIO.output (output, "changed"); TextIO.closeOut output; found () end
    in case arguments of
        "find" => found ()
      | "write-input" => rewrite ()
      | "write-large-input" => rewrite ()
      | "wait" => (found (); OS.Process.sleep (Time.fromSeconds 30))
      | "exit" => (TextIO.output (TextIO.stdErr, "fixture child failed\n");
                   TextIO.flushOut TextIO.stdErr; OS.Process.exit OS.Process.failure)
      | "ACCEPT_TAC TRUTH" =>
          if null goals then raise Fail "no goals were restored"
          else
            (List.app (fn {goal, ...} =>
               ignore (Tactical.TAC_PROOF (goal, Tactic.ACCEPT_TAC boolTheory.TRUTH))) goals;
             emit {checked = true, text = arguments})
      | other => raise Fail ("unexpected arguments " ^ other)
    end
end;
val (base_id, _) = hd (PolyML.SaveState.showHierarchyWithIds ());
PolyML.SaveState.saveDependentModule
  (OS.Path.concat (valOf (OS.Process.getEnv "HOLBUILD_RUN_OUTPUT_DIR"), "FleetTest.pmo"),
   {sigs = [], structs = ["FleetTest"], functors = [], onStartup = NONE}, [(base_id, "")]);
SML
producer=(--toolchain-exact "$toolchain_exact" --script "$tmpdir/compile-call.sml"
          --support "$tmpdir/call_runtime.sml" --output FleetTest.pmo hol:bool)
exec_action_client run-action --export-only "${producer[@]}" > "$tmpdir/compile-call.export"
read -r context module_key module_spec < "$tmpdir/compile-call.export"
[[ $context == HOL:boolTheory ]]
[[ -d $tmpdir/worker-retained/action ]]
run_exec_action_worker compile-call "$tmpdir/worker-retained" "$module_spec" "$tmpdir/cwd-retained"
expect_exec_action compile-call 0 "status=built"
[[ ! -e $tmpdir/worker-retained/action ]]
exec_action_client run-action --fetch-only --outputs-dir "$tmpdir/compiled" "${producer[@]}" > "$tmpdir/compile-call.fetch"
require_grep "^HOL:boolTheory $module_key cached$" "$tmpdir/compile-call.fetch"
cp "$tmpdir/compiled/HOL/boolTheory/FleetTest.pmo" "$tmpdir/FleetTest.pmo"

cat > "$project/src/PrepareScript.sml" <<'SML'
Theory Prepare
Ancestors bool

Theorem slow:
  T
Proof
  (fn goal => (OS.Process.sleep (Time.fromMilliseconds 300); ALL_TAC goal)) >> simp[]
QED

Theorem target:
  T
Proof
  simp[]
QED
SML
cat > "$project/src/WithOutputLib.sig" <<'SML'
signature WithOutputLib = sig val source : string end
SML
cat > "$project/src/WithOutputLib.sml" <<'SML'
structure WithOutputLib :> WithOutputLib =
struct
  val source = OS.Path.concat (Posix.FileSys.getcwd (), "WithOutputScript.sml")
end
SML
cat > "$project/src/WithOutputScript.sml" <<'SML'
Theory WithOutput
Ancestors bool
Libs WithOutputLib

fun holbuild_extra_outputs (_ : string list) = ();
val _ = holbuild_extra_outputs ["replayed.csv"];
val _ =
  let val input = TextIO.openIn WithOutputLib.source
      val text = TextIO.inputAll input before TextIO.closeIn input
      val out = TextIO.openOut "replayed.csv"
  in TextIO.output (out, text); TextIO.closeOut out end;

Theorem target:
  T
Proof
  simp[]
QED
SML
exec_action_client action-spec --upload --probes-may-follow --checkpoint-seconds 3600 \
  PrepareTheory WithOutputTheory > "$tmpdir/preparation.batch"
spec_prepare=$(action_field "$tmpdir/preparation.batch" marked:PrepareTheory 4)
spec_output=$(action_field "$tmpdir/preparation.batch" marked:WithOutputTheory 4)
lease_prepare=41fae0b5-7beb-4730-a417-65d837036cac
lease_output=51fae0b5-7beb-4730-a417-65d837036cac
HOLBUILD_CHECKPOINT_EVERY_CONTEXT=0 HOLBUILD_PROBE_LEASE=$lease_prepare \
  worker prepare "$spec_prepare" --checkout kept
expect_exec_action prepare 0 "status=built"
HOLBUILD_CHECKPOINT_EVERY_CONTEXT=0 HOLBUILD_PROBE_LEASE=$lease_output \
  worker with-output "$spec_output" --checkout kept
expect_exec_action with-output 0 "status=built"
[[ ! -e $tmpdir/with-output.result.prepare ]]

# A marked check and its follow-up call must use their own staged inputs.
cat > "$project/src/ConfigLib.sig" <<'SML'
signature ConfigLib = sig val staged : bool end
SML
cat > "$project/src/ConfigLib.sml" <<'SML'
structure ConfigLib :> ConfigLib =
struct
  val staged = OS.FileSys.access ("config.txt", [])
end
SML
cat > "$project/src/ConfigScript.sml" <<'SML'
Theory Config
Ancestors bool
Libs ConfigLib

val _ = print ("config staged: " ^ Bool.toString ConfigLib.staged ^ "\n");
val _ = if ConfigLib.staged = OS.FileSys.access ("config.txt", []) then ()
        else raise Fail "dependency heap saw different staged inputs";

Theorem target:
  T
Proof
  simp[]
QED
SML
exec_action_client action-spec --upload --probes-may-follow --checkpoint-seconds 3600 \
  ConfigTheory > "$tmpdir/no-config.batch"
config_cache=$tmpdir/worker-config
config_cwd=$tmpdir/cwd-config
link_hol_toolchain_cache "$config_cache"
mkdir -p "$config_cwd"
HOLBUILD_CHECKPOINT_EVERY_CONTEXT=0 run_exec_action_worker no-config "$config_cache" \
  "$(action_field "$tmpdir/no-config.batch" marked:ConfigTheory 4)" "$config_cwd" --checkout kept
expect_exec_action no-config 0 "status=built"
require_grep '^config staged: false$' <(log_of no-config)
compgen -G "$config_cache/checkpoint-store/probe-deps-*/deps_loaded.save" > /dev/null

printf '%s\n' '[actions.ConfigTheory]' 'extra_inputs = ["src/config.txt"]' >> "$project/holproject.toml"
touch "$project/src/config.txt"
exec_action_client action-spec --upload --check-only --probes-may-follow --checkpoint-seconds 3600 \
  ConfigTheory > "$tmpdir/config.batch"
spec_config=$(action_field "$tmpdir/config.batch" marked:ConfigTheory 4)
lease_config=61fae0b5-7beb-4730-a417-65d837036cac
HOLBUILD_CHECKPOINT_EVERY_CONTEXT=0 HOLBUILD_PROBE_LEASE=$lease_config \
  run_exec_action_worker config "$config_cache" "$spec_config" "$config_cwd" --checkout kept
expect_exec_action config 0 "status=built"
require_grep '^config staged: true$' <(log_of config)

# A worker publishes the shared heap and forgets its checkpoints: its next build
# restores the heap. Then it resumes, carries one hole's handle and stops at a
# failing step.
link_hol_toolchain_cache "$tmpdir/worker-resumed"
mkdir -p "$tmpdir/cwd-resumed"
# build_resumed NAME CODE STATUS EDITED_PROOF LAST_STEP
build_resumed() {
  cat > "$project/src/ResumedScript.sml" <<SML
Theory Resumed
Ancestors bool

Theorem holed:
  p ==> p
Proof
  ALL_TAC >> cheat
QED

Theorem edited:
  T /\\ T
Proof
  $4
QED

Theorem later:
  q ==> q
Proof
  ALL_TAC >> cheat
QED

Theorem last:
  r ==> r /\\ T
Proof
  STRIP_TAC >> CONJ_TAC >- FIRST_ASSUM ACCEPT_TAC >> $5
QED
SML
  exec_action_client action-spec --upload --probes-may-follow ResumedTheory > "$tmpdir/resumed.batch"
  spec_resumed=$(action_field "$tmpdir/resumed.batch" marked:ResumedTheory 4)
  HOLBUILD_PROBE_LEASE=91fae0b5-7beb-4730-a417-65d837036cac \
    run_exec_action_worker "$1" "$tmpdir/worker-resumed" "$spec_resumed" "$tmpdir/cwd-resumed" --checkout kept --share-heaps
  expect_exec_action "$1" "$2" "status=$3"
}
build_resumed publisher 0 built 'CONJ_TAC >> ALL_TAC >> ALL_TAC >> ACCEPT_TAC TRUTH' 'ACCEPT_TAC TRUTH'
rm -rf "$tmpdir/worker-resumed/checkpoints" "$tmpdir/worker-resumed/checkpoint-store"
build_resumed resumed 0 built 'CONJ_TAC >> ACCEPT_TAC TRUTH' 'ACCEPT_TAC TRUTH'
require_grep '^holbuild shared-heap lookup .* result=hit$' "$tmpdir/resumed.log"
build_resumed resumed 1 failed 'CONJ_TAC >> ALL_TAC >> ACCEPT_TAC TRUTH' 'FAIL_TAC "last"'
[[ $(exec_action_phase_ms resumed resctxn) == 1 ]]

use_call_cache=$tmpdir/call-worker
link_hol_toolchain_cache "$use_call_cache"
time PYTHONPATH="$HOLBUILD_ROOT/remote-exec" HOLBUILD_CACHE="$use_call_cache" \
  timeout 300 python3 "$SCRIPT_DIR/check_calls.py" "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" "$remote_url" "$tmpdir" \
    "$spec_b" "$(block_of failed)" "$spec_a" "$(block_of built)" "$spec_replay" "$spec_changed" "$spec_retained" "$spec_passing" \
    "$spec_install_first" "$spec_overlap" "$spec_prepare" "$lease_prepare" "$spec_output" "$lease_output" "$spec_config" "$lease_config" "$spec_resumed" "$(block_of resumed)"
discard_workers replay passing retained changed replaced-parent overlap before-scratch before-tool-cache \
  before-extra-input before-extra-output prepare with-output config resumed
cleanup_temp_dir "$use_call_cache" 0
cleanup_temp_dir "$tmpdir/local-replay" 0

# The same bytes at a different source path need a new point generation.
mkdir "$project/moved"
mv "$project/src/BScript.sml" "$project/moved/"
cp "$project/holproject.toml" "$tmpdir/original-project.toml"
sed -i 's/members = \["src"\]/members = ["src", "moved"]/' "$project/holproject.toml"
exec_action_client action-spec --upload --probes-may-follow BTheory > "$tmpdir/moved.batch"
spec_moved=$(action_field "$tmpdir/moved.batch" marked:BTheory 4)
run_exec_action_worker moved "$tmpdir/worker-failed" "$spec_moved" "$tmpdir/cwd-failed"
expect_exec_action moved 1 "status=failed" "failure=proof"
first_point=$(point_generation failed failed)
moved_point=$(point_generation moved failed)
[[ ${first_point%%.*} == "${moved_point%%.*}" && $first_point != "$moved_point" ]]
mv "$project/moved/BScript.sml" "$project/src/"
mv "$tmpdir/original-project.toml" "$project/holproject.toml"
discard_workers failed

# A non-proof batch verdict prints the retained worker log through the bounded
# diagnostic tail. Attaching is done by a client that did not mark the build.
state=$tmpdir/coordinator
mkdir -p "$state"
cp "$tmpdir/batch.txt" "$state/marked.batch"
key_b=$(action_field "$tmpdir/batch.txt" marked:BTheory 2)
log_b=$(result_log_hash "$tmpdir/failed.result")
cat > "$state/marked.events" <<EVENTS
{"type":"action","input_key":"$key_b","theory":"marked:BTheory","state":"failed","last_failure":"internal","log_sha256":"$log_b"}
{"type":"batch","state":"failed"}
EVENTS
start_stub_coordinator "$state" /bin/false
status=0
exec_action_client build --remote-exec "$coordinator" --remote-only --attach marked BTheory \
  > "$tmpdir/attach.log" 2>&1 || status=$?
[[ $status == 75 ]] || { cat "$tmpdir/attach.log" >&2; exit 1; }
require_grep '^--- child log tail ---$' "$tmpdir/attach.log"
require_grep '^holbuild failed tactic top input goal:$' "$tmpdir/attach.log"
require_grep '^marked failure$' "$tmpdir/attach.log"
require_grep '^holbuild proof-execution failed unexpectedly$' "$tmpdir/attach.log"
require_grep '^holbuild probe-points-end warning$' "$tmpdir/attach.log"
require_no_grep $'^holbuild proof-execution\t' "$tmpdir/attach.log"
require_no_grep '^holbuild probe-points-end$' "$tmpdir/attach.log"

# A client echoing a successful marked worker's full log keeps user output.
cp "$tmpdir/batch.txt" "$state/echoed.batch"
key_a=$(action_field "$tmpdir/batch.txt" marked:ATheory 2)
log_a=$(result_log_hash "$tmpdir/built.result")
cat > "$state/echoed.events" <<EVENTS
{"type":"action","input_key":"$key_a","theory":"marked:ATheory","state":"done","log_sha256":"$log_a"}
{"type":"batch","state":"done"}
EVENTS
HOLBUILD_ECHO_CHILD_LOGS=1 exec_action_client --json build --remote-exec "$coordinator" \
  --remote-only --force=theory --attach echoed ATheory > "$tmpdir/echoed.log" 2>&1 ||
  { cat "$tmpdir/echoed.log" >&2; exit 1; }
require_grep 'holbuild proof-execution user message' "$tmpdir/echoed.log"
require_no_grep 'holbuild proof-executions-v1' "$tmpdir/echoed.log"
require_no_grep 'holbuild proof-execution\\t\|holbuild probe-point\\t' "$tmpdir/echoed.log"
require_no_grep 'holbuild probe-points-end' "$tmpdir/echoed.log"

# The script can finish and save a context before the exporter fails.
cat > "$project/src/ExportFailureScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "ExportFailure";

Theorem export_failure_thm:
  T
Proof
  ACCEPT_TAC TRUTH
QED

val _ = OS.FileSys.mkDir ".hol/objs/ExportFailureTheory.dat";
SML
exec_action_client action-spec --upload --probes-may-follow ExportFailureTheory > "$tmpdir/export-failure.batch"
spec_export_failure=$(action_field "$tmpdir/export-failure.batch" marked:ExportFailureTheory 4)
worker export-failure "$spec_export_failure" --checkout kept
expect_exec_action export-failure 1 "status=failed" "failure=proof"
require_grep 'Is a directory' "$tmpdir/export-failure.log"
require_grep '^holbuild hol-phases holscriptend=' <(log_of export-failure)
require_grep '^context-ref ' "$tmpdir/worker-export-failure/$checked_indexes"/checked-*/current
[[ $(exec_action_phase_ms export-failure keptfilebytes) -gt 0 ]]
[[ $(exec_action_phase_ms export-failure checkpointsaves) -gt 0 ]]
discard_workers export-failure

worker killed "$(action_field "$tmpdir/batch.txt" marked:CTheory 4)"
expect_exec_action killed 3 "status=failed" "failure=internal"
require_grep '^proof-attempt=' "$tmpdir/killed.result"
log_of killed > "$tmpdir/killed-action.log"
require_grep $'^holbuild proof-execution\t.*\tfinished$' "$tmpdir/killed-action.log"
[[ $(grep -c $'^holbuild proof-execution\t.*\tfinished$' "$tmpdir/killed-action.log") == 1 ]]
discard_workers killed

# A stopped child reports completed saves but leaves the accepted index in place.
cache=$tmpdir/worker-built
cwd=$tmpdir/cwd-built
source_file=$project/src/AScript.sml
cp "$source_file" "$tmpdir/first.sml"
edit_spec() {
  local name=$1
  shift
  exec_action_client action-spec --upload --probes-may-follow "$@" ATheory > "$tmpdir/$name.batch"
  action_field "$tmpdir/$name.batch" marked:ATheory 4
}
index=$(printf '%s\n' "$cache/$checked_indexes"/checked-*/current)
cp "$index" "$tmpdir/built.index"
sed -i '/^Theorem /i val before_stop = ();' "$source_file"
sed -n '/^Theorem /,$p' "$project/src/CScript.sml" >> "$source_file"
spec_stopped=$(edit_spec stopped)
run_exec_action_worker stopped "$cache" "$spec_stopped" "$cwd" --checkout kept
expect_exec_action stopped 3 "status=failed" "failure=internal"
cmp "$tmpdir/built.index" "$index"
[[ $(exec_action_phase_ms stopped keptfilebytes) == "$(exec_action_phase_ms built keptfilebytes)" ]]
[[ $(exec_action_phase_ms stopped kepthostbytes) -ge $(exec_action_phase_ms built kepthostbytes) ]]
[[ $(exec_action_phase_ms stopped checkpointsaves) -ge 2 ]]
cp "$tmpdir/first.sml" "$source_file"

# A failed edit leaves a failed step that outlives the following passing edit.
cat >> "$source_file" <<'SML'

val tail_value = 1;
Theorem tail_thm:
  T
Proof
  ALL_TAC >> FAIL_TAC "tail failure"
QED
SML
spec_failure=$(edit_spec edit-fail)
run_exec_action_worker edit-fail "$cache" "$spec_failure" "$cwd" --checkout kept
expect_exec_action edit-fail 1 "status=failed" "failure=proof"
[[ $(exec_action_phase_ms edit-fail checkpointsaves) == 5 ]]
cp "$source_file" "$tmpdir/failed.sml"
failed_point=$(point_generation edit-fail failed)
require_file "$cache/checkpoint-store/$failed_point"
cp "$cache/checkpoint-store/$failed_point" "$tmpdir/failed.gen"

replace_once "$source_file" 'FAIL_TAC "tail failure"' 'ACCEPT_TAC TRUTH'
spec_pass=$(edit_spec edit-pass)
spec_strict_resume=$(edit_spec strict-resume --tactic-timeout 1)
spec_heavy_resume=$(edit_spec heavy-resume --heavy-tactic-timeout 1)
check_record() {
  local deps_key
  deps_key=$(block_of "$2" | awk -F '\t' 'NR == 1 {for (i = 1; i <= NF; i++) if ($i ~ /^deps=/) print substr($i, 6)}')
  HOLBUILD_CACHE=${3:-$cache} CHECKED_TEST_DIR=$tmpdir CHECKED_SPEC_FAILURE=$spec_failure CHECKED_SPEC_PASS=$spec_pass \
    CHECKED_DEPS_KEY=$deps_key CHECKED_SPEC_STRICT=$spec_strict_resume CHECKED_SPEC_HEAVY=$spec_heavy_resume \
    CHECKED_PARENT=$(sha1sum "$HOLDIR/src/boss/.hol/objs/holTheory.dat" | cut -d' ' -f1) \
    CHECKED_HOLDIR=$HOLDIR CHECKED_VERDICT=$1 poly --script "$SCRIPT_DIR/checked.sml"
}
continuation_cache=$tmpdir/continuation-cache
link_hol_toolchain_cache "$continuation_cache"
cp -al "$cache/checkpoint-store" "$continuation_cache/"
check_record failed edit-fail "$continuation_cache"
require_grep "^source=$(sha256sum "$tmpdir/failed.sml" | cut -d' ' -f1)$" "$index"
run_exec_action_worker edit-pass "$cache" "$spec_pass" "$cwd" --checkout kept
expect_exec_action edit-pass 0 "status=built"
cmp "$tmpdir/failed.gen" "$cache/checkpoint-store/$failed_point"
require_grep "^source=$(sha256sum "$source_file" | cut -d' ' -f1)$" "$index"
pass_family=$(sed -n 's/^family=//p' "$index")
point_file=${failed_point##*/}
carried_point=$cache/checkpoint-store/$pass_family/$point_file
cmp <(sed '/^state /d' "$tmpdir/failed.gen") <(sed '/^state /d' "$carried_point")
[[ $(grep -c '^state ' "$tmpdir/failed.gen") == "$(grep -c '^state ' "$carried_point")" ]]
require_grep '^failed-step ' "$index"

file_bytes=$(exec_action_phase_ms edit-pass keptfilebytes)
host_bytes=$(exec_action_phase_ms edit-pass kepthostbytes)
saves=$(exec_action_phase_ms edit-pass checkpointsaves)
(( file_bytes > 0 && host_bytes > file_bytes && saves == 4 ))

index=$(printf '%s\n' "$cache/$checked_indexes"/checked-*/current)
before_family=$(sed -n 's/^family=//p' "$index")
context_prefix=$(awk '$1 == "context-ref" {print $5; exit}' "$index")
printf '\nval edit_after_saved_contexts = ();\n' >> "$source_file"
spec_pass=$(edit_spec carried --checkpoint-seconds=3600)
HOLBUILD_CHECKPOINT_EVERY_CONTEXT=0 run_exec_action_worker carried "$cache" "$spec_pass" "$cwd" --checkout kept
expect_exec_action carried 0 "status=built"
# The preload and probe point are new. No theorem context was saved.
[[ $(exec_action_phase_ms carried checkpointsaves) == 2 ]]
after_family=$(sed -n 's/^family=//p' "$index")
[[ $before_family != "$after_family" && -n "$context_prefix" ]]
context_blob=$(awk -v prefix="$context_prefix" '$1 == "context-ref" && $5 == prefix {print $6; exit}' "$index")
[[ -n $context_blob ]]
require_file "$cache/checkpoint-store/$after_family/$context_blob"
check_record passed carried

printf '\nval check_only_edit = ();\n' >> "$source_file"
exec_action_client action-spec --upload --probes-may-follow --check-only ATheory > "$tmpdir/check-only.batch"
spec_check_only=$(action_field "$tmpdir/check-only.batch" marked:ATheory 4)
run_exec_action_worker check-only "$cache" "$spec_check_only" "$cwd" --checkout check-only
expect_exec_action check-only 0 "status=built"
check_record check-only check-only

# Eviction can leave the index after its states are gone. Rechecking the
# same text recreates the family for probe points, with no new contexts.
index=$(printf '%s\n' "$cache/$checked_indexes"/checked-*/current)
family=$(sed -n 's/^family=//p' "$index")
cp "$index" "$tmpdir/before-eviction.index"
rm -r "$cache/checkpoint-store/$family"
spec_evicted=$(edit_spec evicted --check-only --checkpoint-seconds=3600)
HOLBUILD_CHECKPOINT_EVERY_CONTEXT=0 run_exec_action_worker evicted "$cache" "$spec_evicted" "$cwd" --checkout check-only
expect_exec_action evicted 0 "status=built"
[[ $(sed -n 's/^family=//p' "$index") == "$family" ]]
[[ $(sed -n 's/^run=//p' "$index") != "$(sed -n 's/^run=//p' "$tmpdir/before-eviction.index")" ]]
require_no_grep '^context-ref ' "$index"

# A child can pass before the worker rejects the result's required log.
cp "$index" "$tmpdir/accepted.index"
printf '\nval rejected_edit = ();\n' >> "$source_file"
spec_rejected=$(edit_spec rejected)
printf 'holbuild probe-points:' > "$control/cas-put-reject-text"
HOLBUILD_TEST_CACHE_RETRY_DELAYS= run_exec_action_worker rejected "$cache" "$spec_rejected" "$cwd" --checkout check-only
rm "$control/cas-put-reject-text"
expect_exec_action rejected 3 "status=failed" "failure=unavailable"
require_grep 'could not upload the required build log' "$tmpdir/rejected.log"
cmp "$tmpdir/accepted.index" "$index"

# An unwritable declaration sidecar leaves the script verdict and probe
# footer intact, and keeps the previous complete index.
cat >> "$source_file" <<'SML'
val _ =
  let
    val config = TextIO.openIn ".holbuild/probe-points"
    val lines = String.tokens (fn c => c = #"\n") (TextIO.inputAll config)
    val _ = TextIO.closeIn config
    val points_dir = String.extract (valOf (List.find (String.isPrefix "points_dir=") lines), 11, NONE)
    val path = OS.Path.concat (points_dir, "declarations")
  in
    OS.FileSys.remove path;
    OS.FileSys.mkDir path
  end;
Theorem final_hole:
  T
Proof
  cheat
QED
SML
spec_unwritable=$(edit_spec unwritable --check-only)
run_exec_action_worker unwritable "$cache" "$spec_unwritable" "$cwd" --checkout check-only
expect_exec_action unwritable 0 "status=built"
block_of unwritable > "$tmpdir/unwritable.points"
[[ $(grep -c $'^holbuild probe-point\t.*\tstate=saved\t' "$tmpdir/unwritable.points") == 2 ]]
cmp "$tmpdir/accepted.index" "$index"
evicted_bytes=$(exec_action_phase_ms evicted keptfilebytes)
[[ "$evicted_bytes" -gt 0 && $(exec_action_phase_ms unwritable keptfilebytes) == "$evicted_bytes" ]]

# A marked dependent records the accepted remote parent's normalized HOL hash.
write_action_theorem "$project" P bool p_thm 'ACCEPT_TAC TRUTH'
cat >> "$project/src/PScript.sml" <<'SML'
val _ = save_thm ("p" ^ LargeInt.toString (Time.toMicroseconds (Time.now ())), TRUTH);
SML
write_action_theorem "$project" D P d_thm 'cheat'
exec_action_client action-spec --upload --probes-may-follow PTheory > "$tmpdir/parent.batch"
spec_p=$(action_field "$tmpdir/parent.batch" marked:PTheory 4)
dependent_spec() {
  exec_action_client action-spec --upload --probes-may-follow --check-only "$@" DTheory > "$tmpdir/dependent.batch"
  action_field "$tmpdir/dependent.batch" marked:DTheory 4
}
spec_d=$(dependent_spec)
run_exec_action_worker parent "$cache" "$spec_p" "$cwd"
expect_exec_action parent 0 "status=built"
run_exec_action_worker dependent "$cache" "$spec_d" "$cwd" --checkout parent-check
expect_exec_action dependent 0 "status=built"
CHECKED_REMOTE=$remote_url CHECKED_DEPENDENT_SPEC=$spec_d check_record parent-check dependent

# Give the reused generation a stale captured parent as if another worker
# input had won publication. The current child loads the accepted parent.
dependent_point=$(point_generation dependent hole)
dependent_index=$(grep -lFx "family=${dependent_point%%/*}" "$cache/$checked_indexes"/checked-*/current)
dependent_generation=$cache/checkpoint-store/$dependent_point
require_grep '^parent P [0-9a-f]\{40\}$' "$dependent_generation"
cp "$dependent_index" "$tmpdir/dependent.index"
sed -i "s/^parent P .*/parent P $(printf '%040d' 0)/" "$dependent_generation"
cp "$dependent_generation" "$tmpdir/stale.gen"
run_exec_action_worker dependent-reused "$cache" "$spec_d" "$cwd" --checkout parent-check
expect_exec_action dependent-reused 0 "status=built"
[[ $(point_generation dependent-reused hole) == "$dependent_point" ]]
cmp "$tmpdir/stale.gen" "$dependent_generation"
cmp "$tmpdir/dependent.index" "$dependent_index"

# Replace P after D has loaded the old theory and reached its first failing
# declaration. This failure leaves no saved probe point.
cat > "$project/src/DScript.sml" <<'SML'
Theory D
Ancestors P

Definition bad_def:
  bad x = x x
End
SML
spec_bad_definition=$(dependent_spec)
p_key=$(action_field "$tmpdir/parent.batch" marked:PTheory 2)
p_cache_key=$(exec_action_cache_key "$p_key")
p_entry=$tmpdir/remote/ac/$p_cache_key
mv "$p_entry" "$tmpdir/original-p"
worker replacement-parent "$spec_p"
expect_exec_action replacement-parent 0 "status=built"
mv "$p_entry" "$tmpdir/replacement-p"
if cmp -s "$tmpdir/original-p" "$tmpdir/replacement-p"; then
  echo "the replacement parent must have different outputs" >&2
  exit 1
fi
cp "$tmpdir/original-p" "$p_entry"
rm -f "$control/cas-put-count" "$control/no-cache-gets"
touch "$control/cas-put-enable"
(cd "$cwd" && exec_action_worker stale-declaration "$cache" "$spec_bad_definition" --checkout parent-check) &
stale_pid=$!
if ! wait_for_exec_action_marker "$control/cas-put-count" "$stale_pid"; then
  touch "$control/cas-put-release"
  wait "$stale_pid" || true
  cat "$tmpdir/stale-declaration.log" >&2
  exit 1
fi
mv "$tmpdir/replacement-p" "$p_entry"
touch "$control/cas-put-release"
worker_status=0
wait "$stale_pid" || worker_status=$?
rm "$control/cas-put-enable" "$control/cas-put-release"
mv "$tmpdir/original-p" "$p_entry"
expect_exec_action stale-declaration 1 "status=failed" "failure=proof"
[[ -z $(block_of stale-declaration) ]]
require_grep "^$p_cache_key$" "$control/no-cache-gets"
cmp "$tmpdir/dependent.index" "$dependent_index"
dependent_bytes=$(exec_action_phase_ms dependent keptfilebytes)
[[ "$dependent_bytes" -gt 0 && $(exec_action_phase_ms stale-declaration keptfilebytes) == "$dependent_bytes" ]]

# A probe-only failure can still save a point. It cannot satisfy a later
# request for a continuation of that same point.
write_action_theorem "$project" D P d_thm 'ALL_TAC >> FAIL_TAC "no continuation with checkpoints skipped"'
spec_probe_only=$(dependent_spec --skip-checkpoints)
run_exec_action_worker probe-only "$cache" "$spec_probe_only" "$cwd" --checkout parent-check
expect_exec_action probe-only 1 "status=failed" "failure=proof"
probe_only_point=$(point_generation probe-only failed)
require_grep '^continuation=false$' "$cache/checkpoint-store/$probe_only_point"
require_grep '^failed-point ' "$dependent_index"
require_no_grep '^failed-step ' "$dependent_index"
spec_continuable=$(dependent_spec)
run_exec_action_worker continuable "$cache" "$spec_continuable" "$cwd" --checkout parent-check
expect_exec_action continuable 1 "status=failed" "failure=proof"
continuable_point=$(point_generation continuable failed)
[[ ${probe_only_point%%.*} == "${continuable_point%%.*}" && $probe_only_point != "$continuable_point" ]]
require_grep '^continuation=true$' "$cache/checkpoint-store/$continuable_point"
require_grep '^failed-step ' "$dependent_index"
require_no_grep '^failed-point ' "$dependent_index"

# The same failed step receives a new generation once a tighter budget is used.
spec_unlimited=$(dependent_spec --tactic-timeout 0)
run_exec_action_worker unlimited "$cache" "$spec_unlimited" "$cwd" --checkout parent-check
expect_exec_action unlimited 1 "status=failed" "failure=proof"
unlimited_point=$(point_generation unlimited failed)
require_grep '^proof_timeout=none$' "$cache/checkpoint-store/$unlimited_point"
require_grep '^failed-step none:none ' "$dependent_index"
spec_strict=$(dependent_spec --tactic-timeout 1)
run_exec_action_worker strict "$cache" "$spec_strict" "$cwd" --checkout parent-check
expect_exec_action strict 1 "status=failed" "failure=proof"
strict_point=$(point_generation strict failed)
[[ ${unlimited_point%%.*} == "${strict_point%%.*}" && $unlimited_point != "$strict_point" ]]
require_grep '^proof_timeout=1\.0$' "$cache/checkpoint-store/$strict_point"
require_grep '^failed-step 1\.0:2\.0 ' "$dependent_index"

# A local theorem with the same safe name shares the failed-prefix path.
cat > "$project/src/DScript.sml" <<'SML'
Theory D
Ancestors P

local
Theorem same_name:
  T
Proof
  ACCEPT_TAC TRUTH
QED
in
val _ = ();
end

Theorem same_name:
  T
Proof
  ALL_TAC >> FAIL_TAC "one failed prefix"
QED
SML
spec_alias=$(dependent_spec)
run_exec_action_worker alias "$cache" "$spec_alias" "$cwd" --checkout parent-check
expect_exec_action alias 1 "status=failed" "failure=proof"
# The dependency heap was restored. Count the new failed-step point and failed prefix.
[[ $(exec_action_phase_ms alias resdepsn) == 1 ]]
[[ $(exec_action_phase_ms alias checkpointsaves) == 2 ]]

# A marked check-only failure keeps its context on this host and shares only
# the standalone failed prefix, even with early answers requested.
write_action_theorem "$project" D P prior 'ACCEPT_TAC TRUTH'
cat >> "$project/src/DScript.sml" <<'SML'
Theorem later:
  T
Proof
  ALL_TAC >> FAIL_TAC "marked check-only failure"
QED
SML
spec_check_only_failure=$(dependent_spec --checkpoint-seconds 0)
publish_pause=$tmpdir/standalone-publish
mkdir "$publish_pause"
shared_states() { { grep -rEl '^holbuild-shared-(heap|checkpoint)-v1$' "$tmpdir/remote/ac" || true; } | LC_ALL=C sort; }
shared_before=$(shared_states)
(cd "$cwd" && HOLBUILD_TEST_PUBLISH_PAUSE=$publish_pause \
  exec_action_worker marked-check-only-failure "$cache" "$spec_check_only_failure" \
    --checkout parent-check --share-heaps --answer-before-upload) &
publish_pid=$!
if ! wait_for_exec_action_marker "$publish_pause/reached" "$publish_pid"; then
  cat "$tmpdir/marked-check-only-failure.log" >&2
  exit 1
fi
require_grep '^publication=pending$' "$tmpdir/marked-check-only-failure.result"
require_no_grep '^publication-scope=' "$tmpdir/marked-check-only-failure.result"
[[ -z $(grep -rl '^holbuild-shared-failed-prefix-v1$' "$tmpdir/remote/ac") ]]
touch "$publish_pause/release"
worker_status=0
wait "$publish_pid" || worker_status=$?
publish_pid=""
expect_exec_action marked-check-only-failure 1 "status=failed" "failure=proof"
require_grep '^ok$' "$tmpdir/marked-check-only-failure.result.published"
require_grep "^source=$(sha256sum "$project/src/DScript.sml" | cut -d' ' -f1)$" "$dependent_index"
require_grep '^context-ref ' "$dependent_index"
file_family=$cache/checkpoint-store/$(sed -n 's/^family=//p' "$dependent_index")
heap_key=$(sed -n 's/^holbuild shared-heap publish .* heap=\([0-9a-f]*\) result=pending-standalone .*/\1/p' "$tmpdir/marked-check-only-failure.log")
require_grep "^heap_key=$heap_key$" "$dependent_index"
preload=$cache/checkpoint-store/probe-deps-$heap_key/deps_loaded.save
require_file "$preload"
# The host-only toolchain identity sidecars are counted in kepthostbytes.
file_bytes=$(find "$file_family" "$preload" -type f ! -name '*.toolchain' -printf '%D %i %s\n' |
  sort -u | awk '{bytes += $3} END {printf "%.0f\n", bytes}')
[[ $(exec_action_phase_ms marked-check-only-failure keptfilebytes) == "$file_bytes" ]]
standalone=$(grep -rl '^holbuild-shared-failed-prefix-v1$' "$tmpdir/remote/ac")
diff -u <(printf '%s\n' leaf 'sidecar .meta' 'sidecar .ok' 'sidecar .prefix') \
  <(awk '/^blob=/ {if ($2 == "leaf") print $2; else print $2, $3}' "$standalone" | sort)
[[ $(shared_states) == "$shared_before" ]]

# The host store only retains dependency heaps that match the preload capture.
pause_failed_worker() {
  local name=$1 cache=$2 cwd=$3 spec=$4
  shift 4
  pause_dir=$tmpdir/$name-pause
  mkdir "$pause_dir"
  (cd "$cwd" && HOLBUILD_TEST_SHARE_PAUSE=$pause_dir \
    exec_action_worker "$name" "$cache" "$spec" "$@") &
  publish_pid=$!
  if ! wait_for_exec_action_marker "$pause_dir/reached" "$publish_pid"; then
    cat "$tmpdir/$name.log" >&2
    exit 1
  fi
}
finish_failed_worker() {
  touch "$pause_dir/release"
  worker_status=0
  wait "$publish_pid" || worker_status=$?
  publish_pid=""
  expect_exec_action "$1" 1 "status=failed" "failure=proof"
}
damage_cache=$tmpdir/worker-damaged-preload
damage_cwd=$tmpdir/cwd-damaged-preload
link_hol_toolchain_cache "$damage_cache"
mkdir "$damage_cwd"
pause_failed_worker damaged-preload "$damage_cache" "$damage_cwd" "$spec_check_only_failure" \
  --checkout parent-check --share-deps-heap
[[ -n $(find "$damage_cache/checkpoints" -name '*context*.save' -type f) ]]
damaged=$(find "$damage_cache/checkpoints" -name deps_loaded.save -type f)
require_file "$damaged"
printf 'fixture corruption\n' >> "$damaged"
finish_failed_worker damaged-preload
require_grep 'not retaining the deps-loaded heap' "$tmpdir/damaged-preload.log"
[[ -z $(find "$damage_cache/checkpoint-store" -path '*/probe-deps-*/deps_loaded.save') ]]
[[ -z $(find "$damage_cache/checkpoint-store" -path '*/checked-*/current') ]]
discard_workers damaged-preload

# Removing all declarations still records the accepted marked check.
cat > "$project/src/DScript.sml" <<'SML'
(* No declarations. *)
SML
spec_empty=$(dependent_spec)
run_exec_action_worker empty "$cache" "$spec_empty" "$cwd" --checkout parent-check
expect_exec_action empty 0 "status=built"
require_grep "^source=$(sha256sum "$project/src/DScript.sml" | cut -d' ' -f1)$" "$dependent_index"
require_no_grep '^declaration ' "$dependent_index"
require_no_grep '^context-ref ' "$dependent_index"

# On a cold worker the preload is the only save. The next edit can load it.
cleanup_pids TERM "$coordinator_pid"
state=$tmpdir/retained-coordinator
mkdir -p "$state" "$tmpdir/cwd-empty-cold"
link_hol_toolchain_cache "$tmpdir/worker-empty-cold"
cat > "$tmpdir/run-retained-batch" <<SH
#!/usr/bin/env bash
set -euo pipefail
cd "$tmpdir/cwd-empty-cold"
while read -r key spec; do
  HOLBUILD_CACHE="$tmpdir/worker-empty-cold" "$HOLBUILD_BIN" --remote-cache "$remote_url" \
    exec-action "\$spec" --cache-limit-gb 1000 --checkout parent-check --result "$state/result-\$key"
done < <(awk '\$1 == "action" { print \$2, \$4 }' "\$1")
SH
chmod +x "$tmpdir/run-retained-batch"
start_stub_coordinator "$state" "$tmpdir/run-retained-batch"
marked_check_record() (
  cd "$project"
  export HOLBUILD_COMMAND_RECORD="$tmpdir/$1.json" HOLBUILD_COMMAND_RECORD_PID="$BASHPID"
  exec "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --remote-cache "$remote_url" build --remote-exec "$coordinator" \
    --remote-only --probes-may-follow --check-only DTheory
)
marked_check_record empty-cold
heap_bytes=$(stat -c %s "$tmpdir"/worker-empty-cold/checkpoint-store/probe-deps-*/deps_loaded.save)
printf '\n(* Another comment. *)\n' >> "$project/src/DScript.sml"
marked_check_record empty-reused
python3 - "$tmpdir" "$heap_bytes" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
heap_bytes = int(sys.argv[2])
for name, saves in (("empty-cold", 1), ("empty-reused", 0)):
    record = json.loads((root / f"{name}.json").read_text())
    [result] = [entry["action"] for entry in record["fleet_actions"] if entry["observation"] == "result"]
    timings = result["timings"]
    assert 0 < heap_bytes == timings["keptfilebytes"], timings
    assert timings["kepthostbytes"] >= heap_bytes, timings
    assert timings["checkpointsaves"] == saves, timings
    if saves == 0:
        assert timings["resdepsn"] == 1, timings
PY

# Incomplete evidence for a new cone preserves the old index and its own heap.
empty_cache=$tmpdir/worker-empty-cold
empty_index=$(printf '%s\n' "$empty_cache/$checked_indexes"/checked-*/current)
cp "$empty_index" "$tmpdir/empty.index"
old_deps=$(sed -n 's/^deps_key=//p' "$empty_index")
rmdir "$empty_cache/checkpoint-store/$(sed -n 's/^family=//p' "$empty_index")"
pause_failed_worker rejected-cone "$empty_cache" "$tmpdir/cwd-empty-cold" "$spec_check_only_failure" --checkout parent-check
evidence=$(find "$empty_cache/checkpoints" -name declarations -type f)
require_file "$evidence"
rm "$evidence"
finish_failed_worker rejected-cone
new_deps=$(block_of rejected-cone | sed -n 's/.*\tdeps=\([0-9a-f]*\)\t.*/\1/p')
[[ -n $new_deps && $old_deps != "$new_deps" ]]
cmp "$tmpdir/empty.index" "$empty_index"
[[ $(exec_action_phase_ms rejected-cone keptfilebytes) == "$heap_bytes" ]]
cleanup_pids TERM "$coordinator_pid"
coordinator_pid=""
discard_workers empty-cold

# The first marked check keeps a shared preload even when it saves no context.
for share in share-heaps share-deps-heap; do
  write_action_theorem "$project" D P d_thm 'ACCEPT_TAC TRUTH'
  printf '(* Seed for %s. *)\n' "$share" >> "$project/src/DScript.sml"
  exec_action_client action-spec --upload DTheory > "$tmpdir/$share-seed.batch"
  seed_spec=$(action_field "$tmpdir/$share-seed.batch" marked:DTheory 4)
  seed=$share-seed
  worker "$seed" "$seed_spec" --share-deps-heap
  expect_exec_action "$seed" 0 "status=built"
  seed_cache=$tmpdir/worker-$seed
  seed_cwd=$tmpdir/cwd-$seed
  kept_store=$seed_cache/checkpoint-store
  mv "$kept_store" "$tmpdir/$seed-store"
  if [[ $share == share-deps-heap && -w /dev/shm && $(stat -c %d /dev/shm) != $(stat -c %d "$tmpdir") ]]; then
    other_fs=$(mktemp -d /dev/shm/holbuild-marked-heaps.XXXXXX)
    ln -s "$other_fs" "$kept_store"
    kept_store=$other_fs
  fi

  printf 'Theory D\nAncestors P\n(* First %s check. *)\n' "$share" > "$project/src/DScript.sml"
  restored_spec=$(dependent_spec)
  run_exec_action_worker "$share" "$seed_cache" "$restored_spec" "$seed_cwd" --checkout shared-preload "--$share"
  expect_exec_action "$share" 0 "status=built"
  require_grep 'restored shared deps-loaded heap' "$tmpdir/$share.log"
  if [[ $kept_store == "$other_fs" ]]; then
    require_grep 'linking its states symbolically' "$tmpdir/$share.log"
  fi
  [[ $(exec_action_phase_ms "$share" resdepsn) == 1 ]]
  [[ $(exec_action_phase_ms "$share" checkpointsaves) == 0 ]]
  shared_index=$(printf '%s\n' "$seed_cache/$checked_indexes"/checked-*/current)
  require_file "$shared_index"
  require_no_grep '^context-ref ' "$shared_index"
  shared_preload=$kept_store/$(sed -n 's/^preload_family=//p' "$shared_index")/deps_loaded.save
  require_file "$shared_preload"
  shared_bytes=$(stat -c %s "$shared_preload")
  [[ "$shared_bytes" -gt 0 && $(exec_action_phase_ms "$share" keptfilebytes) == "$shared_bytes" ]]

done

# The retained preload can be reused with sharing disabled, including when
# the checkpoint store is on a separate filesystem.
printf '(* Reuse with sharing off. *)\n' >> "$project/src/DScript.sml"
reused_spec=$(dependent_spec)
run_exec_action_worker shared-reused "$seed_cache" "$reused_spec" "$seed_cwd" --checkout shared-preload
expect_exec_action shared-reused 0 "status=built"
[[ $(exec_action_phase_ms shared-reused resdepsn) == 1 ]]
[[ $(exec_action_phase_ms shared-reused checkpointsaves) == 0 ]]
[[ $(exec_action_phase_ms shared-reused keptfilebytes) == "$shared_bytes" ]]

# A standalone prefix written while using a shared heap is still discoverable.
mv "$seed_cache" "$tmpdir/shared-prefix-seed-worker"
link_hol_toolchain_cache "$seed_cache"
write_action_theorem "$project" D P shared_preload_prefix 'ALL_TAC >> FAIL_TAC "shared preload prefix"'
shared_failure_spec=$(dependent_spec --checkpoint-seconds 0)
run_exec_action_worker shared-prefix-failure "$seed_cache" "$shared_failure_spec" "$seed_cwd" \
  --checkout shared-prefix --share-heaps
expect_exec_action shared-prefix-failure 1 "status=failed" "failure=proof"
[[ $(exec_action_phase_ms shared-prefix-failure resdepsn) == 1 ]]
require_grep 'checkpoints=1$' "$tmpdir/shared-prefix-failure.log"
prefix_manifest=$(grep -l ' leaf .*/shared_preload_prefix_failed_prefix.save$' "$tmpdir"/remote/ac/*)
require_file "$prefix_manifest"
mv "$seed_cache" "$tmpdir/shared-prefix-failed-worker"
link_hol_toolchain_cache "$seed_cache"
replace_once "$project/src/DScript.sml" 'FAIL_TAC "shared preload prefix"' 'ACCEPT_TAC TRUTH'
exec_action_client action-spec --upload --check-only --checkpoint-seconds 0 DTheory > "$tmpdir/shared-prefix-heap.batch"
heap_only_spec=$(action_field "$tmpdir/shared-prefix-heap.batch" marked:DTheory 4)
run_exec_action_worker shared-prefix-heap "$seed_cache" "$heap_only_spec" "$seed_cwd" --share-heaps
expect_exec_action shared-prefix-heap 0 "status=built"
[[ $(exec_action_phase_ms shared-prefix-heap resdepsn) == 1 ]]
require_no_grep 'restored shared standalone failed_prefix checkpoint' "$tmpdir/shared-prefix-heap.log"
prefix_heap=$(sed -n 's/^holbuild shared-heap lookup .* heap=\([0-9a-f]*\) result=hit$/\1/p' "$tmpdir/shared-prefix-heap.log")
[[ -n "$prefix_heap" ]]
rm "$tmpdir/remote/ac/$(exec_action_cache_key "$prefix_heap")"
mv "$seed_cache" "$tmpdir/shared-prefix-heap-worker"
link_hol_toolchain_cache "$seed_cache"
exec_action_client action-spec --upload --checkpoint-seconds 0 DTheory > "$tmpdir/shared-prefix-resume.batch"
shared_resume_spec=$(action_field "$tmpdir/shared-prefix-resume.batch" marked:DTheory 4)
run_exec_action_worker shared-prefix-resume "$seed_cache" "$shared_resume_spec" "$seed_cwd" --share-heaps
expect_exec_action shared-prefix-resume 0 "status=built"
[[ $(exec_action_phase_ms shared-prefix-resume resfpn) == 1 ]]
require_grep 'restored shared standalone failed_prefix checkpoint' "$tmpdir/shared-prefix-resume.log"
discard_workers share-heaps-seed share-deps-heap-seed
for directory in "$tmpdir"/{share-heaps-seed-store,share-deps-heap-seed-store,shared-prefix-seed-worker,shared-prefix-failed-worker,shared-prefix-heap-worker}; do
  cleanup_temp_dir "$directory" 0
done
if [[ -n "$other_fs" ]]; then
  cleanup_temp_dir "$other_fs" 0
  other_fs=""
fi

# A partial staged sidecar must never become an immutable generation.
write_action_theorem "$project" D P d_thm 'cheat'
cat >> "$project/src/DScript.sml" <<'SML'
val _ =
  let
    val config = TextIO.openIn ".holbuild/probe-points"
    val lines = String.tokens (fn c => c = #"\n") (TextIO.inputAll config)
    val _ = TextIO.closeIn config
    val prefix = "points_dir="
    val dir = String.extract (valOf (List.find (String.isPrefix prefix) lines), size prefix, NONE)
    val entries = OS.FileSys.openDir dir
    fun find () =
      case OS.FileSys.readDir entries of
          SOME file => if String.isSuffix ".point" file then file else find ()
        | NONE => raise Fail "no staged probe point"
    val path = OS.Path.concat (dir, find ())
    val _ = OS.FileSys.closeDir entries
    val out = TextIO.openOut path
  in
    TextIO.output (out, "continuati");
    TextIO.closeOut out
  end;
SML
find "$cache/checkpoint-store" -name '*.gen' | LC_ALL=C sort > "$tmpdir/before.gen"
spec_truncated=$(dependent_spec)
run_exec_action_worker truncated "$cache" "$spec_truncated" "$cwd" --checkout parent-check
expect_exec_action truncated 3 "status=failed" "failure=internal"
require_grep 'incomplete probe point metadata' "$tmpdir/truncated.log"
[[ $(exec_action_phase_ms truncated checkpointsaves) -gt 0 ]]
find "$cache/checkpoint-store" -name '*.gen' | LC_ALL=C sort > "$tmpdir/after.gen"
cmp "$tmpdir/before.gen" "$tmpdir/after.gen"
discard_workers built
cleanup_temp_dir "$continuation_cache" 0

# Returning to already cached text advances the same checkout without a new save.
worker cache-cycle-a "$spec_cached_check" --checkout rewind
expect_exec_action cache-cycle-a 0 "status=cached"
cp "$tmpdir/first.sml" "$source_file"
printf '\nval cache_cycle_b = ();\n' >> "$source_file"
spec_cache_cycle_b=$(edit_spec cache-cycle-b --check-only --checkpoint-seconds 0)
rewind_cache=$tmpdir/worker-cache-cycle-a
rewind_cwd=$tmpdir/cwd-cache-cycle-a
run_exec_action_worker cache-cycle-b "$rewind_cache" "$spec_cache_cycle_b" "$rewind_cwd" --checkout rewind
expect_exec_action cache-cycle-b 0 "status=built"
rewind_index=$(printf '%s\n' "$rewind_cache/$checked_indexes"/checked-*/current)
require_grep "^source=$(sha256sum "$source_file" | cut -d' ' -f1)$" "$rewind_index"
run_exec_action_worker cache-cycle-return "$rewind_cache" "$spec_a" "$rewind_cwd" --checkout rewind
expect_exec_action cache-cycle-return 0 "status=cached"
[[ $(exec_action_phase_ms cache-cycle-return checkpointsaves) == 0 ]]
require_grep "^source=$(sha256sum "$tmpdir/first.sml" | cut -d' ' -f1)$" "$rewind_index"
require_grep '^context-ref ' "$rewind_index"
assert_cached_spec "$rewind_cache" rewind "$spec_a"

# Another checkout can recreate the family without the original checkout's states.
rewind_family=$rewind_cache/checkpoint-store/$(sed -n 's/^family=//p' "$rewind_index")
mv "$rewind_family" "$tmpdir/cached-evicted-family"
run_exec_action_worker cached-recreated "$rewind_cache" "$spec_a" "$rewind_cwd" --checkout recreated
expect_exec_action cached-recreated 0 "status=cached"
[[ -d "$rewind_family" ]]
run_exec_action_worker cached-evicted "$rewind_cache" "$spec_cached_check" "$rewind_cwd" --checkout rewind
expect_exec_action cached-evicted 0 "status=cached"
[[ $(exec_action_phase_ms cached-evicted checkpointsaves) == 0 ]]
require_no_grep '^context-ref ' "$rewind_index"
assert_cached_spec "$rewind_cache" rewind "$spec_cached_check"
