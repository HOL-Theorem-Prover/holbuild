structure HolbuildCliMcp =
struct

(* holbuild mcp: the worker processes of the MCP server. Until that server's
   transport exists, the command has three parts of its own: run a command
   as an owned worker under limits and print what happened, list workers,
   and end them. *)

structure Process = HolbuildMcpProcess
structure Table = Process.Table

val usage =
  "Usage:\n\
  \  holbuild mcp run [--wall-ms N] [--cpu-ms N] [--rss-mb N] [--session S] -- COMMAND [ARG ...]\n\
  \  holbuild mcp status\n\
  \  holbuild mcp kill [--id N | --session S | --stale | --all]\n\
  \  holbuild mcp outline FILE   (the declarations of a script, one line each)\n\
  \  holbuild mcp replace FILE NAME   (the script with NAME's proof body replaced by standard input)\n\
  \  holbuild mcp serve   (the MCP server: JSON-RPC on standard input and output)\n\
  \  holbuild mcp rpc [--wall-ms N] [--cpu-ms N] [--rss-mb N] [--session S] -- COMMAND [ARG ...]\n\
  \  holbuild mcp probe TEXT   (prints one JSON text as the worker protocol writes it)\n"

fun say text = (TextIO.output (TextIO.stdOut, text); TextIO.flushOut TextIO.stdOut)
fun complain text = (TextIO.output (TextIO.stdErr, "holbuild mcp: " ^ text ^ "\n"); TextIO.flushOut TextIO.stdErr)

val defaults = HolbuildMcpConfig.defaults

(* The nearest manifest above the working directory, NONE outside a project.
   The worker limits are the [mcp] table of that manifest when it has one. *)
fun manifest_above dir =
  case HolbuildManifestUtil.select_manifest_in dir of
      SOME path => SOME path
    | NONE =>
        let val parent = OS.Path.dir dir
        in if parent = dir then NONE else manifest_above parent end

fun ceilings () =
  case manifest_above (OS.FileSys.getDir ()) of
      NONE => defaults
    | SOME path =>
        HolbuildMcpConfig.config_of_manifest_text (HolbuildFileUtil.read_text path)
        handle HolbuildManifestUtil.Error message =>
          (complain ("using the default worker limits: " ^ message); defaults)

type request = {wall_ms : int, cpu_ms : int, rss_mb : int, session : string, command : string list}

(* A limit may be lowered, never raised: a value above the project's ceiling
   is refused, not clipped. *)
fun parse_run args : request =
  let
    val c = ceilings ()
    type chosen = {wall : int, cpu : int, rss : int, session : string}
    fun go ({wall, cpu, rss, session} : chosen) args =
      case args of
          "--" :: command =>
            if null command then raise Process.Error "run needs a command after --"
            else {wall_ms = wall, cpu_ms = cpu, rss_mb = rss, session = session, command = command}
        | "--session" :: value :: rest => go {wall = wall, cpu = cpu, rss = rss, session = value} rest
        | flag :: value :: rest =>
            let
              fun refused ceiling =
                raise Process.Error (flag ^ " must be a whole number from 1 to " ^ Int.toString ceiling)
              fun limit ceiling set =
                case Int.fromString value of
                    NONE => raise Process.Error (flag ^ " needs a whole number")
                  | SOME n =>
                      if n < 1 orelse n > ceiling then refused ceiling else set n
              fun set_wall n = go {wall = n, cpu = cpu, rss = rss, session = session} rest
              fun set_cpu n = go {wall = wall, cpu = n, rss = rss, session = session} rest
              fun set_rss n = go {wall = wall, cpu = cpu, rss = n, session = session} rest
            in
              if flag = "--wall-ms" then limit (#max_wall_ms c) set_wall
              else if flag = "--cpu-ms" then limit (#max_cpu_ms c) set_cpu
              else if flag = "--rss-mb" then limit (#max_rss_mb c) set_rss
              else raise Process.Error ("unknown option: " ^ flag)
            end
        | [other] => raise Process.Error ("unknown option: " ^ other)
        | [] => raise Process.Error "run needs a command after --"
  in
    go {wall = #max_wall_ms c, cpu = #max_cpu_ms c, rss = #max_rss_mb c, session = ""} args
  end

(* A SIGINT or SIGTERM to this process ends its worker by the first degree
   before the run reports; the outcome then says that it was cancelled. *)
val cancelled = ref false
val current = ref (NONE : Process.child option)

fun cancel _ =
  (cancelled := true;
   case !current of
       SOME child =>
         let
           val _ = Posix.Process.kill (Posix.Process.K_PROC (Posix.Process.wordToPid (SysWord.fromInt (#pid child))),
                                       Posix.Signal.int)
                     handle OS.SysErr _ => ()
         in () end
     | NONE => ())

fun watch_signals () =
  let
    val _ = ignore (Signal.signal (Posix.Signal.int, Signal.SIG_HANDLE cancel))
    val _ = ignore (Signal.signal (Posix.Signal.term, Signal.SIG_HANDLE cancel))
  in () end

fun int_text n = Int.toString n

fun run_command ({wall_ms, cpu_ms, rss_mb, session, command} : request) =
  let
    val child = Process.launch {command = command, session = session, requests = false, cwd = NONE, env = [], quiet = false, log = NONE}
    val _ = current := SOME child
    val outcome = Process.await child {wall_ms = wall_ms, cpu_ms = cpu_ms, rss_mb = rss_mb}
      handle e => (current := NONE; PolyML.Exception.reraise e)
    val cancelled_now = !cancelled
    fun line {kind, budget, wall, cpu, peak, reply, status} =
      "holbuild mcp: kind=" ^ kind ^ " budget=" ^ budget ^ " wall_ms=" ^ int_text wall ^
      " cpu_ms=" ^ int_text cpu ^ " peak_rss_mb=" ^ int_text peak ^ " reply=" ^ reply ^
      " status=" ^ status ^ " id=" ^ #id child ^ " pid=" ^ int_text (#pid child) ^ "\n"
    val text =
      case outcome of
          Process.Ok {reply, wall_ms, cpu_ms, peak_rss_mb} =>
            line {kind = "ok", budget = "-", wall = wall_ms, cpu = cpu_ms, peak = peak_rss_mb,
                  reply = String.map (fn c => if c = #" " then c else if Char.isPrint c then c else #" ") reply, status = "-"}
        | Process.OverBudget {budget, wall_ms, cpu_ms, peak_rss_mb} =>
            line {kind = if cancelled_now then "cancelled"
                         else if budget = "memory" then "out_of_memory" else "timeout",
                  budget = budget,
                  wall = wall_ms, cpu = cpu_ms, peak = peak_rss_mb, reply = "-", status = "-"}
        | Process.Lost {status, wall_ms} =>
            let val {cpu_ms, rss_kb} = Process.sample child
            in line {kind = if cancelled_now then "cancelled" else "worker_lost", budget = "-", wall = wall_ms,
                     cpu = cpu_ms, peak = rss_kb div 1024, reply = "-", status = status} end
  in
    current := NONE;
    say text;
    case outcome of
        Process.Ok _ => OS.Process.success
      | _ => OS.Process.failure
  end

(* Forward each line of standard input to the worker as one request and
   report the reply, under the same limits as run. The end of standard input
   is the end of the session: the worker is ended and nothing is left. *)
fun rpc_command ({wall_ms, cpu_ms, rss_mb, session, command} : request) =
  let
    val child = Process.launch {command = command, session = session, requests = true, cwd = NONE, env = [], quiet = false, log = NONE}
    val channel = Process.open_channel child
    fun report text = say ("holbuild mcp: " ^ text ^ "\n")
    fun each line =
      let val request = String.substring (line, 0, size line - 1)
      in
        Process.send (channel, request);
        case Process.receive channel {wall_ms = wall_ms, cpu_ms = cpu_ms, rss_mb = rss_mb} of
            Process.Replied reply =>
              (report ("kind=replied reply=" ^ reply); each (valOf (TextIO.inputLine TextIO.stdIn)))
          | Process.OverLimit {budget, wall_ms = wall, cpu_ms = cpu, peak_rss_mb} =>
              (report ("kind=" ^ (if budget = "memory" then "out_of_memory" else "timeout") ^
                       " budget=" ^ budget ^ " wall_ms=" ^ int_text wall ^ " cpu_ms=" ^ int_text cpu ^
                       " peak_rss_mb=" ^ int_text peak_rss_mb);
               OS.Process.failure)
          | Process.EndedWithoutReply {status, wall_ms = wall} =>
              (report ("kind=worker_lost status=" ^ status ^ " wall_ms=" ^ int_text wall);
               OS.Process.failure)
      end
      handle Option => OS.Process.success
    val status = each (valOf (TextIO.inputLine TextIO.stdIn)) handle Option => OS.Process.success
  in
    Process.stop (child, 1000);
    status
  end

(* The declarations of a script, one line each: kind, name, the byte range of
   its proof body, and its statement. A maintenance view of the reader. *)
fun outline_command path =
  let
    val input = TextIO.openIn path
    val text = TextIO.inputAll input
    val _ = TextIO.closeIn input
    fun body_line NONE = "-"
      | body_line (SOME {start, stop, cheat}) =
          Int.toString start ^ ":" ^ Int.toString stop ^ (if cheat then " cheat" else "")
    val rows = HolbuildMcpScript.outline text
    fun print_row ({kind, name, statement, body} : HolbuildMcpScript.declaration) =
      say (kind ^ "\t" ^ name ^ "\t" ^ body_line body ^ "\t" ^ statement ^ "\n")
  in
    List.app print_row rows;
    OS.Process.success
  end
  handle HolbuildMcpScript.Error message => (complain message; OS.Process.failure)

(* The script with one declaration's proof body replaced by what standard
   input holds; everything else is copied unchanged. *)
fun replace_command (path, name) =
  let
    val input = TextIO.openIn path
    val text = TextIO.inputAll input
    val _ = TextIO.closeIn input
    val body = TextIO.inputAll TextIO.stdIn
    val declaration = HolbuildMcpScript.find_declaration (text, name)
    val replaced = HolbuildMcpScript.replace_body (text, declaration, body)
  in
    TextIO.output (TextIO.stdOut, replaced);
    OS.Process.success
  end
  handle HolbuildMcpScript.Error message => (complain message; OS.Process.failure)

fun status () =
  let
    val now = Time.now ()
    fun describe (name, record) =
      case record of
          NONE => say ("record " ^ name ^ " unreadable\n")
        | SOME (record as {id, pid, session, owner, owner_start, path, ...} : Process.record) =>
            let
              val rows = Table.group pid
              val rss_kb = List.foldl (fn ({rss_kb, ...} : Table.row, total) => total + rss_kb) 0 rows
              val cpu_ms = List.foldl (fn ({cpu_ms, ...} : Table.row, total) => total + cpu_ms) 0 rows
              val live = isSome (Process.worker_of record)
              (* one more process than the worker is the watcher *)
              val extra = Int.max (0, length rows - 1)
              val age_s = Real.round (Time.toReal (Time.- (now, OS.FileSys.modTime path)))
              fun yes b = if b then "yes" else "no"
            in
              say ("worker id=" ^ id ^ " pid=" ^ int_text pid ^ " session=" ^ session ^
                   " owner=" ^ (if Table.alive (owner, owner_start) then "alive" else "gone") ^
                   " live=" ^ yes live ^ " age_s=" ^ int_text age_s ^ " rss_mb=" ^ int_text (rss_kb div 1024) ^
                   " cpu_ms=" ^ int_text cpu_ms ^ " extra=" ^ int_text extra ^ "\n")
            end
    val all = Process.records ()
    val live =
      List.length (List.mapPartial (fn (_, r) => Option.mapPartial Process.worker_of r) all)
  in
    app describe all;
    say ("workers=" ^ int_text live ^ "\n");
    OS.Process.success
  end

fun kill args =
  let
    fun matches ({id, session, owner, owner_start, ...} : Process.record) =
      case args of
          ["--all"] => true
        | ["--stale"] => not (Table.alive (owner, owner_start))
        | ["--id", wanted] => id = wanted
        | ["--session", wanted] => session = wanted
        | _ => raise Process.Error "kill takes one of --id N, --session S, --stale or --all"
    fun handle_record (name, record) =
      case record of
          NONE => (complain ("record " ^ name ^ " is unreadable"); 0)
        | SOME record => if matches record then (if Process.kill_record record then 1 else 0) else 0
    val ended = List.foldl (fn (r, total) => total + handle_record r) 0 (Process.records ())
  in
    say ("holbuild mcp: ended=" ^ int_text ended ^ "\n");
    OS.Process.success
  end

(* Prints a JSON text as the worker protocol writes it. The check of the
   JSON library in isolation; no worker is involved. *)
fun probe_json text =
      let
        val line = HolbuildMcpJson.encode (HolbuildMcpJson.decode text) ^ "\n"
      in
        TextIO.output (TextIO.stdOut, line)
      ; OS.Process.success
      end
      handle HolbuildMcpJson.NotJson message => (complain message; OS.Process.failure)

(* The text is one argument, not an option: a global option parser in
   front of the command words takes every --word it does not know. *)
fun probe [text] = probe_json text
  | probe other = raise Process.Error ("probe takes one JSON text as its only argument, not: " ^ String.concatWith " " other)

fun dispatch args : OS.Process.status =
  let val _ = watch_signals () in
   case args of
       "run" :: rest => run_command (parse_run rest)
     | "probe" :: rest => probe rest
     | "outline" :: [path] => outline_command path
     | "replace" :: [path, name] => replace_command (path, name)
     | ["serve"] => (HolbuildMcpSupervisor.serve (); OS.Process.success)
     | "rpc" :: rest => rpc_command (parse_run rest)
     | ["status"] => status ()
     | "kill" :: rest => kill rest
     | _ => (say usage; OS.Process.failure)
  end
  handle Process.Error message => (complain message; OS.Process.failure)

(* Every command ends the process, as holbuild's other commands do. *)
val status = ref OS.Process.success
fun run args =
  (status := dispatch args; OS.Process.exit (!status))

end
