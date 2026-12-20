structure HolbuildAnalyserMain : sig
  val main: string list -> OS.Process.status
end =
struct

structure P = HolbuildAnalysisProtocol
structure D = HolbuildAnalyserDependencyExtract
structure S = HolbuildAnalyserTheorySpanExtract
structure PI = HolbuildAnalyserProofIrExtract

exception Error of string

type file_req = {id : string, path : string, wants : string list}
type proof_req = {id : string, name : string, tactic_start : int, tactic_end : int, tactic_text : string}
datatype request = Analyse of file_req list | ProofIrPlan of proof_req list

fun die msg = raise Error msg

fun read_all path =
  let val input = TextIO.openIn path
  in TextIO.inputAll input before TextIO.closeIn input end

fun write_file path text =
  let val out = TextIO.openOut path
  in HolbuildBoundedOutput.text (out, text); TextIO.closeOut out end

fun member x xs = List.exists (fn y => x = y) xs

fun parse_int field text =
  case Int.fromString text of SOME n => n | NONE => die ("bad " ^ field ^ ": " ^ text)

fun parse_request path =
  let
    val lines = String.tokens (fn c => c = #"\n") (read_all path)
    fun loop lines command files proofs =
      case lines of
          [] => die "request missing end"
        | line :: rest =>
            (case P.split line of
                 ["version", v] => if v = P.protocol_version then loop rest command files proofs else die ("unsupported protocol version: " ^ v)
               | ["command", "analyse"] => loop rest (SOME "analyse") files proofs
               | ["command", "proof-ir-plan"] => loop rest (SOME "proof-ir-plan") files proofs
               | "file" :: id :: file :: wants => loop rest command ({id = id, path = file, wants = wants} :: files) proofs
               | ["theorem", id, name, tactic_start, tactic_end, tactic_text] =>
                   loop rest command files ({id = id, name = name,
                                             tactic_start = parse_int "tactic_start" tactic_start,
                                             tactic_end = parse_int "tactic_end" tactic_end,
                                             tactic_text = tactic_text} :: proofs)
               | ["end"] =>
                   (case command of
                        SOME "analyse" => Analyse (rev files)
                      | SOME "proof-ir-plan" => ProofIrPlan (rev proofs)
                      | _ => die "request missing command")
               | [] => loop rest command files proofs
               | fields => die ("bad request line: " ^ line))
  in
    loop lines NONE [] []
  end

fun emit_deps ({loads, uses, extra_deps, extra_outputs, holdep_mentions} : D.t) =
  map (fn x => P.join ["load", x]) loads @
  map (fn x => P.join ["use", x]) uses @
  map (fn x => P.join ["extra-dep", x]) extra_deps @
  map (fn x => P.join ["extra-output", x]) extra_outputs @
  map (fn x => P.join ["mention", x]) holdep_mentions

fun read_all_file path =
  let val input = TextIO.openIn path
  in TextIO.inputAll input before TextIO.closeIn input end

fun emit_boundary ({kind, name, safe_name, in_local, theorem_start, theorem_stop, boundary, tactic_start,
                    tactic_end, tactic_text, proof_attrs, prefix_hash, proof_body = (body_start, body_end),
                    binds_smlname} : S.boundary) =
  P.join ["boundary", kind, name, safe_name, Int.toString theorem_start, Int.toString theorem_stop,
          Int.toString boundary, Int.toString tactic_start, Int.toString tactic_end,
          P.encode_proof_attrs proof_attrs, prefix_hash, Bool.toString in_local, tactic_text,
          Int.toString body_start, Int.toString body_end, Bool.toString binds_smlname]

fun emit_termination ({name, safe_name, in_local, definition_start, definition_stop, boundary, induction, scope, quote_start,
                       quote_end, quote_text, tactic_start, tactic_end, tactic_text,
                       proof_body = (body_start, body_end)} : S.termination) =
  P.join ["termination", name, safe_name, Int.toString definition_start, Int.toString definition_stop,
          Int.toString boundary, Int.toString quote_start, Int.toString quote_end,
          Int.toString tactic_start, Int.toString tactic_end, quote_text, Bool.toString in_local, tactic_text,
          induction, String.concatWith "," scope, Int.toString body_start, Int.toString body_end]

fun sml_string s = "\"" ^ String.toString s ^ "\""
fun sml_int n = Int.toString n
fun sml_list xs = "[" ^ String.concatWith ", " xs ^ "]"

fun selector_sml HolbuildProofIr.SelectFirst = "HolbuildProofIr.SelectFirst"
  | selector_sml (HolbuildProofIr.SelectMatchingFirst pats) = "HolbuildProofIr.SelectMatchingFirst " ^ sml_string pats
  | selector_sml (HolbuildProofIr.SelectMatchingAll pats) = "HolbuildProofIr.SelectMatchingAll " ^ sml_string pats

fun mode_sml HolbuildProofIr.SelectSolve = "HolbuildProofIr.SelectSolve"
  | mode_sml HolbuildProofIr.SelectKeep = "HolbuildProofIr.SelectKeep"

fun step_sml step =
  case step of
      HolbuildProofIr.StepTactic {start_pos, end_pos, label, program} =>
        "HolbuildProofIr.StepTactic {start_pos=" ^ sml_int start_pos ^ ", end_pos=" ^ sml_int end_pos ^
        ", label=" ^ sml_string label ^ ", program=" ^ sml_string program ^ "}"
    | HolbuildProofIr.StepList {start_pos, end_pos, label, program, replay_span} =>
        "HolbuildProofIr.StepList {start_pos=" ^ sml_int start_pos ^ ", end_pos=" ^ sml_int end_pos ^
        ", label=" ^ sml_string label ^ ", program=" ^ sml_string program ^ ", replay_span=" ^
        (case replay_span of NONE => "NONE" | SOME (a, b) => "SOME (" ^ sml_int a ^ ", " ^ sml_int b ^ ")") ^ "}"
    | HolbuildProofIr.StepEach {start_pos, end_pos, body} =>
        "HolbuildProofIr.StepEach {start_pos=" ^ sml_int start_pos ^ ", end_pos=" ^ sml_int end_pos ^
        ", body=" ^ plan_sml body ^ "}"
    | HolbuildProofIr.StepSelect {start_pos, end_pos, selector, mode, body} =>
        "HolbuildProofIr.StepSelect {start_pos=" ^ sml_int start_pos ^ ", end_pos=" ^ sml_int end_pos ^
        ", selector=" ^ selector_sml selector ^ ", mode=" ^ mode_sml mode ^ ", body=" ^ plan_sml body ^ "}"
    | HolbuildProofIr.StepCases {start_pos, end_pos, cases} =>
        "HolbuildProofIr.StepCases {start_pos=" ^ sml_int start_pos ^ ", end_pos=" ^ sml_int end_pos ^
        ", cases=" ^ sml_list (map plan_sml cases) ^ "}"
    | HolbuildProofIr.StepChoice {start_pos, end_pos, label, alternatives} =>
        "HolbuildProofIr.StepChoice {start_pos=" ^ sml_int start_pos ^ ", end_pos=" ^ sml_int end_pos ^
        ", label=" ^ sml_string label ^ ", alternatives=" ^ sml_list (map plan_sml alternatives) ^ "}"
    | HolbuildProofIr.StepRepeat {start_pos, end_pos, body} =>
        "HolbuildProofIr.StepRepeat {start_pos=" ^ sml_int start_pos ^ ", end_pos=" ^ sml_int end_pos ^
        ", body=" ^ plan_sml body ^ "}"
    | HolbuildProofIr.StepTry {start_pos, end_pos, body} =>
        "HolbuildProofIr.StepTry {start_pos=" ^ sml_int start_pos ^ ", end_pos=" ^ sml_int end_pos ^
        ", body=" ^ plan_sml body ^ "}"
and plan_sml steps = sml_list (map step_sml steps)

(* Factories are compiled at the original tactic slot, where HOL supplies its
   lexical readers. Constructing a tactic remains the runtime step's work. *)
fun factories_sml steps =
  let
    fun add text texts = if List.exists (fn old => old = text) texts then texts else text :: texts
    fun add_option NONE texts = texts | add_option (SOME text) texts = add text texts
    fun collect (step, (tactics, lists)) =
      case step of
          HolbuildProofIr.StepTactic {program, ...} => (add program tactics, lists)
        | HolbuildProofIr.StepList {program, ...} => (tactics, add program lists)
        | HolbuildProofIr.StepSelect {selector, body, ...} =>
            List.foldl collect
              (add_option (HolbuildProofIr.selector_program selector) tactics,
               add_option (HolbuildProofIr.selector_list_tactic selector) lists) body
        | HolbuildProofIr.StepEach {body, ...} => List.foldl collect (tactics, lists) body
        | HolbuildProofIr.StepCases {cases, ...} => List.foldl (fn (body, acc) => List.foldl collect acc body) (tactics, lists) cases
        | HolbuildProofIr.StepChoice {alternatives, ...} => List.foldl (fn (body, acc) => List.foldl collect acc body) (tactics, lists) alternatives
        | HolbuildProofIr.StepRepeat {body, ...} => List.foldl collect (tactics, lists) body
        | HolbuildProofIr.StepTry {body, ...} => List.foldl collect (tactics, lists) body
    val (tactics, lists) = List.foldl collect ([], []) steps
    fun factory program = "(" ^ sml_string program ^ ", fn () => (" ^ program ^ "))"
  in
    "{tactics=" ^ sml_list (map factory (rev tactics)) ^
    ", list_tactics=" ^ sml_list (map factory (rev lists)) ^ "}"
  end

fun selector_fields HolbuildProofIr.SelectFirst = ["first"]
  | selector_fields (HolbuildProofIr.SelectMatchingFirst pats) = ["matching-first", pats]
  | selector_fields (HolbuildProofIr.SelectMatchingAll pats) = ["matching-all", pats]

fun mode_field HolbuildProofIr.SelectSolve = "solve"
  | mode_field HolbuildProofIr.SelectKeep = "keep"

fun emit_step step =
  let
    fun emit_body body = List.concat (map (fn s => [emit_step s]) body)
  in
    case step of
        HolbuildProofIr.StepTactic {start_pos, end_pos, label, program} =>
          P.join ["proof-step", "step", Int.toString start_pos, Int.toString end_pos, label, program]
      | HolbuildProofIr.StepList {start_pos, end_pos, label, program, replay_span} =>
          P.join (["proof-step", "list-step", Int.toString start_pos, Int.toString end_pos, label, program] @
            (case replay_span of NONE => [] | SOME (a, b) => [Int.toString a, Int.toString b]))
      | HolbuildProofIr.StepEach {start_pos, end_pos, ...} =>
          P.join ["proof-step", "each", Int.toString start_pos, Int.toString end_pos]
      | HolbuildProofIr.StepSelect {start_pos, end_pos, selector, mode, ...} =>
          P.join (["proof-step", "select", Int.toString start_pos, Int.toString end_pos] @ selector_fields selector @ [mode_field mode])
      | HolbuildProofIr.StepCases {start_pos, end_pos, ...} =>
          P.join ["proof-step", "cases", Int.toString start_pos, Int.toString end_pos]
      | HolbuildProofIr.StepChoice {start_pos, end_pos, label, ...} =>
          P.join ["proof-step", "choice", Int.toString start_pos, Int.toString end_pos, label]
      | HolbuildProofIr.StepRepeat {start_pos, end_pos, ...} =>
          P.join ["proof-step", "repeat", Int.toString start_pos, Int.toString end_pos]
      | HolbuildProofIr.StepTry {start_pos, end_pos, ...} =>
          P.join ["proof-step", "try", Int.toString start_pos, Int.toString end_pos]
  end

fun emit_steps steps =
  let
    fun mapi f xs =
      let fun loop _ [] acc = rev acc
            | loop i (x :: rest) acc = loop (i + 1) rest (f (i, x) :: acc)
      in loop 0 xs [] end
    fun one step =
      case step of
          HolbuildProofIr.StepEach {body, ...} => emit_step step :: emit_steps body @ [P.join ["proof-step", "end"]]
        | HolbuildProofIr.StepSelect {body, ...} => emit_step step :: emit_steps body @ [P.join ["proof-step", "end"]]
        | HolbuildProofIr.StepCases {cases, ...} =>
            emit_step step :: List.concat (mapi (fn (i, body) => P.join ["proof-step", "case", Int.toString (i + 1)] :: emit_steps body) cases) @ [P.join ["proof-step", "end"]]
        | HolbuildProofIr.StepChoice {alternatives, ...} =>
            emit_step step :: List.concat (mapi (fn (i, body) => P.join ["proof-step", "alternative", Int.toString (i + 1)] :: emit_steps body) alternatives) @ [P.join ["proof-step", "end"]]
        | HolbuildProofIr.StepRepeat {body, ...} => emit_step step :: emit_steps body @ [P.join ["proof-step", "end"]]
        | HolbuildProofIr.StepTry {body, ...} => emit_step step :: emit_steps body @ [P.join ["proof-step", "end"]]
        | _ => [emit_step step]
  in List.concat (map one steps) end

fun emit_proof_plan ({name, tactic_start, tactic_end, steps} : PI.theorem_plan) =
  P.join ["begin-proof-ir", name, Int.toString tactic_start, Int.toString tactic_end, plan_sml steps, factories_sml steps] ::
  emit_steps steps @
  [P.join ["end-proof-ir", name]]

fun emit_proof_plan_with_id id ({name, tactic_start, tactic_end, steps} : PI.theorem_plan) =
  P.join ["begin-proof-ir", id, name, Int.toString tactic_start, Int.toString tactic_end, plan_sml steps, factories_sml steps] ::
  emit_steps steps @
  [P.join ["end-proof-ir", id]]

(* With the want proof-ir-plans, each boundary's and termination's proof-IR
   plan follows them, with ids b0, b1, ... and t0, t1, ... in their order,
   as a proof-ir-plan request for them would answer: the build needs both,
   and one analyser process costs less than two. *)
fun span_lines path wants =
  let
    fun plan_lines prefix inputs =
      if not (member "proof-ir-plans" wants) then []
      else
        List.concat
          (ListPair.map (fn (i, input) => emit_proof_plan_with_id (prefix ^ Int.toString i) (PI.plan_text input))
             (List.tabulate (length inputs, fn i => i), inputs))
    fun boundary_lines boundaries =
      map emit_boundary boundaries @
      plan_lines "b"
        (map (fn ({name, tactic_start, tactic_end, tactic_text, ...} : S.boundary) =>
                 {name = name, tactic_start = tactic_start, tactic_end = tactic_end, tactic_text = tactic_text})
             boundaries)
    val mode =
      if member "boundaries-recovering" wants then SOME S.Recovering
      else if member "boundaries-strict" wants then SOME S.Strict
      else if member "boundaries" wants then SOME S.KeepErrored
      else NONE
    val want_terminations = member "terminations-strict" wants
    val want_declarations = member "declarations" wants
    val {boundaries, errors, terminations, termination_error, declarations, line_pragmas} =
      if isSome mode orelse want_terminations orelse want_declarations
      then S.scan_spans path (read_all_file path)
             {boundaries = mode, terminations = want_terminations, declarations = want_declarations}
      else {boundaries = [], errors = [], terminations = [], termination_error = NONE, declarations = [], line_pragmas = []}
    val boundary_lines =
      if isSome mode then boundary_lines boundaries @ map (fn e => P.join ["parse-error", e]) errors
      else []
    val termination_lines =
      map emit_termination terminations @
      plan_lines "t"
        (map (fn ({name, tactic_start, tactic_end, tactic_text, ...} : S.termination) =>
                 {name = name, tactic_start = tactic_start, tactic_end = tactic_end, tactic_text = tactic_text})
             terminations) @
      (case termination_error of SOME e => [P.join ["terminations-error", e]] | NONE => [])
  in
    boundary_lines @ termination_lines @
    map (fn (start, stop) => P.join ["declaration", Int.toString start, Int.toString stop]) declarations @
    map (fn {offset, line, col} =>
      P.join ["line-pragma", Int.toString offset, Int.toString line, Option.getOpt (Option.map Int.toString col, "")])
      line_pragmas
  end

fun analyse_file ({id, path, wants} : file_req) =
  let
    val deps_lines =
      if null wants orelse member "deps" wants then
        let val {deps, headers} = D.extract {headers = member "headers" wants} path
        in emit_deps deps @ map (fn fact => P.join ["header", fact]) headers
        end
      else []
    val span_lines = span_lines path wants
  in
    P.join ["begin-file", id] :: deps_lines @ span_lines @ [P.join ["end-file", id]]
  end

fun proof_ir_plan_response items =
  let
    fun one ({id, name, tactic_start, tactic_end, tactic_text} : proof_req) =
      emit_proof_plan_with_id id (PI.plan_text {name = name, tactic_start = tactic_start,
                                                tactic_end = tactic_end, tactic_text = tactic_text})
  in List.concat (map one items) end

fun response req =
  String.concatWith "\n" ([P.join ["version", P.protocol_version], P.join ["ok"]] @
                          (case req of Analyse files => List.concat (map analyse_file files)
                                     | ProofIrPlan items => proof_ir_plan_response items) @
                          [P.join ["end"]]) ^ "\n"

fun arg_value flag args =
  case args of
      [] => NONE
    | x :: y :: rest => if x = flag then SOME y else arg_value flag (y :: rest)
    | _ :: rest => arg_value flag rest

fun main args =
  if member "--version" args then (print ("holbuild-hol-analyser " ^ P.analyser_format_version ^ "\n"); OS.Process.success)
  else
    case (arg_value "--request" args, arg_value "--response" args) of
        (SOME req, SOME resp) =>
          ((write_file resp (response (parse_request req)); OS.Process.success)
           handle Error msg => (HolbuildBoundedOutput.text (TextIO.stdErr, msg ^ "\n"); OS.Process.failure)
                | D.Error msg => (HolbuildBoundedOutput.text (TextIO.stdErr, msg ^ "\n"); OS.Process.failure)
                | S.Error msg => (HolbuildBoundedOutput.text (TextIO.stdErr, msg ^ "\n"); OS.Process.failure)
                | PI.Error msg => (HolbuildBoundedOutput.text (TextIO.stdErr, msg ^ "\n"); OS.Process.failure)
                | e => (HolbuildBoundedOutput.text (TextIO.stdErr, General.exnMessage e ^ "\n"); OS.Process.failure))
      | _ => (HolbuildBoundedOutput.text (TextIO.stdErr, "usage: holbuild-hol-analyser --request FILE --response FILE\n"); OS.Process.failure)

end
