structure HolbuildCliExecutionPlan : sig
  val find_theory_source : string -> HolbuildSourceIndex.source list -> string -> HolbuildSourceIndex.source
  val plan_for_file :
    HolbuildProject.t -> HolbuildToolchain.t -> {file : string, theorem : string} ->
    {theorem : string, statement : string, tactic_start : int,
     steps : HolbuildProofIr.step list}
  val run : (unit -> HolbuildProject.t) -> HolbuildToolchain.t -> string list -> unit
end =
struct

exception Error = HolbuildCliOptions.Error

fun describe_source source =
  #package source ^ ":" ^ #relative_path source ^ " (" ^ #logical_name source ^ ")"

fun parse_execution_plan_selector selector =
  let
    fun invalid () =
      raise Error ("invalid execution-plan selector: " ^ selector ^
                   "; expected THEORY:NAME, THEORY:theorem:NAME or THEORY:termination:NAME")
    val fields = String.fields (fn c => c = #":") selector
  in
    if List.exists (fn s => s = "") fields then invalid ()
    else
      case fields of
          [theory, theorem] => {theory = theory, theorem = theorem, kind = NONE}
        | [theory, kind, theorem] =>
            if kind = "theorem" orelse kind = "termination" then
              {theory = theory, theorem = theorem, kind = SOME kind}
            else invalid ()
        | _ => invalid ()
  end

type execution_plan_unit = {kind : string, name : string, tactic_start : int,
                            tactic_end : int, tactic_text : string}

fun theorem_match kind theorem source =
  let
    val text = HolbuildFileUtil.read_text (#source_path source)
    fun named_units name in_local plan_unit units =
      let val (outer, inner) =
        List.partition (not o in_local) (List.filter (fn unit => name unit = theorem) units)
      in (map plan_unit outer, map plan_unit inner) end
    fun select label units =
      case units of
          [] => NONE
        | [unit] => SOME unit
        | _ => raise Error ("duplicate " ^ label ^ " in " ^ describe_source source ^ ": " ^ theorem)
    val boundaries =
      if kind = SOME "termination" then []
      else HolbuildBuildExecProofSetup.discover_theorem_boundaries (#source_path source) text
    val (outer_theorems, local_theorems) =
      named_units #name #in_local
        (fn ({name, tactic_start, tactic_end, tactic_text, ...} : HolbuildTheoryCheckpoints.boundary) =>
          {kind = "theorem", name = name, tactic_start = tactic_start,
           tactic_end = tactic_end, tactic_text = tactic_text}) boundaries
    fun termination_matches () =
      if kind = SOME "theorem" then ([], [])
      else
        named_units #name #in_local
          (fn ({name, tactic_start, tactic_end, tactic_text, ...} : HolbuildTheoryCheckpoints.termination) =>
            {kind = "termination", name = name, tactic_start = tactic_start,
             tactic_end = tactic_end, tactic_text = tactic_text})
          (HolbuildBuildExecProofSetup.discover_termination_diagnostics_strict (#source_path source) text)
  in
    if not (null outer_theorems) then select "theorem" outer_theorems
    else case termination_matches () of
        ([], local_terminations) =>
          if null local_theorems then select "termination proof" local_terminations
          else select "theorem" local_theorems
      | (outer_terminations, _) => select "termination proof" outer_terminations
  end

(* The theorem and termination names theorem_match accepts for source. *)
fun proof_unit_names kind source =
  let
    val path = #source_path source
    val text = HolbuildFileUtil.read_text path
  in
    (if kind = SOME "termination" then [] else
       map (fn ({name, ...} : HolbuildTheoryCheckpoints.boundary) => name)
           (HolbuildBuildExecProofSetup.discover_theorem_boundaries path text)) @
    (if kind = SOME "theorem" then [] else
       map (fn ({name, ...} : HolbuildTheoryCheckpoints.termination) => name)
           (HolbuildBuildExecProofSetup.discover_termination_diagnostics_strict path text))
  end

fun run_analyser_for_proof_ir_text {name, tactic_start, tactic_end, tactic_text} =
  case HolbuildDependencies.current_analyser_path () of
      NONE => raise Error "internal error: HOL analyser is not configured"
    | SOME analyser =>
        let
          val request = String.concatWith "\n"
            [HolbuildAnalysisProtocol.join ["version", HolbuildAnalysisProtocol.protocol_version],
             HolbuildAnalysisProtocol.join ["command", "proof-ir-plan"],
             HolbuildAnalysisProtocol.join ["theorem", "0", name, Int.toString tactic_start, Int.toString tactic_end, tactic_text],
             HolbuildAnalysisProtocol.join ["end"]] ^ "\n"
        in
          case HolbuildDependencies.analyser_response analyser request of
              SOME text => text
            | NONE => raise Error "holbuild-hol-analyser failed"
        end

fun int_field s =
  case Int.fromString s of SOME n => n | NONE => raise Error ("bad proof-ir integer field: " ^ s)

fun parse_selector ["first"] = HolbuildProofIr.SelectFirst
  | parse_selector ["matching-first", pats] = HolbuildProofIr.SelectMatchingFirst pats
  | parse_selector ["matching-all", pats] = HolbuildProofIr.SelectMatchingAll pats
  | parse_selector _ = raise Error "bad proof-ir selector"

fun parse_mode "solve" = HolbuildProofIr.SelectSolve
  | parse_mode "keep" = HolbuildProofIr.SelectKeep
  | parse_mode s = raise Error ("bad proof-ir select mode: " ^ s)

fun parse_proof_steps fieldss =
  let
    fun parse_body stops rest acc =
      case rest of
          [] => if List.exists (fn s => s = "end") stops then raise Error "unterminated proof-ir block" else (rev acc, [])
        | fields :: more =>
            (case fields of
                 ["proof-step", "end"] =>
                   if List.exists (fn s => s = "end") stops then
                     if List.exists (fn s => s = "case" orelse s = "alternative") stops then (rev acc, rest)
                     else (rev acc, more)
                   else raise Error "proof-ir end outside block"
               | ["proof-step", "case", _] =>
                   if List.exists (fn s => s = "case") stops then (rev acc, rest)
                   else raise Error "proof-ir case outside cases"
               | ["proof-step", "alternative", _] =>
                   if List.exists (fn s => s = "alternative") stops then (rev acc, rest)
                   else raise Error "proof-ir alternative outside choice"
               | ["proof-step", "step", a, b, label, program] =>
                   parse_body stops more (HolbuildProofIr.StepTactic {start_pos = int_field a, end_pos = int_field b, label = label, program = program} :: acc)
               | ["proof-step", "list-step", a, b, label, program] =>
                   parse_body stops more (HolbuildProofIr.StepList {start_pos = int_field a, end_pos = int_field b, label = label, program = program} :: acc)
               | ["proof-step", "each", a, b] =>
                   let val (body, rest') = parse_body ["end"] more []
                   in parse_body stops rest' (HolbuildProofIr.StepEach {start_pos = int_field a, end_pos = int_field b, body = body} :: acc) end
               | "proof-step" :: "select" :: a :: b :: restfields =>
                   let
                     val (sel_fields, mode_text) =
                       case restfields of
                           [sel, mode] => ([sel], mode)
                         | [sel, pats, mode] => ([sel, pats], mode)
                         | _ => raise Error "bad proof-ir select response"
                     val (body, rest') = parse_body ["end"] more []
                   in parse_body stops rest' (HolbuildProofIr.StepSelect {start_pos = int_field a, end_pos = int_field b, selector = parse_selector sel_fields, mode = parse_mode mode_text, body = body} :: acc) end
               | ["proof-step", "cases", a, b] =>
                   let
                     fun parse_cases n rest cases =
                       (case rest of
                            ["proof-step", "end"] :: more' => (rev cases, more')
                          | ["proof-step", "case", k] :: more' =>
                              if int_field k <> n then raise Error "proof-ir case ordering error"
                              else let val (body, rest'') = parse_body ["case", "end"] more' []
                                   in parse_cases (n + 1) rest'' (body :: cases) end
                          | _ => raise Error "bad proof-ir cases block")
                     val (cases, rest') = parse_cases 1 more []
                   in parse_body stops rest' (HolbuildProofIr.StepCases {start_pos = int_field a, end_pos = int_field b, cases = cases} :: acc) end
               | ["proof-step", "choice", a, b, label] =>
                   let
                     fun parse_alts n rest alts =
                       (case rest of
                            ["proof-step", "end"] :: more' => (rev alts, more')
                          | ["proof-step", "alternative", k] :: more' =>
                              if int_field k <> n then raise Error "proof-ir alternative ordering error"
                              else let val (body, rest'') = parse_body ["alternative", "end"] more' []
                                   in parse_alts (n + 1) rest'' (body :: alts) end
                          | _ => raise Error "bad proof-ir choice block")
                     val (alts, rest') = parse_alts 1 more []
                   in parse_body stops rest' (HolbuildProofIr.StepChoice {start_pos = int_field a, end_pos = int_field b, label = label, alternatives = alts} :: acc) end
               | ["proof-step", "repeat", a, b] =>
                   let val (body, rest') = parse_body ["end"] more []
                   in parse_body stops rest' (HolbuildProofIr.StepRepeat {start_pos = int_field a, end_pos = int_field b, body = body} :: acc) end
               | ["proof-step", "try", a, b] =>
                   let val (body, rest') = parse_body ["end"] more []
                   in parse_body stops rest' (HolbuildProofIr.StepTry {start_pos = int_field a, end_pos = int_field b, body = body} :: acc) end
               | _ => raise Error "bad proof-ir step response")
    val (steps, rest) = parse_body [] fieldss []
  in
    case rest of [] => steps | _ => raise Error "unexpected proof-ir parser residue"
  end

fun analyser_proof_ir_plan_for_unit (unit : execution_plan_unit) =
  let
    val {name, tactic_start, tactic_end, tactic_text, ...} = unit
    val lines = String.tokens (fn c => c = #"\n")
      (run_analyser_for_proof_ir_text {name = name, tactic_start = tactic_start,
                                       tactic_end = tactic_end, tactic_text = tactic_text})
    fun loop rest active acc found =
      case rest of
          [] => found
        | line :: more =>
            (case HolbuildAnalysisProtocol.split line of
                 ["begin-proof-ir", "0", _, _, _, _, _] => loop more true [] found
               | ["end-proof-ir", "0"] => loop more false [] (SOME (parse_proof_steps (rev acc)))
               | fields as "proof-step" :: _ =>
                   if active then loop more active (fields :: acc) found
                   else loop more active acc found
               | _ => loop more active acc found)
  in
    case loop lines false [] NONE of
        SOME steps => steps
      | NONE => raise Error ("proof-IR plan missing for execution-plan proof unit: " ^ name)
  end

fun find_theory_source command index theory =
  case List.filter (fn source => HolbuildNames.is_theory_source source andalso #logical_name source = theory) index of
      [source] => source
    | [] =>
        raise Error ("theory not found for " ^ command ^ ": " ^ theory ^
                     HolbuildSuggest.did_you_mean theory (HolbuildNames.theory_names index))
    | matches =>
        raise Error ("ambiguous theory for " ^ command ^ ": " ^ theory ^ " in " ^
                     String.concatWith ", " (map describe_source matches))

fun find_theorem_in_source kind theorem source =
  case theorem_match kind theorem source of
      SOME unit => unit
    | NONE =>
        raise Error ("proof unit not found for execution-plan: " ^ #logical_name source ^ ":" ^
                     (case kind of NONE => "" | SOME k => k ^ ":") ^ theorem ^
                     HolbuildSuggest.did_you_mean theorem (proof_unit_names kind source))

fun find_source_for_file file index =
  let
    val abs = if OS.Path.isAbsolute file then file
              else OS.Path.concat (OS.FileSys.getDir (), file)
    fun canonical path =
      OS.FileSys.realPath path handle _ =>
        (OS.Path.mkCanonical path handle _ => path)
    fun same source =
      let val source_path = #source_path source
      in source_path = abs orelse canonical source_path = canonical abs end
  in
    case List.filter same index of
        [source] => source
      | [] => raise Error ("no source for " ^ file)
      | matches =>
          raise Error ("ambiguous source for " ^ file ^ ": " ^
                       String.concatWith ", " (map describe_source matches))
  end

fun statement_for path theorem =
  let val text = HolbuildFileUtil.read_text path
  in #statement (HolbuildMcpScript.find_declaration (text, theorem)) end
  handle HolbuildMcpScript.Error _ => ""

fun plan_for_file project tc {file, theorem} =
  let
    val _ = HolbuildDependencies.configure_analyser_for_holdir (#holdir tc)
    val graph = HolbuildProjectGraph.resolve
                  {project = project,
                   resolution = HolbuildProject.standard_resolution}
    val preparation = HolbuildPackagePrepare.prepare graph
    val discovery = HolbuildSourceIndex.discover_prepared_with_inventories [] preparation
    val components = HolbuildComponentProvider.load HolbuildComponentProvider.LiveProvider
                       {preparation = preparation, discovery = discovery}
    val index = HolbuildComponentProvider.sources components
    val source = find_source_for_file file index
    val unit = find_theorem_in_source NONE theorem source
    val steps = analyser_proof_ir_plan_for_unit unit
    val statement = statement_for (#source_path source) theorem
  in
    {theorem = theorem, statement = statement,
     tactic_start = #tactic_start unit, steps = steps}
  end

fun print_execution_plan project selector =
  let
    val {theory, theorem, kind} = parse_execution_plan_selector selector
    val graph = HolbuildProjectGraph.resolve
                  {project = project,
                   resolution = HolbuildProject.standard_resolution}
    val preparation = HolbuildPackagePrepare.prepare graph
    val discovery = HolbuildSourceIndex.discover_prepared_with_inventories [] preparation
    val components = HolbuildComponentProvider.load HolbuildComponentProvider.LiveProvider
                       {preparation = preparation, discovery = discovery}
    val index = HolbuildComponentProvider.sources components
    val source = find_theory_source "execution-plan" index theory
    val unit = find_theorem_in_source kind theorem source
    val plan = analyser_proof_ir_plan_for_unit unit
  in
    HolbuildBoundedOutput.print
      ("holbuild proof-ir plan " ^
       (if #kind unit = "theorem" then "" else #kind unit ^ " ") ^
       #logical_name source ^ ":" ^ theorem ^ " source=" ^ #relative_path source ^
       " (" ^ Int.toString (HolbuildProofIr.display_step_count plan) ^ " steps)\n" ^
       HolbuildProofIr.format_plan_lines plan);
    TextIO.flushOut TextIO.stdOut
  end

fun run load_project ({holdir, ...} : HolbuildToolchain.t) args =
  (HolbuildDependencies.configure_analyser_for_holdir holdir;
   case args of
       [selector] => print_execution_plan (load_project ()) selector
     | _ => raise Error "usage: holbuild execution-plan THEORY:[theorem:|termination:]NAME")

end
