"""Host-local work authorized by an accepted edit call."""

import contextlib
import fcntl
import json
import os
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
)
from remote_exec.formats import SHA256, FormatError

from .client import COORDINATOR_ERRORS, Coordinator
from .lifecycle import kill_group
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
_CLOSE_REPORT_RETRY_S = 5
_STAGING_PREFIX = "holbuild-prepare-"


@dataclass(frozen=True)
class PreparationSource:
    file: str
    attempt: str
    spec: str

    @classmethod
    def parse(cls, frame: bytes) -> "PreparationSource":
        match cast(JsonValue, json.loads(frame)):
            case {"file": str(file), "attempt": str(attempt), "spec": str(spec)} if SHA256.fullmatch(
                file
            ) and SHA256.fullmatch(spec):
                return cls(file, attempt, spec)
            case _:
                raise FormatError("invalid edit preparation source")


@dataclass(frozen=True)
class _Job:
    key: str
    call: str
    token: str
    file: str
    attempt: str
    spec: str
    checkout: str | None
    heap: int
    worker: str
    deadline_us: int | None
    created_us: int
    leased_us: int

    @classmethod
    def read(cls, path: Path) -> "_Job":
        match cast(JsonValue, json.loads(path.read_text())):
            case {
                "key": str(key),
                "call": str(call),
                "token": str(token),
                "file": str(file),
                "attempt": str(attempt),
                "spec": str(spec),
                "checkout": checkout,
                "heap": int(heap),
                "worker": str(worker),
                "deadline_us": deadline,
                "created_us": int(created),
                "leased_us": int(leased),
            } if (checkout is None or isinstance(checkout, str)) and (deadline is None or isinstance(deadline, int)):
                return cls(key, call, token, file, attempt, spec, checkout, heap, worker, deadline, created, leased)
            case _:
                raise FormatError("invalid queued edit preparation")

    def expired(self) -> bool:
        return self.deadline_us is not None and self.deadline_us <= now_us()


def _running_report(body: str) -> bool:
    match cast(JsonValue, json.loads(body)):
        case {"preparation": {"state": "running"}}:
            return True
        case _:
            return False


def _write(path: Path, value: _Job | PreparationUpdate | str) -> None:
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, prefix=".write-", delete=False) as out:
        scratch = Path(out.name)
        try:
            if isinstance(value, str):
                out.write(value)
            else:
                json.dump(value, out, default=vars, separators=(",", ":"))
            out.flush()
            scratch.replace(path)
        finally:
            scratch.unlink(missing_ok=True)


@contextlib.contextmanager
def _locked(path: Path, *, shared: bool = False, existing: bool = False) -> Generator[None]:
    with path.open("r" if existing else "a") as file:
        fcntl.flock(file, fcntl.LOCK_SH if shared else fcntl.LOCK_EX)
        yield


@contextlib.contextmanager
def _directory_fd(path: Path) -> Generator[int]:
    descriptor = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        yield descriptor
    finally:
        os.close(descriptor)


def _try_lock(path: Path) -> IO[str] | None:
    file = path.open("a")
    try:
        fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        file.close()
        return None
    return file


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
        self.latest = self.directory / "latest"
        self.updates = self.directory / "updates"
        # The action-lock collector sweeps shard contents using lockf.
        self._index_lock = self.directory.parent / "edit-preparation-index.lock"
        self._running_lock = preparation_running_lock(self.directory)
        self._flush_lock = self.directory.parent / "edit-preparation-report.lock"
        self._active: _Running | None = None
        self._reporter: threading.Thread | None = None
        self._report_lock = threading.Lock()
        self._deferred_updates: dict[tuple[str, str], PreparationUpdate] = {}
        self._report_wake = threading.Event()
        self._closing = threading.Event()
        self._close_deadline: float | None = None
        self._worker = worker
        self._cooperate = None if cooperate_dir is None else Path(cooperate_dir).resolve()
        self._charge = child_charge(max_heap) // MIB

    def _make_directories(self) -> None:
        for path in (self.pending, self.latest, self.updates):
            path.mkdir(parents=True, exist_ok=True)

    @staticmethod
    def _key(claim: CallClaim) -> str | None:
        file = None if claim.trace is None else claim.trace.file
        return None if claim.previous_source is None or file is None else sha256(file.encode()).hexdigest()

    @staticmethod
    def _order(claim: CallClaim) -> tuple[int, int] | None:
        trace = claim.trace
        return None if trace is None or trace.created_us is None else (trace.created_us, trace.leased_us)

    def begin(self, claim: CallClaim) -> None:
        if (key := self._key(claim)) is None or (order := self._order(claim)) is None:
            return
        self._make_directories()
        latest = self.latest / key
        with _locked(self._index_lock):
            token = str(claim.attempt_token)
            if latest.exists() and tuple(map(int, latest.read_text().split()[:-1])) > order:
                return
            try:
                _write(latest, f"{order[0]} {order[1]} {token}\n")
            except OSError:
                latest.unlink(missing_ok=True)
                raise
            queued = self.pending / key
            if queued.exists():
                prior = _Job.read(queued)
                self._record(prior, "stopped", reason="deadline" if prior.expired() else "newer_request")
                queued.unlink()
        self._report()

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
        with _locked(self._index_lock):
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
                    _write(self.pending / key, job)
                except OSError:
                    update = self._record(job, "stopped", reason="unavailable", defer_on_error=True)
            else:
                update = self._record(job, "stopped", reason=reason)
        self._report()
        return update

    def start(self, releases: Releases) -> None:
        self._make_directories()
        if next(self.pending.iterdir(), None) is not None or next(self.updates.iterdir(), None) is not None:
            self._report()
        cooperate = self._cooperate
        if cooperate is None or self._active is not None:
            return
        if next(self.pending.iterdir(), None) is None:
            return
        lock = _try_lock(self._running_lock)
        if lock is None:
            return
        try:
            if self._recovering_disk():
                return
            with _locked(self._index_lock):
                if preparation_waiting(self.directory / "waiters"):
                    return
                for path in self.pending.iterdir():
                    if path.name.startswith("."):
                        continue
                    job = _Job.read(path)
                    reason = self._queued_stop_reason(path, job)
                    if reason is not None:
                        self._record(job, "stopped", reason=reason)
                        path.unlink()
                        self._report()
                    else:
                        path.unlink()
                        active = _Running(job, lock)
                        thread = threading.Thread(target=self._run, args=(active, releases, cooperate), daemon=True)
                        self._active = active
                        active.thread = thread
                        thread.start()
                        return
        finally:
            if self._active is None:
                lock.close()

    def stop_for_claim(self, call: CallClaim | None) -> None:
        active = self._active
        if active is not None:
            reason = "foreground"
            if call is not None and self._key(call) == active.job.key:
                order = self._order(call)
                if order is not None and order > (active.job.created_us, active.job.leased_us):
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
            if (active := self._active) is not None:
                active.stop("disk")
            with contextlib.suppress(FileNotFoundError):
                locks.enter_context(_locked(self._running_lock, shared=True, existing=True))
            self._reclaim_staging()
            yield

    def close(self) -> None:
        self._close_deadline = time.monotonic() + _CLOSE_REPORT_RETRY_S
        reason = "drain" if self.coordinator.drain.stop.is_set() else "idle_exit"
        active = self._active
        if active is not None:
            active.stop(reason)
            if active.thread is not None:
                active.thread.join()
        if not self.pending.is_dir():
            return
        try:
            with _locked(self._index_lock):
                for path in self.pending.glob("*"):
                    if path.name.startswith("."):
                        continue
                    job = _Job.read(path)
                    if job.worker == self._worker:
                        reason_to_stop = "deadline" if job.expired() else reason
                        self._record(job, "stopped", reason=reason_to_stop, defer_on_error=True)
                        path.unlink()
        except OSError as error:
            print(f"could not stop queued edit preparation: {error}", file=sys.stderr)
        self._closing.set()
        self._report()
        reporter = self._reporter
        if reporter is not None:
            reporter.join(timeout=max(0.0, self._close_deadline - time.monotonic()))

    def _queued_stop_reason(self, path: Path, job: _Job) -> str | None:
        if job.expired():
            return "deadline"
        if not self._current(job):
            return "newer_request"
        if now_us() - path.stat().st_mtime_ns // 1000 >= _REPORT_TTL_US:
            return "unavailable"
        return None

    def _expire_queued(self) -> float:
        next_poll = 1.0
        with _locked(self._index_lock):
            for path in self.pending.iterdir():
                if path.name.startswith("."):
                    continue
                job = _Job.read(path)
                if reason := self._queued_stop_reason(path, job):
                    self._record(job, "stopped", reason=reason)
                    path.unlink()
                elif job.deadline_us is not None:
                    next_poll = min(next_poll, max(0.0, (job.deadline_us - now_us()) / 1_000_000))
        return next_poll

    def _current(self, job: _Job) -> bool:
        with contextlib.suppress(FileNotFoundError):
            return (self.latest / job.key).read_text().split()[-1] == job.token
        return False

    def _record(
        self,
        job: _Job,
        state: PreparationState,
        *,
        reason: str | None = None,
        seconds: float = 0.0,
        defer_on_error: bool = False,
    ) -> PreparationUpdate:
        # A loop can take the wish just before its local queue limit. Keep
        # its receipt queued through the handoff until its next report.
        expires = (
            now_us() + 2 * _REPORT_TTL_US
            if state == "queued"
            else (now_us() + _REPORT_TTL_US if state == "running" else None)
        )
        receipt = PreparationReceipt(state, seconds, reason=reason)
        update = PreparationUpdate(receipt, expires, job.deadline_us)
        try:
            _write(self.updates / f"{job.call}.{job.token}", update)
        except OSError as error:
            if not defer_on_error:
                raise
            print(f"could not record edit preparation {job.call}: {error}", file=sys.stderr)
            with self._report_lock:
                self._deferred_updates[job.call, job.token] = update
        return update

    def _report(self) -> None:
        with self._report_lock:
            self._report_wake.set()
            if self._reporter is None:
                self._reporter = threading.Thread(target=self._report_loop, daemon=True)
                self._reporter.start()

    def _report_loop(self) -> None:
        try:
            while True:
                self._report_wake.clear()
                if self._closing.is_set():
                    self._finish_reports()
                    return
                delay = 1.0
                try:
                    try:
                        delay = self._expire_queued()
                    finally:
                        self._flush_deferred()
                        self._flush()
                    with self._report_lock:
                        if (
                            not self._report_wake.is_set()
                            and not self._deferred_updates
                            and next(self.pending.iterdir(), None) is None
                            and next(self.updates.iterdir(), None) is None
                        ):
                            self._reporter = None
                            return
                except OSError as error:
                    print(f"could not update edit preparation reports: {error}", file=sys.stderr)
                self._report_wake.wait(delay)
        finally:
            with self._report_lock:
                if self._reporter is threading.current_thread():
                    self._reporter = None

    def _finish_reports(self) -> None:
        deadline = self._close_deadline
        assert deadline is not None
        self._flush_deferred(deadline=deadline)
        try:
            if self._flush(deadline=deadline):
                return
            while any(not path.name.startswith(".") for path in self.updates.iterdir()):
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return
                time.sleep(min(0.05, remaining))
                if self._flush(deadline=deadline):
                    return
        except OSError as error:
            print(f"could not update edit preparation reports: {error}", file=sys.stderr)

    def _send_report(self, call: str, token: str, body: str, deadline: float | None) -> bool | None:
        deadline = self._close_deadline if deadline is None else deadline
        remaining = None if deadline is None else deadline - time.monotonic()
        if remaining is not None and remaining <= 0:
            return None
        try:
            return self.coordinator.report_preparation(call, token, body, remaining=remaining)
        except COORDINATOR_ERRORS as error:
            print(f"could not report edit preparation: {error}", file=sys.stderr)
            return None

    def _flush_deferred(self, *, deadline: float | None = None) -> None:
        with self._report_lock:
            deferred = self._deferred_updates.copy()
        attempts = 2 if deadline is not None else 1
        for (call, token), update in deferred.items():
            body = json.dumps(update, default=vars)
            for _ in range(attempts):
                if self._send_report(call, token, body, deadline) is not None:
                    with self._report_lock:
                        del self._deferred_updates[call, token]
                    break
            else:
                if deadline is None or deadline <= time.monotonic():
                    return

    def _flush(self, *, deadline: float | None = None) -> bool:
        lock = _try_lock(self._flush_lock)
        if lock is None:
            return False
        with lock:
            for path in self.updates.iterdir():
                if path.name.startswith("."):
                    continue
                try:
                    body = path.read_text()
                    call, token = path.name.split(".")
                    stored = self._send_report(call, token, body, deadline)
                    if stored is None:
                        return False
                    if not stored and self._keep_unacknowledged_running_report(body):
                        continue
                    if not self._forget_report(path, body):
                        return False
                except FileNotFoundError:
                    continue
                except COORDINATOR_ERRORS as error:
                    print(f"could not report edit preparation: {error}", file=sys.stderr)
                    return False
        return True

    def _forget_report(self, path: Path, body: str) -> bool:
        index = _try_lock(self._index_lock)
        if index is None:
            return False
        with index:
            if path.read_text() == body:
                path.unlink()
        return True

    def _keep_unacknowledged_running_report(self, body: str) -> bool:
        if not _running_report(body):
            return False
        lock = _try_lock(self._running_lock)
        if lock is None:
            return True
        lock.close()
        return False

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
                                "edit preparation",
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
            print(f"edit preparation {job.call} ended: {error}", file=sys.stderr)
        finally:
            try:
                self._finish(active, active.reason or status, seconds, retained)
            finally:
                self._active = None

    def _finish(self, active: _Running, reason: str, seconds: float, retained: list[PreparedState]) -> None:
        job = active.job
        state = "finished" if reason == "finished" else "stopped"
        receipt = PreparationReceipt(state, seconds, retained, None if state == "finished" else reason)
        update = PreparationUpdate(receipt, deadline_us=job.deadline_us)
        recorded = False
        try:
            with _locked(self._index_lock):
                _write(self.updates / f"{job.call}.{job.token}", update)
            recorded = True
        except OSError as error:
            print(f"could not record edit preparation {job.call}: {error}", file=sys.stderr)
        finally:
            try:
                active.lock.close()
            except OSError as error:
                print(f"could not close the edit preparation lock for {job.call}: {error}", file=sys.stderr)
        if not recorded:
            with self._report_lock:
                self._deferred_updates[job.call, job.token] = update
        self._report()
        print(
            "holbuild-preparation-result-v1 "
            + json.dumps(
                {
                    "event": "preparation",
                    "invocation": job.call,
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
        report = self.updates / f"{job.call}.{job.token}"
        with _locked(self._index_lock):
            # The reporting loop removes this file after the coordinator acknowledges it.
            if not report.exists():
                expires = last_report + _REPORT_TTL_US / 1_000_000
            if now >= expires:
                return None
            self._record(job, "running", seconds=now - began)
        self._report()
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
            if stopped_at >= min(next_report, report_expires):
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
