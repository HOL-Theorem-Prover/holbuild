(* The re-submit record: what a remote check of one named theory needs to
   send that theory's action again after an edit of its script alone,
   without planning.  The last check whose batch held only that theory
   writes it in .holbuild/resubmit/<fingerprint>, the plan record's
   fingerprint: the stats and hashes of the files and directories the plan
   record watched, the script's dependency facts, and the parts of the
   action and its spec that the script's text doesn't decide.

   The fast path checks those stats as the plan record does (size, mtime,
   ctime, inode and device all equal; a racy entry checked in full), hashes
   the script, runs the dependency analyser on it, and rebuilds the action
   and its spec from the parts with the full path's own serializers.  It
   declines, for the full path, on anything else: a changed toolchain,
   action toolchain key, runtime identity or command line, a changed file
   or directory, changed dependency facts, a batch that came back for
   missing inputs, or an edit that landed while the check ran.

   It also declines when the theory's outputs are current here, or the
   local or remote cache already holds the action, as the full path then
   sends nothing.

   The fast path decides: its action is sent before the full path plans,
   and the plan is made while the batch runs, for the full path's tail to
   follow it, restore the outputs and report a failure.  A plan whose
   input key for the theory isn't the fast path's has the batch cancelled
   and the full path send its own. *)
structure HolbuildResubmit =
struct

structure PR = HolbuildPlanRecord
structure Base = HolbuildBuildExecBase
structure File = HolbuildFileUtil
structure RemoteClient = HolbuildBuildExecRemoteClient
structure TheoryActions = HolbuildBuildExecTheoryActions
structure TheoryCache = HolbuildBuildExecTheoryCache
structure BP = HolbuildBuildPlan
structure SI = HolbuildSourceIndex
structure J = HolbuildStatus

val format = "holbuild-resubmit-record-v3"

val poly_preload = "/etc/ld.so.preload"

fun poly_runtime_library path = String.isPrefix "libpolyml.so." (OS.Path.file path)

fun record_dir project =
  OS.Path.concat (OS.Path.concat (HolbuildProject.artifact_root project, ".holbuild"), "resubmit")

type invocation =
  {cwd : string, executable : string, holdir : string, poly : string,
   argv : string, env_skip : string list, env_names : string list, env : string, poly_runtime : string}

type caller_invocation =
  {executable : string, argv : string, env_names : string list, env : string, check_poly : bool}

type 'a checkout_facts =
  {invocation : 'a, absent : string list, files : PR.file list, bindings : (string * string) list}

type checkout = invocation checkout_facts
type snapshot = checkout * caller_invocation checkout_facts option

type record =
  {fingerprint : string,
   identity : string list,
   checkout : checkout option,
   caller : caller_invocation option,
   toolchain : {hol : PR.stamp, state : PR.stamp, racy : bool},
   members : (string * string) list,
   dirs : PR.dir list,
   files : PR.file list,
   input_dirs : PR.stamped_dir list,
   script : {path : string, cache_path : string, deps : HolbuildDependencies.t},
   (* The theory as its batch line names it: package:logical name. *)
   name : string,
   (* The theory's output metadata. *)
   metadata : string,
   action : {head : string list, tail : string list},
   spec : RemoteClient.spec_parts,
   scratch : string list,
   (* How many sources the plan selected, of how many: for the command
      summary of a check that doesn't plan. *)
   plan_size : {selected : int, universe : int}}

(* What, besides the plan record's inputs, decides the action and its spec:
   holbuild itself, the execution options (the command line, source-load
   timing, which the plan record's fingerprint leaves out, and the scratch
   inputs), the runtime the worker loads and the toolchain the action keys
   on. *)
fun identity argv {runtime, action_toolchain_key} =
  ["version=" ^ HolbuildVersion.version,
   (* A digest: the command line may name credentials, as in a remote
      cache URL's userinfo. *)
   "argv=" ^ HolbuildHash.string_sha256 (String.concatWith "\000" argv),
   "source-load-timing=" ^ Bool.toString (Base.timing_source_loads ()),
   (* As resolved this run: one argument may name another file each time. *)
   "scratch-inputs=" ^ String.concatWith "\003" (!TheoryCache.scratch_input_files),
   "runtime=" ^ runtime,
   "action-toolchain=" ^ action_toolchain_key]

(* A record is named for its inputs and its identity, so that checks of the
   same inputs under other options (a timing level, -j) keep a record each. *)
fun record_name fingerprint identity =
  fingerprint ^ "-" ^ HolbuildHash.string_sha256 (String.concatWith "\n" identity)

(* ---- Encoding, as the plan record's ---- *)

fun encode ({fingerprint, identity, checkout, caller, toolchain = {hol, state, racy}, members, dirs, files, input_dirs,
             script = {path, cache_path, deps}, name, metadata, action = {head, tail},
             spec = {runtime, toolchain_line, deps_key, target, body, options, timing, files = spec_files},
             scratch, plan_size = {selected, universe}} : record) =
  let
    fun file_line tag ({path, stamp, racy, hash} : PR.file) =
      PR.line tag [PR.check_text path, PR.stamp_text stamp, PR.bool_text racy, hash]
  in
    String.concat
      ([format ^ "\n",
        PR.line "F" [fingerprint],
        PR.line "I" [PR.items identity],
        PR.line "T" [PR.stamp_text hol, PR.stamp_text state, PR.bool_text racy],
        PR.line "S" ([PR.check_text path, PR.check_text cache_path] @ PR.deps_fields deps),
        PR.line "n" [PR.check_text name, PR.check_text metadata],
        PR.line "a" [PR.items head, PR.items tail],
        PR.line "p" [PR.check_text runtime, PR.check_text toolchain_line, PR.check_text deps_key,
                     PR.items target, PR.items body, PR.items options, PR.items timing, PR.items spec_files],
        PR.line "x" [PR.items scratch],
        PR.line "z" [Int.toString selected, Int.toString universe]] @
       (case checkout of
            NONE => []
          | SOME {invocation = {cwd, executable, holdir, poly, argv, env_skip, env_names, env, poly_runtime},
                  absent, files, bindings} =>
              [PR.line "C" [PR.check_text cwd, PR.check_text executable, PR.check_text holdir, PR.check_text poly, argv,
                            PR.items env_skip, PR.items env_names, env, PR.check_text poly_runtime],
               PR.line "N" [PR.items absent, PR.items (map (fn (path, real) => PR.parts [path, real]) bindings)]] @
              map (file_line "u") files) @
       (case caller of
            NONE => []
          | SOME {executable, argv, env_names, env, check_poly} =>
              [PR.line "W" [PR.check_text executable, argv, PR.items env_names, env, PR.bool_text check_poly]]) @
       map (fn (path, kind) => PR.line "M" [PR.check_text path, kind]) members @
       map (fn {path, stamp, racy, entries} =>
              PR.line "D" [PR.check_text path, PR.stamp_text stamp, PR.bool_text racy, PR.items entries]) dirs @
       map (file_line "f") files @
       map (fn {path, stamp, racy} =>
              PR.line "d" [PR.check_text path, PR.stamp_text stamp, PR.bool_text racy]) input_dirs @
       [PR.line "E" [""]])
  end

fun decode text : record =
  let
    val fingerprint = ref NONE val identity = ref NONE val toolchain = ref NONE val script = ref NONE
    val action = ref NONE val spec = ref NONE val scratch = ref NONE val name = ref NONE val metadata = ref NONE
    val plan_size = ref NONE
    val invocation = ref NONE val caller = ref NONE val absent = ref NONE val identity_files = ref []
    val complete = ref false
    val members = ref [] val dirs = ref [] val files = ref [] val input_dirs = ref []
    val split = PR.split_items
    val parse_stamp = PR.parse_stamp
    fun set field value = field := SOME value
    fun deps [loads, uses, extra_deps, extra_outputs, holdep_mentions] =
          {loads = split loads, uses = split uses, extra_deps = split extra_deps,
           extra_outputs = split extra_outputs, holdep_mentions = split holdep_mentions}
      | deps _ = PR.bad "dependency facts"
    fun entry ("" :: _) = PR.bad "missing row tag"
      | entry [] = PR.bad "empty row"
      | entry (first :: rest) =
          if !complete then PR.bad "text after the end marker"
          else
            case (String.sub (first, 0), String.extract (first, 1, NONE) :: rest) of
                (#"F", [value]) => set fingerprint value
              | (#"I", [values]) => set identity (split values)
              | (#"T", [hol, state, racy]) =>
                  set toolchain {hol = parse_stamp hol, state = parse_stamp state, racy = PR.parse_bool racy}
              | (#"S", path :: cache_path :: facts) =>
                  set script {path = path, cache_path = cache_path, deps = deps facts}
              | (#"n", [value, path]) => (set name value; metadata := SOME path)
              | (#"a", [head, tail]) => set action {head = split head, tail = split tail}
              | (#"p", [runtime, toolchain_line, deps_key, target, body, options, timing, spec_files]) =>
                  set spec {runtime = runtime, toolchain_line = toolchain_line, deps_key = deps_key,
                            target = split target, body = split body, options = split options,
                            timing = split timing, files = split spec_files}
              | (#"x", [values]) => set scratch (split values)
              | (#"z", [selected, universe]) =>
                  set plan_size {selected = PR.parse_int selected, universe = PR.parse_int universe}
              | (#"C", [cwd, executable, holdir, poly, argv, env_skip, env_names, env, poly_runtime]) =>
                  set invocation {cwd = cwd, executable = executable, holdir = holdir, poly = poly, argv = argv,
                                  env_skip = split env_skip, env_names = split env_names, env = env,
                                  poly_runtime = poly_runtime}
              | (#"W", [executable, argv, env_names, env, check_poly]) =>
                  if Option.isSome (!caller) then PR.bad "duplicate caller invocation"
                  else set caller {executable = executable, argv = argv, env_names = split env_names,
                                   env = env, check_poly = PR.parse_bool check_poly}
              | (#"N", [paths, bindings]) =>
                  set absent (split paths, map (fn item =>
                    case PR.split_parts item of [path, real] => (path, real) | _ => PR.bad "checkout path")
                    (split bindings))
              | (#"M", [path, kind]) => members := (path, kind) :: !members
              | (#"D", [path, st, racy, entries]) =>
                  dirs := {path = path, stamp = parse_stamp st, racy = PR.parse_bool racy,
                           entries = split entries} :: !dirs
              | (tag, [path, st, racy, hash]) =>
                  if tag = #"f" orelse tag = #"u" then
                    let val into = if tag = #"f" then files else identity_files
                    in into := {path = path, stamp = parse_stamp st, racy = PR.parse_bool racy, hash = hash} :: !into end
                  else PR.bad ("line " ^ str tag)
              | (#"d", [path, st, racy]) =>
                  input_dirs := {path = path, stamp = parse_stamp st, racy = PR.parse_bool racy} :: !input_dirs
              | (#"b", [_, _]) => ()
              | (#"E", [""]) => complete := true
              | (tag, _) => PR.bad ("line " ^ str tag)
    fun rows [[""]] = ()
      | rows (row :: rest) = (entry row; rows rest)
      | rows [] = PR.bad "missing final newline"
    val _ = case PR.lines_fields text of
                [first] :: rest => if first = format then rows rest else PR.bad ("format " ^ first)
              | _ => PR.bad "format"
    fun get (SOME value) = value
      | get NONE = PR.bad "a line is missing"
  in
    if not (!complete) then PR.bad "the record ends early"
    else
      {fingerprint = get (!fingerprint), identity = get (!identity),
       checkout = (case (!invocation, !absent) of
                       (NONE, NONE) => NONE
                     | (SOME invocation, SOME (absent, bindings)) =>
                         SOME {invocation = invocation, absent = absent, bindings = bindings, files = rev (!identity_files)}
                     | _ => PR.bad "checkout stamps"),
       caller = !caller, toolchain = get (!toolchain),
       members = rev (!members), dirs = rev (!dirs), files = rev (!files), input_dirs = rev (!input_dirs),
       script = get (!script), name = get (!name), metadata = get (!metadata), action = get (!action), spec = get (!spec), scratch = get (!scratch),
       plan_size = get (!plan_size)}
  end

fun environment_digest environment excluded names =
  let
    val excluded = excluded @ PR.caller_execution_env_prefixes
    fun included entry =
      List.exists (fn name => String.isPrefix (name ^ "=") entry) names orelse
      String.isPrefix "LD_" entry orelse String.isPrefix "GLIBC_TUNABLES=" entry orelse
      (String.isPrefix "HOLBUILD_" entry andalso
       not (List.exists (fn prefix => String.isPrefix prefix entry) excluded))
  in
    HolbuildHash.string_sha256
      (String.concatWith "\000" (BP.sort_strings (List.filter included environment)))
  end

fun environment_stamp excluded names = environment_digest (Posix.ProcEnv.environ ()) excluded names

fun argv_stamp () = HolbuildHash.string_sha256 (String.concatWith "\000" (CommandLine.arguments ()))

fun present path =
  (ignore (Posix.FileSys.lstat path); true)
  handle e as OS.SysErr (_, SOME code) =>
    if code = Posix.Error.noent then false else raise e

fun resolved_path path =
  OS.FileSys.fullPath path
  handle e as OS.SysErr (_, SOME code) => if code = Posix.Error.noent then "" else raise e

fun absolute cwd path = if OS.Path.isAbsolute path then path else OS.Path.concat (cwd, path)

local
  exception InvalidCaller
  fun require ok = if ok then () else raise InvalidCaller
  fun required (SOME item) = item | required NONE = raise InvalidCaller
  fun name key =
    (require (key <> "" andalso not (String.isSubstring "=" key)); PR.check_text key)
  fun path value = (require (OS.Path.isAbsolute value); PR.check_text value)
  fun check_hash value = require (size value = 64 andalso Option.isSome (File.hex_to_bytes value))
  fun env_key entry = Substring.string (#1 (Substring.splitl (fn c => c <> #"=") (Substring.full entry)))

  (* A v1 declaration starts with the caller row. Re-entered wrappers append
     observations; each environment key keeps its first original value. *)
  fun read_declaration declaration =
    let
      val origin = ref (Binarymap.mkDict String.compare : (string, string option) Binarymap.dict)
      val names = ref []
      fun binding_order ((a, b), (c, d)) =
        case String.compare (a, c) of EQUAL => String.compare (b, d) | order => order
      val bindings = ref (Binaryset.empty binding_order)
      val absent = ref []
      val files = ref (Binarymap.mkDict String.compare)
      fun watch_file file hash =
        let val file = path file
        in
          check_hash hash;
          case Binarymap.peek (!files, file) of
              NONE => files := Binarymap.insert (!files, file, hash)
            | SOME earlier => require (earlier = hash)
        end
      fun remember key value =
        let val key = name key
            val entry = key ^ "="
            val _ = require (not (List.exists (fn prefix => String.isPrefix prefix entry) PR.caller_execution_env_prefixes))
        in
          if Option.isSome (Binarymap.peek (!origin, key)) then ()
          else origin := Binarymap.insert (!origin, key, value)
        end
      fun row ["S", key, hex] =
            let val value = required (File.hex_to_bytes hex)
            in require (not (String.isSubstring "\000" value)); remember key (SOME value) end
        | row ["U", key] = remember key NONE
        | row ["N", key] = names := name key :: !names
        | row ["B", alias, target] = bindings := Binaryset.add (!bindings, (path alias, path target))
        | row ["X", missing] = absent := path missing :: !absent
        | row ["F", file, hash] = watch_file file hash
        | row _ = raise InvalidCaller
    in
      case PR.lines_fields declaration of
          ["v1"] :: ["A", executable, argv, hash] :: rows =>
            let
              val _ = check_hash argv
              val _ = watch_file executable hash
              val _ = List.app row rows
            in
              {executable = path executable, argv = argv, origin = !origin,
               names = !names, bindings = Binaryset.listItems (!bindings), absent = !absent,
               files = Binarymap.listItems (!files)}
            end
        | _ => raise InvalidCaller
    end
in
  fun capture_caller cwd poly excluded names capture_file : caller_invocation checkout_facts option =
    let
      val decimal_pid = SysWord.fmt StringCvt.DEC (Posix.Process.pidToWord (Posix.ProcEnv.getpid ()))
    in
      if OS.Process.getEnv "HOLBUILD_CALLER_INVOCATION_PID" <> SOME decimal_pid then NONE
      else
        let
          val declaration = required (OS.Process.getEnv "HOLBUILD_CALLER_INVOCATION")
          val {executable, argv, origin, names = extra, bindings, absent, files} = read_declaration declaration
          val caller_exe = resolved_path executable
          val _ = require (caller_exe <> "")
          val inner_poly = OS.Process.getEnv "HOLBUILD_POLY"
          fun outer key =
            case Binarymap.peek (origin, key) of SOME value => value | NONE => OS.Process.getEnv key
          val check_poly = inner_poly = outer "HOLBUILD_POLY" andalso OS.Process.getEnv "PATH" = outer "PATH"
          val bindings =
            (executable, caller_exe) ::
            (if check_poly then bindings
             else
               let
                 val selected = required inner_poly
                 val _ = require (inner_poly <> outer "HOLBUILD_POLY" andalso String.isSubstring "/" selected)
               in (absolute cwd selected, poly) :: bindings end)
          val _ = require (List.all (fn (alias, target) => resolved_path alias = target) bindings)
          val _ = require (not (List.exists present absent))
          val env_names = SI.sort_unique_strings (names @ extra)
          val origins = List.mapPartial
            (fn (key, value) => Option.map (fn text => key ^ "=" ^ text) value) (Binarymap.listItems origin)
          val reconstructed = origins @
            List.filter (fn entry => not (Option.isSome (Binarymap.peek (origin, env_key entry))))
              (Posix.ProcEnv.environ ())
          val env = environment_digest reconstructed excluded env_names
          fun checked_file (path, observed) =
            let
              val file = capture_file (if path = executable then caller_exe else path) : PR.file
              val _ = require (observed = #hash file)
            in file end
        in
          SOME {invocation = {executable = caller_exe, argv = argv, env_names = env_names, env = env, check_poly = check_poly},
                absent = SI.sort_unique_strings absent,
                bindings = bindings,
                files = map checked_file files}
        end
    end
    handle InvalidCaller => NONE | PR.Unencodable _ => NONE | PR.Unrecordable _ => NONE |
           IO.Io _ => NONE | OS.SysErr _ => NONE
end

local
  structure Cache = HolbuildHolSharedCache
  exception Unobserved
  fun require ok = if ok then () else raise Unobserved

  fun lines text = String.tokens (fn c => c = #"\n") text

  fun elf_interpreter path =
    let
      val prefix = "[Requesting program interpreter: "
      val headers = Cache.command_output ("LC_ALL=C readelf -W -l -- " ^ Cache.quote path)
      fun interpreter line =
        let val text = Cache.trim line
        in if String.isPrefix prefix text andalso String.isSuffix "]" text
           then SOME (String.substring (text, size prefix, size text - size prefix - 1))
           else NONE
        end
    in
      case List.mapPartial interpreter (lines headers) of
          [loader] =>
            (require (OS.Path.isAbsolute loader andalso String.isPrefix "ld-linux" (OS.Path.file loader)); loader)
        | _ => raise Unobserved
    end

  fun trace_loader loader executable =
    let
      val command =
        case loader of
            NONE => Cache.quote executable ^ " -v"
          | SOME path => Cache.quote path ^ " --list " ^ Cache.quote executable
      val output = lines (Cache.command_output ("LD_DEBUG=libs " ^ command))
      fun message line =
        let val (pid, rest) = Substring.position ":\t" (Substring.full (Cache.trim line))
        in if Substring.isEmpty pid orelse not (List.all Char.isDigit (String.explode (Substring.string pid)))
           then "" else Cache.trim (Substring.string (Substring.triml 2 rest)) end
      val trace = map message output
      fun after prefix =
        List.mapPartial (fn line => if String.isPrefix prefix line
          then SOME (String.extract (line, size prefix, NONE)) else NONE) trace
      fun mapped_file line =
        let
          val (name, address) = Substring.position " (0x" (Substring.full (Cache.trim line))
          val (_, mapped) = Substring.position " => " name
          val path = Substring.string (if Substring.isEmpty mapped then name else Substring.triml 4 mapped)
        in
          if not (Substring.isEmpty address) andalso OS.Path.isAbsolute path then SOME path else NONE
        end
      val loaded =
        case loader of NONE => after "calling init: " | SOME _ => List.mapPartial mapped_file output
      val library =
        case List.filter poly_runtime_library loaded of
            [path] => path
          | _ => raise Unobserved
      val paths = SI.sort_unique_strings (loaded @ after "trying file=" @ after "search cache=")
      val directories = SI.sort_unique_strings
        (List.concat (map (String.fields (fn c => c = #":") o
                           Substring.string o Substring.takel (fn c => c <> #"\t") o Substring.full)
                          (after "search path=")))
      val _ = require ((case loader of
                            NONE => after "transferring control: " = [executable] andalso
                                    List.exists (fn line => Cache.trim line = Cache.poly_version ()) output
                          | SOME _ => not (List.exists (String.isSuffix " => not found" o Cache.trim) output)) andalso
                       List.all OS.Path.isAbsolute (paths @ directories))
    in (library, loaded, paths, directories) end
in
(* The native loader witnesses the runtime selection and the paths that
   could shadow it. Launcher bytes alone cannot identify a wrapper's runtime. *)
fun poly_runtime_evidence poly hol =
  let
    val _ = require (not (List.exists (fn entry => String.isPrefix "GLIBC_TUNABLES=" entry orelse
                                (String.isPrefix "LD_" entry andalso not (String.isPrefix "LD_LIBRARY_PATH=" entry)))
                       (Posix.ProcEnv.environ ())) andalso not (present poly_preload))
    fun native path = File.with_input_stream (#1 (File.open_regular path))
                        (fn input => TextIO.inputN (input, 4)) = "\127ELF"
    val _ = require (native poly andalso native hol)
    fun observe () =
      let
        val (_, poly_loaded, poly_paths, poly_dirs) = trace_loader NONE poly
        val loader = elf_interpreter hol
        val _ = require (List.exists (fn path => path = loader) poly_loaded)
        val (library, hol_loaded, hol_paths, hol_dirs) = trace_loader (SOME loader) hol
      in
        (library, SI.sort_unique_strings (poly_loaded @ hol_loaded),
         SI.sort_unique_strings (poly :: hol :: loader :: poly_paths @ hol_paths),
         SI.sort_unique_strings (hol :: loader :: poly_dirs @ hol_dirs))
      end
    val observation as (library, loaded, paths, directories) = observe ()
    val (present_paths, missing) = List.partition present paths
    fun stamp path =
      case HolbuildStatCache.regular_ident path of
          SOME stamp => stamp
        | NONE => raise Unobserved
    val files = map (fn path => (path, stamp path)) present_paths
    val bindings = map (fn path => (path, resolved_path path)) directories
    val absent = poly_preload :: missing
    val _ = require (List.all present loaded andalso observation = observe () andalso
                     List.all (fn (path, st) => HolbuildStatCache.same_ident (st, stamp path)) files andalso
                     List.all (not o present) absent andalso
                     List.all (fn (path, real) => resolved_path path = real) bindings)
  in (library, files, absent, bindings) end
  handle Unobserved => ("", [], [], []) | OS.SysErr _ => ("", [], [], []) | IO.Io _ => ("", [], [], [])
       | Cache.Error _ => ("", [], [], []) | HolbuildProcessGroup.Error _ => ("", [], [], [])
end

val started_executable = ref (NONE : (string * PR.stamp) option)

fun track_executable () =
  let val path = HolbuildRuntimePaths.executable_path ()
  in
    started_executable := Option.mapPartial
      (fn stamp =>
         case PR.stamp "/proc/self/exe" of
             NONE => SOME (path, stamp)
           | SOME running => if HolbuildStatCache.same_ident (running, stamp) then SOME (path, stamp) else NONE)
      (PR.stamp path)
  end handle OS.SysErr _ => started_executable := NONE

fun capture (project : HolbuildProject.t) (tc : HolbuildToolchain.t) arguments
            {toolchain_key, action_toolchain_key} : snapshot =
  let
    val (executable, startup_stamp) =
      case !started_executable of SOME image => image | NONE => raise PR.Unrecordable "cannot identify the running holbuild"
    val (poly, poly_stamp) =
      case HolbuildHolSharedCache.selected_poly () of
          SOME observed => observed
        | NONE => raise PR.Unrecordable "the Poly/ML executable changed since selecting the toolchain"
    val (poly_runtime, loader_files, loader_absent, loader_bindings) =
      poly_runtime_evidence poly (HolbuildToolchain.hol tc)
    val cwd = OS.FileSys.getDir ()
    val env_skip = List.filter (fn prefix => not (List.exists (fn p => p = prefix) PR.caller_execution_env_prefixes))
                     PR.execution_env_prefixes
    val env_names =
      SI.sort_unique_strings
        (["HOLDIR", "HOME", "PATH", "XDG_CACHE_HOME",
          "HOLBUILD_TIMING_SOURCE_LOADS"] @
         Binaryset.listItems (!HolbuildManifestUtil.path_env_names))
    val invocation = {cwd = cwd, executable = executable, holdir = #holdir tc, poly = poly, argv = argv_stamp (),
                      env_skip = env_skip, env_names = env_names, env = environment_stamp env_skip env_names,
                      poly_runtime = poly_runtime}
    val read_manifests =
      case HolbuildManifestUtil.checkout_reads () of
          HolbuildManifestUtil.Untracked => raise PR.Unrecordable "no manifest read facts"
        | HolbuildManifestUtil.ReadFacts reads => reads
        | HolbuildManifestUtil.ConflictingRead path => raise PR.Unrecordable ("read different versions of " ^ path)
    val root = HolbuildRuntimePaths.runtime_root ()
    val {root = selected_root, tried = runtime_candidates} = HolbuildRuntimePaths.runtime_selection executable
    val optional_paths = SI.sort_unique_strings
      (map #1 (Binarymap.listItems read_manifests) @ map HolbuildRuntimePaths.runtime_marker runtime_candidates)
    val (existing, absent) = List.partition present optional_paths
    fun changed path = raise PR.Unrecordable ("changed while scanning " ^ path)
    val _ =
      if HolbuildProject.find_manifest_from (HolbuildProject.source_dir ()) = SOME (#manifest project)
      then () else changed (#manifest project)
    val _ = List.app (fn (path, text) =>
      if Option.isSome text = present path then () else changed path) (Binarymap.listItems read_manifests)
    val _ = if selected_root = root then () else changed root
    val runtime = map (fn path => OS.Path.concat (root, path)) HolbuildBuildExecProofSetup.runtime_source_files
    val analyser_dir = absolute cwd (HolbuildHolSharedCache.analyser_source_dir ())
    val analyser_root = OS.FileSys.fullPath analyser_dir
    val analyser = map (fn path => OS.Path.mkCanonical (OS.Path.concat (analyser_root, path)))
                       HolbuildHolSharedCache.analyser_source_files
    val theory_toolchain = HolbuildHolSharedCache.theory_toolchain_for_holdir (#holdir tc)
    val paths = SI.sort_unique_strings
      (executable :: poly :: HolbuildToolchain.hol tc :: HolbuildToolchain.base_state tc ::
       runtime @ analyser @ existing @ map #1 loader_files @ !TheoryCache.scratch_input_files)
    fun binding arg = let val path = absolute cwd arg in (path, resolved_path path) end
    val scratch = map (fn (arg, used) => (absolute cwd arg, used)) (!TheoryCache.scratch_input_bindings)
    val target_paths = List.concat (map SI.path_target_candidates (List.filter SI.is_path_target arguments))
    val bindings = (analyser_dir, analyser_root) ::
                   (map binding (runtime_candidates @ target_paths) @ scratch @ loader_bindings)
    val _ = List.app (fn (path, used) => if resolved_path path = used then () else changed path) scratch
    val scan = Time.toNanoseconds (Time.now ())
    fun stamp path =
      case HolbuildStatCache.regular_ident path of
          SOME stamp => stamp
        | NONE => raise PR.Unrecordable ("not a regular file: " ^ path)
    fun file read path =
      let
        val before_hash = stamp path
        val (opened, hash, value) = read path
        val after_hash = stamp path
      in
        if HolbuildStatCache.same_ident (before_hash, after_hash) andalso
           HolbuildStatCache.same_ident (before_hash, HolbuildStatCache.ident_of_stat opened) andalso
           (path <> executable orelse HolbuildStatCache.same_ident (before_hash, startup_stamp)) andalso
           (path <> poly orelse HolbuildStatCache.same_ident (before_hash, poly_stamp)) andalso
           List.all (fn (p, st) => path <> p orelse HolbuildStatCache.same_ident (before_hash, st)) loader_files andalso
           (case Binarymap.peek (read_manifests, path) of
                SOME (SOME text) => HolbuildHash.string_sha256 text = hash
              | SOME NONE => false
              | NONE => true)
        then ({path = path, stamp = before_hash, racy = PR.racy_at scan before_hash, hash = hash}, value)
        else changed path
      end
    val (semantic_file, semantic_key) = file (fn path =>
      let val (input, opened) = File.open_regular path
          val text = File.read_text_and_close input
      in (opened, HolbuildHash.string_sha256 text, HolbuildHolSharedCache.parse_theory_toolchain_key path text) end)
      theory_toolchain
    fun capture_file path = #1 (file (fn path =>
      let val (opened, hash) = File.hash_regular_with_stat path in (opened, hash, ()) end) path)
    val files = semantic_file :: map capture_file (List.filter (fn path => path <> theory_toolchain) paths)
    val caller = capture_caller cwd poly env_skip env_names capture_file
    fun digest path =
      case List.find (fn entry => #path entry = path) files of
          SOME entry => #hash entry
        | NONE => changed path
    val _ = if HolbuildToolchain.toolchain_key_with digest tc = toolchain_key
            then () else changed (#holdir tc)
    val _ = if semantic_key = action_toolchain_key then () else changed theory_toolchain
    val _ = if resolved_path analyser_dir = analyser_root andalso
               HolbuildHolSharedCache.analyser_source_hash_with (digest o OS.Path.mkCanonical) analyser_root =
               HolbuildHolSharedCache.analyser_source_hash ()
            then () else changed analyser_dir
    val _ = if HolbuildRuntimePaths.runtime_selection executable = {root = root, tried = runtime_candidates} andalso
               HolbuildBuildExecProofSetup.runtime_files_match digest
            then () else changed root
  in
    ({invocation = invocation, absent = SI.sort_unique_strings (absent @ loader_absent), bindings = bindings, files = files}, caller)
  end

fun save project (record : record) =
  let val dir = record_dir project
  in
    PR.write_record (OS.Path.concat (dir, record_name (#fingerprint record) (#identity record))) (encode record);
    PR.prune_records dir
  end

fun recording fallback f =
  f () handle Thread.Interrupt => raise Thread.Interrupt
       | e => (if HolbuildStatus.verbose_mode ()
               then HolbuildStatus.message_stderr ("holbuild: re-submit record not written: " ^ General.exnMessage e ^ "\n")
               else ();
               fallback)

(* ---- Writing ---- *)

(* The record of a check whose batch held only the action EXPORTED, of the
   plan whose plan record is PLAN_RECORD and that selected PLAN_SIZE's
   sources. *)
fun write project argv (plan_record : PR.t) (marked : (checkout * caller_invocation option) option) plan_size {runtime, action_toolchain_key}
          ({node, action_parts, spec_parts} : RemoteClient.exported_spec) =
  let
    val source = BP.source_of node
    val path = #source_path source
    val sources = Vector.fromList (#sources plan_record)
    val deps =
      case List.find (fn (entry : PR.node_entry) =>
                        #source_path (Vector.sub (sources, #source entry)) = path) (#selected plan_record) of
          SOME entry => #deps entry
        | NONE => raise PR.Unrecordable ("no plan record entry for " ^ path)
    (* The fast path hashes the script afresh rather than checking it as a
       generator's file, so a generated or generating script has no record. *)
    val _ = if List.exists (fn file => file = path) (#generator_files plan_record)
            then raise PR.Unrecordable ("the script is a generator's file: " ^ path)
            else ()
    val {hol, state, racy, ...} = #toolchain plan_record
    val scratch = !TheoryCache.scratch_input_files
    val checkout = Option.map #1 marked
    val caller = Option.join (Option.map #2 marked)
    val identity = identity argv {runtime = runtime, action_toolchain_key = action_toolchain_key} @
      (case checkout of SOME {invocation, ...} => ["checkout-argv=" ^ #argv invocation] | NONE => []) @
      (case caller of
           SOME ({executable, argv, ...} : caller_invocation) => ["caller-executable=" ^ executable, "caller-argv=" ^ argv]
         | NONE => [])
    val record =
      {fingerprint = #fingerprint plan_record,
       identity = identity, checkout = checkout, caller = caller,
       toolchain = {hol = hol, state = state, racy = racy},
       members = #members plan_record, dirs = #dirs plan_record,
       files = #files plan_record,
       input_dirs = #input_dirs plan_record,
       script = {path = path, cache_path = BP.dependency_cache_path source, deps = deps},
       name = BP.package node ^ ":" ^ BP.logical_name node, metadata = TheoryCache.metadata_path project node,
       action = action_parts, spec = spec_parts, scratch = scratch, plan_size = plan_size}
  in
    save project record
  end

fun checkout_for_plan targets plan node (plan_record : PR.t) ({invocation, absent, files, bindings} : checkout) =
  let
    val source = BP.source_of node
    val path = #source_path source
    val real = resolved_path path
    fun names_source target =
      let
        val candidates = SI.path_target_candidates target
        fun agreed candidate =
          List.exists (fn (old, resolved) => absolute (#cwd invocation) candidate = old andalso real = resolved) bindings
      in List.exists (fn candidate => OS.Path.file candidate = OS.Path.file path) candidates andalso
         List.exists agreed candidates end
    val _ =
      if real <> "" andalso List.all (fn (alias, resolved) => resolved_path alias = resolved) bindings andalso
         List.all names_source (List.filter SI.is_path_target targets)
      then () else raise PR.Unrecordable ("a checkout path changed before recording " ^ path)
    val read_as_input = List.exists (fn (input, _) => input = path) (BP.input_hashes plan)
    val inputs = if read_as_input then List.filter (fn {path = input, ...} => path = input) (#files plan_record)
                 else []
    val keep_scratch = not read_as_input andalso List.exists (fn input => input = path) (!TheoryCache.scratch_input_files)
  in
    {invocation = invocation, absent = absent,
     files = inputs @ List.filter (fn {path = input, ...} => input <> path orelse keep_scratch) files, bindings = bindings}
  end

fun merge_caller (checkout : checkout) (caller : caller_invocation checkout_facts option) =
  case caller of
      NONE => (checkout, NONE)
    | SOME {invocation, files, bindings, absent} =>
        let
          val valid =
            not (List.exists present absent) andalso
            List.all (fn (path, target) => resolved_path path = target) bindings andalso
            List.all (fn {path, stamp, ...} =>
              case HolbuildStatCache.regular_ident path of
                  SOME current => HolbuildStatCache.same_ident (stamp, current)
                | NONE => false) files
            handle OS.SysErr _ => false
        in
          if valid then
            ({invocation = #invocation checkout, files = #files checkout @ files,
              absent = SI.sort_unique_strings (#absent checkout @ absent), bindings = #bindings checkout @ bindings},
             SOME invocation)
          else (checkout, NONE)
        end

fun prepare_checkout project tc argv targets last_plan_record snapshot (options : HolbuildBuildExecProofSetup.build_options) plan keys toolchain_key =
  if not (#use_cache options) then ignore
  else recording ignore (fn () =>
    case (last_plan_record, snapshot, BP.root_nodes plan) of
        (SOME plan_record, SOME (snapshot, caller), [node]) =>
          if not (RemoteClient.is_theory_node node) orelse Option.isSome (RemoteClient.excluded_reason plan node)
          then ignore
          else
            let
              val exported = RemoteClient.checkout_action plan_record options tc project plan keys toolchain_key
                                                           (not (null targets)) node
              val plan_size = {selected = length (BP.selected_nodes plan), universe = length (BP.universe_nodes plan)}
              val identity = {runtime = HolbuildBuildExecProofSetup.runtime_identity (),
                              action_toolchain_key = #action_toolchain_key plan_record}
            in
              fn () => recording () (fn () =>
                write project argv plan_record
                  (SOME (merge_caller (checkout_for_plan targets plan node plan_record snapshot) caller))
                  plan_size identity exported)
            end
      | _ => ignore)

fun on_local_failure plan record_verdict run =
  case BP.root_nodes plan of
      [root] =>
        let
          val failed = ref false
          val target = (BP.package root, BP.relative_path root, BP.logical_name root)
          fun observe verdict = if verdict = target then failed := true else ()
        in
          TheoryActions.observing_script_failure observe run
          handle Thread.Interrupt => raise Thread.Interrupt
               | e => (if !failed then record_verdict () else (); raise e)
        end
    | _ => run ()

(* ---- The fast path ---- *)

type ready =
  {input_key : string, text : string,
   submission : unit -> {text : string, bundle : {hash : string, text : string} option},
   script : string, hash : string, name : string, scratch : (string * string) list,
   plan_size : {selected : int, universe : int}, stamps_held : bool}

datatype attempt = Ready of ready | Declined of string

exception Decline of string
fun decline reason = raise Decline reason

fun same_stamp (a, b) = HolbuildStatCache.same_ident (a, b)

(* Under fine timing, each stage of the fast path as a phase: MARK_AT AT
   NAME times what ran since AT's last mark.  A thread marks its own AT. *)
fun mark_at at name =
  if HolbuildToolchain.timing_detail_at 1 then
    let val now = Time.now ()
    in
      HolbuildToolchain.append_timing
        (HolbuildToolchain.phase_line {name = "resubmit.fast." ^ name, status = "ok", start = !at, finish = now});
      at := now
    end
  else ()

val marked = ref (Time.now ())
fun mark name = mark_at marked name

fun legacy_record project (tc : HolbuildToolchain.t) argv plan_identity =
  let
    val {graph, fingerprint} = plan_identity ()
    val action_toolchain_key =
      HolbuildToolchain.action_toolchain_key tc (fn _ => decline "a tracing kernel keys on the exact toolchain")
    val runtime = HolbuildBuildExecProofSetup.runtime_identity ()
    val current = identity argv {runtime = runtime, action_toolchain_key = action_toolchain_key}
    val dir = record_dir project
    val text =
      case PR.read_optional (OS.Path.concat (dir, record_name fingerprint current)) of
          SOME text => text
        | NONE =>
            case Option.mapPartial PR.read_optional
                   (List.find (fn path => String.isPrefix (fingerprint ^ "-") (OS.Path.file path))
                      (PR.records_newest_first dir)) of
                SOME text => text
              | NONE => decline "no re-submit record"
    val record = decode text handle PR.Error msg => decline msg
    val _ = if #fingerprint record = fingerprint then () else decline "the record names other inputs"
    val _ = mark "read"
    val {hol, state, racy} = #toolchain record
    val _ =
      case (PR.stamp (HolbuildToolchain.hol tc), PR.stamp (HolbuildToolchain.base_state tc)) of
          (SOME h, SOME s) =>
            if not racy andalso same_stamp (h, hol) andalso same_stamp (s, state) then ()
            else decline "the toolchain changed"
        | _ => decline "the toolchain is missing"
    val _ =
      ListPair.appEq
        (fn (now, recorded) =>
           if now = recorded then ()
           else if String.isPrefix "action-toolchain=" now then decline "the action toolchain key changed"
           else if String.isPrefix "runtime=" now then decline "the runtime identity changed"
           else if List.exists (fn prefix => String.isPrefix prefix now)
                               ["argv=", "source-load-timing=", "scratch-inputs="]
           then decline "the execution options changed"
           else decline "holbuild changed")
        (current, #identity record)
      handle ListPair.UnequalLengths => decline "malformed re-submit record: identity"
  in
    if PR.member_kinds graph = #members record then record
    else decline "a package member appeared or vanished"
  end

fun checkout_record project (tc : HolbuildToolchain.t) =
  let
    val cwd = OS.FileSys.getDir ()
    val executable = HolbuildRuntimePaths.executable_path ()
    val poly = HolbuildHolSharedCache.poly_executable_path ()
    val argv = argv_stamp ()
    fun match text =
      case decode text of
            record as {checkout = SOME {invocation, ...}, ...} =>
              if #argv invocation = argv andalso #cwd invocation = cwd andalso
                 #executable invocation = executable andalso #holdir invocation = #holdir tc andalso
                 #poly invocation = poly andalso
                 #env invocation = environment_stamp (#env_skip invocation) (#env_names invocation)
              then SOME record else NONE
          | _ => NONE
    fun load path =
      match (File.read_regular_text path)
      handle IO.Io _ => NONE | OS.SysErr _ => NONE | PR.Error _ => NONE
    fun find [] = decline "no matching re-submit record"
      | find (path :: rest) = case load path of SOME record => record | NONE => find rest
    val paths = PR.records_newest_first (record_dir project)
    val record =
      if null paths then decline "no re-submit record" else find paths
    val _ = mark "read"
  in
    case #checkout record of
        SOME {invocation, absent, bindings, ...} =>
          if #poly_runtime invocation = "" then decline "cannot confirm the Poly/ML runtime"
          else if List.exists present absent then decline "a configuration file appeared"
          else if List.exists (fn (path, recorded) => resolved_path path <> recorded) bindings
          then decline "a checkout path changed"
          else if List.exists (fn (path, recorded) => PR.member_kind path <> recorded) (#members record)
          then decline "a package member appeared or vanished" else record
      | NONE => decline "no marked re-submit record"
  end

fun attempt {project, tc : HolbuildToolchain.t, argv, plan_identity} =
  let
    val _ = mark "inputs"
    val record =
      if !Base.show_probe_handles then checkout_record project tc
      else legacy_record project tc argv plan_identity
    val _ = mark "identity"
    val {path = script, cache_path, deps} = #script record
    val recorded_hash = Option.map #hash (List.find (fn {path, ...} => path = script) (#files record))
    val marked = Option.isSome (#checkout record)
    fun hash_at path expected =
      if marked then
        let val (opened, digest) = File.hash_regular_with_stat path
        in if same_stamp (expected, HolbuildStatCache.ident_of_stat opened) then digest
           else decline ("file changed while opening: " ^ path) end
      else HolbuildHash.file_sha256 path
      handle Thread.Interrupt => raise Thread.Interrupt
           | e as Decline _ => raise e
           | _ => decline ("cannot read " ^ path)
    fun file_stamp path =
      if not marked then PR.stamp path
      else
        case HolbuildStatCache.regular_ident path of
            SOME stamp => SOME stamp
          | NONE => decline ("not a regular file: " ^ path)
    (* The action the script makes now, worked out while the cone's stats
       are checked: nothing is sent unless both pass. *)
    fun action () =
      let
        val at = ref (Time.now ())
        val stamp = case file_stamp script of SOME st => st | NONE => decline ("cannot stat " ^ script)
        val hash = hash_at script stamp
        val size = #size stamp
        val _ =
          if SOME hash = recorded_hash then ()
          else
            (HolbuildDependencies.configure_analyser_for_holdir (#holdir tc);
             case HolbuildDependencies.prefetch_cached_with_hash
                    [{cache_path = cache_path, source_path = script, source_hash = hash}] of
                 [SOME now] => if now = deps then () else decline "the script's dependency facts changed"
               | _ => decline ("cannot analyse " ^ script))
        val _ = mark_at at "script"
        val action_text = BP.action_text_of (#action record) hash
        val input_key = HolbuildToolchain.hash_text action_text
        fun scratch_digest path =
          (path, (if marked then
                    case file_stamp path of SOME st => hash_at path st | NONE => decline ("cannot stat " ^ path)
                  else hash_at path stamp))
        val scratch = map scratch_digest (#scratch record)
        val scratch_hashes = map #2 scratch
        fun assemble parts =
          RemoteClient.action_spec_assemble parts
            {input_key = input_key, action_text = action_text, source_hash = hash,
             source_size = Position.fromInt size, scratch_hashes = scratch_hashes}
        val text = assemble (#spec record)
        fun submission () =
          if Option.isSome (#checkout record) then
            (case RemoteClient.bundle_checkout_parts (#spec record) of
                 (parts, SOME blob) => {text = assemble parts, bundle = SOME blob}
               | (_, NONE) => {text = text, bundle = NONE})
          else {text = text, bundle = NONE}
        val _ = mark_at at "assemble"
        (* The full path sends no action whose outputs are current here, nor
           one a cache holds: it restores it.  `send` asks the remote cache. *)
        val _ =
          if (case HolbuildBuildExecCheckpointStorage.current_metadata (#metadata record) of
                  SOME text => TheoryActions.metadata_input_key_matches input_key text
                | NONE => false)
          then decline "the theory's outputs are current"
          else if Option.isSome (HolbuildCache.get_action (HolbuildCache.cache_root ()) input_key)
          then decline "a cache holds the action"
          else ()
        val _ = mark_at at "caches"
      in
        {input_key = input_key, hash = hash, scratch = scratch, text = text, submission = submission}
      end
    val action = TheoryActions.start_in_background action
    (* The directories whose stat held, whose entries' modes are checked
       as the plan record's are. *)
    fun cone () =
      let
        val kept = Binaryset.addList (Binaryset.empty String.compare, map #path (#files record))
        val held =
          List.mapPartial
            (fn {path, stamp = recorded, racy, entries} =>
               if marked andalso Binaryset.member (kept, path) andalso not (SI.is_dir path) then NONE
               else case PR.stamp path of
                   NONE => decline ("directory vanished: " ^ path)
                 | SOME st =>
                     if not racy andalso same_stamp (st, recorded) then SOME (path, entries)
                     else if (not marked orelse SI.is_dir path) andalso
                             (SI.observed_entries path handle SI.Error _ => decline ("cannot list " ^ path)) = entries andalso
                             (not marked orelse (case PR.stamp path of
                                  SOME after_list => same_stamp (st, after_list) | NONE => false))
                     then NONE
                     else decline ("files added, removed or renamed in " ^ path))
            (#dirs record)
      in
        List.app
          (fn dir =>
             case PR.mode_change (fn path => Binaryset.member (kept, path)) dir of
                 SOME reason => decline reason
               | NONE => ())
          held;
        List.app
          (fn {path, stamp = recorded, racy} =>
             case PR.stamp path of
                 SOME st => if not racy andalso same_stamp (st, recorded) then ()
                            else decline ("extra-input directory changed: " ^ path)
               | NONE => decline ("extra-input directory vanished: " ^ path))
          (#input_dirs record);
        let
          fun check_file ({path, stamp = recorded, racy, hash}, held) =
               case file_stamp path of
                   NONE => decline ("file vanished: " ^ path)
                 | SOME st =>
                     if not racy andalso same_stamp (st, recorded) then held
                     else if hash_at path st = hash andalso
                             (case file_stamp path of SOME after_hash => same_stamp (st, after_hash) | NONE => false)
                     then false
                     else decline ("file changed: " ^ path)
          val kept_files = List.filter (fn {path, ...} => path <> script) (#files record)
          val inputs = case #checkout record of SOME {files, ...} => files | NONE => []
        in List.foldl check_file true (kept_files @ inputs) end
        before mark "cone"
      end
    (* A change in the cone is the reason given, as without the overlap. *)
    val stamps_held = cone () handle e => (#stop action (); raise e)
    val ({input_key, hash, scratch, text, submission}, _) = #wait action ()
  in
    Ready {input_key = input_key, text = text, submission = submission,
           script = script, hash = hash, name = #name record, scratch = scratch, plan_size = #plan_size record,
           stamps_held = stamps_held}
  end
  handle Decline reason => Declined reason


(* ---- Submission ---- *)

datatype fast = Off | Fast of {attempt : attempt, ms : LargeInt.int}

val fast = ref Off
(* The first decline after the fast path was ready: the full path takes
   over then. *)
val late_decline = ref (NONE : string option)

fun ready () =
  case !fast of
      Fast {attempt = Ready ready, ...} => if Option.isSome (!late_decline) then NONE else SOME ready
    | _ => NONE

fun note_decline reason =
  case (!fast, !late_decline) of
      (Fast {attempt = Ready _, ...}, NONE) => late_decline := SOME reason
    | _ => ()

(* Runs the fast path, timed, for a check that may take it, before the full
   path plans. *)
fun start inputs =
  let
    val began = Time.now ()
    val _ = marked := began
    val attempt = attempt (inputs ())
                  handle Thread.Interrupt => raise Thread.Interrupt
                       | e => Declined ("internal error: " ^ General.exnMessage e)
    val finished = Time.now ()
  in
    HolbuildToolchain.append_timing
      (HolbuildToolchain.phase_line
         {name = "resubmit.fast", status = case attempt of Ready _ => "ok" | Declined _ => "declined",
          start = began, finish = finished});
    fast := Fast {attempt = attempt, ms = Time.toMilliseconds (Time.- (finished, began))}
  end

fun stop () = fast := Off

fun active () = case !fast of Off => false | Fast _ => true

(* Besides uploading them, the batch carries up to inline_files of the
   files its action needs, of at most HolbuildFileUtil.inline_max_bytes
   each, for its worker to take from the coordinator. *)
val inline_files = 4

fun small_file path =
  let val input = if !Base.show_probe_handles then #1 (File.open_regular path) else TextIO.openIn path
  in
    File.with_input_stream input (fn input =>
      let val bytes = TextIO.inputN (input, File.inline_max_bytes + 1)
      in if size bytes > File.inline_max_bytes then NONE else SOME bytes end)
  end

(* NONE lets the full planning path take over.  A coordinator that refuses
   the batch with inline files as a request it won't take (a 4xx other than
   429), as an older one does, gets it again without them. *)
fun send {spec_dir, jobs} submit =
  case ready () of
      NONE => NONE
    | SOME {input_key, submission, script, hash, name, scratch, ...} =>
        (let
           val remote =
             case HolbuildRemoteCacheConfig.url () of
                 SOME url => HolbuildRemoteCache.remote url
               | NONE => decline "no remote cache"
           val {text, bundle} = submission ()
           val spec_sha256 = HolbuildHash.string_sha256 text
           val spec = OS.Path.concat (spec_dir, spec_sha256)
           val bundle_file = Option.map (fn {hash, text} =>
             {path = HolbuildTempPath.temporary "resubmit-deps", hash = hash, text = text}) bundle
           val files = (script, hash) :: scratch
           val hashes = (spec, spec_sha256) :: files @
             (case bundle_file of SOME {path, hash, ...} => [(path, hash)] | NONE => [])
           fun hash_of path =
             case List.find (fn (file, _) => file = path) hashes of
                 SOME (_, hash) => hash
               | NONE => raise Fail ("no hash for " ^ path)
           fun remove () =
             (HolbuildFileUtil.remove_file spec;
              Option.app (fn {path, ...} => HolbuildFileUtil.remove_file path) bundle_file)
           val _ = (Base.ensure_dir spec_dir; Base.write_text spec text;
                    Option.app (fn {path, text, ...} => Base.write_text path text) bundle_file)
                   handle e => (remove (); raise e)
           (* The lookup overlaps the upload, which a hit stops: blobs uploaded for a cached action are harmless. *)
           val hit = ref false
           val cached = TheoryActions.start_in_background (fn () =>
             Option.isSome (HolbuildRemoteCache.get_action remote input_key) andalso (hit := true; true))
           val record =
             (let
                val {upload, record, ...} = RemoteClient.action_upload_ledger remote true
              in
                upload hash_of jobs {is_spec = fn path => path = spec, stopped = fn () => !hit} (map #1 hashes);
                record
              end) handle e => (remove (); #stop cached (); raise e)
           val _ = remove ()
           val _ =
             if #1 (HolbuildToolchain.time_phase "remote_exec.lookup" (#wait cached))
                handle Thread.Interrupt => raise Thread.Interrupt
                     | e => decline ("cannot look the action up in the caches: " ^ General.exnMessage e)
             then decline "a cache holds the action"
             else ()
           (* The bytes uploaded: a file edited since then declines. *)
           val inline =
             List.foldl
               (fn ((path, hash), inline) =>
                  if length inline = inline_files orelse List.exists (fn (h, _) => h = hash) inline then inline
                  else
                    case small_file path of
                        NONE => inline
                      | SOME bytes =>
                          if HolbuildHash.string_sha256 bytes = hash then inline @ [(hash, bytes)]
                          else decline "an edit landed while the check was sent")
               (if size text <= HolbuildFileUtil.inline_max_bytes then [(spec_sha256, text)] else [])
               files
           fun batch inline =
             String.concatWith "\n"
               (RemoteClient.action_batch_header ::
                String.concatWith " " ["action", input_key, HolbuildRemoteCache.remote_action_key input_key, spec_sha256, name] ::
                map RemoteClient.inline_batch_line inline) ^ "\n"
           fun answered (HolbuildRemoteExec.Ok batch_id) = SOME {batch_id = batch_id, record = record}
             | answered (HolbuildRemoteExec.Refused {reason, ...}) =
                 decline ("the coordinator refused the fast path's batch: " ^ reason)
           val response = submit (batch inline)
         in
           case (response, inline) of
               (HolbuildRemoteExec.Refused {http_status = SOME status, ...}, _ :: _) =>
                 answered (if status >= 400 andalso status < 500 andalso status <> 429 then submit (batch []) else response)
             | _ => answered response
         end
         handle Decline reason => (note_decline reason; NONE)
              | Thread.Interrupt => raise Thread.Interrupt
              | e => (note_decline ("the fast path's batch was not sent: " ^ General.exnMessage e); NONE))

fun confirm_plan root_key =
  case ready () of
      SOME {input_key, script, hash, ...} =>
        if root_key = input_key then true
        else
          (note_decline (if ((if !Base.show_probe_handles then File.hash_regular else HolbuildHash.file_sha256) script
                              handle _ => "") <> hash
                         then "an edit landed while the check ran"
                         else "the plan's input key differs");
           false)
    | NONE => false

fun summary_fields () =
  case !fast of
      Off => []
    | Fast {attempt, ms} =>
        let
          val reason =
            case attempt of
                Declined reason => SOME reason
              | Ready _ => !late_decline
        in
          [J.json_object_field "resubmit_shadow"
             ([J.json_string_field "state" (if Option.isSome reason then "declined" else "submitted"),
               J.json_int_field "fast_ms" (LargeInt.toInt ms)] @
              J.json_optional_string_field "reason" reason)]
        end

val _ = HolbuildCommandSummary.extra_fields := summary_fields

end
