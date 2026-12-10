structure HolbuildCliCheck : sig
  val run : HolbuildToolchain.t -> int option -> string list -> unit
end =
struct

structure Build = HolbuildCliBuild
structure BuildOptions = HolbuildCliBuildOptions
structure Project = HolbuildCliProjectContext
structure Base = HolbuildBuildExecBase
structure TheoryActions = HolbuildBuildExecTheoryActions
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

(* Source-index IDs distinguish the implicit HOL package from project dependencies. *)
fun hol_package_id tc project =
  let
    val graph = HolbuildProjectGraph.resolve {project = project, resolution = Project.resolution_for_toolchain tc}
    val hol = HolbuildProjectGraph.hol graph
  in
    case List.find (fn package => HolbuildProjectGraph.package_id package = hol)
                   (HolbuildProjectGraph.packages graph) of
        SOME package => HolbuildSourceIndex.source_graph_package_id package
      | NONE => raise Error "dependency graph has no hol package"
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

(* Loading from disk preserves oracle tags. Find axioms by scanning the ancestry. *)
fun check_script {source : HolbuildSourceIndex.source, theorem, project_theories, source_findings} =
  let
    val sml_string = HolbuildToolchain.sml_string
    val theory = TheoryActions.theory_name_from_logical (#logical_name source)
    val selected =
      case theorem of
          NONE => "NONE"
        | SOME name => "SOME " ^ sml_string name
  in
    String.concatWith "\n"
      [HolbuildToolchain.run_load_line (Base.source_load_stem source),
       "local",
       "  val theory = " ^ sml_string theory,
       "  val selected : string option = " ^ selected,
       "  val project_theories = " ^ HolbuildToolchain.sml_list project_theories,
       "  val source_findings = " ^ HolbuildToolchain.sml_list source_findings,
       "  fun out s = (TextIO.output(TextIO.stdOut, s ^ \"\\n\"); TextIO.flushOut TextIO.stdOut)",
       "  fun fail s = (TextIO.output(TextIO.stdErr, \"holbuild: \" ^ s ^ \"\\n\");",
       "                TextIO.flushOut TextIO.stdErr; OS.Process.exit OS.Process.failure)",
       "  fun qualified thy name = thy ^ \"Theory.\" ^ name",
       "  fun by_name ((a, _), (b, _)) = String.compare(a, b)",
       "  val stored = Listsort.sort by_name (DB.thms theory)",
       "  val checked =",
       "    case selected of",
       "        NONE => stored",
       "      | SOME name =>",
       "          (case List.filter (fn (n, _) => n = name) stored of",
       "               [] => fail (\"theorem not found: \" ^ qualified theory name)",
       "             | found => found)",
       "  fun theorem_oracles (name, th) =",
       "    case List.filter (fn s => s <> \"DISK_THM\") (#1 (Tag.dest_tag (Thm.tag th))) of",
       "        [] => []",
       "      | oracles => [qualified theory name ^ \": \" ^ String.concatWith \", \" oracles]",
       "  fun theorem_hypotheses (name, th) =",
       "    if null (Thm.hyp th) then []",
       "    else [qualified theory name ^ \": undischarged hypotheses\"]",
       "  fun project_theory thy = List.exists (fn t => t = thy) project_theories",
       "  fun theory_axioms thy =",
       "    map (fn (name, _) => qualified thy name ^ \": axiom\")",
       "        (Listsort.sort by_name (DB.axioms thy))",
       "  val findings =",
       "    source_findings @",
       "    List.concat (map theorem_oracles checked) @",
       "    List.concat (map theorem_hypotheses checked) @",
       "    List.concat (map theory_axioms",
       "                   (List.filter project_theory (theory :: Theory.ancestry theory)))",
       "  fun count n noun = Int.toString n ^ \" \" ^ noun ^ (if n = 1 then \"\" else \"s\")",
       "  val subject =",
       "    case selected of NONE => theory ^ \"Theory\" | SOME name => qualified theory name",
       "in",
       "  val _ = List.app out findings",
       "  val _ =",
       "    if null findings then",
       "      out (subject ^ \": clean (\" ^ count (length checked) \"theorem\" ^ \")\")",
       "    else",
       "      (out (subject ^ \": \" ^ count (length findings) \"finding\");",
       "       HolbuildCheckFailed := true)",
       "end;",
       ""]
  end

(* Fingerprint rows share stdout with build and HOL messages. *)
fun fingerprint_script sources =
  let
    val sources = Base.unique_by #logical_name sources
    val theories = map (TheoryActions.theory_name_from_logical o #logical_name) sources
  in
    String.concatWith "\n"
      (["local"] @ map (HolbuildToolchain.run_load_line o Base.source_load_stem) sources @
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
       "  val _ = List.app (fn line => TextIO.output (TextIO.stdOut, line))",
       "                   (Listsort.sort String.compare lines)",
       "  val _ = TextIO.flushOut TextIO.stdOut",
       "  val _ = if trace then TextIO.output (TextIO.stdErr,",
       "    \"holbuild: fingerprint backends: openssl=\" ^ Int.toString (!openssl) ^",
       "    \" portable=\" ^ Int.toString (!portable) ^ \"\\n\") else ()",
       "end;",
       ""])
  end

fun with_check_targets tc cli_jobs build_mode theories inspect =
  let
    val project = HolbuildToolchain.time_phase "project.discover" Project.load
    val {index, ...} = Project.prepare_source_index "check" (Project.resolution_for_toolchain tc) project
    val logical_names = map (#logical_name o HolbuildCliExecutionPlan.find_theory_source "check" index) theories
    val targets = HolbuildBuildPlan.unique_strings logical_names
    val _ = Build.prebuild build_mode tc cli_jobs (BuildOptions.prebuild_request {for_check = true} targets)
    fun rediscover () = HolbuildToolchain.time_phase "check.project.rediscover" Project.load
    val project = rediscover ()
    val project =
      case #run_loads project of
          [] => project
        | loads =>
            (Build.prebuild build_mode tc cli_jobs (BuildOptions.prebuild_request {for_check = true} loads);
             rediscover ())
    val {index, components} = Project.prepare_source_index "check" (Project.resolution_for_toolchain tc) project
  in
    inspect {project = project, index = index, components = components,
             logical_names = logical_names}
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
    val script_path = HolbuildToolchain.invocation_sml_file project "holbuild-check"
    val root = HolbuildRuntimePaths.runtime_root ()
    fun load path = "use " ^ HolbuildToolchain.sml_string (OS.Path.concat (root, path)) ^ ";\n"
    val hash_runtime = String.concat (map load ["sml/spawn.sml", "sml/temp_path.sml", "sml/hash.sml"])
    val _ = HolbuildFileUtil.write_text script_path (hash_runtime ^ make_script context sources)
    fun cleanup () = OS.FileSys.remove script_path handle OS.SysErr _ => ()
    val status =
      HolbuildCliSession.run_check tc project {index = index, components = components} from script_path
      handle e => (cleanup (); raise e)
  in
    cleanup ();
    if HolbuildToolchain.success status then () else OS.Process.exit OS.Process.failure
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
    val hol = hol_package_id tc project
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
    fun out s = (HolbuildBoundedOutput.text (TextIO.stdOut, s ^ "\n"); TextIO.flushOut TextIO.stdOut)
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
    if List.exists (fn failure => failure) failed then OS.Process.exit OS.Process.failure else ()
  end

fun check_selectors tc cli_jobs build_mode {with_fingerprints} selectors =
  let
    val selections = map parse_check_selector selectors
    val theories = map #theory selections
    fun make_script {project, index, components, logical_names} sources =
      let
        val hol = hol_package_id tc project
        val project_theories = project_theory_names hol index
        val bypass_findings = kernel_bypass_findings tc hol components index logical_names
        fun block (source : HolbuildSourceIndex.source, {theory = _, theorem}) =
          check_script {source = source, theorem = theorem,
                        project_theories = project_theories,
                        source_findings = bypass_findings (#logical_name source)}
      in
        "local val HolbuildCheckFailed = ref false in\n" ^
        String.concat (ListPair.mapEq block (sources, selections)) ^
        fingerprint_script sources ^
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
    run_check_script tc cli_jobs build_mode (map theory selectors) (fn _ => fingerprint_script)
  end

fun run tc cli_jobs args =
  let
    val ({url, remote_only}, args) = BuildOptions.split_remote_prebuild_flags "check" args
    val selectors =
      case args of
          "--fingerprint" :: rest => rest
        | "--with-fingerprints" :: rest => rest
        | _ => args
    val _ =
      case List.find (String.isPrefix "-") selectors of
          SOME flag => raise Error ("unknown check option: " ^ flag)
        | NONE => ()
    val build_mode =
      case url of
          SOME u => Build.remote_prebuild_mode u remote_only
        | NONE => Build.BuildTargets
  in
    case args of
        "--fingerprint" :: (theories as _ :: _) => check_fingerprint tc cli_jobs build_mode theories
      | [] => raise Error "usage: holbuild check THEORY[:THEOREM] [THEORY[:THEOREM] ...] | check --fingerprint THEORY [THEORY ...]"
      | ["--fingerprint"] => raise Error "check --fingerprint requires at least one theory"
      | "--with-fingerprints" :: (selectors as _ :: _) =>
          check_selectors tc cli_jobs build_mode {with_fingerprints = true} selectors
      | ["--with-fingerprints"] => raise Error "check --with-fingerprints requires at least one selector"
      | selectors => check_selectors tc cli_jobs build_mode {with_fingerprints = false} selectors
  end

end
