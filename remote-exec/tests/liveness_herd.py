"""The HTTP workload and assertions shared by both coordinator processes."""

import asyncio
import time
from collections import defaultdict
from dataclasses import dataclass
from typing import Protocol

import httpx

from helpers import (
    CLIENT,
    WORKER,
    ac_key,
    batch_text,
    complete,
    input_key,
    post_claim,
    result,
    submit,
    submit_as,
    submit_text,
)
from remote_exec.app import ReportRequest


CHECK_HOSTS = 20
CHECKS_PER_HOST = 8
IDLE_ORDINARY_WORKERS = 96
CHECK_RECHECK_SECONDS = 0.5


@dataclass(frozen=True)
class CheckLoad:
    waiters: int
    ordinary_waiters: int
    checkouts: int
    held: bool


class HerdControl(Protocol):
    async def publish(self, key: str) -> None: ...
    async def arm(self) -> None: ...
    async def held_check(self) -> bool: ...
    async def wait_at_base(self) -> None: ...
    async def wakes_at_base(self) -> int: ...
    async def report_at_base(self, body: ReportRequest) -> int: ...
    async def check_load(self) -> CheckLoad: ...
    async def release_room(self) -> int: ...
    async def stable_checks(self) -> None: ...


def host_report(host: str) -> dict:
    return {"id": host, "mem_available": 18 << 30, "memory_short": False, "disk_free": 100 << 30}


async def check_worker_herd(http: httpx.AsyncClient, control: HerdControl) -> str:
    """Keep parked checkers across shared ranking rechecks and ordinary releases."""
    for host in ("foreign-saver", "checks-0"):
        await submit_as(http, f"seed-{host}", f"repeat-{host}")
        source = await post_claim(http, {"tier": "standard", "worker": f"seeder-{host}", "host": host_report(host)})
        assert source.status_code == 200, source.text
        claimed = source.json()
        assert claimed["theory"] == f"pkg:repeat-{host}", source.text
        response = await complete(
            http,
            claimed["attempt_token"],
            result(
                f"seed-{host}",
                "failed",
                "proof",
                publication="pending",
            ),
        )
        assert response.status_code == 200, response.text
        response = await http.post(
            "/v1/work/report",
            headers=WORKER,
            json={
                "tier": "standard",
                "worker": f"seeder-{host}",
                "idle": True,
                "host": host_report(host),
            },
        )
        assert response.status_code == 204, response.text
    response = await http.post(
        "/v1/work/report",
        headers=WORKER,
        json={
            "tier": "standard",
            "worker": "foreign-check",
            "kind": "check",
            "host_workers": 32,
            "host": host_report("foreign-saver"),
        },
    )
    assert response.status_code == 204, response.text
    await submit_as(http, "foreign-repeat", "repeat-foreign-saver")

    await submit(http, ["held-high"], probe="false")
    response = await post_claim(
        http,
        {
            "tier": "high",
            "worker": "high-saver",
            "host": host_report("foreign-saver"),
        },
    )
    assert response.status_code == 200 and response.json()["theory"] == "pkg:held-high", response.text
    response = await complete(
        http,
        response.json()["attempt_token"],
        result(
            "held-high",
            "failed",
            "proof",
            publication="pending",
            publication_scope="deps",
            deps_key="a" * 64,
        ),
    )
    assert response.status_code == 200, response.text
    response = await http.post(
        "/v1/work/report",
        headers=WORKER,
        json={
            "tier": "high",
            "worker": "high-saver",
            "idle": True,
            "host": host_report("foreign-saver"),
        },
    )
    assert response.status_code == 204, response.text

    producer = host_report("checks-0")
    response = await http.post(
        "/v1/work/report",
        headers=WORKER,
        json={
            "tier": "standard",
            "worker": "check-0-0",
            "kind": "check",
            "host_workers": 1,
            "host": producer,
        },
    )
    assert response.status_code == 204, response.text
    await submit(http, ["room-release"], probe="false")
    response = await post_claim(http, {"tier": "standard", "worker": "ordinary", "host": producer})
    assert response.status_code == 200 and response.json()["theory"] == "pkg:room-release", response.text
    await control.publish(ac_key("room-release"))
    response = await complete(http, response.json()["attempt_token"], result("room-release", "built"))
    assert response.status_code == 200, response.text
    room_release_polls = await control.release_room()

    # Keep burst hosts on the packing line while the high builds wait for their saver's upload.
    high_builds = {f"held-{i}": "held-high" for i in range(IDLE_ORDINARY_WORKERS + 4)}
    await submit_text(http, batch_text(list(high_builds), theories=high_builds), params={"probe": "false"})
    assert (await http.get("/v1/queue", headers=CLIENT)).status_code == 200

    async def check_worker(host: int, slot: int) -> httpx.Response:
        response = await post_claim(
            http,
            {
                "tier": "high",
                "also_claim": ["standard"],
                "kind": "check",
                "wait_s": 20,
                "worker": f"check-{host}-{slot}",
                "host": host_report(f"checks-{host}"),
                "host_workers": 1 if host == 0 else 32,
            },
            timeout=25,
        )
        assert response.status_code == 200, response.text
        return response

    async def idle_ordinary(index: int) -> None:
        response = await post_claim(
            http,
            {
                "tier": "high",
                "worker": f"idle-ordinary-{index}",
                "wait_s": 20,
                "ahead": bool(index % 2),
                "host": host_report(f"checks-{index % CHECK_HOSTS}"),
            },
            timeout=25,
        )
        assert response.status_code == 204, response.text

    async with asyncio.TaskGroup() as group:
        before = await control.check_load()
        workers = [
            group.create_task(check_worker(host, slot))
            for host in range(CHECK_HOSTS)
            for slot in range(CHECKS_PER_HOST)
        ]
        ordinary = [group.create_task(idle_ordinary(index)) for index in range(IDLE_ORDINARY_WORKERS)]
        async with asyncio.timeout(10):
            while (parked := await control.check_load()).waiters != len(workers) or parked.ordinary_waiters != len(
                ordinary
            ):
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
                response = await post_claim(
                    http,
                    {
                        "tier": "standard",
                        "worker": "ordinary",
                        "wait_s": 1,
                        "host": producer,
                    },
                )
                claim_max = max(claim_max, time.monotonic() - at)
                assert response.status_code == 200 and response.json()["theory"] == f"pkg:{name}", response.text
                await control.publish(ac_key(name))
                at = time.monotonic()
                response = await complete(http, response.json()["attempt_token"], result(name, "built"))
                complete_max = max(complete_max, time.monotonic() - at)
                assert response.status_code == 200, response.text
                response = await http.post(
                    "/v1/work/report",
                    headers=WORKER,
                    json={
                        "tier": "standard",
                        "worker": "ordinary",
                        "idle": True,
                        "host": producer,
                    },
                )
                assert response.status_code == 204, response.text
                at = time.monotonic()
                response = await http.get("/v1/queue", headers=CLIENT)
                queue_max = max(queue_max, time.monotonic() - at)
                assert response.status_code == 200, response.text
                await asyncio.sleep(CHECK_RECHECK_SECONDS / 5)
            assert time.monotonic() - started > 2 * CHECK_RECHECK_SECONDS
            loaded = await control.check_load()
            assert loaded.held
            initial_checkouts = parked.checkouts - before.checkouts
            load_checkouts = loaded.checkouts - parked.checkouts
            print(
                f"mixed claims: initial checkouts={initial_checkouts}, under load={load_checkouts}, "
                f"claim={claim_max:.3f}s, complete={complete_max:.3f}s, queue={queue_max:.3f}s max, "
                f"unrelated polls across room release={room_release_polls}",
                flush=True,
            )
            assert load_checkouts < 250
            assert initial_checkouts < 100
            assert claim_max < 2, f"working claim took {claim_max:.3f}s"
            assert max(complete_max, queue_max) < 2, f"complete={complete_max:.3f}s queue={queue_max:.3f}s"
            assert room_release_polls == 1
            await control.stable_checks()
            target = await submit_as(http, "local-repeat", "repeat-checks-0")
            done, _ = await asyncio.wait(workers, return_when=asyncio.FIRST_COMPLETED, timeout=2)
            assert len(done) == 1 and done <= set(workers[:CHECKS_PER_HOST])
            (winner,) = done
            leased = winner.result().json()
            assert leased["batch_id"] == str(target) and leased["last_host"]
        for task in [*workers, *ordinary]:
            task.cancel()
    position = workers.index(winner)
    return f"check-{position // CHECKS_PER_HOST}-{position % CHECKS_PER_HOST}"


async def herd(http: httpx.AsyncClient, control: HerdControl) -> None:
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
    response = await http.post(
        f"/v1/work/{seed_token}/complete",
        headers=WORKER,
        content=result("seed", "failed", "proof", publication="pending"),
    )
    assert response.status_code == 200
    await submit(http, ["held"], probe="false")
    response = await post_claim(http, {"tier": "standard", "worker": "held-probe", "host": cap})
    assert response.status_code == 200 and response.json()["theory"] == "pkg:held", response.text
    held = response.json()["attempt_token"]
    for host in (cap, saver):
        registration = {
            "tier": "standard",
            "worker": f"check-{host['id']}",
            "kind": "check",
            "host_workers": 1 if host is cap else 16,
            "host": {"id": host["id"]},
        }
        assert (await http.post("/v1/work/report", json=registration, headers=WORKER)).status_code == 204

    async def worker(index: int) -> None:
        nonlocal completed, ahead_claims
        while True:
            identity = {"host": cap, "also_claim": ["high"]} if index >= 392 else {}
            response = await post_claim(
                http,
                {
                    "tier": "standard",
                    "worker": f"load-{index}",
                    "wait_s": 20,
                    "ahead": bool(index % 2),
                    **identity,
                },
                timeout=25,
            )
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
                await control.publish(ac_key(name))
                record = result(name, "built")
            response = await http.post(f"/v1/work/{claim['attempt_token']}/complete", headers=WORKER, content=record)
            assert response.status_code == 200, f"complete: {response.status_code} {response.text}"
            if "status=built" in record:
                completed += 1
                published[input_key(name)].set()

    full_host = {
        "id": "full-host",
        "cpu_idle_pct": 90.0,
        "mem_total": 64 << 30,
        "mem_available": 60 << 30,
        "budget": 52 << 30,
        "reserved": 0,
        "leases": 0,
        "memory_short": False,
        "rank": 0,
        "disk_free": 1 << 30,
        "disk_total": 200 << 30,
    }  # as 0.14.57's workers still send it

    async def quarantined(index: int) -> None:
        """A worker on a host reporting too little disk: it waits apart from the herd and gets nothing."""
        while True:
            response = await post_claim(
                http,
                {
                    "tier": "standard",
                    "worker": f"full-{index}",
                    "wait_s": 20,
                    "host": full_host,
                },
                timeout=25,
            )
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
            await control.arm()
            probes_before = probe_count
            recheck = await submit_as(http, "recheck", "repeat")
            assert await control.held_check()
            batches = [str(recheck)]
            for i in range(40):
                root, child, retry = f"root-{i % 4}", f"child-{i}", f"retry-{i}"
                batches.append(
                    await submit(
                        http, [root, child, retry], [(child, root)], **({"speculative_loading": "2"} if i % 2 else {})
                    )
                )
            submitted.set()
            assert (
                await http.post(f"/v1/work/{seed_token}/published", json={"ok": True}, headers=WORKER)
            ).status_code == 204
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
            await control.wait_at_base()
            await control.publish(ac_key("held"))
            at = time.monotonic()
            response = await http.post(
                f"/v1/work/{held}/complete", headers=WORKER, content=result("held", "built"), timeout=2
            )
            assert response.status_code == 200, response.text
            assert time.monotonic() - at < 2, "held-lease completion stalled"
            assert not at_base_claimed.is_set()
            assert await control.wakes_at_base() == 0
            assert await control.report_at_base(ReportRequest(tier="standard", worker="held-probe", host=cap)) >= 1
            await at_base_claimed.wait()
        for task in workers:
            task.cancel()
    print(
        f"load passed: completed={completed}, ahead={ahead_claims}, retries={len(retried)}, "
        f"probes={probe_count}, heartbeats_after_complete={heartbeat_after_complete}, "
        f"max_probe_s={probe_max:.3f}, elapsed_s={time.monotonic() - started:.3f}",
        flush=True,
    )
