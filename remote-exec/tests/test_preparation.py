import time
from dataclasses import replace

import pytest

from remote_exec.worker.runner import wait_for_memory
from worker_host import GIB, wait_for_file
from worker_preparation import SAVED, SOURCE, PreparationHost, concurrently


def test_only_one_idle_ordinary_loop_prepares_and_a_new_edit_can_stop_it(preparation_host: PreparationHost) -> None:
    h = preparation_host
    first, second, reserved = (h.queue("first"), h.queue("second"), h.queue("reserved", checks_only=True))
    claim = h.edit()
    h.enqueue(reserved, claim)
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


def test_preclaim_wait_takes_back_a_preparations_lease_during_a_save(preparation_host: PreparationHost) -> None:
    h = preparation_host
    loop = h.queue("preparing")
    h.memory.lease(3 * GIB)
    (h.memory.dir / "budget").write_text(f"{6 * GIB}\n")
    claim = h.edit()
    h.enqueue(loop, claim)
    loop.start(h.releases)
    wait_for_file(h.started)
    began = time.monotonic()
    wait_for_memory(str(h.memory.dir), 3 * GIB)
    elapsed = time.monotonic() - began
    print(f"preclaim memory handoff took {elapsed * 1000:.1f} ms")
    assert elapsed < 0.1
    assert h.lease_free()
    assert h.terminal(claim)["reason"] == "memory"
