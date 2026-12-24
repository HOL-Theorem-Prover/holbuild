import asyncio
import logging
import time
from dataclasses import asdict, replace
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any
from unittest.mock import AsyncMock
from uuid import UUID, uuid4

import asyncpg
import httpx
import pytest
from pydantic import ValidationError
import sqlalchemy as sa
from sqlalchemy.ext.asyncio import AsyncEngine, create_async_engine

from remote_exec import app as app_module
from remote_exec import coordinator as coordinator_module
from remote_exec.coordinator import holds as holds_module
from remote_exec.coordinator import hosts as hosts_module
from remote_exec.coordinator import records
from remote_exec.coordinator import sql
from remote_exec.coordinator.locality import theory_key
from remote_exec.coordinator import (
    Coordinator,
    HostReport,
    PhaseReport,
    QueueCounts,
    ScaleRun,
    Settings,
    burst_demand,
    held_target,
    is_auth_failure,
)
from remote_exec.formats import DISK_FLOOR, PROCESS_STOP_GRACE_SECONDS, Result, WorkerKind
from remote_exec.worker.preparation import PreparationQueue
from remote_exec.worker.telemetry import HostReport as WorkerHostReport
from helpers import (
    CLIENT,
    WORKER,
    FakeCache,
    Settled,
    ac_key,
    backdate_leases,
    batch_text,
    claim,
    claim_named,
    complete,
    complete_built,
    configure_burst_scaling,
    database_now,
    input_key,
    make_host_report,
    post_claim,
    published,
    result,
    save_point,
    set_attempt_wait,
    spec,
    sql_listener,
    start_call,
    submit,
    submit_as,
    submit_text,
    wait_until,
    watch_batch_turn,
)


def counts(
    ready: int = 0,
    running: int = 0,
    ready_high: int = 0,
    running_high: int = 0,
    ready_run: int = 0,
    running_run: int = 0,
    high_run: int = 0,
    ready_high_run: int = 0,
    ahead: int = 0,
    ahead_high: int = 0,
) -> QueueCounts:
    return QueueCounts(
        waiting=0,
        ready_standard=ready,
        ready_high=ready_high,
        running_standard=running,
        running_high=running_high,
        ready_run=ready_run,
        running_run=running_run,
        high_run=high_run,
        ready_high_run=ready_high_run,
        waiting_ahead_standard=ahead,
        waiting_ahead_high=ahead_high,
    )


@pytest.mark.parametrize(
    ("queue", "expected"),
    [
        (counts(), 0),
        (counts(ready=1, running=1), 0),  # the two warm workers take them
        (counts(ready=3, running=2), 3),
        (counts(ready_high=1), 1),  # warm workers are standard-tier, so a high action needs a burst worker
        (counts(running=2, ready_high=1, running_high=1), 2),
        (counts(ready=30, running=10), 16),  # capped
        # Running actions waiting ahead hold one burst worker each, whatever their tier and whether or not ready
        # work needs a burst worker: warm workers don't take them, and theirs mustn't be scaled in.
        (counts(running=6, ahead=4), 0 + 4),
        (counts(running_high=3, ahead_high=3), 0 + 3),
        (counts(ready=1, running=4, ahead=3), 0 + 3),  # the warm workers take the rest
        (counts(ready_high=2, running_high=6, ahead_high=4), 4 + 4),
        (counts(ready_high=1, running=4, running_high=3, ahead=4), 4 + 4),
        (counts(ready=2, running=4, ahead=3), 1 + 3),
    ],
)
def test_burst_demand(queue: QueueCounts, expected: int) -> None:
    assert burst_demand(queue, warm_workers=2, max_burst_workers=16) == expected


from worker_host import wait_for_file
from worker_preparation import PreparationHost, wait_for_host_report

START = datetime(2026, 1, 1, tzinfo=UTC)


@pytest.mark.parametrize(
    ("demand", "seconds", "expected"),
    [
        ([(0, 48)], 0, 48),
        ([(0, 128)], 0, 96),
        ([(0, 128), (179, 128)], 179, 96),
        ([(0, 128), (180, 128)], 180, 128),
        ([(0, 128), (181, 160)], 181, 128),  # carry the sample immediately before the left edge
        ([(0, 128), (174, 128), (175, 48)], 180, 96),  # hold the free workers after a brief spike
        ([(0, 128), (180, 128), (195, 48)], 240, 128),
        ([(0, 128), (180, 128), (195, 48), (241, 48)], 241, 48),
        ([(0, 700), (180, 700)], 180, 576),
    ],
)
def test_held_target(demand: list[tuple[int, int]], seconds: int, expected: int) -> None:
    samples = [(START + timedelta(seconds=at), workers) for at, workers in demand]
    assert held_target(
        samples, START + timedelta(seconds=seconds), down_hold_s=60, up_hold_s=180, free_workers=96, cap=576
    ) == expected


@pytest.mark.parametrize(("wave_seconds", "expected_after_old_wave"), [(190, 128), (45, 96)])
def test_short_dips_keep_the_higher_target_while_sustained_waves_renew_it(
    wave_seconds: int, expected_after_old_wave: int
) -> None:
    samples: list[tuple[datetime, int]] = []
    for second in range(0, 1001, 5):
        now = START + timedelta(seconds=second)
        # First qualify at 180 s, then alternate waves with 5 s dips.
        low = second >= 195 and (second - 195) % (wave_seconds + 5) == 0
        samples.append((now, 96 if low else 128))
        target = held_target(samples, now, down_hold_s=60, up_hold_s=180, free_workers=96, cap=576)
        if expected_after_old_wave == 128 or second <= 480:
            assert target == (96 if second < 180 else 128)
        elif second >= 500:
            assert target == expected_after_old_wave


async def test_queue_reports_the_same_gated_target_as_the_scaler(
    coordinator: Coordinator, tmp_path: Path
) -> None:
    scaled, calls = scaled_coordinator(coordinator, tmp_path, "")
    settings = scaled.settings.model_copy(update={
        "max_burst_workers": 576,
        "scale_down_hold_s": 60.0,
        "scale_up_hold_s": 180.0,
        "scale_up_free_workers": 96,
    })
    scaled = Coordinator(coordinator.engine, coordinator.cache, settings)
    now = START
    scaled.clock = lambda: now
    transport = Settled(app_module.create_app(scaled, settings), scaled)
    async with httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as http:
        await submit(http, [f"a{i}" for i in range(129)])
        await scaled.scale()
        for second, expected in [(0, 96), (179, 96), (180, 128)]:
            now = START + timedelta(seconds=second)
            response = await http.get("/v1/queue", headers=CLIENT)
            assert response.status_code == 200
            assert response.json()["desired_burst_workers"] == expected
            await scaled.scale()
            assert calls.read_text().split()[-1] == str(expected)


def scaled_coordinator(coordinator: Coordinator, tmp_path: Path, script: str) -> tuple[Coordinator, Path]:
    """A coordinator with 1 warm worker, at most 4 burst ones, a 100 s hold, and a scale command running
    ``script`` with the count appended to ``tmp_path/scaled``."""
    calls = tmp_path / "scaled"
    command = tmp_path / "scale"
    command.write_text(f'#!/bin/sh\necho "$1" >> {calls}\n{script}\n')
    command.chmod(0o755)
    settings = coordinator.settings.model_copy(
        update={"warm_workers": 1, "max_burst_workers": 4, "scale_down_hold_s": 100.0, "scale_cmd": str(command)}
    )
    scaled = Coordinator(coordinator.engine, coordinator.cache, settings)
    return scaled, calls


async def test_scaling_excludes_warm_workers_blocked_by_sustained_memory_pressure(
    coordinator: Coordinator, cache: FakeCache, tmp_path: Path,
) -> None:
    scaled, calls = scaled_coordinator(coordinator, tmp_path, "")
    scaled.settings.warm_workers = 3
    scaled.settings.max_burst_workers = 60
    scaled.settings.lease_seconds = 120
    scaled.settings.scale_down_hold_s = 60
    scale_cmd = scaled.settings.scale_cmd
    scaled.settings.scale_cmd = None
    now = START
    scaled.clock = lambda: now
    warm = make_host_report("warm")
    short = replace(warm, mem_available=1_450_000_000, leases=1, memory_short=True)
    identity_only = HostReport(id=warm.id)
    sampled = False

    async def sample_before_disconnect() -> bool:
        nonlocal sampled
        if not sampled:
            sampled = True
            await scaled.scale()
        return True

    app = app_module.create_app(scaled, scaled.settings)
    async with httpx.AsyncClient(transport=Settled(app, scaled), base_url="http://coordinator.test") as http:
        await submit(http, ["parent", "child"], [("child", "parent")])
        leased = await claim(http, worker="warm-0", host=asdict(warm))
        assert leased is not None
        token = leased["attempt_token"]
        await submit(http, ["ready-0", "ready-1"])
        scaled.settings.scale_cmd = scale_cmd
        raw_demand: list[int] = []
        for second, host, target, blocked in (
            (0, short, 0, 0),
            (10, short, 0, 0),
            (20, short, 0, 0),
            (30, warm, 0, 0),
            (40, short, 0, 0),
            (70, short, 0, 0),
            (80, short, 0, 0),
            (90, short, 0, 0),
            (100, short, 2, 2),
            (101, short, 2, 2),
            (110, short, 2, 2),
            (120, short, 2, 2),
            (130, short, 2, 1),
            (131, short, 2, 1),
            (141, short, 3, 3),
            (171, identity_only, 3, 0),
            (202, warm, 0, 0),
        ):
            now = START + timedelta(seconds=second)
            if second in (40, 80, 120):
                assert (await http.post(f"/v1/work/{token}/heartbeat", headers=WORKER)).status_code == 200
            if second == 141:
                await complete_built(http, cache, token, "parent")
            workers = ["warm-1", "warm-2" if second <= 100 else "warm-3"]
            if second >= 141:
                workers.append("warm-0")
            for worker in workers:
                body = app_module.ReportRequest(worker=worker, tier="standard", host=host)
                response = await http.post("/v1/work/report", json=body.model_dump(), headers=WORKER)
                assert response.status_code == 204
            if second == 131:
                assert await scaled.claim(
                    ["standard"], "warm-1", host_id=warm.id, disconnected=sample_before_disconnect,
                ) is None
            else:
                await scaled.scale()
            ready = 2 if second < 141 else 3
            status = await scaled.queue()
            assert status.counts.ready_standard == ready
            assert status.counts.running_standard == int(second < 141)
            assert status.desired_burst_workers == target
            raw_demand.append(blocked)
    assert calls.read_text().split() == ["0", "2", "3", "0"]
    async with scaled.engine.connect() as conn:
        samples = await conn.execute(sql.BURST_DEMAND, {"now": now, "hold": 202})
        assert [sample.workers for sample in samples] == raw_demand


async def test_burst_worker_claims_one_ready_build_when_warm_workers_cannot_claim(
    http: httpx.AsyncClient, coordinator: Coordinator,
) -> None:
    coordinator.settings.warm_workers = 3
    coordinator.settings.max_burst_workers = 60
    coordinator.settings.scale_down_hold_s = 60
    now = START
    coordinator.clock = lambda: now
    warm = make_host_report("warm")
    short = replace(warm, mem_available=1_450_000_000, leases=1, memory_short=True)
    await submit(http, ["running"])
    assert await claim(http, worker="warm-0", host=asdict(warm)) is not None
    await submit(http, ["ready"])
    for second in range(0, 31, 10):
        now = START + timedelta(seconds=second)
        for worker in ("warm-1", "warm-2"):
            body = app_module.ReportRequest(worker=worker, tier="standard", host=short)
            assert (await http.post("/v1/work/report", json=body.model_dump(), headers=WORKER)).status_code == 204

    queue = (await http.get("/v1/queue", headers=CLIENT)).json()
    assert queue["ready_standard"] == 1
    assert queue["desired_burst_workers"] == 1
    burst = await claim(http, "high", also_claim=["standard"], host=asdict(make_host_report("burst", rank=1)))
    assert burst is not None and burst["theory"] == "pkg:ready"


async def test_scaling_replaces_blocked_burst_workers_until_ready_work_drains(
    coordinator: Coordinator, tmp_path: Path,
) -> None:
    scaled, calls = scaled_coordinator(coordinator, tmp_path, "")
    configure_burst_scaling(scaled.settings)
    scaled.settings.warm_workers = 2
    scaled.settings.lease_seconds = 600
    scale_cmd = scaled.settings.scale_cmd
    scaled.settings.scale_cmd = None
    now = START
    scaled.clock = lambda: now
    burst = make_host_report("burst")
    short_burst = replace(burst, memory_short=True)
    short_warm = make_host_report("warm", memory_short=True)
    app = app_module.create_app(scaled, scaled.settings)
    async with httpx.AsyncClient(transport=Settled(app, scaled), base_url="http://coordinator.test") as http:
        await submit(http, ["running"])
        async with scaled.engine.begin() as conn:
            await conn.execute(records.actions.update().where(records.action_key == input_key("running")).values(
                tier="high",
            ))
        assert await claim(http, "high", worker="busy", host=asdict(burst)) is not None
        wave = await submit(http, [f"ready-{i}" for i in range(97)])
        scaled.settings.scale_cmd = scale_cmd
        extra = ""
        targets = {20: 96, 200: 96, 210: 98, 220: 98, 400: 576, 410: 576, 460: 576, 470: 1}
        for second in range(0, 471, 10):
            now = START + timedelta(seconds=second)
            scaled.report_worker(burst.id, "busy", ["high"], host_report=short_burst)
            if second <= 30:
                scaled.report_worker(burst.id, "old", ["high"], host_report=short_burst)
            if second >= 30:
                scaled.report_worker(burst.id, "new", ["high"], host_report=short_burst)
            scaled.report_worker(short_warm.id, "warm", ["standard"], host_report=short_warm)
            if second == 220:
                scaled.settings.scale_cmd = None
                extra = await submit(http, [f"extra-{i}" for i in range(479)])
                scaled.settings.scale_cmd = scale_cmd
            if second == 410:
                for batch_id in (wave, extra):
                    assert (await http.post(f"/v1/batches/{batch_id}/cancel", headers=CLIENT)).is_success
            if second in targets:
                response = await http.get("/v1/queue", headers=CLIENT)
                assert response.status_code == 200
                assert response.json()["desired_burst_workers"] == targets[second]
            await scaled.scale()

        status = (await http.get("/v1/queue", headers=CLIENT)).json()
        assert status["running_high"] == 1 and status["ready_standard"] == 0

    assert calls.read_text().split() == ["96", "98", "576", "1"]
    async with scaled.engine.connect() as conn:
        samples = await conn.execute(sql.BURST_DEMAND, {"now": now, "hold": 480})
        assert [sample.workers for sample in samples] == [96] * 3 + [98] * 19 + [576] * 19 + [1] * 7


@pytest.mark.parametrize(("run_slots", "expected"), [(1, 1), (2, 3)])
async def test_scaling_counts_blocked_burst_workers_when_a_ready_run_has_a_free_slot(
    http: httpx.AsyncClient, coordinator: Coordinator, run_slots: int, expected: int,
) -> None:
    coordinator.settings.run_slots = run_slots
    configure_burst_scaling(coordinator.settings)
    now = START
    coordinator.clock = lambda: now
    await submit(http, ["running", "waiting"], **{"class": "run"})
    assert await claim(http) is not None
    short = make_host_report("burst", memory_short=True)
    for second in range(0, 31, 10):
        now = START + timedelta(seconds=second)
        coordinator.report_worker(short.id, "idle", ["high"], host_report=short)

    coordinator.settings.scale_cmd = "true"
    response = await http.get("/v1/queue", headers=CLIENT)
    assert response.status_code == 200
    assert response.json()["desired_burst_workers"] == expected
    await coordinator.scale()
    assert coordinator.scaler is not None and coordinator.scaler.workers == expected


async def test_scaling_counts_blocked_burst_workers_when_a_proof_call_is_ready(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    configure_burst_scaling(coordinator.settings)
    point = await save_point(http, cache, "point")
    await start_call(http, point.request("scale-for-ready-call"))
    now = START
    coordinator.clock = lambda: now
    short = make_host_report("burst", memory_short=True)
    for second in range(0, 31, 10):
        now = START + timedelta(seconds=second)
        coordinator.report_worker(short.id, "idle", ["high"], host_report=short)

    coordinator.settings.scale_cmd = "true"
    response = await http.get("/v1/queue", headers=CLIENT)
    assert response.status_code == 200
    assert response.json()["desired_burst_workers"] == 2
    await coordinator.scale()
    assert coordinator.scaler is not None and coordinator.scaler.workers == 2


async def test_sweep_runs_the_scale_command_when_the_held_target_changes_and_keeps_it_across_restarts(
    http: httpx.AsyncClient, coordinator: Coordinator, tmp_path: Path
) -> None:
    start = datetime(2026, 1, 1, tzinfo=UTC)
    now = start

    def at(seconds: float) -> None:
        nonlocal now
        now = start + timedelta(seconds=seconds)

    scaled, calls = scaled_coordinator(coordinator, tmp_path, "")
    scaled.clock = lambda: now

    await scaled.sweep()  # once at start, so a restarted coordinator corrects the fleet
    await submit(http, ["a", "b", "c"])
    await scaled.sweep()
    assert await claim(http) is not None
    at(50)
    await scaled.sweep()  # same demand: running counts as much as ready
    for _ in range(2):
        assert await claim(http) is not None
    async with scaled.engine.begin() as connection:
        await connection.execute(sa.text("UPDATE actions SET state = 'cancelled'"))
    at(60)
    await scaled.sweep()  # the queue is empty but the hold keeps the workers
    assert calls.read_text().split() == ["0", "2"]

    restarted, _ = scaled_coordinator(coordinator, tmp_path, "")
    restarted.clock = lambda: now
    at(70)
    await restarted.sweep()  # still inside the hold of the demand the first process recorded
    at(151)
    await restarted.sweep()

    assert calls.read_text().split() == ["0", "2", "2", "0"]


async def test_queue_reports_the_burst_worker_cap(http: httpx.AsyncClient, coordinator: Coordinator) -> None:
    coordinator.settings.max_burst_workers = 420
    response = await http.get("/v1/queue", headers=CLIENT)
    assert response.status_code == 200
    assert response.json()["max_burst_workers"] == 420


@pytest.mark.parametrize("tier", ["standard", "high"])
async def test_queue_excludes_leased_build_keys_from_claimable_counts(
    http: httpx.AsyncClient, cache: FakeCache, tier: str,
) -> None:
    if tier == "high":
        await submit(http, ["a"])
        token = await claim_named(http, "a")
        await complete_built(http, cache, token, "a", peak_rss_mb="5000")

    await submit(http, ["a"])
    await submit(http, ["a"])
    queue = (await http.get("/v1/queue", headers=CLIENT)).json()
    assert queue[f"ready_{tier}"] == 2
    assert queue[f"claimable_{tier}"] == 1

    await claim_named(http, "a", tier)
    queue = (await http.get("/v1/queue", headers=CLIENT)).json()
    assert queue[f"ready_{tier}"] == 1
    assert queue[f"claimable_{tier}"] == 0


async def test_queue_reports_counts_and_the_desired_burst_workers(
    http: httpx.AsyncClient, coordinator: Coordinator, tmp_path: Path
) -> None:
    scaled, _ = scaled_coordinator(coordinator, tmp_path, "")
    await submit(http, ["a", "b", "c"], [("c", "a")])
    assert await claim(http) is not None
    await submit(http, ["r1", "r2", "r3"], **{"class": "run"})
    async with coordinator.engine.begin() as connection:
        await connection.execute(sa.text("UPDATE actions SET tier = 'high' WHERE theory = 'pkg:r1'"))
    assert await claim(http, "high") is not None
    await scaled.sweep()

    response = await http.get("/v1/queue", headers=CLIENT)
    assert response.status_code == 200
    assert response.json() | {"phases": None} == {
        "waiting": 1,
        "ready_standard": 3,
        "ready_high": 0,
        "running_standard": 1,
        "running_high": 1,
        "ready_run": 2,
        "running_run": 1,
        "ready_priority": 0,
        "running_priority": 0,
        "waiting_ahead_standard": 0,
        "waiting_ahead_high": 0,
        "claimable_standard": 1,
        "claimable_high": 0,
        "run_slots": 30,
        "run_floor": 0,
        "priority_cap": 128,
        "desired_burst_workers": 0,  # the route's coordinator has no burst workers to ask for
        "max_burst_workers": 0,
        "hosts": [],
        "phases": None,  # see test_queue_sums_the_phases_workers_reported_in_the_last_ten_minutes
        "scaler": None,  # nor a scale command
        "locality": {  # no host claimed
            "claims": 0, "wakes": 0, "hosts_left": 0, "keys_left": 0, "keys_lost": 0, "hit_theory": 0, "hit_deps": 0,
            "missed_held": 0, "unheld": 0, "held_waits": 0, "held_ms_total": 0, "last_hit": 0, "last_unknown": 0,
            "last_above_line": 0, "last_hold_expired": 0, "last_unheld": 0, "last_not_waiting": 0, "last_reclaims": 0,
            "last_reclaim_ms_total": 0, "pending_registered": 0, "pending_finished": 0, "pending_failed": 0,
            "pending_replaced": 0, "pending_lost": 0, "pending_quarantined": 0, "pending_expired": 0, "pending_hit": 0,
            "pending_held": 0, "pending_held_ms_total": 0,
        },
    }
    assert (await scaled.queue()).desired_burst_workers == 4

    coordinator.scaler = ScaleRun(4, datetime(2026, 1, 1, 12, tzinfo=UTC), "scale 4 exited 1")
    response = await http.get("/v1/queue", headers=CLIENT)
    assert response.json()["scaler"] == {"workers": 4, "at": "2026-01-01T12:00:00+00:00", "error": "scale 4 exited 1"}
    assert (await http.get("/v1/queue", headers=WORKER)).status_code == 401


@pytest.mark.parametrize(("slots", "floor", "effective"), [(30, 4, 4), (2, 8, 2), (0, 4, 0)])
async def test_queue_reports_effective_run_capacity(
    http: httpx.AsyncClient, coordinator: Coordinator, slots: int, floor: int, effective: int
) -> None:
    coordinator.settings.run_slots = slots
    coordinator.settings.run_floor = floor

    response = await http.get("/v1/queue", headers=CLIENT)

    assert response.status_code == 200
    assert response.json()["run_slots"] == slots
    assert response.json()["run_floor"] == effective


async def test_failing_scale_command_neither_stops_the_sweep_nor_counts_as_applied(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: AsyncEngine, tmp_path: Path
) -> None:
    scaled, calls = scaled_coordinator(coordinator, tmp_path, "exit 1")
    now = datetime(2026, 1, 1, tzinfo=UTC)
    scaled.clock = lambda: now
    await submit(http, ["a"])
    assert await claim(http) is not None
    async with remote_exec_engine.begin() as connection:
        await connection.execute(sa.text("UPDATE leases SET expires_at = now() - interval '1 second'"))

    await scaled.sweep()
    await scaled.sweep()

    assert await claim(http) is not None  # the sweep expired the lease despite the failing command
    assert calls.read_text().split() == ["0", "0"]  # retried, since it never succeeded
    assert (await scaled.queue()).scaler == ScaleRun(0, now, f"{tmp_path / 'scale'} 0 exited 1")

    scaled_coordinator(coordinator, tmp_path, "")  # the command works again
    now += timedelta(seconds=10)
    await scaled.sweep()
    await scaled.sweep()

    assert calls.read_text().split() == ["0", "0", "0"]  # once it succeeded, not again for the same target
    assert (await scaled.queue()).scaler == ScaleRun(0, now, None)


async def test_also_claim_takes_the_other_tier_only_when_its_own_has_nothing(
    http: httpx.AsyncClient, remote_exec_engine: AsyncEngine
) -> None:
    await submit(http, ["a", "b"])
    async with remote_exec_engine.begin() as connection:
        await connection.execute(
            sa.text("UPDATE actions SET tier = 'high' WHERE input_key = :key"), {"key": input_key("b")}
        )

    def body(tier: str, also: list[str]) -> dict[str, Any]:
        return {"tier": tier, "also_claim": also, "worker": "w"}

    first = await post_claim(http, body("high", ["standard"]))
    second = await post_claim(http, body("high", ["standard"]))
    assert (first.json()["theory"], second.json()["theory"]) == ("pkg:b", "pkg:a")

    await submit(http, ["c"])
    async with remote_exec_engine.begin() as connection:
        await connection.execute(
            sa.text("UPDATE actions SET tier = 'high' WHERE input_key = :key"), {"key": input_key("c")}
        )
    assert (await post_claim(http, body("standard", []))).status_code == 204


async def test_database_refusing_the_credentials_is_recognized(remote_exec_engine: AsyncEngine) -> None:
    refused = create_async_engine(remote_exec_engine.url.set(username="no_such_role", password="x"))
    try:
        with pytest.raises(Exception) as error:
            async with refused.connect():
                pass
    finally:
        await refused.dispose()
    assert is_auth_failure(error.value)

    with pytest.raises(Exception) as other:
        async with remote_exec_engine.connect() as connection:
            await connection.execute(sa.text("SELECT * FROM no_such_table"))
    assert not is_auth_failure(other.value)


async def test_the_coordinators_connections_are_bounded(
    coordinator: Coordinator, remote_exec_engine: AsyncEngine
) -> None:
    url = remote_exec_engine.url.render_as_string(hide_password=False)
    settings = coordinator.settings.model_copy(update={"database_url": url, "database_pool_size": 3})
    bounded = Coordinator.from_settings(settings)
    try:
        async with bounded.engine.connect() as connection:
            timeouts = await connection.execute(
                sa.text(
                    "SELECT current_setting('statement_timeout'), current_setting('idle_in_transaction_session_timeout')"
                )
            )
            assert timeouts.one() == ("1min", "1min")
        assert bounded.engine.pool.size() == 3  # pyright: ignore[reportAttributeAccessIssue]
    finally:
        await bounded.aclose()


async def test_request_meeting_a_refused_login_exits_the_process(
    coordinator: Coordinator, remote_exec_engine: AsyncEngine, monkeypatch: pytest.MonkeyPatch
) -> None:
    exits: list[int] = []
    monkeypatch.setattr(app_module.os, "_exit", exits.append)
    refused = create_async_engine(remote_exec_engine.url.set(username="no_such_role", password="x"))
    app = app_module.create_app(Coordinator(refused, coordinator.cache, coordinator.settings), coordinator.settings)
    transport = httpx.ASGITransport(app=app, raise_app_exceptions=False)
    try:
        async with httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as client:
            response = await client.get("/v1/queue", headers=CLIENT)
    finally:
        await refused.dispose()

    assert (response.status_code, exits) == (500, [1])


@pytest.mark.parametrize(
    "tls_error", [None, TimeoutError, asyncpg.TargetServerAttributeNotMatched, asyncpg.InvalidPasswordError]
)
async def test_plaintext_database_refusal_requires_tls_confirmation(
    coordinator: Coordinator,
    remote_exec_engine: AsyncEngine,
    monkeypatch: pytest.MonkeyPatch,
    tls_error: type[Exception] | None,
) -> None:
    both_refused = asyncio.Event()
    refusals = 0

    async def refuse_plaintext() -> asyncpg.Connection:
        nonlocal refusals
        refusals += 1
        if refusals == 2:
            both_refused.set()
        raise asyncpg.PostgresError.new({
            "C": "28000",
            "M": 'no pg_hba.conf entry for host "127.0.0.1", user "coordinator", database "test", no encryption',
            "D": "No matching host-based authentication rule.",
        })

    connect = asyncpg.connect
    tls_attempts: list[str] = []

    async def confirm_tls(*, ssl: str, timeout: float, **_connection_options: str) -> asyncpg.Connection:
        tls_attempts.append(ssl)
        await both_refused.wait()
        if tls_error is not None:
            raise tls_error("TLS checkout failed")
        return await connect(
            remote_exec_engine.url.set(drivername="postgresql").render_as_string(hide_password=False)
        )

    exits: list[int] = []
    monkeypatch.setattr(app_module.os, "_exit", exits.append)
    monkeypatch.setattr(asyncpg, "connect", confirm_tls)
    refused = create_async_engine(remote_exec_engine.url, async_creator=refuse_plaintext)
    app = app_module.create_app(Coordinator(refused, coordinator.cache, coordinator.settings), coordinator.settings)
    transport = httpx.ASGITransport(app=app, raise_app_exceptions=False)
    try:
        async with httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as client:
            async with asyncio.timeout(5):
                replies = await asyncio.gather(*(client.get("/v1/queue", headers=CLIENT) for _ in range(2)))
    finally:
        await refused.dispose()

    assert [reply.status_code for reply in replies] == [500, 500]
    assert [reply.json() for reply in replies] == [{"detail": "internal error"}] * 2
    assert set(exits) == ({1} if tls_error is asyncpg.InvalidPasswordError else set())
    assert tls_attempts == ["require"]


def test_httpx_requests_are_not_logged(monkeypatch: pytest.MonkeyPatch) -> None:
    for name, value in {
        "DATABASE_URL": "postgresql+asyncpg://u:p@127.0.0.1:1/db",
        "CLIENT_TOKEN": "c",
        "WORKER_TOKEN": "w",
        "CACHE_URL": "http://user:secret@cache.test",
    }.items():
        monkeypatch.setenv(f"REMOTE_EXEC_{name}", value)
    app_module.app()

    assert not logging.getLogger("httpx").isEnabledFor(logging.INFO)


async def test_zero_hold_follows_demand_and_the_cap_applies_to_held_demand(
    http: httpx.AsyncClient, coordinator: Coordinator, tmp_path: Path
) -> None:
    scaled, calls = scaled_coordinator(coordinator, tmp_path, "")
    unheld = Coordinator(scaled.engine, scaled.cache, scaled.settings.model_copy(update={"scale_down_hold_s": 0.0}))
    await submit(http, ["a", "b", "c", "d"])

    await unheld.sweep()
    capped = Coordinator(scaled.engine, scaled.cache, scaled.settings.model_copy(update={"max_burst_workers": 1}))
    await capped.sweep()

    assert calls.read_text().split() == ["3", "1"]
    assert (await unheld.queue()).desired_burst_workers == 3


def test_settings_errors_do_not_print_credentials(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("REMOTE_EXEC_CACHE_URL", "https://user:cachesecret@cache.test")
    monkeypatch.setenv("REMOTE_EXEC_WORKER_TOKEN", "workersecret")

    with pytest.raises(ValidationError) as error:
        Settings()  # pyright: ignore[reportCallIssue]

    assert "secret" not in str(error.value)


def host_report(host_id: str, cpu_idle_pct: float | None, rank: int = 0) -> dict[str, Any]:
    report = make_host_report(host_id, cpu_idle_pct=cpu_idle_pct, rank=rank, leases=2, disk_free=100 << 30)
    # Pin the wire fields independently of the coordinator's dataclass.
    return {
        "id": report.id,
        "cpu_idle_pct": report.cpu_idle_pct,
        "mem_total": report.mem_total,
        "mem_available": report.mem_available,
        "budget": report.budget,
        "reserved": report.reserved,
        "leases": report.leases,
        "memory_short": report.memory_short,
        "rank": report.rank,
        "disk_free": report.disk_free,
        "preparation_charge": report.preparation_charge,
    }


@pytest.mark.parametrize(("host_id", "host_rank"), [(None, 0), ("host-a", 0), ("host-a", 1)])
async def test_claim_forwards_optional_host_id_and_rank(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, host_id: str | None,
    host_rank: int,
) -> None:
    claim = AsyncMock(return_value=None)
    monkeypatch.setattr(coordinator, "claim", claim)
    body: dict[str, Any] = {"tier": "high", "also_claim": ["standard"], "worker": "w1"}
    if host_id is not None:
        body["host"] = host_report(host_id, 30.0, host_rank)
    response = await post_claim(http, body)
    assert response.status_code == 204
    assert claim.await_args is not None
    assert claim.await_args.args[:3] == (["high", "standard"], "w1", 0)
    forwarded = claim.await_args.kwargs
    assert forwarded["host_id"] == host_id and forwarded["host_rank"] == host_rank and not forwarded["ahead"]
    assert forwarded["arrived"].tzinfo is not None
    assert forwarded["claim_mem_available"] == (None if host_id is None else body["host"]["mem_available"])


async def test_queue_lists_the_hosts_workers_reported(http: httpx.AsyncClient, coordinator: Coordinator) -> None:
    now = datetime(2026, 1, 1, tzinfo=UTC)
    coordinator.clock = lambda: now
    await submit(http, ["a"])
    response = await post_claim(http, {"tier": "standard", "worker": "w1", "host": host_report("h1", 30.0)})
    token = response.json()["attempt_token"]
    now += timedelta(seconds=10)
    heartbeat = {"host": host_report("h1", None)}
    assert (await http.post(f"/v1/work/{token}/heartbeat", json=heartbeat, headers=WORKER)).status_code == 200
    await post_claim(http, {"tier": "high", "worker": "w2", "host": host_report("h2", 80.0)})
    now += timedelta(seconds=5)

    hosts = (await http.get("/v1/queue", headers=CLIENT)).json()["hosts"]
    assert hosts == [
        {**host_report("h1", 30.0), "age_s": 5.0, "quarantined": None, "workers": 1},  # the last idle share measured
        {**host_report("h2", 80.0), "age_s": 5.0, "quarantined": None, "workers": 1},
    ]

    now += timedelta(seconds=120)
    assert (await http.get("/v1/queue", headers=CLIENT)).json()["hosts"] == []
    assert coordinator.hosts.reports == {}


async def test_queue_counts_each_hosts_workers_seen_in_the_last_two_minutes(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    now = datetime(2026, 1, 1, tzinfo=UTC)
    coordinator.clock = lambda: now

    async def report(worker: str) -> None:
        body = {"tier": "standard", "worker": worker, "host": host_report("h1", 30.0)}
        assert (await http.post("/v1/work/report", json=body, headers=WORKER)).status_code == 204

    for worker in ("w1", "w2", "w3"):
        await report(worker)
    assert [h["workers"] for h in (await http.get("/v1/queue", headers=CLIENT)).json()["hosts"]] == [3]

    now += timedelta(seconds=hosts_module.HOST_REPORT_SECONDS / 2)
    for worker in ("w1", "w2"):
        await report(worker)
    now += timedelta(seconds=hosts_module.HOST_REPORT_SECONDS / 2)
    # w3 has been silent for HOST_REPORT_SECONDS.
    assert [h["workers"] for h in (await http.get("/v1/queue", headers=CLIENT)).json()["hosts"]] == [2]


async def test_queue_sums_the_phases_workers_reported_in_the_last_ten_minutes(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    now = datetime(2026, 1, 1, tzinfo=UTC)
    coordinator.clock = lambda: now
    for phases in ({"claim": 0.5, "hol": 30.0}, {"after_hol": 12.0, "hol": 10.0}):
        response = await post_claim(http, {"tier": "standard", "worker": "w1", "phases": phases})
        assert response.status_code == 204
        now += timedelta(seconds=300)

    seconds = dict.fromkeys(["memory_wait", "claim", "idle", "lease", "release", "before_hol", "exec", "complete", "after_result"], 0.0)
    totals = (await http.get("/v1/queue", headers=CLIENT)).json()["phases"]
    assert totals == {"window_s": 600, "reports": 1, "seconds": {**seconds, "hol": 10.0, "after_hol": 12.0}}

    now += timedelta(seconds=300)
    assert (await http.get("/v1/queue", headers=CLIENT)).json()["phases"]["reports"] == 0


async def test_phase_sums_drop_the_reports_evicted_at_the_cap_and_restart_from_zero(
    coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "MAX_PHASE_REPORTS", 2)
    now = datetime(2026, 1, 1, tzinfo=UTC)
    coordinator.clock = lambda: now
    for hol in (0.1, 0.2, 0.3):
        coordinator.report_phases(PhaseReport(hol=hol))
    totals = coordinator._phase_totals(now)
    assert (totals.reports, totals.seconds.hol) == (2, 0.5)

    now += timedelta(seconds=600)
    assert coordinator._phase_totals(now).reports == 0
    assert coordinator.phase_sums == dict.fromkeys(coordinator_module.PHASE_FIELDS, 0.0)


async def test_a_negative_phase_report_is_refused(http: httpx.AsyncClient) -> None:
    response = await http.post(
        "/v1/work/claim", json={"tier": "standard", "worker": "w1", "phases": {"hol": -1}}, headers=WORKER
    )
    assert response.status_code == 422


async def test_a_heartbeat_with_no_body_still_extends_the_lease(http: httpx.AsyncClient) -> None:
    await submit(http, ["a"])
    claimed = await claim(http)
    assert claimed is not None
    response = await http.post(f"/v1/work/{claimed['attempt_token']}/heartbeat", headers=WORKER)
    assert response.status_code == 200
    assert (await http.get("/v1/queue", headers=CLIENT)).json()["hosts"] == []


async def test_a_malformed_host_report_is_refused(http: httpx.AsyncClient) -> None:
    for report in (
        {**host_report("h1", 30.0), "leases": "many"},
        host_report("h" * 65, 30.0),
        {**host_report("h1", 30.0), "reserved": 2**53 + 1},
        {**host_report("h1", 30.0), "leases": -1},
        host_report("h1", 101.0),
    ):
        response = await http.post(
            "/v1/work/claim", json={"tier": "standard", "worker": "w1", "host": report}, headers=WORKER
        )
        assert response.status_code == 422


async def test_reports_from_more_hosts_than_it_remembers_are_dropped(
    coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(hosts_module, "MAX_HOSTS", 2)
    for host_id in ("h1", "h2", "h3"):
        coordinator.report_host(HostReport(**host_report(host_id, 50.0)))
    coordinator.report_host(HostReport(**host_report("h1", 10.0)))

    assert [host.report.cpu_idle_pct for host in (await coordinator.queue()).hosts] == [10.0, 50.0]
    assert sorted(coordinator.hosts.reports) == ["h1", "h2"]


@pytest.mark.parametrize(
    ("queue", "slots", "expected"),
    [
        (counts(ready=50, ready_run=50), 2, 0),
        (counts(ready=50, ready_run=50), 0, 0),
        (counts(ready=53, running=1, ready_run=50), 2, 4),
        (counts(ready=10, running=10, ready_run=10, running_run=10), 3, 1),
        (counts(ready_high=50, ready_run=50, high_run=50), 2, 2),
        (counts(ready_high=50, ready_run=50, high_run=50), 0, 0),
        (counts(ready_high=53, ready_run=50, high_run=50), 2, 5),
        (counts(ready_high=20, ready_run=10, high_run=10), 1, 11),
        (counts(ready_high=50, ready_run=20, high_run=20), 2, 16),
    ],
)
def test_burst_demand_caps_both_standard_and_high_run_contributions(
    queue: QueueCounts, slots: int, expected: int
) -> None:
    assert burst_demand(queue, warm_workers=2, max_burst_workers=16, run_slots=slots) == expected


def test_run_slots_defaults_to_thirty_and_rejects_negative_values(coordinator: Coordinator) -> None:
    settings = coordinator.settings.model_dump()
    settings.pop("run_slots")
    assert Settings(**settings).run_slots == 30
    with pytest.raises(ValidationError):
        Settings(**settings, run_slots=-1)


@pytest.mark.parametrize("queue", ["healthy", "busy", "starved", "old_grant", "give_back", "unheld"])
async def test_ready_starvation_requires_backlog_and_no_recent_claims(
    http: httpx.AsyncClient, coordinator: Coordinator, queue: str, caplog: pytest.LogCaptureFixture,
) -> None:
    now = datetime.now(UTC)
    if queue == "healthy":
        now += timedelta(minutes=20)
    first_sample = now - timedelta(seconds=601)
    coordinator.clock = lambda: first_sample
    await submit(http, ["a"] if queue == "busy" else ["a", "b", "c"])
    if queue == "busy":
        assert await claim(http, worker="warm", host={"id": "warm", "rank": 0}) is not None
    await coordinator.scale()
    coordinator.clock = lambda: first_sample + timedelta(seconds=599)
    await coordinator.scale()
    assert not any(line.startswith("ready_starved ") for line in caplog.messages)

    if queue == "healthy":
        assert await claim(http, worker="warm-1") is not None
        assert await claim(http, worker="warm-2") is not None
    if queue in {"old_grant", "give_back", "unheld"}:
        grant = await claim(http)
        assert grant is not None
        update = records.attempts.update().where(records.attempt_token == UUID(grant["attempt_token"]))
        async with coordinator.engine.begin() as conn:
            if queue == "old_grant":
                await conn.execute(update.values(leased_at=sa.func.now() - timedelta(seconds=601)))
            else:
                await conn.execute(update.values(outcome=queue))
    coordinator.clock = lambda: first_sample + timedelta(seconds=600)
    await coordinator.scale()
    warnings = [line for line in caplog.messages if line.startswith("ready_starved ")]
    assert bool(warnings) == (queue not in {"healthy", "busy"})


async def test_batch_intake_scales_without_waiting_for_sweep_or_scale_command(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    coordinator.settings.scale_cmd = "unused"
    coordinator.settings.max_burst_workers = 10
    started = asyncio.Event()
    finish = asyncio.Event()
    calls: list[int] = []
    active = 0

    async def scale(command: str, workers: int) -> None:
        nonlocal active
        active += 1
        assert active == 1
        calls.append(workers)
        started.set()
        try:
            await finish.wait()
        finally:
            active -= 1

    monkeypatch.setattr(coordinator, "_scale", scale)
    sweep = None
    try:
        await asyncio.wait_for(submit(http, ["a"]), 5)
        await asyncio.wait_for(started.wait(), 5)
        assert calls == [1]
        assert coordinator.scale_task is not None and not coordinator.scale_task.done()
        await submit(http, ["b", "c"])
        sweep = asyncio.create_task(coordinator.sweep())
        await asyncio.sleep(0)
        assert calls == [1]  # intake and sweep both wait for the first command
    finally:
        finish.set()
        if sweep is not None:
            await sweep
        if coordinator.scale_task is not None:
            await coordinator.scale_task
    assert calls == [1, 3]  # fresh demand is read after acquiring the lock


async def test_intake_scale_requests_are_coalesced(coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch) -> None:
    coordinator.settings.scale_cmd = "unused"
    started = asyncio.Event()
    finish = asyncio.Event()

    async def scale() -> None:
        started.set()
        await finish.wait()

    check = AsyncMock(side_effect=scale)
    monkeypatch.setattr(coordinator, "scale", check)
    for _ in range(20):
        coordinator.request_scale()
    await asyncio.wait_for(started.wait(), 5)
    task = coordinator.scale_task
    try:
        for _ in range(20):
            coordinator.request_scale()
        assert coordinator.scale_task is task
        assert check.await_count == 1
    finally:
        finish.set()
        assert task is not None
        await task
    assert check.await_count == 2


async def test_empty_batch_does_not_request_scaling(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    check = AsyncMock()
    monkeypatch.setattr(coordinator, "scale", check)
    coordinator.settings.scale_cmd = "unused"
    await submit(http, [])
    assert coordinator.scale_task is None
    check.assert_not_awaited()


def test_quarantined_burst_workers_are_replaced_only_for_demand_beyond_the_actions_waiting_ahead(
    coordinator: Coordinator,
) -> None:
    coordinator.settings = coordinator.settings.model_copy(update={"warm_workers": 7, "max_burst_workers": 20})
    # The burst worker holding the action claimed ahead meets it: nothing to replace a quarantined worker for.
    ahead = QueueCounts(0, 0, 0, 1, 0, waiting_ahead_standard=1)
    assert coordinator._burst_demand(ahead, unavailable_warm=0, unavailable_burst=4) == 1
    # A high-tier action is demand of its own, so the quarantined burst workers are replaced on top of it.
    high = QueueCounts(0, 0, 1, 1, 0, waiting_ahead_standard=1)
    assert coordinator._burst_demand(high, unavailable_warm=0, unavailable_burst=4) == 2 + 4


class BurstHosts:
    """Burst and warm workers of named hosts running a test's actions, against a coordinator with no warm workers,
    2 free burst workers, the 60 s scale-down and 180 s scale-up holds, and a clock the test sets."""

    def __init__(self, http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache) -> None:
        coordinator.settings = coordinator.settings.model_copy(update={
            "warm_workers": 0,
            "max_burst_workers": 40,
            "scale_down_hold_s": 60.0,
            "scale_up_hold_s": 180.0,
            "scale_up_free_workers": 2,
        })
        self.http, self.coordinator, self.cache = http, coordinator, cache
        self.now = START
        coordinator.clock = lambda: self.now
        self.leases: dict[str, tuple[str, str, str]] = {}  # the leases running, by worker: host, token and action

    def at(self, second: int) -> None:
        self.now = START + timedelta(seconds=second)

    async def run(self, host: str, worker: str, *, tier: str = "high", report: dict | None = None) -> None:
        body = {
            "tier": tier, "also_claim": ["standard"], "worker": worker, "host": report or host_report(host, 50.0),
        }
        response = await post_claim(self.http, body)
        assert response.status_code == 200, response.text
        claimed = response.json()
        self.leases[worker] = (host, claimed["attempt_token"], claimed["theory"].removeprefix("pkg:"))

    async def heartbeat(self, only: str | None = None, *, disk_free: int = 100 << 30) -> None:
        """Heartbeat the leases running, or those on host ``only``, with their host's report."""
        for host, token, _ in self.leases.values():
            if only in (None, host):
                body = {"host": {**host_report(host, 50.0), "disk_free": disk_free}}
                response = await self.http.post(f"/v1/work/{token}/heartbeat", json=body, headers=WORKER)
                assert response.status_code == 200

    async def finish(self, worker: str) -> None:
        """Complete ``worker``'s action; the worker then stops, as one ECS stops after a dip does."""
        _, token, name = self.leases.pop(worker)
        self.cache.keys.add(ac_key(name))
        assert (await complete(self.http, token, result(name, "built", peak_rss_mb="100"))).status_code == 200

    async def desired(self) -> int:
        await self.coordinator.scale()
        return (await self.coordinator.queue()).desired_burst_workers


async def report_preparing_refill_host(
    preparation_host: PreparationHost, queue: PreparationQueue, host: str,
) -> WorkerHostReport:
    telemetry = queue.coordinator.host
    assert telemetry is not None
    telemetry.id = host
    (preparation_host.memory.dir / "budget").write_text(str(6 << 30))
    queue.start(preparation_host.releases)
    await asyncio.to_thread(wait_for_file, preparation_host.started)
    assert not preparation_host.lease_free()
    preparation_host.memory.lease(3 << 30)
    live = await asyncio.to_thread(wait_for_host_report, telemetry)
    assert not live.memory_short and live.reserved == 6 << 30
    return live


async def test_a_new_wave_refills_the_live_burst_hosts_at_once_and_only_more_waits_for_the_scale_up_hold(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, preparation_host: PreparationHost,
) -> None:
    fleet = BurstHosts(http, coordinator, cache)
    await submit(http, [f"a{i}" for i in range(8)])
    for host in ("h1", "h2"):
        for i in range(4):
            await fleet.run(host, f"{host}-w{i}")
    assert await fleet.desired() == 8

    # A dip: each host keeps one of its 4 workers, and the target drops once the 60 s hold ends.
    fleet.at(30)
    for host in ("h1", "h2"):
        for i in range(1, 4):
            await fleet.finish(f"{host}-w{i}")
    assert await fleet.desired() == 8
    fleet.at(95)
    await fleet.heartbeat()
    assert await fleet.desired() == 2

    preparing = preparation_host.queue("h1-w4")
    edit = preparation_host.edit()
    preparation_host.enqueue(preparing, edit)
    live = await report_preparing_refill_host(preparation_host, preparing, "h1")

    # The next wave refills both hosts at once; the 4 actions beyond their 8 slots need new hosts and wait.
    fleet.at(100)
    await submit(http, [f"b{i}" for i in range(10)])
    assert await fleet.desired() == 8
    # The refilled workers come under new names while the stopped ones are still seen: the hosts stay at 4 slots.
    for host in ("h1", "h2"):
        for i in range(4, 7):
            await fleet.run(host, f"{host}-w{i}", report=asdict(live) if host == "h1" and i == 4 else None)
            if host == "h1" and i == 4:
                preparing.stop_for_claim(None)
    assert (await asyncio.to_thread(preparation_host.terminal, edit))["reason"] == "foreground"
    assert await fleet.desired() == 8
    for second in (150, 200, 250, 279):
        fleet.at(second)
        await fleet.heartbeat()
        assert await fleet.desired() == 8
    fleet.at(280)
    assert await fleet.desired() == 12


async def test_a_wave_after_a_lull_refills_the_live_hosts_at_once_with_a_theory_s_upload_pending(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, monkeypatch: pytest.MonkeyPatch,
    preparation_host: PreparationHost,
) -> None:
    """At the shipped timers (the 60 s scale-down and 180 s scale-up holds, LOCALITY_HOLD_SECONDS and
    PUBLICATION_CAP_SECONDS unchanged): after a dip, h1's last worker fails ``a0`` and answers before uploading its
    prefix. The next wave refills both hosts at once, with no claim waiting: h2 passes over the build of ``a0``'s
    theory, held for h1, and h1's next worker takes it at once. The pending upload changes no burst target."""
    fleet = BurstHosts(http, coordinator, cache)
    await submit(http, [f"a{i}" for i in range(8)])
    for host in ("h1", "h2"):
        for i in range(4):
            await fleet.run(host, f"{host}-w{i}")
    assert await fleet.desired() == 8

    fleet.at(30)
    for host in ("h1", "h2"):
        for i in range(1, 4):
            await fleet.finish(f"{host}-w{i}")
    fleet.at(95)
    await fleet.heartbeat()
    assert await fleet.desired() == 2
    await fleet.finish("h2-w0")
    host, token, name = fleet.leases.pop("h1-w0")
    record = result(name, "failed", "proof", deps_key="d" * 64, checkpoint_target="true", publication="pending")
    # Publication deadlines and hold durations use the loop clock.
    loop = asyncio.get_running_loop()
    tick = loop.time()
    with monkeypatch.context() as patch:
        patch.setattr(loop, "time", lambda: tick)
        assert (await complete(http, token, record)).status_code == 200
        assert coordinator.holds.prefix_publication(f"pkg:{name}").host == host
        preparing = preparation_host.queue("h1-w4")
        edit = preparation_host.edit()
        preparation_host.enqueue(preparing, edit)
        live = await report_preparing_refill_host(preparation_host, preparing, host)

        fleet.at(100)
        await submit_as(http, "a0-edit", name)
        await submit(http, [f"b{i}" for i in range(6)])
        # The 7 builds fit the 8 slots the hosts' workers, still seen, hold: no host is added for them.
        assert await fleet.desired() == 7
        for i in range(4, 8):
            await fleet.run("h2", f"h2-w{i}")
        assert all(theory.startswith("b") for host, _, theory in fleet.leases.values() if host == "h2")
        tick += 0.1
        await fleet.run("h1", "h1-w4", report=asdict(live))
        assert not preparation_host.lease_free()
        preparing.stop_for_claim(None)
        assert (await asyncio.to_thread(preparation_host.terminal, edit))["reason"] == "foreground"
        assert preparation_host.lease_free()
        assert fleet.leases["h1-w4"][2] == name
        for i in range(5, 7):
            await fleet.run("h1", f"h1-w{i}")
        assert sorted(theory for _, _, theory in fleet.leases.values()) == [name] + [f"b{i}" for i in range(6)]
        # Held for h1's upload from h2's claims until h1's next worker took it, not to the cap.
        assert coordinator.locality.pending_hit == 1 and coordinator.locality.pending_held == 1
        assert coordinator.locality.pending_held_ms_total < 1000
        assert await fleet.desired() == 7
        for second in (150, 279):
            fleet.at(second)
            await fleet.heartbeat()
            assert await fleet.desired() == 7
        await published(http, token)
    assert coordinator.locality.pending_finished == 1


@pytest.mark.parametrize(("wave_second", "expected"), [(100, 8), (135, 4)])
async def test_a_drained_burst_host_counts_its_slots_until_its_last_worker_ages_out(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, wave_second: int, expected: int
) -> None:
    fleet = BurstHosts(http, coordinator, cache)
    await submit(http, [f"a{i}" for i in range(8)])
    for host in ("h1", "h2"):
        for i in range(4):
            await fleet.run(host, f"{host}-w{i}")
    assert await fleet.desired() == 8
    # h2 drains, last seen at 10 s; h1 keeps one worker.
    fleet.at(10)
    for worker in ["h1-w1", "h1-w2", "h1-w3", "h2-w0", "h2-w1", "h2-w2", "h2-w3"]:
        await fleet.finish(worker)
    assert await fleet.desired() == 8
    fleet.at(50)
    await fleet.heartbeat()
    fleet.at(wave_second)
    await fleet.heartbeat()
    assert await fleet.desired() == 1

    await submit(http, [f"b{i}" for i in range(7)])
    assert await fleet.desired() == expected


@pytest.mark.parametrize(("quarantined", "expected"), [(False, 4), (True, 2)])
async def test_warm_and_quarantined_hosts_add_no_burst_slots(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, quarantined: bool, expected: int
) -> None:
    fleet = BurstHosts(http, coordinator, cache)
    await submit(http, [f"a{i}" for i in range(8)])
    for i in range(4):
        await fleet.run("warm", f"warm-w{i}", tier="standard")
    for i in range(4):
        await fleet.run("burst", f"burst-w{i}")
    if quarantined:
        await fleet.heartbeat("burst", disk_free=DISK_FLOOR - 1)
    # Demand is 8; only the burst host's 4 slots, if not quarantined, raise the 2 free workers.
    assert await fleet.desired() == expected


async def test_a_target_admitted_for_live_burst_slots_holds_when_the_host_is_quarantined(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache
) -> None:
    fleet = BurstHosts(http, coordinator, cache)
    await submit(http, [f"a{i}" for i in range(4)])
    for i in range(4):
        await fleet.run("h1", f"h1-w{i}")
    assert await fleet.desired() == 4
    # Its slots no longer count, but the target admitted for them holds while the demand does.
    for second in (5, 60, 120):
        fleet.at(second)
        await fleet.heartbeat(disk_free=DISK_FLOOR - 1)
        assert await fleet.desired() == 4


@pytest.mark.parametrize("retry_host", ["home", "away"])
async def test_memory_refusal_skips_a_parked_sibling_even_after_room_frees(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, retry_host: str,
) -> None:
    from helpers import wait_until

    since = coordinator.clock()
    home = asdict(make_host_report("home", mem_available=18 << 30))
    await submit_as(http, "seed", "repeat")
    first = await claim(http, worker="home-ordinary", host=home)
    cache.keys.add(ac_key("seed"))
    assert (await complete(http, first["attempt_token"], result("seed", "built", checkpoint_target="true"))).is_success
    await submit(http, ["other-child"], probe="false")
    other = await claim(http, worker="home-ordinary", host=home)
    check_fields = {"host": {"id": "home"}, "kind": "check", "host_workers": 16}
    coordinator.report_worker("home", "check-0", ["standard"], kind="check", host_workers=16)
    coordinator.report_worker("home", "check-1", ["standard"], kind="check", host_workers=16)
    await submit_as(http, "edit", "repeat")
    picked = await claim(http, worker="check-0", **check_fields)
    assert picked["theory"] == "pkg:repeat" and picked["last_host"]

    sibling = asyncio.create_task(claim(http, worker="check-1", wait_s=10, **check_fields))
    try:
        await wait_until(lambda: any(w.worker == "check-1" for w in coordinator.claim_waiters), 2)
        waiter = next(w for w in coordinator.claim_waiters if w.worker == "check-1")
        response = await complete(http, picked["attempt_token"], result("edit", "failed", "memory_refused"))
        assert response.is_success
        summary = await coordinator.check_summary(since, coordinator.clock())
        assert summary.hits == 0
        assert summary.misses == {"memory_refused": 1}
        assert not waiter.wake.done()
        cache.keys.add(ac_key("other-child"))
        assert (await complete(http, other["attempt_token"], result("other-child", "built"))).is_success
        assert not waiter.wake.done()
        assert await claim(http, worker="check-2", **check_fields) is None
        ordinary = await claim(http, worker="ordinary-retry", host=asdict(make_host_report(retry_host)))
        local = retry_host == "home"
        assert ordinary["theory"] == "pkg:repeat" and ordinary["last_host"] is local
        assert (await complete(http, ordinary["attempt_token"], result("edit", "failed", "proof"))).is_success
        # The summary uses Postgres timestamps. Give the retry an in-window wait without moving its lease.
        await set_attempt_wait(coordinator.engine, ordinary["attempt_token"], timedelta(milliseconds=100))
        summary = await coordinator.check_summary(since, coordinator.clock())
        assert summary.hits == int(local)
        assert summary.misses == ({} if local else {"memory_refused": 1})
    finally:
        sibling.cancel()
        await asyncio.gather(sibling, return_exceptions=True)


async def test_concurrent_release_waits_for_a_committed_memory_refusal(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    await save_repeat(http, cache)
    await submit_as(http, "edit", "repeat")
    check_fields = {"host": {"id": "home"}, "kind": "check", "host_workers": 16}
    picked = await claim(http, worker="refusing", **check_fields)
    assert picked is not None
    committed, resume = asyncio.Event(), asyncio.Event()

    def mark_completion(connection) -> None:
        if not committed.is_set():
            connection.info["refusal_written"] = True

    async def after_commit(_connection: asyncpg.Connection) -> None:
        committed.set()
        await resume.wait()

    def delay_checkin(connection, entry) -> None:
        if entry.info.pop("refusal_written", False):
            connection.run_async(after_commit)

    with (
        sql_listener(coordinator.engine.sync_engine, "commit", mark_completion),
        sql_listener(coordinator.engine.sync_engine, "checkin", delay_checkin),
    ):
        finishing = asyncio.create_task(complete(
            http, picked["attempt_token"], result("edit", "failed", "memory_refused"),
        ))
        try:
            await asyncio.wait_for(committed.wait(), 2)
            await coordinator.release(UUID(picked["batch_id"]))
            assert await claim(http, worker="sibling", **check_fields) is None
        finally:
            resume.set()
            assert (await asyncio.wait_for(finishing, 2)).is_success
    assert await claim(http, worker="sibling", **check_fields) is None
    retry = await claim(http, worker="ordinary-retry", host=asdict(make_host_report("away")))
    assert retry is not None and retry["theory"] == "pkg:repeat"


@pytest.mark.parametrize("endpoint", ["claim", "report"])
async def test_worker_count_must_fit_the_database_integer_over_http(
    http: httpx.AsyncClient, endpoint: str,
) -> None:
    body = {"worker": "check", "tier": "standard", "kind": "check", "host": {"id": "home"}, "host_workers": 2**31}
    response = await http.post(f"/v1/work/{endpoint}", json=body, headers=WORKER)
    assert response.status_code == 422


@pytest.mark.parametrize(
    ("n", "headroom"), [(None, (1, 3, 4, 6)), (2, (1, 2, 3, 4)), (3, (1, 3, 4, 6))],
)
def test_room_counts_pending_checks_and_uses_independent_limits(
    n: int | None, headroom: tuple[int, ...],
) -> None:
    from remote_exec.coordinator.hosts import HostLease, HostTracker

    for base, extra in zip((16, 32, 48, 65), headroom, strict=True):
        host = f"host-{base}"
        now = datetime.now(UTC)
        tracker = HostTracker() if n is None else HostTracker(n)
        tracker.seen(host, "check", ["high", "standard"], lambda: now, kind="check", host_workers=base)
        ordinary = HostLease(host, "ordinary", ["high", "standard"])
        special = HostLease(host, "check", ["high", "standard"], kind="check")
        for _ in range(base - 1):
            assert tracker.admit(uuid4(), ordinary, now).allowed
        assert tracker.admit(uuid4(), special, now).allowed
        assert not tracker.admit(uuid4(), ordinary, now).allowed
        for _ in range(extra):
            assert tracker.admit(uuid4(), special, now).allowed
        assert not tracker.admit(uuid4(), special, now).allowed


def test_room_shadow_keeps_the_legacy_clamp_before_a_host_reports_its_base() -> None:
    from remote_exec.coordinator.hosts import HostLease, HostTracker

    tracker = HostTracker()
    now = datetime.now(UTC)
    for index in range(32):
        worker = f"worker-{index}"
        tracker.seen("home", worker, ["standard"], lambda: now)
        if index < 29:
            assert tracker.admit(uuid4(), HostLease("home", worker, ["standard"]), now).allowed
    for index in range(3):
        assert tracker.admit(
            uuid4(), HostLease("away", f"check-{index}", ["standard"], saver="home"), now,
        ).allowed

    admission = tracker.admit(uuid4(), HostLease("home", "worker-29", ["standard"]), now)
    assert admission.allowed and admission.observation is not None
    assert (admission.observation.workers, admission.observation.children, admission.observation.checks) == (32, 29, 2)
    assert not admission.observation.refused

    tracker.seen("home", "check", ["standard"], lambda: now, kind="check", host_workers=32)
    assert tracker.admit(uuid4(), HostLease("home", "worker-30", ["standard"]), now).allowed
    assert tracker.admit(uuid4(), HostLease("home", "worker-31", ["standard"]), now).allowed
    assert not tracker.admit(uuid4(), HostLease("home", "ordinary", ["standard"]), now).allowed
    for index in range(3):
        assert tracker.admit(
            uuid4(), HostLease("home", f"special-{index}", ["standard"], kind="check"), now,
        ).allowed
    assert not tracker.admit(uuid4(), HostLease("home", "special-extra", ["standard"], kind="check"), now).allowed


def test_pending_room_does_not_establish_a_saver_sighting_or_fill_the_packing_line() -> None:
    from remote_exec.coordinator.hosts import HostLease, HostTracker

    tracker = HostTracker()
    now = datetime.now(UTC)
    token = uuid4()
    lease = HostLease("home", "check", ["standard"], kind="check")
    tracker.seen("home", "check", ["standard"], lambda: now - timedelta(seconds=16), kind="check", host_workers=1)

    assert tracker.admit(token, lease, now).allowed
    assert not tracker.observed_up("home", now, kind="check")
    assert tracker.observed_up("home", now, kind="check", include_pending=True)
    assert tracker.hosts_at_base(now) == set()
    assert not tracker.has_room("home", "check", now)

    tracker.lease(token, tracker.pending.pop(token))
    assert tracker.observed_up("home", now, kind="check")
    assert tracker.hosts_at_base(now) == {"home"}


def test_tracking_more_leases_cannot_free_an_active_child(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(hosts_module, "MAX_LEASE_HOSTS", 2)
    tracker = hosts_module.HostTracker()
    now = datetime.now(UTC)
    tracker.seen("home", "check", ["standard"], lambda: now, kind="check", host_workers=1)
    tracker.lease(uuid4(), hosts_module.HostLease("home", "holding", ["standard"]))
    for index in range(2):
        tracker.lease(uuid4(), hosts_module.HostLease("away", f"worker-{index}", ["standard"]))
    assert not tracker.admit(
        uuid4(), hosts_module.HostLease("home", "other", ["standard"]), now,
    ).allowed


def test_check_room_defaults_to_three_extra_per_32(coordinator: Coordinator) -> None:
    settings = coordinator.settings.model_dump(exclude={"checks_above_base_per_32"})
    assert Settings(**settings).checks_above_base_per_32 == 3


@pytest.mark.parametrize("polls_again", [False, True])
async def test_recheck_turnaround_hold_at_production_timer(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, polls_again: bool,
    preparation_host: PreparationHost,
) -> None:
    preparing = preparation_host.queue("away")
    telemetry = preparing.coordinator.host
    assert telemetry is not None
    telemetry.id = "away"
    (preparation_host.memory.dir / "budget").write_text(str(6 << 30))
    edit = preparation_host.edit()
    preparation_host.enqueue(preparing, edit)
    preparing.start(preparation_host.releases)
    await asyncio.to_thread(wait_for_file, preparation_host.started)

    home = asdict(make_host_report("home", mem_available=18 << 30))
    preparation_host.memory.lease(3 << 30)
    live = await asyncio.to_thread(wait_for_host_report, telemetry)
    assert not live.memory_short and live.reserved == 6 << 30
    away = asdict(live)
    await submit_as(http, "seed", "repeat")
    source = await claim(http, worker="home-ordinary", host=home)
    cache.keys.add(ac_key("seed"))
    assert (await complete(http, source["attempt_token"], result("seed", "built", checkpoint_target="true"))).is_success
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    away_claim = asyncio.create_task(claim(http, worker="away", host=away, wait_s=2))
    try:
        await wait_until(lambda: any(w.worker == "away" for w in coordinator.claim_waiters), 2)
        if polls_again:
            submitted_at = coordinator.clock()
            coordinator.clock = lambda: submitted_at
        batch_id = await submit_as(http, "again", "repeat")
        async with coordinator.engine.connect() as conn:
            ready = await conn.scalar(sa.select(records.action_ready).where(records.action_batch == batch_id))
        if polls_again:
            coordinator.clock = lambda: ready + timedelta(milliseconds=300)
            status = await coordinator.queue()
            assert status.counts.ready_standard == 1
            assert coordinator.ready_builds == 0
            assert not away_claim.done()
            picked = await claim(http, worker="check", host={"id": "home"}, kind="check", host_workers=16)
            assert picked is not None and picked["last_host"]
            assert not away_claim.done()
            assert not preparation_host.lease_free()
        else:
            picked = await away_claim
            preparing.stop_for_claim(None)
            assert (await asyncio.to_thread(preparation_host.terminal, edit))["reason"] == "foreground"
            assert picked["theory"] == "pkg:repeat"
            async with coordinator.engine.connect() as conn:
                leased_at = await conn.scalar(
                    sa.select(records.attempt_leased).where(records.attempt_token == UUID(picked["attempt_token"]))
                )
            assert leased_at >= ready + timedelta(milliseconds=500)
            assert (await coordinator.check_summary(datetime.now(UTC) - timedelta(minutes=1), datetime.now(UTC))).dispatch[
                "target_not_waiting"
            ] == 1
    finally:
        away_claim.cancel()
        await asyncio.gather(away_claim, return_exceptions=True)


@pytest.mark.parametrize("work_class", ["build", "run"])
async def test_open_claim_returns_foreground_work_to_the_loop_preparing(
    http: httpx.AsyncClient, coordinator: Coordinator, preparation_host: PreparationHost, work_class: str,
) -> None:
    local = preparation_host
    loop = local.queue("last")
    edit = local.edit()
    local.enqueue(loop, edit)
    loop.start(local.releases)
    await asyncio.to_thread(wait_for_file, local.started)
    pending = asyncio.create_task(claim(http, worker="last", wait_s=2, host=asdict(make_host_report("home"))))
    try:
        await wait_until(lambda: any(w.worker == "last" for w in coordinator.claim_waiters), 2)
        assert not local.lease_free()
        ready = await http.post(f"/v1/batches?class={work_class}", content=batch_text(["now"]), headers=CLIENT)
        assert ready.status_code == 201, ready.text
        received = await pending
        at_claim = time.monotonic()
        assert received is not None and received["theory"] == "pkg:now"
        loop.stop_for_claim(None)
        elapsed = time.monotonic() - at_claim
        print(f"{work_class} claim to preparation stop took {elapsed * 1000:.1f} ms")
        assert elapsed < 0.1
        assert (await asyncio.to_thread(local.terminal, edit))["reason"] == "foreground"
        assert len(local.started.read_text().splitlines()) == 1
    finally:
        pending.cancel()
        await asyncio.gather(pending, return_exceptions=True)


async def save_repeat(
    http: httpx.AsyncClient, cache: FakeCache, *, pending: bool = False, host_id: str = "home",
) -> str:
    await submit_as(http, "seed", "repeat")
    source = await claim(http, worker=f"{host_id}-ordinary", host=asdict(make_host_report(host_id)))
    token = source["attempt_token"]
    if pending:
        record = result("seed", "failed", "proof", checkpoint_target="true", publication="pending")
    else:
        cache.keys.add(ac_key("seed"))
        record = result("seed", "built", checkpoint_target="true")
    assert (await complete(http, token, record)).is_success
    return token


@pytest.mark.parametrize(("priority_cap", "ready", "locked", "theory"), [
    pytest.param(128, True, False, "child", id="ahead-before-ready"),
    pytest.param(128, False, False, "child", id="ahead-with-only-held-check"),
    pytest.param(128, True, True, "ready", id="ahead-skip-locked"),
    pytest.param(1, True, False, "ready", id="priority-cap"),
])
async def test_a_held_check_does_not_hide_higher_priority_ahead_work(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
    priority_cap: int, ready: bool, locked: bool, theory: str,
) -> None:
    coordinator.settings.priority_cap = priority_cap
    coordinator.settings.claim_ranking_seconds = 3600
    await save_repeat(http, cache)
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    away = asdict(make_host_report("away"))
    await submit(http, ["parent", "child"], [("child", "parent")], priority=2, speculative_loading=1)
    parent = await claim(http, worker="parent", host=away)
    assert parent is not None and parent["theory"] == "pkg:parent"
    repeat = await submit_as(http, "edit", "repeat", priority=1)
    async with coordinator.engine.connect() as conn:
        ready_at = await conn.scalar(sa.select(records.action_ready).where(records.action_batch == repeat))
    assert ready_at is not None
    coordinator.clock = lambda: ready_at
    if ready:
        await submit(http, ["prime", "ready"])
    prime = await claim(http, worker="prime", host=away)
    if ready:
        assert prime is not None and prime["theory"] == "pkg:prime"
    else:
        assert prime is None

    async with coordinator.engine.begin() as conn:
        if locked:
            assert await conn.scalar(
                sa.select(records.action_key).where(records.action_key == input_key("child")).with_for_update()
            ) == input_key("child")
        picked = await claim(http, worker="ahead", host=away, ahead=True)
    assert picked is not None and picked["theory"] == f"pkg:{theory}"
    saver = await claim(http, worker="check", host={"id": "home"}, kind="check", host_workers=16)
    assert saver is not None and saver["batch_id"] == str(repeat)


async def test_a_leased_check_peer_does_not_hide_ahead_work(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(holds_module, "LOCALITY_HOLD_SECONDS", 30)
    await save_repeat(http, cache)
    coordinator.report_worker("home", "check", ["high", "standard"], kind="check", host_workers=16)
    coordinator.report_worker("home", "spare", ["high", "standard"], kind="check", host_workers=16)
    await submit(http, ["parent", "child"], [("child", "parent")], priority=2, speculative_loading=1)
    parent = await claim(http)
    assert parent is not None and parent["theory"] == "pkg:parent"
    first = await submit_as(http, "edit", "repeat", priority=4)
    peer = await submit_as(http, "edit", "repeat", priority=3)
    await submit(http, ["low"])
    granted = False

    async def take_first() -> None:
        saver = await coordinator.claim(["high", "standard"], "check", host_id="home", kind="check")
        assert saver is not None and saver.batch_id == first

    def after_ready_read(conn: sa.Connection, statement: sa.Executable, *_args: None) -> None:
        nonlocal granted
        if statement is sql.CLAIM_CANDIDATES and not granted:
            granted = True
            conn.connection.dbapi_connection.run_async(lambda _: take_first())

    with sql_listener(coordinator.engine.sync_engine, "after_execute", after_ready_read):
        picked = await coordinator.claim(["standard"], "ahead", host_id="away", ahead=True)
    assert granted
    assert picked is not None and picked.theory == "pkg:child"
    assert await coordinator.cancel(first) == "cancelled"
    saver = await coordinator.claim(["high", "standard"], "spare", host_id="home", kind="check")
    assert saver is not None and saver.batch_id == peer


async def test_the_first_claim_after_release_can_take_a_cached_check_peer(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    coordinator.settings.claim_ranking_seconds = 3600
    await save_repeat(http, cache)
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    coordinator.report_worker("home", "spare", ["standard"], kind="check", host_workers=16)
    first = await submit_as(http, "edit", "repeat", priority=2)
    peer = await submit_as(http, "edit", "repeat", priority=1)

    saver = await coordinator.claim(["standard"], "check", host_id="home", kind="check")
    assert saver is not None and saver.batch_id == first
    assert await coordinator.cancel(first) == "cancelled"
    picked = await coordinator.claim(["standard"], "spare", host_id="home", kind="check")
    assert picked is not None and picked.batch_id == peer


async def test_an_expired_check_hold_is_reconsidered_after_a_failed_build_lock(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    await save_repeat(http, cache)
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    now = coordinator.clock()
    coordinator.clock = lambda: now
    repeat = await submit_as(http, "edit", "repeat", priority=2)
    blocked = await submit(http, ["blocked"], priority=1, probe="false")
    after_hold = await database_now(coordinator.engine) + timedelta(seconds=1)
    expired = False

    def after_ready_lock(_conn: sa.Connection, statement: sa.Executable, *_args: None) -> None:
        nonlocal now, expired
        if statement is sql.CLAIM_ACTION and not expired:
            now = after_hold
            expired = True

    async with coordinator.engine.begin() as conn:
        assert await sql.lock_ready_action(conn, UUID(blocked), "standard", "build", []) is not None
        with sql_listener(coordinator.engine.sync_engine, "after_execute", after_ready_lock):
            picked = await coordinator.claim(["standard"], "cold", host_id="away")
    assert expired
    assert picked is not None and picked.batch_id == repeat


@pytest.mark.parametrize(("state", "outcome"), [
    ("draining", "target_down"), ("draining-full", "target_down"),
    ("quarantined", "target_down"), ("lapsed", "target_down"),
    ("no_check_worker", "no_check_worker"), ("old_report", "target_short"), ("low_memory", "target_short"),
    ("ordinary_short", "on_target"),
])
async def test_recheck_dispatch_uses_the_savers_current_state(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, state: str, outcome: str,
) -> None:
    since = datetime.now(UTC)
    await save_repeat(http, cache)
    coordinator.report_worker("away", "other-check", ["standard"], kind="check", host_workers=16)
    if state != "no_check_worker":
        coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    if state in ("draining", "draining-full"):
        if state == "draining-full":
            coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=1)
            await submit(http, ["fill"], probe="false")
            filling = await claim(http, worker="home-ordinary", host=asdict(make_host_report("home")))
            assert filling["theory"] == "pkg:fill"
        else:
            coordinator.report_worker("home", "home-ordinary", ["standard"], draining=True)
        response = await http.post("/v1/work/report", json={
            "tier": "standard", "worker": "check", "host": {"id": "home"}, "kind": "check",
            "host_workers": 1 if state == "draining-full" else 16, "draining": True, "idle": False,
        }, headers=WORKER)
        assert response.status_code == 204
    elif state == "quarantined":
        coordinator.report_host(make_host_report("home", disk_free=DISK_FLOOR - 1))
    elif state in ("old_report", "lapsed"):
        offset = timedelta(seconds=120 if state == "old_report" else 16)
        coordinator.clock = lambda: datetime.now(UTC) + offset
        if state == "old_report":
            coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    elif state == "low_memory":
        coordinator.report_host(make_host_report("home", mem_available=(6144 - 1) << 20))
    elif state == "ordinary_short":
        coordinator.report_host(make_host_report("home", memory_short=True, mem_available=18 << 30))
    await submit_as(http, "edit", "repeat")
    if state == "ordinary_short":
        picked = await claim(http, worker="check", host={"id": "home"}, kind="check", host_workers=16)
    else:
        picked = await claim(http, worker="away", host=asdict(make_host_report("away")))
    assert picked["theory"] == "pkg:repeat"
    observed = await coordinator.check_summary(since, datetime.now(UTC))
    assert observed.dispatch[outcome] == 1


async def test_check_grant_keeps_the_saver_used_for_admission(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    coordinator.settings.locality = False
    await submit_as(http, "new-seed", "repeat")
    saving = await claim(http, worker="new-ordinary", host=asdict(make_host_report("new-saver")))
    assert saving is not None
    await save_repeat(http, cache)
    coordinator.settings.locality = True
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    await submit_as(http, "edit", "repeat")
    moved = False

    async def finish_new_seed() -> None:
        cache.keys.add(ac_key("new-seed"))
        assert (await complete(
            http, saving["attempt_token"], result("new-seed", "built", checkpoint_target="true"),
        )).is_success

    def after_lease(conn: sa.Connection, statement: sa.Executable, *_args: None) -> None:
        nonlocal moved
        if isinstance(statement, sa.Update) and statement.table is records.actions and not moved:
            moved = True
            conn.connection.dbapi_connection.run_async(lambda _: finish_new_seed())

    with sql_listener(coordinator.engine.sync_engine, "after_execute", after_lease):
        picked = await claim(http, worker="check", host={"id": "home"}, kind="check", host_workers=16)
    assert moved and picked is not None
    async with coordinator.engine.connect() as conn:
        attempt = await conn.execute(
            sa.select(records.attempt_target, records.attempt_prior)
            .where(records.attempt_token == UUID(picked["attempt_token"]))
        )
        assert attempt.one() == ("home", "home")


async def test_check_worker_cannot_claim_other_work(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    await save_repeat(http, cache)
    await submit(http, ["parent", "ahead"], [("ahead", "parent")], speculative_loading="2", probe="false")
    assert (await claim(http))["theory"] == "pkg:parent"
    await submit(http, ["batch"], probe="false")
    await submit_as(http, "run", "run", action_class="run")
    await submit_as(http, "first", "first")
    await submit_as(http, "repeat-edit", "repeat")
    coordinator.report_host(make_host_report("away"))
    assert await claim(
        http, worker="away-check", host={"id": "away"}, kind="check", host_workers=16, ahead=True,
    ) is None


async def test_a_late_first_claim_uses_the_original_recheck_deadline(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    await save_repeat(http, cache)
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    batch = await submit_as(http, "edit", "repeat")
    async with coordinator.engine.connect() as conn:
        ready = await conn.scalar(sa.select(records.action_ready).where(records.action_batch == batch))
    away = asdict(make_host_report("away"))
    coordinator.clock = lambda: ready + timedelta(milliseconds=490)
    assert await claim(http, worker="away", host=away) is None
    coordinator.clock = lambda: ready + timedelta(milliseconds=500)
    claim_result = await claim(http, worker="away", host=away)
    assert claim_result is not None and claim_result["theory"] == "pkg:repeat"


@pytest.mark.parametrize("kind", ["ordinary", "check"])
@pytest.mark.parametrize(("drains", "quarantine"), [
    pytest.param(["completion"] * hosts_module.QUARANTINE_FAILURES, None, id="drain-before-heartbeat"),
    pytest.param(["none"] * hosts_module.QUARANTINE_FAILURES, "failures", id="ordinary-outage"),
    pytest.param(
        ["none"] * (hosts_module.QUARANTINE_FAILURES - 1) + ["completion", "heartbeat", "none"],
        "failures",
        id="preserve-streak",
    ),
])
async def test_unavailable_completions_count_toward_quarantine_only_while_not_draining(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
    kind: WorkerKind, drains: list[str], quarantine: str | None,
) -> None:
    host = asdict(make_host_report("home"))
    batch_id = ""
    for index, drain in enumerate(drains):
        name = "first" if index < 3 else "second"
        if kind == "check":
            # An unavailable result forgets the saver. Publish another checkpoint for the retry.
            seed_name = f"seed-{index}"
            seed_batch = await submit_text(http, batch_text([seed_name], theories={seed_name: name}),
                                           params={"priority": 10, "probe": "false"})
            seed = await claim(http, host=host)
            assert seed is not None and seed["batch_id"] == seed_batch
            await complete_built(http, cache, seed["attempt_token"], seed_name, checkpoint_target="true")
        if index in (0, 3):
            batch_id = await submit(http, [name], priority=index)
        claimed = await claim(http, host=host, kind=kind, host_workers=16 if kind == "check" else None)
        assert claimed is not None and claimed["batch_id"] == batch_id
        token = claimed["attempt_token"]
        if drain == "heartbeat":
            assert (await http.post(f"/v1/work/{token}/heartbeat", json={"draining": True}, headers=WORKER)).is_success
        record = result(name, "failed", "unavailable")
        assert (await complete(http, token, record, draining=drain == "completion")).is_success
        assert coordinator.hosts.quarantine("home", coordinator.clock, kind=kind) == (
            quarantine if index == len(drains) - 1 else None
        )


async def test_failure_quarantined_check_workers_probe_only_rechecks_on_their_saver(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    now = coordinator.clock()
    coordinator.clock = lambda: now
    await save_repeat(http, cache)
    bad = Result("unused", None, "failed", "internal", None, None, None)
    for _ in range(hosts_module.QUARANTINE_FAILURES):
        coordinator.hosts.record_result("home", uuid4(), bad, coordinator.clock, kind="check")
    await submit_as(http, "first", "fresh")
    await submit(http, ["batch-work"], probe="false")
    repeated = await submit_as(http, "edit", "repeat", priority=1)
    second = await submit_as(http, "another-edit", "repeat")
    check_fields = {"host": {"id": "home"}, "kind": "check", "host_workers": 16}

    assert await claim(http, worker="check-1", **check_fields) is None
    now += timedelta(seconds=hosts_module.PROBE_SECONDS)
    coordinator.report_host(make_host_report("home", disk_free=DISK_FLOOR - 1))
    assert await claim(http, worker="check-1", **check_fields) is None
    coordinator.report_host(make_host_report("home"))
    assert await claim(http, worker="check-1", **check_fields) is None
    coordinator.report_host(make_host_report("home", disk_free=DISK_FLOOR + 1))
    claims = await asyncio.gather(
        claim(http, worker="check-1", **check_fields), claim(http, worker="check-2", **check_fields),
    )
    granted = [picked for picked in claims if picked is not None]
    assert len(granted) == 1
    recovered = granted[0]
    assert recovered["batch_id"] == str(repeated)
    assert recovered["last_host"]
    assert coordinator.hosts.quarantine("home", coordinator.clock, kind="check") == "failures"
    for _ in range(hosts_module.QUARANTINE_FAILURES):
        coordinator.hosts.record_result("home", uuid4(), bad, coordinator.clock, kind="ordinary")
    assert (await complete(http, recovered["attempt_token"], result("edit", "failed", "proof"))).is_success
    assert coordinator.hosts.quarantine("home", coordinator.clock, kind="check") is None
    assert coordinator.hosts.quarantine("home", coordinator.clock) == "failures"
    next_check = await claim(http, worker="check-3", **check_fields)
    assert next_check is not None and next_check["batch_id"] == str(second)
    assert await claim(http, worker="check-4", **check_fields) is None


@pytest.mark.parametrize("quarantine", ["before_save", "during_upload", "disk"])
async def test_check_worker_upload_uses_its_own_failure_quarantine(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, quarantine: str,
) -> None:
    await save_repeat(http, cache)
    fields = {"host": {"id": "home"}, "kind": "check", "host_workers": 16}
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    await submit_as(http, "saving", "repeat")
    saving = await claim(http, worker="check", **fields)
    assert saving is not None

    def quarantine_ordinary_workers() -> None:
        failure = Result("unused", None, "failed", "internal", None, None, None)
        for _ in range(hosts_module.QUARANTINE_FAILURES):
            coordinator.hosts.record_result("home", uuid4(), failure, coordinator.clock, kind="ordinary")
        coordinator.report_host(make_host_report("home"))

    if quarantine == "before_save":
        quarantine_ordinary_workers()
    upload = saving["attempt_token"]
    assert (await complete(http, upload, result(
        "saving", "failed", "proof", checkpoint_target="true", publication="pending",
    ))).is_success
    if quarantine == "during_upload":
        quarantine_ordinary_workers()
    if quarantine == "disk":
        coordinator.report_host(make_host_report("home", disk_free=DISK_FLOOR - 1))
    batch = await submit_as(http, "edit", "repeat")
    async with coordinator.engine.connect() as conn:
        ready = await conn.scalar(sa.select(records.action_ready).where(records.action_batch == batch))
    coordinator.clock = lambda: ready + timedelta(seconds=1)
    away = asdict(make_host_report("away"))
    grant = await claim(http, worker="away", host=away)
    if quarantine != "disk":
        assert grant is None
        await published(http, upload)
        grant = await claim(http, worker="away", host=away)
    assert grant is not None and grant["theory"] == "pkg:repeat"


@pytest.mark.parametrize("fresh_kind", ["ordinary", "check"])
async def test_pending_check_upload_follows_check_worker_sightings(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, fresh_kind: str,
) -> None:
    now = coordinator.clock() - timedelta(seconds=hosts_module.HOST_REPORT_SECONDS - 1)
    coordinator.clock = lambda: now
    await save_repeat(http, cache)
    fields = {"host": {"id": "home"}, "kind": "check", "host_workers": 16}
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    await submit_as(http, "saving", "repeat")
    saving = await claim(http, worker="check", **fields)
    assert saving is not None
    now += timedelta(seconds=hosts_module.HOST_REPORT_SECONDS - 1)
    coordinator.report_host(make_host_report("home"))
    upload = saving["attempt_token"]
    assert (await complete(http, upload, result(
        "saving", "failed", "proof", checkpoint_target="true", publication="pending",
    ))).is_success

    if fresh_kind == "check":
        now += timedelta(seconds=2)
        coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    else:
        now += timedelta(seconds=hosts_module.HOST_REPORT_SECONDS + 1)
        coordinator.report_worker("home", "home-ordinary", ["standard"])
        coordinator.report_host(make_host_report("home"))
    status = await coordinator.queue()
    assert status.locality.pending_lost == (0 if fresh_kind == "check" else 1)

    await submit_as(http, "edit", "repeat")
    away = asdict(make_host_report("away"))
    grant = await claim(http, worker="away", host=away)
    if fresh_kind == "check":
        assert grant is None
        await published(http, upload)
        grant = await claim(http, worker="away", host=away)
    assert grant is not None and grant["theory"] == "pkg:repeat"


@pytest.mark.parametrize("next_worker", ["new-saver", "away"])
async def test_a_new_saver_gets_its_own_turnaround_hold(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, next_worker: str,
) -> None:
    new = asdict(make_host_report("new-saver", rank=2))
    coordinator.settings.locality = False
    await submit_as(http, "new-seed", "repeat")
    saving = await claim(http, worker="new-ordinary", host=new)
    assert saving is not None
    await save_repeat(http, cache)
    coordinator.settings.locality = True

    await submit(http, ["other-child"], probe="false")
    assert await claim(http, worker="home-ordinary", host=asdict(make_host_report("home"))) is not None
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=1)
    coordinator.report_worker("new-saver", "new-check", ["standard"], kind="check", host_workers=16)
    since = datetime.now(UTC)
    batch = await submit_as(http, "edit", "repeat")
    async with coordinator.engine.connect() as conn:
        ready = await conn.scalar(sa.select(records.action_ready).where(records.action_batch == batch))
    assert ready is not None
    away = asdict(make_host_report("away"))
    coordinator.clock = lambda: ready + timedelta(milliseconds=200)
    cache.keys.add(ac_key("new-seed"))
    assert (await complete(
        http, saving["attempt_token"], result("new-seed", "built", checkpoint_target="true"),
    )).is_success
    assert await claim(http, worker="away", host=away) is None

    if next_worker == "away":
        coordinator.clock = lambda: ready + timedelta(milliseconds=500)
        picked = await claim(http, worker="away", host=away)
    else:
        picked = await claim(http, worker="new-check", host={"id": "new-saver"}, kind="check", host_workers=16)
    assert picked["batch_id"] == str(batch)
    assert picked["last_host"] is (next_worker == "new-saver")
    summary = await coordinator.check_summary(since, datetime.now(UTC))
    outcome = "on_target" if next_worker == "new-saver" else "target_not_waiting"
    assert summary.dispatch[outcome] == 1


@pytest.mark.parametrize("interrupted", ["expired", "revoked"])
@pytest.mark.parametrize("held", [False, True])
async def test_on_saver_interruption_hits_only_within_the_hold(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, interrupted: str, held: bool,
) -> None:
    await save_repeat(http, cache)
    since = await database_now(coordinator.engine)
    batch = await submit_as(http, "edit", "repeat")
    picked = await claim(http, worker="home-ordinary", host=asdict(make_host_report("home")))
    assert picked["batch_id"] == str(batch) and picked["last_host"]

    if interrupted == "expired":
        coordinator.settings.max_attempts = 1
        await backdate_leases(coordinator.engine, "edit")
        await coordinator.expire_leases()
    else:
        assert (await http.post(f"/v1/batches/{batch}/cancel", headers=CLIENT)).is_success

    wait = timedelta(milliseconds=1000 if held else 100)
    await set_attempt_wait(coordinator.engine, picked["attempt_token"], wait)
    summary = await coordinator.check_summary(since, await database_now(coordinator.engine))
    assert summary.hits == int(not held)
    assert summary.misses == ({"no_result": 1} if held else {})


@pytest.mark.parametrize("release", ["failed", "give_back", "expired", "revoked"])
async def test_peer_release_starts_the_hold_before_its_wake_reaches_the_claiming_replica(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, release: str,
) -> None:
    await save_repeat(http, cache)
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    owner = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    await submit(http, ["same-input"], probe="false")
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            records.actions.update().where(records.action_key == input_key("same-input")).values(tier="high")
        )
    lease = await owner.claim(["high"], "peer", 0)
    assert lease is not None
    batch = await submit_as(http, "same-input", "repeat")
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            records.actions.update().where(records.action_batch == batch)
            .values(ready_at=datetime.now(UTC) - timedelta(seconds=2))
        )
    match release:
        case "failed":
            from remote_exec.formats import parse_result

            assert await owner.complete(lease.attempt_token, parse_result(result("same-input", "failed", "proof")))
        case "give_back":
            await owner.give_back(lease)
        case "expired":
            await backdate_leases(coordinator.engine, "same-input")
            await owner.expire_leases()
        case "revoked":
            assert await owner.cancel(lease.batch_id) == "cancelled"
    async with coordinator.engine.connect() as conn:
        released = await conn.scalar(sa.select(records.release_at).where(records.release_batch == lease.batch_id))
    coordinator.clock = lambda: released + timedelta(milliseconds=490)
    assert await claim(http, worker="away", host=asdict(make_host_report("away"))) is None
    coordinator.clock = lambda: released + timedelta(milliseconds=500)
    assert (await claim(http, worker="away", host=asdict(make_host_report("away"))))["batch_id"] == str(batch)


async def test_revoking_an_identical_build_wakes_the_parked_saver(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    from helpers import wait_until

    await save_repeat(http, cache)
    owner = await submit(http, ["same-input"], probe="false")
    lease = await claim(http, worker="owner", host=asdict(make_host_report("away")))
    assert lease["batch_id"] == owner
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    repeat = await submit_as(http, "same-input", "repeat")
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            records.actions.update().where(records.action_batch == repeat)
            .values(ready_at=coordinator.clock() - timedelta(seconds=2))
        )
    waiting = asyncio.create_task(
        claim(http, worker="check", host={"id": "home"}, kind="check", host_workers=16, wait_s=10)
    )
    try:
        await wait_until(lambda: any(w.worker == "check" for w in coordinator.claim_waiters), 2)
        previous = next(w for w in coordinator.claim_waiters if w.worker == "check")
        assert await coordinator.cancel(UUID(owner)) == "cancelled"
        assert previous.wake.done()
        lease = await asyncio.wait_for(asyncio.shield(waiting), timeout=1)
        assert lease["batch_id"] == str(repeat)
        assert lease["last_host"]
    finally:
        waiting.cancel()
        await asyncio.gather(waiting, return_exceptions=True)


async def test_a_release_between_candidate_selection_and_key_lock_refreshes_the_hold(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    await save_repeat(http, cache)
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    batch = await submit_as(http, "edit", "repeat")
    now = datetime.now(UTC)
    coordinator.clock = lambda: now
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            records.actions.update().where(records.action_batch == batch).values(ready_at=now - timedelta(seconds=2))
        )

    injected = False

    async def insert_release(_driver_connection: asyncpg.Connection) -> None:
        nonlocal injected
        async with coordinator.engine.begin() as conn:
            await records.release_keys(conn, [records.BuildRelease(uuid4(), input_key("edit"), spec("edit"))], now)
        injected = True

    def at_key_lock(conn, _cursor, _statement, _parameters, context, _executemany) -> None:
        if context.compiled.statement is sql.LOCK_KEY and not injected:
            conn.connection.dbapi_connection.run_async(insert_release)

    with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", at_key_lock):
        assert await claim(http, worker="away", host=asdict(make_host_report("away"))) is None
    assert injected
    picked = await claim(http, worker="check", host={"id": "home"}, kind="check", host_workers=16)
    assert picked["theory"] == "pkg:repeat" and picked["last_host"]


@pytest.mark.parametrize("path", ["push", "pull"])
@pytest.mark.parametrize("state", ["idle", "full", "busy", "short", "refused"])
async def test_released_check_placement(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, path: str, state: str,
) -> None:
    coordinator.settings.warm_workers = 4 if state == "refused" else 2
    prefer_burst = state in ("idle", "refused")
    warm = asdict(make_host_report("warm"))
    saver = "burst" if state == "refused" else "former-saver"
    await save_repeat(http, cache, host_id=saver)
    if state != "refused":
        coordinator.report_host(make_host_report(saver, disk_free=0))

    def add_burst(host: HostReport, *, base: int = 16) -> None:
        coordinator.report_host(host)
        coordinator.report_worker(host.id, f"{host.id}-ordinary", ["high", "standard"], idle=True)
        coordinator.report_worker(host.id, f"{host.id}-check", ["standard"], kind="check", host_workers=base)

    burst = make_host_report("burst", rank=1, memory_short=state == "short")
    add_burst(burst, base=1 if state == "full" else 16)
    target = burst
    if state in ("full", "busy"):
        await submit(http, ["fill"], probe="false")
        assert await claim(http, worker="burst-ordinary", host=asdict(burst), tier="high", also_claim=["standard"])
        coordinator.report_worker("burst", "spare-ordinary", ["high", "standard"], draining=state == "busy")
    refusal_token = None
    if state == "refused":
        target = make_host_report("alternate", rank=2)
        add_burst(target)
        batch = await submit_as(http, "edit", "repeat")
        leased = await claim(http, worker="burst-check", host=asdict(burst), kind="check", host_workers=16)
        assert leased is not None and leased["batch_id"] == str(batch)
        refusal_token = leased["attempt_token"]

    tasks = []
    try:
        warm_task = None
        warm_waiter = None
        if path == "push" or prefer_burst:
            warm_task = asyncio.create_task(claim(http, worker="warm-ordinary", host=warm, wait_s=10))
            tasks.append(warm_task)
            await wait_until(lambda: any(w.worker == "warm-ordinary" for w in coordinator.claim_waiters), 2)
            warm_waiter = next(w for w in coordinator.claim_waiters if w.worker == "warm-ordinary")
        else:
            coordinator.report_worker("warm", "warm-ordinary", ["standard"], idle=True)
        target_task = None
        if path == "push" and state in ("idle", "short", "refused"):
            for candidate in (burst, target) if state == "refused" else (target,):
                worker = f"{candidate.id}-ordinary"
                target_task = asyncio.create_task(claim(
                    http, worker=worker, host=asdict(candidate), tier="high", also_claim=["standard"], wait_s=10,
                ))
                tasks.append(target_task)
                await wait_until(lambda: any(w.worker == worker for w in coordinator.claim_waiters), 2)

        now = coordinator.clock()
        coordinator.clock = lambda: now
        if refusal_token is None:
            batch = await submit_as(http, "edit", "repeat")
        else:
            assert (await complete(
                http, refusal_token, result("edit", "failed", "memory_refused"),
            )).is_success

        if prefer_burst:
            assert warm_waiter is not None and not warm_waiter.wake.done()
        if path == "push" and state in ("short", "refused"):
            assert any(w.worker == "burst-ordinary" for w in coordinator.claim_waiters)
        if path == "pull":
            if state == "busy":
                # A new standard-capable burst poll would add an idle worker to the host.
                assert await claim(http, "high", "burst-high-only", host=asdict(burst)) is None
            elif state in ("full", "refused"):
                assert await claim(
                    http, "high", "burst-poll", host=asdict(burst), also_claim=["standard"],
                ) is None
            if prefer_burst:
                picked = await claim(
                    http, "high", f"{target.id}-ordinary", host=asdict(target), also_claim=["standard"],
                )
            else:
                # A kept memory-short host could take ordinary fallback if it polled first.
                picked = await claim(http, worker="warm-ordinary", host=warm)
        else:
            selected_task = target_task if prefer_burst else warm_task
            assert selected_task is not None
            picked = await asyncio.wait_for(asyncio.shield(selected_task), 1)
        assert picked is not None and picked["batch_id"] == str(batch)
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)


@pytest.mark.parametrize("path", ["push", "pull"])
@pytest.mark.parametrize(
    "state",
    [
        "busy", "warm", "full", "short", "tail", "refused", "expired",
        "check_reading", "check_reading_ordinary", "stale", "quarantined", "no_idle",
    ],
)
async def test_ordinary_repeat_saver_routing(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    cache: FakeCache,
    path: str,
    state: str,
) -> None:
    burst = state in {"busy", "tail", "expired"}
    home = make_host_report("home", rank=2 if burst else 0)
    home_tiers = ["high", "standard"] if burst else ["standard"]
    away_burst = state in {"busy", "expired"}
    away = make_host_report("away", rank=1 if away_burst else 0)
    coordinator.settings.warm_workers = 1 if state == "tail" else 4
    now = coordinator.clock()
    coordinator.clock = lambda: now
    if state in {"check_reading", "check_reading_ordinary", "stale"}:
        now -= timedelta(seconds=120)
        await save_repeat(http, cache)
        now += timedelta(seconds=120)
    else:
        await save_repeat(http, cache)
        coordinator.report_host(home)
    coordinator.report_worker(home.id, "home-ordinary", home_tiers, idle=True)
    coordinator.report_host(away)
    if state not in {"warm", "tail"}:
        coordinator.report_worker(
            home.id, "home-check", ["standard"], kind="check", host_workers=1 if state == "full" else 16,
        )
    if away_burst or state in {"warm", "tail"}:
        coordinator.report_worker(away.id, "away-check", ["standard"], kind="check", host_workers=16)
    if state == "full":
        await submit(http, ["fill"], probe="false")
        assert await claim(http, worker="filling-ordinary", host=asdict(home))
    elif state in {"busy", "expired"}:
        await submit_as(http, "seed-busy", "busy")
        seed = await claim(http, worker="home-ordinary", host=asdict(home))
        assert seed is not None
        await complete_built(http, cache, seed["attempt_token"], "seed-busy", checkpoint_target="true")
        coordinator.report_worker(home.id, "home-ordinary", home_tiers, idle=True)
        await submit_as(http, "edit-busy", "busy")
        assert await claim(http, worker="home-check", host=asdict(home), kind="check", host_workers=16)
    elif state == "short":
        coordinator.report_host(replace(home, memory_short=True))
        now += timedelta(milliseconds=1)
        coordinator.report_worker(
            home.id, "home-check", ["standard"], kind="check", draining=True, host_report=home,
        )
    elif state == "no_idle":
        coordinator.report_worker(home.id, "home-ordinary", home_tiers, draining=True)
        coordinator.report_worker(home.id, "home-check", ["standard"], kind="check", draining=True)
    elif state == "quarantined":
        coordinator.report_host(replace(home, disk_free=0))
    elif state in {"check_reading", "check_reading_ordinary"}:
        coordinator.report_worker(
            home.id, "home-check", ["standard"], kind="check", host_report=home,
            draining=state == "check_reading_ordinary",
        )

    async def poll(host: HostReport, *, wait_s: int = 0) -> dict[str, Any] | None:
        is_burst = (host.id == home.id and burst) or (host.id == away.id and away_burst)
        return await claim(
            http,
            "high" if is_burst else "standard",
            f"{host.id}-ordinary",
            host={"id": host.id},
            also_claim=["standard"] if is_burst else [],
            wait_s=wait_s,
        )

    held = state in {"busy", "warm", "expired", "check_reading", "check_reading_ordinary"}
    winner = home if held and state != "expired" else away
    # A free check worker takes this case; its only fresh memory report is its own.
    winning_check = state == "check_reading"

    since = await database_now(coordinator.engine)
    if state == "refused":
        batch = await submit_as(http, "edit", "repeat")
        lease = await claim(http, worker="home-check", host=asdict(home), kind="check", host_workers=16)
        assert lease is not None and lease["batch_id"] == str(batch)
        coordinator.report_worker(home.id, "home-check", ["standard"], kind="check", draining=True)

    pending: list[asyncio.Task[dict[str, Any] | None]] = []
    try:
        if path == "push":
            for host in (away, home) if state in {"busy", "check_reading", "tail"} else (away,):
                if host == home and winning_check:
                    waiter = asyncio.create_task(claim(
                        http, worker="home-check", host={"id": home.id}, kind="check", host_workers=16, wait_s=10,
                    ))
                    worker = "home-check"
                else:
                    waiter = asyncio.create_task(poll(host, wait_s=10))
                    worker = f"{host.id}-ordinary"
                pending.append(waiter)
                await wait_until(lambda: any(w.worker == worker for w in coordinator.claim_waiters), 2)
        else:
            coordinator.report_worker(away.id, "away-ordinary", ["high", "standard"] if away_burst else ["standard"])

        if state == "refused":
            refused = await complete(
                http, lease["attempt_token"], result("edit", "failed", "memory_refused"), draining=True,
            )
            assert refused.is_success
        else:
            batch = await submit_as(http, "edit", "repeat")

        if state == "check_reading_ordinary":
            assert coordinator.check_routes[batch, input_key("edit")].ordinary_bypass(home.id)

        if state == "expired":
            if path == "pull":
                assert await poll(away) is None
            else:
                assert any(w.worker == "away-ordinary" for w in coordinator.claim_waiters)
            async with coordinator.engine.connect() as conn:
                ready = await conn.scalar(sa.select(records.action_ready).where(records.action_batch == batch))
            assert ready is not None
            now = ready + timedelta(milliseconds=500)
            if path == "push":
                coordinator.report_worker(home.id, "home-ordinary", home_tiers)

        if path == "push":
            if state in {"warm", "check_reading_ordinary"}:
                assert any(w.worker == "away-ordinary" for w in coordinator.claim_waiters)
                picked = await poll(home)
            else:
                picked = await asyncio.wait_for(asyncio.shield(pending[int(winner == home)]), 1)
        else:
            if winner == home:
                assert await poll(away) is None
            picked = (
                await claim(http, worker="home-check", host={"id": home.id}, kind="check", host_workers=16)
                if winning_check else await poll(winner)
            )
        assert picked is not None and picked["batch_id"] == str(batch)
        summary = await coordinator.check_summary(since, await database_now(coordinator.engine))
        dispatch = {
            "busy": "on_target",
            "warm": "on_target",
            "check_reading": "on_target",
            "check_reading_ordinary": "on_target",
            "expired": "target_not_waiting",
            "full": "target_full",
            "short": "target_down",
            "stale": "target_short",
            "tail": "no_check_worker",
            "refused": "memory_refused",
            "quarantined": "target_down",
            "no_idle": "target_down",
        }
        assert summary.dispatch == {dispatch[state]: 1}
    finally:
        for waiter in pending:
            waiter.cancel()
        await asyncio.gather(*pending, return_exceptions=True)


async def test_cancelled_repeat_never_regains_a_hold_from_an_in_flight_ranking(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    coordinator.settings.warm_workers = 4
    await save_repeat(http, cache)
    now = coordinator.clock()
    coordinator.clock = lambda: now
    coordinator.report_worker("home", "home-ordinary", ["standard"], idle=True)
    coordinator.report_worker("away", "away-check", ["standard"], kind="check", host_workers=16)
    batch = await submit_as(http, "edit", "repeat")
    key = batch, input_key("edit")
    assert coordinator.check_routes[key].ordinary_bypass("home")
    coordinator.rankings.clear()
    read, resume = asyncio.Event(), asyncio.Event()

    async def after_read(_connection: asyncpg.Connection) -> None:
        read.set()
        await resume.wait()

    def pause_ranking(conn, _cursor, _statement, _parameters, context, _executemany) -> None:
        if not read.is_set() and context.compiled.statement is sql.CLAIM_CANDIDATES:
            conn.connection.dbapi_connection.run_async(after_read)

    with sql_listener(coordinator.engine.sync_engine, "after_cursor_execute", pause_ranking):
        async with asyncio.timeout(5), asyncio.TaskGroup() as group:
            pulling = group.create_task(claim(http, worker="away", host=asdict(make_host_report("away"))))
            try:
                await read.wait()
                assert await coordinator.cancel(batch) == "cancelled"
                assert key not in coordinator.holds.check_keys()
            finally:
                resume.set()
            assert await pulling is None
    assert key not in coordinator.holds.check_keys()


async def _repeat_with_a_live_peer(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
    *,
    burst_fallback: bool = False,
) -> tuple[UUID, UUID, datetime]:
    coordinator.settings.warm_workers = 4
    await save_repeat(http, cache)
    coordinator.report_worker("home", "home-ordinary", ["standard"], idle=True)
    if burst_fallback:
        coordinator.report_host(make_host_report("away", rank=1))
        coordinator.report_worker("away", "away-ordinary", ["high", "standard"])
    coordinator.report_worker("away", "away-check", ["standard"], kind="check", host_workers=16)
    peer = UUID(await submit(http, ["edit"], probe="false"))
    async with coordinator.engine.begin() as conn:
        await conn.execute(records.actions.update().where(records.action_batch == peer).values(tier="high"))
    blocking = await coordinator.claim(["high"], "blocking-peer")
    assert blocking is not None and blocking.batch_id == peer
    now = coordinator.clock()
    coordinator.clock = lambda: now
    batch = await submit_as(http, "edit", "repeat", priority=2)
    key = batch, input_key("edit")
    first_ready = coordinator.holds.checks[key].at
    assert first_ready is not None and coordinator.check_routes[key].ordinary_bypass("home")
    return batch, peer, first_ready


async def _expire_repeat_peer(coordinator: Coordinator, peer: UUID, first_ready: datetime) -> None:
    expiry = first_ready + timedelta(microseconds=1)
    async with coordinator.engine.begin() as conn:
        await conn.execute(records.leases.update().where(records.lease_batch == peer).values(expires_at=expiry))
    coordinator.clock = lambda: expiry


async def test_pull_of_a_repeat_newly_unblocked_by_expiry_uses_fleet_routing(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    batch, peer, first_ready = await _repeat_with_a_live_peer(http, coordinator, cache)
    await _expire_repeat_peer(coordinator, peer, first_ready)
    picked = await claim(http, worker="away", host=asdict(make_host_report("away")))
    assert picked is not None and picked["batch_id"] == str(batch)


async def test_count_wakes_an_away_worker_when_the_published_repeat_is_unblocked(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    batch, peer, first_ready = await _repeat_with_a_live_peer(http, coordinator, cache)
    away = asyncio.create_task(claim(http, worker="away", host=asdict(make_host_report("away")), wait_s=10))
    try:
        await wait_until(lambda: any(w.worker == "away" for w in coordinator.claim_waiters), 2)
        waiter = next(w for w in coordinator.claim_waiters if w.worker == "away")
        await _expire_repeat_peer(coordinator, peer, first_ready)
        assert coordinator.holds.checks[batch, input_key("edit")].at == first_ready
        await coordinator.queue()
        assert waiter.wake.done()
        picked = await asyncio.wait_for(away, 1)
        assert picked is not None and picked["batch_id"] == str(batch)
        assert coordinator.claimable["standard"] == coordinator.ready_builds == 0
        await coordinator.queue()
        assert coordinator.claimable["standard"] == coordinator.ready_builds == 0
    finally:
        away.cancel()
        await asyncio.gather(away, return_exceptions=True)


@pytest.mark.parametrize("shrinks", [True, False], ids=["shrinks", "unchanged"])
async def test_count_refreshes_an_ordinary_saver_hold_after_installing_the_packing_line(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, shrinks: bool,
) -> None:
    coordinator.settings.warm_workers = 1
    await save_repeat(http, cache)
    now = coordinator.clock()
    coordinator.clock = lambda: now
    coordinator.report_host(make_host_report("home", rank=1))
    coordinator.report_worker("home", "home-ordinary", ["high", "standard"], idle=True)
    coordinator.report_worker("warm", "warm-check", ["standard"], kind="check", host_workers=16, draining=True)
    other = UUID(await submit(http, ["one", "two"], probe="false"))
    async with coordinator.engine.begin() as conn:
        await conn.execute(records.actions.update().where(records.action_batch == other).values(tier="high"))
    await coordinator.queue()
    assert coordinator.ready_builds == 2
    if shrinks:
        assert await coordinator.cancel(other) == "cancelled"
        assert coordinator.ready_builds == 2

    warm = asyncio.create_task(claim(http, worker="warm", host=asdict(make_host_report("warm")), wait_s=10))
    try:
        await wait_until(lambda: any(w.worker == "warm" for w in coordinator.claim_waiters), 2)
        waiter = next(w for w in coordinator.claim_waiters if w.worker == "warm")
        batch = await submit_as(http, "edit", "repeat")
        key = batch, input_key("edit")
        route = coordinator.check_routes[key]
        assert route.ordinary_bypass("home")
        assert route.until is not None and route.until > now
        coordinator.check_timers[key].cancel()
        assert not waiter.wake.done()

        await coordinator.queue()
        if shrinks:
            assert coordinator.ready_builds == 0
            assert waiter.wake.done()
            wake = waiter.wake.result()
            assert wake is not None and wake.check is not None and wake.check.key == key
            picked = await asyncio.wait_for(warm, 1)
            assert picked is not None and picked["batch_id"] == str(batch)
            assert coordinator.ready_builds == coordinator.claimable["standard"] == 0
            await coordinator.queue()
            assert coordinator.ready_builds == coordinator.claimable["standard"] == 0
        else:
            assert coordinator.ready_builds == 2
            assert coordinator.check_routes[key] == route
            assert not waiter.wake.done()
    finally:
        warm.cancel()
        await asyncio.gather(warm, return_exceptions=True)


@pytest.mark.parametrize("snapshot", ["before_cursor_execute", "after_cursor_execute"])
async def test_count_settles_an_unblocked_repeat_granted_during_its_read(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, snapshot: str,
) -> None:
    batch, peer, first_ready = await _repeat_with_a_live_peer(http, coordinator, cache)
    await submit(http, ["other"], probe="false")
    await _expire_repeat_peer(coordinator, peer, first_ready)

    async def grant(_connection: asyncpg.Connection) -> None:
        picked = await claim(http, worker="away", host=asdict(make_host_report("away")))
        assert picked is not None and picked["batch_id"] == str(batch)

    def count_boundary(conn, _cursor, _statement, _parameters, context, _executemany) -> None:
        if context.compiled.statement is sql.COUNT_UNFINISHED:
            conn.connection.dbapi_connection.run_async(grant)

    with sql_listener(coordinator.engine.sync_engine, snapshot, count_boundary):
        counts = (await coordinator.queue()).counts
    assert counts.ready_standard == (1 if snapshot == "before_cursor_execute" else 2)
    assert coordinator.claimable["standard"] == coordinator.ready_builds == 1
    await coordinator.queue()
    assert coordinator.claimable["standard"] == coordinator.ready_builds == 1


@pytest.mark.parametrize("count", ["queue", "scale"])
async def test_count_keeps_an_unblocked_repeat_out_of_the_fleet_when_a_burst_host_is_preferred(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, count: str,
) -> None:
    batch, peer, first_ready = await _repeat_with_a_live_peer(http, coordinator, cache, burst_fallback=True)
    await _expire_repeat_peer(coordinator, peer, first_ready)
    if count == "queue":
        await coordinator.queue()
    else:
        await coordinator.scale()
    assert coordinator.claimable["standard"] == coordinator.ready_builds == 0
    picked = await claim(
        http, "high", "away-ordinary", host={"id": "away", "rank": 1}, also_claim=["standard"],
    )
    assert picked is not None and picked["batch_id"] == str(batch)
    assert coordinator.claimable["standard"] == coordinator.ready_builds == 0
    await coordinator.queue()
    assert coordinator.claimable["standard"] == coordinator.ready_builds == 0


async def test_ordinary_saver_holds_do_not_keep_a_burst_tail(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    coordinator.settings.warm_workers = 1
    await save_repeat(http, cache)
    now = coordinator.clock()
    coordinator.clock = lambda: now
    coordinator.report_worker("home", "home-ordinary", ["standard"], idle=True)
    coordinator.report_host(make_host_report("tail", rank=1))
    coordinator.report_worker("tail", "tail-ordinary", ["high", "standard"])
    coordinator.report_worker("tail", "tail-check", ["standard"], kind="check", host_workers=16)
    first = await submit_as(http, "first-edit", "repeat", priority=2)
    second = await submit_as(http, "second-edit", "repeat")
    for batch, action in ((first, "first-edit"), (second, "second-edit")):
        assert coordinator.check_routes[batch, input_key(action)].ordinary_bypass("home")

    await coordinator.queue()
    assert coordinator.claimable["standard"] == coordinator.ready_builds == 0
    assert coordinator._defers("standard", coordinator._waiter_rank(["high", "standard"], "tail", 1), ahead_only=False)
    assert await coordinator.cancel(second) == "cancelled"
    await coordinator.queue()
    picked = await coordinator.claim(["standard"], "home-ordinary", host_id="home")
    assert picked is not None and picked.batch_id == first
    assert coordinator.claimable["standard"] == coordinator.ready_builds == 0
    await coordinator.queue()
    assert coordinator.claimable["standard"] == coordinator.ready_builds == 0


@pytest.mark.parametrize("hint_only", [False, True])
async def test_an_ordinary_saver_claim_rechecks_its_hold_after_the_action_lock(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, hint_only: bool,
) -> None:
    await save_repeat(http, cache)
    coordinator.report_worker("home", "home-ordinary", ["standard"], idle=True)
    coordinator.report_worker("away", "away-check", ["standard"], kind="check", host_workers=16)
    batch = await submit_as(http, "edit", "repeat")
    key = batch, input_key("edit")
    now = coordinator.holds.checks[key].at
    assert now is not None and coordinator.check_routes[key].ordinary_bypass("home")
    coordinator.clock = lambda: now
    coordinator.settings.run_slots = 0
    expired = False

    def after_lock(_conn: sa.Connection, statement: sa.Executable, *_args: None) -> None:
        nonlocal expired, now
        if statement is sql.CLAIM_ACTION and not expired:
            assert now is not None
            now += timedelta(milliseconds=500)
            expired = True

    with sql_listener(coordinator.engine.sync_engine, "after_execute", after_lock):
        picked, _ = await coordinator._claim(["standard"], coordinator_module.ClaimCtx(
            "home-ordinary", host_id="home", worker_tiers=["standard"],
            hint_only=frozenset({"standard"}) if hint_only else frozenset(),
        ))
    assert expired
    if hint_only:
        assert picked is None
        picked = await coordinator.claim(["standard"], "home-ordinary", host_id="home")
    assert picked is not None and picked.batch_id == batch


async def test_publishing_an_ordinary_hold_repolls_an_in_flight_saver_claim(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, monkeypatch: pytest.MonkeyPatch,
) -> None:
    await save_repeat(http, cache)
    now = coordinator.clock()
    coordinator.clock = lambda: now
    coordinator.report_worker("home", "home-ordinary", ["standard"], idle=True)
    coordinator.report_worker("away", "away-check", ["standard"], kind="check", host_workers=16)
    coordinator.settings.run_slots = 0
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    before_park, resume = asyncio.Event(), asyncio.Event()
    polls = 0

    async def disconnected() -> bool:
        nonlocal polls
        polls += 1
        if polls == 2:
            before_park.set()
            await resume.wait()
        return False

    async with asyncio.timeout(5), asyncio.TaskGroup() as group:
        waiting = group.create_task(coordinator.claim(
            ["standard"], "home-ordinary", 30, disconnected=disconnected, host_id="home",
        ))
        await before_park.wait()
        assert not coordinator.claim_waiters
        batch = await submit_as(http, "edit", "repeat")
        assert coordinator.check_routes[batch, input_key("edit")].ordinary_bypass("home")
        resume.set()
        picked = await waiting
        assert picked is not None and picked.batch_id == batch


@pytest.mark.parametrize("full", [None, "ordinary", "finishing", "check"])
@pytest.mark.parametrize("check_quarantined", [False, True])
async def test_first_check_prefers_the_first_half_of_kept_hosts(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, full: str | None, check_quarantined: bool,
) -> None:
    now = coordinator.clock()
    coordinator.clock = lambda: now
    home = asdict(make_host_report("home"))
    away = asdict(make_host_report("away", rank=1))
    for host in (home, away):
        coordinator.report_host(HostReport(**host))
        coordinator.report_worker(host["id"], "ordinary", ["high", "standard"])
        coordinator.report_worker(host["id"], "check", ["standard"], kind="check", host_workers=1)
    if full != "check":
        await submit(http, ["batch"], probe="false")
    if full in ("ordinary", "finishing"):
        running = await claim(http, worker="ordinary", host=home, tier="high", also_claim=["standard"])
        assert running["theory"] == "pkg:batch"
        if full == "finishing":
            assert (await complete(http, running["attempt_token"], result("batch", "failed", "proof"))).is_success
    elif full == "check":
        await save_repeat(http, cache)
        coordinator.report_worker("home", "home-ordinary", ["standard"], idle=True)
        await submit_as(http, "edit", "repeat")
        running = await claim(http, worker="check", host={"id": "home"}, kind="check", host_workers=1)
        assert running["theory"] == "pkg:repeat"
    else:
        coordinator.report_worker("home", "ordinary-2", ["high", "standard"])
    if check_quarantined:
        bad = Result("unused", None, "failed", "internal", None, None, None)
        for _ in range(hosts_module.QUARANTINE_FAILURES):
            coordinator.hosts.record_result("home", uuid4(), bad, coordinator.clock, kind="check")
        assert coordinator.hosts.saver_unavailable("home", "standard", coordinator.clock()) == "target_down"
    await submit_as(http, "check", "first")
    picked = await claim(http, worker="ordinary", host=away if full else home, tier="high", also_claim=["standard"])
    assert picked is not None and picked["theory"] == "pkg:first"


@pytest.mark.parametrize("check_free", [False, True])
async def test_check_placement_scans_kept_hosts_once_per_tier_while_holds_are_live(
    coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, check_free: bool,
) -> None:
    now = coordinator.clock()
    coordinator.clock = lambda: now
    coordinator.report_host(make_host_report("burst"))
    coordinator.report_worker("burst", "ordinary", ["high", "standard"])
    coordinator.report_worker(
        "burst", "check", ["high", "standard"], kind="check", host_workers=16, draining=not check_free,
    )
    packing_capacity = coordinator._packing_capacity
    scans: list[str] = []
    coordinator.locality_index.remember_saver("burst", "pkg:repeat")

    def counted(host: str, packing: coordinator_module._HostPacking) -> coordinator_module._HostCapacity | None:
        scans.append(packing.tier)
        return packing_capacity(host, packing)

    monkeypatch.setattr(coordinator, "_packing_capacity", counted)
    for tier in ("high", "standard"):
        for n in range(3):
            theory = "pkg:first" if n == 2 and not check_free else "pkg:repeat"
            check = coordinator_module.ReadyCheck(uuid4(), tier, str(n), theory, now)
            coordinator.holds.checks[check.key] = check

    assert coordinator._held_for(["high", "standard"], "burst") == (
        set() if check_free else {"high", "standard"}
    )
    assert scans == ([] if check_free else ["high", "standard"])
    scans.clear()

    coordinator.clock = lambda: now + timedelta(milliseconds=500)
    assert not coordinator._held_for(["high", "standard"], "burst")
    assert not scans


async def test_releasing_ordinary_saver_holds_scans_packing_once(
    coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch,
) -> None:
    now = coordinator.clock()
    coordinator.clock = lambda: now
    coordinator.settings.warm_workers = 4
    home = make_host_report("home")
    coordinator.report_host(home)
    coordinator.report_worker("home", "saver", ["standard"])
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16, draining=True)
    coordinator.locality_index.remember_saver("home", "pkg:repeat")
    waiters = []
    for i in range(3):
        worker = f"waiter-{i}"
        coordinator.report_worker("away", worker, ["standard"])
        waiters.append(coordinator_module.ClaimWaiter(
            ["standard"], coordinator_module._claim_rank(["standard"], "away"), asyncio.get_running_loop().create_future(),
            False, worker, "ordinary",
        ))
        check = coordinator_module.ReadyCheck(uuid4(), "standard", str(i), "pkg:repeat", now)
        coordinator._wake_check(check)
        assert coordinator.check_routes[check.key].ordinary_bypass("home")
    coordinator.claim_waiters.extend(waiters)

    packing_capacity = coordinator._packing_capacity
    scans: list[str] = []

    def counted(host: str, packing: coordinator_module._HostPacking) -> coordinator_module._HostCapacity | None:
        if host == "home":
            scans.append(packing.tier)
        return packing_capacity(host, packing)

    monkeypatch.setattr(coordinator, "_packing_capacity", counted)
    coordinator.report_host(replace(home, memory_short=True))
    assert all(waiter.wake.done() for waiter in waiters)
    assert scans == ["standard"]


@pytest.mark.parametrize("seconds", [0.3, 8.0])
async def test_pending_upload_extends_a_check_hold_and_records_the_wait(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, seconds: float,
) -> None:
    since = coordinator.clock()
    token = await save_repeat(http, cache, pending=True)
    now = coordinator.clock()
    coordinator.clock = lambda: now
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    batch_id = await submit_as(http, "edit", "repeat")
    async with coordinator.engine.connect() as conn:
        ready_at = await conn.scalar(sa.select(records.action_ready).where(records.action_batch == batch_id))
    assert ready_at is not None
    now = ready_at + timedelta(seconds=seconds)
    away_host = asdict(make_host_report("away"))
    away = asyncio.create_task(claim(http, worker="away", host=away_host, wait_s=10))
    try:
        await wait_until(lambda: away.done() or bool(coordinator.claim_waiters), timeout=5)
        assert not away.done()
        hold_seconds = 0.5
        if seconds < hold_seconds:
            await published(http, token)
            assert await claim(http, worker="away-probe", host=away_host) is None
            assert not away.done()
            now = ready_at + timedelta(seconds=hold_seconds)
            lease = await away
            expected_miss = "target_not_waiting"
        else:
            lease = await claim(http, worker="check", host={"id": "home"}, kind="check", host_workers=16)
            assert lease is not None and lease["last_host"]
            await published(http, token)
            expected_miss = "held"
        assert lease is not None and lease["theory"] == "pkg:repeat"
        cache.keys.add(ac_key("edit"))
        assert (await complete(http, lease["attempt_token"], result("edit", "built"))).is_success
        status = await coordinator.queue()
        assert status.locality.pending_held == 1
        assert status.locality.pending_held_ms_total >= int(seconds * 1000)
        await set_attempt_wait(coordinator.engine, lease["attempt_token"], now - ready_at)
        summary = await coordinator.check_summary(since, datetime.now(UTC))
        assert summary.misses == {expected_miss: 1}
    finally:
        away.cancel()
        await asyncio.gather(away, return_exceptions=True)


async def test_an_upload_can_hold_a_recheck_released_for_room(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    since = coordinator.clock()
    await save_repeat(http, cache)
    home = asdict(make_host_report("home"))
    away = asdict(make_host_report("away"))
    await submit_as(http, "upload-source", "repeat")
    source = await claim(http, worker="home-ordinary", host=home)
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=1)
    await submit_as(http, "edit", "repeat")
    (route,) = coordinator.check_routes.values()
    assert route.released == "target_full"

    record = result("upload-source", "failed", "proof", checkpoint_target="true", publication="pending")
    token = source["attempt_token"]
    assert (await complete(http, token, record)).is_success
    assert await claim(http, worker="away", host=away) is None

    await published(http, token)
    edit = await claim(http, worker="away", host=away)
    assert edit["theory"] == "pkg:repeat"
    assert (await coordinator.queue()).locality.pending_held == 1
    assert (await coordinator.check_summary(since, coordinator.clock())).dispatch["target_full"] == 1


@pytest.mark.parametrize("poll", ["deferred", "parked", "lost_wake", "lost_upload", "turnaround"])
async def test_tail_saver_can_take_only_the_check_held_for_its_upload(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, poll: str,
) -> None:
    tiers = ["high", "standard"]
    home = asdict(make_host_report("home", rank=2))
    coordinator.settings.warm_workers = 0
    upload = await save_repeat(http, cache, pending=poll != "turnaround")
    now = coordinator.clock()
    coordinator.clock = lambda: now
    coordinator.report_worker("home", "check", tiers, kind="check", host_workers=16)
    if poll in ("deferred", "parked", "lost_upload"):
        await submit_as(http, "seed-busy", "busy")
        seed = await claim(http, worker="home-ordinary", host=home)
        cache.keys.add(ac_key("seed-busy"))
        assert (await complete(http, seed["attempt_token"], result(
            "seed-busy", "built", checkpoint_target="true",
        ))).is_success
        await submit_as(http, "busy", "busy")
        assert await claim(http, worker="check", host={"id": "home"}, kind="check", host_workers=16) is not None
    coordinator.report_host(make_host_report("kept", rank=1))
    for index in range(4):
        coordinator.report_worker("kept", f"kept-{index}", tiers)
    coordinator.report_host(make_host_report("home", rank=2))
    coordinator.report_worker("home", "home-ordinary", tiers)
    await submit_as(http, "decoy", "decoy", priority=10)
    assert await claim(http, "high", worker="tail", also_claim=["standard"], host=home) is None

    if poll in ("deferred", "lost_upload", "turnaround"):
        edit = await submit_as(http, "edit", "repeat")
        if poll == "lost_upload":
            expired = False

            async def finish_upload(_driver_connection: asyncpg.Connection) -> None:
                nonlocal expired
                await published(http, upload)
                expired = True

            def at_key_lock(conn, _cursor, _statement, _parameters, context, _executemany) -> None:
                if context.compiled.statement is sql.LOCK_KEY and not expired:
                    conn.connection.dbapi_connection.run_async(finish_upload)

            with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", at_key_lock):
                assert await claim(http, "high", worker="tail", also_claim=["standard"], host=home) is None
            assert expired
            return
        picked = await claim(http, "high", worker="tail", also_claim=["standard"], host=home)
        if poll == "turnaround":
            assert picked is None
        else:
            assert picked is not None and picked["batch_id"] == str(edit)
        return

    woke = asyncio.Event()
    resume = asyncio.Event()
    waiter = None

    async def disconnected() -> bool:
        if waiter is not None and waiter.wake.done() and not woke.is_set():
            woke.set()
            await resume.wait()
        return False

    parked = asyncio.create_task(coordinator.claim(
        tiers, "tail", 10, disconnected, host_id="home", host_rank=2,
    ))
    try:
        await wait_until(lambda: bool(coordinator.claim_waiters), 2)
        waiter, = coordinator.claim_waiters
        edit = await submit_as(http, "edit", "repeat")
        assert waiter.wake.done()
        await asyncio.wait_for(woke.wait(), 1)
        if poll == "parked":
            resume.set()
            picked = await asyncio.wait_for(parked, 1)
            assert picked is not None and picked.batch_id == edit
        else:
            taken = await claim(http, worker="check", host={"id": "home"}, kind="check", host_workers=16)
            assert taken is not None and taken["batch_id"] == str(edit)
            resume.set()
            await wait_until(lambda: parked.done() or bool(coordinator.claim_waiters), 2)
            assert not parked.done()
            decoy = await claim(http, "high", also_claim=["standard"], host=asdict(make_host_report("kept", rank=1)))
            assert decoy is not None and decoy["theory"] == "pkg:decoy"
    finally:
        parked.cancel()
        await asyncio.gather(parked, return_exceptions=True)


@pytest.mark.parametrize("before", [True, False], ids=["upload-cap", "ready-cap"])
async def test_recheck_upload_deadline_stays_fixed_across_host_reports(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, before: bool,
) -> None:
    from remote_exec.formats import parse_result

    await save_repeat(http, cache)
    await submit_as(http, "upload-source", "repeat")
    source = await coordinator.claim(["standard"], "home-ordinary", host_id="home")
    assert source is not None
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    record = parse_result(result("upload-source", "failed", "proof", checkpoint_target="true", publication="pending"))
    if before:
        assert await coordinator.complete(source.attempt_token, record)
    await submit_as(http, "edit", "repeat")
    if not before:
        assert await coordinator.complete(source.attempt_token, record)
    check, = coordinator.holds.checks.values()
    route = coordinator.check_routes[check.key]
    assert check.at is not None and route.until is not None and route.publication
    assert (route.until < check.at + timedelta(seconds=11)) == before

    parked = asyncio.create_task(coordinator.claim(["standard"], "off-saver", 10, host_id="away"))
    try:
        await wait_until(lambda: bool(coordinator.claim_waiters), 2)
        route = coordinator.check_routes[check.key]
        generation = coordinator.made_ready
        coordinator.report_host(make_host_report("home"))
        assert coordinator.check_routes[check.key] == route
        assert coordinator.made_ready == generation
        assert not parked.done()
    finally:
        parked.cancel()
        await asyncio.gather(parked, return_exceptions=True)


@pytest.mark.parametrize("delay", [490, 500])
async def test_new_single_flight_turn_replaces_the_savers_busy_release(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, delay: int,
) -> None:
    since = coordinator.clock()
    await save_repeat(http, cache)
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    await submit_as(http, "same-input", "repeat")
    lease = await coordinator.claim(["standard"], "check", host_id="home", kind="check")
    assert lease is not None
    repeat = await submit_as(http, "same-input", "repeat")
    original, = coordinator.holds.checks.values()
    assert original.batch_id == repeat
    assert coordinator.check_routes[original.key].released == "target_busy"
    await coordinator.give_back(lease)
    await coordinator.released()
    assert (await http.post(f"/v1/batches/{lease.batch_id}/cancel", headers=CLIENT)).is_success
    current = coordinator.holds.checks[original.key]
    assert current.at is not None and original.at is not None and current.at > original.at
    coordinator.clock = lambda: current.at + timedelta(milliseconds=delay)
    off_saver = await claim(http, worker="away", host=asdict(make_host_report("away")))
    if delay < 500:
        assert off_saver is None
        home = await claim(http, worker="check", host={"id": "home"}, kind="check", host_workers=16)
        assert home is not None and home["batch_id"] == str(repeat) and home["last_host"]
    else:
        assert off_saver is not None and off_saver["batch_id"] == str(repeat)
        summary = await coordinator.check_summary(since, await database_now(coordinator.engine))
        assert summary.dispatch["target_not_waiting"] == 1


async def test_new_turn_starts_without_the_previous_upload_wait(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    upload = await save_repeat(http, cache, pending=True)
    home = {"worker": "check", "host": {"id": "home"}, "kind": "check", "host_workers": 16}
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    await submit_as(http, "same-input", "repeat")
    owner = await claim(http, **home)
    assert owner is not None
    edit = await submit_as(http, "same-input", "repeat")
    assert coordinator.check_routes[(edit, input_key("same-input"))].publication
    await published(http, upload)
    assert (await complete(http, owner["attempt_token"], result("same-input", "failed", "proof"))).is_success
    before = (await coordinator.queue()).locality.pending_held
    picked = await claim(http, **home)
    assert picked is not None and picked["batch_id"] == str(edit)
    assert (await coordinator.queue()).locality.pending_held == before


async def test_sustained_demand_scales_the_same_with_a_held_check_at_base(
    coordinator: Coordinator, cache: FakeCache, tmp_path: Path,
) -> None:
    async def trace(checks: bool) -> tuple[list[int], list[str]]:
        async with coordinator.engine.begin() as conn:
            await conn.execute(sa.text("DELETE FROM burst_demand"))
        directory = tmp_path / str(checks)
        directory.mkdir()
        scaled, calls = scaled_coordinator(coordinator, directory, "")
        command = scaled.settings.scale_cmd
        scaled.settings.scale_cmd = None
        transport = Settled(app_module.create_app(scaled, scaled.settings), scaled)
        async with httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as http:
            fleet = BurstHosts(http, scaled, cache)
            start = datetime.now(UTC) - timedelta(seconds=181)
            fleet.now = start
            await save_repeat(http, cache)
            tiers = ["high", "standard"]
            scaled.report_worker("home", "home-ordinary", tiers, idle=True)
            if checks:
                scaled.report_worker("home", "check", tiers, kind="check", host_workers=16)
            crowd = UUID(await submit(http, [f"child-{i}" for i in range(20)], probe="false"))
            for index in range(16):
                await fleet.run("home", f"running-{index}")
            scaled.report_worker("home", "idle", tiers)
            assert ("home" in scaled.hosts.hosts_at_base(fleet.now)) == checks
            assert scaled.hosts.live_burst_slots(fleet.now, set(), scaled.clock) == 16
            scaled.settings.scale_cmd = command
            assert await fleet.desired() == 16

            fleet.now = start + timedelta(seconds=179)
            scaled.report_host(make_host_report("home"))
            for worker in fleet.leases:
                scaled.report_worker("home", worker, tiers)
            if checks:
                scaled.report_worker("home", "check", tiers, kind="check", host_workers=16)
            scaled.report_worker("home", "idle", tiers, draining=True)
            assert await fleet.desired() == 16

            scaled.settings.scale_cmd = None
            edit = await submit_as(http, "edit", "repeat")
            async with scaled.engine.connect() as conn:
                ready = await conn.scalar(
                    sa.select(records.actions.c.ready_at).where(records.action_batch == edit),
                )
            fleet.now = ready + timedelta(milliseconds=100)
            assert fleet.now >= start + timedelta(seconds=180)
            if checks:
                assert scaled.check_routes[(edit, input_key("edit"))].hosts == {"home"}
            scaled.settings.scale_cmd = command
            assert await fleet.desired() == 20
            async with scaled.engine.connect() as conn:
                rows = await conn.execute(sql.BURST_DEMAND, {"now": fleet.now, "hold": 480})
                demand = [workers for _, workers in rows]
            assert demand == [20, 20, 21]
            assert await scaled.cancel(edit) == "cancelled"
            assert await scaled.cancel(crowd) == "cancelled"
        return demand, calls.read_text().split()

    plain = await trace(False)
    cache.keys.clear()
    assert await trace(True) == plain == ([20, 20, 21], ["16", "20"])


async def test_running_checks_and_restart_leave_the_ordinary_fleet_view_unchanged(
    coordinator: Coordinator, cache: FakeCache, tmp_path: Path,
) -> None:

    async def scale_trace(checks: bool) -> tuple[list[str], int]:
        async with coordinator.engine.begin() as conn:
            await conn.execute(sa.text("DELETE FROM burst_demand"))
        subdir = tmp_path / str(checks)
        subdir.mkdir()
        scaled, calls = scaled_coordinator(coordinator, subdir, "")
        transport = Settled(app_module.create_app(scaled, scaled.settings), scaled)
        async with httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as http:
            fleet = BurstHosts(http, scaled, cache)
            scaled.settings.scale_down_hold_s = 60.0
            scaled.settings.scale_up_hold_s = 180.0
            command = scaled.settings.scale_cmd
            await scaled.scale()
            scaled.settings.scale_cmd = None
            await submit_as(http, "seed", "again")
            await fleet.run("home", "ordinary")
            _, seed, _ = fleet.leases.pop("ordinary")
            cache.keys.add(ac_key("seed"))
            assert (await complete(http, seed, result("seed", "built", checkpoint_target="true"))).is_success
            if checks:
                for i in range(4):
                    scaled.report_worker("home", f"check-{i}", ["high", "standard"], kind="check", host_workers=16)
            await submit(http, ["filling"], probe="false")
            await fleet.run("home", "ordinary")
            scaled.report_worker("home", "idle", ["high", "standard"])
            await submit_as(http, "edit", "again")
            if checks:
                edit = await claim(http, worker="check-0", kind="check", host={"id": "home"}, host_workers=16)
                assert edit["last_host"]
            else:
                edit = await claim(http, worker="untracked")
            assert edit["theory"] == "pkg:again"
            assert scaled._burst_ranks(scaled.clock()) == {"home": 0}
            assert scaled._kept_hosts(1) == {"home"}
            assert scaled.hosts.live_burst_slots(scaled.clock(), set(), scaled.clock) == 1
            assert scaled.hosts.quarantined_workers(scaled.clock) == (0, 0)
            scaled.settings.scale_cmd = command
            assert await fleet.desired() == 2
            bad = Result("unused", None, "failed", "internal", None, None, None)
            for _ in range(hosts_module.QUARANTINE_FAILURES):
                scaled.hosts.record_result("home", uuid4(), bad, scaled.clock, kind="ordinary")
            assert scaled.hosts.quarantined_workers(scaled.clock) == (0, 1)
            await scaled.scale()
            scaled.settings.scale_cmd = None
            cache.keys.add(ac_key("edit"))
            assert (await complete(http, edit["attempt_token"], result("edit", "built", checkpoint_target="true"))).is_success
            assert scaled.hosts.quarantined_workers(scaled.clock) == (0, 1)
            # A second repeat is leased through the replacement coordinator's startup.
            await submit_as(http, "final", "again")
            if checks:
                final = await claim(http, worker="check-1", kind="check", host={"id": "home"}, host_workers=16)
                for _ in range(hosts_module.QUARANTINE_FAILURES):
                    scaled.hosts.record_result("home", uuid4(), bad, scaled.clock, kind="check")
                assert scaled.hosts.quarantined_workers(scaled.clock) == (0, 1)
            else:
                final = await claim(http, worker="untracked")
            assert final["theory"] == "pkg:again"
            scaled.settings.scale_cmd = command
            demand_after_check_failures = await fleet.desired()

            restarted = Coordinator(scaled.engine, scaled.cache, scaled.settings)
            restarted.clock = scaled.clock
            await restarted.record_startup()
            restarted.report_worker("home", "ordinary", ["high", "standard"])
            restarted.report_host(make_host_report("home"))
            assert restarted._burst_ranks(restarted.clock()) == {"home": 0}
            assert restarted.hosts.live_burst_slots(restarted.clock(), set(), restarted.clock) == 0
            assert restarted.hosts.quarantined_workers(restarted.clock) == (0, 0)
            await restarted.scale()
            transport = Settled(app_module.create_app(restarted, restarted.settings), restarted)
            async with httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as after:
                _, filling, _ = fleet.leases.pop("ordinary")
                for key, token in (("final", final["attempt_token"]), ("filling", filling)):
                    cache.keys.add(ac_key(key))
                    assert (await complete(after, token, result(key, "built"))).is_success
            for second in (59, 60, 179, 180):
                fleet.at(second)
                await restarted.scale()
        return calls.read_text().split(), demand_after_check_failures

    plain = await scale_trace(False)
    cache.keys.clear()
    enabled = await scale_trace(True)
    assert enabled == plain


@pytest.mark.parametrize("reason", ["target_full", "target_short", "target_busy"])
@pytest.mark.parametrize("next_worker", ["home", "away"])
async def test_released_recheck_stays_open_when_its_saver_recovers(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, reason: str, next_worker: str,
) -> None:
    since = datetime.now(UTC)
    home = asdict(make_host_report("home", mem_available=18 << 30))
    for key in ("seed", "seed-other"):
        await submit_as(http, key, key)
        source = await claim(http, worker="home-ordinary", host=home)
        cache.keys.add(ac_key(key))
        assert (await complete(http, source["attempt_token"], result(key, "built", checkpoint_target="true"))).is_success
    busy = None
    if reason == "target_full":
        await submit(http, ["other-child"], probe="false")
        busy = await claim(http, worker="home-ordinary", host=home)
    fields = {"host": {"id": "home"}, "kind": "check", "host_workers": 1 if reason == "target_full" else 16}
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=fields["host_workers"])
    if reason == "target_busy":
        await submit_as(http, "other-child", "seed-other")
        busy = await claim(http, worker="check", **fields)
        assert busy["last_host"]
    elif reason == "target_short":
        coordinator.report_host(make_host_report("home", mem_available=5 << 30))

    await submit_as(http, "edit", "seed")
    route, = coordinator.check_routes.values()
    assert route.unavailable == reason
    assert not route.hosts
    ready, = coordinator.holds.checks.values()
    assert ready.at is not None
    now = ready.at + timedelta(milliseconds=200)
    coordinator.clock = lambda: now

    if busy is not None:
        cache.keys.add(ac_key("other-child"))
        assert (await complete(http, busy["attempt_token"], result("other-child", "built"))).is_success
        report = {"tier": "standard", "worker": "home-ordinary", "host": home}
        if reason == "target_busy":
            report = {"tier": "standard", "worker": "check", **fields}
        assert (await http.post("/v1/work/report", json=report, headers=WORKER)).is_success
    else:
        coordinator.report_host(make_host_report("home", mem_available=18 << 30))
    if next_worker == "home":
        edited = await claim(http, worker="check", **fields)
        assert edited["theory"] == "pkg:seed" and edited["last_host"]
    else:
        edited = await claim(http, worker="away", host=asdict(make_host_report("away")))
        assert edited["theory"] == "pkg:seed" and not edited["last_host"]
        summary = await coordinator.check_summary(since, await database_now(coordinator.engine))
        assert summary.dispatch[reason] == 1


@pytest.mark.parametrize("work", ["build", "run", "ahead"])
async def test_ordinary_grants_share_one_last_place_at_base(
    http: httpx.AsyncClient, coordinator: Coordinator, work: str,
) -> None:
    coordinator.report_host(make_host_report("home"))
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=2)
    await submit(http, ["filling"], probe="false")
    assert await coordinator.claim(["standard"], "filling", host_id="home") is not None
    if work == "ahead":
        await submit(http, ["parent", "second"], [("second", "parent")], speculative_loading="2")
        parent = await claim(http)
        assert parent["theory"] == "pkg:parent"
    else:
        await submit_as(http, "second", "second", action_class=work)
    await submit_as(http, "first", "first")
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            records.actions.update().where(records.action_key == input_key("second")).values(tier="high")
        )
    barrier = asyncio.Barrier(2)

    async def before_lock(_driver_connection: asyncpg.Connection) -> None:
        await asyncio.wait_for(barrier.wait(), 2)

    def at_lock(conn, _cursor, _statement, _parameters, context, _executemany) -> None:
        statement = context.compiled.statement
        if statement is sql.CLAIM_ACTION or statement is sql.CLAIM_AHEAD_ACTION:
            conn.connection.dbapi_connection.run_async(before_lock)

    async def contender(worker: str, tier: str) -> coordinator_module.Claim | None:
        ahead = tier == "high" and work == "ahead"
        coordinator.report_worker("home", worker, [tier], ahead=ahead)
        return await coordinator.claim([tier], worker, host_id="home", ahead=ahead)

    with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", at_lock):
        first, second = await asyncio.gather(contender("first", "standard"), contender("second", "high"))
    winner, = (lease for lease in (first, second) if lease is not None)
    await coordinator.give_back(winner)
    if first is None:
        first = await contender("first", "standard")
    else:
        second = await contender("second", "high")
    assert first is not None and first.theory == "pkg:first" and not first.ahead_parents
    assert second is not None and second.theory == "pkg:second"
    assert bool(second.ahead_parents) == (work == "ahead")


async def test_check_grants_share_the_last_place_with_restored_children(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    home = asdict(make_host_report("home"))
    check_fields = {"host": {"id": "home"}, "kind": "check", "host_workers": 16}
    for i in range(5):
        seed = f"seed-{i}"
        await submit_as(http, seed, seed)
        source = await claim(http, worker="ordinary", host=home)
        cache.keys.add(ac_key(seed))
        assert (await complete(http, source["attempt_token"], result(seed, "built", checkpoint_target="true"))).is_success
    await submit(http, [f"child-{i}" for i in range(14)], probe="false")
    for i in range(13):
        assert await claim(http, worker=f"ordinary-{i}", host=home) is not None
    for i in range(3):
        coordinator.report_worker("home", f"check-{i}", ["standard"], kind="check", host_workers=16)
        await submit_as(http, f"edit-{i}", f"seed-{i}")
        leased = await claim(http, worker=f"check-{i}", **check_fields)
        assert leased["theory"] == f"pkg:seed-{i}" and leased["last_host"]
    assert await claim(http, worker="ordinary-idle", host=home) is None

    restarted = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    restarted.clock = coordinator.clock
    await restarted.record_startup()
    for i in (3, 4):
        key = theory_key(f"pkg:seed-{i}", None)
        restarted.locality_index.ran_on("home", key)
        restarted.locality_index.remember_saver("home", key)
    transport = Settled(app_module.create_app(restarted, restarted.settings), restarted)
    async with httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as after:
        assert (await after.post(
            "/v1/work/report", json={"tier": "standard", "worker": "ordinary", "host": home}, headers=WORKER,
        )).is_success
        assert await claim(after, worker="ordinary-idle", host=home) is None
        for i in (3, 4):
            await submit_as(after, f"edit-{i}", f"seed-{i}")
        async with restarted.engine.begin() as conn:
            await conn.execute(records.actions.update().where(records.action_key == input_key("edit-4")).values(tier="high"))
        lock_barrier = asyncio.Barrier(2)
        written, commit = asyncio.Event(), asyncio.Event()

        async def before_lock(_connection: asyncpg.Connection) -> None:
            await asyncio.wait_for(lock_barrier.wait(), 2)

        def at_lock(conn, _cursor, _statement, _parameters, context, _executemany) -> None:
            if context.compiled.statement is sql.CLAIM_ACTION:
                conn.connection.dbapi_connection.run_async(before_lock)

        async def before_commit(_connection: asyncpg.Connection) -> None:
            written.set()
            await commit.wait()

        def after_insert(conn, _cursor, statement, _parameters, _context, _executemany) -> None:
            if not written.is_set() and "INSERT INTO attempts" in statement:
                conn.connection.dbapi_connection.run_async(before_commit)

        with (
            sql_listener(restarted.engine.sync_engine, "before_cursor_execute", at_lock),
            sql_listener(restarted.engine.sync_engine, "after_cursor_execute", after_insert),
        ):
            contenders = [
                asyncio.create_task(claim(after, tier, worker=f"check-{i}", **check_fields))
                for i, tier in ((3, "standard"), (4, "high"))
            ]
            try:
                await asyncio.wait_for(written.wait(), 2)
                done, _ = await asyncio.wait(contenders, timeout=2, return_when=asyncio.FIRST_COMPLETED)
                denied, = done
                assert denied.result() is None
            finally:
                commit.set()
                claimed = await asyncio.gather(*contenders)
        parked = asyncio.create_task(claim(after, worker="ordinary-idle", host=home, wait_s=10))
        try:
            await wait_until(lambda: any(w.worker == "ordinary-idle" for w in restarted.claim_waiters), 2)
            await submit_as(after, "away-work", "away-work", priority=1)
            elsewhere = await claim(after, worker="elsewhere", host=asdict(make_host_report("away", rank=2)))
            assert elsewhere["theory"] == "pkg:away-work"
        finally:
            parked.cancel()
            await asyncio.gather(parked, return_exceptions=True)
        picked, = (lease for lease in claimed if lease is not None)
        assert picked["last_host"]
        i, tier = (3, "standard") if claimed[0] is None else (4, "high")
        assert (await complete(after, picked["attempt_token"], result(
            "edit-4" if i == 3 else "edit-3", "failed", "declined",
        ))).is_success
        retry = await claim(after, tier, worker=f"check-{i}", **check_fields)
        assert retry is not None and retry["theory"] == f"pkg:seed-{i}" and retry["last_host"]


async def test_a_rolled_back_grant_frees_its_last_place(
    http: httpx.AsyncClient, coordinator: Coordinator,
) -> None:
    home = asdict(make_host_report("home"))
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=1)
    await submit(http, ["only-child"], probe="false")

    def fail_insert(_conn, _cursor, statement, _parameters, _context, _executemany) -> None:
        if "INSERT INTO attempts" in statement:
            raise RuntimeError("fail before grant commit")

    with sql_listener(coordinator.engine.sync_engine, "after_cursor_execute", fail_insert):
        with pytest.raises(RuntimeError, match="fail before grant commit"):
            await claim(http, worker="aborted", host=home)
    picked = await claim(http, worker="next", host=home)
    assert picked["theory"] == "pkg:only-child"


@pytest.mark.parametrize(("work", "expires"), [("high", True), ("run", False)])
async def test_freed_room_wakes_a_claim_for_other_work(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, work: str, expires: bool,
) -> None:
    home = asdict(make_host_report("home"))
    coordinator.report_worker("home", "check", ["high", "standard"], kind="check", host_workers=1)
    await submit(http, ["filling"], probe="false")
    filling = await claim(http, worker="filling", host=home)
    if work == "run":
        await submit_as(http, "next", "next", action_class="run")
    else:
        async with coordinator.engine.begin() as conn:
            await conn.execute(sa.text(
                "INSERT INTO peak_hints (package, theory, profile, peak_rss_mb) "
                "VALUES ('pkg', 'next', 'default', :peak)"
            ), {"peak": coordinator.settings.standard_tier_mb + 1})
        await submit(http, ["next"], probe="false")
    await coordinator.queue()
    parked = asyncio.create_task(claim(
        http, tier="high" if work == "high" else "standard", worker="parked", host=home, wait_s=10,
    ))
    try:
        await wait_until(lambda: any(w.worker == "parked" for w in coordinator.claim_waiters), 2)
        if expires:
            await backdate_leases(coordinator.engine, "filling")
            await coordinator.expire_leases()
        else:
            cache.keys.add(ac_key("filling"))
            assert (await complete(http, filling["attempt_token"], result("filling", "built"))).is_success
            assert not parked.done()
            assert (await http.post(
                "/v1/work/report", json={"tier": "standard", "worker": "filling", "host": home}, headers=WORKER,
            )).is_success
        assert (await asyncio.wait_for(parked, 2))["theory"] == "pkg:next"
    finally:
        parked.cancel()
        await asyncio.gather(parked, return_exceptions=True)


@pytest.mark.parametrize("kind", ["ordinary", "check"])
@pytest.mark.parametrize("end", ["expired", "deadline", "idle", "late_result", "give_back"])
async def test_revoked_room_deadline_survives_restart(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, kind: str, end: str,
) -> None:
    home = asdict(make_host_report("home"))
    base = 1 if kind == "ordinary" else 11
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=base)
    if kind == "check":
        await save_repeat(http, cache)
        coordinator.report_worker("home", "home-ordinary", ["standard"], idle=True)
        await submit(http, [f"filler-{i}" for i in range(base)], probe="false")
        for i in range(base):
            worker = "home-ordinary" if i == 0 else f"filler-{i}"
            assert await claim(http, worker=worker, host=home) is not None
        await submit_as(http, "stop", "repeat")
        running = await claim(http, worker="running", host=home, kind="check", host_workers=base)
        await submit_as(http, "next", "repeat")
    else:
        await submit(http, ["stop"], probe="false")
        running = await claim(http, worker="running", host=home)
        await submit(http, ["next"], probe="false")
    token = UUID(running["attempt_token"])
    if end == "expired":
        await backdate_leases(coordinator.engine, "stop")
    assert (await http.post(f"/v1/batches/{running['batch_id']}/cancel", headers=CLIENT)).is_success
    async with coordinator.engine.connect() as conn:
        revoked_at = await conn.scalar(
            sa.select(records.attempt_end).where(records.attempt_token == token)
        )

    clock = revoked_at + timedelta(seconds=coordinator.settings.lease_seconds + PROCESS_STOP_GRACE_SECONDS - 1)
    coordinator.clock = lambda: clock
    # Represent a recent heartbeat from each other child on the check host.
    if kind == "check":
        fillers = {
            token: lease for token, lease in coordinator.hosts.leases.items() if lease.kind == "ordinary"
        }
        until = clock + timedelta(seconds=coordinator.settings.lease_seconds)
        async with coordinator.engine.begin() as conn:
            await conn.execute(records.leases.update().where(records.lease_token.in_(fillers)).values(expires_at=until))
        for filler_token, lease in fillers.items():
            coordinator.hosts.leases[filler_token] = replace(lease, expires_at=until)
        coordinator.report_host(make_host_report("home"))
    poll = {"worker": "other", "host": home, "kind": kind, "host_workers": base}

    async def restart() -> Coordinator:
        after = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
        after.clock = lambda: clock
        await after.record_startup()
        after.report_worker("home", "check", ["standard"], kind="check", host_workers=base)
        return after

    if end != "expired":
        assert await claim(http, **poll) is None
        restarted = await restart()
        assert not restarted.hosts.has_room("home", kind, clock)
    if end == "deadline":
        clock += timedelta(seconds=1)
    elif end == "idle":
        coordinator.report_worker("home", "running", ["standard"], idle=True, kind=kind)
        assert coordinator.hosts.has_room("home", kind, clock)
        assert not (await restart()).hosts.has_room("home", kind, clock)
        retry = await claim(http, worker="running", host=home, kind=kind, host_workers=base)
        assert (await complete(http, retry["attempt_token"], result("next", "failed", "declined"))).is_success
        assert (await complete(http, str(token), result("stop", "failed", "unavailable"))).is_success
        assert coordinator.hosts.has_room("home", kind, clock)
        assert (await restart()).hosts.has_room("home", kind, clock)
        return
    elif end in ("late_result", "give_back"):
        failure = "unavailable" if end == "late_result" else "declined"
        assert (await complete(http, str(token), result("stop", "failed", failure))).is_success
        clock += timedelta(seconds=1)

    restarted = await restart()
    if end == "late_result":
        assert await claim(http, **poll) is None
        assert not restarted.hosts.has_room("home", kind, clock)
        assert restarted.hosts.has_room("home", kind, clock + hosts_module.RESULT_ROOM_TTL)
    else:
        assert restarted.hosts.has_room("home", kind, clock)
        assert (await claim(http, **poll))["theory"] == ("pkg:repeat" if kind == "check" else "pkg:next")


@pytest.mark.parametrize("restart", ["never", "before", "after"])
@pytest.mark.parametrize("removed", [False, True])
async def test_revoked_child_keeps_its_place_until_its_worker_is_idle(
    http: httpx.AsyncClient, coordinator: Coordinator, restart: str, removed: bool,
) -> None:
    home = asdict(make_host_report("home"))
    await submit(http, ["stop"], probe="false")
    running = await claim(http, worker="running", host=home)
    async def cancel(client: httpx.AsyncClient) -> None:
        assert (await client.post(f"/v1/batches/{running['batch_id']}/cancel", headers=CLIENT)).is_success

    if restart == "after":
        await cancel(http)
    if restart != "never":
        coordinator = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
        await coordinator.record_startup()
    transport = Settled(app_module.create_app(coordinator, coordinator.settings), coordinator)
    async with httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as client:
        coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=1)
        if restart != "after":
            await cancel(client)
        token = running["attempt_token"]
        assert (await client.post(f"/v1/work/{token}/heartbeat", headers=WORKER)).status_code == 409
        if removed:
            async with coordinator.engine.begin() as conn:
                await conn.execute(records.leases.delete().where(records.lease_token == UUID(token)))
        await submit(client, ["next"], probe="false")
        assert await claim(client, worker="other", host=home) is None
        response = await complete(client, token, result("stop", "failed", "unavailable"))
        assert response.status_code == (409 if removed else 200)
        assert await claim(client, worker="other", host=home) is None
        assert (await client.post(
            "/v1/work/report", json={"tier": "standard", "worker": "running", "host": home}, headers=WORKER,
        )).is_success
        assert (await claim(client, worker="other", host=home))["theory"] == "pkg:next"


@pytest.mark.parametrize("failure", ["proof", "declined"])
async def test_restart_counts_recent_results_until_idle_on_check_hosts(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, failure: str,
) -> None:
    home = asdict(make_host_report("home"))
    await save_repeat(http, cache)
    assert (await http.post(
        "/v1/work/report", json={"tier": "standard", "worker": "home-ordinary", "host": home}, headers=WORKER,
    )).is_success
    await submit_as(http, "seed-edit", "repeat")
    check = await claim(http, worker="check", host={"id": "home"}, kind="check", host_workers=1)
    assert check is not None
    assert (await complete(http, check["attempt_token"], result("seed-edit", "failed", "proof"))).is_success
    check_report = {
        "tier": "standard", "worker": "check", "kind": "check", "host_workers": 1, "host": {"id": "home"},
    }
    assert (await http.post("/v1/work/report", json=check_report, headers=WORKER)).is_success
    await submit(http, ["filling"], probe="false")
    filling = await claim(http, worker="home-ordinary", host=home)
    assert (await complete(http, filling["attempt_token"], result("filling", "failed", failure))).is_success
    await submit(http, ["next"], probe="false", priority=1)
    restarted = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    await restarted.record_startup()
    transport = Settled(app_module.create_app(restarted, restarted.settings), restarted)
    async with httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as client:
        assert restarted.hosts.host_bases["home"] == 1
        # A newer idle report clears any conservative recovery of the check worker's ended lease.
        assert (await client.post("/v1/work/report", json=check_report, headers=WORKER)).is_success
        other = await claim(client, worker="other", host=home)
        if failure == "proof":
            assert other is None
            picked = await claim(client, worker="home-ordinary", host=home)
        else:
            picked = other
        assert picked is not None and picked["theory"] == "pkg:next"


@pytest.mark.parametrize("peer", ["held", "open", "leased"])
async def test_packing_counts_open_distinct_keys_after_excluding_check_holds(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, peer: str,
) -> None:
    await save_repeat(http, cache)
    home = asdict(make_host_report("home"))
    now = coordinator.clock()
    coordinator.clock = lambda: now
    if peer == "leased":
        await submit(http, ["repeat"], probe="false")
        assert await claim(http, worker="blocking-peer", host=home) is not None
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    await submit_as(http, "repeat", "repeat")
    if peer == "held":
        await submit_as(http, "repeat", "repeat")
    elif peer == "open":
        await submit(http, ["repeat"], probe="false")
    await submit(http, ["open-build"], probe="false", priority=2)
    await coordinator.queue()
    assert coordinator.ready_builds == (2 if peer == "open" else 1)
    assert coordinator.claimable["standard"] == (2 if peer == "open" else 1)
    picked = await claim(http, worker="away", host=asdict(make_host_report("away")))
    assert picked is not None and picked["theory"] == "pkg:open-build"


@pytest.mark.parametrize("rollback", [False, True])
async def test_a_batch_deadline_removes_a_held_check_only_after_commit(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, rollback: bool,
) -> None:
    await save_repeat(http, cache)
    now = coordinator.clock()
    coordinator.clock = lambda: now
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    batch_id = await submit_as(http, "edit", "repeat")
    await submit(http, ["other"], probe="false")
    await coordinator.queue()
    assert coordinator.ready_builds == coordinator.claimable["standard"] == 1
    async with coordinator.engine.begin() as conn:
        await conn.execute(records.batches.update().where(records.batch_id == batch_id).values(
            created_at=now - timedelta(hours=coordinator.settings.batch_deadline_hours + 1),
        ))
    def fail_before_commit(_conn, _cursor, statement, _parameters, _context, _executemany) -> None:
        if statement.startswith("UPDATE batches SET state ="):
            raise RuntimeError("fail before batch end commits")

    if rollback:
        with sql_listener(coordinator.engine.sync_engine, "after_cursor_execute", fail_before_commit):
            with pytest.raises(RuntimeError, match="fail before batch end commits"):
                await coordinator.fail_overdue()
        assert (batch_id, input_key("edit")) in coordinator.holds.checks
        assert await claim(http, worker="check", host={"id": "home"}, kind="check", host_workers=16) is not None
        return
    await coordinator.fail_overdue()
    assert (batch_id, input_key("edit")) not in coordinator.holds.checks
    await coordinator.queue()
    assert coordinator.ready_builds == coordinator.claimable["standard"] == 1


async def test_an_expiring_hold_leased_during_count_is_deducted_once(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    await save_repeat(http, cache)
    now = coordinator.clock()
    coordinator.clock = lambda: now
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    await submit_as(http, "edit", "repeat", priority=2)
    await submit(http, ["other"], probe="false")
    leased = False

    async def finish_hold(_connection: asyncpg.Connection) -> None:
        nonlocal now, leased
        now += timedelta(seconds=1)
        picked = await claim(http, worker="away", host=asdict(make_host_report("away")))
        assert picked is not None and picked["theory"] == "pkg:repeat"
        leased = True

    def after_count(conn, _cursor, _statement, _parameters, context, _executemany) -> None:
        if not leased and context.compiled.statement is sql.COUNT_UNFINISHED:
            conn.connection.dbapi_connection.run_async(finish_hold)

    with sql_listener(coordinator.engine.sync_engine, "after_cursor_execute", after_count):
        await coordinator.queue()
    assert leased
    assert coordinator.ready_builds == coordinator.claimable["standard"] == 1


async def test_releasing_a_peer_repolls_an_in_flight_claim_for_a_fleet_open_check(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, monkeypatch: pytest.MonkeyPatch,
) -> None:
    await save_repeat(http, cache)
    blocker = UUID(await submit(http, ["edit"], probe="false"))
    assert await claim(http, worker="blocking-peer") is not None
    coordinator.report_host(make_host_report("away"))
    coordinator.report_worker("away", "away-check", ["standard"], kind="check", host_workers=16)
    batch = await submit_as(http, "edit", "repeat")
    coordinator.settings.run_slots = 0
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    before_park, resume = asyncio.Event(), asyncio.Event()
    polls = 0

    async def disconnected() -> bool:
        nonlocal polls
        polls += 1
        if polls == 2:
            before_park.set()
            await resume.wait()
        return False

    async with asyncio.timeout(5), asyncio.TaskGroup() as group:
        waiting = group.create_task(coordinator.claim(["standard"], "worker", 30, disconnected=disconnected))
        await before_park.wait()
        assert await coordinator.cancel(blocker) == "cancelled"
        resume.set()
        leased = await waiting
        assert leased is not None and leased.batch_id == batch


@pytest.mark.parametrize(("release", "transition"), [
    ("cancel", "lease"), ("cancel", "give_back"), ("cancel", "cancel"), ("expire", "cancel"),
])
async def test_a_late_peer_wake_cannot_restore_an_old_check(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, release: str, transition: str,
) -> None:
    await save_repeat(http, cache)
    peer_id = await submit(http, ["edit"], probe="false")
    assert await claim(http, worker="blocking-peer") is not None
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    batch_id = await submit_as(http, "edit", "repeat")
    read, resume = asyncio.Event(), asyncio.Event()
    peer_statement = sql.REVOKED_PEERS if release == "cancel" else sql.PEERS
    if release == "expire":
        await backdate_leases(coordinator.engine, "edit")

    async def after_read(_connection: asyncpg.Connection) -> None:
        read.set()
        await resume.wait()

    def pause_peer_read(conn, _cursor, _statement, _parameters, context, _executemany) -> None:
        if not read.is_set() and context.compiled.statement is peer_statement:
            conn.connection.dbapi_connection.run_async(after_read)

    with sql_listener(coordinator.engine.sync_engine, "after_cursor_execute", pause_peer_read):
        releasing = asyncio.create_task(
            coordinator.cancel(UUID(peer_id)) if release == "cancel" else coordinator.expire_leases(),
        )
        try:
            await asyncio.wait_for(read.wait(), 2)
            key = batch_id, input_key("edit")
            if transition == "cancel":
                assert await coordinator.cancel(batch_id) == "cancelled"
            else:
                picked = await claim(http, worker="check", host={"id": "home"}, kind="check", host_workers=16)
                assert picked is not None and picked["theory"] == "pkg:repeat"
                if transition == "give_back":
                    assert (await complete(
                        http, picked["attempt_token"], result("edit", "failed", "memory_refused"),
                    )).is_success
            assert (key in coordinator.holds.checks) == (transition == "give_back")
            made_ready = coordinator.made_ready
        finally:
            resume.set()
            await asyncio.wait_for(releasing, 2)
    assert coordinator.made_ready == made_ready
    assert (key in coordinator.holds.checks) == (transition == "give_back")
    if transition == "cancel":
        assert key not in coordinator.check_timers


async def test_a_delayed_ready_write_cannot_wake_a_cancelled_check(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    await save_repeat(http, cache)
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    batch_id = uuid4()
    returned, resume = asyncio.Event(), asyncio.Event()

    def mark_ready_connection(conn, _cursor, _statement, _parameters, context, _executemany) -> None:
        if context.compiled.statement is sql.MAKE_READY:
            conn.info["ready_written"] = True

    async def after_commit(_connection: asyncpg.Connection) -> None:
        returned.set()
        await resume.wait()

    def delay_checkin(connection, entry) -> None:
        if entry.info.pop("ready_written", False):
            connection.run_async(after_commit)

    with (
        sql_listener(coordinator.engine.sync_engine, "after_cursor_execute", mark_ready_connection),
        sql_listener(coordinator.engine.sync_engine, "checkin", delay_checkin),
    ):
        async with asyncio.timeout(5), asyncio.TaskGroup() as tasks:
            submitting = tasks.create_task(http.post(
                "/v1/batches", content=batch_text(["edit"], theories={"edit": "repeat"}),
                headers={**CLIENT, "Holbuild-Batch-Id": str(batch_id)},
            ))
            try:
                await returned.wait()
                with watch_batch_turn(coordinator, batch_id, monkeypatch) as requested:
                    cancelling = tasks.create_task(coordinator.cancel(batch_id))
                    await requested.wait()
                    assert not cancelling.done()
            finally:
                resume.set()
            assert await cancelling == "cancelled"
            made_ready = coordinator.made_ready
            assert (await submitting).status_code == 201
            assert coordinator.made_ready == made_ready
    key = batch_id, input_key("edit")
    assert key not in coordinator.holds.checks
    assert key not in coordinator.check_timers


@pytest.mark.parametrize(
    ("outcome", "busy"), [
        ("commit", False), ("rollback", False), ("commit", True), ("rollback", True),
        ("away-grant", False), ("away-grant", True), ("own-grant", False), ("no-waiter", False),
        ("ready-while-pending", False), ("drain", False), ("upload", False), ("unrelated-commit", False),
    ],
)
async def test_check_routing_publishes_changes_at_grant_commit(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, outcome: str, busy: bool,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # This test drives changes through commit and rollback, independently of deadline callbacks.
    monkeypatch.setattr(holds_module, "LOCALITY_HOLD_SECONDS", 10)
    upload = await save_repeat(http, cache, pending=outcome == "upload")
    if busy:
        await submit_as(http, "seed-filling", "filling")
        seed = await claim(http, worker="home-ordinary", host=asdict(make_host_report("home")))
        assert seed is not None
        cache.keys.add(ac_key("seed-filling"))
        assert (await complete(
            http, seed["attempt_token"], result("seed-filling", "built", checkpoint_target="true"),
        )).is_success
    now = coordinator.clock()
    coordinator.clock = lambda: now
    coordinator.report_worker("home", "home-ordinary", ["high"], idle=True)
    base = 16 if busy else 1
    coordinator.report_worker("home", "check", ["high", "standard"], kind="check", host_workers=base)
    hints = sa.table("peak_hints", *(sa.column(name) for name in ("package", "theory", "profile", "peak_rss_mb")))
    if outcome != "own-grant":
        async with coordinator.engine.begin() as conn:
            await conn.execute(hints.insert().values(
                package="pkg", theory="filling", profile="default",
                peak_rss_mb=coordinator.settings.standard_tier_mb + 1,
            ))
        if busy:
            await submit_as(http, "filling", "filling")
        else:
            await submit(http, ["filling"], probe="false")
    key = timer = None
    if outcome != "ready-while-pending":
        key = await submit_as(http, "edit", "repeat", priority=int(outcome == "away-grant")), input_key("edit")
        timer = coordinator.check_timers[key]
    if outcome == "away-grant":
        await submit(http, ["unrelated"], probe="false")
    await coordinator.queue()
    grant_written, resume = asyncio.Event(), asyncio.Event()
    rollback = outcome not in ("commit", "own-grant", "no-waiter")

    async def after_grant(_connection: asyncpg.Connection) -> None:
        grant_written.set()
        await resume.wait()
        if rollback:
            raise RuntimeError("abort the saver grant")

    def pause_grant(conn, _cursor, statement, _parameters, _context, _executemany) -> None:
        if not grant_written.is_set() and "INSERT INTO attempts" in statement:
            conn.connection.dbapi_connection.run_async(after_grant)

    before_parking, can_park = asyncio.Event(), asyncio.Event()
    polls = 0

    async def hold_before_parking() -> bool:
        nonlocal polls
        polls += 1
        if polls == 2:
            before_parking.set()
            await can_park.wait()
        return False

    parked = saver = saver_waiter = None
    try:
        if outcome == "no-waiter":
            parked = asyncio.create_task(coordinator.claim(
                ["standard"], "away", wait_s=10, host_id="away", disconnected=hold_before_parking,
            ))
            await asyncio.wait_for(before_parking.wait(), 2)
            assert not coordinator.claim_waiters
        elif outcome != "away-grant":
            parked = asyncio.create_task(coordinator.claim(["standard"], "away", wait_s=10, host_id="away"))
            await wait_until(lambda: any(w.worker == "away" for w in coordinator.claim_waiters), 2)
        waiter = next((w for w in coordinator.claim_waiters if w.worker == "away"), None)

        with sql_listener(coordinator.engine.sync_engine, "after_cursor_execute", pause_grant):
            filling = asyncio.create_task(
                coordinator.claim(["standard"], "check", host_id="home", kind="check") if outcome == "own-grant"
                else coordinator.claim(["high"], "check", host_id="home", kind="check") if busy
                else coordinator.claim(["high"], "home-ordinary", host_id="home")
            )
            try:
                await asyncio.wait_for(grant_written.wait(), 2)
                if outcome == "ready-while-pending":
                    saver = asyncio.create_task(coordinator.claim(
                        ["standard"], "check", wait_s=10, host_id="home", kind="check",
                    ))
                    await wait_until(lambda: any(w.worker == "check" for w in coordinator.claim_waiters), 2)
                    saver_waiter = next(w for w in coordinator.claim_waiters if w.worker == "check")
                    key = await submit_as(http, "edit", "repeat"), input_key("edit")
                    timer = coordinator.check_timers.get(key)
                made_ready = coordinator.made_ready
                assert await claim(
                    http, worker="check-probe", host=asdict(make_host_report("probe")), kind="check", host_workers=1,
                ) is None
                assert waiter is None or not waiter.wake.done()
                assert key is not None and timer is not None
                assert coordinator.check_timers[key] is timer
                if outcome != "ready-while-pending":
                    assert (await http.get("/v1/queue", headers=CLIENT)).status_code == 200
                    assert coordinator.made_ready == made_ready
                    assert waiter is None or not waiter.wake.done()
                if outcome == "unrelated-commit":
                    async with coordinator.engine.begin() as conn:
                        await conn.execute(hints.insert().values(
                            package="pkg", theory="unrelated", profile="default",
                            peak_rss_mb=coordinator.settings.standard_tier_mb + 1,
                        ))
                    await submit(http, ["unrelated"], probe="false", priority=10)
                    made_ready = coordinator.made_ready
                    other = await claim(
                        http, worker="other", also_claim=["high"], host=asdict(make_host_report("other")),
                    )
                    assert other["theory"] == "pkg:unrelated"
                    assert waiter is not None and not waiter.wake.done()
                    assert coordinator.made_ready == made_ready
                    assert coordinator.check_timers[key] is timer
                if outcome in ("drain", "upload"):
                    deadline = coordinator.check_routes[key].until
                    response = await http.post("/v1/work/report", json={
                        "tier": "standard", "worker": "check", "host": {"id": "home"},
                        "kind": "check", "host_workers": base, "draining": True, "idle": False,
                    }, headers=WORKER)
                    assert response.status_code == 204
                    assert waiter is not None
                    if outcome == "upload":
                        assert not waiter.wake.done()
                        assert coordinator.check_routes[key].until == deadline
                        await published(http, upload)
                    assert waiter.wake.done()
                    assert coordinator.check_routes[key].released == "target_down"
                if outcome == "away-grant":
                    ready = (coordinator.ready_builds, coordinator.ready_high, coordinator.claimable.copy())
                    assert coordinator.claimable["standard"] == 1
                    away = await coordinator.claim(["standard"], "away", host_id="away")
                    assert away is not None and away.theory == "pkg:repeat"
                    assert (coordinator.ready_builds, coordinator.ready_high, coordinator.claimable) == ready
                made_ready = coordinator.made_ready
            finally:
                resume.set()
                if rollback:
                    with pytest.raises(RuntimeError, match="abort the saver grant"):
                        await asyncio.wait_for(filling, 2)
                else:
                    assert await asyncio.wait_for(filling, 2) is not None
        if outcome in ("commit", "no-waiter"):
            assert coordinator.made_ready == made_ready + 1
        if outcome in ("commit", "no-waiter"):
            if outcome == "commit":
                assert waiter is not None and waiter.wake.done()
                wake = waiter.wake.result()
                assert wake is not None and wake.check is not None and wake.check.key == key
            else:
                can_park.set()
                await asyncio.sleep(0)
                assert not coordinator.claim_waiters
            assert parked is not None
            picked = await asyncio.wait_for(parked, 2)
            assert picked is not None and picked.theory == "pkg:repeat"
            summary = await coordinator.check_summary(now - timedelta(minutes=1), datetime.now(UTC))
            assert summary.dispatch["target_busy" if busy else "target_full"] == 1
        elif outcome == "ready-while-pending":
            assert waiter is not None and not waiter.wake.done()
            assert saver is not None
            assert saver_waiter is not None and saver_waiter.wake.done()
            picked = await asyncio.wait_for(saver, 2)
            assert picked is not None and picked.theory == "pkg:repeat"
        elif outcome == "rollback":
            assert key not in coordinator.holds.released_checks
            assert coordinator.check_timers[key] is timer and not timer.cancelled()
            assert waiter is not None and not waiter.wake.done()
            assert await coordinator.claim(["standard"], "another-away", host_id="away") is None
            picked = await coordinator.claim(["standard"], "check", host_id="home", kind="check")
            assert picked is not None and picked.theory == "pkg:repeat"
        elif outcome == "own-grant":
            assert waiter is not None and not waiter.wake.done()
            assert coordinator.made_ready == made_ready
    finally:
        tasks = [task for task in (parked, saver) if task is not None]
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
    if outcome == "away-grant":
        summary = await coordinator.check_summary(now - timedelta(minutes=1), datetime.now(UTC))
        assert summary.dispatch["target_busy" if busy else "target_full"] == 1


@pytest.mark.parametrize("during_checkout", [False, True])
async def test_drain_during_claim_leaves_recheck_available_to_sibling(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, during_checkout: bool,
) -> None:
    await save_repeat(http, cache)
    now = coordinator.clock()
    coordinator.clock = lambda: now
    coordinator.settings.claim_ranking_seconds = 30
    for worker in ("draining", "sibling"):
        coordinator.report_worker("home", worker, ["standard"], kind="check", host_workers=16)
    await submit_as(http, "edit", "repeat")
    await submit(http, ["unrelated"], probe="false")

    def drain(*_args: object) -> None:
        coordinator.report_worker("home", "draining", ["standard"], kind="check", draining=True)

    async def report_drain_during_claim() -> bool:
        drain()
        return False

    if during_checkout:
        assert await coordinator.claim(
            ["standard"], "draining", host_id="home", kind="check", disconnected=AsyncMock(return_value=True),
        ) is None

        def watch_action_locks(_conn, statement, *_args: object) -> None:
            assert statement is not sql.CLAIM_ACTION

        with (
            sql_listener(coordinator.engine.sync_engine, "checkout", drain),
            sql_listener(coordinator.engine.sync_engine, "before_execute", watch_action_locks),
        ):
            assert await coordinator.claim(["standard"], "draining", host_id="home", kind="check") is None
    else:
        assert await coordinator.claim(
            ["standard"], "draining", host_id="home", kind="check", disconnected=report_drain_during_claim,
        ) is None
    sibling = await coordinator.claim(["standard"], "sibling", host_id="home", kind="check")
    assert sibling is not None and sibling.theory == "pkg:repeat"


@pytest.mark.parametrize("with_replacement", [False, True])
@pytest.mark.parametrize("release_at", ["disconnect-check", "checkout"])
async def test_claim_reselects_when_a_release_drops_its_ranking(
    http: httpx.AsyncClient, coordinator: Coordinator, with_replacement: bool, release_at: str,
) -> None:
    coordinator.settings.claim_ranking_seconds = 3600
    coordinator.settings.run_slots = 0
    await submit(http, ["normal"])
    assert await coordinator.claim(["standard"], "disconnected", disconnected=AsyncMock(return_value=True)) is None
    released = False

    async def release_priority() -> None:
        await submit(http, ["urgent"], priority=1)
        if with_replacement:
            assert await coordinator.claim(
                ["standard"], "ranking-reader", disconnected=AsyncMock(return_value=True),
            ) is None

    async def disconnected() -> bool:
        nonlocal released
        if release_at == "disconnect-check" and not released:
            released = True
            await release_priority()
        return False

    def at_checkout(connection: sa.engine.AdaptedConnection, *_args: object) -> None:
        nonlocal released
        if release_at == "checkout" and not released:
            released = True
            connection.run_async(lambda _: release_priority())

    with sql_listener(coordinator.engine.sync_engine, "checkout", at_checkout):
        picked = await coordinator.claim(["standard"], "worker", disconnected=disconnected)
    assert picked is not None and picked.theory == "pkg:urgent"


@pytest.mark.parametrize("held", [True, False])
async def test_ready_count_tracks_check_grants_by_hold_not_worker_kind(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, held: bool,
) -> None:
    await save_repeat(http, cache)
    home = asdict(make_host_report("home"))
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=16)
    now = coordinator.clock()
    coordinator.clock = lambda: now
    await submit_as(http, "edit", "repeat", priority=1)
    await submit(http, ["unrelated"], probe="false")
    if not held:
        now = await database_now(coordinator.engine) + timedelta(seconds=1)
    await coordinator.queue()
    assert coordinator.ready_builds == coordinator.claimable["standard"] == (1 if held else 2)
    if held:
        picked = await claim(http, worker="home-ordinary", host=home)
    else:
        picked = await claim(http, worker="check", kind="check", host_workers=16, host={"id": "home"})
    assert picked is not None and picked["theory"] == "pkg:repeat"
    assert coordinator.ready_builds == coordinator.claimable["standard"] == 1


async def test_silent_workers_release_finished_room_at_the_stop_deadline(
    http: httpx.AsyncClient, coordinator: Coordinator,
) -> None:
    home = asdict(make_host_report("home"))
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=1)
    await submit(http, ["filling"], probe="false")
    filling = await claim(http, worker="filling", host=home)
    done = coordinator.clock()
    coordinator.clock = lambda: done
    assert (await complete(http, filling["attempt_token"], result("filling", "failed", "proof"))).is_success
    await submit(http, ["next"], probe="false")
    coordinator.clock = lambda: done + timedelta(seconds=121, milliseconds=999)
    assert await claim(http, worker="other", host=home) is None
    coordinator.clock = lambda: done + timedelta(seconds=122)
    assert (await claim(http, worker="other", host=home))["theory"] == "pkg:next"


@pytest.mark.parametrize("polling", [True, False], ids=["claiming", "waiting-for-memory"])
async def test_restart_recovers_check_host_room_from_a_worker_that_never_leased(
    http: httpx.AsyncClient, coordinator: Coordinator, polling: bool,
) -> None:
    home = asdict(make_host_report("home"))
    now = coordinator.clock()
    start = now - timedelta(seconds=150)
    coordinator.clock = lambda: start
    await coordinator.record_startup()
    if polling:
        coordinator.clock = lambda: now
        assert await claim(http, worker="check", host={"id": "home"}, kind="check", host_workers=1) is None
        await coordinator.flush_spans()
    else:
        body = {"worker": "check", "tier": "standard", "host": {"id": "home"}, "kind": "check", "host_workers": 1}
        for seconds in range(0, 151, 10):
            at = start + timedelta(seconds=seconds)
            coordinator.clock = lambda at=at: at
            assert (await http.post("/v1/work/report", json=body, headers=WORKER)).is_success
            await coordinator.flush_spans()
    await submit(http, ["filling", "next"], probe="false")
    assert await claim(http, worker="filling", host=home) is not None
    restarted = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    await restarted.record_startup()
    transport = Settled(app_module.create_app(restarted, restarted.settings), restarted)
    async with httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as client:
        assert await claim(client, worker="other", host=home) is None
        assert (await claim(client, worker="filling", host=home))["theory"] == "pkg:next"


@pytest.mark.parametrize("reported", [True, False], ids=["late-log", "expired"])
async def test_restart_distinguishes_a_revoked_result_from_an_expired_lease(
    http: httpx.AsyncClient, coordinator: Coordinator, reported: bool,
) -> None:
    home = asdict(make_host_report("home"))
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=1)
    await submit(http, ["stop"], probe="false")
    running = await claim(http, worker="running", host=home)
    token = UUID(running["attempt_token"])
    assert (await http.post(f"/v1/batches/{running['batch_id']}/cancel", headers=CLIENT)).is_success
    if reported:
        now = coordinator.clock()
        batch_id = UUID(running["batch_id"])
        cancelled = now - timedelta(seconds=40)
        async with coordinator.engine.begin() as conn:
            await conn.execute(records.batches.update().where(records.batch_id == batch_id).values(ended_at=cancelled))
            await conn.execute(records.attempts.update().where(records.attempt_token == token).values(ended_at=cancelled))
        assert (await complete(http, str(token), result("stop", "failed", "unavailable"))).is_success
        restart_at = now + timedelta(seconds=90)
    else:
        deadline = coordinator.clock() - timedelta(seconds=coordinator.settings.lease_seconds + 3)
        async with coordinator.engine.begin() as conn:
            await conn.execute(records.leases.update().where(records.lease_token == token).values(expires_at=deadline))
            await conn.execute(records.attempts.update().where(records.attempt_token == token).values(ended_at=deadline))
        await coordinator.expire_leases()
        restart_at = coordinator.clock()
    await submit(http, ["next"], probe="false")
    restarted = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    restarted.clock = lambda: restart_at
    await restarted.record_startup()
    restarted.report_worker("home", "check", ["standard"], kind="check", host_workers=1)
    transport = Settled(app_module.create_app(restarted, restarted.settings), restarted)
    async with httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as client:
        picked = await claim(client, worker="other", host=home)
        if reported:
            assert picked is None
            picked = await claim(client, worker="running", host=home)
        assert picked is not None and picked["theory"] == "pkg:next"


async def test_ordinary_drain_does_not_change_fleet_ranking(coordinator: Coordinator) -> None:
    coordinator.report_host(make_host_report("home"))
    coordinator.report_worker("home", "ordinary", ["high", "standard"])
    ranked = coordinator._burst_ranks(coordinator.clock())
    kept = coordinator._kept_hosts(1, "high")
    assert ranked == {"home": 0} and kept == {"home"}
    coordinator.report_worker("home", "ordinary", ["high", "standard"], draining=True)
    assert coordinator._burst_ranks(coordinator.clock()) == ranked
    assert coordinator._kept_hosts(1, "high") == kept
