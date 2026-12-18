(* The HOL worker of holbuild mcp, loaded into HOL by source:
     holbuild run --from THEORY bootstrap.sml
   It reads one request line on the descriptor named by HOLMCP_REQUEST_FD and
   writes one reply line on its standard output, both as JSON objects. *)

structure HolbuildWorker =
struct

(* The worker is a request loop: a failed proof must raise back to the op
   that runs it, not print and exit the process the way a batch HOL script
   does. *)
val _ = Globals.interactive := true;

val protocol = "holmcp-worker/1"

fun fail message = raise Fail message

fun env name =
  case OS.Process.getEnv name of
      SOME text => text
    | NONE => fail (name ^ " is not set")

(* Replies go to their own descriptor, not to standard output, which HOL
   prints on while it compiles and the run in between may hold back. *)
(* The two ends of the pipes the worker talks over. *)
fun outstream_of fd =
  TextIO.mkOutstream
    (TextIO.StreamIO.mkOutstream
       (Posix.IO.mkTextWriter {fd = fd, name = "reply", appendMode = false,
                               chunkSize = 0, initBlkMode = true},
        IO.BLOCK_BUF))

fun fd_instream number =
  let
    val reader = Posix.IO.mkTextReader
                   {fd = Posix.FileSys.wordToFD (SysWord.fromInt number),
                    name = "request", initBlkMode = true}
  in
    TextIO.mkInstream (TextIO.StreamIO.mkInstream (reader, ""))
  end

(* Replies go to their own descriptor, not to standard output, which HOL
   prints on while it compiles and the run in between may hold back. *)
val reply_out =
  outstream_of
    (Posix.FileSys.wordToFD
       (SysWord.fromInt
          (case OS.Process.getEnv "HOLMCP_REPLY_FD" of
                SOME text => valOf (Int.fromString text)
              | NONE => 1)))

fun say text = (TextIO.output (reply_out, text ^ "\n"); TextIO.flushOut reply_out)

fun request_stream () =
  fd_instream (valOf (Int.fromString (env "HOLMCP_REQUEST_FD")))

(* A digest of the sources the worker was loaded from, so a reply says which
   worker it came from without trusting a version number. *)
fun digest_file path =
  let
    val input = TextIO.openIn path
    fun loop (hash, count) =
      case TextIO.input1 input of
          NONE => (hash, count)
        | SOME c =>
            loop (Word.andb (hash * 0w33 + Word.fromInt (Char.ord c), 0wxFFFFFF), count + 1)
  in
    (loop (0w5381, 0) before TextIO.closeIn input)
    handle _ => (0w0, 0)
  end

fun digest (paths, hol_rev) =
  let
    val (hash, count) =
      List.foldl (fn (path, (h, n)) =>
                     let val (h', n') = digest_file path
                     in (Word.andb (h * 0w33 + h', 0wxFFFFFF), n + n') end)
                 (0w5381, 0) paths
  in
    String.concatWith "/" [Int.toString count, Int.toString (Word.toInt hash), hol_rev]
  end

(* Source compiled at the worker's own top level, so that the names it
   defines and opens stay visible to everything compiled after it. This is
   what holbuild's own proof runtime does for a proof fragment. *)
fun compile_text text =
  let
    val stream = TextIO.openString (HOLSource.fromString {quietOpen = false, print = fn _ => ()} text)
    fun infn () = TextIO.input1 stream
  in
    (while not (TextIO.endOfStream stream) do PolyML.compiler (infn, []) ();
     TextIO.closeIn stream; true)
    handle Interrupt => (TextIO.closeIn stream; raise Interrupt)
         | _ => (TextIO.closeIn stream; false)
  end

(* Compile SOURCE at the worker's top level, returning (ok, error message).
   Compiler errors are collected through CPErrorMessageProc, which carries
   the diagnostic text rather than only the Fail "Static Errors" exception. *)
fun compile_source source =
  let
    val stream = TextIO.openString (HOLSource.fromString {quietOpen = false, print = fn _ => ()} source)
    fun infn () = TextIO.input1 stream
    val chunks : string list ref = ref []
    fun pretty_string p =
      let val pieces : string list ref = ref []
      in PolyML.prettyPrint (fn chunk => pieces := chunk :: !pieces, 80) p;
         String.concat (rev (!pieces)) end
    fun error_message {context, hard, message, ...} =
      if hard then
        let val parts = (case context of NONE => [] | SOME p => [pretty_string p]) @
                        [pretty_string message]
        in chunks := !chunks @ [String.concat parts] end
      else ()
    val params = [PolyML.Compiler.CPOutStream (fn _ => ()),
                  PolyML.Compiler.CPErrorMessageProc error_message]
    fun loop () =
      if TextIO.endOfStream stream then ()
      else (PolyML.compiler (infn, params) (); loop ())
  in
    ((loop (); TextIO.closeIn stream;
      if null (!chunks) then (true, "")
      else (false, String.concatWith "\n" (!chunks)))
     handle Interrupt => (TextIO.closeIn stream; raise Interrupt)
          | e =>
              (TextIO.closeIn stream;
               let val m = General.exnMessage e
                   val m = if m = "" then General.exnName e else m
               in (false, if null (!chunks) then m else String.concatWith "\n" (!chunks)) end))
  end

(* --- replies ------------------------------------------------------------ *)

fun object fields = JSON.OBJECT fields
fun str name text = (name, JSON.STRING text)
fun num name n = (name, JSON.INT (IntInf.fromInt n))
fun flag name b = (name, JSON.BOOL b)
fun strings name items = (name, JSON.ARRAY (List.map JSON.STRING items))

fun reply id fields =
  say (HolbuildMcpJson.encode (object ((str "id" id) :: flag "ok" true :: fields)))

fun refusal id kind message =
  say (HolbuildMcpJson.encode
         (object [str "id" id, flag "ok" false, str "kind" kind, str "message" message]))

(* --- the fields of a request ------------------------------------------- *)

fun lookup name value =
  case value of
      JSON.OBJECT fields =>
        (case List.find (fn (key, _) => key = name) fields of
             SOME (_, found) => SOME found
           | NONE => NONE)
    | _ => NONE

fun as_string value =
  case value of
      JSON.STRING text => SOME text
    | _ => NONE

fun text_field value name fallback =
  case lookup name value of
      SOME found => (case as_string found of SOME text => text | NONE => fallback)
    | NONE => fallback

fun optional_field value name =
  case lookup name value of
      SOME found => as_string found
    | NONE => NONE

fun int_field value name fallback =
  case lookup name value of
      SOME (JSON.INT n) => (IntInf.toInt n handle Overflow => fallback)
    | _ => fallback

fun strings_field value name =
  case lookup name value of
      SOME (JSON.ARRAY items) => List.mapPartial as_string items
    | _ => []

fun bool_field value name fallback =
  case lookup name value of
      SOME (JSON.BOOL b) => b
    | _ => fallback

fun step_items_field request =
  case lookup "steps" request of
      SOME (JSON.ARRAY items) => SOME items
    | _ => (case lookup "plan" request of
                SOME (JSON.ARRAY items) => SOME items
              | _ => NONE)

type proof_step = {index : int, path : string, text : string}

fun parse_steps i [] = []
  | parse_steps i (item :: rest) =
      {index = int_field item "index" i,
       path = text_field item "path" "",
       text = text_field item "text" ""} :: parse_steps (i + 1) rest

datatype plan_node =
    PlanLeaf of {step : proof_step, is_list : bool}
  | PlanSelect of {index : int, path : string, selector : string,
                   mode : string, body : plan_node list}
  | PlanEach of {index : int, path : string, body : plan_node list}
  | PlanCases of {index : int, path : string, cases : plan_node list list}
  | PlanChoice of {index : int, path : string, label : string,
                   alternatives : plan_node list list}
  | PlanRepeat of {index : int, path : string, body : plan_node list}
  | PlanTry of {index : int, path : string, body : plan_node list}
  | PlanUnsupported of {index : int, path : string, kind : string}

type plan_context = {front : Tactic.goal list, tail : Tactic.goal list,
                     validation : Tactic.validation}

fun parse_plan_nodes i [] = []
  | parse_plan_nodes i (item :: rest) =
      let
        val kind = text_field item "kind" ""
        val index = int_field item "index" i
        val path = text_field item "path" ""
        fun body_of name =
          case lookup name item of
              SOME (JSON.ARRAY body_items) => parse_plan_nodes (i + 1) body_items
            | _ => []
        fun bodies_of name =
          case lookup name item of
              SOME (JSON.ARRAY items) =>
                List.map
                  (fn JSON.ARRAY body_items => parse_plan_nodes (i + 1) body_items
                    | _ => [])
                  items
            | _ => []
        val step = {index = index, path = path, text = text_field item "text" ""}
        val node =
          case kind of
              "tactic" => PlanLeaf {step = step, is_list = false}
            | "list" => PlanLeaf {step = step, is_list = true}
            | "list-step" => PlanLeaf {step = step, is_list = true}
            | "select" =>
                let
                  val selector = text_field item "selector" "first"
                  val mode = text_field item "mode" "solve"
                in PlanSelect {index = index, path = path, selector = selector,
                               mode = mode, body = body_of "body"} end
            | "each" => PlanEach {index = index, path = path, body = body_of "body"}
            | "cases" => PlanCases {index = index, path = path, cases = bodies_of "cases"}
            | "choice" =>
                PlanChoice {index = index, path = path,
                            label = text_field item "label" "",
                            alternatives = bodies_of "alternatives"}
            | "repeat" => PlanRepeat {index = index, path = path, body = body_of "body"}
            | "try" => PlanTry {index = index, path = path, body = body_of "body"}
            | _ => PlanUnsupported {index = index, path = path, kind = kind}
      in node :: parse_plan_nodes (i + 1) rest end

(* --- the operations this worker has so far ----------------------------- *)

fun hello id request =
  let
    val theory = text_field request "theory" ""
    val opens = strings_field request "opens"
  in
    reply id [str "protocol" protocol,
              str "runtime" (case OS.Process.getEnv "HOLMCP_RUNTIME" of SOME t => t | NONE => ""),
              str "theory" theory,
              strings "opens" opens]
  end

fun ping id _ = reply id [str "pong" "true"]

(* The scope of the script a session belongs to: the names its own open lines
   bring in, then its own theory, opened at the worker's top level. *)
fun scope id request =
  let
    val theory = text_field request "theory" ""
    val opens = strings_field request "opens"
    val names = opens @ (if theory = "" then [] else [theory])
    val text = if null names then "" else "open " ^ String.concatWith " " names ^ ";"
    (* A worker started from the theory's checkpoint has all of them loaded;
       one started from the HOL base state (no checkpoint) has none, so each
       is loaded first. Loading what is already there does nothing. *)
    fun quoted name = "\"" ^ String.toString name ^ "\""
    val unloaded = List.filter (fn name => not (compile_text ("val _ = load " ^ quoted name ^ ";"))) names
  in
    if not (null unloaded) then
      refusal id "load_failed"
        ("could not load: " ^ String.concatWith " " unloaded ^
         " (is the theory built? run holbuild build first)")
    else if compile_text text then
      reply id [str "scope" "ok", str "opened" (String.concatWith " " names)]
    else
      refusal id "compile_failed"
        ("the scope did not compile: " ^ String.concatWith " " names)
  end

(* --- goal states ------------------------------------------------------- *)

(* A state is the statement, the goals still open, and the function that
   turns proved subgoals back into the theorem: exactly a HOL goalstate kept
   between steps instead of being run in one go. *)
type state = {statement : Term.term, goals : Tactic.goal list, validation : Tactic.validation}

val states : (string * state) list ref = ref []
val next_state = ref 0

(* Installed by mcp_worker/hammer.sml when it is loaded; its runtime loader
   installs hammer_runtime once holyHammer is needed. *)
type hammer_request = {dir : string, goal : Tactic.goal, premises : int, timeout_s : int}
type hammer_result = {tactic_text : string, lemmas : string list}
val hammer_hook : (hammer_request -> hammer_result option) option ref = ref NONE
val hammer_runtime : (hammer_request -> hammer_result option) option ref = ref NONE
val hammer_error : string ref = ref ""

fun new_state (statement, goals, validation) =
  let val id = "s" ^ Int.toString (!next_state)
  in
    next_state := !next_state + 1;
    states := (id, {statement = statement, goals = goals, validation = validation}) :: !states;
    (id, {statement = statement, goals = goals, validation = validation})
  end

fun find_state id = List.find (fn (key, _) => key = id) (!states)

fun goal_json (hyps, concl) =
  JSON.OBJECT [("hyps", JSON.ARRAY (List.map (fn t => JSON.STRING (Hol_pp.term_to_string t)) hyps)),
               ("concl", JSON.STRING (Hol_pp.term_to_string concl))]

fun goals_json goals = JSON.ARRAY (List.map goal_json goals)

fun state_fields (id, {statement, goals, ...} : state) =
  [str "state" id, str "statement" (Hol_pp.term_to_string statement), ("goals", goals_json goals)]

(* The tactic the last compiled fragment produced. The fragment is compiled at
   top level, so its names are the script's. *)
val tactic_ref : Tactic.tactic option ref = ref NONE

fun compile_tactic text =
  (tactic_ref := NONE;
   if compile_text ("HolbuildWorker.tactic_ref := SOME (" ^ text ^ ");")
   then !tactic_ref
   else NONE)

(* --- a limit on one tactic ---------------------------------------------- *)

(* A tactic that does not terminate must cost the caller one request, not the
   session: without a limit of its own it runs until the supervisor's wall
   budget kills the worker, and every state of the session is lost with it.
   So the tactic runs on a thread of its own and is interrupted at its limit;
   the worker, its loaded theories and its states stay. (The scheme is the
   one of HOL's smlTimeout and of holbuild's proof runtime.) *)
exception TacticTimeout of int

val default_tactic_ms = 30000
val longest_tactic_ms = 240000

fun tactic_limit request =
  let val asked = int_field request "timeout_ms" default_tactic_ms
  in if asked < 1 then default_tactic_ms else Int.min (asked, longest_tactic_ms) end

datatype 'a outcome = Returned of 'a | Raised of exn

fun stop_thread thread =
  let
    fun wait 0 = (Thread.kill thread handle Thread _ => ())
      | wait n = if Thread.isActive thread
                 then (OS.Process.sleep (Time.fromMilliseconds 10); wait (n - 1))
                 else ()
  in
    (Thread.interrupt thread handle Thread _ => ());
    wait 200
  end

fun within ms f =
  let
    val lock = Mutex.mutex ()
    val finished = ConditionVar.conditionVar ()
    val result = ref NONE
    fun run () =
      let val outcome = Returned (f ()) handle e => Raised e
      in
        Thread.setAttributes [Thread.InterruptState Thread.InterruptDefer];
        Mutex.lock lock; result := SOME outcome;
        ConditionVar.signal finished; Mutex.unlock lock
      end
    val deadline = Time.+ (Time.now (), Time.fromMilliseconds (IntInf.fromInt ms))
    val _ = Mutex.lock lock
    val thread = Thread.fork (run, [Thread.InterruptState Thread.InterruptAsynch,
                                    Thread.EnableBroadcastInterrupt false])
    fun await () =
      case !result of
          SOME outcome => SOME outcome
        | NONE => if ConditionVar.waitUntil (finished, lock, deadline) then await () else !result
    val outcome = await ()
    val _ = Mutex.unlock lock
  in
    case outcome of
        SOME (Returned value) => value
      | SOME (Raised e) => raise e
      | NONE => (stop_thread thread; raise TacticTimeout ms)
  end

fun timeout_refusal id ms =
  refusal id "tactic_timeout"
    ("the tactic did not finish in " ^ Int.toString ms ^
     " ms and was stopped; the session and its states are unchanged. Split it into smaller steps to find the one that does not terminate, or pass a larger timeout_ms (at most " ^
     Int.toString longest_tactic_ms ^ ").")

(* A tactic applies to one goal and a context; a state holds the whole list of
   a theorem's goals, so each is taken in turn and the subgoals joined. *)
fun split_at n xs = (List.take (xs, n), List.drop (xs, n))

fun split_by_lengths lengths xs =
  let
    fun loop [] rest = ([], rest)
      | loop (n :: ns) rest =
          let val (group, tail) = split_at n rest
              val (groups, final_tail) = loop ns tail
          in (group :: groups, final_tail) end
  in loop lengths xs end

fun apply_to_goals (tactic, goals) =
  let
    val context = Context.snapshot ()
    val parts = List.map (fn goal => tactic goal context) goals
    val subgoals = List.concat (List.map (fn (subs, _) => subs) parts)
    fun validate [] _ = []
      | validate ((subs, finished) :: rest) thms =
          let val (mine, others) = split_at (length subs) thms
          in finished mine :: validate rest others end
  in
    (subgoals, fn thms => validate parts thms)
  end

fun state_at id request =
  let
    val theorem = text_field request "theorem" ""
    val text = text_field request "statement" ""
    val statement = Parse.Term [QUOTE text]
    val (state_id, state) = new_state (statement, [([], statement)],
                             fn [th] => th
                              | _ => raise Fail "a theorem starts with one goal")
  in
    reply id (str "theorem" theorem :: state_fields (state_id, state))
  end
  handle e =>
    refusal id "parse_failed"
      ("the statement did not parse: " ^ General.exnMessage e)

fun apply id request =
  let
    val state_id = text_field request "state" ""
    val text = text_field request "tactic" ""
  in
    case find_state state_id of
        NONE => refusal id "unknown_state" ("no state " ^ state_id)
      | SOME (_, {statement, goals, validation}) =>
          case compile_tactic text of
              NONE => refusal id "compile_failed" ("the tactic did not compile: " ^ text)
            | SOME tactic =>
                (let
                   val (subgoals, validate) =
                     within (tactic_limit request) (fn () => apply_to_goals (tactic, goals))
                   val (new_id, state) =
                     new_state (statement, subgoals, fn ths => validation (validate ths))
                 in
                   reply id (str "from" state_id :: state_fields (new_id, state))
                 end
                 handle Interrupt => raise Interrupt
                      | TacticTimeout ms => timeout_refusal id ms
                      | e => refusal id "tactic_failed" (General.exnMessage e))
  end

fun prove id request =
  let
    val state_id = text_field request "state" ""
  in
    case find_state state_id of
        NONE => refusal id "unknown_state" ("no state " ^ state_id)
      | SOME (_, {statement, goals = [], validation}) =>
          (let
             val th = validation []
             val (hyps, concl) = Thm.dest_thm th
             val oracles = #1 (Tag.dest_tag (Thm.tag th))
             val same = (Term.aconv concl statement) handle _ => false
           in
             reply id [str "state" state_id,
                       flag "proved" same,
                       str "statement" (Hol_pp.term_to_string concl),
                       ("hypotheses", JSON.ARRAY (List.map (fn t => JSON.STRING (Hol_pp.term_to_string t)) hyps)),
                       ("oracles", JSON.ARRAY (List.map JSON.STRING oracles))]
           end
           handle e => refusal id "prove_failed" (General.exnMessage e))
      | SOME (_, {goals, ...}) =>
          reply id [str "state" state_id, flag "proved" false, ("goals", goals_json goals)]
  end

fun goals_of id request =
  let val state_id = text_field request "state" ""
  in
    case find_state state_id of
        NONE => refusal id "unknown_state" ("no state " ^ state_id)
      | SOME (key, state) => reply id (state_fields (key, state))
  end

(* A proof text checked from a state: it must close every goal, and the
   theorem it yields must carry no oracle tag at all. *)
fun verify id request =
  let
    val state_id = text_field request "state" ""
    val text = text_field request "tactic" ""
  in
    case find_state state_id of
        NONE => refusal id "unknown_state" ("no state " ^ state_id)
      | SOME (_, {goals, validation, ...}) =>
          case compile_tactic text of
              NONE => refusal id "compile_failed" ("the proof did not compile: " ^ text)
            | SOME tactic =>
                (let
                   val (subgoals, validate) =
                     within (tactic_limit request) (fn () => apply_to_goals (tactic, goals))
                 in
                   if not (null subgoals) then
                     refusal id "goals_open"
                       (Int.toString (length subgoals) ^ " goal(s) left open")
                   else
                     let
                       val th = validation (validate [])
                       val (hyps, concl) = Thm.dest_thm th
                       (* DISK_THM records that the ancestors were read from
                          disk, which every theorem of a session has; any other
                          tag is a place where the proof cheated. *)
                       val oracles = List.filter (fn tag => tag <> "DISK_THM")
                                                 (#1 (Tag.dest_tag (Thm.tag th)))
                     in
                       if not (null oracles) then
                         refusal id "oracle_in_proof" (String.concatWith ", " oracles)
                       else
                         reply id [str "state" state_id, flag "proved" true,
                                   str "statement" (Hol_pp.term_to_string concl),
                                   ("hypotheses", JSON.ARRAY (List.map (fn t => JSON.STRING (Hol_pp.term_to_string t)) hyps)),
                                   ("oracles", JSON.ARRAY [])]
                     end
                 end
                 handle Interrupt => raise Interrupt
                      | TacticTimeout ms => timeout_refusal id ms
                      | e => refusal id "tactic_failed" (General.exnMessage e))
  end

fun release id request =
  let val state_id = text_field request "state" ""
      val had = List.exists (fn (key, _) => key = state_id) (!states)
  in
    states := List.filter (fn (key, _) => key <> state_id) (!states);
    reply id [str "state" state_id, flag "released" had]
  end

(* --- retrieval --------------------------------------------------------- *)

(* What the worker's own database knows; see retrieval.sml. *)
fun retrieve id fields =
  reply id (fields ())
  handle HolbuildRetrieval.Refuse (kind, message) => refusal id kind message
       | e => refusal id "worker_error" (General.exnMessage e)

fun search id request =
  let
    val theory = optional_field request "theory"
    val limit = int_field request "limit" HolbuildRetrieval.default_limit
  in
    case (optional_field request "name", optional_field request "type",
          optional_field request "pattern") of
        (SOME name, NONE, NONE) =>
          retrieve id (fn () => HolbuildRetrieval.by_name {name = name, theory = theory, limit = limit})
      | (NONE, SOME ty, NONE) =>
          retrieve id (fn () => HolbuildRetrieval.by_type {ty = ty, theory = theory, limit = limit})
      | (NONE, NONE, SOME pattern) =>
          retrieve id (fn () => HolbuildRetrieval.by_pattern {pattern = pattern, theory = theory, limit = limit})
      | _ => refusal id "bad_request" "search takes exactly one of name, type and pattern"
  end

fun definition id request =
  case optional_field request "constant" of
      SOME constant => retrieve id (fn () => HolbuildRetrieval.definition {constant = constant})
    | NONE => refusal id "bad_request" "definition needs a constant"

fun related id request =
  case optional_field request "constant" of
      SOME constant =>
        retrieve id (fn () => HolbuildRetrieval.related
                                {constant = constant,
                                 limit = int_field request "limit" HolbuildRetrieval.default_limit})
    | NONE => refusal id "bad_request" "related needs a constant"

fun applicable id request =
  let val state_id = text_field request "state" ""
  in
    case find_state state_id of
        NONE => refusal id "unknown_state" ("no state " ^ state_id)
      | SOME (_, {goals, ...}) =>
          retrieve id (fn () => HolbuildRetrieval.applicable
                                  {goals = goals,
                                   limit = int_field request "limit" HolbuildRetrieval.default_limit})
  end

(* --- proof runtime, loaded once for run_proof --------------------------- *)

(* NONE: not tried yet; SOME "": loaded; SOME message: the load failed.
   The proof runtime loads once, on the first run_proof, and the proof context
   is installed, so the worker holds what a build child holds; the steps are
   then applied one by one through the worker's own goal states so each one
   can be kept as a state id. *)
val proof_runtime_state : string option ref = ref NONE

fun ml_string s =
  "\"" ^ String.translate (fn #"\\" => "\\\\" | #"\"" => "\\\"" | c => String.str c) s ^ "\""

fun load_proof_runtime () =
  case !proof_runtime_state of
      SOME "" => true
    | SOME _ => false
    | NONE =>
        let
          val sml_dir = case OS.Process.getEnv "HOLMCP_SML_DIR" of
                            SOME p => p
                          | NONE => "sml"
          val files = ["diagnostic_limits.sml", "sha256.sml", "proof_ir_types.sml",
                       "checkpoint_save_runtime.sml", "probe_points_runtime.sml",
                       "tactic_compat_runtime.sml", "proof_runtime.sml"]
          fun load_one rel =
            let val path = sml_dir ^ "/" ^ rel
                val via_runtime = "val _ = HolbuildRuntime.use " ^ ml_string path ^ ";"
                val via_use = "val _ = use " ^ ml_string path ^ ";"
            in
              if compile_text via_runtime then true else compile_text via_use
            end
          fun first_failure [] = NONE
            | first_failure (rel :: rest) =
                if load_one rel then first_failure rest else SOME rel
          val _ = ignore (compile_text "open HolKernel Parse boolLib bossLib;")
          val failed = first_failure files
          val context_ok =
            failed = NONE andalso
            compile_text
              "val _ = HolbuildProofRuntime.proof_context_ref := SOME (Context.snapshot ());"
          val list_ok =
            context_ok andalso
            compile_text
              "val _ = HolbuildWorker.run_list_ref := SOME (fn (lt, goals) => HolbuildTacticCompat.run_list_tactic (Context.snapshot ()) lt goals);"
          val message =
            case failed of
                SOME rel => "could not load proof runtime file: " ^ rel
              | NONE => if context_ok then
                          if list_ok then "" else "could not install the list tactic runner"
                        else "could not install the proof context"
          val _ = proof_runtime_state := SOME message
        in
          message = ""
        end
        handle Interrupt => raise Interrupt
             | e => (proof_runtime_state := SOME ("proof runtime load failed: " ^ General.exnMessage e);
                     false)

(* --- run_proof ---------------------------------------------------------- *)

(* A step's tactic is compiled to a thunk so that its construction, which can
   raise or hang (an unknown rule, a rewrite with work to do), is inside the
   step's time limit, as it is in a build. *)
val tactic_thunk_ref : (unit -> Tactic.tactic) option ref = ref NONE

fun compile_tactic_thunk text =
  (tactic_thunk_ref := NONE;
   if compile_text ("HolbuildWorker.tactic_thunk_ref := SOME (fn () => (" ^ text ^ "));")
   then !tactic_thunk_ref
   else NONE)

val list_tactic_thunk_ref : (unit -> Tactical.list_tactic) option ref = ref NONE

fun compile_list_tactic_thunk text =
  (list_tactic_thunk_ref := NONE;
   if compile_text ("HolbuildWorker.list_tactic_thunk_ref := SOME (fn () => (" ^ text ^ "));")
   then !list_tactic_thunk_ref
   else NONE)

val run_list_ref :
    (Tactical.list_tactic * Tactic.goal list ->
     Tactic.goal list * Tactical.list_validation) option ref = ref NONE

(* Whether a step's program is just one `cheat`, possibly parenthesised and
   surrounded by comments: the hole recogniser of probe_points_runtime. *)
fun is_cheat_text text =
  let
    val n = size text
    val sub = String.sub
    fun is_space c = Char.isSpace c
    fun skip_comment i depth =
      if i >= n then n
      else if i + 1 < n andalso sub (text, i) = #"(" andalso sub (text, i + 1) = #"*" then
        skip_comment (i + 2) (depth + 1)
      else if i + 1 < n andalso sub (text, i) = #"*" andalso sub (text, i + 1) = #")" then
        if depth <= 1 then i + 2 else skip_comment (i + 2) (depth - 1)
      else skip_comment (i + 1) depth
    fun skip i =
      if i >= n then i
      else if i + 1 < n andalso sub (text, i) = #"(" andalso sub (text, i + 1) = #"*" then
        skip (skip_comment (i + 2) 1)
      else if is_space (sub (text, i)) orelse sub (text, i) = #"(" orelse sub (text, i) = #")" then
        skip (i + 1)
      else i
    val word = "cheat"
    val m = size word
    val i = skip 0
    val same_word =
      i + m <= n andalso String.substring (text, i, m) = word andalso
      (i + m = n orelse
       let val c = sub (text, i + m) in
         not (Char.isAlphaNum c) andalso c <> #"_" andalso c <> #"'"
       end)
  in
    same_word andalso skip (i + m) >= n
  end

type proof_step_report = {index : int, ms : int, goals_after : int}

type proof_failure = {index : int, path : string, error : string, goals : Tactic.goal list}

fun report_json {index, ms, goals_after} =
  JSON.OBJECT [num "index" index, num "ms" ms, num "goals_after" goals_after]

fun failure_json {index, path, error, goals} =
  JSON.OBJECT [num "index" index, str "path" path, str "error" error,
               ("goals", goals_json goals)]

fun cheat_json (path, goals) =
  JSON.OBJECT [str "path" path, ("goals", goals_json goals)]

fun run_proof_plan id request plan_items =
  if not (load_proof_runtime ()) then
    refusal id "proof_runtime_load_failed"
      (case !proof_runtime_state of
           SOME m => m
         | NONE => "the proof runtime did not load")
  else
    let
      val statement_text = text_field request "statement" ""
      val limit = tactic_limit request
      val (statement_opt, parse_error) =
        ((SOME (Parse.Term [QUOTE statement_text]), "")
         handle e => (NONE, General.exnMessage e))
      val nodes = parse_plan_nodes 0 plan_items
      val reports : proof_step_report list ref = ref []
      val state_ids : string list ref = ref []
      val cheats : (string * Tactic.goal list) list ref = ref []
      val last_leaf : proof_step option ref = ref NONE
      (* Called only after statement_opt is SOME; a parse failure returns
         before any node runs. *)
      fun proof_statement () =
        case statement_opt of
            SOME statement => statement
          | NONE => raise Fail "the statement did not parse"
      exception PlanFailed of proof_failure
      exception PlanStopped
      fun finish status failure =
        reply id [str "status" status,
                  ("per_step", JSON.ARRAY (List.map report_json (!reports))),
                  ("failed", case failure of
                                 NONE => JSON.NULL
                               | SOME f => failure_json f),
                  ("cheats", JSON.ARRAY (List.map cheat_json (!cheats))),
                  ("state_ids", JSON.ARRAY (List.map JSON.STRING (!state_ids)))]
      (* The base validation of a context that starts from one goal. Every
         step composed onto it consumes however many subgoal theorems the
         step leaves (0, 1 or many) and produces the one theorem for that
         goal, so this base is reached with exactly one theorem. *)
      fun goal_validation [th] = th
        | goal_validation thms =
            raise Fail ("a one-goal plan step produced " ^
                        Int.toString (List.length thms) ^ " theorems")
      fun exec_leaf is_list focused ({front, tail, validation} : plan_context) (st : proof_step) =
        let
          val full = front @ tail
          val {index, path, text} = st
          (* Inside a select block the step applies only to the focused
             goals (front); at top level it applies to all goals. Reports
             and states record exactly the goals the step was applied to,
             matching a build's failing-step report. *)
          val goals_to_apply = if focused then front else full
          val (state_id, _) = new_state (proof_statement (), goals_to_apply, validation)
          val _ = state_ids := (!state_ids) @ [state_id]
          val _ = last_leaf := SOME st
          val kind_name = if is_list then "list tactic" else "tactic"
        in
          if is_cheat_text text then
            (reports := (!reports) @ [{index = index, ms = 0, goals_after = List.length full}];
             cheats := (!cheats) @ [(path, goals_to_apply)];
             raise PlanStopped)
          else
            let
              val compiled =
                if is_list then
                  (case compile_list_tactic_thunk text of
                       NONE => NONE
                     | SOME make =>
                         (case !run_list_ref of
                              NONE => NONE
                            | SOME run =>
                                SOME (fn () =>
                                  let
                                    val lt = make ()
                                    val (subs, validate) = run (lt, goals_to_apply)
                                  in
                                    if null goals_to_apply then (ignore (validate []); (subs, validate))
                                    else (subs, validate)
                                  end)))
                else
                  (case compile_tactic_thunk text of
                       NONE => NONE
                     | SOME make =>
                         SOME (fn () => apply_to_goals ((make ()), goals_to_apply)))
            in
              case compiled of
                  NONE =>
                    let val error = "the " ^ kind_name ^ " did not compile: " ^ text
                        val _ = reports := (!reports) @ [{index = index, ms = 0, goals_after = List.length full}]
                    in raise PlanFailed {index = index, path = path, error = error, goals = goals_to_apply} end
                | SOME make_outcome =>
                    let
                      val failure_ref : string option ref = ref NONE
                      val t0 = Time.now ()
                      val outcome =
                        (SOME (within limit (fn () => make_outcome ())))
                        handle Interrupt => raise Interrupt
                             | TacticTimeout ms =>
                                 (failure_ref := SOME ("timeout: the step did not finish in " ^
                                                       Int.toString ms ^ " ms"); NONE)
                             | e =>
                                 (failure_ref := SOME
                                    (let val m = General.exnMessage e
                                     in if m = "" then General.exnName e else m ^ " [" ^ text ^ "]" end);
                                  NONE)
                      val t1 = Time.now ()
                      val ms = Real.round (Time.toReal (Time.- (t1, t0)) * 1000.0)
                    in
                      case outcome of
                          NONE =>
                            let val error = case !failure_ref of
                                                SOME m => m
                                              | NONE => "the step failed: " ^ text
                                val _ = reports := (!reports) @ [{index = index, ms = ms, goals_after = List.length full}]
                            in raise PlanFailed {index = index, path = path, error = error, goals = goals_to_apply} end
                        | SOME (subgoals, validate_front) =>
                            let
                              val tail' = if focused then tail else []
                              val next_validation = fn thms =>
                                let val (fthms, tthms) = split_at (List.length subgoals) thms
                                in validation (validate_front fthms @ tthms) end
                              val report = {index = index, ms = ms,
                                            goals_after = List.length subgoals + List.length tail'}
                              val _ = reports := (!reports) @ [report]
                            in {front = subgoals, tail = tail', validation = next_validation} : plan_context end
                    end
            end
        end
      and exec_nodes focused ctx [] = ctx
        | exec_nodes focused ctx (node :: rest) =
            (case node of
                 PlanLeaf {step, is_list} =>
                   exec_nodes focused (exec_leaf is_list focused ctx step) rest
               | PlanUnsupported {index, path, kind} =>
                   raise PlanFailed {index = index, path = path,
                                     error = "unsupported plan node: " ^ kind,
                                     goals = (#front ctx) @ (#tail ctx)}
               | PlanSelect {index, path, selector, mode, body} =>
                   exec_nodes focused (exec_select index path selector mode body ctx) rest
               | PlanEach {index, path, body} =>
                   exec_nodes focused (exec_each focused ctx index path body) rest
               | PlanCases {index, path, cases} =>
                   exec_nodes focused (exec_cases focused ctx index path cases) rest
               | PlanChoice {index, path, label, alternatives} =>
                   exec_nodes focused (exec_choice focused ctx index path label alternatives) rest
               | PlanRepeat {index, path, body} =>
                   exec_nodes focused (exec_repeat focused ctx index path body) rest
               | PlanTry {index, path, body} =>
                   exec_nodes focused (exec_try focused ctx index path body) rest)
      and exec_select index path selector mode body (ctx : plan_context) =
        if selector <> "first" then
          raise PlanFailed {index = index, path = path,
                            error = "unsupported select selector: " ^ selector,
                            goals = (#front ctx) @ (#tail ctx)}
        else if mode <> "solve" andalso mode <> "keep" then
          raise PlanFailed {index = index, path = path,
                            error = "unsupported select mode: " ^ mode,
                            goals = (#front ctx) @ (#tail ctx)}
        else
          let
            val (selected, rest_front) =
              case #front ctx of
                  [] => ([], [])
                | g :: gs => ([g], gs)
            val inner : plan_context =
              {front = selected, tail = rest_front @ (#tail ctx), validation = #validation ctx}
            val inner1 = if null selected then inner else exec_nodes true inner body
          in
            case mode of
                "solve" =>
                  if null (#front inner1) then
                    {front = rest_front, tail = #tail ctx, validation = #validation inner1} : plan_context
                  else
                    raise PlanFailed {index = index, path = path,
                                      error = "selected goals were not solved: " ^ path,
                                      goals = #front inner1}
              | _ =>
                  {front = (#front inner1) @ rest_front, tail = #tail ctx,
                   validation = #validation inner1} : plan_context
          end
      and run_body_on goal body =
        let
          val inner : plan_context =
            {front = [goal], tail = [], validation = goal_validation}
          val out = exec_nodes true inner body
        in {front = #front out, validate = #validation out} end
      and combine_per_goal focused ctx results =
        let
          val outer_tail = if focused then #tail ctx else []
          val validation = #validation ctx
          val fronts = List.map (fn r => #front r) results
          val validates = List.map (fn r => #validate r) results
          fun next_validation thms =
            let
              val (groups, tail_thms) = split_by_lengths (List.map List.length fronts) thms
              val parent_thms =
                ListPair.map (fn (validate, group) => validate group) (validates, groups)
            in validation (parent_thms @ tail_thms) end
        in {front = List.concat fronts, tail = outer_tail, validation = next_validation} end
      and current_goals focused (ctx : plan_context) =
        if focused then #front ctx else (#front ctx) @ (#tail ctx)
      and exec_each focused ctx index path body =
        let val goals = current_goals focused ctx in
          if null goals then ctx
          else combine_per_goal focused ctx
                 (List.map (fn g => run_body_on g body) goals)
        end
      and exec_cases focused ctx index path cases =
        let val goals = current_goals focused ctx in
          if null goals then ctx
          else if List.length cases <> List.length goals then
            raise PlanFailed {index = index, path = path,
                              error = "case count mismatch: " ^ Int.toString (List.length cases) ^
                                      " cases for " ^ Int.toString (List.length goals) ^ " focused goals",
                              goals = goals}
          else
            combine_per_goal focused ctx
              (ListPair.map (fn (body, g) => run_body_on g body) (cases, goals))
        end
      and exec_choice focused ctx index path label alternatives =
        if null alternatives then
          raise PlanFailed {index = index, path = path,
                            error = "choice has no alternatives: " ^ label,
                            goals = current_goals focused ctx}
        else
          let
            fun attempt [] last =
                  (case last of
                       SOME f => raise PlanFailed f
                     | NONE => raise PlanFailed {index = index, path = path,
                                                 error = "choice has no alternatives: " ^ label,
                                                 goals = current_goals focused ctx})
              | attempt (body :: rest) _ =
                  let
                    val saved_reports = !reports
                    val saved_states = !state_ids
                    val saved_cheats = !cheats
                    val saved_leaf = !last_leaf
                    val result_ref : plan_context option ref = ref NONE
                    val failure =
                      (result_ref := SOME (exec_nodes focused ctx body); NONE)
                      handle PlanStopped => raise PlanStopped
                           | PlanFailed f => SOME f
                  in
                    case failure of
                        NONE => valOf (!result_ref)
                      | SOME f =>
                          (reports := saved_reports; state_ids := saved_states;
                           cheats := saved_cheats; last_leaf := saved_leaf;
                           if String.isPrefix "timeout:" (#error f) then raise PlanFailed f
                           else attempt rest (SOME f))
                  end
          in attempt alternatives NONE end
      and exec_try focused ctx index path body =
        let
          val saved_reports = !reports
          val saved_states = !state_ids
          val saved_cheats = !cheats
          val saved_leaf = !last_leaf
          val result_ref : plan_context option ref = ref NONE
          val failure =
            (result_ref := SOME (exec_nodes focused ctx body); NONE)
            handle PlanStopped => raise PlanStopped
                 | PlanFailed f => SOME f
        in
          case failure of
              NONE => valOf (!result_ref)
            | SOME f =>
                (reports := saved_reports; state_ids := saved_states;
                 cheats := saved_cheats; last_leaf := saved_leaf;
                 if String.isPrefix "timeout:" (#error f) then raise PlanFailed f
                 else ctx)
        end
      and exec_repeat focused ctx index path body =
        let
          (* Match proof_runtime's structural repeat: keep running the body
             while it succeeds, even when the goal count is unchanged (a
             repeat can make progress inside a goal), and stop after the
             first failed iteration, restoring the state before it. *)
          val max_iterations =
            case OS.Process.getEnv "HOLBUILD_PROOF_IR_REPEAT_LIMIT" of
                NONE => 10000
              | SOME value =>
                  (case (if size value > 0 andalso List.all Char.isDigit (String.explode value)
                         then Int.fromString value else NONE) of
                       SOME n => if n > 0 then n
                                 else raise Fail
                                   "HOLBUILD_PROOF_IR_REPEAT_LIMIT must be a positive integer"
                     | NONE => raise Fail
                         "HOLBUILD_PROOF_IR_REPEAT_LIMIT must be a positive integer")
          fun loop iter cur =
            if iter >= max_iterations then
              raise PlanFailed {index = index, path = path,
                                error = "proof-ir repeat exceeded " ^
                                        Int.toString max_iterations ^
                                        " successful iterations; possible nonterminating rpt",
                                goals = current_goals focused cur}
            else
              let
                val saved_reports = !reports
                val saved_states = !state_ids
                val saved_cheats = !cheats
                val saved_leaf = !last_leaf
                val result_ref : plan_context option ref = ref NONE
                val failure =
                  (result_ref := SOME (exec_nodes focused cur body); NONE)
                  handle PlanStopped => raise PlanStopped
                       | PlanFailed f => SOME f
              in
                case failure of
                    SOME f =>
                      (reports := saved_reports; state_ids := saved_states;
                       cheats := saved_cheats; last_leaf := saved_leaf;
                       if String.isPrefix "timeout:" (#error f) then raise PlanFailed f
                       else cur)
                  | NONE => loop (iter + 1) (valOf (!result_ref))
              end
        in loop 0 ctx end
    in
      case statement_opt of
          NONE => refusal id "parse_failed"
                    ("the statement did not parse: " ^ parse_error)
        | SOME statement =>
            let
              val initial : plan_context =
                {front = [([], statement)], tail = [], validation = goal_validation}
            in
              ((let val final = exec_nodes false initial nodes in
                  (* A closed plan is proved only after applying the full
                     validation chain, which runs HOL's kernel over the
                     whole proof; its failure is a failed proof, not a
                     proved one. *)
                  if null ((#front final) @ (#tail final)) then
                    ((let val _ = (#validation final) [] in finish "proved" NONE end)
                     handle e =>
                       let
                         val (index, path) =
                           case !last_leaf of
                               SOME st => (#index st, #path st)
                             | NONE => (~1, "")
                         val msg = let val m = General.exnMessage e
                                   in if m = "" then General.exnName e else m end
                         val failure =
                           {index = index, path = path,
                            error = "kernel check failed: " ^ msg, goals = []}
                       in finish "failed" (SOME failure) end)
                  else
                    let
                      val full = (#front final) @ (#tail final)
                      val (index, path) =
                        case !last_leaf of
                            SOME st => (#index st, #path st)
                          | NONE => (~1, "")
                      val failure =
                        {index = index, path = path,
                         error = "the proof did not close: " ^ Int.toString (List.length full) ^ " goal(s) left open",
                         goals = full}
                    in finish "failed" (SOME failure) end
                end)
               handle PlanFailed f => finish "failed" (SOME f)
                    | PlanStopped => finish "has_cheat" NONE)
            end
    end

fun run_proof id request =
  case lookup "plan" request of
      SOME (JSON.ARRAY plan_items) => run_proof_plan id request plan_items
    | SOME _ => refusal id "bad_request" "plan must be a list"
    | NONE =>
  case step_items_field request of
      NONE => refusal id "bad_request" "run_proof needs a steps list"
    | SOME items =>
        if not (load_proof_runtime ()) then
          refusal id "proof_runtime_load_failed"
            (case !proof_runtime_state of
                 SOME m => m
               | NONE => "the proof runtime did not load")
        else
          let
            val statement_text = text_field request "statement" ""
            val steps = parse_steps 0 items
            val limit = tactic_limit request
            val (statement_opt, parse_error) =
              ((SOME (Parse.Term [QUOTE statement_text]), "")
               handle e => (NONE, General.exnMessage e))
            fun finish status reports failure cheats state_ids =
              reply id [str "status" status,
                        ("per_step", JSON.ARRAY (List.map report_json reports)),
                        ("failed", case failure of
                                        NONE => JSON.NULL
                                      | SOME f => failure_json f),
                        ("cheats", JSON.ARRAY (List.map cheat_json cheats)),
                        ("state_ids", JSON.ARRAY (List.map JSON.STRING state_ids))]
            fun last_step_message steps goals =
              let val n = List.length goals
                  val (index, path) =
                    case rev steps of
                        (st : proof_step) :: _ => (#index st, #path st)
                      | [] => (~1, "")
              in {index = index, path = path,
                  error = "the proof did not close: " ^ Int.toString n ^ " goal(s) left open",
                  goals = goals} end
            fun failed_at (st : proof_step) ms goals error =
              let val report = {index = #index st, ms = ms, goals_after = List.length goals}
                  val failure = {index = #index st, path = #path st, error = error, goals = goals}
              in (report, failure) end
            fun loop statement reports goals validation todo state_ids cheats =
              case todo of
                  [] =>
                    if null goals then
                      ((let val _ = validation [] in finish "proved" reports NONE cheats state_ids end)
                       handle e =>
                         let
                           val msg = let val m = General.exnMessage e
                                     in if m = "" then General.exnName e else m end
                           val (index, path) =
                             case rev steps of
                                 (st : proof_step) :: _ => (#index st, #path st)
                               | [] => (~1, "")
                           val failure =
                             {index = index, path = path,
                              error = "kernel check failed: " ^ msg, goals = []}
                         in finish "failed" reports (SOME failure) cheats state_ids end)
                    else
                      finish "failed" reports (SOME (last_step_message steps goals)) cheats state_ids
                | (st : proof_step) :: rest =>
                    let
                      val (state_id, _) = new_state (statement, goals, validation)
                      val state_ids' = state_ids @ [state_id]
                      val {index, path, text} = st
                    in
                      if is_cheat_text text then
                        finish "has_cheat"
                          (reports @ [{index = index, ms = 0, goals_after = 0}])
                          NONE (cheats @ [(path, goals)]) state_ids'
                      else
                        case compile_tactic_thunk text of
                            NONE =>
                              let val error = "the tactic did not compile: " ^ text
                                  val (report, failure) = failed_at st 0 goals error
                              in finish "failed" (reports @ [report]) (SOME failure) cheats state_ids' end
                          | SOME make =>
                              let
                                val failure_ref : string option ref = ref NONE
                                val t0 = Time.now ()
                                val outcome =
                                  (SOME (within limit (fn () =>
                                           let val tactic = make ()
                                           in apply_to_goals (tactic, goals) end)))
                                  handle Interrupt => raise Interrupt
                                       | TacticTimeout ms =>
                                           (failure_ref := SOME ("timeout: the step did not finish in " ^
                                                                 Int.toString ms ^ " ms"); NONE)
                                       | e =>
                                           (failure_ref := SOME
                                              (let val m = General.exnMessage e
                                               in if m = "" then General.exnName e else m ^ " [" ^ text ^ "]" end);
                                            NONE)
                                val t1 = Time.now ()
                                val ms = Real.round (Time.toReal (Time.- (t1, t0)) * 1000.0)
                              in
                                case outcome of
                                    NONE =>
                                      let val error = case !failure_ref of
                                                          SOME m => m
                                                        | NONE => "the step failed: " ^ text
                                          val (report, failure) = failed_at st ms goals error
                                      in finish "failed" (reports @ [report]) (SOME failure) cheats state_ids' end
                                  | SOME (subgoals, validate) =>
                                      let val next_validation = fn ths => validation (validate ths)
                                          val report = {index = index, ms = ms, goals_after = List.length subgoals}
                                      in loop statement (reports @ [report]) subgoals next_validation rest state_ids' cheats end
                              end
                    end
          in
            case statement_opt of
                NONE => refusal id "parse_failed"
                          ("the statement did not parse: " ^ parse_error)
              | SOME statement =>
                  loop statement [] [([], statement)]
                       (fn [th] => th | _ => raise Fail "a theorem starts with one goal")
                       steps [] []
          end

(* --- try_tactics -------------------------------------------------------- *)

(* Each tactic is tried from a copy of the same parent state's goals, under
   its own limit; the parent state stays untouched and usable. *)
type tactic_try = {tactic : string, result : string, goals : Tactic.goal list,
                   error : string, ms : int}

fun tactic_try_json {tactic, result, goals, error, ms} =
  JSON.OBJECT [str "tactic" tactic, str "result" result,
               ("goals", goals_json goals), str "error" error, num "ms" ms]

fun try_tactics id request =
  let
    val state_id = text_field request "state" ""
    val tactics = strings_field request "tactics"
    val limit = tactic_limit request
    val _ = ignore (load_proof_runtime ())
  in
    case find_state state_id of
        NONE => refusal id "unknown_state" ("no state " ^ state_id)
      | SOME (_, {goals, ...}) =>
          let
            fun run_one text =
              let
                val t0 = Time.now ()
                val error_ref : (string * string) option ref = ref NONE
                val outcome =
                  case compile_tactic_thunk text of
                      NONE =>
                        (error_ref := SOME ("failed", "the tactic did not compile: " ^ text);
                         NONE)
                    | SOME make =>
                        ((SOME (within limit (fn () =>
                                   let val tactic = make ()
                                   in apply_to_goals (tactic, goals) end)))
                         handle Interrupt => raise Interrupt
                              | TacticTimeout ms =>
                                  (error_ref := SOME ("timeout",
                                                      "timeout: the tactic did not finish in " ^
                                                      Int.toString ms ^ " ms");
                                   NONE)
                              | e =>
                                  (error_ref := SOME
                                     ("failed",
                                      let val m = General.exnMessage e
                                      in if m = "" then General.exnName e
                                         else m ^ " [" ^ text ^ "]" end);
                                   NONE))
                val t1 = Time.now ()
                val ms = Real.round (Time.toReal (Time.- (t1, t0)) * 1000.0)
              in
                case outcome of
                    SOME (subgoals, _) =>
                      if null subgoals then
                        {tactic = text, result = "closed", goals = [], error = "", ms = ms}
                      else
                        {tactic = text, result = "progress", goals = subgoals, error = "", ms = ms}
                  | NONE =>
                      {tactic = text,
                       result = (case !error_ref of SOME (kind, _) => kind | NONE => "failed"),
                       goals = goals,
                       error = (case !error_ref of
                                    SOME (_, m) => m
                                  | NONE => "the tactic failed: " ^ text),
                       ms = ms}
              end
            val results = List.map run_one tactics
          in
            reply id [("results", JSON.ARRAY (List.map tactic_try_json results))]
          end
  end

(* --- faster -------------------------------------------------------------- *)

(* Try candidate tactics from a state and keep one whose result leaves exactly
   the same goals as the original tactic, with a median over RUNS attempts at
   most half the original's time. *)
fun same_goal ((h1, c1) : Tactic.goal, (h2, c2) : Tactic.goal) =
  List.length h1 = List.length h2 andalso
  ListPair.all (fn (a, b) => Term.aconv a b) (h1, h2) andalso
  Term.aconv c1 c2
  handle _ => false

fun same_goal_list (gs1 : Tactic.goal list, gs2 : Tactic.goal list) =
  List.length gs1 = List.length gs2 andalso
  ListPair.all same_goal (gs1, gs2)
  handle _ => false

fun median_int xs =
  let
    fun sort [] = []
      | sort (x :: rest) =
          let val (hi, lo) = List.partition (fn y => y >= x) rest
          in sort hi @ [x] @ sort lo end
    val sorted = sort xs
  in List.nth (sorted, List.length sorted div 2) end

fun measure_tactic make goals limit runs deadline =
  let
    fun limit_now () =
      case deadline of
          NONE => limit
        | SOME d =>
            let val left = Real.round (Time.toReal (Time.- (d, Time.now ())) * 1000.0)
            in if left <= 0 then 0 else Int.min (limit, left) end
    fun once () =
      let
        val lim = limit_now ()
        val t0 = Time.now ()
      in
        if lim <= 0 then (NONE, 0)
        else
          let
            val outcome =
              ((SOME (within lim (fn () =>
                  let val (subgoals, _) = apply_to_goals (make (), goals)
                  in subgoals end)))
               handle Interrupt => raise Interrupt
                    | TacticTimeout _ => NONE
                    | _ => NONE)
            val ms = Real.round (Time.toReal (Time.- (Time.now (), t0)) * 1000.0)
          in (outcome, ms) end
      end
    fun loop i acc = if i >= runs then rev acc else loop (i + 1) (once () :: acc)
  in loop 0 [] end

fun faster id request =
  let
    val state_id = text_field request "state" ""
    val original = text_field request "original" ""
    val candidates = strings_field request "candidates"
    val runs = Int.max (1, Int.min (5, int_field request "runs" 3))
    val limit = tactic_limit request
    val budget = int_field request "budget_ms" 0
    val deadline = if budget > 0
                   then SOME (Time.+ (Time.now (), Time.fromMilliseconds (IntInf.fromInt budget)))
                   else NONE
  in
    case find_state state_id of
        NONE => refusal id "unknown_state" ("no state " ^ state_id)
      | SOME (_, {goals, ...}) =>
          if null goals then reply id [("found", JSON.NULL)]
          else if original = "" then refusal id "bad_request" "faster needs an original tactic"
          else
            case compile_tactic_thunk original of
                NONE => refusal id "compile_failed" ("the original tactic did not compile")
              | SOME make_orig =>
                  let
                    val original_runs = measure_tactic make_orig goals limit runs deadline
                    val all_some = List.all (fn (outcome, _) => isSome outcome) original_runs
                    val goal_sets = List.mapPartial (fn (outcome, _) => outcome) original_runs
                    val same_original =
                      case goal_sets of
                          [] => false
                        | gs :: rest => List.all (fn other => same_goal_list (gs, other)) rest
                    val ms_before = median_int (List.map (fn (_, ms) => ms) original_runs)
                  in
                    if not (all_some andalso same_original) then
                      reply id [("found", JSON.NULL)]
                    else
                      let
                        val expected = hd goal_sets
                        fun try [] = NONE
                          | try (candidate :: rest) =
                              case compile_tactic_thunk candidate of
                                  NONE => try rest
                                | SOME make =>
                                    let
                                      val candidate_runs = measure_tactic make goals limit runs deadline
                                      val ok =
                                        List.all (fn (outcome, _) =>
                                          case outcome of
                                              SOME gs => same_goal_list (gs, expected)
                                            | NONE => false) candidate_runs
                                      val ms_after = median_int (List.map (fn (_, ms) => ms) candidate_runs)
                                    in
                                      if ok andalso 2 * ms_after <= ms_before
                                      then SOME (candidate, ms_before, ms_after)
                                      else try rest
                                    end
                      in
                        case try candidates of
                            NONE => reply id [("found", JSON.NULL)]
                          | SOME (replacement, before_ms, after_ms) =>
                              reply id [("found", JSON.OBJECT
                                [str "replacement" replacement,
                                 num "ms_before" before_ms,
                                 num "ms_after" after_ms])]
                      end
                  end
  end

(* --- search_gap --------------------------------------------------------- *)

(* Try the configured stages from a state until one closes its goals: stage 1
   the configured closers, stage 2 the project's closers, stage 3 one metis_tac
   over the top applicable theorems. Each attempt has its own limit (inside
   attempt_ms and the gap's remaining gap_ms), and a closing tactic is
   re-applied once and checked through the kernel before it is reported. *)
type gap_stage = {stage : int, tactics : string list, applicable_top : int,
                  holyhammer : bool, provers : string list}

fun parse_gap_stage i item =
  {stage = int_field item "stage" (i + 1),
   tactics = strings_field item "tactics",
   applicable_top = int_field item "applicable_top" 0,
   holyhammer = bool_field item "holyhammer" false,
   provers = strings_field item "provers"}

fun gap_stages request =
  case lookup "stages" request of
      SOME (JSON.ARRAY items) =>
        let
          fun loop i [] = []
            | loop i (item :: rest) = parse_gap_stage i item :: loop (i + 1) rest
        in loop 0 items end
    | _ => []

fun search_gap id request =
  let
    val state_id = text_field request "state" ""
    val asked_attempt = int_field request "attempt_ms" 5000
    val asked_gap = int_field request "gap_ms" 30000
    val attempt_cap = if asked_attempt < 1 then 5000 else asked_attempt
    val gap_cap = if asked_gap < 1 then 30000 else asked_gap
    val stages = gap_stages request
  in
    case find_state state_id of
        NONE => refusal id "unknown_state" ("no state " ^ state_id)
      | SOME (_, {statement, goals, validation}) =>
          if null goals then
            reply id [("found", JSON.NULL), num "tried" 0, num "timed_out" 0]
          else
            let
              val deadline =
                Time.+ (Time.now (), Time.fromMilliseconds (IntInf.fromInt gap_cap))
              fun remaining () =
                let val now = Time.now () in
                  if Time.>= (now, deadline) then 0
                  else Real.round (Time.toReal (Time.- (deadline, now)) * 1000.0)
                end
              val tried = ref 0
              val timed_out = ref 0
              val longest_ms = ref 0
              val found : {tactic : string, stage : int, ms : int} option ref = ref NONE
              val note_ref : string option ref = ref NONE

              fun verify_closed tactic =
                let val rem = remaining () in
                  if rem <= 0 then false
                  else
                    case compile_tactic_thunk tactic of
                        NONE => false
                      | SOME make =>
                          let
                            val limit = Int.min (attempt_cap, rem)
                            val verified =
                              within limit (fn () =>
                                let
                                  val (subgoals, validate) = apply_to_goals (make (), goals)
                                in
                                  if null subgoals then
                                    let
                                      val th = validation (validate [])
                                      val concl = Thm.concl th
                                      val oracles =
                                        List.filter (fn tag => tag <> "DISK_THM")
                                                    (#1 (Tag.dest_tag (Thm.tag th)))
                                    in
                                      Term.aconv concl statement andalso null oracles
                                    end
                                  else false
                                end)
                          in
                            verified
                            handle Interrupt => raise Interrupt
                                 | TacticTimeout _ => (timed_out := !timed_out + 1; false)
                                 | _ => false
                          end
                end

              fun try_tactic stage tactic =
                let val rem = remaining () in
                  if rem <= 0 orelse isSome (!found) then ()
                  else
                    let
                      val _ = tried := !tried + 1
                      val limit = Int.min (attempt_cap, rem)
                      val t0 = Time.now ()
                      val outcome =
                        case compile_tactic_thunk tactic of
                            NONE => "failed"
                          | SOME make =>
                              ((case within limit (fn () =>
                                  let
                                    val (subgoals, _) = apply_to_goals (make (), goals)
                                  in
                                    if null subgoals then "closed" else "progress"
                                  end) of
                                    result => result)
                               handle Interrupt => raise Interrupt
                                    | TacticTimeout _ => "timeout"
                                    | _ => "failed")
                      val t1 = Time.now ()
                      val ms = Real.round (Time.toReal (Time.- (t1, t0)) * 1000.0)
                      val _ = if ms > !longest_ms then longest_ms := ms else ()
                    in
                      case outcome of
                          "closed" =>
                            if verify_closed tactic then
                              found := SOME {tactic = tactic, stage = stage, ms = ms}
                            else ()
                        | "timeout" => timed_out := !timed_out + 1
                        | _ => ()
                    end
                end

              fun uniq_strings (xs : string list) =
                List.foldl (fn (x, acc) =>
                  if List.exists (fn y => y = x) acc then acc else acc @ [x]) [] xs

              fun applicable_names top =
                let
                  val fields = HolbuildRetrieval.applicable {goals = goals, limit = top}
                               handle _ => []
                  val entries =
                    case List.find (fn (k, _) => k = "results") fields of
                        SOME (_, JSON.ARRAY items) => items
                      | _ => []
                  fun pair item =
                    case item of
                        JSON.OBJECT _ =>
                          let
                            val name = text_field item "name" ""
                            val theory = text_field item "theory" ""
                          in
                            if name = "" then NONE else SOME (theory, name)
                          end
                      | _ => NONE
                  val pairs = List.mapPartial pair entries
                  val pairs = if top > 0 then List.take (pairs, Int.min (top, length pairs)) else []
                  val current = (Theory.current_theory () handle _ => "")
                  fun plain (_, n) = n
                  fun mixed (t, n) = if t = "" orelse t = current then n else t ^ "Theory." ^ n
                  fun qual (t, n) = if t = "" then n else t ^ "Theory." ^ n
                  fun names f = String.concatWith "," (List.map f pairs)
                  val texts =
                    List.map (fn f => "metis_tac[" ^ names f ^ "]") [plain, mixed, qual]
                  val texts = uniq_strings texts
                in
                  List.filter (fn s => s <> "") texts
                end

              fun stage3 top =
                if top <= 0 orelse remaining () <= 0 orelse isSome (!found) then ()
                else List.app (fn tactic =>
                  if isSome (!found) orelse remaining () <= 0 then ()
                  else try_tactic 3 tactic) (applicable_names top)

              fun stage4 st =
                if not (#holyhammer st) then ()
                else if isSome (!found) orelse remaining () <= 0 then ()
                else if null (#provers st) then note_ref := SOME "holyhammer: no prover"
                else
                  case goals of
                      [goal] =>
                        let
                          val dir =
                            case OS.Process.getEnv "HOLMCP_PROVERS_DIR" of
                                SOME d => d
                              | NONE => ""
                          val limit = Int.min (attempt_cap, remaining ())
                        in
                          if limit <= 0 then ()
                          else if dir = "" then note_ref := SOME "holyhammer: no prover"
                          else
                            let
                              val t0 = Time.now ()
                              val result =
                                case !hammer_hook of
                                    NONE =>
                                      (note_ref := SOME ("holyhammer: not loaded: " ^ !hammer_error);
                                       NONE)
                                  | SOME run =>
                                      ((within limit (fn () =>
                                          run {dir = dir, goal = goal, premises = 128,
                                               timeout_s = Int.max (1, limit div 1000)}))
                                       handle Interrupt => raise Interrupt
                                            | TacticTimeout _ => (timed_out := !timed_out + 1; NONE)
                                            | e =>
                                                let val m = General.exnMessage e
                                                    val m = if m = "" then General.exnName e else m
                                                in note_ref := SOME ("holyhammer failed: " ^ m); NONE end)
                              val ms = Real.round (Time.toReal (Time.- (Time.now (), t0)) * 1000.0)
                              val _ = if ms > !longest_ms then longest_ms := ms else ()
                              val _ = tried := !tried + 1
                            in
                              case result of
                                  NONE =>
                                    (case !note_ref of
                                         NONE => note_ref :=
                                           SOME ("holyhammer: no proof from prover dir " ^ dir ^
                                                 (if !hammer_error = "" then ""
                                                  else ": " ^ !hammer_error))
                                       | SOME _ => ())
                                | SOME {tactic_text, lemmas = _} =>
                                    if isSome (!found) orelse remaining () <= 0 then ()
                                    else try_tactic 4 tactic_text
                            end
                        end
                    | _ => note_ref := SOME "holyhammer: multiple goals"

              fun run_stage st =
                if isSome (!found) orelse remaining () <= 0 then ()
                else if #stage st = 4 then stage4 st
                else if #stage st = 3 orelse (#tactics st = [] andalso #applicable_top st > 0) then
                  stage3 (#applicable_top st)
                else
                  List.app (fn tactic =>
                    if isSome (!found) orelse remaining () <= 0 then ()
                    else try_tactic (#stage st) tactic) (#tactics st)

              val _ = List.app run_stage stages
              val found_json =
                case !found of
                    NONE => JSON.NULL
                  | SOME {tactic, stage, ms} =>
                      JSON.OBJECT [str "tactic" tactic, num "stage" stage, num "ms" ms]
              val note_json =
                case !note_ref of NONE => JSON.NULL | SOME s => JSON.STRING s
            in
              reply id [("found", found_json), num "tried" (!tried),
                        num "timed_out" (!timed_out), num "ms" (!longest_ms),
                        ("note", note_json)]
            end
  end

(* --- hammer ------------------------------------------------------------- *)

fun hammer_goal id request =
  let
    val state_id = text_field request "state" ""
    val timeout_ms = tactic_limit request
    val dir = case OS.Process.getEnv "HOLMCP_PROVERS_DIR" of SOME d => d | NONE => ""
  in
    case find_state state_id of
        NONE => refusal id "unknown_state" ("no state " ^ state_id)
      | SOME (_, {goals = [], ...}) =>
          reply id [("found", JSON.NULL), ("note", JSON.STRING "no goals")]
      | SOME (_, {goals = _ :: _ :: _, ...}) =>
          reply id [("found", JSON.NULL), ("note", JSON.STRING "holyhammer: multiple goals")]
      | SOME (_, {goals = [goal], statement, validation}) =>
          if dir = "" then
            reply id [("found", JSON.NULL), ("note", JSON.STRING "holyhammer: no prover")]
          else
            let
              val result =
                case !hammer_hook of
                    NONE => NONE
                  | SOME run =>
                      ((within timeout_ms (fn () =>
                          run {dir = dir, goal = goal, premises = 128,
                               timeout_s = Int.max (1, timeout_ms div 1000)}))
                       handle Interrupt => raise Interrupt
                            | TacticTimeout _ => NONE
                            | _ => NONE)
              fun verified tactic_text =
                case compile_tactic_thunk tactic_text of
                    NONE => false
                  | SOME make =>
                      ((within timeout_ms (fn () =>
                          let
                            val (subgoals, validate) = apply_to_goals (make (), [goal])
                          in
                            if null subgoals then
                              let
                                val th = validation (validate [])
                                val oracles =
                                  List.filter (fn tag => tag <> "DISK_THM")
                                    (#1 (Tag.dest_tag (Thm.tag th)))
                              in
                                Term.aconv (Thm.concl th) statement andalso null oracles
                              end
                            else false
                          end))
                       handle Interrupt => raise Interrupt
                            | TacticTimeout _ => false
                            | _ => false)
            in
              case result of
                  NONE => reply id [("found", JSON.NULL)]
                | SOME {tactic_text, lemmas} =>
                    if verified tactic_text then
                      reply id [("found", JSON.OBJECT
                        [str "tactic" tactic_text,
                         ("lemmas", JSON.ARRAY (List.map (fn s => JSON.STRING s) lemmas))])]
                    else reply id [("found", JSON.NULL)]
            end
  end

(* --- run_prefix --------------------------------------------------------- *)

(* Compile a script prefix declaration by declaration at the worker's top
   level, so that the names it brings in stay visible to run_proof.  A theorem
   whose proof fails is retried with its body replaced by cheat when
   cheat_failed is true. *)
fun run_prefix id request =
  let
    val text = text_field request "text" ""
    val cheat_failed = bool_field request "cheat_failed" false
    fun lines_of s =
      let
        fun loop (pos, start, acc) =
          if pos >= size s then
            let val line = String.substring (s, start, size s - start)
            in if line = "" then rev acc else rev ((start, line) :: acc) end
          else if String.sub (s, pos) = #"\n" then
            loop (pos + 1, pos + 1,
                  (start, String.substring (s, start, pos - start)) :: acc)
          else loop (pos + 1, start, acc)
      in loop (0, 0, []) end
    fun trim_left s =
      let fun count i = if i < size s andalso Char.isSpace (String.sub (s, i)) then count (i + 1) else i
          val n = count 0
      in String.substring (s, n, size s - n) end
    fun trim s =
      let
        fun left i = if i < size s andalso Char.isSpace (String.sub (s, i)) then left (i + 1) else i
        fun right i = if i > 0 andalso Char.isSpace (String.sub (s, i - 1)) then right (i - 1) else i
        val a = left 0
        val b = right (size s)
      in if b <= a then "" else String.substring (s, a, b - a) end
    fun is_word_char c = Char.isAlphaNum c orelse c = #"_" orelse c = #"'" orelse c = #"."
    fun word s =
      let fun take i = if i < size s andalso is_word_char (String.sub (s, i)) then take (i + 1) else i
          val n = take 0
      in if n = 0 then "" else String.substring (s, 0, n) end
    fun decl_parts ({kind, name, body, ...} : HolbuildMcpScript.declaration) = (kind, name, body)
    fun split_source s =
      let
        val ds = HolbuildMcpScript.outline s
        val all = lines_of s
        fun match (d, (_, line)) =
          let val (kind, name, _) = decl_parts d
              val t = trim_left line
              val k = word t
              val after = trim_left (String.substring (t, size k, size t - size k))
          in k = kind andalso word after = name end
        fun place ([], _) = []
          | place (d :: rest, lines) =
              let
                fun take [] = (NONE, [])
                  | take ((l as (off, _)) :: more) =
                      if match (d, l) then (SOME off, more) else take more
                val (found, after) = take lines
                val start = case found of SOME off => off | NONE => 0
              in (d, start) :: place (rest, after) end
        val placed = place (ds, all)
        fun line_end offset =
          case List.find (fn (off, _) => off = offset) all of
              SOME (off, line) => off + size line
            | NONE =>
                let fun scan i = if i >= size s then size s
                                 else if String.sub (s, i) = #"\n" then i
                                 else scan (i + 1)
                in scan offset end
        fun end_of (d, start, next) =
          let val (kind, _, body) = decl_parts d in
            case body of
                SOME {stop, ...} => line_end stop
              | NONE =>
                  if kind = "Theorem" orelse kind = "Triviality" then
                    (case next of SOME n => n | NONE => size s)
                  else
                    let
                      fun find [] = (case next of SOME n => n | NONE => size s)
                        | find ((off, line) :: more) =
                            if off <= start then find more
                            else if (case next of SOME n => off >= n | NONE => false) then
                              (case next of SOME n => n | NONE => size s)
                            else if trim line = "End" then off + size line
                            else find more
                    in find all end
          end
        fun make_chunks [] = []
          | make_chunks ((d, start) :: rest) =
              let
                val next = case rest of (_, off) :: _ => SOME off | [] => NONE
                val stop = end_of (d, start, next)
              in (d, String.substring (s, start, stop - start)) :: make_chunks rest end
        val chunks = make_chunks placed
        val preamble_end = case placed of (_, off) :: _ => off | [] => size s
      in (String.substring (s, 0, preamble_end), chunks) end
    val (preamble, first_chunks) = split_source text
    fun failed_json (name, error) = JSON.OBJECT [str "name" name, str "error" error]
    fun finish ran cheated failed =
      reply id [num "ran" ran,
                strings "cheated" cheated,
                ("failed", case failed of NONE => JSON.NULL | SOME ne => failed_json ne)]
    val preamble_ok = if trim preamble = "" then (true, "") else compile_source preamble
    fun loop chunks ran cheated =
      case chunks of
          [] => finish ran cheated NONE
        | (decl, chunk) :: rest =>
            let val (kind, name, _) = decl_parts decl
                val is_theorem = kind = "Theorem" orelse kind = "Triviality"
            in
              case compile_source chunk of
                  (true, _) => loop rest (ran + 1) cheated
                | (false, error) =>
                    let val ran1 = ran + 1 in
                      if is_theorem andalso cheat_failed then
                        let
                          val repl_result : string option ref = ref NONE
                          val repl_error : string ref = ref error
                          val _ =
                            ((repl_result := SOME (HolbuildMcpScript.replace_body (text, decl, "cheat")))
                             handle Interrupt => raise Interrupt
                                  | e =>
                                      let val m = General.exnMessage e
                                          val m = if m = "" then General.exnName e else m
                                      in repl_error := m end)
                        in
                          case !repl_result of
                              NONE => finish ran1 cheated (SOME (name, !repl_error))
                            | SOME replacement =>
                                let
                                  val (_, rchunks) = split_source replacement
                                  fun same_name (d, _) =
                                    let val (rk, rn, _) = decl_parts d
                                    in rk = kind andalso rn = name end
                                in
                                  case List.find same_name rchunks of
                                      NONE => finish ran1 cheated (SOME (name, error))
                                    | SOME (_, rchunk) =>
                                        (case compile_source rchunk of
                                             (true, _) => loop rest (ran1 + 1) (cheated @ [name])
                                           | (false, rerror) => finish (ran1 + 1) cheated (SOME (name, rerror)))
                                end
                        end
                      else finish ran1 cheated (SOME (name, error))
                    end
            end
  in
    case preamble_ok of
        (false, error) => finish 0 [] (SOME ("prefix", error))
      | (true, _) => loop first_chunks 0 []
  end

fun dispatch request =
  let
    val id = text_field request "id" ""
    val op_name = text_field request "op" ""
    fun run () =
      case op_name of
          "hello" => hello id request
        | "ping" => ping id request
        | "scope" => scope id request
        | "state_at" => state_at id request
        | "apply" => apply id request
        | "prove" => prove id request
        | "release" => release id request
        | "goals" => goals_of id request
        | "verify" => verify id request
        | "run_proof" => run_proof id request
        | "run_prefix" => run_prefix id request
        | "try_tactics" => try_tactics id request
        | "search_gap" => search_gap id request
        | "faster" => faster id request
        | "hammer" => hammer_goal id request
        | "search" => search id request
        | "definition" => definition id request
        | "related" => related id request
        | "applicable" => applicable id request
        | "" => refusal id "bad_request" "the request has no op"
        | other => refusal id "bad_request" ("unknown op: " ^ other)
  in
    run () handle e =>
      refusal id "worker_error"
        (let val m = General.exnMessage e in if m = "" then General.exnName e else m end)
  end

fun loop stream =
  let
    fun next () =
      case TextIO.inputLine stream of
          NONE => ()
        | SOME line =>
            (ignore ((dispatch (HolbuildMcpJson.decode line))
                       handle HolbuildMcpJson.NotJson message =>
                         refusal "" "bad_request" message);
             next ())
  in
    next ()
  end

fun main () =
  let
    val stream = request_stream ()
  in
    (loop stream; TextIO.closeIn stream; OS.Process.success)
    handle e =>
      (say (HolbuildMcpJson.encode
              (object [str "id" "", flag "ok" false, str "kind" "worker_error",
                       str "message" (General.exnName e)]));
       OS.Process.failure)
  end

end
