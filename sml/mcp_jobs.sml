(* Build jobs of holbuild mcp: a holbuild build (or check) run as an owned
   worker of the phase 1 kind, so the same limits, the same group, the same
   watcher and the same end-of-process discipline hold. A job's verdict is the
   only thing that makes a theorem part of a theory. *)

structure HolbuildMcpJobs =
struct

structure Process = HolbuildMcpProcess

type state = {id : string, log : string, started : Time.time,
              child : Process.child,
              outcome : Process.outcome option ref, mutable : bool ref}

val jobs : state list ref = ref []
val next_job = ref 1

fun log_dir () =
  let val dir = OS.Path.concat (HolbuildMcpProcess.registry_dir (), "jobs")
  in
    (if OS.FileSys.access (dir, []) then () else OS.FileSys.mkDir dir)
    handle OS.SysErr _ => ();
    dir
  end

fun start {project, targets, mode, limits, cheat_failures, charge_mb} =
  let
    val id = "job" ^ Int.toString (!next_job)
    val _ = next_job := !next_job + 1
    val owner = LargeInt.toString (SysWord.toLargeInt (Posix.Process.pidToWord (Posix.ProcEnv.getpid ())))
    val stamp = LargeInt.toString (Time.toMilliseconds (Time.now ()))
    val log = OS.Path.concat (log_dir (), id ^ "-" ^ owner ^ "-" ^ stamp ^ ".log")
    val command = [CommandLine.name (), if mode = "check" then "check" else "build", "-j2"] @
                  (if cheat_failures then ["--cheat-failures"] else []) @ targets
    val child = Process.launch {command = command, session = id, requests = false,
                                cwd = SOME project, env = [("HOLBUILD_STATUS", "0")],
                                quiet = false, log = SOME log,
                                charge_mb = charge_mb, role = "build"}
    val outcome = ref NONE
    val state = {id = id, log = log, started = Time.now (), child = child,
                 outcome = outcome, mutable = ref true}
    fun run () =
      let val result = Process.await child limits
      in
        outcome := SOME result;
        #mutable state := false
      end
      handle _ => (outcome := SOME (Process.Lost {status = "exception", wall_ms = 0});
                   #mutable state := false)
    val _ = Thread.fork (run, [])
  in
    jobs := state :: !jobs; state
  end

fun find id = List.find (fn ({id = key, ...} : state) => key = id) (!jobs)

fun stop ({child, outcome, ...} : state) =
  if Option.isSome (!outcome) then ()
  else ((Process.stop (child, 1000)) handle _ => ())

fun active_count () =
  List.length (List.filter (fn ({outcome, ...} : state) =>
    case !outcome of NONE => true | SOME _ => false) (!jobs))

(* Waits until the job has an outcome, sampling every 50 ms. *)
fun wait ({outcome, started, ...} : state, wall_ms) =
  let
    val deadline = Time.+ (Time.now (), Time.fromReal (real wall_ms / 1000.0))
    fun loop () =
      case !outcome of
          SOME result => SOME result
        | NONE => if Time.< (Time.now (), deadline) then (OS.Process.sleep (Time.fromReal 0.05); loop ()) else NONE
  in loop () end

fun state_name NONE = "running"
  | state_name (SOME (Process.Ok _)) = "proved"
  | state_name (SOME (Process.Lost {status, ...})) = if status = "0" then "proved" else "failed"
  | state_name (SOME (Process.OverBudget {budget, ...})) =
      if budget = "memory" then "out_of_memory" else "timeout"

fun state_of ({outcome, ...} : state) = state_name (!outcome)

(* The last lines of a job's log: the build's own diagnostic, for a client
   that cannot read the registry. *)
fun log_tail log =
  let
    fun read_all input = TextIO.inputAll input before TextIO.closeIn input
    val text =
      let val input = TextIO.openIn log in
        read_all input handle e => (TextIO.closeIn input handle _ => (); raise e)
      end
    val lines = String.fields (fn c => c = #"\n") text
    val n = length lines
  in String.concatWith "\n" (List.drop (lines, Int.max (0, n - 40))) end
  handle _ => ""

fun describe (state as {id, log, outcome, started, ...} : state) =
  [("job", JSON.STRING id), ("state", JSON.STRING (state_name (!outcome))),
   ("log", JSON.STRING log),
   ("tail", JSON.STRING (case !outcome of NONE => "" | SOME _ => log_tail log)),
   ("wall_ms", JSON.INT (IntInf.fromInt (case !outcome of
                                            SOME (Process.Ok {wall_ms, ...}) => wall_ms
                                          | SOME (Process.Lost {wall_ms, ...}) => wall_ms
                                          | SOME (Process.OverBudget {wall_ms, ...}) => wall_ms
                                          | NONE => HolbuildMcpProcess.ms_since started)))]

end
