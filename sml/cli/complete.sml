(* `holbuild __complete WORD...`: the candidates a shell offers for the last
   WORD of a holbuild command line, one per line.  Shell completion scripts
   run it on every keypress, so it only reads: it parses the manifests and
   lists the sources of the project and of the dependencies already on disk.
   It takes no lock, builds or fetches nothing, runs no generator and never
   fails: whatever goes wrong, it prints what it has and exits 0. *)
structure HolbuildComplete =
struct

val max_candidates = 200

(* What completes an operand or an option's value.  Files are left to the
   shell, which completes them when this offers nothing. *)
datatype names = Nothing | Commands | Targets | Theories | Heaps | Executables | Words of string list

type command = {flags : string list, valued : (string * names) list, operands : names}

(* Global options: holbuild takes them anywhere on the line. *)
val global_flags = ["--offline", "--json", "--quiet", "--verbose"]
val global_valued =
  [("--source-dir", Nothing), ("--cache-dir", Nothing), ("--remote-cache", Nothing),
   ("--verbosity", Words ["quiet", "normal", "verbose"]), ("-j", Nothing), ("--jobs", Nothing),
   ("--max-heap", Nothing), ("--prefetch-concurrency", Nothing), ("--cooperate-dir", Nothing),
   ("--machine-max-mem", Nothing), ("--child-charge", Nothing)]
(* Taken but not documented, so skipped with its value and never offered. *)
val hidden_valued = [("--holdir", Nothing)]

val remote_valued = [("--remote-exec", Nothing)]

val build_cache_flags =
  ["--fail-fast", "--check-only", "--force", "--force=theory", "--force=project", "--force=full", "--no-cache",
   "--allow-cache-timeout-discrepancy", "--skip-checkpoints", "--no-checkpoint-saves",
   "--all-checkpoints", "--skip-proof-steps", "--trace-steps", "--retain-debug-artifacts",
   "--emit-output-hashes", "--warn-unreachable", "--trknl", "--probes-may-follow", "--goal-differences"]
val build_cache_valued =
  [("--proof-scope", Words ["root", "all"]), ("--tactic-timeout", Nothing), ("--heavy-tactic-timeout", Nothing),
   ("--checkpoint-seconds", Nothing), ("--scan-failures", Nothing),
   ("--tool-cache", Nothing), ("--scratch-input", Nothing)]

val theory_run_flags = HolbuildCliOptions.theory_run_flags
val theory_run_valued = [("--holdir", Nothing), ("--tactic-timeout", Words ["none"])]

fun command name : command =
  case name of
      "build" =>
        {flags = ["--watch", "--dry-run", "--repl-on-failure", "--remote-only", "--wait-for-heaps", "--detach",
                  "--speculative-loading", "--probe", "--no-probe",
                  "--deny-unreachable", "--library-warnings", "--strict-target-cache-timeouts"] @
                 build_cache_flags,
         valued = build_cache_valued @ remote_valued @ [("--priority", Nothing), ("--batch-deadline", Nothing), ("--attach", Nothing)],
         operands = Targets}
    | "plan" =>
        {flags = "--generated-inputs" :: theory_run_flags,
         valued = theory_run_valued @ [("--context", Theories), ("--load", Targets), ("--stage", Theories), ("--plan-out", Nothing), ("--base-slice", Nothing),
           ("--load-index-out", Nothing), ("--plan-deps-out", Nothing),
           ("--base-plan-deps-delta", Nothing), ("--plan-deps-delta-out", Nothing),
           ("--base-load-index", Nothing), ("--base-plan-deps", Nothing)],
         operands = Targets}
    | "run-theory" =>
        {flags = ["--checkpoint-target", "--failed-prefix-only", "--generated-inputs", "--force=theory", "--allow-cache-timeout-discrepancy", "--prepare"] @ theory_run_flags,
         valued = theory_run_valued @ [("--target", Theories), ("--input-key", Nothing), ("--plan", Nothing),
                   ("--event-fd", Nothing), ("--control-fd", Nothing), ("--late-parent", Theories),
                   ("--tool-cache-dir", Nothing), ("--scratch-input", Nothing),
                   ("--edit-base-sha", Nothing), ("--session-checkpoints", Nothing), ("--first-changed-byte", Nothing),
                   ("--descriptor", Nothing), ("--confirm-descriptor", Nothing), ("--cone-index", Nothing), ("--write-cone-index", Nothing),
                   ("--cone-index-dir", Nothing), ("--deps-output-key", Nothing),
                   ("--load-index", Nothing), ("--plan-deps", Nothing),
                   ("--plan-deps-key", Nothing), ("--plan-deps-delta", Nothing),
                   ("--call", Nothing), ("--results-fd", Nothing)], operands = Nothing}
    | "run-script" =>
        {flags = ["--streams", "--fetch-only", "--generated-inputs"],
         valued = [("--context", Theories), ("--stage", Theories)] @
                  map (fn option => (option, Nothing))
                    ["--script", "--support", "--input", "--load", "--output", "--toolchain-exact", "--timeout", "--held",
                     "--probe-point", "--event-fd", "--control-fd"], operands = Nothing}
    | "write-modules" =>
        {flags = ["--trknl"], valued = [("--list", Nothing), ("--event-fd", Nothing)], operands = Nothing}
    | "action-spec" =>
        {flags = ["--upload", "--remote-only"] @ build_cache_flags, valued = build_cache_valued, operands = Targets}
    | "context" => {flags = ["--trknl"], valued = [], operands = Nothing}
    | "buildhol" => {flags = ["--trknl", "--remote-only", "--restore-only", "--archive-id"],
                     valued = [("--archive", Nothing), ("--archive-out", Nothing)], operands = Nothing}
    | "repl" => {flags = ["--remote-only"], valued = ("--from", Theories) :: remote_valued, operands = Nothing}
    | "run" => {flags = ["--remote-only"], valued = ("--from", Theories) :: remote_valued, operands = Nothing}
    | "execution-plan" => {flags = [], valued = [], operands = Theories}
    | "check" =>
        {flags = ["--fingerprint", "--with-fingerprints", "--remote-only", "--generated-inputs"],
         valued = ("--priority", Nothing) :: ("--keep-generated", Nothing) :: remote_valued,
         operands = Theories}
    | "call" => {flags = ["--trknl"],
                 valued = [("--request", Nothing), ("--results", Nothing), ("--results-fd", Nothing),
                           ("--session-checkpoints", Nothing), ("--remote-exec", Nothing), ("--build-record", Nothing)],
                 operands = Nothing}
    | "heap" => {flags = ["--remote-only"], valued = remote_valued, operands = Heaps}
    | "executable" => {flags = ["--remote-only"], valued = remote_valued, operands = Executables}
    | "clean" => {flags = [], valued = [], operands = Theories}
    | "export" =>
        {flags = ["--build", "--closure", "--remote-only"],
         valued = [("-o", Nothing), ("--metadata-out", Nothing)] @ remote_valued, operands = Targets}
    | "import" => {flags = [], valued = [], operands = Nothing}
    | "gc" =>
        {flags = ["--clean-only", "--cache-only", "--toolchains-only"],
         valued = [("--retention-days", Nothing), ("--max-checkpoints-gb", Nothing),
                   ("--cache-limit-gb", Nothing), ("--cache-min-free-gb", Nothing)], operands = Nothing}
    | "cache" => {flags = [], valued = [], operands = Nothing}
    | "exec-action" =>
        {flags = ["--share-heaps", "--share-deps-heap", "--sweep-only", "--last-host", "--answer-before-upload",
                   "--cone-records", "--inline-log", "--scan-frames"],
         valued = [("--cache-limit-gb", Nothing), ("--cache-reserve-gb", Nothing), ("--cache-min-free-gb", Nothing),
                   ("--result", Nothing), ("--spec-file", Nothing), ("--blob-file", Nothing), ("--ahead-parent", Nothing),
                   ("--ahead-wait-seconds", Nothing), ("--checkout", Nothing)],
         operands = Nothing}
    | "cancel-batch" => {flags = [], valued = remote_valued, operands = Nothing}
    | "run-action" =>
        {flags = ["--remote-only", "--closure", "--fetch-only", "--export-only", "--streams"],
         valued = [("--stage", Theories), ("--priority", Nothing)] @ remote_valued @
                  map (fn option => (option, Nothing))
                    ["--outputs-dir", "--profile", "--script", "--support", "--input", "--load",
                     "--output", "--option", "--held", "--prefer-host", "--toolchain-exact"],
         operands = Theories}
    | _ => {flags = [], valued = [], operands = Nothing}

fun lookup key pairs = Option.map #2 (List.find (fn (k, _) => k = key) pairs)

fun select_command "call" words =
      (let
        val build = command "build"
        val (_, words, _) = HolbuildCliOptions.parse_cooperation_options words
        val (_, args, _) = HolbuildCliOptions.parse_global_options words
      in
        if HolbuildCliCall.selects args then command "call"
        else if null args then
          {flags = #flags build, valued = ("--request", Nothing) :: #valued build,
           operands = #operands build}
        else build
      end
      handle HolbuildCliOptions.Error _ => command "build")
  | select_command word _ =
      command (if List.exists (fn name => name = word) HolbuildNames.command_names
               then word else "build")

(* Options before any command word are build's: holbuild runs `build` then. *)
fun valued_option command_opt word =
  case lookup word (global_valued @ hidden_valued) of
      SOME names => SOME names
    | NONE => lookup word (#valued (Option.getOpt (command_opt, command "build")))

(* The command the finished words select (a first operand that is no command
   is a build target), what the last of them leaves to complete if it is an
   option that takes a value, and a --source-dir they give. *)
fun scan words =
  let
    val directory_mode = List.exists (fn word => word = "--cone-index-dir" orelse
                            String.isPrefix "--cone-index-dir=" word) words
    fun valued command word =
      if directory_mode andalso word = "--write-cone-index" then NONE
      else valued_option command word
    fun loop command pending source_dir [] = (command, pending, source_dir)
      | loop command (SOME option) source_dir (word :: rest) =
          loop command NONE (if option = "--source-dir" then SOME word else source_dir) rest
      | loop command NONE source_dir (word :: rest) =
          if String.isPrefix "-" word then
            (case valued command word of
                 SOME _ => loop command (SOME word) source_dir rest
               | NONE =>
                   loop command NONE
                     (if String.isPrefix "--source-dir=" word
                      then SOME (String.extract (word, size "--source-dir=", NONE))
                      else source_dir)
                     rest)
          else
            case command of
                SOME _ => loop command NONE source_dir rest
              | NONE => loop (SOME (select_command word rest)) NONE source_dir rest
  in
    loop NONE NONE NONE words
  end

fun dependency_packages (project : HolbuildProject.t) =
  let
    val artifact_parent = #graph_artifact_root project
    fun from_hol parent (HolbuildProject.Dependency {source = HolbuildProject.FromSource {from, ...}, ...}) =
          List.exists
            (fn dep as HolbuildProject.Dependency {name, ...} =>
                name = from andalso HolbuildProject.hol_toolchain_dependency dep)
            (#dependencies parent)
      | from_hol _ _ = false
    fun on_disk parent dep =
      not (HolbuildProject.hol_toolchain_dependency dep orelse from_hol parent dep) andalso
      (case HolbuildProject.dependency_local_path parent dep of
           SOME path => HolbuildFileUtil.is_dir path
         | NONE => false)
    fun add parent (dep as HolbuildProject.Dependency {name, ...}, (seen, packages)) =
      if List.exists (fn n => n = name) seen orelse not (on_disk parent dep) then (seen, packages)
      else
        case SOME (HolbuildProject.local_dependency_package artifact_parent parent dep)
             handle _ => NONE of
            SOME (package, dep_project) => walk dep_project (name :: seen, package :: packages)
          | NONE => (name :: seen, packages)
    and walk parent state = List.foldl (add parent) state (#dependencies parent)
  in
    rev (#2 (walk project ([], [])))
  end

fun project_names project names =
  let
    val root = HolbuildProject.project_package project
    fun sources () =
      List.concat
        (map (fn package => HolbuildSourceIndex.discover_package [] package handle _ => [])
             (root :: dependency_packages project))
  in
    case names of
        Targets => HolbuildNames.group_tokens root @ HolbuildNames.target_names (sources ())
      | Theories => HolbuildNames.theory_names (sources ())
      | Heaps => HolbuildNames.heap_names "heap" (#heaps project)
      | Executables => HolbuildNames.heap_names "executable" (#heaps project)
      | _ => []
  end

fun names_for names =
  case names of
      Nothing => []
    | Words words => words
    | Commands => HolbuildNames.command_names
    | _ => project_names (HolbuildProject.discover ()) names handle _ => []

fun options (command_opt : command option) =
  global_flags @ map #1 global_valued @ ["--help"] @
  (case command_opt of
       SOME {flags, valued, ...} => flags @ map #1 valued
     | NONE => ["--version"])

fun candidates ["--version", current] = List.filter (String.isPrefix current) ["--json"]
  | candidates ("--version" :: _) = []
  | candidates words =
  let
    val (finished, current) =
      case rev words of
          [] => ([], "")
        | last :: earlier => (rev earlier, last)
    val (command_opt, pending, source_dir) = scan finished
    val _ = Option.app HolbuildProject.set_source_dir source_dir
    val names =
      case pending of
          SOME option => names_for (Option.getOpt (valued_option command_opt option, Nothing))
        | NONE =>
            if String.isPrefix "-" current then
              (* `--option=VALUE` completes the value after the `=`. *)
              let
                val (option, value) = Substring.position "=" (Substring.full current)
                val option = Substring.string option
              in
                case if Substring.isEmpty value then NONE else valued_option command_opt option of
                    SOME names => map (fn name => option ^ "=" ^ name) (names_for names)
                  | NONE => options command_opt
              end
            else
              case command_opt of
                  NONE => names_for Commands @ names_for Targets
                | SOME selected => names_for (#operands selected)
    val matching =
      Redblackset.listItems
        (Redblackset.addList (Redblackset.empty String.compare,
                              List.filter (String.isPrefix current) names))
  in
    List.take (matching, Int.min (max_candidates, length matching))
  end
  handle _ => []

(* Nothing this runs may write to the terminal the shell is editing in. *)
fun silence_stderr () =
  let val null = Posix.FileSys.openf ("/dev/null", Posix.FileSys.O_WRONLY, Posix.FileSys.O.flags [])
  in Posix.IO.dup2 {old = null, new = Posix.FileSys.stderr}; Posix.IO.close null end
  handle _ => ()

fun main words =
  (silence_stderr ();
   HolbuildOffline.enable ();
   (List.app (fn name => print (name ^ "\n")) (candidates words);
    TextIO.flushOut TextIO.stdOut)
   handle _ => ();
   OS.Process.exit OS.Process.success)

end
