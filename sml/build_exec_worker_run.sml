structure HolbuildBuildExecWorkerRun =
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
in
(* Early cutoff for an action (DESIGN.md, "Early cutoff on remote
   workers").  Its spec is written before its dependencies are built, so
   the worker decides once they are restored: an earlier build of the same
   own inputs on dependency outputs that are byte for byte these produced
   the outputs this build would.  The remote cache maps that pair to the
   earlier build's input key. *)
val early_cutoff_header = "holbuild-early-cutoff-v1"

type early_cutoff = {pair_key : string, deps_output_key : string, deps_key : string, loads : theory_load list}

fun unkeyed_dep_line line =
  if String.isPrefix "dep=" line then
    case String.fields (fn c => c = #"@") line of
        [target, _] => target
      | _ => line
  else line

(* The modules a theory child on TC has loaded before its preload starts:
   those its hol.state loaded.  Found by running TC once, the way a theory
   child starts, and kept in the cache under TC's toolchain key, which
   hashes bin/hol and hol.state.  Empty, so that every preload is kept,
   when the run fails. *)
fun base_loaded_modules tc =
  let
    val cached = Path.concat(cache_root (), "toolchain-base-loaded/" ^ HolbuildToolchain.toolchain_key tc)
    fun script dir =
      let
        val sml = Path.concat(dir, "probe.sml")
      in
        write_text sml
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
      if HolbuildToolchain.success status then lines_of (read_text (Path.concat(dir, "loaded")))
      else raise Error ("the toolchain's base state didn't run:\n" ^
                        (read_text (Path.concat(dir, "log")) handle IO.Io _ => ""))
    fun probe lease =
      let
        val dir = HolbuildTempPath.temporary "base-loaded"
        fun remove () = HolbuildRemoveTree.remove_untrusted dir handle _ => ()
        val run = HolbuildProcessGroup.run_shell_inheriting lease
      in
        (FS.mkDir dir;
         result (dir, run (HolbuildActionSandbox.child_shell (script dir))) before remove ())
        handle e => (remove (); raise e)
      end
  in
    lines_of (read_text cached)
    handle IO.Io _ =>
      let
        val modules = HolbuildMachineMemory.with_reservation probe
        val tmp = cached ^ "." ^ HolbuildTempPath.suffix ()
      in
        if null modules then raise Error "the toolchain's base state reported no loaded modules" else ();
        ensure_parent cached;
        write_text tmp (String.concat (map (fn m => m ^ "\n") modules));
        FS.rename {old = tmp, new = cached};
        modules
      end
  end
  handle e => (warn ("keeping every preload: " ^ General.exnMessage e); [])

(* The spec's preloads that HOL's loader skips: Meta.load does nothing for a
   module it has loaded, so a preload of a module in BASE_LOADED (those the
   child starts with, base_loaded_modules) changes nothing; with FOLLOW, so
   does one an earlier preload already loaded through the load manifests
   restored in ROOT.  A proof that names a theory hol.state or its
   ancestors load adds such a preload.  Only project modules, named by
   path, are followed, so a preload reached only through a HOL module
   outside BASE_LOADED is kept; so is every preload when a manifest can't
   be read. *)
fun skipped_preloads {base_loaded, follow, known_manifest} root (spec : action_spec) =
  let
    fun lib_load load = if CharVector.exists (fn c => c = #"/") load then in_root root load else load
    val lib_manifests =
      map (fn {stem, suffix, loads, ...} => (in_root root stem ^ suffix, map lib_load loads)) (#libs spec)
    fun manifest file =
      case List.find (fn (path, _) => path = file) lib_manifests of
          SOME (_, lines) => lines
        | NONE =>
            case known_manifest file of
                SOME lines => lines
              | NONE =>
                  String.tokens (fn c => c = #"\n")
                    (read_text (if file_exists file then file else hfs_remapped_path file))
    fun is_file entry = has_suffix ".sml" entry orelse has_suffix ".sig" entry
    fun visit (entry, loaded) =
      if is_file entry orelse not (Path.isAbsolute entry) orelse
         Binaryset.member (loaded, Path.file entry) then loaded
      else
        List.foldl visit (Binaryset.add (loaded, Path.file entry))
          (manifest (entry ^ ".ui") @ manifest (entry ^ ".uo"))
    fun module (LoadTheory name) = name
      | module (LoadLibrary name) = name
      | module (LoadObject stem) = in_root root stem
    fun preload (load, (loaded, skipped)) =
      if Binaryset.member (loaded, Path.file (module load)) then (loaded, load :: skipped)
      else if follow then (visit (module load, loaded), skipped)
      else (loaded, skipped)
  in
    rev (#2 (List.foldl preload (Binaryset.addList (Binaryset.empty String.compare, base_loaded), [])
                         (#loads spec)))
    handle IO.Io _ => []
  end

(* The action text's dep= line of a preload. *)
fun preload_dep_lines (spec : action_spec) load =
  case load of
      LoadTheory name => ["dep=HOL:" ^ name]
    | LoadLibrary name => ["dep=HOLLIB:" ^ name]
    | LoadObject stem =>
        map (fn {target, ...} => "dep=" ^ target)
          (List.filter (fn {stem = s, ...} => s = stem)
             (map (fn {target, stem, ...} => {target = target, stem = stem}) (#deps spec) @
              map (fn {target, stem, ...} => {target = target, stem = stem}) (#libs spec)))

(* The pair key, and the key of the dependency context (deps_loaded.save and
   the checkpoints above it) on the same dependency outputs, from the files
   restored in ROOT, hashed by DAT_HASH (a .dat) and FILE_HASHES (the rest).
   Those name ROOT, so both keys are for one action root, as the shared heap
   key is.  The context leaves out the preloads HOL's loader skips
   (skipped_preloads with SKIP_LOADED), so an edit that adds one keeps the
   context; with its follow, the root's manifests must be the dependencies'
   own.  NONE when a file can't be read. *)
fun spec_early_cutoff_with {dat_hash, file_hashes, skip_loaded} root (spec : action_spec) : early_cutoff option =
  let
    val text_lines = String.fields (fn c => c = #"\n") (#action_text spec)
    val self_key =
      HolbuildHash.string_sha256
        (String.concatWith "\n" ("holbuild-remote-self-input-v1" :: map unkeyed_dep_line text_lines))
    (* Each .dat by the hash its children record (hol_dat_hash), the rest by content. *)
    val dat_files = map (fn {stem, ...} => in_root root stem ^ ".dat") (#deps spec)
    val other_files =
      List.concat
        (map (fn {stem, ...} => map (fn suffix => in_root root stem ^ suffix) [".sig", ".sml", ".ui", ".uo"])
             (#deps spec))
    val theory_lines =
      ListPair.map (fn (path, hash) => "theory-file " ^ path ^ " " ^ hash)
        (dat_files @ other_files, map dat_hash dat_files @ file_hashes other_files)
    val library_lines = map (fn {path, sha256, ...} => "library " ^ path ^ " " ^ sha256) (#libraries spec)
    val lib_lines =
      map (fn {target, stem, suffix, loads} => String.concatWith " " ("lib" :: target :: stem :: suffix :: loads))
          (#libs spec)
    val deps_output_key =
      HolbuildHash.string_sha256
        (String.concatWith "\n"
           ("holbuild-remote-deps-output-v1" :: theory_lines @ library_lines @ lib_lines) ^ "\n")
    val skipped = skipped_preloads skip_loaded root spec
    val skipped_lines = List.concat (map (preload_dep_lines spec) skipped)
    val dep_lines =
      List.filter (fn line => not (List.exists (fn s => s = line) skipped_lines))
        (map unkeyed_dep_line (List.filter (String.isPrefix "dep=") text_lines))
  in
    SOME {pair_key =
            HolbuildHash.string_sha256
              (String.concatWith "\n"
                 [early_cutoff_header, "self=" ^ self_key, "deps-output=" ^ deps_output_key] ^ "\n"),
          deps_output_key = deps_output_key,
          deps_key =
            HolbuildHash.string_sha256
              (String.concatWith "\n"
                 (["holbuild-remote-dependency-context-v2",
                   "toolchain=" ^ action_text_value spec "toolchain",
                   "deps-output=" ^ deps_output_key] @ dep_lines) ^ "\n"),
          loads = List.filter (fn load => not (List.exists (fn s => s = load) skipped)) (#loads spec)}
  end
  handle e => (warn ("no early cutoff: " ^ General.exnMessage e); NONE)

(* The hashes spec_early_cutoff_with reads, from the first of RECORDS to
   cover a file (a light hydrate's records come before the action root's,
   which may still describe an earlier copy); a file none covers is
   hashed. *)
fun resident_hashes records =
  let
    fun hash compute path =
      case List.mapPartial (fn resident => Resident.file_hash resident path) records of
          hash :: _ => hash
        | [] => compute path
  in
    {dat_hash = hash hol_dat_hash, file_hashes = map (hash HolbuildHash.file_sha256)}
  end

(* Restores the entry of the earlier build the pair names, given by the
   remote's ENTRY for the pair key, as this action's outputs, and copies it to
   the action's input key in the local cache.  False on a miss, and on any
   doubt: the entry's timeout contract, extra outputs, or recorded parents
   don't fit. *)
(* The input key of the earlier build an early-cutoff pair entry names. *)
fun earlier_build_key (spec : action_spec) text =
  let
    val old_key =
      case String.tokens (fn c => c = #"\n") text of
          [header, line] =>
            if header = early_cutoff_header andalso String.isPrefix "input-key=" line
            then String.extract(line, size "input-key=", NONE)
            else ""
        | _ => ""
  in
    if sha256_text old_key andalso old_key <> #input_key spec then SOME old_key else NONE
  end

fun reuse_earlier_build known remote root (spec : action_spec) {alias} entry =
  case Option.mapPartial (earlier_build_key spec) entry of
      NONE => false
    | SOME old_key =>
        let
          val cache = cache_root ()
          val new_key = #input_key spec
          val data_path = #data_path (#outputs spec)
        in
          (restore_spec_theory remote root (spec_resolver (theory_spec_deps spec))
             {key = old_key, subject = #package spec ^ ":" ^ #logical spec,
              stem = drop_suffix ".dat" data_path, extra_outputs = SOME (#extra_outputs spec),
              requested_timeout = #tactic_timeout spec};
           spec_parent_hashes_match known root (theory_spec_deps spec) (in_root root data_path)) andalso
          (* Without ALIAS (a check-only action, which needs only the
             verdict, or one whose dependencies aren't installed yet), no
             entry is written. *)
          (not alias orelse
          case HolbuildCache.get_action cache old_key of
               NONE => false
             | SOME old_text =>
                 (HolbuildCache.remove_action cache new_key;
                  HolbuildCache.write_action cache
                    {key = new_key,
                     text = replace_all ("\ninput_key=" ^ old_key ^ "\n") ("\ninput_key=" ^ new_key ^ "\n")
                                        old_text};
                  HolbuildStatus.message_stderr
                    ("holbuild: early cutoff: " ^ #package spec ^ ":" ^ #logical spec ^
                     " reuses the build of " ^ old_key ^ "\n");
                  true))
        end
  handle e => (warn ("early cutoff failed, building: " ^ General.exnMessage e); false)

(* The dependency context a build of SPEC runs in: CUTOFF's, else the
   spec's. *)
fun cutoff_context (spec : action_spec) (cutoff : early_cutoff option) =
  case cutoff of
      SOME {deps_key, loads, ...} => {deps_key = deps_key, loads = loads}
    | NONE => {deps_key = #deps_key spec, loads = #loads spec}

(* After a build: the pair names this action's entry, replacing an entry
   whose build may have left the cache. *)
fun publish_early_cutoff remote pair_key input_key =
  case HolbuildRemoteCache.publish_action remote
         {key = pair_key, text = early_cutoff_header ^ "\ninput-key=" ^ input_key ^ "\n"} of
      HolbuildCacheBackend.Published => ()
    | HolbuildCacheBackend.AlreadyPresent => ()
    | _ => warn "could not publish the early cutoff entry"
  handle HolbuildRemoteCache.Unavailable msg => warn ("could not publish the early cutoff entry: " ^ msg)

(* Run specs on a worker: a caller's script run in a theory's context (see
   README, "Running one theory action as a remote worker").  The spec
   carries the context's dependency lines as a theory's ActionSpec does, so
   the action root is hydrated the same way. *)

type run_spec =
  {version : string, runtime : string,
   toolchain : {git : string, rev : string, kernel : string},
   run_key : string,
   context : string,  (* <package>:<logical>, or HOL:<logical> for the toolchain's *)
   (* A project context, restored like a dependency. *)
   context_theory : {target : string, stem : string, key : string} option,
   deps : spec_deps,
   context_scripts : spec_file list, inputs : spec_file list,
   script : {sha256 : string, size : string},
   supports : spec_file list,
   run_loads : string list, outputs : string list, timeout : int option,
   run_text : string}

fun parse_run_spec text : run_spec =
  let
    val (head, run_text) = split_spec_text "run-text" text
    val lines = List.filter (fn line => line <> "") (String.fields (fn c => c = #"\n") head)
    val _ =
      case lines of
          first :: _ => if first = run_spec_header then ()
                        else reject_spec ("not a run spec: " ^ HolbuildHash.quote first)
        | [] => reject_spec "empty spec"
    val values = ref ([] : (string * string) list)
    val toolchain = ref NONE
    val context = ref NONE
    val script = ref NONE
    val timeout = ref NONE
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
        | SOME _ => reject_spec ("spec has more than one " ^ what)
    fun file path sha256 size = {path = path, sha256 = sha256, size = size}
    fun line text =
      case String.tokens (fn c => c = #" ") text of
          ["toolchain", git, rev, kernel] => set toolchain "toolchain" (spec_toolchain text (git, rev, kernel))
        | ["context", name] => set context "context" (name, NONE)
        | ["context", name, stem, key] => set context "context" (name, SOME {target = name, stem = stem, key = key})
        | ["file", "library", path, sha256, size] => push libraries (file path sha256 size)
        | ["dep", "theory", t, stem, key] => push deps {target = t, stem = stem, key = key}
        | "lib" :: t :: stem :: suffix :: lib_loads =>
            push libs {target = t, stem = stem, suffix = suffix, loads = lib_loads}
        | ["order", t, tier, package, dir] => push orders (spec_load_order t (tier, package, dir))
        (* The context theory's own preload: the script loads the context. *)
        | ["load", kind, _] =>
            if List.exists (fn k => k = kind) ["theory", "library", "object"] then ()
            else reject_spec ("unknown spec line: " ^ text)
        | ["file", "context-script", path, sha256, size] => push context_scripts (file path sha256 size)
        | ["file", "input", path, sha256, size] => push inputs (file path sha256 size)
        | ["script", sha256, size] => set script "script" {sha256 = sha256, size = size}
        | ["file", "support", path, sha256, size] => push supports (file path sha256 size)
        | ["run-load", name] => push run_loads name
        | ["output", name] => push outputs name
        | ["option", option] =>
            (case spec_key_value option of
                 ("timeout", seconds) =>
                   (case Int.fromString seconds of
                        SOME n =>
                          if n > 0 andalso Int.toString n = seconds then set timeout "timeout" n
                          else reject_spec ("malformed option timeout: " ^ seconds)
                      | NONE => reject_spec ("malformed option timeout: " ^ seconds))
               | _ => reject_spec ("unknown spec option: " ^ option))
        | [single] => push values (spec_key_value single)
        | _ => reject_spec ("unknown spec line: " ^ text)
    val _ = List.app line (tl lines)
    fun value key =
      case List.find (fn (k, _) => k = key) (!values) of
          SOME (_, v) => v
        | NONE => reject_spec ("spec has no " ^ key)
    val (context, context_theory) =
      case !context of SOME c => c | NONE => reject_spec "spec has no context"
  in
    {version = value "holbuild-version", runtime = value "holbuild-runtime",
     toolchain = (case !toolchain of SOME t => t | NONE => reject_spec "spec has no toolchain"),
     run_key = value "run-key", context = context, context_theory = context_theory,
     deps = {libraries = rev (!libraries), deps = rev (!deps), libs = rev (!libs), orders = rev (!orders)},
     context_scripts = rev (!context_scripts), inputs = rev (!inputs),
     script = (case !script of SOME s => s | NONE => reject_spec "spec has no script"),
     supports = rev (!supports), run_loads = rev (!run_loads), outputs = rev (!outputs),
     timeout = !timeout, run_text = run_text}
  end

(* Where a worker puts the caller's script; its support files go beside it. *)
val run_source_dir = ".holbuild/run-src"
val run_script_name = "holbuild-run-script.sml"

(* The theories a run restores: its dependencies and a project context. *)
fun run_spec_deps (spec : run_spec) : spec_deps =
  let val {libraries, deps, libs, orders} = #deps spec
  in
    {libraries = libraries, libs = libs, orders = orders,
     deps = deps @ (case #context_theory spec of SOME theory => [theory] | NONE => [])}
  end

fun run_text_value (spec : run_spec) key =
  case text_values (#run_text spec) (key ^ "=") of
      [value] => value
    | _ => reject_spec ("the run text has no single " ^ key ^ " line")

(* The lib line a project run-load names. *)
fun run_load_lib (spec : run_spec) name =
  List.find (fn {target, ...} => target = name) (#libs (#deps spec))

(* Step 1 for a run: the spec is for this holbuild, intact, and its paths
   stay in the action root. *)
fun verify_run_spec (spec : run_spec) =
  let
    fun check ok msg = if ok then () else reject_spec msg
    val text_values = text_values (#run_text spec)
    val single = run_text_value spec
    val {libraries, deps, libs, ...} = #deps spec
    fun valid_output name = (ignore (output_name name); true) handle Error _ => false
    fun run_load_ok name =
      if String.isPrefix "HOLLIB:" name then
        size name > size "HOLLIB:" andalso not (CharVector.exists (fn c => c = #"/") name)
      else Option.isSome (run_load_lib spec name)
    (* A run-load and its load= line, as run-action writes them: HOLLIB:x and
       hol:x as x, any other pkg:x as pkg:x@<its input key>. *)
    fun run_load_matches (name, value) =
      case String.fields (fn c => c = #":") name of
          ["HOLLIB", x] => value = x
        | ["hol", x] => value = x
        | [_, _] =>
            String.isPrefix (name ^ "@") value andalso
            sha256_text (String.extract (value, size name + 1, NONE))
        | _ => false
    val support_paths = map #path (#supports spec)
    val input_paths = map #path (#inputs spec)
    fun source_path path =
      path = normalize_path path andalso
      case String.fields (fn c => c = #"/") path of
          ".holbuild" :: "action-src" :: pkg :: relative => pkg <> "" andalso not (null relative)
        | _ => false
    fun check_file ({path, sha256, ...} : spec_file, seen) =
      case Binarymap.peek (seen, path) of
          NONE => Binarymap.insert (seen, path, sha256)
        | SOME previous =>
            if previous = sha256 then seen
            else reject_spec ("conflicting files at " ^ path)
  in
    check (List.all source_path input_paths) "an input is not a canonical action-src path";
    check (length (unique_strings input_paths) = length input_paths) "duplicate input paths";
    ignore (List.foldl check_file (Binarymap.mkDict String.compare)
              (libraries @ #context_scripts spec @ #inputs spec));
    check (#version spec = HolbuildVersion.version)
      ("spec is for holbuild " ^ #version spec ^ ", this is " ^ HolbuildVersion.version);
    check (#runtime spec = runtime_identity ()) "spec is for different holbuild runtime sources";
    check (#kernel (#toolchain spec) = "stdknl") "spec is for a tracing kernel";
    check (HolbuildToolchain.hash_text (#run_text spec) = #run_key spec) "the run text does not hash to run-key";
    check (String.isPrefix "holbuild-run-v1\n" (#run_text spec)) "the run text is not a holbuild-run-v1 text";
    check (single "context" =
             (case #context_theory spec of
                  SOME {key, ...} => #context spec ^ "@" ^ key
                | NONE => #context spec))
      "the run text names another context";
    (case #context_theory spec of
         SOME {key, ...} => check (sha256_text key) "the context's key is not a SHA-256"
       | NONE => check (String.isPrefix "HOL:" (#context spec)) "a toolchain context has no HOL: name");
    check (single "script" = #sha256 (#script spec)) "the script's SHA-256 does not match the run text";
    check (sort_strings (text_values "support=") =
           sort_strings (map (fn {path, sha256, ...} => path ^ "@" ^ sha256) (#supports spec)))
      "the support files do not match the run text";
    check (not (null (#outputs spec)) andalso List.all valid_output (#outputs spec) andalso
           length (unique_strings (#outputs spec)) = length (#outputs spec))
      "the outputs are not distinct names a script can write";
    check (sort_strings (text_values "output=") = sort_strings (#outputs spec))
      "the outputs do not match the run text";
    check (List.all (sha256_text o #key) deps) "a dependency's key is not a SHA-256";
    (* File hashes name blobs in the cache, so they must not be paths. *)
    check (sha256_text (#sha256 (#script spec)) andalso
           List.all (sha256_text o #sha256) (libraries @ #context_scripts spec @ #inputs spec @ #supports spec))
      "a file's SHA-256 is malformed";
    check (List.all (fn {suffix, ...} => suffix = ".ui" orelse suffix = ".uo") libs)
      "a library manifest is neither .ui nor .uo";
    check (List.all run_load_ok (#run_loads spec)) "a run-load names no library of the spec";
    check (ListPair.allEq run_load_matches (#run_loads spec, text_values "load="))
      "the run-loads do not match the run text";
    check (not (List.exists (fn path => normalize_path path = run_script_name) support_paths))
      ("a support file is named " ^ run_script_name);
    List.app (fn path => check (not (escapes path)) ("path " ^ path ^ " leaves the action root"))
      (map (#1 o target_name o #target) (deps @ (case #context_theory spec of SOME t => [t] | NONE => [])) @
       map (#1 o target_name o #target) libs @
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
    val script = Path.concat (dir, drop_suffix "Theory" theory ^ "Script.sml")
  in
    if file_exists script then script else ""
  end
  handle OS.SysErr _ => ""

(* Steps 3 to 6 for a run: hydrate the root, run the script, publish. *)
fun exec_run (hol_phase, publish_phase) check_cancelled remote root tc (spec : run_spec) log =
  let
    val src = in_root root run_source_dir
    val output_dir = in_root root ".holbuild/run-output"
    val scratch = in_root root ".holbuild/run-scratch"
    val script = Path.concat (src, run_script_name)
    val files =
      {hash = #sha256 (#script spec), dst = script} ::
      map (fn {path, sha256, ...} => {hash = sha256, dst = Path.concat (src, path)}) (#supports spec) @
      map (fn {path, sha256, ...} => {hash = sha256, dst = in_root root path}) (#context_scripts spec @ #inputs spec)
    val deps = run_spec_deps spec
    val _ = check_cancelled ()
    val _ = hydrate_spec_deps remote root (Resident.empty ()) [] files deps (fn _ => false) false
    val _ = check_cancelled ()
    val _ = (ensure_dir output_dir; ensure_dir scratch)
    fun load name =
      if String.isPrefix "HOLLIB:" name then String.extract (name, size "HOLLIB:", NONE)
      else case run_load_lib spec name of
               SOME {stem, ...} => in_root root stem
             | NONE => reject_spec ("run-load " ^ name ^ " names no library of the spec")
    val prelude = in_root root ".holbuild/run-prelude.sml"
    val _ =
      HolbuildToolchain.write_run_prelude prelude
        {prelude_lines = [], load_dirs = HolbuildToolchain.load_path_dirs_under (in_root root ".holbuild"),
         from_loads = [], loads = map load (#run_loads spec)}
    (* The first context script is the project context's own. *)
    val (context_key, source) =
      case (#context_theory spec, #context_scripts spec) of
          (SOME {key, ...}, {path, ...} :: _) => (key, in_root root path)
        | (SOME {key, ...}, []) => (key, "")
        | (NONE, _) =>
            (run_text_value spec "toolchain",
             toolchain_theory_script (#holdir tc) (#2 (target_name (#context spec))))
    val env =
      ["HOLBUILD_RUN_ROOT=" ^ root,
       "HOLBUILD_RUN_CONTEXT=" ^ #context spec,
       "HOLBUILD_RUN_CONTEXT_KEY=" ^ context_key,
       "HOLBUILD_RUN_SOURCE=" ^ source,
       "HOLBUILD_RUN_OUTPUT_DIR=" ^ output_dir,
       "HOLBUILD_RUN_SCRATCH=" ^ scratch]
    val argv =
      "env" :: env @ HolbuildToolchain.hol_subcommand_argv tc "run" @
      ["--noconfig", "--holstate", HolbuildToolchain.base_state tc, prelude, run_script_name]
    val oom_before = cgroup_oom_kills ()
    val _ = last_child_status := NONE
    val _ = check_cancelled ()
    val {status, timed_out} =
      hol_phase (fn () => (case #timeout spec of
           SOME seconds =>
             HolbuildToolchain.run_in_dir_to_file_until src argv log
               (Time.fromSeconds (LargeInt.fromInt seconds))
         | NONE => {status = HolbuildToolchain.run_in_dir_to_file src argv log, timed_out = false})
      handle HolbuildToolchain.Error msg => raise action_failed InternalFailure msg)
    val _ = last_child_status := SOME status
    val _ = check_cancelled ()
    val _ =
      if timed_out then
        raise ActionFailed (TimeoutFailure,
                            "the script ran past its timeout of " ^
                            Int.toString (valOf (#timeout spec)) ^ " s and was killed")
      else if HolbuildToolchain.success status then ()
      else
        let
          val msg = String.concatWith "\n" ("the script failed" :: exit_detail status log)
          val failure =
            case classify_run_failure root log oom_before msg of
                (ProofFailure, msg) => (ScriptFailure, msg)
              | classified => classified
        in
          raise ActionFailed (#1 failure, #2 failure ^ "\n" ^ child_log_detail log)
        end
    fun output name =
      let val path = Path.concat (output_dir, name)
      in
        (* Only a regular file: hashing a FIFO would block for ever. *)
        if (Posix.FileSys.ST.isReg (Posix.FileSys.stat path) handle OS.SysErr _ => false) then (name, path)
        else raise ActionFailed (ScriptFailure, "the script did not write its declared output " ^ name)
      end
    val files = map output (sort_strings (#outputs spec))
    fun publish (name, path) =
      let
        val hash = HolbuildHash.file_sha256 path
        val _ = check_cancelled ()
      in
        case HolbuildRemoteCache.publish_blob remote {hash = hash, src = path} of
            HolbuildCacheBackend.Published => (name, hash)
          | HolbuildCacheBackend.AlreadyPresent => (name, hash)
          | _ => raise action_failed PublishFailure ("could not publish output " ^ name)
      end
  in
    publish_phase (fn () =>
      let
        val outputs = map publish files
        val manifest =
          run_manifest_text {input_key = #run_key spec, parent = Option.map #key (#context_theory spec),
                             outputs = outputs}
        val _ = check_cancelled ()
        val _ =
          HolbuildRemoteCache.put_action remote HolbuildCacheBackend.PutIfAbsentOrSame
            {key = #run_key spec, text = manifest}
      in
        case HolbuildRemoteCache.required (fn () => remote_run_entry remote (#run_key spec) (#outputs spec)) of
            NONE => raise ActionFailed (PublishFailure, "the remote cache holds no entry for the run after publishing")
          | SOME (resident, _) =>
              if cache_manifest_outputs_equal (#run_key spec) manifest resident then ()
              else raise ActionFailed (PublishFailure, "the remote cache holds different outputs for the run")
      end)
  end

end
end
