structure HolbuildMcpProcess =
struct

(* A worker process of holbuild mcp, and what its owner does with it. The
   worker is started by HolbuildProcessGroup as holbuild starts its own
   children: in a new session, as the leader of its own process group, with
   a watcher in that group that ends the whole group when this process (the
   owner) or the leader is gone, and with a lease the group holds while it
   lives. The owner enforces the limits from outside: nothing inside the
   worker is relied on to stop it.

   Records live in <cache>/mcp/registry, one file per worker, so that a
   later holbuild can see workers whose owner was killed. *)

structure Table = HolbuildProcessTable

exception Error of string

type limits = {wall_ms : int, cpu_ms : int, rss_mb : int}

datatype outcome =
    Ok of {reply : string, wall_ms : int, cpu_ms : int, peak_rss_mb : int}
  | OverBudget of {budget : string, wall_ms : int, cpu_ms : int, peak_rss_mb : int}
  | Lost of {status : string, wall_ms : int}

(* The leader is the worker itself: the command replaced the leader shell,
   so the worker's process id is also its group and session id. *)
type child =
  {id : string, pid : int, start : string, record : string, lease : string,
   session : string, command : string list, started : Time.time,
   charge_mb : int, role : string,
   (* the write end of the request pipe, when the launcher asked for one *)
   request : {out : TextIO.outstream, replies : TextIO.instream} option,
   (* what HolbuildProcessGroup.register_child_group_checked hands back *)
   active : {id : int, process : HolbuildProcessGroup.child_process, reaped : bool ref}}

val registry_lock = Mutex.mutex ()
(* Ids are unique across the holbuild processes that share a registry: the
   owner's process id and a count within it. *)
val next_id = ref 0

fun ms_since t0 =
  LargeInt.toInt (LargeInt.max (0, Time.toMilliseconds (Time.- (Time.now (), t0))))

fun registry_dir () =
  let
    val root = HolbuildCacheConfig.cache_root ()
    val mcp = OS.Path.concat (root, "mcp")
    val dir = OS.Path.concat (mcp, "registry")
    fun ensure path =
      if OS.FileSys.access (path, []) then () else OS.FileSys.mkDir path
        handle OS.SysErr _ => ()
  in
    ensure mcp; ensure dir; dir
  end

fun quote text = HolbuildHash.quote text
fun command_text command = String.concatWith " " (map quote command)

fun write_atomically path text =
  let
    val temporary = path ^ ".tmp"
    fun remove_temporary () = OS.FileSys.remove temporary handle OS.SysErr _ => ()
    val out = TextIO.openOut temporary
    val written =
      (TextIO.output (out, text); TextIO.closeOut out; true)
        handle e => (TextIO.closeOut out handle IO.Io _ => (); remove_temporary (); raise e)
  in
    if written then () else ();
    OS.FileSys.rename {old = temporary, new = path}
      handle e => (remove_temporary (); raise e)
  end

fun remove_file path = OS.FileSys.remove path handle OS.SysErr _ => ()

(* Posix.Process.pid is abstract; the process table counts in ints. *)
fun to_pid pid = Posix.Process.wordToPid (SysWord.fromInt pid)
fun to_int pid = SysWord.toInt (Posix.Process.pidToWord pid)
fun pid_text pid = Int.toString (to_int pid)

fun owner_pid () = Posix.ProcEnv.getpid ()
fun owner_start () =
  case Table.start_key (to_int (owner_pid ())) of SOME key => key | NONE => ""
fun new_id () =
  let
    val _ = Mutex.lock registry_lock
    val n = !next_id + 1
    val _ = next_id := n
    val _ = Mutex.unlock registry_lock
  in "p" ^ pid_text (owner_pid ()) ^ "-" ^ Int.toString n end

(* The command runs in the leader's place. Before it does, the leader writes
   its own process id, which the owner would not otherwise learn. *)
fun launch_script pidfile command =
  String.concatWith " "
    ["printf '%s\\n' \"$holbuild_group\" > " ^ quote pidfile ^ ";",
     "exec " ^ command_text command]

fun wait_for_pid pidfile =
  let
    val deadline = Time.+ (Time.now (), Time.fromReal 5.0)
    fun read () =
      let val input = TextIO.openIn pidfile
      in (case TextIO.inputLine input of
            SOME line => Int.fromString (String.translate (fn c => if Char.isDigit c then String.str c else "") line)
          | NONE => NONE)
           before TextIO.closeIn input
      end handle IO.Io _ => NONE
           | OS.SysErr _ => NONE
    fun wait () =
      case read () of
          SOME pid => SOME pid
        | NONE =>
            if Time.< (Time.now (), deadline)
            then (OS.Process.sleep (Time.fromReal 0.01); wait ())
            else NONE
  in wait () end

fun record_text ({id, pid, start, session, command, lease, started, charge_mb, role, ...} : child) =
  String.concatWith "\n"
    ["id=" ^ id, "kind=worker", "pid=" ^ Int.toString pid, "start=" ^ start,
     "owner=" ^ pid_text (owner_pid ()), "owner_start=" ^ owner_start (),
     "session=" ^ session, "command=" ^ command_text command, "lease=" ^ lease,
     "charged_mb=" ^ Int.toString charge_mb, "role=" ^ role,
     "started=" ^ Time.toString started] ^ "\n"

(* Removes the record of CHILD; its lease ends with the last process that
   holds it. *)
fun forget ({record, active = {id, ...}, ...} : child) =
  (remove_file record; HolbuildProcessGroup.unregister_child_group id)

(* The two ends of the pipes a worker talks over, as text streams. *)
fun outstream_of fd =
  TextIO.mkOutstream
    (TextIO.StreamIO.mkOutstream
       (Posix.IO.mkTextWriter {fd = fd, name = "request", appendMode = false,
                               chunkSize = 0, initBlkMode = true},
        IO.BLOCK_BUF))

fun instream_of fd =
  TextIO.mkInstream
    (TextIO.StreamIO.mkInstream
       (Posix.IO.mkTextReader {fd = fd, name = "reply", initBlkMode = true}, ""))

fun fd_number fd = SysWord.toInt (Posix.FileSys.fdToWord fd)

(* Launches COMMAND as an owned worker. With requests = true the worker also
   gets two inherited descriptors: it reads requests on the one its
   environment names as HOLMCP_REQUEST_FD and writes replies on the one named
   as HOLMCP_REPLY_FD. The worker's own standard output is free for what HOL
   prints while it compiles, which the run in between may hold back.
   The parent keeps no copy of either child end, so a closed write end is the
   end of the worker's input. *)
fun launch {command, session, requests = wants, cwd, env, quiet, log, charge_mb, role} : child =
  let
    val id = new_id ()
    val dir = registry_dir ()
    val stem = OS.Path.concat (dir, "worker-" ^ id)
    val pidfile = stem ^ ".pid"
    val lease = stem ^ ".lease"
    val record = stem ^ ".rec"
    val _ = remove_file pidfile
    val talk = if wants then SOME (Posix.IO.pipe (), Posix.IO.pipe ()) else NONE
    val settings =
      (case cwd of NONE => "" | SOME path => "cd " ^ quote path ^ " || exit 1; ") ^
      String.concat (List.map (fn (name, value) => "export " ^ name ^ "=" ^ quote value ^ "; ")
                               env)
    (* a job's output is its log: nothing of it is a reply *)
    val redirect = case log of
                       SOME path => " > " ^ quote path ^ " 2>&1"
                     | NONE => if quiet then " 1>&2" else ""
    fun launch_script_for () = launch_script pidfile command ^ redirect
    val script =
      case talk of
          NONE => settings ^ launch_script_for ()
        | SOME ({infd = request_in, ...}, {outfd = reply_out, ...}) =>
            settings ^
            "export HOLMCP_REQUEST_FD=" ^ Int.toString (fd_number request_in) ^ "; " ^
            "export HOLMCP_REPLY_FD=" ^ Int.toString (fd_number reply_out) ^ "; " ^
            launch_script_for ()
    val active as {process, ...} =
      HolbuildProcessGroup.register_child_group_checked NONE
        (fn () =>
           case talk of
               NONE =>
                 HolbuildProcessGroup.launch_shell (owner_pid ()) (SOME lease) script
             | SOME ({infd = request_in, ...}, {outfd = reply_out, ...}) =>
                 HolbuildProcessGroup.with_inherited (SOME request_in)
                   (fn () => HolbuildProcessGroup.with_inherited (SOME reply_out)
                      (fn () => HolbuildProcessGroup.launch_shell (owner_pid ()) (SOME lease) script)))
    (* The child holds its ends now; the parent's copies would keep it from
       ever seeing the end of its input, and from ever seeing its end. *)
    val request =
      case talk of
          NONE => NONE
        | SOME ({infd = request_in, outfd = request_out}, {infd = reply_in, outfd = reply_out}) =>
            (Posix.IO.close request_in;
             Posix.IO.close reply_out;
             SOME {out = outstream_of request_out,
                   replies = instream_of reply_in})
    fun failed message =
      (HolbuildProcessGroup.kill_process_forcefully process;
       ignore (Unix.reap process) handle OS.SysErr _ => ();
       HolbuildProcessGroup.unregister_child_group (#id active);
       remove_file pidfile;
       (case request of SOME {out, replies} =>
                           ((TextIO.closeOut out handle _ => ());
                            (TextIO.closeIn replies handle _ => ()))
                       | NONE => ());
       raise Error message)
    val started = Time.now ()
    val pid =
      case wait_for_pid pidfile of
          SOME pid => pid
        | NONE => failed ("the worker did not start: " ^ command_text command)
    val child =
      {id = id, pid = pid,
       start = (case Table.start_key pid of SOME key => key | NONE => ""),
       record = record, lease = lease, session = session, command = command,
       started = started, charge_mb = charge_mb, role = role,
       request = request, active = active}
  in
    write_atomically record (record_text child); child
  end

fun leader_alive ({pid, start, ...} : child) =
  case Table.find pid of
      SOME {start = seen, ...} => seen = start
    | NONE => false

fun group_alive pid = not (null (Table.group pid))

fun sleep_ms ms = OS.Process.sleep (Time.fromReal (real ms / 1000.0))

(* Waits until PRED holds, in steps of 50 ms, for at most LIMIT_MS; says
   whether PRED holds. *)
fun wait_until pred limit_ms =
  let
    fun wait waited =
      if pred () then true
      else if waited >= limit_ms then false
      else (sleep_ms 50; wait (waited + 50))
  in wait 0 end

fun kill_group pid signal =
  Posix.Process.kill (Posix.Process.K_GROUP (to_pid pid), signal) handle OS.SysErr _ => ()

(* The three degrees, each bounded: SIGINT to the worker alone, then SIGTERM
   to its process group, then SIGKILL to the group. The watcher in the group
   ignores SIGTERM only, and a SIGINT sent to the group could end the
   watcher, so the first signal goes to the worker alone. Returns when no
   process of the group is left, and removes the worker's record. *)
fun stop (child as {pid, active = {process, ...}, ...} : child, grace_ms) =
  let
    val _ =
      if leader_alive child then
        Posix.Process.kill (Posix.Process.K_PROC (to_pid pid), Posix.Signal.int) handle OS.SysErr _ => ()
      else ()
    val _ = wait_until (fn () => not (group_alive pid)) grace_ms
  in
    if group_alive pid then
      let
        val _ = kill_group pid Posix.Signal.term
        val _ = wait_until (fn () => not (group_alive pid)) 1000
      in
        if group_alive pid then
          (kill_group pid Posix.Signal.kill; ignore (wait_until (fn () => not (group_alive pid)) 1000))
        else ()
      end
    else ();
    ignore (Unix.reap process) handle OS.SysErr _ => ();
    forget child
  end

fun status_text status =
  case status of
      Posix.Process.W_EXITED => "0"
    | Posix.Process.W_EXITSTATUS w => Word8.toString w
    | Posix.Process.W_SIGNALED s => "signal " ^ SysWord.toString (Posix.Signal.toWord s)
    | _ => "unknown"

type sample = {cpu_ms : int, rss_kb : int}

(* The CPU time and the summed resident size of the worker's group. *)
fun sample ({pid, ...} : child) : sample =
  let
    val rows = Table.group pid
  in
    {cpu_ms = List.foldl (fn ({cpu_ms, ...} : Table.row, total) => total + cpu_ms) 0 rows,
     rss_kb = List.foldl (fn ({rss_kb, ...} : Table.row, total) => total + rss_kb) 0 rows}
  end

(* Reads the worker's output, one line at a time, until the first complete
   line, the end of its output, or a budget; then ends the worker if a budget
   was crossed. *)
fun await (child as {pid, started, active = {process, ...}, ...} : child) ({wall_ms, cpu_ms, rss_mb} : limits) : outcome =
  let
    val lock = Mutex.mutex ()
    val condition = ConditionVar.conditionVar ()
    val lines = ref ([] : string list)
    val ended = ref false
    fun reader () =
      let
        val input = Unix.textInstreamOf process
        fun loop () =
          case TextIO.inputLine input of
              NONE => ()
            | SOME line =>
                (Mutex.lock lock; lines := !lines @ [line];
                 ConditionVar.broadcast condition; Mutex.unlock lock; loop ())
      in
        loop (); TextIO.closeIn input;
        Mutex.lock lock; ended := true; ConditionVar.broadcast condition; Mutex.unlock lock
      end
      handle e =>
        (Mutex.lock lock handle _ => (); ended := true; ConditionVar.broadcast condition; Mutex.unlock lock handle _ => ())
    val _ = Thread.fork (reader, [])
    (* What has arrived, and whether the worker's output has ended. *)
    fun first_line () =
      let
        val _ = Mutex.lock lock
        val result = case !lines of line :: _ => SOME line | [] => NONE
        val at_end = !ended
      in
        Mutex.unlock lock; (result, at_end)
      end
    fun wait_ahead until =
      let
        val _ = Mutex.lock lock
        (* Wait only when nothing has arrived: a line that came in since the
           last look was announced to nobody, and waiting for the next
           announcement would cost the whole interval.
           A wait reacquires the mutex before it raises, so it is held here. *)
        val _ = (if null (!lines) andalso not (!ended)
                 then ignore (ConditionVar.waitUntil (condition, lock, until)) else (); true)
                  handle e => (Mutex.unlock lock; raise e)
        val _ = Mutex.unlock lock
      in () end
    val deadline = Time.+ (started, Time.fromReal (real wall_ms / 1000.0))
    val rss_limit_kb = rss_mb * 1024
    val peak_kb = ref 0
    fun crossed {cpu_ms = seen, rss_kb} =
      if rss_kb > rss_limit_kb then SOME ("memory", "out_of_memory")
      else if seen > cpu_ms then SOME ("cpu", "timeout")
      else NONE
    (* Reaps the worker and removes its record; says how it ended. *)
    fun finish status_of =
      let
        val status = Unix.reap process handle OS.SysErr _ => OS.Process.failure
        val _ = forget child
      in status_of status end
    fun exit_status status = Posix.Process.fromStatus status
    fun loop (last : (sample * Time.time) option) =
      let
        val (line, at_end) = first_line ()
        val elapsed = ms_since started
      in
        case line of
            SOME reply =>
              let val {cpu_ms = used, rss_kb} = sample child
                  val _ = peak_kb := Int.max (!peak_kb, rss_kb)
                  (* the reply is what was asked for: the worker is stopped *)
                  val _ = stop (child, 500)
              in Ok {reply = String.map (fn c => if c = #"\n" then #" " else c) reply, wall_ms = elapsed,
                     cpu_ms = used, peak_rss_mb = !peak_kb div 1024} end
          | NONE =>
              if at_end then Lost {status = status_text (finish exit_status), wall_ms = elapsed}
              else if Time.< (Time.now (), deadline) then
                let
                  val now = Time.now ()
                  val (current, last) =
                    case last of
                        NONE => (sample child, now)
                      | SOME (s, at) => if Time.- (now, at) > Time.fromReal 1.0 then (sample child, now) else (s, at)
                  val _ = case current of {rss_kb, ...} => peak_kb := Int.max (!peak_kb, rss_kb)
                  val sample_time = Time.+ (last, Time.fromReal 1.0)
                  val until = if Time.< (sample_time, deadline) then sample_time else deadline
                  val _ = wait_ahead until
                in
                  case crossed current of
                      SOME (budget, _) =>
                        OverBudget {budget = budget, wall_ms = ms_since started,
                                  cpu_ms = #cpu_ms current, peak_rss_mb = !peak_kb div 1024}
                    | NONE => loop (SOME (current, last))
                end
              else OverBudget {budget = "wall", wall_ms = elapsed, cpu_ms = #cpu_ms (sample child), peak_rss_mb = !peak_kb div 1024}
      end
    val result = loop NONE
    val _ =
      case result of
          Ok _ => ()
        | Lost _ => ()
        | OverBudget _ => stop (child, 2000)
  in result end

(* A worker with a request pipe, as its owner uses it: one request line out,
   one reply line in. The reader thread takes the worker's output as it
   arrives, so a reply is a line and not the end of the process. *)
type channel =
  {child : child, out : TextIO.outstream, pid : int,
   lock : Mutex.mutex, cv : ConditionVar.conditionVar,
   lines : string list ref, ended : bool ref}

datatype reply =
    Replied of string
  | OverLimit of {budget : string, wall_ms : int, cpu_ms : int, peak_rss_mb : int}
  | EndedWithoutReply of {status : string, wall_ms : int}

fun open_channel (child as {request = SOME {out, replies}, ...} : child) : channel =
      let
        val lock = Mutex.mutex ()
        val cv = ConditionVar.conditionVar ()
        val lines = ref ([] : string list)
        val ended = ref false
        fun reader () =
          let
            val input = replies
            fun loop () =
              case TextIO.inputLine input of
                  NONE => ()
                | SOME line =>
                    (Mutex.lock lock; lines := !lines @ [line];
                     ConditionVar.broadcast cv; Mutex.unlock lock; loop ())
          in
            (loop (); (TextIO.closeIn input handle _ => ());
             Mutex.lock lock; ended := true; ConditionVar.broadcast cv; Mutex.unlock lock)
            handle _ =>
              (Mutex.lock lock; ended := true; ConditionVar.broadcast cv; Mutex.unlock lock)
          end
        val _ = Thread.fork (reader, [])
      in
        {child = child, out = out, pid = #pid child, lock = lock, cv = cv,
         lines = lines, ended = ended}
      end
  | open_channel _ = raise Error "this worker has no request pipe"

fun send ({out, ...} : channel, text) =
  (TextIO.output (out, text ^ "\n"); TextIO.flushOut out)
  handle IO.Io _ => raise Error "the worker's request pipe is closed"

(* One reply line, under the same budgets as await. A budget that is crossed
   ends the worker by stop and is reported as OverLimit. *)
fun receive (channel as {child, lock, cv, lines, ended, ...} : channel)
            ({wall_ms, cpu_ms, rss_mb} : limits) : reply =
  let
    val started = Time.now ()
    val deadline = Time.+ (started, Time.fromReal (real wall_ms / 1000.0))
    val rss_limit_kb = rss_mb * 1024
    val peak_kb = ref 0
    fun take () =
      let
        val _ = Mutex.lock lock
        val result = case !lines of
                         line :: rest => (lines := rest; SOME line)
                       | [] => NONE
        val at_end = !ended
      in
        Mutex.unlock lock; (result, at_end)
      end
    fun wait_ahead until =
      let
        val _ = Mutex.lock lock
        (* as in await: wait only when nothing has arrived *)
        val _ = (if null (!lines) andalso not (!ended)
                 then ignore (ConditionVar.waitUntil (cv, lock, until)) else (); true)
                  handle e => (Mutex.unlock lock; raise e)
        val _ = Mutex.unlock lock
      in () end
    fun crossed {cpu_ms = seen, rss_kb} =
      if rss_kb > rss_limit_kb then SOME "memory"
      else if seen > cpu_ms then SOME "cpu"
      else NONE
    fun finish status_of =
      let
        val status = (Unix.reap (#process (#active child)))
                       handle OS.SysErr _ => OS.Process.failure
          val _ = forget child
      in status_of status end
    fun exit_status status = Posix.Process.fromStatus status
    fun loop (last : (sample * Time.time) option) =
      let
        val (line, at_end) = take ()
        val elapsed = ms_since started
      in
        case line of
            (* a reply is one line: its own line break is not part of it *)
            SOME text =>
              Replied (if size text > 0 andalso String.sub (text, size text - 1) = #"\n"
                       then String.substring (text, 0, size text - 1) else text)
          | NONE =>
              if at_end then
                EndedWithoutReply {status = status_text (finish exit_status), wall_ms = elapsed}
              else if Time.< (Time.now (), deadline) then
                let
                  val now = Time.now ()
                  val (current, last) =
                    case last of
                        NONE => (sample child, now)
                      | SOME (s, at) =>
                          if Time.- (now, at) > Time.fromReal 1.0 then (sample child, now) else (s, at)
                  val _ = peak_kb := Int.max (!peak_kb, #rss_kb current)
                  val sample_time = Time.+ (last, Time.fromReal 1.0)
                  val until = if Time.< (sample_time, deadline) then sample_time else deadline
                  val _ = wait_ahead until
                in
                  case crossed current of
                      SOME budget =>
                        OverLimit {budget = budget, wall_ms = ms_since started,
                                   cpu_ms = #cpu_ms current, peak_rss_mb = !peak_kb div 1024}
                    | NONE => loop (SOME (current, last))
                end
              else OverLimit {budget = "wall", wall_ms = elapsed,
                              cpu_ms = #cpu_ms (sample child), peak_rss_mb = !peak_kb div 1024}
      end
  in loop NONE end

fun close_channel ({out, ...} : channel) = TextIO.closeOut out handle _ => ()

type record =
  {id : string, pid : int, start : string, owner : int, owner_start : string,
   session : string, command : string, path : string,
   charged_mb : int, role : string}

fun lines_of path =
  let val input = TextIO.openIn path
  in String.fields (fn c => c = #"\n") (TextIO.inputAll input) before TextIO.closeIn input
  end handle IO.Io _ => [] | OS.SysErr _ => []

fun field_of line =
  case Substring.position "=" (Substring.full line) of
      (_, after) =>
        let val key = Substring.string (#1 (Substring.position "=" (Substring.full line)))
            val value = Substring.string (Substring.triml 1 after)
        in if key = "" then NONE else SOME (key, value) end

fun parse_record path =
  let
    val fields = List.mapPartial field_of (lines_of path)
    fun value key = Option.map #2 (List.find (fn (k, _) => k = key) fields)
    fun whole key =
      case value key of
          SOME text => Int.fromString text
        | NONE => NONE
  in
    case (value "id", whole "pid", value "start", whole "owner", value "owner_start",
         value "session", value "command") of
        (SOME id, SOME pid, SOME start, SOME owner, SOME owner_start, SOME session, SOME command) =>
          SOME {id = id, pid = pid, start = start, owner = owner, owner_start = owner_start,
                session = session, command = command, path = path,
                charged_mb = (case whole "charged_mb" of SOME n => n | NONE => 0),
                role = (case value "role" of SOME r => r | NONE => "worker")}
      | _ => NONE
  end

(* Every record file of the registry, with its parsed record when the file
   is one. *)
fun files () =
  let
    val dir = registry_dir ()
    val open_dir = OS.FileSys.openDir dir
    fun names acc =
      case OS.FileSys.readDir open_dir of
          NONE => rev acc
        | SOME name => names (name :: acc)
    val names_found = names [] handle e => (OS.FileSys.closeDir open_dir; raise e)
    val _ = OS.FileSys.closeDir open_dir
  in List.filter (fn name => String.isSuffix ".rec" name) names_found end

fun records () = List.map (fn name => (name, parse_record (OS.Path.concat (registry_dir (), name)))) (files ())

(* The live worker of RECORD, NONE when its process is gone or its id was
   reused. *)
fun worker_of ({pid, start, ...} : record) =
  if Table.alive (pid, start) then SOME pid else NONE

(* Ends the live worker of RECORD by the second and the third degree and
   removes its record; says whether there was a worker to end. *)
fun kill_record ({pid, start, path, ...} : record) =
  if Table.alive (pid, start) then
    let
      val _ = kill_group pid Posix.Signal.term
      val _ = wait_until (fn () => not (group_alive pid)) 1000
      val _ = if group_alive pid then kill_group pid Posix.Signal.kill else ()
      val _ = wait_until (fn () => not (group_alive pid)) 1000
    in remove_file path; true end
  else (remove_file path; false)

(* Ends every worker whose owner is gone, and removes the records of workers
   that are gone. Returns how many it ended. *)
fun charged_total () =
  List.foldl
    (fn ((_, rec_opt), total) =>
       case rec_opt of
           NONE => total
         | SOME (r : record) =>
             case worker_of r of
                 SOME _ => total + #charged_mb r
               | NONE => total)
    0 (records ())

fun kill_background_to_fit {max_total_mb, need_mb} =
  let
    fun backgrounds () =
      List.mapPartial
        (fn (_, rec_opt) =>
           case rec_opt of
               NONE => NONE
             | SOME (r : record) =>
                 if #role r = "background" andalso worker_of r <> NONE
                 then SOME r else NONE)
        (records ())
    fun loop () =
      let val total = charged_total () in
        if total + need_mb <= max_total_mb then total
        else
          case backgrounds () of
              [] => total
            | r :: _ => (ignore (kill_record r); loop ())
      end
  in loop () end

fun kill_stale () =
  let
    fun owner_alive ({owner, owner_start, ...} : record) = Table.alive (owner, owner_start)
    fun handle_record (_, record) =
      case record of
          NONE => 0
        | SOME record =>
            if owner_alive record then 0
            else if kill_record record then 1 else 0
  in
    List.foldl (fn (record, total) => total + handle_record record) 0 (records ())
  end

end
