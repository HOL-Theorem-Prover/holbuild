import asyncio
from collections import deque
from dataclasses import replace
from datetime import UTC, datetime, timedelta
from unittest.mock import Mock
from uuid import UUID

import pytest

from remote_exec.coordinator import ClaimWaiter, Coordinator, holds
from remote_exec.coordinator.check_wait import CheckWaitLog, WaitTrace
from remote_exec.coordinator.hosts import HostTracker
from remote_exec.coordinator.models import Hold, HostReport, Publication, ReadyCheck
from remote_exec.formats import WorkerKind

START = datetime(2026, 1, 1, tzinfo=UTC)


def test_evicting_the_oldest_hold_clears_its_extension(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(holds, "MAX_LEASE_HOSTS", 2)
    state = holds.Holds()
    first, second, third = [(UUID(int=i), "standard") for i in range(3)]
    upload = state.register("pkg:a", UUID(int=3), "host", START, 0.0, kind="ordinary")
    state.update(first, "pkg:a", 0.0, upload)
    assert first in state.extended
    state.update(second, "pkg:b", 1.0, None)
    state.update(third, "pkg:c", 2.0, None)
    assert list(state.builds) == [second, third]
    assert not state.extended


@pytest.mark.parametrize(("registered", "extends"), [(0.499, True), (0.5, False)])
def test_extending_an_ordinary_hold_depends_on_when_the_upload_started(registered: float, extends: bool) -> None:
    state = holds.Holds()
    head = (UUID(int=0), "standard")
    upload = state.register("pkg:a", UUID(int=1), "host", START, registered, kind="ordinary")
    ordinary, _ = state.update(head, "pkg:a", 0.0, None)
    expected = Hold(0.0, 11.0, "pkg:a", upload) if extends else ordinary
    assert state.update(head, "pkg:a", 1.0, upload) == (expected, extends)
    assert state.update(head, "pkg:a", 2.0, None) == (ordinary, extends)


def test_turnaround_release_survives_when_the_same_saver_returns() -> None:
    state = holds.Holds()
    tracker = HostTracker()
    check = ReadyCheck(UUID(int=1), "standard", "input", "pkg:a", START)
    for host in ("a", "b"):
        tracker.seen(host, "check", ["standard"], lambda: START, kind="check", host_workers=16)
    tracker.report(HostReport(id="b", memory_short=False, mem_available=18 << 30), lambda: START)

    def no_hosts(_refusing_host: str | None) -> frozenset[str]:
        return frozenset()

    released = state.route_check(check, tracker, "a", no_hosts, START, 0)
    assert released.released == "target_short"
    assert state.track_check(check, released)
    halfway = START + timedelta(milliseconds=250)
    moved = state.route_check(check, tracker, "b", no_hosts, halfway, 0.25)
    assert moved.hosts == {"b"}
    assert state.track_check(check, moved)

    tracker.report(HostReport(id="a", memory_short=False, mem_available=18 << 30), lambda: halfway)
    returned = state.route_check(check, tracker, "a", no_hosts, halfway, 0.25)
    assert returned.offers("away", "ordinary")
    assert returned.dispatch("away") == "target_short"


def test_first_check_placement_runs_only_while_the_hold_is_live() -> None:
    state = holds.Holds()
    tracker = HostTracker()
    check = ReadyCheck(UUID(int=1), "standard", "input", "pkg:a", START)
    first_hosts = Mock(return_value=frozenset({"host"}))
    expiry = START + timedelta(seconds=holds.LOCALITY_HOLD_SECONDS)

    route = state.route_check(check, tracker, None, first_hosts, START, 0)
    assert route.hosts == {"host"}
    assert route.until == expiry
    first_hosts.assert_called_once_with(None)
    first_hosts.reset_mock()

    route = state.route_check(check, tracker, None, first_hosts, expiry, holds.LOCALITY_HOLD_SECONDS)
    assert route.offers("away", "ordinary")
    assert route.until is None
    first_hosts.assert_not_called()


@pytest.mark.parametrize(
    ("ordinary", "check", "healthy"),
    [
        ((0, 18), None, True),
        (None, (0, 18), True),
        ((4, 18), (0, 2), False),
        ((4, 2), (0, 18), True),
        ((0, 18), (4, 2), True),
        ((0, 2), (4, 18), False),
        ((120, 18), (121, 18), False),
        (None, None, False),
    ],
)
def test_repeat_uses_the_freshest_saver_memory_report(
    ordinary: tuple[int, int] | None,
    check: tuple[int, int] | None,
    healthy: bool,
) -> None:
    tracker = HostTracker()
    readings: tuple[tuple[WorkerKind, tuple[int, int] | None], ...] = (("ordinary", ordinary), ("check", check))
    for kind, reading in readings:
        if reading is not None:
            age, available = reading
            at = START - timedelta(seconds=age)
            tracker.report(
                HostReport(id="saver", memory_short=False, mem_available=available << 30), lambda: at, kind=kind
            )
    tracker.seen("saver", "worker", ["standard"], lambda: START, kind="check", host_workers=16)
    ready = ReadyCheck(UUID(int=1), "standard", "input", "pkg:a", START)
    route = holds.Holds().route_check(ready, tracker, "saver", lambda _: frozenset(), START, 0)
    if healthy:
        assert route.hosts == {"saver"}
        assert route.offers("saver", "check")
    else:
        assert route.released == "target_short"
        assert route.offers("away", "ordinary")


def test_lease_capture_skips_the_wait_before_a_peer_lease_expired() -> None:
    waits = CheckWaitLog()
    first = ReadyCheck(UUID(int=1), "standard", "input", "pkg:a", START)
    expiry = START + timedelta(seconds=2)
    ready = ReadyCheck(first.batch_id, first.tier, first.input_key, first.theory, expiry)
    route = holds.CheckRouting("a", None)
    hosts = HostTracker()
    hosts.host_bases["a"] = 1
    upload = holds.CheckRouting("a", None, until=expiry + timedelta(seconds=2), publication=True)
    prior = waits.observe(first, upload, START, hosts)
    assert prior is not None
    released = expiry + timedelta(milliseconds=597)
    prior.offer(START, empty=True)
    prior.route(released, route, "finished")
    for _ in range(48):
        prior.offer(released, empty=False)
    prior.offer(released, empty=True)
    hosts.seen("a", "w", ["standard"], lambda: released, kind="check")
    hosts.claim_started("a", "w", 0, ["standard"], released, kind="check")
    prior.wake(released, "a", "w", "ordinary")
    refreshed = waits.capture(ready, route, expiry, hosts)
    assert refreshed is not None and refreshed.start == expiry
    assert refreshed.hold_end(expiry + timedelta(milliseconds=601)) == "597:publication_released:finished"
    assert refreshed.events[-1].render(expiry).startswith("597:wake:")
    assert waits.observe(first, route, released, hosts) is refreshed
    assert refreshed.matches(ready)
    assert refreshed.capacity.claiming == 1 and prior.capacity.idle == 0
    assert refreshed.tail == 48 and refreshed.empty == 1


def test_check_hold_end_uses_the_deadline_even_before_the_timer_runs() -> None:
    waits = CheckWaitLog()
    hosts = HostTracker()
    hosts.host_bases["a"] = 1
    check = ReadyCheck(UUID(int=1), "standard", "input", "pkg:a", START)
    deadline = START + timedelta(milliseconds=500)
    trace = waits.observe(check, holds.CheckRouting("a", None, until=deadline), START, hosts)
    assert trace is not None
    leased = deadline + timedelta(milliseconds=3)
    assert trace.hold_end(leased) == "500:saver_expired"
    upload = holds.CheckRouting("a", None, until=START + timedelta(seconds=3), publication=True)
    trace.route(START + timedelta(milliseconds=200), upload)
    assert trace.hold_end(leased) == "503:publication_taken"
    trace.versions = deque(maxlen=32)
    trace.route(START + timedelta(milliseconds=700), holds.CheckRouting("a", None), "finished")
    for _ in range(48):
        trace.offer(START + timedelta(milliseconds=700), empty=False)
    trace.wake(START + timedelta(milliseconds=701), "a", "w", "ordinary")
    frozen = trace.at_lease(leased)
    assert frozen.hold_end(leased) == "503:publication_taken"
    assert frozen.events == trace.events[:-2] and frozen.tail == 0
    assert trace.hold_end(START + timedelta(seconds=4)) == "700:publication_released:finished"
    hosts.host_bases.clear()
    assert waits.observe(check, upload, leased, hosts) is None
    assert waits.capture(check, upload, leased, hosts) is None


def capture_upload(
    coordinator: Coordinator, expiry_ms: int, now: datetime
) -> tuple[ReadyCheck, Publication, WaitTrace]:
    first = ReadyCheck(UUID(int=1), "standard", "input", "pkg:a", START)
    expiry = START + timedelta(milliseconds=expiry_ms)
    ready = replace(first, at=expiry)
    coordinator.hosts.host_bases["a"] = 1
    coordinator.locality_index.last_host[first.theory] = "a"
    coordinator.holds.checks[first.key] = first
    upload = coordinator.holds.register(
        first.theory,
        UUID(int=2),
        "a",
        expiry - timedelta(milliseconds=100),
        asyncio.get_running_loop().time(),
        kind="ordinary",
    )
    coordinator.clock = lambda: now
    coordinator._wake_check(first)
    route = coordinator._route_check(ready, now)
    assert route.publication
    trace = coordinator.check_waits.capture(ready, route, now, coordinator.hosts)
    assert trace is not None
    return first, upload, trace


async def test_diagnostic_refresh_does_not_park_an_ordinary_waiter(coordinator: Coordinator) -> None:
    now = START + timedelta(milliseconds=12200)
    _, upload, trace = capture_upload(coordinator, 12000, now)
    coordinator.hosts.host_bases["full"] = 0
    rank = coordinator._waiter_rank(["standard"], "full", 0)
    waiter = ClaimWaiter(["standard"], rank, asyncio.get_running_loop().create_future(), False)
    coordinator.claim_waiters.append(waiter)
    coordinator._end_publication(upload, "finished")
    assert "full" not in coordinator.waiting_for_room
    assert not waiter.wake.done()
    assert trace.release is not None
    coordinator._kept_hosts(1, "standard")
    assert "full" in coordinator.waiting_for_room


@pytest.mark.parametrize("expiry_ms", [10395, 12000])
async def test_old_ready_refresh_records_publication_during_lease_write(
    coordinator: Coordinator, expiry_ms: int
) -> None:
    expiry = START + timedelta(milliseconds=expiry_ms)
    now = expiry + timedelta(milliseconds=600)
    first, upload, trace = capture_upload(coordinator, expiry_ms, now)
    coordinator.clock = lambda: now
    trace.versions = deque(maxlen=32)
    now = expiry + timedelta(milliseconds=605)
    before = expiry + timedelta(milliseconds=603)
    after = expiry + timedelta(milliseconds=610)
    coordinator._wake_check_at_deadline(first.key)
    assert trace.hold_end(after) == "610:publication_taken"
    coordinator._end_publication(upload, "finished")
    for _ in range(32):
        now += timedelta(milliseconds=1)
        coordinator._refresh_check_wakes()
    assert trace.matches(replace(first, at=expiry))
    assert all(event.at <= before for event in trace.at_lease(before).events)
    assert trace.at_lease(before).hold_end(before) == "603:publication_taken"
    assert trace.at_lease(after).hold_end(after) == "605:publication_released:finished"


def test_new_readiness_without_a_saver_samples_no_old_workers() -> None:
    hosts = HostTracker()
    hosts.host_bases["a"] = 1
    waits = CheckWaitLog()
    first = ReadyCheck(UUID(int=1), "standard", "input", "pkg:a", START)
    assert waits.observe(first, holds.CheckRouting("a", None), START, hosts) is not None
    expiry = START + timedelta(seconds=2)
    ready = replace(first, at=expiry)
    trace = waits.capture(ready, holds.CheckRouting(None, None), expiry, hosts)
    assert trace is not None
    waits.observe(ready, holds.CheckRouting("b", None), expiry + timedelta(milliseconds=100), hosts)
    assert trace.saver is None and trace.capacity.room is None
    assert trace.events[0].detail.startswith("None:lost_saver")
