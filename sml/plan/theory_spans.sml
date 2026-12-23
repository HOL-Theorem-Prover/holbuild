structure HolbuildTheorySpans : sig
  val scan: string -> string -> HolbuildTheoryCheckpoints.boundary list
  val scan_boundaries_and_terminations_recovering_strict: string -> string ->
    {boundaries: HolbuildTheoryCheckpoints.boundary list, errors: string list,
     termination_error: string option, terminations: HolbuildTheoryCheckpoints.termination list}
  val scan_strict_at: string -> string -> string -> HolbuildTheoryCheckpoints.boundary list
  val scan_terminations_strict: string -> string -> HolbuildTheoryCheckpoints.termination list
  val scan_declarations_at: string -> string -> string -> HolbuildTheoryCheckpoints.declaration_scan
  type proof_scan =
    {boundaries: HolbuildTheoryCheckpoints.boundary list,
     boundary_plans: (string * string) option list, declarations: HolbuildTheoryCheckpoints.declaration_scan,
     deps: HolbuildDependencies.t option, errors: string list, termination_error: string option,
     termination_plans: (string * string) option list, terminations: HolbuildTheoryCheckpoints.termination list}
  val scan_with_proof_ir_plans: bool -> string -> string -> proof_scan
  val scan_proof_ir_at: bool -> string -> string -> string -> proof_scan
  val scan_cached_proof_ir: string -> string -> string -> (unit -> string) -> proof_scan
  val scan_with_recovery_at: string -> string -> string ->
    {boundaries: HolbuildTheoryCheckpoints.boundary list, errors: string list}
end =
struct

structure P = HolbuildAnalysisProtocol

type proof_scan =
    {boundaries: HolbuildTheoryCheckpoints.boundary list,
     boundary_plans: (string * string) option list, declarations: HolbuildTheoryCheckpoints.declaration_scan,
     deps: HolbuildDependencies.t option, errors: string list, termination_error: string option,
     termination_plans: (string * string) option list, terminations: HolbuildTheoryCheckpoints.termination list}

fun int field text =
  case Int.fromString text of
      SOME n => n
    | NONE => raise HolbuildTheoryCheckpoints.Error ("bad analyser " ^ field ^ ": " ^ text)

fun bool _ "true" = true
  | bool _ "false" = false
  | bool field text = raise HolbuildTheoryCheckpoints.Error ("bad analyser " ^ field ^ ": " ^ text)

fun analyser () =
  case HolbuildDependencies.current_analyser_path () of
      SOME path => path
    | NONE => raise HolbuildTheoryCheckpoints.Error "internal error: HOL analyser is not configured"

fun run wants read_path source_path =
  let
    val request = String.concatWith "\n"
      [P.join ["version", P.protocol_version],
       P.join ["command", "analyse"],
       P.join (["file", "1", read_path] @ wants),
       P.join ["end"]] ^ "\n"
    val result as {output, response, ...} =
      HolbuildDependencies.run_analyser {analyser = analyser (), request = request, capture_stderr = true}
  in
    HolbuildBoundedOutput.print output;
    case response of
        SOME text => String.tokens (fn c => c = #"\n") text
      | NONE => raise HolbuildTheoryCheckpoints.Error ("holbuild-hol-analyser failed for " ^ source_path ^
          "\n" ^ HolbuildDependencies.analyser_failure result)
  end

fun parse_boundary fields =
  case fields of
      ["boundary", kind, name, safe_name, theorem_start, theorem_stop, boundary,
       tactic_start, tactic_end, proof_attrs, prefix_hash, in_local, tactic_text, body_start, body_end, binds_smlname] =>
        {kind = kind, name = name, safe_name = safe_name, in_local = bool "in_local" in_local,
         theorem_start = int "theorem_start" theorem_start,
         theorem_stop = int "theorem_stop" theorem_stop,
         boundary = int "boundary" boundary,
         tactic_start = int "tactic_start" tactic_start,
         tactic_end = int "tactic_end" tactic_end,
         tactic_text = tactic_text,
         proof_body = (int "body_start" body_start, int "body_end" body_end),
         binds_smlname = bool "binds_smlname" binds_smlname,
         proof_attrs = P.decode_proof_attrs proof_attrs,
         prefix_hash = prefix_hash}
    | _ => raise HolbuildTheoryCheckpoints.Error "bad analyser boundary record"

fun parse_termination fields =
  case fields of
      ["termination", name, safe_name, definition_start, definition_stop, boundary,
       quote_start, quote_end, tactic_start, tactic_end, quote_text, in_local, tactic_text, induction, scope,
       body_start, body_end] =>
        {name = name, safe_name = safe_name, in_local = bool "in_local" in_local,
         definition_start = int "definition_start" definition_start,
         induction = induction, scope = String.tokens (fn c => c = #",") scope,
         definition_stop = int "definition_stop" definition_stop,
         boundary = int "boundary" boundary,
         quote_start = int "quote_start" quote_start,
         quote_end = int "quote_end" quote_end,
         quote_text = quote_text,
         tactic_start = int "tactic_start" tactic_start,
         tactic_end = int "tactic_end" tactic_end,
         tactic_text = tactic_text,
         proof_body = (int "body_start" body_start, int "body_end" body_end),
         proof_ir_plan = NONE}
    | _ => raise HolbuildTheoryCheckpoints.Error "bad analyser termination record"

fun parse_records source_path annotate lines =
  let
    fun incomplete detail =
      raise HolbuildTheoryCheckpoints.Error
        ("incomplete analyser response for " ^ source_path ^ ": " ^ detail)
    fun loop lines in_file completed acc errors =
      case lines of
          [] => incomplete "missing end"
        | line :: rest =>
            (case line of
                 ["version", v] =>
                   if v = P.protocol_version then loop rest in_file completed acc errors
                   else raise HolbuildTheoryCheckpoints.Error ("unsupported analyser protocol version: " ^ v)
               | ["ok"] => loop rest in_file completed acc errors
               | ["begin-file", "1"] =>
                   if in_file orelse completed then incomplete "duplicate begin-file"
                   else loop rest true completed acc errors
               | ["end-file", "1"] =>
                   if in_file then loop rest false true acc errors
                   else incomplete "end-file without begin-file"
               | ["end"] =>
                   if in_file then incomplete "missing end-file"
                   else if completed then (rev acc, rev errors)
                   else incomplete "missing file envelope"
               | ["parse-error", text] =>
                   if in_file then loop rest in_file completed acc (annotate text :: errors)
                   else loop rest in_file completed acc errors
               | ["terminations-error", text] =>
                   if in_file then loop rest in_file completed (["terminations-error", annotate text] :: acc) errors
                   else loop rest in_file completed acc errors
               | fields =>
                   if in_file then loop rest in_file completed (fields :: acc) errors
                   else loop rest in_file completed acc errors)
  in
    loop lines false false [] []
  end

fun response_records_at wants read_path source_path source_text =
  let
    fun annotate msg =
      HolbuildTheoryDiagnostics.annotate_analyser_parse_error source_path source_text
        (if read_path = source_path then msg else getOpt (P.move_diagnostic read_path source_path msg, msg))
    val lines = run wants read_path source_path
      handle HolbuildTheoryCheckpoints.Error msg => raise HolbuildTheoryCheckpoints.Error (annotate msg)
  in parse_records source_path annotate (map P.split lines) end

fun response_records wants source_path = response_records_at wants source_path source_path

fun boundary_record fields =
  case fields of
      "boundary" :: _ => true
    | _ => false

fun termination_record fields =
  case fields of
      "termination" :: _ => true
    | _ => false

(* Why the response has no terminations although the source has a parse
   error the boundaries were recovered from. *)
fun termination_error records =
  case List.find (fn "terminations-error" :: _ => true | _ => false) records of
      SOME [_, text] => SOME text
    | SOME _ => raise HolbuildTheoryCheckpoints.Error "bad analyser terminations-error record"
    | NONE => NONE

fun scan source_path source_text =
  let val (records, _) = response_records ["boundaries"] source_path source_text
  in map parse_boundary records end

fun scan_strict_at read_path source_path source_text =
  let val (records, _) = response_records_at ["boundaries-strict"] read_path source_path source_text
  in map parse_boundary records end

fun scan_with_recovery_at read_path source_path source_text =
  let val (records, errors) = response_records_at ["boundaries-recovering"] read_path source_path source_text
  in {boundaries = map parse_boundary (List.filter boundary_record records),
      errors = errors} end

fun scan_terminations_strict source_path source_text =
  let val (records, _) = response_records ["terminations-strict"] source_path source_text
  in map parse_termination (List.filter termination_record records) end

fun scan_boundaries_and_terminations_recovering_strict source_path source_text =
  let val (records, errors) =
        response_records ["boundaries-recovering", "terminations-strict"] source_path source_text
  in
    {boundaries = map parse_boundary (List.filter boundary_record records),
     errors = errors,
     terminations = map parse_termination (List.filter termination_record records),
     termination_error = termination_error records}
  end

fun declaration_scan records =
  let
    val spans = List.mapPartial
      (fn ["declaration", a, b] => SOME (int "declaration start" a, int "declaration end" b)
        | _ => NONE) records
    val line_pragmas = List.mapPartial
      (fn ["line-pragma", offset, line, col] =>
            SOME {offset = int "line pragma offset" offset, line = int "line pragma line" line,
                  col = if col = "" then NONE else SOME (int "line pragma column" col)}
        | _ => NONE) records
  in {spans = spans, line_pragmas = line_pragmas} end

fun scan_declarations_at read_path source_path source_text =
  declaration_scan (#1 (response_records_at ["declarations"] read_path source_path source_text))

(* As scan_boundaries_and_terminations_recovering_strict, with each
   boundary's and termination's proof-IR plan expression and factories, in
   their order, from the same analyser process. *)
fun proof_scan record_declarations source_path (records, errors) =
  let
    fun dependency ([kind, value], deps) =
          if List.exists (fn name => name = kind) ["load", "use", "extra-dep", "extra-output", "mention"]
          then HolbuildDependencies.add_response_field (fn () => source_path) kind value deps
          else deps
      | dependency (_, deps) = deps
    val deps = if record_declarations then SOME (HolbuildDependencies.finish_deps
                 (List.foldl dependency (HolbuildDependencies.empty_deps ()) records)) else NONE
    val boundaries = map parse_boundary (List.filter boundary_record records)
    val terminations = map parse_termination (List.filter termination_record records)
    val plans = List.mapPartial (fn "begin-proof-ir" :: fields => SOME fields | _ => NONE) records
    fun plan prefix (i, fields) =
      case fields of
          [id, _, _, _, expr, factories] =>
            if id = prefix ^ Int.toString i then SOME (expr, factories)
            else raise HolbuildTheoryCheckpoints.Error ("bad proof-IR response id: " ^ id ^ ", expected " ^
                                                        prefix ^ Int.toString i)
        | _ => raise HolbuildTheoryCheckpoints.Error "bad analyser proof-IR record"
    fun numbered xs = ListPair.zip (List.tabulate (length xs, fn i => i), xs)
    val nb = length boundaries
  in
    if length plans <> nb + length terminations then
      raise HolbuildTheoryCheckpoints.Error
        ("incomplete analyser response for " ^ source_path ^ ": " ^ Int.toString (length plans) ^
         " proof-IR plans for " ^ Int.toString nb ^ " boundaries and " ^
         Int.toString (length terminations) ^ " terminations")
    else
      {boundaries = boundaries, errors = errors, terminations = terminations,
       termination_error = termination_error records, declarations = declaration_scan records, deps = deps,
       boundary_plans = map (plan "b") (numbered (List.take (plans, nb))),
       termination_plans = map (plan "t") (numbered (List.drop (plans, nb)))}
  end

fun scan_proof_ir_at record_declarations read_path source_path source_text =
  proof_scan record_declarations source_path
    (response_records_at (["boundaries-recovering", "terminations-strict", "proof-ir-plans"] @
                        (if record_declarations then ["declarations", "deps"] else [])) read_path source_path source_text)

fun scan_with_proof_ir_plans record_declarations source_path =
  scan_proof_ir_at record_declarations source_path source_path

fun scan_cached_proof_ir source_path source_text source_hash snapshot =
  let
    val cached = Option.map (proof_scan true source_path o parse_records source_path (HolbuildTheoryDiagnostics.annotate_analyser_parse_error source_path source_text))
      (HolbuildDependencies.cached_theory_analysis source_hash source_path)
      handle HolbuildTheoryCheckpoints.Error _ => NONE | Fail _ => NONE
  in
    case cached of
        SOME scan => scan
      | NONE => scan_proof_ir_at true (snapshot ()) source_path source_text
  end

end
