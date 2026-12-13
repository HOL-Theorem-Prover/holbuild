from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
from time import monotonic, sleep
from typing import Iterator

binary = os.environ.get("REAL_HOLBUILD_BIN", sys.argv[1])
root = Path(sys.argv[2])
project = root / "project"
cache = root / "cache"
request = root / "request"
results = root / "results"
record = root / "results.command.json"


def handle(log: str, kind: str) -> str:
    [line] = [
        line
        for line in (root / log).read_text().splitlines()
        if line.startswith("holbuild probe-point\t") and f"\tkind={kind}\t" in line
    ]
    return line


def fields(point: str) -> dict[str, str]:
    return dict(field.split("=", 1) for field in point.split("\t")[1:])


def generation(point: str) -> Path:
    tags = fields(point)
    return cache / "checkpoint-store" / tags["family"] / f'{tags["point"]}.{tags["gen"]}.gen'


def put_blob(data: bytes) -> str:
    key = hashlib.sha256(data).hexdigest()
    path = cache / "blobs" / key
    path.parent.mkdir(exist_ok=True)
    path.write_bytes(data)
    return key


def frames(*, partial: bool = False) -> list[tuple[str, str]]:
    seen: list[tuple[str, str]] = []
    if not results.exists():
        return seen
    with results.open("rb") as stream:
        while line := stream.readline():
            if not line.endswith(b"\n") and partial:
                break
            tag, length = line.split()
            payload = stream.read(int(length))
            if len(payload) != int(length) and partial:
                break
            assert len(payload) == int(length), (tag, length, payload)
            seen.append((tag.decode(), payload.decode()))
    return seen


@contextmanager
def call(point: str, mode: str, *options: str, truncate: bool = False) -> Iterator[subprocess.Popen[bytes]]:
    tags = fields(point)
    request.write_text("\n".join((
        "holbuild-call-request-v1", f"handle={point}", f'file={tags["file"]}',
        f'deps={tags["deps"]}', "entry=CallTest.entry", f"arguments={put_blob(mode.encode())}",
        f"module={module} CallTest.pmo", "invocation=test", *options, "",
    )))
    results.unlink(missing_ok=True)
    record.unlink(missing_ok=True)
    with (root / "call.log").open("wb") as log:
        env = dict(os.environ)
        if truncate:
            env["HOLBUILD_TEST_CALL_TRUNCATE_FRAME"] = "second"
        process = subprocess.Popen(
            [binary, "call", "--request", str(request), "--results", str(results)],
            cwd=project, stdout=log, stderr=log, env=env,
        )
        try:
            yield process
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=10)


def wait_for(tag: str, process: subprocess.Popen[bytes]) -> None:
    until = monotonic() + 30
    while not any(name == tag for name, _ in frames(partial=True)):
        assert process.poll() is None and monotonic() < until, (tag, (root / "call.log").read_text())
        sleep(0.01)


def check(process: subprocess.Popen[bytes], status: str, *expected: tuple[str, str]) -> None:
    code = process.wait(timeout=30)
    captured = frames()
    assert (code == 0) == (status == "completed"), (captured, (root / "call.log").read_text())
    assert captured[:-1] == [("invocation", "test"), *expected], captured
    tag, reason = captured[-1]
    assert tag == "status" and reason.split()[0] == status, captured


module = put_blob((root / "CallTest.pmo").read_bytes())
failed = handle("fail.log", "failed")
hole = handle("hole.log", "hole")
candidate = ("candidate", "T ∧ T | T*,T*")

for point, expected in ((failed, candidate), (hole, ("candidate", "T ∧ T | T*"))):
    with call(point, "once") as child:
        check(child, "completed", expected)

shutil.rmtree(project / ".holbuild" / "checkpoints")
for point, expected in ((failed, candidate), (hole, ("candidate", "T ∧ T | T*"))):
    with call(point, "once") as child:
        check(child, "completed", expected)

with call(failed, "two") as child:
    check(child, "completed", candidate, ("checked", "second"))
report = json.loads(record.read_text())
assert report["kind"] == "call" and report["local_hol_starts"] == 1, report
assert {phase["name"] for phase in report["client_phases"]} >= {
    f"call-{phase}" for phase in (
        "find-state", "wait-save", "admit", "start-hol", "load-modules", "enter",
        "first-result", "last-result",
    )
}, report
print(json.dumps(report))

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

with call(failed, "kill") as child:
    check(child, "failed", candidate)

with call(failed, "partial", truncate=True) as child:
    check(child, "failed", candidate)

ready = generation(failed)
pending = ready.with_suffix(".pending")
ready.rename(pending)
with call(failed, "once") as child:
    check(child, "unavailable")
    assert json.loads(record.read_text())["local_hol_starts"] == 0

# A publisher holds the exact lock used by the checkpoint store while the
# ready marker is absent. The invocation is visible while the call waits.
with Path(f"{ready}.lock").open("a+") as lock:
    fcntl.lockf(lock, fcntl.LOCK_EX)
    with call(failed, "once") as child:
        wait_for("invocation", child)
        assert frames(partial=True) == [("invocation", "test")]
        # Release only after the call can observe the pending publication.
        until = monotonic() + 0.15
        while monotonic() < until:
            assert child.poll() is None and frames(partial=True) == [("invocation", "test")]
            sleep(0.01)
        pending.rename(ready)
        fcntl.lockf(lock, fcntl.LOCK_UN)
        check(child, "completed", candidate)
phases = json.loads(record.read_text())["client_phases"]
[waiting] = [phase for phase in phases if phase["name"] == "call-wait-save"]
assert waiting["ended_at_ms"] > waiting["started_at_ms"], waiting
