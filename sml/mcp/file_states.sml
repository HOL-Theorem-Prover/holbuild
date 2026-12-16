(* Plan serialization and the content-keyed proof cache for the file tools
   (hol_check, hol_file_status, ...). The supervisor owns the session and
   the worker; this module is JSON-only and HOL-free.

   A plan is the analyser's raw proof-IR step list, positioned at its
   tactic_start in the script. plan_json turns it into the worker's tree
   (tactic/list leaves and select blocks); flatten lists the executable
   leaves for hashing. Cache entries are keyed by (file, theorem) and hold
   the prefix hash of the script up to each leaf's start, so an edit after
   the theorem keeps every step cached and an edit above it clears them. *)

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
        | _ => (i + 1, [])
  in
    #2 (go_list 0 [] 0 steps)
  end

(* Prefix hashes of the script text at each leaf's start offset. *)
fun leaf_hashes (text, (leaves : leaf list)) =
  if List.exists (fn (l : leaf) => #start l < 0 orelse #start l > size text) leaves then []
  else
    let
      val positions = map #start leaves
      val hashes = HolbuildHash.prefix_sha256s text positions
    in
      ListPair.zip (map #path leaves, hashes)
    end

type cache_entry =
  {file : string, theorem : string, file_hash : string, text_hash : string,
   status : string, leaf_hashes : (string * string) list,
   fields : (string * JSON.value) list}

val cache : cache_entry list ref = ref []
val cache_limit = 256

fun find_entry (file, theorem) =
  List.find (fn e => #file e = file andalso #theorem e = theorem) (!cache)

(* How many current leaves' prefix hashes match the cached entry; the whole
   entry answers only when every leaf and the leaf count match. *)
fun lookup {file, theorem, text, leaves} =
  case find_entry (file, theorem) of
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

fun store {file, theorem, file_hash, text_hash, text, leaves, fields} =
  let
    val status =
      case List.find (fn (key, _) => key = "status") fields of
          SOME (_, JSON.STRING s) => s
        | _ => "not_checked"
    val entry : cache_entry =
      {file = file, theorem = theorem, file_hash = file_hash, text_hash = text_hash,
       status = status, leaf_hashes = leaf_hashes (text, leaves), fields = fields}
    val kept = List.filter (fn e => not (#file e = file andalso #theorem e = theorem)) (!cache)
    val entries = entry :: kept
  in
    cache := (if List.length entries > cache_limit
              then List.take (entries, cache_limit) else entries)
  end

fun status_of {file, theorem, file_hash} =
  case find_entry (file, theorem) of
      SOME entry => if #file_hash entry = file_hash then SOME (#status entry) else NONE
    | NONE => NONE

end
