structure HolbuildRemoteCallState : sig
  val publish_for_attempt : HolbuildRemoteCache.t -> HolbuildToolchain.t ->
    {store : string, family : string, handles : string list, stop : unit -> unit} -> string -> unit
  val publish : HolbuildRemoteCache.t -> HolbuildToolchain.t ->
    {store : string, family : string, handles : string list, stop : unit -> unit} -> unit
  val restore : HolbuildRemoteCache.t ->
    {store : string, family : string, reference : string, attempt : string, stop : unit -> unit} -> bool
  val restore_modules : HolbuildRemoteCache.t -> (unit -> unit) -> (string * string) list ->
    HolbuildBuildExecTheoryActions.module_reference list -> bool
end =
struct

structure Actions = HolbuildBuildExecTheoryActions
structure Modules = HolbuildBuildExecWorkerModules
structure Base = HolbuildBuildExecBase
structure Cache = HolbuildRemoteCache
structure Backend = HolbuildCacheBackend
structure LocalCache = HolbuildCache
structure Storage = HolbuildBuildExecCheckpointStorage
structure KV = HolbuildKVCodec

val header = "holbuild-shared-probe-generation-v1"

fun key attempt family reference =
  HolbuildHash.string_sha256 (KV.render [header, attempt, family, reference])

fun publish_using on_error remote tc {store, family, handles, stop} attempt =
  let
    val published = ref (Redblackset.empty String.compare)
    fun seen hash = Redblackset.member (!published, hash)
    fun remember hash = published := Redblackset.add (!published, hash)
    fun remember_size hash path =
      Cache.remember_blob remote {sha256 = hash, size = Position.toString (OS.FileSys.fileSize path)}
    fun put (path, hash) =
      if seen hash then ()
      else
        (stop ();
         (if Cache.revalidating (fn () => Cache.blob_confirmed remote hash) then
            remember_size hash path
          else case Cache.put_blob remote {hash = hash, src = path} of
                   Backend.Published => ()
                 | Backend.AlreadyPresent => ()
                 | _ => raise Base.Error "could not publish a saved proof point blob");
         remember hash)
    fun fetch_module_metadata hash =
      let
        val path = Cache.temp_path "probe-module"
        fun read () =
          case Cache.fetch_unlisted_blob remote {hash = hash, dst = path} of
              Backend.Hit => (remember_size hash path; true)
            | Backend.Miss => false
            | Backend.Corrupt msg => raise Base.Error msg
        fun cleanup () = HolbuildFileUtil.remove_file path
      in
        (read () before cleanup ()) handle e => (cleanup (); raise e)
      end
    fun reuse_module (_, hash) =
      if seen hash then ()
      else
        (stop ();
         if Cache.revalidating (fn () =>
              case Cache.lookup_blob remote hash of
                  SOME _ => Cache.blob_confirmed remote hash
                | NONE => fetch_module_metadata hash)
         then remember hash
         else raise Base.Error "a saved proof point module is absent or changed")
    fun point attempt line =
      let val fields = String.fields (fn c => c = #"\t") line in
        if KV.find "state" fields <> SOME "saved" then ()
        else
          let
            val reference = Actions.probe_generation_reference fields
            val generation = Actions.probe_generation_path store family reference
            val {states, modules, ...} = Actions.probe_generation store family reference
            val chain = map (Actions.store_path store family) states
            val module_store = Base.module_store tc
            fun module_source (id, path) =
              if OS.Path.dir path = module_store andalso Actions.heap_module_name (OS.Path.file path) then
                case List.find (fn row => #id row = Actions.module_id_hex id andalso
                                          #file row = OS.Path.file path) modules of
                    SOME {digest, ...} => (path, digest)
                  | NONE => raise Base.Error "missing saved proof point module record"
              else raise Base.Error "a saved proof point references a module outside its toolchain store"
            val local_file = Actions.store_module_file module_store o #1
            fun upload_module (source as (path, digest)) =
              seen digest orelse
              (local_file source andalso
               HolbuildFileUtil.checked_regular_sha256 stop {source = path, copy_to = NONE} = digest andalso
               (put source; true))
            val _ = ListPair.appEq put (chain, states)
            val (local_modules, absent) =
              List.partition local_file (map module_source (Actions.chain_module_ids chain))
            val changed =
              case local_modules of
                  [] => []
                | _ => LocalCache.with_module_store_pin module_store stop
                         (fn () => List.filter (not o upload_module) local_modules)
            val _ = List.app reuse_module (absent @ changed)
            val digest = HolbuildHash.file_sha256 generation
            val _ = put (generation, digest)
            val heap_role =
              case Actions.probe_deps_heap generation states of
                  SOME sha => [("deps-heap", sha, "")]
                | NONE => []
            val entry = HolbuildBuildExecSharedCheckpoints.shared_manifest header NONE
              (("generation", digest, "") ::
                map (fn sha => ("state", sha, "")) states @ heap_role @
                map (fn row => ("module", #digest row, #file row)) modules)
          in
            case Cache.publish_action remote {key = key attempt family reference, text = entry} of
                Backend.Published => ()
              | Backend.AlreadyPresent => ()
              | _ => raise Base.Error "could not publish a saved proof point generation"
          end
      end
  in List.app (fn line => point attempt line handle e => on_error e) handles end

fun publish_for_attempt remote tc request attempt =
  publish_using (fn e => raise e) remote tc request attempt

fun publish remote tc request =
  let
    fun warn Thread.Interrupt = raise Thread.Interrupt
      | warn e = (#stop request (); Base.warn ("could not publish a saved proof point: " ^ General.exnMessage e))
  in Option.app (publish_using warn remote tc request) (OS.Process.getEnv "HOLBUILD_PROBE_LEASE") end

exception Missing

fun fetch remote hash dst =
  case Cache.required (fn () => Cache.fetch_unlisted_blob remote {hash = hash, dst = dst}) of
      Backend.Hit => ()
    | Backend.Miss => raise Missing
    | Backend.Corrupt msg => raise Base.Error msg

fun restore remote {store, family, reference, attempt, stop} =
  let
    val generation = Actions.probe_generation_path store family reference
    fun get () =
      case Cache.required (fn () => Cache.get_action remote (key attempt family reference)) of
          NONE => false
        | SOME text =>
            let
              val parts = HolbuildBuildExecSharedCheckpoints.shared_manifest_entries text
              val digest = case parts of ("generation", sha, "") :: _ => sha
                                        | _ => raise Base.Error "missing remote proof point generation"
              val deps_heap =
                case HolbuildBuildExecSharedCheckpoints.shared_manifest_files "deps-heap" #1 parts of
                    [sha] => if List.exists (fn part => part = ("state", sha, "")) parts then SOME sha else NONE
                  | _ => NONE
              fun place (role, sha, _) =
                if role <> "state" then ()
                else
                  (stop (); ignore (Actions.write_checked_state store family sha (fetch remote sha)))
              val _ = if String.isPrefix (header ^ "\n") text then ()
                      else raise Base.Error "invalid remote proof point generation"
              val _ = List.app place parts
              val tmp = Actions.store_temp generation
            in
              ((stop (); fetch remote digest tmp;
                Actions.write_probe_deps_heap generation deps_heap;
                OS.FileSys.rename {old = tmp, new = generation})
               handle e => (Base.remove_file tmp; raise e));
              true
            end
    fun restore_locked () =
      (stop ();
       case HolbuildFileLock.try_acquire_path {path = generation ^ ".lock", obsolete_kind = NONE} of
           SOME lock =>
             (((Storage.file_exists generation orelse get ()) before HolbuildFileLock.release lock)
               handle e => (HolbuildFileLock.release lock; raise e))
         | NONE => (OS.Process.sleep (Time.fromMilliseconds 50); restore_locked ()))
  in restore_locked () handle Missing => false end

fun restore_modules remote stop loaded modules =
  let
    fun matches id path digest =
      Actions.module_file_id path = SOME id andalso
      HolbuildFileUtil.checked_regular_sha256 stop {source = path, copy_to = NONE} = digest
      handle IO.Io _ => false | OS.SysErr _ => false
    fun install_file store path id digest =
      let
        val tmp = Actions.store_temp path
        fun replace () =
          (stop ();
           if matches id path digest then ()
           else case LocalCache.try_with_module_store_mutation store
                       (fn () => OS.FileSys.rename {old = tmp, new = path}) of
                    SOME () => ()
                  | NONE => (OS.Process.sleep (Time.fromMilliseconds 50); replace ()))
      in
        ((fetch remote digest tmp;
          stop ();
          if Actions.module_file_id tmp <> SOME id then raise Missing
          else if Modules.install_module store {src = tmp, name = OS.Path.file path} then ()
          else replace ())
         before Base.remove_file tmp)
        handle e => (Base.remove_file tmp; raise e)
      end
    fun restore_file store path id digest =
      (stop ();
       if LocalCache.with_module_store_writer store
            {busy = fn () => false,
             held = fn lock =>
               if HolbuildFileLock.at_path lock then
                 (if matches id path digest then () else install_file store path id digest; true)
               else false}
       then ()
       else (OS.Process.sleep (Time.fromMilliseconds 50); restore_file store path id digest))
    fun install (id, path) =
      case List.find (fn row => #id row = Actions.module_id_hex id andalso
                                #file row = OS.Path.file path) modules of
          NONE => raise Missing
        | SOME {digest, ...} =>
            if matches id path digest then ()
            else
              let
                val _ = Base.ensure_parent path
                val dir = OS.FileSys.fullPath (OS.Path.dir path)
                val _ = if OS.Path.dir dir = OS.FileSys.fullPath (Base.module_stores ()) then ()
                        else raise Missing
              in restore_file dir path id digest end
  in (List.app install loaded; true) handle Missing => false end

end
