val root = valOf (OS.Process.getEnv "HOLBUILD_ROOT");
fun load file = use (OS.Path.concat (root, "sml/" ^ file));
val _ = List.app load ["bounded_output.sml", "holbuild_runtime.sml", "sha256.sml", "checkpoint_save_runtime.sml"];

val clock = ref Time.zeroTime;
structure Time =
struct
  open Time
  fun now () = !clock
end;
structure HolbuildCheckpointSaveRuntime =
struct
  open HolbuildCheckpointSaveRuntime
  fun save_context_checkpoint _ = clock := Time.fromMicroseconds 1011
  fun save_checkpoint {label = _, default_share = _, path, ok_text = _, depth = _} =
    let val out = TextIO.openOut path
        val _ = TextIO.output (out, "partial state")
        val _ = TextIO.closeOut out
    in Posix.Process.kill (Posix.Process.K_PROC (Posix.ProcEnv.getpid ()), Posix.Signal.kill) end
end;
val parent_reads = ref 0;
structure Theory =
struct
  open Theory
  fun parents name = (parent_reads := !parent_reads + 1; Theory.parents name)
end;
datatype preloaded_layout = rows | columns | read_parents | write_parents | mark_script_end;
val _ = List.app load ["probe_points_runtime.sml", "diagnostic_limits.sml", "proof_ir_types.sml",
                       "tactic_compat_runtime.sml", "proof_runtime.sml"];

val _ = Theory.new_theory "declarationTiming";
val recording_config : HolbuildProbePoints.config =
  {points_dir = ".", generations_dir = ".", family = "", scan_family = "", scan_started = "", file_hash = "", source_name_key = "",
   capture_probes = true, deps_key = "", runtime = "", generation = "", action = "", attempt = "", lease = "", proof_timeout = "none",
   heavy_tactic_timeout = "none", standalone_failed_prefix_depth = NONE,
   declaration_limit = 256, replay_until = NONE, tactic_spans = Binarymap.mkDict Int.compare};
val _ = HolbuildProbePoints.config_ref := SOME recording_config;
val _ = HolbuildProbePoints.begin_declaration 10 20;
val _ = HolbuildProofRuntime.checkpoint_enabled_ref := true;
val _ = HolbuildProofRuntime.context_checkpoints_ref := true;
val _ = HolbuildProofRuntime.begin_theorem ("theorem", "test", 10, "", "context.save", "", "", "", []);
val _ = clock := Time.fromMicroseconds 11;
val _ = HolbuildProofRuntime.finish_theorem_declaration ();
val _ = if !clock = Time.fromMicroseconds 1011 then () else raise Fail "the theorem did not save its context";
val _ = clock := Time.fromMicroseconds 1030;
val before_end = !parent_reads;
val _ = HolbuildProbePoints.end_declaration ();
val _ =
  if !parent_reads = before_end + 1 then ()
  else raise Fail "the completed declaration did not read its parents once";

fun evidence () =
  let val input = TextIO.openIn "declarations"
  in TextIO.inputAll input before TextIO.closeIn input end;
val elapsed = "declaration\t10\t20\t30\ttrue\n";
val _ =
  if String.isPrefix elapsed (evidence ()) then ()
  else raise Fail "declaration timing includes time spent saving a checkpoint";

val expected_parents = map (fn name => name ^ " " ^ Theory.hash name) (Theory.parents "-");
val before_finish = !parent_reads;
fun report_parents parent_rows =
  if parent_rows = expected_parents then () else raise Fail "incorrect verdict parents";
val report_order = ref ([] : string list);
val _ = HolbuildProbePoints.finish_edit_declarations
  (fn parent_rows => (report_parents parent_rows; report_order := "report" :: !report_order))
  (fn () =>
    if !report_order = ["report"] andalso not (String.isSuffix "complete\n" (evidence ())) then
      report_order := "clock" :: !report_order
    else raise Fail "script end was marked outside the verdict evidence boundary");
val finished_evidence = evidence ();
val _ = HolbuildProbePoints.finish_declarations ();
val _ =
  if !report_order = ["clock", "report"] andalso !parent_reads = before_finish + 1 andalso
     finished_evidence = elapsed ^ String.concatWith "\t" ("parents" :: "10" :: expected_parents) ^ "\n" ^
       String.concatWith "\t" ("final-parents" :: expected_parents) ^ "\ncomplete\n" andalso
     evidence () = finished_evidence
  then ()
  else raise Fail "the passing verdict and final declaration record did not share one parent read";

val _ = HolbuildProbePoints.load NONE;
val _ = HolbuildProbePoints.config_ref := SOME recording_config;
val _ = OS.FileSys.remove "declarations";
val _ = List.app (fn start => (HolbuildProbePoints.begin_declaration start (start + 1);
                              HolbuildProbePoints.end_declaration ())) (List.tabulate (20, fn n => 30 + 2 * n));
val incomplete = evidence ();
val reported = ref false;
val _ = HolbuildProbePoints.finish_edit_declarations
  (fn parent_rows => (report_parents parent_rows; reported := true)) (fn () => ());
val _ =
  if size incomplete <= 256 andalso not (String.isSuffix "complete\n" incomplete) andalso
     evidence () = incomplete andalso !reported then ()
  else raise Fail "declaration evidence continued past its byte limit";

val goal = ([], boolSyntax.T);
val _ = HolbuildProbePoints.saved_ref := SOME
  {statement = goal, goals = [goal], path = "", focus = 1, application = ""};
val _ = case Posix.Process.fork () of
    NONE => (HolbuildProbePoints.save_before 30 NONE; Posix.Process.exit 0w1)
  | SOME pid =>
      (case Posix.Process.waitpid (Posix.Process.W_CHILD pid, []) of
          (_, Posix.Process.W_SIGNALED signal) =>
            if signal = Posix.Signal.kill then () else raise Fail "unexpected signal during the checkpoint save"
        | _ => raise Fail "the solver was not killed during the checkpoint save");
val _ = if OS.FileSys.access ("handles", []) then raise Fail "an incomplete checkpoint has a handle" else ();
