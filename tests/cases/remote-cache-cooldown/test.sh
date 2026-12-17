#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../lib.sh"
tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT

cat > "$tmpdir/test.sml" <<'SML'
val root = valOf (OS.Process.getEnv "HOLBUILD_ROOT");
val _ = OS.FileSys.chDir root;
use "tests/lib/remote-cache-prerequisites.sml";

(* Advance the clock without sleeping or changing the production cooldown.
   It starts at the real time, which HolbuildHttp's own clock reads. *)
val clock = ref (Time.now ());
structure Time = struct open Time fun now () = !clock end;
val requests = ref 0;
val response = ref (fn () => HolbuildHttp.Response 404);
exception RequestError;
fun mock_head () = (requests := !requests + 1; (!response) ());
val put_failure = ref false;
structure HolbuildHttp =
struct
  open HolbuildHttp
  fun head _ = mock_head ()
  fun put _ = raise IO.Io {name = "stub", function = "open", cause = RequestError}
end;
structure HolbuildSpawn =
struct
  open HolbuildSpawn
  fun run {program = "curl", ...} =
        if !put_failure then {status = Posix.Process.W_EXITSTATUS 0w26, output = ""}
        else (case mock_head () of
                HolbuildHttp.Response code => {status = Posix.Process.W_EXITED, output = Int.toString code}
              | HolbuildHttp.Failed _ => {status = Posix.Process.W_EXITSTATUS 0w7, output = ""})
    | run request = HolbuildSpawn.run request
end;
structure HolbuildRemoteCacheConfig = struct
  open HolbuildRemoteCacheConfig
  fun uses_libcurl () = OS.Process.getEnv "HOLBUILD_TEST_COOLDOWN_TRANSPORT" = SOME "libcurl"
end;
use "sml/cache/remote_cache.sml";

fun assert message condition = if condition then () else raise Fail message;
fun advance seconds = clock := Time.+ (!clock, Time.fromSeconds seconds);
val remote = HolbuildRemoteCache.remote "http://stub";
fun send result =
  let
    val answered = ref false
    val _ = response := (fn () => (answered := true; result))
    val present = HolbuildRemoteCache.blob_confirmed remote "test"
    val _ = assert "only a 200 confirms the blob" (present = (!answered andalso result = HolbuildHttp.Response 200))
  in if !answered then SOME result else NONE end;
val failed = HolbuildHttp.Failed "stub connection refused";
val missing = HolbuildHttp.Response 404;
val _ = send failed;
val _ = send failed;
val _ = send missing;
val _ = send failed;
val _ = send failed;
val _ = assert "an HTTP miss resets consecutive failures" (not (HolbuildRemoteCache.disabled ()));

(* Hold a request across the trip: its late response must not reopen it. *)
val mutex = Mutex.mutex ();
val changed = ConditionVar.conditionVar ();
val started = ref false;
val released = ref false;
val done = ref false;
fun gated_request result () =
  (Mutex.lock mutex;
   requests := !requests + 1;
   started := true;
   ConditionVar.broadcast changed;
   while not (!released) do ConditionVar.wait (changed, mutex);
   Mutex.unlock mutex;
   result);
fun start_gated result =
  (started := false; released := false; done := false;
   response := gated_request result;
   ignore (Thread.fork (fn () =>
     (ignore (HolbuildRemoteCache.blob_confirmed remote "test");
      Mutex.lock mutex;
      done := true;
      ConditionVar.broadcast changed;
      Mutex.unlock mutex), []));
   Mutex.lock mutex;
   while not (!started) do ConditionVar.wait (changed, mutex);
   Mutex.unlock mutex);
fun finish_gated () =
  (Mutex.lock mutex;
   released := true;
   ConditionVar.broadcast changed;
   while not (!done) do ConditionVar.wait (changed, mutex);
   Mutex.unlock mutex);
val _ = start_gated missing;
val _ = send failed;
val _ = finish_gated ();
val _ = assert "late success leaves the breaker tripped" (HolbuildRemoteCache.disabled ());
val before_skip = !requests;
val _ = assert "requests skip during cooldown" (send missing = NONE);
val _ = advance 59;
val _ = assert "cooldown lasts 60 seconds" (send missing = NONE andalso !requests = before_skip);
val _ = advance 1;
(* Repeated outer checks must not consume the probe. *)
val _ = assert "cooldown expires" (not (HolbuildRemoteCache.disabled ()));
val _ = assert "disabled does not reserve a probe" (not (HolbuildRemoteCache.disabled ()));
val _ = start_gated failed;
val before_burst = !requests;

(* All callers at the cooldown boundary skip while the single probe runs. *)
val remaining = ref 32;
val unexpected = ref false;
val _ = List.tabulate (32, fn _ => Thread.fork (fn () =>
  let val present = HolbuildRemoteCache.blob_confirmed remote "test" in
    Mutex.lock mutex;
    if present then unexpected := true else ();
    remaining := !remaining - 1;
    ConditionVar.broadcast changed;
    Mutex.unlock mutex
  end, []));
val _ = Mutex.lock mutex;
val _ = while !remaining > 0 do ConditionVar.wait (changed, mutex);
val _ = Mutex.unlock mutex;
val _ = assert "only one concurrent probe" (not (!unexpected) andalso !requests = before_burst);
val _ = finish_gated ();
val _ = assert "failed probe starts a fresh cooldown" (send missing = NONE);
val _ = advance 59;
val _ = assert "retry also waits 60 seconds" (send missing = NONE);
val _ = advance 1;
val _ = assert "an HTTP error recovers transport" (send (HolbuildHttp.Response 503) = SOME (HolbuildHttp.Response 503));
val _ = assert "cache reopens" (not (HolbuildRemoteCache.disabled ()));
val _ = assert "normal requests resume" (send missing = SOME missing);

(* curl may end a transfer its caller's deadline cut short just before
   Time.now reaches that deadline; failures well before it still count. *)
fun send_within ms result =
  HolbuildHttp.with_deadline (SOME (Time.+ (!clock, Time.fromMilliseconds ms)))
    (fn () => send result);
val _ = List.tabulate (3, fn _ => send_within 5 failed);
val _ = assert "transfers cut at their deadline do not trip the breaker" (not (HolbuildRemoteCache.disabled ()));
val _ = List.tabulate (3, fn _ => send_within 60000 failed);
val _ = assert "failures well before a deadline trip the breaker" (HolbuildRemoteCache.disabled ());
val _ = advance 60;
val _ = assert "the breaker reopens after a deadline-bounded trip" (send missing = SOME missing);

(* An exception must release the probe as a failure, not wedge it forever. *)
val _ = send failed;
val _ = send failed;
val _ = send failed;
val _ = advance 60;
val _ = response := (fn () => raise RequestError);
val _ = assert "a failed HEAD cannot confirm the blob" (not (HolbuildRemoteCache.blob_confirmed remote "test"));
val _ = assert "exception starts cooldown" (send missing = NONE);
val _ = advance 60;
val _ = assert "probe recovers after exception" (send missing = SOME missing);

val _ = List.tabulate (3, fn _ => send failed);
val _ = advance 60;
val _ = put_failure := true;
val _ = assert "a PUT that cannot open its input fails locally"
  (case HolbuildRemoteCache.publish_action remote {key = "test", text = ""} of
        HolbuildCacheBackend.Conflict _ => true
      | _ => false);
val _ = put_failure := false;
val _ = assert "a local PUT exception leaves recovery available" (send missing = SOME missing);
val _ = print "remote cache cooldown passed\n";
SML
for transport in libcurl curl; do
  echo "cooldown via $transport"
  HOLBUILD_TEST_COOLDOWN_TRANSPORT=$transport poly --script "$tmpdir/test.sml" > "$tmpdir/test.log" 2>&1 || {
    cat "$tmpdir/test.log" >&2
    exit 1
  }
  require_grep 'remote cache cooldown passed' "$tmpdir/test.log"
  [[ $(grep -c 'remote cache disabled for 60 seconds after 3 requests in a row failed' "$tmpdir/test.log") == 4 ]]
  [[ $(grep -c 'remote cache disabled for 60 seconds after a recovery probe failed' "$tmpdir/test.log") == 2 ]]
  [[ $(grep -c 'remote cache available again' "$tmpdir/test.log") == 4 ]]
done
