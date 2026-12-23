import errno
import fcntl
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from collections.abc import Callable
from dataclasses import dataclass, replace
from pathlib import Path

from call_frames import point_fields, read_frames
from machine_plan import load_plan

binary, work, holdir = sys.argv[1], Path(sys.argv[2]), sys.argv[3]
cache = work / "cache"
project = Path.cwd()
session = work / "session"
cones = work / "cones"
source = Path("src/TargetScript.sml")
descriptor = work / "descriptor"
request = work / "request"
results = work / "results"
env = {name: value for name, value in os.environ.items() if name != "HOLBUILD_TEST_LATE_FILE"}
Frames = list[tuple[str, str]]
command = [binary, "run-theory", "--holdir", holdir, "--session-checkpoints", str(session),
           "--tool-cache-dir", str(work / "tool"), "--scratch-input", str(work / "scratch"),
           "--descriptor", str(descriptor)]


def sha256(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()


def put_blob(data: bytes) -> str:
    key = hashlib.sha256(data).hexdigest()
    path = cache / "blobs" / key
    path.parent.mkdir(exist_ok=True)
    path.write_bytes(data)
    return key


module = put_blob((work / "ProbeTest.pmo").read_bytes())


@dataclass(frozen=True)
class Run:
    """How one checked version of the script is run again."""

    text: str
    descriptor: str
    source: dict[str, str]
    warm: list[str]
    cold: list[str]
    points: list[str]
    passed: bool
    cached: bool


def run_theory(run_descriptor: str, *args: str, cwd: Path) -> subprocess.CompletedProcess[str]:
    descriptor.write_text(run_descriptor)
    return subprocess.run(
        [*command, *args], cwd=cwd, env=env, capture_output=True, text=True, timeout=60)


def events(result: subprocess.CompletedProcess[str]) -> list[dict]:
    return [json.loads(line) for line in result.stdout.splitlines()]


def planned(text: str, *flags: str) -> tuple[str, list[str]]:
    """The descriptor of a version of the script, and the options its cold run needs."""
    source.write_text(text)
    table, loads = work / "plan-deps", work / "loads"
    plan = load_plan(subprocess.check_output(
        [binary, "plan", "--json", *flags, "--plan-deps-out", str(table), "--load-index-out", str(loads), "TargetTheory"],
        env=env))
    node = next(node for node in plan["nodes"] if node["target"])
    return node["descriptor"], [
        "--cone-index-dir", str(cones), "--plan-deps-key", plan["plan_deps_key"],
        "--plan-deps", str(table), "--load-index", str(loads)]


def check(text: str, *flags: str) -> Run:
    node_descriptor, cold = planned(text, *flags)
    done = run_theory(node_descriptor, *flags, "--event-fd", "1", "--write-cone-index", str(cones), cwd=project)
    seen = events(done)
    assert {"verdict", "cone_index"} <= {event["type"] for event in seen}, done
    verdict, = [event for event in seen if event["type"] == "verdict"]
    receipt, = [event for event in seen if event["type"] == "cone_index"]
    return Run(
        text=text,
        descriptor=node_descriptor,
        source=verdict["proof_source"],
        warm=["--cone-index-dir", str(cones), "--deps-output-key", receipt["deps_output_key"]],
        cold=cold,
        points=verdict["probe_points"],
        passed=verdict["ok"],
        cached=verdict["hol_start_ms"] is None,
    )


def before(run: Run, *names: str) -> list[str]:
    return [f"location=before {run.text.encode().index(f'Theorem {name}:'.encode())}" for name in names]


def write_request(run: Run, *lines: str, arguments: str = "", entry: str = "ProbeTest.entry") -> None:
    fields = [line for line in lines if not line.startswith("identity ")]
    identity = dict(run.source) | dict(line.split()[1].split("=") for line in lines if line.startswith("identity "))
    request.write_text("\n".join([
        "holbuild-call-request-v1", f"file={identity['file']}", f"deps={identity['deps']}",
        f"checked-file={identity['file']}", f"checked-deps={identity['deps']}",
        f"entry={entry}", f"arguments={put_blob(arguments.encode())}", f"module={module} ProbeTest.pmo",
        "invocation=test", *fields, ""]))


def call(run: Run, where: str, status: str, *,
         driver_flags: tuple[str, ...] = (),
         after_start: Callable[[subprocess.Popen[str]], None] | None = None) -> Frames:
    """The frames between the invocation and the status, which starts with STATUS."""
    root = work / where
    (root / source).write_text(run.text)
    with results.open("wb") as stream:
        fd = stream.fileno()
        descriptor.write_text(run.descriptor)
        argv = [binary, *driver_flags, *command[1:], *(run.warm if where == "warm" else run.cold),
                "--call", str(request), "--results-fd", str(fd)]
        with subprocess.Popen(argv, cwd=root, env=env, pass_fds=(fd,), stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True) as child:
            try:
                if after_start is not None:
                    after_start(child)
                stdout, stderr = child.communicate(timeout=60)
            finally:
                if child.poll() is None:
                    child.terminate()
                    child.wait(timeout=10)
        done = subprocess.CompletedProcess(argv, child.returncode, stdout, stderr)
    with results.open("rb") as stream:
        frames = read_frames(stream)
    assert [frames[0], frames[-2][0], frames[-1][0]] == [("invocation", "test"), "status", "phases"], (frames, done)
    assert frames[-2][1].startswith(status), (frames, done)
    assert done.returncode == (0 if status == "completed" else 1) and not done.stdout, done
    return frames[1:-2]


def records(frames: Frames) -> list[str]:
    assert all(tag in ("candidate", "replay-us") for tag, _ in frames), frames
    return [text for tag, text in frames if tag == "candidate"]


def phases() -> set[str]:
    with results.open("rb") as stream:
        return {phase["name"] for phase in json.loads(read_frames(stream)[-1][1])}


def states() -> set[Path]:
    return {path for path in session.rglob("*") if path.is_file() and path.suffix in (".gen", ".save")}


# A warm run has only the script. A cold run restores the dependencies itself.
for where in ("warm", "cold"):
    (work / where / "src").mkdir(parents=True)
library = work / "cold/src/ReplayLib.sml"
shutil.copyfile("src/ReplayLib.sml", library)
(work / "tool").mkdir()
(work / "scratch").touch()

marked = "--probes-may-follow"
original = source.read_text()
seed = check(original, marked)
assert seed.passed and len(seed.points) == 2, seed
hole = point_fields(seed.points[1])
assert seed.source == {"file": hole["file"], "deps": hole["deps"]}, seed
again = check(original, marked)
assert again.cached and not seed.cached and again.source == seed.source, again

# At a hole, and before declarations: with a statement, and two in one replay.
kept = states()
at_hole = " ".join(["location=hole", hole["decl_start"], hole["path"], hole["span"], hole["visit"]])
statement = f"statement={put_blob(b'T ==> T')}"
for where in ("warm", "cold"):
    write_request(seed, at_hole)
    assert records(call(seed, where, "completed")) == ["T ∧ (F ∨ T) | F ∨ T"]
    write_request(seed, *before(seed, "second"), statement)
    assert records(call(seed, where, "completed")) == ["T ⇒ T | T ⇒ T"]
    assert "call-replay-context" in phases()
    write_request(seed, *before(seed, "first", "third"))
    assert records(call(seed, where, "completed")) == ["T | ", "T | "]
    # The last replay passed two holes. It kept no state of them.
    assert states() == kept

# The caller's own errors are final, whatever the run could restore.
write_request(seed, *before(seed, "second"), f"statement={put_blob(b'T /' + b'\\')}")
call(seed, "warm", "failed")
write_request(seed, *before(seed, "second"), entry="ProbeTest.missing")
call(seed, "warm", "failed")
write_request(seed, *before(seed, "second"), arguments="fail")
assert records(call(seed, "warm", 'failed Fail "the solver failed"')) == ["T | "]
write_request(seed, *before(seed, "first"), "wall=3")
env["HOLBUILD_TEST_REPLAY_SLEEP"] = "1"
call(seed, "warm", "limit")
del env["HOLBUILD_TEST_REPLAY_SLEEP"]
for field in ("file", "deps"):
    write_request(seed, *before(seed, "second"), f"identity {field}={'0' * 64}")
    assert call(seed, "warm", "stale") == []

# HOL failing on the way may need the dependency files: only a warm run says so.
late = work / "late"
env["HOLBUILD_TEST_LATE_FILE"] = str(late)
write_request(seed, *before(seed, "third"))
assert call(seed, "warm", "fallback replay ") == []
assert records(call(seed, "cold", "failed")) == []
late.touch()
assert records(call(seed, "cold", "completed")) == ["T | "]
del env["HOLBUILD_TEST_LATE_FILE"]

# After a fallback the next check still starts from the kept states.
edited = original.replace("Theorem third: T\n", "Theorem third: T /\\ T\n")
edited_descriptor, _ = planned(edited, marked)
(work / "warm" / source).write_text(edited)
resumed = events(run_theory(edited_descriptor, *seed.warm, "--event-fd", "1", "--edit-base-sha", sha256(original),
                            cwd=work / "warm"))
verdict, = [event for event in resumed if event["type"] == "verdict"]
assert verdict["ok"] and verdict["resume_kind"] == "context", resumed
assert verdict["proof_source"] == {"file": sha256(edited), "deps": seed.source["deps"]}, resumed

# A proof that fails on the way refuses the place, unless the caller takes placeholders.
broken = check(original.replace("T /\\ (F \\/ T)\nProof\n  conj_tac", "T /\\ (F \\/ T)\nProof\n  NO_TAC"), marked)
assert not broken.passed and broken.source["file"] == sha256(broken.text), broken
for where in ("warm", "cold"):
    write_request(broken, *before(broken, "third"))
    assert [text for tag, text in call(broken, where, "refused second") if tag != "replay-us"] == ["second"]
    write_request(broken, *before(broken, "third"), "placeholders=true")
    assert records(call(broken, where, "completed")) == ["T | "]

# A library that only the first solver misses says nothing about the script.
write_request(seed, *before(seed, "first", "third"), arguments="load")
assert records(call(seed, "warm", "completed")) == ["T | ", "T | "]

# A script that handles a missing library may do without one that only a warm run lacks.
handled = check(original.replace(
    "Theorem third:",
    'val find = load;\nval _ = find ("noSuch" ^ "Lib") handle _ => ();\n\nTheorem third:'), marked)
write_request(handled, *before(handled, "third"))
assert call(handled, "warm", "fallback replay ") == []
assert records(call(handled, "cold", "completed")) == ["T | "]
write_request(handled, *before(handled, "first", "third"))
assert records(call(handled, "warm", "failed ")) == ["T | "]

# Only a run that keeps proof points names the source they belong to.
plain = check(original)
assert plain.passed and plain.source is None and plain.points == [], plain

# Requests that don't belong to a call fail before anything runs.
write_request(seed, *before(seed, "second"))
for extra in (["--control-fd", "0"], ["--first-changed-byte", "1"], ["--edit-base-sha", "0" * 64], ["--force=theory"],
              ["--write-cone-index"]):
    refused = run_theory(seed.descriptor, *seed.cold, *extra, "--call", str(request), "--results-fd", "3", cwd=work / "cold")
    assert refused.returncode == 4 and extra[0].split("=")[0] in refused.stderr, refused
for args in ([*seed.warm, "--call", str(request)], ["--call", str(request), "--results-fd", "3"]):
    assert run_theory(seed.descriptor, *args, cwd=work / "warm").returncode == 4, args
refused = run_theory(plain.descriptor, *plain.warm, "--call", str(request), "--results-fd", "3", cwd=work / "warm")
assert refused.returncode == 4 and "--probes-may-follow" in refused.stderr, refused

# What a warm run lacks, it says. A cold run has nothing to fall back to.
lost = replace(seed, warm=[*seed.warm[:-1], "0" * 64], cold=[
    "0" * 64 if value == seed.cold[seed.cold.index("--plan-deps-key") + 1] else value for value in seed.cold])
call(lost, "warm", "fallback cone ")
call(lost, "cold", "failed ")
moved = [path for path in session.rglob("*") if path.is_file() and b"\nparent Parent " in path.read_bytes()]
assert moved
for path in moved:
    path.write_bytes(re.sub(rb"(?m)^parent Parent [0-9a-f]+$", b"parent Parent " + b"0" * 40, path.read_bytes()))
# States that name another parent aren't used.
assert records(call(seed, "warm", "completed")) == ["T | "]
assert "call-replay-context" not in phases() and "call-replay-deps" in phases()
# The dependency heap doesn't list its parents. The HOL that starts from it does.
write_request(seed, *before(seed, "second"))
parent_index, = cones.rglob("parents/Parent")
parent_hash = parent_index.read_text()
parent_index.write_text("0" * 40)
assert call(seed, "warm", "fallback cone ") == [] and "call-replay-deps" in phases()
parent_index.write_text(parent_hash)
for store in (session, cache):
    shutil.rmtree(store / "checkpoint-store", ignore_errors=True)
call(seed, "warm", "fallback state ")
assert records(call(seed, "cold", "completed")) == ["T | "]

# Check the declared library again after admission and before accepting a replay.
guarded = check(original.replace("Ancestors Parent\n", "Ancestors Parent\nLibs ReplayLib\n"), marked)
assert guarded.passed, guarded
library_bytes = library.read_bytes()


def wait_for(child: subprocess.Popen[str], ready: Callable[[], bool]) -> None:
    deadline = time.monotonic() + 20
    while child.poll() is None and time.monotonic() < deadline:
        if ready():
            return
        time.sleep(0.01)
    raise AssertionError(f"call did not reach its barrier (status {child.poll()})")


memory = work / "call-memory"
memory.mkdir()
(memory / "memory.max").write_text(str(8 * 1024**3))
current = memory / "memory.current"
current.write_text(str(15 * 1024**3 // 2))
waiters = work / "call-waiters"
waiters.mkdir()
preparing = work / "call-preparation.lock"
loaded_library = work / "call-library-loaded"
admission_env = {
    "HOLBUILD_TEST_CGROUP": str(memory),
    "HOLBUILD_REMOTE_PREPARATION_RUNNING_LOCK": str(preparing),
    "HOLBUILD_REMOTE_PREPARATION_WAITER_DIR": str(waiters),
    "HOLBUILD_TEST_CALL_LIBRARY_LOADED": str(loaded_library),
}


def edit_while_waiting(child: subprocess.Popen[str]) -> None:
    wait_for(child, lambda: next(waiters.glob("preparation-wait-*"), None) is not None)
    library.write_bytes(library_bytes + b"\n(* changed during admission *)\n")
    current.write_text("0")


write_request(guarded, *before(guarded, "first"))
env.update(admission_env)
try:
    with preparing.open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        assert call(guarded, "cold", "failed declared source or input changed", after_start=edit_while_waiting,
                    driver_flags=("--cooperate-dir", str(work / "call-cooperate"),
                                  "--machine-max-mem", "8192", "--child-charge", "1024")) == []
    assert not loaded_library.exists()
finally:
    library.write_bytes(library_bytes)
    for name in admission_env:
        del env[name]

replay_fifo = work / "replay-input"
os.mkfifo(replay_fifo)


def edit_before_acceptance(child: subprocess.Popen[str]) -> None:
    def release_when_reading() -> bool:
        try:
            writer = os.open(replay_fifo, os.O_WRONLY | os.O_NONBLOCK)
        except OSError as error:
            if error.errno == errno.ENXIO:
                return False
            raise
        try:
            library.write_bytes(library_bytes + b"\n(* changed during replay *)\n")
        finally:
            os.close(writer)
        return True

    wait_for(child, release_when_reading)


env["HOLBUILD_TEST_LATE_FILE"] = str(replay_fifo)
write_request(guarded, *before(guarded, "third"))
try:
    assert records(call(guarded, "cold", "failed declared source or input changed",
                        after_start=edit_before_acceptance)) == []
finally:
    library.write_bytes(library_bytes)
    del env["HOLBUILD_TEST_LATE_FILE"]
assert records(call(guarded, "cold", "completed")) == ["T | "]
