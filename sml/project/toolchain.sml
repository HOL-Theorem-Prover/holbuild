structure HolbuildToolchain : sig
  exception Error of string

  datatype kernel_variant = datatype HolbuildHolToolchainConfig.kernel_variant
  type t = {holdir : string, maxheap : int option, kernel_variant : kernel_variant}

  val action_toolchain_key: t -> (t -> string) -> string
  val append_timing: string -> unit
  val base_state : t -> string
  val checkpoint_run_argv : t -> string list
  val child_script:
     string list ->
       int option ->
         string ->
           CharVector.vector list ->
             string list -> string -> string option -> string
  val cleanup_active_children: unit -> unit
  val command: string list -> string
  val file_hash: string -> string
  val has_context_tactics: t -> bool
  val hash_chunks: string list -> string
  val hash_text: string -> string
  val hol : t -> string
  val hol_subcommand_argv: t -> string -> string list
  val require_startable: t -> unit
  val invocation_sml_file: HolbuildProject.t -> string -> string
  val kernel_variant_name: kernel_variant -> string
  val kernel_variant_tracing: kernel_variant -> bool
  val load_path_dirs_under: string -> string list
  val loadable_object_file: string -> bool
  val oom_score_setup: int option -> string
  val phase_line:
     {finish: Time.time, name: string, start: Time.time, status: string} ->
       string
  val phase_line_milliseconds:
     {fields: string list, ms: LargeInt.int, name: string, status: string}
       -> string
  val quote: string -> string
  val run: string list -> OS.Process.status
  val run_context_load_path_dirs:
     HolbuildProject.t -> HolbuildProject.package list -> string list
  val run_hol_in_dir_to_file:
     string -> string list -> string -> OS.Process.status
  val run_in_dir_to_file: string -> string list -> string -> OS.Process.status
  val run_in_dir_to_file_by:
     string ->
       string list ->
         string ->
           (unit -> Time.time) -> {status: OS.Process.status, timed_out: bool}
  val run_in_dir_to_file_until:
     int option -> string ->
       string list ->
         string -> Time.time -> {status: OS.Process.status, timed_out: bool}
  val run_interactive: string list -> OS.Process.status
  val run_load_line: string -> string
  val run_reserved: string list -> OS.Process.status
  val run_reserved_combined:
     string list -> (string -> 'a) -> OS.Process.status
  val run_runtime_hash: unit -> string
  val run_scored_in_dir_to_file:
     int option -> string -> string list -> string -> OS.Process.status
  val run_scored_in_dir_to_file_prepared:
     bool ref option ->
       ((unit -> unit) -> 'a) ->
         (unit -> unit) -> (unit -> bool) option ->
           string list ->
             int option ->
               string ->
                 (unit -> string list) -> string -> OS.Process.status option
  val run_tracked_in_dir:
     string ->
       string list ->
         string list ->
           {status_file: string,
             stderr: string option,
             stdout: string, timeout: Time.time option} ->
             {cpu_ms: LargeInt.int,
               peak_mb: int, status: Posix.Process.exit_status} option
  val run_tracked_in_dir_checked:
     bool ref option -> int option ->
       string ->
         string list ->
           string list ->
             {status_file: string,
               stderr: string option,
               stdout: string, timeout: Time.time option} ->
               {cpu_ms: LargeInt.int,
                 peak_mb: int, status: Posix.Process.exit_status} option
  val runtime_files: string list
  val runtime_line: unit -> string
  val set_phase_observer : (string * Time.time * Time.time -> unit) -> unit
  val set_timing_writer : (string * string -> unit) -> unit
  val sml_list: string list -> string
  val sml_string: string -> string
  val success: OS.Process.status -> bool
  val theory_run_argv: t -> string list
  val time_phase: string -> (unit -> 'a) -> 'a
  val timing_detail_at: int -> bool
  val timing_log_path: unit -> string option
  val toolchain_key: t -> string
  val toolchain_key_with: (string -> string) -> t -> string
  val with_run_context:
     HolbuildProject.t ->
       {ancestor_replay: {loads: string list, log: string} option,
         from_loads: string list,
         load_dirs: string list,
         loads: string list, prelude_lines: string list} ->
         (string -> 'a) -> 'a
  val write_run_prelude:
     string ->
       {ancestor_replay: {loads: string list, log: string} option,
         from_loads: string list,
         load_dirs: string list,
         loads: string list, prelude_lines: string list} -> unit
end =
struct

structure Path = OS.Path
structure FS = OS.FileSys

datatype kernel_variant = datatype HolbuildHolToolchainConfig.kernel_variant
val kernel_variant_name = HolbuildHolToolchainConfig.kernel_variant_name
val kernel_variant_tracing = HolbuildHolToolchainConfig.kernel_variant_tracing

type t = {holdir : string, maxheap : int option, kernel_variant : kernel_variant}

exception Error of string

fun executable {holdir, ...} parts =
  List.foldl (fn (part, acc) => Path.concat(acc, part)) holdir parts

fun hol tc = executable tc ["bin", "hol"]
fun holmake tc = executable tc ["bin", "Holmake"]
fun base_state tc = executable tc ["bin", "hol.state"]

fun poly_runtime_args ({maxheap, ...} : t) =
  case maxheap of
      NONE => []
    | SOME n => ["--maxheap", Int.toString n]

fun require_startable ({holdir, kernel_variant, ...} : t) =
  if HolbuildHolSharedCache.heap_unchecked_for_holdir holdir then
    raise Error ("the HOL at " ^ holdir ^ " was restored with --remote-only and has not been started here: " ^
                 "check it with " ^ HolbuildHolSharedCache.buildhol_command [] kernel_variant)
  else ()

fun hol_subcommand_argv tc subcommand =
  (require_startable tc;
   hol tc :: "--gcthreads=1" :: poly_runtime_args tc @ [subcommand])

fun theory_run_argv tc = hol_subcommand_argv tc "run"

fun checkpoint_run_argv (tc : t) =
  theory_run_argv tc @ ["--minheap=" ^ Int.toString (Int.min (32, getOpt (#maxheap tc, 32)))]

fun quote s =
  "'" ^ String.translate (fn #"'" => "'\\''" | c => str c) s ^ "'"

fun command argv = String.concatWith " " (map quote argv)

fun success status = OS.Process.isSuccess status

fun timing_field text =
  String.translate (fn #"\t" => " " | #"\n" => " " | c => str c) text

fun timing_line {kind, argv, output, status, start, finish} =
  let
    val ms = Time.toMilliseconds (Time.-(finish, start))
    val fields =
      ["tool", "kind=" ^ timing_field kind,
       "status=" ^ (if success status then "ok" else "fail"),
       "ms=" ^ LargeInt.toString ms,
       "argc=" ^ Int.toString (length argv),
       "argv0=" ^ timing_field (case argv of [] => "" | first :: _ => first)] @
      (case output of NONE => [] | SOME path => ["output=" ^ timing_field path])
  in
    String.concatWith "\t" fields ^ "\n"
  end

fun timing_log_path () = OS.Process.getEnv "HOLBUILD_TIMING_LOG"

val timing_writer = ref (fn (path, entry) =>
  let val out = TextIO.openAppend path
  in TextIO.output(out, entry); TextIO.closeOut out end)

fun set_timing_writer write = timing_writer := write

fun append_timing entry =
  case timing_log_path () of
      NONE => ()
    | SOME path => (!timing_writer (path, entry) handle _ => ())

fun timing_log_enabled () = Option.isSome (timing_log_path ())

fun lower_text text = String.map Char.toLower text

fun timing_detail_level () =
  case OS.Process.getEnv "HOLBUILD_TIMING_DETAIL" of
      SOME value => detail_level_value value
    | NONE =>
        (case OS.Process.getEnv "HOLBUILD_TIMING_LEVEL" of
             SOME value => detail_level_value value
           | NONE => 0)
and detail_level_value value =
  case lower_text value of
      "" => 0
    | "coarse" => 0
    | "normal" => 0
    | "fine" => 1
    | "detail" => 1
    | "trace" => 2
    | text =>
        (case Int.fromString text of
             SOME n => Int.max(0, n)
           | NONE => 0)

fun timing_detail_at level = timing_log_enabled () andalso timing_detail_level () >= level

fun phase_line_milliseconds {name, status, ms, fields} =
  String.concatWith "\t"
    (["phase",
      "name=" ^ timing_field name,
      "status=" ^ timing_field status,
      "ms=" ^ LargeInt.toString ms] @ map timing_field fields) ^ "\n"

val phase_observer = ref (fn (_ : string, _ : Time.time, _ : Time.time) => ())
fun set_phase_observer observe = phase_observer := observe

fun phase_line {name, status, start, finish} =
  (!phase_observer (name, start, finish);
   phase_line_milliseconds
    {name = name, status = status,
     ms = Time.toMilliseconds (Time.-(finish, start)), fields = []})

fun record_phase_detail level name elapsed fields =
  if timing_detail_at level then
    append_timing
      (phase_line_milliseconds
         {name = name, status = "ok", ms = Time.toMilliseconds elapsed, fields = fields})
  else ()

fun time_phase name f =
  let val start = Time.now ()
  in
    (let
       val result = f ()
       val finish = Time.now ()
       val _ = append_timing (phase_line {name = name, status = "ok", start = start, finish = finish})
     in
       result
     end)
    handle e =>
      let
        val finish = Time.now ()
        val _ = append_timing (phase_line {name = name, status = "fail", start = start, finish = finish})
      in
        raise e
      end
  end

fun timed_system kind argv output run =
  let
    val start = Time.now ()
    val status = run ()
    val finish = Time.now ()
    val _ = append_timing (timing_line {kind = kind, argv = argv, output = output,
                                        status = status, start = start, finish = finish})
  in
    status
  end

fun cleanup_active_children () = HolbuildProcessGroup.cleanup_active_children ()
fun run_tracked_shell script = HolbuildProcessGroup.run_shell script

fun timed_shell kind argv output script =
  timed_system kind argv output (fn () => run_tracked_shell script)

fun run argv =
  timed_shell "run" argv NONE (command argv)

(* As run, under a machine memory reservation (--cooperate-dir), for the HOL
   session of check and run. *)
fun run_reserved_using argv launch =
  HolbuildMachineMemory.with_reservation
    (fn lease => timed_system "run" argv NONE (fn () => launch lease (command argv)))
  handle HolbuildMachineMemory.Error msg => raise Error msg

fun run_reserved argv =
  run_reserved_using argv
    (fn lease => HolbuildProcessGroup.run_shell_inheriting_checked NONE lease HolbuildHolSharedCache.note_hol_start)

fun run_reserved_combined argv output =
  run_reserved_using argv (fn lease => fn command =>
    HolbuildProcessGroup.run_shell_process_checked NONE NONE lease (command ^ " 2>&1")
      (fn (process, reap) =>
        (HolbuildHolSharedCache.note_hol_start ();
         HolbuildProcessGroup.consume_child_output process output;
         reap ())))

fun run_interactive argv =
  timed_system "run_interactive" argv NONE (fn () =>
    (HolbuildHolSharedCache.note_hol_start (); OS.Process.system (command argv)))

fun run_in_dir dir argv =
  timed_shell "run_in_dir" argv NONE ("cd " ^ quote dir ^ " && " ^ command argv)

(* Sets the oom_score_adj of the shell running a child, and so of the child,
   to SCORE if given: the higher, the sooner the kernel's OOM killer takes it
   over other processes.  Raising it needs no privilege; where
   /proc/self/oom_score_adj is missing or refuses it, the child starts as it
   would without. *)
fun oom_score_setup NONE = ""
  | oom_score_setup (SOME score) =
      "{ echo " ^ Int.toString score ^ " > /proc/self/oom_score_adj; } 2>/dev/null; "

(* Runs RUN, ARGV as wrapped for the child, in DIR with its output in OUTPUT,
   at OOM_SCORE (oom_score_setup); exit status 125 if it can't enter DIR, open
   OUTPUT or find ARGV's program, so a child's own exit status stays its
   result. *)
fun child_script environment oom_score dir argv run output stderr =
  let
    val program = hd argv
    val found =
      if CharVector.exists (fn c => c = #"/") program then "test -x " ^ quote program
      else "command -v " ^ quote program ^ " > /dev/null"
  in
    oom_score_setup oom_score ^
    "cd " ^ quote dir ^ " && true > " ^ quote output ^
    (case stderr of NONE => "" | SOME path => " && true > " ^ quote path) ^
    " && " ^ found ^ " || exit 125; " ^
    (if null environment then "" else "export " ^ command environment ^ "; ") ^
    command run ^ " > " ^ quote output ^
    (case stderr of NONE => " 2>&1" | SOME path => " 2> " ^ quote path)
  end

(* Theory children, generators and heap exports all start here, so this is
   where they take a machine memory reservation (--cooperate-dir).  A theory
   child passes its OOM_SCORE (oom_score_setup). *)
fun run_scored_in_dir_to_file_prepared token on_lease on_start monitor environment oom_score dir prepare output =
  HolbuildMachineMemory.reserve (not (Option.isSome token)) on_lease
    (fn lease =>
        let val argv = prepare ()
        in
          timed_system "run_in_dir_to_file" argv (SOME output)
            (fn () =>
                HolbuildActionSandbox.launch argv
                  (fn run =>
                      let val script = child_script environment oom_score dir argv run output NONE
                      in
                        case monitor of
                            NONE => HolbuildProcessGroup.run_shell_inheriting_checked token lease on_start script
                          | SOME expired =>
                              #status (HolbuildProcessGroup.run_shell_inheriting_monitor_checked token lease on_start
                                         expired (Time.fromMilliseconds 5) script)
                      end)
                  (fn status => status))
        end)
  handle HolbuildMachineMemory.Error msg => raise Error msg

fun launch_in_dir_to_file on_start oom_score dir argv output =
  valOf (run_scored_in_dir_to_file_prepared NONE (fn _ => ()) on_start NONE [] oom_score dir (fn () => argv) output)

val run_scored_in_dir_to_file = launch_in_dir_to_file (fn () => ())
val run_in_dir_to_file = run_scored_in_dir_to_file NONE
val run_hol_in_dir_to_file = launch_in_dir_to_file HolbuildHolSharedCache.note_hol_start NONE

(* As run_in_dir_to_file, killing the child at the time DEADLINE () gives
   once the memory reservation is granted. *)
fun run_captured_in_dir token oom_score dir environment argv output stderr deadline =
  let
    val timed_out = ref false
    val status =
      HolbuildMachineMemory.with_reservation
        (fn lease =>
            timed_system "run_in_dir_to_file" argv (SOME output)
              (fn () =>
                  let
                    val result =
                      HolbuildActionSandbox.launch argv
                        (fn run =>
                          let val shell = child_script environment oom_score dir argv run output stderr
                          in case deadline of
                                 SOME deadline => HolbuildProcessGroup.run_shell_inheriting_until_checked token lease (deadline ()) shell
                               | NONE => {status = HolbuildProcessGroup.run_shell_inheriting_checked token lease (fn () => ()) shell,
                                          timed_out = false}
                          end)
                        #status
                  in
                    timed_out := #timed_out result;
                    #status result
                  end))
      handle HolbuildMachineMemory.Error msg => raise Error msg
  in
    {status = status, timed_out = !timed_out}
  end

fun run_in_dir_to_file_by dir argv output deadline =
  run_captured_in_dir NONE NONE dir [] argv output NONE (SOME deadline)

(* As run_in_dir_to_file, killing the child once it has run for LIMIT.  The
   clock starts once the memory reservation is granted. *)
fun run_in_dir_to_file_until oom_score dir argv output limit =
  run_captured_in_dir NONE oom_score dir [] argv output NONE
    (SOME (fn () => Time.+ (Time.now (), limit)))

fun run_tracked_in_dir_checked token oom_score dir environment argv {stdout, stderr, status_file, timeout} =
  let
    val launch = HolbuildRuntimePaths.executable_path () ::
                   "--internal-record-child-status" :: status_file :: argv
    val deadline = Option.map (fn limit => fn () => Time.+ (Time.now (), limit)) timeout
    val {status, timed_out} = run_captured_in_dir token oom_score dir environment launch stdout stderr deadline
    fun result status cpu peak =
      SOME {status = status, cpu_ms = valOf (LargeInt.fromString cpu), peak_mb = valOf (Int.fromString peak)}
    fun read_status () =
      case String.tokens Char.isSpace (HolbuildFileUtil.read_text status_file) of
          ["exit", code, cpu, peak] =>
            result (Posix.Process.W_EXITSTATUS (Word8.fromInt (valOf (Int.fromString code)))) cpu peak
        | ["signal", signal, cpu, peak] =>
            result (Posix.Process.W_SIGNALED
              (Posix.Signal.fromWord (SysWord.fromInt (valOf (Int.fromString signal))))) cpu peak
        | _ => raise Error "could not read the run's exit status"
  in
    if timed_out then NONE
    else if success status then read_status ()
    else raise Error ("could not run " ^ hd argv ^ " (see its log)")
  end

val run_tracked_in_dir = run_tracked_in_dir_checked NONE NONE

val ensure_parent = HolbuildFileUtil.ensure_parent

val readable = HolbuildFileUtil.readable

fun require_readable path =
  if readable path then () else raise Error ("required toolchain file not readable: " ^ path)

fun hash_text text = HolbuildHash.string_sha256 text

(* hash_text of the chunks' concatenation. *)
fun hash_chunks chunks =
  case HolbuildHash.native_stream_sha256 (fn write => List.app write chunks) of
      SOME hash => hash
    | NONE => hash_text (String.concat chunks)

fun file_hash path = (require_readable path; HolbuildHash.file_sha256 path)

fun toolchain_key_with hash (tc : t) =
  hash_text
    (HolbuildKVCodec.render
       ["holbuild-toolchain-v1",
        "kernel_variant=" ^ kernel_variant_name (#kernel_variant tc),
        "hol=" ^ hash (hol tc),
        "base_state=" ^ hash (base_state tc)])

fun toolchain_key (tc : t) =
  let
    val holdir = #holdir tc
    fun compute () = toolchain_key_with file_hash tc
  in
    case HolbuildHolSharedCache.exact_key_cache_path holdir (kernel_variant_name (#kernel_variant tc)) of
        NONE => compute ()
      | SOME path => HolbuildToolchainProbeCache.exact_key
          {path = path, inputs = [hol tc, base_state tc, HolbuildHolSharedCache.theory_toolchain_for_holdir holdir]}
          compute
  end

(* Theory and library action keys use the toolchain's semantic identity,
   recorded when the toolchain was built; see HolbuildHolSharedCache.  A
   tracing kernel's theory actions also publish .tr.gz traces, which are
   Poly/ML exports, so their keys keep the exact toolchain key. *)
fun action_toolchain_key (tc as {holdir, kernel_variant, ...} : t) exact_key =
  if kernel_variant_tracing kernel_variant then exact_key tc
  else
    HolbuildHolSharedCache.theory_toolchain_key_for_holdir holdir
    handle HolbuildHolSharedCache.Error msg => raise Error msg

fun sml_string s =
  "\"" ^ String.translate
    (fn #"\\" => "\\\\"
      | #"\"" => "\\\""
      | #"\n" => "\\n"
      | #"\t" => "\\t"
      | c => str c) s ^ "\""

(* Deferred proofs run in the context their goal was stated in, which needs
   the context-taking tactics of TC's HOL. *)
fun has_context_tactics (tc : t) =
  String.isSubstring "val TAC_PROOF_in" (HolbuildFileUtil.read_text (Path.concat(#holdir tc, "src/1/Tactical.sig")))
  handle IO.Io _ => false

fun sml_list values = "[" ^ String.concatWith ", " (map sml_string values) ^ "]"

val has_suffix = HolbuildFileUtil.has_suffix

val is_directory = HolbuildFileUtil.is_dir

fun directory_entries path =
  let
    val stream = FS.openDir path
      handle OS.SysErr _ => raise Error ""
    fun loop entries =
      case FS.readDir stream of
          NONE => rev entries
        | SOME entry => loop (entry :: entries)
  in
    (loop [] before FS.closeDir stream)
    handle e => (FS.closeDir stream; raise e)
  end
  handle _ => []

fun loadable_object_file name = has_suffix ".ui" name orelse has_suffix ".uo" name

fun directory_has_loadable_object path = List.exists loadable_object_file (directory_entries path)

fun add_unique_path path paths = if List.exists (fn existing => existing = path) paths then paths else path :: paths

fun load_path_dirs_under root =
  let
    fun visit path dirs =
      if not (is_directory path) then dirs
      else
        let
          val dirs' = if directory_has_loadable_object path then add_unique_path path dirs else dirs
          fun child entry = Path.concat(path, entry)
          fun visible_subdir entry = entry <> ".hol" andalso is_directory (child entry)
        in
          List.foldl (fn (entry, acc) => visit (child entry) acc)
                     dirs'
                     (List.filter visible_subdir (directory_entries path))
        end
  in
    visit root []
  end

fun dependency_object_roots hol_dir =
  let
    val deps = Path.concat(hol_dir, "deps")
    fun obj_root entry = Path.concat(Path.concat(deps, entry), "obj")
  in
    List.filter is_directory (map obj_root (directory_entries deps))
  end

fun package_object_root package =
  Path.concat(HolbuildProject.package_artifact_root package, "obj")

fun run_context_load_path_dirs (project : HolbuildProject.t) packages =
  let
    val hol_dir = Path.concat(HolbuildProject.artifact_root project, ".holbuild")
    val object_roots =
      map package_object_root packages @ dependency_object_roots hol_dir
  in
    rev (List.foldl
           (fn (object_root, dirs) =>
               List.foldl (fn (path, acc) => add_unique_path path acc)
                          dirs
                          (load_path_dirs_under object_root))
           [] object_roots)
  end

(* The holbuild runtime every HOL session holbuild starts loads first: the
   helpers holbuild's generated code calls, and HolbuildFingerprint, which
   scripts may call. *)
val runtime_files = ["sml/bounded_output.sml", "sml/holbuild_runtime.sml", "sml/sha256.sml", "sml/fingerprint_runtime.sml"]

fun run_runtime_hash () =
  hash_text (String.concatWith "\n"
    (map (fn file => file ^ "=" ^ file_hash (Path.concat (HolbuildRuntimePaths.runtime_root (), file))) runtime_files))

fun runtime_line () =
  String.concatWith " "
    (map (fn file => "use " ^ sml_string (Path.concat(HolbuildRuntimePaths.runtime_root (), file)) ^ ";")
         runtime_files)

fun run_load_line name = "val _ = HolbuildRuntime.load " ^ sml_string name ^ ";"

(* A --from theory that fails to load (e.g. its objects name the project's old
   directory after a move) leaves the session with its ancestors loaded. *)
fun run_from_load_line stem =
  "val _ = HolbuildRuntime.load " ^ sml_string stem ^
  " handle e => TextIO.output (TextIO.stdErr, " ^
  sml_string ("holbuild: could not load " ^ Path.file stem ^ ": ") ^
  " ^ General.exnMessage e ^ " ^ sml_string "; continuing with its ancestors loaded\n" ^ ");"

fun run_context_nonce () =
  let
    val temporary = FS.tmpName ()
    val nonce = Path.file temporary
    val _ = HolbuildFileUtil.remove_file temporary
  in
    nonce
  end

(* An SML file under the project's .holbuild/ private to this invocation. *)
fun invocation_sml_file (project : HolbuildProject.t) prefix =
  Path.concat
    (Path.concat(HolbuildProject.artifact_root project, ".holbuild"),
     prefix ^ "-" ^ HolbuildFileLock.current_pid_text () ^ "-" ^
     run_context_nonce () ^ ".sml")

fun write_run_prelude path {prelude_lines, load_dirs, ancestor_replay, from_loads, loads} =
  let
    val _ = ensure_parent path
    val out = TextIO.openOut path
      handle e => raise Error ("could not write " ^ path ^ ": " ^ General.exnMessage e)
    fun line s = HolbuildBoundedOutput.text (out, s ^ "\n")
    fun replay_ancestors {log, loads} =
      List.app line
        ["val () = let",
         "  open Posix.FileSys Posix.IO",
         "  val streams = [(TextIO.stdOut, stdout), (TextIO.stdErr, stderr)]",
         "  val saved = map (fn (stream, fd) => (stream, fd, dup fd)) streams",
         "  val logPath = " ^ sml_string log,
         "  val log = creat (logPath, S.flags [S.irusr, S.iwusr])",
         "  fun redirect (stream, fd) = (TextIO.flushOut stream; dup2 {old = log, new = fd})",
         "  fun restore (stream, fd, original) =",
         "    (TextIO.flushOut stream; dup2 {old = original, new = fd}; close original)",
         "  val _ = List.app redirect streams",
         "  val _ = close log",
         "  fun load () = List.app HolbuildRuntime.load " ^ sml_list loads,
         "in",
         "  (load () handle e => (List.app restore saved; PolyML.Exception.reraise e));",
         "  List.app restore saved; OS.FileSys.remove logPath",
         "end;"]
  in
    line "(* generated by holbuild; safe to delete *)";
    if Option.isSome ancestor_replay then () else List.app line prelude_lines;
    line ("val _ = loadPath := " ^ sml_list load_dirs ^ " @ !loadPath;");
    line (runtime_line ());
    Option.app (fn replay => (replay_ancestors replay; List.app line prelude_lines)) ancestor_replay;
    List.app (line o run_from_load_line) from_loads;
    List.app (line o run_load_line) loads;
    TextIO.closeOut out
  end

fun with_run_context project prelude body =
  let
    val context = invocation_sml_file project "holbuild-run-context"
    fun cleanup () = HolbuildFileUtil.remove_file context
  in
    (write_run_prelude context prelude; body context before cleanup ())
    handle e => (cleanup (); raise e)
  end

end
