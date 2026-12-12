val root = valOf (OS.Process.getEnv "HOLBUILD_ROOT");
fun load file = use (OS.Path.concat (root, "sml/" ^ file));
val _ = List.app load ["bounded_output.sml", "holbuild_runtime.sml", "sha256.sml", "checkpoint_save_runtime.sml"];

val clock = ref Time.zeroTime;
structure Time =
struct
  open Time
  fun now () = !clock
end;
val _ = load "probe_points_runtime.sml";

val _ = Theory.new_theory "declarationTiming";
val _ = HolbuildProbePoints.config_ref := SOME
  {points_dir = ".", generations_dir = ".", family = "", file_hash = "", source_name_key = "",
   deps_key = "", runtime = "", generation = "", action = "", attempt = "", proof_timeout = "none",
   standalone_failed_prefix_depth = NONE, tactic_spans = Binarymap.mkDict Int.compare};
val _ = HolbuildProbePoints.begin_declaration 10 20;
val _ = clock := Time.fromMicroseconds 11;
val _ = HolbuildProbePoints.record_save (fn () => clock := Time.fromMicroseconds 1011);
val _ = clock := Time.fromMicroseconds 1030;
val _ = HolbuildProbePoints.end_declaration ();

val elapsed = let val input = TextIO.openIn "declarations"
              in TextIO.inputLine input before TextIO.closeIn input end;
val _ =
  if elapsed = SOME "declaration\t10\t20\t30\ttrue\n" then ()
  else raise Fail "declaration timing includes time spent saving a checkpoint";
