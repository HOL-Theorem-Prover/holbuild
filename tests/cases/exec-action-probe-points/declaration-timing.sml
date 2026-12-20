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
end;
val _ = List.app load ["probe_points_runtime.sml", "diagnostic_limits.sml", "proof_ir_types.sml",
                       "tactic_compat_runtime.sml", "proof_runtime.sml"];

val _ = Theory.new_theory "declarationTiming";
val _ = HolbuildProbePoints.config_ref := SOME
  {points_dir = ".", generations_dir = ".", family = "", scan_family = "", scan_started = "", file_hash = "", source_name_key = "",
   capture_probes = true, deps_key = "", runtime = "", generation = "", action = "", attempt = "", lease = "", proof_timeout = "none",
   heavy_tactic_timeout = "none", standalone_failed_prefix_depth = NONE,
   declaration_limit = 256, replay_until = NONE, tactic_spans = Binarymap.mkDict Int.compare};
val _ = HolbuildProbePoints.begin_declaration 10 20;
val _ = HolbuildProofRuntime.checkpoint_enabled_ref := true;
val _ = HolbuildProofRuntime.context_checkpoints_ref := true;
val _ = HolbuildProofRuntime.begin_theorem ("theorem", "test", 10, "", "context.save", "", "", "", []);
val _ = clock := Time.fromMicroseconds 11;
val _ = HolbuildProofRuntime.finish_theorem_declaration ();
val _ = if !clock = Time.fromMicroseconds 1011 then () else raise Fail "the theorem did not save its context";
val _ = clock := Time.fromMicroseconds 1030;
val _ = HolbuildProbePoints.end_declaration ();

val elapsed = let val input = TextIO.openIn "declarations"
              in TextIO.inputLine input before TextIO.closeIn input end;
val _ =
  if elapsed = SOME "declaration\t10\t20\t30\ttrue\n" then ()
  else raise Fail "declaration timing includes time spent saving a checkpoint";

val _ = List.app (fn start => (HolbuildProbePoints.begin_declaration start (start + 1);
                              HolbuildProbePoints.end_declaration ())) (List.tabulate (20, fn n => 30 + 2 * n));
val _ = HolbuildProbePoints.finish_declarations ();
val evidence = let val input = TextIO.openIn "declarations"
               in TextIO.inputAll input before TextIO.closeIn input end;
val _ =
  if size evidence <= 256 andalso not (String.isSuffix "complete\n" evidence) then ()
  else raise Fail "declaration evidence continued past its byte limit";
