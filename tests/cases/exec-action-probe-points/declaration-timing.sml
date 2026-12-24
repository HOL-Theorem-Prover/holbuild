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
datatype preloaded_layout = rows | columns | read_parents | write_parents | mark_script_end
                          | holbuild_ctxt | holbuild_slot | holbuild_snapshot;
infix holbuild_ctxt;
val _ = List.app load ["probe_points_runtime.sml", "diagnostic_limits.sml", "proof_ir_types.sml",
                       "tactic_compat_runtime.sml", "proof_runtime.sml"];

val _ = Theory.new_theory "declarationTiming";
fun config limit : HolbuildProbePoints.config =
  {points_dir = ".", generations_dir = ".", family = "", scan_family = "", scan_started = "", file_hash = "", source_name_key = "",
   capture_probes = true, deps_key = "", runtime = "", generation = "", action = "", attempt = "", lease = "", proof_timeout = "none",
   heavy_tactic_timeout = "none", standalone_failed_prefix_depth = NONE,
   declaration_limit = limit, replay_until = NONE, tactic_spans = Binarymap.mkDict Int.compare};
val recording_config = config 256;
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

val contextual = Option.isSome (HolbuildRuntime.lookup_value ["Kernel", "Context"] "snapshot");
val extra_reads = if contextual then 0 else 2;
fun require message ok = if ok then () else raise Fail message;
fun fresh_parents () = map (fn name => name ^ " " ^ Theory.hash name) (Theory.parents "-");
fun reset limit =
  (HolbuildProbePoints.load NONE;
   HolbuildProbePoints.config_ref := SOME (config limit);
   OS.FileSys.remove "declarations" handle OS.SysErr _ => ());
fun parent_row start parent_rows = String.concatWith "\t" ("parents" :: Int.toString start :: parent_rows) ^ "\n";
fun final_row parent_rows = String.concatWith "\t" ("final-parents" :: parent_rows) ^ "\ncomplete\n";
fun declaration_row start finished =
  String.concatWith "\t" ["declaration", Int.toString start, Int.toString (start+1), "0", Bool.toString finished] ^ "\n";
fun begin start = HolbuildProbePoints.begin_declaration start (start+1);
fun link name = Theory.link_parents (name, "test") [];
val _ = reset 4096;
val original_parents = fresh_parents ();
val _ = begin 100;
val _ = HolbuildProbePoints.end_declaration ();
val _ = begin 102;
val _ = link "addedBeforeAbort";
val added_parents = fresh_parents ();
val _ = require "parent was not added" (added_parents <> original_parents);
val before_abort = !parent_reads;
val _ = HolbuildProbePoints.abort_declaration ();
val _ = HolbuildProbePoints.abort_declaration ();
val _ = require "wrong failure parents" (HolbuildProbePoints.failure_parents () = added_parents);
val _ = HolbuildProbePoints.finish_declarations ();
val _ = require "abort/verdict/close did not share one current-context read"
  (!parent_reads = before_abort + 1 + extra_reads);
val _ = require "incorrect raw parent evidence across successful and aborted declarations"
  (evidence () = declaration_row 100 true ^ parent_row 100 original_parents ^
    declaration_row 102 false ^ parent_row 102 added_parents ^ final_row added_parents);
val after_close = !parent_reads;
val _ = require "closed evidence retained abort parents"
  (HolbuildProbePoints.failure_parents () = added_parents andalso !parent_reads = after_close + 1);

val _ = reset 4096;
val _ = begin 104;
val _ = HolbuildProbePoints.abort_declaration ();
val _ = link "addedAfterAbort";
val later_parents = fresh_parents ();
val before_mismatch = !parent_reads;
val _ = require "failure verdict retained stale parents" (HolbuildProbePoints.failure_parents () = later_parents);
val _ = HolbuildProbePoints.finish_declarations ();
val _ = require "a context change did not invalidate sharing" (!parent_reads = before_mismatch + 2);
val _ = require "context change altered earlier parent evidence"
  (evidence () = declaration_row 104 false ^ parent_row 104 added_parents ^ final_row later_parents);

val restore_parent_context = ref (fn () => ());
val _ = if contextual then CompilerSpecific.quietbind
  "val _ = let val restore_context = Kernel.Context.snapshot () in restore_parent_context := (fn () => Kernel.Context.restore restore_context) end;"
  else ();
val _ = if contextual then
  (reset 4096; begin 106; link "addedBeforeRestore";
   let
     val before_restore_parents = fresh_parents ()
     val _ = HolbuildProbePoints.abort_declaration ()
     val _ = (!restore_parent_context) ()
     val before_restore_read = !parent_reads
   in
     require "restore did not invalidate abort parents" (HolbuildProbePoints.failure_parents () = later_parents);
     HolbuildProbePoints.finish_declarations ();
     require "restored context did not force fresh reads" (!parent_reads = before_restore_read + 2);
     require "restore changed the abort record"
       (evidence () = declaration_row 106 false ^ parent_row 106 before_restore_parents ^ final_row later_parents)
   end)
  else ();

(* A missing parent row must not leave reusable parents behind. *)
val _ = reset (size (declaration_row 108 false));
val _ = begin 108;
val _ = HolbuildProbePoints.abort_declaration ();
val before_truncated = !parent_reads;
val _ = require "truncated parent row was reused"
  (HolbuildProbePoints.failure_parents () = later_parents andalso !parent_reads = before_truncated + 1);
val _ = HolbuildProbePoints.finish_declarations ();
val _ = require "truncated evidence changed" (evidence () = declaration_row 108 false);

fun check_reset clear =
  (reset 4096; begin 110; HolbuildProbePoints.abort_declaration (); clear ();
   let val before_read = !parent_reads
   in require "aborted declaration survived a reset"
        (HolbuildProbePoints.failure_parents () = later_parents andalso !parent_reads = before_read + 1)
   end);
val _ = check_reset HolbuildProbePoints.end_declaration;
val _ = check_reset (fn () => begin 112);
val _ = check_reset (fn () => HolbuildProbePoints.load NONE);
