import asyncio
import os
from collections.abc import AsyncIterator, Coroutine
from contextlib import AsyncExitStack
from dataclasses import dataclass
from pathlib import Path
from typing import cast

import asyncpg
import httpx
import pytest
import pytest_asyncio
import sqlalchemy as sa
from sqlalchemy.engine import Dialect, URL
from sqlalchemy.pool import AsyncAdaptedQueuePool, ConnectionPoolEntry

from helpers import CLIENT, make_settings, notify_backend, post_claim, submit
from remote_exec.app import create_app
from remote_exec.coordinator import Coordinator, sql


async def test_coordinator_ranks_without_compiling_queries(coordinator: Coordinator, http: httpx.AsyncClient) -> None:
    batch = await submit(http, ["ready"])
    settings = make_settings(
        coordinator.engine.url.render_as_string(hide_password=False), cache_url="http://cache.test"
    )
    observer = Coordinator.from_settings(settings)
    try:
        async with observer.engine.begin() as conn:
            await conn.execute(sa.select(sa.func.set_config("jit_above_cost", "0", True)))
            ranking = await conn.execute(
                sql.CLAIM_CANDIDATES,
                {
                    "tiers": ["standard"],
                    "classes": ["build"],
                    "run_slots": settings.run_slots,
                },
            )
            assert str(ranking.one().batch_id) == batch
            assert await conn.scalar(sa.select(sa.func.current_setting("jit"))) == "off"
    finally:
        await observer.aclose()


class DatabaseProxy:
    def __init__(self, backend: URL) -> None:
        self.backend = backend
        self.clients: set[asyncio.StreamWriter] = set()
        self.blocked: set[asyncio.StreamWriter] = set()
        self.handlers: set[asyncio.Task[None]] = set()
        self.operations: list[asyncio.Task[None]] = []
        self.drop_new = False
        self.dropped = asyncio.Event()

    def start(self, operation: Coroutine[None, None, None]) -> asyncio.Task[None]:
        task = asyncio.create_task(operation)
        self.operations.append(task)
        return task

    def blackhole_existing_connections(self) -> None:
        self.blocked.update(self.clients)
        self.dropped.clear()

    def accept(self, client_reader: asyncio.StreamReader, client: asyncio.StreamWriter) -> None:
        self.clients.add(client)
        if self.drop_new:
            self.blocked.add(client)
        handler = asyncio.create_task(self.relay(client_reader, client))
        self.handlers.add(handler)
        handler.add_done_callback(self.handlers.discard)

    async def relay(self, client_reader: asyncio.StreamReader, client: asyncio.StreamWriter) -> None:
        host = self.backend.host or os.environ.get("PGHOST", "/var/run/postgresql")
        port = self.backend.port or int(os.environ.get("PGPORT", "5432"))
        if host.startswith("/"):
            db_reader, db = await asyncio.open_unix_connection(Path(host) / f".s.PGSQL.{port}")
        else:
            db_reader, db = await asyncio.open_connection(host, port)
        try:
            async with asyncio.TaskGroup() as group:
                group.create_task(self.forward(client_reader, db, client))
                group.create_task(self.forward(db_reader, client, client))
        finally:
            self.clients.discard(client)
            self.blocked.discard(client)

    async def forward(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter, client: asyncio.StreamWriter
    ) -> None:
        try:
            while data := await reader.read(65536):
                if client in self.blocked:
                    self.dropped.set()
                else:
                    writer.write(data)
                    await writer.drain()
        except ConnectionError:
            pass
        finally:
            writer.close()


@dataclass(frozen=True)
class ProxiedCoordinator:
    proxy: DatabaseProxy
    coordinator: Coordinator


@pytest_asyncio.fixture
async def database_proxy(coordinator: Coordinator) -> AsyncIterator[ProxiedCoordinator]:
    proxy = DatabaseProxy(coordinator.engine.url)
    server = await asyncio.start_server(proxy.accept, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    url = proxy.backend.set(host="127.0.0.1", port=port)
    settings = make_settings(
        url.render_as_string(hide_password=False), database_pool_size=3, cache_url="http://127.0.0.1:1"
    )
    proxied = Coordinator.from_settings(settings)
    async with server:
        try:
            yield ProxiedCoordinator(proxy, proxied)
        finally:
            server.close()
            for writer in proxy.clients:
                writer.close()
            await asyncio.gather(*proxy.handlers)
            await asyncio.gather(*proxy.operations, return_exceptions=True)
            await proxied.aclose()


async def finishes(task: asyncio.Task[None], seconds: float) -> None:
    done, _ = await asyncio.wait([task], timeout=seconds)
    assert done, "operation still holds the pool slot"
    await task


async def test_call_listener_resubscribes_after_a_silent_disconnect(
    coordinator: Coordinator,
    database_proxy: ProxiedCoordinator,
) -> None:
    async with asyncio.TaskGroup() as group:
        listener = group.create_task(database_proxy.coordinator.calls.listen())
        try:
            pid = await notify_backend(coordinator)
            database_proxy.proxy.blackhole_existing_connections()
            assert await notify_backend(coordinator, previous=pid, timeout_s=12) != pid
        finally:
            listener.cancel()


async def test_claim_and_batch_requests_recover_from_silent_pool_connections(
    database_proxy: ProxiedCoordinator,
) -> None:
    proxy, coordinator = database_proxy.proxy, database_proxy.coordinator
    app = create_app(coordinator, coordinator.settings)
    async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://coordinator.test") as http:
        batch_id = await submit(http, ["ready"])
        async with AsyncExitStack() as stack:
            for _ in range(3):
                await stack.enter_async_context(coordinator.engine.connect())
        proxy.blackhole_existing_connections()

        async def requests() -> None:
            async with asyncio.TaskGroup() as group:
                claim = group.create_task(post_claim(http, {"worker": "recovered", "tier": "standard"}))
                batch = group.create_task(http.get(f"/v1/batches/{batch_id}", headers=CLIENT))
                more = group.create_task(http.get(f"/v1/batches/{batch_id}", headers=CLIENT))
            assert claim.result().status_code == 200
            assert batch.result().status_code == more.result().status_code == 200

        await finishes(proxy.start(requests()), 4)
        assert proxy.dropped.is_set()


@pytest.mark.parametrize("cancel", [False, True])
async def test_scale_drops_silent_in_flight_socket_and_releases_lock(
    database_proxy: ProxiedCoordinator, cancel: bool
) -> None:
    proxy, coordinator = database_proxy.proxy, database_proxy.coordinator

    def shorten_driver_deadline(
        _dialect: Dialect, _record: ConnectionPoolEntry, _args: list[str], params: dict[str, float]
    ) -> None:
        assert params["command_timeout"] > 60
        params["command_timeout"] = 0.3

    if not cancel:
        sa.event.listen(coordinator.engine.sync_engine, "do_connect", shorten_driver_deadline, once=True)
    await coordinator.scale()
    sa.event.listen(
        coordinator.engine.sync_engine,
        "before_cursor_execute",
        lambda *_: proxy.blackhole_existing_connections(),
        once=True,
    )
    failed = proxy.start(coordinator.scale())
    async with asyncio.timeout(3):
        await proxy.dropped.wait()
    pool = cast(AsyncAdaptedQueuePool, coordinator.engine.pool)
    assert pool.checkedout() == 1
    if cancel:
        failed.cancel()
    with pytest.raises(asyncio.CancelledError if cancel else TimeoutError):
        await finishes(failed, 3)
    assert pool.checkedout() == 0
    await finishes(proxy.start(coordinator.scale()), 3)


async def test_blackholed_connect_releases_its_slot(database_proxy: ProxiedCoordinator) -> None:
    proxy, coordinator = database_proxy.proxy, database_proxy.coordinator
    pool = cast(AsyncAdaptedQueuePool, coordinator.engine.pool)
    proxy.drop_new = True
    failed = proxy.start(coordinator.scale())
    async with asyncio.timeout(3):
        await proxy.dropped.wait()
    assert pool.checkedout() == 1
    with pytest.raises(TimeoutError):
        await finishes(failed, 7)
    assert pool.checkedout() == 0
    proxy.drop_new = False
    await finishes(proxy.start(coordinator.scale()), 3)


async def test_server_statement_timeout_keeps_the_connection_usable(database_proxy: ProxiedCoordinator) -> None:
    coordinator = database_proxy.coordinator
    async with coordinator.engine.connect() as conn:
        pid = await conn.scalar(sa.select(sa.func.pg_backend_pid()))
        await conn.execute(sa.select(sa.func.set_config("statement_timeout", "100ms", True)))
        with pytest.raises(sa.exc.DBAPIError) as error:
            await conn.execute(sa.select(sa.func.pg_sleep(2)))
        assert isinstance(error.value.orig.__cause__, asyncpg.QueryCanceledError)
        await conn.rollback()
        assert await conn.scalar(sa.select(sa.func.pg_backend_pid())) == pid
