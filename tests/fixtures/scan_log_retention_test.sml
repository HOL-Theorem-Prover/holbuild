use "sml/holbuild-script.sml";
structure Status = HolbuildStatus;
structure Base = HolbuildBuildExecBase;
structure Diagnostics = HolbuildBuildExecWorkerDiagnostics;
fun assert true _ = () | assert false message = raise Fail message;
val mib = 1024 * 1024;
val goal = String.toString (CharVector.tabulate (32768, fn _ => #"g"));
fun row i = String.concatWith "\t"
  ([String.toString "AScript.sml", "10", "1", "later" ^ Int.toString i,
    "0", "0", "1", "FAIL_TAC", "error", goal, "0", "0", "first"]);
val failures : Status.proof_failure list =
  List.tabulate (2200, fn i => {row = row i, declaration_line = NONE, hol_exception = NONE, notes = []});
val _ = assert (List.foldl (fn ({row, ...}, n) => n + size row) 0 failures > 64 * mib) "test summary is too small";
val summary = {reason = "end_of_file", failures = failures, omitted = 0};
val marked = Status.limit_scan_summary (Base.fleet_scan_row_limit true 0 (Position.fromInt Base.proof_log_footer_limit)) summary;
val unmarked = Status.limit_scan_summary (Base.fleet_scan_row_limit false (Position.fromInt (30 * mib)) 0) summary;
fun check_summary limit (kept : Status.scan_summary) =
  (assert (#omitted kept > 0 andalso #reason kept = #reason summary) "missing omission count or actual stop reason";
   assert (#failures kept = List.take (failures, length failures - #omitted kept)) "changed retained failure rows";
   assert (size (Status.scan_summary_text (SOME kept)) <= limit + 128) "summary exceeded row budget");
val _ = check_summary (Base.fleet_scan_row_limit true 0 (Position.fromInt Base.proof_log_footer_limit)) marked;
val _ = check_summary (Base.fleet_scan_row_limit false (Position.fromInt (30 * mib)) 0) unmarked;
val small = {reason = "limit", failures = [hd failures], omitted = 0};
val _ = assert (Status.limit_scan_summary (Base.fleet_scan_row_limit true 0 (Position.fromInt Base.proof_log_footer_limit)) small = small) "trimmed an ordinary summary";

(* The scan budget is independent of base row retention. Charge escaped
   tabs, slashes and quotes and keep a prefix of the notes. *)
val note = {kind = "lookalike", text = String.concat (List.tabulate (75, fn _ => "\t\\\"")),
            sibling_index = 1, sibling_count = 1, slice_sha256 = CharVector.tabulate (64, fn _ => #"a")};
fun annotated i : Status.proof_failure = {row = row i, declaration_line = NONE, hol_exception = NONE, notes = [note]};
fun full make : Status.scan_summary = {reason = "limit", failures = List.tabulate (64, make), omitted = 0};
val plain = full (fn i => {row = row i, declaration_line = NONE, hol_exception = NONE, notes = []});
val rich = full annotated;
val retained = Status.limit_scan_summary (size (Status.scan_summary_text (SOME plain))) rich;
val _ = assert (retained = rich) "notes displaced original failures";
fun payload failure report = String.concatWith ","
  (Status.scan_summary_with_notes (ref (64 * mib)) (SOME failure) (SOME report));
val added = size (payload (annotated 0) rich) - size (payload (hd failures) plain);
val _ = assert (added > 31000 andalso added <= 32768) "incorrect escaped scan notes limit";

val boundary = 64 * mib - 1;
val first = annotated 0;
fun render room = String.concatWith "," (Status.scan_failure_with_notes room first);
val plain_row = render (ref 0);
val rich_row = render (ref 32768);
fun near_limit extra =
  let
    val padding = CharVector.tabulate (boundary - size rich_row + extra, fn _ => #" ")
    val line = Status.with_note_limit (fn room => padding ^ render room)
  in
    assert (size line <= boundary) "newline over the machine limit";
    assert (String.isSuffix (if extra = 0 then rich_row else plain_row) line) "changed base fields at limit"
  end;
val _ = near_limit 0;
val _ = near_limit 1;

val edit_scan = {reason = "limit", failures = [first], omitted = 0};
fun edit_body room = "{" ^ String.concatWith "," (Status.scan_summary_with_notes room NONE (SOME edit_scan)) ^ "}";
val frame = Status.with_note_limit edit_body;
val wrapped = Status.with_note_limit (fn room =>
    CharVector.tabulate (boundary - size frame, fn _ => #" ") ^ "{\"edit_check\":" ^ edit_body room ^ "}");
val _ = assert (String.isSubstring "\"notes\":" frame andalso size wrapped <= boundary andalso
                String.isSuffix (edit_body (ref 0) ^ "}") wrapped) "edit record exceeded line budget";

val scratch = valOf (OS.Process.getEnv "SCAN_LOG_TEST_DIR");
val path = OS.Path.concat (scratch, "scan-hints");
val shown = "holbuild failed tactic top input goal:\ng 0 = g 0\nholbuild end failed tactic top input goal\n";
val evidence = String.concatWith "\t" (List.tabulate (9, fn _ => "0") @ [String.toString shown]);
fun encoded sha = "0\tlookalike\t1\t1\t" ^ sha ^ "\ttext\n";
val body = encoded (HolbuildSha256.string_hex "g 0 = g 0") ^ encoded (HolbuildSha256.string_hex "another goal");
val _ = Base.write_text path (HolbuildSha256.string_hex body ^ "\n" ^ body);
val _ = assert (length (HolbuildMismatchNotes.read path 0 evidence) = 1) "kept stale goal hash";
val _ = Base.write_text path (HolbuildSha256.string_hex body ^ "\n" ^ body ^ "x");
val _ = assert (null (HolbuildMismatchNotes.read path 0 evidence)) "used damaged hints";

val src = OS.Path.concat (scratch, "scan-source.log");
val dst = OS.Path.concat (scratch, "scan-upload.log");
val noise = CharVector.tabulate (mib - 1, fn _ => #"x") ^ "\n";
val primary = "holbuild failed theorem: first\nfirst error\n";
val timing_row = "holbuild proof-execution\t1\t1\t1000000000000000000\t1000000000000000001\t0\tfinished\n";
val declaration_path = OS.Path.concat (scratch, "declarations");
val _ = Base.write_text declaration_path
  "declaration\t0\t12\t100\ttrue\t23\t24\nparents\t0\tA digest\nfinal-parents\tA digest\ncomplete\n";
val parents = ref ([] : (int option * string list) list);
val bad_sample = Base.read_declaration_timings declaration_path
  (fn start => fn names => parents := (start, names) :: !parents);
val _ = assert
  (bad_sample = SOME [{start = 0, boundary = 12, elapsed_us = 100, finished = true, cpu = NONE}] andalso
   !parents = [(NONE, ["A digest"]), (SOME 0, ["A digest"])])
  "an inconsistent CPU sample discarded wall or parent evidence";
val declarations = "declaration\t0\t12\t100\ttrue\t1000\t123\nparents\t0\nfinal-parents\ncomplete\n";
val _ = Base.write_text declaration_path declarations;
val footer_bytes =
  size (Base.declaration_timing_block "test" "holbuild declaration-timing\tval\t76\t0\t12\t100\ttrue\n" ^
        Base.proof_execution_block "test" "" ^ Base.probe_block []);
val footer_rows = (Base.proof_log_footer_limit - footer_bytes) div size timing_row;
val _ = Base.write_text (OS.Path.concat (scratch, Base.proof_executions_file))
  (String.concat (List.tabulate (footer_rows, fn _ => timing_row)));
val footer_path = OS.Path.concat (scratch, "scan-footer.log");
val log = HolbuildTheoryRunLog.create
  {build_log = footer_path, points_dir = scratch, refresh = fn () => (), marked = true, recording = true,
   time_steps = true, preparation_timing = false, observes_checked = false, needs_validation = false,
   probe_attempt = "test", source_hash = "source", deps_key = "deps", resume_before = 0,
   declarations = {spans = [(0, 12)], line_pragmas = [], names = [{start = 0, stop = 12, kind = "val", name = "v"}]},
   probes = {point_saves = fn () => 0, publish_handle = fn _ => (), publish_continuations = fn () => [],
             observe = fn _ => fn _ => fn _ => fn _ => (), report_declaration_timings = fn () => ()}};
val reserved = Position.toInt (HolbuildTheoryRunLog.reserved_bytes log ());
val _ = HolbuildTheoryRunLog.finish log {checked = true, validated = true};
val footer = Base.read_text footer_path;
val _ = assert (Base.proof_log_footer_limit - size timing_row < size footer andalso
                size footer <= reserved andalso reserved <= Base.proof_log_footer_limit) "footer reservation at the limit";
val _ = assert (String.isSubstring "holbuild declaration-timing\tval\t76\t0\t12\t100\ttrue\n" footer)
               "named declaration missing at the limit";
val _ = assert (not (String.isSubstring "holbuild declaration-cpu-v1" footer))
               "optional CPU rows displaced existing evidence";
fun check_upload (kept : Status.scan_summary) diagnostic_mib footer =
  let
    val out = TextIO.openOut src
    fun pad 0 = () | pad n = (HolbuildBoundedOutput.text (out, noise); pad (n - 1))
    val _ = (pad 40; TextIO.output (out, primary); pad diagnostic_mib; TextIO.flushOut out)
    val primary_end = OS.FileSys.fileSize src
    val _ = (pad 40; TextIO.flushOut out)
    val trailer_start = OS.FileSys.fileSize src
    val _ = HolbuildBoundedOutput.text (out, "\n" ^ Status.scan_log_text primary_end (SOME kept))
    val _ = (HolbuildBoundedOutput.text (out, footer); TextIO.closeOut out)
    val SOME receipt = Diagnostics.write_truncated_log src dst (SOME {primary_end = primary_end, trailer_start = trailer_start})
    val log = Base.read_text dst
    val _ = assert (size log <= 64 * mib + 512) "log too large"
    val _ = assert (String.isSubstring primary (String.substring (log, 0, Position.toInt (#primary_end receipt)))) "first diagnostic lost"
    val SOME (SOME retained) = Status.scan_log_summary "AScript.sml" (String.extract (log, Position.toInt (#trailer_start receipt), NONE))
    val _ = assert (retained = kept) "retained summary or receipt invalid"
    val _ = assert (String.isSuffix footer log) "proof footer cut"
  in
    assert (List.exists (fn field => field = Status.json_int_field "additional_failures_omitted" (#omitted kept))
                        (Status.scan_summary_with_notes (ref 0) NONE (SOME retained))) "JSON omission count lost"
  end;
val _ = check_upload marked 0 footer;
val _ = check_upload unmarked 30 "";
