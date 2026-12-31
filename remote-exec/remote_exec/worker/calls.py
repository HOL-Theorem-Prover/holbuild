import argparse
import contextlib
import json
import os
import re
import select
import socket
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable, Generator
from dataclasses import dataclass, replace
from pathlib import Path
from typing import cast

from remote_exec.call_work import CALL_DETAIL_LIMIT, CallClaim, FinishOutcome, FrameKind, JsonValue, PreparationUpdate

from .call_pins import CallPins
from .client import COMPLETE_RETRY_DELAYS, COORDINATOR_ERRORS, Coordinator
from .lifecycle import DrainStopped, kill_group, stop_group
from .preparation import PreparationQueue, PreparationSource
from .preparation_trace import now_us
from .protection import Protection
from .releases import RELEASE, MissingSpec, Releases, Unreleased, exec_action_env
from .runner import (
    DEFAULT_MAX_HEAP_MB,
    POST_RESULT_SECONDS,
    Lease,
    Reaper,
    effective_max_heap,
    released,
)
from .telemetry import (
    ANON_HEADROOM_MIB,
    ActionMemory,
    CheckMemory,
    PendingStart,
    Phases,
    check_preparation_env,
    legacy_preparation_wait,
    supports_preparation,
)

__all__ = ["run_call"]

_POLL_MS = 100
_DRAIN_GRACE = 8.0
_FRAME_TIMEOUT = 4.0
_FIRST_CALL_DRIVER_RELEASE = (0, 15, 76)
_FIRST_EDIT_DRIVER_RELEASE = (0, 15, 79)
_FIRST_GOAL_DIFFERENCES_DRIVER_RELEASE = (0, 15, 90)
_FIRST_SCAN_DRIVER_RELEASE = (0, 15, 90)
_FIRST_EDIT_HANDOFF_DRIVER_RELEASE = (0, 15, 90)
_FIRST_READ_ONLY_DRIVER_RELEASE = (0, 15, 99)
_CALL_PHASE = re.compile(rb"^phase\tname=(call-[a-z-]{1,59})\tstatus=(?:ok|fail)\tms=([0-9]{1,12})(?:\t|$)")


class _PreparationStopped(Exception):
    def __init__(self, outcome: FinishOutcome) -> None:
        self.outcome: FinishOutcome = outcome


@dataclass(frozen=True)
class _Frame:
    tag: str
    body: bytes


def _bridge_deadline(value: bytes) -> float | None:
    if value == b"-":
        return None
    return time.monotonic() + (int(value) - now_us()) / 1_000_000


@dataclass(frozen=True)
class _BeforeFrame:
    deadline: float | None
    family: str
    handle: bytes

    @classmethod
    def parse(cls, body: bytes) -> "_BeforeFrame":
        deadline, family, handle = body.split(b"\n", 2)
        return cls(_bridge_deadline(deadline), family.decode("ascii"), handle)


class _Bridge:
    def __init__(self, socket_: socket.socket, tick: Callable[[], bool]) -> None:
        self._socket = socket_
        self._tick = tick
        self._buffer = bytearray()
        self._poller = select.poll()
        self._poller.register(socket_, select.POLLIN)

    def _read(self) -> bool:
        while self._tick():
            if self._poller.poll(_POLL_MS):
                data = self._socket.recv(65536)
                if not data:
                    return False
                self._buffer.extend(data)
                return True
        return False

    def frame(self) -> _Frame | None:
        split = self._buffer.find(b"\n")
        while split < 0:
            if not self._read():
                return None
            split = self._buffer.find(b"\n")
        tag, size = self._buffer[:split].decode("ascii").split()
        length = int(size)
        if length < 0:
            raise ValueError("invalid proof call frame length")
        end = split + 1 + length
        while len(self._buffer) < end:
            if not self._read():
                return None
        payload = bytes(self._buffer[split + 1 : end])
        del self._buffer[:end]
        return _Frame(tag, payload)

    def answer(self, accepted: bool = True) -> None:
        with contextlib.suppress(BrokenPipeError, ConnectionResetError):
            self._socket.sendall(b"A" if accepted else b"S")


class _Attempt:
    def __init__(
        self,
        coordinator: Coordinator,
        claim: CallClaim,
        pins: CallPins,
        preparations: PreparationQueue | None,
        *,
        checks_only: bool,
        claimed: float,
    ) -> None:
        self.coordinator = coordinator
        self.claim = claim
        self.pins = pins
        self.checks_only = checks_only
        self.cancelled = False
        self.claimed = claimed
        self.spans: dict[str, int] = {}
        self.span("call-accept", claimed)
        self.accepted = self.spawned = time.monotonic()
        self.ended: float | None = None
        received = now_us()
        deadline_us = claim.edit_deadline_us(received)
        wall = claim.wall_s if deadline_us is None else (deadline_us - received) / 1_000_000
        self.deadline = None if wall is None else time.monotonic() + wall
        self.preparations = preparations
        self.preparation: PreparationUpdate | None = None
        self.stopping_at: float | None = None
        self.wall_expired = False
        self.completed_before_tail = False
        self.family: str | None = None
        self.pin_failed = False
        self.seq = 0
        self.replayed = False
        self.saved = False
        self.phase_ms: dict[str, int] | None = None
        self.detail: str | None = None
        self.edit_result_at: float | None = None
        self.edit_ready = False
        self.wall_marker: Path | None = None

    def span(self, name: str, since: float) -> None:
        self.spans[name] = round((time.monotonic() - since) * 1000)

    def record_spans(self, outcome: FinishOutcome) -> None:
        """Add the worker's own spans to a completed proof call's phases."""
        if outcome == "done" and self.claim.previous_source is None:
            self.span("call-worker", self.claimed)
            self.phase_ms = {**(self.phase_ms or {}), **self.spans}

    def driver_refusal(self, release: str) -> FinishOutcome | None:
        if not RELEASE.fullmatch(release):
            return None
        version = tuple(map(int, release.split(".")))
        edit = self.claim.previous_source is not None
        keys = {line.partition("=")[0] for line in self.claim.request.splitlines()}
        if edit and version < _FIRST_SCAN_DRIVER_RELEASE and "scan_failures" in keys:
            return self._requires("This failure scan", _FIRST_SCAN_DRIVER_RELEASE)
        if version < _FIRST_READ_ONLY_DRIVER_RELEASE and keys & {"read-only", "producer-read-only"}:
            return self._requires("A call with read-only files", _FIRST_READ_ONLY_DRIVER_RELEASE)
        minimum = _FIRST_EDIT_DRIVER_RELEASE if edit else _FIRST_CALL_DRIVER_RELEASE
        if self.claim.goal_differences:
            minimum = _FIRST_GOAL_DIFFERENCES_DRIVER_RELEASE
        return "unavailable" if version < minimum else None

    def _requires(self, what: str, release: tuple[int, int, int]) -> FinishOutcome:
        self.detail = f"{what} requires holbuild {'.'.join(map(str, release))} or later."
        return "failed"

    def heartbeat(self, draining: bool) -> bool:
        response = self.coordinator.heartbeat_call(self.claim, draining=draining)
        if response is None:
            return False
        self.cancelled |= response
        return True

    def check_preparing(self, lease: Lease) -> None:
        if self.cancelled:
            raise _PreparationStopped("cancelled")
        if lease.check() or self.coordinator.drain.stop.is_set():
            raise _PreparationStopped("memory_refused")
        if self.deadline is not None and time.monotonic() >= self.deadline:
            raise _PreparationStopped("failed")

    def tick(self, process: subprocess.Popen[bytes], lease: Lease) -> bool:
        now = time.monotonic()
        reached_limit = self.deadline is not None and now >= self.deadline
        if self.stopping_at is None and (
            reached_limit or self.cancelled or lease.check() or self.coordinator.drain.remaining() == 0
        ):
            self.stopping_at = now
            self.wall_expired = reached_limit
            if reached_limit and not self.cancelled and self.wall_marker is not None:
                try:
                    self.wall_marker.touch()
                except OSError as error:
                    print(f"could not mark the proof call's wall limit: {error}", file=sys.stderr)
            with contextlib.suppress(ProcessLookupError):
                process.terminate()
        return self.stopping_at is None or now < self.stopping_at + _DRAIN_GRACE

    def _frame_timeout(self) -> float:
        limit = self.deadline if self.stopping_at is None else self.stopping_at + _DRAIN_GRACE
        return _FRAME_TIMEOUT if limit is None else min(_FRAME_TIMEOUT, limit - time.monotonic())

    def _wait_for_frame_retry(self, delay: float, tick: Callable[[], bool]) -> None:
        until = time.monotonic() + delay
        while tick() and time.monotonic() < until:
            time.sleep(_POLL_MS / 1000)

    def append(
        self,
        kind: FrameKind,
        content: bytes,
        tick: Callable[[], bool],
    ) -> bool:
        if kind == "edit-result":
            self.edit_result_at = time.monotonic()
        delay_index = 0
        while tick():
            timeout = self._frame_timeout()
            if timeout <= 0:
                continue
            try:
                committed = self.coordinator.call_frame(self.claim, self.seq, kind, content, timeout)
            except COORDINATOR_ERRORS as error:
                delay = COMPLETE_RETRY_DELAYS[delay_index]
                delay_index = min(delay_index + 1, len(COMPLETE_RETRY_DELAYS) - 1)
                print(f"call frame {self.seq} could not be posted ({error}), retrying", file=sys.stderr)
                self._wait_for_frame_retry(delay, tick)
                continue
            if not committed:
                return False
            self.record_edit_frame(kind, content)
            if self.family is not None:
                try:
                    self.pins.pin(self.claim.call_id, self.family)
                except OSError as error:
                    self.pin_failed = True
                    print(f"call {self.claim.call_id} could not retain its saved point: {error}", file=sys.stderr)
                else:
                    self.pin_failed = False
            self.seq += 1
            return True
        return False

    def accept_before_tail(self, outcome: FinishOutcome) -> bool:
        if self.claim.previous_source is not None or self.cancelled:
            return False
        if outcome == "done":
            if self.stopping_at is not None or (self.deadline is not None and time.monotonic() >= self.deadline):
                return False
            self.completed_before_tail = True
        return True

    def append_before(self, frame: _BeforeFrame, until: float | None) -> bool:
        deadline = min(d for d in (until, frame.deadline, time.monotonic() + _FRAME_TIMEOUT) if d is not None)
        if self.cancelled or time.monotonic() >= deadline:
            return False
        try:
            self.pins.pin(self.claim.call_id, frame.family)
            if self.cancelled or time.monotonic() >= deadline:
                return False
            if not self.coordinator.call_optional_frame(self.claim, self.seq, frame.handle, deadline):
                return False
        except COORDINATOR_ERRORS as error:
            print(f"could not keep a before-declaration state: {error}", file=sys.stderr)
            return False
        self.seq += 1
        self.saved = True
        self.replayed = True
        return True

    def record_edit_frame(self, kind: FrameKind, content: bytes) -> None:
        if kind == "edit-result":
            # The coordinator has already validated this frame and committed it.
            match cast(JsonValue, json.loads(content)):
                case {"verdict": "failed", "handles": [_, *_]}:
                    self.edit_ready = False
                case {"verdict": "failed" | "declined"}:
                    self.edit_ready = True
                case _:
                    self.edit_ready = False
        elif kind in {"edit-publication", "edit-probes-ready"}:
            self.edit_ready = True

    def terminal(self, status: bytes) -> FinishOutcome:
        self.ended = time.monotonic()
        match status.split(b" ", 1):
            case [b"completed"]:
                return "done"
            case [b"stale"]:
                return "stale_handle"
            case [b"unavailable", detail]:
                self._set_detail(detail.decode(errors="replace"))
                return "unavailable"
            case [b"cancelled"] | [b"interrupted"]:
                return "cancelled"
            case [b"limit"]:
                return self.fail("the proof call reached its wall limit")
            case [b"memory-refused"]:
                return "memory_refused"
            case [b"failed", detail] if detail:
                return self.fail(detail.decode(errors="replace"))
            case [b"refused", name]:
                return self.fail(f"the replay stopped at the failed proof of {name.decode(errors='replace')}")
            case _:
                return self.fail(f"the call driver ended with status {status.decode(errors='replace')}")

    def _set_detail(self, detail: str) -> None:
        self.detail = detail.replace("\x00", "\ufffd")[:CALL_DETAIL_LIMIT]

    def fail(self, detail: str) -> FinishOutcome:
        self._set_detail(detail)
        return "failed"

    def prepare(self, body: bytes, heap: int) -> None:
        if self.preparations is not None and not self.cancelled:
            try:
                self.preparation = self.preparations.enqueue(self.claim, PreparationSource.parse(body), heap)
            except OSError as error:
                print(f"could not queue edit preparation for {self.claim.call_id}: {error}", file=sys.stderr)

    def forward(self, frame: _Frame, tick: Callable[[], bool]) -> bool:
        match frame.tag:
            case (
                "candidate"
                | "checked"
                | "saved"
                | "replay-us"
                | "refused"
                | "edit-result"
                | "edit-publication"
                | "edit-failure"
                | "edit-point-ready"
            ):
                self.replayed |= frame.tag in {"replay-us", "saved", "refused"}
                self.saved |= frame.tag == "saved"
                return self.append(frame.tag, frame.body, tick)
            case _:
                raise ValueError("unknown proof call worker frame")

    def finish(self, outcome: FinishOutcome) -> None:
        deadline = time.monotonic() + self.claim.lease_s
        drain = self.coordinator.drain
        delay_index = 0
        while True:
            drain_deadline = drain.deadline
            left = min(deadline, drain_deadline + _DRAIN_GRACE if drain_deadline is not None else deadline)
            timeout = max(0.1, min(_FRAME_TIMEOUT, left - time.monotonic()))
            try:
                self.coordinator.finish_call(
                    self.claim,
                    outcome,
                    timeout,
                    replayed=self.replayed,
                    saved=self.saved,
                    phase_ms=self.phase_ms,
                    detail=self.detail if outcome in {"failed", "unavailable"} else None,
                    preparation=self.preparation,
                )
                return
            except COORDINATOR_ERRORS:
                delay = COMPLETE_RETRY_DELAYS[delay_index]
                if time.monotonic() + delay >= left:
                    raise
                delay_index = min(delay_index + 1, len(COMPLETE_RETRY_DELAYS) - 1)
                time.sleep(delay)


def _admit(
    bridge: _Bridge,
    cooperate_dir: str | None,
    process: subprocess.Popen[bytes],
    attempt_token: str | None,
) -> PendingStart | None:
    if cooperate_dir is None:
        bridge.answer()
        return None
    with CheckMemory(cooperate_dir).reserve(attempt=attempt_token, caller="call") as pending:
        if pending.refusal is None:
            pending.track(process)
    # The driver locks the directory as soon as it is answered, and waits a poll if it cannot.
    if pending.refusal is not None:
        bridge.answer(False)
        return None
    bridge.answer()
    return pending


def _serve_before(bridge: _Bridge, attempt: _Attempt, terminal: bytes) -> FinishOutcome | None:
    deadline, ending = terminal.split(b"\n", 1)
    until = _bridge_deadline(deadline)
    outcome = attempt.terminal(ending)
    accepted = attempt.accept_before_tail(outcome)
    bridge.answer(accepted)
    if not accepted:
        return None
    try:
        while (frame := bridge.frame()) is not None:
            if frame.tag != "optional-before" or not attempt.append_before(_BeforeFrame.parse(frame.body), until):
                bridge.answer(False)
                break
            bridge.answer()
    except (OSError, ValueError) as error:
        # An incomplete optional frame does not replace the accepted status.
        print(f"could not relay a before-declaration state: {error}", file=sys.stderr)
    return outcome


def _serve(
    bridge: _Bridge,
    attempt: _Attempt,
    tick: Callable[[], bool],
    cooperate_dir: str | None,
    process: subprocess.Popen[bytes],
    heap: int,
    release_tail: Callable[[PendingStart | None], bool],
) -> FinishOutcome:
    status: FinishOutcome = "failed"
    optional_status: FinishOutcome | None = None
    admission: PendingStart | None = None
    while optional_status is None and (frame := bridge.frame()) is not None:
        match frame.tag:
            case "family":
                attempt.family = frame.body.decode("ascii")
                bridge.answer()
            case "admit":
                token = str(attempt.claim.attempt_token) if attempt.checks_only else None
                admission = _admit(bridge, cooperate_dir, process, token)
            case "edit-build" | "edit-probes-ready":
                # A refused reservation lets the driver emit a typed decline.
                bridge.answer(attempt.append(frame.tag, frame.body, tick))
            case "prepare-edit":
                attempt.prepare(frame.body, heap)
                bridge.answer()
            case "terminal-before":
                optional_status = _serve_before(bridge, attempt, frame.body)
            case "status":
                status = attempt.terminal(frame.body)
                bridge.answer()
                if status == "done" and release_tail(admission):
                    break
            case _:
                if not attempt.forward(frame, tick):
                    bridge.answer(False)
                    return "failed"
                bridge.answer()
    return status if optional_status is None else optional_status


def _drive(
    args: argparse.Namespace,
    releases: Releases,
    lease: Lease,
    attempt: _Attempt,
    phases: Phases,
    reaper: Reaper | None,
) -> FinishOutcome:
    def check_preparing() -> None:
        attempt.check_preparing(lease)

    releases = replace(releases, check_preparing=check_preparing)
    check_preparing()
    previous_source = attempt.claim.previous_source
    with phases.timed("release"):
        head = releases.read_spec(
            attempt.claim.source_spec_sha256,
            local_cache=os.environ.get("HOLBUILD_CACHE") if attempt.claim.local_spec else None,
        )
        check_preparing()
        refusal = attempt.driver_refusal(head.version)
        if refusal is not None:
            return refusal
        holbuild = releases.holbuild(head.version)
    if not lease.protected(phases):
        return "memory_refused"
    check_preparing()
    with contextlib.ExitStack() as scratch_owner, socket.socket(socket.AF_UNIX) as listener:
        scratch = tempfile.TemporaryDirectory(prefix="holbuild-call-")
        scratch_owner.callback(scratch.cleanup)
        root = Path(scratch.name)
        (root / "request").write_text(attempt.claim.request)
        (root / "spec").write_bytes(head.text)
        if attempt.claim.checkout is not None:
            (root / "checkout").write_text(attempt.claim.checkout)
        listener.bind(str(root / "bridge"))
        listener.listen(1)
        cooperate_dir = cast(str | None, args.cooperate_dir)
        if cooperate_dir is not None:
            cooperate_dir = os.path.realpath(cooperate_dir)
        heap = effective_max_heap(args, attempt.claim.max_heap_mb) or DEFAULT_MAX_HEAP_MB
        command = [holbuild, "--gcthreads=1", "--remote-cache", releases.remote_cache, "--max-heap", str(heap)]
        if cooperate_dir is not None:
            command += ["--cooperate-dir", cooperate_dir]
        command += [
            "exec-call",
            attempt.claim.source_spec_sha256,
            str(attempt.claim.source_attempt),
            "--cache-limit-gb",
            str(cast(int, args.cache_limit_gb)),
            "--cache-min-free-gb",
            str(cast(int, args.cache_min_free_gb)),
        ]
        timing = root / "call-timing"
        env = _driver_env(head.version, releases, attempt, timing)
        if attempt.checks_only and cooperate_dir is not None:
            check_preparation_env(env)
        supports_handoff = tuple(map(int, head.version.split("."))) >= _FIRST_EDIT_HANDOFF_DRIVER_RELEASE
        with (
            legacy_preparation_wait(head.version, cooperate_dir, releases.drain),
            _driver(command, root, env, heap, attempt) as driver,
        ):

            def release_tail(admission: PendingStart | None) -> bool:
                finished = supports_handoff and driver.finish_tail(attempt, lease, reaper, admission, scratch.cleanup)
                if driver.handed:
                    scratch_owner.pop_all()
                return finished

            outcome = _run_bridge(listener, driver.process, lease, attempt, cooperate_dir, heap, release_tail)
        attempt.span("call-driver", attempt.spawned)
        if attempt.ended is not None:
            attempt.span("call-teardown", attempt.ended)
        if outcome == "done" and previous_source is None:
            attempt.phase_ms = _call_phases(timing)
        return outcome


def _driver_env(version: str, releases: Releases, attempt: _Attempt, timing: Path) -> dict[str, str]:
    claim = attempt.claim
    env = exec_action_env(version=version, discovery_config=releases.discovery_config)
    env.pop("HOLBUILD_PROBE_LEASE", None)
    env.pop("HOLBUILD_REMOTE_EDIT_ORDER", None)
    env.pop("HOLBUILD_REMOTE_EDIT_PREPARATION", None)
    env.pop("HOLBUILD_CALL_WALL_DEADLINE_US", None)
    env.pop("HOLBUILD_CALL_WALL_EXPIRED", None)
    env.pop("HOLBUILD_CALL_BEFORE_SAVES", None)
    env["HOLBUILD_REMOTE_PREPARATION_TRACE"] = str(claim.attempt_token)
    if claim.previous_source is None:
        env["HOLBUILD_CALL_BEFORE_SAVES"] = "1"
        env.setdefault("HOLBUILD_TIMING_LOG", str(timing))
        attempt.wall_marker = timing.with_name("call-wall-expired")
        env["HOLBUILD_CALL_WALL_EXPIRED"] = str(attempt.wall_marker)
        if attempt.deadline is not None:
            remaining_us = int((attempt.deadline - time.monotonic()) * 1_000_000)
            env["HOLBUILD_CALL_WALL_DEADLINE_US"] = str(now_us() + remaining_us)
    else:
        root = timing.parent
        (root / "previous-source").write_text(claim.previous_source)
        token = str(claim.attempt_token)
        (root / "call-attempt").write_text(token)
        env["HOLBUILD_PROBE_LEASE"] = token
        env["HOLBUILD_EDIT_POINT_READY"] = "1"
        if attempt.preparations is not None and supports_preparation(version):
            env["HOLBUILD_REMOTE_EDIT_PREPARATION"] = "1"
        if (trace := claim.trace) is not None and trace.created_us is not None:
            env["HOLBUILD_REMOTE_EDIT_ORDER"] = f"{trace.created_us} {trace.leased_us}"
    for name in ("HOLBUILD_CACHE", "HOLBUILD_REMOTE_CACHE_CURL_CONFIG"):
        if name in env:
            env[name] = os.path.abspath(env[name])
    return env


def _call_phases(path: Path) -> dict[str, int] | None:
    phases: dict[str, int] = {}
    try:
        with path.open("rb") as log:
            for line in log:
                if match := _CALL_PHASE.match(line):
                    name = match[1].decode("ascii")
                    phases[name] = phases.get(name, 0) + int(match[2])
    except FileNotFoundError:
        return None
    except OSError as error:
        print(f"could not read proof call timings: {error}", file=sys.stderr)
        return None
    return phases or None


def _run_bridge(
    listener: socket.socket,
    process: subprocess.Popen[bytes],
    lease: Lease,
    attempt: _Attempt,
    cooperate_dir: str | None,
    heap: int,
    release_tail: Callable[[PendingStart | None], bool],
) -> FinishOutcome:
    def tick() -> bool:
        return attempt.tick(process, lease)

    poller = select.poll()
    poller.register(listener, select.POLLIN)
    while tick():
        if poller.poll(_POLL_MS):
            with listener.accept()[0] as conn:
                return _serve(_Bridge(conn, tick), attempt, tick, cooperate_dir, process, heap, release_tail)
        if process.poll() is not None:
            break
    return "failed"


@dataclass
class _Driver:
    process: subprocess.Popen[bytes]
    memory: ActionMemory
    handed: bool = False

    def finish_tail(
        self,
        attempt: _Attempt,
        lease: Lease,
        reaper: Reaper | None,
        admission: PendingStart | None,
        cleanup: Callable[[], None],
    ) -> bool:
        result_at = attempt.edit_result_at
        if (
            attempt.claim.previous_source is None
            or reaper is None
            or result_at is None
            or not attempt.edit_ready
            or self.process.poll() is not None
            or not released(reaper.lock)
        ):
            return False
        with self.memory.result_lock:
            if self.memory.detail is not None:
                return False
        if admission is not None and not admission.try_release():
            return False
        if (
            not attempt.tick(self.process, lease)
            or attempt.stopping_at is not None
            or attempt.coordinator.drain.stop.is_set()
        ):
            return False
        try:
            reaper.hand(self.process, result_at + POST_RESULT_SECONDS, "edit check", self.memory, cleanup=cleanup)
        except RuntimeError as error:
            print(f"edit check: could not hand off post-result work: {error}", file=sys.stderr, flush=True)
            kill_group(self.process)
            return True
        self.handed = True
        return True


@contextlib.contextmanager
def _driver(
    command: list[str],
    root: Path,
    env: dict[str, str],
    heap: int,
    attempt: _Attempt,
) -> Generator[_Driver]:
    if attempt.claim.previous_source is None:
        attempt.span("call-release", attempt.accepted)
        attempt.spawned = time.monotonic()
        env["HOLBUILD_CALL_SPAWN_US"] = str(now_us())
    else:
        env["HOLBUILD_REMOTE_EDIT_EXEC_START_US"] = str(now_us())
    process = subprocess.Popen(command, cwd=root, env=env, start_new_session=True, stdin=subprocess.DEVNULL)
    driver = None
    try:
        driver = _Driver(process, ActionMemory(process, heap + ANON_HEADROOM_MIB, "proof call"))
        try:
            yield driver
        finally:
            if not driver.handed:
                driver.memory.stop()
    except BaseException:
        if driver is None or not driver.handed:
            with contextlib.suppress(ProcessLookupError):
                process.terminate()
        raise
    finally:
        if (driver is None or not driver.handed) and process.poll() is None:
            stopped = attempt.stopping_at
            remaining = _DRAIN_GRACE if stopped is None else stopped + _DRAIN_GRACE - time.monotonic()
            try:
                process.wait(timeout=max(0.1, remaining))
            except subprocess.TimeoutExpired:
                stop_group(process)


def run_call(
    coordinator: Coordinator,
    args: argparse.Namespace,
    releases: Releases,
    protection: Protection,
    claim: CallClaim,
    pins: CallPins,
    phases: Phases,
    started: float,
    preparations: PreparationQueue | None = None,
    *,
    reaper: Reaper | None = None,
    received: float,
) -> bool:
    checks_only = cast(bool, getattr(args, "checks_only", False))
    attempt = _Attempt(coordinator, claim, pins, preparations, checks_only=checks_only, claimed=received)
    with Lease(
        coordinator, str(claim.attempt_token), claim.lease_s, protection, claimed=started, renew=attempt.heartbeat
    ).held(phases) as lease:
        outcome: FinishOutcome
        try:
            outcome = _drive(args, releases, lease, attempt, phases, reaper)
        except DrainStopped:
            outcome = "memory_refused"
        except _PreparationStopped as stopped:
            outcome = stopped.outcome
        except (Unreleased, MissingSpec):
            outcome = "unavailable"
        except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
            print(f"proof call {claim.call_id} failed: {error}", file=sys.stderr)
            outcome = "failed"
        if lease.check():
            # The coordinator requeues unheld or expired leases. A driver drained
            # after lease loss can report "cancelled" without a caller cancellation.
            return True
        if attempt.cancelled:
            outcome = "cancelled"
        elif attempt.wall_expired and (outcome != "done" or not attempt.completed_before_tail):
            outcome = "failed"
        elif coordinator.drain.stop.is_set() and outcome != "done":
            outcome = "memory_refused"
        elif outcome == "done" and attempt.pin_failed:
            outcome = "failed"
        lease.completing.set()
        attempt.record_spans(outcome)
        try:
            attempt.finish(outcome)
        finally:
            lease.stop_renewing()
    return outcome == "memory_refused"
