import errno
import fcntl
import json
import os
import signal
import subprocess
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from pathlib import Path
from typing import IO
from unittest.mock import Mock, patch

import pytest
from remote_exec.worker.preparation import PreparationSource
from remote_exec.worker import runner, telemetry
from remote_exec.worker.runner import wait_for_memory
from remote_exec.worker.telemetry import (
    CheckMemory,
    HostMemory,
    HostTelemetry,
    SharedPreparationWait,
    legacy_preparation_wait,
    preparation_directory,
    preparation_running_lock,
)
from worker_host import GIB, wait_for_file
from worker_preparation import SAVED, SOURCE, PreparationHost, concurrently, wait_for_host_report


@pytest.mark.parametrize("marker_error", [False, True])
def test_only_one_idle_ordinary_loop_prepares_and_a_new_edit_can_stop_it(
    preparation_host: PreparationHost,
    marker_error: bool,
) -> None:
    h = preparation_host
    first, second, reserved = (h.queue("first"), h.queue("second"), h.queue("reserved", checks_only=True))
    claim = h.edit()
    h.enqueue(reserved, claim)
    (h.memory.dir / "preparation-yield").touch()
    reserved.start(h.releases)
    assert not h.started.exists()
    concurrently(lambda: first.start(h.releases), lambda: second.start(h.releases))
    wait_for_file(h.started)
    for _ in range(3):
        first.start(h.releases)
        second.start(h.releases)
        assert not h.lease_free()
    assert len(h.started.read_text().splitlines()) == 1

    replacement = h.edit()
    if marker_error:
        with (
            patch("tempfile.NamedTemporaryFile", side_effect=OSError(errno.ENOSPC, "disk full")),
            pytest.raises(OSError, match="disk full"),
        ):
            reserved.begin(replacement)
    else:
        reserved.begin(replacement)
    preparation = h.terminal(claim)
    assert preparation["reason"] == "newer_request"
    assert preparation["worker_seconds"] > 0
    assert preparation["retained"] == [{"file": SOURCE, "state": SAVED, "host": "home", "bytes": 4096}]
    assert not list(h.cache.glob("checkpoint-store/checked-index.lease/*/.retain-*"))
    assert h.lease_free()


def test_a_drain_stops_running_and_never_started_work(preparation_host: PreparationHost) -> None:
    h = preparation_host
    loop = h.queue("draining")
    active = h.edit()
    h.enqueue(loop, active)
    loop.start(h.releases)
    wait_for_file(h.started)
    waiting = h.edit()
    assert waiting.trace is not None
    waiting = replace(waiting, trace=replace(waiting.trace, file="other theory"))
    h.enqueue(loop, waiting)
    loop.coordinator.drain.stop.set()
    loop.close()
    assert h.terminal(active)["reason"] == "drain"
    assert h.terminal(waiting)["reason"] == "drain"
    assert h.terminal(waiting)["worker_seconds"] == 0
    assert h.lease_free()


def test_close_retries_disk_reports_after_lock_contention_and_timeout(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    h = preparation_host
    loop = h.queue("draining")
    active = h.edit()
    h.enqueue(loop, active)
    waiting = h.edit()
    assert waiting.trace is not None
    waiting = replace(waiting, trace=replace(waiting.trace, file="checkout:waiting"))
    report = loop.coordinator.report_preparation
    timed_out = False
    retry_time: float | None = None

    def report_on_drain(call: str, token: str, body: str, *, remaining: float | None = None) -> None:
        nonlocal timed_out, retry_time
        if json.loads(body)["preparation"]["state"] == "stopped":
            if not timed_out:
                assert retry_time is not None
                timed_out = True
                retry_time += 4.7
                raise TimeoutError("preparation report timed out")
            assert remaining is not None and 0 < remaining < 0.5
        report(call, token, body, remaining=remaining)

    monkeypatch.setattr(loop.coordinator, "report_preparation", report_on_drain)
    with (loop.directory.parent / "edit-preparation-report.lock").open("a") as sibling:
        fcntl.flock(sibling, fcntl.LOCK_EX)
        loop.start(h.releases)
        wait_for_file(h.started)
        h.enqueue(loop, waiting)

        def now() -> float:
            return time.monotonic() if retry_time is None else retry_time

        def sleep(seconds: float) -> None:
            nonlocal retry_time
            retry_time = now() + seconds
            fcntl.flock(sibling, fcntl.LOCK_UN)

        monkeypatch.setattr("remote_exec.worker.preparation.time", Mock(wraps=time, monotonic=now, sleep=sleep))
        loop.coordinator.drain.stop.set()
        loop.close()

    assert timed_out
    stopped = {call for call, update in h.sink.preparations if update["preparation"]["state"] == "stopped"}
    assert stopped == {str(active.call_id), str(waiting.call_id)}
    terminal = h.terminal(active)
    assert terminal["reason"] == "drain" and terminal["worker_seconds"] > 0
    assert terminal["retained"] == [{"file": SOURCE, "state": SAVED, "host": "home", "bytes": 4096}]
    assert h.terminal(waiting)["reason"] == "drain"
    assert h.lease_free()


@pytest.mark.parametrize("running", [False, True])
def test_an_older_edit_retried_late_does_not_supersede_a_newer_edit(
    preparation_host: PreparationHost,
    running: bool,
) -> None:
    h = preparation_host
    first, second = h.queue("first"), h.queue("second")
    newer = h.edit()
    retry = h.edit(elapsed=1)
    assert retry.trace is not None
    retry = replace(retry, trace=replace(retry.trace, ready_us=retry.trace.leased_us))
    h.enqueue(first, newer)
    if running:
        first.start(h.releases)
        wait_for_file(h.started)
    h.enqueue(second, retry)
    assert h.terminal(retry)["reason"] == "newer_request"
    first.start(h.releases)
    wait_for_file(h.started)
    first.stop_for_claim(None)
    assert h.terminal(newer)["reason"] == "foreground"


def test_preparation_driver_exit_releases_its_descendants_lease(preparation_host: PreparationHost) -> None:
    h = preparation_host
    loop = h.queue("preparing")
    claim = h.edit()
    h.enqueue(loop, claim)
    loop.start(h.releases)
    wait_for_file(h.started)
    pid = int(h.driver_pid.read_text())
    os.kill(pid, signal.SIGKILL)
    try:
        assert h.terminal(claim)["reason"] == "failed"
        assert h.lease_free()
    finally:
        if not h.lease_free():
            os.killpg(pid, signal.SIGKILL)


def test_failed_queued_receipt_leaves_no_runnable_wish(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    h = preparation_host
    loop = h.queue("answering")
    claim = h.edit()
    loop.begin(claim)
    replace_file = Path.replace

    def fail_receipt_write(path: Path, target: Path) -> Path:
        if target.parent == loop.updates:
            raise OSError(errno.ENOSPC, "disk full")
        return replace_file(path, target)

    monkeypatch.setattr(Path, "replace", fail_receipt_write)
    with pytest.raises(OSError, match="disk full"):
        loop.enqueue(claim, PreparationSource(SOURCE, "accepted", h.spec), 3072)
    assert not list(loop.pending.iterdir())


def test_queued_preparation_retries_expiry_after_a_terminal_write_fails(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    h = preparation_host
    loop = h.queue("expiring")
    claim = h.edit(elapsed=0.65, wall=1)
    h.enqueue(loop, claim)
    failed = threading.Event()
    real_replace = Path.replace

    def replace_file(path: Path, target: Path) -> Path:
        if target.parent == loop.updates:
            failed.set()
            raise OSError(errno.ENOSPC, "disk full")
        return real_replace(path, target)

    with monkeypatch.context() as fault:
        fault.setattr(Path, "replace", replace_file)
        assert failed.wait(3)
    assert h.terminal(claim)["reason"] == "deadline"

    following = h.edit(elapsed=0.65, wall=1)
    h.enqueue(loop, following)
    assert h.terminal(following)["reason"] == "deadline"


@pytest.mark.parametrize("running", [False, True])
def test_preparation_uses_the_request_deadline_including_queue_time(
    preparation_host: PreparationHost, running: bool
) -> None:
    h = preparation_host
    loop = h.queue("deadline")
    claim = h.edit(elapsed=0.65, wall=1)
    h.enqueue(loop, claim)
    if running:
        loop.start(h.releases)
        wait_for_file(h.started)
    else:
        time.sleep(0.36)
        loop.start(h.releases)
    record = h.terminal(claim)
    assert record["reason"] == "deadline"
    if running:
        assert h.lease_free()
        assert 0 < record["worker_seconds"] < 0.39
    else:
        assert record["worker_seconds"] == 0
        assert not h.started.exists()


def test_preclaim_wait_takes_back_a_preparations_lease_during_a_save(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    h = preparation_host
    monkeypatch.setenv("HOLBUILD_CACHE", str(h.cache))
    loop = h.queue("preparing")
    h.memory.lease(3 * GIB)
    (h.memory.dir / "budget").write_text(f"{6 * GIB}\n")
    claim = h.edit()
    h.enqueue(loop, claim)
    loop.start(h.releases)
    wait_for_file(h.started)
    assert not wait_for_host_report(loop.coordinator.host, for_call=True).memory_short
    assert h.memory.memory().shortfall(3 * GIB) is not None
    h.memory.available(5 * GIB)
    assert wait_for_host_report(loop.coordinator.host, for_call=True).mem_available == 5 * GIB
    check = HostTelemetry(str(h.root / "cooperate-check"), 3 * GIB, checks_only=True)
    check_report = wait_for_host_report(check, for_call=True)
    assert check_report.mem_available == 5 * GIB and check_report.reserved == 0
    h.memory.available(40 * GIB)
    began = time.monotonic()
    wait_for_memory(str(h.memory.dir), 3 * GIB)
    elapsed = time.monotonic() - began
    print(f"preclaim memory handoff took {elapsed * 1000:.1f} ms")
    assert elapsed < 0.1
    assert h.lease_free()
    assert h.terminal(claim)["reason"] == "memory"


def test_ordinary_preclaim_rechecks_when_the_preparation_disappears_between_samples(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    h = preparation_host
    loop = h.queue("preparing")
    claim = h.edit()
    h.enqueue(loop, claim)
    loop.start(h.releases)
    wait_for_file(h.started)
    h.memory.lease(3 * GIB)
    h.memory.available(5 * GIB)
    original_read = HostMemory.read
    after_release = False

    def read(_cls: type[HostMemory], directory: str | None, *, wait: bool = True) -> HostMemory:
        nonlocal after_release
        sample = original_read(directory, wait=wait)
        if directory == str(h.memory.dir) and sample.preparation is not None:
            loop.stop_for_claim(None)
        elif directory is None and not after_release:
            assert h.lease_free()
            after_release = True
            h.memory.available(40 * GIB)
        return sample

    monkeypatch.setattr(HostMemory, "read", classmethod(read))
    began = time.monotonic()
    wait_for_memory(str(h.memory.dir), 3 * GIB)
    assert after_release and time.monotonic() - began < 0.1


def test_legacy_driver_reclaims_preparation_after_releasing_its_first_lease(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    h = preparation_host
    monkeypatch.setenv("HOLBUILD_CACHE", str(h.cache))
    loop = h.queue("preparing")
    claim = h.edit()
    h.enqueue(loop, claim)
    h.memory.lease(3 * GIB)
    saw_first_lease = threading.Event()
    held_admission = False
    original_session = telemetry.lease_session

    def session(name: str) -> int | None:
        nonlocal held_admission
        found = original_session(name)
        if found == driver.pid:
            with (h.memory.dir / "lock").open() as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    held_admission = True
            saw_first_lease.set()
        return found

    monkeypatch.setattr(telemetry, "lease_session", session)
    with (
        legacy_preparation_wait("0.15.89", str(h.memory.dir), 3 * GIB, loop.coordinator.drain) as spawned,
        subprocess.Popen(["sleep", "120"], start_new_session=True) as driver,
    ):
        try:
            first_lease = h.memory.dir / f"lease-{driver.pid:x}"
            with first_lease.open("w") as lease:
                fcntl.flock(lease, fcntl.LOCK_EX)
                lease.write(f"{3 * GIB}\n")
                lease.flush()
                spawned(driver)
                assert saw_first_lease.wait(2) and held_admission
            loop.start(h.releases)
            wait_for_file(h.started)
            h.memory.available(5 * GIB)
            began = time.monotonic()
            assert h.terminal(claim)["reason"] == "memory"
            assert time.monotonic() - began < 0.1
        finally:
            driver.terminate()


def test_legacy_check_does_not_count_its_own_pending_start(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    h = preparation_host
    monkeypatch.setenv("HOLBUILD_CACHE", str(h.cache))
    loop = h.queue("preparing")
    h.enqueue(loop, h.edit())
    loop.start(h.releases)
    wait_for_file(h.started)
    h.memory.available(8 * GIB)
    check = CheckMemory(str(h.root / "cooperate-check"))
    samples: list[str | None] = []
    observed = threading.Event()
    sample = CheckMemory.shortfall

    def shortfall(memory: CheckMemory, *, excluding: int | None = None) -> str | None:
        result = sample(memory, excluding=excluding)
        if excluding is not None:
            samples.append(result)
            observed.set()
        return result

    monkeypatch.setattr(CheckMemory, "shortfall", shortfall)
    with (
        legacy_preparation_wait(
            "0.15.89",
            str(check.directory),
            3 * GIB,
            loop.coordinator.drain,
            checks_only=True,
        ) as spawned,
        subprocess.Popen(["sleep", "120"], start_new_session=True) as driver,
    ):
        try:
            with check.reserve() as pending:
                assert pending.refusal is None
                pending.track(driver)
            spawned(driver)
            assert observed.wait(2) and samples[0] is None
            assert not h.lease_free()
        finally:
            driver.terminate()


def test_disk_recovery_stops_the_preparing_sibling_before_clearing_scratch(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    h = preparation_host
    monkeypatch.setenv("HOLBUILD_CACHE", str(h.cache))
    recovering_cache = h.root / "recovering-cache"
    recovering_cache.mkdir()
    for shared in ("action-locks", "checkpoint-store"):
        target = h.cache / shared
        target.mkdir()
        (recovering_cache / shared).symlink_to(target, target_is_directory=True)
    current, sibling = h.queue("current", cache=recovering_cache), h.queue("sibling")
    old = h.cache / "checkpoint-store" / "holbuild-prepare-abandoned.lease"
    old.mkdir(parents=True)
    (old / "partial.save").write_text("abandoned")
    claim = h.edit(wall=3)
    h.enqueue(sibling, claim)
    sibling.start(h.releases)
    wait_for_file(h.started)
    assert not old.exists()
    input_file = recovering_cache / "action" / "source"
    input_file.parent.mkdir()
    input_file.write_text("input")
    full = True
    monkeypatch.setattr(runner, "disk_shortfall", lambda: "disk full" if full else None)

    def sweep() -> None:
        assert h.lease_free() and not input_file.exists()

    def recover_sibling() -> None:
        nonlocal full
        with sibling.quiesce_for_disk():
            full = False

    with ThreadPoolExecutor(max_workers=1) as pool:

        def report(_tiers: list[str], _worker: str) -> None:
            recovered = pool.submit(recover_sibling)
            try:
                recovered.result(timeout=2)
            except TimeoutError:
                pytest.fail("a sibling could not clean up while this worker was waiting")

        monkeypatch.setattr(current.coordinator, "report", report)
        monkeypatch.setenv("HOLBUILD_CACHE", str(recovering_cache))
        runner.wait_for_disk(
            current.coordinator.drain,
            current.coordinator,
            [],
            "current",
            sweep,
            quiesce=current.quiesce_for_disk,
        )
    assert h.terminal(claim)["reason"] == "disk"


def test_disk_recovery_is_not_a_running_preparation(
    preparation_host: PreparationHost, monkeypatch: pytest.MonkeyPatch
) -> None:
    h = preparation_host
    monkeypatch.setenv("HOLBUILD_CACHE", str(h.cache))
    loop = h.queue("recovering")
    with loop.quiesce_for_disk(), SharedPreparationWait() as waiting:
        assert not waiting.running()


def test_disk_recovery_needs_no_new_files_on_a_fresh_worker(preparation_host: PreparationHost) -> None:
    h = preparation_host
    loop = h.queue("fresh")
    real_open = Path.open

    def open_file(path: Path, mode: str) -> IO[str] | IO[bytes]:
        if mode == "a" and not path.exists():
            raise OSError(errno.ENOSPC, "disk full")
        return real_open(path, mode)

    with patch.object(Path, "open", open_file):
        with loop.quiesce_for_disk():
            assert not preparation_running_lock(preparation_directory(h.cache)).exists()


def test_drain_revokes_queued_wishes_when_disk_is_full(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    h = preparation_host
    loop = h.queue("draining")
    first, second = h.edit(wall=30), h.edit()
    assert second.trace is not None
    second = replace(second, trace=replace(second.trace, file="checkout:other-theory"))
    for claim in (first, second):
        h.enqueue(loop, claim)
    report = loop.coordinator.report_preparation
    report_time = 0.0
    limits: list[float] = []
    monkeypatch.setattr(
        "remote_exec.worker.preparation.time",
        Mock(wraps=time, monotonic=lambda: time.monotonic() + report_time),
    )

    def report_during_drain(call: str, token: str, body: str, *, remaining: float | None = None) -> None:
        nonlocal report_time
        if json.loads(body)["preparation"]["state"] == "stopped":
            if remaining is None:
                raise TimeoutError("terminal send before the shutdown flush")
            limits.append(remaining)
            if len(limits) == 1:
                report_time += 4.0
                raise TimeoutError("first terminal send timed out")
        report(call, token, body, remaining=remaining)

    monkeypatch.setattr(loop.coordinator, "report_preparation", report_during_drain)
    loop.coordinator.drain.stop.set()
    with patch("tempfile.NamedTemporaryFile", side_effect=OSError(errno.ENOSPC, "disk full")):
        now = time.time_ns() // 1000 + 31_000_000
        monkeypatch.setattr("remote_exec.worker.preparation.now_us", lambda: now)
        loop.close()
    assert not list(loop.pending.iterdir())
    first_limit, *retries = limits
    assert 4 < first_limit <= 5
    assert len(retries) == 2 and all(0 < remaining <= 1 for remaining in retries)
    for claim, reason in ((first, "deadline"), (second, "drain")):
        terminal = h.terminal(claim)
        assert terminal["reason"] == reason
        assert terminal["worker_seconds"] == 0


@pytest.mark.parametrize("closing", [False, True])
def test_a_failed_terminal_write_releases_the_slot_and_reports_the_retained_state(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
    closing: bool,
) -> None:
    h = preparation_host
    monkeypatch.setenv("HOLBUILD_CACHE", str(h.cache))
    loop = h.queue("preparing")
    claim = h.edit()
    h.enqueue(loop, claim)
    loop.start(h.releases)
    wait_for_file(h.started)
    report = loop.coordinator.report_preparation
    failed = False
    report_time = 0.0
    monkeypatch.setattr(
        "remote_exec.worker.preparation.time",
        Mock(wraps=time, monotonic=lambda: time.monotonic() + report_time),
    )

    def report_after_release(call: str, token: str, body: str, *, remaining: float | None = None) -> None:
        nonlocal failed, report_time
        if json.loads(body)["preparation"]["state"] == "stopped":
            with SharedPreparationWait() as waiting:
                assert not waiting.running()
            if not failed:
                failed = True
                report_time += 2
                raise TimeoutError("preparation report timed out")
        report(call, token, body, remaining=remaining)

    monkeypatch.setattr(loop.coordinator, "report_preparation", report_after_release)
    with (
        (loop.directory.parent / "edit-preparation-report.lock").open("a") as sibling,
        patch("tempfile.NamedTemporaryFile", side_effect=OSError(errno.ENOSPC, "disk full")) as write,
    ):
        fcntl.flock(sibling, fcntl.LOCK_EX)
        if closing:
            loop.close()
        else:
            loop.stop_for_claim(None)
        receipt = h.terminal(claim)
    assert write.called and failed
    with SharedPreparationWait() as waiting:
        assert not waiting.running()
    assert receipt["reason"] == ("idle_exit" if closing else "foreground")
    assert receipt["worker_seconds"] > 0
    assert receipt["retained"] == [{"file": SOURCE, "state": SAVED, "host": "home", "bytes": 4096}]


def test_close_sends_all_disk_receipts_after_a_slow_success(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    h = preparation_host
    loop = h.queue("draining")
    first = h.edit()
    second = h.edit()
    assert second.trace is not None
    second = replace(second, trace=replace(second.trace, file="checkout:second-theory"))
    for claim in (first, second):
        h.enqueue(loop, claim)

    report = loop.coordinator.report_preparation
    reports: set[str] = set()
    report_time = 0.0
    monkeypatch.setattr(
        "remote_exec.worker.preparation.time",
        Mock(wraps=time, monotonic=lambda: time.monotonic() + report_time),
    )

    def slow_report(call: str, token: str, body: str, *, remaining: float | None = None) -> None:
        nonlocal report_time
        report(call, token, body, remaining=remaining)
        if json.loads(body)["preparation"]["state"] == "stopped":
            if not reports:
                report_time += 1.5
            reports.add(call)

    monkeypatch.setattr(loop.coordinator, "report_preparation", slow_report)
    loop.coordinator.drain.stop.set()
    loop.close()
    assert reports == {str(first.call_id), str(second.call_id)}
    assert all(h.terminal(claim)["reason"] == "drain" for claim in (first, second))


def test_lock_close_error_allows_the_next_preparation(preparation_host: PreparationHost) -> None:
    h = preparation_host
    loop = h.queue("preparing")
    original = h.edit()
    h.enqueue(loop, original)
    lock_path = preparation_running_lock(preparation_directory(h.cache))
    real_open = Path.open
    disk_full = OSError(errno.ENOSPC, "disk full")
    with lock_path.open("a") as lock:
        failing_lock = Mock(wraps=lock)

        def close() -> None:
            lock.close()
            raise disk_full

        failing_lock.close.side_effect = close

        def open_file(
            path: Path,
            mode: str = "r",
            buffering: int = -1,
            encoding: str | None = None,
            errors: str | None = None,
            newline: str | None = None,
        ) -> IO[str] | IO[bytes]:
            if path == lock_path and mode == "a":
                return failing_lock
            return real_open(path, mode, buffering, encoding, errors, newline)

        with patch.object(Path, "open", open_file):
            loop.start(h.releases)
            wait_for_file(h.started)
            loop.stop_for_claim(None)
            assert h.terminal(original)["reason"] == "foreground"
        assert failing_lock.close.called

    h.started.unlink()
    following = h.edit()
    h.enqueue(loop, following)
    loop.start(h.releases)
    wait_for_file(h.started)
    loop.stop_for_claim(None)
    assert h.terminal(following)["reason"] == "foreground"


@pytest.mark.parametrize("path", ["check_wait", "check_admit", "legacy", "legacy_spawn"])
def test_other_foreground_admissions_reclaim_preparation_memory(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
    path: str,
) -> None:
    h = preparation_host
    monkeypatch.setenv("HOLBUILD_CACHE", str(h.cache))
    loop = h.queue("preparing")
    claim = h.edit()
    h.enqueue(loop, claim)
    loop.start(h.releases)
    wait_for_file(h.started)
    check = CheckMemory(str(h.root / "cooperate-check"))
    if path in ("legacy", "legacy_spawn"):
        (h.memory.dir / "budget").write_text(f"{6 * GIB}\n")
        if path == "legacy_spawn":
            with legacy_preparation_wait("0.15.89", str(h.memory.dir), 3 * GIB, loop.coordinator.drain) as spawned:
                assert not h.lease_free()
                with subprocess.Popen(["sleep", "120"], start_new_session=True) as older:
                    try:
                        spawned(older)
                        h.memory.lease(3 * GIB)
                        started = time.monotonic()
                        assert h.terminal(claim)["reason"] == "memory"
                        assert h.lease_free()
                    finally:
                        older.terminate()
        else:
            with legacy_preparation_wait("0.15.89", str(h.memory.dir), 3 * GIB, loop.coordinator.drain):
                assert not h.lease_free()
            h.memory.lease(3 * GIB)
            started = time.monotonic()
            with legacy_preparation_wait("0.15.89", str(h.memory.dir), 3 * GIB, loop.coordinator.drain):
                assert h.lease_free()
    else:
        h.memory.available(5 * GIB)
        started = time.monotonic()
        sampled_after_release = threading.Event()

        def released_room() -> None:
            while not h.lease_free():
                time.sleep(0.001)
            sampled = path != "check_wait" or sampled_after_release.wait(0.3)
            h.memory.available(8 * GIB)
            assert sampled, "the waiter missed the preparation release"

        if path == "check_wait":
            read_shortfall = check.shortfall
            preparation = SharedPreparationWait()
            samples = 0

            def shortfall() -> str | None:
                nonlocal samples
                why = read_shortfall()
                if why is not None and not preparation.running():
                    samples += 1
                    if samples == 2:
                        sampled_after_release.set()
                return why

            monkeypatch.setattr(check, "shortfall", shortfall)
            concurrently(released_room, lambda: wait_for_memory(str(check.directory), 3 * GIB, check_memory=check))
        else:

            def reserve() -> None:
                with check.reserve() as pending:
                    assert pending.refusal is None
                    pending.close()

            concurrently(released_room, reserve)
    assert time.monotonic() - started < 0.1
    assert h.terminal(claim)["reason"] == "memory"


def test_never_started_wish_stops_without_a_deadline(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    from remote_exec.worker import preparation

    monkeypatch.setattr(preparation, "_REPORT_TTL_US", 25_000)
    h = preparation_host
    loop = h.queue("only-check-worker", checks_only=True)
    claim = h.edit()
    loop.begin(claim)
    before = time.time_ns() // 1000
    queued = loop.enqueue(claim, PreparationSource(SOURCE, "accepted", h.spec), 3072)
    assert queued is not None and queued.expires_us is not None
    assert queued.expires_us >= before + 50_000
    assert h.terminal(claim)["reason"] == "unavailable"
    assert not h.started.exists()
