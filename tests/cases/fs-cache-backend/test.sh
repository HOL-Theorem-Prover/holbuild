#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

export HOLBUILD_NO_BLOB_HARDLINKS=0

tmpdir=$(make_temp_dir)
xdev=
cleanup() {
  cleanup_temp_dir "$tmpdir" "$1"
  [[ -z "$xdev" ]] || cleanup_temp_dir "$xdev" "$1"
}
trap 'cleanup "$?"' EXIT
if [[ -d /dev/shm && -w /dev/shm && "$(stat -c %d /dev/shm)" != "$(stat -c %d "$tmpdir")" ]]; then
  xdev=$(TMPDIR=/dev/shm make_temp_dir)
fi

cat > "$tmpdir/fs-cache-backend-test.sml" <<'SML'
val root =
  case OS.Process.getEnv "HOLBUILD_ROOT" of
      SOME path => path
    | NONE => raise Fail "HOLBUILD_ROOT not set";
val tmp =
  case OS.Process.getEnv "FS_CACHE_BACKEND_TEST_TMP" of
      SOME path => path
    | NONE => raise Fail "FS_CACHE_BACKEND_TEST_TMP not set";
val _ = OS.FileSys.chDir root;
use "sml/holbuild-script.sml";

fun fail message = (TextIO.output (TextIO.stdErr, message ^ "\n");
                    OS.Process.exit OS.Process.failure)
fun assert message condition = if condition then () else fail message
fun join (a, b) = OS.Path.concat (a, b)
fun write_text path text =
  let val out = TextIO.openOut path
  in TextIO.output (out, text); TextIO.closeOut out end
fun replace_text path text = (OS.FileSys.remove path; write_text path text)
fun token_at path = SOME (HolbuildFileUtil.read_text path) handle IO.Io _ => NONE
fun inode path = Posix.FileSys.ST.ino (Posix.FileSys.stat path)
fun mode path = Posix.FileSys.S.toWord (Posix.FileSys.ST.mode (Posix.FileSys.stat path))

local
  open HolbuildCacheBackend
  structure Backend = HolbuildFSCacheBackend
in
fun check_manifest_journal () =
  let
    val cache = Backend.filesystem (join (tmp, "journal-cache"))
    val locks = Backend.action_locks_dir cache
    val journal = join (locks, "manifests.journal-v1")
    val generation = join (locks, "manifests.generation")
    val key = HolbuildHash.string_sha256 "journal action"
    fun install text = Backend.write_action cache {key = key, text = text}
    fun read_rows () =
      map (String.fields (fn c => c = #"\t")) (HolbuildKVCodec.lines (HolbuildFileUtil.read_text journal))
    fun expect cause subject =
      case List.last (read_rows ()) of
          [epoch, _, _, token, name, subject'] =>
            (assert ("wrong journal entry for " ^ manifest_bump_name cause)
               (name = manifest_bump_name cause andalso subject' = subject andalso
                SOME token = token_at generation);
             epoch)
        | _ => fail "invalid journal row"
    fun remove cause =
      (install "manifest\n";
       Backend.remove_action cache cause key;
       ignore (expect cause key);
       assert "remove left the manifest" (Backend.get_action cache key = NONE))
    fun reset cause =
      Backend.with_manifest_mutation cache {cause = cause, entry = Reset} (fn () =>
        (assert "journal callback ran without the manifest lock"
           (Backend.check_manifest_fence cache NONE (fn _ => false) = ManifestsBusy);
         ignore (expect cause "-")))
    fun expect_gap old_token =
      case rev (read_rows ()) of
          _ :: [_, _, _, token, "gap", "-"] :: _ =>
            assert "gap did not record the unmatched token" (token = old_token)
        | _ => fail "the writer did not journal a reset before the mutation"
  in
    install "first\n";
    assert "first install created a journal" (not (OS.FileSys.access (journal, [])));
    install "replacement\n";
    ignore (expect Replace key);
    List.app remove [Outline, OutlinePublish, Rerun, Mismatch, BlobMissing, BadParent,
                     Retired, Transient, Rejected, Drop];
    reset Settle;
    let val before_forget = token_at generation
    in
      reset Forget;
      assert "Forget kept the generation" (before_forget <> token_at generation)
    end;
    write_text generation "legacy-token";
    remove Drop;
    expect_gap "legacy-token";
    let
      val old_epoch = expect Drop key
      val _ = write_text generation "after-partial"
      val out = TextIO.openAppend journal
      val _ = TextIO.output (out, "partial row");
      val _ = TextIO.closeOut out
      val token = valOf (token_at generation)
    in
      remove Drop;
      expect_gap token;
      assert "a torn append retained the old sequence epoch" (expect Drop key <> old_epoch)
    end;
    let
      val old_epoch = expect Drop key
      val fd = Posix.FileSys.openf (journal, Posix.FileSys.O_WRONLY, Posix.FileSys.O.flags [])
      val _ = Posix.FileSys.ftruncate (fd, Position.fromInt (4 * 1024 * 1024))
      val _ = Posix.IO.close fd
    in
      remove Drop;
      assert "rotation retained the old epoch" (expect Drop key <> old_epoch);
      assert "rotation left an oversized journal" (OS.FileSys.fileSize journal < Position.fromInt 2048)
    end;
    OS.FileSys.rename {old = journal, new = journal ^ ".saved"};
    OS.FileSys.mkDir journal;
    install "before failed append\n";
    Backend.remove_action cache Drop key;
    assert "journal I/O failure prevented the manifest drop" (Backend.get_action cache key = NONE);
    OS.FileSys.rmDir journal;
    OS.FileSys.rename {old = journal ^ ".saved", new = journal};
    let val token = valOf (token_at generation)
    in remove Drop; expect_gap token end
  end

fun check_detached_run_stage () =
  let
    val cache = Backend.filesystem (join (tmp, "detached-cache"))
    val source = join (tmp, "large-run-output")
    val _ = write_text source (CharVector.tabulate (16 * 1024 * 1024, fn _ => #"x"))
    val hash = HolbuildHash.file_sha256 source
    val _ = assert "could not seed the large run output"
      (Backend.publish_blob cache {hash = hash, src = source} = Published)
    val stage = join (tmp, "run.fetch")
    val output = join (stage, "output")
    val _ = OS.FileSys.mkDir stage
    val _ = OS.FileSys.rmDir stage
  in
    (* The interrupt handler removed the stage before the local hit started copying. *)
    let val result = Backend.fetch_blob_in_directory cache {hash = hash, dst = output}
    in
      assert "large local cache hit recreated a detached run stage" (not (HolbuildFileUtil.path_exists stage));
      assert "detached run stage accepted a local cache hit" (result <> Hit)
    end
  end

fun check_run_replacement () =
  let
    val cache = Backend.filesystem (join (tmp, "run-cache"))
    val key = HolbuildHash.string_sha256 "run action"
    val source = join (tmp, "run-output")
    fun output bytes =
      let
        val _ = write_text source bytes
        val hash = HolbuildHash.string_sha256 bytes
        val _ = assert "could not seed the run output" (Backend.publish_blob cache {hash = hash, src = source} = Published)
        val text = HolbuildTheoryCacheManifest.run_manifest_text
          {input_key = key, parent = NONE, outputs = [("output", hash)]}
      in (hash, {key = key, text = text}) end
    val (old_hash, old) = output "first result"
    val (_, fresh) = output "second result"
    fun publish check entry = Backend.put_run_action check cache entry
    fun expect_conflict entry =
      case publish (fn () => fail "conflict attempted publication") entry of
          Conflict _ => ()
        | _ => fail "accepted a different complete run"
    exception Cancel
    fun cancel_under_lock () =
      let
        val path = Backend.action_lock cache key
        val excluded =
          case Posix.Process.fork () of
              NONE => Posix.Process.exit
                (if isSome (HolbuildFileLock.try_acquire_removable {path = path}) then 0w1 else 0w0)
            | SOME pid => #2 (Posix.Process.waitpid (Posix.Process.W_CHILD pid, [])) = Posix.Process.W_EXITED
      in
        assert "eviction could acquire the run's publication lock" excluded;
        raise Cancel
      end
  in
    assert "could not seed a run" (publish (fn () => ()) old = Published);
    expect_conflict fresh;
    let val blob = Backend.blob_path cache old_hash
    in
      OS.FileSys.remove blob;
      OS.FileSys.mkDir blob;
      expect_conflict fresh;
      assert "unreadable blob allowed replacement" (Backend.get_action cache key = SOME (#text old));
      OS.FileSys.rmDir blob
    end;
    ((ignore (publish cancel_under_lock fresh); fail "cancelled run was published") handle Cancel => ());
    assert "cancel replaced the dangling run" (Backend.get_action cache key = SOME (#text old));
    assert "cancel left a staged manifest"
      (HolbuildFileUtil.directory_names (OS.Path.dir (Backend.action_manifest cache key)) = ["manifest"]);
    assert "could not repair the dangling run" (publish (fn () => ()) fresh = Published);
    expect_conflict old;
    assert "repair did not publish the new run" (Backend.get_action cache key = SOME (#text fresh))
  end

fun check_local_producer_retry () =
  let
    val cache = join (tmp, "producer-cache")
    val _ = HolbuildCacheConfig.set_cache_root cache
    val key = HolbuildHash.string_sha256 "local producer"
    val source = join (tmp, "producer-source")
    fun blob text =
      let
        val hash = HolbuildHash.string_sha256 text
        val _ = write_text source text
        val _ = assert "could not seed producer output" (HolbuildCache.publish_blob cache {hash = hash, src = source} = Published)
      in hash end
    val old_a = blob "old first"
    val old_b = blob "old second"
    val new_a = blob "new first"
    val new_b = blob "new second"
    fun publish a b =
      HolbuildCache.put_run_action (fn () => ()) cache
        {key = key, text = HolbuildTheoryCacheManifest.run_manifest_text
           {input_key = key, parent = NONE, outputs = [("first", a), ("second", b)]}}
    val a = join (tmp, "first")
    val b = join (tmp, "second")
    fun fetch (request as {hash, dst}) =
      (if hash = old_b then
         (assert "first member was not staged" (HolbuildFileUtil.read_text a = "old first");
          OS.FileSys.remove (HolbuildCache.blob_path cache old_b);
          assert "could not repair producer" (publish new_a new_b = Published))
       else ();
       HolbuildBuildExecWorkerInputs.fetch_spec_blob_from NONE request)
    fun output name = HolbuildRunInputs.Output {key = key, name = name}
  in
    assert "could not seed producer" (publish old_a old_b = Published);
    HolbuildBuildExecWorkerInputs.stage_run_inputs (fn () => ()) NONE fetch [(output "first", a), (output "second", b)];
    assert "producer group was not restaged"
      (HolbuildFileUtil.read_text a = "new first" andalso HolbuildFileUtil.read_text b = "new second")
  end
end

local
  open HolbuildCacheBackend
  structure Backend = HolbuildFSCacheBackend
in
fun denied_links () =
  let
    val cache = Backend.filesystem (join (tmp, "cache"))
    val _ = Backend.ensure_layout cache
    val bytes = "permission fallback\n"
    val hash = HolbuildHash.string_sha256 bytes
    val blob = Backend.blob_path cache hash
    val dst = join (tmp, "restored")
    val src = join (tmp, "staged")
    fun check_copy () =
      assert "permission-denied restore did not copy verified bytes"
        (Backend.restore_blob cache {hash = hash, dst = dst} = Hit andalso
         HolbuildHash.file_sha256 dst = hash andalso inode dst <> inode blob)
    fun check_published result =
      assert "permission-denied publication did not install a verified read-only blob"
        (result = Published andalso Backend.verify_blob cache hash andalso mode blob = 0wx124)
  in
    write_text blob bytes;
    check_copy ();
    OS.FileSys.remove blob;
    write_text src bytes;
    check_published (Backend.publish_blob cache {hash = hash, src = src});
    check_copy ();
    OS.FileSys.remove blob;
    check_published (Backend.consume_verified_blob cache {hash = hash, src = src});
    let val resident = inode blob
    in
      write_text src bytes;
      assert "permission-denied timestamp refresh prevented verified blob reuse"
        (Backend.publish_blob cache {hash = hash, src = src} = AlreadyPresent andalso
         inode blob = resident);
      assert "permission-denied consumption replaced a valid resident"
        (Backend.consume_verified_blob cache {hash = hash, src = src} = AlreadyPresent andalso
         inode blob = resident andalso not (OS.FileSys.access (src, [])))
    end
  end
end

val _ = (if OS.Process.getEnv "FS_CACHE_BACKEND_TEST_DENIED_LINKS" = SOME "1" then denied_links ()
else let
val cache = HolbuildFSCacheBackend.filesystem (join (tmp, "cache"));
val _ = HolbuildFSCacheBackend.ensure_layout cache;
val source = join (tmp, "source");
val _ = write_text source "valid cache blob\n";
val hash = HolbuildHash.file_sha256 source;
val _ =
  case HolbuildFSCacheBackend.publish_blob cache {hash = hash, src = source} of
      HolbuildCacheBackend.Published => ()
    | result => fail "could not seed filesystem cache";

val blob = HolbuildFSCacheBackend.blob_path cache hash;
val _ = assert "published blob mode is not 0444" (mode blob = 0wx124);
val published_inode = inode blob;
val _ = Posix.FileSys.chmod (blob, Posix.FileSys.S.fromWord 0wx1A4);
val old = Time.fromSeconds 10000000;
val _ = OS.FileSys.setTime (blob, SOME old);
val reused = HolbuildFSCacheBackend.publish_blob cache {hash = hash, src = source};
val refreshed = reused = HolbuildCacheBackend.AlreadyPresent andalso
                Time.> (OS.FileSys.modTime blob, old);
val probe_key = "missing-blob";
val _ = HolbuildFSCacheBackend.write_action cache {key = probe_key, text = "resident\n"};
fun refuses text =
  ((HolbuildFSCacheBackend.write_action cache {key = probe_key, text = text}; false)
   handle HolbuildFSCacheBackend.Error _ =>
     HolbuildFSCacheBackend.get_action cache probe_key = SOME "resident\n");
val refused = refuses ("blob sig " ^ HolbuildHash.string_sha256 "absent blob" ^ "\n");
val refused_escape = refuses "blob sig ../actions\n";
val _ = assert "filesystem publication did not refresh a reused blob" refreshed;
val _ = assert "publishing did not retain and protect the legacy resident"
  (inode blob = published_inode andalso mode blob = 0wx124);
val staged = join (tmp, "staged");
val _ = write_text staged "valid cache blob\n";
val _ = assert "consuming did not retain the valid resident"
  (HolbuildFSCacheBackend.consume_verified_blob cache {hash = hash, src = staged} =
   HolbuildCacheBackend.AlreadyPresent andalso inode blob = published_inode andalso
   not (OS.FileSys.access (staged, [])));
val _ = assert "action referencing a missing blob replaced the resident manifest"
  refused;
val _ = assert "action naming a blob outside blobs/ replaced the resident manifest" refused_escape;

(* Only replacing or dropping a manifest changes the host's generation. *)
fun generation cache = token_at (join (HolbuildFSCacheBackend.action_locks_dir cache, "manifests.generation"));
fun bumps cause =
  case List.find (fn (counted, _) => counted = cause) (HolbuildFSCacheBackend.manifest_bumps ()) of
      SOME (_, n) => n
    | NONE => 0;
val initial = generation cache;
val _ = HolbuildFSCacheBackend.write_action cache {key = "generation", text = "first\n"};
val first = generation cache;
val replaces_before = bumps HolbuildCacheBackend.Replace;
val _ = HolbuildFSCacheBackend.write_action cache {key = "generation", text = "first\n"};
val replaced = generation cache;
val replaces_after = bumps HolbuildCacheBackend.Replace;
val _ = HolbuildFSCacheBackend.remove_action cache HolbuildCacheBackend.Outline "generation";
val dropped = generation cache;
val bumps_after_drop = HolbuildFSCacheBackend.manifest_bumps ();
val _ = HolbuildFSCacheBackend.remove_action cache HolbuildCacheBackend.Outline "generation";
val _ = HolbuildFSCacheBackend.remove_action cache HolbuildCacheBackend.Rerun "never-written";
val _ = assert "a fresh cache had a generation" (initial = NONE);
val _ = assert "a first manifest write changed the generation" (first = initial);
val _ = assert "a manifest replacement kept the generation" (isSome replaced);
val _ = assert "a manifest drop kept the generation" (dropped <> replaced);
val _ = assert "the replacement and the drop were not counted by cause"
  (replaces_after = replaces_before + 1 andalso bumps HolbuildCacheBackend.Outline = 1);
val _ = assert "dropping an absent manifest changed the generation"
  (generation cache = dropped andalso HolbuildFSCacheBackend.manifest_bumps () = bumps_after_drop);
val _ =
  case HolbuildFSCacheBackend.check_manifest_fence cache NONE (fn _ => false) of
      HolbuildCacheBackend.ManifestFenced {fence, refusal = NONE} =>
        assert "journal head did not match generation" (SOME (#generation fence) = dropped)
    | _ => fail "manifests stayed unsettled after a mutation";

(* A fetch result is trusted by generic cache transfer callers, so a corrupt
   content-addressed source must not be reported as Hit. *)
val _ = replace_text blob "corrupt\n";
val corrupt_inode = inode blob;
val corrupt_dst = join (tmp, "corrupt-dst");
val _ =
  case HolbuildFSCacheBackend.fetch_blob cache {hash = hash, dst = corrupt_dst} of
      HolbuildCacheBackend.Corrupt _ => ()
    | _ => fail "corrupt cache blob was accepted as a hit";
val _ = assert "corrupt fetch wrote a destination" (not (OS.FileSys.access (corrupt_dst, []) handle OS.SysErr _ => false));

val _ =
  case HolbuildFSCacheBackend.publish_blob cache {hash = hash, src = source} of
      HolbuildCacheBackend.Published => ()
    | result => fail "could not repair filesystem cache";
val _ = assert "repair did not install a read-only replacement inode"
  (inode blob <> corrupt_inode andalso mode blob = 0wx124);
val dst = join (tmp, "dst");
val _ =
  case HolbuildFSCacheBackend.fetch_blob cache {hash = hash, dst = dst} of
      HolbuildCacheBackend.Hit => ()
    | _ => fail "valid cache blob was not fetched";
val _ = assert "materialized blob hash mismatch" (HolbuildHash.file_sha256 dst = hash);
val _ = assert "generic fetch shared the cache inode" (inode dst <> inode blob);
val _ = Posix.FileSys.chmod (blob, Posix.FileSys.S.fromWord 0wx1A4);
val _ = assert "restore did not upgrade and link a legacy blob"
  (HolbuildFSCacheBackend.restore_blob cache {hash = hash, dst = dst} =
   HolbuildCacheBackend.Hit andalso inode dst = inode blob andalso mode dst = 0wx124);
val _ =
  case OS.Process.getEnv "FS_CACHE_BACKEND_TEST_XDEV" of
      SOME dir =>
        let
          val dst = join (dir, "dst")
          val staged = join (dir, "staged")
          val bytes = "cross-filesystem transfer\n"
          val transfer_hash = HolbuildHash.string_sha256 bytes
          val transferred = HolbuildFSCacheBackend.blob_path cache transfer_hash
        in
          assert "cross-filesystem restore did not copy verified bytes"
            (HolbuildFSCacheBackend.restore_blob cache {hash = hash, dst = dst} =
             HolbuildCacheBackend.Hit andalso HolbuildHash.file_sha256 dst = hash);
          write_text staged bytes;
          assert "cross-filesystem transfer did not publish verified read-only bytes"
            (HolbuildFSCacheBackend.consume_verified_blob cache {hash = transfer_hash, src = staged} =
             HolbuildCacheBackend.Published andalso HolbuildFSCacheBackend.verify_blob cache transfer_hash andalso
             mode transferred = 0wx124);
          print "cross-filesystem restore and transfer copied verified bytes\n"
        end
    | NONE => ();

(* Hydrating a new action can reuse blobs already held for another action. *)
val source_cache = HolbuildFSCacheBackend.filesystem (join (tmp, "source-cache"));
val _ = HolbuildFSCacheBackend.ensure_layout source_cache;
val _ = HolbuildFSCacheBackend.publish_blob source_cache {hash = hash, src = source};
val fetches = ref 0;
val transferred_inode = ref NONE;
val transfer_source : HolbuildCacheTransfer.source =
  {get_action = HolbuildFSCacheBackend.get_action source_cache,
   fetch_blob = fn request as {hash, dst} =>
     (fetches := !fetches + 1;
      case HolbuildFSCacheBackend.fetch_blob source_cache request of
          HolbuildCacheBackend.Hit =>
            (transferred_inode := SOME (Posix.FileSys.ST.ino (Posix.FileSys.stat dst));
             HolbuildCacheBackend.Hit)
        | result => result)};
fun transfer () = HolbuildCacheTransfer.copy_blob transfer_source
  (HolbuildBuildExecTheoryCache.fs_cache_destination_if (fn () => true) cache)
  (HolbuildFSCacheBackend.blobs_dir cache) hash (0, 0);
val _ = assert "resident blob was not reused" (transfer () = (0, 1));
val _ = assert "resident blob was downloaded again" (!fetches = 0);
val _ = replace_text blob "corrupt\n";
val _ = assert "corrupt resident blob was not replaced" (transfer () = (1, 0));
val _ = assert "repair did not fetch exactly once" (!fetches = 1);
val _ = assert "repair left corrupt bytes" (HolbuildFSCacheBackend.verify_blob cache hash);
val _ = assert "verified temporary blob was copied again"
  (!transferred_inode = SOME (inode blob));
val _ = assert "consumed blob mode is not 0444" (mode blob = 0wx124);

(* A missing last blob in a chunk must not discard intact neighbours, and
   a present blob with corrupt bytes must still be classified as a miss. *)
val batch_hashes = List.tabulate (300, fn i =>
  let
    val text = "batch blob " ^ Int.toString i
    val hash = HolbuildHash.string_sha256 text
  in write_text (HolbuildFSCacheBackend.blob_path cache hash) text; hash end);
val _ = assert "batched verification changed valid hashes or their order"
  (HolbuildFSCacheBackend.verified_blobs cache batch_hashes = batch_hashes);
val missing = List.nth (batch_hashes, 255);
val corrupt = List.nth (batch_hashes, 5);
val _ = OS.FileSys.remove (HolbuildFSCacheBackend.blob_path cache missing);
val _ = write_text (HolbuildFSCacheBackend.blob_path cache corrupt) "corrupt batch blob";
val _ = assert "batched verification accepted a missing or corrupt blob, or lost a valid neighbour"
  (HolbuildFSCacheBackend.verified_blobs cache batch_hashes =
   List.filter (fn hash => hash <> missing andalso hash <> corrupt) batch_hashes);
val _ = assert "empty verification should need no external input"
  (HolbuildFSCacheBackend.verified_blobs cache [] = []);
val _ = OS.FileSys.remove (HolbuildFSCacheBackend.blob_path cache hash);
val _ = assert "missing blob was not transferred" (transfer () = (1, 0));
val _ = write_text source "invalid upload\n";
val _ = case HolbuildFSCacheBackend.publish_blob cache {hash = hash, src = source} of
    HolbuildCacheBackend.Conflict _ => ()
  | _ => fail "ordinary publication accepted an unverified source";
val _ = OS.FileSys.remove (HolbuildFSCacheBackend.blob_path cache hash);
val _ = replace_text (HolbuildFSCacheBackend.blob_path source_cache hash) "corrupt source\n";
val _ = assert "corrupt transfer source was accepted"
  ((transfer (); false) handle HolbuildCacheTransfer.Error _ => true);
val _ = assert "failed transfer published a blob" (not (HolbuildFSCacheBackend.has_blob cache hash));

val key = HolbuildHash.string_sha256 "timeout theory";
val _ = write_text source "valid cache blob\n";
val _ = assert "could not seed the theory output"
  (HolbuildFSCacheBackend.publish_blob cache {hash = hash, src = source} = HolbuildCacheBackend.Published);
fun manifest timeout =
  HolbuildBuildExecTheoryCache.cache_manifest_text
    {input_key = key, sig_hash = hash, sml_hash = hash, dat_hash = hash,
     trace_hash = NONE, extra_hashes = [], parents = ["bool"], mldeps = [],
     proof_timeout = timeout};
fun put text = HolbuildFSCacheBackend.put_action cache
                 HolbuildCacheBackend.PutIfAbsentOrSame {key = key, text = text};
fun resident_is text =
  assert "resident manifest changed unexpectedly"
    (HolbuildFSCacheBackend.get_action cache key = SOME text);
fun check_merge (old, incoming, best, changed) =
  let
    val _ = HolbuildFSCacheBackend.write_action cache {key = key, text = old}
    val result = put incoming
    val _ = assert "wrong merge publication result"
      (if changed then result = HolbuildCacheBackend.Published
       else result = HolbuildCacheBackend.AlreadyPresent)
    val _ = resident_is best
    val _ = assert "reimport was not idempotent"
      (put incoming = HolbuildCacheBackend.AlreadyPresent)
  in resident_is best end;
val weak = manifest NONE;
val strong = manifest (SOME 2.5);
val strongest = manifest (SOME 1.0);
(* Action locks live in shards outside the flat locks directory, which older
   holbuild versions filled until creating a name there failed (ENOSPC). A
   locks directory that refuses new names must not stop publication. *)
val _ = OS.FileSys.mkDir (HolbuildFSCacheBackend.locks_dir cache);
val _ = Posix.FileSys.chmod (HolbuildFSCacheBackend.locks_dir cache,
                             Posix.FileSys.S.flags [Posix.FileSys.S.irusr, Posix.FileSys.S.ixusr]);
val _ = List.app check_merge
  [(strong, weak, strong, false), (weak, strong, strong, true),
   (strongest, strong, strongest, false), (strong, strongest, strongest, true),
   (strong, strong, strong, false)];
val lock_path = join (join (join (join (tmp, "cache"), "action-locks"), String.substring (key, 0, 2)),
                      key ^ ".lock");
val _ = assert "action lock is not in its shard" (OS.FileSys.access (lock_path, []));
(* GC reclaims action locks, but never one this process holds. *)
val _ = assert "held action lock was removed"
  (HolbuildFSCacheBackend.with_action_publish_lock false cache key
     (fn () => not (HolbuildFSCacheBackend.remove_unheld_action_lock lock_path)) (fn () => false));
val _ = assert "unheld action lock was kept" (HolbuildFSCacheBackend.remove_unheld_action_lock lock_path);
val _ = assert "removed action lock still exists" (not (OS.FileSys.access (lock_path, [])));
val _ = check_merge (strong, strong, strong, false);
val _ = Posix.FileSys.chmod (HolbuildFSCacheBackend.locks_dir cache, Posix.FileSys.S.irwxu);
fun replace_line prefix replacement text =
  String.concatWith "\n"
    (map (fn line => if String.isPrefix prefix line then replacement else line)
      (String.fields (fn c => c = #"\n") text));
fun check_conflict_pair (old, incoming) =
  let
    val path = HolbuildFSCacheBackend.action_manifest cache key
    val _ = write_text path old
    val _ = case put incoming of HolbuildCacheBackend.Conflict _ => ()
              | _ => fail "incompatible theory manifest was accepted"
    val _ = resident_is old
    val _ = write_text path incoming
    val _ = case put old of HolbuildCacheBackend.Conflict _ => ()
              | _ => fail "incompatible resident theory manifest was accepted"
  in resident_is incoming end;
fun check_conflict incoming = check_conflict_pair (strong, incoming);
(* A manifest differing only in its .dat is the same entry ranked by its
   contract: a stronger one replaces it, a weaker one does not. *)
val other_dat = HolbuildHash.string_sha256 "different output";
val _ = write_text (HolbuildFSCacheBackend.blob_path cache other_dat) "different output";
val other_dat_weak = replace_line "blob dat " ("blob dat " ^ other_dat) weak;
val _ = HolbuildFSCacheBackend.write_action cache {key = key, text = strong};
val _ = case put other_dat_weak of HolbuildCacheBackend.Conflict _ => ()
          | _ => fail "a weaker manifest with another .dat replaced a stronger one";
val _ = resident_is strong;
val _ = HolbuildFSCacheBackend.write_action cache {key = key, text = other_dat_weak};
val _ = assert "a stronger manifest with another .dat did not replace a weaker one"
  (put strong = HolbuildCacheBackend.Published);
val _ = resident_is strong;
val _ = List.app check_conflict
  [replace_line "parent " "parent arithmetic" weak,
   replace_line "input_key=" ("input_key=" ^ HolbuildHash.string_sha256 "other action") weak,
   replace_line "kind=" "kind=library" weak,
   replace_line "holbuild-cache-action-" "holbuild-cache-action-v99" weak,
   replace_line "blob dat " "blob dat invalid" weak,
   replace_line "blob dat " "" weak,
   weak ^ "unknown-field=true\n",
   weak ^ "proof-timeout=2.5\n"];
val _ = List.app
  (fn transform => check_conflict_pair (transform strong, transform weak))
  [replace_line "input_key=" ("input_key=" ^ HolbuildHash.string_sha256 "other action"),
   replace_line "kind=" "kind=library",
   replace_line "holbuild-cache-action-" "holbuild-cache-action-v99",
   replace_line "blob dat " "blob dat invalid",
   replace_line "blob dat " "",
   (fn text => text ^ "unknown-field=true\n"),
   (fn text => text ^ "proof-timeout=2.5\n")];
val _ = List.app
  (fn value => check_conflict (replace_line "proof-timeout=" ("proof-timeout=" ^ value) weak))
  ["", "0", "~1", "-1", "nan", "inf", "1e999", "2.5junk"];
val _ = HolbuildFSCacheBackend.write_action cache {key = key, text = weak};
val _ = case HolbuildFSCacheBackend.put_action cache HolbuildCacheBackend.PutIfAbsent
                {key = key, text = strong} of
            HolbuildCacheBackend.Conflict _ => ()
          | _ => fail "PutIfAbsent replaced a resident action";
val _ = resident_is weak;
in
  check_manifest_journal ();
  check_run_replacement ();
  check_detached_run_stage ();
  check_local_producer_retry ();
  print "filesystem cache backend tests passed\n"
end) handle e => fail (General.exnMessage e);
SML

# A cp that logs its arguments, to check that the fetch copies in-process and
# starts no cp at all.
real_cp=$(command -v cp)
mkdir -p "$tmpdir/bin"
cat > "$tmpdir/bin/cp" <<CP
#!/bin/sh
printf '%s\n' "\$@" >> "$tmpdir/cp.log"
exec "$real_cp" "\$@"
CP
chmod +x "$tmpdir/bin/cp"

if [[ -n "$xdev" ]]; then export FS_CACHE_BACKEND_TEST_XDEV="$xdev"; fi
PATH="$tmpdir/bin:$PATH" FS_CACHE_BACKEND_TEST_TMP="$tmpdir" "${HOLBUILD_POLY:-poly}" < "$tmpdir/fs-cache-backend-test.sml" > "$tmpdir/fs-cache-backend-test.log" 2>&1 || {
  cat "$tmpdir/fs-cache-backend-test.log" >&2
  exit 1
}

grep -q "filesystem cache backend tests passed" "$tmpdir/fs-cache-backend-test.log"
if [[ -n "$xdev" ]]; then
  require_grep "cross-filesystem restore and transfer copied verified bytes" "$tmpdir/fs-cache-backend-test.log"
  unset FS_CACHE_BACKEND_TEST_XDEV
fi

# The same missing/corrupt chunk must work when neither libcrypto nor
# external hashing is available.
mkdir -p "$tmpdir/no-sha" "$tmpdir/fallback"
printf '#!/bin/sh\nexit 1\n' > "$tmpdir/no-sha/sha256sum"
chmod +x "$tmpdir/no-sha/sha256sum"
HOLBUILD_TEST_LIBCRYPTO=libholbuild-test-no-such-crypto.so \
PATH="$tmpdir/no-sha:$tmpdir/bin:$PATH" FS_CACHE_BACKEND_TEST_TMP="$tmpdir/fallback" \
  "${HOLBUILD_POLY:-poly}" < "$tmpdir/fs-cache-backend-test.sml" > "$tmpdir/fallback.log" 2>&1 || {
  cat "$tmpdir/fallback.log" >&2
  exit 1
}
grep -q "filesystem cache backend tests passed" "$tmpdir/fallback.log"

if [[ $(uname -s) == Linux ]]; then
  mkdir "$tmpdir/denied-links"
  (
    umask 022
    export FS_CACHE_BACKEND_TEST_DENIED_LINKS=1 FS_CACHE_BACKEND_TEST_TMP="$tmpdir/denied-links"
    strace -f -qq -e trace=chmod,fchmodat,link,linkat,utime,utimes,utimensat \
      -e inject=chmod,fchmodat:error=EPERM:when=1 -e inject=link,linkat:error=EPERM \
      -e inject=utime,utimes,utimensat:error=EACCES:when=3+2 \
      -o "$tmpdir/denied-links.trace" "${HOLBUILD_POLY:-poly}" --script "$tmpdir/fs-cache-backend-test.sml"
  ) > "$tmpdir/denied-links.log" 2>&1 || { cat "$tmpdir/denied-links.log" >&2; exit 1; }
  require_grep 'chmod.*blobs/.*EPERM.*INJECTED' "$tmpdir/denied-links.trace"
  require_grep 'link.*restored.*EPERM.*INJECTED' "$tmpdir/denied-links.trace"
  [[ $(grep -c 'utime.*blobs/.*EACCES.*INJECTED' "$tmpdir/denied-links.trace") == 2 ]] || {
    cat "$tmpdir/denied-links.trace" >&2
    exit 1
  }
fi

# With no space for a new generation, a manifest drop still goes ahead and
# takes the old generation with it.
full=$tmpdir/full-disk
mkdir -p "$full/actions/full" "$full/action-locks"
echo manifest > "$full/actions/full/manifest"
echo token > "$full/action-locks/manifests.generation"
: > "$full/action-locks/manifests.lock"
cat > "$tmpdir/full-disk.sml" <<'SML'
val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";
val _ =
  case OS.Process.getEnv "FULL_DISK_READY" of
      NONE => ()
    | SOME path =>
        (TextIO.closeOut (TextIO.openOut path);
         if TextIO.inputLine TextIO.stdIn = SOME "\n" then ()
         else raise Fail "manifest drop was not started");
val _ = HolbuildFSCacheBackend.remove_action (HolbuildFSCacheBackend.filesystem (valOf (OS.Process.getEnv "FULL_DISK_CACHE"))) HolbuildCacheBackend.Drop "full"
  handle e => (TextIO.output (TextIO.stdErr, General.exnMessage e ^ "\n"); OS.Process.exit OS.Process.failure);
val _ = OS.Process.exit OS.Process.success;
SML
(ulimit -f 0; trap '' XFSZ; FULL_DISK_CACHE=$full exec "${HOLBUILD_POLY:-poly}" --script "$tmpdir/full-disk.sml") 2>&1 |
  cat > "$tmpdir/full-disk.log" || { cat "$tmpdir/full-disk.log" >&2; exit 1; }
[[ ! -e "$full/actions/full/manifest" ]] || { echo "a full disk kept the dropped manifest" >&2; exit 1; }
[[ ! -e "$full/action-locks/manifests.generation" ]] || { echo "a full disk kept the old generation" >&2; exit 1; }

python3 - "$tmpdir" "${HOLBUILD_POLY:-poly}" <<'PYTHON'
import os
from pathlib import Path
import subprocess
import sys
import time
from collections.abc import Iterator
from contextlib import contextmanager

root = Path(sys.argv[1])
cache = root / "stopped-writer"
locks = cache / "action-locks"
journal = locks / "manifests.journal-v1"
generation = locks / "manifests.generation"
manifest = cache / "actions/full/manifest"
locks.mkdir(parents=True)
manifest.parent.mkdir(parents=True)
command = [sys.argv[2], "--script", str(root / "full-disk.sml")]
ready = root / "manifest-drop.ready"
env = os.environ | {"FULL_DISK_CACHE": str(cache), "FULL_DISK_READY": str(ready)}


@contextmanager
def start_drop(**extra_env: str) -> Iterator[subprocess.Popen[bytes]]:
    with subprocess.Popen(command, env=env | extra_env, stdin=subprocess.PIPE) as process:
        try:
            # Bound module loading separately from the manifest mutation.
            deadline = time.monotonic() + 120
            while not ready.exists():
                if process.poll() is not None or time.monotonic() >= deadline:
                    raise AssertionError("Poly/ML exited or timed out before the manifest drop was ready")
                time.sleep(0.01)
            ready.unlink()
            assert process.stdin is not None
            process.stdin.write(b"\n")
            process.stdin.close()
            yield process
        finally:
            if process.poll() is None:
                process.kill()


def drop_manifest() -> None:
    with start_drop() as process:
        status = process.wait(timeout=20)
        if status:
            raise subprocess.CalledProcessError(status, command)


manifest.write_text("seed\n")
drop_manifest()

manifest.write_text("resident\n")
prior_token = generation.read_text()
prior_rows = journal.read_text()
gate = root / "stopped-writer.gate"
os.mkfifo(gate)
with start_drop(HOLBUILD_TEST_MANIFEST_BUMPED_GATE=str(gate)) as writer:
    deadline = time.monotonic() + 20
    while generation.read_text() == prior_token and writer.poll() is None and time.monotonic() < deadline:
        time.sleep(0.01)
    stopped_token = generation.read_text()
    assert stopped_token != prior_token and writer.poll() is None
assert manifest.read_text() == "resident\n"
assert journal.read_text() == prior_rows

drop_manifest()
rows = [row.split("\t")[3:] for row in journal.read_text().splitlines()]
assert rows[-2:] == [[stopped_token, "gap", "-"], [generation.read_text(), "drop", "full"]], rows
assert not manifest.exists()
PYTHON

if [[ -s "$tmpdir/cp.log" ]]; then
  echo "the fetch started cp:" >&2
  cat "$tmpdir/cp.log" >&2
  exit 1
fi
