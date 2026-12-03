structure HolbuildBuildExecWorkerModules =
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
       HolbuildBuildExecSharedCheckpoints
       HolbuildBuildExecWorkerRun
in
(* The theory part `<theory>-<.dat SHA-1>.pmo` of a module file name: HOL
   names modules `<base id>-<theory>-<.dat SHA-1>.pmo`, the base id in hex. *)
fun module_file_theory_part file =
  let val (id, rest) = Substring.position "-" (Substring.full file)
  in
    if Substring.size id > 0 andalso Substring.size rest > 1 andalso
       CharVector.all Char.isHexDigit (Substring.string id)
    then SOME (Substring.string (Substring.triml 1 rest))
    else NONE
  end

(* The base id part, in hex, of a module file name (module_file_theory_part). *)
fun module_file_base_id file =
  case module_file_theory_part file of
      SOME _ => SOME (Substring.string (#1 (Substring.position "-" (Substring.full file))))
    | NONE => NONE

(* Whether the writer's output [file] is one of the [expected] modules,
   each `<theory>-<.dat SHA-1>.pmo`. *)
fun module_file_wanted expected file =
  case module_file_theory_part file of
      SOME part => List.exists (fn e => e = part) expected
    | NONE => false

(* The most theory modules one worker-run writer saves; tests lower it.
   High enough that module_writer_time, not the count, ends a writer on a
   deep cone: fleet writers install about one module per 200 ms, fetches
   included, so a 60 s child stores about 300. *)
fun module_writer_limit () =
  case Option.mapPartial Int.fromString (OS.Process.getEnv "HOLBUILD_TEST_MODULE_WRITER_LIMIT") of
      SOME n => n
    | NONE => 512

(* How long a writer's HOL child may run.  The worker kills exec-action
   120 s after its result (POST_RESULT_SECONDS), so exec-action gives the
   writer what is left of module_writer_budget after the result and starts
   none with less than module_writer_min_time left. *)
val module_writer_time = Time.fromSeconds 60
val module_writer_budget = Time.fromSeconds 100
val module_writer_min_time = Time.fromSeconds 5

(* The module writer's root after the result, in the cache root, named
   for its exec-action's process. *)
val writer_root_prefix = "module-writer-"

(* The file the writer below leaves in its output for write_missing_modules:
   one line per fact, a key then its value.  `status`: `ineligible` (HOL
   loads no modules or its bindings changed), `no-base-id` (the base state
   isn't in the hierarchy) or `failed <message>`, when nothing was written;
   `base <id in hex>`; `needed <n>` theories, up to the last missing one;
   `unvisited <n>` of them once the limit was reached; and per theory
   visited, its outcome then its name: `written`, `registered` (stored
   and usable), `refused` (stored, not usable), `unreadable` (stored, not
   read), `noncanonical` (its .dat decoded to data not canonical here),
   `noroots` (no module could be made of it) or `error`, the name followed
   by the message. *)
val module_writer_report = "writer-report"

(* The most of a writer's report that is read: a line for each of the
   few thousand theories it may visit. *)
val module_writer_report_bytes = 1024 * 1024

(* HOL's module writer (TheoryModules.write_modules), except for a theory
   whose module is stored but HOL refuses it (module_loader_line): HOL
   writes that module again, under the same name, which the worker would
   not store anyway (write_missing_modules), and counts it against the
   writer's limit, so enough of them leave the missing modules after them
   unwritten.  Here such a theory is only registered, from its .dat file.
   It reads each theory's name and hash from its Theory.sml itself, not
   with HOL's sml_header, which in HOLs up to now reads only the first
   4 KiB, where the opens may not have ended, and wants `thyname = "` on
   one line, a line HOL's printer breaks for a name of 55 characters or
   more.  A theory whose header it can't read is skipped with an error,
   not the whole list; its descendants then have no canonical data, so
   they get no module either.
   It reports what it did with each theory (module_writer_report). *)
val module_writer_line =
  if_theory_modules_has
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
    fun out file = HolbuildToolchain.sml_string (Path.concat (output, file))
    (* Writes nothing, but loads the helper, through Meta. *)
    val load_helper =
      if_structure_has "Meta" ["writeTheoryModules"]
        ("val _ = Meta.writeTheoryModules {theories = [], directory = " ^ HolbuildToolchain.sml_string output ^
         ", base_state = " ^ HolbuildToolchain.sml_string base_state ^
         ", output = " ^ HolbuildToolchain.sml_string output ^ ", limit = 0};")
    val record_base =
      if base_theories then
        "val _ = let val out = TextIO.openOut " ^ out module_store_base_theories ^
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
    " else TextIO.closeOut (TextIO.openOut " ^ out module_store_unsupported ^ ") end;\n"
  end

(* Modules in the remote cache.  The writer below publishes the modules it
   stores, and fetches those another host published before it writes any.
   A module is named by the toolchain's exact identity (which fixes the
   base state, whose id HOL puts in the module and in its file name), by
   the store (named by the HOL directory, whose module helper writes the
   modules) and by the theory's .dat.  The entry lists the one module
   file, under the name HOL gave it. *)
val module_remote_header = "holbuild-theory-module-v2"

fun module_remote_key {toolchain, store, wanted, dat_sha256} =
  HolbuildHash.string_sha256
    (KV.render [module_remote_header, "toolchain=" ^ toolchain, "store=" ^ store,
                "module=" ^ wanted, "dat-sha256=" ^ dat_sha256])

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
  (Posix.FileSys.link {old = src, new = Path.concat (store, name)}; true)
  handle e as OS.SysErr (_, SOME err) => if err = Posix.Error.exist then false else raise e

fun revalidate_module_action remote key =
  HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.get_action remote key)

fun settle_module_actions _ [] = ()
  | settle_module_actions confirm entries =
      (OS.Process.sleep module_confirmation_settle;
       parallel_all remote_probe_width confirm entries)

datatype published_module =
    DownloadedModule of {src : string, name : string}
  | MissingModuleBlob
  | UnusableModuleEntry

(* Only a confirmed cache miss permits repairing an existing entry. *)
fun download_published_module remote staging wanted fits text =
  case (shared_manifest_entries text handle Error _ => []) of
      [("file", sha, name)] =>
        if not (plain_file_name name andalso module_file_theory_part name = SOME wanted) then
          (warn ("ignoring the published theory module " ^ HolbuildHash.quote name ^ " for " ^ wanted);
           UnusableModuleEntry)
        else if not (fits ()) then UnusableModuleEntry
        else
          let
            val tmp = store_temp (Path.concat (staging, name))
            fun fetch () =
              case HolbuildRemoteCache.fetch_unlisted_blob_within HolbuildRemoteCache.stall_timeout_seconds
                     remote {hash = sha, dst = tmp} of
                  HolbuildCacheBackend.Hit => DownloadedModule {src = tmp, name = name}
                | HolbuildCacheBackend.Miss => (remove_file tmp; MissingModuleBlob)
                | _ => (remove_file tmp; UnusableModuleEntry)
          in
            fetch () handle e => (remove_file tmp; raise e)
          end
    | _ => (warn ("ignoring a malformed published theory module entry for " ^ wanted); UnusableModuleEntry)

fun install_downloaded_module store (file as {src, ...}) =
  (install_module store file before remove_file src) handle e => (remove_file src; raise e)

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
            {found = NONE, missing = true} => count (fn () => unpublished := name :: !unpublished)
          | {found = SOME _, ...} => count (fn () => observed := item :: !observed)
          | _ => ()
      end
    fun confirm (name, key) =
      HolbuildRemoteCache.required (fn () =>
        case revalidate_module_action remote key of SOME text => fetch name text | NONE => ())
    fun try limit work item =
      if not (fits limit) then ()
      else with_module_deadline remote_required limit (fn () => work item)
           handle Thread.Interrupt => raise Thread.Interrupt
                | e => warn ("theory module not fetched: " ^ General.exnMessage e)
  in
    HolbuildRemoveTree.remove_untrusted staging;
    ensure_dir staging;
    parallel_all remote_probe_width (try probe_by probe) wanted;
    settle_module_actions (try deadline confirm) (!observed);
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
      if install_module store {src = Path.concat (staging, file), name = file}
      then count (fn () => installed := file :: !installed) else ()
    fun local_fallback file = if remote_required then () else install_own file
    fun manifest file sha = shared_manifest module_remote_header NONE [("file", sha, file)]
    fun lookup key = revalidate_module_action remote key
    fun upload file =
      let
        val path = Path.concat (staging, file)
        val sha = HolbuildHash.file_sha256 path
      in
        case HolbuildRemoteCache.publish_hashed_blob remote {hash = sha, src = path} of
            HolbuildCacheBackend.Published => SOME sha
          | HolbuildCacheBackend.AlreadyPresent => SOME sha
          | _ => NONE
      end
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
      let
        fun replace sha =
          let val text = manifest file sha
          in
            if fits publish_by andalso
               HolbuildRemoteCache.replace_action_everywhere remote {key = key, text = text}
               = HolbuildCacheBackend.Published
            then SOME (file, key, text, WrittenModule)
            else (local_fallback file; NONE)
          end
      in
        case (if fits publish_by then upload file else NONE) of
            SOME sha =>
              if not (fits publish_by) then (local_fallback file; NONE)
              else
                (* Uploading the blob can outlast another host's repair. *)
                (case HolbuildRemoteCache.required (fn () => lookup key) of
                     SOME current =>
                       if current = broken then replace sha
                       else take_existing module current (fn () => (local_fallback file; NONE))
                   | NONE => (local_fallback file; NONE))
          | NONE => (local_fallback file; NONE)
      end
    fun use_existing module text = take_existing module text (fn () => heal module text)
    fun one (module as (file, key)) =
      if not (fits publish_by) then (local_fallback file; NONE)
      else
        case lookup key of
            SOME text => use_existing module text
          | NONE =>
              case (if fits publish_by then upload file else NONE) of
                  NONE => (local_fallback file; NONE)
                | SOME sha =>
                    let val text = manifest file sha
                    in
                      if not (fits publish_by) then (local_fallback file; NONE)
                      else
                        case HolbuildRemoteCache.revalidating (fn () =>
                               HolbuildRemoteCache.put_action_if (fn () => fits publish_by)
                                 remote HolbuildCacheBackend.PutIfAbsent {key = key, text = text}) of
                            HolbuildCacheBackend.Published => SOME (file, key, text, WrittenModule)
                          | HolbuildCacheBackend.Conflict at =>
                              if at <> hd (HolbuildRemoteCache.action_urls remote key)
                              then (local_fallback file; NONE)
                              else if not (fits publish_by) then NONE
                              else (case lookup key of SOME winner => use_existing module winner | NONE => NONE)
                          | _ => (local_fallback file; NONE)
                    end
    fun read_back (file, key, text, pending) =
      let
        (* A local build keeps a module it couldn't confirm. *)
        fun unconfirmed () =
          if remote_required then ()
          else
            case pending of
                ObservedModule downloaded => install_winner file downloaded
              | WrittenModule => (published_one (); install_own file)
        fun confirmed () =
          case pending of
              ObservedModule downloaded => install_winner file downloaded
            | WrittenModule =>
                (HolbuildRemoteCache.refresh_action_replicas remote key
                   (HolbuildRemoteCache.action_metadata remote key text)
                   (SOME (hd (HolbuildRemoteCache.action_urls remote key)));
                 published_one ();
                 install_own file)
        fun latest () =
          if not (fits deadline) then unconfirmed ()
          else
            case HolbuildRemoteCache.required (fn () => lookup key) of
                SOME found =>
                  if found = text then confirmed ()
                  else (case download deadline file found of
                            DownloadedModule downloaded => install_winner file downloaded
                          | _ => ())
              | NONE => unconfirmed ()
      in
        case pending of
            ObservedModule {src, ...} => ((latest () before remove_file src) handle e => (remove_file src; raise e))
          | WrittenModule => latest ()
      end
    fun guarded limit f file =
      with_module_deadline remote_required limit f
      handle Thread.Interrupt => raise Thread.Interrupt
           | e => (warn ("theory module not published: " ^ General.exnMessage e); local_fallback file)
    val confirm = ref []
    val _ =
      transfer_all (fn module as (file, _) =>
        guarded publish_by (fn () =>
          case one module of
              SOME pending => count (fn () => confirm := pending :: !confirm)
            | NONE => ()) file) modules
  in
    settle_module_actions (fn pending as (file, _, _, _) =>
      guarded deadline (fn () => read_back pending) file) (!confirm);
    {installed = !installed, won = !won, published = !published}
  end

(* The remote keys of the MISSING modules (expected_modules); the
   toolchain is hashed only when some are missing. *)
fun module_remote_keys tc [] = []
  | module_remote_keys tc missing =
      let
        val toolchain = exact_toolchain_key tc
        val shas = HolbuildHash.files_sha256 (map #2 missing)
      in
        ListPair.mapEq
          (fn ((wanted, _), sha) =>
              (wanted, module_remote_key {toolchain = toolchain, store = module_store_id (#holdir tc),
                                          wanted = wanted, dat_sha256 = sha}))
          (missing, shas)
      end

(* Restore missing or mismatched modules from the heap manifest. These are
   the blobs saved with the heap, even if the action's .dat files changed.
   A blob whose id isn't the one the heap requires isn't installed: the
   files it was found for are returned, with the digests of the blobs
   every cache node answered 404 for. *)
fun fetch_heap_modules remote tc wanted =
  let
    val store = module_store tc
    val staging = store_temp (Path.concat (store, ".heap-modules"))
    val deadline = Time.+ (Time.now (), shared_heap_wait)
    fun fetch ((sha, file, id), other_id, lost) =
      if not (module_request_fits deadline) then ()
      else
        let
          val tmp = Path.concat (staging, file)
          (* The heap entry already names the blob. A replica may have the
             entry before the replica holding the module has uploaded it. *)
          fun get () = HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.retrying_within deadline (fn () =>
            HolbuildRemoteCache.fetch_unlisted_blob_within
                 HolbuildRemoteCache.stall_timeout_seconds remote {hash = sha, dst = tmp}))
        in
          case get () of
              HolbuildCacheBackend.Hit =>
                if module_file_has_id (id, tmp) then FS.rename {old = tmp, new = Path.concat (store, file)}
                else (other_id := true; remove_file tmp)
            | HolbuildCacheBackend.Miss => (lost := true; remove_file tmp)
            | _ => remove_file tmp
        end
        handle e => warn ("theory module not fetched: " ^ General.exnMessage e)
    val fetches = map (fn w => (w, ref false, ref false)) wanted
    fun flagged pick = List.mapPartial (fn (w, other_id, lost) => if !(pick (other_id, lost)) then SOME w else NONE) fetches
  in
    if null wanted then {other_ids = [], lost = []}
    else
      (HolbuildRemoveTree.remove_untrusted staging;
       ensure_dir staging;
       parallel_all remote_probe_width fetch fetches;
       HolbuildRemoveTree.remove_untrusted staging;
       {other_ids = map #2 (flagged #1), lost = map #1 (flagged #2)})
  end
  handle e => (warn ("theory modules not fetched: " ^ General.exnMessage e); {other_ids = [], lost = []})

(* A remote action only reads the host's HOL theory modules (the child
   policy), so that no action can plant one another loads.  After a
   theory action's result, the worker fetches the modules missing from
   the store for the theories the action loads that another host
   published; then a child that runs no project code writes the
   modules still missing, from their restored .dat files alone (HOL's
   Meta.writeTheoryModules), and the worker stores and publishes only
   the modules still missing, named for those theories' current .dat
   files, each as first published (converge_modules), never replacing a
   stored one.  Each theory is given after its parents: the
   project's from the spec, the toolchain's beside their objects in its
   sigobj.  Neither starts when the toolchain's HOL has no module helper,
   when an earlier writer found it cannot write modules, when the store
   has its base theories and lacks fewer than module_writer_min_missing of
   the modules wanted, while another process writes to the store or the
   cache cap's sweep removes it, or with less than module_writer_min_time
   left before DEADLINE.  The child is killed at DEADLINE or after
   module_writer_time; HOL writes each module whole (to a temporary name,
   then renamed), so the modules it finished are stored all the same.  A
   failure leaves later actions to load from .dat files.  The result: how
   many modules were stored by the writer, of how many missing, and how
   many entries were looked up in the remote cache, and how many modules
   were fetched and published. *)
(* The modules a child loading LOADS and the theories DEPS may use, as
   `<theory>-<.dat SHA-1>.pmo` names, each with its theory's base path,
   parents first; and the store's base theories, once a writer recorded
   them. *)
fun expected_modules root tc {deps, loads} =
  let
    val store = module_store tc
    val base_theories_file = Path.concat (store, module_store_base_theories)
    val project =
      map (fn {target, stem, ...} =>
              (theory_name_from_logical (#2 (target_name target)), in_root root stem))
          deps
    fun toolchain_base name =
      let val uo = Path.concat (Path.concat (#holdir tc, "sigobj"), name ^ "Theory.uo")
      in SOME (Path.concat (Path.dir (FS.realPath uo), name ^ "Theory"))
      end
      handle OS.SysErr _ => NONE
    (* A late parent loading ahead waits for has no .dat yet. *)
    fun base name =
      case List.find (fn (n, _) => n = name) project of
          SOME (_, stem) => if file_exists (stem ^ ".dat") then SOME stem else NONE
        | NONE => toolchain_base name
    (* The base state's theories have no modules, so they count as seen. *)
    val base_theories =
      if file_exists base_theories_file
      then SOME (String.tokens Char.isSpace (read_text base_theories_file))
      else NONE
    (* Parents first; a name with no files is no theory of this build. *)
    fun visit (name, (seen, order)) =
      if Binaryset.member (seen, name) then (seen, order)
      else
        case base name of
            NONE => (Binaryset.add (seen, name), order)
          | SOME b =>
              let
                val parents =
                  map #1 (Binarymap.listItems (parse_dat_parent_hashes (read_dat_header (b ^ ".dat"))))
                val (seen', order') = List.foldl visit (Binaryset.add (seen, name), order) parents
              in
                (seen', (name, b) :: order')
              end
    (* The action's direct HOL theory imports, and its project theories. *)
    val roots =
      List.mapPartial
        (fn LoadTheory name =>
              if has_suffix "Theory" name then SOME (drop_suffix "Theory" name) else NONE
          | _ => NONE)
        loads @ map #1 project
    val seen0 = Binaryset.addList (Binaryset.empty String.compare, getOpt (base_theories, []))
    val theories = rev (#2 (List.foldl visit (seen0, []) roots))
    val expected =
      ListPair.mapEq (fn ((name, b), sha1) => (name ^ "-" ^ sha1 ^ ".pmo", b ^ ".dat"))
        (theories, hol_files_sha1 (map (fn (_, b) => b ^ ".dat") theories))
  in
    {expected = expected, theories = theories, base_theories = base_theories}
  end

(* The EXPECTED names (expected_modules) of which no file of LISTING, a
   store's file names, is a module under any id. *)
fun unstored_modules listing expected =
  let
    val stored = Binaryset.addList (Binaryset.empty String.compare, List.mapPartial module_file_theory_part listing)
  in
    List.filter (fn name => not (Binaryset.member (stored, name))) expected
  end

(* The expected module names (expected_modules) of the action's theories,
   once found, by a restore's look at a short heap (declines_short_heap) or
   a published heap's count (captured_missing); and how many of

   them the host's store lacks, for the action's modstoremissn. *)
val cone_modules = ref (NONE : string list option)
val store_missing_modules = ref (NONE : int option)

fun store_lists_base_theories tc =
  file_exists (Path.concat (module_store tc, module_store_base_theories))

(* NONE while the store doesn't list its base theories: the names would
   include theories the base state has, for which no module exists. *)
fun cone_module_names root tc wanted =
  case !cone_modules of
      SOME names => SOME names
    | NONE =>
        if store_lists_base_theories tc
        then (cone_modules := SOME (map #1 (#expected (expected_modules root tc wanted))); !cone_modules)
        else NONE

fun count_store_missing store names =
  store_missing_modules := SOME (length (unstored_modules (map Path.file (HolbuildCache.children store)) names))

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
    ensure_dir (Path.dir path);
    Posix.IO.close (Posix.FileSys.createf (path, Posix.FileSys.O_WRONLY, Posix.FileSys.O.excl, mode));
    true
  end
  handle e as OS.SysErr (_, SOME err) => if err = Posix.Error.exist then false else raise e

fun heap_decline_record tc {key, heap, entry = _} =
  Path.concat (Path.concat (module_store tc, module_store_declined_heaps), key ^ "-" ^ heap)

(* Whether declines_short_heap may decline FOUND, judged without naming
   its cone's modules, which needs the dependencies' files: the entry is
   short, the toolchain writes modules, the host's store holds one at
   least and lists its base theories, and no action on the host has
   declined that heap before. *)
fun may_decline_short_heap tc found =
  module_writer_supported tc andalso short_heap_entry true (#entry found) andalso
  List.exists (Option.isSome o module_file_theory_part o Path.file) (HolbuildCache.children (module_store tc)) andalso
  store_lists_base_theories tc andalso
  not (path_exists (heap_decline_record tc found))

fun declines_short_heap root tc wanted found =
  may_decline_short_heap tc found andalso
  (case cone_module_names root tc wanted of
       NONE => false
     | SOME names =>
         let
           val _ = count_store_missing (module_store tc) names
           val record = heap_decline_record tc found
           val min = module_writer_min_missing ()
         in
           length names >= min andalso valOf (!store_missing_modules) < min andalso reserve_heap_decline record andalso
           (declining_heap := SOME record;
            add_restore_step "rstheapdeclinen" 1;
            HolbuildStatus.message_stdout "declined the shared deps-loaded heap: it lacks theory modules this host has\n";
            true)
         end)
  handle e => (warn ("kept the shared deps-loaded heap: " ^ General.exnMessage e); false)

(* Gives the restore's decline, if any, back, for a run that preloaded
   nothing: a later action on the host may decline the heap. *)
fun release_heap_decline () =
  case !declining_heap before declining_heap := NONE of
      NONE => ()
    | SOME record => remove_file record

(* What a module writer run did, for module_store_trace: none ran, and
   why (`covered`: no expected module missing; `threshold`: fewer missing
   than module_writer_min_missing; `locked`: another process writes the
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

(* The trace of an action's module store on the worker's line after the
   result, for telling why expected modules weren't loaded or written:
   the distinct base ids of the store's module FILES when the writer's
   gate last listed them, with how many modules each has; how many of the
   EXPECTED modules (`<theory>-<.dat SHA-1>.pmo`) it held under no id; and
   HOL's base id and how many it held under that id or only under
   another, once a writer reported it; and what the writer RUN did.
   Examples are bounded, and what the writer reported is checked, so the
   line stays short and on one line. *)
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
    fun count key xs =
      List.foldl (fn (x, acc) =>
                     case List.find (fn (k, _) => k = key x) acc of
                         SOME _ => map (fn (k, n) => if k = key x then (k, n + 1) else (k, n)) acc
                       | NONE => acc @ [(key x, 1)])
                 [] xs
    fun most_first (x : string * int, []) = [x]
      | most_first (x, y :: ys) = if #2 x > #2 y then x :: y :: ys else y :: most_first (x, ys)
    val ids = List.foldl most_first [] (count (fn id => id) (List.mapPartial module_file_base_id files))
    val ids_field =
      " modules_ids=" ^ Int.toString (length ids) ^
      (if null ids then ""
       else ":" ^ String.concatWith "," (map (fn (id, n) => short id ^ "x" ^ Int.toString n) (List.take (ids, Int.min (4, length ids)))))
    val report = case run of WriterRan {report, ...} => report | _ => []
    fun fields line = String.tokens (fn c => c = #" ") line
    fun values key = List.mapPartial (fn line => case fields line of k :: rest => if k = key then SOME rest else NONE | [] => NONE) report
    val base = case values "base" of [id] :: _ => if hex id then SOME id else NONE | _ => NONE
    fun set xs = Binaryset.addList (Binaryset.empty String.compare, xs)
    val names = set files
    val stored = set (List.mapPartial module_file_theory_part files)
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
    (* A module file as its short base id and theory part. *)
    fun file f =
      case (module_file_base_id f, module_file_theory_part f) of
          (SOME id, SOME part) => short id ^ "-" ^ part
        | _ => f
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

fun write_missing_modules remote root tc wanted deadline =
  let
    val store = module_store tc
    val {expected, theories, base_theories} = expected_modules root tc wanted
    (* The store's files when the writer's gate last listed them, and
       what the writer did, for module_store_trace. *)
    val listing = ref []
    val run = ref (WriterNotRun "failed")
    fun missing_modules () =
      let
        val _ = listing := map Path.file (HolbuildCache.children store)
        val names = Binaryset.addList (Binaryset.empty String.compare, unstored_modules (!listing) (map #1 expected))
      in
        List.filter (fn (e, _) => Binaryset.member (names, e)) expected
      end
    fun worth_writing missing =
      not (null missing) andalso
      not (isSome base_theories andalso length missing < module_writer_min_missing ())
    fun not_worth missing = WriterNotRun (if null missing then "covered" else "threshold")
    (* HOL maps <dir>/xTheory.sml to <dir>/.hol/objs/xTheory.sml itself,
       so it is given the unmapped name of a toolchain theory. *)
    fun hol_name b =
      let val dir = Path.dir b
      in
        if Path.file dir = "objs" andalso Path.file (Path.dir dir) = ".hol"
        then Path.concat (Path.dir (Path.dir dir), Path.file b)
        else b
      end
    (* Inside the store, so that the modules are linked into it on its file
       system, however a worker's containers mount the stores.  The writer
       may write only here, and the store's lock keeps it to one writer. *)
    val output = Path.concat (store, ".writer")
    val script = in_root root ".holbuild/theory-module-writer.sml"
    val log = in_root root ".holbuild/theory-module-writer.log"
    (* Tests prepend newline-separated paths to fixtures for the writer. *)
    val test_theories =
      case OS.Process.getEnv "HOLBUILD_TEST_WRITER_THEORY" of
          SOME paths => String.tokens (fn c => c = #"\n") paths
        | NONE => []
    val call =
      "val _ = Meta.writeTheoryModules {theories = [" ^
      String.concatWith ", " (map HolbuildToolchain.sml_string
                                (test_theories @ map (fn (_, b) => hol_name b ^ ".sml") theories)) ^
      "], directory = " ^ HolbuildToolchain.sml_string store ^
      ", base_state = " ^ HolbuildToolchain.sml_string (HolbuildToolchain.base_state tc) ^
      ", output = " ^ HolbuildToolchain.sml_string output ^
      ", limit = " ^ Int.toString (module_writer_limit ()) ^ "};"
    val expected_names = map #1 expected
    val installed = ref []
    val killed = ref false
    fun move_marker file =
      if file = module_store_unsupported orelse
         (file = module_store_base_theories andalso not (isSome base_theories))
      then FS.rename {old = Path.concat (output, file), new = Path.concat (store, file)}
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
        if not (HolbuildRemoteCache.disabled () handle HolbuildRemoteCache.Unavailable _ => true) andalso
           Time.<= (Time.+ (now, module_writer_min_time), publish_by)
        then earliest (limit, publish_by)
        else limit
      end
    (* An action root keeps no file of the writer's. *)
    fun clean () =
      (remove_file script; remove_file log; HolbuildRemoveTree.remove_untrusted output)
    (* Whether the child ran, also one killed or that failed: only then
       are the modules it left in OUTPUT stored. *)
    fun write () =
      if Time.< (Time.- (deadline, Time.now ()), module_writer_min_time) then (run := WriterNotRun "time"; false)
      else
        let
          val _ = HolbuildRemoveTree.remove_untrusted output
          val _ = ensure_dir output
          val _ =
            write_text script
              (module_writer_script {output = output, base_state = HolbuildToolchain.base_state tc,
                                     base_theories = not (isSome base_theories),
                                     call = call})
          val ran =
            (killed := #timed_out (HolbuildToolchain.run_in_dir_to_file_by root
                                     (HolbuildToolchain.hol_subcommand_argv tc "run" @
                                      ["--noconfig", "--holstate", HolbuildToolchain.base_state tc, script])
                                     log child_deadline);
             true)
            handle e => (warn ("theory modules not written: " ^ General.exnMessage e); false)
        in
          if ran then List.app (move_marker o Path.file) (HolbuildCache.children output)
          else run := WriterRefused;
          ran
        end

    val remote_keys = module_remote_keys tc
    val missing = missing_modules ()
    val probed = ref 0
    val fetched = ref 0
    val published = ref 0
    (* Fetch what another host published, write what is still missing,
       and store and publish what the writer wrote of that.  HOL writes
       again a module it refused; the store keeps the one it has. *)
    fun fill () =
      let
        val keys = remote_keys missing handle e => (warn ("theory modules not fetched: " ^ General.exnMessage e); [])
        val _ =
          let
            val {probes, installed, ...} =
              fetch_published_modules remote
                {store = store, staging = output, wanted = keys,
                 deadline = Time.- (deadline, module_writer_min_time)}
          in
            probed := probes;
            fetched := installed
          end
          handle e => warn ("theory modules not fetched: " ^ General.exnMessage e)
        val still = missing_modules ()
        fun key_of file =
          Option.mapPartial
            (fn part => Option.map #2 (List.find (fn (wanted, _) => wanted = part) keys))
            (module_file_theory_part file)
        fun store_written () =
          let
            val report_file = Path.concat (output, module_writer_report)
            (* The child may have left anything under the report's name:
               no more than module_writer_report_bytes of it is read. *)
            val report =
              (if file_exists report_file then
                 let val input = TextIO.openIn report_file
                 in
                   String.tokens (fn c => c = #"\n")
                     (TextIO.inputN (input, module_writer_report_bytes) before TextIO.closeIn input)
                 end
               else [])
              handle IO.Io _ => [] | OS.SysErr _ => []
            val outputs = List.filter (isSome o module_file_theory_part) (map Path.file (HolbuildCache.children output))
            val (written, discarded) = List.partition (module_file_wanted (map #1 still)) outputs
            (* A worker cannot share a module whose .dat could not be
               hashed. Only a standalone writer keeps these files. *)
            val unkeyed =
              if !HolbuildRemoteCache.fail_closed then []
              else List.filter (fn file => install_module store {src = Path.concat (output, file), name = file})
                     (List.filter (not o isSome o key_of) written)
            val result =
              converge_modules remote
                {store = store, staging = output,
                 modules = List.mapPartial (fn file => Option.map (fn key => (file, key)) (key_of file)) written,
                 deadline = Time.+ (deadline, module_publish_grace)}
            val _ = installed := unkeyed @ #installed result
            val _ = fetched := !fetched + length (#won result)
            val _ = published := #published result
            val stored = map Path.file (HolbuildCache.children store)
            fun has_part part = List.exists (fn f => module_file_theory_part f = SOME part) stored
            fun member files f = List.exists (fn x => x = f) files
            (* Convergence may leave a module uninstalled (no time, a
               failed fetch) whose name a restore stored meanwhile. *)
            val (existing, unstored) =
              List.partition (member stored)
                (List.filter (not o member (!installed @ #won result)) written)
            val (other, absent) = List.partition (fn f => has_part (valOf (module_file_theory_part f))) unstored
          in
            run := WriterRan {report = report, killed = !killed, outputs = length outputs, discarded = discarded,
                              installed = length (!installed), existing = length existing,
                              other = length other, absent = absent, won = length (#won result)}
          end
      in
        if worth_writing still then
          (* Tests hold the writer (HOLBUILD_TEST_WRITER_PAUSE) past its
             check for missing modules, for a restore to store one. *)
          ((if write () then (test_pause "HOLBUILD_TEST_WRITER_PAUSE"; store_written ()) else ()) before clean ())
          handle e => (clean (); raise e)
        else run := not_worth still
      end
  in
    if not (worth_writing missing) then run := not_worth missing
    else
      (case HolbuildFileLock.try_acquire_path
              {path = Path.concat (store, module_store_writer_lock), obsolete_kind = NONE} of
           NONE => run := WriterNotRun "locked"
         | SOME lock =>
             ((if HolbuildFileLock.at_path lock then fill () else run := WriterNotRun "locked")
              before HolbuildFileLock.release lock)
             handle e => (HolbuildFileLock.release lock; raise e))
      handle e => warn ("theory modules not written: " ^ General.exnMessage e);
    {installed = length (!installed), missing = length missing, probed = !probed, fetched = !fetched,
     published = !published, trace = module_store_trace {files = !listing, expected = expected_names, run = !run}}
  end

(* A new store takes just the base-theories list from the newest older
   store that has one (v4, v3, then v2).  This lets the first preload fetch
   modules from the remote cache without inheriting older workers' module
   files. *)
fun seed_module_store tc =
  let
    val store = module_store tc
    fun base_theories dir = Path.concat (dir, module_store_base_theories)
    val file = base_theories store
  in
    if file_exists file then ()
    else
      case List.find file_exists
             (map (fn prefix => base_theories (exact_module_store prefix tc))
                  legacy_exact_module_store_prefixes @
              [base_theories (module_store_v2 (#holdir tc))]) of
          NONE => ()
        | SOME old =>
            let val tmp = store_temp file
            in
              ensure_dir store;
              (copy_binary old tmp; FS.rename {old = tmp, new = file})
              handle e => (remove_file tmp; raise e)
            end
  end
  handle e => warn ("theory module store not seeded: " ^ General.exnMessage e)

(* The writer for an action's theories, given until DEADLINE: how long it
   took, how many modules it stored of how many missing, how many entries it
   looked up in the remote cache, and how many modules it fetched and
   published. *)
fun fill_module_store remote root tc wanted deadline =
  let
    val t0 = Time.now ()
    fun none why = {installed = 0, missing = 0, probed = 0, fetched = 0, published = 0,
                    trace = " modules_writer=none:" ^ why}
    val {installed, missing, probed, fetched, published, trace} =
      (if module_writer_supported tc
       then (seed_module_store tc; write_missing_modules remote root tc wanted deadline)
       else none "unsupported")
      handle e => (warn ("theory modules not written: " ^ General.exnMessage e); none "failed")
  in
    {ms = Time.toMilliseconds (Time.- (Time.now (), t0)), installed = installed, missing = missing,
     probed = probed, fetched = fetched, published = published, trace = trace}
  end

(* Before a local build's child (build_theory), with a remote cache that
   is on: fills the store as a worker does after an action, run after run,
   each as long as a worker's (a deep cone takes several), while a run
   shares what it stores: until one fetches and publishes no module, or the
   cache goes off.  Its gates leave a store that
   lacks fewer than module_writer_min_missing of WANTED's modules as it
   is.  Writing the modules costs the run that writes them more than its
   child saves by loading them; only a remote cache spreads that over later
   runs and hosts.  Without one, the child's own loader writes a few as
   before. *)
fun fill_module_store_before_child {root, tc, wanted} =
  case HolbuildRemoteCacheConfig.url () of
      NONE => ()
    | SOME url =>
        let
          val remote = HolbuildRemoteCache.remote url
          fun cache_on () =
            not (HolbuildRemoteCache.disabled () handle HolbuildRemoteCache.Unavailable _ => true)
          fun fill () =
            if not (cache_on ()) then ()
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

val _ = fill_modules_before_child := fill_module_store_before_child

(* The modules of a store whose remote cache entries were looked up and
   found missing (prefetch_modules), one `<theory>-<.dat SHA-1>.pmo` name
   and the time it was looked up, in seconds, per line.  A line older than
   module_probed_missing_life, or with no time, counts for nothing: another
   host may have published the module since. *)
val module_store_probed_missing = ".probed-missing"
val module_probed_missing_life = Time.fromSeconds 600

(* The lines of the probed-missing file TEXT still in force at NOW. *)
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

(* How long prefetch_modules waits for the store's writer lock, and has
   for its requests: time for a stalled one (module_request_fits), and
   then some. *)
val module_prefetch_lock_wait = Time.fromSeconds 15
val module_prefetch_time = Time.fromSeconds (Int.toLarge HolbuildRemoteCache.stall_timeout_seconds + 15)

(* Before a theory action's first child, when it has no deps heap to
   resume from: fetches the modules the store lacks of the theories it
   loads (WANTED, as for fill_module_store) that another host published.
   A new store (for a new toolchain, or under a new name) would otherwise
   leave the action, and the deps heap it saves, without modules, until
   the writer ran after enough results.  Only when the store lacks
   module_writer_min_missing or more modules not already found
   unpublished; before a writer has recorded the store's base theories,
   those count as missing too, and are found unpublished once.  It waits
   a little for the store's writer lock, so that actions starting
   together fetch a module once, and then goes on without it: installs
   are first-wins (install_module), and a writer can hold the lock for a
   minute. *)
fun prefetch_modules remote root tc wanted =
  if not (module_writer_supported tc) then ()
  else
    let
      val store = module_store tc
      val _ = seed_module_store tc
      val probed_file = Path.concat (store, module_store_probed_missing)
      fun probed () =
        if file_exists probed_file then probed_missing_lines (Time.now ()) (read_text probed_file) else []
      fun unprobed () =
        let
          val {expected, ...} = expected_modules root tc wanted
          val known =
            Binaryset.addList
              (Binaryset.empty String.compare,
               List.mapPartial (module_file_theory_part o Path.file) (HolbuildCache.children store) @
               map (hd o String.tokens Char.isSpace) (probed ()))
          val missing = List.filter (fn (e, _) => not (Binaryset.member (known, e))) expected
        in
          if length missing >= module_writer_min_missing () then missing else []
        end
      val give_up = Time.+ (Time.now (), module_prefetch_lock_wait)
      fun acquire () =
        case HolbuildFileLock.try_acquire_path
               {path = Path.concat (store, module_store_writer_lock), obsolete_kind = NONE} of
            SOME lock => SOME lock
          | NONE =>
              if Time.>= (Time.now (), give_up) then NONE
              else (OS.Process.sleep (Time.fromMilliseconds 200); acquire ())
      fun fetch () =
        case unprobed () of
            [] => ()
          | missing =>
              let
                val {unpublished, ...} =
                  fetch_published_modules remote
                    {store = store, staging = store_temp (Path.concat (store, ".prefetch")),
                     wanted = module_remote_keys tc missing,
                     deadline = Time.+ (Time.now (), module_prefetch_time)}
                val now = LargeInt.toString (Time.toSeconds (Time.now ()))
                val tmp = store_temp probed_file
              in
                (* Rewritten whenever there is a record: it drops the
                   expired lines. *)
                if null unpublished andalso not (file_exists probed_file) then ()
                else
                  (write_text tmp (String.concat (map (fn line => line ^ "\n") (probed ()) @
                                                  map (fn name => name ^ " " ^ now ^ "\n") unpublished));
                   FS.rename {old = tmp, new = probed_file})
                  handle e => (remove_file tmp; raise e)
              end
    in
      if null (unprobed ()) then ()
      else
        case acquire () of
            NONE => fetch ()
          | SOME lock =>
              ((if HolbuildFileLock.at_path lock then fetch () else ()) before HolbuildFileLock.release lock)
              handle e => (HolbuildFileLock.release lock; raise e)
    end
    handle e => warn ("theory modules not prefetched: " ^ General.exnMessage e)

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
val tool_cache_header = "holbuild-tool-cache-v1"
val tool_cache_max_files = 16
val tool_cache_max_bytes = 256 * 1024 * 1024

(* The previous load-context key is reported only as a diagnostic. *)
fun tool_cache_deps_keys spec_key (cutoff : early_cutoff option) =
  case cutoff of
      SOME {deps_output_key, deps_key, ...} => (deps_output_key, SOME deps_key)
    | NONE => (spec_key, NONE)

fun tool_cache_key (spec : action_spec) deps_key name =
  HolbuildHash.string_sha256
    (KV.join [tool_cache_header, "name=" ^ name, "deps_key=" ^ deps_key,
              "toolchain=" ^ action_text_value spec "toolchain"])

fun tool_cache_failure (Error msg) = msg
  | tool_cache_failure e = General.exnMessage e

fun tool_cache_listing dir =
  let
    val stream = FS.openDir dir
    fun loop acc =
      case FS.readDir stream of
          NONE => acc
        | SOME name => loop (name :: acc)
  in
    sort_strings (loop [] before FS.closeDir stream)
    handle e => (FS.closeDir stream; raise e)
  end

(* The (name, sha256) pairs a tool cache entry's TEXT lists, in its order. *)
fun tool_cache_entry_files text =
  let
    fun file (role, sha, name) =
      if role <> "file" orelse not (plain_file_name name) then
        raise Error ("malformed tool cache entry: " ^ role ^ " " ^ HolbuildHash.quote name)
      else (name, sha)
  in
    map file (shared_manifest_entries text)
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
      (place_shared_blob remote store key {sha = sha, dst = Path.concat(dir, name), save = false};
       SOME (name, sha))
      handle MissingSharedBlob _ =>
        (warn ("the tool cache lost file " ^ HolbuildHash.quote name ^ ": the remote cache has no blob " ^ sha);
         NONE)
  in
    case HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.get_action remote key) of
        NONE => {files = [], lost = [], stale = false}
      | SOME text =>
          let
            val files = tool_cache_entry_files text
            val placed = List.mapPartial place files
            val names = map #1 placed
            val lost = List.filter (fn name => not (member_string name names)) (map #1 files)
          in
            touch_dir (Path.concat(store, key));
            HolbuildStatus.message_stdout
              ("restored tool cache (" ^ Int.toString (length placed) ^ " files)\n");
            {files = placed, lost = lost, stale = not (null lost)}
          end
  end
  handle e => (warn ("not restoring the tool cache: " ^ tool_cache_failure e);
               remove_tree dir; ensure_dir dir; {files = [], lost = [], stale = false})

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
      let val path = Path.concat(dir, name)
      in
        if not (plain_file_name name) orelse not (Posix.FileSys.ST.isReg (Posix.FileSys.lstat path)) then
          raise Error ("not a plain file: " ^ HolbuildHash.quote name)
        else (name, path, Position.toInt (FS.fileSize path), HolbuildHash.file_sha256 path)
      end
    val files = map file (tool_cache_listing dir)
    val (kept, touched) =
      List.partition (fn (name, _, _, sha) => List.exists (fn r => r = (name, sha)) restored) files
    fun bytes entries = List.foldl (fn ((_, _, size, _), total) => total + size) 0 entries
    val _ =
      if length touched > tool_cache_max_files orelse bytes touched > tool_cache_max_bytes then
        raise Error (Int.toString (length touched) ^ " files of " ^ Int.toString (bytes touched) ^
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
    val gone = List.filter (fn name => not (member_string name names)) (map #1 restored @ lost)
    fun upload (name, path, _, sha) =
      (if stop () then raise Error "interrupted" else ();
       case HolbuildRemoteCache.publish_hashed_blob remote {hash = sha, src = path} of
           HolbuildCacheBackend.Published => ()
         | HolbuildCacheBackend.AlreadyPresent => ()
         | _ => raise Error ("could not upload " ^ name);
       store_add store key {sha = sha, src = path, save = false})
    (* The entry's files from other publishes, as the remote's store holds
       them now; none when it holds no entry or one that can't be read. *)
    fun others () =
      case HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.probe_action remote key) of
          {found = SOME text, ...} =>
            (List.filter (fn (name, _) => not (member_string name names orelse member_string name gone))
               (tool_cache_entry_files text)
             handle Error _ => [])
        | _ => []
    fun manifest files =
      shared_manifest tool_cache_header NONE
        (map (fn name => ("file", #2 (valOf (List.find (fn (n, _) => n = name) files)), name))
             (sort_strings (map #1 files)))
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
          | _ => raise Error "could not publish the entry"
      end
  end
  handle e => warn ("not publishing the tool cache: " ^ tool_cache_failure e)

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
fun snapshot_outline stage logical snapshot =
  let
    val names = [logical ^ ".dat", logical ^ ".sig", logical ^ ".sml",
                 "holbuild-theory-parents.txt", "holbuild-theory-mldeps.txt"]
    val sources =
      map (fn name => Path.concat (stage_outline_dir stage, name)) (List.take (names, 3)) @
      map (fn name => Path.concat (stage, name)) (List.drop (names, 3))
    fun is kind path = kind (Posix.FileSys.lstat path) handle OS.SysErr _ => false
  in
    if is Posix.FileSys.ST.isDir (stage_outline_dir stage) andalso List.all (is Posix.FileSys.ST.isReg) sources
    then () else raise Error "could not copy the outline";
    HolbuildRemoveTree.remove_untrusted_strict snapshot;
    ensure_dir snapshot;
    ListPair.appEq (fn (src, name) => copy_binary src (Path.concat (snapshot, name))) (sources, names)
  end

end
end
