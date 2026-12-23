val root = valOf (OS.Process.getEnv "HOLBUILD_ROOT");
val tmp = valOf (OS.Process.getEnv "HOLBUILD_PROCESS_TEST_DIR");
val ps = valOf (OS.Process.getEnv "HOLBUILD_PROCESS_TEST_PS");
val _ = OS.FileSys.chDir root;
use "sml/holbuild-script.sml";
structure G = HolbuildProcessGroup;

fun assert message condition = if condition then () else raise Fail message;
fun deadline () = Time.+ (Time.now (), Time.fromSeconds 15);
fun wait message condition limit =
  if condition () then ()
  else if Time.>= (Time.now (), limit) then raise Fail message
  else (OS.Process.sleep (Time.fromReal 0.02); wait message condition limit);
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
fun entry worker = valOf (List.find
  (fn ({owner, ...} : G.active_child) => Thread.equal (owner, worker))
  (G.active_child_group_snapshot ()));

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
val old_a = entry (#1 a);
val live_b = entry (#1 b);
val _ = G.kill_thread_children (#1 a);
val a_result = finish "scoped-a" a;
val _ = assert "cancelled shell returned success" (not (OS.Process.isSuccess (#status a_result)));
val _ = assert "cancelled helper output was lost" (#output a_result = "helper-ready");
val _ = stopped "scoped-a";
val _ = assert "scoped cancellation stopped another caller" (helper_alive "scoped-b");
val _ = assert "completed entry was not marked reaped" (!(#reaped old_a));
val _ = G.kill_group_forcefully old_a;
(* Model a retired handle whose numeric PID now names live_b. A reaped
   snapshot must never signal the process now at that PID. *)
val retired : G.active_child =
  {id = #id live_b, owner = #owner live_b, process = #process live_b, reaped = ref true};
val _ = G.kill_group_forcefully retired;
val _ = assert "a retired handle signalled a live child" (process_alive (leader_pid "scoped-b"));
val _ = G.kill_thread_children (#1 b);
val _ = finish "scoped-b" b;
val _ = stopped "scoped-b";

val c = start (fn () => G.run_shell_output (helper "global-c"));
val d = start (fn () => G.run_shell_output (helper "global-d"));
val _ = ready "global-c";
val _ = ready "global-d";
val _ = G.kill_active_child_groups ();
val _ = finish "global-c" c;
val _ = finish "global-d" d;
val _ = stopped "global-c";
val _ = stopped "global-d";

val timed = start (fn () => G.run_shell_inheriting_until NONE
  (Time.+ (Time.now (), Time.fromSeconds 5)) (helper "deadline"));
val _ = ready "deadline";
val timed_result = finish "deadline" timed;
val _ = assert "deadline was not reported" (#timed_out timed_result);
val _ = assert "deadline returned success" (not (OS.Process.isSuccess (#status timed_result)));
val _ = stopped "deadline";
val signal_result = G.with_cancellation_token (fn _ => G.run_output
  {program = "sh", args = ["-c", "kill -TERM $$"], stderr = HolbuildSpawn.Inherit});
val _ = assert "scoped argv reports a signal"
  (case #status signal_result of
       Posix.Process.W_SIGNALED signal => signal = Posix.Signal.term
     | _ => false);
val _ = assert "completed children remained registered" (null (G.active_child_group_snapshot ()));
val lease_path = tmp ^ "/mutation";
val reservation = Posix.FileSys.creat (tmp ^ "/reservation", Posix.FileSys.S.irwxu);
val _ = Posix.IO.setfd (reservation, Posix.IO.FD.cloexec);
val pid = G.pid_text (Posix.ProcEnv.getpid ());
val ps_group = HolbuildHash.quote ps ^ " -o pgid= -p ";
val own_group = #output (G.run_shell_output (ps_group ^ pid));
val ready_path = HolbuildHash.quote (tmp ^ "/mutation-ready");
val release_path = HolbuildHash.quote (tmp ^ "/mutation-release");
val mutation = start (fn () => G.with_parent_group (SOME reservation) (fn () =>
  G.run_shell_output_with_mutation_lease
    {lease_path = lease_path,
     script = ps_group ^ "$$ > " ^ ready_path ^
       "; while [ ! -f " ^ release_path ^ " ]; do sleep 0.02; done"}));
val _ = ready "mutation-ready";
val same_group = read (tmp ^ "/mutation-ready") = own_group;
fun mutation_available () = OS.Process.isSuccess (#status (G.run_shell_output
  ("exec 9>" ^ HolbuildHash.quote lease_path ^ "; " ^ G.try_lease_lock ())));
val held = not (mutation_available ());
val _ = TextIO.closeOut (TextIO.openOut (tmp ^ "/mutation-release"));
val result = finish "mutation" mutation;
val _ = Posix.IO.close reservation;
val _ = assert "mutation left the preparation's process group" same_group;
val _ = assert "mutation did not hold the lock" held;
val _ = assert "mutation failed" (OS.Process.isSuccess (#status result));
val _ = assert "completed mutation did not release the lock" (mutation_available ());
fun ends script = Posix.Process.fromStatus (G.run_shell script);
val _ = assert "success was lost" (OS.Process.isSuccess (G.run_shell "exit 0"));
val _ = assert "an exit code was lost" (ends "exit 3" = Posix.Process.W_EXITSTATUS 0w3);
val _ = assert "a signal was lost" (ends "kill -KILL $$" = Posix.Process.W_SIGNALED Posix.Signal.kill);
val _ = assert "a child waited for input"
  (#output (finish "input" (start (fn () => G.run_shell_output "read line || printf end"))) = "end");
val _ = assert "a second reap gave another status"
  (G.run_shell_process NONE NONE "exit 3" (fn (_, reap) => (ignore (reap ()); Posix.Process.fromStatus (reap ())))
   = Posix.Process.W_EXITSTATUS 0w3);

(* The leader is killed while its helper keeps the output open, so the reader
   still blocks when the leader is reaped. *)
val (ended, reader) = finish "reap" (start (fn () =>
  G.run_shell_process NONE NONE (helper "blocked") (fn (process, reap) =>
    let val reader = start (fn () => TextIO.inputAll (G.output_of process))
    in
      ready "blocked";
      G.kill_child Posix.Signal.kill process;
      (Posix.Process.fromStatus (reap ()), reader)
    end)));
val _ = assert "a blocked reader changed the status" (ended = Posix.Process.W_SIGNALED Posix.Signal.kill);
val _ = assert "a blocked reader lost its output" (finish "blocked reader" reader = "helper-ready");
val _ = stopped "blocked";

(* Takes every free descriptor while RUN runs. *)
fun without_descriptors run =
  let
    fun take fds = take (Posix.IO.dup Posix.FileSys.stdin :: fds) handle OS.SysErr _ => fds
    val taken = take []
    fun release () = List.app Posix.IO.close taken
  in (run () before release ()) handle e => (release (); raise e) end;
val _ = assert "a reap without a free descriptor lost the status"
  (G.run_shell_process NONE NONE "exit 3" (fn (process, reap) =>
     (ignore (TextIO.inputAll (G.output_of process));
      Posix.Process.fromStatus (without_descriptors reap))) = Posix.Process.W_EXITSTATUS 0w3);
val _ = assert "a reap without a free descriptor left the child"
  ((ignore (Posix.Process.waitpid_nh (Posix.Process.W_ANY_CHILD, [])); false)
   handle OS.SysErr (_, error) => error = SOME Posix.Error.child);
val _ = assert "a start without a free descriptor was not reported"
  ((ignore (without_descriptors (fn () => G.run_shell "exit 0")); false)
   handle OS.SysErr (message, _) => String.isPrefix "failed to start " message);
val _ = print "process-group cancellation tests passed\n";
val _ = OS.Process.exit OS.Process.success;
