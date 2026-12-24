use "tests/lib/diagnostic-prerequisites.sml";
val () = List.app use
  ["vendor/hol/src/portableML/SHA1.sig",
   "vendor/hol/src/portableML/SHA1.sml",
   "vendor/hol/src/portableML/DatHeader.sig",
   "vendor/hol/src/portableML/DatHeader.sml",
   "sml/core/sync_set.sml",
   "sml/plan/checkpoint_store.sml",
   "sml/plan/theory_diagnostics.sml",
   "sml/project/project_lock.sml",
   "sml/plan/theory_spans.sml",
   "sml/cache/cache.sml",
   "sml/plan/tactic_timeout_policy.sml",
   "sml/exec/build_exec_base.sml",
   "sml/exec/build_exec_checkpoint_storage.sml",
   "sml/exec/build_exec_theory_cache.sml",
   "sml/exec/build_exec_proof_setup.sml"];

structure Plan = HolbuildBuildPlan
structure Setup = HolbuildBuildExecProofSetup

val _ = HolbuildProject.set_source_dir (valOf (OS.Process.getEnv "KEY_TEST_PROJECT"))
val project = HolbuildProject.discover ()
val package = HolbuildProject.project_package project
val sources = HolbuildSourceIndex.discover_package [] package
fun named name =
  #1 (valOf (Vector.findi (fn (_, {logical_name, ...} : HolbuildSourceIndex.source) => logical_name = name)
    (Vector.fromList sources)))
fun objects name = #objects (#artifacts (List.nth (sources, named name)))

(* Pair depends on A and C; Top on A, B and C. *)
fun new_plan () =
  let
    val preparation = HolbuildPackagePrepare.prepare ignore
      {root = HolbuildProject.package_name package, hol = "", packages = [package], edges = []}
    fun analysis source =
      (source, HolbuildToolchain.file_hash (#source_path source), HolbuildDependencies.empty_deps ())
    fun loads names =
      {symbolic = [], external = [], resolved = map (fn name => (named name, name, Plan.ExtractedLoad)) names}
    val plan = Plan.restore
      {holdir = "", sources = sources, roots = [named "Top"],
       analysis = HolbuildComponentProvider.restored_analysis_state preparation (map analysis sources),
       selected = map named ["A", "B", "C", "Pair", "Top"],
       edges = [loads [], loads [], loads [], loads ["A", "C"], loads ["A", "B", "C"]]}
    val _ = Plan.input_keys (fn _ => []) "toolchain" plan
  in plan end

fun node plan name = valOf (Plan.node_named plan name)
fun write_outputs name lines =
  List.app (fn path => HolbuildBuildExecBase.write_object_manifest path lines) (objects name)
fun final_key plan name = Setup.deps_output_key project "toolchain" plan (node plan name)
fun early_key plan name = Setup.probe_deps_output_key project "toolchain" plan (node plan name)
fun not_remembered plan =
  map Plan.logical_name (#missing (Plan.dependency_output_lines plan (fn _ => NONE) (node plan "Top")))

fun check name true = () | check name false = raise Fail name

val () = List.app (fn name => write_outputs name ["first " ^ name]) ["A", "B", "C"]
val plan = new_plan ()
val first = final_key (new_plan ()) "Top"
val () = check "a key needs every output" (isSome first)
val _ = final_key plan "Pair"
val () = check "Pair's dependencies are remembered" (not_remembered plan = ["B"])
val () = check "an early key equals the final one" (early_key plan "Top" = first)
val () = check "an early key remembers nothing" (not_remembered plan = ["B"])
val () = check "a final key joins remembered and new digests" (final_key plan "Top" = first)
val () = check "a final key remembers every digest" (null (not_remembered plan))

val () = write_outputs "A" ["second A"]
val () = Plan.forget_output_digest plan (node plan "A")
val second = final_key (new_plan ()) "Top"
val () = check "a dependency's output changes the key" (isSome second andalso second <> first)
val () = check "a rebuilt dependency's old digest is not used" (final_key plan "Top" = second)

val () = List.app OS.FileSys.remove (objects "B")
val () = Plan.forget_output_digests plan
val () = check "no early key without every output" (early_key plan "Top" = NONE)
val () = check "no final key without every output" (final_key plan "Top" = NONE)
val () = check "what can't be read isn't remembered" (not_remembered plan = ["B"])
