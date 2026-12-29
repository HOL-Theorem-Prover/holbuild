from datetime import UTC, datetime, timedelta
from unittest.mock import Mock
from uuid import UUID

import pytest

from remote_exec.coordinator import holds
from remote_exec.coordinator.check_wait import CheckWaitLog
from remote_exec.coordinator.hosts import HostTracker
from remote_exec.coordinator.models import Hold, HostReport, ReadyCheck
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
    assert waits.observe(first, route, START, hosts) is not None
    assert waits.capture(ready) is None
    refreshed = waits.observe(ready, route, expiry, hosts)
    assert refreshed is not None and waits.capture(ready) is refreshed


def test_saver_refresh_does_not_end_an_ordinary_hold() -> None:
    waits = CheckWaitLog()
    check = ReadyCheck(UUID(int=1), "standard", "input", "pkg:a", START)
    route = holds.CheckRouting("a", None, until=START + timedelta(milliseconds=250))
    trace = waits.observe(check, route, START, HostTracker())
    assert trace is not None
    trace.ordinary_hold(START, Hold(0.0, 0.5, check.theory, None), 0.0)
    trace.route(START + timedelta(milliseconds=100), holds.CheckRouting("b", None))
    assert trace.hold_end == "none"
    trace.end_hold(START + timedelta(milliseconds=500), "expired")
    assert trace.hold_end == "500:locality_expired"
    upload = holds.CheckRouting("b", None, until=START + timedelta(seconds=4), publication=True)
    trace.route(START + timedelta(seconds=1), upload)
    trace.route(START + timedelta(seconds=3), holds.CheckRouting("b", None))
    assert trace.hold_end == "3000:publication_released:expired"


def test_taking_a_hold_before_the_lease_write_preserves_the_take_time() -> None:
    waits = CheckWaitLog()
    check = ReadyCheck(UUID(int=1), "standard", "input", "pkg:a", START)
    trace = waits.observe(check, holds.CheckRouting("a", None), START, HostTracker())
    assert trace is not None
    hold = Hold(0.0, 0.5, check.theory, None)
    waits.record_hold(check.head, hold, START, 0.0)
    waits.record_take(check.head, hold, lambda: START + timedelta(milliseconds=490))
    trace.record_expiry(START + timedelta(milliseconds=520))
    assert trace.hold_end == "490:locality_taken"
    waits.record_hold(check.head, hold, START + timedelta(milliseconds=495), 0.495)
    trace.end_hold(START + timedelta(milliseconds=500), "expired")
    assert trace.hold_end == "500:locality_expired"
