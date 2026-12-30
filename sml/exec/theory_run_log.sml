structure HolbuildTheoryRunLog :> sig
  type t
  type probe_callbacks = {point_saves : unit -> int, publish_handle : string -> unit,
                          publish_continuations : unit -> (int * string) list,
                          observe : bool -> string list -> (int * string) list -> int -> unit,
                          report_declaration_timings : unit -> unit}
  val create : {build_log : string, points_dir : string, refresh : unit -> unit,
                marked : bool, recording : bool, time_steps : bool, preparation_timing : bool,
                observes_checked : bool, needs_validation : bool, probe_attempt : string,
                source_hash : string, deps_key : string, probes : probe_callbacks} -> t
  val prepare : t -> {validated : bool} -> string list * string
  val failure_footer : t -> {validated : bool, preview : string option} -> string list * string
  val reserved_bytes : t -> unit -> Position.int
  val finish : t -> {checked : bool, validated : bool} -> unit
end =
struct

structure Base = HolbuildBuildExecBase
structure Storage = HolbuildBuildExecCheckpointStorage
structure Path = OS.Path

type probe_callbacks = {point_saves : unit -> int, publish_handle : string -> unit,
                        publish_continuations : unit -> (int * string) list,
                        observe : bool -> string list -> (int * string) list -> int -> unit,
                        report_declaration_timings : unit -> unit}
type t = {build_log : string, refresh : unit -> unit, marked : bool,
          recording : bool, time_steps : bool, preparation_timing : bool,
          observes_checked : bool, needs_validation : bool, probe_attempt : string,
          source_hash : string, deps_key : string, probes : probe_callbacks,
          handles_path : string, execution_path : string, probe_failure : string,
          accepted_executions : string option ref, prepared_footer : (string * int * string list) option ref}

fun create {build_log, points_dir, refresh, marked, recording, time_steps, preparation_timing,
            observes_checked, needs_validation, probe_attempt, source_hash, deps_key, probes} : t =
  {build_log = build_log, refresh = refresh, marked = marked, recording = recording,
   time_steps = time_steps, preparation_timing = preparation_timing, observes_checked = observes_checked,
   needs_validation = needs_validation, probe_attempt = probe_attempt, source_hash = source_hash,
   deps_key = deps_key, probes = probes,
   handles_path = Path.concat (points_dir, Base.probe_handles_file),
   execution_path = Path.concat (points_dir, Base.proof_executions_file),
   probe_failure = Path.concat (points_dir, Base.probe_failed_file),
   accepted_executions = ref NONE, prepared_footer = ref NONE}

fun read_executions ({marked, accepted_executions, execution_path, ...} : t) =
  if marked then Base.read_proof_executions execution_path
  else case !accepted_executions of
      SOME rows => rows
    | NONE =>
        let val rows = Base.read_proof_executions execution_path
        in accepted_executions := SOME rows; rows end
fun read_probe_handles ({handles_path, ...} : t) execution_block preview =
  let
    val overflow = Base.proof_log_footer_overflow
    val limit = Base.proof_log_footer_limit - size execution_block - size (Base.probe_block [])
    val _ = if limit < 0 then raise Base.Error overflow else ()
    val handles = Base.read_probe_sidecar handles_path limit overflow
  in
    Base.probe_handles
      (handles ^ getOpt (Option.map (fn path => Base.read_probe_sidecar path (limit - size handles) overflow) preview, ""))
  end
fun offers_places ({needs_validation, ...} : t) validated = validated orelse not needs_validation
fun failure_footer (log as {marked, probe_attempt, ...} : t) {validated, preview} =
  let val executions = read_executions log
  in
    (if marked andalso offers_places log validated
     then read_probe_handles log (Base.proof_execution_block probe_attempt executions) preview else [],
     executions)
  end
fun prepare (log as {marked, recording, prepared_footer, handles_path, execution_path,
                     probe_failure, probe_attempt, probes = {point_saves, publish_handle, observe, ...}, ...} : t)
            {validated} =
  if not marked then ([], if recording then read_executions log else "")
  else if not (offers_places log validated) then ([], "")
  else if isSome (!prepared_footer) then ([], "")
  else
    let
      val saves = point_saves ()
      fun prepare () =
        let
          val _ = if Storage.file_exists probe_failure
                  then raise Base.Error "the build could not record or save a probe point" else ()
          val executions = read_executions log
          val execution_block = Base.proof_execution_block probe_attempt executions
          val handles =
            (let val handles = read_probe_handles log execution_block NONE
             in List.app publish_handle handles;
                handles end
             handle e => raise Base.Error ("could not store probe points: " ^ General.exnMessage e))
        in (handles, executions, execution_block ^ Base.probe_block handles) end
      val (handles, executions, footer) = prepare () handle e => (observe false [] [] saves; raise e)
    in
      Base.remove_file handles_path;
      Base.remove_file execution_path;
      prepared_footer := SOME (footer, saves, handles);
      (handles, executions)
    end
  handle e => (Base.probe_storage_failed := true; raise e)
fun append_footer ({build_log, refresh, ...} : t) footer =
  let val out = TextIO.openAppend build_log
  in
    (HolbuildBoundedOutput.text (out, footer)
     handle e => ((TextIO.closeOut out handle _ => ()); raise e));
    TextIO.closeOut out;
    refresh ()
  end
fun finish (log as {marked, time_steps, observes_checked, preparation_timing, probe_attempt, prepared_footer,
                    source_hash, deps_key, probes = {observe, point_saves, publish_continuations,
                                                      report_declaration_timings, ...}, ...} : t)
           {checked, validated} =
  if marked then
    (ignore (prepare log {validated = validated});
     Option.app (fn (footer, saves, handles) =>
       (observe checked handles [] saves;
        append_footer log footer;
        Base.proof_source := SOME (source_hash, deps_key))) (!prepared_footer))
  else
    (if time_steps then
       let val executions = read_executions log
       in if executions = "" andalso probe_attempt = "" then ()
          else append_footer log (Base.proof_execution_block probe_attempt executions) end
     else ();
     if observes_checked andalso checked andalso offers_places log validated then
       let
         val saves = point_saves ()
         val continuations = publish_continuations ()
       in observe checked [] continuations saves end
       handle IO.Io _ => () | OS.SysErr _ => () | Base.Error msg => Base.warn msg
            | HolbuildFileLock.Error msg => Base.warn msg
     else if preparation_timing andalso checked then report_declaration_timings ()
     else ())

fun reserved_bytes ({marked, prepared_footer, execution_path, handles_path, probe_attempt, ...} : t) () =
  if not marked then 0
  else case !prepared_footer of
           SOME (footer, _, _) => Position.fromInt (size footer)
         | NONE =>
             let
               val executions = Storage.file_size execution_path
               (* Resolving rollbacks can add one byte per execution row;
                  resolving a reported failure also removes its longer edit row. *)
               val expansion = executions div Position.fromInt (size "holbuild proof-execution\t")
               val markers = size (Base.proof_execution_block probe_attempt "" ^ Base.probe_block [])
             in Position.min (Position.fromInt Base.proof_log_footer_limit,
                  Storage.file_size handles_path + executions + expansion + Position.fromInt markers)
             end

end
