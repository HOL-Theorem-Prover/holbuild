from datetime import UTC, datetime, timedelta
from pathlib import Path
from uuid import UUID

import pytest
import sqlalchemy as sa
from replay_checks import Arm, Replay, replay_database
from replay_day import AttemptPlan, Day
from replay_report import report

from remote_exec.coordinator import records
from remote_exec.coordinator.export import ActionEventRow, FleetSpanRow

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
    initial = Day.load(FIXTURE, START + timedelta(seconds=4, milliseconds=500), START + timedelta(seconds=30))
    original = initial.attempts[1]
    outlined_at = START + timedelta(seconds=6)
    outlined = original.model_copy(update={"outlined_at": outlined_at})
    day = Day([outlined if row is original else row for row in initial.rows], initial.since, initial.until)
    async with replay_database(remote_exec_engine.url.render_as_string(hide_password=False)) as engine:
        result = await Replay(engine, day, Arm(divisor=4, restart=False)).run()
    (ongoing,) = (row for row in result.rows if row.attempt_token == original.attempt_token)
    assert ongoing.leased_at == original.leased_at
    assert ongoing.ended_at == original.ended_at
    assert ongoing.outlined_at == outlined_at
    (repeat,) = (row for row in result.rows if row.batch_id == day.attempts[2].batch_id)
    assert repeat.host == "home"
    assert repeat.kind == "check"
    assert repeat.leased_at == START + timedelta(seconds=5)


@pytest.mark.parametrize("start_after_expiry", [False, True])
async def test_replay_releases_an_expired_lease_at_its_deadline(remote_exec_engine, start_after_expiry: bool) -> None:
    initial = Day.load(FIXTURE, START, START + timedelta(seconds=30))
    running = initial.attempts[1]
    deadline = START + timedelta(seconds=4, milliseconds=250)
    expired = running.model_copy(
        update={
            "expired_at": deadline,
            "ended_at": START + timedelta(seconds=5),
            "outcome": "expired",
            "left_state": "waiting",
        }
    )
    retried = running.model_copy(
        update={
            "attempt_token": UUID(int=801),
            "leased_at": START + timedelta(seconds=5),
        }
    )
    since = deadline + timedelta(milliseconds=100) if start_after_expiry else START
    day = Day([row for row in initial.rows if row is not running] + [expired, retried], since, initial.until)
    async with replay_database(remote_exec_engine.url.render_as_string(hide_password=False)) as engine:
        replay = Replay(engine, day, Arm(restart=False))
        await replay.run()
        async with engine.connect() as conn:
            released = await conn.scalar(sa.select(records.release_at).where(records.release_batch == running.batch_id))
        assert released == deadline


def test_replay_reports_the_day_and_the_busy_window_as_of_their_own_end() -> None:
    initial = Day.load(FIXTURE, START, START + timedelta(hours=4))
    repeat = initial.attempts[2]
    late = repeat.model_copy(update={"kind": "check", "ended_at": START + timedelta(hours=3, minutes=5)})
    early = late.model_copy(
        update={
            "attempt_token": UUID(int=801),
            "ended_at": repeat.leased_at + timedelta(seconds=1),
            "outcome": "memory_refused",
            "resume_kind": "deps",
        }
    )
    late = late.model_copy(update={"leased_at": early.ended_at})
    peer = initial.attempts[-1]
    peer_done = ActionEventRow(
        id=801,
        batch_id=peer.batch_id,
        action_key=peer.action_key,
        at=late.ended_at,
        kind="finished_by_peer",
        left_state="done",
        parent_key=None,
        attempt_token=None,
    )
    rows = [row for row in initial.attempts if row not in (repeat, peer)]
    before = report(initial, [*rows, late], [peer_done])
    assert before["whole_day"]["rechecks"] == 1
    assert before["15_to_19_utc"]["rechecks"] == 0
    metrics = report(initial, [*rows, early, late], [peer_done])
    assert metrics["whole_day"]["satisfied_by_peer"] == 1
    assert metrics["15_to_19_utc"]["satisfied_by_peer"] == 0
    assert metrics["whole_day"]["check_worker_resumes"] == {"deps": 1, "none": 1}
    assert metrics["15_to_19_utc"]["check_worker_resumes"] == {"deps": 1}


def test_attempt_plan_exposes_fallback_separately_from_observed_attempts() -> None:
    day = Day.load(FIXTURE, START, START + timedelta(seconds=30))
    repeat = day.attempts[2]
    attempts = AttemptPlan(day)
    assert attempts.next(repeat.batch_id, repeat.action_key) == repeat
    assert attempts.next(repeat.batch_id, repeat.action_key) is None
    assert attempts.fallback(repeat.batch_id, repeat.action_key) == repeat


async def test_replay_restarts_checks_when_ordinary_workers_return(remote_exec_engine) -> None:
    initial = Day.load(FIXTURE, START, START + timedelta(seconds=30))
    home = next(row for row in initial.rows if isinstance(row, FleetSpanRow) and row.host == "home")
    returned = home.model_copy(update={"started_at": START + timedelta(seconds=4)})
    before = home.model_copy(update={"ended_at": START + timedelta(seconds=3)})
    day = Day([row for row in initial.rows if row is not home] + [before, returned], initial.since, initial.until)
    async with replay_database(remote_exec_engine.url.render_as_string(hide_password=False)) as engine:
        result = await Replay(engine, day, Arm(divisor=4, restart=False)).run()
    (repeat,) = (row for row in result.rows if row.batch_id == day.attempts[2].batch_id)
    assert repeat.host == "home"
    assert repeat.kind == "check"


async def test_replay_remembers_a_released_child_and_a_later_cache_rebuild(remote_exec_engine) -> None:
    initial = Day.load(FIXTURE, START, START + timedelta(seconds=30))
    first = initial.attempts[0]
    evicted_at = START + timedelta(seconds=2)
    rebuilt_at = START + timedelta(seconds=3)
    failed = first.model_copy(
        update={
            "attempt_token": UUID(int=801),
            "outcome": "unavailable",
            "ended_at": evicted_at - timedelta(milliseconds=500),
            "left_state": "waiting",
            "counted": "interruption",
        }
    )
    rebuilt = first.model_copy(
        update={
            "leased_at": evicted_at + timedelta(milliseconds=500),
            "ended_at": rebuilt_at,
        }
    )
    evicted = ActionEventRow(
        id=801,
        batch_id=first.batch_id,
        action_key=first.action_key,
        at=evicted_at,
        kind="requeued",
        left_state="ready",
        parent_key=None,
        attempt_token=None,
    )
    day = Day(
        [row for row in initial.rows if row is not first] + [failed, evicted, rebuilt],
        START + timedelta(seconds=4, milliseconds=500),
        initial.until,
    )
    assert AttemptPlan(day).next(first.batch_id, first.action_key) is None
    async with replay_database(remote_exec_engine.url.render_as_string(hide_password=False)) as engine:
        replay = Replay(engine, day, Arm(divisor=4, restart=False))
        await replay.run()
        async with engine.connect() as conn:
            released = await conn.scalar(sa.select(records.release_at).where(records.release_batch == first.batch_id))
        assert released == failed.ended_at
    action = day.batches[first.batch_id].actions[first.action_key]
    assert action.ac_key in replay.fake_cache.keys


def test_replay_pairs_each_missing_input_retry_with_its_own_parent() -> None:
    initial = Day.load(FIXTURE, START, START + timedelta(seconds=30))
    first = initial.attempts[2]
    retries = []
    events = []
    for i, parent in enumerate(initial.attempts[:2], start=1):
        end = first.leased_at + timedelta(milliseconds=300 * i)
        retry = first.model_copy(
            update={
                "attempt_token": UUID(int=810 + i),
                "leased_at": end - timedelta(milliseconds=250),
                "ended_at": end,
                "outcome": "input-missing",
            }
        )
        retries.append(retry)
        events.append(
            ActionEventRow(
                id=810 + i,
                batch_id=first.batch_id,
                action_key=first.action_key,
                at=end - timedelta(milliseconds=10),
                kind="edge_added",
                left_state="running",
                parent_key=parent.action_key,
                attempt_token=None,
            )
        )
    last = first.model_copy(update={"leased_at": retries[-1].ended_at + timedelta(milliseconds=10)})
    day = Day(
        [row for row in initial.rows if row is not first] + retries + events + [last], initial.since, initial.until
    )
    assert day.added_parents == {
        row.attempt_token: event.parent_key for row, event in zip(retries, events, strict=True)
    }


def test_room_reconstruction_uses_the_unclamped_lease_count() -> None:
    from recompute_room import recompute_room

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
