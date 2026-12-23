#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
_HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../lib.sh"
tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
export HOLBUILD_CACHE=$tmpdir/cache
mkdir -p "$HOLBUILD_CACHE" "$tmpdir/bin" "$tmpdir/group/child"

cat > "$tmpdir/bin/analyser" <<'HELPER'
#!/bin/sh
set -eu
if [ "${1:-}" = --version ]; then
  printf 'holbuild-hol-analyser holbuild-hol-analyser-v2\n'
  exit 0
fi
state=$ANALYSER_FAILURE_TEST_TMP
request= response= minheap= maxheap=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --request) request=$2; shift 2 ;;
    --response) response=$2; shift 2 ;;
    --minheap) minheap=$2; shift 2 ;;
    --maxheap) maxheap=$2; shift 2 ;;
    --gcpercent|--gcthreads) shift 2 ;;
    *) exit 79 ;;
  esac
done
[ "$minheap" = 128 ] || exit 79
[ "$maxheap" = 4096 ] || exit 79
[ -f "$request" ]
# Stale output from a previous attempt must never reach a retry.
[ ! -e "$response" ] || exit 78
if [ -f "$state/build-spans" ] && grep -q '^file [^ ]* [^ ]* deps headers$' "$request"; then
  awk 'BEGIN { print "version 1\nok" }
       $1 == "file" { print "begin-file " $2 "\nend-file " $2 }
       END { print "end" }' "$request" > "$response"
  exit 0
fi
printf '%s\n' "$(dirname "$request")" >> "$state/attempts"
printf 'helper stdout\n'
printf 'helper stderr\n' >&2
mode=$(cat "$state/mode")
case "$mode" in
  transient)
    if [ "$(wc -l < "$state/attempts")" -eq 1 ]; then
      printf 'stale response\n' > "$response"
      exit 137
    fi ;;
  killed) exit 137 ;;
  child-signal) kill -KILL $$ ;;
  signal) kill -KILL "$PPID"; sleep 2; exit 1 ;;
  parser) printf 'version 1\nok\nbegin-file 1\nparse-error bad-source\nend-file 1\nend\n' > "$response"; exit 0 ;;
  terminations-error)
    printf 'version 1\nok\nbegin-file 1\nparse-error bad-source\nterminations-error bad-source\nend-file 1\nend\n' > "$response"
    exit 0 ;;
  proof-ir-error)
    if grep -q ' proof-ir-plans ' "$request"; then
      printf '%s\n' 'proof IR extraction failed for fresh: proof-step plan has an empty cases' >&2
      exit 1
    fi ;;
  failure) exit 2 ;;
  pressure)
    printf 'oom 8\noom_kill 5\n' > "$state/group/memory.events"
    exit 2 ;;
  wait)
    touch "$state/ready"
    while :; do sleep 1; done ;;
  env)
    printf '%s %s %s %s\n' "${HOLBUILD_ACTION_ROOT-unset}" "$HOME" "${TMPDIR-unset}" \
      "${REMOTE_EXEC_WORKER_TOKEN-unset}" > "$state/env" ;;
esac
printf 'version 1\nok\nbegin-file 1\nend-file 1\nend\n' > "$response"
HELPER
chmod +x "$tmpdir/bin/analyser"

cat > "$tmpdir/test.sml" <<'SML'
val root = valOf (OS.Process.getEnv "HOLBUILD_ROOT");
val tmp = valOf (OS.Process.getEnv "ANALYSER_FAILURE_TEST_TMP");
val _ = OS.FileSys.chDir root;
use "tests/lib/analyser-prerequisites.sml";
use "sml/project/dependencies.sml";
use "tests/lib/analyser-fixture.sml";
structure D = HolbuildDependencies;
structure G = HolbuildProcessGroup;

fun assert name condition = if condition then () else raise Fail name;
fun path name = OS.Path.concat (tmp, name);
fun write name text = HolbuildFileUtil.write_text (path name) text;
fun read name = HolbuildFileUtil.read_text (path name);
fun exists name = OS.FileSys.access (path name, []) handle OS.SysErr _ => false;
fun lines name = String.tokens (fn c => c = #"\n") (read name);
fun contains text part = String.isSubstring part text;
fun reset mode = (write "mode" mode; write "attempts" "");
fun run () = D.run_analyser {analyser = path "bin/analyser", request = "test request\n", capture_stderr = true};
fun count n = assert ("expected " ^ Int.toString n ^ " attempts") (length (lines "attempts") = n);
fun unique [] = true
  | unique (x :: xs) = not (List.exists (fn y => x = y) xs) andalso unique xs;
fun cleaned () = List.app (fn dir => assert "attempt directory removed"
  (not (OS.FileSys.access (dir, []) handle OS.SysErr _ => false))) (lines "attempts");
fun no_tokens () = assert "cancellation tokens released" (not (isSome (G.current_cancellation_token ())));
val _ = reset "success";
val successful = run ();
val _ = assert "success response" (isSome (#response successful));
val _ = count 1;
val _ = cleaned ();
val _ = reset "transient";
val recovered = run ();
val _ = assert "transient kill recovered" (isSome (#response recovered));
val _ = count 2;
val _ = assert "retry has fresh state" (unique (lines "attempts"));
val _ = assert "stdout preserved" (#output recovered = "helper stdout\nhelper stdout\n");
val _ = assert "stderr preserved on success" (#stderr recovered = "helper stderr\n");
val _ = cleaned ();
val _ = no_tokens ();

val _ = reset "killed";
val failed = run ();
val _ = count 3;
val _ = assert "failed response ignored" (#response failed = NONE);
val _ = assert "shell 137 decoded without asserting signal" (contains (D.analyser_failure failed) "exit status 137");
val _ = assert "cause unknown" (contains (D.analyser_failure failed) "kill cause unknown");
val _ = assert "failure stderr retained" (contains (D.analyser_failure failed) "helper stderr");
val _ = assert "all retries have fresh state" (unique (lines "attempts"));
val _ = cleaned ();

val _ = reset "child-signal";
val child_signalled = run ();
val _ = count 3;
val _ = assert "child signal mapped to shell status"
  (contains (D.analyser_failure child_signalled) "exit status 137" andalso
   contains (#stderr child_signalled) "helper stderr");
val _ = cleaned ();

val _ = reset "signal";
val signalled = run ();
val _ = count 3;
val _ = assert "direct kill failure retained" (contains (D.analyser_failure signalled) "signal 9 (SIGKILL)");
val _ = cleaned ();

val _ = reset "failure";
val failed = run ();
val _ = count 1;
val _ = assert "parser exit not retried" (contains (D.analyser_failure failed) "exit status 2");
val _ = configure_test_analyser (path "bin/analyser");
val _ = (D.extract "AScript.sml"; raise Fail "dependency failure accepted")
  handle D.Error text => assert "dependency diagnostics" (contains text "exit status 2" andalso contains text "helper stderr");
val _ = reset "parser";
val _ = (D.extract "AScript.sml"; raise Fail "parser error accepted")
  handle D.Error text => assert "parser error retained" (contains text "parse-error");
val _ = count 1;

val _ = reset "killed";
val fresh_script = "Theory Fresh\n";
val _ = (D.analyse_edited_theory
           {source_path = "FreshScript.sml", source_text = fresh_script,
            source_hash = HolbuildHash.string_sha256 fresh_script};
         raise Fail "combined analysis accepted a killed analyser")
  handle D.Error text => assert "combined analysis retains failure"
    (contains text "exit status 137" andalso contains text "helper stderr");
val _ = count 3;

val _ = reset "proof-ir-error";
val {deps, headers} = D.analyse_edited_theory
  {source_path = "FreshScript.sml", source_text = fresh_script,
   source_hash = HolbuildHash.string_sha256 fresh_script};
val _ = assert "dependency analysis still completes" (null (#loads deps) andalso null headers);
val _ = count 2;

(* The runner starts with no cgroup support, also covering non-Linux hosts. *)
val _ = assert "absent cgroups supported" (contains (#pressure failed) "unavailable");
val _ = write "group/memory.events" "oom 7\noom_kill 3\n";
val setenv = Foreign.buildCall3
  (Foreign.getSymbol (Foreign.loadExecutable ()) "setenv",
   (Foreign.cString, Foreign.cString, Foreign.cInt), Foreign.cInt);
val _ = setenv ("HOLBUILD_TEST_CGROUP", path "group/child", 1);
val _ = reset "pressure";
val pressured = run ();
val _ = count 1;
val _ = assert "ancestor counters and deltas" (contains (#pressure pressured) "oom=7->8 (delta 1)" andalso
  contains (#pressure pressured) "oom_kill=3->5 (delta 2)");
val _ = assert "shared pressure is not attribution" (contains (#pressure pressured) "not victim attribution");
val _ = write "group/memory.events" "oom invalid\noom_kill -3\n";
val _ = assert "malformed optional counters ignored" (null (HolbuildMachineMemory.cgroup_memory_events ()));
val _ = setenv ("HOLBUILD_TEST_CGROUP", "", 1);

fun await label predicate =
  let val deadline = Time.+ (Time.now (), Time.fromSeconds 15)
      fun loop () = if predicate () then () else if Time.>= (Time.now (), deadline)
                   then raise Fail ("waiting for " ^ label)
                   else (OS.Process.sleep (Time.fromReal 0.01); loop ())
  in loop () end;
fun cancelled_run cancel =
  let
    val _ = reset "wait"
    val _ = if exists "ready" then OS.FileSys.remove (path "ready") else ()
    val done = ref NONE
    fun run_worker () =
      (ignore (run ()); "returned") handle Thread.Interrupt => (no_tokens (); "cancelled")
    val worker = Thread.fork (fn () =>
      (done := SOME (run_worker ()) handle e => done := SOME (General.exnMessage e)), [])
    val _ = await "helper ready" (fn () => exists "ready")
    val _ = cancel worker
    val _ = await "caller cancellation" (fn () => isSome (!done))
    val _ = assert "caller cancellation propagated" (!done = SOME "cancelled")
    val _ = count 1
  in cleaned () end;
val _ = cancelled_run G.kill_thread_children;
val _ = cancelled_run (fn _ => G.cleanup_active_children ());

(* Deterministic childless gaps: cancel the token before the next launch.
   No sleep or race is needed to exercise the setup/backoff window. *)
fun gap cancel =
  ((G.with_cancellation_token (fn token =>
      (cancel (Thread.self ());
       G.run_shell_output_cancellable token ("touch " ^ HolbuildHash.quote (path "unexpected"));
       raise Fail "cancelled token launched a child"));
    raise Fail "gap cancellation returned")
   handle Thread.Interrupt => ());
val _ = gap G.kill_thread_children;
val _ = gap (fn _ => G.cleanup_active_children ());
val _ = assert "no launch after gap cancellation" (not (exists "unexpected"));
val _ = no_tokens ();
val _ = G.with_cancellation_token (fn token =>
  assert "new scope works after prior cancellation"
    (OS.Process.isSuccess (#status (G.run_shell_output_cancellable token "true"))));

(* Under exec-action, the analyser gets the action's private home and none
   of the worker's credentials. *)
val _ = reset "env";
val _ = OS.FileSys.mkDir (path "action");
val _ = HolbuildActionSandbox.enable (path "action", path "checkpoints");
val action_run = run () before HolbuildActionSandbox.disable ();
val _ = assert "action analyser response" (isSome (#response action_run));
val action_root = OS.FileSys.fullPath (path "action");
val action_home = action_root ^ "/.holbuild/sandbox-home";
val _ = assert "action analyser environment"
  (read "env" = String.concatWith " " [action_root, action_home, action_home ^ "/tmp", "unset"] ^ "\n");

val _ = print "analyser failure tests passed\n";
SML

ANALYSER_FAILURE_TEST_TMP="$tmpdir" HOLBUILD_TEST_CGROUP= REMOTE_EXEC_WORKER_TOKEN=worker-sentinel \
  "${HOLBUILD_POLY:-poly}" -q --error-exit --gcthreads=1 < "$tmpdir/test.sml" > "$tmpdir/test.log" 2>&1 || {
    tail -100 "$tmpdir/test.log" >&2
    exit 1
  }
require_grep 'analyser failure tests passed' "$tmpdir/test.log"

# Exercise combined span requests through a build. The fixture toolchain
# answers deps requests and leaves proof analysis to the supplied analyser.
touch "$tmpdir/build-spans"
write_fake_hol "$tmpdir/hol"
hol_rev=$(init_git_repo "$tmpdir/hol")
write_fake_poly "$tmpdir/bin"
cat > "$tmpdir/bin/polyc" <<'SH'
#!/usr/bin/env sh
set -eu
while [ "$1" != -o ]; do shift; done
cp "$ANALYSER_FAILURE_TEST_TMP/bin/analyser" "$2"
chmod +x "$2"
SH
chmod +x "$tmpdir/bin/polyc"
project=$tmpdir/project
HOLBUILD_TEST_HOL_GIT="$tmpdir/hol" HOLBUILD_TEST_HOL_REV="$hol_rev"   write_simple_project "$project" analyser-failure
printf "tactic_timeout = 0\n" >> "$project/holproject.toml"
cat > "$project/src/AScript.sml" <<'SML'
val _ = new_theory "A";
val _ = export_theory();
SML

unset HOLDIR HOLBUILD_HOLDIR
export ANALYSER_FAILURE_TEST_TMP="$tmpdir" HOLBUILD_POLY="$tmpdir/bin/poly" HOLBUILD_POLYC="$tmpdir/bin/polyc"
check_spans() {
  local mode=$1 expected_attempts=$2 expected_message=$3
  shift 3
  printf '%s\n' "$mode" > "$tmpdir/mode"
  : > "$tmpdir/attempts"
  # The fake HOL produces no theory files, so the build fails after handling
  # spans, even in modes where proof instrumentation can continue.
  if (cd "$project" && "$HOLBUILD_BIN" build "$@" ATheory) > "$tmpdir/spans.log" 2>&1; then
    echo "expected failure building with the fixture toolchain" >&2
    exit 1
  fi
  require_grep "$expected_message" "$tmpdir/spans.log"
  if [[ $(wc -l < "$tmpdir/attempts") -ne "$expected_attempts" ]]; then
    cat "$tmpdir/spans.log" >&2
    echo "unexpected analyser attempt count in $mode" >&2
    exit 1
  fi
}
check_spans killed 3 'could not safely instrument theorem boundaries'
check_spans failure 1 'could not safely instrument theorem boundaries'
check_spans terminations-error 1 'could not safely instrument termination diagnostics'
check_spans failure 1 'cannot report probe points' --check-only --probes-may-follow
