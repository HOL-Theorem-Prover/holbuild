structure HolbuildBuildExecWorkerDiagnostics =
struct
local
  structure Base = HolbuildBuildExecBase
  structure Child = HolbuildBuildExecTheoryCache
  structure Inputs = HolbuildBuildExecWorkerInputs
  structure FS = OS.FileSys
  structure KV = HolbuildKVCodec
  structure Path = OS.Path
  structure Resident = HolbuildActionResident

  fun with_child_log path scan =
    let val input = TextIO.openIn path
    in
      (scan input before TextIO.closeIn input) handle e => (TextIO.closeIn input; raise e)
    end

  fun scan_child_log path scan =
    with_child_log path scan handle IO.Io _ => false | OS.SysErr _ => false

  fun missing_file_token message found =
    let
      val (name, rest) =
        Substring.splitl (not o Char.isSpace) (Substring.triml (size message) found)
    in
      (Substring.dropr (fn c => c = #"\"" orelse c = #"'" orelse c = #":") name, rest)
    end
in
fun fallback_phases started admission kind =
  let
    val elapsed = LargeInt.max (0, Time.toMilliseconds (Time.- (Time.now (), started)))
    val cause =
      case kind of
          "tactic_timeout" => [("fallbacktimeout", 1)]
        | "type_error" => [("fallbackstatic", 1)]
        | "child_failure" => [("fallbackchild", 1)]
        | _ => []
  in [("fallback", 1), ("fallbackms", elapsed), ("fallbackadmit", admission)] @ cause end

fun cgroup_oom_kills () =
  let
    fun own_events () =
      case List.find (String.isPrefix "0::")
                     (String.fields (fn c => c = #"\n") (Base.read_text "/proc/self/cgroup")) of
          SOME line => "/sys/fs/cgroup" ^ String.extract(line, 3, NONE) ^ "/memory.events"
        | NONE => raise Fail "no cgroup v2"
    val path =
      case OS.Process.getEnv "HOLBUILD_TEST_MEMORY_EVENTS" of
          SOME path => path
        | NONE => own_events ()
    fun count line =
      case String.tokens Char.isSpace line of
          ["oom_kill", n] => Int.fromString n
        | _ => NONE
  in
    List.mapPartial count (String.fields (fn c => c = #"\n") (Base.read_text path))
  end
  handle _ => []

fun oom_killed_since before_run =
  case (before_run, cgroup_oom_kills ()) of
      ([earlier], [later]) => if later > earlier then SOME (earlier, later) else NONE
    | _ => NONE

(* Linux's getrusage(RUSAGE_CHILDREN) ru_maxrss, in KiB: the largest
   resident set of any child this process waited for, or of their children
   they waited for, as the shell around each HOL child does.  Only
   exec-action calls it, once, from one thread: Foreign resolves the symbol
   on the first call without synchronising (HolbuildHttp has the details). *)
local
  val getrusage =
    Foreign.buildCall2 (Foreign.getSymbol (Foreign.loadExecutable ()) "getrusage",
                        (Foreign.cInt, Foreign.cPointer), Foreign.cInt)
  val rusage_children = ~1
  (* struct rusage on LP64: two struct timevals, then ru_maxrss. *)
  val rusage_bytes = 0w144
  val maxrss_index = 0w4
in
  fun children_peak_rss_mb () =
    if not (HolbuildBuildExecCheckpointStorage.file_exists "/proc/self/status") then NONE
    else
      let
        val buffer = Foreign.Memory.malloc rusage_bytes
        val kb =
          (if getrusage (rusage_children, buffer) = 0
           then SOME (SysWord.toInt (Foreign.Memory.get64 (buffer, maxrss_index)))
           else NONE)
          handle e => (Foreign.Memory.free buffer; raise e)
      in
        Foreign.Memory.free buffer;
        Option.map (fn n => n div 1024) kb
      end
      handle _ => NONE
end

fun peak_rss_mb stage =
  (case String.tokens Char.isSpace (Base.read_text (Path.concat(stage, Base.peak_rss_report_name))) of
      ["VmHWM:", kb, "kB"] => Option.map (fn n => n div 1024) (Int.fromString kb)
    | _ => NONE)
  handle _ => NONE

val failure_log_chunk_size = 65536

(* A diagnostic can straddle two chunks. MATCH gets the next chunk with
   the previous chunk's tail, and whether this is the end of the log. *)
fun log_contains_with_tail keep matches path =
  scan_child_log path (fn input =>
    let
      fun scan tail =
        case TextIO.inputN (input, failure_log_chunk_size) of
            "" => matches true tail
          | chunk =>
              let val text = tail ^ chunk
              in
                matches false text orelse
                scan (String.extract (text, Int.max (0, size text - keep), NONE))
              end
    in scan "" end)

(* A checkpoint write that failed only warned, and the run went on.
   Keep the first segment's warning status and a short tail if a line
   continues into the next chunk. *)
fun child_reports_no_space path =
  scan_child_log path (fn input =>
    let
      val warning = "holbuild: warning: dropping checkpoint"
      val keep = Int.max (size warning, size Inputs.no_space)
      fun should_skip (at_start, skip) line = skip orelse
        (at_start andalso Substring.isPrefix warning line)
      fun has_error state line =
        not (should_skip state line) andalso Substring.isSubstring Inputs.no_space line
      fun scan (tail, state) =
        case TextIO.inputN (input, failure_log_chunk_size) of
            "" => has_error state (Substring.full tail)
          | chunk => lines state (Substring.fields (fn c => c = #"\n") (Substring.full (tail ^ chunk)))
      and lines _ [] = false
        | lines (state as (at_start, _)) [last] =
            let val drop = Int.max (0, Substring.size last - keep)
            in
              has_error state last orelse
              scan (Substring.string (Substring.triml drop last), (at_start andalso drop = 0, should_skip state last))
            end
        | lines state (line :: rest) = has_error state line orelse lines (true, false) rest
    in scan ("", (true, false)) end)

fun out_of_store logs text =
  let val message = "Run out of store"
  in
    String.isSubstring message text orelse
    List.exists (log_contains_with_tail (size message) (fn _ => String.isSubstring message)) logs
  end

(* What the latest classify_run_failure found behind a memory failure:
   "kernel-oom" (the cgroup's OOM kill count rose), "poly-out-of-store"
   (Poly/ML ran out of store) or "both"; NONE for another failure.  A
   result record says it, so retries can be told apart. *)
val memory_cause : string option ref = ref NONE

(* The failure kind of a run that raised `msg`, and `msg` with what the
   kernel did to the child: a failed child with the cgroup's OOM kill count
   raised lost a process to the OOM killer, which the child can't report
   itself.  The peak is that of the largest child this process waited for so
   far, which a killed child, unlike the exporter's report, still has. *)
fun classify_run_failure_with_logs (child_failed, signal) stage logs oom_before msg =
  let
    (* The victim need not be the child itself: a process it started (a
       nested HOL, a prover) can be killed while the child catches the error
       and exits 1.  A worker runs one action at a time in its container, so
       a rise in the container's count during a failed run is this action's. *)
    val oom_kills = if child_failed then oom_killed_since oom_before else NONE
    val kill_notes =
      (case oom_kills of
           SOME (earlier, later) =>
             ["the kernel's OOM killer killed a process of the action (cgroup oom_kill count " ^
              Int.toString earlier ^ " -> " ^ Int.toString later ^ ")"]
         | NONE => []) @
      (if Option.isSome signal orelse Option.isSome oom_kills then
         case children_peak_rss_mb () of
             SOME mb => ["largest child resident set so far: " ^ Int.toString mb ^ " MB"]
           | NONE => []
       else [])
    val diagnostic = HolbuildStatus.without_source_excerpts msg
    val out_of_store = out_of_store logs diagnostic
    val _ =
      memory_cause :=
        (case (Option.isSome oom_kills, out_of_store) of
             (true, true) => SOME "both"
           | (true, false) => SOME "kernel-oom"
           | (false, true) => SOME "poly-out-of-store"
           | (false, false) => NONE)
    val tactic_timed_out = child_failed andalso String.isPrefix "tactic timed out" diagnostic
    val failure =
      if Option.isSome oom_kills orelse out_of_store then
        (if tactic_timed_out then Inputs.TacticTimeoutFailure else Inputs.MemoryFailure)
      else if (if child_failed then List.exists child_reports_no_space logs orelse Inputs.disk_full stage
               else String.isSubstring Inputs.no_space diagnostic) then Inputs.DiskFailure
      else if tactic_timed_out then Inputs.TacticTimeoutFailure
      else if not child_failed orelse Option.isSome signal then Inputs.InternalFailure
      else Inputs.ProofFailure
  in
    (failure, String.concatWith "\n" (msg :: kill_notes))
  end

fun classify_run_failure_with_status status stage log_path oom_before msg =
  classify_run_failure_with_logs status stage [log_path] oom_before msg

fun classify_run_failure child_status stage log_path oom_before msg =
  let
    val status =
      case child_status of
          SOME status => (not (OS.Process.isSuccess status), Child.death_signal status)
        | NONE => (false, NONE)
  in
    classify_run_failure_with_status status stage log_path oom_before msg
  end

(* Whether TEXT has a line HOL starts with one of those, naming a file
   WANTED holds of: it writes the message on a line of its own before
   raising it.  TEXT starts a line if STARTS_LINE. *)
fun names_missing_file_in starts_line wanted text =
  let
    fun named message =
      let
        fun from s =
          let val (_, found) = Substring.position message s
          in
            if Substring.isEmpty found then false
            else
              let
                val (whole, at, _) = Substring.base found
                val (name, rest) = missing_file_token message found
              in
                ((if at = 0 then starts_line else String.sub (whole, at - 1) = #"\n") andalso wanted (Substring.string name))
                orelse from rest
              end
          end
      in
        from (Substring.full text)
      end
  in
    List.exists named Base.missing_file_messages
  end

fun names_missing_file wanted text = names_missing_file_in true wanted text

fun dependency_file (spec : Inputs.action_spec) name =
  let val base = OS.Path.base (OS.Path.file name)
  in List.exists (fn {stem, ...} => OS.Path.file stem = base) (#deps spec) end

(* Whether the log at PATH names a missing file WANTED holds of, read a
   chunk at a time: a passing child's log may be large.  A missing log
   names none. *)
fun log_names_missing_file wanted path =
  if not (HolbuildBuildExecCheckpointStorage.file_exists path) then false
  else with_child_log path (fn input =>
    let
      (* Retain the tail and whether it starts at a line boundary. *)
      val keep = 4096
      fun scan (tail, starts_line) =
        case TextIO.inputN (input, 1048576) of
            "" => false
          | chunk =>
              let
                val text = tail ^ chunk
                val cut = Int.max (0, size text - keep)
              in
                names_missing_file_in starts_line wanted text orelse
                scan (String.extract (text, cut, NONE),
                      if cut = 0 then starts_line else String.sub (text, cut - 1) = #"\n")
              end
    in
      scan ("", true)
    end)

(* Whether HOL's output says it couldn't find a file under the action root
   ROOT that the records RESIDENT say the hydrate put there: a dependency's
   file, a library manifest or a fetched file. *)
fun lost_restored_file resident root text log_path =
  let
    fun restored path =
      case Resident.find resident path of
          SOME (Resident.Manifest _) => true
        | SOME (Resident.File _) => true
        | _ =>
            List.exists (fn ext => Path.ext path = SOME ext) ["sig", "sml", "dat", "ui", "uo"] andalso
            Option.isSome (Resident.theory resident (Path.base path))
    (* HOL names the path it was asked for, or the .hol/objs copy it reads
       a .ui or .uo at; the records name the path beside the source. *)
    fun unmapped path =
      if Path.file (Path.dir path) = "objs" andalso Path.file (Path.dir (Path.dir path)) = ".hol" then
        SOME (Path.concat(Path.dir (Path.dir (Path.dir path)), Path.file path))
      else NONE
    fun lost path =
      restored path orelse restored (Base.hfs_remapped_path path) orelse
      (case unmapped path of SOME path => restored path | NONE => false)
    fun text_lost finished text =
      let
        fun paths what =
          let
            val prefix = what ^ root ^ "/"
            fun from remaining =
              let val (_, found) = Substring.position prefix remaining
              in
                if Substring.isEmpty found then false
                else
                  let
                    val (path, rest) = missing_file_token what found
                  in
                    ((finished orelse not (Substring.isEmpty rest)) andalso lost (Substring.string path))
                    orelse from rest
                  end
              end
          in from (Substring.full text) end
      in List.exists paths Base.missing_file_messages end
  in
    text_lost true text orelse log_contains_with_tail (4096 + size root) text_lost log_path
  end

fun phases_text sep unit phases =
  String.concatWith sep (map (fn (name, ms) => name ^ unit ^ LargeInt.toString ms) phases)

(* One entry per phase name, where it first ran: a phase run again (the
   hydrate of a load ahead that builds plain after all) adds its time, and
   a span keeps its earliest start and latest end.  The coordinator folds
   repeated names the same way, as releases before 0.14.72 send them. *)
fun merge_phases phases =
  let
    fun combine name (a, b) =
      if String.isSuffix "start" name then LargeInt.min (a, b)
      else if String.isSuffix "end" name then LargeInt.max (a, b)
      else a + b
    fun add ((name, ms), merged) =
      if List.exists (fn (n, _) => n = name) merged then
        map (fn (n, e) => if n = name then (n, combine name (e, ms)) else (n, e)) merged
      else merged @ [(name, ms)]
  in
    List.foldl add [] phases
  end

val hol_log_phase_names =
  ["holloadend", "holscriptstart", "holscriptend", "holexportstart", "holexportend", "holpartend", "holexitmark",
   "holsalvage", "holleaves", "holrewind", "holtactics", "holprint", "holsave",
   "holgap", "holplan", "holreplay", "holresume",
   "holcompiledn", "holreplayedn", "holrewoundn", "holmodhitn", "holmodmissn", "holmodwriten",
   "srclib", "srclibn", "srcrt", "srcrtn", "srcthy", "srcthyn"]

(* The child log can be large. Keep bounded lines and stop at the worker's
   report, which can quote the child's output. Runtimes print at exit, so
   use the first install timestamp for holload and exclude preload saves. *)
fun hol_log_phases early log_file child_start child_end =
  let
    val prefix = "holbuild hol-phases "
    val max_line = 4096
    fun phase item =
      case KV.pair item of
          SOME (name, value) =>
            if List.exists (fn known => known = name) hol_log_phase_names andalso
               value <> "" andalso CharVector.all Char.isDigit value
            then Option.map (fn n => (name, n)) (LargeInt.fromString value)
            else NONE
        | NONE => NONE
    fun parse line =
      if String.isPrefix prefix line andalso
         (early orelse not (String.isSuffix " failure-ready=1" line)) then
        SOME (List.mapPartial phase (String.tokens Char.isSpace (String.extract (line, size prefix, NONE))))
      else if String.isPrefix "theory modules: " line andalso
              String.isSuffix ": module refused, loading from .dat" line
      then SOME [("holmodrefusedn", 1)]
      else NONE
    (* A line read so far: its first MAX_LINE characters, and whether it is
       longer. *)
    fun extend (text, long) piece =
      if size text + size piece <= max_line then (text ^ piece, long)
      else (text ^ String.substring (piece, 0, max_line - size text), true)
    fun add (text, long) found =
      case (if long then NONE else parse text) of SOME p => p :: found | NONE => found
    fun read ins pending found =
      let val chunk = TextIO.inputN (ins, 65536)
      in
        if chunk = "" then rev (add pending found)
        else
          let
            val pieces = String.fields (fn c => c = #"\n") chunk
            fun lines [last] pending found = (SOME (extend pending last), found)
              | lines (piece :: rest) pending found =
                  let val line = extend pending piece
                  in
                    if HolbuildTheoryDiagnostics.worker_report (#1 line) then (NONE, found)
                    else lines rest ("", false) (add line found)
                  end
              | lines [] pending found = (SOME pending, found)
          in
            case lines pieces pending found of
                (SOME pending, found) => read ins pending found
              | (NONE, found) => rev found
          end
      end
    val lines =
      with_child_log log_file (fn ins => read ins ("", false) []) handle IO.Io _ => []
    fun value name line = Option.map #2 (List.find (fn (n, _) => n = name) line)
    fun sum name lines = List.foldl (fn (line, total) => total + getOpt (value name line, 0)) 0 lines
    val loads = List.mapPartial (value "holloadend") lines
    val preload = List.filter (fn line => not (isSome (value "holloadend" line))) lines
    fun mark name = List.find (fn _ => true) (List.mapPartial (value name) lines)
    val script_start = mark "holscriptstart"
    val script_end = mark "holscriptend"
    val export_mark = mark "holexportstart"
    val export_start = case export_mark of NONE => script_end | start => start
    val export_end =
      case mark "holexportend" of NONE => if isSome export_mark then child_end else NONE | stop => stop
    fun span name (SOME from, SOME to) = if to >= from then [(name, to - from)] else []
      | span _ _ = []
    fun load_since start stop =
      let val ms = stop - start - sum "holsave" preload
      in if ms >= 0 then [("holload", ms)] else [] end
    val load =
      case (loads, script_start, child_start) of
          (first :: rest, _, SOME start) => load_since start (List.foldl LargeInt.min first rest)
        | ([], SOME stop, SOME start) => load_since start stop
        | _ => []
    fun insert (r, []) = [r]
      | insert (r, x :: xs) = if #1 r <= #1 x then r :: x :: xs else x :: insert (r, xs)
    val runtimes =
      List.foldl insert []
        (List.mapPartial
           (fn line =>
               case (value "holloadend" line, value "holpartend" line, value "holexitmark" line) of
                   (SOME install, SOME part_end, SOME exit) => SOME (install, part_end, exit)
                 | _ => NONE)
           lines)
    fun gaps ((_, part_end, _) :: (rest as (install, _, _) :: _)) =
          LargeInt.max (0, install - part_end) + gaps rest
      | gaps _ = 0
    val exit = List.foldl (fn ((_, _, e), m) => LargeInt.max (e, m)) 0 runtimes
    val tail =
      case List.rev runtimes of
          (_, part_end, _) :: _ =>
            [("holgap", gaps runtimes), ("holtail", LargeInt.max (0, exit - part_end))] @
            (case child_end of SOME ended => [("holexit", LargeInt.max (0, ended - exit))] | NONE => [])
        | [] => []
    val marks = ["holloadend", "holscriptstart", "holscriptend", "holexportstart", "holexportend", "holpartend", "holexitmark"]
  in
    load @ span "holscript" (script_start, script_end) @ span "holexport" (export_start, export_end) @
    List.filter (fn (name, _) => not (List.exists (fn mark => mark = name) marks)) (List.concat lines) @ tail
  end

(* A failure message as one line of a result record: printable ASCII, every
   other character a space, at most 500 characters. *)
fun result_detail msg =
  String.map (fn c => if #" " <= c andalso c <= #"~" then c else #" ")
    (if size msg > 500 then String.substring (msg, 0, 500) else msg)

datatype pending_publication = PendingPrefix | PendingDeps

(* For failures without a log, detail= is the client's only diagnostic. *)
fun result_text (spec_sha256, input_key) {status, failure, memory_cause, wall_ms, phases, peak, log, log_inline, log_error,
                                          fallback, pending, proof, proof_attempt, toolchain_exact, heap_key, deps_heap, outputs, scan_log} =
  KV.render
    ([HolbuildBuildExecRemoteClient.action_result_header,
      "spec=" ^ spec_sha256,
      "input-key=" ^ input_key,
      "status=" ^ status] @
     (case pending of
          NONE => []
        | SOME PendingPrefix => ["publication=pending"]
        | SOME PendingDeps => ["publication=pending", "publication-scope=deps"]) @
     (case failure of
          NONE =>
            let
              val upload = case (log, log_error) of (NONE, SOME msg) => [msg] | _ => []
              (* A long reason leaves the upload error room. *)
              fun reason msg =
                if null upload orelse size msg <= 300 then msg else String.substring (msg, 0, 300)
            in
              case (case fallback of
                        SOME msg => ["pipelined attempt failed, built plain: " ^ reason msg]
                      | NONE => []) @ upload of
                  [] => []
                | details => ["detail=" ^ result_detail (String.concatWith "; " details)]
            end
        | SOME (kind, msg) =>
            ("failure=" ^ Inputs.failure_name kind) ::
            (* Keep missing= for older coordinators. *)
            (case kind of
                 Inputs.InputMissing (missing :: more) =>
                   ("missing=" ^ missing) :: (if null more then [] else ["missing-more=" ^ String.concatWith "," more])
               | _ => []) @
            (case (kind, memory_cause) of
                 (Inputs.MemoryFailure, SOME cause) => ["memory-cause=" ^ cause]
               | _ => []) @
            (case log of NONE => ["detail=" ^ result_detail msg] | SOME _ => [])) @
     (case peak of SOME mb => ["peak-rss-mb=" ^ Int.toString mb] | NONE => []) @
     ["wall-ms=" ^ LargeInt.toString wall_ms] @
     (if null phases then [] else ["phase-ms=" ^ phases_text "," ":" phases]) @
     (case log of SOME (sha, bytes) => ["log=" ^ sha ^ " " ^ bytes] | NONE => []) @
     (case scan_log of
          SOME {primary_end, trailer_start} =>
            ["scan-log=" ^ Position.toString primary_end ^ " " ^ Position.toString trailer_start]
        | NONE => []) @
     (case proof of
          SOME (source, deps) => ["proof-attempt=" ^ proof_attempt, "proof-source=" ^ source ^ " " ^ deps]
        | NONE => []) @
     (case toolchain_exact of SOME key => ["toolchain-exact=" ^ key] | NONE => []) @
     (case heap_key of SOME key => ["heap-key=" ^ key] | NONE => []) @
     (case deps_heap of SOME source => ["deps-heap=" ^ source] | NONE => []) @
     (case log_inline of SOME hex => ["log-inline=" ^ hex] | NONE => []) @
     (case outputs of SOME json => ["outputs=" ^ json] | NONE => []))

(* A fleet action's build.log goes to the cache whole up to this size. A
   longer one keeps its head and tail, with truncation markers between
   retained ranges. Scans also reserve space for the primary diagnostic
   and the scan summary and proof footer. *)
val log_upload_limit = 64 * 1024 * 1024
val log_head_bytes = 16 * 1024 * 1024
val log_tail_bytes = log_upload_limit - log_head_bytes

(* Each character names a theory row in the bundle. Stop once all distinct
   keys are accounted for, and give the number omitted if the log budget ends first. *)
fun cone_hint_line bundle (deps : {key : string, stem : string, target : string} list)
                   (hints : Inputs.manifest_hints) =
  let
    val total = Binarymap.numItems hints
    val count = Int.toString total
    val prefix = "holbuild: cone hints\t" ^ bundle ^ "\t" ^ count ^ "\t"
    val header_bytes = size prefix + size count + 1
    fun code Inputs.LocalMiss = #"m"
      | code Inputs.LocalRetired = #"t"
      | code Inputs.LocalRejected = #"r"
    fun encode 0 _ remaining chars = (remaining, chars)
      | encode _ [] remaining chars = (remaining, chars)
      | encode n ({key, ...} :: more) remaining chars =
          if Binarymap.numItems remaining = 0 then (remaining, chars)
          else
            case (SOME (Binarymap.remove (remaining, key)) handle Binarymap.NotFound => NONE) of
                NONE => encode (n - 1) more remaining (#"." :: chars)
              | SOME (rest, {reason, ...}) => encode (n - 1) more rest (code reason :: chars)
    val (remaining, chars) = encode (16 * 1024 - header_bytes) deps hints []
    val omitted = Binarymap.numItems remaining
    val evidence = String.implode (rev chars)
    fun line omitted text = (omitted, SOME (prefix ^ Int.toString omitted ^ "\t" ^ text))
  in
    fn budget =>
      let val room = budget - header_bytes
      in
        if room < 0 then (total, NONE)
        else if room >= size evidence then line omitted evidence
        else
          let val text = String.substring (evidence, 0, room)
              val shown = CharVector.foldl (fn (c, n) => if c = #"." then n else n + 1) 0 text
          in line (total - shown) text end
      end
  end

fun write_truncated_log src dst scan_bounds =
  let
    val total = FS.fileSize src
    val limit = Position.fromInt log_upload_limit
    val head = Position.fromInt log_head_bytes
    val tail = total - Position.fromInt log_tail_bytes
    val ranges =
      case scan_bounds of
          SOME {primary_end, trailer_start} =>
            let
              (* Reserve the complete trailer if it fits, then retain as much
                 of the primary log as possible. Any spare room extends the tail. *)
              val trailer = Position.max (total - limit, trailer_start)
              val room = limit - (total - trailer)
              val stop = Position.min (primary_end, trailer)
              val start = Position.max (0, stop - room)
              val tail_start = trailer - (room - (stop - start))
            in
              List.filter (fn (first, last) => first < last)
                [(start, stop), (tail_start, total)]
            end
        | NONE => [(0, head), (tail, total)]
    fun marker previous start =
      if start > previous then
        "\n... [holbuild: truncated " ^ Position.toString (start - previous) ^
        " bytes of " ^ Position.toString total ^ "-byte build log] ...\n"
      else ""
    fun retained original =
      let
        fun locate _ _ [] = NONE
          | locate previous written ((start, stop) :: rest) =
              let val at = written + Position.fromInt (size (marker previous start))
              in
                if original < start then NONE
                else if original <= stop then SOME (at + original - start)
                else locate stop (at + stop - start) rest
              end
      in locate 0 0 ranges end
    val scan_log =
      Option.mapPartial (fn {primary_end, trailer_start} =>
        Option.map (fn trailer => {primary_end = Option.getOpt (retained primary_end, 0), trailer_start = trailer})
          (retained trailer_start)) scan_bounds
    val fd = Posix.FileSys.openf (src, Posix.FileSys.O_RDONLY, Posix.FileSys.O.flags [])
    val out = BinIO.openOut dst
      handle e => (Posix.IO.close fd; raise e)
    fun copy 0 = ()
      | copy n =
          let val chunk = Posix.IO.readVec (fd, Int.min (n, 65536))
          in
            if Word8Vector.length chunk = 0 then ()
            else (BinIO.output (out, chunk); copy (n - Word8Vector.length chunk))
          end
    fun write_ranges _ [] = ()
      | write_ranges previous ((start, stop) :: rest) =
          (BinIO.output (out, Byte.stringToBytes (marker previous start));
           ignore (Posix.IO.lseek (fd, start, Posix.IO.SEEK_SET));
           copy (Position.toInt (stop - start));
           write_ranges stop rest)
  in
    (write_ranges 0 ranges;
     BinIO.closeOut out;
     Posix.IO.close fd;
     scan_log)
    handle e => (BinIO.closeOut out handle _ => (); Posix.IO.close fd handle _ => (); raise e)
  end

fun exception_failure e =
  let val msg = General.exnMessage e
  in
    if String.isSubstring "No space left on device" msg then (Inputs.DiskFailure, msg)
    else (Inputs.InternalFailure, msg)
  end
end
end
