structure HolbuildGenerators : sig
  exception Error of string
  exception ErrorWithDebugArtifacts of
     string * HolbuildStatus.debug_artifacts
  exception Forbidden of string

  val initialize: unit -> unit
  val may_run: unit -> bool
  val run_selected: HolbuildProject.package -> string list -> int
  val require_planned_outputs:
     HolbuildProject.package -> (string -> string option) -> string list -> unit
  val settled_files:
     {marked: bool} ->
       (string -> HolbuildStatCache.ident -> string option) ->
         HolbuildProject.package ->
           {settled:
             {files: (string * (HolbuildStatCache.ident * string)) list,
               metadata: string * (HolbuildStatCache.ident * string)} list,
             unsettled_outputs: string list}
  val validate_package: HolbuildProject.package -> unit
end =
struct

structure Path = OS.Path
structure File = HolbuildFileUtil

exception Error of string
exception ErrorWithDebugArtifacts of string * HolbuildStatus.debug_artifacts
exception Forbidden of string

val forbidden = ref false

(* Read at startup, not when exporting the holbuild executable. *)
fun initialize () = forbidden := OS.Process.getEnv "HOLBUILD_NO_GENERATORS" = SOME "1"
fun may_run () = not (!forbidden)

fun die msg = raise Error msg
fun die_with_debug_artifacts msg artifacts =
  if HolbuildStatus.debug_artifacts_empty artifacts then die msg
  else raise ErrorWithDebugArtifacts (msg, artifacts)

fun member x xs = List.exists (fn y => x = y) xs

fun read_lines path = HolbuildKVCodec.lines (File.read_text_by_line path)

fun write_text path text =
  (File.ensure_parent path; File.write_text path text)
  handle e => die ("could not write " ^ path ^ ": " ^ General.exnMessage e)

fun file_hash label path =
  if File.readable path then HolbuildHash.file_sha256 path
  else die (label ^ " not found: " ^ path)

fun hash_text text = HolbuildHash.string_sha256 text

fun abs_under root rel = HolbuildProject.abs_under root rel

fun generator_state_dir package =
  Path.concat(HolbuildProject.package_artifact_root package, "generate")

fun generator_stem package generator =
  let
    val key = hash_text (HolbuildProject.package_name package ^ ":" ^ HolbuildProject.generator_name generator)
  in
    Path.concat(generator_state_dir package, key)
  end

fun metadata_path package generator = generator_stem package generator ^ ".key"
fun log_path package generator = generator_stem package generator ^ ".log"

fun retain_debug_artifacts () =
  HolbuildStatus.json_mode () andalso HolbuildStatus.retain_debug_artifacts ()

fun command_output_path package generator =
  if HolbuildStatus.json_mode () andalso not (retain_debug_artifacts ()) then HolbuildTempPath.temporary "generator-output"
  else log_path package generator

fun generator_output_detail output =
  if HolbuildStatus.json_mode () then
    let val text = File.read_text_by_line output handle _ => ""
    in
      if text = "" then ""
      else "\n--- generator output ---\n" ^ text ^ "--- end generator output ---\n"
    end
  else
    "; log: " ^ output

fun cleanup_command_output output =
  if HolbuildStatus.json_mode () andalso not (retain_debug_artifacts ()) then File.remove_file output else ()

fun command_debug_artifacts output =
  if retain_debug_artifacts () andalso File.readable output then {log = SOME output, scan = NONE}
  else HolbuildStatus.no_debug_artifacts

fun dependency_result deps name =
  case List.find (fn (dep_name, _) => dep_name = name) deps of
      SOME (_, result) => result
    | NONE => die ("internal missing generator dependency result: " ^ name)

(* HASH_OF LABEL PATH: the hash of file PATH, a LABEL. *)
fun input_line hash_of root generator rel =
  let val path = abs_under root rel
  in "input=" ^ rel ^ "@" ^ hash_of ("generator " ^ HolbuildProject.generator_name generator ^ " input") path end

fun command_arg_line arg = "command_arg_sha256=" ^ hash_text arg

fun dependency_line dep_results dep =
  "dep=" ^ dep ^ "@" ^ dependency_result dep_results dep

(* The generator key hashes the lines in order, including the final newline. *)
fun input_key_with hash_of package dep_results generator =
  let
    val root = HolbuildProject.package_root package
    val lines =
      ["holbuild-generate-v1",
       "package=" ^ HolbuildProject.package_name package,
       "name=" ^ HolbuildProject.generator_name generator] @
      map command_arg_line (HolbuildProject.generator_command generator) @
      map (input_line hash_of root generator) (HolbuildProject.generator_inputs generator) @
      map (dependency_line dep_results) (HolbuildProject.generator_deps generator)
  in
    hash_text (HolbuildKVCodec.render lines)
  end

fun input_key package = input_key_with file_hash package

fun output_line_with hash_of root rel =
  let val path = abs_under root rel
  in "output=" ^ rel ^ "@" ^ hash_of "generator output" path end

fun output_line root rel = output_line_with file_hash root rel

fun metadata_text package generator key =
  let
    val root = HolbuildProject.package_root package
    val output_lines = map (output_line root) (HolbuildProject.generator_outputs generator)
  in
    HolbuildKVCodec.render (["holbuild-generate-result-v1", "input_key=" ^ key] @ output_lines)
  end

fun line_present line lines = List.exists (fn existing => existing = line) lines

fun output_recorded hash_of package lines rel =
  line_present (output_line_with hash_of (HolbuildProject.package_root package) rel) lines
  handle Error _ => false

fun metadata_lines_up_to_date hash_of package generator key lines =
  line_present "holbuild-generate-result-v1" lines andalso
  line_present ("input_key=" ^ key) lines andalso
  List.all (output_recorded hash_of package lines) (HolbuildProject.generator_outputs generator)

fun metadata_up_to_date package generator key =
  let val path = metadata_path package generator
  in File.readable path andalso metadata_lines_up_to_date file_hash package generator key (read_lines path) end
  handle _ => false

fun ensure_output_parents package generator =
  let val root = HolbuildProject.package_root package
  in List.app (fn rel => File.ensure_parent (abs_under root rel)) (HolbuildProject.generator_outputs generator) end

fun run_command package generator =
  let
    val output = command_output_path package generator
    val _ = File.ensure_parent output
    val _ = ensure_output_parents package generator
    val status = HolbuildToolchain.run_in_dir_to_file
                   (HolbuildProject.package_root package)
                   (HolbuildProject.generator_command generator)
                   output
  in
    if HolbuildToolchain.success status then
      cleanup_command_output output
    else
      let
        val detail = generator_output_detail output
        val artifacts = command_debug_artifacts output
        val _ = cleanup_command_output output
      in
        die_with_debug_artifacts
          ("generator " ^ HolbuildProject.generator_name generator ^ " failed" ^ detail)
          artifacts
      end
  end

fun verify_outputs package generator =
  let
    val root = HolbuildProject.package_root package
    fun verify rel =
      let val path = abs_under root rel
      in if File.readable path then ()
         else die ("generator " ^ HolbuildProject.generator_name generator ^ " did not produce declared output: " ^ rel)
      end
  in
    List.app verify (HolbuildProject.generator_outputs generator)
  end

fun refuse package generator reason =
  raise Forbidden
    ("generator " ^ HolbuildProject.generator_name generator ^ " of package " ^
     HolbuildProject.package_name package ^ " can't run here (HOLBUILD_NO_GENERATORS=1): " ^ reason ^
     ". Run `holbuild build --dry-run --remote-only` for the same targets where its tools are")

fun run_one package dep_results generator =
  let
    val key = input_key package dep_results generator
              handle Error msg => if !forbidden then refuse package generator msg else die msg
    val ran = not (metadata_up_to_date package generator key)
    val _ =
      if ran andalso !forbidden then
        refuse package generator "its outputs are missing or out of date"
      else if ran then
        (run_command package generator;
         verify_outputs package generator;
         write_text (metadata_path package generator) (metadata_text package generator key))
      else ()
    val result = hash_text (File.read_text_by_line (metadata_path package generator))
  in
    ((HolbuildProject.generator_name generator, result), ran)
  end

fun duplicate_name names =
  case names of
      [] => NONE
    | name :: rest => if member name rest then SOME name else duplicate_name rest

fun duplicate_output generators =
  let
    fun add_output owner (output, (seen, duplicate)) =
      case duplicate of
          SOME _ => (seen, duplicate)
        | NONE =>
            (case Binarymap.peek(seen, output) of
                 SOME first => (seen, SOME (output, first, owner))
               | NONE => (Binarymap.insert(seen, output, owner), NONE))
    fun add_generator (generator, state) =
      let val owner = HolbuildProject.generator_name generator
      in List.foldl (add_output owner) state (HolbuildProject.generator_outputs generator) end
    val (_, duplicate) =
      List.foldl add_generator (Binarymap.mkDict String.compare, NONE) generators
        : (string, string) Binarymap.dict * (string * string * string) option
  in
    duplicate
  end

fun generator_named generators name =
  List.find (fn generator => HolbuildProject.generator_name generator = name) generators

fun validate_generators generators =
  let
    val names = map HolbuildProject.generator_name generators
    val _ =
      case duplicate_name names of
          NONE => ()
        | SOME name => die ("duplicate generator name: " ^ name)
    val _ =
      case duplicate_output generators of
          NONE => ()
        | SOME (output, first, second) =>
            die ("generator output " ^ output ^ " is produced by both " ^ first ^ " and " ^ second)
    fun validate_dep generator dep =
      case generator_named generators dep of
          SOME _ => ()
        | NONE => die ("generator " ^ HolbuildProject.generator_name generator ^ " depends on unknown generator " ^ dep)
    val _ = List.app (fn generator => List.app (validate_dep generator) (HolbuildProject.generator_deps generator)) generators
  in
    ()
  end

fun topo_sort generators =
  let
    val _ = validate_generators generators
    fun unique_deps deps =
      let
        fun add (dep, (seen, kept)) =
          if Binaryset.member(seen, dep) then (seen, kept)
          else (Binaryset.add(seen, dep), dep :: kept)
        val (_, kept) = List.foldl add (Binaryset.empty String.compare, []) deps
      in
        rev kept
      end
    fun add_generator (generator, (by_name, indegrees, dependents)) =
      let
        val name = HolbuildProject.generator_name generator
        val deps = unique_deps (HolbuildProject.generator_deps generator)
        fun add_dependent (dep, dict) =
          let val existing = Option.getOpt(Binarymap.peek(dict, dep), [])
          in Binarymap.insert(dict, dep, name :: existing) end
      in
        (Binarymap.insert(by_name, name, generator),
         Binarymap.insert(indegrees, name, length deps),
         List.foldl add_dependent dependents deps)
      end
    val (by_name, initial_indegrees, dependents) =
      List.foldl add_generator
        (Binarymap.mkDict String.compare, Binarymap.mkDict String.compare, Binarymap.mkDict String.compare)
        generators
        : (string, HolbuildProject.generator) Binarymap.dict *
          (string, int) Binarymap.dict *
          (string, string list) Binarymap.dict
    fun indegree dict name = Option.getOpt(Binarymap.peek(dict, name), 0)
    fun ready_names () =
      List.foldr
        (fn (generator, acc) =>
            let val name = HolbuildProject.generator_name generator
            in if indegree initial_indegrees name = 0 then name :: acc else acc end)
        [] generators
    fun pop_queue queue =
      case queue of
          (item :: front, back) => SOME (item, (front, back))
        | ([], []) => NONE
        | ([], back) => pop_queue (rev back, [])
    (* The initial queue and each dependent list follow manifest order.  Append
       newly ready work, rather than re-sorting it ahead of work that was ready
       earlier, so this remains a stable FIFO topological schedule. *)
    fun push_back item (front, back) = (front, item :: back)
    fun process_dependent (dependent, (indegrees, queue)) =
      let
        val count = indegree indegrees dependent - 1
        val indegrees' = Binarymap.insert(indegrees, dependent, count)
      in
        if count = 0 then (indegrees', push_back dependent queue)
        else (indegrees', queue)
      end
    fun generator_for name =
      Binarymap.find(by_name, name)
      handle Binarymap.NotFound => die ("internal missing generator: " ^ name)
    fun loop done ordered count indegrees queue =
      case pop_queue queue of
          NONE =>
            if count = length generators then rev ordered
            else die "generator dependency cycle"
        | SOME (name, queue') =>
            if Binaryset.member(done, name) then
              loop done ordered count indegrees queue'
            else
              let
                val generator = generator_for name
                val done' = Binaryset.add(done, name)
                val newly_unblocked = rev (Option.getOpt(Binarymap.peek(dependents, name), []))
                val (indegrees', queue'') =
                  List.foldl process_dependent (indegrees, queue') newly_unblocked
              in
                loop done' (generator :: ordered) (count + 1) indegrees' queue''
              end
  in
    loop (Binaryset.empty String.compare) [] 0 initial_indegrees (ready_names (), [])
  end

fun selected_generator_names generators requested =
  let
    fun add (name, selected) =
      if List.exists (fn existing => existing = name) selected then selected
      else
        case generator_named generators name of
            NONE => die ("unknown generator " ^ name)
          | SOME generator =>
              List.foldl add (name :: selected) (HolbuildProject.generator_deps generator)
  in
    List.foldl add [] requested
  end

fun run_selected package requested =
  let val generators = HolbuildProject.package_generators package
  in
    if null requested then 0
    else
      let
        val selected = selected_generator_names generators requested
        val ordered = topo_sort generators
        fun wanted generator =
          List.exists (fn name => name = HolbuildProject.generator_name generator) selected
        fun run (generator, state as (dep_results, count)) =
          if wanted generator then
            let val (result, ran) = run_one package dep_results generator
            in (result :: dep_results, if ran then count + 1 else count) end
          else state
      in
        #2 (List.foldl run ([], 0) ordered)
      end
  end

(* Fails if an output of these generators, or of ones they depend on, isn't the one this
   run planned with. PLANNED has the hashes of those that it read as sources; the others
   are compared with their record. Another process may have run the generator since. *)
fun require_planned_outputs package planned requested =
  let
    val generators = HolbuildProject.package_generators package
    val selected = selected_generator_names generators requested
    fun check generator =
      let
        val lines = read_lines (metadata_path package generator) handle _ => []
        fun stands rel =
          case planned rel of
              NONE => output_recorded file_hash package lines rel
            | SOME hash =>
                (file_hash "generator output" (abs_under (HolbuildProject.package_root package) rel) = hash
                 handle Error _ => false)
      in
        case List.find (not o stands) (HolbuildProject.generator_outputs generator) of
            NONE => ()
          | SOME output =>
              die ("generated output " ^ output ^ " of package " ^
                   HolbuildProject.package_name package ^ " changed while holbuild was running")
      end
  in
    List.app check
      (List.filter (fn generator => member (HolbuildProject.generator_name generator) selected) generators)
  end

fun settled_files {marked} cached_hash package =
  let
    val root = HolbuildProject.package_root package
    val stat = if marked then HolbuildStatCache.regular_ident else HolbuildStatCache.stat_ident
    val read_metadata = if marked then File.read_regular_text else File.read_text_by_line
    fun hash_file label path = if marked then File.hash_regular path else file_hash label path
    fun file_stamp path =
      case stat path of
          SOME stamp => stamp
        | NONE => die ("cannot stat generator file: " ^ path)
    fun read_stamped path stamp read =
      let val value = read path
      in
        if stat path = SOME stamp then value
        else die ("generator file changed while reading: " ^ path)
      end
    fun snapshot lookup path =
      let
        val stamp = file_stamp path
        val hash =
          case lookup path stamp of
              SOME hash => hash
            | NONE => read_stamped path stamp (hash_file "generator file")
      in
        (path, (stamp, hash))
      end
    fun settle (generator, (dep_results, settled, unsettled)) =
      let
        val metadata = metadata_path package generator
        val outputs = map (abs_under root) (HolbuildProject.generator_outputs generator)
        fun not_settled () = (dep_results, settled, outputs @ unsettled)
      in
        let
          val metadata_stamp = file_stamp metadata
          val text = read_stamped metadata metadata_stamp read_metadata
          val lines = HolbuildKVCodec.lines text
          val paths = map (abs_under root) (HolbuildProject.generator_inputs generator) @ outputs
          fun verify lookup =
            let
              val files = map (snapshot lookup) paths
              fun hash_of label path =
                case List.find (fn (p, _) => p = path) files of
                    SOME (_, (_, hash)) => hash
                  | NONE => hash_file label path
              val key = input_key_with hash_of package dep_results generator
            in
              if metadata_lines_up_to_date hash_of package generator key lines then SOME files else NONE
            end
          val used_cache = ref false
          fun lookup path stamp =
            case cached_hash path stamp of
                hit as SOME _ => (used_cache := true; hit)
              | NONE => NONE
          val verified =
            case verify lookup of
                NONE => if !used_cache then verify (fn _ => fn _ => NONE) else NONE
              | result => result
        in
          case verified of
              NONE => not_settled ()
            | SOME files =>
                let val hash = hash_text text
                in
                  ((HolbuildProject.generator_name generator, hash) :: dep_results,
                   {metadata = (metadata, (metadata_stamp, hash)), files = files} :: settled, unsettled)
                end
        end
        handle Error _ => not_settled ()
             | IO.Io _ => not_settled ()
      end
    val (_, settled, unsettled) = List.foldl settle ([], [], []) (topo_sort (HolbuildProject.package_generators package))
  in
    {settled = settled, unsettled_outputs = unsettled}
  end

fun validate_package package = ignore (topo_sort (HolbuildProject.package_generators package))

end
