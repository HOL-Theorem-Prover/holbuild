"""Check-worker admission after a refused memory grant."""

import asyncio
from dataclasses import asdict
from datetime import UTC, datetime, timedelta
from uuid import UUID

import httpx
import pytest
import sqlalchemy as sa
from pydantic import TypeAdapter
from sqlalchemy.ext.asyncio import AsyncEngine

from helpers import (
    CLIENT,
    WORKER,
    FakeCache,
    ac_key,
    claim,
    complete,
    complete_built,
    expect_states,
    make_host_report,
    post_claim,
    result,
    submit,
    submit_as,
)
from remote_exec.app import ClaimRequest, ReportRequest
from remote_exec.coordinator import CheckSummary, HostReport


async def read_summary(http: httpx.AsyncClient, since: datetime) -> CheckSummary:
    response = await http.get(
        "/v1/checks/summary",
        params={"since": since.isoformat(), "until": datetime.now(UTC).isoformat()},
        headers=CLIENT,
    )
    assert response.is_success, response.text
    return TypeAdapter(CheckSummary).validate_json(response.content)


async def wait_for_sibling(engine: AsyncEngine) -> None:
    spans = sa.table("fleet_spans", sa.column("state"), sa.column("worker"), sa.column("ended_at"))
    waiting = sa.select(spans.c.state).where(spans.c.worker == "check-1", spans.c.ended_at.is_(None))
    async with engine.connect() as conn, asyncio.timeout(7):
        while await conn.scalar(waiting) != "waiting":
            await asyncio.sleep(0.05)


@pytest.mark.parametrize("retry_host", ("home", "away"))
async def test_memory_refusal_skips_a_parked_sibling_even_after_room_frees(
    http: httpx.AsyncClient,
    remote_exec_engine: AsyncEngine,
    cache: FakeCache,
    retry_host: str,
) -> None:
    since = datetime.now(UTC)
    host = make_host_report("home", mem_available=18 << 30)
    await submit_as(http, "seed", "repeat")
    first = await claim(http, worker="home-ordinary", host=asdict(host))
    assert first is not None and first["theory"] == "pkg:repeat"
    cache.keys.add(ac_key("seed"))
    saved = await complete(http, first["attempt_token"], result("seed", "built", checkpoint_target="true"))
    assert saved.is_success, saved.text
    await submit(http, ["other-child"], probe="false")
    other = await claim(http, worker="home-ordinary", host=asdict(host))
    assert other is not None and other["theory"] == "pkg:other-child"

    check = ClaimRequest(tier="standard", worker="check-0", kind="check", host_workers=16, host=HostReport(id="home"))
    for worker in ("check-0", "check-1"):
        report = ReportRequest(tier="standard", worker=worker, kind="check", host_workers=16, host=check.host)
        reported = await http.post("/v1/work/report", json=report.model_dump(mode="json"), headers=WORKER)
        assert reported.status_code == 204, reported.text
    recheck = await submit_as(http, "edit", "repeat")
    response = await post_claim(http, check.model_dump(mode="json"))
    assert response.status_code == 200 and response.json()["last_host"], response.text
    token = response.json()["attempt_token"]

    sibling = check.model_copy(update={"worker": "check-1", "wait_s": 12})
    waiting = asyncio.create_task(post_claim(http, sibling.model_dump(mode="json"), timeout=15))
    try:
        await wait_for_sibling(remote_exec_engine)
        refused = await complete(http, token, result("edit", "failed", "memory_refused"))
        assert refused.is_success, refused.text
        await expect_states(http, str(recheck), {"repeat": "ready"})
        summary = await read_summary(http, since)
        assert (summary.hits, summary.misses) == (0, {"memory_refused": 1})
        assert not waiting.done()
        await complete_built(http, cache, other["attempt_token"], "other-child")
        assert not waiting.done()
        another = check.model_copy(update={"worker": "check-2"})
        assert (await post_claim(http, another.model_dump(mode="json"))).status_code == 204
        ordinary = await claim(http, worker="ordinary-retry", host=asdict(make_host_report(retry_host)))
        local = retry_host == "home"
        assert ordinary is not None and ordinary["theory"] == "pkg:repeat" and ordinary["last_host"] is local
        finish = await complete(http, ordinary["attempt_token"], result("edit", "failed", "proof"))
        assert finish.is_success, finish.text
        attempts = sa.table("attempts", sa.column("attempt_token"), sa.column("leased_at"), sa.column("ready_at"))
        async with remote_exec_engine.begin() as conn:
            await conn.execute(
                sa.update(attempts)
                .where(attempts.c.attempt_token == UUID(ordinary["attempt_token"]))
                .values(ready_at=attempts.c.leased_at - timedelta(milliseconds=100))
            )
        summary = await read_summary(http, since)
        assert (summary.hits, summary.misses) == (int(local), {} if local else {"memory_refused": 1})
    finally:
        waiting.cancel()
        await asyncio.gather(waiting, return_exceptions=True)
