import logging
from dataclasses import asdict
from datetime import timedelta
from types import ModuleType

import httpx
import pytest
import sqlalchemy as sa

from helpers import FakeCache, build, claim, claim_named, contention_lines, make_host_report, post_claim, submit
from remote_exec import coordinator as coordinator_module
from remote_exec.coordinator import Coordinator, hosts as hosts_module, sql


async def test_a_deeper_build_of_another_batch_passed_over_is_logged_once_with_the_kept_hosts(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture
) -> None:
    monkeypatch.setattr(coordinator_module, "CONTENTION_SAMPLE", 0.0)
    caplog.set_level(logging.INFO, logger="uvicorn.claims")
    await submit(http, ["a1", "a2"], priority="1")
    batch_b = await submit(http, ["p", "c"], [("c", "p")])
    host = asdict(make_host_report("1f2e3d4c-host", disk_free=100 << 30))
    body = {"tier": "standard", "worker": "1f2e3d4c/w1", "host": host}
    # A worker of the host not seen lately, which the line doesn't count.
    gone = coordinator.clock() - timedelta(seconds=hosts_module.HOST_REPORT_SECONDS)
    coordinator.hosts.workers.setdefault("1f2e3d4c-host", {})["1f2e3d4c/gone"] = hosts_module.WorkerSighting(
        gone, gone, ("standard",),
    )
    for name in ["a1", "a2"]:
        response = await post_claim(http, body)
        assert response.json()["theory"] == f"pkg:{name}", response.text
    # The second claim passes over p again within CONTENTION_WAIT_SECONDS: one line.
    (line,) = await contention_lines(coordinator, caplog)
    assert line.startswith("claim contention passed host=1f2e3d4c worker=1f2e3d4c/w1 tier=standard wait_s=- ")
    assert ",pkg:a1,p1,r0,a0,d0 " in line
    assert f" competitor={batch_b[:8]},pkg:p,p0,r0,a0,d1 " in line
    # The ranking as the claim chose a1, before it counted.
    assert " running_priority=0 priority_cap=128 capped=0 kept=1f2e3d4c:0:50.0:1" in line


@pytest.mark.parametrize("timing", ["ready", "retried", "missing-parent-result"])
async def test_contention_logs_wait_only_when_ready_time_is_known(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator,
    monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture, timing: str,
) -> None:
    monkeypatch.setattr(coordinator_module, "CONTENTION_SAMPLE", 0.0)
    caplog.set_level(logging.INFO, logger="uvicorn.claims")
    await submit(http, ["p", "c", "g"], [("c", "p"), ("g", "c")])
    await build(http, cache, "p")
    if timing == "ready":
        assert await contention_lines(coordinator, caplog) == []
    async with coordinator.engine.begin() as conn:
        # Backdate submission to distinguish it from the parent's result time.
        await conn.execute(sa.text("UPDATE batches SET created_at = now() - interval '1 hour'"))
        if timing == "missing-parent-result":
            # A cached parent or one built in another batch may have no result time here.
            await conn.execute(sa.text("UPDATE actions SET finished_at = NULL WHERE theory = 'pkg:p'"))
        else:
            await conn.execute(sa.text(
                "UPDATE actions SET finished_at = now() - interval '30 seconds' WHERE theory = 'pkg:p'"
            ))
        if timing == "retried":
            await conn.execute(sa.text(
                "UPDATE actions SET last_claimed_at = now() - interval '20 seconds' WHERE theory = 'pkg:c'"
            ))
    if timing != "ready":
        # A retry or a missing parent result leaves the ready time unknown.
        await claim_named(http, "c")
        assert await contention_lines(coordinator, caplog) == []
        return
    await claim_named(http, "c", worker="w1")
    (line,) = await contention_lines(coordinator, caplog)
    assert line.startswith("claim contention slow host=- worker=w1 tier=standard wait_s=")
    assert 29 < float(line.split("wait_s=")[1].split()[0]) < 60
    # Running as the shared ranking counts it, the claim of p included.
    assert ",pkg:c,p0,r1,a0,d1 competitor=- " in line


async def test_a_sample_of_contested_claims_is_logged(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture
) -> None:
    caplog.set_level(logging.INFO, logger="uvicorn.claims")
    await submit(http, ["a"])
    await submit(http, ["b"])
    await submit(http, ["only"])
    monkeypatch.setattr(coordinator_module, "CONTENTION_SAMPLE", 0.0)
    await claim(http)
    assert await contention_lines(coordinator, caplog) == []
    monkeypatch.setattr(coordinator_module, "CONTENTION_SAMPLE", 1.0)
    await claim(http)
    (line,) = await contention_lines(coordinator, caplog)
    assert line.startswith("claim contention sample ")
    # A claim no other batch contests isn't sampled.
    await claim(http)
    assert len(await contention_lines(coordinator, caplog)) == 1


@pytest.mark.parametrize(
    ("target", "name", "value"),
    [
        pytest.param(sql, "COUNT_WAITING_AHEAD", sa.text("SELECT no_such_column FROM actions"), id="count-query-failed"),
        pytest.param(coordinator_module, "CONTENTION_PENDING", 0, id="pending-queue-full"),
    ],
)
async def test_a_claim_is_leased_when_contention_counts_are_unavailable(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture,
    target: ModuleType, name: str, value: object,
) -> None:
    caplog.set_level(logging.INFO, logger="uvicorn.claims")
    monkeypatch.setattr(coordinator_module, "CONTENTION_SAMPLE", 1.0)
    monkeypatch.setattr(target, name, value)
    await submit(http, ["a"])
    await submit(http, ["b"])
    assert await claim(http) is not None
    (line,) = await contention_lines(coordinator, caplog)
    assert line.count(",a?,") == 2, line
