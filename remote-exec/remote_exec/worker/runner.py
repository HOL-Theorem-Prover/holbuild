import contextlib
import ctypes
import fcntl
import os
import random
import select
import subprocess
import sys
import threading
import time
from collections.abc import Iterator
from typing import Any

from . import lifecycle
from .client import COORDINATOR_ERRORS, Coordinator
from .lifecycle import Drain, stop_group
from .protection import Protection
from .telemetry import ActionMemory, Phases


POLL_SECONDS = 0.1
# Jitter keeps workers from retrying in step during a coordinator outage.
HEARTBEAT_RETRY_SECONDS = 5.0


class Lease:
    """Renew the lease through result posting and enable protection alongside the spec read."""

    def __init__(
        self, coordinator: Coordinator, token: str, lease_s: float, protection: Protection,
        *, claimed: float | None = None,
    ) -> None:
        self.coordinator = coordinator
        self.token = token
        self.lease_s = lease_s
        self.interval = max(1.0, lease_s / 3)
        # Measure expiry from the request send time to allow for time spent in transit.
        self.expires = (time.monotonic() if claimed is None else claimed) + lease_s
        self.protection = protection
        self.lost = threading.Event()
        self.completing = threading.Event()  # the result is being posted: a stale lease no longer stops anything
        self.checking = threading.Lock()
        self.done = threading.Event()
        self.refused = False  # ECS refused to protect the task for the action: it is being scaled in or replaced
        self.memory: ActionMemory | None = None  # exec-action's, once it started
        self.enabled = threading.Event()  # the enable at the lease's start has its answer: ``refused`` is final
        self.thread = threading.Thread(target=self._beat, daemon=True)

    @contextlib.contextmanager
    def held(self, phases: Phases) -> Iterator["Lease"]:
        """Time lease setup and teardown. Keep protection on for the next claim."""
        with phases.timed("lease"):
            self.thread.start()
        try:
            yield self
        finally:
            self.done.set()
            with phases.timed("lease"):
                deadline = self.coordinator.drain.deadline
                self.thread.join(timeout=None if deadline is None else max(
                    0.0, deadline + self.coordinator.drain.publish_seconds + 7 - time.monotonic()
                ))

    def protected(self, phases: Phases) -> bool:
        with phases.timed("lease"):
            self.enabled.wait()
        return not self.refused

    def check(self) -> bool:
        # The action checks expiry independently of a possibly blocked heartbeat.
        with self.checking:
            if not self.lost.is_set() and not self.completing.is_set() and time.monotonic() >= self.expires:
                print("lease ran out without a renewal; stopping the action", file=sys.stderr)
                self._lose()
        return self.lost.is_set()

    def _beat(self) -> None:
        if not self.coordinator.drain.stop.is_set():
            self.refused = not self.protection.set(enabled=True, timeout=5)
        self.enabled.set()
        wait = self.interval
        retry = HEARTBEAT_RETRY_SECONDS
        while not self.check():
            left = self.expires - time.monotonic()
            if self.done.wait(wait if left <= 0 or self.completing.is_set() else min(wait, left)):
                return
            if self.check():
                return
            sent = time.monotonic()
            try:
                alive = self.coordinator.heartbeat(self.token)
            except COORDINATOR_ERRORS as error:
                wait = min(retry, self.interval) * random.uniform(0.5, 1.0)
                retry *= 2
                print(f"heartbeat failed, retrying in {wait:.1f} s: {error}", file=sys.stderr)
                continue
            if not alive:
                # A heartbeat that crossed the posted result finds its token spent: the lease ended as it should.
                if not self.completing.is_set():
                    print("lease lost; stopping the action", file=sys.stderr)
                    self._lose()
                return
            with self.checking:
                if self.lost.is_set():
                    return
                self.expires = sent + self.lease_s
            wait = self.interval
            retry = HEARTBEAT_RETRY_SECONDS
            if not self.done.is_set() and not self.coordinator.drain.stop.is_set():
                self.protection.set(enabled=True, timeout=5)

    def _lose(self) -> None:
        self.lost.set()
        self.coordinator.drain.wake.set()


def released(lock: str) -> bool:
    """Probe the action-root lock. Releases before 0.14.94 hold it until exit."""
    try:
        fd = os.open(lock, os.O_RDWR)
    except FileNotFoundError:
        return False
    try:
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return False
    finally:
        os.close(fd)
    return True


class Reaper:
    """Own one post-result process and its memory sampler while the worker runs its next action."""

    def __init__(self, drain: Drain, lock: str) -> None:
        self.drain = drain
        self.lock = lock
        self.running: tuple[threading.Thread, threading.Event] | None = None

    def hand(self, process: subprocess.Popen[Any], deadline: float, theory: str, memory: ActionMemory) -> None:
        self.stop()
        stop = threading.Event()
        thread = threading.Thread(target=self._reap, args=(process, deadline, theory, stop, memory), daemon=True)
        thread.start()
        self.running = thread, stop

    def stop_soon(self) -> None:
        if self.running is not None:
            self.running[1].set()

    def busy(self) -> bool:
        return self.running is not None and self.running[0].is_alive()

    def stop(self) -> None:
        if self.running is None:
            return
        thread, stop = self.running
        stop.set()
        thread.join()
        self.running = None

    def _reap(self, process: subprocess.Popen[Any], deadline: float, theory: str, stop: threading.Event,
              memory: ActionMemory) -> None:
        # Enforce the deadline even while stop_group waits for exit.
        hard_stop = threading.Timer(max(0.0, deadline - time.monotonic()), lifecycle.kill_group, (process,))
        hard_stop.daemon = True
        hard_stop.start()
        try:
            while process.poll() is None and not self.drain.stop.is_set() and time.monotonic() < deadline:
                if stop.wait(min(POLL_SECONDS, max(0.0, deadline - time.monotonic()))):
                    break
            if process.poll() is None:
                print(f"{theory}: stopping exec-action's work after its result", file=sys.stderr, flush=True)
            if memory.detail is None:
                stop_group(process)
            else:
                process.wait()
        finally:
            hard_stop.cancel()
            memory.stop()
        print(f"{theory}: exit {process.returncode} after the result", file=sys.stderr, flush=True)


IN_CREATE, IN_MOVED_TO = 0x100, 0x80


class ResultWake:
    """Wake on result or outline creation or process exit. Fall back to polling if either probe fails."""

    @classmethod
    def start(cls, directory: str, process: subprocess.Popen[Any], wake: threading.Event) -> "ResultWake | None":
        try:
            libc = ctypes.CDLL(None, use_errno=True)
            inotify = libc.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
        except (AttributeError, OSError):
            return None
        if inotify < 0:
            return None
        try:
            if libc.inotify_add_watch(inotify, os.fsencode(directory), IN_CREATE | IN_MOVED_TO) < 0:
                raise OSError(ctypes.get_errno(), "inotify_add_watch")
            pidfd = os.pidfd_open(process.pid)
        except (AttributeError, OSError):
            os.close(inotify)
            return None
        try:
            return cls(inotify, pidfd, wake)
        except (OSError, RuntimeError):
            os.close(inotify)
            os.close(pidfd)
            return None

    def __init__(self, inotify: int, pidfd: int, wake: threading.Event) -> None:
        self.inotify = inotify
        self.pidfd = pidfd
        self.wake = wake
        # Closing the write end stops the thread.
        self.stop_read, self.stop_write = os.pipe()
        self.thread = threading.Thread(target=self._watch, daemon=True)
        try:
            self.thread.start()
        except RuntimeError:
            os.close(self.stop_read)
            os.close(self.stop_write)
            raise

    def close(self) -> None:
        os.close(self.stop_write)
        self.thread.join()

    def _watch(self) -> None:
        poller = select.poll()
        for fd in (self.inotify, self.pidfd, self.stop_read):
            poller.register(fd, select.POLLIN)
        try:
            while True:
                ready = {fd for fd, _ in poller.poll()}
                if self.stop_read in ready:
                    return
                if self.inotify in ready:
                    with contextlib.suppress(BlockingIOError):
                        while os.read(self.inotify, 4096):
                            pass
                    self.wake.set()
                if self.pidfd in ready:
                    self.wake.set()
                    return
        finally:
            for fd in (self.inotify, self.pidfd, self.stop_read):
                os.close(fd)
