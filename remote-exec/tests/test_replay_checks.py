from datetime import UTC, datetime, timedelta
from pathlib import Path

from replay_checks import Arm, Replay, replay_database
from replay_day import Day
from replay_report import report

FIXTURE = Path(__file__).parent / "fixtures" / "check-replay-day.jsonl"
START = datetime(2026, 1, 1, 16, tzinfo=UTC)


async def test_replay_the_savers_free_check_worker_takes_the_repeat(remote_exec_engine) -> None:
    day = Day.load(FIXTURE, START, START + timedelta(seconds=30))
    recorded = report(day, day.attempts)["whole_day"]
    assert recorded["rechecks"] == 1
    assert recorded["miss_rate"] == 1
    async with replay_database(remote_exec_engine.url.render_as_string(hide_password=False)) as engine:
        result = await Replay(engine, day, Arm(divisor=4, restart=False)).run()
    (repeat,) = (row for row in result.rows if row.batch_id == day.attempts[2].batch_id)
    assert repeat.host == "home"
    assert repeat.kind == "check"
    assert repeat.leased_at - repeat.ready_at == timedelta(0)
    assert repeat.ended_at - repeat.leased_at == timedelta(seconds=1)
    assert report(day, result.rows)["whole_day"]["miss_rate"] == 0


async def test_replay_starts_with_an_ordinary_child_already_running(remote_exec_engine) -> None:
    day = Day.load(FIXTURE, START + timedelta(seconds=4, milliseconds=500), START + timedelta(seconds=30))
    original = day.attempts[1]
    async with replay_database(remote_exec_engine.url.render_as_string(hide_password=False)) as engine:
        result = await Replay(engine, day, Arm(divisor=4, restart=False)).run()
    (ongoing,) = (row for row in result.rows if row.attempt_token == original.attempt_token)
    assert ongoing.leased_at == original.leased_at
    assert ongoing.ended_at == original.ended_at
    (repeat,) = (row for row in result.rows if row.batch_id == day.attempts[2].batch_id)
    assert repeat.host == "home"
    assert repeat.kind == "check"
    assert repeat.leased_at == START + timedelta(seconds=5)


def test_room_reconstruction_uses_the_unclamped_lease_count() -> None:
    from recompute_room import recompute_room
    from uuid import UUID

    day = Day.load(FIXTURE, START, START + timedelta(seconds=30))
    source = day.attempts[2]
    attempts = [source.model_copy(update={"attempt_token": UUID(int=i), "target": "home"}) for i in range(1, 4)]
    grant = day.attempts[1].model_copy(
        update={
            "leased_at": START + timedelta(seconds=6),
            "host_workers": 32,
            "host_children": 29,
            "host_checks": 2,
            "room_refused": False,
        }
    )
    attempts = [
        a.model_copy(update={"host_workers": None, "host_children": None, "room_refused": None}) for a in attempts
    ]
    room = recompute_room([*attempts, grant], START, START + timedelta(seconds=30))
    assert room.matches_recording
    assert room.room_by_workers[32].grants == 1
    assert room.room_by_workers[32].old_refused == 0
    assert room.room_by_workers[32].refused_by_n[2] == 1
    assert room.concurrent_rechecks_by_workers[32] == {1: 1, 2: 1, 3: 1}
