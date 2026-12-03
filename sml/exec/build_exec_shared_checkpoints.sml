structure HolbuildBuildExecSharedCheckpoints =
struct
local
  open HolbuildBuildExecBase
       HolbuildBuildExecCheckpointStorage
       HolbuildBuildExecTheoryCache
       HolbuildBuildExecProofSetup
       HolbuildBuildExecTheoryActions
       HolbuildBuildExecLocalBuild
       HolbuildBuildExecScheduling
       HolbuildBuildExecRemoteClient
       HolbuildBuildExecWorkerInputs
       HolbuildBuildExecWorkerSupport
in
(* A blob a shared entry names that the remote cache no longer holds. *)
exception MissingSharedBlob of string

(* The restore's steps, reported beside its phase as the hydrate's are:
   milliseconds, or for the names ending in n and kb a count and KiB
   (rsthitn counts blobs already in the store, rstfetchn those fetched,
   rstgetn the entries read from the remote cache).
   Blobs are placed in parallel, so the steps summed per blob can exceed
   the restore's wall time. *)
val restore_steps = ref ([] : (string * LargeInt.int) list)
val restore_steps_mutex = Mutex.mutex ()

fun add_restore_step name amount =
  (Mutex.lock restore_steps_mutex;
   restore_steps :=
     (name, amount + (case List.find (fn (n, _) => n = name) (!restore_steps) of SOME (_, e) => e | NONE => 0))
     :: List.filter (fn (n, _) => n <> name) (!restore_steps);
   Mutex.unlock restore_steps_mutex)

fun restore_step name f =
  let
    val t0 = Time.now ()
    fun record () = add_restore_step name (Time.toMilliseconds (Time.-(Time.now (), t0)))
  in
    (f () before record ()) handle e => (record (); raise e)
  end

fun file_kb path = Position.toLarge (FS.fileSize path) div 1024

(* Puts blob `sha` of heap `heap`'s family at `dst`, from the store, which
   fetches it from the remote cache if it lacks it. *)
fun place_shared_blob remote store heap {sha, dst, save} =
  let
    val stored = store_path store heap sha
    fun fetch () =
      let
        val tmp = store_temp stored
        fun get () =
          HolbuildRemoteCache.required (fn () =>
            HolbuildRemoteCache.fetch_unlisted_blob remote {hash = sha, dst = tmp})
      in
        ensure_parent tmp;
        (* The manifest that names it may have reached the store before it.
           The deps heap, the family's own blob, is also timed apart. *)
        case restore_step "rstfetch" (fn () => if sha = heap then restore_step "rstheap" get else get ()) of
            HolbuildCacheBackend.Hit =>
              let val kb = file_kb tmp
              in
                add_restore_step "rstfetchn" 1;
                add_restore_step "rstfetchkb" kb;
                if sha = heap then add_restore_step "rstheapkb" kb else ();
                FS.rename {old = tmp, new = stored}
              end
          | HolbuildCacheBackend.Miss => (remove_file tmp; raise MissingSharedBlob sha)
          | HolbuildCacheBackend.Corrupt msg =>
              (remove_file tmp; raise Error ("could not fetch shared checkpoint blob " ^ sha ^ ": " ^ msg))
      end
    fun copy () =
      (restore_step "rstcopy" (fn () => copy_binary stored dst);
       add_restore_step "rstcopykb" (file_kb dst))
    fun place () = if save then place_state stored dst else copy ()
    (* Another worker's cap sweep may evict the family between the check
       and the link. *)
    fun from_store () =
      file_exists stored andalso ((place (); add_restore_step "rsthitn" 1; true) handle Error _ => false)
  in
    lease_store_family store heap;
    ensure_parent dst;
    if from_store () then () else (fetch (); place ())
  end

fun shared_heap_key_parts tc root (action : theory_action) =
  {preload = HolbuildHash.string_sha256 (KV.render (map (theory_load_line root) (#loads action))),
   rest = ["toolchain-exact=" ^ exact_toolchain_key tc,
           "holdir=" ^ FS.fullPath (#holdir tc),
           "action-root=" ^ FS.fullPath root,
           "platform=" ^
             (let val {os, arch, libc} = HolbuildHolSharedCache.platform_identity ()
              in String.concatWith " " [os, arch, libc] end),
           "runtime=" ^ heap_runtime_identity ()]}

fun shared_heap_key tc root (action : theory_action) =
  let val {preload, rest} = shared_heap_key_parts tc root action
  in
    HolbuildHash.string_sha256
      (KV.render (["holbuild-shared-heap-v1", "deps-key=" ^ #deps_key action, "preload=" ^ preload] @ rest))
  end

fun shared_checkpoint_key heap_key kind checkpoint_key =
  HolbuildHash.string_sha256
    (KV.render ["holbuild-shared-checkpoint-v1", "heap=" ^ heap_key, "kind=" ^ kind,
                "checkpoint-key=" ^ checkpoint_key])

val shared_heap_claim_header = "holbuild-shared-heap-claim-v1"

(* The cache has no conditional write. Recheck ownership before publishing or releasing. *)
fun shared_heap_claim_key heap_key =
  HolbuildHash.string_sha256 (KV.render [shared_heap_claim_header, "heap=" ^ heap_key])

val shared_heap_claim_seconds = 300

fun shared_heap_claim_text owner seconds =
  KV.render [shared_heap_claim_header, "owner=" ^ owner, "time=" ^ LargeInt.toString seconds]

(* More than a minute of future skew makes a claim unusable. *)
fun shared_heap_claim_holds lapse owner now text =
  case KV.lines text of
      [header, owner_line, time_line] =>
        header = shared_heap_claim_header andalso
        (case KV.value "owner" owner_line of
             SOME holder =>
               holder <> owner andalso
               (case Option.mapPartial LargeInt.fromString (KV.value "time" time_line) of
                    SOME time => time <= now + 60 andalso now - time < LargeInt.fromInt lapse
                  | NONE => false)
           | NONE => false)
    | _ => false

fun shared_heap_claim_active owner now text = shared_heap_claim_holds shared_heap_claim_seconds owner now text

(* How long a restore waits for a heap another worker claimed and is
   uploading. A 466 MB heap PUT took about 2 s, so a 784 MB one should take
   a few; the cold load it saves takes tens of seconds to minutes. *)
val shared_heap_wait = Time.fromSeconds 60
(* The worker kills exec-action two minutes after its result (worker.py's
   POST_RESULT_SECONDS), and the claim is written after the result, so an
   older claim is an upload that was killed before it released it. *)
val shared_heap_upload_seconds = 125
val shared_heap_poll = Time.fromMilliseconds 500

fun read_heap_entry remote key =
  HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.get_action remote key)

fun read_shared_heap_claim remote key =
  HolbuildRemoteCache.revalidating (fn () =>
    Option.map #manifest (HolbuildRemoteCache.fetch_action remote key))

(* The heap under HEAP_KEY once the worker whose claim holds it has
   published it, polled until DEADLINE; NONE if no claim holds it, it is
   released without the heap, or the deadline passes.  With it, the
   lookup's verdict (shared_heap_line): hit or miss when no claim held the
   heap, wait-hit, wait-miss (released without it) or wait-timeout when one
   did.  The worker that built the heap
   reports its result before uploading it, so the next action on the same
   ancestors would otherwise load them all itself.  COUNTED runs each
   read of the cache. *)
fun await_shared_heap counted remote heap_key deadline =
  let
    val claim_key = shared_heap_claim_key heap_key
    fun heap () = counted (fn () => read_heap_entry remote heap_key)
    (* A restore holds no claim, so any claim is another worker's. *)
    fun claimed () =
      case counted (fn () => read_shared_heap_claim remote claim_key) of
          SOME text =>
            shared_heap_claim_holds shared_heap_upload_seconds "" (Time.toSeconds (Time.now ())) text
        | NONE => false
    (* The claimant publishes the heap before releasing its claim. *)
    fun found seen heap =
      (heap, case (seen, heap) of
                 (false, NONE) => "miss"
               | (false, SOME _) => "hit"
               | (true, NONE) => "wait-miss"
               | (true, SOME _) => "wait-hit")
    fun wait seen =
      if not (claimed ()) then found seen (heap ())
      else if Time.>= (Time.now (), deadline) then (NONE, "wait-timeout")
      else (OS.Process.sleep shared_heap_poll;
            case heap () of
                NONE => wait true
              | some => found true some)
  in
    wait false
  end

(* A checkpoint a build can resume from, under its key in the shared cache. *)
type shared_candidate =
  {kind : string, key : string, boundary : int, path : string, sidecars : string list,
   proof_span : (int * int) option, accepts : unit -> bool}

(* The records a checkpoint's state may have beside it. *)
val shared_sidecar_suffixes = [".ok", ".meta", ".prefix"]

(* Later boundaries first and, at one boundary, a failed prefix before the
   context, the order in which a local build prefers them. *)
fun shared_candidates policy base {theorem_checkpoints, declaration_checkpoints, termination_diagnostics = _} =
  let
    val timeout = tactic_timeout policy
    val theorem_checkpoints = List.filter (not o #in_local) theorem_checkpoints
    fun theorem (cp : HolbuildTheoryCheckpoints.checkpoint) : shared_candidate =
      {kind = "theorem_context", key = #checkpoint_key cp, boundary = #boundary cp,
       path = #context_path cp, sidecars = [".ok"], proof_span = NONE,
       accepts = fn () => theorem_context_checkpoint_exists timeout base cp}
    fun declaration (cp : HolbuildTheoryCheckpoints.declaration_checkpoint) : shared_candidate =
      {kind = "definition_context", key = #checkpoint_key cp, boundary = #boundary cp,
       path = #context_path cp, sidecars = [".ok"], proof_span = NONE,
       accepts = fn () => declaration_context_checkpoint_exists timeout base cp}
    (* A failed prefix's local identity is its .ok fields; the recorded
       timeout is checked on restore, as for contexts. *)
    fun failed (cp : HolbuildTheoryCheckpoints.checkpoint) : shared_candidate =
      {kind = "failed_prefix",
       key = HolbuildHash.string_sha256
               (KV.join
                  (List.filter (fn line => not (Option.isSome (KV.value "proof_timeout" line)))
                               (String.fields (fn c => c = #"\n") (#failed_prefix_ok cp)))),
       boundary = #boundary cp, path = #failed_prefix_path cp,
       sidecars = [".ok", ".meta", ".prefix"],
       proof_span = SOME (#theorem_start cp, #tactic_start cp),
       accepts = fn () => Option.isSome (failed_prefix_checkpoint timeout cp)}
    fun before_ (a : shared_candidate) (b : shared_candidate) =
      #boundary a > #boundary b orelse
      (#boundary a = #boundary b andalso #kind a = "failed_prefix")
    fun insert c [] = [c]
      | insert c (d :: ds) = if before_ c d then c :: d :: ds else d :: insert c ds
  in
    if not (theorem_checkpoints_enabled policy) then [] else
    List.foldl (fn (c, sorted) => insert c sorted) []
      ((if proof_steps_enabled policy then map failed theorem_checkpoints else []) @
       map theorem theorem_checkpoints @ map declaration declaration_checkpoints)
  end

(* The remote cache recognizes blob= lines as references. *)
fun shared_manifest_blob_line (role, sha, arg) =
  "blob=" ^ sha ^ " " ^ role ^ (if arg = "" then "" else " " ^ arg)

fun shared_manifest header kind entries =
  KV.render (header :: (case kind of SOME k => ["kind=" ^ k] | NONE => []) @ map shared_manifest_blob_line entries)

(* The fewest missing modules a writer starts for once the store has its
   base theories.  A writer costs about as much to start as loading
   sixteen theories from their .dat files instead of their modules, so an
   action that lacks only the few parents just built loads those from
   their .dat files. *)
fun module_writer_min_missing () =
  (* Tests lower it (HOLBUILD_TEST_MODULE_MIN_MISSING). *)
  case Option.mapPartial Int.fromString (OS.Process.getEnv "HOLBUILD_TEST_MODULE_MIN_MISSING") of
      SOME n => n
    | NONE => 16

fun shared_manifest_entries text =
  let
    fun entry line blob =
      case String.fields (fn c => c = #" ") blob of
          sha :: role :: arg =>
            if sha256_text sha then (role, sha, String.concatWith " " arg)
            else raise Error ("malformed shared checkpoint manifest line: " ^ line)
        | _ => raise Error ("malformed shared checkpoint manifest line: " ^ line)
  in
    List.mapPartial (fn line => Option.map (entry line) (KV.value "blob" line)) (KV.lines text)
  end

(* Files the module writer leaves in a toolchain's store beside its
   modules and its lock.  [module_store_unsupported]: the toolchain has
   HOL's module helper but its runtime or Meta cannot write modules, so no
   writer runs again for it (the store, named by the HOL directory, is per
   Poly/ML runtime).  [module_store_base_theories]: the theories of the
   toolchain's base state, one per line; they are in the state, so HOL
   writes no module for them. *)
val module_store_unsupported = "unsupported"
val module_store_base_theories = "base-theories"

(* Whether the toolchain's HOL can write theory modules, as far as is known
   before trying. *)
fun module_writer_supported tc =
  file_exists (Path.concat (#holdir tc, "tools-poly/poly/theory_modules.ML")) andalso
  not (path_exists (Path.concat (module_store tc, module_store_unsupported)))

(* A deps heap entry's `missing=` line: how many of the modules its cone
   expects the heap doesn't load, when its publisher knew.  Readers before
   it take only `blob=` lines. *)
fun heap_entry_missing text = Option.mapPartial Int.fromString (KV.find "missing" (KV.lines text))

(* A deps heap entry saved short of its cone's modules: one that lacks
   module_writer_min_missing or more, or, for a toolchain that writes
   modules (MODULES), one that loads none and doesn't say, as published
   before entries said.  A host whose store has since got the modules
   saves a heap that loads them, and replaces it. *)
fun short_heap_entry modules text =
  case heap_entry_missing text of
      SOME n => n >= module_writer_min_missing ()
    | NONE => modules andalso not (List.exists (fn (role, _, _) => role = "module") (shared_manifest_entries text))

(* The index is a hint. Checkpoint validation still applies. *)
val shared_index_header = "holbuild-shared-checkpoint-index-v1"
val shared_index_limit = 1024

fun shared_theory_key header heap_key (action : theory_action) =
  HolbuildHash.string_sha256
    (KV.render [header, "heap=" ^ heap_key, "package=" ^ #package action, "path=" ^ #relative_path action])

val shared_index_key = shared_theory_key shared_index_header

fun shared_index_text keys =
  KV.render (shared_index_header :: map (fn key => "checkpoint=" ^ key) keys)

fun shared_index_keys text =
  case KV.lines text of
      header :: lines => if header = shared_index_header then SOME (KV.values "checkpoint" lines) else NONE
    | [] => NONE

(* The standalone prefix ends at the toolchain's base state. *)
val shared_standalone_header = "holbuild-shared-failed-prefix-v1"

val shared_standalone_key = shared_theory_key shared_standalone_header

(* A worker's own record of the failed prefix it last left for a theory on
   a heap, in the heap's store family (so evicted with it), named by the
   theory's index key.  exec-action --last-host tries it before the remote
   index and candidates; it names the blobs of the prefix's chain, which
   the restore checks as it does a remote entry's. *)
val local_record_header = "holbuild-local-prefix-record-v1"
(* A record of a prefix staged and not yet uploaded, which releases that
   predate staging refuse: they would take its blobs as in the cache. *)
val local_staged_record_header = "holbuild-local-staged-prefix-record-v1"

fun local_record_path store heap record_key =
  Path.concat (Path.concat (Path.concat (store, heap), "records"), record_key)

(* Byte 0 protects selection while an early failure saves its prefix.
   Byte 1 orders uploads. Older drivers lock the whole file for uploads. *)
fun local_record_lock_path store heap record_key =
  Path.concat (Path.concat (Path.concat (store, heap), "record-locks"), record_key)

fun record_lock_range fd byte ltype =
  ignore (Posix.IO.setlk (fd, Posix.IO.FLock.flock
    {ltype = ltype, whence = Posix.IO.SEEK_SET, start = byte, len = 1, pid = NONE}))

(* Closing any descriptor of an fcntl lock file drops every range this
   process holds on it. Reuse its descriptor through selection and upload. *)
fun record_locks cancelled =
  let
    fun check_cancelled () =
      if !cancelled then raise ActionFailed (UnavailableFailure, "interrupted") else ()
    val record_fds = ref []
    fun acquire_record path byte ltype wait =
      let
        val fd =
          case List.find (fn (name, _) => name = path) (!record_fds) of
              SOME (_, fd) => fd
            | NONE =>
                let
                  val _ = ensure_parent path
                  val fd = HolbuildFileLock.open_lock_file path
                in
                  HolbuildFileLock.set_close_on_exec fd;
                  record_fds := (path, fd) :: !record_fds;
                  fd
                end
        val follower = byte = 0 andalso ltype = Posix.IO.F_RDLCK
        fun lock warned =
          (if follower then check_cancelled () else ();
           record_lock_range fd byte ltype;
           SOME (fn () => record_lock_range fd byte Posix.IO.F_UNLCK))
          handle OS.SysErr (_, SOME err) =>
            if wait andalso not (!cancelled) andalso
               (err = Posix.Error.acces orelse err = Posix.Error.again orelse err = Posix.Error.intr)
            then
              (if follower andalso not warned then
                 HolbuildStatus.message_stdout "holbuild resume: waiting for this host's failed prefix\n"
               else ();
               ignore (Posix.Process.sleep (Time.fromMilliseconds 1));
               lock true)
            else (if follower then check_cancelled () else (); NONE)
      in lock false end
      handle OS.SysErr _ => NONE
  in
    {acquire = acquire_record, close = fn () => List.app (HolbuildFileLock.close_fd o #2) (!record_fds)}
  end

fun with_record_range acquire path (byte : Position.int) ltype wait f =
  case acquire path byte ltype wait of
      NONE => NONE
    | SOME release => (SOME (f ()) before release ()) handle e => (release (); raise e)

(* The lock held only while a record is checked and written or removed:
   staging takes it without waiting for an upload. *)
fun local_record_write_lock_path store heap record_key =
  local_record_lock_path store heap record_key ^ ".write"

(* SOME (F ()) under the lock at PATH; NONE, without running F, if the
   lock can't be taken. *)
fun under_lock path f =
  case (SOME (HolbuildFileLock.acquire_exclusive_path_wait {path = path}) handle _ => NONE) of
      NONE => NONE
    | SOME lock =>
        (SOME (f ()) before HolbuildFileLock.release lock)
        handle e => (HolbuildFileLock.release lock; raise e)

(* Removes the record at PATH only while it still reads TEXT: another slot
   may have written a later record since TEXT was read.  Under the record's
   write lock, which every writer holds. *)
fun remove_record_if_unchanged path text =
  if ((read_text path = text) handle _ => false) then remove_file path else ()

(* The name of a host's failed-prefix record for INDEX_KEY: one per client
   CHECKOUT (exec-action --checkout), so that checkouts building the same
   theory each keep their own; one per INDEX_KEY without one. *)
fun local_record_key index_key NONE = index_key
  | local_record_key index_key (SOME checkout) =
      HolbuildHash.string_sha256 (index_key ^ "\ncheckout=" ^ checkout ^ "\n")

fun prefix_hint_path store checkout action =
  Path.concat (Path.concat (store, ".preloads"), local_record_key (shared_index_key "" action) checkout)

fun local_record_text {theory, deps, root, heap, key, attempt, run, proof_span} entries =
  KV.render
    ([case attempt of SOME _ => local_staged_record_header | NONE => local_record_header,
      "theory=" ^ theory, "deps=" ^ deps, "root=" ^ root, "heap=" ^ heap,
      "kind=failed_prefix", "key=" ^ key, "run=" ^ run] @
     (case attempt of SOME a => ["attempt=" ^ a] | NONE => []) @
     (case proof_span of
          SOME (start, tactic) => ["proof_span=" ^ Int.toString start ^ " " ^ Int.toString tactic]
        | NONE => []) @
     map shared_manifest_blob_line (List.filter (fn (role, _, _) => role <> "heap") entries))

fun promoted_record_text attempt text =
  let
    val attempt_line = KV.field ("attempt", attempt)
    val lines = KV.lines text
    fun promote line =
      if isSome (KV.value "attempt" line) then NONE
      else SOME (if line = local_staged_record_header then local_record_header else line)
  in
    if List.exists (fn line => line = attempt_line) lines then
      SOME (case List.mapPartial promote lines of [] => "" | kept => KV.render kept)
    else NONE
  end
(* THEORY: the action's theory as its batch names it, package:Theory, for
   the worker's log lines (shared_heap_line). *)
type shared_context =
  {store : string, checkpoint_root : string, heap_key : string, index_key : string, record_key : string,
   standalone_key : string, prefix_hint : string,
   base_state : string, deps_key : string, deps_loaded : string, requested_timeout : real option,
   candidates : shared_candidate list, module_store : string, modules : bool, heap_only : bool,
   theory : string}

(* A worker log line saying what became of the deps heap under HEAP_KEY
   when THEORY looked it up or published it (WHAT), and the result: so a
   miss joins on the key to the publish, or its absence, before it. *)
fun shared_heap_line what theory heap_key result =
  HolbuildStatus.message_stdout
    (String.concat ["holbuild shared-heap ", what, " theory=", theory, " heap=", heap_key, " result=", result, "\n"])

(* HEAP_ONLY (exec-action --share-deps-heap): the deps heap is shared, and
   no checkpoint the script saved: a script checkpoint's state, a failed
   prefix's above all, may hold what code outside its key did. *)
fun shared_context heap_only checkout cache checkpoint_root tc root policy (action : theory_action) checkpoints
    : shared_context =
  let
    val base = action_checkpoint_base checkpoint_root action
    val heap_key = shared_heap_key tc root action
    val index_key = shared_index_key heap_key action
  in
    {store = share_store cache, checkpoint_root = checkpoint_root,
     heap_key = heap_key, index_key = index_key, record_key = local_record_key index_key checkout,
     standalone_key = shared_standalone_key heap_key action,
     prefix_hint = prefix_hint_path (share_store cache) checkout action,
     base_state = FS.fullPath (HolbuildToolchain.base_state tc),
     deps_key = #deps_key action,
     deps_loaded = deps_loaded_path base (#deps_key action),
     requested_timeout = tactic_timeout policy,
     candidates = if heap_only then [] else shared_candidates policy base checkpoints,
     module_store = module_store tc, modules = module_writer_supported tc, heap_only = heap_only,
     theory = #package action ^ ":" ^ #logical action}
  end

fun heap_parent_ok base_state heap =
  case saved_parent heap of
      SOME parent => (FS.fullPath parent = base_state handle OS.SysErr _ => false)
    | NONE => false

fun shared_heap_parent_ok ({deps_loaded, base_state, ...} : shared_context) = heap_parent_ok base_state deps_loaded

fun staged_heap_dir store heap_key = store_path store heap_key "pending"

fun local_heap_modules_present store heap =
  List.all (fn (id, path) => store_module_file store path andalso module_file_id path = SOME id) (saved_module_ids heap)

(* The parent copies the child's file before trusting it in the host store.
   Keep the verified bytes leased while publishing and while any sibling
   uses them, including a sibling that links across mounts. *)
fun stage_deps_heap ({store, heap_key, deps_key, deps_loaded, base_state, module_store, ...} : shared_context) attempt =
  case (!captured_deps_heap, !captured_heap_modules) of
      (SOME sha, SOME _) =>
        if not (deps_checkpoint_exists deps_loaded deps_key) then NONE
        else
          let
            val _ = lease_store_family store heap_key
            val _ = lease_store_family store sha
            val file = store_path store sha sha
            val tmp = store_temp file
            val marker = Path.concat (staged_heap_dir store heap_key, attempt)
            fun stage () =
              (copy_binary deps_loaded tmp;
               if HolbuildHash.file_sha256 tmp = sha andalso heap_parent_ok base_state tmp andalso
                  local_heap_modules_present module_store tmp
               then
                 let
                   val text = sha ^ " " ^ LargeInt.toString (Time.toSeconds (Time.now ())) ^ "\n"
                 in
                   rename_replace {old = tmp, new = file};
                   ensure_parent marker;
                   write_text_atomic marker text;
                   SOME ({file = file, sha = sha}, fn () => remove_file marker)
                 end
               else NONE)
          in
            (stage () before remove_file tmp) handle e => (remove_file tmp; raise e)
          end
    | _ => NONE

fun tree_relative root path =
  if String.isPrefix (root ^ "/") path then SOME (String.extract(path, size root + 1, NONE)) else NONE

fun tree_path root rel =
  if rel = "" orelse escapes rel then raise Error ("shared checkpoint path leaves the checkpoint tree: " ^ rel)
  else Path.concat(root, rel)

fun prefix_preload acquire_record store checkout checkpoint_root tc (action : theory_action) =
  let
    fun pair [a, b] = (a, b) | pair _ = raise PreloadUnavailable
    fun only [a] = a | only _ = raise PreloadUnavailable
    val (heap, key) = pair (String.tokens Char.isSpace (read_text (prefix_hint_path store checkout action)))
    val _ = if sha256_text heap andalso sha256_text key then () else raise PreloadUnavailable
    val _ = if try_lease_store_family store heap then () else raise PreloadUnavailable
    val record =
      valOf (with_record_range acquire_record (local_record_lock_path store heap key)
               0 Posix.IO.F_RDLCK false (fn () => read_text (local_record_path store heap key)))
    val lines = KV.lines record
    fun field name = valOf (KV.find name lines)
    val _ = if field "theory" = #package action ^ ":" ^ #logical action andalso
               field "root" = checkpoint_root andalso field "heap" = heap andalso
               field "kind" = "failed_prefix" andalso sha256_text (field "deps")
            then () else raise PreloadUnavailable
    val (start, tactic) = pair (String.tokens Char.isSpace (field "proof_span"))
    val (start, tactic) = (valOf (strict_nonnegative_int start), valOf (strict_nonnegative_int tactic))
    val entries = shared_manifest_entries record
    val ok = only (List.mapPartial (fn ("sidecar", sha, ".ok") => SOME sha | _ => NONE) entries)
    val base = action_checkpoint_base checkpoint_root action
    val deps_key = field "deps"
    val deps = deps_loaded_path base deps_key
    val theory_root = theorem_checkpoints_for_deps_root base deps_key
    fun state_path rel =
      let val path = tree_path checkpoint_root rel
      in if String.isPrefix (theory_root ^ "/") path andalso String.isSuffix ".save" path
         then path else raise PreloadUnavailable end
    val leaf = only (List.mapPartial (fn ("leaf", sha, rel) => SOME (state_path rel, sha) | _ => NONE) entries)
    val spine = List.mapPartial (fn ("spine", sha, rel) => SOME (state_path rel, sha) | _ => NONE) entries
    val states = (deps, heap) :: spine @ [leaf]
    fun blob sha = store_path store heap sha
    fun place (path, sha) =
      let val saved = blob sha
      in
        if not (file_exists saved) orelse path_exists path then raise PreloadUnavailable
        else (ensure_parent path; place_state saved path)
             handle e => (remove_file path; raise e)
      end
    val placed = ref []
    fun discard () = List.app (remove_file o #1) (!placed)
    val _ = (List.app (fn state => (place state; placed := state :: !placed)) states;
             if heap_parent_ok (FS.fullPath (HolbuildToolchain.base_state tc)) deps
             then () else raise PreloadUnavailable)
            handle e => (discard (); raise e)
    val prefix_ok = KV.lines (read_text (blob ok)) handle e => (discard (); raise e)
    fun predict source =
      let val (pre, header) = HolbuildHash.file_prefix_parts_sha256 source start tactic
      in
        if KV.find "pre_theorem_key" prefix_ok =
             SOME (script_prefix_key (#inputs_key action) (nondefault_source_name action) pre) andalso
           KV.find "header_key" prefix_ok = SOME header
        then (#1 leaf, "prefix") else (deps, "deps")
      end handle Subscript => (deps, "deps")
  in
    SOME {states = states, predict = predict}
  end
  handle _ => NONE

(* The files restored, with their SHA-256s, and the heap they are on; and
   the entries found naming blobs the cache no longer holds, with those
   blobs, which the publish replaces. *)
(* POISONED: the entry of a heap given up because its modules could not be
   verified, which the publish replaces unless it changed.
   ENTRY: the entry of the heap restored.
   PREFIX: the failed prefix restored on it, by its key, with the entries
   naming its chain, which the publish records (local_record_path). *)
type shared_restore =
  {heap : string option, files : (string * string) list, stale : string list, missing : string list,
   poisoned : string option, entry : string option,
   prefix : {key : string, entries : (string * string * string) list} option}

val nothing_restored : shared_restore =
  {heap = NONE, files = [], stale = [], missing = [], poisoned = NONE, entry = NONE, prefix = NONE}

(* A module file, against the heap entry's digest and the heap's id. *)
datatype heap_module_state = ModuleMatches | ModuleWrong | ModulePoisoned

(* Before the run: the latest checkpoint the cache holds for this source,
   else the heap, placed in the action's checkpoint tree, which is empty. *)
(* With RESUMES false the run saves every boundary itself, so only the heap
   is restored: a linked checkpoint would sit where it saves. *)
(* FETCH_MODULES installs (digest, filename, id) triples from the heap
   entry into this host's module store, and returns the files whose blob
   has another id and the digests of the blobs the cache has lost.
   DECLINES says whether the run leaves the published heap and its
   checkpoints, to preload afresh (declines_short_heap); on a short heap
   whose checkpoint index lists a failed prefix ahead of any deeper
   checkpoint, it is asked only when no such failed prefix restores.
   LAST_HOST (exec-action --last-host): this host ran the theory's latest
   action that saved checkpoints, so its own record of the failed prefix
   it left (local_record_path) is tried first; only read with
   RECORD_READ_ONLY. *)
fun restore_shared_checkpoints_with_preload keep stop preload_start acquire_record remote (ctx as {store, checkpoint_root, heap_key, index_key, standalone_key, base_state,
                                              deps_key, deps_loaded, module_store,
                                              requested_timeout, candidates, theory, ...} : shared_context) resumes
                               last_host record_read_only fetch_modules declines =
  let
    (* What the lookup of the deps heap found (shared_heap_line). *)
    val lookup = ref "miss"
    val stale = ref ([] : string list)
    val missing = ref ([] : string list)
    val heap_entry = ref (NONE : string option)
    val heap_rechecked = ref false
    val poisoned = ref (NONE : string option)
    val restored_prefix = ref (NONE : {key : string, entries : (string * string * string) list} option)
    exception RefreshHeap of string option
    (* Each entry read from the remote cache counts one rstgetn. *)
    fun remote_read f = (add_restore_step "rstgetn" 1; f ())
    fun missing_blob key sha =
      (warn ("the cache lost blob " ^ sha ^ " of shared entry " ^ key);
       stale := key :: !stale; missing := sha :: !missing)
    val no_files = {heap = NONE, files = []}
    fun wipe () = (stop (); remove_tree checkpoint_root)
    fun place heap (sha, dst) =
      if keep (dst, sha) then add_restore_step "rsthitn" 1
      else place_shared_blob remote store heap {sha = sha, dst = dst, save = true}
    (* States, failed prefixes' too, are linked: the run removes or renames
       over a state before saving its own (begin_replacement,
       advance_failed_prefix_checkpoint), never writing into it.  Sidecars
       are copies: a failed prefix's first save writes its .meta and .prefix
       in place. *)
    fun place_sidecar heap (sha, dst) = place_shared_blob remote store heap {sha = sha, dst = dst, save = false}
    fun heap_placed heap =
      (write_text (checkpoint_ok_path deps_loaded) (deps_checkpoint_ok_text deps_key);
       touch_dir (Path.concat(store, heap)))
    fun place_heap heap = (place heap (heap, deps_loaded); heap_placed heap)
    val heap_modules = ref (Redblackmap.mkDict String.compare : (string, string) Redblackmap.dict)
    fun add_digest (("module", sha, file), digests) =
          if not (heap_module_name file) then digests
          else
            (case Redblackmap.peek (digests, file) of
                 NONE => Redblackmap.insert (digests, file, sha)
               | SOME old => if old = sha then digests
                             else raise Error ("conflicting theory module digests for " ^ file))
      | add_digest (_, digests) = digests
    fun digest path =
      if Path.dir path = module_store then Redblackmap.peek (!heap_modules, Path.file path) else NONE
    fun sha256 path = (add_restore_step "rstmodhashn" 1; HolbuildHash.file_sha256 path)
    val inspect = HolbuildModuleVerification.inspect_with_stamp
      {store = module_store, read_id = HolbuildModuleVerification.read_id, read_sha256 = sha256}
    val changed_since_preload = ref false
    (* Match the manifest digest and the ID the heap needs. A matching
       digest with another ID is checked again on a private link: a
       replacement between those reads must not condemn the entry. *)
    fun module_state (id, path) =
      case digest path of
          NONE => ModuleWrong
        | SOME sha =>
            let
              fun observed NONE = ModuleWrong
                | observed (SOME {sha256, id = found}) =
                    if sha256 <> sha then ModuleWrong
                    else case found of SOME other => if other = id then ModuleMatches else ModulePoisoned
                                     | NONE => ModuleMatches
              fun confirm () =
                let val link = store_temp path
                in
                  (Posix.FileSys.link {old = path, new = link};
                   observed (HolbuildModuleVerification.read_uncached sha256 link) before remove_file link)
                  handle e => (remove_file link; raise e)
                end
            in
              case inspect (Path.file path) of
                  NONE => ModuleWrong
                | SOME (stamp, value) =>
                    (Option.app (fn start =>
                       if HolbuildStatCache.racy_at start stamp then changed_since_preload := true else ()) preload_start;
                     case observed (SOME value) of ModulePoisoned => confirm () | state => state)
            end
            handle OS.SysErr _ => ModuleWrong | IO.Io _ => ModuleWrong
    (* Includes verifying the files or using their stat-validated records. *)
    fun module_states modules =
      let val checks = map (fn module => (module, ref ModuleWrong)) modules
      in
        restore_step "rstmodhash" (fn () =>
          transfer_all (fn (module, state) => state := module_state module) checks);
        map (fn (module, state) => (module, !state)) checks
      end
    fun in_state state checks = List.mapPartial (fn (module, s) => if s = state then SOME module else NONE) checks
    val modules_ok = ref (NONE : bool option)
    fun drop_heap why module =
      (poisoned := !heap_entry; add_restore_step "rstmoddropn" 1; warn (why ^ ": " ^ module); false)
    fun drop_poisoned module =
      drop_heap "the shared deps-loaded heap's entry names a theory module of another id" module
    (* The heap entry may have changed while we checked its modules.
       Recheck once before acting on a module of another ID. *)
    fun refresh_heap_on_mismatch checks =
      if !heap_rechecked orelse List.all (fn (_, state) => state = ModuleMatches) checks then ()
      else
        let
          val fresh = restore_step "rstprobe" (fn () =>
            HolbuildRemoteCache.required (fn () => remote_read (fn () => read_heap_entry remote heap_key)))
          val _ = heap_rechecked := true
        in
          if fresh = !heap_entry then () else raise RefreshHeap fresh
        end
    fun heap_modules_ok () =
      case !modules_ok of
          SOME ok => ok
        | NONE =>
            let
              val checks = module_states (saved_module_ids deps_loaded)
              val _ = if !changed_since_preload orelse List.exists (fn (_, state) => state <> ModuleMatches) checks
                      then stop () else ()
              val _ = refresh_heap_on_mismatch checks
              val ok =
                case (in_state ModulePoisoned checks, in_state ModuleWrong checks) of
                    ((_, path) :: _, _) => drop_poisoned path
                  | ([], []) => true
                  | ([], wrong) =>
                      let
                        fun want (id, path) = Option.map (fn sha => (sha, Path.file path, id)) (digest path)
                        val {other_ids, lost} =
                          restore_step "rstmodfetch" (fn () => fetch_modules (List.mapPartial want wrong))
                        val _ =
                          List.app (fn sha => warn ("the cache lost blob " ^ sha ^ " of shared entry " ^ heap_key))
                                   lost
                        val rechecked = module_states wrong
                        val still = in_state ModuleWrong rechecked
                        val fetched = length wrong - length still - length (in_state ModulePoisoned rechecked)
                      in
                        add_restore_step "rstmodn" (LargeInt.fromInt fetched);
                        case (other_ids, in_state ModulePoisoned rechecked, still) of
                            (file :: _, _, _) => drop_poisoned file
                          | ([], (_, path) :: _, _) => drop_poisoned path
                          | ([], [], []) => true
                          | ([], [], (_, path) :: _) =>
                              drop_heap "the shared deps-loaded heap needs a missing or unverifiable theory module" path
                      end
            in
              modules_ok := SOME ok;
              ok
            end
    (* Once the heap is given up for a module, no candidate on it is tried
       or counted: the run preloads afresh. *)
    fun modules_given_up () = !modules_ok = SOME false
    fun single role entries =
      case List.filter (fn (r, _, _) => r = role) entries of
          [(_, sha, arg)] => (sha, arg)
        | _ => raise Error ("shared checkpoint manifest needs one " ^ role)
    fun is_base_state path = (FS.fullPath path = base_state handle OS.SysErr _ => false)
    (* Each file's recorded parent is the next one down the chain, to the
       deps heap, or with no heap to the base state. *)
    fun chain_ok heap paths =
      case paths of
          [] => true
        | [last] =>
            (case (heap, saved_parent last) of
                 (SOME _, parent) => parent = SOME deps_loaded
               | (NONE, SOME parent) => is_base_state parent
               | (NONE, NONE) => false)
        | p :: (rest as q :: _) => saved_parent p = SOME q andalso chain_ok heap rest
    (* A checkpoint is chained to the heap its manifest names, so only those
       on the heap now published under heap_key are restored. *)
    fun candidate_key (c : shared_candidate) = shared_checkpoint_key heap_key (#kind c) (#key c)
    (* Places checkpoint C and the chain its manifest ENTRIES name under it:
       on HEAP, or with none on the base state, the chain's lowest file then
       naming its store family. *)
    fun restore_chain key heap (c : shared_candidate) entries =
      let
        val (leaf, leaf_rel) = single "leaf" entries
        val _ = if tree_path checkpoint_root leaf_rel = #path c then ()
                else raise Error "shared checkpoint manifest names another checkpoint"
        val spine =
          List.mapPartial (fn ("spine", sha, rel) => SOME (sha, tree_path checkpoint_root rel) | _ => NONE)
                          entries
        (* The spine's own records, so that a retry after HOL rejects
           the leaf resumes from the checkpoint under it. *)
        val spine_sidecars =
          List.mapPartial
            (fn ("spine-sidecar", sha, rel) =>
                  let val path = tree_path checkpoint_root rel
                  in
                    if List.exists (fn (_, p) => List.exists (fn suffix => path = p ^ suffix)
                                                             shared_sidecar_suffixes)
                                   spine
                    then SOME (sha, path)
                    else raise Error ("unexpected shared checkpoint sidecar " ^ rel)
                  end
              | _ => NONE)
            entries
        val sidecars =
          List.mapPartial
            (fn ("sidecar", sha, suffix) =>
                  if List.exists (fn s => s = suffix) (#sidecars c) then SOME (sha, #path c ^ suffix)
                  else raise Error ("unexpected shared checkpoint sidecar " ^ suffix)
              | _ => NONE)
            entries
        val family = case (heap, spine) of
                         (SOME heap, _) => heap
                       | (NONE, (bottom, _) :: _) => bottom
                       | (NONE, []) => leaf
        val heap_files = case heap of SOME heap => [(heap, deps_loaded)] | NONE => []
        val restored = heap_files @ spine @ spine_sidecars @ ((leaf, #path c) :: sidecars)
      in
        (* The small .ok first: a checkpoint with a laxer timeout than
           requested is skipped before its chain is fetched. *)
        (restore_step "rstplace" (fn () => List.app (place_sidecar family) sidecars);
        if not (checkpoint_timeout_satisfies requested_timeout (#path c)) then (wipe (); NONE)
        else
          (restore_step "rstplace" (fn () =>
             (transfer_all (fn (placer, file) => placer family file)
                (map (fn file => (place, file)) (heap_files @ spine @ [(leaf, #path c)]) @
                 map (fn f => (place_sidecar, f)) spine_sidecars);
              Option.app heap_placed heap));
           if (not (Option.isSome heap) orelse shared_heap_parent_ok ctx andalso heap_modules_ok ()) andalso
              chain_ok heap (#path c :: rev (map #2 spine)) andalso #accepts c () then
             (HolbuildStatus.message_stdout
                ("restored shared " ^ (if Option.isSome heap then "" else "standalone ") ^ #kind c ^
                 " checkpoint " ^ leaf_rel ^ "\n");
              HolbuildStatus.message_stdout
                ("holbuild resume: selected shared " ^ #kind c ^ " checkpoint " ^ key ^ "\n");
              if Option.isSome heap andalso #kind c = "failed_prefix" then
                restored_prefix := SOME {key = #key c, entries = entries}
              else ();
              SOME {heap = heap, files = map (fn (sha, path) => (path, sha)) restored})
           else (warn ("shared checkpoint failed validation: " ^ leaf_rel); wipe (); NONE)))
      end
    fun restore_entry key restore =
      restore ()
      handle e as RefreshHeap _ => raise e
           | MissingSharedBlob sha => (missing_blob key sha; wipe (); NONE)
           | e => (warn ("could not restore shared checkpoint: " ^ General.exnMessage e);
                   wipe (); NONE)
    (* A fetched manifest whose checkpoint isn't restored is a rejection. *)
    fun counting_rejection kind key restored =
      case restored of
          NONE =>
            (add_restore_step "rstrejectn" 1;
             HolbuildStatus.message_stdout
               ("holbuild resume: rejected shared " ^ kind ^ " checkpoint " ^ key ^ "\n");
             NONE)
        | SOME _ => restored
    fun try_candidate published_heap (c : shared_candidate, fetched) =
      case fetched of
          NONE => NONE
        | SOME action =>
          if modules_given_up () then NONE
          else
            let
              val restored =
                restore_entry (candidate_key c) (fn () =>
                  let
                    fun on_published {blobs = _, manifest} =
                      #1 (single "heap" (shared_manifest_entries manifest)) = published_heap
                    (* A cache in front of the store may still serve an entry
                       chained to a heap the store has since replaced, so the
                       store's own is asked for before the entry is rejected. *)
                    val current =
                      if on_published action then SOME action
                      else remote_read (fn () => HolbuildRemoteCache.revalidating (fn () =>
                             HolbuildRemoteCache.fetch_action remote (candidate_key c)))
                  in
                    case current of
                        SOME found =>
                          if not (on_published found) then NONE
                          else restore_chain (candidate_key c) (SOME published_heap) c
                                 (shared_manifest_entries (HolbuildRemoteCache.remember_action remote found))
                      | NONE => NONE
                  end)
            in
              if modules_given_up () then NONE else counting_rejection (#kind c) (candidate_key c) restored
            end
    (* The theory's standalone failed prefix: the failed-prefix candidate at
       the path its manifest names. *)
    fun try_standalone () =
      case restore_step "rstprobe" (fn () =>
             remote_read (fn () => HolbuildRemoteCache.revalidating (fn () =>
               HolbuildRemoteCache.fetch_action remote standalone_key))) of
          NONE => NONE
        | SOME action =>
            counting_rejection "standalone failed_prefix" standalone_key (restore_entry standalone_key (fn () =>
              let
                (* Only the manifest of a candidate it tries records its blobs
                   as present, as in first_window. *)
                val text = #manifest action
                val entries = shared_manifest_entries text
                val path = tree_path checkpoint_root (#2 (single "leaf" entries))
                val key = KV.find "key" (KV.lines text)
              in
                case List.find (fn c => #kind c = "failed_prefix" andalso #path c = path andalso key = SOME (#key c))
                               candidates of
                    SOME c => (ignore (HolbuildRemoteCache.remember_action remote action);
                               restore_chain standalone_key NONE c entries)
                  | NONE => NONE
              end))
    (* Fetch a window of manifests at once, then try them in order. Every
       fetch has ended before a window is tried, and only a manifest that is
       tried records its blobs as present. *)
    fun first_window heap candidates =
      case candidates of
          [] => NONE
        | _ => if modules_given_up () then NONE else
            let
              val n = Int.min (remote_probe_width, length candidates)
              val window = map (fn c => (c, ref NONE)) (List.take (candidates, n))
              val _ = restore_step "rstprobe" (fn () =>
                        parallel_all n (fn (c, fetched) =>
                                          let
                                            val fetch = fn () =>
                                              HolbuildRemoteCache.fetch_action remote (candidate_key c)
                                          in
                                            fetched := remote_read (fn () =>
                                              if #kind c = "failed_prefix" then
                                                HolbuildRemoteCache.revalidating fetch
                                              else fetch ())
                                          end)
                                       window)
            in
              case first_some (try_candidate heap) (map (fn (c, fetched) => (c, !fetched)) window) of
                  SOME restored => SOME restored
                | NONE => first_window heap (List.drop (candidates, n))
            end
    (* Without an index (a heap published before there were any) every
       candidate is probed.  Every build of the theory replaces the index,
       so the cache is asked to check its copy: one in front of the store
       may still hold an index from before the last build's publish.  Also
       says whether an index was read. *)
    fun listed [] = ([], false)
      | listed candidates =
          let val count = Int.toString (length candidates)
          in
            case Option.mapPartial (shared_index_keys o #manifest)
                                   (restore_step "rstprobe" (fn () =>
                                      remote_read (fn () => HolbuildRemoteCache.revalidating (fn () =>
                                        HolbuildRemoteCache.fetch_action remote index_key)))) of
                NONE =>
                  (add_restore_step "rstindexn" 0;
                   HolbuildStatus.message_stdout
                     ("no shared checkpoint index: probing all " ^ count ^ " candidates\n");
                   (candidates, false))
              | SOME keys =>
                  let
                    val _ = add_restore_step "rstindexn" 1
                    val published = Redblackset.addList (Redblackset.empty String.compare, keys)
                    val kept = List.filter (fn c => Redblackset.member (published, candidate_key c)) candidates
                  in
                    HolbuildStatus.message_stdout
                      ("shared checkpoint index lists " ^ Int.toString (length kept) ^ " of " ^ count ^
                       " candidates\n");
                    (kept, true)
                  end
          end
    fun try_heap heap =
      (restore_step "rstplace" (fn () => place_heap heap);
       if shared_heap_parent_ok ctx andalso deps_checkpoint_exists deps_loaded deps_key andalso heap_modules_ok () then
         (HolbuildStatus.message_stdout "restored shared deps-loaded heap\n";
          {heap = SOME heap, files = [(deps_loaded, heap)]})
       else (lookup := "stale"; warn "shared deps-loaded heap failed validation"; wipe (); no_files))
      handle e as RefreshHeap _ => raise e
           | MissingSharedBlob sha => (lookup := "stale"; missing_blob heap_key sha; wipe (); no_files)
           | e => (lookup := (case e of HolbuildRemoteCache.Unavailable _ => "unavailable" | _ => "stale");
                   warn ("could not restore the shared heap: " ^ General.exnMessage e);
                   wipe (); no_files)
    (* Without a usable heap, a theory that saves none (not a target) may
       have published a failed prefix of its own. *)
    fun or_standalone (restored as {files = [], ...}) =
          (case (if resumes andalso not (#heap_only ctx) then try_standalone () else NONE) of
               SOME standalone => standalone
             | NONE => restored)
      | or_standalone restored = restored
    (* This host's record of the failed prefix it left on HEAP, checked as a
       remote entry is; a lost blob is fetched, as for one.  A record that
       doesn't restore is deleted and counted, and says nothing about any
       remote entry.  A run that saves no checkpoints (RECORD_READ_ONLY)
       only reads it: one it refuses stays for the checks that save, and
       is counted apart (rstlocalrorejn). *)
    fun restore_record heap text =
      let
        val path = local_record_path store heap (#record_key ctx)
        (* A refused record goes only under its lock, so no upload checking
           the record meanwhile finds it gone: while one holds the lock, it
           stays for the next check. *)
        fun remove_refused heap text =
          ignore (with_record_range acquire_record (local_record_lock_path store heap (#record_key ctx))
            1 Posix.IO.F_WRLCK false (fn () =>
              under_lock (local_record_write_lock_path store heap (#record_key ctx)) (fn () =>
                remove_record_if_unchanged path text)))
        (* CODE says why in phase-ms (rstlocalrejwhy): 1 the record is of
           another theory, deps, root or heap, or doesn't parse; 2 its key
           is none of this action's failed prefixes; 3 it didn't restore. *)
        fun refuse key code why =
          (if record_read_only then add_restore_step "rstlocalrorejn" 1
           else (Option.app (remove_refused heap) text; add_restore_step "rstlocalrejn" 1);
           add_restore_step "rstlocalrejwhy" code;
           HolbuildStatus.message_stdout
             ("holbuild resume: refused local failed_prefix record " ^ key ^ ": " ^ why ^ "\n");
           NONE)
      in
        case text of
            NONE => (add_restore_step "rstlocalmissn" 1; NONE)
          | SOME text =>
              let
                val lines = KV.lines text
                fun field name = KV.find name lines
                val key = getOpt (field "key", "?")
                val fits =
                  (List.take (lines, 1) = [local_record_header] orelse
                   List.take (lines, 1) = [local_staged_record_header]) andalso
                  field "theory" = SOME theory andalso field "deps" = SOME deps_key andalso
                  field "root" = SOME checkpoint_root andalso field "heap" = SOME heap andalso
                  field "kind" = SOME "failed_prefix"
                  handle Subscript => false
                val candidate =
                  if fits then List.find (fn c => #kind c = "failed_prefix" andalso SOME (#key c) = field "key")
                                         candidates
                  else NONE
              in
                case candidate of
                    NONE => if fits then refuse key 2 "not this action's" else refuse key 1 "not this action's"
                  | SOME c =>
                      let
                        val restored =
                          restore_chain (candidate_key c) (SOME heap) c (shared_manifest_entries text)
                          handle e as RefreshHeap _ => raise e
                               | e => (warn ("could not restore the local failed prefix record: " ^
                                             General.exnMessage e);
                                       wipe (); NONE)
                      in
                        if modules_given_up () then NONE
                        else
                          case restored of
                              NONE => (wipe (); refuse key 3 "failed validation")
                            | SOME found =>
                                (record_blobs := map #2 (List.filter (fn (_, sha) => sha <> heap) (#files found));
                                 record_attempt := field "attempt";
                                 add_restore_step "rstlocaln" 1;
                                 HolbuildStatus.message_stdout
                                   ("holbuild resume: restored local failed_prefix record " ^ key ^ "\n");
                                 SOME found)
                      end
              end
      end
    fun try_record heap =
      let
        val _ = lease_store_family store heap
        fun read () =
          let val text = SOME (read_text (local_record_path store heap (#record_key ctx))) handle _ => NONE
          in test_pause "HOLBUILD_TEST_PREFIX_SELECTED_PAUSE"; text end
        val text = Option.join (with_record_range acquire_record (local_record_lock_path store heap (#record_key ctx))
                     0 Posix.IO.F_RDLCK true read)
      in
        (* The family lease keeps the immutable blobs available once the
           record has been selected. Validation can involve cache reads. *)
        restore_record heap text
      end
      handle OS.SysErr _ => NONE | HolbuildFileLock.Error _ => NONE
    fun try_local_record heap =
      if last_host andalso resumes andalso not (#heap_only ctx) then try_record heap else NONE
    fun restore_heap text =
      (heap_entry := SOME text;
       case (let val entries = shared_manifest_entries text
             in
               heap_modules := List.foldl add_digest (Redblackmap.mkDict String.compare) entries;
               SOME (#1 (single "heap" entries))
             end
             handle e => (lookup := "stale";
                          warn ("could not restore the shared heap: " ^ General.exnMessage e); NONE)) of
           NONE => no_files
         | SOME heap =>
             case try_local_record heap of
                 SOME restored => restored
               | NONE =>
             if modules_given_up () then (lookup := "stale"; no_files) else
             let
               fun given_up () = (lookup := "stale"; no_files)
               fun declined () = declines {key = heap_key, heap = heap, entry = text}
               fun rest resumable =
                 case first_window heap resumable of
                     SOME restored => restored
                   | NONE => if modules_given_up () then given_up () else try_heap heap
               fun leading_prefixes (c :: cs) =
                     if #kind c = "failed_prefix"
                     then let val (prefixes, others) = leading_prefixes cs in (c :: prefixes, others) end
                     else ([], c :: cs)
                 | leading_prefixes [] = ([], [])
               (* An edit's failed prefix that the index lists ahead of any
                  deeper checkpoint, on a short heap, resumes before the
                  decline is judged: a decline would replay the theory. *)
               val short_listed =
                 if resumes andalso short_heap_entry (#modules ctx) text then SOME (listed candidates) else NONE
               val (prefixes, others) =
                 case short_listed of
                     SOME (listed_candidates, true) => leading_prefixes listed_candidates
                   | SOME (listed_candidates, false) => ([], listed_candidates)
                   | NONE => ([], [])
             in
               if null prefixes then
                 if declined () then (lookup := "declined"; no_files)
                 else rest (if Option.isSome short_listed then others
                            else if resumes then #1 (listed candidates) else [])
               else
                 case first_window heap prefixes of
                     SOME restored => restored
                   | NONE =>
                       if modules_given_up () then given_up ()
                       else if declined () then (lookup := "declined"; no_files)
                       else rest others
             end)
      handle RefreshHeap fresh =>
        (wipe ();
         case fresh of
             NONE => (lookup := "stale"; no_files)
           | SOME text => restore_heap text)
    (* A sibling on this host can open the same validated heap before the
       publisher has put its manifest. Its modules must already be here. *)
    fun try_staged_heap () =
      let
        val dir = staged_heap_dir store heap_key
        fun restore heap =
          let
            val _ = lease_store_family store heap
            val file = store_path store heap heap
          in
            if not (file_exists file andalso heap_parent_ok base_state file andalso
                    local_heap_modules_present module_store file) then NONE
            else
              let
                val _ = modules_ok := SOME true
                val restored = case try_local_record heap of
                                   SOME restored => restored
                                 | NONE => try_heap heap
              in
                if Option.isSome (#heap restored) then
                  (lookup := "staged"; add_restore_step "rststagedn" 1; SOME restored)
                else (modules_ok := NONE; NONE)
              end
          end
        fun try_marker marker =
          (case String.tokens Char.isSpace (read_text marker) of
               [heap, created] =>
                 (case LargeInt.fromString created of
                      SOME sec =>
                        if Time.toSeconds (Time.now ()) - sec >= LargeInt.fromInt shared_heap_upload_seconds
                        then (remove_file marker; NONE)
                        else if sha256_text heap then restore heap else NONE
                    | NONE => NONE)
             | _ => NONE)
          handle e as ActionFailed _ => raise e
               | _ => (modules_ok := NONE; wipe (); NONE)
      in
        if not (path_exists dir) then NONE
        else (lease_store_family store heap_key;
              first_some try_marker (List.filter (not o has_suffix ".tmp") (children dir)))
      end
      handle e as ActionFailed _ => raise e
           | _ => (modules_ok := NONE; wipe (); NONE)
    (* No other checkpoint is published without its heap. *)
    val initial =
      case restore_step "rstprobe" (fn () => remote_read (fn () => read_heap_entry remote heap_key)) of
          NONE =>
            (case restore_step "rststage" try_staged_heap of
                 SOME restored => restored
               | NONE =>
                 let
                   val (heap, verdict) = restore_step "rstwait" (fn () =>
                     await_shared_heap remote_read remote heap_key (Time.+ (Time.now (), shared_heap_wait)))
                   val _ = lookup := verdict
                 in
                   case heap of NONE => no_files | SOME entry => restore_heap entry
                 end)
        | SOME entry => (lookup := "hit"; restore_heap entry)
    val {heap, files} = or_standalone initial
  in
    shared_heap_line "lookup" theory heap_key (!lookup);
    {heap = heap, files = files, stale = !stale, missing = !missing, poisoned = !poisoned,
     entry = if Option.isSome heap then !heap_entry else NONE,
     prefix = if Option.isSome heap then !restored_prefix else NONE}
  end
  handle e as ActionFailed _ => raise e
       | e => (warn ("shared checkpoint restore failed: " ^ General.exnMessage e);
               shared_heap_line "lookup" (#theory ctx) (#heap_key ctx)
                 (case e of HolbuildRemoteCache.Unavailable _ => "unavailable" | _ => "error");
               stop (); remove_tree (#checkpoint_root ctx); nothing_restored)

val restore_shared_checkpoints = restore_shared_checkpoints_with_preload (fn _ => false) (fn () => ()) NONE

(* When a failed action's checkpoints go out (exec-action
   --answer-before-upload).  PublishNow: all at once, as for any other
   action.  StageOnly ATTEMPT, before the result of a failure on a heap it
   restored: the newest failed prefix, with its chain and sidecars, only
   into this host's store and record (naming ATTEMPT), so that the next
   check here resumes from it before it is uploaded.  PublishStaged
   ATTEMPT, after the result: under the record's lock, what PublishNow
   publishes but the record, unless the record names a later attempt by
   then, whose upload replaces the same entries.  PublishNow on a heap it
   restored takes that lock too. *)
datatype publish_mode = PublishNow | PublishEarly
                      | StageOnly of string * string option | PublishStaged of string
                      | PublishStagedHeap of {file : string, sha : string, attempt : string, prefix : bool}

(* After the run, successful or not (FAILED): the heap if this run saved
   it, then, if the heap under them is the published one, the new
   checkpoints, and this host's record of the failed prefix it leaves.
   CAPTURED: how many of its cone's expected modules the heap this run's
   preload saved doesn't load, and how many the cone expects, when known. *)
fun publish_shared_checkpoints acquire_record remote (ctx as {store, checkpoint_root, heap_key, index_key, standalone_key, base_state,
                                              deps_key, deps_loaded, candidates, module_store, ...} : shared_context)
                               ({heap = restored_heap, files = restored, stale, missing, poisoned, prefix, entry} : shared_restore)
                               (captured : {missing : int, cone : int} option) failed mode =
  let
    (* What became of the deps heap (shared_heap_line). *)
    val heap_verdict = ref "none"
    fun verdict v = heap_verdict := v
    fun member x xs = List.exists (fn y => y = x) xs
    (* Probes read in parallel. *)
    fun remote_read f =
      (Mutex.lock publish_remote_reads_mutex;
       publish_remote_reads := !publish_remote_reads + 1;
       Mutex.unlock publish_remote_reads_mutex;
       f ())
    (* An entry naming a blob the cache lost is replaced, as if absent. *)
    fun present key = not (member key stale) andalso Option.isSome (HolbuildRemoteCache.get_action remote key)
    (* So is a heap entry the restore could not verify, unless another
       worker has replaced it since; and a short one (short_heap_entry) by
       a heap that loads all but fewer than module_writer_min_missing of a
       cone expecting at least as many. *)
    val complete =
      case captured of
          SOME {missing, cone} => missing < module_writer_min_missing () andalso cone >= module_writer_min_missing ()
        | NONE => false
    (* A heap entry naming a blob the cache lost counts as absent only
       while the store's copy still names one: another worker may have
       replaced it since. *)
    fun names_lost text =
      List.exists (fn (_, sha, _) => member sha missing) (shared_manifest_entries text) handle Error _ => true
    fun heap_present () =
      let
        val lost = member heap_key stale
        fun read () = remote_read (fn () => read_heap_entry remote heap_key)
        val found =
          if Option.isSome poisoned then HolbuildRemoteCache.required read else read ()
      in
        case found of
            NONE => false
          | found as SOME text =>
              not (lost andalso names_lost text) andalso found <> poisoned andalso
              not (complete andalso (short_heap_entry (#modules ctx) text handle Error _ => false))
      end
    (* Every checkpoint's manifest names its whole spine, so the same files
       come up for each candidate; none changes while this runs.  A restored
       state still linked to the store is the blob it was restored from: the
       run could only read it, and only replace it with a file of its own. *)
    fun linked path =
      let val st = Posix.FileSys.lstat path
      in Posix.FileSys.ST.isLink st orelse Posix.FileSys.ST.nlink st > 1 end
      handle OS.SysErr _ => false
    val hashes =
      ref (List.foldl (fn ((path, sha), dict) => if linked path then Redblackmap.insert (dict, path, sha) else dict)
                      (Redblackmap.mkDict String.compare) restored)
    fun hash path =
      case Redblackmap.peek (!hashes, path) of
          SOME sha => sha
        | NONE =>
            let val sha = HolbuildHash.file_sha256 path
            in hashes := Redblackmap.insert (!hashes, path, sha); sha end
    val uploaded = ref (Redblackset.empty String.compare)
    (* has_blob knows only the blobs of the entries this process read. *)
    (* With the blobs a probe found the cache lacks since. *)
    val absent_blobs = ref missing
    val absent_mutex = Mutex.mutex ()
    fun needs_upload sha =
      not (Redblackset.member (!uploaded, sha) orelse
           HolbuildRemoteCache.has_blob remote sha andalso not (member sha (!absent_blobs)))
    fun put path sha =
      case HolbuildRemoteCache.publish_hashed_blob remote {hash = sha, src = path} of
          HolbuildCacheBackend.Published => ()
        | HolbuildCacheBackend.AlreadyPresent => ()
        | _ => raise Error ("could not upload " ^ path)
    (* Puts each missing blob once. A failed transfer must not prevent
       unrelated candidates from publishing their complete spines.  A blob
       restored from this host's record is asked for first: the action that
       left the record usually uploaded it, but may have failed to. *)
    fun upload_all pairs =
      let
        val pending =
          #2 (List.foldl (fn ((path, sha), (seen, kept)) =>
                             if Redblackset.member (seen, sha) orelse not (needs_upload sha) then (seen, kept)
                             else (Redblackset.add (seen, sha), (path, sha, ref false) :: kept))
                         (Redblackset.empty String.compare, []) pairs)
        (* A blob the cache confirms is remembered as one it holds, as a
           put one is, for the entries that name it.  The HEAD asks the
           cache to check with its store: a cache in front of it may still
           answer for a blob the store lost. *)
        fun confirm (path, sha, succeeded) =
          if member sha (!record_blobs) andalso
             (HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.blob_confirmed remote sha)
              handle HolbuildRemoteCache.Unavailable _ => false)
          then
            (HolbuildRemoteCache.remember_blob remote {sha256 = sha, size = Position.toString (FS.fileSize path)};
             succeeded := true)
            handle OS.SysErr _ => ()
          else ()
        val _ = parallel_all remote_probe_width confirm pending
        fun upload (path, sha, succeeded) =
          if !succeeded then ()
          else
            (put path sha; succeeded := true)
            handle e => warn ("could not publish shared checkpoint blob " ^ path ^ ": " ^ General.exnMessage e)
      in
        transfer_all upload (rev pending);
        uploaded := Redblackset.addList
          (!uploaded, List.mapPartial (fn (_, sha, succeeded) => if !succeeded then SOME sha else NONE) pending)
      end
    (* The child wrote the heap's module table, so it may name any file the
       worker can read: a heap naming one that isn't a module of this
       toolchain's store isn't published. *)
    fun modules_ok heap_file =
      case List.find (not o store_module_file module_store) (saved_modules heap_file) of
          NONE => true
        | SOME path =>
            (warn ("not publishing the shared deps-loaded heap: it loads " ^ path ^
                   ", outside the theory module store");
             false)
    (* A heap this run saved is published only where no other worker's is:
       checkpoints on a heap that lost are chained to bytes no other worker
       has, so they stay local.  HEAP_FILE is the parent's own copy of it,
       whose bytes are the ones checked and put. *)
    fun publish_heap_file heap_file sha =
      if not (heap_parent_ok base_state heap_file) orelse not (modules_ok heap_file) then (verdict "refused"; NONE)
      else
        let
          val claim_key = shared_heap_claim_key heap_key
          val owner = HolbuildTempPath.new_token ()
          fun now () = Time.toSeconds (Time.now ())
          fun read_claim () = remote_read (fn () => read_shared_heap_claim remote claim_key)
          fun write_claim text = HolbuildRemoteCache.publish_action remote {key = claim_key, text = text}
          fun claim_new () =
            let val text = shared_heap_claim_text owner (now ())
            in
              case write_claim text of
                  HolbuildCacheBackend.Published => SOME text
                | _ => NONE
            end
          fun claim () =
            case read_claim () of
                SOME text => if shared_heap_claim_active owner (now ()) text then NONE else claim_new ()
              | NONE => claim_new ()
          fun owns_claim text = HolbuildRemoteCache.required read_claim = SOME text
          (* Release also after failure so another worker can repair the heap. *)
          fun release text =
            (if owns_claim text then ignore (write_claim (shared_heap_claim_text owner 0)) else ())
            handle HolbuildRemoteCache.Unavailable _ => ()
          (* The theory modules the heap loads, as linked when the preload
             saved it. *)
          fun with_snapshot f =
            case !captured_heap_modules of
                SOME {modules, ...} => f modules
              | NONE => (verdict "refused";
                         warn "not publishing the shared deps-loaded heap: its theory modules weren't linked"; NONE)
          (* With the theory modules the heap loads, for the hosts that lack
             them (fetch_heap_modules). *)
          fun upload_modules claim_text modules =
            let
              val manifest =
                shared_manifest "holbuild-shared-heap-v1" NONE
                  (("heap", sha, "") :: map (fn (path, module) => ("module", module, Path.file path)) modules) ^
                (case captured of SOME {missing, ...} => "missing=" ^ Int.toString missing ^ "\n" | NONE => "")
              (* The host that wrote a module usually published it
                 (converge_modules), so only those the cache lacks are put.
                 Each is probed, even one named by an entry this run read:
                 the cache may have lost it since.  The probe asks a host
                 cache to check its shared store, so that a copy only this
                 host still has isn't taken as present.  A module the store
                 confirmed it lost refuses the publish on a worker
                 (fail_closed), whose heap other workers couldn't load; this
                 host doesn't put the module again.  A cache that
                 doesn't answer, or can't say, leaves the module to be put.
                 Not a required read: a dead node beside a 404 must give a
                 miss, not a failure that trips the breaker before the puts. *)
              val lost_modules = ref []
              fun absent module =
                (Mutex.lock absent_mutex; absent_blobs := module :: !absent_blobs; Mutex.unlock absent_mutex)
              fun probe (path, module) =
                if Redblackset.member (!uploaded, module) then ()
                else
                  case HolbuildRemoteCache.blob_probe remote module of
                      HolbuildRemoteCache.BlobPresent =>
                        HolbuildRemoteCache.remember_blob remote
                          {sha256 = module, size = Position.toString (FS.fileSize path)}
                    | HolbuildRemoteCache.BlobMissing =>
                        (Mutex.lock absent_mutex; lost_modules := path :: !lost_modules;
                         Mutex.unlock absent_mutex; absent module)
                    | HolbuildRemoteCache.BlobUnknown => absent module
              val _ = parallel_all remote_probe_width probe modules
            in
              case (!HolbuildRemoteCache.fail_closed, !lost_modules) of
                  (true, path :: _) =>
                    (verdict "refused";
                     warn ("not publishing the shared deps-loaded heap: the remote cache's store lost its theory module " ^
                           Path.file path);
                     NONE)
                | _ =>
              let val _ = upload_all ((heap_file, sha) :: modules)
              in
              if not (owns_claim claim_text) then (verdict "claim-lost"; NONE)
              else
                let
                  val _ =
                    case List.find (fn (_, blob) => needs_upload blob) ((heap_file, sha) :: modules) of
                        SOME (path, _) => raise Error ("could not upload " ^ path)
                      | NONE => ()
                  val _ = HolbuildRemoteCache.replace_action_everywhere remote {key = heap_key, text = manifest}
                in
                  if HolbuildRemoteCache.required (fn () => remote_read (fn () => read_heap_entry remote heap_key))
                     = SOME manifest then
                    (verdict "published"; store_add store sha {sha = sha, src = heap_file, save = true}; SOME sha)
                  else (verdict "failed"; NONE)
                end
              end
            end
          fun upload claim_text =
            if heap_present () then (verdict "present"; NONE)
            else with_snapshot (fn snapshot =>
              case List.find (not o module_file_has_id) snapshot of
                  SOME (_, copy) =>
                    (verdict "refused";
                     warn ("not publishing the shared deps-loaded heap: its theory module " ^ Path.file copy ^
                           " was replaced by one of another id");
                     NONE)
                | NONE => upload_modules claim_text (map (fn (_, copy) => (copy, HolbuildHash.file_sha256 copy)) snapshot))
        in
          case claim () of
              SOME text => ((upload text before release text) handle e => (release text; raise e))
            | NONE =>
                (verdict "skipped-claimed";
                 HolbuildStatus.message_stdout "another worker is publishing the shared deps-loaded heap\n";
                 NONE)
        end
    fun publish_heap sha =
      if heap_present () then (verdict "present"; NONE)
      else
        let val copy = store_temp (store_path store sha sha)
        in
          (copy_binary deps_loaded copy;
           (if HolbuildHash.file_sha256 copy = sha then publish_heap_file copy sha
            else (verdict "refused"; warn "not publishing the shared deps-loaded heap: it changed while being published"; NONE))
           before remove_file copy)
          handle e => (remove_file copy; raise e)
        end
    fun on_heap heap text =
      List.exists (fn (role, sha, _) => role = "heap" andalso sha = heap) (shared_manifest_entries text)
      handle _ => false
    (* A follower of an upload in progress can restore the local heap, but
       only the heap named by the remote manifest gets remote checkpoints. *)
    fun current heap =
      case remote_read (fn () =>
             HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.fetch_action remote heap_key)) of
          SOME action => on_heap heap (#manifest action)
        | NONE => false
    fun publish_deps_heap () =
      if not (deps_checkpoint_exists deps_loaded deps_key) then NONE
      else
        let val sha = hash deps_loaded
        in
          (* A restored heap Poly failed to load was replaced by this run's.
             A heap of this run's own is published only as its preload saved
             it, before the script ran (with_deps_heap_capture). *)
          if restored_heap = SOME sha then
            if Option.isSome entry orelse current sha then (verdict "restored"; restored_heap)
            else (verdict "awaiting-heap"; NONE)
          else if !captured_deps_heap = SOME sha then
            (case mode of
                 PublishStagedHeap staged => if sha = #sha staged then publish_heap_file (#file staged) sha else NONE
               | _ => publish_heap sha)
          else (verdict "refused"; warn "not publishing the shared deps-loaded heap: it isn't the one the preload saved"; NONE)
        end
        handle e => (verdict "failed"; raise e)
    fun was_restored path =
      List.exists (fn (p, sha) => p = path andalso (hash path = sha handle _ => false))
                  restored
    (* The checkpoints this build used go to the front of the index, so
       those every edit shares, early in the script, are the last to be
       dropped.  A heap published anew starts an index of its own: the
       checkpoints listed before are chained to the heap it replaced.  The
       index read is checked with the store, as in the restore's. *)
    fun update_index heap used =
      let
        val old =
          if SOME heap <> restored_heap then NONE
          else Option.mapPartial (shared_index_keys o #manifest)
                 (remote_read (fn () =>
                    HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.fetch_action remote index_key)))
        fun add (key, (seen, kept)) =
          if Redblackset.member (seen, key) then (seen, kept) else (Redblackset.add (seen, key), key :: kept)
        val merged = rev (#2 (List.foldl add (Redblackset.empty String.compare, []) (used @ getOpt (old, []))))
        val keys = if length merged > shared_index_limit then List.take (merged, shared_index_limit) else merged
      in
        if old = SOME keys then ()
        else ignore (HolbuildRemoteCache.replace_action_everywhere remote
                       {key = index_key, text = shared_index_text keys})
      end
      handle e => warn ("could not update the shared checkpoint index: " ^ General.exnMessage e)
    val spines = ref (Redblackmap.mkDict String.compare)
    (* The chain under PATH down to the deps heap, or with ON_BASE down to
       the base state, nearest first.  A run walks only one of the two (the
       base state's only without a deps heap), so the memo serves both.
       Shared tails make parent walking linear across valid candidates;
       each manifest still encodes its whole spine in the existing order. *)
    fun ancestors on_base path =
      let
        fun loop p n =
          case Redblackmap.peek (!spines, p) of
              SOME (depth, paths) => if n + depth <= 100000 then SOME (depth, paths) else NONE
            | NONE =>
                if n > 100000 then NONE
                else
                  let
                    val result =
                      case saved_parent p of
                          NONE => NONE
                        | SOME q =>
                            if q = deps_loaded then (if on_base then NONE else SOME (0, []))
                            else if on_base andalso (FS.fullPath q = base_state handle OS.SysErr _ => false) then
                              SOME (0, [])
                            else if Option.isSome (tree_relative checkpoint_root q) then
                              Option.map (fn (depth, paths) => (depth + 1, q :: paths)) (loop q (n + 1))
                            else NONE
                  in
                    case result of
                        NONE => NONE
                      | SOME spine => (spines := Redblackmap.insert (!spines, p, spine); result)
                  end
      in
        Option.map #2 (loop path 0)
      end
    (* A failed prefix's key doesn't say how far the prefix goes, so a run
       that resumed from the shared one and saved another in its place (it got
       further, or the restored one didn't validate) replaces the entry. *)
    fun replaces_restored path =
      List.exists (fn (p, sha) => p = path andalso (HolbuildHash.file_sha256 path <> sha handle _ => false))
                  restored
    fun warning (c : shared_candidate) e =
      warn ("could not publish shared checkpoint " ^ #path c ^ ": " ^ General.exnMessage e)
    (* A file restored unchanged from this host's record of a check that
       answered before its upload (record_attempt), which may never have
       reached the cache. *)
    fun from_staged_record path =
      Option.isSome (!record_attempt) andalso was_restored path andalso (member (hash path) (!record_blobs) handle _ => false)
    fun eligible (c : shared_candidate) =
      if checkpoint_exists (#path c) andalso (not (was_restored (#path c)) orelse from_staged_record (#path c)) andalso
         #accepts c ()
      then
        SOME (c, shared_checkpoint_key heap_key (#kind c) (#key c), ref false)
      else NONE
      handle e => (warning c e; NONE)
    (* Entries found to be replaced rather than added: a node may still
       hold the old one. *)
    val replaced = ref (Redblackset.empty String.compare)
    val replaced_mutex = Mutex.mutex ()
    fun replace key =
      (Mutex.lock replaced_mutex; replaced := Redblackset.add (!replaced, key); Mutex.unlock replaced_mutex; true)
    (* Whether the cache's entry of C's key is C, on HEAP, with every blob
       it names still there: an older prefix of the theorem has the same
       key, and a blob of the entry may have expired. *)
    fun prefix_in_cache heap (c : shared_candidate) =
      case remote_read (fn () =>
             HolbuildRemoteCache.revalidating (fn () =>
               HolbuildRemoteCache.fetch_action remote (shared_checkpoint_key heap_key (#kind c) (#key c)))) of
          SOME action =>
            let
              val entries = shared_manifest_entries (#manifest action) handle _ => []
              fun held (_, sha, _) =
                remote_read (fn () =>
                  HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.blob_confirmed remote sha))
            in
              on_heap heap (#manifest action) andalso
              List.exists (fn (role, sha, _) => role = "leaf" andalso sha = hash (#path c)) entries andalso
              List.all held entries
            end
        | NONE => false
    fun probe heap (c, key, absent) =
      (* Presence alone must not mark an un-restored entry's blobs as known:
         its /ac/ entry can outlive those blobs. *)
      absent := (member key stale andalso replace key orelse
                 (if from_staged_record (#path c) then not (prefix_in_cache heap c) andalso replace key
                  else
                    case remote_read (fn () => HolbuildRemoteCache.fetch_action remote key) of
                        NONE => true
                      | SOME action =>
                          (not (on_heap heap (#manifest action)) andalso current heap orelse
                           #kind c = "failed_prefix" andalso replaces_restored (#path c)) andalso replace key))
      handle e => warning c e
    fun prepare on_base (c : shared_candidate, key, absent) =
      if not (!absent) then NONE
      else
        case ancestors on_base (#path c) of
            NONE => (warn ("shared checkpoint chain is not on the heap: " ^ #path c); NONE)
          | SOME nearest_first =>
              let
                val rel = valOf o tree_relative checkpoint_root
                val spine = rev nearest_first
                val sidecars = List.filter (fn suffix => file_exists (#path c ^ suffix)) (#sidecars c)
                fun sidecars_of role p =
                  List.mapPartial
                    (fn suffix => if file_exists (p ^ suffix) then SOME (role, p ^ suffix, rel (p ^ suffix))
                                  else NONE)
                    shared_sidecar_suffixes
                val files =
                  map (fn p => ("spine", p, rel p)) spine @
                  List.concat (map (sidecars_of "spine-sidecar") spine) @
                  [("leaf", #path c, rel (#path c))] @
                  map (fn suffix => ("sidecar", #path c ^ suffix, suffix)) sidecars
                val entries = map (fn (role, path, arg) => (role, hash path, arg)) files
                val blobs = ListPair.map
                  (fn ((role, path, _), (_, sha, _)) =>
                    (path, sha, role = "spine" orelse role = "leaf")) (files, entries)
              in
                SOME (c, key, entries, blobs)
              end
      handle e => (warning c e; NONE)
    (* The files' hashes, a few files at a time: a replay saves hundreds
       of MB of checkpoints, and a failed build publishes them before its
       result. *)
    fun prehash paths =
      let
        val (_, unique) = List.foldl
          (fn (path, (seen, kept)) =>
            if Redblackset.member (seen, path) orelse Option.isSome (Redblackmap.peek (!hashes, path)) then (seen, kept)
            else (Redblackset.add (seen, path), (path, ref NONE) :: kept))
          (Redblackset.empty String.compare, []) paths
        (* A file that can't be hashed is left to `hash`, which reports it. *)
        val _ = transfer_all (fn (path, sha) => sha := SOME (HolbuildHash.file_sha256 path) handle _ => ()) unique
      in
        List.app (fn (path, ref (SOME sha)) => hashes := Redblackmap.insert (!hashes, path, sha) | _ => ()) unique
      end
    (* Only an entry the cache took counts as published. *)
    fun accepted HolbuildCacheBackend.Published = true
      | accepted HolbuildCacheBackend.AlreadyPresent = true
      | accepted _ = false
    (* The checkpoint a local resume picks, if the run failed and it is a
       failed prefix this run published or restored unchanged, is recorded;
       otherwise the record goes, lest it resume an earlier theorem's prefix
       past a later context. *)
    fun latest_checkpoint () = List.find (fn c => checkpoint_exists (#path c) andalso #accepts c ()) candidates
    fun write_record heap (c : shared_candidate) entries attempt why =
      let
        val path = local_record_path store heap (#record_key ctx)
        val tmp = store_temp path
      in
        published_record := 6;
        lease_store_family store heap;
        ensure_parent tmp;
        (write_text tmp (local_record_text {theory = #theory ctx, deps = deps_key, root = checkpoint_root,
                                            heap = heap, key = #key c, attempt = attempt,
                                            run = run_stamp (!run_started), proof_span = #proof_span c} entries);
         FS.rename {old = tmp, new = path};
         published_record := why;
         let
           val hint = #prefix_hint ctx
           val tmp = store_temp hint
         in
           (ensure_parent hint;
            write_text tmp (heap ^ " " ^ #record_key ctx ^ "\n");
            FS.rename {old = tmp, new = hint})
           handle _ => remove_file tmp
         end)
        handle e => (remove_file tmp; raise e)
      end
    fun record_prefix heap accepted_entries =
      let
        val path = local_record_path store heap (#record_key ctx)
        val latest = latest_checkpoint ()
        (* The record's entries, if any, and what became of it (published_record). *)
        val (entries, why) =
          case latest of
              SOME (c as {kind = "failed_prefix", ...}) =>
                if not failed then (NONE, 3)
                else
                  (case List.find (fn (p : shared_candidate, _, _, _) => #path p = #path c) accepted_entries of
                       SOME (_, _, entries, _) => (SOME (c, entries), 1)
                     | NONE =>
                         case prefix of
                             SOME {key, entries} =>
                               if key = #key c andalso was_restored (#path c) then (SOME (c, entries), 2)
                               else (NONE, 5)
                           | NONE => (NONE, 5))
            | _ => (NONE, if failed then 4 else 3)
        (* A run that started after this one, on another slot of the host,
           may have written the record (this one publishes after its result
           if it passed or was interrupted): its record stays. *)
        fun staged_later () = later_run (read_text path) handle _ => false
      in
        (* Without the write lock, the record stays as it is. *)
        ignore (under_lock (local_record_write_lock_path store heap (#record_key ctx)) (fn () =>
          if staged_later () then published_record := 8
          else
            case entries of
                NONE => (published_record := why; remove_file path)
              | SOME (c, entries) =>
                  (* Restored unchanged from a staged record and not
                     uploaded: the record still names the attempt, so a
                     later check publishes it again. *)
                  write_record heap c entries
                    (if why = 2 andalso from_staged_record (#path c) then !record_attempt else NONE) why))
      end
      handle e => warn ("could not record the failed prefix this host left: " ^ General.exnMessage e)
    (* The store gets each file once, on the main thread. *)
    fun store_once heap stored (path, sha, save) =
      if Redblackset.member (!stored, path) then ()
      else
        (stored := Redblackset.add (!stored, path);
         store_add store heap {sha = sha, src = path, save = save})
    fun add_to_store heap stored (item as (path, _, _)) =
      store_once heap stored item
      handle e => warn ("could not store shared checkpoint " ^ path ^ ": " ^ General.exnMessage e)
    (* StageOnly: the newest checkpoint, if it is a failed prefix, into the
       store and the record, restored unchanged or saved by this run.  A
       file the store can't take leaves no record, and the action uploads
       before its result.  A record an attempt that started after this one
       staged stays: it supersedes this one, which then answers after its
       publish step finds that record and uploads nothing. *)
    fun stage heap attempt =
      case latest_checkpoint () of
          SOME (c as {kind = "failed_prefix", ...}) =>
            (let
              val entries =
                if was_restored (#path c) then
                  case prefix of
                      SOME {key, entries} => if key = #key c then SOME entries else NONE
                    | NONE => NONE
                else
                  (prehash (#path c :: getOpt (ancestors false (#path c), []));
                   case prepare false (c, shared_checkpoint_key heap_key (#kind c) (#key c), ref true) of
                       SOME (_, _, entries, blobs) =>
                         (List.app (store_once heap (ref (Redblackset.empty String.compare))) blobs;
                          SOME entries)
                     | NONE => NONE)
            in
              case entries of
                  NONE => "unstaged"
                | SOME entries =>
                    (* Without the write lock, nothing is staged and the
                       action uploads first. *)
                    if (under_lock (local_record_write_lock_path store heap (#record_key ctx)) (fn () =>
                          if (later_run (read_text (local_record_path store heap (#record_key ctx)))
                              handle _ => false)
                          then (published_record := 8; false)
                          else (write_record heap c entries (SOME attempt) 7; true))) = SOME true
                    then "staged" else "unstaged"
            end
            handle e => (warn ("could not stage the failed prefix this host left: " ^ General.exnMessage e); "unstaged"))
        | _ => "no-prefix"
    (* STAGED: the record was written before the result, and stays. *)
    fun publish_candidates heap staged =
      let
        val eligible = List.mapPartial eligible candidates
        val (_, unique) = List.foldl
          (fn (item as (_, key, _), (seen, kept)) =>
            if Redblackset.member (seen, key) then (seen, kept)
            else (Redblackset.add (seen, key), item :: kept))
          (Redblackset.empty String.compare, []) eligible
        val probes = rev unique
        val _ = parallel_all remote_probe_width (probe heap) probes
        val _ = prehash (List.concat (map (fn (c : shared_candidate, _, absent) =>
                                              if not (!absent) then []
                                              else #path c :: getOpt (ancestors false (#path c), []))
                                          probes))
        val prepared = List.mapPartial (prepare false) probes
        val _ = upload_all (List.concat (map (fn (_, _, _, blobs) =>
                                  map (fn (path, sha, _) => (path, sha)) blobs) prepared))
        val complete = List.filter
          (fn (_, _, _, blobs) => List.all (fn (_, sha, _) => not (needs_upload sha)) blobs) prepared
        fun publish ((c : shared_candidate, key, entries, _), sent) =
          (* A failed prefix's entry is replaced as the prefix grows, and
             any entry probe found to replace on every node. *)
          sent := accepted
            ((if #kind c = "failed_prefix" orelse Redblackset.member (!replaced, key)
              then HolbuildRemoteCache.replace_action_everywhere
              else HolbuildRemoteCache.replace_action_unconditionally) remote
             {key = key, text = shared_manifest "holbuild-shared-checkpoint-v1" (SOME (#kind c))
                                  (("heap", heap, "") :: entries)})
          handle e => warning c e
        val sending = map (fn item => (item, ref false)) complete
        (* Another worker may have replaced the heap since the probes:
           checkpoints on the heap it replaced stay local. *)
        val publishing = null complete orelse (current heap handle HolbuildRemoteCache.Unavailable _ => false)
        val _ =
          if publishing then
            (transfer_all publish sending;
             published_checkpoints := !published_checkpoints + length (List.filter (! o #2) sending))
          else HolbuildStatus.message_stdout "the shared deps-loaded heap was replaced: not publishing its checkpoints\n"
        (* Store mutation stays on the main thread, once per physical file,
           rather than once for every manifest that names the file. *)
        val add = add_to_store heap (ref (Redblackset.empty String.compare))
        (* The staged prefix is published if the cache took it now, or
           holds it already. *)
        fun prefix_published () =
          case latest_checkpoint () of
              SOME (c as {kind = "failed_prefix", ...}) =>
                publishing andalso
                (List.exists (fn ((p : shared_candidate, _, _, _), sent) => #path p = #path c andalso !sent) sending
                 orelse (prefix_in_cache heap c handle _ => false))
            | _ => false
      in
        List.app (fn (_, _, _, blobs) => List.app add blobs) complete;
        if not publishing then ()
        else
          update_index heap
            (List.mapPartial (fn (c : shared_candidate) =>
                                 if was_restored (#path c) then SOME (shared_checkpoint_key heap_key (#kind c) (#key c))
                                 else NONE)
                             candidates @
             List.mapPartial (fn (_, key, absent) => if !absent then NONE else SOME key) probes @
             map (fn (_, key, _, _) => key) complete);
        if staged orelse mode = PublishEarly then pending_checkpoint_published := prefix_published () else ();
        if staged then ()
        else record_prefix heap (if publishing then map #1 (List.filter (! o #2) sending) else [])
      end
    (* With no deps heap, the theory's latest failed prefix, chained to the
       base state, unless it is the one restored. *)
    fun latest_failed_prefix () =
      List.find (fn c => #kind c = "failed_prefix" andalso checkpoint_exists (#path c) andalso #accepts c ())
                candidates
    fun publish_standalone () =
      case latest_failed_prefix () of
          NONE => ()
        | SOME c =>
            case (if was_restored (#path c) then NONE else prepare true (c, standalone_key, ref true)) of
                NONE => ()
              | SOME (_, _, entries, blobs) =>
                  let
                    val _ = upload_all (map (fn (path, sha, _) => (path, sha)) blobs)
                  in
                    if List.exists (fn (_, sha, _) => needs_upload sha) blobs then ()
                    else
                      let
                        (* The store family is the chain's lowest file. *)
                        val family = #2 (hd blobs)
                      in
                        if accepted (HolbuildRemoteCache.replace_action_everywhere remote
                                       {key = standalone_key,
                                        text = shared_manifest shared_standalone_header (SOME (#kind c)) entries ^
                                               "key=" ^ #key c ^ "\n"})
                        then published_checkpoints := !published_checkpoints + 1
                        else ();
                        List.app (fn (path, sha, save) => store_add store family {sha = sha, src = path, save = save})
                                 blobs
                      end
                  end
    (* F under HEAP's record lock, which orders the uploads on this host
       that replace the theory's failed-prefix entry. *)
    fun with_record_lock heap f =
      with_record_range acquire_record (local_record_lock_path store heap (#record_key ctx))
        1 Posix.IO.F_WRLCK true (fn () => (test_pause "HOLBUILD_TEST_PUBLISH_LOCK_PAUSE"; f ()))
    fun skip_unlocked () =
      (verdict "unlocked";
       warn "could not lock this host's failed-prefix record: not uploading this check's checkpoints")
    fun skip_superseded () =
      (verdict "superseded";
       HolbuildStatus.message_stdout
         "holbuild publish: a later check's failed prefix is recorded here: not uploading this one's\n")
    fun promote_record heap attempt =
      let
        val path = local_record_path store heap (#record_key ctx)
      in
        ignore (under_lock (local_record_write_lock_path store heap (#record_key ctx)) (fn () =>
          case promoted_record_text attempt (read_text path) of
              NONE => ()
            | SOME text =>
                let val tmp = store_temp path
                in
                  (write_text tmp text; FS.rename {old = tmp, new = path})
                  handle e => (remove_file tmp; raise e)
                end))
      end
      handle e => warn ("could not mark the uploaded failed prefix in this host's record: " ^ General.exnMessage e)
    (* Whether this host's record was written by a run that started after
       this one: its prefix stands in for this one's.  Every record this
       release writes says its run; one gone (a check refused it), or of a
       release before staging, stands in for none. *)
    fun recorded_later heap =
      later_run (read_text (local_record_path store heap (#record_key ctx))) handle _ => false
    fun publish staged =
      case publish_deps_heap () of
          NONE => if #heap_only ctx orelse deps_checkpoint_exists deps_loaded deps_key then () else publish_standalone ()
        | SOME heap => if #heap_only ctx then () else publish_candidates heap staged
    fun publish_staged_prefix heap attempt upload =
      case with_record_lock heap (fn () =>
             if recorded_later heap then skip_superseded ()
             else (upload (); if !pending_checkpoint_published then promote_record heap attempt else ())) of
          SOME () => ()
        | NONE => skip_unlocked ()
    fun publish_now () =
      case restored_heap of
          NONE => publish false
        | SOME heap =>
            (case with_record_lock heap (fn () => if recorded_later heap then skip_superseded () else publish false) of
                 SOME () => ()
               | NONE => skip_unlocked ())
  in
    (case mode of
         PublishNow => publish_now ()
       | PublishEarly => publish_now ()
       | StageOnly (attempt, fresh) =>
           let
             val heap =
               case fresh of
                   SOME heap => SOME heap
                 | NONE =>
                     if Option.isSome entry andalso deps_checkpoint_exists deps_loaded deps_key andalso
                        restored_heap = SOME (hash deps_loaded)
                     then restored_heap else NONE
           in
             verdict (if #heap_only ctx then "no-prefix"
                      else case heap of SOME h => stage h attempt | NONE => "unstaged")
           end
       | PublishStaged attempt =>
           (case restored_heap of
                NONE => publish false
              | SOME heap => publish_staged_prefix heap attempt (fn () => publish true))
       | PublishStagedHeap {sha, attempt, prefix, ...} =>
           let
             val _ = ignore (publish_deps_heap ())
             val verdict = !heap_verdict
             val ready = verdict = "published" orelse (verdict = "present" andalso current sha)
           in
             (if not ready then ()
              else if prefix then publish_staged_prefix sha attempt (fn () => publish_candidates sha true)
              else
                (pending_checkpoint_published := true;
                 if #heap_only ctx then ()
                 else ignore (with_record_lock sha (fn () =>
                        if recorded_later sha then () else publish_candidates sha false))));
             heap_verdict := verdict
           end)
    handle e => warn ("shared checkpoint publish failed: " ^ General.exnMessage e);
    !heap_verdict
  end
  handle e => (warn ("shared checkpoint publish failed: " ^ General.exnMessage e); "failed")

end
end
