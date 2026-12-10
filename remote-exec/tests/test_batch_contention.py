import asyncio
from collections.abc import AsyncIterator
from dataclasses import dataclass
from uuid import UUID

import httpx
import pytest_asyncio
import sqlalchemy as sa
from sqlalchemy.engine import Connection, ExecutionContext
from sqlalchemy.engine.interfaces import DBAPICursor
from sqlalchemy.ext.asyncio import AsyncEngine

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


async def test_batch_waiters_leave_connections_for_other_work_and_cancel(
    fleet: Fleet, remote_exec_engine: AsyncEngine, cache: FakeCache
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

            for grant in claims[1:41]:
                name = grant["theory"].removeprefix("pkg:")
                tasks.create_task(complete(http, grant["attempt_token"], result(name, "failed", "internal")))
            for i in range(41, 60):
                tasks.create_task(post_claim(http, {"tier": "standard", "worker": f"worker-{i}"}))
            cancel = tasks.create_task(http.post(f"/v1/batches/{batch}/cancel", headers=CLIENT))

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


async def test_cancel_runs_before_later_successful_completions(fleet: Fleet, cache: FakeCache) -> None:
    coordinator, http = fleet.coordinator, fleet.http
    names = ["first", "parallel", "late"]
    batch = UUID(await submit(http, names))
    grants = {}
    for _ in names:
        grant = await claim(http)
        assert grant is not None
        grants[grant["theory"].removeprefix("pkg:")] = UUID(grant["attempt_token"])
    cache.keys.update(ac_key(name) for name in names)

    first_holds_batch = asyncio.Event()
    release_first = asyncio.Event()
    cancel_started = asyncio.Event()

    def before_execute(
        conn: Connection,
        _cursor: DBAPICursor,
        statement: str,
        params: tuple[str, ...],
        _context: ExecutionContext,
        _executemany: bool,
    ) -> None:
        if "ORDER BY a.input_key FOR UPDATE OF a" in statement and input_key("first") in params:
            first_holds_batch.set()
            conn.connection.dbapi_connection.run_async(lambda _: release_first.wait())

    async def cancel_batch() -> str | None:
        cancel_started.set()
        return await coordinator.cancel(batch)

    async def built(name: str) -> bool:
        return await coordinator.complete(grants[name], parse_result(result(name, "built")))

    with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", before_execute):
        async with asyncio.timeout(10), asyncio.TaskGroup() as tasks:
            first = tasks.create_task(built("first"))
            await first_holds_batch.wait()
            assert await built("parallel")
            cancel = tasks.create_task(cancel_batch())
            await cancel_started.wait()
            late = tasks.create_task(built("late"))
            try:
                done, _ = await asyncio.wait({late}, timeout=0.25)
                assert not done
            finally:
                release_first.set()
    assert first.result()
    assert cancel.result() == "cancelled"
    status = await coordinator.get(batch)
    assert status is not None
    assert {action.theory: action.state for action in status.actions} == {
        "pkg:first": "done",
        "pkg:parallel": "done",
        "pkg:late": "cancelled",
    }
