val () = use "sml/holbuild-script.sml";

fun env name = valOf (OS.Process.getEnv ("PLAN_TEST_" ^ name))
val root = env "ROOT"
val holdir = env "HOLDIR"
val dir = env "STORE"
val key = env "KEY"
val () = OS.FileSys.chDir root
val descriptor = HolbuildTheoryDescriptor.read (SOME holdir) (OS.Path.concat (dir, "descriptor"))
val table = HolbuildPlanDeps.read {dir = dir, key = key, seed = NONE, delta = NONE}
val {hash = hash_input, expand = expand_input, ...} = HolbuildDescriptorDependencies.track_inputs (Time.now ())
val {target, dependencies, git_deps, ...} =
  HolbuildPlanDeps.verified_closure
    {root = root, holdir = holdir, descriptor = descriptor, materialize = fn _ => (), validate = fn _ => (),
     hash_input = hash_input, expand_input = expand_input} table

fun require message condition = if condition then () else raise Fail message
val sources = map (OS.Path.file o #source_file) dependencies
val mixed = List.filter (fn name => List.exists (fn wanted => name = wanted)
                           ["permLib.sig", "sortingScript.sml", "permLib.sml"]) sources
val () = require "postorder across signatures, theories and libraries"
  (mixed = ["permLib.sig", "sortingScript.sml", "permLib.sml"])
val () = require "extra output in the verified target" (List.exists (String.isSuffix "/portable.out") (#paths target))
val () = require "checkout for the selected Git dependency" (map #name git_deps = ["retrieved"])
val () = require "literal dependency with an SML string gap" (#literal_ml_dependencies (#keys target) = SOME ["permLib"])
val () = require "a project rooted at the filesystem root"
  (map (HolbuildTheoryDescriptor.encode_path {root = "/", holdir = holdir}) ["/", "/src"] = [SOME ".", SOME "src"])
