from datetime import UTC, datetime, timedelta
from pathlib import Path
from uuid import UUID

import pytest
import sqlalchemy as sa
from replay_checks import Arm, Replay, replay_database
from replay_day import AttemptPlan, Day, RunningHosts
from replay_report import report

from remote_exec.coordinator import records
from remote_exec.coordinator.export import ActionEventRow, CoordinatorCoverage, FleetSpanRow, ProcessEpochRow
from remote_exec.formats import Result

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
    assert report(day, result.rows, result.events, batch_ends=result.batch_ends)["whole_day"]["miss_rate"] == 0


async def test_replay_records_an_unavailable_resume_sample_without_aborting(remote_exec_engine) -> None:
    day = Day.load(FIXTURE, START, START + timedelta(seconds=10))
    repeat = day.attempts[2]
    async with replay_database(remote_exec_engine.url.render_as_string(hide_password=False)) as engine:
        result = await Replay(engine, day, Arm(divisor=4, restart=False)).run()

    (edited,) = (row for row in result.rows if row.batch_id == repeat.batch_id)
    assert edited.host == "home"
    assert edited.ended_at - edited.leased_at == repeat.ended_at - repeat.leased_at
    assert result.unobserved == 1


async def test_replaying_a_censored_attempt_earlier_does_not_end_it(remote_exec_engine) -> None:
    initial = Day.load(FIXTURE, START, START + timedelta(seconds=30))
    first = initial.attempts[0]
    censored = first.model_copy(
        update={"leased_at": START + timedelta(seconds=24), "ended_at": None, "outcome": None, "saved": False}
    )
    day = Day([censored if row is first else row for row in initial.rows], initial.since, initial.until)
    async with replay_database(remote_exec_engine.url.render_as_string(hide_password=False)) as engine:
        result = await Replay(engine, day, Arm(restart=False)).run()

    (first_grant,) = (row for row in result.rows if row.batch_id == first.batch_id)
    assert first_grant.leased_at < censored.leased_at
    assert first_grant.ended_at is None
    assert first_grant.outcome is None


def test_replay_report_uses_completed_checks_of_pre_window_cohort_batches() -> None:
    initial = Day.load(FIXTURE, START, START + timedelta(seconds=30))
    seed, _, repeat, _ = initial.attempts
    since = seed.ended_at + timedelta(microseconds=1)
    day = Day(initial.rows, since, initial.until)
    simulated = repeat.model_copy(update={"kind": "check", "host": "home", "leased_at": repeat.ready_at})
    metrics = report(day, [simulated], [], batch_ends={repeat.batch_id: repeat.ended_at})["whole_day"]
    assert metrics["rechecks"] == 1
    assert metrics["miss_rate"] == 0


def test_replay_reports_the_last_memory_refusal_as_a_miss() -> None:
    day = Day.load(FIXTURE, START, START + timedelta(seconds=30))
    seed, _, repeat, _ = day.attempts
    refused = repeat.model_copy(
        update={
            "kind": "check",
            "host": "home",
            "leased_at": repeat.ready_at,
            "ended_at": repeat.ready_at,
            "outcome": "memory_refused",
        }
    )
    metrics = report(day, [seed, refused], [], batch_ends={})["whole_day"]
    assert metrics["rechecks"] == 1
    assert metrics["misses"] == {"memory_refused": 1}


@pytest.mark.parametrize(("published_second", "leased_second"), [(8, 8), (18, 14)])
async def test_replay_honors_a_saver_upload_in_flight_at_start(
    remote_exec_engine,
    published_second: int,
    leased_second: int,
) -> None:
    initial = Day.load(FIXTURE, START, START + timedelta(seconds=30))
    seed, ordinary, repeat, _ = initial.attempts
    published_at = START + timedelta(seconds=published_second)
    short = {"host_workers": 4, "claim_mem_available": 4 << 30, "start_mem_available": 4 << 30}
    upload = seed.model_copy(update={**short, "published_at": published_at, "published_ok": True})
    busy = ordinary.model_copy(update=short)
    rows = [
        row.model_copy(update={"tiers": ["standard"]}) if isinstance(row, FleetSpanRow) and row.host == "away" else row
        for row in initial.rows
        if row is not seed and row is not ordinary
    ]
    day = Day([*rows, upload, busy], START + timedelta(seconds=4, milliseconds=500), initial.until)
    async with replay_database(remote_exec_engine.url.render_as_string(hide_password=False)) as engine:
        result = await Replay(engine, day, Arm(divisor=4, restart=False)).run()

    (edited,) = (row for row in result.rows if row.batch_id == repeat.batch_id)
    assert edited.leased_at == START + timedelta(seconds=leased_second)
    assert edited.prior_saver == "home"


async def test_replay_reload_keeps_a_saver_whose_upload_has_not_finished(remote_exec_engine) -> None:
    restart = START.replace(hour=17, minute=30)
    since = restart - timedelta(seconds=1)
    until = restart + timedelta(seconds=9)
    initial = Day.load(FIXTURE, START, START + timedelta(seconds=30))
    seed, _, repeat, _ = initial.attempts
    seed_end = since - timedelta(seconds=1)
    submitted = restart + timedelta(seconds=1)
    report_at = since - timedelta(seconds=3)
    rows = [
        CoordinatorCoverage(incomplete=False),
        ProcessEpochRow(
            process_id=initial.spans[0].process_id, started_at=report_at, last_alive_at=until, stopped_cleanly=True
        ),
        initial.batches[seed.batch_id].row.model_copy(update={"created_at": report_at, "ended_at": seed_end}),
        initial.batches[seed.batch_id].actions[seed.action_key].model_copy(update={"ready_at": report_at}),
        seed.model_copy(
            update={
                "leased_at": report_at,
                "ready_at": report_at,
                "ended_at": seed_end,
                "published_at": restart + timedelta(seconds=6),
                "published_ok": True,
                "claim_read_at": report_at,
                "start_read_at": report_at,
            }
        ),
        initial.batches[repeat.batch_id].row.model_copy(
            update={"created_at": submitted, "ended_at": submitted + timedelta(seconds=3)}
        ),
        initial.batches[repeat.batch_id].actions[repeat.action_key].model_copy(update={"ready_at": submitted}),
        repeat.model_copy(
            update={
                "leased_at": submitted,
                "ready_at": submitted,
                "ended_at": submitted + timedelta(seconds=3),
                "claim_read_at": report_at,
                "start_read_at": report_at,
            }
        ),
        *(span.model_copy(update={"started_at": report_at, "ended_at": until}) for span in initial.spans),
    ]
    day = Day(rows, since, until)
    async with replay_database(remote_exec_engine.url.render_as_string(hide_password=False)) as engine:
        result = await Replay(engine, day, Arm(divisor=4, reload=True)).run()

    (edited,) = (row for row in result.rows if row.batch_id == repeat.batch_id)
    assert edited.host == "home"
    assert edited.kind == "check"
    assert edited.prior_saver == "home"


async def test_replay_advances_while_already_polling_workers_wait_in_quarantine(remote_exec_engine) -> None:
    day = Day.load(FIXTURE, START, START + timedelta(seconds=30))
    first = day.attempts[0]
    async with replay_database(remote_exec_engine.url.render_as_string(hide_password=False)) as engine:
        replay = Replay(engine, day, Arm(restart=False))

        async def quarantine() -> None:
            failed = Result(first.spec_sha256, first.action_key, "failed", "internal", None, None, None)
            for index in range(1, 6):
                replay.coordinator.hosts.record_result(
                    "home", UUID(int=index), failed, replay.coordinator.clock, kind="ordinary"
                )

        replay.at(START + timedelta(milliseconds=500), quarantine)
        result = await replay.run()

    (first_grant,) = (row for row in result.rows if row.batch_id == first.batch_id)
    assert first_grant.host == "away"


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
    occupied = RunningHosts(day.attempts, initial.until)
    assert occupied.contains("home", deadline - timedelta(microseconds=1))
    assert not occupied.contains("home", deadline)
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
            "outcome": "proof",
            "resume_kind": "deps",
        }
    )
    late = late.model_copy(update={"leased_at": early.ended_at})
    refused = early.model_copy(
        update={"attempt_token": UUID(int=802), "outcome": "memory_refused", "resume_kind": "none"}
    )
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
    metrics = report(
        initial,
        [*rows, refused, early, late],
        [peer_done],
        batch_ends={repeat.batch_id: late.ended_at, peer.batch_id: peer_done.at},
    )
    assert metrics["whole_day"]["satisfied_by_peer"] == 1
    assert metrics["15_to_19_utc"]["satisfied_by_peer"] == 0
    assert metrics["whole_day"]["check_worker_resumes"] == {"deps": 1, "none": 1}
    assert metrics["15_to_19_utc"]["check_worker_resumes"] == {"deps": 1}
    repeat_duration = (late.ended_at - initial.batches[repeat.batch_id].row.created_at).total_seconds()
    peer_duration = (peer_done.at - initial.batches[peer.batch_id].row.created_at).total_seconds()
    assert metrics["whole_day"]["end_to_end"]["median_seconds"] == (repeat_duration + peer_duration) / 2
    assert metrics["15_to_19_utc"]["end_to_end"]["median_seconds"] is None


def test_attempt_plan_exposes_fallback_separately_from_observed_attempts() -> None:
    day = Day.load(FIXTURE, START, START + timedelta(seconds=30))
    repeat = day.attempts[2]
    attempts = AttemptPlan(day)
    assert attempts.next(repeat.batch_id, repeat.action_key) == repeat
    assert attempts.next(repeat.batch_id, repeat.action_key) is None
    assert attempts.fallback(repeat.batch_id, repeat.action_key) == repeat


def test_attempt_plan_does_not_sample_attempts_beyond_the_replay() -> None:
    day = Day.load(FIXTURE, START, START + timedelta(seconds=10))
    late = day.attempts[-1]
    attempts = AttemptPlan(day)
    assert attempts.next(late.batch_id, late.action_key) is None
    assert attempts.fallback(late.batch_id, late.action_key) is None
    assert attempts.resume() is None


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
