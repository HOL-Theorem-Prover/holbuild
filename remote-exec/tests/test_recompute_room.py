from datetime import UTC, datetime, timedelta
from pathlib import Path

from recompute_room import recompute_room
from remote_exec.coordinator.export import AttemptRow


def test_room_reconstruction_uses_the_unclamped_lease_count() -> None:
    fixture = Path(__file__).parent / "fixtures" / "room-recompute.jsonl"
    attempts = [AttemptRow.model_validate_json(line) for line in fixture.read_text().splitlines()]
    start = datetime(2026, 1, 1, 16, tzinfo=UTC)
    room = recompute_room(attempts, start, start + timedelta(seconds=30))

    assert room.matches_recording
    counts = room.room_by_workers[32]
    assert counts.grants == 1
    assert counts.old_refused == 0
    assert counts.refused_by_n[2] == counts.refused_by_n[3] == 1
    assert room.concurrent_rechecks_by_workers[32] == {1: 1, 2: 1, 3: 1}
