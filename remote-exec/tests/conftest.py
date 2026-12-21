import asyncio
import os
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from pathlib import Path

import httpx
import pytest
import pytest_asyncio
import sqlalchemy as sa
from alembic.config import Config as AlembicConfig
from sqlalchemy.engine import URL, make_url
from sqlalchemy.ext.asyncio import AsyncEngine, create_async_engine

from alembic import command
from remote_exec.app import create_app
from remote_exec.coordinator import Coordinator
from remote_exec.formats import parse_batch
from remote_exec.worker import releases
from helpers import FakeCache, Settled, batch_text, make_settings
from worker_host import host as host, telemetry as telemetry
from worker_preparation import preparation_host as preparation_host
from worker_server import server as server

REMOTE_EXEC_DIR = Path(__file__).resolve().parents[1]
_TRUNCATE = sa.text(
    "TRUNCATE batches, actions, edges, leases, peak_hints, burst_demand, "
    "attempts, action_events, build_releases, fleet_spans, batch_blobs, call_results"
)


@asynccontextmanager
async def single_action_statistics(coordinator: Coordinator) -> AsyncIterator[None]:
    # Keep autoanalyze from replacing the deliberately stale stats during the replay.
    async with coordinator.engine.begin() as conn:
        await conn.exec_driver_sql("ALTER TABLE actions SET (autovacuum_enabled = false)")
    try:
        for i in range(60):
            await coordinator.submit(parse_batch(batch_text([f"single-{i}"])), "default")
        async with coordinator.engine.begin() as conn:
            await conn.exec_driver_sql("ANALYZE actions")
            await conn.execute(_TRUNCATE)
            assert await conn.scalar(sa.text(
                "SELECT n_distinct FROM pg_stats WHERE schemaname = current_schema() "
                "AND tablename = 'actions' AND attname = 'batch_id'"
            )) == -1.0
        yield
    finally:
        async with coordinator.engine.begin() as conn:
            await conn.exec_driver_sql("ALTER TABLE actions RESET (autovacuum_enabled)")


def pytest_configure(config: pytest.Config) -> None:
    # A test-only recorder of the lease protocol (lease_trace.py), off unless asked for.
    if os.environ.get("REMOTE_EXEC_LEASE_TRACE"):
        import lease_trace

        config.pluginmanager.register(lease_trace, "lease_trace")


@pytest.fixture(autouse=True)
def no_ambient_cache_config(monkeypatch: pytest.MonkeyPatch) -> None:
    """A test sees only the cache and exec settings it sets itself, whatever the shell exports."""
    for name in list(os.environ):
        if name.startswith(("HOLBUILD_REMOTE_CACHE_", "HOLBUILD_REMOTE_EXEC_")):
            monkeypatch.delenv(name)


@pytest.fixture(autouse=True)
def no_cache_retry_waits(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(releases, "ONE_NODE_RETRY_DELAYS", ())


def upgrade(url: URL) -> None:
    config = AlembicConfig(str(REMOTE_EXEC_DIR / "alembic.ini"))
    config.set_main_option("sqlalchemy.url", url.render_as_string(hide_password=False))
    command.upgrade(config, "head")


@pytest_asyncio.fixture(scope="session")
async def remote_exec_engine() -> AsyncIterator[AsyncEngine]:
    # A Postgres role that may create databases, e.g. postgresql+asyncpg://postgres:postgres@localhost/postgres.
    admin_url = make_url(os.environ["REMOTE_EXEC_TEST_DATABASE_URL"])
    database = f"remote_exec_test_{os.environ.get('PYTEST_XDIST_WORKER', 'main')}"
    test_url = admin_url.set(database=database)
    admin = create_async_engine(admin_url, isolation_level="AUTOCOMMIT")
    async with admin.connect() as connection:
        await connection.execute(sa.text(f'drop database if exists "{database}" with (force)'))
        await connection.execute(sa.text(f'create database "{database}"'))
    # alembic's env drives migrations through asyncio.run, so it runs on a thread without a loop.
    await asyncio.to_thread(upgrade, test_url)
    engine = create_async_engine(test_url)
    try:
        yield engine
    finally:
        await engine.dispose()
        async with admin.connect() as connection:
            await connection.execute(sa.text(f'drop database if exists "{database}" with (force)'))
        await admin.dispose()


@pytest_asyncio.fixture
async def cache() -> FakeCache:
    return FakeCache()


@pytest_asyncio.fixture
async def coordinator(remote_exec_engine: AsyncEngine, cache: FakeCache) -> AsyncIterator[Coordinator]:
    async with remote_exec_engine.begin() as connection:
        await connection.execute(_TRUNCATE)
    settings = make_settings(
        cache_url="http://cache.test",
        lease_seconds=60,
        max_attempts=3,
        standard_tier_mb=1000,
        events_poll_seconds=0.01,
        events_fallback_seconds=0.01,
    )
    async with httpx.AsyncClient(base_url=settings.cache_url, transport=httpx.MockTransport(cache.handle_async)) as client:
        coordinator = Coordinator(remote_exec_engine, client, settings)
        yield coordinator
        await coordinator.released()


@pytest.fixture
def fresh_rankings(coordinator: Coordinator) -> None:
    coordinator.settings.claim_ranking_seconds = 0


@pytest_asyncio.fixture
async def http(coordinator: Coordinator) -> AsyncIterator[httpx.AsyncClient]:
    app = create_app(coordinator, coordinator.settings)
    async with httpx.AsyncClient(transport=Settled(app, coordinator), base_url="http://coordinator.test") as client:
        yield client
