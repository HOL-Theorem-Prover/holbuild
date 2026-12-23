structure HolbuildCliCheck : sig
  val run : HolbuildToolchain.t -> int option -> string list -> unit
end =
struct

structure Build = HolbuildCliBuild
structure BuildOptions = HolbuildCliBuildOptions
structure Project = HolbuildCliProjectContext
structure Options = HolbuildCliOptions
structure Base = HolbuildBuildExecBase
structure TheoryActions = HolbuildBuildExecTheoryActions
structure Client = HolbuildBuildExecRemoteClient
structure RunAction = HolbuildCliRunAction
exception Error = HolbuildCliOptions.Error

fun parse_check_selector selector =
  let
    val invalid = Error "check requires THEORY or THEORY:THEOREM"
  in
    case String.fields (fn c => c = #":") selector of
        [theory] => if theory = "" then raise invalid else {theory = theory, theorem = NONE}
      | [theory, theorem] =>
          if theory = "" orelse theorem = "" then raise invalid
          else {theory = theory, theorem = SOME theorem}
      | _ => raise invalid
  end

fun project_theory_names hol index =
  let
    fun project_theory source =
      HolbuildNames.is_theory_source source andalso #package_id (#node source) <> hol
  in
    map (TheoryActions.theory_name_from_logical o #logical_name)
        (List.filter project_theory index)
  end

(* Calls that can forge a theorem or change the logical context while leaving
   no oracle tag or axiom in the exported theory: HOL kernel and theory-loading
   internals, and Poly/ML escapes that defeat type abstraction or run code a
   source scan can't see.  Calls that leave a tag (mk_thm, mk_oracle_thm) or an
   axiom (new_axiom) are reported from the loaded theory instead. *)
val kernel_bypass_names =
  ["disk_thm", "Tag.read_disk_tag", "mk_axiom_thm", "register_replayed_axiom",
   "upd_binding", "incorporate_types", "incorporate_consts", "link_parents",
   "TheoryReader", "RunCall", "unsafeCast", "PolyML.compiler", "PolyML.Compiler",
   "PolyML.use", "OS.Process.system", "Unix.execute"]

fun kernel_bypass_uses text =
  let
    val code = HolbuildDependencies.blank_comments_and_strings text
    val n = size code
    fun boundary i = i < 0 orelse i >= n orelse not (HolbuildDependencies.is_word_char (String.sub (code, i)))
    fun name_at i name =
      i + size name <= n andalso String.sub (code, i) = String.sub (name, 0) andalso
      boundary (i - 1) andalso boundary (i + size name) andalso
      String.substring (code, i, size name) = name
    fun scan i line acc =
      if i >= n then rev acc
      else
        let
          val acc = List.foldl (fn (name, acc) => if name_at i name then (line, name) :: acc else acc)
                               acc kernel_bypass_names
          val line = if String.sub (code, i) = #"\n" then line + 1 else line
        in scan (i + 1) line acc end
  in
    scan 0 1 []
  end

(* Take each theory's closure from one plan to preserve its source order and scan each file once. *)
fun kernel_bypass_findings tc hol components index logical_names =
  let
    val plan = HolbuildBuildPlan.plan_targets components (#holdir tc) index
                 (HolbuildBuildPlan.unique_strings logical_names)
    val scanned : (string, string list) Redblackmap.dict ref = ref (Redblackmap.mkDict String.compare)
    fun findings source =
      case Redblackmap.peek (!scanned, #source_path source) of
          SOME found => found
        | NONE =>
            let
              val found =
                map (fn (line, name) =>
                        #package source ^ ":" ^ #relative_path source ^ ":" ^ Int.toString line ^
                        ": kernel bypass: " ^ name)
                    (kernel_bypass_uses (HolbuildFileUtil.read_text (#source_path source)))
            in scanned := Redblackmap.insert (!scanned, #source_path source, found); found end
  in
    fn logical_name =>
      List.concat (map findings
        (List.filter (fn source => #package_id (#node source) <> hol)
           (map HolbuildBuildPlan.source_of
              (HolbuildBuildPlan.selected_closure plan (HolbuildBuildPlan.lookup plan logical_name)))))
  end

(* Compile the audit and its project-wide set once for all selectors. *)
fun check_script report project_theories =
  String.concatWith "\n"
      ["  val project_theories = Redblackset.addList (Redblackset.empty String.compare,",
       "    " ^ HolbuildToolchain.sml_list project_theories ^ ")",
       "  fun out s = (TextIO.output(" ^ report ^ ", s ^ \"\\n\"); TextIO.flushOut " ^ report ^ ")",
       "  fun fail s = (TextIO.output(TextIO.stdErr, \"holbuild: \" ^ s ^ \"\\n\");",
       "                TextIO.flushOut TextIO.stdErr; OS.Process.exit OS.Process.failure)",
       "  fun qualified thy name = thy ^ \"Theory.\" ^ name",
       "  fun by_name ((a, _), (b, _)) = String.compare(a, b)",
       "  fun theorem_oracles theory (name, th) =",
       "    case List.filter (fn s => s <> \"DISK_THM\") (#1 (Tag.dest_tag (Thm.tag th))) of",
       "        [] => []",
       "      | oracles => [qualified theory name ^ \": \" ^ String.concatWith \", \" oracles]",
       "  fun theorem_hypotheses theory (name, th) =",
       "    if null (Thm.hyp th) then []",
       "    else [qualified theory name ^ \": undischarged hypotheses\"]",
       "  fun project_theory thy = Redblackset.member (project_theories, thy)",
       "  fun theory_axioms thy =",
       "    map (fn (name, _) => qualified thy name ^ \": axiom\")",
       "        (Listsort.sort by_name (DB.axioms thy))",
       "  fun count n noun = Int.toString n ^ \" \" ^ noun ^ (if n = 1 then \"\" else \"s\")",
       "  fun check (theory, selected, source_findings) =",
       "    let",
       "      val stored = Listsort.sort by_name (DB.thms theory)",
       "      val checked =",
       "        case selected of",
       "            NONE => stored",
       "          | SOME name =>",
       "              (case List.filter (fn (n, _) => n = name) stored of",
       "                   [] => fail (\"theorem not found: \" ^ qualified theory name)",
       "                 | found => found)",
       "      val findings =",
       "        source_findings @",
       "        List.concat (map (theorem_oracles theory) checked) @",
       "        List.concat (map (theorem_hypotheses theory) checked) @",
       "        List.concat (map theory_axioms",
       "          (List.filter project_theory (theory :: Theory.ancestry theory)))",
       "      val subject =",
       "        case selected of NONE => theory ^ \"Theory\" | SOME name => qualified theory name",
       "    in",
       "      List.app out findings;",
       "      if null findings then",
       "        out (subject ^ \": clean (\" ^ count (length checked) \"theorem\" ^ \")\")",
       "      else",
       "        (out (subject ^ \": \" ^ count (length findings) \"finding\");",
       "         HolbuildCheckFailed := true)",
       "    end",
       ""]

(* Fingerprint rows share stdout with build and HOL messages. *)
fun fingerprint_script load output sources =
  let
    val sources = Base.unique_by #logical_name sources
    val theories = map (TheoryActions.theory_name_from_logical o #logical_name) sources
  in
    String.concatWith "\n"
      (["local"] @ map load sources @
      ["  val theories = " ^ HolbuildToolchain.sml_list theories,
       "  val trace = OS.Process.getEnv \"HOLBUILD_TEST_FINGERPRINT_BACKENDS\" = SOME \"1\"",
       "  val openssl = ref 0",
       "  val portable = ref 0",
       "  val digest =",
       "    if trace then fn produce =>",
       "      let val result = HolbuildHash.native_stream_sha256 produce",
       "          val count = if Option.isSome result then openssl else portable",
       "      in count := !count + 1; result end",
       "    else HolbuildHash.native_stream_sha256",
       "  fun oracles th =",
       "    case Listsort.sort String.compare",
       "           (List.filter (fn s => s <> \"DISK_THM\") (#1 (Tag.dest_tag (Thm.tag th)))) of",
       "        [] => \"-\"",
       "      | names => String.concatWith \",\" names",
       "  fun items thy (kind, stored) =",
       "    map (fn (name, th) =>",
       "            String.concatWith \"\\t\"",
       "              [\"fingerprint\", thy ^ \"Theory\", kind, name,",
       "               HolbuildFingerprint.thm_with_digest digest th,",
       "               oracles th] ^ \"\\n\")",
       "        (stored thy)",
       "  fun theory_items thy =",
       "    List.concat (map (items thy)",
       "      [(\"axiom\", DB.axioms), (\"definition\", DB.definitions), (\"theorem\", DB.theorems)])",
       "  val ancestry = Redblackset.listItems (Redblackset.addList",
       "    (Redblackset.empty String.compare,",
       "     List.concat (map (fn thy => thy :: Theory.ancestry thy) theories)))",
       "  val lines = List.concat (map theory_items ancestry)",
       "in",
       "  val _ = List.app (fn line => TextIO.output (" ^ output ^ ", line))",
       "                   (Listsort.sort String.compare lines)",
       "  val _ = TextIO.flushOut " ^ output,
       "  val _ = if trace then TextIO.output (TextIO.stdErr,",
       "    \"holbuild: fingerprint backends: openssl=\" ^ Int.toString (!openssl) ^",
       "    \" portable=\" ^ Int.toString (!portable) ^ \"\\n\") else ()",
       "end;",
       ""])
  end

fun with_check_targets tc cli_jobs build_mode theories inspect =
  let
    val project = HolbuildToolchain.time_phase "project.discover" Project.load
    val resolution = Project.resolution_for_toolchain tc
    val {index, ...} = Project.prepare_source_index "check" resolution project
    val logical_names = map (#logical_name o HolbuildCliExecutionPlan.find_theory_source "check" index) theories
    fun prebuild_and_rediscover late_targets targets =
      (Build.prebuild build_mode tc cli_jobs
         (BuildOptions.prebuild_request {for_check = true, late_targets = late_targets} targets);
       HolbuildToolchain.time_phase "check.project.rediscover" Project.load)
    (* One build, so that a theory only the loads need writes its files before
       a checked theory reads them, a load that another load writes included.
       The second build reports a load nothing writes. *)
    val targets = HolbuildBuildPlan.unique_strings (logical_names @ #run_loads project)
    val (known, late) = List.partition (Project.discovered resolution project index) targets
    fun prepare project = (project, Project.prepare_source_index "check" resolution project)
    val built as (project, {index, ...}) = prepare (prebuild_and_rediscover late known)
    val (project, {index, components}) =
      if List.all (Project.discovered resolution project index) late then built
      else prepare (prebuild_and_rediscover [] targets)
  in
    inspect {project = project, index = index, components = components,
             logical_names = logical_names}
  end

val hash_runtime = ["sml/spawn.sml", "sml/temp_path.sml", "sml/hash.sml"]

fun hash_runtime_script path_expression =
  String.concat (map (fn path => "use " ^ path_expression path ^ ";\n") hash_runtime)

fun display_lines path output =
  HolbuildFileUtil.with_input path (fn input =>
    let fun copy () =
      case TextIO.inputLine input of NONE => () | SOME line => (output line; copy ())
    in copy () end)

fun check_finished passed =
  (if HolbuildStatus.json_mode () then
     HolbuildStatus.emit_json "check_finished" [HolbuildStatus.json_bool_field "ok" passed]
   else ();
   if passed then ()
   else (HolbuildCommandSummary.exit_code := 1; OS.Process.exit OS.Process.failure))

fun local_check_runner argv =
  if not (HolbuildStatus.json_mode ()) then HolbuildToolchain.success (HolbuildToolchain.run_reserved argv)
  else
    let
      val dir = HolbuildTempPath.temporary "check-output"
      val _ = OS.FileSys.mkDir dir
      val stdout = OS.Path.concat (dir, "stdout")
      val stderr = OS.Path.concat (dir, "stderr")
      fun cleanup () = Base.remove_tree dir
      fun execute () =
        let
          val status = HolbuildToolchain.run_tracked_in_dir (OS.FileSys.getDir ()) [] argv
            {stdout = stdout, stderr = SOME stderr, status_file = OS.Path.concat (dir, "status"), timeout = NONE}
          val _ = display_lines stdout HolbuildStatus.message_stdout
          val _ = display_lines stderr HolbuildStatus.message_stderr
        in
          case Option.map #status status of
              SOME Posix.Process.W_EXITED => true
            | SOME (Posix.Process.W_EXITSTATUS 0w0) => true
            | _ => false
        end
    in
      (execute () before cleanup ()) handle e => (cleanup (); raise e)
    end

fun local_check tc {project, index, components, logical_names = _} from body =
  let
    val script = HolbuildToolchain.invocation_sml_file project "holbuild-check"
    val _ = HolbuildFileUtil.write_text script
              (hash_runtime_script (fn path => HolbuildToolchain.sml_string
                 (OS.Path.concat (HolbuildRuntimePaths.runtime_root (), path))) ^ body)
    fun cleanup () = HolbuildFileUtil.remove_file script
  in
    (HolbuildCliSession.run_check local_check_runner tc project {index = index, components = components} from script
     before cleanup ()) handle e => (cleanup (); raise e)
  end

fun remote_check tc {project, index, components, logical_names = _} cli_jobs {url, priority} from
    (sources : HolbuildSourceIndex.source list) make_script =
  let
    val jobs = Project.effective_jobs project cli_jobs
    val loads = #run_loads project
    val start = HolbuildCliSession.check_start tc project {index = index, components = components} from
    val targets = map (fn source => #package source ^ ":" ^ #logical_name source) sources
    val names = map #logical_name sources @ loads @ (case start of Client.DepsStart {theory, ...} => [theory] | _ => [])
    val planned = ref NONE
    fun plan () =
      case !planned of
          SOME run_plan => SOME run_plan
        | NONE =>
            let
              val plan = HolbuildBuildPlan.plan_targets components (#holdir tc) index (Base.unique_strings names)
              val options = BuildOptions.execution_defaults
                {proof_steps = false, already_ran = Binaryset.empty String.compare,
                 node_tactic_timeouts = HolbuildTacticTimeoutPolicy.no_timeouts, trknl = false}
              val run_plan = {plan = plan, options = options, toolchain_key = HolbuildToolchain.toolchain_key tc}
            in planned := SOME run_plan; SOME run_plan end
    val dir = HolbuildTempPath.temporary "fingerprint"
    val script = OS.Path.concat (dir, "check.sml")
    val root = Base.project_artifact_root project
    fun support path =
      let val dst = OS.Path.concat (dir, path)
      in
        Base.ensure_parent dst;
        Base.copy_binary (OS.Path.concat (HolbuildRuntimePaths.runtime_root (), path)) dst;
        dst
      end
    fun load source =
      "val _ = HolbuildRuntime.load (OS.Path.concat (valOf (OS.Process.getEnv \"HOLBUILD_RUN_ROOT\"), " ^
      HolbuildToolchain.sml_string (Base.root_relative root (Base.source_load_stem source)) ^ "));"
    fun write_script streams =
      let
        fun open_output name = "val " ^ name ^ " = TextIO.openOut (OS.Path.concat " ^
          "(valOf (OS.Process.getEnv \"HOLBUILD_RUN_OUTPUT_DIR\"), " ^ HolbuildToolchain.sml_string name ^ "));\n"
        val body =
          if streams then make_script load "TextIO.stdOut" "TextIO.stdOut"
          else "local\n" ^ open_output "report" ^ open_output "fingerprints" ^ "in\n" ^
               make_script load "report" "fingerprints" ^
               "val _ = (TextIO.closeOut report; TextIO.closeOut fingerprints);\nend;\n"
        val runtime = hash_runtime_script (fn path =>
          "(OS.Path.concat (valOf (OS.Process.getEnv \"HOLBUILD_RUN_ROOT\"), " ^
          HolbuildToolchain.sml_string (OS.Path.concat (".holbuild/run-src", path)) ^ "))")
      in HolbuildFileUtil.write_text script (runtime ^ body) end
    fun display reader write name run =
      let val path = OS.Path.concat (Client.run_output_dir dir (#name (run : Client.run)), name)
          val read = reader path
          fun copy input =
            case read input of
                NONE => ()
              | SOME chunk => (write chunk; copy input)
      in HolbuildFileUtil.with_input path copy end
    fun output_chunk _ input =
      case TextIO.inputN (input, 65536) of "" => NONE | chunk => SOME chunk
    val json = HolbuildStatus.json_mode ()
    fun write stream text = (HolbuildBoundedOutput.text (stream, text); TextIO.flushOut stream)
    val display_output =
      if json then display (fn _ => TextIO.inputLine) HolbuildStatus.message_stdout
      else display output_chunk (write TextIO.stdOut)
    fun diagnostic_paths NONE = (fn s => s)
      | diagnostic_paths (SOME {root = worker, holdir}) =
          let
            val packages = Base.unique_by #1 (map (fn source => (#package source, #package_root source)) index)
            val mounts = map (fn (pkg, dir) => (worker ^ "/.holbuild/action-src/" ^ pkg ^ "/", dir ^ "/")) packages
            val replacements = mounts @ [(worker ^ "/", root ^ "/"), (holdir ^ "/", #holdir tc ^ "/")]
            val prefixes = ["error in quse ", "error in load ", "Uncaught exception at ",
                            "Cannot find file ", "Use: non-existent file "]
          in
            fn line => if List.exists (fn prefix => String.isPrefix prefix line) prefixes
                       then Base.rewrite_all replacements line else line
          end
    fun diagnostic_chunk rewrite path =
      let val remaining = ref (OS.FileSys.fileSize path)
      in
        fn input => Option.map
          (fn line =>
            let val count = Position.fromInt (size line)
            in
              (* inputLine synthesizes a newline at EOF. *)
              if Position.> (count, !remaining) then rewrite (String.substring (line, 0, size line - 1))
              else (remaining := Position.- (!remaining, count); rewrite line)
            end)
          (TextIO.inputLine input)
      end
    fun locked f = HolbuildBuildExecCheckpointStorage.with_project_lock project "check" f
    fun run () =
      let
        val supports = map support hash_runtime
        fun execute streams =
          let
            val verbosity = HolbuildStatus.verbosity ()
            fun execute () = RunAction.execute false tc project jobs plan locked
             {request = Client.fingerprint_request
                {script = script, supports = supports, loads = loads, targets = Base.unique_strings targets,
                 start = start, streams = streams},
              url = SOME url, fetch_only = false, outputs_dir = dir, profile = NONE, held = [], preferred_host = NONE, priority = priority}
          in
            write_script streams;
            HolbuildStatus.set_verbosity HolbuildStatus.Quiet;
            (execute () before HolbuildStatus.set_verbosity verbosity)
            handle e => (HolbuildStatus.set_verbosity verbosity; raise e)
          end
        fun collect result =
          case #runs result of
              [(run, RunAction.Streams {status, paths})] =>
                (display_output "STDOUT" run;
                 display (diagnostic_chunk (diagnostic_paths paths))
                   (if json then HolbuildStatus.message_stderr else write TextIO.stdErr) "STDERR" run;
                 status = Client.Exited 0)
            | [(run, RunAction.Outputs)] =>
                (RunAction.require_finished result;
                 display_output "report" run; display_output "fingerprints" run; true)
            | [(_, RunAction.WorkerFailed "memory")] =>
                raise Error "remote check worker ran out of memory"
            | _ =>
                (RunAction.require_finished result;
                 HolbuildHolSharedCache.local_build_needed := true;
                 raise Error "remote check did not produce a result")
      in
        if not (null loads) then collect (execute true)
        else
          let val cached = execute false
          in case #runs cached of
                 [(_, RunAction.WorkerFailed "script")] => collect (execute true)
               | _ => collect cached
          end
      end
    fun cleanup () = Base.remove_tree dir
  in
    (run () before cleanup ()) handle e => (cleanup (); raise e)
  end

(* Fingerprinting needs HOL terms; ordinary checks only need stored metadata. *)
fun run_check_script tc cli_jobs build_mode theories make_script =
  with_check_targets tc cli_jobs build_mode theories
  (fn context as {project, index, components, logical_names} =>
  let
    val targets = HolbuildBuildPlan.unique_strings logical_names
    val sources = map (HolbuildCliExecutionPlan.find_theory_source "check" index) logical_names
    val from =
      case targets of
          [target] => SOME target
        | _ => HolbuildCliSession.infer_from_targets tc project {index = index, components = components} targets
    val script = make_script context sources
    val passed =
      case build_mode of
          Build.RemoteExec {url, priority, ...} =>
            remote_check tc context cli_jobs {url = url, priority = priority} from sources script
        | _ =>
            local_check tc context from
              (script (HolbuildToolchain.run_load_line o Base.source_load_stem) "TextIO.stdOut" "TextIO.stdOut")
  in
    check_finished passed
  end)

type check_theorem = {oracles : string list, hypotheses : bool, axiom : bool}
type check_data = {parents : string list, stored : (string * check_theorem) list}

(* Read no terms: tags and the presence of hypotheses are in the export metadata. *)
fun read_check_data path theory : check_data =
  let
    open HolbuildBuildExecLocalBuild
    fun items sexp =
      let fun loop (SSymbol "nil") acc = rev acc
            | loop (SCons (a, b)) acc = loop b (a :: acc)
            | loop _ _ = raise BadTheoryData
      in loop sexp [] end
    fun tagged tag (SCons (SSymbol name, rest)) =
          if name = tag then rest else raise BadTheoryData
      | tagged _ _ = raise BadTheoryData
    fun string (SString s) =
          (case String.scan Substring.getc (Substring.full s) of
               SOME (value, rest) => if Substring.isEmpty rest then value else raise BadTheoryData
             | NONE => raise BadTheoryData)
      | string _ = raise BadTheoryData
    val (header, core) =
      case items (parse_sexp (HolbuildFileUtil.read_text path)) of
          [SSymbol "theory", header, core, _, _] => (header, core)
        | _ => raise BadTheoryData
    val parents =
      case header of
          SCons (name, parents) =>
            if string name <> theory then raise BadTheoryData
            else map (fn SCons (name, _) => string name | _ => raise BadTheoryData) (items parents)
        | _ => raise BadTheoryData
    val (tables, exports) =
      case tagged "core-data" core of
          SCons pair => pair
        | _ => raise BadTheoryData
    val strings =
      case items (tagged "tables" tables) of
          table :: _ => Vector.fromList (map string (items (tagged "string-table" table)))
        | _ => raise BadTheoryData
    val theorems =
      case items (tagged "exports" exports) of
          [_, _, theorems] => items theorems
        | _ => raise BadTheoryData
    fun theorem entry =
      case items entry of
          [SInteger name, SCons (_, tags), info, terms] =>
            let
              val name =
                case HolbuildBuildExecProofSetup.strict_nonnegative_int name of
                    SOME i => Vector.sub (strings, i)
                  | NONE => raise BadTheoryData
              val axiom =
                case items info of
                    SInteger class :: SInteger _ :: _ =>
                      if List.exists (fn c => c = class) ["0", "1", "2"] then class = "0"
                      else raise BadTheoryData
                  | _ => raise BadTheoryData
              val hypotheses =
                case items terms of [] => raise BadTheoryData | _ :: hyps => not (null hyps)
              val oracles = Redblackset.listItems (Redblackset.addList
                (Redblackset.empty String.compare, List.filter (fn s => s <> "DISK_THM") (map string (items tags))))
            in (name, {oracles = oracles, hypotheses = hypotheses, axiom = axiom}) end
        | _ => raise BadTheoryData
    (* DB.bindl replaces an earlier binding with the same exact name. *)
    val stored = List.foldl (fn (entry, acc) => Redblackmap.insert (acc, #1 entry, #2 entry))
                  (Redblackmap.mkDict String.compare) (map theorem theorems)
  in
    {parents = parents, stored = Redblackmap.listItems stored}
  end
  handle HolbuildBuildExecLocalBuild.BadTheoryData => raise Error ("malformed theory data: " ^ path)
       | Subscript => raise Error ("invalid string index in theory data: " ^ path)

fun check_stored_data tc selections {project, index, components, logical_names} =
  let
    val hol = Project.hol_package_id tc project
    val bypass_findings = kernel_bypass_findings tc hol components index logical_names
    val sources = List.filter HolbuildNames.is_theory_source index
    val project_theories = Redblackset.addList
      (Redblackset.empty String.compare, project_theory_names hol index)
    val paths = List.foldl (fn (source, acc) =>
      Redblackmap.insert (acc, TheoryActions.theory_name_from_logical (#logical_name source),
        Base.one_with_suffix ".dat" (#theory_data (#artifacts source))))
      (Redblackmap.mkDict String.compare) sources
    val summaries : (string, check_data) Redblackmap.dict ref = ref (Redblackmap.mkDict String.compare)
    fun data thy =
      case Redblackmap.peek (!summaries, thy) of
          SOME summary => summary
        | NONE =>
            let
              val path = case Redblackmap.peek (paths, thy) of
                  SOME path => path | NONE => raise Error ("theory data not found: " ^ thy ^ "Theory")
              val summary = read_check_data path thy
            in summaries := Redblackmap.insert (!summaries, thy, summary); summary end
    fun qualified thy name = thy ^ "Theory." ^ name
    fun count n noun = Int.toString n ^ " " ^ noun ^ (if n = 1 then "" else "s")
    fun out s = HolbuildStatus.message_stdout (s ^ "\n")
    fun check (logical_name, {theory = _, theorem}) =
      let
        val thy = TheoryActions.theory_name_from_logical logical_name
        val summary = data thy
        val checked = case theorem of
            NONE => #stored summary
          | SOME name =>
              (case List.filter (fn (n, _) => n = name) (#stored summary) of
                   [] => raise Error ("theorem not found: " ^ qualified thy name)
                 | found => found)
        (* Theory.Graph.ancestryl folds left, prepending before visiting parents. *)
        fun ancestors parents state = List.foldl (fn (parent, (seen, acc)) =>
          if not (Redblackset.member (project_theories, parent)) orelse
             Redblackset.member (seen, parent) then (seen, acc)
          else ancestors (#parents (data parent)) (Redblackset.add (seen, parent), parent :: acc)) state parents
        val (_, ancestry) = ancestors (#parents summary) (Redblackset.empty String.compare, [])
        val ancestry = if Redblackset.member (project_theories, thy) then thy :: ancestry else ancestry
        fun axioms ancestor = map (fn (name, _) => qualified ancestor name ^ ": axiom")
          (List.filter (fn (_, info) => #axiom info) (#stored (data ancestor)))
        val findings = bypass_findings logical_name @
          List.mapPartial (fn (name, info) => if null (#oracles info) then NONE
            else SOME (qualified thy name ^ ": " ^ String.concatWith ", " (#oracles info))) checked @
          List.mapPartial (fn (name, info) => if #hypotheses info
            then SOME (qualified thy name ^ ": undischarged hypotheses") else NONE) checked @
          List.concat (map axioms ancestry)
        val subject = case theorem of NONE => thy ^ "Theory" | SOME name => qualified thy name
      in
        List.app out findings;
        out (subject ^ ": " ^ (if null findings then "clean (" ^ count (length checked) "theorem" ^ ")"
                                else count (length findings) "finding"));
        not (null findings)
      end
    val failed = ListPair.mapEq check (logical_names, selections)
  in
    check_finished (not (List.exists (fn failure => failure) failed))
  end

fun check_selectors tc cli_jobs build_mode {with_fingerprints} selectors =
  let
    val selections = map parse_check_selector selectors
    val theories = map #theory selections
    fun make_script {project, index, components, logical_names} sources load report fingerprints =
      let
        val hol = Project.hol_package_id tc project
        val project_theories = project_theory_names hol index
        val bypass_findings = kernel_bypass_findings tc hol components index logical_names
        fun block (source : HolbuildSourceIndex.source, {theory = _, theorem}) =
          let
            val theory = TheoryActions.theory_name_from_logical (#logical_name source)
            val selected =
              case theorem of
                  NONE => "NONE"
                | SOME name => "SOME " ^ HolbuildToolchain.sml_string name
            val findings = bypass_findings (#logical_name source)
          in
            load source ^ "\nval _ = check (" ^ HolbuildToolchain.sml_string theory ^ ", " ^
            selected ^ ", " ^ HolbuildToolchain.sml_list findings ^ ");\n"
          end
      in
        "local val HolbuildCheckFailed = ref false\n" ^
        check_script report project_theories ^ "in\n" ^
        String.concat (ListPair.mapEq block (sources, selections)) ^
        fingerprint_script load fingerprints sources ^
        "val _ = if !HolbuildCheckFailed then OS.Process.exit OS.Process.failure else ();\nend;\n"
      end
  in
    if with_fingerprints then
      run_check_script tc cli_jobs build_mode theories make_script
    else
      with_check_targets tc cli_jobs build_mode theories
        (check_stored_data tc selections)
  end

fun check_fingerprint tc cli_jobs build_mode selectors =
  let
    fun theory selector =
      case parse_check_selector selector of
          {theory, theorem = NONE} => theory
        | _ => raise Error "check --fingerprint takes a theory, not THEORY:THEOREM"
  in
    run_check_script tc cli_jobs build_mode (map theory selectors) (fn _ => fn sources => fn load => fn _ => fn out =>
      fingerprint_script load out sources)
  end

(* --generated-inputs starts from the package outputs present, and FILE stays
   while its generator's input key is KEY. *)
fun split_generated_inputs args =
  let
    fun keep kept value =
      case String.fields (fn c => c = #"=") value of
          fields as _ :: _ :: _ =>
            let
              val key = List.last fields
              val file = String.concatWith "=" (List.take (fields, length fields - 1))
            in
              if file <> "" andalso HolbuildHash.valid_sha256 key then (file, key) :: kept
              else raise Error ("invalid --keep-generated " ^ HolbuildHash.quote value ^ "; expected FILE=SHA256")
            end
        | _ => raise Error ("invalid --keep-generated " ^ HolbuildHash.quote value ^ "; expected FILE=SHA256")
    val args = Options.split_switches [("--generated-inputs", HolbuildSourceIndex.generated_inputs)] args
    val (kept, args) =
      Options.split_options (fn kept => fn (name, _, _) =>
        if name = "--keep-generated" then Options.ReadValue ("--keep-generated requires FILE=SHA256", keep kept)
        else Options.Keep kept) [] args
    val root = if null kept then "" else #root (Project.load ())
    val kept = map (fn (file, key) => (Base.normalize_path (HolbuildProject.abs_under root file), key)) kept
  in
    Base.keeps_generated_file := (fn {path, input_key} => List.exists (fn entry => entry = (path, input_key)) kept);
    args
  end

fun run tc cli_jobs args =
  let
    val ({url, remote_only}, args) = BuildOptions.split_remote_prebuild_flags "check" args
    val (priority, args) = BuildOptions.split_build_priority args
    val args = split_generated_inputs args
    datatype check_mode = Plain | Fingerprint | WithFingerprints
    val (mode, selectors) =
      case args of
          "--fingerprint" :: rest => (Fingerprint, rest)
        | "--with-fingerprints" :: rest => (WithFingerprints, rest)
        | _ => (Plain, args)
    val _ =
      case List.find (String.isPrefix "-") selectors of
          SOME flag => raise Error ("unknown check option: " ^ flag)
        | NONE => ()
    val build_mode =
      case url of
          SOME u => Build.remote_prebuild_mode u (remote_only orelse mode <> Plain) (Option.getOpt (priority, 0))
        | NONE => Build.BuildTargets
  in
    case (mode, selectors) of
        (Plain, []) => raise Error "usage: holbuild check THEORY[:THEOREM] [THEORY[:THEOREM] ...] | check --fingerprint THEORY [THEORY ...]"
      | (Fingerprint, []) => raise Error "check --fingerprint requires at least one theory"
      | (WithFingerprints, []) => raise Error "check --with-fingerprints requires at least one selector"
      | (Fingerprint, _) => check_fingerprint tc cli_jobs build_mode selectors
      | _ => check_selectors tc cli_jobs build_mode {with_fingerprints = mode = WithFingerprints} selectors
  end

end
