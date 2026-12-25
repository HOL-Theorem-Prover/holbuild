structure HolbuildHolSharedCache =
struct

structure Path = OS.Path
structure FS = OS.FileSys

exception Error of string

val format_version = "holbuild-hol-toolchain-v2"
val theory_toolchain_format = "holbuild-theory-toolchain-v1"

fun toolchain_config kernel_variant = HolbuildHolToolchainConfig.config kernel_variant
val analyser_format_version = "holbuild-hol-analyser-v2"
val analyser_protocol_version = "1"
val analyser_source_files =
  ["../sha256.sml",
   "../bounded_output.sml",
   "../spawn.sml",
   "../temp_path.sml",
   "../hash.sml",
   "analysis_protocol.sml",
   "../sml_dependency_scan.sml",
   "dependency_extract.sml",
   "theory_span_extract.sml",
   "../proof_ir_types.sml",
   "../proof_ir.sml",
   "proof_step_plan_adapter_legacy.sml",
   "proof_step_plan_adapter_shared.sml",
   "tactic_leaf_program_local.sml",
   "tactic_leaf_program_upstream.sml",
   "tactic_parse_capabilities.sml",
   "tactic_parse_adapter_legacy.sml",
   "tactic_parse_adapter_token_spans.sml",
   "proof_ir_extract.sml",
   "analyser_main.sml",
   "holbuild-hol-analyser-script.sml"]

fun die msg = raise Error msg
fun quote s = HolbuildHash.quote s
val path_exists = HolbuildFileUtil.path_exists
val readable = HolbuildFileUtil.readable
fun executable path = FS.access(path, [FS.A_READ, FS.A_EXEC]) handle OS.SysErr _ => false

val ensure_dir = HolbuildFileUtil.ensure_dir

(* Under exec-action a build may have left directories without owner
   access, which rm -rf cannot empty; once no command holds the mutation lease
   (RUN_COMMAND waits for it), the entry is removed restoring that access. *)
fun remove_tree run_command path =
  if path = "" orelse path = "." orelse path = "/" then die ("refusing to remove unsafe path: " ^ path)
  else if HolbuildActionSandbox.active () then
    (ignore (run_command ":");
     HolbuildRemoveTree.remove_untrusted_strict path
     handle HolbuildRemoveTree.Error msg => die msg)
  else ignore (run_command ("rm -rf " ^ quote path))

fun cache_root () =
  HolbuildCacheConfig.cache_root ()
  handle HolbuildCacheConfig.Error msg => die msg

fun command_output_using run_command command =
  let
    val {status, output = text} = run_command (command ^ " 2>&1")
  in
    if OS.Process.isSuccess status then text
    else die ("command failed: " ^ command ^ "\n" ^ text)
  end
  handle e as Error _ => raise e
       | e as HolbuildProcessGroup.Error _ => raise e
       | e => die ("command failed: " ^ command ^ ": " ^ General.exnMessage e)

fun command_output command =
  command_output_using HolbuildProcessGroup.run_shell_output command

fun run_in_dir_succeeded run_command dir command =
  OS.Process.isSuccess (run_command ("cd " ^ quote dir ^ " && " ^ command))

fun run_in_dir run_command dir command =
  if run_in_dir_succeeded run_command dir command then ()
  else die ("HOL build command failed in " ^ dir ^ ": " ^ command)

fun trim text =
  let
    fun ws c = Char.isSpace c
    val n = size text
    fun left i = if i < n andalso ws (String.sub(text, i)) then left (i + 1) else i
    fun right i = if i >= 0 andalso ws (String.sub(text, i)) then right (i - 1) else i
    val l = left 0
    val r = right (n - 1)
  in if r < l then "" else String.substring(text, l, r - l + 1) end

fun poly_command () = Option.getOpt(OS.Process.getEnv "HOLBUILD_POLY", "poly")
fun memo_by cache arg f () =
  let
    val a = arg ()
    fun compute () = let val value = f a in cache := SOME (a, value); value end
  in
    case !cache of
        SOME (cached, value) => if cached = a then value else compute ()
      | NONE => compute ()
  end

fun resolve_poly_executable poly =
  case HolbuildToolchainProbeCache.resolve_executable poly of
      SOME path => path
    | NONE => FS.fullPath (trim (command_output ("command -v " ^ quote poly)))

val poly_executable_path = memo_by (ref NONE) poly_command resolve_poly_executable

fun checked_poly_version poly success output =
  if success then trim output else die ("command failed: " ^ quote poly ^ " -v\n" ^ output)

local
val track_poly = ref false
val version_probe = memo_by (ref NONE) poly_command (fn poly =>
  let
    val executable = HolbuildToolchainProbeCache.resolve_executable poly
    val observed = if !track_poly then
        let val path = poly_executable_path ()
        in Option.map (fn stamp => (path, stamp)) (HolbuildStatCache.regular_ident path) end
      else NONE
    fun probe () =
      let val run = HolbuildSpawn.run {program = poly, args = ["-v"], stderr = HolbuildSpawn.Merge}
      in checked_poly_version poly (HolbuildSpawn.succeeded run) (#output run) end
    val version =
      case executable of
          SOME path => HolbuildToolchainProbeCache.poly_version path probe
        | NONE => probe ()
    val selection = Option.mapPartial (fn (path, stamp) =>
      if resolve_poly_executable poly = path andalso HolbuildStatCache.regular_ident path = SOME stamp
      then SOME (path, stamp) else NONE) observed
      handle Error _ => NONE | OS.SysErr _ => NONE
  in
    {version = version, selection = selection}
  end)
in
fun track_poly_selection () = track_poly := true
fun poly_version () = #version (version_probe ())
fun selected_poly () =
  case #selection (version_probe ()) of
      SOME (path, stamp) =>
        if HolbuildStatCache.regular_ident path = SOME stamp then SOME (path, stamp) else NONE
    | NONE => NONE
end

(* poly -v prints "Poly/ML 5.9.2 Release    RTS version: Arm64-5.9.2 (Git
   version v5.9.2)".  release is the text before "RTS version:", without the
   architecture, which does not reach theory output.  rts is the RTS token: the
   release, which Poly/ML checks when it loads an exported heap, and the
   architecture variant (X86_64, compact X86_64_32, Portable), which it does
   not.  An unrecognised line is kept whole. *)
fun poly_version_parts version =
  let val (head, rest) = Substring.position "RTS version:" (Substring.full version)
      val rts =
        if Substring.isEmpty rest then version
        else
          case String.tokens Char.isSpace
                 (Substring.string (Substring.triml (size "RTS version:") rest)) of
              token :: _ => token
            | [] => version
  in
    {release = trim (Substring.string head), rts = rts}
  end

(* The local toolchain key names what a built toolchain depends on:
   - rev: the HOL sources (a full commit, which names the same sources in
     every repository that has it, so the git URL adds nothing);
   - build_args: the build sequence, helpdocs and kernel;
   - poly_rts: the Poly/ML runtime release and architecture variant that the
     exported heaps need;
   - poly_path: the resolved poly executable, whose install directory HOL's
     configure bakes in and whose lib directory HOL's executables load
     libpolyml from.  Spellings of HOLBUILD_POLY that resolve to one
     executable share a toolchain.
   It is part of the remote archive identity, so nothing here may split on
   differences that leave a restored toolchain working. *)
fun key_material_using version {git = _, rev, kernel_variant} =
  String.concatWith "\n"
    ([format_version, "rev=" ^ rev,
      "poly_rts=" ^ #rts (poly_version_parts version),
      "poly_path=" ^ poly_executable_path ()] @
     HolbuildHolToolchainConfig.key_material_fields (toolchain_config kernel_variant))

fun key_material req = key_material_using (poly_version ()) req
fun key req = HolbuildHash.string_sha256 (key_material req)
fun lexical_absolute path =
  Path.mkCanonical
    (if Path.isAbsolute path then path
     else Path.mkAbsolute {path = path, relativeTo = FS.getDir ()})

fun toolchains_dir () = Path.concat(lexical_absolute (cache_root ()), "hol-toolchains")
fun entry_dir_for_key k = Path.concat(toolchains_dir (), k)
fun holdir_for_key k = Path.concat(entry_dir_for_key k, "hol")
fun manifest_for_key k = Path.concat(entry_dir_for_key k, "manifest")
fun hol_source_manifest_for_key k = Path.concat(entry_dir_for_key k, "hol-source.manifest.toml")
fun hol_source_members_for_key k = Path.concat(entry_dir_for_key k, "hol-source.members")
fun theory_toolchain_for_key k = Path.concat(entry_dir_for_key k, "theory-toolchain")
fun ok_for_key k = Path.concat(entry_dir_for_key k, "build.ok")
fun analysers_dir_for_key k = Path.concat(entry_dir_for_key k, "analysers")
fun analyser_dir_for_key k ak = Path.concat(analysers_dir_for_key k, ak)
fun analyser_bin_for_key k ak = Path.concat(Path.concat(analyser_dir_for_key k ak, "bin"), "holbuild-hol-analyser")
fun analyser_ok_for_key k ak = Path.concat(analyser_dir_for_key k ak, "build.ok")
fun analyser_manifest_for_key k ak = Path.concat(analyser_dir_for_key k ak, "manifest")
fun locks_dir () = Path.concat(toolchains_dir (), ".locks")
fun lock_dir k = Path.concat(locks_dir (), "hol-toolchain-" ^ k ^ ".lock")

fun mutation_lease_path k = lock_dir k ^ ".mutation"
fun usage_lease_path k = lock_dir k ^ ".usage"
fun last_used_for_key k = Path.concat(entry_dir_for_key k, "last-used")
fun archive_blob_for_key k = Path.concat(entry_dir_for_key k, "archive-blob")
fun published_check_path k = lock_dir k ^ ".published-check"

(* A file here says that K's entry may have a heap this machine never loaded:
   a restore for a remote-only client starts no HOL. It is written before the
   entry changes and removed only after a load or a build, so an interruption
   costs one more load. Outside the entry, no archive can carry it. *)
fun heap_unchecked_path k = lock_dir k ^ ".heap-unchecked"
fun heap_unchecked k = path_exists (heap_unchecked_path k)
fun heap_unchecked_for_holdir holdir = heap_unchecked (Path.file (Path.dir holdir))
fun forget_heap_unchecked k = HolbuildFileUtil.remove_file (heap_unchecked_path k)
fun trash_dir () = Path.concat(toolchains_dir (), ".trash")

fun run_mutation k script =
  HolbuildProcessGroup.run_shell_with_mutation_lease {lease_path = mutation_lease_path k, script = script}

fun run_mutation_output k script =
  HolbuildProcessGroup.run_shell_output_with_mutation_lease {lease_path = mutation_lease_path k, script = script}

(* Toolchain commands may execute checkout code and run in the same child environment as HOL. *)
fun confine run script = run (HolbuildActionSandbox.child_shell script)

(* git over a toolchain checkout: under exec-action the build could have
   written its configuration, so none of it may run a program. *)
fun checkout_git () =
  if HolbuildActionSandbox.active () then
    "GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_OPTIONAL_LOCKS=0 " ^ HolbuildOffline.git_command () ^
    " -c core.fsmonitor=false -c core.hooksPath=/dev/null -c protocol.file.allow=never"
  else HolbuildOffline.git_command ()

fun await_mutation_quiescence k =
  if OS.Process.isSuccess (run_mutation k ":") then ()
  else die ("could not acquire HOL toolchain mutation lease: " ^ mutation_lease_path k)
fun lock_owner_path lock = lock ^ ".owner"

datatype toolchain_lock = ToolchainLock of HolbuildFileLock.t

fun holdir_for_with_kernel req = holdir_for_key (key req)
fun hol_source_manifest_for_holdir holdir = Path.concat(Path.dir holdir, "hol-source.manifest.toml")
fun theory_toolchain_for_holdir holdir = Path.concat(Path.dir holdir, "theory-toolchain")
(* Older toolchain archive writers also exclude the analysers directory. *)
fun base_loaded_for_holdir holdir exact_key =
  Path.concat (Path.concat (analysers_dir_for_key (Path.file (Path.dir holdir)), ".base-loaded"), exact_key)

fun built holdir =
  executable (Path.concat(holdir, "bin/hol")) andalso
  executable (Path.concat(holdir, "bin/Holmake")) andalso
  executable (Path.concat(holdir, "bin/build")) andalso
  readable (Path.concat(holdir, "bin/hol.state"))

fun checkout_status run holdir =
  let
    val git = "GIT_OPTIONAL_LOCKS=0 " ^ checkout_git () ^ " -C " ^ quote holdir
    val sandboxed = HolbuildActionSandbox.active ()
    fun run_git args = command_output_using (confine run) (git ^ args)
    val status = run_git (" status --porcelain --ignored=no" ^
                          (if sandboxed then " --ignore-submodules=all" else ""))
    val lines = String.tokens (fn c => c = #"\n") status
    fun unchanged () =
      let
        val paths = map (fn line => String.extract (line, 3, NONE)) lines
        (* Apostrophes expand at each shell quoting layer. *)
        val pathspecs =
          if size status > 16384 orelse
             List.exists (fn path => String.isPrefix "\"" path orelse String.isSubstring "'" path) paths
          then ""
          else String.concat (map (fn path => " " ^ quote path) paths)
      in
        run_git (" --literal-pathspecs -c diff.autoRefreshIndex=false diff --patch --unified=0" ^
                 " --no-color --no-ext-diff --no-textconv --no-renames" ^
                 (if sandboxed then " --ignore-submodules=all" else " --ignore-submodules=none") ^
                 " HEAD --" ^ pathspecs) = ""
      end
  in
    (* Compare content and mode when hard-link churn can race Git's status scans. *)
    if not (null lines) andalso List.all (String.isPrefix " M ") lines andalso unchanged () then ""
    else trim status
  end
fun dirty_status k = checkout_status (run_mutation_output k)
fun clean k holdir = dirty_status k holdir = ""

fun effective_build_args kernel_variant holdir =
  let val config = toolchain_config kernel_variant
  in
    case HolbuildHolToolchainConfig.required_sequence_file config of
        NONE => HolbuildHolToolchainConfig.build_args_text config
      | SOME rel =>
          if readable (Path.concat(holdir, rel)) then
            HolbuildHolToolchainConfig.build_args_text config
          else
            (TextIO.output
               (TextIO.stdErr,
                "holbuild: warning: selected HOL revision does not provide " ^ rel ^
                "; falling back to full HOL build\n");
             HolbuildHolToolchainConfig.full_build_args_text config)
  end

fun generate_hol_source_manifest k =
  HolbuildHolSourceManifest.generate
    {holdir = holdir_for_key k,
     manifest_path = hol_source_manifest_for_key k,
     members_path = hol_source_members_for_key k,
     run_command = confine (run_mutation_output k)}
  handle HolbuildHolSourceManifest.Error msg => die msg

fun hol_source_manifest_built k =
  let
    val path = hol_source_manifest_for_key k
    val input = TextIO.openIn path
    val first = TextIO.inputLine input
    val _ = TextIO.closeIn input
  in
    first = SOME ("# " ^ HolbuildBuiltinManifests.hol_source_manifest_version ^ "\n")
  end
  handle _ => false

(* The theory toolchain identity names what theory and library actions see of
   a toolchain: the HOL sources, how they were built, and the Poly/ML release.
   Theory objects are a function of these, while bin/hol and hol.state differ
   on every build, so theory action keys use this identity and runnable
   artifacts keep the exact toolchain key. *)

fun hol_source_files holdir =
  let
    fun visit rel acc =
      let val stream = FS.openDir (Path.concat(holdir, rel))
          fun child name = if rel = "" then name else Path.concat(rel, name)
          fun loop acc =
            case FS.readDir stream of
                NONE => acc
              | SOME ".git" => loop acc
              | SOME name =>
                  let val path = Path.concat(holdir, child name)
                  in
                    if not (FS.isLink path) andalso FS.isDir path then loop (visit (child name) acc)
                    else loop (child name :: acc)
                  end
      in
        (loop acc before FS.closeDir stream) handle e => (FS.closeDir stream; raise e)
      end
  in
    visit "" []
  end

fun hol_source_identity holdir rels =
  let
    fun is_link rel = FS.isLink (Path.concat(holdir, rel))
    val (links, files) = List.partition is_link rels
    val file_hashes =
      ListPair.zip (files, HolbuildHash.files_sha256 (map (fn rel => Path.concat(holdir, rel)) files))
    val link_hashes =
      map (fn rel => (rel, "symlink:" ^ FS.readLink (Path.concat(holdir, rel)))) links
    val entries =
      List.foldl (fn ((rel, hash), acc) => Binarymap.insert(acc, rel, hash))
                 (Binarymap.mkDict String.compare) (file_hashes @ link_hashes)
  in
    HolbuildHash.string_sha256
      (String.concat (map (fn (rel, hash) => rel ^ "\t" ^ hash ^ "\n") (Binarymap.listItems entries)))
  end
  handle OS.SysErr (msg, _) => die ("could not hash HOL sources in " ^ holdir ^ ": " ^ msg)

fun theory_toolchain_text kernel_variant hol_source =
  let val config = toolchain_config kernel_variant
      val material =
        HolbuildKVCodec.render
          [theory_toolchain_format,
           "hol_source=" ^ hol_source,
           "build_args=" ^ HolbuildHolToolchainConfig.build_args_text config,
           "kernel_variant=" ^ HolbuildHolToolchainConfig.kernel_variant_name kernel_variant,
           "poly=" ^ #release (poly_version_parts (poly_version ()))]
  in
    material ^ "key=" ^ HolbuildHash.string_sha256 material ^ "\n"
  end

fun parse_theory_toolchain_key path text =
  case HolbuildKVCodec.find "key" (HolbuildKVCodec.lines text) of
      SOME key =>
        if HolbuildHash.valid_sha256 key then key else die ("malformed theory toolchain key in " ^ path)
    | NONE => die ("missing theory toolchain key in " ^ path)

fun theory_toolchain_built k =
  (ignore (parse_theory_toolchain_key "" (HolbuildFileUtil.read_text (theory_toolchain_for_key k))); true)
  handle _ => false

fun theory_toolchain_key_for_holdir holdir =
  let val path = theory_toolchain_for_holdir holdir
      val text = HolbuildFileUtil.read_text path
                 handle IO.Io _ => die ("HOL toolchain has no theory toolchain identity: " ^ path)
  in
    parse_theory_toolchain_key path text
  end

fun validate_entry req k =
  let val dir = entry_dir_for_key k
      val holdir = holdir_for_key k
      fun invalid message =
        (HolbuildOffline.require_online ("repair HOL toolchain " ^ #rev req ^ " at " ^ holdir);
         die message)
  in
    if not (path_exists dir) then false
    else if not (path_exists (ok_for_key k)) then false
    else if not (built holdir) then
      invalid ("broken HOL toolchain cache entry: " ^ dir ^ "\nremove it with: rm -rf " ^ quote dir)
    else if not (path_exists (Path.concat(holdir, ".git"))) then false
    (* Under exec-action every action reads a built toolchain and none can
       write it, so its checkout is as clean as when build.ok was written. *)
    else if HolbuildActionSandbox.active () then true
    else
      let val output = dirty_status k holdir
      in
        if output = "" then true
        else invalid ("dirty HOL toolchain cache entry: " ^ dir ^ "\n" ^ output ^ "\nremove it with: rm -rf " ^ quote dir)
      end
  end


fun current_lock_owner lock =
  SOME (HolbuildFileUtil.read_text (lock_owner_path lock)) handle _ => NONE

fun lock_owner_for command =
  HolbuildKVCodec.render
    ["holbuild-hol-toolchain-lock-v1",
     "command=" ^ command,
     "pid=" ^ HolbuildFileLock.current_pid_text (),
     "cwd=" ^ FS.getDir (),
     "host=" ^ HolbuildFileLock.current_host (),
     "started=" ^ Time.toString (Time.now ())]

fun lock_owner () = lock_owner_for "bootstrap HOL toolchain"

fun unavailable_lock_owner () =
  HolbuildKVCodec.render
    ["holbuild-hol-toolchain-lock-v1",
     "command=unknown",
     "pid=unknown",
     "cwd=unknown"]

fun try_acquire_lock_path lock =
  HolbuildFileLock.try_acquire_path {path = lock, obsolete_kind = SOME "HOL toolchain"}
  handle HolbuildFileLock.Error msg => raise Error ("could not acquire HOL toolchain cache lock: " ^ msg)

fun signal_test_lock_event variable =
  case OS.Process.getEnv variable of
      NONE => ()
    | SOME path => HolbuildFileUtil.write_text path "observed\n"

(* Waiting for the toolchain lock has no deadline: a bootstrap holds it for as
   long as the HOL build takes, and the lock is an fcntl lock, which the kernel
   drops when its owner exits however it exits. A caller that wants a bound
   applies its own timeout; a killed waiter holds no toolchain lock. *)
val lock_wait_report_interval = Time.fromSeconds 30

fun report_lock_wait lock_path waited =
  let
    val owner = Option.getOpt(current_lock_owner lock_path, unavailable_lock_owner ())
    fun field name = name ^ "=" ^ Option.getOpt(HolbuildFileLock.owner_value name owner, "unknown")
  in
    TextIO.output
      (TextIO.stdErr,
       "holbuild: waiting " ^ LargeInt.toString (Time.toSeconds waited) ^
       "s for HOL toolchain lock held by " ^
       String.concatWith " " [field "pid", field "host", field "command"] ^ "\n" ^
       "  lock: " ^ lock_path ^ "\n");
    TextIO.flushOut TextIO.stdErr
  end

fun acquire_lock k =
  let
    val lock_path = lock_dir k
    fun acquired lock =
      ((HolbuildFileUtil.write_text (lock_owner_path lock_path) (lock_owner ());
        ToolchainLock lock)
       handle e => (HolbuildFileLock.release lock; raise e))
    val started = Time.now ()
    fun wait next_report =
      let
        val now = Time.now ()
        val next_report =
          if Time.<(now, next_report) then next_report
          else
            (report_lock_wait lock_path (Time.-(now, started));
             Time.+(now, lock_wait_report_interval))
      in
        OS.Process.sleep (Time.fromSeconds 1);
        case try_acquire_lock_path lock_path of
            SOME lock => acquired lock
          | NONE => wait next_report
      end
  in
    case try_acquire_lock_path lock_path of
        SOME lock => acquired lock
      | NONE => (signal_test_lock_event "HOLBUILD_TEST_TOOLCHAIN_LOCK_WAITING"; wait started)
  end

fun release_lock (ToolchainLock lock) =
  (HolbuildFileUtil.remove_file (lock_owner_path (HolbuildFileLock.path lock));
   HolbuildFileLock.release lock)

val write_file = HolbuildFileUtil.write_text

(* Every command that uses a toolchain holds a shared usage lease on it until
   the process exits, so toolchain GC never removes an entry in use. fcntl
   locks are dropped when the process closes any descriptor for the lease
   file, so each key is leased at most once per process and never released. *)
val held_usage_leases = ref ([] : (string * HolbuildFileLock.t) list)

fun holds_usage_lease k = List.exists (fn (held, _) => held = k) (!held_usage_leases)

fun exact_key_cache_path holdir variant =
  let
    val k = Path.file (Path.dir holdir)
  in
    if holds_usage_lease k andalso path_exists (ok_for_key k) andalso
       FS.fullPath holdir = FS.fullPath (holdir_for_key k) then
      SOME (Path.concat (analysers_dir_for_key k, ".exact-key/" ^ variant))
    else NONE
  end
  handle OS.SysErr _ => NONE

fun hold_usage_lease_using acquire k =
  if holds_usage_lease k then ()
  else
    let
      val lease = acquire {path = usage_lease_path k}
                  handle HolbuildFileLock.Error msg =>
                    die ("could not acquire HOL toolchain usage lease: " ^ msg)
    in
      held_usage_leases := (k, lease) :: !held_usage_leases
    end

val hold_usage_lease = hold_usage_lease_using HolbuildFileLock.acquire_shared_path_wait

fun touch_last_used k =
  let
    open Posix.FileSys
    val path = last_used_for_key k
    val mode = S.flags [S.irusr, S.iwusr, S.irgrp, S.iwgrp, S.iroth, S.iwoth]
  in
    utime (path, NONE)
    handle OS.SysErr (_, SOME code) =>
      if code = Posix.Error.noent then Posix.IO.close (createf (path, O_WRONLY, O.excl, mode)) else ()
  end
  handle OS.SysErr _ => ()

fun analyser_source_dir () =
  case OS.Process.getEnv "HOLBUILD_ANALYSER_SRC" of
      SOME path => path
    | NONE => Path.concat(HolbuildRuntimePaths.runtime_root (), "sml/analyser")

fun analyser_source_hash_with hash dir =
  HolbuildHash.string_sha256
    (String.concatWith "\n"
       (map (fn rel => rel ^ "=" ^ hash (Path.concat(dir, rel))) analyser_source_files))

val analyser_source_hash = memo_by (ref NONE) analyser_source_dir
  (analyser_source_hash_with HolbuildHash.file_sha256)

fun analyser_key_material () =
  String.concatWith "\n"
    [analyser_format_version,
     "protocol=" ^ analyser_protocol_version,
     "source_hash=" ^ analyser_source_hash ()]

fun analyser_key () = HolbuildHash.string_sha256 (analyser_key_material ())
fun analyser_path_for_toolchain_key k = analyser_bin_for_key k (analyser_key ())
fun analyser_path_for_holdir holdir = analyser_path_for_toolchain_key (Path.file (Path.dir holdir))

(* The analyser's answers depend on the HOL sources it is compiled against and
   on its own sources.  Not on the kernel variant or the build sequence, so
   stdknl and trknl builds share a project's dependency caches. *)
fun analyser_identity_for_holdir holdir =
  let val path = theory_toolchain_for_holdir holdir
      val text = HolbuildFileUtil.read_text path
                 handle IO.Io _ => die ("HOL toolchain has no theory toolchain identity: " ^ path)
  in
    case HolbuildKVCodec.find "hol_source" (HolbuildKVCodec.lines text) of
        SOME source => HolbuildHash.string_sha256 ("hol_source=" ^ source ^ "\nanalyser=" ^ analyser_key ())
      | NONE => die ("missing HOL source identity in " ^ path)
  end

fun analyser_for_holdir holdir =
  {path = analyser_path_for_holdir holdir, identity = analyser_identity_for_holdir holdir}

fun analyser_built k ak =
  executable (analyser_bin_for_key k ak) andalso path_exists (analyser_ok_for_key k ak)

fun polyc_command () = Option.getOpt(OS.Process.getEnv "HOLBUILD_POLYC", "polyc")

fun build_analyser k =
  let
    val ak = analyser_key ()
    val out = analyser_bin_for_key k ak
    fun compile () =
      let
        val hol = holdir_for_key k
        val src = analyser_source_dir ()
        val temp = HolbuildTempPath.near out ".tmp"
      in
        (HolbuildFileUtil.ensure_parent out;
         run_in_dir (confine HolbuildProcessGroup.run_shell) hol
           ("HOLBUILD_HOLDIR=" ^ quote hol ^ " " ^
            "HOLBUILD_ANALYSER_SRC=" ^ quote src ^ " " ^
            quote (polyc_command ()) ^ " -o " ^ quote temp ^ " " ^
            quote (Path.concat(src, "holbuild-hol-analyser-script.sml")));
         if executable temp then () else die ("analyser build did not produce executable: " ^ temp);
         write_file (analyser_manifest_for_key k ak) (analyser_key_material () ^ "\nkey=" ^ ak ^ "\n");
         HolbuildFileUtil.rename_replace {old = temp, new = out};
         write_file (analyser_ok_for_key k ak) "ok\n")
        handle e => (HolbuildFileUtil.remove_file temp; raise e)
      end
  in
    if analyser_built k ak then out
    else
      let
        val lock = HolbuildFileLock.acquire_exclusive_path_wait
          {path = lock_dir k ^ ".analyser-" ^ ak}
      in
        ((if analyser_built k ak then () else compile ())
         before HolbuildFileLock.release lock)
        handle e => (HolbuildFileLock.release lock; raise e);
        out
      end
  end

local
  val mutex = Mutex.mutex ()
  fun query program args =
    let val result = HolbuildSpawn.run {program = program, args = args, stderr = HolbuildSpawn.Merge}
    in if HolbuildSpawn.succeeded result then trim (#output result) else "unavailable" end
    handle OS.SysErr _ => "unavailable"
  val identify = memo_by (ref NONE) (fn () => ())
    (fn () => {os = query "uname" ["-s"], arch = query "uname" ["-m"],
               libc = query "getconf" ["GNU_LIBC_VERSION"]})
in
  fun platform_identity () =
    (Mutex.lock mutex;
     (identify () before Mutex.unlock mutex) handle e => (Mutex.unlock mutex; raise e))
end

(* HOL's configure records its build directory as getcwd reports it, with
   symlinks resolved, and bakes it into executables, heaps and sigobj links.
   The archive identity therefore names the physical path, so cache roots
   reached through different symlinks share an archive exactly when their
   toolchains would be installed in the same place. *)
fun physical_holdir_for_key k =
  (ensure_dir (toolchains_dir ());
   Path.concat(Path.concat(FS.fullPath (toolchains_dir ()), k), "hol"))

(* What a restored toolchain must share with the one that was published:
   - toolchain-key: how it was built and against which Poly/ML runtime
     (key_material);
   - holdir: the installation path baked into the build;
   - platform-os, platform-arch: executables and heaps are native code;
   - platform-libc: bin/hol and the Poly/ML runtime link against the host C
     library.
   The restored toolchain runs only the host's libpolyml, never bin/poly, so
   the poly executable's bytes are not part of it.  The analyser is not
   archived: it is rebuilt against the restored toolchain under its own key,
   so analyser changes do not split archives. *)
fun archive_identity k =
  let val {os, arch, libc} = platform_identity ()
  in
    String.concatWith "\n"
      [HolbuildToolchainArchive.archive_format,
       "toolchain-key=" ^ k,
       "holdir=" ^ physical_holdir_for_key k,
       "platform-os=" ^ os,
       "platform-arch=" ^ arch,
       "platform-libc=" ^ libc]
  end

(* Set when --remote-only stops for a reason a local build would get past;
   holbuild then exits with status 75 (EX_TEMPFAIL), so that whoever ran it
   can tell such a stop from an error and build locally instead. *)
val local_build_needed = ref false

local
  val starts = ref 0
  val mutex = Mutex.mutex ()
in
fun note_hol_start () =
  (Mutex.lock mutex; starts := !starts + 1; Mutex.unlock mutex)

fun local_hol_starts () =
  (Mutex.lock mutex; !starts before Mutex.unlock mutex)
end

fun build_entry jobs req k =
  let
    val _ = HolbuildOffline.require_online ("prepare HOL toolchain " ^ #rev req ^ " at " ^ holdir_for_key k)
    val final = entry_dir_for_key k
    val hol = holdir_for_key k
    val material = key_material req
    val run_command = run_mutation k
    val display_url = HolbuildRemoteCacheConfig.node_identity (#git req)
    val has_userinfo = display_url <> #git req
    fun git_failure operation = "could not " ^ operation ^ " HOL " ^ #rev req ^ " from " ^ display_url
    (* -j only sets bin/build's concurrency; it stays out of the key. *)
    val jobs_arg = case jobs of NONE => "" | SOME n => "-j " ^ Int.toString n ^ " "
    (* A clone brings in only branches and tags; a pinned commit on neither
       is fetched by hash. *)
    val rev_commit = #rev req ^ "^{commit}"
    (* exec-action fetches the exact commit with the worker's hardened git,
       never the user's configuration, and checks out nothing else first. *)
    fun hardened_fetch () =
      let
        val run = HolbuildActionSandbox.hardened_git {home = "/nonexistent", protocol = "https:file"}
        fun git args =
          let val result = run args
          in
            if HolbuildSpawn.succeeded result then #output result
            else die (git_failure "fetch" ^ (if has_userinfo then "" else ":\n" ^ #output result))
          end
      in
        ignore (git ["clone", "--quiet", "--no-checkout", "--no-hardlinks", "--no-recurse-submodules",
                     "--", #git req, hol]);
        if HolbuildSpawn.succeeded (run ["-C", hol, "cat-file", "-e", rev_commit]) then ()
        else ignore (git ["-C", hol, "fetch", "--quiet", "--no-tags", "--no-recurse-submodules",
                          "--", "origin", #rev req]);
        ignore (git ["-C", hol, "checkout", "--quiet", "--detach", #rev req]);
        if trim (git ["-C", hol, "rev-parse", "--verify", "HEAD^{commit}"]) = #rev req then ()
        else die ("HOL checkout is not commit " ^ #rev req ^ ": " ^ hol);
        (* Later status checks run read-only and cannot refresh the index. *)
        ignore (git ["-C", hol, "update-index", "-q", "--refresh"])
      end
    fun fetch () =
      (ensure_dir (toolchains_dir ());
       if path_exists final then remove_tree run_command final else ();
       ensure_dir final;
       if HolbuildActionSandbox.active () then hardened_fetch ()
       else
         let
           val git = HolbuildOffline.git_command ()
           fun run_git dir operation args =
             let val command = git ^ " " ^ operation ^ " " ^ args
             in
               if not has_userinfo then run_in_dir run_command dir command
               else if run_in_dir_succeeded run_command dir (command ^ " >/dev/null 2>&1") then ()
               else die (git_failure operation)
             end
         in
           run_git final "clone" (quote (#git req) ^ " " ^ quote hol);
           if HolbuildSpawn.succeeded (HolbuildOffline.git_run ["-C", hol, "cat-file", "-e", rev_commit]) then ()
           else run_git hol "fetch" ("origin " ^ quote (#rev req));
           run_git hol "checkout" ("--detach " ^ quote (#rev req))
         end)
    (* Under exec-action the build writes only its tree and never sees the
       repository: .git waits beside it, and whatever the build put in its
       place is discarded before it returns. *)
    val git_dir = Path.concat(hol, ".git")
    val git_aside = Path.concat(final, ".git-bootstrap")
    val build_command = confine run_command
    fun bootstrap f =
      if not (HolbuildActionSandbox.active ()) then f ()
      else
        (FS.rename {old = git_dir, new = git_aside};
         f ();
         HolbuildRemoveTree.remove_untrusted_strict git_dir;
         FS.rename {old = git_aside, new = git_dir})
    fun build () =
      let
        val _ = fetch ()
        val hol_source = hol_source_identity hol (hol_source_files hol)
      in
        bootstrap (fn () =>
          (run_in_dir build_command hol (quote (poly_command ()) ^ " --script tools/smart-configure.sml");
           note_hol_start ();
           run_in_dir build_command hol
             ("bin/build " ^ jobs_arg ^ effective_build_args (#kernel_variant req) hol)));
        if built hol then () else die ("HOL build did not produce bin/hol, bin/Holmake, bin/build, and bin/hol.state in " ^ hol);
        generate_hol_source_manifest k;
        if clean k hol then () else die ("HOL build left dirty checkout: " ^ hol ^ "\n" ^ dirty_status k hol);
        write_file (manifest_for_key k) (material ^ "\nkey=" ^ k ^ "\n");
        write_file (theory_toolchain_for_key k) (theory_toolchain_text (#kernel_variant req) hol_source);
        write_file (ok_for_key k) "ok\n";
        forget_heap_unchecked k;
        hol
      end
  in
    build () handle e => (remove_tree run_command final; raise e)
  end

fun wait_test_gate variable =
  case OS.Process.getEnv variable of
      NONE => ()
    | SOME path => ignore (HolbuildFileUtil.read_text path)

fun heap_loads_using run k =
  let
    val holdir = holdir_for_key k
    val hol = Path.concat(holdir, "bin/hol")
    val state = Path.concat(holdir, "bin/hol.state")
    val command =
      quote hol ^ " --noconfig --holstate " ^ quote state ^
      " </dev/null >/dev/null 2>&1"
  in
    OS.Process.isSuccess (confine run command)
  end

val run_heap_load = HolbuildProcessGroup.run_shell_inheriting_checked NONE NONE note_hol_start
val heap_loads = heap_loads_using run_heap_load

fun confirm_heap run k =
  not (heap_unchecked k) orelse (heap_loads_using run k andalso (forget_heap_unchecked k; true))

fun confirm_heap_checking check_running =
  confirm_heap (fn script =>
    (note_hol_start (); #status (HolbuildProcessGroup.run_shell_output_checking check_running script)))

fun buildhol_command options kernel_variant =
  String.concatWith " "
    ("holbuild buildhol" :: options @ HolbuildHolToolchainConfig.kernel_variant_args kernel_variant)

fun unstartable kernel_variant k =
  let val dir = entry_dir_for_key k
  in
    die ("the HOL restored at " ^ dir ^ " does not start on this machine\n" ^
         "replace it with: " ^ buildhol_command ["--restore-only"] kernel_variant ^ "\n" ^
         "or remove it with: rm -rf " ^ quote dir)
  end

fun complete_toolchain_contents {load_heap} k =
  let val holdir = holdir_for_key k
  in
    built holdir andalso
    theory_toolchain_built k andalso
    (not load_heap orelse heap_loads k) andalso
    clean k holdir
  end

(* A check of a restored toolchain could not run, as when git fails, so it
   says nothing about the archive. *)
exception Unchecked of string

fun warn_restore message =
  HolbuildBoundedOutput.text (TextIO.stdErr,
    "holbuild: warning: remote HOL toolchain restore failed; building locally: " ^
    message ^ "\n")

fun warn_publish message =
  HolbuildBoundedOutput.text (TextIO.stdErr,
    "holbuild: warning: could not publish HOL toolchain to remote cache: " ^
    message ^ "\n")

fun archive_error_message error =
  case error of
      HolbuildToolchainArchive.Error message => message
    | HolbuildToolchainArchive.Rejected message => message
    | HolbuildRemoteCache.Error message => message
    | Error message => message
    | Unchecked message => message
    | _ => General.exnMessage error

fun cleanup_restore_state k =
  let val final = entry_dir_for_key k
  in
    HolbuildToolchainArchive.cleanup_staging final;
    if path_exists final andalso not (path_exists (ok_for_key k) andalso theory_toolchain_built k) then
      remove_tree (run_mutation k) final
    else ()
  end

(* Rejected: the remote's archive for this identity is bad (see
   HolbuildToolchainArchive.Rejected); a local build then replaces it.
   NotRestored covers no remote, no archive, and failing to fetch one. *)
datatype restore_outcome = Restored | NotRestored | Rejected

fun record_archive_blob k hash = write_file (archive_blob_for_key k) (hash ^ "\n")

fun recorded_archive_blob k =
  SOME (trim (HolbuildFileUtil.read_text (archive_blob_for_key k))) handle IO.Io _ => NONE

fun check_installed check k =
  let val failed = "restored HOL toolchain failed final validation"
  in
    signal_test_lock_event "HOLBUILD_TEST_TOOLCHAIN_RENAMED";
    wait_test_gate "HOLBUILD_TEST_TOOLCHAIN_RENAMED_GATE";
    if complete_toolchain_contents check k handle Error reason => raise Unchecked (failed ^ ": " ^ reason)
    then ()
    else raise HolbuildToolchainArchive.Rejected failed
  end

fun restore_entry k =
  let
    val _ = HolbuildOffline.require_online ("restore HOL toolchain at " ^ holdir_for_key k)
    fun restore url =
      case HolbuildToolchainArchive.restore
             {remote = HolbuildRemoteCache.remote url, identity = archive_identity k,
              final_dir = entry_dir_for_key k} of
          SOME hash =>
            (check_installed {load_heap = true} k;
             record_archive_blob k hash;
             write_file (ok_for_key k) "ok\n";
             forget_heap_unchecked k;
             Restored)
        | NONE => NotRestored
  in
    cleanup_restore_state k;
    case HolbuildRemoteCacheConfig.url () of
        NONE => NotRestored
      | SOME url =>
          (restore url
           handle error as HolbuildRemoteCache.Unavailable _ => (cleanup_restore_state k; raise error)
                | error =>
             (cleanup_restore_state k;
              warn_restore (archive_error_message error);
              case error of
                  HolbuildToolchainArchive.Rejected _ => Rejected
                | Unchecked _ => Rejected
                | _ => NotRestored))
  end

(* A remote worker runs only on the toolchain bytes the remote holds, so that
   every worker has the same ones: when another build's archive won the
   publish, it discards its own build and restores that archive. *)
val adopt_published_archive = ref false

(* A worker drops an unpublished build on an outage so a retry can't use bytes absent from the remote. *)
fun publish_entry {replace} k =
  case HolbuildRemoteCacheConfig.url () of
      NONE => true
    | SOME url =>
        ((if path_exists (ok_for_key k) andalso complete_toolchain_contents {load_heap = true} k then
            case HolbuildToolchainArchive.publish
                   {remote = HolbuildRemoteCache.remote url,
                    identity = archive_identity k,
                    entry_dir = entry_dir_for_key k,
                    replace = replace} of
                SOME hash => (record_archive_blob k hash; true)
              | NONE => false
          else die "HOL toolchain is not complete enough to publish")
         handle error as HolbuildRemoteCache.Unavailable _ =>
                  (if !adopt_published_archive then
                     remove_tree (run_mutation k) (entry_dir_for_key k)
                   else ();
                   raise error)
              | error => (warn_publish (archive_error_message error); false))

fun adopt_published_entry k =
  (remove_tree (run_mutation k) (entry_dir_for_key k);
   case restore_entry k of
       Restored => ()
     | _ => die "could not restore the published HOL toolchain archive")

datatype publication = NoPublication | Publish of {replace : bool}

fun restore_or_build_entry jobs req k =
  (HolbuildOffline.require_online ("prepare HOL toolchain " ^ #rev req ^ " at " ^ holdir_for_key k);
  case restore_entry k of
      Restored => NoPublication
    | outcome =>
        (signal_test_lock_event "HOLBUILD_TEST_TOOLCHAIN_LOCAL_FALLBACK";
         wait_test_gate "HOLBUILD_TEST_TOOLCHAIN_LOCAL_FALLBACK_GATE";
         ignore (build_entry jobs req k);
         Publish {replace = outcome = Rejected}))

fun restore_replaced k {final, aside} =
  (if path_exists final then remove_tree (run_mutation k) final else ();
   FS.rename {old = aside, new = final})

(* Recover an interrupted swap while holding the toolchain lock, before cleaning staging. *)
fun recover_replaced k =
  let
    val final = entry_dir_for_key k
    val aside = HolbuildToolchainArchive.replaced_path final
  in
    if path_exists aside andalso not (path_exists (ok_for_key k)) then
      restore_replaced k {final = final, aside = aside}
    else ()
  end

fun finish_entry jobs req k =
  let
    val _ = recover_replaced k
    val publication =
      if validate_entry req k andalso theory_toolchain_built k then
        (signal_test_lock_event "HOLBUILD_TEST_TOOLCHAIN_REVALIDATED";
         NoPublication)
      else restore_or_build_entry jobs req k
    val _ = if hol_source_manifest_built k then () else generate_hol_source_manifest k
    (* The analyser is not archived, so its build cannot stop publication. *)
    val _ =
      case publication of
          NoPublication => ()
        | Publish replace =>
            if publish_entry replace k orelse not (!adopt_published_archive) then ()
            else adopt_published_entry k
    val _ = ignore (build_analyser k)
  in
    holdir_for_key k
  end

(* F () with this process's usage lease on K made exclusive, which needs no
   other process to hold one; NONE, without waiting, when another does.  The
   lease is shared again afterwards, never released in between (fcntl drops
   a process's lock when it closes any descriptor of the file). *)
fun with_exclusive_lease k f =
  case List.find (fn (held, _) => held = k) (!held_usage_leases) of
      NONE => NONE
    | SOME (_, lease) =>
        if HolbuildFileLock.try_exclusive lease then
          (SOME (f ()) before HolbuildFileLock.make_shared lease)
          handle e => (HolbuildFileLock.make_shared lease; raise e)
        else NONE

fun with_toolchain_lock_now k f =
  case try_acquire_lock_path (lock_dir k) of
      NONE => NONE
    | SOME lock =>
        let val build_lock = ToolchainLock lock
        in
          (HolbuildFileUtil.write_text (lock_owner_path (lock_dir k)) (lock_owner_for "replace HOL toolchain");
           SOME (f ()) before release_lock build_lock)
          handle e => (release_lock build_lock; raise e)
        end

(* Keep the old entry through setup so a failed swap can roll back. After it goes to trash,
   write build.ok last. A kill in between makes the next use restore from the remote.
   HASH names the remote blob the archive came from, if it came from one. *)
fun install_archive_entry (check as {load_heap}) k {hash, staging_dir} =
  let
    val final = entry_dir_for_key k
    val replacing = path_exists final
    val aside = HolbuildToolchainArchive.replaced_path final
    val trash = Path.concat(trash_dir (), k ^ "." ^ HolbuildFileLock.current_pid_text () ^ ".replaced")
    fun put_back () =
      if path_exists aside then restore_replaced k {final = final, aside = aside}
      else if not replacing then remove_tree (run_mutation k) final
      else ()
  in
    if load_heap then () else write_file (heap_unchecked_path k) "";
    (if replacing then FS.rename {old = final, new = aside} else ();
     HolbuildToolchainArchive.install_staged {staging_dir = staging_dir, final_dir = final};
     check_installed check k;
     if hol_source_manifest_built k then () else generate_hol_source_manifest k;
     ignore (build_analyser k);
     signal_test_lock_event "HOLBUILD_TEST_TOOLCHAIN_REPLACE_COMPLETED";
     wait_test_gate "HOLBUILD_TEST_TOOLCHAIN_REPLACE_COMPLETED_GATE";
     Option.app (record_archive_blob k) hash;
     if replacing then
       (ensure_dir (trash_dir ());
        if path_exists trash then remove_tree (run_mutation k) trash else ();
        FS.rename {old = aside, new = trash})
     else ())
    handle e => (put_back (); raise e);
    write_file (ok_for_key k) "ok\n";
    if load_heap then forget_heap_unchecked k else ();
    if replacing then remove_tree (run_mutation k) trash else ()
  end

val published_check_interval = Time.fromSeconds 600

fun published_checked_recently k =
  Time.<(Time.-(Time.now (), FS.modTime (published_check_path k)), published_check_interval)
  handle OS.SysErr _ => false

fun warn_reconcile message =
  HolbuildBoundedOutput.text (TextIO.stdErr,
    "holbuild: warning: could not compare the HOL toolchain with the remote's archive: " ^
    message ^ "\n")

(* Compare on first use in this process. A busy entry leaves the comparison timestamp
   untouched so the next process can retry. If the origin lost the archive, republish the same bytes. *)
val reconciled_keys = ref ([] : string list)

fun reconcile_with_published k =
  case HolbuildRemoteCacheConfig.url () of
      NONE => ()
    | SOME url =>
        if not (!adopt_published_archive) orelse List.exists (fn seen => seen = k) (!reconciled_keys) orelse
           not (path_exists (ok_for_key k)) orelse published_checked_recently k then ()
        else
          let
            val _ = reconciled_keys := k :: !reconciled_keys
            val remote = HolbuildRemoteCache.remote url
            val final = entry_dir_for_key k
            fun idle () = Option.isSome (with_exclusive_lease k (fn () => ()))
            fun replace () =
              ((HolbuildToolchainArchive.cleanup_staging final;
                if not (idle ()) then false
                else
                  case HolbuildToolchainArchive.stage
                         {remote = remote, identity = archive_identity k, final_dir = final} of
                      NONE => true
                    | SOME {hash, staging_dir} =>
                        (signal_test_lock_event "HOLBUILD_TEST_TOOLCHAIN_STAGED";
                         wait_test_gate "HOLBUILD_TEST_TOOLCHAIN_STAGED_GATE";
                         (* An action may have taken the entry while it was staged. *)
                         Option.isSome (with_exclusive_lease k (fn () =>
                           install_archive_entry {load_heap = true} k {hash = SOME hash, staging_dir = staging_dir}))))
               before HolbuildToolchainArchive.cleanup_staging final)
              handle e => (HolbuildToolchainArchive.cleanup_staging final; raise e)
            (* Keep the local entry if republishing fails. Checking the checkout
               would require a mutation lease, which this action's usage lease excludes. *)
            fun republish () =
              if not (built (holdir_for_key k) andalso theory_toolchain_built k andalso heap_loads k) then ()
              else
                case HolbuildToolchainArchive.publish
                       {remote = remote, identity = archive_identity k, entry_dir = final, replace = true} of
                    SOME hash => record_archive_blob k hash
                  | NONE => ()
            fun stored hash =
              HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.blob_present remote hash)
            val recorded = recorded_archive_blob k
            (* Only a store that answered that it holds no record, or no
               blob, is put the entry again; an unreadable record is left. *)
            fun compare () =
              case HolbuildRemoteCache.revalidating (fn () =>
                     HolbuildRemoteCache.probe_action remote (archive_identity k)) of
                  HolbuildRemoteCache.ActionFound text =>
                    let val hash = HolbuildToolchainArchive.parse_remote_record text
                    in
                      if recorded <> SOME hash then Option.getOpt (with_toolchain_lock_now k replace, false)
                      else stored hash orelse Option.isSome (with_toolchain_lock_now k republish)
                    end
                | HolbuildRemoteCache.ActionMissing =>
                    (Option.app (ignore o stored) recorded;
                     Option.isSome (with_toolchain_lock_now k republish))
                | _ => true
            val done = compare () handle error => (warn_reconcile (archive_error_message error); true)
          in
            if done then (write_file (published_check_path k) "" handle IO.Io _ => ()) else ()
          end

fun toolchain_metadata_built k =
  hol_source_manifest_built k andalso theory_toolchain_built k

fun hold_usage_lease_checking check =
  let
    fun acquire {path} =
      (check ();
       case HolbuildFileLock.try_acquire_path_as Posix.IO.F_RDLCK {path = path, obsolete_kind = NONE} of
           SOME lease => lease
         | NONE => (OS.Process.sleep (Time.fromMilliseconds 20); acquire {path = path}))
  in hold_usage_lease_using acquire end

fun require_call_runtime check_running req =
  let
    val poly = poly_command ()
    val {status, output} =
      HolbuildProcessGroup.run_shell_output_checking check_running (quote poly ^ " -v 2>&1")
    val version = checked_poly_version poly (OS.Process.isSuccess status) output
    val k = HolbuildHash.string_sha256 (key_material_using version req)
    val _ = hold_usage_lease_checking check_running k
    val _ = reconcile_with_published k
    val _ = check_running ()
    val holdir = holdir_for_key k
  in
    if path_exists (ok_for_key k) andalso built holdir andalso confirm_heap_checking check_running k
    then (touch_last_used k; holdir)
    else die ("HOL runtime is not ready (HOL rev " ^ #rev req ^ ", toolchain key " ^ k ^
              "); seed this cache with " ^ buildhol_command [] (#kernel_variant req))
  end

fun prepare_ready k =
  let
    val holdir = holdir_for_key k
    fun ready () =
      (path_exists (ok_for_key k) andalso built holdir andalso
       path_exists (Path.concat (holdir, ".git")) andalso toolchain_metadata_built k)
      handle Error _ => false | IO.Io _ => false | OS.SysErr _ => false
  in
    ready () andalso
    (analyser_built k (analyser_key ()) orelse
     (checkout_status HolbuildProcessGroup.run_shell_output holdir = "" andalso
      (ignore (build_analyser k); true)))
  end

fun require_ready_key_using lease k unready =
  let
    val _ = lease k
    val _ = if prepare_ready k then () else unready ()
  in
    touch_last_used k;
    holdir_for_key k
  end

fun require_ready_using lease req =
  let
    val k = key req
    val holdir = holdir_for_key k
    fun unready () =
      let
        val repair = if path_exists (ok_for_key k) andalso not (built holdir)
                     then "replace the incomplete entry at " ^ entry_dir_for_key k ^ " and "
                     else ""
      in
        local_build_needed := true;
        die ("HOL toolchain is not ready (HOL rev " ^ #rev req ^ ", toolchain key " ^ k ^
             "); " ^ repair ^ "seed this cache with " ^ buildhol_command [] (#kernel_variant req))
      end
  in require_ready_key_using lease k unready end

fun require_ready_with_kernel req = require_ready_using hold_usage_lease req

fun require_ready_checking check = require_ready_using (hold_usage_lease_checking check)

fun require_ready_holdir check path =
  let
    val holdir = FS.fullPath path
    val key = Path.file (Path.dir holdir)
    fun unavailable () = die "HOL toolchain is not ready in this cache"
    val _ = if size key = 64 andalso CharVector.all Char.isHexDigit key andalso
               FS.fullPath (holdir_for_key key) = holdir then () else unavailable ()
    val ready = require_ready_key_using (hold_usage_lease_checking check) key unavailable
  in if FS.fullPath ready = holdir then {physical = holdir, discovery = ready} else unavailable () end
  handle OS.SysErr _ => die "HOL toolchain is not ready in this cache"

fun require_call_holdir check_running kernel_variant path =
  let
    val {physical, ...} = require_ready_holdir check_running path
    val k = Path.file (Path.dir physical)
  in if confirm_heap_checking check_running k then physical else unstartable kernel_variant k end

fun with_toolchain_lock k f =
  let val lock = acquire_lock k
  in
    (await_mutation_quiescence k; f () before release_lock lock)
    handle e => (release_lock lock; raise e)
  end

(* Restores from the archive file when there is one, else from the remote cache. *)
fun restore_only_with_kernel (check as {load_heap}) archive req =
  let
    val k = key req
    val _ = hold_usage_lease k
    val final = entry_dir_for_key k
    fun failed reason =
      die ("could not restore HOL toolchain (HOL rev " ^ #rev req ^ ", toolchain key " ^ k ^
           "): " ^ reason)
    fun unavailable reason = (local_build_needed := true; failed reason)
    val in_use = "the entry is in use"
    (* False when another process uses the entry the archive would replace. *)
    fun install staged =
      if not (path_exists final) then (install_archive_entry check k staged; true)
      else
        Option.isSome (with_exclusive_lease k (fn () => install_archive_entry check k staged)) orelse
        (HolbuildToolchainArchive.cleanup_staging final; false)
    fun restore_file path =
      (if readable path then () else failed ("cannot read the archive " ^ path);
       HolbuildTar.require_gnu () handle HolbuildTar.Error reason => failed reason;
       if install {hash = NONE,
                   staging_dir = HolbuildToolchainArchive.stage_archive
                                   {archive_path = path, identity = archive_identity k, final_dir = final}}
       then () else failed in_use)
      handle HolbuildToolchainArchive.Rejected reason => unavailable reason
           | HolbuildToolchainArchive.Error reason => failed reason
           | Unchecked reason => failed reason
    fun restore_remote url =
      (case HolbuildToolchainArchive.stage
              {remote = HolbuildRemoteCache.remote url, identity = archive_identity k,
               final_dir = final} of
           NONE => unavailable "no archive in the remote cache"
         | SOME {hash, staging_dir} =>
             if install {hash = SOME hash, staging_dir = staging_dir} then () else unavailable in_use)
      handle HolbuildToolchainArchive.Rejected reason => unavailable reason
           | HolbuildToolchainArchive.Error reason => unavailable reason
           | Unchecked reason => unavailable reason
           | HolbuildRemoteCache.Error reason => unavailable reason
           | HolbuildRemoteCache.Unavailable reason => unavailable reason
    fun restore () =
      case archive of
          SOME path => (fn () => restore_file path)
        | NONE =>
            case HolbuildRemoteCacheConfig.url () of
                NONE => unavailable "no remote cache configured for this command"
              | SOME url =>
                  if HolbuildOffline.enabled () then unavailable "this command is offline"
                  else (fn () => restore_remote url)
    fun ready () = prepare_ready k andalso (not load_heap orelse confirm_heap run_heap_load k)
    val _ =
      if ready () then ()
      else
        let val restore_entry = restore ()
        in
          with_toolchain_lock k (fn () =>
            (recover_replaced k;
             if ready () then ()
             else (HolbuildToolchainArchive.cleanup_staging final; restore_entry ())))
        end
  in
    touch_last_used k;
    holdir_for_key k
  end

fun archive_id req = HolbuildHash.string_sha256 (archive_identity (key req))

(* ACQUIRE leaves the toolchain's usage lease held, so nothing replaces the entry meanwhile. *)
fun write_archive archive_path acquire req =
  let
    val _ = HolbuildTar.require_gnu () handle HolbuildTar.Error message => die message
    val holdir = acquire req
    val k = key req
    val tmp = HolbuildTempPath.near archive_path ".tmp"
  in
    (HolbuildToolchainArchive.create_archive
       {entry_dir = entry_dir_for_key k, identity = archive_identity k, archive_path = tmp};
     FS.rename {old = tmp, new = archive_path};
     holdir)
    handle e =>
      (HolbuildFileUtil.remove_file tmp;
       case e of
           HolbuildToolchainArchive.Error message => die message
         | OS.SysErr (message, _) => die ("could not write the archive " ^ archive_path ^ ": " ^ message)
         | _ => raise e)
  end

fun ensure_built_with_kernel jobs req =
  let
    val k = key req
    val ak = analyser_key ()
    (* Lease before validating, so GC cannot remove the entry in between. *)
    val _ = hold_usage_lease k
    val _ = reconcile_with_published k
    val holdir =
      if validate_entry req k andalso toolchain_metadata_built k andalso analyser_built k ak
      then holdir_for_key k
      else with_toolchain_lock k (fn () => finish_entry jobs req k)
    val _ = if confirm_heap run_heap_load k then () else unstartable (#kernel_variant req) k
  in
    touch_last_used k;
    holdir
  end


fun child_names strict dir =
  HolbuildFileUtil.directory_names dir
  handle e as OS.SysErr (msg, _) =>
    if not strict orelse HolbuildFileUtil.missing_entry e then []
    else die ("could not list toolchain cache directory " ^ dir ^ ": " ^ msg)

(* 40-character keys are toolchains from before the SHA-256 keys; they are
   never used again, but GC still collects them. *)
fun is_toolchain_key name =
  (size name = 64 orelse size name = 40) andalso CharVector.all Char.isHexDigit name

fun remove_unlocked_tree strict =
  let val remove = remove_tree OS.Process.system
  in if strict then HolbuildRemoveTree.strict remove else remove end

fun last_use_time k =
  let fun mtime path = SOME (FS.modTime path) handle OS.SysErr _ => NONE
  in
    case mtime (last_used_for_key k) of
        SOME time => SOME time
      | NONE =>
          (* Entries from before last-used existed, or never completed. *)
          case mtime (ok_for_key k) of
              SOME time => SOME time
            | NONE => mtime (entry_dir_for_key k)
  end

fun entry_stale cutoff k =
  case last_use_time k of
      SOME time => Time.<(time, cutoff)
    | NONE => false

(* A linked trash belongs to its target's owner, not this cache. *)
fun trash_linked strict =
  Posix.FileSys.ST.isLink (Posix.FileSys.lstat (trash_dir ()))
  handle e as OS.SysErr (msg, _) =>
    if not strict orelse HolbuildFileUtil.missing_entry e then false
    else die ("could not inspect toolchain trash " ^ trash_dir () ^ ": " ^ msg)

(* Renames the entry out of hol-toolchains under a non-blocking mutation lease,
   so an interrupted GC never leaves a half-deleted entry in place and a
   surviving child of a crashed builder keeps the entry busy. *)
fun retire_entry strict k =
  if trash_linked strict then false
  else
    let
      val trash = Path.concat(trash_dir (), k ^ "." ^ HolbuildFileLock.current_pid_text ())
      val _ = ensure_dir (trash_dir ())
      val remove = remove_unlocked_tree strict
      val _ = if HolbuildFileUtil.entry_exists strict trash then remove trash else ()
      val script =
        String.concatWith "\n"
          ["exec 9>" ^ quote (mutation_lease_path k),
           HolbuildProcessGroup.try_lease_lock (),
           "status=$?",
           "case $status in 0) ;; 1) exit 0 ;; *) exit \"$status\" ;; esac",
           "mv " ^ quote (entry_dir_for_key k) ^ " " ^ quote trash]
      val status = OS.Process.system ("/bin/sh -c " ^ quote script)
    in
      if not (OS.Process.isSuccess status) then
        die ("could not remove HOL toolchain cache entry: " ^ entry_dir_for_key k)
      else if HolbuildFileUtil.entry_exists strict trash then (remove trash; true)
      else false
    end

datatype gc_outcome = GcKept | GcRemoved | GcBusy

fun with_try_lock path f =
  case HolbuildFileLock.try_acquire_path {path = path, obsolete_kind = NONE}
       handle HolbuildFileLock.Error msg => die msg of
      NONE => GcBusy
    | SOME lock =>
        (f () before HolbuildFileLock.release lock)
        handle e => (HolbuildFileLock.release lock; raise e)

(* With no cutoff, every entry no process leases is stale. *)
fun gc_entry strict cutoff k =
  let
    fun stale () = case cutoff of SOME time => entry_stale time k | NONE => true
  in
    (* fcntl locks never conflict within one process, so an entry this process
       uses must be skipped explicitly. *)
    if holds_usage_lease k orelse not (stale ()) then GcKept
    else
      case try_acquire_lock_path (lock_dir k) of
          NONE => GcBusy
        | SOME lock =>
            let
              val build_lock = ToolchainLock lock
              fun sweep () =
                (HolbuildFileUtil.write_text (lock_owner_path (lock_dir k)) (lock_owner_for "gc HOL toolchain");
                 with_try_lock (usage_lease_path k)
                   (fn () =>
                       if not (stale ()) then GcKept
                       else if retire_entry strict k then GcRemoved
                       else GcBusy))
            in
              (sweep () before release_lock build_lock)
              handle e => (release_lock build_lock; raise e)
            end
  end

fun toolchain_trash strict =
  if trash_linked strict then []
  else List.map (fn name => Path.concat(trash_dir (), name)) (child_names strict (trash_dir ()))

fun toolchain_keys strict = List.filter is_toolchain_key (child_names strict (toolchains_dir ()))

end
