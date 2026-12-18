"""Worker records for offline replay of background preparation."""

import contextlib
import json
import sys
from dataclasses import asdict, dataclass
from time import time_ns
from typing import Literal

from remote_exec.call_work import ClaimTrace

__all__ = ["WorkerTrace", "now_us"]

_PREFIX = "holbuild-preparation-v1 "


def now_us() -> int:
    return time_ns() // 1000


@dataclass(frozen=True, slots=True)
class _Worker:
    host: str
    worker: str
    kind: Literal["ordinary", "check"]


@dataclass(frozen=True, slots=True)
class _Span:
    event: Literal["idle", "memory-wait", "claim"]
    start_us: int
    end_us: int
    attempt: str | None = None
    claim: ClaimTrace | None = None


@dataclass(frozen=True, slots=True)
class _Room:
    event: Literal["memory-room"]
    at_us: int
    charge_bytes: int
    spare_bytes: int


@dataclass(frozen=True, slots=True)
class _Exit:
    event: Literal["drain", "idle-exit", "exit"]
    at_us: int


class WorkerTrace:
    def __init__(self, host: str, worker: str, *, checks_only: bool) -> None:
        self._worker = _Worker(host, worker, "check" if checks_only else "ordinary")
        self._idle_since: int | None = now_us()

    def _emit(self, record: _Span | _Room | _Exit) -> None:
        line = _PREFIX + json.dumps(asdict(self._worker) | asdict(record), separators=(",", ":")) + "\n"
        with contextlib.suppress(OSError):
            sys.stderr.write(line)

    def _end_idle(self, at_us: int) -> None:
        start, self._idle_since = self._idle_since, None
        if start is not None and start < at_us:
            self._emit(_Span("idle", start, at_us))

    def claim(
        self,
        started_us: int,
        returned_us: int,
        attempt: str | None,
        claim: ClaimTrace | None,
        *,
        drained_us: int | None = None,
    ) -> None:
        self._end_idle(returned_us if drained_us is None else min(returned_us, drained_us))
        if attempt is None and drained_us is None:
            self._idle_since = returned_us
        self._emit(_Span("claim", started_us, returned_us, attempt, claim))

    def action_ended(self) -> None:
        self._idle_since = now_us()

    def memory_wait(self, started_us: int, ended_us: int) -> None:
        self._emit(_Span("memory-wait", started_us, ended_us))

    def memory_room(self, charge_bytes: int, spare_bytes: int) -> None:
        self._emit(_Room("memory-room", now_us(), charge_bytes, spare_bytes))

    def close(self, *, drained_us: int | None = None, idle_exit: bool = False) -> None:
        ended_us = now_us()
        if drained_us is not None:
            self._end_idle(drained_us)
            self._emit(_Exit("drain", drained_us))
        else:
            self._end_idle(ended_us)
            self._emit(_Exit("idle-exit" if idle_exit else "exit", ended_us))
