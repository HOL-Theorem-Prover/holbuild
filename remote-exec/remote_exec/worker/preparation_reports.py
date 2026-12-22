import fcntl
import json
import sys
import tempfile
import threading
import time
from collections.abc import Callable, Generator
from contextlib import contextmanager
from pathlib import Path
from typing import IO, cast

from remote_exec.call_work import JsonValue, PreparationUpdate

from .client import COORDINATOR_ERRORS, Coordinator

__all__ = ["EditPreparationReports", "lock_file", "try_lock", "write_spool"]

_CLOSE_REPORT_RETRY_S = 5


def _running_report(body: str) -> bool:
    match cast(JsonValue, json.loads(body)):
        case {"preparation": {"state": "running"}}:
            return True
        case _:
            return False


def write_spool(path: Path, text: str) -> None:
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, prefix=".write-", delete=False) as out:
        scratch = Path(out.name)
        try:
            out.write(text)
            out.flush()
            scratch.replace(path)
        finally:
            scratch.unlink(missing_ok=True)


def try_lock(path: Path) -> IO[str] | None:
    file = path.open("a")
    try:
        fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        file.close()
        return None
    return file


@contextmanager
def lock_file(path: Path, *, shared: bool = False, existing: bool = False) -> Generator[None]:
    with path.open("r" if existing else "a") as file:
        fcntl.flock(file, fcntl.LOCK_SH if shared else fcntl.LOCK_EX)
        yield


class EditPreparationReports:
    def __init__(
        self,
        coordinator: Coordinator,
        directory: Path,
        index_lock: Path,
        running_lock: Path,
        expire_queued: Callable[[], float],
    ) -> None:
        self.coordinator = coordinator
        self.pending = directory / "pending"
        self.updates = directory / "updates"
        self._index_lock = index_lock
        self._running_lock = running_lock
        self._flush_lock = directory.parent / "edit-preparation-report.lock"
        self._expire_queued = expire_queued
        self._reporter: threading.Thread | None = None
        self._report_lock = threading.Lock()
        self._deferred_updates: dict[tuple[str, str], PreparationUpdate] = {}
        self._report_wake = threading.Event()
        self._closing = threading.Event()
        self._close_deadline: float | None = None

    def record(
        self,
        call: str,
        token: str,
        update: PreparationUpdate,
        *,
        defer_on_error: bool = False,
    ) -> None:
        try:
            write_spool(self.updates / f"{call}.{token}", json.dumps(update, default=vars, separators=(",", ":")))
        except OSError as error:
            if not defer_on_error:
                raise
            self._defer(call, token, update, error)

    def _defer(self, call: str, token: str, update: PreparationUpdate, error: OSError) -> None:
        print(f"could not record edit preparation {call}: {error}", file=sys.stderr)
        with self._report_lock:
            self._deferred_updates[call, token] = update

    def record_terminal(self, call: str, token: str, update: PreparationUpdate) -> None:
        try:
            with lock_file(self._index_lock):
                self.record(call, token, update)
        except OSError as error:
            self._defer(call, token, update, error)

    def acknowledged(self, call: str, token: str) -> bool:
        return not (self.updates / f"{call}.{token}").exists()

    def begin_close(self) -> None:
        self._close_deadline = time.monotonic() + _CLOSE_REPORT_RETRY_S

    def close(self) -> None:
        deadline = self._close_deadline
        assert deadline is not None
        self._closing.set()
        self.wake()
        if (reporter := self._reporter) is not None:
            reporter.join(timeout=max(0.0, deadline - time.monotonic()))

    def wake(self) -> None:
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
        lock = try_lock(self._flush_lock)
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
        index = try_lock(self._index_lock)
        if index is None:
            return False
        with index:
            if path.read_text() == body:
                path.unlink()
        return True

    def _keep_unacknowledged_running_report(self, body: str) -> bool:
        if not _running_report(body):
            return False
        lock = try_lock(self._running_lock)
        if lock is None:
            return True
        lock.close()
        return False
