import dataclasses
import hashlib
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
from types import SimpleNamespace

binary, tmp_arg, toolchain_exact = sys.argv[1:]
tmp = Path(tmp_arg)
cache = Path(os.environ["HOLBUILD_CACHE"])
context = Path(".holbuild/run-output/HOL/boolTheory")
script = [
    "--script", "run.sml", "--support", "support.txt", "--load", "boolLib",
    "--stage", "hol:list", "--output", "result",
]
streams = ["--streams", "--script", "streams.sml"]


@dataclasses.dataclass(frozen=True)
class Ready:
    type: str
    key: str
    found: bool


@dataclasses.dataclass(frozen=True)
class RunNeed:
    type: str
    key: str
    name: str


@dataclasses.dataclass(frozen=True)
class RunStatus:
    type: str
    name: str
    run_key: str
    status: str
    failure: str | None = None


def event(line: str | bytes) -> SimpleNamespace:
    return json.loads(line, object_hook=lambda fields: SimpleNamespace(**fields))


def control_reply(
    proc: subprocess.Popen[bytes], need: RunNeed, *,
    found: bool | None, cancel: bool, notice_fd: int | None,
) -> bytes | None:
    stop = b'{"type":"cancel"}\n'
    if cancel:
        return stop
    if found is None:
        return None
    ready = Ready("run_ready", need.key, found)
    answer = (json.dumps(dataclasses.asdict(ready)) + "\n").encode()
    if notice_fd is None:
        return answer
    assert proc.stdin is not None
    proc.stdin.write(answer)
    assert select.select([notice_fd], [], [], 30)[0], "HOL did not reach the script"
    assert os.read(notice_fd, 5) == b"ready"
    return stop


def run(
    args: list[str],
    expected: str,
    code: int = 0,
    *,
    failure: str | None = None,
    control: bool | None = None,
    cancel: bool = False,
    notice_fd: int | None = None,
    skip: bool = False,
    fail: bool = False,
    root: Path = cache,
    theory: str = "HOL:boolTheory",
) -> str:
    env = os.environ.copy()
    if skip:
        env["RUN_SCRIPT_TEST_SKIP"] = "1"
    if fail:
        env["RUN_SCRIPT_TEST_FAIL"] = "1"
    if notice_fd is not None:
        env["RUN_SCRIPT_TEST_NOTICE"] = str(tmp / "notice")
    command = [
        binary, "run-script", "--cache-dir", str(root), "--context", theory,
        "--event-fd", "1", *args,
    ]
    if control is not None or cancel:
        command += ["--control-fd", "0"]
    with subprocess.Popen(
        command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        env=env, bufsize=0,
    ) as proc:
        assert proc.stdout is not None
        try:
            assert select.select([proc.stdout], [], [], 60)[0], "no run_need event"
            first = proc.stdout.readline()
            if expected == "rejected":
                rest, err = proc.communicate(timeout=20)
                assert (proc.returncode, first, rest) == (code, b"", b""), (first, rest, err)
                return ""
            if not first:
                rest, err = proc.communicate(timeout=20)
                raise AssertionError((proc.returncode, rest, err))
            need: RunNeed = json.loads(first, object_hook=lambda fields: RunNeed(**fields))
            assert need.type == "run_need" and len(need.key) == 64, need
            answer = control_reply(proc, need, found=control, cancel=cancel, notice_fd=notice_fd)
            rest, err = proc.communicate(answer, timeout=60)
        except BaseException:
            proc.kill()
            proc.communicate()
            raise
        assert proc.returncode == code, (proc.returncode, rest, err)
        status: RunStatus = json.loads(rest, object_hook=lambda fields: RunStatus(**fields))
        assert (status.type, status.run_key, status.status) == ("run_status", need.key, expected), status
        assert status.failure == failure, status
        assert status.name == need.name and need.name.endswith("Theory"), (need, status)
        return need.key


key = run([*script, "--fetch-only"], "missing", root=tmp / "cold", skip=True)
assert key == (tmp / "export").read_text().split()[1]
assert key == run(script, "done", control=False)
assert (context / "result").read_text() == "staged bytes\n"
shutil.rmtree(context)
assert key == run([*script, "--fetch-only"], "cached", skip=True)
assert not context.exists()
assert key == run(script, "cached", control=True, skip=True)
assert (context / "result").read_text() == "staged bytes\n"

with_inputs = ["--script", "inputs.sml", "--output", "result"]
exact = [*with_inputs, "--input", f"{key}:result", "--toolchain-exact", toolchain_exact]
input_key = run(exact, "done")
assert input_key == (tmp / "export-inputs").read_text().split()[1]
uppercase = [*with_inputs, "--input", f"{key.upper()}:result", "--toolchain-exact", toolchain_exact]
assert input_key == run(uppercase, "cached")
numbered = (context / "result").read_bytes()
assert numbered == b"1 staged bytes\n"
run([*with_inputs, "--input", f"{key}:result", "--input", hashlib.sha256(numbered).hexdigest()], "done")
assert (context / "result").read_text() == "1 staged bytes\n2 1 staged bytes\n"
absent = "0" * 64
for source in (absent, f"{absent}:result", f"{key}:other"):
    run([*with_inputs, "--input", source], "failed", 3, failure="input-missing")
run([*with_inputs, "--toolchain-exact", absent], "failed", 4, failure="spec-rejected")
for malformed in (["--input", "short"], ["--toolchain-exact", "A" * 64]):
    run(with_inputs + malformed, "rejected", 4)

held = tmp / "held"
held.write_text(key + "\n")
assert key == run([*script, "--held", str(held)], "held", control=False, root=tmp / "cold", skip=True)
assert key == run(
    script, "failed", 3, failure="input-missing", control=True, root=tmp / "cold", skip=True)
assert key == run(script, "failed", 3, cancel=True, root=tmp / "cold", skip=True)

run(streams, "done", control=True)
assert "script stdout" in (context / "STDOUT").read_text()
assert "script stderr" in (context / "STDERR").read_text()
assert (context / "STATUS").read_text() == "exit 0\n"
run(streams, "failed", 1, failure="script", control=True, fail=True)
assert (context / "STATUS").read_text() == "exit 1\n"
run(["--script", "broken.sml", "--output", "result"], "failed", 1, failure="script")
for outputs in (["--streams"], ["--output", "result"]):
    run(["--script", "slow.sml", "--timeout", "1", *outputs], "failed", 1, failure="timeout")
os.mkfifo(tmp / "notice")
notice = os.open(tmp / "notice", os.O_RDWR | os.O_NONBLOCK)
try:
    run(streams, "failed", 3, control=False, notice_fd=notice)
finally:
    os.close(notice)
assert not context.exists(), "a cancelled stream run left the previous result in place"
for options in (["--fetch-only"], ["--held", str(held)]):
    run(streams + options, "rejected", 4)

run(["--streams", "--script", "project.sml"], "done", theory="ATheory")
assert "loaded context" in (context.parent.parent / "local-script-commands/ATheory/STDOUT").read_text()

[handle] = [
    line for line in (tmp / "probe.log").read_text().splitlines()
    if line.startswith("holbuild probe-point\t") and "\tstate=saved\t" in line
]
run(["--streams", "--script", "point.sml", "--probe-point", handle], "done", theory="ProbeTheory")
assert "saved theory Probe" in (context.parent.parent / "local-script-commands/ProbeTheory/STDOUT").read_text()

for mode in ([], ["--fingerprint"], ["--with-fingerprints"]):
    completed = subprocess.run(
        [binary, "check", "--json", *mode, "ATheory"], capture_output=True, text=True, timeout=60,
    )
    assert completed.returncode == 0, completed.stderr
    reports = [event(line) for line in completed.stdout.splitlines()]
    assert reports[-1].event == "check_finished" and reports[-1].ok, reports[-1]
    messages = [report.message for report in reports if report.event == "message"]
    if mode != ["--fingerprint"]:
        assert any("ATheory: clean" in message for message in messages), messages
    if mode:
        assert any(message.startswith("fingerprint\tATheory\ttheorem\ta_thm\t") for message in messages)
