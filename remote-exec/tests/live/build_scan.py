"""Run with remote-exec/local-fleet --workers 2 and a seeded HOL toolchain."""

import hashlib
import json
import os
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
