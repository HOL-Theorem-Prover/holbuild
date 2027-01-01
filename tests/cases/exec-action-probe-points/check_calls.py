import argparse
import fcntl
import json
import os
import shutil
import subprocess
import sys
import time
from collections.abc import Callable, Iterator
from concurrent.futures import Future, ThreadPoolExecutor
from contextlib import ExitStack, closing, contextmanager
from dataclasses import dataclass
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Event
from unittest.mock import patch
from uuid import UUID, uuid4

from remote_exec.call_work import CallClaim, FinishOutcome, FrameKind, PreparationUpdate
from remote_exec.formats import parse_result
from remote_exec.worker.call_pins import CallPins
from remote_exec.worker.calls import run_call
from remote_exec.worker.client import Coordinator
from remote_exec.worker.preparation import PreparationSource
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

    def stage_pressure(self) -> None:
        self.evictable.mkdir(parents=True)
        manifest = self.evictable / "manifest"
        manifest.touch()
        os.utime(manifest, (1, 1))
        for directory in (self.generation.parent, self.evictable):
            with (directory / "sweep-pressure").open("wb") as pressure:
                pressure.truncate(2 * 1024**3)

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
        self.on_candidate: Callable[[], None] = lambda: None
        self.on_edit_result: Callable[[bytes], None] = lambda _: None

    def call_frame(self, claim: CallClaim, seq: int, kind: FrameKind, content: bytes, timeout: float) -> bool:
        assert seq == len(self.frames)
        if self.sweep is not None:
            assert not self.sweep.evictable.exists(), "call admitted HOL before enforcing its cache cap"
            self.sweep.run()
            assert self.sweep.generation.is_file(), "sweep removed the first call's pinned generation"
            assert self.sweep.active.is_file(), "sweep removed the active call's pinned generation"
        self.frames.append((kind, content))
        if kind == "candidate":
            self.on_candidate()
        if kind == "edit-result":
            self.on_edit_result(content)
        return True

    def call_optional_frame(self, claim: CallClaim, seq: int, content: bytes, deadline: float) -> bool:
        return self.call_frame(claim, seq, "saved", content, deadline - time.monotonic())

    def heartbeat_call(self, claim: CallClaim, *, draining: bool = False) -> bool | None:
        return self.should_cancel()

    def finish_call(
        self, claim: CallClaim, outcome: FinishOutcome, timeout: float, *, replayed: bool = False, saved: bool = False,
        phase_ms: dict[str, int] | None = None, detail: str | None = None,
        preparation: PreparationUpdate | None = None,
    ) -> None:
        assert preparation is None
        self.outcome = outcome
        self.replayed = replayed
        self.saved = saved
        self.phase_ms = phase_ms
        self.detail = detail

    def candidate(self) -> bytes:
        body, = (body for kind, body in self.frames if kind == "candidate")
        return body

    def call_pins_to_release(self, call_ids: list[UUID]) -> list[UUID]:
        return []


def put_blob(directory: Path, body: bytes) -> str:
    digest = sha256(body).hexdigest()
    (directory / digest).write_bytes(body)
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


def span_visit(source: bytes, theorem: str, tactic: bytes, *, count: int = 1) -> str:
    declaration = source.index(f"Theorem {theorem}:".encode())
    proof = source.index(b"Proof", declaration) + len(b"Proof")
    body = source[proof:source.index(b"QED", proof)].lstrip()
    span_start = body.index(tactic)
    return f"step {declaration} - {span_start}-{span_start + len(tactic)} {count}"


def read_frames(path: Path) -> list[tuple[bytes, bytes]]:
    with path.open("rb") as stream:
        frames = []
        for header in stream:
            tag, size = header.split()
            frames.append((tag, stream.read(int(size))))
        return frames


def handle_selector(handle: str) -> str:
    point = Point("", handle)
    assert point.field("state") == "none"
    return f"handle={handle}\nfile={point.field('file')}\ndeps={point.field('deps')}\n"


def local_selector(record: Path, location: str) -> str:
    row, = json.loads(record.read_text())["local_actions"]
    action = row["action"]
    file = action["proof_source"]["file"]
    deps = action["proof_source"]["deps"]
    return (
        f"location={location}\naction={action['input_key']}\nattempt={action['proof_lease']}\n"
        f"checked-file={file}\nchecked-deps={deps}\nfile={file}\ndeps={deps}\n"
    )


def check_local_replay(binary: str, root: Path, locations: tuple[str, ...], parity: tuple[bytes, bytes]) -> None:
    project = root / "project"
    cache = root / "local-replay"
    cache.mkdir()
    (cache / "hol-toolchains").symlink_to((Path(os.environ["HOLBUILD_CACHE"]) / "hol-toolchains").resolve())
    (cache / "blobs").mkdir()
    common = (
        f"entry=FleetTest.inspect\narguments={put_blob(cache / "blobs", b'find')}\n"
        f"module={put_blob(cache / "blobs", (root / 'FleetTest.pmo').read_bytes())} FleetTest.pmo\n"
    )
    env = {**os.environ, "HOLBUILD_CACHE": str(cache), "HOLBUILD_TEST_DEPS_BUNDLE_BYTES": "1"}
    for variable in ("HOLBUILD_REMOTE_CACHE_URL", "HOLBUILD_REMOTE_CACHE_DISCOVERY_URL",
                     "HOLBUILD_REMOTE_CACHE_ALLOWED_URLS", "HOLBUILD_REMOTE_CACHE_CURL_CONFIG",
                     "HOLBUILD_TIMING_LOG"):
        env.pop(variable, None)
    record = root / "local-build.json"
    env["HOLBUILD_COMMAND_RECORD"] = str(record)
    request, results = root / "local.request", root / "local.results"

    def build(*options: str) -> str:
        run = subprocess.run(
            ["sh", "-c", 'export HOLBUILD_COMMAND_RECORD_PID=$$; exec "$@"', "build",
             binary, "build", "--probes-may-follow", *options, "PassingTheory"],
            cwd=project, env=env, capture_output=True, text=True, timeout=90, check=False,
        )
        assert run.returncode == 0, run.stdout + run.stderr
        return run.stdout

    def call(selector: str, expected: bytes) -> list[bytes]:
        request.write_text(f"holbuild-call-request-v1\ninvocation={uuid4()}\n{common}{selector}")
        run = subprocess.run([binary, "call", "--request", request, "--results", results],
                             cwd=project, env=env, capture_output=True, timeout=30, check=False)
        if expected == b"parse-error":
            assert run.returncode != 0 and b"requires a source span" in run.stderr, run.stderr
            return []
        frames = read_frames(results)
        assert frames[-1][0] == b"status" and frames[-1][1].startswith(expected), (run.stderr, frames)
        assert (run.returncode == 0) == (expected == b"completed")
        return [body for tag, body in frames if tag == b"candidate"]

    handle, = (line for line in build().splitlines() if line.startswith("holbuild probe-point\t"))
    first = local_selector(record, locations[0])
    assert call(first, b"completed") == [parity[0]]
    producer = root / "produce.sml"
    producer.write_text(
        'val dir = valOf (OS.Process.getEnv "HOLBUILD_RUN_OUTPUT_DIR");\n'
        'val out = TextIO.openOut (OS.Path.concat (dir, "data"));\n'
        'val _ = (TextIO.output (out, "payload"); TextIO.closeOut out);\n'
    )
    produced = subprocess.run(
        [binary, "run-action", "--outputs-dir", root / "local-produced",
         "--script", producer, "--output", "data", "hol:bool"],
        cwd=project, env=env, capture_output=True, text=True, timeout=30, check=False,
    )
    assert produced.returncode == 0, produced.stdout + produced.stderr
    _, producer_key, status = produced.stdout.split()
    assert status == "done", produced.stdout
    assert not call(f"producer-data={producer_key} unknown input\n{first}", b"failed no cached producer output ")
    missing = sha256(b"absent input").hexdigest()
    assert not call(f"data={missing} input\n{first}", b"failed the cache has no blob ")
    (cache / "blobs" / sha256(b"payload").hexdigest()).unlink()
    assert not call(f"producer-data={producer_key} data input\n{first}", b"failed the cache has no blob ")
    assert call(handle_selector(handle), b"completed") == [parity[1]]
    assert call(local_selector(record, locations[1]), b"completed") == [b"T*"]
    assert call(local_selector(record, locations[2]), b"completed") == ["T ∧ T*".encode()]
    assert call(local_selector(record, locations[3]), b"completed") == ["Q ⇒ Q ∧ T*".encode()]
    assert not call(local_selector(record, locations[4]), b"unavailable")
    assert not call(local_selector(record, locations[4].replace("step ", "hole ", 1)), b"unavailable")
    statement = put_blob(cache / "blobs", b"F")
    decl = locations[0].split()[1]
    assert call(f"statement={statement}\n" + local_selector(record, f"before {decl}"), b"completed") == [b"F*"]
    call(local_selector(record, locations[0].rsplit(" ", 2)[0] + " - 1"), b"parse-error")

    build()
    assert json.loads(record.read_text())["local_outcomes"]["up_to_date"] > 0
    assert call(local_selector(record, locations[0]), b"completed") == [parity[0]]
    subprocess.run([binary, "clean", "PassingTheory"], cwd=project, env=env, check=True, capture_output=True, timeout=30)
    build()
    assert json.loads(record.read_text())["local_outcomes"]["restored_local"] > 0
    assert call(local_selector(record, locations[0]), b"completed") == [parity[0]]

    handle, = (line for line in build("--force", "--no-cache").splitlines()
               if line.startswith("holbuild probe-point\t"))
    assert not json.loads(record.read_text())["local_actions"]
    assert not call(handle_selector(handle), b"unavailable")

    for manifest in (cache / "actions").glob("*/manifest"):
        if manifest.read_text().startswith("holbuild-local-replay-v1\n"):
            manifest.unlink()
    assert not call(first, b"unavailable")

    script = project / "src" / "PassingScript.sml"
    source = script.read_bytes()
    build()
    first_nonempty = span_visit(source, "each_after_solved", b"simp[]")
    assert call(local_selector(record, first_nonempty), b"completed") == ["T ∧ T*".encode()]
    extra_visit = span_visit(source, "each_after_solved", b"simp[]", count=2)
    assert not call(local_selector(record, extra_visit), b"unavailable")
    for theorem, continuation, goal in (
        ("selected_each", b"ACCEPT_TAC TRUTH", b"T*"),
        ("selected_each_choice", b"ACCEPT_TAC TRUTH ORELSE NO_TAC", b"T*"),
        ("selected_each_cases", b"CONJ_TAC >| [ALL_TAC, ALL_TAC]", "T ∧ T*".encode()),
    ):
        for visit in (1, 2):
            location = span_visit(source, theorem, continuation, count=visit)
            assert call(local_selector(record, location), b"completed") == [goal]
        third = span_visit(source, theorem, continuation, count=3)
        assert not call(local_selector(record, third), b"unavailable")
    rotate = span_visit(source, "list_operand", b"ROTATE_LT 1")
    allgoals = span_visit(source, "list_operand", b"ALLGOALS (ACCEPT_TAC TRUTH)")
    inner = span_visit(source, "list_operand", b"ACCEPT_TAC TRUTH")
    assert call(local_selector(record, rotate), b"completed") == [b"T*,T*"]
    assert call(local_selector(record, allgoals), b"completed") == [b"T*,T*"]
    assert not call(local_selector(record, inner), b"unavailable")

    manifest = project / "holproject.toml"
    config = manifest.read_text()
    try:
        script.write_bytes(source.replace(b"Ancestors bool", b"Ancestors A", 1))
        manifest.write_text(config + "\n[actions.ATheory]\ncache = false\n"
                            "[actions.PassingTheory]\ncache = false\nalways_reexecute = true\n")
        build()
        location = span_visit(script.read_bytes(), "single_branch", b"simp[]")
        selector = local_selector(record, location)
        subprocess.run([binary, "clean", "ATheory"], cwd=project, env=env, check=True, capture_output=True, timeout=30)
        assert call(selector, b"completed") == [b"T*"]

        manifest.write_text(config + '\n[actions.PassingTheory]\nextra_deps = ["input table.txt"]\n')
        (project / "input table.txt").touch()
        build()
        assert not json.loads(record.read_text())["local_actions"]
    finally:
        manifest.write_text(config)
        script.write_bytes(source)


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


def check_input_cache(
    cache: Path, remote: Path, data: str, worker: CallCoordinator, tactic: bytes, call: Callable[[str], None],
) -> None:
    cached = cache / "blobs" / data
    original = remote / "cas" / data
    hidden = original.with_suffix(".hidden")

    def use(arguments: str) -> None:
        call(arguments)
        assert worker.outcome == "done" and worker.frames == [("candidate", tactic)], worker.detail

    def use_cached(arguments: str) -> None:
        assert cached.read_bytes() == b"call input"
        original.rename(hidden)
        try:
            use(arguments)
        finally:
            hidden.rename(original)

    use_cached("find")
    cached.unlink()
    cached.write_bytes(b"corrupt")
    use("find")
    assert cached.read_bytes() == b"call input"

    with TemporaryDirectory(prefix="holbuild-call-inputs-", dir=cache.parent) as path:
        with patch.dict(os.environ, TMPDIR=path):
            cached.unlink()
            use("write-input")
            assert cached.read_bytes() == b"call input"

    scratch = Path("/dev/shm")
    if scratch.is_dir() and os.access(scratch, os.W_OK) and scratch.stat().st_dev != cache.stat().st_dev:
        with TemporaryDirectory(prefix="holbuild-call-inputs-", dir=scratch) as path:
            with patch.dict(os.environ, TMPDIR=path):
                cached.unlink()
                use("write-input")
                use_cached("write-input")
    assert cached.read_bytes() == b"call input"


def check_large_input_copy(
    cache: Path, remote: Path, worker: CallCoordinator, tactic: bytes, call: Callable[[str], None],
) -> None:
    length = 17 * 1024 * 1024
    prefix = b"call input"
    digest = put_blob(remote / "cas", prefix.ljust(length, b"\0"))
    original = remote / "cas" / digest
    cached = cache / "blobs" / digest

    def use_verified_input() -> None:
        call(digest)
        assert worker.outcome == "done" and worker.frames == [("candidate", tactic)], worker.detail
        assert sha256(cached.read_bytes()).hexdigest() == digest

    with patch.dict(os.environ, HOLBUILD_NO_BLOB_HARDLINKS="1"):
        use_verified_input()
        hidden = original.with_suffix(".hidden")
        original.rename(hidden)
        try:
            use_verified_input()
            cached.unlink()
            with cached.open("wb") as corrupt:
                corrupt.write(prefix)
                corrupt.seek(length - 1)
                corrupt.write(b"x")
            call(digest)
            assert worker.outcome == "failed" and not worker.frames, worker.detail
        finally:
            hidden.rename(original)
        use_verified_input()


def check_module_staging(
    worker: CallCoordinator, worker_args: argparse.Namespace, call: Callable[[str], None],
    cached_module: Path, cached_library: Path, cached_data: Path, scratch_parent: Path, evictable: Path,
) -> None:
    across_mounts = scratch_parent.stat().st_dev != cached_module.stat().st_dev
    cached = {"FleetTest.pmo": cached_module, "library.pmo": cached_library}
    with TemporaryDirectory(prefix="call-modules-", dir=scratch_parent) as scratch:
        staging = Path(scratch)

        def check_files(*, linked: bool) -> None:
            files = list(staging.glob("holbuild-*/call-*/launch-*/files/*.pmo"))
            assert sorted(file.name for file in files) == sorted(cached)
            for file in files:
                assert file.is_symlink() == (linked and across_mounts)
                assert file.samefile(cached[file.name]) == linked
                assert file.stat().st_mode & 0o777 == 0o444

        with patch.dict(os.environ, TMPDIR=scratch):
            for blob in cached.values():
                blob.unlink()
            with patch.object(worker, "on_candidate", lambda: check_files(linked=False)):
                call("find")
            with patch.object(worker, "on_candidate", lambda: check_files(linked=True)):
                call("write-input")
            assert cached_data.read_bytes() == b"call input"

            if across_mounts:
                # Admission can leave the staged symlink dangling.
                evictable.mkdir(parents=True)
                manifest = evictable / "manifest"
                manifest.write_text(f"holbuild-cache-action-v2\nblob sig {cached_module.name}\nblob sml {cached_library.name}\n")
                os.utime(manifest, (1, 1))
                worker_args.cache_limit_gb = 0
                with patch.object(worker, "on_candidate", lambda: check_files(linked=False)):
                    call("find")
                assert not evictable.exists()


def check_replay_module_eviction(
    worker: CallCoordinator, cached_module: Path, cached_library: Path, scratch_parent: Path,
    call: Callable[[], None],
) -> None:
    across_mounts = scratch_parent.stat().st_dev != cached_module.parent.stat().st_dev
    candidate = "0:¬F".encode()
    with TemporaryDirectory(prefix="replay-modules-", dir=scratch_parent) as scratch:
        def check_copies() -> None:
            copies = list(Path(scratch).glob("holbuild-*/call-*/launch-*/solver-*/files/*.pmo"))
            assert copies
            for path in copies:
                assert not path.is_symlink() and path.stat().st_mode & 0o777 == 0o444

        with patch.dict(os.environ, TMPDIR=scratch), patch.object(worker, "on_candidate", check_copies):
            cached_module.unlink(missing_ok=True)
            cached_library.unlink(missing_ok=True)
            call()
        assert worker.outcome == "done" and not worker.saved, worker.frames
        cached = cached_module.stat()

        def evict_after_first_result() -> None:
            count = sum(kind == "candidate" for kind, _ in worker.frames)
            staged = list(Path(scratch).glob("holbuild-*/call-*/launch-*/solver-*/files/FleetTest.pmo"))
            assert len(staged) == count
            for path in staged:
                assert path.is_symlink() == across_mounts
                if across_mounts:
                    assert path.readlink() == cached_module
                linked = path.stat()
                assert (linked.st_dev, linked.st_ino) == (cached.st_dev, cached.st_ino)
            if count == 1:
                cached_module.unlink()

        with patch.dict(os.environ, TMPDIR=scratch), patch.object(worker, "on_candidate", evict_after_first_result):
            call()

    if across_mounts:
        assert worker.outcome == "unavailable", worker.frames
        assert worker.detail == "call file left the cache: FleetTest.pmo"
        assert worker.candidate() == candidate
    else:
        assert worker.outcome == "done" and not worker.saved, worker.frames
        assert [value for kind, value in worker.frames if kind == "candidate"] == [candidate, candidate]


def location(saved: Point, *places: str) -> str:
    return (
        f"checked-file={saved.field('file')}\nchecked-deps={saved.field('deps')}\n"
        f"action={saved.field('action')}\nattempt={saved.field('lease')}\n"
        + "".join(f"location={place}\n" for place in places)
    )

@dataclass(frozen=True)
class CallFixture:
    root: Path
    worker: CallCoordinator
    worker_args: argparse.Namespace
    releases: Releases
    module: str
    library: str
    data: str

    def __call__(
        self, pins: CallPins, saved: Point, arguments: str, *, wall_s: int | None = None, lease_s: int = 60,
        input_sha: str | None = None, selector: str | None = None, entry: str = "FleetTest.run",
        checkout: str | None = None, checked_file: str | None = None, coordinator: CallCoordinator | None = None,
    ) -> None:
        if coordinator is None:
            coordinator = self.worker
        argument_sha = put_blob(self.root / "remote" / "cas", arguments.encode())
        if selector is None:
            selector = f"handle={saved.handle}\n"
        request = (
            f"holbuild-call-request-v1\n{selector}file={checked_file or saved.field('file')}\ndeps={saved.field('deps')}\n"
            f"entry={entry}\nmodule={self.module} FleetTest.pmo\nread-only={self.library} library.pmo\ndata={input_sha or self.data} input.save\n"
            f"arguments={argument_sha}\ninvocation={uuid4()}\n"
        )
        claim = CallClaim(
            uuid4(), uuid4(), UUID(saved.field("lease")), saved.spec, request, lease_s, True,
            wall_s=wall_s, checkout=checkout,
        )
        coordinator.frames.clear()
        coordinator.outcome = None
        assert not run_call(
            coordinator, self.worker_args, self.releases,
            Protection(None, None), claim, pins, Phases(), time.monotonic(), received=time.monotonic(),
        )

def saved_before(worker: CallCoordinator, spec: str) -> Point:
    points = [Point(spec, value.decode().strip()) for kind, value in worker.frames if kind == "saved"]
    point, = (point for point in points if point.field("kind") == "before")
    assert point.field("state") == "saved"
    return point


def check_lost_state_replays(
    call: CallFixture, pins: CallPins, handle: Point, cache: Path, expected: bytes,
    *, entry: str = "FleetTest.observe",
) -> None:
    worker = call.worker
    handle.generation(cache).unlink(missing_ok=True)
    call(pins, handle, "find", entry=entry)
    assert worker.outcome == "done" and worker.replayed and worker.candidate() == expected, worker.frames
    assert any(kind == "replay-us" for kind, _ in worker.frames), worker.frames
    assert all(kind != "saved" for kind, _ in worker.frames), worker.frames


def check_damaged_heap_replays(
    call: CallFixture, pins: CallPins, handle: Point, cache: Path, expected: bytes,
) -> None:
    # The state's files are all there and name their modules, so only HOL's load of them fails.
    worker = call.worker
    generation = handle.generation(cache)
    name = next(line for line in generation.read_text().splitlines() if line.startswith("state "))
    heap = generation.parent / name.removeprefix("state ")
    aside = heap.rename(heap.with_name("aside"))
    try:
        heap.write_bytes(aside.read_bytes()[: aside.stat().st_size // 2])
        call(pins, handle, "find", entry="FleetTest.observe")
        assert worker.outcome == "done" and worker.replayed and worker.candidate() == expected, worker.frames
        assert all(kind != "saved" for kind, _ in worker.frames), worker.frames
    finally:
        aside.replace(heap)


def wait_for_before(worker: CallCoordinator, spec: str, running: Future[None]) -> Point:
    until = time.monotonic() + 60
    while not any(kind == "saved" and b"\tkind=before\t" in body for kind, body in worker.frames):
        assert not running.done() and time.monotonic() < until, worker.frames
        time.sleep(0.01)
    return saved_before(worker, spec)


def check_cold_follow_up_replays(
    call: CallFixture, follower: CallCoordinator, handle: Point, cold: Path, expected: bytes,
) -> None:
    with patch.dict(os.environ, HOLBUILD_CACHE=str(cold), HOLBUILD_TEST_CACHE_RETRY_DELAYS=""), \
            closing(CallPins(cold, follower)) as pins:
        call(pins, handle, "find", entry="FleetTest.observe", coordinator=follower)
    assert follower.outcome == "done" and follower.replayed, follower.frames
    assert follower.candidate() == expected, follower.frames
    assert all(kind != "saved" for kind, _ in follower.frames), follower.frames


def check_unreadable_state_replays(
    call: CallFixture, follower: CallCoordinator, handle: Point, cache: Path, cold: Path, expected: bytes,
) -> None:
    remote = call.root / "remote"
    failing = call.root / "cache-control" / f"ac-get-status-{handle.published(remote).name}"
    failing.write_text("503")
    try:
        check_cold_follow_up_replays(call, follower, handle, cold, expected)
    finally:
        failing.unlink()
    state = remote / "cas" / sha256(handle.generation(cache).read_bytes()).hexdigest()
    published = state.read_bytes()
    state.write_bytes(b"corrupt")
    try:
        check_cold_follow_up_replays(call, follower, handle, cold, expected)
    finally:
        state.write_bytes(published)


def check_before_handle_precedes_upload(
    call: CallFixture, pins: CallPins, base: Point, boundary: str, cache: Path, url: str,
) -> None:
    worker, remote, cold = call.worker, call.root / "remote", call.root / "worker-cold"
    expected = "2:¬F".encode()
    cold.mkdir()
    (cold / "hol-toolchains").symlink_to((cache / "hol-toolchains").resolve())
    held = call.root / "cache-control" / "ac-put-hold"
    held.touch()
    with ThreadPoolExecutor(1) as thread, closing(CallCoordinator(url)) as follower:
        lookup = thread.submit(call, pins, base, "find", selector=boundary, entry="FleetTest.observe")
        try:
            handle = wait_for_before(worker, base.spec, lookup)
            with closing(CallPins(cache, follower)) as saver_pins:
                call(saver_pins, handle, "find", entry="FleetTest.observe", coordinator=follower)
            assert follower.outcome == "done" and not follower.replayed, follower.frames
            assert follower.candidate() == expected, follower.frames
            check_cold_follow_up_replays(call, follower, handle, cold, expected)
            assert not lookup.done() and not handle.published(remote).exists()
        finally:
            held.unlink()
        lookup.result()
        assert worker.outcome == "done" and handle.published(remote).is_file(), worker.frames
        check_unreadable_state_replays(call, follower, handle, cache, cold, expected)


def check_replay_after_cheat_saves_nothing(
    call: CallFixture, pins: CallPins, statement: str, cache: Path,
) -> None:
    # An ordinary replay saves the state of the cheat before this boundary.
    spec, hole = ((call.root / f"cheated.{kind}").read_text().strip() for kind in ("spec", "handles"))
    cheated = Point(spec, hole)
    source = (call.root / "project" / "src" / "CheatedScript.sml").read_bytes()
    boundary = location(cheated, f"before {source.index(b'Theorem after_cheat:')}")
    call(pins, cheated, "find", selector=statement + boundary, entry="FleetTest.describe")
    assert call.worker.outcome == "done", call.worker.frames
    handle, expected = saved_before(call.worker, spec), call.worker.candidate()
    handle.published(call.root / "remote").unlink()
    check_lost_state_replays(call, pins, handle, cache, expected, entry="FleetTest.describe")


def check_before_restores(
    call: CallFixture, pins: CallPins, base: Point, boundary: str, cache: Path, url: str,
) -> None:
    worker = call.worker
    remote = call.root / "remote"
    first_before = saved_before(worker, base.spec)
    call(pins, first_before, "find", checked_file=sha256(b"changed script").hexdigest())
    assert worker.outcome in {"failed", "stale_handle"} and not worker.frames, worker.frames

    call(pins, base, "mutate-and-fail", selector=boundary, entry="FleetTest.observe")
    assert worker.outcome == "failed" and "solver changed the reference" in (worker.detail or ""), worker.frames
    before = saved_before(worker, base.spec)
    call(pins, before, "find", entry="FleetTest.observe")
    assert worker.outcome == "done" and not worker.replayed and worker.candidate() == "2:¬F".encode()
    before.generation(cache).unlink()
    call(pins, before, "find", entry="FleetTest.observe")
    assert worker.outcome == "done" and not worker.replayed and worker.candidate() == "2:¬F".encode()
    check_damaged_heap_replays(call, pins, before, cache, "2:¬F".encode())
    before.published(remote).unlink()
    check_lost_state_replays(call, pins, before, cache, "2:¬F".encode())
    check_before_handle_precedes_upload(call, pins, base, boundary, cache, url)
    check_before_generation_lock(call, pins, base, boundary, cache)


def check_before_generation_lock(call: CallFixture, pins: CallPins, base: Point, boundary: str, cache: Path) -> None:
    worker = call.worker
    expected = "2:¬F".encode()
    with TemporaryDirectory(prefix="before-lock-", dir=call.root) as scratch, patch.dict(os.environ, TMPDIR=scratch):
        for argument, wall, outcome in (("lock-then-fail", 15, "failed"), ("find", 8, "done")):
            with closing_before_lock(scratch, worker, base.spec, cache) as generations:
                call(pins, base, argument, selector=boundary, entry="FleetTest.observe", wall_s=wall)
                assert worker.outcome == outcome and worker.candidate() == expected, worker.frames
                assert not worker.saved and len(generations) == 1 and not generations[0].exists(), worker.frames
                if outcome == "failed":
                    assert "solver changed the reference" in (worker.detail or ""), worker.detail


@contextmanager
def closing_before_lock(
    scratch: str, worker: CallCoordinator, spec: str, cache: Path,
) -> Iterator[list[Path]]:
    generations: list[Path] = []
    with ExitStack() as locks:
        def on_candidate() -> None:
            until = time.monotonic() + 4
            while time.monotonic() < until:
                tickets = list(Path(scratch).glob("holbuild-*/call-*/launch-*/before-0"))
                if tickets:
                    ticket, = tickets
                    _, handle = ticket.read_text().splitlines()
                    generation = Point(spec, handle).generation(cache)
                    lock = locks.enter_context(generation.with_suffix(".gen.lock").open("a"))
                    fcntl.lockf(lock, fcntl.LOCK_EX)
                    generations.append(generation)
                    return
                time.sleep(0.01)
            raise AssertionError("the before-state writer did not finish")

        with patch.object(worker, "on_candidate", on_candidate):
            yield generations


def check_optional_before_save(
    call: CallFixture, pins: CallPins, spec: str, cache: Path, expected: bytes,
    run: Callable[[int | None], None],
) -> None:
    root, worker = call.root, call.worker
    with patch.dict(os.environ, HOLBUILD_TEST_BEFORE_READ_ONLY="1"):
        run(None)
    assert worker.outcome == "done" and worker.candidate() == expected and not worker.saved, worker.frames

    status = root / "cache-control" / "cas-put-status"
    status.write_text("503")
    try:
        run(8)
        assert worker.outcome == "done" and worker.candidate() == expected and worker.saved, worker.frames
    finally:
        status.unlink()
    handle = saved_before(worker, spec)
    assert not handle.published(root / "remote").exists()
    check_lost_state_replays(call, pins, handle, cache, expected)


def check_stalled_membership(
    url: str, remote: Path, spec: str, worker: CallCoordinator, expected: bytes, run: Callable[[], None],
) -> None:
    publishing, stalled, release = (Event() for _ in range(3))
    members = f"holbuild-cache-members-v1\n{url}\n".encode()

    class Membership(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            if publishing.is_set():
                stalled.set()
                assert release.wait(10), "the call waited for the stalled membership request"
                return
            self.send_response(200)
            self.send_header("Content-Length", str(len(members)))
            self.end_headers()
            self.wfile.write(members)

    with ThreadingHTTPServer(("127.0.0.1", 0), Membership) as server, ThreadPoolExecutor(1) as thread:
        serving = thread.submit(server.serve_forever)
        endpoint = f"http://127.0.0.1:{server.server_port}/members"
        try:
            with patch.dict(os.environ, HOLBUILD_REMOTE_CACHE_DISCOVERY_URL=endpoint), patch.object(
                worker, "on_candidate", publishing.set,
            ):
                run()
            assert stalled.is_set(), "the before-state publisher never attempted to refresh membership"
            assert worker.outcome == "done" and worker.candidate() == expected and worker.saved, worker.frames
            assert not saved_before(worker, spec).published(remote).exists()
        finally:
            release.set()
            server.shutdown()
            serving.result()


def check_refused_replay(
    call: CallFixture, pins: CallPins, install_first: Point, cache: Path, timing: Path,
) -> None:
    root, worker = call.root, call.worker
    remote = root / "remote"
    source = (root / "project" / "src" / "RecallScript.sml").read_bytes()
    start = source.index(b"Theorem recall:")
    statement = put_blob(remote / "cas", b"T")
    selector = f"statement={statement}\n" + location(install_first, f"before {start}")
    family = install_first.generation(cache).parent
    generations = set(family.glob("*.gen"))
    timing.unlink()
    call(pins, install_first, "find", selector=selector, entry="FleetTest.describe", checkout="kept")
    assert worker.outcome == "done" and worker.candidate() == b"1:T", worker.frames
    recovered = saved_before(worker, install_first.spec)
    assert set(family.glob("*.gen")) - generations == {recovered.generation(cache)}
    assert "name=call-replay-deps\tstatus=fail" in timing.read_text()
    call(pins, recovered, "find", entry="FleetTest.describe")
    assert worker.outcome == "done" and not worker.replayed and worker.candidate() == b"1:T", worker.frames

def edit_claim(point: Point, checkout: str, source: bytes) -> CallClaim:
    attempt = UUID(point.field("lease"))
    invocation = uuid4()
    request = (
        f"holbuild-edit-check-v1\ninvocation={invocation}\ntheory=marked:OverlapTheory\n"
        f"action={point.field('action')}\nattempt={attempt}\ncheckout={checkout}\n"
        f"record={sha256(b'overlap checkout record').hexdigest()}\nfile={sha256(source).hexdigest()}\n"
        f"source={source.hex()}\nprepare=false\n"
    )
    return CallClaim(invocation, uuid4(), attempt, point.spec, request, 60, False,
                     checkout=checkout, previous_source=point.field("file"))


@dataclass(frozen=True)
class CheckedEdit:
    used_state: str
    executions: int

    @classmethod
    def read(cls, payload: bytes) -> "CheckedEdit":
        result = json.loads(payload)
        assert result["verdict"] == "passed", result
        return cls(result["used_state"], result["statistics"]["executions"])


def check_overlapping_edit(
    solver: CallCoordinator, editor: CallCoordinator,
    run_solver: Callable[[], None], run_edit: Callable[[], None], open_old_handles: Callable[[], None],
) -> None:
    solving, editing, release_solver, release_edit = (Event() for _ in range(4))
    verdicts: list[bytes] = []

    def hold_solver() -> None:
        solving.set()
        assert release_solver.wait(30), "edit did not finish while the old solver was active"

    def hold_edit(result: bytes) -> None:
        verdicts.append(result)
        editing.set()
        assert release_edit.wait(30), "calls could not open old handles during the edit"

    solver.on_candidate = hold_solver
    editor.on_edit_result = hold_edit
    with ThreadPoolExecutor(2) as threads:
        pending_solver = threads.submit(run_solver)
        try:
            assert solving.wait(20), solver.frames
            pending_edit = threads.submit(run_edit)
            try:
                assert editing.wait(20), editor.frames
                payload, = verdicts
                verdict = CheckedEdit.read(payload)
                assert verdict.used_state and verdict.executions == 1, verdict
                assert not pending_solver.done() and not pending_edit.done()
                open_old_handles()
            finally:
                release_edit.set()
                pending_edit.result()
        finally:
            release_solver.set()
            pending_solver.result()
    assert solver.outcome == editor.outcome == "done", (solver.frames, editor.frames)


def check_starting_record(
    call: CallFixture, pins: CallPins, hole: Point, index: Path, timing: Path, checkout: str, phase: str,
) -> None:
    worker = call.worker
    statement = put_blob(call.root / "remote" / "cas", b"T")
    selector = f"statement={statement}\n" + location(hole, f"before {hole.field('decl_start')}")
    record = index.read_text()
    without_inputs = "".join(line for line in record.splitlines(keepends=True)
                             if not line.startswith("spec-deps="))
    with_tool_cache = record.replace("spec-option ", "spec-option option\\stool-cache=old-tools\nspec-option ", 1)
    try:
        for text in (without_inputs, with_tool_cache):
            index.write_text(text)
            timing.unlink()
            call(pins, hole, "find", selector=selector, checkout=checkout)
            assert f"name=call-replay-{phase}\tstatus=ok" in timing.read_text()
            assert worker.outcome == "done" and not worker.saved, worker.frames
    finally:
        index.write_text(record)


def check_handles_during_edit(call: CallFixture, overlap_spec: str, url: str, timing: Path) -> None:
    root, worker = call.root, call.worker
    worker_args, releases = call.worker_args, call.releases
    remote = root / "remote"
    with patch.dict(os.environ, HOLBUILD_CACHE=str(root / "worker-overlap")), closing(
        CallPins(root / "worker-overlap", worker)
    ) as pins:
        checkout = sha256(b"overlap").hexdigest()
        hole = Point(overlap_spec, (root / "overlap.handles").read_text().strip())
        source = (root / "project" / "src" / "OverlapScript.sml").read_bytes()
        boundary = source.index(b"Theorem edited:")
        selector = location(hole, f"before {boundary}")
        statement = put_blob(remote / "cas", b"T")
        selector = f"statement={statement}\n" + selector
        call(pins, hole, "find", selector=selector, checkout=checkout)
        assert worker.outcome == "done", worker.frames
        old_before = saved_before(worker, overlap_spec)

        index, = (root / "worker-overlap" / "checkpoint-store" / "checked-index.lease").glob("checked-*/current")
        check_starting_record(call, pins, hole, index, timing, checkout, "context")
        seed = edit_claim(hole, checkout, source.replace(b"ALL_TAC >> cheat", b"simp[]"))
        with closing(CallCoordinator(url)) as solver, closing(CallCoordinator(url)) as editor, closing(
            CallPins(root / "worker-overlap", solver)
        ) as solver_pins, closing(CallPins(root / "worker-overlap", editor)) as edit_pins:
            def run_edit() -> None:
                assert not run_call(
                    editor, worker_args, releases, Protection(None, None),
                    seed, edit_pins, Phases(), time.monotonic(), received=time.monotonic(),
                )

            def open_old_handles() -> None:
                for point in (hole, old_before):
                    call(pins, point, "ACCEPT_TAC TRUTH", checkout=checkout)
                    assert worker.outcome == "done" and not worker.replayed, worker.frames
                    assert ("checked", b"ACCEPT_TAC TRUTH") in worker.frames

            check_overlapping_edit(
                solver, editor,
                lambda: call(solver_pins, old_before, "find", checkout=checkout, coordinator=solver),
                run_edit, open_old_handles,
            )


def check_excluded_inputs(call: CallFixture, cache: Path) -> None:
    root, worker = call.root, call.worker
    with closing(CallPins(cache, worker)) as pins:
        for option in ("scratch", "tool-cache", "extra-input", "extra-output"):
            name = f"before-{option}"
            spec = (root / f"{name}.spec").read_text().strip()
            point = Point(spec, (root / f"{name}.handles").read_text().strip())
            call(pins, point, "find", selector=location(point, f"before {point.field('decl_start')}"))
            assert worker.outcome == "done" and not worker.saved, (option, worker.frames)



def check_resumed_build_calls(call: CallFixture, spec: str, handles: str, cache: Path, timing: Path) -> None:
    points = {(point.field("kind"), point.field("decl")): point
              for point in (Point(spec, line) for line in handles.splitlines())}
    # A resumed build carried the first hole over; the other two states are its own.
    hole = points["hole", "holed"]
    goals = [(hole, "p ⇒ p*"), (points["hole", "later"], "q ⇒ q*"), (points["failed", "last"], "T*")]
    source = (call.root / "project" / "src" / "ResumedScript.sml").read_bytes()
    # Past the failing step there is nothing to replay to.
    before_last, before_first = (source.index(b"Theorem " + name + b":") for name in (b"last", b"holed"))
    with patch.dict(os.environ, HOLBUILD_CACHE=str(cache)), closing(CallPins(cache, call.worker)) as pins:
        for point, goal in goals:
            call(pins, point, "find", entry="FleetTest.inspect", checkout="kept")
            assert call.worker.outcome == "done" and not call.worker.replayed, call.worker.frames
            assert call.worker.candidate() == goal.encode(), (call.worker.candidate(), call.worker.frames)
        for place, phase in ((f"before {before_last}", "call-replay-context"),
                             (f"before {before_first}", "call-replay-deps")):
            timing.unlink()
            call(pins, hole, "find", selector=location(hole, place), entry="FleetTest.describe", checkout="kept")
            assert call.worker.outcome == "done" and call.worker.replayed, call.worker.frames
            phases = timing.read_text()
            assert f"name={phase}\tstatus=ok" in phases, phases


def main(
    binary: str, url: str, root: Path, point: Point, unrelated: Point, replay_spec: str, changed_spec: str,
    retained_spec: str, passing_spec: str, install_first_spec: str, overlap_spec: str,
    prepare_spec: str, prepare_lease: str, output_spec: str, output_lease: str, config_spec: str, config_lease: str,
    resumed_spec: str, resumed_handles: str,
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
    module = put_blob(remote / "cas", (root / "FleetTest.pmo").read_bytes())
    library = put_blob(remote / "cas", b"prepared library")
    data = put_blob(remote / "cas", b"call input")
    worker = CallCoordinator(url)
    releases = Releases(str(root / "releases"), "", url, None, baked_root=str(baked), drain=worker.drain)
    worker_args = argparse.Namespace(max_heap=1000, cooperate_dir=None, cache_limit_gb=4, cache_min_free_gb=0)

    call = CallFixture(root, worker, worker_args, releases, module, library, data)

    def check_before_build_result(
        name: str, theory: str, spec: str, lease: str, *, prepare: bool, staged_inputs: bool = False,
    ) -> None:
        result = root / f"{name}.result"
        receipt = parse_result(result.read_text())
        assert receipt.proof_source is not None and receipt.proof_attempt is not None
        file, deps = receipt.proof_source.file, receipt.proof_source.deps
        saved = Point(spec, f"\tfile={file}\tdeps={deps}\tlease={lease}")
        kept_cache = root / f"worker-{name}"
        heaps = list((kept_cache / "checkpoint-store").glob("probe-deps-*/deps_loaded.save"))
        assert bool(heaps) == (prepare or staged_inputs), heaps
        if prepare:
            offer = PreparationSource.from_result(str(result))
            index, = (kept_cache / "checkpoint-store" / "checked-index.lease").glob("checked-*/current")
            generation, = (row.removeprefix("run=") for row in index.read_text().splitlines() if row.startswith("run="))
            assert offer == PreparationSource(file, receipt.proof_attempt, spec, generation), offer
            with TemporaryDirectory(dir=root) as directory:
                work = Path(directory)
                (work / "request").write_text(offer.file)
                (work / "checkout").write_text("kept")
                shutil.copyfile(kept_cache / "blobs" / spec, work / "spec")
                cooperate = work / "memory"
                cooperate.mkdir()
                subprocess.run(
                    [binary, "--remote-cache", url, "--cooperate-dir", str(cooperate), "--machine-max-mem", "128",
                     "--child-charge", "64", "exec-call", spec, offer.attempt, "--prepare-edit", "64"],
                    cwd=work, env={**os.environ, "HOLBUILD_CACHE": str(kept_cache)}, check=True, timeout=40,
                )
                evidence = (work / "preparation-results").read_text().splitlines()
                assert evidence[-1] == "finished" and any(row.startswith("retained ") for row in evidence), evidence
        source = (root / "project" / "src" / f"{theory}Script.sml").read_bytes()
        boundary = source.index(b"Theorem target:")
        statement = put_blob(remote / "cas", b"T")
        selector = (
            f"checked-file={file}\nchecked-deps={deps}\naction={receipt.input_key}\n"
            f"attempt={receipt.proof_attempt}\nlocation=before {boundary}\nstatement={statement}\n"
        )
        timing_log = root / f"{name}-before.timing"
        with (patch.dict(os.environ, HOLBUILD_CACHE=str(kept_cache), HOLBUILD_TIMING_LOG=str(timing_log)),
              closing(CallPins(kept_cache, worker)) as pins):
            for _ in range(2):
                timing_log.unlink(missing_ok=True)
                call(pins, saved, "find", selector=selector, entry="FleetTest.describe", checkout="kept")
                assert worker.outcome == "done" and worker.candidate() == b"1:T", worker.frames
                if prepare:
                    assert "name=call-replay-context\tstatus=ok" in timing_log.read_text()

    check_before_build_result("prepare", "Prepare", prepare_spec, prepare_lease, prepare=True)
    check_before_build_result("with-output", "WithOutput", output_spec, output_lease, prepare=False)
    check_before_build_result("config", "Config", config_spec, config_lease, prepare=False, staged_inputs=True)

    generation = point.generation(cache)
    assert generation.parent != unrelated.generation(cache).parent
    assert not generation.exists()
    published = point.published(remote)
    assert published.is_file()
    tactic = b"ACCEPT_TAC TRUTH"
    evictable = cache / "actions" / "unused-call-cache-entry"
    sweep = Sweep(binary, generation, unrelated.generation(cache), evictable)
    cached_module, cached_library = cache / "blobs" / module, cache / "blobs" / library
    with closing(CallPins(cache, worker)) as pins:
        check_waiting_reservation(root, worker_args,
                                  lambda: check_default_timing(worker, lambda: call(pins, point, "find"), tactic))
        assert generation.is_file()
        # The coordinator dispatches the producer's compiled module as a digest.
        (cache / "blobs" / module).unlink()
        forbidden = root / "cache-control" / f"cas-get-status-{module}"
        forbidden.write_text("403")
        try:
            call(pins, point, "find")
            assert worker.outcome == "unavailable" and not worker.frames, worker.detail
            assert worker.detail is not None and module in worker.detail, worker.detail
        finally:
            forbidden.unlink()
        module_path = remote / "cas" / module
        module_bytes = module_path.read_bytes()
        module_path.write_bytes(b"bad bytes")
        try:
            call(pins, point, "find")
            assert worker.outcome == "unavailable" and not worker.frames, worker.detail
            assert worker.detail is not None and module in worker.detail, worker.detail
        finally:
            module_path.write_bytes(module_bytes)
        check_input_cache(cache, remote, data, worker, tactic, lambda arguments: call(pins, point, arguments))
        check_large_input_copy(cache, remote, worker, tactic,
                               lambda digest: call(pins, point, "write-large-input", input_sha=digest))
        tmpfs = Path("/dev/shm")
        cross_mount = tmpfs.is_dir() and os.access(tmpfs, os.W_OK) and tmpfs.stat().st_dev != cache.stat().st_dev
        scratch_parent = tmpfs if cross_mount else root

        def call_with_module(arguments: str) -> None:
            call(pins, point, arguments)
            assert worker.outcome == "done" and worker.frames == [("candidate", tactic)]

        check_module_staging(
            worker, worker_args, call_with_module, cached_module, cached_library, cache / "blobs" / data,
            scratch_parent, evictable,
        )

        worker_args.cache_limit_gb = 0
        # Subsequent calls must use this worker's saved copy.
        published.unlink()
        sweep.stage_pressure()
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

        failing_input = put_blob(remote / "cas", b"input for the cancelled call")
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
        hole = "hole " + " ".join(unrelated.field(key) for key in ("decl_start", "path", "span", "visit"))
        call(pins, unrelated, "find", selector=location(unrelated, hole), entry="FleetTest.describe")
        assert worker.outcome == "done" and worker.replayed and worker.saved, worker.frames
        assert any(kind == "replay-us" and int(value) > 0 for kind, value in worker.frames)
        replayed = Point(unrelated.spec, next(value.decode().strip() for kind, value in worker.frames if kind == "saved"))
        assert replayed.generation(cache).is_file()
        call(pins, unrelated, "find", selector=location(unrelated,
             f"hole {unrelated.field('decl_start')} - {unrelated.field('span')} 1"), entry="FleetTest.describe")
        assert worker.outcome == "done", worker.frames
        assert worker.saved, worker.frames
        call(pins, replayed, "find", entry="FleetTest.describe")
        assert worker.outcome == "done" and not worker.replayed, worker.frames
        call(pins, unrelated, "find", selector=location(unrelated, "end"), entry="FleetTest.describe")
        assert worker.outcome == "done" and worker.replayed and worker.saved, worker.frames
        call(pins, Point(changed_spec, unrelated.handle), "find", selector=location(unrelated, hole))
        assert worker.outcome == "stale_handle", worker.outcome
        call(pins, unrelated, "find",
             selector=location(unrelated, f"step {unrelated.field('decl_start')} step:999 - 1"))
        assert worker.outcome == "unavailable" and all(kind != "refused" for kind, _ in worker.frames), worker.frames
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
        statement = put_blob(remote / "cas", b"~F")
        header = f"statement={statement}\n"
        base = repeated[0]
        inner = f"hole {base.field('decl_start')} - {base.field('span')} 1"
        call(pins, base, "find", selector=location(base, inner))
        assert worker.outcome == "unavailable", worker.frames
        assert ("refused", b"changes_state") not in worker.frames, worker.frames
        # Stop at a real declaration boundary before the failing tactic changes the ref.
        call(pins, base, "find", selector=header + location(base, f"before {before_changes}"),
             entry="FleetTest.observe")
        assert worker.outcome == "done" and ("candidate", "2:¬F".encode()) in worker.frames, worker.frames
        check_before_restores(call, pins, base, header + location(base, f"before {before_changes}"), cache, url)
        call(pins, base, "find", selector=header + location(base, f"before {before_after}"),
             entry="FleetTest.observe")
        assert worker.outcome == "failed" and ("refused", b"changes_state") in worker.frames, worker.frames
        assert not worker.saved, worker.frames

        # Skipping proofs leaves the script's initial value intact. The first solver
        # sets it to 100 in its own process, which the second must never observe.
        earlier = source.index(b"Theorem repeated:")
        def try_first_before(wall_s: int | None) -> None:
            call(pins, base, "find", selector=header + location(base, f"before {earlier}"),
                 entry="FleetTest.observe", wall_s=wall_s)

        check_optional_before_save(call, pins, base.spec, cache, "0:¬F".encode(), try_first_before)
        check_stalled_membership(
            url, remote, base.spec, worker, "0:¬F".encode(),
            lambda: call(pins, base, "wait-for-refresh", selector=header + location(base, f"before {earlier}"),
                         entry="FleetTest.observe", wall_s=38),
        )
        combined = header + "placeholders=true\n" + location(base, f"before {earlier}", f"before {before_after}")
        worker_args.cache_limit_gb = 4

        def call_two_stops() -> None:
            call(pins, base, "private", selector=combined, entry="FleetTest.observe")

        for scratch_parent in ((root, tmpfs) if cross_mount else (root,)):
            check_replay_module_eviction(worker, cached_module, cached_library, scratch_parent, call_two_stops)
        call(pins, base, "find", selector=location(base, f"step {base.field('decl_start')} step:0 - 1"),
             entry="FleetTest.describe")
        assert worker.outcome == "done" and worker.saved, worker.frames

        passing = Point(passing_spec, (root / "passing.handles").read_text().strip())
        source = (root / "project" / "src" / "PassingScript.sml").read_bytes()
        locations = (
            span_visit(source, "single_branch", b"simp[]"),
            span_visit(source, "branch_chain", b"ALL_TAC >> simp[]"),
            span_visit(source, "chain_segment", b"conj_tac >> ALL_TAC"),
            span_visit(source, "each_visit", b"strip_tac >> CONJ_TAC", count=2),
            span_visit(source, "unsplit", b"cheat"),
        )
        call(pins, passing, "find", selector=location(passing, locations[0]), entry="FleetTest.inspect")
        assert worker.outcome == "done", worker.frames
        step = worker.candidate()
        assert step == b"T*"
        call(pins, passing, "find", entry="FleetTest.inspect")
        assert worker.outcome == "done", worker.frames
        hole_result = worker.candidate()
        check_replay_after_cheat_saves_nothing(call, pins, header, cache)

    kept = root / "worker-retained"
    retained = Point(retained_spec, (root / "retained.handles").read_text().strip())
    worker_args.cache_limit_gb = 1000

    with patch.dict(os.environ, HOLBUILD_CACHE=str(kept)), closing(CallPins(kept, worker)) as pins:
        def replay_retained(place: str, outcome: str) -> str:
            timing.unlink()
            call(pins, retained, "find", selector=location(retained, place),
                 entry="FleetTest.describe", checkout="kept")
            assert worker.outcome == outcome and worker.replayed, worker.frames
            return timing.read_text()

        phases = replay_retained("end", "done")
        assert "name=call-replay-context\tstatus=ok" in phases, phases
        assert phases.count("name=call-hydrate\t") == 1, phases
        assert worker.candidate() == b"0:T", worker.frames

        # The requested dependency key is checked on the worker before a child starts.
        timing.unlink()
        correct_deps = retained.field("deps")
        wrong_deps = "0" * len(correct_deps)
        assert wrong_deps != correct_deps
        stale = Point(retained_spec, retained.handle.replace(f"\tdeps={correct_deps}", f"\tdeps={wrong_deps}"))
        call(pins, stale, "find", selector=location(stale, "end"), checkout="kept")
        assert worker.outcome == "stale_handle" and not worker.frames, worker.frames
        phases = timing.read_text()
        assert "name=call-hydrate\t" in phases and "name=call-start-hol\t" not in phases, phases

        retained_text = (remote / "cas" / retained_spec).read_text()
        [(dependency, parent_key)] = (
            (fields[3], fields[4]) for line in retained_text.splitlines()
            if (fields := line.split())[:2] == ["dep", "theory"] and fields[2].endswith(":ATheory")
        )
        def check_dependency_retry(position: str, outcome: FinishOutcome, tries: int) -> None:
            timing.unlink()
            call(pins, retained, f"{position}\n../action/{dependency}.sig",
                 selector=location(retained, "end"), entry="FleetTest.needs_dependency", checkout="kept")
            assert worker.outcome == outcome, worker.frames
            assert worker.candidate() == b"dependency fixture", worker.frames
            phases = timing.read_text()
            assert phases.count("name=call-start-hol\t") == tries, phases
            assert phases.count("name=call-hydrate\t") == tries, phases

        check_dependency_retry("before", "done", 2)
        check_dependency_retry("after", "failed", 1)
        recall = (root / "project" / "src" / "RecallScript.sml").read_bytes()
        miss = span_visit(recall, "recall", b"cheat", count=2)
        phases = replay_retained(miss, "unavailable")
        assert "name=call-replay-deps\tstatus=ok" in phases, phases
        assert phases.count("name=call-start-hol\t") == 1, phases
        store = kept / "checkpoint-store"
        index, = (store / "checked-index.lease").glob("checked-*/current")
        index_text = index.read_text()
        evidence = index_text.splitlines()
        saved_context, = (line.split()[5] for line in evidence if line.startswith("context-ref "))
        damaged = [
            line.rsplit(" ", 1)[0] + " truncated" if line.startswith("context-ref ") else line
            for line in evidence
        ]
        try:
            index.write_text("\n".join([*damaged, "modules truncated abc", ""]))
            phases = replay_retained("end", "done")
            assert "name=call-replay-deps\tstatus=ok" in phases, phases
        finally:
            index.write_text(index_text)
        preload_family, = (line.removeprefix("preload_family=") for line in evidence if line.startswith("preload_family="))
        context_file = store / retained.field("family") / saved_context
        # A readable state with the wrong parent passes module inspection but cannot load in the hierarchy.
        context_file.unlink()
        context_file.hardlink_to(store / preload_family / "deps_loaded.save")
        phases = replay_retained("end", "done")
        assert "name=call-replay-context\tstatus=fail" in phases, phases
        assert "name=call-replay-deps\tstatus=ok" in phases, phases
        # A loadable deps heap with stale parents saves a hole before the
        # end-of-script call rejects it. Only the retry may publish handles.
        current_candidate = worker.candidate()
        saved_points = sum(kind == "saved" for kind, _ in worker.frames)
        assert saved_points > 0, worker.frames
        original_heap = store / preload_family / "deps_loaded.save"
        replacement_heap, = (root / "worker-replaced-parent" / "checkpoint-store").glob("probe-deps-*/deps_loaded.save")
        backup = original_heap.with_suffix(".original")
        original_heap.rename(backup)
        try:
            index.write_text("\n".join([*damaged, "modules truncated abc", ""]))
            original_heap.hardlink_to(replacement_heap)
            timing.unlink()
            install_first = Point(install_first_spec, retained.handle)
            call(pins, install_first, "find", selector=location(install_first, "end"),
                 entry="FleetTest.describe", checkout="kept")
            assert worker.outcome == "done", worker.frames
            assert worker.candidate() == current_candidate, worker.frames
            assert sum(kind == "replay-us" for kind, _ in worker.frames) == 1, worker.frames
            assert sum(kind == "saved" for kind, _ in worker.frames) == saved_points, worker.frames
            phases = timing.read_text()
            assert phases.count("name=call-hydrate\t") == 1, phases
            assert phases.count("name=call-start-hol\t") == 2, phases
            assert "name=call-replay-deps\tstatus=fail" in phases, phases

            check_refused_replay(call, pins, install_first, kept, timing)
        finally:
            backup.replace(original_heap)
            index.write_text(index_text)

        check_starting_record(call, pins, retained, index, timing, "kept", "deps")

        # Publish a different output under the direct parent's input key.
        wire_key = sha256(f"holbuild-remote-ac-v1\n{parent_key}\n".encode()).hexdigest()
        entry = remote / "ac" / wire_key
        original = entry.read_bytes()
        marker = b"manifest-text-v1\n"
        header, manifest = original.split(marker, 1)
        old, = (line.split()[2] for line in manifest.splitlines() if line.startswith(b"blob sig "))
        contents = (remote / "cas" / old.decode()).read_bytes()
        new = put_blob(remote / "cas", contents + b"\n").encode()
        replaced = manifest.replace(b"blob sig " + old, b"blob sig " + new)
        # The action envelope checks the digest, and the metadata gives the blob size.
        header = header.replace(old + b" " + str(len(contents)).encode(),
                                new + b" " + str(len(contents) + 1).encode())
        header = header.replace(sha256(manifest).hexdigest().encode(), sha256(replaced).hexdigest().encode())
        try:
            entry.write_bytes(header + marker + replaced)
            timing.unlink()
            call(pins, retained, "find", selector=location(retained, "end"), checkout="kept")
            assert worker.outcome == "stale_handle" and not worker.frames, worker.frames
            phases = timing.read_text()
            assert phases.count("name=call-hydrate\t") == 2 and "name=call-start-hol\t" not in phases, phases
        finally:
            entry.write_bytes(original)

    check_handles_during_edit(call, overlap_spec, url, timing)
    check_excluded_inputs(call, cache)
    check_resumed_build_calls(call, resumed_spec, resumed_handles, root / "worker-resumed", timing)

    worker.close()
    assert not (kept / "action").exists()
    if os.environ.get("HOLBUILD_KEEP_TEST_LOGS") != "all":
        shutil.rmtree(cache / "checkpoint-store")
    check_local_replay(binary, root, locations, (step, hole_result))


if __name__ == "__main__":
    (binary, url, root, spec, handle, other_spec, other_handle, replay_spec, changed_spec,
     retained_spec, passing_spec, install_first_spec, overlap_spec, prepare_spec, prepare_lease, output_spec, output_lease,
     config_spec, config_lease, resumed_spec, resumed_handles) = sys.argv[1:]
    main(binary, url, Path(root), Point(spec, handle), Point(other_spec, other_handle),
         replay_spec, changed_spec, retained_spec, passing_spec, install_first_spec, overlap_spec,
         prepare_spec, prepare_lease, output_spec, output_lease, config_spec, config_lease,
         resumed_spec, resumed_handles)
