(* Background search jobs of holbuild mcp: a queue of gaps, the stages and
   budgets configured under [mcp.background], and findings kept per file.
   Worker processes are owned here: charged against background.max_workers and
   the memory pool, stopped when a user request needs a slot (the newest
   background worker first), and all ended when the client disconnects. *)

structure HolbuildMcpBackground =
struct

structure Process = HolbuildMcpProcess
structure Json = HolbuildMcpJson

type finding =
  {theorem : string, path : string, kind : string, status : string,
   tactic : string option, stage : int option, ms : int option,
   note : string option, replacement : string option,
   ms_before : int option, ms_after : int option}

(* A gap or failing step to search: its theorem, the proof plan that reaches
   it, the state index before the gap, and a thunk that launches a fresh worker
   already carrying the script's scope (its start point, prefix or theory). *)
type gap =
  {theorem : string, path : string, kind : string, state_index : int,
   statement : string, plan_json : JSON.value,
   original : string option,
   launch : unit -> ((Process.child * Process.channel) option * string)}

type task =
  {id : int, file : string, file_hash : string, gap : gap, config : HolbuildMcpConfig.config,
   deadline : Time.time, released : bool ref}

val mutex = Mutex.mutex ()
val cv = ConditionVar.conditionVar ()

val findings_table : ((string * string) * finding list) list ref = ref []
val user_charge : (unit -> int) ref = ref (fn () => 0)
val pending : task list ref = ref []
val active : (int * Process.child * Process.channel * task) list ref = ref []
val next_job = ref 0
val next_task = ref 0
val slots_used = ref 0
val charge_used = ref 0
val launching = ref 0
val running_threads = ref 0
val dispatcher_started = ref false
val cancelled = ref false

fun locked f =
  (Mutex.lock mutex; f () before Mutex.unlock mutex)

fun broadcast_locked () = ConditionVar.broadcast cv

fun find_field name fields =
  case List.find (fn (k, _) => k = name) fields of
      SOME (_, v) => SOME v
    | NONE => NONE

fun json_object_fields value =
  case value of
      JSON.OBJECT fields => fields
    | _ => []

fun json_string_field name value =
  case find_field name (json_object_fields value) of
      SOME (JSON.STRING s) => s
    | _ => ""

fun json_int_field name value =
  case find_field name (json_object_fields value) of
      SOME (JSON.INT n) => (IntInf.toInt n handle Overflow => ~1)
    | _ => ~1

fun json_string_list_field name value =
  case find_field name (json_object_fields value) of
      SOME (JSON.ARRAY items) =>
        List.mapPartial (fn JSON.STRING s => SOME s | _ => NONE) items
    | _ => []

fun lookup_json name value =
  case value of
      JSON.OBJECT fields => find_field name fields
    | _ => NONE

fun as_string value =
  case value of
      JSON.STRING s => SOME s
    | _ => NONE

fun as_int value =
  case value of
      JSON.INT n => SOME (IntInf.toInt n handle Overflow => 0)
    | _ => NONE

fun finding_of_gap (g : gap) : finding =
  {theorem = #theorem g, path = #path g, kind = #kind g, status = "searching",
   tactic = NONE, stage = NONE, ms = NONE, note = NONE,
   replacement = NONE, ms_before = NONE, ms_after = NONE}

fun update_slow_finding file file_hash theorem path (replacement : string) before_ms after_ms =
  locked (fn () =>
    let
      val key = (file, file_hash)
      val current = case List.find (fn (k, _) => k = key) (!findings_table) of
                        SOME (_, fs) => fs
                      | NONE => []
      fun same (f : finding) = #theorem f = theorem andalso #path f = path
      val fresh : finding =
        {theorem = theorem, path = path, kind = "slow", status = "closed",
         tactic = SOME replacement, stage = NONE, ms = SOME after_ms, note = NONE,
         replacement = SOME replacement, ms_before = SOME before_ms, ms_after = SOME after_ms}
      val changed =
        List.map (fn f => if same f then fresh else f) current
      val next = if List.exists same current then changed else changed @ [fresh]
    in
      findings_table := (key, next) :: List.filter (fn (k, _) => k <> key) (!findings_table);
      broadcast_locked ()
    end)

fun put_file_findings file file_hash gaps =
  locked (fn () =>
    let
      val key = (file, file_hash)
      val current = case List.find (fn (k, _) => k = key) (!findings_table) of
                        SOME (_, fs) => fs
                      | NONE => []
      fun merge (f, acc) =
        let fun same (x : finding) = #theorem x = #theorem f andalso #path x = #path f
        in
          if List.exists same acc
          then List.map (fn x => if same x then f else x) acc
          else acc @ [f]
        end
      val next = List.foldl (fn (g, acc) => merge (finding_of_gap g, acc)) current gaps
      val _ = findings_table :=
        (key, next) :: List.filter (fn (k, _) => #1 k <> file) (!findings_table)
    in broadcast_locked () end)

fun update_finding file file_hash theorem path status tactic stage ms note =
  locked (fn () =>
    let
      val key = (file, file_hash)
      val current = case List.find (fn (k, _) => k = key) (!findings_table) of
                        SOME (_, fs) => fs
                      | NONE => []
      fun same (f : finding) = #theorem f = theorem andalso #path f = path
      val changed =
        List.map (fn f =>
          if same f
          then {theorem = #theorem f, path = #path f, kind = #kind f, status = status,
                tactic = tactic, stage = stage, ms = ms, note = note,
                replacement = NONE, ms_before = NONE, ms_after = NONE}
          else f) current
      val changed =
        if List.exists same current then changed
        else changed @ [{theorem = theorem, path = path, kind = "gap", status = status,
                         tactic = tactic, stage = stage, ms = ms, note = note,
                         replacement = NONE, ms_before = NONE, ms_after = NONE}]
    in
      findings_table := (key, changed) :: List.filter (fn (k, _) => k <> key) (!findings_table);
      broadcast_locked ()
    end)

fun findings file file_hash =
  locked (fn () =>
    case List.find (fn (k, _) => k = (file, file_hash)) (!findings_table) of
        SOME (_, fs) => fs
      | NONE => [])

fun active_worker_count () = locked (fn () => length (!active))

(* --- worker protocol --------------------------------------------------- *)

fun worker_limits (c : HolbuildMcpConfig.config) =
  {wall_ms = #max_wall_ms c, cpu_ms = #max_cpu_ms c, rss_mb = #max_rss_mb c}

type answer = {ok : bool, value : JSON.value, kind : string, message : string}

fun ask_worker (channel : Process.channel, request : JSON.value, limits) =
  let
    val id = case request of
                 JSON.OBJECT fields =>
                   (case find_field "id" fields of
                        SOME (JSON.STRING s) => s
                      | _ => "")
               | _ => ""
    val text = Json.encode request
  in
    Process.send (channel, text);
    case Process.receive channel limits of
        Process.Replied line =>
          let
            val value = Json.decode line
            val ok = case lookup_json "ok" value of
                         SOME (JSON.BOOL b) => b
                       | _ => false
          in
            if ok then {ok = true, value = value, kind = "", message = ""}
            else {ok = false, value = value,
                  kind = json_string_field "kind" value,
                  message = json_string_field "message" value}
          end
      | Process.OverLimit {budget, wall_ms, ...} =>
          {ok = false, value = JSON.NULL,
           kind = if budget = "memory" then "out_of_memory" else "timeout",
           message = "the background worker passed its " ^ budget ^ " budget after " ^
                     Int.toString wall_ms ^ " ms"}
      | Process.EndedWithoutReply {status, wall_ms} =>
          {ok = false, value = JSON.NULL, kind = "worker_lost",
           message = "the background worker ended with status " ^ status ^
                     " after " ^ Int.toString wall_ms ^ " ms"}
  end
  handle e =>
    {ok = false, value = JSON.NULL, kind = "worker_lost",
     message = (let val m = General.exnMessage e
                in if m = "" then General.exnName e else m end)}

(* --- budgets and admission --------------------------------------------- *)

fun ms_between t0 t1 =
  Real.round (Time.toReal (Time.- (t1, t0)) * 1000.0)

fun ms_until deadline =
  let
    val now = Time.now ()
  in
    if Time.>= (now, deadline) then 0
    else Real.round (Time.toReal (Time.- (deadline, now)) * 1000.0)
  end

fun total_mb (c : HolbuildMcpConfig.config) =
  let
    val configured = #max_total_mb c
  in
    if configured > 0 then configured
    else
      case HolbuildMachineMemory.mem_total () of
          SOME bytes => Int.max (4096, bytes div (4 * 1024 * 1024))
        | NONE => 4096
  end

fun charge_mb (c : HolbuildMcpConfig.config) =
  Int.min (#max_heap_mb c, total_mb c)

fun admissible (task : task) =
  let
    val c = #config task
    val bg = #background c
    val slots_cap = Int.min (#max_workers bg, #max_workers c)
  in
    !slots_used < slots_cap andalso
    HolbuildMcpProcess.charged_total () + charge_mb c <= total_mb c
  end

fun stages_json (bg : HolbuildMcpConfig.background) =
  let
    fun tactics xs = JSON.ARRAY (List.map JSON.STRING xs)
    fun int n = JSON.INT (IntInf.fromInt n)
    val provers =
      JSON.ARRAY (List.map (fn (name, _) => JSON.STRING name) (#provers bg))
    val stage4 =
      if #holyhammer bg then
        [JSON.OBJECT [("stage", int 4), ("tactics", tactics []),
                      ("holyhammer", JSON.BOOL true), ("provers", provers)]]
      else []
  in
    JSON.ARRAY
      ([JSON.OBJECT [("stage", int 1), ("tactics", tactics (#closers bg))],
        JSON.OBJECT [("stage", int 2), ("tactics", tactics (#project_closers bg))],
        JSON.OBJECT [("stage", int 3), ("applicable_top", int (#applicable_top bg))]] @
       stage4)
  end

(* --- task execution ----------------------------------------------------- *)

fun take_active id =
  locked (fn () =>
    let
      fun loop [] acc = (NONE, rev acc)
        | loop ((entry as (k, ch, chan, t)) :: rest) acc =
            if k = id then (SOME (ch, chan), rev acc @ rest)
            else loop rest (entry :: acc)
      val (found, rest) = loop (!active) []
      val _ = active := rest
      val _ = ConditionVar.broadcast cv
    in found end)

fun release_task task =
  locked (fn () =>
    let
      val released = #released task
    in
      if !released then ()
      else
        (released := true;
         slots_used := Int.max (0, !slots_used - 1);
         charge_used := Int.max (0, !charge_used - charge_mb (#config task));
         ConditionVar.broadcast cv)
    end)

fun stop_channel_child (channel, child) =
  ((Process.close_channel channel handle _ => ());
   (Process.stop (child, 1000) handle _ => ());
   (HolbuildMcpProvers.release_pid (#pid child) handle _ => ()))

fun trim_ws s =
  let
    fun left i = if i < size s andalso Char.isSpace (String.sub (s, i)) then left (i + 1) else i
    fun right i = if i > 0 andalso Char.isSpace (String.sub (s, i - 1)) then right (i - 1) else i
    val a = left 0
    val b = right (size s)
  in if b <= a then "" else String.substring (s, a, b - a) end

fun uniq_strings xs =
  List.foldl (fn (x, acc) => if List.exists (fn y => y = x) acc then acc else acc @ [x]) [] xs

fun run_task (task : task) =
  let
    val file = #file task
    val file_hash = #file_hash task
    val gap = #gap task
    val c = #config task
    val bg = #background c
    val limits = worker_limits c
    val started = Time.now ()
    val theorem = #theorem gap
    val path = #path gap
    fun mark_open_note note elapsed =
      update_finding file file_hash theorem path "open" NONE NONE (SOME elapsed) note
    fun mark_open elapsed = mark_open_note NONE elapsed
    fun note_of_answer answer =
      let val note = json_string_field "note" (#value answer) in
        if note = "" then NONE else SOME note
      end
    fun error_note answer fallback =
      case note_of_answer answer of
          SOME n => SOME n
        | NONE => SOME (#kind answer ^ ": " ^ #message answer)
  in
    ((let
        val can_launch = locked (fn () => not (!cancelled))
      in
        if not can_launch then ()
        else
          let
            val _ = locked (fn () => (launching := !launching + 1))
            val (worker_opt, message) =
              (#launch gap) ()
              handle e =>
                (NONE, (let val m = General.exnMessage e
                        in if m = "" then General.exnName e else m end))
            val _ = locked (fn () =>
              (launching := Int.max (0, !launching - 1);
               ConditionVar.broadcast cv))
          in
            case worker_opt of
                NONE => mark_open_note (if message = "" then NONE else SOME message)
                          (ms_between started (Time.now ()))
              | SOME (child, channel) =>
                  let
                    val cancelled_now =
                      locked (fn () =>
                        if !cancelled then true
                        else (active := !active @ [(#id task, child, channel, task)]; false))
                  in
                    if cancelled_now then
                      stop_channel_child (channel, child)
                    else
                      let
                        val plan_request =
                          JSON.OBJECT
                            [("id", JSON.STRING "plan"),
                             ("op", JSON.STRING "run_proof"),
                             ("theorem", JSON.STRING theorem),
                             ("statement", JSON.STRING (#statement gap)),
                             ("plan", #plan_json gap)]
                        val plan_answer = ask_worker (channel, plan_request, limits)
                        val state_ids =
                          if #ok plan_answer
                          then json_string_list_field "state_ids" (#value plan_answer)
                          else []
                        val state_opt =
                          let
                            fun nth [] _ = NONE
                              | nth (x :: xs) i = if i <= 0 then SOME x else nth xs (i - 1)
                          in
                            nth state_ids (#state_index gap)
                          end
                      in
                        case state_opt of
                            NONE => mark_open_note (error_note plan_answer (ms_between started (Time.now ())))
                                       (ms_between started (Time.now ()))
                          | SOME state_id =>
                              let
                                val remaining = ms_until (#deadline task)
                                val gap_ms = Int.max (1, Int.min (#gap_ms bg, remaining))
                                val gap_deadline =
                                  Time.+ (Time.now (), Time.fromMilliseconds (IntInf.fromInt gap_ms))
                                fun gap_left () =
                                  let
                                    val left = Real.round
                                      (Time.toReal (Time.- (gap_deadline, Time.now ())) * 1000.0)
                                  in Int.max (0, left) end
                                val search_start = Time.now ()
                                val answer =
                                  case #original gap of
                                      SOME original =>
                                        let
                                          fun simp_narrowed s =
                                            if String.isPrefix "simp[" s andalso String.isSuffix "]" s then
                                              let
                                                val inner = String.substring (s, 5, size s - 6)
                                                val names = List.map (fn (t : string) => trim_ws t)
                                                              (String.fields (fn c => c = #",") inner)
                                                val names = List.filter (fn t => t <> "") names
                                                val unique = uniq_strings names
                                              in
                                                if null unique then ["simp[]"]
                                                else ["simp[" ^ String.concatWith "," unique ^ "]", "simp[]"]
                                              end
                                            else []
                                          val base_candidates = simp_narrowed original
                                          fun qual_name theory name =
                                            if theory = "" then name
                                            else if String.isSuffix "Theory" theory
                                            then theory ^ "." ^ name
                                            else theory ^ "Theory." ^ name
                                          val applicable_cands =
                                            if #applicable_top bg > 0 andalso gap_left () > 0 then
                                              let
                                                val req =
                                                  JSON.OBJECT
                                                    [("id", JSON.STRING "applicable"),
                                                     ("op", JSON.STRING "applicable"),
                                                     ("state", JSON.STRING state_id),
                                                     ("limit", JSON.INT (IntInf.fromInt (#applicable_top bg)))]
                                                val ans = ask_worker (channel, req, limits)
                                              in
                                                case lookup_json "results" (#value ans) of
                                                    SOME (JSON.ARRAY items) =>
                                                      let
                                                        fun pair item =
                                                          case item of
                                                              JSON.OBJECT _ =>
                                                                let
                                                                  val name = json_string_field "name" item
                                                                  val theory = json_string_field "theory" item
                                                                in
                                                                  if name = "" then NONE
                                                                  else SOME (theory, name)
                                                                end
                                                            | _ => NONE
                                                        val pairs = List.mapPartial pair items
                                                        fun names f = String.concatWith "," (map f pairs)
                                                        val plain = names (fn (_, n) => n)
                                                        val qualified = names (fn (t, n) => qual_name t n)
                                                      in
                                                        List.filter (fn s => s <> "")
                                                          ["metis_tac[" ^ plain ^ "]",
                                                           "metis_tac[" ^ qualified ^ "]"]
                                                      end
                                                  | _ => []
                                              end
                                            else []
                                          val hammer_cands =
                                            if #holyhammer bg andalso not (null (#provers bg))
                                               andalso gap_left () > 0 then
                                              let
                                                val lim = Int.max (1, Int.min (#attempt_ms bg, gap_left ()))
                                                val req =
                                                  JSON.OBJECT
                                                    [("id", JSON.STRING "hammer"),
                                                     ("op", JSON.STRING "hammer"),
                                                     ("state", JSON.STRING state_id),
                                                     ("timeout_ms", JSON.INT (IntInf.fromInt lim))]
                                                val ans = ask_worker (channel, req, limits)
                                              in
                                                case lookup_json "found" (#value ans) of
                                                    SOME found =>
                                                      let
                                                        val t = json_string_field "tactic" found
                                                        val lemmas =
                                                          case lookup_json "lemmas" found of
                                                              SOME (JSON.ARRAY xs) =>
                                                                List.mapPartial
                                                                  (fn JSON.STRING n => SOME n | _ => NONE) xs
                                                            | _ => []
                                                        val from_lemmas =
                                                          if null lemmas then []
                                                          else ["metis_tac[" ^ String.concatWith "," lemmas ^ "]"]
                                                      in
                                                        (if t = "" then [] else [t]) @ from_lemmas
                                                      end
                                                  | _ => []
                                              end
                                            else []
                                          val candidates =
                                            uniq_strings (base_candidates @ applicable_cands @
                                                          hammer_cands @ #closers bg @ #project_closers bg)
                                          val left_now = gap_left ()
                                          val attempt_left = Int.max (1, Int.min (#attempt_ms bg, left_now))
                                          val budget_ms = Int.max (1, left_now)
                                          val request =
                                            JSON.OBJECT
                                              [("id", JSON.STRING "faster"),
                                               ("op", JSON.STRING "faster"),
                                               ("state", JSON.STRING state_id),
                                               ("original", JSON.STRING original),
                                               ("candidates", JSON.ARRAY (List.map JSON.STRING candidates)),
                                               ("runs", JSON.INT (IntInf.fromInt 3)),
                                               ("timeout_ms", JSON.INT (IntInf.fromInt attempt_left)),
                                               ("budget_ms", JSON.INT (IntInf.fromInt budget_ms))]
                                        in
                                          ask_worker (channel, request, limits)
                                        end
                                    | NONE =>
                                        let
                                          val search_request =
                                            JSON.OBJECT
                                              [("id", JSON.STRING "gap"),
                                               ("op", JSON.STRING "search_gap"),
                                               ("state", JSON.STRING state_id),
                                               ("stages", stages_json bg),
                                               ("attempt_ms", JSON.INT (IntInf.fromInt (#attempt_ms bg))),
                                               ("gap_ms", JSON.INT (IntInf.fromInt gap_ms))]
                                        in
                                          ask_worker (channel, search_request, limits)
                                        end
                                val elapsed = ms_between search_start (Time.now ())
                                val open_ms =
                                  case lookup_json "ms" (#value answer) of
                                      SOME (JSON.INT n) => (IntInf.toInt n handle Overflow => elapsed)
                                    | _ => elapsed
                                val answer_note = note_of_answer answer
                                val _ =
                                  case #original gap of
                                      SOME _ =>
                                        if #ok answer then
                                          (case lookup_json "found" (#value answer) of
                                               SOME (found as JSON.OBJECT _) =>
                                                 let
                                                   val replacement = json_string_field "replacement" found
                                                   val before_ms =
                                                     let val n = json_int_field "ms_before" found
                                                     in if n >= 0 then n else open_ms end
                                                   val after_ms =
                                                     let val n = json_int_field "ms_after" found
                                                     in if n >= 0 then n else open_ms end
                                                 in
                                                   if replacement = ""
                                                   then mark_open_note (SOME "slow: no replacement") open_ms
                                                   else update_slow_finding file file_hash theorem path
                                                          replacement before_ms after_ms
                                                 end
                                             | _ => mark_open_note (SOME "slow: no replacement") open_ms)
                                        else mark_open_note (error_note answer open_ms) open_ms
                                    | NONE =>
                                        if #ok answer then
                                          case lookup_json "found" (#value answer) of
                                              SOME (found as JSON.OBJECT _) =>
                                                let
                                                  val tactic = json_string_field "tactic" found
                                                  val stage =
                                                    let val n = json_int_field "stage" found
                                                    in if n >= 0 then SOME n else NONE end
                                                  val ms =
                                                    let val n = json_int_field "ms" found
                                                    in if n >= 0 then n else elapsed end
                                                in
                                                  if tactic = "" then mark_open_note answer_note open_ms
                                                  else update_finding file file_hash theorem path "closed"
                                                    (SOME tactic) stage (SOME ms) answer_note
                                                end
                                            | _ => mark_open_note answer_note open_ms
                                        else mark_open_note (error_note answer open_ms) open_ms
                              in
                                (* the worker is ended after its task; if a user
                                   preempted it, it is already gone from active *)
                                (case take_active (#id task) of
                                     SOME (ch, chan) => stop_channel_child (chan, ch)
                                   | NONE => ())
                              end
                      end
                  end
          end
      end)
      handle e =>
        mark_open (ms_between started (Time.now ())));
    (case take_active (#id task) of
         SOME (ch, chan) => stop_channel_child (chan, ch)
       | NONE => ());
    release_task task;
    locked (fn () =>
      (running_threads := Int.max (0, !running_threads - 1);
       ConditionVar.broadcast cv))
  end

(* --- dispatcher --------------------------------------------------------- *)

fun ensure_dispatcher () =
  let
    val need = locked (fn () =>
      if !dispatcher_started then false
      else (dispatcher_started := true; true))
  in
    if need then ignore (Thread.fork (dispatcher_loop, [])) else ()
  end

and dispatcher_loop () =
  let
    fun loop () =
      let
        val chosen : task option ref = ref NONE
        val _ = Mutex.lock mutex
        val _ =
          if !cancelled then ()
          else
            let
              fun scan prefix [] = (pending := prefix; NONE)
                | scan prefix (t :: ts) =
                    if admissible t then
                      (pending := prefix @ ts;
                       slots_used := !slots_used + 1;
                       charge_used := !charge_used + charge_mb (#config t);
                       running_threads := !running_threads + 1;
                       SOME t)
                    else scan (prefix @ [t]) ts
              val found = scan [] (!pending)
            in
              case found of
                  SOME t => chosen := SOME t
                | NONE =>
                    (ignore (ConditionVar.wait (cv, mutex))
                     handle e => (Mutex.unlock mutex; raise e))
            end
        val task = !chosen
        val stop = !cancelled
        val _ = Mutex.unlock mutex
      in
        case task of
            SOME t => (ignore (Thread.fork (fn () => run_task t, [])); loop ())
          | NONE => if stop then () else loop ()
      end
  in loop () end

(* --- the public interface ----------------------------------------------- *)

fun start (config : HolbuildMcpConfig.config) {file : string, file_hash : string, gaps : gap list} =
  let
    val id = locked (fn () =>
      let val n = !next_job + 1 in (next_job := n; "bg" ^ Int.toString n) end)
    val bg = #background config
    val deadline = Time.+ (Time.now (), Time.fromMilliseconds (IntInf.fromInt (#total_ms bg)))
    fun next_task_id () =
      locked (fn () =>
        let val n = !next_task + 1 in (next_task := n; n) end)
    val tasks =
      List.map (fn (g : gap) =>
        {id = next_task_id (), file = file, file_hash = file_hash, gap = g, config = config,
         deadline = deadline, released = ref false}) gaps
    val _ = put_file_findings file file_hash gaps
    val _ = locked (fn () =>
      (pending := !pending @ tasks; ConditionVar.broadcast cv))
    val _ = ensure_dispatcher ()
  in id end

fun preempt_for_user () =
  let
    val chosen = locked (fn () =>
      case List.rev (!active) of
          [] => NONE
        | newest as (k, ch, chan, task) :: _ =>
            let
              fun without [] acc = (NONE, rev acc)
                | without ((entry as (id, _, _, _)) :: rest) acc =
                    if id = k then (SOME entry, rev acc @ rest)
                    else without rest (entry :: acc)
              val (found, rest) = without (!active) []
              val _ = active := rest
              val released = #released task
              val _ =
                if !released then ()
                else (released := true;
                      slots_used := Int.max (0, !slots_used - 1);
                      charge_used := Int.max (0, !charge_used - charge_mb (#config task)))
              val _ = ConditionVar.broadcast cv
            in found end)
  in
    case chosen of
        NONE => false
      | SOME (_, child, channel, _) =>
          ((Process.close_channel channel handle _ => ());
           (Process.stop (child, 2000) handle _ => ());
           (HolbuildMcpProvers.release_pid (#pid child) handle _ => ());
           true)
  end

fun cancel_file_hash (file, file_hash) =
  let
    val _ = locked (fn () =>
      let
        fun same (t : task) = #file t = file andalso #file_hash t = file_hash
        val kept = List.filter (fn t => not (same t)) (!pending)
      in pending := kept end)
    val gone =
      locked (fn () =>
        let
          fun loop [] acc kept = (rev acc, rev kept)
            | loop ((entry as (_, _, _, t)) :: rest) acc kept =
                if #file t = file andalso #file_hash t = file_hash
                then loop rest (entry :: acc) kept
                else loop rest acc (entry :: kept)
          val (removed, kept) = loop (!active) [] []
          val _ = active := kept
          val _ = List.app (fn (_, _, _, t) =>
                    let val released = #released t in
                      if !released then ()
                      else
                        (released := true;
                         slots_used := Int.max (0, !slots_used - 1);
                         charge_used := Int.max (0, !charge_used - charge_mb (#config t)))
                    end) removed
          val _ = ConditionVar.broadcast cv
        in removed end)
  in
    List.app (fn (_, child, channel, _) => stop_channel_child (channel, child)) gone
  end

fun stop_all () =
  let
    val _ = locked (fn () =>
      (cancelled := true; pending := []; ConditionVar.broadcast cv))
    fun take_all () =
      locked (fn () =>
        let
          val entries = !active
          val _ = active := []
          val _ = List.app (fn (_, _, _, task) =>
            let val released = #released task
            in if !released then ()
               else (released := true;
                     slots_used := Int.max (0, !slots_used - 1);
                     charge_used := Int.max (0, !charge_used - charge_mb (#config task))) end)
            entries
          val _ = ConditionVar.broadcast cv
        in entries end)
    fun wait () =
      let
        val entries = take_all ()
        val _ = List.app (fn (_, child, channel, _) => stop_channel_child (channel, child)) entries
        val done_now = locked (fn () => !launching = 0 andalso null (!active) andalso !running_threads = 0)
      in
        if done_now then ()
        else (OS.Process.sleep (Time.fromMilliseconds 20); wait ())
      end
  in
    wait ()
  end

end
