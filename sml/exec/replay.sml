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
     source : string, source_hash : string, analysis : analysis}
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
     with_dependencies : ({heap : string option, modules : string list} -> 'a) -> 'a}
  type launch =
    {chain : string list, script : string, setup : string, points : string,
     restored : string list, deps_heap : string option, modules : string list}
  (* [statement] names the file with the goal before a declaration.
     [save_points] keeps the states of the points on the way. [may_save] says
     whether the record the replay starts from, or NONE at the script's
     beginning, allows [save_before]. *)
  val to_locations : (unit -> unit) -> HolbuildToolchain.t -> staged -> identity ->
    {directory : string, locations : HolbuildCallRequest.location list, placeholders : bool,
     statement : unit -> string option, save_points : bool,
     save_before : {statement_hash : string option} option,
     may_save : HolbuildBuildExecSharedCheckpoints.Checked.record option -> bool, from_start : bool,
     kept : unit -> 'a kept option} ->
    (launch -> 'a) -> 'a
  (* The point line HOL last wrote for a replay in this directory. *)
  val last_point : string -> string
  type saved = {replay_us : LargeInt.int, save_us : LargeInt.int}
  datatype preparation = Finished | Unused | Stopped
  (* Saves the contexts an accepted check left out, until the saves have taken
     three times as long as the replays. *)
  val save_contexts : (unit -> unit) -> HolbuildToolchain.t -> staged -> identity -> saved option kept ->
    {from_start : bool, oom_score : int option, lease : Posix.IO.file_desc option,
     retain : HolbuildBuildExecSharedCheckpoints.Checked.slot ->
       {declaration : HolbuildBuildExecSharedCheckpoints.Checked.declaration, path : string,
        restored : string list, deps_heap : string option, parents : (string * string) list} -> saved -> bool} ->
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
   source : string, source_hash : string, analysis : analysis}
type identity = {probe_inputs : string, plumbing : string list, probe_attempt : string, lease : string}
type 'a kept =
  {cache : string, checkout : string option, heap_key : string, module_store : string option,
   parents_match : (string * string) list -> bool, accepted : Checked.record -> string option,
   with_dependencies : ({heap : string option, modules : string list} -> 'a) -> 'a}
type launch =
  {chain : string list, script : string, setup : string, points : string,
   restored : string list, deps_heap : string option, modules : string list}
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
            ("Parse.Term [QUOTE (HolbuildRuntime.read_text " ^ TC.sml_string path ^ ")]",
             "[statement]", 1)
  in
    "fn () => (HolbuildProbePoints.replay := NONE; HolbuildProbePoints.saved_ref := " ^
    "(case saved of SOME point => SOME point | NONE => " ^
    "let val statement = ([], " ^ statement_code ^ ") in " ^
    "SOME {statement = statement, path = \"\", goals = " ^ goals_code ^
    ", focus = " ^ Int.toString focus ^ ", application = \"\"} end))"
  end

fun write_config policy ({stage, store, action, source_hash, analysis, ...} : staged) points
      ({probe_inputs, plumbing, probe_attempt, lease} : identity) =
  Actions.write_probe_config policy false action
    {input_key = #input_key action, probe_config = Path.concat (stage, Base.probe_config_file), probe_store = store,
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

fun from_contexts check ({module_store, ...} : 'a kept) store family contexts run =
  let
    fun try_context (state : Checked.state) =
      let
        val {restored, deps_heap} = Actions.checked_context_ancestry (Actions.store_path store family) (#files state)
        val references = SOME (Checked.state_modules state) handle Base.Error _ => NONE
        val launched = ref false
        fun unavailable error = if !launched then raise error else NONE
      in
        Option.map (fn refs =>
          HolbuildSavedPoint.with_pinned_modules check module_store (rev restored) refs (fn modules =>
            (launched := true;
             run {boundary = #boundary state, restored = restored, deps_heap = deps_heap, modules = modules}))) references
        handle RestoreFailed => NONE
             | e as HolbuildSavedPoint.Unavailable _ => unavailable e
             | e as HolbuildFileLock.Error _ => unavailable e
      end
    fun first [] = NONE
      | first (state :: rest) =
          case try_context state of NONE => first rest | result => result
  in first contexts end

fun from_dependencies ({with_dependencies, ...} : 'a kept) run start =
  with_dependencies (fn {heap, modules} =>
    case heap of
        NONE => start modules
      | SOME path =>
          run {boundary = 0, restored = Actions.saved_chain [] path, deps_heap = SOME path, modules = modules}
          handle RestoreFailed => start modules)

fun from_script_start modules = {boundary = 0, restored = [], deps_heap = NONE, modules = modules}

fun points_in directory = Path.concat (directory, "points")

fun last_point directory =
  let
    val (fd, info) = HolbuildFileUtil.open_regular_fd (Path.concat (points_in directory, Base.probe_handles_file))
    fun ending_at stop later =
      let
        val start = Position.max (0, stop - 65536)
        val _ = Posix.IO.lseek (fd, start, Posix.IO.SEEK_SET)
        val chunk = Byte.bytesToString (Posix.IO.readVec (fd, Position.toInt (stop - start)))
        val (earlier, text) = Substring.splitr (fn c => c <> #"\n") (Substring.full chunk)
        val parts = text :: later
      in
        if start = 0 orelse not (Substring.isEmpty earlier) then Substring.concat parts else ending_at start parts
      end
  in
    (ending_at (Posix.FileSys.ST.size info - 1) [] before Posix.IO.close fd)
    handle e => ((Posix.IO.close fd handle OS.SysErr _ => ()); raise e)
  end

fun to_locations check tc (staged as {stage, store, action, policy, source, source_hash, analysis, ...} : staged) identity
      {directory, locations, placeholders, statement, save_points, save_before, may_save, from_start, kept} launch =
  let
    val {theorem_checkpoints, declaration_checkpoints, termination_diagnostics, declarations, ...} = analysis
    val _ = List.app (fn place =>
      case place of Request.End => ()
      | _ => if List.exists (fn (start, _) => start = location_limit source place) (#spans declarations)
             then () else raise Stale) locations
    val points = points_in directory
    val _ = write_config policy staged points identity
    val setup = Path.concat (directory, "location.sml")
    val opened = opened_point (statement ())
    val ready = "HolbuildCallEntry.replay_ready (HolbuildProbePoints.parents ())"
    fun save_code NONE = "NONE"
      | save_code (SOME {statement_hash}) =
          let fun bound text = "(SOME " ^ TC.sml_string text ^ ")"
          in
            case locations of
                [place as Request.Visit {declaration, ...}] =>
                  "(SOME (HolbuildProbePoints.save_before " ^ Int.toString declaration ^ " " ^
                  bound (location_code place) ^ "))"
              | _ =>
                  "(case location of HolbuildProbePoints.Before start => SOME (HolbuildProbePoints.save_before start " ^
                  getOpt (Option.map bound statement_hash, "NONE") ^ ") | _ => NONE)"
          end
    fun write_setup before_save = Base.write_text setup
      ("val _ = HolbuildProbePoints.install_replay {locations = [" ^
       String.concatWith ", " (map location_code locations) ^
       "], placeholders = " ^ Bool.toString placeholders ^ ", save_points = " ^ Bool.toString save_points ^ "} " ^
       "(fn location => fn saved => (" ^ ready ^ "; HolbuildCallEntry.solve (" ^ opened ^ ") " ^
       save_code before_save ^ ")) " ^
       "HolbuildCallEntry.finish_replay HolbuildCallEntry.unavailable_replay HolbuildCallEntry.refuse_replay;\n")
    val start = Path.concat (stage, Base.script_start_file)
    val timeout = Path.concat (stage, "holbuild-tactic-timeout.txt")
    val generated = Path.concat (stage, Base.generated_script_file)
    fun run before_save {boundary, restored, deps_heap, modules} =
      let
        val _ = check ()
        val _ = write_setup before_save
        val _ = Base.ensure_dir points
        val preload = write_inputs staged
        val _ = Base.write_text generated
          (Setup.instrumented_source tc NONE policy NONE {share_failed_prefix = true, restored = not (null restored)} (SOME timeout) (#source_name action)
             source boundary theorem_checkpoints declaration_checkpoints termination_diagnostics declarations true)
        val restore =
          if null restored then "val _ = use " ^ TC.sml_string preload ^ ";\n"
          else ""
        val script = Path.concat (directory, "replay.sml")
        val resumed = not (null restored)
        val use_policy = if resumed then "HolbuildRuntime.use " else "use "
        val _ = Base.write_text script
          ("val _ = " ^ use_policy ^ TC.sml_string (Base.child_policy_path stage resumed) ^ ";\n" ^ restore ^
           "val _ = HolbuildRuntime.use " ^ TC.sml_string start ^ ";\n" ^
           "val _ = HolbuildProbePoints.replay_ended ();\n")
      in
        launch {chain = rev restored, script = script, setup = setup, points = points,
                restored = restored, deps_heap = deps_heap, modules = modules}
        handle RestoreFailed => (HolbuildRemoveTree.remove_untrusted_strict points; raise RestoreFailed)
      end
    fun saved_from record = if may_save record then save_before else NONE
    fun start before_save modules =
      if from_start then run (if isSome before_save then before_save else saved_from NONE) (from_script_start modules)
      else raise NoState "no saved state is usable before the requested place"
    fun from_kept (kept as {heap_key, accepted, parents_match, ...}) =
      let
        fun retained slot (record : Checked.record) =
          let
            val before_save = saved_from (SOME record)
            val result = Option.mapPartial (fn deps_output_key =>
              from_contexts check kept store (#family record)
                (List.filter (parents_match o #parents)
                  (replay_contexts slot record staged heap_key (location_limit source (hd locations)) deps_output_key))
                (fn from => TC.time_phase "call-replay-context" (fn () => run before_save from)))
              (accepted record)
          in (result, before_save) end
        fun from_deps before_save =
          from_dependencies kept (fn from => TC.time_phase "call-replay-deps" (fn () => run before_save from)) (start before_save)
      in
        if placeholders then from_deps NONE
        else with_slot kept action (fn slot =>
          case Checked.with_record slot (retained slot) of
              SOME (SOME result, _) => result
            | SOME (NONE, before_save) => from_deps before_save
            | NONE => from_deps NONE)
      end
  in
    Storage.with_store_family_lease store (Actions.probe_family (#deps_key action) source_hash) (fn () =>
      case kept () of
          NONE => start NONE []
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

fun save_contexts check tc (staged as {stage, checkpoints, store, environment, action, policy, source, analysis, ...} : staged)
      (identity : identity) (kept as {heap_key, accepted, parents_match, ...}) {from_start, oom_score, lease, retain} =
  let
    val {theorem_checkpoints, termination_diagnostics, declarations, ...} = analysis
    val base = TC.base_state tc
    val points = Path.concat (stage, "preparation-evidence")
    val evidence = Path.concat (points, "declarations")
    val timing = Path.concat (stage, "preparation-save-us")
    val timeout = Path.concat (stage, "holbuild-tactic-timeout.txt")
    val generated = Path.concat (stage, Base.generated_script_file)
    val start_script = Path.concat (stage, Base.script_start_file)
    val preload = write_inputs staged
    val _ = Base.ensure_dir points
    val _ = Base.ensure_dir checkpoints
    val _ = write_config (Setup.without_probes policy) staged points identity
    fun run_one slot (d : Checked.declaration) {boundary = before_byte, restored, deps_heap, modules = _} =
      let
        val {start, boundary, ...} = d
        val save = Path.concat (checkpoints, "prepared-" ^ Int.toString boundary ^ ".save")
        val log = Path.concat (stage, "preparation-hol.log")
        val restored_ok = Path.concat (points, "restored")
        val _ = Base.remove_file evidence
        val _ = Base.remove_file timing
        val _ = Base.remove_file restored_ok
        (* A prepared declaration state can precede the first theorem, or be
           used by a later run that asks for proof steps. Bind the proof
           runtime before that state can contain project opens. *)
        val runtime = if before_byte = 0 then HolbuildProofRuntimeModule.proof_runtime_prelude tc else ""
        val _ = Base.write_text generated
              (runtime ^ Setup.instrumented_source tc NONE policy NONE {share_failed_prefix = false, restored = not (null restored)} (SOME timeout) (#source_name action)
            (String.substring (source, 0, boundary)) before_byte
            (List.filter (fn cp => #boundary cp <= boundary) theorem_checkpoints) []
            (List.filter (fn t => #boundary t <= boundary) termination_diagnostics)
            {spans = List.filter (fn (_, stop) => stop <= boundary) (#spans declarations), names = [],
             line_pragmas = List.filter (fn {offset, ...} => offset <= boundary) (#line_pragmas declarations)} true ^
           "\nval _ = HolbuildProbePoints.finish_declarations ();\n" ^
           "val _ = HolbuildCheckpointSaveRuntime.save_prepared_context " ^
           TC.sml_string save ^ " " ^ TC.sml_string timing ^ ";\n")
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
                  Base.write_text restore
                    ((if isSome direct then "" else Actions.load_hierarchy_code load_failure restored) ^ validate ^
                    "val _ = HolbuildRuntime.write_text " ^ TC.sml_string restored_ok ^ " \"\";\n");
                  [restore]
                end
            val argv = ["env"] @ environment @ [Base.statement_error_env ^ "=1"] @
              TC.theory_run_argv tc @ ["--noconfig", "--holstate", Option.getOpt (direct, base)] @
              restore_files @ [Base.child_policy_path stage (not (null restored))] @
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
                            parents = !parents} saved
            then SOME saved else NONE
          end
      end
    fun prepare slot (record : Checked.record) completed deps_output_key =
      let
        val contexts = List.filter (Checked.context_modules_available store (#family record))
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
