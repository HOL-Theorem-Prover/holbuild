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
from contextlib import ExitStack
from dataclasses import dataclass, replace
from pathlib import Path
from typing import BinaryIO

from call_frames import iter_frames, point_fields, read_frames
from machine_plan import load_plan

binary, work, holdir = sys.argv[1], Path(sys.argv[2]), sys.argv[3]
cache = work / "cache"
project = Path.cwd()
cones = work / "cones"
descriptor = work / "descriptor"
request = work / "request"
results = work / "results"
env = {name: value for name, value in os.environ.items() if name != "HOLBUILD_TEST_LATE_FILE"}
Frames = list[tuple[str, str]]
tools = ("--tool-cache-dir", str(work / "tool"), "--scratch-input", str(work / "scratch"))


@dataclass(frozen=True)
class Script:
    """A script, the inputs its runs get, and the directory that keeps their states."""

    theory: str
    inputs: tuple[str, ...]
    session: Path

    @property
    def path(self) -> Path:
        return Path(f"src/{self.theory}Script.sml")

    @property
    def command(self) -> list[str]:
        return [binary, "run-theory", "--holdir", holdir, "--session-checkpoints", str(self.session), *self.inputs,
                "--descriptor", str(descriptor)]


target = Script("Target", tools, work / "session")
source, session = target.path, target.session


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

    script: Script
    text: str
    descriptor: str
    source: dict[str, str]
    warm: list[str]
    cold: list[str]
    points: list[str]
    passed: bool
    cached: bool


def run_theory(run_descriptor: str, *args: str, cwd: Path, script: Script = target) -> subprocess.CompletedProcess[str]:
    descriptor.write_text(run_descriptor)
    return subprocess.run(
        [*script.command, *args], cwd=cwd, env=env, capture_output=True, text=True, timeout=60)


def events(result: subprocess.CompletedProcess[str]) -> list[dict]:
    return [json.loads(line) for line in result.stdout.splitlines()]


def planned(text: str, *flags: str, script: Script = target) -> tuple[str, list[str]]:
    """The descriptor of a version of the script, and the options its cold run needs."""
    script.path.write_text(text)
    table, loads = work / "plan-deps", work / "loads"
    plan = load_plan(subprocess.check_output(
        [binary, "plan", "--json", *flags, "--plan-deps-out", str(table), "--load-index-out", str(loads), f"{script.theory}Theory"],
        env=env))
    node = next(node for node in plan["nodes"] if node["target"])
    return node["descriptor"], [
        "--cone-index-dir", str(cones), "--plan-deps-key", plan["plan_deps_key"],
        "--plan-deps", str(table), "--load-index", str(loads)]


def check(text: str, *flags: str, script: Script = target) -> Run:
    node_descriptor, cold = planned(text, *flags, script=script)
    done = run_theory(node_descriptor, *flags, "--event-fd", "1", "--write-cone-index", str(cones), cwd=project,
                      script=script)
    seen = events(done)
    assert {"verdict", "cone_index"} <= {event["type"] for event in seen}, done
    verdict, = [event for event in seen if event["type"] == "verdict"]
    receipt, = [event for event in seen if event["type"] == "cone_index"]
    return Run(
        script=script,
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


def call_command(run: Run, where: str, fd: int) -> list[str]:
    (work / where / run.script.path).write_text(run.text)
    descriptor.write_text(run.descriptor)
    return [*run.script.command, *(run.warm if where == "warm" else run.cold), "--call", str(request), "--results-fd", str(fd)]


def answer(frames: Frames, status: str) -> Frames:
    """The frames between the invocation and the status, which starts with STATUS. Only states saved for later follow it."""
    tags = [tag for tag, _ in frames]
    end = tags.index("status")
    assert frames[0] == ("invocation", "test") and frames[end][1].startswith(status), frames
    assert tags[end + 1:] == ["phases", *["saved"] * (len(tags) - end - 2)], frames
    return frames[1:end]


def write_results(command: Callable[[int], list[str]], cwd: Path, status: str, later: bytes = b"") -> Frames:
    """The answer of a command that writes to a file with LATER after its write position.

    LATER is one repeated byte that ends no frame. The file must keep what the frames don't overwrite.
    """
    results.write_bytes(later)
    with results.open("r+b") as stream:
        fd = stream.fileno()
        done = subprocess.run(command(fd), cwd=cwd, env=env, pass_fds=(fd,), capture_output=True, text=True, timeout=60)
    assert done.returncode == (0 if status == "completed" else 1) and not done.stdout, done
    if later:
        written = results.read_bytes()
        frames = written.rstrip(later[:1])
        assert len(written) == len(later) and later.endswith(written[len(frames):]), written
        results.write_bytes(frames)
    return answer(frames_written(), status)


def call(run: Run, where: str, status: str, later: bytes = b"") -> Frames:
    return write_results(lambda fd: call_command(run, where, fd), work / where, status, later)


def frames_written() -> Frames:
    with results.open("rb") as stream:
        return read_frames(stream)


def saved() -> list[str]:
    return [text for tag, text in frames_written() if tag == "saved"]


def records(frames: Frames) -> list[str]:
    assert all(tag in ("candidate", "replay-us", "place") for tag, _ in frames), frames
    return [text for tag, text in frames if tag == "candidate"]


def place(frames: Frames) -> dict[str, str]:
    """Where a call at a step or hole stopped."""
    line, = [text for tag, text in frames if tag == "place"]
    return point_fields(line)


def phases() -> set[str]:
    return {phase["name"] for tag, text in frames_written() if tag == "phases" for phase in json.loads(text)}


def states(directory: Path = session) -> set[Path]:
    return {path for path in directory.rglob("*") if path.is_file() and path.suffix in (".gen", ".save")}


# A warm run has only the script. A cold run restores the dependencies itself.
for where in ("warm", "cold"):
    (work / where / "src").mkdir(parents=True)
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

# Before a declaration of a script with no such inputs, the call answers and then saves
# the state. A later call opens it without a replay.
plain_script = Script("Plain", (), work / "plain-session")
plain = check(plain_script.path.read_text(), marked, script=plain_script)


def reopen(point: str, status: str = "completed", later: bytes = b"") -> Frames:
    fields = point_fields(point)
    request.write_text("\n".join([
        "holbuild-call-request-v1", f"handle={point}", f"file={fields['file']}", f"deps={fields['deps']}",
        "entry=ProbeTest.entry", f"arguments={put_blob(b'')}", f"module={module} ProbeTest.pmo", "invocation=test", ""]))
    return write_results(
        lambda fd: [binary, "--holdir", holdir, "call", "--request", str(request), "--results-fd", str(fd),
                    "--session-checkpoints", str(plain_script.session)],
        work, status, later)


for where in ("warm", "cold"):
    write_request(plain, *before(plain, "second"), statement)
    assert records(call(plain, where, "completed")) == ["T ⇒ T | T ⇒ T"]
    point, = saved()
    # A pipe on macOS takes no more than this whole.
    saved_size = len(f"saved {len(point)}\n{point}")
    assert saved_size <= 512, point
    assert point_fields(point)["kind"] == "before" and plain.source.items() <= point_fields(point).items(), point
    assert reopen(point) == [("candidate", "T ⇒ T | T ⇒ T")]
    write_request(plain, *before(plain, "first", "second"))
    assert records(call(plain, where, "completed")) == ["T | ", "T | "]
    assert [f"location=before {point_fields(point)['decl_start']}" for point in saved()] == before(plain, "first", "second")
    for point in saved():
        assert reopen(point) == [("candidate", "T | ")]


def step(run: Run, theorem: str, tactic: str, visit: int = 1) -> str:
    """Names a run of a tactic by its bytes in the proof."""
    text = run.text.encode()
    declaration = text.index(f"Theorem {theorem}:".encode())
    start = text.index(tactic.encode(), declaration) - (text.index(b"Proof", declaration) + len(b"Proof\n  "))
    return f"location=step {declaration} - {start}-{start + len(tactic)} {visit}"


# So does a call at a step or a hole, which also tells where it stopped. Later holes don't change that.
first_gap, nested_gap, _ = map(point_fields, plain.points)
gap = f"location=hole {first_gap['decl_start']} {first_gap['path']} {first_gap['span']} 1"
inner = f"location=hole {nested_gap['decl_start']} - {nested_gap['span']} 1"
whole = "T ∧ (T ⇒ T ∨ F) ∧ (F ∨ T)"
gap_result = f"{whole} | T,-T ⇒ T ∨ F,-F ∨ T"
for where in ("warm", "cold"):
    kept_points = set()
    for location, path, kind, goal in (
        (gap, first_gap["path"], "hole", gap_result),
        (inner, nested_gap["path"], "hole", f"{whole} | T ∨ F,-F ∨ T"),
        (step(plain, "gaps", "rpt conj_tac"), None, "step", f"{whole} | {whole}"),
        (step(plain, "second", "simp[]"), None, "step", "T ∨ F | T ∨ F"),
    ):
        write_request(plain, location)
        frames = call(plain, where, "completed")
        result, = records(frames)
        reached = place(frames)
        assert result == goal, result
        assert (reached["kind"], reached["visit"], reached["state"]) == (kind, "1", "none"), reached
        assert path in (None, reached["path"]) and plain.source.items() <= reached.items(), reached
        point, = saved()
        assert point_fields(point)["kind"] == "before", point
        kept_points.add(point_fields(point)["point"])
        assert reopen(point) == [("candidate", result)]
    assert len(kept_points) == 4, kept_points

# The line of the place is a handle without a state, so it names the place too.
for location, goal, each in (
    (gap, gap_result, None),
    (step(plain, "gaps", "strip_tac"), f"{whole} | T ⇒ T ∨ F", None),
    (step(plain, "list_step", "ALLGOALS (ACCEPT_TAC TRUTH)"), "T ∧ T | T,T", None),
    (step(plain, "each_goal", "ACCEPT_TAC TRUTH", 2), "T ∧ (T ⇒ T) | T ⇒ T", "2"),
):
    write_request(plain, location)
    frames = call(plain, "warm", "completed")
    assert records(frames) == [goal], frames
    line, = [text for tag, text in frames if tag == "place"]
    assert point_fields(line).get("each") == each, line
    write_request(plain, f"handle={line}")
    again = call(plain, "warm", "completed")
    assert records(again) == [goal] and place(again) == point_fields(line) and len(saved()) == 1, (line, again)

# The points a check reports say how many goals the `each:` steps around them ran over.
split = check(plain.text + "\nTheorem split: T /\\ T\nProof\n  CONJ_TAC >> (TRY NO_TAC >> cheat)\nQED\n", marked,
              script=replace(plain_script, session=work / "each-session"))
assert [point_fields(point).get("each") for point in split.points] == [None, None, None, "2", "2"], split.points

# A proof resumed inside an `each:` still counts the goals it has behind it, but a tactic that
# can't be built there ran over none.
once = work / "each-once"
failing = plain.text + f'''
fun fail_on_1_once (g as (_, tm)) =
  if aconv tm ``1 = 1`` andalso not (OS.FileSys.access ("{once}", [])) then
    (TextIO.closeOut (TextIO.openOut "{once}"); raise Fail "seed failure")
  else ALL_TAC g;

Theorem resumed: (1 = 1 /\\ 2 = 2) /\\ (3 = 3 /\\ 4 = 4)
Proof
  CONJ_TAC >> (CONJ_TAC >> fail_on_1_once >> cheat >> TRY ALL_TAC)
QED
'''
unbuilt = failing.replace(">> cheat >>", ">> ((raise Fail \"unbuilt\") : tactic) >>")
for name, edited, counted in (("unbuilt", unbuilt, ("failed", None)), ("same", failing, ("hole", "2"))):
    once.unlink(missing_ok=True)
    resumed_script = replace(plain_script, session=work / f"{name}-session")
    stopped = check(failing, marked, script=resumed_script)
    assert not stopped.passed, stopped
    edited_descriptor, _ = planned(edited, marked, script=resumed_script)
    done = run_theory(edited_descriptor, marked, "--event-fd", "1", "--edit-base-sha", sha256(failing),
                      cwd=project, script=resumed_script)
    verdict, = [event for event in events(done) if event["type"] == "verdict"]
    assert verdict["resume_kind"] == "failed_prefix", verdict
    log = (project / ".holbuild/logs/current/run-theory-call/PlainTheory/build.log").read_text()
    assert set(re.findall(r" holrewoundn=(\d+)", log)) == {"0"}, log
    by_path = {fields["path"]: fields for fields in map(point_fields, verdict["probe_points"])}
    reached = by_path["step:1/each:0/step:2"]
    assert (reached["kind"], reached.get("each")) == counted, by_path

# A place the proof doesn't get to has no line and no state.
write_request(plain, gap.removesuffix("1") + "2")
assert [tag for tag, _ in call(plain, "warm", "unavailable")] == ["replay-us"] and saved() == []

# Nothing is kept after skipped proofs, in a directory that no check has used or only one of
# another version, or when this run or the one that left the states had inputs of its own.
older = check(plain.text + "\n(* an older version *)\n", marked, script=replace(plain_script, session=work / "older-session"))
tooled_script = replace(plain_script, inputs=tools, session=work / "tooled-session")
tooled = check(plain.text + "\n(* checked with a tool cache *)\n", marked, script=tooled_script)
fresh = replace(plain, script=replace(plain_script, session=work / "fresh-session"))
for run, where, options in (
    (plain, "warm", ["placeholders=true"]),
    (fresh, "cold", []),
    (replace(plain, script=older.script), "cold", []),
    (tooled, "warm", []),
    (replace(tooled, script=replace(tooled_script, inputs=())), "cold", []),
):
    declaration, = before(run, "second")
    in_proof = [] if options else [(step(run, "second", "simp[]"), "T ∨ F | T ∨ F")]
    for location, result in ((declaration, "T | "), *in_proof):
        kept = states(run.script.session)
        write_request(run, location, *options)
        assert records(call(run, where, "completed")) == [result]
        assert saved() == [] and {path for path in states(run.script.session) - kept if path.suffix == ".gen"} == set()


def fill_pipe(stream: BinaryIO, room: int) -> bytes:
    """Leaves ROOM bytes in the empty pipe of STREAM, and returns what fills the rest."""
    filler = b"x" * (fcntl.fcntl(stream, fcntl.F_SETPIPE_SZ, 4096) - room)
    Path(f"/proc/self/fd/{stream.fileno()}").write_bytes(filler)
    return filler


def spoil_save(run: Run, where: str, spoil: Callable[[Path, Path], None],
               stall: Callable[[BinaryIO], bytes] | None = None, wall: int | None = None) -> tuple[Frames, bool]:
    """The frames of a call whose state is spoiled before it is published, and whether the call outlived its answer.

    With `stall`, only that reads after the answer, until the call has ended. Only what it returns may follow then.
    With `wall`, the solver runs to that limit.
    """
    scratch, resume = work / "spoiled", work / "resume"
    scratch.mkdir()
    write_request(run, where, *([f"wall={wall}"] if wall else []), arguments=f"await {resume}")
    reader, writer = os.pipe()
    # A failure here closes the results first, so that the call ends.
    with subprocess.Popen(
            call_command(run, "warm", writer), cwd=work / "warm", env=env | {"TMPDIR": str(scratch)},
            pass_fds=(writer,), stderr=subprocess.DEVNULL) as process, open(reader, "rb") as stream:
        os.close(writer)
        incoming = iter_frames(stream)
        frames, outlived, unread = [], False, b""
        for frame in incoming:
            frames.append(frame)
            if frame[0] == "candidate":
                until = time.monotonic() + 30
                while not (tickets := list(scratch.glob("holbuild-*/call-*/launch-*/before-0"))):
                    assert time.monotonic() < until, "the state was not written"
                    time.sleep(0.01)
                point = point_fields(tickets[0].read_text().splitlines()[1])
                name = f"{point['point']}.{point['gen']}"
                saves = list(scratch.rglob(f"{name}.save"))
                assert len(saves) == 1, saves
                spoil(saves[0], run.script.session / "checkpoint-store" / point["family"] / f"{name}.gen.lock")
                if not wall:
                    resume.touch()
            elif frame[0] == "phases":
                outlived = process.poll() is None
                if stall:
                    unread = stall(stream)
                    break
        assert process.wait(30) == (1 if wall else 0) and stream.read() == unread
    resume.unlink(missing_ok=True)
    shutil.rmtree(scratch)
    return frames, outlived


# A state that can't be published, or not in time, leaves the answer alone.
with ExitStack() as locks:
    def hold_lock(_: Path, lock: Path) -> None:
        fcntl.lockf(locks.enter_context(lock.open("a")), fcntl.LOCK_EX)

    second, = before(plain, "second")
    for where, result in ((second, "T | "), (gap, gap_result)):
        for spoil in (lambda save, _: save.unlink(), hold_lock):
            frames, outlived = spoil_save(plain, where, spoil)
            assert records(answer(frames, "completed")) == [result] and frames[-1][0] == "phases", frames
        assert outlived, "the answer waited for the state"
    # A solver that runs out of time has a place too.
    frames, _ = spoil_save(plain, gap, hold_lock, wall=10)
    assert place(answer(frames, "limit"))["path"] == first_gap["path"]

    # The call ends though nobody reads the frame of the state it has saved. The pipe has room for all but
    # one byte of the frame, and gets no part of it.
    def fill_results(stream: BinaryIO) -> bytes:
        filler = fill_pipe(stream, saved_size - 1)
        locks.close()
        return filler

    def state_saved() -> bool:
        return any(path.suffix == ".gen" for path in states(plain_script.session) - kept)

    # At the `wall` limit the frame doesn't wait for a reader that comes back a little later.
    def read_late(stream: BinaryIO) -> bytes:
        filler = fill_results(stream)
        until = time.monotonic() + 30
        while not state_saved():
            assert time.monotonic() < until, "no state was saved"
            time.sleep(0.01)
        time.sleep(1)
        assert stream.read(len(filler)) == filler
        return b""

    if sys.platform == "linux":
        kept = states(plain_script.session)
        spoil_save(plain, second, hold_lock, fill_results)
        assert state_saved(), "no state was saved"
        kept = states(plain_script.session)
        frames, _ = spoil_save(plain, second, hold_lock, read_late, wall=10)
        assert records(answer(frames, "limit")) == ["T | "]

if sys.platform == "linux":
    # A file keeps no part of a frame that the disk has no more room for.
    write_request(plain, *before(plain, "second"))
    env |= {"LD_PRELOAD": str(work / "call-io-faults.so"), "HOLBUILD_TEST_CALL_SHORT_WRITE": "saved"}
    assert records(call(plain, "warm", "completed")) == ["T | "] and saved() == []
    # With text after the write position, a file gets no state's frame, and a failed frame doesn't cut the text off.
    later = b"x" * 65536
    assert records(call(plain, "warm", "completed", later)) == ["T | "] and saved() == []
    env["HOLBUILD_TEST_CALL_SHORT_WRITE"] = "candidate"
    assert reopen(point, "failed", later) == []
    del env["LD_PRELOAD"], env["HOLBUILD_TEST_CALL_SHORT_WRITE"]

    # `holbuild call` waits with the status for a reader that is late, but not with the state.
    late_reader = replace(plain, text=plain.text + "\n(* built for a call *)\n")
    plain_script.path.write_text(late_reader.text)
    command_record, resume = work / "build.json", work / "resume"
    subprocess.run(["sh", "-c", 'export HOLBUILD_COMMAND_RECORD_PID=$$; exec "$@"', "build",
                    env.get("REAL_HOLBUILD_BIN", binary), "build", marked, "PlainTheory"],
                   cwd=project, check=True, capture_output=True, timeout=60,
                   env=env | {"HOLBUILD_COMMAND_RECORD": str(command_record)})
    row, = json.loads(command_record.read_text())["local_actions"]
    built = row["action"]
    write_request(replace(late_reader, source=built["proof_source"]), *before(late_reader, "second"),
                  f"action={built['input_key']}", f"attempt={built['proof_lease']}",
                  arguments=f"await {resume}")
    reader, writer = os.pipe()
    warnings = work / "warnings"
    with warnings.open("w") as stderr, \
            subprocess.Popen([binary, "--holdir", holdir, "call", "--request", str(request), "--results-fd", str(writer)],
                             cwd=project, env=env, pass_fds=(writer,), stderr=stderr) as process, \
            open(reader, "rb") as stream:
        os.close(writer)
        incoming = iter_frames(stream)
        while next(incoming)[0] != "candidate":
            pass
        filler = fill_pipe(stream, saved_size)
        resume.touch()
        until = time.monotonic() + 30
        while "could not keep a before-declaration state" not in warnings.read_text():
            assert time.monotonic() < until, "the call still waits with the state"
            time.sleep(0.01)
        assert stream.read(len(filler)) == filler
        assert [tag for tag, _ in incoming] == ["replay-us", "status", "phases"] and process.wait(30) == 0
    resume.unlink()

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
modules = work / "modules"
modules.touch()
subprocess.run([binary, "--holdir", holdir, "write-modules", "--list", str(modules), "--event-fd", "1"],
               cwd=project, env=env, capture_output=True, check=True, timeout=60)
# A HOL directory reached by a link has a store of its own, so the build above may have written another one.
runtime = max((cache / "theory-modules").glob("*/proof-runtime-*.module"), key=lambda path: path.stat().st_mtime, default=None)
assert runtime or os.environ.get("HOLBUILD_TEST_REQUIRE_THEORY_MODULES") != "1"
for where in ("warm", "cold"):
    write_request(broken, *before(broken, "third"))
    assert [text for tag, text in call(broken, where, "refused second") if tag != "replay-us"] == ["second"]
    write_request(broken, *before(broken, "third"), "placeholders=true")
    assert records(call(broken, where, "completed")) == ["T | "]
    if runtime:
        # That replay starts from the dependencies, and doesn't compile the proof runtime.
        write_request(broken, *before(broken, "third"), "placeholders=true", arguments=str(runtime))
        assert records(call(broken, where, "completed")) == ["T |  | true"]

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
unmarked = check(original)
assert unmarked.passed and unmarked.source is None and unmarked.points == [], unmarked

# Requests that don't belong to a call fail before anything runs.
write_request(seed, *before(seed, "second"))
for extra in (["--control-fd", "0"], ["--first-changed-byte", "1"], ["--edit-base-sha", "0" * 64], ["--force=theory"],
              ["--write-cone-index"]):
    refused = run_theory(seed.descriptor, *seed.cold, *extra, "--call", str(request), "--results-fd", "3", cwd=work / "cold")
    assert refused.returncode == 4 and extra[0].split("=")[0] in refused.stderr, refused
for args in ([*seed.warm, "--call", str(request)], ["--call", str(request), "--results-fd", "3"]):
    assert run_theory(seed.descriptor, *args, cwd=work / "warm").returncode == 4, args
refused = run_theory(unmarked.descriptor, *unmarked.warm, "--call", str(request), "--results-fd", "3", cwd=work / "warm")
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
