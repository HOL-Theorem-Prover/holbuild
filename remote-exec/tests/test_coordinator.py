import asyncio
import contextlib
import hashlib
import json
import logging
import math
import time
from collections import Counter, deque
from dataclasses import asdict
from datetime import UTC, datetime, timedelta
from collections.abc import AsyncIterator
from types import SimpleNamespace
from typing import Any, cast
from uuid import UUID, uuid4

import httpx
import pytest
from pydantic import TypeAdapter
import sqlalchemy as sa
from sqlalchemy.engine import AdaptedConnection, Connection, ExecutionContext
from sqlalchemy.engine.interfaces import DBAPICursor
from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine, create_async_engine
from starlette.requests import Request
from starlette.types import Message, Receive, Scope, Send

from remote_exec import app as app_module
from remote_exec import coordinator as coordinator_module
from remote_exec.coordinator.hosts import HostLease
from remote_exec.coordinator import hosts as hosts_module
from remote_exec.app import CountResponses, create_app, summary_line
from remote_exec.coordinator import models, records, sql
from remote_exec.coordinator import Claim, ClaimCtx, ClaimWaiter, Coordinator, Wake, _claim_rank
from remote_exec.formats import DISK_FLOOR, FormatError, parse_batch, parse_result
from remote_exec.worker.client import Claim as WorkerClaim
from helpers import (
    CLIENT,
    WORKER,
    FakeCache,
    Settled,
    ac_key,
    backdate_leases,
    batch,
    batch_text,
    blocked_by,
    build,
    claim,
    claim_all,
    claim_named,
    complete,
    complete_built,
    explain,
    gate_dag,
    input_key,
    make_host_report,
    make_settings,
    post_claim,
    result,
    seed_layered_batch,
    spec,
    sql_listener,
    states,
    submit,
    submit_text,
    wait_until,
    watch_batch_turn,
)


async def test_submit_bulk_inserts_the_graph_and_releases_roots(
    http: httpx.AsyncClient, coordinator: Coordinator,
) -> None:
    inserts: list[str] = []

    def count_insert(
        _conn: Connection, _cursor: DBAPICursor, statement: str, _params: tuple[str, ...],
        _context: ExecutionContext, executemany: bool,
    ) -> None:
        for table in ("actions", "edges"):
            if statement.startswith(f"INSERT INTO {table} "):
                assert not executemany, f"submit must bulk-insert {table}"
                inserts.append(table)

    with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", count_insert):
        batch_id = await submit(http, ["a", "b", "c"], [("b", "a"), ("c", "b")])

    assert inserts == ["actions", "edges"]
    assert await states(http, batch_id) == {"a": "ready", "b": "waiting", "c": "waiting"}


async def test_large_submit_does_not_block_peak_updates_or_another_submit(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    await submit(http, ["a"])
    token = await claim_named(http, "a")
    async with coordinator.engine.begin() as conn:
        await conn.execute(sa.text(
            "INSERT INTO peak_hints (package, theory, profile, peak_rss_mb, updated_at) VALUES "
            "('pkg', 'a', 'default', 100, now() - interval '20 days'), "
            "('pkg', 'b', 'default', 2000, now() - interval '20 days')"
        ))

    graph = gate_dag()
    large = batch_text(graph.actions, graph.edges, theories={graph.actions[0]: "a", graph.actions[1]: "b"})
    reached, resume = asyncio.Event(), asyncio.Event()

    def pause_edge_insert(
        conn: Connection, _cursor: DBAPICursor, statement: str, _params: tuple[str, ...],
        _context: ExecutionContext, _executemany: bool,
    ) -> None:
        if statement.startswith("INSERT INTO edges"):
            reached.set()
            cast(AdaptedConnection, conn.connection.dbapi_connection).run_async(lambda _: resume.wait())

    peak = sa.select(records.peak_rss_mb).where(records.peak_theory == "a")
    refreshed = sa.select(records.peak_updated_at).where(records.peak_theory == "b")
    with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", pause_edge_insert):
        async with asyncio.timeout(30), asyncio.TaskGroup() as tasks:
            ingest = tasks.create_task(submit_text(http, large))
            try:
                await reached.wait()
                worker = tasks.create_task(complete_built(http, cache, token, "a", peak_rss_mb="200"))
                overlap = tasks.create_task(submit_text(http, batch_text(
                    ["overlap-a", "overlap-b"], theories={"overlap-a": "a", "overlap-b": "b"},
                )))
                _, waiting = await asyncio.wait((worker, overlap), timeout=5)
                async with coordinator.engine.connect() as conn:
                    if waiting:
                        waits = await conn.scalars(sa.text(
                            "SELECT wait_event_type || ':' || wait_event FROM pg_stat_activity "
                            "WHERE datname = current_database() AND pid <> pg_backend_pid() "
                            "AND state = 'active' AND query LIKE '%peak_hints%'"
                        ))
                        pytest.fail(f"Worker completion or overlapping submit waited for ingest: {list(waits)}")
                    assert not ingest.done()
                    assert await conn.scalar(peak) == 200
                    touched = await conn.scalar(refreshed)
                worker.result()
                overlap.result()
            finally:
                resume.set()

    async with coordinator.engine.connect() as conn:
        assert await conn.scalar(refreshed) == touched
        assert await conn.scalar(sa.text(
            "SELECT tier FROM actions WHERE batch_id = :batch AND theory = 'pkg:b'"
        ), {"batch": UUID(ingest.result())}) == "high"


async def test_submit_rejects_bad_batches_and_tokens(http: httpx.AsyncClient) -> None:
    bad_edge = batch_text(["a"]) + f"edge {input_key('a')} {input_key('z')}\n"
    cycle = batch_text(["a", "b", "c"], [("b", "a"), ("c", "b"), ("a", "c")])
    for body in ["nonsense\n", bad_edge, batch_text(["a", "a"]), cycle]:
        response = await http.post("/v1/batches", content=body, headers=CLIENT)
        assert response.status_code == 400, body

    assert (await http.post("/v1/batches", content=batch_text(["a"]))).status_code == 401
    assert (await http.post("/v1/batches", content=batch_text(["a"]), headers=WORKER)).status_code == 401
    claim_body = {"tier": "standard", "worker": "w"}
    assert (await http.post("/v1/work/claim", json=claim_body, headers=CLIENT)).status_code == 401


async def test_a_submission_repeated_under_its_id_answers_with_the_batch_stored_first(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    batch_id = str(uuid4())
    headers = {**CLIENT, "Holbuild-Batch-Id": batch_id}
    hint_touched = sa.text("SELECT updated_at FROM peak_hints WHERE package = 'pkg' AND theory = 'a'")
    async with coordinator.engine.begin() as conn:
        past = await conn.scalar(sa.text(
            "INSERT INTO peak_hints (package, theory, profile, peak_rss_mb, updated_at) "
            "VALUES ('pkg', 'a', 'default', 100, now() - interval '20 days') RETURNING updated_at"
        ))
    for attempt in range(2):
        response = await http.post("/v1/batches", content=batch_text(["a", "b"], [("b", "a")]), headers=headers)
        assert response.status_code == 201, response.text
        assert response.json()["batch_id"] == batch_id
        async with coordinator.engine.begin() as conn:
            if attempt == 0:
                assert await conn.scalar(hint_touched) > past
                await conn.execute(records.peak_hints.update().values(updated_at=past))
            else:
                assert await conn.scalar(hint_touched) == past

    async with coordinator.engine.connect() as conn:
        assert await conn.scalar(sa.text("SELECT count(*) FROM batches")) == 1
        assert await conn.scalar(sa.text("SELECT count(*) FROM actions")) == 2
    assert await states(http, batch_id) == {"a": "ready", "b": "waiting"}


async def test_a_slow_submission_is_logged_with_its_size_and_shape(
    http: httpx.AsyncClient, monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture
) -> None:
    monkeypatch.setattr(app_module, "SUBMIT_SLOW_SECONDS", 0.0)
    body = batch_text(["a", "b"], [("b", "a")])
    assert (await http.post("/v1/batches", content=body, headers=CLIENT)).status_code == 201
    assert (await http.post("/v1/batches", content="nonsense\n", headers=CLIENT)).status_code == 400

    assert f"POST /v1/batches of {len(body)} bytes (2 actions, 1 edges; batch id new)" in caplog.text
    assert "POST /v1/batches of 9 bytes (unparsed; batch id new)" in caplog.text


async def test_a_submission_slow_to_upload_is_logged(
    http: httpx.AsyncClient, monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture
) -> None:
    monkeypatch.setattr(app_module, "SUBMIT_SLOW_SECONDS", 0.5)
    body = batch_text(["a"]).encode()

    async def stalling() -> AsyncIterator[bytes]:
        yield body[:10]
        await asyncio.sleep(0.6)
        yield body[10:]

    response = await http.post("/v1/batches", content=stalling(), headers={**CLIENT, "Content-Length": str(len(body))})
    assert response.status_code == 201, response.text

    assert f"POST /v1/batches of {len(body)} bytes (1 actions, 0 edges; batch id new)" in caplog.text


@contextlib.asynccontextmanager
async def a_repeat_waiting_on_a_paused_submission(
    coordinator: Coordinator, batch_id: UUID
) -> AsyncIterator[tuple[AsyncConnection, int, asyncio.Task[UUID], asyncio.Task[UUID]]]:
    """The first submit stores its batch row and waits to insert actions. The repeat waits on the batch row."""
    batch = parse_batch(batch_text(["a"]))
    async with coordinator.engine.connect() as hold, coordinator.engine.connect() as observer:
        await observer.execution_options(isolation_level="AUTOCOMMIT")
        await hold.execute(sa.text("LOCK TABLE actions IN SHARE MODE"))
        holder = await hold.scalar(sa.text("SELECT pg_backend_pid()"))
        first = asyncio.create_task(coordinator.submit(batch, "default", batch_id=batch_id))
        repeat: asyncio.Task[UUID] | None = None
        try:
            async with asyncio.timeout(5):
                first_pid = await blocked_by(observer, holder)
            repeat = asyncio.create_task(coordinator.submit(batch, "default", batch_id=batch_id))
            async with asyncio.timeout(5):
                await blocked_by(observer, first_pid)
            assert not repeat.done()
            yield hold, first_pid, first, repeat
        finally:
            # A test that stopped early leaves no submission to store its batch after it.
            for task in (first, repeat):
                if task is not None:
                    task.cancel()
                    with contextlib.suppress(asyncio.CancelledError, Exception):
                        await task


async def stored_rows(coordinator: Coordinator) -> tuple[int, int]:
    async with coordinator.engine.connect() as conn:
        return (
            await conn.scalar(sa.text("SELECT count(*) FROM batches")),
            await conn.scalar(sa.text("SELECT count(*) FROM actions")),
        )


async def test_a_repeated_submission_waits_for_the_first_to_store_and_stores_nothing_more(
    coordinator: Coordinator,
) -> None:
    batch_id = uuid4()
    async with a_repeat_waiting_on_a_paused_submission(coordinator, batch_id) as (hold, _, first, repeat):
        await hold.commit()
        assert await asyncio.wait_for(first, 10) == batch_id
        assert await asyncio.wait_for(repeat, 10) == batch_id

    assert await stored_rows(coordinator) == (1, 1)


async def test_a_repeated_submission_stores_the_batch_when_the_first_fails(coordinator: Coordinator) -> None:
    batch_id = uuid4()
    async with a_repeat_waiting_on_a_paused_submission(coordinator, batch_id) as (hold, first_pid, first, repeat):
        await hold.execute(sa.text("SELECT pg_cancel_backend(:pid)"), {"pid": first_pid})
        with pytest.raises(sa.exc.DBAPIError, match="canceling statement"):
            await asyncio.wait_for(first, 10)
        await hold.rollback()
        assert await asyncio.wait_for(repeat, 10) == batch_id

    assert await stored_rows(coordinator) == (1, 1)


async def test_empty_batch_is_done(http: httpx.AsyncClient) -> None:
    batch_id = await submit(http, [])

    assert (await batch(http, batch_id))["state"] == "done"


async def test_claim_leases_once_and_skips_locked_rows(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: Any
) -> None:
    await submit(http, ["a", "b"])

    async with remote_exec_engine.connect() as blocker, blocker.begin():
        await blocker.execute(
            sa.text("SELECT 1 FROM actions WHERE input_key = :key FOR UPDATE"), {"key": input_key("a")}
        )
        # A claim racing an open transaction on "a" takes "b" instead of waiting.
        assert (await claim(http))["theory"] == "pkg:b"  # pyright: ignore[reportOptionalSubscript]
        assert await claim(http) is None

    assert (await claim(http))["theory"] == "pkg:a"  # pyright: ignore[reportOptionalSubscript]
    assert await claim(http) is None


async def test_action_claim_carries_the_stored_readiness_and_lease_time(
    http: httpx.AsyncClient, coordinator: Coordinator,
) -> None:
    batch_id = await submit(http, ["a"])
    response = await claim(http)
    assert response is not None
    work = WorkerClaim.from_wire(response)
    assert work.trace is not None
    assert work.trace.request == str(batch_id)
    assert work.trace.file == work.theory and not work.trace.recheck
    async with coordinator.engine.connect() as conn:
        ready = await conn.scalar(sa.select(records.action_ready).where(records.action_batch == UUID(batch_id)))
        leased = await conn.scalar(sa.select(records.attempt_leased).where(records.attempt_token == UUID(work.attempt_token)))
    assert ready is not None and leased is not None
    assert work.trace.ready_us == round(ready.timestamp() * 1_000_000)
    assert work.trace.leased_us == round(leased.timestamp() * 1_000_000)


async def test_one_worker_takes_turns_between_batches(http: httpx.AsyncClient, cache: FakeCache) -> None:
    for prefix in "abc":
        await submit(http, [f"{prefix}1", f"{prefix}2"])

    # With nothing running, the batch that least recently had a claim goes next, not the oldest again.
    for name in ["a1", "b1", "c1", "a2", "b2", "c2"]:
        await build(http, cache, name)


async def test_a_new_batch_goes_ahead_of_a_wide_one_holding_workers(http: httpx.AsyncClient) -> None:
    await submit(http, ["w1", "w2", "w3", "w4"])
    for name in ["w1", "w2", "w3"]:
        await claim_named(http, name)

    await submit(http, ["n1", "n2"])
    await claim_named(http, "n1")
    # The new batch was claimed from last, but it still runs fewer actions.
    await claim_named(http, "n2")
    await claim_named(http, "w4")


async def test_build_claims_share_one_ranking_and_still_spread_over_batches(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Claims within claim_ranking_seconds of a ranking take turns over its batches, as fresh rankings would
    have them, without ranking again; once every batch it ranked is out of ready actions, a claim ranks again, and
    finds the actions made ready since."""
    coordinator.settings.claim_ranking_seconds = 3600
    rankings = 0
    rank = coordinator._rank

    async def counted(conn: Any, key: tuple[str, ...]) -> Any:
        nonlocal rankings
        rankings += 1
        return await rank(conn, key)

    monkeypatch.setattr(coordinator, "_rank", counted)
    await submit(http, ["a1", "a2", "a3"])
    await submit(http, ["b1", "b2"])
    claimed = [(await claim(http))["theory"] for _ in range(5)]
    assert claimed == ["pkg:a1", "pkg:b1", "pkg:a2", "pkg:b2", "pkg:a3"]
    assert rankings == 1
    assert await claim(http) is None
    assert rankings == 2

    # A batch that wasn't ranked drops the ranking as soon as it has a ready action.
    await submit(http, ["c1"])
    assert (await claim(http))["theory"] == "pkg:c1"
    assert rankings == 3


async def test_a_priority_batch_submitted_while_a_ranking_is_shared_is_claimed_next(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Making a batch the shared ranking lacks ready drops the ranking at once, so a priority batch submitted while
    claims share one goes first on the next claim, not once the ranking expires."""
    coordinator.settings.claim_ranking_seconds = 3600
    rankings = 0
    rank = coordinator._rank

    async def counted(conn: Any, key: tuple[str, ...]) -> Any:
        nonlocal rankings
        rankings += 1
        return await rank(conn, key)

    monkeypatch.setattr(coordinator, "_rank", counted)
    await submit(http, ["n1", "n2", "n3"])
    await claim_named(http, "n1")
    await submit(http, ["p1", "p2"], priority="1")
    await claim_named(http, "p1")
    await claim_named(http, "p2")
    await claim_named(http, "n2")
    assert rankings == 2


async def test_a_ranking_read_while_a_release_drops_rankings_is_not_shared(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A ranking whose read overlapped a release that made an unranked batch ready may predate that batch's
    actions, so the claims waiting for it use it once and later claims read again."""
    coordinator.settings.claim_ranking_seconds = 3600
    entered, go = asyncio.Event(), asyncio.Event()
    rank = coordinator._rank

    async def held(conn: Any, key: tuple[str, ...]) -> Any:
        ranking = await rank(conn, key)
        entered.set()
        await go.wait()
        return ranking

    await submit(http, ["a1", "a2"])
    monkeypatch.setattr(coordinator, "_rank", held)
    claiming = asyncio.create_task(claim(http))
    await entered.wait()
    await submit(http, ["b1"])
    go.set()
    assert (await claiming) is not None
    assert coordinator.rankings == {}


async def test_a_claim_after_a_release_waits_for_a_fresh_shared_ranking(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A release preserves single-flight reads; later claims wait for a post-release snapshot."""
    coordinator.settings.claim_ranking_seconds = 3600
    entered, go = asyncio.Event(), asyncio.Event()
    calls = 0
    rank = coordinator._rank

    async def first_held(conn: Any, key: tuple[str, ...]) -> Any:
        nonlocal calls
        calls += 1
        ranking = await rank(conn, key)
        if calls == 1:
            entered.set()
            await go.wait()
        return ranking

    await submit(http, ["n1", "n2"])
    monkeypatch.setattr(coordinator, "_rank", first_held)
    early = asyncio.create_task(claim(http))
    await entered.wait()
    await submit(http, ["p1"], priority="1")
    late = asyncio.create_task(claim_named(http, "p1"))
    go.set()
    await late
    assert (await early)["theory"] == "pkg:n1"
    assert calls == 2


async def test_empty_rankings_are_shared_by_idle_claim_bursts(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    coordinator.settings.claim_ranking_seconds = 3600
    coordinator.settings.run_slots = 0
    rankings = 0
    rank = coordinator._rank

    async def counted(conn: Any, key: tuple[str, ...]) -> Any:
        nonlocal rankings
        rankings += 1
        return await rank(conn, key)

    monkeypatch.setattr(coordinator, "_rank", counted)
    assert await claim(http) is None
    assert await asyncio.gather(*(claim(http) for _ in range(50))) == [None] * 50
    assert rankings == 1
    await submit(http, ["new"])
    await claim_named(http, "new")
    assert rankings == 2


async def test_exhausted_rankings_refresh_once_outside_claim_transactions(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    coordinator.settings.claim_ranking_seconds = 3600
    coordinator.settings.run_slots = 0
    batch_id = await submit(http, ["a"])
    await claim_named(http, "a")
    entered, go = asyncio.Event(), asyncio.Event()
    rankings = 0
    rank = coordinator._rank

    async def held(conn: Any, key: tuple[str, ...]) -> Any:
        nonlocal rankings
        rankings += 1
        entered.set()
        await go.wait()
        return await rank(conn, key)

    monkeypatch.setattr(coordinator, "_rank", held)
    claims = [asyncio.create_task(claim(http)) for _ in range(50)]
    try:
        await asyncio.wait_for(entered.wait(), 2)
        # Another connection can still serve a batch read while the one shared refresh waits.
        assert await asyncio.wait_for(coordinator.get(UUID(batch_id)), 2) is not None
    finally:
        go.set()
    assert await asyncio.gather(*claims) == [None] * 50
    assert rankings == 1


async def test_failed_shared_rankings_return_503_without_per_claim_fallbacks(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    entered, joined, go = asyncio.Event(), asyncio.Event(), asyncio.Event()
    calls = 0
    claimers = 0
    rank = coordinator._rank
    current_ranking = coordinator._current_ranking

    async def join_ranking(key: tuple[str, ...], *, after: float = 0) -> Any:
        nonlocal claimers
        claimers += 1
        if claimers == 20:
            joined.set()
        # Enter the shared read before yielding to the task that releases its failure.
        return await current_ranking(key, after=after)

    async def failing_once(conn: Any, key: tuple[str, ...]) -> Any:
        nonlocal calls
        calls += 1
        if calls == 1:
            entered.set()
            await go.wait()
            raise sa.exc.TimeoutError("pool")
        return await rank(conn, key)

    monkeypatch.setattr(coordinator, "_rank", failing_once)
    monkeypatch.setattr(coordinator, "_current_ranking", join_ranking)
    await submit(http, ["a"])
    requests = [
        asyncio.create_task(post_claim(http, {"tier": "standard", "worker": "w"}))
        for _ in range(20)
    ]
    try:
        await asyncio.wait_for(asyncio.gather(entered.wait(), joined.wait()), 2)
    finally:
        go.set()
    responses = await asyncio.gather(*requests)
    assert [r.status_code for r in responses] == [503] * 20
    assert calls == 1
    await claim_named(http, "a")
    assert calls == 2


async def test_claims_take_the_deepest_then_the_widest_action_of_a_batch_first(
    http: httpx.AsyncClient, remote_exec_engine: Any
) -> None:
    # A diamond d <- l, r <- j, a spine b1 <- b2 <- b3, a fan f <- f1..f4 and a lone a. d and b1 both head two
    # levels of dependents, d three of them (j counted once) and b1 two; f heads one level of four.
    diamond = [("l", "d"), ("r", "d"), ("j", "l"), ("j", "r")]
    spine = [("b2", "b1"), ("b3", "b2")]
    fan = [(f"f{i}", "f") for i in range(1, 5)]
    names = ["a", "d", "j", "l", "r", "b1", "b2", "b3", "f", "f1", "f2", "f3", "f4"]
    await submit(http, names, diamond + spine + fan)

    async with remote_exec_engine.connect() as connection:
        rows = await connection.execute(sa.text("SELECT theory, critical_depth, descendant_count FROM actions"))
        priority = {theory.removeprefix("pkg:"): (depth, count) for theory, depth, count in rows}
    assert priority == {
        "a": (0, 0),
        "d": (2, 3),
        "l": (1, 1),
        "r": (1, 1),
        "j": (0, 0),
        "b1": (2, 2),
        "b2": (1, 1),
        "b3": (0, 0),
        "f": (1, 4),
        **{f"f{i}": (0, 0) for i in range(1, 5)},
    }
    for name in ["d", "b1", "f", "a"]:
        await claim_named(http, name)


async def test_built_parent_releases_child_only_once_its_key_is_in_the_cache(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    batch_id = await submit(http, ["a", "b"], [("b", "a")])

    # "a" reports built but its key isn't in /ac/: it is re-queued, "b" keeps waiting.
    token = await claim_named(http, "a")
    assert (await complete(http, token, result("a", "built"))).status_code == 200
    assert await states(http, batch_id) == {"a": "ready", "b": "waiting"}

    # The cache can't answer: "b" waits for the next sweep.
    token = await claim_named(http, "a")
    cache.keys.add(ac_key("a"))
    cache.broken.add(ac_key("a"))
    assert (await complete(http, token, result("a", "cached"))).status_code == 200
    assert await states(http, batch_id) == {"a": "done", "b": "waiting"}

    cache.broken.clear()
    await coordinator.sweep()
    assert await states(http, batch_id) == {"a": "done", "b": "ready"}

    await build(http, cache, "b")
    assert (await batch(http, batch_id))["state"] == "done"


async def test_child_is_released_only_once_every_parent_key_is_in_the_cache(
    http: httpx.AsyncClient, cache: FakeCache
) -> None:
    batch_id = await submit(http, ["a", "b", "c"], [("c", "a"), ("c", "b")])
    tokens = await claim_all(http, 2)
    await complete_built(http, cache, tokens["a"], "a")
    # "b" reports built without a cache entry.
    assert (await complete(http, tokens["b"], result("b", "built"))).status_code == 200
    assert await states(http, batch_id) == {"a": "done", "b": "ready", "c": "waiting"}

    await build(http, cache, "b")
    assert await states(http, batch_id) == {"a": "done", "b": "done", "c": "ready"}


async def test_a_parent_whose_blob_expired_is_built_again_once_its_child_cant_restore_it(
    http: httpx.AsyncClient, cache: FakeCache
) -> None:
    # The cache holds the entry of "a" (a release asks for nothing more), but one of its blobs has expired, so the
    # worker that runs "b" can't restore "a" and reports it missing.
    batch_id = await submit(http, ["a", "b"], [("b", "a")])
    await build(http, cache, "a")
    assert await states(http, batch_id) == {"a": "done", "b": "ready"}
    token = await claim_named(http, "b")
    record = result("b", "failed", "input-missing", missing=f"theory {input_key('a')}")
    assert (await complete(http, token, record)).status_code == 200
    assert await states(http, batch_id) == {"a": "ready", "b": "waiting"}

    # Building "a" again uploads its blobs again.
    await build(http, cache, "a")
    assert await states(http, batch_id) == {"a": "done", "b": "ready"}
    await build(http, cache, "b")
    assert (await batch(http, batch_id))["state"] == "done"


async def test_a_parent_built_again_for_a_missing_input_takes_back_its_other_ready_children(
    http: httpx.AsyncClient, cache: FakeCache
) -> None:
    batch_id = await submit(http, ["a", "b", "c"], [("b", "a"), ("c", "a")])
    await build(http, cache, "a")
    assert await states(http, batch_id) == {"a": "done", "b": "ready", "c": "ready"}
    claimed = await claim(http)
    assert claimed is not None
    name = claimed["theory"].removeprefix("pkg:")
    record = result(name, "failed", "input-missing", missing=f"theory {input_key('a')}")
    assert (await complete(http, claimed["attempt_token"], record)).status_code == 200
    assert await states(http, batch_id) == {"a": "ready", "b": "waiting", "c": "waiting"}

    await build(http, cache, "a")
    assert await states(http, batch_id) == {"a": "done", "b": "ready", "c": "ready"}


async def test_a_parent_found_in_the_cache_is_not_asked_about_again_until_an_input_goes_missing(
    http: httpx.AsyncClient, cache: FakeCache
) -> None:
    batch_id = await submit(http, ["a", "b", "c", "d"], [("b", "a"), ("c", "a"), ("c", "b"), ("d", "a"), ("d", "c")])
    await build(http, cache, "a")
    await build(http, cache, "b")
    # Releasing "c" needs "a" again, which was found whole when "b" was released.
    assert cache.asked == [ac_key("a"), ac_key("b")]
    assert await states(http, batch_id) == {"a": "done", "b": "done", "c": "ready", "d": "waiting"}

    # A blob "c" needs expired: it goes back to waiting, and releasing it asks about both its parents again.
    token = await claim_named(http, "c")
    record = result("c", "failed", "input-missing", missing=f"blob {'b' * 64}")
    assert (await complete(http, token, record)).status_code == 200
    assert sorted(cache.asked[2:]) == sorted([ac_key("a"), ac_key("b")])
    await build(http, cache, "c")
    assert cache.asked[4:] == [ac_key("c")]
    assert await states(http, batch_id) == {"a": "done", "b": "done", "c": "done", "d": "ready"}


async def test_concurrent_releases_share_one_check_of_a_parent(cache: FakeCache, coordinator: Coordinator) -> None:
    cache.keys.add(ac_key("a"))
    cache.hold = asyncio.Event()
    checks = [asyncio.create_task(coordinator._in_cache(ac_key("a"), asyncio.Semaphore(1))) for _ in range(5)]
    await asyncio.sleep(0.1)  # every check is waiting on the first one's GET
    cache.hold.set()
    assert await asyncio.gather(*checks) == [True] * 5
    assert cache.asked == [ac_key("a")]


async def test_releases_sharing_a_check_spend_one_request_of_their_limit_on_it(
    cache: FakeCache, coordinator: Coordinator
) -> None:
    cache.keys |= {ac_key("a"), ac_key("b")}
    cache.hold = asyncio.Event()
    limit = asyncio.Semaphore(2)
    # Three releases ask about "a" and one about "b": one request each is in flight, the two the limit allows.
    checks = [asyncio.create_task(coordinator._in_cache_all({ac_key(name)}, limit)) for name in ["a", "a", "a", "b"]]
    await asyncio.wait_for(wait_until(lambda: cache.held == 2), 5)
    cache.hold.set()
    assert [present for check in checks for present in (await check).values()] == [True] * 4
    assert sorted(cache.asked) == sorted([ac_key("a"), ac_key("b")])


async def test_a_check_begun_before_an_input_went_missing_is_not_remembered(
    cache: FakeCache, coordinator: Coordinator
) -> None:
    cache.keys.add(ac_key("a"))
    cache.hold = asyncio.Event()
    check = asyncio.create_task(coordinator._in_cache(ac_key("a"), asyncio.Semaphore(1)))
    await asyncio.sleep(0.1)
    coordinator._forget_cache_findings()  # what an input-missing result does
    cache.hold.set()
    assert await check is True
    assert await coordinator._in_cache(ac_key("a"), asyncio.Semaphore(1)) is True
    assert cache.asked == [ac_key("a"), ac_key("a")]


async def test_a_release_asks_the_cache_about_its_parents_at_once(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    batch_id = await submit(http, ["a", "b", "c"], [("c", "a"), ("c", "b")])
    tokens = await claim_all(http, 2)
    cache.keys |= {ac_key("a"), ac_key("b")}
    cache.hold = asyncio.Event()
    for name in ("a", "b"):
        assert await coordinator.complete(UUID(tokens[name]), parse_result(result(name, "built")))
    try:
        await asyncio.wait_for(wait_until(lambda: cache.held == 2), 5)
    finally:
        cache.hold.set()
    await coordinator.released()
    assert await states(http, batch_id) == {"a": "done", "b": "done", "c": "ready"}


async def stored_state(coordinator: Coordinator, batch_id: str, name: str) -> str | None:
    """The state of action ``name``, read without ``http``, whose requests wait for every release to finish."""
    async with coordinator.engine.connect() as conn:
        return await conn.scalar(
            sa.text("SELECT state FROM actions WHERE batch_id = :batch_id AND input_key = :input_key"),
            {"batch_id": UUID(batch_id), "input_key": input_key(name)},
        )


async def test_a_pass_over_every_batch_releases_each_batch_without_waiting_for_the_others(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    slow = await submit(http, ["a", "ca"], [("ca", "a")])
    quick = await submit(http, ["b", "cb"], [("cb", "b")])
    tokens = await claim_all(http, 2)
    # Both children's parents are done, but the cache can't answer for them yet, so both stay waiting.
    cache.keys |= {ac_key("a"), ac_key("b")}
    cache.broken |= {ac_key("a"), ac_key("b")}
    for name in ("a", "b"):
        assert await coordinator.complete(UUID(tokens[name]), parse_result(result(name, "built")))
    await coordinator.released()

    # The next pass over every batch releases "cb" while the cache is still answering for "ca"'s parent.
    cache.broken.clear()
    cache.hold, cache.hold_only = asyncio.Event(), {ac_key("a")}
    coordinator.request_release()
    try:
        await asyncio.wait_for(wait_until(lambda: cache.held == 1), 5)
        for _ in range(500):
            if await stored_state(coordinator, quick, "cb") == "ready":
                break
            await asyncio.sleep(0.01)
        assert await stored_state(coordinator, quick, "cb") == "ready"
    finally:
        cache.hold.set()
    await coordinator.released()
    assert await states(http, slow) == {"a": "done", "ca": "ready"}


async def test_a_pass_over_every_batch_finishes_the_others_when_one_batch_fails(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    failing = await submit(http, ["x", "cx"], [("cx", "x")])
    held = await submit(http, ["y", "cy"], [("cy", "y")])
    tokens = await claim_all(http, 2)
    cache.keys |= {ac_key("x"), ac_key("y")}
    cache.broken |= {ac_key("x"), ac_key("y")}
    for name in ("x", "y"):
        assert await coordinator.complete(UUID(tokens[name]), parse_result(result(name, "built")))
    await coordinator.released()

    # Writing "cx" ready fails while the cache is still answering for "cy"'s parent.
    lock_batch = coordinator._lock_batch
    failed = asyncio.Event()

    async def fail_one(conn: Any, batch_id: UUID) -> str | None:
        if batch_id == UUID(failing):
            failed.set()
            raise RuntimeError("lost the database")
        return await lock_batch(conn, batch_id)

    monkeypatch.setattr(coordinator, "_lock_batch", fail_one)
    cache.broken.clear()
    cache.hold, cache.hold_only = asyncio.Event(), {ac_key("y")}
    coordinator.request_release()
    released = asyncio.ensure_future(coordinator.released())
    try:
        await asyncio.wait_for(failed.wait(), 5)
        await asyncio.sleep(0.1)
        assert not released.done()
    finally:
        cache.hold.set()
    await asyncio.wait_for(released, 5)
    assert await stored_state(coordinator, held, "cy") == "ready"
    assert await stored_state(coordinator, failing, "cx") == "waiting"


async def test_a_batch_asked_for_is_released_during_a_pass_over_every_batch(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "RELEASE_CACHE_CHECKS", 1)
    passed = await submit(http, ["a1", "a2", "ca"], [("ca", "a1"), ("ca", "a2")])
    asked = await submit(http, ["b", "cb"], [("cb", "b")])
    tokens = await claim_all(http, 3)
    # "ca"'s parents are done, but the cache can't answer for them yet, so "ca" stays waiting.
    cache.keys |= {ac_key("a1"), ac_key("a2"), ac_key("b")}
    cache.broken |= {ac_key("a1"), ac_key("a2")}
    for name in ("a1", "a2"):
        assert await coordinator.complete(UUID(tokens[name]), parse_result(result(name, "built")))
    await coordinator.released()
    assert (await states(http, passed))["ca"] == "waiting"

    # A pass over every batch waits on the cache for "ca"'s parents, one at a time, while "b" completes: "cb" is
    # released by the release "b"'s completion asks for, and wouldn't be by the held pass either.
    cache.broken.clear()
    cache.hold, cache.hold_only = asyncio.Event(), {ac_key("a1"), ac_key("a2")}
    coordinator.request_release()
    try:
        await asyncio.wait_for(wait_until(lambda: cache.held == 1), 5)
        assert await coordinator.complete(UUID(tokens["b"]), parse_result(result("b", "built")))
        await asyncio.wait_for(wait_until(lambda: coordinator.releasers[False].done()), 5)
        assert await stored_state(coordinator, asked, "cb") == "ready"
    finally:
        cache.hold.set()
    await coordinator.released()
    assert (await states(http, passed))["ca"] == "ready"


async def test_completions_and_sweeps_answer_while_releases_wait_on_the_cache(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    batch_id = await submit(http, ["a", "b", "c"], [("c", "a"), ("c", "b")])
    tokens = await claim_all(http, 2)
    cache.keys |= {ac_key("a"), ac_key("b")}
    cache.hold = asyncio.Event()

    # Neither the completions nor the sweep wait for the release that asks the held cache about "c"'s parents.
    for name in ("a", "b"):
        completed = coordinator.complete(UUID(tokens[name]), parse_result(result(name, "built")))
        assert await asyncio.wait_for(completed, 5)
    await asyncio.wait_for(coordinator.sweep(), 5)
    assert not all(releaser.done() for releaser in coordinator.releasers.values())

    cache.hold.set()
    await coordinator.released()
    assert await states(http, batch_id) == {"a": "done", "b": "done", "c": "ready"}
    assert sorted(cache.asked) == sorted([ac_key("a"), ac_key("b")])  # the sweep's pass found both remembered


async def test_retried_action_waits_for_a_parent_requeued_while_it_ran(
    http: httpx.AsyncClient, cache: FakeCache
) -> None:
    batch_id = await submit(http, ["a", "b", "c"], [("b", "a"), ("c", "a")])
    await build(http, cache, "a")
    tokens = await claim_all(http, 2)
    token_b, token_c = tokens["b"], tokens["c"]

    # "c" finds "a" evicted, so "a" is built again; "b", still running, then fails to publish.
    cache.keys.discard(ac_key("a"))
    record = result("c", "failed", "input-missing", missing=f"theory {input_key('a')}")
    assert (await complete(http, token_c, record)).status_code == 200
    assert (await complete(http, token_b, result("b", "failed", "publish"))).status_code == 200
    assert await states(http, batch_id) == {"a": "ready", "b": "waiting", "c": "waiting"}

    await build(http, cache, "a")
    assert await states(http, batch_id) == {"a": "done", "b": "ready", "c": "ready"}


async def test_expired_lease_returns_the_action_and_drops_the_old_token(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, remote_exec_engine: Any
) -> None:
    batch_id = await submit(http, ["a"])
    old = await claim_named(http, "a")
    await backdate_leases(remote_exec_engine)

    assert (await http.post(f"/v1/work/{old}/heartbeat", headers=WORKER)).status_code == 409
    assert await claim(http) is None  # the sweep, not a claim, returns the action
    await coordinator.sweep()
    new = await claim_named(http, "a")
    assert new != old
    assert (await complete(http, old, result("a", "built"))).status_code == 409
    assert (await http.post(f"/v1/work/{new}/heartbeat", headers=WORKER)).status_code == 200

    await complete_built(http, cache, new, "a")
    assert (await batch(http, batch_id))["state"] == "done"


async def test_a_report_with_an_expired_lease_s_token_naming_another_running_action_is_refused(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: Any
) -> None:
    batch_id = await submit(http, ["a", "b"])
    tokens = await claim_all(http, 2)
    await backdate_leases(remote_exec_engine, "a")
    await coordinator.sweep()

    assert (await complete(http, tokens["a"], result("b", "built"))).status_code == 409
    assert await states(http, batch_id) == {"a": "ready", "b": "running"}
    assert (await http.post(f"/v1/work/{tokens['b']}/heartbeat", headers=WORKER)).status_code == 200


@pytest.mark.parametrize("earlier_completion", [False, True])
async def test_lease_expiring_on_every_attempt_fails_the_batch(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: Any, earlier_completion: bool
) -> None:
    batch_id = await submit(http, ["a"])
    expired_workers = []
    for worker in ("w1", "w2", "w3"):
        claimed = (
            await post_claim(http, {"tier": "standard", "worker": worker})
        ).json()
        assert claimed["theory"] == "pkg:a"
        if worker == "w1" and earlier_completion:
            record = result("a", "failed", "publish", proof_attempt="0123456789ABCDEF")
            assert (await complete(http, claimed["attempt_token"], record)).status_code == 200
            continue
        expired_workers.append(worker)
        await backdate_leases(remote_exec_engine)
        await coordinator.sweep()
        if worker == "w2":
            action = (await batch(http, batch_id))["actions"][0]
            assert (action["state"], action["last_failure"], action["failure_detail"]) == (
                "ready", "lease expired", ", ".join(expired_workers)
            )

    assert await claim(http) is None
    status = await batch(http, batch_id)
    detail = ", ".join(expired_workers)
    assert (status["state"], status["failure"]) == ("failed", f"pkg:a: lease expired 3 times: {detail}")
    action = status["actions"][0]
    assert (action["last_failure"], action["failure_detail"]) == ("lease expired 3 times", detail)
    assert "proof_attempt" not in action
    assert action["log_sha256"] == ("a" * 64 if earlier_completion else None)


async def test_a_lease_whose_claim_never_reached_its_worker_goes_back_when_it_claims_again(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache
) -> None:
    batch_id = await submit(http, ["a"])
    lost = (await claim(http, worker="w9"))["attempt_token"]

    assert await claim(http, "high", worker="w9") is None
    action = (await batch(http, batch_id))["actions"][0]
    assert (action["attempts"], action["last_failure"], action["failure_detail"]) == (
        0, "unavailable", "w9 went on without this lease: its claim's answer or its result was lost"
    )
    assert (await http.post(f"/v1/work/{lost}/heartbeat", headers=WORKER)).status_code == 409
    await coordinator.released()
    token = (await claim(http, worker="w9"))["attempt_token"]
    await complete_built(http, cache, token, "a")
    assert (await batch(http, batch_id))["state"] == "done"


async def test_a_claim_that_gets_an_action_ends_the_leases_its_worker_got_no_answer_for(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    batch_id = await submit(http, ["a", "b"])
    lost = await claim(http, worker="w9")
    held = await claim(http, worker="w9")
    assert lost is not None and held is not None

    actions = {a["theory"]: a for a in (await batch(http, batch_id))["actions"]}
    assert (actions[lost["theory"]]["attempts"], actions[lost["theory"]]["last_failure"]) == (0, "unavailable")
    assert (actions[held["theory"]]["state"], actions[held["theory"]]["attempts"]) == ("running", 1)
    assert (await http.post(f"/v1/work/{held['attempt_token']}/heartbeat", headers=WORKER)).status_code == 200


@pytest.mark.parametrize("quarantined", [False, True])
async def test_a_claim_whose_worker_has_gone_gives_its_action_back(
    http: httpx.AsyncClient, coordinator: Coordinator, quarantined: bool, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A worker stopped while its claim waited gets no answer: the action goes back at once, not when the lease
    expires, and its host isn't taken to run it. A quarantined host's probe claim gives it back too."""
    if quarantined:
        coordinator.hosts.infra_streak["host-a"] = (hosts_module.QUARANTINE_FAILURES, None)
        coordinator.hosts.probe_at["host-a", "ordinary"] = coordinator.clock() - timedelta(seconds=hosts_module.PROBE_SECONDS)
    batch_id = await submit(http, ["a"])
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            sa.text(
                "UPDATE actions SET interruptions = 2, last_failure = 'memory', failure_detail = 'earlier' "
                "WHERE batch_id = :batch_id"
            ),
            {"batch_id": batch_id},
        )

    left = False
    lease = coordinator._lease

    async def leaving(*args: Any, **kwargs: Any) -> Claim:
        nonlocal left
        claimed = await lease(*args, **kwargs)
        left = True
        return claimed

    async def gone() -> bool:
        return left

    monkeypatch.setattr(coordinator, "_lease", leaving)
    assert await coordinator.claim(["standard"], "w9", 0, gone, "host-a") is None and left
    await coordinator.released()
    (action,) = (await batch(http, batch_id))["actions"]
    assert (
        action["state"], action["attempts"], action["interruptions"], action["last_failure"], action["failure_detail"]
    ) == (
        "ready", 0, 2, "memory", "earlier"
    )
    assert not coordinator.hosts.leases and not coordinator.locality_index.host_keys.get("host-a")
    claimed = await coordinator.claim(["standard"], "w10")
    assert claimed is not None and claimed.theory == "pkg:a"


async def test_a_woken_claim_whose_worker_left_while_it_took_the_action_gives_it_back(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The worker is there while its claim waits and when a release wakes it, and goes while the claim takes the
    action: only the check after taking it can see that."""
    left = False
    claim_once = coordinator._claim

    async def leaving(*args: Any) -> Any:
        nonlocal left
        claimed, held_until = await claim_once(*args)
        left = claimed is not None
        return claimed, held_until

    async def gone() -> bool:
        return left

    monkeypatch.setattr(coordinator, "_claim", leaving)
    waiting = asyncio.create_task(coordinator.claim(["standard"], "w9", 10, gone))
    while not coordinator.claim_waiters:
        await asyncio.sleep(0.01)
    batch_id = await submit(http, ["a"])
    assert await waiting is None and left
    await coordinator.released()
    (action,) = (await batch(http, batch_id))["actions"]
    assert (
        action["state"], action["attempts"], action["interruptions"], action["last_failure"], action["failure_detail"]
    ) == (
        "ready", 0, 0, None, None
    )


async def test_a_claim_whose_worker_left_as_the_endpoint_answered_gives_its_action_back(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The worker is there through the coordinator's checks and leaves while the endpoint ends its unheld leases:
    the endpoint's last check gives the claim back and answers 204."""
    left = False
    leased = 0
    release_unheld = coordinator.release_unheld

    async def leaving(worker: str, held: str | None, before: datetime) -> None:
        nonlocal left, leased
        if held is not None:
            leased += 1
        await release_unheld(worker, held, before)
        left = True

    async def gone(_: Request) -> bool:
        return left

    monkeypatch.setattr(coordinator, "release_unheld", leaving)
    monkeypatch.setattr(Request, "is_disconnected", gone)
    batch_id = await submit(http, ["a"])
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            sa.text(
                "UPDATE actions SET interruptions = 2, last_failure = 'memory', failure_detail = 'earlier' "
                "WHERE batch_id = :batch_id"
            ),
            {"batch_id": batch_id},
        )
    # Exceed the combined interruption and attempt budgets on the same action.
    claims = coordinator.settings.max_interruptions + coordinator.settings.max_attempts + 1
    for _ in range(claims):
        left = False
        response = await post_claim(http, {"tier": "standard", "worker": "w9"})
        assert response.status_code == 204 and left
        await coordinator.released()
    (action,) = (await batch(http, batch_id))["actions"]
    assert (
        action["state"], action["attempts"], action["interruptions"], action["last_failure"], action["failure_detail"]
    ) == (
        "ready", 0, 2, "memory", "earlier"
    )
    assert leased == claims


@pytest.mark.parametrize("reply", ["claim", "heartbeat"])
async def test_a_late_reply_leaves_the_leases_its_worker_claimed_since(
    http: httpx.AsyncClient, coordinator: Coordinator, reply: str,
) -> None:
    batch_id = await submit(http, ["a", "b"])
    # The claim's arrival precedes its lease. The heartbeat sees that lease before it waits.
    arrived = datetime.now(UTC) if reply == "claim" else None
    old = await coordinator.claim(["standard"], "w9")
    if arrived is None:
        arrived = datetime.now(UTC)
    running = await coordinator.claim(["standard"], "w9")
    assert old is not None and running is not None

    if reply == "claim":
        await coordinator.release_unheld("w9", str(old.attempt_token), arrived)
    else:
        assert await coordinator.heartbeat(old.attempt_token, arrived)
    actions = {a["theory"]: a for a in (await batch(http, batch_id))["actions"]}
    assert (actions[running.theory]["state"], actions[running.theory]["attempts"]) == ("running", 1)


async def test_a_heartbeat_ends_the_leases_its_worker_got_no_answer_for(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    """A claim the worker gave up on can be leased after its next claim started: the lease it runs ends that one."""
    batch_id = await submit(http, ["a", "b"])
    late = await coordinator.claim(["standard"], "w9")
    held = await coordinator.claim(["standard"], "w9")
    assert late is not None and held is not None

    assert (await http.post(f"/v1/work/{held.attempt_token}/heartbeat", headers=WORKER)).status_code == 200
    actions = {a["theory"]: a for a in (await batch(http, batch_id))["actions"]}
    assert (actions[late.theory]["state"] != "running", actions[late.theory]["attempts"]) == (True, 0)
    assert (actions[held.theory]["state"], actions[held.theory]["attempts"]) == ("running", 1)
    assert (await http.post(f"/v1/work/{held.attempt_token}/heartbeat", headers=WORKER)).status_code == 200


async def test_a_key_another_batch_is_building_is_held_then_done_with_it(
    http: httpx.AsyncClient, cache: FakeCache
) -> None:
    leader = await submit(http, ["a"])
    token = await claim_named(http, "a")
    ready = await submit(http, ["a", "b"])
    waiting = await submit(http, ["p", "a", "c"], [("a", "p"), ("c", "a")])

    await claim_named(http, "b")
    await claim_named(http, "p")
    assert await claim(http) is None
    await complete_built(http, cache, token, "a")
    assert (await states(http, leader), await states(http, ready), await states(http, waiting)) == (
        {"a": "done"}, {"a": "done", "b": "running"}, {"p": "running", "a": "done", "c": "ready"}
    )
    assert {a["theory"]: a["log_sha256"] for a in (await batch(http, ready))["actions"]}["pkg:a"] == "a" * 64
    await claim_named(http, "c")
    assert await claim(http) is None


async def test_the_copies_of_a_build_are_done_by_a_release_and_no_claim_takes_one_before(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, monkeypatch: pytest.MonkeyPatch
) -> None:
    await submit(http, ["a"])
    token = await claim_named(http, "a")
    copies = [await submit(http, ["a", "c"], [("c", "a")]) for _ in range(3)]
    monkeypatch.setattr(coordinator, "request_release", lambda batch_id=None: None)

    run_id = "0123456789ABCDEF"
    await complete_built(http, cache, token, "a", proof_attempt=run_id, deps_heap="remote", heap_key="d" * 64)
    assert [await states(http, copy) for copy in copies] == [{"a": "ready", "c": "waiting"}] * 3
    assert await claim(http) is None
    await coordinator.release()
    assert [await states(http, copy) for copy in copies] == [{"a": "done", "c": "ready"}] * 3
    for copy in copies:
        a = next(action for action in (await batch(http, copy))["actions"] if action["theory"] == "pkg:a")
        assert (a["log_sha256"], a["proof_attempt"]) == ("a" * 64, run_id)
        assert (a["heap_key"], a["deps_heap"]) == ("d" * 64, None)
    assert coordinator.peers_done == {}


@pytest.mark.parametrize(
    ("second_status", "with_log"), [("built", True), ("built", False), ("cached", True)],
    ids=["built", "built-without-log", "cached"],
)
async def test_one_release_finishes_peer_builds_with_only_execution_logs(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, monkeypatch: pytest.MonkeyPatch,
    second_status: str, with_log: bool,
) -> None:
    await submit(http, ["a"])
    first = await claim_named(http, "a")
    second_batch = await submit(http, ["b"])
    second = await claim_named(http, "b")
    copy = await submit(http, ["a", "b", "c"], [("c", "a"), ("c", "b")])
    monkeypatch.setattr(coordinator, "request_release", lambda batch_id=None: None)

    cache.keys |= {ac_key("a"), ac_key("b")}
    assert (await complete(http, first, result("a", "built"))).status_code == 200
    rebuilt = int(second_status == "built")
    log_hash = "b" * 64
    second_result = result("b", second_status, phase_ms=f"rebuilt:{rebuilt}", log=f"{log_hash} 12")
    if not with_log:
        second_result = second_result.replace(f"log={log_hash} 12\n", "")
    assert (await complete(http, second, second_result)).status_code == 200
    assert await states(http, copy) == {"a": "ready", "b": "ready", "c": "waiting"}
    await coordinator.release(UUID(copy))
    assert await states(http, copy) == {"a": "done", "b": "done", "c": "ready"}
    actions = {a["theory"]: a for a in (await batch(http, copy))["actions"]}
    assert actions["pkg:a"]["log_sha256"] == "a" * 64
    assert actions["pkg:b"]["log_sha256"] == (log_hash if rebuilt and with_log else None)
    assert actions["pkg:b"]["timings"] == {"rebuilt": rebuilt}
    assert (await batch(http, second_batch))["actions"][0]["log_sha256"] == (log_hash if with_log else None)


async def test_a_copy_with_another_spec_is_claimed_while_the_build_runs_and_not_done_by_it(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache
) -> None:
    await submit(http, ["a"])
    token = await claim_named(http, "a")
    forced_a = f"action {input_key('a')} {ac_key('a')} {spec('a forced')} pkg:a\n"
    ready = await submit_text(http, "holbuild-action-batch-v1\n" + forced_a)
    second = await claim_named(http, "a")
    assert second != token
    waiting = await submit_text(
        http,
        "holbuild-action-batch-v1\n"
        f"action {input_key('p')} {ac_key('p')} {spec('p')} pkg:p\n{forced_a}edge {input_key('a')} {input_key('p')}\n"
    )

    await complete_built(http, cache, token, "a")
    await coordinator.release()
    assert (await states(http, ready), await states(http, waiting)) == ({"a": "running"}, {"p": "ready", "a": "waiting"})


async def test_a_held_action_wakes_a_waiting_claim_once_its_leader_fails(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)  # only the wake can end the wait in time
    leader = await submit(http, ["a"])
    token = await claim_named(http, "a")
    follower = await submit(http, ["a"])
    waiting = asyncio.create_task(coordinator.claim(["standard"], "w2", 30))
    await asyncio.sleep(0.5)
    assert not waiting.done()

    assert (await complete(http, token, result("a", "failed", "proof"))).status_code == 200
    assert (await asyncio.wait_for(waiting, 10)).theory == "pkg:a"
    assert (await states(http, leader), await states(http, follower)) == ({"a": "failed"}, {"a": "running"})


async def test_a_held_action_is_claimed_once_its_leaders_lease_expires(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: Any
) -> None:
    coordinator.settings.claim_ranking_seconds = 0  # nothing wakes the claims at expiry, before the sweep
    leader = await submit(http, ["a"])
    await claim_named(http, "a")
    follower = await submit(http, ["a"])
    assert await claim(http) is None

    await backdate_leases(remote_exec_engine)
    await claim_named(http, "a")  # before the sweep deletes the expired lease
    assert await states(http, follower) == {"a": "running"}
    await coordinator.sweep()
    assert await states(http, leader) == {"a": "ready"}
    assert await claim(http) is None


async def test_a_held_ready_build_names_the_batch_holding_it_and_when_that_batch_claimed_it(
    http: httpx.AsyncClient,
) -> None:
    leader = await submit(http, ["a"])
    await claim_named(http, "a")
    follower = await submit(http, ["a", "b"])
    forced = f"holbuild-action-batch-v1\naction {input_key('a')} {ac_key('a')} {spec('a forced')} pkg:a\n"
    forced_batch = await submit_text(http, forced)

    claimed_at = (await batch(http, leader))["actions"][0]["last_claimed_at"]
    held = {a["theory"]: (a["held_by"], a["held_since"]) for a in (await batch(http, follower))["actions"]}
    assert held == {"pkg:a": (leader, claimed_at), "pkg:b": (None, None)}
    # A copy with another spec isn't held; nor is the leader's own copy.
    for other in (forced_batch, leader):
        assert [(a["held_by"], a["held_since"]) for a in (await batch(http, other))["actions"]] == [(None, None)]


async def test_a_hold_that_starts_ends_or_is_claimed_again_after_ready_reaches_the_event_stream(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: Any, monkeypatch: pytest.MonkeyPatch
) -> None:
    coordinator.settings.claim_ranking_seconds = 0
    follower = await submit(http, ["a"])
    reads = 0
    changes = coordinator.changes

    async def counted(batch_id: UUID, since: int, held: Any = ()) -> Any:
        nonlocal reads
        reads += 1
        return await changes(batch_id, since, held)

    async def follow() -> list[dict[str, Any]]:
        async with http.stream("GET", f"/v1/batches/{follower}/events", headers=CLIENT) as response:
            return [json.loads(line) async for line in response.aiter_lines() if line]

    async def polled() -> None:
        start = reads
        async with asyncio.timeout(5):
            while reads < start + 2:  # Skip a poll already in progress.
                assert not stream.done()
                await asyncio.sleep(0.01)

    monkeypatch.setattr(coordinator, "changes", counted)
    stream = asyncio.create_task(follow())
    await polled()
    leader = await submit(http, ["a"], priority="1")
    await claim_named(http, "a")
    await polled()
    await backdate_leases(remote_exec_engine)
    await polled()
    expired = await coordinator.get(UUID(follower))  # an expired lease holds nothing, before the sweep deletes it
    assert expired is not None and (expired.actions[0].held_by, expired.actions[0].held_since) == (None, None)
    await coordinator.sweep()
    await claim_named(http, "a")
    await polled()
    assert (await http.post(f"/v1/batches/{follower}/cancel", headers=CLIENT)).status_code == 200

    async with asyncio.timeout(5):
        events = [(e["state"], e["held_by"], e["held_since"]) for e in await stream if e["type"] == "action"]
    claimed_at = (await batch(http, leader))["actions"][0]["last_claimed_at"]
    assert [state for state, _, _ in events] == ["ready", "ready", "ready", "ready", "cancelled"]
    assert events[0][1:] == events[2][1:] == events[4][1:] == (None, None)
    assert events[1][1] == events[3][1] == leader
    assert datetime.fromisoformat(events[1][2]) < datetime.fromisoformat(events[3][2])
    assert datetime.fromisoformat(events[3][2]) == datetime.fromisoformat(claimed_at)


async def test_a_held_build_leaves_the_idle_run_fallback_to_a_ready_run(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    coordinator.settings.run_slots = 1
    await submit(http, ["a"])
    await claim_named(http, "a")
    await submit(http, ["a"])
    await submit(http, ["run"], **{"class": "run"})
    claimed = await asyncio.wait_for(claim(http), 10)
    assert claimed is not None and claimed["theory"] == "pkg:run"


async def test_a_batch_whose_ready_actions_are_all_held_does_not_block_other_batches(
    http: httpx.AsyncClient,
) -> None:
    await submit(http, ["a"])
    await claim_named(http, "a")
    await submit(http, ["a"])  # ranks ahead of the next batch: older, with nothing running
    await submit(http, ["c"])

    await claim_named(http, "c")


async def test_a_key_another_batch_s_claim_is_leasing_is_passed_over_for_the_next(
    http: httpx.AsyncClient, remote_exec_engine: Any
) -> None:
    await submit(http, ["a", "b"])

    async with remote_exec_engine.connect() as other, other.begin():
        # Another batch's claim of "a", between its lock of the key and its commit.
        await other.execute(sql.LOCK_KEY, {"key": input_key("a"), "spec": spec("a")})
        await claim_named(http, "b")
        assert await claim(http) is None

    await claim_named(http, "a")


async def test_a_key_another_batch_leased_since_the_claim_read_the_leases_is_passed_over_for_the_next(
    http: httpx.AsyncClient, remote_exec_engine: Any, monkeypatch: pytest.MonkeyPatch
) -> None:
    leader = await submit(http, ["p", "a"], [("a", "p")])
    await claim_named(http, "p")  # the leader's "a" waits, so the claim below is the other batch's
    await submit(http, ["a", "b"])
    scalar = AsyncConnection.scalar

    async def lease_first(self: AsyncConnection, statement: Any, *args: Any, **kwargs: Any) -> Any:
        if statement is sql.LOCK_KEY:
            monkeypatch.setattr(AsyncConnection, "scalar", scalar)
            # The leader's claim of "a" commits after this claim's read of the leases, before its lock of the key.
            async with remote_exec_engine.begin() as connection:
                await connection.execute(
                    sa.text(
                        "INSERT INTO leases (attempt_token, batch_id, input_key, worker, expires_at) "
                        "VALUES (:token, :batch_id, :key, 'leader', now() + interval '1 minute')"
                    ),
                    {"token": uuid4(), "batch_id": leader, "key": input_key("a")},
                )
        return await scalar(self, statement, *args, **kwargs)

    monkeypatch.setattr(AsyncConnection, "scalar", lease_first)
    await claim_named(http, "b")


async def test_concurrent_claims_of_batches_sharing_keys_lease_each_key_once(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: Any
) -> None:
    names = [f"k{i:02}" for i in range(20)]
    await submit(http, names)
    await submit(http, names)

    claims = await asyncio.gather(*(coordinator.claim(["standard"], f"w{i}") for i in range(40)))
    async with remote_exec_engine.connect() as connection:
        leased = (await connection.execute(sa.text("SELECT input_key FROM leases"))).scalars().all()
    assert sorted(leased) == sorted(input_key(n) for n in names)
    assert sum(c is not None for c in claims) == len(names)


async def test_unknown_token_and_mismatched_result_are_refused(http: httpx.AsyncClient) -> None:
    await submit(http, ["a", "b"])
    token = await claim_named(http, "a")

    assert (await complete(http, str(uuid4()), result("a", "built"))).status_code == 409
    assert (await complete(http, token, result("b", "built"))).status_code == 400
    assert (await complete(http, token, "holbuild-action-result-v1\nstatus=weird\n")).status_code == 400
    assert (await http.post(f"/v1/work/{uuid4()}/heartbeat", headers=WORKER)).status_code == 409


async def test_a_waiting_claim_takes_an_action_that_becomes_ready_meanwhile(
    http: httpx.AsyncClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)  # only the wake can end the wait in time
    body = {"tier": "standard", "worker": "w1", "wait_s": 30}
    waiting = asyncio.create_task(post_claim(http, body))
    await asyncio.sleep(0.5)
    assert not waiting.done()

    await submit(http, ["a"])
    response = await asyncio.wait_for(waiting, 10)
    assert response.status_code == 200, response.text
    assert response.json()["theory"] == "pkg:a"


async def test_an_action_made_ready_wakes_one_of_the_waiting_claims(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)  # only wakes end the waits in time
    attempts = 0
    claim_once = coordinator._claim

    async def counted(tiers: list[str], ctx: ClaimCtx, *rest: Any) -> Any:
        nonlocal attempts
        attempts += 1
        return await claim_once(tiers, ctx, *rest)

    monkeypatch.setattr(coordinator, "_claim", counted)
    waiting = [asyncio.create_task(coordinator.claim(["standard"], f"w{i}", 30)) for i in range(10)]
    try:
        await wait_until(lambda: len(coordinator.claim_waiters) == len(waiting), 10)
        assert attempts == 10
        await submit(http, ["a"])
        done, pending = await asyncio.wait(waiting, timeout=10, return_when=asyncio.FIRST_COMPLETED)
        assert [task.result().theory for task in done] == ["pkg:a"]
        await wait_until(lambda: len(coordinator.claim_waiters) == len(pending), 10)
        # The grant wakes one more because the ranking doesn't know whether the batch has another action.
        assert attempts == 12
    finally:
        for task in waiting:
            task.cancel()
        await asyncio.gather(*waiting, return_exceptions=True)


async def test_an_action_made_ready_wakes_a_waiting_claim_that_takes_its_tier(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)  # only wakes end the waits in time
    # "a" peaked above the standard tier, so the next batch places it high.
    await submit(http, ["a"])
    token = await claim_named(http, "a")
    cache.keys.add(ac_key("a"))
    assert (await complete(http, token, result("a", "built", peak_rss_mb="5000"))).status_code == 200

    standard = [asyncio.create_task(coordinator.claim(["standard"], f"s{i}", 30)) for i in range(3)]
    await asyncio.sleep(0.2)
    high = asyncio.create_task(coordinator.claim(["high", "standard"], "h", 30))
    await asyncio.sleep(0.2)
    await submit(http, ["a"])
    claimed = await asyncio.wait_for(high, 10)
    assert claimed is not None and claimed.theory == "pkg:a"
    assert not any(task.done() for task in standard)
    for task in standard:
        task.cancel()
    await asyncio.gather(*standard, return_exceptions=True)


async def test_a_woken_claim_cancelled_hands_its_wake_to_the_next(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)  # only wakes end the waits in time
    first = asyncio.create_task(coordinator.claim(["standard"], "w1", 30))
    await asyncio.sleep(0.2)
    second = asyncio.create_task(coordinator.claim(["standard"], "w2", 30))
    await asyncio.sleep(0.2)
    claim_once = coordinator._claim
    hold = asyncio.Event()

    async def held(tiers: list[str], ctx: ClaimCtx, *rest: Any) -> Any:
        if ctx.worker == "w1":
            await hold.wait()  # cancelled while trying, after its wake
        return await claim_once(tiers, ctx, *rest)

    monkeypatch.setattr(coordinator, "_claim", held)
    await submit(http, ["a"])
    await asyncio.sleep(0.2)
    assert not second.done()
    first.cancel()
    claimed = await asyncio.wait_for(second, 10)
    assert claimed is not None and claimed.theory == "pkg:a"
    with contextlib.suppress(asyncio.CancelledError):
        await first


@pytest.mark.parametrize(
    ("tier", "workers", "order"),
    [
        ("standard", [(["high", "standard"], "host-a", 0), (["standard"], "warm", 0)], [1, 0]),
        ("standard", [(["high", "standard"], "host-b", 0), (["high", "standard"], "host-a", 0)], [1, 0]),
        ("high", [(["standard"], "warm", 0), (["high", "standard"], "host-b", 0)], [1]),
        ("high", [(["high"], None, 0), (["high"], "host-a", 0), (["high"], "host-a", 0)], [1, 2, 0]),
        # Lower-rank hosts (an on-demand base) fill before higher-rank ones (spot), whatever their ids.
        ("high", [(["high"], "host-a", 1), (["high"], "host-b", 0), (["high"], None, 0)], [1, 0, 2]),
        (
            "standard",
            [(["high", "standard"], "host-a", 1), (["standard"], "warm", 0), (["high", "standard"], "host-b", 0)],
            [1, 2, 0],
        ),
    ],
)
async def test_wakes_pack_compatible_hosts_with_fifo_ties(
    coordinator: Coordinator, tier: str, workers: list[tuple[list[str], str | None, int]], order: list[int]
) -> None:
    loop = asyncio.get_running_loop()
    wakes = [loop.create_future() for _ in workers]
    coordinator.claim_waiters = [
        ClaimWaiter(tiers, _claim_rank(tiers, host, rank), wake, False) for (tiers, host, rank), wake in zip(workers, wakes)
    ]
    cancelled = loop.create_future()
    cancelled.cancel()
    coordinator.claim_waiters.insert(0, ClaimWaiter([tier], _claim_rank([tier], "host-0"), cancelled, False))
    for index in order:
        coordinator._wake_claim(tier)
        assert wakes[index].result() == Wake(tier, False)
        assert all(wake.done() == (i in order[:order.index(index) + 1]) for i, wake in enumerate(wakes))
    coordinator._wake_claim(tier)
    assert coordinator.made_ready == len(order) + 1


async def test_tail_hosts_empty_once_demand_falls_after_a_peak_ran_every_theory_on_them(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    # Idle slots stay available across all submissions, even if a tail worker never receives another wake.
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", math.inf)
    hosts, slots, theories, demand = [f"host-{i}" for i in range(4)], 3, 12, 6
    running: deque[tuple[str, str, Claim]] = deque()
    claimed: asyncio.Queue[tuple[str, Claim]] = asyncio.Queue()
    waiting: list[asyncio.Task[None]] = []

    async def free_slot(host: str) -> None:
        claim = await coordinator.claim(["standard"], host, math.inf, host_id=host, host_rank=1)
        assert claim is not None
        await claimed.put((host, claim))

    for i in range(theories):
        name = f"peak-{i}"
        await submit_text(http, batch_text([name], theories={name: f"t{i}"}))
    for i in range(theories):
        host = hosts[i % len(hosts)]
        claim = await coordinator.claim(["standard"], host, host_id=host, host_rank=1)
        assert claim is not None
        running.append((host, f"peak-{claim.theory.removeprefix('pkg:t')}", claim))
    capacity = len(hosts) * slots
    assert len(running) == capacity
    tail_leases = []
    try:
        for step in range(48):
            while len(running) >= demand:
                host, name, claim = running.popleft()
                await complete_built(http, cache, str(claim.attempt_token), name)
                waiting.append(asyncio.create_task(free_slot(host)))
            for host in hosts:
                leases = sum(h == host for h, _, _ in running)
                coordinator.report_host(make_host_report(host, leases=leases, rank=1))
                for slot in range(slots):
                    coordinator.report_worker(host, f"{host}-{slot}", ["standard"])
            free_slots = capacity - len(running)
            await wait_until(lambda: len(coordinator.claim_waiters) == free_slots, timeout=10)
            name = f"s{step}"
            await submit_text(http, batch_text([name], theories={name: f"t{step % theories}"}))
            host, claim = await asyncio.wait_for(claimed.get(), 10)
            running.append((host, name, claim))
            tail_leases.append(sum(h in hosts[2:] for h, _, _ in running))
    finally:
        for task in waiting:
            task.cancel()
        await asyncio.gather(*waiting, return_exceptions=True)
    assert tail_leases[-12:] == [0] * 12, tail_leases


async def test_a_partly_drained_host_loses_work_to_a_full_one_and_empties(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    burst = ["high", "standard"]
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)  # only wakes end the waits in time
    workers = {"host-0": 2, "host-1": 4}
    running: deque[tuple[str, str, Claim]] = deque()
    claimed: asyncio.Queue[tuple[str, Claim]] = asyncio.Queue()
    waiting: list[asyncio.Task[None]] = []

    def report() -> None:
        for host, count in workers.items():
            leases = sum(h == host for h, _, _ in running)
            coordinator.report_host(make_host_report(host, leases=leases, rank=1))
            for slot in range(count):
                coordinator.report_worker(host, f"{host}-{slot}", burst)

    async def free_slot(host: str) -> None:
        claim = await coordinator.claim(burst, host, 30, host_id=host, host_rank=1)
        assert claim is not None
        await claimed.put((host, claim))

    for host in ["host-0", "host-1", "host-0", "host-1"]:
        await submit(http, [name := f"start-{len(running)}"])
        claim = await coordinator.claim(burst, host, host_id=host, host_rank=1)
        assert claim is not None
        running.append((host, name, claim))
    report()
    for host in ["host-1", "host-1"]:
        waiting.append(asyncio.create_task(free_slot(host)))
    drained_leases = []
    for step in range(12):
        host, name, claim = running.popleft()
        await complete_built(http, cache, str(claim.attempt_token), name)
        waiting.append(asyncio.create_task(free_slot(host)))
        report()
        await asyncio.sleep(0.05)
        await submit(http, [f"s{step}"])
        host, claim = await asyncio.wait_for(claimed.get(), 10)
        running.append((host, f"s{step}", claim))
        drained_leases.append(sum(h == "host-0" for h, _, _ in running))
    for task in waiting:
        task.cancel()
    await asyncio.gather(*waiting, return_exceptions=True)
    assert drained_leases[-8:] == [0] * 8, drained_leases


async def fail_on(http: httpx.AsyncClient, coordinator: Coordinator, host_id: str, failure: str | None) -> None:
    """Submit an action, claim one on ``host_id`` and complete it as built, or failed with ``failure``."""
    await submit(http, [f"f{uuid4().hex}"])
    claimed = await coordinator.claim(["high", "standard"], host_id, host_id=host_id)
    assert claimed is not None
    name = claimed.theory.removeprefix("pkg:")
    record = result(name, "built") if failure is None else result(name, "failed", failure)
    assert (await complete(http, str(claimed.attempt_token), record)).status_code == 200


async def test_a_host_whose_last_five_results_were_infrastructure_failures_gets_one_probe_claim_a_minute(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    now = coordinator.clock()
    coordinator.clock = lambda: now
    coordinator.report_host(make_host_report("host-a"))
    # A failure of the action's own breaks the streak; only five infrastructure failures in a row quarantine.
    for failure in ["internal", "disk", "toolchain", "publish", "memory", "unavailable", "internal", "disk", "toolchain"]:
        await fail_on(http, coordinator, "host-a", failure)
        assert coordinator.hosts.quarantine("host-a", coordinator.clock) is None
    await fail_on(http, coordinator, "host-a", "publish")
    assert coordinator.hosts.quarantine("host-a", coordinator.clock) == "failures"

    await submit(http, ["a"])
    assert await coordinator.claim(["high", "standard"], "w", host_id="host-a") is None
    assert await coordinator.claim(["high", "standard"], "w", host_id="host-b") is not None
    now += timedelta(seconds=hosts_module.PROBE_SECONDS - 1)
    assert await coordinator.claim(["high", "standard"], "w", host_id="host-a") is None
    # A probe failing in a way that says nothing of the host keeps the quarantine and the next probe a minute off.
    now += timedelta(seconds=1)
    await fail_on(http, coordinator, "host-a", "script")
    assert await coordinator.claim(["high", "standard"], "w", host_id="host-a") is None
    now += timedelta(seconds=hosts_module.PROBE_SECONDS)
    await fail_on(http, coordinator, "host-a", "internal")
    assert coordinator.hosts.quarantine("host-a", coordinator.clock) == "failures"
    now += timedelta(seconds=hosts_module.PROBE_SECONDS)
    await fail_on(http, coordinator, "host-a", None)
    assert coordinator.hosts.quarantine("host-a", coordinator.clock) is None


async def test_infrastructure_failures_of_one_batch_alone_quarantine_no_host(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    # A batch whose actions all fail, as on a toolchain that doesn't build, fails them on healthy hosts too.
    await submit(http, [f"b{i}" for i in range(hosts_module.QUARANTINE_FAILURES + 1)])
    for _ in range(hosts_module.QUARANTINE_FAILURES + 1):
        claimed = await coordinator.claim(["standard"], "w", host_id="host-a")
        assert claimed is not None
        record = result(claimed.theory.removeprefix("pkg:"), "failed", "toolchain")
        assert (await complete(http, str(claimed.attempt_token), record)).status_code == 200
        assert coordinator.hosts.quarantine("host-a", coordinator.clock) is None
    # Once its failures span batches, the host is to blame.
    await fail_on(http, coordinator, "host-a", "internal")
    assert coordinator.hosts.quarantine("host-a", coordinator.clock) == "failures"


@pytest.mark.parametrize("failure", ["proof", "timeout", "tactic-timeout", "memory"])
async def test_a_probe_that_ran_its_action_to_a_failure_of_its_own_ends_the_quarantine(
    http: httpx.AsyncClient, coordinator: Coordinator, failure: str
) -> None:
    now = coordinator.clock()
    coordinator.clock = lambda: now
    for _ in range(hosts_module.QUARANTINE_FAILURES):
        await fail_on(http, coordinator, "host-a", "internal")
    assert coordinator.hosts.quarantine("host-a", coordinator.clock) == "failures"
    now += timedelta(seconds=hosts_module.PROBE_SECONDS)
    await fail_on(http, coordinator, "host-a", failure)
    assert coordinator.hosts.quarantine("host-a", coordinator.clock) is None


async def test_a_completion_retried_after_a_failed_attempt_still_counts_for_its_host(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    coordinator.hosts.infra_streak["host-a"] = (hosts_module.QUARANTINE_FAILURES, None)
    await submit(http, ["a"])
    coordinator.hosts.probe_at["host-a", "ordinary"] = coordinator.clock() - timedelta(seconds=hosts_module.PROBE_SECONDS)
    claimed = await coordinator.claim(["standard"], "w", host_id="host-a")
    assert claimed is not None
    lock_batch = coordinator._lock_batch
    calls = 0

    async def flaky(*args: Any, **kwargs: Any) -> str | None:
        nonlocal calls
        calls += 1
        if calls == 1:
            raise TimeoutError("pool timeout")
        return await lock_batch(*args, **kwargs)

    monkeypatch.setattr(coordinator, "_lock_batch", flaky)
    with pytest.raises(TimeoutError):
        await coordinator.complete(claimed.attempt_token, parse_result(result("a", "built")))
    assert await coordinator.complete(claimed.attempt_token, parse_result(result("a", "built")))
    assert coordinator.hosts.quarantine("host-a", coordinator.clock) is None and coordinator.hosts.leases == {}


async def test_a_host_reporting_too_little_disk_gets_no_work_until_it_reports_room(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    await submit(http, ["a"])
    coordinator.report_host(make_host_report("host-a", disk_free=DISK_FLOOR - 1))
    assert coordinator.hosts.quarantine("host-a", coordinator.clock) == "disk"
    assert await coordinator.claim(["standard"], "w", host_id="host-a") is None

    coordinator.report_host(make_host_report("host-a", disk_free=DISK_FLOOR))
    assert await coordinator.claim(["standard"], "w", host_id="host-a") is not None


async def test_a_claim_reporting_only_its_host_id_is_quarantined_and_freshens_no_reading(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    await submit(http, ["a"])
    coordinator.report_host(make_host_report("host-a", disk_free=1 << 30))
    reported = coordinator.hosts.reports["host-a"]
    # A worker that can't read its host, as while an admission holds the cooperate dir's lock, sends only its id.
    body = {"tier": "standard", "worker": "w", "host": {"id": "host-a", "rank": 0}}
    response = await post_claim(http, body)
    assert response.status_code == 204, response.text
    assert coordinator.hosts.reports["host-a"] == reported


@pytest.mark.parametrize("read_before", [True, False])
async def test_a_failing_host_whose_workers_send_only_its_id_stays_quarantined(
    http: httpx.AsyncClient, coordinator: Coordinator, read_before: bool
) -> None:
    now = coordinator.clock()
    coordinator.clock = lambda: now
    if read_before:
        coordinator.report_host(make_host_report("host-a"))
    for _ in range(hosts_module.QUARANTINE_FAILURES):
        await fail_on(http, coordinator, "host-a", "internal")
    await submit(http, ["a"])
    body = {"tier": "standard", "worker": "w", "host": {"id": "host-a", "rank": 0}}
    for _ in range(3):
        now += timedelta(seconds=hosts_module.HOST_REPORT_SECONDS / 2)
        coordinator.hosts.probe_at["host-a", "ordinary"] = now  # no probe due: only the quarantine decides
        response = await post_claim(http, body)
        assert response.status_code == 204, response.text
        await coordinator.queue()
    assert coordinator.hosts.quarantine("host-a", coordinator.clock) == "failures"


async def test_a_disk_report_too_old_to_trust_quarantines_nothing(coordinator: Coordinator) -> None:
    coordinator.report_host(make_host_report("host-a", disk_free=1 << 30))
    reported = coordinator.clock()
    coordinator.clock = lambda: reported + timedelta(seconds=hosts_module.HOST_REPORT_SECONDS)
    assert coordinator.hosts.quarantine("host-a", coordinator.clock) is None


async def test_a_quarantined_hosts_claim_waits_apart_and_defers_nobody(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 0.01)
    coordinator.report_host(make_host_report("host-a", disk_free=1 << 30))
    waiting = asyncio.create_task(coordinator.claim(["high", "standard"], "w", 0.2, host_id="host-a"))
    await asyncio.sleep(0.05)
    assert coordinator.claim_waiters == []
    # A waiter parked before its host was quarantined neither defers a worse-ranked claim nor takes a wake.
    wake = asyncio.get_running_loop().create_future()
    coordinator.claim_waiters.append(ClaimWaiter(["high", "standard"], _claim_rank(["high", "standard"], "host-a"), wake, False))
    await submit(http, ["a"])
    assert not wake.done()
    assert await coordinator.claim(["high", "standard"], "tail", host_id="host-b", host_rank=1) is not None
    assert await waiting is None


async def test_a_worker_heartbeating_a_long_action_stays_counted_on_its_quarantined_host(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    await submit(http, ["a"])
    body = {"tier": "standard", "worker": "w1", "host": asdict(make_host_report("host-a", disk_free=100 << 30))}
    response = await post_claim(http, body)
    assert response.status_code == 200, response.text
    claimed = coordinator.clock()
    coordinator.clock = lambda: claimed + timedelta(seconds=hosts_module.HOST_REPORT_SECONDS)
    heartbeat = {"host": asdict(make_host_report("host-a", disk_free=1 << 30))}
    token = response.json()["attempt_token"]
    assert (await http.post(f"/v1/work/{token}/heartbeat", json=heartbeat, headers=WORKER)).status_code == 200
    await coordinator.queue()
    # Busy with its action, it leaves no capacity yet; once the action ends, it does.
    assert coordinator.hosts.quarantined_workers(coordinator.clock) == (0, 0)
    assert (await complete(http, token, result("a", "built"))).status_code == 200
    assert coordinator.hosts.quarantined_workers(coordinator.clock) == (1, 0)


async def test_quarantined_hosts_workers_do_not_count_as_capacity(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    coordinator.settings = coordinator.settings.model_copy(update={"warm_workers": 2, "max_burst_workers": 10})
    await submit(http, ["a", "b", "c"])
    for host, worker, tier in [("warm", "w1", "standard"), ("warm", "w2", "standard"), ("burst", "b1", "high")]:
        body = {"tier": tier, "worker": worker, "host": asdict(make_host_report(host, disk_free=100 << 30))}
        assert (await http.post("/v1/work/report", json=body, headers=WORKER)).status_code == 204
    assert (await coordinator.queue()).desired_burst_workers == 1

    coordinator.report_host(make_host_report("warm", disk_free=1 << 30))
    assert (await coordinator.queue()).desired_burst_workers == 3
    coordinator.report_host(make_host_report("warm"))
    assert (await coordinator.queue()).desired_burst_workers == 3
    coordinator.report_host(make_host_report("warm", disk_free=100 << 30))
    coordinator.report_host(make_host_report("burst", disk_free=1 << 30))
    # The quarantined burst worker is replaced, on top of the demand.
    assert (await coordinator.queue()).desired_burst_workers == 2
    hosts = (await http.get("/v1/queue", headers=CLIENT)).json()["hosts"]
    assert [(h["id"], h["quarantined"], h["disk_free"]) for h in hosts] == [("burst", "disk", 1 << 30), ("warm", None, 100 << 30)]


async def test_a_host_quarantined_mid_action_is_replaced_only_for_its_idle_workers(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    coordinator.settings = coordinator.settings.model_copy(update={"warm_workers": 2, "max_burst_workers": 10})
    await submit(http, ["a", "b", "c"])
    host = asdict(make_host_report("warm", disk_free=100 << 30))
    claim = {"tier": "standard", "worker": "w1", "host": host}
    assert (await post_claim(http, claim)).status_code == 200
    report = {"tier": "standard", "worker": "w2", "host": host}
    assert (await http.post("/v1/work/report", json=report, headers=WORKER)).status_code == 204
    assert (await coordinator.queue()).desired_burst_workers == 1

    # w1's running action keeps w1; only idle w2 needs a burst worker in its place: one each for b and c.
    coordinator.report_host(make_host_report("warm", disk_free=1 << 30))
    assert (await coordinator.queue()).desired_burst_workers == 2


async def test_a_quarantined_hosts_worker_whose_batch_was_cancelled_is_replaced_once_it_claims_again(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    coordinator.settings = coordinator.settings.model_copy(update={"warm_workers": 1, "max_burst_workers": 10})
    cancelled = await submit(http, ["a"])
    claim = {"tier": "standard", "worker": "w1", "host": asdict(make_host_report("warm", disk_free=100 << 30))}
    assert (await post_claim(http, claim)).status_code == 200
    assert (await http.post(f"/v1/batches/{cancelled}/cancel", headers=CLIENT)).status_code == 200
    await submit(http, ["b"])
    # The cancel took w1's lease, which no result ends; w1, back to claiming on its quarantined host, needs a
    # burst worker in its place for b.
    claim["host"] = asdict(make_host_report("warm", disk_free=1 << 30))
    assert (await post_claim(http, claim)).status_code == 204
    assert (await coordinator.queue()).desired_burst_workers == 1


@pytest.mark.parametrize("waiting_tiers", [["high", "standard"], ["standard"]])
async def test_new_tail_host_claim_defers_ready_work_to_a_better_waiter(
    http: httpx.AsyncClient, coordinator: Coordinator, waiting_tiers: list[str]
) -> None:
    batch_id = await submit(http, ["a"])
    wake = asyncio.get_running_loop().create_future()
    waiter = ClaimWaiter(waiting_tiers, _claim_rank(waiting_tiers, "host-a"), wake, False)
    coordinator.claim_waiters.append(waiter)
    assert await coordinator.claim(["high", "standard"], "tail", host_id="host-b") is None
    assert await states(http, batch_id) == {"a": "ready"}
    coordinator.claim_waiters.remove(waiter)
    claimed = await coordinator.claim(waiting_tiers, "preferred", host_id="host-a")
    assert claimed is not None and claimed.theory == "pkg:a"


async def test_rechecking_tail_host_defers_ready_work_to_a_better_waiter(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 0.01)
    attempts = 0
    first_attempt_finished = False
    batch_id = ""
    claim_once = coordinator._claim
    wake = asyncio.get_running_loop().create_future()
    waiter = ClaimWaiter(["high", "standard"], _claim_rank(["high", "standard"], "host-a"), wake, False)

    async def counted(tiers: list[str], ctx: ClaimCtx, *rest: Any) -> Any:
        nonlocal attempts, first_attempt_finished
        attempts += 1
        claimed = await claim_once(tiers, ctx, *rest)
        first_attempt_finished = True
        return claimed

    async def disconnected() -> bool:
        nonlocal batch_id
        if first_attempt_finished and not batch_id:
            # The tail has tried once and is outside claim_waiters, so the ready action doesn't wake it.
            batch_id = await submit(http, ["a"])
            coordinator.claim_waiters.append(waiter)
        return False

    monkeypatch.setattr(coordinator, "_claim", counted)
    assert await coordinator.claim(["high", "standard"], "tail", 0.5, disconnected, "host-b") is None
    assert attempts == 1
    assert await states(http, batch_id) == {"a": "ready"}
    coordinator.claim_waiters.remove(waiter)
    claimed = await coordinator.claim(["high", "standard"], "preferred", host_id="host-a")
    assert claimed is not None and claimed.theory == "pkg:a"


async def test_a_tail_host_claims_while_more_builds_are_ready_than_better_waiters(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    await submit(http, ["a", "b"])
    await coordinator.queue()  # counts the ready builds
    wake = asyncio.get_running_loop().create_future()
    coordinator.claim_waiters.append(ClaimWaiter(["standard"], _claim_rank(["standard"], "host-a"), wake, False))
    claimed = await coordinator.claim(["standard"], "tail", host_id="host-b")
    # The lease wakes the better waiter for the build left.
    assert claimed is not None and wake.result().tier == "standard"
    # Another better waiter can take that build, though no count ran since.
    wake = asyncio.get_running_loop().create_future()
    coordinator.claim_waiters.append(ClaimWaiter(["standard"], _claim_rank(["standard"], "host-a"), wake, False))
    assert await coordinator.claim(["standard"], "tail", host_id="host-b") is None


@pytest.mark.parametrize("leased", [False, True], ids=["shared-ready-key", "single-flight"])
async def test_a_tail_host_defers_the_only_claimable_key_to_a_better_waiter(
    http: httpx.AsyncClient, coordinator: Coordinator, leased: bool,
) -> None:
    await submit(http, ["a"])
    if leased:
        assert await coordinator.claim(["standard"], "w", host_id="host-a") is not None
    await submit(http, ["a", "b"] if leased else ["a"])
    await coordinator.queue()
    wake = asyncio.get_running_loop().create_future()
    coordinator.claim_waiters.append(ClaimWaiter(["standard"], _claim_rank(["standard"], "host-a"), wake, False))
    assert await coordinator.claim(["standard"], "tail", host_id="host-b") is None


async def test_a_burst_host_above_the_scale_in_line_takes_no_build_the_hosts_below_it_have_workers_for(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    """More builds are ready than claims wait below the line, but its hosts' workers could take them all: one that
    just reported a result comes back for the next build. Once the builds outnumber those workers, the line takes in
    the burst host above it."""
    burst = ["high", "standard"]
    await submit(http, ["a", "b"])
    for worker in ["a0", "a1"]:
        coordinator.report_worker("host-a", worker, burst)
    coordinator.report_worker("host-b", "b0", burst)
    await coordinator.queue()  # counts the ready builds
    wake = asyncio.get_running_loop().create_future()
    coordinator.claim_waiters.append(ClaimWaiter(burst, coordinator._waiter_rank(burst, "host-a", 0), wake, False))
    assert await coordinator.claim(burst, "b0", host_id="host-b") is None
    await submit(http, ["c"])
    await coordinator.queue()
    assert await coordinator.claim(burst, "b0", host_id="host-b") is not None


async def test_a_lease_since_the_ready_builds_were_counted_takes_no_tail_host_onto_the_line(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    """The count still holds the build host-a's first worker leased; its second worker covers the other."""
    burst = ["high", "standard"]
    await submit(http, ["a", "b"])
    for worker in ["a0", "a1"]:
        coordinator.report_worker("host-a", worker, burst)
    coordinator.report_worker("host-b", "b0", burst)
    await coordinator.queue()
    assert await coordinator.claim(burst, "a0", host_id="host-a") is not None
    assert await coordinator.claim(burst, "b0", host_id="host-b") is None
    assert await coordinator.claim(burst, "a1", host_id="host-a") is not None


@pytest.mark.parametrize("counted", [True, False], ids=["counted", "uncounted"])
async def test_a_lease_passes_its_wake_to_a_tail_host_the_line_takes_in_with_it_counted(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, counted: bool
) -> None:
    """host-a's workers, one leased, cover one of the two builds another process made ready, whether or not the
    ready builds were counted since; host-b's waiting claim takes the other on the wake host-a's lease passes on."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)  # only the wake ends the wait in time
    burst = ["high", "standard"]
    for worker in ["a0", "a1"]:
        coordinator.report_worker("host-a", worker, burst)
    coordinator.report_worker("host-b", "b0", burst)
    await submit(http, ["x"])
    assert await coordinator.claim(burst, "a1", host_id="host-a") is not None
    tail = asyncio.create_task(coordinator.claim(burst, "b0", 30, host_id="host-b"))
    await wait_until(lambda: bool(coordinator.claim_waiters), timeout=5)
    (waiter,) = coordinator.claim_waiters
    with monkeypatch.context() as patch:
        patch.setattr(coordinator, "_wake_claim", lambda *args, **kwargs: False)
        await submit(http, ["a", "b"])
        if counted:
            await coordinator.queue()
    assert waiter in coordinator.claim_waiters and not waiter.wake.done()
    assert await coordinator.claim(burst, "a0", host_id="host-a") is not None
    assert waiter.wake.done() and waiter.wake.result() is not None
    assert await asyncio.wait_for(tail, 5) is not None


async def test_the_standard_line_counts_no_slot_of_a_worker_that_takes_only_high_work(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    """host-h is fuller than host-d, so first on the line, but its idle workers can't take the standard build."""
    await submit(http, ["a"])
    for worker in ["h0", "h1"]:
        coordinator.report_worker("host-h", worker, ["high"])
    coordinator.report_worker("host-d", "d0", ["high", "standard"])
    await coordinator.queue()
    claimed = await coordinator.claim(["high", "standard"], "d0", host_id="host-d")
    assert claimed is not None and claimed.theory == "pkg:a"


async def test_a_burst_claim_woken_for_high_work_takes_no_standard_build_above_the_standard_line(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    """host-b is on the high line, where host-a's worker doesn't count, but above the standard line, which host-a's
    worker covers: woken for a high build another claim took, host-b's claim leaves the standard build to it."""
    burst = ["high", "standard"]
    await submit(http, ["s"])
    coordinator.report_worker("host-a", "a0", ["standard"])
    coordinator.report_worker("host-b", "b0", burst)
    await coordinator.queue()
    tail = asyncio.create_task(coordinator.claim(burst, "b0", 1, host_id="host-b"))
    while not coordinator.claim_waiters:
        await asyncio.sleep(0.01)
    coordinator._wake_claim("high")
    assert await asyncio.wait_for(tail, 10) is None


async def burst_hosts_running_a_parent(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> tuple[str, Claim, asyncio.Task[Claim | None]]:
    """A batch whose ``b`` waits on ``a``, which host-a's worker runs, while host-b's worker waits for a claim. The
    parent runs past TURNAROUND_SECONDS, so only its result tells that its worker was seen."""
    burst = ["high", "standard"]
    batch_id = await submit(http, ["a", "b"], [("b", "a")])
    coordinator.report_worker("host-a", "a0", burst)
    coordinator.report_worker("host-b", "b0", burst)
    parent = await coordinator.claim(burst, "a0", host_id="host-a")
    assert parent is not None and parent.theory == "pkg:a"
    tail = asyncio.create_task(coordinator.claim(burst, "b0", 30, host_id="host-b"))
    while not coordinator.claim_waiters:
        await asyncio.sleep(0.01)
    later = coordinator.clock() + timedelta(seconds=coordinator_module.TURNAROUND_SECONDS + 1)
    coordinator.clock = lambda: later
    return batch_id, parent, tail


async def child_ready(http: httpx.AsyncClient, coordinator: Coordinator, batch_id: str) -> None:
    async with asyncio.timeout(10):
        while (await states(http, batch_id))["b"] != "ready":
            await asyncio.sleep(0.01)
    await coordinator.queue()  # counts it


async def test_a_build_a_result_made_ready_waits_for_the_kept_hosts_worker_back_from_it_not_a_tail_hosts_claim(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)  # only wakes end the waits in time
    batch_id, parent, tail = await burst_hosts_running_a_parent(http, coordinator)
    await complete_built(http, cache, str(parent.attempt_token), "a")
    await child_ready(http, coordinator, batch_id)
    await asyncio.sleep(0.05)
    assert not tail.done()
    child = await coordinator.claim(["high", "standard"], "a0", host_id="host-a")
    assert child is not None and child.theory == "pkg:b"
    tail.cancel()
    with contextlib.suppress(asyncio.CancelledError):
        await tail


async def test_a_kept_hosts_worker_that_does_not_come_back_from_its_result_leaves_its_slot_to_a_tail_host(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 0.05)
    batch_id, parent, tail = await burst_hosts_running_a_parent(http, coordinator)
    await complete_built(http, cache, str(parent.attempt_token), "a")
    await child_ready(http, coordinator, batch_id)
    await asyncio.sleep(0.2)
    assert not tail.done()
    later = coordinator.clock() + timedelta(seconds=coordinator_module.TURNAROUND_SECONDS)
    coordinator.clock = lambda: later
    child = await asyncio.wait_for(tail, 10)
    assert child is not None and child.theory == "pkg:b"


async def burst_hosts_with_a_child_to_claim_ahead(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> list[str]:
    """A batch that loads ahead whose ``b`` waits on ``a``, which host-a's worker a0 runs. host-a's other worker a1
    was just seen, so host-a has a slot for a claim ahead below the line; host-b's worker b0 has no lease."""
    burst = ["high", "standard"]
    await submit(http, ["a", "b"], [("b", "a")], speculative_loading="4")
    for worker in ["a0", "a1"]:
        coordinator.report_worker("host-a", worker, burst, ahead=True)
    coordinator.report_worker("host-b", "b0", burst, ahead=True)
    parent = await coordinator.claim(burst, "a0", host_id="host-a")  # reads no claims ahead before ``a`` runs
    assert parent is not None and parent.theory == "pkg:a"
    return burst


async def test_a_burst_host_above_the_scale_in_line_claims_nothing_ahead_the_hosts_below_it_have_workers_for(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    """host-b's claim gets nothing, so its worker drops its task protection, and host-a's a1 takes ``b`` ahead."""
    burst = await burst_hosts_with_a_child_to_claim_ahead(http, coordinator)
    assert await coordinator.claim(burst, "b0", host_id="host-b", ahead=True) is None
    child = await coordinator.claim(burst, "a1", host_id="host-a", ahead=True)
    assert child is not None and child.theory == "pkg:b" and child.ahead_parents


async def test_no_ahead_wake_goes_to_a_burst_host_above_the_scale_in_line(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)  # only a wake ends the wait in time
    burst = await burst_hosts_with_a_child_to_claim_ahead(http, coordinator)
    tail = asyncio.create_task(coordinator.claim(burst, "b0", 30, host_id="host-b", ahead=True))
    await wait_until(lambda: bool(coordinator.claim_waiters) or tail.done())
    assert not tail.done()
    coordinator._wake_claim("standard", ahead=True)  # as a claim passes on an ahead wake, with the read current
    assert all(not w[2].done() for w in coordinator.claim_waiters) and len(coordinator.claim_waiters) == 1
    tail.cancel()
    with contextlib.suppress(asyncio.CancelledError):
        await tail


async def test_a_claim_woken_ahead_takes_nothing_ahead_once_the_line_moved_past_its_burst_host(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """While host-a's a1 stays away past TURNAROUND_SECONDS, the line for claims ahead takes in host-b, so the ahead
    wake a claim passes on goes to its waiting claim; a1 comes back before that claim runs, and the line leaves host-b
    again."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)  # only a wake ends the wait in time
    burst = await burst_hosts_with_a_child_to_claim_ahead(http, coordinator)
    tail = asyncio.create_task(coordinator.claim(burst, "b0", 0.5, host_id="host-b", ahead=True))
    await wait_until(lambda: bool(coordinator.claim_waiters) or tail.done())
    assert not tail.done()
    waiter = coordinator.claim_waiters[0]
    clock = coordinator.clock
    later = clock() + timedelta(seconds=coordinator_module.TURNAROUND_SECONDS + 1)
    coordinator.clock = lambda: later
    coordinator._wake_claim("standard", ahead=True)
    assert waiter[2].done()
    coordinator.clock = clock
    tried: list[list[str]] = []
    claim_ahead = coordinator._claim_ahead

    async def spy(read: Any, tiers: list[str], ctx: ClaimCtx, **kwargs: Any) -> Any:
        tried.append(tiers)
        return await claim_ahead(read, tiers, ctx, **kwargs)

    monkeypatch.setattr(coordinator, "_claim_ahead", spy)
    assert await asyncio.wait_for(tail, 10) is None
    assert tried == []  # the woken claim's own check, not the one at its lease, kept it from claiming ahead


@contextlib.asynccontextmanager
async def hold_batch_turn(
    coordinator: Coordinator, batch_id: UUID, monkeypatch: pytest.MonkeyPatch,
) -> AsyncIterator[asyncio.Event]:
    async with coordinator.batch_turns.enter(batch_id):
        with watch_batch_turn(coordinator, batch_id, monkeypatch) as waiting:
            yield waiting


async def test_a_claim_ahead_waiting_for_its_batchs_turn_takes_nothing_once_the_line_moved_past_its_burst_host(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """While host-a's a1 stays away past TURNAROUND_SECONDS, the line for claims ahead takes in host-b, whose claim
    waits for the batch's turn behind another claim; a1 comes back meanwhile, and the claim leases nothing."""
    burst = ["high", "standard"]
    batch_id = UUID(await submit(http, ["a", "b"], [("b", "a")], speculative_loading="4"))
    for worker in ["a0", "a1"]:
        coordinator.report_worker("host-a", worker, burst, ahead=True)
    coordinator.report_worker("host-b", "b0", burst, ahead=True)
    parent = await coordinator.claim(burst, "a0", host_id="host-a")
    assert parent is not None and parent.theory == "pkg:a"
    clock = coordinator.clock
    later = clock() + timedelta(seconds=coordinator_module.TURNAROUND_SECONDS + 1)
    coordinator.clock = lambda: later
    async with asyncio.TaskGroup() as claims:
        async with hold_batch_turn(coordinator, batch_id, monkeypatch) as waiting:
            tail = claims.create_task(coordinator.claim(burst, "b0", 0.5, host_id="host-b", ahead=True))
            await asyncio.wait_for(waiting.wait(), 5)
            assert not tail.done()
            coordinator.clock = clock
        assert await asyncio.wait_for(tail, 5) is None
    child = await coordinator.claim(burst, "a1", host_id="host-a", ahead=True)
    assert child is not None and child.theory == "pkg:b"


async def test_an_ahead_wake_for_a_change_since_the_last_read_goes_to_the_claim_whose_new_read_takes_in_its_host(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """host-b's claim waits while ``a`` is ready and no read has found claims ahead. Once a0 runs ``a``, ``b`` and
    ``c`` may be claimed ahead: more than host-a's free a1 takes, so a read that counts them takes in host-b. The ahead
    wake for that change goes to host-b's claim, which reads them and takes one, rather than to no claim as the
    outdated read's line would have it."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)  # only a wake ends the wait in time
    burst = ["high", "standard"]
    await submit(http, ["a", "b", "c"], [("b", "a"), ("c", "a")], speculative_loading="4")
    for worker in ["a0", "a1"]:
        coordinator.report_worker("host-a", worker, burst, ahead=True)
    coordinator.report_worker("host-b", "b0", burst, ahead=True)
    tail = asyncio.create_task(coordinator.claim(burst, "b0", 30, host_id="host-b", ahead=True))
    await wait_until(lambda: bool(coordinator.claim_waiters) or tail.done())
    assert not tail.done()
    parent = await coordinator.claim(burst, "a0", host_id="host-a")
    assert parent is not None and parent.theory == "pkg:a"
    coordinator._ahead_changed()
    child = await asyncio.wait_for(tail, 5)
    assert child is not None and child.ahead_parents


@pytest.mark.parametrize(
    ("short_host", "wait"),
    [
        pytest.param("host-a", 0, id="earlier-host-cannot-claim-ahead"),
        pytest.param("host-b", 0.5, id="claiming-host-keeps-slot"),
    ],
)
async def test_a_memory_short_burst_host_keeps_slots_only_for_its_ahead_workers(
    http: httpx.AsyncClient, coordinator: Coordinator, short_host: str, wait: float,
) -> None:
    burst = ["high", "standard"]
    await submit(http, ["a", "b"], [("b", "a")], speculative_loading="4")
    hosts = [("host-0", ["p0", "p1"], False)]
    if short_host == "host-a":
        hosts.append(("host-a", ["a0", "a1"], False))
    hosts.append(("host-b", ["b0"], True))
    for host, workers, ahead in hosts:
        for worker in workers:
            coordinator.report_worker(host, worker, burst, ahead=ahead)
    coordinator.report_host(make_host_report(short_host, mem_available=2 << 30, reserved=50 << 30, memory_short=True))
    parent = await coordinator.claim(burst, "p0", host_id="host-0")
    assert parent is not None and parent.theory == "pkg:a"
    child = await coordinator.claim(burst, "b0", wait, host_id="host-b", ahead=True)
    assert child is not None and child.theory == "pkg:b" and child.ahead_parents


async def test_the_line_for_claims_ahead_keeps_no_slot_of_idle_warm_workers(coordinator: Coordinator) -> None:
    """Warm workers never claim ahead: counting their 7 idle slots, the standard line stops at full host-1, but the
    line for claims ahead takes in host-2, whose workers can."""
    burst = ["high", "standard"]
    coordinator.settings.warm_workers = 7
    for i in range(7):
        coordinator.report_worker("warm", f"warm-w{i}", ["standard"])
    for host, leases in [("host-1", 32), ("host-2", 3)]:
        for i in range(32):
            coordinator.report_worker(host, f"{host}-w{i}", burst, ahead=True)
        for i in range(leases):
            coordinator.hosts.leases[uuid4()] = HostLease(host, f"{host}-w{i}", burst)

    assert "host-2" not in coordinator._kept_hosts(1)
    assert coordinator._kept_hosts(1, ahead=True) == {"host-1", "host-2"}
    assert not coordinator._above_line(coordinator._waiter_rank(burst, "host-2", 1), "standard", ahead=True)


def report_burst_hosts(coordinator: Coordinator, hosts: dict[str, tuple[int, int, int]]) -> None:
    """Report burst hosts by id: their rank, workers and leases."""
    burst = ["high", "standard"]
    for host, (rank, workers, leases) in hosts.items():
        coordinator.report_host(make_host_report(host, leases=leases, rank=rank))
        for i in range(workers):
            coordinator.report_worker(host, f"{host}-w{i}", burst, ahead=True)
        for i in range(leases):
            coordinator.hosts.leases[uuid4()] = HostLease(host, f"{host}-w{i}", burst)


async def test_on_demand_burst_hosts_past_the_fullest_rank_behind_spot(coordinator: Coordinator) -> None:
    """On-Demand burst hosts (rank 0) beyond the one the fleet keeps On-Demand took workers Spot (rank 1) had no
    hosts for: claims fill the fullest On-Demand host, then Spot, then the others, fullest first."""
    burst = ["high", "standard"]
    report_burst_hosts(
        coordinator, {"od-c": (0, 2, 0), "od-b": (0, 6, 0), "od-a": (0, 8, 0), "spot": (1, 3, 0)}
    )
    ranks = sorted(["od-a", "od-b", "od-c", "spot"], key=lambda h: coordinator._waiter_rank(burst, h, int(h == "spot")))
    assert ranks == ["od-a", "spot", "od-b", "od-c"]
    coordinator.settings.on_demand_burst_hosts = 2
    ranks = sorted(["od-a", "od-b", "od-c", "spot"], key=lambda h: coordinator._waiter_rank(burst, h, int(h == "spot")))
    assert ranks == ["od-a", "od-b", "spot", "od-c"]
    # Standard work still packs onto the hosts by their own rank.
    assert coordinator._waiter_rank(["standard"], "od-c", 0).host_rank == 0


async def test_a_claim_that_finds_nothing_tells_a_burst_worker_whether_its_host_fills_after_spot(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    """od-b is an On-Demand host beyond the one the fleet keeps, so its burst workers exit at once when idle; those of
    od-a and of Spot wait out their idle time, as do od-b's workers that claim standard work first."""
    report_burst_hosts(coordinator, {"od-a": (0, 8, 0), "od-b": (0, 2, 0), "spot": (1, 3, 0)})
    spilled = {}
    for host, rank, tier in [("od-a", 0, "high"), ("od-b", 0, "high"), ("spot", 1, "high"), ("od-b", 0, "standard")]:
        also = ["standard"] if tier == "high" else ["high"]  # od-b still ranks 2 with a worker taking both
        body = {"tier": tier, "also_claim": also, "worker": f"{host}-{tier}", "host": {"id": host, "rank": rank}}
        response = await post_claim(http, body)
        assert response.status_code == 204, response.text
        spilled[host, tier] = response.headers.get("Holbuild-Spilled")
    assert coordinator.spilled("od-b")
    assert spilled == {("od-a", "high"): None, ("od-b", "high"): "1", ("spot", "high"): None, ("od-b", "standard"): None}


async def test_a_claim_that_finds_nothing_counts_its_worker_free_until_it_claims_again(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    """The wait outlasts TURNAROUND_SECONDS: seen only as the claim came, the idle worker would leave no slot on the
    scale-in line between its claims, from the end of its wait (as the end of the claim ends unheld leases) on."""
    now = coordinator.clock()
    coordinator.clock = lambda: now
    body = {"tier": "high", "also_claim": ["standard"], "worker": "w", "wait_s": 1, "host": {"id": "spot", "rank": 1}}
    seen_at_release: list[datetime] = []
    release_unheld = coordinator.release_unheld

    async def releasing(*args: Any) -> None:
        seen_at_release.append(coordinator.hosts.workers["spot"]["w"].at)
        await release_unheld(*args)

    coordinator.release_unheld = releasing  # type: ignore[method-assign]
    waiting = asyncio.create_task(post_claim(http, body))
    await wait_until(lambda: bool(coordinator.claim_waiters), timeout=5)
    now += timedelta(seconds=coordinator_module.TURNAROUND_SECONDS + 10)
    assert (await waiting).status_code == 204
    assert seen_at_release == [now] and coordinator.hosts.workers["spot"]["w"].at == now


async def test_a_claim_that_finds_nothing_after_its_worker_gave_up_on_it_keeps_the_workers_new_lease(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    """The worker stopped waiting for this claim and its next one took a lease, which stays noted for its host."""
    body = {"tier": "high", "also_claim": ["standard"], "worker": "w", "wait_s": 1, "host": {"id": "spot", "rank": 1}}
    waiting = asyncio.create_task(post_claim(http, body))
    await wait_until(lambda: bool(coordinator.claim_waiters), timeout=5)
    token = uuid4()
    coordinator.hosts.leases[token] = HostLease("spot", "w", ["high", "standard"])
    assert (await waiting).status_code == 204
    assert token in coordinator.hosts.leases


async def test_a_burst_host_with_no_report_takes_no_on_demand_hosts_rank(coordinator: Coordinator) -> None:
    """A host whose telemetry fails sends only its id and rank, which isn't stored: a full Spot host like that
    doesn't take the On-Demand host's rank 0 from the fullest On-Demand host, nor push it behind Spot."""
    burst = ["high", "standard"]
    report_burst_hosts(coordinator, {"od-a": (0, 3, 0), "od-b": (0, 2, 0)})
    for i in range(8):
        coordinator.report_worker("spot", f"spot-w{i}", burst, ahead=True)
    assert coordinator._waiter_rank(burst, "od-a", 0).host_rank == 0
    assert coordinator._waiter_rank(burst, "od-b", 0).host_rank == 2
    assert coordinator._waiter_rank(burst, "spot", 1).host_rank == 1


async def test_idle_spot_workers_take_the_work_of_a_spilled_on_demand_host_which_lies_beyond_the_line(
    coordinator: Coordinator,
) -> None:
    """Spot is back with 4 idle workers. The 3 builds the spilled On-Demand host od-b runs, and one more, fit on
    them, so od-b lies beyond the scale-in line and empties, while the fullest On-Demand host keeps its rank."""
    burst = ["high", "standard"]
    report_burst_hosts(coordinator, {"od-a": (0, 8, 8), "od-b": (0, 6, 3), "spot": (1, 8, 4)})
    assert coordinator._kept_hosts(1) == {"od-a", "spot"}
    assert coordinator._above_line(coordinator._waiter_rank(burst, "od-b", 0), "standard")
    assert not coordinator._above_line(coordinator._waiter_rank(burst, "spot", 1), "standard")


async def test_the_line_for_claims_ahead_takes_in_a_burst_host_for_the_actions_it_could_claim_ahead(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    """``b``, ``c`` and ``d`` wait on ``a``, which host-a's a0 runs: host-a's free a1 can take one of them, so the
    line for claims ahead takes in host-b for the others, which its claim's read of claims ahead finds."""
    burst = ["high", "standard"]
    await submit(http, ["a", "b", "c", "d"], [("b", "a"), ("c", "a"), ("d", "a")], speculative_loading="4")
    for worker in ["a0", "a1"]:
        coordinator.report_worker("host-a", worker, burst, ahead=True)
    coordinator.report_worker("host-b", "b0", burst, ahead=True)
    parent = await coordinator.claim(burst, "a0", host_id="host-a")
    assert parent is not None and parent.theory == "pkg:a"
    child = await coordinator.claim(burst, "b0", host_id="host-b", ahead=True)
    assert child is not None and child.ahead_parents
    assert coordinator._ahead_ready("standard") == 2


async def test_a_kept_hosts_worker_that_does_not_come_back_leaves_its_slot_to_a_tail_hosts_claim_ahead(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """host-a's a1 stays away past TURNAROUND_SECONDS, so host-a has no slot left for ``b``, and burst host-b's
    claim, now below the line for claims ahead, takes it at its recheck."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 0.05)
    burst = await burst_hosts_with_a_child_to_claim_ahead(http, coordinator)
    tail = asyncio.create_task(coordinator.claim(burst, "b0", 30, host_id="host-b", ahead=True))
    await wait_until(lambda: bool(coordinator.claim_waiters) or tail.done())
    assert not tail.done()
    later = coordinator.clock() + timedelta(seconds=coordinator_module.TURNAROUND_SECONDS + 1)
    coordinator.clock = lambda: later
    child = await asyncio.wait_for(tail, 10)
    assert child is not None and child.theory == "pkg:b"


async def test_a_lease_while_the_ready_builds_are_counted_still_counts_off_them(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    await submit(http, ["a", "b"])
    counts = coordinator._counts

    async def leasing_meanwhile(*args: Any) -> Any:
        read = await counts(*args)
        assert await coordinator.claim(["standard"], "w", host_id="host-a") is not None
        return read

    monkeypatch.setattr(coordinator, "_counts", leasing_meanwhile)
    await coordinator.queue()
    assert coordinator.claimable["standard"] == 1


@pytest.mark.parametrize("hosts", [["host-a", "host-b", "host-c"], ["host-a"] * 3], ids=["deferring", "one-host"])
async def test_each_claim_that_leases_a_build_wakes_the_next_waiting_claim_while_builds_remain(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, hosts: list[str]
) -> None:
    """Claims from host-b and host-c defer to the one from host-a; those from one host defer to none."""
    claims: list[asyncio.Task[Claim | None]] = []
    wakes: list[asyncio.Future[Any]] = []

    async def hold_rechecks(wake: asyncio.Future[Any], timeout: float) -> Any:
        if asyncio.current_task() not in claims:
            return await asyncio.wait_for(wake, timeout)
        wakes.append(wake)
        return await wake

    monkeypatch.setattr(coordinator_module, "asyncio", SimpleNamespace(**{**vars(asyncio), "wait_for": hold_rechecks}))
    try:
        for i, host in enumerate(hosts):
            claims.append(asyncio.create_task(coordinator.claim(["standard"], f"{host}-w{i}", 30, host_id=host)))
            await wait_until(lambda: len(wakes) == len(claims), timeout=5)

        # Simulate another coordinator making work ready without notifying these waiters.
        with monkeypatch.context() as patch:
            patch.setattr(coordinator, "_wake_claim", lambda *args, **kwargs: None)
            await submit(http, ["a", "b", "c"])

        # Expire only the first shielded wait, leaving the other workers to receive real lease wakes.
        wakes[0].set_exception(TimeoutError())
        assert await asyncio.wait_for(claims[0], 5) is not None
        async with asyncio.timeout(5):
            for waiting in claims[1:]:
                assert await waiting is not None
    finally:
        for claim in claims:
            claim.cancel()
        await asyncio.gather(*claims, return_exceptions=True)


async def test_burst_can_claim_high_while_warm_waits_for_standard(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    await submit(http, ["a", "b"])
    async with coordinator.engine.begin() as conn:
        await conn.execute(sa.text("UPDATE actions SET tier = 'high' WHERE theory = 'pkg:b'"))
    wake = asyncio.get_running_loop().create_future()
    coordinator.claim_waiters.append(ClaimWaiter(["standard"], _claim_rank(["standard"], "warm"), wake, False))
    claimed = await coordinator.claim(["high", "standard"], "burst", host_id="host-a")
    assert claimed is not None and claimed.theory == "pkg:b"
    assert not wake.done()


async def test_explicitly_woken_claim_is_not_blocked_by_a_new_better_waiter(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    await submit(http, ["a"])
    claim_once = coordinator._claim
    attempts = 0

    async def missed(tiers: list[str], ctx: ClaimCtx, *rest: Any) -> Any:
        nonlocal attempts
        attempts += 1
        return (None, None) if attempts == 1 else await claim_once(tiers, ctx, *rest)

    monkeypatch.setattr(coordinator, "_claim", missed)
    waiting = asyncio.create_task(coordinator.claim(["standard"], "tail", 10, host_id="host-b"))
    try:
        async with asyncio.timeout(5):
            while not coordinator.claim_waiters:
                await asyncio.sleep(0)
        coordinator._wake_claim("standard")
        # A new better waiter must not block the explicit wake before the tail host resumes.
        wake = asyncio.get_running_loop().create_future()
        coordinator.claim_waiters.append(ClaimWaiter(["standard"], _claim_rank(["standard"], "host-a"), wake, False))
        claimed = await asyncio.wait_for(waiting, 5)
        assert claimed is not None and claimed.theory == "pkg:a"
    finally:
        waiting.cancel()
        await asyncio.gather(waiting, return_exceptions=True)


async def test_a_waiting_claim_whose_worker_left_leases_nothing(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    async def gone() -> bool:
        return True

    waiting = asyncio.create_task(coordinator.claim(["standard"], "w1", 30, gone))
    await asyncio.sleep(0.5)
    batch_id = await submit(http, ["a"])
    assert await asyncio.wait_for(waiting, 10) is None
    assert await states(http, batch_id) == {"a": "ready"}


async def test_a_disconnected_ahead_claim_after_candidates_read_leases_nothing(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    batch_id = await submit(http, ["a", "b"], [("b", "a")], speculative_loading="1")
    parent = await coordinator.claim(["standard"], "parent")
    assert parent is not None and parent.theory == "pkg:a"

    reading = asyncio.Event()
    disconnected = False
    ahead_candidates = coordinator._ahead_candidates

    async def queued(host: str | None = None, *, for_ordering: bool = False) -> models.AheadRead | None:
        reading.set()
        return await ahead_candidates(host, for_ordering=for_ordering)

    async def gone() -> bool:
        return disconnected

    def unexpected_claim(*args: Any, **kwargs: Any) -> None:
        pytest.fail("disconnected claim continued after reading ahead candidates")

    monkeypatch.setattr(coordinator, "_ahead_candidates", queued)
    monkeypatch.setattr(coordinator, "_claim", unexpected_claim)
    monkeypatch.setattr(coordinator, "_claim_ahead", unexpected_claim)
    async with asyncio.TaskGroup() as claims:
        async with coordinator.ahead_lock:
            waiting = claims.create_task(coordinator.claim(["standard"], "w", 30, gone, ahead=True))
            await asyncio.wait_for(reading.wait(), 5)
            disconnected = True
        assert await asyncio.wait_for(waiting, 5) is None
    assert await states(http, batch_id) == {"a": "running", "b": "waiting"}


@pytest.mark.parametrize("ready_build", [False, True])
async def test_a_disconnected_claim_after_its_ahead_turn_leases_nothing(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, ready_build: bool
) -> None:
    batch_id = UUID(await submit(http, ["a", "b"], [("b", "a")], speculative_loading="1", priority="1"))
    parent = await coordinator.claim(["standard"], "parent")
    assert parent is not None and parent.theory == "pkg:a"
    if ready_build:
        # The claim tries the higher-priority load-ahead action before this ready build.
        ready_batch = await submit(http, ["c"])

    disconnected = False

    async def gone() -> bool:
        return disconnected

    def unexpected_lease(*args: Any, **kwargs: Any) -> None:
        pytest.fail("disconnected claim tried to lease an action")

    monkeypatch.setattr(coordinator, "_lease", unexpected_lease)
    async with asyncio.TaskGroup() as claims:
        async with hold_batch_turn(coordinator, batch_id, monkeypatch) as queued:
            waiting = claims.create_task(coordinator.claim(["standard"], "w", 30, gone, ahead=True))
            await asyncio.wait_for(queued.wait(), 5)
            assert not waiting.done()
            disconnected = True
        assert await asyncio.wait_for(waiting, 5) is None
    assert await states(http, str(batch_id)) == {"a": "running", "b": "waiting"}
    if ready_build:
        assert await states(http, ready_batch) == {"c": "ready"}


async def test_a_disconnected_claim_after_the_ahead_batch_lock_leases_nothing(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    batch_id = UUID(await submit(http, ["a", "b"], [("b", "a")], speculative_loading="1", priority="1"))
    parent = await coordinator.claim(["standard"], "parent")
    assert parent is not None and parent.theory == "pkg:a"
    ready_batch = await submit(http, ["c"])

    acquiring = asyncio.Event()
    disconnected = False

    async def gone() -> bool:
        return disconnected

    def before_execute(_conn: sa.Connection, statement: sa.Executable, *_args: None) -> None:
        if statement is sql.LOCK_AHEAD_BATCH:
            acquiring.set()

    def unexpected_lease(*args: Any, **kwargs: Any) -> None:
        pytest.fail("disconnected batch lock waiter tried to lease an action")

    monkeypatch.setattr(coordinator, "_lease", unexpected_lease)
    engine = coordinator.engine.sync_engine
    async with asyncio.TaskGroup() as claims, contextlib.AsyncExitStack() as listener:
        async with coordinator.engine.begin() as blocker:
            await blocker.execute(sa.text("SELECT id FROM batches WHERE id = :id FOR NO KEY UPDATE"), {"id": batch_id})
            listener.enter_context(sql_listener(engine, "before_execute", before_execute))
            waiting = claims.create_task(coordinator.claim(["standard"], "w", 30, gone, ahead=True))
            await asyncio.wait_for(acquiring.wait(), 5)
            assert not waiting.done()
            disconnected = True
        assert await asyncio.wait_for(waiting, 5) is None
    assert await states(http, str(batch_id)) == {"a": "running", "b": "waiting"}
    assert await states(http, ready_batch) == {"c": "ready"}


async def test_a_waiting_claim_finds_an_action_another_coordinator_process_made_ready(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 0.2)
    other = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    waiting = asyncio.create_task(other.claim(["standard"], "w1", 30))
    await asyncio.sleep(0.5)
    await submit(http, ["a"])
    claimed = await asyncio.wait_for(waiting, 10)
    assert claimed is not None and claimed.theory == "pkg:a"


async def test_a_waiting_claim_ends_empty_after_its_wait(http: httpx.AsyncClient) -> None:
    body = {"tier": "standard", "worker": "w1", "wait_s": 0.3}
    response = await post_claim(http, body)
    assert response.status_code == 204
    body["wait_s"] = 51
    assert (await http.post("/v1/work/claim", json=body, headers=WORKER)).status_code == 422


@pytest.mark.parametrize("classes", [["build"], ["build", "run"], ["run"]])
async def test_a_claim_reads_no_finished_actions(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: Any, classes: list[str]
) -> None:
    """A claim reads the same few pages however many finished actions running and retained batches hold, and
    however many ready actions a batch holds, so claims stay cheap on a busy fleet."""
    await submit(http, ["a"])

    async def pages_read() -> int:
        """Pages read ranking the candidates and locking the first one's first ready action."""
        params = {"tiers": ["standard"], "classes": classes, "run_slots": 30}

        async with remote_exec_engine.begin() as connection:
            await connection.execute(sa.text("ANALYZE"))
            ranked = (await explain(connection, sql.CLAIM_CANDIDATES, params, buffers=True)).plan
            pages = ranked.hit_blocks + ranked.read_blocks
            first = (await connection.execute(sql.CLAIM_CANDIDATES, params)).first()
            if first is not None:
                locked = (await explain(
                    connection, sql.CLAIM_ACTION,
                    {"batch_id": first.batch_id, "class": first.action_class, "tier": first.tier, "taken": []},
                    buffers=True,
                )).plan
                pages += locked.hit_blocks + locked.read_blocks
            await connection.rollback()
        return pages

    before = await pages_read()
    async with remote_exec_engine.begin() as connection:
        # A running batch's finished actions, and a retained batch's.
        await connection.execute(
            sa.text("INSERT INTO batches (id, state, profile) VALUES (:id, 'done', 'default')"), {"id": uuid4()}
        )
        await connection.execute(
            sa.text(
                "INSERT INTO actions (batch_id, input_key, ac_key, spec_sha256, theory, remaining_deps, state, tier, "
                "last_claimed_at) "
                "SELECT b.id, b.state || g, 'ac', 's', 'pkg:t' || g, 0, 'done', 'standard', now() "
                "FROM batches b, generate_series(1, 20000) g"
            )
        )
        # Many more ready actions of the running batch, of every class.
        await connection.execute(
            sa.text(
                "INSERT INTO actions (batch_id, input_key, ac_key, spec_sha256, theory, remaining_deps, state, tier, "
                "class) "
                "SELECT b.id, 'ready' || g, 'ac', 's', 'pkg:r' || g, 0, 'ready', 'standard', "
                "CASE WHEN g % 2 = 0 THEN 'build' ELSE 'run' END "
                "FROM batches b, generate_series(1, 20000) g WHERE b.state = 'running'"
            )
        )
    assert await pages_read() < before + 20
    assert (await claim(http))["theory"] == "pkg:a"


async def test_the_finished_check_reads_no_finished_actions(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: Any
) -> None:
    """The check after each completion that its batch has nothing unfinished left reads the same few pages however
    many actions the batch finished, wherever its last unfinished action lies, and however many unfinished actions
    other batches hold."""
    batch_id = await submit(http, ["a"])
    other = await submit(http, ["b"])

    async def pages_read() -> int:
        async with remote_exec_engine.begin() as connection:
            await connection.execute(sa.text("ANALYZE"))
            plan = await connection.scalar(
                sa.text(f"EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) {sql.FINISH_IF_DONE.text}"),
                {"id": batch_id},
            )
            await connection.rollback()
        return plan[0]["Plan"]["Shared Hit Blocks"] + plan[0]["Plan"]["Shared Read Blocks"]

    before = await pages_read()
    async with remote_exec_engine.begin() as connection:
        await connection.execute(
            sa.text(
                "INSERT INTO actions (batch_id, input_key, ac_key, spec_sha256, theory, remaining_deps, state, tier) "
                "SELECT :id, '00000000' || g, 'ac', 's', 'pkg:d' || g, 0, 'done', 'standard' "
                "FROM generate_series(1, 20000) g"
            ),
            {"id": batch_id},
        )
        await connection.execute(
            sa.text(
                "INSERT INTO actions (batch_id, input_key, ac_key, spec_sha256, theory, remaining_deps, state, tier) "
                "SELECT :id, 'waiting' || g, 'ac', 's', 'pkg:w' || g, 1, 'waiting', 'standard' "
                "FROM generate_series(1, 20000) g"
            ),
            {"id": other},
        )
    async with remote_exec_engine.begin() as connection:
        # Its one unfinished action now last in every order: the newest row, written last, with the greatest key.
        await connection.execute(
            sa.text("UPDATE actions SET state = 'done' WHERE batch_id = :id AND theory = 'pkg:a'"), {"id": batch_id}
        )
        await connection.execute(
            sa.text(
                "INSERT INTO actions (batch_id, input_key, ac_key, spec_sha256, theory, remaining_deps, state, tier) "
                "VALUES (:id, 'zzzzzzzz', 'ac', 's', 'pkg:z', 0, 'ready', 'standard')"
            ),
            {"id": batch_id},
        )
    assert await pages_read() < before + 20


async def waiting_on_locks(engine: Any, count: int) -> None:
    """Wait until ``count`` sessions of the test database wait for a lock."""
    async with asyncio.timeout(5), engine.connect() as observer:
        # Each read in its own transaction: a transaction sees the sessions as they were when it first read them.
        while await observer.scalar(sa.text(
            "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'"
        )) < count:
            await observer.rollback()
            await asyncio.sleep(0.01)


async def test_a_build_finishes_while_another_result_holds_its_batch_and_a_cancel_waits_for_them(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, remote_exec_engine: Any
) -> None:
    batch_id = await submit(http, ["a", "b"])
    tokens = await claim_all(http, 2)
    cache.keys.add(ac_key("a"))
    async with remote_exec_engine.connect() as holder:
        # What another build's result holds while it is applied.
        await holder.execute(sa.text("SELECT 1 FROM batches WHERE id = :id FOR SHARE"), {"id": UUID(batch_id)})
        response = await asyncio.wait_for(complete(http, tokens["a"], result("a", "built")), 5)
        assert response.status_code == 200
        cancel = asyncio.create_task(coordinator.cancel(UUID(batch_id)))
        await waiting_on_locks(remote_exec_engine, 1)
        assert not cancel.done()
        await holder.rollback()
    assert await asyncio.wait_for(cancel, 5) == "cancelled"
    assert await states(http, batch_id) == {"a": "done", "b": "cancelled"}


async def test_parents_of_one_child_finishing_at_once_both_count_for_it(
    http: httpx.AsyncClient, cache: FakeCache, remote_exec_engine: Any
) -> None:
    batch_id = await submit(http, ["p", "q", "c"], [("c", "p"), ("c", "q")])
    tokens = await claim_all(http, 2)
    cache.keys.update({ac_key("p"), ac_key("q")})
    async with remote_exec_engine.connect() as holder:
        # Both results wait for the child at once, then go on together.
        await holder.execute(
            sa.text("SELECT 1 FROM actions WHERE batch_id = :id AND input_key = :key FOR UPDATE"),
            {"id": UUID(batch_id), "key": input_key("c")},
        )
        completions = [
            asyncio.create_task(complete(http, tokens[name], result(name, "built"))) for name in ("p", "q")
        ]
        await waiting_on_locks(remote_exec_engine, 2)
        await holder.rollback()
    assert [r.status_code for r in await asyncio.wait_for(asyncio.gather(*completions), 5)] == [200, 200]
    assert await states(http, batch_id) == {"p": "done", "q": "done", "c": "ready"}
    await build(http, cache, "c")
    assert (await batch(http, batch_id))["state"] == "done"


async def test_a_parent_and_its_child_claimed_ahead_finishing_at_once_do_not_deadlock(
    http: httpx.AsyncClient, cache: FakeCache, remote_exec_engine: Any
) -> None:
    # p's results write x and c, x's write c: each takes them in one order.
    batch_id = await submit(http, ["p", "x", "c"], [("x", "p"), ("c", "x"), ("c", "p")], speculative_loading="4")
    p = await claim_named(http, "p")
    body = {"tier": "standard", "worker": f"w-{uuid4().hex[:8]}", "ahead": True}
    claimed = (await post_claim(http, body)).json()
    assert claimed["theory"] == "pkg:x"
    cache.keys.update({ac_key("p"), ac_key("x")})
    async with remote_exec_engine.connect() as holder:
        await holder.execute(
            sa.text("SELECT 1 FROM actions WHERE batch_id = :id AND input_key = :key FOR UPDATE"),
            {"id": UUID(batch_id), "key": input_key("c")},
        )
        completions = [
            asyncio.create_task(complete(http, p, result("p", "built"))),
            asyncio.create_task(complete(http, claimed["attempt_token"], result("x", "built"))),
        ]
        await waiting_on_locks(remote_exec_engine, 2)
        await holder.rollback()
    assert [r.status_code for r in await asyncio.wait_for(asyncio.gather(*completions), 5)] == [200, 200]
    assert await states(http, batch_id) == {"p": "done", "x": "done", "c": "ready"}


async def test_builds_finishing_at_once_with_a_cancel_neither_deadlock_nor_outlive_it(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    roots = [f"r{i}" for i in range(10)]
    batch_id = await submit(http, [*roots, "c"], [("c", root) for root in roots])
    tokens = await claim_all(http, len(roots))
    cache.keys.update(ac_key(root) for root in roots)
    *responses, cancelled = await asyncio.wait_for(
        asyncio.gather(
            *(complete(http, tokens[root], result(root, "built")) for root in roots),
            coordinator.cancel(UUID(batch_id)),
        ),
        10,
    )
    assert [r.status_code for r in responses] == [200] * len(roots) and cancelled == "cancelled"
    final = await states(http, batch_id)
    assert final["c"] == "cancelled" and {final[root] for root in roots} <= {"done", "cancelled"}
    assert (await batch(http, batch_id))["state"] == "cancelled"


async def test_the_last_builds_of_a_batch_finishing_at_once_end_it(http: httpx.AsyncClient, cache: FakeCache) -> None:
    names = [f"r{i}" for i in range(10)]
    batch_id = await submit(http, names)
    tokens = await claim_all(http, len(names))
    cache.keys.update(ac_key(name) for name in names)
    responses = await asyncio.wait_for(
        asyncio.gather(*(complete(http, tokens[name], result(name, "built")) for name in names)), 10
    )
    assert [r.status_code for r in responses] == [200] * len(names)
    assert (await batch(http, batch_id))["state"] == "done"


async def test_an_ordinary_completion_with_a_peak_uses_at_most_three_checkouts(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    await submit(http, ["a", "b"])
    token = await claim_named(http, "a")
    cache.keys.add(ac_key("a"))
    request = asyncio.current_task()
    checkouts = 0

    def count_checkout(*_args: object) -> None:
        nonlocal checkouts
        if asyncio.current_task() is request:
            checkouts += 1

    with sql_listener(coordinator.engine.sync_engine, "checkout", count_checkout):
        response = await complete(http, token, result("a", "built", peak_rss_mb="4000"))
    assert response.status_code == 200, response.text
    assert 0 < checkouts <= 3


async def test_the_last_completion_ends_its_batch_even_if_reading_peers_fails(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    batch_id = await submit(http, ["a"])
    token = await claim_named(http, "a")
    cache.keys.add(ac_key("a"))

    with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", fail_peer_read):
        assert (await complete(http, token, result("a", "built"))).status_code == 503
    assert (await batch(http, batch_id))["state"] == "done"


def fail_peer_read(
    _conn: sa.Connection, _cursor: sa.engine.interfaces.DBAPICursor, _statement: str,
    _params: tuple[str, ...], context: sa.engine.ExecutionContext, _executemany: bool,
) -> None:
    if context.compiled is not None and context.compiled.statement is sql.PEERS:
        raise sa.exc.TimeoutError("reading peer actions")


async def test_fail_fast_wakes_revoked_builds_peers_even_if_reading_result_peers_fails(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", math.inf)
    coordinator.report_worker("home", "check", ["standard"], kind="check", host_workers=1)
    await submit(http, ["a", "b"], fail_fast="true")
    tokens = await claim_all(http, 2)
    peer_id = UUID(await submit(http, ["b"]))

    async with asyncio.timeout(5), asyncio.TaskGroup() as tasks:
        waiting = tasks.create_task(coordinator.claim(["standard"], "waiting", 30))
        await wait_until(lambda: bool(coordinator.claim_waiters))
        with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", fail_peer_read):
            assert (await complete(http, tokens["a"], result("a", "failed", "proof"))).status_code == 503
        lease = await waiting
        assert lease is not None and lease.batch_id == peer_id and lease.theory == "pkg:b"


async def test_a_batch_left_running_with_nothing_unfinished_is_ended_by_the_sweep(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: Any
) -> None:
    # As a build's result leaves it when the coordinator stops before ending its batch.
    batch_id = await submit(http, ["a"])
    async with remote_exec_engine.begin() as connection:
        await connection.execute(sa.text("UPDATE actions SET state = 'done' WHERE batch_id = :id"), {"id": UUID(batch_id)})
    assert (await batch(http, batch_id))["state"] == "running"

    await coordinator.sweep()

    assert (await batch(http, batch_id))["state"] == "done"


async def test_a_batch_whose_last_build_committed_past_its_deadline_is_done_not_overdue(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: Any
) -> None:
    batch_id = await submit(http, ["a"])
    async with remote_exec_engine.begin() as connection:
        await connection.execute(sa.text("UPDATE actions SET state = 'done' WHERE batch_id = :id"), {"id": UUID(batch_id)})
        await connection.execute(
            sa.text("UPDATE batches SET created_at = now() - interval '13 hours' WHERE id = :id"), {"id": UUID(batch_id)}
        )

    await coordinator.sweep()

    status = await batch(http, batch_id)
    assert (status["state"], status["failure"]) == ("done", None)


async def test_a_peak_below_the_hint_writes_nothing(
    http: httpx.AsyncClient, cache: FakeCache, remote_exec_engine: Any
) -> None:
    async with remote_exec_engine.begin() as connection:
        await connection.execute(sa.text(
            "INSERT INTO peak_hints (package, theory, profile, peak_rss_mb, updated_at) "
            "VALUES ('pkg', 'a', 'default', 500, now() - interval '2 days')"
        ))
    await submit(http, ["a"])
    async with remote_exec_engine.begin() as connection:
        await connection.execute(sa.text("UPDATE peak_hints SET updated_at = now() - interval '2 days'"))
    await build(http, cache, "a")  # peak 100
    async with remote_exec_engine.connect() as connection:
        hint = (await connection.execute(sa.text(
            "SELECT peak_rss_mb, updated_at < now() - interval '1 day' FROM peak_hints"
        ))).one()
    assert tuple(hint) == (500, True)


async def test_releasing_reads_each_selected_actions_edges_by_key(
    coordinator: Coordinator, remote_exec_engine: Any
) -> None:
    old, new = uuid4(), uuid4()
    width, layers, parents = 10, 20, 5

    async with remote_exec_engine.begin() as connection:  # autovacuum can't see this transaction
        await connection.execute(sa.text("SET LOCAL statement_timeout = '10s'"))  # the old plans run for minutes
        await seed_layered_batch(connection, old, width=width, layers=layers, parents=parents)
        await connection.execute(sa.text("ANALYZE"))
        await seed_layered_batch(connection, new, width=width, layers=layers, parents=parents)
        roots = [f"k{i}" for i in range(width)]
        await connection.execute(
            sa.text("UPDATE actions SET state = 'done' WHERE batch_id = :id AND input_key = ANY(:keys)"),
            {"id": new, "keys": roots},
        )
        for query, parameters in [
            (sql.REFRESH_CHILDREN, {"batch_id": new, "keys": roots}),
            (sql.RELEASABLE_BATCH, {"batch_id": new}),
        ]:
            plan = await connection.scalar(sa.text(f"EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) {query.text}"), parameters)
            pages = plan[0]["Plan"]["Shared Hit Blocks"] + plan[0]["Plan"]["Shared Read Blocks"]
            assert pages < 50 * width, query.text
        releasable = await connection.execute(sql.RELEASABLE_BATCH, {"batch_id": new})
        children = {f"k{i}": parents for i in range(width, 2 * width)}
        assert {row.input_key: len(row.parents) for row in releasable} == children
        await connection.rollback()


async def test_a_release_pass_over_many_batches_holds_few_transactions_at_once(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, remote_exec_engine: Any,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """A pass over every batch writes each batch's releases in its own transaction, but holds at most
    RELEASE_TRANSACTIONS of them at once, so the pass doesn't take every pooled connection."""
    monkeypatch.setattr(coordinator_module, "RELEASE_TRANSACTIONS", 2)
    batch_ids = [await submit(http, ["a", "b"], [("b", "a")]) for _ in range(12)]
    cache.keys.add(ac_key("a"))
    async with remote_exec_engine.begin() as connection:  # every a built, so every b is releasable
        await connection.execute(sa.text("UPDATE actions SET state = 'done' WHERE theory = 'pkg:a'"))
        await connection.execute(sa.text("UPDATE actions SET remaining_deps = 0 WHERE theory = 'pkg:b'"))
    open_now = peak = 0
    lock_batch = coordinator._lock_batch

    async def counted(conn: Any, batch_id: UUID) -> str | None:
        nonlocal open_now, peak
        open_now += 1
        peak = max(peak, open_now)
        try:
            await asyncio.sleep(0.01)
            return await lock_batch(conn, batch_id)
        finally:
            open_now -= 1

    monkeypatch.setattr(coordinator, "_lock_batch", counted)
    await coordinator.release()

    assert peak == 2
    for batch_id in batch_ids:
        assert (await states(http, batch_id))["b"] == "ready"


async def test_memory_failure_moves_to_the_high_tier_and_retries_up_to_max_attempts(
    http: httpx.AsyncClient, cache: FakeCache
) -> None:
    batch_id = await submit(http, ["a"])
    token = await claim_named(http, "a")
    assert (await complete(http, token, result("a", "failed", "memory"))).status_code == 200

    assert await claim(http, "standard") is None
    token = await claim_named(http, "a", "high")
    assert (await complete(http, token, result("a", "failed", "memory"))).status_code == 200
    assert await states(http, batch_id) == {"a": "ready"}
    token = await claim_named(http, "a", "high")
    assert (await complete(http, token, result("a", "failed", "memory"))).status_code == 200
    status = await batch(http, batch_id)
    assert (status["state"], status["failure"]) == ("failed", "pkg:a: memory")

    # The next batch places the theory on the high tier from the start, and a
    # run that takes less memory, but not under three quarters of the tier's bound, doesn't lower the hint.
    await submit(http, ["a"])
    assert await claim(http, "standard") is None
    token = await claim_named(http, "a", "high")
    cache.keys.add(ac_key("a"))
    assert (await complete(http, token, result("a", "built", peak_rss_mb="750"))).status_code == 200
    await submit(http, ["a"])
    assert await claim(http, "standard") is None
    await claim_named(http, "a", "high")


BURST = ["high", "standard"]


async def burst_claim(http: httpx.AsyncClient) -> str:
    """The theory a burst worker, taking high work and standard work too, claims."""
    claimed = await claim(http, "high", also_claim=["standard"])
    assert claimed is not None
    return claimed["theory"].removeprefix("pkg:")


async def set_tier(coordinator: Coordinator, names: list[str], tier: str = "high") -> None:
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            sa.text("UPDATE actions SET tier = :tier WHERE theory = ANY(:theories)"),
            {"tier": tier, "theories": [f"pkg:{name}" for name in names]},
        )


async def test_a_burst_worker_takes_a_standard_batch_with_none_running_before_a_busier_high_batch(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    await submit(http, ["h1", "h2"])
    await set_tier(coordinator, ["h1", "h2"])
    await claim_named(http, "h1", "high")
    await submit(http, ["s"])

    assert [await burst_claim(http) for _ in range(2)] == ["s", "h2"]
    assert await claim(http, "standard") is None


async def test_a_burst_worker_takes_a_mixed_batch_high_first_and_counts_the_claim_for_both_of_its_tiers(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    """With one shared ranking, the mixed batch's standard build ranks after the other batch's once its high build
    is claimed, as a fresh read would rank them."""
    coordinator.settings.claim_ranking_seconds = 3600
    await submit(http, ["mh", "ms"])
    await set_tier(coordinator, ["mh"])
    await submit(http, ["o"])

    assert [await burst_claim(http) for _ in range(3)] == ["mh", "o", "ms"]


@pytest.mark.parametrize("cause", ["kernel-oom", "sigkill-unknown"])
async def test_a_host_oom_on_a_burst_worker_keeps_the_theory_on_the_standard_tier(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: Any, cause: str
) -> None:
    """A packed burst host ran out of memory: the action is retried on the standard tier, and no hint is left."""
    batch_id = await submit(http, ["a"])
    claimed = await coordinator.claim(BURST, "burst", host_id="host-b")
    assert claimed is not None and claimed.theory == "pkg:a"
    record = result("a", "failed", "memory", memory_cause=cause)
    assert (await complete(http, str(claimed.attempt_token), record)).status_code == 200

    assert await states(http, batch_id) == {"a": "ready"}
    await claim_named(http, "a")
    async with remote_exec_engine.connect() as conn:
        assert (await conn.execute(sa.text("SELECT count(*) FROM peak_hints"))).scalar() == 0


@pytest.mark.parametrize(
    ("tiers", "cause"),
    [
        (["standard"], "kernel-oom"),
        (BURST, "poly-out-of-store"),
        (BURST, "worker-anon-cap"),
        (BURST, "both"),
        (BURST, None),
    ],
)
async def test_a_memory_failure_of_its_own_or_on_a_warm_worker_moves_the_theory_to_the_high_tier(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: Any, tiers: list[str], cause: str | None
) -> None:
    await submit(http, ["a"])
    claimed = await coordinator.claim(tiers, "w", host_id="host-a")
    assert claimed is not None and claimed.theory == "pkg:a"
    record = result("a", "failed", "memory", **({} if cause is None else {"memory_cause": cause}))
    assert (await complete(http, str(claimed.attempt_token), record)).status_code == 200

    assert await claim(http, "standard") is None
    await claim_named(http, "a", "high")
    async with remote_exec_engine.connect() as conn:
        assert (await conn.execute(sa.text("SELECT peak_rss_mb FROM peak_hints"))).scalar() == 1000


@pytest.mark.parametrize(
    ("status", "extra", "batch_heap", "demoted"),
    [
        ("built", {"peak_rss_mb": "749"}, None, True),
        ("built", {"peak_rss_mb": "749"}, "1000", True),
        ("built", {"peak_rss_mb": "749", "phase_ms": "resdepsn:1"}, None, True),  # loaded its dependencies' heap
        ("built", {"peak_rss_mb": "750"}, None, False),
        ("built", {"peak_rss_mb": "749"}, "999", False),
        ("built", {"peak_rss_mb": "749", "phase_ms": "resctxn:1"}, None, False),
        ("built", {"peak_rss_mb": "749", "phase_ms": "resfpn:1"}, None, False),
        ("built", {"peak_rss_mb": "749", "phase_ms": "resboundary:3,resstepn:7"}, None, False),
        ("cached", {"peak_rss_mb": "749"}, None, False),
    ],
)
async def test_a_full_high_tier_build_well_under_the_bound_lowers_its_hint_once(
    http: httpx.AsyncClient,
    cache: FakeCache,
    remote_exec_engine: Any,
    status: str,
    extra: dict[str, str],
    batch_heap: str | None,
    demoted: bool,
) -> None:
    """The standard tier's bound is 1000 MiB here. A high-tier build of the whole theory under no lower heap cap
    that peaked under 750 MiB sets the hint to its peak, so the next batch places the theory on the standard tier;
    one resumed within the theory, run under a lower cap, found in the cache or near the bound leaves it."""
    async with remote_exec_engine.begin() as conn:
        await conn.execute(sa.text(
            "INSERT INTO peak_hints (package, theory, profile, peak_rss_mb) VALUES ('pkg', 'a', 'default', 1000)"
        ))
    await submit(http, ["a"], **({} if batch_heap is None else {"max_heap_mb": batch_heap}))
    token = await claim_named(http, "a", "high")
    cache.keys.add(ac_key("a"))
    assert (await complete(http, token, result("a", status, **extra))).status_code == 200

    async with remote_exec_engine.connect() as conn:
        hint = (await conn.execute(sa.text("SELECT peak_rss_mb FROM peak_hints"))).scalar()
    assert hint == (749 if demoted else 1000)
    await submit(http, ["a"])
    assert (await claim(http, "standard") is not None) == demoted


async def test_a_hint_already_under_the_bound_is_not_lowered_again(
    http: httpx.AsyncClient, cache: FakeCache, remote_exec_engine: Any
) -> None:
    """A build placed on the high tier before another lowered its theory's hint finishes after: it lowers nothing."""
    async with remote_exec_engine.begin() as conn:
        await conn.execute(sa.text(
            "INSERT INTO peak_hints (package, theory, profile, peak_rss_mb) VALUES ('pkg', 'a', 'default', 1000)"
        ))
    await submit(http, ["a"])
    token = await claim_named(http, "a", "high")
    async with remote_exec_engine.begin() as conn:
        await conn.execute(sa.text("UPDATE peak_hints SET peak_rss_mb = 600"))
    cache.keys.add(ac_key("a"))
    assert (await complete(http, token, result("a", "built", peak_rss_mb="300"))).status_code == 200

    async with remote_exec_engine.connect() as conn:
        assert (await conn.execute(sa.text("SELECT peak_rss_mb FROM peak_hints"))).scalar() == 600


async def test_memory_failure_on_the_last_standard_attempt_fails_the_batch(
    http: httpx.AsyncClient, cache: FakeCache
) -> None:
    batch_id = await submit(http, ["a"])
    for _ in range(2):
        token = await claim_named(http, "a")
        assert (await complete(http, token, result("a", "failed", "internal"))).status_code == 200
    token = await claim_named(http, "a")
    assert (await complete(http, token, result("a", "failed", "memory"))).status_code == 200

    status = await batch(http, batch_id)
    assert (status["state"], status["failure"]) == ("failed", "pkg:a: memory")
    assert await claim(http, "high") is None

    # The failure still places the theory on the high tier for the next batch.
    await submit(http, ["a"])
    assert await claim(http, "standard") is None
    await claim_named(http, "a", "high")


def memory_lines(caplog: pytest.LogCaptureFixture) -> list[str]:
    return [r.getMessage() for r in caplog.records if r.name == "uvicorn.memory"]


@pytest.mark.parametrize(
    ("second", "matches", "enforce"),
    [
        ({"memory_cause": "poly-out-of-store", "max_heap_mb": "12000"}, True, True),
        ({"memory_cause": "poly-out-of-store", "max_heap_mb": "12000"}, True, False),
        ({"memory_cause": "kernel-oom", "max_heap_mb": "12000"}, False, True),
        ({"memory_cause": "both", "max_heap_mb": "12000"}, False, True),
        ({"memory_cause": "sigkill-unknown", "max_heap_mb": "12000"}, False, True),
        ({"memory_cause": "poly-out-of-store", "max_heap_mb": "8000"}, False, True),
        ({"memory_cause": "poly-out-of-store", "max_heap_mb": "12000", "phase_ms": "resdepsn:1"}, False, True),
        ({"memory_cause": "poly-out-of-store", "max_heap_mb": "12000", "phase_ms": "pubckptn:2"}, False, True),
    ],
)
async def test_memory_retry_cutoff_matches_shadow_even_on_another_coordinator(
    http: httpx.AsyncClient, coordinator: Coordinator, caplog: pytest.LogCaptureFixture,
    second: dict[str, str], matches: bool, enforce: bool,
) -> None:
    caplog.set_level(logging.INFO, logger="uvicorn.memory")
    batch_id = await submit(http, ["a"])
    token = await claim_named(http, "a")
    first = result("a", "failed", "memory", memory_cause="poly-out-of-store", max_heap_mb="12000")
    assert (await complete(http, token, first)).status_code == 200
    token = await claim_named(http, "a", "high")
    settings = coordinator.settings.model_copy(update={"withhold_memory_retries": enforce})
    other = Coordinator(coordinator.engine, coordinator.cache, settings)
    async with httpx.AsyncClient(
        base_url="http://coordinator.test", transport=Settled(create_app(other, settings), other)
    ) as second_http:
        assert (await complete(second_http, token, result("a", "failed", "memory", **second))).status_code == 200
    await other.released()

    # A retry that fails for memory again has its outcome logged too.
    assert f"memory retry outcome batch={batch_id} theory=pkg:a attempt=2 after=1 status=failed failure=memory" in (
        memory_lines(caplog)
    )
    if matches and enforce:
        assert await claim(http, "high") is None
        response = await http.get(f"/v1/batches/{batch_id}/events", headers=CLIENT)
        action, terminal = (json.loads(line) for line in response.text.splitlines() if line)
        assert action["state"] == "failed"
        assert action["attempts"] == 2
        assert action["last_failure"] == "memory"
        assert "retry withheld" in action["failure_detail"]
        assert "12000 MiB" in action["failure_detail"]
        assert terminal["failure"] == "pkg:a: memory: " + action["failure_detail"]
        assert any("attempt=2/3 retry=0" in line for line in memory_lines(caplog))
        return

    assert any(line.startswith("memory shadow would-withhold") for line in memory_lines(caplog)) == matches
    assert await states(http, batch_id) == {"a": "ready"}
    await claim_named(http, "a", "high")


async def test_a_memory_attempt_is_logged_with_its_host_and_its_retry_with_how_it_came_out(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, caplog: pytest.LogCaptureFixture
) -> None:
    now = coordinator.clock()
    coordinator.clock = lambda: now
    caplog.set_level(logging.INFO, logger="uvicorn.memory")
    batch_id = await submit(http, ["a", "b"])
    host = {
        **asdict(make_host_report("1f2e3d4c-host", mem_available=3 << 30, reserved=5 << 30, leases=3)),
        "mem_total": 16 << 30,
    }
    claimed = []
    for worker in ("1f2e3d4c/w1", "1f2e3d4c/w2"):
        response = await post_claim(http, {"tier": "standard", "worker": worker, "host": host})
        assert response.status_code == 200, response.text
        claimed.append(response.json())
    failed = next(c for c in claimed if c["theory"] == "pkg:a")
    record = result("a", "failed", "memory", memory_cause="kernel-oom", max_heap_mb="12000",
                    phase_ms="resctxn:1,resboundary:7")
    assert (await complete(http, failed["attempt_token"], record)).status_code == 200
    token = await claim_named(http, "a", "high")
    await complete_built(http, cache, token, "a")

    assert memory_lines(caplog) == [
        f"memory attempt batch={batch_id} theory=pkg:a input_key={input_key('a')} attempt=1/3 retry=1 tier=standard "
        "worker_tiers=standard cause=kernel-oom max_heap_mb=12000 host=1f2e3d4c worker=1f2e3d4c/w1 host_age_s=0 "
        "mem_available_mb=3072 mem_total_mb=16384 leases=3 reserved_mb=5120 memory_short=0 other_leases=1 "
        "resumed=0,1,0,7,0 published=0",
        f"memory retry outcome batch={batch_id} theory=pkg:a attempt=2 after=1 status=built failure=-",
    ]


async def test_peak_above_the_standard_tier_places_the_next_batch_high(
    http: httpx.AsyncClient, cache: FakeCache
) -> None:
    await submit(http, ["a"], profile="proofs")
    token = await claim_named(http, "a")
    cache.keys.add(ac_key("a"))
    assert (await complete(http, token, result("a", "built", peak_rss_mb="5000"))).status_code == 200

    await submit(http, ["a"], profile="other")
    token = await claim_named(http, "a", "standard")
    assert (await complete(http, token, result("a", "built"))).status_code == 200  # not to hold the next batch's
    await submit(http, ["a"], profile="proofs")
    assert await claim(http, "standard") is None
    await claim_named(http, "a", "high")


async def test_a_memory_retry_interrupted_without_using_an_attempt_logs_its_outcome_once_one_counts(
    http: httpx.AsyncClient, caplog: pytest.LogCaptureFixture
) -> None:
    caplog.set_level(logging.INFO, logger="uvicorn.memory")
    batch_id = await submit(http, ["a"])
    token = await claim_named(http, "a")
    first = result("a", "failed", "memory", memory_cause="poly-out-of-store", max_heap_mb="12000")
    assert (await complete(http, token, first)).status_code == 200
    # Five refunded interruptions, then one that uses the retry's attempt.
    for _ in range(5 + 1):
        token = await claim_named(http, "a", "high")
        assert (await complete(http, token, result("a", "failed", "unavailable"))).status_code == 200
    assert [line for line in memory_lines(caplog) if line.startswith("memory retry outcome")] == [
        f"memory retry outcome batch={batch_id} theory=pkg:a attempt=2 after=1 status=failed failure=unavailable"
    ]


async def test_a_memory_retry_held_back_for_an_input_the_batch_still_builds_logs_its_outcome_once_it_runs(
    http: httpx.AsyncClient, cache: FakeCache, caplog: pytest.LogCaptureFixture
) -> None:
    caplog.set_level(logging.INFO, logger="uvicorn.memory")
    batch_id = await submit(http, ["a", "x"])
    tokens = await claim_all(http, 2)
    first = result("a", "failed", "memory", memory_cause="poly-out-of-store", max_heap_mb="12000")
    assert (await complete(http, tokens["a"], first)).status_code == 200
    token = await claim_named(http, "a", "high")
    record = result("a", "failed", "input-missing", missing=f"theory {input_key('x')}")
    assert (await complete(http, token, record)).status_code == 200
    await complete_built(http, cache, tokens["x"], "x")
    token = await claim_named(http, "a", "high")
    await complete_built(http, cache, token, "a")

    assert [line for line in memory_lines(caplog) if line.startswith("memory retry outcome")] == [
        f"memory retry outcome batch={batch_id} theory=pkg:a attempt=2 after=1 status=built failure=-"
    ]


async def test_a_memory_retry_whose_lease_expires_logs_that_as_its_outcome(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, remote_exec_engine: Any,
    caplog: pytest.LogCaptureFixture,
) -> None:
    caplog.set_level(logging.INFO, logger="uvicorn.memory")
    batch_id = await submit(http, ["a"])
    token = await claim_named(http, "a")
    first = result("a", "failed", "memory", memory_cause="poly-out-of-store", max_heap_mb="12000")
    assert (await complete(http, token, first)).status_code == 200
    await claim_named(http, "a", "high")
    await backdate_leases(remote_exec_engine)
    await coordinator.sweep()
    token = await claim_named(http, "a", "high")
    await complete_built(http, cache, token, "a")

    assert [line for line in memory_lines(caplog) if line.startswith("memory retry outcome")] == [
        f"memory retry outcome batch={batch_id} theory=pkg:a attempt=2 after=1 status=failed failure=lease-expired"
    ]


@pytest.mark.parametrize("failure", ["publish", "toolchain", "internal"])
async def test_infrastructure_failures_retry_up_to_max_attempts(http: httpx.AsyncClient, failure: str) -> None:
    batch_id = await submit(http, ["a"])
    for _ in range(2):
        token = await claim_named(http, "a")
        assert (await complete(http, token, result("a", "failed", failure))).status_code == 200
        assert await states(http, batch_id) == {"a": "ready"}

    token = await claim_named(http, "a")
    assert (await complete(http, token, result("a", "failed", failure))).status_code == 200
    status = await batch(http, batch_id)
    assert (status["state"], status["failure"]) == ("failed", f"pkg:a: {failure}")


async def test_an_action_its_worker_could_not_start_is_retried_without_using_an_attempt(
    http: httpx.AsyncClient,
) -> None:
    batch_id = await submit(http, ["a"])
    for _ in range(4):
        token = await claim_named(http, "a")
        assert (await complete(http, token, result("a", "failed", "unavailable"))).status_code == 200
        assert await states(http, batch_id) == {"a": "ready"}

    # Still all three attempts left: the third infrastructure failure is the one that fails the batch.
    for _ in range(2):
        token = await claim_named(http, "a")
        assert (await complete(http, token, result("a", "failed", "internal"))).status_code == 200
        assert await states(http, batch_id) == {"a": "ready"}
    token = await claim_named(http, "a")
    assert (await complete(http, token, result("a", "failed", "internal"))).status_code == 200
    assert (await batch(http, batch_id))["state"] == "failed"


async def test_unavailable_results_past_the_interruption_cap_use_attempts(http: httpx.AsyncClient) -> None:
    batch_id = await submit(http, ["a"])
    # Five refunded interruptions, then two counted ones: the third counted one fails the batch.
    for n in range(5 + 2):
        token = await claim_named(http, "a")
        assert (await complete(http, token, result("a", "failed", "unavailable"))).status_code == 200
        assert await states(http, batch_id) == {"a": "ready"}
        # Batch status counts the refunded ones, which success would clear from last_failure.
        assert (await batch(http, batch_id))["actions"][0]["interruptions"] == min(n + 1, 5)
    token = await claim_named(http, "a")
    assert (await complete(http, token, result("a", "failed", "unavailable"))).status_code == 200
    status = await batch(http, batch_id)
    assert (status["state"], status["failure"]) == ("failed", "pkg:a: unavailable")


async def test_a_declined_claim_is_retried_without_counting_an_attempt_or_an_interruption(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    batch_id = await submit(http, ["a"])
    for _ in range(coordinator.settings.max_attempts + coordinator.settings.max_interruptions + 1):
        token = await claim_named(http, "a")
        assert (await complete(http, token, result("a", "failed", "declined"))).status_code == 200
        assert await states(http, batch_id) == {"a": "ready"}
    action = (await batch(http, batch_id))["actions"][0]
    assert (action["attempts"], action["interruptions"], action["last_failure"]) == (0, 0, None)


async def test_a_declined_claim_leaves_the_last_attempts_record_to_the_retry_rules(http: httpx.AsyncClient) -> None:
    batch_id = await submit(http, ["a"])
    for failure in ["disk", "declined"]:
        token = await claim_named(http, "a")
        assert (await complete(http, token, result("a", "failed", failure))).status_code == 200
    assert (await batch(http, batch_id))["actions"][0]["last_failure"] == "disk"
    # So a second disk failure in a row is final, as without the declined claim between them.
    token = await claim_named(http, "a")
    assert (await complete(http, token, result("a", "failed", "disk"))).status_code == 200
    assert (await batch(http, batch_id))["state"] == "failed"


async def test_declined_claims_count_nothing_towards_a_hosts_quarantine(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    coordinator.report_host(make_host_report("host-a"))
    for _ in range(hosts_module.QUARANTINE_FAILURES + 1):
        await fail_on(http, coordinator, "host-a", "declined")
    assert coordinator.hosts.quarantine("host-a", coordinator.clock) is None


async def test_disk_failure_retries_once(http: httpx.AsyncClient) -> None:
    batch_id = await submit(http, ["a"])
    token = await claim_named(http, "a")
    assert (await complete(http, token, result("a", "failed", "disk"))).status_code == 200
    assert await states(http, batch_id) == {"a": "ready"}

    token = await claim_named(http, "a")
    assert (await complete(http, token, result("a", "failed", "disk"))).status_code == 200
    assert (await batch(http, batch_id))["state"] == "failed"


def test_a_result_detail_is_read_as_one_line_of_printable_ascii() -> None:
    record = result("a", "failed", "spec-rejected", detail="bad\tspec\u00e9" + "x" * 600)
    assert parse_result(record).detail == "bad spec " + "x" * 491
    assert parse_result(result("a", "failed", "proof")).detail is None


async def test_result_without_an_input_key_is_matched_by_its_spec(http: httpx.AsyncClient) -> None:
    # exec-action leaves input-key empty when it couldn't read the spec.
    batch_id = await submit(http, ["a", "b"], fail_fast="true")
    token = await claim_named(http, "a")
    unread = result("a", "failed", "spec-rejected").replace(f"input-key={input_key('a')}", "input-key=")
    wrong_spec = unread.replace(f"spec={spec('a')}", f"spec={spec('b')}")

    assert (await complete(http, token, wrong_spec)).status_code == 400
    assert (await complete(http, token, unread)).status_code == 200
    assert (await batch(http, batch_id))["failure"] == "pkg:a: spec-rejected"


@pytest.mark.parametrize("failure", ["proof", "tactic-timeout", "spec-rejected"])
async def test_fail_fast_cancels_the_rest(http: httpx.AsyncClient, failure: str) -> None:
    batch_id = await submit(http, ["a", "b", "c"], [("c", "a")], fail_fast="true")
    token_a = await claim_named(http, "a")
    token_b = await claim_named(http, "b")
    assert (await complete(http, token_a, result("a", "failed", failure))).status_code == 200

    status = await batch(http, batch_id)
    assert (status["state"], status["failure"]) == ("failed", f"pkg:a: {failure}")
    assert await states(http, batch_id) == {"a": "failed", "b": "cancelled", "c": "cancelled"}
    assert (await http.post(f"/v1/work/{token_b}/heartbeat", headers=WORKER)).status_code == 409


async def test_independent_failures_and_success_finish_before_the_batch_fails(
    http: httpx.AsyncClient, cache: FakeCache,
) -> None:
    batch_id = await submit(http, ["a", "b", "c", "d", "e", "f"], [("c", "a"), ("d", "c"), ("f", "e")])
    tokens = await claim_all(http, 3)
    assert set(tokens) == {"a", "b", "e"}
    assert (await complete(http, tokens["a"], result("a", "failed", "proof"))).status_code == 200
    assert (await batch(http, batch_id))["state"] == "running"
    assert await states(http, batch_id) == {
        "a": "failed", "b": "running", "c": "cancelled", "d": "cancelled", "e": "running", "f": "waiting",
    }
    assert (await http.post(f"/v1/work/{tokens['b']}/heartbeat", headers=WORKER)).status_code == 200
    assert (await complete(http, tokens["b"], result("b", "failed", "tactic-timeout"))).status_code == 200
    assert (await batch(http, batch_id))["state"] == "running"
    await complete_built(http, cache, tokens["e"], "e")
    assert (await batch(http, batch_id))["state"] == "running"
    await build(http, cache, "f")
    status = await batch(http, batch_id)
    assert (status["state"], status["failure"]) == ("failed", "pkg:a: proof; pkg:b: tactic-timeout")
    assert await claim(http) is None
    events = [json.loads(line) for line in
              (await http.get(f"/v1/batches/{batch_id}/events", headers=CLIENT)).text.splitlines() if line]
    actions = {e["theory"]: e for e in events if e["type"] == "action"}
    for name in ("a", "b"):
        assert actions[f"pkg:{name}"]["state"] == "failed"
        assert actions[f"pkg:{name}"]["log_sha256"] == "a" * 64
    for name in ("c", "d"):
        assert actions[f"pkg:{name}"]["attempts"] == 0
        assert actions[f"pkg:{name}"]["last_failure"].startswith("skipped because of pkg:a:")
    assert actions["pkg:e"]["state"] == "done"
    assert actions["pkg:f"]["state"] == "done"
    assert cache.keys == {ac_key("e"), ac_key("f")}
    assert events[-1]["state"] == "failed"


async def test_skipping_reads_each_descendants_children_by_key(remote_exec_engine: Any) -> None:
    old, new = uuid4(), uuid4()
    width, layers, parents = 32, 40, 5
    n = width * layers
    edges = [(g, (g // width - 1) * width + (g + p) % width) for g in range(width, n) for p in range(parents)]
    descendants, frontier = {0}, {0}
    while frontier:
        frontier = {child for child, parent in edges if parent in frontier} - descendants
        descendants |= frontier

    def handled(plan: dict[str, Any]) -> int:
        return plan["Actual Rows"] * plan["Actual Loops"] + sum(handled(p) for p in plan.get("Plans", []))

    async with remote_exec_engine.begin() as connection:  # autovacuum can't see this transaction
        await connection.execute(sa.text("SET LOCAL statement_timeout = '10s'"))
        await seed_layered_batch(connection, old, width=width, layers=layers, parents=parents, roots_running=True)
        await connection.execute(sa.text("ANALYZE"))
        await connection.execute(sa.text("UPDATE batches SET state = 'done' WHERE id = :id"), {"id": old})
        await connection.execute(sa.text("UPDATE actions SET state = 'done' WHERE batch_id = :id"), {"id": old})
        await seed_layered_batch(connection, new, width=width, layers=layers, parents=parents, roots_running=True)
        # Model the nested-loop plan chosen when the planner undercounts edges.
        await connection.execute(sa.text("SET LOCAL enable_hashjoin = off"))
        await connection.execute(sa.text("SET LOCAL enable_mergejoin = off"))
        query = sql.SKIP_DESCENDANTS
        plan = await connection.scalar(
            sa.text(f"EXPLAIN (ANALYZE, FORMAT JSON) {query.text}"), {"id": new, "key": "k0", "reason": "r"}
        )
        cancelled = await connection.scalars(
            sa.text("SELECT input_key FROM actions WHERE batch_id = :id AND state = 'cancelled'"), {"id": new}
        )
        assert set(cancelled) == {f"k{g}" for g in descendants}
        assert handled(plan[0]["Plan"]) < 10 * len(descendants) * parents
        await connection.rollback()


async def test_missing_failed_parent_skips_the_action_instead_of_waiting_forever(
    http: httpx.AsyncClient,
) -> None:
    batch_id = await submit(http, ["a", "b", "c"], [("c", "b")])
    tokens = await claim_all(http, 2)
    assert (await complete(http, tokens["a"], result("a", "failed", "proof"))).status_code == 200
    assert (await complete(http, tokens["b"], result("b", "failed", "input-missing",
                           missing=f"theory {input_key('a')}"))).status_code == 200
    assert await states(http, batch_id) == {"a": "failed", "b": "cancelled", "c": "cancelled"}
    assert (await batch(http, batch_id))["state"] == "failed"
    assert await claim(http) is None


async def test_a_final_failure_without_a_log_gives_its_detail_in_the_batch_failure(http: httpx.AsyncClient) -> None:
    batch_id = await submit(http, ["a"])
    token = await claim_named(http, "a")
    assert (await complete(http, token, result("a", "failed", "toolchain", detail="clone failed"))).status_code == 200
    assert (await batch(http, batch_id))["actions"][0]["failure_detail"] == "clone failed"

    token = await claim_named(http, "a")
    untrusted = "exec-action HOL repository is not trusted by this worker: https://example.invalid/HOL.git"
    assert (await complete(http, token, result("a", "failed", "spec-rejected", detail=untrusted))).status_code == 200
    status = await batch(http, batch_id)
    assert (status["state"], status["failure"]) == ("failed", f"pkg:a: spec-rejected: {untrusted}")
    [action] = status["actions"]
    assert (action["last_failure"], action["log_sha256"], action["failure_detail"]) == ("spec-rejected", None, untrusted)


@pytest.mark.parametrize("parent_status", ["built", "cached"])
@pytest.mark.parametrize("has_marker", [False, True])
async def test_missing_parent_in_the_batch_is_requeued(
    http: httpx.AsyncClient, cache: FakeCache, parent_status: str, has_marker: bool,
) -> None:
    batch_id = await submit(http, ["a", "b"], [("b", "a")])
    parent = await claim_named(http, "a")
    cache.keys.add(ac_key("a"))
    fields = {"phase_ms": f"rebuilt:{int(parent_status == 'built')}"} if has_marker else {}
    parent_result = result("a", parent_status, **fields)
    assert (await complete(http, parent, parent_result)).status_code == 200
    token = await claim_named(http, "b")

    cache.keys.discard(ac_key("a"))  # evicted after the readiness check
    record = result("b", "failed", "input-missing", missing=f"theory {input_key('a')}")
    assert (await complete(http, token, record)).status_code == 200
    assert await states(http, batch_id) == {"a": "ready", "b": "waiting"}
    requeued = next(a for a in (await batch(http, batch_id))["actions"] if a["theory"] == "pkg:a")
    assert requeued["log_sha256"] is None
    assert requeued["previous_execution_log_sha256"] == ("a" * 64 if parent_status == "built" else None)

    parent = await claim_named(http, "a")
    cache.keys.add(ac_key("a"))
    journal = result("a", "cached", phase_ms="rebuilt:0", log=f"{'d' * 64} 12")
    assert (await complete(http, parent, journal)).status_code == 200
    await build(http, cache, "b")
    snapshot = await batch(http, batch_id)
    assert snapshot["state"] == "done"
    retried = next(action for action in snapshot["actions"] if action["theory"] == "pkg:a")
    assert retried["log_sha256"] == "d" * 64
    assert retried["previous_execution_log_sha256"] == ("a" * 64 if parent_status == "built" else None)


@pytest.mark.parametrize("expire_retry", [False, True])
async def test_hashless_worker_failure_after_requeue_does_not_report_the_success_log(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, expire_retry: bool,
) -> None:
    batch_id = await submit(http, ["a", "b"], [("b", "a")])
    await build(http, cache, "a")
    child = await claim_named(http, "b")
    cache.keys.discard(ac_key("a"))
    miss = result("b", "failed", "input-missing", missing=f"theory {input_key('a')}")
    assert (await complete(http, child, miss)).status_code == 200

    if expire_retry:
        await claim_named(http, "a")
        await backdate_leases(coordinator.engine)
        await coordinator.sweep()
        [action, _] = (await batch(http, batch_id))["actions"]
        assert (action["state"], action["last_failure"]) == ("ready", "lease expired")

    parent = await claim_named(http, "a")
    failed = result("a", "failed", "proof", phase_ms="rebuilt:0", detail="log upload failed")
    assert (await complete(http, parent, failed)).status_code == 200
    [action, _] = (await batch(http, batch_id))["actions"]
    assert (action["state"], action["last_failure"]) == ("failed", "proof")
    assert action["log_sha256"] is None
    assert action["previous_execution_log_sha256"] == "a" * 64


async def test_requeuing_a_hashless_rebuild_supersedes_the_previous_log(
    http: httpx.AsyncClient, cache: FakeCache,
) -> None:
    batch_id = await submit(http, ["a", "b"], [("b", "a")])
    miss = result("b", "failed", "input-missing", missing=f"theory {input_key('a')}")
    for built in (result("a", "built", phase_ms="rebuilt:1"),
                  result("a", "built", detail="log upload failed")):
        parent = await claim_named(http, "a")
        cache.keys.add(ac_key("a"))
        assert (await complete(http, parent, built)).status_code == 200
        child = await claim_named(http, "b")
        cache.keys.discard(ac_key("a"))
        assert (await complete(http, child, miss)).status_code == 200

    [parent_state, _] = (await batch(http, batch_id))["actions"]
    assert parent_state["state"] == "ready"
    assert parent_state["previous_execution_log_sha256"] is None
    assert parent_state["previous_execution_log_missing"] is True

    parent = await claim_named(http, "a")
    cache.keys.add(ac_key("a"))
    assert (await complete(http, parent, result("a", "cached", phase_ms="rebuilt:0"))).status_code == 200
    await build(http, cache, "b")
    [parent_state, _] = (await batch(http, batch_id))["actions"]
    assert parent_state["state"] == "done"
    assert parent_state["previous_execution_log_sha256"] is None
    assert parent_state["previous_execution_log_missing"] is True


async def test_requeued_parent_with_expired_leases_preserves_execution_receipt(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator,
) -> None:
    batch_id = await submit(http, ["a", "b"], [("b", "a")])
    parent = await claim_named(http, "a")
    cache.keys.add(ac_key("a"))
    assert (await complete(http, parent, result("a", "built", phase_ms="rebuilt:1"))).status_code == 200
    child = await claim_named(http, "b")
    cache.keys.discard(ac_key("a"))
    miss = result("b", "failed", "input-missing", missing=f"theory {input_key('a')}")
    assert (await complete(http, child, miss)).status_code == 200

    for _ in range(2):
        await claim_named(http, "a")
        await backdate_leases(coordinator.engine)
        await coordinator.sweep()

    [action, _] = (await batch(http, batch_id))["actions"]
    assert (action["state"], action["last_failure"]) == ("failed", "lease expired 3 times")
    assert action["log_sha256"] is None
    assert action["timings"]["rebuilt"] == 1
    assert action["previous_execution_log_sha256"] == "a" * 64


async def test_a_parent_missing_again_once_requeued_costs_the_next_child_no_attempt(
    http: httpx.AsyncClient, cache: FakeCache, remote_exec_engine: Any
) -> None:
    batch_id = await submit(http, ["a", "b", "c"], [("b", "a"), ("c", "a")])
    await build(http, cache, "a")
    tokens = await claim_all(http, 2)

    cache.keys.discard(ac_key("a"))
    for name in ("b", "c"):
        record = result(name, "failed", "input-missing", missing=f"theory {input_key('a')}")
        assert (await complete(http, tokens[name], record)).status_code == 200
    assert await states(http, batch_id) == {"a": "ready", "b": "waiting", "c": "waiting"}
    async with remote_exec_engine.connect() as connection:
        rows = await connection.execute(sa.text("SELECT theory, attempts FROM actions"))
        assert {theory: attempts for theory, attempts in rows} == {"pkg:a": 1, "pkg:b": 1, "pkg:c": 0}

    for name in ("a", "b", "c"):
        await build(http, cache, name)
    assert (await batch(http, batch_id))["state"] == "done"


async def test_missing_transitive_dependency_holds_the_child_until_rebuilt(
    http: httpx.AsyncClient, cache: FakeCache
) -> None:
    batch_id = await submit(http, ["a", "b", "c"], [("b", "a"), ("c", "b")])
    await build(http, cache, "a")
    await build(http, cache, "b")
    token = await claim_named(http, "c")

    cache.keys.discard(ac_key("a"))
    record = result("c", "failed", "input-missing", missing=f"theory {input_key('a')}")
    assert (await complete(http, token, record)).status_code == 200
    assert await states(http, batch_id) == {"a": "ready", "b": "done", "c": "waiting"}

    await build(http, cache, "a")
    await build(http, cache, "c")
    assert (await batch(http, batch_id))["state"] == "done"


async def test_an_edge_added_for_a_missing_theory_raises_its_priority(
    http: httpx.AsyncClient, cache: FakeCache, remote_exec_engine: Any
) -> None:
    batch_id = await submit(http, ["a", "b"])
    await build(http, cache, "a")
    token = await claim_named(http, "b")

    cache.keys.discard(ac_key("a"))
    record = result("b", "failed", "input-missing", missing=f"theory {input_key('a')}")
    assert (await complete(http, token, record)).status_code == 200
    assert await states(http, batch_id) == {"a": "ready", "b": "waiting"}
    async with remote_exec_engine.connect() as connection:
        rows = await connection.execute(sa.text("SELECT theory, critical_depth, descendant_count FROM actions"))
        assert {theory: (depth, count) for theory, depth, count in rows} == {"pkg:a": (1, 1), "pkg:b": (0, 0)}


@pytest.mark.parametrize(
    ("names", "edges", "missing"),
    [(["a"], [], "a"), (["a", "b"], [("b", "a")], "b")],
    ids=["itself", "its dependent"],
)
async def test_an_action_missing_itself_or_its_dependent_is_retried_without_an_edge(
    http: httpx.AsyncClient,
    cache: FakeCache,
    remote_exec_engine: Any,
    names: list[str],
    edges: list[tuple[str, str]],
    missing: str,
) -> None:
    batch_id = await submit(http, names, edges)
    token = await claim_named(http, "a")

    record = result("a", "failed", "input-missing", missing=f"theory {input_key(missing)}")
    assert (await complete(http, token, record)).status_code == 200
    assert (await states(http, batch_id))["a"] == "ready"
    async with remote_exec_engine.connect() as connection:
        stored = set(await connection.execute(sa.text("SELECT input_key, parent_key FROM edges")))
    assert stored == {(input_key(child), input_key(parent)) for child, parent in edges}

    for name in names:
        await build(http, cache, name)
    assert (await batch(http, batch_id))["state"] == "done"


@pytest.mark.parametrize("missing", [f"blob {'b' * 64}", f"theory {input_key('outside')}"])
async def test_other_missing_inputs_retry_then_fail_the_batch_for_resubmission(
    http: httpx.AsyncClient, missing: str
) -> None:
    batch_id = await submit(http, ["a"])
    record = result("a", "failed", "input-missing", missing=missing)
    for _ in range(2):
        token = await claim_named(http, "a")
        assert (await complete(http, token, record)).status_code == 200
        assert await states(http, batch_id) == {"a": "ready"}

    token = await claim_named(http, "a")
    assert (await complete(http, token, record)).status_code == 200
    status = await batch(http, batch_id)
    assert status["state"] == "failed"
    assert status["failure"] == f"resubmit: pkg:a is still missing {missing} after 3 attempts"


async def test_a_batch_failed_for_resubmission_names_every_input_missing(http: httpx.AsyncClient) -> None:
    batch_id = await submit(http, ["a"])
    first, second, third = (input_key(name) for name in ("x", "y", "z"))
    # The first is repeated among the others, and so is the second.
    more = f"theory {second},theory {first},theory {third},theory {second}"
    record = result("a", "failed", "input-missing", missing=f"theory {first}", missing_more=more)
    for _ in range(3):
        token = await claim_named(http, "a")
        assert (await complete(http, token, record)).status_code == 200
    status = await batch(http, batch_id)
    assert status["state"] == "failed"
    assert status["failure"] == (
        f"resubmit: pkg:a is still missing theory {first} after 3 attempts; "
        f"also missing theory {second}, theory {third}"
    )


async def test_a_batch_failed_for_resubmission_also_names_what_its_unfinished_actions_found_missing(
    http: httpx.AsyncClient, cache: FakeCache
) -> None:
    batch_id = await submit(http, ["a", "b", "c"])
    found = {name: f"theory {input_key(key)}" for name, key in (("a", "x"), ("b", "y"), ("c", "z"))}

    def missing(name: str) -> str:
        return result(name, "failed", "input-missing", missing=found[name])

    for name, token in (await claim_all(http, 3)).items():
        assert (await complete(http, token, missing(name))).status_code == 200
    # b finds its input the second time, so what it found missing before is no longer named.
    for name, token in (await claim_all(http, 3)).items():
        if name == "b":
            cache.keys.add(ac_key("b"))
            record = result("b", "built", peak_rss_mb="100")
        else:
            record = missing(name)
        assert (await complete(http, token, record)).status_code == 200
    tokens = await claim_all(http, 2)
    assert (await complete(http, tokens["a"], missing("a"))).status_code == 200
    status = await batch(http, batch_id)
    assert status["state"] == "failed"
    assert status["failure"] == (
        f"resubmit: pkg:a is still missing {found['a']} after 3 attempts; also missing {found['c']}"
    )


async def take_claim(http: httpx.AsyncClient, held: dict[str, str], name: str) -> str:
    """The token of a claim of ``name``: one in ``held``, the tokens claimed and not completed yet by name, or a new
    one, adding any other action claimed before it to ``held``."""
    while name not in held:
        claimed = await claim(http)
        assert claimed is not None
        held[claimed["theory"].removeprefix("pkg:")] = claimed["attempt_token"]
    return held.pop(name)


async def test_a_batch_failed_for_resubmission_names_what_an_action_waiting_on_a_rebuild_found_missing(
    http: httpx.AsyncClient, cache: FakeCache
) -> None:
    batch_id = await submit(http, ["a", "c", "d"], [("c", "a")])
    held: dict[str, str] = {}
    token = await take_claim(http, held, "a")
    cache.keys.add(ac_key("a"))
    assert (await complete(http, token, result("a", "built", peak_rss_mb="100"))).status_code == 200
    # c finds a, which the batch rebuilds, and y, which it doesn't, missing; it waits for a.
    token = await take_claim(http, held, "c")
    record = result(
        "c", "failed", "input-missing", missing=f"theory {input_key('a')}", missing_more=f"theory {input_key('y')}"
    )
    assert (await complete(http, token, record)).status_code == 200
    assert (await states(http, batch_id))["c"] == "waiting"
    for _ in range(3):
        token = await take_claim(http, held, "d")
        record = result("d", "failed", "input-missing", missing=f"theory {input_key('z')}")
        assert (await complete(http, token, record)).status_code == 200
    status = await batch(http, batch_id)
    assert status["state"] == "failed"
    assert status["failure"] == (
        f"resubmit: pkg:d is still missing theory {input_key('z')} after 3 attempts; "
        f"also missing theory {input_key('y')}"
    )


async def test_a_batch_failed_for_resubmission_leaves_out_what_a_failed_action_found_missing(
    http: httpx.AsyncClient,
) -> None:
    batch_id = await submit(http, ["a", "b"])
    held: dict[str, str] = {}
    token = await take_claim(http, held, "b")
    record = result("b", "failed", "input-missing", missing=f"theory {input_key('y')}")
    assert (await complete(http, token, record)).status_code == 200
    token = await take_claim(http, held, "b")
    assert (await complete(http, token, result("b", "failed", "proof"))).status_code == 200
    for _ in range(3):
        token = await take_claim(http, held, "a")
        record = result("a", "failed", "input-missing", missing=f"theory {input_key('z')}")
        assert (await complete(http, token, record)).status_code == 200
    status = await batch(http, batch_id)
    assert status["state"] == "failed"
    # b failed, so the y it found missing before isn't named.
    assert status["failure"] == f"resubmit: pkg:a is still missing theory {input_key('z')} after 3 attempts"


async def test_resubmission_keeps_execution_logs_and_excludes_late_cache_hit_logs(
    http: httpx.AsyncClient, cache: FakeCache,
) -> None:
    batch_id = await submit(http, ["a", "b", "c"])
    held: dict[str, str] = {}
    token = await take_claim(http, held, "b")
    assert (await complete(http, token, result("b", "failed", "publish"))).status_code == 200
    cached = await take_claim(http, held, "b")
    interrupted = await take_claim(http, held, "c")
    missing = result("a", "failed", "input-missing", missing=f"theory {input_key('outside')}")
    for _ in range(3):
        token = await take_claim(http, held, "a")
        assert (await complete(http, token, missing)).status_code == 200
    assert (await batch(http, batch_id))["failure"].startswith("resubmit:")
    assert await states(http, batch_id) == {"a": "failed", "b": "cancelled", "c": "cancelled"}

    cache.keys.add(ac_key("b"))
    journal = result("b", "cached", phase_ms="rebuilt:0", log=f"{'b' * 64} 12")
    stopped = result("c", "failed", "unavailable", phase_ms="rebuilt:0", log=f"{'c' * 64} 12")
    assert (await complete(http, cached, journal)).status_code == 200
    assert (await complete(http, interrupted, stopped)).status_code == 200
    logs = {a["theory"]: a["log_sha256"] for a in (await batch(http, batch_id))["actions"]}
    assert (logs["pkg:b"], logs["pkg:c"]) == ("a" * 64, "c" * 64)


async def test_a_batch_failed_for_resubmission_names_what_the_last_attempt_found_missing(
    http: httpx.AsyncClient,
) -> None:
    batch_id = await submit(http, ["a"])
    for key in ("x", "y", "y"):
        token = await claim_named(http, "a")
        record = result("a", "failed", "input-missing", missing=f"theory {input_key(key)}")
        assert (await complete(http, token, record)).status_code == 200
    status = await batch(http, batch_id)
    assert status["state"] == "failed"
    # x, which an earlier attempt found missing, came back.
    assert status["failure"] == f"resubmit: pkg:a is still missing theory {input_key('y')} after 3 attempts"


async def test_a_batch_failed_for_a_missing_blob_names_it_alone(http: httpx.AsyncClient) -> None:
    batch_id = await submit(http, ["a", "b"])
    held: dict[str, str] = {}
    token = await take_claim(http, held, "b")
    record = result("b", "failed", "input-missing", missing=f"theory {input_key('x')}")
    assert (await complete(http, token, record)).status_code == 200
    for _ in range(3):
        token = await take_claim(http, held, "a")
        record = result(
            "a", "failed", "input-missing", missing=f"blob {'b' * 64}", missing_more=f"theory {input_key('y')}"
        )
        assert (await complete(http, token, record)).status_code == 200
    status = await batch(http, batch_id)
    assert status["state"] == "failed"
    # Older clients would take a theory named anywhere for the one missing.
    assert status["failure"] == f"resubmit: pkg:a is still missing blob {'b' * 64} after 3 attempts"


async def test_a_rebuilt_theory_still_missing_fails_the_batch_naming_its_key(
    http: httpx.AsyncClient, cache: FakeCache
) -> None:
    batch_id = await submit(http, ["a", "b"], [("b", "a")])
    await build(http, cache, "a")
    record = result("b", "failed", "input-missing", missing=f"theory {input_key('a')}")
    for _ in range(2):
        token = await claim_named(http, "b")
        assert (await complete(http, token, record)).status_code == 200
        await build(http, cache, "a")

    token = await claim_named(http, "b")
    assert (await complete(http, token, record)).status_code == 200
    status = await batch(http, batch_id)
    assert status["state"] == "failed"
    assert status["failure"] == f"resubmit: pkg:b is still missing pkg:a (theory {input_key('a')}) after 3 attempts"


@pytest.mark.parametrize("last_status", ["built", "cached"])
async def test_a_theory_never_in_the_cache_after_it_built_fails_the_batch_naming_its_key(
    http: httpx.AsyncClient, last_status: str,
) -> None:
    batch_id = await submit(http, ["a", "b"], [("b", "a")])
    for _ in range(2):
        token = await claim_named(http, "a")
        assert (await complete(http, token, result("a", "built", phase_ms="rebuilt:1"))).status_code == 200
    token = await claim_named(http, "a")
    last = result("a", last_status, phase_ms=f"rebuilt:{int(last_status == 'built')}", log=f"{'b' * 64} 12")
    assert (await complete(http, token, last)).status_code == 200

    status = await batch(http, batch_id)
    assert status["state"] == "failed"
    assert status["failure"] == f"resubmit: pkg:a (theory {input_key('a')}) is not in the cache after it built"
    [parent, _] = status["actions"]
    assert (parent["state"], parent["last_failure"]) == ("failed", None)
    assert (parent["log_sha256"], parent["previous_execution_log_sha256"]) == (
        ("b" * 64, "b" * 64) if last_status == "built" else (None, "a" * 64)
    )


async def test_cancel_revokes_leases_and_stops_claims(http: httpx.AsyncClient) -> None:
    batch_id = await submit(http, ["a", "b"])
    token = await claim_named(http, "a")

    response = await http.post(f"/v1/batches/{batch_id}/cancel", headers=CLIENT)
    assert response.json() == {"state": "cancelled"}
    assert await states(http, batch_id) == {"a": "cancelled", "b": "cancelled"}
    assert (await http.post(f"/v1/work/{token}/heartbeat", headers=WORKER)).status_code == 409
    assert await claim(http) is None
    assert (await http.post(f"/v1/batches/{uuid4()}/cancel", headers=CLIENT)).status_code == 404


async def test_a_worker_stopped_by_a_cancel_reports_the_log_of_the_action(http: httpx.AsyncClient) -> None:
    batch_id = await submit(http, ["a"])
    token = await claim_named(http, "a", worker="w1")
    await http.post(f"/v1/batches/{batch_id}/cancel", headers=CLIENT)

    record = result("a", "failed", "unavailable").replace("log=" + "a" * 64, "log=" + "b" * 64)
    assert (await complete(http, token, record)).status_code == 200
    assert (await complete(http, token, record)).status_code == 409
    action = (await batch(http, batch_id))["actions"][0]
    assert (action["state"], action["log_sha256"]) == ("cancelled", "b" * 64)
    assert (action["finished_at"], action["worker"]) == (None, "w1")
    assert (await batch(http, batch_id))["state"] == "cancelled"


async def test_a_result_sets_the_deps_heap_and_heap_key_and_a_new_lease_clears_them(http: httpx.AsyncClient) -> None:
    batch_id = await submit(http, ["a"])
    first = await claim_named(http, "a")
    record = result("a", "failed", "publish", deps_heap="remote", heap_key="d" * 64)
    assert (await complete(http, first, record)).status_code == 200
    action = (await batch(http, batch_id))["actions"][0]
    assert (action["deps_heap"], action["heap_key"]) == ("remote", "d" * 64)

    second = await claim_named(http, "a")
    action = (await batch(http, batch_id))["actions"][0]
    assert (action["state"], action["deps_heap"], action["heap_key"]) == ("running", None, None)
    assert (await complete(http, second, result("a", "failed", "publish"))).status_code == 200
    action = (await batch(http, batch_id))["actions"][0]
    assert (action["deps_heap"], action["heap_key"]) == (None, None)

    third = await claim_named(http, "a")
    assert (await complete(http, third, result("a", "failed", "proof", deps_heap="cold"))).status_code == 200
    async with http.stream("GET", f"/v1/batches/{batch_id}/events", headers=CLIENT) as response:
        events = [json.loads(line) async for line in response.aiter_lines() if line]
    assert [(e["deps_heap"], e["heap_key"]) for e in events if e["type"] == "action"] == [("cold", None)]


async def report_deps_heap(http: httpx.AsyncClient, token: str, seq: int, value: str) -> int:
    body = {"deps_heap": {"seq": seq, "value": value}}
    return (await http.post(f"/v1/work/{token}/heartbeat", headers=WORKER, json=body)).status_code


async def test_a_heartbeat_sets_the_running_actions_deps_heap_unless_a_later_launch_already_did(
    http: httpx.AsyncClient,
) -> None:
    batch_id = await submit(http, ["a", "b"])
    first = await claim_named(http, "a")
    await claim_named(http, "b")

    async def deps_heaps() -> dict[str, str | None]:
        return {a["theory"]: a["deps_heap"] for a in (await batch(http, batch_id))["actions"]}

    assert await report_deps_heap(http, first, 2, "remote") == 200
    assert await report_deps_heap(http, first, 1, "cold") == 200
    assert await deps_heaps() == {"pkg:a": "remote", "pkg:b": None}

    # A completion without a deps-heap line, as the worker's own records for a killed run are, keeps the report.
    assert (await complete(http, first, result("a", "failed", "publish"))).status_code == 200
    assert await deps_heaps() == {"pkg:a": "remote", "pkg:b": None}
    second = await claim_named(http, "a")
    assert await report_deps_heap(http, first, 3, "local") == 409
    assert await deps_heaps() == {"pkg:a": None, "pkg:b": None}
    assert await report_deps_heap(http, second, 1, "cold") == 200
    assert await deps_heaps() == {"pkg:a": "cold", "pkg:b": None}


async def test_a_heartbeats_deps_heap_waits_for_an_action_a_cancel_holds_without_holding_its_lease(
    http: httpx.AsyncClient, remote_exec_engine: Any
) -> None:
    batch_id = await submit(http, ["a"])
    token = await claim_named(http, "a")
    waiting = sa.text(
        "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'"
    )
    async with remote_exec_engine.connect() as cancel, remote_exec_engine.connect() as probe:
        # A cancel's order: the batch's actions, then their leases.
        transaction = await cancel.begin()
        await cancel.execute(sa.text("UPDATE actions SET state = state WHERE batch_id = :id"), {"id": UUID(batch_id)})
        beat = asyncio.create_task(report_deps_heap(http, token, 1, "cold"))
        async with asyncio.timeout(5):
            while not await probe.scalar(waiting):
                await probe.rollback()  # a transaction keeps its first snapshot of pg_stat_activity
                await asyncio.sleep(0.01)
        await cancel.execute(
            sa.text("UPDATE leases SET expires_at = expires_at WHERE attempt_token = :token"), {"token": UUID(token)}
        )
        await transaction.commit()
    assert await asyncio.wait_for(beat, 5) == 200
    assert (await batch(http, batch_id))["actions"][0]["deps_heap"] == "cold"


async def test_a_heartbeats_deps_heap_reaches_the_batchs_event_stream_at_once(
    coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    settings = coordinator.settings.model_copy(update={"events_fallback_seconds": 60.0})
    reads = 0
    changes = coordinator.changes

    async def counted(batch: UUID, since: int, held: Any = ()) -> Any:
        nonlocal reads
        reads += 1
        return await changes(batch, since, held)

    monkeypatch.setattr(coordinator, "changes", counted)
    async with httpx.AsyncClient(
        transport=Settled(create_app(coordinator, settings), coordinator), base_url="http://coordinator.test"
    ) as http:
        batch_id = await submit(http, ["a"])
        token = await claim_named(http, "a")

        async def follow() -> list[dict[str, Any]]:
            async with http.stream("GET", f"/v1/batches/{batch_id}/events", headers=CLIENT) as response:
                return [json.loads(line) async for line in response.aiter_lines() if line]

        stream = asyncio.create_task(follow())
        async with asyncio.timeout(5):
            while reads < 2:  # the full read, then the one that covers a write before the stream began watching
                await asyncio.sleep(0.01)
        assert await report_deps_heap(http, token, 1, "cold") == 200
        async with asyncio.timeout(5):
            while reads < 3:  # without the wake, the next read would wait for the 60 s fallback
                await asyncio.sleep(0.01)
        await http.post(f"/v1/batches/{batch_id}/cancel", headers=CLIENT)
        events = await asyncio.wait_for(stream, 5)

    assert [(e["state"], e["deps_heap"]) for e in events if e["type"] == "action"] == [
        ("running", None), ("running", "cold"), ("cancelled", "cold"),
    ]


async def test_a_revoked_result_keeps_its_timings_and_deps_heap_only_for_a_cancelled_action(
    http: httpx.AsyncClient, remote_exec_engine: Any
) -> None:
    batch_id = await submit(http, ["a", "b"])
    tokens = {name: await claim_named(http, name) for name in ("a", "b")}
    await http.post(f"/v1/batches/{batch_id}/cancel", headers=CLIENT)
    async with remote_exec_engine.begin() as connection:
        await connection.execute(
            sa.text("UPDATE actions SET state = 'failed' WHERE batch_id = :id AND input_key = :key"),
            {"id": UUID(batch_id), "key": input_key("b")},
        )
    for name in ("a", "b"):
        record = result(name, "failed", "unavailable", deps_heap="local", heap_key="d" * 64)
        assert (await complete(http, tokens[name], record)).status_code == 200

    actions = {a["theory"]: a for a in (await batch(http, batch_id))["actions"]}
    assert [(a["state"], a["deps_heap"], a["heap_key"], a["timings"]) for a in (actions["pkg:a"], actions["pkg:b"])] == [
        ("cancelled", "local", "d" * 64, {"wall": 10}),
        ("failed", None, None, None),
    ]


async def test_a_report_for_another_action_on_a_revoked_lease_is_refused_and_keeps_the_lease(
    http: httpx.AsyncClient,
) -> None:
    batch_id = await submit(http, ["a", "b"])
    token = await claim_named(http, "a")
    await http.post(f"/v1/batches/{batch_id}/cancel", headers=CLIENT)

    assert (await complete(http, token, result("b", "failed", "unavailable"))).status_code == 400
    wrong_spec = result("a", "failed", "unavailable").replace(f"spec={spec('a')}", f"spec={spec('b')}")
    assert (await complete(http, token, wrong_spec)).status_code == 400
    assert (await complete(http, token, result("a", "failed", "unavailable"))).status_code == 200
    action = next(a for a in (await batch(http, batch_id))["actions"] if a["theory"] == "pkg:a")
    assert action["log_sha256"] == "a" * 64


async def test_events_stream_action_states_then_the_batch(http: httpx.AsyncClient, cache: FakeCache) -> None:
    batch_id = await submit(http, ["a"])
    await build(http, cache, "a")

    async with http.stream("GET", f"/v1/batches/{batch_id}/events", headers=CLIENT) as response:
        events = [json.loads(line) async for line in response.aiter_lines() if line]

    assert [(e["type"], e["state"]) for e in events] == [("action", "done"), ("batch", "done")]
    assert events[0]["log_sha256"] == "a" * 64


async def test_events_describe_the_queued_memory_retry_without_a_host_lease(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    batch_id = await submit(http, ["a"])
    token = await claim_named(http, "a")
    path = f"/v1/batches/{batch_id}/events"
    app = create_app(coordinator, coordinator.settings)
    started = asyncio.Event()
    noticed = asyncio.Event()
    retry = {"max_attempts": 3, "cause": "kernel-oom", "max_heap_mb": 12000, "attempt": 1}

    async def observe(scope: Scope, receive: Receive, send: Send) -> None:
        async def capture(message: Message) -> None:
            if message["type"] == "http.response.body" and (body := message.get("body", b"")).strip():
                event = json.loads(body)
                if event["type"] == "action" and event["state"] == "running":
                    started.set()
                if (
                    event["type"] == "action"
                    and event["state"] in ("waiting", "ready")
                    and event.get("memory_retry") == retry
                ):
                    noticed.set()
            await send(message)

        await app(scope, receive, capture)

    async with httpx.AsyncClient(
        transport=httpx.ASGITransport(app=observe), base_url="http://coordinator.test"
    ) as follower:
        following = asyncio.create_task(follower.get(path, headers=CLIENT))
        try:
            await asyncio.wait_for(started.wait(), 5)
            record = result("a", "failed", "memory", memory_cause="kernel-oom", max_heap_mb="12000")
            assert (await complete(http, token, record)).status_code == 200
            await asyncio.wait_for(noticed.wait(), 5)

            token = await claim_named(http, "a", "high")
            assert not coordinator.hosts.leases  # no worker reported a host; the database lease is live
            running = (await batch(http, batch_id))["actions"][0]
            assert (running["state"], running["attempts"], running["memory_retry"]) == ("running", 2, retry)
            assert (await complete(http, token, record)).status_code == 200
            token = await claim_named(http, "a", "high")
            assert (await complete(http, token, record)).status_code == 200
            assert (await asyncio.wait_for(following, 5)).status_code == 200
        finally:
            following.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await following

        response = await follower.get(path, headers=CLIENT)
        action, terminal = (json.loads(line) for line in response.text.splitlines() if line)
        assert action["memory_retry"] is None
        assert action["last_failure"] == "memory"
        assert terminal["state"] == "failed"


@pytest.mark.parametrize("status", ["built", "cached", "failed"])
async def test_batch_status_and_events_retain_execution_times_and_worker(
    http: httpx.AsyncClient, status: str
) -> None:
    batch_id = await submit(http, ["a"])
    action = (await batch(http, batch_id))["actions"][0]
    assert {field: action[field] for field in ("last_claimed_at", "finished_at", "worker")} == {
        "last_claimed_at": None, "finished_at": None, "worker": None,
    }

    before_claim = datetime.now(UTC)
    token = await claim_named(http, "a", worker="w1")
    action = (await batch(http, batch_id))["actions"][0]
    claimed_at = action["last_claimed_at"]
    assert before_claim <= datetime.fromisoformat(claimed_at) <= datetime.now(UTC)
    assert action["worker"] == "w1"
    assert action["finished_at"] is None

    record = result("a", status, "proof" if status == "failed" else None)
    before_complete = datetime.now(UTC)
    assert (await complete(http, token, record)).status_code == 200
    action = (await batch(http, batch_id))["actions"][0]
    assert before_complete <= datetime.fromisoformat(action["finished_at"]) <= datetime.now(UTC)
    assert action["last_claimed_at"] == claimed_at
    assert action["worker"] == "w1"

    assert (await complete(http, token, record)).status_code == 409
    assert (await batch(http, batch_id))["actions"][0] == action
    response = await http.get(f"/v1/batches/{batch_id}/events", headers=CLIENT)
    events = [json.loads(line) for line in response.text.splitlines() if line]
    for field in ("last_claimed_at", "finished_at"):
        assert datetime.fromisoformat(events[0][field]) == datetime.fromisoformat(action[field])
        events[0][field] = action[field]
    assert events[0] == {"type": "action", **action}
    assert events[-1]["type"] == "batch"


async def test_reclaim_replaces_worker_and_clears_previous_finish_time(http: httpx.AsyncClient) -> None:
    batch_id = await submit(http, ["a"])
    first_token = await claim_named(http, "a")
    assert (await complete(http, first_token, result("a", "failed", "publish"))).status_code == 200
    previous = (await batch(http, batch_id))["actions"][0]
    assert previous["finished_at"] is not None

    response = await post_claim(http, {"tier": "standard", "worker": "w2"})
    assert response.status_code == 200
    action = (await batch(http, batch_id))["actions"][0]
    assert datetime.fromisoformat(action["last_claimed_at"]) > datetime.fromisoformat(previous["finished_at"])
    assert action["worker"] == "w2"
    assert action["finished_at"] is None
    assert (await complete(http, first_token, result("a", "built"))).status_code == 409
    assert (await batch(http, batch_id))["actions"][0] == action

    assert (await complete(http, response.json()["attempt_token"], result("a", "built"))).status_code == 200
    action = (await batch(http, batch_id))["actions"][0]
    assert action["worker"] == "w2"
    assert datetime.fromisoformat(action["finished_at"]) >= datetime.fromisoformat(action["last_claimed_at"])


async def test_batch_status_shows_each_actions_phase_timings_and_memory_peaks(http: httpx.AsyncClient) -> None:
    batch_id = await submit(http, ["a", "b"])
    token = await claim_named(http, "a")
    record = result(
        "a", "built", phase_ms="hydrate:812,hol:1500", peak_rss_mb="900", anon_cap_mb="24288", peak_anon_mb="1100"
    )
    assert (await complete(http, token, record)).status_code == 200

    response = await http.get(f"/v1/batches/{batch_id}", headers=CLIENT)
    timings = {a["theory"].removeprefix("pkg:"): a["timings"] for a in response.json()["actions"]}
    assert timings == {
        "a": {"hydrate": 812, "hol": 1500, "wall": 10, "peak-rss-mb": 900, "anon-cap-mb": 24288, "peak-anon-mb": 1100,
              "rebuilt": 1},
        "b": None,
    }


async def test_batch_status_returns_the_stored_spec_digest_for_each_action(
    http: httpx.AsyncClient, coordinator: Coordinator,
) -> None:
    batch_id = await submit(http, ["a", "b"])
    async with coordinator.engine.connect() as conn:
        rows = await conn.execute(
            sa.select(records.action_key, records.action_spec).where(records.action_batch == UUID(batch_id))
        )
        stored = dict(rows.tuples().all())

    status = await batch(http, batch_id)
    assert {action["input_key"]: action["spec_sha256"] for action in status["actions"]} == stored


async def test_batch_status_reads_as_the_batch_s_fields(http: httpx.AsyncClient, coordinator: Coordinator) -> None:
    batch_id = await submit(http, ["a", "b"])
    token = await claim_named(http, "a", worker="w1")
    assert (await complete(http, token, result("a", "built", phase_ms="hol:1500"))).status_code == 200

    status = await coordinator.get(UUID(batch_id))
    assert status is not None
    # As the endpoint encoded asdict(batch) before: through its dict[str, object] response type.
    assert await batch(http, batch_id) == TypeAdapter(dict[str, object]).dump_python(asdict(status), mode="json")


async def test_a_malformed_phase_timing_is_refused(http: httpx.AsyncClient) -> None:
    await submit(http, ["a"])
    token = await claim_named(http, "a")
    assert (await complete(http, token, result("a", "built", phase_ms="hydrate"))).status_code == 400


def test_a_repeated_phase_duration_is_summed() -> None:
    # Releases before 0.14.72 repeat phase names.
    record = result("a", "built", phase_ms="hydrate:5,hol:1500,hydrate:7")
    assert parse_result(record).timings == {"hydrate": 12, "hol": 1500, "wall": 10}


def test_a_repeated_phase_span_keeps_the_earliest_start_and_latest_end() -> None:
    record = result("a", "built", phase_ms="holstart:200,holend:300,holstart:100,holend:250")
    assert parse_result(record).timings == {"holstart": 100, "holend": 300, "wall": 10}


def test_a_wall_phase_beside_wall_ms_is_refused() -> None:
    with pytest.raises(FormatError):
        parse_result(result("a", "built", phase_ms="wall:5"))


def test_a_non_ascii_digit_timing_is_refused() -> None:
    with pytest.raises(FormatError):
        parse_result(result("a", "built", phase_ms="hol:\u00b2"))
    with pytest.raises(FormatError):
        parse_result(result("a", "built", phase_ms="hol:1,hol:\u00b2"))
    with pytest.raises(FormatError):
        parse_result(result("a", "built").replace("wall-ms=10", "wall-ms=\u00b2"))
    with pytest.raises(FormatError):
        parse_result(result("a", "built", peak_anon_mb="\u00b2"))
    with pytest.raises(FormatError):
        parse_result(result("a", "built", anon_cap_mb="\u00b2"))


async def test_events_keep_a_quiet_stream_alive_with_blank_lines(
    coordinator: Coordinator, cache: FakeCache, monkeypatch: pytest.MonkeyPatch
) -> None:
    """While nothing changes, a stream sends blank lines, so a proxy doesn't close it as idle."""
    settings = coordinator.settings.model_copy(update={"events_keepalive_seconds": 0.0})
    polls: list[int] = []
    changes = coordinator.changes

    async def counted(batch: UUID, since: int, held: Any = ()) -> Any:
        polls.append(since)
        return await changes(batch, since, held)

    monkeypatch.setattr(coordinator, "changes", counted)
    transport = httpx.ASGITransport(app=create_app(coordinator, settings))
    async with httpx.AsyncClient(transport=transport, base_url="http://coordinator.test") as http:
        batch_id = await submit(http, ["a"])

        async def follow() -> list[str]:
            async with http.stream("GET", f"/v1/batches/{batch_id}/events", headers=CLIENT) as response:
                return [line async for line in response.aiter_lines()]

        stream = asyncio.create_task(follow())
        while len(polls) < 3:
            await asyncio.sleep(0.01)
        await build(http, cache, "a")
        lines = await stream

    assert "" in lines
    events = [json.loads(line) for line in lines if line]
    assert events[-1] == {"type": "batch", "state": "done", "failure": None}


# The transaction snapshot includes active transactions in other databases.
@pytest.mark.serial
async def test_changes_reads_only_the_actions_written_since_the_last_read(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, remote_exec_engine: Any
) -> None:
    """An event stream's polls read what changed since the previous one, including a write that committed after
    a poll began, and not every action of the batch again."""
    batch_id = UUID(await submit(http, ["a", "b"]))

    def names(changed: tuple[Any, int] | None) -> set[str]:
        assert changed is not None
        return {action.theory for action in changed[0].actions}

    first = await coordinator.changes(batch_id, 0)
    assert first is not None and names(first) == {"pkg:a", "pkg:b"}
    assert names(await coordinator.changes(batch_id, first[1])) == set()

    await build(http, cache, "a")
    async with remote_exec_engine.connect() as late:
        await late.execute(
            sa.text("UPDATE actions SET attempts = 1 WHERE batch_id = :id AND theory = 'pkg:b'"), {"id": batch_id}
        )
        during = await coordinator.changes(batch_id, first[1])  # b's write is uncommitted
        assert during is not None and names(during) == {"pkg:a"}
        await late.commit()
    assert names(await coordinator.changes(batch_id, during[1])) == {"pkg:b"}

    async with remote_exec_engine.begin() as connection:  # many settled actions don't make a poll read more
        await connection.execute(
            sa.text(
                "INSERT INTO actions (batch_id, input_key, ac_key, spec_sha256, theory, remaining_deps, state, tier) "
                "SELECT :id, 'k' || g, 'ac', 's', 'pkg:t' || g, 0, 'done', 'standard' FROM generate_series(1, 20000) g"
            ),
            {"id": batch_id},
        )
        await connection.execute(sa.text("ANALYZE actions"))
    settled = await coordinator.changes(batch_id, 0)
    assert settled is not None
    async with remote_exec_engine.begin() as connection:
        plan = await connection.scalar(
            sa.text(f"EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) {sql.CHANGED_ACTIONS.text}"),
            {"batch_id": batch_id, "since": str(settled[1])},
        )
    assert plan[0]["Plan"]["Actual Rows"] == 0
    assert plan[0]["Plan"]["Shared Hit Blocks"] + plan[0]["Plan"]["Shared Read Blocks"] < 20


@pytest.mark.serial
async def test_event_streams_of_a_large_batch_poll_only_its_changes(
    http: httpx.AsyncClient,
    cache: FakeCache,
    coordinator: Coordinator,
    remote_exec_engine: Any,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Several streams following a batch of 10,000 actions each read the whole batch once, then only the actions
    that change, and still deliver every change."""
    batch_id = await submit(http, ["a", "b"], [("b", "a")])
    async with remote_exec_engine.begin() as connection:
        await connection.execute(
            sa.text(
                "INSERT INTO actions (batch_id, input_key, ac_key, spec_sha256, theory, remaining_deps, state, tier) "
                "SELECT :id, 'k' || g, 'ac', 's', 'pkg:t' || g, 0, 'done', 'standard' FROM generate_series(1, 10000) g"
            ),
            {"id": batch_id},
        )
    reads: list[int] = []
    changes = coordinator.changes

    async def counted(batch: UUID, since: int, held: Any = ()) -> Any:
        changed = await changes(batch, since, held)
        reads.append(0 if changed is None else len(changed[0].actions))
        return changed

    monkeypatch.setattr(coordinator, "changes", counted)

    async def follow() -> list[dict[str, Any]]:
        async with http.stream("GET", f"/v1/batches/{batch_id}/events", headers=CLIENT) as response:
            return [json.loads(line) async for line in response.aiter_lines() if line]

    streams = [asyncio.create_task(follow()) for _ in range(3)]
    while len(reads) < 6:  # each stream's full read and its first poll after it
        await asyncio.sleep(0.01)
    await build(http, cache, "a")
    await build(http, cache, "b")
    for events in await asyncio.gather(*streams):
        last = {e["theory"]: e["state"] for e in events if e["type"] == "action"}
        assert (last["pkg:a"], last["pkg:b"], len(last)) == ("done", "done", 10002)
        assert events[-1] == {"type": "batch", "state": "done", "failure": None}
    assert sorted(reads)[-3:] == [10002] * 3  # one full read per stream
    assert sorted(reads)[-4] <= 2  # the rest read a and b at most


async def test_an_event_stream_outlives_a_failed_read_and_resumes_where_it_was(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A read that finds no free database connection doesn't end the stream, which would make its client follow
    the batch again from the start; the next read starts where the failed one would have and gets what changed."""
    sinces: list[int] = []
    changes = coordinator.changes

    async def flaky(batch: UUID, since: int, held: Any = ()) -> Any:
        sinces.append(since)
        if len(sinces) == 2:  # the stream's first read after the response started
            raise sa.exc.TimeoutError("QueuePool limit of size 50 overflow 0 reached")
        return await changes(batch, since, held)

    monkeypatch.setattr(coordinator, "changes", flaky)
    batch_id = await submit(http, ["a"])

    async def follow() -> list[dict[str, Any]]:
        async with http.stream("GET", f"/v1/batches/{batch_id}/events", headers=CLIENT) as response:
            assert response.status_code == 200
            return [json.loads(line) async for line in response.aiter_lines() if line]

    stream = asyncio.create_task(follow())
    async with asyncio.timeout(5):
        while len(sinces) < 3:
            assert not stream.done(), stream.exception()
            await asyncio.sleep(0.01)
    await build(http, cache, "a")
    events = await asyncio.wait_for(stream, 5)

    assert sinces[0] == 0 and sinces[1] == sinces[2] != 0
    assert [(e["type"], e["state"]) for e in events if e["type"] == "batch" or e["state"] == "done"] == [
        ("action", "done"),
        ("batch", "done"),
    ]


async def test_an_event_stream_keeps_alive_while_its_reads_keep_failing(
    coordinator: Coordinator, cache: FakeCache, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Reads that each fail after longer than the fallback interval, as pool timeouts do while the database is
    overloaded, still leave room for the keepalive lines, so a proxy doesn't close the stream as idle."""
    settings = coordinator.settings.model_copy(
        update={"events_fallback_seconds": 0.05, "events_keepalive_seconds": 0.1}
    )
    failing = True
    changes = coordinator.changes
    calls = 0

    async def slow_failure(batch: UUID, since: int, held: Any = ()) -> Any:
        nonlocal calls
        calls += 1
        if calls > 1 and failing:
            await asyncio.sleep(0.06)
            raise sa.exc.TimeoutError("QueuePool limit of size 50 overflow 0 reached")
        return await changes(batch, since, held)

    monkeypatch.setattr(coordinator, "changes", slow_failure)
    async with httpx.AsyncClient(
        transport=Settled(create_app(coordinator, settings), coordinator), base_url="http://coordinator.test"
    ) as http:
        batch_id = await submit(http, ["a"])
        received: list[str] = []

        async def follow() -> None:
            async with http.stream("GET", f"/v1/batches/{batch_id}/events", headers=CLIENT) as response:
                async for line in response.aiter_lines():
                    received.append(line)

        stream = asyncio.create_task(follow())
        await asyncio.sleep(0.6)
        failing = False
        await build(http, cache, "a")
        await asyncio.wait_for(stream, 5)

    assert received.count("") >= 3
    assert json.loads(received[-1]) == {"type": "batch", "state": "done", "failure": None}


async def test_a_write_wakes_its_batchs_event_streams_and_idle_streams_wait_for_the_fallback(
    coordinator: Coordinator, cache: FakeCache, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A stream reads its batch again as soon as this process writes to it; while nothing is written it waits for
    the fallback read, for other processes' writes, instead of reading every events_poll_seconds."""
    settings = coordinator.settings.model_copy(update={"events_fallback_seconds": 60.0})
    reads = 0
    changes = coordinator.changes

    async def counted(batch: UUID, since: int, held: Any = ()) -> Any:
        nonlocal reads
        reads += 1
        return await changes(batch, since, held)

    monkeypatch.setattr(coordinator, "changes", counted)
    async with httpx.AsyncClient(
        transport=Settled(create_app(coordinator, settings), coordinator), base_url="http://coordinator.test"
    ) as http:
        batch_id = await submit(http, ["a"])

        async def follow() -> list[dict[str, Any]]:
            async with http.stream("GET", f"/v1/batches/{batch_id}/events", headers=CLIENT) as response:
                return [json.loads(line) async for line in response.aiter_lines() if line]

        stream = asyncio.create_task(follow())
        async with asyncio.timeout(5):
            while reads < 2:  # the full read, then the one that covers a write before the stream began watching
                await asyncio.sleep(0.01)
        await asyncio.sleep(0.5)
        assert reads == 2
        await build(http, cache, "a")
        events = await asyncio.wait_for(stream, 5)

    assert events[-1] == {"type": "batch", "state": "done", "failure": None}
    assert coordinator.batch_watchers == {}


@pytest.mark.serial
async def test_a_stream_reads_a_burst_of_writes_at_once_but_steady_writes_at_the_poll_rate(
    coordinator: Coordinator, cache: FakeCache, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The first few writes to a batch reach its stream at once; a batch written to without pause, as a wide build
    is, is read about once every events_poll_seconds, not once per write."""
    settings = coordinator.settings.model_copy(update={
        "events_poll_seconds": 0.5, "events_burst": 3, "events_burst_spacing_seconds": 0.02,
        "events_fallback_seconds": 60.0,
    })
    reads: list[float] = []
    changes = coordinator.changes

    async def counted(batch: UUID, since: int, held: Any = ()) -> Any:
        reads.append(time.monotonic())
        return await changes(batch, since, held)

    monkeypatch.setattr(coordinator, "changes", counted)
    async with httpx.AsyncClient(
        transport=Settled(create_app(coordinator, settings), coordinator), base_url="http://coordinator.test"
    ) as http:
        batch_id = await submit(http, ["a"])

        async def follow() -> None:
            async with http.stream("GET", f"/v1/batches/{batch_id}/events", headers=CLIENT) as response:
                async for _ in response.aiter_lines():
                    pass

        stream = asyncio.create_task(follow())
        async with asyncio.timeout(5):
            while len(reads) < 2:  # the full read, then the one for a write before the stream began watching
                await asyncio.sleep(0.005)
        started = time.monotonic()
        while time.monotonic() - started < 2.0:
            coordinator._batch_changed(UUID(batch_id))
            await asyncio.sleep(0.005)
        during = [t for t in reads[2:] if t >= started]
        # The bucket held one read after the first two: then one every 0.5 s.
        assert during and during[0] - started < 0.2
        assert len(during) <= 1 + 2.0 / 0.5 + 1
        stream.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await stream


async def test_a_request_that_finds_no_free_database_connection_answers_503(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    async def busy(batch: UUID, since: int) -> Any:
        raise sa.exc.TimeoutError("QueuePool limit of size 50 overflow 0 reached")

    monkeypatch.setattr(coordinator, "changes", busy)
    response = await http.get(f"/v1/batches/{uuid4()}/events", headers=CLIENT)

    assert (response.status_code, response.json()) == (503, {"detail": "database busy"})
    assert response.headers["Retry-After"] == "5"


async def test_peak_hint_retention_locks_in_key_order(coordinator: Coordinator) -> None:
    # A heap scan meets b before a; another transaction holds a and then needs b.
    async with coordinator.engine.begin() as connection:
        await connection.execute(sa.text(
            "INSERT INTO peak_hints (package, theory, profile, peak_rss_mb, updated_at) VALUES "
            "('pkg', 'b', 'p', 100, now() - interval '90 days'), "
            "('pkg', 'a', 'p', 100, now() - interval '90 days'), "
            "('pkg', 'a', 'other', 9000, now() - interval '2 days')"
        ))

    def heap_scan(connection: Any) -> None:
        connection.exec_driver_sql("SET LOCAL enable_indexscan = off")
        connection.exec_driver_sql("SET LOCAL enable_bitmapscan = off")

    writer: asyncio.Task[None] | None = None
    try:
        with sql_listener(coordinator.engine.sync_engine, "begin", heap_scan):
            async with coordinator.engine.begin() as blocker:
                pid = await blocker.scalar(sa.text("SELECT pg_backend_pid()"))
                await blocker.execute(sa.text(
                    "SELECT 1 FROM peak_hints WHERE package = 'pkg' AND theory = 'a' AND profile = 'p' FOR UPDATE"
                ))
                writer = asyncio.create_task(coordinator.delete_expired())
                async with asyncio.timeout(5), coordinator.engine.connect() as observer:
                    await observer.execution_options(isolation_level="AUTOCOMMIT")
                    await blocked_by(observer, pid)
                # This forms a deadlock if the writer locked b before waiting for a.
                await blocker.execute(sa.text(
                    "UPDATE peak_hints SET peak_rss_mb = 6000, updated_at = now() "
                    "WHERE package = 'pkg' AND theory = 'b' AND profile = 'p'"
                ))
                await blocker.execute(sa.text(
                    "UPDATE peak_hints SET updated_at = now() "
                    "WHERE package = 'pkg' AND theory = 'a' AND profile = 'p'"
                ))
            await asyncio.wait_for(writer, 5)
    finally:
        if writer is not None:
            writer.cancel()
            await asyncio.gather(writer, return_exceptions=True)

    async with coordinator.engine.connect() as connection:
        hints = await connection.execute(sa.text(
            "SELECT theory, profile, peak_rss_mb, updated_at > now() - interval '1 day' "
            "FROM peak_hints ORDER BY theory, profile"
        ))
        assert list(hints) == [("a", "other", 9000, False), ("a", "p", 100, True), ("b", "p", 6000, True)]


async def test_submit_refreshes_only_matching_old_unlocked_hints(
    http: httpx.AsyncClient, coordinator: Coordinator,
) -> None:
    async with coordinator.engine.begin() as seed:
        before = list(await seed.execute(sa.text(
            "INSERT INTO peak_hints (package, theory, profile, peak_rss_mb, updated_at) VALUES "
            "('pkg', 'a', 'p', 2000, now() - interval '20 days'), "
            "('pkg', 'b', 'p', 100, now() - interval '31 days'), "
            "('pkg', 'c', 'p', 100, now() - interval '1 day'), "
            "('pkg', 'unsubmitted', 'p', 100, now() - interval '20 days'), "
            "('pkg', 'b', 'other', 100, now() - interval '20 days') "
            "RETURNING theory, profile, updated_at"
        )))
    async with coordinator.engine.begin() as hold:
        await hold.execute(sa.text("SELECT 1 FROM peak_hints WHERE theory = 'a' FOR UPDATE"))
        async with asyncio.timeout(5):
            batch_id = await submit(http, ["a", "b", "c"], profile="p")

    await coordinator.delete_expired()
    async with coordinator.engine.connect() as conn:
        for theory, profile, old in before:
            updated = await conn.scalar(
                sa.select(records.peak_updated_at).where(
                    records.peak_theory == theory, records.peak_profile == profile,
                )
            )
            if theory == "b" and profile == "p":
                assert updated > old
            else:
                assert updated == old
        assert await conn.scalar(sa.text(
            "SELECT tier FROM actions WHERE batch_id = :batch AND theory = 'pkg:a'"
        ), {"batch": UUID(batch_id)}) == "high"


async def test_submit_returns_committed_batch_if_hint_refresh_fails(
    http: httpx.AsyncClient, coordinator: Coordinator, caplog: pytest.LogCaptureFixture,
) -> None:
    async with coordinator.engine.begin() as conn:
        await conn.execute(sa.text(
            "INSERT INTO peak_hints (package, theory, profile, peak_rss_mb, updated_at) "
            "VALUES ('pkg', 'a', 'default', 2000, now() - interval '20 days')"
        ))

    def fail_refresh(
        _conn: Connection, _cursor: DBAPICursor, _statement: str, _params: tuple[str, ...],
        context: ExecutionContext, _executemany: bool,
    ) -> None:
        if context.compiled is not None and context.compiled.statement is sql.REFRESH_PEAK_HINTS:
            raise sa.exc.TimeoutError("refresh timeout")

    with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", fail_refresh):
        batch_id = await submit(http, ["a"])
    assert f"could not refresh peak hints for batch {batch_id}" in caplog.text
    assert await states(http, batch_id) == {"a": "ready"}


async def test_retention_deletes_old_terminal_batches_and_stale_hints(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, remote_exec_engine: Any
) -> None:
    old_done = await submit(http, ["a"])
    await build(http, cache, "a")
    recent_done = await submit(http, [])
    async with remote_exec_engine.begin() as connection:
        await connection.execute(
            sa.text("UPDATE batches SET created_at = now() - interval '30 days' WHERE id <> :recent"),
            {"recent": UUID(recent_done)},
        )
        await connection.execute(sa.text("UPDATE peak_hints SET updated_at = now() - interval '90 days'"))

    await coordinator.sweep()

    assert (await http.get(f"/v1/batches/{old_done}", headers=CLIENT)).status_code == 404
    assert (await batch(http, recent_done))["state"] == "done"
    async with remote_exec_engine.connect() as connection:
        assert await connection.scalar(sa.text("SELECT count(*) FROM peak_hints")) == 0
        assert await connection.scalar(sa.text("SELECT count(*) FROM actions")) == 0


@pytest.mark.parametrize("value", ["0", "-1", "later", "nan", "inf", "1e999", ""])
async def test_submit_rejects_an_invalid_batch_deadline(http: httpx.AsyncClient, value: str) -> None:
    response = await http.post("/v1/batches", content=batch_text(["a"]), params={"deadline_s": value}, headers=CLIENT)
    assert response.status_code == 422, response.text


@pytest.mark.parametrize(("seconds", "expected"), [(None, None), ("2.5", 2.5), ("50000", 43200)])
async def test_submit_stores_a_clamped_batch_deadline_and_keeps_it_on_retry(
    http: httpx.AsyncClient, remote_exec_engine: AsyncEngine, seconds: str | None, expected: float | None,
) -> None:
    batch_id = uuid4()
    headers = CLIENT | {"Holbuild-Batch-Id": str(batch_id)}
    params = {} if seconds is None else {"deadline_s": seconds}
    body = batch_text(["a"])
    assert (await http.post("/v1/batches", content=body, params=params, headers=headers)).status_code == 201
    assert (await http.post("/v1/batches?deadline_s=200", content=body, headers=headers)).status_code == 201
    async with remote_exec_engine.connect() as conn:
        delta = await conn.scalar(sa.select(records.batch_deadline - records.batch_created)
                                  .where(records.batch_id == batch_id))
    assert delta == (None if expected is None else timedelta(seconds=expected))


async def test_batch_deadline_default_shadows_ready_and_running_batches_without_revoking(
    http: httpx.AsyncClient, coordinator: Coordinator, caplog: pytest.LogCaptureFixture,
) -> None:
    running = await submit(http, ["a"], deadline_s=60)
    token = await claim_named(http, "a")
    ready = await submit(http, ["b"], deadline_s=60)
    async with coordinator.engine.begin() as conn:
        created = sa.func.now() - timedelta(seconds=61)
        await conn.execute(records.batches.update().values(
            created_at=created, deadline_at=created + timedelta(seconds=60),
        ))
        await conn.execute(records.attempts.update().values(leased_at=created + timedelta(seconds=4)))

    with caplog.at_level(logging.INFO):
        await coordinator.fail_overdue()
        await coordinator.fail_overdue()
    shadow = [line for line in caplog.messages if line.startswith("would-fail ")]
    assert len(shadow) == 2
    assert any(f"batch_id={ready} deadline_s=60" in line and "queue_startup_overran=True" in line for line in shadow)
    assert any(f"batch_id={running} deadline_s=60" in line and "queue_startup_overran=False" in line for line in shadow)
    assert await states(http, ready) == {"b": "ready"}
    assert await states(http, running) == {"a": "running"}
    assert (await http.post(f"/v1/work/{token}/heartbeat", headers=WORKER)).status_code == 200


@pytest.mark.parametrize("rollback", [False, True])
async def test_enforced_batch_deadline_revokes_a_lease_and_cancels_an_interrupted_retry_at_startup(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, rollback: bool,
) -> None:
    batch_id = await submit(http, ["a", "b"], deadline_s=60)
    running = await claim_named(http, "a")
    burst = await claim(http, tier="high", also_claim=["standard"])
    assert burst is not None and burst["theory"] == "pkg:b"
    response = await complete(http, burst["attempt_token"], result("b", "failed", "unavailable", detail="interrupted"))
    assert response.status_code == 200, response.text
    before = await batch(http, batch_id)
    assert [(a["state"], a["attempts"]) for a in before["actions"]] == [("running", 1), ("ready", 0)]
    async with coordinator.engine.begin() as conn:
        created = sa.func.now() - timedelta(seconds=61)
        await conn.execute(records.batches.update().values(
            created_at=created, deadline_at=created + timedelta(seconds=60),
        ))

    settings = coordinator.settings.model_copy(update={"enforce_batch_deadlines": True})
    restarted = Coordinator(coordinator.engine, coordinator.cache, settings)
    sweep = restarted.sweep
    pause_sweep = asyncio.Event()
    monkeypatch.setattr(restarted, "sweep", pause_sweep.wait)
    app = create_app(restarted, settings)
    async with (
        app.router.lifespan_context(app),
        httpx.AsyncClient(transport=Settled(app, restarted), base_url="http://coordinator.test") as after,
    ):
        assert await claim(after, tier="high", also_claim=["standard"]) is None
        assert (await after.post(f"/v1/work/{running}/heartbeat", headers=WORKER)).status_code == 409
        assert await states(after, batch_id) == {"a": "cancelled", "b": "cancelled"}
        if rollback:
            shadow_settings = settings.model_copy(update={"enforce_batch_deadlines": False})
            shadow = Coordinator(coordinator.engine, coordinator.cache, shadow_settings)
            await shadow.record_startup()
            sweep = shadow.sweep
            await sweep()
            cancelling = await batch(after, batch_id)
            assert cancelling["state"] == "running"
            assert cancelling["failure"] == "deadline: still running after 60 s"
        async with restarted.engine.begin() as conn:
            await conn.execute(records.leases.update().values(expires_at=sa.func.now() - timedelta(seconds=120)))
        await sweep()
        final = await batch(after, batch_id)
        assert final["state"] == "failed"
        assert final["failure"] == "deadline: still running after 60 s"


async def test_batches_past_the_deadline_fail_and_then_expire(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: Any
) -> None:
    # A high-tier action no worker takes would keep its batch running forever.
    overdue = await submit(http, ["a", "b"])
    token = await claim_named(http, "a")
    current = await submit(http, ["c"])
    async with remote_exec_engine.begin() as connection:
        await connection.execute(
            sa.text("UPDATE batches SET created_at = now() - interval '13 hours' WHERE id = :id"), {"id": UUID(overdue)}
        )

    await coordinator.sweep()

    # Running still, until the worker running a reports the log of what it stopped.
    status = await batch(http, overdue)
    assert (status["state"], status["failure"]) == ("running", "deadline: still running after 12 h")
    assert await states(http, overdue) == {"a": "cancelled", "b": "cancelled"}
    assert (await http.post(f"/v1/work/{token}/heartbeat", headers=WORKER)).status_code == 409
    record = result("a", "failed", "unavailable").replace("log=" + "a" * 64, "log=" + "b" * 64)
    assert (await complete(http, token, record)).status_code == 200
    await coordinator.sweep()

    status = await batch(http, overdue)
    assert (status["state"], status["failure"]) == ("failed", "deadline: still running after 12 h")
    action = next(a for a in status["actions"] if a["theory"] == "pkg:a")
    assert (action["state"], action["last_failure"], action["log_sha256"]) == ("cancelled", "deadline", "b" * 64)
    assert (await batch(http, current))["state"] == "running"

    async with remote_exec_engine.begin() as connection:
        await connection.execute(
            sa.text("UPDATE batches SET created_at = now() - interval '30 days' WHERE id = :id"), {"id": UUID(overdue)}
        )
    await coordinator.sweep()
    assert (await http.get(f"/v1/batches/{overdue}", headers=CLIENT)).status_code == 404


async def test_a_client_following_a_batch_past_the_deadline_gets_the_stopped_actions_log_before_its_end(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: Any
) -> None:
    overdue = await submit(http, ["a"])
    token = await claim_named(http, "a")

    async def follow() -> list[dict[str, Any]]:
        async with http.stream("GET", f"/v1/batches/{overdue}/events", headers=CLIENT) as response:
            return [json.loads(line) async for line in response.aiter_lines() if line]

    stream = asyncio.create_task(follow())
    await asyncio.sleep(0.2)
    async with remote_exec_engine.begin() as connection:
        await connection.execute(
            sa.text("UPDATE batches SET created_at = now() - interval '13 hours' WHERE id = :id"), {"id": UUID(overdue)}
        )
    await coordinator.sweep()
    await asyncio.sleep(0.2)
    record = result("a", "failed", "unavailable").replace("log=" + "a" * 64, "log=" + "b" * 64)
    assert (await complete(http, token, record)).status_code == 200
    await coordinator.sweep()
    events = await asyncio.wait_for(stream, 10)

    seen = [(e["state"], e["last_failure"], e["log_sha256"]) if e["type"] == "action" else (e["state"], e["failure"])
            for e in events]
    assert seen == [
        ("running", None, None),
        ("cancelled", "deadline", None),
        ("cancelled", "deadline", "b" * 64),
        ("failed", "deadline: still running after 12 h"),
    ]


async def test_a_batch_past_the_deadline_ends_once_its_revoked_leases_expire(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: Any
) -> None:
    """A worker that never reports holds the batch only for a lease's length."""
    overdue = await submit(http, ["a"])
    await claim_named(http, "a")
    async with remote_exec_engine.begin() as connection:
        await connection.execute(
            sa.text("UPDATE batches SET created_at = now() - interval '13 hours' WHERE id = :id"), {"id": UUID(overdue)}
        )
    await coordinator.sweep()
    await coordinator.sweep()
    assert (await batch(http, overdue))["state"] == "running"

    async with remote_exec_engine.begin() as connection:
        await connection.execute(
            sa.text("UPDATE leases SET expires_at = now() - make_interval(secs => :s)"),
            {"s": coordinator.settings.lease_seconds},
        )
    await coordinator.sweep()
    status = await batch(http, overdue)
    assert (status["state"], status["failure"]) == ("failed", "deadline: still running after 12 h")
    assert status["actions"][0]["attempts"] == 1


async def test_a_batch_past_the_deadline_cancelled_before_its_workers_report_ends_cancelled(
    http: httpx.AsyncClient, coordinator: Coordinator, remote_exec_engine: Any
) -> None:
    overdue = await submit(http, ["a"])
    token = await claim_named(http, "a")
    async with remote_exec_engine.begin() as connection:
        await connection.execute(
            sa.text("UPDATE batches SET created_at = now() - interval '13 hours' WHERE id = :id"), {"id": UUID(overdue)}
        )
    await coordinator.sweep()
    status = await batch(http, overdue)
    assert (status["state"], status["failure"]) == ("running", "deadline: still running after 12 h")
    action = status["actions"][0]
    assert (action["state"], action["last_failure"]) == ("cancelled", "deadline")

    assert (await http.post(f"/v1/batches/{overdue}/cancel", headers=CLIENT)).json() == {"state": "cancelled"}
    assert (await batch(http, overdue))["state"] == "cancelled"
    assert await states(http, overdue) == {"a": "cancelled"}
    assert (await http.post(f"/v1/work/{token}/heartbeat", headers=WORKER)).status_code == 409


async def test_batch_class_defaults_to_build_and_rejects_unknown_classes(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    await submit(http, ["a"])
    await submit(http, ["b"], **{"class": "run"})
    async with coordinator.engine.connect() as connection:
        rows = await connection.execute(sa.text("SELECT theory, class FROM actions ORDER BY theory"))
        assert list(rows) == [("pkg:a", "build"), ("pkg:b", "run")]
    response = await http.post("/v1/batches?class=other", content=batch_text(["c"]), headers=CLIENT)
    assert response.status_code == 422


async def test_run_batches_reject_dependency_edges_before_storing_actions(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    response = await http.post(
        "/v1/batches?class=run", content=batch_text(["a", "b"], [("b", "a")]), headers=CLIENT
    )
    assert response.status_code == 400
    assert "dependency edges are not allowed" in response.json()["detail"]
    async with coordinator.engine.connect() as connection:
        assert await connection.scalar(sa.text("SELECT count(*) FROM batches")) == 0
    await submit(http, ["a", "b"], [("b", "a")])


async def test_builds_beat_older_runs_across_all_accepted_tiers(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    await submit(http, ["run"], **{"class": "run"})
    async with coordinator.engine.begin() as connection:
        await connection.execute(sa.text("UPDATE actions SET tier = 'high'"))
    await submit(http, ["build"])
    body = {"tier": "high", "also_claim": ["standard"], "worker": "w"}
    assert (await post_claim(http, body)).json()["theory"] == "pkg:build"
    body["worker"] = "w2"
    assert (await post_claim(http, body)).json()["theory"] == "pkg:run"


async def test_run_slots_span_batches_and_free_on_completion(http: httpx.AsyncClient, coordinator: Coordinator) -> None:
    coordinator.settings.run_slots = 2
    for name in ("a", "b", "c"):
        await submit(http, [name], **{"class": "run"})
    token = await claim_named(http, "a")
    await claim_named(http, "b")
    assert await claim(http) is None
    assert (await complete(http, token, result("a", "built"))).status_code == 200
    await claim_named(http, "c")


async def test_run_floor_precedes_builds_then_keeps_the_idle_run_fallback(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    coordinator.settings.run_floor = 1
    coordinator.settings.run_slots = 2
    await submit(http, ["build"])
    await submit(http, ["run-a", "run-b", "run-c"], **{"class": "run"})
    token = await claim_named(http, "run-a")
    await claim_named(http, "build")
    await claim_named(http, "run-b")
    assert await claim(http) is None
    await complete(http, token, result("run-a", "built"))
    await claim_named(http, "run-c")


@pytest.mark.parametrize("run_slots", [0, 2])
async def test_run_floor_is_clamped_to_run_slots(
    http: httpx.AsyncClient, coordinator: Coordinator, run_slots: int
) -> None:
    coordinator.settings.run_floor = 5
    coordinator.settings.run_slots = run_slots
    await submit(http, ["build"])
    await submit(http, ["run-a", "run-b", "run-c"], **{"class": "run"})
    for name in ["run-a", "run-b"][:run_slots]:
        await claim_named(http, name)
    await claim_named(http, "build")
    assert await claim(http) is None


@pytest.mark.parametrize("floor", [1, 5])
async def test_concurrent_coordinators_recheck_the_run_floor_under_the_admission_lock(
    http: httpx.AsyncClient, coordinator: Coordinator, floor: int
) -> None:
    coordinator.settings.run_floor = floor
    coordinator.settings.run_slots = 2
    replica = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    await submit(http, [f"build{i}" for i in range(24)])
    for i in range(4):
        await submit(http, [f"run{i}"], **{"class": "run"})
    claims = await asyncio.gather(*((coordinator, replica)[i % 2].claim(["standard"], f"w{i}") for i in range(12)))
    assert all(c is not None for c in claims)
    assert sum(c.theory.startswith("pkg:run") for c in claims if c is not None) == min(floor, 2)


@pytest.mark.parametrize("runs", ["absent", "other-tier", "floor-full"])
async def test_run_floor_precheck_keeps_build_claims_off_the_admission_lock(
    http: httpx.AsyncClient, coordinator: Coordinator, runs: str
) -> None:
    coordinator.settings.run_floor = 4
    if runs != "absent":
        await submit(http, [f"run{i:03}" for i in range(200)], **{"class": "run"})
        if runs == "other-tier":
            async with coordinator.engine.begin() as connection:
                await connection.execute(sa.text("UPDATE actions SET tier = 'high'"))
        else:
            for i in range(4):
                await claim_named(http, f"run{i:03}")
    await submit(http, ["build"])

    def before_execute(_: object, __: object, statement: str, *args: object) -> None:
        assert "pg_advisory_xact_lock" not in statement

    async with coordinator.engine.begin() as blocker:
        await blocker.execute(sa.text("SELECT pg_advisory_xact_lock(1752132706, 1)"))
        with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", before_execute):
            await asyncio.wait_for(claim_named(http, "build"), 2)


async def test_run_claims_reuse_a_recent_none_until_a_run_is_made_ready(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    coordinator.settings.run_floor = 4
    coordinator.settings.claim_ranking_seconds = 3600
    asked = 0

    def before_execute(_: object, __: object, statement: str, *args: object) -> None:
        nonlocal asked
        asked += "WHERE state = 'ready' AND class = 'run'" in statement

    await submit(http, ["build-a", "build-b"])
    with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", before_execute):
        await claim_named(http, "build-a")
        assert asked == 1
        await claim_named(http, "build-b")
        assert asked == 1
        await submit(http, ["build-c"])
        await submit(http, ["run"], **{"class": "run"})
        await claim_named(http, "run")


async def test_run_claims_keep_no_none_read_across_a_run_made_ready(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    # A run made ready while the read is in flight, after its snapshot: that "none" is already stale.
    coordinator.settings.run_floor = 4
    coordinator.settings.claim_ranking_seconds = 3600
    asked = 0

    def after_execute(_: object, __: object, statement: str, *args: object) -> None:
        nonlocal asked
        if "WHERE state = 'ready' AND class = 'run'" in statement:
            asked += 1
            if asked == 1:
                coordinator._runs_changed()

    await submit(http, ["build-a", "build-b"])
    with sql_listener(coordinator.engine.sync_engine, "after_cursor_execute", after_execute):
        await claim_named(http, "build-a")
        await claim_named(http, "build-b")
        assert asked == 2


async def test_run_claims_go_past_the_floor_to_the_cap_and_take_a_freed_slot(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    # The floor's "none" (its slot is taken) must not stand for the cap's.
    coordinator.settings.run_floor = 1
    coordinator.settings.run_slots = 3
    coordinator.settings.claim_ranking_seconds = 3600
    await submit(http, ["run-a", "run-b", "run-c", "run-d"], **{"class": "run"})
    token = await claim_named(http, "run-a")
    await claim_named(http, "run-b")
    await claim_named(http, "run-c")
    assert await claim(http) is None
    assert (await complete(http, token, result("run-a", "built"))).status_code == 200
    await claim_named(http, "run-d")


async def test_run_claims_take_the_slot_an_expired_run_lease_freed(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    coordinator.settings.run_floor = 1
    coordinator.settings.run_slots = 1
    coordinator.settings.claim_ranking_seconds = 3600
    await submit(http, ["run-a", "run-b"], **{"class": "run"})
    await claim_named(http, "run-a")
    assert await claim(http) is None
    await backdate_leases(coordinator.engine)
    await coordinator.expire_leases()
    assert await claim(http) is not None


async def test_run_claims_read_again_once_a_none_is_older_than_the_ranking_ttl(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    # A slot freed out of this process's sight (another replica, a cancel) is seen once the TTL passes.
    coordinator.settings.run_floor = 1
    coordinator.settings.run_slots = 1
    coordinator.settings.claim_ranking_seconds = 0.2
    await submit(http, ["run-a", "run-b"], **{"class": "run"})
    await claim_named(http, "run-a")
    assert await claim(http) is None
    async with coordinator.engine.begin() as connection:
        await connection.execute(sa.text("UPDATE actions SET state = 'cancelled' WHERE theory = 'pkg:run-a'"))
    await asyncio.sleep(0.3)
    await claim_named(http, "run-b")


@pytest.mark.parametrize("floor", [0, 4])
async def test_run_admission_waiters_leave_connections_for_heartbeats_and_completions(
    http: httpx.AsyncClient, coordinator: Coordinator, floor: int
) -> None:
    await submit(http, ["build"])
    token = await claim_named(http, "build")
    await submit(http, ["run"], **{"class": "run"})
    coordinator.settings.run_floor = floor
    original_engine = coordinator.engine
    engine = create_async_engine(original_engine.url, pool_size=2, max_overflow=0, pool_timeout=0.2)
    coordinator.engine = engine
    acquiring = asyncio.Event()

    def before_execute(_: object, __: object, statement: str, *args: object) -> None:
        if "pg_advisory_xact_lock" in statement:
            acquiring.set()

    waiters: list[asyncio.Task[Any]] = []
    sa.event.listen(engine.sync_engine, "before_cursor_execute", before_execute)
    try:
        async with original_engine.begin() as blocker:
            await blocker.execute(sa.text("SELECT pg_advisory_xact_lock(1752132706, 1)"))
            waiters = [asyncio.create_task(coordinator.claim(["standard"], f"w{i}")) for i in range(20)]
            await asyncio.wait_for(acquiring.wait(), 2)
            assert await asyncio.wait_for(coordinator.heartbeat(UUID(token)), 2)
            assert await asyncio.wait_for(coordinator.complete(UUID(token), parse_result(result("build", "built"))), 2)
            for waiter in waiters:
                waiter.cancel()
            await asyncio.gather(*waiters, return_exceptions=True)
        # Cancellation released the admission gate and its transaction.
        claimed = await asyncio.wait_for(coordinator.claim(["standard"], "after-cancel"), 2)
        assert claimed is not None and claimed.theory == "pkg:run"
    finally:
        for waiter in waiters:
            waiter.cancel()
        await asyncio.gather(*waiters, return_exceptions=True)
        coordinator.engine = original_engine
        sa.event.remove(engine.sync_engine, "before_cursor_execute", before_execute)
        await engine.dispose()


@pytest.mark.parametrize("floor", [0, 1])
@pytest.mark.parametrize("cross_replica", [False, True])
async def test_a_disconnected_run_admission_waiter_leases_nothing(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, floor: int, cross_replica: bool
) -> None:
    coordinator.settings.run_floor = floor
    batch_id = await submit(http, ["run"], **{"class": "run"})
    acquiring = asyncio.Event()
    disconnected = False
    admission = coordinator.run_admission
    acquire = admission.acquire

    async def queued() -> bool:
        acquiring.set()
        return await acquire()

    def before_execute(_: object, __: object, statement: str, *args: object) -> None:
        if "pg_advisory_xact_lock" in statement:
            assert cross_replica, "disconnected waiter took a database admission turn"
            acquiring.set()

    def unexpected_lease(*args: Any, **kwargs: Any) -> None:
        pytest.fail("disconnected waiter tried to lease a run action")

    async def gone() -> bool:
        return disconnected

    monkeypatch.setattr(coordinator, "_lease", unexpected_lease)
    engine = coordinator.engine.sync_engine
    async with asyncio.TaskGroup() as claims, contextlib.AsyncExitStack() as listener:
        async with contextlib.AsyncExitStack() as hold:
            if cross_replica:
                blocker = await hold.enter_async_context(coordinator.engine.begin())
                await blocker.execute(sa.text("SELECT pg_advisory_xact_lock(1752132706, 1)"))
            else:
                await hold.enter_async_context(admission)
                monkeypatch.setattr(admission, "acquire", queued)
            listener.enter_context(sql_listener(engine, "before_cursor_execute", before_execute))
            waiting = claims.create_task(coordinator.claim(["standard"], "waiting", 30, gone))
            await asyncio.wait_for(acquiring.wait(), 5)
            assert not waiting.done()
            disconnected = True
        assert await asyncio.wait_for(waiting, 5) is None
    assert await states(http, batch_id) == {"run": "ready"}


@pytest.mark.parametrize("floor", [0, 1])
async def test_fallback_run_admission_retries_a_build_made_ready_by_another_replica(
    http: httpx.AsyncClient, coordinator: Coordinator, floor: int
) -> None:
    coordinator.settings.run_floor = floor
    coordinator.settings.run_slots = 2
    coordinator.settings.claim_ranking_seconds = 60
    if floor:
        await submit(http, ["running"], **{"class": "run"})
        await claim_named(http, "running")
    run_batch = await submit(http, ["run"], **{"class": "run"})
    replica = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    acquiring = asyncio.Event()

    def before_execute(_: object, __: object, statement: str, *args: object) -> None:
        if "pg_advisory_xact_lock" in statement:
            acquiring.set()

    waiting: asyncio.Task[Any] | None = None
    try:
        async with coordinator.engine.begin() as blocker:
            await blocker.execute(sa.text("SELECT pg_advisory_xact_lock(1752132706, 1)"))
            sa.event.listen(coordinator.engine.sync_engine, "before_cursor_execute", before_execute)
            waiting = asyncio.create_task(coordinator.claim(["standard"], "waiting"))
            await asyncio.wait_for(acquiring.wait(), 2)
            stale = coordinator.rankings[("standard",)]
            assert not stale.ranked
            app = create_app(replica, replica.settings)
            async with httpx.AsyncClient(transport=Settled(app, replica), base_url="http://replica.test") as other:
                await submit(other, ["build"])
            # Another process cannot invalidate this process's cached empty snapshot.
            assert coordinator.rankings[("standard",)] is stale
        claimed = await asyncio.wait_for(waiting, 2)
        assert claimed is not None and claimed.theory == "pkg:build"
        assert await states(http, run_batch) == {"run": "ready"}
    finally:
        if waiting is not None:
            waiting.cancel()
            await asyncio.gather(waiting, return_exceptions=True)
        sa.event.remove(coordinator.engine.sync_engine, "before_cursor_execute", before_execute)
        await replica.released()


async def test_fallback_run_admission_skips_builds_locked_by_other_claimers(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    coordinator.settings.run_floor = 0
    await submit(http, ["build"])
    await submit(http, ["run"], **{"class": "run"})
    async with coordinator.engine.begin() as blocker:
        await blocker.execute(sa.text("SELECT 1 FROM actions WHERE class = 'build' FOR UPDATE"))
        claimed = await asyncio.wait_for(coordinator.claim(["standard"], "waiting"), 2)
        assert claimed is not None and claimed.theory == "pkg:run"


async def test_a_full_run_cap_skips_admission_and_candidate_scans(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    coordinator.settings.run_slots = 1
    coordinator.settings.claim_ranking_seconds = 3600
    await submit(http, ["run-a", "run-b"], **{"class": "run"})
    await claim_named(http, "run-a")
    await coordinator._current_ranking(("standard",))

    def before_execute(_: object, __: object, statement: str, *args: object) -> None:
        assert "pg_advisory_xact_lock" not in statement
        assert "WITH run_capacity" not in statement

    with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", before_execute):
        assert await asyncio.gather(*(claim(http) for _ in range(20))) == [None] * 20


async def test_zero_run_slots_pauses_runs_and_keeps_builds_claimable(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    coordinator.settings.run_slots = 0
    await submit(http, ["run"], **{"class": "run"})
    assert await claim(http) is None
    await submit(http, ["build"])
    await claim_named(http, "build")
    assert await claim(http) is None


async def test_concurrent_claims_on_separate_coordinators_cannot_exceed_run_slots(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    coordinator.settings.run_slots = 2
    replica = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    for i in range(4):
        await submit(http, [f"r{i}a", f"r{i}b", f"r{i}c"], **{"class": "run"})
    claims = await asyncio.gather(*((coordinator, replica)[i % 2].claim(["standard"], f"worker{i}") for i in range(12)))
    assert sum(c is not None for c in claims) == 2
    async with coordinator.engine.connect() as connection:
        assert await connection.scalar(sa.text("SELECT count(*) FROM actions WHERE state = 'running'")) == 2


async def test_a_build_claim_does_not_wait_for_run_admission(http: httpx.AsyncClient, coordinator: Coordinator) -> None:
    await submit(http, ["run"], **{"class": "run"})
    acquiring = asyncio.Event()

    def before_execute(_: object, __: object, statement: str, *args: object) -> None:
        if "pg_advisory_xact_lock" in statement:
            acquiring.set()

    async with coordinator.engine.begin() as blocker:
        await blocker.execute(sa.text("SELECT pg_advisory_xact_lock(1752132706, 1)"))
        sa.event.listen(coordinator.engine.sync_engine, "before_cursor_execute", before_execute)
        waiting = asyncio.create_task(coordinator.claim(["standard"], "run-worker"))
        try:
            await asyncio.wait_for(acquiring.wait(), 2)
            await submit(http, ["build"])
            await asyncio.wait_for(claim_named(http, "build"), 2)
        finally:
            sa.event.remove(coordinator.engine.sync_engine, "before_cursor_execute", before_execute)
            waiting.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await waiting


@pytest.mark.parametrize("failure", ["script", "timeout", "spec-rejected", "internal", "disk", "memory"])
@pytest.mark.parametrize("failed_first", [True, False])
async def test_final_run_failure_is_independent_and_visible_in_events(
    http: httpx.AsyncClient, coordinator: Coordinator, failure: str, failed_first: bool
) -> None:
    coordinator.settings.max_attempts = 1
    batch_id = await submit(http, ["a", "b"], **{"class": "run"})
    if failure == "memory":
        async with coordinator.engine.begin() as connection:
            await connection.execute(sa.text("UPDATE actions SET tier = 'high' WHERE theory = 'pkg:a'"))
    a = await claim_named(http, "a", "high" if failure == "memory" else "standard")
    b = await claim_named(http, "b")
    completions = [(a, result("a", "failed", failure)), (b, result("b", "built"))]
    if not failed_first:
        completions.reverse()
    assert (await complete(http, *completions[0])).status_code == 200
    assert (await batch(http, batch_id))["state"] == "running"
    assert (await complete(http, *completions[1])).status_code == 200
    status = await batch(http, batch_id)
    assert (status["state"], status["failure"]) == ("done", None)
    assert await states(http, batch_id) == {"a": "failed", "b": "done"}
    events = [
        json.loads(line)
        for line in (await http.get(f"/v1/batches/{batch_id}/events", headers=CLIENT)).text.splitlines()
        if line
    ]
    assert next(e for e in events if e.get("theory") == "pkg:a")["last_failure"] == failure
    assert events[-1] == {"type": "batch", "state": "done", "failure": None}


async def test_a_failed_run_without_a_log_gives_its_detail_in_events(http: httpx.AsyncClient) -> None:
    batch_id = await submit(http, ["a"], **{"class": "run"})
    token = await claim_named(http, "a")
    rejected = "the run-loads do not match the run text"
    assert (await complete(http, token, result("a", "failed", "spec-rejected", detail=rejected))).status_code == 200
    events = [
        json.loads(line)
        for line in (await http.get(f"/v1/batches/{batch_id}/events", headers=CLIENT)).text.splitlines()
        if line
    ]
    action = next(e for e in events if e.get("theory") == "pkg:a")
    assert (action["state"], action["last_failure"], action["failure_detail"]) == ("failed", "spec-rejected", rejected)
    assert events[-1] == {"type": "batch", "state": "done", "failure": None}


async def test_a_failure_without_a_log_keeps_the_log_of_an_earlier_attempt(http: httpx.AsyncClient) -> None:
    batch_id = await submit(http, ["a"])
    token = await claim_named(http, "a")
    assert (await complete(http, token, result("a", "failed", "memory", scan_log="3 7"))).status_code == 200
    token = await claim_named(http, "a", tier="high")
    draining = "the worker drained before exec-action finished"
    assert (await complete(http, token, result("a", "failed", "unavailable", detail=draining))).status_code == 200
    action = (await batch(http, batch_id))["actions"][0]
    assert (action["state"], action["last_failure"], action["failure_detail"], action["log_sha256"]) == (
        "ready", "unavailable", draining, "a" * 64
    )
    assert action["scan_log"] == {"primary_end": 3, "trailer_start": 7}
    # A success's log, or its lack of one, replaces it.
    token = await claim_named(http, "a", tier="high")
    built = f"holbuild-action-result-v1\nspec={spec('a')}\ninput-key={input_key('a')}\nstatus=built\nwall-ms=10\n"
    assert (await complete(http, token, built)).status_code == 200
    action = (await batch(http, batch_id))["actions"][0]
    assert (action["state"], action["last_failure"], action["log_sha256"]) == ("done", None, None)
    assert "scan_log" not in action


async def test_expired_run_attempt_fails_only_its_action(http: httpx.AsyncClient, coordinator: Coordinator) -> None:
    coordinator.settings.max_attempts = 2
    batch_id = await submit(http, ["a", "b"], **{"class": "run"})
    token = await claim_named(http, "a")
    assert (await complete(http, token, result("a", "failed", "toolchain", detail="clone failed"))).status_code == 200
    await claim_named(http, "a", worker="w1")
    await backdate_leases(coordinator.engine)
    await coordinator.expire_leases()
    status = await batch(http, batch_id)
    assert status["state"] == "running"
    assert await states(http, batch_id) == {"a": "failed", "b": "ready"}
    assert (status["actions"][0]["last_failure"], status["actions"][0]["failure_detail"]) == ("internal", "w1")
    b = await claim_named(http, "b")
    assert (await complete(http, b, result("b", "built"))).status_code == 200
    assert (await batch(http, batch_id))["state"] == "done"


async def test_run_resubmit_and_deadline_still_end_the_batch(http: httpx.AsyncClient, coordinator: Coordinator) -> None:
    coordinator.settings.max_attempts = 1
    batch_id = await submit(http, ["a", "b"], **{"class": "run"})
    a = await claim_named(http, "a")
    assert (await complete(http, a, result("a", "failed", "input-missing"))).status_code == 200
    status = await batch(http, batch_id)
    assert status["state"] == "failed" and status["failure"].startswith("resubmit:")
    assert await states(http, batch_id) == {"a": "failed", "b": "cancelled"}
    overdue = await submit(http, ["c", "d"], **{"class": "run"})
    async with coordinator.engine.begin() as connection:
        await connection.execute(sa.text("UPDATE batches SET created_at = now() - interval '1 day'"))
    await coordinator.fail_overdue()
    status = await batch(http, overdue)
    assert status["state"] == "failed" and status["failure"].startswith("deadline:")
    assert await states(http, overdue) == {"c": "cancelled", "d": "cancelled"}


async def test_run_memory_failure_uses_the_existing_profile_hint_and_high_tier(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    batch_id = await submit(http, ["a"], profile="scripts", **{"class": "run"})
    a = await claim_named(http, "a")
    assert (await complete(http, a, result("a", "failed", "memory"))).status_code == 200
    assert await claim(http) is None
    a = await claim_named(http, "a", "high")
    assert (await complete(http, a, result("a", "built"))).status_code == 200
    assert (await batch(http, batch_id))["state"] == "done"
    await submit(http, ["a"], profile="scripts", **{"class": "run"})
    await submit(http, ["b"], profile="other", **{"class": "run"})
    await claim_named(http, "b")
    assert await claim(http) is None
    await claim_named(http, "a", "high")


async def test_cached_targets_submitted_for_execution_still_run_and_return_the_new_log(
    http: httpx.AsyncClient, cache: FakeCache,
) -> None:
    # Force/trace clients deliberately submit actions whose entries exist.
    # The coordinator must wait for the worker, including a forced parent.
    cache.keys.update([ac_key("a"), ac_key("b")])
    batch_id = await submit(http, ["a", "b"], [("b", "a")])
    token = await claim_named(http, "a")
    assert await claim(http) is None
    assert await states(http, batch_id) == {"a": "running", "b": "waiting"}
    assert (await complete(http, token, result("a", "built"))).status_code == 200
    token = await claim_named(http, "b")
    record = result("b", "built").replace("log=" + "a" * 64, "log=" + "b" * 64)
    assert (await complete(http, token, record)).status_code == 200
    async with http.stream("GET", f"/v1/batches/{batch_id}/events", headers=CLIENT) as response:
        events = [json.loads(line) async for line in response.aiter_lines() if line]
    actions = {e["theory"]: e for e in events if e["type"] == "action"}
    assert events[-1]["state"] == "done"
    assert actions["pkg:a"]["log_sha256"] == "a" * 64
    assert actions["pkg:b"]["log_sha256"] == "b" * 64
    assert all(a["state"] == "done" and a["attempts"] == 1 for a in actions.values())


async def test_cache_ring_routes_digests_independently_of_configuration_order(coordinator: Coordinator) -> None:
    from remote_exec.cache import cache_nodes, ranked_nodes

    nodes = ["http://one.test/cache", "http://two.test/cache"]
    assert cache_nodes(f" {nodes[0]}///, {nodes[1]}/ {nodes[0]} ") == nodes
    asked: list[str] = []

    def answer(request: httpx.Request) -> httpx.Response:
        asked.append(str(request.url))
        return httpx.Response(200)

    owners = set()
    async with httpx.AsyncClient(transport=httpx.MockTransport(answer)) as client:
        ring = Coordinator(coordinator.engine, client, coordinator.settings)
        for i in range(32):
            digest = input_key(str(i))
            expected = max(nodes, key=lambda node: hashlib.sha256(f"{node}:{digest}".encode()).hexdigest())
            owners.add(expected)
            assert ranked_nodes(nodes, digest) == ranked_nodes(list(reversed(nodes)), digest)
            for order in (nodes, list(reversed(nodes))):
                ring.cache_nodes = order
                assert await ring._check_cache(digest, asyncio.Semaphore(1)) is True
                assert asked[-1] == f"{expected}/ac/{digest}"
    assert owners == set(nodes)
    assert len(asked) == 64  # successful primary reads never contact a backup


@pytest.mark.parametrize("primary", [404, 503, 429, "connection", "timeout"])
@pytest.mark.parametrize("secondary", [200, 404, 503, 403, "connection"])
async def test_cache_ring_read_fallback(
    coordinator: Coordinator, primary: int | str, secondary: int | str, caplog: pytest.LogCaptureFixture
) -> None:
    from remote_exec.cache import ranked_nodes

    digest = input_key("handoff")
    nodes = ["http://one.test", "http://two.test", "http://three.test"]
    ranked = ranked_nodes(nodes, digest)
    asked: list[str] = []

    def answer(request: httpx.Request) -> httpx.Response:
        node = str(request.url).removesuffix(f"/ac/{digest}")
        asked.append(node)
        if node == ranked[0]:
            if primary == "connection":
                raise httpx.ConnectError("unreachable", request=request)
            if primary == "timeout":
                raise httpx.ReadTimeout("timeout", request=request)
            return httpx.Response(primary)
        if secondary == "connection":
            raise httpx.ConnectError("unreachable", request=request)
        return httpx.Response(secondary)

    async with httpx.AsyncClient(transport=httpx.MockTransport(answer)) as client:
        ring = Coordinator(coordinator.engine, client, coordinator.settings)
        ring.cache_nodes = nodes
        result = await ring._check_cache(digest, asyncio.Semaphore(1))
    # A done parent's entry must be there: only 404s from every node count as gone.
    expected = True if secondary == 200 else False if (primary, secondary) == (404, 404) else None
    assert result is expected
    # A miss asks every node; a hit or a refusal stops the walk.
    assert asked == (ranked[:2] if secondary in (200, 403) else ranked)
    if expected is not None:
        assert not caplog.records
    else:
        failed = [status for status in (primary, secondary) if isinstance(status, int) and status != 404]
        if failed:
            assert f"answered {failed[-1]}" in caplog.text
    assert (digest in ring.found_in_cache) == (expected is True)


async def test_cache_ring_does_not_retry_authorization_errors(coordinator: Coordinator) -> None:
    asked = []

    def answer(request: httpx.Request) -> httpx.Response:
        asked.append(request)
        return httpx.Response(401)

    async with httpx.AsyncClient(transport=httpx.MockTransport(answer)) as client:
        ring = Coordinator(coordinator.engine, client, coordinator.settings)
        ring.cache_nodes = ["http://one.test", "http://two.test"]
        assert await ring._check_cache(input_key("secret"), asyncio.Semaphore(1)) is None
    assert len(asked) == 1


def test_coordinator_reexports_phase_report_types() -> None:
    assert coordinator_module.Amount is models.Amount
    assert coordinator_module.PhaseSeconds is models.PhaseSeconds


def test_cache_ring_settings_accept_both_environment_names(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("CACHE_URL", "http://stray.test")
    monkeypatch.delenv("REMOTE_EXEC_CACHE_URL", raising=False)
    monkeypatch.setenv("HOLBUILD_REMOTE_CACHE_URL", "http://one.test/,http://two.test/,http://one.test")
    assert make_settings().cache_url == "http://one.test,http://two.test"
    monkeypatch.setenv("REMOTE_EXEC_CACHE_URL", "http://explicit.test/")
    assert make_settings().cache_url == "http://explicit.test"
    assert make_settings(cache_url="http://argument.test/").cache_url == "http://argument.test"
    monkeypatch.delenv("REMOTE_EXEC_CACHE_URL")
    monkeypatch.delenv("HOLBUILD_REMOTE_CACHE_URL")
    with pytest.raises(ValueError, match="remote cache URL must not be empty"):
        make_settings()


def test_cache_ring_identity_ignores_credentials_but_preserves_request_urls() -> None:
    from remote_exec.cache import cache_nodes, node_identity, ranked_nodes

    bare = ["https://one.test/path", "https://two.test/path"]
    authenticated = [url.replace("://", "://user:pass@") for url in bare]
    assert cache_nodes(",".join([*authenticated, *bare])) == authenticated
    assert node_identity("http://u:p@ss@[::1]:8080/path@name") == "http://[::1]:8080/path@name"
    assert node_identity("http://host?name@value") == "http://host?name@value"
    assert node_identity("http://host#name@value") == "http://host#name@value"
    for i in range(32):
        digest = input_key(str(i))
        assert ranked_nodes(authenticated, digest) == [
            url.replace("://", "://user:pass@") for url in ranked_nodes(bare, digest)
        ]


@pytest.mark.parametrize("action_class", ["build", "run"])
@pytest.mark.parametrize("max_heap_mb", [None, 4096, 16000])
async def test_claim_carries_its_batch_heap_limit(
    http: httpx.AsyncClient, action_class: str, max_heap_mb: int | None
) -> None:
    params = {"class": action_class}
    if max_heap_mb is not None:
        params["max_heap_mb"] = str(max_heap_mb)
    await submit(http, ["A", "B"], **params)
    first, second = await claim(http), await claim(http)
    assert first is not None and second is not None
    assert first["max_heap_mb"] == second["max_heap_mb"] == max_heap_mb


async def test_claim_names_its_batch(http: httpx.AsyncClient) -> None:
    first, second = await submit(http, ["A"]), await submit(http, ["B"])
    claims = [await claim(http), await claim(http)]
    assert {c["theory"]: c["batch_id"] for c in claims if c is not None} == {"pkg:A": first, "pkg:B": second}


@pytest.mark.parametrize("value", ["0", "-1", "bad", "2147483648"])
async def test_submit_rejects_invalid_heap_limit(http: httpx.AsyncClient, value: str) -> None:
    response = await http.post(
        "/v1/batches", params={"max_heap_mb": value}, content=batch_text(["A"]), headers=CLIENT
    )
    assert response.status_code == 422
    assert await claim(http) is None


async def test_priority_precedes_batch_fair_share_and_preserves_equal_priority_turns(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    await submit(http, ["normal"])
    await submit(http, ["p11", "p12", "p13"], priority="1")
    await submit(http, ["p21", "p22"], priority="1")
    await claim_named(http, "p11")
    await claim_named(http, "p21")
    await claim_named(http, "p12")
    await claim_named(http, "p22")
    # Priority still wins with three running actions, ahead of a normal batch with none.
    await claim_named(http, "p13")
    await claim_named(http, "normal")


async def test_normal_build_progresses_while_priority_chain_waits_for_its_parent(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    await submit(http, ["normal1", "normal2"])
    await submit(http, ["parent", "child"], [("child", "parent")], priority="1")
    await claim_named(http, "parent")
    await claim_named(http, "normal1")
    await claim_named(http, "normal2")
    assert await claim(http) is None


async def test_priority_ranks_before_the_memory_tier_but_not_before_the_action_class(
    http: httpx.AsyncClient, remote_exec_engine: Any
) -> None:
    await submit(http, ["high"])
    await submit(http, ["priority"], priority="1")
    await submit(http, ["run"], **{"class": "run", "priority": "100"})
    async with remote_exec_engine.begin() as conn:
        await conn.execute(sa.text("UPDATE actions SET tier = 'high' WHERE theory = 'pkg:high'"))
    for name in ["priority", "high"]:
        response = await post_claim(http, {"tier": "high", "also_claim": ["standard"], "worker": f"w-{name}"})
        assert response.status_code == 200, response.text
        assert response.json()["theory"] == f"pkg:{name}"
    await claim_named(http, "run")


@pytest.mark.parametrize("value", [None, "0", "2147483647"])
async def test_missing_priority_defaults_to_zero_and_valid_values_are_stored(
    http: httpx.AsyncClient, remote_exec_engine: Any, value: str | None
) -> None:
    batch_id = await submit(http, ["a"], **({} if value is None else {"priority": value}))
    async with remote_exec_engine.connect() as conn:
        actual = await conn.scalar(sa.text("SELECT priority FROM batches WHERE id = :id"), {"id": UUID(batch_id)})
    assert actual == (0 if value is None else int(value))


@pytest.mark.parametrize("value", ["-1", "2147483648", "1.5", "urgent", ""])
async def test_invalid_priority_is_rejected(http: httpx.AsyncClient, value: str) -> None:
    response = await http.post("/v1/batches", headers=CLIENT, content=batch_text(["a"]), params={"priority": value})
    assert response.status_code == 422


@pytest.mark.parametrize("ranking_seconds", [0, 3600])
async def test_priority_builds_rank_like_priority_zero_ones_past_the_cap(
    http: httpx.AsyncClient, coordinator: Coordinator, ranking_seconds: float
) -> None:
    """Below the cap priority goes first, counted by fresh rankings and by claims sharing one; at the cap, batches
    take turns by their running builds whatever their priority."""
    coordinator.settings.priority_cap = 2
    coordinator.settings.claim_ranking_seconds = ranking_seconds
    await submit(http, ["n1", "n2", "n3"])
    await submit(http, ["p1", "p2", "p3", "p4"], priority="1")
    for name in ["p1", "p2", "n1", "n2", "p3", "n3", "p4"]:
        await claim_named(http, name)


async def test_a_priority_build_ending_frees_its_cap_slot(http: httpx.AsyncClient, coordinator: Coordinator) -> None:
    """Below the cap again, priority goes first though its batch runs more builds than the normal one."""
    coordinator.settings.priority_cap = 2
    coordinator.settings.claim_ranking_seconds = 0
    await submit(http, ["n1", "n2"])
    await submit(http, ["p1", "p2", "p3"], priority="1")
    p1 = await claim_named(http, "p1")
    await claim_named(http, "p2")
    n1 = await claim_named(http, "n1")
    assert (await complete(http, n1, result("n1", "built"))).status_code == 200
    assert (await complete(http, p1, result("p1", "built"))).status_code == 200
    await claim_named(http, "p3")
    await claim_named(http, "n2")


async def test_concurrent_claims_sharing_a_ranking_take_the_last_cap_slot_once(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    coordinator.settings.priority_cap = 1
    coordinator.settings.claim_ranking_seconds = 3600
    await submit(http, ["n1", "n2"])
    await submit(http, ["p1", "p2"], priority="1")
    await coordinator._current_ranking(("standard",))
    claimed = await asyncio.gather(
        coordinator.claim(["standard"], "first"), coordinator.claim(["standard"], "second")
    )
    assert sorted(c.theory for c in claimed if c is not None) == ["pkg:n1", "pkg:p1"]


async def test_failed_claim_checkout_does_not_consume_a_priority_slot(
    http: httpx.AsyncClient, coordinator: Coordinator,
) -> None:
    coordinator.settings.priority_cap = 1
    coordinator.settings.claim_ranking_seconds = 3600
    coordinator.settings.run_slots = 0
    await submit(http, ["normal"])
    await submit(http, ["urgent"], priority=1)

    async def disconnected() -> bool:
        return True

    assert await coordinator.claim(["standard"], "disconnected", disconnected=disconnected) is None

    def fail_checkout(*_args: object) -> None:
        raise sa.exc.TimeoutError("test pool checkout")

    with sql_listener(coordinator.engine.sync_engine, "checkout", fail_checkout):
        with pytest.raises(sa.exc.TimeoutError, match="test pool checkout"):
            await coordinator.claim(["standard"], "timed-out")
    await claim_named(http, "urgent")


async def test_priority_work_takes_every_slot_when_no_priority_zero_build_is_ready(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    coordinator.settings.priority_cap = 1
    await submit(http, ["parent", "child"], [("child", "parent")])
    await claim_named(http, "parent")
    await submit(http, ["p1", "p2", "p3"], priority="1")
    for name in ["p1", "p2", "p3"]:
        await claim_named(http, name)
    assert await claim(http) is None


async def test_a_capped_priority_build_of_the_high_tier_ranks_like_the_others(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    coordinator.settings.priority_cap = 0
    await submit(http, ["normal"])
    await submit(http, ["priority"], priority="1")
    async with coordinator.engine.begin() as conn:
        await conn.execute(sa.text("UPDATE actions SET tier = 'high' WHERE theory = 'pkg:priority'"))
    body = {"tier": "high", "also_claim": ["standard"], "worker": "w1"}
    assert (await post_claim(http, body)).json()["theory"] == "pkg:normal"
    assert (await post_claim(http, body)).json()["theory"] == "pkg:priority"


async def test_queue_reports_priority_subsets_without_double_counting(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    await submit(http, ["normal"])
    await submit(http, ["p1", "p2", "child"], [("child", "p1")], priority="1")
    await claim_named(http, "p1")
    # Priority run actions count in the tiers, not as priority builds.
    await submit(http, ["run1", "run2"], **{"class": "run", "priority": "1"})
    coordinator.settings.run_floor = 1  # so the next claim takes a run ahead of the ready builds
    await claim_named(http, "run1")
    queue = (await http.get("/v1/queue", headers=CLIENT)).json()
    assert (queue["ready_priority"], queue["running_priority"]) == (1, 1)
    assert queue["priority_cap"] == coordinator.settings.priority_cap
    assert (queue["ready_standard"], queue["running_standard"], queue["waiting"]) == (3, 2, 1)


async def test_responses_are_counted_by_route_and_status_for_the_summary_line(coordinator: Coordinator) -> None:
    app = create_app(coordinator, coordinator.settings)
    async with httpx.AsyncClient(transport=Settled(app, coordinator), base_url="http://coordinator.test") as http:
        batch_id = await submit(http, ["a"])
        await batch(http, batch_id)
        await batch(http, str(uuid4()))
        await http.get("/v1/nothing-here")
    assert app.state.response_counts == {
        ("POST", "/v1/batches", 201): 1,
        ("GET", "/v1/batches/{batch_id}", 200): 1,
        ("GET", "/v1/batches/{batch_id}", 404): 1,
        ("GET", "-", 404): 1,
    }
    assert summary_line(app.state.response_counts, 60.2, 0.8) == (
        "4 responses in 60 s, 0.8 CPU-s, 200.0 ms each: POST /v1/batches 201 1, GET /v1/batches/{batch_id} 200 1, "
        "GET /v1/batches/{batch_id} 404 1, GET - 404 1"
    )
    assert summary_line(Counter(), 60.0, 0.1) == "0 responses in 60 s, 0.1 CPU-s: "


async def test_a_request_that_raised_counts_as_a_500() -> None:
    async def failing(scope: Any, receive: Any, send: Any) -> None:
        raise RuntimeError("boom")

    counts: Counter[tuple[str, str, int]] = Counter()
    with pytest.raises(RuntimeError):
        await CountResponses(failing, counts)({"type": "http", "method": "GET"}, None, None)  # type: ignore[arg-type]
    assert counts == {("GET", "-", 500): 1}


async def test_scan_log_receipt_is_retained_with_the_failed_action(http: httpx.AsyncClient) -> None:
    batch_id = await submit(http, ["a"])
    token = await claim_named(http, "a")
    assert (await complete(http, token, result("a", "failed", "proof", scan_log="3 7"))).status_code == 200
    action = (await batch(http, batch_id))["actions"][0]
    assert action["scan_log"] == {"primary_end": 3, "trailer_start": 7}
    async with http.stream("GET", f"/v1/batches/{batch_id}/events", headers=CLIENT) as response:
        events = [json.loads(line) async for line in response.aiter_lines() if line]
    assert events[0]["scan_log"] == action["scan_log"]


@pytest.mark.parametrize("bounds", ["-1 2", "8 7", "3 12", "0", "word 7"])
def test_invalid_scan_log_receipt(bounds: str) -> None:
    with pytest.raises(FormatError):
        parse_result(result("a", "failed", "proof", scan_log=bounds))
