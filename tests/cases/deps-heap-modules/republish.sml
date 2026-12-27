use "sml/holbuild-script.sml";

structure Actions = HolbuildBuildExecTheoryActions;
structure Base = HolbuildBuildExecBase;
structure Cache = HolbuildRemoteCache;
fun env name = valOf (OS.Process.getEnv name);
val heap = env "PROBE_HEAP";
val url = env "PROBE_REMOTE";
val tmp = env "PROBE_TMP";
val fixture = Cache.remote url;
val [(module_id, module_path)] = List.filter (String.isSubstring "-A-" o #2) (Actions.chain_module_ids [heap]);
val module_digest = HolbuildHash.file_sha256 module_path;
val HolbuildCacheBackend.Published = Cache.put_blob fixture {hash = module_digest, src = module_path};
val tc : HolbuildToolchain.t =
  {holdir = env "PROBE_HOLDIR", maxheap = NONE, kernel_variant = HolbuildToolchain.StandardKernel};
val module_store = Base.module_store tc;
val _ =
  if Actions.store_module_file module_store module_path then ()
  else raise Fail ("expected " ^ module_path ^ " in " ^ module_store);

val point = HolbuildHash.string_sha256 "republished point";
val reference = point ^ "." ^ point;
val stem = OS.Path.concat (tmp, reference);
val store = OS.Path.concat (tmp, "probe-store");
val family = "probe-republish";
val publish_chain = Actions.checkpoint_publisher store family (HolbuildToolchain.base_state tc);
val _ = Base.copy_binary heap (stem ^ ".save");
val _ = Actions.publish_probe_point store family publish_chain
  {budget = NONE, before_install = fn () => ()}
  {restored = [], deps_heap = SOME (stem ^ ".save")} (stem ^ ".point")
  ["continuation=false", "proof_timeout=none", "source_name_key=" ^ point];
val _ = OS.FileSys.remove module_path;

val handle_line = String.concatWith "\t" ["state=saved", "point=" ^ point, "gen=" ^ point];
val _ = HolbuildRemoteCallState.publish false (Cache.remote url) tc
  {store = store, family = family, handles = [handle_line], stop = fn () => ()};
val receiver = Cache.remote url;
val restored = OS.Path.concat (tmp, "restored-probe-store");
val true = HolbuildRemoteCallState.restore receiver
  {store = restored, family = family, reference = reference, attempt = env "HOLBUILD_PROBE_LEASE", stop = fn () => ()};
val {modules, states, ...} = Actions.probe_generation restored family reference;
val generation = Actions.probe_generation_path restored family reference;
val true = Actions.probe_deps_heap generation states = SOME (hd states);
val module_copy = OS.Path.concat (OS.Path.concat (Base.module_stores (), "republished"), OS.Path.file module_path);
val true = HolbuildRemoteCallState.restore_modules receiver (fn () => ()) [(module_id, module_copy)] modules;
val true = HolbuildHash.file_sha256 module_copy = module_digest;
val _ = OS.FileSys.remove module_copy;
