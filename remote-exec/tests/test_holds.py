from datetime import UTC, datetime
from uuid import UUID

import pytest

from remote_exec.coordinator import holds
from remote_exec.coordinator.models import Hold

START = datetime(2026, 1, 1, tzinfo=UTC)


def test_evicting_the_oldest_hold_clears_its_extension(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(holds, "MAX_LEASE_HOSTS", 2)
    state = holds.Holds()
    first, second, third = [(UUID(int=i), "standard") for i in range(3)]
    upload = state.register("pkg:a", UUID(int=3), "host", START, 0.0)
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
    upload = state.register("pkg:a", UUID(int=1), "host", START, registered)
    ordinary, _ = state.update(head, "pkg:a", 0.0, None)
    expected = Hold(0.0, 11.0, "pkg:a", upload) if extends else ordinary
    assert state.update(head, "pkg:a", 1.0, upload) == (expected, extends)
    assert state.update(head, "pkg:a", 2.0, None) == (ordinary, extends)
