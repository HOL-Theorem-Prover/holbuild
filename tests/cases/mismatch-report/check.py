"""Exercise post-report hints through the text and machine interfaces."""

import hashlib
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

from machine_plan import load_plan

binary, holdir = sys.argv[1:]
source = Path("src/AScript.sml")
flag = "HOLBUILD_INTERNAL_MISMATCH_HINTS"
heading = """Theory A
Ancestors bool
val _ = temp_overload_on ("g", ``SUC``);
val _ = temp_overload_on ("g", ``PRE``);
"""
step = """
Theorem first:
  SUC 0 = PRE 0
Proof
  ALL_TAC >> FAIL_TAC "expected"
QED
"""
scan = ["--scan-failures", "20"]


def invoke(script, *args, enabled=True, driver=binary, pause=None, trace=None, raw=None):
    source.write_text(heading + script)
    env = os.environ.copy()
    env.pop(flag, None)
    if enabled:
        env[flag] = "1"
    if args and args[0] == "build":
        command = [driver, "--json", "build", "--force=theory", *args[1:], "ATheory"]
    else:
        plan = load_plan(subprocess.check_output([driver, "plan", "--json", "ATheory"], env=env))
        key = next(node["input_key"] for node in plan["nodes"] if node["id"] == "ATheory")
        command = [driver, "run-theory", "--target", "ATheory", "--input-key", key,
                   "--event-fd", "1", "--holdir", holdir, "--force=theory", *args]
    if trace:
        env["HINT_TRACE"] = str(trace)
    if pause:
        env["HOLBUILD_TEST_FAILED_PREFIX_SAVE_PAUSE"] = str(pause)
        with Path("events").open("w") as output, subprocess.Popen(
            command, env=env, stdout=output, stderr=subprocess.PIPE, text=True
        ) as child:
            try:
                deadline = time.monotonic() + 40
                while not (pause / "reached").exists() and child.poll() is None and time.monotonic() < deadline:
                    time.sleep(0.01)
                assert (pause / "reached").exists() and child.poll() is None, Path("events").read_text()
                early = [json.loads(line) for line in Path("events").read_text().splitlines()]
                [verdict] = [e for e in early if e["type"] == "verdict"]
                assert "notes" not in verdict["proof_failure"] and "goal_log" in verdict["proof_failure"]
                count = int((pause / "count").read_text())
                assert trace.read_text() == "report\n" * count, (command[-4:], trace.read_text())
            finally:
                (pause / "release").touch()
                child.communicate(timeout=30)
        assert child.returncode == 1
        assert "search\n" in trace.read_text(), (command, trace.read_text(), (pause / "plain").read_text())
        return [json.loads(line) for line in Path("events").read_text().splitlines()]
    result = subprocess.run(command, env=env, text=True, capture_output=True, timeout=90)
    assert result.returncode == 1, (command, result.stderr, result.stdout[-2000:])
    if raw is not None:
        if args and args[0] == "build":
            raw.append(build_bytes(result.stdout))
        else:
            raw.extend(diagnostics(result.stdout))
    return [json.loads(line) for line in result.stdout.splitlines()]


def run(script, *args, **kwargs):
    events = invoke(script, *args, **kwargs)
    [verdict] = [e for e in events if e["type"] == "verdict"]
    assert events[-1]["type"] == "failed", events
    return verdict, events[-1]


def check(row):
    goal = row["goal_log"].split("holbuild failed tactic top input goal:\n")[1].split(
        "holbuild end failed tactic top input goal\n")[0]
    note = row["notes"][0]
    assert note["kind"] == "lookalike" and "SUC" in note["text"] and "PRE" in note["text"], row
    assert note["slice_sha256"] == hashlib.sha256(goal.rstrip("\n").encode()).hexdigest(), note
    return note


edit = ["--session-checkpoints", "states", "--failed-prefix-only"]
fixture = json.loads((Path(__file__).resolve().parents[2] / "fixtures/mismatch-hints-v1/verdict-and-scan.json").read_text())
for flags in ([], edit, ["--probes-may-follow"]):
    first, last = run(step, *flags)
    if flags:
        assert "notes" not in first["proof_failure"], first
    else:
        check(first["proof_failure"])
    check(last["proof_failure"])
    for event in (first, last):
        shape = "early" if flags and event is first else event["type"]
        assert set(fixture[shape]["proof_failure"]) <= set(event["proof_failure"])
        if shape != "early":
            assert set(event["proof_failure"]["notes"][0]) == set(fixture[shape]["proof_failure"]["notes"][0])

two_goals = step.replace("SUC 0 = PRE 0", "(SUC 0 = PRE 0) /\\ (SUC 0 = PRE 0)").replace("ALL_TAC", "CONJ_TAC")
for mode in ([], ["--goal-differences"]):
    verdict, _ = run(two_goals, *mode)
    row = verdict["proof_failure"]
    assert [(n["sibling_index"], n["sibling_count"]) for n in row["notes"]] == [(1, 2), (2, 2)], row

ordinary = step.replace("first", "ordinary").replace("SUC 0 = PRE 0", "(First:bool) = Second")
mixed, _ = run(step + ordinary, *scan)
assert "\nFirst " in mixed["additional_failures"][0]["goal_log"], mixed
check(mixed["proof_failure"])

wide = two_goals.replace("/\\ (SUC 0 = PRE 0)", "/\\ (First 18446744073709551616 = x)")
siblings, _ = run(wide, "--goal-differences")
assert "\nFirst 18446744073709551616" in siblings["proof_failure"]["goal_log"], siblings
assert siblings["proof_failure"]["notes"][0]["sibling_count"] == 2, siblings

many = step.replace("SUC 0 = PRE 0", " /\\ ".join(["(SUC 0 = PRE 0)"] * 12)).replace("ALL_TAC", "REPEAT CONJ_TAC")
os.environ["HOLBUILD_FAILED_GOALS_LIMIT"] = str(len("holbuild goal 1 of 1"))
try:
    cut, _ = run(many)
    assert "holbuild goal 1 of 1\n" in cut["proof_failure"]["goal_log"], cut
    assert "notes" not in cut["proof_failure"]
finally:
    del os.environ["HOLBUILD_FAILED_GOALS_LIMIT"]

several = step + step.replace("first", "second") + step.replace("first", "third")
summary, last = run(several, *scan)
assert check(summary["proof_failure"]) == check(last["proof_failure"])
assert len(summary["additional_failures"]) == 2
expected_notes = fixture["scan"]["additional_failures"][0]["notes"]
assert [n["kind"] for n in expected_notes] == [
    "lookalike", "hidden_tyvar", "match_mismatch"
]
expected_digest = hashlib.sha256(b"g 0 = g 0").hexdigest()
for example in ("verdict", "failed", "scan"):
    notes = fixture[example]["proof_failure"]["notes"]
    assert notes == expected_notes
    assert all(n["slice_sha256"] == expected_digest for n in notes)
assert fixture["scan"].keys() <= summary.keys()
live = [e for e in invoke(several, *scan) if e["type"] == "proof_failure"]
assert len(live) == 3
assert all(fixture["live"].keys() <= e.keys() and "notes" not in e for e in live)
for sibling in summary["additional_failures"]:
    check(sibling)


def rows(events):
    for event in events:
        kind = event["type"] if "type" in event else event["event"]
        if kind == "proof_failure":
            yield event
        elif kind == "verdict":
            yield event["proof_failure"]
            yield from event.get("additional_failures", [])
        elif kind == "node_failed":
            yield from event["failure"].get("additional_failures", [])


def diagnostics(output):
    # Preserve original escaping and field order. Only the two clock readings
    # in each failure record vary between runs.
    decoder = json.JSONDecoder()
    for line in output.splitlines(keepends=True):
        event = json.loads(line)
        if "type" in event and event["type"] == "proof_failure":
            payload = line
        else:
            fields = []
            for match in re.finditer(r'"(?:proof_failure|additional_failures|failure)":(?=[{\[])', line):
                _, end = decoder.raw_decode(line, match.end())
                fields.append(line[match.start():end])
            payload = ",".join(fields)
        if payload:
            yield re.sub(rb'"(timestamp_us|elapsed_us)":\d+', rb'"\1":0', payload.encode())


def build_bytes(output: str) -> bytes:
    # The scan row includes the same two clocks as the JSON fields.
    data = re.sub(rb'"(timestamp_us|elapsed_us|elapsed_ms)":\d+', rb'"\1":0', output.encode())
    return re.sub(rb'(holbuild end failed tactic top input goal\\\\n\\t)\d+\\t\d+(?=\\t)',
                  rb'\g<1>0\\t0', data)


baseline = os.environ.get("HOLBUILD_COMPARE_MASTER", binary)
for script, flags in ((step, []), (step, edit), (several, scan)):
    for args in (flags, ["build", "--skip-checkpoints", *(scan if flags == scan else [])]):
        old: list[bytes] = []
        current_bytes: list[bytes] = []
        invoke(script, *args, enabled=False, driver=baseline, raw=old)
        current = invoke(script, *args, enabled=False, raw=current_bytes)
        assert current_bytes and current_bytes == old, (args, old, current_bytes)
        assert all("notes" not in r for r in rows(current))
        assert "proof_failure" not in current[-1]


def text_build(script: str, *args: str) -> str:
    source.write_text(heading + script)
    env = os.environ.copy()
    env.pop(flag, None)
    result = subprocess.run([binary, "build", "--force=theory", "--skip-checkpoints", *args, "ATheory"],
                            env=env, capture_output=True, text=True, timeout=90)
    assert result.returncode == 1, result.stderr
    return result.stderr


def text_notes(output: str) -> list[str]:
    return [line for line in output.splitlines() if line.startswith("note: ")]


human = text_build(step)
[note] = text_notes(human)
assert "PRE" in note and "SUC" in note and human.index("g 0 = g 0") < human.index(note), human
human_scan = text_build(several, *scan)
primary, *later = human_scan.split("holbuild scanned failure:")
assert text_notes(primary) == [note], human_scan
assert len(later) == 2 and all(text_notes(row) == [note] for row in later), human_scan

# HOL and the goal reporter both print the term before the scanner replays it.
printer = r"""
fun visit () =
  let
    val path = valOf (OS.Process.getEnv "HINT_TRACE")
    val visits = if OS.FileSys.access (path, []) then
      let val input = TextIO.openIn path
      in size (TextIO.inputAll input) div 7 before TextIO.closeIn input end else 0
    val out = TextIO.openAppend path
    val report = visits < 2
  in
    TextIO.output (out, if report then "report\n" else "search\n");
    TextIO.closeOut out;
    if report then () else OS.Process.sleep (Time.fromSeconds 4)
  end;
val _ = ignore (Parse.temp_add_user_printer
  ("hint_order", ``F``, fn _ => fn _ => fn _ => fn _ => fn _ => fn _ => fn _ =>
     (visit (); raise term_pp_types.UserPP_Failed)));
"""
slow = printer + step.replace("SUC 0 = PRE 0", "F")
pause = Path("save-edit").absolute()
pause.mkdir()
expected, _ = run(slow.replace("< 2", "< 100"), *edit, enabled=False, trace=pause / "plain")
visits = len((pause / "plain").read_text().splitlines())
assert visits
(pause / "count").write_text(str(visits))
verdict, last = run(slow.replace("< 2", f"< {visits}"), *edit, pause=pause, trace=pause / "trace")
assert "proof_failure" not in last
assert verdict["proof_failure"]["goal_log"] == expected["proof_failure"]["goal_log"]

near_limit = slow.replace("if report then () else", "if visits = 1 then OS.Process.sleep (Time.fromMilliseconds 4400) else")
for script, limit in ((near_limit, "20"),
                      (step + "val _ = OS.Process.sleep (Time.fromSeconds 8);\n", "1")):
    outcomes = []
    for enabled in (False, True):
        Path("print-order").unlink(missing_ok=True)
        result, _ = run(script, "--scan-failures", limit, enabled=enabled, trace=Path("print-order").absolute())
        outcomes.append((result["scan_stop"], [(r["theorem"], r["goal_log"]) for r in
                         [result["proof_failure"], *result["additional_failures"]]]))
    assert outcomes[0] == outcomes[1], outcomes
    if limit == "1":
        assert outcomes[0][0] == "limit"
