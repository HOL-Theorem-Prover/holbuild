import asyncio
from collections.abc import AsyncIterator, Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from typing import cast
from uuid import UUID

import httpx
import pytest
import pytest_asyncio
import sqlalchemy as sa
from sqlalchemy.engine import AdaptedConnection, Connection, ExecutionContext
from sqlalchemy.engine.interfaces import DBAPICursor
from sqlalchemy.ext.asyncio import AsyncEngine
from sqlalchemy.pool import AsyncAdaptedQueuePool, ConnectionPoolEntry, PoolProxiedConnection

from helpers import (
    CLIENT,
    WORKER,
    FakeCache,
    ac_key,
    claim,
    complete,
    input_key,
    make_settings,
    post_claim,
    result,
    sql_listener,
    submit,
    watch_batch_turn,
)
from remote_exec.app import create_app
from remote_exec.coordinator import Coordinator
from remote_exec.formats import parse_result


@dataclass(frozen=True)
class Fleet:
    coordinator: Coordinator
    http: httpx.AsyncClient


@pytest_asyncio.fixture
async def fleet(coordinator: Coordinator, cache: FakeCache) -> AsyncIterator[Fleet]:
    settings = make_settings(
        coordinator.engine.url.render_as_string(hide_password=False), cache_url="http://cache.test"
    )
    fleet = Coordinator.from_settings(settings)
    await fleet.cache.aclose()
    fleet.cache = httpx.AsyncClient(base_url=settings.cache_url, transport=httpx.MockTransport(cache.handle_async))
    try:
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=create_app(fleet, settings)), base_url="http://coordinator.test"
        ) as http:
            yield Fleet(fleet, http)
    finally:
        await fleet.aclose()


@dataclass(frozen=True)
class PausedCompletion:
    reached: asyncio.Event
    resume: asyncio.Event


@contextmanager
def hold_built(coordinator: Coordinator, *names: str, until: int = 1) -> Iterator[PausedCompletion]:
    reached, resume = asyncio.Event(), asyncio.Event()
    keys = {input_key(name) for name in names}
    remaining = until

    def before_execute(
        conn: Connection,
        _cursor: DBAPICursor,
        statement: str,
        params: tuple[str, ...],
        _context: ExecutionContext,
        _executemany: bool,
    ) -> None:
        nonlocal remaining
        if "ORDER BY a.input_key FOR UPDATE OF a" in statement and keys.intersection(params):
            remaining -= 1
            if remaining == 0:
                reached.set()
            conn.connection.dbapi_connection.run_async(lambda _: resume.wait())

    with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", before_execute):
        try:
            yield PausedCompletion(reached, resume)
        finally:
            resume.set()


@pytest.mark.parametrize("reply", ["claim", "heartbeat"])
async def test_unheld_cleanup_does_not_hide_a_committed_reply(fleet: Fleet, cache: FakeCache, reply: str) -> None:
    coordinator, http = fleet.coordinator, fleet.http
    hot = await submit(http, ["a", "b"])
    old = await coordinator.claim(["standard"], "returning")
    blocker = await coordinator.claim(["standard"], "building")
    assert old is not None and blocker is not None
    unrelated = await submit(http, ["other"])
    name = blocker.theory.removeprefix("pkg:")
    cache.keys.add(ac_key(name))
    with hold_built(coordinator, name) as paused:
        async with asyncio.timeout(8), asyncio.TaskGroup() as tasks:
            tasks.create_task(coordinator.complete(blocker.attempt_token, parse_result(result(name, "built"))))
            await paused.reached.wait()
            try:
                if reply == "claim":
                    response = await post_claim(http, {"tier": "standard", "worker": "returning"})
                    assert response.status_code == 200 and response.json()["batch_id"] == unrelated
                else:
                    held = await coordinator.claim(["standard"], "returning")
                    assert held is not None and str(held.batch_id) == unrelated
                    response = await http.post(f"/v1/work/{held.attempt_token}/heartbeat", headers=WORKER)
                    assert response.status_code == 200
            finally:
                paused.resume.set()
    await coordinator.released()
    status = await coordinator.get(UUID(hot))
    assert status is not None
    (returned,) = [action for action in status.actions if action.theory == old.theory]
    assert (returned.state, returned.attempts) == ("ready", 0)


@pytest.mark.parametrize("ready", [False, True], ids=["idle", "grant"])
@pytest.mark.parametrize(
    "statement_prefix",
    [
        "SELECT l.attempt_token, l.batch_id FROM leases l",
        "DELETE FROM leases WHERE attempt_token = ",
    ],
    ids=["lookup", "lease-write"],
)
async def test_claim_reply_on_unheld_cleanup_timeout(fleet: Fleet, ready: bool, statement_prefix: str) -> None:
    coordinator, http = fleet.coordinator, fleet.http
    await submit(http, ["old"])
    assert await claim(http, worker="returning") is not None
    new_batch = await submit(http, ["new"]) if ready else None
    failed = False

    def fail_cleanup(
        _conn: Connection,
        _cursor: DBAPICursor,
        statement: str,
        _params: tuple[str, ...],
        _context: ExecutionContext,
        _executemany: bool,
    ) -> None:
        nonlocal failed
        if statement.startswith(statement_prefix):
            failed = True
            raise sa.exc.TimeoutError("test unheld lease cleanup")

    with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", fail_cleanup):
        response = await post_claim(http, {"tier": "standard", "worker": "returning"})
    assert failed
    if ready:
        assert response.status_code == 200 and response.json()["batch_id"] == new_batch
    else:
        assert response.status_code == 503
        assert response.json() == {"detail": "database busy"}


async def test_batch_waiters_leave_connections_for_other_work_and_cancel(
    fleet: Fleet,
    remote_exec_engine: AsyncEngine,
    cache: FakeCache,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    coordinator, http = fleet.coordinator, fleet.http
    roots = [f"root-{i}" for i in range(90)]
    children = [f"child-{i}" for i in range(2810)]
    batch = await submit(http, roots + children, [(child, roots[0]) for child in children])
    claims = []
    for i in range(60):
        grant = await claim(http, worker=f"worker-{i}")
        assert grant is not None
        claims.append(grant)
    assert claims[0]["input_key"] == input_key(roots[0])
    async with remote_exec_engine.begin() as conn:
        hints = sa.table("peak_hints", *(sa.column(name) for name in ("package", "theory", "profile", "peak_rss_mb")))
        await conn.execute(
            hints.insert().values(
                package="pkg",
                theory="unrelated",
                profile="default",
                peak_rss_mb=coordinator.settings.standard_tier_mb + 1,
            )
        )
    await submit(http, ["unrelated"])
    cache.keys.add(ac_key(roots[0]))

    locking_children = asyncio.Event()

    def before_execute(
        _conn: Connection,
        _cursor: DBAPICursor,
        statement: str,
        _params: tuple[str, ...],
        _context: ExecutionContext,
        _executemany: bool,
    ) -> None:
        if "ORDER BY a.input_key FOR UPDATE OF a" in statement:
            locking_children.set()

    async with asyncio.timeout(15), asyncio.TaskGroup() as tasks:
        async with remote_exec_engine.begin() as blocker:
            await blocker.execute(
                sa.text("SELECT 1 FROM actions WHERE batch_id = :batch AND input_key = :key FOR UPDATE"),
                {"batch": UUID(batch), "key": input_key(children[0])},
            )
            with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", before_execute):
                holder = tasks.create_task(complete(http, claims[0]["attempt_token"], result(roots[0], "built")))
                await locking_children.wait()

            batch_id = UUID(batch)
            first_poll = 41
            failed_grants = claims[1:first_poll]
            polling_workers = range(first_poll, len(claims))
            with watch_batch_turn(coordinator, batch_id, monkeypatch, requests=len(failed_grants)) as waiting:
                for grant in failed_grants:
                    name = grant["theory"].removeprefix("pkg:")
                    tasks.create_task(complete(http, grant["attempt_token"], result(name, "failed", "internal")))
                await waiting.wait()
            with watch_batch_turn(coordinator, batch_id, monkeypatch) as waiting:
                cancel = tasks.create_task(http.post(f"/v1/batches/{batch}/cancel", headers=CLIENT))
                await waiting.wait()
            pool = cast(AsyncAdaptedQueuePool, coordinator.engine.pool)
            assert pool.checkedout() == 1
            with watch_batch_turn(coordinator, batch_id, monkeypatch, requests=len(polling_workers)) as waiting:
                polls = [
                    tasks.create_task(post_claim(http, {"tier": "standard", "worker": f"worker-{i}"}))
                    for i in polling_workers
                ]
                await waiting.wait()
                assert all(response.status_code in {200, 204} for response in await asyncio.gather(*polls))
            assert pool.checkedout() == 1

            other = await claim(http, "high", worker="unrelated-worker")
            assert other is not None and other["theory"] == "pkg:unrelated"
            token = other["attempt_token"]
            assert (await http.post(f"/v1/work/{token}/heartbeat", headers=WORKER)).status_code == 200
            assert (await complete(http, token, result("unrelated", "built"))).status_code == 200
            assert not cancel.done()

    assert holder.result().status_code == 200
    assert cancel.result().status_code == 200
    assert cancel.result().json() == {"state": "cancelled"}
    stopped = await http.get(f"/v1/batches/{batch}", headers=CLIENT)
    assert {a["state"] for a in stopped.json()["actions"]} == {"done", "cancelled"}
    assert (await http.post(f"/v1/work/{claims[-1]['attempt_token']}/heartbeat", headers=WORKER)).status_code == 409


async def test_cancel_runs_before_later_successful_completions(
    fleet: Fleet,
    cache: FakeCache,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    coordinator, http = fleet.coordinator, fleet.http
    names = ["first", "parallel", "late"]
    batch = UUID(await submit(http, names))
    grants = {}
    for _ in names:
        grant = await claim(http)
        assert grant is not None
        grants[grant["theory"].removeprefix("pkg:")] = UUID(grant["attempt_token"])
    cache.keys.update(ac_key(name) for name in names)

    async def built(name: str) -> bool:
        return await coordinator.complete(grants[name], parse_result(result(name, "built")))

    with hold_built(coordinator, "first") as paused:
        async with asyncio.timeout(10), asyncio.TaskGroup() as tasks:
            first = tasks.create_task(built("first"))
            await paused.reached.wait()
            try:
                assert await built("parallel")
                with watch_batch_turn(coordinator, batch, monkeypatch) as waiting:
                    cancel = tasks.create_task(coordinator.cancel(batch))
                    await waiting.wait()
                with watch_batch_turn(coordinator, batch, monkeypatch) as waiting:
                    late = tasks.create_task(built("late"))
                    await waiting.wait()
                    assert not late.done()
            finally:
                paused.resume.set()
    assert first.result()
    assert cancel.result() == "cancelled"
    status = await coordinator.get(batch)
    assert status is not None
    assert {action.theory: action.state for action in status.actions} == {
        "pkg:first": "done",
        "pkg:parallel": "done",
        "pkg:late": "cancelled",
    }


async def test_contended_batches_leave_half_the_pool_available(
    fleet: Fleet,
    cache: FakeCache,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    coordinator, http = fleet.coordinator, fleet.http
    limit = coordinator.settings.database_pool_size // 2
    names = [f"action-{i}" for i in range(limit + 2)]
    grants = []
    for name in names:
        batch_id = await submit(http, [name])
        grant = await coordinator.claim(["standard"], name)
        assert grant is not None and str(grant.batch_id) == batch_id
        grants.append(grant)
    cache.keys.update(ac_key(name) for name in names)
    pool = cast(AsyncAdaptedQueuePool, coordinator.engine.pool)
    blocked, extra, held = grants[:limit], grants[-2], grants[-1]
    checkout_tasks: list[str] = []

    def observe_checkout(
        _connection: AdaptedConnection,
        _record: ConnectionPoolEntry,
        _proxy: PoolProxiedConnection,
    ) -> None:
        if (task := asyncio.current_task()) is not None:
            checkout_tasks.append(task.get_name())

    with hold_built(coordinator, *names[:limit], until=limit) as paused:
        async with asyncio.timeout(12), asyncio.TaskGroup() as tasks:
            for name, grant in zip(names[:limit], blocked, strict=True):
                tasks.create_task(complete(http, str(grant.attempt_token), result(name, "built")))
            await paused.reached.wait()
            try:
                assert pool.checkedout() == limit
                with sql_listener(coordinator.engine.sync_engine, "checkout", observe_checkout):
                    with watch_batch_turn(coordinator, extra.batch_id, monkeypatch) as waiting:
                        queued = tasks.create_task(
                            complete(http, str(extra.attempt_token), result(names[-2], "built")),
                            name="queued completion",
                        )
                        await waiting.wait()
                    heartbeat = tasks.create_task(
                        http.post(f"/v1/work/{held.attempt_token}/heartbeat", headers=WORKER),
                        name="unrelated heartbeat",
                    )
                    assert (await heartbeat).status_code == 200
                    elapsed = coordinator.settings.database_pool_timeout_s + 0.1
                    done, _ = await asyncio.wait({queued}, timeout=elapsed)
                    assert checkout_tasks.count(queued.get_name()) == 1
                    assert heartbeat.get_name() in checkout_tasks
                    assert not done
            finally:
                paused.resume.set()
    assert queued.result().status_code == 200
