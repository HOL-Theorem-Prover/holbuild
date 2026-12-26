(* Replays a staged script from its nearest saved state. *)
structure HolbuildReplay : sig
  exception Stale
  exception RestoreFailed
  (* A replay that may not start the script from its beginning has no state. *)
  exception NoState of string
  type analysis =
    {boundaries : HolbuildTheoryCheckpoints.boundary list,
     theorem_checkpoints : HolbuildTheoryCheckpoints.checkpoint list,
     declaration_checkpoints : HolbuildTheoryCheckpoints.declaration_checkpoint list,
     termination_diagnostics : HolbuildTheoryCheckpoints.termination list,
     declarations : HolbuildTheoryCheckpoints.declaration_scan,
     deps : HolbuildDependencies.t option}
  (* An action whose inputs and stage directory are in place. [root] is the
     directory its object loads resolve against. *)
  type staged =
    {root : string, stage : string, checkpoints : string, store : string, environment : string list,
     action : HolbuildBuildExecBase.theory_action, policy : HolbuildBuildExecProofSetup.checkpoint_policy,
     source : string, source_hash : string, analysis : analysis, source_stage : HolbuildCallSource.t option}
  type identity = {probe_inputs : string, plumbing : string list, probe_attempt : string, lease : string}
  (* [accepted] gives the dependencies' output key to replay a record against,
     or NONE when the record is not for this source. [parents_match] compares
     recorded parent hashes with the current ones. [module_store] is the one
     store that may hold a context's modules. [with_dependencies] pins and
     restores the heap with the dependencies. *)
  type 'a kept =
    {cache : string, checkout : string option, heap_key : string, module_store : string option,
     parents_match : (string * string) list -> bool,
     accepted : HolbuildBuildExecSharedCheckpoints.Checked.record -> string option,
     with_sources : HolbuildCallSource.t list -> (unit -> 'a) -> 'a,
     with_dependencies : ({heap : string option, modules : string list, sources : HolbuildCallSource.t list} -> 'a) -> 'a}
  type launch =
    {chain : string list, script : string, setup : string, points : string,
     restored : string list, deps_heap : string option, modules : string list, sources : HolbuildCallSource.t list}
  (* [statement] names the file with the goal before a declaration.
     [save_points] keeps the states of the points on the way. *)
  val to_locations : (unit -> unit) -> HolbuildToolchain.t -> staged -> identity ->
    {directory : string, locations : HolbuildCallRequest.location list, placeholders : bool,
     statement : unit -> string option, save_points : bool, before : {statement_hash : string option} option,
     from_start : bool,
     kept : unit -> 'a kept option} ->
    (launch -> 'a) -> 'a
  type saved = {replay_us : LargeInt.int, save_us : LargeInt.int}
  datatype preparation = Finished | Unused | Stopped
  (* Saves the contexts an accepted check left out, until the saves have taken
     three times as long as the replays. *)
  val save_contexts : (unit -> unit) -> HolbuildToolchain.t -> staged -> identity -> saved option kept ->
    {from_start : bool, oom_score : int option, lease : Posix.IO.file_desc option,
     use_context : HolbuildBuildExecSharedCheckpoints.Checked.state -> bool,
     retain : HolbuildBuildExecSharedCheckpoints.Checked.slot ->
       {declaration : HolbuildBuildExecSharedCheckpoints.Checked.declaration, path : string,
        restored : string list, deps_heap : string option, parents : (string * string) list,
        sources : HolbuildCallSource.t list} -> saved -> bool} ->
    preparation
end =
struct

structure Base = HolbuildBuildExecBase
structure Actions = HolbuildBuildExecTheoryActions
structure Storage = HolbuildBuildExecCheckpointStorage
structure Cache = HolbuildBuildExecTheoryCache
structure Setup = HolbuildBuildExecProofSetup
structure Checked = HolbuildBuildExecSharedCheckpoints.Checked
structure Request = HolbuildCallRequest
structure TC = HolbuildToolchain
structure Path = OS.Path

exception Stale
exception RestoreFailed
exception NoState of string

type analysis =
  {boundaries : HolbuildTheoryCheckpoints.boundary list,
   theorem_checkpoints : HolbuildTheoryCheckpoints.checkpoint list,
   declaration_checkpoints : HolbuildTheoryCheckpoints.declaration_checkpoint list,
   termination_diagnostics : HolbuildTheoryCheckpoints.termination list,
   declarations : HolbuildTheoryCheckpoints.declaration_scan,
   deps : HolbuildDependencies.t option}
type staged =
  {root : string, stage : string, checkpoints : string, store : string, environment : string list,
   action : Base.theory_action, policy : Setup.checkpoint_policy,
   source : string, source_hash : string, analysis : analysis, source_stage : HolbuildCallSource.t option}
type identity = {probe_inputs : string, plumbing : string list, probe_attempt : string, lease : string}
type 'a kept =
  {cache : string, checkout : string option, heap_key : string, module_store : string option,
   parents_match : (string * string) list -> bool, accepted : Checked.record -> string option,
   with_sources : HolbuildCallSource.t list -> (unit -> 'a) -> 'a,
   with_dependencies : ({heap : string option, modules : string list, sources : HolbuildCallSource.t list} -> 'a) -> 'a}
type launch =
  {chain : string list, script : string, setup : string, points : string,
   restored : string list, deps_heap : string option, modules : string list, sources : HolbuildCallSource.t list}
type saved = {replay_us : LargeInt.int, save_us : LargeInt.int}
datatype preparation = Finished | Unused | Stopped
datatype preparation_step = End of preparation | Saved of saved

fun address_code (Request.ExactPath (path, span)) =
      "HolbuildProbePoints.ExactPath (" ^ TC.sml_string path ^ ", " ^ TC.sml_string span ^ ")"
  | address_code (Request.SourceSpan (first, last)) =
      "HolbuildProbePoints.SourceSpan (" ^ Int.toString first ^ ", " ^ Int.toString last ^ ")"

fun location_code (Request.Before byte) = "HolbuildProbePoints.Before " ^ Int.toString byte
  | location_code Request.End = "HolbuildProbePoints.End"
  | location_code (Request.Visit {declaration, address, visit, kind}) =
      "HolbuildProbePoints.Visit (" ^ String.concatWith ", "
        [Int.toString declaration, address_code address, Int.toString visit,
         TC.sml_string (case kind of Request.Step => "step" | Request.Hole => "hole"
                                   | Request.FailedVisit => "failed")] ^ ")"

fun location_limit source place =
  case place of
      Request.Before byte => byte
    | Request.Visit {declaration, ...} => declaration
    | Request.End => size source

fun opened_point statement =
  let
    val (statement_code, goals_code, focus) =
      case statement of
          NONE => ("boolSyntax.T", "[]", 0)
        | SOME path =>
            ("let val input = TextIO.openIn " ^ TC.sml_string path ^
             " val text = TextIO.inputAll input before TextIO.closeIn input in Parse.Term [QUOTE text] end",
             "[statement]", 1)
  in
    "fn () => (HolbuildProbePoints.replay := NONE; HolbuildProbePoints.saved_ref := " ^
    "(case saved of SOME point => SOME point | NONE => " ^
    "let val statement = ([], " ^ statement_code ^ ") in " ^
    "SOME {statement = statement, path = \"\", goals = " ^ goals_code ^
    ", focus = " ^ Int.toString focus ^ ", application = \"\"} end))"
  end

fun stage_io ({source_stage, ...} : staged) f =
  if isSome source_stage then HolbuildCallSource.stage_io f else f ()

fun write_config policy ({stage, store, action, source_hash, analysis, ...} : staged) points
      ({probe_inputs, plumbing, probe_attempt, lease} : identity) =
  Actions.write_probe_config policy false action
    {probe_config = Path.concat (stage, Base.probe_config_file), probe_store = store,
     probe_points_dir = points, family = Actions.probe_family (#deps_key action) source_hash,
     scan_family = "", scan_started = "", source_hash = source_hash,
     probe_inputs = probe_inputs, plumbing = plumbing, depth = "", replay_until = NONE,
     boundaries = #boundaries analysis, termination_diagnostics = #termination_diagnostics analysis,
     probe_attempt = probe_attempt, lease = lease}

(* A script can read its own source even when the child runs only a part of it. *)
fun write_inputs ({root, stage, action, source, ...} : staged) =
  let val preload = Path.concat (stage, "holbuild-preload.sml")
  in
    Base.write_text (Path.concat (stage, Path.file (#source_file action))) source;
    Base.write_plain_preload (map (Base.theory_load_line root) (#loads action)) preload;
    preload
  end

fun with_slot ({cache, checkout, ...} : 'a kept) (action : Base.theory_action) =
  Checked.with_slot cache checkout {package = #package action, relative_path = #relative_path action}

fun replay_contexts slot record ({action, source, policy, analysis, ...} : staged) heap_key first_changed deps_output_key =
  Checked.replay_contexts slot record
    {action = action, source = source, first_changed = first_changed, deps_output_key = deps_output_key,
     heap_key = heap_key, declaration_ends = map #2 (#spans (#declarations analysis)),
     requested_timeouts = Setup.proof_timeouts policy}

fun from_contexts check ({module_store, with_sources, ...} : 'a kept) store family contexts run =
  let
    fun try_context (state : Checked.state) =
      let
        val {restored, deps_heap} = Actions.checked_context_ancestry (Actions.store_path store family) (#files state)
        val references = SOME (Checked.state_modules state) handle Base.Error _ => NONE
        val launched = ref false
        val sources = Checked.state_sources state
        fun unavailable error = if !launched then raise error else NONE
      in
        Option.map (fn refs =>
          with_sources sources (fn () =>
            HolbuildSavedPoint.with_pinned_modules check module_store (rev restored) refs (fn modules =>
              (launched := true;
               run {boundary = #boundary state, restored = restored, deps_heap = deps_heap, modules = modules,
                    sources = sources})))) references
        handle RestoreFailed => NONE
             | e as HolbuildCallSource.Unavailable => unavailable e
             | e as HolbuildSavedPoint.Unavailable _ => unavailable e
             | e as HolbuildFileLock.Error _ => unavailable e
      end
    fun first [] = NONE
      | first (state :: rest) =
          case try_context state of NONE => first rest | result => result
  in first contexts end

fun from_dependencies ({with_dependencies, ...} : 'a kept) run start =
  with_dependencies (fn {heap, modules, sources} =>
    case heap of
        NONE => start modules
      | SOME path =>
          run {boundary = 0, restored = Actions.saved_chain [] path, deps_heap = SOME path, modules = modules, sources = sources}
          handle RestoreFailed => start modules)

fun from_script_start modules = {boundary = 0, restored = [], deps_heap = NONE, modules = modules, sources = []}

fun to_locations check tc (staged as {stage, store, action, policy, source, source_hash, analysis, source_stage, ...} : staged) identity
      {directory, locations, placeholders, statement, save_points, before = requested_save, from_start, kept} launch =
  let
    val reusable_source = Actions.checkpoint_source_reusable policy action
    val save_before = if reusable_source andalso isSome source_stage then requested_save else NONE
    val {theorem_checkpoints, declaration_checkpoints, termination_diagnostics, declarations, ...} = analysis
    val _ = List.app (fn place =>
      case place of Request.End => ()
      | _ => if List.exists (fn (start, _) => start = location_limit source place) (#spans declarations)
             then () else raise Stale) locations
    val points = Path.concat (directory, "points")
    val _ = Base.ensure_dir points
    val _ = stage_io staged (fn () => write_config policy staged points identity)
    val setup = Path.concat (directory, "location.sml")
    val opened = opened_point (statement ())
    val arrival = "HolbuildCallEntry.replay_ready (HolbuildProbePoints.parents ())"
    val fork = "(" ^ arrival ^ "; HolbuildCallEntry.solve (" ^ opened ^ "))"
    fun solve before_state =
      case before_state of
          NONE => fork
        | SOME {statement_hash} =>
            let val digest = case statement_hash of NONE => "NONE" | SOME sha => "(SOME " ^ TC.sml_string sha ^ ")"
            in "(case location of HolbuildProbePoints.Before start => " ^
               "HolbuildCallEntry.solve (fn () => ((" ^ opened ^ ") (); " ^
               "HolbuildProbePoints.save_before start " ^ digest ^ "; " ^ arrival ^ "))" ^
               " | _ => " ^ fork ^ ")" end
    fun write_setup before_state = Base.write_text setup
      ("val _ = HolbuildProbePoints.install_replay {locations = [" ^
       String.concatWith ", " (map location_code locations) ^
       "], placeholders = " ^ Bool.toString placeholders ^ ", save_points = " ^ Bool.toString save_points ^ "} " ^
       "(fn location => fn saved => " ^ solve before_state ^ ") " ^
       "HolbuildCallEntry.finish_replay HolbuildCallEntry.unavailable_replay HolbuildCallEntry.refuse_replay;\n")
    val child_policy = Path.concat (stage, "holbuild-child-policy.sml")
    val start = Path.concat (stage, Base.script_start_file)
    val timeout = Path.concat (stage, "holbuild-tactic-timeout.txt")
    val generated = Path.concat (stage, Base.generated_script_file)
    fun run before_state {boundary, restored, deps_heap, modules, sources} =
      let
        val _ = check ()
        val _ = write_setup before_state
        val preload = stage_io staged (fn () =>
          let val preload = write_inputs staged
          in
            Base.write_text generated
              (Setup.instrumented_source NONE policy NONE true (SOME timeout) (#source_name action)
                 source boundary theorem_checkpoints declaration_checkpoints termination_diagnostics declarations);
            preload
          end)
        val restore =
          if null restored then "val _ = use " ^ TC.sml_string preload ^ ";\n"
          else ""
        val script = Path.concat (directory, "replay.sml")
        val _ = Base.write_text script
          ("val _ = use " ^ TC.sml_string child_policy ^ ";\n" ^ restore ^
           "val _ = HolbuildRuntime.use " ^ TC.sml_string start ^ ";\n" ^
           "val _ = HolbuildProbePoints.replay_ended ();\n")
      in launch {chain = rev restored, script = script, setup = setup, points = points,
                 restored = restored, deps_heap = deps_heap, modules = modules,
                 sources = case source_stage of
                     NONE => sources | SOME source => HolbuildCallSource.add source sources} end
    fun start modules =
      if from_start then run save_before (from_script_start modules)
      else raise NoState "no saved state is usable before the requested place"
    fun from_kept (kept as {heap_key, accepted, parents_match, ...}) =
      let
        fun replay slot (record : Checked.record) deps_output_key =
          let
            fun same_action (state : Checked.state) =
              case #context_use state of
                  Checked.LocationOnly {input_key, ...} => input_key = #input_key action
                | _ => true
            val contexts = List.filter (fn state => same_action state andalso parents_match (#parents state))
              (replay_contexts slot record staged heap_key (location_limit source (hd locations)) deps_output_key)
            fun restore before_state states =
              from_contexts check kept store (#family record) states
                (fn from => TC.time_phase "call-replay-context" (fn () => run before_state from))
          in
            case requested_save of
                NONE => restore NONE contexts
              | SOME _ =>
                  let val (portable, other) = List.partition (fn state =>
                    case #context_use state of Checked.Portable _ => true | _ => false) contexts
                  in
                    case restore save_before portable of
                        SOME result => SOME result
                      | NONE =>
                          (* An uncertified state is only for replay with the original action inputs. *)
                          restore NONE (List.filter (fn state =>
                            case #context_use state of
                                Checked.LocationOnly _ => true
                              | _ => false) other)
                  end
          end
        fun retained slot record = Option.mapPartial (replay slot record) (accepted record)
        fun from_deps () =
          from_dependencies kept (fn from => TC.time_phase "call-replay-deps" (fn () => run save_before from)) start
      in
        if placeholders orelse not reusable_source then from_deps ()
        else with_slot kept action (fn slot =>
          case Option.join (Checked.with_record slot (retained slot)) of
              SOME result => result
            | NONE => from_deps ())
      end
  in
    Storage.with_store_family_lease store (Actions.probe_family (#deps_key action) source_hash) (fn () =>
      case kept () of
          NONE => start []
        | SOME kept => from_kept kept)
  end

fun next_target contexts (rows : Checked.declaration list) =
  let
    val kept = foldl (fn (state : Checked.state, index) => Binarymap.insert (index, #boundary state, state))
                     (Binarymap.mkDict Int.compare) contexts
    fun choose _ [] = NONE
      | choose elapsed ((declaration : Checked.declaration) :: rest) =
          if not (#finished declaration) then NONE
          else
            case Binarymap.peek (kept, #boundary declaration) of
                SOME _ => choose 0 rest
              | NONE =>
                  (* A resumed proof reports only its suffix time. Count
                     enough fully timed work to justify a save even
                     if some of the preceding replay is untimed. *)
                  let val spent = elapsed + (if #timing_complete declaration then #elapsed_us declaration else 0)
                  in
                    if spent > 100000 then SOME declaration
                    else choose spent rest
                  end
  in choose 0 rows end

fun save_contexts check tc (staged as {stage, checkpoints, store, environment, action, policy, source, analysis, source_stage, ...} : staged)
      (identity : identity) (kept as {heap_key, accepted, parents_match, ...}) {from_start, oom_score, lease, use_context, retain} =
  let
    val {theorem_checkpoints, termination_diagnostics, declarations, ...} = analysis
    val base = TC.base_state tc
    val points = Path.concat (stage, "preparation-evidence")
    val evidence = Path.concat (points, "declarations")
    val timing = Path.concat (stage, "preparation-save-us")
    val timeout = Path.concat (stage, "holbuild-tactic-timeout.txt")
    val generated = Path.concat (stage, Base.generated_script_file)
    val start_script = Path.concat (stage, Base.script_start_file)
    val preload = stage_io staged (fn () =>
      let val preload = write_inputs staged
      in Base.ensure_dir points; write_config (Setup.without_probes policy) staged points identity; preload end)
    val _ = Base.ensure_dir checkpoints
    fun run_one slot (d : Checked.declaration) {boundary = before_byte, restored, deps_heap, modules = _, sources} =
      let
        val captured = case source_stage of
            NONE => sources | SOME source => HolbuildCallSource.add source sources
        val {start, boundary, ...} = d
        val save = Path.concat (checkpoints, "prepared-" ^ Int.toString boundary ^ ".save")
        val log = Path.concat (stage, "preparation-hol.log")
        val restored_ok = Path.concat (points, "restored")
        val _ = Base.remove_file evidence
        val _ = Base.remove_file timing
        val _ = Base.remove_file restored_ok
        val _ = stage_io staged (fn () => Base.write_text generated
              (Setup.instrumented_source NONE policy NONE false (SOME timeout) (#source_name action)
            (String.substring (source, 0, boundary)) before_byte
            (List.filter (fn cp => #boundary cp <= boundary) theorem_checkpoints) []
            (List.filter (fn t => #boundary t <= boundary) termination_diagnostics)
            {spans = List.filter (fn (_, stop) => stop <= boundary) (#spans declarations),
             line_pragmas = List.filter (fn {offset, ...} => offset <= boundary) (#line_pragmas declarations)} ^
           "\nval _ = HolbuildProbePoints.finish_declarations ();\n" ^
           "val _ = let val began = Time.now () in\n" ^
           "HolbuildCheckpointSaveRuntime.save_checkpoint {label = \"prepared_context\", default_share = false, " ^
           "path = " ^ TC.sml_string save ^ ", ok_text = \"holbuild-prepared-context-v1\\n\", " ^
           "depth = HolbuildRuntime.save_hierarchy_depth ()};\n" ^
           "HolbuildRuntime.write_lines " ^ TC.sml_string timing ^
           " [LargeInt.toString (Time.toMicroseconds (Time.- (Time.now (), began)))] end;\n"))
        val load_failure = "could not load checked state"
        fun run direct =
          let
            (* The heap with the dependencies, at byte 0, records no run. *)
            val validate = if before_byte = 0 then ""
                           else Actions.session_state_check load_failure (#probe_inputs identity) (#plumbing identity)
            val restore_files =
              if null restored orelse isSome direct andalso validate = "" then []
              else
                let val restore = Path.concat (stage, "holbuild-resume-point.sml")
                in
                  stage_io staged (fn () => Base.write_text restore
                    ((if isSome direct then "" else Actions.load_hierarchy_code load_failure restored) ^ validate ^
                    "val _ = TextIO.closeOut (TextIO.openOut " ^ TC.sml_string restored_ok ^ ");\n"));
                  [restore]
                end
            val argv = ["env"] @ environment @ [Base.statement_error_env ^ "=1"] @
              TC.theory_run_argv tc @ ["--noconfig", "--holstate", Option.getOpt (direct, base)] @
              restore_files @ [Path.concat (stage, "holbuild-child-policy.sml")] @
              (if null restored then [preload] else []) @ [start_script]
            fun launch run = HolbuildProcessGroup.run_shell_inheriting lease (TC.child_script [] oom_score stage argv run log NONE)
            val _ = HolbuildHolSharedCache.note_hol_start ()
            val status = HolbuildActionSandbox.launch argv launch (fn status => status)
          in
            if OS.Process.isSuccess status then true
            else
              let val message = Cache.child_log_detail log
              in
                if getOpt (Option.map (fn leaf => Actions.native_checkpoint_load_rejected leaf message) direct, false)
                then run NONE
                else if not (null restored) andalso not (Storage.file_exists restored_ok) andalso
                        String.isSubstring load_failure message
                then raise RestoreFailed
                else false
              end
          end
      in
        if not (run (Storage.direct_checkpoint_leaf base restored) andalso Storage.checkpoint_exists save) then
          (Base.warn "the preparation child did not complete a context save"; NONE)
        else
          let
            val parents = ref ([] : (string * string) list)
            fun remember (SOME at) fields =
                  if start = at then parents := map (fn text =>
                    case String.fields (fn c => c = #" ") text of
                        [name, hash] => (name, hash)
                      | _ => raise Stale) fields else ()
              | remember NONE _ = ()
            val rows = valOf (Base.read_declaration_timings evidence remember)
            val saved =
              {replay_us = foldl (fn (d : HolbuildStatus.declaration_timing, acc) => #elapsed_us d + acc) 0 rows,
               save_us = valOf (LargeInt.fromString (Base.read_text timing))}
          in
            if parents_match (!parents) andalso
               retain slot {declaration = d, path = save, restored = restored, deps_heap = deps_heap,
                            parents = !parents, sources = captured} saved
            then SOME saved else NONE
          end
      end
    fun prepare slot (record : Checked.record) completed deps_output_key =
      let
        val usable = Checked.context_modules_available store (#family record)
        val contexts = List.filter (fn context => use_context context andalso usable context)
          (replay_contexts slot record staged heap_key (size source) deps_output_key)
        fun run (declaration : Checked.declaration) =
          case from_contexts check kept store (#family record)
                 (List.filter (fn state => #boundary state <= #start declaration) contexts) (run_one slot declaration) of
              SOME result => result
            | NONE => from_dependencies kept (run_one slot declaration)
                (if from_start then run_one slot declaration o from_script_start else fn _ => NONE)
      in
        case next_target contexts (#declarations record) of
            NONE => End (if completed then Finished else Unused)
          | SOME declaration => Option.getOpt (Option.map Saved (run declaration), End Stopped)
      end
    fun step slot replayed saved completed =
      if completed andalso saved >= 3 * replayed then Finished
      else
        case Option.join (Checked.with_record slot (fn record =>
               Option.map (prepare slot record completed) (accepted record))) of
            SOME (Saved {replay_us, save_us}) => step slot (replayed + replay_us) (saved + save_us) true
          | SOME (End result) => result
          | NONE => Stopped
  in with_slot kept action (fn slot => step slot 0 0 false) end

end
