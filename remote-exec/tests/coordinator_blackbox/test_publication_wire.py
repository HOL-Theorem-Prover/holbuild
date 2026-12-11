"""Exercise checkpoint publication through claims, receipts, and queue counters."""

import asyncio
from collections.abc import Mapping

import httpx
import pytest
from pydantic import BaseModel

from helpers import (
    CLIENT,
    D1,
    WORKER,
    FakeCache,
    claim_on,
    post_claim,
    complete,
    make_host_report,
    published,
    result,
    run_on,
    submit_as,
)
from remote_exec.app import ClaimRequest, ReportRequest
from remote_exec.coordinator import HostReport

from .conftest import Backend, coordinator_process


class PendingLocality(BaseModel):
    pending_registered: int
    pending_finished: int
    pending_failed: int
    pending_hit: int
    pending_quarantined: int
    pending_held: int
    pending_held_ms_total: int
    held_waits: int


class PublicationQueue(BaseModel):
    locality: PendingLocality


async def test_the_uploading_host_takes_a_build_of_its_theory_at_once(
    http: httpx.AsyncClient,
    cache: FakeCache,
) -> None:
    await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=True)
    await submit_as(http, "b1", "b")
    claimed = await claim_on(http, "host-1")
    assert claimed is not None and claimed["theory"] == "pkg:b" and claimed["last_host"]
    queue = await http.get("/v1/queue", headers=CLIENT)
    assert queue.status_code == 200, queue.text
    counts = PublicationQueue.model_validate_json(queue.content).locality
    assert (counts.pending_hit, counts.pending_held, counts.held_waits) == (1, 0, 0)


async def test_a_restarted_coordinator_holds_nothing_for_an_upload_begun_before(
    cache: FakeCache,
    coordinator_binary: Backend,
    coordinator_environment: Mapping[str, str],
) -> None:
    async with (
        coordinator_process(coordinator_binary, coordinator_environment) as prior,
        httpx.AsyncClient(base_url=prior.url, trust_env=False) as http,
    ):
        token = await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=True)
    async with (
        coordinator_process(coordinator_binary, coordinator_environment) as restarted,
        httpx.AsyncClient(base_url=restarted.url, trust_env=False) as http,
    ):
        await published(http, token)
        queue = await http.get("/v1/queue", headers=CLIENT)
        assert queue.status_code == 200, queue.text
        counts = PublicationQueue.model_validate_json(queue.content).locality
        assert (counts.pending_registered, counts.pending_finished, counts.pending_failed) == (0, 0, 0)

        await submit_as(http, "b1", "b")
        claimed = await claim_on(http, "host-2")
        assert claimed is not None and claimed["theory"] == "pkg:b" and not claimed.get("last_host")


async def test_a_quarantined_host_s_result_registers_no_pending_publication(http: httpx.AsyncClient) -> None:
    await submit_as(http, "b0", "b")
    claimed = await claim_on(http, "publisher")
    assert claimed is not None
    low_disk = ReportRequest(tier="standard", worker="disk-reporter", host=make_host_report("publisher", disk_free=0))
    reported = await http.post("/v1/work/report", json=low_disk.model_dump(mode="json"), headers=WORKER)
    assert reported.status_code == 204, reported.text
    token = claimed["attempt_token"]
    response = await complete(http, token, result("b0", "failed", "proof", deps_key=D1, publication="pending"))
    assert response.status_code == 200, response.text
    await published(http, token)
    queue = await http.get("/v1/queue", headers=CLIENT)
    assert queue.status_code == 200, queue.text
    counts = PublicationQueue.model_validate_json(queue.content).locality
    assert (counts.pending_registered, counts.pending_quarantined, counts.pending_finished) == (1, 1, 0)


@pytest.mark.parametrize("ok", (True, False))
async def test_a_build_left_for_a_host_uploading_its_theory_s_state_is_held_until_the_upload_ends(
    http: httpx.AsyncClient,
    cache: FakeCache,
    ok: bool,
) -> None:
    token = await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=True)
    await submit_as(http, "b1", "b")
    assert await claim_on(http, "host-3") is None
    foreign = ClaimRequest(tier="standard", worker="foreign", wait_s=8, host=HostReport(id="host-3"))
    waiting = asyncio.create_task(post_claim(http, foreign.model_dump(mode="json"), timeout=10))
    try:
        done, _ = await asyncio.wait([waiting], timeout=1)
        assert not done
        await published(http, token, ok)
        response = await asyncio.wait_for(waiting, 1)
        assert response.status_code == 200 and response.json()["theory"] == "pkg:b", response.text
        await published(http, token, ok)
        queue = await http.get("/v1/queue", headers=CLIENT)
        assert queue.status_code == 200, queue.text
        counts = PublicationQueue.model_validate_json(queue.content).locality
        assert (counts.pending_registered, counts.pending_held) == (1, 1)
        assert (counts.pending_finished, counts.pending_failed) == (int(ok), int(not ok))
        assert counts.pending_held_ms_total >= 1000
    finally:
        waiting.cancel()
        await asyncio.gather(waiting, return_exceptions=True)
