"""Idle host-local replay of accepted checked declarations."""

import contextlib
import fcntl
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from collections.abc import Generator
from dataclasses import dataclass, field
from hashlib import sha256
from pathlib import Path
from typing import IO, cast

from remote_exec.call_work import (
    CallClaim,
    JsonValue,
    PreparationReceipt,
    PreparationState,
    PreparationUpdate,
    PreparedState,
    theory_key,
)
from remote_exec.formats import SHA256, FormatError

from .client import Claim, Coordinator
from .lifecycle import kill_group
from .preparation_reports import EditPreparationReports, lock_file, try_lock, write_spool
from .preparation_trace import now_us
from .releases import Releases, Unreleased, exec_action_env
from .telemetry import (
    ANON_HEADROOM_MIB,
    MIB,
    PREPARATION_POLL_SECONDS,
    ActionMemory,
    child_charge,
    preparation_directory,
    preparation_running_lock,
    preparation_waiting,
)

__all__ = ["PreparationQueue", "PreparationSource"]

_REPORT_TTL_US = 120_000_000
_REPORT_INTERVAL_S = 30
_BUILD_PREPARATION_TTL_US = 120_000_000
_STAGING_PREFIX = "holbuild-prepare-"


@dataclass(frozen=True)
class PreparationSource:
    file: str
    attempt: str
    spec: str
    generation: str | None = None

    @classmethod
    def parse(cls, frame: bytes) -> "PreparationSource":
        match cast(JsonValue, json.loads(frame)):
            case {"file": str(file), "attempt": str(attempt), "spec": str(spec), **extra} if SHA256.fullmatch(
                file
            ) and SHA256.fullmatch(spec):
                match extra:
                    case {"generation": str(generation)} if re.fullmatch(r"[0-9]{24}", generation):
                        return cls(file, attempt, spec, generation)
                    case {"generation": _}:
                        raise FormatError("invalid build preparation generation")
                    case _:
                        return cls(file, attempt, spec)
            case _:
                raise FormatError("invalid preparation source")

    @classmethod
    def from_result(cls, result: str) -> "PreparationSource | None":
        try:
            source = cls.parse(Path(f"{result}.prepare").read_bytes())
            return source if source.generation is not None else None
        except FileNotFoundError:
            return None
        except (OSError, ValueError) as error:
            print(f"could not read the build's preparation offer: {error}", file=sys.stderr)
        return None


def _edit_generation(created_us: int, leased_us: int) -> str:
    # Match the checked index's two fixed-width nanosecond stamps.
    return f"{created_us * 1000:024d}.{leased_us * 1000:024d}"


@dataclass(frozen=True)
class _Marker:
    generation: str
    token: str


@dataclass(frozen=True)
class _Job:
    key: str
    call: str | None
    token: str
    file: str
    attempt: str
    spec: str
    checkout: str | None
    heap: int
    worker: str
    deadline_us: int | None
    created_us: int | None = None
    leased_us: int | None = None
    build_generation: str | None = None

    @property
    def generation(self) -> str:
        if self.build_generation is not None:
            return self.build_generation
        assert self.created_us is not None and self.leased_us is not None
        return _edit_generation(self.created_us, self.leased_us)

    @classmethod
    def read(cls, path: Path) -> "_Job":
        match cast(JsonValue, json.loads(path.read_text())):
            case {
                "key": str(key),
                "call": (str() | None) as call,
                "token": str(token),
                "file": str(file),
                "attempt": str(attempt),
                "spec": str(spec),
                "checkout": checkout,
                "heap": int(heap),
                "worker": str(worker),
                "deadline_us": deadline,
                **order,
            } if (checkout is None or isinstance(checkout, str)) and (deadline is None or isinstance(deadline, int)):
                match call, order:
                    case str(), {"created_us": int(created), "leased_us": int(leased)}:
                        generation = None
                    case None, {"build_generation": str(generation)}:
                        created = leased = None
                    case _:
                        raise FormatError("invalid queued preparation order")
                return cls(
                    key, call, token, file, attempt, spec, checkout, heap, worker, deadline, created, leased, generation
                )
            case _:
                raise FormatError("invalid queued preparation")

    def expired(self) -> bool:
        return self.deadline_us is not None and self.deadline_us <= now_us()


@contextlib.contextmanager
def _directory_fd(path: Path) -> Generator[int]:
    descriptor = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        yield descriptor
    finally:
        os.close(descriptor)


@dataclass
class _Running:
    job: _Job
    lock: IO[str]
    mutex: threading.Lock = field(default_factory=threading.Lock)
    stopped: threading.Event = field(default_factory=threading.Event)
    reason: str | None = None
    process: subprocess.Popen[bytes] | None = None
    thread: threading.Thread | None = None
    stop_seconds: float = 0.0

    def start(
        self,
        command: list[str],
        root: Path,
        env: dict[str, str],
        output: IO[bytes],
    ) -> subprocess.Popen[bytes] | None:
        with self.mutex:
            if self.stopped.is_set():
                return None
            launcher = Path(__file__).with_name("preparation_process.py")
            self.process = subprocess.Popen(
                [sys.executable, str(launcher), str(self.lock.fileno()), *command],
                cwd=root,
                env=env,
                start_new_session=True,
                pass_fds=(self.lock.fileno(),),
                stdin=subprocess.PIPE,
                stdout=output,
                stderr=output,
            )
            return self.process

    def running(self) -> bool:
        with self.mutex:
            process = self.process
            return process is not None and not self._reap_if_exited(process)

    @staticmethod
    def _reap_if_exited(process: subprocess.Popen[bytes]) -> bool:
        if process.returncode is not None:
            return True
        # Keep the process-group ID reserved until its descendants have been signalled.
        if os.waitid(os.P_PID, process.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT) is None:
            return False
        _Running._kill_and_wait(process)
        return True

    @staticmethod
    def _kill_and_wait(process: subprocess.Popen[bytes]) -> None:
        kill_group(process)
        process.wait()
        assert process.stdin is not None
        process.stdin.close()

    def stop(self, reason: str) -> None:
        began = time.monotonic()
        with self.mutex:
            if self.reason is not None:
                return
            process = self.process
            if process is not None and self._reap_if_exited(process):
                return
            self.reason = reason
            self.stopped.set()
            if process is not None:
                self._kill_and_wait(process)
            self.stop_seconds = time.monotonic() - began


class PreparationQueue:
    def __init__(
        self,
        cache: Path,
        coordinator: Coordinator,
        *,
        worker: str,
        cooperate_dir: str | None,
        max_heap: int | None,
    ) -> None:
        self.cache = cache.resolve()
        self.cache.mkdir(parents=True, exist_ok=True)
        self._store = self.cache / "checkpoint-store"
        self.coordinator = coordinator
        self.directory = preparation_directory(self.cache)
        self.pending = self.directory / "pending"
        self._build_pending = self.directory / "build-pending"
        # Workers from the previous release still read and write the edit marker.
        self.latest = self.directory / "latest"
        self._build_latest = self.directory / "build-latest"
        self.updates = self.directory / "updates"
        # The action-lock collector sweeps shard contents using lockf.
        self._index_lock = self.directory.parent / "edit-preparation-index.lock"
        self._running_lock = preparation_running_lock(self.directory)
        self._idle_lock = threading.Lock()
        self._idle = False
        self._active: _Running | None = None
        self._reports = EditPreparationReports(
            coordinator,
            self.directory,
            self._index_lock,
            self._running_lock,
            self._expire_queued,
        )
        self._worker = worker
        self._cooperate = None if cooperate_dir is None else Path(cooperate_dir).resolve()
        self._charge = child_charge(max_heap) // MIB

    def _make_directories(self) -> None:
        for path in (self.pending, self._build_pending, self.latest, self._build_latest, self.updates):
            path.mkdir(parents=True, exist_ok=True)

    @staticmethod
    def _jobs_in(directory: Path, pattern: str = "*") -> Generator[Path]:
        yield from (path for path in directory.glob(pattern) if not path.name.startswith("."))

    def _pending_paths(self, pattern: str = "*", *, edits_only: bool = False) -> Generator[Path]:
        yield from self._jobs_in(self.pending, pattern)
        if not edits_only:
            yield from self._jobs_in(self._build_pending, pattern)

    @staticmethod
    def _key(claim: CallClaim) -> str | None:
        file = None if claim.trace is None else claim.trace.file
        return None if claim.previous_source is None or file is None else sha256(file.encode()).hexdigest()

    @staticmethod
    def _order(claim: CallClaim) -> tuple[int, int] | None:
        trace = claim.trace
        if trace is None or trace.created_us is None:
            return None
        return trace.created_us, trace.leased_us

    def begin(self, claim: CallClaim) -> None:
        if (key := self._key(claim)) is None or (order := self._order(claim)) is None:
            return
        self._make_directories()
        with lock_file(self._index_lock):
            self._advance(key, _Marker(_edit_generation(*order), str(claim.attempt_token)), edit_order=order)
        self._reports.wake()

    def _current_marker(self, key: str) -> _Marker | None:
        edit = build = None
        with contextlib.suppress(FileNotFoundError):
            created, leased, token = (self.latest / key).read_text().split()
            edit = _Marker(_edit_generation(int(created), int(leased)), token)
        with contextlib.suppress(FileNotFoundError):
            generation, token = (self._build_latest / key).read_text().split()
            build = _Marker(generation, token)
        if edit is not None and (build is None or edit.generation > build.generation):
            return edit
        return build

    def _advance(self, key: str, marker: _Marker, *, edit_order: tuple[int, int] | None = None) -> bool:
        prior = self._current_marker(key)
        if prior is not None and prior.generation > marker.generation:
            return False
        if edit_order is None:
            latest = self._build_latest / key
            content = f"{marker.generation} {marker.token}\n"
        else:
            latest = self.latest / key
            created, leased = edit_order
            content = f"{created} {leased} {marker.token}\n"
        try:
            write_spool(latest, content)
        except OSError:
            (self.latest / key).unlink(missing_ok=True)
            (self._build_latest / key).unlink(missing_ok=True)
            raise
        for queued in self._pending_paths(key):
            prior = _Job.read(queued)
            self._record(prior, "stopped", reason="deadline" if prior.expired() else "newer_request")
            queued.unlink()
        return True

    def offer_build(
        self,
        claim: Claim,
        source: PreparationSource,
        heap: int,
    ) -> None:
        if source.spec != claim.spec_sha256:
            return
        try:
            self._enqueue_build(claim, source, heap)
        except (OSError, ValueError) as error:
            print(f"could not offer preparation for {claim.theory}: {error}", file=sys.stderr)

    def _enqueue_build(self, claim: Claim, source: PreparationSource, heap: int) -> None:
        generation = source.generation
        if generation is None or self.coordinator.drain.stop.is_set():
            return
        key = sha256(theory_key(claim.theory, claim.checkout).encode()).hexdigest()
        job = _Job(
            key,
            None,
            claim.attempt_token,
            source.file,
            source.attempt,
            source.spec,
            claim.checkout,
            heap,
            self._worker,
            now_us() + _BUILD_PREPARATION_TTL_US,
            build_generation=generation,
        )
        self._make_directories()
        with lock_file(self._index_lock):
            if self._advance(key, _Marker(generation, job.token)):
                self._write_job(job)
        self._reports.wake()

    def _write_job(self, job: _Job) -> None:
        directory = self._build_pending if job.call is None else self.pending
        write_spool(directory / job.key, json.dumps(job, default=vars, separators=(",", ":")))

    def enqueue(self, claim: CallClaim, source: PreparationSource, heap: int) -> PreparationUpdate | None:
        if (key := self._key(claim)) is None or (order := self._order(claim)) is None:
            return None
        job = _Job(
            key,
            str(claim.call_id),
            str(claim.attempt_token),
            source.file,
            source.attempt,
            source.spec,
            claim.checkout,
            heap,
            self._worker,
            claim.edit_deadline_us(now_us()),
            *order,
        )
        with lock_file(self._index_lock):
            reason = None
            if self.coordinator.drain.stop.is_set():
                reason = "drain"
            elif job.expired():
                reason = "deadline"
            elif not self._current(job):
                reason = "newer_request"
            if reason is None:
                update = self._record(job, "queued")
                try:
                    self._write_job(job)
                except OSError:
                    update = self._record(job, "stopped", reason="unavailable", defer_on_error=True)
            else:
                update = self._record(job, "stopped", reason=reason)
        self._reports.wake()
        return update

    def start(self, releases: Releases) -> None:
        with self._idle_lock:
            self._idle = True
        self._start_pending(releases)

    def _start_pending(self, releases: Releases, *, edits_only: bool = False) -> None:
        self._make_directories()
        pending = next(self._pending_paths(edits_only=edits_only), None) is not None
        if pending or next(self.updates.iterdir(), None) is not None:
            self._reports.wake()
        cooperate = self._cooperate
        if cooperate is None or not pending:
            return
        with self._idle_lock:
            if not self._idle or self._active is not None:
                return
        lock = try_lock(self._running_lock)
        if lock is None:
            return
        launched = False
        try:
            if self._recovering_disk():
                return
            with lock_file(self._index_lock):
                if preparation_waiting(self.directory / "waiters"):
                    return
                for path in self._pending_paths(edits_only=edits_only):
                    job = _Job.read(path)
                    reason = self._queued_stop_reason(path, job)
                    if reason is not None:
                        self._record(job, "stopped", reason=reason)
                        path.unlink()
                        self._reports.wake()
                    else:
                        launched = self._launch(path, job, lock, releases, cooperate)
                        return
        finally:
            if not launched:
                lock.close()

    def _launch(self, path: Path, job: _Job, lock: IO[str], releases: Releases, cooperate: Path) -> bool:
        with self._idle_lock:
            if not self._idle or self._active is not None:
                return False
            path.unlink()
            active = _Running(job, lock)
            thread = threading.Thread(target=self._run, args=(active, releases, cooperate), daemon=True)
            active.thread = thread
            thread.start()
            self._active = active
            return True

    def _leave_idle(self) -> _Running | None:
        with self._idle_lock:
            self._idle = False
            return self._active

    def stop_for_claim(self, call: CallClaim | None) -> None:
        active = self._leave_idle()
        if active is not None:
            reason = "foreground"
            if call is not None and self._key(call) == active.job.key:
                order = self._order(call)
                if order is not None and _edit_generation(*order) > active.job.generation:
                    reason = "newer_request"
            active.stop(reason)

    def _recovering_disk(self) -> bool:
        with _directory_fd(self.directory.parent) as descriptor:
            try:
                fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return True
            return False

    def _pending_index(self, marker: Path) -> Path | None:
        if not marker.is_symlink():
            return None
        pending = marker.readlink()
        directory = pending.parent
        slot = directory.parent
        if (
            slot.parent == self._store.absolute() / "checked-index.lease"
            and slot.name.startswith("checked-")
            and directory.name.startswith(".retain-")
            and pending.name == "index"
            and not slot.is_symlink()
            and not directory.is_symlink()
        ):
            return pending
        return None

    def _remove_staging(self, root: Path) -> None:
        for marker in root.glob("retain-*"):
            if (pending := self._pending_index(marker)) is not None:
                with contextlib.suppress(FileNotFoundError):
                    pending.unlink(missing_ok=True)
                    pending.parent.rmdir()
        shutil.rmtree(root)

    def _reclaim_staging(self) -> None:
        for path in self._store.glob(f"{_STAGING_PREFIX}*.lease"):
            if path.is_dir() and not path.is_symlink():
                with contextlib.suppress(FileNotFoundError):
                    self._remove_staging(path)

    @contextlib.contextmanager
    def _staging(self) -> Generator[Path]:
        self._store.mkdir(exist_ok=True)
        self._reclaim_staging()
        root = Path(tempfile.mkdtemp(dir=self._store, prefix=_STAGING_PREFIX, suffix=".lease"))
        try:
            yield root
        finally:
            self._remove_staging(root)

    @contextlib.contextmanager
    def quiesce_for_disk(self) -> Generator[None]:
        with contextlib.ExitStack() as locks:
            with contextlib.suppress(FileNotFoundError):
                descriptor = locks.enter_context(_directory_fd(self.directory.parent))
                fcntl.flock(descriptor, fcntl.LOCK_SH)
            if (active := self._leave_idle()) is not None:
                active.stop("disk")
            with contextlib.suppress(FileNotFoundError):
                locks.enter_context(lock_file(self._running_lock, shared=True, existing=True))
            self._reclaim_staging()
            yield

    def close(self) -> None:
        active = self._leave_idle()
        self._reports.begin_close()
        reason = "drain" if self.coordinator.drain.stop.is_set() else "idle_exit"
        if active is not None:
            active.stop(reason)
            if active.thread is not None:
                active.thread.join()
        if not self.pending.is_dir():
            return
        try:
            with lock_file(self._index_lock):
                for path in self._pending_paths():
                    job = _Job.read(path)
                    if job.worker == self._worker:
                        reason_to_stop = "deadline" if job.expired() else reason
                        self._record(job, "stopped", reason=reason_to_stop, defer_on_error=True)
                        path.unlink()
        except OSError as error:
            print(f"could not stop queued edit preparation: {error}", file=sys.stderr)
        self._reports.close()

    def _queued_stop_reason(self, path: Path, job: _Job) -> str | None:
        if job.expired():
            return "deadline"
        if not self._current(job):
            return "newer_request"
        if now_us() - path.stat().st_mtime_ns // 1000 >= _REPORT_TTL_US:
            return "unavailable"
        return None

    def _expire_queued(self) -> float | None:
        next_poll: float | None = None
        with lock_file(self._index_lock):
            for path in self._pending_paths():
                job = _Job.read(path)
                if reason := self._queued_stop_reason(path, job):
                    self._record(job, "stopped", reason=reason)
                    path.unlink()
                else:
                    delay = 1.0
                    if job.deadline_us is not None:
                        delay = min(delay, max(0.0, (job.deadline_us - now_us()) / 1_000_000))
                    next_poll = delay if next_poll is None else min(next_poll, delay)
        return next_poll

    def _current(self, job: _Job) -> bool:
        marker = self._current_marker(job.key)
        return marker is not None and marker.token == job.token

    def _record(
        self,
        job: _Job,
        state: PreparationState,
        *,
        reason: str | None = None,
        seconds: float = 0.0,
        defer_on_error: bool = False,
    ) -> PreparationUpdate | None:
        if job.call is None:
            return None
        # A loop can take the wish just before its local queue limit. Keep
        # its receipt queued through the handoff until its next report.
        expires = (
            now_us() + 2 * _REPORT_TTL_US
            if state == "queued"
            else (now_us() + _REPORT_TTL_US if state == "running" else None)
        )
        receipt = PreparationReceipt(state, seconds, reason=reason)
        update = PreparationUpdate(receipt, expires, job.deadline_us)
        self._reports.record(job.call, job.token, update, defer_on_error=defer_on_error)
        return update

    def _stop_reason(self, active: _Running, cooperate: Path) -> str | None:
        if active.job.expired():
            return "deadline"
        if self.coordinator.drain.stop.is_set():
            return "drain"
        if self._recovering_disk():
            return "disk"
        if not self._current(active.job):
            return "newer_request"
        if preparation_waiting(self.directory / "waiters") or preparation_waiting(cooperate):
            return "memory"
        if active.job.call is None and next(self._jobs_in(self.pending), None) is not None:
            return "edit_waiting"
        return None

    def _run(self, active: _Running, releases: Releases, cooperate: Path) -> None:
        job = active.job
        seconds = 0.0
        retained: list[PreparedState] = []
        status = "stale"
        try:
            with self._staging() as root:
                head = releases.read_spec(job.spec, local_cache=str(self.cache), local_only=True)
                driver = releases.holbuild(head.version, installed_only=True)
                (root / "spec").write_bytes(head.text)
                (root / "request").write_text(job.file)
                if job.checkout is not None:
                    (root / "checkout").write_text(job.checkout)
                env = exec_action_env(version=head.version, discovery_config=releases.discovery_config)
                env["HOLBUILD_CACHE"] = str(self.cache)
                if "HOLBUILD_REMOTE_CACHE_CURL_CONFIG" in env:
                    env["HOLBUILD_REMOTE_CACHE_CURL_CONFIG"] = os.path.abspath(env["HOLBUILD_REMOTE_CACHE_CURL_CONFIG"])
                command = [
                    driver,
                    "--remote-cache",
                    releases.remote_cache,
                    "--max-heap",
                    str(job.heap),
                    "--cooperate-dir",
                    str(cooperate),
                    "exec-call",
                    job.spec,
                    job.attempt,
                    "--prepare-edit",
                    str(self._charge),
                ]
                began = time.monotonic()
                if reason := self._stop_reason(active, cooperate):
                    active.stop(reason)
                with (root / "preparation.log").open("wb") as output:
                    process = active.start(command, root, env, output)
                    if process is not None:
                        try:
                            memory = ActionMemory(
                                process,
                                job.heap + ANON_HEADROOM_MIB,
                                "checked state preparation",
                                on_exceeded=lambda: active.stop("memory_cap"),
                            )
                            try:
                                self._monitor(active, cooperate, began)
                            finally:
                                memory.stop()
                        finally:
                            active.stop("unavailable")
                            seconds = time.monotonic() - began
                status, retained = self._read_result(root, job)
        except (OSError, ValueError, RuntimeError, Unreleased, subprocess.SubprocessError) as error:
            status = "unavailable"
            print(f"checked state preparation {job.call or job.token} ended: {error}", file=sys.stderr)
        finally:
            try:
                self._finish(active, active.reason or status, seconds, retained)
            finally:
                with self._idle_lock:
                    self._active = None
        if job.call is None:
            # An idle loop may already be inside its next long claim.
            try:
                self._start_pending(releases, edits_only=True)
            except (OSError, ValueError) as error:
                print(f"could not start edit preparation: {error}", file=sys.stderr)

    def _finish(self, active: _Running, reason: str, seconds: float, retained: list[PreparedState]) -> None:
        job = active.job
        state = "finished" if reason == "finished" else "stopped"
        try:
            if job.call is not None:
                receipt = PreparationReceipt(state, seconds, retained, None if state == "finished" else reason)
                self._reports.record_terminal(
                    job.call,
                    job.token,
                    PreparationUpdate(receipt, deadline_us=job.deadline_us),
                )
        finally:
            try:
                active.lock.close()
            except OSError as error:
                print(f"could not close the preparation lock for {job.call or job.token}: {error}", file=sys.stderr)
        if job.call is not None:
            self._reports.wake()
        print(
            "holbuild-preparation-result-v1 "
            + json.dumps(
                {
                    "event": "preparation",
                    "invocation": job.call or job.token,
                    "host": None if self.coordinator.host is None else self.coordinator.host.id,
                    "worker": self._worker,
                    "state": state,
                    "reason": reason,
                    "worker_seconds": seconds,
                    "stop_seconds": active.stop_seconds,
                    "saves": len(retained),
                    "bytes": sum(item.bytes for item in retained),
                    "retained": [item.state for item in retained],
                }
            ),
            file=sys.stderr,
        )

    def _renew_report(self, job: _Job, now: float, began: float, last_report: float, expires: float) -> float | None:
        call = job.call
        assert call is not None
        with lock_file(self._index_lock):
            # The reporting loop removes this file after the coordinator acknowledges it.
            if self._reports.acknowledged(call, job.token):
                expires = last_report + _REPORT_TTL_US / 1_000_000
            if now >= expires:
                return None
            self._record(job, "running", seconds=now - began)
        self._reports.wake()
        return expires

    def _monitor(self, active: _Running, cooperate: Path, began: float) -> None:
        last_report = next_report = began
        report_expires = began + _REPORT_TTL_US / 1_000_000
        while active.running():
            stopped_at = time.monotonic()
            reason = self._stop_reason(active, cooperate)
            if reason is not None:
                active.stop(reason)
                return
            if active.job.call is not None and stopped_at >= min(next_report, report_expires):
                expires = self._renew_report(active.job, stopped_at, began, last_report, report_expires)
                if expires is None:
                    active.stop("worker_lost")
                    return
                report_expires = expires
                last_report = stopped_at
                next_report = stopped_at + _REPORT_INTERVAL_S
            deadline = active.job.deadline_us
            delay = (
                PREPARATION_POLL_SECONDS
                if deadline is None
                else min(PREPARATION_POLL_SECONDS, max(0.0, (deadline - now_us()) / 1_000_000))
            )
            active.stopped.wait(delay)

    def _read_result(self, root: Path, job: _Job) -> tuple[str, list[PreparedState]]:
        retained: list[PreparedState] = []
        status = "failed"
        host = self.coordinator.host
        with contextlib.suppress(FileNotFoundError):
            for line in (root / "preparation-results").read_text().splitlines(keepends=True):
                if not line.endswith("\n"):
                    break
                match line.split():
                    case ["retained", state, size, boundary] if (
                        SHA256.fullmatch(state) and size.isdecimal() and boundary.isdecimal() and host is not None
                    ):
                        pending = self._pending_index(root / f"retain-{boundary}")
                        if pending is not None and pending.parent.is_dir() and not pending.exists():
                            retained.append(PreparedState(job.file, host.id, int(size), state))
                    case [ending] if ending in ("finished", "unused", "memory", "stale"):
                        status = ending
                    case _:
                        continue
        return status, retained
