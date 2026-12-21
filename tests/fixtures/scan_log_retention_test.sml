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
val failures = List.tabulate (2200, row);
val _ = assert (List.foldl (fn (s, n) => n + size s) 0 failures > 64 * mib) "test summary is too small";
val summary = {reason = "end_of_file", failures = failures, omitted = 0};
val marked = Status.limit_scan_summary (Base.fleet_scan_row_limit true) summary;
val unmarked = Status.limit_scan_summary (Base.fleet_scan_row_limit false) summary;
fun check_summary limit (kept : Status.scan_summary) =
  (assert (#omitted kept > 0 andalso #reason kept = #reason summary) "missing omission count or actual stop reason";
   assert (#failures kept = List.take (failures, length failures - #omitted kept)) "changed retained failure rows";
   assert (size (Status.scan_summary_text (SOME kept)) <= limit + 128) "summary exceeded row budget");
val _ = check_summary (Base.fleet_scan_row_limit true) marked;
val _ = check_summary (Base.fleet_scan_row_limit false) unmarked;
val small = {reason = "limit", failures = [hd failures], omitted = 0};
val _ = assert (Status.limit_scan_summary (Base.fleet_scan_row_limit true) small = small) "trimmed an ordinary summary";

val scratch = valOf (OS.Process.getEnv "SCAN_LOG_TEST_DIR");
val src = OS.Path.concat (scratch, "scan-source.log");
val dst = OS.Path.concat (scratch, "scan-upload.log");
val out = TextIO.openOut src;
val noise = CharVector.tabulate (mib - 1, fn _ => #"x") ^ "\n";
fun pad 0 = () | pad n = (HolbuildBoundedOutput.text (out, noise); pad (n - 1));
val primary = "holbuild failed theorem: first\nfirst error\n";
val _ = (pad 40; TextIO.output (out, primary); TextIO.flushOut out);
val primary_end = OS.FileSys.fileSize src;
val _ = (pad 40; TextIO.flushOut out);
val trailer_start = OS.FileSys.fileSize src;
val _ = HolbuildBoundedOutput.text (out, "\n" ^ Status.scan_log_text primary_end (SOME marked));
val timing_row = "holbuild proof-execution\t1\t1\t1000000000000000000\t1000000000000000001\t0\tfinished\n";
val footer_rows = (Base.proof_log_footer_limit - 256) div size timing_row;
val footer = Base.proof_execution_block "test" (String.concat (List.tabulate (footer_rows, fn _ => timing_row))) ^ Base.probe_block [];
val _ = (HolbuildBoundedOutput.text (out, footer); TextIO.closeOut out);
val SOME receipt = Diagnostics.write_truncated_log src dst (SOME {primary_end = primary_end, trailer_start = trailer_start});
val log = Base.read_text dst;
val _ = assert (size log <= 64 * mib + 512) "log too large";
val _ = assert (String.isSuffix primary (String.substring (log, 0, Position.toInt (#primary_end receipt)))) "first diagnostic lost";
val SOME (SOME retained) = Status.scan_log_summary "AScript.sml" (String.extract (log, Position.toInt (#trailer_start receipt), NONE));
val _ = assert (retained = marked) "retained summary or receipt invalid";
val _ = assert (String.isSuffix footer log) "proof footer cut";
val _ = assert (List.exists (fn field => field = Status.json_int_field "additional_failures_omitted" (#omitted marked))
                            (Status.scan_summary_fields (SOME retained))) "JSON omission count lost";
