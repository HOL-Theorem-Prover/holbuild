structure HolbuildSessionCheckpoints : sig
  type preload
  val preload : HolbuildToolchain.t -> string -> string -> HolbuildBuildExecBase.theory_action -> string -> preload
  val is_stored : preload -> bool
  val retain : preload -> unit
  val with_restored_preload : (unit -> unit) -> preload -> HolbuildBuildExecTheoryCache.hol_context ->
    string -> HolbuildBuildExecBase.theory_action ->
    {update_store : bool, rejected : unit -> unit} -> ({heap : string, modules : string list} -> 'a) -> 'a option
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

  fun is_stored ({location = {stored = heap, ...}, ...} : preload) =
    Storage.file_exists heap andalso Storage.file_exists (heap ^ ".modules")

  fun locked {store, heap, stored} run =
    Storage.with_store_family_lease store heap
      (fn () => HolbuildFileLock.with_exclusive_path_wait {path = stored ^ ".write.lock"} run)

  (* Linking a module, or removing the link, changes its ctime and so voids
     its stamp: the store's own files are checked, through their stamps. *)
  fun module_line (id, path) =
    case Actions.stored_module path of
        SOME {id = found, sha256} =>
          if found = SOME id then String.concatWith " " [Actions.module_id_hex id, sha256, OS.Path.file path]
          else raise Base.Error ("not keeping the deps-loaded heap: its theory module " ^ path ^
                                 " was replaced by one of another id")
      | NONE => raise Base.Error ("not keeping the deps-loaded heap: its theory module " ^ path ^
                                  " is no longer in the module store")

  fun retain ({location, deps_loaded, base_state, module_store, deps_key} : preload) =
    case !Actions.captured_deps_heap of
        SOME sha =>
          locked location (fn () =>
            let val modules = map module_line (Actions.saved_module_ids deps_loaded)
            in
              if Shared.retain_checked_deps_heap (SOME location)
                   {deps_loaded = deps_loaded, source = deps_loaded, deps_key = deps_key, sha = sha, placed = NONE,
                    base_state = base_state, module_store = module_store}
              then HolbuildFileUtil.write_text_atomic (#stored location ^ ".modules") (KV.render modules)
              else ()
            end)
      | NONE => ()

  fun with_restored_preload check (preload as {location, deps_loaded, module_store, ...} : preload)
      context checkpoint_root action {update_store, rejected} run =
    let
      val {stored, ...} = location
      fun reference line =
        case String.tokens Char.isSpace line of
            [id, digest, file] => {id = id, digest = digest, file = file} : Actions.module_reference
          | _ => raise HolbuildSavedPoint.Unavailable "invalid saved dependency modules"
      fun place () =
        if not (is_stored preload) then NONE
        else locked location (fn () =>
          let
            val modules = map reference (KV.lines (Base.read_text (stored ^ ".modules")))
            val placed = LocalBuild.restore_local_heap_with {update_store = update_store, module_rejected = rejected}
                           location context checkpoint_root action
          in Option.map (fn _ => modules) placed end)
        handle IO.Io _ => NONE | OS.SysErr _ => NONE | HolbuildFileLock.Error _ => NONE
             | HolbuildSavedPoint.Unavailable _ => NONE
    in
      case place () of
          NONE => NONE
        | SOME modules =>
            HolbuildSavedPoint.with_modules check (SOME module_store) [deps_loaded] modules
              (fn () => SOME (run {heap = deps_loaded, modules = map #file modules}))
            handle HolbuildSavedPoint.Unavailable _ =>
              (if HolbuildSavedPoint.readable [deps_loaded] then rejected () else ();
               Base.remove_checkpoint deps_loaded; NONE)
    end
end
