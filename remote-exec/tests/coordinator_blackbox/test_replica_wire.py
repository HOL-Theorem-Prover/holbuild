"""Claims served by independent coordinators using the same database."""

import asyncio
from collections.abc import AsyncIterator, Mapping

import httpx
import pytest
import pytest_asyncio
import sqlalchemy as sa
from sqlalchemy.ext.asyncio import AsyncEngine

from helpers import (
    WORKER,
    claim,
    claim_named,
    complete,
    input_key,
    post_claim,
    result,
    states,
    submit,
)

from .conftest import Backend, coordinator_process, wait_for_blocked_backend


RUN_ADMISSION = sa.select(sa.func.pg_advisory_xact_lock(1752132706, 1))


@pytest_asyncio.fixture
async def replica(
    coordinator_binary: Backend, coordinator_environment: Mapping[str, str]
) -> AsyncIterator[httpx.AsyncClient]:
    async with coordinator_process(coordinator_binary, coordinator_environment) as process:
        async with httpx.AsyncClient(base_url=process.url, timeout=5, trust_env=False) as http:
            yield http


@pytest.mark.parametrize(
    "coordinator_overrides",
    [pytest.param({"run_slots": 2, "run_floor": floor}, id=str(floor)) for floor in (1, 5)],
    indirect=True,
)
async def test_concurrent_coordinators_recheck_the_run_floor_under_the_admission_lock(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    coordinator_overrides: Mapping[str, int],
) -> None:
    await submit(http, [f"build{i}" for i in range(24)])
    for i in range(4):
        await submit(http, [f"run{i}"], **{"class": "run"})
    responses = await asyncio.gather(*(claim((http, replica)[i % 2], worker=f"w{i}") for i in range(12)))
    assert all(response is not None for response in responses)
    assert sum(response["theory"].startswith("pkg:run") for response in responses if response is not None) == min(
        coordinator_overrides["run_floor"],
        2,
    )


@pytest.mark.parametrize("coordinator_overrides", [{"run_slots": 2}], indirect=True)
async def test_concurrent_claims_on_separate_coordinators_cannot_exceed_run_slots(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    remote_exec_engine: AsyncEngine,
) -> None:
    for i in range(4):
        await submit(http, [f"r{i}a", f"r{i}b", f"r{i}c"], **{"class": "run"})
    responses = await asyncio.gather(*(claim((http, replica)[i % 2], worker=f"w{i}") for i in range(12)))
    assert sum(response is not None for response in responses) == 2
    actions = sa.table("actions", sa.column("state"))
    async with remote_exec_engine.connect() as connection:
        running = await connection.scalar(
            sa.select(sa.func.count()).select_from(actions).where(actions.c.state == "running")
        )
    assert running == 2


async def test_concurrent_claims_of_batches_sharing_keys_lease_each_key_once(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    remote_exec_engine: AsyncEngine,
) -> None:
    names = [f"k{i:02}" for i in range(20)]
    await submit(http, names)
    await submit(http, names)
    responses = await asyncio.gather(*(claim((http, replica)[i % 2], worker=f"w{i}") for i in range(40)))
    leases = sa.table("leases", sa.column("input_key"))
    async with remote_exec_engine.connect() as connection:
        leased = await connection.scalars(sa.select(leases.c.input_key))
        assert sorted(leased) == sorted(input_key(name) for name in names)
    assert sum(response is not None for response in responses) == len(names)


@pytest.mark.parametrize(
    "coordinator_overrides",
    [
        pytest.param(
            {"run_floor": floor, "run_slots": 2, "claim_ranking_seconds": 60},
            id=str(floor),
        )
        for floor in (0, 1)
    ],
    indirect=True,
)
async def test_fallback_run_admission_retries_a_build_made_ready_by_another_replica(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    remote_exec_engine: AsyncEngine,
    coordinator_overrides: Mapping[str, int],
) -> None:
    if coordinator_overrides["run_floor"]:
        await submit(http, ["running"], **{"class": "run"})
        await claim_named(http, "running")
    run_batch = await submit(http, ["run"], **{"class": "run"})
    async with asyncio.TaskGroup() as claims:
        async with remote_exec_engine.begin() as hold:
            await hold.execute(RUN_ADMISSION)
            waiting = claims.create_task(claim(http, worker="waiting"))
            await wait_for_blocked_backend(hold, 2)
            await submit(replica, ["build"])
            assert not waiting.done()
        response = await asyncio.wait_for(waiting, 2)
    assert response is not None and response["theory"] == "pkg:build"
    assert await states(http, run_batch) == {"run": "ready"}


@pytest.mark.parametrize(
    "coordinator_overrides",
    [
        pytest.param(
            {
                "run_floor": floor,
                "database_pool_size": 2,
                "database_pool_timeout_s": 0.2,
            },
            id=str(floor),
        )
        for floor in (0, 4)
    ],
    indirect=True,
)
async def test_run_admission_waiters_leave_connections_for_heartbeats_and_completions(
    http: httpx.AsyncClient,
    remote_exec_engine: AsyncEngine,
) -> None:
    await submit(http, ["build"])
    token = await claim_named(http, "build")
    await submit(http, ["run"], **{"class": "run"})
    async with asyncio.TaskGroup() as claims, remote_exec_engine.begin() as hold:
        await hold.execute(RUN_ADMISSION)
        waiting = [claims.create_task(claim(http, worker=f"w{i}")) for i in range(20)]
        await wait_for_blocked_backend(hold, 2)
        renewed = await http.post(f"/v1/work/{token}/heartbeat", headers=WORKER, timeout=2)
        assert renewed.is_success, renewed.text
        completed = await asyncio.wait_for(complete(http, token, result("build", "built")), 2)
        assert completed.is_success, completed.text
        for waiter in waiting:
            waiter.cancel()
    response = await claim(http, worker="after-cancel", wait_s=2)
    assert response is not None and response["theory"] == "pkg:run"


async def test_a_waiting_claim_finds_an_action_another_coordinator_process_made_ready(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
) -> None:
    body = {"tier": "standard", "worker": "w1", "wait_s": 10}
    async with asyncio.TaskGroup() as claims:
        waiting = claims.create_task(post_claim(replica, body, timeout=10))
        await asyncio.sleep(0.5)
        assert not waiting.done()
        await submit(http, ["a"])
        response = await asyncio.wait_for(waiting, 8)
    assert response.is_success and response.json()["theory"] == "pkg:a", response.text
