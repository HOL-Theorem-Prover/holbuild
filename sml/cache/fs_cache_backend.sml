structure HolbuildFSCacheBackend : HOLBUILD_FS_CACHE_BACKEND =
struct

structure Path = OS.Path
structure FS = OS.FileSys
structure TheoryManifest = HolbuildTheoryCacheManifest
structure Stats = HolbuildCacheRequestStats

exception Error of string

datatype t = FSCache of {root : string}

fun filesystem root = FSCache {root = root}

fun default () =
  filesystem (HolbuildCacheConfig.cache_root ())
  handle HolbuildCacheConfig.Error msg => raise Error msg

fun root (FSCache {root}) = root

val path_exists = HolbuildFileUtil.path_exists
val ensure_dir = HolbuildFileUtil.ensure_dir
val ensure_parent = HolbuildFileUtil.ensure_parent

fun temp_near path =
  HolbuildTempPath.near path ".tmp"

val remove_file = HolbuildFileUtil.remove_file
val rename_replace = HolbuildFileUtil.rename_replace

val read_text = HolbuildFileUtil.read_text

fun copy_binary_using prepare copying install src dst =
  let
    val input = BinIO.openIn src
      handle e => raise Error ("could not read " ^ src ^ ": " ^ General.exnMessage e)
    val _ = prepare dst
    val tmp = temp_near dst
    val output = BinIO.openOut tmp
      handle e => (BinIO.closeIn input; raise Error ("could not write " ^ dst ^ ": " ^ General.exnMessage e))
    fun close_input () = BinIO.closeIn input handle _ => ()
    fun close_output () = BinIO.closeOut output handle _ => ()
    fun loop () =
      let val chunk = BinIO.inputN(input, 65536)
      in
        if Word8Vector.length chunk = 0 then ()
        else (BinIO.output(output, chunk); loop ())
      end
  in
    (copying (fn () => (loop (); BinIO.closeIn input; BinIO.closeOut output));
     install {old = tmp, new = dst})
    handle e => (close_input (); close_output (); remove_file tmp; raise e)
  end

val copy_binary = copy_binary_using ensure_parent (fn f => f ()) rename_replace

fun link_or_copy {src, dst} =
  copy_binary src dst
  handle Error msg => raise Error msg
       | e => raise Error ("could not link or copy " ^ src ^ " to " ^ dst ^ ": " ^ General.exnMessage e)

fun file_hash_matches path hash =
  path_exists path andalso Stats.timed Stats.Hash (fn () => HolbuildHash.file_sha256 path) = hash
  handle _ => false

fun actions_dir cache = Path.concat(root cache, "actions")
fun blobs_dir cache = Path.concat(root cache, "blobs")
fun tmp_dir cache = Path.concat(root cache, "tmp")
fun locks_dir cache = Path.concat(root cache, "locks")
fun action_locks_dir cache = Path.concat(root cache, "action-locks")

fun action_dir cache key = Path.concat(actions_dir cache, key)
fun action_manifest cache key = Path.concat(action_dir cache key, "manifest")
fun blob_path cache hash = Path.concat(blobs_dir cache, hash)

(* Automatic GC triggers on the bytes written into a cache since its last GC:
   the sum of the root's journal, where each command that wrote appends one
   line at exit, plus what this process has written and not yet appended.
   Every GC replaces the journal with 0. *)
val growth = ref (Redblackmap.mkDict String.compare : (string, Position.int) Redblackmap.dict)
val growth_lock = Mutex.mutex ()

fun with_growth f =
  (Mutex.lock growth_lock;
   (f () before Mutex.unlock growth_lock) handle e => (Mutex.unlock growth_lock; raise e))

fun add_growth cache bytes =
  with_growth (fn () =>
    growth := Redblackmap.insert (!growth, root cache,
                                   bytes + Option.getOpt (Redblackmap.peek (!growth, root cache), 0)))

fun take_growth root =
  with_growth (fn () =>
    case Redblackmap.peek (!growth, root) of
        NONE => 0
      | SOME bytes => (growth := #1 (Redblackmap.remove (!growth, root)); bytes))

fun growth_journal cache = Path.concat(locks_dir cache, "gc-growth.journal")

(* One short O_APPEND write per command, so concurrent commands need no lock;
   a line lost to a concurrent reset only delays the next trigger. *)
fun flush_growth () =
  let
    val pending = with_growth (fn () => Redblackmap.listItems (!growth) before
                                         growth := Redblackmap.mkDict String.compare)
    fun append (root, bytes) =
      let
        val path = growth_journal (filesystem root)
        val _ = ensure_parent path
        val output = TextIO.openAppend path
      in
        TextIO.output (output, Position.toString bytes ^ "\n") handle e => (TextIO.closeOut output; raise e);
        TextIO.closeOut output
      end
      handle IO.Io _ => () | OS.SysErr _ => ()
  in
    List.app append (List.filter (fn (_, bytes) => bytes > 0) pending)
  end

fun growth_since_gc cache =
  let
    val journal =
      List.foldl (fn (line, sum) => sum + Option.getOpt (Position.fromString line, 0))
                 0 (String.tokens (fn c => c = #"\n") (read_text (growth_journal cache)))
      handle IO.Io _ => 0
  in
    journal + with_growth (fn () => Option.getOpt (Redblackmap.peek (!growth, root cache), 0))
  end

fun discard_growth cache = ignore (take_growth (root cache))

(* Overwritten in place: a locks/ directory full or written by older holbuild
   versions may refuse the new name an atomic replace needs, and GC must still
   run there. A lost reset only makes the next automatic GC come early. *)
fun reset_growth cache =
  (ignore (take_growth (root cache));
   HolbuildFileUtil.write_text (growth_journal cache) "0\n"
   handle IO.Io _ => () | OS.SysErr _ => ())

val manifest_growth_bytes : Position.int = 1048576

fun ensure_layout cache =
  (ensure_dir (actions_dir cache); ensure_dir (blobs_dir cache); ensure_dir (tmp_dir cache))

fun take_token s =
  let
    fun loop i =
      if i >= size s then i
      else
        case String.sub(s, i) of
            #" " => i
          | #"\t" => i
          | #"\n" => i
          | _ => loop (i + 1)
  in
    String.substring(s, 0, loop 0)
  end

fun blob_token line =
  case String.tokens Char.isSpace line of
      ["blob", _, hash] => SOME hash
    | _ => Option.map take_token (HolbuildKVCodec.value "blob" line)

(* Only a SHA-256 name is a blob: any other token would name a path outside blobs/. *)
fun blob_ref line = Option.mapPartial (Option.filter HolbuildHash.valid_sha256) (blob_token line)

fun app_manifest_blobs f text =
  List.app (Option.app f o blob_ref) (HolbuildKVCodec.lines text)

fun refresh_mtime path =
  (Posix.FileSys.utime (path, NONE); true)
  handle e as OS.SysErr (_, SOME err) => if err = Posix.Error.noent then false else raise e

fun touch path = ignore (refresh_mtime path) handle OS.SysErr _ => ()

val action_commit_mutex = Mutex.mutex ()
fun action_commit_path cache = Path.concat(action_locks_dir cache, "commit.lock")

fun after_action_commit_mutex f =
  (f () before Mutex.unlock action_commit_mutex)
  handle e => (Mutex.unlock action_commit_mutex; raise e)

fun use_commit_lock f lock =
  (f () before HolbuildFileLock.release lock)
  handle e => (HolbuildFileLock.release lock; raise e)

fun with_action_commit_lock acquire cache f =
  (Mutex.lock action_commit_mutex;
   after_action_commit_mutex (fn () => use_commit_lock f (acquire {path = action_commit_path cache})))

fun with_shared_action_commit cache f =
  with_action_commit_lock HolbuildFileLock.acquire_shared_path_wait cache f

fun action_inventory_time cache =
  with_action_commit_lock HolbuildFileLock.acquire_exclusive_path_wait cache (fn () =>
    let val dir = blobs_dir cache
    in
      (* Sample on the same filesystem as the blobs. *)
      if refresh_mtime dir then FS.modTime dir else Time.zeroTime
    end)

fun try_evict_action_blobs cache f =
  if Mutex.trylock action_commit_mutex then
    after_action_commit_mutex (fn () =>
      Option.map (use_commit_lock f)
        (HolbuildFileLock.try_acquire_path {path = action_commit_path cache, obsolete_kind = NONE}))
  else NONE

fun verify_blob cache hash = file_hash_matches (blob_path cache hash) hash

structure Mode = Posix.FileSys.S
structure Stat = Posix.FileSys.ST

val blob_mode = Mode.flags [Mode.irusr, Mode.irgrp, Mode.iroth]
val write_bits = Mode.flags [Mode.iwusr, Mode.iwgrp, Mode.iwoth]

fun refresh_resident_blob cache hash =
  let val blob = blob_path cache hash
      fun protect () =
        if Stat.isReg (Posix.FileSys.lstat blob) then Posix.FileSys.chmod (blob, blob_mode)
        else ()
      fun refresh () =
        refresh_mtime blob
        handle e as OS.SysErr (_, SOME err) =>
          if err = Posix.Error.acces orelse err = Posix.Error.perm then true else raise e
  in
    verify_blob cache hash andalso
    ((protect () handle OS.SysErr _ => ()); refresh ())
  end

fun install_blob cache hash (request as {old, ...}) =
  let
    fun install () =
      Stats.timed Stats.Place (fn () => (Posix.FileSys.link request; remove_file old; HolbuildCacheBackend.Published))
      handle e as OS.SysErr (_, err) =>
        if err = SOME Posix.Error.xdev then raise e
        else if refresh_resident_blob cache hash orelse
                (* A concurrent repair may have replaced a corrupt resident. *)
                (err = SOME Posix.Error.exist andalso refresh_resident_blob cache hash) then
          Stats.timed Stats.Place (fn () => (remove_file old; HolbuildCacheBackend.AlreadyPresent))
        else Stats.timed Stats.Place (fn () => (FS.rename request; HolbuildCacheBackend.Published))
  in
    Posix.FileSys.chmod (old, blob_mode);
    Posix.FileSys.utime (old, NONE);
    install ()
  end

fun commit_blob cache hash request =
  with_shared_action_commit cache (fn () => install_blob cache hash request)

(* src is a local filesystem path containing bytes to store under hash. *)
fun publish_blob_using install cache {hash, src} =
  let
    val blob = blob_path cache hash
    val _ =
      if file_hash_matches src hash then ()
      else raise Error ("blob SHA256 mismatch: expected " ^ hash)
  in
    if refresh_resident_blob cache hash then HolbuildCacheBackend.AlreadyPresent
    else
      case copy_binary_using ensure_parent (Stats.timed Stats.Place) (install hash) src blob of
          HolbuildCacheBackend.Published =>
            if verify_blob cache hash then
              (add_growth cache (FS.fileSize blob); HolbuildCacheBackend.Published)
            else HolbuildCacheBackend.Conflict blob
        | result => result
  end
  handle Error msg => HolbuildCacheBackend.Conflict msg
       | e => HolbuildCacheBackend.Conflict (General.exnMessage e)

fun publish_blob cache = publish_blob_using (commit_blob cache) cache

(* A first install needs no bump: nothing derived rests on a manifest that
   wasn't there. fcntl probes must take the mutex to avoid dropping this
   process's own lock. *)
val manifest_mutex = Mutex.mutex ()
val bump_counts : (HolbuildCacheBackend.manifest_bump * int) list ref = ref []
fun manifest_bumps () = !bump_counts
(* Beside commit.lock: a full flat locks directory must not stop publication. *)
fun manifest_lock_path cache = Path.concat(action_locks_dir cache, "manifests.lock")
fun manifest_generation_path cache = Path.concat(action_locks_dir cache, "manifests.generation")
fun manifest_journal_path cache = Path.concat(action_locks_dir cache, "manifests.journal-v1")
(* Held shared by a fleet worker while an older release that doesn't bump the generation runs. *)
fun legacy_manifest_lock_path cache = Path.concat(action_locks_dir cache, "legacy-manifests.lock")

fun manifest_generation cache = SOME (read_text (manifest_generation_path cache)) handle IO.Io _ => NONE

(* With no space for a new token, dropping the old one leaves readers unsettled. *)
fun bump_generation cache =
  let
    val path = manifest_generation_path cache
    val generation = HolbuildTempPath.suffix ()
  in
    (HolbuildFileUtil.write_text_atomic path generation; SOME generation)
    handle e =>
      ((FS.remove path handle OS.SysErr (_, SOME err) => if err = Posix.Error.noent then () else raise e);
       NONE)
  end

fun test_gate variable =
  case OS.Process.getEnv variable of
      SOME path => ignore (read_text path)
    | NONE => ()

fun with_manifest_lock cache f =
  let
    val _ = Mutex.lock manifest_mutex
    fun unlock () = Mutex.unlock manifest_mutex
    val lock = HolbuildFileLock.acquire_exclusive_path_wait {path = manifest_lock_path cache}
      handle e => (unlock (); raise e)
    fun release () = (HolbuildFileLock.release lock; unlock ())
  in
    f () before release ()
    handle e => (release (); raise e)
  end

fun mutate_manifests cache {cause, entry} f =
  let
    val current = manifest_generation cache
    fun increment [] = [(cause, 1)]
      | increment ((entry as (counted, n)) :: rest) =
          if counted = cause then (counted, n + 1) :: rest
          else entry :: increment rest
    val next = bump_generation cache
    val _ = bump_counts := increment (!bump_counts)
    val _ = test_gate "HOLBUILD_TEST_MANIFEST_BUMPED_GATE"
    fun warn e =
      HolbuildBoundedOutput.text (TextIO.stdErr,
        "holbuild: warning: manifest journal append failed: " ^ General.exnMessage e ^ "\n")
  in
    (HolbuildManifestJournal.append (manifest_journal_path cache) {current = current, next = next, cause = cause, entry = entry}
     handle e as IO.Io _ => warn e | e as OS.SysErr _ => warn e);
    f () before test_gate "HOLBUILD_TEST_MANIFEST_MUTATED_GATE"
  end

fun with_manifest_mutation cache mutation f = with_manifest_lock cache (fn () => mutate_manifests cache mutation f)

fun check_manifest_fence cache anchor intersects =
  let
    open HolbuildCacheBackend
    val generation = manifest_generation cache
    val lock_paths = [manifest_lock_path cache, legacy_manifest_lock_path cache]
    fun settled () =
      Mutex.trylock manifest_mutex andalso
      (not (List.exists (fn path => HolbuildFileLock.is_locked {path = path}) lock_paths)
       before Mutex.unlock manifest_mutex)
  in
    if not (settled ()) then ManifestsBusy
    else
      case generation of
          NONE => ManifestUnfenced "missing-generation"
        | SOME generation =>
            let
              val checked = HolbuildManifestJournal.check (manifest_journal_path cache)
                {generation = generation, anchor = anchor, intersects = intersects, settled = settled}
            in
              if manifest_generation cache = SOME generation then checked else ManifestsBusy
            end
  end

fun settle_manifest_fence cache =
  let
    open HolbuildCacheBackend
    val journal = manifest_journal_path cache
    fun repair () =
      if HolbuildFileLock.is_locked {path = legacy_manifest_lock_path cache} then false
      else
        case HolbuildManifestJournal.head journal of
            SOME {generation, ...} => if manifest_generation cache = SOME generation then true else reset ()
          | NONE => reset ()
    and reset () =
      HolbuildManifestJournal.can_append journal andalso
      (mutate_manifests cache {cause = Settle, entry = Reset} (fn () => ()); true)
    fun try_repair () =
      case HolbuildFileLock.try_acquire_path {path = manifest_lock_path cache, obsolete_kind = NONE} of
          NONE => false
        | SOME lock =>
            (repair () handle e => (HolbuildFileLock.release lock; raise e)) before HolbuildFileLock.release lock
    fun did_repair () =
      Mutex.trylock manifest_mutex andalso
      ((try_repair () handle e => (Mutex.unlock manifest_mutex; raise e)) before Mutex.unlock manifest_mutex)
  in
    if did_repair () then check_manifest_fence cache NONE (fn _ => false) else ManifestsBusy
  end
  handle IO.Io _ => HolbuildCacheBackend.ManifestUnfenced "settle-io"
       | OS.SysErr _ => HolbuildCacheBackend.ManifestUnfenced "settle-io"
       | HolbuildFileLock.Error _ => HolbuildCacheBackend.ManifestUnfenced "settle-lock"

fun install_manifest check cache key {old, new} =
  (check ();
   if ((Posix.FileSys.link {old = old, new = new}; true) handle OS.SysErr _ => false)
   then remove_file old
   else
    with_manifest_mutation cache {cause = HolbuildCacheBackend.Replace, entry = HolbuildCacheBackend.Key key}
      (fn () => (check (); rename_replace {old = old, new = new})))

(* A worker inventory must start before the blob refresh or after the manifest
   rename, so it sees either a recent blob or the manifest's reference. *)
fun write_action_checked check cache repair {key, text} =
  let
    val path = action_manifest cache key
    val _ = ensure_parent path
    val tmp = temp_near path
    val output = TextIO.openOut tmp
      handle e => raise Error ("could not write " ^ path ^ ": " ^ General.exnMessage e)
    fun close_output () = TextIO.closeOut output handle _ => ()
    fun refresh hash =
      if not (HolbuildHash.valid_sha256 hash) then raise Error ("invalid cache blob name: " ^ hash)
      else if refresh_mtime (blob_path cache hash) then ()
      else
        case repair hash of
            NONE => raise Error ("cache blob missing: " ^ hash)
          | SOME src =>
              (case publish_blob_using (install_blob cache) cache {hash = hash, src = src} of
                   HolbuildCacheBackend.Conflict msg => raise Error msg
                 | _ => ())
  in
    (HolbuildBoundedOutput.text (output, text);
     TextIO.closeOut output;
     with_shared_action_commit cache (fn () =>
       (List.app (Option.app refresh o blob_token) (HolbuildKVCodec.lines text);
        install_manifest check cache key {old = tmp, new = path})))
    handle e => (close_output (); remove_file tmp; raise e)
  end before add_growth cache manifest_growth_bytes

fun write_action_repair cache = write_action_checked (fn () => ()) cache
fun write_action cache = write_action_repair cache (fn _ => NONE)

fun entry_present path =
  (ignore (Posix.FileSys.lstat path); true)
  handle e as OS.SysErr (_, SOME err) =>
    if err = Posix.Error.noent orelse err = Posix.Error.notdir then false else raise e

fun action_present cache key = entry_present (action_manifest cache key)

(* Skip taking the lock for an absent manifest. A concurrent remover may
   win while we wait, so check again before bumping the generation. *)
fun remove_action cache cause key =
  let val path = action_manifest cache key
  in
    if entry_present path then
      with_manifest_lock cache (fn () =>
        if entry_present path then
          mutate_manifests cache {cause = cause, entry = HolbuildCacheBackend.Key key} (fn () => remove_file path)
        else ())
    else ()
  end

fun get_action cache key =
  let val text = read_text (action_manifest cache key)
  in Stats.local_hits Stats.Manifest 1; SOME text end
  handle _ => NONE

fun touch_action cache key =
  (Option.app (app_manifest_blobs (touch o blob_path cache)) (get_action cache key);
   touch (action_manifest cache key))

fun existing_action_result cache policy key expected actual =
  case policy of
      HolbuildCacheBackend.PutIfAbsent => HolbuildCacheBackend.Conflict (action_manifest cache key)
    | HolbuildCacheBackend.PutIfAbsentOrSame =>
        if actual = expected then HolbuildCacheBackend.AlreadyPresent
        else
          let
            val incoming = TheoryManifest.cache_manifest_contract key expected
            fun replace () =
              (write_action cache {key = key, text = expected}; HolbuildCacheBackend.Published)
          in
            if TheoryManifest.retired_theory_manifest key actual then replace ()
            else
              let val resident = TheoryManifest.cache_manifest_contract key actual
              in
                if #non_timeout_text resident <> #non_timeout_text incoming then
                  if TheoryManifest.stronger_but_for_dat key expected actual then replace ()
                  else HolbuildCacheBackend.Conflict (action_manifest cache key)
                else if TheoryManifest.timeout_at_least_as_strong
                          (#proof_timeout resident) (#proof_timeout incoming) then
                  HolbuildCacheBackend.AlreadyPresent
                else replace ()
              end
          end
          handle TheoryManifest.Error _ =>
            HolbuildCacheBackend.Conflict (action_manifest cache key)

fun has_blob cache hash = path_exists (blob_path cache hash)

(* Return only hashes whose resident bytes match, without a process per blob. *)
fun verified_blobs cache hashes =
  let
    fun external chunk =
      Option.map
        (fn digests => List.mapPartial
          (fn (hash, digest) => if hash = digest then SOME hash else NONE)
          (ListPair.zipEq (chunk, digests)))
        (HolbuildHash.all_files_sha256 (map (blob_path cache) chunk))
    fun verify chunk =
      case external chunk of
          SOME valid => valid
        | NONE =>
            let val present = List.filter (has_blob cache) chunk
            in
              (* A missing last file must not trigger native hashing of the
                 preceding files before another fallback hashes them again. *)
              case if length present < length chunk then external present else NONE of
                  SOME valid => valid
                | NONE => List.filter (verify_blob cache) present
            end
    fun loop [] acc = List.concat (rev acc)
      | loop remaining acc =
          let val n = Int.min (256, length remaining)
          in loop (List.drop (remaining, n)) (verify (List.take (remaining, n)) :: acc) end
  in loop hashes [] end

(* Blobs up to this size are copied through memory, a theory's outputs
   among them.  Without libcrypto, only those HolbuildHash would hash in
   SML from a file too. *)
fun memory_copy_limit () : Position.int =
  if HolbuildHash.uses_libcrypto () then 16777216
  else Position.fromInt HolbuildHash.external_hash_limit

fun read_binary path =
  let val input = BinIO.openIn path
  in BinIO.inputAll input before BinIO.closeIn input
     handle e => (BinIO.closeIn input; raise e)
  end

fun write_binary_using prepare install path bytes =
  let
    val _ = prepare path
    val tmp = temp_near path
    val output = BinIO.openOut tmp
      handle e => raise Error ("could not write " ^ path ^ ": " ^ General.exnMessage e)
    fun close_output () = BinIO.closeOut output handle _ => ()
  in
    (HolbuildBoundedOutput.binary (output, bytes);
     BinIO.closeOut output;
     install {old = tmp, new = path})
    handle e => (close_output (); remove_file tmp; raise e)
  end

local
exception BlobMismatch

fun fetch_blob_using prepare install cache {hash, dst} =
  let
    val blob = blob_path cache hash
    fun hit () = (Stats.local_hits Stats.Blob 1; HolbuildCacheBackend.Hit)
    fun checked_install (paths as {old, ...}) =
      if file_hash_matches old hash then Stats.timed Stats.Place (fn () => install paths) else raise BlobMismatch
  in
    if not (path_exists blob) then HolbuildCacheBackend.Miss
    else if FS.fileSize blob < memory_copy_limit () then
      (* The bytes hashed are the bytes written, so the copy isn't read back. *)
      let val bytes = read_binary blob
      in
        if Stats.timed Stats.Hash (fn () => HolbuildHash.string_sha256 (Byte.bytesToString bytes)) = hash
        then (Stats.timed Stats.Place (fn () => write_binary_using prepare install dst bytes); hit ())
        else raise BlobMismatch
      end
    else if HolbuildHash.uses_libcrypto () then
      let
        val _ = prepare dst
        val tmp = temp_near dst
        fun copy () =
          let val digest = Stats.timed Stats.Hash (fn () =>
                HolbuildFileUtil.checked_regular_sha256 (fn () => ()) {source = blob, copy_to = SOME tmp})
          in
            if digest = hash then Stats.timed Stats.Place (fn () => install {old = tmp, new = dst})
            else raise BlobMismatch
          end
      in
        (copy () handle e => (remove_file tmp; raise e));
        hit ()
      end
    else
      (copy_binary_using prepare (Stats.timed Stats.Place) checked_install blob dst; hit ())
  end
  handle BlobMismatch => raise BlobMismatch
       | Error msg => HolbuildCacheBackend.Corrupt msg
       | e => HolbuildCacheBackend.Corrupt (General.exnMessage e)

in
fun fetch_blob_with_parent prepare cache (request as {hash, dst}) =
  fetch_blob_using prepare rename_replace cache request
  handle BlobMismatch =>
    (remove_file dst; HolbuildCacheBackend.Corrupt ("cache blob SHA256 mismatch: " ^ hash))

val fetch_blob = fetch_blob_with_parent ensure_parent
val fetch_blob_in_directory = fetch_blob_with_parent ignore

fun with_staged_blobs cache requests install =
  let
    val staged = ref []
    fun stage request =
      let fun keep {old, ...} = staged := (request, old) :: !staged
      in fetch_blob_using ensure_parent keep cache request = HolbuildCacheBackend.Hit
         handle BlobMismatch => false
      end
    fun place (request as {dst, ...}) =
      let
        fun move [] = raise Error ("no staged copy for " ^ dst)
          | move ((pending, path) :: rest) =
              if pending = request then
                (Stats.timed Stats.Place (fn () => rename_replace {old = path, new = dst}); rest)
              else (pending, path) :: move rest
      in staged := move (!staged) end
    fun clean () = List.app (remove_file o #2) (!staged)
    fun run () =
      if List.all stage requests then (staged := rev (!staged); SOME (install place)) else NONE
  in
    (run () before clean ()) handle e => (clean (); raise e)
  end
end

fun restore_blob cache (request as {hash, dst}) =
  let
    exception UseCopy
    exception BlobMissing
    fun from_blob f =
      f () handle OS.SysErr (_, err) =>
        if err = SOME Posix.Error.noent then raise BlobMissing else raise UseCopy
    fun writable st = Mode.anySet (write_bits, Stat.mode st)
    fun restore () =
      let
        val blob = blob_path cache hash
        val st = from_blob (fn () => Posix.FileSys.lstat blob)
        val _ =
          if Stat.isReg st andalso writable st then
            (Posix.FileSys.chmod (blob, blob_mode) handle OS.SysErr _ => raise UseCopy)
          else ()
        val _ = ensure_parent dst
        val tmp = temp_near dst
        fun install () =
          let
            val _ = Stats.timed Stats.Place (fn () => from_blob (fn () => Posix.FileSys.link {old = blob, new = tmp}))
            val linked = Posix.FileSys.lstat tmp
          in
            if not (Stat.isReg linked) orelse writable linked then raise UseCopy
            else if not (file_hash_matches tmp hash) then
              HolbuildCacheBackend.Corrupt ("cache blob SHA256 mismatch: " ^ hash)
            else (Stats.timed Stats.Place (fn () => FS.rename {old = tmp, new = dst});
                  Stats.local_hits Stats.Blob 1; HolbuildCacheBackend.Hit)
          end
      in
        (* A rename onto the same inode can leave the temporary link in place. *)
        (install () before remove_file tmp)
        handle e => (remove_file tmp; raise e)
      end
  in
    (if OS.Process.getEnv "HOLBUILD_NO_BLOB_HARDLINKS" = SOME "1" then fetch_blob cache request
     else restore ())
    handle UseCopy => fetch_blob cache request
         | BlobMissing => HolbuildCacheBackend.Miss
         | OS.SysErr (msg, _) => HolbuildCacheBackend.Corrupt msg
  end

(* Transfer owns src and verified it before returning Hit. On another
   filesystem the publisher copies and verifies it again. *)
fun consume_verified_blob cache (request as {hash, src}) =
  let val blob = blob_path cache hash
  in
    (ensure_parent blob;
     case commit_blob cache hash {old = src, new = blob} of
         HolbuildCacheBackend.Published =>
           (add_growth cache (FS.fileSize blob); HolbuildCacheBackend.Published)
       | result => result)
    handle e as OS.SysErr (_, SOME err) =>
      if err = Posix.Error.xdev then publish_blob cache request
      else HolbuildCacheBackend.Conflict (General.exnMessage e)
  end
  handle e => HolbuildCacheBackend.Conflict (General.exnMessage e)

(* One lock file per action key, in 256 shards: one flat directory of millions
   of names fills ext4's hash tree, and creating a name in a full leaf fails
   with ENOSPC. GC unlinks stale ones (remove_unheld_action_lock). *)
fun action_lock cache key =
  Path.concat(Path.concat(action_locks_dir cache, String.substring(key, 0, Int.min(2, size key))),
              key ^ ".lock")

(* fcntl locks serialize processes, not threads in one process. *)
val action_mutexes = ref (Redblackmap.mkDict String.compare)
val action_mutexes_lock = Mutex.mutex ()

fun action_mutex cache key =
  let
    val path = action_lock cache key
    val _ = Mutex.lock action_mutexes_lock
    val mutex =
      case Redblackmap.peek (!action_mutexes, path) of
          SOME mutex => mutex
        | NONE =>
            let val mutex = Mutex.mutex ()
            in action_mutexes := Redblackmap.insert (!action_mutexes, path, mutex); mutex end
  in
    Mutex.unlock action_mutexes_lock;
    mutex
  end

fun with_action_mutex cache key f =
  let val mutex = action_mutex cache key
      val _ = Mutex.lock mutex
  in
    (f () before Mutex.unlock mutex)
    handle e => (Mutex.unlock mutex; raise e)
  end

(* fcntl locks don't exclude threads of one process, and closing the remover's
   descriptor would drop a thread's lock, so a path one of this process's
   threads holds or is acquiring stays. The map lock keeps a thread from
   starting to acquire it meanwhile. *)
fun remove_unheld_action_lock path =
  let
    val _ = Mutex.lock action_mutexes_lock
    fun remove () = HolbuildFileLock.remove_unheld {path = path}
    val removed =
      (case Redblackmap.peek (!action_mutexes, path) of
           NONE => remove ()
         | SOME mutex =>
             Mutex.trylock mutex andalso
             ((remove () before Mutex.unlock mutex) handle e => (Mutex.unlock mutex; raise e)))
      handle e => (Mutex.unlock action_mutexes_lock; raise e)
  in
    Mutex.unlock action_mutexes_lock;
    removed
  end

fun with_action_publish_lock strict cache key publish skip =
  with_action_mutex cache key (fn () =>
    case HolbuildFileLock.try_acquire_removable {path = action_lock cache key}
         handle e as HolbuildFileLock.Error _ => if strict then raise e else NONE of
        SOME lock =>
          ((publish () before HolbuildFileLock.release lock)
           handle e => (HolbuildFileLock.release lock; raise e))
      | NONE => skip ())

fun with_action_publish_lock_wait cache key publish =
  with_action_mutex cache key (fn () =>
    let
      val lock = HolbuildFileLock.acquire_removable_wait {path = action_lock cache key}
    in
      (publish () before HolbuildFileLock.release lock)
      handle e => (HolbuildFileLock.release lock; raise e)
    end)

fun put_action_if fits cache policy {key, text} =
  with_action_publish_lock_wait cache key (fn () =>
    if not (fits ()) then HolbuildCacheBackend.Skipped
    else
      case get_action cache key of
          SOME old => existing_action_result cache policy key text old
        | NONE => (write_action cache {key = key, text = text}; HolbuildCacheBackend.Published))

fun put_action cache policy entry = put_action_if (fn () => true) cache policy entry

fun put_run_action check cache (entry as {key, text}) =
  let
    fun publish () =
      (write_action_checked check cache (fn _ => NONE) entry; HolbuildCacheBackend.Published)
    val path = action_manifest cache key
    fun missing_or_mismatched ((_, hash), dangling) =
      let val blob = blob_path cache hash
      in
        not (entry_present blob) orelse
        Stats.timed Stats.Hash (fn () => HolbuildHash.file_sha256 blob) <> hash orelse dangling
      end
    fun dangling old =
      let
        val resident = TheoryManifest.run_manifest_outputs key old
        val expected = map #1 (TheoryManifest.run_manifest_outputs key text)
      in
        TheoryManifest.run_outputs_named expected resident andalso
        List.foldl missing_or_mismatched false resident
      end handle TheoryManifest.Error _ => false
               | IO.Io _ => false
               | OS.SysErr _ => false
  in
    with_action_publish_lock_wait cache key (fn () =>
      case get_action cache key of
          SOME old =>
            if old = text then HolbuildCacheBackend.AlreadyPresent
            else if dangling old then publish ()
            else HolbuildCacheBackend.Conflict path
        | NONE => if entry_present path then HolbuildCacheBackend.Conflict path else publish ())
  end

end
