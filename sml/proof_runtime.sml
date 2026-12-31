(* A functor since a loaded Poly/ML module may hold no mutable state: see
   exec/proof_runtime_module.sml. *)
functor HolbuildProofRuntimeOf
  (structure HolbuildRuntime : sig
     val on_edit_exception : (exn -> unit) ref
     val on_edit_script_failure : (unit -> unit) ref
     val is_scan_export_rejection : (exn -> bool) ref
     val on_scan_interrupt : (unit -> unit) ref
     val restore_prover : unit -> unit
   end
   structure HolbuildCheckpointSaveRuntime : sig
     val env_bool : string -> bool option
     val remove_file : string -> unit
     val file_exists : string -> bool
     val rename_file : string -> string -> unit
     val ok_path : string -> string
     val write_text_atomically : string -> string -> unit
     val checkpoint_io_failure : exn -> bool
     val warn_checkpoint_failure : string -> string -> exn -> unit
     val discard_checkpoint : string -> unit
     val save_checkpoint : {label : string, default_share : bool, path : string, ok_text : string, depth : int} -> unit
     val save_context_checkpoint : {label : string, default_share : bool, path : string, ok_text : string, depth : int} -> unit
     val reset_context_checkpoint_gate : real -> unit
   end) =
struct

structure HolbuildProbePoints =
  HolbuildProbePointsOf (structure HolbuildCheckpointSaveRuntime = HolbuildCheckpointSaveRuntime)

(* Print the actual termination goal without running the definition again.
   Start and end markers delimit it even if another definition fails before
   reaching its tactic. *)
structure TerminationDiagnostics =
struct
  fun print_line text = HolbuildBoundedOutput.print (text ^ "\n")

  fun goal_text (asms, concl) =
    String.concat (List.map (fn tm => "asm: " ^ Parse.term_to_string tm ^ "\n") asms) ^
    "goal: " ^ Parse.term_to_string concl

  fun print_goal name start text =
    (print_line ("holbuild termination condition goal for " ^ name ^ " at " ^ Int.toString start ^ ":");
     print_line text;
     print_line "holbuild termination condition goal end")

  fun begin_definition name start =
    print_line ("holbuild termination definition start for " ^ name ^ " at " ^ Int.toString start)

  fun end_definition name start =
    print_line ("holbuild termination definition end for " ^ name ^ " at " ^ Int.toString start)

  fun report_goal name start tac =
    HolbuildTacticCompat.lift_context_tactic (fn ctxt => fn goal =>
      (print_goal name start (goal_text goal); HolbuildTacticCompat.run_tactic ctxt tac goal))
end

(* context_checkpoints: save a context after each theorem (the build's
   targets do; other theories save only failed prefixes).
   share_failed_prefix: the process started from the toolchain's base state
   with no deps heap, so a failed prefix carries every ancestor and is
   compacted before it is saved.
   restored: the process started from a state an earlier run saved. *)
type config = {checkpoint_enabled : bool,
               context_checkpoints : bool,
               share_failed_prefix : bool,
               restored : bool,
               checkpoint_seconds : real,
               tactic_timeout : real option,
               heavy_tactic_timeout : real option,
               timeout_marker : string option,
               termination_repl : string option,
               plan_theorem : string option,
               goal_differences : bool,
               trace_all : bool,
               plan_only_marker : string option}

type scan_config = {dir: string, record_dir: string}
val scan_config = ref (NONE : scan_config option)
val scan_started = ref (NONE : Time.time option)
val scan_limit = ref (NONE : LargeInt.int option)
val scan_assumptions = ref ([] : string list)
val scan_skipped = ref ([] : string list)
type failure_saver = {finish : bool -> unit, close_in_child : unit -> unit}
val pending_scan_point = ref (NONE : failure_saver option)
val scan_failure_at = ref (NONE : Time.time option)
val scan_probe_interrupted = ref false
type rendered_goals = {text: string, interrupted: bool}
type scan_failure = {at: Time.time, tactic: string, span: (int * int) option, goals: rendered_goals}
type hint_failure = {terms : Abbrev.goal list, text : string}
val edit_hints = ref (NONE : hint_failure option)
fun clear_edit_hints () = edit_hints := NONE

val scan_report = ref (NONE : scan_failure option)
val scan_reporting = ref (NONE : ({tactic: string, span: (int * int) option} -> rendered_goals -> Abbrev.goal list -> unit) option)

fun scanning () = isSome (!scan_started)

local
  type proof = {key: string, owner: string, resume: bool, start: int}
  type opening = {start: int, hypothesis: Term.term, can_skip: bool}
  type plan = {key: string, digest: string, resumes: string list}
  type members = (string, string list) Redblackmap.dict
  val current = ref (NONE : (proof * string list option) option)
  val openings = ref (Redblackmap.mkDict (Lib.pair_compare (String.compare, String.compare))
                      : (string * string, opening) Redblackmap.dict)
  val plans = ref (Redblackmap.mkDict Int.compare : (int, plan) Redblackmap.dict)
  val groups = ref (Redblackmap.mkDict Int.compare : (int, members option) Redblackmap.dict)

  fun record_path ({record_dir, ...} : scan_config) key =
    OS.Path.concat (record_dir, key)

  fun read_record config key =
    let val input = TextIO.openIn (record_path config key)
    in
      SOME (TextIO.inputAll input before TextIO.closeIn input)
      handle e => (TextIO.closeIn input; raise e)
    end
    handle IO.Io _ => NONE | OS.SysErr _ => NONE

  fun write_record config key text =
    let
      val path = record_path config key
      val pid = SysWord.toString (Posix.Process.pidToWord (Posix.ProcEnv.getpid ()))
      val tmp = path ^ "." ^ pid ^ ".tmp"
      val output = TextIO.openOut tmp
    in
      (TextIO.output (output, text); TextIO.closeOut output; OS.FileSys.rename {old = tmp, new = path})
      handle e => (TextIO.closeOut output handle IO.Io _ => ();
                   HolbuildCheckpointSaveRuntime.remove_file tmp; raise e)
    end
    handle IO.Io _ => () | OS.SysErr _ => ()

  fun live_opening owner =
    let val name = (Theory.current_theory (), owner)
    in
      Option.mapPartial
        (Option.filter (fn {hypothesis, ...} => !boolLib.slab_owner_lookup hypothesis = SOME name))
        (Redblackmap.peek (!openings, name))
    end

  fun read_labels config key tag =
    case Option.map (String.fields (fn c => c = #"\n")) (read_record config key) of
        SOME (kind :: encoded) =>
          if kind <> tag then NONE
          else
            let val labels = List.mapPartial String.fromString encoded
            in if length labels = length encoded then SOME labels else NONE end
      | _ => NONE

  fun write_labels config key tag labels =
    write_record config key (String.concatWith "\n" (tag :: map String.toString labels))

  fun checked_group config start =
    case Redblackmap.peek (!groups, start) of
        SOME checked => checked
      | NONE =>
          let
            fun collect _ [] members = SOME members
              | collect digest (member :: rest) members =
                  case read_labels config member digest of
                      NONE => NONE
                    | SOME labels => collect digest rest (Redblackmap.insert (members, member, labels))
            val checked =
              case Redblackmap.peek (!plans, start) of
                  SOME {key, digest, resumes} =>
                    (case read_labels config key "theorem" of
                         SOME (_ :: _) => collect digest resumes (Redblackmap.mkDict String.compare)
                       | _ => NONE)
                | NONE => NONE
          in groups := Redblackmap.insert (!groups, start, checked); checked end

  fun assume goal = Thm.mk_oracle_thm "holbuild_diagnostic_admit" goal

  (* As in deferred groups, a distinct closed goal keeps two groups
     with the same label from sharing a suspension hypothesis. *)
  fun assume_suspension _ [] goal = assume goal
    | assume_suspension start labels (asms, conclusion) =
        let
          val suspendlabel = Term.prim_mk_const {Thy = "marker", Name = "suspendlabel"}
          val (label_type, _) = Type.dom_rng (Term.type_of suspendlabel)
          fun digit #"0" = boolSyntax.T
            | digit _ = boolSyntax.mk_neg boolSyntax.F
          val body = boolSyntax.list_mk_conj (map digit (String.explode (Int.fmt StringCvt.BIN start)))
          fun hypothesis label =
            Term.mk_comb (Term.mk_comb (suspendlabel, Term.mk_var ("0 " ^ label, label_type)), body)
        in assume (map hypothesis labels @ asms, conclusion) end
in
  fun reset_scan_proofs () =
    (current := NONE;
     (* Restorable checkpoints bind the source up to their save point,
        so saved opener offsets identify the fresh plan entries. *)
     plans := Redblackmap.mkDict Int.compare;
     groups := Redblackmap.mkDict Int.compare)

  fun install_scan_groups entries =
    plans := List.foldl (fn ((start, group), table) => Redblackmap.insert (table, start, group))
      (Redblackmap.mkDict Int.compare) entries

  fun begin_scan_proof proof = current := SOME (proof, NONE)

  fun complete_scan_proof kind name start dummy th =
    if kind <> "theorem" andalso not (isSome (!current)) then ()
    else
      let
        val suspensions = List.mapPartial
          (fn h => Option.map (fn (label, _) => (label, h)) (boolLib.dest_suspended h)) (Thm.hyp th)
        val _ =
          case (kind, suspensions) of
              ("theorem", (_, hypothesis) :: _) =>
                openings := Redblackmap.insert (!openings, (Theory.current_theory (), name),
                  {start = start, hypothesis = hypothesis, can_skip = dummy orelse not (scanning ())})
            | _ => ()
      in
        case !current of
            SOME (proof, _) => if dummy then () else current := SOME (proof, SOME (map #1 suspensions))
          | NONE => ()
      end

  fun finish_scan_proof () =
    (case (!scan_config, !current) of
         (SOME config, SOME ({key, owner, resume, ...}, SOME labels)) =>
           if resume then
             Option.app (fn {start, ...} =>
               Option.app (fn {digest, ...} => write_labels config key digest labels)
                 (Redblackmap.peek (!plans, start))) (live_opening owner)
           else write_labels config key "theorem" labels
       | _ => ();
     current := NONE)

  fun forget_scan_proof () =
    (case (!scan_config, !current) of
         (SOME config, SOME ({key, ...}, _)) =>
           HolbuildCheckpointSaveRuntime.remove_file (record_path config key)
       | _ => ();
     current := NONE)

  fun skip_scan_proof goal =
    if not (scanning ()) then NONE
    else
      case (!scan_config, !current) of
          (SOME config, SOME ({key, owner, resume, start}, _)) =>
            if resume then
              (case live_opening owner of
                   SOME {start = opener, can_skip = true, ...} =>
                     Option.map (fn labels => assume_suspension start labels goal)
                       (Option.mapPartial (fn members => Redblackmap.peek (members, key))
                         (checked_group config opener))
                 | _ => NONE)
            else
              (case read_labels config key "theorem" of
                   SOME [] => SOME (assume goal)
                 | SOME labels =>
                     if isSome (checked_group config start) then
                       let val th = assume_suspension start labels goal
                       in complete_scan_proof "theorem" owner start true th; SOME th end
                     else NONE
                 | NONE => NONE)
        | _ => NONE
end

fun scan_write file text =
  case !scan_config of
      NONE => ()
    | SOME {dir, ...} =>
        HolbuildCheckpointSaveRuntime.write_text_atomically (OS.Path.concat (dir, file)) text

fun finish_scan_point reported =
  let val pending = !pending_scan_point
  in pending_scan_point := NONE; Option.app (fn {finish, ...} => finish reported) pending end

fun stop_scan why =
  (scan_write "stop" why; OS.Process.exit OS.Process.failure)

fun check_scan_limit at =
  Option.app (fn deadline => if Time.toMicroseconds at >= deadline then stop_scan "limit" else ()) (!scan_limit)

fun finish_scan () =
  if scanning () then (check_scan_limit (Time.now ()); stop_scan "end_of_file") else ()

val scan_export_hook = "holbuild failure scan"

(* HOL wraps a rejecting export listener in a Theory error. *)
fun is_scan_export_rejection (Feedback.HOL_ERR err) =
      scanning () andalso
      (case Feedback.origins_of err of
           {origin_structure = "Theory", origin_function = "hooks_or_abort", ...} :: _ =>
             String.isPrefix ("Hook " ^ scan_export_hook ^ " failed on event ") (Feedback.message_of err)
         | _ => false)
  | is_scan_export_rejection _ = false

fun install_scan dir record_dir groups =
  (scan_config := SOME {dir = dir, record_dir = record_dir};
   install_scan_groups groups;
   HolbuildProbePoints.first_failure_ready := scan_write "0.point";
   HolbuildRuntime.is_scan_export_rejection := is_scan_export_rejection;
   HolbuildRuntime.on_scan_interrupt := (fn () => if scanning () then scan_write "stop" "interrupted" else ());
   ignore (Listener.remove_listener Theory.delta_hook scan_export_hook);
   Theory.register_hook (scan_export_hook,
     fn TheoryDelta.ExportTheory _ => if scanning () then raise Fail "failure scan cannot export" else ()
      | _ => ()))

fun reset_scan () =
  (reset_scan_proofs ();
   scan_config := NONE;
   scan_started := NONE;
   scan_limit := NONE;
   scan_assumptions := [];
   scan_skipped := [];
   pending_scan_point := NONE;
   scan_failure_at := NONE;
   scan_probe_interrupted := false;
   scan_report := NONE;
   scan_reporting := NONE;
   HolbuildProbePoints.scan_capture := NONE;
   HolbuildProbePoints.first_failure_ready := (fn _ => ());
   HolbuildRuntime.is_scan_export_rejection := (fn _ => false);
   HolbuildRuntime.on_scan_interrupt := (fn () => ());
   ignore (Listener.remove_listener Theory.delta_hook scan_export_hook))

fun scan_print_budget () =
  case !scan_limit of
      SOME deadline =>
        let val remaining_us = LargeInt.max (0, LargeInt.min (5000000, deadline - Time.toMicroseconds (Time.now ())))
        in Real.fromLargeInt remaining_us / 1000000.0 end
    | NONE => 5.0

fun save_declaration_context save =
  if scanning () then () else save ()


datatype 'a traced_result = TraceOk of 'a | TraceError of exn

structure Settings : sig
  val install : config -> unit
  val checkpoint_enabled : unit -> bool
  val context_checkpoints : unit -> bool
  val tactic_timeout : unit -> real option
  val heavy_tactic_timeout : unit -> real option
  val timeout_marker : unit -> string option
  val plan_theorem : unit -> string option
  val goal_differences : unit -> bool
  val trace_all : unit -> bool
  val plan_only_marker : unit -> string option
  val take_prefix_share : unit -> bool
  val termination_repl : unit -> string option
  val clear_termination_repl : unit -> unit
end =
struct
  val settings = ref ({checkpoint_enabled = false, context_checkpoints = false,
    share_failed_prefix = false, restored = false, checkpoint_seconds = 0.0, tactic_timeout = NONE,
    heavy_tactic_timeout = NONE, timeout_marker = NONE, termination_repl = NONE,
    plan_theorem = NONE, goal_differences = false, trace_all = false, plan_only_marker = NONE} : config)
  val prefix_share = ref false
  val repl = ref (NONE : string option)

  fun install (config : config) =
    (settings := config;
     prefix_share := (#share_failed_prefix config orelse
                      isSome (HolbuildProbePoints.standalone_failed_prefix_depth ()));
     repl := #termination_repl config)

  fun checkpoint_enabled () = #checkpoint_enabled (!settings)
  fun context_checkpoints () = #context_checkpoints (!settings)
  fun tactic_timeout () = #tactic_timeout (!settings)
  fun heavy_tactic_timeout () = #heavy_tactic_timeout (!settings)
  fun timeout_marker () = #timeout_marker (!settings)
  fun plan_theorem () = #plan_theorem (!settings)
  fun goal_differences () = #goal_differences (!settings)
  fun trace_all () = #trace_all (!settings)
  fun plan_only_marker () = #plan_only_marker (!settings)

  fun take_prefix_share () = !prefix_share before prefix_share := false
  fun termination_repl () = !repl
  fun clear_termination_repl () = repl := NONE
end

type declaration =
  {kind : string, name : string, start : int, tactic_text : string,
   context_path : string, context_ok : string, failed_prefix_path : string,
   failed_prefix_ok : string, attrs : (string * string list) list, depth : int}
type context_checkpoint = {path : string, ok : string, depth : int}
type termination_completion =
  {ready : unit -> bool, observe : unit -> unit,
   finish : {interactive : bool} -> Thm.thm -> Thm.thm}

structure Declaration : sig
  val current : unit -> declaration option
  val set : declaration -> unit
  val begin : int -> declaration -> unit
  val proved : unit -> unit
  val finish : unit -> context_checkpoint option
  val forget : unit -> unit
  val epoch : unit -> int
  val set_epoch : int -> unit
  val plan : unit -> HolbuildProofIr.step list option
  val set_plan : HolbuildProofIr.step list option -> unit
  val tactic_text : unit -> string
  val set_tactic_text : string -> unit
  val completion : unit -> termination_completion option
  val set_completion : termination_completion option -> unit
  val repl_binding : unit -> (Thm.thm -> unit) option
  val set_repl_binding : (Thm.thm -> unit) option -> unit
end =
struct
  val info = ref (NONE : declaration option)
  val context = ref (NONE : context_checkpoint option)
  val proof_epoch = ref 0
  val proof_plan = ref (NONE : HolbuildProofIr.step list option)
  val tactic = ref ""
  val termination = ref (NONE : termination_completion option)
  val bind_termination = ref (NONE : (Thm.thm -> unit) option)

  fun current () = !info
  fun set supplied = info := SOME supplied
  fun proved () = info := NONE
  fun finish () = !context before context := NONE
  fun forget () = (proved (); ignore (finish ()))

  fun begin epoch (declaration as {context_path, context_ok, depth, ...} : declaration) =
    (proof_epoch := epoch;
     set declaration;
     context := (if context_path = "" then NONE
                 else SOME {path = context_path, ok = context_ok, depth = depth}))

  fun epoch () = !proof_epoch
  fun set_epoch value = proof_epoch := value
  fun plan () = !proof_plan
  fun set_plan value = proof_plan := value
  fun tactic_text () = !tactic
  fun set_tactic_text value = tactic := value
  fun completion () = !termination
  fun set_completion value = termination := value
  fun repl_binding () = !bind_termination
  fun set_repl_binding value = bind_termination := value
end

structure Failure : sig
  val reset : unit -> unit
  val span : unit -> (int * int) option
  val position : unit -> (int * string * string) option
  val printed : unit -> bool
  val mark_printed : unit -> unit
  val emitted : unit -> bool
  val mark_emitted : unit -> unit
  val with_span : int * int -> (unit -> 'a) -> 'a
  val with_position : int * string * string -> int * int -> (unit -> 'a) -> 'a
end =
struct
  type state = {span : (int * int) option, position : (int * string * string) option,
                printed : bool, emitted : bool}
  val empty : state = {span = NONE, position = NONE, printed = false, emitted = false}
  val state = ref empty

  fun reset () = state := empty
  fun span () = #span (!state)
  fun position () = #position (!state)
  fun printed () = #printed (!state)
  fun emitted () = #emitted (!state)

  fun mark_printed () =
    let val {span, position, emitted, ...} = !state
    in state := {span = span, position = position, emitted = emitted, printed = true} end

  fun mark_emitted () =
    let val {span, position, printed, ...} = !state
    in state := {span = span, position = position, emitted = true, printed = printed} end

  fun set_location span position =
    let val {emitted, printed, ...} = !state
    in state := {span = span, position = position, emitted = emitted, printed = printed} end

  fun with_span temporary f =
    let
      val old_span = span ()
      fun restore () = set_location old_span (position ())
      val _ = set_location (SOME temporary) (position ())
    in
      (f () before restore ()) handle e => (restore (); raise e)
    end

  fun with_position temporary span' f =
    let
      val {span, position, ...} = !state
      val _ = set_location (SOME span') (SOME temporary)
    in
      (* A raised step leaves its location installed for the failure report. *)
      f () before set_location span position
    end
end

structure Prover : sig
  val reset : unit -> unit
  val leave : unit -> unit
  val proving : unit -> bool
  val context : unit -> HolbuildTacticCompat.proof_context
  val factories : unit -> HolbuildTacticCompat.proof_factories option
  val with_execution : HolbuildTacticCompat.proof_context -> (unit -> 'a) -> 'a
  val with_factories : HolbuildTacticCompat.proof_factories option -> (unit -> 'a) -> 'a
  val with_runner : HolbuildTacticCompat.proof_runner -> (unit -> 'a) -> 'a
  val tactic : (unit -> Tactical.tactic) -> HolbuildTacticCompat.proof_factories option -> Tactical.tactic
end =
struct
  val active = ref false
  (* The saved context is needed by a resumed prefix after install. *)
  val proof_context = ref (NONE : HolbuildTacticCompat.proof_context option)
  val proof_factories = ref (NONE : HolbuildTacticCompat.proof_factories option)
  val runner = ref (NONE : HolbuildTacticCompat.proof_runner option)
  val tactic = HolbuildTacticCompat.intercept_proof runner

  fun leave () = active := false
  fun reset () = (runner := NONE; proof_factories := NONE; leave ())
  fun proving () = !active
  fun context () =
    case !proof_context of
        SOME ctxt => ctxt
      | NONE => raise Fail "internal error: no proof context is installed"
  fun factories () = !proof_factories

  fun with_execution ctxt f =
    let
      val old_active = !active
      val old_context = !proof_context
      val _ = active := true
      val _ = proof_context := SOME ctxt
      val result = TraceOk (f ()) handle e => TraceError e
      val _ = active := old_active
      val _ = proof_context := old_context
    in
      case result of TraceOk value => value | TraceError e => raise e
    end

  fun with_factories factories f =
    let
      val old = !proof_factories
      val _ = proof_factories := factories
      val result = TraceOk (f ()) handle e => TraceError e
      val _ = proof_factories := old
    in
      case result of TraceOk value => value | TraceError e => raise e
    end

  fun with_runner run f =
    (runner := SOME run;
     (f () before runner := NONE) handle e => (runner := NONE; raise e))
end

val proof_ir_tactic = Prover.tactic

structure Resumed : sig
  val reset : unit -> unit
  val active : unit -> bool
  val step_count : unit -> int option
  val set_step_count : int -> unit
  val during : (unit -> 'a) -> 'a
end =
struct
  val prefix = ref (NONE : int option option)

  fun reset () = prefix := NONE
  fun active () = isSome (!prefix)
  fun step_count () = Option.join (!prefix)
  fun set_step_count count = prefix := SOME (SOME count)

  fun during f =
    let
      val old = !prefix
      val _ = prefix := SOME (Option.join old)
    in
      (f () before prefix := old) handle e => (prefix := old; raise e)
    end
end

structure Trace : sig
  val reset : unit -> unit
  val plan_active : unit -> bool
  val active : unit -> bool
  val theorem_name : unit -> string
  val during : string -> (unit -> 'a) -> 'a
end =
struct
  val flags = ref {plan = false, trace = false}
  val name = ref ""

  fun reset () = flags := {plan = false, trace = false}
  fun plan_active () = #plan (!flags)
  fun active () = #trace (!flags)
  fun theorem_name () = !name

  fun during theorem f =
    let
      val old_flags = !flags
      val old_name = !name
      val trace = Settings.trace_all ()
      val _ = flags := {plan = Settings.plan_theorem () = SOME theorem orelse trace, trace = trace}
      val _ = name := theorem
      val result = TraceOk (f ()) handle e => TraceError e
      val _ = flags := old_flags
      val _ = name := old_name
    in
      case result of TraceOk value => value | TraceError e => raise e
    end
end

val theory_epoch_ref = ref 0
(* Each frame records the branch it is in, the branches left, and the number of
   subgoals each earlier branch left; a resume needs those to restore goal order. *)
datatype structural_frame = EachFrame of HolbuildProofIr.proof_path * int * int * int list
                          | CaseFrame of HolbuildProofIr.proof_path * int * int * int list

type leaf_snapshot = {count : int, prefix_end : int, path : HolbuildProofIr.proof_path,
                      focus : int list, frames : structural_frame list,
                      events : HolbuildProofIr.dynamic_event list,
                      sig_text : string * string, prefix_signature : string option,
                      history_count : int}
type failed_prefix_metadata =
  {step_count : int, prefix_end : int, path : HolbuildProofIr.proof_path,
   focus : int list, leaf_signature : (string * string) option,
   prefix_signature : string option, history_count : int,
   events : HolbuildProofIr.dynamic_event list, frames : structural_frame list,
   leaves : leaf_snapshot list}

val saved_prefix_ref = ref (NONE : (string * failed_prefix_metadata) option)
val failed_point_metadata = ref (NONE : string option)

fun clear_saved_prefix () =
  (saved_prefix_ref := NONE; failed_point_metadata := NONE)

type attempt_position = {frames : structural_frame list, focus : int list}
type completed_leaf =
  {count : int, prefix_end : int, path : HolbuildProofIr.proof_path,
   position : attempt_position, leaves : (unit -> leaf_snapshot) list}

structure Attempt : sig
  type snapshot
  val snapshot : unit -> snapshot
  val restore : snapshot -> unit
  val start : unit -> unit
  val finish : unit -> unit
  val resume : failed_prefix_metadata -> (unit -> leaf_snapshot) list -> unit
  val path : unit -> HolbuildProofIr.proof_path
  val set_path : HolbuildProofIr.proof_path -> unit
  val at_path : HolbuildProofIr.proof_path -> (unit -> 'a) -> 'a
  val completed : unit -> completed_leaf
  val record_leaf : int -> HolbuildProofIr.proof_path -> (unit -> leaf_snapshot) option -> unit
  val materialize_leaves : unit -> leaf_snapshot list
  val current : unit -> attempt_position
  val push_focus : int -> unit
  val pop_focus : string -> unit
  val push_frame : structural_frame -> unit
  val pop_frame : structural_frame -> string -> unit
  val replay_frames : unit -> structural_frame list
  val replay_events : unit -> HolbuildProofIr.dynamic_event list
  val set_replay_events : HolbuildProofIr.dynamic_event list -> unit
  val emit_event : HolbuildProofIr.dynamic_event -> unit
  val events : unit -> HolbuildProofIr.dynamic_event list
  val history : unit -> goalStack.gstk History.history
  val history_count : unit -> int
  val init_history : goalStack.gstk History.history -> unit
  val clear_history : unit -> unit
  val set_history_limit : int -> unit
  val retain_prefix_history : unit -> unit
  val append_history : goalStack.gstk History.history -> unit
  val undo_history : unit -> unit
end =
struct
  type path = HolbuildProofIr.proof_path
  type event = HolbuildProofIr.dynamic_event
  type history = goalStack.gstk History.history
  type proof_events = {events : event list, history : history option, history_count : int}
  type replay = {frames : structural_frame list, events : event list}
  type state =
    {completed : completed_leaf, current : attempt_position, replay : replay, events : proof_events}
  type snapshot = {state : state, path : path, execution_count : int}
  val fresh_position : attempt_position = {frames = [], focus = []}
  val fresh_replay : replay = {frames = [], events = []}
  val fresh_leaf : completed_leaf = {count = 0, prefix_end = 0, path = [], position = fresh_position, leaves = []}

  fun fresh history : state =
    {completed = fresh_leaf, current = fresh_position, replay = fresh_replay,
     events = {events = [], history = history, history_count = 0}}
  val state = ref (fresh NONE)
  (* A timed leaf constructor writes the path on the worker thread. A late
     write by an interrupted worker must reach only this cell. *)
  val current_path = ref ([] : path)
  fun path () = !current_path
  fun set_path path = current_path := path
  fun at_path path f =
    let val old = !current_path
        val _ = set_path path
    in (f () before set_path old) handle e => (set_path old; raise e) end

  fun history () =
    case #history (#events (!state)) of
        SOME history => history
      | NONE => raise Fail "proof IR goal history is not initialized"

  fun snapshot () =
    (ignore (history ());
     {state = !state, path = !current_path, execution_count = !HolbuildProbePoints.execution_count})
  fun restore ({state = saved, path, execution_count} : snapshot) =
    (HolbuildProbePoints.discard_executions_since execution_count;
     state := saved;
     set_path path)

  fun start () = (state := fresh (#history (#events (!state))); set_path [])
  fun finish () =
    let
      val {completed = {count, prefix_end, path, position = {focus, ...}, ...},
           current, events = {history, history_count, ...}, ...} = !state
    in
      state := {completed = {count = count, prefix_end = prefix_end, path = path,
                             position = {focus = focus, frames = []}, leaves = []},
                current = current, replay = fresh_replay,
                events = {events = [], history = history, history_count = history_count}}
    end

  fun resume ({step_count, prefix_end, path, frames, focus, events, ...} : failed_prefix_metadata) leaves =
    let
      val {history, history_count, ...} = #events (!state)
      val position = {frames = frames, focus = focus}
    in
      state := {completed = {count = step_count, prefix_end = prefix_end, path = path,
                             position = position, leaves = leaves},
                current = position, replay = {frames = frames, events = rev events},
                events = {events = events, history = history, history_count = history_count}}
    end

  fun completed () = #completed (!state)
  fun current () = #current (!state)
  fun replay_frames () = #frames (#replay (!state))
  fun replay_events () = #events (#replay (!state))
  fun events () = #events (#events (!state))
  fun history_count () = #history_count (#events (!state))

  fun record_leaf prefix_end path snapshot =
    let
      val {completed = {count, leaves, ...}, current, replay, events} = !state
      val leaves = case snapshot of SOME snapshot => snapshot :: leaves | NONE => leaves
    in
      state := {completed = {count = count + 1, prefix_end = prefix_end, path = path,
                             position = current, leaves = leaves},
                current = current, replay = replay, events = events}
    end

  fun materialize_leaves () =
    let
      val leaves = map (fn snapshot => snapshot ()) (#leaves (completed ()))
      val {completed = {count, prefix_end, path, position, ...}, current, replay, events} = !state
    in
      state := {completed = {count = count, prefix_end = prefix_end, path = path,
                             position = position, leaves = map (fn leaf => fn () => leaf) leaves},
                current = current, replay = replay, events = events};
      leaves
    end

  fun set_current current =
    let val {completed, replay, events, ...} = !state
    in state := {completed = completed, current = current, replay = replay, events = events} end
  fun push_focus count =
    let val {frames, focus} = current ()
    in set_current {frames = frames, focus = count :: focus} end
  fun pop_focus label =
    let val {frames, focus} = current ()
    in
      case focus of
          [] => raise Fail ("focus close without active focus: " ^ label)
        | _ :: rest => set_current {frames = frames, focus = rest}
    end

  fun push_frame frame =
    let val {frames, focus} = current ()
    in set_current {frames = frame :: frames, focus = focus} end
  fun pop_frame expected label =
    let val {frames, focus} = current ()
    in
      case frames of
          frame :: rest =>
            if frame = expected then set_current {frames = rest, focus = focus}
            else raise Fail ("proof-ir structural frame mismatch while closing " ^ label)
        | [] => raise Fail ("proof-ir structural frame underflow while closing " ^ label)
    end

  fun set_replay_events pending =
    let val {completed, current, replay = {frames, ...}, events} = !state
    in state := {completed = completed, current = current, replay = {frames = frames, events = pending},
                 events = events} end

  fun emit_event event =
    let val {completed, current, replay, events = {events, history, history_count}} = !state
    in state := {completed = completed, current = current, replay = replay,
                 events = {events = event :: events, history = history, history_count = history_count}}
    end

  fun update_history history count =
    let val {completed, current, replay, events = {events, ...}} = !state
    in state := {completed = completed, current = current, replay = replay,
                 events = {events = events, history = history, history_count = count}}
    end
  fun init_history history = update_history (SOME history) 0
  fun clear_history () = update_history NONE (history_count ())
  fun set_history_limit limit =
    update_history (SOME (History.set_limit (history ()) (Int.max (15, limit)))) (history_count ())
  fun retain_prefix_history () =
    if isSome (#history (#events (!state))) then set_history_limit (history_count () + 1) else ()
  fun append_history history = update_history (SOME history) (history_count () + 1)
  fun undo_history () = update_history (SOME (History.undo (history ()))) (history_count () - 1)
end

val suppress_expected_failure_diagnostics_ref = ref false
type probe_state = {path : HolbuildProofIr.proof_path, goals : Abbrev.goal list, focus : int, application : string}
val suppressed_failure_diagnostic_ref = ref (NONE : (probe_state option -> unit) option)

(* Whether a step's failure was reported since this was last cleared, so a
   structural step that applies a tactic does not report one failure twice. *)
val step_failure_reported_ref = ref false
val compiled_tactic_ref = ref (fn () => Tactical.ALL_TAC)
val compiled_list_tactic_ref = ref (fn () => Tactical.ALL_LT)
val default_repeat_iteration_limit = 10000

fun env_bool name =
  case OS.Process.getEnv name of
      SOME "1" => SOME true
    | SOME "true" => SOME true
    | SOME "yes" => SOME true
    | SOME "0" => SOME false
    | SOME "false" => SOME false
    | SOME "no" => SOME false
    | _ => NONE

val strict_nonnegative_int = HolbuildDiagnosticLimits.strict_nonnegative_int

fun strict_positive_int text =
  case strict_nonnegative_int text of
      SOME n => if n > 0 then SOME n else NONE
    | NONE => NONE

fun env_positive_int name =
  case OS.Process.getEnv name of
      NONE => NONE
    | SOME value =>
        (case strict_positive_int value of
             SOME n => SOME n
           | NONE => raise Fail (name ^ " must be a positive integer"))

fun repeat_iteration_limit () =
  Option.getOpt(env_positive_int "HOLBUILD_PROOF_IR_REPEAT_LIMIT", default_repeat_iteration_limit)

fun repeat_iteration_guard_message limit =
  String.concat ["proof-ir repeat exceeded ", Int.toString limit,
                 " successful iterations; possible nonterminating rpt"]

fun seconds (a, b) = Time.toReal (Time.-(b, a))
fun fmt_ms t = Real.fmt (StringCvt.FIX (SOME 3)) (1000.0 * t)

(* Where this process's proving time went, for exec-action's result: wall
   milliseconds per part, each excluding the parts timed inside it, and
   counts.  install resets them, since a failed-prefix heap carries the
   values of the process that saved it, and they are printed at exit as one
   "holbuild hol-phases" line.  A resumed script that goes on past the
   resumed theorem loads the runtime again, and that copy prints its own
   line; exec-action sums the lines.  Names are phase names of a result
   record: lowercase letters only.
   The time from install to exit outside the top-level parts is the
   script's own code between them, counted as holgap unless a mark names
   it (end_gap); the line also gives, as marks, when the last top-level
   part ended (holpartend) and when the exit began (holexitmark), from which
   exec-action times the rest (hol_log_phases). *)
structure Phases : sig
  val start : unit -> unit
  val failure_ready : unit -> bool
  val mark_failure_ready : unit -> unit
  val add_hol_phase : string -> LargeInt.int -> unit
  val count_compiled_step : unit -> unit
  val compiled_steps : unit -> LargeInt.int
  val end_gap : string -> unit
  val timed_hol_phase : string -> (unit -> 'a) -> 'a
  val print_hol_phases : bool -> unit
end =
struct
  val hol_phases_ref = ref ([] : (string * LargeInt.int) list)
  val hol_phase_nested_ms_ref = ref (0 : LargeInt.int)
  val hol_active_phases_ref = ref ([] : (string * Time.time * LargeInt.int) list)
  val hol_failure_ready_ref = ref false
  (* When the latest top-level part ended, or else the install, in ms since
     the epoch, and how many parts are running now. *)
  val hol_part_end_ref = ref (0 : LargeInt.int)
  val hol_part_depth_ref = ref 0

  fun start () =
    (hol_phases_ref := [("holloadend", Time.toMilliseconds (Time.now ()))];
     hol_phase_nested_ms_ref := 0;
     hol_part_end_ref := Time.toMilliseconds (Time.now ());
     hol_part_depth_ref := 0;
     hol_active_phases_ref := [];
     hol_failure_ready_ref := false)

  fun failure_ready () = !hol_failure_ready_ref
  fun mark_failure_ready () = hol_failure_ready_ref := true

  fun add_phase name n phases =
    case List.find (fn (m, _) => m = name) phases of
        SOME (_, earlier) => (name, earlier + n) :: List.filter (fn (m, _) => m <> name) phases
      | NONE => (name, n) :: phases

  fun add_hol_phase name n = hol_phases_ref := add_phase name n (!hol_phases_ref)

  val compiled_steps_phase = "holcompiledn"
  fun count_compiled_step () = add_hol_phase compiled_steps_phase 1
  fun compiled_steps () =
    case List.find (fn (name, _) => name = compiled_steps_phase) (!hol_phases_ref) of
        SOME (_, n) => n
      | NONE => 0

  (* Counts the time since the last top-level part, or the install, as part
     NAME, outside any part; inside one it is that part's. *)
  fun gap_until name now =
    if !hol_part_depth_ref > 0 then ()
    else
      (add_hol_phase name (LargeInt.max (0, Time.toMilliseconds now - !hol_part_end_ref));
       hol_part_end_ref := Time.toMilliseconds now)

  fun end_gap name = gap_until name (Time.now ())

  fun timed_hol_phase name f =
    let
      val outer_nested = !hol_phase_nested_ms_ref
      val _ = hol_phase_nested_ms_ref := 0
      val t0 = Time.now ()
      val _ = gap_until "holgap" t0
      val _ = hol_active_phases_ref := (name, t0, outer_nested) :: !hol_active_phases_ref
      val _ = hol_part_depth_ref := !hol_part_depth_ref + 1
      fun record () =
        (* The wall clock can step back: a part never takes less than 0 ms. *)
        let
          val now = Time.now ()
          (* From the same truncated stamps as the gaps, so parts and gaps
             tile the time. *)
          val elapsed = LargeInt.max (0, Time.toMilliseconds now - Time.toMilliseconds t0)
        in
          add_hol_phase name (LargeInt.max (0, elapsed - !hol_phase_nested_ms_ref));
          hol_phase_nested_ms_ref := outer_nested + elapsed;
          hol_active_phases_ref := tl (!hol_active_phases_ref);
          hol_part_depth_ref := !hol_part_depth_ref - 1;
          if !hol_part_depth_ref = 0 then hol_part_end_ref := Time.toMilliseconds now else ()
        end
    in
      ((if name = "holsave" then HolbuildProbePoints.record_save f else f ()) before record ())
      handle e => (record (); raise e)
    end

  fun print_hol_phases early =
    let
      val now = Time.toMilliseconds (Time.now ())
      (* An early report can run inside holtactics or holresume. Include the
         elapsed part of each active timer without changing its final tally. *)
      fun include_active nested [] phases = phases
        | include_active nested ((name, began, parent_nested) :: rest) phases =
            let val took = LargeInt.max (0, now - Time.toMilliseconds began)
            in include_active (parent_nested + took) rest
                 (add_phase name (LargeInt.max (0, took - nested)) phases)
            end
      val phases = include_active (!hol_phase_nested_ms_ref) (!hol_active_phases_ref) (!hol_phases_ref)
      val part_end = if null (!hol_active_phases_ref) then !hol_part_end_ref else now
      val marks = [("holpartend", part_end), ("holexitmark", now)]
    in
      HolbuildBoundedOutput.text (TextIO.stdErr,
        String.concat ("holbuild hol-phases" ::
                       map (fn (name, n) => " " ^ name ^ "=" ^ LargeInt.toString n) (rev phases @ marks)) ^
        (if early then " failure-ready=1\n" else "\n"))
    end
end

val end_gap = Phases.end_gap
val timed_hol_phase = Phases.timed_hol_phase
val print_hol_phases = Phases.print_hol_phases

fun write_timeout_marker label seconds =
  if scanning () then ()
  else case Settings.timeout_marker () of
      NONE => ()
    | SOME path =>
        let val out = TextIO.openOut path
        in HolbuildBoundedOutput.text (out, String.concat [label, "\t", Real.toString seconds, "\n"]);
           TextIO.closeOut out
        end

(* Minimal local string compiler used for proof-fragment compilation.  This is
   equivalent to the small quse_string helper holbuild previously loaded from
   HOL's src/AI/sml_inspection/smlExecute, without depending on that
   post-upto-hol source package at runtime. *)
fun quse_string s =
  let
    val stream = TextIO.openString (HOLSource.fromString {quietOpen = false, print = fn _ => ()} s)
    fun infn () = TextIO.input1 stream
  in
    (while not (TextIO.endOfStream stream) do PolyML.compiler (infn, []) ();
     TextIO.closeIn stream;
     true)
    handle Interrupt => (TextIO.closeIn stream; raise Interrupt)
         | _ => (TextIO.closeIn stream; false)
  end

exception FunctionTimeout
exception FunctionInterrupted

datatype 'a timeout_result = TimeoutResult of 'a | TimeoutException of exn

fun capture_timeout f x = TimeoutResult (f x)
  handle e => TimeoutException e

fun release_timeout (TimeoutResult y) = y
  | release_timeout (TimeoutException e) = raise e

type execution_clock =
  {began : Time.time option ref, ended : Time.time option ref, stopped : Time.time option ref,
   probes : (Time.time * Time.time option) list ref}

val active_execution_clock = ref (NONE : execution_clock option)

fun outside_execution f x =
  case !active_execution_clock of
      NONE => f x
    | SOME {probes, ...} =>
        (case !probes of
             (_, NONE) :: _ => f x
           | completed =>
               let
                 val start = Time.now ()
                 val _ = probes := (start, NONE) :: completed
                 val result = capture_timeout f x
                 val _ = probes := (start, SOME (Time.now ())) :: completed
               in release_timeout result end)

fun capture_execution (clock : execution_clock option) f x =
  case clock of
      NONE => capture_timeout f x
    | SOME {began, ended, ...} =>
        (began := SOME (Time.now ());
         capture_timeout f x before ended := SOME (Time.now ()))

val timeout_attrib_async =
  [Thread.InterruptState Thread.InterruptAsynchOnce,
   Thread.EnableBroadcastInterrupt true]

val timeout_attrib_sync =
  [Thread.InterruptState Thread.InterruptSynch,
   Thread.EnableBroadcastInterrupt true]

fun interruptkill worker =
  let
    open Thread
    val delay = Time.fromReal 0.01
    val _ = interrupt worker handle Thread _ => ()
    fun loop n =
      if not (isActive worker) then ()
      else if n > 0 then (OS.Process.sleep delay; loop (n - 1))
      else (Feedback.HOL_WARNING "HolbuildProofRuntime" "interruptkill" "thread killed";
            kill worker handle Thread _ => ())
  in
    loop 100
  end

(* Local timeout helper adapted from HOL's smlTimeout.  Keeping this here avoids
   making holbuild's theorem runtime depend on src/AI/sml_inspection being built
   into the shared HOL toolchain. *)
fun timeout clock seconds f x =
  let
    val m = Mutex.mutex ()
    val curattrib = Thread.getAttributes ()
    val _ = Thread.setAttributes timeout_attrib_sync
    val _ = Mutex.lock m
    val c = ConditionVar.conditionVar ()
    val resultref = ref NONE
    fun worker_fun () =
      (resultref := SOME (capture_execution clock f x);
       Thread.setAttributes timeout_attrib_sync;
       Mutex.lock m; ConditionVar.signal c; Mutex.unlock m)
    val worker = Thread.fork (worker_fun, timeout_attrib_async)
    fun stop_clock () = Option.app (fn ({stopped, ...} : execution_clock) => stopped := SOME (Time.now ())) clock
    (* A broadcast Interrupt (heap exhausted) also reaches this waiter, whose
       wait reacquires m before raising.  Stop the worker and report the step
       as interrupted, like an Interrupt raised in the worker itself.
       Interrupts are deferred meanwhile so another broadcast can't cut
       interruptkill short. *)
    (* A selected visit is handled under the call's limits. *)
    fun wait_for_visit () =
      if isSome (!resultref) then true
      else (ConditionVar.wait (c, m); wait_for_visit ())
    val completed =
      (ConditionVar.waitUntil (c, m, Time.now () + Time.fromReal seconds) orelse
       (HolbuildProbePoints.serving_visit () andalso wait_for_visit ()))
      handle Interrupt =>
        (stop_clock ();
         Mutex.unlock m;
         Thread.setAttributes [Thread.InterruptState Thread.InterruptDefer];
         interruptkill worker;
         Thread.setAttributes curattrib;
         raise FunctionInterrupted)
    val _ = if completed then () else stop_clock ()
    val _ = Mutex.unlock m
    val _ = Thread.setAttributes curattrib
    val _ = if completed then () else interruptkill worker
    (* An Interrupt before the deadline didn't come from interruptkill. *)
    val result =
      if not completed then TimeoutException FunctionTimeout
      else case !resultref of
          NONE => TimeoutException FunctionTimeout
        | SOME (TimeoutException Interrupt) => TimeoutException FunctionInterrupted
        | SOME r => r
  in
    release_timeout result
  end

fun timeout_message label seconds =
  String.concat ["holbuild tactic timeout after ", Real.toString seconds, "s: ", label]

(* Raised when a proof step exceeds the tactic timeout.  It is not a tactic
   failure: TRY, ORELSE and structural repeat propagate it instead of taking
   their failure branch, so a step that only stopped because of the timeout
   fails the build. *)
exception TacticTimeout of string

fun raise_tactic_timeout label seconds =
  (write_timeout_marker label seconds;
   raise TacticTimeout (timeout_message label seconds))

(* Raised when the Poly/ML runtime interrupts a proof step before the tactic
   timeout: it interrupts a thread whose stack can't grow (a stack overflow,
   such as a runaway recursion) and, when the heap is exhausted, every thread.
   Combinators propagate it like TacticTimeout. *)
exception TacticInterrupted of string

fun display_label label =
  String.translate (fn #"\n" => "\\n" | #"\t" => "\\t" | c => String.str c) label

fun active_theorem_name () =
  case Declaration.current () of
      SOME {name, ...} => SOME name
    | NONE => NONE

fun tactic_interrupted label =
  TacticInterrupted ("holbuild tactic interrupted by Poly/ML (stack overflow or out of memory): " ^ label)

(* Proof history hasn't advanced, but retrying a theory-changing step could
   repeat a kernel declaration against the mutated theory. *)
fun retry_after_timeout label seconds first_attempt run x =
  let
    val gc = Timer.checkGCTime first_attempt
    val retry = Timer.startRealTimer ()
    val y = run x
      handle FunctionTimeout => raise_tactic_timeout label seconds
           | FunctionInterrupted => raise tactic_interrupted label
  in
    HolbuildBoundedOutput.text (TextIO.stdErr,
      String.concat ["holbuild tactic timeout retry passed: ", display_label label,
                     " (budget ", Real.toString seconds, "s; retry ",
                     fmt_ms (Time.toReal (Timer.checkRealTimer retry)), " ms wall; GC during first attempt ",
                     fmt_ms (Time.toReal gc), " ms)\n"]);
    y
  end

(* The time budget of a step: NONE (untimed) when the step names a public
   HolSmtLib tactic, whose solver run and proof replay can exceed any step
   budget; the heavy budget when it names a long-running automation tactic:
   metis, whose proofs (e.g. those reconstructed from external provers) often
   need more than the default, BV_DECIDE_TAC, a bit-vector decision procedure
   that calls an external SAT solver and checks its proof, or one of the search
   tactics AUTO_TAC, FORCE_TAC, AESOP_TAC and BLAST_TAC; the tactic timeout
   otherwise.
   Names match under any structure qualifier, so re-exports count. Lower
   quotations first so HOL constants and string literals cannot accidentally
   change the budget. *)
fun step_budget program =
  let
    val untimed_names = ["GENERIC_SMT_TAC", "CVC_ORACLE_TAC", "CVC_TAC", "YICES_TAC",
                         "Z3_ORACLE_TAC", "Z3_TAC", "cvco_tac", "cvc_tac", "z3_tac", "z3o_tac"]
    val long_names = ["AESOP_TAC", "AUTO_TAC", "BLAST_TAC", "BV_DECIDE_TAC", "FORCE_TAC",
                      "METIS_TAC", "metis_tac"]
    fun member names name = List.exists (fn candidate => name = candidate) names
    val text = HOLSource.fromString {quietOpen = false, print = fn _ => ()} program
    val n = size text
    fun at i s = i + size s <= n andalso String.substring (text, i, size s) = s
    fun comment i depth =
      if i >= n then n
      else if at i "(*" then comment (i + 2) (depth + 1)
      else if at i "*)" then if depth = 1 then i + 2 else comment (i + 2) (depth - 1)
      else comment (i + 1) depth
    fun gap_end i =
      if i < n andalso Char.isSpace (String.sub (text, i)) then gap_end (i + 1)
      else i + 1
    fun string_end i =
      if i >= n then n
      else case String.sub (text, i) of
          #"\\" => string_end (if i + 1 < n andalso Char.isSpace (String.sub (text, i + 1))
                                     then gap_end (i + 1) else i + 2)
        | #"\"" => i + 1
        | _ => string_end (i + 1)
    fun ident_char c = Char.isAlphaNum c orelse c = #"_" orelse c = #"'" orelse c = #"."
    fun ident_end i = if i < n andalso ident_char (String.sub (text, i)) then ident_end (i + 1) else i
    fun scan i long =
      if i >= n then if long then Settings.heavy_tactic_timeout () else Settings.tactic_timeout ()
      else if at i "(*" then scan (comment (i + 2) 1) long
      else if at i "\"" then scan (string_end (i + 1)) long
      else if ident_char (String.sub (text, i)) then
        let
          val stop = ident_end i
          val parts = String.fields (fn c => c = #".") (String.substring (text, i, stop - i))
          val name = List.last parts
        in
          if member untimed_names name then NONE
          else scan stop (long orelse member long_names name)
        end
      else scan (i + 1) long
  in scan 0 false end

fun measure_execution measurement retrying f x =
  case measurement of
      NONE => f NONE x
    | SOME {span, finished} =>
        let
          val clock = {began = ref NONE, ended = ref NONE, stopped = ref NONE, probes = ref []}
          val previous = !active_execution_clock
          val _ = active_execution_clock := SOME clock
          val result = capture_timeout (f (SOME clock)) x
          val _ = active_execution_clock := previous
          val ended =
            case (!(#ended clock), !(#stopped clock)) of
                (SOME ended, SOME stopped) => if Time.< (stopped, ended) then stopped else ended
              | (SOME ended, NONE) => ended
              | (NONE, SOME stopped) => stopped
              | (NONE, NONE) => Time.now ()
          val began = case !(#began clock) of SOME t => if Time.< (t, ended) then t else ended | NONE => ended
          fun overlap ((from, until), total) =
            let val first = if Time.< (from, began) then began else from
                val last = case until of SOME t => if Time.< (t, ended) then t else ended | NONE => ended
            in if Time.< (first, last) then Time.+ (total, Time.- (last, first)) else total end
          val outcome =
            case result of
                TimeoutResult _ => if finished then SOME HolbuildProbePoints.Finished else NONE
              | TimeoutException FunctionTimeout =>
                  SOME (if retrying () then HolbuildProbePoints.Retried else HolbuildProbePoints.Failed)
              | TimeoutException _ => SOME HolbuildProbePoints.Failed
        in
          Option.app (fn status => HolbuildProbePoints.record_execution span began ended
            (List.foldl overlap Time.zeroTime (!(#probes clock))) status) outcome;
          release_timeout result
        end

structure StepCollector = HolbuildStepCollectorOf ()

fun tactic_timeout span label program f x =
  case (case (Settings.tactic_timeout (), Settings.heavy_tactic_timeout ()) of
            (NONE, NONE) => NONE
          | _ => step_budget program) of
      NONE =>
        ((case span of
              NONE => f x
            | SOME _ => measure_execution span (fn () => false) (fn clock => release_timeout o capture_execution clock f) x)
         handle Interrupt => if isSome (!scan_config) then raise tactic_interrupted label else raise Interrupt)
    | SOME seconds =>
        let
          val _ = StepCollector.before_step ()
          val first_attempt = Timer.startCPUTimer ()
          val wall = Timer.startRealTimer ()
          val name = Option.getOpt (active_theorem_name (), Trace.theorem_name ())
          val position = Failure.position ()
          val epoch = !theory_epoch_ref
          fun can_retry () = not (scanning ()) andalso epoch = !theory_epoch_ref
          fun attempt seconds retrying = measure_execution span retrying (fn clock => timeout clock seconds f)
          val result = capture_timeout (fn () =>
            attempt seconds can_retry x
            handle FunctionTimeout =>
                     if can_retry () then retry_after_timeout label seconds first_attempt
                       (attempt (seconds / 2.0) (fn () => false)) x
                     else raise_tactic_timeout label seconds
                 | FunctionInterrupted => raise tactic_interrupted label) ()
          val elapsed = Time.toReal (Timer.checkRealTimer wall)
          val _ =
            if elapsed <= seconds / 2.0 then ()
            else
              let
                val (index, kind) =
                  case position of
                      SOME (index, kind, _) => (Int.toString index, kind)
                    | NONE => ("unknown", "atomic")
                val status = case result of TimeoutResult _ => "ok" | TimeoutException _ => "failed"
              in
                HolbuildBoundedOutput.text (TextIO.stdErr,
                  String.concat ["holbuild slow-proof-step\t", display_label name,
                    "\t", index, "\t", kind, "\t", status,
                    "\t", fmt_ms elapsed, "\t", fmt_ms seconds,
                    "\t", display_label label, "\n"])
              end
        in
          release_timeout result
        end

datatype proof_execution_kind = TacticExecution | FailureOnly | InternalFocus

fun selector_execution_span _ HolbuildProofIr.SelectFirst = NONE
  | selector_execution_span start (HolbuildProofIr.SelectMatchingFirst pats) = SOME (start, start + size pats)
  | selector_execution_span start (HolbuildProofIr.SelectMatchingAll pats) = SOME (start, start + size pats)

fun with_step_timeout kind relative label program f x =
  let
    val span =
      if HolbuildProbePoints.measuring_executions () then
        (HolbuildProbePoints.failed_execution := NONE;
         case (Declaration.current (), kind) of
             (_, InternalFocus) => NONE
           | (SOME {start, ...}, _) =>
               Option.map (fn span => {span = span, finished = kind = TacticExecution})
                 (HolbuildProbePoints.execution_span start
                   (case relative of NONE => Failure.span () | SOME _ => relative))
           | _ => NONE)
      else NONE
  in
    tactic_timeout span label program f x
  end

fun save_checkpoint label default_share path ok_text depth =
  if not (Settings.checkpoint_enabled ()) then ()
  else
    HolbuildCheckpointSaveRuntime.save_checkpoint
      {label = label, default_share = default_share, path = path,
       ok_text = ok_text, depth = depth}

fun write_text_file path text =
  let val out = TextIO.openOut path
  in HolbuildBoundedOutput.text (out, text); TextIO.closeOut out end

fun path_component_text component =
  case component of
      HolbuildProofIr.PathStep n => "step:" ^ Int.toString n
    | HolbuildProofIr.PathEach n => "each:" ^ Int.toString n
    | HolbuildProofIr.PathSelect => "select"
    | HolbuildProofIr.PathCase n => "case:" ^ Int.toString n
    | HolbuildProofIr.PathAlternative n => "alternative:" ^ Int.toString n
    | HolbuildProofIr.PathTry => "try"
    | HolbuildProofIr.PathRepeat n => "repeat:" ^ Int.toString n

fun path_text path = String.concatWith "/" (map path_component_text path)

fun dynamic_event_text event =
  case event of
      HolbuildProofIr.ChoiceEvent (path, n) => "choice\t" ^ path_text path ^ "\t" ^ Int.toString n
    | HolbuildProofIr.TryEvent (path, taken) => "try\t" ^ path_text path ^ "\t" ^ (if taken then "1" else "0")
    | HolbuildProofIr.RepeatIterEvent (path, n) => "repeat-iter\t" ^ path_text path ^ "\t" ^ Int.toString n
    | HolbuildProofIr.RepeatStopEvent (path, n) => "repeat-stop\t" ^ path_text path ^ "\t" ^ Int.toString n

fun int_list_text xs = String.concatWith "," (map Int.toString xs)

fun path_has_prefix prefix path =
  let
    fun loop [] _ = true
      | loop _ [] = false
      | loop (a :: rest_a) (b :: rest_b) = a = b andalso loop rest_a rest_b
  in loop prefix path end

fun path_display_index plan target_path =
  let
    exception Found of int
    fun run_list d path i [] = d
      | run_list d path i (proof_step :: rest) =
          let val step_path = path @ [HolbuildProofIr.PathStep i]
              val next = run_one d step_path proof_step
          in run_list next path (i + 1) rest end
    and run_one d path proof_step =
      (if path = target_path then raise Found d else ();
       case proof_step of
           HolbuildProofIr.StepTactic _ => d + HolbuildProofIr.display_line_count proof_step
         | HolbuildProofIr.StepList _ => d + HolbuildProofIr.display_line_count proof_step
         | HolbuildProofIr.StepSelect {body, ...} =>
             let val _ = run_list (d + 1) (path @ [HolbuildProofIr.PathSelect]) 0 body
             in d + HolbuildProofIr.display_line_count proof_step end
         | HolbuildProofIr.StepEach {body, ...} =>
             let
               val child_path =
                 if path_has_prefix path target_path then
                   case List.drop(target_path, length path) of
                       HolbuildProofIr.PathEach n :: _ => SOME (path @ [HolbuildProofIr.PathEach n])
                     | _ => NONE
                 else NONE
               val _ = case child_path of
                           SOME p => if path_has_prefix p target_path then ignore (run_list (d + 1) p 0 body) else ()
                         | NONE => ()
             in d + HolbuildProofIr.display_line_count proof_step end
         | HolbuildProofIr.StepCases {cases, ...} =>
             let fun loop _ _ [] = ()
                   | loop n j (body :: rest) =
                       let val next = run_list (j + 1) (path @ [HolbuildProofIr.PathCase n]) 0 body
                       in loop (n + 1) next rest end
                 val _ = loop 1 (d + 1) cases
             in d + HolbuildProofIr.display_line_count proof_step end
         | HolbuildProofIr.StepChoice {alternatives, ...} =>
             let fun loop _ _ [] = ()
                   | loop n j (body :: rest) =
                       let val next = run_list (j + 1) (path @ [HolbuildProofIr.PathAlternative n]) 0 body
                       in loop (n + 1) next rest end
                 val _ = loop 1 (d + 1) alternatives
             in d + HolbuildProofIr.display_line_count proof_step end
         | HolbuildProofIr.StepRepeat {body, ...} =>
             let
               val child_path =
                 if path_has_prefix path target_path then
                   case List.drop(target_path, length path) of
                       HolbuildProofIr.PathRepeat n :: _ => SOME (path @ [HolbuildProofIr.PathRepeat n])
                     | _ => NONE
                 else NONE
               val _ = case child_path of
                           SOME p => if path_has_prefix p target_path then ignore (run_list (d + 1) p 0 body) else ()
                         | NONE => ()
             in d + HolbuildProofIr.display_line_count proof_step end
         | HolbuildProofIr.StepTry {body, ...} =>
             let val _ = run_list (d + 1) (path @ [HolbuildProofIr.PathTry]) 0 body
             in d + HolbuildProofIr.display_line_count proof_step end)
  in (ignore (run_list 0 [] 0 plan); NONE) handle Found d => SOME d end

fun step_at_path plan target =
  let
    fun nth 0 (x :: _) = SOME x
      | nth n (_ :: rest) = if n > 0 then nth (n - 1) rest else NONE
      | nth _ [] = NONE
    fun find_steps steps [] = NONE
      | find_steps steps [HolbuildProofIr.PathStep i] = nth i steps
      | find_steps steps (HolbuildProofIr.PathStep i :: rest) =
          (case nth i steps of SOME step => find_in_step step rest | NONE => NONE)
      | find_steps _ _ = NONE
    and find_in_step step rest =
      case (step, rest) of
          (HolbuildProofIr.StepSelect {body, ...}, HolbuildProofIr.PathSelect :: more) => find_steps body more
        | (HolbuildProofIr.StepEach {body, ...}, HolbuildProofIr.PathEach _ :: more) => find_steps body more
        | (HolbuildProofIr.StepCases {cases, ...}, HolbuildProofIr.PathCase n :: more) =>
            if n > 0 then (case nth (n - 1) cases of SOME body => find_steps body more | NONE => NONE) else NONE
        | (HolbuildProofIr.StepChoice {alternatives, ...}, HolbuildProofIr.PathAlternative n :: more) =>
            if n > 0 then (case nth (n - 1) alternatives of SOME body => find_steps body more | NONE => NONE) else NONE
        | (HolbuildProofIr.StepTry {body, ...}, HolbuildProofIr.PathTry :: more) => find_steps body more
        | (HolbuildProofIr.StepRepeat {body, ...}, HolbuildProofIr.PathRepeat _ :: more) => find_steps body more
        | _ => NONE
  in find_steps plan target end

fun node_at_path plan target =
  case step_at_path plan target of
      SOME step => SOME step
    | NONE =>
        (case rev target of
             HolbuildProofIr.PathSelect :: rest => step_at_path plan (rev rest)
           | HolbuildProofIr.PathEach _ :: rest => step_at_path plan (rev rest)
           | HolbuildProofIr.PathCase _ :: rest => step_at_path plan (rev rest)
           | HolbuildProofIr.PathAlternative _ :: rest => step_at_path plan (rev rest)
           | HolbuildProofIr.PathTry :: rest => step_at_path plan (rev rest)
           | HolbuildProofIr.PathRepeat _ :: rest => step_at_path plan (rev rest)
           | _ => NONE)

(* The .meta and .prefix texts of a failed-prefix checkpoint at the current
   step.  Limits the proof history to what the metadata needs, so call it just
   before saving the heap. *)
fun failed_prefix_texts () =
  let
    val {prefix_end, count = step_count, path, position = {focus, frames}, ...} = Attempt.completed ()
    val leaves = Attempt.materialize_leaves ()
    val leaf_signature =
      case leaves of [] => NONE | leaf :: _ => SOME (#sig_text leaf)
    val prefix_signature =
      case leaves of [] => NONE | leaf :: _ => #prefix_signature leaf
    val metadata : failed_prefix_metadata =
      {step_count = step_count, prefix_end = prefix_end, path = path, focus = focus,
       leaf_signature = leaf_signature, prefix_signature = prefix_signature,
       history_count = Attempt.history_count (), events = Attempt.events (), frames = frames,
       leaves = rev leaves}
    val max_prefix_end = List.foldl (fn (leaf, n) => Int.max (#prefix_end leaf, n)) 0 leaves
    val meta_text =
      String.concat (["proof_ir_failed_prefix_version=6\n",
                      "step_count=", Int.toString step_count, "\n",
                      "prefix_end=", Int.toString prefix_end, "\n",
                      "max_prefix_end=", Int.toString max_prefix_end, "\n",
                      "path=", path_text (#path metadata), "\n",
                      "focus=", int_list_text (#focus metadata), "\n",
                      "history_count=", Int.toString (#history_count metadata), "\n"] @
                     (case leaf_signature of
                          SOME (kind, program) => ["leaf_signature=" ^ kind ^ "\t" ^ String.toString program ^ "\n"]
                        | NONE => []) @
                     (case prefix_signature of
                          SOME signature' => ["prefix_signature=" ^ signature' ^ "\n"]
                        | NONE => []))
    val _ = saved_prefix_ref := SOME (meta_text, metadata)
    val _ = Attempt.retain_prefix_history ()
  in
    (meta_text, String.substring(Declaration.tactic_text (), 0, prefix_end))
  end

(* A failed prefix lists, after its version line, the proof inputs (tactic
   text, checkpoint .ok text, whose proof_timeout line holds the step budget,
   and the heavy step budget) that timed out resuming from it, so the build
   does not resume them from it again
   (HolbuildProofSetup.failed_prefix_repeats_timeout). *)
val timeout_marker_key = "timeout_tactic="

fun repeat_timeout_marker e tactic_text ok_text =
  case e of
      TacticTimeout _ =>
        let
          val heavy = case Settings.heavy_tactic_timeout () of NONE => "none" | SOME seconds => Real.toString seconds
        in
          SOME (timeout_marker_key ^ HolbuildSha256.string_hex (String.concatWith "\n" [tactic_text, ok_text, heavy]))
        end
    | _ => NONE

fun with_timeout_marker NONE meta = meta
  | with_timeout_marker (SOME marker) meta =
      let
        val (version, rest) = Substring.splitl (fn c => c <> #"\n") (Substring.full meta)
        val rest = Substring.triml 1 rest
        fun marked lines =
          let val (line, tail) = Substring.splitl (fn c => c <> #"\n") lines
          in
            Substring.isPrefix timeout_marker_key line andalso
            (Substring.string line = marker orelse marked (Substring.triml 1 tail))
          end
      in
        if marked rest then meta
        else String.concat [Substring.string version, "\n", marker, "\n", Substring.string rest]
      end

(* Replace the sidecar rather than modifying a possible shared-store link. *)
fun mark_failed_prefix_timeout path marker =
  let
    val meta = path ^ ".meta"
    val input = TextIO.openIn meta
    val version = getOpt (TextIO.inputLine input, "")
    fun header markers =
      case TextIO.inputLine input of
          SOME line =>
            if String.isPrefix timeout_marker_key line then header (line :: markers)
            else (rev markers, line)
        | NONE => (rev markers, "")
    fun copy out =
      case TextIO.inputN (input, 65536) of
          "" => ()
        | piece => (TextIO.output (out, piece); copy out)
  in
    (let val (markers, body) = header []
     in
       if List.exists (fn line => line = marker ^ "\n") markers then ()
       else
         (let
            val tmp = meta ^ ".tmp"
            val _ = HolbuildCheckpointSaveRuntime.remove_file tmp
            val out = TextIO.openOut tmp
          in
            (TextIO.output (out, String.concat (version :: marker ^ "\n" :: markers @ [body]));
             copy out;
             TextIO.closeOut out;
             HolbuildCheckpointSaveRuntime.rename_file tmp meta)
            handle e => ((TextIO.closeOut out handle _ => ()); HolbuildCheckpointSaveRuntime.remove_file tmp; raise e)
          end;
          HolbuildBoundedOutput.text (TextIO.stdErr,
            "holbuild: this proof timed out again from its failed-prefix checkpoint; " ^
            "the next build of it starts the proof fresh\n"))
     end;
     TextIO.closeIn input)
    handle e => ((TextIO.closeIn input handle _ => ()); raise e)
  end
  handle e =>
    if HolbuildCheckpointSaveRuntime.checkpoint_io_failure e then
      HolbuildCheckpointSaveRuntime.warn_checkpoint_failure "failed_prefix" path e
    else raise e

fun failed_prefix_spine path = path ^ ".spine.save"

fun remove_unused_failed_prefix_spine path =
  let
    val spine = failed_prefix_spine path
    fun absent file =
      (ignore (Posix.FileSys.lstat file); false)
      handle OS.SysErr (_, err) => err = SOME Posix.Error.noent
  in
    if not (absent spine) andalso absent (path ^ ".new") andalso
       (absent path orelse (PolyML.SaveState.showParent path <> SOME spine
         handle OS.SysErr _ => false | Fail _ => false))
    then HolbuildCheckpointSaveRuntime.remove_file spine else ()
  end

(* Replace the resumed heap with a sibling. For a direct standalone prefix,
   keep its inode under a second name and make the advance its child. The
   child's header must use that second name before we replace the original.
   Stage the heap and sidecars so the old .ok goes first and the new .ok last. *)
fun advance_failed_prefix_checkpoint path ok_text marker {sibling_depth, retain_parent} =
  let
    val new = path ^ ".new"
    val spine = failed_prefix_spine path
    val suffixes = ["", ".meta", ".prefix", ".ok"]
    fun exists file = OS.FileSys.access (file, []) handle OS.SysErr _ => false
    fun remove file = OS.FileSys.remove file handle OS.SysErr _ => ()
    fun discard_new () =
      List.app (fn suffix => (remove (new ^ suffix); remove (new ^ suffix ^ ".tmp"))) suffixes
    fun discard_attempt () =
      (discard_new (); if retain_parent then remove_unused_failed_prefix_spine path else ())
    fun reparent () =
      (PolyML.SaveState.renameParent {child = new, newParent = spine};
       (* Poly/ML does not report every write failure in renameParent. *)
       if PolyML.SaveState.showParent new = SOME spine then ()
       else raise Fail "staged checkpoint has the wrong parent")
      handle Fail message => raise OS.SysErr (message, NONE)
    fun install () =
      (remove (path ^ ".ok");
       List.app (fn suffix => OS.FileSys.rename {old = new ^ suffix, new = path ^ suffix}) suffixes)
  in
    (discard_new ();
     let val (meta_text, prefix_text) = failed_prefix_texts ()
         val meta_text = with_timeout_marker marker meta_text
         val retained = retain_parent andalso
           (remove_unused_failed_prefix_spine path;
            (Posix.FileSys.link {old = path, new = spine}; true) handle OS.SysErr _ => false)
         val depth = if retained then sibling_depth + 1 else sibling_depth
     in
       save_checkpoint "failed_prefix" false new ok_text depth;
       (* save_checkpoint drops the checkpoint on an I/O failure; then no .ok. *)
       if exists (new ^ ".ok") then
         ((if retained then reparent () else ());
          HolbuildCheckpointSaveRuntime.write_text_atomically (new ^ ".meta") meta_text;
          HolbuildCheckpointSaveRuntime.write_text_atomically (new ^ ".prefix") prefix_text;
          install ())
       else discard_attempt ()
     end)
    handle e =>
      (discard_attempt ();
       if HolbuildCheckpointSaveRuntime.checkpoint_io_failure e then
         HolbuildCheckpointSaveRuntime.warn_checkpoint_failure "failed_prefix" new e
       else raise e)
  end

fun discard_failed_prefix path =
  (HolbuildCheckpointSaveRuntime.discard_checkpoint path;
   remove_unused_failed_prefix_spine path;
   List.app (fn suffix => OS.FileSys.remove (path ^ suffix) handle OS.SysErr _ => ())
       [".meta", ".prefix"])

(* A resumed proof saves only when it got past the prefix it restored: one that
   fails at the same step would save the same state again.  A first save that
   can't write its files leaves none, as advance_failed_prefix_checkpoint
   does. *)
fun failed_prefix_save_eligible kind path attrs =
  Settings.checkpoint_enabled () andalso path <> "" andalso null attrs andalso
  (case kind of
       "termination" =>
         (case Declaration.completion () of SOME {ready, ...} => ready () | NONE => false)
     | "theorem" => true
     | "resume" => true
     | _ => false)

fun save_failed_prefix_checkpoint e =
  case Declaration.current () of
      NONE => ()
    | SOME {kind, tactic_text, failed_prefix_path, failed_prefix_ok, attrs, depth, start, ...} =>
        if not (failed_prefix_save_eligible kind failed_prefix_path attrs) then ()
        else
          let
            val marker = repeat_timeout_marker e tactic_text failed_prefix_ok
            fun keep_or_discard () =
              if Resumed.active () then Option.app (mark_failed_prefix_timeout failed_prefix_path) marker
              else discard_failed_prefix failed_prefix_path
            val standalone_depth = HolbuildProbePoints.standalone_failed_prefix_depth ()
            fun prefix_depth depth = getOpt (standalone_depth, depth)
            fun advance () =
              let
                val retain_parent = not (isSome standalone_depth) andalso
                  (case rev (PolyML.SaveState.showHierarchy ()) of
                       loaded :: parent :: _ =>
                         loaded = failed_prefix_path andalso OS.Path.file parent = "hol.state"
                     | _ => false)
              in
                advance_failed_prefix_checkpoint failed_prefix_path failed_prefix_ok marker
                  {sibling_depth = prefix_depth (depth - 1), retain_parent = retain_parent}
              end
            fun save_repl depth =
              if kind = "termination" then
                Option.app (fn path => save_checkpoint "termination_repl" false path (Int.toString start) depth)
                  (Settings.termination_repl ())
              else ()
          in
            (* Rewinding proof history cannot undo theory deltas. *)
            if Declaration.epoch () <> !theory_epoch_ref then keep_or_discard ()
            (* No checkpoint after a parse error: see HolbuildCheckpointSaveRuntime. *)
            else if QUse.hadError () then keep_or_discard ()
            else if Resumed.active () then
              (case Resumed.step_count () of
                   SOME resumed =>
                     (if #count (Attempt.completed ()) > resumed then
                        advance ()
                      else keep_or_discard ();
                      save_repl (depth - 1))
                 | NONE => ())
            else
              let
                val (meta_text, prefix_text) = failed_prefix_texts ()
                (* Once compacted, the heap stays so for a later save here. *)
                val share = Settings.take_prefix_share ()
                val _ = save_checkpoint "failed_prefix" share failed_prefix_path failed_prefix_ok (prefix_depth depth)
                val _ = remove_unused_failed_prefix_spine failed_prefix_path
              in
                ((write_text_file (failed_prefix_path ^ ".meta") (with_timeout_marker marker meta_text);
                  write_text_file (failed_prefix_path ^ ".prefix") prefix_text)
                 handle e =>
                   if HolbuildCheckpointSaveRuntime.checkpoint_io_failure e then
                     (HolbuildCheckpointSaveRuntime.warn_checkpoint_failure "failed_prefix" failed_prefix_path e;
                      discard_failed_prefix failed_prefix_path)
                   else raise e);
                save_repl depth
              end
          end

fun restore_failed_prefix_checkpoint_info (kind, name, start, tactic_text, failed_prefix_path, failed_prefix_ok) =
  Declaration.set {kind = kind, name = name, start = start, tactic_text = tactic_text,
    context_path = "", context_ok = "", failed_prefix_path = failed_prefix_path,
    failed_prefix_ok = failed_prefix_ok, attrs = [], depth = length (PolyML.SaveState.showHierarchy ())}

val set_theorem_plan = Declaration.set_plan

fun begin_theorem (kind, name, start, tactic_text, context_path, context_ok,
                   failed_prefix_path, failed_prefix_ok, proof_attrs) =
  Declaration.begin (!theory_epoch_ref)
    {kind = kind, name = name, start = start, tactic_text = tactic_text,
     context_path = context_path, context_ok = context_ok, failed_prefix_path = failed_prefix_path,
     failed_prefix_ok = failed_prefix_ok, attrs = proof_attrs, depth = length (PolyML.SaveState.showHierarchy ())}

fun finish_theorem_declaration () =
  (clear_edit_hints ();
   clear_saved_prefix ();
   Declaration.proved ();
   Declaration.set_plan NONE;
   case Declaration.finish () of
       NONE => ()
     | SOME {path, ok, depth} =>
         if scanning () orelse not (Settings.checkpoint_enabled () andalso Settings.context_checkpoints ()) then ()
         else
           timed_hol_phase "holsave" (fn () =>
             HolbuildCheckpointSaveRuntime.save_context_checkpoint
               {label = "theorem_context", default_share = false, path = path,
                ok_text = ok, depth = depth}))

(* Parse.pp_term rebuilds the printer's token splitter from the whole grammar
   for every term (about 17 ms each with vyper-hol's grammar), so a goal with
   hundreds of assumptions took seconds to print.  A one-shot user printer on
   a sentinel term captures the term printer once it is set up; printing each
   term through it does what Parse.pp_term does, without the rebuild.  HOL
   from 9bbea3b4b0 on keeps the splitter, which leaves this little to save.
   The goal is printed with the current grammars even when a script installed
   its own printer with Parse.set_term_printer.  NONE when the capture did not
   run. *)
fun cached_grammar_term_printer () =
  let
    val (tyG, tmG) = Parse.current_grammars ()
    val name = " holbuild goal printer "
    val sentinel =
      Term.mk_var (GrammarSpecials.mk_fakeconst_name
                     {original = SOME {Thy = "min", Name = name}, fake = name},
                   Type.bool)
    val captured = ref NONE
    fun capture _ _ sysprint (ppfns : term_pp_types.ppstream_funs) gravs _ _ =
      case !captured of
          SOME _ => raise term_pp_types.UserPP_Failed
        | NONE =>
            (captured := SOME (fn t =>
               Parse.mlower
                 (#ublock ppfns HOLPP.CONSISTENT 0
                    (sysprint {gravs = gravs, binderp = false,
                               depth = !Globals.max_print_depth} t)));
             smpp.nothing)
    val (_, boot) =
      Parse.print_from_grammars
        (tyG, term_grammar.add_user_printer (name, sentinel, capture) tmG)
    val _ = boot sentinel
  in
    !captured
  end
  handle Interrupt => raise Interrupt
       | _ => NONE

val with_goal_fvs_ref = ref (fn (run : unit -> unit) => run ())

val goalstack_trace_ref = ref (fn (_ : string) => 0)
val with_goalstack_trace_ref = ref (fn (_ : string * int) => fn (run : unit -> unit) => run ())

val show_types_ref = ref (fn () => 0)

structure TermMismatchHints = HolbuildTermMismatchHintsOf
  (val within = fn seconds => fn run =>
     timeout NONE seconds run () handle FunctionInterrupted => raise Interrupt
   val show_types = fn () => (!show_types_ref) ()
   val digest = HolbuildSha256.string_hex)

fun install_goal_printer_flags () =
  let
    (* Select the flag API at runtime to support older HOL pins. *)
    val modern = Option.isSome (#lookupStruct PolyML.globalNameSpace "HOLFlags")
    val with_fvs =
      if modern then "HOLFlags.with_bflags [(goalStack.print_fvs, true)]"
      else "Feedback.trace (\"Goalstack.print_goal_fvs\", 1)"
    val flags = if modern then "HOLFlags" else "Feedback"
    val types = if modern then "PP.types" else "types"
    val text =
      "val _ = (HolbuildProofRuntime.show_types_ref := (fn () => " ^ flags ^
        ".current_trace \"" ^ types ^ "\"); " ^
      "HolbuildProofRuntime.with_goal_fvs_ref := (fn run => " ^ with_fvs ^ " run ()); " ^
      "HolbuildProofRuntime.goalstack_trace_ref := " ^ flags ^ ".current_trace; " ^
      "HolbuildProofRuntime.with_goalstack_trace_ref := (fn flag => fn run => " ^
        flags ^ ".trace flag run ()));"
    val stream = TextIO.openString text
  in
    PolyML.compiler (fn () => TextIO.input1 stream, []) ()
  end

exception GoalOutputLimit

fun bounded_goal_output limit =
  let
    val state = ref (0, [] : string list)
    fun put chunk =
      let
        val (bytes, chunks) = !state
        val left = limit - bytes
        val n = size chunk
      in
        if n <= left then
          (if n = 0 then () else state := (bytes + n, chunk :: chunks))
        else
          let
            val prefix = HolbuildDiagnosticLimits.utf8_prefix chunk left
            val _ = if prefix = "" then () else state := (bytes + size prefix, prefix :: chunks)
          in raise GoalOutputLimit end
      end
    fun put_choice chunk choose =
      let
        val (bytes, chunks) = !state
        val _ = put chunk
      in
        case choose () of
            NONE => ()
          | SOME replacement => state := (bytes + size replacement, replacement :: chunks)
      end
  in
    {put = put, put_choice = put_choice, contents = fn () => String.concat (rev (#2 (!state))),
     bytes = fn () => #1 (!state)}
  end

fun render_goal put goal =
  let
    val final_newline = ref false
    fun emit chunk = (put chunk; final_newline := chunk = "\n")
  in
    PP.prettyPrint (emit, 100) (goalStack.std_pp_goal goal);
    if !final_newline then () else put "\n"
  end

fun render_goal_differences all_limit (put, bytes, put_choice) numbered first rest =
  let
    val reverse_assumptions = (!goalstack_trace_ref) "Goalstack.print_assums_reversed" > 0
    val assumption_limit = "Goalstack.howmany_printed_assums"
    val visible = (!goalstack_trace_ref) assumption_limit
    fun displayed assumptions =
      let val shown = List.take (assumptions, Int.min (length assumptions, visible))
      in if reverse_assumptions then shown else rev shown end
    val first = displayed first

    fun difference count (a :: more) (remaining as b :: suffix) =
          if Term.identical a b then difference (count + 1) more suffix else (count, remaining)
      | difference count _ remaining = (count, remaining)

    fun candidate limit render =
      let
        val buffer = bounded_goal_output limit
        val complete = (render (#put buffer); true) handle GoalOutputLimit => false
      in (#contents buffer (), complete) end

    fun render (goal as (assumptions, conclusion)) =
      let
        val (shared, suffix) = difference 0 first (displayed assumptions)
      in
        if shared = 0 then render_goal put goal
        else
          let
            val left = all_limit - bytes ()
            val shown = length suffix
            val own = if reverse_assumptions then suffix else rev suffix
            val hidden = length assumptions - shown - (if reverse_assumptions then shared else 0)
            (* Closed placeholders preserve HOL's numbering without contributing free variables. *)
            val remaining = own @ List.tabulate (hidden, fn _ => boolSyntax.T)
            val (short, complete) = candidate left (fn emit =>
              (emit ("First " ^ Int.toString shared ^ " assumptions as in goal 1:\n");
               (!with_goalstack_trace_ref) (assumption_limit, shown)
                 (fn () => render_goal emit (remaining, conclusion))))
            val full_limit = if complete then size short - 1 else left
          in
            (* Publish the compact candidate before the comparison can time out. *)
            put_choice short (fn () =>
              let val (full, full_complete) = candidate full_limit (fn emit => render_goal emit goal)
              in
                if full_complete then SOME full
                else if complete then NONE
                else raise GoalOutputLimit
              end)
          end
      end

    fun loop _ [] = ()
      | loop index (goal :: remaining) =
          (numbered index (fn () => render goal); loop (index + 1) remaining)
  in
    loop 2 rest
  end

fun render_failed_goals total goals =
  let
    val top_limit = 1024 * 1024
    val configured_limit = HolbuildDiagnosticLimits.failed_goals ()
    val all_ceiling = 4 * top_limit
    val differences = Settings.goal_differences ()
    val all_limit =
      if differences then 4096
      else if configured_limit = 0 then all_ceiling else Int.min (configured_limit, all_ceiling)
    val top = ref NONE
    val top_overflow = ref false
    val all = bounded_goal_output all_limit
    val restore_printer = ref (fn () => ())
    fun install_printer printer =
      let val old = Parse.get_term_printer ()
      in
        restore_printer := (fn () => ignore (Parse.set_term_printer old));
        ignore (Parse.set_term_printer printer)
      end
    fun numbered index render =
      (#put all ("holbuild goal " ^ Int.toString index ^ " of " ^ Int.toString total ^ ":\n");
       render ())
    fun render_rest _ [] = ()
      | render_rest index (goal :: rest) =
          (numbered index (fn () => render_goal (#put all) goal); render_rest (index + 1) rest)
    fun render () =
      case goals of
          [] => top := SOME "<no open goals>\n"
        | goal :: rest =>
            let
              val _ = Option.app install_printer (cached_grammar_term_printer ())
              val buffer = bounded_goal_output top_limit
              val text = (render_goal (#put buffer) goal; SOME (#contents buffer ()))
                handle GoalOutputLimit =>
                  if differences then (top_overflow := true; NONE) else raise GoalOutputLimit
            in
              top := text;
              if null rest then ()
              else if differences then
                render_goal_differences all_limit (#put all, #bytes all, #put_choice all) numbered
                  (if !top_overflow then [] else #1 goal) rest
              else (numbered 1 (fn () => Option.app (#put all) text); render_rest 2 rest)
            end
    fun render_timed () = timeout NONE (scan_print_budget ()) render ()
    fun render_with_assumptions () =
      if differences andalso total > 1 then
        let val flag = "Goalstack.howmany_printed_assums"
        in
          (* Legacy HOL's global trace must also unwind on the waiting thread. *)
          (!with_goalstack_trace_ref) (flag, (!goalstack_trace_ref) flag) render_timed
        end
      else render_timed ()
    val result =
      if !scan_probe_interrupted then TimeoutException Interrupt
      else capture_timeout (fn () => (!with_goal_fvs_ref) render_with_assumptions) ()
    (* The renderer may have been killed before it could restore the printer. *)
    val _ = (!restore_printer) ()
    val (stopped, interrupted) =
      case result of
          TimeoutResult () => (NONE, false)
        | TimeoutException GoalOutputLimit => (SOME "goal rendering reached the byte limit", false)
        | TimeoutException FunctionTimeout => (SOME "goal rendering timed out", false)
        | TimeoutException FunctionInterrupted => (SOME "goal rendering was interrupted", true)
        | TimeoutException Interrupt => (SOME "goal rendering was interrupted", true)
        | TimeoutException e => raise e
    val top_stop = if !top_overflow then SOME "goal rendering reached the byte limit" else stopped
    val top_notice =
      case (!top, top_stop) of
          (NONE, SOME why) => "holbuild failed tactic top input goal omitted: " ^ why ^ "\n"
        | _ => ""
    val all_notice =
      case stopped of
          NONE => ""
        | SOME why =>
            let val bytes = #bytes all ()
            in
              "\nholbuild failed tactic input goals truncated after " ^ Int.toString bytes ^ " bytes" ^
              (if bytes = all_limit then "\n" else " (" ^ why ^ ")\n")
            end
    val all_text =
      if total <= 1 then ""
      else String.concat ["holbuild all failed tactic input goals:\n", #contents all (), all_notice,
                          "holbuild end all failed tactic input goals\n"]
  in
    {text = String.concat ["holbuild failed tactic top input goal:\n", getOpt (!top, ""),
                           "holbuild end failed tactic top input goal\n", top_notice, all_text],
     interrupted = interrupted}
  end

structure MismatchHints =
struct
  structure H = TermMismatchHints
  structure Report = HolbuildMismatchReport
  val retained_rows = ref ([] : (int * hint_failure) list)
  val spent = ref false

  fun reset () = (clear_edit_hints (); retained_rows := []; spent := false)
  fun retain row failure =
    if row < 64 then Option.app (fn value => retained_rows := (row, value) :: !retained_rows) failure else ()

  fun kind H.lookalike = "lookalike"
    | kind H.hidden_tyvar = "hidden_tyvar"
    | kind H.match_mismatch = "match_mismatch"

  fun encode row ({kind = tag, text, index, total, sha256} : H.note) =
    String.concatWith "\t" [Int.toString row, kind tag, Int.toString index, Int.toString total,
                            sha256, String.toString text] ^ "\n"

  fun replay terms (index, total, shown) =
    let
      val (assumptions, conclusion) = List.nth (terms, index - 1)
      val limit = "Goalstack.howmany_printed_assums"
      fun compact shared =
        let
          val reversed = (!goalstack_trace_ref) "Goalstack.print_assums_reversed" > 0
          val n = Int.min (length assumptions, (!goalstack_trace_ref) limit)
          val shown_count = n - shared
          val visible = List.take (assumptions, n)
          val own = if reversed then List.drop (visible, shared) else List.take (visible, shown_count)
          val hidden = length assumptions - shown_count - (if reversed then shared else 0)
          val remaining = own @ List.tabulate (hidden, fn _ => boolSyntax.T)
          fun render emit =
            (emit ("First " ^ Int.toString shared ^ " assumptions as in goal 1:\n");
             (!with_goalstack_trace_ref) (limit, shown_count)
               (fn () => render_goal emit (remaining, conclusion)))
        in ((remaining, conclusion), render) end
      fun shared_count () =
        if index = 1 orelse not (Settings.goal_differences ()) orelse not (String.isPrefix "First " shown)
        then NONE
        else
          case (Int.fromString (String.extract (shown, 6, NONE)) handle Overflow => NONE) of
              SOME n =>
                if n > 0 andalso n <= Int.min (length assumptions, (!goalstack_trace_ref) limit) andalso
                   String.isPrefix ("First " ^ Int.toString n ^ " assumptions as in goal 1:\n") shown
                then SOME n else NONE
            | NONE => NONE
      val (goal, render) =
        case shared_count () of
            SOME n => compact n
          | NONE => ((assumptions, conclusion), fn emit => render_goal emit (assumptions, conclusion))
    in {terms = goal, index = index, total = total, shown = shown, render = render} end

  fun publish path failures =
    if null failures orelse !spent then ()
    else
      let
        val _ = spent := true
        val allowance = Real.min (0.5, scan_print_budget ())
        val deadline = Time.+ (Time.now (), Time.fromReal allowance)
        fun left () = Time.toReal (Time.- (deadline, Time.now ()))
        fun scan (row, {terms, text}) =
          let
            val goals = timeout NONE (left ()) (fn () => map (replay terms) (Report.slices text)) ()
          in
            case H.scan {goals = goals, seconds = left ()} of
                H.Notes notes => String.concat (map (encode row) notes)
              | H.Omitted _ => ""
          end
          handle Interrupt => raise Interrupt | _ => ""
        fun loop [] results = results
          | loop (failure :: rest) results =
              if left () <= 0.0 then results
              else loop rest (scan failure :: results)
        val flag = "Goalstack.howmany_printed_assums"
        val result = ref []
        fun run () = result := loop failures []
        val _ = (!with_goal_fvs_ref) (fn () =>
          (!with_goalstack_trace_ref) (flag, (!goalstack_trace_ref) flag) run)
        val body = String.concat (rev (!result))
      in
        if body = "" then () else HolbuildCheckpointSaveRuntime.write_text_atomically path
          (HolbuildSha256.string_hex body ^ "\n" ^ body)
      end
      handle Interrupt => raise Interrupt | _ => ()

  fun ordinary NONE = ()
    | ordinary (SOME failure) =
        Option.app (fn marker => publish (marker ^ ".proof-failure-hints") [(0, failure)])
          (Settings.timeout_marker ())

  fun finish_scan () =
    let val kept = !retained_rows before retained_rows := []
    in
      Option.app (fn {dir, ...} => publish (OS.Path.concat (dir, "scan-hints")) (rev kept)) (!scan_config) end
end

fun failed_declaration_lines () =
  case Declaration.current () of
      NONE => ""
    | SOME {name, start, ...} =>
        "\nholbuild failed theorem: " ^ name ^
        "\nholbuild failed declaration start: " ^ Int.toString start

fun failed_step_end_line () =
  case Option.map #2 (Failure.span ()) of
      NONE => ""
    | SOME end_pos => "\nholbuild failed fragment end: " ^ Int.toString end_pos

fun failed_step_span_line () =
  case Failure.span () of
      NONE => ""
    | SOME (start_pos, end_pos) =>
        String.concat ["\nholbuild failed fragment span: ", Int.toString start_pos,
                       " ", Int.toString end_pos]

fun failed_plan_position_line () =
  case Failure.position () of
      NONE => ""
    | SOME (index, kind, label) =>
        String.concat ["\nholbuild plan position: ", HolbuildProofIr.format_index index,
                       " ", kind, " ", display_label label]

fun install_repl_proof_state bind_termination =
  (Declaration.set_repl_binding bind_termination;
   Declaration.proved ();
   Declaration.set_plan NONE;
   Settings.clear_termination_repl ();
   Prover.reset ();
   HolbuildRuntime.restore_prover ();
   proofManagerLib.add
     (Manager.PF (Manager.GOALSTACK (Attempt.history ()), Manager.id_tacm));
   ())

fun project_history f = History.project f (Attempt.history ())

fun init_history final g limit =
  Attempt.init_history (History.new_history {obj = goalStack.new_goal g final, limit = Int.max (15, limit)})

fun apply_history f =
  HolbuildHolFlags.quiet_goalstack (fn () => History.apply f (Attempt.history ()))

fun prepare_history_append () = Attempt.set_history_limit (Attempt.history_count () + 2)

fun append_history f =
  (prepare_history_append ();
   Attempt.append_history (apply_history f))

fun append_history_with_timeout kind relative label program f =
  (prepare_history_append ();
   Attempt.append_history (with_step_timeout kind relative label program apply_history f))

fun history_top_goals () = project_history goalStack.top_goals

fun alpha_convert_to_goal g th =
  let
    val goal_concl = #2 g
    val th_concl = Thm.concl th
  in
    if Term.identical th_concl goal_concl then th
    else Thm.EQ_MP (Thm.ALPHA th_concl goal_concl) th
  end

fun history_top_thm g = alpha_convert_to_goal g (project_history goalStack.extract_thm)

fun trim_left s =
  let
    val n = size s
    fun loop i = if i >= n orelse not (Char.isSpace (String.sub(s, i))) then i else loop (i + 1)
    val i = loop 0
  in String.extract(s, i, NONE) end

fun drop_prefix prefix s =
  if String.isPrefix prefix s then SOME (String.extract(s, size prefix, NONE)) else NONE

fun diagnostic_fragment_label label =
  let val s = trim_left label
  in
    if s = ">- solved" then "branch close"
    else
      case drop_prefix ">> " s of
          SOME rest => rest
        | NONE =>
          case drop_prefix ">- " s of
              SOME rest => rest
            | NONE => s
  end

fun print_goal_state label goals = timed_hol_phase "holprint" (fn () =>
  let
    val total = length goals
    val header =
      String.concat ["\nholbuild goal state at failed fragment: ", diagnostic_fragment_label label,
                     failed_declaration_lines (), failed_step_end_line (), failed_step_span_line (),
                     failed_plan_position_line (),
                     "\nholbuild failed tactic input goal count: ", Int.toString total, "\n"]
  in
    Failure.mark_printed ();
    if not (scanning ()) then
      (HolbuildBoundedOutput.text (TextIO.stdErr, header); TextIO.flushOut TextIO.stdErr)
    else ();
    if not (scanning ()) orelse isSome (!scan_reporting) then
      let
        val report = Option.map (fn capture => capture
          {tactic = diagnostic_fragment_label label, span = Failure.span ()}) (!scan_reporting)
        val rendered = render_failed_goals total goals
        val _ = if scanning () then () else HolbuildBoundedOutput.text (TextIO.stdErr, #text rendered)
      in
        Option.app (fn record => record rendered goals) report
      end
    else ()
  end)

fun print_current_goal_state label =
  print_goal_state label (history_top_goals() handle _ => [])

fun print_finish_goal_state name =
  let
    fun print label = (print_current_goal_state label; true)
  in
    case Failure.span () of
        SOME span =>
          Failure.with_span span (fn () =>
            print (case Failure.position () of SOME (_, _, label) => label | NONE => name ^ " finish"))
      | NONE =>
          let val tactic_end = size (Declaration.tactic_text ())
          in Failure.with_span (tactic_end, tactic_end) (fn () => print (name ^ " finish")) end
  end

fun print_step_failure_goal_state label goals =
  print_goal_state label goals
  handle print_e =>
    HolbuildBoundedOutput.text (TextIO.stdErr,
      String.concat ["holbuild failed to print goal state: ", General.exnMessage print_e, "\n"])

(* A direct failed-prefix continuation has no outer theorem declaration
   to wrap the exception before HOL reports it. *)
fun reportable_failure e =
  case e of TacticInterrupted _ => false | Portable.Interrupt => false
          | IO.Io _ => false | OS.SysErr _ => false | _ => true

fun past_resumed () =
  case Resumed.step_count () of
      SOME resumed => #count (Attempt.completed ()) > resumed
    | NONE => false

fun early_failure_path e =
  if not (reportable_failure e) then NONE else
    case Declaration.current () of
        SOME {kind, failed_prefix_path, attrs, ...} =>
          if Resumed.active () andalso
             failed_prefix_save_eligible kind failed_prefix_path attrs andalso
             Declaration.epoch () = !theory_epoch_ref andalso not (QUse.hadError ()) andalso
             past_resumed ()
          then OS.Process.getEnv "HOLBUILD_EARLY_FAILURE"
          else NONE
      | NONE => NONE

fun failure_marker_exists file =
  OS.FileSys.access (file, []) handle OS.SysErr _ => false

fun wait_failure_ready timeout path =
  let
    val deadline = Option.map (fn interval => Time.+ (Time.now (), interval)) timeout
    fun expired () = case deadline of NONE => false | SOME stop => Time.>= (Time.now (), stop)
    fun await () =
      if not (failure_marker_exists path) then true
      else if expired () then (OS.FileSys.remove path; false)
      else (ignore (Posix.Process.sleep (Time.fromMilliseconds 1)); await ())
    val _ = HolbuildProbePoints.write_edit_replay ()
    val _ = print_hol_phases true
    val _ = TextIO.flushOut TextIO.stdOut
    val _ = TextIO.flushOut TextIO.stdErr
    val _ = HolbuildCheckpointSaveRuntime.write_text_atomically path ""
    val _ = Phases.mark_failure_ready ()
  in await () end

fun pause_failure_save_for variable =
  case OS.Process.getEnv variable of
      NONE => ()
    | SOME dir =>
        let
          val release = OS.Path.concat (dir, "release")
          fun wait () =
            if failure_marker_exists release then ()
            else (ignore (Posix.Process.sleep (Time.fromMilliseconds 10)); wait ())
        in
          HolbuildCheckpointSaveRuntime.write_text_atomically (OS.Path.concat (dir, "reached")) "";
          wait ()
        end

fun pause_failure_save () = pause_failure_save_for "HOLBUILD_TEST_FAILED_PREFIX_SAVE_PAUSE"

fun print_failure_exception e =
  let
    val location =
      case PolyML.Exception.exceptionLocation e of
          NONE => ""
        | SOME {file, startLine, ...} => " at " ^ file ^ ":" ^ FixedInt.toString startLine
    val message = General.exnMessage e
      handle Match => (Feedback.exn_to_string e handle Match => General.exnName e)
  in
    HolbuildBoundedOutput.text (TextIO.stdErr, "\nholbuild failure-ready: Uncaught exception" ^ location ^
      ": " ^ message ^ "\n")
  end

fun signal_failure_ready path e =
  (print_failure_exception e; ignore (wait_failure_ready (SOME (Time.fromSeconds 5)) path); pause_failure_save ())
  handle OS.SysErr _ => () | IO.Io _ => ()

val pending_edit_failure = ref (NONE : (string * (unit -> unit) * (bool -> unit)) option)
val edit_failure_open = ref true

fun finish_edit_failure wait uncaught =
  (if wait then () else clear_edit_hints ();
   case !pending_edit_failure of
      NONE => ()
    | SOME (path, prepared, finish) =>
        let
          val _ = pending_edit_failure := NONE
          fun acknowledge () =
            (Option.app print_failure_exception uncaught;
             HolbuildCheckpointSaveRuntime.write_text_atomically (path ^ ".parents")
               (String.concat (map (fn thy => thy ^ "\n") (HolbuildProbePoints.failure_parents ())));
             Phases.add_hol_phase "holscriptend" (Time.toMilliseconds (Time.now ()));
             prepared ();
             if wait then wait_failure_ready NONE path else true)
          val accepted = acknowledge () handle e => (finish false; raise e)
        in
          finish accepted;
          let val retained = !edit_hints before clear_edit_hints ()
          in if wait then MismatchHints.ordinary retained else () end
        end)

val _ = HolbuildRuntime.on_edit_exception := (fn e => finish_edit_failure true (SOME e))

fun discard_edit_failure () =
  (clear_edit_hints ();
   edit_failure_open := false;
   case !pending_edit_failure of
       NONE => ()
     | SOME (_, _, finish) => (pending_edit_failure := NONE; finish false))

(* Prepare handles while the parent renders the failure. EOF discards the
   retained state. The verdict acknowledgement releases the save. On the
   preview pipe, a byte instead of EOF reports an interrupted preview. *)
fun fork_failure_save preview_handles handles_path pause save =
  let
    val {infd, outfd} = Posix.IO.pipe ()
    val preview = if preview_handles then SOME (Posix.IO.pipe ()) else NONE
    val signal_byte = Word8VectorSlice.full (Byte.stringToBytes "1")
    fun prepare () =
      case preview of
          NONE => save
        | SOME {infd, outfd} =>
            let
              val _ = Posix.IO.close infd
              val (handles, persist) = HolbuildProbePoints.prepare_failure_points save
              val _ = Option.app (fn path => HolbuildCheckpointSaveRuntime.write_text_atomically path handles) handles_path
              val _ = if !scan_probe_interrupted then ignore (Posix.IO.writeVec (outfd, signal_byte)) else ()
            in Posix.IO.close outfd; persist end
  in
    case Posix.Process.fork () of
        NONE =>
          ((let
              val _ = Posix.IO.close outfd
              val _ = Option.app (fn {close_in_child, ...} => close_in_child ()) (!pending_scan_point)
              val persist = prepare ()
            in
              if Word8Vector.length (Posix.IO.readVec (infd, 1)) = 0 then ()
              else (if pause then pause_failure_save () else (); persist ());
              Posix.Process.exit 0w0
            end)
           handle _ => Posix.Process.exit 0w1)
      | SOME pid =>
          let
            val _ = Posix.IO.close infd
            val _ = Posix.IO.setfd (outfd, Posix.IO.FD.cloexec)
            val readfd = Option.map (fn {infd, outfd} => (Posix.IO.close outfd; infd)) preview
            fun prepared () = Option.app (fn fd =>
              if Word8Vector.length (Posix.IO.readVec (fd, 1)) > 0 then scan_probe_interrupted := true else ()) readfd
            fun close_in_child () =
              (Option.app Posix.IO.close readfd; Posix.IO.close outfd)
            fun finish accepted =
              (Option.app Posix.IO.close readfd;
               if accepted then ignore (Posix.IO.writeVec (outfd, signal_byte)) else ();
               Posix.IO.close outfd;
               case Posix.Process.waitpid (Posix.Process.W_CHILD pid, []) of
                   (_, Posix.Process.W_EXITED) => ()
                 | _ => raise Fail "could not save the failure state")
          in (prepared, {finish = finish, close_in_child = close_in_child}) end
  end

fun fork_failure_point handles_path pause save =
  fork_failure_save (HolbuildProbePoints.enabled ()) handles_path pause save

fun save_edit_failure e {save, report_location} =
  case OS.Process.getEnv "HOLBUILD_EDIT_FAILURE" of
      NONE =>
        Option.app (fn run =>
          if isSome (!scan_config) andalso not (scanning ()) then
            let val (prepared, saver) = fork_failure_point NONE false run
            in
              pending_scan_point := SOME saver;
              prepared () handle e => (finish_scan_point false; raise e)
            end
          else run ()) save
    | SOME path =>
        if not (!edit_failure_open) orelse isSome (!pending_edit_failure) then ()
        else if not (reportable_failure e) then
          (case e of IO.Io _ => Option.app (fn report => report ()) report_location
                   | OS.SysErr _ => Option.app (fn report => report ()) report_location
                   | _ => ())
        else
          let
            val capture =
              if Declaration.epoch () = !theory_epoch_ref andalso not (QUse.hadError ())
              then save else report_location
            val (prepared, finish) =
              case capture of
                  SOME run =>
                     let val (prepared, {finish, ...}) = fork_failure_point (SOME (path ^ ".handles")) true run
                     in (prepared, finish) end
                | NONE => (fn () => (), fn _ => ())
          in
            pending_edit_failure := SOME (path, prepared, finish);
            OS.Process.atExit (fn () => finish_edit_failure true NONE)
          end

fun take_goals n goals =
  let
    fun loop 0 _ acc = rev acc
      | loop _ [] acc = rev acc
      | loop k (goal :: rest) acc = loop (k - 1) rest (goal :: acc)
  in
    loop (Int.max(0, n)) goals []
  end

fun history_is_proved () =
  ((project_history goalStack.extract_thm; true) handle _ => false)

fun active_focus_snapshot label =
  case #focus (Attempt.current ()) of
      [] =>
        (let val goals = history_top_goals()
         in {goals = goals, total_count = length goals, generated_count = length goals, tail_count = 0} end
         handle e => if history_is_proved () then {goals = [], total_count = 0, generated_count = 0, tail_count = 0} else raise e)
    | tail_count :: _ =>
        (let
           val goals = history_top_goals()
           val total_count = length goals
           val generated_count = total_count - tail_count
         in
           if generated_count < 0 then
             raise Fail (String.concat ["focus tail count exceeds open goals: ", label,
                                        " (tail count ", Int.toString tail_count,
                                        ", open goals ", Int.toString total_count, ")"])
           else {goals = goals, total_count = total_count, generated_count = generated_count, tail_count = tail_count}
         end
         handle e => if tail_count = 0 andalso history_is_proved () then {goals = [], total_count = 0, generated_count = 0, tail_count = tail_count} else raise e)

(* A custom preview printer must not change the heap that a failed point saves. *)
fun scan_probe_preview dir render =
  let
    val preview = OS.Path.concat (dir, "probe-preview")
    val _ = HolbuildProbePoints.in_forked_process (fn () =>
      write_text_file preview ("0" ^ render () handle Interrupt => "1"))
    val input = TextIO.openIn preview
    fun read () = if TextIO.input1 input = SOME #"1" then NONE else SOME (TextIO.inputAll input)
    val result = (read () before TextIO.closeIn input)
      handle e => (TextIO.closeIn input handle _ => (); raise e)
    val _ = OS.FileSys.remove preview
  in result end

(* How many goals each `each:` step along PATH ran over, outermost first, read
   from its open frame; none unless every one of them is open. *)
fun each_counts path =
  let
    fun count (EachFrame (frame_path, iter, remaining, _)) =
          if path_has_prefix (frame_path @ [HolbuildProofIr.PathEach iter]) path
          then SOME (iter + remaining) else NONE
      | count (CaseFrame _) = NONE
    val counts = List.mapPartial count (rev (#frames (Attempt.current ())))
    fun is_each (HolbuildProofIr.PathEach _) = true
      | is_each _ = false
  in if length counts = length (List.filter is_each path) then counts else [] end

(* Probe points (probe_points_runtime.sml): reports one of this proof's, at
   PATH, with the goals of the point rendered from the first; COUNT is the
   goals it is applied to.  A state is saved here when SAVED is given: it holds
   the statement and what the state itself stands at, which is the point's own
   unless a timeout's outer combinator saves it. *)
fun probe_point_at live_failure kind path each span note saved count goals =
  case Declaration.current () of
      NONE => ()
    | SOME {kind = proof_kind, name, failed_prefix_path = prefix_path, failed_prefix_ok = prefix_ok, attrs, depth, start, ...} =>
        let
          val buffer = bounded_goal_output 65536
          val interrupted =
            case !scan_report of SOME {goals = {interrupted, ...}, ...} => interrupted | NONE => false
          val failure_preview = not live_failure andalso (kind = "failed" orelse kind = "continuation")
          val omitted = "<goal rendering interrupted>\n"
          fun render () =
            (((case goals of
                   goal :: _ => render_goal (#put buffer) goal
                 | [] => #put buffer "<no open goals>\n") handle GoalOutputLimit => ());
             (#contents buffer) ())
          val goal =
            ((case if failure_preview then Option.map #dir (!scan_config) else NONE of
                  SOME dir =>
                    if interrupted orelse !scan_probe_interrupted then omitted
                    else (case (if scanning () then scan_probe_preview dir render else SOME (render ()) handle Interrupt => NONE) of
                              SOME text => text
                            | NONE => (scan_probe_interrupted := true; omitted))
                | NONE => render ())
             handle Interrupt => raise Interrupt
                  | e => HolbuildProbePoints.end_run e)
          val continuation_ok =
            if failure_preview andalso not (scanning ()) andalso
               Option.isSome (Declaration.plan ()) andalso
               failed_prefix_save_eligible proof_kind prefix_path attrs andalso
               Declaration.epoch () = !theory_epoch_ref
            then SOME prefix_ok else NONE
          fun saved_state ({path, goals, focus, application} : probe_state) : HolbuildProbePoints.saved =
            {statement = project_history goalStack.initial_goal, goals = goals, focus = focus,
             path = path_text path, application = application}
          fun save state (save_path, ok_text) =
            HolbuildProbePoints.in_forked_process (fn () =>
              (if isSome (!scan_config) andalso not (scanning ()) then reset_scan () else ();
               HolbuildProbePoints.saved_ref := SOME (saved_state state);
               HolbuildProbePoints.replay := NONE;
               failed_point_metadata :=
                 Option.map (fn _ => #1 (failed_prefix_texts ())) continuation_ok;
               HolbuildCheckpointSaveRuntime.save_checkpoint
                {label = "probe_point", default_share = false, path = save_path, ok_text = ok_text,
                 depth = if Resumed.active () then depth - 1 else depth}))
        in
          let
            val point = {kind = if scanning () then "scan-failed" else kind,
                         decl = name, decl_start = start, path = path_text path,
                         each = if scanning () then [] else each,
                         span = span, goal_count = count, goal = goal, note = note}
          in
            if scanning () then
              Option.app (fn state =>
                let
                  val index = Int.toString (length (!scan_assumptions))
                  fun ready line =
                    let
                      val name = index ^ ".point"
                      val dir = #dir (valOf (!scan_config))
                      val path = OS.Path.concat (dir, name)
                      fun await () =
                        if failure_marker_exists path then
                          (check_scan_limit (Time.now ()); OS.Process.sleep (Time.fromMilliseconds 1); await ())
                        else ()
                    in check_scan_limit (Time.now ()); scan_write name line; await () end
                  fun persist target =
                    (check_scan_limit (Time.now ());
                     pause_failure_save_for "HOLBUILD_TEST_SCAN_SAVE_PAUSE";
                     save state target)
                in HolbuildProbePoints.record_scan_failure point
                     {dir = OS.Path.concat (#dir (valOf (!scan_config)), "points"),
                      assumed = rev (!scan_assumptions), skipped = rev (!scan_skipped), save = persist, ready = ready} end) saved
            else HolbuildProbePoints.report live_failure point
              {save = Option.map save saved, continuation_ok = continuation_ok,
               state = Option.map (fn state => fn () => saved_state state) saved}
          end
        end

val probe_point = probe_point_at false

fun failure_points_enabled () =
  HolbuildProbePoints.enabled () orelse HolbuildProbePoints.scan_points_enabled ()

(* The tactic text a step's span covers. *)
fun step_source (start_pos, end_pos) =
  let val text = Declaration.tactic_text ()
  in
    if start_pos < 0 orelse end_pos > size text orelse start_pos > end_pos then ""
    else String.substring (text, start_pos, end_pos - start_pos)
  end

(* A state saved here stands before the step at PATH over the open goals,
   the first FOCUS of which the step applies to. *)
fun probe_state_here path application focus =
  let val goals = history_top_goals () handle _ => []
  in {path = path, goals = goals, focus = focus, application = application} end

(* The step that failed, as it was when it failed, with the goals it was
   applied to. *)
type failed_step = {path : HolbuildProofIr.proof_path, each : int list, span : (int * int) option,
                    goals : Abbrev.goal list, application : string, reported : int option,
                    scan_state : probe_state option}

fun failed_step_at path each span goals application reported : failed_step =
  {path = path, each = each, span = SOME span, goals = goals, application = application, reported = reported,
   scan_state = if scanning () then SOME (probe_state_here path application (length goals)) else NONE}

fun replay_wants kind path span =
  case Declaration.current () of
      SOME {start, ...} => HolbuildProbePoints.wants_point start (path_text path) span kind
    | NONE => false

fun replay_failure note ({path, each, span, goals, application, ...} : failed_step) =
  if replay_wants "failed" path span then
    probe_point_at true "failed" path each span note
      (SOME (probe_state_here path application (length goals))) (length goals) goals
  else ()

fun failed_step_now goals : failed_step =
  let val span = Option.getOpt (Failure.span (), (0, size (Declaration.tactic_text ())))
    val path = Attempt.path ()
  in failed_step_at path (each_counts path) span goals (step_source span) (!HolbuildProbePoints.failed_execution) end

(* The failed step a timeout left behind: the combinator that handles the
   timeout puts the runtime back before it reports. *)
val failed_leaf_ref = ref NONE : failed_step option ref

(* Where a combinator that is not tried again saves its state: before its
   body, at its own path. *)
fun outer_state path proof_step =
  probe_state_here path
    (HolbuildProofIr.step_label proof_step ^ " " ^
     step_source (HolbuildProofIr.step_start proof_step, HolbuildProofIr.step_end proof_step))
    (#generated_count (active_focus_snapshot "probe") handle _ => 0)

(* OUTER, when given, is the state of the combinator the failed step is in,
   which is where it is saved; NOTE says what the state stands at otherwise
   (nothing, for a step whose own state it is). *)
fun note_first_scan_failure () =
  if isSome (!scan_config) andalso not (scanning ()) andalso not (isSome (!scan_failure_at))
  then scan_failure_at := SOME (Time.now ()) else ()

fun probe_failed_step e note outer ({path, each, span, goals, application, reported, scan_state} : failed_step) =
  let
    val _ = note_first_scan_failure ()
    val _ = if scanning () then () else Option.app HolbuildProbePoints.report_failed_execution reported
    val _ = Failure.mark_emitted ()
    fun save () =
      case outer of
          NONE => probe_point "failed" path each span note
                    (SOME (probe_state_here path application (length goals))) (length goals) goals
        | SOME (state as {path = outer_path, goals = outer_goals, focus, ...}) =>
            (probe_point "failed" path each span "outer-combinator" NONE (length goals) goals;
             probe_point "continuation" outer_path [] NONE "" (SOME state) focus (take_goals focus outer_goals))
    fun report_location () = probe_point "failed" path each span note NONE (length goals) goals
  in
    case scan_state of
        SOME state => pending_scan_point := SOME
          {finish = fn reported => if reported then probe_point "failed" path each span note (SOME state) (#focus state) goals else (),
           close_in_child = fn () => ()}
      | NONE =>
          if HolbuildProbePoints.enabled ()
          then save_edit_failure e {save = SOME save, report_location = SOME report_location}
          else ()
  end

fun reports_step_failure () =
  failure_points_enabled () orelse HolbuildProbePoints.measuring_executions ()

(* A structural step that fails (selected goals left open, a case count that
   does not match) is a failing step of the proof too: it is reported as a
   step is, at once or, inside a combinator that may recover, by the
   combinator that finally fails, while its goals are still in place.  NOTE
   says what its state stands at when that is after what the step did before
   it failed (a body that left goals open, a repeat that reached its guard),
   and is empty when the step had done nothing. *)
fun probe_structural_failure reported note path proof_step e =
  if not (reports_step_failure ()) then ()
  else
    let
      val {goals, generated_count, ...} = active_focus_snapshot "structural" handle _ =>
        {goals = [], total_count = 0, generated_count = 0, tail_count = 0}
      val start_pos = HolbuildProofIr.step_start proof_step
      val end_pos = HolbuildProofIr.step_end proof_step
      val step = failed_step_at path (each_counts path) (start_pos, end_pos) (take_goals generated_count goals)
        (HolbuildProofIr.step_label proof_step ^ " " ^ step_source (start_pos, end_pos)) reported
    in
      replay_failure note step;
      if !suppress_expected_failure_diagnostics_ref
      then suppressed_failure_diagnostic_ref := SOME (fn outer => probe_failed_step e note outer step)
      else probe_failed_step e note NONE step
    end

(* A leaf whose tactic cannot be constructed fails the proof before its first
   step: the point is that leaf, with the state of the proof's start. *)
fun probe_construction_failure reported path proof_step e =
  if not (reports_step_failure ()) then ()
  else
    let
      val goals = history_top_goals () handle _ => []
      val start_pos = HolbuildProofIr.step_start proof_step
      val end_pos = HolbuildProofIr.step_end proof_step
    in
      probe_failed_step e "construction" NONE
        (failed_step_at path [] (start_pos, end_pos) goals
          (HolbuildProofIr.step_label proof_step ^ " " ^ step_source (start_pos, end_pos)) reported)
    end

(* A leaf of a proof inside `local` that a factory holds is built in the
   local scope; marked text would compile at top level, outside it, so the
   holes of such a leaf stay unmarked. *)
fun in_local_with_factory program =
  case (Declaration.current (), Prover.factories ()) of
      (SOME {context_path = "", ...}, SOME {tactics, list_tactics}) =>
        List.exists (fn (text, _) => text = program) tactics orelse
        List.exists (fn (text, _) => text = program) list_tactics
    | _ => false

fun probe_hole_step proof_step =
  case proof_step of
      HolbuildProofIr.StepTactic {start_pos, end_pos, program, ...} =>
        if HolbuildProbePoints.enabled () andalso HolbuildProbePoints.is_hole program
           andalso not (in_local_with_factory program) then
          let
            val {goals, generated_count, ...} = active_focus_snapshot "hole" handle _ =>
              {goals = [], total_count = 0, generated_count = 0, tail_count = 0}
            val focused = take_goals generated_count goals
          in
            if generated_count = 0 then ()
            else probe_point "hole" (Attempt.path ()) (each_counts (Attempt.path ()))
                   (SOME (HolbuildProbePoints.hole_span (Declaration.tactic_text ()) start_pos end_pos program))
                   "" (SOME (probe_state_here (Attempt.path ()) program generated_count)) generated_count focused
          end
        else ()
    | _ => ()

fun probe_nested_hole (span, goal) =
  outside_execution (fn () =>
    let
      val path = Attempt.path ()
      val saved =
        if replay_wants "hole" path (SOME span) then
          SOME {path = path, goals = [goal], focus = 1, application = "cheat"}
        else NONE
    in probe_point "hole" path (each_counts path) (SOME span) "nested" saved 1 [goal] end) ()

fun replay_step selected path proof_step =
  let
    val by_span = HolbuildProbePoints.replaying_span ()
    val span =
      case (by_span, proof_step) of
          (true, HolbuildProofIr.StepEach _) => NONE
        | (true, HolbuildProofIr.StepCases _) => NONE
        | (true, HolbuildProofIr.StepRepeat _) => NONE
        | (true, HolbuildProofIr.StepList {replay_span, ...}) => replay_span
        | _ => SOME (HolbuildProofIr.step_start proof_step, HolbuildProofIr.step_end proof_step)
  in
    case span of
        NONE => ()
      | SOME span =>
          if not (replay_wants "step" path (SOME span)) then ()
          else
            let
              val {goals, generated_count, ...} = active_focus_snapshot "replay"
              val accepts_empty =
                case proof_step of HolbuildProofIr.StepList _ => true | _ => false
            in
              if by_span andalso generated_count = 0 andalso not accepts_empty then ()
              else
                let
                  val focused = take_goals generated_count goals
                  val state = {path = path, goals = if selected orelse by_span then focused else goals,
                               focus = generated_count, application = step_source span}
                in
                  probe_point "step" path (each_counts path) (SOME span) "" (SOME state) generated_count focused
                end
            end
  end

(* At the resumed step the checked index carries the resumed state on. A new
   state is still worth saving there when it spares later runs the compilation
   of more steps than the one being edited. A run that keeps no contexts
   reports a state of its own. *)
fun checked_prefix_save () =
  case Declaration.current () of
      SOME {kind, failed_prefix_path = path, failed_prefix_ok = prefix_ok, attrs, depth, start, ...} =>
        if failed_prefix_save_eligible kind path attrs andalso isSome (Declaration.plan ()) andalso
           (not (Resumed.active () andalso Settings.context_checkpoints ()) orelse
            past_resumed () orelse Phases.compiled_steps () > 1) then
          SOME (fn () =>
            let
              val metadata = #1 (failed_prefix_texts ())
              fun save (file, ok) =
                (failed_point_metadata := SOME metadata;
                 HolbuildProbePoints.saved_ref := NONE;
                 HolbuildCheckpointSaveRuntime.save_checkpoint
                   {label = "failed_prefix", default_share = false, path = file, ok_text = ok,
                    depth = if Resumed.active () then depth - 1 else depth})
            in HolbuildProbePoints.record_continuation start prefix_ok metadata save end)
        else NONE
    | NONE => NONE

fun reportable_proof_failure e =
  not (QUse.hadError ()) andalso
  (case e of Fail message => message <> "Static Errors" andalso
        not (String.isSubstring "fragment did not compile:" message orelse
             String.isPrefix "proof-ir dynamic replay mismatch:" message orelse
             String.isPrefix "failed-prefix proof path is not present" message)
     | _ => true)

fun scan_candidate e =
  isSome (!scan_config) andalso
  (case Declaration.current () of SOME {kind, ...} => kind <> "termination" | NONE => false) andalso
  (case e of Feedback.HOL_ERR _ => true | Fail _ => true | _ => false) andalso
  reportable_proof_failure e

fun scan_terminal_reason e =
  case e of
      TacticTimeout _ => "tactic_timeout"
    | TacticInterrupted _ => "interrupted"
    | Interrupt => "interrupted"
    | _ =>
        if QUse.hadError () then "ml_error"
        else case Declaration.current () of
                 SOME {kind = "termination", ...} => "termination_failure"
               | _ => "ml_error"

fun failure_row name start e ({at, tactic, span, goals} : scan_failure) =
  let
    val prior = rev (!scan_assumptions)
    val original = getOpt (!scan_started, at)
    val error =
      case e of TacticTimeout detail => detail | TacticInterrupted detail => detail
              | Interrupt => "interrupted"
              | _ => (Feedback.exn_to_string e handle Match => General.exnName e)
    fun field limit text =
      let val suffix = " ... (truncated)"
      in String.toString (if size text <= limit then text
                          else HolbuildDiagnosticLimits.utf8_prefix text (limit - size suffix) ^ suffix)
      end
    val diagnostic_field = field 32768
    val (left, right) = getOpt (span, (0, 0))
    val row = String.concatWith "\t"
      (map diagnostic_field [name, Int.toString start, Int.toString left, Int.toString right, tactic, error] @
       [String.toString (#text goals)] @ map diagnostic_field
         ([LargeInt.toString (Time.toMicroseconds at),
           LargeInt.toString (Time.toMicroseconds (Time.- (at, original)))] @ prior))
    fun exception_line (Feedback.HOL_ERR err) =
          (case rev (Feedback.origins_of err) of
               {origin_structure, origin_function, ...} :: _ =>
                 "\n" ^ String.concatWith "\t"
                   (map (field (256 * 1024)) [origin_structure, origin_function, Feedback.message_of err])
             | [] => "")
      | exception_line _ = ""
  in
    row ^ exception_line e
  end

fun capture_failure_diagnostic at pending diagnostic =
  let
    val retained = ref NONE
    fun capture {tactic, span} =
      let
        fun report goals = {at = at, tactic = tactic, span = span, goals = goals}
        val omitted = report
          {text = "holbuild failed tactic top input goal omitted: goal rendering did not finish\n",
           interrupted = false}
      in
        pending omitted;
        scan_report := SOME omitted;
        fn goals => fn terms =>
          (scan_report := SOME (report goals);
           if HolbuildMismatchReport.enabled () then retained := SOME {terms = terms, text = #text goals} else ())
      end
  in
    scan_report := NONE;
    scan_reporting := SOME capture;
    ((diagnostic () before scan_reporting := NONE) handle ex => (scan_reporting := NONE; raise ex));
    !retained
  end

fun ordinary_failure_diagnostic e diagnostic =
  case (Declaration.current (), Settings.timeout_marker ()) of
      (SOME {name, start, ...}, SOME timeout_marker) =>
        let val path = timeout_marker ^ ".proof-failure"
        in
          if reportable_proof_failure e andalso not (failure_marker_exists path) then
            let
              val at = Time.now ()
              val retained = capture_failure_diagnostic at (fn _ => ()) diagnostic
              val fallback = {at = at, tactic = "", span = NONE, goals = {text = "", interrupted = false}}
              val row = failure_row name start e (getOpt (!scan_report, fallback))
            in
              scan_report := NONE;
              (HolbuildCheckpointSaveRuntime.write_text_atomically path row
                handle OS.SysErr _ => () | IO.Io _ => ());
              retained
            end
          else (diagnostic (); NONE)
        end
    | _ => (diagnostic (); NONE)

fun print_first_scan_failure kind name e =
  let
    val raised =
      case e of
          Feedback.HOL_ERR err =>
            if kind = "theorem" andalso not (Resumed.active ()) then
              Feedback.wrap_exn "boolLib" "store_thm_at"
                (Feedback.HOL_ERR (Feedback.set_message
                  ("Failed to prove theorem " ^ Lib.quote name ^ ":\n" ^ Feedback.message_of err) err))
            else e
        | _ => e
  in
    (case raised of
         Feedback.HOL_ERR _ => HolbuildBoundedOutput.text (TextIO.stdErr, Feedback.exn_to_string raised ^ "\n")
       | _ => print_failure_exception raised);
    TextIO.flushOut TextIO.stdErr
  end

fun scan_diagnostic e diagnostic =
  case (Declaration.current (), !scan_config) of
      (SOME {kind, name, start, ...}, SOME {dir, ...}) =>
        let
          val at = case !scan_failure_at of SOME at => at | NONE => Time.now ()
          val _ =
            if reportable_proof_failure e andalso scan_terminal_reason e <> "interrupted"
            then forget_scan_proof () else ()
          val _ = check_scan_limit at
          val terminal = scanning () andalso not (scan_candidate e)
          val _ = if terminal then scan_write "stop" (scan_terminal_reason e) else ()
          fun write suffix report = scan_write (Int.toString (length (!scan_assumptions)) ^ suffix)
            (failure_row name start e report)
          val event = OS.Path.concat (dir, Int.toString (length (!scan_assumptions)))
          fun await () =
            if failure_marker_exists event then (OS.Process.sleep (Time.fromMilliseconds 1); await ())
            else ()
        in
          (if scanning () then () else
             ((TextIO.flushOut TextIO.stdOut; TextIO.flushOut TextIO.stdErr;
               scan_write "diagnostic-start" (Position.toString (Posix.IO.lseek (Posix.FileSys.stderr, 0, Posix.IO.SEEK_CUR))))
              handle OS.SysErr _ => ()));
          let val retained = capture_failure_diagnostic at (fn omitted => if scanning () then write ".pending" omitted else ()) diagnostic
          in
            Option.app (fn report =>
              let
                val interrupted = scanning () andalso not terminal andalso #interrupted (#goals report)
              in
                if not (scanning ()) andalso scan_candidate e then print_first_scan_failure kind name e else ();
                if interrupted then scan_write "stop" "interrupted" else ();
                write "" report;
                await ();
                finish_scan_point true;
                MismatchHints.retain (length (!scan_assumptions)) retained;
                if terminal orelse interrupted then OS.Process.exit OS.Process.failure else ()
              end) (!scan_report)
          end
        end
    | _ => diagnostic ()

fun save_with_failure_diagnostic e probe diagnostic =
  if scanning () then
    (probe (); scan_diagnostic e diagnostic)
  else
    let
      val follows = scan_candidate e
      val streams =
        case (!scan_config, Declaration.current ()) of
            (SOME _, SOME {kind, ...}) =>
              reportable_proof_failure e orelse kind = "termination" orelse
              (case e of TacticTimeout _ => true | TacticInterrupted _ => true | Interrupt => true | _ => false)
          | _ => false
      val _ = if streams then note_first_scan_failure () else ()
      val _ = probe ()
      fun report () =
        ((if streams then (scan_diagnostic e diagnostic; NONE) else ordinary_failure_diagnostic e diagnostic)
         before finish_scan_point true)
        handle e => (finish_scan_point false; raise e)
      fun report_before_prefix () =
        case Declaration.current () of
            SOME {kind, failed_prefix_path = path, attrs, ...} =>
              if failed_prefix_save_eligible kind path attrs then
                let
                  val (_, {finish, ...}) = fork_failure_save false NONE false (fn () => save_failed_prefix_checkpoint e)
                  val _ = ignore (report ()) handle e => (finish false; raise e)
                in timed_hol_phase "holsave" (fn () => finish true) end
              else ignore (report ())
          | NONE => ignore (report ())
      fun save_prefix () = timed_hol_phase "holsave" (fn () =>
        (* A standalone prefix save shortens the loaded heap hierarchy. *)
        if follows andalso isSome (HolbuildProbePoints.standalone_failed_prefix_depth ()) then
          HolbuildProbePoints.in_forked_process (fn () => save_failed_prefix_checkpoint e)
        else save_failed_prefix_checkpoint e)
    in
      if isSome (OS.Process.getEnv "HOLBUILD_EDIT_FAILURE") then
        (if HolbuildProbePoints.recording () andalso not (HolbuildProbePoints.enabled ())
         then save_edit_failure e {save = checked_prefix_save (), report_location = NONE} else ();
         case report () of
             NONE => ()
           | SOME failure =>
               if isSome (!pending_edit_failure) then edit_hints := SOME failure
               else MismatchHints.ordinary (SOME failure))
      else
        case early_failure_path e of
            NONE => if streams then report_before_prefix () else (save_prefix (); MismatchHints.ordinary (report ()))
          | SOME path => let val failure = report ()
            in signal_failure_ready path e; save_prefix (); MismatchHints.ordinary failure end
    end

fun emit_step_failure_diagnostic label goals here outer e =
  save_with_failure_diagnostic e (fn () => Option.app (probe_failed_step e "" outer) here)
    (fn () => print_step_failure_goal_state label goals)

(* A timeout inside a TRY, ORELSE or repeat body is reported at once, since no
   combinator recovers from it.  It saves no failed-prefix checkpoint inside
   the body: resuming there would commit to that body without rerunning the
   combinator that chose it.  raise_body_timeout saves one where the outermost
   combinator started the body instead. *)
fun report_step_failure_with_goals label goals e =
  let val here = if reports_step_failure () then SOME (failed_step_now goals) else NONE
      val _ = step_failure_reported_ref := true
      val _ = case e of Interrupt => () | _ => Option.app (replay_failure "") here
      fun terminal_body_failure () =
        (if scanning () then Option.app (probe_failed_step e "" NONE) here else ();
         scan_diagnostic e (fn () => print_step_failure_goal_state label goals);
         failed_leaf_ref := here;
         raise e)
  in
    case (e, !suppress_expected_failure_diagnostics_ref) of
        (TacticTimeout _, true) => terminal_body_failure ()
      | (TacticInterrupted _, true) => terminal_body_failure ()
      | (_, true) =>
          (suppressed_failure_diagnostic_ref := SOME (fn outer => emit_step_failure_diagnostic label goals here outer e);
           raise e)
      | (_, false) =>
          (emit_step_failure_diagnostic label goals here NONE e;
           raise e)
  end

(* A proof that fails outside a step (goals left at its end, say) saves a
   failed-prefix checkpoint too, so an edit that only appends steps resumes
   after the last one that ran. *)
fun report_finish_failure name plan e =
  let
    fun diagnostic () =
      (ignore (print_finish_goal_state name)
       handle print_e =>
         HolbuildBoundedOutput.text (TextIO.stdErr,
           String.concat ["holbuild failed to print goal state: ", General.exnMessage print_e, "\n"]))
    val last = length plan - 1
    fun probe () =
      if failure_points_enabled () andalso last >= 0 andalso not (Failure.emitted ())
      then probe_failed_step e "after-failure" NONE
             (failed_step_at [HolbuildProofIr.PathStep last] [] (0, size (Declaration.tactic_text ()))
               (history_top_goals () handle _ => []) ("finish " ^ name) NONE)
      else ()
  in
    save_with_failure_diagnostic e probe diagnostic;
    raise e
  end

fun report_step_failure label e =
  report_step_failure_with_goals label (history_top_goals() handle _ => []) e

fun top_input_goals () = take_goals 1 (history_top_goals())

fun compile_tactic label program =
  case Option.mapPartial (fn {tactics, ...} => List.find (fn (text, _) => text = program) tactics) (Prover.factories ()) of
      SOME (_, make) => make
    | NONE =>
        if (Phases.count_compiled_step ();
            quse_string ("HolbuildProofRuntime.compiled_tactic_ref := (fn () => (" ^ program ^ "));")) then
          !compiled_tactic_ref
        else raise Fail ("tactic fragment did not compile: " ^ label)

fun compile_list_tactic label program =
  case Option.mapPartial (fn {list_tactics, ...} => List.find (fn (text, _) => text = program) list_tactics) (Prover.factories ()) of
      SOME (_, make) => make
    | NONE =>
        if (Phases.count_compiled_step ();
            quse_string ("HolbuildProofRuntime.compiled_list_tactic_ref := (fn () => (" ^ program ^ "));")) then
          !compiled_list_tactic_ref
        else raise Fail ("list tactic fragment did not compile: " ^ label)

(* Plain HOL evaluates a proof's whole tactic expression before it applies
   any of it, so a leaf whose construction raises fails the proof wherever
   it sits: after the goal closes, in an ORELSE alternative never tried, or
   inside a TRY.  So the runner constructs every leaf of the plan, and every
   matching selector's RENAME_TAC, once before the first step
   (construct_plan_leaves) and applies those values, keyed by the leaf's
   source span and program.  A leaf can carry state (`REWRITE_RULE [Once th]`
   spends its bound when applied), so a failed-prefix resume must see each
   leaf as a fresh run would at its resume point (leaf_rewind_count). *)
datatype built_leaf = BuiltTactic of Tactical.tactic | BuiltListTactic of Tactical.list_tactic

(* Compiled leaf programs of the current theorem, keyed by kind and program
   but not span: an edit that shifts the spans of unchanged leaves rebuilds
   them from these without compiling them again.  Every leaf of one proof
   compiles in the same environment, so a program compiles to the same
   factory wherever it sits. *)
datatype compiled_leaf = CompiledTactic of unit -> Tactical.tactic
                       | CompiledListTactic of unit -> Tactical.list_tactic

structure Leaves : sig
  val reset : unit -> unit
  val restart : bool -> unit
  val record_leaf_boundary : int -> unit
  val leaf_key : int -> int -> string -> string
  val built_leaf : int -> int -> string -> built_leaf
  val leaf_rewind_count : int -> int
  val drop_leaves_from : int -> unit
  val contains : string -> bool
  val compile : string -> (unit -> compiled_leaf) -> compiled_leaf
  val build : string -> (unit -> built_leaf) -> unit
  val keep : (string, unit) Binarymap.dict -> (string, unit) Binarymap.dict -> unit
end =
struct
  fun no_built_leaves () = Binarymap.mkDict String.compare : (string, built_leaf) Binarymap.dict

  val built_leaves_ref = ref (no_built_leaves ())

  fun no_compiled_leaves () = Binarymap.mkDict String.compare : (string, compiled_leaf) Binarymap.dict

  val compiled_leaves_ref = ref (no_compiled_leaves ())

  (* Leaf applications are numbered in order; a TRY, ORELSE or REPEAT that
     rolls the proof back doesn't reuse the numbers, since it doesn't undo what
     the applications did to their leaves.  leaf_uses_ref holds, for each
     applied leaf, the numbers of its first and its last application;
     leaf_boundaries_ref, for each successful-leaf count, how many applications
     came before the success that reached it (the latest one: earlier ones were
     rolled back). *)
  fun no_leaf_uses () = Binarymap.mkDict String.compare : (string, int * int) Binarymap.dict
  fun no_leaf_boundaries () = Binarymap.mkDict Int.compare : (int, int) Binarymap.dict

  val leaf_applications_ref = ref 0
  val leaf_uses_ref = ref (no_leaf_uses ())
  val leaf_boundaries_ref = ref (no_leaf_boundaries ())

  fun reset () =
    (built_leaves_ref := no_built_leaves ();
     compiled_leaves_ref := no_compiled_leaves ();
     leaf_applications_ref := 0;
     leaf_uses_ref := no_leaf_uses ();
     leaf_boundaries_ref := no_leaf_boundaries ())

  fun record_leaf_boundary count =
    leaf_boundaries_ref := Binarymap.insert (!leaf_boundaries_ref, count, !leaf_applications_ref)

  fun leaf_key start_pos end_pos program =
    String.concat [if HolbuildProbePoints.enabled () then "m:" else "u:",
                   Int.toString start_pos, ":", Int.toString end_pos, ":", program]

  fun built_leaf start_pos end_pos program =
    let
      val key = leaf_key start_pos end_pos program
      val n = !leaf_applications_ref
    in
      case Binarymap.peek (!built_leaves_ref, key) of
          SOME leaf =>
            (leaf_applications_ref := n + 1;
             leaf_uses_ref :=
               Binarymap.insert (!leaf_uses_ref, key,
                                 case Binarymap.peek (!leaf_uses_ref, key) of
                                     SOME (first, _) => (first, n)
                                   | NONE => (n, n));
             leaf)
        | NONE => raise Fail ("internal error: proof-ir leaf was not constructed: " ^ program)
    end

  fun leaf_boundary 0 = 0
    | leaf_boundary count =
        case Binarymap.peek (!leaf_boundaries_ref, count) of
            SOME applications => applications
          | NONE => raise Fail ("internal error: no leaf boundary for successful leaf " ^ Int.toString count)

  (* A failed-prefix resume restores the heap the failed run saved, after the
     failed step ran, so a leaf there has the state of every application up to
     the failure.  The resume point, after the count-th successful leaf, can
     only keep leaves applied wholly before it.  This is the latest count no
     leaf was applied on both sides of; the failed step and steps an edit
     rewound count as after. *)
  fun leaf_rewind_count count =
    let val boundary = leaf_boundary count
    in
      case List.find (fn (_, (first, last)) => first < boundary andalso last >= boundary)
                     (Binarymap.listItems (!leaf_uses_ref)) of
          NONE => count
        | SOME (_, (first, _)) =>
            let fun back k = if leaf_boundary k <= first then k else back (k - 1)
            in leaf_rewind_count (back (count - 1)) end
    end

  (* Leaves first applied at or after the resume point are constructed again. *)
  fun drop_leaves_from count =
    let val boundary = leaf_boundary count
    in
      List.app (fn (key, (first, _)) =>
                  if first < boundary then ()
                  else (built_leaves_ref := #1 (Binarymap.remove (!built_leaves_ref, key));
                        leaf_uses_ref := #1 (Binarymap.remove (!leaf_uses_ref, key))))
               (Binarymap.listItems (!leaf_uses_ref))
    end

  fun restart keep_programs =
    let val compiled = !compiled_leaves_ref
    in reset (); if keep_programs then compiled_leaves_ref := compiled else () end

  fun contains key = isSome (Binarymap.peek (!built_leaves_ref, key))

  fun compile key compile =
    case Binarymap.peek (!compiled_leaves_ref, key) of
        SOME compiled => compiled
      | NONE =>
          let val compiled = compile ()
          in compiled_leaves_ref := Binarymap.insert (!compiled_leaves_ref, key, compiled);
             compiled
          end

  fun build key construct =
    built_leaves_ref := Binarymap.insert (!built_leaves_ref, key, construct ())

  fun keep leaf_keys compile_keys =
    let
      fun keep_only keys dict =
        Binarymap.foldl (fn (key, _, kept) =>
                           if isSome (Binarymap.peek (keys, key)) then kept
                           else #1 (Binarymap.remove (kept, key)))
                        dict dict
    in
      built_leaves_ref := keep_only leaf_keys (!built_leaves_ref);
      leaf_uses_ref := keep_only leaf_keys (!leaf_uses_ref);
      compiled_leaves_ref := keep_only compile_keys (!compiled_leaves_ref)
    end
end

fun apply_focus_list_tactic kind relative label program make_list_tactic =
  let
    val {goals, total_count, generated_count, ...} = active_focus_snapshot label
    val input_goals = take_goals generated_count goals
    fun expand history =
      let
        val list_tactic = make_list_tactic ()
        val scoped_list_tactic =
          case #focus (Attempt.current ()) of
              [] => list_tactic
            | _ => Tactical.SPLIT_LT generated_count (list_tactic, Tactical.ALL_LT)
      in
        HolbuildTacticCompat.expand_listf (Prover.context ()) scoped_list_tactic history
      end
  in
    (if generated_count = 0 then
       (* Plain HOL applies a list tactic to an empty goal list too: ALLGOALS
          does nothing there, NTH_GOAL raises. *)
       (with_step_timeout kind relative label program (fn () =>
          case HolbuildTacticCompat.run_list_tactic (Prover.context ()) (make_list_tactic ()) [] of
              ([], validation) => ignore (validation [])
            | _ => raise Fail ("list tactic produced goals from no goals: " ^ label)) ();
        if total_count = 0 then ()
        else append_history (HolbuildTacticCompat.expand_listf (Prover.context ()) Tactical.ALL_LT))
     else
       append_history_with_timeout kind relative label program expand)
    handle e => report_step_failure_with_goals label input_goals e
  end

fun apply_tactic_step label program tactic =
  apply_focus_list_tactic TacticExecution NONE label program (fn () => Tactical.ALLGOALS tactic)

fun no_open_goals () =
  ((history_top_goals (); false)
   handle _ => true)

fun allgoals_suffix_label label = String.isPrefix ">> " label

fun apply_list_tactic_step label program list_tactic =
  if allgoals_suffix_label label andalso no_open_goals () then ()
  else apply_focus_list_tactic TacticExecution NONE label program (fn () => list_tactic)

fun split_by_lengths lengths xs =
  let
    fun loop [] rest = ([], rest)
      | loop (n :: ns) rest =
          let
            val (group, tail) = Lib.split_after n rest
            val (groups, final_tail) = loop ns tail
          in
            (group :: groups, final_tail)
          end
  in
    loop lengths xs
  end

fun current_goal_total () = length (history_top_goals()) handle _ => 0

(* The selector's tactic, built by construct_plan_leaves; NONE for SelectFirst. *)
fun built_selector start_pos end_pos selector =
  case HolbuildProofIr.selector_program selector of
      NONE => NONE
    | SOME program =>
        (case Leaves.built_leaf start_pos end_pos program of
             BuiltTactic tac => SOME (program, tac)
           | BuiltListTactic _ => raise Fail ("internal error: selector built as a list tactic: " ^ program))

fun matching_selector_count relative label selector goals =
  let fun no_match () = raise Fail ("select with no matching focused goals: " ^ label)
  in
  case selector of
      NONE => if null goals then no_match () else 1
    | SOME (matching, (program, tac)) =>
        with_step_timeout FailureOnly relative label program (fn () =>
        let
          val probe = HolbuildTacticCompat.run_tactic (Prover.context ()) tac
          fun matches g = Option.isSome (Lib.total probe g)
        in
          case matching of
              HolbuildProofIr.SelectMatchingFirst _ =>
                if List.exists matches goals then 1 else no_match ()
            | _ => length (List.filter matches goals)
        end) ()
  end


fun push_select_focus label start_pos end_pos selector =
  let
    val {goals, generated_count, tail_count, ...} = active_focus_snapshot label
    val focused_goals = take_goals generated_count goals
    val built = Option.map (fn tac => (selector, tac)) (built_selector start_pos end_pos selector)
    val relative = selector_execution_span start_pos selector
    val selected_count = matching_selector_count relative label built focused_goals
    val _ =
      case (built, HolbuildProofIr.selector_list_tactic selector) of
          (SOME (HolbuildProofIr.SelectMatchingFirst _, (_, tac)), SOME program) =>
            apply_focus_list_tactic TacticExecution relative label program (fn () => Tactical.FIRST_LT tac)
        | (SOME (_, (_, tac)), SOME program) =>
            apply_focus_list_tactic TacticExecution relative label program (fn () => Tactical.SELECT_LT tac)
        | _ => ()
  in Attempt.push_focus (tail_count + generated_count - selected_count); selected_count end

fun push_first_focus label = push_select_focus label 0 0 HolbuildProofIr.SelectFirst

fun focused_goal_count label = #generated_count (active_focus_snapshot label)

fun close_focus label HolbuildProofIr.SelectKeep = Attempt.pop_focus label
  | close_focus label HolbuildProofIr.SelectSolve =
      let val remaining = focused_goal_count label
      in
        if remaining = 0 then Attempt.pop_focus label
        else raise Fail ("selected goals were not solved: " ^ label)
      end

fun reorder_focused_front_after label front_count middle_count =
  if front_count = 0 orelse middle_count = 0 then ()
  else
    let
      fun reorder goals =
        let
          val (front, rest) = Lib.split_after front_count goals
          val (middle, tail) = Lib.split_after middle_count rest
          fun validate thms =
            let
              val (middle_thms, rest_thms) = Lib.split_after middle_count thms
              val (front_thms, tail_thms) = Lib.split_after front_count rest_thms
            in front_thms @ middle_thms @ tail_thms end
        in (middle @ front @ tail, validate) end
    in apply_focus_list_tactic InternalFocus NONE label "" (fn () => HolbuildTacticCompat.lift_list_tactic reorder) end

fun restore_focused_group_order label lengths =
  case List.filter (fn n => n <> 0) lengths of
      [] => ()
    | [_] => ()
    | nonzero_lengths =>
        let
          val reversed_lengths = rev nonzero_lengths
          fun reorder goals =
            let
              val (reversed_groups, tail) = split_by_lengths reversed_lengths goals
              val groups = rev reversed_groups
              fun validate thms =
                let
                  val (normal_groups, tail_thms) = split_by_lengths nonzero_lengths thms
                in List.concat (rev normal_groups) @ tail_thms end
            in (List.concat groups @ tail, validate) end
        in apply_focus_list_tactic InternalFocus NONE label "" (fn () => HolbuildTacticCompat.lift_list_tactic reorder) end

fun step proof_step =
  case proof_step of
      HolbuildProofIr.StepTactic {start_pos, end_pos, label, program} =>
        (case Leaves.built_leaf start_pos end_pos program of
             BuiltTactic tactic => apply_tactic_step label program tactic
           | BuiltListTactic _ => raise Fail ("internal error: tactic step built as a list tactic: " ^ label))
    | HolbuildProofIr.StepList {start_pos, end_pos, label, program, ...} =>
        (case Leaves.built_leaf start_pos end_pos program of
             BuiltListTactic list_tactic => apply_list_tactic_step label program list_tactic
           | BuiltTactic _ => raise Fail ("internal error: list step built as a tactic: " ^ label))
    | HolbuildProofIr.StepEach _ => raise Fail "internal error: StepEach is handled by structural runner"
    | HolbuildProofIr.StepSelect _ => raise Fail "internal error: StepSelect is handled by structural runner"
    | HolbuildProofIr.StepCases _ => raise Fail "internal error: StepCases is handled by structural runner"
    | HolbuildProofIr.StepChoice _ => raise Fail "internal error: StepChoice is handled by structural runner"
    | HolbuildProofIr.StepRepeat _ => raise Fail "internal error: StepRepeat is handled by structural runner"
    | HolbuildProofIr.StepTry _ => raise Fail "internal error: StepTry is handled by structural runner"

fun trace_enabled () =
  Trace.active () orelse Option.getOpt(env_bool "HOLBUILD_PROOF_STEPS_TRACE", false)

fun plan_enabled () =
  Trace.plan_active () orelse trace_enabled ()

fun current_goal_count () = length (history_top_goals()) handle _ => ~1

fun trace_line parts =
  if trace_enabled () then HolbuildBoundedOutput.text (TextIO.stdErr, String.concat parts) else ()

fun trace_plan theorem_name plan =
  if plan_enabled () then
    (HolbuildBoundedOutput.text (TextIO.stdErr,
       String.concat ["holbuild proof-ir plan theorem=", theorem_name,
                      " steps=", Int.toString (length plan), "\n"]);
     List.app
       (fn (index, proof_step) =>
          HolbuildBoundedOutput.text (TextIO.stdErr,
            String.concat ["holbuild proof-ir plan step=", Int.toString index,
                           " theorem=", theorem_name,
                           " kind=", HolbuildProofIr.step_kind proof_step,
                           " end=", Int.toString (HolbuildProofIr.step_end proof_step),
                           " label=", display_label (HolbuildProofIr.step_label proof_step), "\n"]))
       (ListPair.zip (List.tabulate(length plan, fn i => i), plan)))
  else ()

fun stop_after_plan_if_requested () =
  if Trace.plan_active () andalso not (Trace.active ()) then
    case Settings.plan_only_marker () of
        NONE => ()
      | SOME path => (write_text_file path "holbuild-proof-ir-plan-ok\n";
                      OS.Process.exit OS.Process.success)
  else ()

fun trace_before index proof_step =
  trace_line ["holbuild proof-ir before theorem=", Trace.theorem_name (),
              " step=", Int.toString index,
              " kind=", HolbuildProofIr.step_kind proof_step,
              " goals=", Int.toString (current_goal_count()),
              " label=", display_label (HolbuildProofIr.step_label proof_step), "\n"]

fun trace_after status elapsed index proof_step =
  trace_line ["holbuild proof-ir after theorem=", Trace.theorem_name (),
              " step=", Int.toString index,
              " kind=", HolbuildProofIr.step_kind proof_step,
              " status=", status,
              " elapsed_ms=", fmt_ms elapsed,
              " goals=", Int.toString (current_goal_count()),
              " label=", display_label (HolbuildProofIr.step_label proof_step), "\n"]

fun with_expected_failures_suppressed f =
  let val old = !suppress_expected_failure_diagnostics_ref
      val _ = suppress_expected_failure_diagnostics_ref := true
      val _ = suppressed_failure_diagnostic_ref := NONE
      val result = (f (); NONE) handle e => SOME e
      val _ = suppress_expected_failure_diagnostics_ref := old
      val _ = case result of NONE => suppressed_failure_diagnostic_ref := NONE | SOME _ => ()
  in case result of NONE => () | SOME e => raise e end

fun discard_suppressed_failure_diagnostic () = suppressed_failure_diagnostic_ref := NONE

(* Re-raises a timeout from a TRY, ORELSE or repeat body.  The outermost such
   combinator restores the state from before it ran the body -- its entry for
   TRY and ORELSE, the start of the timed-out iteration for repeat -- and saves
   the failed-prefix checkpoint there, the latest point no combinator choice
   depends on. *)
fun raise_body_timeout saved path proof_step e =
  (if !suppress_expected_failure_diagnostics_ref then ()
   else (let val failed = !failed_leaf_ref
         in
           Attempt.restore saved;
           (case failed of
                SOME step =>
                  probe_failed_step e "" (SOME (outer_state path proof_step)) step
              | NONE =>
                  if reports_step_failure ()
                  then (Option.app (fn emit => emit (SOME (outer_state path proof_step))) (!suppressed_failure_diagnostic_ref);
                        suppressed_failure_diagnostic_ref := NONE)
                  else ());
           failed_leaf_ref := NONE;
           save_with_failure_diagnostic e (fn () => ()) (fn () => ())
         end);
   raise e)

fun raise_choice_failure path proof_step (e, diagnostic) =
  (suppressed_failure_diagnostic_ref := diagnostic;
   if !suppress_expected_failure_diagnostics_ref then ()
   else
     (case diagnostic of SOME emit => emit (if HolbuildProbePoints.enabled () then SOME (outer_state path proof_step) else NONE) | NONE => ());
   raise e)

fun run_maybe_traced_step index display_index proof_step =
  let
    fun run () = step proof_step
    fun traced () =
      if trace_enabled () then
        let
          val _ = trace_before index proof_step
          val t0 = Time.now()
          val result = (step proof_step; NONE) handle e => SOME e
          val elapsed = seconds (t0, Time.now())
        in
          case result of
              NONE => trace_after "ok" elapsed index proof_step
            | SOME e => (trace_after "failed" elapsed index proof_step; raise e)
        end
      else run ()
  in
    Failure.with_position (display_index, HolbuildProofIr.step_kind proof_step, HolbuildProofIr.step_label proof_step)
      (HolbuildProofIr.step_start proof_step, HolbuildProofIr.step_end proof_step) traced
  end

(* Display indices follow run_structural_steps_with_resume's numbering, so a
   leaf whose construction fails is reported at its plan position.
   Compilation is outside the step budget, construction inside it: rule
   arguments can do arbitrary work before returning a tactic.  Leaves already
   in built_leaves_ref are kept, and a leaf missing there is compiled only if
   its program isn't in compiled_leaves_ref.  Entries for leaves no longer in
   the plan are dropped. *)
fun construct_plan_leaves display_index steps =
  let
    val no_keys = Binarymap.mkDict String.compare : (string, unit) Binarymap.dict
    val leaf_keys = ref no_keys
    val compile_keys = ref no_keys
    fun construct (CompiledTactic make) = BuiltTactic (make ())
      | construct (CompiledListTactic make) = BuiltListTactic (make ())
    fun build path d proof_step start_pos end_pos label program kind compile =
      let
        fun reporting reported f =
          f () handle Interrupt => raise Interrupt | e => (probe_construction_failure (reported ()) path proof_step e; raise e)
        val key = Leaves.leaf_key start_pos end_pos program
        val marked =
          if in_local_with_factory program then program
          else HolbuildProbePoints.mark_program (Declaration.tactic_text ()) start_pos end_pos program
        val compile_key = kind ^ ":" ^ marked
        val _ = leaf_keys := Binarymap.insert (!leaf_keys, key, ())
        val _ = compile_keys := Binarymap.insert (!compile_keys, compile_key, ())
      in
        if Leaves.contains key then ()
        else
          let
            val compiled = Leaves.compile compile_key (fn () =>
              (* Marked text the compiler rejects runs as written, without its holes. *)
              reporting (fn () => NONE) (fn () =>
                if marked = program then compile label program
                else compile label marked handle Interrupt => raise Interrupt | _ => compile label program))
            val relative =
              case proof_step of
                  HolbuildProofIr.StepSelect {selector, ...} => selector_execution_span start_pos selector
                | _ => NONE
          in
            Failure.with_position (d, HolbuildProofIr.step_kind proof_step, label) (start_pos, end_pos) (fn () =>
              Leaves.build key (fn () =>
                reporting (fn () => !HolbuildProbePoints.failed_execution)
                  (with_step_timeout FailureOnly relative label program
                    (fn () => Attempt.at_path path (fn () => construct compiled)))))
          end
      end
    fun tactic label program = CompiledTactic (compile_tactic label program)
    fun list_tactic label program = CompiledListTactic (compile_list_tactic label program)
    fun walk_list path i d [] = ()
      | walk_list path i d (proof_step :: rest) =
          (walk (path @ [HolbuildProofIr.PathStep i]) d proof_step;
           walk_list path (i + 1) (d + HolbuildProofIr.display_line_count proof_step) rest)
    and walk_headed_bodies path component d bodies =
      ignore (List.foldl (fn (body, (n, line)) =>
                            (walk_list (path @ [component n]) 0 (line + 1) body;
                             (n + 1, line + 1 + HolbuildProofIr.display_line_count_list body)))
                         (1, d) bodies)
    and walk path d proof_step =
      case proof_step of
          HolbuildProofIr.StepTactic {start_pos, end_pos, label, program} =>
            build path d proof_step start_pos end_pos label program "tactic" tactic
        | HolbuildProofIr.StepList {start_pos, end_pos, label, program, ...} =>
            build path d proof_step start_pos end_pos label program "list_tactic" list_tactic
        | HolbuildProofIr.StepEach {body, ...} =>
            walk_list (path @ [HolbuildProofIr.PathEach 0]) 0 (d + 1) body
        | HolbuildProofIr.StepSelect {start_pos, end_pos, selector, body, ...} =>
            ((case HolbuildProofIr.selector_program selector of
                  NONE => ()
                | SOME program =>
                    build path d proof_step start_pos end_pos (HolbuildProofIr.step_label proof_step) program
                          "tactic" tactic);
             walk_list (path @ [HolbuildProofIr.PathSelect]) 0 (d + 1) body)
        | HolbuildProofIr.StepRepeat {body, ...} =>
            walk_list (path @ [HolbuildProofIr.PathRepeat 0]) 0 (d + 1) body
        | HolbuildProofIr.StepTry {body, ...} =>
            walk_list (path @ [HolbuildProofIr.PathTry]) 0 (d + 1) body
        | HolbuildProofIr.StepCases {cases, ...} =>
            walk_headed_bodies path HolbuildProofIr.PathCase (d + 1) cases
        | HolbuildProofIr.StepChoice {alternatives, ...} =>
            walk_headed_bodies path HolbuildProofIr.PathAlternative (d + 1) alternatives
  in
    walk_list [] 0 display_index steps;
    Leaves.keep (!leaf_keys) (!compile_keys)
  end

fun run_built_steps resume_after_path display_index steps =
  let
    val resume_reached_ref = ref (not (Option.isSome resume_after_path))
    fun target_in_path path =
      case resume_after_path of
          NONE => false
        | SOME target => path_has_prefix path target
    fun before_resume_leaf path =
      case resume_after_path of
          NONE => false
        | SOME target => path = target
    fun resume_child_after path =
      case resume_after_path of
          SOME target => if path_has_prefix path target then SOME (List.drop(target, length path)) else NONE
        | NONE => NONE
    fun replay_active () = not (!resume_reached_ref)
    fun require_replay_event expected =
      case Attempt.replay_events () of
          event :: rest =>
            if event = expected then Attempt.set_replay_events rest
            else raise Fail (String.concat ["proof-ir dynamic replay mismatch: expected ",
                                            dynamic_event_text expected,
                                            ", found ", dynamic_event_text event])
        | [] =>
            raise Fail ("proof-ir dynamic replay mismatch: missing " ^ dynamic_event_text expected)
    fun event_path event =
      case event of
          HolbuildProofIr.ChoiceEvent (p, _) => p
        | HolbuildProofIr.TryEvent (p, _) => p
        | HolbuildProofIr.RepeatIterEvent (p, _) => p
        | HolbuildProofIr.RepeatStopEvent (p, _) => p
    fun replay_event_is_resume_ancestor event =
      case resume_after_path of
          SOME target => path_has_prefix (event_path event) target
        | NONE => false
    fun record_or_replay_event event =
      case Attempt.replay_events () of
          expected :: _ =>
            if expected = event then require_replay_event event
            else if replay_active() then require_replay_event event
            else (Attempt.set_replay_events []; Attempt.emit_event event)
        | [] => if replay_active() then require_replay_event event else Attempt.emit_event event
    fun finish_resume_boundary () =
      (resume_reached_ref := true;
       Attempt.set_replay_events (List.filter replay_event_is_resume_ancestor (Attempt.replay_events ())))
    fun record_successful_leaf path proof_step =
      let
        val count = #count (Attempt.completed ()) + 1
        val prefix_end = HolbuildProofIr.step_end proof_step
        val _ = Phases.add_hol_phase "holreplayedn" 1
        val _ = Leaves.record_leaf_boundary count
        val snapshot =
          if Settings.checkpoint_enabled () then
            let
              val {focus, frames} = Attempt.current ()
              val events = Attempt.events ()
              val history_count = Attempt.history_count ()
              (* Share the event list tail and hash the prefix only if saved. *)
              fun snapshot () =
                {count = count, prefix_end = prefix_end, path = path, focus = focus,
                 frames = frames, events = events, history_count = history_count,
                 sig_text = (HolbuildProofIr.step_kind proof_step, HolbuildProofIr.step_program proof_step),
                 prefix_signature =
                   Option.map HolbuildSha256.string_hex
                     (HolbuildProofIr.canonical_dependency_prefix steps path)}
            in SOME snapshot end
          else NONE
      in
        Attempt.record_leaf prefix_end path snapshot;
        Option.app (fn {observe, ...} => observe ()) (Declaration.completion ())
      end
    fun run_list _ _ _ [] = ()
      | run_list d path i (proof_step :: rest) =
          let val next = run_one d (path @ [HolbuildProofIr.PathStep i]) proof_step
          in run_list next path (i + 1) rest end
    and skip_or_enter_structural d path proof_step enter =
      if !resume_reached_ref then enter ()
      else if target_in_path path then enter ()
      else d + HolbuildProofIr.display_line_count proof_step
    and run_leaf d path proof_step =
      if not (!resume_reached_ref) then
        if before_resume_leaf path then (finish_resume_boundary(); d + HolbuildProofIr.display_line_count proof_step)
        else d + HolbuildProofIr.display_line_count proof_step
      else
        let val n = #count (Attempt.completed ())
            val old_path = Attempt.path ()
            val _ = Attempt.set_path path
            val _ = probe_hole_step proof_step
            val result = (run_maybe_traced_step n d proof_step; NONE) handle e => SOME e
            val _ = Attempt.set_path old_path
        in
          case result of
              SOME e => raise e
            | NONE =>
                (record_successful_leaf path proof_step;
                 d + HolbuildProofIr.display_line_count proof_step)
        end
    and run_select d path proof_step selector mode body =
      skip_or_enter_structural d path proof_step (fn () =>
        let
          val label = HolbuildProofIr.step_label proof_step
          val close_display = d + HolbuildProofIr.display_line_count proof_step - 1
          val entering_from_resume = not (!resume_reached_ref)
          val selected_count = if entering_from_resume then 1
            else
              let
                val old_path = Attempt.path ()
                val _ = Attempt.set_path path
                val _ = step_failure_reported_ref := false
                val _ = if HolbuildProbePoints.measuring_executions () then HolbuildProbePoints.failed_execution := NONE else ()
                val count =
                  push_select_focus label (HolbuildProofIr.step_start proof_step)
                    (HolbuildProofIr.step_end proof_step) selector
                  handle e => ((if !step_failure_reported_ref then ()
                                else probe_structural_failure (!HolbuildProbePoints.failed_execution) "" path proof_step e);
                               Attempt.set_path old_path; raise e)
              in Attempt.set_path old_path; count end
          val _ =
            if HolbuildProbePoints.replaying () andalso not entering_from_resume andalso selected_count > 0
            then replay_step true path proof_step else ()
          val result = ((if selected_count = 0 then () else run_list (d + 1) (path @ [HolbuildProofIr.PathSelect]) 0 body); NONE) handle e => SOME e
        in
          case result of
              SOME e => ((Attempt.pop_focus label handle _ => ()); raise e)
            | NONE =>
                (Failure.with_position (close_display, "end", (case mode of HolbuildProofIr.SelectSolve => ">- solved" | _ => "end"))
                   (case mode of
                        HolbuildProofIr.SelectSolve => (HolbuildProofIr.step_start proof_step, HolbuildProofIr.step_end proof_step)
                      | _ => (HolbuildProofIr.step_end proof_step, HolbuildProofIr.step_end proof_step))
                   (fn () => (close_focus label mode handle e => (probe_structural_failure NONE "after-failure" path proof_step e; raise e)));
                 d + HolbuildProofIr.display_line_count proof_step)
        end)
    and run_each d path proof_step body =
      skip_or_enter_structural d path proof_step (fn () =>
      let
        fun resume_each_frame () =
          List.find (fn frame => case frame of EachFrame (p, _, _, _) => p = path | _ => false) (Attempt.replay_frames ())
        val count = focused_goal_count "each"
        val resume_frame = if !resume_reached_ref then NONE else resume_each_frame()
        fun run_one_each iter remaining prior =
          let
            val frame = EachFrame (path, iter, remaining, prior)
            (* A resumed checkpoint already holds this frame and its focus. *)
            val entering_from_resume = not (!resume_reached_ref) andalso resume_frame = SOME frame
            val _ = if entering_from_resume then () else Attempt.push_frame frame
            val _ = if entering_from_resume then () else ignore (push_first_focus "each")
            val result = (run_list (d + 1) (path @ [HolbuildProofIr.PathEach iter]) 0 body; NONE) handle e => SOME e
          in
            case result of
                SOME e => (Attempt.pop_frame frame "each";
                           (Attempt.pop_focus "each" handle _ => ());
                           raise e)
              | NONE =>
                  let val generated = focused_goal_count "each"
                  in Attempt.pop_frame frame "each";
                     close_focus "each" HolbuildProofIr.SelectKeep;
                     reorder_focused_front_after "each" generated (remaining - 1);
                     generated
                  end
          end
        fun loop _ 0 acc = rev acc
          | loop iter remaining acc = loop (iter + 1) (remaining - 1) (run_one_each iter remaining (rev acc) :: acc)
      in (case resume_frame of
              SOME (EachFrame (_, iter, remaining, prior)) => restore_focused_group_order "each" (loop iter remaining (rev prior))
            | _ => restore_focused_group_order "each" (loop 0 count []));
         d + HolbuildProofIr.display_line_count proof_step end)
    and run_cases d path proof_step cases =
      skip_or_enter_structural d path proof_step (fn () =>
      let
        fun resume_case_frame () =
          List.find (fn frame => case frame of CaseFrame (p, _, _, _) => p = path | _ => false) (Attempt.replay_frames ())
        val count = focused_goal_count "cases"
        val case_count = length cases
        val resume_frame = if !resume_reached_ref then NONE else resume_case_frame()
        (* Like plain THENL (NULL_OK_LT), cases on no goals do nothing. *)
        val _ = if Option.isSome resume_frame orelse count = 0 orelse case_count = count then ()
                else let val e = Fail (String.concat ["case count mismatch: ", Int.toString case_count,
                                    " cases for ", Int.toString count, " focused goals"])
                     in probe_structural_failure NONE "" path proof_step e; raise e end
        fun run_one_case body_display n remaining prior body =
          let
            val label = "case " ^ Int.toString n
            val frame = CaseFrame (path, n, remaining, prior)
            (* A resumed checkpoint already holds this frame and its focus. *)
            val entering_from_resume = not (!resume_reached_ref) andalso resume_frame = SOME frame
            val _ = if entering_from_resume then () else Attempt.push_frame frame
            val _ = if entering_from_resume then () else ignore (push_first_focus label)
            val result = (run_list body_display (path @ [HolbuildProofIr.PathCase n]) 0 body; NONE) handle e => SOME e
          in
            case result of
                SOME e => (Attempt.pop_frame frame label;
                           (Attempt.pop_focus label handle _ => ());
                           raise e)
              | NONE =>
                  let val generated = focused_goal_count label
                  in Attempt.pop_frame frame label;
                     close_focus label HolbuildProofIr.SelectKeep;
                     reorder_focused_front_after label generated (remaining - 1);
                     generated
                  end
          end
        fun drop_cases 1 xs = xs
          | drop_cases n (_ :: rest) = drop_cases (n - 1) rest
          | drop_cases _ [] = []
        fun case_line_index target =
          let fun loop _ j [] = j
                | loop n j (body :: rest) =
                    if n = target then j
                    else loop (n + 1) (j + 1 + HolbuildProofIr.display_line_count_list body) rest
          in loop 1 (d + 1) cases end
        fun loop _ _ _ [] acc = rev acc
          | loop n remaining case_line (body :: rest) acc =
              loop (n + 1) (remaining - 1) (case_line + 1 + HolbuildProofIr.display_line_count_list body) rest
                   (run_one_case (case_line + 1) n remaining (rev acc) body :: acc)
      in (case resume_frame of
              SOME (CaseFrame (_, n, remaining, prior)) =>
                restore_focused_group_order "cases" (loop n remaining (case_line_index n) (drop_cases n cases) (rev prior))
            | _ => if count = 0 then () else restore_focused_group_order "cases" (loop 1 count (d + 1) cases []));
         d + HolbuildProofIr.display_line_count proof_step end)
    and run_choice d path proof_step label alternatives =
      skip_or_enter_structural d path proof_step (fn () =>
      let
        fun nth_body 1 (body :: _) = SOME body
          | nth_body n (_ :: rest) = nth_body (n - 1) rest
          | nth_body _ [] = NONE
        fun attempt _ _ [] last =
              (case last of
                   SOME failure => raise_choice_failure path proof_step failure
                 | NONE => raise Fail ("choice has no alternatives: " ^ label))
          | attempt n alt_line (body :: rest) _ =
              let val saved = Attempt.snapshot()
                  val result = (with_expected_failures_suppressed (fn () => run_list (alt_line + 1) (path @ [HolbuildProofIr.PathAlternative n]) 0 body); NONE) handle e => SOME e
                  val diagnostic = !suppressed_failure_diagnostic_ref
              in
                case result of
                    NONE =>
                      (discard_suppressed_failure_diagnostic ();
                       record_or_replay_event (HolbuildProofIr.ChoiceEvent (path, n)))
                  | SOME (e as TacticTimeout _) => raise_body_timeout saved path proof_step e
                  | SOME (e as TacticInterrupted _) => raise_body_timeout saved path proof_step e
                  | SOME e =>
                      (Attempt.restore saved;
                       attempt (n + 1) (alt_line + 1 + HolbuildProofIr.display_line_count_list body) rest (SOME (e, diagnostic)))
              end
      in
        if not (!resume_reached_ref) then
          (case resume_child_after path of
               SOME (HolbuildProofIr.PathAlternative n :: _) =>
                 (case nth_body n alternatives of
                      SOME body =>
                        let
                          fun alt_line_index target =
                            let fun loop _ j [] = j
                                  | loop i j (b :: rest) =
                                      if i = target then j
                                      else loop (i + 1) (j + 1 + HolbuildProofIr.display_line_count_list b) rest
                            in loop 1 (d + 1) alternatives end
                        in run_list (alt_line_index n + 1) (path @ [HolbuildProofIr.PathAlternative n]) 0 body;
                           record_or_replay_event (HolbuildProofIr.ChoiceEvent (path, n))
                        end
                    | NONE => raise Fail "failed-prefix choice alternative is not present in current proof-ir plan")
             | _ => attempt 1 (d + 1) alternatives NONE)
        else attempt 1 (d + 1) alternatives NONE;
        d + HolbuildProofIr.display_line_count proof_step
      end)
    and run_try d path proof_step body =
      skip_or_enter_structural d path proof_step (fn () =>
      let val saved = Attempt.snapshot()
      in
        if not (!resume_reached_ref) andalso
           (case resume_child_after path of SOME (HolbuildProofIr.PathTry :: _) => true | _ => false) then
          (run_list (d + 1) (path @ [HolbuildProofIr.PathTry]) 0 body;
           record_or_replay_event (HolbuildProofIr.TryEvent (path, true)))
        else
          let val result = (with_expected_failures_suppressed (fn () => run_list (d + 1) (path @ [HolbuildProofIr.PathTry]) 0 body); NONE) handle e => SOME e
          in case result of
                 NONE => record_or_replay_event (HolbuildProofIr.TryEvent (path, true))
               | SOME (e as TacticTimeout _) => raise_body_timeout saved path proof_step e
               | SOME (e as TacticInterrupted _) => raise_body_timeout saved path proof_step e
               | SOME _ =>
                   (Attempt.restore saved;
                    discard_suppressed_failure_diagnostic ();
                    record_or_replay_event (HolbuildProofIr.TryEvent (path, false)))
          end;
        d + HolbuildProofIr.display_line_count proof_step
      end)
    and run_repeat d path proof_step body =
      skip_or_enter_structural d path proof_step (fn () =>
      let
        val limit = repeat_iteration_limit()
        val span = (HolbuildProofIr.step_start proof_step, HolbuildProofIr.step_end proof_step)
        fun guard_failure () =
          Failure.with_position (d, "repeat", HolbuildProofIr.step_label proof_step) span
            (fn () => let val e = Fail (repeat_iteration_guard_message limit)
                      in probe_structural_failure NONE "after-failure" path proof_step e; raise e end)
        fun loop iter =
          if iter >= limit then guard_failure()
          else let val saved = Attempt.snapshot()
                   val result = (with_expected_failures_suppressed (fn () => run_list (d + 1) (path @ [HolbuildProofIr.PathRepeat iter]) 0 body); NONE) handle e => SOME e
               in case result of
                      SOME (e as TacticTimeout _) => raise_body_timeout saved path proof_step e
                    | SOME (e as TacticInterrupted _) => raise_body_timeout saved path proof_step e
                    | SOME _ =>
                        (Attempt.restore saved;
                         discard_suppressed_failure_diagnostic ();
                         record_or_replay_event (HolbuildProofIr.RepeatStopEvent (path, iter)))
                    | NONE =>
                        (record_or_replay_event (HolbuildProofIr.RepeatIterEvent (path, iter));
                         loop (iter + 1))
               end
        fun resume_loop iter =
          if iter >= limit then guard_failure()
          else (run_list (d + 1) (path @ [HolbuildProofIr.PathRepeat iter]) 0 body;
                record_or_replay_event (HolbuildProofIr.RepeatIterEvent (path, iter));
                loop (iter + 1))
      in
        if not (!resume_reached_ref) then
          (case resume_child_after path of
               SOME (HolbuildProofIr.PathRepeat iter :: _) => resume_loop iter
             | _ => loop 0)
        else loop 0;
        d + HolbuildProofIr.display_line_count proof_step
      end)
    and replay_before path proof_step =
      if HolbuildProbePoints.replaying () andalso !resume_reached_ref then
        (case proof_step of HolbuildProofIr.StepSelect _ => () | _ => replay_step false path proof_step)
      else ()
    and run_one d path proof_step =
      Failure.with_position (d, HolbuildProofIr.step_kind proof_step, HolbuildProofIr.step_label proof_step)
        (HolbuildProofIr.step_start proof_step, HolbuildProofIr.step_end proof_step)
        (fn () =>
          (replay_before path proof_step;
           case proof_step of
              HolbuildProofIr.StepTactic _ => run_leaf d path proof_step
            | HolbuildProofIr.StepList _ => run_leaf d path proof_step
            | HolbuildProofIr.StepSelect {selector, mode, body, ...} => run_select d path proof_step selector mode body
            | HolbuildProofIr.StepEach {body, ...} => run_each d path proof_step body
            | HolbuildProofIr.StepCases {cases, ...} => run_cases d path proof_step cases
            | HolbuildProofIr.StepChoice {label, alternatives, ...} => run_choice d path proof_step label alternatives
            | HolbuildProofIr.StepTry {body, ...} => run_try d path proof_step body
            | HolbuildProofIr.StepRepeat {body, ...} => run_repeat d path proof_step body))
  in
    run_list display_index [] 0 steps;
    case resume_after_path of
        SOME _ => if !resume_reached_ref then () else raise Fail "failed-prefix proof path is not present in current proof-ir plan"
      | NONE => ()
  end

(* A failed-prefix resume from before the first leaf rebuilds every leaf but
   keeps the compiled programs its heap holds. *)
fun run_structural_steps_with_resume resume_after_path display_index steps =
  ((case resume_after_path of
        NONE => Leaves.restart (Resumed.active ())
      | SOME _ => ());
   timed_hol_phase "holleaves" (fn () => construct_plan_leaves display_index steps);
   timed_hol_phase "holtactics" (fn () => run_built_steps resume_after_path display_index steps))

fun run_structural_steps display_index steps = run_structural_steps_with_resume NONE display_index steps

fun run_steps_from_path path display_index steps = run_structural_steps_with_resume (SOME path) display_index steps

fun run_steps steps =
  (clear_saved_prefix ();
   Attempt.start ();
   suppress_expected_failure_diagnostics_ref := false;
   suppressed_failure_diagnostic_ref := NONE;
   run_structural_steps 0 steps)

(* Runs a proof's steps and returns its theorem.  The leaves stay built until
   it returns: a failed-prefix checkpoint that report_finish_failure saves
   needs their boundaries to resume. *)
fun admit_scan_failure name goal e =
  let
    fun fail () =
      if not (scanning ()) then PolyML.Exception.reraise e
      else stop_scan (scan_terminal_reason e)
  in
    case (goal, !scan_report, !scan_config) of
        (SOME g, SOME {at, goals, ...}, SOME {dir, ...}) =>
          if not (scan_candidate e) then fail ()
          else
            let
              val _ =
                if not (scanning ()) then
                  (HolbuildProbePoints.abort_declaration ();
                   finish_edit_failure false NONE;
                   (!HolbuildRuntime.on_edit_script_failure) ();
                   HolbuildProbePoints.finish_declarations ();
                   HolbuildProbePoints.enter_scan ();
                   if #interrupted goals orelse !scan_probe_interrupted then stop_scan "interrupted" else ();
                   scan_started := SOME at;
                   let
                     val input = TextIO.openIn (OS.Path.concat (dir, "deadline"))
                     val limit = TextIO.inputAll input before TextIO.closeIn input
                   in scan_limit := LargeInt.fromString limit; scan_write "running" "" end)
                else ()
              val _ = check_scan_limit (Time.now ())
            in
              scan_report := NONE;
              scan_failure_at := NONE;
              scan_probe_interrupted := false;
              Failure.reset ();
              step_failure_reported_ref := false;
              scan_assumptions := name :: !scan_assumptions;
              Thm.mk_oracle_thm "holbuild_diagnostic_admit" g
            end
      | _ => fail ()
  end

fun finish_proof name goal plan run top =
  let
    val th =
      (run ()
       handle e =>
         if Failure.printed () then raise e
         else report_finish_failure name plan e;
       top () handle e => report_finish_failure name plan e)
      handle e => admit_scan_failure name goal e
  in
    Leaves.reset ();
    clear_saved_prefix ();
    Attempt.finish ();
    th
  end
  handle e => (Leaves.reset (); HolbuildProbePoints.abort_declaration ();
               (case e of Interrupt => () | _ => HolbuildProbePoints.replay_proof_failed name);
               raise e)


fun backup_n 0 = ()
  | backup_n n = (Attempt.undo_history (); backup_n (n - 1))

val drop_all = Attempt.clear_history

fun atomic_prove label g tac =
  with_step_timeout TacticExecution NONE label ""
    (fn () => HolbuildTacticCompat.tac_proof (Prover.context ()) (g, tac)) ()
  handle e => (init_history Lib.I g 15; report_step_failure label e
               handle failure => admit_scan_failure label (SOME g) failure)

fun proof_ir_prove name g original_tac tactic_text =
  let
    val _ = Declaration.set_tactic_text tactic_text
    val plan = case Declaration.plan () of SOME p => p | NONE => raise Fail "internal error: proof-IR plan is not installed"
    val _ = trace_plan name plan
    val _ = stop_after_plan_if_requested ()
    fun run factories ctxt goal =
      Prover.with_factories factories (fn () =>
        Prover.with_execution ctxt (fn () =>
          (init_history Lib.I goal (HolbuildProofIr.display_step_count plan + 1);
           finish_proof name (SOME goal) plan (fn () => run_steps plan) (fn () => history_top_thm goal))))
    (* HOL's supplied tactic owns the native modifier and its lexical scope.
       The injected entry consumes this hook before running any nested proof. *)
    val th = Prover.with_runner run
      (fn () => HolbuildTacticCompat.tac_proof (Prover.context ()) (g, original_tac))
    val _ = drop_all ()
  in
    th
  end

fun complete_termination mode th =
  case Declaration.completion () of
      SOME {finish, ...} => finish mode th
    | NONE => raise Fail "termination checkpoint cannot complete in native scope"

fun termination_finalizer th =
  case Declaration.repl_binding () of
      NONE => th
    | SOME bind =>
        let val equations = complete_termination {interactive = true} th
        in bind equations; equations end

fun replay_placeholder goal = Thm.mk_oracle_thm "holbuild-call-placeholder" goal

fun termination_tactic name start tactic_text plan original_tac factories checkpoint =
  HolbuildTacticCompat.lift_context_tactic (fn ctxt => fn g =>
  if HolbuildProbePoints.skips_proofs () then ([], fn _ => replay_placeholder g)
  else let
    val depth = length (PolyML.SaveState.showHierarchy())
    val (path, ok) =
      case checkpoint of
          SOME (path, ok, prepare) => (Declaration.set_completion (SOME (prepare ())); (path, ok))
        | NONE => ("", "")
    val _ = Declaration.set_epoch (!theory_epoch_ref)
    val _ = Declaration.set {kind = "termination", name = name, start = start, tactic_text = tactic_text,
      context_path = "", context_ok = "", failed_prefix_path = path, failed_prefix_ok = ok,
      attrs = [], depth = depth}
    fun clear () =
      (Declaration.proved ();
       Declaration.set_plan NONE;
       Declaration.set_completion NONE)
    val _ = Failure.reset ()
    fun execute () =
      let
        val _ = Declaration.set_tactic_text tactic_text
        val _ = Declaration.set_plan (SOME plan)
        val _ = trace_plan name plan
        val _ = stop_after_plan_if_requested ()
        val _ = init_history termination_finalizer g (HolbuildProofIr.display_step_count plan + 1)
        val th = finish_proof name NONE plan (fn () => run_steps plan) (fn () => history_top_thm g)
        val _ = drop_all ()
        val _ = clear_edit_hints ()
        val _ = clear ()
      in
        ([], fn [] => th | _ => raise Fail "termination tactic validation received theorems")
      end
  in
    Prover.with_factories factories (fn () =>
      Prover.with_execution ctxt (fn () => Trace.during name execute))
    handle e => (clear (); raise e)
  end)

fun saved_failed_prefix_metadata text =
  let
    val saved = !saved_prefix_ref
    val _ = clear_saved_prefix ()
    val header = String.concatWith "\n"
      (List.filter (not o String.isPrefix timeout_marker_key)
        (String.fields (fn c => c = #"\n") text))
  in
    case saved of
        SOME (expected, metadata) =>
          if header = expected andalso
             (#step_count metadata = 0 orelse
              (Option.isSome (#leaf_signature metadata) andalso
               Option.isSome (#prefix_signature metadata) andalso
               List.all (fn ({prefix_signature, ...} : leaf_snapshot) =>
                            Option.isSome prefix_signature) (#leaves metadata)))
          then metadata
          else raise Fail "invalid proof-ir failed-prefix metadata: header or signatures do not match saved state"
      | NONE => raise Fail "invalid proof-ir failed-prefix metadata: missing saved state"
  end

fun validate_failed_prefix_metadata plan (metadata : failed_prefix_metadata) =
  let
    val path = #path metadata
    val _ = if #step_count metadata >= 0 andalso #prefix_end metadata >= 0 andalso
               #history_count metadata >= 0 then ()
            else raise Fail "invalid proof-ir failed-prefix metadata: negative step_count, prefix_end, or history_count"
    val _ = if #step_count metadata <> 0 orelse
               (path = [] andalso #focus metadata = [] andalso #frames metadata = [] andalso #events metadata = []) then ()
            else raise Fail "invalid proof-ir failed-prefix metadata: nonempty zero-step state"
    val _ = if #step_count metadata = 0 andalso path = [] then ()
            else case path_display_index plan path of
                     SOME _ => ()
                   | NONE => raise Fail "failed-prefix proof path is not present in current proof-ir plan"
    val _ =
      if #step_count metadata = 0 then ()
      else
        case step_at_path plan path of
            SOME step =>
              let
                val _ = if HolbuildProofIr.step_end step = #prefix_end metadata then ()
                        else raise Fail "invalid proof-ir failed-prefix metadata: leaf source end changed"
                val current_signature = (HolbuildProofIr.step_kind step, HolbuildProofIr.step_program step)
                val current_prefix_signature =
                  Option.map HolbuildSha256.string_hex
                    (HolbuildProofIr.canonical_dependency_prefix plan path)
                val _ =
                  case (#prefix_signature metadata, current_prefix_signature) of
                      (SOME saved, SOME current) =>
                        if saved = current then ()
                        else raise Fail "invalid proof-ir failed-prefix metadata: execution prefix changed"
                    | _ => raise Fail "invalid proof-ir failed-prefix metadata: missing execution prefix signature"
              in
                case #leaf_signature metadata of
                    SOME saved_signature =>
                      if saved_signature = current_signature then ()
                      else raise Fail "invalid proof-ir failed-prefix metadata: leaf tactic changed"
                  | NONE => ()
              end
          | NONE => raise Fail "failed-prefix proof path is not present in current proof-ir plan"
    fun validate_endpoint_snapshot () =
      case rev (#leaves metadata) of
          [] => raise Fail "invalid proof-ir failed-prefix metadata: missing endpoint leaf snapshot"
        | ({count, prefix_end, path = leaf_path, focus, frames, events, sig_text,
            prefix_signature, history_count} : leaf_snapshot) :: _ =>
            if count = #step_count metadata andalso
               prefix_end = #prefix_end metadata andalso
               leaf_path = #path metadata andalso
               focus = #focus metadata andalso
               frames = #frames metadata andalso
               events = #events metadata andalso
               SOME sig_text = #leaf_signature metadata andalso
               prefix_signature = #prefix_signature metadata andalso
               history_count = #history_count metadata then ()
            else raise Fail "invalid proof-ir failed-prefix metadata: endpoint snapshot mismatch"
    fun validate_history_counts expected [] =
          if expected = #step_count metadata + 1 then ()
          else raise Fail "invalid proof-ir failed-prefix metadata: leaf snapshot count mismatch"
      | validate_history_counts expected (({count, history_count, ...} : leaf_snapshot) :: rest) =
          if count <> expected orelse history_count <= 0 then
            raise Fail "invalid proof-ir failed-prefix metadata: invalid leaf history count"
          else
            (case rest of
                 ({history_count = next, ...} : leaf_snapshot) :: _ =>
                   if history_count <= next then validate_history_counts (expected + 1) rest
                   else raise Fail "invalid proof-ir failed-prefix metadata: decreasing leaf history count"
               | [] =>
                   if history_count = #history_count metadata then
                     validate_history_counts (expected + 1) rest
                   else raise Fail "invalid proof-ir failed-prefix metadata: endpoint history count mismatch")
    fun validate_focus [] = ()
      | validate_focus (n :: rest) =
          if n >= 0 then validate_focus rest
          else raise Fail "invalid proof-ir failed-prefix metadata: negative focus count"
    fun current_node_at_path target = node_at_path plan target
    fun frame_path_matches_path frame_path component_ok =
      path_has_prefix frame_path path andalso
      (case List.drop(path, length frame_path) of
           component :: _ => component_ok component
         | [] => false)
    fun validate_frame frame =
      case frame of
          EachFrame (frame_path, iter, remaining, prior) =>
            if iter >= 0 andalso remaining > 0 andalso length prior = iter andalso
               (case current_node_at_path frame_path of SOME (HolbuildProofIr.StepEach _) => true | _ => false) andalso
               frame_path_matches_path frame_path (fn HolbuildProofIr.PathEach n => n = iter | _ => false) then ()
            else raise Fail "invalid proof-ir failed-prefix metadata: stale each frame"
        | CaseFrame (frame_path, n, remaining, prior) =>
            if n > 0 andalso remaining > 0 andalso length prior = n - 1 andalso
               (case current_node_at_path frame_path of SOME (HolbuildProofIr.StepCases _) => true | _ => false) andalso
               frame_path_matches_path frame_path (fn HolbuildProofIr.PathCase n' => n' = n | _ => false) then ()
            else raise Fail "invalid proof-ir failed-prefix metadata: stale case frame"
    fun validate_event event =
      case event of
          HolbuildProofIr.ChoiceEvent (event_path, n) =>
            if n > 0 andalso (case current_node_at_path event_path of SOME (HolbuildProofIr.StepChoice _) => true | _ => false) then ()
            else raise Fail "invalid proof-ir failed-prefix metadata: stale choice event"
        | HolbuildProofIr.TryEvent (event_path, _) =>
            if (case current_node_at_path event_path of SOME (HolbuildProofIr.StepTry _) => true | _ => false) then ()
            else raise Fail "invalid proof-ir failed-prefix metadata: stale try event"
        | HolbuildProofIr.RepeatIterEvent (event_path, n) =>
            if n >= 0 andalso (case current_node_at_path event_path of SOME (HolbuildProofIr.StepRepeat _) => true | _ => false) then ()
            else raise Fail "invalid proof-ir failed-prefix metadata: stale repeat event"
        | HolbuildProofIr.RepeatStopEvent (event_path, n) =>
            if n >= 0 andalso (case current_node_at_path event_path of SOME (HolbuildProofIr.StepRepeat _) => true | _ => false) then ()
            else raise Fail "invalid proof-ir failed-prefix metadata: stale repeat event"
    fun validate_frame_order [] = ()
      | validate_frame_order [_] = ()
      | validate_frame_order (inner :: outer :: rest) =
          let
            fun frame_path frame =
              case frame of EachFrame (p, _, _, _) => p | CaseFrame (p, _, _, _) => p
          in
            if path_has_prefix (frame_path outer) (frame_path inner) then validate_frame_order (outer :: rest)
            else raise Fail "invalid proof-ir failed-prefix metadata: inconsistent frame stack order"
          end
  in
    if #step_count metadata = 0 then
      (if #history_count metadata = 0 andalso null (#leaves metadata) then ()
       else raise Fail "invalid proof-ir failed-prefix metadata: nonempty zero-step history")
    else
      (validate_endpoint_snapshot ();
       validate_history_counts 1 (#leaves metadata));
    validate_focus (#focus metadata);
    List.app validate_frame (#frames metadata);
    validate_frame_order (#frames metadata);
    List.app validate_event (#events metadata)
  end

fun take_at_most 0 _ = []
  | take_at_most _ [] = []
  | take_at_most n (x :: xs) = if n > 0 then x :: take_at_most (n - 1) xs else []

val no_salvage = {step_count = 0, prefix_end = 0, path = [], focus = [], leaf_signature = NONE,
                  prefix_signature = NONE, history_count = 0,
                  events = [], frames = [], leaves = []}

fun salvaged_through leaves ({count, path, focus, frames, events, sig_text, prefix_signature, history_count, ...} : leaf_snapshot)
                     prefix_end =
  {step_count = count, prefix_end = prefix_end, path = path, focus = focus,
   leaf_signature = SOME sig_text, prefix_signature = prefix_signature,
   history_count = history_count,
   events = events, frames = frames, leaves = take_at_most count leaves}

(* The longest prefix of leaves the edited plan still reaches the same way,
   checking each leaf's dependency-prefix hash. *)
fun salvage_leaf_by_leaf plan leaves =
  let
    fun current_signature path =
      case step_at_path plan path of
          SOME step =>
            Option.map
              (fn prefix_signature =>
                 (HolbuildProofIr.step_kind step, HolbuildProofIr.step_program step,
                  HolbuildProofIr.step_end step, HolbuildSha256.string_hex prefix_signature))
              (HolbuildProofIr.canonical_dependency_prefix plan path)
        | NONE => NONE
    fun valid_leaf ({count, prefix_end, path, sig_text, prefix_signature, ...} : leaf_snapshot) expected_count =
      count = expected_count andalso
      (case (current_signature path, prefix_signature) of
           (SOME (kind, program, current_end, current_prefix_signature), SOME saved_prefix_signature) =>
             prefix_end = current_end andalso sig_text = (kind, program) andalso
             saved_prefix_signature = current_prefix_signature
         | _ => false)
    fun loop _ [] last = last
      | loop expected (leaf :: rest) last =
          if valid_leaf leaf expected then loop (expected + 1) rest (SOME leaf)
          else last
  in
    case loop 1 leaves NONE of
        NONE => no_salvage
      | SOME (leaf as {path, ...} : leaf_snapshot) =>
          (case current_signature path of
               SOME (_, _, current_end, _) => salvaged_through leaves leaf current_end
             | NONE => no_salvage)
  end

(* As salvage_leaf_by_leaf, hashing once: a leaf's dependency prefix holds
   everything run before it, so if the last leaf passing the cheap checks
   has its saved hash, every leaf before it does too.  Otherwise the leaves
   before it are checked one by one. *)
fun salvage_failed_prefix_leaves plan leaves =
  let
    fun cheap_valid ({count, prefix_end, path, sig_text, prefix_signature, ...} : leaf_snapshot) expected_count =
      count = expected_count andalso Option.isSome prefix_signature andalso
      (case step_at_path plan path of
           SOME step =>
             prefix_end = HolbuildProofIr.step_end step andalso
             sig_text = (HolbuildProofIr.step_kind step, HolbuildProofIr.step_program step)
         | NONE => false)
    fun scan _ [] last = last
      | scan expected (leaf :: rest) last =
          if cheap_valid leaf expected then scan (expected + 1) rest (SOME leaf)
          else last
    val salvaged =
      case scan 1 leaves NONE of
          NONE => no_salvage
        | SOME (leaf as {count, path, prefix_end, prefix_signature, ...} : leaf_snapshot) =>
            if Option.map HolbuildSha256.string_hex (HolbuildProofIr.canonical_dependency_prefix plan path) =
               prefix_signature
            then salvaged_through leaves leaf prefix_end
            else salvage_leaf_by_leaf plan (take_at_most (count - 1) leaves)
  in
    (* Tests check the single hash against the leaf-by-leaf check. *)
    if Option.getOpt (HolbuildCheckpointSaveRuntime.env_bool "HOLBUILD_CHECK_SALVAGE", false) andalso
       salvaged <> salvage_leaf_by_leaf plan leaves
    then raise Fail "internal error: failed-prefix salvage disagrees with the leaf-by-leaf check"
    else salvaged
  end

fun resumable_failed_prefix_metadata plan metadata =
  (validate_failed_prefix_metadata plan metadata; metadata)
  handle _ =>
    let
      val salvaged = salvage_failed_prefix_leaves plan (#leaves metadata)
    in
      validate_failed_prefix_metadata plan salvaged;
      salvaged
    end

fun rewind_past_shared_leaves plan metadata =
  let val count = Leaves.leaf_rewind_count (#step_count metadata)
  in
    if count = #step_count metadata then metadata
    else
      let val rewound = salvage_failed_prefix_leaves plan (take_at_most count (#leaves metadata))
      in
        validate_failed_prefix_metadata plan rewound;
        rewind_past_shared_leaves plan rewound
      end
  end

fun resume_failed_prefix kind name start metadata_text tactic_text failed_prefix_path failed_prefix_ok =
  let
    val _ = Declaration.set_epoch (!theory_epoch_ref)
  in
    Resumed.during (fn () =>
      Prover.with_execution (Prover.context ()) (fn () =>
       (restore_failed_prefix_checkpoint_info (kind, name, start, tactic_text, failed_prefix_path, failed_prefix_ok);
        Trace.during name (fn () =>
        let
          val _ = Declaration.set_tactic_text tactic_text
          val plan = case Declaration.plan () of SOME p => p | NONE => raise Fail "internal error: proof-IR plan is not installed"
          val metadata = saved_failed_prefix_metadata metadata_text
          val _ = Attempt.set_history_limit (Int.max(HolbuildProofIr.display_step_count plan + 1,
                                                  #history_count metadata + 1))
          val _ =
            if Attempt.history_count () = #history_count metadata then ()
            else raise Fail (String.concat ["failed-prefix checkpoint history does not match metadata: heap=",
                                            Int.toString (Attempt.history_count ()),
                                            " metadata=", Int.toString (#history_count metadata)])
          val resume_metadata =
            timed_hol_phase "holsalvage" (fn () =>
              rewind_past_shared_leaves plan (resumable_failed_prefix_metadata plan metadata))
          val _ = Phases.add_hol_phase "holrewoundn" (LargeInt.fromInt (#step_count metadata - #step_count resume_metadata))
          val backup_count = #history_count metadata - #history_count resume_metadata
          val _ =
            if backup_count >= 0 then ()
            else raise Fail "invalid proof-ir failed-prefix metadata: salvage history exceeds checkpoint history"
          val _ = timed_hol_phase "holrewind" (fn () =>
            (Leaves.drop_leaves_from (#step_count resume_metadata);
             backup_n backup_count
             handle History.CANT_BACKUP_ANYMORE =>
               raise Fail (String.concat ["failed-prefix checkpoint cannot rewind ",
                                          Int.toString backup_count,
                                          " proof history steps; checkpoint history retained fewer steps than its metadata history_count=",
                                          Int.toString (#history_count metadata)])))
          val _ = trace_plan name plan
          val _ = stop_after_plan_if_requested ()
          val metadata = resume_metadata
          val _ = Resumed.set_step_count (#step_count metadata)
          val resume_display =
            if #step_count metadata = 0 andalso #path metadata = [] then 0
            else case path_display_index plan (#path metadata) of
                     SOME d => d
                   | NONE => raise Fail "failed-prefix proof path is not present in current proof-ir plan"
          (* Metadata lists leaves oldest first; the attempt holds them newest first. *)
          val leaves =
            if Settings.checkpoint_enabled () then
              rev (map (fn leaf => fn () => leaf)
                       (take_at_most (#step_count metadata) (#leaves metadata)))
            else []
          val _ = Attempt.resume metadata leaves
          val th =
            finish_proof name
              (if kind = "termination" then NONE else SOME (project_history goalStack.initial_goal)) plan
              (fn () =>
                 if #step_count metadata = 0 then run_structural_steps 0 plan
                 else run_steps_from_path (#path metadata) 0 plan)
              (fn () => history_top_thm (project_history goalStack.initial_goal))
          val _ = drop_all()
          val _ = (clear_edit_hints (); Declaration.proved ())
        in th end))))
  end

(* The gap since the last part is the theorem's declaration (holreplay).
   The rest of resume preparation is holresume. The sidecar binds the
   restored heap's saved proof metadata. *)
fun finish_saved_prefix metadata kind name start tactic_text failed_prefix_path failed_prefix_ok =
  (end_gap "holreplay";
   timed_hol_phase "holresume" (fn () =>
     let
       val th = resume_failed_prefix kind name start (metadata ()) tactic_text failed_prefix_path failed_prefix_ok
     in
       if kind = "termination" then complete_termination {interactive = false} th before (Declaration.set_completion NONE)
       else (complete_scan_proof kind name start false th; th)
     end))

fun finish_failed_prefix kind name start tactic_text failed_prefix_path failed_prefix_ok =
  let
    fun metadata () =
      let
        val input = TextIO.openIn (failed_prefix_path ^ ".meta")
        (* In pieces: one large read can abort Poly with "Run out of store". *)
        fun read pieces =
          case TextIO.inputN (input, 65536) of
              "" => String.concat (rev pieces)
            | piece => read (piece :: pieces)
      in read [] before TextIO.closeIn input end
  in
    finish_saved_prefix metadata kind name start tactic_text failed_prefix_path failed_prefix_ok
  end

fun finish_failed_point kind name start tactic_text failed_prefix_path failed_prefix_ok =
  let
    fun metadata () =
      case !failed_point_metadata of
          SOME text => text
        | NONE => raise Fail "no proof continuation in the failed point"
  in
    finish_saved_prefix metadata kind name start tactic_text failed_prefix_path failed_prefix_ok
  end

fun prove_outer_theorem ctxt (g, tac) ({kind, name, tactic_text, start, ...} : declaration) =
  let
    fun prove () =
      let val th = if tactic_text = "" then atomic_prove name g tac else proof_ir_prove name g tac tactic_text
      in complete_scan_proof kind name start false th; th end
    fun prove_in_scan () =
      (scan_report := NONE;
       case skip_scan_proof g of
           SOME th => (scan_skipped := name :: !scan_skipped;
                       TextIO.print ("holbuild scan skipped proof: " ^ name ^ "\n"); th)
         | NONE => prove ())
    val th =
      Prover.with_execution ctxt (fn () =>
        Trace.during name (fn () =>
          if HolbuildProbePoints.skips_proofs () then replay_placeholder g
          else if isSome (!scan_config) then prove_in_scan ()
          else prove ()))
    val _ = (clear_edit_hints (); Declaration.proved ())
  in
    th
  end
  handle e =>
    ((case e of Interrupt => () | _ => if HolbuildProbePoints.replaying ()
                                      then HolbuildProbePoints.replay_proof_failed name else ());
     raise e)

fun proof_ir_prover ctxt (g, tac) =
  if Prover.proving () then
    HolbuildTacticCompat.tac_proof ctxt (g, tac)
  else
    case Declaration.current () of
        NONE => HolbuildTacticCompat.tac_proof ctxt (g, tac)
      | SOME info =>
          prove_outer_theorem ctxt (g, tac) info
          handle e =>
            (Prover.leave ();
             Declaration.forget ();
             drop_all();
             raise e)

fun install (config : config) =
  (General.ignore (Listener.remove_listener Theory.delta_hook "HolbuildProofRuntime.theory_epoch");
   Theory.register_hook ("HolbuildProofRuntime.theory_epoch",
                         fn _ => theory_epoch_ref := Int.+ (!theory_epoch_ref, 1));
   reset_scan ();
   MismatchHints.reset ();
   install_goal_printer_flags ();
   Phases.start ();
   edit_failure_open := true;
   if HolbuildMismatchReport.enabled () then OS.Process.atExit MismatchHints.finish_scan else ();
   OS.Process.atExit (fn () =>
     (HolbuildProbePoints.finish_declarations ();
      if Phases.failure_ready () andalso
        (case OS.Process.getEnv "HOLBUILD_EARLY_FAILURE" of
             SOME path => failure_marker_exists (path ^ ".reported")
           | NONE => false)
      then () else print_hol_phases false));
   HolbuildProbePoints.load (Option.map OS.Path.dir (#timeout_marker config));
   Settings.install config;
   StepCollector.start {restored = #restored config};
   HolbuildProbePoints.execution_count := 0;
   HolbuildProbePoints.failed_execution := NONE;
   HolbuildProbePoints.hole_hook := probe_nested_hole;
   Trace.reset ();
   Declaration.forget ();
   Prover.reset ();
   Failure.reset ();
   suppressed_failure_diagnostic_ref := NONE;
   Resumed.reset ();
   HolbuildCheckpointSaveRuntime.reset_context_checkpoint_gate (#checkpoint_seconds config);
   HolbuildTacticCompat.install_prover proof_ir_prover;
   case #tactic_timeout config of
       NONE => ()
     | SOME seconds => HolbuildBoundedOutput.text (TextIO.stdErr,
         "holbuild slow-proof-steps v1 coverage=executed limit_ms=" ^ fmt_ms seconds ^ "\n"))

end
