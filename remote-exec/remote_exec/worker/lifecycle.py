import contextlib
import os
import signal
import subprocess
import threading
import time
from collections.abc import Iterator
from typing import Any

from remote_exec.formats import PROCESS_STOP_GRACE_SECONDS


class DrainStopped(BaseException):
    """Stop an idle wait or preparation without treating shutdown as an action failure."""


class Drain:
    """One SIGTERM stops claims and gives the running action a fixed grace period."""

    def __init__(self, seconds: float = 20) -> None:
        self.seconds = seconds
        self.stop = threading.Event()
        self.wake = threading.Event()
        self.heartbeat_wake = threading.Event()
        self.deadline: float | None = None
        self.requested_us: int | None = None
        self.interrupt = False
        self.publish_seconds = 0.0

    def request(self, *_: object) -> None:
        if self.deadline is not None:
            return
        self.deadline = time.monotonic() + self.seconds
        self.requested_us = time.time_ns() // 1000
        self.stop.set()
        self.heartbeat_wake.set()
        self.wake.set()
        if self.interrupt:
            self.interrupt = False
            raise DrainStopped

    def remaining(self) -> float:
        return float("inf") if self.deadline is None else max(0.0, self.deadline - time.monotonic())

    @contextlib.contextmanager
    def interruptible(self) -> Iterator[None]:
        """Interrupt a blocking leaf call; cleanup outside this scope cannot be interrupted."""
        try:
            self.interrupt = True
            if self.stop.is_set():
                raise DrainStopped
            yield
        finally:
            self.interrupt = False

    @contextlib.contextmanager
    def installed(self) -> Iterator[None]:
        previous = signal.signal(signal.SIGTERM, self.request)
        try:
            yield
        finally:
            signal.signal(signal.SIGTERM, previous)


def stop_group(process: subprocess.Popen[Any]) -> None:
    """Terminate and reap our session, including descendants that outlive its leader."""
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        process.wait()
        return
    deadline = time.monotonic() + PROCESS_STOP_GRACE_SECONDS
    while time.monotonic() < deadline:
        process.poll()
        try:
            os.killpg(process.pid, 0)
        except ProcessLookupError:
            break
        time.sleep(min(0.05, max(0.0, deadline - time.monotonic())))
    with contextlib.suppress(ProcessLookupError):
        os.killpg(process.pid, signal.SIGKILL)
    process.wait()


def kill_group(process: subprocess.Popen[Any]) -> None:
    """Kill our session at once, from another thread; the worker reaps it with ``stop_group``."""
    with contextlib.suppress(ProcessLookupError):
        os.killpg(process.pid, signal.SIGKILL)
