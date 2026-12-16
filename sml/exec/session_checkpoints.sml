structure HolbuildSessionCheckpoints : sig
  type preload
  val preload : HolbuildToolchain.t -> string -> string -> HolbuildBuildExecBase.theory_action -> string -> preload
  val retain : preload -> (Posix.FileSys.dev * Posix.FileSys.ino) option -> string option
  val with_restored_preload : (unit -> unit) -> preload -> HolbuildBuildExecTheoryCache.hol_context ->
    string -> HolbuildBuildExecBase.theory_action ->
    {restored : {heap : string, modules : string list} -> unit, rejected : unit -> unit} -> (unit -> 'a) -> 'a
end =
struct
  structure Base = HolbuildBuildExecBase
  structure Storage = HolbuildBuildExecCheckpointStorage
  structure Shared = HolbuildBuildExecSharedCheckpoints
  structure Actions = HolbuildBuildExecTheoryActions
  structure LocalBuild = HolbuildBuildExecLocalBuild
  structure KV = HolbuildKVCodec

  type preload =
    {location : {store : string, heap : string, stored : string},
     deps_loaded : string, base_state : string, module_store : string, deps_key : string}

  fun preload tc cache checkpoint_root (action : Base.theory_action) key : preload =
    {location = LocalBuild.host_heap_location (Storage.share_store cache) (Shared.checked_preload_family key),
     deps_loaded = Storage.deps_loaded_path (Actions.action_checkpoint_base checkpoint_root action) (#deps_key action),
     base_state = OS.FileSys.fullPath (HolbuildToolchain.base_state tc),
     module_store = Base.module_store tc, deps_key = #deps_key action}

  fun locked {store, heap, stored} run =
    Storage.with_store_family_lease store heap
      (fn () => HolbuildFileLock.with_exclusive_path_wait {path = stored ^ ".write.lock"} run)

  fun retain ({location, deps_loaded, base_state, module_store, deps_key} : preload) placed =
    case (!Actions.captured_deps_heap, !Actions.captured_heap_modules) of
        (SOME sha, SOME {modules, ...}) =>
          locked location (fn () =>
            if Shared.retain_checked_deps_heap (SOME location)
                 {deps_loaded = deps_loaded, source = deps_loaded, deps_key = deps_key, sha = sha, placed = NONE,
                  base_state = base_state, module_store = module_store}
            then
              let
                fun reference (id, snapshot) =
                  String.concatWith " " [Actions.module_id_hex id, HolbuildHash.file_sha256 snapshot, OS.Path.file snapshot]
                val _ = HolbuildFileUtil.write_text_atomic (#stored location ^ ".modules") (KV.render (map reference modules))
              in SOME (#heap location) end
            else NONE)
      | _ =>
          if isSome placed andalso placed = Storage.file_id deps_loaded
          then SOME (#heap location) else NONE

  fun with_restored_preload check ({location, deps_loaded, module_store, ...} : preload)
      context checkpoint_root action {restored, rejected} run =
    let
      val {stored, ...} = location
      fun reference line =
        case String.tokens Char.isSpace line of
            [id, digest, file] => {id = id, digest = digest, file = file} : Actions.module_reference
          | _ => raise HolbuildSavedPoint.Unavailable "invalid saved dependency modules"
      fun place () =
        if not (Storage.file_exists stored andalso Storage.file_exists (stored ^ ".modules")) then NONE
        else locked location (fn () =>
          let val modules = map reference (KV.lines (Base.read_text (stored ^ ".modules")))
          in Option.map (fn _ => modules) (LocalBuild.restore_local_heap rejected location context checkpoint_root action) end)
        handle IO.Io _ => NONE | OS.SysErr _ => NONE | HolbuildFileLock.Error _ => NONE
             | HolbuildSavedPoint.Unavailable _ => (rejected (); NONE)
    in
      case place () of
          NONE => run ()
        | SOME modules =>
            HolbuildSavedPoint.with_modules check (SOME module_store) [deps_loaded] modules
              (fn () => (restored {heap = deps_loaded, modules = map #file modules}; run ()))
            handle HolbuildSavedPoint.Unavailable _ =>
              (Base.remove_checkpoint deps_loaded; rejected (); run ())
    end
end
