import errno
import fcntl
import json
import os
import signal
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from pathlib import Path
from typing import IO
from unittest.mock import Mock, patch
from uuid import uuid4

import pytest

from remote_exec.worker import preparation, runner, telemetry
from remote_exec.worker.client import Claim
from remote_exec.worker.preparation import PreparationSource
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


@pytest.mark.parametrize("running", [False, True])
def test_failed_edit_marker_invalidates_a_build_offer(
    preparation_host: PreparationHost,
    capsys: pytest.CaptureFixture[str],
    running: bool,
) -> None:
    h = preparation_host
    producer, consumer = h.queue("check", checks_only=True), h.queue("ordinary")
    edit = h.edit()
    trace = edit.trace
    assert trace is not None and trace.file is not None and trace.created_us is not None
    build = Claim(attempt_token=str(uuid4()), spec_sha256=h.spec, input_key="6" * 64, theory=trace.file, lease_s=60)
    source = PreparationSource(SOURCE, "accepted", h.spec, f"{trace.created_us * 1000 - 1:024d}")
    producer.offer_build(build, source, 3072)
    if running:
        consumer.start(h.releases)
        wait_for_file(h.started)

    with (
        patch("tempfile.NamedTemporaryFile", side_effect=OSError(errno.ENOSPC, "disk full")),
        pytest.raises(OSError, match="disk full"),
    ):
        producer.begin(edit)

    if running:
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if '"reason": "newer_request"' in capsys.readouterr().err:
                break
            time.sleep(0.005)
        else:
            pytest.fail("the superseded build preparation kept running")
        assert h.lease_free()
    else:
        consumer.start(h.releases)
        with preparation_running_lock(consumer.directory).open("r") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        assert not h.started.exists()


def test_failed_build_marker_stops_a_running_edit(preparation_host: PreparationHost) -> None:
    h = preparation_host
    producer, consumer = h.queue("check", checks_only=True), h.queue("ordinary")
    edit = h.edit()
    trace = edit.trace
    assert trace is not None and trace.file is not None and trace.created_us is not None
    h.enqueue(producer, edit)
    consumer.start(h.releases)
    wait_for_file(h.started)
    build = Claim(attempt_token=str(uuid4()), spec_sha256=h.spec, input_key="6" * 64, theory=trace.file, lease_s=60)
    source = PreparationSource(SOURCE, "accepted", h.spec, f"{trace.created_us * 1000 + 1:024d}")

    with patch("tempfile.NamedTemporaryFile", side_effect=OSError(errno.ENOSPC, "disk full")):
        producer.offer_build(build, source, 3072)

    assert h.terminal(edit)["reason"] == "newer_request"
    assert h.lease_free()


@pytest.mark.parametrize("build_is_newer", [False, True])
def test_build_offer_from_a_check_worker_matches_the_checked_index_order(
    preparation_host: PreparationHost,
    build_is_newer: bool,
) -> None:
    h = preparation_host
    producer = h.queue("check", checks_only=True)
    consumer = h.queue("ordinary")
    edit = h.edit()
    h.enqueue(producer, edit)
    trace = edit.trace
    assert trace is not None and trace.file is not None and trace.created_us is not None
    # The build was ready first. Its checked-index stamp can still be newer than the edit's.
    driver_started = trace.created_us * 1000 + (1 if build_is_newer else -1)
    build = Claim(
        attempt_token=str(uuid4()),
        spec_sha256=h.spec,
        input_key="6" * 64,
        theory=trace.file,
        lease_s=60,
        trace=replace(trace, file=None, created_us=None, ready_us=trace.created_us - 1),
    )
    producer.offer_build(build, PreparationSource(SOURCE, "accepted", h.spec, f"{driver_started:024d}"), 3072)
    assert (not list(consumer.pending.iterdir())) == build_is_newer
    producer.start(h.releases)
    assert not h.started.exists()
    consumer.start(h.releases)
    wait_for_file(h.started)
    consumer.stop_for_claim(None)
    consumer.close()
    assert h.lease_free()
    assert h.terminal(edit)["reason"] == ("newer_request" if build_is_newer else "foreground")
    assert {invocation for invocation, _ in h.sink.preparations} == {str(edit.call_id)}


def test_edit_preparation_spool_remains_usable_by_the_previous_release(preparation_host: PreparationHost) -> None:
    h = preparation_host
    producer = h.queue("check", checks_only=True)
    consumer = h.queue("ordinary")
    edit = h.edit()
    h.enqueue(producer, edit)
    (job,) = producer.pending.iterdir()
    marker = producer.latest / job.name
    trace = edit.trace
    assert trace is not None and trace.file is not None and trace.created_us is not None

    # The previous release parses these marker columns as integers and requires both JSON fields.
    columns = marker.read_text().split()
    assert tuple(map(int, columns[:-1])) == (trace.created_us, trace.leased_us)
    assert columns[-1] == str(edit.attempt_token)
    saved = json.loads(job.read_text())
    assert (saved["created_us"], saved["leased_us"]) == (trace.created_us, trace.leased_us)

    build = Claim(attempt_token=str(uuid4()), spec_sha256=h.spec, input_key="6" * 64, theory=trace.file, lease_s=60)
    generation = f"{trace.created_us * 1000 + 1:024d}"
    producer.offer_build(build, PreparationSource(SOURCE, "accepted", h.spec, generation), 3072)
    assert marker.read_text().split() == columns
    assert not job.exists()

    # Simulate the previous worker accepting an edit and leaving its original disk format behind.
    replacement = h.edit()
    later = replacement.trace
    assert later is not None and later.created_us is not None and later.created_us > trace.created_us
    saved.pop("build_generation", None)
    saved.update(
        call=str(replacement.call_id),
        token=str(replacement.attempt_token),
        created_us=later.created_us,
        leased_us=later.leased_us,
    )
    staged = marker.with_name(".old-worker")
    staged.write_text(f"{later.created_us} {later.leased_us} {replacement.attempt_token}\n")
    staged.replace(marker)
    staged = job.with_name(".old-worker")
    staged.write_text(json.dumps(saved))
    staged.replace(job)

    consumer.start(h.releases)
    wait_for_file(h.started)
    consumer.stop_for_claim(None)
    assert h.terminal(replacement)["reason"] == "foreground"
    assert h.lease_free()


@pytest.mark.parametrize("build_started", [False, True])
def test_edit_preparation_goes_before_build_preparation(
    preparation_host: PreparationHost,
    build_started: bool,
) -> None:
    h = preparation_host
    first, second = h.queue("first"), h.queue("second")
    edit = h.edit()
    assert edit.trace is not None
    build = Claim(
        attempt_token=str(uuid4()),
        spec_sha256=h.spec,
        input_key="6" * 64,
        theory="pkg:build",
        lease_s=60,
        trace=replace(edit.trace, file=None, created_us=None),
    )
    first.offer_build(build, PreparationSource(SOURCE, "accepted", h.spec, "1" * 24), 3072)
    if build_started:
        first.start(h.releases)
        wait_for_file(h.started)
        h.started.unlink()
    h.enqueue(second, edit)
    if not build_started:
        second.start(h.releases)
    wait_for_file(h.started)
    (first if build_started else second).stop_for_claim(None)
    assert h.terminal(edit)["reason"] == "foreground"


def test_unclaimed_build_offer_expires_on_its_own(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    h = preparation_host
    loop = h.queue("idle")
    trace = h.edit().trace
    assert trace is not None
    scanned, advance, removed = threading.Event(), threading.Event(), threading.Event()
    owner = threading.get_ident()

    def now_us() -> int:
        if advance.is_set():
            return trace.leased_us + 5_000
        if threading.get_ident() != owner:
            scanned.set()
        return trace.leased_us

    unlink = Path.unlink

    def observe_unlink(path: Path, missing_ok: bool = False) -> None:
        unlink(path, missing_ok=missing_ok)
        if path.parent == loop.directory / "build-pending" and not path.name.startswith("."):
            removed.set()

    monkeypatch.setattr(preparation, "now_us", now_us)
    monkeypatch.setattr(preparation, "_BUILD_PREPARATION_TTL_US", 1_000)
    monkeypatch.setattr(Path, "unlink", observe_unlink)
    build = Claim(
        attempt_token=str(uuid4()),
        spec_sha256=h.spec,
        input_key="6" * 64,
        theory="pkg:build",
        lease_s=60,
        trace=replace(trace, file=None, created_us=None),
    )
    loop.offer_build(build, PreparationSource(SOURCE, "accepted", h.spec, "1" * 24), 3072)
    assert scanned.wait(5)
    advance.set()
    assert removed.wait(5)
    assert not h.started.exists()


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


def test_process_tree_memory_cap_stops_preparation(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    h = preparation_host
    samples: list[int] = []

    def over_cap(pids: set[int], cap_kib: int) -> tuple[int, tuple[str, int, int] | None]:
        if not h.started.exists():
            return 0, None
        driver = int(h.driver_pid.read_text())
        if driver not in pids:
            return 0, None
        samples.append(cap_kib)
        return cap_kib + 1, ("hol", driver, cap_kib + 1)

    monkeypatch.setattr(telemetry, "process_tree_anon_kib", over_cap)
    claim = h.edit()
    loop = h.queue("capped")
    h.enqueue(loop, claim)
    loop.start(h.releases)
    receipt = h.terminal(claim)
    assert samples == [(3072 + 12288) * 1024]
    assert receipt["reason"] == "memory_cap"
    assert receipt["retained"] == [{"file": SOURCE, "state": SAVED, "host": "home", "bytes": 4096}]
    assert h.lease_free()


def test_close_returns_when_a_receipt_send_outlasts_the_budget(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    h = preparation_host
    loop = h.queue("draining")
    h.enqueue(loop, h.edit())
    monkeypatch.setattr("remote_exec.worker.preparation_reports._CLOSE_REPORT_RETRY_S", 0.075)
    report = loop.coordinator.report_preparation
    blocked, release = threading.Event(), threading.Event()

    def slow_report(call: str, token: str, body: str, *, remaining: float | None = None) -> bool:
        if json.loads(body)["preparation"]["state"] == "stopped":
            blocked.set()
            assert release.wait(2)
        return report(call, token, body, remaining=remaining)

    monkeypatch.setattr(loop.coordinator, "report_preparation", slow_report)
    loop.coordinator.drain.stop.set()
    with ThreadPoolExecutor(max_workers=1) as executor:
        closing = executor.submit(loop.close)
        try:
            assert blocked.wait(2)
            closing.result(timeout=0.3)
        finally:
            release.set()
        closing.result(timeout=2)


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

    def report_on_drain(call: str, token: str, body: str, *, remaining: float | None = None) -> bool:
        nonlocal timed_out, retry_time
        if json.loads(body)["preparation"]["state"] == "stopped":
            if not timed_out:
                assert retry_time is not None
                timed_out = True
                retry_time += 4.7
                raise TimeoutError("preparation report timed out")
            assert remaining is not None and 0 < remaining < 0.5
        return report(call, token, body, remaining=remaining)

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

        monkeypatch.setattr("remote_exec.worker.preparation_reports.time", Mock(wraps=time, monotonic=now, sleep=sleep))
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


@pytest.mark.parametrize("directory", ["updates", "pending"])
def test_failed_preparation_enqueue_leaves_no_runnable_wish(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
    directory: str,
) -> None:
    h = preparation_host
    loop = h.queue("answering")
    claim = h.edit()
    loop.begin(claim)
    replace_file = Path.replace
    recorded = False

    def fail_publish(path: Path, target: Path) -> Path:
        nonlocal recorded
        if target.parent == loop.pending:
            assert recorded
        if target.parent == loop.directory / directory:
            raise OSError(errno.ENOSPC, "disk full")
        result = replace_file(path, target)
        recorded |= target.parent == loop.updates
        return result

    monkeypatch.setattr(Path, "replace", fail_publish)
    source = PreparationSource(SOURCE, "accepted", h.spec)
    if directory == "updates":
        with pytest.raises(OSError, match="disk full"):
            loop.enqueue(claim, source, 3072)
    else:
        update = loop.enqueue(claim, source, 3072)
        assert update is not None and update.preparation.state == "stopped"
        assert h.terminal(claim)["reason"] == "unavailable"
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
    report = wait_for_host_report(loop.coordinator.host, for_call=True)
    assert report.mem_available == 5 * GIB and report.preparation_charge == 3 * GIB
    check = HostTelemetry(str(h.root / "cooperate-check"), 3 * GIB, checks_only=True)
    check_report = wait_for_host_report(check, for_call=True)
    assert check_report.mem_available == 5 * GIB and check_report.reserved == 0
    assert check_report.preparation_charge == 0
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


@pytest.mark.parametrize("version", ["0.15.90", "0.15.91"])
def test_legacy_driver_has_no_preparation_to_wait_for(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
    version: str,
) -> None:
    h = preparation_host
    monkeypatch.setenv("HOLBUILD_CACHE", str(h.cache))
    loop = h.queue("preparing")
    claim = h.edit()
    h.enqueue(loop, claim)
    loop.start(h.releases)
    wait_for_file(h.started)
    began = time.monotonic()
    with legacy_preparation_wait(version, str(h.memory.dir), loop.coordinator.drain):
        assert time.monotonic() - began < 0.1
        assert h.lease_free()
        assert h.terminal(claim)["reason"] == "memory"
        h.started.unlink()
        later = h.edit()
        h.enqueue(loop, later)
        loop.start(h.releases)
        with SharedPreparationWait() as preparation:
            assert not preparation.running()
    loop.start(h.releases)
    wait_for_file(h.started)
    loop.stop_for_claim(None)
    assert h.terminal(later)["reason"] == "foreground"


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
        "remote_exec.worker.preparation_reports.time",
        Mock(wraps=time, monotonic=lambda: time.monotonic() + report_time),
    )

    def report_during_drain(call: str, token: str, body: str, *, remaining: float | None = None) -> bool:
        nonlocal report_time
        if json.loads(body)["preparation"]["state"] == "stopped":
            if remaining is None:
                raise TimeoutError("terminal send before the shutdown flush")
            limits.append(remaining)
            if len(limits) == 1:
                report_time += 4.0
                raise TimeoutError("first terminal send timed out")
        return report(call, token, body, remaining=remaining)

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
        "remote_exec.worker.preparation_reports.time",
        Mock(wraps=time, monotonic=lambda: time.monotonic() + report_time),
    )

    def report_after_release(call: str, token: str, body: str, *, remaining: float | None = None) -> bool:
        nonlocal failed, report_time
        if json.loads(body)["preparation"]["state"] == "stopped":
            with SharedPreparationWait() as waiting:
                assert not waiting.running()
            if not failed:
                failed = True
                report_time += 2
                raise TimeoutError("preparation report timed out")
        return report(call, token, body, remaining=remaining)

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
    limits: list[float] = []
    report_time = 0.0
    monkeypatch.setattr(
        "remote_exec.worker.preparation_reports.time",
        Mock(wraps=time, monotonic=lambda: time.monotonic() + report_time),
    )

    def slow_report(call: str, token: str, body: str, *, remaining: float | None = None) -> bool:
        nonlocal report_time
        stored = report(call, token, body, remaining=remaining)
        if json.loads(body)["preparation"]["state"] == "stopped":
            assert remaining is not None
            limits.append(remaining)
            if not reports:
                report_time += 1.5
            reports.add(call)
        return stored

    monkeypatch.setattr(loop.coordinator, "report_preparation", slow_report)
    loop.coordinator.drain.stop.set()
    loop.close()
    assert reports == {str(first.call_id), str(second.call_id)}
    assert len(limits) == 2 and 0 < limits[1] <= limits[0] - 1.5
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


@pytest.mark.parametrize("path", ["check_wait", "check_admit"])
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


@pytest.mark.parametrize("refusal", [None, 404, 409, 410])
def test_preparation_stops_without_acknowledged_running_reports(
    preparation_host: PreparationHost,
    monkeypatch: pytest.MonkeyPatch,
    refusal: int | None,
) -> None:
    h = preparation_host
    loop = h.queue("preparing")
    monkeypatch.setattr("remote_exec.worker.preparation._REPORT_TTL_US", 750_000)
    monkeypatch.setattr("remote_exec.worker.preparation._REPORT_INTERVAL_S", 0.05)
    report = loop.coordinator.report_preparation
    initial_report = threading.Event()
    missed_report = threading.Event()

    def answer_preparation(body: str) -> int:
        if refusal is not None and initial_report.is_set() and json.loads(body)["preparation"]["state"] == "running":
            return refusal
        return 204

    def report_during_outage(call: str, token: str, body: str, *, remaining: float | None = None) -> bool:
        running = json.loads(body)["preparation"]["state"] == "running"
        if running and initial_report.is_set():
            missed_report.set()
            if refusal is None:
                raise TimeoutError("coordinator unavailable")
        stored = report(call, token, body, remaining=remaining)
        if running and stored:
            initial_report.set()
        return stored

    monkeypatch.setattr(h.sink, "preparation_response", answer_preparation)
    monkeypatch.setattr(loop.coordinator, "report_preparation", report_during_outage)
    claim = h.edit()
    h.enqueue(loop, claim)
    loop.start(h.releases)
    wait_for_file(h.started)
    assert initial_report.wait(2) and missed_report.wait(2)
    assert h.terminal(claim)["reason"] == "worker_lost"
    assert h.lease_free()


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
