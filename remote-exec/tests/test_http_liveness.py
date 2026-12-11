"""Bounded HTTP claimer herd against real Postgres and the coordinator's normal pool."""

import asyncio
import os
import socket
import sys
from contextlib import AsyncExitStack
from pathlib import Path

import asyncpg
import httpx
import pytest
import sqlalchemy as sa
import uvicorn
from pydantic import TypeAdapter

from remote_exec import coordinator as coordinator_module
from remote_exec.app import ReportRequest, create_app
from remote_exec.coordinator import Coordinator, sql
from helpers import WORKER, FakeCache, make_settings, sql_listener, wait_until
from liveness_herd import (
    CHECK_HOSTS, CHECKS_PER_HOST, CHECK_RECHECK_SECONDS, CheckLoad, check_worker_herd, herd,
)


class PythonHerdControl:
    def __init__(self, http: httpx.AsyncClient) -> None:
        self.http = http

    async def publish(self, key: str) -> None:
        response = await self.http.put(f"/_test/cache/{key}")
        assert response.status_code == 200, response.text

    async def arm(self) -> None:
        response = await self.http.post("/_test/arm", timeout=12)
        assert response.status_code == 200, response.text

    async def held_check(self) -> bool:
        return bool((await self.http.get("/_test/held-check")).json())

    async def wait_at_base(self) -> None:
        assert (await self.http.post("/_test/parked-at-base")).is_success

    async def wakes_at_base(self) -> int:
        return int((await self.http.get("/_test/woken-at-base")).json())

    async def report_at_base(self, body: ReportRequest) -> int:
        response = await self.http.post("/_test/report-at-base", json=body.model_dump(mode="json"))
        assert response.status_code == 200, response.text
        return int(response.json())

    async def check_load(self) -> CheckLoad:
        response = await self.http.get("/_test/check-load")
        assert response.status_code == 200, response.text
        return TypeAdapter(CheckLoad).validate_json(response.content)

    async def release_room(self) -> int:
        response = await self.http.post("/_test/room-release")
        assert response.status_code == 200, response.text
        return int(response.json())

    async def stable_checks(self) -> None:
        response = await self.http.post("/_test/park-long-checks")
        assert response.status_code == 200, response.text


@pytest.mark.parametrize("check_workers", [False, True], ids=["400-ordinary", "160-check"])
async def test_claimers_keep_http_live(coordinator: Coordinator, check_workers: bool) -> None:
    # A timeout on the server loop cannot interrupt a non-yielding completed-task retry.
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("REMOTE_EXEC_", "HOLBUILD_REMOTE_CACHE_"))}
    env["PYTHONPATH"] = str(Path(__file__).resolve().parents[1])
    process = await asyncio.create_subprocess_exec(
        sys.executable, str(Path(__file__).resolve()),
        coordinator.engine.url.render_as_string(hide_password=False), str(int(check_workers)), env=env,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT,
    )
    communicating = None
    try:
        # This watchdog runs outside the server process, including when its loop stops yielding.
        async with asyncio.timeout(18):
            assert process.stdout is not None
            address = (await process.stdout.readline()).decode().strip()
            communicating = asyncio.create_task(process.communicate())
            assert address.startswith("http://127.0.0.1:"), address
            limits = httpx.Limits(max_connections=490, max_keepalive_connections=490)
            async with httpx.AsyncClient(base_url=address, limits=limits, timeout=4, trust_env=False) as http:
                await (check_worker_herd if check_workers else herd)(http, PythonHerdControl(http))
    finally:
        if process.returncode is None:
            process.kill()
        output, _ = await communicating if communicating else await process.communicate()
        print(output.decode(), end="")
    if not check_workers:
        assert b"400 HTTP waiters" in output and b"completed stale ranking installed" in output, output.decode()


async def serve(url: str, *, check_workers: bool) -> None:
    """Serve the normal coordinator pool independently of the HTTP load generator."""
    settings = make_settings(url, cache_url="http://cache.test")
    coordinator = Coordinator.from_settings(settings)
    cache = FakeCache()
    await coordinator.cache.aclose()
    coordinator.cache = httpx.AsyncClient(transport=httpx.MockTransport(cache.handle_async))
    # Establish the normal pool before the timed herd; keep its size, overflow and timeout unchanged.
    async with AsyncExitStack() as connections:
        for _ in range(settings.database_pool_size):
            conn = await connections.enter_async_context(coordinator.engine.connect())
            await conn.execute(sa.text("SELECT 1"))
    async with coordinator.engine.begin() as conn:
        hints = sa.table("peak_hints", *(sa.column(name) for name in ("package", "theory", "profile", "peak_rss_mb")))
        await conn.execute(hints.insert(), [
            {"package": "pkg", "theory": theory, "profile": "default", "peak_rss_mb": settings.standard_tier_mb + 1}
            for theory in ("at-base-next", "held-high")
        ])
    app = create_app(coordinator, settings)
    full_host_waits: list[asyncio.Future] = []

    if check_workers:
        coordinator_module.CLAIM_RECHECK_SECONDS = CHECK_RECHECK_SECONDS
        checkouts = 0

        @sa.event.listens_for(coordinator.engine.sync_engine, "checkout")
        def checked_out(*_args: object) -> None:
            nonlocal checkouts
            checkouts += 1

        def parked_check_wakes() -> set[asyncio.Future]:
            return {waiter.wake for waiter in coordinator.claim_waiters if waiter.kind == "check"}

        @app.get("/_test/check-load")
        async def check_load() -> CheckLoad:
            checks = len(parked_check_wakes())
            return CheckLoad(
                checks, len(coordinator.claim_waiters) - checks, checkouts,
                any(route.hosts == frozenset({"foreign-saver"}) for route in coordinator.check_routes.values()),
            )

        @app.post("/_test/park-long-checks")
        async def park_long_checks() -> None:
            short_waits = parked_check_wakes()
            coordinator_module.CLAIM_RECHECK_SECONDS = 60
            while True:
                waits = parked_check_wakes()
                if len(waits) == CHECK_HOSTS * CHECKS_PER_HOST and waits.isdisjoint(short_waits):
                    return
                await asyncio.sleep(0.01)

        @app.post("/_test/room-release")
        async def room_release() -> int:
            return await count_polls_across_room_release(coordinator)

    async def parked_base_wakes() -> list[asyncio.Future]:
        while True:
            waits = [w.wake for w in coordinator.claim_waiters if w.rank.host_id == "at-base" and not w.wake.done()]
            if len(waits) == 8:
                return waits
            await asyncio.sleep(0.01)

    @app.post("/_test/parked-at-base")
    async def parked_at_base() -> None:
        full_host_waits[:] = await parked_base_wakes()

    @app.get("/_test/woken-at-base")
    async def woken_at_base() -> int:
        return sum(wait.done() for wait in full_host_waits)

    @app.post("/_test/report-at-base")
    async def report_at_base(body: ReportRequest) -> int:
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://test") as local:
            waits = await parked_base_wakes()
            response = await local.post("/v1/work/report", json=body.model_dump(mode="json"), headers=WORKER)
            response.raise_for_status()
            return sum(wait.done() for wait in waits)

    @app.put("/_test/cache/{key}")
    async def publish(key: str) -> None:
        cache.keys.add(key)

    @app.get("/_test/held-check")
    async def held_check() -> bool:
        return any(route.hosts == frozenset({"check-saver"}) for route in coordinator.check_routes.values())

    @app.post("/_test/arm")
    async def arm() -> None:
        while len(coordinator.claim_waiters) != 400:
            await asyncio.sleep(0.01)
        print("400 HTTP waiters", flush=True)
        key = ("standard",)
        stale = asyncio.create_task(coordinator._current_ranking(key))
        await stale
        coordinator.rankings.clear()
        coordinator.ranking_reads[key] = stale
        coordinator.rankings_forgotten += 1
        print("completed stale ranking installed; waking HTTP claims", flush=True)

    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        sock.listen(2048)
        print(f"http://127.0.0.1:{sock.getsockname()[1]}", flush=True)
        # Keep idle sockets beyond this test's watchdog, so reuse cannot race a server keep-alive close.
        server = uvicorn.Server(uvicorn.Config(app, log_level="critical", timeout_graceful_shutdown=0,
                                             timeout_keep_alive=30))
        await server.serve(sockets=[sock])


async def count_polls_across_room_release(coordinator: Coordinator) -> int:
    reading, resume = asyncio.Event(), asyncio.Event()
    polls = 0

    async def pause_read(_connection: asyncpg.Connection) -> None:
        reading.set()
        await resume.wait()

    def after_read(
        conn: sa.engine.Connection, _cursor: sa.engine.interfaces.DBAPICursor, _statement: str,
        _parameters: sa.engine.interfaces._DBAPIAnyExecuteParams, context: sa.engine.ExecutionContext,
        _executemany: bool,
    ) -> None:
        nonlocal polls
        if (
            context.compiled is not None and context.compiled.statement is sql.CLAIM_CANDIDATES
            and context.compiled_parameters[0]["tiers"] == ["high"]
        ):
            polls += 1
            if polls == 1:
                conn.connection.dbapi_connection.run_async(pause_read)

    recheck, ttl = coordinator_module.CLAIM_RECHECK_SECONDS, coordinator.settings.claim_ranking_seconds
    coordinator_module.CLAIM_RECHECK_SECONDS = 60
    coordinator.settings.claim_ranking_seconds = 0  # One high ranking read per eligible poll.
    coordinator.report_worker("foreign-saver", "room-observer", ["high"])
    try:
        async with asyncio.timeout(3), asyncio.TaskGroup() as group:
            local = group.create_task(coordinator.claim(["standard"], "room-waiter", 30, host_id="checks-0"))
            await wait_until(lambda: any(w.worker == "room-waiter" for w in coordinator.claim_waiters), 2)
            vacancy = next(w.wake for w in coordinator.claim_waiters if w.worker == "room-waiter")
            with sql_listener(coordinator.engine.sync_engine, "after_cursor_execute", after_read):
                peer = group.create_task(coordinator.claim(["high"], "room-observer", 30, host_id="foreign-saver"))
                await reading.wait()
                coordinator.report_worker("checks-0", "ordinary", ["standard"], idle=True)
                assert vacancy.done()
                resume.set()
                await wait_until(lambda: any(w.worker == "room-observer" for w in coordinator.claim_waiters), 2)
                peer.cancel()
            local.cancel()
    finally:
        coordinator_module.CLAIM_RECHECK_SECONDS = recheck
        coordinator.settings.claim_ranking_seconds = ttl
    return polls


if __name__ == "__main__":
    uvicorn.Config("remote_exec.app:app").setup_event_loop()
    asyncio.run(serve(sys.argv[1], check_workers=sys.argv[2] == "1"))
