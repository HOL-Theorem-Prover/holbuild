import subprocess
import time
from dataclasses import replace

import pytest
from remote_exec.worker.preparation import PreparationSource
from remote_exec.worker.runner import wait_for_memory
from remote_exec.worker.telemetry import CheckMemory, HostTelemetry, legacy_preparation_wait
from worker_host import GIB, wait_for_file
from worker_preparation import SAVED, SOURCE, PreparationHost, concurrently


def test_only_one_idle_ordinary_loop_prepares_and_a_new_edit_can_stop_it(preparation_host: PreparationHost) -> None:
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
    reserved.begin(replacement)
    preparation = h.terminal(claim)
    assert preparation["reason"] == "newer_request"
    assert preparation["worker_seconds"] > 0
    assert preparation["retained"] == [{"file": SOURCE, "state": SAVED, "host": "home", "bytes": 4096}]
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
    report = loop.coordinator.host.report(for_call=True)
    assert report is not None and not report.memory_short
    assert h.memory.memory().shortfall(3 * GIB) is not None
    h.memory.available(5 * GIB)
    report = loop.coordinator.host.report(for_call=True)
    assert report is not None and report.mem_available == 8 * GIB
    check = HostTelemetry(str(h.root / "cooperate-check"), 3 * GIB, checks_only=True)
    check_report = check.report(for_call=True)
    assert check_report is not None and check_report.mem_available == 8 * GIB and check_report.reserved == 0
    h.memory.available(40 * GIB)
    began = time.monotonic()
    wait_for_memory(str(h.memory.dir), 3 * GIB)
    elapsed = time.monotonic() - began
    print(f"preclaim memory handoff took {elapsed * 1000:.1f} ms")
    assert elapsed < 0.1
    assert h.lease_free()
    assert h.terminal(claim)["reason"] == "memory"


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

        def released_room() -> None:
            while not h.lease_free():
                time.sleep(0.001)
            h.memory.available(8 * GIB)

        if path == "check_wait":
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
