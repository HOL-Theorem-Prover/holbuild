import itertools
import os
import signal
import subprocess
import threading
import time
from pathlib import Path

import pytest

from remote_exec.formats import parse_result
from remote_exec.worker import runner
from remote_exec.worker.client import Coordinator
from remote_exec.worker.lifecycle import Drain
from remote_exec.worker.protection import Protection
from remote_exec.worker.runner import Lease, Reaper, ResultWake
from remote_exec.worker.telemetry import ActionMemory, Phases
from worker_server import SPEC, Server


def test_the_reaper_stops_its_exec_action_at_the_deadline_and_holds_one_at_a_time() -> None:
    reaper = Reaper(Drain(), "/nonexistent/action.lock")
    first = subprocess.Popen(["sleep", "60"], start_new_session=True)
    reaper.hand(first, time.monotonic() + 60, "pkg:A", ActionMemory(first, 16096, "pkg:A"))
    # One that ignores SIGTERM is killed at its deadline, not 2 s after it
    second = subprocess.Popen(["sh", "-c", "trap '' TERM; while :; do sleep 0.1; done"], start_new_session=True)
    stop_at = time.monotonic() + 0.5
    reaper.hand(second, stop_at, "pkg:B", ActionMemory(second, 16096, "pkg:B"))
    assert first.returncode is not None
    while second.poll() is None and time.monotonic() < stop_at + 5:
        time.sleep(0.05)
    assert second.returncode is not None
    assert time.monotonic() < stop_at + 1.5
    reaper.stop()


def test_a_result_wake_whose_thread_cannot_start_closes_what_it_opened(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    def refuse(self: threading.Thread) -> None:
        raise RuntimeError("can't start new thread")

    process = subprocess.Popen(["sleep", "30"])
    try:
        before = set(os.listdir("/proc/self/fd"))
        monkeypatch.setattr(threading.Thread, "start", refuse)
        assert ResultWake.start(str(tmp_path), process, threading.Event()) is None
        assert set(os.listdir("/proc/self/fd")) == before
    finally:
        process.kill()
        process.wait()


class FlakyCoordinator:
    def __init__(self, errors: int, alive: bool = True) -> None:
        self.drain = Drain()
        self.errors = errors
        self.alive = alive
        self.beats: list[float] = []

    def heartbeat(self, token: str) -> bool:
        self.beats.append(time.monotonic())
        if len(self.beats) <= self.errors:
            raise OSError("unreachable")
        return self.alive


def test_a_failed_heartbeat_is_retried_soon(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(runner, "HEARTBEAT_RETRY_SECONDS", 0.2)
    coordinator = FlakyCoordinator(errors=1)
    with Lease(coordinator, "t1", 3, Protection(None, None)).held(Phases()) as lease:  # type: ignore[arg-type]
        deadline = time.monotonic() + 5
        while len(coordinator.beats) < 2 and time.monotonic() < deadline:
            time.sleep(0.05)
    assert len(coordinator.beats) >= 2
    assert coordinator.beats[1] - coordinator.beats[0] < 0.45
    assert not lease.lost.is_set()


def test_a_lease_that_cannot_be_renewed_is_lost_when_it_expires(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(runner, "HEARTBEAT_RETRY_SECONDS", 0.2)
    coordinator = FlakyCoordinator(errors=1_000_000)
    started = time.monotonic()
    with Lease(coordinator, "t1", 3, Protection(None, None)).held(Phases()) as lease:  # type: ignore[arg-type]
        lost = lease.lost.wait(6)
        lost_after = time.monotonic() - started
    assert lost and coordinator.drain.wake.is_set()
    assert 2.9 <= lost_after < 4, lost_after
    assert len(coordinator.beats) >= 3


class ScriptedCoordinator(FlakyCoordinator):
    def __init__(self, failures: list[bool]) -> None:
        super().__init__(errors=0)
        self.failures = failures

    def heartbeat(self, token: str) -> bool:
        self.beats.append(time.monotonic())
        if len(self.beats) <= len(self.failures) and self.failures[len(self.beats) - 1]:
            raise OSError("unreachable")
        return True


def test_failed_heartbeats_back_off(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(runner, "HEARTBEAT_RETRY_SECONDS", 0.6)
    monkeypatch.setattr(runner.random, "uniform", lambda low, high: low)
    coordinator = ScriptedCoordinator([True, True, True, False, True, False])
    with Lease(coordinator, "t1", 6, Protection(None, None)).held(Phases()) as lease:  # type: ignore[arg-type]
        deadline = time.monotonic() + 12
        while len(coordinator.beats) < 6 and time.monotonic() < deadline:
            time.sleep(0.05)
    gaps = [later - earlier for earlier, later in itertools.pairwise(coordinator.beats)]
    assert not lease.lost.is_set()
    # Half of 0.6, 1.2, then 2.4 capped at the 2 s interval; a renewal, then a failure waits half the base again.
    expected = [0.3, 0.6, 1.0, 2.0, 0.3]
    assert len(gaps) == len(expected) and all(abs(gap - want) < 0.1 for gap, want in zip(gaps, expected)), gaps


class StuckCoordinator:
    def __init__(self) -> None:
        self.drain = Drain()
        self.release = threading.Event()

    def heartbeat(self, token: str) -> bool:
        self.release.wait()
        return True


def lost_after(lease: Lease) -> float:
    started = time.monotonic()
    while not lease.check() and time.monotonic() - started < 10:
        time.sleep(0.05)
    return time.monotonic() - started


def test_a_blocked_heartbeat_does_not_hold_the_action_past_its_lease() -> None:
    coordinator = StuckCoordinator()
    try:
        with Lease(coordinator, "t1", 3, Protection(None, None)).held(Phases()) as lease:  # type: ignore[arg-type]
            elapsed = lost_after(lease)
            assert 2.9 <= elapsed < 3.5, elapsed
            assert coordinator.drain.wake.is_set()
            coordinator.release.set()
    finally:
        coordinator.release.set()


def test_a_lease_runs_from_the_claim_time_it_is_given() -> None:
    coordinator = StuckCoordinator()
    try:
        claimed = time.monotonic() - 2
        with Lease(coordinator, "t1", 3, Protection(None, None), claimed=claimed).held(Phases()) as lease:  # type: ignore[arg-type]
            elapsed = lost_after(lease)
            assert elapsed < 1.5, elapsed
            coordinator.release.set()
    finally:
        coordinator.release.set()


def test_taking_a_lease_counts_as_lease(tmp_path: Path, server: Server) -> None:
    switch = tmp_path / "protect"
    switch.write_text("#!/bin/sh\nsleep 0.5\n")
    switch.chmod(0o755)
    phases = Phases()

    with Lease(Coordinator(server.url, "w"), "t1", 60, Protection(str(switch), None)).held(phases):
        pass

    assert phases.take()["lease"] >= 0.5


@pytest.mark.parametrize(
    ("returncode", "draining", "failure", "cause"),
    [
        (-signal.SIGKILL, False, "memory", "SIGKILL"),
        (128 + signal.SIGKILL, False, "memory", "SIGKILL"),
        (-signal.SIGTERM, False, "unavailable", "SIGTERM"),
        (128 + signal.SIGTERM, False, "unavailable", "SIGTERM"),
        (-signal.SIGINT, False, "unavailable", "SIGINT"),
        (128 + signal.SIGINT, False, "unavailable", "SIGINT"),
        (-signal.SIGKILL, True, "unavailable", "drained"),
        (70, True, "unavailable", "drained"),
        (70, False, None, None),
        (1, False, None, None),
    ],
)
def test_recordless_failure_names_interruptions_and_kills(
    returncode: int, draining: bool, failure: str | None, cause: str | None
) -> None:
    recordless = runner.recordless_failure(returncode, draining)
    if failure is None:
        assert recordless is None
    else:
        assert recordless is not None and recordless[0] == failure and cause in recordless[1]


def test_a_failure_detail_is_one_line_of_printable_ascii() -> None:
    record = runner.failed_record(SPEC, "spec-rejected", "bad\nspec=\x00\u00e9" + "x" * 600)
    assert record.endswith(f"\nfailure=spec-rejected\ndetail=bad spec=  {'x' * 489}\n")
    assert parse_result(record).detail == f"bad spec=  {'x' * 489}"
