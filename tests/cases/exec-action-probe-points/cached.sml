val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";

structure Checked = HolbuildBuildExecSharedCheckpoints.Checked;
structure Inputs = HolbuildBuildExecWorkerInputs;

fun env name = valOf (OS.Process.getEnv name);
fun blob hash = HolbuildFileUtil.read_text (OS.Path.concat (env "CHECKED_CAS", hash));
val text = blob (env "CHECKED_CACHED_SPEC");
val spec = Inputs.parse_action_spec blob text;
val source = #source spec;
val source_size = valOf (Position.fromString (#size source));
val identity = {package = #package spec, relative_path = #path source};
val _ = Checked.with_slot (env "CHECKED_CACHE") (SOME (env "CHECKED_CHECKOUT")) identity (fn slot =>
  case Checked.with_record slot (fn {inputs, source_hash, ...} =>
         #spec (Checked.assemble (valOf inputs) {source_hash = source_hash, source_size = source_size})) of
      SOME assembled => if assembled = text then () else raise Fail "cached result recorded a different request"
    | NONE => raise Fail "cached result did not leave a readable checked record");
