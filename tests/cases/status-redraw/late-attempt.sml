open Thread;
val () = List.app use
  ["vendor/hol/tools-poly/poly/Binarymap.sig",
   "vendor/hol/tools-poly/poly/Binarymap.sml",
   "vendor/hol/tools/Holmake/util/terminal_primitives.sig",
   "vendor/hol/tools/Holmake/util/poly-terminal-prims.ML",
   "sml/sha256.sml",
   "sml/bounded_output.sml",
   "sml/spawn.sml",
   "sml/temp_path.sml",
   "sml/hash.sml",
   "sml/mismatch_report.sml",
   "sml/core/mismatch_notes.sml",
   "sml/core/status.sml"];

val status = HolbuildStatus.create {total = 1, jobs = 2};
val node = {key = "B", label = "BTheory", source_path = "BScript.sml"};
fun attempt phase active =
  HolbuildStatus.build_attempt status node
    {generation = 7, phase = phase, timestamp_ms = Time.toMilliseconds (Time.now ()),
     duration_ms = NONE, detail = NONE, active = SOME active};

(* The ordinary rebuild started before the discarded attempt's launch was observed. *)
val () = HolbuildStatus.start_node status node;
val () = attempt "started" true;
val () = attempt "execution_finished" false;
