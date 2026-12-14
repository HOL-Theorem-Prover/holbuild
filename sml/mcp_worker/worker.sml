(* The HOL worker of holbuild mcp, loaded into HOL by source:
     holbuild run --from THEORY bootstrap.sml
   It reads one request line on the descriptor named by HOLMCP_REQUEST_FD and
   writes one reply line on its standard output, both as JSON objects. *)

structure HolbuildWorker =
struct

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
        | "search" => search id request
        | "definition" => definition id request
        | "related" => related id request
        | "applicable" => applicable id request
        | "" => refusal id "bad_request" "the request has no op"
        | other => refusal id "bad_request" ("unknown op: " ^ other)
  in
    run () handle e => refusal id "worker_error" (General.exnName e)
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
