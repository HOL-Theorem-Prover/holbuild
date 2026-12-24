from datetime import UTC, datetime, timedelta
from unittest.mock import Mock
from uuid import UUID

import pytest

from remote_exec.coordinator import holds
from remote_exec.coordinator.hosts import HostTracker
from remote_exec.coordinator.models import Hold, HostReport, ReadyCheck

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


def test_released_repeat_does_not_rehold_for_an_ordinary_saver() -> None:
    state = holds.Holds()
    tracker = HostTracker()
    check = ReadyCheck(UUID(int=1), "standard", "input", "pkg:a", START)
    tracker.seen("saver", "ordinary", ["standard"], lambda: START, kind="ordinary")

    def no_hosts(_refusing_host: str | None) -> frozenset[str]:
        return frozenset()

    released = state.route_check(check, tracker, "saver", no_hosts, START, 0)
    assert released.released == "no_check_worker"
    assert state.track_check(check, released)
    available = Mock(return_value=True)

    route = state.route_check(check, tracker, "saver", no_hosts, START, 0, ordinary_saver=available)
    assert route.offers("away", "ordinary")
    assert route.dispatch("away") == "no_check_worker"
    available.assert_not_called()
