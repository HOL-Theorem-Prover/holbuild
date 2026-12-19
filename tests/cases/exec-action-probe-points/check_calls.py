import argparse
import fcntl
import json
import os
import subprocess
import sys
import time
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from dataclasses import dataclass
from hashlib import sha256
from pathlib import Path
from unittest.mock import patch
from uuid import UUID, uuid4

from remote_exec.call_work import CallClaim, FinishOutcome, FrameKind
from remote_exec.worker.call_pins import CallPins
from remote_exec.worker.calls import run_call
from remote_exec.worker.client import Coordinator
from remote_exec.worker.protection import Protection
from remote_exec.worker.releases import Releases
from remote_exec.worker.telemetry import Phases


@dataclass(frozen=True)
class Point:
    spec: str
    handle: str

    def field(self, name: str) -> str:
        prefix = name + "="
        return next(field.removeprefix(prefix) for field in self.handle.split("\t")[1:] if field.startswith(prefix))

    @property
    def reference(self) -> str:
        return f"{self.field('point')}.{self.field('gen')}"

    def generation(self, cache: Path) -> Path:
        return cache / "checkpoint-store" / self.field("family") / (self.reference + ".gen")

    def published(self, remote: Path) -> Path:
        key = f"holbuild-shared-probe-generation-v1\n{self.field('lease')}\n{self.field('family')}\n{self.reference}\n"
        digest = sha256(key.encode()).hexdigest()
        wire_key = sha256(f"holbuild-remote-ac-v1\n{digest}\n".encode()).hexdigest()
        return remote / "ac" / wire_key


@dataclass
class Sweep:
    binary: str
    generation: Path
    active: Path
    evictable: Path

    def run(self) -> None:
        subprocess.run(
            [self.binary, "exec-action", "--sweep-only", "--cache-limit-gb", "1", "--cache-reserve-gb", "0",
             "--cache-min-free-gb", "0"],
            check=True,
            timeout=20,
        )


class CallCoordinator(Coordinator):
    def __init__(self, url: str) -> None:
        super().__init__(url, "")
        self.sweep: Sweep | None = None
        self.frames: list[tuple[FrameKind, bytes]] = []
        self.outcome: FinishOutcome | None = None
        self.phase_ms: dict[str, int] | None = None
        self.should_cancel: Callable[[], bool] = lambda: False

    def call_frame(self, claim: CallClaim, seq: int, kind: FrameKind, content: bytes, timeout: float) -> bool:
        assert seq == len(self.frames)
        if self.sweep is not None:
            assert not self.sweep.evictable.exists(), "call admitted HOL before enforcing its cache cap"
            self.sweep.run()
            assert self.sweep.generation.is_file(), "sweep removed the first call's pinned generation"
            assert self.sweep.active.is_file(), "sweep removed the active call's pinned generation"
        self.frames.append((kind, content))
        return True

    def heartbeat_call(self, claim: CallClaim, *, draining: bool = False) -> bool | None:
        return self.should_cancel()

    def finish_call(
        self, claim: CallClaim, outcome: FinishOutcome, timeout: float, *, replayed: bool = False, saved: bool = False,
        phase_ms: dict[str, int] | None = None, detail: str | None = None,
    ) -> None:
        self.outcome = outcome
        self.replayed = replayed
        self.saved = saved
        self.phase_ms = phase_ms
        self.detail = detail

    def call_pins_to_release(self, call_ids: list[UUID]) -> list[UUID]:
        return []


def put_blob(remote: Path, body: bytes) -> str:
    digest = sha256(body).hexdigest()
    (remote / "cas" / digest).write_bytes(body)
    return digest


def check_default_timing(worker: CallCoordinator, call: Callable[[], None], tactic: bytes) -> None:
    with patch.dict(os.environ):
        os.environ.pop("HOLBUILD_TIMING_LOG", None)
        call()
    assert worker.outcome == "done" and worker.frames == [("candidate", tactic)]
    assert worker.phase_ms is not None
    assert {
        "call-inputs", "call-start-hol", "call-load-state", "call-first-result", "call-deliver-result"
    } <= worker.phase_ms.keys()


def check_waiting_reservation(root: Path, args: argparse.Namespace, call: Callable[[], None]) -> None:
    directory = root / "call-cooperation"
    directory.mkdir()
    args.cooperate_dir = str(directory)
    (directory / "budget").write_text(f"{1000 * 1024**2}\n")
    log_path = root / "call-preparation.log"
    lease_path = directory / "lease-1-fixture"
    prefix = "holbuild-preparation-v1 "

    def rows():
        return [json.loads(line.removeprefix(prefix)) for line in log_path.read_text().splitlines()
                if line.startswith(prefix)]

    with lease_path.open("w") as lease, log_path.open("w") as log, ThreadPoolExecutor(max_workers=1) as pool:
        lease.write(f"{1000 * 1024**2}\n")
        lease.flush()
        past = time.time() - 60
        os.utime(lease_path, (past, past))
        fcntl.flock(lease, fcntl.LOCK_EX)

        def release_when_waiting() -> None:
            try:
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    if any(row["event"] == "reservation-wait" for row in rows()):
                        return
                    time.sleep(0.02)
                raise AssertionError("proof call did not record its wait")
            finally:
                fcntl.flock(lease, fcntl.LOCK_UN)

        waiting = pool.submit(release_when_waiting)
        previous = os.dup(2)
        try:
            os.dup2(log.fileno(), 2)
            call()
            waiting.result()
        finally:
            os.dup2(previous, 2)
            os.close(previous)
            args.cooperate_dir = None

    recorded = rows()
    assert [r["event"] for r in recorded] == [
        "reservation-request", "reservation-wait", "reservation-grant", "reservation-release",
    ], recorded
    assert len({r["reservation"] for r in recorded}) == 1, recorded
    assert recorded == sorted(recorded, key=lambda row: row["at_us"]), recorded


def main(
    binary: str, url: str, root: Path, point: Point, unrelated: Point, replay_spec: str, changed_spec: str,
    retained_spec: str,
) -> None:
    cache = Path(os.environ["HOLBUILD_CACHE"])
    remote = root / "remote"
    source = (remote / "cas" / point.spec).read_text()
    version = next(line.removeprefix("holbuild-version=") for line in source.splitlines()
                   if line.startswith("holbuild-version="))
    baked = root / "baked"
    executable = baked / f"v{version}" / "bin" / "holbuild"
    executable.parent.mkdir(parents=True)
    executable.symlink_to(Path(binary).resolve())
    module = put_blob(remote, (root / "FleetTest.pmo").read_bytes())
    data = put_blob(remote, b"call input")
    worker = CallCoordinator(url)
    releases = Releases(str(root / "releases"), "", url, None, baked_root=str(baked), drain=worker.drain)
    worker_args = argparse.Namespace(max_heap=1000, cooperate_dir=None, cache_limit_gb=0, cache_min_free_gb=0)

    def call(
        pins: CallPins, saved: Point, arguments: str, *, wall_s: int | None = None, lease_s: int = 60,
        input_sha: str = data, selector: str | None = None, entry: str = "FleetTest.run",
        checkout: str | None = None,
    ) -> None:
        argument_sha = put_blob(remote, arguments.encode())
        if selector is None:
            selector = f"handle={saved.handle}\n"
        request = (
            f"holbuild-call-request-v1\n{selector}file={saved.field('file')}\ndeps={saved.field('deps')}\n"
            f"entry={entry}\nmodule={module} FleetTest.pmo\ndata={input_sha} input.save\n"
            f"arguments={argument_sha}\ninvocation={uuid4()}\n"
        )
        claim = CallClaim(
            uuid4(), uuid4(), UUID(saved.field("lease")), saved.spec, request, lease_s, True,
            wall_s=wall_s, checkout=checkout,
        )
        worker.frames.clear()
        worker.outcome = None
        assert not run_call(
            worker, worker_args, releases,
            Protection(None, None), claim, pins, Phases(), time.monotonic(),
        )

    generation = point.generation(cache)
    assert generation.parent != unrelated.generation(cache).parent
    assert not generation.exists()
    published = point.published(remote)
    assert published.is_file()
    tactic = b"ACCEPT_TAC TRUTH"
    evictable = cache / "actions" / "unused-call-cache-entry"
    sweep = Sweep(binary, generation, unrelated.generation(cache), evictable)
    with closing(CallPins(cache, worker)) as pins:
        check_waiting_reservation(root, worker_args,
                                  lambda: check_default_timing(worker, lambda: call(pins, point, "find"), tactic))
        assert generation.is_file()
        # Subsequent calls must use this worker's saved copy.
        published.unlink()
        with (generation.parent / "sweep-pressure").open("wb") as pressure:
            pressure.truncate(2 * 1024**3)
        evictable.mkdir(parents=True)
        manifest = evictable / "manifest"
        manifest.touch()
        os.utime(manifest, (1, 1))
        with (evictable / "sweep-pressure").open("wb") as pressure:
            pressure.truncate(2 * 1024**3)
        worker.sweep = sweep
        call(pins, unrelated, "find")
        assert worker.outcome == "done" and worker.frames == [("candidate", tactic)]
        worker.sweep = None
        call(pins, point, tactic.decode())
        assert worker.outcome == "done" and worker.frames == [("checked", tactic)]
        assert worker.detail is None
        call(pins, point, "exit")
        assert worker.outcome == "failed" and not worker.frames
        assert worker.detail is not None and "fixture child failed" in worker.detail, worker.detail
        call(pins, point, "wait", wall_s=5)
        assert worker.frames == [("candidate", tactic)]
        assert worker.outcome == "failed", worker.outcome

        failing_input = put_blob(remote, b"input for the cancelled call")
        retry_marker = root / "cache-control" / ("cas-get-status-" + failing_input)
        retry_marker.write_text("503")
        requests = root / "server" / "requests.log"
        worker.should_cancel = lambda: "GET /cas/" + failing_input in requests.read_text().splitlines()
        scratch = root / "cancel-tmp"
        scratch.mkdir()
        try:
            with patch.dict(os.environ, TMPDIR=str(scratch)):
                call(pins, point, "find", lease_s=3, input_sha=failing_input)
            assert worker.outcome == "cancelled" and not worker.frames
            assert not list(scratch.glob("holbuild-*/call-*")), "cancel left behind the call staging directory"
        finally:
            worker.should_cancel = lambda: False
            retry_marker.unlink()

    # The same sweep can evict this family once the worker's lease is released.
    sweep.run()
    assert not generation.exists()
    timing = root / "missing-call.timing"
    os.environ["HOLBUILD_TIMING_LOG"] = str(timing)
    with (root / "server" / "requests.log").open() as requests, closing(CallPins(cache, worker)) as pins:
        requests.seek(0, os.SEEK_END)
        call(pins, point, "find")
        assert f"GET /ac/{published.name}" in requests.read().splitlines()
    assert worker.outcome == "unavailable" and not worker.frames and not generation.exists()
    phases = timing.read_text()
    assert "name=call-pin\tstatus=fail" in phases and "name=call-admit\t" not in phases
    with closing(CallPins(cache, worker)) as pins:
        def location(saved: Point, *places: str) -> str:
            return (
                f"checked-file={saved.field('file')}\nchecked-deps={saved.field('deps')}\n"
                f"action={saved.field('action')}\nattempt={saved.field('lease')}\n"
                + "".join(f"location={place}\n" for place in places)
            )

        hole = "hole " + " ".join(unrelated.field(key) for key in ("decl_start", "path", "span", "visit"))
        call(pins, unrelated, "find", selector=location(unrelated, hole), entry="FleetTest.describe")
        assert worker.outcome == "done" and worker.replayed and worker.saved, worker.frames
        assert any(kind == "replay-us" and int(value) > 0 for kind, value in worker.frames)
        replayed = Point(unrelated.spec, next(value.decode().strip() for kind, value in worker.frames if kind == "saved"))
        assert replayed.generation(cache).is_file()
        call(pins, replayed, "find", entry="FleetTest.describe")
        assert worker.outcome == "done" and not worker.replayed, worker.frames
        call(pins, unrelated, "find", selector=location(unrelated, "end"), entry="FleetTest.describe")
        assert worker.outcome == "done" and worker.replayed and worker.saved, worker.frames
        call(pins, Point(changed_spec, unrelated.handle), "find", selector=location(unrelated, hole))
        assert worker.outcome == "stale_handle", worker.outcome
        call(pins, unrelated, "find",
             selector=location(unrelated, f"step {unrelated.field('decl_start')} step:999 - 1"))
        assert worker.outcome == "failed" and all(kind != "refused" for kind, _ in worker.frames), worker.frames
        handles = (root / "replay.handles").read_text().splitlines()
        repeated = [
            Point(replay_spec, line)
            for line in handles
            if "\tdecl=repeated\t" in line and "\tkind=hole\t" in line
        ]
        assert [point.field("visit") for point in repeated] == ["1", "2"]
        assert all(point.field("gen") == "" and point.field("state") == "none" for point in repeated)
        for visit, nested in enumerate(repeated, 1):
            call(pins, nested, "slow" if visit == 2 else "find", wall_s=15, entry="FleetTest.observe")
            assert worker.outcome == "done" and worker.saved, worker.frames
            assert ("candidate", f"{visit}:T ∧ T".encode()) in worker.frames, worker.frames

        failed, = (
            Point(replay_spec, line) for line in handles
            if "\tdecl=changes_state\t" in line and "\tkind=failed\t" in line
        )
        assert failed.field("state") == "none" and failed.field("note") == "outer-combinator", failed
        call(pins, failed, "find", entry="FleetTest.describe")
        assert worker.outcome == "done" and worker.saved, worker.frames
        assert ("candidate", "2:T ∧ T".encode()) in worker.frames, worker.frames

        source = (root / "project" / "src" / "ReplayScript.sml").read_bytes()
        before_changes = source.index(b"Theorem changes_state:")
        before_after = source.index(b"Theorem after_failure:")
        statement = put_blob(remote, b"~F")
        header = f"statement={statement}\n"
        base = repeated[0]
        # Stop at a real declaration boundary before the failing tactic changes the ref.
        call(pins, base, "find", selector=header + location(base, f"before {before_changes}"),
             entry="FleetTest.observe")
        assert worker.outcome == "done" and ("candidate", "2:¬F".encode()) in worker.frames, worker.frames

        call(pins, base, "find", selector=header + location(base, f"before {before_after}"),
             entry="FleetTest.observe")
        assert worker.outcome == "failed" and ("refused", b"changes_state") in worker.frames, worker.frames

        # Skipping proofs leaves the script's initial value intact. The first solver
        # sets it to 100 in its own process, which the second must never observe.
        earlier = source.index(b"Theorem repeated:")
        combined = header + "placeholders=true\n" + location(base, f"before {earlier}", f"before {before_after}")
        call(pins, base, "private", selector=combined, entry="FleetTest.observe")
        assert worker.outcome == "done" and not worker.saved, worker.frames
        assert [value for kind, value in worker.frames if kind == "candidate"] == ["0:¬F".encode(), "0:¬F".encode()], worker.frames
        call(pins, base, "find", selector=location(base, f"step {base.field('decl_start')} step:0 - 1"),
             entry="FleetTest.describe")
        assert worker.outcome == "done" and worker.saved, worker.frames

    kept = root / "worker-retained"
    retained = Point(retained_spec, (root / "retained.handles").read_text().strip())
    worker_args.cache_limit_gb = 1000

    with patch.dict(os.environ, HOLBUILD_CACHE=str(kept)), closing(CallPins(kept, worker)) as pins:
        def call_end() -> str:
            timing.unlink()
            call(pins, retained, "find", selector=location(retained, "end"),
                 entry="FleetTest.describe", checkout="kept")
            assert worker.outcome == "done" and worker.replayed, worker.frames
            return timing.read_text()

        phases = call_end()
        assert "name=call-replay-context\tstatus=ok" in phases, phases
        store = kept / "checkpoint-store"
        index, = (store / "checked-index.lease").glob("checked-*/current")
        evidence = index.read_text().splitlines()
        saved_context, = (line.split()[5] for line in evidence if line.startswith("context "))
        preload_family, = (line.removeprefix("preload_family=") for line in evidence if line.startswith("preload_family="))
        context_file = store / retained.field("family") / saved_context
        # A readable state with the wrong parent passes module inspection but cannot load in the hierarchy.
        context_file.unlink()
        context_file.hardlink_to(store / preload_family / "deps_loaded.save")
        phases = call_end()
        assert "name=call-replay-context\tstatus=fail" in phases, phases
        assert "name=call-replay-deps\tstatus=ok" in phases, phases

    worker.close()


if __name__ == "__main__":
    binary, url, root, spec, handle, other_spec, other_handle, replay_spec, changed_spec, retained_spec = sys.argv[1:]
    main(binary, url, Path(root), Point(spec, handle), Point(other_spec, other_handle),
         replay_spec, changed_spec, retained_spec)
