"""Stop a coordinator while workers and clients have requests open."""

import asyncio
import json
import signal

import httpx
import sqlalchemy as sa
from sqlalchemy.ext.asyncio import AsyncEngine

from helpers import CLIENT, claim_named, post_claim, submit

from .conftest import Backend, ServerAddress


async def test_sigterm_exits_promptly_with_open_events_stream_and_claim(
    http: httpx.AsyncClient,
    coordinator_address: ServerAddress,
    coordinator_binary: Backend,
    remote_exec_engine: AsyncEngine,
) -> None:
    batch = await submit(http, ["a"])
    await claim_named(http, "a")
    waiting = asyncio.create_task(post_claim(http, {"tier": "standard", "worker": "idle", "wait_s": 50}))
    try:
        async with http.stream("GET", f"/v1/batches/{batch}/events", headers=CLIENT) as response:
            assert response.status_code == 200
            events = response.aiter_lines()
            assert json.loads(await anext(events))["type"] == "action"
            assert not waiting.done()
            coordinator_address.process.terminate()
            async with asyncio.timeout(3):
                exit_code = await coordinator_address.process.wait()
    finally:
        waiting.cancel()
        await asyncio.gather(waiting, return_exceptions=True)

    assert exit_code == (-signal.SIGTERM if coordinator_binary.name == "python" else 0)
    assert any('"POST /v1/work/claim HTTP/1.1" 200' in line for line in coordinator_address.output)
    spans = sa.table("fleet_spans", sa.column("kind"), sa.column("state"))
    async with remote_exec_engine.connect() as conn:
        assert await conn.scalar(sa.select(spans.c.state).where(spans.c.kind == "coordinator")) == "stopped"
