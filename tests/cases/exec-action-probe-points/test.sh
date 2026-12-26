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

log_of() { cat "$tmpdir/remote/cas/$(result_log_hash "$tmpdir/$1.result")"; }
block_of() { log_of "$1" | awk '/^holbuild probe-points:$/ {b = 1; buf = ""; next} /^holbuild probe-points-end$/ {if (b) last = buf; b = 0; next} b {buf = buf $0 "\n"} END {printf "%s", last}'; }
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
  if [[ $mode == ordinary ]]; then
    require_no_grep '^toolchain-exact=' "$tmpdir/location-$mode.result"
    [[ ! -e $tmpdir/location-$mode.result.prepare ]]
  fi
  require_grep '^script-lines: 101,101,200,0$' <(log_of "location-$mode")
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

# The producer and the cold call worker have the same absolute checkpoint
# store path on the fleet. Rotate the stores to keep their contents separate.
call_store=$tmpdir/worker-built/checkpoint-store
mv "$call_store" "$tmpdir/built-checkpoint-store"
mkdir "$call_store"
for name in failed replay passing; do
  mkdir "$tmpdir/worker-$name"
  ln -s "$call_store" "$tmpdir/worker-$name/checkpoint-store"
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

Theorem earlier_hole:
  T
Proof
  cheat
QED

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

cat > "$project/src/RecallInputLib.sig" <<'SML'
signature RecallInputLib = sig val path : string option end
SML
cat > "$project/src/RecallInputLib.sml" <<'SML'
structure RecallInputLib :> RecallInputLib =
struct
  val path = OS.Process.getEnv "HOLBUILD_SCRATCH_INPUT"
end
SML
cat > "$project/src/RecallScript.sml" <<'SML'
Theory Recall
Ancestors A
Libs RecallInputLib

val recall_input = RecallInputLib.path

Theorem recall:
  T
Proof
  cheat
QED

val _ = case recall_input of
    NONE => ()
  | SOME path =>
      if isSome (OS.Process.getEnv "HOLBUILD_CALL_ENTRY") orelse OS.FileSys.access (path, []) then
        let val input = TextIO.openIn path
            val contents = TextIO.inputAll input before TextIO.closeIn input
        in if contents = "recall input" then print ("recall scratch: " ^ path ^ "\n")
           else raise Fail "wrong recall input" end
      else ()

val _ = if OS.Process.getEnv "HOLBUILD_CALL_ENTRY" = SOME "FleetTest.nearest"
        then raise Fail "replay started before the nearest state" else ()

Theorem recall_nearer:
  T
Proof
  cheat
QED

Theorem recall_after:
  T
Proof
  simp[]
QED
SML
exec_action_client action-spec --upload --check-only --probes-may-follow RecallTheory > "$tmpdir/retained.batch"
spec_retained=$(action_field "$tmpdir/retained.batch" marked:RecallTheory 4)
HOLBUILD_PROBE_LEASE=b0928cb2-9fbd-43ee-8621-c113732595bc worker retained "$spec_retained" --checkout kept
expect_exec_action retained 0 "status=built"
printf '%s\n' "$(block_of retained)" > "$tmpdir/retained.handles"
printf 'recall input' > "$tmpdir/recall-input"
exec_action_client action-spec --upload --check-only --probes-may-follow \
  --scratch-input "$tmpdir/recall-input" RecallTheory > "$tmpdir/retained-scratch.batch"
spec_retained_scratch=$(action_field "$tmpdir/retained-scratch.batch" marked:RecallTheory 4)
HOLBUILD_PROBE_LEASE=43f2fe1c-5963-4dc0-b1be-017cbcd60f8a worker retained-scratch "$spec_retained_scratch" --checkout kept
expect_exec_action retained-scratch 0 "status=built"
printf '%s\n' "$(block_of retained-scratch)" > "$tmpdir/retained-scratch.handles"
log_of retained-scratch | sed -n 's/^recall scratch: //p' > "$tmpdir/retained-scratch.path"

exec_action_client action-spec --upload --probes-may-follow \
  --scratch-input "$tmpdir/recall-input" RecallTheory > "$tmpdir/built-scratch.batch"
spec_built_scratch=$(action_field "$tmpdir/built-scratch.batch" marked:RecallTheory 4)
HOLBUILD_PROBE_LEASE=122123cd-b710-4862-8798-465e5a3a3bf1 worker built-scratch "$spec_built_scratch" \
  --checkout kept --share-deps-heap
expect_exec_action built-scratch 0 "status=built"
printf '%s\n' "$(block_of built-scratch)" > "$tmpdir/built-scratch.handles"
built_scratch_path=$(log_of built-scratch | sed -n 's/^recall scratch: //p')
[[ -n $built_scratch_path && ! -e $built_scratch_path ]]
require_no_grep '^preload_family=' "$tmpdir/worker-built-scratch/$checked_indexes"/checked-*/current

cp "$project/src/RecallScript.sml" "$tmpdir/Recall.original"
printf '\n(* Distinct action with the same dependencies. *)\n' >> "$project/src/RecallScript.sml"
exec_action_client action-spec --upload --probes-may-follow RecallTheory > "$tmpdir/portable-shared.batch"
mv "$tmpdir/Recall.original" "$project/src/RecallScript.sml"
spec_portable_shared=$(action_field "$tmpdir/portable-shared.batch" marked:RecallTheory 4)
[[ -n $spec_portable_shared ]]
HOLBUILD_CHECKPOINT_EVERY_CONTEXT=1 HOLBUILD_PROBE_LEASE=13cfab40-502a-420f-94b3-2ec92f91572a \
  run_exec_action_worker portable-shared \
  "$tmpdir/worker-built-scratch" "$spec_portable_shared" "$tmpdir/cwd-built-scratch" --checkout kept --share-deps-heap
expect_exec_action portable-shared 0 "status=built"
require_grep 'restored shared deps-loaded heap' "$tmpdir/portable-shared.log"
shared_index=$(printf '%s\n' "$tmpdir/worker-built-scratch/$checked_indexes"/checked-*/current)
require_grep '^context-ref ' "$shared_index"
require_no_grep '^portable-context ' "$shared_index"
require_no_grep '^source-context ' "$shared_index"
require_no_grep '^preload_family=' "$shared_index"
printf '%s\n' "$spec_portable_shared" > "$tmpdir/portable-shared.spec"
printf '%s\n' "$(block_of portable-shared)" > "$tmpdir/portable-shared.handles"

sed -e 's/^Theory Recall$/Theory ExtraRecall/' \
  -e 's/RecallInputLib.path/SOME (OS.FileSys.fullPath "recall-data.txt")/' \
  "$project/src/RecallScript.sml" > "$project/src/ExtraRecallScript.sml"
printf 'recall input' > "$project/src/recall-data.txt"
cat >> "$project/holproject.toml" <<'TOML'

[actions.ExtraRecallTheory]
extra_deps = ["src/recall-data.txt"]
TOML
exec_action_client action-spec --upload --check-only --probes-may-follow ExtraRecallTheory > "$tmpdir/retained-extra.batch"
spec_retained_extra=$(action_field "$tmpdir/retained-extra.batch" marked:ExtraRecallTheory 4)
HOLBUILD_PROBE_LEASE=f6544741-a446-48ae-8b96-cc8640da07b2 worker retained-extra "$spec_retained_extra" --checkout kept
expect_exec_action retained-extra 0 "status=built"
printf '%s\n' "$(block_of retained-extra)" > "$tmpdir/retained-extra.handles"
log_of retained-extra | sed -n 's/^recall scratch: //p' > "$tmpdir/retained-extra.path"

cat > "$project/src/OutputRecallScript.sml" <<'SML'
Theory OutputRecall
Ancestors A

fun holbuild_extra_outputs (_ : string list) = ()
val _ = holbuild_extra_outputs ["replayed.csv"]
val replayed_output =
  let
    val path = OS.Path.concat (OS.FileSys.getDir (), "replayed.csv")
    val out = TextIO.openOut path
    val _ = TextIO.output (out, "replayed output")
    val _ = TextIO.closeOut out
  in fn () =>
    let val input = TextIO.openIn path
    in TextIO.inputAll input before TextIO.closeIn input end
  end

Theorem output_boundary:
  T
Proof
  cheat
QED
SML
exec_action_client action-spec --upload --probes-may-follow OutputRecallTheory > "$tmpdir/output-recall.batch"
spec_output_recall=$(action_field "$tmpdir/output-recall.batch" marked:OutputRecallTheory 4)
HOLBUILD_PROBE_LEASE=d62e36e0-7391-4143-b150-99393e34167b worker output-recall "$spec_output_recall" --checkout kept
expect_exec_action output-recall 0 "status=built"
printf '%s\n' "$spec_output_recall" > "$tmpdir/output-recall.spec"
block_of output-recall > "$tmpdir/output-recall.handles"

# The dependency heap and a later declaration context both capture source paths.
cp "$project/holproject.toml" "$tmpdir/source-recall.toml"
sed 's/^members = \["src"\]/members = ["src", "src\/nested", "src\/peer"]/' \
  "$tmpdir/source-recall.toml" > "$project/holproject.toml"
mkdir "$project/src/nested" "$project/src/peer"
cat > "$project/src/nested/SourceRecallLib.sig" <<'SML'
signature SourceRecallLib = sig val source : string end
SML
cat > "$project/src/nested/SourceRecallLib.sml" <<'SML'
structure SourceRecallLib :> SourceRecallLib =
struct
  val source = OS.Path.concat (Posix.FileSys.getcwd (), "SourceRecallScript.sml")
end
SML
cat > "$project/src/nested/SourceRecallScript.sml" <<'SML'
Theory SourceRecall
Ancestors A
Libs SourceRecallLib

val _ =
  if OS.Process.getEnv "HOLBUILD_CALL_ENTRY" = SOME "FleetTest.optional_save" then
    let val launch = valOf (OS.Process.getEnv "HOLBUILD_CALL_DIR")
        val points = OS.Path.concat (OS.Path.dir launch, "points")
    in OS.FileSys.rename {old = points, new = points ^ ".blocked"};
       TextIO.closeOut (TextIO.openOut points)
    end
  else ()

Theorem early_source:
  T
Proof
  cheat
QED

val prepared_source = OS.FileSys.fullPath "SourceRecallScript.sml"
(* The theory printer also puts this entry in an SML open list. *)
val _ = Theory.add_ML_dependency ("(*" ^ OS.Path.concat (OS.FileSys.getDir (), "disposable") ^ "*)")

Theorem slow_source:
  T
Proof
  (fn goal => (OS.Process.sleep (Time.fromMilliseconds 160); ALL_TAC goal)) >>
  cheat
QED

Theorem late_source:
  T
Proof
  simp[]
QED

Theorem late_hole:
  T
Proof
  cheat
QED
SML
exec_action_client action-spec --upload --probes-may-follow --checkpoint-seconds 3600 SourceRecallTheory \
  > "$tmpdir/source-recall.batch"
spec_source_recall=$(action_field "$tmpdir/source-recall.batch" marked:SourceRecallTheory 4)
HOLBUILD_CHECKPOINT_EVERY_CONTEXT=0 HOLBUILD_PROBE_LEASE=39319212-c523-40db-9f16-50654790d8ac \
  worker source-recall "$spec_source_recall" --checkout kept --share-deps-heap --cone-records
expect_exec_action source-recall 0 "status=built"
printf '%s\n' "$spec_source_recall" > "$tmpdir/source-recall.spec"
block_of source-recall > "$tmpdir/source-recall.handles"
source_store=$tmpdir/worker-source-recall/checkpoint-store
source_index=$(printf '%s\n' "$tmpdir/worker-source-recall/$checked_indexes"/checked-*/current)
source_family=$(sed -n 's/^family=//p' "$source_index")
source_preload=$(sed -n 's/^preload_family=//p' "$source_index")
source_kept_bytes() {
  find "$@" "$source_store/$source_preload" "$source_store"/probe-source-*/.holbuild \
    -type f ! -name '*.toolchain' -printf '%D %i %s\n' |
    awk '!seen[$1,$2]++ { bytes += $3 } END { print bytes }'
}
[[ $(exec_action_phase_ms source-recall keptfilebytes) == "$(source_kept_bytes "$source_store/$source_family")" ]]
cached_checkout=$(printf 'a%.0s' {1..64})
run_exec_action_worker source-recall-cached "$tmpdir/worker-source-recall" "$spec_source_recall" "$tmpdir/cwd-source-recall" \
  --checkout "$cached_checkout" --share-deps-heap --cone-records
expect_exec_action source-recall-cached 0 "status=cached"
cached_index=$(find "$tmpdir/worker-source-recall/$checked_indexes" -name current ! -path "$source_index")
[[ $(sed -n 's/^preload_family=//p' "$cached_index") == "$source_preload" ]]
[[ $(exec_action_phase_ms source-recall-cached keptfilebytes) == "$(source_kept_bytes)" ]]
rm "$cached_index"
cp "$project/src/nested/SourceRecallScript.sml" "$tmpdir/source-recall.original"
# Both workers publish the same revised action. Its SML output must be independent of the stage path.
sed -i '/^val _ = Theory.add_ML_dependency /d' "$project/src/nested/SourceRecallScript.sml"
printf '\n(* revised script suffix *)\n' >> "$project/src/nested/SourceRecallScript.sml"
cp "$project/src/nested/SourceRecallScript.sml" "$tmpdir/source-revision.sml"
exec_action_client action-spec --upload --probes-may-follow --checkpoint-seconds 3600 SourceRecallTheory \
  > "$tmpdir/source-revision.batch"
action_field "$tmpdir/source-revision.batch" marked:SourceRecallTheory 4 > "$tmpdir/source-revision.spec"
exec_action_client action-spec --upload --force=theory --probes-may-follow --checkpoint-seconds 3600 SourceRecallTheory \
  > "$tmpdir/source-revision-peer.batch"
action_field "$tmpdir/source-revision-peer.batch" marked:SourceRecallTheory 4 > "$tmpdir/source-revision-peer.spec"
mv "$tmpdir/source-recall.original" "$project/src/nested/SourceRecallScript.sml"

cat > "$project/src/peer/SourcePeerScript.sml" <<'SML'
Theory SourcePeer
Ancestors A
Libs SourceRecallLib

val peer_source = OS.Path.concat (OS.Path.dir SourceRecallLib.source, "SourcePeerScript.sml")
val _ = let val input = TextIO.openIn peer_source in TextIO.closeIn input end

Theorem peer_source_hole:
  T
Proof
  cheat
QED
SML
exec_action_client action-spec --upload --probes-may-follow --check-only SourcePeerTheory \
  > "$tmpdir/source-peer.batch"
action_field "$tmpdir/source-peer.batch" marked:SourcePeerTheory 4 > "$tmpdir/source-peer.spec"
link_hol_toolchain_cache "$tmpdir/worker-source-stage-fallback"

cat > "$project/src/nested/SourceConsumerScript.sml" <<'SML'
Theory SourceConsumer
Ancestors SourceRecall

Theorem consumer:
  T
Proof
  ACCEPT_TAC SourceRecallTheory.late_source
QED
SML
exec_action_client action-spec --upload SourceConsumerTheory > "$tmpdir/source-consumer.batch"
spec_source_consumer=$(action_field "$tmpdir/source-consumer.batch" marked:SourceConsumerTheory 4)
worker source-consumer "$spec_source_consumer"
expect_exec_action source-consumer 0 "status=built"
source_key=$(action_field "$tmpdir/source-recall.batch" marked:SourceRecallTheory 2)
source_manifest=$tmpdir/remote/ac/$(exec_action_cache_key "$source_key")
source_load=$tmpdir/worker-source-consumer/action/.holbuild/obj/src/nested/SourceRecallTheory.uo
require_grep '^load-metadata-v1$' "$source_manifest"
require_no_grep 'disposable' "$source_manifest"
require_grep 'SourceRecallTheory\.sml$' "$source_load"
require_no_grep 'disposable' "$source_load"
mv "$tmpdir/source-recall.toml" "$project/holproject.toml"

# A different revision of the same script must not reuse the old location.
cp "$project/src/AScript.sml" "$tmpdir/A.original"
printf '\n(* A changed revision. *)\n' >> "$project/src/AScript.sml"
exec_action_client action-spec --upload --probes-may-follow ATheory > "$tmpdir/changed.batch"
spec_changed=$(action_field "$tmpdir/changed.batch" marked:ATheory 4)
mv "$tmpdir/A.original" "$project/src/AScript.sml"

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
  val nearest = describe
  fun evaluate source =
    let val text = ref (explode source)
        fun read () = case !text of [] => NONE | c :: rest => (text := rest; SOME c)
    in PolyML.compiler (read, []) () end
  val output = ref ""
  fun read_output ({emit, ...} : HolbuildCall.input) =
    (evaluate "val _ = FleetTest.output := replayed_output ();";
     emit {checked = false, text = !output})
  val source_paths = ref ([] : string list)
  fun read_source ({arguments, emit, ...} : HolbuildCall.input) =
    let
      val _ = evaluate (case arguments of
           "peer" => "val _ = FleetTest.source_paths := [peer_source];"
         | "deps" => "val _ = FleetTest.source_paths := [SourceRecallLib.source];"
         | _ => "val _ = FleetTest.source_paths := [SourceRecallLib.source, prepared_source];")
      fun read path =
        let val input = TextIO.openIn path
        in TextIO.inputAll input before TextIO.closeIn input end
      val expected = case arguments of "peer" => "Theory SourcePeer"
                       | "revised" => "revised script suffix" | _ => "Theory SourceRecall"
      val _ = if List.all (String.isSubstring expected o read) (!source_paths)
              then () else raise Fail "wrong script source"
      val input = "files/input.save"
      val _ = if read input = "call input" then () else raise Fail "wrong private input"
      val out = TextIO.openOut input
      val _ = (TextIO.output (out, "changed"); TextIO.closeOut out)
    in emit {checked = false, text = String.concatWith "\n" (!source_paths)} end
  val optional_save = describe
  val observation = ref 0
  fun observe ({statement = (_, term), arguments, emit, ...} : HolbuildCall.input) =
    let
      val _ =
        case arguments of
            "slow" => OS.Process.sleep (Time.fromSeconds 4)
          | "until-limit" => OS.Process.sleep (Time.fromSeconds 60)
          | "private" =>
              let
                val input = TextIO.openIn "files/input.save"
                val text = TextIO.inputAll input before TextIO.closeIn input
                val _ = if text = "call input" then () else raise Fail "input was changed by a previous solver"
                val output = TextIO.openOut "files/input.save"
              in TextIO.output (output, "changed"); TextIO.closeOut output end
          | _ => ()
      val _ = evaluate "val _ = (FleetTest.observation := !probe_replay_state; probe_replay_state := 100);"
      val _ =
        if arguments = "fail" then
          (ignore (Tactical.TAC_PROOF (([], term), Tactical.NO_TAC))
           handle Feedback.HOL_ERR err => raise Fail (Feedback.message_of err))
        else ()
    in emit {checked = false, text = Int.toString (!observation) ^ ":" ^ Parse.term_to_string term} end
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
worker compile-call "$module_spec"
expect_exec_action compile-call 0 "status=built"
exec_action_client run-action --fetch-only --outputs-dir "$tmpdir/compiled" "${producer[@]}" > "$tmpdir/compile-call.fetch"
require_grep "^HOL:boolTheory $module_key cached$" "$tmpdir/compile-call.fetch"
cp "$tmpdir/compiled/HOL/boolTheory/FleetTest.pmo" "$tmpdir/FleetTest.pmo"
use_call_cache=$tmpdir/call-worker
link_hol_toolchain_cache "$use_call_cache"
mv "$call_store" "$tmpdir/producer-checkpoint-store"
mkdir "$call_store"
ln -s "$call_store" "$use_call_cache/checkpoint-store"
time PYTHONPATH="$HOLBUILD_ROOT/python:$HOLBUILD_ROOT/remote-exec" HOLBUILD_CACHE="$use_call_cache" \
  timeout 300 python3 "$SCRIPT_DIR/check_calls.py" "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" "$remote_url" "$tmpdir" \
    "$spec_b" "$(block_of failed)" "$spec_a" "$(block_of built)" "$spec_replay" "$spec_changed" \
    "$spec_retained" "$spec_retained_scratch" "$spec_retained_extra" "$spec_passing" "$spec_built_scratch"
mv "$call_store" "$tmpdir/call-replay-checkpoint-store"
mv "$tmpdir/producer-checkpoint-store" "$call_store"

# Later cases check which shared records they publish into an empty store.
recall_heap=$(sed -n 's/^heap-key=//p' "$tmpdir/built-scratch.result")
[[ -n $recall_heap ]]
rm "$tmpdir/remote/ac/$(exec_action_cache_key "$recall_heap")"
while IFS= read -r scoped_heap; do
  require_grep '^holbuild-shared-heap-v1$' "$scoped_heap"
  rm "$scoped_heap"
done < <(grep -rl '^source-ref=' "$tmpdir/remote/ac")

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
mv "$call_store" "$tmpdir/other-producer-checkpoint-store"
mv "$tmpdir/built-checkpoint-store" "$call_store"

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

worker killed "$(action_field "$tmpdir/batch.txt" marked:CTheory 4)"
expect_exec_action killed 3 "status=failed" "failure=internal"
require_grep '^proof-attempt=' "$tmpdir/killed.result"
log_of killed > "$tmpdir/killed-action.log"
require_grep $'^holbuild proof-execution\t.*\tfinished$' "$tmpdir/killed-action.log"
[[ $(grep -c $'^holbuild proof-execution\t.*\tfinished$' "$tmpdir/killed-action.log") == 1 ]]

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
# The checked index still owns the same files. Its source view now holds
# the revised bytes because the stopped build restored the scoped preload.
[[ $(exec_action_phase_ms stopped resdepsn) == 1 ]]
source_delta=$(( $(stat -c %s "$source_file") - $(stat -c %s "$tmpdir/first.sml") ))
[[ $(exec_action_phase_ms stopped keptfilebytes) == "$(( $(exec_action_phase_ms built keptfilebytes) + source_delta ))" ]]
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
[[ $(exec_action_phase_ms edit-fail resdepsn) == 1 ]]
[[ $(exec_action_phase_ms edit-fail checkpointsaves) == 4 ]]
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
  HOLBUILD_CACHE=$cache CHECKED_TEST_DIR=$tmpdir CHECKED_SPEC_FAILURE=$spec_failure CHECKED_SPEC_PASS=$spec_pass \
    CHECKED_DEPS_KEY=$deps_key CHECKED_SPEC_STRICT=$spec_strict_resume CHECKED_SPEC_HEAVY=$spec_heavy_resume \
    CHECKED_PARENT=$(sha1sum "$HOLDIR/src/boss/.hol/objs/holTheory.dat" | cut -d' ' -f1) \
    CHECKED_HOLDIR=$HOLDIR CHECKED_VERDICT=$1 poly --script "$SCRIPT_DIR/checked.sml"
}
# Check the continuation on a copy while preserving the captured absolute paths.
(
  store=$cache/checkpoint-store
  original=$tmpdir/continuation-original
  restore_store() {
    if [[ -e "$store" ]]; then mv "$store" "$tmpdir/continuation-store"; fi
    mv "$original" "$store"
  }
  mv "$store" "$original"
  trap restore_store EXIT
  cp -al "$original" "$store"
  check_record failed edit-fail
)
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
[[ $(exec_action_phase_ms edit-pass resdepsn) == 1 ]]
(( file_bytes > 0 && host_bytes > file_bytes && saves == 3 ))

index=$(printf '%s\n' "$cache/$checked_indexes"/checked-*/current)
before_family=$(sed -n 's/^family=//p' "$index")
context_prefix=$(awk '$1 == "context-ref" {print $5; exit}' "$index")
printf '\nval edit_after_saved_contexts = ();\n' >> "$source_file"
spec_pass=$(edit_spec carried --checkpoint-seconds=3600)
HOLBUILD_CHECKPOINT_EVERY_CONTEXT=0 run_exec_action_worker carried "$cache" "$spec_pass" "$cwd" --checkout kept
expect_exec_action carried 0 "status=built"
# Reuse the preload and save one probe point without a new theorem context.
[[ $(exec_action_phase_ms carried resdepsn) == 1 ]]
[[ $(exec_action_phase_ms carried checkpointsaves) == 1 ]]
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
accepted_source_bytes=$(stat -c %s "$source_file")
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
[[ $(exec_action_phase_ms unwritable resdepsn) == 1 ]]
source_delta=$(( $(stat -c %s "$source_file") - accepted_source_bytes ))
[[ "$evicted_bytes" -gt 0 && $(exec_action_phase_ms unwritable keptfilebytes) == "$((evicted_bytes + source_delta))" ]]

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
run_exec_action_worker dependent-preload "$cache" "$spec_d" "$cwd" --checkout parent-check
expect_exec_action dependent-preload 0 "status=built"
run_exec_action_worker dependent "$cache" "$spec_d" "$cwd" --checkout parent-check
expect_exec_action dependent 0 "status=built"
[[ $(exec_action_phase_ms dependent resdepsn) == 1 ]]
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
[[ $(exec_action_phase_ms dependent-reused resdepsn) == 1 ]]
[[ $(point_generation dependent-reused hole) == "$dependent_point" ]]
cmp "$tmpdir/stale.gen" "$dependent_generation"
cmp "$tmpdir/dependent.index" "$dependent_index"

# Replace P after D has loaded the old theory and reached its first failing
# declaration. This failure leaves no saved probe point.
dependent_source_bytes=$(stat -c %s "$project/src/DScript.sml")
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
[[ $(exec_action_phase_ms stale-declaration resdepsn) == 1 ]]
source_delta=$(( $(stat -c %s "$project/src/DScript.sml") - dependent_source_bytes ))
[[ "$dependent_bytes" -gt 0 && $(exec_action_phase_ms stale-declaration keptfilebytes) == "$((dependent_bytes + source_delta))" ]]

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
scoped_heap_key=$(sed -n 's/^holbuild shared-heap publish .* heap=\([0-9a-f]*\) result=pending-standalone .*/\1/p' "$tmpdir/marked-check-only-failure.log")
checked_heap_key=$(sed -n 's/^heap_key=//p' "$tmpdir/dependent.index")
[[ -n "$scoped_heap_key" && "$scoped_heap_key" != "$checked_heap_key" ]]
require_grep "^heap_key=$checked_heap_key$" "$dependent_index"
require_grep "^preload_family=probe-source-deps-$scoped_heap_key$" "$dependent_index"
preload=$cache/checkpoint-store/probe-source-deps-$scoped_heap_key/deps_loaded.save
require_file "$preload"
require_file "$preload.source"
standalone=$(grep -rl '^holbuild-shared-failed-prefix-v1$' "$tmpdir/remote/ac")
diff -u <(printf '%s\n' 'call-source DScript.sml' 'call-source DScript.sml' leaf 'sidecar .meta' 'sidecar .ok' 'sidecar .prefix') \
  <(awk '/^blob=/ {
    if ($2 == "leaf") print $2; else if ($2 == "call-source") print $2, $6; else print $2, $3
  }' "$standalone" | sort)
mapfile -t captured_sources < <(awk -v store="$cache/checkpoint-store" '/^blob=/ && $2 == "call-source" {
  print store "/probe-source-" $4 "/.holbuild/stage/action/" $5 "/" $6
}' "$standalone")
for captured_source in "${captured_sources[@]}"; do
  cmp "$project/src/DScript.sml" "$captured_source"
done
# The host-only toolchain identity sidecars are counted in kepthostbytes.
file_bytes=$(find "$file_family" "$preload" "$preload.source" "${captured_sources[@]}" \
  -type f ! -name '*.toolchain' -printf '%D %i %s\n' | sort -u | awk '{bytes += $3} END {printf "%.0f\n", bytes}')
[[ $(exec_action_phase_ms marked-check-only-failure keptfilebytes) == "$file_bytes" ]]
[[ -z $(grep -rEl '^holbuild-shared-(heap|checkpoint)-v1$' "$tmpdir/remote/ac") ]]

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
[[ -z $(find "$damage_cache/checkpoint-store" -name deps_loaded.save) ]]
[[ -z $(find "$damage_cache/checkpoint-store" -path '*/checked-*/current') ]]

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
cold_cache=$tmpdir/worker-empty-cold
cold_preload=$(sed -n 's/^preload_family=//p' "$cold_cache/$checked_indexes"/checked-*/current)
heap_bytes=$(stat -c %s "$cold_cache/checkpoint-store/$cold_preload/deps_loaded.save")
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

# A marked check can use a shared heap without certifying it for replay.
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
  require_no_grep '^preload_family=' "$shared_index"

done

# A fresh preload can be reused with sharing disabled, including when
# the checkpoint store is on a separate filesystem.
printf '(* Fresh deps with sharing off. *)\n' >> "$project/src/DScript.sml"
fresh_spec=$(dependent_spec)
run_exec_action_worker shared-fresh "$seed_cache" "$fresh_spec" "$seed_cwd" --checkout shared-preload
expect_exec_action shared-fresh 0 "status=built"
[[ $(exec_action_phase_ms shared-fresh checkpointsaves) == 1 ]]
shared_preload=$kept_store/$(sed -n 's/^preload_family=//p' "$shared_index")/deps_loaded.save
require_file "$shared_preload"
shared_source=$(printf '%s\n' "$kept_store"/probe-source-*/.holbuild/stage/action/src/DScript.sml)
cmp "$project/src/DScript.sml" "$shared_source"
fresh_source_bytes=$(stat -c %s "$shared_source")
shared_bytes=$(( $(stat -c %s "$shared_preload") + $(stat -c %s "$shared_preload.source") + fresh_source_bytes ))
[[ "$shared_bytes" -gt 0 && $(exec_action_phase_ms shared-fresh keptfilebytes) == "$shared_bytes" ]]

printf '(* Reuse with sharing off. *)\n' >> "$project/src/DScript.sml"
reused_spec=$(dependent_spec)
# Wait for the fresh child's inherited view lease before testing reuse.
flock -x -w 15 "${shared_source%/.holbuild/*}/source-view" true
run_exec_action_worker shared-reused "$seed_cache" "$reused_spec" "$seed_cwd" --checkout shared-preload
expect_exec_action shared-reused 0 "status=built"
[[ $(exec_action_phase_ms shared-reused resdepsn) == 1 ]]
[[ $(exec_action_phase_ms shared-reused checkpointsaves) == 0 ]]
cmp "$project/src/DScript.sml" "$shared_source"
source_delta=$(( $(stat -c %s "$shared_source") - fresh_source_bytes ))
[[ $(exec_action_phase_ms shared-reused keptfilebytes) == "$((shared_bytes + source_delta))" ]]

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
