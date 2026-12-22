import asyncio
from uuid import UUID

import httpx
import pytest
import sqlalchemy as sa

from helpers import (
    D1,
    D2,
    FakeCache,
    WORKER,
    ac_key,
    claim_on,
    complete,
    locality_counts,
    make_host_report,
    post_claim,
    published,
    ran_on,
    result,
    run_on,
    sql_listener,
    submit_as,
    wait_until,
)
from remote_exec import coordinator as coordinator_module
from remote_exec.app import ClaimRequest
from remote_exec.coordinator import Claim, Coordinator, HostReport, holds as holds_module
from remote_exec.coordinator.locality import theory_key
from remote_exec.formats import FormatError, parse_result

pytestmark = pytest.mark.usefixtures("fresh_rankings")


async def test_committed_result_keeps_its_saver_when_followup_checkout_times_out(
    http: httpx.AsyncClient, coordinator: Coordinator,
) -> None:
    host = make_host_report("saver")
    await submit_as(http, "seed", "repeat")
    builder = ClaimRequest(tier="standard", worker="builder", host=host)
    source = await post_claim(http, builder.model_dump(mode="json"))
    assert source.status_code == 200
    token = source.json()["attempt_token"]
    record = result("seed", "failed", "proof", publication="pending")
    request = asyncio.current_task()
    commits = 0

    def committed(_conn: sa.Connection) -> None:
        nonlocal commits
        if asyncio.current_task() is request:
            commits += 1

    def checkout(
        _conn: sa.engine.interfaces.DBAPIConnection,
        _record: sa.pool.ConnectionPoolEntry,
        _proxy: sa.pool.PoolProxiedConnection,
    ) -> None:
        if asyncio.current_task() is request and commits == 2:
            raise sa.exc.TimeoutError("completion follow-up checkout")

    with (
        sql_listener(coordinator.engine.sync_engine, "commit", committed),
        sql_listener(coordinator.engine.sync_engine, "checkout", checkout),
    ):
        response = await complete(http, token, record)
    assert response.status_code == 503
    assert (await complete(http, token, record)).status_code == 409
    await published(http, token)

    checker = ClaimRequest(tier="standard", kind="check", worker="checker", host_workers=16, host=host)
    check = checker.model_dump(mode="json")
    assert (await http.post("/v1/work/report", json=check, headers=WORKER)).status_code == 204
    edit = await submit_as(http, "edit", "repeat")
    granted = await post_claim(http, check)
    assert granted.status_code == 200, granted.text
    assert granted.json()["batch_id"] == str(edit)


def test_a_result_says_whether_its_publication_is_pending() -> None:
    assert parse_result(result("b1", "failed", "proof", publication="pending")).publication_pending
    assert not parse_result(result("b1", "failed", "proof")).publication_pending
    with pytest.raises(FormatError, match="publication"):
        parse_result(result("b1", "failed", "proof", publication="done"))


def test_a_pending_result_can_name_a_dependency_heap() -> None:
    cold = result("b1", "failed", "proof", publication="pending", publication_scope="deps", deps_key=D1)
    assert parse_result(cold).publication_pending and parse_result(cold).publication_deps
    assert not parse_result(result("b1", "failed", "proof", publication="pending")).publication_deps
    with pytest.raises(FormatError, match="publication-scope"):
        parse_result(result("b1", "failed", "proof", publication_scope="deps"))


async def held_claim(coordinator: Coordinator) -> asyncio.Task[Claim | None]:
    claim = asyncio.create_task(coordinator.claim(["standard"], "host-3-w", 30, host_id="host-3"))
    # Database work before the claim waits doesn't count toward the hold.
    await wait_until(lambda: bool(coordinator.claim_waiters) or claim.done(), timeout=5)
    await asyncio.sleep(2 * holds_module.LOCALITY_HOLD_SECONDS)
    assert not claim.done()
    return claim


PENDING = ["pending_registered", "pending_finished", "pending_failed", "pending_replaced", "pending_lost",
           "pending_quarantined", "pending_expired", "pending_held"]


def assert_pending_counts(coordinator: Coordinator, **nonzero: int) -> None:
    expected = {name: nonzero.get(name.removeprefix("pending_"), 0) for name in PENDING}
    assert locality_counts(coordinator, *PENDING) == expected


@pytest.mark.parametrize("end", ["publisher", "finished", "failed", "expired", "memory_short"])
async def test_a_pending_dependency_heap_holds_sibling_builds_across_checkouts(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, end: str,
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    if end == "expired":
        monkeypatch.setattr(holds_module, "DEPS_PUBLICATION_CAP_SECONDS", 2.0)
    await run_on(http, cache, "host-1", "b0", "b", D1, target=False, checkout="1" * 64)
    token = await run_on(http, cache, "host-1", "a0", "a", D1, failure="proof", checkout="2" * 64, pending_deps=True)
    await submit_as(http, "b1", "b", checkout="3" * 64)
    await submit_as(http, "x1", "x", checkout="3" * 64)
    other = await claim_on(http, "host-3")
    assert other is not None and other["theory"] == "pkg:x"
    foreign = await held_claim(coordinator)
    try:
        if end == "publisher":
            local = await claim_on(http, "host-1")
            assert local is not None and local["theory"] == "pkg:b" and not local.get("last_host")
            assert coordinator.locality.pending_hit == 1
            return
        if end == "memory_short":
            coordinator.report_host(HostReport(id="host-1", memory_short=True, leases=0))
        elif end != "expired":
            await published(http, token, ok=end == "finished")
        claimed = await asyncio.wait_for(foreign, 2)
        assert claimed is not None and claimed.theory == "pkg:b"
        if end != "memory_short":
            assert_pending_counts(coordinator, registered=1, held=1, **{end: 1})
    finally:
        foreign.cancel()
        await asyncio.gather(foreign, return_exceptions=True)


async def test_a_second_dependency_publication_cannot_release_another_attempt_s_hold(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    coordinator.settings.warm_workers = 2
    await submit_as(http, "c1", "c")
    claim = await claim_on(http, "host-2")
    assert claim is not None and claim["theory"] == "pkg:c"
    cache.keys.add(ac_key("c1"))
    second = claim["attempt_token"]
    await run_on(http, cache, "host-1", "b0", "b", D1, target=False)
    first = await run_on(http, cache, "host-1", "a0", "a", D1, failure="proof", pending_deps=True)
    batch = await submit_as(http, "b1", "b")
    foreign = await held_claim(coordinator)
    try:
        # Keep b1 held while an already-running sibling reports another upload for this heap.
        record = result("c1", "failed", "proof", deps_key=D1, publication="pending", publication_scope="deps")
        assert (await complete(http, second, record)).status_code == 200
        await published(http, second, ok=False)
        assert not foreign.done()
        assert coordinator.holds.builds[(batch, "standard")].publication == (
            coordinator.holds.publications[D1][UUID(first)]
        )
        assert await claim_on(http, "host-3") is None
        local = await claim_on(http, "host-1")
        assert local is not None and local["theory"] == "pkg:b"
    finally:
        foreign.cancel()
        await asyncio.gather(foreign, return_exceptions=True)


async def test_a_failure_with_changed_dependencies_keeps_the_old_keys_pending_heap(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator,
) -> None:
    await run_on(http, cache, "host-1", "a0", "a", D1, target=False)
    token = await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending_deps=True)
    await run_on(http, cache, "host-1", "a1", "a", D2, failure="toolchain")
    assert coordinator.holds.publications[D1][UUID(token)].host == "host-1"
    assert D1 in coordinator.locality_index.host_keys["host-1"]


@pytest.mark.parametrize("holder", ["equal", "better", "pending_prefix"])
async def test_a_dependency_publication_respects_the_theory_s_holder(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, holder: str,
) -> None:
    coordinator.settings.warm_workers = 2
    await run_on(http, cache, "host-2", "b0", "b", D1, failure="proof", pending=holder == "pending_prefix",
                 target=holder == "pending_prefix")
    await run_on(http, cache, "host-1", "a0", "a", D1, failure="proof", pending_deps=True)
    if holder == "equal":
        coordinator.locality_index.last_host.pop("pkg:b")
        coordinator.locality_index.host_keys["host-2"].pop("pkg:b")
    batch = await submit_as(http, "b1", "b")
    if holder == "pending_prefix":
        assert await claim_on(http, "host-3") is None
        assert coordinator.holds.builds[(batch, "standard")].publication == (
            coordinator.holds.prefix_publication("pkg:b")
        )

    local = await claim_on(http, "host-2")
    assert local is not None and local["theory"] == "pkg:b"
    assert next(iter(coordinator.holds.publications[D1].values())).host == "host-1"


async def fail_together(
    http: httpx.AsyncClient, cache: FakeCache, runs: list[tuple[str, str, str | None, bool]]
) -> list[str]:
    """Claim a build of ``pkg:b`` for each of ``runs`` (host, name, checkout, pending), none left for another's host,
    then fail each with a prefix in turn, its upload pending if ``pending``. Their attempt tokens."""
    tokens = []
    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(holds_module, "LOCALITY_HOLD_SECONDS", 0)
        for host, name, checkout, _ in runs:
            await submit_as(http, name, "b", checkout=checkout)
            claimed = await claim_on(http, host)
            assert claimed is not None and claimed["theory"] == "pkg:b", claimed
            tokens.append(claimed["attempt_token"])
    for token, (_, name, _, pending) in zip(tokens, runs):
        cache.keys.add(ac_key(name))
        extra = {"deps_key": D1, "checkpoint_target": "true"} | ({"publication": "pending"} if pending else {})
        assert (await complete(http, token, result(name, "failed", "proof", **extra))).status_code == 200
    return tokens


@pytest.mark.parametrize("ok", [True, False])
async def test_a_build_left_for_a_host_uploading_its_theory_s_state_is_held_until_the_upload_ends(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, ok: bool
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)  # only the hold's end ends the wait in time
    token = await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=True)
    await submit_as(http, "b1", "b")
    claim = await held_claim(coordinator)
    loop = asyncio.get_running_loop()
    ended = loop.time()

    await published(http, token, ok)
    claimed = await claim

    assert claimed is not None and claimed.theory == "pkg:b"
    assert loop.time() - ended < 1
    await published(http, token, ok)
    assert_pending_counts(coordinator, registered=1, held=1, **{"finished" if ok else "failed": 1})
    assert coordinator.locality.pending_held_ms_total >= 2000 * holds_module.LOCALITY_HOLD_SECONDS


async def test_a_build_left_for_a_host_uploading_its_theory_s_state_is_held_at_most_the_cap(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    monkeypatch.setattr(holds_module, "PUBLICATION_CAP_SECONDS", 2.0)
    await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=True)
    deadline = coordinator.holds.prefix_publication("pkg:b").deadline
    await submit_as(http, "b1", "b")
    loop = asyncio.get_running_loop()

    claimed = await coordinator.claim(["standard"], "host-3-w", 30, host_id="host-3")

    assert claimed is not None and claimed.theory == "pkg:b"
    assert deadline <= loop.time() < deadline + 1
    assert_pending_counts(coordinator, registered=1, expired=1, held=1)


async def test_a_build_held_for_a_busy_uploading_host_is_released_when_the_upload_ends(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    await submit_as(http, "b0", "b")
    running = await coordinator.claim(["standard"], "host-1-w", 0, host_id="host-1")
    assert running is not None and running.theory == "pkg:b"
    cache.keys.add(ac_key("b0"))
    record = result("b0", "failed", "proof", deps_key=D1, checkpoint_target="true", publication="pending")
    assert (await complete(http, str(running.attempt_token), record)).status_code == 200
    await submit_as(http, "a1", "a")
    busy = await coordinator.claim(["standard"], "host-1-w", 0, host_id="host-1")
    assert busy is not None and busy.theory == "pkg:a"
    await submit_as(http, "b1", "b")
    claim = await held_claim(coordinator)
    loop = asyncio.get_running_loop()
    ended = loop.time()

    await published(http, str(running.attempt_token))
    claimed = await claim

    assert claimed is not None and claimed.theory == "pkg:b"
    assert loop.time() - ended < 1
    assert_pending_counts(coordinator, registered=1, finished=1, held=1)


@pytest.mark.parametrize("failing", ["_lock_unleased", "_lease"])
async def test_a_hold_put_back_after_its_upload_ended_is_over(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch,
    failing: str,
) -> None:
    token = await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=True)
    held = await submit_as(http, "b1", "b")
    coordinator.settings.claim_ranking_seconds = 3600
    assert await claim_on(http, "host-3") is None
    assert (held, "standard") in coordinator.holds.extended

    async def end_then_fail(*_: object, **__: object) -> None:
        await coordinator.published(UUID(token), True)
        raise RuntimeError("database gone")

    with monkeypatch.context() as patch:
        patch.setattr(coordinator, failing, end_then_fail)
        with pytest.raises(RuntimeError):
            await coordinator.claim(["standard"], "host-1-w", 0, host_id="host-1")

    claimed = await claim_on(http, "host-3")
    assert claimed is not None and claimed["theory"] == "pkg:b"


@pytest.fixture
def hold_before_publication(monkeypatch: pytest.MonkeyPatch) -> float:
    hold_seconds = 10.0
    monkeypatch.setattr(holds_module, "LOCALITY_HOLD_SECONDS", hold_seconds)
    monkeypatch.setattr(holds_module, "PUBLICATION_CAP_SECONDS", 30)
    return hold_seconds


@pytest.mark.parametrize("detached", [pytest.param(False, id="stored"), pytest.param(True, id="detached")])
async def test_a_hold_extends_to_a_publication_registered_while_stored_or_detached(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, detached: bool,
    hold_before_publication: float,
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    ran_on(coordinator, "b", "host-1")
    await submit_as(http, "b0", "b")
    running = await claim_on(http, "host-1")
    assert running is not None
    batch = await submit_as(http, "b1", "b")
    head = (batch, "standard")
    claim = asyncio.create_task(coordinator.claim(["standard"], "host-3-w", 30, host_id="host-3"))
    await wait_until(lambda: head in coordinator.holds.builds and bool(coordinator.claim_waiters), timeout=5)

    async def register_upload(*_: object, **__: object) -> None:
        cache.keys.add(ac_key("b0"))
        record = result("b0", "failed", "proof", deps_key=D1, publication="pending")
        assert (await complete(http, running["attempt_token"], record)).status_code == 200
        if detached:
            raise RuntimeError("database gone")

    if detached:
        # Register the upload after the lease attempt takes the hold out of the batch.
        with monkeypatch.context() as patch:
            patch.setattr(coordinator, "_lock_unleased", register_upload)
            with pytest.raises(RuntimeError):
                await coordinator.claim(["standard"], "host-1-w", 0, host_id="host-1")
    else:
        await register_upload()

    await assert_claim_waits_for_publication(
        http, coordinator, claim, head, running["attempt_token"], hold_before_publication,
    )
    assert_pending_counts(coordinator, registered=1, finished=1, held=1)


async def assert_claim_waits_for_publication(
    http: httpx.AsyncClient, coordinator: Coordinator, claim: asyncio.Task[Claim | None],
    head: tuple[UUID, str], token: str, hold_seconds: float,
) -> None:
    loop = asyncio.get_running_loop()
    now = loop.time
    with pytest.MonkeyPatch.context() as clock:
        clock.setattr(loop, "time", lambda: now() + hold_seconds)
        await wait_until(lambda: head in coordinator.holds.extended or claim.done(), timeout=5)
        assert not claim.done()
        await published(http, token)
        claimed = await asyncio.wait_for(claim, 5)

    assert claimed is not None and claimed.theory == "pkg:b"


@pytest.mark.parametrize("deps", [False, True])
async def test_a_hold_for_an_upload_whose_host_left_the_scale_in_line_lasts_as_an_ordinary_hold(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch,
    deps: bool,
) -> None:
    """``b1`` is held for host-1's upload; host-1 then leaves the scale-in line while host-2, which also ran ``b``,
    is still on it: the next claim from host-3 finds the hold ordinary, so it takes ``b1`` once
    LOCALITY_HOLD_SECONDS from the hold's start passed, not at the cap; ``b1`` still counts as held for the upload."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    coordinator.settings.warm_workers = 2
    await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=not deps, pending_deps=deps)
    coordinator.report_worker("host-2", "host-2-w", ["standard"])
    coordinator.locality_index.host_keys.setdefault("host-2", {})["pkg:b"] = None
    coordinator.locality_index.host_keys["host-2"][D1] = None
    held = await submit_as(http, "b1", "b")
    assert await coordinator.claim(["standard"], "host-3-w", 0, host_id="host-3") is None
    start = coordinator.holds.builds[(held, "standard")][0]
    coordinator.hosts.workers.pop("host-1")
    loop = asyncio.get_running_loop()

    claimed = await coordinator.claim(["standard"], "host-3-w", 30, host_id="host-3")

    assert claimed is not None and claimed.theory == "pkg:b"
    assert loop.time() < start + 2
    assert locality_counts(coordinator, "pending_held") == {"pending_held": 1}


async def test_a_claim_that_an_upload_s_end_overtakes_takes_the_build_without_waiting_out_the_hold(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    token = await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=True)
    held = await submit_as(http, "b1", "b")

    async def upload_ends_once_held() -> bool:
        if (held, "standard") in coordinator.holds.extended:
            await coordinator.published(UUID(token), True)
        return False

    claimed = await asyncio.wait_for(
        coordinator.claim(["standard"], "host-3-w", 30, upload_ends_once_held, host_id="host-3"), 2
    )

    assert claimed is not None and claimed.theory == "pkg:b"


async def test_a_claim_under_way_when_its_theory_s_upload_becomes_pending_holds_the_build_until_it_ends(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch,
    hold_before_publication: float,
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    ran_on(coordinator, "b", "host-1")
    await submit_as(http, "b0", "b")
    running = await claim_on(http, "host-1")
    assert running is not None
    held = await submit_as(http, "b1", "b")
    pended = False

    async def upload_pends_once_held() -> bool:
        nonlocal pended
        if not pended and (held, "standard") in coordinator.holds.builds:
            pended = True
            cache.keys.add(ac_key("b0"))
            record = result("b0", "failed", "proof", deps_key=D1, publication="pending")
            assert (await complete(http, running["attempt_token"], record)).status_code == 200
        return False

    claim = asyncio.create_task(
        coordinator.claim(["standard"], "host-3-w", 30, upload_pends_once_held, host_id="host-3")
    )
    await wait_until(lambda: claim.done() or bool(coordinator.claim_waiters), timeout=5)
    assert pended and not claim.done()

    await assert_claim_waits_for_publication(
        http, coordinator, claim, (held, "standard"), running["attempt_token"], hold_before_publication,
    )


@pytest.mark.parametrize("registration", ["during", "after"])
async def test_a_pending_upload_extends_only_a_live_hold(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch,
    hold_before_publication: float, registration: str,
) -> None:
    ran_on(coordinator, "b", "host-1")
    await submit_as(http, "b0", "b")
    running = await claim_on(http, "host-1")
    assert running is not None
    await submit_as(http, "b1", "b")
    assert await coordinator.claim(["standard"], "host-3-w", 0, host_id="host-3") is None
    loop = asyncio.get_running_loop()
    now = loop.time
    offset = hold_before_publication if registration == "after" else 0.0
    with monkeypatch.context() as clock:
        clock.setattr(loop, "time", lambda: now() + offset)
        cache.keys.add(ac_key("b0"))
        record = result("b0", "failed", "proof", deps_key=D1, publication="pending")
        assert (await complete(http, running["attempt_token"], record)).status_code == 200
        if registration == "during":
            offset = hold_before_publication
            left = await coordinator.claim(["standard"], "host-3-w", 0, host_id="host-3")
            await published(http, running["attempt_token"])
            assert left is None
        claimed = await coordinator.claim(["standard"], "host-3-w", 0, host_id="host-3")

    assert claimed is not None and claimed.theory == "pkg:b"


async def test_the_uploading_host_takes_a_build_of_its_theory_at_once(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=True)
    await submit_as(http, "b1", "b")

    claimed = await claim_on(http, "host-1")

    assert claimed is not None and claimed["theory"] == "pkg:b" and claimed["last_host"]
    assert locality_counts(coordinator, "pending_hit", "pending_held", "held_waits") == {
        "pending_hit": 1, "pending_held": 0, "held_waits": 0
    }


@pytest.mark.parametrize("end", ["lost", "quarantined", "memory-short"])
@pytest.mark.parametrize("deps", [False, True])
async def test_a_hold_for_a_pending_publication_ends_when_its_host_stops_claiming(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, end: str,
    deps: bool,
) -> None:
    # Only the hold waking the claim, not a periodic recheck, can pass.
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=not deps, pending_deps=deps)
    await submit_as(http, "b1", "b")
    claim = await held_claim(coordinator)
    loop = asyncio.get_running_loop()
    ended = loop.time()

    if end == "lost":
        coordinator.hosts.workers.pop("host-1")
        coordinator._forget_silent_hosts(coordinator.clock())
    elif end == "quarantined":
        coordinator.report_host(HostReport(id="host-1", disk_free=0, memory_short=False))
    else:
        coordinator.report_host(HostReport(id="host-1", memory_short=True, leases=0))
    claimed = await claim

    assert claimed is not None and claimed.theory == "pkg:b"
    assert loop.time() - ended < 1
    if end != "memory-short":
        assert_pending_counts(coordinator, registered=1, held=1, **{end: 1})


@pytest.mark.parametrize("deps", [False, True])
async def test_a_pending_publication_ends_when_its_host_fails_the_theory_for_its_own_reasons(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator,
    deps: bool,
) -> None:
    await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=not deps, pending_deps=deps)

    await run_on(http, cache, "host-1", "b1", "b", D1, failure="internal")

    assert coordinator.holds.publications == {} and coordinator.locality_index.last_host == {}
    assert_pending_counts(coordinator, registered=1, lost=1)


async def test_a_build_is_not_held_for_the_upload_of_a_host_short_of_memory(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    loop = asyncio.get_running_loop()
    tick = loop.time()
    now = coordinator.clock()
    with monkeypatch.context() as clock:
        clock.setattr(loop, "time", lambda: tick)
        clock.setattr(coordinator, "clock", lambda: now)
        with monkeypatch.context() as setup:
            setup.setattr(holds_module, "LOCALITY_HOLD_SECONDS", 0)
            await run_on(http, cache, "host-2", "b0", "b", D1, failure="proof")
            await run_on(http, cache, "host-1", "b1", "b", D1, failure="proof", pending=True)
            await submit_as(http, "a0", "a")
            running = await claim_on(http, "host-1")
            assert running is not None and running["theory"] == "pkg:a"
        coordinator.report_host(HostReport(id="host-1", memory_short=True, leases=1))
        batch = await submit_as(http, "b2", "b")
        assert "host-1" in coordinator._kept_hosts()
        publication = coordinator.holds.prefix_publication("pkg:b")
        assert publication is not None and publication.host == "host-1"

        assert await coordinator.claim(["standard"], "host-3-w", host_id="host-3") is None
        hold = coordinator.holds.builds[(batch, "standard")]
        assert hold.publication is None
        tick += holds_module.LOCALITY_HOLD_SECONDS
        assert hold.until == tick < publication.deadline

        claimed = await coordinator.claim(["standard"], "host-3-w", host_id="host-3")

        assert claimed is not None and claimed.batch_id == batch and claimed.theory == "pkg:b"
        assert coordinator.holds.prefix_publication("pkg:b") == publication


async def test_a_quarantined_host_s_result_registers_no_pending_publication(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    await submit_as(http, "b0", "b")
    claimed = await claim_on(http, "host-1")
    assert claimed is not None
    coordinator.report_host(HostReport(id="host-1", disk_free=0, memory_short=False))
    cache.keys.add(ac_key("b0"))

    record = result("b0", "failed", "proof", deps_key=D1, publication="pending")
    assert (await complete(http, claimed["attempt_token"], record)).status_code == 200

    assert coordinator.holds.publications == {} and coordinator.locality_index.last_host == {"pkg:b": "host-1"}
    assert_pending_counts(coordinator, registered=1, quarantined=1)


async def test_a_restarted_coordinator_holds_nothing_for_an_upload_begun_before(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    token = await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=True)

    restarted = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    await restarted.published(UUID(token), True)

    assert restarted.holds.publications == {} and restarted.locality_index.last_host == {}
    assert restarted.locality.pending_finished == 0


async def test_a_newer_attempt_s_pending_publication_replaces_the_older_one_s(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    # A late receipt for the first upload leaves the second attempt's hold intact.
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    coordinator.settings.warm_workers = 3
    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(holds_module, "LOCALITY_HOLD_SECONDS", 0)
        await submit_as(http, "b1", "b")
        running = await claim_on(http, "host-2")
        assert running is not None and running["theory"] == "pkg:b"
        first = await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=True)
    batch = await submit_as(http, "b2", "b")
    claim = await held_claim(coordinator)
    try:
        assert coordinator.holds.builds[(batch, "standard")].publication.token == UUID(first)
        cache.keys.add(ac_key("b1"))
        second = running["attempt_token"]
        record = result("b1", "failed", "proof", deps_key=D1, publication="pending", checkpoint_target="true")
        assert (await complete(http, second, record)).status_code == 200
        assert coordinator.holds.builds[(batch, "standard")].publication.token == UUID(second)
        await published(http, first)
        assert not claim.done()

        await published(http, second)
        claimed = await asyncio.wait_for(claim, 1)
    finally:
        claim.cancel()
        await asyncio.gather(claim, return_exceptions=True)

    assert claimed is not None and claimed.theory == "pkg:b"
    assert_pending_counts(coordinator, registered=2, replaced=1, finished=1, held=1)


async def test_a_newer_saving_build_without_a_pending_upload_ends_the_hold_for_the_older_one(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    await fail_together(http, cache, [("host-1", "b0", None, True), ("host-2", "b1", None, False)])
    await submit_as(http, "b2", "b")
    loop = asyncio.get_running_loop()
    started = loop.time()

    claimed = await coordinator.claim(["standard"], "host-3-w", 30, host_id="host-3")

    assert claimed is not None and claimed.theory == "pkg:b"
    assert loop.time() - started < 2
    assert_pending_counts(coordinator, registered=1, replaced=1)


async def test_a_build_of_another_checkout_is_not_held_for_an_upload_of_the_theory(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    coordinator.settings.warm_workers = 3
    a, b = "a" * 64, "b" * 64
    loop = asyncio.get_running_loop()
    tick, now = loop.time(), coordinator.clock()
    with monkeypatch.context() as clock:
        clock.setattr(loop, "time", lambda: tick)
        clock.setattr(coordinator, "clock", lambda: now)
        await fail_together(http, cache, [("host-1", "b0", a, True), ("host-2", "b1", b, False)])
        batch = await submit_as(http, "b2", "b", checkout=b)
        key = theory_key("pkg:b", a)

        assert await coordinator.claim(["standard"], "host-1-w", host_id="host-1") is None
        assert coordinator.holds.builds[(batch, "standard")].publication is None
        claimed = await coordinator.claim(["standard"], "host-2-w", host_id="host-2")

        assert claimed is not None and (claimed.theory, claimed.checkout, claimed.last_host) == ("pkg:b", b, True)
        publication = coordinator.holds.prefix_publication(key)
        assert publication is not None and publication.host == "host-1" and tick < publication.deadline
        assert_pending_counts(coordinator, registered=1)
