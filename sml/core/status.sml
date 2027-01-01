structure HolbuildStatus : sig
  type proof_exception = {origin_structure : string, origin_function : string, message : string}
  type proof_failure = {row : string, declaration_line : int option, hol_exception : proof_exception option, notes : HolbuildMismatchNotes.note list}
  type scan_summary = {reason : string, failures : proof_failure list, omitted : int}
  type debug_artifacts = {
    log : string option, scan : scan_summary option, primary_failure : proof_failure option}
  type failure = {message : string, artifacts : debug_artifacts,
                  confirmed : {kind : string, source_file : string option} option}
  type declaration_timing = {start : int, boundary : int, elapsed_us : LargeInt.int, finished : bool,
                           cpu : (LargeInt.int * LargeInt.int) option}
  type node_identity = {key: string, label: string, source_path: string}
  datatype outcome = Built | Restored | RestoredRemote | UpToDate
  type t
  datatype verbosity = Normal | Quiet | Verbose
  val cache_trace: string -> unit
  val cache_trace_enabled: unit -> bool
  val clear_to_eol: string
  val combined_failure_kind: string list -> string -> debug_artifacts -> string
  val command_failure: (string * failure -> unit) ref
  val command_outcome: (outcome -> unit) ref
  val count_project_work: unit -> unit
  val create: {jobs: int, total: int} -> t
  val debug_artifacts_empty: debug_artifacts -> bool
  val emit_json: string -> string list -> unit
  val error: failure -> unit
  val fail: t -> node_identity -> failure -> unit
  val failure_brief: string -> string
  val failure_error: string -> string
  val failure_kind: failure -> string
  val failure_printed: unit -> bool
  val find_substring: string -> string -> int option
  val finish: t -> unit
  val finish_node: t -> node_identity -> outcome -> bool -> unit
  val finish_published_node: t -> node_identity -> unit
  val show_build_attempts: t -> bool
  val build_attempt: t -> node_identity ->
    {generation: int, phase: string, timestamp_ms: LargeInt.int, duration_ms: LargeInt.int option,
     detail: string option, active: bool option} -> unit
  val first_some: ('a -> 'b option) -> 'a list -> 'b option
  val forget_carried_outcomes: unit -> unit
  val inferred_failure: string -> debug_artifacts -> failure
  val json_bool_field: string -> bool -> string
  val json_escape: string -> string
  val json_fields: string list -> string
  val json_int_field: string -> int -> string
  val json_mode: unit -> bool
  val json_object_field: string -> string list -> string
  val json_optional_field: ('a -> 'b -> 'c) -> 'a -> 'b option -> 'c list
  val json_optional_int_field: string -> int option -> string list
  val json_optional_string_field: string -> string option -> string list
  val json_string_field: string -> string -> string
  val local_failure_kind: {tactic_timed_out : bool, message : string} -> string
  val edit_check_timing: string -> LargeInt.int -> unit
  val edit_check_timed: string -> (unit -> 'a) -> 'a
  val message_stderr: string -> unit
  val message_stdout: string -> unit
  val no_debug_artifacts: debug_artifacts
  val preparation_declarations: {generation : string, prefix_complete : bool} ->
    ('a -> declaration_timing * bool) -> 'a list -> unit
  val preparation_record: string -> (unit -> string list) -> unit
  val project_work: int ref
  val quiet_mode: unit -> bool
  val report_remote_failure: node_identity -> failure -> unit
  val reporting_finished_only: (unit -> 'a) -> 'a
  val replace_invalid_utf8: string -> string
  val enable_build_failure_notes: unit -> unit
  val build_failure_notes: unit -> bool
  val collect_failure_notes: unit -> bool
  val retain_debug_artifacts: unit -> bool
  val set_json_mode: bool -> unit
  val set_retain_debug_artifacts: bool -> unit
  val set_verbosity: verbosity -> unit
  val set_waiting_for_memory: string option -> unit
  val skip: t -> node_identity -> string -> unit
  val scan_failure_fields : proof_failure -> string list
  val scan_failure_with_notes : int ref -> proof_failure -> string list
  val with_note_limit : (int ref -> string) -> string
  val scan_summary_with_notes : int ref -> proof_failure option -> scan_summary option -> string list
  val limit_scan_summary : int -> scan_summary -> scan_summary
  val scan_summary_text : scan_summary option -> string
  val scan_log_text : Position.int -> scan_summary option -> string
  val scan_log_summary : string -> string -> scan_summary option option
  val source_location_from_lines: string list -> {file: string, line: int} option
  val start_node: t -> node_identity -> unit
  val suppressing_failures: (unit -> 'a) -> 'a
  val theorem_from_lines: string list -> string option
  val unclosed_delimiter_excerpt_prefix: string
  val unclosed_delimiter_note_prefix: string
  val verbose_mode: unit -> bool
  val verbosity: unit -> verbosity
  val without_source_excerpts: string -> string
end =
struct

(* RestoredRemote is a restore whose entry this process copied from the remote
   cache; it counts towards from_cache as well. *)
datatype outcome = Built | UpToDate | Restored | RestoredRemote

val command_outcome = ref (fn (_ : outcome) => ())
type proof_exception = {origin_structure : string, origin_function : string, message : string}
type proof_failure = {row : string, declaration_line : int option, hol_exception : proof_exception option, notes : HolbuildMismatchNotes.note list}
type scan_summary = {reason : string, failures : proof_failure list, omitted : int}
type debug_artifacts = {
    log : string option, scan : scan_summary option, primary_failure : proof_failure option}
type failure = {message : string, artifacts : debug_artifacts,
                confirmed : {kind : string, source_file : string option} option}

val command_failure = ref (fn (_ : string, _ : failure) => ())

type node_identity = {key : string, label : string, source_path : string}

type active_node = {identity : node_identity, started_at : Time.time,
                    thread : Thread.thread, waiting : bool}

type t = {
  enabled : bool,
  total : int,
  jobs : int,
  width : int option ref,
  width_checked_at : Time.time ref,
  finished : int ref,
  built : int ref,
  up_to_date : int ref,
  restored : int ref,
  restored_remote : int ref,
  active : active_node list ref,
  started_at : Time.time,
  ended : bool ref,
  failed : bool ref,
  mutex : Mutex.mutex
}

val current_status : t option ref = ref NONE
val json_mode_ref = ref false
datatype verbosity = Quiet | Normal | Verbose

val verbosity_ref = ref Normal
val retain_debug_artifacts_ref = ref false
val build_failure_notes_ref = ref false
val json_mutex = Mutex.mutex ()

val no_debug_artifacts : debug_artifacts = {log = NONE, scan = NONE, primary_failure = NONE}
fun inferred_failure message artifacts : failure = {message = message, artifacts = artifacts, confirmed = NONE}

val clear_to_eol = "\027[0K"

fun set_json_mode enabled = json_mode_ref := enabled
fun json_mode () = !json_mode_ref
fun set_verbosity verbosity = verbosity_ref := verbosity
fun verbosity () = !verbosity_ref
fun verbose_mode () = verbosity () = Verbose
fun quiet_mode () = verbosity () = Quiet
fun set_retain_debug_artifacts enabled = retain_debug_artifacts_ref := enabled
fun retain_debug_artifacts () = !retain_debug_artifacts_ref
fun enable_build_failure_notes () = build_failure_notes_ref := not (json_mode ())
fun build_failure_notes () = !build_failure_notes_ref
fun collect_failure_notes () = build_failure_notes () orelse HolbuildMismatchReport.enabled ()

(* After a failed remote batch, a restore miss for an unfinished node is not a new failure. *)
val finished_only_ref = ref false
fun finished_only () = !finished_only_ref
fun reporting_finished_only f =
  let val previous = !finished_only_ref
  in
    finished_only_ref := true;
    (f () before finished_only_ref := previous)
    handle e => (finished_only_ref := previous; raise e)
  end

(* A restore that can resubmit delays starts until nodes finish. Carry their outcomes into
   the next pass so they count there without duplicate events. *)
val suppress_failures_ref = ref false
val no_carried_outcomes : (string, outcome) Binarymap.dict = Binarymap.mkDict String.compare
val carried_outcomes = ref no_carried_outcomes
fun forget_carried_outcomes () = carried_outcomes := no_carried_outcomes
fun carried key = Option.isSome (Binarymap.peek (!carried_outcomes, key))
fun suppressing_failures f =
  let val previous = !suppress_failures_ref
  in
    suppress_failures_ref := true;
    (f () before suppress_failures_ref := previous)
    handle e => (suppress_failures_ref := previous; raise e)
  end
fun failures_suppressed () = finished_only () orelse !suppress_failures_ref

fun hex_digit n =
  String.sub("0123456789abcdef", n)

fun unicode_escape code =
  String.implode [#"\\", #"u", #"0", #"0", hex_digit (code div 16), hex_digit (code mod 16)]

(* Diagnostic output can contain arbitrary bytes. Keep valid UTF-8 runs intact. *)
fun replace_invalid_utf8 text =
  let
    val n = size text
    fun byte i = Char.ord (String.sub (text, i))
    fun in_range i lo hi =
      i < n andalso (let val b = byte i in lo <= b andalso b <= hi end)
    fun continuation i = in_range i 0x80 0xBF
    fun width i =
      let val lead = byte i
      in
        if lead < 0x80 then 1
        else if lead < 0xC2 then 0
        else if lead < 0xE0 then
          if continuation (i + 1) then 2 else 0
        else if lead < 0xF0 then
          if in_range (i + 1) (if lead = 0xE0 then 0xA0 else 0x80)
                               (if lead = 0xED then 0x9F else 0xBF)
             andalso continuation (i + 2) then 3 else 0
        else if lead <= 0xF4 then
          if in_range (i + 1) (if lead = 0xF0 then 0x90 else 0x80)
                               (if lead = 0xF4 then 0x8F else 0xBF)
             andalso continuation (i + 2) andalso continuation (i + 3) then 4 else 0
        else 0
      end
    fun scan start i parts =
      if i = n then
        if start = 0 then text
        else String.concat (rev (String.extract (text, start, NONE) :: parts))
      else
        case width i of
            0 => scan (i + 1) (i + 1) ("\239\191\189" :: String.substring (text, start, i - start) :: parts)
          | len => scan start (i + len) parts
  in
    scan 0 0 []
  end

fun json_escape s =
  String.translate
    (fn #"\\" => "\\\\"
      | #"\"" => "\\\""
      | #"\n" => "\\n"
      | #"\r" => "\\r"
      | #"\t" => "\\t"
      | #"\b" => "\\b"
      | #"\f" => "\\f"
      | #"\127" => "\\u007f"
      | c => if Char.ord c < 32 then unicode_escape (Char.ord c) else String.str c)
    (replace_invalid_utf8 s)

fun json_string_field name value =
  "\"" ^ name ^ "\":\"" ^ json_escape value ^ "\""

fun json_int_field name value =
  "\"" ^ name ^ "\":" ^ Int.toString value

fun json_bool_field name value =
  "\"" ^ name ^ "\":" ^ (if value then "true" else "false")

fun json_object_field name fields =
  "\"" ^ name ^ "\":{" ^ String.concatWith "," fields ^ "}"

fun json_optional_field format name value =
  case value of
      NONE => []
    | SOME field => [format name field]

val json_optional_string_field = json_optional_field json_string_field
val json_optional_int_field = json_optional_field json_int_field
val json_optional_bool_field = json_optional_field json_bool_field

fun json_debug_artifacts_fields ({log, ...} : debug_artifacts) =
  let val fields = json_optional_string_field "log" log
  in if null fields then [] else [json_object_field "debug_artifacts" fields] end

fun debug_artifacts_empty ({log, scan, primary_failure} : debug_artifacts) =
  not (isSome log orelse isSome scan orelse isSome primary_failure)

fun short_hash text = String.substring(HolbuildHash.string_sha256 text, 0, 12)

fun json_node_key key label = label ^ "#" ^ short_hash key

fun json_node_package_source key =
  case String.fields (fn c => c = #"\000") key of
      [package, source, _] => SOME {package = package, source = source}
    | _ => NONE

fun json_node_metadata key =
  case json_node_package_source key of
      SOME {package, source} =>
        json_optional_string_field "package" (SOME package) @
        json_optional_string_field "source" (SOME source)
    | NONE => []

fun json_node_source key = Option.map #source (json_node_package_source key)

fun json_node_fields ({key, label, source_path} : node_identity) =
  [json_string_field "key" (json_node_key key label),
   json_string_field "target" label] @
  json_node_metadata key @
  [json_string_field "source_path" source_path]

fun find_substring needle haystack =
  let
    val n = size needle
    val h = size haystack
    fun at i = i + n <= h andalso String.substring(haystack, i, n) = needle
    fun loop i = if i + n > h then NONE else if at i then SOME i else loop (i + 1)
  in
    if n = 0 then NONE else loop 0
  end

fun parse_decimal_prefix text start =
  let
    val n = size text
    fun scan i =
      if i < n andalso Char.isDigit (String.sub(text, i)) then scan (i + 1) else i
    val stop = scan start
  in
    if stop = start then NONE
    else Int.fromString (String.substring(text, start, stop - start))
  end

fun first_some f values =
  case values of
      [] => NONE
    | x :: xs =>
        case f x of
            SOME y => SOME y
          | NONE => first_some f xs

fun line_after prefix line =
  if String.isPrefix prefix line then SOME (String.extract(line, size prefix, NONE)) else NONE

fun first_line_after prefix lines = first_some (line_after prefix) lines

fun take_before marker text =
  case find_substring marker text of
      NONE => text
    | SOME i => String.substring(text, 0, i)

fun remote_failure_kind_after marker line =
  case find_substring marker line of
      NONE => NONE
    | SOME i =>
        let val kind = String.extract (line, i + size marker, NONE)
        in if kind = "" then NONE else SOME kind end

fun remote_failure_kind message =
  let
    val line = case String.fields (fn c => c = #"\n") message of
                   first :: _ => first
                 | [] => ""
    val failed_marker = " failed on a remote worker: "
    val log_marker = "could not fetch the failed theory's build log: "
  in
    case remote_failure_kind_after failed_marker line of
        SOME kind => SOME kind
      | NONE =>
          case remote_failure_kind_after log_marker line of
              NONE => NONE
            | SOME detail =>
                (case find_substring " (" detail of
                     NONE => NONE
                   | SOME i =>
                       if String.isSuffix ")" detail andalso i + 3 < size detail then
                         SOME (String.substring (detail, i + 2, size detail - i - 3))
                       else NONE)
  end

val unclosed_delimiter_note_prefix = "note: unclosed '"
val unclosed_delimiter_excerpt_prefix = "  | "

fun numbered_source_row line =
  if String.isPrefix "  " line orelse String.isPrefix "> " line then
    let
      val row = Substring.dropl (fn c => c = #" ") (Substring.extract (line, 2, NONE))
      val (number, rest) = Substring.splitl Char.isDigit row
    in
      Substring.size number > 0 andalso Substring.isPrefix " | " rest
    end
  else false

(* Source excerpts can contain text that looks like failure metadata. *)
fun without_source_excerpts detail =
  let
    fun keep (line :: excerpt :: rest) acc =
          if String.isPrefix unclosed_delimiter_note_prefix line andalso
             String.isPrefix unclosed_delimiter_excerpt_prefix excerpt
          then keep rest acc
          else keep (excerpt :: rest) (if numbered_source_row line then acc else line :: acc)
      | keep [line] acc = rev (if numbered_source_row line then acc else line :: acc)
      | keep [] acc = rev acc
  in
    if String.isSubstring " | " detail then
      String.concatWith "\n" (keep (String.fields (fn c => c = #"\n") detail) [])
    else detail
  end

val scan_failure_marker = "holbuild scanned failure: "
val scan_omitted_marker = "holbuild scanned failures omitted: "
val scan_stop_marker = "holbuild failure scan stopped: "
val scan_prefix_marker = "holbuild first scan log bytes: "

fun classify_local_failure infer_timeout ({scan, ...} : debug_artifacts) message =
  if isSome scan then SOME "proof_failure"
  else if infer_timeout andalso String.isSubstring "tactic timed out" message then SOME "tactic_timeout"
  else if String.isSubstring "termination condition goal" message orelse
          String.isSubstring "\ntermination: " message orelse String.isPrefix "termination: " message then
    SOME "termination_failure"
  else if String.isSubstring "HOL source parse error" message orelse
          String.isSubstring ": parse error:" message then
    SOME "parse_error"
  else if String.isSubstring "static error:" message orelse String.isSubstring ": error:" message then
    SOME "type_error"
  else if String.isSubstring "failed tactic top input goal:" message orelse
          String.isSubstring "\nfragment: " message orelse
          String.isSubstring "\nplan position: " message then
    SOME "proof_failure"
  else if String.isSubstring "Preterm.type-analysis" message then
    SOME "type_error"
  else if String.isSubstring "child failure:" message orelse
          String.isSubstring "child log:" message orelse
          String.isSubstring "Couldn't load HOL base-state" message orelse
          String.isSubstring "Uncaught exception" message then
    SOME "child_failure"
  else NONE

fun classify_failure artifacts message =
  case classify_local_failure true artifacts message of
      SOME kind => kind
    | NONE => Option.getOpt (remote_failure_kind message, "unknown")

fun local_failure_kind {tactic_timed_out, message} =
  if tactic_timed_out then "tactic_timeout"
  else Option.getOpt (classify_local_failure false no_debug_artifacts (without_source_excerpts message), "unknown")

fun combined_failure_kind confirmed message artifacts =
  let
    val inferred = classify_failure artifacts (without_source_excerpts message)
    val kinds = inferred :: confirmed
    val precedence = ["tactic_timeout", "termination_failure", "parse_error",
                      "type_error", "proof_failure", "child_failure"]
  in
    case List.find (fn kind => List.exists (fn candidate => candidate = kind) kinds) precedence of
        SOME kind => kind
      | NONE => Option.getOpt (List.find (fn kind => kind <> "unknown") kinds, "unknown")
  end

fun failure_kind ({confirmed = SOME {kind, ...}, ...} : failure) = kind
  | failure_kind {message, artifacts, ...} = classify_failure artifacts (without_source_excerpts message)

fun theorem_from_lines lines =
  Option.map (fn text => take_before " (line " text)
             (first_line_after "theorem: " lines)

fun plan_position_from_lines lines = first_line_after "plan position: " lines

fun input_goal_count_from_lines lines =
  Option.mapPartial (fn text => parse_decimal_prefix text 0)
                    (first_line_after "failed tactic input goals: " lines)

val top_goal_preview_prefix = "top goal truncated; showing first "

fun top_goal_truncated message =
  if String.isSubstring top_goal_preview_prefix message then SOME true else NONE

fun top_goal_preview_bytes message =
  case find_substring top_goal_preview_prefix message of
      NONE => NONE
    | SOME i => parse_decimal_prefix message (i + size top_goal_preview_prefix)

fun json_evidence_limit_fields message =
  case top_goal_truncated message of
      SOME true =>
        json_optional_int_field "top_goal_preview_bytes" (top_goal_preview_bytes message) @
        [json_string_field "evidence_mode" "preview_only"]
    | _ => []

fun source_location_from_line line =
  case line_after "source: " line of
      NONE => NONE
    | SOME rest =>
        let
          val n = size rest
          fun scan i =
            if i >= n then NONE
            else if String.sub(rest, i) = #":" then
              case parse_decimal_prefix rest (i + 1) of
                  SOME line_no => SOME {file = String.substring(rest, 0, i), line = line_no}
                | NONE => scan (i + 1)
            else scan (i + 1)
        in
          scan 0
        end

fun source_location_from_lines lines = first_some source_location_from_line lines

fun proof_metadata_fields ({declaration_line, hol_exception, ...} : proof_failure) =
  json_optional_int_field "declaration_line" declaration_line @
  (case hol_exception of
       SOME {origin_structure, origin_function, message} =>
         ["\"exception\":{" ^ String.concatWith ","
            [json_string_field "origin_structure" origin_structure,
             json_string_field "origin_function" origin_function,
             json_string_field "message" message] ^ "}"]
     | NONE => [])

fun note_object ({kind, text, sibling_index, sibling_count, slice_sha256} : HolbuildMismatchNotes.note) =
  "{" ^ String.concatWith ","
    [json_string_field "kind" kind, json_string_field "text" text,
     json_int_field "sibling_index" sibling_index, json_int_field "sibling_count" sibling_count,
     json_string_field "slice_sha256" slice_sha256] ^ "}"

(* Charge the actual escaped bytes, including the field delimiter. Once a
   note doesn't fit the rest of the line must lose their notes too. *)
fun note_fields room [] = []
  | note_fields room notes =
      if !room <= 0 then [] else
      let
        val prefix = "\"notes\":["
        fun fill [] kept = kept
          | fill (note :: rest) kept =
              let
                val encoded = note_object note
                val charge = size encoded + (if null kept then size prefix + 2 else 1)
              in
                if charge > !room then (room := 0; kept)
                else (room := !room - charge; fill rest (encoded :: kept))
              end
      in
        case fill notes [] of
            [] => []
          | encoded => [prefix ^ String.concatWith "," (rev encoded) ^ "]"]
      end

fun with_note_limit render =
  let
    val plain = render (ref 0)
    val room = 67108864 - size plain - 1
  in if room <= 0 orelse not (HolbuildMismatchReport.enabled ()) then plain else render (ref room) end

fun scan_failure_fields (failure as {row, ...} : proof_failure) =
  let
    val quote = fn text => "\"" ^ json_escape text ^ "\""
    fun int name text =
      case LargeInt.fromString text of SOME n => ["\"" ^ name ^ "\":" ^ LargeInt.toString n] | NONE => []
  in
    case List.mapPartial String.fromString (String.fields (fn c => c = #"\t") row) of
        file :: line :: column :: name :: decl :: left :: right :: tactic :: error :: goals :: at :: elapsed :: assumptions =>
          [json_string_field "source_file" file,
           json_string_field "theorem" name, json_string_field "tactic" tactic,
           json_string_field "error" error, json_string_field "goal_log" goals,
           "\"assumed\":[" ^ String.concatWith "," (map quote assumptions) ^ "]"] @
          int "source_line" line @ int "source_column" column @ int "declaration_start" decl @
          int "tactic_start" left @ int "tactic_end" right @ int "timestamp_us" at @ int "elapsed_us" elapsed @
          proof_metadata_fields failure
      | _ => []
  end

(* Preserve whole records and leave the actual reason and omission count intact. *)
fun limit_scan_summary limit ({reason, failures, omitted} : scan_summary) =
  let
    fun keep _ kept [] = {reason = reason, failures = rev kept, omitted = omitted}
      | keep room kept (remaining as failure :: rest) =
          let val bytes = size scan_failure_marker + size (#row failure) + 1 +
                List.foldl (fn (field, n) => n + size field + 1) 0 (proof_metadata_fields failure)
          in
            if bytes <= room then keep (room - bytes) (failure :: kept) rest
            else {reason = reason, failures = rev kept, omitted = omitted + length remaining}
          end
  in keep limit [] failures end

fun scan_failure_with_notes room (failure : proof_failure) =
  scan_failure_fields failure @ note_fields room (#notes failure)

fun scan_summary_with_notes room primary summary =
  let
    val budget = if isSome summary then ref (Int.min (!room, 32768)) else room
    val first = case primary of
        NONE => []
      | SOME failure => [json_object_field "proof_failure" (scan_failure_with_notes budget failure)]
    fun record row =
      case scan_failure_with_notes budget row of
          [] => NONE
        | fields => SOME ("{" ^ String.concatWith "," fields ^ "}")
  in
    case summary of
        NONE => first
      | SOME ({reason, failures, omitted} : scan_summary) =>
          first @ [json_string_field "scan_stop" reason,
                   "\"additional_failures\":[" ^ String.concatWith "," (List.mapPartial record failures) ^ "]"] @
          (if omitted = 0 then [] else [json_int_field "additional_failures_omitted" omitted])
  end

fun scan_summary_text_with notes NONE = ""
  | scan_summary_text_with notes (SOME ({reason, failures, omitted} : scan_summary)) =
      String.concat (map (fn failure as {row, ...} => scan_failure_marker ^ row ^ "\n" ^ notes failure) failures) ^
      (if omitted = 0 then "" else scan_omitted_marker ^ Int.toString omitted ^ "\n") ^
      scan_stop_marker ^ reason ^ "\n"

fun scan_summary_text summary = scan_summary_text_with (fn _ => "") summary

fun scan_log_text bytes summary =
  scan_prefix_marker ^ Position.toString bytes ^ "\n" ^ scan_summary_text summary

fun scan_log_summary source text =
  let
    fun payload prefix line =
      if String.isPrefix prefix line then SOME (String.extract (line, size prefix, NONE)) else NONE
    fun failure original =
      let val row = case String.fields (fn c => c = #"\t") original of
                        _ :: fields => String.concatWith "\t" (String.toString source :: fields)
                      | [] => original
      in {row = row, declaration_line = NONE, hol_exception = NONE, notes = []} end
    fun read rows omitted [] = NONE
      | read rows omitted (line :: rest) =
          case payload scan_stop_marker line of
              SOME reason => SOME {reason = reason, failures = rev rows, omitted = omitted}
            | NONE =>
                (case payload scan_omitted_marker line of
                     SOME count => Option.mapPartial (fn n => read rows n rest) (Int.fromString count)
                   | NONE => Option.mapPartial (fn row => read (failure row :: rows) omitted rest)
                               (payload scan_failure_marker line))
  in
    case String.fields (fn c => c = #"\n") text of
        "" :: line :: rest =>
          if String.isPrefix scan_prefix_marker line then SOME (read [] 0 rest) else NONE
      | _ => NONE
  end

fun json_failure_fields room _ ({confirmed = SOME {kind, source_file}, ...} : failure) =
      [json_string_field "kind" kind] @
      json_optional_string_field "source_file" source_file
  | json_failure_fields room source_override {message, artifacts, ...} =
  let
    val message = without_source_excerpts message
    val lines = String.fields (fn c => c = #"\n") message
    val source_location = source_location_from_lines lines
    val source_file =
      case source_override of
          SOME source => SOME source
        | NONE => Option.map #file source_location
    val source_line = Option.map #line source_location
  in
    [json_string_field "kind" (classify_failure artifacts message)] @
    json_optional_string_field "theorem" (theorem_from_lines lines) @
    json_optional_string_field "source_file" source_file @
    json_optional_int_field "source_line" source_line @
    json_optional_string_field "plan_position" (plan_position_from_lines lines) @
    json_optional_int_field "input_goal_count" (input_goal_count_from_lines lines) @
    json_optional_bool_field "top_goal_truncated" (top_goal_truncated message) @
    json_evidence_limit_fields message @ scan_summary_with_notes room NONE (#scan artifacts)
  end

fun utf8_prefix limit text =
  if size text <= limit then text
  else
    let
      fun boundary 0 = 0
        | boundary i =
            let val byte = Char.ord (String.sub (text, i))
            in if 0x80 <= byte andalso byte <= 0xBF then boundary (i - 1) else i end
    in
      String.substring (text, 0, boundary limit)
    end

fun failure_error message =
  let
    val lines = String.fields (fn c => c = #"\n") message
    fun until_blank [] = []
      | until_blank (line :: rest) = if line = "" then [] else line :: until_blank rest
    fun child_failure [] = []
      | child_failure (line :: rest) = if line = "child failure:" then until_blank rest else child_failure rest
    val text =
      case child_failure lines of
          [] => Option.getOpt (List.find (String.isSubstring "error:") lines, hd lines)
        | excerpt => String.concatWith " " excerpt
  in
    if size text > 300 then utf8_prefix 297 text ^ "..." else text
  end

fun failure_brief message =
  let
    val lines = String.fields (fn c => c = #"\n") message
    val error = failure_error message
  in
    hd lines ^
    (case first_line_after "theorem: " lines of
         SOME theorem => if String.isPrefix "theorem: " (hd lines) then "" else ": theorem " ^ theorem
       | NONE => "") ^
    (if error = hd lines then "" else ": " ^ error) ^
    " (full diagnostic above)"
  end

fun json_fields fields = "{" ^ String.concatWith "," fields ^ "}\n"

fun attempt_record prefix event fields =
  case OS.Process.getEnv "HOLBUILD_REMOTE_PREPARATION_TRACE" of
      NONE => ()
    | SOME attempt =>
        let
          val line = prefix ^
            json_fields (json_string_field "event" event :: json_string_field "attempt" attempt :: fields ())
        in
          ignore (Posix.IO.writeVec (Posix.FileSys.stderr, Word8VectorSlice.full (Byte.stringToBytes line)))
        end handle OS.SysErr _ => ()

val preparation_record = attempt_record "holbuild-preparation-v1 "

fun edit_check_timing event start =
  attempt_record "holbuild-edit-timing-v1 " event (fn () =>
    ["\"start_us\":" ^ LargeInt.toString start,
     "\"end_us\":" ^ LargeInt.toString (Time.toMicroseconds (Time.now ()))])

fun edit_check_timed event f =
  let
    val start = Time.toMicroseconds (Time.now ())
    fun record () = edit_check_timing event start
  in
    (f () before record ()) handle e => (record (); raise e)
  end

type declaration_timing = {start : int, boundary : int, elapsed_us : LargeInt.int, finished : bool,
                           cpu : (LargeInt.int * LargeInt.int) option}

fun preparation_declarations {generation, prefix_complete} timing declarations =
  if not (isSome (OS.Process.getEnv "HOLBUILD_REMOTE_PREPARATION_TRACE")) then ()
  else
    let
      val now = Time.toMicroseconds (Time.now ())
      fun record event fields = preparation_record event (fn () => json_string_field "generation" generation :: fields ())
      fun json ({start, boundary, elapsed_us, finished, ...} : declaration_timing, kept) =
        "{" ^ String.concatWith "," [json_int_field "start" start, json_int_field "end" boundary,
          "\"elapsed_us\":" ^ LargeInt.toString (LargeInt.max (0, elapsed_us)),
          json_bool_field "finished" finished, json_bool_field "kept" kept] ^ "}"
      fun emit offset rows = record "declarations" (fn () =>
        [json_int_field "offset" offset, "\"rows\":[" ^ String.concatWith "," (rev rows) ^ "]"])
      fun chunks _ [] [] _ = ()
        | chunks offset [] rows _ = emit offset rows
        | chunks offset remaining rows 24 = (emit offset rows; chunks (offset + 24) remaining [] 0)
        | chunks offset (d :: rest) rows n = chunks offset rest (json (timing d) :: rows) (n + 1)
    in
      chunks 0 declarations [] 0;
      record "checked" (fn () => ["\"at_us\":" ^ LargeInt.toString now,
        json_int_field "declarations" (length declarations), json_bool_field "prefix_complete" prefix_complete])
    end

fun emit_with_notes event fields =
  (Mutex.lock json_mutex;
   (let val line = with_note_limit (fn room =>
          String.concat ["{", String.concatWith "," (json_string_field "event" event :: fields room), "}"]) ^ "\n"
    in
      HolbuildBoundedOutput.text (TextIO.stdOut, line);
      TextIO.flushOut TextIO.stdOut
    end)
   before Mutex.unlock json_mutex)
  handle e => (Mutex.unlock json_mutex; raise e)

fun emit_json event fields = emit_with_notes event (fn _ => fields)

fun json_message stream_name text =
  emit_json "message"
    [json_string_field "stream" stream_name,
     json_string_field "message" text]

fun error (failure as {message, artifacts, ...} : failure) =
  emit_with_notes "error"
    (fn room => [json_string_field "message" (message ^ scan_summary_text (#scan artifacts)),
      json_object_field "failure" (json_failure_fields room NONE failure)] @
     json_debug_artifacts_fields artifacts)

fun env_truthy s = s = "1" orelse s = "true" orelse s = "yes" orelse s = "on"
fun env_falsey s = s = "0" orelse s = "false" orelse s = "no" orelse s = "off"

fun env_status () =
  case OS.Process.getEnv "HOLBUILD_STATUS" of
      NONE => NONE
    | SOME s =>
        let val lower = String.map Char.toLower s
        in
          if env_truthy lower then SOME true
          else if env_falsey lower then SOME false
          else NONE
        end

fun ansi_stdout () = terminal_primitives.strmIsTTY TextIO.stdOut andalso terminal_primitives.TERM_isANSI ()

fun enabled_by_default () =
  if json_mode () then false
  else
    case env_status () of
        SOME b => b
      | NONE => ansi_stdout ()

fun positive_int s =
  case Int.fromString s of
      SOME n => if n > 0 then SOME n else NONE
    | NONE => NONE

fun shell_output command =
  let
    val proc = Unix.execute ("/bin/sh", ["-c", command])
    val output = TextIO.inputAll (Unix.textInstreamOf proc)
  in
    if OS.Process.isSuccess (Unix.reap proc) then SOME output else NONE
  end
  handle OS.SysErr _ => NONE

fun first_positive_int text =
  let
    fun first words =
      case words of
          [] => NONE
        | word :: rest =>
            (case positive_int word of
                 SOME n => SOME n
               | NONE => first rest)
  in
    first (String.tokens Char.isSpace text)
  end

fun stty_width () =
  Option.mapPartial first_positive_int
    (shell_output "stty size < /dev/tty 2>/dev/null | awk '{print $2}'")

fun tput_width () =
  Option.mapPartial first_positive_int (shell_output "tput cols 2>/dev/null")

fun env_width () = Option.mapPartial positive_int (OS.Process.getEnv "COLUMNS")

fun terminal_width () =
  if terminal_primitives.strmIsTTY TextIO.stdOut then
    case stty_width () of
        SOME width => SOME width
      | NONE => (case tput_width () of SOME width => SOME width | NONE => env_width ())
  else
    env_width ()

fun outcome_text Built = "built"
  | outcome_text UpToDate = "is up to date"
  | outcome_text Restored = "restored from cache"
  | outcome_text RestoredRemote = "restored from cache"

(* Theories this process built or restored, and heaps it exported: the work
   that leaves residue in a project, towards its next automatic GC. *)
val project_work = ref 0
val project_work_lock = Mutex.mutex ()

fun count_project_work () =
  (Mutex.lock project_work_lock; project_work := !project_work + 1; Mutex.unlock project_work_lock)

fun tally ({built, up_to_date, restored, restored_remote, ...} : t) outcome =
  case outcome of
      Built => built := !built + 1
    | UpToDate => up_to_date := !up_to_date + 1
    | Restored => restored := !restored + 1
    | RestoredRemote => (restored := !restored + 1; restored_remote := !restored_remote + 1)

fun count_outcome status outcome =
  (!command_outcome outcome;
   tally status outcome;
   case outcome of
       UpToDate => ()
     | _ => count_project_work ())

fun elapsed ({started_at, ...} : t) = Time.-(Time.now (), started_at)

fun elapsed_seconds_text status = Real.fmt (StringCvt.FIX (SOME 3)) (Time.toReal (elapsed status)) ^ "s"

fun elapsed_ms status = Real.round (Time.toReal (elapsed status) * 1000.0)

fun remove_active key (active : active_node list) =
  List.filter (fn {identity, ...} => #key identity <> key) active

fun find_active key (active : active_node list) =
  List.find (fn {identity, ...} => #key identity = key) active

fun active_labels active =
  map (fn {identity = {label, ...}, waiting, ...} =>
    if waiting then label ^ " (waiting for memory)" else label) active

fun active_elapsed_text NONE = ""
  | active_elapsed_text (SOME {started_at, ...}) =
      " in " ^ Real.fmt (StringCvt.FIX (SOME 3))
        (Time.toReal (Time.-(Time.now (), started_at))) ^ "s"

fun line ({total, jobs, finished, built, up_to_date, restored, restored_remote, active, ...} : t) =
  let
    val running = active_labels (!active)
    val prefix =
      String.concat
        ["holbuild done=", Int.toString (!finished), "/", Int.toString total,
         " running=", Int.toString (length running), "/", Int.toString jobs,
         " built=", Int.toString (!built),
         " from_cache=", Int.toString (!restored),
         " unchanged=", Int.toString (!up_to_date),
         " from_remote=", Int.toString (!restored_remote)]
  in
    case running of
        [] => prefix
      | _ => prefix ^ " :: " ^ String.concatWith ", " running
  end

fun final_line status = line status ^ " elapsed=" ^ elapsed_seconds_text status

fun finish_text status = "holbuild finished in " ^ elapsed_seconds_text status ^ "\n"

fun fit width s =
  case width of
      NONE => s
    | SOME columns =>
        if size s <= columns then s
        else if columns <= 3 then ""
        else utf8_prefix (columns - 3) s ^ "..."

val width_refresh_seconds = 0.5

fun refresh_width_if_stale ({width, width_checked_at, ...} : t) =
  let
    val now = Time.now ()
    val age = Time.toReal (Time.-(now, !width_checked_at))
  in
    if age >= width_refresh_seconds then
      (width := terminal_width (); width_checked_at := now)
    else ()
  end

fun redraw (status as {enabled, ended, width, ...} : t) =
  if not enabled orelse !ended then ()
  else
    (refresh_width_if_stale status;
     HolbuildBoundedOutput.text (TextIO.stdOut, "\r" ^ fit (!width) (line status) ^ clear_to_eol);
     TextIO.flushOut TextIO.stdOut)

fun with_lock ({mutex, ...} : t) f =
  (Mutex.lock mutex; f () before Mutex.unlock mutex)
  handle e => (Mutex.unlock mutex; raise e)

fun create {total, jobs} =
  let
    val status =
      {enabled = enabled_by_default (),
       total = total,
       jobs = jobs,
       width = ref (terminal_width ()),
       width_checked_at = ref (Time.now ()),
       finished = ref (Binarymap.numItems (!carried_outcomes)),
       built = ref 0,
       up_to_date = ref 0,
       restored = ref 0,
       restored_remote = ref 0,
       active = ref [],
       started_at = Time.now (),
       ended = ref false,
       failed = ref false,
       mutex = Mutex.mutex ()}
  in
    Binarymap.app (fn (_, outcome) => tally status outcome) (!carried_outcomes);
    current_status := SOME status;
    status
  end

fun start_node status (identity as {key, label, ...} : node_identity) =
  with_lock status
    (fn () =>
        let val {enabled, active, ended, ...} = status
        in
          if !ended orelse carried key then ()
          else
            (active := {identity = identity, started_at = Time.now (),
                        thread = Thread.self (), waiting = false} :: remove_active key (!active);
             if finished_only () orelse !suppress_failures_ref then ()
             else if json_mode () then
               emit_json "node_started" (json_node_fields identity)
             else if enabled then redraw status
             else if verbose_mode () then
               (HolbuildBoundedOutput.text (TextIO.stdOut, label ^ " started\n");
                TextIO.flushOut TextIO.stdOut)
             else ())
        end)

fun show_build_attempts ({enabled, ...} : t) =
  not (finished_only () orelse !suppress_failures_ref orelse quiet_mode ()) andalso
  (json_mode () orelse enabled orelse verbose_mode ())

fun build_attempt status (identity as {key, label, source_path} : node_identity)
      {generation, phase, timestamp_ms, duration_ms, detail, active = activity} =
  with_lock status (fn () =>
    let
      val {enabled, active, ended, ...} = status
      val attempt = Int.toString generation
      val attempt_key = key ^ "\000attempt\000" ^ attempt
      val attempt_label = label ^ " attempt " ^ attempt
      fun update running =
        let
          val rest = remove_active attempt_key (!active)
          fun attempt_identity key = {key = key, label = attempt_label, source_path = source_path}
        in
          active :=
            (if not running then rest
             else
               (* A discarded attempt's launch can be observed during a plain rebuild. *)
               case if phase = "publishing" then find_active key rest else NONE of
                   SOME {started_at, thread, waiting, ...} =>
                     {identity = attempt_identity key, started_at = started_at,
                      thread = thread, waiting = waiting} :: remove_active key rest
                 | NONE =>
                     {identity = attempt_identity attempt_key, started_at = Time.fromMilliseconds timestamp_ms,
                      thread = Thread.self (), waiting = false} :: rest)
        end
      fun ms_field name n = "\"" ^ name ^ "\":" ^ LargeInt.toString n
      fun duration n = " in " ^ Real.fmt (StringCvt.FIX (SOME 3)) (Real.fromLargeInt n / 1000.0) ^ "s"
    in
      if !ended orelse carried key orelse not (show_build_attempts status) then ()
      else
        (Option.app update activity;
         if json_mode () then
           emit_json "build_attempt"
             (json_node_fields identity @
              [json_int_field "generation" generation, json_string_field "phase" phase,
               ms_field "timestamp_ms" timestamp_ms] @
              json_optional_field ms_field "duration_ms" duration_ms @
              json_optional_string_field "detail" detail)
         else if enabled then (if isSome activity then redraw status else ())
         else
           (HolbuildBoundedOutput.text (TextIO.stdOut,
              attempt_label ^ " " ^ phase ^ getOpt (Option.map duration duration_ms, "") ^
              getOpt (Option.map (fn text => " (" ^ text ^ ")") detail, "") ^ "\n");
            TextIO.flushOut TextIO.stdOut))
    end)

fun finish_node_as published status (identity as {key, label, ...} : node_identity) outcome built_remotely =
  with_lock status
    (fn () =>
        let
          val {enabled, total, finished, active, ended, ...} = status
          val elapsed = active_elapsed_text (find_active key (!active))
        in
          if !ended orelse carried key then ()
          else
            (finished := !finished + 1;
             active := remove_active key (!active);
             count_outcome status outcome;
             if !suppress_failures_ref then
               (carried_outcomes := Binarymap.insert (!carried_outcomes, key, outcome);
                if json_mode () then emit_json "node_started" (json_node_fields identity)
                else if verbose_mode () andalso not enabled then
                  HolbuildBoundedOutput.text (TextIO.stdOut, label ^ " started\n")
                else ())
             else ();
             if json_mode () then
               emit_json "node_finished"
                 (json_node_fields identity @
                  [json_string_field "outcome" (outcome_text outcome)] @
                  json_optional_bool_field "built_remotely" (if built_remotely then SOME true else NONE) @
                  [json_int_field "finished" (!finished),
                   json_int_field "total" total])
             else if enabled then redraw status
             else if quiet_mode () then ()
             else if outcome = UpToDate andalso not (verbose_mode ()) then ()
             else
               (HolbuildBoundedOutput.text (TextIO.stdOut,
                  label ^ " " ^
                  (if verbose_mode () andalso published then "published" else outcome_text outcome) ^
                  (if verbose_mode () andalso not published then elapsed else "") ^ "\n");
                TextIO.flushOut TextIO.stdOut))
        end)

val finish_node = finish_node_as false
fun finish_published_node status identity = finish_node_as true status identity Built false

fun finish status =
  (with_lock status
     (fn () =>
         let val {enabled, ended, failed, total, finished, built, restored, restored_remote, up_to_date, ...} = status
         in
           if !ended then ()
           else
             (if finished_only () then ()
              else if failures_suppressed () andalso !failed then
                (* The status line is cleared; the pass after the resubmission draws its own. *)
                if enabled then (HolbuildBoundedOutput.text (TextIO.stdOut, "\r" ^ clear_to_eol); TextIO.flushOut TextIO.stdOut)
                else ()
              else if json_mode () then
                emit_json "build_finished"
                  [json_int_field "elapsed_ms" (elapsed_ms status),
                   json_int_field "total" total,
                   json_int_field "built" (!built),
                   json_int_field "from_cache" (!restored),
                   json_int_field "unchanged" (!up_to_date),
                   json_int_field "from_remote" (!restored_remote)]
              else if enabled then
                (HolbuildBoundedOutput.text (TextIO.stdOut, "\r" ^ fit (!(#width status)) (final_line status) ^ clear_to_eol ^ "\n");
                 TextIO.flushOut TextIO.stdOut)
              else if !finished = total then
                (HolbuildBoundedOutput.text (TextIO.stdOut, finish_text status); TextIO.flushOut TextIO.stdOut)
              else ();
              ended := true)
         end);
   current_status := NONE)

fun message_to stream_name stream text =
  if json_mode () then json_message stream_name text
  else
    let
      fun write stream text = (HolbuildBoundedOutput.text (stream, text); TextIO.flushOut stream)
    in
      case !current_status of
          NONE => write stream text
        | SOME status =>
            with_lock status (fn () =>
              let val {enabled, ended, ...} = status
              in
                if enabled andalso not (!ended) then
                  (write TextIO.stdOut ("\r" ^ clear_to_eol);
                   write stream text;
                   redraw status)
                else write stream text
              end)
    end

fun set_waiting_for_memory detail =
  let
    val self = Thread.self ()
    val waiting = Option.isSome detail
    fun mark (node as {identity, started_at, thread, ...} : active_node) =
      if Thread.equal (thread, self) then
        {identity = identity, started_at = started_at, thread = thread, waiting = waiting}
      else node
    fun announce (identity : node_identity option) =
      case detail of
          NONE => ()
        | SOME text =>
            if json_mode () then
              emit_json "waiting_for_memory"
                ((case identity of SOME node => json_node_fields node | NONE => []) @
                 [json_string_field "detail" text])
            else if quiet_mode () then ()
            else
              (HolbuildBoundedOutput.text (TextIO.stdOut,
                 Option.getOpt (Option.map #label identity, "holbuild") ^
                 " waiting for machine memory: " ^ text ^ "\n");
               TextIO.flushOut TextIO.stdOut)
  in
    case !current_status of
        NONE => announce NONE
      | SOME status =>
          with_lock status (fn () =>
            let
              val {enabled, active, ended, ...} = status
              val own = List.find (fn {thread, ...} => Thread.equal (thread, self)) (!active)
            in
              if !ended then ()
              else
                (active := map mark (!active);
                 if enabled andalso not (json_mode ()) then redraw status
                 else announce (Option.map #identity own))
            end)
  end

fun message_stdout text = message_to "stdout" TextIO.stdOut text
fun message_stderr text = message_to "stderr" TextIO.stdErr text
fun message stream text = message_to "stdout" stream text

fun cache_trace_enabled () =
  case OS.Process.getEnv "HOLBUILD_CACHE_TRACE" of
      SOME s => s = "1" orelse s = "true" orelse s = "yes"
    | NONE => false

fun cache_trace line =
  if cache_trace_enabled () then message_stdout (line ^ "\n") else ()

fun failure_printed () = not (json_mode () orelse failures_suppressed ())

fun emit_node_failure (identity : node_identity) (failure as {artifacts, ...} : failure) =
  emit_with_notes "node_failed"
    (fn room => json_node_fields identity @
     [json_object_field "failure" (json_failure_fields room (json_node_source (#key identity)) failure)] @
     json_debug_artifacts_fields artifacts)

fun proof_failure_notes ({notes, ...} : proof_failure) =
  let
    fun one ({text, sibling_index, sibling_count, ...} : HolbuildMismatchNotes.note) =
      let
        val goal = if sibling_count <= 1 then "" else
          "goal " ^ Int.toString sibling_index ^ " of " ^ Int.toString sibling_count ^ ": "
        fun character #"\n" = " "
          | character #"\r" = " "
          | character c = String.str c
      in "note: " ^ goal ^ String.translate character text ^ "\n" end
  in String.concat (map one notes) end

fun failure_diagnostics message ({scan, primary_failure, ...} : debug_artifacts) =
  if build_failure_notes () then
    let
      val primary = case primary_failure of NONE => "" | SOME failure => proof_failure_notes failure
      val prefix = if primary = "" orelse String.isSuffix "\n" message then "" else "\n"
    in message ^ prefix ^ primary ^ scan_summary_text_with proof_failure_notes scan end
  else message ^ scan_summary_text scan

fun fail status (identity as {key, label, ...} : node_identity) (failure as {message, artifacts, ...} : failure) =
  (with_lock status
     (fn () =>
         let val {enabled, active, ended, finished, failed, ...} = status
         in
           if !ended then ()
           else
             (active := remove_active key (!active);
              (* A suppressed failure isn't counted: the pass after the resubmission counts that node. *)
              if !suppress_failures_ref then () else finished := !finished + 1;
              failed := true;
              if failures_suppressed () then ()
              else if json_mode () then
                emit_node_failure identity failure
              else if enabled then
                (HolbuildBoundedOutput.text (TextIO.stdOut, "\r" ^ clear_to_eol);
                 TextIO.flushOut TextIO.stdOut)
              else ())
         end);
   if failures_suppressed () then () else !command_failure (label, failure);
   (* A diagnostic of several lines starts on a line of its own, as a remote
      one does, so that its "theorem: T (line N)" line stands alone. *)
   if failure_printed () then
     message_stderr (label ^ " failed:" ^ (if CharVector.exists (fn c => c = #"\n") message then "\n" else " ") ^
                     failure_diagnostics message artifacts ^ "\n")
   else ())

fun report_remote_failure (identity as {label, ...} : node_identity) failure =
  (!command_failure (label, failure);
   if json_mode () then emit_node_failure identity failure else ())

fun skip status (identity as {label, ...} : node_identity) reason =
  (with_lock status (fn () => if !suppress_failures_ref then () else #finished status := !(#finished status) + 1);
   if failures_suppressed () then ()
   else if json_mode () then
     emit_json "node_skipped" (json_node_fields identity @ [json_string_field "reason" reason])
   else message_stderr (label ^ " skipped because of " ^ reason ^ "\n"))

end
