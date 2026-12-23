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
write_simple_project "$project" parallel_subprocesses
child_log=$project/child.log
: > "$child_log"
cat > "$project/src/stagePathLib.sml" <<'SML'
structure stagePathLib =
struct
  fun check () =
    case List.find (fn dir => String.isSubstring "/.holbuild/stage/" (dir ^ "/"))
                   (!Meta.loadPath) of
        NONE => ()
      | SOME dir => raise Fail ("transient stage on load path: " ^ dir)
  val _ = check ()
end
SML
for i in 1 2 3 4 5 6; do
  cat > "$project/src/T${i}Script.sml" <<SML
open HolKernel Parse boolLib bossLib intLib JSONUtil stagePathLib;
val _ = stagePathLib.check ();
fun append msg =
  let val out = TextIO.openAppend "$child_log"
  in TextIO.output(out, msg ^ "\\n"); TextIO.closeOut out end;
fun await_three_starts deadline =
  let
    val input = TextIO.openIn "$child_log"
    val lines = String.tokens (fn c => c = #"\\n") (TextIO.inputAll input)
    val _ = TextIO.closeIn input
  in
    if length (List.filter (String.isPrefix "START ") lines) >= 3 then ()
    else if Time.>= (Time.now (), deadline) then raise Fail "timed out waiting for three subprocesses"
    else (OS.Process.sleep (Time.fromMilliseconds 50); await_three_starts deadline)
  end;
val _ = append "START T${i}";
val _ = await_three_starts (Time.+ (Time.now (), Time.fromSeconds 60));
val _ = append "END T${i}";
val _ = stagePathLib.check ();
val _ = new_theory "T${i}";
val t${i}_thm = store_thm("t${i}_thm", \`\`!x:int. x < x + 1\`\`, intLib.ARITH_TAC);
val _ = export_theory();
SML
done

(cd "$project" && "$HOLBUILD_BIN" -j3 build --skip-checkpoints --skip-proof-steps) > "$tmpdir/build.log"

start_before_first_end=$(awk '
  /^END / { print starts; exit }
  /^START / { starts++ }
' "$child_log")
if [[ "$start_before_first_end" -lt 3 ]]; then
  echo "expected at least 3 subprocesses to start before the first finished" >&2
  echo "child log:" >&2
  cat "$child_log" >&2
  exit 1
fi

for i in 1 2 3 4 5 6; do
  require_grep "START T${i}" "$child_log"
  require_grep "END T${i}" "$child_log"
  require_file "$project/.holbuild/obj/src/T${i}Theory.dat"
done

fail_project=$tmpdir/fail-project
write_simple_project "$fail_project" parallel_failure_cleanup
fail_child_log=$fail_project/child.log
cat > "$fail_project/src/SlowScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
fun append msg =
  let val out = TextIO.openAppend "$fail_child_log"
  in TextIO.output(out, msg ^ "\\n"); TextIO.closeOut out end;
val _ = append "START slow";
val _ = OS.Process.system "sleep 20";
val _ = append "END slow";
val _ = new_theory "Slow";
val slow_thm = store_thm("slow_thm", ``T``, ACCEPT_TAC TRUTH);
val _ = export_theory();
SML
cat > "$fail_project/src/FailScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Fail";
val _ = raise Fail "expected parallel failure";
val _ = export_theory();
SML

start_seconds=$SECONDS
if (cd "$fail_project" && "$HOLBUILD_BIN" -j2 build --fail-fast --skip-checkpoints --skip-proof-steps) > "$tmpdir/fail-build.log" 2>&1; then
  echo "expected parallel build failure" >&2
  exit 1
fi
elapsed=$((SECONDS - start_seconds))
require_grep "expected parallel failure" "$tmpdir/fail-build.log"
if [[ "$elapsed" -ge 15 ]]; then
  echo "parallel failure waited for unrelated slow child ($elapsed seconds)" >&2
  cat "$tmpdir/fail-build.log" >&2
  exit 1
fi
if grep -q "END slow" "$fail_child_log" 2>/dev/null; then
  echo "unrelated slow child survived first parallel failure" >&2
  cat "$fail_child_log" >&2
  exit 1
fi

exit_project=$tmpdir/parallel-exit-project
write_simple_project "$exit_project" parallel_exit
cat > "$exit_project/.holconfig.toml" <<TOML
[build]
checkpoint_limit_gb = 1
TOML
for i in 1 2 3; do
  cat > "$exit_project/src/Exit${i}Script.sml" <<SML
Theory Exit${i}

Theorem exit${i}_thm:
  T
Proof
  ACCEPT_TAC TRUTH
QED
SML
done

if ! (cd "$exit_project" && timeout 30 "$HOLBUILD_BIN" -j3 build --force=project --no-cache) > "$tmpdir/parallel-exit.log" 2>&1; then
  echo "parallel checkpoint-enabled build did not exit cleanly" >&2
  cat "$tmpdir/parallel-exit.log" >&2
  exit 1
fi
for i in 1 2 3; do
  require_file "$exit_project/.holbuild/obj/src/Exit${i}Theory.dat"
done

# Checkpoint maintenance that fails, here because its warning can't be written,
# ends the build, whether or not a theory depends on the one it ran for.
exit_checkpoint="$exit_project/.holbuild/checkpoints/parallel_exit/src/Exit1Script.sml.deps/old/deps_loaded.save"
cat >> "$exit_project/src/Exit1Script.sml" <<SML

val _ = OS.Process.system "mkdir -p $(dirname "$exit_checkpoint") && truncate -s 2G $exit_checkpoint && printf ok > $exit_checkpoint.ok";
SML
cat > "$exit_project/src/Exit4Script.sml" <<'SML'
Theory Exit4
Ancestors Exit1

Theorem exit4_thm:
  T
Proof
  ACCEPT_TAC TRUTH
QED
SML
for goals in "Exit1Theory Exit2Theory Exit3Theory" "Exit1Theory Exit2Theory Exit3Theory Exit4Theory"; do
  rm -rf "$exit_project/.holbuild"
  status=0
  # shellcheck disable=SC2086
  (cd "$exit_project" && timeout 60 "$HOLBUILD_BIN" -j3 build --no-cache $goals) \
    > "$tmpdir/unwritable.log" 2> /dev/full || status=$?
  require_file "$exit_project/.holbuild/obj/src/Exit1Theory.dat"
  if [[ $status == 0 || $status == 124 ]]; then
    echo "expected unwritable checkpoint warnings to fail the build of $goals, not status $status" >&2
    cat "$tmpdir/unwritable.log" >&2
    exit 1
  fi
done
