structure HolbuildDependencies : sig
  exception Error of string

  type t =
    { loads : string list,
      uses : string list,
      extra_deps : string list,
      extra_outputs : string list,
      holdep_mentions : string list }
  datatype 'a outcome = Done of 'a | Failed of exn
  type analyser_result =
    {output : string, pressure : string, response : string option, status : OS.Process.status, stderr : string}

  val add_response_field : (unit -> string) -> string -> string -> t -> t
  val analyser_failure : analyser_result -> string
  val analyser_response: string -> string -> string option
  val blank_comments_and_strings: string -> string
  val configure_analyser_for_holdir: string -> unit
  val current_analyser_path: unit -> string option
  val empty_deps: unit -> t
  val extract : string -> t
  val extract_cached_with_hash : {cache_path : string, source_hash : string, source_path : string} -> t
  val extract_textual : string -> t
  val finish_deps : t -> t
  val is_word_char: char -> bool
  val outcome_value: 'a outcome -> 'a
  type analysis = {deps : t, headers : string list}
  val analyse_edited_theory: {source_path: string, source_hash: string, source_text: string} -> analysis
  val cached_theory_analysis: string -> string -> string list list option
  val analyse_inputs: {cache_path: string option, source_hash: string, source_path: string} list -> analysis list
  val prefetch_cached_with_hash:
     {cache_path: string, source_hash: string, source_path: string} list ->
       t option list
  val run_analyser : {analyser : string, capture_stderr : bool, request : string} -> analyser_result
  val set_analyser_jobs: int -> unit
  val textual_extra_outputs: {regular: bool} -> string -> string list
end =
struct

structure Path = OS.Path

exception Error of string


type t =
  { loads : string list,
    uses : string list,
    extra_deps : string list,
    extra_outputs : string list,
    holdep_mentions : string list }

type analysis = {deps : t, headers : string list}

type analyser_result =
  {output : string, pressure : string, response : string option, status : OS.Process.status, stderr : string}

val cache_version = "holbuild-dependencies-cache-v4"
val extractor_version = "holbuild-hol-analyser-deps-v4"
(* identity names what the analyser's answers depend on; see
   HolbuildHolSharedCache.analyser_identity_for_holdir. *)
val analyser : {path : string, identity : string} option ref = ref NONE

fun set_analyser a = analyser := SOME a
fun clear_analyser () = analyser := NONE
fun current_analyser_path () = Option.map #path (!analyser)

fun configure_analyser_for_holdir holdir =
  if holdir = "" then clear_analyser ()
  else set_analyser (HolbuildHolSharedCache.analyser_for_holdir holdir)

(* Without a HOL toolchain the textual extractor answers instead. *)
fun analyser_identity () =
  case !analyser of
      SOME {identity, ...} => identity
    | NONE => "textual"

(* Workaround for a released Poly/ML, to drop once the toolchain's Poly/ML has
   the heap-sizing and segmentation rework of Poly/ML master (49ae4e76 and
   neighbours, in no release yet; #280 tracks the removal): without a floor the
   analyser cannot allocate a source of a few MB from Poly's 8 MB initial heap
   - the parallel collector reports "Completed with insufficient space", the
   runtime prints "Run out of store - interrupting threads", waits 5 s and the
   process exits non-zero, failing the build that spawned it (issue #278).
   128 MB covers sources several times the largest one measured (a 2.3 MB
   generated source needed more than the 8 MB default and was comfortable at
   50 MB), and Poly maps the heap lazily, so a small source costs nothing; the
   measured peak RSS of that batch is 89 MB at a 64 MB floor and 123 MB here.
   The options go on the command line of every analyser process: Poly's runtime
   consumes its own options wherever they appear and leaves the rest. *)
val analyser_min_heap_mb = 128

(* The analyser allocates fast and keeps little: the dependency request on a
   130 MB script holds under 300 MB live, yet at Poly's default GC target
   the heap grew to 1.2-1.5 GB.  Allowing 30% of the time in GC kept it under
   800 MB at the same run time.  The heap still grows as far as it must. *)
val analyser_gc_percent = 30

fun analyser_runtime_args () =
  ["--gcthreads", "1",
   "--minheap", Int.toString analyser_min_heap_mb,
   "--maxheap", "4096",
   "--gcpercent", Int.toString analyser_gc_percent]

fun add_unique item items =
  if List.exists (fn x => x = item) items then items else item :: items

fun insert_sorted item items =
  case items of
      [] => [item]
    | x :: xs =>
        case String.compare(item, x) of
            LESS => item :: items
          | EQUAL => items
          | GREATER => x :: insert_sorted item xs

fun sort_unique items = List.foldl (fn (item, acc) => insert_sorted item acc) [] items

fun read_all path =
  let
    val input = TextIO.openIn path
      handle e => raise Error ("could not read " ^ path ^ ": " ^ General.exnMessage e)
  in
    TextIO.inputAll input before TextIO.closeIn input
    handle e => (TextIO.closeIn input; raise e)
  end

val is_word_char = HolbuildSmlDependencyScan.is_word_char
val blank_comments_and_strings = HolbuildSmlDependencyScan.blank_comments_and_strings

fun scan_dependencies text =
  HolbuildSmlDependencyScan.scan_dependencies text
  handle HolbuildSmlDependencyScan.Error msg => raise Error msg

fun extract_textual path =
  let
    val {loads, uses, extra_deps, extra_outputs} = scan_dependencies (read_all path)
  in
    {loads = sort_unique loads, uses = sort_unique uses,
     extra_deps = sort_unique extra_deps,
     extra_outputs = sort_unique extra_outputs,
     holdep_mentions = []}
  end

fun textual_extra_outputs {regular} path =
  let val text = if regular then HolbuildFileUtil.read_regular_text path else read_all path
  in sort_unique (#extra_outputs (scan_dependencies text)) handle Error _ => [] end

fun empty_deps () =
  {loads = [], uses = [], extra_deps = [], extra_outputs = [], holdep_mentions = []} : t

fun add_response_field source_path_for_error field value
      ({loads, uses, extra_deps, extra_outputs, holdep_mentions} : t) =
  case field of
      "load" => {loads = value :: loads, uses = uses, extra_deps = extra_deps,
                  extra_outputs = extra_outputs, holdep_mentions = holdep_mentions}
    | "use" => {loads = loads, uses = value :: uses, extra_deps = extra_deps,
                 extra_outputs = extra_outputs, holdep_mentions = holdep_mentions}
    | "extra-dep" => {loads = loads, uses = uses, extra_deps = value :: extra_deps,
                       extra_outputs = extra_outputs, holdep_mentions = holdep_mentions}
    | "extra-output" => {loads = loads, uses = uses, extra_deps = extra_deps,
                          extra_outputs = value :: extra_outputs, holdep_mentions = holdep_mentions}
    | "mention" => {loads = loads, uses = uses, extra_deps = extra_deps,
                     extra_outputs = extra_outputs, holdep_mentions = value :: holdep_mentions}
    | _ => raise Error ("bad analyser response field for " ^ source_path_for_error () ^ ": " ^ field)

fun finish_deps ({loads, uses, extra_deps, extra_outputs, holdep_mentions} : t) =
  {loads = sort_unique loads, uses = sort_unique uses,
   extra_deps = sort_unique extra_deps,
   extra_outputs = sort_unique extra_outputs,
   holdep_mentions = sort_unique holdep_mentions}

fun assoc id pairs =
  case pairs of
      [] => NONE
    | (k, v) :: rest => if k = id then SOME v else assoc id rest

fun parse_analyser_response response id_paths =
  let
    val lines = String.tokens (fn c => c = #"\n") response
    fun add_source ((id, path), dict) =
      case Binarymap.peek(dict, id) of
          NONE => Binarymap.insert(dict, id, path)
        | SOME _ => raise Error ("duplicate analyser request id: " ^ id)
    val source_paths =
      List.foldl add_source (Binarymap.mkDict String.compare) id_paths
    fun source_for id =
      Option.getOpt(Binarymap.peek(source_paths, id), "file " ^ id)
    fun expected id = Option.isSome (Binarymap.peek(source_paths, id))
    fun missing_response completed =
      case List.find (fn (id, _) => not (Option.isSome (Binarymap.peek(completed, id)))) id_paths of
          SOME (id, _) => raise Error ("analyser response missing file: " ^ source_for id)
        | NONE => ()
    fun loop rest current completed acc =
      case rest of
          [] => raise Error "analyser response missing end"
        | line :: more =>
            (case HolbuildAnalysisProtocol.split line of
                 ["begin-file", id] =>
                   (case current of
                        NONE =>
                          if not (expected id) then
                            raise Error ("analyser response has unknown file id: " ^ id)
                          else if Option.isSome (Binarymap.peek(completed, id)) then
                            raise Error ("analyser response has duplicate file id: " ^ id)
                          else loop more (SOME (id, empty_deps (), [])) completed acc
                      | SOME (open_id, _, _) =>
                          raise Error ("analyser response missing end-file for " ^ source_for open_id))
               | ["end-file", id] =>
                   (case current of
                        SOME (current_id, deps, headers) =>
                          if id = current_id then
                            loop more NONE (Binarymap.insert(completed, id, ()))
                              ((id, {deps = finish_deps deps, headers = rev headers}) :: acc)
                          else raise Error ("analyser response end-file mismatch: " ^ source_for current_id)
                      | NONE => raise Error ("analyser response end-file without begin-file: " ^ id))
               | ["end"] =>
                   (case current of
                        NONE =>
                          if null more then (missing_response completed; rev acc)
                          else raise Error "analyser response has trailing records after end"
                      | SOME (id, _, _) =>
                          raise Error ("analyser response missing end-file for " ^ source_for id))
               | [field, value] =>
                   (case current of
                        SOME (id, deps, headers) =>
                          if field = "header" then loop more (SOME (id, deps, value :: headers)) completed acc
                          else loop more (SOME (id, add_response_field (fn () => source_for id) field value deps, headers)) completed acc
                      | NONE => raise Error ("analyser response field outside file: " ^ field))
               | _ => raise Error ("bad analyser response line: " ^ line))
    fun require_version line =
      case HolbuildAnalysisProtocol.split line of
          ["version", v] =>
            if v = HolbuildAnalysisProtocol.protocol_version then ()
            else raise Error ("unsupported analyser protocol version: " ^ v)
        | _ => raise Error "analyser response missing version header"
    fun require_ok line =
      case HolbuildAnalysisProtocol.split line of
          ["ok"] => ()
        | _ => raise Error "analyser response missing ok header"
  in
    case lines of
        version :: ok :: records =>
          (require_version version;
           require_ok ok;
           loop records NONE (Binarymap.mkDict String.compare) [])
      | [] => raise Error "analyser response missing version header"
      | version :: _ => (require_version version;
                         raise Error "analyser response missing ok header")
  end

val write_file = HolbuildFileUtil.write_text

(* Keep shell exit 137 distinct from an observed signal: a program can also
   exit with that code itself. Both permit bounded retry of this parser. *)
fun analyser_killed status =
  case Unix.fromStatus status of
      Unix.W_SIGNALED signal => signal = Posix.Signal.kill
    | Unix.W_EXITSTATUS code => code = 0w137
    | _ => false

fun analyser_status status =
  let
    fun signal_text signal =
      SysWord.fmt StringCvt.DEC (Posix.Signal.toWord signal) ^
      (if signal = Posix.Signal.kill then " (SIGKILL)" else "")
  in
    case Unix.fromStatus status of
        Unix.W_EXITED => "exit status 0"
      | Unix.W_EXITSTATUS code =>
          "exit status " ^ Word8.fmt StringCvt.DEC code ^
          (if code = 0w137 then " (SIGKILL-compatible shell status)" else "")
      | Unix.W_SIGNALED signal => "signal " ^ signal_text signal
      | Unix.W_STOPPED signal => "stopped by signal " ^ signal_text signal
  end

fun analyser_pressure before_events after_events =
  let
    fun group (path, values) =
      let
        val after_values = Option.getOpt (assoc path after_events, [])
        fun counter (name, before_value) =
          name ^ "=" ^ IntInf.toString before_value ^ "->" ^
          (case assoc name after_values of
               NONE => "unavailable (delta unknown)"
             | SOME after_value =>
                 IntInf.toString after_value ^ " (delta " ^
                 IntInf.toString (after_value - before_value) ^ ")")
      in
        path ^ ": " ^ String.concatWith ", " (map counter values)
      end
  in
    if null before_events then "cgroup memory.events unavailable"
    else "shared cgroup pressure (not victim attribution):\n" ^
         String.concatWith "\n" (map group before_events)
  end

fun analyser_failure {status, stderr, pressure, ...} =
  "holbuild-hol-analyser failed: " ^ analyser_status status ^
  (if analyser_killed status then "; kill cause unknown" else "") ^ "\n" ^ pressure ^
  (if stderr = "" then "" else "\n" ^ stderr)

(* Capture every attempt's stderr; CAPTURE_STDERR retains successful stderr
   for the caller instead of echoing it. *)
fun run_analyser_prepared {analyser, prepare_request, capture_stderr} =
  HolbuildProcessGroup.with_cancellation_token (fn token =>
  let
    fun command dir =
      "exec 2> " ^ HolbuildHash.quote (OS.Path.concat(dir, "stderr")) ^ "\n" ^
      String.concatWith " "
        (map HolbuildHash.quote
           (analyser :: analyser_runtime_args () @
            ["--request", OS.Path.concat(dir, "request"), "--response", OS.Path.concat(dir, "response")]))
    fun result dir before_events {status, output} =
      let
        val _ = HolbuildProcessGroup.require_uncancelled token
        val after_events = HolbuildMachineMemory.cgroup_memory_events ()
      in
        {status = status, output = output,
         stderr = Option.getOpt (HolbuildMachineMemory.read_text (OS.Path.concat(dir, "stderr")), ""),
         pressure = analyser_pressure before_events after_events,
         response = if OS.Process.isSuccess status then SOME (read_all (OS.Path.concat(dir, "response")))
                    else NONE}
      end
    fun attempt () =
      let
        val before_events = HolbuildMachineMemory.cgroup_memory_events ()
        (* tmpName swaps the process umask, racing parallel analysers. *)
        val dir = HolbuildTempPath.temporary "analyser"
        fun remove () = HolbuildRemoveTree.remove_untrusted dir handle _ => ()
        fun go () =
          (OS.FileSys.mkDir dir;
           write_file (OS.Path.concat(dir, "request")) (prepare_request dir);
           result dir before_events
             (HolbuildProcessGroup.run_shell_output_cancellable token
                (HolbuildActionSandbox.child_shell (command dir))))
      in
        (go () before remove ()) handle e => (remove (); raise e)
      end
    fun run retries output =
      let
        val _ = HolbuildProcessGroup.require_uncancelled token
        val outcome as {status, stderr, response, pressure, output = attempt_output} = attempt ()
        val output = output ^ attempt_output
      in
        if analyser_killed status andalso retries < 2 then
          (HolbuildBoundedOutput.text (TextIO.stdErr, analyser_failure outcome ^
             "\nretrying analyser (" ^ Int.toString (retries + 1) ^ "/2)\n");
           HolbuildProcessGroup.require_uncancelled token;
           OS.Process.sleep (Time.fromReal (0.1 * Real.fromInt (retries + 1)));
           run (retries + 1) output)
        else
          (if OS.Process.isSuccess status andalso not capture_stderr
           then HolbuildBoundedOutput.text (TextIO.stdErr, stderr) else ();
           {status = status, output = output, stderr = stderr, response = response, pressure = pressure})
      end
  in
    run 0 ""
  end)

fun run_analyser {analyser, request, capture_stderr} =
  run_analyser_prepared {analyser = analyser, prepare_request = fn _ => request, capture_stderr = capture_stderr}

(* The response to REQUEST, or NONE after reporting the failed attempt. *)
fun analyser_response analyser request =
  let val outcome as {output, response, ...} =
        run_analyser {analyser = analyser, request = request, capture_stderr = false}
  in
    HolbuildBoundedOutput.print output;
    if isSome response then () else HolbuildBoundedOutput.text (TextIO.stdErr, analyser_failure outcome ^ "\n");
    response
  end

datatype 'a outcome = Done of 'a | Failed of exn

fun outcome_value outcome =
  case outcome of
      Done value => value
    | Failed e => raise e

(* Runs one analyser process over files and returns its stdout with its
   parsed response, or the error the response or exit status gives. *)
fun analyse_files analyser files =
  let
    fun file_line (id, path) = HolbuildAnalysisProtocol.join ["file", id, path, "deps", "headers"]
    val request = String.concatWith "\n"
      ([HolbuildAnalysisProtocol.join ["version", HolbuildAnalysisProtocol.protocol_version],
        HolbuildAnalysisProtocol.join ["command", "analyse"]] @
       map file_line files @
       [HolbuildAnalysisProtocol.join ["end"]]) ^ "\n"
    val result as {output, response, ...} = run_analyser {analyser = analyser, request = request, capture_stderr = false}
    val outcome =
      (case response of
           SOME text => Done (parse_analyser_response text files)
         | NONE => raise Error (analyser_failure result))
      handle e => Failed e
  in
    (output, outcome)
  end

fun run_analyser_batch analyser files =
  let val (output, outcome) = analyse_files analyser files
  in HolbuildBoundedOutput.print output; outcome_value outcome end

(* Starting an analyser costs about as much as analysing two or three
   files, so each extra process gets at least this many. *)
val min_files_per_analyser = 8
val analyser_jobs = ref 1
fun set_analyser_jobs n = analyser_jobs := Int.max (1, n)

(* Analyses a frontier batch with up to !analyser_jobs processes at once,
   the files dealt round-robin. The processes' stdout is printed and their
   failures raised in process order, and the results come back in request
   order, so the outcome is the one a single process gives. *)
fun run_analyser_parallel analyser files =
  let
    val n = Int.min (!analyser_jobs, length files div min_files_per_analyser)
  in
    if n <= 1 then run_analyser_batch analyser files
    else
      let
        val chunks = Array.array (n, [])
        val _ = List.foldl (fn (file, i) =>
                  (Array.update (chunks, i mod n, file :: Array.sub (chunks, i mod n)); i + 1))
                  0 files
        val results = Array.array (n, NONE)
        val mutex = Mutex.mutex ()
        val cv = ConditionVar.conditionVar ()
        val pending = ref n
        fun worker i () =
          let
            val result = analyse_files analyser (rev (Array.sub (chunks, i)))
                         handle e => ("", Failed e)
          in
            Mutex.lock mutex;
            Array.update (results, i, SOME result);
            pending := !pending - 1;
            ConditionVar.broadcast cv;
            Mutex.unlock mutex
          end
        val _ = List.tabulate (n, fn i => Thread.fork (worker i, []))
        fun wait () =
          if !pending = 0 then () else (ConditionVar.wait (cv, mutex); wait ())
        val _ = (Mutex.lock mutex; wait (); Mutex.unlock mutex)
        val outcomes = Array.foldr (fn (result, acc) => valOf result :: acc) [] results
        val _ = List.app (HolbuildBoundedOutput.print o #1) outcomes
        val by_id =
          List.foldl (fn ((id, deps), dict) => Binarymap.insert (dict, id, deps))
            (Binarymap.mkDict String.compare)
            (List.concat (map (outcome_value o #2) outcomes))
      in
        map (fn (id, _) => (id, Binarymap.find (by_id, id))) files
      end
  end

fun extract_with_analyser analyser source_path =
  case assoc "1" (run_analyser_batch analyser [("1", source_path)]) of
      SOME deps => deps
    | NONE => raise Error ("holbuild-hol-analyser returned no result for " ^ source_path)

fun extract_uncached path =
  case current_analyser_path () of
      SOME analyser => extract_with_analyser analyser path
    | NONE => {deps = extract_textual path, headers = []}

fun read_cache cache_path source_hash =
  let
    val text = read_all cache_path
    val lines = HolbuildKVCodec.lines text
  in
    case lines of
        version :: extractor :: analyser_line :: hash_line :: rest =>
          if version = cache_version andalso
             extractor = "extractor=" ^ extractor_version andalso
             analyser_line = "analyser=" ^ analyser_identity () andalso
             hash_line = "source_sha256=" ^ source_hash then
            SOME {deps = {loads = HolbuildKVCodec.values "load" rest,
                  uses = HolbuildKVCodec.values "use" rest,
                  extra_deps = HolbuildKVCodec.values "extra_dep" rest,
                  extra_outputs = HolbuildKVCodec.values "extra_output" rest,
                  holdep_mentions = HolbuildKVCodec.values "mention" rest},
                  headers = HolbuildKVCodec.values "header" rest}
          else NONE
      | _ => NONE
  end
  handle _ => NONE

val ensure_dir = HolbuildFileUtil.ensure_dir
val ensure_parent = HolbuildFileUtil.ensure_parent

fun cache_text source_hash ({deps = {loads, uses, extra_deps, extra_outputs, holdep_mentions}, headers} : analysis) =
  HolbuildKVCodec.render
    ([cache_version,
      "extractor=" ^ extractor_version,
      "analyser=" ^ analyser_identity (),
      "source_sha256=" ^ source_hash] @
     map (fn value => "load=" ^ value) loads @
     map (fn value => "use=" ^ value) uses @
     map (fn value => "extra_dep=" ^ value) extra_deps @
     map (fn value => "extra_output=" ^ value) extra_outputs @
     map (fn value => "mention=" ^ value) holdep_mentions @
     map (fn value => "header=" ^ value) headers)

fun write_cache cache_path source_hash deps =
  (ensure_parent cache_path;
   HolbuildFileUtil.write_text_atomic cache_path (cache_text source_hash deps))

(* Besides the project's own copy, each analysis is kept in the shared cache
   under a name derived from everything it depends on, so another checkout
   of the same sources on this machine finds it instead of analysing again.
   An entry's modification time is its last use, which `holbuild gc` goes by. *)
fun shared_cache_path source_hash =
  Path.concat(Path.concat(HolbuildCacheConfig.cache_root (), "analysis"),
              HolbuildHash.string_sha256
                (String.concatWith "\n"
                   [cache_version, extractor_version, analyser_identity (), source_hash]))

(* The project's copy, else the shared one, which is then copied into the
   project. A shared entry that cannot be read is a miss. *)
fun cache_local path source_hash deps =
  Option.app (fn file => write_cache file source_hash deps handle _ => ()) path

fun read_cached cache_path source_hash =
  case Option.mapPartial (fn path => read_cache path source_hash) cache_path of
      SOME deps => SOME deps
    | NONE =>
        let val shared = shared_cache_path source_hash
        in
          case read_cache shared source_hash of
              SOME deps =>
                (OS.FileSys.setTime (shared, NONE) handle OS.SysErr _ => ();
                 cache_local cache_path source_hash deps;
                 SOME deps)
            | NONE => NONE
        end
        handle _ => NONE

fun write_cached cache_path source_hash deps =
  (cache_local cache_path source_hash deps;
   write_cache (shared_cache_path source_hash) source_hash deps handle _ => ())

fun extract_cached {cache_path, source_path, source_hash} =
  case read_cached cache_path source_hash of
      SOME deps => deps
    | NONE =>
        let val deps = extract_uncached source_path
        in write_cached cache_path source_hash deps; deps end

fun extract_cached_with_hash {cache_path, source_path, source_hash} =
  #deps (extract_cached {cache_path = SOME cache_path, source_path = source_path, source_hash = source_hash})

(* Returns, for each request, the dependency facts read from its cache or
   produced by the batch analyser run, or NONE if neither produced them. *)
fun prefetch_cached requests =
  let
    fun enumerate i xs =
      case xs of
          [] => []
        | x :: rest => (Int.toString i, x) :: enumerate (i + 1) rest
    fun cached_or_missing ((id, req as {cache_path, source_path, source_hash}), (cached, missing)) =
      case read_cached cache_path source_hash of
          SOME deps => ((id, deps) :: cached, missing)
        | NONE => (cached, (id, req) :: missing)
    val (cached, missing) = List.foldl cached_or_missing ([], []) (enumerate 1 requests)
    val analysed =
      case (current_analyser_path (), missing) of
          (_, []) => []
        | (NONE, _) => []
        | (SOME analyser, _) =>
            let
              val files = map (fn (id, {source_path, ...}) => (id, source_path)) (rev missing)
              val results = run_analyser_parallel analyser files
              val missing_by_id =
                List.foldl
                  (fn ((id, req), dict) => Binarymap.insert(dict, id, req))
                  (Binarymap.mkDict String.compare)
                  missing
              fun store (id, deps) =
                case Binarymap.peek(missing_by_id, id) of
                    SOME {cache_path, source_hash, ...} => write_cached cache_path source_hash deps
                  | NONE => ()
            in
              List.app store results;
              List.filter (fn (id, _) => Option.isSome (Binarymap.peek(missing_by_id, id))) results
            end
    val by_id =
      List.foldl (fn ((id, deps), dict) => Binarymap.insert(dict, id, deps))
        (Binarymap.mkDict String.compare) (cached @ analysed)
  in
    map (fn (id, _) => Binarymap.peek(by_id, id)) (enumerate 1 requests)
  end

fun prefetch_cached_with_hash requests =
  map (Option.map #deps)
    (prefetch_cached (map (fn {cache_path, source_hash, source_path} =>
      {cache_path = SOME cache_path, source_hash = source_hash, source_path = source_path}) requests))

fun analyse_inputs requests =
  let
    fun result (_, SOME analysis) = analysis
      | result (request, NONE) = extract_cached request
  in ListPair.mapEq result (requests, prefetch_cached requests) end

local
  structure P = HolbuildAnalysisProtocol
  val format = "holbuild-theory-analysis-v1"
  exception ProofAnalysisUnavailable

  fun identity source_hash = P.join [format, extractor_version, analyser_identity (), source_hash]
  fun entry_path key =
    Path.concat (Path.concat (HolbuildCacheConfig.cache_root (), "analysis"), HolbuildHash.string_sha256 key)

  fun diagnostics_path from_path to_path fields =
    case fields of
        [kind, text] =>
          if kind <> "parse-error" andalso kind <> "terminations-error" then fields
          else
            let
              val marker = "\nsource: " ^ from_path ^ ":"
              val (prefix, rest) = Substring.position marker (Substring.full text)
            in
              if Substring.isEmpty rest then raise Error "missing analyser diagnostic location"
              else [kind, Substring.string prefix ^ "\nsource: " ^ to_path ^ ":" ^
                          Substring.string (Substring.triml (size marker) rest)]
            end
      | _ => fields

  fun dependencies path rows =
    case parse_analyser_response (HolbuildKVCodec.render rows) [("1", path)] of
        [(_, result)] => result
      | _ => raise Error ("holbuild-hol-analyser returned no result for " ^ path)

  fun with_full key use =
    let
      val path = entry_path key
      fun read input =
        let
          fun read_deps rows =
            case TextIO.inputLine input of
                SOME "end\n" => use input (rev ("end" :: rows))
              | SOME row => read_deps (String.substring (row, 0, size row - 1) :: rows)
              | NONE => NONE
        in
          if TextIO.inputLine input = SOME (key ^ "\n") then read_deps [] else NONE
        end
      val result = HolbuildFileUtil.with_input path read
      val _ = if isSome result then (OS.FileSys.setTime (path, NONE) handle OS.SysErr _ => ()) else ()
    in result end
    handle IO.Io _ => NONE | OS.SysErr _ => NONE | Error _ => NONE

  (* Frame the decoded fields so large proof expressions can be sliced from
     the cache without unescaping them again. *)
  fun payload rows =
    let
      fun number n = Int.toString n ^ ":"
      fun field text = number (size text) ^ text
      fun row fields = number (length fields) ^ String.concat (map field fields)
    in String.concat (map row rows @ ["0:"]) end

  fun read_payload input =
    let
      fun number cursor =
        let
          val (digits, rest) = Substring.splitl Char.isDigit cursor
        in
          case (Int.fromString (Substring.string digits), Substring.getc rest) of
              (SOME n, SOME (#":", after)) => (n, after)
            | _ => raise Error "invalid analyser cache frame"
        end
      fun fields 0 cursor acc = (rev acc, cursor)
        | fields count cursor acc =
            let
              val (bytes, rest) = number cursor
              val (field, next) = Substring.splitAt (rest, bytes)
            in fields (count - 1) next (Substring.string field :: acc) end
      fun rows cursor acc =
        case number cursor of
            (0, rest) =>
              if Substring.isEmpty rest then rev acc else raise Error "trailing analyser cache data"
          | (count, rest) =>
              let val (row, next) = fields count rest []
              in rows next (row :: acc) end
      fun read chunks =
        case TextIO.inputN (input, 65536) of
            "" => String.concat (rev chunks)
          | chunk => read (chunk :: chunks)
    in rows (Substring.full (read [])) [] end
    handle Subscript => raise Error "truncated analyser cache frame"
         | Overflow => raise Error "invalid analyser cache frame"

  fun analyse_full analyser source_path source_text key =
    let
      val staged = ref ""
      fun prepare dir =
        let
          val path = Path.concat (dir, Path.file source_path)
          val _ = write_file path source_text
          val _ = staged := path
        in
          HolbuildKVCodec.render
            [P.join ["version", P.protocol_version], P.join ["command", "analyse"],
             P.join ["file", "1", path, "deps", "headers", "boundaries-recovering", "terminations-strict",
                     "proof-ir-plans", "declarations"], "end"]
        end
      val outcome as {output, stderr, response, status, ...} =
        run_analyser_prepared {analyser = analyser, prepare_request = prepare, capture_stderr = true}
      fun rebase text =
        let
          val path = !staged
          fun replace remaining acc =
            let val (prefix, rest) = Substring.position path remaining
            in
              if Substring.isEmpty rest then String.concat (rev (Substring.string prefix :: acc))
              else replace (Substring.triml (size path) rest) (source_path :: Substring.string prefix :: acc)
            end
        in replace (Substring.full text) [] end
      val _ = HolbuildBoundedOutput.print (rebase output)
      val text = case (response, Unix.fromStatus status) of
          (SOME text, _) => (HolbuildBoundedOutput.text (TextIO.stdErr, rebase stderr); text)
        | (NONE, Unix.W_EXITSTATUS 0w1) =>
            if List.exists (fn line => String.isPrefix "proof IR extraction failed for " line orelse
                                      line = "AST report span is outside source text")
                           (HolbuildKVCodec.lines stderr)
            then raise ProofAnalysisUnavailable
            else raise Error (rebase (analyser_failure outcome))
        | (NONE, _) => raise Error (rebase (analyser_failure outcome))
      fun collect (row, (deps, spans)) =
        if List.exists (fn tag => String.isPrefix tag row)
             ["boundary ", "termination ", "begin-proof-ir ", "parse-error ",
              "terminations-error ", "declaration ", "line-pragma "] then
          (deps, diagnostics_path (!staged) "" (P.split row) :: spans)
        else if String.isPrefix "proof-step " row orelse String.isPrefix "end-proof-ir " row then
          (deps, spans)
        else (row :: deps, spans)
      val (deps, spans) = List.foldl collect ([], []) (HolbuildKVCodec.lines text)
      val deps = rev deps
      val result = dependencies source_path deps
      val path = entry_path key
      val _ = (ensure_parent path;
        HolbuildFileUtil.write_text_atomic path (HolbuildKVCodec.render (key :: deps) ^ payload (rev spans)))
        handle IO.Io _ => () | OS.SysErr _ => ()
    in
      result
    end
in

fun cached_theory_analysis source_hash source_path =
  with_full (identity source_hash) (fn input => fn deps =>
    let
      val envelope = map P.split deps
      val spans = map (diagnostics_path "" source_path) (read_payload input)
      fun insert (["end-file", "1"] :: rest) = spans @ (["end-file", "1"] :: rest)
        | insert (row :: rest) = row :: insert rest
        | insert [] = raise Error "missing analyser cache envelope"
    in SOME (insert envelope) end)

fun analyse_edited_theory {source_path, source_hash, source_text} =
  let
    val key = identity source_hash
    val cached = with_full key (fn _ => SOME o dependencies source_path)
    fun regular () = hd (analyse_inputs [{cache_path = NONE, source_path = source_path, source_hash = source_hash}])
  in
    case cached of
        SOME analysis => analysis
      | NONE =>
          case current_analyser_path () of
              SOME analyser =>
                (analyse_full analyser source_path source_text key
                 handle ProofAnalysisUnavailable => regular ())
            | NONE => regular ()
  end

end

fun extract path = #deps (extract_uncached path)

end
