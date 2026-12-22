structure HolbuildBuildExecWorkerModules =
struct
local
  structure Base = HolbuildBuildExecBase
  structure Stats = HolbuildCacheRequestStats
  structure Checkpoints = HolbuildBuildExecCheckpointStorage
  structure Cache = HolbuildBuildExecTheoryCache
  structure ProofSetup = HolbuildBuildExecProofSetup
  structure Actions = HolbuildBuildExecTheoryActions
  structure LocalBuild = HolbuildBuildExecLocalBuild
  structure Scheduling = HolbuildBuildExecScheduling
  structure Inputs = HolbuildBuildExecWorkerInputs
  structure Shared = HolbuildBuildExecSharedCheckpoints
  structure KV = HolbuildKVCodec

  (* HOL names modules <hex base ID>-<theory>-<.dat SHA-1>.pmo. *)
  fun module_file_parts file =
    let val (id, rest) = Substring.position "-" (Substring.full file)
    in
      if Substring.size id > 0 andalso Substring.size rest > 1 andalso
         Substring.isEmpty (Substring.dropl Char.isHexDigit id)
      then SOME (id, Substring.triml 1 rest)
      else NONE
    end

  fun theory_part file = Option.map (Substring.string o #2) (module_file_parts file)

  fun stored_parts files =
    Binaryset.addList (Binaryset.empty String.compare, List.mapPartial theory_part files)

  val module_min_missing_dat_bytes = 4 * 1024 * 1024 : Position.int

  fun enough_missing_modules root missing =
    let
      fun enough_bytes _ [] = false
        | enough_bytes remaining ((_, dat) :: rest) =
            let val bytes = Checkpoints.file_size (Base.in_root root dat)
            in bytes >= remaining orelse enough_bytes (remaining - bytes) rest end
    in
      case Shared.module_writer_min_missing_override () of
          SOME count => length missing >= count
        | NONE => length missing >= Shared.default_module_writer_min_missing orelse
                  enough_bytes module_min_missing_dat_bytes missing
    end
in
val module_file_theory_part = theory_part

fun module_file_base_id file =
  Option.map (Substring.string o #1) (module_file_parts file)

fun module_file_wanted expected file =
  case module_file_theory_part file of
      SOME part => List.exists (fn e => e = part) expected
    | NONE => false

(* Keep the count above what a normal writer can finish before its deadline. *)
fun module_writer_limit () =
  case Option.mapPartial Int.fromString (OS.Process.getEnv "HOLBUILD_TEST_MODULE_WRITER_LIMIT") of
      SOME n => n
    | NONE => 512

(* Leave time for publication before the worker kills exec-action 120 s after the result. *)
val module_writer_time = Time.fromSeconds 60
val module_writer_budget = Time.fromSeconds 100
val module_writer_min_time = Time.fromSeconds 5

val writer_root_prefix = "module-writer-"

val module_writer_report = "writer-report"

val module_writer_report_bytes = 1024 * 1024

(* Register refused modules from .dat so rewriting them cannot exhaust the writer's budget.
   Read our own headers because older HOL only reads the first 4 KiB and expects thyname on one line. *)
val module_writer_line =
  Base.if_theory_modules_has
    ["eligible", "unchanged_bindings", "base_id_of", "absolute", "core_bindings",
     "file_digest", "module_file", "exists", "mkdir", "module_roots", "save_module", "read_module",
     "usable", "hex"]
    ("val _ = let " ^
     "fun write_modules {theories, directory, base_state, output, limit} = " ^
     "let " ^
     "val lines = ref ([] : string list); " ^
     "fun note line = lines := line :: !lines; " ^
     "fun message x = String.translate (fn c => if Char.isCntrl c then \" \" else String.str c) " ^
     "(General.exnMessage x); " ^
     "fun report written = " ^
     "(let val out = TextIO.openOut (OS.Path.concat (TheoryModules.absolute output, " ^
     HolbuildToolchain.sml_string module_writer_report ^ ")) " ^
     "in List.app (fn l => TextIO.output (out, l ^ \"\\n\")) (rev (!lines)); TextIO.closeOut out end " ^
     "handle x as Interrupt => PolyML.Exception.reraise x | _ => (); written) " ^
     "in report " ^
     "(case (TheoryModules.eligible () andalso TheoryModules.unchanged_bindings (), " ^
     "TheoryModules.base_id_of base_state handle OS.SysErr _ => NONE) of " ^
     "(true, SOME base_id) => " ^
     "(let " ^
     "val _ = note (\"base \" ^ TheoryModules.hex base_id); " ^
     "val directory = TheoryModules.absolute directory; " ^
     "val output = TheoryModules.absolute output; " ^
     "val bindings = TheoryModules.core_bindings (); " ^
     "fun header sml = " ^
     "let val input = HOLFileSys.openIn sml; " ^
     "fun read lines = case TextIO.inputLine input of NONE => lines " ^
     "| SOME line => if String.isSubstring \"path = path\" line then line :: lines " ^
     "else read (line :: lines); " ^
     "val text = String.concat (rev (read [])) before HOLFileSys.closeIn input; " ^
     "fun literal key = " ^
     "let val (_, rest) = Substring.position key (Substring.full text); " ^
     "val rest = Substring.dropl Char.isSpace (Substring.triml (size key) rest) " ^
     "in case Substring.getc rest of " ^
     "SOME (#\"\\\"\", rest) => " ^
     "let val (value, close) = Substring.splitl (fn c => c <> #\"\\\"\") rest " ^
     "in if Substring.isEmpty close then NONE else SOME (Substring.string value) end " ^
     "| _ => NONE end " ^
     "in case (literal \"thyname =\", literal \"hash =\") of " ^
     "(SOME thy, SOME hash) => SOME (thy, hash) | _ => NONE end " ^
     "handle IO.Io _ => NONE | OS.SysErr _ => NONE; " ^
     "fun entry sml = " ^
     "let val base = OS.Path.base sml " ^
     "in case header (base ^ \".sml\") of " ^
     "NONE => (TextIO.output (TextIO.stdErr, \"theory modules: no theory header in \" ^ sml ^ \"\\n\"); " ^
     "note (\"error \" ^ OS.Path.file base ^ \" no theory header\"); NONE) " ^
     "| SOME (thy, hash) => " ^
     "if TheoryReader.is_canonical thy then NONE " ^
     "else let val dat_digest = TheoryModules.file_digest (base ^ \".dat\") " ^
     "in SOME {base = base, thy = thy, hash = hash, dat_digest = dat_digest, " ^
     "file = TheoryModules.module_file base_id (thy, dat_digest)} end end; " ^
     "fun path (e : {base : string, thy : string, hash : string, dat_digest : string, file : string}) = " ^
     "OS.Path.concat (directory, #file e); " ^
     "fun missing e = not (TheoryModules.exists (path e)); " ^
     "fun through_last_missing entries = " ^
     "#2 (List.foldr (fn (e, (seen, acc)) => let val seen = seen orelse missing e " ^
     "in (seen, if seen then e :: acc else acc) end) (false, []) entries); " ^
     "fun decode e = TheoryReader.decode_thydata {thyname = #thy e, path = #base e ^ \".dat\", hash = #hash e}; " ^
     "fun outcome e what = note (what ^ \" \" ^ #thy e); " ^
     "fun save (e, name, written) = " ^
     "case decode e of " ^
     "(data, true) => " ^
     "(case TheoryModules.module_roots name (#dat_digest e) data bindings of " ^
     "SOME roots => (TheoryModules.save_module (OS.Path.concat (output, #file e)) base_id roots; " ^
     "outcome e \"written\"; written + 1) " ^
     "| NONE => (outcome e \"noroots\"; written)) " ^
     "| _ => (outcome e \"noncanonical\"; written); " ^
     "fun theory (e, written) = " ^
     "let val name = OS.Path.file (#base e) " ^
     "in if missing e then save (e, name, written) " ^
     "else case TheoryModules.read_module (path e) name (#thy e, #dat_digest e) of " ^
     "SOME m => if TheoryModules.usable m " ^
     "then (TheoryReader.register_kernel (#hash e) (#data m); outcome e \"registered\"; written) " ^
     "else ((PolyML.SaveState.releaseModule (#id m) handle x as Interrupt => PolyML.Exception.reraise x | _ => ()); " ^
     "ignore (decode e); outcome e \"refused\"; written) " ^
     "| NONE => (ignore (decode e); outcome e \"unreadable\"; written) end " ^
     "handle x as Interrupt => PolyML.Exception.reraise x " ^
     "| x => (TextIO.output (TextIO.stdErr, \"theory modules: \" ^ #thy e ^ \": \" ^ " ^
     "General.exnMessage x ^ \"\\n\"); note (\"error \" ^ #thy e ^ \" \" ^ message x); written); " ^
     "fun loop ([], written) = written " ^
     "| loop (entries as e :: rest, written) = " ^
     "if written >= limit then (note (\"unvisited \" ^ Int.toString (length entries)); written) " ^
     "else loop (rest, theory (e, written)) " ^
     "in case through_last_missing (List.mapPartial entry theories) of " ^
     "[] => (note \"needed 0\"; 0) " ^
     "| needed => (note (\"needed \" ^ Int.toString (length needed)); TheoryModules.mkdir output; loop (needed, 0)) end " ^
     "handle x as Interrupt => PolyML.Exception.reraise x " ^
     "| x => (TextIO.output (TextIO.stdErr, \"theory modules: \" ^ General.exnMessage x ^ \"\\n\"); " ^
     "note (\"status failed \" ^ message x); 0)) " ^
     "| (false, _) => (note \"status ineligible\"; 0) " ^
     "| (true, NONE) => (note \"status no-base-id\"; 0)) end " ^
     "in Meta.moduleWriter := SOME write_modules end;")

(* The writer script: loads HOL's module helper and replaces its writer
   (module_writer_line), records whether the toolchain can write modules,
   the base state's theories when [base_theories], and then writes the
   modules missing from the store.  quietbind runs only the first
   declaration of its text, so the recording and the call share one. *)
fun module_writer_script {output, base_state, base_theories, call} =
  let
    fun out file = HolbuildToolchain.sml_string (OS.Path.concat (output, file))
    (* Writes nothing, but loads the helper, through Meta. *)
    val load_helper =
      Base.if_structure_has "Meta" ["writeTheoryModules"]
        ("val _ = Meta.writeTheoryModules {theories = [], directory = " ^ HolbuildToolchain.sml_string output ^
         ", base_state = " ^ HolbuildToolchain.sml_string base_state ^
         ", output = " ^ HolbuildToolchain.sml_string output ^ ", limit = 0};")
    val record_base =
      if base_theories then
        "val _ = let val out = TextIO.openOut " ^ out Shared.module_store_base_theories ^
        " in List.app (fn thy => TextIO.output (out, thy ^ \"\\n\")) " ^
        "(List.filter TheoryReader.is_canonical (Theory.ancestry \"-\")); " ^
        "TextIO.closeOut out end; "
      else ""
  in
    load_helper ^ "\n" ^ module_writer_line ^ "\n" ^
    "val _ = let " ^
    "fun sub (ns : PolyML.NameSpace.nameSpace) name = " ^
    "Option.map PolyML.NameSpace.Structures.contents (#lookupStruct ns name); " ^
    "fun has values NONE = false | has values (SOME (ns : PolyML.NameSpace.nameSpace)) = " ^
    "List.all (Option.isSome o #lookupVal ns) values; " ^
    "val supported = has [\"writeTheoryModules\"] (sub PolyML.globalNameSpace \"Meta\") andalso " ^
    "has [\"showHierarchyWithIds\", \"saveDependentModuleBasic\"] " ^
    "(Option.mapPartial (fn ns => sub ns \"SaveState\") (sub PolyML.globalNameSpace \"PolyML\")) " ^
    "in if supported then CompilerSpecific.quietbind " ^
    HolbuildToolchain.sml_string ("val _ = let " ^ record_base ^ call ^ " in () end;") ^
    " else TextIO.closeOut (TextIO.openOut " ^ out Shared.module_store_unsupported ^ ") end;\n"
  end

(* Modules in the remote cache.  The writer below publishes the modules it
   stores, and fetches those another host published before it writes any.
   A module is named by the toolchain's exact identity (which fixes the
   base state, whose id HOL puts in the module and in its file name), by
   the store (named by the HOL directory, whose module helper writes the
   modules) and by the theory's .dat.  The entry lists the one module
   file, under the name HOL gave it. *)
(* Publishing may go on this long past the writer's deadline: the worker
   kills exec-action 20 s after module_writer_budget. *)
val module_publish_grace = Time.fromSeconds 10

(* Whether a remote request started now ends by DEADLINE even if it
   stalls: a request fails once it has moved no data for
   stall_timeout_seconds. *)
fun module_request_fits deadline =
  Time.<= (Time.+ (Time.now (), Time.fromSeconds (Int.toLarge HolbuildRemoteCache.stall_timeout_seconds)), deadline)

fun module_transfer_fits bounded deadline =
  if bounded then Time.< (Time.now (), deadline) else module_request_fits deadline

fun with_module_deadline bounded deadline f =
  HolbuildHttp.with_deadline (if bounded then SOME deadline else NONE)
    (fn () => HolbuildRemoteCache.retrying_within deadline f)

val module_confirmation_settle = Time.fromSeconds 1

(* Reserve one settle and a confirmation wave, even if the last transfer stalls. *)
fun module_confirmation_reserve deadline =
  Time.- (deadline, Time.+ (module_confirmation_settle, Time.fromSeconds 2))

(* Puts the module file SRC in STORE as NAME, unless the store has a
   module of that name: a name keeps the module it first held, whose id
   the deps heaps saved with it require (a module HOL writes again gets
   another id).  Whether SRC was put there. *)
fun install_module store {src, name} =
  (Posix.FileSys.link {old = src, new = OS.Path.concat (store, name)}; true)
  handle e as OS.SysErr (_, SOME err) => if err = Posix.Error.exist then false else raise e

fun revalidate_module_action remote key =
  HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.get_action remote key)

fun settle_module_actions _ _ [] = ()
  | settle_module_actions width confirm entries =
      (OS.Process.sleep module_confirmation_settle;
       ProofSetup.parallel_all width confirm entries)

datatype published_module =
    DownloadedModule of {src : string, name : string}
  | MissingModuleBlob
  | UnusableModuleEntry

(* Only a confirmed cache miss permits repairing an existing entry. *)
fun download_published_module remote staging wanted fits text =
  case (Shared.shared_manifest_entries text handle Base.Error _ => []) of
      [("file", sha, name)] =>
        if not (Cache.plain_file_name name andalso module_file_theory_part name = SOME wanted) then
          (Base.warn ("ignoring the published theory module " ^ HolbuildHash.quote name ^ " for " ^ wanted);
           UnusableModuleEntry)
        else if not (fits ()) then UnusableModuleEntry
        else
          let
            val tmp = Actions.store_temp (OS.Path.concat (staging, name))
            fun fetch () =
              case HolbuildRemoteCache.fetch_unlisted_blob_within HolbuildRemoteCache.stall_timeout_seconds
                     remote {hash = sha, dst = tmp} of
                  HolbuildCacheBackend.Hit => DownloadedModule {src = tmp, name = name}
                | HolbuildCacheBackend.Miss => (Base.remove_file tmp; MissingModuleBlob)
                | _ => (Base.remove_file tmp; UnusableModuleEntry)
          in
            fetch () handle e => (Base.remove_file tmp; raise e)
          end
    | _ => (Base.warn ("ignoring a malformed published theory module entry for " ^ wanted); UnusableModuleEntry)

fun install_downloaded_module store (file as {src, ...}) =
  (install_module store file before Base.remove_file src) handle e => (Base.remove_file src; raise e)

(* Fetches into STORE, by way of STAGING, the published ones of the
   WANTED modules, each a (`<theory>-<.dat SHA-1>.pmo`, remote key) pair,
   starting only requests that end by DEADLINE.  A module is installed
   only from an entry that lists one plain file named for it.  A miss or
   a failed fetch leaves the module to the writer, which looks again.  The
   result: how many entries were looked up, how many modules were
   installed, and the modules with no entry. *)
fun fetch_published_modules remote {store, staging, wanted, deadline} =
  let
    val remote_required = !HolbuildRemoteCache.fail_closed
    val probe_width = Scheduling.remote_probe_width
    val width = Int.min (probe_width, Option.getOpt (!HolbuildRemoteCacheConfig.prefetch_concurrency, probe_width))
    val probe_by = module_confirmation_reserve deadline
    val probes = ref 0
    val installed = ref 0
    val unpublished = ref ([] : string list)
    val observed = ref []
    val mutex = Mutex.mutex ()
    fun count f = (Mutex.lock mutex; f (); Mutex.unlock mutex)
    fun fits limit = module_transfer_fits remote_required limit
    fun fetch name text =
      case download_published_module remote staging name (fn () => fits deadline) text of
          DownloadedModule file =>
            if install_downloaded_module store file then count (fn () => installed := !installed + 1) else ()
        | _ => ()
    fun probe (item as (name, key)) =
      let fun get () = HolbuildRemoteCache.probe_action remote key
      in
        count (fn () => probes := !probes + 1);
        case HolbuildRemoteCache.revalidating get of
            HolbuildRemoteCache.ActionMissing => count (fn () => unpublished := name :: !unpublished)
          | HolbuildRemoteCache.ActionFound _ => count (fn () => observed := item :: !observed)
          | _ => ()
      end
    fun confirm (name, key) =
      HolbuildRemoteCache.required (fn () =>
        case revalidate_module_action remote key of SOME text => fetch name text | NONE => ())
    fun try limit work item =
      if not (fits limit) then ()
      else with_module_deadline remote_required limit (fn () => work item)
           handle Thread.Interrupt => raise Thread.Interrupt
                | e => Base.warn ("theory module not fetched: " ^ General.exnMessage e)
  in
    HolbuildRemoveTree.remove_untrusted staging;
    Base.ensure_dir staging;
    ProofSetup.parallel_all width (try probe_by probe) wanted;
    settle_module_actions width (try deadline confirm) (!observed);
    HolbuildRemoveTree.remove_untrusted staging;
    {probes = !probes, installed = !installed, unpublished = !unpublished}
  end

datatype module_confirmation = WrittenModule | ObservedModule of {src : string, name : string}

(* Stores a module only once the remote cache's entry for it is read back:
   its one URL can be a host cache in front of a shared store, and two
   hosts that both found no entry can both write one (put_action_if is not
   atomic), so even a single-node write is confirmed, and the entry read
   back wins.  A worker stores only modules published there; a local
   build stores its own module when it can't publish or confirm it. *)
fun converge_modules remote {store, staging, modules, deadline} =
  let
    val remote_required = !HolbuildRemoteCache.fail_closed
    val publish_by = module_confirmation_reserve deadline
    fun fits limit = module_transfer_fits remote_required limit
    val mutex = Mutex.mutex ()
    val installed = ref []
    val won = ref []
    val published = ref 0
    fun count f = (Mutex.lock mutex; f (); Mutex.unlock mutex)
    fun published_one () = count (fn () => published := !published + 1)
    fun install_own file =
      if install_module store {src = OS.Path.concat (staging, file), name = file}
      then count (fn () => installed := file :: !installed) else ()
    fun fall_back file = (if remote_required then () else install_own file; NONE)
    fun manifest file sha = Shared.shared_manifest HolbuildActionAuxKeys.module_remote_header NONE [("file", sha, file)]
    fun lookup key = revalidate_module_action remote key
    fun upload file =
      let
        val path = OS.Path.concat (staging, file)
        val sha = HolbuildHash.file_sha256 path
      in
        case HolbuildRemoteCache.publish_hashed_blob remote {hash = sha, src = path} of
            HolbuildCacheBackend.Published => SOME sha
          | HolbuildCacheBackend.AlreadyPresent => SOME sha
          | _ => NONE
      end
    fun with_upload file publish =
      case (if fits publish_by then upload file else NONE) of
          SOME sha => publish sha
        | NONE => fall_back file
    fun download limit file text =
      case module_file_theory_part file of
          SOME wanted => HolbuildRemoteCache.required (fn () =>
            download_published_module remote staging wanted (fn () => fits limit) text)
        | NONE => UnusableModuleEntry
    fun install_winner file downloaded =
      if install_downloaded_module store downloaded then count (fn () => won := file :: !won) else ()
    fun take_existing (file, key) text repair =
      case download publish_by file text of
          DownloadedModule downloaded => SOME (file, key, text, ObservedModule downloaded)
        | MissingModuleBlob => repair ()
        | UnusableModuleEntry => NONE
    fun heal (module as (file, key)) broken =
      with_upload file (fn sha =>
        if not (fits publish_by) then fall_back file
        else
          (* Uploading the blob can outlast another host's repair. *)
          case HolbuildRemoteCache.required (fn () => lookup key) of
              NONE => fall_back file
            | SOME current =>
                if current <> broken then take_existing module current (fn () => fall_back file)
                else
                  let val text = manifest file sha
                  in
                    if fits publish_by andalso
                       HolbuildRemoteCache.replace_action_everywhere remote {key = key, text = text}
                       = HolbuildCacheBackend.Published
                    then SOME (file, key, text, WrittenModule) else fall_back file
                  end)
    fun use_existing module text = take_existing module text (fn () => heal module text)
    fun one (module as (file, key)) =
      if not (fits publish_by) then fall_back file
      else
        case lookup key of
            SOME text => use_existing module text
          | NONE =>
              with_upload file (fn sha =>
                let val text = manifest file sha
                in
                  if not (fits publish_by) then fall_back file
                  else
                    case HolbuildRemoteCache.revalidating (fn () =>
                           HolbuildRemoteCache.put_action_if (fn () => fits publish_by)
                             remote HolbuildCacheBackend.PutIfAbsent {key = key, text = text}) of
                        HolbuildCacheBackend.Published => SOME (file, key, text, WrittenModule)
                      | HolbuildCacheBackend.Conflict at =>
                          if at <> hd (HolbuildRemoteCache.action_urls remote key) then fall_back file
                          else if not (fits publish_by) then NONE
                          else Option.mapPartial (use_existing module) (lookup key)
                      | _ => fall_back file
                end)
    fun read_back (file, key, text, pending) =
      let
        fun install refresh =
          case pending of
              ObservedModule downloaded => install_winner file downloaded
            | WrittenModule =>
                (if refresh then
                   HolbuildRemoteCache.refresh_action_replicas remote key
                     (HolbuildRemoteCache.action_metadata remote key text)
                     (SOME (hd (HolbuildRemoteCache.action_urls remote key)))
                 else ();
                 published_one ();
                 install_own file)
        fun latest () =
          case (if fits deadline then HolbuildRemoteCache.required (fn () => lookup key) else NONE) of
              SOME found =>
                if found = text then install true
                else (case download deadline file found of
                          DownloadedModule downloaded => install_winner file downloaded
                        | _ => ())
            (* A local build keeps a module it couldn't confirm. *)
            | NONE => if remote_required then () else install false
      in
        case pending of
            ObservedModule {src, ...} => ((latest () before Base.remove_file src) handle e => (Base.remove_file src; raise e))
          | WrittenModule => latest ()
      end
    fun guarded limit f file =
      with_module_deadline remote_required limit f
      handle Thread.Interrupt => raise Thread.Interrupt
           | e => (Base.warn ("theory module not published: " ^ General.exnMessage e); ignore (fall_back file))
    val confirm = ref []
    val _ =
      Scheduling.transfer_all (fn module as (file, _) =>
        guarded publish_by (fn () =>
          case one module of
              SOME pending => count (fn () => confirm := pending :: !confirm)
            | NONE => ()) file) modules
  in
    settle_module_actions Scheduling.remote_probe_width (fn pending as (file, _, _, _) =>
      guarded deadline (fn () => read_back pending) file) (!confirm);
    {installed = !installed, won = !won, published = !published}
  end

(* The remote keys of the MISSING modules (expected_modules); the
   toolchain is hashed only when some are missing. *)
fun module_remote_keys _ _ [] = []
  | module_remote_keys root tc missing =
      let
        val toolchain = Base.exact_toolchain_key tc
        val shas = HolbuildHash.files_sha256 (map (Base.in_root root o #2) missing)
        val store = Base.module_store_id (#holdir tc)
      in
        ListPair.mapEq
          (fn ((wanted, _), sha) =>
              (wanted, HolbuildActionAuxKeys.module_remote_key {toolchain = toolchain, store = store,
                                                              wanted = wanted, dat_sha256 = sha}))
          (missing, shas)
      end

(* Restore missing or mismatched modules from the heap manifest. These are
   the blobs saved with the heap, even if the action's .dat files changed.
   A blob whose id isn't the one the heap requires isn't installed: the
   files it was found for are returned, with the digests of the blobs
   every cache node answered 404 for, and files a local pin blocked. *)
fun fetch_heap_modules remote tc wanted =
  let
    datatype problem = OtherId | Lost | Blocked
    val store = Base.module_store tc
    val staging = Actions.store_temp (OS.Path.concat (store, ".heap-modules"))
    val deadline = Time.+ (Time.now (), Shared.shared_heap_wait)
    val installing = Mutex.mutex ()
    val retry_until = ref NONE
    val pin = {path = HolbuildCache.module_store_lease_path store}
    fun replace tmp file =
      let
        fun attempt () = isSome (HolbuildCache.try_with_module_store_mutation store
          (fn () => OS.FileSys.rename {old = tmp, new = OS.Path.concat (store, file)}))
        fun retry until =
          let val now = Time.now ()
          in
            if Time.>= (now, until) orelse Time.>= (now, deadline) then false
            else if HolbuildFileLock.is_write_locked pin then
              (OS.Process.sleep (Time.fromMilliseconds 10); attempt () orelse retry until)
            else attempt ()
          end
        fun install () = attempt () orelse
          (case !retry_until of
               SOME until => retry until
             | NONE =>
                 let val until = Time.+ (Time.now (), Time.fromMilliseconds 100)
                 in retry_until := SOME until; retry until end)
      in
        Mutex.lock installing;
        (install () before Mutex.unlock installing)
        handle e => (Mutex.unlock installing; raise e)
      end
      handle HolbuildFileLock.Error _ => false
    fun fetch ((sha, file, id), problem) =
      if not (module_request_fits deadline) then ()
      else
        let
          val tmp = OS.Path.concat (staging, file)
          (* The heap entry already names the blob. A replica may have the
             entry before the replica holding the module has uploaded it. *)
          fun get () = HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.retrying_within deadline (fn () =>
            HolbuildRemoteCache.fetch_unlisted_blob_within
                 HolbuildRemoteCache.stall_timeout_seconds remote {hash = sha, dst = tmp}))
        in
          (case get () of
              HolbuildCacheBackend.Hit =>
                if not (Stats.timed Stats.Decode (fn () => Actions.module_file_has_id (id, tmp))) then problem := SOME OtherId
                else if Stats.timed Stats.Place (fn () => install_module store {src = tmp, name = file} orelse replace tmp file)
                then ()
                else problem := SOME Blocked
            | HolbuildCacheBackend.Miss => problem := SOME Lost
            | _ => ());
          Base.remove_file tmp
        end
        handle e => Base.warn ("theory module not fetched: " ^ General.exnMessage e)
    val fetches = map (fn w => (w, ref NONE)) wanted
    fun flagged kind = List.mapPartial (fn (w, problem) => if !problem = SOME kind then SOME w else NONE) fetches
  in
    if null wanted then {other_ids = [], lost = [], blocked = []}
    else
      (HolbuildRemoveTree.remove_untrusted staging;
       Base.ensure_dir staging;
       ProofSetup.parallel_all Scheduling.remote_probe_width fetch fetches;
       HolbuildRemoveTree.remove_untrusted staging;
       {other_ids = map #2 (flagged OtherId), lost = map #1 (flagged Lost), blocked = map #2 (flagged Blocked)})
  end
  handle e => (Base.warn ("theory modules not fetched: " ^ General.exnMessage e);
               {other_ids = [], lost = [], blocked = []})

(* Theory actions load modules read-only. The post-result writer reads restored .dat files without running project code. *)
(* The modules a child loading LOADS and the theories DEPS may use, as
   `<theory>-<.dat SHA-1>.pmo` names, each with its theory's base path,
   parents first; and the store's base theories, once a writer recorded
   them. *)
type module_expectations =
  {expected : (string * string) list, theories : (string * string) list, base_theories : string list option}

fun base_theories_path tc = OS.Path.concat (Base.module_store tc, Shared.module_store_base_theories)

fun read_base_theories tc =
  let val file = base_theories_path tc
  in if Checkpoints.file_exists file then SOME (String.tokens Char.isSpace (Base.read_text file)) else NONE end

fun module_names root theories =
  ListPair.mapEq (fn ((name, b), sha1) => (name ^ "-" ^ sha1 ^ ".pmo", b ^ ".dat"))
    (theories, HolbuildHash.files_sha1 Checkpoints.hol_file_sha1 (map (fn (_, b) => Base.in_root root (b ^ ".dat")) theories))

(* PROJECT pairs each project dependency's theory name with its base path. *)
fun theory_modules installed_parents root tc {project, loads} : module_expectations =
  let
    val by_name = List.foldl (fn ((name, stem), d) => Actions.insert_first_string_dict (d, name, stem))
                             (Binarymap.mkDict String.compare) project
    fun toolchain_base name =
      let val uo = OS.Path.concat (OS.Path.concat (#holdir tc, "sigobj"), name ^ "Theory.uo")
      in SOME (OS.Path.concat (OS.Path.dir (OS.FileSys.realPath uo), name ^ "Theory"))
      end
      handle OS.SysErr _ => NONE
    (* A late parent loading ahead waits for has no .dat yet. *)
    fun base name =
      case Binarymap.peek (by_name, name) of
          SOME stem => if Checkpoints.file_exists (Base.in_root root (stem ^ ".dat")) then SOME stem else NONE
        | NONE => toolchain_base name
    (* The base state's theories have no modules, so they count as seen. *)
    val base_theories = read_base_theories tc
    (* Parents first; a name with no files is no theory of this build. *)
    fun visit (name, (seen, order)) =
      if Binaryset.member (seen, name) then (seen, order)
      else
        case base name of
            NONE => (Binaryset.add (seen, name), order)
          | SOME b =>
              let
                val parents =
                  case installed_parents (Base.in_root root b) of
                      SOME names => names
                    | NONE => map #1 (Binarymap.listItems (Actions.read_dat_parent_hashes (Base.in_root root (b ^ ".dat"))))
                val (seen', order') = List.foldl visit (Binaryset.add (seen, name), order) parents
              in
                (seen', (name, b) :: order')
              end
    val roots =
      List.mapPartial
        (fn Base.LoadTheory name =>
              if Base.has_suffix "Theory" name then SOME (Base.drop_suffix "Theory" name) else NONE
          | _ => NONE)
        loads @ map #1 project
    val seen0 = Binaryset.addList (Binaryset.empty String.compare, getOpt (base_theories, []))
    val theories = rev (#2 (List.foldl visit (seen0, []) roots))
  in
    {expected = module_names root theories, theories = theories, base_theories = base_theories}
  end

fun expected_modules installed_parents root tc {deps, loads} =
  theory_modules installed_parents root tc
    {loads = loads,
     project = map (fn {target, stem, ...} =>
                 (Actions.theory_name_from_logical (#2 (Inputs.target_name target)), stem)) deps}

(* The EXPECTED names (expected_modules) of which no file of LISTING, a
   store's file names, is a module under any id. *)
fun unstored_modules listing expected =
  let val stored = stored_parts listing
  in
    List.filter (fn name => not (Binaryset.member (stored, name))) expected
  end

fun heap_modules_missing names text =
  length (unstored_modules (Shared.shared_manifest_files "module" #2 (Shared.shared_manifest_entries text)) names)

val store_missing_modules = ref (NONE : int option)

fun store_lists_base_theories tc = Checkpoints.file_exists (base_theories_path tc)

fun refresh_base_theories tc (cone as {theories, expected, base_theories} : module_expectations) =
  if isSome base_theories then cone
  else
    case read_base_theories tc of
        NONE => cone
      | base_theories as SOME names =>
          let
            val base = Binaryset.addList (Binaryset.empty String.compare, names)
            val (theories, expected) = ListPair.unzip
              (List.filter (fn ((name, _), _) => not (Binaryset.member (base, name))) (ListPair.zip (theories, expected)))
          in {theories = theories, expected = expected, base_theories = base_theories} end

fun cached_module_cone saved installed_parents root tc wanted () =
  let
    val cone = case !saved of
                   NONE => expected_modules installed_parents root tc wanted
                 | SOME cone => refresh_base_theories tc cone
  in saved := SOME cone; cone end

fun cone_module_names tc cone =
  (if store_lists_base_theories tc then SOME (map #1 (#expected (cone () : module_expectations))) else NONE)
  handle Actions.DatParentHeaderError msg =>
    (Base.warn ("theory modules not counted: " ^ msg); NONE)

fun inferred_heap_missing tc key dependency_identity cone_names text =
  if not (store_lists_base_theories tc) then NONE
  else
    let
      fun compute () = Option.map (fn names => heap_modules_missing names text) (cone_names ())
    in
      case dependency_identity () of
          NONE => compute ()
        | SOME inputs =>
            let
              val directory = OS.Path.concat (Base.module_store tc, ".heap-module-counts-v1")
              val path = OS.Path.concat (directory, key)
              val stamp = HolbuildHash.string_sha256 (KV.render (HolbuildHash.string_sha256 text :: inputs))
              fun read () =
                (case KV.lines (HolbuildFileUtil.read_text path) of
                    [recorded, count] => if recorded = stamp then Int.fromString count else NONE
                  | _ => NONE)
                handle IO.Io _ => NONE | OS.SysErr _ => NONE
              fun save count =
                ((OS.FileSys.mkDir directory
                    handle e as OS.SysErr (_, SOME code) => if code = Posix.Error.exist then () else raise e);
                 HolbuildFileUtil.write_text_atomic path (KV.render [stamp, Int.toString count]))
                handle IO.Io _ => () | OS.SysErr _ => ()
            in
              case read () of
                  SOME count => SOME count
                | NONE => let val count = compute () in Option.app save count; count end
            end
    end

fun count_store_missing store names =
  store_missing_modules := SOME (length (unstored_modules (map OS.Path.file (HolbuildCache.children store)) names))

(* The deps heaps a host declined (declines_short_heap), a file
   `<heap key>-<heap SHA-256>` each, in a directory of its toolchain's
   module store. *)
val module_store_declined_heaps = ".declined-heaps"

(* Whether a restore declines the published deps heap HEAP, whose entry
   ENTRY is under KEY, to preload afresh: the entry is short
   (short_heap_entry), the toolchain writes modules, the cone expects at
   least module_writer_min_missing modules, of which this host's store now
   lacks fewer, and no action on the host has declined that heap before.
   The preload then saves a heap that loads them, which replaces the entry
   (publish_shared_checkpoints).  The decline is reserved at once, by
   creating its file exclusively, so that of the actions restoring the
   heap at the same time only one preloads; it stays unless the run
   preloads nothing (release_heap_decline).  Declining only once bounds
   what a heap that comes out short again (HOL refused a module) costs, as
   the host goes on restoring the published one. *)
val declining_heap = ref (NONE : string option)

fun reserve_heap_decline path =
  let
    val mode = Posix.FileSys.S.flags [Posix.FileSys.S.irusr, Posix.FileSys.S.iwusr,
                                      Posix.FileSys.S.irgrp, Posix.FileSys.S.iroth]
  in
    Base.ensure_dir (OS.Path.dir path);
    Posix.IO.close (Posix.FileSys.createf (path, Posix.FileSys.O_WRONLY, Posix.FileSys.O.excl, mode));
    true
  end
  handle e as OS.SysErr (_, SOME err) => if err = Posix.Error.exist then false else raise e

fun heap_decline_record tc {key, heap, entry = _} =
  OS.Path.concat (OS.Path.concat (Base.module_store tc, module_store_declined_heaps), key ^ "-" ^ heap)

fun may_decline_short_heap tc found =
  Shared.module_writer_supported tc andalso
  store_lists_base_theories tc andalso
  not (Checkpoints.path_exists (heap_decline_record tc found)) andalso
  List.exists (Option.isSome o module_file_theory_part o OS.Path.file) (HolbuildCache.children (Base.module_store tc))

fun declines_short_heap tc cone install infer (found as {entry, ...}) =
  let
    val explicit = Shared.heap_entry_missing entry
    fun missing () = case explicit of SOME _ => explicit | NONE => infer entry
    fun attempt default f =
      f () handle e => (Base.warn ("kept the shared deps-loaded heap: " ^ General.exnMessage e); default)
    fun candidate () =
      let val count = missing ()
      in
        if Shared.short_heap_entry true count andalso may_decline_short_heap tc found then SOME count else NONE
      end
    fun decline () =
      case cone_module_names tc cone of
          NONE => false
        | SOME names =>
            let
              val _ = count_store_missing (Base.module_store tc) names
              val record = heap_decline_record tc found
              val min = Shared.module_writer_min_missing ()
            in
              length names >= min andalso valOf (!store_missing_modules) < min andalso reserve_heap_decline record andalso
              (declining_heap := SOME record;
               Shared.add_restore_step "rstheapdeclinen" 1;
               HolbuildStatus.message_stdout "declined the shared deps-loaded heap: it lacks theory modules this host has\n";
               true)
            end
  in
    case attempt NONE candidate of
        NONE => false
      | SOME count =>
          let val installed = install ()
          in
            attempt false (fn () =>
              (Option.isSome explicit orelse Shared.short_heap_entry false (if installed then missing () else count))
              andalso decline ())
          end
  end

(* Gives the restore's decline, if any, back, for a run that preloaded
   nothing: a later action on the host may decline the heap. *)
fun release_heap_decline () =
  case !declining_heap before declining_heap := NONE of
      NONE => ()
    | SOME record => Base.remove_file record

(* What a module writer run did, for module_store_trace: none ran, and
   why (`covered`: no expected module missing; `threshold`: too few missing
   modules for their .dat size; `locked`: another process writes the
   store; `time`: too little left before the deadline; `failed`: an error
   before it started; fill_module_store also traces `unsupported`: no
   module writer for the HOL), or its run failed, or it left
   REPORT (module_writer_report, [] for none), KILLED whether it was
   killed at its deadline, and wrote OUTPUTS, the
   modules (file names) of which were DISCARDED (theory not missing when
   it ran), or INSTALLED, or replaced by the module another writer
   published first (WON), or found stored under its own name (EXISTING),
   or else under another name (OTHER), or still ABSENT. *)
datatype module_writer_run =
    WriterNotRun of string
  | WriterRefused
  | WriterRan of {report : string list, killed : bool, outputs : int, discarded : string list,
                  installed : int, existing : int, other : int, absent : string list, won : int}

(* Use the writer's last store listing and bound examples to keep the trace short and on one line. *)
fun module_store_trace {files, expected, run} =
  let
    fun short id = String.substring (id, 0, Int.min (12, size id))
    fun clean text =
      let
        val text = String.map (fn c => if Char.isGraph c andalso c <> #"," andalso c <> #";" then c else #"_") text
      in
        String.substring (text, 0, Int.min (80, size text))
      end
    fun hex text = text <> "" andalso CharVector.all Char.isHexDigit text
    fun count (id, []) = [(id, 1)]
      | count (id, (entry as (other, n)) :: rest) =
          if id = other then (id, n + 1) :: rest else entry :: count (id, rest)
    fun most_first (x : string * int, []) = [x]
      | most_first (x, y :: ys) = if #2 x > #2 y then x :: y :: ys else y :: most_first (x, ys)
    val modules = List.mapPartial module_file_parts files
    val ids = List.foldl most_first [] (List.foldl count [] (map (Substring.string o #1) modules))
    val ids_field =
      " modules_ids=" ^ Int.toString (length ids) ^
      (if null ids then ""
       else ":" ^ String.concatWith "," (map (fn (id, n) => short id ^ "x" ^ Int.toString n) (List.take (ids, Int.min (4, length ids)))))
    val report = case run of WriterRan {report, ...} => report | _ => []
    val report_fields = map (String.tokens (fn c => c = #" ")) report
    fun values key =
      List.mapPartial (fn k :: rest => if k = key then SOME rest else NONE | [] => NONE)
        report_fields
    val base = case values "base" of [id] :: _ => if hex id then SOME id else NONE | _ => NONE
    fun set xs = Binaryset.addList (Binaryset.empty String.compare, xs)
    val names = set files
    val stored = set (map (Substring.string o #2) modules)
    val neither = List.filter (fn part => not (Binaryset.member (stored, part))) expected
    val store_fields =
      " modules_expected=" ^ Int.toString (length expected) ^ " modules_neither=" ^ Int.toString (length neither) ^
      (case base of
           NONE => " modules_base=unavailable modules_exact=? modules_foreign=?"
         | SOME id =>
             let
               val exact = List.filter (fn part => Binaryset.member (names, id ^ "-" ^ part)) expected
             in
               " modules_base=" ^ short id ^ " modules_exact=" ^ Int.toString (length exact) ^
               " modules_foreign=" ^ Int.toString (length expected - length exact - length neither)
             end)
    fun file f =
      case module_file_parts f of
          SOME (id, part) => short (Substring.string id) ^ "-" ^ Substring.string part
        | NONE => f
    val outcomes = ["written", "registered", "refused", "unreadable", "noncanonical", "noroots", "error"]
    fun named key = List.mapPartial (fn rest => case rest of name :: _ => SOME name | [] => NONE) (values key)
    fun examples (key, names) =
      if null names then NONE
      else SOME (key ^ ":" ^ String.concatWith "," (map clean (List.take (names, Int.min (3, length names)))))
    fun with_message (name :: message) = name ^ "(" ^ String.concatWith " " message ^ ")"
      | with_message [] = ""
    val writer_fields =
      case run of
          WriterNotRun why => " modules_writer=none:" ^ why
        | WriterRefused => " modules_writer=refused"
        | WriterRan {killed, outputs, discarded, installed, existing, other, absent, won, ...} =>
            let
              (* The writer leaves its report once its theories are done:
                 one killed at its deadline leaves none. *)
              val status =
                case (killed, report, values "status") of
                    (true, _, _) => "killed"
                  | (_, [], _) => "noreport"
                  | (_, _, (s :: _) :: _) =>
                      if List.exists (fn known => known = s) ["ineligible", "no-base-id", "failed"] then s else "?"
                  | _ => "ran"
              fun number key =
                case values key of
                    [n] :: _ => if n <> "" andalso size n <= 9 andalso CharVector.all Char.isDigit n then n else "?"
                  | _ => "0"
              val counts =
                List.mapPartial (fn key => case length (values key) of 0 => NONE | n => SOME (key ^ ":" ^ Int.toString n))
                  outcomes
              val failed = List.mapPartial (fn "failed" :: message => SOME (String.concatWith " " message) | _ => NONE)
                             (values "status")
              val sample =
                List.mapPartial examples
                  (map (fn key => (key, named key)) ["refused", "unreadable", "noncanonical", "noroots"] @
                   [("error", map with_message (values "error")), ("failed", failed),
                    ("discarded", map file discarded), ("absent", map file absent)])
            in
              " modules_writer=" ^ String.concatWith "," (status :: ("needed:" ^ number "needed") ::
                                                         ("unvisited:" ^ number "unvisited") :: counts) ^
              " modules_outputs=files:" ^ Int.toString outputs ^ ",discarded:" ^ Int.toString (length discarded) ^
              ",installed:" ^ Int.toString installed ^ ",existing:" ^ Int.toString existing ^
              ",other:" ^ Int.toString other ^ ",absent:" ^ Int.toString (length absent) ^
              " modules_won=" ^ Int.toString won ^
              (if null sample then "" else " modules_examples=" ^ String.concatWith ";" sample)
            end
  in
    ids_field ^ store_fields ^ writer_fields
  end

fun missing_modules listing expected =
  let val names = stored_parts listing
  in List.filter (fn (part, _) => not (Binaryset.member (names, part))) expected end

fun worth_writing root base_theories missing =
  not (null missing) andalso
  (not (isSome base_theories) orelse enough_missing_modules root missing)

fun not_worth missing = WriterNotRun (if null missing then "covered" else "threshold")

(* Without a remote cache the writer keeps what it writes in the local store.
   Its caller runs it after a theory and shares the files between machines, so
   there one missing module is enough. *)
fun write_missing_modules remote root tc ({expected, theories, base_theories} : module_expectations) deadline =
  let
    val store = Base.module_store tc
    (* The store's files when the writer's gate last listed them, and
       what the writer did, for module_store_trace. *)
    val listing = ref []
    val run = ref (WriterNotRun "failed")
    val worth = if isSome remote then worth_writing root base_theories else not o null
    fun missing_now () =
      (listing := map OS.Path.file (HolbuildCache.children store); missing_modules (!listing) expected)
    (* HOL maps <dir>/xTheory.sml to <dir>/.hol/objs/xTheory.sml itself,
       so it is given the unmapped name of a toolchain theory. *)
    fun hol_name b =
      let val dir = OS.Path.dir b
      in
        if OS.Path.file dir = "objs" andalso OS.Path.file (OS.Path.dir dir) = ".hol"
        then OS.Path.concat (OS.Path.dir (OS.Path.dir dir), OS.Path.file b)
        else b
      end
    (* Inside the store, so that the modules are linked into it on its file
       system, however a worker's containers mount the stores.  The writer
       may write only here, and the store's lock keeps it to one writer. *)
    val output = OS.Path.concat (store, ".writer")
    val script = Base.in_root root ".holbuild/theory-module-writer.sml"
    val log = Base.in_root root ".holbuild/theory-module-writer.log"
    (* Tests prepend newline-separated paths to fixtures for the writer. *)
    val test_theories =
      case OS.Process.getEnv "HOLBUILD_TEST_WRITER_THEORY" of
          SOME paths => String.tokens (fn c => c = #"\n") paths
        | NONE => []
    val call =
      "val _ = Meta.writeTheoryModules {theories = [" ^
      String.concatWith ", " (map HolbuildToolchain.sml_string
                                (test_theories @ map (fn (_, b) => hol_name (Base.in_root root b) ^ ".sml") theories)) ^
      "], directory = " ^ HolbuildToolchain.sml_string store ^
      ", base_state = " ^ HolbuildToolchain.sml_string (HolbuildToolchain.base_state tc) ^
      ", output = " ^ HolbuildToolchain.sml_string output ^
      ", limit = " ^ Int.toString (module_writer_limit ()) ^ "};"
    val expected_names = map #1 expected
    val installed = ref []
    val killed = ref false
    fun move_marker file =
      if file = Shared.module_store_unsupported orelse
         (file = Shared.module_store_base_theories andalso not (isSome base_theories))
      then OS.FileSys.rename {old = OS.Path.concat (output, file), new = OS.Path.concat (store, file)}
      else ()
    (* Reserve time to publish and confirm the child's finished modules,
       when the child can still get its minimum running time. *)
    fun child_deadline () =
      let
        val now = Time.now ()
        fun earliest (a, b) = if Time.< (a, b) then a else b
        val limit = earliest (Time.+ (now, module_writer_time), deadline)
        val publish_by =
          Time.- (module_confirmation_reserve (Time.+ (deadline, module_publish_grace)),
                  Time.fromSeconds (Int.toLarge HolbuildRemoteCache.stall_timeout_seconds + 2))
      in
        (* With fail_closed, an open breaker raises rather than says the
           cache is off. *)
        if isSome remote andalso
           not (HolbuildRemoteCache.disabled () handle HolbuildRemoteCache.Unavailable _ => true) andalso
           Time.<= (Time.+ (now, module_writer_min_time), publish_by)
        then earliest (limit, publish_by)
        else limit
      end
    (* An action root keeps no file of the writer's. *)
    fun clean () =
      (Base.remove_file script; Base.remove_file log; HolbuildRemoveTree.remove_untrusted output)
    (* Whether the child ran, also one killed or that failed: only then
       are the modules it left in OUTPUT stored. *)
    fun write () =
      if Time.< (Time.- (deadline, Time.now ()), module_writer_min_time) then (run := WriterNotRun "time"; false)
      else
        let
          val _ = HolbuildRemoveTree.remove_untrusted output
          val _ = Base.ensure_dir output
          val _ =
            Base.write_text script
              (module_writer_script {output = output, base_state = HolbuildToolchain.base_state tc,
                                     base_theories = not (isSome base_theories),
                                     call = call})
          val ran =
            (killed := #timed_out (HolbuildToolchain.run_in_dir_to_file_by root
                                     (HolbuildToolchain.hol_subcommand_argv tc "run" @
                                      ["--noconfig", "--holstate", HolbuildToolchain.base_state tc, script])
                                     log child_deadline);
             true)
            handle e => (Base.warn ("theory modules not written: " ^ General.exnMessage e); false)
        in
          if ran then List.app (move_marker o OS.Path.file) (HolbuildCache.children output)
          else run := WriterRefused;
          ran
        end

    val missing = missing_now ()
    val probed = ref 0
    val fetched = ref 0
    val published = ref 0
    (* Fetch what another host published, write what is still missing,
       and store and publish what the writer wrote of that.  HOL writes
       again a module it refused; the store keeps the one it has. *)
    fun fill () =
      let
        val keys = (if isSome remote then module_remote_keys root tc missing else [])
          handle e => (Base.warn ("theory modules not fetched: " ^ General.exnMessage e); [])
        val probe_by = Time.- (deadline, module_writer_min_time)
        fun fetch remote =
          let
            val {probes, installed, ...} =
              fetch_published_modules remote
                {store = store, staging = output, wanted = keys, deadline = probe_by}
          in
            probed := probes;
            fetched := installed
          end
          handle e => Base.warn ("theory modules not fetched: " ^ General.exnMessage e)
        val _ = Option.app fetch remote
        val still = missing_now ()
        fun store_written () =
          let
            val report_file = OS.Path.concat (output, module_writer_report)
            (* The child may have left anything under the report's name:
               no more than module_writer_report_bytes of it is read. *)
            val report =
              (if Checkpoints.file_exists report_file then
                 let val input = TextIO.openIn report_file
                 in
                   String.tokens (fn c => c = #"\n")
                     (TextIO.inputN (input, module_writer_report_bytes) before TextIO.closeIn input)
                 end
               else [])
              handle IO.Io _ => [] | OS.SysErr _ => []
            fun parse file = Option.map (fn part => (file, part)) (theory_part file)
            val outputs = List.mapPartial (parse o OS.Path.file) (HolbuildCache.children output)
            val wanted = map #1 still
            val (written, discarded) = List.partition (fn (_, part) => Base.member_string part wanted) outputs
            fun split ((file, part), (local_only, keyed)) =
              case List.find (fn (name, _) => name = part) keys of
                  SOME (_, key) => (local_only, (file, key) :: keyed)
                | NONE => (file :: local_only, keyed)
            val (local_only, keyed) = List.foldr split ([], []) written
            (* A worker cannot share a module whose .dat could not be
               hashed. Only a standalone writer keeps these files. *)
            val unkeyed =
              if !HolbuildRemoteCache.fail_closed then []
              else List.filter (fn file => install_module store {src = OS.Path.concat (output, file), name = file})
                     local_only
            val result =
              case remote of
                  NONE => {installed = [], won = [], published = 0}
                | SOME remote =>
                    converge_modules remote
                      {store = store, staging = output, modules = keyed,
                       deadline = Time.+ (deadline, module_publish_grace)}
            val _ = installed := unkeyed @ #installed result
            val _ = fetched := !fetched + length (#won result)
            val _ = published := #published result
            val added = !installed @ #won result
            (* Convergence may leave a module uninstalled (no time, a
               failed fetch) whose name a restore stored meanwhile. *)
            val (existing, unstored) =
              List.partition (fn (file, _) => Checkpoints.file_exists (OS.Path.concat (store, file)))
                (List.filter (fn (file, _) => not (Base.member_string file added)) written)
            val (other, absent) =
              case unstored of
                  [] => ([], [])
                | _ =>
                    let val parts = stored_parts (map OS.Path.file (HolbuildCache.children store))
                    in List.partition (fn (_, part) => Binaryset.member (parts, part)) unstored end
          in
            run := WriterRan {report = report, killed = !killed, outputs = length outputs, discarded = map #1 discarded,
                              installed = length (!installed), existing = length existing,
                              other = length other, absent = map #1 absent, won = length (#won result)}
          end
      in
        if not (worth still) then run := not_worth still
        else if Time.>= (Time.now (), probe_by) then run := WriterNotRun "time"
        else if (case remote of
                     NONE => false
                   | SOME remote => (HolbuildRemoteCache.probe_write_access remote probe_by;
                                     HolbuildRemoteCache.read_only remote)) then
          run := WriterNotRun "read-only"
        else
          (* Tests hold the writer (HOLBUILD_TEST_WRITER_PAUSE) past its
             check for missing modules, for a restore to store one. *)
          ((if write () then (Actions.test_pause "HOLBUILD_TEST_WRITER_PAUSE"; store_written ()) else ()) before clean ())
          handle e => (clean (); raise e)
      end
  in
    if not (worth missing) then run := not_worth missing
    else
      HolbuildCache.with_module_store_writer store
        {busy = fn () => run := WriterNotRun "locked",
         held = fn lock => if HolbuildFileLock.at_path lock then fill () else run := WriterNotRun "locked"}
      handle Thread.Interrupt => raise Thread.Interrupt
           | e => Base.warn ("theory modules not written: " ^ General.exnMessage e);
    {installed = length (!installed), missing = length missing, probed = !probed, fetched = !fetched,
     published = !published, trace = module_store_trace {files = !listing, expected = expected_names, run = !run}}
  end

fun no_module_write why =
  {installed = 0, missing = 0, probed = 0, fetched = 0, published = 0,
   trace = " modules_writer=none:" ^ why}

fun module_write_result preparation_ms f =
  let
    val started = Time.now ()
    val {installed, missing, probed, fetched, published, trace} =
      f () handle Thread.Interrupt => raise Thread.Interrupt
                | e => (Base.warn ("theory modules not written: " ^ General.exnMessage e); no_module_write "failed")
  in
    {ms = preparation_ms + Time.toMilliseconds (Time.- (Time.now (), started)),
     installed = installed, missing = missing,
     probed = probed, fetched = fetched, published = published, trace = trace}
  end

fun fill_module_store remote root tc wanted deadline =
  module_write_result 0 (fn () =>
    if Shared.module_writer_supported tc then
      write_missing_modules (SOME remote) root tc (expected_modules (fn _ => NONE) root tc wanted) deadline
    else no_module_write "unsupported")

fun prepare_module_writer remote root tc cone =
  let
    val started = Time.now ()
    val expectations as {expected, theories, base_theories} : module_expectations = cone ()
    val files = map OS.Path.file (HolbuildCache.children (Base.module_store tc))
    val missing = missing_modules files expected
    val stage = worth_writing root base_theories missing
    val preparation_ms = Time.toMilliseconds (Time.- (Time.now (), started))
    fun sources (_, stem) =
      if OS.Path.isAbsolute stem then NONE
      else
        let val dat = stem ^ ".dat"
            val sml = stem ^ ".sml"
        in SOME [dat, Base.hfs_remapped_path dat, sml, Base.hfs_remapped_path sml] end
    fun write writer_root deadline =
      module_write_result preparation_ms (fn () =>
        if not (Shared.module_writer_supported tc) then no_module_write "unsupported"
        else if stage then write_missing_modules (SOME remote) writer_root tc (refresh_base_theories tc expectations) deadline
        else {installed = 0, missing = length missing, probed = 0, fetched = 0, published = 0,
              trace = module_store_trace {files = files, expected = map #1 expected, run = not_worth missing}})
  in
    {inputs = if stage then SOME (List.concat (List.mapPartial sources theories)) else NONE, write = write}
  end

(* Writing modules costs more than loading them saves on this run. The remote cache spreads that cost across later runs. *)
(* The modules a child loading WANTED may use that the store lacks, each
   with its key.  LIST then names every theory of the load, parents first,
   for write_listed_modules. *)
fun module_key_inventory list root tc wanted =
  if Shared.module_writer_supported tc then
    let
      val {expected, theories, ...} = theory_modules (fn _ => NONE) root tc wanted
      val missing = missing_modules (map OS.Path.file (HolbuildCache.children (Base.module_store tc))) expected
      fun line (name, stem) = name ^ " " ^ Base.in_root root stem ^ "\n"
      val _ = if null missing then () else Base.write_text list (String.concat (map line theories))
    in module_remote_keys root tc missing end
  else []

(* The store's files for modules of MISSING (module_key_inventory), each as
   its key and path. *)
fun stored_module_keys tc missing =
  let
    val keys = List.foldr (fn ((name, key), acc) => Binarymap.insert (acc, name, key))
                          (Binarymap.mkDict String.compare) missing
    fun stored path =
      Option.mapPartial
        (fn part => Option.map (fn key => (key, path)) (Binarymap.peek (keys, part)))
        (theory_part (OS.Path.file path))
  in
    List.mapPartial stored (HolbuildCache.children (Base.module_store tc))
  end

(* Writes the modules a load LIST names (module_key_inventory) that the
   store lacks; the store's files for them, each as its key and path. *)
fun write_listed_modules list root tc =
  if Shared.module_writer_supported tc then
    let
      fun theory line =
        let val (name, stem) = Substring.splitl (fn c => c <> #" ") (Substring.full line)
        in (Substring.string name, Substring.string (Substring.triml 1 stem)) end
      fun readable (_, stem) = isSome (HolbuildHash.all_files_sha256 [stem ^ ".dat"])
      (* A theory's .dat may go at any time: the others still count. *)
      fun wanted theories =
        let
          val cone = refresh_base_theories tc
            {theories = theories, expected = module_names root theories, base_theories = NONE}
          val stored = map OS.Path.file (HolbuildCache.children (Base.module_store tc))
        in (cone, module_remote_keys root tc (missing_modules stored (#expected cone))) end
        handle Thread.Interrupt => raise Thread.Interrupt
             | e =>
                 let val left = List.filter readable theories
                 in if length left < length theories then wanted left else raise e end
      val (cone, keys) = wanted (map theory (String.tokens (fn c => c = #"\n") (Base.read_text list)))
      val _ = write_missing_modules NONE root tc cone (Time.+ (Time.now (), module_writer_budget))
    in stored_module_keys tc keys end
  else []

fun fill_module_store_before_child {root, tc, wanted} =
  case HolbuildRemoteCacheConfig.url () of
      NONE => ()
    | SOME url =>
        let
          val remote = HolbuildRemoteCache.remote url
          fun fill () =
            if (HolbuildRemoteCache.disabled () handle HolbuildRemoteCache.Unavailable _ => true) then ()
            else
              let
                val {fetched, published, ...} =
                  fill_module_store remote root tc wanted (Time.+ (Time.now (), module_writer_budget))
              in
                if fetched + published > 0 then fill () else ()
              end
        in
          fill ()
        end

val _ = LocalBuild.fill_modules_before_child := fill_module_store_before_child

(* The modules of a store whose remote cache entries were looked up and
   found missing (prefetch_modules), one `<theory>-<.dat SHA-1>.pmo` name
   and the time it was looked up, in seconds, per line.  A line older than
   module_probed_missing_life, or with no time, counts for nothing: another
   host may have published the module since. *)
val module_store_probed_missing = ".probed-missing"
val module_probed_missing_life = Time.fromSeconds 600

fun probed_missing_lines now text =
  let
    val oldest = Time.toSeconds (Time.- (now, module_probed_missing_life))
    fun fresh line =
      case String.tokens Char.isSpace line of
          [_, seconds] => (case LargeInt.fromString seconds of SOME t => t >= oldest | NONE => false)
        | _ => false
  in
    List.filter fresh (String.tokens (fn c => c = #"\n") text)
  end

val module_prefetch_lock_wait = Time.fromSeconds 15
val module_prefetch_time = Time.fromSeconds (Int.toLarge HolbuildRemoteCache.stall_timeout_seconds + 15)

(* Wait briefly for a concurrent writer before fetching to avoid duplicate work.
   Installs are first-wins if the writer still holds the lock. *)
fun prefetch_modules remote root tc cone =
  if not (Shared.module_writer_supported tc) then ()
  else
    let
      val store = Base.module_store tc
      val {expected, base_theories, ...} : module_expectations = cone ()
      val probed_file = OS.Path.concat (store, module_store_probed_missing)
      fun probed () =
        if Checkpoints.file_exists probed_file then probed_missing_lines (Time.now ()) (Base.read_text probed_file) else []
      fun unprobed expected =
        let
          val known =
            Binaryset.addList
              (stored_parts (map OS.Path.file (HolbuildCache.children store)),
               map (hd o String.tokens Char.isSpace) (probed ()))
          val missing = List.filter (fn (e, _) => not (Binaryset.member (known, e))) expected
        in
          if enough_missing_modules root missing then missing else []
        end
      val give_up = Time.+ (Time.now (), module_prefetch_lock_wait)
      fun fetch () =
        case unprobed
               (if not (isSome base_theories) andalso store_lists_base_theories tc
                then #expected (cone ())
                else expected) of
            [] => ()
          | missing =>
              let
                val {unpublished, ...} =
                  fetch_published_modules remote
                    {store = store, staging = Actions.store_temp (OS.Path.concat (store, ".prefetch")),
                     wanted = module_remote_keys root tc missing,
                     deadline = Time.+ (Time.now (), module_prefetch_time)}
                val now = LargeInt.toString (Time.toSeconds (Time.now ()))
                val tmp = Actions.store_temp probed_file
              in
                (* Rewritten whenever there is a record: it drops the
                   expired lines. *)
                if null unpublished andalso not (Checkpoints.file_exists probed_file) then ()
                else
                  (Base.write_text tmp (String.concat (map (fn line => line ^ "\n") (probed ()) @
                                                  map (fn name => name ^ " " ^ now ^ "\n") unpublished));
                   OS.FileSys.rename {old = tmp, new = probed_file})
                  handle e => (Base.remove_file tmp; raise e)
              end
      fun fetch_with_lock () =
        HolbuildCache.with_module_store_writer store
          {busy = fn () =>
             if Time.>= (Time.now (), give_up) then fetch ()
             else (OS.Process.sleep (Time.fromMilliseconds 200); fetch_with_lock ()),
           held = fn lock => if HolbuildFileLock.at_path lock then fetch () else ()}
    in
      if null (unprobed expected) then ()
      else fetch_with_lock ()
    end
    handle e => Base.warn ("theory modules not prefetched: " ^ General.exnMessage e)

(* Tool caches (build --tool-cache NAME).  A theory child may keep files in
   HOLBUILD_TOOL_CACHE_DIR that a later action with the same dependency
   outputs and toolchain can reuse on any worker. The key uses the
   dependency outputs digest, with the spec key as a fallback. The worker
   restores the files before the theory script runs and publishes them after it, whether or
   not the build succeeded. The directory is flat and holds at most
   tool_cache_max_files files of tool_cache_max_bytes in all; a tool writes
   each file whole (to a temporary name, then renamed), as a failed build's
   files are published too; a link or special file there fails the
   publish.  Neither step fails the action: the child starts empty, or the cache keeps its entry. *)
val tool_cache_max_files = 16
val tool_cache_max_bytes = 256 * 1024 * 1024

(* The previous load-context key is reported only as a diagnostic. *)
fun tool_cache_deps_keys spec_key (cutoff : HolbuildBuildExecWorkerRun.early_cutoff option) =
  case cutoff of
      SOME {deps_output_key, deps_key, ...} => (deps_output_key, SOME deps_key)
    | NONE => (spec_key, NONE)

fun tool_cache_failure (Base.Error msg) = msg
  | tool_cache_failure e = General.exnMessage e

fun tool_cache_listing dir =
  let
    val stream = OS.FileSys.openDir dir
    fun loop acc =
      case OS.FileSys.readDir stream of
          NONE => acc
        | SOME name => loop (name :: acc)
  in
    Checkpoints.sort_strings (loop [] before OS.FileSys.closeDir stream)
    handle e => (OS.FileSys.closeDir stream; raise e)
  end

fun tool_cache_entry_files text =
  let
    fun file (role, sha, name) =
      if role <> "file" orelse not (Cache.plain_file_name name) then
        raise Base.Error ("malformed tool cache entry: " ^ role ^ " " ^ HolbuildHash.quote name)
      else (name, sha)
  in
    map file (Shared.shared_manifest_entries text)
  end

(* The files the remote cache holds under KEY, placed in DIR, as
   (name, sha256) pairs in name order; the names of the entry's files whose
   blobs the remote cache no longer holds (lost); and whether the entry is
   stale: it names such a blob, so the next publish replaces it even if
   the files are unchanged.  A cache in front of the remote's store (a
   host's bazel-remote over S3) can keep serving an entry the store has
   since replaced, as another host's publish does, so the entry is read
   from the store. *)
fun restore_tool_cache remote store key dir =
  let
    (* The host store keeps the files under family KEY, so a worker fetches
       each blob from the remote cache once. *)
    fun place (name, sha) =
      (Shared.place_shared_blob remote store key {sha = sha, dst = OS.Path.concat(dir, name), save = false};
       SOME (name, sha))
      handle Shared.MissingSharedBlob _ =>
        (Base.warn ("the tool cache lost file " ^ HolbuildHash.quote name ^ ": the remote cache has no blob " ^ sha);
         NONE)
  in
    case HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.get_action remote key) of
        NONE => {files = [], lost = [], stale = false}
      | SOME text =>
          let
            val files = tool_cache_entry_files text
            val placed = List.mapPartial place files
            val names = map #1 placed
            val lost = List.filter (fn name => not (Base.member_string name names)) (map #1 files)
          in
            Actions.touch_dir (OS.Path.concat(store, key));
            HolbuildStatus.message_stdout
              ("restored tool cache (" ^ Int.toString (length placed) ^ " files)\n");
            {files = placed, lost = lost, stale = not (null lost)}
          end
  end
  handle e => (Base.warn ("not restoring the tool cache: " ^ tool_cache_failure e);
               Base.remove_tree dir; Base.ensure_dir dir; {files = [], lost = [], stale = false})

(* Publishes DIR's files under KEY unless they are the RESTORED ones and
   the entry isn't stale.  Other actions of the same ancestry may have
   published since this one restored, so the entry is read again right
   before it is replaced, and its files are kept unless this action wrote a
   file of the same name or the name is gone from DIR (deleted, dropped
   below, or LOST).  The bounds refuse a publish only for the files this
   action wrote (new, or changed since the restore); the files it kept are
   admitted in name order while they fit, so an entry that grew past the
   bounds from two publishes at once shrinks again.  A publish uploads
   every file of DIR it keeps, restored ones too: a host may have restored
   a file from its store after the remote cache dropped its blob, and the
   upload renews the blob there with the entry that names it.  STOP () says
   to stop before the next upload. *)
fun publish_tool_cache stop remote store key dir {files = restored, lost, stale} =
  let
    fun file name =
      let val path = OS.Path.concat(dir, name)
      in
        if not (Cache.plain_file_name name) orelse not (Posix.FileSys.ST.isReg (Posix.FileSys.lstat path)) then
          raise Base.Error ("not a plain file: " ^ HolbuildHash.quote name)
        else (name, path, Position.toInt (OS.FileSys.fileSize path), HolbuildHash.file_sha256 path)
      end
    val files = map file (tool_cache_listing dir)
    val (kept, touched) =
      List.partition (fn (name, _, _, sha) => List.exists (fn r => r = (name, sha)) restored) files
    fun bytes entries = List.foldl (fn ((_, _, size, _), total) => total + size) 0 entries
    val _ =
      if length touched > tool_cache_max_files orelse bytes touched > tool_cache_max_bytes then
        raise Base.Error (Int.toString (length touched) ^ " files of " ^ Int.toString (bytes touched) ^
                     " bytes exceed the limit of " ^ Int.toString tool_cache_max_files ^ " files of " ^
                     Int.toString tool_cache_max_bytes ^ " bytes")
      else ()
    fun admit (entry as (_, _, size, _), (admitted, count, total)) =
      if count < tool_cache_max_files andalso total + size <= tool_cache_max_bytes then
        (entry :: admitted, count + 1, total + size)
      else (admitted, count, total)
    val (admitted, _, _) = List.foldl admit ([], length touched, bytes touched) kept
    val entries = touched @ admitted
    val names = map #1 entries
    val gone = List.filter (fn name => not (Base.member_string name names)) (map #1 restored @ lost)
    fun upload (name, path, _, sha) =
      (if stop () then raise Base.Error "interrupted" else ();
       case HolbuildRemoteCache.publish_hashed_blob remote {hash = sha, src = path} of
           HolbuildCacheBackend.Published => ()
         | HolbuildCacheBackend.AlreadyPresent => ()
         | _ => raise Base.Error ("could not upload " ^ name);
       Actions.store_add store key {sha = sha, src = path, save = false})
    (* The entry's files from other publishes, as the remote's store holds
       them now; none when it holds no entry or one that can't be read. *)
    fun others () =
      case HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.probe_action remote key) of
          HolbuildRemoteCache.ActionFound text =>
            (List.filter (fn (name, _) => not (Base.member_string name names orelse Base.member_string name gone))
               (tool_cache_entry_files text)
             handle Base.Error _ => [])
        | _ => []
    fun manifest files =
      Shared.shared_manifest HolbuildActionAuxKeys.tool_cache_header NONE
        (map (fn name => ("file", #2 (valOf (List.find (fn (n, _) => n = name) files)), name))
             (Checkpoints.sort_strings (map #1 files)))
  in
    if not stale andalso null touched andalso length admitted = length restored then ()
    else
      let
        val _ = List.app upload entries
        val others = others ()
        val merged =
          map (fn (name, _, _, sha) => (name, sha)) entries @
          List.take (others, Int.min (length others, tool_cache_max_files - length entries))
      in
        case HolbuildRemoteCache.replace_action_everywhere remote {key = key, text = manifest merged} of
            HolbuildCacheBackend.Published =>
              HolbuildStatus.message_stdout
                ("published tool cache (" ^ Int.toString (length merged) ^ " files)\n")
          | HolbuildCacheBackend.AlreadyPresent => ()
          | _ => raise Base.Error "could not publish the entry"
      end
  end
  handle e => Base.warn ("not publishing the tool cache: " ^ tool_cache_failure e)

(* Loading ahead (exec-action --ahead-parent).  A late parent is a
   dependency whose action was still running when this one was claimed.
   The child starts loading at once: each late parent's load manifests are
   stand-ins whose wait step blocks until exec-action, polling the cache,
   has put the parent's real files in place (sml/ahead_load_runtime.sml says
   how the child checks them).  Everything exec-action decides is computed
   from files the child can't write: the late parents are restored in a
   staging directory outside the action root, and the dependencies
   present at the start are hashed before the child starts. *)

(* How long exec-action waits for its late parents; --ahead-wait-seconds.
   Counted from the run's start, so it covers the child's own load too,
   which takes most of an hour for some theories. *)
val ahead_wait_limit = ref (Time.fromSeconds 14400)
val ahead_poll_interval = Time.fromSeconds 2

(* Pipelining on remote workers (exec-action --pipeline, for a spec whose
   theory may pipeline): the theory builds as a pipelined build does
   locally, in one HOL process that defers its proofs.  Its outline goes to
   the remote cache as soon as the child publishes it, as an entry of its
   own under outline_action_key, never under the action's key.  Only a
   child loading ahead of the theory reads it, and only a child that
   pipelines itself.  Such a child keeps waiting for the theory's own
   entry, and installs or publishes nothing until that entry is in and its
   export passes the gate (export_mismatch) against the outline the child
   loaded; else the child is ahead-abandoned and builds again plain.  A
   pipelined build whose dependencies are all built that fails in a way a
   plain build might not builds again plain in the same action. *)
fun outline_action_key input_key = HolbuildHash.string_sha256 (KV.render ["holbuild-outline-v1", input_key])

(* Copies into SNAPSHOT the outline that the theory child in STAGE
   published, and its load metadata, while the child may still write the
   stage: only regular files, from the outline's own directory. *)
local
fun snapshot_outline stage logical snapshot =
  let
    val names = [logical ^ ".dat", logical ^ ".sig", logical ^ ".sml",
                 "holbuild-theory-parents.txt", "holbuild-theory-mldeps.txt"]
    val sources =
      map (fn name => OS.Path.concat (Base.stage_outline_dir stage, name)) (List.take (names, 3)) @
      map (fn name => OS.Path.concat (stage, name)) (List.drop (names, 3))
    fun is kind path = kind (Posix.FileSys.lstat path) handle OS.SysErr _ => false
  in
    if is Posix.FileSys.ST.isDir (Base.stage_outline_dir stage) andalso List.all (is Posix.FileSys.ST.isReg) sources
    then () else raise Base.Error "could not copy the outline";
    HolbuildRemoveTree.remove_untrusted_strict snapshot;
    Base.ensure_dir snapshot;
    ListPair.appEq (fn (src, name) => Base.copy_binary src (OS.Path.concat (snapshot, name))) (sources, names)
  end

in
fun cache_outline input_key logical policy stage snapshot =
  let
    val key = outline_action_key input_key
    val _ = snapshot_outline stage logical snapshot
    fun file name = OS.Path.concat (snapshot, name)
    val metadata = Cache.read_generated_load_metadata
      {parents_report = file "holbuild-theory-parents.txt", mldeps_report = file "holbuild-theory-mldeps.txt"}
    val outputs = {sig_path = file (logical ^ ".sig"), sml_path = file (logical ^ ".sml"),
                   data_path = file (logical ^ ".dat")}
  in
    Option.map (fn manifest => {key = key, manifest = manifest})
      (Cache.publish_outline_cache key logical (ProofSetup.tactic_timeout policy) outputs metadata)
  end

end
end
end
