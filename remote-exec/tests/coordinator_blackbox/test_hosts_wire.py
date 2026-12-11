"""Observe host packing and quarantine through the deployed coordinator API."""

import re
from collections.abc import Mapping

import httpx

from helpers import (
    CLIENT,
    WORKER,
    FakeCache,
    claim_named,
    complete,
    complete_built,
    make_host_report,
    post_claim,
    result,
    run_on,
    submit,
    submit_as,
    wait_until,
)
from remote_exec.app import ClaimRequest, ReportRequest

from .conftest import Backend, ServerAddress, coordinator_process


async def report_workers(http: httpx.AsyncClient, host: str, rank: int, workers: int, tier: str = "high") -> None:
    for worker in range(workers):
        response = await http.post(
            "/v1/work/report",
            headers=WORKER,
            json={
                "tier": tier,
                "also_claim": ["standard"] if tier == "high" else [],
                "worker": f"{host}-{worker}",
                "host": {"id": host, "rank": rank, "memory_short": False},
            },
        )
        assert response.status_code == 204, response.text


async def test_idle_claim_reports_which_burst_host_fills_after_spot(http: httpx.AsyncClient) -> None:
    await report_workers(http, "od-a", 0, 8)
    await report_workers(http, "od-b", 0, 2)
    await report_workers(http, "spot", 1, 3)
    spilled = {}
    for host, rank, tier in [("od-a", 0, "high"), ("od-b", 0, "high"), ("spot", 1, "high"), ("od-b", 0, "standard")]:
        response = await post_claim(
            http,
            {
                "tier": tier,
                "also_claim": ["standard" if tier == "high" else "high"],
                "worker": f"{host}-{tier}",
                "host": {"id": host, "rank": rank, "memory_short": False},
            },
        )
        assert response.status_code == 204, response.text
        spilled[host, tier] = response.headers.get("Holbuild-Spilled")
    assert spilled == {
        ("od-a", "high"): None,
        ("od-b", "high"): "1",
        ("spot", "high"): None,
        ("od-b", "standard"): None,
    }


async def test_tail_host_stays_idle_until_work_exceeds_capacity_below_it(http: httpx.AsyncClient) -> None:
    await submit(http, ["a", "b"])
    await report_workers(http, "host-a", 0, 2)
    await report_workers(http, "host-b", 0, 1)
    request = {
        "tier": "high",
        "also_claim": ["standard"],
        "worker": "host-b-0",
        "host": {"id": "host-b"},
    }
    assert (await http.get("/v1/queue", headers=CLIENT)).status_code == 200
    assert (await post_claim(http, request)).status_code == 204
    await submit(http, ["c"])
    assert (await http.get("/v1/queue", headers=CLIENT)).status_code == 200
    assert (await post_claim(http, request)).status_code == 200


async def test_repeated_infrastructure_failures_quarantine_a_host_across_batches(http: httpx.AsyncClient) -> None:
    host = {
        "id": "broken",
        "mem_total": 64 << 30,
        "mem_available": 60 << 30,
        "disk_free": 100 << 30,
        "memory_short": False,
    }
    request = {"tier": "standard", "worker": "b", "host": host}
    for index in range(5):
        name = f"broken-{index}"
        batch_id = await submit(http, [name])
        claim = await post_claim(http, request)
        assert claim.status_code == 200, claim.text
        assert claim.json()["batch_id"] == batch_id
        response = await complete(http, claim.json()["attempt_token"], result(name, "failed", "toolchain"))
        assert response.status_code == 200, response.text
        cancel = await http.post(f"/v1/batches/{batch_id}/cancel", headers=CLIENT)
        assert cancel.status_code == 200, cancel.text
    await submit(http, ["next"])
    assert (await post_claim(http, request)).status_code == 204
    queue = await http.get("/v1/queue", headers=CLIENT)
    assert queue.status_code == 200, queue.text
    assert next(report for report in queue.json()["hosts"] if report["id"] == "broken")["quarantined"] == "failures"


async def report_check_capacity(http: httpx.AsyncClient, host: str) -> None:
    report = await http.post(
        "/v1/work/report",
        headers=WORKER,
        json={
            "tier": "standard",
            "worker": "checker",
            "kind": "check",
            "host_workers": 1,
            "host": {"id": host},
        },
    )
    assert report.status_code == 204, report.text


async def test_restart_counts_a_live_child_against_the_reported_host_base(
    coordinator_binary: Backend,
    coordinator_environment: Mapping[str, str],
    cache: FakeCache,
) -> None:
    host = {"id": "room", "mem_total": 64 << 30, "mem_available": 60 << 30, "memory_short": False}
    first = {"tier": "standard", "worker": "first", "host": host}
    second = {"tier": "standard", "worker": "second", "host": host}
    async with (
        coordinator_process(coordinator_binary, coordinator_environment) as before,
        httpx.AsyncClient(base_url=before.url, trust_env=False) as http,
    ):
        await report_check_capacity(http, "room")
        await submit(http, ["a", "b"])
        lease = await post_claim(http, first)
        assert lease.status_code == 200 and lease.json()["theory"] == "pkg:a", lease.text
        token = lease.json()["attempt_token"]
        assert (await post_claim(http, second)).status_code == 204

    async with (
        coordinator_process(coordinator_binary, coordinator_environment) as after,
        httpx.AsyncClient(base_url=after.url, trust_env=False) as http,
    ):
        heartbeat = await http.post(f"/v1/work/{token}/heartbeat", headers=WORKER, json={"host": host})
        assert heartbeat.status_code == 200, heartbeat.text
        assert (await post_claim(http, second)).status_code == 204
        await complete_built(http, cache, token, "a")
        report = await http.post("/v1/work/report", headers=WORKER, json=first)
        assert report.status_code == 204, report.text
        lease = await post_claim(http, second)
        assert lease.status_code == 200 and lease.json()["theory"] == "pkg:b", lease.text


async def test_claim_access_log_matches_the_coordinator_image_gate(
    http: httpx.AsyncClient,
    coordinator_address: ServerAddress,
) -> None:
    response = await post_claim(http, {"tier": "standard", "worker": "idle"})
    assert response.status_code == 204, response.text
    expected = re.compile(r'^INFO:     127\.0\.0\.1:[0-9]+ - "POST /v1/work/claim HTTP/1\.1" 204 No Content\n$')
    await wait_until(lambda: any(expected.fullmatch(line) for line in coordinator_address.output), timeout=3)


async def test_check_worker_cannot_claim_other_work(http: httpx.AsyncClient, cache: FakeCache) -> None:
    await run_on(http, cache, "home", "seed", "repeat", None, saves=True)
    await submit(http, ["parent", "ahead"], [("ahead", "parent")], speculative_loading="2", probe="false")
    await claim_named(http, "parent")
    await submit(http, ["batch"], probe="false")
    await submit_as(http, "run", "run", action_class="run")
    await submit_as(http, "first", "first")
    await submit_as(http, "repeat-edit", "repeat")

    report = ReportRequest(tier="standard", worker="away-ordinary", host=make_host_report("away"))
    response = await http.post("/v1/work/report", json=report.model_dump(mode="json"), headers=WORKER)
    assert response.status_code == 204, response.text
    check = ClaimRequest(
        tier="standard", worker="away-check", host=report.host, kind="check", host_workers=16, ahead=True
    )
    response = await post_claim(http, check.model_dump(mode="json"))
    assert response.status_code == 204, response.text
