"""Bounded HTTP claimer herd against real Postgres and the coordinator's normal pool."""

import asyncio
import cProfile
import os
import pstats
import socket
import sys
import time
from collections import Counter, defaultdict
from contextlib import AsyncExitStack, nullcontext
from dataclasses import dataclass
from pathlib import Path
from uuid import UUID

import asyncpg
import httpx
import pytest
import sqlalchemy as sa
import uvicorn
from pydantic import TypeAdapter

from remote_exec import coordinator as coordinator_module
from remote_exec.app import ClaimRequest, HeartbeatRequest, ReportRequest, create_app
from remote_exec.coordinator import Coordinator, sql
from conftest import single_action_statistics
from helpers import (
    CLIENT, WORKER, FakeCache, ac_key, batch_text, complete, gate_dag, input_key, make_host_report, make_settings,
    mixed_dags, post_claim, result, sql_listener, submit, submit_as, submit_text, wait_until,
)


CHECK_HOSTS = 20
CHECKS_PER_HOST = 8
IDLE_ORDINARY_WORKERS = 96
CHECK_RECHECK_SECONDS = 0.5


@dataclass
class DatabaseLoad:
    checkouts: int = 0
    statements: int = 0


@dataclass(frozen=True)
class CheckLoad:
    waiters: int
    ordinary_waiters: int
    checkouts: int
    held: bool


@dataclass(frozen=True)
class ReportWork:
    saver_checks: int
    room_steps: int


@pytest.mark.parametrize("workload", ["400-ordinary", "160-check", "mixed-leases"])
async def test_claimers_keep_http_live(coordinator: Coordinator, workload: str) -> None:
    statistics = single_action_statistics(coordinator) if workload == "mixed-leases" else nullcontext()
    async with statistics:
        await run_claimers(coordinator, workload)


async def run_claimers(coordinator: Coordinator, workload: str) -> None:
    check_workers = workload == "160-check"
    mixed = workload == "mixed-leases"
    # A timeout on the server loop cannot interrupt a non-yielding completed-task retry.
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("REMOTE_EXEC_", "HOLBUILD_REMOTE_CACHE_"))}
    env["PYTHONPATH"] = str(Path(__file__).resolve().parents[1])
    process = await asyncio.create_subprocess_exec(
        sys.executable, str(Path(__file__).resolve()),
        coordinator.engine.url.render_as_string(hide_password=False), str(int(check_workers)), env=env,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT,
    )
    communicating = None
    started = time.monotonic()
    try:
        # This watchdog runs outside the server process, including when its loop stops yielding.
        async with asyncio.timeout(60 if mixed else 18):
            assert process.stdout is not None
            address = (await process.stdout.readline()).decode().strip()
            communicating = asyncio.create_task(process.communicate())
            assert address.startswith("http://127.0.0.1:"), address
            if mixed:
                print(f"mixed setup server ready: {time.monotonic() - started:.3f}s", flush=True)
            connections = 600 if mixed else 490
            limits = httpx.Limits(max_connections=connections, max_keepalive_connections=connections)
            async with httpx.AsyncClient(base_url=address, limits=limits, timeout=8 if mixed else 4,
                                         trust_env=False) as http:
                run = {"400-ordinary": herd, "160-check": check_worker_herd, "mixed-leases": mixed_lease_herd}[workload]
                await run(http)
                response = await http.get("/_test/database-load")
                response.raise_for_status()
                load = TypeAdapter(DatabaseLoad).validate_json(response.content)
                assert load.statements > 0 and load.checkouts > 0
                print(f"database load: statements={load.statements}, checkouts={load.checkouts}")
    finally:
        if process.returncode is None:
            process.kill()
        output, _ = await communicating if communicating else await process.communicate()
        print(output.decode(), end="")
    if workload == "400-ordinary":
        assert b"400 HTTP waiters" in output and b"completed stale ranking installed" in output, output.decode()


async def serve(url: str, *, check_workers: bool) -> None:
    """Serve the normal coordinator pool independently of the HTTP load generator."""
    settings = make_settings(url, cache_url="http://cache.test")
    coordinator = Coordinator.from_settings(settings)
    cache = FakeCache()
    await coordinator.cache.aclose()
    coordinator.cache = httpx.AsyncClient(transport=httpx.MockTransport(cache.handle_async))
    # Establish the normal pool before the timed herd; keep its size, overflow and timeout unchanged.
    async with AsyncExitStack() as connections:
        for _ in range(settings.database_pool_size):
            conn = await connections.enter_async_context(coordinator.engine.connect())
            await conn.execute(sa.text("SELECT 1"))
    async with coordinator.engine.begin() as conn:
        hints = sa.table("peak_hints", *(sa.column(name) for name in ("package", "theory", "profile", "peak_rss_mb")))
        await conn.execute(hints.insert(), [
            {"package": "pkg", "theory": theory, "profile": "default", "peak_rss_mb": settings.standard_tier_mb + 1}
            for theory in ("at-base-next", "held-high")
        ])
    app = create_app(coordinator, settings)
    full_host_waits: list[asyncio.Future] = []

    load = DatabaseLoad()

    @sa.event.listens_for(coordinator.engine.sync_engine, "checkout")
    def checked_out(
        _connection: sa.engine.interfaces.DBAPIConnection,
        _record: sa.pool.ConnectionPoolEntry,
        _proxy: sa.pool.PoolProxiedConnection,
    ) -> None:
        load.checkouts += 1

    @sa.event.listens_for(coordinator.engine.sync_engine, "after_cursor_execute")
    def statement_executed(
        _conn: sa.engine.Connection, _cursor: sa.engine.interfaces.DBAPICursor, _statement: str,
        _parameters: sa.engine.interfaces._DBAPIAnyExecuteParams, _context: sa.engine.ExecutionContext,
        _executemany: bool,
    ) -> None:
        load.statements += 1

    @app.get("/_test/database-load")
    async def database_load() -> DatabaseLoad:
        return load

    @app.post("/_test/parked-checks")
    async def parked_checks(count: int) -> None:
        await wait_until(lambda: sum(waiter.kind == "check" for waiter in coordinator.claim_waiters) == count)

    @app.post("/_test/report-work")
    async def report_work(body: ReportRequest) -> ReportWork:
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://test") as local:
            with cProfile.Profile() as profile:
                response = await local.post("/v1/work/report", json=body.model_dump(mode="json"), headers=WORKER)
            response.raise_for_status()
        stats = pstats.Stats(profile).stats
        host_file = coordinator.hosts.saver_unavailable.__code__.co_filename
        return ReportWork(
            sum(calls for (path, _, name), (_, calls, *_) in stats.items()
                if path == host_file and name == "saver_unavailable"),
            sum(calls for (path, _, name), (_, calls, *_) in stats.items()
                if path == host_file and name == "_active_children"),
        )

    if check_workers:
        coordinator_module.CLAIM_RECHECK_SECONDS = CHECK_RECHECK_SECONDS

        def parked_check_wakes() -> set[asyncio.Future]:
            return {waiter.wake for waiter in coordinator.claim_waiters if waiter.kind == "check"}

        @app.get("/_test/check-load")
        async def check_load() -> CheckLoad:
            checks = len(parked_check_wakes())
            return CheckLoad(
                checks, len(coordinator.claim_waiters) - checks, load.checkouts,
                any(route.hosts == frozenset({"foreign-saver"}) for route in coordinator.check_routes.values()),
            )

        @app.post("/_test/park-long-checks")
        async def park_long_checks() -> None:
            short_waits = parked_check_wakes()
            coordinator_module.CLAIM_RECHECK_SECONDS = 60
            while True:
                waits = parked_check_wakes()
                if len(waits) == CHECK_HOSTS * CHECKS_PER_HOST and waits.isdisjoint(short_waits):
                    return
                await asyncio.sleep(0.01)

        @app.post("/_test/room-release")
        async def room_release() -> int:
            return await count_polls_across_room_release(coordinator)

    async def parked_base_wakes() -> list[asyncio.Future]:
        while True:
            waits = [w.wake for w in coordinator.claim_waiters if w.rank.host_id == "at-base" and not w.wake.done()]
            if len(waits) == 8:
                return waits
            await asyncio.sleep(0.01)

    @app.post("/_test/parked-at-base")
    async def parked_at_base() -> None:
        full_host_waits[:] = await parked_base_wakes()

    @app.get("/_test/woken-at-base")
    async def woken_at_base() -> int:
        return sum(wait.done() for wait in full_host_waits)

    @app.post("/_test/report-at-base")
    async def report_at_base(body: ReportRequest) -> int:
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://test") as local:
            waits = await parked_base_wakes()
            response = await local.post("/v1/work/report", json=body.model_dump(mode="json"), headers=WORKER)
            response.raise_for_status()
            return sum(wait.done() for wait in waits)

    @app.put("/_test/cache/{key}")
    async def publish(key: str) -> None:
        cache.keys.add(key)

    @app.get("/_test/held-check")
    async def held_check() -> bool:
        return any(route.hosts == frozenset({"check-saver"}) for route in coordinator.check_routes.values())

    @app.post("/_test/arm")
    async def arm() -> None:
        while len(coordinator.claim_waiters) != 400:
            await asyncio.sleep(0.01)
        print("400 HTTP waiters", flush=True)
        key = ("standard",)
        stale = asyncio.create_task(coordinator._current_ranking(key))
        await stale
        coordinator.rankings.clear()
        coordinator.ranking_reads[key] = stale
        coordinator.rankings_forgotten += 1
        print("completed stale ranking installed; waking HTTP claims", flush=True)

    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        sock.listen(2048)
        print(f"http://127.0.0.1:{sock.getsockname()[1]}", flush=True)
        # Keep idle sockets beyond this test's watchdog, so reuse cannot race a server keep-alive close.
        server = uvicorn.Server(uvicorn.Config(app, log_level="critical", timeout_graceful_shutdown=0,
                                             timeout_keep_alive=30))
        await server.serve(sockets=[sock])


def host_report(host: str) -> dict:
    return {"id": host, "mem_available": 18 << 30, "memory_short": False, "disk_free": 100 << 30}


async def count_polls_across_room_release(coordinator: Coordinator) -> int:
    reading, resume = asyncio.Event(), asyncio.Event()
    polls = 0

    async def pause_read(_connection: asyncpg.Connection) -> None:
        reading.set()
        await resume.wait()

    def after_read(
        conn: sa.engine.Connection, _cursor: sa.engine.interfaces.DBAPICursor, _statement: str,
        _parameters: sa.engine.interfaces._DBAPIAnyExecuteParams, context: sa.engine.ExecutionContext,
        _executemany: bool,
    ) -> None:
        nonlocal polls
        if (
            context.compiled is not None and context.compiled.statement is sql.CLAIM_CANDIDATES
            and context.compiled_parameters[0]["tiers"] == ["high"]
        ):
            polls += 1
            if polls == 1:
                conn.connection.dbapi_connection.run_async(pause_read)

    recheck, ttl = coordinator_module.CLAIM_RECHECK_SECONDS, coordinator.settings.claim_ranking_seconds
    coordinator_module.CLAIM_RECHECK_SECONDS = 60
    coordinator.settings.claim_ranking_seconds = 0  # One high ranking read per eligible poll.
    coordinator.report_worker("foreign-saver", "room-observer", ["high"])
    try:
        async with asyncio.timeout(3), asyncio.TaskGroup() as group:
            local = group.create_task(coordinator.claim(["standard"], "room-waiter", 30, host_id="checks-0"))
            await wait_until(lambda: any(w.worker == "room-waiter" for w in coordinator.claim_waiters), 2)
            vacancy = next(w.wake for w in coordinator.claim_waiters if w.worker == "room-waiter")
            with sql_listener(coordinator.engine.sync_engine, "after_cursor_execute", after_read):
                peer = group.create_task(coordinator.claim(["high"], "room-observer", 30, host_id="foreign-saver"))
                await reading.wait()
                coordinator.report_worker("checks-0", "ordinary", ["standard"], idle=True)
                assert vacancy.done()
                resume.set()
                await wait_until(lambda: any(w.worker == "room-observer" for w in coordinator.claim_waiters), 2)
                peer.cancel()
            local.cancel()
    finally:
        coordinator_module.CLAIM_RECHECK_SECONDS = recheck
        coordinator.settings.claim_ranking_seconds = ttl
    return polls


async def check_worker_herd(http: httpx.AsyncClient) -> None:
    """Keep parked checkers across shared ranking rechecks and ordinary releases."""
    for host in ("foreign-saver", "checks-0"):
        seed = f"seed-{host}"
        await submit_as(http, seed, f"repeat-{host}")
        source = await post_claim(http, {"tier": "standard", "worker": f"seeder-{host}", "host": host_report(host)})
        assert source.status_code == 200, source.text
        claimed = source.json()
        assert claimed["theory"] == f"pkg:repeat-{host}", source.text
        # The foreign hold must outlast the watchdog, which exceeds the prefix publication cap.
        if host == "foreign-saver":
            record = result(
                seed, "failed", "proof", publication="pending", publication_scope="deps", deps_key=input_key(f"{seed}-deps"),
            )
        else:
            record = result(seed, "failed", "proof", publication="pending")
        response = await complete(http, claimed["attempt_token"], record)
        assert response.status_code == 200, response.text
        response = await http.post("/v1/work/report", headers=WORKER, json={
            "tier": "standard", "worker": f"seeder-{host}", "idle": True, "host": host_report(host),
        })
        assert response.status_code == 204, response.text
    response = await http.post("/v1/work/report", headers=WORKER, json={
        "tier": "standard", "worker": "foreign-check", "kind": "check",
        "host_workers": 32, "host": host_report("foreign-saver"),
    })
    assert response.status_code == 204, response.text
    await submit_as(http, "foreign-repeat", "repeat-foreign-saver")

    await submit(http, ["held-high"], probe="false")
    response = await post_claim(http, {
        "tier": "high", "worker": "high-saver", "host": host_report("foreign-saver"),
    })
    assert response.status_code == 200 and response.json()["theory"] == "pkg:held-high", response.text
    response = await complete(http, response.json()["attempt_token"], result(
        "held-high", "failed", "proof", publication="pending", publication_scope="deps", deps_key="a" * 64,
    ))
    assert response.status_code == 200, response.text
    response = await http.post("/v1/work/report", headers=WORKER, json={
        "tier": "high", "worker": "high-saver", "idle": True, "host": host_report("foreign-saver"),
    })
    assert response.status_code == 204, response.text

    producer = host_report("checks-0")
    response = await http.post("/v1/work/report", headers=WORKER, json={
        "tier": "standard", "worker": "check-0-0", "kind": "check", "host_workers": 1, "host": producer,
    })
    assert response.status_code == 204, response.text
    await submit(http, ["room-release"], probe="false")
    response = await post_claim(http, {"tier": "standard", "worker": "ordinary", "host": producer})
    assert response.status_code == 200 and response.json()["theory"] == "pkg:room-release", response.text
    assert (await http.put(f"/_test/cache/{ac_key('room-release')}")).is_success
    response = await complete(http, response.json()["attempt_token"], result("room-release", "built"))
    assert response.status_code == 200, response.text
    response = await http.post("/_test/room-release")
    assert response.status_code == 200, response.text
    room_release_polls = int(response.json())

    # Keep burst hosts on the packing line while the high builds wait for their saver's upload.
    high_builds = {f"held-{i}": "held-high" for i in range(IDLE_ORDINARY_WORKERS + 4)}
    await submit_text(http, batch_text(list(high_builds), theories=high_builds), params={"probe": "false"})
    assert (await http.get("/v1/queue", headers=CLIENT)).status_code == 200

    read = TypeAdapter(CheckLoad)

    async def load() -> CheckLoad:
        response = await http.get("/_test/check-load")
        assert response.status_code == 200, response.text
        return read.validate_json(response.content)

    async def check_worker(host: int, slot: int) -> httpx.Response:
        response = await post_claim(http, {
            "tier": "high", "also_claim": ["standard"], "kind": "check", "wait_s": 20,
            "worker": f"check-{host}-{slot}", "host": host_report(f"checks-{host}"),
            "host_workers": 1 if host == 0 else 32,
        }, timeout=25)
        assert response.status_code == 200, response.text
        return response

    async def idle_ordinary(index: int) -> None:
        response = await post_claim(http, {
            "tier": "high", "worker": f"idle-ordinary-{index}", "wait_s": 20, "ahead": bool(index % 2),
            "host": host_report(f"checks-{index % CHECK_HOSTS}"),
        }, timeout=25)
        assert response.status_code == 204, response.text

    async with asyncio.TaskGroup() as group:
        before = await load()
        workers = [
            group.create_task(check_worker(host, slot))
            for host in range(CHECK_HOSTS) for slot in range(CHECKS_PER_HOST)
        ]
        ordinary = [group.create_task(idle_ordinary(index)) for index in range(IDLE_ORDINARY_WORKERS)]
        async with asyncio.timeout(10):
            while (parked := await load()).waiters != len(workers) or parked.ordinary_waiters != len(ordinary):
                await asyncio.sleep(0.01)
            assert parked.held
            started = time.monotonic()
            queue_max = 0.0
            claim_max = 0.0
            complete_max = 0.0
            for i in range(12):
                name = f"ordinary-{i}"
                await submit(http, [name], probe="false")
                at = time.monotonic()
                response = await post_claim(http, {
                    "tier": "standard", "worker": "ordinary", "wait_s": 1, "host": producer,
                })
                claim_max = max(claim_max, time.monotonic() - at)
                assert response.status_code == 200 and response.json()["theory"] == f"pkg:{name}", response.text
                assert (await http.put(f"/_test/cache/{ac_key(name)}")).is_success
                at = time.monotonic()
                response = await complete(http, response.json()["attempt_token"], result(name, "built"))
                complete_max = max(complete_max, time.monotonic() - at)
                assert response.status_code == 200, response.text
                response = await http.post("/v1/work/report", headers=WORKER, json={
                    "tier": "standard", "worker": "ordinary", "idle": True, "host": producer,
                })
                assert response.status_code == 204, response.text
                at = time.monotonic()
                response = await http.get("/v1/queue", headers=CLIENT)
                queue_max = max(queue_max, time.monotonic() - at)
                assert response.status_code == 200, response.text
                await asyncio.sleep(CHECK_RECHECK_SECONDS / 5)
            assert time.monotonic() - started > 2 * CHECK_RECHECK_SECONDS
            loaded = await load()
            assert loaded.held
            initial_checkouts = parked.checkouts - before.checkouts
            load_checkouts = loaded.checkouts - parked.checkouts
            print(f"mixed claims: initial checkouts={initial_checkouts}, under load={load_checkouts}, "
                  f"claim={claim_max:.3f}s, complete={complete_max:.3f}s, queue={queue_max:.3f}s max, "
                  f"unrelated polls across room release={room_release_polls}", flush=True)
            assert load_checkouts < 250
            assert initial_checkouts < 100
            assert claim_max < 2, f"working claim took {claim_max:.3f}s"
            assert max(complete_max, queue_max) < 2, f"complete={complete_max:.3f}s queue={queue_max:.3f}s"
            assert room_release_polls == 1
            response = await http.post("/_test/park-long-checks")
            assert response.status_code == 200, response.text
            target = await submit_as(http, "local-repeat", "repeat-checks-0")
            done, _ = await asyncio.wait(workers, return_when=asyncio.FIRST_COMPLETED, timeout=2)
            assert len(done) == 1 and done <= set(workers[:CHECKS_PER_HOST])
            leased = next(iter(done)).result().json()
            assert leased["batch_id"] == str(target) and leased["last_host"]
        for task in [*workers, *ordinary]:
            task.cancel()


@dataclass(frozen=True)
class LeaseReply:
    attempt_token: UUID
    input_key: str


async def mixed_lease_herd(http: httpx.AsyncClient) -> None:
    started = last_phase = time.monotonic()
    hosts = [make_host_report(f"mixed-{i}", rank=1) for i in range(30)]
    host_workers = 24
    theories = [f"recheck-{i}" for i in range(len(hosts))]
    read_lease = TypeAdapter(LeaseReply)
    names: dict[str, str] = {}
    ordinary_claims: list[float] = []
    check_grants: list[float] = []
    edit_submitted_at: dict[str, float] = {}
    ordinary_completions: list[float] = []
    check_completions: list[float] = []

    def report_setup(phase: str) -> None:
        nonlocal last_phase
        now = time.monotonic()
        print(f"mixed setup {phase}: {now - last_phase:.3f}s, elapsed={now - started:.3f}s", flush=True)
        last_phase = now

    async def claim_mixed(worker: ClaimRequest, *, timed: bool = True) -> LeaseReply | None:
        started = time.monotonic()
        response = await post_claim(http, worker.model_dump(mode="json"), timeout=worker.wait_s + 4)
        assert response.status_code in (200, 204), response.text
        received = time.monotonic()
        if worker.kind == "check":
            assert received - started < worker.wait_s + 2, f"check poll took {received - started:.3f}s"
        if response.status_code == 204:
            return None
        lease = read_lease.validate_json(response.content)
        if timed:
            if worker.kind == "check":
                # The edit cannot be ready before its submission starts.
                check_grants.append(received - edit_submitted_at[lease.input_key])
            else:
                ordinary_claims.append(received - started)
        return lease

    async def finish(lease: LeaseReply, *, built: bool = False, save: bool = False) -> float:
        name = names[lease.input_key]
        if built:
            response = await http.put(f"/_test/cache/{ac_key(name)}")
            assert response.status_code == 200, response.text
        started = time.monotonic()
        if save:
            body = result(name, "failed", "proof", publication="pending")
        else:
            body = result(name, "built") if built else result(name, "failed", "proof")
        response = await complete(http, str(lease.attempt_token), body)
        assert response.status_code == 200, response.text
        return time.monotonic() - started

    for i, (host, theory) in enumerate(zip(hosts, theories, strict=True)):
        name = f"save-{i}"
        names[input_key(name)] = name
        await submit_as(http, name, theory)
        lease = await claim_mixed(ClaimRequest(tier="standard", worker=name, host=host), timed=False)
        assert lease is not None
        await finish(lease, save=True)
        published = await http.post(f"/v1/work/{lease.attempt_token}/published", headers=WORKER, json={"ok": True})
        assert published.status_code == 204, published.text
    report_setup("saver seeds")

    ordinary = [ClaimRequest(tier="high", also_claim=["standard"], worker=f"mixed-ordinary-{i}",
                             host=hosts[i % len(hosts)], ahead=True) for i in range(540)]
    for dag in mixed_dags():
        names.update((input_key(name), name) for name in dag.actions)
        await submit(http, dag.actions, dag.edges, speculative_loading=8)
    report_setup("mixed DAG submissions")
    leases: list[tuple[ClaimRequest, LeaseReply]] = []
    for first in range(0, len(ordinary), 30):
        workers = ordinary[first:first + 30]
        answers = await asyncio.gather(*(
            claim_mixed(worker.model_copy(update={"wait_s": 2}), timed=False) for worker in workers
        ))
        leases.extend((worker, lease) for worker, lease in zip(workers, answers, strict=True) if lease is not None)
    report_setup(f"initial claims ({len(leases)}/{len(ordinary)} leased)")
    assert len(leases) >= 480

    dag = gate_dag()
    names.update((input_key(name), name) for name in dag.actions)
    gate = batch_text(dag.actions, dag.edges)

    async def recheck(i: int) -> None:
        host = hosts[1 + i % (len(hosts) - 1)]
        worker = ClaimRequest(tier="high", also_claim=["standard"], worker=f"mixed-check-{i}", kind="check",
                              host=host, host_workers=host_workers, wait_s=28)
        lease = await claim_mixed(worker)
        if lease is not None:
            check_completions.append(await finish(lease))

    async def edit(i: int) -> None:
        await asyncio.sleep(i / 2.2)  # 132 submissions/minute, near the observed fleet peak.
        name = f"edit-{i}"
        key = input_key(name)
        names[key] = name
        edit_submitted_at[key] = time.monotonic()
        await submit_as(http, name, theories[i % len(theories)], priority=1)

    async def recycle(i: int, worker: ClaimRequest, lease: LeaseReply) -> None:
        await asyncio.sleep(i / 12)  # 720 heartbeats/minute, near the observed fleet peak.
        beat = await http.post(f"/v1/work/{lease.attempt_token}/heartbeat", headers=WORKER,
                               json=HeartbeatRequest(host=worker.host).model_dump(mode="json"))
        assert beat.status_code == 200, beat.text
        ordinary_completions.append(await finish(lease, built=True))
        await claim_mixed(worker)

    recycled = leases[::4]
    check_workers = 210
    reporting_checker = ReportRequest(tier="standard", worker="mixed-reporting-check", kind="check",
                                      host=hosts[0], host_workers=host_workers).model_dump(mode="json")
    response = await http.post("/v1/work/report", headers=WORKER, json=reporting_checker)
    assert response.status_code == 204, response.text
    async with asyncio.TaskGroup() as group:
        tasks: list[asyncio.Task[None | str]] = [
            group.create_task(recheck(i), name="check poll and completion") for i in range(check_workers)
        ]
        parked = await http.post("/_test/parked-checks", params={"count": check_workers})
        assert parked.status_code == 200, parked.text
        report_setup("check polls parked")
        # The reporter's repeat stays ready while other hosts' checkers are polling.
        await edit(0)
        report = await http.post("/_test/report-work", json=reporting_checker)
        assert report.status_code == 200, report.text
        report_setup("profiled report")
        work = TypeAdapter(ReportWork).validate_json(report.content)
        print(f"mixed report: {work.saver_checks} saver checks, {work.room_steps} room steps", flush=True)
        assert work.saver_checks == 1, work
        # The saver liveliness probe consumes one child before the full local room count.
        assert 0 < work.room_steps <= host_workers + 2, work
        tasks.append(group.create_task(
            submit_text(http, gate, params={"priority": 2, "speculative_loading": 8}, timeout=30), name="large graph submit",
        ))
        for i in range(1, 48):
            tasks.append(group.create_task(edit(i), name="scheduled edit"))
        for i, (worker, lease) in enumerate(recycled):
            tasks.append(group.create_task(recycle(i, worker, lease), name="ordinary recycle"))
        try:
            await asyncio.wait(tasks)
        except asyncio.CancelledError:
            pending = Counter(
                f"{task.get_name()} ({frame.f_code.co_name}:{frame.f_lineno})"
                for task in tasks if not task.done()
                for frame in task.get_stack(limit=1)
            )
            print(f"mixed workload cancelled with pending tasks: {dict(pending)}", flush=True)
            raise
    assert 4 * len(ordinary_claims) >= 3 * len(recycled), f"{len(ordinary_claims)}/{len(recycled)} ordinary reclaims"
    assert len(check_grants) >= len(hosts), f"{len(check_grants)} check grants"
    slow: list[str] = []
    for endpoint, durations, mean_limit in (
        ("ordinary reclaim", ordinary_claims, 0.3),
        ("check grant from edit submission", check_grants, None),
        ("ordinary completion", ordinary_completions, 0.3),
        ("check completion", check_completions, None),
    ):
        mean = sum(durations) / len(durations)
        maximum = max(durations)
        print(f"mixed room: {len(leases)} initial leases, {endpoint} n={len(durations)}, "
              f"mean={mean:.3f}s max={maximum:.3f}s", flush=True)
        if maximum >= 2:
            slow.append(f"{endpoint} max={maximum:.3f}s")
        if mean_limit is not None and mean >= mean_limit:
            slow.append(f"{endpoint} mean={mean:.3f}s")
    assert not slow, ", ".join(slow)


async def herd(http: httpx.AsyncClient) -> None:
    """Drain layered, shared-key batches while monitoring HTTP and a held lease."""
    published: defaultdict[str, asyncio.Event] = defaultdict(asyncio.Event)
    submitted, ahead_seen = asyncio.Event(), asyncio.Event()
    at_base_claimed = asyncio.Event()
    retried: set[str] = set()
    completed = 0
    ahead_claims = 0
    probe_count = 0
    probe_max = 0.0
    heartbeat_after_complete = 0
    started = time.monotonic()
    # Warm OpenAPI generation before measuring latency under load.
    assert (await http.get("/openapi.json")).status_code == 200

    cap = host_report("at-base")
    saver = host_report("check-saver")
    await submit_as(http, "seed", "repeat")
    source = await post_claim(http, {"tier": "standard", "worker": "seeder", "host": saver})
    assert source.status_code == 200 and source.json()["theory"] == "pkg:repeat"
    seed_token = source.json()["attempt_token"]
    response = await http.post(f"/v1/work/{seed_token}/complete", headers=WORKER,
                               content=result("seed", "failed", "proof", publication="pending"))
    assert response.status_code == 200
    await submit(http, ["held"], probe="false")
    response = await post_claim(http, {"tier": "standard", "worker": "held-probe", "host": cap})
    assert response.status_code == 200 and response.json()["theory"] == "pkg:held", response.text
    held = response.json()["attempt_token"]
    for host in (cap, saver):
        registration = {"tier": "standard", "worker": f"check-{host['id']}", "kind": "check",
                        "host_workers": 1 if host is cap else 16, "host": {"id": host["id"]}}
        assert (await http.post("/v1/work/report", json=registration, headers=WORKER)).status_code == 204

    async def worker(index: int) -> None:
        nonlocal completed, ahead_claims
        while True:
            identity = {"host": cap, "also_claim": ["high"]} if index >= 392 else {}
            response = await post_claim(http, {
                "tier": "standard", "worker": f"load-{index}", "wait_s": 20, "ahead": bool(index % 2), **identity,
            }, timeout=25)
            if response.status_code == 204:
                continue
            assert response.status_code == 200, f"claim: {response.status_code} {response.text}"
            claim = response.json()
            theory = claim["theory"].removeprefix("pkg:")
            if theory == "at-base-next":
                assert index >= 392
                at_base_claimed.set()
            name = "recheck" if theory == "repeat" else theory
            parents = claim["ahead_parents"]
            if parents:
                assert index % 2, "plain worker received an ahead lease"
                ahead_claims += 1
                ahead_seen.set()
                for parent in parents:
                    await published[parent["input_key"]].wait()
            await submitted.wait()
            if name.startswith("root-"):
                await ahead_seen.wait()
            if name.startswith("retry-") and name not in retried:
                retried.add(name)
                record = result(name, "failed", "unavailable")
            else:
                response = await http.put(f"/_test/cache/{ac_key(name)}")
                assert response.status_code == 200, response.text
                record = result(name, "built")
            response = await http.post(f"/v1/work/{claim['attempt_token']}/complete",
                                       headers=WORKER, content=record)
            assert response.status_code == 200, f"complete: {response.status_code} {response.text}"
            if "status=built" in record:
                completed += 1
                published[input_key(name)].set()

    full_host = {"id": "full-host", "cpu_idle_pct": 90.0, "mem_total": 64 << 30, "mem_available": 60 << 30,
                 "budget": 52 << 30, "reserved": 0, "leases": 0, "memory_short": False, "rank": 0,
                 "disk_free": 1 << 30, "disk_total": 200 << 30}  # as 0.14.57's workers still send it

    async def quarantined(index: int) -> None:
        """A worker on a host reporting too little disk: it waits apart from the herd and gets nothing."""
        while True:
            response = await post_claim(http, {
                "tier": "standard", "worker": f"full-{index}", "wait_s": 20, "host": full_host,
            }, timeout=25)
            assert response.status_code == 204, f"quarantined claim: {response.status_code} {response.text}"

    async def probes() -> None:
        nonlocal probe_count, probe_max, heartbeat_after_complete
        async with httpx.AsyncClient(base_url=str(http.base_url), timeout=2, trust_env=False) as probe:
            while True:
                for path in ("/openapi.json", "/v1/queue"):
                    at = time.monotonic()
                    response = await probe.get(path, headers=CLIENT)
                    elapsed = time.monotonic() - at
                    assert response.status_code == 200, f"{path}: {response.status_code} {response.text}"
                    assert elapsed < 2, f"{path} stalled for {elapsed:.2f}s"
                    probe_count += 1
                    probe_max = max(probe_max, elapsed)
                at = time.monotonic()
                response = await probe.post(f"/v1/work/{held}/heartbeat", headers=WORKER)
                elapsed = time.monotonic() - at
                assert response.status_code == 200, response.text
                assert elapsed < 2, f"heartbeat stalled for {elapsed:.2f}s"
                probe_max = max(probe_max, elapsed)
                if completed:
                    heartbeat_after_complete += 1
                await asyncio.sleep(0.05)

    async with asyncio.TaskGroup() as group:
        workers = [group.create_task(worker(i)) for i in range(400)]
        workers += [group.create_task(quarantined(i)) for i in range(40)]
        probing = group.create_task(probes())
        async with asyncio.timeout(12):
            response = await http.post("/_test/arm", timeout=12)
            assert response.status_code == 200, response.text
            probes_before = probe_count
            recheck = await submit_as(http, "recheck", "repeat")
            assert (await http.get("/_test/held-check")).json()
            batches = [str(recheck)]
            for i in range(40):
                root, child, retry = f"root-{i % 4}", f"child-{i}", f"retry-{i}"
                batches.append(await submit(http, [root, child, retry], [(child, root)],
                                            **({"speculative_loading": "2"} if i % 2 else {})))
            submitted.set()
            assert (await http.post(f"/v1/work/{seed_token}/published", json={"ok": True}, headers=WORKER)).status_code == 204
            for batch_id in batches:
                while True:
                    response = await http.get(f"/v1/batches/{batch_id}", headers=CLIENT)
                    assert response.status_code == 200, response.text
                    state = response.json()["state"]
                    if state != "running":
                        assert state == "done", response.text
                        break
                    await asyncio.sleep(0.01)
            while heartbeat_after_complete < 2:
                await asyncio.sleep(0.01)
            assert ahead_claims > 0 and completed >= 84 and len(retried) == 40
            assert probe_count - probes_before >= 4, "latency probes did not overlap load"
            # Stop heartbeats before completing their lease; the worker herd stays alive.
            probing.cancel()
            await asyncio.gather(probing, return_exceptions=True)
            await submit(http, ["at-base-next"], probe="false")
            assert (await http.post("/_test/parked-at-base")).is_success
            response = await http.put(f"/_test/cache/{ac_key('held')}")
            assert response.status_code == 200, response.text
            at = time.monotonic()
            response = await http.post(f"/v1/work/{held}/complete", headers=WORKER,
                                       content=result("held", "built"), timeout=2)
            assert response.status_code == 200, response.text
            assert time.monotonic() - at < 2, "held-lease completion stalled"
            assert not at_base_claimed.is_set()
            assert (await http.get("/_test/woken-at-base")).json() == 0
            response = await http.post(
                "/_test/report-at-base", json={"tier": "standard", "worker": "held-probe", "host": cap},
            )
            assert response.status_code == 200 and response.json() >= 1, response.text
            await at_base_claimed.wait()
        for task in workers:
            task.cancel()
    print(f"load passed: completed={completed}, ahead={ahead_claims}, retries={len(retried)}, "
          f"probes={probe_count}, heartbeats_after_complete={heartbeat_after_complete}, "
          f"max_probe_s={probe_max:.3f}, elapsed_s={time.monotonic()-started:.3f}",
          flush=True)


if __name__ == "__main__":
    uvicorn.Config("remote_exec.app:app").setup_event_loop()
    asyncio.run(serve(sys.argv[1], check_workers=sys.argv[2] == "1"))
