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
from tempfile import TemporaryDirectory
from unittest.mock import patch
from uuid import UUID, uuid4

from holbuild_checkout import CheckoutRecord, edit_check_request
from remote_exec.call_work import CallClaim, FinishOutcome, FrameKind, PreparationUpdate
from remote_exec.formats import parse_result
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
        return True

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

    def saved_point(self, spec: str) -> Point:
        handle, = (body for kind, body in self.frames if kind == "saved")
        return Point(spec, handle.decode().strip())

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
    assert worker.outcome == "done" and worker.frames == [("candidate", tactic)], (
        worker.outcome, worker.detail, worker.frames
    )
    assert worker.phase_ms is not None
    assert {
        "call-inputs", "call-start-hol", "call-load-state", "call-first-result", "call-deliver-result"
    } <= worker.phase_ms.keys()


def span_visit(source: bytes, theorem: str, tactic: bytes, *, count: int = 1, kind: str = "step") -> str:
    declaration = source.index(f"Theorem {theorem}:".encode())
    proof = source.index(b"Proof", declaration) + len(b"Proof")
    body = source[proof:source.index(b"QED", proof)].lstrip()
    span_start = body.index(tactic)
    return f"{kind} {declaration} - {span_start}-{span_start + len(tactic)} {count}"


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


def location(saved: Point, *places: str) -> str:
    return (
        f"checked-file={saved.field('file')}\nchecked-deps={saved.field('deps')}\n"
        f"action={saved.field('action')}\nattempt={saved.field('lease')}\n"
        + "".join(f"location={place}\n" for place in places)
    )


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


def check_before_saved(
    call: Callable[[Point, str, str | None, str], None], worker: CallCoordinator,
    base: Point, boundary: str, start: int, statement: str, cache: Path, remote: Path,
) -> None:
    call(base, "fail", statement + boundary, "FleetTest.observe")
    assert worker.outcome == "failed", worker.frames
    assert worker.detail is not None and "NO_TAC" in worker.detail, worker.detail
    saved_before = worker.saved_point(base.spec)
    assert saved_before.field("kind") == "before"
    assert saved_before.field("decl_start") == str(start)
    assert saved_before.field("goals") == "1" and saved_before.field("goal") == ""
    assert saved_before.generation(cache).is_file()

    call(saved_before, "find", None, "FleetTest.observe")
    assert worker.outcome == "done" and worker.candidate() == "2:¬F".encode(), worker.frames
    assert not worker.replayed and all(kind != "replay-us" for kind, _ in worker.frames), worker.frames

    other = put_blob(remote / "cas", b"~(F)")
    call(base, "find", f"statement={other}\n" + boundary, "FleetTest.describe")
    assert worker.candidate() == "1:¬F".encode(), worker.frames
    different = worker.saved_point(base.spec)
    assert different.field("point") != saved_before.field("point")

    call(base, "find", boundary, "FleetTest.describe")
    assert worker.outcome == "done" and worker.candidate() == b"0:T", worker.frames

    saved_before.generation(cache).unlink()
    saved_before.published(remote).unlink()
    call(saved_before, "find", None, "FleetTest.run")
    assert worker.outcome == "unavailable" and not worker.replayed, worker.frames


def kept_index(store: Path) -> list[str]:
    index, = (store / "checked-index.lease").glob("checked-*/current")
    return index.read_text().splitlines()


def context_files(evidence: list[str], family: Path) -> dict[int, Path]:
    rows = (line.split() for line in evidence if line.startswith(("context ", "context-ref ")))
    return {int(fields[3]): family / fields[5] for fields in rows}


def check_nearest_context(
    store: Path, family: str, early: int, before: int, replay: Callable[[str, str, str], str],
) -> None:
    evidence = kept_index(store)
    contexts = context_files(evidence, store / family)
    assert any(early < boundary <= before for boundary in contexts), evidence
    earliest, = (path for boundary, path in contexts.items() if boundary <= early)
    phases = replay(f"before {before}", "done", "FleetTest.nearest")
    assert "name=call-replay-context\tstatus=ok" in phases, phases

    preload_family, = (line.removeprefix("preload_family=") for line in evidence if line.startswith("preload_family="))
    earliest.unlink()
    earliest.hardlink_to(store / preload_family / "deps_loaded.save")
    place = f"before {early}"
    phases = replay(place, "done", "FleetTest.describe")
    assert "name=call-replay-context\tstatus=fail" in phases, phases
    assert "name=call-replay-deps\tstatus=ok" in phases, phases
    earliest.unlink(missing_ok=True)
    phases = replay(place, "done", "FleetTest.describe")
    assert "name=call-replay-context\t" not in phases, phases
    assert "name=call-replay-deps\tstatus=ok" in phases, phases


def check_damaged_context_index(store: Path, replay: Callable[[], str]) -> None:
    index, = (store / "checked-index.lease").glob("checked-*/current")
    original = index.read_text()
    evidence = original.splitlines()
    assert any(line.startswith("context-ref ") for line in evidence), evidence
    damaged = [
        line.rsplit(" ", 1)[0] + " truncated" if line.startswith("context-ref ") else line
        for line in evidence
    ]
    try:
        index.write_text("\n".join([*damaged, "modules truncated abc", ""]))
        phases = replay()
        assert "name=call-replay-deps\tstatus=ok" in phases, phases
    finally:
        index.write_text(original)


def check_staged_input_context(
    store: Path, family: str, input_receipt: Path, read_input: int, before: int, replay: Callable[[str, str], str],
) -> None:
    captured = input_receipt.read_text().strip()
    assert captured and not Path(captured).exists(), captured
    contexts = context_files(kept_index(store), store / family)
    assert any(boundary <= read_input for boundary in contexts), contexts
    for boundary, path in contexts.items():
        if boundary > read_input:
            path.unlink()
    phases = replay(f"before {before}", "done")
    assert "name=call-replay-context\t" not in phases, phases
    assert "name=call-replay-deps\t" not in phases, phases


def check_replayed_output(
    root: Path, worker: CallCoordinator, replay: Callable[[CallPins, Point, str, str, str], str],
) -> None:
    cache = root / "worker-output-recall"
    point = Point((root / "output-recall.spec").read_text().strip(),
                  (root / "output-recall.handles").read_text().splitlines()[0])
    before = f"before {point.field('decl_start')}"
    with patch.dict(os.environ, HOLBUILD_CACHE=str(cache)), closing(CallPins(cache, worker)) as pins:
        for _ in range(2):
            replay(pins, point, before, "done", "FleetTest.read_output")
            assert worker.candidate() == b"replayed output", worker.frames
            assert not worker.saved, worker.frames


def check_optional_publication(root: Path, worker: CallCoordinator, call: Callable[[], None]) -> None:
    status = root / "cache-control" / "cas-put-status"
    requests = root / "server" / "requests.log"
    previous = len(requests.read_text().splitlines())
    status.write_text("503")
    try:
        with patch.dict(os.environ, HOLBUILD_TEST_CACHE_RETRY_DELAYS=""):
            call()
        assert any(line.startswith("PUT /cas/") for line in requests.read_text().splitlines()[previous:])
        assert worker.outcome == "done" and worker.candidate() == b"0:T" and not worker.saved, worker.frames
    finally:
        status.unlink()


def source_stage_pause(pause: Path, cache: Path) -> Path:
    deadline = time.monotonic() + 25
    while not (pause / "reached").exists():
        assert time.monotonic() < deadline, "the source stage was never reached"
        time.sleep(0.02)
    stage, = (path for path in (cache / "checkpoint-store").glob("probe-source-*/.holbuild/stage/action")
              if not (path.parents[2] / "source-ready").exists())
    return stage


def prepare_source_context(binary: str, url: str, root: Path, cache: Path, *, abandon: bool = False) -> None:
    offer = json.loads((root / "source-recall.result.prepare").read_text())
    with TemporaryDirectory(dir=root, prefix="source-prepare-") as directory:
        work = Path(directory)
        (work / "request").write_text(offer["file"])
        (work / "checkout").write_text("kept")
        (work / "spec").write_bytes((cache / "blobs" / offer["spec"]).read_bytes())
        (work / "memory").mkdir()
        command = [binary, "--remote-cache", url, "--cooperate-dir", str(work / "memory"),
                   "--machine-max-mem", "128", "--child-charge", "64",
                   "exec-call", offer["spec"], offer["attempt"], "--prepare-edit", "64"]
        if abandon:
            check_abandoned_source(binary, work, cache, command)
        else:
            result = subprocess.run(command, env={**os.environ, "HOLBUILD_CACHE": str(cache)},
                                    cwd=work, capture_output=True, text=True, timeout=45)
            assert result.returncode == 0, (result.stdout, result.stderr)
            evidence = (work / "preparation-results").read_text().splitlines()
            assert evidence[-1] == "finished" and any(row.startswith("retained ") for row in evidence), evidence


def check_abandoned_source(binary: str, work: Path, cache: Path, command: list[str]) -> None:
    checkpoint_store = cache / "checkpoint-store"

    def sweep() -> None:
        subprocess.run([binary, "gc", "--cache-only"], env={**os.environ, "HOLBUILD_CACHE": str(cache)},
                       check=True, timeout=15)

    retained = set(checkpoint_store.glob("probe-source-*/source-ready"))
    assert retained, checkpoint_store
    with subprocess.Popen(command, cwd=work, env={**os.environ, "HOLBUILD_CACHE": str(cache),
                          "HOLBUILD_TEST_CALL_SOURCE_STAGE_PAUSE": str(work)}) as process:
        try:
            stage = source_stage_pause(work, cache)
            sweep()
            assert stage.is_dir(), "cache maintenance removed the active preparation"
        finally:
            process.kill()
    assert stage.is_dir()
    sweep()
    assert not stage.parents[2].exists()
    assert all(path.is_file() for path in retained)


def while_source_is_staged(root: Path, cache: Path, run: Callable[[], None], touch: Callable[[Path], None]) -> None:
    with TemporaryDirectory(dir=root, prefix="source-paused-") as directory:
        pause = Path(directory)
        with patch.dict(os.environ, HOLBUILD_TEST_CALL_SOURCE_STAGE_PAUSE=str(pause)):
            with ThreadPoolExecutor(max_workers=1) as executor:
                running = executor.submit(run)
                try:
                    touch(source_stage_pause(pause, cache))
                finally:
                    (pause / "release").touch()
                running.result(timeout=45)


def run_source_action(
    binary: str, url: str, root: Path, cache: Path, name: str, *, share: bool = True, save_contexts: bool = False,
) -> Point:
    spec = (root / f"{name}.spec").read_text().strip()
    result_file = root / f"{name}.result"
    result = subprocess.run(
        [binary, "--remote-cache", url, "exec-action", spec, "--checkout", "kept",
         "--cache-limit-gb", "1000", "--result", str(result_file), *(["--share-deps-heap"] if share else [])],
        env={**os.environ, "HOLBUILD_CACHE": str(cache),
             "HOLBUILD_PROBE_LEASE": str(uuid4()), "HOLBUILD_CHECKPOINT_EVERY_CONTEXT": str(int(save_contexts))},
        cwd=root / "cwd-source-recall", capture_output=True, text=True, timeout=45,
    )
    (root / f"{name}.worker.log").write_text(result.stdout + result.stderr)
    assert result.returncode == 0, (result.stdout, result.stderr)
    receipt = parse_result(result_file.read_text())
    assert receipt.status == "built" and receipt.log_sha256 is not None, receipt
    log = (root / "remote" / "cas" / receipt.log_sha256).read_text()
    handle = next(line for line in log.splitlines() if line.startswith("holbuild probe-point\t"))
    return Point(spec, handle)


def checked_source_rows(cache: Path, point: Point) -> list[str]:
    store = cache / "checkpoint-store"
    indexes = (path.read_text().splitlines() for path in (store / "checked-index.lease").glob("checked-*/current"))
    rows, = (rows for rows in indexes if f"family={point.field('family')}" in rows)
    return rows


def source_preload_family(rows: list[str]) -> str:
    preload, = (line.removeprefix("preload_family=") for line in rows
                if line.startswith("preload_family="))
    return preload


def check_scoped_source_heap(cache: Path, point: Point) -> None:
    store = cache / "checkpoint-store"
    preload = source_preload_family(checked_source_rows(cache, point))
    assert preload.startswith("probe-source-deps-"), preload
    assert not list(store.glob("probe-portable-deps-*/deps_loaded.save"))
    assert not list(store.glob("probe-deps-*/deps_loaded.save"))
    heap, = store.glob("probe-source-deps-*/deps_loaded.save")
    sidecar = heap.with_suffix(".save.source")
    script, = store.glob("probe-source-*/.holbuild/stage/action/src/nested/SourceRecallScript.sml")
    assert sha256(script.read_bytes()).hexdigest() == point.field("file")
    assert sidecar.is_file()
    assert point.generation(cache).is_file()


def check_source_handle(
    worker: CallCoordinator, point: Point, cache: Path,
    call: Callable[[Point, str | None, str, str], None],
    boundary: str, mode: str, *, fresh_store: bool = False,
) -> None:
    call(point, boundary, "FleetTest.read_source", mode)
    assert worker.outcome == "done" and worker.replayed, worker.frames
    handle = worker.saved_point(point.spec)
    result = worker.candidate()
    paths = tuple(Path(path) for path in result.decode().splitlines())
    assert len(set(paths)) == (2 if mode in ("prepared", "revised") else 1), paths
    store = cache / "checkpoint-store"
    for path in set(paths):
        assert path.parts[-3:] == ("src", "nested", "SourceRecallScript.sml"), path
        if path.exists():
            assert path.is_relative_to(store.resolve()), path
            path.unlink()

    if mode == "prepared" and not fresh_store:
        path = paths[0]
        path.write_text("(* bytes from another revision *)\n")
        family = next(parent for parent in path.parents if parent.parent == store.resolve())
        with (family / "source-view").open("rb") as lock:
            fcntl.flock(lock, fcntl.LOCK_SH)
            call(handle, None, "FleetTest.read_source", mode)
            assert worker.outcome == "unavailable" and not worker.replayed, worker.frames
            assert "another revision" in path.read_text()

    if fresh_store:
        store.rename(cache / "checkpoint-store-before-source-reopen")
        (cache / "blobs" / point.field("file")).unlink(missing_ok=True)
        assert not store.exists()
    for _ in range(2):
        call(handle, None, "FleetTest.read_source", mode)
        assert worker.outcome == "done" and worker.candidate() == result, worker.frames
        assert not worker.replayed and all(kind != "replay-us" for kind, _ in worker.frames), worker.frames
        assert all(path.is_file() for path in paths), paths
        assert all("another revision" not in path.read_text() for path in paths), paths


def check_source_fetch_unavailable(
    root: Path, cache: Path, worker: CallCoordinator, point: Point, boundary: str,
    call: Callable[[Point, str | None, str, str], None],
) -> None:
    handle = worker.saved_point(point.spec)
    paths = {Path(path) for path in worker.candidate().decode().splitlines()}
    source = point.field("file")
    status = root / "cache-control" / f"cas-get-status-{source}"

    def remove_sources() -> None:
        for path in paths:
            path.unlink(missing_ok=True)
        (cache / "blobs" / source).unlink(missing_ok=True)
        status.write_text("503")

    try:
        with patch.dict(os.environ, HOLBUILD_TEST_CACHE_RETRY_DELAYS=""):
            while_source_is_staged(root, cache, lambda: call(point, boundary, "FleetTest.read_source", "prepared"),
                                   lambda _: remove_sources())
            assert worker.outcome == "done" and worker.replayed, worker.frames
            fallback = {Path(path) for path in worker.candidate().decode().splitlines()}
            skipped = paths - fallback
            assert skipped and all(not path.exists() for path in skipped)
            remove_sources()
            call(handle, None, "FleetTest.read_source", "prepared")
            assert worker.outcome == "unavailable" and not worker.frames and not worker.replayed, worker.frames
    finally:
        status.unlink(missing_ok=True)


@dataclass(frozen=True)
class SourceReplay:
    point: Point
    mode: str
    candidate: bytes

    @property
    def paths(self) -> set[Path]:
        return {Path(path) for path in self.candidate.decode().splitlines()}


def replay_source_handle(
    worker: CallCoordinator, point: Point, source: bytes, theorem: str, tactic: bytes, mode: str,
    call: Callable[[Point, str | None, str, str], None], *, kind: str = "step",
) -> SourceReplay:
    place = span_visit(source, theorem, tactic, kind=kind)
    call(point, place, "FleetTest.read_source", mode)
    assert worker.outcome == "done" and worker.replayed, (worker.frames, worker.detail)
    handle = worker.saved_point(point.spec)
    assert handle.field("kind") == kind, handle
    return SourceReplay(handle, mode, worker.candidate())


def check_reopened_sources(
    worker: CallCoordinator, replays: tuple[SourceReplay, ...], source: bytes, cache: Path,
    call: Callable[[Point, str | None, str, str], None],
) -> None:
    store = (cache / "checkpoint-store").resolve()

    def reopen(replay: SourceReplay) -> None:
        call(replay.point, None, "FleetTest.read_source", replay.mode)
        assert worker.outcome == "done" and not worker.replayed, (replay.point, worker.frames, worker.detail)
        assert worker.candidate() == replay.candidate
        for path in replay.paths:
            family = next(parent for parent in path.parents if parent.parent == store)
            with (family / "source-view").open("rb") as view:
                fcntl.flock(view, fcntl.LOCK_EX)
                assert path.read_bytes() == source

    for replay in replays:
        reopen(replay)
        for path in replay.paths:
            path.unlink()
        reopen(replay)


def check_reused_source_generation(cache: Path, first: Point, run: Callable[[], Point]) -> None:
    store = cache / "checkpoint-store"
    families = {path for path in store.glob("probe-source-*") if path.is_dir()}
    for _ in range(2):
        reused = run()
        assert reused.generation(cache) == first.generation(cache)
        assert {path for path in store.glob("probe-source-*") if path.is_dir()} == families


def check_reusable_source(
    binary: str, url: str, root: Path, cache: Path, worker: CallCoordinator, timing: Path,
    invoke: Callable[[CallPins, Point, str, str | None, str], None],
    edit: Callable[[CallPins, Point, Path, bytes], None],
) -> None:
    source_cache = root / "worker-source-recall"
    source_point = Point((root / "source-recall.spec").read_text().strip(),
                         (root / "source-recall.handles").read_text().splitlines()[0])
    source = (root / "project" / "src" / "nested" / "SourceRecallScript.sml").read_bytes()
    source_first = f"before {source.index(b'Theorem early_source:')}"
    source_last = f"before {source.index(b'Theorem late_source:')}"
    revised = (root / "source-revision.sml").read_bytes()
    revised_last = f"before {revised.index(b'Theorem late_source:')}"

    def source_call(pins: CallPins, point: Point, place: str | None, entry: str, mode: str) -> None:
        timing.unlink(missing_ok=True)
        selector = None if place is None else location(point, place)
        invoke(pins, point, mode, selector, entry)

    with closing(CallPins(cache, worker)) as pins:
        def fresh_call(point: Point, place: str | None, entry: str, mode: str) -> None:
            source_call(pins, point, place, entry, mode)
            if place is not None:
                phases = timing.read_text()
                assert "name=call-replay-context\t" not in phases and "name=call-replay-deps\t" not in phases, phases

        stages = set((cache / "checkpoint-store").glob("probe-source-*/.holbuild"))
        source_call(pins, source_point, source_first, "FleetTest.optional_save", "find")
        assert worker.outcome == "done" and worker.candidate() == b"0:T" and not worker.saved, worker.frames
        assert set((cache / "checkpoint-store").glob("probe-source-*/.holbuild")) == stages
        while_source_is_staged(
            root, cache, lambda: fresh_call(source_point, source_first, "FleetTest.read_source", "deps"),
            lambda stage: (stage / "src/nested/SourceRecallScript.sml").mkdir(),
        )
        assert worker.outcome == "done" and not worker.saved, worker.frames
        assert set((cache / "checkpoint-store").glob("probe-source-*/.holbuild")) == stages
        check_optional_publication(root, worker, lambda: fresh_call(source_point, source_first, "FleetTest.describe", "find"))
        check_source_handle(worker, source_point, cache, fresh_call, source_first, "deps")

    with patch.dict(os.environ, HOLBUILD_CACHE=str(source_cache)), closing(CallPins(source_cache, worker)) as pins:
        def source_from(phase: str) -> Callable[[Point, str | None, str, str], None]:
            def run(point: Point, place: str | None, entry: str, mode: str) -> None:
                source_call(pins, point, place, entry, mode)
                if place is not None:
                    phases = timing.read_text()
                    assert f"name=call-replay-{phase}\tstatus=ok" in phases, phases

            return run

        check_scoped_source_heap(source_cache, source_point)
        deps_step = replay_source_handle(worker, source_point, source, "early_source", b"cheat", "deps", source_from("deps"))
        deps_hole = replay_source_handle(
            worker, source_point, source, "early_source", b"cheat", "deps", source_from("deps"), kind="hole",
        )
        check_source_handle(worker, source_point, source_cache, source_from("deps"), source_first, "deps")
        prepare_source_context(binary, url, root, source_cache, abandon=True)
        prepare_source_context(binary, url, root, source_cache)
        context_step = replay_source_handle(
            worker, source_point, source, "late_source", b"simp[]", "prepared", source_from("context"),
        )
        context_hole = replay_source_handle(
            worker, source_point, source, "late_hole", b"cheat", "prepared", source_from("context"), kind="hole",
        )
        check_source_handle(worker, source_point, source_cache, source_from("context"), source_last, "prepared")

        def cache_call(point: Point, place: str | None, entry: str, mode: str) -> None:
            source_call(pins, point, place, entry, mode)

        source_from("context")(source_point, source_last, "FleetTest.read_source", "prepared")
        check_source_fetch_unavailable(root, source_cache, worker, source_point, source_last, cache_call)

        peer = run_source_action(binary, url, root, source_cache, "source-peer")
        recall_receipt = parse_result((root / "source-recall.result").read_text())
        peer_receipt = parse_result((root / "source-peer.result").read_text())
        assert peer_receipt.heap_key is not None and peer_receipt.heap_key != recall_receipt.heap_key
        check_reused_source_generation(
            source_cache, peer, lambda: run_source_action(binary, url, root, source_cache, "source-peer"),
        )
        source_call(pins, peer, None, "FleetTest.read_source", "peer")
        assert worker.outcome == "done" and not worker.replayed, (worker.frames, worker.detail)
        peer_preload = source_preload_family(checked_source_rows(source_cache, peer))
        (source_cache / "checkpoint-store" / peer_preload / "deps_loaded.save").unlink()
        boundary = f"before {peer.field('decl_start')}"
        timing.unlink(missing_ok=True)
        invoke(pins, peer, "peer", "placeholders=true\n" + location(peer, boundary), "FleetTest.read_source")
        assert worker.outcome == "done" and not worker.saved, worker.frames
        assert Path(os.fsdecode(worker.candidate())).name == "SourcePeerScript.sml"
        phases = timing.read_text()
        assert "name=call-replay-deps\tstatus=ok" not in phases, phases

        fallback = root / "worker-source-stage-fallback"

        def build_without_stage() -> None:
            run_source_action(binary, url, root, fallback, "source-peer", share=False)

        while_source_is_staged(root, fallback, build_without_stage,
                               lambda stage: (stage / "src/peer/SourcePeerScript.sml").mkdir())
        assert not list((fallback / "checkpoint-store").glob("probe-source-deps-*"))

        original_contexts = [row for row in checked_source_rows(source_cache, source_point)
                             if row.startswith("source-context ")]
        assert original_contexts
        replays = (deps_step, deps_hole, context_step, context_hole)
        rebound = source + b"\n(* source rebound by a checked edit *)\n"
        edit(pins, source_point, root / "project/src/nested/SourceRecallScript.sml", rebound)
        assert all(path.read_bytes() == rebound for path in deps_step.paths)
        check_reopened_sources(worker, replays, source, source_cache, cache_call)
        revision = run_source_action(binary, url, root, source_cache, "source-revision")
        revised_receipt = parse_result((root / "source-revision.result").read_text())
        assert revised_receipt.heap_key == recall_receipt.heap_key, revised_receipt
        assert revised_receipt.timings is not None and revised_receipt.timings.get("resdepsn") == 1, revised_receipt
        assert not any(row.startswith("source-context ") for row in checked_source_rows(source_cache, revision))

        def revised_call(point: Point, place: str | None, entry: str, mode: str) -> None:
            source_call(pins, point, place, entry, mode)
            if place is not None:
                phases = timing.read_text()
                assert "name=call-replay-context\t" not in phases, phases
                assert "name=call-replay-deps\tstatus=ok" in phases, phases

        check_source_handle(worker, revision, source_cache, revised_call, revised_last, "revised", fresh_store=True)

    check_peer_source_revision(binary, url, root, source_cache, worker, timing, source_call, revised_last)


def check_peer_source_revision(
    binary: str, url: str, root: Path, source_cache: Path, worker: CallCoordinator, timing: Path,
    source_call: Callable[[CallPins, Point, str | None, str, str], None], boundary: str,
) -> None:
    first_worker = root / "source-recall-first-worker"
    source_cache.rename(first_worker)
    try:
        source_cache.mkdir()
        (source_cache / "hol-toolchains").symlink_to((first_worker / "hol-toolchains").resolve())
        peer = run_source_action(binary, url, root, source_cache, "source-revision-peer", save_contexts=True)
        source_receipt = parse_result((root / "source-recall.result").read_text())
        peer_receipt = parse_result((root / "source-revision-peer.result").read_text())
        assert peer_receipt.heap_key == source_receipt.heap_key, peer_receipt
        assert peer_receipt.timings is not None and peer_receipt.timings.get("resdepsn") == 1, peer_receipt

        with patch.dict(os.environ, HOLBUILD_CACHE=str(source_cache)), closing(CallPins(source_cache, worker)) as pins:
            def peer_call(point: Point, place: str | None, entry: str, mode: str) -> None:
                source_call(pins, point, place, entry, mode)
                if place is not None:
                    assert "name=call-replay-context\tstatus=ok" in timing.read_text()

            check_source_handle(worker, peer, source_cache, peer_call, boundary, "revised")
    finally:
        source_cache.rename(root / "source-recall-peer-worker")
        first_worker.rename(source_cache)


def check_publication_at_wall_limit(root: Path, worker: CallCoordinator, run: Callable[[], None]) -> None:
    control = root / "cache-control"
    enable = control / "cas-put-enable"
    count = control / "cas-put-count"
    release = control / "cas-put-release"
    count.unlink(missing_ok=True)
    worker.on_candidate = enable.touch
    try:
        with TemporaryDirectory(prefix="hb-wall-") as scratch, patch("tempfile.tempdir", scratch), ThreadPoolExecutor(1) as executor:
            running = executor.submit(run)
            try:
                until = time.monotonic() + 15
                while not running.done() and time.monotonic() < until:
                    if next(Path(scratch).glob("holbuild-call-*/call-wall-expired"), None) is not None:
                        assert count.is_file(), "wall expired before publishing the saved state"
                        break
                    time.sleep(0.01)
                else:
                    raise AssertionError("wall limit did not interrupt state publication")
            finally:
                release.touch()
            running.result()
    finally:
        worker.on_candidate = lambda: None
        for path in (enable, count, release):
            path.unlink(missing_ok=True)


def check_each_publication(root: Path, worker: CallCoordinator, spec: str, run: Callable[[], None]) -> Point:
    requests = (root / "server" / "requests.log").read_text().splitlines()
    second_put = sum(line.startswith("PUT /ac/") for line in requests) + 2
    gate = root / "cache-control" / f"action-put-{second_put}-before"
    enable = Path(f"{gate}-enable")
    event = Path(f"{gate}-event")
    release = Path(f"{gate}-release")
    enable.touch()
    try:
        with ThreadPoolExecutor(1) as executor:
            running = executor.submit(run)
            try:
                until = time.monotonic() + 15
                while not running.done() and time.monotonic() < until:
                    if event.exists() and any(kind == "saved" for kind, _ in worker.frames):
                        first = worker.saved_point(spec)
                        break
                    time.sleep(0.01)
                else:
                    raise AssertionError("the first handle was not sent while the second publication was blocked")
            finally:
                release.touch()
            running.result()
    finally:
        for path in (enable, event, release):
            path.unlink(missing_ok=True)
    assert worker.outcome == "done" and sum(kind == "saved" for kind, _ in worker.frames) == 2, worker.frames
    return first


def check_publication_deadline(
    root: Path, worker: CallCoordinator, run: Callable[[], None], *, wall: int | None = None,
) -> None:
    requests = (root / "server" / "requests.log").read_text().splitlines()
    next_put = sum(line.startswith("PUT /ac/") for line in requests) + 1
    gate = root / "cache-control" / f"action-put-{next_put}-before"
    enable = Path(f"{gate}-enable")
    event = Path(f"{gate}-event")
    release = Path(f"{gate}-release")
    enable.touch()
    with TemporaryDirectory(prefix="hb-wall-") as scratch, patch("tempfile.tempdir", scratch), ThreadPoolExecutor(1) as executor:
        started = time.monotonic()
        running = executor.submit(run)
        try:
            until = time.monotonic() + 20
            while not running.done() and time.monotonic() < until and not event.exists():
                time.sleep(0.01)
            assert event.exists(), "the replay did not try to publish its saved state"
            remaining = 5.0
            if wall is not None:
                assert next(Path(scratch).glob("holbuild-call-*/call-wall-expired"), None) is None, (
                    "wall expired before starting publication"
                )
                remaining = started + wall + 5 - time.monotonic()
            running.result(timeout=remaining)
            assert worker.outcome == "failed", worker.frames
            assert worker.detail == "the proof call reached its wall limit", worker.frames
            assert not worker.saved, worker.frames
        finally:
            release.touch()


def check_curl_publication_deadline(root: Path, worker: CallCoordinator, run: Callable[[], None]) -> None:
    config = root / "retrying-curl.conf"
    config.write_text("retry = 1\nretry-delay = 10\n")
    requests = root / "server" / "requests.log"
    previous = len(requests.read_text().splitlines())
    status = root / "cache-control" / "cas-put-status"
    status.write_text("503")
    try:
        with patch.dict(os.environ, HOLBUILD_REMOTE_CACHE_CURL_CONFIG=str(config)):
            started = time.monotonic()
            run()
        assert any(line.startswith("PUT /cas/") for line in requests.read_text().splitlines()[previous:])
        assert worker.outcome == "failed" and worker.detail == "the proof call reached its wall limit", worker.frames
        assert time.monotonic() - started < 15, "publication retries outlasted the wall limit"
        assert not worker.saved, worker.frames
    finally:
        status.unlink()


def check_stopped_replay_saves(
    root: Path, worker: CallCoordinator, base: Point, boundary: str, two_boundaries: str,
    call: Callable[[Point, str, str | None, int | None], None],
) -> None:
    call(base, "until-limit", boundary, 10)
    assert worker.outcome == "failed" and worker.detail == "the proof call reached its wall limit", worker.frames
    assert worker.saved_point(base.spec).generation(Path(os.environ["HOLBUILD_CACHE"])).is_file()
    check_publication_deadline(root, worker, lambda: call(base, "until-limit", boundary, 10))
    check_curl_publication_deadline(root, worker, lambda: call(base, "until-limit", boundary, 10))
    check_publication_deadline(root, worker, lambda: call(base, "find", boundary, 10), wall=10)

    call(base, "find", two_boundaries, None)
    assert worker.outcome == "failed" and ("refused", b"changes_state") in worker.frames, worker.frames
    call(worker.saved_point(base.spec), "find", None, None)
    assert worker.outcome == "done" and not worker.replayed, worker.frames

    check_publication_at_wall_limit(root, worker, lambda: call(base, "find", boundary, 5))
    assert worker.outcome == "failed" and worker.detail == "the proof call reached its wall limit", worker.frames
    call(worker.saved_point(base.spec), "find", None, None)
    assert worker.outcome == "done" and not worker.replayed, worker.frames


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
    cached_module: Path, cached_data: Path, scratch_parent: Path, evictable: Path,
) -> None:
    across_mounts = scratch_parent.stat().st_dev != cached_module.stat().st_dev
    with TemporaryDirectory(prefix="call-modules-", dir=scratch_parent) as scratch:
        staging = Path(scratch)

        def check_module(*, linked: bool) -> None:
            staged, = staging.glob("holbuild-*/call-*/launch-*/files/FleetTest.pmo")
            assert staged.is_symlink() == (linked and across_mounts)
            assert staged.samefile(cached_module) == linked
            if linked:
                assert staged.stat().st_mode & 0o777 == 0o444

        with patch.dict(os.environ, TMPDIR=scratch):
            cached_module.unlink()
            with patch.object(worker, "on_candidate", lambda: check_module(linked=False)):
                call("find")
            with patch.object(worker, "on_candidate", lambda: check_module(linked=True)):
                call("write-input")
            assert cached_data.read_bytes() == b"call input"

            if across_mounts:
                # Admission can leave the staged symlink dangling.
                evictable.mkdir(parents=True)
                manifest = evictable / "manifest"
                manifest.write_text(f"holbuild-cache-action-v2\nblob sig {cached_module.name}\n")
                os.utime(manifest, (1, 1))
                worker_args.cache_limit_gb = 0
                with patch.object(worker, "on_candidate", lambda: check_module(linked=False)):
                    call("find")
                assert not evictable.exists()


def check_replay_module_eviction(
    worker: CallCoordinator, cached_module: Path, scratch_parent: Path, call: Callable[[], None],
) -> None:
    cached = cached_module.stat()
    across_mounts = scratch_parent.stat().st_dev != cached.st_dev
    candidate = "0:¬F".encode()
    with TemporaryDirectory(prefix="replay-modules-", dir=scratch_parent) as scratch:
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
        assert worker.detail is not None and "FleetTest.pmo" in worker.detail
        assert worker.candidate() == candidate
    else:
        assert worker.outcome == "done" and not worker.saved, worker.frames
        assert [value for kind, value in worker.frames if kind == "candidate"] == [candidate, candidate]


def main(
    binary: str, url: str, root: Path, point: Point, unrelated: Point, replay_spec: str, changed_spec: str,
    retained_spec: str, retained_scratch_spec: str, retained_extra_spec: str, passing_spec: str, built_scratch_spec: str,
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
    data = put_blob(remote / "cas", b"call input")
    worker = CallCoordinator(url)
    releases = Releases(str(root / "releases"), "", url, None, baked_root=str(baked), drain=worker.drain)
    worker_args = argparse.Namespace(max_heap=1000, cooperate_dir=None, cache_limit_gb=4, cache_min_free_gb=0)

    def invoke_claim(pins: CallPins, claim: CallClaim) -> None:
        worker.frames.clear()
        worker.outcome = None
        assert not run_call(
            worker, worker_args, releases,
            Protection(None, None), claim, pins, Phases(), time.monotonic(),
        )

    def call(
        pins: CallPins, saved: Point, arguments: str, *, wall_s: int | None = None, lease_s: int = 60,
        input_sha: str = data, selector: str | None = None, entry: str = "FleetTest.run",
        checkout: str | None = None,
    ) -> None:
        argument_sha = put_blob(remote / "cas", arguments.encode())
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
        invoke_claim(pins, claim)

    def edit_source(pins: CallPins, seed: Point, script: Path, source: bytes) -> None:
        attempt = UUID(seed.field("lease"))
        invocation = uuid4()
        record = CheckoutRecord(Path(), "unused", "marked:SourceRecallTheory", script, seed.field("deps"),
                                sha256(b"source replay edit").hexdigest())
        request = edit_check_request(record, checkout_root=root / "project", action=seed.field("action"),
                                     attempt=attempt, invocation=str(invocation), source=source, prepare=False)
        claim = CallClaim(
            invocation, uuid4(), attempt, seed.spec, request.decode(), 60, False,
            checkout="kept", previous_source=seed.field("file"),
        )
        invoke_claim(pins, claim)
        result, = (json.loads(body) for kind, body in worker.frames if kind == "edit-result")
        assert worker.outcome == "done" and result["verdict"] == "passed", (worker.detail, result)

    generation = point.generation(cache)
    assert generation.parent != unrelated.generation(cache).parent
    assert not generation.exists()
    published = point.published(remote)
    assert published.is_file()
    tactic = b"ACCEPT_TAC TRUTH"
    evictable = cache / "actions" / "unused-call-cache-entry"
    sweep = Sweep(binary, generation, unrelated.generation(cache), evictable)
    cached_module = cache / "blobs" / module
    with closing(CallPins(cache, worker)) as pins:
        check_waiting_reservation(root, worker_args,
                                  lambda: check_default_timing(worker, lambda: call(pins, point, "find"), tactic))
        assert generation.is_file()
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
            worker, worker_args, call_with_module, cached_module, cache / "blobs" / data, scratch_parent, evictable,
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
        assert worker.outcome == "failed" and not worker.frames, (worker.outcome, worker.detail, worker.frames)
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
        before_stale = location(unrelated, f"before {unrelated.field('decl_start')}")
        call(pins, Point(changed_spec, unrelated.handle), "find", selector=before_stale)
        assert worker.outcome == "stale_handle", worker.frames
        assert not worker.replayed, worker.frames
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
        check_before_saved(
            lambda point, arguments, selector, entry: call(pins, point, arguments, selector=selector, entry=entry),
            worker, base, location(base, f"before {before_changes}"), before_changes, header, cache, remote,
        )
        check_stopped_replay_saves(
            root, worker, base, header + location(base, f"before {before_changes}"),
            header + location(base, f"before {before_changes}", f"before {before_after}"),
            lambda point, arguments, selector, wall: call(
                pins, point, arguments, selector=selector, wall_s=wall, entry="FleetTest.observe",
            ),
        )

        # Skipping proofs leaves the script's initial value intact. The first solver
        # sets it to 100 in its own process, which the second must never observe.
        earlier = source.index(b"Theorem repeated:")
        first = check_each_publication(root, worker, base.spec, lambda: call(
            pins, base, "find", selector=header + location(base, f"before {earlier}", f"before {before_changes}"),
            entry="FleetTest.observe",
        ))
        assert first.field("decl_start") == str(earlier), first
        call(pins, first, "find", entry="FleetTest.observe")
        assert worker.outcome == "done" and not worker.replayed, worker.frames
        combined = header + "placeholders=true\n" + location(base, f"before {earlier}", f"before {before_after}")
        worker_args.cache_limit_gb = 4

        def call_two_stops() -> None:
            call(pins, base, "private", selector=combined, entry="FleetTest.observe")

        for scratch_parent in ((root, tmpfs) if cross_mount else (root,)):
            if not cached_module.exists():
                put_blob(cache / "blobs", (root / "FleetTest.pmo").read_bytes())
            check_replay_module_eviction(worker, cached_module, scratch_parent, call_two_stops)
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

    kept = root / "worker-retained"
    retained = Point(retained_spec, (root / "retained.handles").read_text().splitlines()[0])
    worker_args.cache_limit_gb = 1000
    recall = (root / "project" / "src" / "RecallScript.sml").read_bytes()
    before = recall.index(b"Theorem recall_after:")

    def replay_at(pins: CallPins, target: Point, place: str, outcome: str, entry: str = "FleetTest.describe") -> str:
        timing.unlink()
        call(pins, target, "find", selector=location(target, place), entry=entry, checkout="kept")
        assert worker.outcome == outcome and worker.replayed, worker.frames
        return timing.read_text()

    with patch.dict(os.environ, HOLBUILD_CACHE=str(kept)), closing(CallPins(kept, worker)) as pins:
        check_damaged_context_index(kept / "checkpoint-store",
                                    lambda: replay_at(pins, retained, f"before {before}", "done"))
        early = recall.index(b"Theorem recall_nearer:")
        check_nearest_context(kept / "checkpoint-store", retained.field("family"), early, before,
                              lambda place, outcome, entry: replay_at(pins, retained, place, outcome, entry))
        miss = span_visit(recall, "recall", b"cheat", count=2)
        phases = replay_at(pins, retained, miss, "unavailable")
        assert "name=call-replay-deps\tstatus=ok" in phases, phases
        assert phases.count("name=call-start-hol\t") == 1, phases

    scratch = root / "worker-retained-scratch"
    retained_scratch = Point(retained_scratch_spec, (root / "retained-scratch.handles").read_text().splitlines()[0])
    read_input = recall.index(b"val _ = case recall_input")
    with patch.dict(os.environ, HOLBUILD_CACHE=str(scratch)), closing(CallPins(scratch, worker)) as pins:
        check_staged_input_context(scratch / "checkpoint-store", retained_scratch.field("family"),
                                   root / "retained-scratch.path", read_input, before,
                                   lambda place, outcome: replay_at(pins, retained_scratch, place, outcome))
        assert not worker.saved, worker.frames
        phases = replay_at(pins, retained, f"before {before}", "done")
        assert "name=call-replay-context\t" not in phases and "name=call-replay-deps\t" not in phases, phases

    built_scratch = root / "worker-built-scratch"
    scratch_point = Point(built_scratch_spec, (root / "built-scratch.handles").read_text().splitlines()[0])
    with patch.dict(os.environ, HOLBUILD_CACHE=str(built_scratch)), closing(CallPins(built_scratch, worker)) as pins:
        phases = replay_at(pins, scratch_point, f"before {before}", "done")
        assert "name=call-replay-deps\t" not in phases, phases
        assert not worker.saved, worker.frames
        portable_shared = Point((root / "portable-shared.spec").read_text().strip(),
                                (root / "portable-shared.handles").read_text().splitlines()[0])
        phases = replay_at(pins, portable_shared, f"before {before}", "done", "FleetTest.nearest")
        assert "name=call-replay-context\tstatus=ok" in phases, phases
        assert not worker.saved, worker.frames

    extra = root / "worker-retained-extra"
    retained_extra = Point(retained_extra_spec, (root / "retained-extra.handles").read_text().splitlines()[0])
    extra_source = (root / "project" / "src" / "ExtraRecallScript.sml").read_bytes()
    with patch.dict(os.environ, HOLBUILD_CACHE=str(extra)), closing(CallPins(extra, worker)) as pins:
        check_staged_input_context(extra / "checkpoint-store", retained_extra.field("family"),
                                   root / "retained-extra.path", extra_source.index(b"val _ = case recall_input"),
                                   extra_source.index(b"Theorem recall_after:"),
                                   lambda place, outcome: replay_at(pins, retained_extra, place, outcome))
        assert not worker.saved, worker.frames

    check_reusable_source(
        binary, url, root, cache, worker, timing,
        lambda pins, point, mode, selector, entry: call(pins, point, mode, selector=selector, entry=entry, checkout="kept"),
        edit_source,
    )
    check_replayed_output(root, worker, replay_at)
    worker.close()
    check_local_replay(binary, root, locations, (step, hole_result))


if __name__ == "__main__":
    (binary, url, root, spec, handle, other_spec, other_handle, replay_spec, changed_spec, retained_spec,
     retained_scratch_spec, retained_extra_spec, passing_spec, built_scratch_spec) = sys.argv[1:]
    main(binary, url, Path(root), Point(spec, handle), Point(other_spec, other_handle),
         replay_spec, changed_spec, retained_spec, retained_scratch_spec, retained_extra_spec, passing_spec, built_scratch_spec)
