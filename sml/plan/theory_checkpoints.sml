local
  type boundary =
   {boundary: int,
     binds_smlname: bool,
     in_local: bool,
     kind: string,
     name: string,
     prefix_hash: string,
     proof_attrs: (string * string list) list,
     proof_body: int * int,
     safe_name: string, tactic_end: int, tactic_start: int, tactic_text: string, theorem_start: int, theorem_stop: int}
  type checkpoint =
   {boundary: int,
     binds_smlname: bool,
     checkpoint_key: string,
     context_ok: string,
     context_path: string,
     deps_key: string,
     failed_prefix_ok: string,
     failed_prefix_path: string,
     in_local: bool,
     kind: string,
     name: string,
     prefix_hash: string,
     proof_attrs: (string * string list) list,
     proof_body: int * int,
     proof_ir_factories: string option,
     proof_ir_plan: string option,
     safe_name: string,
     tactic_end: int,
     tactic_start: int, tactic_text: string, termination_induction: string option, theorem_start: int, theorem_stop: int}
  type declaration_checkpoint =
   {boundary: int,
     checkpoint_key: string,
     context_ok: string,
     context_path: string, definition_start: int, deps_key: string, name: string, prefix_hash: string, safe_name: string}
  type scan =
   {directory: string,
    entry: checkpoint -> {key: string, owner: string} option,
    groups: (int * {key: string, digest: string, resumes: string list}) list}
  type declaration_scan = {line_pragmas: {col: int option, line: int, offset: int} list, spans: (int * int) list}
  type termination =
   {boundary: int,
     definition_start: int,
     definition_stop: int,
     in_local: bool,
     induction: string,
     name: string,
     proof_body: int * int,
     proof_ir_plan: (string * string) option,
     quote_end: int,
     quote_start: int,
     quote_text: string, safe_name: string, scope: string list, tactic_end: int, tactic_start: int, tactic_text: string}
in
structure HolbuildTheoryCheckpoints : sig
  type boundary = boundary
  type checkpoint = checkpoint
  type declaration_checkpoint = declaration_checkpoint
  type declaration_scan = declaration_scan
  type scan = scan
  datatype deferral =
    Defer
  | DeferGroup of {labels: string list, resumes: int}
  | DeferResume of {label: string, theorem: string}
  | Inline
  type termination = termination
  exception Error of string
  datatype script_fragment = Generated of string | SourceSlice of int * int
  val stage_source: string -> {offset: int, line: int, col: int option} list -> script_fragment list ->
    {text: string, ranges: (int * int * int) list}
  val script_clock_file: string
  val file_pragma: string -> string
  val generated_code_pragma: string -> string
  val instrument:
   {checkpoint_seconds: real,
     checkpoints: checkpoint list,
     context_checkpoints: bool,
     declaration_checkpoints: declaration_checkpoint list,
     declarations: declaration_scan,
     defer: checkpoint -> deferral,
     heavy_tactic_timeout: real option,
     probe_points: bool,
     runtime_installed: bool,
     save_checkpoints: bool,
     scan_failures: scan option,
     share_failed_prefix: bool,
     source: string,
     source_name: string,
     start_offset: int,
     tactic_timeout: real option,
     termination_repl: string option, terminations: termination list, timeout_marker: string option, goal_differences: bool, trace_all: bool} -> script_fragment list
  val runtime_reinstall_prelude:
   {checkpoint_enabled: bool,
     checkpoint_seconds: real,
     context_checkpoints: bool,
     heavy_tactic_timeout: real option,
     share_failed_prefix: bool,
     scan_failures: scan option,
     tactic_timeout: real option, termination_repl: string option, timeout_marker: string option, goal_differences: bool, trace_all: bool} -> string
  val start_scan_proof: scan option -> checkpoint -> string * string
  val save_context_line: bool -> {context_ok: string, context_path: string, label: string} -> string
  val skip_comment: string -> int -> int
  val skip_comment_bounded: string -> int -> int -> int
  val source_line_pragma: string -> int -> string
  val starts_with: string -> int -> string -> bool
  val starts_with_bounded: string -> int -> int -> string -> bool
end =
struct

type boundary = boundary
type checkpoint = checkpoint
type declaration_checkpoint = declaration_checkpoint
type declaration_scan = declaration_scan
type scan = scan
type termination = termination

exception Error of string

fun starts_with_bounded text limit i needle =
  i >= 0 andalso i + size needle <= limit andalso
  String.substring(text, i, size needle) = needle

fun starts_with text i needle = starts_with_bounded text (size text) i needle

fun skip_comment_bounded text limit i =
  let
    fun loop j depth =
      if j >= limit then limit
      else if starts_with_bounded text limit j "(*" then loop (j + 2) (depth + 1)
      else if starts_with_bounded text limit j "*)" then
        if depth = 1 then j + 2 else loop (j + 2) (depth - 1)
      else loop (j + 1) depth
  in
    loop (i + 2) 1
  end

fun skip_comment text i = skip_comment_bounded text (size text) i

fun begin_theorem_line ({kind, name, theorem_start, in_local, tactic_text, context_path, context_ok,
                         failed_prefix_path, failed_prefix_ok,
                         proof_attrs, proof_ir_plan, ...} : checkpoint) =
  String.concat
    [(case proof_ir_plan of
          SOME expr => "val _ = HolbuildProofRuntime.set_theorem_plan (SOME (" ^ expr ^ "));\n"
        | NONE => "val _ = HolbuildProofRuntime.set_theorem_plan NONE;\n"),
     "val _ = HolbuildProofRuntime.begin_theorem(",
     HolbuildToolchain.sml_string kind, ", ",
     HolbuildToolchain.sml_string name, ", ",
     Int.toString theorem_start, ", ",
     HolbuildToolchain.sml_string tactic_text, ", ",
     HolbuildToolchain.sml_string (if in_local then "" else context_path), ", ",
     HolbuildToolchain.sml_string context_ok, ", ",
     HolbuildToolchain.sml_string (if in_local then "" else failed_prefix_path), ", ",
     HolbuildToolchain.sml_string failed_prefix_ok, ", ",
     "[" ^ String.concatWith ", "
       (map (fn (key, values) => "(" ^ HolbuildToolchain.sml_string key ^ ", [" ^
         String.concatWith ", " (map HolbuildToolchain.sml_string values) ^ "])") proof_attrs) ^ "]",
     ");\n"]

fun begin_termination_line ({name, definition_start, ...} : termination) =
  String.concat
    ["val _ = HolbuildTerminationDiagnosticsRuntime.begin_definition ",
     HolbuildToolchain.sml_string name, " ",
     Int.toString definition_start,
     ";\n"]

fun end_termination_line ({name, definition_start, ...} : termination) =
  String.concat
    ["\nval _ = HolbuildTerminationDiagnosticsRuntime.end_definition ",
     HolbuildToolchain.sml_string name, " ",
     Int.toString definition_start,
     ";\n"]

fun termination_tactic_prefix ({name, definition_start, tactic_text, proof_ir_plan, ...} : termination) =
  String.concat
    ["(HolbuildTerminationDiagnosticsRuntime.report_goal ",
     HolbuildToolchain.sml_string name, " ",
     Int.toString definition_start, " (",
     case proof_ir_plan of
         NONE => ""
       | SOME (plan, _) =>
           String.concat
             ["(HolbuildProofRuntime.termination_tactic ",
              HolbuildToolchain.sml_string name, " ",
              Int.toString definition_start, " ",
              HolbuildToolchain.sml_string tactic_text, " (", plan, ") (",
              "HolbuildTacticCompat.delay_tactic (fn () => ("]]

fun factories_sml NONE = "NONE"
  | factories_sml (SOME code) = "SOME (" ^ code ^ ")"

(* With the proof runtime installed, the save is timed as its holsave. *)
fun save_context_line timed {label, context_path, context_ok} =
  let
    val save =
      String.concat
        ["HolbuildCheckpointSaveRuntime.save_context_checkpoint {label = ",
         HolbuildToolchain.sml_string label,
         ", default_share = false, path = ", HolbuildToolchain.sml_string context_path,
         ", ok_text = ", HolbuildToolchain.sml_string context_ok,
         ", depth = HolbuildRuntime.save_hierarchy_depth ()}"]
  in
    if timed then "\nval _ = HolbuildProofRuntime.save_declaration_context (fn () => " ^
                  "HolbuildProofRuntime.timed_hol_phase \"holsave\" (fn () => " ^ save ^ "));\n"
    else "\nval _ = " ^ save ^ ";\n"
  end

fun runtime_lines lines =
  String.concat (map (fn line => line ^ "\n") lines)

(* The goal is printed from inside the Termination tactic: deriving it with a
   second Defn.Hol_defn would advance HOL's theorem numbering, so the theory
   would differ from an uninstrumented build.  A definition that fails before
   HOL runs its tactic prints no goal, so each definition first prints a start
   marker; an earlier definition's goal is then not reported for it. The end
   marker clears the goal once the definition returns successfully. *)
val termination_runtime_lines =
  ["structure HolbuildTerminationDiagnosticsRuntime = struct",
   "fun print_line text = HolbuildBoundedOutput.print (text ^ \"\\n\")",
   "fun assumptions_text [] = \"\"",
   "  | assumptions_text asms = String.concat (map (fn tm => \"asm: \" ^ Parse.term_to_string tm ^ \"\\n\") asms)",
   "fun goal_text (asms, concl) = assumptions_text asms ^ \"goal: \" ^ Parse.term_to_string concl",
   "fun marker name start = String.concat [\"holbuild termination condition goal for \", name, \" at \", Int.toString start, \":\"]",
   "fun print_goal name start text = (print_line (marker name start); print_line text; print_line \"holbuild termination condition goal end\")",
   "fun begin_definition name start = print_line (String.concat [\"holbuild termination definition start for \", name, \" at \", Int.toString start])",
   "fun end_definition name start = print_line (String.concat [\"holbuild termination definition end for \", name, \" at \", Int.toString start])",
   "fun report_goal name start tac =",
   "  HolbuildTacticCompat.lift_context_tactic (fn ctxt => fn g =>",
   "    (print_goal name start (goal_text g); HolbuildTacticCompat.run_tactic ctxt tac g))",
   "end;"]

fun termination_runtime_prelude [] = ""
  | termination_runtime_prelude _ = runtime_lines termination_runtime_lines

fun option_real_sml NONE = "NONE : real option"
  | option_real_sml (SOME r) = "SOME " ^ Real.toString r

fun option_string_sml NONE = "NONE : string option"
  | option_string_sml (SOME s) = "SOME " ^ HolbuildToolchain.sml_string s

fun proof_ir_runtime_helper_path () =
  case OS.Process.getEnv "HOLBUILD_PROOF_IR_RUNTIME" of
      SOME path => path
    | NONE => OS.Path.concat(HolbuildRuntimePaths.runtime_root (), "sml/proof_runtime.sml")

fun use_runtime path = "HolbuildRuntime.use " ^ HolbuildToolchain.sml_string path

fun use_runtime_source relative =
  use_runtime (OS.Path.concat(HolbuildRuntimePaths.runtime_root (), relative))

fun if_structure_missing name body =
  "if Option.isSome (#lookupStruct PolyML.globalNameSpace " ^
  HolbuildToolchain.sml_string name ^ ") then () else " ^ body

fun use_checkpoint_save_runtime () =
  if_structure_missing "HolbuildCheckpointSaveRuntime"
    (use_runtime_source "sml/checkpoint_save_runtime.sml")

fun declaration_timing_prelude timeout_marker =
  runtime_lines
    ["val _ = " ^ if_structure_missing "HolbuildSha256" (use_runtime_source "sml/sha256.sml") ^ ";",
     "val _ = " ^ use_checkpoint_save_runtime () ^ ";",
     "val _ = " ^ if_structure_missing "HolbuildProbePoints" (use_runtime_source "sml/probe_points_runtime.sml") ^ ";",
     "val _ = HolbuildProbePoints.load (Option.map OS.Path.dir (" ^ option_string_sml timeout_marker ^ "));",
     "val _ = OS.Process.atExit HolbuildProbePoints.finish_declarations;"]

val script_clock_file = ".hol/holbuild-script-clock.sml"

fun runtime_install_lines {checkpoint_enabled, context_checkpoints, share_failed_prefix, checkpoint_seconds, tactic_timeout, heavy_tactic_timeout, timeout_marker, termination_repl, scan_failures, goal_differences, trace_all} =
  ["val _ = HolbuildProofRuntime.install {checkpoint_enabled = " ^
     (if checkpoint_enabled then "true" else "false") ^
     ", context_checkpoints = " ^ (if context_checkpoints then "true" else "false") ^
     ", share_failed_prefix = " ^ (if share_failed_prefix then "true" else "false") ^
     ", checkpoint_seconds = " ^ Real.toString checkpoint_seconds ^
     ", tactic_timeout = " ^ option_real_sml tactic_timeout ^
     ", heavy_tactic_timeout = " ^ option_real_sml heavy_tactic_timeout ^
     ", timeout_marker = " ^ option_string_sml timeout_marker ^
     ", termination_repl = " ^ option_string_sml termination_repl ^
     ", plan_theorem = NONE : string option" ^
     ", goal_differences = " ^ Bool.toString goal_differences ^
     ", trace_all = " ^ (if trace_all then "true" else "false") ^
     ", plan_only_marker = NONE : string option};",
   "val _ = HolbuildBindScriptDiagnostic " ^ HolbuildToolchain.sml_string script_clock_file ^ ";"] @
  (case (scan_failures, timeout_marker) of
       (SOME ({directory, groups, ...} : scan), SOME path) =>
         let
           fun group (start, {key, digest, resumes}) =
             "(" ^ Int.toString start ^ ", {key = " ^ HolbuildToolchain.sml_string key ^
             ", digest = " ^ HolbuildToolchain.sml_string digest ^
             ", resumes = " ^ HolbuildToolchain.sml_list resumes ^ "})"
         in
           ["val _ = HolbuildProofRuntime.install_scan " ^
            HolbuildToolchain.sml_string (OS.Path.concat (OS.Path.dir path, "holbuild-failure-scan")) ^
            " " ^ HolbuildToolchain.sml_string directory ^
            " [" ^ String.concatWith ", " (map group groups) ^ "];"]
         end
     | _ => [])

(* A process resuming from a heap that holds the save runtime starts its
   share of the theory's CPU time here, as loading checkpoint_save_runtime.sml
   does.  It doesn't load that file again: a second HolbuildCheckpointSaveRuntime
   would have its own context gate, apart from the one the proof runtime the
   heap holds was compiled against. *)
val resume_theory_cpu_line =
  "val _ = if Option.isSome (!HolbuildTheoryCpuState.carried) andalso \
  \Bool.not (Option.isSome (!HolbuildTheoryCpuState.since)) \
  \then HolbuildTheoryCpuState.since := SOME (HolbuildCheckpointSaveRuntime.process_cpu ()) else ();"

(* For a script that doesn't install the proof runtime: the save runtime
   alone, its context gate started at the build's checkpoint_seconds. *)
fun checkpoint_save_runtime_prelude checkpoint_seconds =
  runtime_lines
    ["val _ = " ^ use_checkpoint_save_runtime () ^ ";",
     resume_theory_cpu_line,
     "val _ = HolbuildCheckpointSaveRuntime.reset_context_checkpoint_gate " ^
       Real.toString checkpoint_seconds ^ ";"]

(* A heap saved after the proof runtime was installed (a theorem-context
   checkpoint, say) already holds it: its key includes the runtime's identity,
   so it is the same runtime, and the script only reinstalls it.  Otherwise
   the script compiles it against the save runtime already in the heap when
   available, so proof and declaration checkpoints share one context gate. *)
fun runtime_prelude config =
  let
    val loads =
      [use_runtime_source "sml/diagnostic_limits.sml",
       if_structure_missing "HolbuildSha256" (use_runtime_source "sml/sha256.sml"),
       use_runtime_source "sml/proof_ir_types.sml",
       use_checkpoint_save_runtime (),
       use_runtime_source "sml/probe_points_runtime.sml",
       use_runtime_source "sml/tactic_compat_runtime.sml",
       use_runtime (proof_ir_runtime_helper_path ())]
    val load_line =
      "val _ = " ^
      if_structure_missing "HolbuildProofRuntime" ("(" ^ String.concatWith "; " loads ^ ")") ^ ";"
  in
    runtime_lines (load_line :: resume_theory_cpu_line :: runtime_install_lines config)
  end

(* For a script resumed from a failed-prefix checkpoint, whose heap holds the
   proof runtime. *)
fun runtime_reinstall_prelude config =
  runtime_lines (resume_theory_cpu_line :: runtime_install_lines config)

(* HOL's source parser reads top-level `#(FILE="...")` and `#(LINE=...)`
   declarations as location pragmas.  Staged scripts use them so that the
   locations HOL records for theorems name the source script and its lines
   rather than the instrumented copy. *)
fun file_pragma source_name =
  "#(FILE=" ^ HolbuildToolchain.sml_string source_name ^ ")\n"

type position = {offset : int, line : int, col : int}

val start_position : position = {offset = 0, line = 1, col = 1}

(* Advance from an earlier position, so that a forward walk over the source
   stays linear in its size. *)
fun advance_position source (position as {offset, ...} : position) target =
  if target < offset then advance_position source start_position target
  else
    let
      fun loop i line col =
        if i >= target then {offset = target, line = line, col = col}
        else if String.sub(source, i) = #"\n" then loop (i + 1) (line + 1) 1
        else loop (i + 1) line (col + 1)
    in
      loop offset (#line position) (#col position)
    end

(* Emitted at the start of an output line: the text after the pragma starts
   at line and col of the source.  The pragma takes a line of its own, since
   HOL recognises declarations such as `Theory` only at the start of a line;
   for source line 1 that means claiming line 0 for the pragma. *)
fun line_pragma ({line, col, ...} : position) =
  if line = 0 then
    let val pragma = "#(LINE=0)"
    in pragma ^ CharVector.tabulate (Int.max (0, col - 1 - size pragma), fn _ => #" ") end
  else "#(LINE=" ^ Int.toString (line - 1) ^ ")\n" ^ CharVector.tabulate (col - 1, fn _ => #" ")

datatype script_fragment = Generated of string | SourceSlice of int * int

(* Number only the copied fragments. A pragma within a copy starts a new
   range because it resets both the original and staged line counters. *)
fun stage_source source line_pragmas fragments =
  let
    val content = ref ([] : string list)
    val ranges = ref ([] : (int * int * int) list)
    val staged = ref 0
    val position = ref start_position
    val pending = ref line_pragmas
    fun write text = (content := text :: !content; staged := !staged + size text)
    fun pragma ({offset, line, col} : {offset : int, line : int, col : int option}) =
      let val prior = advance_position source (!position) offset
      in position := {offset = offset, line = line, col = Option.getOpt (col, #col prior)} end
    fun add mark_first original_first original_last =
      if original_first >= original_last then () else
      let
        val here = advance_position source (!position) original_first
        val mark_last = mark_first + original_last - original_first
      in
        position := here;
        ranges := (mark_first, mark_last, #line here) :: !ranges
      end
    fun mark base first last at =
      case !pending of
          next :: rest =>
            let val offset = #offset next in
              if offset >= last then add (base + at - first) at last
              else
                (add (base + at - first) at offset;
                 pragma next;
                 pending := rest;
                 mark base first last (Int.max (at, offset)))
            end
        | [] => add (base + at - first) at last
    fun fragment (Generated text) = write text
      | fragment (SourceSlice (first, last)) =
          (mark (!staged) first last first;
           write (String.substring (source, first, last - first)))
  in
    List.app fragment fragments;
    {text = String.concat (rev (!content)), ranges = rev (!ranges)}
  end

fun source_line_pragma source offset =
  line_pragma (advance_position source start_position offset)

fun line_at source offset = #line (advance_position source start_position offset)

(* Placed before holbuild's own code at the top of a staged script: it numbers
   that code past the end of the source, so an error in it is not reported at
   a line of the source. *)
fun generated_code_pragma source =
  "#(LINE=" ^ Int.toString (line_at source (size source) + 1) ^ ")\n"

datatype instrument_event =
  CheckpointEvent of checkpoint
| DeclarationCheckpointEvent of declaration_checkpoint
| DeclarationTimingEvent of {start : int, boundary : int, begin : bool}
| TerminationEvent of termination * checkpoint option

(* How a pipelined build runs a theorem's or `Resume` block's proof (see
   HolbuildDeferred): in place, deferred alone, or deferred with the
   `Resume` blocks of the theorem, given the labels they resume and how
   many there are, as the block THEOREM[LABEL] of that group. *)
datatype deferral =
  Inline
| Defer
| DeferGroup of {labels : string list, resumes : int}
| DeferResume of {theorem : string, label : string}

fun start_scan_proof scan checkpoint =
  case Option.mapPartial (fn ({entry, ...} : scan) => entry checkpoint) scan of
      NONE => ("", "")
    | SOME {key, owner} =>
        ("val _ = HolbuildProofRuntime.begin_scan_proof {key = " ^
         HolbuildToolchain.sml_string key ^ ", owner = " ^
         HolbuildToolchain.sml_string owner ^ ", resume = " ^
         Bool.toString (#kind checkpoint = "resume") ^ ", start = " ^
         Int.toString (#theorem_start checkpoint) ^ "};\n",
         "val _ = HolbuildProofRuntime.finish_scan_proof ();\n")

(* DEFER: how a pipelined build runs a theorem's proof.  A deferred proof
   keeps its precompiled steps (its factories), so no step is compiled
   after the script has run, where later bindings would shadow the
   theorem's; a theorem without them is not deferred, nor is a group with
   a block without them (build_exec's checkpoint_deferral). *)
fun instrument ({source, source_name, start_offset, checkpoints, declaration_checkpoints, terminations, declarations = {spans, line_pragmas}, probe_points, save_checkpoints, context_checkpoints, share_failed_prefix, checkpoint_seconds, tactic_timeout, heavy_tactic_timeout, timeout_marker, termination_repl, scan_failures, goal_differences, trace_all, runtime_installed, defer} :
                {source : string, source_name : string, start_offset : int, checkpoints : checkpoint list,
                 declaration_checkpoints : declaration_checkpoint list,
                 terminations : termination list, declarations : declaration_scan, probe_points : bool, save_checkpoints : bool,
                 context_checkpoints : bool, share_failed_prefix : bool,
                 checkpoint_seconds : real,
                 tactic_timeout : real option, heavy_tactic_timeout : real option,
                 timeout_marker : string option,
                 termination_repl : string option, scan_failures : scan option,
                 goal_differences : bool,
                 trace_all : bool,
                 runtime_installed : bool,
                 defer : checkpoint -> deferral}) =
  let
    val n = size source
    (* Once: it walks the whole source, and every theorem's factories use it. *)
    val code_pragma = generated_code_pragma source
    val deferred = ref 0
    fun one_line text = String.map (fn #"\n" => #" " | c => c) text
    fun source_slice i j = SourceSlice (i, j)
    fun active_checkpoint ({boundary, ...} : checkpoint) = boundary > start_offset
    fun active_declaration_checkpoint ({boundary, ...} : declaration_checkpoint) = boundary > start_offset
    fun active_termination ({definition_start, ...} : termination) = definition_start >= start_offset
    val (termination_checkpoints, proof_checkpoints) =
      List.partition (fn cp => #kind cp = "termination") (List.filter active_checkpoint checkpoints)
    val active_checkpoints = proof_checkpoints
    val terminations_by_start = List.foldl
      (fn (cp, table) => Redblackmap.insert (table, #theorem_start cp, cp))
      (Redblackmap.mkDict Int.compare) termination_checkpoints
    val active_declaration_checkpoints = List.filter active_declaration_checkpoint declaration_checkpoints
    val active_terminations = List.filter active_termination terminations
    fun event_start (CheckpointEvent ({theorem_start, ...} : checkpoint)) = theorem_start
      | event_start (DeclarationCheckpointEvent ({boundary, ...} : declaration_checkpoint)) = boundary
      | event_start (TerminationEvent ({definition_start, ...}, _)) = definition_start
      | event_start (DeclarationTimingEvent {start, boundary, begin}) = if begin then start else boundary
    fun priority (DeclarationTimingEvent {begin = false, ...}) = 1
      | priority (DeclarationTimingEvent {begin = true, ...}) = 2
      | priority (CheckpointEvent _) = 3
      | priority (TerminationEvent _) = 3
      | priority (DeclarationCheckpointEvent _) = 0
    fun compare_event (a, b) =
      case Int.compare (event_start a, event_start b) of
          EQUAL => Int.compare (priority a, priority b)
        | order => order
    fun sorted_events () =
      HolbuildBuildPlan.sort_pairs compare_event (rev
        (map CheckpointEvent active_checkpoints @
         map DeclarationCheckpointEvent active_declaration_checkpoints @
         map (fn t => TerminationEvent (t, Redblackmap.peek (terminations_by_start, #definition_start t)))
             active_terminations @
         List.concat (map (fn (start, stop) =>
           if start < start_offset then [] else
           [DeclarationTimingEvent {start = start, boundary = stop, begin = true},
            DeclarationTimingEvent {start = start, boundary = stop, begin = false}]) spans)))
    fun runtime_config () =
      {checkpoint_enabled = save_checkpoints,
       context_checkpoints = context_checkpoints,
       share_failed_prefix = share_failed_prefix,
       checkpoint_seconds = checkpoint_seconds,
       tactic_timeout = tactic_timeout,
       heavy_tactic_timeout = heavy_tactic_timeout,
       timeout_marker = timeout_marker,
       termination_repl = termination_repl,
       scan_failures = scan_failures,
       goal_differences = goal_differences, trace_all = trace_all}
    val proof_runtime =
      probe_points orelse not (null active_checkpoints andalso null active_terminations) orelse
      (not (null spans) andalso not (null active_declaration_checkpoints))
    fun prelude () =
      (if runtime_installed then ""
       else if proof_runtime then runtime_prelude (runtime_config ())
       else
         (* Even with no checkpoints left to save, a resume starts its share
            of the theory's CPU time. *)
         (if start_offset > 0 orelse not (null active_declaration_checkpoints)
          then checkpoint_save_runtime_prelude checkpoint_seconds else "") ^
         (if null spans then "" else declaration_timing_prelude timeout_marker)) ^
      termination_runtime_prelude active_terminations
    val position = ref start_position
    val timing_position = ref start_position
    val pending_pragmas = ref line_pragmas
    fun before_offset offset apply =
      let
        fun consume (remaining as (pragma as {offset = at, ...}) :: rest) =
              if at < offset then (apply pragma; consume rest) else remaining
          | consume [] = []
      in pending_pragmas := consume (!pending_pragmas) end
    fun resume_at offset =
      (before_offset offset (fn _ => ());
       position := advance_position source (!position) offset;
       timing_position := !position;
       line_pragma (!position))
    (* Timing hooks keep the location that the script established since the
       last restore from ordinary checkpoint instrumentation. *)
    fun timing_at offset =
      if null line_pragmas then resume_at offset
      else
        (before_offset offset (fn {offset, line, col} =>
           let val prior = advance_position source (!timing_position) offset
           in timing_position := {offset = offset, line = line, col = Option.getOpt (col, #col prior)} end);
         timing_position := advance_position source (!timing_position) offset;
         line_pragma (!timing_position))
    fun factories_arg factories = " (let\n" ^ code_pragma ^ "in " ^ factories_sml factories ^ " end)"
    fun staged_checkpoint_arg NONE _ = " NONE"
      | staged_checkpoint_arg (SOME cp) ({name, scope, ...} : termination) =
          " (SOME (" ^ HolbuildToolchain.sml_string (#failed_prefix_path cp) ^ ", " ^
          HolbuildToolchain.sml_string (#failed_prefix_ok cp) ^
          ", HolbuildTerminationCheckpointRuntime.prepare " ^ HolbuildToolchain.sml_string name ^
          " [" ^ String.concatWith ", " (map HolbuildToolchain.sml_string scope) ^ "]))"

    fun termination_tactic_suffix checkpoint (termination as {in_local, proof_ir_plan, ...} : termination) =
      case proof_ir_plan of
          NONE => "))"
        | SOME (_, factories) =>
            ")))" ^ factories_arg (if in_local then SOME factories else NONE) ^
            staged_checkpoint_arg checkpoint termination ^ ")))"
    val staged_runtime_emitted = ref false
    fun staged_runtime NONE = ""
      | staged_runtime (SOME _) =
          if !staged_runtime_emitted then ""
          else
            (staged_runtime_emitted := true;
             runtime_lines
               ["val _ = " ^ if_structure_missing "HolbuildTerminationCheckpointRuntime"
                 (use_runtime_source "sml/termination_checkpoint_runtime.sml") ^ ";"])
    fun loop pos events acc =
      case events of
          [] => rev (source_slice pos n :: acc)
        | CheckpointEvent (checkpoint as {theorem_start, boundary, tactic_start, tactic_end, ...}) :: rest =>
            if boundary <= start_offset then loop pos rest acc
            else
              let
                val theorem_pragma = resume_at theorem_start
                val boundary_pragma = resume_at boundary
                fun emit setup opening closing after =
                  loop boundary rest
                    (Generated boundary_pragma ::
                     Generated ("\n" ^ after) ::
                     source_slice tactic_end boundary ::
                     Generated closing ::
                     source_slice tactic_start tactic_end ::
                     Generated opening ::
                     source_slice theorem_start tactic_start ::
                     Generated (setup ^ theorem_pragma) ::
                     source_slice pos theorem_start ::
                     acc)
                fun next () = let val k = !deferred in deferred := k + 1; Int.toString k end
                fun inline () =
                  let
                    val in_local = #in_local checkpoint
                    val factories =
                      if in_local orelse not (null (#proof_attrs checkpoint))
                      then #proof_ir_factories checkpoint else NONE
                    val (begin_record, finish_record) = start_scan_proof scan_failures checkpoint
                  in
                    emit (begin_record ^ begin_theorem_line checkpoint)
                         "HolbuildProofRuntime.proof_ir_tactic (fn () => ("
                         ("))" ^ factories_arg factories)
                         (finish_record ^ "val _ = HolbuildProofRuntime.finish_theorem_declaration();\n")
                  end
              in
                case (defer checkpoint, #proof_ir_factories checkpoint) of
                    (Inline, _) => inline ()
                  | (_, NONE) => inline ()
                  | (deferral, SOME code) =>
                      (* The runtime learns which theorem it proves when
                         the proof runs (`begin_theorem` inside the setup
                         thunk), written on one line so the tactic keeps
                         its own lines. *)
                      emit ""
                           (String.concat
                              [case deferral of
                                   DeferGroup {labels, resumes} =>
                                     String.concatWith " "
                                       ["HolbuildDeferred.defer_group_steps", next (),
                                        HolbuildToolchain.sml_string (#name checkpoint),
                                        HolbuildToolchain.sml_list labels, Int.toString resumes]
                                 | DeferResume {theorem, label} =>
                                     String.concatWith " "
                                       ["HolbuildDeferred.defer_resume_steps",
                                        HolbuildToolchain.sml_string theorem, HolbuildToolchain.sml_string label]
                                 | _ =>
                                     String.concatWith " "
                                       ["HolbuildDeferred.defer_steps", next (),
                                        HolbuildToolchain.sml_string (#name checkpoint)],
                               " (fn () => let ", one_line (begin_theorem_line checkpoint),
                               "in () end) (fn () => HolbuildProofRuntime.proof_ir_tactic (fn () => ("])
                           ("))" ^ factories_arg (SOME code) ^ ")")
                           ""
              end
        | DeclarationCheckpointEvent (declaration_checkpoint as {boundary, ...}) :: rest =>
            if boundary <= start_offset orelse boundary < pos then loop pos rest acc
            else
              loop boundary rest
                (Generated (resume_at boundary) ::
                 Generated (save_context_line proof_runtime
                   {label = "definition_context:" ^ #safe_name declaration_checkpoint,
                    context_path = #context_path declaration_checkpoint,
                    context_ok = #context_ok declaration_checkpoint}) ::
                 source_slice pos boundary ::
                 acc)
        | (event as DeclarationTimingEvent {start, boundary, begin}) :: rest =>
            let
              val offset = event_start event
              val call = if begin then "begin_declaration " ^ Int.toString start ^ " " ^ Int.toString boundary
                         else "end_declaration ()"
            in
              if offset < pos then loop pos rest acc
              else loop offset rest
                (Generated ("\nval _ = HolbuildProbePoints." ^ call ^ ";\n" ^ timing_at offset) ::
                 source_slice pos offset :: acc)
            end
        | TerminationEvent (termination as {definition_start, boundary, tactic_start, tactic_end, ...}, checkpoint) :: rest =>
            if definition_start < pos then loop pos rest acc
            else
              let
                val definition_pragma = resume_at definition_start
                val boundary_pragma = resume_at boundary
              in
                loop boundary rest
                (Generated (end_termination_line termination ^ boundary_pragma) ::
                 source_slice tactic_end boundary ::
                 Generated (termination_tactic_suffix checkpoint termination) ::
                 source_slice tactic_start tactic_end ::
                 Generated (termination_tactic_prefix termination) ::
                 source_slice definition_start tactic_start ::
                 Generated (staged_runtime checkpoint ^ begin_termination_line termination ^ definition_pragma) ::
                 source_slice pos definition_start ::
                 acc)
              end
    val prelude_text = prelude () ^
      (if runtime_installed orelse null spans then ""
       else "val _ = HolbuildAbortDeclaration := HolbuildProbePoints.abort_declaration;\n")
    val start_pragma = resume_at start_offset
  in
    Generated (code_pragma ^ prelude_text ^ file_pragma source_name ^ start_pragma) ::
    loop start_offset (sorted_events ()) []
  end

end
end
