"""Run with local-fleet --workers 2 --shared-worker-store and a seeded HOL toolchain."""

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path
from uuid import uuid4


tree = Path(__file__).resolve().parents[3]
fleet = os.environ["LOCAL_FLEET_URL"]
cache_url = os.environ["HOLBUILD_REMOTE_CACHE_URL"]
assert fleet.startswith("http://127.0.0.1:") and cache_url.startswith("http://127.0.0.1:")
root = Path(sys.argv[1]).resolve()
root.mkdir()
project = root / "project"
project.mkdir()
(project / "src").mkdir()
rev = (tree / "vendor/hol/REV").read_text().strip()
(project / "holproject.toml").write_text(f"""
[holbuild]
schema = 2
minimum_version = "0.10.0"

[dependencies.hol]
git = "https://github.com/HOL-Theorem-Prover/HOL.git"
rev = "{rev}"

[project]
name = "scan"

[build]
members = ["src"]
""")
source = project / "src/AScript.sml"
source.write_text("""
Theory A
Ancestors bool

Theorem first:
  T
Proof
  ALL_TAC >> FAIL_TAC "first error"
QED

Triviality second:
  T
Proof
  MP_TAC first >> FAIL_TAC "second error"
QED

val _ = OS.Process.sleep (Time.fromSeconds 12);

Theorem third:
  T
Proof
  ALL_TAC >> FAIL_TAC "third error"
QED
""")


def holbuild(*args: str, **kwargs):
    return subprocess.run(["holbuild", *args], cwd=project, text=True, timeout=120, **kwargs)


plan = holbuild("plan", "--json", "ATheory", check=True, capture_output=True)
exact = json.loads(plan.stdout)["toolchain"]["exact_key"]
compile_script = root / "compile.sml"
runtime = root / "call_runtime.sml"
shutil.copyfile(tree / "sml/call_runtime.sml", runtime)
compile_script.write_text("""
use "call_runtime.sml";
structure ScanTest =
struct
  fun inspect ({emit, ...} : HolbuildCall.input) =
    let
      val {assumed, skipped} = valOf (HolbuildCall.scan_provenance ())
    in
      emit {checked = false, text = String.concatWith "," assumed ^ "|" ^ String.concatWith "," skipped}
    end
end;
val (base_id, _) = hd (PolyML.SaveState.showHierarchyWithIds ());
PolyML.SaveState.saveDependentModule
  (OS.Path.concat (valOf (OS.Process.getEnv "HOLBUILD_RUN_OUTPUT_DIR"), "ScanTest.pmo"),
   {sigs = [], structs = ["ScanTest"], functors = [], onStartup = NONE}, [(base_id, "")]);
""")
module_dir = root / "compiled"
holbuild(
    "run-action",
    "--remote-exec",
    fleet,
    "--remote-only",
    "--toolchain-exact",
    exact,
    "--script",
    str(compile_script),
    "--support",
    str(runtime),
    "--output",
    "ScanTest.pmo",
    "--outputs-dir",
    str(module_dir),
    "hol:bool",
    check=True,
)


def upload(path: Path) -> str:
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    subprocess.run(
        [
            "curl",
            "-q",
            "--fail",
            "--silent",
            "--show-error",
            "--config",
            os.environ["HOLBUILD_REMOTE_CACHE_CURL_CONFIG"],
            "--upload-file",
            str(path),
            f"{cache_url}/cas/{digest}",
        ],
        check=True,
        timeout=15,
    )
    return digest


module = upload(module_dir / "HOL/boolTheory/ScanTest.pmo")
arguments = root / "arguments"
arguments.write_text("fixture")
argument = upload(arguments)


def read_frames(path: Path):
    with path.open("rb") as stream:
        while header := stream.readline():
            kind, size = header.split()
            yield kind, stream.read(int(size))


def call(point: dict) -> None:
    handle = point["handle"]
    fields = dict(field.split("=", 1) for field in handle.split("\t")[1:])
    checkout = hashlib.sha256(f"host={os.uname().nodename}\nroot={project}\n".encode()).hexdigest()
    request = root / "call.request"
    results = root / "call.results"
    request.write_text(
        f"holbuild-call-request-v1\nhandle={handle}\nfile={fields['file']}\ndeps={fields['deps']}\n"
        f"checkout={checkout}\nentry=ScanTest.inspect\narguments={argument}\n"
        f"module={module} ScanTest.pmo\ninvocation={uuid4()}\n"
    )
    run = holbuild(
        "call", "--remote-exec", fleet, "--request", str(request), "--results", str(results), capture_output=True
    )
    frames = list(read_frames(results))
    assert run.returncode == 0, (run.stdout, run.stderr, frames)
    candidates = [body for kind, body in frames if kind == b"candidate"]
    assert [json.loads(body) for body in candidates] == [
        {"text": "first|", "provenance": {"scan": True, "assumed": ["first"], "skipped": []}}
    ], frames
    assert frames[-1][0] == b"status" and frames[-1][1].startswith(b"completed"), frames


def scan(remote: bool) -> list[dict]:
    env = dict(os.environ)
    options = ["--probes-may-follow", "--scan-failures", "40"]
    if remote:
        options += ["--remote-exec", fleet, "--remote-only"]
    else:
        for name in list(env):
            if name.startswith(("HOLBUILD_REMOTE_CACHE_", "HOLBUILD_REMOTE_EXEC_")):
                del env[name]
        env["HOLBUILD_CACHE"] = str(root / "local-cache")
        (root / "local-cache").mkdir()
        (root / "local-cache/hol-toolchains").symlink_to(Path(os.environ["HOLBUILD_CACHE"]) / "hol-toolchains")
    events = []
    call_finished = None
    with subprocess.Popen(
        ["holbuild", "--json", "build", *options, "ATheory"],
        cwd=project,
        env=env,
        stdout=subprocess.PIPE,
        text=True,
    ) as process:
        try:
            assert process.stdout is not None
            for line in process.stdout:
                event = json.loads(line)
                events.append(event)
                if remote and event["event"] == "point_ready" and event["failure_index"] == 1:
                    call(event)
                    call_finished = time.time_ns() // 1000
                    assert process.poll() is None, events
                    status = subprocess.check_output(
                        [
                            "curl",
                            "-q",
                            "--fail",
                            "--silent",
                            "--show-error",
                            "--config",
                            os.environ["HOLBUILD_REMOTE_EXEC_CURL_CONFIG"],
                            f"{fleet}/v1/batches/{event['batch_id']}",
                        ],
                        text=True,
                        timeout=5,
                    )
                    assert json.loads(status)["state"] == "running", status
                    print("call at second failure returned while the build was running", flush=True)
            assert process.wait(timeout=10) == 1, events
        finally:
            if process.poll() is None:
                process.kill()
    (root / ("fleet-events.json" if remote else "local-events.json")).write_text(json.dumps(events, indent=2))
    if remote:
        [third] = [row for row in events if row["event"] == "proof_failure" and row["theorem"] == "third"]
        assert call_finished is not None and call_finished < third["timestamp_us"], events
    assert not list(project.glob("**/ATheory.dat"))
    return events


def check(events: list[dict]) -> list[dict]:
    failures = [event for event in events if event["event"] == "proof_failure"]
    points = [event for event in events if event["event"] == "point_ready"]
    assert [row["theorem"] for row in failures] == ["first", "second", "third"], events
    assert [row["assumed"] for row in failures] == [[], ["first"], ["first", "second"]], failures
    assert [row["failure_index"] for row in points] == [0, 1, 2], events
    [verdict] = [row["failure"] for row in events if row["event"] == "node_failed"]
    assert verdict["scan_stop"] == "end_of_file" and verdict["source_line"] == failures[0]["source_line"], verdict
    ignored = {"event", "timestamp_us", "elapsed_us", "batch_id", "input_key", "attempt_token"}

    def stable(row):
        return {k: v for k, v in row.items() if k not in ignored}

    assert [stable(row) for row in verdict["additional_failures"]] == [stable(row) for row in failures[1:]], verdict
    return [stable(row) for row in failures]


local = check(scan(False))
shutil.rmtree(project / ".holbuild")
remote = check(scan(True))
assert remote == local, (remote, local)
print("local and fleet scans delivered matching failure reports and three ready points", flush=True)


def attach_without_scan(batch_id: str) -> tuple[dict, str]:
    attached = holbuild(
        "--json", "build", "--attach", batch_id, "--remote-exec", fleet, "--remote-only", "ATheory", capture_output=True
    )
    assert attached.returncode == 1, attached
    events = [json.loads(line) for line in attached.stdout.splitlines()]
    [verdict] = [row["failure"] for row in events if row["event"] == "node_failed"]
    [error] = [row["message"] for row in events if row["event"] == "error"]
    return verdict, error


original_events = json.loads((root / "fleet-events.json").read_text())
[original_batch] = {row["batch_id"] for row in original_events if row["event"] == "proof_failure"}
verdict, _ = attach_without_scan(original_batch)
assert verdict["theorem"] == "first" and verdict["scan_stop"] == "end_of_file", verdict
assert [row["theorem"] for row in verdict["additional_failures"]] == ["second", "third"], verdict
print("attachment without the scan option retains the final continuation summary", flush=True)


# An opted-in fast resubmission must discard reports from its unconfirmed
# source when an edit lands between submission and the full plan.
script = source.read_text().replace("Time.fromSeconds 12", "Time.fromSeconds 0")
source.write_text(
    script.replace("first error", "stale first error").replace("Time.fromSeconds 0", "Time.fromSeconds 25")
)
replacement = root / "replacement.sml"
replacement.write_text(script.replace("first error", "current first error"))
gate = root / "plan-gate"
os.mkfifo(gate)


def gated_build(record: Path, change: list[str]) -> tuple[str, str]:
    env = {
        **os.environ,
        "HOLBUILD_TEST_RESUBMIT_PLAN_GATE": str(gate),
        "HOLBUILD_COMMAND_RECORD": str(record),
    }
    with subprocess.Popen(
        [
            "sh",
            "-c",
            'export HOLBUILD_COMMAND_RECORD_PID=$$; exec "$@"',
            "build",
            "holbuild",
            "--json",
            "build",
            "--probes-may-follow",
            "--scan-failures",
            "40",
            "--remote-exec",
            fleet,
            "--remote-only",
            "ATheory",
        ],
        cwd=project,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    ) as process:
        try:
            subprocess.run(
                ["bash", "-c", 'exec 3>"$1"; shift; "$@"', "gate", str(gate), *change],
                check=True,
                timeout=30,
            )
            output, error = process.communicate(timeout=120)
            assert process.returncode == 1, (output, error)
            return output, error
        finally:
            if process.poll() is None:
                process.kill()


def batch_status(batch_id: str) -> dict:
    return json.loads(
        subprocess.check_output(
            [
                "curl",
                "-q",
                "--fail",
                "--silent",
                "--show-error",
                "--config",
                os.environ["HOLBUILD_REMOTE_EXEC_CURL_CONFIG"],
                f"{fleet}/v1/batches/{batch_id}",
            ],
            text=True,
            timeout=5,
        )
    )


record = root / "race-command.json"
output, error = gated_build(record, ["cp", str(replacement), str(source)])
race = json.loads(record.read_text())["resubmit_shadow"]
assert race["state"] == "declined" and race["reason"] == "an edit landed while the check ran", race
failures = [row for line in output.splitlines() if (row := json.loads(line))["event"] == "proof_failure"]
assert len(failures) == 3 and "current first error" in failures[0]["error"], failures
assert not any("stale first error" in row["error"] for row in failures), failures
[obsolete_batch, replacement_batch] = re.findall(r"holbuild: remote batch ([0-9a-f-]+)", output + error)
assert obsolete_batch != replacement_batch and batch_status(obsolete_batch)["state"] == "cancelled"
print("fast-submission source race: obsolete scan cancelled and only replacement reports emitted", flush=True)


# Planning can fail after an accepted fast submission. Delay the worker's
# first proof so a leaked batch would still be running at the assertion.
source.write_text(script.replace("Theorem first:", "val _ = OS.Process.sleep (Time.fromSeconds 25);\nTheorem first:"))
record = root / "failed-plan-command.json"
output, error = gated_build(record, ["rm", str(source)])
[batch_id] = re.findall(r"holbuild: remote batch ([0-9a-f-]+)", output + error)
assert json.loads(record.read_text())["resubmit_shadow"]["reason"] == "planning failed", (output, error)
assert not any(json.loads(line)["event"] == "proof_failure" for line in output.splitlines()), output
status = batch_status(batch_id)
assert status["state"] == "cancelled", status
print("planning failure cancels the already submitted fast batch", flush=True)


# A first terminal report has no continuation summary. A printed compiler-like
# line in the tactic cannot override the actual failed termination diagnostic.
source.write_text(r"""Theory A
Ancestors bool
Definition test_def:
  test n = if n = 0 then 0 else test (n - 1)
Termination
  (fn g => (print "AScript.sml:2: error: unexpected output\n"; FAIL_TAC "first termination failure" g))
End
""")
remote_options = ("--scan-failures", "40", "--remote-exec", fleet, "--remote-only", "ATheory")
terminal = holbuild("--json", "build", *remote_options, capture_output=True)
assert terminal.returncode == 1, terminal
events = [json.loads(line) for line in terminal.stdout.splitlines()]
[report] = [row for row in events if row["event"] == "proof_failure"]
[verdict] = [row["failure"] for row in events if row["event"] == "node_failed"]
[error] = [row for row in events if row["event"] == "error"]
assert verdict["source_line"] == report["source_line"] == 6 and "scan_stop" not in verdict, events
assert "Tactical.FAIL_TAC: first termination failure" in error["message"], error
print("terminal first failure retains its actual diagnostic", flush=True)
terminal_source = source.read_text()
verdict, message = attach_without_scan(report["batch_id"])
assert verdict["source_line"] == report["source_line"] and "scan_stop" not in verdict, verdict
assert "Tactical.FAIL_TAC: first termination failure" in message, message
print("attachment without the scan option retains the terminal failure", flush=True)


# Put the first diagnostic in the middle omitted by ordinary log truncation.
# The scanned suffix is larger than the retained tail. The plain diagnostic
# must report both failures and the stop reason exactly once.
source.write_text(r"""Theory A
Ancestors bool
val chunk = String.concat (List.tabulate (64, fn _ =>
              String.implode (List.tabulate (1023, fn _ => #"x")) ^ "\n"));
fun noise 0 = () | noise n = (print chunk; noise (n - 1));
val _ = noise 640;
Theorem first:
  T
Proof
  ALL_TAC >> FAIL_TAC "first large-log failure"
QED
val _ = noise 1024;
Theorem second:
  T
Proof
  ALL_TAC >> FAIL_TAC "solver: error: second large-log failure"
QED
""")
plain_record = root / "plain-scan.json"
large = subprocess.run(
    ["sh", "-c", 'export HOLBUILD_COMMAND_RECORD_PID=$$; exec "$@"', "build", "holbuild", "build", *remote_options],
    cwd=project,
    env={**os.environ, "HOLBUILD_COMMAND_RECORD": str(plain_record)},
    capture_output=True,
    text=True,
    timeout=120,
)
log = large.stderr + large.stdout
assert large.returncode == 1, (large.returncode, log[-10000:])
assert "theorem: first" in log and "first large-log failure" in log, log[-10000:]
assert log.count("holbuild scanned failure:") == 1 and "second large-log failure" in log, log[-10000:]
assert log.count("holbuild failure scan stopped: end_of_file") == 1, log[-10000:]
[failure] = json.loads(plain_record.read_text())["failures"]
assert failure["kind"] == "proof_failure" and failure["theorem"] == "first", failure
print("truncated scan log retains first diagnostic, plain-text continuation summary and command record", flush=True)


large_source = source.read_text()

# A first report can precede the terminal exception printed by HOL.
# The primary log alone exceeds the worker's upload budget.
noise = large_source.split("Ancestors bool\n", 1)[1].split("Theorem first:", 1)[0]
source.write_text(
    terminal_source.replace("Definition test_def:", noise.replace("noise 640", "noise 1056") + "Definition test_def:")
)
terminal = holbuild("--json", "build", "--probes-may-follow", *remote_options, capture_output=True)
assert terminal.returncode == 1, terminal
events = [json.loads(line) for line in terminal.stdout.splitlines()]
[report] = [row for row in events if row["event"] == "proof_failure"]
[verdict] = [row["failure"] for row in events if row["event"] == "node_failed"]
[error] = [row for row in events if row["event"] == "error"]
assert verdict["source_line"] == report["source_line"] and "scan_stop" not in verdict, events
assert "Tactical.FAIL_TAC: first termination failure" in error["message"], error
print("oversized marked terminal scan retains its exception", flush=True)


def uploaded_scan_log(*options: str, target: str = "ATheory") -> bytes:
    result = holbuild("--json", "build", *options, *remote_options[:-1], target, capture_output=True)
    assert result.returncode == 1, (result.returncode, result.stderr[-10000:])
    events = [json.loads(line) for line in result.stdout.splitlines()]
    [verdict] = [row["failure"] for row in events if row["event"] == "node_failed"]
    assert verdict["theorem"] == "first" and verdict["scan_stop"] == "end_of_file", verdict
    assert [row["theorem"] for row in verdict["additional_failures"]] == ["second"], verdict
    [batch_id] = {row["batch_id"] for row in events if row["event"] == "proof_failure"}
    [sha] = [row["log_sha256"] for row in batch_status(batch_id)["actions"] if row["log_sha256"]]
    uploaded = subprocess.check_output(
        [
            "curl",
            "-q",
            "--fail",
            "--silent",
            "--show-error",
            "--config",
            os.environ["HOLBUILD_REMOTE_CACHE_CURL_CONFIG"],
            f"{cache_url}/cas/{sha}",
        ],
        timeout=30,
    )
    assert b"holbuild failed theorem: first\n" in uploaded and b"first large-log failure" in uploaded
    if "--probes-may-follow" in options:
        assert b"holbuild proof-executions-v1\t" in uploaded and b"holbuild proof-executions-end\n" in uploaded
        assert b"holbuild probe-points:" in uploaded and b"holbuild probe-points-end" in uploaded
    assert len(uploaded) <= (64 << 20) + 512
    return uploaded


# An unmarked scan must retain its primary diagnostic even when a
# single-line error would consume most of the upload as a duplicate.
source.write_text(
    large_source.replace("noise 640", "noise 160")
    .replace("noise 1024", "noise 640")
    .replace(
        'FAIL_TAC "first large-log failure"',
        r'FAIL_TAC (let val line = String.translate (fn #"\n" => "" | c => str c) chunk '
        r'in "first large-log failure " ^ String.concat (List.tabulate (600, fn _ => line)) end)',
    )
)
uploaded_scan_log()
print("unmarked scan retains the first long diagnostic and summary", flush=True)

# A non-root theory in a batch with speculative loading first runs
# pipelined, then scans on the plain fallback. Retain its actual scan.
consumer = project / "src/ConsumerScript.sml"
consumer.write_text("Theory Consumer\nAncestors A\n")
uploaded = uploaded_scan_log("--speculative-loading=2", target="ConsumerTheory")
prefix = b"holbuild: pipeline: building plain: "
[fallback] = [line for line in uploaded.splitlines() if line.startswith(prefix)]
assert len(fallback) <= len(prefix) + 500, len(fallback)
consumer.unlink()
print("pipelined failure fallback retains the primary scan diagnostic", flush=True)


# A marked scan's timing footer can be larger than half of the ordinary
# retained tail. Seed a large valid execution sidecar, as a long timed
# script would produce, and check the actual uploaded log.
timing_row = "holbuild proof-execution\t1\t1\t1000000000000000000\t1000000000000000001\t0\tfinished\n"
timing_count = 400 * 1024
source.write_text(
    large_source.replace("noise 640", "noise 160").replace(
        'FAIL_TAC "first large-log failure"',
        r'FAIL_TAC ("first large-log failure\n" ^ String.concat (List.tabulate (416, fn _ => chunk)))',
    )
    + r"""
val _ =
  let
    val config = TextIO.openIn ".holbuild/probe-points"
    val lines = String.tokens (fn c => c = #"\n") (TextIO.inputAll config)
    val _ = TextIO.closeIn config
    val prefix = "points_dir="
    val dir = String.extract (valOf (List.find (String.isPrefix prefix) lines), size prefix, NONE)
    val out = TextIO.openAppend (OS.Path.concat (dir, "executions"))
    val row = "holbuild proof-execution\t1\t1\t1000000000000000000\t1000000000000000001\t0\tfinished\n"
    val chunk = String.concat (List.tabulate (1024, fn _ => row))
    fun rows 0 = () | rows n = (TextIO.output (out, chunk); rows (n - 1))
  in
    rows 400;
    TextIO.closeOut out
  end;
"""
)
uploaded = uploaded_scan_log("--probes-may-follow")
assert (24 << 20) < len(timing_row) * timing_count < (47 << 20)
assert uploaded.count(timing_row.encode()) == timing_count
print("oversized marked scan retains its entire timing and probe footer", flush=True)


# The first diagnostic ends in the last 24 MiB, but its header is in
# the middle omitted by ordinary head/tail truncation.
source.write_text(
    large_source.replace("noise 640", "noise 352")
    .replace("noise 1024", "noise 320")
    .replace(
        'FAIL_TAC "first large-log failure"',
        r'FAIL_TAC ("first large-log failure\n" ^ String.concat (List.tabulate (480, fn _ => chunk)))',
    )
)
uploaded_scan_log("--probes-may-follow")
print("long first diagnostic ending in the ordinary tail retains its header", flush=True)


# Attaching after the source changes still reports the old batch's failure,
# but cannot publish that revision's failure or ready-point events.
[original_key] = {row["input_key"] for row in original_events if row["event"] == "proof_failure"}
attached = holbuild("--json", "build", "--attach", original_batch, *remote_options, capture_output=True)
assert attached.returncode == 1, (attached.returncode, attached.stderr[-10000:])
events = [json.loads(line) for line in attached.stdout.splitlines()]
assert any(original_key in row.get("message", "") for row in events if row["event"] == "error"), events
assert not any(row["event"] in ("proof_failure", "point_ready") for row in events), events
print("attaching with a changed plan omits stale failure and point-ready frames", flush=True)


# Printed scan metadata remains ordinary proof output without a worker
# receipt, even when the attaching command requests scanning.
source.write_text(r"""Theory A
Ancestors bool
val _ = print "holbuild first scan log bytes: 0\nholbuild failure scan stopped: limit\n";
Theorem actual_failure:
  T
Proof
  ALL_TAC >> FAIL_TAC "actual ordinary failure"
QED
""")
ordinary = holbuild("--json", "build", "--remote-exec", fleet, "--remote-only", "ATheory", capture_output=True)
[ordinary_batch] = re.findall(r"holbuild: remote batch ([0-9a-f-]+)", ordinary.stdout + ordinary.stderr)
attached = holbuild("--json", "build", "--attach", ordinary_batch, *remote_options, capture_output=True)
for result in (ordinary, attached):
    assert result.returncode == 1, result
    events = [json.loads(line) for line in result.stdout.splitlines()]
    [verdict] = [row["failure"] for row in events if row["event"] == "node_failed"]
    [error] = [row["message"] for row in events if row["event"] == "error"]
    assert verdict["theorem"] == "actual_failure" and "scan_stop" not in verdict, verdict
    assert "actual ordinary failure" in error, error
print("ordinary failure ignores printed scan metadata even on an opted-in attachment", flush=True)


# A requested scan can exit before its first failure report. A footer
# printed by the script cannot turn that exception into a scan verdict.
source.write_text(r"""Theory A
Ancestors bool
val _ = print "holbuild first scan log bytes: 0\nholbuild failure scan stopped: limit\n";
val _ = raise Fail "actual pre-proof ML failure";
""")
early = holbuild("--json", "build", *remote_options, capture_output=True)
assert early.returncode == 1, early
events = [json.loads(line) for line in early.stdout.splitlines()]
[verdict] = [row["failure"] for row in events if row["event"] == "node_failed"]
[error] = [row["message"] for row in events if row["event"] == "error"]
assert "scan_stop" not in verdict and "actual pre-proof ML failure" in error, (verdict, error)
assert not any(row["event"] == "proof_failure" for row in events), events
[early_batch] = re.findall(r"holbuild: remote batch ([0-9a-f-]+)", early.stdout + early.stderr)
assert not any("scan_log" in row for row in batch_status(early_batch)["actions"])
print("requested scan that fails before its first report ignores printed scan metadata", flush=True)
