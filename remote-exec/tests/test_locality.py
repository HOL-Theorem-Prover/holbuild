"""Claim-time locality: claims and wakes on hosts below the scale-in line prefer actions whose dependency context
(deps-key) the host holds; see Coordinator._local_entry."""

import asyncio
import logging
from collections.abc import Callable
from pathlib import Path
from datetime import timedelta
from types import SimpleNamespace
from typing import Any
from uuid import UUID, uuid4

import httpx
import pytest
from helpers import (
    CLIENT,
    FakeCache,
    ac_key,
    batch_text,
    claim,
    complete,
    contention_lines,
    post_claim,
    published,
    result,
    spec,
    submit,
    submit_as,
)

from remote_exec import coordinator as coordinator_module
from remote_exec.coordinator import ClaimCtx, Coordinator, Hold, HostReport, _claim_rank
from remote_exec.formats import FormatError, parse_result

D1 = "d" * 64
D2 = "e" * 64
WINDOW = coordinator_module.LOCALITY_WINDOW


@pytest.fixture(autouse=True)
def fresh_rankings(coordinator: Coordinator) -> None:
    coordinator.settings.claim_ranking_seconds = 0


async def claim_on(http: httpx.AsyncClient, host: str, rank: int = 0) -> dict[str, Any] | None:
    return await claim(http, worker=f"{host}-{uuid4().hex[:6]}", host={"id": host, "rank": rank})


async def run_on(
    http: httpx.AsyncClient,
    cache: FakeCache,
    host: str,
    name: str,
    theory: str,
    deps_key: str | None,
    failure: str | None = None,
    rank: int = 0,
    saves: bool = True,
    cached: bool = False,
    action_class: str = "build",
    target: bool = True,
    checkout: str | None = None,
    pending: bool = False,
    pending_deps: bool = False,
) -> str:
    """Build ``name`` of ``pkg:<theory>`` on ``host`` (or run a script in it: ``action_class``), from client
    checkout ``checkout`` if given, its worker reporting ``deps_key``, that it saved no checkpoints unless ``saves``,
    and that it was a checkpoint target if ``target``; a cache hit if ``cached``; its result coming before the upload
    of what it saved if ``pending``. The attempt's token."""
    await submit_as(http, name, theory, action_class=action_class, checkout=checkout)
    claimed = await claim_on(http, host, rank)
    assert claimed is not None and claimed["theory"] == f"pkg:{theory}", claimed
    cache.keys.add(ac_key(name))
    extra = {} if deps_key is None else {"deps_key": deps_key}
    if not saves:
        extra["checkpoint_saves"] = "false"
    if target:
        extra["checkpoint_target"] = "true"
    if pending or pending_deps:
        extra["publication"] = "pending"
    if pending_deps:
        extra["publication_scope"] = "deps"
    record = result(name, "failed" if failure else "cached" if cached else "built", failure, **extra)
    assert (await complete(http, claimed["attempt_token"], record)).status_code == 200
    return claimed["attempt_token"]


@pytest.mark.parametrize("locality", [True, False])
async def test_a_claim_takes_the_batch_whose_dependency_context_its_host_holds(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, locality: bool
) -> None:
    """``b`` shares ``x``'s dependency context, which host-1 ran: host-1 takes ``b``'s batch over the older ``a``
    of the same band, and a cold host takes ``a``."""
    coordinator.settings.locality = locality
    await run_on(http, cache, "host-1", "x", "x", D1)
    await run_on(http, cache, "host-2", "b0", "b", D1)
    await submit_as(http, "a1", "a")
    await submit_as(http, "b1", "b")

    first = await claim_on(http, "host-1")
    second = await claim_on(http, "host-3")

    assert first is not None and second is not None
    assert (first["theory"], second["theory"]) == (("pkg:b", "pkg:a") if locality else ("pkg:a", "pkg:b"))
    queue = (await http.get("/v1/queue", headers=CLIENT)).json()
    assert queue["locality"]["claims"] == (1 if locality else 0)


async def test_a_claim_doesn_t_swap_to_a_warm_batch_whose_deeper_claim_ahead_on_outlines_goes_first(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    """host-1 ran ``b``, but ``b``'s batch has a claim ahead on outlines deeper than its ready build, which goes
    first: host-1 takes ``a``, the head of the ranking, instead."""
    await run_on(http, cache, "host-1", "b0", "b", D1)
    await submit_as(http, "a1", "a")
    deep = await submit_as(http, "b1", "b")
    outranked = SimpleNamespace(above=lambda *_: [], deepest={}, deeper=lambda batch, *_: batch == deep)

    claimed, _ = await coordinator._claim(["standard"], ClaimCtx("w", host_id="host-1"), outranked)

    assert claimed is not None and claimed.theory == "pkg:a"


async def test_a_woken_claim_doesn_t_take_the_build_it_was_woken_for_before_its_batch_s_deeper_claim_ahead(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    """Woken for ``b``, which no host holds, a claim still takes the head ``a``: ``b``'s batch has a claim ahead
    deeper than its ready build, which goes first."""
    await submit_as(http, "a1", "a")
    woken_for = await submit_as(http, "b1", "b")
    outranked = SimpleNamespace(above=lambda *_: [], deepest={}, deeper=lambda batch, *_: batch == woken_for)

    claimed, _ = await coordinator._claim(
        ["standard"], ClaimCtx("w", host_id="host-5", hint=(woken_for, "standard", "pkg:b")), outranked
    )

    assert claimed is not None and claimed.theory == "pkg:a"


async def test_a_batch_s_deeper_claim_ahead_goes_before_its_build_held_for_the_claim_s_host(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    """``b`` is held for host-1, which built it before, but the claim ahead of ``y``, on a deeper chain of the batch,
    goes first: ``b`` waits out its hold."""
    await run_on(http, cache, "host-1", "b0", "b", D1)
    batch_id = await submit(http, ["x", "y", "z", "b"], [("y", "x"), ("z", "y")], speculative_loading="4")
    x = await claim_on(http, "host-2")
    assert x is not None and x["theory"] == "pkg:x"
    now = asyncio.get_running_loop().time()
    coordinator.holds[(UUID(batch_id), "standard")] = Hold(now, now + 60, "pkg:b")

    body = {"tier": "standard", "worker": "host-1-w", "host": {"id": "host-1", "rank": 0}, "ahead": True}
    response = await post_claim(http, body)

    assert response.status_code == 200 and response.json()["theory"] == "pkg:y"


async def test_a_batch_is_passed_over_for_locality_at_most_the_window(
    http: httpx.AsyncClient, cache: FakeCache
) -> None:
    await run_on(http, cache, "host-1", "b0", "b", D1)
    await submit_as(http, "a1", "a")
    for i in range(WINDOW + 2):
        await submit_as(http, f"b{i + 1}", "b")

    theories = [(await claim_on(http, "host-1") or {}).get("theory") for _ in range(WINDOW + 1)]

    assert theories == ["pkg:b"] * WINDOW + ["pkg:a"]


async def test_concurrent_claims_pass_a_batch_over_at_most_the_window(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    await run_on(http, cache, "host-1", "b0", "b", D1)
    await submit_as(http, "a1", "a")
    for i in range(2 * WINDOW):
        await submit_as(http, f"b{i + 1}", "b")

    claims = await asyncio.gather(
        *(coordinator.claim(["standard"], f"host-1-{i}", host_id="host-1") for i in range(WINDOW + 1))
    )

    assert sorted(c.theory for c in claims if c is not None) == ["pkg:a"] + ["pkg:b"] * WINDOW


async def test_a_batch_of_a_higher_priority_is_never_passed_over(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    await run_on(http, cache, "host-1", "b0", "b", D1)
    await submit_as(http, "a1", "a", priority=1)
    await submit_as(http, "b1", "b")

    claimed = await claim_on(http, "host-1")

    assert claimed is not None and claimed["theory"] == "pkg:a"


@pytest.mark.parametrize(("warm_workers_seen", "expected"), [(2, "pkg:a"), (1, "pkg:b")])
async def test_a_host_above_the_scale_in_line_takes_the_head(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, warm_workers_seen: int, expected: str
) -> None:
    """A spot host (rank 1) that holds ``b``'s context is above the line while the rank-0 host's workers can run the
    two ready actions, so it takes the head, ``a``, and is left to empty; with room for one only, it is kept."""
    await run_on(http, cache, "host-9", "b0", "b", D1, rank=1)
    for worker in range(warm_workers_seen):
        coordinator.report_worker("host-0", f"w{worker}", ["standard"])
    await submit_as(http, "a1", "a")
    await submit_as(http, "b1", "b")

    claimed = await claim_on(http, "host-9", rank=1)

    assert claimed is not None and claimed["theory"] == expected


async def test_a_wake_goes_to_a_waiter_below_the_scale_in_line_that_holds_the_context(
    coordinator: Coordinator,
) -> None:
    coordinator.settings.warm_workers = 2  # host-0 and host-1 are kept, host-9 (rank 1) is above the line
    loop = asyncio.get_running_loop()
    waiters = {host: loop.create_future() for host in ["host-0", "host-1", "host-9"]}
    coordinator.claim_waiters = [
        (["standard"], _claim_rank(["standard"], host, 1 if host == "host-9" else 0), wake, False)
        for host, wake in waiters.items()
    ]
    for host in waiters:
        coordinator.report_worker(host, f"{host}-w", ["standard"])
    coordinator.theory_deps.update({"pkg:b": D1, "pkg:c": D2})
    coordinator.host_keys = {"host-1": {D1: None}, "host-9": {D1: None, D2: None}}

    coordinator._wake_claim("standard", theory="pkg:b")
    coordinator._wake_claim("standard", theory="pkg:c")  # held only above the line: the canonical waiter

    assert waiters["host-1"].result() == ("standard", False, None, "pkg:b")
    assert waiters["host-0"].result() == ("standard", False, None, "pkg:c")
    assert not waiters["host-9"].done()
    assert coordinator.locality.wakes == 1


async def test_a_wake_passed_on_keeps_its_theory(coordinator: Coordinator) -> None:
    coordinator.settings.warm_workers = 2
    loop = asyncio.get_running_loop()
    left, cold, warm = loop.create_future(), loop.create_future(), loop.create_future()
    left.set_result(("standard", False, None, "pkg:b"))
    coordinator.made_ready = 1
    coordinator.claim_waiters = [
        (["standard"], _claim_rank(["standard"], "host-0"), cold, False),
        (["standard"], _claim_rank(["standard"], "host-1"), warm, False),
    ]
    for host in ["host-0", "host-1"]:
        coordinator.report_worker(host, f"{host}-w", ["standard"])
    coordinator.host_keys = {"host-1": {"pkg:b": None}}

    coordinator._pass_wake(left)

    assert warm.result() == ("standard", False, None, "pkg:b") and not cold.done()


async def test_hosts_learn_contexts_and_forget_those_of_their_infrastructure_failures(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    await run_on(http, cache, "host-1", "x", "x", D1)
    await run_on(http, cache, "host-1", "y", "y", D2, failure="internal")
    await run_on(http, cache, "host-1", "z", "z", None, failure="proof")

    assert coordinator.theory_deps == {"pkg:x": D1, "pkg:y": D2}
    assert list(coordinator.host_keys["host-1"]) == [D1, "pkg:x", "pkg:z"]

    await run_on(http, cache, "host-1", "x2", "x", None, failure="internal")  # a worker that reports no deps-key

    assert list(coordinator.host_keys["host-1"]) == ["pkg:z"]


async def test_hosts_keep_their_contexts_through_a_quiet_spell_and_count_those_no_kept_host_holds_once_gone(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    """host-9's workers went quiet: it is no longer kept, but its contexts stay, as when its workers are replaced,
    until HOST_KEYS_SECONDS after its last worker was seen."""
    coordinator.settings.warm_workers = 1  # host-0 is kept
    for host in ["host-0", "host-9"]:
        coordinator.report_worker(host, f"{host}-w", ["standard"])
    coordinator.host_keys = {"host-0": {D1: None}, "host-9": {D1: None, D2: None}}
    gone = coordinator.clock() - timedelta(seconds=coordinator_module.HOST_REPORT_SECONDS + 1)
    coordinator.host_workers["host-9"] = {"host-9-w": (gone, ("high", "standard"))}

    queue = (await http.get("/v1/queue", headers=CLIENT)).json()

    assert queue["locality"]["hosts_left"] == 0 and "host-9" in coordinator.host_keys
    coordinator.keys_seen["host-9"] = coordinator.clock() - timedelta(seconds=coordinator_module.HOST_KEYS_SECONDS)

    queue = (await http.get("/v1/queue", headers=CLIENT)).json()

    assert {k: queue["locality"][k] for k in ["hosts_left", "keys_left", "keys_lost"]} == {
        "hosts_left": 1, "keys_left": 2, "keys_lost": 1
    }
    assert "host-9" not in coordinator.host_keys


def test_result_records_carry_an_optional_deps_key() -> None:
    assert parse_result(result("a", "built", deps_key=D1)).deps_key == D1
    assert parse_result(result("a", "built")).deps_key is None
    with pytest.raises(FormatError, match="deps-key"):
        parse_result(result("a", "built", deps_key="nope"))


def test_result_records_carry_whether_the_action_saved_checkpoints() -> None:
    assert parse_result(result("a", "built", checkpoint_saves="false")).checkpoint_saves is False
    assert parse_result(result("a", "built")).checkpoint_saves is True
    assert parse_result(result("a", "built", checkpoint_target="true")).checkpoint_target is True
    assert parse_result(result("a", "built")).checkpoint_target is False
    with pytest.raises(FormatError, match="checkpoint-saves"):
        parse_result(result("a", "built", checkpoint_saves="no"))
    with pytest.raises(FormatError, match="checkpoint-target"):
        parse_result(result("a", "built", checkpoint_target="yes"))


def counts(coordinator: Coordinator, *names: str) -> dict[str, int]:
    return {name: getattr(coordinator.locality, name) for name in names}


async def test_claims_count_what_their_host_held_of_the_theory(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "LOCALITY_HOLD_SECONDS", 0)  # no build is left for its holder here
    coordinator.theory_deps.update({"pkg:t": D1, "pkg:u": D1})
    coordinator.host_keys = {"host-1": {"pkg:t": None}, "host-2": {D1: None}}
    for host in ["host-1", "host-2", "host-3"]:
        coordinator.report_worker(host, f"{host}-w", ["standard"])

    for name, theory, host in [("t1", "t", "host-1"), ("u1", "u", "host-2"), ("t2", "t", "host-3"), ("v1", "v", "host-3")]:
        await submit_as(http, name, theory)
        claimed = await claim_on(http, host)
        assert claimed is not None and claimed["theory"] == f"pkg:{theory}"

    queue = (await http.get("/v1/queue", headers=CLIENT)).json()
    assert {k: queue["locality"][k] for k in ["hit_theory", "hit_deps", "missed_held", "unheld"]} == {
        "hit_theory": 1, "hit_deps": 1, "missed_held": 1, "unheld": 1
    }


async def test_a_build_held_for_another_host_is_no_competitor_of_the_claim_that_left_it(
    http: httpx.AsyncClient,
    cache: FakeCache,
    coordinator: Coordinator,
    monkeypatch: pytest.MonkeyPatch,
    caplog: pytest.LogCaptureFixture,
) -> None:
    """A claim from cold host-3 can't take ``b1``, held for host-1, so no contention line names it."""
    monkeypatch.setattr(coordinator_module, "CONTENTION_SAMPLE", 1.0)
    caplog.set_level(logging.INFO, logger="uvicorn.claims")
    await run_on(http, cache, "host-1", "b0", "b", D1)
    await submit_as(http, "b1", "b")
    await submit_as(http, "a1", "a")
    assert await contention_lines(coordinator, caplog) == []

    cold = await claim_on(http, "host-3")

    assert cold is not None and cold["theory"] == "pkg:a"
    assert await contention_lines(coordinator, caplog) == []


async def test_a_build_a_claim_would_leave_for_another_host_is_no_competitor_of_the_build_it_takes_first(
    http: httpx.AsyncClient,
    cache: FakeCache,
    coordinator: Coordinator,
    monkeypatch: pytest.MonkeyPatch,
    caplog: pytest.LogCaptureFixture,
) -> None:
    """A claim from cold host-3 takes ``a1``, of a higher priority, before it reaches ``b1``, which it would leave to
    host-1: ``b1`` contests nothing, until host-1 claims and only ``b1`` is left."""
    monkeypatch.setattr(coordinator_module, "CONTENTION_SAMPLE", 1.0)
    caplog.set_level(logging.INFO, logger="uvicorn.claims")
    await run_on(http, cache, "host-1", "b0", "b", D1)
    await submit_as(http, "b1", "b")
    await submit_as(http, "a1", "a", priority=1)

    cold = await claim_on(http, "host-3")

    assert cold is not None and cold["theory"] == "pkg:a"
    assert await contention_lines(coordinator, caplog) == []
    await submit_as(http, "c1", "c")
    warm = await claim_on(http, "host-1")
    assert warm is not None and warm["theory"] == "pkg:b"
    (line,) = await contention_lines(coordinator, caplog)
    assert ",pkg:c,p0," in line, line


@pytest.mark.parametrize("locality", [True, False])
async def test_a_cold_host_leaves_a_build_its_kept_holder_holds_and_takes_the_next(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, locality: bool
) -> None:
    """``b`` ran on host-1, so a claim from cold host-3 leaves ``b1``, the head, to host-1 and takes ``a1``, which no
    host holds."""
    coordinator.settings.locality = locality
    await run_on(http, cache, "host-1", "b0", "b", D1)
    await submit_as(http, "b1", "b")
    await submit_as(http, "a1", "a")

    cold = await claim_on(http, "host-3")
    warm = await claim_on(http, "host-1")

    assert cold is not None and warm is not None
    assert (cold["theory"], warm["theory"]) == (("pkg:a", "pkg:b") if locality else ("pkg:b", "pkg:a"))
    assert counts(coordinator, "hit_theory", "missed_held", "unheld", "held_waits") == (
        {"hit_theory": 1, "missed_held": 0, "unheld": 2, "held_waits": 1} if locality
        else {"hit_theory": 0, "missed_held": 1, "unheld": 2, "held_waits": 0}
    )


async def test_a_claim_finding_only_held_builds_takes_one_once_its_hold_ends(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)  # only the hold's end ends the wait in time
    await run_on(http, cache, "host-1", "b0", "b", D1)
    await submit_as(http, "b1", "b")
    loop = asyncio.get_running_loop()
    started = loop.time()

    claimed = await coordinator.claim(["standard"], "cold", 10, host_id="host-3")

    waited = loop.time() - started
    assert claimed is not None and claimed.theory == "pkg:b"
    assert coordinator_module.LOCALITY_HOLD_SECONDS <= waited < 5
    assert counts(coordinator, "missed_held", "held_waits") == {"missed_held": 1, "held_waits": 1}
    assert coordinator.locality.held_ms_total >= 1000 * coordinator_module.LOCALITY_HOLD_SECONDS


async def test_a_hold_wakes_a_claim_waiting_on_the_holder(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    """A claim from cold host ``a`` leaves ``b1`` to host ``c``, which ran ``b``, and wakes the claim waiting there
    for it, not the better-ranked one on cold host ``b``; nothing new was made ready."""
    coordinator.settings.warm_workers = 3
    await run_on(http, cache, "c", "b0", "b", D1)
    batch_id = await submit_as(http, "b1", "b")
    loop = asyncio.get_running_loop()
    waiters = {host: loop.create_future() for host in ["b", "c"]}
    coordinator.claim_waiters = [
        (["standard"], _claim_rank(["standard"], host), wake, False) for host, wake in waiters.items()
    ]
    coordinator.report_worker("b", "b-w", ["standard"])
    made_ready = coordinator.made_ready

    assert await claim_on(http, "a") is None

    assert waiters["c"].result() == ("standard", False, batch_id, "pkg:b")
    assert not waiters["b"].done() and coordinator.made_ready == made_ready


@pytest.mark.parametrize(
    ("locality", "theory", "expected"), [(True, "pkg:b", "pkg:b"), (False, "pkg:b", "pkg:a"), (True, "pkg:c", "pkg:a")]
)
async def test_a_woken_claim_takes_the_build_it_was_woken_for_unless_another_claim_took_it(
    http: httpx.AsyncClient, coordinator: Coordinator, locality: bool, theory: str, expected: str
) -> None:
    """Woken for ``pkg:c``, a build of ``b1``'s batch another claim took, a claim takes the head."""
    coordinator.settings.locality = locality
    await submit_as(http, "a1", "a")
    woken_for = await submit_as(http, "b1", "b")

    ctx = ClaimCtx("w", host_id="host-5", hint=(woken_for, "standard", theory))
    claimed, _ = await coordinator._claim(["standard"], ctx)

    assert claimed is not None and claimed.theory == expected


async def test_a_woken_claim_leaves_the_build_it_was_woken_for_to_a_kept_host_holding_more_of_it(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    await run_on(http, cache, "host-1", "b0", "b", D1)
    await submit_as(http, "a1", "a")
    woken_for = await submit_as(http, "b1", "b")

    ctx = ClaimCtx("w", host_id="host-5", hint=(woken_for, "standard", "pkg:b"))
    claimed, _ = await coordinator._claim(["standard"], ctx)

    assert claimed is not None and claimed.theory == "pkg:a"


@pytest.mark.parametrize("head", ["b", "a"])
async def test_a_host_holding_only_the_context_leaves_the_build_to_a_host_that_ran_its_theory(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, head: str
) -> None:
    """Whether ``b1`` heads the ranking (held) or follows ``a1`` in its band (not swapped in)."""
    coordinator.settings.warm_workers = 3
    await run_on(http, cache, "host-2", "b0", "b", D1)
    coordinator.host_keys["host-1"] = {D1: None}
    for name in ["b", "a"] if head == "b" else ["a", "b"]:
        await submit_as(http, f"{name}1", name)

    first = await claim_on(http, "host-1")
    second = await claim_on(http, "host-2")

    assert first is not None and second is not None
    assert (first["theory"], second["theory"]) == ("pkg:a", "pkg:b")


async def test_a_wake_prefers_a_waiter_that_ran_the_theory_to_one_holding_only_its_context(
    coordinator: Coordinator,
) -> None:
    coordinator.settings.warm_workers = 3
    loop = asyncio.get_running_loop()
    waiters = {host: loop.create_future() for host in ["host-0", "host-1", "host-2"]}
    coordinator.claim_waiters = [
        (["standard"], _claim_rank(["standard"], host), wake, False) for host, wake in waiters.items()
    ]
    for host in waiters:
        coordinator.report_worker(host, f"{host}-w", ["standard"])
    coordinator.theory_deps["pkg:b"] = D1
    coordinator.host_keys = {"host-1": {D1: None}, "host-2": {"pkg:b": None, D1: None}}

    coordinator._wake_claim("standard", theory="pkg:b")

    assert waiters["host-2"].done() and not waiters["host-0"].done() and not waiters["host-1"].done()


@pytest.mark.parametrize(("short", "ready", "kept"), [(False, 1, False), (True, 1, True), (False, 5, True)])
def test_the_scale_in_line_counts_ready_builds_and_not_workers_waiting_for_memory(
    coordinator: Coordinator, short: bool, ready: int, kept: bool
) -> None:
    """host-0 runs one lease and has 5 workers: with one more build ready, they cover the line unless host-0 is
    short of memory, so its idle workers wait for memory rather than claim; with 5 ready, host-1 is needed too."""
    for i in range(5):
        coordinator.report_worker("host-0", f"host-0-w{i}", ["standard"])
    coordinator.report_worker("host-1", "host-1-w", ["standard"])
    coordinator.report_host(HostReport(id="host-0", memory_short=short, leases=1))
    coordinator.lease_hosts[uuid4()] = ("host-0", "host-0-w0", ["standard"])
    coordinator.ready_builds = ready

    assert ("host-1" in coordinator._kept_hosts()) == kept


@pytest.mark.parametrize("priorities", [False, True])
async def test_a_build_held_for_another_host_still_comes_before_claims_ahead(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch,
    priorities: bool,
) -> None:
    """Cold host-3 leaves ``b1`` to host-1 and waits out its hold rather than claim ``c`` ahead of its running
    parent; with priorities, ``c``'s batch (3) outranks ``x1`` (0) but not ``b1`` (5)."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    await run_on(http, cache, "host-1", "b0", "b", D1)
    await submit(http, ["a", "c"], [("c", "a")], speculative_loading="4", priority="3" if priorities else "0")
    leased = await claim_on(http, "host-0")
    assert leased is not None and leased["theory"] == "pkg:a"
    await submit_as(http, "b1", "b", priority=5 if priorities else 0)
    if priorities:
        await submit_as(http, "x1", "x")

    claimed = await coordinator.claim(["standard"], "cold", 10, host_id="host-3", ahead=True)

    assert claimed is not None and claimed.theory == "pkg:b"


async def test_a_hold_wakes_no_waiter_holding_less_of_the_theory_than_the_host_it_is_left_for(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    """``b1`` is left for host ``c``, which ran ``b``; the claim waiting on ``b``, which holds only its context,
    would only find it held again."""
    coordinator.settings.warm_workers = 3
    await run_on(http, cache, "c", "b0", "b", D1)
    await submit_as(http, "b1", "b")
    coordinator.host_keys["b"] = {D1: None}
    wake = asyncio.get_running_loop().create_future()
    coordinator.claim_waiters = [(["standard"], _claim_rank(["standard"], "b"), wake, False)]
    coordinator.report_worker("b", "b-w", ["standard"])

    assert await claim_on(http, "a") is None

    assert not wake.done()


async def test_a_release_wake_counts_the_build_it_made_ready_in_the_scale_in_line(coordinator: Coordinator) -> None:
    """host-1 runs the only lease and holds ``b``: with the build just made ready, the line keeps it after cold
    host-0, though no sweep has counted that build yet."""
    loop = asyncio.get_running_loop()
    waiters = {host: loop.create_future() for host in ["host-0", "host-1"]}
    coordinator.claim_waiters = [
        (["standard"], _claim_rank(["standard"], host), wake, False) for host, wake in waiters.items()
    ]
    for host in waiters:
        coordinator.report_worker(host, f"{host}-w", ["standard"])
    coordinator.lease_hosts[uuid4()] = ("host-1", "host-1-w9", ["standard"])
    coordinator.host_keys = {"host-1": {"pkg:b": None}}

    coordinator._wake_claim("standard", theory="pkg:b")

    assert waiters["host-1"].done() and not waiters["host-0"].done()


async def test_a_release_hands_the_claim_it_wakes_the_batch_it_made_ready(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    hints: list[tuple[UUID, str, str] | None] = []
    claim = coordinator._claim

    async def recording(tiers: list[str], ctx: ClaimCtx, outranked: Any = None) -> Any:
        hints.append(ctx.hint)
        return await claim(tiers, ctx, outranked)

    monkeypatch.setattr(coordinator, "_claim", recording)
    waiting = asyncio.create_task(coordinator.claim(["standard"], "w", 10, host_id="host-5"))
    while not coordinator.claim_waiters:
        await asyncio.sleep(0.01)
    batch_id = await submit_as(http, "a1", "a")

    claimed = await waiting

    assert claimed is not None and claimed.theory == "pkg:a"
    assert hints[-1] == (batch_id, "standard", "pkg:a")


def test_high_work_draws_its_scale_in_line_over_the_hosts_with_burst_workers(coordinator: Coordinator) -> None:
    """Warm host-0's standard workers cover the warm workers, but can't take high work."""
    coordinator.settings.warm_workers = 2
    for i in range(2):
        coordinator.report_worker("host-0", f"host-0-w{i}", ["standard"])
    coordinator.report_worker("host-9", "host-9-w", ["high", "standard"])

    assert (coordinator._kept_hosts(1), coordinator._kept_hosts(1, "high")) == ({"host-0"}, {"host-9"})


def test_full_hosts_come_before_partly_drained_ones_below_the_line(coordinator: Coordinator) -> None:
    """host-0 kept one of its workers through a scale-in; full host-1 can run the work alone, so host-0 is above
    the line, though it comes first in canonical order."""
    coordinator.settings.warm_workers = 0
    coordinator.report_worker("host-0", "host-0-w0", ["high", "standard"])
    for i in range(4):
        coordinator.report_worker("host-1", f"host-1-w{i}", ["high", "standard"])

    assert (coordinator._kept_hosts(3), coordinator._kept_hosts(3, "high")) == ({"host-1"}, {"host-1"})


def test_the_high_line_counts_high_work_and_burst_workers_only(coordinator: Coordinator) -> None:
    """One ready high build needs one burst host, whatever the warm workers wanted; with host-8's burst worker
    leased, host-9 too, though host-8's standard workers are free."""
    coordinator.settings.warm_workers = 5
    for host in ["host-8", "host-9"]:
        coordinator.report_worker(host, f"{host}-w", ["high", "standard"])
    for i in range(3):
        coordinator.report_worker("host-8", f"host-8-s{i}", ["standard"])

    assert coordinator._kept_hosts(1, "high") == {"host-8"}
    coordinator.lease_hosts[uuid4()] = ("host-8", "host-8-w", ["high", "standard"])
    assert coordinator._kept_hosts(1, "high") == {"host-8", "host-9"}


async def test_a_holder_claiming_unwoken_during_a_hold_takes_its_build_before_better_ranked_waiters(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    """``b1`` is held for host-1, which ran ``b``; a claim from host-1 that wasn't woken for it isn't deferred to the
    claim waiting on better-ranked cold host-0, which would take it cold once the hold ends."""
    coordinator.settings.warm_workers = 3
    await run_on(http, cache, "host-1", "b0", "b", D1, rank=1)
    await submit_as(http, "b1", "b")
    assert await claim_on(http, "host-3", rank=1) is None
    wake = asyncio.get_running_loop().create_future()
    coordinator.claim_waiters = [(["standard"], _claim_rank(["standard"], "host-0"), wake, False)]
    coordinator.report_worker("host-0", "host-0-w", ["standard"])

    claimed = await claim_on(http, "host-1", rank=1)

    assert claimed is not None and claimed["theory"] == "pkg:b"
    assert counts(coordinator, "hit_theory", "held_waits") == {"hit_theory": 1, "held_waits": 1}


async def test_a_claim_passing_over_a_held_build_wakes_a_holder_that_began_waiting_after_the_hold(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    coordinator.settings.warm_workers = 3
    await run_on(http, cache, "c", "b0", "b", D1)
    batch_id = await submit_as(http, "b1", "b")
    assert await claim_on(http, "a") is None  # the hold begins; nobody waits on c yet
    wake = asyncio.get_running_loop().create_future()
    coordinator.claim_waiters = [(["standard"], _claim_rank(["standard"], "c"), wake, False)]

    assert await claim_on(http, "a") is None

    assert wake.result() == ("standard", False, batch_id, "pkg:b")


async def test_the_end_of_a_hold_wakes_a_waiting_claim_for_the_build_left(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Cold host-3 leaves ``b1`` to host-1 and takes ``a1``, which wakes the claim waiting on host-8 in case batch
    ``a`` has another; when the hold ends, the claim waiting on cold host-9 is woken for ``b1``, though host-1 never
    came for it, and nothing new was made ready."""
    monkeypatch.setattr(coordinator_module, "LOCALITY_HOLD_SECONDS", 0.05)
    coordinator.settings.warm_workers = 3
    await run_on(http, cache, "host-1", "b0", "b", D1)
    batch_id = await submit_as(http, "b1", "b")
    await submit_as(http, "a1", "a")
    wake, passed_on = asyncio.get_running_loop().create_future(), asyncio.get_running_loop().create_future()
    coordinator.claim_waiters = [
        (["standard"], _claim_rank(["standard"], "host-9"), wake, False),
        (["standard"], _claim_rank(["standard"], "host-8"), passed_on, False),
    ]
    made_ready = coordinator.made_ready
    claimed = await claim_on(http, "host-3")
    assert claimed is not None and claimed["theory"] == "pkg:a"
    assert passed_on.result() == ("standard", False, None, None)

    await asyncio.wait_for(asyncio.shield(wake), 5)

    assert wake.result() == ("standard", False, batch_id, "pkg:b") and coordinator.made_ready == made_ready


@pytest.mark.parametrize("hinted", [False, True])
async def test_a_build_that_waited_out_its_hold_is_not_passed_over_again(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, hinted: bool
) -> None:
    """``b1`` waited out its hold for host-1; host-2, which ran ``a``, takes it rather than swap in ``a1``, also when
    woken for ``a1``."""
    monkeypatch.setattr(coordinator_module, "LOCALITY_HOLD_SECONDS", 0.05)
    coordinator.settings.warm_workers = 3
    await run_on(http, cache, "host-1", "b0", "b", D1)
    await run_on(http, cache, "host-2", "a0", "a", D2)
    await submit_as(http, "b1", "b")
    assert await claim_on(http, "host-3") is None
    await asyncio.sleep(0.1)
    a_batch = await submit_as(http, "a1", "a")

    if hinted:
        ctx = ClaimCtx("w", host_id="host-2", hint=(a_batch, "standard", "pkg:a"))
        claimed, _ = await coordinator._claim(["standard"], ctx)
        theory = claimed.theory if claimed is not None else None
    else:
        theory = (await claim_on(http, "host-2") or {}).get("theory")

    assert theory == "pkg:b"


async def held_in_a_busier_batch(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, *, context_only: bool = False
) -> tuple[str, str]:
    """A batch of ``x`` and ``y`` with one of them leased, whose other build, returned with the batch, is held for
    host-1, which alone ran its theory (or holds its context), after a cold claim from host-3 found it. The hold lasts
    30 s, so it is still on when the test's own claims come, however slow the runner."""
    monkeypatch.setattr(coordinator_module, "LOCALITY_HOLD_SECONDS", 30)
    coordinator.settings.warm_workers = 3
    batch_id = await submit(http, ["x", "y"])
    leased = await claim_on(http, "host-2")
    assert leased is not None
    theory = "pkg:y" if leased["theory"] == "pkg:x" else "pkg:x"
    if context_only:
        coordinator.theory_deps[theory] = D1
    coordinator.host_keys["host-1"] = {D1 if context_only else theory: None}
    coordinator.report_worker("host-1", "host-1-w", ["standard"])
    assert await claim_on(http, "host-3") is None
    return batch_id, theory


def wait_on_host_0(coordinator: Coordinator) -> None:
    """A claim waits on host-0, which ranks before host-1: an unwoken claim from host-1 defers to it."""
    coordinator.claim_waiters = [
        (["standard"], _claim_rank(["standard"], "host-0"), asyncio.get_running_loop().create_future(), False)
    ]
    coordinator.report_worker("host-0", "host-0-w", ["standard"])


async def test_a_holder_claiming_unwoken_finds_its_held_build_behind_a_batch_running_less(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """``a1``'s batch runs nothing, so it heads the ranking, in another band than the held build's."""
    _, theory = await held_in_a_busier_batch(http, coordinator, monkeypatch)
    await submit_as(http, "a1", "a")
    wait_on_host_0(coordinator)

    claimed = await claim_on(http, "host-1")

    assert claimed is not None and claimed["theory"] == theory


async def test_a_holder_claiming_unwoken_takes_nothing_but_its_held_build_ahead_of_better_ranked_waiters(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """``a1`` ranks first by its priority, so the held build is no candidate for the hint; host-1 leaves ``a1`` to
    host-0's claim, which ranks better."""
    await held_in_a_busier_batch(http, coordinator, monkeypatch)
    await submit_as(http, "a1", "a", priority=1)
    wait_on_host_0(coordinator)

    assert await claim_on(http, "host-1") is None


async def learn_high(http: httpx.AsyncClient, cache: FakeCache) -> None:
    """Build ``h`` once with a peak above the standard tier, so its next batches place it high."""
    await submit(http, ["h"])
    first = await claim_on(http, "host-9")
    assert first is not None
    cache.keys.add(ac_key("h"))
    assert (await complete(http, first["attempt_token"], result("h", "built", peak_rss_mb="5000"))).status_code == 200


async def test_a_holder_claiming_unwoken_takes_a_ready_build_of_an_earlier_tier_before_its_held_build(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """``h`` peaked above the standard tier, so it is ready as high work; host-1's worker takes high work first."""
    await learn_high(http, cache)
    await held_in_a_busier_batch(http, coordinator, monkeypatch)
    await submit(http, ["h"])
    wait_on_host_0(coordinator)
    coordinator.report_worker("host-1", "host-1-h", ["high", "standard"])  # as its claim does

    claimed = await coordinator.claim(["high", "standard"], "host-1-h", host_id="host-1")

    assert claimed is not None and claimed.theory == "pkg:h"


async def test_a_claim_passing_over_a_held_build_holds_it_for_the_kept_hosts_holding_the_most_of_it_now(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """host-0, kept, and host-9, above the scale-in line, came to hold the theory after the hold began: the next claim
    passing the build over wakes host-0, which ranks first, and not host-9."""
    batch_id, theory = await held_in_a_busier_batch(http, coordinator, monkeypatch)
    coordinator.host_keys["host-0"] = {theory: None}
    coordinator.host_keys["host-9"] = {theory: None}
    loop = asyncio.get_running_loop()
    waiters = {host: loop.create_future() for host in ["host-0", "host-1", "host-9"]}
    coordinator.claim_waiters = [
        (["standard"], _claim_rank(["standard"], host), wake, False) for host, wake in waiters.items()
    ]
    coordinator.report_worker("host-0", "host-0-w", ["standard"])

    assert await claim_on(http, "a") is None

    assert waiters["host-0"].result() == ("standard", False, UUID(batch_id), theory)
    assert not waiters["host-1"].done() and not waiters["host-9"].done()


async def test_a_claim_passing_over_a_held_build_leaves_it_to_a_host_that_has_come_to_hold_more_of_it(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """host-1 held only the context when the hold began; host-2 has run the theory since, so the build is no longer
    held for host-1, and the next claim passing it over wakes host-2."""
    batch_id, theory = await held_in_a_busier_batch(http, coordinator, monkeypatch, context_only=True)
    coordinator.host_keys["host-2"] = {theory: None}
    loop = asyncio.get_running_loop()
    waiters = {host: loop.create_future() for host in ["host-1", "host-2"]}
    coordinator.claim_waiters = [
        (["standard"], _claim_rank(["standard"], host), wake, False) for host, wake in waiters.items()
    ]

    assert await claim_on(http, "a") is None

    assert waiters["host-2"].result() == ("standard", False, UUID(batch_id), theory)
    assert not waiters["host-1"].done()


async def test_a_holder_claiming_unwoken_takes_its_held_build_only_while_it_holds_the_most_of_it(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """host-1 held only the context when the hold began; host-2, kept, has run the theory since, with no claim passing
    the build over in between. ``a1``, in another band, heads the ranking. An unwoken claim from host-1 defers to the
    claim waiting on host-0; one from host-2 takes the build."""
    _, theory = await held_in_a_busier_batch(http, coordinator, monkeypatch, context_only=True)
    coordinator.host_keys["host-2"] = {theory: None}
    coordinator.settings.warm_workers = 4  # host-2 below the scale-in line too
    await submit_as(http, "a1", "a")
    wait_on_host_0(coordinator)

    assert await claim_on(http, "host-1") is None
    claimed = await claim_on(http, "host-2")

    assert claimed is not None and claimed["theory"] == theory


async def test_a_hold_of_a_theory_the_batch_no_longer_builds_next_is_replaced(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Another coordinator process leased the held build, so this one still has its hold when the ranking shows the
    batch's next build: a claim passing that over holds it anew, for its own theory."""
    batch_id, theory = await held_in_a_busier_batch(http, coordinator, monkeypatch)
    key = (UUID(batch_id), "standard")
    now = asyncio.get_running_loop().time()
    coordinator.holds[key] = Hold(now, now + 60, "pkg:gone")

    assert await claim_on(http, "a") is None

    assert coordinator.holds[key][2] == theory
    assert coordinator.holds[key][1] < now + 60


def outranking(above: Callable[[int], list[str]]) -> Any:
    """Claims ahead that rank before ready builds of other batches by ``above``, and none of a build's own."""
    return SimpleNamespace(above=above, deepest={}, deeper=lambda *_: False, read=None, kept=lambda _: True)


async def test_a_claim_with_a_hint_only_tier_claims_ahead_for_the_build_that_stopped_it(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The ready high build ``h`` isn't the hint's, so the claim, deferring high, passes it; the standard build
    ``s`` ranks after an action claimed ahead, so the claim ahead is for ``s``'s tier and priority."""
    await learn_high(http, cache)
    await submit(http, ["h"])
    await submit(http, ["s"])
    asked: list[list[str]] = []

    async def claim_ahead(read: object, tiers: list[str], ctx: ClaimCtx, **_: object) -> None:
        asked.append(tiers)

    monkeypatch.setattr(coordinator, "_claim_ahead", claim_ahead)

    ctx = ClaimCtx("w", host_id="host-1", hint_only=frozenset({"high"}), held_tiers=frozenset({"high"}))
    claimed, _ = await coordinator._claim(["high", "standard"], ctx, outranking(lambda priority: ["standard"]))

    assert asked == [["standard"]]
    assert claimed is not None and claimed.theory == "pkg:s"


async def test_a_held_build_of_a_hint_only_tier_that_a_claim_ahead_outranks_is_claimed_ahead_of(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """``h``, high and held for host-1, heads the ranking but ranks after a high action claimed ahead."""
    await learn_high(http, cache)
    held = UUID(await submit(http, ["h"]))
    await submit(http, ["s"])
    now = asyncio.get_running_loop().time()
    coordinator.holds[(held, "high")] = Hold(now, now + 60, "pkg:h")
    coordinator.host_keys["host-1"] = {"pkg:h": None}
    coordinator.report_worker("host-1", "host-1-w", ["high", "standard"])
    asked: list[list[str]] = []

    async def claim_ahead(read: object, tiers: list[str], ctx: ClaimCtx, **_: object) -> None:
        asked.append(tiers)

    monkeypatch.setattr(coordinator, "_claim_ahead", claim_ahead)

    ctx = ClaimCtx("w", host_id="host-1", hint_only=frozenset({"high"}), held_tiers=frozenset({"high"}))
    await coordinator._claim(["high", "standard"], ctx, outranking(lambda priority: ["high"]))

    assert asked == [["high"]]


async def test_a_hint_only_claim_whose_held_build_a_claim_ahead_goes_before_leaves_the_head_s_build_ready(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """``h`` of the second batch is held for host-1, but its batch's deeper claim ahead goes first. Deferring high,
    the claim takes nothing high: it leaves the head batch's ``h`` to the next claim rather than lock and drop it."""
    await learn_high(http, cache)
    head = UUID(await submit(http, ["h"]))
    held = UUID(await submit(http, ["h"]))
    now = asyncio.get_running_loop().time()
    coordinator.holds[(held, "high")] = Hold(now, now + 60, "pkg:h")
    coordinator.host_keys["host-1"] = {"pkg:h": None}
    coordinator.report_worker("host-1", "host-1-w", ["high"])

    async def claim_ahead(*_: object, **__: object) -> None:
        return None

    monkeypatch.setattr(coordinator, "_claim_ahead", claim_ahead)
    outranked = SimpleNamespace(above=lambda *_: [], deepest={}, deeper=lambda batch, *_: batch == held)
    coordinator.settings.claim_ranking_seconds = 3600
    ranking = await coordinator._current_ranking(("high",))

    ctx = ClaimCtx("w", host_id="host-1", hint_only=frozenset({"high"}), held_tiers=frozenset({"high"}))
    claimed, _ = await coordinator._claim(["high"], ctx, outranked)

    assert claimed is None
    assert (head, "high") not in ranking.exhausted


async def test_a_hint_only_claim_whose_better_held_build_a_claim_ahead_goes_before_takes_the_head_held_for_it(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """``g``, the head, and ``h`` are both held for host-1, which holds more of ``h``; ``h``'s batch has a deeper claim
    ahead, which goes first, so the claim takes ``g`` under its own hold."""
    await learn_high(http, cache)
    await submit(http, ["g"])  # built once with a peak above the standard tier, as learn_high builds h
    claimed_g = await claim_on(http, "host-9")
    assert claimed_g is not None and claimed_g["theory"] == "pkg:g"
    cache.keys.add(ac_key("g"))
    record = result("g", "built", peak_rss_mb="5000")
    assert (await complete(http, claimed_g["attempt_token"], record)).status_code == 200
    head = UUID(await submit(http, ["g"]))
    held = UUID(await submit(http, ["h"]))
    now = asyncio.get_running_loop().time()
    coordinator.holds[(head, "high")] = Hold(now, now + 60, "pkg:g")
    coordinator.holds[(held, "high")] = Hold(now, now + 60, "pkg:h")
    coordinator.theory_deps["pkg:g"] = D1
    coordinator.host_keys["host-1"] = {"pkg:h": None, D1: None}
    coordinator.report_worker("host-1", "host-1-w", ["high"])
    outranked = SimpleNamespace(above=lambda *_: [], deepest={}, deeper=lambda batch, *_: batch == held)

    ctx = ClaimCtx("w", host_id="host-1", hint_only=frozenset({"high"}), held_tiers=frozenset({"high"}))
    claimed, _ = await coordinator._claim(["high"], ctx, outranked)

    assert claimed is not None and (claimed.batch_id, claimed.theory) == (head, "pkg:g")


@pytest.mark.parametrize("failing", ["_lock_unleased", "_lease"])
async def test_a_hold_taken_by_a_claim_that_fails_to_lease_its_build_is_put_back(
    http: httpx.AsyncClient,
    cache: FakeCache,
    coordinator: Coordinator,
    monkeypatch: pytest.MonkeyPatch,
    failing: str,
) -> None:
    """``b1`` is held for host-1; host-1's claim fails while locking or leasing it, so ``b1`` stays ready and held,
    in the ranking the claims share too."""
    await run_on(http, cache, "host-1", "b0", "b", D1)
    held = await submit_as(http, "b1", "b")
    coordinator.settings.claim_ranking_seconds = 3600
    assert await claim_on(http, "host-3") is None
    hold = coordinator.holds[(held, "standard")]

    async def fail(*_: object, **__: object) -> None:
        raise RuntimeError("database gone")

    with monkeypatch.context() as patch:
        patch.setattr(coordinator, failing, fail)
        with pytest.raises(RuntimeError):
            await coordinator.claim(["standard"], "w", 0, host_id="host-1")

    assert coordinator.holds[(held, "standard")] == hold
    claimed = await claim_on(http, "host-3")
    assert claimed is None
    claimed = await claim_on(http, "host-1")
    assert claimed is not None and claimed["theory"] == "pkg:b"


async def test_a_hold_ends_only_for_the_build_it_held(http: httpx.AsyncClient, coordinator: Coordinator) -> None:
    """An ended hold of another theory, left after another process's claim took the held build, doesn't keep claims
    from passing over the batch's next build."""
    key = (await submit_as(http, "b1", "b"), "standard")
    ranking = await coordinator._current_ranking(("standard",))
    now = asyncio.get_running_loop().time()

    coordinator.holds[key] = Hold(now - 1, now - 0.5, "pkg:gone")
    assert not coordinator._hold_ended(ranking, key)
    coordinator.holds[key] = Hold(now - 1, now - 0.5, "pkg:b")
    assert coordinator._hold_ended(ranking, key)


async def test_a_holder_claiming_unwoken_finds_the_build_held_for_it_among_several_held(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    """host-1 holds the context of ``x`` and ``y``, and kept host-2 ran ``x``: both builds are held, ``x`` for host-2
    and ``y`` for host-1, which takes ``y`` though the hold of ``x`` began first."""
    coordinator.settings.warm_workers = 4
    coordinator.theory_deps["pkg:x"] = coordinator.theory_deps["pkg:y"] = D1
    coordinator.host_keys["host-1"] = {D1: None}
    coordinator.host_keys["host-2"] = {"pkg:x": None}
    coordinator.report_worker("host-1", "host-1-w", ["standard"])
    coordinator.report_worker("host-2", "host-2-w", ["standard"])
    await submit_as(http, "x1", "x")
    await submit_as(http, "y1", "y")
    assert await claim_on(http, "host-3") is None
    assert len(coordinator.holds) == 2
    wait_on_host_0(coordinator)

    claimed = await claim_on(http, "host-1")

    assert claimed is not None and claimed["theory"] == "pkg:y"


async def test_a_claim_swapping_past_a_held_build_wakes_a_holder_that_began_waiting_after_the_hold(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    """``b1``, the head, is held for host-1 and ``a1`` for host-4, which takes ``a1`` from behind ``b1``, waking the
    claim host-1 started waiting after the hold began."""
    await run_on(http, cache, "host-1", "b0", "b", D1)
    await run_on(http, cache, "host-4", "a0", "a", D2)
    held = await submit_as(http, "b1", "b")
    await submit_as(http, "a1", "a")
    coordinator.settings.warm_workers = 5
    assert await claim_on(http, "host-3") is None
    assert (held, "standard") in coordinator.holds
    wake = asyncio.get_running_loop().create_future()
    coordinator.claim_waiters = [(["standard"], _claim_rank(["standard"], "host-1"), wake, False)]

    claimed = await claim_on(http, "host-4")

    assert claimed is not None and claimed["theory"] == "pkg:a"
    assert wake.result() == ("standard", False, held, "pkg:b")


async def test_a_claim_swapping_within_its_band_to_a_build_held_for_its_host_takes_no_other_build_of_its_batch(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """``a1`` is held for host-4, whose claim, woken for another tier, swaps to it past ``b1``, the head; another
    process's claim took ``a1`` since the ranking was read, so the lock finds a build of another theory: host-4's claim
    leaves it and takes ``b1``."""
    await run_on(http, cache, "host-4", "a0", "a", D2)
    await submit_as(http, "b1", "b")
    held = await submit_as(http, "a1", "a")
    coordinator.settings.warm_workers = 5
    now = asyncio.get_running_loop().time()
    coordinator.holds[(held, "standard")] = Hold(now, now + 60, "pkg:a")
    lock = coordinator._lock_unleased

    async def next_build(*args: Any) -> Any:
        row = await lock(*args)
        return row if row is None or row.theory == "pkg:b" else SimpleNamespace(**{**row._mapping, "theory": "pkg:z"})

    monkeypatch.setattr(coordinator, "_lock_unleased", next_build)

    ctx = ClaimCtx("host-4-w", host_id="host-4", hint=(uuid4(), "high", "pkg:h"))
    claimed, _ = await coordinator._claim(["standard"], ctx)

    assert claimed is not None and claimed.theory == "pkg:b"


async def test_a_hold_of_another_theory_counts_no_held_wait(http: httpx.AsyncClient, coordinator: Coordinator) -> None:
    """The hold left after another process's claim took the held build isn't the claimed build's."""
    key = (await submit_as(http, "b1", "b"), "standard")
    now = asyncio.get_running_loop().time()
    coordinator.holds[key] = Hold(now, now + 60, "pkg:gone")

    claimed = await claim_on(http, "host-3")

    assert claimed is not None and claimed["theory"] == "pkg:b"
    assert counts(coordinator, "held_waits") == {"held_waits": 0}


async def test_a_holder_claiming_unwoken_tries_each_tier_with_a_held_build(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """host-1 ran ``h``, held as high work, but takes no high work, so ``h`` isn't held for it; the standard build
    held for it, whose hold began later, it takes ahead of the claim waiting on host-0, to which it defers both
    tiers."""
    await learn_high(http, cache)
    held_high = UUID(await submit(http, ["h"]))
    now = asyncio.get_running_loop().time()
    coordinator.holds[(held_high, "high")] = Hold(now, now + 60, "pkg:h")
    _, theory = await held_in_a_busier_batch(http, coordinator, monkeypatch)
    coordinator.host_keys["host-1"]["pkg:h"] = None
    coordinator.claim_waiters = [
        (
            ["high", "standard"], _claim_rank(["high", "standard"], "host-0", 0, 1),  # its one worker below
            asyncio.get_running_loop().create_future(), False,
        )
    ]
    coordinator.report_worker("host-0", "host-0-w", ["high", "standard"])

    claimed = await coordinator.claim(["high", "standard"], "host-1-w", 0, host_id="host-1")

    assert claimed is not None and claimed.theory == theory


@pytest.mark.parametrize("woken", [False, True])
async def test_a_holder_swapping_to_its_held_build_takes_no_other_build_of_its_batch(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, woken: bool
) -> None:
    """Another process's claim took the held build since the ranking was read, so the lock finds the batch's next
    build, of another theory: host-1's claim, unwoken or woken for the held build, leaves it and takes ``a1``, the
    head."""
    batch_id, theory = await held_in_a_busier_batch(http, coordinator, monkeypatch)
    await submit_as(http, "a1", "a")
    lock = coordinator._lock_unleased

    async def next_build(*args: Any) -> Any:
        row = await lock(*args)
        return row if row is None or row.theory == "pkg:a" else SimpleNamespace(**{**row._mapping, "theory": "pkg:z"})

    monkeypatch.setattr(coordinator, "_lock_unleased", next_build)

    if woken:
        hint = (UUID(batch_id), "standard", theory)
        claimed, _ = await coordinator._claim(["standard"], ClaimCtx("host-1-w", host_id="host-1", hint=hint))
    else:
        claimed = await coordinator.claim(["standard"], "host-1-w", 0, host_id="host-1")

    assert claimed is not None and claimed.theory == "pkg:a"


def ran_on(coordinator: Coordinator, theory: str, *hosts: str) -> None:
    """``pkg:<theory>`` ran on each of ``hosts`` in turn, which have a worker each and are kept, saving its
    checkpoints."""
    coordinator.settings.warm_workers = len(hosts)
    for host in hosts:
        coordinator.report_worker(host, f"{host}-w", ["standard"])
        coordinator.host_keys.setdefault(host, {})[f"pkg:{theory}"] = None
        coordinator.last_host[f"pkg:{theory}"] = host


@pytest.mark.parametrize("locality", [True, False])
async def test_a_host_that_ran_a_theory_earlier_leaves_it_to_the_host_that_ran_it_last(
    http: httpx.AsyncClient, coordinator: Coordinator, locality: bool
) -> None:
    """``b`` ran on host-1, then on host-2: host-1's claim leaves ``b1``, the head, to host-2 and takes ``a1``."""
    coordinator.settings.locality = locality
    ran_on(coordinator, "b", "host-1", "host-2")
    await submit_as(http, "b1", "b")
    await submit_as(http, "a1", "a")

    earlier = await coordinator.claim(["standard"], "host-1-w", 0, host_id="host-1")
    last = await coordinator.claim(["standard"], "host-2-w", 0, host_id="host-2")

    assert earlier is not None and last is not None
    assert (earlier.theory, last.theory) == (("pkg:a", "pkg:b") if locality else ("pkg:b", "pkg:a"))
    # Only a claim from the theory's last host says so (_level 3), not one from a host that ran it before.
    assert (earlier.last_host, last.last_host) == ((False, True) if locality else (False, False))
    assert counts(coordinator, "last_hit", "last_unheld", "last_unknown", "held_waits") == (
        {"last_hit": 1, "last_unheld": 0, "last_unknown": 1, "held_waits": 1} if locality
        else {"last_hit": 0, "last_unheld": 1, "last_unknown": 1, "held_waits": 0}
    )


async def test_the_last_host_is_the_host_of_the_latest_finished_action_that_saved_checkpoints(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """``b`` ran on host-1, then a probe of it under no-checkpoint-saves on host-2, and on host-3 a cache hit, a
    script run in it and a passing build of it as a dependency of another target, which saved nothing newer: host-1
    stays its last host, until ``b`` ran on host-2, and then until an infrastructure failure there."""
    monkeypatch.setattr(coordinator_module, "LOCALITY_HOLD_SECONDS", 0)  # no build is left for its holder here
    await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof")
    await run_on(http, cache, "host-2", "b1", "b", D1, failure="proof", saves=False)

    assert coordinator.last_host == {"pkg:b": "host-1"}
    assert (coordinator._level("host-1", "pkg:b"), coordinator._level("host-2", "pkg:b")) == (3, 2)
    await run_on(http, cache, "host-3", "b4", "b", D1, cached=True)
    await run_on(http, cache, "host-3", "b5", "b", D1, action_class="run")
    await run_on(http, cache, "host-3", "b6", "b", D1, target=False)
    assert coordinator.last_host == {"pkg:b": "host-1"}
    await run_on(http, cache, "host-2", "b2", "b", D1)
    assert coordinator.last_host == {"pkg:b": "host-2"}
    await run_on(http, cache, "host-2", "b3", "b", D1, failure="internal")
    assert coordinator.last_host == {}


async def test_each_checkout_of_a_theory_follows_its_own_last_host(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Checkouts A and B both check ``b``: A's failed on host-1, then B's on host-2. Each checkout's next check is
    from its own last host only, with its checkout in the claim, and a batch naming no checkout keeps the theory's
    own last host. A checkout that never built ``b`` still finds its dependency context where it ran."""
    monkeypatch.setattr(coordinator_module, "LOCALITY_HOLD_SECONDS", 0)  # no build is left for its holder here
    a, b, c = "a" * 64, "b" * 64, "c" * 64
    await run_on(http, cache, "host-3", "b0", "b", D1, failure="proof")
    await run_on(http, cache, "host-1", "b1", "b", D1, failure="proof", checkout=a)
    await run_on(http, cache, "host-2", "b2", "b", D1, failure="proof", checkout=b)

    assert coordinator.last_host == {"pkg:b": "host-3", f"pkg:b {a}": "host-1", f"pkg:b {b}": "host-2"}
    assert [coordinator._level(h, f"pkg:b {c}") for h in ("host-1", "host-2", "host-3")] == [1, 1, 1]
    await submit_as(http, "b3", "b", checkout=a)
    from_last = await claim_on(http, "host-1")
    await submit_as(http, "b4", "b", checkout=b)
    from_another = await claim_on(http, "host-1")
    assert from_last is not None and from_another is not None
    assert (from_last["last_host"], from_last["checkout"]) == (True, a)
    assert (from_another["last_host"], from_another["checkout"]) == (False, b)
    await submit_as(http, "b5", "b")
    plain = await claim_on(http, "host-3")
    assert plain is not None and (plain["last_host"], plain["checkout"]) == (True, None)


async def test_a_batch_naming_a_malformed_checkout_is_refused(http: httpx.AsyncClient) -> None:
    text = batch_text(["b1"], theories={"b1": "b"})
    response = await http.post("/v1/batches", content=text, headers={**CLIENT, "Holbuild-Checkout": "/home/x"})
    assert response.status_code == 422, response.text


@pytest.mark.parametrize("target", [True, False])
async def test_a_build_killed_without_a_record_takes_the_last_host_only_as_a_target(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, target: bool
) -> None:
    """``b`` ran on host-1, then a build of it on host-2 was killed before it wrote a record, as by its own heap
    running out: as a target it saved checkpoints as it ran, so host-2 is its last host; as a non-target it saved
    none."""
    monkeypatch.setattr(coordinator_module, "LOCALITY_HOLD_SECONDS", 0)  # no build is left for its holder here
    await run_on(http, cache, "host-1", "b0", "b", D1)
    await submit_as(http, "b1", "b")
    claimed = await claim_on(http, "host-2")
    assert claimed is not None and claimed["theory"] == "pkg:b", claimed
    record = (
        f"holbuild-action-result-v1\nspec={spec('b1')}\ninput-key=\nstatus=failed\nfailure=memory\n"
        f"memory-cause=poly-out-of-store\ndetail=killed\n{'checkpoint-target=true' if target else ''}\n"
    )

    assert (await complete(http, claimed["attempt_token"], record)).status_code == 200
    assert coordinator.last_host == {"pkg:b": "host-2" if target else "host-1"}


@pytest.mark.parametrize("cause", ["kernel-oom", "both", "sigkill-unknown", None])
async def test_a_host_that_ran_out_of_memory_for_a_theory_holds_none_of_it(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, cause: str | None,
) -> None:
    """Host-2 ran out of memory building ``b``, whose last host is host-1, and ``c``, whose last host it was: it
    holds neither theory nor its context any more, so no retry is left for host-2, whose memory is taken, and
    ``b``'s is still left for host-1."""
    extra = {"checkpoint_target": "true"} | ({} if cause is None else {"memory_cause": cause})

    async def out_of_memory(name: str, theory: str) -> None:
        await submit_as(http, name, theory)
        claimed = await claim_on(http, "host-2")
        assert claimed is not None and claimed["theory"] == f"pkg:{theory}", claimed
        record = result(name, "failed", "memory", **extra)
        assert (await complete(http, claimed["attempt_token"], record)).status_code == 200

    await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof")
    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(coordinator_module, "LOCALITY_HOLD_SECONDS", 0)  # host-2 claims b1, left for host-1
        await out_of_memory("b1", "b")
    await run_on(http, cache, "host-2", "c0", "c", D2, failure="proof")
    assert coordinator.last_host == {"pkg:b": "host-1", "pkg:c": "host-2"}
    await out_of_memory("c1", "c")

    assert coordinator.last_host == {"pkg:b": "host-1"}
    def kept(_tier: str) -> set[str]:
        return {"host-1", "host-2"}

    assert coordinator._level("host-2", "pkg:b") == coordinator._level("host-2", "pkg:c") == 0
    assert coordinator._best_level("pkg:c", "high", "host-3", kept) == 0
    assert coordinator._best_level("pkg:b", "high", "host-3", kept) == 3


@pytest.mark.parametrize("short", [False, True])
async def test_a_build_is_not_left_for_a_holder_short_of_memory(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, short: bool
) -> None:
    """``b`` ran on host-1: a claim from cold host-3 leaves ``b1``, the head, to host-1 and takes ``a1``, unless
    host-1 reported itself short of memory, its workers waiting before they claim: then host-3 takes ``b1`` now."""
    await run_on(http, cache, "host-1", "b0", "b", D1)
    coordinator.report_host(HostReport(id="host-1", memory_short=short, leases=1))
    await submit_as(http, "b1", "b")
    await submit_as(http, "a1", "a")

    cold = await claim_on(http, "host-3")

    assert cold is not None and cold["theory"] == ("pkg:b" if short else "pkg:a")


@pytest.mark.parametrize("claiming", [False, True])
async def test_a_build_left_for_its_last_host_waits_at_most_the_hold_and_counts_until_that_host_claims(
    http: httpx.AsyncClient, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, claiming: bool
) -> None:
    """Only ``b1`` is ready and host-2 ran ``b`` last: host-1, which ran it before, takes it once the hold ends,
    counted as host-2 having no claim under way unless one is (``claiming``: one woken that hasn't claimed yet);
    host-2's next claim counts the time since."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)  # only the hold's end ends the wait in time
    ran_on(coordinator, "b", "host-1", "host-2")
    if claiming:
        coordinator.claiming[("host-2", "host-2-w")] += 1
    await submit_as(http, "b1", "b")
    loop = asyncio.get_running_loop()
    started = loop.time()

    claimed = await coordinator.claim(["standard"], "host-1-w", 10, host_id="host-1")

    assert claimed is not None and claimed.theory == "pkg:b"
    assert coordinator_module.LOCALITY_HOLD_SECONDS <= loop.time() - started < 5
    assert counts(coordinator, "last_hold_expired", "last_not_waiting", "last_reclaims") == {
        "last_hold_expired": 1, "last_not_waiting": 0 if claiming else 1, "last_reclaims": 0
    }
    await submit_as(http, "a1", "a")

    assert await claim_on(http, "host-2") is not None
    assert coordinator.locality.last_reclaims == 1


async def test_the_time_until_the_last_host_claims_again_runs_from_the_end_of_the_hold(
    http: httpx.AsyncClient, coordinator: Coordinator
) -> None:
    """host-1 leaves ``b1`` to host-2, which ran ``b`` last, and takes it well after the hold ended: host-2's next
    claim counts the time from the hold's end, not from host-1's claim."""
    ran_on(coordinator, "b", "host-1", "host-2")
    await submit_as(http, "b1", "b")
    loop = asyncio.get_running_loop()
    assert await coordinator.claim(["standard"], "host-1-w", 0, host_id="host-1") is None
    ended = loop.time() + coordinator_module.LOCALITY_HOLD_SECONDS  # the hold began during that claim
    await asyncio.sleep(2 * coordinator_module.LOCALITY_HOLD_SECONDS)

    claimed = await coordinator.claim(["standard"], "host-1-w", 0, host_id="host-1")
    taken = loop.time()
    await submit_as(http, "a1", "a")

    assert claimed is not None and claimed.theory == "pkg:b"
    assert await claim_on(http, "host-2") is not None
    assert coordinator.locality.last_reclaims == 1
    assert coordinator.locality.last_reclaim_ms_total >= round((taken - ended) * 1000)


async def test_claims_count_whether_the_theory_s_last_host_was_known_and_kept(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    """``u`` never ran; ``b``'s last host, host-9 (rank 1), is above the line while host-0's workers can run the
    ready builds, so host-0 takes ``b2`` at once."""
    await run_on(http, cache, "host-9", "b0", "b", D1, rank=1)
    for worker in range(3):
        coordinator.report_worker("host-0", f"w{worker}", ["standard"])
    await submit_as(http, "u1", "u")
    await submit_as(http, "b1", "b")

    first = await claim_on(http, "host-0")
    second = await claim_on(http, "host-0")

    assert first is not None and second is not None
    assert counts(coordinator, "last_unknown", "last_above_line") == {"last_unknown": 2, "last_above_line": 1}


CLAIM_SEQUENCES = Path(__file__).with_name("claim_sequences.txt")


@pytest.mark.parametrize(
    ("locality", "uploads", "late"),
    [(True, None, False), (False, None, False), (True, "pending", False),
     (True, None, True), (True, "pending", True), (True, "finished", True)],
)
async def test_replayed_fleet_claims_land_each_repeat_check_on_its_theory_s_last_host(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch,
    locality: bool, uploads: str | None, late: bool,
) -> None:
    """Replay claim_sequences.txt against the fleet's own history: each check's build is made ready, the host that
    claimed it on the fleet claims first and, if that claim leaves it, the host its theory's latest finished check
    ran on claims next, every host kept and free; whichever took it, the theory ran where it ran on the fleet, which
    the coordinator learns once the check finished on the fleet. With locality, every check of a theory whose
    earlier check finished lands on that check's host; without, the fleet's own claimer takes each, so as many land
    there as on the fleet. With every failing check's upload pending (``uploads``) from the check's finish on the
    fleet, on its fleet host, the same claims land where they did, the builds left for an uploading last host held
    for its upload; the replay has no clock, so an upload stays pending until a later check of its theory finishes
    and replaces it, or ends as soon as it is registered (``finished``). With the fleet's claimer coming back once
    the usual hold has ended (``late``), before the last host does, it takes the builds left to the last host, but
    those held for a pending upload, and as many with uploads finished as with none."""
    coordinator.settings.locality = locality
    pending = uploads is not None
    monkeypatch.setattr(coordinator_module, "PUBLICATION_CAP_SECONDS", 3600.0)
    monkeypatch.setattr(coordinator_module, "LOCALITY_HOLD_SECONDS", 0.01)
    # Every host stays free and kept: on a slow runner, a host idle for TURNAROUND_SECONDS would leave the line.
    now = coordinator.clock()
    coordinator.clock = lambda: now
    checks = [line.split() for line in CLAIM_SEQUENCES.read_text().splitlines() if not line.startswith("#")]
    hosts = sorted({host for _, host, _, _ in checks})
    coordinator.settings.warm_workers = len(hosts)
    finished: dict[int, list[tuple[str, str, str]]] = {}
    for theory, host, outcome, done in checks:
        finished.setdefault(int(done), []).append((f"pkg:{theory}", host, outcome))
    last: dict[str, str] = {}
    repeats = on_last = 0
    for i, (theory, host, outcome, _) in enumerate(checks):
        for done_theory, done_host, done_outcome in finished.pop(i, []):
            coordinator._ran_on(done_host, done_theory)
            last[done_theory] = done_host
            if pending and done_outcome != "built":
                coordinator.last_host = dict(last)
                coordinator._register_publication(done_theory, done_host, token := uuid4())
                if uploads == "finished":
                    coordinator.published(token, True)
            elif pending:
                coordinator._end_publication(done_theory, "replaced")
        theory = f"pkg:{theory}"
        coordinator.last_host = dict(last)
        upload = coordinator.publications.get(theory)
        # Where master puts it with the same claims, but a build held for an upload, which stays with its host.
        if uploads == "pending" and upload is not None and last.get(theory) == upload[1]:
            expected = upload[1]
        else:
            expected = last.get(theory, host) if locality and not late else host
        await submit_as(http, f"c{i}", theory.removeprefix("pkg:"))
        claimed, by = None, ""
        for n, by in enumerate([host, host, last.get(theory, host)] if late else [host, last.get(theory, host)]):
            if late and n == 1:
                await asyncio.sleep(3 * coordinator_module.LOCALITY_HOLD_SECONDS)
            body = {"tier": "standard", "worker": f"{by}-w", "host": {"id": by, "rank": 0}}
            response = await post_claim(http, body)
            if response.status_code == 200:
                claimed = response.json()
                break
        assert claimed is not None and claimed["theory"] == theory and by == expected, (i, theory, host, by)
        if theory in last:
            repeats += 1
            on_last += by == last[theory]
        cache.keys.add(ac_key(f"c{i}"))
        failure = None if outcome == "built" else outcome
        # With uploads planted at the fleet's finishes, the replayed result changes no last host or upload.
        extra = {"checkpoint_saves": "false"} if pending else {}
        record = result(f"c{i}", "failed" if failure else "built", failure, **extra)
        held = {host: dict(keys) for host, keys in coordinator.host_keys.items()}
        assert (await complete(http, claimed["attempt_token"], record)).status_code == 200
        coordinator.host_keys = held  # its host holds the theory once the check finished on the fleet

    # The fleet's claimers: 260; with uploads pending, the 480 builds held for one stay with the uploading host.
    assert (repeats, on_last) == (821, 260 if not locality else 740 if late and uploads == "pending" else 260 if late
                                  else 821)
    assert counts(coordinator, "held_waits", "pending_registered", "pending_finished", "pending_replaced",
                  "pending_held") == {
        "held_waits": 561 if locality else 0,
        "pending_registered": 738 if pending else 0,
        "pending_finished": 738 if uploads == "finished" else 0,
        "pending_replaced": 707 if uploads == "pending" else 0,
        "pending_held": 480 if uploads == "pending" else 0,
    }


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


async def held_claim(coordinator: Coordinator, host: str = "host-3") -> "asyncio.Task[Any]":
    """A claim from ``host`` for 30 s, once it has been held longer than a hold without a pending publication."""
    claim = asyncio.create_task(coordinator.claim(["standard"], f"{host}-w", 30, host_id=host))
    await asyncio.sleep(2 * coordinator_module.LOCALITY_HOLD_SECONDS)
    assert not claim.done()
    return claim


PENDING = ["pending_registered", "pending_finished", "pending_failed", "pending_replaced", "pending_lost",
           "pending_quarantined", "pending_expired", "pending_held"]


def pending_counts(coordinator: Coordinator, **nonzero: int) -> dict[str, int]:
    return {name: nonzero.get(name.removeprefix("pending_"), 0) for name in PENDING}


@pytest.mark.parametrize("end", ["publisher", "finished", "failed", "expired", "memory_short"])
async def test_a_pending_dependency_heap_holds_sibling_builds_across_checkouts(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, end: str,
) -> None:
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    if end == "expired":
        monkeypatch.setattr(coordinator_module, "DEPS_PUBLICATION_CAP_SECONDS", 2.0)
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
            assert counts(coordinator, *PENDING) == pending_counts(coordinator, registered=1, held=1, **{end: 1})
    finally:
        foreign.cancel()
        await asyncio.gather(foreign, return_exceptions=True)


async def test_a_failure_with_changed_dependencies_keeps_the_old_keys_pending_heap(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator,
) -> None:
    await run_on(http, cache, "host-1", "a0", "a", D1, target=False)
    token = await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending_deps=True)
    await run_on(http, cache, "host-1", "a1", "a", D2, failure="toolchain")
    assert coordinator.publications[D1][:2] == (UUID(token), "host-1")
    assert D1 in coordinator.host_keys["host-1"]


@pytest.mark.parametrize("holder", ["equal", "better", "pending_prefix"])
async def test_a_dependency_publication_respects_the_theory_s_holder(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, holder: str,
) -> None:
    coordinator.settings.warm_workers = 2
    await run_on(http, cache, "host-2", "b0", "b", D1, failure="proof", pending=holder == "pending_prefix",
                 target=holder == "pending_prefix")
    await run_on(http, cache, "host-1", "a0", "a", D1, failure="proof", pending_deps=True)
    if holder == "equal":
        coordinator.last_host.pop("pkg:b")
        coordinator.host_keys["host-2"].pop("pkg:b")
    batch = await submit_as(http, "b1", "b")
    if holder == "pending_prefix":
        assert await claim_on(http, "host-3") is None
        assert coordinator.holds[(batch, "standard")].publication == "pkg:b"

    local = await claim_on(http, "host-2")
    assert local is not None and local["theory"] == "pkg:b"
    assert coordinator.publications[D1][1] == "host-1"


async def fail_together(
    http: httpx.AsyncClient, cache: FakeCache, runs: list[tuple[str, str, str | None, bool]]
) -> list[str]:
    """Claim a build of ``pkg:b`` for each of ``runs`` (host, name, checkout, pending), none left for another's host,
    then fail each with a prefix in turn, its upload pending if ``pending``. Their attempt tokens."""
    tokens = []
    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(coordinator_module, "LOCALITY_HOLD_SECONDS", 0)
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
    """``b`` failed on host-1, which answered before uploading the prefix it saved: a claim from cold host-3 leaves
    ``b1`` to host-1 past the usual hold, until host-1's worker reports the upload finished or failed, and then
    takes it at once. A repeated report ends nothing more."""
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
    assert counts(coordinator, *PENDING) == pending_counts(
        coordinator, registered=1, held=1, **{"finished" if ok else "failed": 1}
    )
    assert coordinator.locality.pending_held_ms_total >= 2000 * coordinator_module.LOCALITY_HOLD_SECONDS


async def test_a_build_left_for_a_host_uploading_its_theory_s_state_is_held_at_most_the_cap(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """host-1's worker never reports the upload's end, and host-1 claims nothing meanwhile: host-3 takes ``b1`` once
    PUBLICATION_CAP_SECONDS passed, and no later."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    monkeypatch.setattr(coordinator_module, "PUBLICATION_CAP_SECONDS", 2.0)
    await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=True)
    deadline = coordinator.publications["pkg:b"][2]
    await submit_as(http, "b1", "b")
    loop = asyncio.get_running_loop()

    claimed = await coordinator.claim(["standard"], "host-3-w", 30, host_id="host-3")

    assert claimed is not None and claimed.theory == "pkg:b"
    assert deadline <= loop.time() < deadline + 1
    assert counts(coordinator, *PENDING) == pending_counts(coordinator, registered=1, expired=1, held=1)


async def test_a_build_held_for_a_busy_uploading_host_is_released_when_the_upload_ends(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """host-1's one worker failed ``b0`` with its upload pending and has since leased ``a1``, so host-1 has no free
    slot: host-3's claim leaves ``b1`` to it until the upload ends, and then takes it at once."""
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
    assert counts(coordinator, *PENDING) == pending_counts(coordinator, registered=1, finished=1, held=1)


@pytest.mark.parametrize("failing", ["_lock_unleased", "_lease"])
async def test_a_hold_put_back_after_its_upload_ended_is_over(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch,
    failing: str,
) -> None:
    """``b1`` is held for host-1's upload; host-1's claim takes the hold, the upload ends while the claim locks or
    leases ``b1``, and the claim fails: the hold put back is over, so host-3 takes ``b1`` at once."""
    token = await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=True)
    held = await submit_as(http, "b1", "b")
    coordinator.settings.claim_ranking_seconds = 3600
    assert await claim_on(http, "host-3") is None
    assert (held, "standard") in coordinator.publication_holds

    async def end_then_fail(*_: object, **__: object) -> None:
        coordinator.published(UUID(token), True)
        raise RuntimeError("database gone")

    with monkeypatch.context() as patch:
        patch.setattr(coordinator, failing, end_then_fail)
        with pytest.raises(RuntimeError):
            await coordinator.claim(["standard"], "host-1-w", 0, host_id="host-1")

    claimed = await claim_on(http, "host-3")
    assert claimed is not None and claimed["theory"] == "pkg:b"


async def test_a_hold_put_back_by_a_claim_that_failed_while_its_theory_s_upload_became_pending_lasts_until_it_ends(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """host-3's claim leaves ``b1`` to host-1, which runs ``b0`` of ``b``, and waits; host-1's claim takes the hold,
    ``b0`` fails with its upload pending while the claim locks ``b1``, and the claim fails: host-3's claim, still
    waiting, finds the hold put back and holds ``b1`` until the upload ends."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    ran_on(coordinator, "b", "host-1")
    await submit_as(http, "b0", "b")
    running = await claim_on(http, "host-1")
    assert running is not None
    await submit_as(http, "b1", "b")
    claim = asyncio.create_task(coordinator.claim(["standard"], "host-3-w", 30, host_id="host-3"))
    await asyncio.sleep(coordinator_module.LOCALITY_HOLD_SECONDS / 5)

    async def pend_then_fail(*_: object, **__: object) -> None:
        cache.keys.add(ac_key("b0"))
        record = result("b0", "failed", "proof", deps_key=D1, publication="pending")
        assert (await complete(http, running["attempt_token"], record)).status_code == 200
        raise RuntimeError("database gone")

    with monkeypatch.context() as patch:
        patch.setattr(coordinator, "_lock_unleased", pend_then_fail)
        with pytest.raises(RuntimeError):
            await coordinator.claim(["standard"], "host-1-w", 0, host_id="host-1")
    await asyncio.sleep(2 * coordinator_module.LOCALITY_HOLD_SECONDS)
    assert not claim.done()

    await published(http, running["attempt_token"])
    claimed = await claim

    assert claimed is not None and claimed.theory == "pkg:b"
    assert counts(coordinator, *PENDING) == pending_counts(coordinator, registered=1, finished=1, held=1)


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
    coordinator.host_keys.setdefault("host-2", {})["pkg:b"] = None
    coordinator.host_keys["host-2"][D1] = None
    held = await submit_as(http, "b1", "b")
    assert await coordinator.claim(["standard"], "host-3-w", 0, host_id="host-3") is None
    start = coordinator.holds[(held, "standard")][0]
    coordinator.host_workers.pop("host-1")
    loop = asyncio.get_running_loop()

    claimed = await coordinator.claim(["standard"], "host-3-w", 30, host_id="host-3")

    assert claimed is not None and claimed.theory == "pkg:b"
    assert loop.time() < start + 2
    assert counts(coordinator, "pending_held") == {"pending_held": 1}


async def test_a_claim_that_an_upload_s_end_overtakes_takes_the_build_without_waiting_out_the_hold(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """host-3's claim leaves ``b1`` for host-1's upload, which ends before the claim waits: the claim takes ``b1``
    at once rather than wait for the hold's end it reckoned."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    token = await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=True)
    held = await submit_as(http, "b1", "b")

    async def upload_ends_once_held() -> bool:
        if (held, "standard") in coordinator.publication_holds:
            coordinator.published(UUID(token), True)
        return False

    claimed = await asyncio.wait_for(
        coordinator.claim(["standard"], "host-3-w", 30, upload_ends_once_held, host_id="host-3"), 2
    )

    assert claimed is not None and claimed.theory == "pkg:b"


async def test_a_claim_under_way_when_its_theory_s_upload_becomes_pending_holds_the_build_until_it_ends(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """host-3's claim leaves ``b1`` to host-1, which runs ``b0`` of ``b``, for the usual hold; ``b0`` fails with its
    upload pending before the claim waits: the claim holds ``b1`` until the upload ends, not the usual hold."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    ran_on(coordinator, "b", "host-1")
    await submit_as(http, "b0", "b")
    running = await claim_on(http, "host-1")
    assert running is not None
    held = await submit_as(http, "b1", "b")
    pended = False

    async def upload_pends_once_held() -> bool:
        nonlocal pended
        if not pended and (held, "standard") in coordinator.holds:
            pended = True
            cache.keys.add(ac_key("b0"))
            record = result("b0", "failed", "proof", deps_key=D1, publication="pending")
            assert (await complete(http, running["attempt_token"], record)).status_code == 200
        return False

    claim = asyncio.create_task(
        coordinator.claim(["standard"], "host-3-w", 30, upload_pends_once_held, host_id="host-3")
    )
    await asyncio.sleep(2 * coordinator_module.LOCALITY_HOLD_SECONDS)
    assert pended and not claim.done()

    await published(http, running["attempt_token"])
    claimed = await claim

    assert claimed is not None and claimed.theory == "pkg:b"


async def test_a_hold_live_when_its_theory_s_upload_becomes_pending_holds_a_claim_coming_after_its_usual_end(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    """host-3's claim leaves ``b1`` to host-1, which runs ``b0`` of ``b``, and takes nothing else; ``b0`` fails with
    its upload pending during the usual hold: host-3's next claim, after the usual hold's end, finds ``b1`` held
    until the upload ends."""
    ran_on(coordinator, "b", "host-1")
    await submit_as(http, "b0", "b")
    running = await claim_on(http, "host-1")
    assert running is not None
    await submit_as(http, "b1", "b")
    assert await coordinator.claim(["standard"], "host-3-w", 0, host_id="host-3") is None
    cache.keys.add(ac_key("b0"))
    record = result("b0", "failed", "proof", deps_key=D1, publication="pending")
    assert (await complete(http, running["attempt_token"], record)).status_code == 200
    await asyncio.sleep(2 * coordinator_module.LOCALITY_HOLD_SECONDS)

    left = await coordinator.claim(["standard"], "host-3-w", 0, host_id="host-3")
    await published(http, running["attempt_token"])
    claimed = await coordinator.claim(["standard"], "host-3-w", 0, host_id="host-3")

    assert left is None
    assert claimed is not None and claimed.theory == "pkg:b"


async def test_a_hold_that_ended_is_not_held_again_for_an_upload_registered_after(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    """host-3's claim leaves ``b1`` to host-1, which runs ``b0`` of ``b``, for the usual hold; once it has ended,
    ``b0`` fails with its upload pending: host-3's next claim takes ``b1``."""
    ran_on(coordinator, "b", "host-1")
    await submit_as(http, "b0", "b")
    running = await claim_on(http, "host-1")
    assert running is not None
    await submit_as(http, "b1", "b")
    assert await coordinator.claim(["standard"], "host-3-w", 0, host_id="host-3") is None
    await asyncio.sleep(2 * coordinator_module.LOCALITY_HOLD_SECONDS)
    cache.keys.add(ac_key("b0"))
    record = result("b0", "failed", "proof", deps_key=D1, publication="pending")
    assert (await complete(http, running["attempt_token"], record)).status_code == 200

    claimed = await coordinator.claim(["standard"], "host-3-w", 0, host_id="host-3")

    assert claimed is not None and claimed.theory == "pkg:b"


async def test_the_uploading_host_takes_a_build_of_its_theory_at_once(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=True)
    await submit_as(http, "b1", "b")

    claimed = await claim_on(http, "host-1")

    assert claimed is not None and claimed["theory"] == "pkg:b" and claimed["last_host"]
    assert counts(coordinator, "pending_hit", "pending_held", "held_waits") == {
        "pending_hit": 1, "pending_held": 0, "held_waits": 0
    }


@pytest.mark.parametrize("end", ["lost", "quarantined"])
@pytest.mark.parametrize("deps", [False, True])
async def test_a_pending_publication_ends_when_its_host_goes_quiet_or_is_quarantined(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, end: str,
    deps: bool,
) -> None:
    """While host-3's claim waits on ``b1``, held for host-1's upload, host-1's workers go quiet (lost) or it reports
    a full disk (quarantined): the hold ends and host-3 takes ``b1`` at once."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=not deps, pending_deps=deps)
    await submit_as(http, "b1", "b")
    claim = await held_claim(coordinator)
    loop = asyncio.get_running_loop()
    ended = loop.time()

    if end == "lost":
        coordinator.host_workers.pop("host-1")
        coordinator._forget_silent_hosts(coordinator.clock())
    else:
        coordinator.report_host(HostReport(id="host-1", disk_free=0, memory_short=False))
    claimed = await claim

    assert claimed is not None and claimed.theory == "pkg:b"
    assert loop.time() - ended < 1
    assert counts(coordinator, *PENDING) == pending_counts(coordinator, registered=1, held=1, **{end: 1})


@pytest.mark.parametrize("deps", [False, True])
async def test_a_pending_publication_ends_when_its_host_fails_the_theory_for_its_own_reasons(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator,
    deps: bool,
) -> None:
    await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=not deps, pending_deps=deps)

    await run_on(http, cache, "host-1", "b1", "b", D1, failure="internal")

    assert coordinator.publications == {} and coordinator.last_host == {}
    assert counts(coordinator, *PENDING) == pending_counts(coordinator, registered=1, lost=1)


async def test_a_build_held_for_an_uploading_host_is_released_when_the_host_reports_itself_short_of_memory(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """host-3's claim leaves ``b1`` to host-1, uploading ``b``'s state, until host-1 reports itself short of memory,
    its workers waiting before they claim: then host-3 takes it at once."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)  # only the hold's end ends the wait in time
    await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=True)
    await submit_as(http, "b1", "b")
    claim = await held_claim(coordinator)
    loop = asyncio.get_running_loop()
    ended = loop.time()

    coordinator.report_host(HostReport(id="host-1", memory_short=True, leases=0))
    claimed = await claim

    assert claimed is not None and claimed.theory == "pkg:b"
    assert loop.time() - ended < 1


async def test_a_build_is_not_held_for_the_upload_of_a_host_short_of_memory(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """host-1, ``b``'s last host, is uploading its state and still runs ``a0``, so stays below the scale-in line, but
    reports itself short of memory, and host-2 ran ``b`` before: host-3's claim leaves ``b2`` to host-2 for the usual
    hold only, not until host-1's upload ends."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(coordinator_module, "LOCALITY_HOLD_SECONDS", 0)
        await run_on(http, cache, "host-2", "b0", "b", D1, failure="proof")
        await run_on(http, cache, "host-1", "b1", "b", D1, failure="proof", pending=True)
        await submit_as(http, "a0", "a")
        running = await claim_on(http, "host-1")
        assert running is not None and running["theory"] == "pkg:a"
    coordinator.report_host(HostReport(id="host-1", memory_short=True, leases=1))
    assert "host-1" in coordinator._kept_hosts()
    await submit_as(http, "b2", "b")
    loop = asyncio.get_running_loop()
    started = loop.time()

    claimed = await coordinator.claim(["standard"], "host-3-w", 30, host_id="host-3")

    assert claimed is not None and claimed.theory == "pkg:b"
    assert loop.time() - started < coordinator_module.LOCALITY_HOLD_SECONDS + 1
    assert coordinator.publications["pkg:b"][1] == "host-1"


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

    assert coordinator.publications == {} and coordinator.last_host == {"pkg:b": "host-1"}
    assert counts(coordinator, *PENDING) == pending_counts(coordinator, registered=1, quarantined=1)


async def test_a_restarted_coordinator_holds_nothing_for_an_upload_begun_before(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator
) -> None:
    token = await run_on(http, cache, "host-1", "b0", "b", D1, failure="proof", pending=True)

    restarted = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    restarted.published(UUID(token), True)

    assert restarted.publications == {} and restarted.last_host == {}
    assert restarted.locality.pending_finished == 0


async def test_a_newer_attempt_s_pending_publication_replaces_the_older_one_s(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """``b`` failed on host-1 (attempt A), then on host-2 (attempt B), both answering before their uploads: A's late
    report ends nothing, and a build of ``b`` stays held for host-2 until B's does."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    coordinator.settings.warm_workers = 3
    first, second = await fail_together(http, cache, [("host-1", "b0", None, True), ("host-2", "b1", None, True)])
    await published(http, first)
    await submit_as(http, "b2", "b")
    claim = await held_claim(coordinator)

    await published(http, second)
    claimed = await claim

    assert claimed is not None and claimed.theory == "pkg:b"
    assert counts(coordinator, *PENDING) == pending_counts(
        coordinator, registered=2, replaced=1, finished=1, held=1
    )


async def test_a_newer_saving_build_without_a_pending_upload_ends_the_hold_for_the_older_one(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """host-2 saved newer checkpoints of ``b``, uploaded before its result: a build of ``b`` from host-3 is left to
    host-2 for the usual hold only."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    await fail_together(http, cache, [("host-1", "b0", None, True), ("host-2", "b1", None, False)])
    await submit_as(http, "b2", "b")
    loop = asyncio.get_running_loop()
    started = loop.time()

    claimed = await coordinator.claim(["standard"], "host-3-w", 30, host_id="host-3")

    assert claimed is not None and claimed.theory == "pkg:b"
    assert loop.time() - started < 2
    assert counts(coordinator, *PENDING) == pending_counts(coordinator, registered=1, replaced=1)


async def test_a_build_already_held_when_its_theory_s_upload_becomes_pending_stays_held_until_it_ends(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """host-1 runs ``b0`` of ``b``, which it ran before, while host-3's claim leaves ``b1`` to it for the usual hold;
    ``b0`` fails with its upload pending: ``b1`` stays held for host-1 until that upload ends."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    ran_on(coordinator, "b", "host-1")
    await submit_as(http, "b0", "b")
    running = await claim_on(http, "host-1")
    assert running is not None
    await submit_as(http, "b1", "b")
    claim = asyncio.create_task(coordinator.claim(["standard"], "host-3-w", 30, host_id="host-3"))
    await asyncio.sleep(coordinator_module.LOCALITY_HOLD_SECONDS / 5)
    cache.keys.add(ac_key("b0"))
    record = result("b0", "failed", "proof", deps_key=D1, publication="pending")
    assert (await complete(http, running["attempt_token"], record)).status_code == 200
    await asyncio.sleep(2 * coordinator_module.LOCALITY_HOLD_SECONDS)
    assert not claim.done()

    await published(http, running["attempt_token"])
    claimed = await claim

    assert claimed is not None and claimed.theory == "pkg:b"
    assert counts(coordinator, *PENDING) == pending_counts(coordinator, registered=1, finished=1, held=1)


async def test_a_build_of_another_checkout_is_not_held_for_an_upload_of_the_theory(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Checkout A's check of ``b`` failed on host-1 with its upload pending; checkout B's last check of ``b`` ran on
    host-2. B's next check is left to host-2, not host-1, and host-2 takes it at once."""
    monkeypatch.setattr(coordinator_module, "CLAIM_RECHECK_SECONDS", 60)
    coordinator.settings.warm_workers = 3
    a, b = "a" * 64, "b" * 64
    await fail_together(http, cache, [("host-1", "b0", a, True), ("host-2", "b1", b, False)])
    await submit_as(http, "b2", "b", checkout=b)
    loop = asyncio.get_running_loop()
    started = loop.time()

    left = await coordinator.claim(["standard"], "host-1-w", 0, host_id="host-1")
    claimed = await coordinator.claim(["standard"], "host-2-w", 30, host_id="host-2")

    assert left is None
    assert claimed is not None and (claimed.theory, claimed.checkout, claimed.last_host) == ("pkg:b", b, True)
    assert loop.time() - started < 1
    assert counts(coordinator, *PENDING) == pending_counts(coordinator, registered=1)
