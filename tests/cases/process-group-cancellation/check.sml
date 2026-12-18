val root = valOf (OS.Process.getEnv "HOLBUILD_ROOT");
val tmp = valOf (OS.Process.getEnv "HOLBUILD_PROCESS_TEST_DIR");
val ps = valOf (OS.Process.getEnv "HOLBUILD_PROCESS_TEST_PS");
val _ = OS.FileSys.chDir root;
use "tests/lib/cache-primitives.sml";

fun assert message condition = if condition then () else raise Fail message;
fun deadline () = Time.+ (Time.now (), Time.fromSeconds 15);
fun wait message condition limit =
  if condition () then ()
  else if Time.>= (Time.now (), limit) then raise Fail message
  else (OS.Process.sleep (Time.fromReal 0.02); wait message condition limit);
val mock_signals = ref true;
val signals = ref 0;
val cancelling = ref (NONE : Thread.thread option);
val release_cancel = ref false;
structure NativeUnix = Unix;
structure Unix =
struct
  open NativeUnix
  fun kill (process, signal) =
    if !mock_signals then
      (signals := !signals + 1; cancelling := SOME (Thread.self ()))
    else NativeUnix.kill (process, signal)
end;
structure NativeOS = OS;
structure OS =
struct
  open NativeOS
  structure Process =
  struct
    open NativeOS.Process
    fun sleep duration =
      if !mock_signals andalso
         (case !cancelling of SOME thread => Thread.equal (thread, Thread.self ()) | NONE => false)
      then wait "cancellation gate" (fn () => !release_cancel) (deadline ())
      else NativeOS.Process.sleep duration
  end
end;
use "sml/core/process_group.sml";
structure G = HolbuildProcessGroup;

fun read path =
  let val input = TextIO.openIn path
  in TextIO.inputAll input before TextIO.closeIn input end;
fun exists path = OS.FileSys.access (path, []) handle OS.SysErr _ => false;

(* Readiness comes from the actual TERM-ignoring helper, which keeps stdout
   open forever. The registered shell's EXIT trap prevents it exec'ing sh. *)
fun helper name =
  "sh -c " ^ HolbuildHash.quote
    ("trap '' TERM; printf helper-ready; echo $$ $PPID > " ^
     HolbuildHash.quote (tmp ^ "/" ^ name) ^ "; while :; do sleep 1; done");
fun helper_pid name = hd (String.tokens Char.isSpace (read (tmp ^ "/" ^ name)));
fun leader_pid name = List.nth (String.tokens Char.isSpace (read (tmp ^ "/" ^ name)), 1);
fun process_alive pid =
  let
    val {status, output} = HolbuildSpawn.run
      {program = ps, args = ["-o", "stat=", "-p", pid],
       stderr = HolbuildSpawn.Discard}
  in
    HolbuildSpawn.succeeded {status = status, output = output} andalso
    not (String.isSubstring "Z" output)
  end;
fun helper_alive name = process_alive (helper_pid name);
fun ready name = wait (name ^ " never became ready")
  (fn () => exists (tmp ^ "/" ^ name) andalso read (tmp ^ "/" ^ name) <> "") (deadline ());
fun stopped name = wait (name ^ " survived cancellation")
  (fn () => not (helper_alive name)) (deadline ());

fun start run =
  let
    val result = ref NONE
    val worker = Thread.fork
      (fn () => result := SOME ((SOME (run ()), NONE)
                               handle e => (NONE, SOME e)), [])
  in
    (worker, result)
  end;
fun finish name (_, result) =
  (wait (name ^ " output remained blocked after cancellation")
        (fn () => isSome (!result)) (deadline ());
   case valOf (!result) of
       (SOME value, NONE) => value
     | (_, SOME e) => raise e
     | _ => raise Fail "missing worker result");

(* Keep a cancellation snapshot across a reap, recording signals without
   sending any to the fixture child. *)
val registered = ref false;
val retired = start (fn () => G.run_shell_process NONE NONE "exit 0"
  (fn (_, reap) =>
    (registered := true;
     wait "cancellation did not reach the child" (fn () => isSome (!cancelling)) (deadline ());
     reap ())));
val _ = wait "child registration" (fn () => !registered) (deadline ());
val _ = G.kill_thread_children (#1 retired);
val _ = assert "fixture child failed" (OS.Process.isSuccess (finish "retired" retired));
val _ = release_cancel := true;
val _ = wait "cancellation remained active" (fn () => not (Thread.isActive (valOf (!cancelling)))) (deadline ());
val _ = assert "a cancellation signalled a reaped child" (!signals = 1);
val _ = mock_signals := false;

val a = start (fn () =>
  let
    val cancelled = G.run_shell_output (helper "scoped-a")
    val later = G.run_shell_output "printf later"
  in
    assert "later call from the cancelled thread failed"
      (OS.Process.isSuccess (#status later) andalso #output later = "later");
    cancelled
  end);
val b = start (fn () => G.run_shell_output (helper "scoped-b"));
val _ = ready "scoped-a";
val _ = ready "scoped-b";
val _ = G.kill_thread_children (#1 a);
val a_result = finish "scoped-a" a;
val _ = assert "cancelled shell returned success" (not (OS.Process.isSuccess (#status a_result)));
val _ = assert "cancelled helper output was lost" (#output a_result = "helper-ready");
val _ = stopped "scoped-a";
val _ = assert "scoped cancellation stopped another caller" (helper_alive "scoped-b");
val _ = G.kill_thread_children (#1 a);
val _ = assert "repeat cancellation stopped another caller" (process_alive (leader_pid "scoped-b"));
val _ = G.kill_thread_children (#1 b);
val _ = finish "scoped-b" b;
val _ = stopped "scoped-b";

val c = start (fn () => G.run_shell_output (helper "global-c"));
val d = start (fn () => G.run_shell_output (helper "global-d"));
val _ = ready "global-c";
val _ = ready "global-d";
val _ = G.cleanup_active_children ();
val _ = finish "global-c" c;
val _ = finish "global-d" d;
val _ = stopped "global-c";
val _ = stopped "global-d";

val timed = start (fn () => G.run_shell_inheriting_until_checked NONE NONE
  (Time.+ (Time.now (), Time.fromSeconds 5)) (helper "deadline"));
val _ = ready "deadline";
val timed_result = finish "deadline" timed;
val _ = assert "deadline was not reported" (#timed_out timed_result);
val _ = assert "deadline returned success" (not (OS.Process.isSuccess (#status timed_result)));
val _ = stopped "deadline";
val _ = print "process-group cancellation tests passed\n";
val _ = OS.Process.exit OS.Process.success;
