import contextlib
import fcntl
import os
import sys
import threading
from dataclasses import dataclass
from pathlib import Path
from uuid import UUID

from remote_exec.formats import SHA256

from .client import COORDINATOR_ERRORS, Coordinator

__all__ = ["CallPins"]

_PIN_POLL_SECONDS = 5
_PIN_QUERY_LIMIT = 4096


@dataclass
class _Family:
    fd: int
    references: int = 1


class CallPins:
    """Keep one process lease per family, shared by its uncollected calls."""

    def __init__(self, cache: Path, coordinator: Coordinator) -> None:
        self._store = cache / "checkpoint-store"
        self._coordinator = coordinator
        self._calls: dict[UUID, str] = {}
        self._families: dict[str, _Family] = {}
        self._lock = threading.Lock()
        self._stopped = threading.Event()
        self._thread = threading.Thread(target=self._poll, daemon=True)
        self._thread.start()

    def pin(self, call: UUID, family: str) -> None:
        if not family.startswith("probe-") or not SHA256.fullmatch(family.removeprefix("probe-")):
            raise ValueError("invalid saved proof point family")
        with self._lock:
            if call in self._calls:
                return
            held = self._families.get(family)
            if held is not None:
                held.references += 1
            else:
                path = self._store / f"{family}.lease"
                fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
                try:
                    # The driver is still holding its own read lock during emit.
                    fcntl.lockf(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
                    if not os.path.samestat(os.fstat(fd), path.stat()):
                        raise OSError("saved proof point lease was replaced")
                except BaseException:
                    os.close(fd)
                    raise
                self._families[family] = _Family(fd)
            self._calls[call] = family

    def _poll(self) -> None:
        while not self._stopped.wait(_PIN_POLL_SECONDS):
            try:
                self.sweep()
            except COORDINATOR_ERRORS as error:
                print(f"call pin query failed: {error}", file=sys.stderr)

    def sweep(self) -> None:
        with self._lock:
            calls = list(self._calls)
        for start in range(0, len(calls), _PIN_QUERY_LIMIT):
            released = self._coordinator.call_pins_to_release(calls[start : start + _PIN_QUERY_LIMIT])
            with self._lock:
                for call in released:
                    family = self._calls.pop(call, None)
                    if family is None:
                        continue
                    held = self._families[family]
                    held.references -= 1
                    if not held.references:
                        os.close(held.fd)
                        del self._families[family]

    def close(self) -> None:
        self._stopped.set()
        self._thread.join()
        with self._lock:
            for held in self._families.values():
                with contextlib.suppress(OSError):
                    os.close(held.fd)
            self._families.clear()
            self._calls.clear()

    def __bool__(self) -> bool:
        with self._lock:
            return bool(self._calls)
