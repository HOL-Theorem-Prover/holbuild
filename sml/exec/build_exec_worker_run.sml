structure HolbuildBuildExecWorkerRun =
struct

local
  structure Resident = HolbuildActionResident
  structure KV = HolbuildKVCodec
  structure FS = OS.FileSys
  structure Path = OS.Path
  structure Base = HolbuildBuildExecBase
  structure Storage = HolbuildBuildExecCheckpointStorage
  structure RemoteClient = HolbuildBuildExecRemoteClient
  structure TheoryCache = HolbuildBuildExecTheoryCache
  structure WorkerInputs = HolbuildBuildExecWorkerInputs
  structure Diagnostics = HolbuildBuildExecWorkerDiagnostics
in

(* Early cutoff for an action (DESIGN.md, "Early cutoff on remote
   workers").  Its spec is written before its dependencies are built, so
   the worker decides once they are restored: an earlier build of the same
   own inputs on dependency outputs that are byte for byte these produced
   the outputs this build would.  The remote cache maps that pair to the
   earlier build's input key. *)
val early_cutoff_header = "holbuild-early-cutoff-v1"

type early_cutoff = {pair_key : string, deps_output_key : string, deps_key : string, loads : Base.theory_load list}

fun unkeyed_dep_line line =
  if String.isPrefix "dep=" line then
    case String.fields (fn c => c = #"@") line of
        [target, _] => target
      | _ => line
  else line

fun base_loaded_list (tc : HolbuildToolchain.t) =
  HolbuildHolSharedCache.base_loaded_for_holdir (#holdir tc) (Base.exact_toolchain_key tc)

fun read_base_loaded list = SOME (KV.lines (Base.read_text list)) handle IO.Io _ => NONE

(* base_loaded_modules, if an earlier run found them. *)
fun known_base_loaded_modules tc = getOpt (read_base_loaded (base_loaded_list tc), [])

(* The modules a theory child on TC has loaded before its preload starts:
   those its hol.state loaded.  Found by running TC once, the way a theory
   child starts, and kept in the cache under TC's toolchain key, which
   hashes bin/hol and hol.state.  Empty, so that every preload is kept,
   when the run fails. *)
fun base_loaded_modules_reserved reserve {check_cancelled, record_phase} (tc : HolbuildToolchain.t) =
  let
    val cached = base_loaded_list tc
    fun read_cached () = read_base_loaded cached
    fun record name start =
      record_phase (name, LargeInt.max (0, Time.toMilliseconds (Time.- (Time.now (), start))))
    fun timed name f =
      let val start = Time.now ()
      in (f () before record name start) handle e => (record name start; raise e) end
    fun acquire warned =
      (check_cancelled ();
       case HolbuildFileLock.try_acquire_path {path = cached ^ ".lock", obsolete_kind = NONE} of
           SOME lock => lock
         | NONE =>
             (if warned then () else
                HolbuildStatus.message_stderr "holbuild: waiting for shared HOL base-state probe\n";
              OS.Process.sleep (Time.fromMilliseconds 200);
              acquire true))
    fun script dir =
      let
        val sml = Path.concat(dir, "probe.sml")
      in
        Base.write_text sml
          ("val _ = let val out = TextIO.openOut " ^
           HolbuildToolchain.sml_string (Path.concat(dir, "loaded")) ^
           " in List.app (fn m => TextIO.output (out, m ^ \"\\n\")) (Meta.loaded ()); " ^
           "TextIO.closeOut out end;\n");
        "cd " ^ HolbuildHash.quote dir ^ " && " ^
        HolbuildToolchain.command
          (HolbuildToolchain.theory_run_argv tc @
           ["--noconfig", "--holstate", HolbuildToolchain.base_state tc, sml]) ^
        " > " ^ HolbuildHash.quote (Path.concat(dir, "log")) ^ " 2>&1"
      end
    fun result (dir, status) =
      if HolbuildToolchain.success status then KV.lines (Base.read_text (Path.concat(dir, "loaded")))
      else raise Base.Error ("the toolchain's base state didn't run:\n" ^
                        (Base.read_text (Path.concat(dir, "log")) handle IO.Io _ => ""))
    fun probe lease =
      let
        val dir = HolbuildTempPath.temporary "base-loaded"
        fun remove () = HolbuildRemoveTree.remove_untrusted dir handle _ => ()
        val run = HolbuildProcessGroup.run_shell_inheriting_checked NONE lease HolbuildHolSharedCache.note_hol_start
      in
        (FS.mkDir dir;
         result (dir, run (HolbuildActionSandbox.child_shell (script dir))) before remove ())
        handle e => (remove (); raise e)
      end
    fun fill () =
      case read_cached () of
          SOME modules => modules
        | NONE =>
            let
              val requested = Time.now ()
              val waiting = ref true
              fun end_wait () =
                if !waiting then (waiting := false; record "baseadmit" requested) else ()
              val modules = reserve
                (fn lease => (end_wait (); timed "baseprobe" (fn () => probe lease)))
                handle e => (end_wait (); raise e)
            in
              if null modules then raise Base.Error "the toolchain's base state reported no loaded modules" else ();
              Base.write_manifest cached modules;
              modules
            end
  in
    case read_cached () of
        SOME modules => modules
      | NONE =>
          let
            val lock = timed "baselock" (fn () => acquire false)
            fun release () = HolbuildFileLock.release lock
          in (fill () before release ()) handle e => (release (); raise e) end
  end
  handle e => (check_cancelled (); Base.warn ("keeping every preload: " ^ General.exnMessage e); [])

fun base_loaded_modules options tc =
  base_loaded_modules_reserved HolbuildMachineMemory.with_reservation options tc

(* The spec's preloads that HOL's loader skips: Meta.load does nothing for a
   module it has loaded, so a preload of a module in BASE_LOADED (those the
   child starts with, base_loaded_modules) changes nothing; with FOLLOW, so
   does one an earlier preload already loaded through the load manifests
   restored in ROOT.  A proof that names a theory hol.state or its
   ancestors load adds such a preload.  Only project modules, named by
   path, are followed, so a preload reached only through a HOL module
   outside BASE_LOADED is kept; so is every preload when a manifest can't
   be read. *)
fun skipped_preloads {base_loaded, follow, known_manifest} root (spec : WorkerInputs.action_spec) =
  let
    fun lib_load load = if CharVector.exists (fn c => c = #"/") load then Base.in_root root load else load
    val lib_manifests =
      List.foldr (fn ({stem, suffix, loads, ...}, dict) =>
                    Binarymap.insert (dict, Base.in_root root stem ^ suffix, map lib_load loads))
                 (Binarymap.mkDict String.compare) (#libs spec)
    fun manifest file =
      case Binarymap.peek (lib_manifests, file) of
          SOME lines => lines
        | NONE =>
            case known_manifest file of
                SOME lines => lines
              | NONE =>
                  String.tokens (fn c => c = #"\n")
                    (Base.read_text (if Storage.file_exists file then file else Base.hfs_remapped_path file))
    fun is_file entry = Base.has_suffix ".sml" entry orelse Base.has_suffix ".sig" entry
    fun visit (entry, loaded) =
      if is_file entry orelse not (Path.isAbsolute entry) orelse
         Binaryset.member (loaded, Path.file entry) then loaded
      else
        List.foldl visit (Binaryset.add (loaded, Path.file entry))
          (manifest (entry ^ ".ui") @ manifest (entry ^ ".uo"))
    fun module (Base.LoadTheory name) = name
      | module (Base.LoadLibrary name) = name
      | module (Base.LoadObject stem) = Base.in_root root stem
    fun preload (load, (loaded, skipped)) =
      if Binaryset.member (loaded, Path.file (module load)) then (loaded, load :: skipped)
      else if follow then (visit (module load, loaded), skipped)
      else (loaded, skipped)
  in
    rev (#2 (List.foldl preload (Binaryset.addList (Binaryset.empty String.compare, base_loaded), [])
                         (#loads spec)))
    handle IO.Io _ => []
  end

fun load_id (Base.LoadTheory name) = "theory " ^ name
  | load_id (Base.LoadLibrary name) = "library " ^ name
  | load_id (Base.LoadObject stem) = "object " ^ stem

(* What early cutoff takes from the dependencies' outputs, the same for every
   edit of the theory on them: their key, and the preloads HOL skips
   (skipped_preloads), by load_id. *)
type cone_cutoff = {deps_output_key : string, skipped : string list}

(* A dependency's .dat by the hash its children record. *)
type dep_hashes = {dat : string, files : string list}

(* Following manifests requires the dependencies' own manifests. *)
fun cone_cutoff {dep_hashes : string -> dep_hashes, skip_loaded} root (spec : WorkerInputs.action_spec)
    : cone_cutoff =
  let
    val stems = map #stem (#deps spec)
    val hashes = map (dep_hashes o Base.in_root root) stems
    fun line (path, hash) = "theory-file " ^ path ^ " " ^ hash
    val theory_lines =
      ListPair.map (fn (stem, {dat, ...}) => line (stem ^ ".dat", dat)) (stems, hashes) @
      List.concat (ListPair.map (fn (stem, {files, ...}) =>
                                    ListPair.map (fn (suffix, hash) => line (stem ^ suffix, hash))
                                                 (Resident.hashed_suffixes, files))
                                (stems, hashes))
    val library_lines = map (fn {path, sha256, ...} => "library " ^ path ^ " " ^ sha256) (#libraries spec)
    val lib_lines =
      map (fn {target, stem, suffix, loads} => String.concatWith " " ("lib" :: target :: stem :: suffix :: loads))
          (#libs spec)
  in
    {deps_output_key =
       HolbuildHash.string_sha256
         (KV.render ("holbuild-remote-deps-output-v1" :: theory_lines @ library_lines @ lib_lines)),
     skipped = map load_id (skipped_preloads skip_loaded root spec)}
  end

(* The context omits preloads skipped by HOL. *)
fun early_cutoff_of (spec : WorkerInputs.action_spec) ({deps_output_key, skipped} : cone_cutoff) : early_cutoff =
  let
    (* Empty lines and a trailing newline are part of the self key. *)
    val text_lines = String.fields (fn c => c = #"\n") (#action_text spec)
    val self_key =
      HolbuildHash.string_sha256
        (KV.join ("holbuild-remote-self-input-v1" :: map unkeyed_dep_line text_lines))
    val empty_set = Binaryset.empty String.compare
    val skipped_loads = Binaryset.addList (empty_set, skipped)
    val skipped = List.filter (fn load => Binaryset.member (skipped_loads, load_id load)) (#loads spec)
    fun collect (Base.LoadTheory name, (stems, lines)) = (stems, Binaryset.add (lines, "dep=HOL:" ^ name))
      | collect (Base.LoadLibrary name, (stems, lines)) = (stems, Binaryset.add (lines, "dep=HOLLIB:" ^ name))
      | collect (Base.LoadObject stem, (stems, lines)) = (Binaryset.add (stems, stem), lines)
    val (skipped_stems, hol_lines) = List.foldl collect (empty_set, empty_set) skipped
    fun add_target (stem, target, lines) =
      if Binaryset.member (skipped_stems, stem) then Binaryset.add (lines, "dep=" ^ target) else lines
    val skipped_lines =
      if Binaryset.isEmpty skipped_stems then hol_lines
      else List.foldl (fn ({stem, target, ...}, lines) => add_target (stem, target, lines))
             (List.foldl (fn ({stem, target, ...}, lines) => add_target (stem, target, lines))
                         hol_lines (#deps spec)) (#libs spec)
    val dep_lines =
      List.filter (fn line => not (Binaryset.member (skipped_lines, line)))
        (map unkeyed_dep_line (List.filter (String.isPrefix "dep=") text_lines))
  in
    {pair_key =
       HolbuildHash.string_sha256
         (KV.render [early_cutoff_header, "self=" ^ self_key, "deps-output=" ^ deps_output_key]),
     deps_output_key = deps_output_key,
     deps_key =
       HolbuildHash.string_sha256
         (KV.render
            (["holbuild-remote-dependency-context-v2",
              "toolchain=" ^ WorkerInputs.action_text_value spec "toolchain",
              "deps-output=" ^ deps_output_key] @ dep_lines)),
     loads = List.filter (fn load => not (Binaryset.member (skipped_loads, load_id load))) (#loads spec)}
  end

fun no_early_cutoff e = (Base.warn ("no early cutoff: " ^ General.exnMessage e); NONE)
fun spec_cone_cutoff args root spec = SOME (cone_cutoff args root spec) handle e => no_early_cutoff e
fun known_early_cutoff spec cone = SOME (early_cutoff_of spec cone) handle e => no_early_cutoff e
fun spec_early_cutoff_with args root spec : early_cutoff option =
  Option.mapPartial (known_early_cutoff spec) (spec_cone_cutoff args root spec)

(* Use a separate path so a rollback cannot read or overwrite v3 records. *)
val cone_record_header = "holbuild-cone-record-v3"

(* In the action locks' shards, whose GC drops stale ones. *)
fun cone_record_path cache root tc bundle =
  let
    val hash = HolbuildHash.string_sha256
      (KV.render [cone_record_header, "deps=" ^ bundle, "root=" ^ root, "toolchain=" ^ Base.exact_toolchain_key tc])
  in
    Path.concat (Path.concat (HolbuildCache.action_locks_dir cache, String.substring (hash, 0, 2)), "cone-" ^ hash)
  end

fun parse_cone_record text : {fence : HolbuildCacheBackend.manifest_fence, cone : cone_cutoff} option =
  case KV.lines text of
      header :: recorded :: epoch :: sequence :: output :: skips =>
        if header <> cone_record_header then NONE
        else
          (case (KV.value "generation" recorded, KV.value "epoch" epoch,
                 KV.value "ordinal" sequence, KV.value "deps-output" output) of
               (SOME generation, SOME epoch, SOME ordinal_text, SOME key) =>
                 (case IntInf.fromString ordinal_text of
                      SOME ordinal =>
                        let val skipped = KV.values "skip" skips
                        in
                          if ordinal <= 0 orelse IntInf.toString ordinal <> ordinal_text orelse
                             length skipped <> length skips then NONE
                          else SOME {fence = {epoch = epoch, ordinal = ordinal, generation = generation},
                                     cone = {deps_output_key = key, skipped = skipped}}
                        end
                    | _ => NONE)
             | _ => NONE)
    | _ => NONE

fun save_cone_record path ({epoch, ordinal, generation} : HolbuildCacheBackend.manifest_fence)
    ({deps_output_key, skipped} : cone_cutoff) =
  ((HolbuildFileUtil.ensure_parent path;
    HolbuildFileUtil.write_text_atomic path
      (KV.render ([cone_record_header, "generation=" ^ generation, "epoch=" ^ epoch,
                   "ordinal=" ^ IntInf.toString ordinal, "deps-output=" ^ deps_output_key] @
                  map (fn load => "skip=" ^ load) skipped));
    true)
   handle e as IO.Io _ => (Base.warn ("cone record not written: " ^ General.exnMessage e); false)
        | e as OS.SysErr _ => (Base.warn ("cone record not written: " ^ General.exnMessage e); false))

datatype cone_record =
    ConeRecorded of HolbuildCacheBackend.manifest_fence * cone_cutoff
  | ConeStale of string | ConeUnsettled | ConeAbsent

local
fun read_cone cache path intersects start =
  let
    open HolbuildCacheBackend
    val stored = parse_cone_record (Base.read_text path) handle IO.Io _ => NONE
    val anchor = case start of SOME _ => start | NONE => Option.map #fence stored
    val checked = HolbuildCache.check_manifest_fence cache anchor intersects
    val record =
      case (checked, stored, anchor) of
          (ManifestsBusy, _, _) => ConeUnsettled
        | (ManifestUnfenced reason, _, SOME _) => ConeStale reason
        | (ManifestFenced {refusal = SOME reason, ...}, _, _) => ConeStale reason
        | (ManifestFenced {fence, refusal = NONE}, SOME {fence = old, cone}, _) =>
            (if not (isSome start) andalso fence <> old then ignore (save_cone_record path fence cone) else ();
             ConeRecorded (fence, cone))
        | _ => ConeAbsent
  in {record = record, checked = checked, stored = Option.map #fence stored} end
in

fun read_cone_record cache path intersects = read_cone cache path intersects NONE

fun read_edit_cone_record cache path intersects start check_cancelled =
  let
    val deadline = Time.+ (Time.now (), Time.fromMilliseconds 200)
    fun read () =
      let
        val _ = check_cancelled ()
        val result = read_cone cache path intersects start
      in
        case #record result of
            ConeUnsettled =>
              if Time.>= (Time.now (), deadline) then result
              else (OS.Process.sleep (Time.fromMilliseconds 5); read ())
          | _ => result
      end
  in read () end

end

fun when_cone_record_writable
    {enabled, path, fence, cone, light : WorkerInputs.light_hydration option,
     disk_manifest, base_loaded, mark, note_hints} write =
  let fun flag name = mark (name, 1)
  in case (path, fence, cone, light) of
      (SOME path, SOME fence, SOME cone, SOME {hints, ...}) =>
        if disk_manifest then flag "conewdisk"
        else
          let val entries = hints ()
              val count = Binarymap.numItems entries
          in
            if count <> 0 then
              (flag "conewhints"; mark ("conewhintn", LargeInt.fromInt count); note_hints entries)
            else if not base_loaded then flag "conewbase"
            else write path fence cone
          end
    | _ =>
        (if enabled then () else flag "conewoff";
         if isSome cone then () else flag "conewnocone";
         if isSome light then () else flag "conewnolight")
  end

datatype cone_write = ConeWritten of HolbuildCacheBackend.manifest_fence | ConeWriteRefused of string

fun write_cone_record cache path start intersects cone =
  case HolbuildCache.check_manifest_fence cache (SOME start) intersects of
      HolbuildCacheBackend.ManifestFenced {fence, refusal = NONE} =>
        if save_cone_record path fence cone then ConeWritten fence else ConeWriteRefused "record-io"
    | HolbuildCacheBackend.ManifestFenced {refusal = SOME reason, ...} => ConeWriteRefused reason
    | HolbuildCacheBackend.ManifestUnfenced reason => ConeWriteRefused reason
    | HolbuildCacheBackend.ManifestsBusy => ConeWriteRefused "busy"

fun forget_cone_record cache path =
  HolbuildCache.with_manifest_mutation cache
    {cause = HolbuildCacheBackend.Forget, entry = HolbuildCacheBackend.Reset} (fn () => Base.remove_file path)

fun dep_hashes_with dat file stem : dep_hashes =
  {dat = dat (stem ^ ".dat"), files = map (fn suffix => file (stem ^ suffix)) Resident.hashed_suffixes}

(* From the first of SNAPSHOTS to record a dependency (a light hydrate's
   records come before the action root's, which may still describe an
   earlier copy); one none records is hashed. *)
fun resident_hashes root snapshots stem : dep_hashes =
  case HolbuildStatus.first_some (fn find => find stem) snapshots : Resident.theory option of
      SOME {dat_hash, hashes = hashes as [_, _, _, _], ...} => {dat = dat_hash, files = hashes}
    | _ => dep_hashes_with Storage.hol_dat_hash (Base.dependency_file_hash root) stem

fun same_resident_outputs root (spec : WorkerInputs.action_spec) initial installed =
  let
    fun hashes (SOME {dat_hash, hashes = [sig_hash, sml_hash, ui_hash, uo_hash], ...} : Resident.theory option) =
          SOME (dat_hash, sig_hash, sml_hash, ui_hash, uo_hash)
      | hashes _ = NONE
    fun same {stem, target = _, key = _} =
      let val path = Base.in_root root stem
      in
        case hashes (HolbuildStatus.first_some (fn find => find path) initial) of
            SOME original => hashes (installed path) = SOME original
          | NONE => false
      end
  in
    List.all same (#deps spec)
  end

fun output_identities root (spec : WorkerInputs.action_spec) =
  let
    val key = #input_key spec
    val data = #data_path (#outputs spec)
    val manifest = WorkerInputs.local_entry_manifest key
    val {sig_hash, sml_hash, extra_hashes, parents, mldeps, ...} =
      TheoryCache.cache_manifest_blobs_from_lines key (TheoryCache.cache_manifest_lines manifest)
    val resolver = WorkerInputs.spec_resolver (WorkerInputs.theory_spec_deps spec)
    val {ui, uo} = WorkerInputs.theory_interfaces root resolver (Base.drop_suffix ".dat" data)
                    {parents = parents, mldeps = mldeps}
    val hash = Base.load_manifest_hash root NONE o Base.manifest_text
    val field = HolbuildStatus.json_string_field
  in
    "{" ^ String.concatWith ","
      [field "dat_digest" (Storage.hol_dat_hash (Base.in_root root data)),
       field "sig_sha256" sig_hash, field "sml_sha256" sml_hash,
       field "ui_sha256" (hash ui), field "uo_sha256" (hash uo),
       HolbuildStatus.json_object_field "extras" (map (fn (path, sha) => field (HolbuildStatus.json_escape path) sha) extra_hashes)] ^ "}"
  end

fun earlier_build_key (spec : WorkerInputs.action_spec) text =
  case KV.lines text of
      [header, line] =>
        if header <> early_cutoff_header then NONE
        else
          Option.mapPartial (fn key => if WorkerInputs.sha256_text key andalso key <> #input_key spec then SOME key else NONE)
                            (KV.value "input-key" line)
    | _ => NONE

fun reuse_earlier_build known remote root (spec : WorkerInputs.action_spec) {alias} entry =
  case Option.mapPartial (earlier_build_key spec) entry of
      NONE => false
    | SOME old_key =>
        let
          val cache = HolbuildCache.cache_root ()
          val new_key = #input_key spec
          val data_path = #data_path (#outputs spec)
          val {manifest_text, ...} =
            WorkerInputs.restore_spec_theory remote root (WorkerInputs.spec_resolver (WorkerInputs.theory_spec_deps spec))
              {key = old_key, subject = #package spec ^ ":" ^ #logical spec,
               stem = Base.drop_suffix ".dat" data_path, extra_outputs = SOME (#extra_outputs spec),
               requested_timeout = #tactic_timeout spec}
        in
          WorkerInputs.spec_parent_hashes_match known root (WorkerInputs.theory_spec_deps spec) (Base.in_root root data_path) andalso
          (* Without ALIAS (a check-only action, which needs only the
             verdict, or one whose dependencies aren't installed yet), no
             entry is written. *)
          (not alias orelse
           HolbuildCache.with_action_publish_lock_wait cache new_key (fn () =>
             (TheoryCache.alias_theory_cache cache {old_key = old_key, new_key = new_key, manifest = manifest_text};
              HolbuildStatus.message_stderr
                ("holbuild: early cutoff: " ^ #package spec ^ ":" ^ #logical spec ^
                 " reuses the build of " ^ old_key ^ "\n");
              true)))
        end
  handle e => (Base.warn ("early cutoff failed, building: " ^ General.exnMessage e); false)

fun cutoff_context (spec : WorkerInputs.action_spec) (cutoff : early_cutoff option) =
  case cutoff of
      SOME {deps_key, loads, ...} => {deps_key = deps_key, loads = loads}
    | NONE => {deps_key = #deps_key spec, loads = #loads spec}

fun publish_early_cutoff remote pair_key input_key =
  case HolbuildRemoteCache.publish_action remote
         {key = pair_key, text = KV.render [early_cutoff_header, "input-key=" ^ input_key]} of
      HolbuildCacheBackend.Published => ()
    | HolbuildCacheBackend.AlreadyPresent => ()
    | _ => Base.warn "could not publish the early cutoff entry"
  handle HolbuildRemoteCache.Unavailable msg => Base.warn ("could not publish the early cutoff entry: " ^ msg)

datatype bound_theory = ToolchainTheory of string | ProjectTheory of {target : string, key : string}
datatype startup = BaseStart | DepsStart of {theory : bound_theory, load_target : bool}

fun bound_theory text =
  case String.fields (fn c => c = #"@") text of
      [name, key] =>
        if WorkerInputs.sha256_text key then ProjectTheory {target = name, key = key}
        else WorkerInputs.reject_spec ("run theory " ^ name ^ " has a malformed key")
    | [name] =>
        if String.isPrefix "HOL:" name then ToolchainTheory (String.extract (name, size "HOL:", NONE))
        else WorkerInputs.reject_spec ("run theory " ^ name ^ " has no key")
    | _ => WorkerInputs.reject_spec ("invalid run theory " ^ text)

fun startup_load text =
  if String.isPrefix "object@" text then Base.LoadObject (String.extract (text, size "object@", NONE))
  else if String.isPrefix "hol@" text then Base.LoadLibrary (String.extract (text, size "hol@", NONE))
  else WorkerInputs.reject_spec ("invalid startup load " ^ text)

type run_spec =
  {version : string, runtime : string,
   toolchain : {git : string, rev : string, kernel : string},
   run_key : string, toolchain_exact : string option,
   context : string,  (* <package>:<logical>, or HOL:<logical> for the toolchain's *)
   context_theory : {target : string, stem : string, key : string} option,
   deps : WorkerInputs.spec_deps,
   context_scripts : WorkerInputs.spec_file list, inputs : WorkerInputs.spec_file list,
   script : {sha256 : string, size : string},
   supports : WorkerInputs.spec_file list, run_inputs : HolbuildRunInputs.t list,
   run_loads : string list, outputs : string list, timeout : int option, streams : bool,
   staged : bound_theory list, targets : bound_theory list,
   startup : startup option, startup_loads : Base.theory_load list,
   check_cwd : string option, run_text : string}

fun parse_run_spec text : run_spec =
  let
    val (lines, run_text) = WorkerInputs.spec_lines "run-text" RemoteClient.run_spec_header "a run spec" text
    val values = ref ([] : (string * string) list)
    val toolchain = ref NONE
    val context = ref NONE
    val script = ref NONE
    val timeout = ref NONE
    val streams = ref NONE
    val libraries = ref []
    val deps = ref []
    val libs = ref []
    val orders = ref []
    val context_scripts = ref []
    val inputs = ref []
    val supports = ref []
    val run_loads = ref []
    val outputs = ref []
    fun push r x = r := x :: !r
    fun set r what x =
      case !r of
          NONE => r := SOME x
        | SOME _ => WorkerInputs.reject_spec ("spec has more than one " ^ what)
    fun file path sha256 size = {path = path, sha256 = sha256, size = size}
    fun line text =
      case String.tokens (fn c => c = #" ") text of
          "toolchain" :: fields => set toolchain "toolchain" (WorkerInputs.spec_toolchain fields)
        | ["context", name] => set context "context" (name, NONE)
        | ["context", name, stem, key] => set context "context" (name, SOME {target = name, stem = stem, key = key})
        | ["file", "library", path, sha256, size] => push libraries (file path sha256 size)
        | ["dep", "theory", t, stem, key] => push deps {target = t, stem = stem, key = key}
        | "lib" :: t :: stem :: suffix :: lib_loads =>
            push libs {target = t, stem = stem, suffix = suffix, loads = lib_loads}
        | ["order", t, tier, package, dir] => push orders (WorkerInputs.spec_load_order t (tier, package, dir))
        (* The context theory's own preload: the script loads the context. *)
        | ["load", kind, _] =>
            if List.exists (fn k => k = kind) ["theory", "library", "object"] then ()
            else WorkerInputs.reject_spec ("unknown spec line: " ^ text)
        | ["file", "context-script", path, sha256, size] => push context_scripts (file path sha256 size)
        | ["file", "input", path, sha256, size] => push inputs (file path sha256 size)
        | ["script", sha256, size] => set script "script" {sha256 = sha256, size = size}
        | ["file", "support", path, sha256, size] => push supports (file path sha256 size)
        | ["run-load", name] => push run_loads name
        | ["output", name] => push outputs name
        | ["option", option] =>
            (case WorkerInputs.spec_key_value option of
                 ("timeout", seconds) =>
                   (case Int.fromString seconds of
                        SOME n =>
                          if n > 0 andalso Int.toString n = seconds then set timeout "timeout" n
                          else WorkerInputs.reject_spec ("malformed option timeout: " ^ seconds)
                      | NONE => WorkerInputs.reject_spec ("malformed option timeout: " ^ seconds))
               | ("streams", "true") => set streams "streams" true
               | _ => WorkerInputs.reject_spec ("unknown spec option: " ^ option))
        | [single] => push values (WorkerInputs.spec_key_value single)
        | _ => WorkerInputs.reject_spec ("unknown spec line: " ^ text)
    val _ = List.app line lines
    fun value key =
      case List.find (fn (k, _) => k = key) (!values) of
          SOME (_, v) => v
        | NONE => WorkerInputs.reject_spec ("spec has no " ^ key)
    val (context, context_theory) =
      case !context of SOME c => c | NONE => WorkerInputs.reject_spec "spec has no context"
    val text_values = WorkerInputs.text_values run_text
    val toolchain_exact =
      case text_values "toolchain-exact=" of
          [] => NONE
        | [key] => if WorkerInputs.sha256_text key then SOME key
                   else WorkerInputs.reject_spec "the run text has a malformed toolchain-exact SHA-256"
        | _ => WorkerInputs.reject_spec "the run text has more than one toolchain-exact"
    val startup =
      case text_values "start=" of
          [] => NONE
        | ["base"] => SOME BaseStart
        | [line] =>
            let
              fun deps prefix load_target =
                SOME (DepsStart {theory = bound_theory (String.extract (line, size prefix, NONE)), load_target = load_target})
            in
              if String.isPrefix "deps-target@" line then deps "deps-target@" true
              else if String.isPrefix "deps@" line then deps "deps@" false
              else WorkerInputs.reject_spec ("invalid run startup " ^ line)
            end
        | _ => WorkerInputs.reject_spec "more than one run startup"
    val check_cwd =
      case text_values "check-cwd=" of
          [] => NONE
        | [path] => SOME path
        | _ => WorkerInputs.reject_spec "more than one check working directory"
  in
    {version = value "holbuild-version", runtime = value "holbuild-runtime",
     toolchain = (case !toolchain of SOME t => t | NONE => WorkerInputs.reject_spec "spec has no toolchain"),
     run_key = value "run-key", toolchain_exact = toolchain_exact, context = context, context_theory = context_theory,
     deps = {libraries = rev (!libraries), deps = rev (!deps), libs = rev (!libs), orders = rev (!orders)},
     context_scripts = rev (!context_scripts), inputs = rev (!inputs),
     script = (case !script of SOME s => s | NONE => WorkerInputs.reject_spec "spec has no script"),
     supports = rev (!supports), run_loads = rev (!run_loads), outputs = rev (!outputs),
     timeout = !timeout, streams = Option.getOpt (!streams, false),
     run_inputs = map HolbuildRunInputs.parse (text_values "run-input=")
       handle HolbuildRunInputs.Error msg => WorkerInputs.reject_spec msg,
     staged = map bound_theory (text_values "stage="), targets = map bound_theory (text_values "target="),
     startup = startup, startup_loads = map startup_load (text_values "start-load="),
     check_cwd = check_cwd, run_text = run_text}
  end

val run_script_name = "holbuild-run-script.sml"

fun run_text_value (spec : run_spec) key =
  case WorkerInputs.text_values (#run_text spec) (key ^ "=") of
      [value] => value
    | _ => WorkerInputs.reject_spec ("the run text has no single " ^ key ^ " line")

fun run_load_lib (spec : run_spec) name suffix =
  List.find (fn lib => #target lib = name andalso #suffix lib = suffix) (#libs (#deps spec))

fun run_deps (spec : run_spec) =
  List.foldl (fn (dep, by_name) => Binarymap.insert (by_name, #target dep, dep))
    (Binarymap.mkDict String.compare) (#deps (#deps spec))

fun theory_for deps target =
  case Binarymap.peek (deps, target) of
      SOME theory => theory
    | NONE => WorkerInputs.reject_spec ("run names a theory absent from its dependencies: " ^ target)

fun verify_run_spec (spec : run_spec) =
  let
    fun check ok msg = if ok then () else WorkerInputs.reject_spec msg
    val text_values = WorkerInputs.text_values (#run_text spec)
    val single = run_text_value spec
    val {libraries, deps, libs, ...} = #deps spec
    val theory_deps = run_deps spec
    fun valid_output name = (ignore (RemoteClient.output_name name); true) handle Base.Error _ => false
    fun run_load_ok name =
      if String.isPrefix "HOLLIB:" name then
        size name > size "HOLLIB:" andalso not (CharVector.exists (fn c => c = #"/") name)
      else Option.isSome (Binarymap.peek (theory_deps, name)) orelse
           Option.isSome (run_load_lib spec name ".uo")
    (* A run-load and its load= line, as run-action writes them: HOLLIB:x and
       hol:x as x, any other pkg:x as pkg:x@<its input key>. *)
    fun run_load_matches (name, value) =
      case Binarymap.peek (theory_deps, name) of
          SOME {key, ...} => value = name ^ "@" ^ key
        | NONE =>
            case String.fields (fn c => c = #":") name of
                ["HOLLIB", x] => value = x
              | ["hol", x] => value = x
              | [_, _] =>
                  String.isPrefix (name ^ "@") value andalso
                  WorkerInputs.sha256_text (String.extract (value, size name + 1, NONE))
              | _ => false
    fun verify_theory (ProjectTheory {target, key}) =
          check (#key (theory_for theory_deps target) = key)
            ("the run text does not match the key of " ^ target)
      | verify_theory (ToolchainTheory name) =
          check (RemoteClient.theory_logical_name name andalso
                 not (CharVector.exists (fn c => c = #"/") name))
            ("invalid staged HOL theory " ^ name)
    val load_stems = Binaryset.addList (Binaryset.empty String.compare, map #stem deps @ map #stem libs)
    fun verify_start_load (Base.LoadObject stem) =
          check (Binaryset.member (load_stems, stem)) ("startup load has no object in the spec: " ^ stem)
      | verify_start_load load =
          check (not (CharVector.exists (fn c => c = #"/") (Base.load_name load))) "startup HOL load has a path"
    val staged = #staged spec
    val omitted = text_values "stage-omitted="
    val support_paths = map #path (#supports spec)
    val input_paths = map #path (#inputs spec)
    fun source_path allow_package_root path =
      path = Base.normalize_path path andalso
      case String.fields (fn c => c = #"/") path of
          ".holbuild" :: "action-src" :: pkg :: relative =>
            pkg <> "" andalso (allow_package_root orelse not (null relative))
        | _ => false
    fun check_file ({path, sha256, ...} : WorkerInputs.spec_file, seen) =
      case Binarymap.peek (seen, path) of
          NONE => Binarymap.insert (seen, path, sha256)
        | SOME previous =>
            if previous = sha256 then seen
            else WorkerInputs.reject_spec ("conflicting files at " ^ path)
  in
    check (List.all (source_path false) input_paths) "an input is not a canonical action-src path";
    check (length (Base.unique_strings input_paths) = length input_paths) "duplicate input paths";
    ignore (List.foldl check_file (Binarymap.mkDict String.compare)
              (libraries @ #context_scripts spec @ #inputs spec));
    check (#version spec = HolbuildVersion.version)
      ("spec is for holbuild " ^ #version spec ^ ", this is " ^ HolbuildVersion.version);
    check (#runtime spec = HolbuildBuildExecProofSetup.runtime_identity ()) "spec is for different holbuild runtime sources";
    check (#kernel (#toolchain spec) = "stdknl") "spec is for a tracing kernel";
    check (HolbuildToolchain.hash_text (#run_text spec) = #run_key spec) "the run text does not hash to run-key";
    check (String.isPrefix "holbuild-run-v1\n" (#run_text spec)) "the run text is not a holbuild-run-v1 text";
    check (single "context" =
             (case #context_theory spec of
                  SOME {key, ...} => #context spec ^ "@" ^ key
                | NONE => #context spec))
      "the run text names another context";
    (case #context_theory spec of
         SOME {key, ...} => check (WorkerInputs.sha256_text key) "the context's key is not a SHA-256"
       | NONE => check (String.isPrefix "HOL:" (#context spec)) "a toolchain context has no HOL: name");
    check (single "script" = #sha256 (#script spec)) "the script's SHA-256 does not match the run text";
    check (Storage.sort_strings (text_values "support=") =
           Storage.sort_strings (map (fn {path, sha256, ...} => path ^ "@" ^ sha256) (#supports spec)))
      "the support files do not match the run text";
    check ((null staged andalso null omitted) orelse #context spec = "HOL:boolTheory")
      "staged runs require the HOL:boolTheory context";
    List.app verify_theory staged;
    (case #startup spec of
         NONE =>
           check (null (#targets spec) andalso null (#startup_loads spec) andalso
                  null (text_values "run-runtime=") andalso not (isSome (#check_cwd spec)) andalso
                  null (text_values "check-input="))
             "fingerprint inputs have no startup case"
       | SOME start =>
           (check (not (null (#targets spec))) "fingerprint run has no targets";
            check (single "run-runtime" = HolbuildToolchain.run_runtime_hash ()) "run prelude runtime files differ";
            check (isSome (#check_cwd spec) = not (null (#run_loads spec)) andalso
                   Option.getOpt (Option.map (source_path true) (#check_cwd spec), true))
              "configured check loads need a canonical action-src working directory";
            check (Storage.sort_strings (text_values "check-input=") =
                   Storage.sort_strings (map (fn {path, sha256, ...} => path ^ "@" ^ sha256) (#inputs spec)))
              "the check inputs do not match the run text";
            List.app verify_theory (#targets spec);
            case start of
                BaseStart => check (null (#startup_loads spec)) "base startup has ancestor loads"
              | DepsStart {theory = theory as ProjectTheory _, ...} =>
                  (verify_theory theory; List.app verify_start_load (#startup_loads spec))
              | DepsStart _ => WorkerInputs.reject_spec "a checkpoint startup needs a project theory"));
    check (text_values "streams=" = (if #streams spec then ["true"] else []))
      "the streams option does not match the run text";
    check ((#streams spec = null (#outputs spec)) andalso List.all valid_output (#outputs spec) andalso
           length (Base.unique_strings (#outputs spec)) = length (#outputs spec))
      "the outputs are not distinct names a script can write";
    check (Storage.sort_strings (text_values "output=") = Storage.sort_strings (#outputs spec))
      "the outputs do not match the run text";
    check (List.all (WorkerInputs.sha256_text o #key) deps) "a dependency's key is not a SHA-256";
    (* File hashes name blobs in the cache, so they must not be paths. *)
    check (WorkerInputs.sha256_text (#sha256 (#script spec)) andalso
           List.all (WorkerInputs.sha256_text o #sha256) (libraries @ #context_scripts spec @ #inputs spec @ #supports spec))
      "a file's SHA-256 is malformed";
    check (List.all (fn {suffix, ...} => suffix = ".ui" orelse suffix = ".uo") libs)
      "a library manifest is neither .ui nor .uo";
    check (List.all run_load_ok (#run_loads spec)) "a run-load names no library of the spec";
    check (ListPair.allEq run_load_matches (#run_loads spec, text_values "load="))
      "the run-loads do not match the run text";
    check (not (List.exists (fn path => Base.normalize_path path = run_script_name) support_paths))
      ("a support file is named " ^ run_script_name);
    List.app (fn path => check (not (WorkerInputs.escapes path)) ("path " ^ path ^ " leaves the action root"))
      (map (#1 o WorkerInputs.target_name o #target) (deps @ (case #context_theory spec of SOME t => [t] | NONE => [])) @
       map (#1 o WorkerInputs.target_name o #target) libs @
       map #path (libraries @ #context_scripts spec @ #inputs spec) @ support_paths @
       map #stem deps @ map #stem libs @
       (case #context_theory spec of SOME {stem, ...} => [stem] | NONE => []) @
       List.filter (CharVector.exists (fn c => c = #"/")) (List.concat (map #loads libs)))
  end

(* The script of a toolchain theory, beside its objects in HOL's source
   tree, or "" if there is none. *)
fun toolchain_theory_script holdir theory =
  let
    val objects = Path.dir (FS.realPath (Path.concat (Path.concat (holdir, "sigobj"), theory ^ ".uo")))
    val dir =
      if Path.file objects = "objs" andalso Path.file (Path.dir objects) = ".hol" then Path.dir (Path.dir objects)
      else objects
    val script = Path.concat (dir, Base.drop_suffix "Theory" theory ^ "Script.sml")
  in
    if Storage.file_exists script then script else ""
  end
  handle OS.SysErr _ => ""

fun require_exact_toolchain tc NONE = ()
  | require_exact_toolchain tc (SOME expected) =
      let val actual = Base.exact_toolchain_key tc in
        if actual = expected then ()
        else WorkerInputs.reject_spec ("run requires exact HOL toolchain " ^ expected ^ ", worker has " ^ actual)
      end

fun execute_run hol_phase check_cancelled hydrate remote root tc (spec : run_spec) log
    {fetch_input, output_dir, chain, token, record_usage, on_streams, on_outputs} =
  let
    val src = Base.in_root root ".holbuild/run-src"
    val scratch = Base.in_root root ".holbuild/run-scratch"
    val script = Path.concat (src, run_script_name)
    val (cwd, script_arg) =
      case #check_cwd spec of
          SOME path => (Base.in_root root path, script)
        | NONE => (src, run_script_name)
    val input_dir = Base.in_root root ".holbuild/run-inputs"
    val run_inputs = #run_inputs spec
    val files =
      {hash = #sha256 (#script spec), dst = script} ::
      map (fn {path, sha256, ...} => {hash = sha256, dst = Path.concat (src, path)}) (#supports spec) @
      map (fn {path, sha256, ...} => {hash = sha256, dst = Base.in_root root path}) (#context_scripts spec @ #inputs spec)
    val {libraries, deps, libs, orders} = #deps spec
    val deps = {libraries = libraries, libs = libs, orders = orders,
                deps = deps @ (case (#context_theory spec, chain) of (SOME theory, []) => [theory] | _ => [])}
    val resident = Resident.empty ()
    val _ = check_cancelled ()
    val _ = hydrate root resident files deps
    val _ = WorkerInputs.stage_run_inputs check_cancelled remote fetch_input
      (ListPair.mapEq (fn (i, input) => (input, Path.concat (input_dir, Int.toString (i + 1))))
        (List.tabulate (length run_inputs, fn i => i), run_inputs))
      handle HolbuildRunInputs.Error msg => raise WorkerInputs.action_failed (WorkerInputs.InputMissing []) msg
    val _ = check_cancelled ()
    val theory_deps = run_deps spec
    fun theory_stem target = Base.in_root root (#stem (theory_for theory_deps target))
    fun verify_hydrated (ProjectTheory {target, key}) =
          if Option.map #key (Resident.theory resident (theory_stem target)) = SOME key then ()
          else raise WorkerInputs.ActionFailed (WorkerInputs.InputMissing ["theory " ^ key],
                   "the run did not hydrate " ^ target ^ " at " ^ key)
      | verify_hydrated (ToolchainTheory name) =
          if RemoteClient.sigobj_has (#holdir tc) name then ()
          else raise WorkerInputs.ActionFailed (WorkerInputs.ToolchainFailure, "toolchain has no theory " ^ name)
    val _ = List.app verify_hydrated (#staged spec @ #targets spec)
    val _ = (Base.ensure_dir cwd; Base.ensure_dir output_dir; Base.ensure_dir scratch)
    fun load name =
      if String.isPrefix "HOLLIB:" name then String.extract (name, size "HOLLIB:", NONE)
      else
        case Binarymap.peek (theory_deps, name) of
            SOME {stem, ...} => Base.in_root root stem
          | NONE =>
              let
                val {stem, ...} = valOf (run_load_lib spec name ".uo")
                val obj = Base.in_root root stem
              in
                case run_load_lib spec name ".ui" of
                    SOME {stem = interface, ...} =>
                      if interface = stem then obj
                      else
                        let
                          val (pkg, thy) = WorkerInputs.target_name name
                          val combined = Base.in_root root (".holbuild/run-loads/" ^ pkg ^ "/" ^ thy)
                          fun place suffix from =
                            (Base.link_or_copy_file (Base.in_root root from) (combined ^ suffix);
                             Base.place_root_object (combined ^ suffix))
                        in
                          Base.ensure_parent combined;
                          place ".ui" (interface ^ ".ui");
                          place ".uo" (stem ^ ".uo");
                          combined
                        end
                  | NONE => obj
              end
    val checkpoint = case #startup spec of SOME (DepsStart _) => true | _ => false
    val from_loads =
      case #startup spec of
          SOME (DepsStart {theory = ProjectTheory {target, ...}, load_target = true}) => [theory_stem target]
        | _ => []
    val prelude = Base.in_root root ".holbuild/run-prelude.sml"
    val replay_log = Base.in_root root ".holbuild/run-ancestor-replay.log"
    val ancestor_replay =
      case #startup_loads spec of
          [] => NONE
        | loads => SOME {log = replay_log,
                         loads = map (fn Base.LoadObject stem => Base.in_root root stem | load => Base.load_name load)
                                     loads}
    val prelude_lines =
      if null chain then (if checkpoint then Base.child_policy_reset_lines else [])
      else ("val _ = PolyML.SaveState.loadHierarchy " ^ HolbuildToolchain.sml_list chain ^ ";") ::
           Base.child_policy_reset_lines
    val _ =
      HolbuildToolchain.write_run_prelude prelude
        {prelude_lines = prelude_lines,
         load_dirs = HolbuildToolchain.load_path_dirs_under (Base.in_root root ".holbuild"),
         ancestor_replay = ancestor_replay, from_loads = from_loads, loads = map load (#run_loads spec)}
    (* The first context script is the project context's source. *)
    val (context_key, source) =
      case (#context_theory spec, #context_scripts spec) of
          (SOME {key, ...}, {path, ...} :: _) => (key, Base.in_root root path)
        | (SOME {key, ...}, []) => (key, "")
        | (NONE, _) =>
            (run_text_value spec "toolchain",
             toolchain_theory_script (#holdir tc) (#2 (WorkerInputs.target_name (#context spec))))
    val env =
      ["HOLBUILD_RUN_ROOT=" ^ root,
       "HOLBUILD_RUN_CONTEXT=" ^ #context spec,
       "HOLBUILD_RUN_CONTEXT_KEY=" ^ context_key,
       "HOLBUILD_RUN_SOURCE=" ^ source,
       "HOLBUILD_RUN_OUTPUT_DIR=" ^ output_dir,
       "HOLBUILD_RUN_SCRATCH=" ^ scratch] @
      (if null run_inputs then [] else ["HOLBUILD_RUN_INPUT_DIR=" ^ input_dir])
    val argv =
      HolbuildToolchain.hol_subcommand_argv tc "run" @
      ["--noconfig", "--holstate", HolbuildToolchain.base_state tc, prelude, script_arg]
    val stdout = Base.in_root root ".holbuild/run-stdout"
    val streams = #streams spec
    val oom_score = SOME TheoryCache.theory_child_oom_score
    val oom_before = Diagnostics.cgroup_oom_kills ()
    val _ = check_cancelled ()
    val outcome =
      hol_phase (fn () =>
        if streams orelse isSome (#startup spec) orelse isSome token then
          Option.map (fn {status, cpu_ms, peak_mb} =>
                         (record_usage {cpu_ms = cpu_ms, peak_mb = peak_mb}; status))
            (HolbuildToolchain.run_tracked_in_dir_checked token oom_score cwd env argv
              {stdout = if streams then stdout else log, stderr = if streams then SOME log else NONE,
               status_file = Base.in_root root ".holbuild/run-status",
               timeout = Option.map (Time.fromSeconds o LargeInt.fromInt) (#timeout spec)})
        else
          let
            val argv = "env" :: env @ argv
            val {status, timed_out} =
              case #timeout spec of
                  SOME seconds => HolbuildToolchain.run_in_dir_to_file_until oom_score src argv log
                                    (Time.fromSeconds (LargeInt.fromInt seconds))
                | NONE => {status = HolbuildToolchain.run_scored_in_dir_to_file oom_score src argv log,
                           timed_out = false}
          in
            if timed_out then NONE
            else case TheoryCache.death_signal status of
                     SOME signal => SOME (Posix.Process.W_SIGNALED signal)
                   | NONE => SOME (Posix.Process.fromStatus status)
          end)
      handle HolbuildToolchain.Error msg => raise WorkerInputs.action_failed WorkerInputs.InternalFailure msg
    val _ = check_cancelled ()
    fun publish_streams status =
      if streams then on_streams status {stdout = stdout, stderr = log} else ()
    fun script_failed status =
        let
          val signal = case status of Posix.Process.W_SIGNALED s => SOME s | _ => NONE
          val replay_failed = Storage.file_exists replay_log
          val logs = (if #streams spec then [log, stdout] else [log]) @
                       (if replay_failed then [replay_log] else [])
          val details = TheoryCache.exit_detail_for status signal
                          (fn () => List.all (fn path => Storage.file_size path = 0) logs)
          val msg = String.concatWith "\n" ("the script failed" :: details)
          val failure =
            case Diagnostics.classify_run_failure_with_logs (true, signal) root logs oom_before msg of
                (WorkerInputs.ProofFailure, msg) =>
                  if replay_failed then (WorkerInputs.InternalFailure, "checkpoint ancestor replay failed: " ^ msg)
                  else (WorkerInputs.ScriptFailure, msg)
              | classified => classified
          val _ =
            case (#1 failure, status) of
                (WorkerInputs.ScriptFailure, Posix.Process.W_EXITSTATUS code) =>
                  publish_streams (RemoteClient.Exited (Word8.toInt code))
              | _ => ()
        in
          raise WorkerInputs.ActionFailed
            (#1 failure, String.concatWith "\n" (#2 failure :: map TheoryCache.child_log_detail logs))
        end
    val _ =
      case outcome of
          NONE =>
            (publish_streams RemoteClient.TimedOut;
             raise WorkerInputs.ActionFailed (WorkerInputs.TimeoutFailure,
               "the script ran past its timeout of " ^
               Int.toString (valOf (#timeout spec)) ^ " s and was killed"))
        | SOME Posix.Process.W_EXITED => publish_streams (RemoteClient.Exited 0)
        | SOME (Posix.Process.W_EXITSTATUS 0w0) => publish_streams (RemoteClient.Exited 0)
        | SOME status => script_failed status
    fun output name =
      let val path = Path.concat (output_dir, name)
      in
        (* Only a regular file: hashing a FIFO would block for ever. *)
        if (Posix.FileSys.ST.isReg (Posix.FileSys.stat path) handle OS.SysErr _ => false) then (name, path)
        else raise WorkerInputs.ActionFailed (WorkerInputs.ScriptFailure, "the script did not write its declared output " ^ name)
      end
  in
    if streams then () else on_outputs (map output (Storage.sort_strings (#outputs spec)))
  end

fun exec_run (hol_phase, publish_phase) check_cancelled remote root tc (spec : run_spec) log {set_stream_log, record_usage} =
  let
    fun hydrate root resident files deps =
      ignore (WorkerInputs.hydrate_spec_deps NONE remote root resident [] files deps (fn () => fn _ => false) WorkerInputs.Full)
    fun publish (name, path) =
      let
        val hash = HolbuildHash.file_sha256 path
        val _ = check_cancelled ()
      in
        case HolbuildRemoteCache.publish_blob remote {hash = hash, src = path} of
            HolbuildCacheBackend.Published => (name, hash)
          | HolbuildCacheBackend.AlreadyPresent => (name, hash)
          | _ => raise WorkerInputs.action_failed WorkerInputs.PublishFailure ("could not publish " ^ name)
      end
    fun on_streams status {stdout, stderr} = publish_phase (fn () =>
      let
        val (_, out) = publish ("stdout", stdout)
        val (_, err) = publish ("stderr", stderr)
        val manifest = Base.in_root root ".holbuild/run-streams"
        val paths = Option.map (fn _ => {root = root, holdir = #holdir tc}) (#startup spec)
        val _ = Base.write_text manifest
          (RemoteClient.stream_manifest (#run_key spec) {status = status, paths = paths} out err)
        val (_, hash) = publish ("streams manifest", manifest)
      in set_stream_log (hash, Position.toString (FS.fileSize manifest)) end)
    fun on_outputs paths = publish_phase (fn () =>
      let
        val cache = HolbuildCache.cache_root ()
        fun publish_output (name, path) =
          let val output as (_, hash) = publish (name, path)
          in
            (case HolbuildCache.publish_blob cache {hash = hash, src = path} of
                 HolbuildCacheBackend.Conflict msg => Base.warn ("could not keep run output " ^ hash ^ ": " ^ msg)
               | _ => ());
            output
          end
        val outputs = map publish_output paths
        val key = #run_key spec
        val manifest =
          HolbuildTheoryCacheManifest.run_manifest_text
            {input_key = key, parent = Option.map #key (#context_theory spec), outputs = outputs}
        fun put () =
          let
            val _ = check_cancelled ()
            val result =
              HolbuildRemoteCache.put_run_action check_cancelled remote (#outputs spec)
                {key = key, text = manifest}
          in check_cancelled (); result end
        fun read_back () = HolbuildRemoteCache.required
          (fn () => HolbuildRemoteCache.get_revalidated_run_entry remote key (SOME (#outputs spec)))
        fun no_entry () = raise WorkerInputs.ActionFailed
          (WorkerInputs.PublishFailure, "the remote cache holds no entry for the run after publishing")
        fun conflict () = raise WorkerInputs.ActionFailed
          (WorkerInputs.PublishFailure, "the remote cache holds different outputs for the run")
        fun lost_blob (files : (string * string) list) =
          not (HolbuildRemoteCache.run_blobs_served remote (Base.unique_strings (map #2 files)))
        fun confirm_repair () =
          case read_back () of
              NONE => raise HolbuildRemoteCache.Unavailable ("could not read the repaired run cache entry " ^ key)
            | SOME resident =>
                if lost_blob (#outputs resident) then
                  raise HolbuildRemoteCache.Unavailable
                    ("could not replace remote run cache entry " ^ key ^ ", whose blobs the cache lost")
                else if #outputs resident = outputs then () else conflict ()
        fun reconcile () = HolbuildRemoteCache.revalidating (fn () =>
          case read_back () of
              NONE => (ignore (HolbuildRemoteCache.required put); confirm_repair ())
            | SOME resident =>
                (HolbuildRemoteCache.repair_run_action_replicas remote
                   {key = key, entry = {text = manifest, outputs = outputs}, attempts = 3,
                    allow_unreachable = #outputs resident = outputs,
                    lost_blob = lost_blob, conflict = conflict, check_cancelled = check_cancelled,
                    begin_repair = fn () =>
                      (check_cancelled ();
                       Base.warn ("replacing remote run cache entry " ^ key ^ ": the cache no longer holds all of its blobs"))};
                 confirm_repair ()))
      in
        case put () of
            HolbuildCacheBackend.Published =>
              (case read_back () of
                   NONE => no_entry ()
                 | SOME resident => if #outputs resident = outputs then () else reconcile ())
          | _ => reconcile ()
      end)
  in
    execute_run hol_phase check_cancelled hydrate (SOME remote) root tc spec log
      {fetch_input = WorkerInputs.fetch_spec_blob remote,
       output_dir = Base.in_root root ".holbuild/run-output", chain = [], token = NONE,
       record_usage = record_usage, on_streams = on_streams, on_outputs = on_outputs}
  end

end
end
