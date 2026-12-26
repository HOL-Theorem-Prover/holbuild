structure HolbuildProcessGroup =
struct

exception Error of string

(* pipe: the read end of the child's stdout and the /dev/null that replaces it,
   until reap_status closes both. *)
type child_pipe = {read : Posix.IO.file_desc, null : Posix.IO.file_desc}
type child_process = {pid : Posix.Process.pid, output : TextIO.instream,
                      pipe : child_pipe option ref, status : OS.Process.status option ref}
(* owner: the thread that launched the child, so a scheduler can stop the
   children of one piece of work (kill_thread_children).  reaped: set, under
   the registry lock, once the child is reaped; nothing signals it after,
   since its pid may then belong to another process.  It is set after the
   reap, not before, so a child that closed its output but runs on can
   still be stopped while its owner waits for it. *)
type active_child = {id : int, owner : Thread.thread, process : child_process, reaped : bool ref}

val active_child_groups = ref ([] : active_child list)
val next_child_id = ref 0
val active_child_mutex = Mutex.mutex ()
val child_output_mutex = Mutex.mutex ()

(* A token lives across a caller's retries, including gaps with no child.
   Cancellation marks it before taking the children to signal. *)
val cancellation_tokens = ref ([] : (Thread.thread * bool ref) list)

fun with_active_child_lock f =
  let
    val _ = Mutex.lock active_child_mutex
    val result = f () before Mutex.unlock active_child_mutex
  in
    result
  end
  handle e => (Mutex.unlock active_child_mutex; raise e)

fun require_uncancelled_locked NONE = ()
  | require_uncancelled_locked (SOME token) = if !token then raise Thread.Interrupt else ()

fun require_uncancelled token =
  with_active_child_lock (fn () => require_uncancelled_locked (SOME token))

val cancellation_tag : bool ref option Universal.tag = Universal.tag ()

fun current_cancellation_token () = Option.join (Thread.getLocal cancellation_tag)

fun with_cancellation_token f =
  let
    val token = ref false
    val _ = with_active_child_lock
      (fn () => cancellation_tokens := (Thread.self (), token) :: !cancellation_tokens)
    val previous = current_cancellation_token ()
    val _ = Thread.setLocal (cancellation_tag, SOME token)
    fun remove () =
      (Thread.setLocal (cancellation_tag, previous);
       with_active_child_lock
         (fn () => cancellation_tokens := List.filter (fn (_, t) => t <> token) (!cancellation_tokens)))
  in
    (f token before remove ()) handle e => (remove (); raise e)
  end

fun register_child_group_checked token launch =
  with_active_child_lock
    (fn () =>
        let
          val _ = require_uncancelled_locked
            (case token of NONE => current_cancellation_token () | SOME _ => token)
          (* spawn_child briefly owns pipe ends that must not leak through
             another concurrent fork/exec.  Serialize only this short launch
             window, then release the registry lock while the child runs. *)
          val process = HolbuildSpawn.with_launch_lock launch
          val id = !next_child_id
          val reaped = ref false
        in
          next_child_id := id + 1;
          active_child_groups := {id = id, owner = Thread.self (), process = process, reaped = reaped} ::
                                 !active_child_groups;
          {id = id, process = process, reaped = reaped}
        end)

fun unregister_child_group id =
  with_active_child_lock
    (fn () => active_child_groups := List.filter (fn {id = active_id, ...} => active_id <> id)
                                                 (!active_child_groups))

fun active_child_group_snapshot () = with_active_child_lock (fn () => !active_child_groups)

fun kill_child signal ({pid, ...} : child_process) =
  Posix.Process.kill (Posix.Process.K_PROC pid, signal) handle OS.SysErr _ => ()

fun kill_process_forcefully process =
  (kill_child Posix.Signal.term process;
   OS.Process.sleep (Time.fromReal 0.2);
   kill_child Posix.Signal.kill process)

(* As kill_process_forcefully, for a registered child that another thread
   reaps: each signal goes only while the child is still unreaped. *)
fun kill_group_forcefully ({process, reaped, ...} : active_child) =
  let fun signal s = with_active_child_lock (fn () => if !reaped then () else kill_child s process)
  in signal Posix.Signal.term; OS.Process.sleep (Time.fromReal 0.2); signal Posix.Signal.kill end

fun cancel_children matches =
  with_active_child_lock
    (fn () =>
        (List.app (fn (owner, token) => if matches owner then token := true else ())
                  (!cancellation_tokens);
         List.filter (fn {owner, ...} => matches owner) (!active_child_groups)))

fun kill_active_child_groups () = List.app kill_group_forcefully (cancel_children (fn _ => true))

(* Stops THREAD's current children and active retry sequences. A new call
   begun after this snapshot gets a new token and may launch children. *)
fun kill_thread_children thread =
  let
    val children =
      cancel_children (fn owner => Thread.equal (owner, thread))
  in
    if null children then ()
    else ignore (Thread.fork (fn () => List.app kill_group_forcefully children, []))
  end

(* Counts cleanups, so code waiting to launch a child (for machine memory)
   can tell that the build stopped while it waited. *)
val cleanups = ref 0

fun cleanup_count () = with_active_child_lock (fn () => !cleanups)

fun cleanup_active_children () =
  (with_active_child_lock (fn () => cleanups := !cleanups + 1);
   kill_active_child_groups ())

fun pid_text pid = LargeInt.toString (SysWord.toLargeInt (Posix.Process.pidToWord pid))

(* macOS ships neither setsid(1) nor flock(1).  Perl is part of its base
   system and exposes both primitives, so fall back to it when the utilities
   are absent.  POSIX::setsid reports failure as -1, which is truthy in Perl,
   hence the explicit comparison. *)

(* Starting a shell for `command -v` costs over 10 ms.  As there, an empty PATH
   entry is the current directory. *)
fun have_command name =
  let
    fun executable dir =
      let val file = OS.Path.concat (dir, name)
      in OS.FileSys.access (file, [OS.FileSys.A_EXEC]) andalso not (OS.FileSys.isDir file) end
      handle OS.SysErr _ => false
  in
    List.exists executable
      (String.fields (fn c => c = #":") (Option.getOpt (OS.Process.getEnv "PATH", "/usr/bin:/bin")))
  end

(* Probes are deterministic, so a racing second probe is harmless. *)
fun probed probe =
  let
    val cached = ref NONE
  in
    fn () =>
      case !cached of
          SOME value => value
        | NONE => let val value = probe () in cached := SOME value; value end
  end

val perl_session_leader =
  ("perl", ["-MPOSIX", "-e",
            "POSIX::setsid() != -1 or die \"setsid: $!\\n\"; " ^
            "exec(\"/bin/sh\", \"-c\", $ARGV[0]) or die \"exec: $!\\n\"", "--"])

val session_leader = probed (fn () =>
  if have_command "setsid" then ("setsid", ["/bin/sh", "-c"])
  else if have_command "perl" then perl_session_leader
  else raise Error ("cannot start a process-group leader: neither setsid " ^
                    "nor perl is available on PATH"))

val perl_lease_lock =
  "perl -MFcntl=:flock -e 'open(my $fh, \">&=9\") or die \"dup: $!\\n\"; " ^
  "flock($fh, LOCK_EX) or die \"flock: $!\\n\"'"

val lease_lock = probed (fn () =>
  if have_command "flock" then "flock -x 9"
  else if have_command "perl" then perl_lease_lock
  else raise Error ("cannot lock a mutation lease: neither flock " ^
                    "nor perl is available on PATH"))

val perl_try_lease_lock =
  "perl -MFcntl=:flock -MErrno=EAGAIN,EWOULDBLOCK -e 'open(my $fh, \">&=9\") or exit 2; " ^
  "exit 0 if flock($fh, LOCK_EX | LOCK_NB); exit ($! == EAGAIN || $! == EWOULDBLOCK ? 1 : 2)'"

(* Exit 1 means contention. Other failures must reach the caller. *)
val try_lease_lock = probed (fn () =>
  if have_command "flock" then "flock -n -x 9"
  else if have_command "perl" then perl_try_lease_lock
  else raise Error ("cannot lock a mutation lease: neither flock " ^
                    "nor perl is available on PATH"))

fun mutation_lease_setup NONE = []
  | mutation_lease_setup (SOME path) =
      ["exec 9>" ^ HolbuildHash.quote path,
       lease_lock (),
       "kill -0 \"$holbuild_parent\" 2>/dev/null || exit 125"]

(* The watcher closes fd 9: it ignores TERM and can outlive the script by a
   few hundred milliseconds, and must not keep holding the mutation lease. *)
(* The EXIT trap keeps this shell alive instead of exec'ing its last command,
   so the watcher is stopped when the script ends. *)
(* A cancelled leader stays a zombie until its output drains. kill -0 alone
   would keep the watcher waiting while a helper still holds stdout open.
   Read proc stat without forking on Linux; its last line and final ') '
   delimiter put the state after even a multiline process name. *)
fun parent_watch_script parent_pid mutation_lease script =
  String.concatWith "\n"
    (["holbuild_parent=" ^ pid_text parent_pid] @
     mutation_lease_setup mutation_lease @
     ["holbuild_leader=$$",
      "holbuild_group=$$",
      "( trap '' TERM",
      "  while kill -0 \"$holbuild_parent\" 2>/dev/null && kill -0 \"$holbuild_leader\" 2>/dev/null; do",
      "    sleep 0.1",
      "    kill -0 \"$holbuild_leader\" 2>/dev/null || break",
      "    if [ -r /proc/self/stat ]; then",
      "      holbuild_stat=",
      "      while IFS= read -r holbuild_line; do holbuild_stat=$holbuild_line; done < \"/proc/$holbuild_leader/stat\"",
      "      case \"${holbuild_stat##*) }\" in Z*) break ;; esac",
      "    else",
      "      case \"$(ps -o stat= -p \"$holbuild_leader\" 2>/dev/null)\" in *Z*) break ;; esac",
      "    fi",
      "  done",
      "  kill -TERM -\"$holbuild_group\" 2>/dev/null",
      "  sleep 0.2",
      "  kill -KILL -\"$holbuild_group\" 2>/dev/null",
      ") </dev/null >/dev/null 2>&1 9>&- &",
      "holbuild_parent_watch=$!",
      "trap 'holbuild_status=$?; kill \"$holbuild_parent_watch\" 2>/dev/null; exit $holbuild_status' EXIT",
      script])

fun output_of ({output, ...} : child_process) = output

fun consume_child_output process output =
  let
    val input = output_of process
    fun loop () =
      let val text = TextIO.input input
      in if text = "" then () else (output text; loop ()) end
  in loop () end

fun copy_child_stdout process =
  let
    fun output text =
      (Mutex.lock child_output_mutex;
       (HolbuildBoundedOutput.text (TextIO.stdOut, text); TextIO.flushOut TextIO.stdOut)
       before Mutex.unlock child_output_mutex)
      handle e => (Mutex.unlock child_output_mutex; raise e)
  in consume_child_output process output end

fun close_on_exec fd = Posix.IO.setfd (fd, Posix.IO.FD.cloexec)

(* Runs script in program's shell, with its stdout on a pipe.  Called with the
   launch lock held.  /dev/null is opened here so that reaping the child needs
   no new descriptor, which the process may not have by then. *)
fun spawn_child (program, args) script : child_process =
  let
    fun fail (reason, error) = raise OS.SysErr ("failed to start " ^ program ^ reason, error)
    fun start () =
      let
        val null = Posix.FileSys.openf ("/dev/null", Posix.FileSys.O_RDONLY, Posix.FileSys.O.flags [])
        val {infd, outfd} = Posix.IO.pipe () handle e => (Posix.IO.close null; raise e)
        val pid =
          (List.app close_on_exec [null, infd, outfd];
           HolbuildSpawn.spawn []
             {program = program, args = args @ ["exec </dev/null\n" ^ script],
              stderr = HolbuildSpawn.Inherit} outfd)
          handle e => (List.app Posix.IO.close [null, infd, outfd]; raise e)
        val _ = Posix.IO.close outfd
      in
        if isSome pid then () else List.app Posix.IO.close [null, infd];
        (pid, {read = infd, null = null})
      end
  in
    case start () handle OS.SysErr (reason, error) => fail (": " ^ reason, error) of
        (NONE, _) => fail ("", NONE)
      | (SOME pid, pipe as {read, ...}) =>
          {pid = pid, pipe = ref (SOME pipe), status = ref NONE,
           output = TextIO.mkInstream (TextIO.StreamIO.mkInstream
             (Posix.IO.mkTextReader {fd = read, name = "child stdout", initBlkMode = true}, ""))}
  end

(* The session leader makes the eventual shell its process-group leader. *)
fun launch_shell parent_pid mutation_lease script =
  spawn_child (session_leader ()) (parent_watch_script parent_pid mutation_lease script)

(* The inverse of Posix.Process.fromStatus, as in Poly/ML's Unix structure.
   The Basis library has none. *)
val os_specific : int * (int * int) -> OS.Process.status =
  RunCall.rtsCallFull2 "PolyOSSpecificGeneral"
fun to_status Posix.Process.W_EXITED = os_specific (16, (1, 0))
  | to_status (Posix.Process.W_EXITSTATUS code) = os_specific (16, (1, Word8.toInt code))
  | to_status (Posix.Process.W_SIGNALED signal) =
      os_specific (16, (2, SysWord.toInt (Posix.Signal.toWord signal)))
  | to_status (Posix.Process.W_STOPPED signal) =
      os_specific (16, (3, SysWord.toInt (Posix.Signal.toWord signal)))

(* Another thread can be blocked reading the output, holding its stream's lock.
   Putting /dev/null in the pipe's place ends its read, so the close can take
   the lock, and keeps the descriptor's number from going to another child's
   pipe while that thread still uses it. *)
fun close_output output {read, null} =
  (HolbuildSpawn.with_launch_lock (fn () =>
     (Posix.IO.dup2 {old = null, new = read}; close_on_exec read));
   Posix.IO.close null;
   TextIO.closeIn output)

(* Once reaped, the pid can be another child's. *)
fun reap_status (process as {pid, output, pipe, status} : child_process) =
  case !status of
      SOME known => known
    | NONE =>
        (Option.app (close_output output) (!pipe before pipe := NONE);
         case HolbuildSpawn.reap pid of
             Posix.Process.W_STOPPED _ => reap_status process
           | ended => let val known = to_status ended in status := SOME known; known end)

(* The launch lock is held here, so clearing close-on-exec hands this one
   descriptor to this child and to no child another thread launches through
   HolbuildSpawn.  A fork that bypasses the launch lock (OS.Process.system)
   in this window also gets it, and holds the reservation until it exits. *)
fun with_inherited NONE launch = launch ()
  | with_inherited (SOME fd) launch =
      let
        fun restore () = Posix.IO.setfd (fd, Posix.IO.FD.cloexec)
        val _ = Posix.IO.setfd (fd, Posix.IO.FD.flags [])
      in
        (launch () before restore ()) handle e => (restore (); raise e)
      end

(* A path lock uses its own descriptor, preserving all of the inherited
   worker and memory leases. The lock helper joins the caller's group. *)
val mutation_shell = probed (fn () =>
  if have_command "flock" then
    fn path => "exec flock -x -- " ^ HolbuildHash.quote path ^ " /bin/sh -c "
  else if have_command "perl" then
    let val lock_and_run =
      "open(my $fh, '>>', shift) or die $!; flock($fh, LOCK_EX) or die $!; " ^
      "fcntl($fh, F_SETFD, 0) or die $!; exec('/bin/sh', '-c', @ARGV) or die $!"
    in fn path =>
      "exec perl -MFcntl=:flock,F_SETFD -e " ^ HolbuildHash.quote lock_and_run ^
      " -- " ^ HolbuildHash.quote path ^ " "
    end
  else raise Error ("cannot lock a mutation lease: neither flock " ^
                    "nor perl is available on PATH"))

val parent_group_lease : Posix.IO.file_desc option Universal.tag = Universal.tag ()
val child_leases : Posix.IO.file_desc list Universal.tag = Universal.tag ()

fun with_child_leases leases run =
  let
    val previous = getOpt (Thread.getLocal child_leases, [])
    fun restore () = Thread.setLocal (child_leases, previous)
    val _ = Thread.setLocal (child_leases, leases @ previous)
  in (run () before restore ()) handle e => (restore (); raise e) end

fun inherit_child_leases extra launch =
  foldr (fn (fd, run) => fn () => with_inherited (SOME fd) run) launch
    (extra @ getOpt (Thread.getLocal child_leases, [])) ()

fun with_parent_group lease run =
  let
    val previous = Option.join (Thread.getLocal parent_group_lease)
    fun restore () = Thread.setLocal (parent_group_lease, previous)
    val _ = Thread.setLocal (parent_group_lease, lease)
  in (run () before restore ()) handle e => (restore (); raise e) end

(* Runs SCRIPT and returns CONSUME (process, reap), where reap () reaps the
   child; consumers reap only through it. *)
fun run_shell_group_checked token mutation_lease inherit script consume =
  let
    val {id, process, reaped} =
      register_child_group_checked token
        (fn () => with_inherited inherit (fn () =>
           inherit_child_leases [] (fn () => launch_shell (Posix.ProcEnv.getpid ()) mutation_lease script)))
    fun cleanup () = unregister_child_group id
    fun mark_reaped () = with_active_child_lock (fn () => reaped := true)
    fun reap () = (reap_status process handle e => (mark_reaped (); raise e)) before mark_reaped ()
    fun abort () =
      (if with_active_child_lock (fn () => !reaped) then ()
       else (kill_process_forcefully process; ignore (reap ()) handle OS.SysErr _ => ());
       cleanup ())
  in
    (consume (process, reap) before cleanup ()) handle e => (abort (); raise e)
  end

fun run_shell_process_checked token mutation_lease inherit script consume =
  case Option.join (Thread.getLocal parent_group_lease) of
      SOME lease =>
        let
          val _ = Option.app require_uncancelled token
          val script =
            case mutation_lease of
                NONE => script
              | SOME path => mutation_shell () path ^ HolbuildHash.quote script
          val process = HolbuildSpawn.with_launch_lock (fn () =>
            with_inherited inherit (fn () =>
              inherit_child_leases [lease] (fn () => spawn_child ("/bin/sh", ["-c"]) script)))
          val reaped = ref false
          fun reap () = (reap_status process before reaped := true)
            handle e => (reaped := true; raise e)
        in
          consume (process, reap)
          handle e =>
            (if !reaped then () else (kill_child Posix.Signal.kill process; ignore (reap ()));
             raise e)
        end
    | _ => run_shell_group_checked token mutation_lease inherit script consume

fun run_shell_process mutation_lease inherit script consume =
  run_shell_process_checked NONE mutation_lease inherit script consume

fun reap_with_output (process, reap) =
  let
    val output = TextIO.inputAll (output_of process)
    val status = reap ()
  in
    {status = status, output = output}
  end

(* inherit is a descriptor the child keeps open for its whole life, such as
   a machine memory lease. *)
fun run_shell_inheriting_checked token inherit on_start script =
  run_shell_process_checked token NONE inherit script
    (fn (process, reap) => (on_start (); copy_child_stdout process; reap ()))

fun run_shell_inheriting inherit = run_shell_inheriting_checked NONE inherit (fn () => ())

fun run_shell script = run_shell_inheriting NONE script

(* As run_shell_inheriting, but once DEADLINE passes the child's group is
   killed: the shell first, whose parent watch then kills the rest of the
   group.  The shell stays unreaped until its output ends, so its pid can't
   be reused while the watcher may still signal it. *)
fun run_shell_inheriting_monitor_checked token inherit on_start expired interval script =
  let
    val mutex = Mutex.mutex ()
    val finished = ref false
    val timed_out = ref false
    fun locked f =
      (Mutex.lock mutex; f () before Mutex.unlock mutex)
      handle e => (Mutex.unlock mutex; raise e)
    fun consume (process, reap) =
      let
        fun watch () =
          if locked (fn () =>
                       !finished orelse
                       (expired () andalso
                        (timed_out := true;
                         kill_process_forcefully process;
                         true)))
          then ()
          else (OS.Process.sleep interval; watch ())
        val _ = on_start ()
        val _ = Thread.fork (watch, [])
        fun finish () = locked (fn () => finished := true)
      in
        (copy_child_stdout process handle e => (finish (); raise e));
        finish ();
        reap ()
      end
    val status = run_shell_process_checked token NONE inherit script consume
  in
    {status = status, timed_out = locked (fn () => !timed_out)}
  end

fun run_shell_inheriting_until_checked token inherit deadline =
  run_shell_inheriting_monitor_checked token inherit (fn () => ())
    (fn () => Time.>= (Time.now (), deadline)) (Time.fromMilliseconds 100)

val run_shell_inheriting_until = run_shell_inheriting_until_checked NONE

fun run_shell_output script = run_shell_process NONE NONE script reap_with_output

(* A child can close stdout before exiting, so keep checking through reap. *)
fun run_shell_output_checking check script =
  let
    val owner = Thread.self ()
    fun consume (process, reap) =
      let
        val mutex = Mutex.mutex ()
        val finished = ref false
        val stopped = ref NONE
        fun locked f =
          (Mutex.lock mutex; f () before Mutex.unlock mutex)
          handle e => (Mutex.unlock mutex; raise e)
        fun still_running () =
          not (!finished) andalso
          ((check (); true) handle e => (stopped := SOME e; kill_thread_children owner; false))
        fun watch () =
          if locked still_running then (OS.Process.sleep (Time.fromMilliseconds 20); watch ())
          else ()
        val _ = Thread.fork (watch, [])
        fun finish () = locked (fn () => (finished := true; !stopped))
        val input = output_of process
        fun read chunks =
          (check ();
           case TextIO.canInput (input, 4096) of
               SOME 0 => String.concat (rev chunks)
             | SOME n => read (TextIO.inputN (input, n) :: chunks)
             | NONE => (OS.Process.sleep (Time.fromMilliseconds 2); read chunks))
        val result =
          (let val output = read [] in {status = reap (), output = output} end)
          handle e => (ignore (finish ()); raise e)
      in (result, finish ()) end
    val _ = check ()
    val (result, stopped) = run_shell_process NONE NONE script consume
  in
    case stopped of SOME error => raise error | NONE => (check (); result)
  end

(* The token check and registration share the cancellation snapshot lock. *)
fun run_shell_output_cancellable token script =
  run_shell_process_checked (SOME token) NONE NONE script reap_with_output

fun run_output (request as {program, args, stderr}) : HolbuildSpawn.result =
  case current_cancellation_token () of
      NONE => HolbuildSpawn.run request
    | SOME token =>
        let
          val redirect = case stderr of
              HolbuildSpawn.Inherit => ""
            | HolbuildSpawn.Merge => " 2>&1"
            | HolbuildSpawn.Discard => " 2>/dev/null"
          val command = "exec " ^ String.concatWith " " (map HolbuildHash.quote (program :: args)) ^ redirect
          val {status, output} = run_shell_output_cancellable token command
        in {status = Posix.Process.fromStatus status, output = output} end

fun run_shell_with_mutation_lease {lease_path, script} =
  run_shell_process (SOME lease_path) NONE script
    (fn (process, reap) => (copy_child_stdout process; reap ()))

fun run_shell_output_with_mutation_lease {lease_path, script} =
  run_shell_process (SOME lease_path) NONE script reap_with_output

end
