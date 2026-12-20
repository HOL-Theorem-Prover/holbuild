use "tests/lib/diagnostic-prerequisites.sml";
use "sml/plan/theory_diagnostics.sml";
use "sml/plan/theory_spans.sml";
use "tests/lib/analyser-fixture.sml";

structure P = HolbuildAnalysisProtocol
fun assert message condition = if condition then () else raise Fail message
val tmp = valOf (OS.Process.getEnv "ANALYSER_RESPONSE_TEST_TMP")
fun response_path name = OS.Path.concat (tmp, name)
val _ = configure_test_analyser (response_path "analyser")
fun span_response fields =
  HolbuildFileUtil.write_text (response_path "response.txt")
    (String.concatWith "\n" (map P.join
       [["version", P.protocol_version], ["ok"], ["begin-file", "1"],
        fields, ["end-file", "1"], ["end"]]) ^ "\n")
fun boundaries () = HolbuildTheorySpans.scan "AScript.sml" ""
fun terminations () = HolbuildTheorySpans.scan_terminations_strict "AScript.sml" ""
val boundary_fields =
  ["boundary", "theorem", "marker", "marker", "29", "64", "64", "64", "64",
   P.encode_proof_attrs [], "prefix"]
val _ = span_response (boundary_fields @ ["false", "", "63", "64", "false"])
val _ = assert "empty recovered tactic can be read" (#tactic_text (hd (boundaries ())) = "")
fun reject_invalid_in_local scan fields =
  (span_response fields;
   ignore (scan ()); raise Fail "invalid in_local was accepted")
  handle HolbuildTheoryCheckpoints.Error msg =>
    assert "invalid in_local error" (String.isSubstring "bad analyser in_local" msg)
val _ = reject_invalid_in_local boundaries (boundary_fields @ ["truex", "", "63", "64", "false"])
val _ = reject_invalid_in_local terminations
  ["termination", "marker", "marker", "1", "64", "64", "5", "20", "30",
   "50", "marker n = n", "truex", "simp []", "marker_ind", "", "23", "61"]

val _ = OS.FileSys.remove (response_path "response.txt")
val _ = (boundaries (); raise Fail "span failure accepted")
  handle HolbuildTheoryCheckpoints.Error text =>
    assert "span failure identifies the source and preserves analyser stderr"
      (List.all (fn part => String.isSubstring part text)
        ["AScript.sml", "exit status 2", "missing span response"])
