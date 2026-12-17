val () = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";

structure Inputs = HolbuildBuildExecWorkerInputs;
structure Run = HolbuildBuildExecWorkerRun;

fun light_hydration hints : Inputs.light_hydration =
  {records = Inputs.Resident.empty, hints = hints};

val no_hints = light_hydration (fn () => Binarymap.mkDict String.compare);
val remote_hints = light_hydration
  (fn () => Binarymap.insert (Binarymap.mkDict String.compare, "dependency", "manifest"));
val cone : Run.cone_cutoff = {deps_output_key = "dep", skipped = []};

fun check (name, enabled, cone, light, disk, base) =
  let
    val marks = ref ([] : string list)
    val path = if enabled then SOME "record" else NONE
    val () = Run.when_cone_record_writable
      {enabled = enabled, path = path, fence = SOME {epoch = "epoch", ordinal = 1, generation = "generation"}, cone = cone,
       light = light, disk_manifest = disk, base_loaded = base,
       mark = fn phase => marks := phase :: !marks}
      (fn _ => fn _ => fn _ => raise Fail ("unexpected cone write for " ^ name))
  in
    if !marks = [name] then ()
    else raise Fail ("expected " ^ name ^ ", got " ^ String.concatWith ", " (!marks))
  end;

val () = List.app check
  [("conewoff", false, SOME cone, SOME no_hints, false, true),
   ("conewdisk", true, SOME cone,
    SOME (light_hydration (fn () => raise Fail "looked at remote hints after disk fallback")), true, true),
   ("conewhints", true, SOME cone, SOME remote_hints, false, true),
   ("conewbase", true, SOME cone, SOME no_hints, false, false),
   ("conewnocone", true, NONE, SOME no_hints, false, true),
   ("conewnolight", true, SOME cone, NONE, false, true)];
