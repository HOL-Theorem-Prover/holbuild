(* The MCP server of holbuild mcp: JSON-RPC over standard input and output,
   one object per line, with the tools of the first part (design §7.6). Each
   HOL session is one worker of HolbuildMcpProcess, started from a theory's
   checkpoint; the tools ask it to hold and step goals, and every proof it
   reports has been through HOL's kernel. *)

structure HolbuildMcpSupervisor =
struct

structure Process = HolbuildMcpProcess
structure Json = HolbuildMcpJson

(* --- proof plans -------------------------------------------------------- *)

(* The file tools ask commands.sml for a theorem's proof-IR plan through
   plan_hook; commands.sml installs the hook, which is why this module needs
   no compile-time reference to HolbuildCliExecutionPlan. The hook is lazy:
   nothing is loaded unless plan_for is called. *)
(* theorem and statement as written in the script; tactic_start is the file
   offset of the theorem's tactic text, which every IR step span is relative
   to; steps are the raw analyser IR nodes. *)
type plan = {theorem : string, statement : string, tactic_start : int,
             steps : HolbuildProofIr.step list}

val plan_hook : ({file : string, theorem : string} -> plan option) ref =
  ref (fn _ => NONE)

fun plan_for args = (!plan_hook) args

(* Hooks from the file tools and the build tool to the background search;
   the background functions are defined after the proof cache below. *)
val background_open_hook : (string * string -> unit) ref = ref (fn _ => ())
val background_build_hook : (string * bool * string * string list -> unit) ref = ref (fn _ => ())

val protocol_version = "2025-06-18"
val server_version = "1"

(* --- reading a script, without the analyser ----------------------------- *)

fun read_text path =
  let
    val input = TextIO.openIn path
    val text = TextIO.inputAll input
  in
    (TextIO.closeIn input; text)
  end

(* The names a script's own open lines bring in: `open A B;` before the
   first theorem. Comments are dropped and strings are skipped. *)
fun script_opens text =
  let
    fun strip [] = []
      | strip (#"(" :: #"*" :: rest) = strip (skip_comment rest)
      | strip (#"\"" :: rest) = skip_string rest
      | strip (c :: rest) = c :: strip rest
    and skip_comment [] = []
      | skip_comment (#"*" :: #")" :: rest) = rest
      | skip_comment (_ :: rest) = skip_comment rest
    and skip_string [] = []
      | skip_string (#"\\" :: _ :: rest) = skip_string rest
      | skip_string (#"\"" :: rest) = strip rest
      | skip_string (_ :: rest) = skip_string rest
    fun token chars acc =
      case chars of
          [] => (implode (rev acc), [])
        | c :: rest =>
            if Char.isSpace c then (implode (rev acc), rest)
            else if c = #";" then (implode (rev acc), #";" :: rest)
            else token rest (c :: acc)
    fun words [] acc = rev acc
      | words chars acc =
          let
            fun skip_space [] = []
              | skip_space (c :: more) = if Char.isSpace c then skip_space more else c :: more
            val rest = skip_space chars
            val (word, more) = token rest []
          in
            if word = "" then rev acc else words more (word :: acc)
          end
    (* An open line ends at a semicolon, or, written without one, at the
       first word that is not a structure name: a keyword or other code. *)
    val keywords = ["val", "fun", "local", "in", "end", "open", "structure", "type",
                    "datatype", "exception", "infix", "infixl", "infixr", "let",
                    "Theorem", "Triviality", "Definition", "Inductive", "CoInductive",
                    "Datatype", "Type", "Overload", "Proof", "QED", "End"]
    fun is_name word =
      word <> "" andalso Char.isAlpha (String.sub (word, 0)) andalso
      List.all (fn c => Char.isAlphaNum c orelse c = #"_" orelse c = #"'" orelse c = #".")
               (String.explode word) andalso
      not (List.exists (fn k => k = word) keywords)
    fun names [] acc = rev acc
      | names ("open" :: rest) acc =
          let
            fun take [] found = (rev found, [])
              | take (";" :: more) found = (rev found, more)
              | take (name :: more) found =
                  if is_name name then take more (name :: found) else (rev found, name :: more)
            val (found, more) = take rest []
          in
            names more (rev found @ acc)
          end
      | names (_ :: rest) acc = names rest acc
  in
    names (words (strip (String.explode text)) []) []
  end

(* What a `Theory X` header brings into scope without open lines: HOL's
   standard libraries, each `Ancestors` theory and each `Libs` library. *)
fun strip_comments text =
  let
    fun strip [] = []
      | strip (#"(" :: #"*" :: rest) = strip (skip_comment rest)
      | strip (#"\"" :: rest) = strip (skip_string rest)
      | strip (c :: rest) = c :: strip rest
    and skip_comment [] = []
      | skip_comment (#"*" :: #")" :: rest) = rest
      | skip_comment (_ :: rest) = skip_comment rest
    and skip_string [] = []
      | skip_string (#"\\" :: _ :: rest) = skip_string rest
      | skip_string (#"\"" :: rest) = strip rest
      | skip_string (_ :: rest) = skip_string rest
  in strip (String.explode text) end

fun header_opens text =
  let
    val clean = implode (strip_comments text)
    val lines = String.fields (fn c => c = #"\n") clean
    fun tokens line = String.tokens (fn c => Char.isSpace c orelse c = #"[" orelse c = #"]") line
    val token_lines = List.map tokens lines
    val is_header_line =
      fn ["Theory", name] => name <> ""
       | _ => false
    val header_found = List.exists is_header_line token_lines
    val after_header =
      let
        fun drop [] = []
          | drop (l :: rest) = if is_header_line l then l :: rest else drop rest
      in drop token_lines end
    val words = List.concat after_header
    val stops = ["Theory", "Ancestors", "Libs", "Definition", "Theorem", "Triviality", "Datatype",
                 "Inductive", "CoInductive", "Type", "Overload", "val", "fun", "open"]
    fun is_name w = w <> "" andalso Char.isAlpha (String.sub (w, 0)) andalso
                    List.all (fn c => Char.isAlphaNum c orelse c = #"_" orelse c = #"'") (String.explode w)
    fun after key [] = []
      | after key (w :: rest) =
          if w = key then
            let fun take [] = []
                  | take (x :: more) = if List.exists (fn k => k = x) stops orelse String.isSuffix ":" x
                                       then [] else if is_name x then x :: take more else take more
            in take rest end
          else after key rest
  in
    if not header_found then []
    else ["HolKernel", "Parse", "boolLib", "bossLib"] @
         List.map (fn a => a ^ "Theory") (after "Ancestors" words) @ after "Libs" words
  end

fun script_scope_opens text = header_opens text @ script_opens text

(* The theory a script defines: its own new_theory line, which is what
   holbuild builds it under; the file name is only a fallback. *)
fun script_theory text path =
  let
    fun quoted [] = NONE
      | quoted (#"\"" :: rest) =
          let
            fun take [] acc = (implode (rev acc), [])
              | take (#"\"" :: more) acc = (implode (rev acc), more)
              | take (c :: more) acc = take more (c :: acc)
            val (name, _) = take rest []
          in SOME name end
      | quoted (_ :: rest) = quoted rest
    fun after_word [] = NONE
      | after_word (chars as (c :: rest)) =
          if String.isPrefix "new_theory" (implode (List.take (chars, Int.min (10, length chars))))
          then quoted rest
          else after_word rest
    val base = OS.Path.base (OS.Path.file path)
    val from_name =
      if String.isSuffix "Script" base then String.substring (base, 0, size base - 6)
      else if String.isSuffix ".sml" base then String.substring (base, 0, size base - 4)
      else base
    fun header [] = NONE
      | header (line :: rest) =
          (case String.tokens Char.isSpace line of
               ["Theory", name] => SOME name
             | _ => header rest)
  in
    case header (String.fields (fn c => c = #"\n") text) of
        SOME name => name ^ "Theory"
      | NONE =>
          case after_word (String.explode text) of
              SOME name => name ^ "Theory"
            | NONE => from_name ^ "Theory"
  end

(* --- the sessions ------------------------------------------------------- *)

type session =
  {id : string, script : string, theory : string, opens : string list,
   open_text : string, start_key : string, cheated : string list ref,
   child : Process.child, channel : Process.channel, stamp : string ref,
   states : (string list) ref, prover_dir : string option}

val sessions : session list ref = ref []
(* File tool sessions, keyed by canonical script path. User sessions made
   by hol_open_session stay separate so their stamp/scope behaviour is
   untouched by the file tools. *)
val file_sessions : (string * string) list ref = ref []
val next_session = ref 0

(* The effective configuration, set by serve before the protocol loop runs. *)
val effective_config : HolbuildMcpConfig.config ref = ref HolbuildMcpConfig.defaults

fun stamp_of path = (hd (HolbuildHash.files_sha256 [path])) handle _ => ""

fun find_session id =
  List.find (fn ({id = key, ...} : session) => key = id) (!sessions)

(* --- asking the worker -------------------------------------------------- *)

fun ask_worker (channel, request, limits) =
  let
    val id = case Json.find "id" [request] of
                 SOME (JSON.STRING text) => text
               | _ => ""
    val text = Json.encode request
  in
    Process.send (channel, text);
    case Process.receive channel limits of
        Process.Replied line =>
          let val value = Json.decode line
              val ok = case Json.find "ok" [value] of
                           SOME (JSON.BOOL b) => b
                         | _ => false
          in
            if ok then {ok = true, value = value, kind = "", message = ""}
            else
              let fun text_of name =
                    case Json.find name [value] of
                        SOME (JSON.STRING t) => t
                      | _ => ""
              in {ok = false, value = value, kind = text_of "kind", message = text_of "message"} end
          end
      | Process.OverLimit {budget, wall_ms, cpu_ms, peak_rss_mb} =>
          {ok = false, kind = if budget = "memory" then "out_of_memory" else "timeout",
           message = "the worker passed its " ^ budget ^ " budget after " ^ Int.toString wall_ms ^ " ms",
           value = JSON.NULL}
      | Process.EndedWithoutReply {status, wall_ms} =>
          {ok = false, kind = "worker_lost",
           message = "the worker ended with status " ^ status ^ " after " ^ Int.toString wall_ms ^ " ms",
           value = JSON.NULL}
  end
  handle Process.Error message =>
    {ok = false, kind = "worker_lost", message = message, value = JSON.NULL}

(* --- tools -------------------------------------------------------------- *)

fun text_result text = JSON.OBJECT [("content", JSON.ARRAY [JSON.OBJECT [("type", JSON.STRING "text"),
                                                                       ("text", JSON.STRING text)]])]

fun error_result text = JSON.OBJECT [("content", JSON.ARRAY [JSON.OBJECT [("type", JSON.STRING "text"),
                                                                        ("text", JSON.STRING text)]]),
                                     ("isError", JSON.BOOL true)]

fun string_arg args name = case Json.find name [args] of
                               SOME (JSON.STRING text) => SOME text
                             | _ => NONE

fun strings_arg args name =
  case Json.find name [args] of
      SOME (JSON.ARRAY items) => List.mapPartial (fn JSON.STRING t => SOME t | _ => NONE) items
    | _ => []

fun int_arg args name = case Json.find name [args] of
                            SOME (JSON.INT n) => SOME (IntInf.toInt n)
                          | _ => NONE

(* A request's own limit on its tactic (timeout_ms), handed to the worker,
   which stops the tactic and keeps the session. *)
fun with_timeout args request =
  case (int_arg args "timeout_ms", request) of
      (SOME ms, JSON.OBJECT fields) => JSON.OBJECT (fields @ [("timeout_ms", JSON.INT (IntInf.fromInt ms))])
    | _ => request

(* The per-request budgets a worker is given. *)
fun worker_limits () =
  let val c = !effective_config
  in {wall_ms = #max_wall_ms c, cpu_ms = #max_cpu_ms c, rss_mb = #max_rss_mb c} end

fun project_of path =
  let
    fun up dir =
      if OS.FileSys.access (OS.Path.concat (dir, "holproject.toml"), []) orelse
         OS.FileSys.access (OS.Path.concat (dir, "holbuild.toml"), [])
      then dir
      else let val parent = OS.Path.dir dir
           in if parent = dir then OS.FileSys.getDir () else up parent end
  in up (OS.Path.dir path) end

fun binary () = CommandLine.name ()

fun status_tool () =
  let
    val dir = OS.FileSys.getDir ()
    val c = !effective_config
    val limits = worker_limits ()
  in
    text_result (Json.encode (JSON.OBJECT
      [("directory", JSON.STRING dir),
       ("sessions", JSON.INT (IntInf.fromInt (length (!sessions)))),
       ("limits", JSON.OBJECT
          [("max_workers", JSON.INT (IntInf.fromInt (#max_workers c))),
           ("max_rss_mb", JSON.INT (IntInf.fromInt (#rss_mb limits))),
           ("max_wall_ms", JSON.INT (IntInf.fromInt (#wall_ms limits))),
           ("max_cpu_ms", JSON.INT (IntInf.fromInt (#cpu_ms limits)))])]))
  end

fun body_json NONE = JSON.NULL
  | body_json (SOME {start, stop, cheat}) =
      JSON.OBJECT [("start", JSON.INT (IntInf.fromInt start)),
                   ("stop", JSON.INT (IntInf.fromInt stop)),
                   ("cheat", JSON.BOOL cheat)]

fun declaration_json ({kind, name, statement, body} : HolbuildMcpScript.declaration) =
  JSON.OBJECT [("kind", JSON.STRING kind), ("name", JSON.STRING name),
               ("statement", JSON.STRING statement), ("body", body_json body)]

(* The script's declarations, and the text they were read from. *)
fun outline_of path =
  let val text = read_text path in (HolbuildMcpScript.outline text, text) end
  handle HolbuildMcpScript.Error message => ([], "")

fun outline_tool args =
  case string_arg args "session" of
      NONE => error_result "a session is needed"
    | SOME id =>
        (case find_session id of
             NONE => error_result ("no session " ^ id)
           | SOME ({script, ...} : session) =>
               let val (declarations, _) = outline_of script
               in text_result (Json.encode (JSON.OBJECT
                    [("script", JSON.STRING script),
                     ("declarations", JSON.ARRAY (List.map declaration_json declarations))]))
               end)

type start_plan = {kind : string, theory : string, key : string,
                   point : {chain : string list, path : string} option,
                   prefix : {text : string, theorems_before : string list, upto : int} option}

val start_cheated : (string * string list) list ref = ref []

fun cheated_key path key hash = path ^ "\000" ^ key ^ "\000" ^ hash

fun remembered_cheated k =
  case List.find (fn (kk, _) => kk = k) (!start_cheated) of
      SOME (_, c) => c
    | NONE => []

fun remember_cheated (k, c) =
  start_cheated := (k, c) :: List.filter (fn (kk, _) => kk <> k) (!start_cheated)

fun cheated_now path hash plan =
  if #kind plan = "prefix" then remembered_cheated (cheated_key path (#key plan) hash)
  else []

fun choose_plan {path, theorem, hash} =
  let
    val chosen = HolbuildMcpSessionStart.choose (!effective_config) {file = path, theorem = theorem}
  in
    case chosen of
        HolbuildMcpSessionStart.NoStart msg => (NONE, msg)
      | HolbuildMcpSessionStart.Theory theory =>
          let val t = HolbuildMcpSessionStart.theory_target theory
          in (SOME {kind = "theory", theory = t, key = "theory:" ^ t,
                    point = NONE, prefix = NONE}, "") end
      | HolbuildMcpSessionStart.Point {chain, path = genpath} =>
          let
            val t = case HolbuildMcpSessionStart.theory_of_file path of
                        SOME x => HolbuildMcpSessionStart.theory_target x
                      | NONE => "Theory"
          in
            (SOME {kind = "point", theory = t, key = "point:" ^ genpath,
                   point = SOME {chain = chain, path = genpath}, prefix = NONE}, "")
          end
      | HolbuildMcpSessionStart.Prefix {theory, upto} =>
          let val t = HolbuildMcpSessionStart.theory_target theory
              val key = "prefix:" ^ theory ^ ":" ^ theorem
          in
            case HolbuildMcpSessionStart.prefix_of {file = path, theorem = theorem} of
                NONE => (NONE, "no_start: prefix of " ^ theorem ^ " cannot be read")
              | SOME p =>
                  (SOME {kind = "prefix", theory = t, key = key,
                         point = NONE, prefix = SOME p}, "")
          end
  end
  handle e => (NONE, "no_start: " ^ General.exnMessage e)

fun default_theory_plan text path =
  let val t = script_theory text path
  in {kind = "theory", theory = t, key = "theory:" ^ t,
      point = NONE, prefix = NONE} end

fun start_json_of path hash plan =
  let val cheated = cheated_now path hash plan
  in JSON.OBJECT [("kind", JSON.STRING (#kind plan)),
                  ("cheated", JSON.ARRAY (List.map JSON.STRING cheated))] end

(* The proof cache is also keyed by the chosen start: a prefix answer must
   not be replayed under a point or theory, nor under a different cheating
   setting or set of cheated earlier theorems. *)
fun start_cache_key path hash plan =
  let
    val base = #key plan ^ ":" ^ Bool.toString (#prefix_cheat_failed (!effective_config))
  in
    if #kind plan = "prefix"
    then base ^ ":" ^ String.concatWith "," (cheated_now path hash plan)
    else base
  end

fun json_string_field name value =
  case Json.find name [value] of
      SOME (JSON.STRING t) => t
    | _ => ""

fun json_string_list_field name value =
  case Json.find name [value] of
      SOME (JSON.ARRAY items) => List.mapPartial (fn JSON.STRING s => SOME s | _ => NONE) items
    | _ => []

fun worker_charge_mb () =
  let val c = !effective_config in
    Int.min (#max_heap_mb c, HolbuildMcpBackground.total_mb c)
  end

val user_charge_mb = worker_charge_mb
val background_charge_mb = worker_charge_mb

val build_queue_mutex = Mutex.mutex ()

fun build_lock_path directory =
  OS.Path.concat (OS.Path.concat (directory, ".holbuild/locks"), "mcp-build.lock")

(* Serialize MCP and repair builds per project, and wait until the project's
   own lock is free before the CLI child acquires it. *)
fun acquire_build_queue directory =
  let
    val mcp_lock = build_lock_path directory
  in
    Mutex.lock build_queue_mutex;
    let
      val lock =
        HolbuildFileLock.acquire_exclusive_path_wait {path = mcp_lock}
        handle e => (Mutex.unlock build_queue_mutex; raise e)
    in
      (let
         val project_lock_path =
           OS.Path.concat (OS.Path.concat (directory, ".holbuild/locks"), "project.lock")
         val waiter = HolbuildFileLock.acquire_exclusive_path_wait {path = project_lock_path}
         val _ = HolbuildFileLock.release waiter
       in lock end)
      handle e =>
        (HolbuildFileLock.release lock handle _ => ();
         Mutex.unlock build_queue_mutex;
         raise e)
    end
  end

fun release_build_queue lock =
  (HolbuildFileLock.release lock handle _ => ();
   Mutex.unlock build_queue_mutex)

fun with_build_queue directory f =
  let val lock = acquire_build_queue directory in
    let val result = f () handle e => (release_build_queue lock; raise e)
    in release_build_queue lock; result end
  end

fun trim_line s =
  let
    fun left i = if i < size s andalso Char.isSpace (String.sub (s, i)) then left (i + 1) else i
    fun right i = if i > 0 andalso Char.isSpace (String.sub (s, i - 1)) then right (i - 1) else i
    val a = left 0
    val b = right (size s)
  in if b <= a then "" else String.substring (s, a, b - a) end

fun job_reused job targets =
  HolbuildMcpJobs.state_of job = "proved" andalso not (null targets) andalso
  let
    val text = HolbuildFileUtil.read_text (#log job) handle _ => ""
    val lines = List.map trim_line (String.fields (fn c => c = #"\n") text)
    fun did_work t = List.exists (fn line => line = t ^ " built") lines
  in List.all (fn t => not (did_work t)) targets end

fun prepare_prover_dir root =
  let
    val bg = #background (!effective_config)
  in
    if #holyhammer bg andalso not (null (#provers bg))
    then
      (HolbuildMcpProvers.ensure_holyhammer root;
       SOME (HolbuildMcpProvers.prepare (#provers bg)))
    else NONE
  end

fun prover_env NONE = []
  | prover_env (SOME dir) = [("HOLMCP_PROVERS_DIR", dir)]

fun launch_for_plan {path, text, hash, opens, plan} =
  let
    val project = project_of path
    val prover_dir = prepare_prover_dir project
    val worker_log = HolbuildTempPath.temporary "mcp-worker"
    fun remove_worker_log () = (OS.FileSys.remove worker_log handle _ => ())
    fun worker_output () =
      let val text = HolbuildFileUtil.read_text worker_log handle _ => "" in
        if size text <= 2000 then text
        else String.substring (text, size text - 2000, 2000)
      end
    fun with_worker_output message =
      let val out = worker_output () in
        remove_worker_log ();
        if out = "" then message else message ^ " (worker output: " ^ out ^ ")"
      end
    fun release_prover () =
      (case prover_dir of SOME dir => (HolbuildMcpProvers.release dir handle _ => ()) | NONE => ())
    fun run () =
      let
        val theory = #theory plan
        val base_env = [("HOLMCP_SML_DIR", HolbuildRuntimePaths.runtime_root () ^ "/sml"),
                        ("HOLMCP_RUNTIME", "holbuild " ^ HolbuildVersion.version)] @
                       prover_env prover_dir
        val env =
          (case #point plan of
              SOME {chain, ...} =>
                ("HOLMCP_POINT_CHAIN", HolbuildMcpSessionStart.point_env chain) :: base_env
            | NONE => base_env) @
          (if #kind plan = "prefix" then [("HOLBUILD_MCP_PREFIX_DEPS_ONLY", "1")] else [])
        val command = [binary (), "run", "--from", theory,
                       HolbuildRuntimePaths.runtime_root () ^ "/sml/mcp_worker/bootstrap.sml"]
        fun preempt_for_user_if_needed () =
          let val c = !effective_config
              fun loop () =
                let val live = length (!sessions) + HolbuildMcpBackground.active_worker_count ()
                in
                  if live >= #max_workers c andalso HolbuildMcpBackground.preempt_for_user ()
                  then loop () else ()
                end
          in loop () end
        val _ = preempt_for_user_if_needed ()
        val charge = user_charge_mb ()
        val _ = Process.kill_background_to_fit {max_total_mb = HolbuildMcpBackground.total_mb (!effective_config),
                                                need_mb = charge}
        val child = Process.launch {command = command, session = "", requests = true,
                                    cwd = SOME project, env = env, quiet = true,
                                    log = SOME worker_log,
                                    charge_mb = charge, role = "session"}
        val channel = Process.open_channel child
        fun fail message =
          (Process.stop (child, 1000); release_prover (); (NONE, with_worker_output message))
        fun make_session cheated =
          let
            val _ = remove_worker_log ()
            val id = "ses" ^ Int.toString (!next_session)
            val session = ({id = id, script = path, theory = theory, opens = opens,
                            open_text = text, start_key = #key plan, cheated = ref cheated,
                            child = child, channel = channel, stamp = ref (stamp_of path),
                            states = ref [], prover_dir = prover_dir} : session)
          in
            next_session := !next_session + 1;
            sessions := session :: !sessions;
            (SOME session, "")
          end
        val hello = ask_worker (channel, JSON.OBJECT [("id", JSON.STRING "hello"),
                                                      ("op", JSON.STRING "hello"),
                                                      ("theory", JSON.STRING theory),
                                                      ("opens", JSON.ARRAY (List.map JSON.STRING opens))],
                                worker_limits ())
      in
        if not (#ok hello) then
          fail ("the worker did not start: " ^ #message hello)
        else
          case #kind plan of
              "theory" =>
                let val scope = ask_worker (channel,
                                            JSON.OBJECT [("id", JSON.STRING "scope"),
                                                         ("op", JSON.STRING "scope"),
                                                         ("theory", JSON.STRING theory),
                                                         ("opens", JSON.ARRAY (List.map JSON.STRING opens))],
                                            worker_limits ())
                in
                  if not (#ok scope) then
                    fail ("the script's scope did not compile: " ^ #message scope)
                  else make_session []
                end
            | "point" => make_session []
            | "prefix" =>
                let
                  val p = valOf (#prefix plan)
                  val request = JSON.OBJECT
                    [("id", JSON.STRING "prefix"),
                     ("op", JSON.STRING "run_prefix"),
                     ("text", JSON.STRING (#text p)),
                     ("theorems_before", JSON.ARRAY (List.map JSON.STRING (#theorems_before p))),
                     ("cheat_failed", JSON.BOOL (#prefix_cheat_failed (!effective_config)))]
                  val answer = ask_worker (channel, request, worker_limits ())
                in
                  if not (#ok answer) then
                    fail ("no_start: prefix failed: " ^ #kind answer ^ ": " ^ #message answer)
                  else
                    case Json.find "failed" [#value answer] of
                        SOME JSON.NULL =>
                          let
                            val cheated = json_string_list_field "cheated" (#value answer)
                            val _ = remember_cheated (cheated_key path (#key plan) hash, cheated)
                          in make_session cheated end
                      | SOME failed =>
                          let val name = json_string_field "name" failed
                              val error = json_string_field "error" failed
                          in fail ("no_start: prefix failed at " ^ name ^ ": " ^ error) end
                      | NONE => fail "no_start: prefix failed without a result"
                end
            | _ => make_session []
      end
  in
    run ()
    handle Process.Error message =>
             (release_prover (); (NONE, with_worker_output message))
         | HolbuildMcpProvers.Error message =>
             (release_prover (); (NONE, with_worker_output message))
  end

(* A worker for one background gap: everything launch_for_plan does to bring
   the script's scope into a worker, without registering a session. *)
fun launch_bg_worker {path, text, hash, opens, plan} =
  let
    val _ = hash
    val project = project_of path
    val prover_dir = prepare_prover_dir project
    fun release_prover () =
      (case prover_dir of SOME dir => (HolbuildMcpProvers.release dir handle _ => ()) | NONE => ())
    fun run () =
      let
        val theory = #theory plan
        val base_env = [("HOLMCP_SML_DIR", HolbuildRuntimePaths.runtime_root () ^ "/sml"),
                        ("HOLMCP_RUNTIME", "holbuild " ^ HolbuildVersion.version)] @
                       prover_env prover_dir
        val env =
          (case #point plan of
              SOME {chain, ...} =>
                ("HOLMCP_POINT_CHAIN", HolbuildMcpSessionStart.point_env chain) :: base_env
            | NONE => base_env) @
          (if #kind plan = "prefix" then [("HOLBUILD_MCP_PREFIX_DEPS_ONLY", "1")] else [])
        val command = [binary (), "run", "--from", theory,
                       HolbuildRuntimePaths.runtime_root () ^ "/sml/mcp_worker/bootstrap.sml"]
        val child = Process.launch {command = command, session = "background", requests = true,
                                    cwd = SOME project, env = env, quiet = true, log = NONE,
                                    charge_mb = background_charge_mb (), role = "background"}
        val _ = case prover_dir of
                    SOME dir => (HolbuildMcpProvers.attach (#pid child, dir) handle _ => ())
                  | NONE => ()
        val channel = Process.open_channel child
        fun fail message =
          ((Process.close_channel channel handle _ => ());
           Process.stop (child, 1000);
           (case prover_dir of
                SOME dir => (HolbuildMcpProvers.release dir handle _ => ())
              | NONE => ());
           (NONE, message))
    fun limits () = worker_limits ()
    val hello =
      ask_worker (channel,
        JSON.OBJECT [("id", JSON.STRING "hello"),
                     ("op", JSON.STRING "hello"),
                     ("theory", JSON.STRING theory),
                     ("opens", JSON.ARRAY (List.map JSON.STRING opens))],
        limits ())
  in
    if not (#ok hello) then fail ("the background worker did not start: " ^ #message hello)
    else
      case #kind plan of
          "theory" =>
            let val scope =
                  ask_worker (channel,
                    JSON.OBJECT [("id", JSON.STRING "scope"),
                                 ("op", JSON.STRING "scope"),
                                 ("theory", JSON.STRING theory),
                                 ("opens", JSON.ARRAY (List.map JSON.STRING opens))],
                    limits ())
            in
              if not (#ok scope) then
                fail ("the script's scope did not compile: " ^ #message scope)
              else (SOME (child, channel), "")
            end
        | "point" => (SOME (child, channel), "")
        | "prefix" =>
            let
              val p = valOf (#prefix plan)
              val request =
                JSON.OBJECT
                  [("id", JSON.STRING "prefix"),
                   ("op", JSON.STRING "run_prefix"),
                   ("text", JSON.STRING (#text p)),
                   ("theorems_before", JSON.ARRAY (List.map JSON.STRING (#theorems_before p))),
                   ("cheat_failed", JSON.BOOL (#prefix_cheat_failed (!effective_config)))]
              val answer = ask_worker (channel, request, limits ())
            in
              if not (#ok answer) then
                fail ("the prefix failed: " ^ #kind answer ^ ": " ^ #message answer)
              else
                case Json.find "failed" [#value answer] of
                    SOME JSON.NULL => (SOME (child, channel), "")
                  | SOME failed =>
                      fail ("the prefix failed at " ^ json_string_field "name" failed ^
                            ": " ^ json_string_field "error" failed)
                  | NONE => fail "the prefix failed without a result"
            end
                | _ => (SOME (child, channel), "")
      end
  in
    run ()
    handle Process.Error message => (release_prover (); (NONE, message))
         | HolbuildMcpProvers.Error message => (release_prover (); (NONE, message))
         | e =>
             let val m = General.exnMessage e
             in (release_prover (); (NONE, if m = "" then General.exnName e else m)) end
  end

fun first_theorem_name text =
  case (HolbuildMcpScript.outline text handle _ => []) of
      [] => NONE
    | decls =>
        (case List.find (fn ({kind, ...} : HolbuildMcpScript.declaration) =>
                           kind = "Theorem" orelse kind = "Triviality") decls of
             SOME d => SOME (#name d)
           | NONE => NONE)

fun canonical_path path =
  let val absolute = if OS.Path.isAbsolute path then path
                     else OS.Path.concat (OS.FileSys.getDir (), path)
  in (OS.FileSys.realPath absolute) handle _ => absolute end

val watched_files : string list ref = ref []
val watched_mutex = Mutex.mutex ()

fun watch_file path =
  let
    val canonical = canonical_path path
  in
    (Mutex.lock watched_mutex;
     (if List.exists (fn p => p = canonical) (!watched_files)
      then ()
      else watched_files := canonical :: !watched_files);
     Mutex.unlock watched_mutex)
    handle e => (Mutex.unlock watched_mutex handle _ => (); raise e)
  end

fun open_session args =
  case string_arg args "script" of
      NONE => error_result "hol_open_session needs a script path"
    | SOME script =>
        let
          val path = if OS.Path.isAbsolute script then script else OS.Path.concat (OS.FileSys.getDir (), script)
        in
          if not (OS.FileSys.access (path, [OS.FileSys.A_READ])) then
            error_result ("no script at " ^ path)
          else
            let
              val _ = watch_file path
              val text = read_text path
              val hash = HolbuildHash.string_sha256 text
              val opens = script_scope_opens text
              val theorem_opt =
                case string_arg args "theorem" of
                    SOME t => SOME t
                  | NONE => first_theorem_name text
              val explicit_theory =
                case string_arg args "theory" of
                    NONE => NONE
                  | SOME t => SOME (HolbuildMcpSessionStart.theory_target t)
              val chosen =
                case (explicit_theory, theorem_opt) of
                    (SOME t, _) =>
                      (SOME {kind = "theory", theory = t, key = "theory:" ^ t,
                             point = NONE, prefix = NONE}, "")
                  | (NONE, SOME theorem) =>
                      choose_plan {path = path, theorem = theorem, hash = hash}
                  | (NONE, NONE) => (SOME (default_theory_plan text path), "")
            in
              case chosen of
                  (NONE, message) => error_result message
                | (SOME plan, _) =>
                    (case launch_for_plan {path = path, text = text, hash = hash,
                                           opens = opens, plan = plan} of
                         (NONE, message) => error_result message
                       | (SOME session, _) =>
                           text_result (Json.encode (JSON.OBJECT
                             [("session", JSON.STRING (#id session)),
                              ("script", JSON.STRING path),
                              ("theory", JSON.STRING (#theory session)),
                              ("opens", JSON.ARRAY (List.map JSON.STRING (#opens session))),
                              ("start", start_json_of path hash plan)])))
            end
        end

fun with_session args f =
  case string_arg args "session" of
      NONE => error_result "a session is needed"
    | SOME id =>
        (case find_session id of
             NONE => error_result ("no session " ^ id)
           | SOME ({channel, ...} : session) => f channel)

fun worker_tool args fields =
  let
    fun request name value = JSON.OBJECT [("id", JSON.STRING "1"), ("op", JSON.STRING name)]
  in
    case string_arg args "session" of
        NONE => error_result "a session is needed"
      | SOME id =>
          (case find_session id of
               NONE => error_result ("no session " ^ id)
             | SOME ({channel, ...} : session) =>
                 let
                   val answer = ask_worker (channel, fields, worker_limits ())
                 in
                   if #ok answer then text_result (Json.encode (#value answer))
                   else error_result (#kind answer ^ ": " ^ #message answer)
                 end)
  end

fun goal_tool args =
  with_session args (fn channel =>
    case (string_arg args "theorem", string_arg args "statement") of
        (SOME theorem, SOME statement) =>
          let
            val answer = ask_worker (channel,
                           JSON.OBJECT [("id", JSON.STRING "goal"),
                                        ("op", JSON.STRING "state_at"),
                                        ("theorem", JSON.STRING theorem),
                                        ("statement", JSON.STRING statement)],
                           worker_limits ())
          in
            if #ok answer then text_result (Json.encode (#value answer))
            else error_result (#kind answer ^ ": " ^ #message answer)
          end
      | _ => error_result "hol_goal needs a theorem and its statement as written in the script")

fun proof_state_tool args = worker_tool args (JSON.OBJECT [("id", JSON.STRING "1"), ("op", JSON.STRING "goals"),
                                                           ("state", JSON.STRING (case string_arg args "state" of SOME s => s | NONE => ""))])

fun apply_tool args =
  with_session args (fn channel =>
    case (string_arg args "state", string_arg args "tactic") of
        (SOME state, SOME tactic) =>
          let
            val answer = ask_worker (channel,
                           with_timeout args
                             (JSON.OBJECT [("id", JSON.STRING "step"),
                                           ("op", JSON.STRING "apply"),
                                           ("state", JSON.STRING state),
                                           ("tactic", JSON.STRING tactic)]),
                           worker_limits ())
          in
            if #ok answer then text_result (Json.encode (#value answer))
            else error_result (#kind answer ^ ": " ^ #message answer)
          end
      | _ => error_result "hol_apply_tactic needs a state and a tactic")

fun prove_tool args =
  with_session args (fn channel =>
    case string_arg args "state" of
        NONE => error_result "hol_prove needs a state"
      | SOME state =>
          let
            val answer = ask_worker (channel,
                           JSON.OBJECT [("id", JSON.STRING "prove"),
                                        ("op", JSON.STRING "prove"),
                                        ("state", JSON.STRING state)],
                           worker_limits ())
          in
            if #ok answer then text_result (Json.encode (#value answer))
            else error_result (#kind answer ^ ": " ^ #message answer)
          end)

(* Retrieval: each tool forwards its arguments to one op of the session's
   worker, which answers from its own database (retrieval.sml). *)
fun retrieval_tool op_name names args =
  let
    fun copy name = case Json.find name [args] of
                        SOME (value as JSON.STRING _) => SOME (name, value)
                      | SOME (value as JSON.INT _) => SOME (name, value)
                      | _ => NONE
  in
    worker_tool args (JSON.OBJECT ([("id", JSON.STRING "1"), ("op", JSON.STRING op_name)] @
                                   List.mapPartial copy names))
  end

val search_tool = retrieval_tool "search" ["name", "type", "pattern", "theory", "limit"]
val lookup_tool = retrieval_tool "definition" ["constant"]
val related_tool = retrieval_tool "related" ["constant", "limit"]
val applicable_tool = retrieval_tool "applicable" ["state", "limit"]

(* Verify a proof text against the statement the script declares, then write
   it into that theorem's body, and nothing else: the file must still be the
   one the session read. *)
fun write_proof_tool args =
  case (string_arg args "session", string_arg args "theorem", string_arg args "tactic_text") of
      (NONE, _, _) => error_result "a session is needed"
    | (_, NONE, _) => error_result "hol_write_proof needs a theorem"
    | (_, _, NONE) => error_result "hol_write_proof needs the proof text"
    | (SOME id, SOME theorem, SOME text) =>
        (case find_session id of
             NONE => error_result ("no session " ^ id)
           | SOME ({script, channel, stamp, ...} : session) =>
               let
                 val current = stamp_of script
                 val expected = string_arg args "expected_file_hash"
               in
                 if current <> !stamp orelse (case expected of SOME h => h <> current | NONE => false) then
                   text_result (Json.encode (JSON.OBJECT
                     [("result", JSON.STRING "stale"), ("script", JSON.STRING script),
                      ("hash_before", JSON.STRING (!stamp)), ("hash_after", JSON.STRING current),
                      ("message", JSON.STRING
                         "the script changed since this session last read or wrote it; nothing was written. Call hol_sync to accept the file as it is now, then write again.")]))
                 else
                   let
                     val (declarations, source) = outline_of script
                     val found = List.find (fn ({name, ...} : HolbuildMcpScript.declaration) => name = theorem) declarations
                   in
                     case found of
                         NONE => error_result ("the script declares no " ^ theorem)
                       | SOME ({statement, body = NONE, ...} : HolbuildMcpScript.declaration) =>
                           error_result ("the declaration " ^ theorem ^ " has no proof body")
                       | SOME (declaration as {statement, ...}) =>
                           let
                             val start = ask_worker (channel,
                                           JSON.OBJECT [("id", JSON.STRING "write"),
                                                        ("op", JSON.STRING "state_at"),
                                                        ("theorem", JSON.STRING theorem),
                                                        ("statement", JSON.STRING statement)],
                                           worker_limits ())
                             fun state_of value = case Json.find "state" [value] of
                                                      SOME (JSON.STRING s) => s
                                                    | _ => ""
                             val verified =
                               if not (#ok start) then start
                               else ask_worker (channel,
                                      with_timeout args
                                        (JSON.OBJECT [("id", JSON.STRING "write"),
                                                      ("op", JSON.STRING "verify"),
                                                      ("state", JSON.STRING (state_of (#value start))),
                                                      ("tactic", JSON.STRING text)]),
                                      worker_limits ())
                           in
                             if not (#ok verified) then
                               error_result (#kind verified ^ ": " ^ #message verified)
                             else
                               let
                                 val replaced = HolbuildMcpScript.replace_body (source, declaration, text)
                                 val temporary = script ^ ".holmcp-new"
                                 val out = TextIO.openOut temporary
                                 val _ = TextIO.output (out, replaced)
                                 val _ = TextIO.closeOut out
                                 val _ = OS.FileSys.rename {old = temporary, new = script}
                                 val after = stamp_of script
                                 val _ = stamp := after
                               in
                                 text_result (Json.encode (JSON.OBJECT
                                   [("result", JSON.STRING "verified_in_session"),
                                    ("script", JSON.STRING script),
                                    ("hash_before", JSON.STRING current),
                                    ("hash_after", JSON.STRING after),
                                    ("theorem", JSON.STRING theorem)]))
                               end
                               handle HolbuildMcpScript.Error message => error_result message
                           end
                   end
               end)

(* Build jobs: hol_build starts one, hol_wait waits for its verdict. Only a
   build verdict may be reported as a proof. *)
fun build_tool args =
  let
    val explicit_directory = string_arg args "directory"
    val directory =
      case explicit_directory of
          SOME d => if OS.Path.isAbsolute d then d
                    else OS.Path.concat (OS.FileSys.getDir (), d)
        | NONE => OS.FileSys.getDir ()
    val targets = strings_arg args "targets"
    val mode = case string_arg args "mode" of SOME m => m | NONE => "build"
    val wait = case Json.find "wait" [args] of SOME (JSON.BOOL b) => b | _ => false
    val cheat_failures = case Json.find "cheat_failures" [args] of SOME (JSON.BOOL b) => b | _ => false
    val project = directory
    val limits = worker_limits ()
    val directory_ok =
      case explicit_directory of
          NONE => true
        | SOME _ =>
            HolbuildFileUtil.path_exists (OS.Path.concat (directory, "holproject.toml")) orelse
            HolbuildFileUtil.path_exists (OS.Path.concat (directory, "holbuild.toml"))
  in
    if not directory_ok then
      error_result ("hol_build directory has no holproject.toml or holbuild.toml: " ^ directory)
    else if cheat_failures andalso mode <> "build" then
      error_result "cheat_failures is only supported by hol_build mode \"build\""
    else
      let
        val charge = user_charge_mb ()
        val total = HolbuildMcpBackground.total_mb (!effective_config)
        val _ = Process.kill_background_to_fit {max_total_mb = total, need_mb = charge}
        fun start_job () =
          HolbuildMcpJobs.start {project = project, targets = targets, mode = mode,
                                 limits = limits, cheat_failures = cheat_failures,
                                 charge_mb = charge}
        fun hook_for job =
          let val failed = HolbuildMcpJobs.state_of job <> "proved" in
            ignore ((!background_build_hook) (project, failed, #log job, targets))
          end
          handle _ => ()
        val wait_start = Time.now ()
      in
        if wait then
          with_build_queue directory (fn () =>
            let
              val waited_ms = HolbuildMcpProcess.ms_since wait_start
              val job = start_job ()
              val result = HolbuildMcpJobs.wait (job, #wall_ms limits)
            in
              case result of
                  NONE => error_result "the job is still running after its wall-clock budget"
                | SOME _ =>
                    (ignore (Thread.fork (fn () => hook_for job, []));
                     text_result (Json.encode
                       (JSON.OBJECT (HolbuildMcpJobs.describe job @
                         [("waited_ms", JSON.INT (IntInf.fromInt waited_ms)),
                          ("reused", JSON.BOOL (job_reused job targets))]))))
            end)
        else
          let
            val lock = acquire_build_queue directory
            val waited_ms = HolbuildMcpProcess.ms_since wait_start
            fun abort e =
              (release_build_queue lock handle _ => (); raise e)
            val job = start_job () handle e => abort e
            val response =
              (text_result (Json.encode
                (JSON.OBJECT (HolbuildMcpJobs.describe job @
                  [("waited_ms", JSON.INT (IntInf.fromInt waited_ms)),
                   ("reused", JSON.BOOL false)])))
               handle e => abort e)
            val _ =
              (ignore
                 (Thread.fork (fn () =>
                    ((ignore
                        (case HolbuildMcpJobs.wait (job, #wall_ms limits) of
                             NONE => HolbuildMcpJobs.stop job
                           | SOME _ => ());
                      hook_for job;
                      release_build_queue lock)
                     handle _ => (release_build_queue lock handle _ => ())), [])))
              handle e => (HolbuildMcpJobs.stop job; abort e)
          in
            response
          end
      end
  end

fun wait_tool args =
  case string_arg args "job_id" of
      NONE => error_result "hol_wait needs a job"
    | SOME id =>
        (case HolbuildMcpJobs.find id of
             NONE => error_result ("no job " ^ id)
           | SOME job =>
               let val limits = worker_limits ()
               in case HolbuildMcpJobs.wait (job, #wall_ms limits) of
                      NONE => text_result (Json.encode (JSON.OBJECT (HolbuildMcpJobs.describe job)))
                    | SOME _ => text_result (Json.encode (JSON.OBJECT (HolbuildMcpJobs.describe job)))
               end)

fun sync_tool args =
  with_session args (fn _ =>
    case string_arg args "session" of
        NONE => error_result "a session is needed"
      | SOME id =>
          case find_session id of
              NONE => error_result ("no session " ^ id)
            | SOME ({script, stamp, ...} : session) =>
                (* The session accepts the file as it is now, so the next
                   hol_write_proof writes into it instead of answering stale.
                   The worker's loaded scope is the one it opened with: a
                   changed definition needs a new session. *)
                let val now = stamp_of script
                    val changed = now <> !stamp
                    val _ = stamp := now
                in
                  text_result (Json.encode (JSON.OBJECT
                    [("session", JSON.STRING id),
                     ("script", JSON.STRING script),
                     ("changed", JSON.BOOL changed),
                     ("accepted", JSON.BOOL true),
                     ("stamp", JSON.STRING now)]))
                end)


fun stop_session ({id, script, child, channel, prover_dir, ...} : session) =
  let
    val is_file_session = List.exists (fn (_, sid) => sid = id) (!file_sessions)
    val _ = Process.close_channel channel
    val _ = Process.stop (child, 2000)
    val _ = (case prover_dir of SOME dir => (HolbuildMcpProvers.release dir handle _ => ()) | NONE => ())
    val _ = sessions := List.filter (fn ({id = key, ...} : session) => key <> id) (!sessions)
    val _ = file_sessions := List.filter (fn (_, sid) => sid <> id) (!file_sessions)
    val _ = if is_file_session
            then HolbuildMcpFileStates.drop_worker_state (canonical_path script)
            else ()
  in () end

fun release_tool args =
  case string_arg args "session" of
      NONE => error_result "a session is needed"
    | SOME id =>
        (case find_session id of
             NONE => error_result ("no session " ^ id)
           | SOME s =>
               let val _ = stop_session s
               in text_result (Json.encode (JSON.OBJECT [("session", JSON.STRING id),
                                                        ("released", JSON.BOOL true)]))
               end)

(* --- file tools: hol_check and hol_file_status -------------------------- *)

fun result_error_text result =
  case Json.find "content" [result] of
      SOME (JSON.ARRAY (JSON.OBJECT fields :: _)) =>
        (case List.find (fn (key, _) => key = "text") fields of
             SOME (_, JSON.STRING text) => text
           | _ => "the worker session could not be started")
    | _ => "the worker session could not be started"

fun prefix_same (current, opened, n) =
  n >= 0 andalso size current >= n andalso size opened >= n andalso
  String.substring (opened, 0, n) = String.substring (current, 0, n)

fun file_session_for {path, hash, text, theorem, tactic_start, plan} : session option * string =
  let
    val canonical = canonical_path path
    fun open_fresh () =
      (HolbuildMcpFileStates.drop_worker_state canonical;
       case launch_for_plan {path = canonical, text = text, hash = hash,
                             opens = script_scope_opens text, plan = plan} of
           (NONE, message) => (NONE, message)
         | (SOME s, _) =>
             let val _ = file_sessions :=
                   (canonical, #id s) ::
                   List.filter (fn (p, _) => p <> canonical) (!file_sessions)
             in (SOME s, "") end)
    val registered =
      case List.find (fn (p, _) => p = canonical) (!file_sessions) of
          SOME (_, sid) => find_session sid
        | NONE => NONE
  in
    case registered of
        SOME s =>
          if #start_key s = #key plan andalso prefix_same (text, #open_text s, tactic_start)
          then (SOME s, "")
          else (stop_session s; open_fresh ())
      | NONE => open_fresh ()
  end

fun object_fields (JSON.OBJECT fields) =
      List.filter (fn (key, _) => key <> "id" andalso key <> "ok") fields
  | object_fields _ = []

fun meta_fields (hash, cached_steps, start_value) =
  [("file_hash", JSON.STRING hash), ("text_hash", JSON.STRING hash),
   ("start", start_value),
   ("cached_steps", JSON.INT (IntInf.fromInt cached_steps))]

fun option_string_json NONE = JSON.NULL
  | option_string_json (SOME s) = JSON.STRING s

fun option_int_json NONE = JSON.NULL
  | option_int_json (SOME n) = JSON.INT (IntInf.fromInt n)

fun finding_json (f : HolbuildMcpBackground.finding) =
  JSON.OBJECT
    [("theorem", JSON.STRING (#theorem f)),
     ("path", JSON.STRING (#path f)),
     ("kind", JSON.STRING (#kind f)),
     ("status", JSON.STRING (#status f)),
     ("tactic", option_string_json (#tactic f)),
     ("stage", option_int_json (#stage f)),
     ("ms", option_int_json (#ms f)),
     ("note", option_string_json (#note f)),
     ("replacement", option_string_json (#replacement f)),
     ("ms_before", option_int_json (#ms_before f)),
     ("ms_after", option_int_json (#ms_after f))]

fun line_col_of_offset text offset =
  let
    val n = size text
    val stop = Int.max (0, Int.min (n, offset))
    fun loop i line col =
      if i >= stop then (line, col)
      else if String.sub (text, i) = #"\n" then loop (i + 1) (line + 1) 1
      else loop (i + 1) line (col + 1)
  in loop 0 1 1 end

(* Add the failing step's tactic text or structural node label and its
   1-based line and column to the failed object of a hol_check answer. Leaf
   failures keep their tactic text; structural failures (select solve,
   case-count mismatch, unsupported node) use the matching plan node, and
   any unmatched failure falls back to the last leaf so the keys always
   exist. *)
fun enrich_failed text plan leaves fields =
  let
    fun path_of ff =
      case List.find (fn (k, _) => k = "path") ff of
          SOME (_, JSON.STRING p) => SOME p
        | _ => NONE
    fun leaf_of ff =
      let
        val by_path =
          case path_of ff of
              SOME p =>
                List.find (fn (l : HolbuildMcpFileStates.leaf) => #path l = p) leaves
            | NONE => NONE
        val by_index =
          case List.find (fn (k, _) => k = "index") ff of
              SOME (_, JSON.INT i) =>
                List.find (fn (l : HolbuildMcpFileStates.leaf) => IntInf.fromInt (#index l) = i) leaves
            | _ => NONE
      in case by_path of SOME l => SOME l | NONE => by_index end
    fun fallback () =
      case List.rev leaves of
          l :: _ => (#start l, #text l)
        | [] => (#tactic_start plan, "")
    fun position_text ff =
      case leaf_of ff of
          SOME l => (#start l, #text l)
        | NONE =>
            (case path_of ff of
                 SOME p =>
                   (case HolbuildMcpFileStates.node_span plan p of
                        SOME span => (#start span, #text span)
                      | NONE => fallback ())
               | NONE => fallback ())
    fun add (key, value) =
      if key <> "failed" then (key, value)
      else
        (case value of
             JSON.OBJECT ff =>
               let
                 val (offset, label) = position_text ff
                 val (line, column) = line_col_of_offset text offset
                 val kept = List.filter (fn (k, _) =>
                              k <> "text" andalso k <> "line" andalso k <> "column") ff
               in
                 (key, JSON.OBJECT (kept @
                    [("text", JSON.STRING label),
                     ("line", JSON.INT (IntInf.fromInt line)),
                     ("column", JSON.INT (IntInf.fromInt column))]))
               end
           | _ => (key, value))
  in List.map add fields end

fun file_check_tool args =
  case (string_arg args "file", string_arg args "theorem") of
      (NONE, _) => error_result "hol_check needs a file"
    | (_, NONE) => error_result "hol_check needs a theorem"
    | (SOME file, SOME theorem) =>
        let val path = canonical_path file in
          if not (OS.FileSys.access (path, [OS.FileSys.A_READ])) then
            error_result ("no script at " ^ path)
          else
            let
              val _ = watch_file path
              val text = read_text path
              val hash = HolbuildHash.string_sha256 text
            in
              case choose_plan {path = path, theorem = theorem, hash = hash} of
                  (NONE, message) => error_result message
                | (SOME start_plan, _) =>
                    let
                      val planned =
                        (case plan_for {file = path, theorem = theorem} of
                             SOME p => (SOME p, "")
                           | NONE => (NONE, ""))
                        handle e => (NONE, General.exnMessage e)
                    in
                      case planned of
                          (NONE, "") => error_result ("no plan for theorem " ^ theorem ^ " in file " ^ path)
                        | (NONE, message) => error_result message
                        | (SOME ({theorem = name, statement, tactic_start, steps} : plan), _) =>
                            let
                              val leaves = HolbuildMcpFileStates.flatten {tactic_start = tactic_start, steps = steps}
                              val looked = HolbuildMcpFileStates.lookup
                                {file = path, theorem = name,
                                 start_key = start_cache_key path hash start_plan,
                                 text = text, leaves = leaves}
                              fun answer_result fields cached =
                                let
                                  val cleaned = List.filter (fn (key, _) =>
                                                   key <> "start" andalso key <> "rests_on"
                                                   andalso key <> "findings" andalso key <> "closed_by") fields
                                  val enriched = enrich_failed text {tactic_start = tactic_start, steps = steps} leaves cleaned
                                  val cheated = cheated_now path hash start_plan
                                  val rests = if null cheated then []
                                              else [("rests_on", JSON.ARRAY (List.map JSON.STRING cheated))]
                                  val all_findings = HolbuildMcpBackground.findings path hash
                                  val theorem_findings = List.filter (fn f => #theorem f = name) all_findings
                                  val finding_fields =
                                    [("findings", JSON.ARRAY (List.map finding_json theorem_findings))]
                                  val closed_fields =
                                    (case List.find (fn f => #theorem f = name andalso #status f = "closed")
                                                    theorem_findings of
                                         SOME f =>
                                           (case #tactic f of
                                                SOME tactic =>
                                                  let val secs = case #ms f of
                                                                    SOME ms => Real.toString (Real./ (real ms, 1000.0))
                                                                  | NONE => "?"
                                                  in [("closed_by", JSON.STRING
                                                       ("closed by " ^ tactic ^ " in " ^ secs ^ " s"))] end
                                              | NONE => [])
                                       | NONE => [])
                                  val full = JSON.OBJECT
                                    (enriched @ rests @ finding_fields @ closed_fields @
                                     meta_fields (hash, cached, start_json_of path hash start_plan))
                                  val budget = #max_output_chars (!effective_config)
                                  val limited = HolbuildMcpOutputLimit.answer budget full
                                  val status =
                                    case List.find (fn (key, _) => key = "status") fields of
                                        SOME (_, JSON.STRING s) => s
                                      | _ => ""
                                  val _ =
                                    if status = "proved"
                                    then (HolbuildMcpBackground.cancel_file_hash (path, hash)
                                            handle _ => ())
                                    else ()
                                  val _ = (!background_open_hook) (path, hash)
                                in
                                  text_result (Json.encode limited)
                                end
                            in
                              case #answer looked of
                                  SOME fields => answer_result fields (#cached_steps looked)
                                | NONE =>
                                    let val (session_opt, message) =
                                          file_session_for {path = path, hash = hash, text = text,
                                                           theorem = name, tactic_start = tactic_start,
                                                           plan = start_plan} in
                                      case session_opt of
                                          NONE => error_result message
                                        | SOME {channel, ...} =>
                                            let
                                              val plan_tree = HolbuildMcpFileStates.plan_json {tactic_start = tactic_start, steps = steps}
                                              val request = with_timeout args
                                                (JSON.OBJECT [("id", JSON.STRING "check"),
                                                              ("op", JSON.STRING "run_proof"),
                                                              ("theorem", JSON.STRING name),
                                                              ("statement", JSON.STRING statement),
                                                              ("plan", plan_tree)])
                                              val answer = ask_worker (channel, request, worker_limits ())
                                            in
                                              if #ok answer then
                                                let
                                                  val fields = object_fields (#value answer)
                                                  val _ = HolbuildMcpFileStates.store
                                                    {file = path, theorem = name,
                                                     start_key = start_cache_key path hash start_plan,
                                                     file_hash = hash,
                                                     text_hash = hash, tactic_start = tactic_start,
                                                     text = text, leaves = leaves, fields = fields}
                                                in answer_result fields (#cached_steps looked) end
                                              else error_result (#kind answer ^ ": " ^ #message answer)
                                            end
                                    end
                            end
                    end
            end
        end

fun file_status_tool args =
  case string_arg args "file" of
      NONE => error_result "hol_file_status needs a file"
    | SOME file =>
        let val path = canonical_path file in
          if not (OS.FileSys.access (path, [OS.FileSys.A_READ])) then
            error_result ("no script at " ^ path)
          else
            let
              val _ = watch_file path
              val text = read_text path
              val hash = HolbuildHash.string_sha256 text
              val declarations =
                (HolbuildMcpScript.outline text handle HolbuildMcpScript.Error _ => [])
              fun is_theorem ({kind, ...} : HolbuildMcpScript.declaration) =
                kind = "Theorem" orelse kind = "Triviality"
              val status_plan =
                case List.find is_theorem declarations of
                    SOME ({name, ...} : HolbuildMcpScript.declaration) =>
                      (case choose_plan {path = path, theorem = name, hash = hash} of
                           (SOME p, _) => p
                         | (NONE, _) => default_theory_plan text path)
                  | NONE => default_theory_plan text path
              val all_findings = HolbuildMcpBackground.findings path hash
              fun theorem_json ({name, ...} : HolbuildMcpScript.declaration) =
                let
                  val plan =
                    case choose_plan {path = path, theorem = name, hash = hash} of
                        (SOME p, _) => p
                      | (NONE, _) => default_theory_plan text path
                  val status_key = start_cache_key path hash plan
                  val status = case HolbuildMcpFileStates.status_of
                                     {file = path, theorem = name,
                                      start_key = status_key, text = text} of
                                   SOME s => s
                                 | NONE => "not_checked"
                  val mine = List.filter (fn f => #theorem f = name) all_findings
                in JSON.OBJECT [("name", JSON.STRING name),
                                ("status", JSON.STRING status),
                                ("findings", JSON.ARRAY (List.map finding_json mine))] end
            in
              text_result (Json.encode (JSON.OBJECT
                [("theorems", JSON.ARRAY (List.map theorem_json (List.filter is_theorem declarations))),
                 ("findings", JSON.ARRAY (List.map finding_json all_findings)),
                 ("file_hash", JSON.STRING hash), ("text_hash", JSON.STRING hash),
                 ("start", start_json_of path hash status_plan)]))
            end
        end

(* --- position to proof step (hol_state_at, hol_try) --------------------- *)

fun line_bounds text line =
  if line < 1 then NONE
  else
    let
      val n = size text
      fun find i current start =
        if i >= n then
          if current = line then SOME (start, i - start) else NONE
        else if String.sub (text, i) = #"\n" then
          if current = line then SOME (start, i - start)
          else find (i + 1) (current + 1) (i + 1)
        else find (i + 1) current start
    in find 0 1 0 end

(* The source offset of a 1-based line and optional 1-based column: with no
   column, the line's first non-space character; either way clamped to the
   line's length. *)
fun line_position text (line_start, line_len) col_opt =
  let
    fun clamp offset = Int.max (0, Int.min (line_len, offset))
    fun skip i = if i < line_len andalso Char.isSpace (String.sub (text, line_start + i))
                 then skip (i + 1) else i
    val offset = case col_opt of
                     SOME col => clamp (col - 1)
                   | NONE => skip 0
  in line_start + offset end

fun theorem_at_line text line_start =
  let
    val declarations = (HolbuildMcpScript.outline text handle _ => [])
    fun is_theorem ({kind, ...} : HolbuildMcpScript.declaration) =
      kind = "Theorem" orelse kind = "Triviality"
    fun contains ({body, ...} : HolbuildMcpScript.declaration) =
      case body of
          SOME {start, stop, ...} => line_start >= start andalso line_start < stop
        | NONE => false
    fun pick pred =
      case List.find (fn (d : HolbuildMcpScript.declaration) => pred d andalso contains d) declarations of
          SOME d => SOME (#name d)
        | NONE => NONE
  in case pick is_theorem of SOME name => SOME name | NONE => pick (fn _ => true) end

(* The leaf whose span contains POS, else the leaf of minimal distance to POS;
   ties choose the earliest leaf in application order. *)
fun pick_leaf pos leaves =
  let
    fun distance (l : HolbuildMcpFileStates.leaf) =
      if pos < #start l then #start l - pos
      else if pos > #stop l then pos - #stop l
      else 0
    fun loop i best best_distance [] = best
      | loop i best best_distance (l :: rest) =
          let val d = distance l in
            if best = NONE orelse d < best_distance
            then loop (i + 1) (SOME (i, l)) d rest
            else loop (i + 1) best best_distance rest
          end
  in loop 0 NONE 0 leaves end

fun state_ids_of fields =
  case List.find (fn (key, _) => key = "state_ids") fields of
      SOME (_, JSON.ARRAY items) =>
        List.mapPartial (fn JSON.STRING s => SOME s | _ => NONE) items
    | _ => []

fun nth_opt xs i =
  if i < 0 orelse i >= length xs then NONE else SOME (List.nth (xs, i))

(* Resolve a theorem's plan and worker proof fields, from the content-keyed
   cache or by running the plan once and storing it. *)
fun ensure_proof path text hash theorem =
  case choose_plan {path = path, theorem = theorem, hash = hash} of
      (NONE, message) => (NONE, message)
    | (SOME start_plan, _) =>
        let
          val planned =
            (case plan_for {file = path, theorem = theorem} of
                 SOME p => (SOME p, "")
               | NONE => (NONE, "no plan for theorem " ^ theorem ^ " in file " ^ path))
            handle e => (NONE, General.exnMessage e)
        in
          case planned of
              (NONE, message) => (NONE, message)
            | (SOME ({theorem = name, statement, tactic_start, steps} : plan), _) =>
                let
                  val leaves = HolbuildMcpFileStates.flatten {tactic_start = tactic_start, steps = steps}
                  val looked = HolbuildMcpFileStates.lookup
                    {file = path, theorem = name,
                     start_key = start_cache_key path hash start_plan,
                     text = text, leaves = leaves}
                  fun done fields =
                    (SOME {name = name, statement = statement, tactic_start = tactic_start,
                           steps = steps, fields = fields, leaves = leaves,
                           plan = start_plan}, "")
                  fun has_state_ids fields =
                    List.exists (fn (key, _) => key = "state_ids") fields
                  fun run_proof_fresh () =
                    let val (session_opt, message) =
                          file_session_for {path = path, hash = hash, text = text,
                                           theorem = name, tactic_start = tactic_start,
                                           plan = start_plan} in
                      case session_opt of
                          NONE => (NONE, message)
                        | SOME {channel, ...} =>
                            let
                              val plan_tree = HolbuildMcpFileStates.plan_json {tactic_start = tactic_start, steps = steps}
                              val request =
                                JSON.OBJECT [("id", JSON.STRING "check"),
                                             ("op", JSON.STRING "run_proof"),
                                             ("theorem", JSON.STRING name),
                                             ("statement", JSON.STRING statement),
                                             ("plan", plan_tree)]
                              val answer = ask_worker (channel, request, worker_limits ())
                            in
                              if #ok answer then
                                let
                                  val fields = object_fields (#value answer)
                                  val _ = HolbuildMcpFileStates.store
                                    {file = path, theorem = name,
                                     start_key = start_cache_key path hash start_plan,
                                     file_hash = hash,
                                     text_hash = hash, tactic_start = tactic_start,
                                     text = text, leaves = leaves, fields = fields}
                                in done fields end
                              else (NONE, #kind answer ^ ": " ^ #message answer)
                            end
                    end
                in
                  case #answer looked of
                      SOME fields =>
                        if has_state_ids fields then done fields
                        else run_proof_fresh ()
                    | NONE => run_proof_fresh ()
                end
        end

fun find_step_for_line path text hash line col =
  case line_bounds text line of
      NONE => (NONE, "line " ^ Int.toString line ^ " is outside the script")
    | SOME bounds =>
        let
          val (line_start, _) = bounds
          val pos = line_position text bounds col
        in
          case theorem_at_line text line_start of
              NONE => (NONE, "line " ^ Int.toString line ^ " is not inside a theorem's proof")
            | SOME theorem =>
                let val (proof_opt, message) = ensure_proof path text hash theorem in
                  case proof_opt of
                      NONE => (NONE, message)
                    | SOME proof =>
                        case pick_leaf pos (#leaves proof) of
                            NONE => (NONE, "the theorem " ^ theorem ^ " has no proof steps")
                          | SOME (flat_pos, leaf) =>
                              case nth_opt (state_ids_of (#fields proof)) flat_pos of
                                  NONE => (NONE, "no worker state before step " ^ #path leaf)
                                | SOME state_id =>
                                    (SOME {state = state_id, theorem = theorem,
                                           tactic_start = #tactic_start proof,
                                           plan = #plan proof,
                                           leaf = leaf, line = line}, "")
                end
        end

(* --- hol_state_at and hol_try ------------------------------------------- *)

fun step_json (leaf : HolbuildMcpFileStates.leaf) =
  JSON.OBJECT [("index", JSON.INT (IntInf.fromInt (#index leaf))),
               ("path", JSON.STRING (#path leaf)),
               ("text", JSON.STRING (#text leaf))]

fun state_at_tool args =
  case (string_arg args "file", int_arg args "line") of
      (NONE, _) => error_result "hol_state_at needs a file"
    | (_, NONE) => error_result "hol_state_at needs a line"
    | (SOME file, SOME line) =>
        let val path = canonical_path file in
          if not (OS.FileSys.access (path, [OS.FileSys.A_READ])) then
            error_result ("no script at " ^ path)
          else
            let
              val text = read_text path
              val hash = HolbuildHash.string_sha256 text
              val col = int_arg args "col"
              val all_goals =
                (case Json.find "all_goals" [args] of
                     SOME (JSON.BOOL b) => b
                   | _ => false)
              val (found, message) = find_step_for_line path text hash line col
            in
              case found of
                  NONE => error_result message
                | SOME {state = state_id, theorem, tactic_start, plan = start_plan, leaf, ...} =>
                    let val (session_opt, session_message) =
                          file_session_for {path = path, hash = hash, text = text,
                                            theorem = theorem, tactic_start = tactic_start,
                                            plan = start_plan} in
                      case session_opt of
                          NONE => error_result session_message
                        | SOME {channel, ...} =>
                            let
                              val request = JSON.OBJECT [("id", JSON.STRING "state_at"),
                                                         ("op", JSON.STRING "goals"),
                                                         ("state", JSON.STRING state_id)]
                              val answer = ask_worker (channel, request, worker_limits ())
                            in
                              if not (#ok answer) then
                                error_result (#kind answer ^ ": " ^ #message answer)
                              else
                                let
                                  val goals =
                                    (case Json.find "goals" [#value answer] of
                                         SOME (JSON.ARRAY items) => items
                                       | _ => [])
                                  val total = List.length goals
                                  val shown = if all_goals then goals
                                              else (case goals of g :: _ => [g] | [] => [])
                                  val budget = #max_output_chars (!effective_config)
                                  val limited = HolbuildMcpOutputLimit.goals budget shown
                                  val limited_fields =
                                    (case limited of
                                         JSON.OBJECT fields => fields
                                       | _ => [("goals", JSON.ARRAY []), ("cut", JSON.BOOL true)])
                                  val base =
                                    [("file_hash", JSON.STRING hash),
                                     ("text_hash", JSON.STRING hash),
                                     ("start", start_json_of path hash start_plan),
                                     ("theorem", JSON.STRING theorem),
                                     ("theorem_name", JSON.STRING theorem),
                                     ("line", JSON.INT (IntInf.fromInt line)),
                                     ("count", JSON.INT (IntInf.fromInt total)),
                                     ("step", step_json leaf)]
                                  val full = JSON.OBJECT (limited_fields @ base)
                                  val wrapped = HolbuildMcpOutputLimit.answer budget full
                                in
                                  text_result (Json.encode wrapped)
                                end
                            end
                    end
            end
        end

fun tactics_arg args =
  case Json.find "tactics" [args] of
      SOME (JSON.ARRAY items) =>
        if length items < 1 orelse length items > 8 then NONE
        else if List.exists (fn JSON.STRING s => size s = 0 | _ => true) items then NONE
        else SOME (List.map (fn JSON.STRING s => s | _ => "") items)
    | _ => NONE

val tactics_error = "hol_try needs tactics: an array of 1 to 8 non-empty strings"

(* Cut one try result's goals to a share of max_output_chars, keeping goals an
   array and marking the result with cut: true when its goals were cut. *)
fun limit_try_result budget result =
  case result of
      JSON.OBJECT fields =>
        let
          val goal_values =
            (case List.find (fn (key, _) => key = "goals") fields of
                 SOME (_, JSON.ARRAY items) => items
               | _ => [])
          val limited = HolbuildMcpOutputLimit.goals budget goal_values
          val (new_goals, cut) =
            case limited of
                JSON.OBJECT lf =>
                  ((case List.find (fn (key, _) => key = "goals") lf of
                        SOME (_, JSON.ARRAY items) => items
                      | _ => []),
                   (case List.find (fn (key, _) => key = "cut") lf of
                        SOME (_, JSON.BOOL b) => b
                      | _ => true))
              | _ => ([], true)
          val fields' = List.map (fn (key, value) =>
                             if key = "goals" then (key, JSON.ARRAY new_goals)
                             else (key, value)) fields
        in
          if cut then JSON.OBJECT (fields' @ [("cut", JSON.BOOL true)])
          else JSON.OBJECT fields'
        end
    | other => other

fun try_tool args =
  case (string_arg args "file", int_arg args "line") of
      (NONE, _) => error_result "hol_try needs a file"
    | (_, NONE) => error_result "hol_try needs a line"
    | (SOME file, SOME line) =>
        (case tactics_arg args of
             NONE => error_result tactics_error
           | SOME tactics =>
               let val path = canonical_path file in
                 if not (OS.FileSys.access (path, [OS.FileSys.A_READ])) then
                   error_result ("no script at " ^ path)
                 else
                   let
                     val text = read_text path
                     val hash = HolbuildHash.string_sha256 text
                     val col = int_arg args "col"
                     val (found, message) = find_step_for_line path text hash line col
                   in
                     case found of
                         NONE => error_result message
                       | SOME {state = state_id, theorem, tactic_start, plan = start_plan, leaf, ...} =>
                           let val (session_opt, session_message) =
                                 file_session_for {path = path, hash = hash, text = text,
                                                   theorem = theorem, tactic_start = tactic_start,
                                                   plan = start_plan} in
                             case session_opt of
                                 NONE => error_result session_message
                               | SOME {channel, ...} =>
                                   let
                                     val request = with_timeout args
                                       (JSON.OBJECT [("id", JSON.STRING "try"),
                                                     ("op", JSON.STRING "try_tactics"),
                                                     ("state", JSON.STRING state_id),
                                                     ("tactics", JSON.ARRAY (List.map JSON.STRING tactics))])
                                     val answer = ask_worker (channel, request, worker_limits ())
                                   in
                                     if not (#ok answer) then
                                       error_result (#kind answer ^ ": " ^ #message answer)
                                     else
                                       case Json.find "results" [#value answer] of
                                           SOME (JSON.ARRAY results) =>
                                             let
                                               val budget = #max_output_chars (!effective_config)
                                               val share = Int.max (1, budget div Int.max (1, length results))
                                               val limited = List.map (limit_try_result share) results
                                               val base =
                                                 [("file_hash", JSON.STRING hash),
                                                  ("text_hash", JSON.STRING hash),
                                                  ("start", start_json_of path hash start_plan),
                                                  ("theorem", JSON.STRING theorem),
                                                  ("line", JSON.INT (IntInf.fromInt line)),
                                                  ("step", step_json leaf)]
                                             in
                                               let
                                                 val full = JSON.OBJECT (("results", JSON.ARRAY limited) :: base)
                                                 val wrapped = HolbuildMcpOutputLimit.answer budget full
                                               in
                                                 text_result (Json.encode wrapped)
                                               end
                                             end
                                         | _ => error_result "try_tactics answered no results"
                                   end
                           end
                   end
               end)

(* --- background search -------------------------------------------------- *)

fun field_string name fields =
  case List.find (fn (key, _) => key = name) fields of
      SOME (_, JSON.STRING s) => s
    | _ => ""

fun cheat_paths fields =
  case List.find (fn (key, _) => key = "cheats") fields of
      SOME (_, JSON.ARRAY items) =>
        List.mapPartial
          (fn JSON.OBJECT cf =>
              (case List.find (fn (key, _) => key = "path") cf of
                   SOME (_, JSON.STRING p) => SOME p
                 | _ => NONE)
            | _ => NONE) items
    | _ => []

fun failed_gap_path fields =
  case List.find (fn (key, _) => key = "failed") fields of
      SOME (_, JSON.OBJECT ff) =>
        (case List.find (fn (key, _) => key = "path") ff of
             SOME (_, JSON.STRING p) => SOME p
           | _ => NONE)
    | _ => NONE

fun leaf_index_of_path target leaves =
  let
    fun loop i [] = NONE
      | loop i (l :: rest) =
          if #path (l : HolbuildMcpFileStates.leaf) = target then SOME i
          else loop (i + 1) rest
  in loop 0 leaves end

fun state_index_for_path plan leaves state_ids gap_path =
  case leaf_index_of_path gap_path leaves of
      SOME i => i
    | NONE =>
        (case HolbuildMcpFileStates.node_span plan gap_path of
             SOME span =>
               let
                 fun count [] acc = acc
                   | count ((l : HolbuildMcpFileStates.leaf) :: rest) acc =
                       if #start l < #start span then count rest (acc + 1) else acc
               in count leaves 0 end
           | NONE => length state_ids)

fun collect_gaps {path, text, hash, theorems} =
  let
    val canonical = canonical_path path
    val opens = script_scope_opens text
    val declarations =
      (HolbuildMcpScript.outline text handle HolbuildMcpScript.Error _ => [])
    fun is_theorem ({kind, ...} : HolbuildMcpScript.declaration) =
      kind = "Theorem" orelse kind = "Triviality"
    fun matches ({name, ...} : HolbuildMcpScript.declaration) =
      case theorems of
          NONE => true
        | SOME names => List.exists (fn wanted => wanted = name) names
    val selected = List.filter (fn d => is_theorem d andalso matches d) declarations
    fun make_gap (theorem, statement, tactic_start, steps, start_plan, state_index, gap_path, kind) =
      let
        val plan_json =
          HolbuildMcpFileStates.plan_json {tactic_start = tactic_start, steps = steps}
        val launch =
          fn () => launch_bg_worker {path = canonical, text = text, hash = hash,
                                     opens = opens, plan = start_plan}
      in
        {theorem = theorem, path = gap_path, kind = kind,
         state_index = state_index, statement = statement,
         plan_json = plan_json, original = NONE, launch = launch}
          : HolbuildMcpBackground.gap
      end
    fun gaps_from_paths proof gap_paths kind =
      let
        val fields = #fields proof
        val leaves = #leaves proof
        val state_ids = state_ids_of fields
        fun one gap_path =
          let val idx = state_index_for_path
                          {tactic_start = #tactic_start proof, steps = #steps proof}
                          leaves state_ids gap_path
          in make_gap (#name proof, #statement proof, #tactic_start proof, #steps proof,
                      #plan proof, idx, gap_path, kind) end
      in List.map one gap_paths end
    fun gap_for ({name, body, ...} : HolbuildMcpScript.declaration) =
      let
        val plan_choice = choose_plan {path = canonical, theorem = name, hash = hash}
      in
        case plan_choice of
            (NONE, _) => []
          | (SOME start_plan, _) =>
              (case body of
                   SOME {cheat = true, ...} =>
                     (case (plan_for {file = canonical, theorem = name} handle _ => NONE) of
                          NONE => []
                        | SOME ({theorem = tn, statement, tactic_start, steps} : plan) =>
                            let val leaves = HolbuildMcpFileStates.flatten
                                               {tactic_start = tactic_start, steps = steps} in
                              List.map (fn l =>
                                let val idx = case leaf_index_of_path (#path l) leaves of
                                                  SOME i => i
                                                | NONE => #index l
                                in make_gap (tn, statement, tactic_start, steps,
                                             start_plan, idx, #path l, "gap") end) leaves
                            end)
                 | _ =>
                     (case ensure_proof canonical text hash name of
                          (NONE, _) => []
                        | (SOME proof, _) =>
                            let
                              val fields = #fields proof
                              val status = field_string "status" fields
                            in
                              if status = "has_cheat" then
                                gaps_from_paths proof (cheat_paths fields) "gap"
                              else if status = "failed" then
                                (case failed_gap_path fields of
                                     SOME p => gaps_from_paths proof [p] "failure"
                                   | NONE => [])
                              else []
                            end))
      end
    val gaps = List.concat (List.map gap_for selected)
  in gaps end

fun collect_slow {path, text, hash} =
  let
    val c = !effective_config
    val slow_cfg = #slow c
    val canonical = canonical_path path
    val opens = script_scope_opens text
    val steps =
      HolbuildMcpSlowSteps.list
        {scope = canonical, min_ms = #min_ms slow_cfg, limit = 20}
    fun make_slow (s : HolbuildMcpSlowSteps.slow_step) =
      let
        val theorem = #theorem s
        val plan_choice = choose_plan {path = canonical, theorem = theorem, hash = hash}
      in
        case plan_choice of
            (NONE, _) => []
          | (SOME start_plan, _) =>
              (case (plan_for {file = canonical, theorem = theorem} handle _ => NONE) of
                   NONE => []
                 | SOME ({theorem = tn, statement, tactic_start, steps} : plan) =>
                     let
                       val plan_json =
                         HolbuildMcpFileStates.plan_json
                           {tactic_start = tactic_start, steps = steps}
                       val launch =
                         fn () => launch_bg_worker {path = canonical, text = text,
                                                   hash = hash, opens = opens,
                                                   plan = start_plan}
                     in
                       [{theorem = tn, path = "slow:" ^ Int.toString (#step s),
                         kind = "slow", state_index = #step s, statement = statement,
                         plan_json = plan_json, original = SOME (#text s),
                         launch = launch} : HolbuildMcpBackground.gap]
                     end)
      end
  in
    List.concat (List.map make_slow steps)
  end

val auto_mutex = Mutex.mutex ()
val auto_started : string list ref = ref []

fun locked_auto f = (Mutex.lock auto_mutex; f () before Mutex.unlock auto_mutex)

fun start_job_for_file {path, text, hash, theorems} =
  let
    val c = !effective_config
    val canonical = canonical_path path
    val gaps =
      collect_gaps {path = canonical, text = text, hash = hash, theorems = theorems} @
      (if #optimise (#slow c) then collect_slow {path = canonical, text = text, hash = hash}
       else [])
    val job_id = HolbuildMcpBackground.start c {file = canonical, file_hash = hash, gaps = gaps}
  in (job_id, gaps) end

fun auto_start {key, path, text, hash, theorems} =
  let
    val c = !effective_config
    val bg = #background c
  in
    if not (#enabled bg) then ()
    else
      let
        val take = locked_auto (fn () =>
          if List.exists (fn k => k = key) (!auto_started) then false
          else (auto_started := key :: !auto_started; true))
      in
        if take then
          (let val (_, gaps) = start_job_for_file {path = path, text = text, hash = hash,
                                                   theorems = theorems}
           in ignore gaps end
             handle _ => ())
        else ()
      end
  end

fun sml_files_under root =
  let
    fun entries dir =
      let
        val stream = OS.FileSys.openDir dir
        fun loop acc =
          case OS.FileSys.readDir stream of
              NONE => rev acc
            | SOME name => loop (name :: acc)
      in
        (loop [] before OS.FileSys.closeDir stream)
        handle e => (OS.FileSys.closeDir stream handle _ => (); raise e)
      end
    fun walk dir =
      if not (HolbuildFileUtil.is_dir dir) then []
      else
        List.concat
          (List.map (fn name =>
             if name = "." orelse name = ".." orelse
                (name <> "" andalso String.sub (name, 0) = #".")
             then []
             else
               let val path = OS.Path.concat (dir, name) in
                 if HolbuildFileUtil.is_dir path then walk path
                 else if String.isSuffix ".sml" name then [path] else []
               end) (entries dir))
  in walk root end

fun parse_theorems_arg args =
  case Json.find "theorems" [args] of
      NONE => SOME NONE
    | SOME (JSON.ARRAY items) =>
        let
          fun one (JSON.STRING s) = SOME s
            | one _ = NONE
          val parsed = List.map one items
        in
          if List.exists (fn x => not (Option.isSome x)) parsed then NONE
          else SOME (SOME (List.map valOf parsed))
        end
    | SOME _ => NONE

fun hol_search_gaps_tool args =
  case string_arg args "file" of
      NONE => error_result "hol_search_gaps needs a file"
    | SOME file =>
        let val path = canonical_path file in
          if not (OS.FileSys.access (path, [OS.FileSys.A_READ])) then
            error_result ("no script at " ^ path)
          else
            let
              val _ = watch_file path
              val c = !effective_config
              val bg = #background c
            in
              if not (#enabled bg) then
                error_result ("tool_disabled: background is off (" ^
                              HolbuildMcpConfig.source_of c "background.enabled" ^ ")")
              else
                case parse_theorems_arg args of
                    NONE =>
                      error_result "hol_search_gaps theorems must be an array of strings"
                  | SOME theorems =>
                      let
                        val text = read_text path
                        val hash = HolbuildHash.string_sha256 text
                        val (job_id, gaps) =
                          start_job_for_file {path = path, text = text, hash = hash,
                                              theorems = theorems}
                        val findings = HolbuildMcpBackground.findings path hash
                      in
                        text_result (Json.encode (JSON.OBJECT
                          [("job_id", JSON.STRING job_id),
                           ("file", JSON.STRING path),
                           ("file_hash", JSON.STRING hash),
                           ("text_hash", JSON.STRING hash),
                           ("gaps", JSON.INT (IntInf.fromInt (length gaps))),
                           ("findings", JSON.ARRAY (List.map finding_json findings))]))
                      end
            end
        end

fun hol_slow_steps_tool args =
  case string_arg args "scope" of
      NONE => error_result "hol_slow_steps needs a scope"
    | SOME scope =>
        let
          val c = !effective_config
          val budget = #max_output_chars c
          val min_ms =
            case int_arg args "min_ms" of
                SOME n => n
              | NONE => #min_ms (#slow c)
          val limit =
            case int_arg args "limit" of
                SOME n => Int.max (1, Int.min (1000, n))
              | NONE => 50
          val steps =
            HolbuildMcpSlowSteps.list {scope = scope, min_ms = Int.max (0, min_ms), limit = limit}
          val text_cap = Int.max (80, budget div 4)
          fun short_text text =
            if size text <= text_cap then (text, false)
            else (String.substring (text, 0, text_cap) ^ "...", true)
          val shortened =
            List.exists (fn (s : HolbuildMcpSlowSteps.slow_step) => #text s <> #1 (short_text (#text s))) steps
          fun step_json (s : HolbuildMcpSlowSteps.slow_step) =
            let val (text, _) = short_text (#text s) in
              JSON.OBJECT
                [("theory", JSON.STRING (#theory s)),
                 ("theorem", JSON.STRING (#theorem s)),
                 ("step", JSON.INT (IntInf.fromInt (#step s))),
                 ("line", JSON.INT (IntInf.fromInt (#line s))),
                 ("ms", JSON.INT (IntInf.fromInt (#ms s))),
                 ("text", JSON.STRING text)]
            end
          fun assemble kept cut =
            JSON.OBJECT
              [("scope", JSON.STRING scope),
               ("min_ms", JSON.INT (IntInf.fromInt min_ms)),
               ("cut", JSON.BOOL cut),
               ("steps", JSON.ARRAY (List.map step_json kept))]
          fun fit [] kept _ = (List.rev kept, false)
            | fit (s :: rest) kept cut =
                let val candidate = assemble (List.rev (s :: kept)) true in
                  if size (Json.encode candidate) <= budget then fit rest (s :: kept) cut
                  else (List.rev kept, true)
                end
          val (kept, dropped) = fit steps [] false
          val cut = shortened orelse dropped orelse length kept < length steps
          val full = assemble kept cut
          val limited = HolbuildMcpOutputLimit.answer budget full
        in
          text_result (Json.encode limited)
        end

val _ =
  (HolbuildMcpBackground.user_charge :=
     (fn () =>
        let val c = !effective_config
            val per = Int.min (#max_heap_mb c, HolbuildMcpBackground.total_mb c)
        in per * (length (!sessions) + HolbuildMcpJobs.active_count ()) end);
   background_open_hook :=
     (fn (path, hash) =>
        let val c = !effective_config
            val bg = #background c
        in
          if #enabled bg andalso #when_ bg = "open" then
            ignore (Thread.fork (fn () =>
              (let val canonical = canonical_path path in
                 auto_start {key = "open:" ^ canonical ^ ":" ^ hash,
                             path = canonical, text = read_text canonical,
                             hash = hash, theorems = NONE}
               end handle _ => ()), []))
          else ()
        end
        handle _ => ());
   background_build_hook :=
     (fn (project, failed, log, targets) =>
        let val c = !effective_config
            val bg = #background c
            val log_text = read_text log handle _ => ""
            val log_cheated = String.isSubstring "holbuild cheated-failure" log_text
        in
          if #enabled bg andalso #when_ bg = "build" then
            let
              val src = OS.Path.concat (project, "src")
              val root = if HolbuildFileUtil.is_dir src then src else project
              val files = sml_files_under root
            in
              List.app (fn path =>
                let
                  val text = read_text path
                  val canonical = canonical_path path
                  val thy = script_theory text path
                  val declarations = HolbuildMcpScript.outline text handle _ => []
                  fun has_cheat ({body = SOME {cheat = true, ...}, ...} : HolbuildMcpScript.declaration) = true
                    | has_cheat _ = false
                  val file_has_cheat = List.exists has_cheat declarations
                  val mentions_log =
                    String.isSubstring canonical log_text orelse
                    String.isSubstring (OS.Path.base path) log_text orelse
                    String.isSubstring thy log_text
                  val target_match =
                    List.exists (fn t => t = thy orelse t = path orelse
                                         t = canonical orelse t = OS.Path.base path) targets
                  val wanted =
                    if failed orelse log_cheated then
                      mentions_log orelse (not (null targets) andalso target_match)
                    else file_has_cheat andalso (null targets orelse target_match)
                  val trigger = failed orelse log_cheated orelse file_has_cheat
                in
                  if wanted andalso trigger then
                    let val hash = HolbuildHash.string_sha256 text in
                      auto_start {key = "build:" ^ canonical ^ ":" ^ hash,
                                  path = canonical, text = text, hash = hash,
                                  theorems = NONE}
                    end
                  else ()
                end handle _ => ()) files
            end
          else ()
        end
        handle _ => ()))

(* --- the tool table ----------------------------------------------------- *)

fun schema properties required =
  JSON.OBJECT [("type", JSON.STRING "object"),
               ("properties", properties),
               ("required", JSON.ARRAY (List.map JSON.STRING required))]

fun tool name description properties required =
  JSON.OBJECT [("name", JSON.STRING name), ("description", JSON.STRING description),
               ("inputSchema", schema properties required)]

fun property kind description =
  JSON.OBJECT [("type", JSON.STRING kind), ("description", JSON.STRING description)]

val tools =
  [tool "hol_project_status" "The project the server runs in, its open sessions and the worker limits." (JSON.OBJECT []) [],
   tool "hol_open_session" "Start a HOL worker on a script: its theory is loaded from holbuild's checkpoint and its own open lines are opened."
     (JSON.OBJECT [("script", property "string" "path to the script"),
                   ("theory", property "string" "theory name, derived from the script when absent")]) ["script"],
   tool "hol_goal" "The goal state at the start of a theorem, from its statement as written in the script."
     (JSON.OBJECT [("session", property "string" "session"),
                   ("theorem", property "string" "theorem name"),
                   ("statement", property "string" "the statement, as written")]) ["session", "theorem", "statement"],
   tool "hol_proof_state" "The goals of a state."
     (JSON.OBJECT [("session", property "string" "session"),
                   ("state", property "string" "state")]) ["session", "state"],
   tool "hol_apply_tactic" "Apply tactic text to a state's goals; answers a new state. A tactic that does not finish in time is stopped and answers tactic_timeout; the state is unchanged."
     (JSON.OBJECT [("session", property "string" "session"),
                   ("state", property "string" "state"),
                   ("tactic", property "string" "tactic text, in the script's scope"),
                   ("timeout_ms", property "integer" "stop the tactic after this many ms (default 30000, at most 240000); the session survives")]) ["session", "state", "tactic"],
   tool "hol_prove" "Check a state with no goals against the kernel, and report the theorem's statement, hypotheses and oracles."
     (JSON.OBJECT [("session", property "string" "session"),
                   ("state", property "string" "state")]) ["session", "state"],
   tool "hol_check" "Check a script theorem against the analyser's proof plan, from the script text itself; answers proved, failed or has_cheat with per-step timings and a content-keyed cache (cached_steps)."
     (JSON.OBJECT [("file", property "string" "path to the script"),
                   ("theorem", property "string" "theorem name"),
                   ("timeout_ms", property "integer" "stop each tactic after this many ms")]) ["file", "theorem"],
   tool "hol_file_status" "The theorems a script declares and whether their last check is still valid for its current text."
     (JSON.OBJECT [("file", property "string" "path to the script")]) ["file"],
   tool "hol_state_at" "The goals before the proof plan's step at a script line: all goals when all_goals is true, otherwise the first goal only; goals are cut to max_output_chars with cut: true. Answers file_hash, text_hash, start, theorem, line and step; runs and caches the theorem's check when needed."
     (JSON.OBJECT [("file", property "string" "path to the script"),
                   ("line", property "integer" "1-based line number in the script"),
                   ("col", property "integer" "1-based column on the line (default: the line's first non-space character)"),
                   ("all_goals", property "boolean" "return every goal instead of only the first")]) ["file", "line"],
   tool "hol_try" "Try 1 to 8 tactics from the state before the proof plan's step at a script line, each under its own limit; answers results in the same order with tactic, result, goals, error and ms, plus file_hash, text_hash, start, theorem, line and step."
     (JSON.OBJECT [("file", property "string" "path to the script"),
                   ("line", property "integer" "1-based line number in the script"),
                   ("col", property "integer" "1-based column on the line (default: the line's first non-space character)"),
                   ("tactics", JSON.OBJECT [("type", JSON.STRING "array"),
                                            ("items", property "string" "tactic text"),
                                            ("description", JSON.STRING "1 to 8 non-empty tactic strings")]),
                   ("timeout_ms", property "integer" "stop each tactic after this many ms")]) ["file", "line", "tactics"],
   tool "hol_search_gaps" "Start a background search over a script's gaps (cheat proofs) and failing steps: stage 1 closers, stage 2 project closers, stage 3 metis_tac with applicable theorems. Findings are reported by hol_file_status and hol_check."
     (JSON.OBJECT [("file", property "string" "path to the script"),
                   ("theorems", JSON.OBJECT [("type", JSON.STRING "array"),
                                             ("items", property "string" "theorem name"),
                                             ("description", JSON.STRING "only these theorems (default: all in the file)")])]) ["file"],
   tool "hol_slow_steps" "The slowest proof steps of a file, a theory or the project, from recorded step timings, slowest first."
     (JSON.OBJECT [("scope", property "string" "a file, a theory (ATheory) or project"),
                   ("min_ms", property "integer" "minimum step time in ms (default slow.min_ms)"),
                   ("limit", property "integer" "at most this many steps (default 50)")]) ["scope"],
   tool "hol_outline" "The script's declarations in order: kind, name, statement, and the byte range of each proof body (marked when it is a cheat)."
     (JSON.OBJECT [("session", property "string" "session")]) ["session"],
   tool "hol_write_proof" "Verify a proof text against the statement the script declares for a theorem, then write it into that theorem's body and nothing else. Answers verified_in_session, or stale if the file changed since the session read it. Only a build verdict makes it part of the theory."
     (JSON.OBJECT [("session", property "string" "session"),
                   ("theorem", property "string" "theorem name, as declared in the script"),
                   ("tactic_text", property "string" "the proof body: tactic text, in the script's scope"),
                   ("expected_file_hash", property "string" "refuse unless the script has this hash"),
                   ("timeout_ms", property "integer" "stop the tactic after this many ms (default 30000, at most 240000); the session survives")])
     ["session", "theorem", "tactic_text"],
   tool "hol_search" "Find theorems by name (prefix or exact), constants by type, or theorems by term pattern; exactly one of name, type, pattern. Ordered by theory, then name; at most limit (default 20, at most 100)."
     (JSON.OBJECT [("session", property "string" "session"),
                   ("name", property "string" "theorem name or prefix"),
                   ("type", property "string" "a HOL type, e.g. num -> num"),
                   ("pattern", property "string" "a term pattern, e.g. MAP f (x :: xs)"),
                   ("theory", property "string" "only this theory"),
                   ("limit", property "integer" "at most this many results")]) ["session"],
   tool "hol_lookup" "A constant's kind, type, defining theorem, defining equations, induction and cases rules."
     (JSON.OBJECT [("session", property "string" "session"),
                   ("constant", property "string" "name or theory$name")]) ["session", "constant"],
   tool "hol_related" "The facts around a constant: its theory's theorems that mention it, its exported rewrites, its datatypes' rules."
     (JSON.OBJECT [("session", property "string" "session"),
                   ("constant", property "string" "name or theory$name"),
                   ("limit", property "integer" "at most this many theorems")]) ["session", "constant"],
   tool "hol_applicable" "Ranked candidate theorems for a state's first goal (a suggestion; the reply says how it ranked). Never claims a tactic applies."
     (JSON.OBJECT [("session", property "string" "session"),
                   ("state", property "string" "state"),
                   ("limit", property "integer" "at most this many results")]) ["session", "state"],
   tool "hol_build" "Start a holbuild build (or check) as an owned job." 
     (JSON.OBJECT [("targets", JSON.OBJECT [("type", JSON.STRING "array")]),
                   ("mode", property "string" "build or check"),
                   ("wait", property "boolean" "wait for the verdict"),
                   ("directory", property "string" "project directory to build in (a worktree); the server's own when absent"),
                   ("cheat_failures", property "boolean" "store failing proofs under an oracle and carry on; the build exits non-zero and never publishes such a theory")]) [],
   tool "hol_wait" "Wait for a build job's verdict: proved, failed, timeout, out_of_memory." 
     (JSON.OBJECT [("job_id", property "string" "job")]) ["job_id"],
   tool "hol_sync" "Whether the script changed since the session last read or wrote it, and accept it as it is now: a later hol_write_proof writes into this version. The loaded definitions stay those of the session's start; open a new session after changing a definition."
     (JSON.OBJECT [("session", property "string" "session")]) ["session"],
   tool "hol_release" "End a session and its worker."
     (JSON.OBJECT [("session", property "string" "session")]) ["session"]]

(* The group a tool belongs to: which `tools` entries list and allow it. A
   name outside the table is a file tool, so an unknown name still answers
   `no tool` while the file group is on. *)
val session_tools =
  ["hol_open_session", "hol_goal", "hol_proof_state", "hol_apply_tactic", "hol_prove", "hol_release"]
val search_tools = ["hol_search", "hol_lookup", "hol_related", "hol_applicable"]
val build_tools = ["hol_build", "hol_wait"]
val background_tools = ["hol_search_gaps"]
val slow_tools = ["hol_slow_steps"]
val file_tools =
  ["hol_outline", "hol_write_proof", "hol_sync", "hol_project_status",
   "hol_check", "hol_state_at", "hol_try", "hol_file_status"]

fun member_tool name group = List.exists (fn tool => tool = name) group

val grouped_tools =
  [("session", session_tools), ("search", search_tools),
   ("build", build_tools), ("background", background_tools), ("slow", slow_tools),
   ("file", file_tools)]

fun tool_group name =
  case List.find (fn (_, group) => member_tool name group) grouped_tools of
      SOME (group, _) => group
    | NONE => "file"

fun group_enabled group =
  List.exists (fn enabled => enabled = group) (HolbuildMcpConfig.tool_groups (!effective_config))

fun tool_name (JSON.OBJECT fields) =
      (case List.find (fn (key, _) => key = "name") fields of
           SOME (_, JSON.STRING name) => name
         | _ => "")
  | tool_name _ = ""

fun visible_tools () =
  List.filter (fn tool => group_enabled (tool_group (tool_name tool))) tools

fun call_tool args =
  let
    val name = case string_arg args "name" of SOME n => n | NONE => ""
    val arguments = case Json.find "arguments" [args] of
                        SOME value => value
                      | NONE => JSON.OBJECT []
    fun disabled () =
      let val group = tool_group name
          val source = HolbuildMcpConfig.source_of (!effective_config) "tools"
      in error_result ("tool_disabled: " ^ group ^ " is off (" ^ source ^ ")") end
  in
    if name = "" then error_result "tools/call needs a name"
    else if not (group_enabled (tool_group name)) then disabled ()
    else case name of
        "hol_project_status" => status_tool ()
      | "hol_open_session" => open_session arguments
      | "hol_goal" => goal_tool arguments
      | "hol_proof_state" => proof_state_tool arguments
      | "hol_apply_tactic" => apply_tool arguments
      | "hol_prove" => prove_tool arguments
      | "hol_check" => file_check_tool arguments
      | "hol_file_status" => file_status_tool arguments
      | "hol_search_gaps" => hol_search_gaps_tool arguments
      | "hol_slow_steps" => hol_slow_steps_tool arguments
      | "hol_state_at" => state_at_tool arguments
      | "hol_try" => try_tool arguments
      | "hol_outline" => outline_tool arguments
      | "hol_write_proof" => write_proof_tool arguments
      | "hol_search" => search_tool arguments
      | "hol_lookup" => lookup_tool arguments
      | "hol_related" => related_tool arguments
      | "hol_applicable" => applicable_tool arguments
      | "hol_build" => build_tool arguments
      | "hol_wait" => wait_tool arguments
      | "hol_sync" => sync_tool arguments
      | "hol_release" => release_tool arguments
      | other => error_result ("no tool " ^ other)
  end

(* --- JSON-RPC ----------------------------------------------------------- *)

fun say text = (TextIO.output (TextIO.stdOut, text ^ "\n"); TextIO.flushOut TextIO.stdOut)

fun reply id result =
  say (Json.encode (JSON.OBJECT [("jsonrpc", JSON.STRING "2.0"), ("id", id),
                                 ("result", result)]))

fun failure id code message =
  say (Json.encode (JSON.OBJECT [("jsonrpc", JSON.STRING "2.0"), ("id", id),
                                 ("error", JSON.OBJECT [("code", JSON.INT (IntInf.fromInt code)),
                                                        ("message", JSON.STRING message)])]))

fun method_of request = case Json.find "method" [request] of
                            SOME (JSON.STRING text) => text
                          | _ => ""

fun id_of request = case Json.find "id" [request] of
                        SOME value => value
                      | NONE => JSON.NULL

val has_id = fn request => case Json.find "id" [request] of SOME _ => true | NONE => false

fun params_of request = case Json.find "params" [request] of SOME value => value | NONE => JSON.OBJECT []

fun is_enabled () = #enabled (!effective_config)

fun disabled_source () = HolbuildMcpConfig.source_of (!effective_config) "enabled"

fun disabled_note () = "disabled by " ^ disabled_source ()

fun dispatch request =
  case method_of request of
      "initialize" =>
        reply (id_of request) (JSON.OBJECT
          [("protocolVersion", JSON.STRING protocol_version),
           ("capabilities", JSON.OBJECT [("tools", JSON.OBJECT [])]),
           ("serverInfo", JSON.OBJECT [("name", JSON.STRING "holbuild-mcp"),
                                       ("version", JSON.STRING server_version)])])
    | "ping" => reply (id_of request) (JSON.OBJECT [])
    | "tools/list" =>
        reply (id_of request)
          (if is_enabled ()
           then JSON.OBJECT [("tools", JSON.ARRAY (visible_tools ()))]
           else JSON.OBJECT [("tools", JSON.ARRAY []),
                             ("note", JSON.STRING (disabled_note ()))])
    | "tools/call" =>
        reply (id_of request)
          (if is_enabled ()
           then call_tool (params_of request)
           else error_result (disabled_note ()))
    | "notifications/initialized" => ()
    | "notifications/cancelled" => ()
    | other => failure (id_of request) ~32601 ("no method " ^ other)

fun loop () =
  case TextIO.inputLine TextIO.stdIn of
      NONE => ()
    | SOME line =>
        let
          val text = if String.isSuffix "\n" line then String.substring (line, 0, size line - 1) else line
          val _ =
            if text = "" then ()
            else
              case Json.decode text of
                  request => (dispatch request
                              handle e =>
                                (if has_id request
                                 then failure (id_of request) ~32602
                                        ("the request failed: " ^ General.exnMessage e)
                                 else ()))
                handle Json.NotJson message => failure JSON.NULL ~32700 message
        in
          loop ()
        end

fun stop_all () =
  (List.app (fn ({child, channel, prover_dir, ...} : session) =>
               (Process.close_channel channel;
                ignore (Process.stop (child, 1000));
                (case prover_dir of
                     SOME dir => (HolbuildMcpProvers.release dir handle _ => ())
                   | NONE => ())))
            (!sessions);
   HolbuildMcpBackground.stop_all ())

val watcher_seen : (string * string) list ref = ref []

fun watcher_start_jobs canonical text hash =
  let
    val c = !effective_config
    val bg = #background c
    val gaps =
      collect_gaps {path = canonical, text = text, hash = hash, theorems = NONE} @
      (if #optimise (#slow c) then collect_slow {path = canonical, text = text, hash = hash}
       else [])
  in
    if null gaps then ()
    else auto_start {key = "watch:" ^ canonical ^ ":" ^ hash, path = canonical,
                     text = text, hash = hash, theorems = NONE}
  end

fun watcher_tick () =
  let
    val c = !effective_config
    val bg = #background c
  in
    if not (#enabled bg) orelse #when_ bg <> "watch" then ()
    else
      let
        val files =
          (Mutex.lock watched_mutex;
           let val fs = !watched_files in (Mutex.unlock watched_mutex; fs) end)
      in
        List.app (fn canonical =>
          ((let
              val text = read_text canonical
              val hash = HolbuildHash.string_sha256 text
              val prev = List.find (fn (p, _) => p = canonical) (!watcher_seen)
            in
              case prev of
                  SOME (_, old_hash) =>
                    if old_hash = hash then ()
                    else
                      (HolbuildMcpBackground.cancel_file_hash (canonical, old_hash)
                         handle _ => ();
                       watcher_seen :=
                         (canonical, hash) ::
                         List.filter (fn (p, _) => p <> canonical) (!watcher_seen);
                       watcher_start_jobs canonical text hash)
                | NONE =>
                    (watcher_seen := (canonical, hash) :: !watcher_seen;
                     watcher_start_jobs canonical text hash)
            end) handle _ => ())) files
      end
  end

fun watcher_loop () =
  (OS.Process.sleep (Time.fromMilliseconds 500);
   (watcher_tick () handle _ => ());
   watcher_loop ())

fun serve config =
  (effective_config := config;
   (let val bg = #background config in
      if #enabled bg andalso #when_ bg = "watch"
      then ignore (Thread.fork (watcher_loop, []))
      else () end);
   loop (); stop_all ())

end
