from datetime import UTC, datetime, timedelta
from pathlib import Path
import sys
from uuid import UUID

import pytest

from recompute_room import main, recompute_room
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
    assert room.concurrent_rechecks_by_workers[0] == {1: 1, 2: 1, 3: 1}


def test_room_reconstruction_requires_an_observed_ordinary_grant(attempts: list[AttemptRow]) -> None:
    check, _, _, ordinary = attempts
    room = recompute_room([check], check.leased_at, ordinary.leased_at)
    assert not room.matches_recording
    assert any("no ordinary grants" in error for error in room.comparison_errors())


def test_room_reconstruction_excludes_hostless_grants_from_the_shadow(attempts: list[AttemptRow]) -> None:
    check, _, _, ordinary = attempts
    ordinary = ordinary.model_copy(update={"host_children": 31})
    room = recompute_room(
        [check.model_copy(update={"host": None}), ordinary],
        check.leased_at,
        ordinary.leased_at + timedelta(seconds=1),
    )
    assert room.matches_recording
    assert room.room_by_workers[32].old_refused == 0
    assert room.room_by_workers[32].refused_by_n[3] == 1


@pytest.mark.parametrize("target_matches", [False, True])
def test_room_reconstruction_flags_a_tie_that_could_change_either_decision(
    attempts: list[AttemptRow],
    target_matches: bool,
) -> None:
    check, _, _, ordinary = attempts
    ordinary = ordinary.model_copy(update={"host_children": 31, "leased_at": check.leased_at})
    if not target_matches:
        check = check.model_copy(update={"target": "other"})
    room = recompute_room([ordinary, check], check.leased_at, check.leased_at + timedelta(seconds=1))
    assert not room.matches_recording
    counts = room.room_by_workers[32]
    assert counts.ambiguous_old_grants == int(target_matches)
    assert counts.ambiguous_new_grants[3] == 1
    errors = room.comparison_errors()
    assert any("tied grants can change a clamped" in error for error in errors) == target_matches
    assert any("tied grants can change a new" in error for error in errors)


def test_room_reconstruction_includes_rechecks_already_running_at_window_start(attempts: list[AttemptRow]) -> None:
    _, inside, _, ordinary = attempts
    room = recompute_room(attempts, inside.leased_at, ordinary.leased_at + timedelta(seconds=1))
    assert room.concurrent_rechecks_by_workers[0] == {2: 1, 3: 1}


def test_room_reconstruction_rejects_offsetting_per_grant_mismatches(attempts: list[AttemptRow]) -> None:
    _, _, _, ordinary = attempts
    later = ordinary.leased_at + timedelta(seconds=1)
    room = recompute_room(
        [
            ordinary.model_copy(update={"host_children": 32, "room_refused": False}),
            ordinary.model_copy(update={"leased_at": later, "host_children": 31, "room_refused": True}),
        ],
        ordinary.leased_at,
        later + timedelta(seconds=1),
    )
    counts = room.room_by_workers[32]
    assert counts.old_refused == counts.recorded_refused == 1
    assert not room.matches_recording
    assert any("differ from their stored observations" in error for error in room.comparison_errors())


def test_new_room_reconstruction_uses_recorded_ends_and_prior_saver(attempts: list[AttemptRow]) -> None:
    _, _, _, ordinary = attempts
    checks = [
        row.model_copy(update={"target": "other", "expired_at": ordinary.leased_at - timedelta(seconds=1)})
        for row in attempts[:3]
    ]
    room = recompute_room([*checks, ordinary], checks[0].leased_at, ordinary.leased_at + timedelta(seconds=1))
    assert room.matches_recording
    assert room.room_by_workers[32].refused_by_n[3] == 1


def test_concurrency_counts_all_rechecks_starting_together(attempts: list[AttemptRow]) -> None:
    first, second, _, ordinary = attempts
    second = second.model_copy(update={"leased_at": first.leased_at})

    room = recompute_room([first, second, ordinary], first.leased_at, ordinary.leased_at + timedelta(seconds=1))

    assert room.concurrent_rechecks_by_workers[0] == {2: 2}


@pytest.mark.parametrize("reverse_conflict", [False, True])
def test_concurrency_uses_only_sizes_observed_by_the_grant_time(
    attempts: list[AttemptRow],
    reverse_conflict: bool,
) -> None:
    first, second, third, ordinary = attempts
    seed = first.model_copy(
        update={
            "type": "saving_seed",
            "attempt_token": UUID(int=1),
            "host": first.prior_saver,
            "leased_at": first.leased_at - timedelta(seconds=1),
            "host_workers": 7,
        }
    )
    resize = ordinary.model_copy(update={"leased_at": second.leased_at, "host_workers": 16})
    conflict = ordinary.model_copy(
        update={
            "attempt_token": UUID(int=3 if reverse_conflict else 2),
            "leased_at": third.leased_at,
            "host_workers": 16,
        }
    )
    other_size = ordinary.model_copy(
        update={
            "attempt_token": UUID(int=2 if reverse_conflict else 3),
            "leased_at": third.leased_at,
            "host_workers": 32,
        }
    )
    room = recompute_room(
        [seed, first, second, resize, third, conflict, other_size],
        first.leased_at,
        ordinary.leased_at + timedelta(seconds=1),
    )
    assert room.concurrent_rechecks_by_workers == {7: {1: 1}, 16: {2: 1}, 0: {3: 1}}


@pytest.mark.parametrize(
    ("since", "until"),
    [
        ("2026-01-01T16:00", "2026-01-01T17:00Z"),
        ("2026-01-01T17:00Z", "2026-01-01T16:00Z"),
    ],
)
def test_room_recompute_rejects_an_invalid_interval_before_reading_input(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
    since: str,
    until: str,
) -> None:
    monkeypatch.setattr(
        sys, "argv", ["recompute_room.py", str(tmp_path / "missing.jsonl"), "--since", since, "--until", until]
    )
    with pytest.raises(SystemExit) as stopped:
        main()
    assert stopped.value.code == 2
    assert "increasing ISO 8601 instants with time zones" in capsys.readouterr().err
