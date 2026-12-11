"""Verify parked claims and room release through real HTTP requests."""

import asyncio

import httpx
from sqlalchemy.ext.asyncio import AsyncEngine

from helpers import WORKER, FakeCache, ac_key, complete, complete_built, make_host_report, post_claim, result, submit
from helpers import submit_as
from remote_exec.app import ClaimRequest, ReportRequest

from .conftest import expect_span


async def report_idle(http: httpx.AsyncClient, report: ReportRequest) -> None:
    response = await http.post("/v1/work/report", json=report.model_dump(mode="json"), headers=WORKER)
    assert response.status_code == 204, response.text


async def test_ordinary_waiter_wakes_when_a_check_releases_host_room(
    http: httpx.AsyncClient,
    remote_exec_engine: AsyncEngine,
    cache: FakeCache,
) -> None:
    home = make_host_report("home")
    await submit_as(http, "seed", "repeat")
    seeder = ClaimRequest(tier="standard", worker="seeder", host=home)
    seeded = await post_claim(http, seeder.model_dump(mode="json"))
    assert seeded.status_code == 200 and seeded.json()["theory"] == "pkg:repeat", seeded.text
    cache.keys.add(ac_key("seed"))
    saved = await complete(http, seeded.json()["attempt_token"], result("seed", "built", checkpoint_target="true"))
    assert saved.is_success, saved.text

    await report_idle(http, ReportRequest(tier="standard", worker=seeder.worker, host=home))
    checker = ReportRequest(tier="standard", worker="check", host=home, kind="check", host_workers=1)
    await report_idle(http, checker)
    repeat = ClaimRequest(tier="standard", worker=checker.worker, host=home, kind="check", host_workers=1, wait_s=20)
    ordinary = ClaimRequest(tier="standard", worker="ordinary", host=home, ahead=True, wait_s=20)
    async with asyncio.TaskGroup() as group:
        waiting = group.create_task(post_claim(http, ordinary.model_dump(mode="json"), timeout=22))
        check = group.create_task(post_claim(http, repeat.model_dump(mode="json"), timeout=22))
        await expect_span(remote_exec_engine, "waiting", ordinary.worker, ended=False)
        await expect_span(remote_exec_engine, "waiting", repeat.worker, ended=False)
        await submit_as(http, "edit", "repeat")
        done, _ = await asyncio.wait((check, waiting), timeout=2, return_when=asyncio.FIRST_COMPLETED)
        assert done == {check}
        leased = check.result()
        assert leased.status_code == 200 and leased.json()["theory"] == "pkg:repeat", leased.text

        await submit(http, ["build"], probe="false")
        await complete_built(http, cache, leased.json()["attempt_token"], "edit")
        probe = ordinary.model_copy(update={"worker": "probe", "wait_s": 0})
        response = await post_claim(http, probe.model_dump(mode="json"))
        assert response.status_code == 204 and not waiting.done(), response.text
        await report_idle(http, checker)
        picked = await asyncio.wait_for(waiting, 2)
        assert picked.status_code == 200 and picked.json()["theory"] == "pkg:build", picked.text
