structure HolbuildTheoryRunReport :> sig
  type t
  datatype verdict_state = AwaitingVerdict | PassingVerdict
                         | FailingVerdict of HolbuildBuildExecWorkerInputs.action_failure
  val create : {emit : string -> unit, tc : HolbuildToolchain.t,
                first_changed : int option, marked : bool,
                check_runtime_module : (string -> string list -> unit) -> unit} -> t
  val event : (string -> unit) -> string -> string list -> unit
  val failure_event : (string -> unit) -> string -> string -> string list -> string option -> unit
  val kind : HolbuildBuildExecWorkerInputs.action_failure -> string
  val restore_counts : unit -> (string * LargeInt.int) list
  val timings_field : (string * LargeInt.int) list -> string
  val send : t -> string -> string list -> unit
  val loaded : t -> string -> unit
  val observe : t -> HolbuildBuildExecTheoryCache.child_observation ref -> unit
  val child : t -> HolbuildBuildExecTheoryCache.child_observation
  val metric : t -> string -> LargeInt.int -> unit
  val fallback : t -> Time.time -> LargeInt.int -> string -> unit
  val use_log : t -> string -> unit
  val name_source : t -> string -> string -> unit
  val note_proof_failure : t -> HolbuildStatus.proof_failure option -> unit
  val attempt_verdict : t -> (unit -> unit) -> HolbuildBuildExecTheoryActions.verdict_event ->
    HolbuildBuildExecWorkerInputs.action_failure option -> string -> HolbuildStatus.scan_summary option -> unit
  val recorded_verdict : t -> (unit -> unit) -> HolbuildBuildExecWorkerInputs.action_failure option ->
    string -> HolbuildStatus.scan_summary option -> unit
  val cached_verdict : t -> (unit -> unit) -> unit
  val pipelined_verdict : t -> (unit -> unit) -> string -> (unit -> unit) -> LargeInt.int
  val verdict : t -> verdict_state
  val start_export : t -> unit
  val export_ms : t -> LargeInt.int -> LargeInt.int option
  val outputs : Time.time -> string -> {sml_path : string, data_path : string, sig_path : string} ->
    (string -> {thy : string, hash : string} list) -> string -> LargeInt.int option -> string list
  val failed : t -> (unit -> unit) -> HolbuildBuildExecWorkerInputs.action_failure -> string ->
    string list -> HolbuildStatus.scan_summary option -> int
end =
struct
  structure Wire = HolbuildMachineOutput
  structure Status = HolbuildStatus
  structure Base = HolbuildBuildExecBase
  structure Cache = HolbuildBuildExecTheoryCache
  structure Storage = HolbuildBuildExecCheckpointStorage
  structure Actions = HolbuildBuildExecTheoryActions
  structure Failure = HolbuildBuildExecWorkerInputs
  structure Diagnostics = HolbuildBuildExecWorkerDiagnostics

  fun event emit kind fields = emit (Wire.object (Status.json_string_field "type" kind :: fields))
  fun failure_fields classification detail missing memory_cause =
      [Status.json_string_field "kind" classification,
       Status.json_string_field "detail" detail,
       Wire.field "missing" (Wire.array (map Wire.string missing)),
       Wire.field "memory_cause" (Wire.nullable Wire.string memory_cause)]
  fun failure_event emit classification detail missing cause =
    event emit "failed" (failure_fields classification detail missing cause)

  fun millis start = Time.toMilliseconds (Time.- (Time.now (), start))

  fun kind failure =
    case failure of
        Failure.ProofFailure => "proof"
      | Failure.ScriptFailure => "proof"
      | Failure.TacticTimeoutFailure => "tactic_timeout"
      | Failure.TimeoutFailure => "timeout"
      | Failure.MemoryFailure => "memory"
      | Failure.SpecRejected => "rejected"
      | Failure.DiskFailure => "disk"
      | Failure.PublishFailure => "publish"
      | _ => "infra"

  fun proof_time first_changed rows =
    let
      fun sum (line, total) =
        case String.fields (fn c => c = #"\t") line of
            ["holbuild proof-execution", _, last, start, finish, excluded, state] =>
              (case (Int.fromString last, LargeInt.fromString start, LargeInt.fromString finish, LargeInt.fromString excluded) of
                   (SOME last, SOME start, SOME finish, SOME excluded) =>
                     SOME (getOpt (total, 0) +
                       (if last > first_changed andalso (state = "finished" orelse state = "reported-failure")
                        then finish - start - excluded else 0))
                 | _ => total)
          | _ => total
    in List.foldl sum NONE rows end

  datatype verdict_state = AwaitingVerdict | PassingVerdict | FailingVerdict of Failure.action_failure

  type t =
    {emit : string -> unit, tc : HolbuildToolchain.t, first_changed : int option, marked : bool,
     check_runtime_module : (string -> string list -> unit) -> unit,
     lock : Mutex.mutex, notified : bool ref, observation : Cache.child_observation ref ref,
     verdict : verdict_state ref, proof_failure : Status.proof_failure option ref,
     export_start : Time.time option ref, metrics : (string * LargeInt.int) list ref,
     attempt_log : string option ref, proof_source : {file : string, deps : string} option ref}

  fun create {emit, tc, first_changed, marked, check_runtime_module} : t =
    {emit = emit, tc = tc, first_changed = first_changed, marked = marked, lock = Mutex.mutex (),
     check_runtime_module = check_runtime_module,
     notified = ref false, observation = ref (ref Cache.unstarted_child), verdict = ref AwaitingVerdict,
     proof_failure = ref NONE, export_start = ref NONE, metrics = ref [], attempt_log = ref NONE,
     proof_source = ref NONE}

  fun locked ({lock, ...} : t) f =
    (Mutex.lock lock; (f () before Mutex.unlock lock) handle e => (Mutex.unlock lock; raise e))

  fun send (report as {emit, ...} : t) kind fields = locked report (fn () => event emit kind fields)

  fun loaded (report as {emit, notified, ...} : t) heap_key = locked report (fn () =>
    if !notified then () else
      (event emit "deps_loaded" [Status.json_string_field "heap_key" heap_key]; notified := true))

  fun observe ({observation, ...} : t) child = observation := child
  fun child ({observation, ...} : t) = !(!observation)
  fun metric ({metrics, ...} : t) name value = metrics := (name, value) :: !metrics
  fun fallback ({metrics, ...} : t) started admission kind =
    metrics := Diagnostics.fallback_phases started admission kind @ !metrics
  fun use_log ({attempt_log, ...} : t) path = attempt_log := SOME path
  fun name_source ({marked, proof_source, ...} : t) file deps =
    if marked then proof_source := SOME {file = file, deps = deps} else ()
  fun note_proof_failure ({proof_failure, ...} : t) row = proof_failure := row
  fun verdict ({verdict, ...} : t) = !verdict
  fun start_export ({export_start, ...} : t) = export_start := SOME (Time.now ())
  fun export_ms ({export_start, ...} : t) hol_export =
    Option.map (fn start => hol_export + millis start) (!export_start)

  fun restore_counts () =
    List.mapPartial (fn (name, value) => if value > 0 then SOME (name, LargeInt.fromInt value) else NONE)
      [("rstdropn", !Actions.dropped_checkpoints), ("rstmodrejn", !Actions.rejected_heap_modules)]

  fun timings_field timings =
    Wire.field "timings" (Wire.object (map (fn (name, value) => Wire.field name (LargeInt.toString value)) timings))

  fun observed_phases report early path =
    let val {started, outcome, ...} = child report
    in
      if isSome started then Diagnostics.merge_phases (Diagnostics.hol_log_phases early path started (Option.map #ended outcome))
      else []
    end
  fun send_verdict (report as {emit, tc, first_changed, check_runtime_module, metrics, verdict, proof_failure, proof_source, ...} : t)
      run_id record_verdict phases handles rows failed detail scan =
    let
      val {started, launched_at, ...} = child report
      fun resume [] = NONE
        | resume (("resdepsn", _) :: _) = SOME "deps"
        | resume (("resfpn", _) :: _) = SOME "failed_prefix"
        | resume (("resctxn", _) :: _) = SOME "context"
        | resume (_ :: rest) = resume rest
      fun phase name = Option.map #2 (List.find (fn (n, _) => n = name) phases)
      val resumed = Option.mapPartial (fn _ => resume (!Actions.resume_steps)) started
      val proof_us = proof_time 0 rows
      val required_us = proof_time (getOpt (first_changed, 0)) rows
      val required_ms =
        if isSome started then SOME (getOpt (required_us, 0) div 1000) else NONE
      val resumes = if isSome started then !Actions.resume_steps else []
      val failure = Option.map kind failed
      val failure_kind =
        if failure <> SOME "proof" then NONE
        else if isSome scan then SOME "proof_failure"
        else SOME (Status.local_failure_kind {tactic_timed_out = false, message = detail})
      val timings = Diagnostics.merge_phases
        (phases @ resumes @ !metrics @ restore_counts ())
      val run_fields = if run_id = "" then [] else
        Status.json_string_field "run_id" run_id ::
          (if isSome (Base.session_checkpoints ()) then
             [Status.json_string_field "execution_rows" (String.concat (map (fn row => row ^ "\n") rows)),
              Status.json_string_field "toolchain_exact" (Base.exact_toolchain_key tc)]
           else [])
    in
      if isSome started then check_runtime_module (send report) else ();
      record_verdict ();
      locked report (fn () => emit (Status.with_note_limit (fn room =>
        Wire.object ([Status.json_string_field "type" "verdict",
          Status.json_bool_field "ok" (not (isSome failed)),
         Wire.field "failure" (Wire.nullable Wire.string failure),
         Status.json_string_field "detail" detail,
         Wire.field "probe_points" (Wire.array (map Wire.string handles)),
         Wire.field "proof_source" (Wire.nullable (fn {file, deps} => Wire.object
           [Status.json_string_field "file" file, Status.json_string_field "deps" deps]) (!proof_source)),
         Wire.field "proof_exec_us" (Wire.nullable LargeInt.toString proof_us),
         Wire.field "hol_start_ms" (Wire.nullable LargeInt.toString (phase "holload")),
         Wire.field "hol_started_at_ms" (Wire.nullable LargeInt.toString launched_at),
         Wire.field "replay_ms" (Wire.nullable LargeInt.toString (phase "holreplay")),
         Wire.field "required_steps_ms" (Wire.nullable LargeInt.toString required_ms),
         Wire.field "resume_kind" (Wire.nullable Wire.string resumed),
         timings_field timings]
         @ run_fields
         @ Status.json_optional_string_field "failure_kind" failure_kind
         @ (case (failed, !proof_failure) of
                (SOME Failure.ProofFailure, SOME row) =>
                  [Wire.field "proof_failure" (Wire.object (Status.scan_failure_with_notes room row))]
              | _ => [])
         @ Status.scan_summary_with_notes room
             (Option.map (Status.limit_scan_summary (Base.fleet_scan_row_limit true 0 0)) scan)))));
      verdict := (case failed of NONE => PassingVerdict | SOME cause => FailingVerdict cause)
    end

  fun attempt_verdict report record ({log, run_id, executions, handles, ...} : Actions.verdict_event) failure detail scan =
    send_verdict report run_id record (observed_phases report true log) handles
      (String.tokens (fn c => c = #"\n") executions) failure detail scan

  fun recorded_verdict (report as {attempt_log, ...} : t) record failure detail scan =
    let
      val log = if isSome (#started (child report)) then !attempt_log else NONE
      val text = getOpt (Option.map (fn path => Base.read_text path handle IO.Io _ => "") log, "")
      val (run_id, rows) = getOpt (Base.proof_execution_run text, ("", []))
    in
      send_verdict report run_id record (getOpt (Option.map (observed_phases report false) log, []))
        (getOpt (Base.probe_handle_block text, [])) rows failure detail scan
    end

  fun cached_verdict report record = send_verdict report "" record [] [] [] NONE "" NONE

  fun pipelined_verdict report record log before_verdict =
    let
      val phases = observed_phases report false log
      val export = getOpt (Option.map #2 (List.find (fn (name, _) => name = "holexport") phases), 0)
      val _ = before_verdict ()
      val (run_id, rows) = getOpt (Base.proof_execution_run (Base.read_text log), ("", []))
      val _ = send_verdict report run_id record phases [] rows NONE "" NONE
      val _ = start_export report
    in export end

  fun outputs start key {sml_path, data_path, sig_path = _} verify manifest export_ms =
    let
      val binding = Cache.cutoff_binding manifest
      val {sig_hash, sml_hash, ...} = Cache.cache_manifest_blobs_from_lines key (Cache.cache_manifest_lines manifest)
      val parents = verify data_path
      val suffix = Cache.render_cutoff_fields
        {dat_digest = Storage.written_dat_hash data_path (Base.read_text sml_path),
         sig_sha256 = sig_hash, sml_sha256 = sml_hash, dat_parents = parents}
      val peak = getOpt (Diagnostics.children_peak_rss_mb (), 0)
    in
      [Status.json_string_field "input_key" key,
       Status.json_string_field "manifest_sha256" (HolbuildHash.string_sha256 manifest),
       Wire.field "wall_ms" (LargeInt.toString (millis start)),
       Status.json_int_field "peak_rss_mb" peak,
       Wire.field "export_ms" (Wire.nullable LargeInt.toString export_ms),
       Wire.field "cutoff" (binding ^ String.translate (fn #"\n" => "" | c => String.str c) suffix)]
    end

  fun failed (report as {emit, proof_failure, ...} : t) record failure detail missing scan =
    let
      val code = Failure.failure_exit_code failure
      val _ =
        if verdict report = AwaitingVerdict andalso (code = 1 orelse code = 2) then
          recorded_verdict report record (SOME failure) detail scan
        else ()
    in
      (case (failure, !proof_failure) of
           (Failure.ProofFailure, SOME (row as {notes = _ :: _, ...})) =>
             let
               val base = Status.json_string_field "type" "failed" ::
                 failure_fields (kind failure) detail missing (!Diagnostics.memory_cause)
               val plain = Wire.object base
               val bare = Status.scan_failure_fields row
               val prefix = Wire.field "proof_failure" (Wire.object bare)
               val room = ref (67108864 - size plain - size prefix - 2)
               val fields = Status.scan_failure_with_notes room row
             in
               if fields = bare then emit plain
               else emit (Wire.object (base @ [Wire.field "proof_failure" (Wire.object fields)]))
             end
         | _ => failure_event emit (kind failure) detail missing (!Diagnostics.memory_cause));
      code
    end
end
