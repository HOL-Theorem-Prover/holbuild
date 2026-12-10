"""Normal and ahead-only work have separate wake generations."""

import asyncio
from collections import Counter
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from dataclasses import asdict
from uuid import UUID

import asyncpg
import httpx
import pytest
import sqlalchemy as sa

from remote_exec import coordinator as coordinator_module
from remote_exec.coordinator import Claim, ClaimCtx, ClaimWaiter, Coordinator, Ranking, Wake, _claim_rank, records, sql
from remote_exec.coordinator.hosts import HostReport
from remote_exec.formats import parse_batch
from helpers import (
    FakeCache, ac_key, backdate_leases, batch_text, claim, claim_named, complete, complete_built, input_key,
    make_host_report, result, sql_listener, submit, submit_as, wait_until,
)


@asynccontextmanager
async def parked_burst_claims(
    coordinator: Coordinator, *, short: bool = False,
) -> AsyncIterator[dict[str, asyncio.Task[Claim | None]]]:
    tiers = ["high", "standard"]
    workers: dict[str, str] = {}
    for host, slots in [("tail", 1), ("second", 2), ("first", 2)]:
        coordinator.report_host(HostReport(id=host, rank=1, memory_short=short and host != "tail", leases=0))
        for slot in range(slots):
            worker = f"{host}-{slot}"
            coordinator.report_worker(host, worker, tiers)
            workers[worker] = host
    tasks: dict[str, asyncio.Task[Claim | None]] = {}
    try:
        for worker, host in workers.items():
            tasks[worker] = asyncio.create_task(coordinator.claim(tiers, worker, 30, host_id=host, host_rank=1))
            await wait_until(lambda: len(coordinator.claim_waiters) == len(tasks), 5)
        yield tasks
    finally:
        for task in tasks.values():
            task.cancel()
        await asyncio.gather(*tasks.values(), return_exceptions=True)


@pytest.mark.parametrize(
    ("source", "high", "expected"),
    [
        pytest.param("submit", 0, {"first": 2, "second": 2}, id="submit"),
        pytest.param("complete", 4, {"first": 2, "second": 2}, id="complete-high"),
        pytest.param("submit", 2, {"first": 2, "second": 2}, id="submit-mixed"),
        pytest.param("short", 2, {"first": 2, "second": 1}, id="submit-mixed-memory-short"),
        pytest.param("scale", 0, {"first": 2, "second": 2}, id="scale"),
        pytest.param("queue", 0, {"first": 2, "second": 2}, id="queue"),
        pytest.param("submit", 0, {"first": 1}, id="small-wave"),
        pytest.param("handoff", 0, {"first": 2, "second": 1}, id="handoff"),
    ],
)
async def test_a_ready_wave_wakes_only_the_hosts_needed_before_the_first_lease(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, monkeypatch: pytest.MonkeyPatch,
    source: str, high: int, expected: dict[str, int],
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    coordinator.settings.warm_workers = 0
    coordinator.settings.run_slots = 0
    coordinator.settings.claim_ranking_seconds = 3600
    builds = [f"child-{i}" for i in range(sum(expected.values()))]
    if high:
        async with coordinator.engine.begin() as conn:
            await conn.execute(
                sa.text("INSERT INTO peak_hints (package, theory, profile, peak_rss_mb) "
                        "SELECT 'pkg', t, 'default', 2000 FROM unnest(CAST(:builds AS text[])) t"),
                {"builds": builds[-high:]},
            )
    if source == "complete":
        await submit(http, ["parent", *builds], [(name, "parent") for name in builds])
        parent = await claim_named(http, "parent")
    if source == "short":
        coordinator.locality_index.host_keys = {
            "second": {f"pkg:{name}": None for name in builds[-high:]},
            "tail": {f"pkg:{builds[0]}": None},
        }
    async with parked_burst_claims(coordinator, short=source == "short") as tasks:
        waiters = coordinator.claim_waiters.copy()
        claim = coordinator._claim
        let_claim = asyncio.Event()

        # A lease can itself forward a wake. Hold claims until we have observed initial dispatch.
        async def parked_claim(tiers: list[str], ctx: ClaimCtx, *rest: object) -> tuple[Claim | None, float | None]:
            await let_claim.wait()
            return await claim(tiers, ctx, *rest)

        monkeypatch.setattr(coordinator, "_claim", parked_claim)
        ahead_changes = coordinator.ahead_changes
        recount = {"scale": coordinator.scale, "queue": coordinator.queue}.get(source)
        if recount is not None:
            peer = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
            await peer.submit(parse_batch(batch_text(builds)), "default")
            assert not any(waiter.wake.done() for waiter in waiters)
            await recount()
        elif source == "complete":
            await complete_built(http, cache, parent, "parent")
        else:
            await submit(http, builds)
        requests = list(zip(tasks.values(), waiters, strict=True))
        if source == "handoff":
            lost = next(task for task, waiter in requests if waiter.rank.host_id == "second" and waiter.wake.done())
            generation = coordinator.made_ready
            lost.cancel()
            await asyncio.gather(lost, return_exceptions=True)
            assert coordinator.made_ready == generation
        dispatched = [
            (task, waiter.rank.host_id) for task, waiter in requests if waiter.wake.done() and not task.cancelled()
        ]
        assert Counter(host for _, host in dispatched) == expected
        assert coordinator.ahead_changes == ahead_changes
        let_claim.set()
        claims = await asyncio.wait_for(asyncio.gather(*(task for task, _ in dispatched)), 5)
        assert {claimed.theory for claimed in claims if claimed is not None} == {f"pkg:{name}" for name in builds}


@pytest.mark.parametrize("short", [False, True])
async def test_handoff_after_a_sibling_leases_counts_remaining_builds_and_slots(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, short: bool,
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    coordinator.settings.warm_workers = 0
    async with parked_burst_claims(coordinator, short=short) as tasks:
        tail, *kept = [waiter.wake for waiter in coordinator.claim_waiters]
        claim = coordinator._claim
        let_claim = asyncio.Event()

        async def parked_claim(tiers: list[str], ctx: ClaimCtx, *rest: object) -> tuple[Claim | None, float | None]:
            if ctx.worker != "first-0":
                await let_claim.wait()
            return await claim(tiers, ctx, *rest)

        monkeypatch.setattr(coordinator, "_claim", parked_claim)
        await submit(http, ["a", "b", "c", "d"])
        assert all(wake.done() for wake in kept)
        assert not tail.done()
        assert await asyncio.wait_for(tasks["first-0"], 5) is not None
        assert coordinator.leased["standard"] == 1
        assert not tail.done()
        lost = tasks["second-0"]
        lost.cancel()
        await asyncio.gather(lost, return_exceptions=True)
        assert tail.done() == short


async def test_a_recount_retries_a_claim_reading_an_old_ranking(
    coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    coordinator.settings.claim_ranking_seconds = 3600
    coordinator.settings.run_slots = 0
    ranked, resume = asyncio.Event(), asyncio.Event()
    current_ranking = coordinator._current_ranking

    async def pause_first_read(
        tiers: tuple[str, ...], *, after: float = 0, ctx: ClaimCtx | None = None,
    ) -> Ranking:
        ranking = await current_ranking(tiers, after=after, ctx=ctx)
        if not ranked.is_set():
            assert not ranking.heap
            ranked.set()
            await resume.wait()
        return ranking

    monkeypatch.setattr(coordinator, "_current_ranking", pause_first_read)
    waiting = asyncio.create_task(coordinator.claim(["standard"], "worker", 30))
    try:
        await asyncio.wait_for(ranked.wait(), 5)
        assert not coordinator.claim_waiters
        peer = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
        await peer.submit(parse_batch(batch_text(["a"])), "default")
        await coordinator.scale()
        resume.set()
        claimed = await asyncio.wait_for(waiting, 5)
        assert claimed is not None and claimed.theory == "pkg:a"
    finally:
        waiting.cancel()
        await asyncio.gather(waiting, return_exceptions=True)


@pytest.mark.parametrize("ahead", [False, True])
async def test_ahead_changes_retry_only_capable_inflight_claims(
    coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, ahead: bool
) -> None:
    entered, go, retried = asyncio.Event(), asyncio.Event(), asyncio.Event()
    attempts = 0

    async def empty(tiers: list[str], ctx: ClaimCtx, *_: object) -> tuple[None, None]:
        nonlocal attempts
        attempts += 1
        if attempts == 1:
            entered.set()
            await go.wait()
        else:
            retried.set()
        return None, None

    async def no_ahead(read: object, tiers: list[str], ctx: ClaimCtx, **_: object) -> None:
        return None

    monkeypatch.setattr(coordinator, "_claim", empty)
    monkeypatch.setattr(coordinator, "_claim_ahead", no_ahead)
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    waiting = asyncio.create_task(coordinator.claim(["standard"], "w", 30, ahead=ahead))
    try:
        await asyncio.wait_for(entered.wait(), 2)
        coordinator._ahead_changed()
        go.set()
        if ahead:
            await asyncio.wait_for(retried.wait(), 2)
        await asyncio.wait_for(wait_until(lambda: len(coordinator.claim_waiters) == 1), 2)
        assert attempts == (2 if ahead else 1)
        assert coordinator.made_ready == 0
    finally:
        waiting.cancel()
        await asyncio.gather(waiting, return_exceptions=True)


async def test_idle_check_parks_without_checkout_or_foreign_hold_deadline(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch,
) -> None:
    tiers = ["standard"]
    home = make_host_report("home")
    await submit_as(http, "seed", "repeat")
    source = await claim(http, worker="seeder", host=asdict(home))
    assert source is not None
    assert (await complete(http, source["attempt_token"], result(
        "seed", "failed", "proof", publication="pending",
    ))).is_success
    coordinator.report_worker("home", "home-check", tiers, kind="check", host_workers=16)
    coordinator.report_host(make_host_report("away"))
    coordinator.report_worker("away", "away-check", tiers, kind="check", host_workers=16)
    await submit_as(http, "edit", "repeat")
    await submit(http, ["build"], probe="false")
    foreign, = coordinator.holds.checks.values()
    assert coordinator.check_routes[foreign.key].hosts == frozenset({"home"})
    coordinator.settings.claim_ranking_seconds = 3600
    ranking = await coordinator._current_ranking(tuple(tiers))
    heap = ranking.heap.copy()
    checkouts = 0

    def checked_out(*_args: object) -> None:
        nonlocal checkouts
        checkouts += 1

    attempt = coordinator._claim
    attempts: list[tuple[Claim | None, float | None]] = []

    async def claim_during_wakes(tiers: list[str], ctx: ClaimCtx, *args: object) -> tuple[Claim | None, float | None]:
        value = await attempt(tiers, ctx, *args)
        if not attempts:
            coordinator._wake_claim("standard")
            coordinator._wake_check(foreign)
        attempts.append(value)
        return value

    monkeypatch.setattr(coordinator, "_claim", claim_during_wakes)
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    sa.event.listen(coordinator.engine.sync_engine, "checkout", checked_out)
    waiting = asyncio.create_task(coordinator.claim(tiers, "away-check", 30, host_id="away", kind="check"))
    try:
        await wait_until(lambda: bool(coordinator.claim_waiters), 2)
        assert checkouts == 0
        assert attempts == [(None, None)]
        assert ranking.heap == heap
    finally:
        waiting.cancel()
        await asyncio.gather(waiting, return_exceptions=True)
        sa.event.remove(coordinator.engine.sync_engine, "checkout", checked_out)


@pytest.mark.parametrize("release", ["ready", "room", "during-read", "replica"])
async def test_check_claim_wakes_for_its_saver(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
    monkeypatch: pytest.MonkeyPatch, release: str,
) -> None:
    home = make_host_report("home")
    tiers = ["standard"]
    await submit_as(http, "seed", "repeat")
    source = await claim(http, worker="seeder", host=asdict(home))
    assert source is not None
    cache.keys.add(ac_key("seed"))
    assert (await complete(http, source["attempt_token"], result(
        "seed", "built", checkpoint_target="true",
    ))).is_success
    coordinator.report_worker("home", "check", tiers, kind="check", host_workers=1)
    if release == "room":
        await submit_as(http, "edit", "repeat")
        route, = coordinator.check_routes.values()
        assert route.unavailable == "target_full"
    else:
        coordinator.report_worker("home", "seeder", tiers, idle=True)

    ranked, resume = asyncio.Event(), asyncio.Event()
    current_ranking = coordinator._current_ranking

    async def pause_first_read(
        tiers: tuple[str, ...], *, after: float = 0, ctx: ClaimCtx | None = None,
    ) -> Ranking:
        ranking = await current_ranking(tiers, after=after, ctx=ctx)
        if not ranked.is_set():
            assert not ranking.heap
            ranked.set()
            await resume.wait()
        return ranking

    if release == "during-read":
        coordinator.settings.claim_ranking_seconds = 0
        monkeypatch.setattr(coordinator, "_current_ranking", pause_first_read)
    if release == "replica":
        coordinator.settings.claim_ranking_seconds = 0.05
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 0.05 if release == "replica" else 60)
    waiting = asyncio.create_task(coordinator.claim(tiers, "check", 30, host_id="home", kind="check"))
    try:
        if release == "during-read":
            await asyncio.wait_for(ranked.wait(), 2)
        else:
            await wait_until(lambda: bool(coordinator.claim_waiters), 2)
        if release == "room":
            coordinator.report_worker("home", "seeder", tiers, idle=True)
        elif release == "replica":
            peer = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
            await peer.submit(parse_batch(batch_text(["edit"], theories={"edit": "repeat"})), "default")
            await peer.released()
        else:
            await submit_as(http, "edit", "repeat")
        resume.set()
        leased = await asyncio.wait_for(waiting, 2)
        assert leased is not None and leased.theory == "pkg:repeat" and leased.last_host
    finally:
        waiting.cancel()
        await asyncio.gather(waiting, return_exceptions=True)


async def test_ordinary_waiter_wakes_when_a_check_releases_host_room(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, monkeypatch: pytest.MonkeyPatch,
) -> None:
    tiers = ["standard"]
    home = make_host_report("home")
    await submit_as(http, "seed", "repeat")
    source = await claim(http, worker="seeder", host=asdict(home))
    assert source is not None
    cache.keys.add(ac_key("seed"))
    assert (await complete(http, source["attempt_token"], result(
        "seed", "built", checkpoint_target="true",
    ))).is_success
    coordinator.report_worker("home", "seeder", tiers, idle=True)
    coordinator.report_worker("home", "check", tiers, kind="check", host_workers=1)
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)

    async with asyncio.TaskGroup() as group:
        ordinary = group.create_task(coordinator.claim(tiers, "ordinary", 30, host_id="home", ahead=True))
        check = group.create_task(coordinator.claim(tiers, "check", 30, host_id="home", kind="check"))
        await wait_until(lambda: len(coordinator.claim_waiters) == 2, 2)
        await submit_as(http, "edit", "repeat")
        leased = await asyncio.wait_for(check, 2)
        assert leased is not None and leased.theory == "pkg:repeat"

        await submit(http, ["build"], probe="false")
        await complete_built(http, cache, str(leased.attempt_token), "edit")
        assert not ordinary.done()
        coordinator.report_worker("home", "check", tiers, idle=True, kind="check", host_workers=1)
        next_claim = await asyncio.wait_for(ordinary, 2)
        assert next_claim is not None and next_claim.theory == "pkg:build"


@pytest.mark.parametrize("disconnect_first", [False, True])
async def test_successive_revocations_wake_ordinary_room_waiters(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch,
    disconnect_first: bool,
) -> None:
    tiers = ["standard"]
    coordinator.report_host(make_host_report("home"))
    coordinator.report_worker("home", "check", tiers, kind="check", host_workers=2)
    batches = {name: await submit_as(http, name, name) for name in ("first", "second")}
    for name, batch in batches.items():
        leased = await coordinator.claim(tiers, name, host_id="home")
        assert leased is not None and leased.batch_id == batch
    coordinator.settings.run_slots = coordinator.settings.run_floor = 2
    for name in ("run-first", "run-second"):
        await submit_as(http, name, name, action_class="run")
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    woken, resume = asyncio.Event(), asyncio.Event()
    polls = 0

    async def disconnected() -> bool:
        nonlocal polls
        polls += 1
        if polls == 2:
            woken.set()
            await resume.wait()
            return disconnect_first
        return False

    async with asyncio.timeout(5), asyncio.TaskGroup() as group:
        first = group.create_task(coordinator.claim(tiers, "waiting-first", 30, disconnected, host_id="home"))
        await wait_until(lambda: len(coordinator.claim_waiters) == 1, 2)
        second = group.create_task(coordinator.claim(tiers, "waiting-second", 30, host_id="home"))
        await wait_until(lambda: len(coordinator.claim_waiters) == 2, 2)
        await backdate_leases(coordinator.engine, "first")
        assert await coordinator.cancel(batches["first"]) == "cancelled"
        await woken.wait()
        coordinator.report_host(make_host_report("home"))
        coordinator.report_worker("home", "check", tiers, kind="check", host_workers=2)
        assert len(coordinator.claim_waiters) == 1
        resume.set()
        first_claim = await first
        if disconnect_first:
            assert first_claim is None
            second_claim = await second
            assert second_claim is not None and second_claim.theory in {"pkg:run-first", "pkg:run-second"}
            return
        assert first_claim is not None
        await backdate_leases(coordinator.engine, "second")
        assert await coordinator.cancel(batches["second"]) == "cancelled"
        second_claim = await second
        assert second_claim is not None
        assert {first_claim.theory, second_claim.theory} == {"pkg:run-first", "pkg:run-second"}


async def test_a_missed_lock_stops_searching_when_another_claim_fills_the_host(
    http: httpx.AsyncClient, coordinator: Coordinator,
) -> None:
    tiers = ["standard"]
    coordinator.settings.run_slots = 0
    coordinator.settings.claim_ranking_seconds = 30
    coordinator.report_worker("home", "check", tiers, kind="check", host_workers=1)
    blocked = await submit_as(http, "blocked", "blocked", priority=3)
    filling = await submit_as(http, "filling", "filling", priority=2)
    leftover = await submit_as(http, "leftover", "leftover", priority=1)
    tried: list[UUID] = []
    filled = False
    reads_after_filling = 0

    async def fill_host(_connection: asyncpg.Connection) -> None:
        nonlocal filled
        leased = await coordinator.claim(tiers, "winner", host_id="home")
        assert leased is not None and leased.batch_id == filling
        filled = True

    def after_action_lock(conn, _cursor, _statement, _parameters, context, _executemany) -> None:
        nonlocal reads_after_filling
        if filled and context.compiled.statement is sql.CLAIM_CANDIDATES:
            reads_after_filling += 1
        if context.compiled.statement is sql.CLAIM_ACTION:
            batch_id = context.compiled_parameters[0]["batch_id"]
            tried.append(batch_id)
            if tried == [blocked]:
                conn.connection.dbapi_connection.run_async(fill_host)

    async with coordinator.engine.begin() as conn:
        await conn.execute(sa.select(records.actions.c.batch_id).where(
            records.actions.c.batch_id == blocked,
        ).with_for_update())
        with sql_listener(coordinator.engine.sync_engine, "after_cursor_execute", after_action_lock):
            assert await coordinator.claim(tiers, "contender", host_id="home") is None
    assert tried[0] == blocked and filling in tried and leftover not in tried
    assert reads_after_filling == 0


@pytest.mark.parametrize("ahead", [False, True])
async def test_passing_a_wake_preserves_its_kind_and_normal_generation(
    coordinator: Coordinator, ahead: bool
) -> None:
    loop = asyncio.get_running_loop()
    first, second = loop.create_future(), loop.create_future()
    rank = _claim_rank(["standard"], None)
    coordinator.claim_waiters += [
        ClaimWaiter(["standard"], rank, first, True),
        ClaimWaiter(["standard"], rank, second, True),
    ]
    coordinator._wake_claim("standard", ahead=ahead)
    assert first.result() == Wake("standard", ahead)
    assert not second.done()
    coordinator._pass_wake(first)
    assert second.result() == Wake("standard", ahead)
    assert coordinator.made_ready == (0 if ahead else 1)


@pytest.mark.parametrize("change", [
    "ahead-read", "before-selection", "draining-check", "drain-after-action-lock", "drain-after-key-read",
    "packing-line",
])
async def test_a_delivered_wake_reaches_a_worker_that_can_claim(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, change: str,
) -> None:
    ahead = change in ("ahead-read", "packing-line")
    checking = change.startswith("drain")
    drain_during = {
        "drain-after-action-lock": sql.CLAIM_ACTION, "drain-after-key-read": sql.CHECK_KEY_STATE,
    }.get(change)
    moving_line = change == "packing-line"
    tiers = ["high", "standard"] if moving_line else ["standard"]
    second_host = "a" if checking else "b"
    kind = "check" if checking else "ordinary"
    coordinator.settings.run_slots = 0
    coordinator.settings.claim_ranking_seconds = 30
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    if checking:
        await submit_as(http, "seed", "repeat")
        seed = await claim(http, worker="seeder", host=asdict(make_host_report("a")))
        assert seed is not None
        assert (await complete(http, seed["attempt_token"], result(
            "seed", "failed", "proof", publication="pending",
        ))).is_success
        coordinator.report_worker("a", "seeder", tiers, idle=True)
        for worker in ("first", "second"):
            coordinator.report_worker("a", worker, tiers, kind="check", host_workers=1)
    elif moving_line:
        for host, worker, rank in (("a", "first", 1), ("b", "second", 2)):
            coordinator.report_host(make_host_report(host, rank=rank))
            coordinator.report_worker(host, worker, tiers)
    else:
        coordinator.report_worker("a", "capacity", tiers, kind="check", host_workers=1)
        await submit(http, ["fill"], probe="false")
        token = await claim_named(http, "fill")
        assert (await complete(http, token, result("fill", "failed", "memory"))).is_success

    delivered: asyncio.Future[Wake | None] | None = None
    first: asyncio.Task[Claim | None] | None = None
    changed = False

    async def change_after_dispatch() -> None:
        nonlocal changed
        assert delivered is not None and delivered.result() is not None
        changed = True
        if checking:
            coordinator.report_worker("a", "first", tiers, kind="check", host_workers=1, draining=True)
        elif moving_line:
            coordinator.settings.warm_workers = 1
            coordinator.report_worker("warm", "warm", ["standard"])
            assert coordinator._above_line(_claim_rank(tiers, "a", 1), "standard")
        else:
            fill = await coordinator.claim(["high"], "filler", host_id="a")
            assert fill is not None and fill.theory == "pkg:fill"

    async def disconnected() -> bool:
        if not ahead and drain_during is None and delivered is not None and delivered.done() and not changed:
            await change_after_dispatch()
        return False

    async def change_during_read(_connection: asyncpg.Connection) -> None:
        await change_after_dispatch()

    def after_read(
        conn: sa.engine.Connection, _cursor: sa.engine.interfaces.DBAPICursor, _statement: str,
        _parameters: sa.engine.interfaces._DBAPIAnyExecuteParams, context: sa.engine.ExecutionContext,
        _executemany: bool,
    ) -> None:
        if context.compiled is None:
            return
        statement = context.compiled.statement
        if changed and drain_during is not None:
            assert asyncio.current_task() is not first
            assert statement is not sql.CLAIM_CANDIDATES
        pause_at = sql.AHEAD_CANDIDATES if ahead else drain_during
        if statement is pause_at and asyncio.current_task() is first and delivered is not None and delivered.done() and not changed:
            conn.connection.dbapi_connection.run_async(change_during_read)

    async with asyncio.timeout(3), asyncio.TaskGroup() as group:
        first = group.create_task(coordinator.claim(
            tiers, "first", 30, disconnected, host_id="a", host_rank=int(moving_line), ahead=ahead, kind=kind,
        ))
        await wait_until(lambda: len(coordinator.claim_waiters) == 1, 2)
        delivered = coordinator.claim_waiters[0].wake
        second = group.create_task(coordinator.claim(
            tiers, "second", 30, host_id=second_host, host_rank=2 * int(moving_line), kind=kind,
        ))
        await wait_until(lambda: len(coordinator.claim_waiters) == 2, 2)
        if ahead:
            coordinator.ahead_read = None
        with sql_listener(coordinator.engine.sync_engine, "after_cursor_execute", after_read):
            batch = await submit_as(http, "edit", "repeat") if checking else UUID(
                await submit(http, ["target"], probe="false"),
            )
            await wait_until(lambda: changed, 1)
            # A build already dispatched to its tier can still be claimed after the line moves.
            winner, parked = (first, second) if moving_line else (second, first)
            leased = await winner
            assert changed and leased is not None and leased.batch_id == batch
            assert not parked.done()
            parked.cancel()


@pytest.mark.parametrize("outcome", ["peer", "rollback", "packing-line", "deferral"])
async def test_pending_room_withholds_wakes_from_the_full_host(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, outcome: str,
) -> None:
    tiers = ["standard"]
    burst = outcome == "packing-line"
    coordinator.settings.run_slots = 0
    coordinator.settings.warm_workers = 1
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    coordinator.report_worker("a", "capacity", tiers, kind="check", host_workers=1)
    for worker in ("a1", "a2"):
        coordinator.report_worker("a", worker, tiers)
    await submit(http, ["fill"], probe="false")
    token = await claim_named(http, "fill")
    assert (await complete(http, token, result("fill", "failed", "memory"))).is_success
    pending, finish = asyncio.Event(), asyncio.Event()
    filler: asyncio.Task[Claim | None] | None = None

    async def hold_grant(_connection: asyncpg.Connection) -> None:
        pending.set()
        await finish.wait()

    def before_grant(
        conn: sa.engine.Connection, _cursor: sa.engine.interfaces.DBAPICursor, statement: str,
        _parameters: sa.engine.interfaces._DBAPIAnyExecuteParams, _context: sa.engine.ExecutionContext,
        _executemany: bool,
    ) -> None:
        if asyncio.current_task() is filler and statement.startswith("UPDATE actions SET") and "last_claimed_at" in statement:
            conn.connection.dbapi_connection.run_async(hold_grant)

    async with asyncio.timeout(4), asyncio.TaskGroup() as group:
        local = [group.create_task(coordinator.claim(tiers, worker, 30, host_id="a")) for worker in ("a1", "a2")]
        await wait_until(lambda: len(coordinator.claim_waiters) == 2, 2)
        with sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", before_grant):
            filler = group.create_task(coordinator.claim([*tiers, "high"], "filler", host_id="a"))
            await pending.wait()
            peer = None
            if outcome in ("peer", "packing-line"):
                peer_tiers = ["high", *tiers] if burst else tiers
                coordinator.report_host(make_host_report("b", rank=int(burst)))
                coordinator.report_worker("b", "b1", peer_tiers)
                if burst:
                    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 0.5)
                peer = group.create_task(coordinator.claim(peer_tiers, "b1", 30, host_id="b", host_rank=int(burst)))
                await wait_until(lambda: len(coordinator.claim_waiters) == 3, 2)
            wakes = {w.worker: w.wake for w in coordinator.claim_waiters}
            if outcome == "deferral":
                replica = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
                target = await replica.submit(parse_batch(batch_text(["target"])), "default", probe=False)
            else:
                target = UUID(await submit(http, ["target"], probe="false"))
            assert not wakes["a1"].done() and not wakes["a2"].done()
            if outcome == "rollback":
                filler.cancel()
                await asyncio.gather(filler, return_exceptions=True)
                assert sum(wakes[worker].done() for worker in ("a1", "a2")) == 1
                done, _ = await asyncio.wait(local, return_when=asyncio.FIRST_COMPLETED)
                leased = next(iter(done)).result()
            elif outcome == "deferral":
                coordinator.settings.claim_ranking_seconds = 0
                leased = await coordinator.claim(tiers, "b1", host_id="b")
            else:
                assert peer is not None
                if burst:
                    assert not wakes["b1"].done()
                    finish.set()
                    assert await filler is not None
                leased = await peer
            assert leased is not None and leased.batch_id == target
            for task in [*local, filler]:
                if not task.done():
                    task.cancel()


async def test_ahead_wake_passes_on_when_committed_room_changes_the_packing_line(
    coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch,
) -> None:
    tiers = ["high", "standard"]
    coordinator.settings.run_slots = 1
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    coordinator.report_worker("a", "capacity", tiers, kind="check", host_workers=1)
    for host in ("a", "b"):
        coordinator.report_host(make_host_report(host, rank=1))
        coordinator.report_worker(host, host, tiers, ahead=True)
    replica = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    filled = False

    async def fill_host(_connection: asyncpg.Connection) -> None:
        nonlocal filled
        await replica.submit(parse_batch(batch_text(["fill"])), "default", action_class="run")
        fill = await coordinator.claim(["standard"], "filler", host_id="a")
        assert fill is not None and fill.theory == "pkg:fill"
        assert coordinator._above_line(_claim_rank(tiers, "a", 1), "standard", ahead=True)
        filled = True

    def after_parents(
        conn: sa.engine.Connection, _cursor: sa.engine.interfaces.DBAPICursor, _statement: str,
        _parameters: sa.engine.interfaces._DBAPIAnyExecuteParams, context: sa.engine.ExecutionContext,
        _executemany: bool,
    ) -> None:
        if not filled and context.compiled is not None and context.compiled.statement is sql.AHEAD_PARENTS:
            conn.connection.dbapi_connection.run_async(fill_host)

    async with asyncio.timeout(4), asyncio.TaskGroup() as group:
        first = group.create_task(coordinator.claim(tiers, "a", 30, host_id="a", host_rank=1, ahead=True))
        await wait_until(lambda: len(coordinator.claim_waiters) == 1, 2)
        second = group.create_task(coordinator.claim(tiers, "b", 30, host_id="b", host_rank=1, ahead=True))
        await wait_until(lambda: len(coordinator.claim_waiters) == 2, 2)
        await replica.submit(parse_batch(batch_text(["parent", "child"], [("child", "parent")])), "default", ahead_cap=1)
        parent = await replica.claim(["standard"], "parent")
        assert parent is not None and parent.theory == "pkg:parent"
        coordinator.ahead_read = None
        with sql_listener(coordinator.engine.sync_engine, "after_cursor_execute", after_parents):
            wakes = {w.worker: w.wake for w in coordinator.claim_waiters}
            assert coordinator._wake_claim("standard", ahead=True)
            assert wakes["a"].done() and not wakes["b"].done()
            await wait_until(lambda: filled, 2)
            child = await second
            assert child is not None and child.theory == "pkg:child" and child.ahead_parents
        first.cancel()


@pytest.mark.parametrize("ended", ["built", "failed", "expired"])
async def test_plain_peer_lease_end_does_not_invalidate_ahead_candidates(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, ended: str
) -> None:
    await submit(http, ["a"])
    token = await claim_named(http, "a")
    await submit(http, ["a"])
    changes = coordinator.ahead_changes
    if ended == "expired":
        await backdate_leases(coordinator.engine)
        await coordinator.expire_leases()
        await coordinator.released()
    else:
        if ended == "built":
            cache.keys.add(ac_key("a"))
        record = result("a", ended, "proof" if ended == "failed" else None)
        assert (await complete(http, token, record)).status_code == 200
    assert coordinator.ahead_changes == changes


async def test_finishing_an_opted_in_peer_wakes_its_newly_eligible_child_ahead(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache, monkeypatch: pytest.MonkeyPatch
) -> None:
    coordinator.settings.claim_ranking_seconds = 3600
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    await submit(http, ["p"])
    parent = await claim_named(http, "p")
    await submit(http, ["p", "q", "c"], [("c", "p"), ("c", "q")], speculative_loading="1")
    await claim_named(http, "q")
    changes = coordinator.ahead_changes
    waiting = asyncio.create_task(coordinator.claim(["standard"], "capable", 30, ahead=True))
    try:
        await asyncio.wait_for(wait_until(lambda: bool(coordinator.claim_waiters)), 2)
        await complete_built(http, cache, parent, "p")
        claimed = await asyncio.wait_for(waiting, 2)
        assert claimed is not None and claimed.theory == "pkg:c"
        assert [parent.input_key for parent in claimed.ahead_parents] == [input_key("q")]
        assert coordinator.ahead_changes > changes
    finally:
        waiting.cancel()
        await asyncio.gather(waiting, return_exceptions=True)
