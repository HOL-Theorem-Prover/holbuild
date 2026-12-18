(* Plan serialization and the content-keyed proof cache for the file tools
   (hol_check, hol_file_status, ...). The supervisor owns the session and
   the worker; this module is JSON-only and HOL-free.

   A plan is the analyser's raw proof-IR step list, positioned at its
   tactic_start in the script. plan_json turns it into the worker's tree
   (tactic/list leaves and select blocks); flatten lists the executable
   leaves for hashing. Cache entries are keyed by (file, theorem, start_key) and hold
   the prefix hash of the script up to each leaf's stop (including the
   step's tactic text), so an edit after the theorem keeps every step cached,
   an in-place tactic edit invalidates that step, and an edit above clears
   them. Each entry also stores the prefix hash up to its last leaf's stop
   (or the theorem's tactic start when it has no leaves), which is what
   status_of checks so an edit below a theorem keeps its status. *)

structure HolbuildMcpFileStates =
struct

type leaf = {index : int, path : string, text : string, start : int, stop : int}

fun component_text component =
  case component of
      HolbuildProofIr.PathStep n => "step:" ^ Int.toString n
    | HolbuildProofIr.PathEach n => "each:" ^ Int.toString n
    | HolbuildProofIr.PathSelect => "select"
    | HolbuildProofIr.PathCase n => "case:" ^ Int.toString n
    | HolbuildProofIr.PathAlternative n => "alternative:" ^ Int.toString n
    | HolbuildProofIr.PathTry => "try"
    | HolbuildProofIr.PathRepeat n => "repeat:" ^ Int.toString n

fun path_text path = String.concatWith "/" (map component_text path)

fun selector_text HolbuildProofIr.SelectFirst = "first"
  | selector_text _ = "unsupported"

fun mode_text HolbuildProofIr.SelectSolve = "solve"
  | mode_text HolbuildProofIr.SelectKeep = "keep"

fun int_json n = JSON.INT (IntInf.fromInt n)
fun str_json s = JSON.STRING s

(* Index and paths follow execution-plan's display conventions: the index
   counts structural lines (select/cases/each/end), and blocks add their path
   component before their body's steps. *)
fun plan_json {tactic_start, steps} =
  let
    fun leaf_node kind i path program start_pos end_pos =
      JSON.OBJECT [("kind", str_json kind), ("index", int_json i),
                   ("path", str_json (path_text path)),
                   ("text", str_json program),
                   ("start", int_json (tactic_start + start_pos)),
                   ("stop", int_json (tactic_start + end_pos))]
    fun block_node kind i path start_pos end_pos fields =
      JSON.OBJECT ([("kind", str_json kind), ("index", int_json i),
                    ("path", str_json (path_text path)),
                    ("start", int_json (tactic_start + start_pos)),
                    ("stop", int_json (tactic_start + end_pos))] @ fields)
    fun go_list i path k steps =
      case steps of
          [] => (i, [])
        | step :: rest =>
            let
              val item_path = path @ [HolbuildProofIr.PathStep k]
              val (i', node) = go_one i item_path step
              val (i'', nodes) = go_list i' path (k + 1) rest
            in (i'', node :: nodes) end
    and go_headed i path component start_n bodies =
      let
        fun loop n j [] acc = (j, rev acc)
          | loop n j (body :: rest) acc =
              let
                val body_path = path @ [component n]
                val (k, body_nodes) = go_list (j + 1) body_path 0 body
              in loop (n + 1) k rest (body_nodes :: acc) end
      in loop start_n i bodies [] end
    and go_one i path step =
      case step of
          HolbuildProofIr.StepTactic {start_pos, end_pos, program, ...} =>
            (i + 1, leaf_node "tactic" i path program start_pos end_pos)
        | HolbuildProofIr.StepList {start_pos, end_pos, program, ...} =>
            (i + 1, leaf_node "list-step" i path program start_pos end_pos)
        | HolbuildProofIr.StepSelect {start_pos, end_pos, selector, mode, body} =>
            let
              val select_path = path @ [HolbuildProofIr.PathSelect]
              val (j, body_nodes) = go_list (i + 1) select_path 0 body
              val node =
                block_node "select" i select_path start_pos end_pos
                  [("selector", str_json (selector_text selector)),
                   ("mode", str_json (mode_text mode)),
                   ("body", JSON.ARRAY body_nodes)]
            in (j + 1, node) end
        | HolbuildProofIr.StepEach {start_pos, end_pos, body} =>
            let
              val body_path = path @ [HolbuildProofIr.PathEach 0]
              val (j, body_nodes) = go_list (i + 1) body_path 0 body
            in (j + 1, block_node "each" i body_path start_pos end_pos
                          [("body", JSON.ARRAY body_nodes)]) end
        | HolbuildProofIr.StepCases {start_pos, end_pos, cases} =>
            let
              val (j, case_nodes) =
                go_headed (i + 1) path HolbuildProofIr.PathCase 1 cases
            in (j + 1, block_node "cases" i path start_pos end_pos
                          [("cases", JSON.ARRAY (List.map JSON.ARRAY case_nodes))]) end
        | HolbuildProofIr.StepChoice {start_pos, end_pos, label, alternatives} =>
            let
              val (j, alt_nodes) =
                go_headed (i + 1) path HolbuildProofIr.PathAlternative 1 alternatives
            in (j + 1, block_node "choice" i path start_pos end_pos
                          [("label", str_json label),
                           ("alternatives", JSON.ARRAY (List.map JSON.ARRAY alt_nodes))]) end
        | HolbuildProofIr.StepRepeat {start_pos, end_pos, body} =>
            let
              val body_path = path @ [HolbuildProofIr.PathRepeat 0]
              val (j, body_nodes) = go_list (i + 1) body_path 0 body
            in (j + 1, block_node "repeat" i body_path start_pos end_pos
                          [("body", JSON.ARRAY body_nodes)]) end
        | HolbuildProofIr.StepTry {start_pos, end_pos, body} =>
            let
              val body_path = path @ [HolbuildProofIr.PathTry]
              val (j, body_nodes) = go_list (i + 1) body_path 0 body
            in (j + 1, block_node "try" i body_path start_pos end_pos
                          [("body", JSON.ARRAY body_nodes)]) end
  in
    JSON.ARRAY (#2 (go_list 0 [] 0 steps))
  end

(* Executable leaves in application order, for cache prefix hashing. *)
fun flatten {tactic_start, steps} =
  let
    fun leaf i path program start_pos end_pos =
      {index = i, path = path_text path, text = program,
       start = tactic_start + start_pos, stop = tactic_start + end_pos}
    fun go_list i path k steps =
      case steps of
          [] => (i, [])
        | step :: rest =>
            let
              val item_path = path @ [HolbuildProofIr.PathStep k]
              val (i', entries) = go_one i item_path step
              val (i'', rest_entries) = go_list i' path (k + 1) rest
            in (i'', entries @ rest_entries) end
    and go_one i path step =
      case step of
          HolbuildProofIr.StepTactic {start_pos, end_pos, program, ...} =>
            (i + 1, [leaf i path program start_pos end_pos])
        | HolbuildProofIr.StepList {start_pos, end_pos, program, ...} =>
            (i + 1, [leaf i path program start_pos end_pos])
        | HolbuildProofIr.StepSelect {body, ...} =>
            let val (j, entries) =
                  go_list (i + 1) (path @ [HolbuildProofIr.PathSelect]) 0 body
            in (j + 1, entries) end
        | HolbuildProofIr.StepEach {body, ...} =>
            let val (j, entries) =
                  go_list (i + 1) (path @ [HolbuildProofIr.PathEach 0]) 0 body
            in (j + 1, entries) end
        | HolbuildProofIr.StepCases {cases, ...} =>
            let
              fun loop _ j entries [] = (j, entries)
                | loop n j entries (body :: rest) =
                    let val (k, body_entries) =
                          go_list (j + 1) (path @ [HolbuildProofIr.PathCase n]) 0 body
                    in loop (n + 1) k (entries @ body_entries) rest end
              val (j, entries) = loop 1 (i + 1) [] cases
            in (j + 1, entries) end
        | HolbuildProofIr.StepChoice {alternatives, ...} =>
            let
              fun loop _ j entries [] = (j, entries)
                | loop n j entries (body :: rest) =
                    let val (k, body_entries) =
                          go_list (j + 1) (path @ [HolbuildProofIr.PathAlternative n]) 0 body
                    in loop (n + 1) k (entries @ body_entries) rest end
              val (j, entries) = loop 1 (i + 1) [] alternatives
            in (j + 1, entries) end
        | HolbuildProofIr.StepRepeat {body, ...} =>
            let val (j, entries) =
                  go_list (i + 1) (path @ [HolbuildProofIr.PathRepeat 0]) 0 body
            in (j + 1, entries) end
        | HolbuildProofIr.StepTry {body, ...} =>
            let val (j, entries) =
                  go_list (i + 1) (path @ [HolbuildProofIr.PathTry]) 0 body
            in (j + 1, entries) end
  in
    #2 (go_list 0 [] 0 steps)
  end

(* A structural plan node's span and readable label, found by its plan_json
   path for failures that are not attributed to a flattened leaf. *)
type node_span = {start : int, stop : int, kind : string, text : string}

fun node_label step =
  case step of
      HolbuildProofIr.StepTactic {program, ...} => program
    | HolbuildProofIr.StepList {program, ...} => program
    | HolbuildProofIr.StepEach _ => "each"
    | HolbuildProofIr.StepSelect {selector, mode, ...} =>
        "select " ^ HolbuildProofIr.selector_text selector ^ " " ^ mode_text mode
    | HolbuildProofIr.StepCases _ => "cases"
    | HolbuildProofIr.StepChoice {label, ...} => "choice " ^ label
    | HolbuildProofIr.StepRepeat _ => "repeat"
    | HolbuildProofIr.StepTry _ => "try"

fun nodes_of_plan {tactic_start, steps} =
  let
    fun node kind path start_pos end_pos text =
      (path_text path,
       {start = tactic_start + start_pos, stop = tactic_start + end_pos,
        kind = kind, text = text} : node_span)
    fun go_list i path k steps =
      case steps of
          [] => (i, [])
        | step :: rest =>
            let
              val item_path = path @ [HolbuildProofIr.PathStep k]
              val (i', entries) = go_one i item_path step
              val (i'', rest_entries) = go_list i' path (k + 1) rest
            in (i'', entries @ rest_entries) end
    and go_one i path step =
      case step of
          HolbuildProofIr.StepTactic {start_pos, end_pos, program, ...} =>
            (i + 1, [node "tactic" path start_pos end_pos program])
        | HolbuildProofIr.StepList {start_pos, end_pos, program, ...} =>
            (i + 1, [node "list-step" path start_pos end_pos program])
        | HolbuildProofIr.StepSelect {start_pos, end_pos, body, ...} =>
            let
              val select_path = path @ [HolbuildProofIr.PathSelect]
              val (j, entries) = go_list (i + 1) select_path 0 body
              val self = node "select" select_path start_pos end_pos (node_label step)
            in (j + 1, self :: entries) end
        | HolbuildProofIr.StepEach {start_pos, end_pos, body, ...} =>
            let
              val body_path = path @ [HolbuildProofIr.PathEach 0]
              val (j, entries) = go_list (i + 1) body_path 0 body
              val self = node "each" body_path start_pos end_pos (node_label step)
            in (j + 1, self :: entries) end
        | HolbuildProofIr.StepCases {start_pos, end_pos, cases, ...} =>
            let
              fun loop _ j entries [] = (j, entries)
                | loop n j entries (body :: rest) =
                    let val (k, body_entries) =
                          go_list (j + 1) (path @ [HolbuildProofIr.PathCase n]) 0 body
                    in loop (n + 1) k (entries @ body_entries) rest end
              val (j, entries) = loop 1 (i + 1) [] cases
              val self = node "cases" path start_pos end_pos (node_label step)
            in (j + 1, self :: entries) end
        | HolbuildProofIr.StepChoice {start_pos, end_pos, alternatives, ...} =>
            let
              fun loop _ j entries [] = (j, entries)
                | loop n j entries (body :: rest) =
                    let val (k, body_entries) =
                          go_list (j + 1) (path @ [HolbuildProofIr.PathAlternative n]) 0 body
                    in loop (n + 1) k (entries @ body_entries) rest end
              val (j, entries) = loop 1 (i + 1) [] alternatives
              val self = node "choice" path start_pos end_pos (node_label step)
            in (j + 1, self :: entries) end
        | HolbuildProofIr.StepRepeat {start_pos, end_pos, body, ...} =>
            let
              val body_path = path @ [HolbuildProofIr.PathRepeat 0]
              val (j, entries) = go_list (i + 1) body_path 0 body
              val self = node "repeat" body_path start_pos end_pos (node_label step)
            in (j + 1, self :: entries) end
        | HolbuildProofIr.StepTry {start_pos, end_pos, body, ...} =>
            let
              val body_path = path @ [HolbuildProofIr.PathTry]
              val (j, entries) = go_list (i + 1) body_path 0 body
              val self = node "try" body_path start_pos end_pos (node_label step)
            in (j + 1, self :: entries) end
  in
    #2 (go_list 0 [] 0 steps)
  end

fun node_span plan target =
  case List.find (fn (path, _) => path = target) (nodes_of_plan plan) of
      SOME (_, span) => SOME span
    | NONE => NONE

(* Pointer to the worker state before one leaf's tactic, attached to the
   script text it was positioned in. *)
type state_ref =
  {worker_state : string, theorem : string, step_index : int, text_hash : string}

(* Position a line and optional 1-based column in a script at the state
   before the nearest leaf of theorem's plan. The record carries everything
   the supervisor knows about the session and file: the script text, the
   theorem name, its tactic_start, the flattened plan leaves, the worker's
   state_ids in leaf order, the line and column, and the file's text hash. *)
fun position_state
  {text, theorem, tactic_start, leaves, state_ids, line, col, text_hash} =
  let
    val _ = tactic_start
    fun line_bounds l =
      if l < 1 then NONE
      else
        let
          val n = size text
          fun find i current start =
            if i >= n then
              if current = l then SOME (start, i - start) else NONE
            else if String.sub (text, i) = #"\n" then
              if current = l then SOME (start, i - start)
              else find (i + 1) (current + 1) (i + 1)
            else find (i + 1) current start
        in find 0 1 0 end
    fun line_position (line_start, line_len) col_opt =
      let
        fun clamp offset = Int.max (0, Int.min (line_len, offset))
        fun skip i = if i < line_len andalso Char.isSpace (String.sub (text, line_start + i))
                     then skip (i + 1) else i
        val offset = case col_opt of
                         SOME c => clamp (c - 1)
                       | NONE => skip 0
      in line_start + offset end
    fun pick_leaf pos =
      let
        fun distance (l : leaf) =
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
    fun nth_opt xs i =
      if i < 0 orelse i >= length xs then NONE else SOME (List.nth (xs, i))
  in
    case line_bounds line of
        NONE => NONE
      | SOME bounds =>
          (case pick_leaf (line_position bounds col) of
               NONE => NONE
             | SOME (flat_pos, l) =>
                 (case nth_opt state_ids flat_pos of
                      NONE => NONE
                    | SOME state_id =>
                        SOME {worker_state = state_id, theorem = theorem,
                              step_index = #index l, text_hash = text_hash}))
  end

(* Prefix hashes of the script text at each leaf's stop offset. *)
fun leaf_hashes (text, (leaves : leaf list)) =
  if List.exists (fn (l : leaf) => #stop l < 0 orelse #stop l > size text) leaves then []
  else
    let
      val positions = map #stop leaves
      val hashes = HolbuildHash.prefix_sha256s text positions
    in
      ListPair.zip (map #path leaves, hashes)
    end

type cache_entry =
  {file : string, theorem : string, start_key : string,
   file_hash : string, text_hash : string,
   status : string, leaf_hashes : (string * string) list,
   region_end : int, region_hash : string,
   fields : (string * JSON.value) list}

val cache : cache_entry list ref = ref []
val cache_limit = 256

(* A restarted or stopped file session has a fresh worker whose state ids
   restart from zero, so every cached answer for that file is stale. *)
fun clear_file file =
  cache := List.filter (fn e => #file e <> file) (!cache)

(* Keep cached proof facts across a worker restart, but drop the old
   worker's state_ids: they cannot be used with its replacement. *)
fun drop_worker_state file =
  cache := List.map
    (fn (e : cache_entry) =>
       if #file e = file then
         {file = #file e, theorem = #theorem e, start_key = #start_key e,
          file_hash = #file_hash e, text_hash = #text_hash e,
          status = #status e, leaf_hashes = #leaf_hashes e,
          region_end = #region_end e, region_hash = #region_hash e,
          fields = List.filter (fn (key, _) => key <> "state_ids") (#fields e)}
       else e) (!cache)

fun find_entry (file, theorem, start_key) =
  List.find (fn e => #file e = file andalso #theorem e = theorem
                  andalso #start_key e = start_key) (!cache)

(* How many current leaves' prefix hashes match the cached entry; the whole
   entry answers only when every leaf and the leaf count match. *)
fun lookup {file, theorem, start_key, text, leaves} =
  case find_entry (file, theorem, start_key) of
      NONE => {cached_steps = 0, answer = NONE}
    | SOME entry =>
        let
          val current = leaf_hashes (text, leaves)
          val stored = #leaf_hashes entry
          val n =
            List.length
              (List.filter (fn (path, hash) =>
                 case List.find (fn (p : string, _) => p = path) stored of
                     SOME (_, old) => hash = old
                   | NONE => false) current)
          val whole =
            n = List.length current andalso n = List.length stored andalso n > 0
        in
          {cached_steps = n,
           answer = if whole then SOME (#fields entry) else NONE}
        end

fun store {file, theorem, start_key, file_hash, text_hash, tactic_start, text, leaves, fields} =
  let
    val status =
      case List.find (fn (key, _) => key = "status") fields of
          SOME (_, JSON.STRING s) => s
        | _ => "not_checked"
    val region_end =
      List.foldl (fn (l, best) => Int.max (#stop l, best)) tactic_start leaves
    val region_hash =
      if region_end < 0 orelse region_end > size text then ""
      else (hd (HolbuildHash.prefix_sha256s text [region_end])) handle _ => ""
    val entry : cache_entry =
      {file = file, theorem = theorem, start_key = start_key,
       file_hash = file_hash, text_hash = text_hash,
       status = status, leaf_hashes = leaf_hashes (text, leaves),
       region_end = region_end, region_hash = region_hash, fields = fields}
    val kept = List.filter (fn e => not (#file e = file andalso #theorem e = theorem
                                         andalso #start_key e = start_key)) (!cache)
    val entries = entry :: kept
  in
    cache := (if List.length entries > cache_limit
              then List.take (entries, cache_limit) else entries)
  end

type checked_step = {file : string, theorem : string, step : int, ms : int, text_hash : string}

fun checked_steps () =
  List.concat
    (List.map
       (fn (e : cache_entry) =>
          case List.find (fn (key, _) => key = "per_step") (#fields e) of
              SOME (_, JSON.ARRAY items) =>
                List.mapPartial
                  (fn (JSON.OBJECT fields) =>
                     let
                       fun field key =
                         case List.find (fn (k, _) => k = key) fields of
                             SOME (_, v) => SOME v
                           | NONE => NONE
                       val index = case field "index" of SOME (JSON.INT n) => SOME (IntInf.toInt n) | _ => NONE
                       val ms = case field "ms" of SOME (JSON.INT n) => SOME (IntInf.toInt n) | _ => NONE
                     in
                       case (index, ms) of
                           (SOME i, SOME m) =>
                             SOME {file = #file e, theorem = #theorem e, step = i, ms = m,
                                   text_hash = #text_hash e}
                         | _ => NONE
                     end
                   | _ => NONE) items
            | _ => [])
       (!cache))

fun status_of {file, theorem, start_key, text} =
  case find_entry (file, theorem, start_key) of
      SOME entry =>
        let
          val end_pos = #region_end entry
          val stored = #region_hash entry
          fun current_hash () =
            if stored = "" orelse end_pos < 0 orelse end_pos > size text then NONE
            else (SOME (hd (HolbuildHash.prefix_sha256s text [end_pos]))) handle _ => NONE
        in
          case current_hash () of
              SOME h => if h = stored then SOME (#status entry) else NONE
            | NONE => NONE
        end
    | NONE => NONE

end
