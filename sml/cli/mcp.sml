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
  \  holbuild mcp run [--set KEY=VALUE ...] [--wall-ms N] [--cpu-ms N] [--rss-mb N] [--session S] -- COMMAND [ARG ...]\n\
  \  holbuild mcp status\n\
  \  holbuild mcp kill [--id N | --session S | --stale | --all]\n\
  \  holbuild mcp outline FILE   (the declarations of a script, one line each)\n\
  \  holbuild mcp config [--set KEY=VALUE ...]   (the effective MCP configuration, one key=value per line)\n\
  \  holbuild mcp replace FILE NAME   (the script with NAME's proof body replaced by standard input)\n\
  \  holbuild mcp repair [--write] [--closers T,...] [--holyhammer] [--attempt-ms N] [--total-ms N] [--set KEY=VALUE ...] [TARGET ...]\n\
  \  holbuild mcp serve [--set KEY=VALUE ...]   (the MCP server: JSON-RPC on standard input and output)\n\
  \  holbuild mcp skill   (prints the MCP skill, SKILL.md)\n\
  \  holbuild mcp skill install DIR   (copies SKILL.md into DIR)\n\
  \  holbuild mcp rpc [--set KEY=VALUE ...] [--wall-ms N] [--cpu-ms N] [--rss-mb N] [--session S] -- COMMAND [ARG ...]\n\
  \  holbuild mcp probe TEXT   (prints one JSON text as the worker protocol writes it)\n"

fun say text = (TextIO.output (TextIO.stdOut, text); TextIO.flushOut TextIO.stdOut)
fun complain text = (TextIO.output (TextIO.stdErr, "holbuild mcp: " ^ text ^ "\n"); TextIO.flushOut TextIO.stdErr)

(* The nearest manifest above the working directory, NONE outside a project.
   The effective configuration comes from that manifest's [mcp] table, the
   .holconfig.toml beside it and the command's --set flags. *)
fun manifest_above dir =
  case HolbuildManifestUtil.select_manifest_in dir of
      SOME path => SOME path
    | NONE =>
        let val parent = OS.Path.dir dir
        in if parent = dir then NONE else manifest_above parent end

fun local_config_beside manifest =
  case manifest of
      NONE => NONE
    | SOME path =>
        let val candidate = OS.Path.concat (OS.Path.dir path, ".holconfig.toml")
        in if HolbuildFileUtil.readable candidate then SOME candidate else NONE end

fun effective_config flags =
  let val manifest = manifest_above (OS.FileSys.getDir ())
  in HolbuildMcpConfig.effective
       {manifest = manifest, local_config = local_config_beside manifest, flags = flags}
  end

fun split_flag spec =
  let
    val n = size spec
    fun find i =
      if i >= n then NONE
      else if String.sub (spec, i) = #"=" then SOME i
      else find (i + 1)
  in
    case find 0 of
        NONE => NONE
      | SOME i =>
          let
            val key = String.substring (spec, 0, i)
            val value = String.extract (spec, i + 1, NONE)
          in
            if key = "" then NONE else SOME (key, value)
          end
  end

fun flag_pair spec =
  case split_flag spec of
      SOME kv => kv
    | NONE => raise Process.Error ("--set expects KEY=VALUE, not: " ^ spec)

(* --set KEY=VALUE pairs, all the options the config command and serve take. *)
fun flags_only args =
  let
    fun go acc rest =
      case rest of
          [] => rev acc
        | "--set" :: spec :: tail => go (flag_pair spec :: acc) tail
        | ["--set"] => raise Process.Error "--set needs KEY=VALUE"
        | other :: _ => raise Process.Error ("unknown option: " ^ other)
  in go [] args end

(* The --set pairs before --, for run and rpc; the other options are theirs. *)
fun flags_until_dashdash args =
  let
    fun go acc rest =
      case rest of
          [] => rev acc
        | "--" :: _ => rev acc
        | "--set" :: spec :: tail => go (flag_pair spec :: acc) tail
        | ["--set"] => raise Process.Error "--set needs KEY=VALUE"
        | _ :: tail => go acc tail
  in go [] args end

type request = {wall_ms : int, cpu_ms : int, rss_mb : int, session : string, command : string list}

(* A limit may be lowered, never raised: a value above the project's ceiling
   is refused, not clipped. *)
fun parse_run args : request =
  let
    val c = effective_config (flags_until_dashdash args)
    type chosen = {wall : int, cpu : int, rss : int, session : string}
    fun go ({wall, cpu, rss, session} : chosen) args =
      case args of
          "--" :: command =>
            if null command then raise Process.Error "run needs a command after --"
            else {wall_ms = wall, cpu_ms = cpu, rss_mb = rss, session = session, command = command}
        | "--session" :: value :: rest => go {wall = wall, cpu = cpu, rss = rss, session = value} rest
        | "--set" :: _ :: rest => go {wall = wall, cpu = cpu, rss = rss, session = session} rest
        | ["--set"] => raise Process.Error "--set needs KEY=VALUE"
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
    val child = Process.launch {command = command, session = session, requests = false, cwd = NONE, env = [], quiet = false, log = NONE, charge_mb = 0, role = "admin"}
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
    val child = Process.launch {command = command, session = session, requests = true, cwd = NONE, env = [], quiet = false, log = NONE, charge_mb = 0, role = "admin"}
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

fun bool_text b = if b then "true" else "false"

(* The skill shipped beside the source tree, as the worker's sml dir is found. *)
fun skill_path () =
  OS.Path.concat (HolbuildRuntimePaths.compile_source_root, "skills/holbuild-mcp/SKILL.md")

fun read_skill () = HolbuildFileUtil.read_text (skill_path ())

fun skill_command () =
  (let val text = read_skill ()
   in TextIO.output (TextIO.stdOut, text); TextIO.flushOut TextIO.stdOut; OS.Process.success end)
  handle e => (complain ("cannot read the skill at " ^ skill_path () ^ ": " ^ General.exnMessage e);
               OS.Process.failure)

fun skill_install dir =
  if dir = "" then (complain "skill install needs a directory"; OS.Process.failure)
  else
    (let
       val text = read_skill ()
       val _ = HolbuildFileUtil.ensure_dir dir
       val destination = OS.Path.concat (dir, "SKILL.md")
       val _ = HolbuildFileUtil.write_text destination text
     in
       say ("installed " ^ destination ^ "\n");
       OS.Process.success
     end)
    handle e => (complain ("cannot install the skill in " ^ dir ^ ": " ^ General.exnMessage e);
                 OS.Process.failure)

(* The effective configuration from defaults, the manifest, .holconfig.toml
   and --set flags, one key=value per line. *)
fun config_command args =
  (let
     val c : HolbuildMcpConfig.config = effective_config (flags_only args)
     val bg : HolbuildMcpConfig.background = #background c
     val sl : HolbuildMcpConfig.slow = #slow c
     val provers_text =
       String.concatWith "," (map (fn (name, path) => name ^ "=" ^ path) (#provers bg))
     val lines =
       ["enabled=" ^ bool_text (#enabled c),
        "tools=" ^ String.concatWith "," (#tools c),
        "start_from=" ^ String.concatWith "," (#start_from c),
        "prefix_cheat_failed=" ^ bool_text (#prefix_cheat_failed c),
        "max_output_chars=" ^ int_text (#max_output_chars c),
        "max_workers=" ^ int_text (#max_workers c),
        "max_total_mb=" ^ int_text (#max_total_mb c),
        "max_heap_mb=" ^ int_text (#max_heap_mb c),
        "max_rss_mb=" ^ int_text (#max_rss_mb c),
        "max_wall_ms=" ^ int_text (#max_wall_ms c),
        "max_cpu_ms=" ^ int_text (#max_cpu_ms c),
        "idle_minutes=" ^ int_text (#idle_minutes c),
        "cgroup_root=" ^ Option.getOpt (#cgroup_root c, "-"),
        "background.enabled=" ^ bool_text (#enabled bg),
        "background.when=" ^ #when_ bg,
        "background.closers=" ^ String.concatWith "," (#closers bg),
        "background.project_closers=" ^ String.concatWith "," (#project_closers bg),
        "background.applicable_top=" ^ int_text (#applicable_top bg),
        "background.holyhammer=" ^ bool_text (#holyhammer bg),
        "background.provers=" ^ provers_text,
        "background.attempt_ms=" ^ int_text (#attempt_ms bg),
        "background.gap_ms=" ^ int_text (#gap_ms bg),
        "background.total_ms=" ^ int_text (#total_ms bg),
        "background.max_workers=" ^ int_text (#max_workers bg),
        "slow.min_ms=" ^ int_text (#min_ms sl),
        "slow.optimise=" ^ bool_text (#optimise sl)]
   in
     List.app (fn line => say (line ^ "\n")) lines;
     OS.Process.success
   end)
  handle HolbuildManifestUtil.Error message => (complain message; OS.Process.failure)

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

(* holbuild mcp repair: one-shot background search over the targets' theory
   scripts, optionally writing found tactics and keeping only build-accepted
   writes.  Its own flags override the effective [mcp] configuration for this
   run. *)
fun parse_repair args =
  let
    fun positive flag value =
      case Int.fromString value of
          SOME n => if n > 0 then n
                    else raise Process.Error (flag ^ " must be a positive whole number")
        | NONE => raise Process.Error (flag ^ " needs a whole number")
    fun parse_closers value =
      List.filter (fn s => s <> "")
        (List.map HolbuildMcpScript.trim (HolbuildMcpConfig.split_comma value))
    fun go {write, closers, holyhammer, attempt_ms, total_ms} set_flags targets rest =
      case rest of
          [] => {options = {write = write, closers = closers,
                            holyhammer = holyhammer, attempt_ms = attempt_ms,
                            total_ms = total_ms},
                 set_flags = rev set_flags, targets = rev targets}
        | "--write" :: more =>
            go {write = true, closers = closers, holyhammer = holyhammer,
                attempt_ms = attempt_ms, total_ms = total_ms} set_flags targets more
        | "--holyhammer" :: more =>
            go {write = write, closers = closers, holyhammer = true,
                attempt_ms = attempt_ms, total_ms = total_ms} set_flags targets more
        | "--closers" :: value :: more =>
            go {write = write, closers = SOME (parse_closers value), holyhammer = holyhammer,
                attempt_ms = attempt_ms, total_ms = total_ms} set_flags targets more
        | ["--closers"] => raise Process.Error "--closers needs tactic texts separated by commas"
        | "--attempt-ms" :: value :: more =>
            go {write = write, closers = closers, holyhammer = holyhammer,
                attempt_ms = SOME (positive "--attempt-ms" value), total_ms = total_ms}
               set_flags targets more
        | ["--attempt-ms"] => raise Process.Error "--attempt-ms needs a whole number"
        | "--total-ms" :: value :: more =>
            go {write = write, closers = closers, holyhammer = holyhammer,
                attempt_ms = attempt_ms, total_ms = SOME (positive "--total-ms" value)}
               set_flags targets more
        | ["--total-ms"] => raise Process.Error "--total-ms needs a whole number"
        | "--set" :: spec :: more =>
            go {write = write, closers = closers, holyhammer = holyhammer,
                attempt_ms = attempt_ms, total_ms = total_ms}
               (flag_pair spec :: set_flags) targets more
        | ["--set"] => raise Process.Error "--set needs KEY=VALUE"
        | flag :: more =>
            (case split_flag flag of
                 SOME ("--closers", value) =>
                   go {write = write, closers = SOME (parse_closers value), holyhammer = holyhammer,
                       attempt_ms = attempt_ms, total_ms = total_ms} set_flags targets more
               | SOME ("--attempt-ms", value) =>
                   go {write = write, closers = closers, holyhammer = holyhammer,
                       attempt_ms = SOME (positive "--attempt-ms" value), total_ms = total_ms}
                      set_flags targets more
               | SOME ("--total-ms", value) =>
                   go {write = write, closers = closers, holyhammer = holyhammer,
                       attempt_ms = attempt_ms, total_ms = SOME (positive "--total-ms" value)}
                      set_flags targets more
               | SOME _ => raise Process.Error ("unknown option: " ^ flag)
               | NONE =>
                   if String.isPrefix "-" flag then raise Process.Error ("unknown option: " ^ flag)
                   else go {write = write, closers = closers, holyhammer = holyhammer,
                            attempt_ms = attempt_ms, total_ms = total_ms}
                           set_flags (flag :: targets) more)
    val start = {write = false, closers = NONE, holyhammer = false,
                 attempt_ms = NONE, total_ms = NONE}
  in go start [] [] args end

fun repair_command args =
  let
    val parsed = parse_repair args
    val base = effective_config (#set_flags parsed)
    val config = HolbuildMcpRepair.with_options base (#options parsed)
    val _ = HolbuildMcpSupervisor.effective_config := config
  in
    HolbuildMcpRepair.run {config = config, write = #write (#options parsed),
                           targets = #targets parsed}
  end

fun dispatch args : OS.Process.status =
  let val _ = watch_signals () in
   case args of
       "run" :: rest => run_command (parse_run rest)
     | "config" :: rest => config_command rest
     | "probe" :: rest => probe rest
     | "outline" :: [path] => outline_command path
     | "replace" :: [path, name] => replace_command (path, name)
     | "repair" :: rest => repair_command rest
     | ["skill"] => skill_command ()
     | ["skill", "install", dir] => skill_install dir
     | "serve" :: rest =>
         let val c = effective_config (flags_only rest)
         in (HolbuildMcpSupervisor.serve c; OS.Process.success) end
     | "rpc" :: rest => rpc_command (parse_run rest)
     | ["status"] => status ()
     | "kill" :: rest => kill rest
     | _ => (say usage; OS.Process.failure)
  end
  handle Process.Error message => (complain message; OS.Process.failure)
       | HolbuildManifestUtil.Error message => (complain message; OS.Process.failure)
       | HolbuildMcpRepair.Error message => (complain message; OS.Process.failure)

(* Every command ends the process, as holbuild's other commands do. *)
val status = ref OS.Process.success
fun run args =
  (status := dispatch args; OS.Process.exit (!status))

end
