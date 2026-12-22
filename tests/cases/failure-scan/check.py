"""Check the failure scan through the build command and its live JSON output."""

import hashlib
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path
from time import monotonic

from machine_plan import load_plan

binary, cache = sys.argv[1:]
source = Path("src/AScript.sml")
header = "Theory A\nAncestors bool\n"
first = 'Theorem first:\n  T\nProof\n  ALL_TAC >> FAIL_TAC "first error"\nQED\n'
second = 'Triviality second:\n  T\nProof\n  MP_TAC first >> FAIL_TAC "second error"\nQED\n'
third = 'Theorem third:\n  T\nProof\n  ALL_TAC >> FAIL_TAC "third error"\nQED\n'


def scan(script, *args, limit="5", targets=("ATheory",), force=True):
    source.write_text(header + script)
    env = {**os.environ, "HOLBUILD_CHECKPOINT_EVERY_CONTEXT": "1", "HOLBUILD_CACHE_TRACE": "1"}
    command = [binary, "--json", "-j3", "build", "--scan-failures", limit]
    if force:
        command.append("--force=theory")
    command += [*args, *targets]
    events = []
    first_seen = None
    with subprocess.Popen(command, stdout=subprocess.PIPE, text=True, env=env) as process:
        assert process.stdout is not None
        for line in process.stdout:
            event = json.loads(line)
            events.append(event)
            if first_seen is None and event["event"] == "proof_failure":
                first_seen = monotonic()
            if event["event"] == "proof_failure":
                Path(f"reported-{event['theorem']}").touch()
        assert process.wait(timeout=5) != 0, events
    assert first_seen is not None, events
    assert not list(Path(".").glob("**/ATheory.dat"))
    manifests = list(Path(cache, "actions").glob("*/manifest"))
    if "--probes-may-follow" in args:
        assert all(path.read_text().startswith("holbuild-local-replay-v1\n") for path in manifests), manifests
    else:
        assert not manifests, manifests
    failures = [event for event in events if event["event"] == "proof_failure"]
    [verdict] = [event["failure"] for event in events if event["event"] == "node_failed"]
    return failures, verdict, monotonic() - first_seen, events


def wait_for_event(name):
    # The driver must deliver the failure while the check is still running.
    return f'''
val _ =
  let fun wait 0 = raise Fail "the previous failure was not streamed"
        | wait n =
            if OS.FileSys.access ("{Path.cwd()}/reported-{name}", []) then ()
            else (OS.Process.sleep (Time.fromMilliseconds 5); wait (n - 1))
  in wait 400 end;
'''


reports, verdict, _, _ = scan(first + wait_for_event("first") + second + wait_for_event("second") + third)
assert [report["theorem"] for report in reports] == ["first", "second", "third"], reports
assert [report["assumed"] for report in reports] == [[], ["first"], ["first", "second"]], reports
assert [source.read_text().splitlines()[report["source_line"] - 1].strip()
        for report in reports] == [
    'ALL_TAC >> FAIL_TAC "first error"',
    'MP_TAC first >> FAIL_TAC "second error"',
    'ALL_TAC >> FAIL_TAC "third error"',
], reports
assert reports[0]["elapsed_us"] == 0 < reports[1]["elapsed_us"] <= reports[2]["elapsed_us"]
assert "second error" in reports[1]["error"] and "second error" in reports[1]["tactic"], reports
assert "holbuild failed tactic top input goal:" in reports[1]["goal_log"], reports
assert all("exception" not in report and "declaration_line" not in report for report in reports), reports
assert verdict["additional_failures"] == [{k: v for k, v in row.items() if k != "event"} for row in reports[1:]]
assert verdict["scan_stop"] == "end_of_file", verdict
saved = [path for path in Path(".holbuild").glob("**/*.save") if ".failed" in str(path)]
assert len(saved) == 1 and "first" in str(saved[0]), saved

unsolved = "Theorem unsolved:\n  T /\\ T\nProof\n  CONJ_TAC >- ALL_TAC\nQED\n"
compiler_like = third.replace("third error", "solver: error: unsupported input")
reports, verdict, _, _ = scan(first + unsolved + compiler_like)
assert [report["theorem"] for report in reports] == ["first", "unsolved", "third"], reports
assert reports[2]["assumed"] == ["first", "unsolved"], reports
assert verdict["kind"] == "proof_failure", verdict

fake_compiler_error = r'val fake_compiler_error = "first error\nAScript.sml:2: error: unsupported input";' + "\n"
reports, verdict, _, _ = scan(fake_compiler_error + first.replace('"first error"', "fake_compiler_error") + second)
assert [report["theorem"] for report in reports] == ["first", "second"], reports
assert verdict["kind"] == "proof_failure", verdict
assert verdict["source_line"] == reports[0]["source_line"] == 7, (reports[0], verdict)

fake_stop = first.replace("first error", r"first error\nholbuild failure scan stopped: limit")
reports, verdict, _, _ = scan(fake_stop + second, limit="1e18")
assert [report["theorem"] for report in reports] == ["first", "second"], reports
assert verdict["scan_stop"] == "end_of_file", verdict
ordinary = subprocess.run([binary, "--json", "build", "--force=theory", "ATheory"],
                          text=True, capture_output=True, timeout=20)
ordinary_events = [json.loads(line) for line in ordinary.stdout.splitlines()]
[ordinary_failure] = [event["failure"] for event in ordinary_events if event["event"] == "node_failed"]
assert ordinary.returncode == 1 and "scan_stop" not in ordinary_failure, ordinary_failure

slow_goal = """
val _ = ignore (Parse.temp_add_user_printer
  ("slow_scan_goal", ``F``, fn _ => fn _ => fn _ => fn _ => fn _ => fn _ => fn _ =>
     (Thread.setAttributes [Thread.InterruptState Thread.InterruptDefer];
      OS.Process.sleep (Time.fromSeconds 8);
      raise term_pp_types.UserPP_Failed)));
Theorem slow_goal:
  F
Proof
  FAIL_TAC "slow goal"
QED
"""
reports, verdict, _, _ = scan(first + slow_goal + third, limit="1")
assert [report["theorem"] for report in reports] == ["first", "slow_goal"], (reports, verdict)
assert "goal rendering did not finish" in reports[1]["goal_log"], reports
assert verdict["additional_failures"] == [{k: v for k, v in reports[1].items() if k != "event"}], verdict
assert verdict["scan_stop"] == "limit", verdict

stops = (
    ('val _ = raise Fail "ML failure";\n', "ml_error", ()),
    ('Theorem stuck:\n  T\nProof\n  (fn g => (while true do (); ALL_TAC g))\nQED\n',
     "tactic_timeout", ("--tactic-timeout", "0.2")),
    ('val _ = raise Interrupt;\n', "interrupted", ()),
    ('val _ = OS.Process.sleep (Time.fromSeconds 8);\n', "limit", ()),
)
for blocker, reason, args in stops:
    reports, verdict, elapsed, _ = scan(first + blocker + third, *args, limit="1")
    expected = ["first", "stuck"] if reason == "tactic_timeout" else ["first"]
    assert [report["theorem"] for report in reports] == expected, reports
    assert all(report["assumed"] == ["first"] for report in reports[1:]), reports
    assert verdict["scan_stop"] == reason, verdict
    assert elapsed < 4, (reason, elapsed)

def run_theory(*flags):
    plan = load_plan(subprocess.check_output([binary, "plan", "--json", "ATheory"]))
    key = next(node["input_key"] for node in plan["nodes"] if node["id"] == "ATheory")
    result = subprocess.run(
        [binary, "run-theory", "--target", "ATheory", "--input-key", key, "--event-fd", "1",
         "--force=theory", *flags],
        text=True, capture_output=True, timeout=40,
    )
    events = [json.loads(line) for line in result.stdout.splitlines()]
    [verdict] = [event for event in events if event["type"] == "verdict"]
    assert result.returncode == 1 and not verdict["ok"], result.stderr
    reports = [event for event in events[:events.index(verdict)] if event["type"] == "proof_failure"]
    return reports, verdict


_, verdict = run_theory("--scan-failures", "1")
assert verdict["scan_stop"] == "limit", verdict

source.write_text(header + """val _ = print "placeholder message\\n";
Theorem first':
  T
Proof
  FAIL_TAC "placeholder message"
QED

Theorem second:
  T
Proof
  (fn _ => raise Feedback.mk_HOL_ERR "Fixture" "fail" "placeholder message")
QED
""")
_, verdict = run_theory()
primary = verdict["proof_failure"]
assert primary["theorem"] == "first'" and primary["declaration_line"] == 4, primary
assert primary["exception"] == {
    "origin_structure": "Tactical", "origin_function": "FAIL_TAC", "message": "placeholder message",
}, primary

reports, verdict = run_theory("--scan-failures", "5")
assert verdict["proof_failure"]["exception"] == primary["exception"], verdict
[additional] = verdict["additional_failures"]
assert additional["theorem"] == "second" and additional["declaration_line"] == 10, additional
assert additional["exception"] == {
    "origin_structure": "Fixture", "origin_function": "fail", "message": "placeholder message",
}, additional
assert reports[1]["exception"] == additional["exception"], reports[1]

names = [f"failure_{index}" for index in range(275)]
source.write_text(header + 'val scan_error = String.implode (List.tabulate (40000, fn _ => #"x"));\n'
                  + ''.join(f"Theorem {name}:\n  T\nProof\n  FAIL_TAC scan_error\nQED\n" for name in names))
reports, verdict = run_theory("--scan-failures", "20", "--skip-checkpoints")
assert verdict["scan_stop"] == "end_of_file", verdict["scan_stop"]
assert [row["theorem"] for row in reports] == names
long_exception = {"origin_structure": "Tactical", "origin_function": "FAIL_TAC", "message": "x" * 40000}
assert reports[0]["exception"] == verdict["proof_failure"]["exception"] == long_exception
retained = verdict["additional_failures"]
assert len(retained) + verdict["additional_failures_omitted"] == len(reports) - 1
assert retained == [{k: v for k, v in row.items() if k != "type"} for row in reports[1:1 + len(retained)]]

source.write_text(header + r'''val unicode_error = String.concat (List.tabulate (140000, fn _ => "\195\169"));
Theorem oversized_message:
  T
Proof
  FAIL_TAC unicode_error
QED
''')
_, verdict = run_theory()
detail = verdict["proof_failure"]["exception"]
assert detail["origin_structure"] == "Tactical" and detail["origin_function"] == "FAIL_TAC", detail.keys()
prefix, marker, rest = detail["message"].partition(" ... (truncated)")
assert marker and not rest and len(detail["message"].encode()) <= 256 * 1024
assert prefix == "é" * ((256 * 1024 - len(marker)) // 2)

source.write_text(header + first + """
val tools = valOf (OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR");
val _ = TextIO.closeOut (TextIO.openOut (OS.Path.concat (tools, "from_scan")));
""" + second)
plan = load_plan(subprocess.check_output([binary, "plan", "--json", "ATheory"]))
key = next(node["input_key"] for node in plan["nodes"] if node["id"] == "ATheory")
for command, cache_flag, directory in (
    (["build", "ATheory"], ["--tool-cache", "persistent"], Path(cache, "tool-cache", "persistent")),
    (["run-theory", "--target", "ATheory", "--input-key", key, "--event-fd", "1"],
     ["--tool-cache-dir", str(Path.cwd() / "persistent-tools")], Path("persistent-tools")),
):
    directory.mkdir(parents=True, exist_ok=True)
    result = subprocess.run([binary, *command, "--force=theory", "--scan-failures", "5", *cache_flag],
                            text=True, capture_output=True, timeout=20)
    assert not (directory / "from_scan").exists(), result
    assert result.returncode != 0 and "cannot be combined with " + cache_flag[0] in (
        result.stdout + result.stderr
    ), result

cached_tool_path = """
val cached_tools = OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR";
""" + first + """
val _ = case cached_tools of NONE => ()
  | SOME tools => TextIO.closeOut (TextIO.openOut (OS.Path.concat (tools, "from_scan")));
""" + second
source.write_text(header + cached_tool_path)
seed = subprocess.run([binary, "build", "--force=theory", "--tool-cache", "persistent", "ATheory"],
                      text=True, capture_output=True, timeout=20)
assert seed.returncode == 1 and "at Tactical.FAIL_TAC:" in seed.stderr and "first error" in seed.stderr, seed
assert any(".failed" in str(path) and ".tools-" in str(path) for path in Path(".holbuild").glob("**/*.save"))
cache_path = Path(cache, "tool-cache", "persistent", "from_scan")
reports, _, _, _ = scan(cached_tool_path)
assert [report["theorem"] for report in reports] == ["first", "second"], reports
assert not cache_path.exists(), cache_path

Path("src/cachePathLib.sml").write_text("""
structure cachePathLib =
struct
  val tools = OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR"
end
""")
store = Path(cache, "checkpoint-store")
stored_heaps = set(store.glob("*/deps_loaded.save"))
library_tool_path = "Libs cachePathLib\n\n" + cached_tool_path.replace(
    'OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR"', "cachePathLib.tools"
)
source.write_text(header + library_tool_path)
seed = subprocess.run([binary, "build", "--tool-cache", "persistent", "ATheory"],
                      text=True, capture_output=True, timeout=20)
assert seed.returncode == 1 and "at Tactical.FAIL_TAC:" in seed.stderr and "first error" in seed.stderr, seed
assert set(store.glob("*/deps_loaded.save")) - stored_heaps, seed
reports, _, _, _ = scan(library_tool_path, force=False)
assert [report["theorem"] for report in reports] == ["first", "second"], reports
assert not cache_path.exists(), cache_path

seed = subprocess.run([binary, "build", "--tool-cache", "other", "ATheory"],
                      text=True, capture_output=True, timeout=20)
assert seed.returncode == 1 and "first error" in seed.stderr, seed
checkpoint_root = Path(".holbuild/checkpoints")
tool_families = list(checkpoint_root.glob("**/AScript.sml.tools-*.theorems"))
assert len(tool_families) == 2, tool_families
subprocess.run([binary, "clean", "ATheory"], check=True, capture_output=True, timeout=20)
assert not list(checkpoint_root.glob("**/AScript.sml.tools-*"))

for tactic in ("TRY (fn _ => raise Interrupt)", "(fn _ => raise Interrupt) ORELSE ALL_TAC"):
    interrupted_step = f"Theorem interrupted_step:\n  T\nProof\n  {tactic} >> simp[]\nQED\n"
    reports, verdict, _, _ = scan(first + interrupted_step + third, "--tactic-timeout", "0")
    assert [report["theorem"] for report in reports] == ["first", "interrupted_step"], reports
    assert verdict["scan_stop"] == "interrupted", verdict

timeout = stops[1][0].replace("(fn g", "TRY (fn g", 1)
termination = """Definition test_def:
  test n = if n = 0 then 0 else test (n - 1)
Termination
  FAIL_TAC "first termination failure"
End
"""
for terminal, theorem, kind, error, args in (
    (timeout, "stuck", "tactic_timeout", "tactic timed out", stops[1][2]),
    (termination, "test_def", "termination_failure", "Tactical.FAIL_TAC: first termination failure", ()),
    (termination.replace('FAIL_TAC "first termination failure"', "(fn _ => raise Option.Option)"),
     "test_def", "termination_failure", "at Defn.tprove: Option", ()),
):
    reports, verdict, _, events = scan(terminal + third, *args)
    assert [report["theorem"] for report in reports] == [theorem], reports
    assert reports[0]["assumed"] == [] and reports[0]["elapsed_us"] == 0, reports
    assert verdict["kind"] == kind and "additional_failures" not in verdict, verdict
    [final] = [event for event in events if event["event"] == "error"]
    assert error in final["message"], final

for exception, name in (("Option.Option", "Option"), ("Match", "Match")):
    terminal = first.replace('FAIL_TAC "first error"', f"(fn _ => raise {exception})")
    reports, verdict, _, events = scan(terminal + third)
    [report] = reports
    assert report["theorem"] == "first" and name in report["error"], reports
    assert report["assumed"] == [] and report["elapsed_us"] == 0, report
    assert "additional_failures" not in verdict and "scan_stop" not in verdict, verdict
    [final] = [event for event in events if event["event"] == "error"]
    assert name in final["message"], final

compiler_like_termination = termination.replace(
    'FAIL_TAC "first termination failure"',
    r'(fn g => (print "AScript.sml:2: error: unexpected output\n"; FAIL_TAC "first termination failure" g))',
)
reports, verdict, _, events = scan(compiler_like_termination + third)
assert verdict["source_line"] == reports[0]["source_line"] == 6, (reports[0], verdict)
[final] = [event for event in events if event["event"] == "error"]
assert "Tactical.FAIL_TAC: first termination failure" in final["message"], final


def goal_printer(render, goal="F"):
    return f"""
val _ = ignore (Parse.temp_add_user_printer
  ("scan_goal", ``{goal}``, fn _ => fn _ => fn _ => fn _ => fn _ => fn _ => fn _ =>
    {render}));
Theorem printed_goal:
  {goal}
Proof
  ALL_TAC >> FAIL_TAC "goal printer"
QED
"""


reports, verdict, _, _ = scan(first + goal_printer('smpp.add_string (CharVector.tabulate (24000, fn _ => #"x"))'))
assert [report["theorem"] for report in reports] == ["first", "printed_goal"], reports
assert "x" * 24000 in reports[1]["goal_log"], reports[1]["goal_log"][-256:]
assert verdict["additional_failures"][0]["goal_log"] == reports[1]["goal_log"], verdict

invalid_bytes = third.replace(
    '"third error"', r'("caf\195\169 " ^ str (Char.chr 255))',
)
for prefix in ("", first):
    reports, verdict, _, _ = scan(prefix + invalid_bytes)
    report = reports[-1]
    assert "caf\u00e9 \ufffd" in report["error"], report
    if prefix:
        assert verdict["additional_failures"] == [{k: v for k, v in report.items() if k != "event"}], verdict

for prefix, expected in (("", ["printed_goal"]), (first, ["first", "printed_goal"])):
    reports, verdict, _, _ = scan(prefix + goal_printer("(raise Interrupt)") + third)
    assert [report["theorem"] for report in reports] == expected, reports
    assert "goal rendering was interrupted" in reports[-1]["goal_log"], reports
    assert verdict["scan_stop"] == "interrupted", verdict
    if not prefix:
        assert verdict["additional_failures"] == [], verdict
        assert any(".failed" in str(path) and "printed_goal" in str(path)
                   for path in Path(".holbuild").glob("**/*.save"))

unfinished = "Theorem unfinished:\n  F\nProof\n  ALL_TAC\nQED\n"
reports, verdict, _, _ = scan(first + unfinished + third)
assert [report["theorem"] for report in reports] == ["first", "unfinished", "third"], reports
finish = reports[1]
assert source.read_text().splitlines()[finish["source_line"] - 1] == "QED", finish
assert finish["source_column"] == 1, finish
assert verdict["additional_failures"][0]["source_line"] == finish["source_line"], verdict

reports, verdict, _, _ = scan(first + "val _ = Theory.export_theory ();\n" + second + stops[0][0] + third)
assert [report["theorem"] for report in reports] == ["first", "second"], reports
assert verdict["scan_stop"] == "ml_error", verdict

source.write_text(header + first + second)
other_source = Path("src/BScript.sml")
other_source.write_text(header.replace("Theory A", "Theory B") + first + third + stops[0][0])
result = subprocess.run(
    [binary, "--json", "-j3", "build", "--scan-failures", "5", "--force=theory", "ATheory", "BTheory"],
    capture_output=True, text=True, timeout=20,
)
events = [json.loads(line) for line in result.stdout.splitlines()]
assert result.returncode == 1, events
scans = {event["failure"]["scan_stop"]: event["failure"]["additional_failures"]
         for event in events if event["event"] == "node_failed"}
assert {reason: [row["theorem"] for row in rows] for reason, rows in scans.items()} == {
    "end_of_file": ["second"], "ml_error": ["third"],
}, events
[aggregate] = [event["failure"] for event in events if event["event"] == "error"]
assert "scan_stop" not in aggregate and "additional_failures" not in aggregate, aggregate
other_source.unlink()

pipeline = Path("../pipeline")
(pipeline / "src").mkdir(parents=True)
shutil.copyfile("holproject.toml", pipeline / "holproject.toml")
os.chdir(pipeline)
Path("src/BScript.sml").write_text("Theory B\nAncestors A\nTheorem b:\n  T\nProof\n  simp[]\nQED\n")
reports, verdict, _, events = scan(first + second + third, "--proof-scope=all", targets=("BTheory",), force=False)
assert [report["theorem"] for report in reports] == ["first", "second", "third"], events
first_report = events.index(reports[0])
assert any("attempt failed: ATheory" in event.get("message", "") for event in events[:first_report]), events
assert verdict["scan_stop"] == "end_of_file", verdict

source.write_text(header + r"""Theorem multi_goal:
  T /\ T
Proof
  CONJ_TAC >> FAIL_TAC "multi goal failure"
QED
""")
for args in ((), ("--scan-failures", "5")):
    result = subprocess.run([binary, "build", "--force=theory", *args, "ATheory"], text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=20)
    assert result.returncode == 1, result.stdout
    assert "all failed tactic input goals are in the instrumented log" in result.stdout, result.stdout

printer_started = Path.cwd() / "printer-started"
construction = f"""
val _ = ignore (Parse.temp_add_user_printer
  ("scan_probe_time", ``T``, fn _ => fn _ => fn _ => fn _ => fn _ => fn _ => fn _ =>
     (if OS.FileSys.access ("{printer_started}", []) then ()
      else let val out = TextIO.openOut "{printer_started}"
           in TextIO.output (out, LargeInt.toString (Time.toMicroseconds (Time.now ())));
              TextIO.closeOut out
           end;
      raise term_pp_types.UserPP_Failed)));
Theorem unbuilt:
  T
Proof
  (let val _ = raise Fail "construction failed" in ALL_TAC end)
QED
"""
reports, verdict, _, _ = scan(construction, "--probes-may-follow")
[report] = reports
assert report["theorem"] == "unbuilt" and verdict["scan_stop"] == "end_of_file", verdict
assert report["timestamp_us"] <= int(printer_started.read_text()), report

# Reject the first report's atomic write after the construction failure
# has already opened its solver-point saver.
source.write_text(header + """
val _ =
  let val path = "holbuild-failure-scan/0.tmp"
  in OS.FileSys.mkDir path; TextIO.closeOut (TextIO.openOut (path ^ "/block")) end;
""" + construction)
failed_report = subprocess.run(
    [binary, "--json", "build", "--force=theory", "--scan-failures", "5", "--probes-may-follow", "ATheory"],
    text=True, capture_output=True, timeout=20,
)
assert failed_report.returncode == 1, failed_report
failed_report_events = list(map(json.loads, failed_report.stdout.splitlines()))
assert not any(event["event"] in ("proof_failure", "point_ready") for event in failed_report_events), failed_report_events
[error] = [event for event in failed_report_events if event["event"] == "error"]
assert "construction failed" in error["message"], error

interrupted_construction = construction.replace("raise term_pp_types.UserPP_Failed", "raise Interrupt")
reports, verdict, _, events = scan(interrupted_construction + third, "--probes-may-follow")
[report] = reports
assert report["theorem"] == "unbuilt" and "construction failed" in report["error"], report
assert "goal rendering was interrupted" in report["goal_log"], report
assert verdict["scan_stop"] == "interrupted", verdict
assert any("state=saved" in event.get("message", "") for event in events), events

reports, verdict, _, events = scan(goal_printer("(raise Interrupt)") + third, "--probes-may-follow")
[report] = reports
assert report["theorem"] == "printed_goal", reports
assert verdict["scan_stop"] == "interrupted" and verdict["additional_failures"] == [], verdict
assert any("state=saved" in event.get("message", "") for event in events), events

for args, render, evidence in (
    ((), 'smpp.add_string "printed by scan"', "printed by scan"),
    (("--probes-may-follow",), "raise Interrupt", "goal rendering was interrupted"),
):
    mutating_printer = "val printer_calls = ref 0;\n" + goal_printer(
        f"(printer_calls := !printer_calls + 1; {render})", goal="T",
    )
    source.write_text(header + mutating_printer)
    printed = subprocess.run(
        [binary, "--json", "build", "--force=theory", "--scan-failures", "5", *args, "ATheory"],
        text=True, capture_output=True, timeout=20,
    )
    assert printed.returncode == 1, printed
    events = list(map(json.loads, printed.stdout.splitlines()))
    [report] = [event for event in events if event["event"] == "proof_failure"]
    assert evidence in report["goal_log"], report
    if args:
        assert any("state=saved" in event.get("message", "") for event in events), events
    source.write_text(header + mutating_printer.replace(
        'FAIL_TAC "goal printer"',
        '(fn g => if !printer_calls = 0 then ACCEPT_TAC TRUTH g else FAIL_TAC "printer mutated saved prefix" g)',
    ))
    resumed = subprocess.run([binary, "build", "ATheory"], text=True, capture_output=True, timeout=20)
    assert resumed.returncode == 0 and "from: failed-prefix checkpoint" in resumed.stdout + resumed.stderr, resumed

checked_source = Path("src/CheckedToolsScript.sml")
saved_source = "Theory CheckedTools\nAncestors bool\n" + cached_tool_path.replace(
    first, "Theorem saved_context:\n  T\nProof\n  simp[]\nQED\n\n" + first,
)
checked_source.write_text(saved_source)
tools = Path.cwd() / "checked-tools"
tools.mkdir()
checked_target = "CheckedToolsTheory"
checked_flags = ["--check-only", "--probes-may-follow"]


def checked_run(*args):
    plan = load_plan(subprocess.check_output([binary, "plan", "--json", *checked_flags, checked_target]))
    key = next(node["input_key"] for node in plan["nodes"] if node["id"] == checked_target)
    command = [binary, "run-theory", "--target", checked_target, "--input-key", key, "--event-fd", "1"]
    result = subprocess.run([*command, *checked_flags, *args], text=True, capture_output=True, timeout=20)
    assert result.returncode == 1, result
    return list(map(json.loads, result.stdout.splitlines()))


def checked_generation(events):
    [verdict] = [event for event in events if event["type"] == "verdict"]
    [handle] = [point for point in verdict["probe_points"] if "\tstate=saved" in point]
    [generation] = [field for field in handle.split("\t") if field.startswith("gen=")]
    return generation


cached_generation = checked_generation(checked_run("--tool-cache-dir", str(tools) + "/"))
assert not list(tools.iterdir()), tools
plain_generation = checked_generation(checked_run())
assert plain_generation != cached_generation, (plain_generation, cached_generation)
checked_source.write_text(saved_source.replace("first error", "edited first error"))
events = checked_run("--edit-base-sha", hashlib.sha256(saved_source.encode()).hexdigest(), "--scan-failures", "5")
assert [report["theorem"] for report in events if report["type"] == "proof_failure"] == ["first", "second"], events
assert not (tools / "from_scan").exists(), tools

source.write_text(header + first + termination + "Theorem unfinished:\n  T\nProof\n  simp[]\n")
incomplete = subprocess.run([binary, "--json", "build", "--force=theory", "--scan-failures", "5", "ATheory"],
                            text=True, capture_output=True, timeout=20)
events = list(map(json.loads, incomplete.stdout.splitlines()))
assert incomplete.returncode == 1 and not any(event["event"] == "proof_failure" for event in events), events
[final] = [event for event in events if event["event"] == "error"]
assert "termination instrumentation is unavailable" in final["message"] and "QED" in final["message"], final
