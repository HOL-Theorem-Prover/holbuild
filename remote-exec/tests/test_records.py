"""Fleet records preserve the observable queue and check outcomes."""

import asyncio
import json
import os
import sys
from collections.abc import AsyncIterator, Callable, Coroutine
from contextlib import asynccontextmanager
from dataclasses import asdict, dataclass
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Literal
from uuid import UUID

import httpx
import pytest
import sqlalchemy as sa
from sqlalchemy.ext.asyncio import AsyncConnection
from sqlalchemy.engine.interfaces import DBAPICursor

from helpers import (
    CLIENT,
    WORKER,
    FakeCache,
    ac_key,
    batch_text,
    claim,
    claim_all,
    claim_named,
    claim_on,
    complete,
    complete_built,
    input_key,
    make_host_report,
    published,
    result,
    run_on,
    set_attempt_wait,
    sql_listener,
    submit,
    submit_text,
    watch_batch_turn,
)
from remote_exec.app import create_app
from remote_exec.coordinator import Coordinator
from remote_exec.coordinator import records as r
from remote_exec.coordinator import sql
from remote_exec.coordinator.export import (
    ActionEventRow,
    ActionRow,
    AttemptRow,
    BatchRow,
    CoordinatorCoverage,
    EdgeRow,
    ExportRow,
    FleetSpanRow,
    ObservationGapRow,
    ProcessEpochRow,
    export_attempts,
)
from remote_exec.memory_shadow import MemoryReading, memory_gate

CHECKOUT = "b" * 64
NOW = datetime(2026, 12, 1, tzinfo=UTC)
GIB = 1 << 30


async def export(coordinator: Coordinator, since: datetime = NOW, until: datetime | None = None) -> list[ExportRow]:
    return [row async for row in export_attempts(coordinator.engine, since, until or datetime.now(UTC))]


async def attempts(coordinator: Coordinator) -> dict[UUID, AttemptRow]:
    return {row.attempt_token: row for row in await export(coordinator) if isinstance(row, AttemptRow)}


async def summary(http: httpx.AsyncClient, since: datetime) -> httpx.Response:
    return await http.get(
        "/v1/checks/summary",
        params={"since": since.isoformat(), "until": datetime.now(UTC).isoformat()},
        headers=CLIENT,
    )


@pytest.mark.parametrize("size", (1, 2))
@pytest.mark.parametrize("probe", ("true", "false", None))
@pytest.mark.parametrize("action_class", ("build", "run"))
async def test_probe_mark_is_resolved_once(
    http: httpx.AsyncClient, coordinator: Coordinator, size: int, probe: str | None, action_class: str
) -> None:
    params = {"class": action_class}
    if probe is not None:
        params["probe"] = probe
    batch_id = await submit_text(http, batch_text([str(i) for i in range(size)]), params=params, checkout=CHECKOUT)
    expected = (
        {"true": "client", "false": None, None: "shape"}[probe] if size == 1 and action_class == "build" else None
    )
    batch = next(item for item in await export(coordinator) if isinstance(item, BatchRow))
    assert str(batch.id) == batch_id
    assert (batch.check_mark, batch.checkout) == (expected, CHECKOUT)


@pytest.mark.parametrize("preferred_available", (True, False))
async def test_preferred_run_host_preserves_checkout(
    http: httpx.AsyncClient, coordinator: Coordinator, preferred_available: bool
) -> None:
    now = coordinator.clock()
    coordinator.clock = lambda: now
    batch_id = await submit_text(
        http, batch_text(["producer"]), params={"class": "run", "preferred_host": "saver"}, checkout=CHECKOUT
    )
    away = asdict(make_host_report("away"))
    assert await claim(http, host=away) is None
    if preferred_available:
        lease = await claim_on(http, "saver")
    else:
        now += timedelta(seconds=1)
        lease = await claim(http, host=away)
    assert lease is not None
    assert (lease["batch_id"], lease["checkout"]) == (batch_id, CHECKOUT)


@pytest.mark.parametrize("away", (False, True))
@pytest.mark.parametrize("restart", ("never", "before_save", "after_save"))
@pytest.mark.parametrize("marked_saver", (False, True))
async def test_summary_uses_persistent_saver_and_check_seeds_after_restart(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, away: bool, restart: str, marked_saver: bool
) -> None:
    first = await run_on(http, cache, "saver", "first", "theory", None, saves=False, checkout=CHECKOUT)
    await submit_text(
        http,
        batch_text(["save"], theories={"save": "theory"}),
        params={"probe": "true" if marked_saver else "false"},
        checkout=CHECKOUT,
    )
    saving = await claim_on(http, "saver")
    saver = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    transport = httpx.ASGITransport(app=create_app(saver, saver.settings))
    async with httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as restarted:
        writer = restarted if restart == "before_save" else http
        token = saving["attempt_token"]
        cache.keys.add(ac_key("save"))
        record = result("save", "built", checkpoint_target="true", phase_ms="resctxn:1", start_memory=f"{8 * GIB},0.1")
        assert (await complete(writer, token, record)).status_code == 200
        await saver.released()
        since = datetime.now(UTC)
        await submit_text(http, batch_text(["repeat"], theories={"repeat": "theory"}), checkout=CHECKOUT)
        claimant = restarted if restart != "never" else http
        leased = await claim_on(claimant, "away" if away else "saver")
        assert leased["checkout"] == CHECKOUT
        await set_attempt_wait(coordinator.engine, leased["attempt_token"], timedelta(milliseconds=100))
        await complete_built(claimant, cache, leased["attempt_token"], "repeat")
        await saver.released()
        data = await summary(http, since)

    assert data.status_code == 200, data.text
    report = data.json()
    assert report["checks"] == report["shape_checks"] == report["rechecks"] == 1
    assert report["hits"] == int(not away)
    assert sum(report["misses"].values()) == int(away)
    assert (report["first_wait"]["median_seconds"] is None) == (restart == "never")
    assert (report["recheck_wait"]["median_seconds"] is not None) == (restart == "never")
    assert CHECKOUT not in data.text and "saver" not in data.text and "pkg:theory" not in data.text
    assert (await http.get("/v1/checks/summary", headers=WORKER)).status_code in (401, 403)
    assert (await http.get("/v1/checks/export", headers=CLIENT)).status_code == 404

    rows = await export(coordinator, since)
    seeds = {row.type: str(row.attempt_token) for row in rows if row.type in ("saving_seed", "check_seed")}
    assert seeds == {"saving_seed": token, "check_seed": token if marked_saver else first}
    saved = (await attempts(coordinator))[UUID(token)]
    assert saved.saved and saved.resume_kind == "context" and saved.start_mem_available == 8 * GIB
    assert saved.start_read_at < saved.ended_at


async def test_summary_counts_a_save_without_a_host_as_a_miss(http: httpx.AsyncClient, cache: FakeCache) -> None:
    await submit_text(http, batch_text(["save"], theories={"save": "theory"}), checkout=CHECKOUT)
    saver = (await claim(http))["attempt_token"]
    cache.keys.add(ac_key("save"))
    assert (await complete(http, saver, result("save", "built", checkpoint_target="true"))).is_success

    since = datetime.now(UTC)
    await submit_text(http, batch_text(["repeat"], theories={"repeat": "theory"}), checkout=CHECKOUT)
    token = (await claim(http))["attempt_token"]
    await complete_built(http, cache, token, "repeat")

    data = await summary(http, since)
    assert data.is_success, data.text
    report = data.json()
    assert report["rechecks"] == 1
    assert report["hits"] == report["no_saved_state"] == 0
    assert report["misses"] == {"forgotten": 1}


async def test_export_check_seed_survives_an_in_flight_check_retry(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache
) -> None:
    older = await run_on(http, cache, "home", "previous", "theory", None, saves=True, checkout=CHECKOUT)
    await submit_text(http, batch_text(["repeat"], theories={"repeat": "theory"}), checkout=CHECKOUT)
    before = (await claim_on(http, "home"))["attempt_token"]
    await expire(coordinator, UUID(before), seconds=1000)
    await coordinator.expire_leases()
    await coordinator.release()
    since = datetime.now(UTC)
    after = (await claim_on(http, "home"))["attempt_token"]
    await complete_built(http, cache, after, "repeat")
    rows = await export(coordinator, since)
    assert {str(row.attempt_token) for row in rows if row.type == "attempt"} == {before, after}
    assert {row.type: str(row.attempt_token) for row in rows if row.type in ("saving_seed", "check_seed")} == {
        "saving_seed": older,
        "check_seed": older,
    }


@pytest.mark.parametrize(
    ("gap", "covered"),
    [
        (timedelta(0), False),
        (timedelta(seconds=30), True),
        (timedelta(minutes=30), True),
        (timedelta(minutes=30, microseconds=1), False),
    ],
)
async def test_peer_finished_check_supplies_later_coverage_and_export_seed(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    cache: FakeCache,
    gap: timedelta,
    covered: bool,
) -> None:
    original = batch_text(["save"], theories={"save": "theory"})
    await submit_text(http, original, params={"probe": "false"}, checkout=CHECKOUT)
    saver = (await claim_on(http, "home"))["attempt_token"]
    peer = UUID(await submit_text(http, original, params={"probe": "true"}, checkout=CHECKOUT))
    cache.keys.add(ac_key("save"))
    assert (await complete(http, saver, result("save", "built", checkpoint_target="true"))).is_success
    assert (await http.get(f"/v1/batches/{peer}", headers=CLIENT)).json()["state"] == "done"

    since = datetime.now(UTC)
    await submit_text(http, batch_text(["repeat"], theories={"repeat": "theory"}), checkout=CHECKOUT)
    leased = (await claim_on(http, "home"))["attempt_token"]
    await set_attempt_wait(coordinator.engine, leased, timedelta(milliseconds=100))
    await complete_built(http, cache, leased, "repeat")
    peer_at = (await attempts(coordinator))[UUID(leased)].leased_at - gap
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            sa.text(
                "UPDATE batches SET created_at = CAST(:at AS timestamptz) - interval '1 second', "
                "ended_at = :at WHERE id = :id"
            ),
            {"at": peer_at, "id": peer},
        )
        await conn.execute(
            sa.text("UPDATE action_events SET at = :at WHERE batch_id = :id AND kind = 'finished_by_peer'"),
            {"at": peer_at, "id": peer},
        )

    data = await summary(http, since)
    assert data.is_success, data.text
    report = data.json()
    assert report["rechecks"] == report["hits"] == int(covered)
    rows = await export(coordinator, since)
    assert [row.batch_id for row in rows if row.type == "check_seed"] == ([peer] if gap else [])
    assert next(row for row in rows if row.type == "saving_seed").attempt_token == UUID(saver)


@pytest.mark.parametrize("end", ("done", "cancelled", "failed"))
async def test_batch_end_and_revocations_survive_lease_cleanup(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, end: str
) -> None:
    batch_id = await submit(http, ["a", "b"], fail_fast="true")
    a = await claim(http)
    b = await claim(http)
    a, b = sorted((a, b), key=lambda row: row["theory"])
    if end == "cancelled":
        assert (await http.post(f"/v1/batches/{batch_id}/cancel", headers=CLIENT)).is_success
    elif end == "failed":
        assert (await complete(http, a["attempt_token"], result("a", "failed", "proof"))).is_success
    else:
        await complete_built(http, cache, a["attempt_token"], "a")
        await complete_built(http, cache, b["attempt_token"], "b")

    rows = await export(coordinator)
    batch = next(row for row in rows if isinstance(row, BatchRow))
    assert batch.state == end and batch.ended_at is not None
    before = next(row for row in rows if isinstance(row, AttemptRow) and str(row.attempt_token) == b["attempt_token"])
    if end != "done":
        await expire(coordinator, before.attempt_token, seconds=1000)
        await coordinator.expire_leases()
        after = (await attempts(coordinator))[before.attempt_token]
        assert before == after
        assert before.outcome == "revoked" and before.left_state == "cancelled"


@pytest.mark.parametrize("withdraw", [False, True], ids=["live-outline", "withdrawn-outline"])
async def test_failed_parent_refunds_its_ahead_child_once(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    withdraw: bool,
) -> None:
    batch_id = UUID(await submit(http, ["parent", "child"], [("child", "parent")], speculative_loading=1))
    parent = await claim_named(http, "parent")
    assert (await http.post(f"/v1/work/{parent}/outlined", headers=WORKER)).status_code == 204
    child = await claim(http, ahead=True)
    assert child is not None and child["theory"] == "pkg:child" and child["pipeline"]
    token = child["attempt_token"]
    if withdraw:
        assert (await http.post(f"/v1/work/{parent}/outline-withdrawn", headers=WORKER)).status_code == 204
    assert (await complete(http, parent, result("parent", "failed", "proof"))).is_success

    status = await coordinator.get(batch_id)
    assert status is not None and status.state == "failed"
    action = next(action for action in status.actions if action.input_key == input_key("child"))
    row = (await attempts(coordinator))[UUID(token)]
    assert action.state == "cancelled" and row.outcome == "revoked"
    assert (action.attempts, row.counted, row.left_state) == (0, "none", "waiting" if withdraw else "cancelled")
    assert (await http.post(f"/v1/work/{token}/heartbeat", headers=WORKER)).status_code == 409


async def test_failed_requeued_parent_keeps_its_plain_child_counted(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    cache: FakeCache,
) -> None:
    batch_id = UUID(await submit(http, ["a", "b", "c"], [("b", "a"), ("c", "a")]))
    await complete_built(http, cache, await claim_named(http, "a"), "a")
    tokens = await claim_all(http, 2)
    cache.keys.discard(ac_key("a"))
    missing = result("c", "failed", "input-missing", missing=f"theory {input_key('a')}")
    assert (await complete(http, tokens["c"], missing)).is_success
    retry = await claim_named(http, "a")
    assert (await complete(http, retry, result("a", "failed", "proof"))).is_success

    status = await coordinator.get(batch_id)
    assert status is not None and status.state == "failed"
    assert {action.theory: action.state for action in status.actions} == {
        "pkg:a": "failed",
        "pkg:b": "cancelled",
        "pkg:c": "cancelled",
    }
    assert next(action.attempts for action in status.actions if action.input_key == input_key("b")) == 1
    row = (await attempts(coordinator))[UUID(tokens["b"])]
    assert (row.outcome, row.counted, row.left_state) == ("revoked", "attempt", "cancelled")
    assert (await http.post(f"/v1/work/{tokens['b']}/heartbeat", headers=WORKER)).status_code == 409
    assert (await complete(http, tokens["b"], result("b", "built"))).status_code == 409


async def test_ahead_action_reporting_a_failed_missing_input_keeps_its_attempt(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
) -> None:
    batch_id = UUID(await submit(http, ["parent", "child", "missing"], [("child", "parent")], speculative_loading=1))
    roots = await claim_all(http, 2)
    assert (await complete(http, roots["missing"], result("missing", "failed", "proof"))).is_success
    assert (await http.post(f"/v1/work/{roots['parent']}/outlined", headers=WORKER)).status_code == 204
    child = await claim(http, ahead=True)
    assert child is not None and child["theory"] == "pkg:child" and child["pipeline"]
    missing = result("child", "failed", "input-missing", missing=f"theory {input_key('missing')}")
    assert (await complete(http, child["attempt_token"], missing)).is_success

    status = await coordinator.get(batch_id)
    assert status is not None
    action = next(action for action in status.actions if action.input_key == input_key("child"))
    assert (action.state, action.attempts) == ("cancelled", 1)
    row = (await attempts(coordinator))[UUID(child["attempt_token"])]
    assert (row.outcome, row.counted, row.left_state) == ("input-missing", "attempt", "cancelled")


async def expire(coordinator: Coordinator, token: UUID, *, seconds: float = 0) -> datetime:
    async with coordinator.engine.begin() as conn:
        return await conn.scalar(
            sa.text(
                "UPDATE leases SET expires_at = now() - CAST(:age AS interval) WHERE attempt_token = :token RETURNING expires_at"
            ),
            {"age": timedelta(seconds=seconds), "token": token},
        )


@pytest.mark.parametrize("cleanup", ("none", "sweep", "cancel"))
async def test_release_time_for_an_identical_peer_includes_unswept_expiry(
    http: httpx.AsyncClient, coordinator: Coordinator, cleanup: str
) -> None:
    owner = await submit(http, ["a"])
    first = UUID(await claim_named(http, "a"))
    peer = await submit(http, ["a"], priority=10)
    ended = await expire(coordinator, first)
    if cleanup == "cancel":
        assert (await http.post(f"/v1/batches/{owner}/cancel", headers=CLIENT)).is_success
    if cleanup != "none":
        await coordinator.expire_leases()
    claimed = await claim(http)
    assert claimed["batch_id"] == peer
    recorded = (await attempts(coordinator))[UUID(claimed["attempt_token"])]
    assert recorded.ready_at == ended
    if cleanup != "none":
        assert (await attempts(coordinator))[first].expired_at == ended


async def test_worker_decline_keeps_own_ready_time_and_releases_peers(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    owner = await submit(http, ["a"], priority=2)
    first = await claim_named(http, "a")
    peer = await submit(http, ["a"])
    assert (await complete(http, first, result("a", "failed", "declined"))).is_success
    own = await claim(http)
    assert own["batch_id"] == owner
    rows = await attempts(coordinator)
    assert rows[UUID(own["attempt_token"])].ready_at == rows[UUID(first)].ready_at
    assert rows[UUID(first)].counted == "none"
    assert (await http.post(f"/v1/batches/{owner}/cancel", headers=CLIENT)).is_success
    other = await claim(http)
    assert other["batch_id"] == peer
    rows = await attempts(coordinator)
    assert rows[UUID(other["attempt_token"])].ready_at == rows[UUID(own["attempt_token"])].ended_at


@pytest.mark.parametrize(
    ("available", "age", "starts", "want"),
    [
        (5 * GIB, 10, 0, "under_floor"),
        (8 * GIB, 10, 1, "starting_charges"),
        (9 * GIB, 30, 1, "pass"),
        (9 * GIB, 31, 0, "no_evidence"),
        (9 * GIB, -1, 0, "no_evidence"),
    ],
)
def test_memory_shadow_uses_only_readings_at_or_before_the_gate(
    available: int, age: int, starts: int, want: str
) -> None:
    assert memory_gate(NOW, MemoryReading(NOW - timedelta(seconds=age), available), starts) == want


async def test_start_reading_and_publication_are_independent(
    http: httpx.AsyncClient,
    cache: FakeCache,
    coordinator: Coordinator,
) -> None:
    before = datetime.now(UTC)
    waiting = asyncio.create_task(claim(http, host={"id": "h", "mem_available": 10 * GIB}, wait_s=10))
    try:
        async with asyncio.timeout(5):
            while not coordinator.claim_waiters:
                await asyncio.sleep(0.01)
        parked = datetime.now(UTC)
        await submit(http, ["check"])
        assigned = await waiting
    finally:
        waiting.cancel()
    just_claimed = (await attempts(coordinator))[UUID(assigned["attempt_token"])]
    assert (
        just_claimed.claim_mem_available == 10 * GIB
        and before <= just_claimed.claim_read_at <= parked < just_claimed.leased_at
    )
    assert just_claimed.start_read_at is None
    cache.keys.add(ac_key("check"))
    age = timedelta(seconds=30)
    record = result("check", "built", checkpoint_target="true", start_memory=f"{9 * GIB},{age.total_seconds()}")
    sent = datetime.now(UTC)
    assert (await complete(http, assigned["attempt_token"], record)).is_success
    received = datetime.now(UTC)
    await published(http, assigned["attempt_token"], False)
    finished = (await attempts(coordinator))[just_claimed.attempt_token]
    assert finished.saved and finished.published_ok is False
    assert finished.start_mem_available == 9 * GIB
    assert sent - age <= finished.start_read_at <= received - age
    assert finished.ended_at > finished.start_read_at and finished.published_at >= finished.ended_at


async def test_failed_publication_record_does_not_keep_the_upload_hold(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    cache: FakeCache,
) -> None:
    await coordinator.record_startup()
    token = await run_on(http, cache, "home", "save", "check", None, pending=True)
    assert coordinator.locality.pending_registered == 1
    async with reject_record_write(coordinator, "published_at"):
        await published(http, token)
        assert coordinator.locality.pending_finished == 1
    await coordinator.flush_spans()
    gap = next(row for row in await export(coordinator) if isinstance(row, ObservationGapRow))
    assert gap.attempt_token == UUID(token) and gap.reason == "publication"


@asynccontextmanager
async def reject_record_write(
    coordinator: Coordinator,
    column: Literal["published_at", "outlined_at"],
) -> AsyncIterator[None]:
    async with coordinator.engine.begin() as conn:
        await conn.execute(sa.text(f"ALTER TABLE attempts ADD CONSTRAINT blocked_record CHECK ({column} IS NULL)"))
    try:
        yield
    finally:
        async with coordinator.engine.begin() as conn:
            await conn.execute(sa.text("ALTER TABLE attempts DROP CONSTRAINT blocked_record"))


async def test_failed_outline_record_does_not_block_load_ahead(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
) -> None:
    await coordinator.record_startup()
    await submit(http, ["a", "b", "c"], [("b", "a"), ("c", "b")], speculative_loading=1)
    await claim_named(http, "a")
    b = await claim(http, ahead=True)
    assert b is not None and b["theory"] == "pkg:b"
    assert await claim(http, ahead=True) is None
    async with reject_record_write(coordinator, "outlined_at"):
        assert (await http.post(f"/v1/work/{b['attempt_token']}/outlined", headers=WORKER)).is_success
        c = await claim(http, ahead=True)
        assert c is not None and c["theory"] == "pkg:c"
    await coordinator.flush_spans()
    gap = next(row for row in await export(coordinator) if isinstance(row, ObservationGapRow))
    assert gap.attempt_token == UUID(b["attempt_token"]) and gap.reason == "outline"


async def test_wait_quiet_gone_and_uncertified_spans(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
) -> None:
    now = datetime.now(UTC)
    coordinator.clock = lambda: now
    await coordinator.record_startup()
    since = now
    coordinator.report_host(make_host_report("h", disk_free=1))
    await coordinator.flush_spans()
    coordinator.report_host(make_host_report("h"))
    assert await claim(http, worker="w", host={"id": "h"}) is None
    now += timedelta(seconds=16)
    await coordinator.flush_spans()
    now += timedelta(seconds=120)
    coordinator.report_worker("h", "still-here", ["standard"])
    now += timedelta(seconds=16)
    await coordinator.flush_spans()
    through = now
    now += timedelta(seconds=1)

    async def window() -> tuple[bool, list[ProcessEpochRow], list[FleetSpanRow]]:
        rows = [row async for row in export_attempts(coordinator.engine, since, now)]
        return (
            next(row.incomplete for row in rows if isinstance(row, CoordinatorCoverage)),
            [row for row in rows if isinstance(row, ProcessEpochRow)],
            [row for row in rows if isinstance(row, FleetSpanRow)],
        )

    incomplete, epochs, delayed = await window()
    assert incomplete and epochs[0].last_alive_at == through and not epochs[0].stopped_cleanly
    assert [row.worker for row in delayed if row.cut] == ["still-here"]
    assert {row.state for row in delayed} == {"quarantined", "waiting", "quiet", "gone"}
    departure = next(row for row in delayed if row.state == "gone")
    assert departure.worker == "w" and departure.ended_at == departure.started_at

    # Starting another coordinator cannot distinguish a delayed flush from a lost one.
    other = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    other.clock = lambda: now
    await other.record_startup()
    assert (await window())[2] == delayed
    await coordinator.flush_spans()
    incomplete, epochs, resumed = await window()
    assert incomplete and len(epochs) == 2
    assert all(epoch.last_alive_at == now for epoch in epochs)
    assert not any(row.cut for row in resumed)

    await coordinator.flush_spans(stopping=True)
    incomplete, epochs, stopped = await window()
    assert incomplete and [epoch.stopped_cleanly for epoch in epochs] == [True, False]
    assert all(row.ended_at is not None and not row.cut for row in stopped)


async def test_failed_span_flush_retains_observations_and_the_previous_watermark(
    coordinator: Coordinator,
) -> None:
    now = datetime.now(UTC)
    coordinator.clock = lambda: now
    await coordinator.record_startup()
    since = now
    coordinator.report_worker("h", "w", ["standard"])
    now += timedelta(seconds=16)

    async with coordinator.engine.begin() as conn:
        await conn.execute(
            sa.text("ALTER TABLE fleet_spans ADD CONSTRAINT blocked_span CHECK (kind NOT LIKE 'ordinary@%')")
        )
    try:
        with pytest.raises(sa.exc.IntegrityError):
            await coordinator.flush_spans()
    finally:
        async with coordinator.engine.begin() as conn:
            await conn.execute(sa.text("ALTER TABLE fleet_spans DROP CONSTRAINT blocked_span"))

    before = [row async for row in export_attempts(coordinator.engine, since, now)]
    assert next(row.last_alive_at for row in before if isinstance(row, ProcessEpochRow)) == since
    assert next(row.incomplete for row in before if isinstance(row, CoordinatorCoverage))
    assert not any(isinstance(row, FleetSpanRow) for row in before)

    await coordinator.flush_spans()
    after = [row async for row in export_attempts(coordinator.engine, since, now)]
    assert next(row.last_alive_at for row in after if isinstance(row, ProcessEpochRow)) == now
    assert not next(row.incomplete for row in after if isinstance(row, CoordinatorCoverage))
    span = next(row for row in after if isinstance(row, FleetSpanRow))
    assert span.started_at == now and span.state == "quiet" and not span.cut


async def test_span_closure_on_one_coordinator_leaves_the_other_open(coordinator: Coordinator) -> None:
    now = datetime.now(UTC)
    other = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    for server in (coordinator, other):
        server.clock = lambda: now
        await server.record_startup()
        server.report_worker("h", "w", ["standard"])
    since = now
    now += timedelta(seconds=16)
    for server in (coordinator, other):
        await server.flush_spans()
    now += timedelta(seconds=1)
    await coordinator.flush_spans(stopping=True)
    await other.flush_spans()
    rows = [row async for row in export_attempts(coordinator.engine, since, now)]
    spans = [row for row in rows if isinstance(row, FleetSpanRow)]
    assert len({row.process_id for row in spans}) == len(spans) == 2
    assert sum(row.ended_at == now for row in spans) == 1
    assert sum(row.ended_at is None for row in spans) == 1
    assert not any(row.cut for row in spans)
    assert any(row.incomplete for row in rows if isinstance(row, CoordinatorCoverage))


async def test_export_scopes_earlier_replica_overlap_to_inherited_outlines(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    await coordinator.record_startup()
    other = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    await other.record_startup()
    await submit(http, ["parent", "child"], [("child", "parent")], speculative_loading=1)
    token = UUID(await claim_named(http, "parent"))
    assert (await http.post(f"/v1/work/{token}/outlined", headers=WORKER)).is_success
    await coordinator.flush_spans(stopping=True)

    since = datetime.now(UTC)
    await other.flush_spans()
    first = [row async for row in export_attempts(other.engine, since, since)]
    assert not next(row.incomplete for row in first if isinstance(row, CoordinatorCoverage))
    gap = next(row for row in first if isinstance(row, ObservationGapRow))
    assert gap.attempt_token == token and gap.reason == "outline_overlap"
    with pytest.raises(AssertionError, match="uncertain outline"):
        rebuild(first, since)

    transport = httpx.ASGITransport(app=create_app(other, other.settings))
    async with httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as new_http:
        assert (await new_http.post(f"/v1/work/{token}/outlined", headers=WORKER)).is_success
    again, restored = await queue_at(other)
    await other.flush_spans()
    assert rebuild(await export(other, again, again), again) == restored
    assert restored.outlined == {token}

    await expire(other, token)
    since, live = await queue_at(other)
    await other.flush_spans()
    later = [row async for row in export_attempts(other.engine, since, since)]
    assert not next(row.incomplete for row in later if isinstance(row, CoordinatorCoverage))
    assert not any(isinstance(row, ObservationGapRow) for row in later)
    assert rebuild(later, since) == live


async def test_export_rejects_replay_after_an_unclean_predecessor(coordinator: Coordinator) -> None:
    await coordinator.record_startup()
    restarted = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    await restarted.record_startup()
    since = datetime.now(UTC)
    await restarted.flush_spans()
    rows = await export(restarted, since, since)
    earlier = next(row for row in rows if isinstance(row, ProcessEpochRow))
    coverage = next(row for row in rows if isinstance(row, CoordinatorCoverage))
    assert coverage.uncertified_prior == [earlier.process_id]
    with pytest.raises(AssertionError, match="uncertified replay time"):
        rebuild(rows, since)


async def test_span_retention_keeps_old_open_spans_of_flushing_processes(coordinator: Coordinator) -> None:
    start = datetime.now(UTC) - timedelta(days=8)
    now = start
    coordinator.clock = lambda: now
    abandoned = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    abandoned.clock = lambda: now
    await coordinator.record_startup()
    await abandoned.record_startup()
    for server, host in ((coordinator, "active"), (abandoned, "abandoned")):
        server.report_host(make_host_report(host, disk_free=1))
        await server.flush_spans()

    now = datetime.now(UTC)
    coordinator.report_host(make_host_report("active", disk_free=1))
    await coordinator.flush_spans()
    await coordinator.delete_expired()
    spans = [row for row in await export(coordinator, now, now) if isinstance(row, FleetSpanRow)]
    assert [(span.host, span.state, span.started_at, span.ended_at) for span in spans] == [
        ("active", "quarantined", start, None)
    ]


async def test_app_does_not_serve_until_its_startup_marker_commits(coordinator: Coordinator) -> None:
    app = create_app(coordinator, coordinator.settings)
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            sa.text("ALTER TABLE fleet_spans ADD CONSTRAINT blocked_start CHECK (kind <> 'coordinator')")
        )
    try:
        with pytest.raises(sa.exc.IntegrityError):
            async with app.router.lifespan_context(app):
                pytest.fail("the coordinator served without a startup marker")
    finally:
        async with coordinator.engine.begin() as conn:
            await conn.execute(sa.text("ALTER TABLE fleet_spans DROP CONSTRAINT blocked_start"))


@dataclass
class QueueAction:
    state: str
    tier: str
    attempts: int = 0
    interruptions: int = 0
    parents: int = 0


@dataclass
class Queue:
    actions: dict[tuple[UUID, str], QueueAction]
    leases: set[UUID]
    outlined: set[UUID]
    edges: set[tuple[UUID, str, str]]


def rebuild(rows: list[ExportRow], at: datetime) -> Queue:
    cohort = [row for row in rows if isinstance(row, BatchRow) and row.created_at <= at]
    assert all(row.recorded_from_submission for row in cohort)
    batches = {row.id for row in cohort}
    events = [row for row in rows if isinstance(row, ActionEventRow)]
    retiered = {(row.batch_id, row.action_key) for row in events if row.kind == "tier_high"}
    actions = {
        (row.batch_id, row.input_key): QueueAction(
            "waiting", "standard" if (row.batch_id, row.input_key) in retiered else row.tier
        )
        for row in rows
        if isinstance(row, ActionRow) and row.batch_id in batches
    }
    added = {(row.batch_id, row.action_key, row.parent_key) for row in events if row.kind == "edge_added"}
    edges = {
        (row.batch_id, row.input_key, row.parent_key)
        for row in rows
        if isinstance(row, EdgeRow)
        and row.batch_id in batches
        and (row.batch_id, row.input_key, row.parent_key) not in added
    }
    leased = [row for row in rows if isinstance(row, AttemptRow) and row.type == "attempt" and row.leased_at <= at]
    changes = [(row.at, 0, row.id, row) for row in events if row.at <= at]
    changes += [(row.leased_at, 1, row.attempt_token.int, row) for row in leased]
    changes += [
        (row.ended_at, 2, row.attempt_token.int, row)
        for row in leased
        if row.ended_at is not None and row.ended_at <= at
    ]
    for _, phase, _, row in sorted(changes):
        action = actions[row.batch_id, row.action_key]
        if isinstance(row, ActionEventRow):
            if row.kind == "edge_added":
                assert row.parent_key is not None
                edges.add((row.batch_id, row.action_key, row.parent_key))
            elif row.kind == "tier_high":
                action.tier = "high"
            else:
                action.state = row.left_state
        elif phase == 1:
            action.attempts += 1
            action.state = "running"
        else:
            assert row.left_state is not None
            action.state = row.left_state
            action.attempts -= row.counted != "attempt"
            action.interruptions += row.counted == "interruption"
    ahead_actions = {
        (row.batch_id, row.action_key)
        for row in leased
        if row.leased_ahead and (row.ended_at is None or row.ended_at > at)
    }
    for batch, child, parent in edges:
        if actions[batch, child].state in ("ready", "waiting") or (batch, child) in ahead_actions:
            actions[batch, child].parents += actions[batch, parent].state != "done"
    open_leases = {
        row.attempt_token
        for row in leased
        if (row.ended_at is None or row.ended_at > at) and (row.expired_at is None or row.expired_at > at)
    }
    certified = [row for row in rows if isinstance(row, ProcessEpochRow) and row.started_at <= at <= row.last_alive_at]
    coverage = next(row for row in rows if isinstance(row, CoordinatorCoverage))
    assert not coverage.incomplete and len(certified) == 1, "uncertified replay time"
    epoch = certified[0]
    startup = epoch.started_at
    assert not any(
        isinstance(row, ObservationGapRow)
        and row.reason != "publish"
        and row.process_id == epoch.process_id
        and row.at <= at
        and row.attempt_token in open_leases
        for row in rows
    ), "uncertain outline"
    outlines = {
        row.attempt_token
        for row in leased
        if row.attempt_token in open_leases and row.outlined_at is not None and startup <= row.outlined_at <= at
    }
    outlines.update(
        row.attempt_token
        for row in events
        if row.kind == "outlined" and startup <= row.at <= at and row.attempt_token in open_leases
    )
    return Queue(actions, open_leases, outlines, edges)


async def queue_at(coordinator: Coordinator) -> tuple[datetime, Queue]:
    async with coordinator.engine.begin() as conn:
        now = await conn.scalar(sa.select(sa.func.now()))
        actions = {
            (row.batch_id, row.input_key): QueueAction(
                row.state,
                row.tier,
                row.attempts,
                row.interruptions,
                row.remaining_deps
                if row.state in ("ready", "waiting") or row.state == "running" and row.ahead == "ahead"
                else 0,
            )
            for row in await conn.execute(
                sa.text("SELECT batch_id,input_key,state,tier,attempts,interruptions,remaining_deps,ahead FROM actions")
            )
        }
        live = set(await conn.scalars(sa.text("SELECT attempt_token FROM leases WHERE expires_at > now()")))
        edges = {tuple(row) for row in await conn.execute(sa.text("SELECT batch_id,input_key,parent_key FROM edges"))}
        return now, Queue(actions, live, live.intersection(coordinator.outlined_tokens), edges)


async def test_export_rebuilds_queue_between_cache_outline_and_expiry_transitions(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    await coordinator.record_startup()
    since = datetime.now(UTC)
    await submit(
        http,
        ["parent", "child", "grandchild", "independent"],
        [("child", "parent"), ("grandchild", "child")],
        speculative_loading=2,
    )
    snapshots = [await queue_at(coordinator)]
    parent = await claim_named(http, "parent")
    independent = await claim_named(http, "independent")
    assert (await http.post(f"/v1/work/{parent}/outlined", headers=WORKER)).is_success
    snapshots.append(await queue_at(coordinator))
    ahead = await claim(http, ahead=True)
    assert ahead["ahead_parents"]
    await submit(http, ["run", "ready-run"], **{"class": "run"})
    coordinator.settings.run_floor = 1
    assert (await claim(http))["theory"] in {"pkg:run", "pkg:ready-run"}
    in_flight = len(snapshots)
    snapshots.append(await queue_at(coordinator))
    await expire(coordinator, UUID(ahead["attempt_token"]))
    snapshots.append(await queue_at(coordinator))
    expired_at, expired_queue = snapshots[-1]
    await coordinator.flush_spans()
    rows = await export(coordinator, snapshots[in_flight][0], expired_at)
    assert rebuild(rows, expired_at) == expired_queue
    await coordinator.expire_leases()
    snapshots.append(await queue_at(coordinator))
    cache.broken.add(ac_key("parent"))
    await complete_built(http, cache, parent, "parent")
    snapshots.append(await queue_at(coordinator))
    cache.broken.clear()
    await coordinator.release()
    snapshots.append(await queue_at(coordinator))
    cache.keys.discard(ac_key("parent"))
    assert (
        await complete(
            http, independent, result("independent", "failed", "input-missing", missing=f"theory {input_key('parent')}")
        )
    ).is_success
    snapshots.append(await queue_at(coordinator))
    parent = await claim_named(http, "parent")
    await complete_built(http, cache, parent, "parent")
    snapshots.append(await queue_at(coordinator))
    await coordinator.flush_spans()
    for start, expected in ((since, snapshots), (snapshots[in_flight][0], snapshots[in_flight:])):
        rows = await export(coordinator, start, snapshots[-1][0])
        for at, live in expected:
            assert rebuild(rows, at) == live


async def test_export_flags_a_withdrawn_outline_until_its_lease_ends(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
) -> None:
    await coordinator.record_startup()
    await submit(http, ["parent", "child"], [("child", "parent")], speculative_loading=1)
    parent = UUID(await claim_named(http, "parent"))
    work = f"/v1/work/{parent}"
    assert (await http.post(f"{work}/outlined", headers=WORKER)).status_code == 204
    before, outlined = await queue_at(coordinator)
    assert outlined.outlined == {parent}

    for _ in range(2):
        assert (await http.post(f"{work}/outline-withdrawn", headers=WORKER)).status_code == 204
    during, withdrawn = await queue_at(coordinator)
    assert parent in withdrawn.leases and not withdrawn.outlined
    await expire(coordinator, parent)
    after, expired = await queue_at(coordinator)
    await coordinator.flush_spans()

    rows = await export(coordinator, before, after)
    assert rebuild(rows, before) == outlined
    gaps = [row for row in rows if isinstance(row, ObservationGapRow)]
    epoch = next(row for row in rows if isinstance(row, ProcessEpochRow))
    assert len(gaps) == 1
    gap = gaps[0]
    assert gap.attempt_token == parent and gap.reason == "outline_evicted"
    assert gap.process_id == epoch.process_id and before <= gap.at <= during
    with pytest.raises(AssertionError, match="uncertain outline"):
        rebuild(rows, during)
    assert rebuild(rows, after) == expired


async def test_withdrawal_retries_a_failed_peer_lookup(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
) -> None:
    await submit(http, ["parent", "child"], [("child", "parent")], speculative_loading=1)
    coordinator.report_worker("check-host", "check-worker", ["standard"], kind="check", host_workers=16)
    parent = f"/v1/work/{await claim_named(http, 'parent')}"
    assert (await http.post(f"{parent}/outlined", headers=WORKER)).status_code == 204
    ahead = await claim(http, ahead=True)
    assert ahead is not None and ahead["theory"] == "pkg:child"
    heartbeat = f"/v1/work/{ahead['attempt_token']}/heartbeat"
    await submit(http, ["child"])
    peer_reads = 0

    def before_peers(
        _conn: sa.Connection,
        _cursor: DBAPICursor,
        _statement: str,
        _parameters: tuple[str, ...],
        context: sa.engine.ExecutionContext | None,
        _executemany: bool,
    ) -> None:
        nonlocal peer_reads
        if context is not None and context.compiled is not None and context.compiled.statement is sql.REVOKED_PEERS:
            peer_reads += 1
            if peer_reads == 1:
                raise sa.exc.TimeoutError("peer lookup unavailable")

    with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", before_peers):
        assert (await http.post(f"{parent}/outline-withdrawn", headers=WORKER)).status_code == 503
        assert (await http.post(heartbeat, headers=WORKER)).status_code == 409
        assert (await http.post(f"{parent}/outline-withdrawn", headers=WORKER)).status_code == 204
        assert (await http.post(f"{parent}/outline-withdrawn", headers=WORKER)).status_code == 204
    assert peer_reads == 2


@pytest.mark.parametrize("finish", ("built", "proof", "fail_fast", "input-missing", "expired"))
async def test_export_includes_the_batch_until_its_last_attempt_closes(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    cache: FakeCache,
    finish: str,
) -> None:
    await coordinator.record_startup()
    coordinator.settings.max_attempts = 1
    batch = await submit(http, ["a"], fail_fast=str(finish == "fail_fast").lower())
    token = await claim_named(http, "a")
    if finish == "expired":
        await expire(coordinator, UUID(token))
        _, before = await queue_at(coordinator)
        await coordinator.expire_leases()
    else:
        _, before = await queue_at(coordinator)
        if finish == "built":
            await complete_built(http, cache, token, "a")
        else:
            failure = "proof" if finish == "fail_fast" else finish
            assert (await complete(http, token, result("a", "failed", failure))).is_success
    attempt = (await attempts(coordinator))[UUID(token)]
    assert attempt.ended_at is not None
    since = attempt.ended_at - timedelta(microseconds=1)
    await coordinator.flush_spans()
    rows = await export(coordinator, since, since)
    ended = next(row for row in rows if isinstance(row, BatchRow) and row.id == UUID(batch))
    assert ended.ended_at is not None and ended.ended_at >= attempt.ended_at
    assert rebuild(rows, since) == before


@pytest.mark.parametrize(
    ("other_children", "checks", "refused"),
    [(31, 1, True), (30, 1, False), (30, 3, True), (29, 3, False)],
)
async def test_room_shadow_counts_only_the_running_children_it_would_need_to_admit(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    cache: FakeCache,
    other_children: int,
    checks: int,
    refused: bool,
) -> None:
    coordinator.settings.locality = False
    for i in range(checks):
        name = f"seed{i}"
        await submit_text(http, batch_text([name], theories={name: f"check{i}"}))
        saved = await claim(http, worker="last", host={"id": "home"})
        cache.keys.add(ac_key(name))
        assert (
            await complete(http, saved["attempt_token"], result(name, "built", checkpoint_target="true"))
        ).is_success
    worker = "last"
    report = make_host_report("home")
    coordinator.report_host(report)
    for i in range(31):
        coordinator.report_worker("home", f"w{i}", ["standard"])
    coordinator.report_worker("home", worker, ["standard"])
    await submit(http, [f"child{i}" for i in range(other_children + 1)])
    for i in range(other_children):
        assert await claim(http, worker=f"w{i}", host={"id": "home"}) is not None
    for i in range(checks):
        await submit_text(http, batch_text([f"check{i}"]), params={"priority": 1})
        repeat = await claim_on(http, "elsewhere")
        assert repeat["theory"] == f"pkg:check{i}"
    grant = await claim(http, worker=worker, host={"id": "home"})
    assert grant is not None
    observed = (await attempts(coordinator))[UUID(grant["attempt_token"])]
    assert (observed.host_workers, observed.host_children, observed.host_checks) == (32, other_children, min(2, checks))
    assert observed.room_refused is refused


@pytest.mark.parametrize("has_record", (False, True))
async def test_room_observation_accounts_for_live_leases_at_startup(
    http: httpx.AsyncClient, coordinator: Coordinator, has_record: bool
) -> None:
    await submit(http, ["a", "b", "c"])
    original = await claim(http, worker="before", host={"id": "home"}, also_claim=["high"])
    assert original is not None
    token = UUID(original["attempt_token"])
    if not has_record:
        async with coordinator.engine.begin() as conn:
            await conn.execute(sa.text("DELETE FROM attempts WHERE attempt_token = :token"), {"token": token})

    restarted = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    await restarted.record_startup()
    assert restarted.hosts.live_burst_slots(restarted.clock(), set(), restarted.clock) == 0
    assert not restarted.hosts.leases and not restarted.hosts.workers
    since = datetime.now(UTC)
    async with coordinator.engine.connect() as conn:
        deadline = await conn.scalar(
            sa.text("SELECT expires_at FROM leases WHERE attempt_token = :token"), {"token": token}
        )
    assert deadline is not None
    restarted.settings.lease_seconds = 180
    transport = httpx.ASGITransport(app=create_app(restarted, restarted.settings))
    async with httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as new_http:
        assert (await new_http.post(f"/v1/work/{token}/heartbeat", headers=WORKER)).is_success
        restarted.clock = lambda: deadline + timedelta(microseconds=1)
        grant = await claim(new_http, worker="other", host={"id": "home"})
        assert grant is not None
        row = (await attempts(coordinator))[UUID(grant["attempt_token"])]
        expected = (2, 1, 0) if has_record else (None, None, None)
        assert (row.host_workers, row.host_children, row.host_checks) == expected
        assert (await summary(new_http, since)).json()["room"] == [
            {"host_workers": expected[0], "grants": 1, "refused": 0}
        ]
        await expire(restarted, token)
        await restarted.expire_leases()
        another = await claim(new_http, worker="next", host={"id": "home"})
        assert another is not None
        current = (await attempts(coordinator))[UUID(another["attempt_token"])]
        assert (current.host_workers, current.host_children) == (2, 1)


@pytest.mark.parametrize("restored", (False, True), ids=["current", "restored"])
async def test_room_observation_ends_when_completion_commits(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    cache: FakeCache,
    restored: bool,
) -> None:
    await submit(http, ["a", "b"])
    original = await claim(http, worker="before", host={"id": "home"}, also_claim=["high"])
    assert original is not None
    token = UUID(original["attempt_token"])
    name = original["theory"].removeprefix("pkg:")
    cache.keys.add(ac_key(name))

    server = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings) if restored else coordinator
    if restored:
        await server.record_startup()

    peak = sa.text(
        "INSERT INTO peak_hints (package, theory, profile, peak_rss_mb) VALUES ('pkg', :theory, 'default', 100)"
    )
    async with server.engine.begin() as seed:
        await seed.execute(peak, {"theory": name})

    transport = httpx.ASGITransport(app=create_app(server, server.settings))
    async with (
        asyncio.timeout(12),
        httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as new_http,
        server.engine.begin() as hold,
    ):
        await hold.execute(
            sa.text("SELECT 1 FROM peak_hints WHERE package = 'pkg' AND theory = :theory FOR UPDATE"),
            {"theory": name},
        )
        completed = asyncio.create_task(complete(new_http, str(token), result(name, "built", peak_rss_mb="200")))
        try:
            async with server.engine.connect() as observer:
                await observer.execution_options(isolation_level="AUTOCOMMIT")
                await waiting_for_statement(observer, "INSERT INTO peak_hints")
                assert not await observer.scalar(
                    sa.text("SELECT EXISTS (SELECT 1 FROM leases WHERE attempt_token = :token)"), {"token": token}
                )
            assert token not in server.hosts.leases
            assert token not in server.hosts.restored_leases
            grant = await claim(new_http, worker="other", host={"id": "home"})
            assert grant is not None
            row = (await attempts(server))[UUID(grant["attempt_token"])]
            assert (row.host_workers, row.host_children, row.host_checks) == (1 if restored else 2, 0, 0)
            await hold.commit()
            assert (await completed).is_success
        finally:
            completed.cancel()
            await asyncio.gather(completed, return_exceptions=True)


@pytest.mark.parametrize("heartbeat", (False, True))
async def test_room_shadow_uses_the_lease_deadline_including_heartbeats(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    heartbeat: bool,
) -> None:
    now = datetime.now(UTC)
    coordinator.clock = lambda: now
    coordinator.settings.lease_seconds = 10
    await submit(http, ["a", "b"])
    first = await claim(http, worker="w1", host={"id": "home"})
    assert first is not None
    if heartbeat:
        coordinator.settings.lease_seconds = 120
        assert (await http.post(f"/v1/work/{first['attempt_token']}/heartbeat", headers=WORKER)).is_success
    now += timedelta(seconds=30)
    second = await claim(http, worker="w2", host={"id": "home"})
    assert second is not None
    assert (await attempts(coordinator))[UUID(second["attempt_token"])].host_children == int(heartbeat)


@pytest.mark.parametrize("with_saver", (False, True))
@pytest.mark.parametrize("same_host", (False, True))
@pytest.mark.parametrize("expired", (False, True))
async def test_failed_or_expired_attempts_do_not_hide_a_recheck(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    cache: FakeCache,
    with_saver: bool,
    same_host: bool,
    expired: bool,
) -> None:
    await run_on(http, cache, "home", "first", "check", None, saves=with_saver)
    since = datetime.now(UTC)
    await submit_text(http, batch_text(["repeat"], theories={"repeat": "check"}))
    first = await claim_on(http, "away" if same_host else "home")
    assert (await complete(http, first["attempt_token"], result("repeat", "failed", "unavailable"))).is_success
    last = await claim_on(http, "home" if same_host else "away")
    await set_attempt_wait(coordinator.engine, last["attempt_token"], timedelta(milliseconds=100))
    if expired:
        coordinator.settings.max_attempts = 1
        pending = (await summary(http, since)).json()
        assert pending["checks"] == 1 and pending["rechecks"] == 0
        await expire(coordinator, UUID(last["attempt_token"]))
    else:
        await complete_built(http, cache, last["attempt_token"], "repeat")
    counts = (await summary(http, since)).json()
    assert counts["checks"] == counts["rechecks"] == 1
    assert counts["no_saved_state"] == int(not with_saver)
    assert counts["hits"] == int(with_saver and same_host)
    assert sum(counts["misses"].values()) == int(with_saver and not same_host)
    if expired and with_saver and not same_host:
        assert counts["misses"] == {"no_result": 1}


@pytest.mark.parametrize("already_leased", (False, True))
async def test_report_counts_a_peer_completion_separately(
    http: httpx.AsyncClient,
    cache: FakeCache,
    already_leased: bool,
) -> None:
    since = datetime.now(UTC)
    peer = await submit(http, ["a"])
    first = await claim_named(http, "a") if already_leased else None
    batch = await submit(http, ["a"], priority=1)
    if first is not None:
        assert (await complete(http, first, result("a", "failed", "declined"))).is_success
    owner = await claim(http)
    assert owner["batch_id"] == batch
    await complete_built(http, cache, owner["attempt_token"], "a")
    response = await http.get(f"/v1/batches/{peer}", headers=CLIENT)
    assert response.json()["state"] == "done"
    counts = (await summary(http, since)).json()
    assert counts["checks"] == 2 and counts["satisfied_by_peer"] == int(not already_leased)
    assert counts["rechecks"] == int(already_leased)
    assert counts["hits"] == 0 and not counts["misses"]


async def test_release_record_is_committed_before_the_peer_wake(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
) -> None:
    owner = UUID(await submit(http, ["a"]))
    token = await claim_named(http, "a")
    ready_peer = UUID(await submit(http, ["a"]))
    checked = False

    def before_peers(
        _conn: sa.Connection,
        _cursor: DBAPICursor,
        statement: str,
        _parameters: tuple[str, ...],
        _context: sa.engine.ExecutionContext | None,
        _executemany: bool,
    ) -> None:
        nonlocal checked
        if statement.lstrip().startswith("SELECT actions.batch_id, actions.tier, actions.state,"):
            with coordinator.engine.sync_engine.connect() as reader:
                assert (
                    reader.scalar(
                        sa.text("SELECT released_at FROM build_releases WHERE batch_id = :id AND input_key = :key"),
                        {"id": owner, "key": input_key("a")},
                    )
                    is not None
                )
            checked = True

    async with coordinator.engine.begin() as conn:
        await conn.execute(sa.text("SELECT id FROM batches WHERE id = :id FOR UPDATE"), {"id": ready_peer})
        with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", before_peers):
            assert (await complete(http, token, result("a", "failed", "proof"))).is_success
    assert checked


@pytest.mark.parametrize(
    ("timing", "expected"),
    (("parse:1", "none"), ("resdepsn:1", "deps"), ("resfpn:1,resctxn:1", "failed_prefix")),
)
async def test_attempt_records_the_resume_kind(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    cache: FakeCache,
    timing: str,
    expected: str,
) -> None:
    await submit(http, ["a"])
    token = await claim_named(http, "a")
    cache.keys.add(ac_key("a"))
    assert (await complete(http, token, result("a", "built", phase_ms=timing))).is_success
    assert (await attempts(coordinator))[UUID(token)].resume_kind == expected


@pytest.mark.parametrize(("ending", "other"), (("a", "b"), ("b", "a")))
async def test_a_lease_end_commits_while_the_other_leases_batch_is_locked(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    ending: str,
    other: str,
) -> None:
    owner = UUID(await submit(http, [ending, other], [(other, ending)]))
    peer = UUID(await submit(http, [other, ending], [(ending, other)]))
    leases = await claim_all(http, 2)
    async with asyncio.timeout(5), coordinator.engine.begin() as hold:
        await hold.execute(sa.text("SELECT id FROM batches WHERE id = :id FOR UPDATE"), {"id": peer})
        completion = await complete(http, leases[ending], result(ending, "failed", "proof"))
        assert completion.is_success, completion.text
        async with coordinator.engine.connect() as observer:
            assert (
                await observer.scalar(
                    sa.text("SELECT released_at FROM build_releases WHERE batch_id = :id AND input_key = :key"),
                    {"id": owner, "key": input_key(ending)},
                )
                is not None
            )


async def test_saver_before_eviction_is_kept_until_the_second_attempt_saves(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    cache: FakeCache,
) -> None:
    coordinator.settings.locality = False
    await run_on(http, cache, "home", "first", "parent", None, saves=False)
    await submit(http, ["parent", "child"], [("child", "parent")])
    original = await claim_on(http, "home")
    cache.keys.add(ac_key("parent"))
    saving = result("parent", "built", checkpoint_target="true")
    assert (await complete(http, original["attempt_token"], saving)).is_success
    child = await claim_named(http, "child")
    cache.keys.discard(ac_key("parent"))
    assert (
        await complete(http, child, result("child", "failed", "input-missing", missing=f"theory {input_key('parent')}"))
    ).is_success

    since = datetime.now(UTC)
    await submit_text(http, batch_text(["repeat"], theories={"repeat": "parent"}), params={"priority": 2})
    checked = await claim_on(http, "home")
    assert checked["theory"] == "pkg:parent"
    await set_attempt_wait(coordinator.engine, checked["attempt_token"], timedelta(milliseconds=100))
    await complete_built(http, cache, checked["attempt_token"], "repeat")
    assert (await summary(http, since)).json()["hits"] == 1

    rerun = await claim_on(http, "away")
    cache.keys.add(ac_key("parent"))
    assert (await complete(http, rerun["attempt_token"], saving)).is_success
    history = await attempts(coordinator)
    assert history[UUID(original["attempt_token"])].host == "home"
    assert history[UUID(rerun["attempt_token"])].host == "away"
    assert history[UUID(original["attempt_token"])].saved and history[UUID(rerun["attempt_token"])].saved


async def test_export_marks_in_flight_batches_that_predate_recording(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    legacy = UUID(await submit(http, ["a", "b"]))
    await claim(http)
    async with coordinator.engine.begin() as conn:
        await conn.execute(sa.text("DELETE FROM action_events WHERE batch_id = :id"), {"id": legacy})
        await conn.execute(sa.text("DELETE FROM attempts WHERE batch_id = :id"), {"id": legacy})

    await coordinator.record_startup()
    since = datetime.now(UTC)
    recorded = UUID(await submit(http, ["new"]))
    empty = UUID(await submit(http, []))
    rows = await export(coordinator, since)
    flags = {row.id: row.recorded_from_submission for row in rows if isinstance(row, BatchRow)}
    assert flags == {legacy: False, recorded: True, empty: True}
    assert {row.state for row in rows if isinstance(row, ActionRow) and row.batch_id == legacy} == {"ready", "running"}


async def test_export_entrypoint_writes_json_lines(http: httpx.AsyncClient, coordinator: Coordinator) -> None:
    batch = await submit(http, ["a"])
    root = Path(__file__).resolve().parents[1]
    command = await asyncio.create_subprocess_exec(
        "sh",
        str(root / "entrypoint.sh"),
        "export-attempts",
        "--since",
        NOW.isoformat(),
        "--until",
        datetime.now(UTC).isoformat(),
        cwd=root,
        env={
            **os.environ,
            "PATH": f"{Path(sys.executable).parent}:{os.environ['PATH']}",
            "REMOTE_EXEC_DATABASE_URL": coordinator.engine.url.render_as_string(hide_password=False),
        },
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
    )
    out, err = await command.communicate()
    assert command.returncode == 0, err.decode()
    rows = [json.loads(line) for line in out.splitlines()]
    assert rows[0]["id"] == batch and rows[0]["recorded_from_submission"]
    assert [row["type"] for row in rows] == ["batch", "action", "action_event", "action_event", "coordinator_coverage"]


async def waiting_for_statement(conn: AsyncConnection, fragment: str) -> None:
    while not await conn.scalar(
        sa.text(
            "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname = current_database() "
            "AND wait_event_type = 'Lock' AND query LIKE :query AND pid <> pg_backend_pid())"
        ),
        {"query": f"%{fragment}%"},
    ):
        await asyncio.sleep(0.01)


async def test_input_missing_requeue_is_recorded_after_the_build_it_waited_for(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    await coordinator.record_startup()
    since = datetime.now(UTC)
    batch = UUID(await submit(http, ["parent", "child"]))
    leases = await claim_all(http, 2)
    parent, child = leases["parent"], leases["child"]
    missing = result("child", "failed", "input-missing", missing=f"theory {input_key('parent')}")
    async with asyncio.timeout(12), coordinator.engine.begin() as hold:
        await hold.execute(
            sa.text("SELECT 1 FROM actions WHERE batch_id = :batch AND input_key = :key FOR UPDATE"),
            {"batch": batch, "key": input_key("parent")},
        )
        built = asyncio.create_task(complete(http, parent, result("parent", "built")))
        retry = None
        try:
            async with coordinator.engine.connect() as observer:
                await observer.execution_options(isolation_level="AUTOCOMMIT")
                await waiting_for_statement(observer, "ORDER BY a.input_key FOR UPDATE OF a")
            with watch_batch_turn(coordinator, batch, monkeypatch) as requested:
                retry = asyncio.create_task(complete(http, child, missing))
                await requested.wait()
                assert not retry.done()
            await hold.commit()
            assert all(response.is_success for response in await asyncio.gather(built, retry))
        finally:
            built.cancel()
            if retry is not None:
                retry.cancel()

    at, live = await queue_at(coordinator)
    await coordinator.flush_spans()
    rows = await export(coordinator, since, at)
    requeued = next(row for row in rows if isinstance(row, ActionEventRow) and row.kind == "requeued")
    rebuilt = next(row for row in rows if isinstance(row, AttemptRow) and row.attempt_token == UUID(parent))
    assert requeued.at >= rebuilt.ended_at
    assert rebuild(rows, requeued.at).actions[batch, input_key("parent")].state == "waiting"
    assert rebuild(rows, at) == live


async def test_ready_time_follows_the_batch_lock(http: httpx.AsyncClient, coordinator: Coordinator) -> None:
    batch = UUID(await submit(http, ["a"]))
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            sa.text("UPDATE actions SET state = 'waiting', ready_at = NULL WHERE batch_id = :id"), {"id": batch}
        )
    async with asyncio.timeout(12), coordinator.engine.begin() as hold:
        await hold.execute(sa.text("SELECT 1 FROM batches WHERE id = :id FOR NO KEY UPDATE"), {"id": batch})
        release = asyncio.create_task(coordinator.release(batch))
        try:
            async with coordinator.engine.connect() as observer:
                await observer.execution_options(isolation_level="AUTOCOMMIT")
                await waiting_for_statement(observer, "SELECT state FROM batches WHERE id = $1 FOR NO KEY UPDATE")
                waiting = await observer.scalar(sa.select(sa.func.clock_timestamp()))
            await hold.commit()
            await release
        finally:
            release.cancel()

    token = UUID(await claim_named(http, "a"))
    attempt = (await attempts(coordinator))[token]
    assert waiting <= attempt.ready_at <= attempt.leased_at


async def test_lost_cache_parent_is_recorded_before_batch_end(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    await coordinator.record_startup()
    coordinator.settings.max_attempts = 1
    batch = UUID(await submit(http, ["parent", "child"], [("child", "parent")]))
    parent = await claim_named(http, "parent")
    cache.broken.add(ac_key("parent"))
    await complete_built(http, cache, parent, "parent")
    cache.broken.clear()
    cache.keys.discard(ac_key("parent"))
    await coordinator.release(batch)
    rows = await export(coordinator)
    terminal = next(row for row in rows if isinstance(row, BatchRow) and row.id == batch)
    lost = next(row for row in rows if isinstance(row, ActionEventRow) and row.kind == "cache_lost")
    assert terminal.state == "failed" and terminal.ended_at >= lost.at
    await coordinator.flush_spans()
    at_end = await export(coordinator, terminal.ended_at, terminal.ended_at)
    assert rebuild(at_end, terminal.ended_at).actions[batch, input_key("parent")].state == "failed"


async def grant_during_cancellation(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    name: str,
    cancel_action: Callable[[], Coroutine[None, None, httpx.Response]],
    blocked_statement: str,
    *,
    host: str | None = None,
) -> UUID:
    async with asyncio.timeout(12), coordinator.engine.begin() as hold:
        await hold.execute(sa.text("LOCK TABLE attempts IN SHARE MODE"))
        grant = asyncio.create_task(claim(http, host={"id": host} if host else None))
        cancel = None
        try:
            async with coordinator.engine.connect() as observer:
                await observer.execution_options(isolation_level="AUTOCOMMIT")
                await waiting_for_statement(observer, "INSERT INTO attempts")
                cancel = asyncio.create_task(cancel_action())
                await waiting_for_statement(observer, blocked_statement)
            await hold.commit()
            claimed, cancelled = await asyncio.gather(grant, cancel)
            assert cancelled.is_success
        finally:
            grant.cancel()
            if cancel is not None:
                cancel.cancel()
    assert claimed is not None and claimed["theory"] == f"pkg:{name}"
    return UUID(claimed["attempt_token"])


async def test_grant_can_commit_while_cancellation_waits_on_the_action(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
) -> None:
    batch = await submit(http, ["a"])
    token = await grant_during_cancellation(
        http,
        coordinator,
        "a",
        lambda: http.post(f"/v1/batches/{batch}/cancel", headers=CLIENT),
        "UPDATE actions SET state = 'cancelled'",
    )
    row = (await attempts(coordinator))[token]
    assert row.outcome == "revoked" and row.left_state == "cancelled"
    assert any(
        isinstance(item, BatchRow) and item.id == UUID(batch) for item in await export(coordinator, row.leased_at)
    )


async def test_skip_revokes_the_grant_it_waited_for(
    http: httpx.AsyncClient,
    cache: FakeCache,
    coordinator: Coordinator,
) -> None:
    await submit(
        http,
        ["parent", "child", "grandchild", "independent"],
        [("child", "parent"), ("grandchild", "child")],
    )
    parent = await claim_named(http, "parent")
    independent = await claim_named(http, "independent")
    await complete_built(http, cache, parent, "parent")
    child = await claim_named(http, "child")
    await complete_built(http, cache, child, "child")
    cache.keys.discard(ac_key("parent"))
    assert (
        await complete(
            http, independent, result("independent", "failed", "input-missing", missing=f"theory {input_key('parent')}")
        )
    ).is_success
    parent = await claim_named(http, "parent")
    token = await grant_during_cancellation(
        http,
        coordinator,
        "grandchild",
        lambda: complete(http, parent, result("parent", "failed", "proof")),
        "WITH RECURSIVE blocked",
        host="home",
    )
    row = (await attempts(coordinator))[token]
    assert row.outcome == "revoked" and row.left_state == "cancelled"
    async with coordinator.engine.connect() as conn:
        assert not await conn.scalar(sa.text("SELECT 1 FROM leases WHERE attempt_token = :token"), {"token": token})
        assert (
            await conn.scalar(
                sa.text("SELECT released_at FROM build_releases WHERE batch_id = :batch AND input_key = :key"),
                {"batch": row.batch_id, "key": row.action_key},
            )
            == row.ended_at
        )

    restarted = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    await restarted.record_startup()
    restarted.report_worker("home", "check", ["standard"], kind="check", host_workers=1)
    assert not restarted.hosts.has_room("home", "ordinary", restarted.clock())


async def test_quarantined_revoked_worker_still_has_a_child_until_cleanup(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
) -> None:
    batch = await submit(http, ["a"])
    granted = await claim(http, worker="w", host={"id": "h"}, also_claim=["high"])
    coordinator.report_host(make_host_report("h", disk_free=1))
    assert coordinator.hosts.quarantined_workers(coordinator.clock) == (0, 0)
    assert (await http.post(f"/v1/batches/{batch}/cancel", headers=CLIENT)).is_success
    assert coordinator.hosts.quarantined_workers(coordinator.clock) == (0, 0)
    await expire(coordinator, UUID(granted["attempt_token"]), seconds=1000)
    await coordinator.expire_leases()
    assert coordinator.hosts.quarantined_workers(coordinator.clock) == (0, 1)


async def retime_grants(
    coordinator: Coordinator,
    base: datetime,
    shifts: dict[str, int],
    *,
    claim_shifts: dict[str, int] | None = None,
) -> None:
    async with coordinator.engine.begin() as conn:
        for name, shift in shifts.items():
            at = base + timedelta(seconds=shift)
            await conn.execute(
                sa.text(
                    "UPDATE attempts SET leased_at = :at, ready_at = CAST(:at AS timestamptz) - interval '2 seconds', "
                    "claim_read_at = CASE WHEN claim_mem_available IS NOT NULL THEN CAST(:reading AS timestamptz) END, "
                    "ended_at = CASE WHEN ended_at IS NOT NULL THEN CAST(:end AS timestamptz) END WHERE action_key = :key"
                ),
                {
                    "at": at,
                    "reading": base + timedelta(seconds=(claim_shifts or {}).get(name, shift)),
                    "end": at + timedelta(seconds=1),
                    "key": input_key(name),
                },
            )
            await conn.execute(
                sa.text(
                    "UPDATE batches SET created_at = :at WHERE id = (SELECT batch_id FROM attempts WHERE action_key = :key)"
                ),
                {"at": at, "key": input_key(name)},
            )


@pytest.mark.parametrize("occupied_mib", (5120, 8192))
@pytest.mark.parametrize("occupied_at", (-40, -34))
async def test_memory_shadow_replays_the_same_slots_across_windows(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    cache: FakeCache,
    occupied_mib: int,
    occupied_at: int,
) -> None:
    coordinator.settings.locality = False
    await submit_text(http, batch_text(["first"], theories={"first": "check"}))
    first = await claim(http, worker="w0", host={"id": "home"})
    cache.keys.add(ac_key("first"))
    assert (await complete(http, first["attempt_token"], result("first", "built", checkpoint_target="true"))).is_success
    since = datetime.now(UTC) - timedelta(minutes=1)
    reading = make_host_report("home", mem_available=8 * GIB)
    coordinator.report_host(reading)
    for i in range(16):
        coordinator.report_worker("home", f"w{i}", ["standard"])
    for i, name in enumerate(("occupied", "before", "after")):
        await submit_text(http, batch_text([name], theories={name: "check"}))
        available = (occupied_mib << 20) if name == "occupied" else 8 * GIB
        assert await claim(http, worker=f"w{i}", host={"id": "home", "mem_available": available}) is not None
    await retime_grants(coordinator, since, {"first": -70, "occupied": occupied_at, "before": -5, "after": 5})
    counts = (await summary(http, since)).json()
    broad = (await summary(http, since - timedelta(seconds=41))).json()
    refused = int(occupied_mib == 5120)
    passed = int(occupied_at == -34 and not refused)
    assert counts["checks"] == 1
    assert counts["memory"]["16"] == {
        "passed": passed,
        "under_floor": 0,
        "starting_charges": 1 - passed,
        "no_evidence": 0,
    }
    assert broad["memory"]["16"] == {
        "passed": 2 - refused,
        "under_floor": refused,
        "starting_charges": 1,
        "no_evidence": 0,
    }


@pytest.mark.parametrize(
    ("mib", "age", "prior_age", "launch_age", "decision"),
    [
        (5120, 10, None, None, "under_floor"),
        (5120, 10, None, 5, "passed"),
        (5120, 5, None, 10, "under_floor"),
        (8192, 10, 10, None, "starting_charges"),
        (9216, 10, 10, None, "passed"),
        (8192, 10, 30, None, "passed"),
        (9216, 30, None, None, "passed"),
        (9216, 31, None, None, "no_evidence"),
        (9216, 75, None, None, "no_evidence"),
    ],
)
async def test_summary_replays_memory_readings_and_same_saver_starts(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    cache: FakeCache,
    mib: int,
    age: int,
    prior_age: int | None,
    launch_age: int | None,
    decision: str,
) -> None:
    coordinator.settings.locality = False
    await submit_text(http, batch_text(["save"], theories={"save": "check"}), params={"probe": "false"})
    save = await claim(http, worker="w0", host={"id": "home"})
    cache.keys.add(ac_key("save"))
    assert (await complete(http, save["attempt_token"], result("save", "built", checkpoint_target="true"))).is_success
    coordinator.report_host(make_host_report("home"))
    for i in range(32):
        coordinator.report_worker("home", f"w{i}", ["standard"])

    await submit(http, ["reading"], probe="false")
    assert await claim(http, worker="w0", host={"id": "home", "mem_available": mib << 20}) is not None
    if launch_age is not None:
        await submit(http, ["launch"], probe="false")
        launch = await claim(http, worker="w3", host={"id": "home"})
        assert launch is not None
        cache.keys.add(ac_key("launch"))
        record = result("launch", "built", start_memory=f"{8 * GIB},0")
        assert (await complete(http, launch["attempt_token"], record)).is_success
    if prior_age is not None:
        await submit_text(http, batch_text(["prior"], theories={"prior": "check"}))
        assert await claim(http, worker="w2", host={"id": "home", "mem_available": mib << 20}) is not None
    await submit_text(http, batch_text(["observed"], theories={"observed": "check"}))
    assert await claim_on(http, "away") is not None
    await submit(http, ["future"], probe="false")
    assert await claim(http, worker="w1", host={"id": "home", "mem_available": 12 * GIB}) is not None

    at = datetime.now(UTC) - timedelta(minutes=1)
    shifts = {"save": -90, "reading": -age, "observed": 0, "future": 1}
    if prior_age is not None:
        shifts["prior"] = -prior_age
    if launch_age is not None:
        shifts["launch"] = -launch_age - 1
    await retime_grants(coordinator, at, shifts)
    if launch_age is not None:
        async with coordinator.engine.begin() as conn:
            await conn.execute(
                r.attempts.update()
                .where(r.attempt_key == input_key("launch"))
                .values(start_read_at=at - timedelta(seconds=launch_age))
            )
    counts = (await summary(http, at - timedelta(seconds=5))).json()
    assert counts["checks"] == 1
    assert counts["first_wait"]["median_seconds"] is None
    assert counts["recheck_wait"]["median_seconds"] == 2
    assert counts["memory"] == {
        "32": {
            kind: int(kind == decision)
            for kind in (
                "passed",
                "under_floor",
                "starting_charges",
                "no_evidence",
            )
        }
    }


async def test_summary_observes_host_size_at_grant_even_when_memory_was_read_earlier(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
    cache: FakeCache,
) -> None:
    coordinator.settings.locality = False
    for i in range(15):
        coordinator.report_worker("home", f"w{i}", ["standard"])
    await submit_text(http, batch_text(["save"], theories={"save": "check"}), params={"probe": "false"})
    save = await claim(http, worker="w0", host={"id": "home"})
    assert save is not None
    cache.keys.add(ac_key("save"))
    assert (await complete(http, save["attempt_token"], result("save", "built", checkpoint_target="true"))).is_success
    await submit_text(http, batch_text(["early"], theories={"early": "check"}))
    assert await claim_on(http, "away") is not None
    await submit(http, ["delayed"], probe="false")
    assert await claim(http, worker="w15", host={"id": "home", "mem_available": 8 * GIB}) is not None
    await submit_text(http, batch_text(["later"], theories={"later": "check"}))
    assert await claim_on(http, "away") is not None

    at = datetime.now(UTC) - timedelta(minutes=1)
    await retime_grants(
        coordinator,
        at,
        {"save": -60, "early": 0, "delayed": 5, "later": 10},
        claim_shifts={"delayed": -5},
    )
    counts = (await summary(http, at)).json()
    assert counts["checks"] == 2
    passed = {"passed": 1, "under_floor": 0, "starting_charges": 0, "no_evidence": 0}
    assert counts["memory"] == {"15": passed, "16": {**passed, "passed": 0, "starting_charges": 1}}


async def test_oversized_start_memory_is_a_bad_result(http: httpx.AsyncClient) -> None:
    await submit(http, ["a"])
    token = await claim_named(http, "a")
    assert (await complete(http, token, result("a", "built", start_memory=f"{'9' * 4500},0"))).status_code == 400


async def test_export_replays_a_coordinator_restart_with_an_open_outlined_lease(
    http: httpx.AsyncClient,
    coordinator: Coordinator,
) -> None:
    await coordinator.record_startup()
    await submit(http, ["parent", "child"], [("child", "parent")], speculative_loading=2)
    token = await claim_named(http, "parent")
    assert (await http.post(f"/v1/work/{token}/outlined", headers=WORKER)).is_success
    before, original = await queue_at(coordinator)
    assert original.outlined == {UUID(token)}
    await coordinator.flush_spans(stopping=True)

    restarted = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    await restarted.record_startup()
    after, cleared = await queue_at(restarted)
    assert cleared.leases == original.leases and not cleared.outlined

    transport = httpx.ASGITransport(app=create_app(restarted, restarted.settings))
    async with httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as new_http:
        assert (await new_http.post(f"/v1/work/{token}/outlined", headers=WORKER)).is_success
    again, restored = await queue_at(restarted)
    assert restored == original
    await restarted.flush_spans()

    before_rows = await export(coordinator, before, before)
    assert rebuild(before_rows, before) == original
    after_rows = await export(coordinator, after, again)
    assert rebuild(after_rows, after) == cleared
    assert rebuild(after_rows, again) == restored
