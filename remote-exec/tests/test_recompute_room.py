from datetime import UTC, datetime, timedelta
from pathlib import Path

import pytest

from recompute_room import recompute_room
from remote_exec.coordinator.export import AttemptRow


@pytest.fixture
def attempts() -> list[AttemptRow]:
    fixture = Path(__file__).parent / "fixtures" / "room-recompute.jsonl"
    return [AttemptRow.model_validate_json(line) for line in fixture.read_text().splitlines()]


def test_room_reconstruction_uses_the_unclamped_lease_count(attempts: list[AttemptRow]) -> None:
    start = datetime(2026, 1, 1, 16, tzinfo=UTC)
    room = recompute_room(attempts, start, start + timedelta(seconds=30))

    assert room.matches_recording
    counts = room.room_by_workers[32]
    assert counts.grants == 1
    assert counts.old_refused == 0
    assert counts.refused_by_n[2] == counts.refused_by_n[3] == 1
    assert room.concurrent_rechecks_by_workers[32] == {1: 1, 2: 1, 3: 1}


def test_room_reconstruction_excludes_hostless_grants_from_the_shadow(attempts: list[AttemptRow]) -> None:
    check, _, _, ordinary = attempts
    ordinary = ordinary.model_copy(update={"host_children": 31})
    room = recompute_room(
        [check.model_copy(update={"host": None}), ordinary],
        check.leased_at,
        ordinary.leased_at + timedelta(seconds=1),
    )
    assert room.matches_recording
    assert room.room_by_workers[32].refused_by_n[3] == 0


def test_room_reconstruction_flags_a_tie_that_could_change_the_old_decision(attempts: list[AttemptRow]) -> None:
    check, _, _, ordinary = attempts
    ordinary = ordinary.model_copy(update={"host_children": 31, "leased_at": check.leased_at})
    room = recompute_room([ordinary, check], check.leased_at, check.leased_at + timedelta(seconds=1))
    assert not room.matches_recording
    assert room.room_by_workers[32].ambiguous_old_grants == 1


def test_room_reconstruction_includes_rechecks_already_running_at_window_start(attempts: list[AttemptRow]) -> None:
    _, inside, _, ordinary = attempts
    room = recompute_room(attempts, inside.leased_at, ordinary.leased_at + timedelta(seconds=1))
    assert room.concurrent_rechecks_by_workers[32] == {2: 1, 3: 1}
