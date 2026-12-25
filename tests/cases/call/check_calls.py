import errno
import fcntl
import hashlib
import json
import os
import shutil
import signal
import subprocess
import sys
import termios
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from pathlib import Path
from struct import unpack
from tempfile import TemporaryDirectory
from time import monotonic, sleep
from typing import BinaryIO

from call_frames import point_fields, read_frames
from machine_plan import load_plan

binary = os.environ.get("REAL_HOLBUILD_BIN", sys.argv[1])
root = Path(sys.argv[2])
project = root / "project"
cache = root / "cache"
request = root / "request"
results = root / "results"
record = root / "results.command.json"
module_heaps = os.environ.get("HOLBUILD_TEST_REQUIRE_MODULE_HEAPS") == "1"
linux = sys.platform == "linux"


def marked_build(target: str, log: Path) -> subprocess.Popen[bytes]:
    with log.open("wb") as stream:
        return subprocess.Popen(
            [sys.argv[1], "build", "--probes-may-follow", target],
            cwd=project,
            stdout=stream,
            stderr=stream,
        )


def handles(log: str, kind: str) -> list[str]:
    return [
        line
        for line in (root / log).read_text().splitlines()
        if line.startswith("holbuild probe-point\t") and f"\tkind={kind}\t" in line
    ]


def generation(point: str, cache_dir: Path = cache) -> Path:
    tags = point_fields(point)
    return (
        cache_dir
        / "checkpoint-store"
        / tags["family"]
        / f"{tags['point']}.{tags['gen']}.gen"
    )


def require_held_lease(lease: Path) -> None:
    with lease.open("a+") as lock:
        try:
            fcntl.lockf(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as exc:
            assert exc.errno in (errno.EACCES, errno.EAGAIN), exc
        else:
            raise AssertionError("call lost its lease before the child exited")


def put_blob(data: bytes) -> str:
    key = hashlib.sha256(data).hexdigest()
    path = cache / "blobs" / key
    path.parent.mkdir(exist_ok=True)
    path.unlink(missing_ok=True)
    path.write_bytes(data)
    return key


def frames(
    *, partial: bool = False, result_path: Path = results
) -> list[tuple[str, str]]:
    if not result_path.exists():
        return []
    with result_path.open("rb") as stream:
        return read_frames(stream, partial=partial)


def write_request(
    point: str, mode: str, *options: str, invocation: str = "test"
) -> None:
    tags = point_fields(point)
    request.write_text(
        "\n".join(
            (
                "holbuild-call-request-v1",
                f"handle={point}",
                f"file={tags['file']}",
                f"deps={tags['deps']}",
                "entry=CallTest.entry",
                f"arguments={put_blob(mode.encode())}",
                f"module={module} CallTest.pmo",
                f"invocation={invocation}",
                *options,
                "",
            )
        )
    )


@contextmanager
def call(
    point: str,
    mode: str,
    *options: str,
    cache_dir: Path = cache,
    cwd: Path = project,
    command_prefix: tuple[str, ...] = (),
    driver_options: tuple[str, ...] = (),
    tmpdir: str | None = None,
    invocation: str = "test",
    result_path: Path = results,
) -> Iterator[subprocess.Popen[bytes]]:
    write_request(point, mode, *options, invocation=invocation)
    results.unlink(missing_ok=True)
    record.unlink(missing_ok=True)
    argv = [
        binary,
        *driver_options,
        "call",
        "--request",
        str(request),
        "--results",
        str(result_path),
    ]
    env = os.environ | {"HOLBUILD_CACHE": str(cache_dir)}
    if tmpdir is not None:
        env["TMPDIR"] = tmpdir
    with (root / "call.log").open("wb") as log:
        process = subprocess.Popen(
            [*command_prefix, *argv],
            cwd=cwd,
            stdout=log,
            stderr=log,
            env=env,
        )
        try:
            yield process
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=10)


def trace_command(output: Path, *options: str) -> tuple[str, ...]:
    base = ("strace", "--kill-on-exit", "-f", "-qq", "-s4096", "-o", str(output))
    return base + options


def wait_until(
    ready: Callable[[], bool], process: subprocess.Popen[bytes], log: Path
) -> None:
    until = monotonic() + 30
    while not ready():
        assert process.poll() is None and monotonic() < until, log.read_text()
        sleep(0.01)


def wait_for(
    tag: str, process: subprocess.Popen[bytes], *, result_path: Path = results
) -> None:
    wait_until(
        lambda: any(
            name == tag for name, _ in frames(partial=True, result_path=result_path)
        ),
        process,
        root / "call.log",
    )


def wait_for_exit(process: subprocess.Popen[bytes], *, timeout: int) -> int:
    try:
        return process.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=10)
        raise


def check(
    process: subprocess.Popen[bytes],
    status: str,
    *expected: tuple[str, str],
    result_path: Path = results,
    timeout: int = 30,
) -> None:
    code = wait_for_exit(process, timeout=timeout)
    captured = frames(result_path=result_path)
    assert (code == 0) == (status == "completed"), (
        captured,
        (root / "call.log").read_text(),
    )
    assert captured[:-1] == [("invocation", "test"), *expected], captured
    tag, reason = captured[-1]
    assert tag == "status" and reason.split()[0] == status, captured


builds = [("FailTheory", "fail.log", False), ("HoleTheory", "hole.log", True)]
if module_heaps:
    builds.insert(0, ("WarmTheory", "warm.log", True))
for target, name, passes in builds:
    log = root / name
    assert (marked_build(target, log).wait(timeout=60) == 0) == passes, log.read_text()
if module_heaps:
    [theory_module] = (cache / "theory-modules").glob("*/*-Parent-*.pmo")

module = put_blob((root / "CallTest.pmo").read_bytes())
[failed] = handles("fail.log", "failed")
[hole] = handles("hole.log", "hole")
candidate = ("candidate", "T ∧ T | T*,T*")

if module_heaps:
    store = theory_module.parent
    seed = root / "seed-theory.sml"
    seed.write_text(f"""
val _ = if Meta.configureTheoryModuleCache
  {{directory = {json.dumps(str(store))},
    base_state = OS.Path.concat (Systeml.HOLDIR, "bin/hol.state")}}
  then () else raise Fail "could not configure the theory module store";
val _ = Meta.theoryModuleWriteLimit := 100;
val _ = Meta.load "expModTheory";
""")
    seeded = subprocess.run(
        [sys.argv[1], "run", str(seed)],
        cwd=project,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        timeout=60,
    )
    assert seeded.returncode == 0, seeded.stdout.decode(errors="replace")
    [stock_module] = store.glob("*-expMod-*.pmo")

    def module_files() -> dict[str, str]:
        return {
            path.name: hashlib.sha256(path.read_bytes()).hexdigest()
            for path in store.glob("*.pmo")
        }

    def observe_module_load() -> list[int]:
        (root / "theory-module-result").unlink(missing_ok=True)
        with call(hole, "theory-module") as child:
            assert wait_for_exit(child, timeout=30) == 0, (
                frames(),
                (root / "call.log").read_text(),
            )
            [_, (tag, stats), _] = frames()
            assert tag == "checked", frames()
            check(child, "completed", (tag, stats))
            return [int(value) for value in stats.split()]

    warm_files = module_files()
    warm = observe_module_load()
    warm_unchanged = module_files() == warm_files
    original = stock_module.read_bytes()
    stock_module.unlink()
    missing_files = module_files()
    missing = observe_module_load()
    missing_unchanged = module_files() == missing_files
    # Supply a well-formed module for a different theory under the expected name.
    stock_module.write_bytes(theory_module.read_bytes())
    refused_files = module_files()
    refused = observe_module_load()
    refused_unchanged = module_files() == refused_files
    stock_module.write_bytes(original)

    assert warm[0] > 0 and warm[1:] == [0, 0, 0], (warm, missing, refused)
    assert missing == refused == [warm[0] - 1, 1, 0, 0], (warm, missing, refused)
    assert warm_unchanged and missing_unchanged and refused_unchanged

scan_source = project / "src/ScanScript.sml"
release_scan = root / "release-scan"
second_tactic = 'CONJ_TAC >- (FAIL_TAC "alternative" ORELSE (DISCH_TAC >> FAIL_TAC "second")) >- simp[]'
scan_script = f'''
Theory Scan
Ancestors Parent

val scan_printer_calls = ref 0;
val scan_print_owner = Thread.self ();
val _ = ignore (Parse.temp_add_user_printer
  ("scan_count", ``T``, fn _ => fn _ => fn _ => fn _ => fn _ => fn _ => fn _ =>
     (scan_printer_calls := !scan_printer_calls +
        (if Thread.equal (scan_print_owner, Thread.self ()) then 1 else 1000);
      raise term_pp_types.UserPP_Failed)));

Theorem first:
  T
Proof
  ALL_TAC >> FAIL_TAC "first"
QED

Theorem between:
  T
Proof
  simp[]
QED

Theorem second:
  (T ==> T /\\ T) /\\ T
Proof
  {second_tactic}
QED

val _ =
  let fun wait () =
    if OS.FileSys.access ("{release_scan}", []) then ()
    else (OS.Process.sleep (Time.fromMilliseconds 5); wait ())
  in wait () end;

Theorem third:
  T
Proof
  FAIL_TAC "third"
QED
'''
passing_source = "Theory Scan\nAncestors Parent\nTheorem cached:\n  T\nProof\n  simp[]\nQED\n"
scan_source.write_text(passing_source)
seed = subprocess.run([binary, "build", "ScanTheory"], cwd=project, capture_output=True, text=True, timeout=60)
assert seed.returncode == 0, seed
scan_source.write_text(scan_script.lstrip())
ordinary_cache = root / "ordinary-scan-cache"
ordinary_cache.mkdir()
for name in ("hol-toolchains", "toolchain-trust", "blobs"):
    (ordinary_cache / name).symlink_to(cache / name, target_is_directory=True)
with (root / "ordinary-scan.log").open("w") as ordinary_log:
    ordinary = subprocess.run(
        [binary, "build", "--probes-may-follow", "--force=theory", "ScanTheory"],
        cwd=project, stdout=ordinary_log, stderr=subprocess.STDOUT, timeout=60,
        env=os.environ | {"HOLBUILD_CACHE": str(ordinary_cache)},
    )
assert ordinary.returncode == 1
ordinary_handles = handles("ordinary-scan.log", "failed")
assert len(ordinary_handles) == 1, (root / "ordinary-scan.log").read_text()
[ordinary_first] = ordinary_handles
observation = root / "printer-count"
(root / "observe-first.sml").write_text(
    f'val out = TextIO.openOut "{observation}";\n'
    'val _ = TextIO.output (out, Int.toString (!scan_printer_calls));\n'
    'val _ = TextIO.closeOut out;\n'
)
with call(ordinary_first, "first-scan", cache_dir=ordinary_cache) as child:
    check(child, "completed", ("checked", "read saved printer count"))
with call(ordinary_first, "once", cache_dir=ordinary_cache) as child:
    check(child, "completed", ("candidate", "T | T*"))
ordinary_count = int(observation.read_text())
assert ordinary_count > 0
observation.unlink()
ordinary_generation = generation(ordinary_first, ordinary_cache)
assert not generation(ordinary_first).exists()
scan_events = []

scan_source.write_text(scan_script.lstrip().split("Theorem second:", 1)[0].replace('FAIL_TAC "first"', "simp[]"))
seed = subprocess.run(
    [binary, "build", "--skip-checkpoints", "--scan-failures", "5", "ScanTheory"],
    cwd=project, capture_output=True, text=True, timeout=60,
)
assert seed.returncode == 0, seed
scan_source.write_text(scan_script.lstrip())

with subprocess.Popen(
    [binary, "--json", "build", "--probes-may-follow", "--force=theory", "--scan-failures", "20", "ScanTheory"],
    cwd=project, stdout=subprocess.PIPE, text=True,
) as scan_process:
    assert scan_process.stdout is not None
    try:
        for line in scan_process.stdout:
            event = json.loads(line)
            scan_events.append(event)
            if event["event"] != "point_ready" or event["failure_index"] != 1:
                continue
            second = event["handle"]
            with call(second, "scan", "wall=10") as child:
                assert child.wait(timeout=15) == 0, (root / "call.log").read_text()
            [invocation, candidate_result, checked, status] = frames()
            provenance = {"scan": True, "assumed": ["first"], "skipped": ["between"]}
            assert invocation == ("invocation", "test") and status == ("status", "completed"), frames()
            assert candidate_result[0] == "candidate" and json.loads(candidate_result[1])["provenance"] == provenance
            assert checked[0] == "checked" and json.loads(checked[1]) == {
                "text": "CONJ first ParentTheory.parent",
                "provenance": provenance,
            }, checked
            assert scan_process.poll() is None, scan_events
            release_scan.touch()
        assert scan_process.wait(timeout=10) == 1, scan_events
    finally:
        release_scan.touch()

ready = [event["handle"] for event in scan_events if event["event"] == "point_ready"]
assert len(ready) == 3, scan_events
differences = {k: (point_fields(ordinary_first)[k], v) for k, v in point_fields(ready[0]).items()
               if k not in {"attempt", "gen"} and point_fields(ordinary_first)[k] != v}
assert not differences, differences


def point_metadata(path: Path) -> list[str]:
    return [line for line in path.read_text().splitlines() if not line.startswith(("state ", "module "))]


assert point_metadata(generation(ready[0])) == point_metadata(ordinary_generation)
for first in (ordinary_generation, generation(ready[0])):
    leaf = next(line.removeprefix("state ") for line in first.read_text().splitlines() if line.startswith("state "))
    assert b"/holbuild-failure-scan" not in (first.parent / leaf).read_bytes(), first
with call(ready[0], "first-scan") as child:
    check(child, "completed", ("checked", "read saved printer count"))
with call(ready[0], "once") as child:
    check(child, "completed", ("candidate", "T | T*"))
assert int(observation.read_text()) == ordinary_count

generation(ready[2]).unlink()
with call(ready[2], "scan") as child:
    check(child, "unavailable")

scan_source.write_text(scan_source.read_text().replace('FAIL_TAC "first"', "simp[]"))
resume = subprocess.run(
    [binary, "build", "ScanTheory"], cwd=project, text=True, capture_output=True, timeout=60,
)
assert resume.returncode == 1 and "second" in resume.stdout + resume.stderr, resume
assert "from: failed-prefix checkpoint" in resume.stdout + resume.stderr, resume
with call(second, "scan") as child:
    check(child, "stale")

def finished_scan(*flags: str, output_dir: Path = project) -> list[dict]:
    completed = subprocess.run(
        [binary, "--json", "--source-dir", project, "build", "--probes-may-follow", "--force=theory",
         "--scan-failures", "5", *flags, "ScanTheory"],
        cwd=output_dir, text=True, capture_output=True, timeout=60,
    )
    assert completed.returncode == 1, completed
    return [json.loads(line) for line in completed.stdout.splitlines()]


def second_point(events: list[dict]) -> str:
    points = [event["handle"] for event in events if event["event"] == "point_ready" and event["failure_index"] == 1]
    assert len(points) == 1, events
    return points[0]


scan_source.write_text(scan_script.lstrip())
before_cached = second_point(finished_scan())
scan_source.write_text(passing_source)
other_output = root / "other-output"
other_output.mkdir()
restored = subprocess.run(
    [binary, "--json", "--source-dir", project, "build", "ScanTheory"], cwd=other_output,
    text=True, capture_output=True, timeout=60,
)
assert restored.returncode == 0, restored
restored_events = [json.loads(line) for line in restored.stdout.splitlines()]
[restored_scan] = [event for event in restored_events
                   if event["event"] == "node_finished" and event["target"] == "ScanTheory"]
assert restored_scan["outcome"] == "restored from cache", restored_scan
with call(before_cached, "scan") as child:
    check(child, "stale")

descriptor_path = root / "scan-descriptor"
descriptor_plan = load_plan(subprocess.check_output(
    [binary, "--source-dir", project, "plan", "--json", "ScanTheory"], cwd=root, timeout=60,
))
descriptor_path.write_text(next(node["descriptor"] for node in descriptor_plan["nodes"] if node["id"] == "ScanTheory"))
descriptor_holdir = subprocess.check_output([binary, "buildhol"], cwd=project, text=True, timeout=60).splitlines()[-1]
descriptor_command = [binary, "--holdir", descriptor_holdir, "run-theory", "--descriptor", descriptor_path,
                      "--session-checkpoints", root / "descriptor-checkpoints", "--event-fd", "1"]
descriptor_seed = subprocess.run(
    [*descriptor_command[:1], "--source-dir", project, *descriptor_command[1:],
     "--write-cone-index", root / "scan-cones", "--force=theory"],
    cwd=root, text=True, capture_output=True, timeout=60,
)
assert descriptor_seed.returncode == 0, descriptor_seed
[scan_cone] = [event["path"] for event in map(json.loads, descriptor_seed.stdout.splitlines())
               if event["type"] == "cone_index"]
scan_source.write_text(scan_script.lstrip())
before_descriptor = second_point(finished_scan(output_dir=root))
scan_source.write_text(passing_source)
descriptor_verdict = subprocess.run(
    [*descriptor_command, "--cone-index", scan_cone], cwd=root, text=True, capture_output=True, timeout=60,
)
assert descriptor_verdict.returncode == 0, descriptor_verdict
[verdict] = [event for event in map(json.loads, descriptor_verdict.stdout.splitlines()) if event["type"] == "verdict"]
assert verdict["ok"] and verdict["resume_kind"] in {"context", "deps"}, verdict
with call(before_descriptor, "scan") as child:
    check(child, "stale")

terminal_script = scan_script.replace(second_tactic, 'TRY (fn goal => (while true do (); ALL_TAC goal))')
scan_source.write_text(terminal_script.lstrip())
terminal = finished_scan("--tactic-timeout", "0.5")
assert [event["theorem"] for event in terminal if event["event"] == "proof_failure"] == ["first", "second"], terminal
assert any(event["failure"]["scan_stop"] == "tactic_timeout" for event in terminal if event["event"] == "node_failed")
assert second_point(terminal)

selector_script = scan_script.replace("Theorem second:", """structure Q =
struct
  open Q
  fun RENAME_TAC patterns goal =
    (OS.Process.sleep (Time.fromSeconds 3); Q.RENAME_TAC patterns goal)
end

Theorem second:""").replace(second_tactic, 'CONJ_TAC >- TRY (DISCH_TAC >> (ALL_TAC >~ [`T`] >> simp[])) >- simp[]')
scan_source.write_text(selector_script.lstrip())
selector_timeout = finished_scan("--tactic-timeout", "0.5")
assert any(event["failure"]["scan_stop"] == "tactic_timeout"
           for event in selector_timeout if event["event"] == "node_failed"), selector_timeout
before_kill = second_point(selector_timeout)
with call(before_kill, "scan") as child:
    assert child.wait(timeout=15) == 0, (root / "call.log").read_text()
[_, _, checked, status] = frames()
assert checked[0] == "checked" and status == ("status", "completed"), frames()

pause = root / "pause-scan-save"
pause.mkdir()
scan_store = generation(second).parent
existing_generations = set(scan_store.glob("*.gen"))
scan_source.write_text(scan_script.lstrip())
with subprocess.Popen(
    [binary, "--json", "build", "--probes-may-follow", "--force=theory", "--scan-failures", "2", "ScanTheory"],
    cwd=project, stdout=subprocess.PIPE, text=True,
    env=os.environ | {"HOLBUILD_TEST_SCAN_SAVE_PAUSE": str(pause)},
) as timed_scan:
    assert timed_scan.stdout is not None
    began = None
    events = []
    for line in timed_scan.stdout:
        event = json.loads(line)
        if event["event"] == "proof_failure" and began is None:
            began = monotonic()
        events.append(event)
    assert timed_scan.wait(timeout=5) == 1, events
    assert began is not None and monotonic() - began < 4, events
assert (pause / "reached").exists(), events
assert set(scan_store.glob("*.gen")) == existing_generations
assert [event["theorem"] for event in events if event["event"] == "proof_failure"] == ["first", "second"], events
assert [event["failure_index"] for event in events if event["event"] == "point_ready"] == [0], events
assert any(event["failure"]["scan_stop"] == "limit" for event in events if event["event"] == "node_failed"), events
with call(before_kill, "scan") as child:
    check(child, "stale")

first_generation = generation(ready[0])
first_manifest = first_generation.read_bytes()
state_hashes = {
    state: hashlib.sha256((first_generation.parent / state).read_bytes()).digest()
    for line in first_manifest.decode().splitlines() if line.startswith("state ")
    for state in [line.removeprefix("state ")]
}
with (root / "warm-ordinary-scan.log").open("w") as ordinary_log:
    warm_ordinary = subprocess.run(
        [binary, "build", "--probes-may-follow", "--force=theory", "ScanTheory"],
        cwd=project, stdout=ordinary_log, stderr=subprocess.STDOUT, timeout=60,
    )
assert warm_ordinary.returncode == 1
[warm_first] = handles("warm-ordinary-scan.log", "failed")
assert generation(warm_first) == first_generation
assert first_generation.read_bytes() == first_manifest
assert all(hashlib.sha256((first_generation.parent / state).read_bytes()).digest() == digest
           for state, digest in state_hashes.items())

def queued_verdict_expires_scan(*, force: bool, session: bool = False) -> None:
    scan_source.write_text(passing_source)
    plan = load_plan(subprocess.check_output([binary, "plan", "--json", "ScanTheory"], cwd=project))
    key = next(node["input_key"] for node in plan["nodes"] if node["id"] == "ScanTheory")
    event_log = root / "verdict-events"
    command = [binary, "run-theory", "--target", "ScanTheory", "--input-key", key, "--event-fd", "1"]
    if force:
        command.append("--force=theory")
    if session:
        command.extend(["--session-checkpoints", str(root / "session-checkpoints")])
    run_lock = project / ".holbuild/dep/call/src/ScanScript.sml.key.run.lock"
    verdict_lock = scan_store / "verdict.lock"
    with run_lock.open("a+") as gate, verdict_lock.open("a+") as lock, event_log.open("w") as output:
        fcntl.lockf(gate, fcntl.LOCK_EX)
        with subprocess.Popen(command, cwd=project, stdout=output) as run:
            def waiting_for(path: Path) -> bool:
                try:
                    return any(fd.resolve() == path for fd in Path(f"/proc/{run.pid}/fd").iterdir())
                except FileNotFoundError:  # it closed one of them meanwhile
                    return False

            try:
                wait_until(lambda: waiting_for(run_lock), run, event_log)
                scan_source.write_text(scan_script.lstrip())
                before_streamed = second_point(finished_scan(output_dir=other_output))
                fcntl.lockf(lock, fcntl.LOCK_EX)
            finally:
                scan_source.write_text(passing_source)
                fcntl.lockf(gate, fcntl.LOCK_UN)
            try:
                if not session:
                    wait_until(lambda: waiting_for(verdict_lock), run, event_log)
                    assert '"type":"verdict"' not in event_log.read_text(), event_log.read_text()
            finally:
                fcntl.lockf(lock, fcntl.LOCK_UN)
            wait_until(lambda: '"type":"verdict"' in event_log.read_text(), run, event_log)
            with call(before_streamed, "scan") as child:
                check(child, "stale")
            assert run.wait(timeout=30) == 0, event_log.read_text()
    events = [json.loads(line) for line in event_log.read_text().splitlines()]
    [verdict] = [event for event in events if event["type"] == "verdict"]
    assert verdict["ok"] and (verdict["hol_started_at_ms"] is not None) == force, verdict


if linux:
    queued_verdict_expires_scan(force=True)
    queued_verdict_expires_scan(force=False)
    queued_verdict_expires_scan(force=True, session=True)


def check_saved_points(*, tmpdir: str | None = None) -> None:
    for point, expected in ((failed, candidate), (hole, ("candidate", "T ∧ T | T*"))):
        with call(point, "once", tmpdir=tmpdir) as child:
            check(child, "completed", expected)


(project / "relative-temp").mkdir()
check_saved_points(tmpdir="relative-temp")
for point, invocation, options, message in (
    (failed, "test", ("wall=5", "wall=1"), "duplicate"),
    (failed, "test", ("invocation=duplicate",), "duplicate"),
    (failed, "test", ("wall 1",), "KEY=VALUE"),
    (failed, "test", ("wall =1",), "unknown call field"),
    (failed + "\tgen=" + "0" * 64, "test", (), "duplicate probe-point field"),
    (failed, "", (), "invocation"),
):
    with call(point, "once", *options, invocation=invocation) as child:
        assert child.wait(timeout=30) != 0
        assert not results.exists()
        assert message in (root / "call.log").read_text()
shutil.rmtree(project / ".holbuild" / "checkpoints")
check_saved_points()

with call(failed, "two") as child:
    check(child, "completed", candidate, ("checked", "second"))
report = json.loads(record.read_text())
assert report["kind"] == "call" and report["local_hol_starts"] == 1, report
assert {phase["name"] for phase in report["client_phases"]} >= {
    f"call-{phase}"
    for phase in (
        "find-state",
        "wait-save",
        "admit",
        "start-hol",
        "load-modules",
        "enter",
        "first-result",
        "last-result",
    )
}, report
print(json.dumps(report))

guarded_results = root / "guarded-results"
with call(failed, "once", result_path=guarded_results) as child:
    assert child.wait(timeout=30) == 0
saved_results = guarded_results.read_bytes()
result_parent = root / "result-parent-alias"
result_parent.symlink_to(root, target_is_directory=True)
supervisor = (
    "/bin/sh",
    "-c",
    'export HOLBUILD_COMMAND_RECORD="$1" HOLBUILD_COMMAND_RECORD_PID=$$; shift; exec "$@"',
    "sh",
    str(result_parent / guarded_results.name),
)
timing_override = (
    "/usr/bin/env",
    f"HOLBUILD_TIMING_LOG={result_parent / guarded_results.name}",
)
for prefix in (supervisor, timing_override):
    with call(
        failed, "once", command_prefix=prefix, result_path=guarded_results
    ) as child:
        rejected = child.wait(timeout=30)
    captured = guarded_results.read_bytes()
    assert captured == saved_results, captured
    assert rejected != 0

call_options = ["--request", str(request), "--results", str(results)]
for args in (
    ["call", "--request", str(request)],
    ["--json", "call", *call_options],
    ["call", "--jobs=0", *call_options],
    ["--child-charge=0", "call", *call_options],
):
    rejected = subprocess.run(
        [*supervisor, binary, *args],
        cwd=project,
        capture_output=True,
        timeout=5,
        check=False,
    )
    assert rejected.returncode != 0, rejected
    assert guarded_results.read_bytes() == saved_results

saved_request = request.read_bytes()
with call(failed, "once", result_path=result_parent / request.name) as child:
    rejected = child.wait(timeout=30)
assert request.read_bytes() == saved_request
assert rejected != 0

parallel_request = root / "parallel-request"
parallel_request.write_bytes(saved_request)
with call(failed, "hang") as child:
    wait_for("candidate", child)
    prior = results.read_bytes()
    rejected = subprocess.run(
        [
            binary,
            "call",
            "--request",
            str(parallel_request),
            "--results",
            str(result_parent / results.name),
        ],
        cwd=project,
        capture_output=True,
        timeout=10,
        check=False,
    )
    assert rejected.returncode != 0, rejected
    assert results.read_bytes() == prior
    assert not record.exists()
    child.terminate()
    check(child, "cancelled", candidate)

separate_results = root / "separate-results"
overlapped_record = Path(f"{separate_results}.command.json")
with call(failed, "hang", result_path=overlapped_record) as child:
    wait_for("candidate", child, result_path=overlapped_record)
    prior = overlapped_record.read_bytes()
    with call(failed, "once", result_path=separate_results) as concurrent:
        check(concurrent, "completed", candidate, result_path=separate_results)
    assert overlapped_record.read_bytes() == prior
    timed_results = root / "timed-results"
    with call(
        failed,
        "once",
        command_prefix=("/usr/bin/env", f"HOLBUILD_TIMING_LOG={overlapped_record}"),
        result_path=timed_results,
    ) as concurrent:
        check(concurrent, "completed", candidate, result_path=timed_results)
    assert overlapped_record.read_bytes() == prior
    child.terminate()
    check(child, "cancelled", candidate, result_path=overlapped_record)

manifest = project / "holproject.toml"
original_manifest = manifest.with_suffix(".saved")
manifest.rename(original_manifest)
try:
    os.mkfifo(manifest)
    with call(failed, "once", "wall=3") as child:
        check(child, "failed", timeout=5)
        assert json.loads(record.read_text())["local_hol_starts"] == 0
finally:
    manifest.unlink(missing_ok=True)
    original_manifest.rename(manifest)

cooperation = root / "cooperation"
cooperation.mkdir()
memory_options = ("--cooperate-dir", str(cooperation), "--child-charge", "256")
budget = cooperation / "budget"
os.mkfifo(budget)
with call(failed, "once", "wall=3", driver_options=memory_options) as child:
    check(child, "failed", timeout=5)
    assert json.loads(record.read_text())["local_hol_starts"] == 0
budget.unlink()
budget.write_text("1073741824\n")

if linux:
    preload = ("/usr/bin/env", f"LD_PRELOAD={root / 'call-io-faults.so'}")
    with call(
        failed,
        "once",
        "wall=5",
        command_prefix=(*preload, "HOLBUILD_TEST_CALL_ADMIT=1"),
        driver_options=memory_options,
    ) as child:
        check(child, "limit")
        assert json.loads(record.read_text())["local_hol_starts"] == 0
    assert "delaying call memory admission" in (root / "call.log").read_text()

    with call(
        failed, "two", command_prefix=(*preload, "HOLBUILD_TEST_CALL_SHORT_WRITE=1")
    ) as child:
        check(child, "failed", candidate)
    phases = json.loads(record.read_text())["client_phases"]
    assert {phase["name"] for phase in phases} >= {
        "call-inputs",
        "call-start-hol",
        "call-load-state",
        "call-first-result",
        "call-last-result",
    }

for sig, mode, status in (
    (signal.SIGTERM, "hang", "cancelled"),
    (signal.SIGINT, "hang", "interrupted"),
    (signal.SIGTERM, "stubborn", "cancelled"),
):
    with call(failed, mode) as child:
        wait_for("candidate", child)
        child.send_signal(sig)
        check(child, status, candidate)

with call(failed, "hang", "wall=8") as child:
    check(child, "limit", candidate)

if linux:
    assert shutil.which("strace"), "strace is required for the call shutdown test"
    shutdown_trace = root / "shutdown.trace"
    command = trace_command(
        shutdown_trace,
        "-e",
        "trace=shutdown",
        "-e",
        "inject=shutdown:retval=0:signal=SIGSTOP",
    )
    with call(failed, "once", "wall=8", command_prefix=command) as child:
        try:
            check(child, "limit", candidate)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=10)
    # With -f, strace can print the call and its injected result on separate lines.
    trace = shutdown_trace.read_text()
    assert "SHUT_WR" in trace and "(INJECTED)" in trace

    with call(failed, "once", "wall=5", command_prefix=preload) as child:
        check(child, "limit", candidate)
    assert "delaying call result EOF" in (root / "call.log").read_text()

with call(failed, "kill") as child:
    check(child, "failed", candidate)

with call(failed, "fifo-log", "wall=3") as child:
    check(child, "failed", candidate, timeout=5)

family = generation(failed).parent
lease = Path(f"{family}.lease")
with call(
    failed,
    "hang",
    command_prefix=("/usr/bin/env", f"HOLBUILD_TIMING_LOG={lease}"),
) as child:
    wait_for("candidate", child)
    require_held_lease(lease)
    child.terminate()
    check(child, "cancelled", candidate)

with call(failed, "detached-helper") as child:
    try:
        solver_pid = root / "detached-solver-pid"
        wait_until(
            lambda: solver_pid.exists() and bool(solver_pid.read_text()),
            child,
            root / "call.log",
        )
        helper = int((root / "helper-pid").read_text(), 16)
        os.kill(int(solver_pid.read_text(), 16), signal.SIGKILL)
        if sys.platform == "darwin":
            wait_for("status", child)
            os.kill(helper, 0)
            assert child.poll() is None
            require_held_lease(lease)
        else:
            check(child, "failed", candidate)
            assert not Path(f"/proc/{helper}").exists()
    finally:
        (root / "helper-release").touch()
    if sys.platform == "darwin":
        check(child, "failed", candidate)

with lease.open("a+") as lock:
    fcntl.lockf(lock, fcntl.LOCK_EX)
    with call(failed, "once", "wall=1") as child:
        check(child, "limit")
        timing = json.loads(record.read_text())
        assert timing["local_hol_starts"] == 0
        [pin] = [
            phase for phase in timing["client_phases"] if phase["name"] == "call-pin"
        ]
        assert pin["ended_at_ms"] > pin["started_at_ms"], pin

holdir = Path(
    subprocess.check_output(
        [binary, "buildhol", "--remote-only"], cwd=project, text=True
    ).strip()
)
locked_cache = root / "locked-toolchain-cache"
locks = locked_cache / "hol-toolchains" / ".locks"
locks.mkdir(parents=True)
for name in ("checkpoint-store", "theory-modules"):
    (locked_cache / name).symlink_to(cache / name, target_is_directory=True)
usage = locks / f"hol-toolchain-{holdir.parent.name}.lock.usage"
with usage.open("w") as lock:
    fcntl.lockf(lock, fcntl.LOCK_EX)
    with call(failed, "once", "wall=1", cache_dir=locked_cache) as child:
        check(child, "limit")
        assert json.loads(record.read_text())["local_hol_starts"] == 0

entry_path = locked_cache / "hol-toolchains" / holdir.parent.name
entry_path.mkdir()
(entry_path / "hol").symlink_to(holdir, target_is_directory=True)
(entry_path / "build.ok").touch()
os.mkfifo(entry_path / "last-used")
(locked_cache / "blobs").symlink_to(cache / "blobs", target_is_directory=True)
with call(failed, "once", "wall=3", cache_dir=locked_cache) as child:
    check(child, "completed", candidate, timeout=5)

with call(failed, "once", driver_options=("--holdir", str(root))) as child:
    check(child, "failed")
    assert "not ready in this cache" in frames()[-1][1]

# A supervisor reads results from a pipe, with the states in their own directory
# and no project.
session_cache = root / "session-cache"
session_cache.mkdir()
for name in ("hol-toolchains", "toolchain-trust", "blobs", "theory-modules"):
    (session_cache / name).symlink_to(cache / name, target_is_directory=True)
session = root / "session"
session.mkdir()
(session / "checkpoint-store").symlink_to(
    cache / "checkpoint-store", target_is_directory=True
)
no_project = root / "no-project"
no_project.mkdir()


@contextmanager
def descriptor_call(
    mode: str, *options: str, point: str = failed
) -> Iterator[tuple[subprocess.Popen[bytes], BinaryIO]]:
    write_request(point, mode, *options)
    results.unlink(missing_ok=True)
    record.unlink(missing_ok=True)
    reader, writer = os.pipe()
    argv = [
        *(binary, "--holdir", str(holdir), "call", "--request", str(request)),
        *("--results-fd", str(writer), "--session-checkpoints", str(session)),
    ]
    with (root / "call.log").open("wb") as log, os.fdopen(reader, "rb") as stream:
        process = subprocess.Popen(
            argv,
            cwd=no_project,
            stdout=log,
            stderr=log,
            env=os.environ | {"HOLBUILD_CACHE": str(session_cache)},
            pass_fds=(writer,),
        )
        os.close(writer)
        try:
            yield process, stream
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=10)


with descriptor_call("two") as (child, stream):
    *captured, (last, timings) = read_frames(stream)
    assert child.wait(timeout=10) == 0, (root / "call.log").read_text()
assert captured == [
    ("invocation", "test"),
    candidate,
    ("checked", "second"),
    ("status", "completed"),
], captured
assert last == "phases" and {phase["name"] for phase in json.loads(timings)} >= {
    "call-find-state",
    "call-inputs",
    "call-start-hol",
    "call-load-state",
    "call-load-modules",
    "call-solve",
}, timings
assert not results.exists() and not record.exists()

if module_heaps:
    def descriptor_module_load(point: str, expected: list[int]) -> None:
        (root / "theory-module-result").unlink(missing_ok=True)
        with descriptor_call("theory-module", point=point) as (child, stream):
            *captured, (last, _) = read_frames(stream)
            assert child.wait(timeout=10) == 0, (root / "call.log").read_text()
        assert captured == [
            ("invocation", "test"),
            ("checked", " ".join(map(str, expected))),
            ("status", "completed"),
        ], captured
        assert last == "phases"

    before = module_files()
    os.utime(store, (1, 1))
    descriptor_module_load(failed, warm)
    assert module_files() == before
    assert store.stat().st_mtime > 1, "descriptor call did not refresh the theory module store"

    assert not any(line.startswith("module ") for line in generation(hole).read_text().splitlines())
    descriptor_module_load(hole, warm)
    assert module_files() == before
    stock_module.unlink()
    try:
        evicted = module_files()
        descriptor_module_load(hole, missing)
        assert module_files() == evicted
    finally:
        stock_module.write_bytes(original)


def wait_for_flood(process: subprocess.Popen[bytes], stream: BinaryIO) -> None:
    def flooded() -> bool:
        queued = fcntl.ioctl(stream, termios.FIONREAD, bytes(4))
        return unpack("i", queued)[0] > 4096

    wait_until(flooded, process, root / "call.log")


with descriptor_call("flood") as (child, stream):
    wait_for_flood(child, stream)
    child.send_signal(signal.SIGTERM)
    *captured, (last, _) = read_frames(stream)
    assert child.wait(timeout=10) != 0
assert captured == [
    ("invocation", "test"),
    candidate,
    ("checked", "x" * (1024 * 1024)),
    ("status", "cancelled"),
], [(tag, len(text)) for tag, text in captured]
assert last == "phases"

with descriptor_call("two") as (child, stream):
    stream.close()
    assert child.wait(timeout=30) == 1, (root / "call.log").read_text()

# A reader that stops reading can't keep a call past its limit or a cancel.
with descriptor_call("flood", "wall=5") as (child, stream):
    wait_for_flood(child, stream)
    assert child.wait(timeout=15) == 1, (root / "call.log").read_text()
    assert read_frames(stream, partial=True) == [("invocation", "test"), candidate]
with descriptor_call("flood") as (child, stream):
    wait_for_flood(child, stream)
    child.send_signal(signal.SIGTERM)
    assert child.wait(timeout=10) == 1, (root / "call.log").read_text()
with descriptor_call("flood") as (child, stream):
    wait_for_flood(child, stream)
    stream.close()
    assert child.wait(timeout=10) == 1, (root / "call.log").read_text()

write_request(failed, "once")
saved_request = request.read_bytes()
for prefix in (
    (*supervisor[:-1], str(request)),
    ("/usr/bin/env", f"HOLBUILD_TIMING_LOG={request}"),
):
    with results.open("wb") as sink:
        refused = subprocess.run(
            [
                *(*prefix, binary, "call", "--request", str(request)),
                *("--results-fd", str(sink.fileno())),
            ],
            cwd=project,
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
            pass_fds=(sink.fileno(),),
        )
    assert refused.returncode != 0 and "must be separate" in refused.stderr, refused
    assert request.read_bytes() == saved_request

fleet = ("--remote-exec", "http://localhost")
for driver_options, options, message in (
    ((), ("--results-fd", "1"), "must not be a standard stream"),
    ((), ("--results-fd", "99"), "is not open"),
    ((), ("--results-fd", "3", "--results", str(results)), "usage: holbuild call"),
    ((), ("--results-fd", "3", *fleet), "only for local calls"),
    (
        ("--holdir", str(holdir)),
        ("--results", str(results), *fleet),
        "only for local calls",
    ),
):
    refused = subprocess.run(
        [binary, *driver_options, "call", "--request", str(request), *options],
        cwd=project,
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    assert refused.returncode != 0 and message in refused.stderr, refused

lease.unlink()
lease.mkdir()
try:
    with call(failed, "once") as child:
        check(child, "failed")
        assert "could not acquire lock" in frames()[-1][1]
finally:
    lease.rmdir()

if shutil.which("ss"):
    with call(failed, "partial") as child:
        solver_pid = root / "solver-pid"
        wait_until(
            lambda: solver_pid.exists() and bool(solver_pid.read_text()),
            child,
            root / "call.log",
        )
        child.send_signal(signal.SIGSTOP)
        try:
            assert os.WIFSTOPPED(os.waitpid(child.pid, os.WUNTRACED)[1])
            (root / "send-frame").touch()
            wait_until((root / "sending").exists, child, root / "call.log")
            # The parent cannot drain a frame larger than the socket's send buffer.
            solver = int(solver_pid.read_text(), 16)

            def frame_queued() -> bool:
                sockets = subprocess.check_output(["ss", "-xnpH"], text=True)
                return any(
                    f"pid={solver}," in line and int(line.split()[3]) > 0
                    for line in sockets.splitlines()
                )

            wait_until(frame_queued, child, root / "call.log")
            os.kill(solver, signal.SIGKILL)
        finally:
            child.send_signal(signal.SIGCONT)
        check(child, "failed", candidate)
else:
    print("call: skipping the partial-frame case because ss is unavailable")

data = put_blob(b"unchanged")
with call(failed, "write", f"data={data} data") as child:
    check(child, "completed", candidate)
assert (cache / "blobs" / data).read_bytes() == b"unchanged"

large = cache / "blobs" / put_blob(b"large")
large_option = f"read-only={large.name} large"


def read_large(*, linked: bool, tmpdir: str | None = None) -> None:
    with call(failed, "read", large_option, tmpdir=tmpdir) as child:
        assert wait_for_exit(child, timeout=30) == 0, frames()
    text, inode = frames()[-2][1].split()
    assert text == "large" and (int(inode) == large.stat().st_ino) == linked
    assert large.read_bytes() == b"large" and large.stat().st_mode & 0o777 == 0o444


# The first call checks a file that the caller put in the cache. Later ones link it.
read_large(linked=False)
read_large(linked=True)
large.chmod(0o644)
large.write_bytes(b"other")
with call(failed, "read", large_option) as child:
    check(child, "failed")
    assert "is corrupt" in frames()[-1][1]
put_blob(b"large")
read_large(linked=False)
with call(failed, "leave", large_option) as child:
    check(child, "failed", candidate)
    assert "solver left" in frames()[-1][1]

# A symlink in the cache names a file that belongs to the caller.
prepared = root / "prepared"
large.rename(prepared)
prepared.chmod(0o644)
large.symlink_to(prepared)
for _ in range(2):
    with call(failed, "read", large_option) as child:
        assert wait_for_exit(child, timeout=30) == 0, frames()
    assert frames()[-2][1].split()[0] == "large"
    assert large.is_symlink() and prepared.stat().st_mode & 0o777 == 0o644
put_blob(b"large")
read_large(linked=False)

tmpfs = Path("/dev/shm")
if os.access(tmpfs, os.W_OK) and tmpfs.stat().st_dev != cache.stat().st_dev:
    with TemporaryDirectory(prefix="call-files-", dir=tmpfs) as scratch:
        read_large(linked=True, tmpdir=scratch)
        evict = put_blob((root / "Evict.pmo").read_bytes())
        with call(failed, "once", f"module={evict} Evict.pmo", large_option, tmpdir=scratch) as child:
            check(child, "unavailable")
            assert frames()[-1][1] == "unavailable call file left the cache: large"

case_probe = root / "case-probe"
case_probe.touch()
case_alias = case_probe.with_name("CASE-PROBE").exists()
case_probe.unlink()
staging_trace = root / "staging.trace"
command = trace_command(staging_trace, "-e", "trace=open,openat") if linux else ()
with call(failed, "once", f"data={data} calltest.pmo", command_prefix=command) as child:
    if case_alias:
        check(child, "failed")
        assert json.loads(record.read_text())["local_hol_starts"] == 0
    else:
        check(child, "completed", candidate)
if linux:
    opens = staging_trace.read_text().splitlines()
    assert any(
        '/files/calltest.pmo"' in line and "O_CREAT" in line and "O_EXCL" in line
        for line in opens
    )

ready = generation(failed)
result_pipe = root / "results-pipe"
os.mkfifo(result_pipe)
with call(failed, "once", "wall=1", result_path=result_pipe) as child:
    assert wait_for_exit(child, timeout=5) != 0
    assert result_pipe.is_fifo()
    rejected = json.loads(Path(f"{result_pipe}.command.json").read_text())
    assert rejected["local_hol_starts"] == 0

request_pipe = root / "request-pipe"
os.mkfifo(request_pipe)
with subprocess.Popen(
    [binary, "call", "--request", str(request_pipe), "--results", str(results)],
    cwd=project,
    stdout=subprocess.DEVNULL,
    stderr=subprocess.DEVNULL,
) as child:
    assert wait_for_exit(child, timeout=5) != 0

point_state = ready.parent / next(
    row.removeprefix("state ")
    for row in ready.read_text().splitlines()
    if row.startswith("state ")
)
for path in (ready, point_state):
    saved = path.with_suffix(".saved")
    path.rename(saved)
    try:
        os.mkfifo(path)
        with call(failed, "once", "wall=1") as child:
            check(child, "unavailable", timeout=5)
            assert json.loads(record.read_text())["local_hol_starts"] == 0
    finally:
        path.unlink(missing_ok=True)
        saved.rename(path)

ready.unlink()
cold_cache = root / "cold-cache"
cold_cache.mkdir()
(cold_cache / "checkpoint-store").symlink_to(
    cache / "checkpoint-store", target_is_directory=True
)
with call(failed, "once", cache_dir=cold_cache, cwd=root) as child:
    check(child, "unavailable")
    assert json.loads(record.read_text())["local_hol_starts"] == 0

# Delay the real build at publication after its handle is visible.
save_log = root / "save.log"
with Path(f"{ready}.lock").open("a+") as lock:
    fcntl.lockf(lock, fcntl.LOCK_EX)
    saver = marked_build("FailTheory", save_log)
    try:
        wait_until(lambda: bool(handles("save.log", "failed")), saver, save_log)
        [saving] = handles("save.log", "failed")
        assert generation(saving) == ready, saving
        with call(saving, "once") as child:
            wait_for("invocation", child)
            until = monotonic() + 0.15
            while monotonic() < until:
                assert child.poll() is None and frames(partial=True) == [
                    ("invocation", "test")
                ]
                sleep(0.01)
            fcntl.lockf(lock, fcntl.LOCK_UN)
            check(child, "completed", candidate)
    finally:
        fcntl.lockf(lock, fcntl.LOCK_UN)
        assert saver.wait(timeout=30) != 0, save_log.read_text()
phases = json.loads(record.read_text())["client_phases"]
[waiting] = [phase for phase in phases if phase["name"] == "call-wait-save"]
assert waiting["ended_at_ms"] > waiting["started_at_ms"], waiting

if module_heaps:
    assert any(
        row.startswith("module ") and row.endswith(" " + theory_module.name)
        for row in ready.read_text().splitlines()
    ), ready.read_text()
    cache_alias = root / "cache-alias"
    cache_alias.symlink_to(cache, target_is_directory=True)
    with (theory_module.parent / "pin.lock").open("a+") as lock:
        fcntl.lockf(lock, fcntl.LOCK_EX)
        with call(failed, "once", "wall=1", cache_dir=cache_alias) as child:
            check(child, "limit")
            assert json.loads(record.read_text())["local_hol_starts"] == 0
    theory_module.unlink()
    with call(failed, "once", cwd=root) as child:
        check(child, "unavailable")
        assert json.loads(record.read_text())["local_hol_starts"] == 0
