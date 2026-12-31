structure HolbuildRemoteCallState : sig
  val publish_for_attempt : HolbuildRemoteCache.t -> HolbuildToolchain.t ->
    string list -> {store : string, family : string, handles : string list, stop : unit -> unit} -> string -> unit
  val publish : bool -> HolbuildRemoteCache.t -> HolbuildToolchain.t ->
    {store : string, family : string, handles : string list, stop : unit -> unit} -> unit
  val restore : HolbuildRemoteCache.t ->
    {store : string, family : string, reference : string, attempt : string, stop : unit -> unit} -> bool
  val restore_modules : HolbuildRemoteCache.t -> (unit -> unit) -> (string * string) list ->
    HolbuildBuildExecTheoryActions.module_reference list -> bool
end =
struct

structure Actions = HolbuildBuildExecTheoryActions
structure Modules = HolbuildBuildExecWorkerModules
structure Verify = HolbuildModuleVerification
structure ProofSetup = HolbuildBuildExecProofSetup
structure Scheduling = HolbuildBuildExecScheduling
structure Path = OS.Path
structure Base = HolbuildBuildExecBase
structure Cache = HolbuildRemoteCache
structure Backend = HolbuildCacheBackend
structure LocalCache = HolbuildCache
structure Storage = HolbuildBuildExecCheckpointStorage
structure KV = HolbuildKVCodec

val header = "holbuild-shared-probe-generation-v1"

fun key attempt family reference =
  HolbuildHash.string_sha256 (KV.render [header, attempt, family, reference])

type module_source = {id : string, path : string, digest : string}

fun module_index (modules : Actions.module_reference list) =
  let
    fun compare ((a, b), (c, d)) =
      case String.compare (a, c) of EQUAL => String.compare (b, d) | order => order
    fun insert ({id, digest, file}, entries) = Redblackmap.insert (entries, (id, file), digest)
  in List.foldr insert (Redblackmap.mkDict compare) modules end

fun module_digest index id path =
  Redblackmap.peek (index, (Actions.module_id_hex id, Path.file path))

fun checked_digest stop path =
  HolbuildFileUtil.checked_regular_sha256 stop {source = path, copy_to = NONE}

fun module_inspector stop store =
  Verify.inspect_with_stamp {store = store, read_id = Verify.read_id, read_sha256 = checked_digest stop}

fun verified_size stop inspect ({id, path, digest} : module_source) =
  let
    fun matches {id = actual, sha256} = actual = SOME id andalso sha256 = digest
    fun direct () =
      case Verify.read_uncached (checked_digest stop) path of
          SOME value => if matches value then SOME (Position.toString (OS.FileSys.fileSize path)) else NONE
        | NONE => NONE
  in
    stop ();
    case inspect (Path.file path) of
        SOME (stamp : HolbuildStatCache.ident, value) =>
          if matches value then SOME (Int.toString (#size stamp)) else direct ()
      | NONE => direct ()
  end handle IO.Io _ => NONE | OS.SysErr _ => NONE

fun publish_using traced on_error remote tc pinned_stores {store, family, handles, stop} attempt =
  let
    fun phase event f =
      if not traced then f ()
      else
        let
          val start = Time.toMicroseconds (Time.now ())
          fun record () = HolbuildStatus.edit_check_timing event start
        in (f () before record ()) handle e => (record (); raise e) end
    val published = ref (Redblackset.empty String.compare)
    fun seen hash = Redblackset.member (!published, hash)
    fun remember hash = published := Redblackset.add (!published, hash)
    fun remember_size hash path =
      Cache.remember_blob remote {sha256 = hash, size = Position.toString (OS.FileSys.fileSize path)}
    val put_blob =
      if isSome (HolbuildHttp.deadline ()) then Cache.put_blob_uncompressed else Cache.put_blob
    fun upload (path, hash) =
      case put_blob remote {hash = hash, src = path} of
          Backend.Published => ()
        | Backend.AlreadyPresent => ()
        | _ => raise Base.Error "could not publish a saved proof point blob"
    fun put (path, hash) =
      if seen hash then ()
      else
        (stop ();
         (if Cache.revalidating (fn () => Cache.blob_confirmed remote hash) then
            remember_size hash path
          else upload (path, hash));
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
    fun present hash =
      let
        val _ = stop ()
        val result = Cache.blob_probe remote hash
        val _ = stop ()
      in result = Cache.BlobPresent end
    fun reuse_module ({digest, ...} : module_source) =
      (stop ();
       if (case Cache.lookup_blob remote digest of
               SOME _ => present digest
             | NONE => Cache.revalidating (fn () => fetch_module_metadata digest))
       then ()
       else raise Base.Error "a saved proof point module is absent or changed")
    fun publish_modules module_store sources =
      let
        val deadline = HolbuildHttp.deadline ()
        fun bounded work item = HolbuildHttp.with_deadline deadline (fn () => work item)
        fun with_pin f =
          if List.exists (fn held => held = module_store) pinned_stores then f ()
          else LocalCache.with_module_store_pin module_store stop f
        fun verify [] = []
          | verify candidates = with_pin (fn () =>
              let val inspect = module_inspector stop module_store
              in map (fn source => (source, verified_size stop inspect source)) candidates end)
        val verified = phase "probe_state_verify" (fn () => verify (List.filter (not o seen o #digest) sources))
        val (local_files, other_files) = List.partition (isSome o #2) verified
        (* Prefer a verified source when several paths name the same digest. *)
        fun unique ((source as {digest, ...}, size), (digests, work)) =
          if Redblackset.member (digests, digest) then (digests, work)
          else (Redblackset.add (digests, digest), (source, size, ref false) :: work)
        val (_, jobs) = List.foldl unique (Redblackset.empty String.compare, []) (local_files @ other_files)
        val jobs = rev jobs
        fun probe ({digest, ...}, size, done) =
          if (isSome size orelse isSome (Cache.lookup_blob remote digest)) andalso present digest then
            (Option.app (fn n => Cache.remember_blob remote {sha256 = digest, size = n}) size;
             done := true)
          else ()
        fun transfer [] = ()
          | transfer candidates = with_pin (fn () =>
              let
                val inspect = module_inspector stop module_store
                fun send (source as {path, digest, ...}, _, done) =
                  if isSome (verified_size stop inspect source) then
                    (upload (path, digest); stop (); done := true)
                  else ()
              in Scheduling.transfer_all (bounded send) candidates end)
        fun publish () =
          let
            val _ = phase "probe_state_head" (fn () =>
              ProofSetup.parallel_all Scheduling.remote_probe_width (bounded probe) jobs)
            val missing = List.filter (fn (_, _, done) => not (!done)) jobs
            val uploads = List.filter (isSome o #2) missing
            val _ = phase "probe_state_put" (fn () => transfer uploads)
            fun reuse (source, _, done) = (reuse_module source; done := true)
          in
            phase "probe_state_fetch" (fn () =>
              Scheduling.transfer_all (bounded reuse) (List.filter (fn (_, _, done) => not (!done)) missing))
          end
        fun record () = List.app (fn ({digest, ...}, _, done) => if !done then remember digest else ()) jobs
      in
        (publish () handle e => (record (); raise e)) before record ()
      end
    fun point attempt line =
      let val fields = String.fields (fn c => c = #"\t") line in
        if KV.find "state" fields <> SOME "saved" then ()
        else
          let
            val reference = Actions.probe_generation_reference fields
            val generation = Actions.probe_generation_path store family reference
            val {states, modules, ...} = phase "probe_state_generation_read" (fn () =>
              Actions.probe_generation store family reference)
            val chain = map (Actions.store_path store family) states
            val module_store = Base.module_store tc
            val sources = phase "probe_state_lookup" (fn () =>
              let
                val index = module_index modules
                fun module_source (id, path) =
                  if Path.dir path = module_store andalso Actions.heap_module_name (Path.file path) then
                    case module_digest index id path of
                        SOME digest => {id = id, path = path, digest = digest}
                      | NONE => raise Base.Error "missing saved proof point module record"
                  else raise Base.Error "a saved proof point references a module outside its toolchain store"
              in map module_source (Actions.chain_module_ids chain) end)
            val _ = phase "probe_state_chain" (fn () => ListPair.appEq put (chain, states))
            val _ = publish_modules module_store sources
            val digest = phase "probe_state_generation_blob" (fn () =>
              let val digest =
                    if isSome (HolbuildHttp.deadline ()) then checked_digest stop generation
                    else HolbuildHash.file_sha256 generation
              in put (generation, digest); digest end)
            val heap_role =
              case Actions.probe_deps_heap generation states of
                  SOME sha => [("deps-heap", sha, "")]
                | NONE => []
            val entry = HolbuildBuildExecSharedCheckpoints.shared_manifest header NONE
              (("generation", digest, "") ::
                map (fn sha => ("state", sha, "")) states @ heap_role @
                map (fn row => ("module", #digest row, #file row)) modules)
          in
            stop ();
            case phase "probe_state_manifest" (fn () =>
              Cache.publish_action remote {key = key attempt family reference, text = entry}) of
                Backend.Published => ()
              | Backend.AlreadyPresent => ()
              | _ => raise Base.Error "could not publish a saved proof point generation"
          end
      end
  in List.app (fn line => point attempt line handle e => on_error e) handles end

fun publish_for_attempt remote tc pinned_stores request attempt =
  publish_using false (fn e => raise e) remote tc pinned_stores request attempt

fun publish traced remote tc request =
  let
    fun warn Thread.Interrupt = raise Thread.Interrupt
      | warn e = (#stop request (); Base.warn ("could not publish a saved proof point: " ^ General.exnMessage e))
  in Option.app (publish_using traced warn remote tc [] request) (OS.Process.getEnv "HOLBUILD_PROBE_LEASE") end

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
    val index = module_index modules
    val inspectors = ref (Redblackmap.mkDict String.compare)
    fun match_file store source =
      let
        val inspect =
          case Redblackmap.peek (!inspectors, store) of
              SOME found => found
            | NONE =>
                let val fresh = module_inspector stop store
                in inspectors := Redblackmap.insert (!inspectors, store, fresh); fresh end
      in isSome (verified_size stop inspect source) end
    fun located (id, path) =
      case module_digest index id path of
          NONE => raise Missing
        | SOME digest =>
            let
              val _ = Base.ensure_parent path
              val store = OS.FileSys.fullPath (Path.dir path)
              val _ = if Path.dir store = OS.FileSys.fullPath (Base.module_stores ()) andalso
                         Actions.heap_module_name (Path.file path)
                      then () else raise Missing
            in
              (store, {id = id, path = path, digest = digest})
            end
    (* The caller holds STORE's writer lock. *)
    fun install_modules store sources =
      let
        val staging = Actions.store_temp (OS.Path.concat (store, ".restore"))
        val deadline = HolbuildHttp.deadline ()
        (* Guards the inspectors and, against this process, the store's pin lock. *)
        val mutex = Mutex.mutex ()
        fun exclusively f =
          (Mutex.lock mutex; f () before Mutex.unlock mutex)
          handle e => (Mutex.unlock mutex; raise e)
        fun install (source as {id, path, digest} : module_source) =
          HolbuildHttp.with_deadline deadline (fn () =>
            let
              val name = OS.Path.file path
              val tmp = OS.Path.concat (staging, name)
              fun replace () =
                (stop ();
                 if match_file store source then ()
                 else case LocalCache.try_with_module_store_mutation store
                             (fn () => OS.FileSys.rename {old = tmp, new = path}) of
                          SOME () => ()
                        | NONE => (OS.Process.sleep (Time.fromMilliseconds 50); replace ()))
            in
              stop ();
              if exclusively (fn () => match_file store source) then ()
              else
                (fetch remote digest tmp;
                 stop ();
                 if Actions.module_file_id tmp <> SOME id then raise Missing
                 else if Modules.install_module store {src = tmp, name = name} then ()
                 else exclusively replace;
                 Base.remove_file tmp)
            end)
        fun remove_staging () = HolbuildRemoveTree.remove_untrusted staging
      in
        Base.ensure_dir staging;
        (ProofSetup.parallel_all Scheduling.remote_probe_width install sources
         before remove_staging ())
        handle e => (remove_staging (); raise e)
      end
    (* Eviction may replace STORE until its writer lock is held, so the
       locked pass checks all of SOURCES again. *)
    fun restore_store store sources =
      (stop ();
       if LocalCache.with_module_store_writer store
            {busy = fn () => false,
             held = fn lock =>
               HolbuildFileLock.at_path lock andalso (install_modules store sources; true)}
       then ()
       else (OS.Process.sleep (Time.fromMilliseconds 50); restore_store store sources))
    fun restore_stores [] = ()
      | restore_stores (wanted as (store, _) :: _) =
          let
            val (here, rest) = List.partition (fn (other, _) => other = store) wanted
            val sources = map #2 here
          in
            if null (List.filter (not o match_file store) sources) then ()
            else restore_store store sources;
            restore_stores rest
          end
  in (restore_stores (map located loaded); true) handle Missing => (stop (); false) end

end
