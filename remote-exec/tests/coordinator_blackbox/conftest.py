"""Run coordinator wire tests against loopback processes and a disposable PG17 database."""

import asyncio
import os
import re
import socket
from asyncio.subprocess import PIPE, STDOUT, Process
from collections.abc import AsyncIterator, Mapping, Sequence
from contextlib import asynccontextmanager
from dataclasses import dataclass
from pathlib import Path

import httpx
import pytest
import pytest_asyncio
import sqlalchemy as sa
from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine
from starlette.applications import Starlette
from starlette.requests import Request
from starlette.responses import Response
from starlette.routing import Route
from uvicorn import Config, Server

from helpers import CLIENT_TOKEN, WORKER_TOKEN, FakeCache

PYTHON_COORDINATOR = ("sh", str(Path(__file__).resolve().parents[2] / "entrypoint.sh"), "coordinator")
ADDRESS = re.compile(rb"(?:coordinator listening on |Uvicorn running on http://)(127\.0\.0\.1:[0-9]+)")


@dataclass(frozen=True)
class Backend:
    name: str
    command: Sequence[str]


@pytest.fixture(params=["python", "rust"])
def coordinator_binary(request: pytest.FixtureRequest) -> Backend:
    if request.param == "python":
        return Backend("python", PYTHON_COORDINATOR)
    path = os.environ.get("HOLBUILD_COORDINATOR_BINARY")
    if path is None:
        pytest.skip("set HOLBUILD_COORDINATOR_BINARY to run the Rust coordinator")
    binary = Path(path).resolve(strict=True)
    return Backend("rust", (str(binary), "coordinator"))


@dataclass(frozen=True)
class ServerAddress:
    url: str
    output: list[str]
    process: Process


@asynccontextmanager
async def coordinator_process(backend: Backend, env: Mapping[str, str]) -> AsyncIterator[ServerAddress]:
    child = await asyncio.create_subprocess_exec(
        *backend.command, "--host", "127.0.0.1", "--port", "0", env=env, stdout=PIPE, stderr=STDOUT
    )
    lines: list[str] = []
    tail: asyncio.Task[None] | None = None
    try:
        assert child.stdout is not None
        stream = child.stdout
        async with asyncio.timeout(10):
            while line := await stream.readline():
                lines.append(line.decode())
                if address := ADDRESS.search(line):
                    break
            else:
                raise RuntimeError(f"{backend.name} coordinator exited before binding:\n{''.join(lines)}")

        async def drain() -> None:
            async for line in stream:
                lines.append(line.decode())

        tail = asyncio.create_task(drain())
        yield ServerAddress("http://" + address[1].decode(), lines, child)
    finally:
        if child.returncode is None:
            child.terminate()
            try:
                async with asyncio.timeout(3):
                    await child.wait()
            except TimeoutError:
                child.kill()
                await child.wait()
        if tail is not None:
            await tail


@pytest_asyncio.fixture
async def cache_url(cache: FakeCache) -> AsyncIterator[str]:
    async def lookup(request: Request) -> Response:
        path = request.url.path
        response = await cache.handle_async(httpx.Request(request.method, f"http://cache.test{path}"))
        return Response(content=response.content, status_code=response.status_code)

    app = Starlette(routes=[Route("/ac/{key}", lookup)])
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        url = f"http://127.0.0.1:{sock.getsockname()[1]}"
        server = Server(Config(app, log_config=None, access_log=False))
        task = asyncio.create_task(server.serve(sockets=[sock]))
        try:
            async with asyncio.timeout(5):
                while not server.started:
                    await asyncio.sleep(0.01)
            yield url
        finally:
            server.should_exit = True
            await task


@pytest_asyncio.fixture
async def coordinator_environment(
    remote_exec_engine: AsyncEngine,
    coordinator_binary: Backend,
    coordinator_overrides: Mapping[str, str | int | float | bool],
    cache_url: str,
) -> Mapping[str, str]:
    async with remote_exec_engine.begin() as conn:
        await conn.execute(
            sa.text(
                "TRUNCATE batches, actions, edges, leases, peak_hints, burst_demand, cache_cpu_demand, "
                "attempts, action_events, build_releases, fleet_spans, batch_blobs"
            )
        )
    url = remote_exec_engine.url
    if coordinator_binary.name == "rust":
        url = url.set(drivername="postgresql")
    settings = {
        "DATABASE_URL": url.render_as_string(hide_password=False),
        "CLIENT_TOKEN": CLIENT_TOKEN,
        "WORKER_TOKEN": WORKER_TOKEN,
        "CACHE_URL": cache_url,
        "LEASE_SECONDS": "60",
        "STANDARD_TIER_MB": "1000",
        "EVENTS_POLL_SECONDS": "0.01",
        "EVENTS_FALLBACK_SECONDS": "0.01",
        "SWEEP_SECONDS": "0.1",
        **coordinator_overrides,
    }
    env = {key: value for key, value in os.environ.items() if not key.startswith(("REMOTE_EXEC_", "HOLBUILD_"))}
    env.update((f"REMOTE_EXEC_{name.upper()}", str(value)) for name, value in settings.items())
    return env


@pytest_asyncio.fixture
async def coordinator_address(
    coordinator_binary: Backend,
    coordinator_environment: Mapping[str, str],
) -> AsyncIterator[ServerAddress]:
    async with coordinator_process(coordinator_binary, coordinator_environment) as address:
        yield address
        if os.environ.get("HOLBUILD_COORDINATOR_TEST_LOGS") is not None:
            print("".join(address.output))


@pytest_asyncio.fixture
async def http(coordinator_address: ServerAddress) -> AsyncIterator[httpx.AsyncClient]:
    async with httpx.AsyncClient(base_url=coordinator_address.url, timeout=5, trust_env=False) as client:
        yield client


@pytest_asyncio.fixture
async def replica(
    coordinator_binary: Backend, coordinator_environment: Mapping[str, str]
) -> AsyncIterator[httpx.AsyncClient]:
    async with (
        coordinator_process(coordinator_binary, coordinator_environment) as process,
        httpx.AsyncClient(base_url=process.url, timeout=5, trust_env=False) as client,
    ):
        yield client


async def blocked_count(conn: AsyncConnection) -> int:
    locks = sa.table("pg_locks", sa.column("pid"), sa.column("granted"))
    blocked = sa.func.pg_backend_pid() == sa.any_(sa.func.pg_blocking_pids(locks.c.pid))
    count = sa.select(sa.func.count(sa.distinct(locks.c.pid))).where(locks.c.granted.is_(False), blocked)
    return int(await conn.scalar(count) or 0)


async def wait_for_blocked_backend(conn: AsyncConnection, timeout: float = 4) -> None:
    async with asyncio.timeout(timeout):
        while not await blocked_count(conn):
            await asyncio.sleep(0.01)


async def expect_span(engine: AsyncEngine, state: str, worker: str | None, *, ended: bool, timeout: float = 7) -> None:
    spans = sa.table("fleet_spans", sa.column("state"), sa.column("worker"), sa.column("ended_at"))
    end = spans.c.ended_at.is_not(None) if ended else spans.c.ended_at.is_(None)
    span = sa.select(spans.c.state).where(spans.c.state == state, spans.c.worker == worker, end).limit(1)
    async with engine.connect() as conn, asyncio.timeout(timeout):
        while await conn.scalar(span) is None:
            await asyncio.sleep(0.05)
