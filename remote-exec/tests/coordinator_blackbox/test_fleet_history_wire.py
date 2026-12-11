"""Observe worker and host history from HTTP and PostgreSQL."""

import asyncio

import httpx
import sqlalchemy as sa
from pydantic import BaseModel
from sqlalchemy.ext.asyncio import AsyncEngine

from helpers import CLIENT, WORKER, make_host_report, post_claim, submit
from remote_exec.app import ClaimRequest, HeartbeatRequest, ReportRequest


async def expect_span(engine: AsyncEngine, state: str, worker: str | None, *, ended: bool, timeout: float = 7) -> None:
    spans = sa.table("fleet_spans", sa.column("state"), sa.column("worker"), sa.column("ended_at"))
    end = spans.c.ended_at.is_not(None) if ended else spans.c.ended_at.is_(None)
    span = sa.select(spans.c.state).where(spans.c.state == state, spans.c.worker == worker, end).limit(1)
    async with engine.connect() as conn, asyncio.timeout(timeout):
        while await conn.scalar(span) is None:
            await asyncio.sleep(0.05)


async def test_worker_wait_quiet_and_disk_quarantine_in_fleet_history(
    http: httpx.AsyncClient,
    remote_exec_engine: AsyncEngine,
) -> None:
    worker = "waiter"
    low_disk = make_host_report("fleet-host", disk_free=1)
    body = ReportRequest(tier="standard", worker=worker, host=low_disk)
    reported = await http.post("/v1/work/report", json=body.model_dump(mode="json"), headers=WORKER)
    assert reported.status_code == 204, reported.text
    await expect_span(remote_exec_engine, "quarantined", None, ended=False)

    healthy = make_host_report("fleet-host", disk_free=100 << 30)
    request = ClaimRequest(tier="standard", worker=worker, host=healthy, wait_s=8)
    async with asyncio.TaskGroup() as claims:
        waiting = claims.create_task(post_claim(http, request.model_dump(mode="json"), timeout=10))
        await expect_span(remote_exec_engine, "waiting", worker, ended=False)
        assert not waiting.done()
        await expect_span(remote_exec_engine, "quarantined", None, ended=True)
    response = waiting.result()
    assert response.status_code == 204, response.text
    await expect_span(remote_exec_engine, "waiting", worker, ended=True)
    await expect_span(remote_exec_engine, "quiet", worker, ended=False, timeout=22)


class RecentHost(BaseModel):
    id: str
    cpu_idle_pct: float | None
    workers: int


class QueueHosts(BaseModel):
    hosts: list[RecentHost]


class WorkerLease(BaseModel):
    attempt_token: str


async def test_queue_keeps_the_last_measured_cpu_idle_when_heartbeat_omits_it(http: httpx.AsyncClient) -> None:
    await submit(http, ["a"])
    host = make_host_report("tracked-host", cpu_idle_pct=30.0)
    request = ClaimRequest(tier="standard", worker="tracked-worker", host=host)
    claim = await post_claim(http, request.model_dump(mode="json"))
    assert claim.status_code == 200, claim.text
    token = WorkerLease.model_validate_json(claim.content).attempt_token
    body = HeartbeatRequest(host=make_host_report("tracked-host", cpu_idle_pct=None))
    heartbeat = await http.post(f"/v1/work/{token}/heartbeat", json=body.model_dump(mode="json"), headers=WORKER)
    assert heartbeat.status_code == 200, heartbeat.text
    queue = await http.get("/v1/queue", headers=CLIENT)
    assert queue.status_code == 200, queue.text
    assert QueueHosts.model_validate_json(queue.content).hosts == [
        RecentHost(id="tracked-host", cpu_idle_pct=30.0, workers=1),
    ]
