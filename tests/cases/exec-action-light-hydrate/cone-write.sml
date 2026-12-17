val () = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";

structure Inputs = HolbuildBuildExecWorkerInputs;
structure Run = HolbuildBuildExecWorkerRun;
structure Diagnostics = HolbuildBuildExecWorkerDiagnostics;

fun light_hydration hints : Inputs.light_hydration =
  {records = Inputs.Resident.empty, hints = hints};

val no_hints = light_hydration (fn () => Binarymap.mkDict String.compare);
val entries = List.foldl (fn ((key, reason), hints) =>
                Binarymap.insert (hints, key, {text = "manifest", reason = reason}))
                (Binarymap.mkDict String.compare)
                [("a", Inputs.LocalMiss), ("b", Inputs.LocalRejected), ("c", Inputs.LocalRetired)];
val remote_hints = light_hydration (fn () => entries);
val cone : Run.cone_cutoff = {deps_output_key = "dep", skipped = []};

fun check (name, enabled, cone, light, disk, base) =
  let
    val marks = ref ([] : (string * LargeInt.int) list)
    val noted = ref 0
    val expected = if name = "conewhints" then [("conewhintn", 3), (name, 1)] else [(name, 1)]
    val path = if enabled then SOME "record" else NONE
    val () = Run.when_cone_record_writable
      {enabled = enabled, path = path, fence = SOME {epoch = "epoch", ordinal = 1, generation = "generation"}, cone = cone,
       light = light, disk_manifest = disk, base_loaded = base,
       mark = fn phase => marks := phase :: !marks,
       note_hints = fn hints => noted := Binarymap.numItems hints}
      (fn _ => fn _ => fn _ => raise Fail ("unexpected cone write for " ^ name))
  in
    if !marks = expected andalso !noted = (if name = "conewhints" then 3 else 0) then ()
    else raise Fail ("wrong cone diagnostics for " ^ name)
  end;

val () = List.app check
  [("conewoff", false, SOME cone, SOME no_hints, false, true),
   ("conewdisk", true, SOME cone,
    SOME (light_hydration (fn () => raise Fail "looked at remote hints after disk fallback")), true, true),
   ("conewhints", true, SOME cone, SOME remote_hints, false, true),
   ("conewbase", true, SOME cone, SOME no_hints, false, false),
   ("conewnocone", true, NONE, SOME no_hints, false, true),
   ("conewnolight", true, SOME cone, NONE, false, true)];

val deps = map (fn key => {key = key, stem = key, target = key}) ["a", "a", "missing", "b", "c"];
val prefix = "holbuild: cone hints\tbundle\t3\t";
val render = Diagnostics.cone_hint_line "bundle" deps entries;
val () =
  if render 65536 = (0, SOME (prefix ^ "0\tm..rt")) andalso
     render (size prefix + 5) = (2, SOME (prefix ^ "2\tm..")) andalso
     render (size prefix) = (3, NONE)
  then ()
  else raise Fail "wrong bounded hint evidence";
