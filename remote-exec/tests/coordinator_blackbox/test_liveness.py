"""Run both HTTP herds against the Rust binary, with the watchdog outside its process."""

import asyncio
import re
import time
from collections import Counter
from collections.abc import Mapping
from dataclasses import dataclass

import httpx
import pytest
import sqlalchemy as sa
from sqlalchemy.ext.asyncio import AsyncEngine

from helpers import CLIENT, WORKER, FakeCache, post_claim, submit, wait_until
from remote_exec.app import ReportRequest
from liveness_herd import (
    CHECK_HOSTS,
    CHECKS_PER_HOST,
    CheckLoad,
    check_worker_herd,
    herd,
    host_report,
)

from .conftest import ServerAddress, wait_for_blocked_backend

PARKED = re.compile(r'claim parked worker="([^"]*)" host="([^"]*)" category="([^"]*)" quarantined=(\w+)')
RESUMED = re.compile(r'claim resumed worker="([^"]*)" host="([^"]*)" category="([^"]*)" reason="([^"]*)"')
HELD = re.compile(r'check held host="([^"]+)" until_ms=(\d+)')
POLLED = re.compile(r'claim polled worker="([^"]+)"')


@dataclass(frozen=True)
class Waiter:
    host: str
    category: str


@dataclass(frozen=True)
class Wake:
    worker: str
    reason: str


@pytest.fixture
def coordinator_overrides(monkeypatch: pytest.MonkeyPatch) -> Mapping[str, str]:
    monkeypatch.setenv("RUST_LOG", "holbuild_remote_exec_coordinator::work=trace,sqlx::pool::acquire=trace")
    return {"SWEEP_SECONDS": "60"}


class ProcessObservation:
    def __init__(
        self,
        http: httpx.AsyncClient,
        server: ServerAddress,
        db: AsyncEngine,
        cache: FakeCache,
    ) -> None:
        self.http = http
        self.server = server
        self.db = db
        self.cache = cache
        self.cursor = 0
        self.waiting: dict[str, Waiter] = {}
        self.wakes: list[Wake] = []
        self.checkouts = 0
        self.empty_ranking = False
        self.stale_ranking = False
        self.held_until: dict[str, int] = {}
        self.polls: Counter[str] = Counter()
        self.base: frozenset[str] = frozenset()
        self.base_from = 0
        self.check_from = 0

    def refresh(self) -> None:
        for line in self.server.output[self.cursor :]:
            if found := PARKED.search(line):
                worker, host, kind, quarantined = found.groups()
                if quarantined == "false":
                    self.waiting[worker] = Waiter(host, kind)
            elif found := RESUMED.search(line):
                worker, _, _, reason = found.groups()
                self.waiting.pop(worker, None)
                self.wakes.append(Wake(worker, reason))
            elif "sqlx::pool::acquire: acquired connection" in line:
                self.checkouts += 1
            elif "build ranking read" in line and "candidates=0" in line:
                self.empty_ranking = True
                self.stale_ranking |= "current=false" in line
            elif found := HELD.search(line):
                self.held_until[found[1]] = max(self.held_until.get(found[1], 0), int(found[2]))
            elif found := POLLED.search(line):
                self.polls[found[1]] += 1
            self.cursor += 1

    async def publish(self, key: str) -> None:
        self.cache.keys.add(key)

    async def arm(self) -> None:
        def ready() -> bool:
            self.refresh()
            return self.empty_ranking and sum(worker.startswith("load-") for worker in self.waiting) == 400

        await wait_until(ready, 10)
        finished = await submit(self.http, [])
        async with asyncio.TaskGroup() as group:
            async with self.db.begin() as conn:
                await conn.exec_driver_sql("LOCK TABLE actions IN ACCESS EXCLUSIVE MODE")
                reading = group.create_task(post_claim(self.http, {"worker": "stale-rank", "tier": "high"}))
                await wait_for_blocked_backend(conn, 2)
                response = await self.http.post(f"/v1/batches/{finished}/cancel", headers=CLIENT)
                assert response.status_code == 200 and response.json()["state"] == "done", response.text
            assert (await reading).status_code == 204

        def saw_stale_read() -> bool:
            self.refresh()
            return self.stale_ranking

        await wait_until(saw_stale_read, 1)

    async def held_check(self) -> bool:
        def held() -> bool:
            self.refresh()
            return self.is_held("check-saver")

        await wait_until(held, 1)
        return True

    async def wait_at_base(self) -> None:
        def some_waiters() -> bool:
            self.refresh()
            self.base = frozenset(worker for worker, wait in self.waiting.items() if wait.host == "at-base")
            return len(self.base) == 8

        await wait_until(some_waiters, 2)
        self.base_from = len(self.wakes)

    async def wakes_at_base(self) -> int:
        self.refresh()
        return sum(wake.worker in self.base and wake.reason == "notification" for wake in self.wakes[self.base_from :])

    async def report_at_base(self, body: ReportRequest) -> int:
        response = await self.http.post("/v1/work/report", json=body.model_dump(mode="json"), headers=WORKER)
        assert response.status_code == 204, response.text

        def woke() -> bool:
            self.refresh()
            return any(w.worker in self.base and w.reason == "notification" for w in self.wakes[self.base_from :])

        await wait_until(woke, 1)
        return await self.wakes_at_base()

    async def check_load(self) -> CheckLoad:
        self.refresh()
        checks = sum(wait.category == "check" for wait in self.waiting.values())
        return CheckLoad(checks, len(self.waiting) - checks, self.checkouts, self.is_held("foreign-saver"))

    async def stable_checks(self) -> None:
        def parked() -> bool:
            self.refresh()
            return sum(wait.category == "check" for wait in self.waiting.values()) == CHECK_HOSTS * CHECKS_PER_HOST

        await wait_until(parked, 2)
        self.check_from = len(self.wakes)

    def woke_for_target(self, worker: str) -> bool:
        self.refresh()
        return Wake(worker, "notification") in self.wakes[self.check_from :]

    async def release_room(self) -> int:
        async def caller(worker: str, host: str, tier: str) -> httpx.Response:
            return await post_claim(
                self.http,
                {"worker": worker, "host": host_report(host), "tier": tier, "wait_s": 6},
                timeout=7,
            )

        async with asyncio.TaskGroup() as group:
            waiter = group.create_task(caller("room-waiter", "checks-0", "standard"))
            await wait_until(lambda: self.is_parked("room-waiter"), 2)
            async with self.db.begin() as conn:
                await conn.exec_driver_sql("LOCK TABLE actions IN ACCESS EXCLUSIVE MODE")
                observer = group.create_task(caller("room-observer", "foreign-saver", "high"))
                await wait_for_blocked_backend(conn, 2)
                response = await self.http.post(
                    "/v1/work/report",
                    headers=WORKER,
                    json=ReportRequest(tier="standard", worker="ordinary", host=host_report("checks-0")).model_dump(
                        mode="json"
                    ),
                )
                assert response.status_code == 204, response.text
                await wait_until(lambda: self.did_wake("room-waiter"), 1)
            await wait_until(lambda: self.is_parked("room-observer"), 2)
            waiter.cancel()
            observer.cancel()
        self.refresh()
        return self.polls["room-observer"]

    def is_held(self, host: str) -> bool:
        return self.held_until.get(host, 0) > time.time_ns() // 1_000_000

    def is_parked(self, worker: str) -> bool:
        self.refresh()
        return worker in self.waiting

    def did_wake(self, worker: str) -> bool:
        self.refresh()
        return Wake(worker, "notification") in self.wakes


@pytest.mark.parametrize("coordinator_binary", ["rust"], indirect=True)
@pytest.mark.parametrize("check_workers", [False, True], ids=["400-ordinary", "160-check"])
async def test_claimers_keep_rust_http_live(
    coordinator_address: ServerAddress,
    remote_exec_engine: AsyncEngine,
    cache: FakeCache,
    check_workers: bool,
) -> None:
    async with remote_exec_engine.begin() as conn:
        hints = sa.table("peak_hints", *(sa.column(name) for name in ("package", "theory", "profile", "peak_rss_mb")))
        await conn.execute(
            hints.insert(),
            [
                {"package": "pkg", "theory": theory, "profile": "default", "peak_rss_mb": 1001}
                for theory in ("at-base-next", "held-high")
            ],
        )
    limits = httpx.Limits(max_connections=490, max_keepalive_connections=490)
    async with (
        asyncio.timeout(18),
        httpx.AsyncClient(base_url=coordinator_address.url, limits=limits, timeout=4, trust_env=False) as http,
    ):
        control = ProcessObservation(http, coordinator_address, remote_exec_engine, cache)
        if check_workers:
            winner = await check_worker_herd(http, control)
            assert control.woke_for_target(winner), f"{winner} granted without a targeted notification"
        else:
            try:
                await herd(http, control)
            except BaseException:
                control.refresh()
                print(
                    f"400-claimer failure: {control.checkouts} checkouts, {len(control.waiting)} parked, "
                    f"stale ranking seen={control.stale_ranking}"
                )
                failures = [line for line in coordinator_address.output if " failed" in line or " 503 " in line]
                print("".join(failures[-20:]), end="")
                raise
