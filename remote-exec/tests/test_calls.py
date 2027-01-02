"""Call delivery and lease recovery through the coordinator protocol."""

import argparse
import asyncio
import fcntl
import http.client
import json
import os
import socket
import subprocess
import sys
import threading
import time
from base64 import b64decode, b64encode
from collections.abc import AsyncIterator
from contextlib import ExitStack, aclosing, asynccontextmanager
from dataclasses import asdict, replace
from datetime import UTC, datetime, timedelta
from hashlib import sha256
from pathlib import Path
from uuid import UUID, uuid4

import asyncpg
import httpx
import pytest
import pytest_asyncio
import sqlalchemy as sa
from sqlalchemy.ext.asyncio import AsyncConnection
from helpers import (
    CLIENT,
    CLIENT_TOKEN,
    WORKER,
    WORKER_TOKEN,
    FakeCache,
    Point,
    Settled,
    ac_key,
    batch,
    batch_text,
    blocked_by,
    claim,
    complete,
    complete_built,
    input_key,
    make_host_report,
    notify_backend,
    result,
    save_point,
    spec,
    start_call,
    submit,
    submit_text,
    wait_for_backend,
    wait_until,
)

from remote_exec.app import create_app
from remote_exec.call_work import CALL_DETAIL_LIMIT, CallClaim, FrameKind, JsonValue
from remote_exec.coordinator import Coordinator, call_notifications, call_queries, records
from remote_exec.coordinator.call_notifications import ReadyCall
from remote_exec.formats import WorkerKind
from remote_exec.worker.call_pins import CallPins
from remote_exec.worker import calls, telemetry
from remote_exec.worker.calls import run_call
from remote_exec.worker.client import Coordinator as WorkerCoordinator
from remote_exec.worker.preparation import PreparationQueue
from remote_exec.worker.protection import Protection
from remote_exec.worker.releases import Releases
from remote_exec.worker.runner import Reaper
from remote_exec.worker.telemetry import HostTelemetry, Phases
from worker_server import Server


CALL_DRIVER_VERSION = "0.15.76"


def test_a_call_is_answered_with_the_admission_lock_free(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    meminfo = tmp_path / "meminfo"
    meminfo.write_text("MemTotal: 65536000 kB\nMemAvailable: 16777216 kB\n")
    monkeypatch.setenv("HOLBUILD_TEST_MEMINFO", str(meminfo))
    monkeypatch.setattr(telemetry.PendingStart, "_until_lease", lambda *_: None)
    answers: list[bool] = []

    def answer(_bridge: object, accepted: bool = True) -> None:
        # The driver takes the lock next, and waits a poll if it cannot.
        with (tmp_path / "lock").open() as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        answers.append(accepted)

    monkeypatch.setattr(calls._Bridge, "answer", answer)
    with socket.socket() as connection, subprocess.Popen(["true"]) as driver:
        admission = calls._admit(calls._Bridge(connection, lambda: True), str(tmp_path), driver, None)
    assert admission is not None and answers == [True]
    assert admission.try_release()


@pytest_asyncio.fixture
async def point(http, cache) -> Point:
    return await save_point(http, cache, "point")


@pytest_asyncio.fixture
async def replica(coordinator: Coordinator) -> AsyncIterator[httpx.AsyncClient]:
    env = {
        **os.environ,
        "REMOTE_EXEC_DATABASE_URL": coordinator.engine.url.render_as_string(hide_password=False),
        "REMOTE_EXEC_CLIENT_TOKEN": CLIENT_TOKEN,
        "REMOTE_EXEC_WORKER_TOKEN": WORKER_TOKEN,
        "REMOTE_EXEC_CACHE_URL": "http://127.0.0.1:1",
        "REMOTE_EXEC_EVENTS_FALLBACK_SECONDS": "60",
    }
    with socket.create_server(("127.0.0.1", 0)) as listener:
        address = f"http://127.0.0.1:{listener.getsockname()[1]}"
        process = await asyncio.create_subprocess_exec(
            sys.executable,
            "-m",
            "uvicorn",
            "--factory",
            "remote_exec.app:app",
            "--fd",
            str(listener.fileno()),
            "--timeout-graceful-shutdown",
            "1",
            pass_fds=(listener.fileno(),),
            stderr=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.DEVNULL,
            env=env,
        )
        try:
            async with asyncio.timeout(5):
                assert process.stderr is not None
                while line := await process.stderr.readline():
                    if b"Uvicorn running on" in line:
                        break
                assert line, "replica exited before startup"
            async with httpx.AsyncClient(base_url=address, trust_env=False, timeout=5) as client:
                yield client
        finally:
            if process.returncode is None:
                process.terminate()
            async with asyncio.timeout(5):
                await process.communicate()


async def call_claim(
    http: httpx.AsyncClient,
    host: str = "saver",
    *,
    kind: str = "ordinary",
    memory_short: bool = False,
    tier: str = "standard",
    worker: str | None = None,
    accept_edits: bool = False,
    accept_goal_differences: bool = False,
    via_work: bool = False,
    rank: int = 0,
    wait_s: float = 0,
    host_workers: int = 32,
) -> httpx.Response:
    return await http.post(
        "/v1/work/claim" if via_work else "/v1/call-work/claim",
        json={
            "tier": tier,
            "also_claim": ["standard"] if tier != "standard" else [],
            "worker": worker or f"{host}-{uuid4().hex[:8]}",
            "host": asdict(make_host_report(host, memory_short=memory_short, rank=rank)),
            "kind": kind,
            "accept_calls": True,
            "accept_edits": accept_edits,
            **({"accept_goal_differences": True} if accept_goal_differences else {}),
            "host_workers": host_workers if kind == "check" else None,
            "wait_s": wait_s,
        },
        headers=WORKER,
    )


@pytest.mark.parametrize("superseder", ["edit", "build", "ahead", "peer"])
async def test_ready_scan_point_can_run_before_its_edit_verdict(
    http,
    cache,
    replica,
    coordinator: Coordinator,
    proof_call_driver,
    server,
    tmp_path: Path,
    superseder: str,
) -> None:
    checkout = spec("checkout")
    record = spec("record")
    seed = await save_point(http, cache, "seed", checkout=checkout)

    async def edit(name: str, action: str, attempt: str) -> Point:
        source = name.encode()
        file = sha256(source).hexdigest()
        call_id = await start_call(
            http,
            f"holbuild-edit-check-v1\ninvocation={uuid4()}\ntheory=pkg:seed\n"
            f"action={action}\nattempt={attempt}\ncheckout={checkout}\n"
            f"record={record}\nfile={file}\nsource={source.hex()}\nprepare=false\nscan_failures=5\n",
        )
        response = await call_claim(http, accept_edits=True)
        assert response.status_code == 200, response.text
        assert response.json()["call_id"] == call_id
        point = Point(call_id, response.json()["attempt_token"], name, file=file)
        await frame(point, 0, "edit-build", {"input_key": input_key(name), "spec_sha256": spec(name)})
        return point

    async def frame(point: Point, seq: int, kind: FrameKind, content: JsonValue) -> None:
        response = await http.post(
            f"{attempt_path(point.batch, point.attempt)}/frames/{seq}",
            headers=WORKER,
            json={"kind": kind, "content": b64encode(json.dumps(content).encode()).decode()},
        )
        response.raise_for_status()

    point = await edit("first edit", input_key(seed.name), seed.attempt)
    ordinary = point.request("fixture").splitlines()[1].removeprefix("handle=")
    handle = ordinary.replace("\tfamily=probe-", "\tkind=scan-failed\tfamily=probe-scan-")
    handle = handle.replace(f"\tpoint={point.file}", f"\tpoint={spec('second failure')}")
    await frame(point, 1, "edit-failure", {"theorem": "first", "assumed": []})
    await frame(point, 2, "edit-point-ready", {"failure_index": 0, "handle": ordinary, "local_spec": True})
    await frame(point, 3, "edit-failure", {"theorem": "second", "assumed": ["first"]})
    await frame(point, 4, "edit-point-ready", {"failure_index": 1, "handle": handle, "local_spec": True})

    def request(chosen: str = handle, owner: str = checkout) -> str:
        return point.request(str(uuid4())).replace(ordinary, chosen) + f"checkout={owner}\n"

    async def stale(text: str) -> None:
        response = await http.post("/v1/calls", content=text, headers=CLIENT)
        assert response.status_code == 409 and response.json()["detail"] == "stale_handle"

    await stale(request(owner=spec("another checkout")))
    await stale(request(handle.replace(f"gen={point.deps}", f"gen={spec('unready')}")))
    invalid = await http.post("/v1/calls", content=request(handle.replace(f"\tgen={point.deps}", "")), headers=CLIENT)
    assert invalid.status_code == 422

    previous_listener = await notify_backend(coordinator)
    async with asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(coordinator.calls.listen())
        try:
            await notify_backend(coordinator, previous=previous_listener)
            foreign = tasks.create_task(call_claim(http, "elsewhere", via_work=True, wait_s=20))
            saver = tasks.create_task(call_claim(http, "saver", via_work=True, wait_s=20))
            await wait_until(lambda: len(coordinator.claim_waiters) == 2, timeout=3)
            first = await start_call(replica, request(ordinary))
            first_offer = await asyncio.wait_for(saver, timeout=2)
            assert first_offer.status_code == 200 and not foreign.done()
            foreign.cancel()
        finally:
            listener.cancel()
    first_grant = first_offer.json()
    assert first_grant["call_id"] == first and first_grant["local_spec"]
    (await finish(http, first, first_grant["attempt_token"])).raise_for_status()

    query = request()
    admitted = await start_call(http, query)
    assert (await call_claim(http, "somewhere-else")).status_code == 204
    offered = await call_claim(http)
    assert offered.status_code == 200, offered.text
    grant = offered.json()
    assert grant["call_id"] == admitted and grant["source_attempt"] == point.attempt
    assert not grant["off_host"] and grant["local_spec"]
    assert grant["source_spec_sha256"] == spec(point.name) and grant["checkout"] == checkout
    if superseder == "edit":
        await check_scan_worker(replica, CallClaim.from_wire(grant), proof_call_driver, server, tmp_path, query)
    else:
        await finish(http, admitted, grant["attempt_token"])

    async def verdict(p: Point, seq: int) -> None:
        await frame(
            p,
            seq,
            "edit-result",
            {
                "verdict": "failed",
                "file": p.file,
                "record": record,
                "action": input_key(p.name),
                "prepare": False,
                "detail": "failed",
                "execution_rows": "",
                "statistics": {"phases_ms": {}, "executions": 0},
            },
        )
        (await finish(http, p.batch, p.attempt)).raise_for_status()

    await verdict(point, 5)
    if superseder == "edit":
        newer = await edit("newer edit", input_key(seed.name), seed.attempt)
        await verdict(newer, 1)
    elif superseder == "ahead":
        name = "newer ahead build"
        source = batch_text(["parent", name], [(name, "parent")], theories={name: "seed"})
        await submit_text(http, source, checkout=checkout, params={"speculative_loading": "4"})
        parent = await claim(http)
        assert parent is not None and parent["theory"] == "pkg:parent"
        child = await claim(http, ahead=True)
        assert child is not None and child["theory"] == "pkg:seed" and child["ahead_parents"]
    elif superseder == "peer":
        name = "newer peer build"
        source = batch_text([name], theories={name: "seed"})
        await submit_text(http, source, checkout=spec("other checkout"))
        builder = await claim(http)
        assert builder is not None and builder["theory"] == "pkg:seed"
        receiver = await submit_text(http, source, checkout=checkout)
        await complete_built(http, cache, builder["attempt_token"], name)
        (action,) = (await batch(http, receiver))["actions"]
        assert (action["state"], action["attempts"]) == ("done", 0)
    else:
        await claim_newer_build(http, spec("other checkout"))
        unaffected = await start_call(http, request())
        response = await call_claim(http)
        assert response.json()["call_id"] == unaffected
        await finish(http, unaffected, response.json()["attempt_token"])
        await claim_newer_build(http, checkout)
    await stale(request())
    assert (await call_claim(http)).status_code == 204
    ordinary_again = await http.post("/v1/calls", content=request(ordinary), headers=CLIENT)
    assert ordinary_again.status_code == {"edit": 409, "build": 201, "ahead": 201, "peer": 201}[superseder]


@pytest.mark.parametrize("superseder", ["edit", "build"])
async def test_build_scan_live_frames_pin_exact_point(http, cache, replica, coordinator, superseder: str) -> None:
    checkout = spec("checkout")
    seed = await save_point(http, cache, "seed", checkout=checkout)
    name = "scanning build"
    batch_id = await submit_text(http, batch_text([name], theories={name: "seed"}), checkout=checkout)
    lease = await claim(http, host=asdict(make_host_report("saver")), accept_calls=True)
    assert lease is not None and lease["batch_id"] == batch_id
    point = Point(batch_id, lease["attempt_token"], name, file=spec("source"))
    ordinary = point.request("fixture").splitlines()[1].removeprefix("handle=")
    later = ordinary.replace("\tfamily=probe-", "\tkind=scan-failed\tfamily=probe-scan-")
    later = later.replace(f"\tpoint={point.file}", f"\tpoint={spec('second failure')}")

    def request(handle: str = later, owner: str = checkout) -> str:
        return point.request(str(uuid4())).replace(ordinary, handle) + f"checkout={owner}\n"

    async def stale(text: str) -> None:
        response = await http.post("/v1/calls", content=text, headers=CLIENT)
        assert response.status_code == 409 and response.json()["detail"] == "stale_handle"

    async def post(seq: int, kind: FrameKind, content: JsonValue) -> None:
        response = await http.post(
            f"/v1/build-work/{batch_id}/{point.attempt}/frames/{seq}",
            headers=WORKER,
            json={
                "source": {"file": point.file, "deps": point.deps},
                "frame": {"kind": kind, "content": b64encode(json.dumps(content).encode()).decode()},
            },
        )
        assert response.status_code == 200, response.text
        assert response.json()["cursor"] == seq + 1

    await stale(request())
    await notify_backend(coordinator)
    async with replica.stream("GET", f"/v1/batches/{batch_id}/follow", headers=CLIENT) as stream:
        assert stream.status_code == 200
        lines = stream.aiter_lines()
        assert json.loads(await anext(lines))["state"] == "running"
        await post(0, "edit-failure", {"theorem": "first", "assumed": []})

        async def received(seq: int, kind: str) -> None:
            async with asyncio.timeout(2):
                frame = json.loads(await anext(lines))
            assert frame["type"] == "scan-frame"
            assert frame["input_key"] == input_key(name) and frame["attempt_token"] == point.attempt
            assert frame["seq"] == seq and frame["cursor"] == seq + 1
            assert frame["progress"]["frame"]["kind"] == kind

        await received(0, "edit-failure")
        await post(0, "edit-failure", {"theorem": "first", "assumed": []})
        await post(1, "edit-point-ready", {"failure_index": 0, "handle": ordinary, "local_spec": True})
        await received(1, "edit-point-ready")
        await post(2, "edit-failure", {"theorem": "second", "assumed": ["first"]})
        await received(2, "edit-failure")
        await stale(request())
        await post(3, "edit-point-ready", {"failure_index": 1, "handle": later, "local_spec": True})
        await received(3, "edit-point-ready")

    async with replica.stream("GET", f"/v1/batches/{batch_id}/follow?cursor=3", headers=CLIENT) as stream:
        async with asyncio.timeout(2):
            frame = json.loads(await anext(stream.aiter_lines()))
        assert frame["cursor"] == 4 and frame["seq"] == 3

    await stale(request(owner=spec("other checkout")))
    await stale(request(later.replace(f"gen={point.deps}", f"gen={spec('unready')}")))
    for handle in (ordinary, later):
        admitted = await start_call(http, request(handle))
        assert (await call_claim(http, "somewhere-else")).status_code == 204
        response = await call_claim(http)
        assert response.status_code == 200, response.text
        grant = response.json()
        assert grant["call_id"] == admitted and grant["source_attempt"] == point.attempt
        assert grant["local_spec"] and not grant["off_host"]
        assert grant["source_spec_sha256"] == spec(name) and grant["checkout"] == checkout
        (await finish(http, admitted, grant["attempt_token"])).raise_for_status()
    assert (await batch(http, batch_id))["state"] == "running"
    record = result(
        name,
        "failed",
        "proof",
        proof_attempt="4EE47A86620A764F",
        proof_source=f"{point.file} {point.deps}",
    )
    (await complete(http, point.attempt, record)).raise_for_status()
    admitted = await start_call(http, request())
    response = await call_claim(http)
    assert response.json()["call_id"] == admitted
    await finish(http, admitted, response.json()["attempt_token"])

    if superseder == "build":
        await claim_newer_build(http, spec("other checkout"))
        admitted = await start_call(http, request())
        response = await call_claim(http)
        assert response.json()["call_id"] == admitted
        await finish(http, admitted, response.json()["attempt_token"])
        await claim_newer_build(http, checkout)
    else:
        source = b"newer edit"
        file = sha256(source).hexdigest()
        record = spec("record")
        edit = await start_call(
            http,
            f"holbuild-edit-check-v1\ninvocation={uuid4()}\ntheory=pkg:seed\n"
            f"action={input_key(seed.name)}\nattempt={seed.attempt}\ncheckout={checkout}\n"
            f"record={record}\nfile={file}\nsource={source.hex()}\nprepare=false\n",
        )
        response = await call_claim(http, accept_edits=True)
        grant = response.json()
        assert grant["call_id"] == edit
        for seq, kind, body in (
            (0, "edit-build", {"input_key": input_key("edit"), "spec_sha256": spec("edit")}),
            (
                1,
                "edit-result",
                {
                    "verdict": "failed",
                    "file": file,
                    "record": record,
                    "action": input_key("edit"),
                    "prepare": False,
                    "detail": "failed",
                    "execution_rows": "",
                    "statistics": {"phases_ms": {}, "executions": 0},
                },
            ),
        ):
            response = await http.post(
                f"{attempt_path(edit, grant['attempt_token'])}/frames/{seq}",
                headers=WORKER,
                json={"kind": kind, "content": b64encode(json.dumps(body).encode()).decode()},
            )
            response.raise_for_status()
        (await finish(http, edit, grant["attempt_token"])).raise_for_status()

    await stale(request())
    await stale(request(ordinary))


async def claim_newer_build(http: httpx.AsyncClient, checkout: str) -> None:
    name = "newer build " + checkout
    await submit_text(http, batch_text([name], theories={name: "seed"}), checkout=checkout)
    assert await claim(http, host=asdict(make_host_report("build-host"))) is not None


async def check_scan_worker(
    http: httpx.AsyncClient,
    proof: CallClaim,
    driver: Releases,
    server: Server,
    cache: Path,
    query: str,
) -> None:
    admitted = str(proof.call_id)
    server.specs[proof.source_spec_sha256] = f"holbuild-version={CALL_DRIVER_VERSION}\n"
    worker = WorkerCoordinator(str(http.base_url), WORKER_TOKEN, drain=driver.drain)
    pins = CallPins(cache, worker)
    try:
        await asyncio.to_thread(
            run_call,
            worker,
            argparse.Namespace(max_heap=1000, cooperate_dir=None, cache_limit_gb=32, cache_min_free_gb=0),
            driver,
            Protection(None, None),
            proof,
            pins,
            Phases(),
            time.monotonic(),
            received=time.monotonic(),
        )
        frame_result, tail = await follow(http, admitted)
        assert frame_result["frame"]["kind"] == "candidate"
        assert tail["state"] == "done"
        path = named_family_lease(cache, query)
        assert not sweep_can_lock(path)
        await collect(http, admitted, 1)
        await asyncio.to_thread(pins.sweep)
        assert sweep_can_lock(path)
    finally:
        await asyncio.to_thread(pins.close)
        worker.close()


@pytest.mark.parametrize("used_state", ["2" * 64, f"{'2' * 64}.{'4' * 64}"])
async def test_edit_verdict_is_committed_once_and_seeds_another_edit(
    http,
    cache,
    coordinator: Coordinator,
    used_state: str,
) -> None:
    checkout = sha256(b"checkout").hexdigest()
    record = sha256(b"record").hexdigest()
    point = await save_point(http, cache, "edit", checkout=checkout)
    source = b"Theory edited"
    digest = sha256(source).hexdigest()
    edited_action = sha256(b"edited action").hexdigest()

    def request(action: str, attempt: str, *, checkout_id: str = checkout, theory: str = "edit") -> str:
        return (
            f"holbuild-edit-check-v1\ninvocation={uuid4()}\ntheory=pkg:{theory}\n"
            f"action={action}\nattempt={attempt}\nhost=wrong-hint\n"
            f"checkout={checkout_id}\nrecord={record}\nfile={digest}\nsource={source.hex()}\nprepare=true\n"
        )

    action = input_key(point.name)
    for body, reason in (
        (request(action, str(uuid4())), "stale_seed"),
        (request(action, point.attempt, theory="other"), "stale_seed"),
        (request(action, point.attempt, checkout_id="e" * 64), "wrong_checkout"),
    ):
        response = await http.post("/v1/calls", content=body, headers=CLIENT)
        assert response.status_code == 409
        assert response.json()["detail"] == reason

    first, second = await asyncio.gather(*(start_call(http, request(action, point.attempt)) for _ in range(2)))
    assert first != second
    assert (await call_claim(http)).status_code == 204
    async with coordinator.engine.connect() as conn:
        # The previous coordinator joins only the original carrier key in its claim and metrics queries.
        legacy = await conn.scalar(
            sa.text(
                "SELECT count(*) FROM batches b JOIN actions a ON a.batch_id = b.id AND a.input_key = 'call' "
                "WHERE b.id = ANY(:ids)"
            ),
            {"ids": [UUID(first), UUID(second)]},
        )
        assert legacy == 0
    leases = [(await call_claim(http, accept_edits=True)).json() for _ in range(2)]
    assert {lease["call_id"] for lease in leases} == {first, second}
    assert all(lease["previous_source"] == point.file and not lease["off_host"] for lease in leases)
    async with coordinator.engine.connect() as conn:
        for lease in map(CallClaim.from_wire, leases):
            assert lease.trace is not None
            assert lease.trace.request == str(lease.call_id)
            assert lease.trace.file is not None and lease.trace.recheck
            ready = await conn.scalar(sa.select(records.action_ready).where(records.action_batch == lease.call_id))
            leased = await conn.scalar(
                sa.select(records.attempt_leased).where(records.attempt_token == lease.attempt_token)
            )
            assert ready is not None and leased is not None
            assert lease.trace.ready_us == round(ready.timestamp() * 1_000_000)
            assert lease.trace.leased_us == round(leased.timestamp() * 1_000_000)

    async def commit(lease: dict, **changes: str) -> httpx.Response:
        body = {
            "verdict": "passed",
            "file": digest,
            "record": record,
            "action": edited_action,
            "prepare": True,
            "detail": "",
            "execution_rows": "",
            "statistics": {"phases_ms": {"analyse": 2, "replay": 7, "run": 13}, "executions": 1},
            "used_state": used_state,
        }
        body.update(changes)
        path = attempt_path(lease["call_id"], lease["attempt_token"])
        return await http.post(
            f"{path}/frames/0",
            headers=WORKER,
            json={"kind": "edit-result", "content": b64encode(json.dumps(body).encode()).decode()},
        )

    active = next(lease for lease in leases if lease["call_id"] == first)
    expired = next(lease for lease in leases if lease["call_id"] == second)
    await expire(coordinator, expired["attempt_token"], previous_image=False, sweep=False)
    assert (await commit(expired)).status_code == 409
    assert (await commit(active, file="a" * 64)).status_code == 422
    receipt = await commit(active)
    assert receipt.status_code == 200, receipt.text
    assert (await commit(active)).json() == receipt.json()
    call_id, attempt = active["call_id"], active["attempt_token"]
    assert (await finish(http, call_id, attempt)).json()["outcome"] == "on_host"
    receipt_path = f"/v1/calls/{call_id}/receipt"
    prepared = [{"file": digest, "host": "saver", "bytes": 4096, "state": "3" * 64}]
    record_path = f"{attempt_path(call_id, attempt)}/preparation"
    wrong_attempt = f"{attempt_path(call_id, str(uuid4()))}/preparation"
    running = {"preparation": {"state": "running", "worker_seconds": 0.125}}
    assert (await http.post(wrong_attempt, json=running, headers=WORKER)).status_code == 409
    for duration in ("NaN", "Infinity"):
        invalid = {"preparation": {"state": "running", "worker_seconds": duration}}
        assert (await http.post(record_path, json=invalid, headers=WORKER)).status_code == 422
    for state, status in (("queued", 204), ("running", 204), ("finished", 204), ("queued", 409)):
        retained = prepared if state == "finished" else []
        update = {"preparation": {"state": state, "worker_seconds": 0.125, "retained": retained, "reason": None}}
        assert (await http.post(record_path, json=update, headers=WORKER)).status_code == status
        if state == "running":
            during_report = (await http.get(receipt_path, headers=CLIENT)).json()
            assert during_report["preparation"]["state"] == "running"
    receipt = (await http.get(receipt_path, headers=CLIENT)).json()
    assert receipt["preparation"] == {
        "state": "finished",
        "worker_seconds": 0.125,
        "retained": prepared,
        "reason": None,
    }
    assert receipt["used_state"] == used_state
    assert receipt["answering_host"] == receipt["resumed_host"] == "saver"
    assert receipt["replay_seconds"] == 0.007
    before_follow = time.time_ns() // 1000
    frames = await follow(http, call_id)
    assert frames[0]["frame"]["kind"] == "edit-result"
    assert before_follow <= frames[0]["verdict_sent_unix_us"] <= time.time_ns() // 1000
    assert "verdict_sent_unix_us" not in frames[-1]
    assert (await collect(http, call_id, frames[-1]["cursor"])).json()["collected"]

    wrong_theory = await http.post("/v1/calls", content=request(edited_action, attempt, theory="other"), headers=CLIENT)
    assert wrong_theory.status_code == 409
    assert wrong_theory.json()["detail"] == "stale_seed"

    next_call = await start_call(http, request(edited_action, attempt))
    next_lease = (await call_claim(http, accept_edits=True)).json()
    assert next_lease["call_id"] == next_call
    assert next_lease["source_spec_sha256"] == active["source_spec_sha256"]
    assert next_lease["previous_source"] == digest
    declined = await commit(next_lease, verdict="declined", reason="cone_missing")
    assert declined.is_success, declined.text
    assert (await finish(http, next_call, next_lease["attempt_token"])).json()["outcome"] == "edit_declined"

    pinned = await start_call(http, request(edited_action, attempt))
    assert (await call_claim(http, "elsewhere", accept_edits=True)).status_code == 204
    on_host = (await call_claim(http, accept_edits=True)).json()
    assert on_host["call_id"] == pinned and not on_host["off_host"]
    sent = await commit(on_host)
    assert sent.is_success, sent.text
    assert (await finish(http, pinned, on_host["attempt_token"])).json()["outcome"] == "on_host"

    metrics = (await http.get("/v1/calls/metrics", headers=CLIENT)).json()
    assert metrics["edit_on_host"] == 2
    assert metrics["edit_off_host"] == 0
    assert metrics["edit_executions"] == 3
    assert metrics["edit_phases_ms"] == {"analyse": 6, "replay": 21, "run": 39}
    assert metrics["edit_declined"] == {"stale_seed": 3, "wrong_checkout": 1, "cone_missing": 1}

    for field, reason, waiting in (
        ("expires_us", "worker_lost", False),
        ("deadline_us", "deadline", False),
        ("deadline_us", "deadline", True),
    ):
        lost = await start_call(http, request(edited_action, attempt))
        lost_lease = (await call_claim(http, accept_edits=True)).json()
        assert lost_lease["call_id"] == lost
        assert (await commit(lost_lease)).is_success
        lost_attempt = lost_lease["attempt_token"]
        assert (await finish(http, lost, lost_attempt)).is_success
        lost_update = f"{attempt_path(lost, lost_attempt)}/preparation"
        queued = {"state": "queued", "worker_seconds": 0, "retained": [], "reason": None}
        running = dict(queued, state="running", worker_seconds=0.25)
        update = {"preparation": running if waiting else queued, field: time.time_ns() // 1000 - 1 if waiting else 1}
        assert (await http.post(lost_update, headers=WORKER, json=update)).status_code == 204
        lost_path = f"/v1/calls/{lost}/receipt"
        async with lock_call(coordinator, lost):
            response = await asyncio.wait_for(http.get(lost_path, headers=CLIENT), timeout=1)
        before_report = response.json()["preparation"]
        if waiting:
            assert before_report == running
        else:
            assert before_report["state"] == "stopped" and before_report["reason"] == reason
        assert (await http.post(lost_update, headers=WORKER, json={"preparation": running})).status_code == 409
        assert (await http.get(lost_path, headers=CLIENT)).json()["preparation"] == before_report
        final = {
            "state": "stopped" if waiting else "finished",
            "worker_seconds": 0.375,
            "retained": prepared,
            "reason": reason if waiting else None,
        }
        assert (await http.post(lost_update, headers=WORKER, json={"preparation": final})).status_code == 204
        assert (await http.get(lost_path, headers=CLIENT)).json()["preparation"] == final

    incomplete = await start_call(http, request(edited_action, attempt))
    lease = (await call_claim(http, accept_edits=True)).json()
    assert lease["call_id"] == incomplete
    tail = (await finish(http, incomplete, lease["attempt_token"])).json()
    assert (tail["state"], tail["outcome"], tail["cursor"]) == ("failed", "failed", 0)

    await expire(coordinator, expired["attempt_token"], previous_image=True)
    replacement = (await call_claim(http, accept_edits=True)).json()
    assert replacement["call_id"] == second
    assert replacement["attempt_token"] != expired["attempt_token"]


async def claim_probe_during_publication(http, coordinator, request, path, monkeypatch) -> None:
    # Pause submission after reading the pending anchor. The publication wake must miss that submission.
    original_anchor = type(coordinator.calls)._anchor
    read_anchor = asyncio.Event()
    resume_submission = asyncio.Event()

    async def pause_anchor(conn, request):
        anchor = await original_anchor(conn, request)
        assert anchor.probe_status == "pending"
        read_anchor.set()
        await resume_submission.wait()
        return anchor

    monkeypatch.setattr(type(coordinator.calls), "_anchor", staticmethod(pause_anchor))
    monkeypatch.setattr(call_notifications, "LOCALITY_HOLD_SECONDS", 60)
    async with asyncio.timeout(4), asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(coordinator.calls.listen())
        try:
            await notify_backend(coordinator)
            claiming = tasks.create_task(call_claim(http, via_work=True, wait_s=20))
            await wait_until(lambda: len(coordinator.claim_waiters) == 1)
            first_waiter = coordinator.claim_waiters[0]
            submitting = tasks.create_task(start_call(http, request))
            await read_anchor.wait()
            response = await http.post(
                f"{path}/frames/4", headers=WORKER, json={"kind": "edit-probes-ready", "content": ""}
            )
            response.raise_for_status()
            await wait_until(
                lambda: len(coordinator.claim_waiters) == 1 and coordinator.claim_waiters[0] is not first_waiter
            )
            monkeypatch.setattr(type(coordinator.calls), "_anchor", staticmethod(original_anchor))
            resume_submission.set()
            probe = await submitting
            grant = await claiming
            assert grant.status_code == 200 and grant.json()["call_id"] == probe
            assert not grant.json()["off_host"] and grant.json()["local_spec"]
            (await finish(http, probe, grant.json()["attempt_token"])).raise_for_status()
        finally:
            listener.cancel()


@pytest.mark.parametrize(
    ("publication", "burst"),
    [("ready", False), ("ready", True), ("failed", False), ("timeout", False), ("race", False)],
)
async def test_failed_edit_anchors_probes_until_a_newer_verdict(
    http: httpx.AsyncClient, cache, coordinator: Coordinator, publication: str, burst: bool, monkeypatch
) -> None:
    checkout = spec("checkout")
    record = spec("checkout record")
    seed = await save_point(http, cache, "seed", host="burst" if burst else "saver", checkout=checkout)

    async def claim_on_edit_host(*, accept_edits: bool = False) -> httpx.Response:
        if burst:
            return await call_claim(http, "burst", tier="high", rank=1, accept_edits=accept_edits)
        return await call_claim(http, accept_edits=accept_edits)

    async def fail_edit(name: str, action: str, attempt: str) -> tuple[Point, str, JsonValue, JsonValue]:
        source = name.encode()
        digest = sha256(source).hexdigest()
        seconds = "1_0" if burst else "10 "
        call_id = await start_call(
            http,
            f"holbuild-edit-check-v1\ninvocation={uuid4()}\ntheory=pkg:seed\n"
            f"action={action}\nattempt={attempt}\n"
            f"checkout={checkout}\nrecord={record}\nfile={digest}\nsource={source.hex()}\n"
            f"prepare=false\nscan_failures={seconds}\n",
        )
        lease = (await claim_on_edit_host(accept_edits=True)).json()
        assert "scan_failures=10.0\n" in lease["request"]
        point = Point(call_id, lease["attempt_token"], name, file=digest)
        descriptor = spec(name)
        path = attempt_path(call_id, point.attempt)

        async def post(seq: int, kind: FrameKind, content: JsonValue) -> None:
            response = await http.post(
                f"{path}/frames/{seq}",
                headers=WORKER,
                json={"kind": kind, "content": b64encode(json.dumps(content).encode()).decode()},
            )
            response.raise_for_status()

        await post(0, "edit-build", {"input_key": input_key(name), "spec_sha256": descriptor})
        handle = point.request("fixture").splitlines()[1].removeprefix("handle=")
        verdict = {
            "verdict": "failed",
            "file": digest,
            "record": record,
            "action": input_key(name),
            "prepare": False,
            "detail": "failed proof",
            "handles": [handle],
            "goal_log": "failure report\n",
            "execution_rows": "",
            "statistics": {"phases_ms": {}, "executions": 0},
        }
        ready: JsonValue = {"failure_index": 0, "handle": handle}
        await post(1, "edit-failure", {"theorem": name, "assumed": []})
        await post(2, "edit-point-ready", ready)
        await post(3, "edit-result", verdict)
        return point, descriptor, verdict, ready

    point, descriptor, verdict, point_ready = await fail_edit("failed", input_key(seed.name), seed.attempt)

    for request in (
        point.request(str(uuid4())),
        point.request(str(uuid4())) + f"checkout={spec('other checkout')}\n",
    ):
        response = await http.post("/v1/calls", content=request, headers=CLIENT)
        assert response.status_code == 409 and response.json()["detail"] == "stale_handle"

    request = point.request(str(uuid4())) + f"checkout={checkout}\n"
    path = attempt_path(point.batch, point.attempt)
    if publication == "race":
        await claim_probe_during_publication(http, coordinator, request, path, monkeypatch)
        return
    probe = await start_call(http, request)
    assert (await call_claim(http, "elsewhere")).status_code == 204
    assert (await claim_on_edit_host()).status_code == 204
    if publication == "timeout":
        async with coordinator.engine.begin() as conn:
            await conn.execute(
                records.batches.update()
                .where(records.batch_id == UUID(probe))
                .values(created_at=sa.func.now() - timedelta(minutes=2))
            )
        await coordinator.calls.fail_overdue(timedelta(hours=12))
        (tail,) = await follow(http, probe)
        assert tail["outcome"] == "unavailable" and "timed out" in tail["detail"]
        await finish(http, point.batch, point.attempt)
        return

    if publication == "ready":
        response = await http.post(
            f"{path}/frames/4", headers=WORKER, json={"kind": "edit-probes-ready", "content": ""}
        )
        assert response.status_code == 200 and response.json()["cursor"] == 3
    else:
        (await finish(http, point.batch, point.attempt)).raise_for_status()

    assert (await call_claim(http, "elsewhere")).status_code == 204
    if publication == "failed":
        assert (await claim_on_edit_host()).status_code == 204
        (tail,) = await follow(http, probe)
        assert tail["outcome"] == "unavailable" and "publish" in tail["detail"]
        response = await http.post(
            "/v1/calls", headers=CLIENT, content=point.request(str(uuid4())) + f"checkout={checkout}\n"
        )
        assert response.status_code == 409 and response.json()["detail"] == "probe_publication_failed"
        return

    grant = await claim_on_edit_host()
    assert grant.status_code == 200, grant.text
    lease = grant.json()
    assert lease["call_id"] == probe and not lease["off_host"]
    assert lease["checkout"] == checkout and lease["local_spec"]
    assert lease["source_spec_sha256"] == descriptor
    assert lease["previous_source"] is None
    assert lease["request"] == request.removesuffix(f"checkout={checkout}\n")
    (await finish(http, probe, lease["attempt_token"])).raise_for_status()

    (await finish(http, point.batch, point.attempt)).raise_for_status()
    failure, ready, frame, tail = await follow(http, point.batch)
    assert failure["frame"]["kind"] == "edit-failure"
    assert json.loads(b64decode(failure["frame"]["content"])) == {"theorem": point.name, "assumed": []}
    assert ready["frame"]["kind"] == "edit-point-ready"
    assert json.loads(b64decode(ready["frame"]["content"])) == point_ready
    assert frame["frame"]["kind"] == "edit-result"
    assert json.loads(b64decode(frame["frame"]["content"])) == verdict
    receipt = (await http.get(f"/v1/calls/{point.batch}/receipt", headers=CLIENT)).json()
    assert (receipt["state"], receipt["verdict"], receipt["input_key"], receipt["spec_sha256"]) == (
        "done",
        "failed",
        input_key(point.name),
        descriptor,
    )
    assert (await collect(http, point.batch, tail["cursor"])).json()["collected"]

    newer, _, _, _ = await fail_edit("newer", input_key(point.name), point.attempt)
    response = await http.post(
        "/v1/calls",
        content=point.request(str(uuid4())) + f"checkout={checkout}\n",
        headers=CLIENT,
    )
    assert response.status_code == 409 and response.json()["detail"] == "stale_handle"
    await start_call(http, newer.request(str(uuid4())) + f"checkout={checkout}\n")


async def test_edit_receipt_accounts_for_expired_and_replacement_leases(
    http: httpx.AsyncClient, cache, coordinator: Coordinator, replica: httpx.AsyncClient
) -> None:
    checkout = spec("checkout")
    record = spec("record")
    seed = await save_point(http, cache, "seed", checkout=checkout)
    source = b"Theory edited"
    file = sha256(source).hexdigest()
    request = (
        f"holbuild-edit-check-v1\ninvocation={uuid4()}\ntheory=pkg:seed\n"
        f"action={input_key(seed.name)}\nattempt={seed.attempt}\n"
        f"checkout={checkout}\nrecord={record}\nfile={file}\nsource={source.hex()}\nprepare=false\nwall_s=300\n"
    )
    call_id = await start_call(http, request)
    receipt_path = f"/v1/calls/{call_id}/receipt"
    proof_call = await start_call(http, seed.request(str(uuid4())))
    assert (await http.get(f"/v1/calls/{proof_call}/receipt", headers=CLIENT)).status_code == 404
    assert (await http.get(f"/v1/calls/{uuid4()}/receipt", headers=CLIENT)).status_code == 404
    await http.post(f"/v1/calls/{proof_call}/cancel", headers=CLIENT)
    first_claim = CallClaim.from_wire((await call_claim(http, accept_edits=True)).json())
    first = str(first_claim.attempt_token)

    async def post(client: httpx.AsyncClient, attempt: str, seq: int, kind: str, content: dict) -> None:
        response = await client.post(
            f"{attempt_path(call_id, attempt)}/frames/{seq}",
            headers=WORKER,
            json={"kind": kind, "content": b64encode(json.dumps(content).encode()).decode()},
        )
        response.raise_for_status()

    await post(http, first, 0, "edit-build", {"input_key": input_key("discarded"), "spec_sha256": spec("discarded")})
    async with coordinator.engine.begin() as conn:
        original_ready_at = await conn.scalar(
            records.actions.update()
            .where(records.action_batch == UUID(call_id))
            .values(ready_at=sa.func.now() - timedelta(seconds=8))
            .returning(records.action_ready)
        )
        assert original_ready_at is not None
        await conn.execute(
            records.attempts.update()
            .where(records.attempt_token == UUID(first))
            .values(leased_at=sa.func.now() - timedelta(seconds=8))
        )
        await conn.execute(
            records.leases.update()
            .where(records.lease_token == UUID(first))
            .values(expires_at=sa.func.now() - timedelta(seconds=3))
        )
    replica_listener = await notify_backend(coordinator)
    async with asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(coordinator.calls.listen())
        try:
            await notify_backend(coordinator, previous=replica_listener)
            parked = tasks.create_task(call_claim(http, accept_edits=True, via_work=True, wait_s=20))
            await wait_until(lambda: len(coordinator.claim_waiters) == 1, timeout=3)
            await coordinator.expire_leases()
            claimed = await asyncio.wait_for(parked, timeout=2)
            assert claimed.status_code == 200, claimed.text
            replacement_claim = CallClaim.from_wire(claimed.json())
        finally:
            listener.cancel()
    assert (await http.get(receipt_path, headers=CLIENT)).status_code == 409
    assert (await call_claim(http, "elsewhere", accept_edits=True)).status_code == 204
    replacement = str(replacement_claim.attempt_token)
    assert first_claim.trace is not None and replacement_claim.trace is not None
    assert first_claim.trace.created_us == replacement_claim.trace.created_us is not None
    assert first_claim.trace.ready_us is not None and replacement_claim.trace.ready_us is not None
    assert replacement_claim.trace.ready_us > first_claim.trace.ready_us
    assert first_claim.edit_deadline_us(0) == replacement_claim.edit_deadline_us(0)
    key, descriptor = input_key("replacement"), spec("replacement")
    await post(replica, replacement, 0, "edit-build", {"input_key": key, "spec_sha256": descriptor})
    await post(
        replica,
        replacement,
        1,
        "edit-result",
        {
            "verdict": "failed",
            "file": file,
            "record": record,
            "action": key,
            "prepare": False,
            "detail": "failed proof",
            "execution_rows": "",
            "statistics": {"phases_ms": {}, "executions": 0},
        },
    )
    (await finish(replica, call_id, replacement)).raise_for_status()
    receipt = (await http.get(receipt_path, headers=CLIENT)).json()
    assert (receipt["state"], receipt["outcome"], receipt["verdict"]) == ("done", "on_host", "failed")
    assert (receipt["input_key"], receipt["spec_sha256"]) == (key, descriptor)
    assert (receipt["target_host"], receipt["answering_host"]) == ("saver", "saver")
    assert datetime.fromisoformat(receipt["ready_at"]) > original_ready_at
    expired, second = receipt["attempts"]
    assert expired.pop("claim_timing")["commit"]["total_us"] > 0
    assert expired == {
        "attempt_token": first,
        "host": "saver",
        "outcome": "expired",
        "leased_seconds": 5.0,
    }
    timing = second.pop("claim_timing")
    assert timing["scan_us"] > 0 and timing["begin_and_lock_us"] > 0 and timing["grant_us"] > 0
    assert "commit" not in timing
    async with coordinator.engine.begin() as conn:
        leased, ended = (
            await conn.execute(
                sa.select(records.attempt_leased, records.attempt_end).where(records.attempt_token == UUID(replacement))
            )
        ).one()
        assert second == {
            "attempt_token": replacement,
            "host": "saver",
            "outcome": "done",
            "leased_seconds": (ended - leased).total_seconds(),
        }
        await conn.execute(
            records.attempts.update().where(records.attempt_token == UUID(replacement)).values(ended_at=None)
        )
    incomplete = await http.get(receipt_path, headers=CLIENT)
    assert incomplete.status_code == 409 and incomplete.json()["detail"] == "receipt_not_terminal"


@pytest.mark.parametrize(
    "settle", ["ready", "legacy_ready", "ready_expired", "export_error", "lease_lost", "build_in_flight"]
)
async def test_passing_edit_holds_only_its_ordinary_spec(
    http: httpx.AsyncClient, cache, coordinator: Coordinator, settle: str
) -> None:
    checkout = sha256(b"checkout").hexdigest()
    published = settle in ("ready", "legacy_ready", "ready_expired")
    runtime = None if settle == "legacy_ready" else spec("edit-runtime")
    record = sha256(b"record").hexdigest()
    seed = await save_point(http, cache, "seed", checkout=checkout)
    source = b"Theory edited\n"
    file = sha256(source).hexdigest()
    key, descriptor = input_key("edited"), spec("edited")
    call_id = await start_call(
        http,
        f"holbuild-edit-check-v1\ninvocation={uuid4()}\ntheory=pkg:seed\n"
        f"action={input_key(seed.name)}\nattempt={seed.attempt}\n"
        f"checkout={checkout}\nrecord={record}\nfile={file}\nsource={source.hex()}\nprepare=false\n",
    )
    receipt_path = f"/v1/calls/{call_id}/receipt"
    assert (await http.get(receipt_path)).status_code == 401
    assert (await http.get(receipt_path, headers=WORKER)).status_code == 401
    pending = await http.get(receipt_path, headers=CLIENT)
    assert pending.status_code == 409 and pending.json()["detail"] == "receipt_not_terminal"
    lease = (await call_claim(http, accept_edits=True)).json()
    attempt = lease["attempt_token"]
    path = attempt_path(call_id, attempt)

    async def post(seq: int, kind: FrameKind, content: JsonValue) -> httpx.Response:
        return await http.post(
            f"{path}/frames/{seq}",
            headers=WORKER,
            json={"kind": kind, "content": b64encode(json.dumps(content).encode()).decode()},
        )

    registration = {"input_key": key, "spec_sha256": descriptor}
    verdict = {
        "verdict": "passed",
        "file": file,
        "record": record,
        "action": key,
        "prepare": False,
        "detail": "",
        "execution_rows": "",
        "statistics": {"phases_ms": {}, "executions": 0},
    }
    text = batch_text(["edited"], theories={"edited": "seed"})
    if settle == "build_in_flight":
        same = await submit_text(http, text)
        ordinary = await claim(http)
        assert ordinary is not None and ordinary["batch_id"] == same
        refused = await post(0, "edit-build", registration)
        assert refused.status_code == 409 and refused.json()["detail"] == "build_in_flight"
        declined = dict(verdict, verdict="declined", reason="build_in_flight")
        assert (await post(0, "edit-result", declined)).is_success
        assert (await finish(http, call_id, attempt)).is_success
        frame, tail = await follow(http, call_id)
        assert json.loads(b64decode(frame["frame"]["content"])) == declined
        assert tail["outcome"] == "edit_declined" and tail["publication"] is None
        receipt = (await http.get(receipt_path, headers=CLIENT)).json()
        assert (receipt["state"], receipt["outcome"], receipt["verdict"]) == ("failed", "edit_declined", "declined")
        assert receipt["input_key"] is None and receipt["spec_sha256"] is None
        assert receipt["target_host"] == receipt["answering_host"] == "saver"
        assert (await batch(http, same))["actions"][0]["state"] == "running"
        return
    assert (await post(0, "edit-build", registration)).is_success
    assert (await post(0, "edit-build", registration)).is_success
    assert (await http.post(f"{path}/heartbeat", headers=WORKER)).is_success
    assert (await post(1, "edit-result", verdict)).is_success
    pending = await http.get(receipt_path, headers=CLIENT)
    assert pending.status_code == 409 and pending.json()["detail"] == "receipt_not_terminal"
    assert (await http.post(f"/v1/work/{attempt}/outlined", headers=WORKER)).status_code == 204
    assert UUID(attempt) not in coordinator.outlined_tokens
    same = await submit_text(http, text)
    assert await claim(http) is None
    assert (await batch(http, same))["actions"][0]["held_by"] == call_id
    if published:
        other = await submit_text(http, text.replace(descriptor, spec("dependency spec")))
        claim_other = await claim(http)
        assert claim_other is not None and claim_other["batch_id"] == other
        assert await claim(http) is None

    times = {"export": 5, "publish": 2}
    if published:
        times["passed_to_ready"] = 10
    outputs = {
        "dat_digest": "f" * 40,
        "sig_sha256": "1" * 64,
        "sml_sha256": "2" * 64,
        "ui_sha256": "3" * 64,
        "uo_sha256": "4" * 64,
        "extras": {"extra": "5" * 64},
    }
    if published:
        cache.keys.add(ac_key("edited"))
        assert (
            await post(
                2,
                "edit-publication",
                {
                    "status": "ready",
                    "action": key,
                    "outputs": outputs,
                    "phases_ms": times,
                    "log": "a" * 64,
                    "proof_attempt": "F" * 16,
                    "proof_deps": "b" * 64,
                    "heap_key": "c" * 64,
                    **({"toolchain_exact": runtime} if runtime is not None else {}),
                },
            )
        ).is_success
        assert (await batch(http, same))["actions"][0]["held_by"] == call_id
        if settle == "ready_expired":
            await expire(coordinator, attempt, previous_image=False)
        else:
            assert (await finish(http, call_id, attempt)).is_success
    elif settle == "export_error":
        assert (
            await post(
                2,
                "edit-publication",
                {
                    "status": "not_stored",
                    "action": key,
                    "error": "export failed",
                    "phases_ms": times,
                },
            )
        ).is_success
        assert (await finish(http, call_id, attempt)).is_success
    else:
        await expire(coordinator, attempt, previous_image=False)
        stale = await post(
            2,
            "edit-publication",
            {
                "status": "not_stored",
                "action": key,
                "error": "stale",
                "phases_ms": times,
            },
        )
        assert stale.status_code == 409

    frame, *updates, tail = await follow(http, call_id)
    assert frame["frame"]["kind"] == "edit-result"
    publication = tail["publication"]
    if settle == "lease_lost":
        assert not updates
    else:
        (update,) = updates
        assert update["frame"]["kind"] == "edit-publication"
        assert json.loads(b64decode(update["frame"]["content"])) == publication
    assert publication["action"] == key
    response = await http.get(receipt_path, headers=CLIENT)
    response.raise_for_status()
    receipt = response.json()
    assert receipt["call_id"] == call_id
    assert (receipt["state"], receipt["outcome"], receipt["verdict"]) == ("done", "on_host", "passed")
    assert (receipt["input_key"], receipt["spec_sha256"]) == (key, descriptor)
    assert receipt["target_host"] == receipt["answering_host"] == "saver"
    assert receipt["outputs"] == (outputs if published else None)
    (attempt_receipt,) = receipt["attempts"]
    assert attempt_receipt["attempt_token"] == attempt
    assert attempt_receipt["host"] == "saver"
    assert attempt_receipt["outcome"] == ("expired" if settle in ("ready_expired", "lease_lost") else "done")
    assert attempt_receipt["leased_seconds"] >= 0
    timing = attempt_receipt["claim_timing"]
    commit = timing["commit"]
    assert commit["total_us"] >= sum(value for phase, value in timing.items() if phase != "commit") + sum(
        value for phase, value in commit.items() if phase != "total_us"
    )
    assert (await collect(http, call_id, tail["cursor"])).json()["collected"]
    assert (await http.get(receipt_path, headers=CLIENT)).json() == receipt
    if published:
        assert publication["status"] == "ready"
        assert publication["outputs"] == outputs
        await coordinator.released()
        peer = (await batch(http, same))["actions"][0]
        assert (peer["state"], peer["attempts"], peer["outputs"]) == ("done", 0, outputs)
        assert peer["heap_key"] == "c" * 64
        assert peer["toolchain_exact"] == runtime
        assert peer["proof_lease"] == attempt
        assert peer["proof_source"] == {"file": file, "deps": "b" * 64}
        point = Point(call_id, peer["proof_lease"], "edited", file=peer["proof_source"]["file"])
        followup = await start_call(http, point.request(str(uuid4())))
        grant = await call_claim(http)
        assert grant.json()["call_id"] == followup
        assert grant.json()["source_spec_sha256"] == descriptor
        assert (await finish(http, followup, grant.json()["attempt_token"])).is_success
        assert (await follow(http, followup))[-1]["state"] == "done"
    else:
        assert publication["status"] == "not_stored"
        assert publication["error"] and "outputs" not in publication
        assert ac_key("edited") not in cache.keys
        next_build = await claim(http)
        assert next_build is not None and next_build["batch_id"] == same
        cache.keys.add(ac_key("edited"))
        assert (await complete(http, next_build["attempt_token"], result("edited", "built"))).is_success
        assert (await batch(http, same))["actions"][0]["state"] == "done"
    metrics = (await http.get("/v1/calls/metrics", headers=CLIENT)).json()
    assert metrics["edit_phases_ms"] == (times if settle != "lease_lost" else {})


@pytest.mark.parametrize("kind", ["ordinary", "check"])
@pytest.mark.parametrize("goal_differences", [False, True])
async def test_edit_is_pinned_to_capable_seed_host(http, cache, kind: str, goal_differences: bool) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "edit", host="burst", checkout=checkout)
    # An idle check worker on the seed host must not exclude its ordinary workers.
    assert (
        await call_claim(http, "burst", kind="check", accept_edits=True, accept_goal_differences=True)
    ).status_code == 204
    goal_format = "goal_differences=true\n" if goal_differences else ""
    edit = await start_call(
        http,
        (
            f"holbuild-edit-check-v1\ninvocation={uuid4()}\ntheory=pkg:edit\n"
            f"action={input_key(point.name)}\nattempt={point.attempt}\nhost=saver\n"
            f"checkout={checkout}\nrecord={spec('record')}\nfile={sha256(b'Theory T').hexdigest()}\n"
            f"source={b'Theory T'.hex()}\nprepare=false\n{goal_format}"
        ),
    )
    assert (await call_claim(http, "elsewhere", accept_edits=True, accept_goal_differences=True)).status_code == 204
    assert (await call_claim(http, "burst", kind=kind)).status_code == 204
    response = await call_claim(
        http,
        "burst",
        kind=kind,
        tier="high",
        rank=1,
        accept_edits=True,
        accept_goal_differences=goal_differences,
    )
    assert response.status_code == 200, response.text
    assert response.json()["call_id"] == edit
    assert not response.json()["off_host"]


def edit_request(point: Point, checkout: str) -> str:
    source = b"Theory edited"
    return (
        f"holbuild-edit-check-v1\ninvocation={uuid4()}\ntheory=pkg:{point.name}\n"
        f"action={input_key(point.name)}\nattempt={point.attempt}\n"
        f"checkout={checkout}\nrecord={spec('record')}\nfile={sha256(source).hexdigest()}\n"
        f"source={source.hex()}\nprepare=false\n"
    )


@pytest.mark.parametrize("outcome", ["ready", "refused"])
async def test_new_edit_submission_logs_transaction_phases(
    http: httpx.AsyncClient, cache: FakeCache, caplog: pytest.LogCaptureFixture, outcome: str
) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", host="saver" if outcome == "ready" else None, checkout=checkout)
    request = edit_request(point, checkout)
    with caplog.at_level("INFO", logger="uvicorn.calls"):
        call_id = await start_call(http, request)
        assert await start_call(http, request) == call_id
        await start_call(http, point.request("proof"))
    [record] = [row.getMessage() for row in caplog.records if row.getMessage().startswith("edit_submit ")]
    fields = dict(field.split("=", 1) for field in record.split()[1:])
    if outcome == "ready":
        response = await http.post(f"/v1/calls/{call_id}/cancel", headers=CLIENT)
        assert response.status_code == 200, response.text
    response = await http.get(f"/v1/calls/{call_id}/receipt", headers=CLIENT)
    assert response.status_code == 200, response.text
    assert fields["call_id"] == call_id
    assert fields["outcome"] == outcome
    assert datetime.fromisoformat(fields["ready_at"]) == datetime.fromisoformat(response.json()["ready_at"])
    for phase in ("carrier_insert_us", "refusal_us", "branch_us", "tx_exit_us"):
        assert int(fields[phase]) >= 0


async def test_rolled_back_edit_submission_does_not_log_transaction_phases(
    http: httpx.AsyncClient, cache: FakeCache, coordinator: Coordinator, caplog: pytest.LogCaptureFixture
) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    request = edit_request(point, checkout)

    def fail_after_carrier(_conn, _cursor, _statement, _parameters, context, _executemany):
        if context.compiled is not None and context.compiled.statement is call_queries.CREATE_CARRIER:
            raise RuntimeError("abort carrier transaction")

    engine = coordinator.engine.sync_engine
    with caplog.at_level("INFO", logger="uvicorn.calls"):
        sa.event.listen(engine, "after_cursor_execute", fail_after_carrier)
        try:
            with pytest.raises(RuntimeError, match="abort carrier transaction"):
                await start_call(http, request)
        finally:
            sa.event.remove(engine, "after_cursor_execute", fail_after_carrier)
        assert not any(row.getMessage().startswith("edit_submit ") for row in caplog.records)
        call_id = await start_call(http, request)
    [record] = [row.getMessage() for row in caplog.records if row.getMessage().startswith("edit_submit ")]
    assert f"call_id={call_id}" in record


async def report_unavailable_edit_target(http: httpx.AsyncClient, coordinator: Coordinator, reason: str) -> None:
    if reason == "target_down":
        now = coordinator.clock() + timedelta(seconds=60)
        coordinator.clock = lambda: now
    elif reason in ("target_draining", "target_quarantined"):
        report = make_host_report("saver", disk_free=1 if reason == "target_quarantined" else None)
        response = await http.post(
            "/v1/work/report",
            json={
                "tier": "standard",
                "worker": "source-worker",
                "host": asdict(report),
                "draining": reason == "target_draining",
                "idle": True,
            },
            headers=WORKER,
        )
        assert response.status_code == 204
    elif reason in ("target_short", "no_edit_worker"):
        assert (
            await call_claim(
                http,
                worker="source-worker",
                memory_short=reason == "target_short",
                accept_edits=reason == "target_short",
            )
        ).status_code == 204


_LOCAL_EDIT_REFUSALS = ["target_down", "target_draining", "target_quarantined", "target_short", "no_edit_worker"]


@pytest.mark.parametrize("reason", ["no_target_host", *_LOCAL_EDIT_REFUSALS])
async def test_unavailable_edit_target_refuses_at_submission(
    http, cache, coordinator: Coordinator, reason: str
) -> None:
    checkout = spec("checkout")
    point = await save_point(
        http, cache, "seed", host=None if reason == "no_target_host" else "saver", checkout=checkout
    )
    await report_unavailable_edit_target(http, coordinator, reason)
    call_id = await start_call(http, edit_request(point, checkout))
    receipt = await http.get(f"/v1/calls/{call_id}/receipt", headers=CLIENT)
    assert receipt.status_code == 200, receipt.text
    body = receipt.json()
    assert (body["state"], body["outcome"], body["detail"]) == ("failed", "unavailable", reason)
    assert body["attempts"] == [] and body["saver_released_at"] is not None
    assert body["saver_hold_end_at"] is not None
    assert (await follow(http, call_id))[-1]["detail"] == reason


async def test_edit_target_draining_completion_refuses_at_submission(http, cache) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    await submit(http, ["other"])
    leased = await claim(
        http,
        worker="source-worker",
        host=asdict(make_host_report("saver")),
        accept_calls=True,
        accept_edits=True,
    )
    assert leased is not None
    cache.keys.add(ac_key("other"))
    completed = await complete(http, leased["attempt_token"], result("other", "built"), draining=True)
    assert completed.status_code == 200, completed.text
    call_id = await start_call(http, edit_request(point, checkout))
    receipt = await http.get(f"/v1/calls/{call_id}/receipt", headers=CLIENT)
    assert receipt.status_code == 200 and receipt.json()["detail"] == "target_draining"


@pytest.mark.parametrize("latest_kind", ["ordinary", "check"])
async def test_edit_disk_recovery_survives_report_without_disk(http, cache, latest_kind: str) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    other_kind = "check" if latest_kind == "ordinary" else "ordinary"
    for kind, disk_free in ((other_kind, 1), (latest_kind, 1 << 40), (latest_kind, None)):
        report = await http.post(
            "/v1/work/report",
            json={
                "tier": "standard",
                "worker": f"{kind}-report",
                "kind": kind,
                "host_workers": 32,
                "host": asdict(make_host_report("saver", disk_free=disk_free)),
            },
            headers=WORKER,
        )
        assert report.status_code == 204
    call_id = await start_call(http, edit_request(point, checkout))
    receipt = await http.get(f"/v1/calls/{call_id}/receipt", headers=CLIENT)
    assert receipt.status_code == 409, receipt.text
    lease = await call_claim(http, worker="source-worker", accept_edits=True)
    assert lease.status_code == 200 and lease.json()["call_id"] == call_id


@pytest.mark.parametrize("short_kind", ["ordinary", "check"])
async def test_edit_can_use_the_other_memory_budget(http, cache, short_kind: str) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    healthy = "check" if short_kind == "ordinary" else "ordinary"
    assert (await call_claim(http, kind="check", accept_edits=True)).status_code == 204
    assert (await call_claim(http, kind=short_kind, accept_edits=True, memory_short=True)).status_code == 204
    call_id = await start_call(http, edit_request(point, checkout))
    lease = await call_claim(http, kind=healthy, accept_edits=True)
    assert lease.status_code == 200 and lease.json()["call_id"] == call_id
    tail = (await finish(http, call_id, lease.json()["attempt_token"], "memory_refused")).json()
    assert (tail["state"], tail["outcome"], tail["detail"]) == ("failed", "unavailable", "memory_refused")
    assert tail["saver_released_at"] is not None
    receipt = (await http.get(f"/v1/calls/{call_id}/receipt", headers=CLIENT)).json()
    assert receipt["attempts"][0]["claim_timing"]["commit"]["total_us"] > 0
    assert (await call_claim(http, kind=healthy, accept_edits=True)).status_code == 204


@pytest.mark.parametrize("kind", ["ordinary", "check"])
@pytest.mark.parametrize(("preparation_charge", "can_claim"), [(0, False), (1 << 30, False), (3 << 30, True)])
async def test_edit_target_below_memory_floor_can_claim_if_preparation_can_yield(
    http,
    cache,
    kind: str,
    preparation_charge: int,
    can_claim: bool,
) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)

    async def claim_at_floor(worker_kind: str) -> httpx.Response:
        charge = preparation_charge if worker_kind == "ordinary" else 0
        report = replace(
            make_host_report("saver", mem_available=4 << 30, reserved=charge),
            preparation_charge=charge,
        )
        return await http.post(
            "/v1/call-work/claim",
            json={
                "tier": "standard",
                "worker": f"{worker_kind}-worker",
                "host": asdict(report),
                "kind": worker_kind,
                "host_workers": 32 if worker_kind == "check" else None,
                "accept_calls": True,
                "accept_edits": worker_kind == kind,
            },
            headers=WORKER,
        )

    if kind == "check":
        assert (await claim_at_floor("ordinary")).status_code == 204
    assert (await claim_at_floor(kind)).status_code == 204
    call_id = await start_call(http, edit_request(point, checkout))
    if can_claim:
        lease = await claim_at_floor(kind)
        assert lease.status_code == 200 and lease.json()["call_id"] == call_id
        return
    receipt = await http.get(f"/v1/calls/{call_id}/receipt", headers=CLIENT)
    assert receipt.status_code == 200 and receipt.json()["detail"] == "target_short"
    assert receipt.json()["attempts"] == []


@pytest.mark.parametrize("reason", _LOCAL_EDIT_REFUSALS)
async def test_edit_with_unavailable_local_sighting_can_claim_on_another_replica(
    http, replica, cache, coordinator: Coordinator, reason: str
) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    await report_unavailable_edit_target(http, coordinator, reason)
    await notify_backend(coordinator)
    assert (await call_claim(replica, accept_edits=True)).status_code == 204
    call_id = await start_call(http, edit_request(point, checkout))
    lease = await call_claim(replica, accept_edits=True)
    assert lease.status_code == 200 and lease.json()["call_id"] == call_id


async def test_edit_short_local_claim_leaves_call_available_on_another_replica(
    http, replica, cache, coordinator
) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    await notify_backend(coordinator)
    assert (await call_claim(replica, accept_edits=True)).status_code == 204
    call_id = await start_call(http, edit_request(point, checkout))
    assert (await call_claim(http, worker="source-worker", accept_edits=True, memory_short=True)).status_code == 204
    lease = await call_claim(replica, accept_edits=True)
    assert lease.status_code == 200 and lease.json()["call_id"] == call_id


@pytest.mark.parametrize("kind", ["ordinary", "check"])
@pytest.mark.parametrize("edit", [False, True])
async def test_finishing_call_worker_can_claim_the_next_edit(
    http, cache, coordinator: Coordinator, kind: str, edit: bool
) -> None:
    clock = coordinator.clock
    coordinator.clock = lambda: clock() - timedelta(seconds=20)
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    worker = "source-worker" if kind == "ordinary" else "check-worker"
    request = edit_request(point, checkout) if edit else point.request("proof") + f"checkout={checkout}\n"
    call_id = await start_call(http, request)
    lease = await call_claim(http, kind=kind, worker=worker, accept_edits=True)
    assert lease.status_code == 200 and lease.json()["call_id"] == call_id
    coordinator.clock = clock
    assert (await finish(http, call_id, lease.json()["attempt_token"], "failed")).status_code == 200
    next_id = await start_call(http, edit_request(point, checkout))
    receipt = await http.get(f"/v1/calls/{next_id}/receipt", headers=CLIENT)
    assert receipt.status_code == 409, receipt.text
    next_lease = await call_claim(http, kind=kind, worker=worker, accept_edits=True)
    assert next_lease.status_code == 200 and next_lease.json()["call_id"] == next_id


@pytest.mark.parametrize("kind", ["ordinary", "check"])
@pytest.mark.parametrize("goal_differences", [False, True])
@pytest.mark.parametrize("submit_before_finish", [False, True])
@pytest.mark.parametrize("registered", [False, True])
async def test_restored_edit_worker_can_claim_the_next_edit(
    http,
    cache,
    coordinator: Coordinator,
    kind: str,
    goal_differences: bool,
    submit_before_finish: bool,
    registered: bool,
) -> None:
    now = coordinator.clock()
    coordinator.clock = lambda: now
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    worker = "source-worker" if kind == "ordinary" else "check-worker"
    call_id = await start_call(http, edit_request(point, checkout))
    tier = "high" if kind == "ordinary" else "standard"
    lease = await call_claim(http, kind=kind, tier=tier, worker=worker, accept_edits=True, accept_goal_differences=True)
    assert lease.status_code == 200 and lease.json()["call_id"] == call_id
    token = lease.json()["attempt_token"]
    if registered:
        registration = {"input_key": input_key("edited"), "spec_sha256": spec("edited")}
        response = await http.post(
            f"{attempt_path(call_id, token)}/frames/0",
            json={"kind": "edit-build", "content": b64encode(json.dumps(registration).encode()).decode()},
            headers=WORKER,
        )
        assert response.is_success, response.text
    restarted = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    restarted.clock = coordinator.clock
    await restarted.record_startup()
    app = create_app(restarted, restarted.settings)
    async with httpx.AsyncClient(transport=Settled(app, restarted), base_url="http://coordinator.test") as after:
        sibling = "legacy-sibling" if kind == "ordinary" else "source-worker"
        assert (await call_claim(after, worker=sibling)).status_code == 204
        assert (await after.post(f"{attempt_path(call_id, token)}/heartbeat", headers=WORKER)).status_code == 200
        goal_format = "goal_differences=true\n" if goal_differences else ""
        request = edit_request(point, checkout) + goal_format
        next_id = await start_call(after, request) if submit_before_finish else None
        if next_id is not None:
            receipt = await after.get(f"/v1/calls/{next_id}/receipt", headers=CLIENT)
            assert receipt.status_code == 409, receipt.text
        assert (await finish(after, call_id, token, "failed")).status_code == 200
        if kind == "ordinary":
            assert dict(restarted.hosts.ordinary_workers("saver"))[worker].tiers == ("high", "standard")
        if next_id is None:
            next_id = await start_call(after, request)
            receipt = await after.get(f"/v1/calls/{next_id}/receipt", headers=CLIENT)
            assert receipt.status_code == 409, receipt.text
        next_lease = await call_claim(after, kind=kind, worker=worker, accept_edits=True, accept_goal_differences=True)
        assert next_lease.status_code == 200 and next_lease.json()["call_id"] == next_id


@pytest.mark.parametrize("kind", ["ordinary", "check"])
@pytest.mark.parametrize("evidence", ["report", "finished"])
async def test_edit_target_with_unknown_capability_after_restart(
    http,
    cache,
    coordinator: Coordinator,
    kind: str,
    evidence: str,
) -> None:
    now = coordinator.clock()
    coordinator.clock = lambda: now
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    worker = "source-worker" if kind == "ordinary" else "check-worker"
    if evidence == "finished":
        call_id = await start_call(http, edit_request(point, checkout))
        lease = await call_claim(http, kind=kind, worker=worker, accept_edits=True)
        assert lease.status_code == 200, lease.text
        assert (await finish(http, call_id, lease.json()["attempt_token"], "failed")).is_success
    restarted = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    restarted.clock = coordinator.clock
    await restarted.record_startup()
    async with httpx.AsyncClient(
        transport=Settled(create_app(restarted, restarted.settings), restarted),
        base_url="http://coordinator.test",
    ) as after:
        sibling = "legacy-sibling" if kind == "ordinary" else "source-worker"
        assert (await call_claim(after, worker=sibling)).status_code == 204
        if evidence == "report":
            assert (
                await after.post(
                    "/v1/work/report",
                    json={
                        "tier": "standard",
                        "worker": worker,
                        "kind": kind,
                        "host": asdict(make_host_report("saver")),
                        "idle": True,
                        "host_workers": 32 if kind == "check" else None,
                    },
                    headers=WORKER,
                )
            ).status_code == 204
        next_id = await start_call(after, edit_request(point, checkout))
        receipt = await after.get(f"/v1/calls/{next_id}/receipt", headers=CLIENT)
        assert receipt.status_code == 409, receipt.text
        next_lease = await call_claim(after, kind=kind, worker=worker, accept_edits=True)
        assert next_lease.status_code == 200 and next_lease.json()["call_id"] == next_id


@pytest.mark.parametrize("kind", ["ordinary", "check"])
@pytest.mark.parametrize("ending", ["late_result", "restored_draining"])
async def test_edit_admission_after_build_ends(
    http,
    cache,
    coordinator: Coordinator,
    kind: str,
    ending: str,
) -> None:
    clock = coordinator.clock
    if ending == "late_result":
        coordinator.clock = lambda: clock() - timedelta(seconds=20)
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout, checkpoint_target=True)
    worker = "source-worker" if kind == "ordinary" else "check-worker"
    if kind == "check":
        assert (await call_claim(http, worker="source-worker")).status_code == 204
        assert (await call_claim(http, kind=kind, worker=worker, accept_edits=True)).status_code == 204
    other = await submit_text(http, batch_text(["other"], theories={"other": "seed"}), checkout=checkout)
    leased = await claim(
        http,
        worker=worker,
        host=asdict(make_host_report("saver")),
        kind=kind,
        host_workers=32 if kind == "check" else None,
        accept_calls=True,
        accept_edits=True,
    )
    assert leased is not None and leased["batch_id"] == other
    token = leased["attempt_token"]
    if ending == "late_result":
        coordinator.clock = clock
        assert (await http.post(f"/v1/batches/{other}/cancel", headers=CLIENT)).is_success
        response = await complete(http, token, result("other", "failed", "unavailable"))
        assert response.is_success, response.text
        next_id = await start_call(http, edit_request(point, checkout))
        receipt = await http.get(f"/v1/calls/{next_id}/receipt", headers=CLIENT)
        assert receipt.status_code == 409, receipt.text
        next_lease = await call_claim(http, kind=kind, worker=worker, accept_edits=True)
        assert next_lease.status_code == 200 and next_lease.json()["call_id"] == next_id
    else:
        restarted = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
        await restarted.record_startup()
        async with httpx.AsyncClient(
            transport=Settled(create_app(restarted, restarted.settings), restarted),
            base_url="http://coordinator.test",
        ) as after:
            sibling = "legacy-sibling" if kind == "ordinary" else "source-worker"
            assert (await call_claim(after, worker=sibling)).status_code == 204
            cache.keys.add(ac_key("other"))
            response = await complete(after, token, result("other", "built"), draining=True)
            assert response.is_success, response.text
            next_id = await start_call(after, edit_request(point, checkout))
            receipt = await after.get(f"/v1/calls/{next_id}/receipt", headers=CLIENT)
            assert receipt.status_code == 200 and receipt.json()["detail"] == "target_draining", receipt.text


async def test_restored_high_only_finisher_cannot_take_standard_edits(http, cache, coordinator: Coordinator) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    other = await submit(http, ["other"])
    host = asdict(make_host_report("saver"))
    standard = await claim(http, worker="source-worker", host=host)
    assert standard is not None and standard["batch_id"] == other
    assert (await complete(http, standard["attempt_token"], result("other", "failed", "memory"))).is_success
    high = await claim(http, tier="high", worker="source-worker", host=host)
    assert high is not None and high["batch_id"] == other
    cache.keys.add(ac_key("other"))
    assert (await complete(http, high["attempt_token"], result("other", "built"))).is_success
    restarted = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    await restarted.record_startup()
    async with httpx.AsyncClient(
        transport=Settled(create_app(restarted, restarted.settings), restarted),
        base_url="http://coordinator.test",
    ) as after:
        assert (await call_claim(after, worker="legacy-sibling")).status_code == 204
        next_id = await start_call(after, edit_request(point, checkout))
        receipt = await after.get(f"/v1/calls/{next_id}/receipt", headers=CLIENT)
        assert receipt.status_code == 200 and receipt.json()["detail"] == "no_edit_worker", receipt.text


@pytest.mark.parametrize("kind", ["ordinary", "check"])
async def test_edit_restart_known_disk_quarantine_without_sightings(
    http, cache, coordinator: Coordinator, kind: str
) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    call_id = await start_call(http, edit_request(point, checkout))
    lease = await call_claim(http, kind=kind, accept_edits=True)
    assert lease.status_code == 200, lease.text
    restarted = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    await restarted.record_startup()
    async with httpx.AsyncClient(
        transport=Settled(create_app(restarted, restarted.settings), restarted),
        base_url="http://coordinator.test",
    ) as after:
        path = attempt_path(call_id, lease.json()["attempt_token"])
        response = await after.post(
            f"{path}/heartbeat", json={"host": asdict(make_host_report("saver", disk_free=1))}, headers=WORKER
        )
        assert response.status_code == 200, response.text
        next_id = await start_call(after, edit_request(point, checkout))
        receipt = await after.get(f"/v1/calls/{next_id}/receipt", headers=CLIENT)
        assert receipt.status_code == 200 and receipt.json()["detail"] == "target_quarantined", receipt.text


async def test_edit_down_target_refuses_with_only_local_listener(http, cache, coordinator: Coordinator) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    now = coordinator.clock() + timedelta(seconds=60)
    coordinator.clock = lambda: now
    async with asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(coordinator.calls.listen())
        try:
            await notify_backend(coordinator)
            call_id = await start_call(http, edit_request(point, checkout))
            receipt = await http.get(f"/v1/calls/{call_id}/receipt", headers=CLIENT)
            assert receipt.status_code == 200 and receipt.json()["detail"] == "target_down"
        finally:
            listener.cancel()


async def test_edit_ready_wake_passes_to_reconnecting_worker(coordinator: Coordinator) -> None:
    edit = ReadyCall(host="saver", call_id=uuid4(), goal_differences=False)
    async with asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(coordinator.calls.listen())
        try:
            await notify_backend(coordinator)
            with ExitStack() as replacement:
                with coordinator.calls.waiting(
                    make_host_report("saver"), "first", "check", accept_edits=True, accept_goal_differences=False
                ) as first:
                    async with coordinator.engine.begin() as conn:
                        await conn.execute(call_queries.NOTIFY_READY, {"payload": edit.model_dump_json()})
                    async with asyncio.timeout(2):
                        await first.future
                    second = replacement.enter_context(
                        coordinator.calls.waiting(
                            make_host_report("saver"),
                            "second",
                            "check",
                            accept_edits=True,
                            accept_goal_differences=False,
                        )
                    )
                assert second.future.done()
        finally:
            listener.cancel()


@pytest.mark.parametrize("pinned", [False, True])
async def test_proof_retries_its_target_after_a_missed_wake(coordinator: Coordinator, pinned: bool) -> None:
    coordinator.hosts.host_bases["saver"] = 32
    now = coordinator.clock()
    coordinator.clock = lambda: now
    hold_until = None if pinned else now + timedelta(milliseconds=500)
    ready = ReadyCall(host="saver", call_id=uuid4(), edit=False, hold_until=hold_until)
    async with asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(coordinator.calls.listen())
        try:
            await notify_backend(coordinator)
            with (
                coordinator.calls.waiting(
                    make_host_report("saver"), "target", "check", accept_edits=False, accept_goal_differences=False
                ) as target,
                coordinator.calls.waiting(
                    make_host_report("elsewhere"),
                    "foreign",
                    "ordinary",
                    accept_edits=False,
                    accept_goal_differences=False,
                ) as foreign,
            ):
                async with coordinator.engine.begin() as conn:
                    await conn.execute(call_queries.NOTIFY_READY, {"payload": ready.model_dump_json()})
                await asyncio.wait_for(target.future, timeout=2)
                target.begin_scan()
                target.finish_scan(None)
                await asyncio.wait_for(target.future, timeout=2)
                assert foreign.future.done() == (not pinned)
        finally:
            listener.cancel()


async def test_edit_ready_prefers_parked_waiter_over_scanning_waiter(coordinator: Coordinator) -> None:
    first_edit = ReadyCall(host="saver", call_id=uuid4(), goal_differences=False)
    second_edit = ReadyCall(host="saver", call_id=uuid4(), goal_differences=False)
    async with asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(coordinator.calls.listen())
        try:
            await notify_backend(coordinator)
            with (
                coordinator.calls.waiting(
                    make_host_report("saver"), "first", "check", accept_edits=True, accept_goal_differences=False
                ) as first,
                coordinator.calls.waiting(
                    make_host_report("saver"), "second", "ordinary", accept_edits=True, accept_goal_differences=False
                ) as second,
            ):
                async with coordinator.engine.begin() as conn:
                    await conn.execute(call_queries.NOTIFY_READY, {"payload": first_edit.model_dump_json()})
                async with asyncio.timeout(2):
                    await first.future
                first.begin_scan()
                async with coordinator.engine.begin() as conn:
                    await conn.execute(call_queries.NOTIFY_READY, {"payload": second_edit.model_dump_json()})
                async with asyncio.timeout(2):
                    await asyncio.wait((first.future, second.future), return_when=asyncio.FIRST_COMPLETED)
                assert second.future.done() and not first.future.done()
        finally:
            listener.cancel()


async def test_edit_ready_wakes_parked_worker_during_run_admission(http, cache, coordinator: Coordinator) -> None:
    await save_point(http, cache, "seed")
    await submit(http, ["run"], **{"class": "run"})
    coordinator.settings.run_floor = 1
    edit = ReadyCall(host="saver", call_id=uuid4(), goal_differences=False)
    async with asyncio.timeout(5), asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(coordinator.calls.listen())
        claiming = None
        try:
            await notify_backend(coordinator)
            async with coordinator.engine.begin() as blocker, coordinator.engine.connect() as observer:
                pid = await blocker.scalar(sa.select(sa.func.pg_backend_pid()))
                await observer.execution_options(isolation_level="AUTOCOMMIT")
                await blocker.execute(sa.text("SELECT pg_advisory_xact_lock(1752132706, 1)"))
                claiming = tasks.create_task(
                    call_claim(http, worker="run-worker", accept_edits=True, via_work=True, wait_s=20)
                )
                await blocked_by(observer, pid)
                with coordinator.calls.waiting(
                    make_host_report("saver"),
                    "parked",
                    "ordinary",
                    accept_edits=True,
                    accept_goal_differences=False,
                ) as parked:
                    async with coordinator.engine.begin() as conn:
                        await conn.execute(call_queries.NOTIFY_READY, {"payload": edit.model_dump_json()})
                    async with asyncio.timeout(1):
                        await parked.future
                    assert not claiming.done()
        finally:
            listener.cancel()
            if claiming is not None:
                claiming.cancel()


@pytest.mark.parametrize("sweep", [False, True])
async def test_edit_claim_deadline_expires_only_pending_calls(
    http, cache, coordinator: Coordinator, sweep: bool
) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    request = edit_request(point, checkout)
    active = await start_call(http, request)
    lease = await call_claim(http, accept_edits=True)
    assert lease.status_code == 200
    pending = await start_call(http, edit_request(point, checkout))
    if sweep:
        async with coordinator.engine.begin() as conn:
            await conn.execute(
                records.actions.update()
                .where(records.action_batch == UUID(pending))
                .values(ready_at=sa.func.now() - timedelta(seconds=1))
            )
        await coordinator.fail_overdue()
        receipt = await http.get(f"/v1/calls/{pending}/receipt", headers=CLIENT)
        assert receipt.status_code == 200 and receipt.json()["detail"] == "target_claim_timeout"
    async with asyncio.timeout(2):
        tail = (await follow(http, pending))[-1]
    assert (tail["state"], tail["outcome"], tail["detail"]) == ("failed", "unavailable", "target_claim_timeout")
    assert (await call_claim(http, "elsewhere", accept_edits=True)).status_code == 204
    assert (await call_claim(http, accept_edits=True)).status_code == 204
    assert (await http.get(f"/v1/calls/{active}/receipt", headers=CLIENT)).status_code == 409
    assert (await finish(http, active, lease.json()["attempt_token"], "memory_refused")).json()["state"] == "failed"


async def test_edit_claim_after_deadline_cannot_spill_to_another_host(http, cache, coordinator: Coordinator) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    call_id = await start_call(http, edit_request(point, checkout))
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            records.actions.update()
            .where(records.action_batch == UUID(call_id))
            .values(ready_at=sa.func.now() - timedelta(seconds=1))
        )
    assert (await call_claim(http, "elsewhere", accept_edits=True)).status_code == 204
    assert (await call_claim(http, accept_edits=True)).status_code == 204
    receipt = (await http.get(f"/v1/calls/{call_id}/receipt", headers=CLIENT)).json()
    assert receipt["outcome"] == "unavailable" and receipt["detail"] == "target_claim_timeout"
    assert receipt["attempts"] == []


async def test_edit_target_claim_rechecks_deadline_after_row_lock(http, cache, coordinator: Coordinator) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    call_id = await start_call(http, edit_request(point, checkout))
    async with asyncio.timeout(3), asyncio.TaskGroup() as tasks:
        async with lock_call(coordinator, call_id) as (observer, blocker):
            claiming = tasks.create_task(call_claim(http, accept_edits=True))
            await blocked_by(observer, blocker)
            now = coordinator.clock() + timedelta(seconds=1)
            coordinator.clock = lambda: now
    assert claiming.result().status_code == 204
    receipt = (await http.get(f"/v1/calls/{call_id}/receipt", headers=CLIENT)).json()
    assert receipt["outcome"] == "unavailable" and receipt["attempts"] == []


async def test_edit_target_claim_rechecks_check_budget_after_row_lock(http, cache, coordinator: Coordinator) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    call_id = await start_call(http, edit_request(point, checkout))
    async with asyncio.timeout(3), asyncio.TaskGroup() as tasks:
        async with lock_call(coordinator, call_id) as (observer, blocker):
            claiming = tasks.create_task(call_claim(http, kind="check", accept_edits=True))
            await blocked_by(observer, blocker)
            response = await http.post(
                "/v1/work/report",
                json={
                    "tier": "standard",
                    "worker": "short-check-budget",
                    "host": asdict(make_host_report("saver", memory_short=True)),
                    "kind": "check",
                    "host_workers": 32,
                },
                headers=WORKER,
            )
            assert response.status_code == 204
    assert claiming.result().status_code == 204
    lease = await call_claim(http, accept_edits=True)
    assert lease.status_code == 200 and lease.json()["call_id"] == call_id


@pytest.mark.parametrize("kind", ["ordinary", "check"])
async def test_edit_target_claim_rechecks_shared_disk_after_row_lock(
    http, cache, coordinator: Coordinator, kind: str
) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    call_id = await start_call(http, edit_request(point, checkout))
    async with asyncio.timeout(3), asyncio.TaskGroup() as tasks:
        async with lock_call(coordinator, call_id) as (observer, blocker):
            claiming = tasks.create_task(call_claim(http, kind=kind, accept_edits=True))
            await blocked_by(observer, blocker)
            response = await http.post(
                "/v1/work/report",
                json={
                    "tier": "standard",
                    "worker": "disk-short",
                    "host": asdict(make_host_report("saver", disk_free=1)),
                    "kind": "check" if kind == "ordinary" else "ordinary",
                    "host_workers": 32,
                },
                headers=WORKER,
            )
            assert response.status_code == 204
    assert claiming.result().status_code == 204
    assert coordinator.hosts.quarantine("saver", coordinator.clock, kind="ordinary") == "disk"
    assert coordinator.hosts.quarantine("saver", coordinator.clock, kind="check") == "disk"
    receipt = await http.get(f"/v1/calls/{call_id}/receipt", headers=CLIENT)
    assert receipt.status_code == 200 and receipt.json()["detail"] == "target_quarantined"


@pytest.mark.parametrize("short_check", ["none", "budget", "waiter"])
async def test_edit_ready_wakes_one_compatible_worker_on_target_across_replicas(
    http,
    replica,
    cache,
    coordinator: Coordinator,
    short_check: str,
) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "seed", checkout=checkout)
    replica_listener = await notify_backend(coordinator)
    async with asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(coordinator.calls.listen())
        claims: list[asyncio.Task[httpx.Response]] = []
        scans = 0

        def count_scans(_conn, _cursor, _statement, _parameters, context, _executemany):
            nonlocal scans
            if context.compiled is not None and context.compiled.statement is call_queries.CALLS_READY:
                scans += 1

        sa.event.listen(coordinator.engine.sync_engine, "before_cursor_execute", count_scans)
        try:
            await notify_backend(coordinator, previous=replica_listener)
            workers = (
                ("target-check", "saver", "check", True),
                ("target-ordinary", "saver", "ordinary", True),
                ("target-legacy", "saver", "ordinary", False),
                ("foreign-check", "elsewhere", "check", True),
                ("foreign-ordinary", "elsewhere", "ordinary", True),
            )
            if short_check == "waiter":
                workers = (("short-check", "saver", "check", True), *workers)
            for worker, host, kind, capable in workers:
                claims.append(
                    tasks.create_task(
                        http.post(
                            "/v1/work/claim",
                            json={
                                "tier": "standard",
                                "worker": worker,
                                "host": asdict(make_host_report(host, memory_short=worker == "short-check")),
                                "kind": kind,
                                "host_workers": 32 if kind == "check" else None,
                                "wait_s": 20,
                                "accept_calls": True,
                                "accept_edits": capable,
                            },
                            headers=WORKER,
                        )
                    )
                )
                if worker == "short-check":
                    await wait_until(lambda: len(coordinator.claim_waiters) == 1, timeout=3)
            await wait_until(lambda: len(coordinator.claim_waiters) == len(claims), timeout=3)
            if short_check == "budget":
                assert (await call_claim(http, kind="check", memory_short=True, accept_edits=True)).status_code == 204
                await wait_until(lambda: len(coordinator.claim_waiters) == len(claims), timeout=3)
            scans = 0
            call_id = await start_call(replica, edit_request(point, checkout))
            winner = 0 if short_check == "none" else 1
            response = await asyncio.wait_for(claims[winner], timeout=2)
            assert response.status_code == 200, response.text
            assert response.json()["call_id"] == call_id and not response.json()["off_host"]
            assert all(not claim.done() for index, claim in enumerate(claims) if index != winner)
            assert scans == 1
        finally:
            sa.event.remove(coordinator.engine.sync_engine, "before_cursor_execute", count_scans)
            listener.cancel()
            for claim in claims:
                if not claim.done():
                    claim.cancel()


async def test_an_inflight_run_is_joined_by_another_submit_a_run_and_a_call(http, point, cache) -> None:
    async def run_batch(body: str) -> str:
        reply = await http.post("/v1/batches?class=run&join=true", content=body, headers=CLIENT)
        assert reply.status_code == 201, reply.text
        return reply.json()["batch_id"]

    for name in ("one", "two"):
        cache.publish_run(name, "piece", sha256(name.encode()).hexdigest())
    composing = batch_text(["combine"]) + "".join(f"run-input {input_key(name)} piece\n" for name in ("one", "two"))
    leader, duplicate = await asyncio.gather(run_batch(composing), run_batch(composing))
    lease = await claim(http)
    assert lease is not None and lease["theory"] == "pkg:combine"
    follower = duplicate if lease["batch_id"] == leader else leader
    assert (await batch(http, follower))["actions"][0]["state"] == "waiting"
    key = input_key("combine")
    child = await run_batch(batch_text(["consumer"]) + f"run-input {key} piece\n")
    request = (
        point.request("producer-files")
        + f"producer-data={key} piece data.bin\nproducer-module={key} piece Solver.uo\n"
        + f"producer-read-only={key} piece library.pmo\n"
    )
    call_id = await start_call(http, request)
    cache.publish_run("combine", "piece", sha256(b"expired bytes").hexdigest())
    cache.stale_run_outputs[ac_key("combine")] = cache.run_outputs[ac_key("combine")]
    digest = sha256(b"the producer's bytes").hexdigest()
    cache.publish_run("combine", "piece", digest)
    assert await claim(http) is None
    assert (await call_claim(http)).status_code == 204

    assert (await complete(http, lease["attempt_token"], result("combine", "built"))).is_success
    joined = (await batch(http, follower))["actions"][0]
    assert (joined["state"], joined["attempts"]) == ("done", 0)
    next_run = await claim(http)
    assert next_run is not None and next_run["batch_id"] == child
    call = await call_claim(http)
    assert call.status_code == 200
    assert call.json()["call_id"] == call_id
    files = call.json()["request"].splitlines()
    assert f"data={digest} data.bin" in files
    assert f"module={digest} Solver.uo" in files
    assert f"read-only={digest} library.pmo" in files
    assert not any(line.startswith("producer-") for line in files)
    assert await start_call(http, request) == call_id


async def test_cancelled_producer_hands_off_to_one_follower(http, point, cache) -> None:
    params = {"class": "run", "join": "true"}
    leader = await submit(http, ["producer"], **params)
    first = await claim(http)
    assert first is not None and first["batch_id"] == leader
    followers = [await submit(http, ["producer"], **params) for _ in range(2)]
    call_id = await start_call(http, point.request("handoff") + f"producer-data={input_key('producer')} piece p\n")

    assert (await http.post(f"/v1/batches/{leader}/cancel", headers=CLIENT)).is_success
    lease = await claim(http)
    assert lease is not None and lease["batch_id"] in followers
    assert await claim(http) is None
    assert (await call_claim(http)).status_code == 204

    cache.publish_run("producer", "piece", sha256(b"piece").hexdigest())
    assert (await complete(http, lease["attempt_token"], result("producer", "built"))).is_success
    actions = [(await batch(http, follower))["actions"][0] for follower in followers]
    assert sorted((action["state"], action["attempts"]) for action in actions) == [("done", 0), ("done", 1)]
    assert (await call_claim(http)).json()["call_id"] == call_id


async def test_joined_run_reports_the_producers_failure(http: httpx.AsyncClient) -> None:
    params = {"class": "run", "join": "true"}
    await submit(http, ["producer"], **params)
    lease = await claim(http)
    assert lease is not None
    follower = await submit(http, ["producer"], **params)
    record = result("producer", "failed", "script", detail="script failed", log=f"{'a' * 64} 12")
    assert (await complete(http, lease["attempt_token"], record)).is_success
    action = (await batch(http, follower))["actions"][0]
    assert (action["state"], action["last_failure"], action["failure_detail"], action["log_sha256"]) == (
        "failed",
        "script",
        "script failed",
        "a" * 64,
    )
    assert action["attempts"] == 0


async def test_completed_producers_confirmed_cache_miss_fails_waiting_call(http, point, cache, coordinator) -> None:
    await submit(http, ["producer"], **{"class": "run", "join": "true"})
    lease = await claim(http)
    assert lease is not None
    cache.publish_run("producer", "piece", sha256(b"piece").hexdigest())
    assert (await complete(http, lease["attempt_token"], result("producer", "built"))).is_success
    key = ac_key("producer")
    cache.run_outputs.pop(key)
    cache.broken.add(key)
    call_id = await start_call(http, point.request("evicted") + f"producer-data={input_key('producer')} piece p\n")
    assert (await batch(http, call_id))["state"] == "running"
    cache.broken.remove(key)
    await coordinator.sweep()
    await coordinator.released()
    assert (await batch(http, call_id))["state"] == "failed"
    frames = await follow(http, call_id)
    assert frames[-1]["outcome"] == "unavailable"


async def take_call(http: httpx.AsyncClient, call_id: str, host: str = "saver", *, kind: str = "ordinary") -> str:
    response = await call_claim(http, host, kind=kind)
    assert response.status_code == 200, response.text
    assert response.json()["call_id"] == call_id
    return response.json()["attempt_token"]


def attempt_path(call_id: str, attempt: str) -> str:
    return f"/v1/call-work/{call_id}/{attempt}"


async def send_frame(http: httpx.AsyncClient, call_id: str, attempt: str, seq: int) -> httpx.Response:
    return await http.post(
        f"{attempt_path(call_id, attempt)}/frames/{seq}",
        json={"kind": "candidate", "content": "cHJvb2Y="},
        headers=WORKER,
    )


async def finish(
    http: httpx.AsyncClient,
    call_id: str,
    attempt: str,
    outcome: str = "done",
    *,
    phase_ms: dict[str, int] | None = None,
) -> httpx.Response:
    body = {"outcome": outcome}
    if phase_ms is not None:
        return await http.post(
            f"{attempt_path(call_id, attempt)}/finish", json={**body, "phase_ms": phase_ms}, headers=WORKER
        )
    return await http.post(f"{attempt_path(call_id, attempt)}/finish", json=body, headers=WORKER)


async def collect(http: httpx.AsyncClient, call_id: str, cursor: int) -> httpx.Response:
    return await http.post(f"/v1/calls/{call_id}/collect", json={"cursor": cursor}, headers=CLIENT)


async def follow(http: httpx.AsyncClient, call_id: str, cursor: int = 0) -> list[dict]:
    response = await http.get(f"/v1/calls/{call_id}/follow", params={"cursor": cursor}, headers=CLIENT)
    response.raise_for_status()
    return [json.loads(line) for line in response.text.splitlines() if line]


async def expire(coordinator: Coordinator, attempt: str, *, previous_image: bool, sweep: bool = True) -> None:
    async with coordinator.engine.begin() as conn:
        params = {"token": UUID(attempt)}
        if previous_image:
            await conn.execute(sa.text("DELETE FROM leases WHERE attempt_token = :token"), params)
            await conn.execute(
                sa.text("UPDATE attempts SET ended_at = now(), outcome = 'revoked' WHERE attempt_token = :token"),
                params,
            )
        else:
            await conn.execute(
                sa.text("UPDATE leases SET expires_at = now() - interval '1 second' WHERE attempt_token = :token"),
                params,
            )
    if sweep:
        await coordinator.expire_leases()


@asynccontextmanager
async def lock_call(coordinator: Coordinator, call_id: str) -> AsyncIterator[tuple[AsyncConnection, int]]:
    async with coordinator.engine.begin() as lock, coordinator.engine.connect() as conn:
        observer = await conn.execution_options(isolation_level="AUTOCOMMIT")
        await lock.execute(sa.text("SELECT id FROM batches WHERE id = :id FOR NO KEY UPDATE"), {"id": UUID(call_id)})
        blocker = await lock.scalar(sa.select(sa.func.pg_backend_pid()))
        yield observer, blocker


async def test_remote_follower_gets_results_during_a_call_and_after_listener_reconnect(
    http, replica, point, coordinator: Coordinator
) -> None:
    call_id = await start_call(http, point.request("follow"))
    attempt = await take_call(http, call_id)
    pid = await notify_backend(coordinator)
    async with replica.stream("GET", f"/v1/calls/{call_id}/follow", headers=CLIENT) as stream:
        assert stream.status_code == 200
        lines = stream.aiter_lines()
        assert await anext(lines) == ""
        assert (await send_frame(http, call_id, attempt, 0)).json() == {"cursor": 1}
        async with asyncio.timeout(2):
            assert json.loads(await anext(lines))["frame"]["content"] == "cHJvb2Y="

        async with coordinator.engine.begin() as conn:
            assert await conn.scalar(sa.select(sa.func.pg_terminate_backend(pid)))
        assert (await send_frame(http, call_id, attempt, 1)).json() == {"cursor": 2}
        assert await notify_backend(coordinator, previous=pid) != pid
        async with asyncio.timeout(2):
            assert json.loads(await anext(lines))["cursor"] == 2
        assert (await finish(http, call_id, attempt)).json()["state"] == "done"
        async with asyncio.timeout(2):
            assert json.loads(await anext(lines))["state"] == "done"


async def test_result_channel_carries_only_call_ids_to_older_listeners(
    http: httpx.AsyncClient,
    point: Point,
    coordinator: Coordinator,
) -> None:
    dsn = coordinator.engine.url.set(drivername="postgresql").render_as_string(hide_password=False)
    conn = await asyncpg.connect(dsn)
    received: asyncio.Queue[str] = asyncio.Queue()
    try:
        await conn.add_listener("holbuild_call_results", lambda _c, _pid, _ch, payload: received.put_nowait(payload))
        call_id = await start_call(http, point.request("legacy-result-listener"))
        attempt = await take_call(http, call_id)
        assert (await send_frame(http, call_id, attempt, 0)).json() == {"cursor": 1}
        assert await asyncio.wait_for(received.get(), timeout=2) == call_id
    finally:
        await conn.close()


async def test_quiet_follow_uses_the_keepalive_interval(
    http: httpx.AsyncClient,
    point: Point,
    coordinator: Coordinator,
) -> None:
    coordinator.settings.events_keepalive_seconds = 0.02
    coordinator.settings.events_fallback_seconds = 60
    call_id = UUID(await start_call(http, point.request("quiet-follow")))
    async with aclosing(coordinator.calls.follow(call_id, 0)) as stream:
        assert await anext(stream) is None
        async with asyncio.timeout(2):
            assert await anext(stream) is None


async def test_build_follow_rejects_call_ids_with_retained_frames(http, point) -> None:
    call_id = await start_call(http, point.request("build-follow"))
    attempt = await take_call(http, call_id)
    (await send_frame(http, call_id, attempt, 0)).raise_for_status()
    (await finish(http, call_id, attempt)).raise_for_status()
    assert (await http.get(f"/v1/batches/{call_id}/follow", headers=CLIENT)).status_code == 404
    (await collect(http, call_id, 1)).raise_for_status()
    assert (await http.get(f"/v1/batches/{call_id}/follow", headers=CLIENT)).status_code == 404


@pytest.mark.parametrize("previous_image", [False, True], ids=["expiry", "rollback-expiry"])
async def test_invocation_retries_join_and_frames_survive_expired_and_replaced_attempts(
    http, replica, point, coordinator: Coordinator, previous_image: bool
) -> None:
    req = point.request("retry")
    first, second = await asyncio.gather(start_call(http, req), start_call(replica, req))
    assert first == second
    original = await take_call(http, first)
    malformed = await http.post(
        f"{attempt_path(first, original)}/frames/0",
        json={"kind": "candidate", "content": "???"},
        headers=WORKER,
    )
    assert malformed.status_code == 422
    assert await start_call(replica, req) == first
    conflict = await replica.post("/v1/calls", content=req.replace("Solver.enter", "Solver.other"), headers=CLIENT)
    assert conflict.status_code == 409 and conflict.json()["detail"] == "invocation_conflict"
    assert (await call_claim(replica)).status_code == 204

    await expire(coordinator, original, previous_image=previous_image, sweep=False)
    assert (await finish(replica, first, original, "failed")).json()["state"] == "running"
    await coordinator.expire_leases()
    assert (await send_frame(replica, first, original, 0)).json() == {"cursor": 1}
    stale = (await finish(replica, first, original, "failed")).json()
    assert stale["state"] == "running" and stale["cursor"] == 1
    async with asyncio.timeout(5), asyncio.TaskGroup() as tasks:
        async with lock_call(coordinator, first) as (observer, blocker):
            claim_work = tasks.create_task(call_claim(http, worker="replacement@abc123"))
            placer = await blocked_by(observer, blocker)
            append = tasks.create_task(send_frame(replica, first, original, 1))
            await blocked_by(observer, placer)
    claim_reply = claim_work.result()
    assert claim_reply.status_code == 200 and claim_reply.json()["call_id"] == first
    replacement = claim_reply.json()["attempt_token"]
    assert replacement != original
    assert append.result().json() == {"cursor": 2}
    assert (await send_frame(http, first, original, 1)).json() == {"cursor": 2}
    assert (await finish(replica, first, original, phase_ms={"call-replay": 999})).json()["state"] == "running"
    assert (await send_frame(http, first, replacement, 0)).json() == {"cursor": 3}
    phases = {"call-start-hol": 120, "call-load-modules": 18}
    assert (await finish(http, first, replacement, phase_ms=phases)).json()["state"] == "done"
    assert (await finish(replica, first, replacement, phase_ms={"call-replay": 999})).json()["cursor"] == 3
    assert (await http.post(f"{attempt_path(first, replacement)}/heartbeat", headers=WORKER)).status_code == 409

    rows = await follow(replica, first, 1)
    assert [row["cursor"] for row in rows] == [2, 3, 3]
    assert [row["attempt_token"] for row in rows[:-1]] == [original, replacement]
    assert rows[-1]["phase_ms"] == phases
    batch = await http.get(f"/v1/batches/{first}", headers=CLIENT)
    [action] = batch.json()["actions"]
    assert (action["attempts"], action["worker"]) == (2, "replacement@abc123")
    assert datetime.fromisoformat(rows[-1]["ready_at"]) <= datetime.fromisoformat(action["last_claimed_at"])


async def test_disconnected_worker_does_not_take_a_call_while_waiting_for_its_lock(
    http, point, coordinator: Coordinator
) -> None:
    call_id = await start_call(http, point.request("disconnected-worker"))
    gone = asyncio.Event()

    async def disconnected() -> bool:
        return gone.is_set()

    async with asyncio.timeout(5), asyncio.TaskGroup() as tasks:
        async with lock_call(coordinator, call_id) as (observer, blocker):
            claim_work = tasks.create_task(
                coordinator.calls.claim(
                    make_host_report("saver"),
                    ["standard"],
                    "disconnected-worker",
                    "ordinary",
                    disconnected,
                )
            )
            await blocked_by(observer, blocker)
            gone.set()

    assert claim_work.result() is None
    await take_call(http, call_id)


async def test_draining_check_worker_leaves_the_call_for_its_sibling(
    http: httpx.AsyncClient,
    point: Point,
    coordinator: Coordinator,
) -> None:
    call_id = await start_call(http, point.request("draining-check"))
    report = {"tier": "standard", "host": asdict(make_host_report("saver")), "kind": "check", "host_workers": 32}
    sibling = await http.post("/v1/work/report", json={**report, "worker": "sibling", "idle": True}, headers=WORKER)
    assert sibling.status_code == 204
    async with asyncio.timeout(5), asyncio.TaskGroup() as tasks:
        async with lock_call(coordinator, call_id) as (observer, blocker):
            claiming = tasks.create_task(call_claim(http, kind="check", worker="departing"))
            await blocked_by(observer, blocker)
            drained = await http.post(
                "/v1/work/report",
                json={**report, "worker": "departing", "draining": True},
                headers=WORKER,
            )
            assert drained.status_code == 204
    assert claiming.result().status_code == 204
    sibling = await call_claim(http, kind="check", worker="sibling")
    assert sibling.status_code == 200 and sibling.json()["call_id"] == call_id


async def test_call_lease_rejects_ordinary_completion(http: httpx.AsyncClient, point: Point) -> None:
    request = point.request("wrong-completion-route")
    call_id = await start_call(http, request)
    attempt = await take_call(http, call_id)
    digest = sha256(request.encode()).hexdigest()
    record = f"holbuild-action-result-v1\nspec={digest}\nstatus=failed\nfailure=memory_refused\nwall-ms=10\n"
    assert (await complete(http, attempt, record)).status_code == 409
    heartbeat = await http.post(f"{attempt_path(call_id, attempt)}/heartbeat", headers=WORKER)
    assert heartbeat.status_code == 200
    assert (await send_frame(http, call_id, attempt, 0)).json() == {"cursor": 1}
    assert (await finish(http, call_id, attempt)).json()["state"] == "done"


async def test_call_lease_rejects_ordinary_heartbeat(http: httpx.AsyncClient, point: Point) -> None:
    call_id = await start_call(http, point.request("wrong-heartbeat-route"))
    attempt = await take_call(http, call_id)
    assert (await http.post(f"/v1/work/{attempt}/heartbeat", headers=WORKER)).status_code == 409
    assert (await http.post(f"{attempt_path(call_id, attempt)}/heartbeat", headers=WORKER)).status_code == 200


async def test_call_leases_ignore_ordinary_outline_and_publication(
    http: httpx.AsyncClient,
    point: Point,
    coordinator: Coordinator,
) -> None:
    call_id = await start_call(http, point.request("wrong-build-hints"))
    attempt = await take_call(http, call_id)
    assert (await http.post(f"/v1/work/{attempt}/outlined", headers=WORKER)).status_code == 204
    assert (await http.post(f"/v1/work/{attempt}/published", json={"ok": True}, headers=WORKER)).status_code == 204
    async with coordinator.engine.connect() as conn:
        stamps = await conn.execute(
            sa.text("SELECT outlined_at, published_at FROM attempts WHERE attempt_token = :token"),
            {"token": UUID(attempt)},
        )
        assert stamps.one() == (None, None)


async def test_delayed_call_heartbeat_preserves_a_new_lease(http, point, coordinator: Coordinator, monkeypatch) -> None:
    call_id = await start_call(http, point.request("delayed-heartbeat"))
    lease = await call_claim(http, worker="same-worker")
    assert lease.status_code == 200
    token = lease.json()["attempt_token"]
    await submit(http, ["new-build"])
    started, resume = asyncio.Event(), asyncio.Event()
    stop_requested = coordinator.calls.stop_requested

    async def delayed_stop(call_id: UUID, attempt_token: UUID) -> bool:
        started.set()
        await resume.wait()
        return await stop_requested(call_id, attempt_token)

    monkeypatch.setattr(coordinator.calls, "stop_requested", delayed_stop)
    async with asyncio.timeout(5), asyncio.TaskGroup() as tasks:
        heartbeat = tasks.create_task(http.post(f"{attempt_path(call_id, token)}/heartbeat", headers=WORKER))
        await started.wait()
        new = await coordinator.claim(["standard"], "same-worker")
        assert new is not None
        resume.set()
    assert heartbeat.result().status_code == 200
    assert (await http.post(f"/v1/work/{new.attempt_token}/heartbeat", headers=WORKER)).status_code == 200


@pytest.mark.parametrize("healthy", [False, True])
@pytest.mark.parametrize("latest_kind", ["ordinary", "check"])
async def test_proof_call_uses_the_freshest_saver_memory_report(
    http: httpx.AsyncClient,
    cache: FakeCache,
    coordinator: Coordinator,
    latest_kind: WorkerKind,
    healthy: bool,
) -> None:
    now = coordinator.clock() - timedelta(seconds=120)
    coordinator.clock = lambda: now
    point = await save_point(http, cache, "point")
    now += timedelta(seconds=120)
    previous: WorkerKind = "check" if latest_kind == "ordinary" else "ordinary"
    coordinator.report_worker(
        "saver",
        previous,
        ["standard"],
        kind=previous,
        host_report=make_host_report("saver", mem_available=(2 if healthy else 40) << 30),
    )
    now += timedelta(milliseconds=1)
    coordinator.report_worker("saver", "check", ["standard"], kind="check", host_workers=32)
    coordinator.report_worker(
        "saver",
        latest_kind,
        ["standard"],
        kind=latest_kind,
        host_report=make_host_report("saver", mem_available=(40 if healthy else 2) << 30),
    )

    call_id = await start_call(http, point.request("fresh-memory"))
    away = await call_claim(http, "elsewhere")
    if healthy:
        assert away.status_code == 204
        await take_call(http, call_id, kind="check")
    else:
        assert away.status_code == 200 and away.json()["call_id"] == call_id and away.json()["off_host"]


async def test_parked_check_worker_releases_call_on_a_newer_short_report(
    http: httpx.AsyncClient,
    point: Point,
    coordinator: Coordinator,
) -> None:
    now = coordinator.clock() - timedelta(minutes=1)
    coordinator.clock = lambda: now
    listener = asyncio.create_task(coordinator.calls.listen())
    saver = None
    try:
        await notify_backend(coordinator)
        saver = asyncio.create_task(
            call_claim(
                http,
                kind="check",
                worker="checking",
                via_work=True,
                wait_s=20,
            )
        )
        await wait_until(lambda: any(w.worker == "checking" for w in coordinator.claim_waiters), timeout=3)
        first = next(w for w in coordinator.claim_waiters if w.worker == "checking")
        now += timedelta(seconds=4)
        coordinator.report_host(make_host_report("saver", mem_available=2 << 30))
        call_id = await start_call(http, point.request("parked-check-reading"))
        await wait_until(
            lambda: saver.done() or any(w.worker == "checking" and w != first for w in coordinator.claim_waiters),
            timeout=3,
        )
        assert not saver.done()
        away = await call_claim(http, "away")
        assert away.status_code == 200 and away.json()["call_id"] == call_id and away.json()["off_host"]
    finally:
        listener.cancel()
        if saver is not None:
            saver.cancel()
            await asyncio.gather(saver, return_exceptions=True)
        await asyncio.gather(listener, return_exceptions=True)


async def test_expired_call_holds_for_the_saver_again(http, point, coordinator: Coordinator) -> None:
    call_id = await start_call(http, point.request("fresh-saver-hold"))
    attempt = await take_call(http, call_id)
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            sa.text("UPDATE actions SET ready_at = now() - interval '2 seconds' WHERE batch_id = :id"),
            {"id": UUID(call_id)},
        )
    now = coordinator.clock()
    coordinator.clock = lambda: now
    await expire(coordinator, attempt, previous_image=False)
    assert (await call_claim(http, "other-host")).status_code == 204
    await take_call(http, call_id)


async def test_cross_process_collection_returns_the_cursor_of_a_concurrent_late_commit(
    http, replica, point, coordinator: Coordinator
) -> None:
    call_id = await start_call(http, point.request("collect-race"))
    attempt = await take_call(http, call_id)
    assert (await send_frame(http, call_id, attempt, 0)).json() == {"cursor": 1}
    assert (await finish(http, call_id, attempt)).json()["cursor"] == 1

    async with asyncio.timeout(5), asyncio.TaskGroup() as tasks:
        async with lock_call(coordinator, call_id) as (observer, blocker):
            append = tasks.create_task(send_frame(replica, call_id, attempt, 1))
            writer = await blocked_by(observer, blocker)
            acknowledgement = tasks.create_task(collect(http, call_id, 1))
            await blocked_by(observer, writer)
    assert append.result().json() == {"cursor": 2}
    assert acknowledgement.result().json() == {"cursor": 2, "collected": False}
    assert (await follow(replica, call_id, 1))[0]["attempt_token"] == attempt

    assert (await collect(http, call_id, 2)).json() == {"cursor": 2, "collected": True}
    assert (await collect(replica, call_id, 2)).json() == {"cursor": 2, "collected": True}
    refused = await send_frame(replica, call_id, attempt, 2)
    assert refused.status_code == 410 and refused.json()["detail"] == "call_collected"
    assert await start_call(replica, point.request("collect-race")) == call_id
    assert (await call_claim(http)).status_code == 204
    assert (await http.get("/v1/calls/metrics", headers=CLIENT)).json()["result_rows"] == 0
    assert (await follow(http, call_id))[0]["collected"]
    assert (await http.get(f"/v1/batches/{call_id}", headers=CLIENT)).json()["state"] == "done"


async def test_retention_keeps_results_over_an_hour_and_sweep_releases_pins(
    http, point, coordinator: Coordinator
) -> None:
    call_id = await start_call(http, point.request("retention"))
    attempt = await take_call(http, call_id)
    await send_frame(http, call_id, attempt, 0)
    await finish(http, call_id, attempt)
    gone = str(uuid4())
    params = {"call_ids": [call_id, gone]}
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            sa.text(
                "UPDATE batches SET created_at = now() - interval '2 hours', ended_at = now() - interval '2 hours'"
            ),
        )
    await coordinator.delete_expired()
    assert (await follow(http, call_id))[0]["type"] == "frame"
    assert (await http.post("/v1/call-work/pins", json=params, headers=WORKER)).json() == {"release": [gone]}

    async with coordinator.engine.begin() as conn:
        await conn.execute(sa.text("UPDATE batches SET created_at = now() - interval '8 days'"))
    await coordinator.delete_expired()
    assert (await http.get(f"/v1/calls/{call_id}/follow", headers=CLIENT)).status_code == 404
    assert (await http.get("/v1/calls/metrics", headers=CLIENT)).json()["result_rows"] == 0
    assert (await http.post("/v1/call-work/pins", json=params, headers=WORKER)).json() == {"release": [call_id, gone]}


@pytest.mark.parametrize("field", ["file", "deps"])
@pytest.mark.parametrize("replace_handle", [False, True])
async def test_a_stale_identity_is_refused_before_submit(http, point, field: str, replace_handle: bool) -> None:
    changed = {field: "c" * 64}
    selector = replace(point, **changed) if replace_handle else point
    response = await http.post("/v1/calls", content=selector.request("stale", **changed), headers=CLIENT)
    assert response.status_code == 409 and response.json()["detail"] == "stale_handle"
    counts = (await http.get("/v1/calls/metrics", headers=CLIENT)).json()
    assert counts["stale_handle"] == 0 and counts["stale_submissions"] == 1


async def test_a_handle_without_a_lease_counts_as_a_stale_submission(http, point) -> None:
    request = point.request("legacy-handle").replace(f"\tlease={point.attempt}", "")
    response = await http.post("/v1/calls", content=request, headers=CLIENT)
    assert response.status_code == 409 and response.json()["detail"] == "stale_handle"
    counts = (await http.get("/v1/calls/metrics", headers=CLIENT)).json()
    assert counts["stale_handle"] == 0 and counts["stale_submissions"] == 1


async def forget_point(coordinator: Coordinator, point: Point) -> None:
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            sa.text("UPDATE actions SET display_timings = display_timings - :lease WHERE batch_id = :batch"),
            {"lease": point.attempt, "batch": UUID(point.batch)},
        )


async def test_placement_revalidates_the_anchor_and_records_a_stale_call(http, point, coordinator: Coordinator) -> None:
    call_id = await start_call(http, point.request("stale-placement"))
    await forget_point(coordinator, point)
    assert (await call_claim(http)).status_code == 204
    assert (await follow(http, call_id))[0]["outcome"] == "stale_handle"
    counts = (await http.get("/v1/calls/metrics", headers=CLIENT)).json()
    assert counts["stale_handle"] == 1 and counts["stale_submissions"] == 0


@pytest.mark.parametrize("cancel_resource", ["calls", "batches"])
async def test_memory_refusal_releases_the_target_and_cancel_waits_for_the_drain(
    http,
    point,
    coordinator: Coordinator,
    cancel_resource: str,
) -> None:
    now = coordinator.clock()
    coordinator.clock = lambda: now
    assert (await call_claim(http, kind="check")).status_code == 204
    call_id = await start_call(http, point.request("off-host"))
    assert (await call_claim(http, "elsewhere", tier="high")).status_code == 204
    assert (await call_claim(http, "saver", kind="check", memory_short=True)).status_code == 204
    attempt = await take_call(http, call_id, "elsewhere")
    assert (await http.post(f"/v1/{cancel_resource}/{call_id}/cancel", headers=CLIENT)).json()["state"] == "running"
    assert (await http.post(f"{attempt_path(call_id, attempt)}/heartbeat", headers=WORKER)).json()["stop"]
    assert (await send_frame(http, call_id, attempt, 0)).json() == {"cursor": 1}
    assert (await finish(http, call_id, attempt)).json()["state"] == "cancelled"
    await collect(http, call_id, 1)
    assert (await http.post("/v1/call-work/pins", json={"call_ids": [call_id]}, headers=WORKER)).json() == {
        "release": [call_id]
    }
    counts = (await http.get("/v1/calls/metrics", headers=CLIENT)).json()
    assert counts["off_host"] == counts["cancelled"] == 1


async def test_memory_short_claim_is_refused_after_a_healthy_sibling_reports(
    http: httpx.AsyncClient, point: Point, coordinator: Coordinator
) -> None:
    now = coordinator.clock()
    coordinator.clock = lambda: now
    call_id = await start_call(http, point.request("refusing-check"))
    async with asyncio.timeout(5), asyncio.TaskGroup() as tasks:
        async with lock_call(coordinator, call_id) as (observer, blocker):
            claiming = tasks.create_task(call_claim(http, kind="check", memory_short=True, worker="refusing"))
            await blocked_by(observer, blocker)
            healthy = await http.post(
                "/v1/work/report",
                json={
                    "tier": "standard",
                    "worker": "healthy",
                    "host": asdict(make_host_report("saver")),
                    "idle": True,
                    "kind": "check",
                    "host_workers": 32,
                },
                headers=WORKER,
            )
            assert healthy.status_code == 204
    assert claiming.result().status_code == 204
    await take_call(http, call_id, "elsewhere")


async def test_recent_call_grant_does_not_hide_build_starvation(
    http: httpx.AsyncClient, point: Point, coordinator: Coordinator, caplog: pytest.LogCaptureFixture
) -> None:
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            records.attempts.update()
            .where(records.attempt_token == UUID(point.attempt))
            .values(leased_at=sa.func.now() - timedelta(minutes=11))
        )
    now = coordinator.clock()
    coordinator.clock = lambda: now
    await submit(http, ["starved-build"])
    await coordinator.scale()
    call_id = await start_call(http, point.request("starved-build"))
    await take_call(http, call_id)

    coordinator.clock = lambda: now + timedelta(minutes=10)
    await coordinator.scale()
    assert any(line.startswith("ready_starved ") for line in caplog.messages)


async def test_check_claim_reaches_runnable_work_after_a_page_of_stale_points(
    http, cache, point, coordinator: Coordinator
) -> None:
    former = await save_point(http, cache, "former-point")
    now = coordinator.clock()
    coordinator.clock = lambda: now
    assert (await call_claim(http, kind="check")).status_code == 204
    for index in range(32):
        await start_call(http, former.request(f"stale-{index}"))
    await forget_point(coordinator, former)
    cache.publish_run("producer", "Solver.uo", spec("solver-module"))
    request = point.request("next-page")
    call_id = await start_call(http, request + f"producer-module={input_key('producer')} Solver.uo Solver.uo\n")
    await take_call(http, call_id, kind="check")


async def test_full_ordinary_room_keeps_the_saver_check_slot(
    http, point, coordinator: Coordinator, fresh_rankings: None
) -> None:
    assert (await call_claim(http, kind="check")).status_code == 204
    await submit(http, [f"filler-{index}" for index in range(32)])
    for index in range(32):
        assert await claim(http, worker=f"filler-{index}", host=asdict(make_host_report("saver"))) is not None, index
    now = coordinator.clock()
    coordinator.clock = lambda: now
    call_id = await start_call(http, point.request("above-ordinary-room"))
    assert (await call_claim(http)).status_code == 204
    assert (await call_claim(http, "elsewhere")).status_code == 204
    await take_call(http, call_id, kind="check")


@pytest.mark.parametrize("legacy", [False, True])
async def test_check_worker_claims_a_call_with_its_memory_sample(
    replica: httpx.AsyncClient,
    point: Point,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    legacy: bool,
) -> None:
    ordinary = make_host_report("saver", mem_available=4 << 30, memory_short=True)
    await claim(replica, worker="ordinary-saver", host=asdict(ordinary))
    meminfo = tmp_path / "meminfo"
    meminfo.write_text("MemTotal: 67108864 kB\nMemAvailable: 67108864 kB\n")
    monkeypatch.setenv("HOLBUILD_TEST_MEMINFO", str(meminfo))
    host = HostTelemetry(None, 1, checks_only=True)
    host.id = "saver"
    worker = WorkerCoordinator(str(replica.base_url), WORKER_TOKEN, host, host_workers=32, kind="check")
    try:
        call_id = await start_call(replica, point.request("check-worker-memory"))
        if legacy:
            await take_call(replica, call_id, kind="check")
        else:
            result = await asyncio.to_thread(worker.claim, ["standard"], "check-worker", 0, Phases())
            granted = result.call
            assert granted is not None
            assert str(granted.call_id) == call_id
            assert result.action is None
        queue = (await replica.get("/v1/queue", headers=CLIENT)).json()
        report = next(report for report in queue["hosts"] if report["id"] == ordinary.id)
        assert report["memory_short"] == ordinary.memory_short
        assert report["mem_available"] == ordinary.mem_available
    finally:
        worker.close()


@pytest.mark.parametrize("host", ["saver", "elsewhere"])
async def test_idle_claim_wakes_for_a_call_submitted_to_another_replica(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    point: Point,
    coordinator: Coordinator,
    host: str,
) -> None:
    async with asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(coordinator.calls.listen())
        try:
            other_listener = await notify_backend(coordinator)
            await notify_backend(coordinator, previous=other_listener)
            pending = tasks.create_task(
                http.post(
                    "/v1/work/claim",
                    json={
                        "tier": "standard",
                        "worker": "idle-worker",
                        "wait_s": 20,
                        "host": asdict(make_host_report(host, memory_short=False)),
                        "accept_calls": True,
                    },
                    headers=WORKER,
                )
            )
            await wait_until(lambda: bool(coordinator.claim_waiters), timeout=3)
            call_id = await start_call(replica, point.request("idle-claim"))
            response = await asyncio.wait_for(pending, timeout=3)
            assert response.status_code == 200, response.text
            claimed = CallClaim.from_wire(response.json())
            assert str(claimed.call_id) == call_id
            assert claimed.off_host == (host != "saver")
        finally:
            listener.cancel()


async def test_idle_burst_claim_can_take_a_proof_call_after_turnaround(
    http: httpx.AsyncClient,
    point: Point,
    coordinator: Coordinator,
) -> None:
    now = coordinator.clock()
    coordinator.clock = lambda: now
    async with asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(coordinator.calls.listen())
        try:
            await notify_backend(coordinator)
            pending = tasks.create_task(call_claim(http, tier="high", rank=1, via_work=True, wait_s=20))
            await wait_until(lambda: bool(coordinator.claim_waiters), timeout=3)
            now += timedelta(seconds=16)
            call_id = await start_call(http, point.request("aged-burst-claim"))
            response = await asyncio.wait_for(pending, timeout=3)
            assert response.status_code == 200, response.text
            assert str(CallClaim.from_wire(response.json()).call_id) == call_id
        finally:
            listener.cancel()


@pytest.mark.parametrize("target_kind", ["ordinary", "check"])
async def test_proof_ready_wakes_only_the_healthy_saver(
    http,
    point,
    replica,
    coordinator: Coordinator,
    target_kind: str,
) -> None:
    # Isolate the initial wake from hold expiry even when the test process is delayed.
    now = coordinator.clock() - timedelta(minutes=1)
    coordinator.clock = lambda: now
    previous = await notify_backend(coordinator)
    async with asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(coordinator.calls.listen())
        claims: list[asyncio.Task[httpx.Response]] = []
        scans = 0

        def count_scans(_conn, _cursor, _statement, _parameters, context, _executemany):
            nonlocal scans
            if context.compiled is not None and context.compiled.statement is call_queries.CALLS_READY:
                scans += 1

        try:
            await notify_backend(coordinator, previous=previous)
            workers = [("elsewhere", "ordinary", False)]
            if target_kind == "check":
                workers.append(("saver", "check", True))
            workers.append(("saver", target_kind, False))
            for index, (host, kind, short) in enumerate(workers):
                claims.append(
                    tasks.create_task(
                        call_claim(
                            http,
                            host,
                            kind=kind,
                            memory_short=short,
                            worker=f"waiting-{index}",
                            via_work=True,
                            wait_s=20,
                        )
                    )
                )
                await wait_until(lambda: len(coordinator.claim_waiters) == len(claims), timeout=3)
            sa.event.listen(coordinator.engine.sync_engine, "before_cursor_execute", count_scans)
            try:
                call_id = await start_call(replica, point.request("targeted-proof"))
                response = await asyncio.wait_for(claims[-1], timeout=2)
                assert response.status_code == 200, response.text
                assert response.json()["call_id"] == call_id and not response.json()["off_host"]
                assert all(not pending.done() for pending in claims[:-1])
                assert scans == 1
            finally:
                sa.event.remove(coordinator.engine.sync_engine, "before_cursor_execute", count_scans)
        finally:
            listener.cancel()
            for pending in claims:
                if not pending.done():
                    pending.cancel()


async def test_foreign_held_proof_skips_the_grant_lock(http, point, coordinator: Coordinator) -> None:
    now = coordinator.clock()
    coordinator.clock = lambda: now
    call_id = await start_call(http, point.request("foreign-held"))
    locks = 0

    def count_locks(_conn, _cursor, _statement, _parameters, context, _executemany):
        nonlocal locks
        if context.compiled is not None and context.compiled.statement is call_queries.LOCK_CALL:
            locks += 1

    sa.event.listen(coordinator.engine.sync_engine, "before_cursor_execute", count_locks)
    try:
        assert (await call_claim(http, "elsewhere")).status_code == 204
        assert locks == 0
        await take_call(http, call_id)
        assert locks == 1
    finally:
        sa.event.remove(coordinator.engine.sync_engine, "before_cursor_execute", count_locks)


@pytest.mark.parametrize("expires", [False, True])
async def test_restored_base_without_check_sightings_keeps_proof_hold(
    http,
    point,
    coordinator: Coordinator,
    expires: bool,
) -> None:
    now = coordinator.clock()
    coordinator.clock = lambda: now
    coordinator.hosts.restore(
        [], [], [records.CheckHostBase(host="saver", host_workers=32, started_at=now)], now, timedelta(seconds=60)
    )
    call_id = await start_call(http, point.request("restored-base-hold"))
    assert (await call_claim(http, "elsewhere")).status_code == 204
    if expires:
        after_expiry = datetime.now(UTC) + timedelta(seconds=1)
        coordinator.clock = lambda: after_expiry
        grant = await call_claim(http, "elsewhere")
    else:
        grant = await call_claim(http, kind="check")
    assert grant.status_code == 200 and grant.json()["call_id"] == call_id
    assert grant.json()["off_host"] == expires


async def test_saver_new_claim_within_hold_beats_parked_foreign_worker(http, point, coordinator: Coordinator) -> None:
    async with asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(coordinator.calls.listen())
        foreign = None
        try:
            await notify_backend(coordinator)
            foreign = tasks.create_task(call_claim(http, "elsewhere", via_work=True, wait_s=20))
            await wait_until(lambda: len(coordinator.claim_waiters) == 1, timeout=3)
            call_id = await start_call(http, point.request("saver-turnaround"))
            await take_call(http, call_id)
            assert not foreign.done()
        finally:
            listener.cancel()
            if foreign is not None:
                foreign.cancel()


@pytest.mark.parametrize("scanning", [False, True])
async def test_direct_grant_cancels_wake_on_receiving_replica(
    http,
    point,
    coordinator: Coordinator,
    scanning: bool,
) -> None:
    receiver = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    receiver.clock = lambda: datetime.now(UTC) - timedelta(seconds=1)
    receiver.hosts.host_bases["saver"] = 32
    async with asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(receiver.calls.listen())
        try:
            await notify_backend(receiver)
            saver = make_host_report("saver")
            receiver.report_worker(saver.id, "target", ["standard"], kind="check", host_report=saver)
            with (
                receiver.calls.waiting(
                    make_host_report("saver"), "sibling", "ordinary", accept_edits=False, accept_goal_differences=False
                ) as sibling,
                receiver.calls.waiting(
                    make_host_report("elsewhere"),
                    "foreign",
                    "ordinary",
                    accept_edits=False,
                    accept_goal_differences=False,
                ) as foreign,
                ExitStack() as target_stack,
            ):
                target = target_stack.enter_context(
                    receiver.calls.waiting(saver, "target", "check", accept_edits=False, accept_goal_differences=False)
                )
                call_id = await start_call(http, point.request("late-notify-grant"))
                await asyncio.wait_for(target.future, timeout=2)
                if scanning:
                    target.begin_scan()
                await take_call(http, call_id)
                done, _ = await asyncio.wait((foreign.future, sibling.future), timeout=2)
                assert not done
                if scanning:
                    target.finish_scan(None)
                target_stack.close()
                assert not sibling.future.done()
        finally:
            listener.cancel()


async def test_give_back_after_hold_expires_wakes_foreign_worker(http, point, coordinator: Coordinator) -> None:
    call_id = await start_call(http, point.request("give-back-past-hold"))
    grant = await call_claim(http)
    assert grant.status_code == 200 and grant.json()["call_id"] == call_id
    later = coordinator.clock() + timedelta(seconds=1)
    coordinator.clock = lambda: later
    async with asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(coordinator.calls.listen())
        waiting = None
        try:
            await notify_backend(coordinator)
            waiting = tasks.create_task(call_claim(http, "elsewhere", via_work=True, wait_s=20))
            await wait_until(lambda: len(coordinator.claim_waiters) == 1, timeout=3)
            await coordinator.give_back_call(CallClaim.from_wire(grant.json()))
            response = await asyncio.wait_for(waiting, timeout=2)
            assert response.status_code == 200 and response.json()["off_host"]
            assert response.json()["call_id"] == call_id
        finally:
            listener.cancel()
            if waiting is not None:
                waiting.cancel()


async def test_give_back_uses_receiving_replicas_clock(http, point, coordinator: Coordinator) -> None:
    call_id = await start_call(http, point.request("give-back-clock-offset"))
    grant = await call_claim(http)
    assert grant.status_code == 200 and grant.json()["call_id"] == call_id
    receiver = Coordinator(coordinator.engine, coordinator.cache, coordinator.settings)
    receiver.clock = lambda: datetime.now(UTC) - timedelta(seconds=1)
    app = create_app(receiver, receiver.settings)
    async with httpx.AsyncClient(transport=Settled(app, receiver), base_url="http://receiver.test") as other:
        async with asyncio.timeout(4), asyncio.TaskGroup() as tasks:
            listener = tasks.create_task(receiver.calls.listen())
            try:
                await notify_backend(receiver)
                waiting = tasks.create_task(call_claim(other, "elsewhere", via_work=True, wait_s=20))
                await wait_until(lambda: len(receiver.claim_waiters) == 1)
                # Keep the give-back within the sender's hold regardless of fixture setup time.
                async with coordinator.engine.begin() as conn:
                    await conn.execute(
                        records.actions.update()
                        .where(records.action_batch == UUID(call_id))
                        .values(ready_at=sa.func.statement_timestamp())
                    )
                await coordinator.give_back_call(CallClaim.from_wire(grant.json()))
                response = await waiting
                assert response.status_code == 200 and response.json()["off_host"]
                assert response.json()["call_id"] == call_id
            finally:
                listener.cancel()


@pytest.mark.parametrize("unavailable", ["room", "memory", "quarantine", "restored-quarantine"])
async def test_unavailable_saver_releases_to_a_parked_foreign_worker(
    http,
    point,
    coordinator: Coordinator,
    unavailable: str,
) -> None:
    disk_short = unavailable in ("quarantine", "restored-quarantine")
    if unavailable == "restored-quarantine":
        coordinator.hosts.host_bases["saver"] = 1
    if unavailable == "room":
        assert (await call_claim(http, kind="check", host_workers=1)).status_code == 204
        await submit(http, ["occupied"])
        assert await claim(http, host=asdict(make_host_report("saver"))) is not None
    # The persisted ready deadline will be over a minute away on this clock.
    # An expiry wake cannot make these cases pass.
    now = coordinator.clock() - timedelta(minutes=1)
    coordinator.clock = lambda: now
    async with asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(coordinator.calls.listen())
        claims: list[asyncio.Task[httpx.Response]] = []
        try:
            await notify_backend(coordinator)
            saver = make_host_report("saver", memory_short=unavailable == "memory", disk_free=1 if disk_short else None)
            claims.append(
                tasks.create_task(
                    http.post(
                        "/v1/work/claim",
                        json={
                            "tier": "standard",
                            "worker": "waiting-saver",
                            "host": asdict(saver),
                            "kind": "check" if unavailable == "room" else "ordinary",
                            "host_workers": 1,
                            "accept_calls": True,
                            "wait_s": 20,
                        },
                        headers=WORKER,
                    )
                )
            )
            claims.append(tasks.create_task(call_claim(http, "elsewhere", via_work=True, wait_s=20)))
            if disk_short:
                await wait_until(
                    lambda: (
                        coordinator.hosts.quarantine("saver", coordinator.clock) == "disk"
                        and bool(coordinator.claim_waiters)
                    ),
                    timeout=3,
                )
            else:
                await wait_until(lambda: len(coordinator.claim_waiters) == 2, timeout=3)
            call_id = await start_call(http, point.request(f"unavailable-{unavailable}"))
            response = await asyncio.wait_for(claims[-1], timeout=3)
            assert response.status_code == 200, response.text
            assert response.json()["call_id"] == call_id and response.json()["off_host"]
        finally:
            listener.cancel()
            for pending in claims:
                if not pending.done():
                    pending.cancel()


@pytest.mark.parametrize("remote_host", ["saver", "elsewhere"])
async def test_concurrent_saver_claims_on_replicas_grant_once(
    http,
    point,
    replica,
    coordinator: Coordinator,
    remote_host: str,
) -> None:
    previous = await notify_backend(coordinator)
    async with asyncio.TaskGroup() as tasks:
        listener = tasks.create_task(coordinator.calls.listen())
        claims: list[asyncio.Task[httpx.Response]] = []
        try:
            await notify_backend(coordinator, previous=previous)
            claims = [
                tasks.create_task(call_claim(client, host, via_work=True, wait_s=2))
                for client, host in ((http, "saver"), (replica, remote_host))
            ]
            await wait_until(lambda: len(coordinator.claim_waiters) == 1, timeout=3)
            call_id = await start_call(replica, point.request("replica-savers"))
            responses = await asyncio.gather(*claims)
            assert sorted(response.status_code for response in responses) == [200, 204]
            response = next(response for response in responses if response.status_code == 200)
            assert response.json()["call_id"] == call_id and not response.json()["off_host"]
            async with coordinator.engine.connect() as conn:
                assert (
                    await conn.scalar(
                        sa.select(sa.func.count())
                        .select_from(records.leases)
                        .where(
                            records.lease_batch == UUID(call_id),
                        )
                    )
                    == 1
                )
        finally:
            listener.cancel()
            for pending in claims:
                if not pending.done():
                    pending.cancel()


async def test_replica_claims_contending_for_same_call_grant_once(
    http, point, replica, coordinator: Coordinator
) -> None:
    call_id = await start_call(http, point.request("replica-contenders"))
    async with asyncio.timeout(5), asyncio.TaskGroup() as tasks:
        async with lock_call(coordinator, call_id) as (observer, blocker):
            local = tasks.create_task(call_claim(http))
            first_pid = await blocked_by(observer, blocker)
            remote = tasks.create_task(call_claim(replica))
            await wait_for_backend(
                observer,
                sa.text(
                    "SELECT pid FROM pg_stat_activity WHERE pid <> :first AND "
                    "(:first = ANY(pg_blocking_pids(pid)) OR :blocker = ANY(pg_blocking_pids(pid)))"
                ).bindparams(first=first_pid, blocker=blocker),
            )
    responses = (local.result(), remote.result())
    assert sorted(response.status_code for response in responses) == [200, 204]
    winner = next(response for response in responses if response.status_code == 200)
    assert winner.json()["call_id"] == call_id and not winner.json()["off_host"]


async def test_dropped_call_notification_is_recovered_by_polling(http, point, coordinator: Coordinator) -> None:
    async with asyncio.TaskGroup() as tasks:
        saver = tasks.create_task(call_claim(http, via_work=True, wait_s=10))
        try:
            await wait_until(lambda: len(coordinator.claim_waiters) == 1, timeout=3)
            call_id = await start_call(http, point.request("lost-notification"))
            response = await asyncio.wait_for(saver, timeout=8)
            assert response.status_code == 200, response.text
            assert response.json()["call_id"] == call_id and not response.json()["off_host"]
        finally:
            if not saver.done():
                saver.cancel()


async def test_batch_deadline_ends_only_pending_calls(http, point, coordinator: Coordinator) -> None:
    active = await start_call(http, point.request("active-call"))
    await take_call(http, active)
    pending = await start_call(http, point.request("pending-call"))
    async with coordinator.engine.begin() as conn:
        await conn.execute(
            sa.text("UPDATE batches SET created_at = now() - interval '2 days' WHERE id IN (:active, :pending)"),
            {"active": UUID(active), "pending": UUID(pending)},
        )
    await coordinator.fail_overdue()
    assert (await http.get(f"/v1/batches/{pending}", headers=CLIENT)).json()["state"] == "failed"
    assert (await follow(http, pending))[0]["outcome"] == "failed"
    assert (await http.get(f"/v1/batches/{active}", headers=CLIENT)).json()["state"] == "running"
    assert (await coordinator.queue()).counts.ready_standard == 0
    now = datetime.now(UTC)
    summary = await coordinator.check_summary(now - timedelta(days=3), now)
    assert summary.checks == 1


async def test_ordinary_call_claim_respects_the_scale_in_line(http, point, coordinator: Coordinator) -> None:
    coordinator.settings.warm_workers = 1
    call_id = await start_call(http, point.request("ordinary-packing"))
    released = coordinator.clock() + timedelta(seconds=1)
    coordinator.clock = lambda: released
    await coordinator.queue()
    assert (await call_claim(http, "burst", tier="high", worker="burst-worker")).status_code == 204
    await start_call(http, point.request("more-calls"))
    await submit(http, ["ready-build"])
    await coordinator.queue()
    ordinary = await claim(
        http, "high", worker="burst-worker", also_claim=["standard"], host=asdict(make_host_report("burst"))
    )
    assert ordinary is None
    granted = await call_claim(http, "burst", tier="high", worker="burst-worker")
    assert granted.status_code == 200 and granted.json()["call_id"] == call_id
    assert granted.json()["off_host"]


async def test_held_calls_do_not_keep_a_burst_worker_for_one_open_call(http, point, coordinator: Coordinator) -> None:
    coordinator.settings.warm_workers = 1
    now = coordinator.clock()
    coordinator.clock = lambda: now
    call_id = await start_call(http, point.request("refused-for-memory"))
    assert (await call_claim(http, kind="check", memory_short=True)).status_code == 204
    assert (await call_claim(http, kind="check")).status_code == 204
    await start_call(http, point.request("saver-held-a"))
    await start_call(http, point.request("saver-held-b"))
    assert (await coordinator.queue()).counts.ready_standard == 3

    assert (await call_claim(http, "burst", tier="high", worker="burst-worker")).status_code == 204
    coordinator.clock = lambda: now + timedelta(seconds=10)
    granted = await call_claim(http, "burst", tier="high", worker="burst-worker")
    assert granted.status_code == 200 and granted.json()["call_id"] == call_id


async def test_burst_call_rechecks_open_work_after_waiting_for_its_lock(http, point, coordinator: Coordinator) -> None:
    coordinator.settings.warm_workers = 1
    call_id = await start_call(http, point.request("locked-call"))
    second = await start_call(http, point.request("cancelled-call"))
    released = coordinator.clock() + timedelta(seconds=5)
    coordinator.clock = lambda: released
    async with asyncio.timeout(5), asyncio.TaskGroup() as tasks:
        async with lock_call(coordinator, call_id) as (observer, blocker):
            claiming = tasks.create_task(call_claim(http, "burst", tier="high"))
            await blocked_by(observer, blocker)
            cancelled = await http.post(f"/v1/calls/{second}/cancel", headers=CLIENT)
            assert cancelled.status_code == 200
    assert claiming.result().status_code == 204


async def test_unknown_saver_is_excluded_from_locality_metrics(http, cache) -> None:
    point = await save_point(http, cache, "unknown-saver", host=None)
    call_id = await start_call(http, point.request("unknown-saver"))
    attempt = await take_call(http, call_id)
    tail = (await finish(http, call_id, attempt)).json()
    assert tail["state"] == "done" and tail["outcome"] is None
    assert tail["saver_hold_end_at"] == tail["ready_at"]
    counts = (await http.get("/v1/calls/metrics", headers=CLIENT)).json()
    assert counts["on_host"] == counts["off_host"] == 0


@pytest.mark.parametrize("release", ["claim", "memory", "packing", "requeue", "cancel", "give_back", "deadline"])
async def test_proof_receipt_separates_saver_hold_from_queue(
    http: httpx.AsyncClient,
    point: Point,
    coordinator: Coordinator,
    release: str,
) -> None:
    call_id = await start_call(http, point.request("hold-receipt"))
    ready = coordinator.clock() if release == "claim" else coordinator.clock() - timedelta(seconds=2)
    async with coordinator.engine.begin() as conn:
        await conn.execute(records.actions.update().where(records.action_batch == UUID(call_id)).values(ready_at=ready))
    deadline = ready + timedelta(milliseconds=500)
    refusal = ready + timedelta(milliseconds=100)
    if release == "memory":
        coordinator.clock = lambda: refusal
        assert (await call_claim(http, kind="check", memory_short=True)).status_code == 204
    elif release == "packing":
        coordinator.settings.warm_workers = 1
        coordinator.clock = lambda: refusal
        report = await http.post(
            "/v1/work/report",
            json={
                "tier": "standard",
                "worker": "source-worker",
                "host": asdict(make_host_report("saver", memory_short=True)),
                "idle": True,
            },
            headers=WORKER,
        )
        assert report.status_code == 204
        assert (await call_claim(http, "burst", tier="high")).status_code == 204
    elif release in {"requeue", "cancel", "give_back"}:
        coordinator.clock = lambda: ready
        refused = await take_call(http, call_id)
        coordinator.clock = lambda: refusal
        pending = await finish(http, call_id, refused, "memory_refused")
        assert pending.status_code == 200 and pending.json()["state"] == "running"
        if release == "cancel":
            cancelled = await http.post(f"/v1/calls/{call_id}/cancel", headers=CLIENT)
            assert cancelled.status_code == 200 and cancelled.json()["state"] == "cancelled"
            assert cancelled.json()["saver_hold_end_at"] is None
            return
    coordinator.clock = lambda: ready if release == "claim" else deadline + timedelta(seconds=1)
    host = "saver" if release == "claim" else "elsewhere"
    if release == "give_back":
        unanswered = await call_claim(http, host)
        assert unanswered.status_code == 200 and unanswered.json()["call_id"] == call_id
        await coordinator.give_back_call(CallClaim.from_wire(unanswered.json()))
    attempt = await take_call(http, call_id, host)
    await finish(http, call_id, attempt)
    tail = (await follow(http, call_id))[-1]
    [action] = (await batch(http, call_id))["actions"]
    claim_at = datetime.fromisoformat(action["last_claimed_at"])
    expected = refusal if release in {"memory", "packing", "requeue", "give_back"} else min(deadline, claim_at)
    assert datetime.fromisoformat(tail["ready_at"]) == ready
    assert datetime.fromisoformat(tail["saver_hold_end_at"]) == expected


async def test_unheld_call_leases_use_the_interruption_allowance(http, point, coordinator: Coordinator) -> None:
    coordinator.settings.max_attempts = 1
    coordinator.settings.max_interruptions = 2
    call_id = await start_call(http, point.request("lost-claim-answer"))
    for _ in range(coordinator.settings.max_interruptions + 1):
        granted = await call_claim(http, worker="same-worker")
        assert granted.status_code == 200 and granted.json()["call_id"] == call_id
        assert (await call_claim(http, worker="same-worker")).status_code == 204

    assert (await follow(http, call_id))[0]["outcome"] == "failed"
    async with coordinator.engine.connect() as conn:
        charges = await conn.scalars(
            sa.text("SELECT counted FROM attempts WHERE batch_id = :id ORDER BY leased_at"), {"id": UUID(call_id)}
        )
        assert charges.all() == ["interruption", "interruption", "attempt"]


async def test_call_demand_starts_and_keeps_burst_capacity_without_warm_workers(
    http, point, coordinator: Coordinator
) -> None:
    coordinator.settings.warm_workers = 0
    coordinator.settings.max_burst_workers = 10
    no_warm = coordinator.clock() + timedelta(minutes=3)
    coordinator.clock = lambda: no_warm
    call_id = await start_call(http, point.request("standard-capacity"))
    pending = await coordinator.queue()
    assert pending.counts.ready_standard == 1 and pending.counts.claimable_standard == 0
    assert pending.desired_burst_workers == 1
    queue = (await http.get("/v1/queue", headers=CLIENT)).json()
    assert queue["ready_calls"] == 1
    assert queue["held_checks_standard"] == queue["held_checks_high"] == 0

    granted = await call_claim(http, "burst", tier="high")
    assert granted.status_code == 200 and granted.json()["call_id"] == call_id
    running = await coordinator.queue()
    assert running.counts.ready_standard == running.counts.waiting == running.counts.running_run == 0
    assert running.counts.running_standard == running.desired_burst_workers == 1
    assert (await http.get("/v1/queue", headers=CLIENT)).json()["ready_calls"] == 0
    await finish(http, call_id, granted.json()["attempt_token"])
    assert (await coordinator.queue()).counts.running_standard == 0


@pytest.mark.parametrize("status", ["built", "cached"])
async def test_marked_result_exposes_the_runtime_of_its_proof_source(
    http, coordinator: Coordinator, status: str
) -> None:
    copy = await submit(http, ["point"])
    retried = await claim(http)
    assert retried is not None
    batch_id = await submit(http, ["point"], priority=1)
    retry = result("point", "failed", "internal", phase_ms="started:1,finished:10")
    assert (await complete(http, retried["attempt_token"], retry)).is_success
    [waiting] = (await batch(http, copy))["actions"]
    assert waiting["state"] == "ready" and waiting["timings"]["started"] == 1
    lease = await claim(http)
    assert lease is not None and lease["batch_id"] == batch_id
    assert await claim(http) is None
    point = Point(batch_id, lease["attempt_token"])
    runtime = spec("exact-toolchain")
    record = result(
        "point",
        status,
        toolchain_exact=runtime,
        proof_attempt="4EE47A86620A764F",
        proof_source=f"{point.file} {point.deps}",
    )
    if status == "cached":
        record = record.split("log=")[0]
    assert (await complete(http, point.attempt, record)).status_code == 200
    await coordinator.released()
    for completed in (batch_id, copy):
        [action] = (await batch(http, completed))["actions"]
        assert action["state"] == "done"
        assert action["proof_attempt"] == "4EE47A86620A764F"
        assert action["proof_lease"] == point.attempt
        assert action["toolchain_exact"] == runtime
        assert action["proof_source"] == {"file": point.file, "deps": point.deps}
    assert action["timings"] == {"rebuilt": int(status == "built")}
    request = replace(point, attempt=action["proof_lease"]).request("exact-toolchain")
    call_id = await start_call(http, request)
    await take_call(http, call_id)


async def test_a_revoked_source_result_preserves_the_identity_of_its_saved_point(http) -> None:
    batch = await submit(http, ["point"])
    host = asdict(make_host_report("saver"))
    lease = await claim(http, worker="source-worker", host=host)
    assert lease is not None
    point = Point(batch, lease["attempt_token"])
    assert (await http.post(f"/v1/batches/{batch}/cancel", headers=CLIENT)).status_code == 200
    record = result(
        "point",
        "failed",
        "unavailable",
        log=spec("log"),
        proof_attempt="4EE47A86620A764F",
        proof_source=f"{point.file} {point.deps}",
    )
    assert (await complete(http, point.attempt, record)).status_code == 200
    call_id = await start_call(http, point.request("late-source"))
    await take_call(http, call_id)


@pytest.fixture
def proof_call_driver(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, server: Server) -> Releases:
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path))
    (tmp_path / "checkpoint-store").mkdir()
    executable = tmp_path / f"baked/v{CALL_DRIVER_VERSION}/bin/holbuild"
    executable.parent.mkdir(parents=True)
    executable.write_text("""#!/usr/bin/env python3
import fcntl
import os
import signal
import socket
import sys
import time
from pathlib import Path

if sys.argv[1:] == ["sandbox-check"]:
    sys.exit(0)
request = Path("request").read_text()
if "invocation=draining\\n" in request:
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
family = request.split("\\tfamily=", 1)[1].split("\\t", 1)[0]
path = Path(os.environ["HOLBUILD_CACHE"]) / "checkpoint-store" / (family + ".lease")
with path.open("a+") as lock, socket.socket(socket.AF_UNIX) as bridge:
    fcntl.lockf(lock, fcntl.LOCK_SH)
    bridge.connect("bridge")

    def emit(tag, body, ack=b"A"):
        bridge.sendall(f"{tag} {len(body)}\\n".encode() + body)
        assert bridge.recv(1) == ack

    invocation = next(line.removeprefix("invocation=") for line in request.splitlines() if line.startswith("invocation="))
    if invocation in {"before-wall", "strict-wall", "before-pin-refused", "before-expired", "before-partial", "before-relay-stalled", "before-ready"}:
        assert os.environ["HOLBUILD_CALL_BEFORE_SAVES"] == "1"
        def after_wall(*_):
            if invocation == "strict-wall":
                emit("status", b"completed")
            sys.exit(0)
        if invocation.endswith("-wall"):
            signal.signal(signal.SIGTERM, after_wall)
        emit("candidate", b"worker proof")
        if invocation == "strict-wall":
            signal.pause()
            sys.exit(0)
        emit("terminal-before", b"-\\ncompleted")
        if invocation == "before-wall":
            signal.pause()
            sys.exit(0)
        if invocation == "before-partial":
            bridge.sendall(b"optional-before 400\\n-\\n")
            sys.exit(0)
        budget_us = {"before-expired": -1, "before-relay-stalled": 1_500_000}.get(invocation)
        deadline = b"-" if budget_us is None else str(time.time_ns() // 1_000 + budget_us).encode()
        handle = next(line.removeprefix("handle=") for line in request.splitlines() if line.startswith("handle="))
        emit("optional-before", deadline + b"\\n" + family.encode() + b"\\n" + handle.encode(),
             b"A" if invocation == "before-ready" else b"S")
        sys.exit(0)

    emit("family", family.encode())
    if "invocation=wrapper-failure\\n" in request:
        emit("status", b'failed HOL exited before the solver finished\\nwrapper: could not start "HOL"\\n' + b'x' * 10000)
        sys.exit(1)
    if "invocation=refused-replay" in request:
        name = b"long\\0" + b"x" * 10000 if "invocation=refused-replay-long\\n" in request else b"ev_step_ok_initial_fmp"
        emit("replay-us", b"12856433")
        emit("refused", name)
        emit("status", b"refused " + name)
        sys.exit(0)
    if "invocation=limit-status\\n" in request:
        emit("status", b"limit")
        sys.exit(0)
    if "invocation=other-status\\n" in request:
        emit("status", b"unexpected")
        sys.exit(0)
    if "invocation=lost-lease\\n" in request:
        def stopped(*_):
            emit("status", b"cancelled")
            sys.exit(0)

        signal.signal(signal.SIGTERM, stopped)
    emit("candidate", b"worker proof")
    if "invocation=module-evicted\\n" in request:
        emit("status", b"unavailable prepared module library.pmo was lost")
        sys.exit(0)
    if "invocation=lost-lease\\n" in request:
        signal.pause()
    if "invocation=killed\\n" in request:
        os.kill(os.getppid(), signal.SIGKILL)
    else:
        emit("status", b"completed")
""")
    executable.chmod(0o755)
    return Releases(str(tmp_path / "releases"), "", server.url, None, baked_root=str(tmp_path / "baked"))


def named_family_lease(cache: Path, request: str) -> Path:
    family = request.split("\tfamily=", 1)[1].split("\t", 1)[0]
    return cache / "checkpoint-store" / f"{family}.lease"


def sweep_can_lock(path: Path) -> bool:
    return (
        subprocess.run(
            [
                sys.executable,
                "-c",
                "import fcntl,sys; fcntl.lockf(open(sys.argv[1], 'a'), fcntl.LOCK_EX | fcntl.LOCK_NB)",
                str(path),
            ],
            capture_output=True,
            check=False,
        ).returncode
        == 0
    )


class LostFrameAnswer(WorkerCoordinator):
    posts = 0
    during_drain = False

    def call_frame(self, claim: CallClaim, seq: int, kind: FrameKind, content: bytes, timeout: float) -> bool:
        committed = super().call_frame(claim, seq, kind, content, timeout)
        self.posts += 1
        if self.posts <= (2 if self.during_drain else 1):
            assert committed
            if self.during_drain:
                self.drain.seconds = 0
                self.drain.request()
            raise http.client.RemoteDisconnected("answer lost after commit")
        return committed


class UnreachableFrameRoute(WorkerCoordinator):
    posts = 0

    def call_frame(self, claim: CallClaim, seq: int, kind: FrameKind, content: bytes, timeout: float) -> bool:
        self.posts += 1
        assert seq == 0
        raise http.client.RemoteDisconnected("frame endpoint unavailable")


class UnreachableHeartbeatRoute(WorkerCoordinator):
    def heartbeat_call(self, claim: CallClaim, *, draining: bool = False) -> bool | None:
        raise http.client.RemoteDisconnected("heartbeat endpoint unavailable")


async def worker_claim(
    http: httpx.AsyncClient,
    server: Server,
    request: str,
    *,
    version: str = CALL_DRIVER_VERSION,
) -> CallClaim:
    call_id = await start_call(http, request)
    response = await call_claim(http, worker="proof-worker")
    assert response.status_code == 200, response.text
    claim = CallClaim.from_wire(response.json())
    assert str(claim.call_id) == call_id
    server.specs[claim.source_spec_sha256] = f"holbuild-version={version}\n"
    return claim


@pytest.mark.parametrize(
    ("invocation", "outcome", "saved"),
    [
        ("before-wall", "on_host", False),
        ("strict-wall", "failed", False),
        ("before-pin-refused", "on_host", False),
        ("before-expired", "on_host", False),
        ("before-partial", "on_host", False),
        ("before-ready", "replayed", True),
    ],
)
async def test_optional_before_tail_preserves_only_an_accepted_terminal_result(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    point: Point,
    proof_call_driver: Releases,
    server: Server,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    invocation: str,
    outcome: str,
    saved: bool,
) -> None:
    request = point.request(invocation)
    if invocation.endswith("-wall"):
        request += "wall=3\n"
    claim = await worker_claim(http, server, request)
    worker = WorkerCoordinator(str(replica.base_url), WORKER_TOKEN, drain=proof_call_driver.drain)
    pins = CallPins(tmp_path, worker)

    def fail_pin(call: UUID, family: str) -> None:
        assert call == claim.call_id and family.startswith("probe-")
        raise OSError("optional pin refused")

    if invocation == "before-pin-refused":
        monkeypatch.setattr(pins, "pin", fail_pin)
    try:
        await asyncio.to_thread(
            run_call,
            worker,
            argparse.Namespace(max_heap=1000, cooperate_dir=None, cache_limit_gb=32, cache_min_free_gb=0),
            proof_call_driver,
            Protection(None, None),
            claim,
            pins,
            Phases(),
            time.monotonic(),
            received=time.monotonic(),
        )
        *frames, tail = await follow(http, str(claim.call_id))
        assert tail["outcome"] == outcome
        assert [row["frame"]["kind"] for row in frames] == (["candidate", "saved"] if saved else ["candidate"])
        if outcome != "failed":
            assert {"call-worker", "call-accept", "call-release", "call-driver", "call-teardown"} <= tail[
                "phase_ms"
            ].keys()
        assert sweep_can_lock(named_family_lease(tmp_path, request)) is not saved
    finally:
        await asyncio.to_thread(pins.close)
        worker.close()


async def test_optional_before_relay_timeout_keeps_the_result_and_pin(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    point: Point,
    proof_call_driver: Releases,
    server: Server,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    request = point.request("before-relay-stalled")
    claim = await worker_claim(http, server, request)
    coordinator = WorkerCoordinator(str(replica.base_url), WORKER_TOKEN, drain=proof_call_driver.drain)
    pins = CallPins(tmp_path, coordinator)
    release = asyncio.Event()
    posts: list[bytes] = []

    async def stall(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            posts.append(await reader.readuntil(b"\r\n\r\n"))
            await release.wait()
        finally:
            writer.close()
            await writer.wait_closed()

    with socket.create_server(("127.0.0.1", 0)) as sock:
        listener = await asyncio.start_server(stall, sock=sock)
        relay = WorkerCoordinator(f"http://127.0.0.1:{sock.getsockname()[1]}", WORKER_TOKEN)
        monkeypatch.setattr(coordinator, "call_optional_frame", relay.call_optional_frame)
        try:
            await asyncio.to_thread(
                run_call,
                coordinator,
                argparse.Namespace(max_heap=1000, cooperate_dir=None, cache_limit_gb=32, cache_min_free_gb=0),
                proof_call_driver,
                Protection(None, None),
                claim,
                pins,
                Phases(),
                time.monotonic(),
                received=time.monotonic(),
            )
            *frames, tail = await follow(http, str(claim.call_id))
            assert tail["outcome"] == "on_host"
            assert [row["frame"]["kind"] for row in frames] == ["candidate"]
            assert len(posts) == 1 and b"/frames/1 HTTP/1.1" in posts[0]
            assert not sweep_can_lock(named_family_lease(tmp_path, request))
        finally:
            release.set()
            listener.close()
            await listener.wait_closed()
            await asyncio.to_thread(pins.close)
            relay.close()
            coordinator.close()


@pytest.mark.parametrize(
    ("invocation", "outcome", "detail"),
    [
        (
            "wrapper-failure",
            "failed",
            'HOL exited before the solver finished\nwrapper: could not start "HOL"\n' + "x" * 10000,
        ),
        ("refused-replay", "failed", "the replay stopped at the failed proof of ev_step_ok_initial_fmp"),
        ("refused-replay-long", "failed", "the replay stopped at the failed proof of long\ufffd" + "x" * 10000),
        ("limit-status", "failed", "the proof call reached its wall limit"),
        ("other-status", "failed", "the call driver ended with status unexpected"),
        ("module-evicted", "unavailable", "prepared module library.pmo was lost"),
    ],
    ids=["wrapper-failure", "refused", "refused-long", "wall-limit", "other-status", "module-evicted"],
)
async def test_worker_relays_the_drivers_failure_detail_to_client(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    point: Point,
    proof_call_driver: Releases,
    server: Server,
    tmp_path: Path,
    invocation: str,
    outcome: str,
    detail: str,
) -> None:
    claim = await worker_claim(http, server, point.request(invocation))
    finish_path = f"{attempt_path(str(claim.call_id), str(claim.attempt_token))}/finish"
    oversized = await http.post(finish_path, json={"outcome": outcome, "detail": "x" * 8193}, headers=WORKER)
    assert oversized.status_code == 422
    if outcome == "unavailable":
        invalid = await http.post(finish_path, json={"outcome": "done", "detail": detail}, headers=WORKER)
        assert invalid.status_code == 422
    worker = WorkerCoordinator(str(replica.base_url), WORKER_TOKEN, drain=proof_call_driver.drain)
    pins = CallPins(tmp_path, worker)
    try:
        await asyncio.to_thread(
            run_call,
            worker,
            argparse.Namespace(max_heap=1000, cooperate_dir=None, cache_limit_gb=32, cache_min_free_gb=0),
            proof_call_driver,
            Protection(None, None),
            claim,
            pins,
            Phases(),
            time.monotonic(),
            received=time.monotonic(),
        )
        *frames, tail = await follow(http, str(claim.call_id))
        assert tail["state"] == "failed" and tail["outcome"] == outcome
        assert tail["detail"] == detail[:CALL_DETAIL_LIMIT]
        if outcome == "unavailable":
            [result_frame] = frames
            assert result_frame["frame"]["kind"] == "candidate"
            assert b64decode(result_frame["frame"]["content"]) == b"worker proof"
        assert (await follow(replica, str(claim.call_id)))[-1] == tail
        path = f"/v1/calls/{claim.call_id}/follow"
        assert (await http.get(path)).status_code == 401
        assert (await http.get(path, headers=WORKER)).status_code == 401
    finally:
        await asyncio.to_thread(pins.close)
        worker.close()


@pytest.mark.parametrize(
    ("fields", "version", "source_missing", "outcome", "detail"),
    [
        ("", "0.15.75", False, "unavailable", None),
        ("", "0.15.75", True, "unavailable", None),
        (
            f"read-only={'a' * 64} library.pmo\n",
            "0.15.98",
            False,
            "failed",
            "A call with read-only files requires holbuild 0.15.99 or later.",
        ),
    ],
    ids=["old-release", "missing-spec", "read-only"],
)
async def test_worker_refuses_a_driver_it_cannot_use(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    point: Point,
    proof_call_driver: Releases,
    server: Server,
    tmp_path: Path,
    fields: str,
    version: str,
    source_missing: bool,
    outcome: str,
    detail: str | None,
) -> None:
    claim = await worker_claim(http, server, point.request("old-release") + fields, version=version)
    if source_missing:
        del server.specs[claim.source_spec_sha256]
    worker = WorkerCoordinator(str(replica.base_url), WORKER_TOKEN, drain=proof_call_driver.drain)
    pins = CallPins(tmp_path, worker)
    try:
        await asyncio.to_thread(
            run_call,
            worker,
            argparse.Namespace(max_heap=1000, cooperate_dir=None, cache_limit_gb=32, cache_min_free_gb=0),
            proof_call_driver,
            Protection(None, None),
            claim,
            pins,
            Phases(),
            time.monotonic(),
            received=time.monotonic(),
        )
        [tail] = await follow(http, str(claim.call_id))
        assert tail["outcome"] == outcome
        assert detail is None or tail["detail"] == detail
        assert not Path(proof_call_driver.root).exists()
    finally:
        await asyncio.to_thread(pins.close)
        worker.close()


async def check_edit_tail(reaper: Reaper, tail: Path, stop: Path, *, ready: bool) -> None:
    scratch = Path(tail.read_text())
    if ready:
        assert reaper.busy() and (scratch / "request").is_file()
        assert not list(tail.with_name("memory").glob("pending-start-*"))
        stop.touch()
        await asyncio.to_thread(reaper.stop)
    else:
        assert reaper.running is None
    assert not scratch.exists()


def set_up_edit_tail(monkeypatch: pytest.MonkeyPatch, tail: Path, claim: CallClaim, source: str, handoff: str) -> None:
    tail.with_name("action.lock").touch()
    monkeypatch.setenv("HOLBUILD_TEST_CALL_TAIL", str(tail))
    monkeypatch.setenv("HOLBUILD_TEST_CALL_HANDOFF", handoff)
    failed = Point(str(claim.call_id), str(claim.attempt_token), "edit", file=source)
    handle = failed.request("fixture").splitlines()[1].removeprefix("handle=")
    monkeypatch.setenv("HOLBUILD_TEST_CALL_HANDLE", handle if handoff.startswith("failed") else "")
    if handoff == "no_reaper_thread":
        start = threading.Thread.start

        def start_except_reaper(thread: threading.Thread) -> None:
            if thread.name.endswith("(_reap)"):
                raise RuntimeError("can't start new thread")
            start(thread)

        monkeypatch.setattr(threading.Thread, "start", start_except_reaper)


@pytest.mark.parametrize(
    ("version", "goal_differences", "edit_driver", "scan_requested", "handoff"),
    [
        ("0.15.78", "", False, False, ""),
        ("0.15.79", "", True, False, ""),
        ("0.15.89", "", True, False, ""),
        ("0.15.89", "false", True, False, ""),
        ("0.15.89", "true", False, False, ""),
        ("0.15.90", "true", True, False, ""),
        ("0.15.91", "true", True, False, ""),
        ("0.15.92", "true", True, False, ""),
        ("0.15.89", "", False, True, ""),
        ("0.15.89", "true", False, True, ""),
        ("0.15.90", "", True, True, ""),
        ("0.15.90", "true", True, True, ""),
        ("0.15.90", "", True, False, "passed"),
        ("0.15.90", "", True, False, "failed_ready"),
        ("0.15.90", "", True, False, "failed_pending"),
        ("0.15.90", "", True, False, "lock_unavailable"),
        ("0.15.90", "", True, False, "no_reaper_thread"),
        ("0.15.89", "", True, False, "older"),
    ],
)
async def test_edit_worker_reserves_memory_before_relaying_result(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    cache,
    proof_call_driver: Releases,
    server: Server,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    version: str,
    goal_differences: str,
    edit_driver: bool,
    scan_requested: bool,
    handoff: str,
) -> None:
    checkout = spec("checkout")
    point = await save_point(http, cache, "edit", checkout=checkout)
    text = b"Theory edited"
    digest = sha256(text).hexdigest()
    goal_format = f"goal_differences={goal_differences}\n" if goal_differences else ""
    call_id = await start_call(
        http,
        (
            f"holbuild-edit-check-v1\ninvocation={uuid4()}\ntheory=pkg:edit\n"
            f"action={input_key(point.name)}\nattempt={point.attempt}\nhost=saver\n"
            f"checkout={checkout}\nrecord={spec('record')}\nfile={digest}\n"
            f"source={text.hex()}\nprepare=true\n{goal_format}" + ("scan_failures=1\n" if scan_requested else "")
        ),
    )
    opted_in = goal_differences == "true"
    if opted_in:
        for via_work in (False, True):
            legacy = await call_claim(http, accept_edits=True, via_work=via_work)
            assert legacy.status_code == 204
    response = await call_claim(
        http,
        worker="edit-worker",
        accept_edits=True,
        accept_goal_differences=opted_in,
        via_work=opted_in and edit_driver,
    )
    response.raise_for_status()
    claim = CallClaim.from_wire(response.json())
    assert str(claim.call_id) == call_id and claim.previous_source == point.file
    server.specs[claim.source_spec_sha256] = f"holbuild-version={version}\n"
    tail = tmp_path / "tail-scratch"
    stop_tail = tmp_path / "stop-tail"
    action_lock = tmp_path / "action.lock"
    monkeypatch.setenv("HOLBUILD_REMOTE_EDIT_PREPARATION", "1")
    monkeypatch.setenv("HOLBUILD_TEST_CALL_PREPARATION", "1" if version == "0.15.92" else "")
    if handoff:
        set_up_edit_tail(monkeypatch, tail, claim, digest, handoff)
    if version != "0.15.78":
        driver = Path(proof_call_driver.baked_root) / f"v{version}/bin/holbuild"
        driver.parent.mkdir(parents=True)
        driver.write_text("""#!/usr/bin/env python3
import fcntl
import json
import os
import socket
import sys
from pathlib import Path
from time import monotonic, sleep

if sys.argv[1:] == ["sandbox-check"]:
    sys.exit(0)
cooperate_dir = Path(sys.argv[sys.argv.index("--cooperate-dir") + 1])
assert Path("call-attempt").read_text() == os.environ["HOLBUILD_PROBE_LEASE"]
assert len(Path("previous-source").read_text()) == 64
assert os.environ.get("HOLBUILD_REMOTE_EDIT_PREPARATION", "") == os.environ["HOLBUILD_TEST_CALL_PREPARATION"]
fields = dict(line.split("=", 1) for line in Path("request").read_text().splitlines()[1:])
with socket.socket(socket.AF_UNIX) as bridge:
    bridge.connect("bridge")

    def emit(tag, payload):
        bridge.sendall(f"{tag} {len(payload)}\\n".encode() + payload)
        assert bridge.recv(1) == b"A"

    emit("admit", b"")
    assert any(p.read_text() == str(os.getpid()) for p in cooperate_dir.glob("pending-start-*"))
    tail = os.environ.get("HOLBUILD_TEST_CALL_TAIL")
    if tail:
        action_lock = Path(tail).with_name("action.lock").open("a")
        fcntl.lockf(action_lock, fcntl.LOCK_EX)
        emit("edit-build", json.dumps({"input_key": fields["action"], "spec_sha256": "f" * 64}).encode())
    handle = os.environ.get("HOLBUILD_TEST_CALL_HANDLE")
    handoff = os.environ.get("HOLBUILD_TEST_CALL_HANDOFF")
    verdict = {
        "verdict": "failed" if handle else "passed", "action": fields["action"], "file": fields["file"],
        "record": fields["record"], "prepare": fields["prepare"] == "true", "detail": "", "execution_rows": "",
        "statistics": {"phases_ms": {"admit": 1}, "executions": 0},
    }
    if handle:
        verdict["handles"] = [handle]
    emit("edit-result", json.dumps(verdict).encode())
    if tail:
        if not handle:
            emit("edit-publication", json.dumps({
                "action": fields["action"], "status": "not_stored", "error": "fixture", "phases_ms": {},
            }).encode())
        elif handoff == "failed_ready":
            emit("edit-probes-ready", b"")
        action_lock.close()
        if handoff == "lock_unavailable":
            lock_path = Path(action_lock.name)
            lock_path.unlink()
            lock_path.mkdir()
        Path(tail).write_text(os.getcwd())
    emit("status", b"completed")
    if tail:
        stop = Path(tail).with_name("stop-tail")
        deadline = monotonic() + (4 if handoff in {"failed_pending", "lock_unavailable", "older"} else 20)
        while not stop.exists() and monotonic() < deadline:
            sleep(0.01)
        assert Path("request").is_file()
""")
        driver.chmod(0o755)
    meminfo = tmp_path / "meminfo"
    meminfo.write_text("MemTotal: 65536000 kB\nMemAvailable: 16777216 kB\n")
    monkeypatch.setenv("HOLBUILD_TEST_MEMINFO", str(meminfo))
    worker = WorkerCoordinator(str(replica.base_url), WORKER_TOKEN, drain=proof_call_driver.drain)
    pins = CallPins(tmp_path, worker)
    reaper = Reaper(proof_call_driver.drain, str(action_lock)) if handoff else None
    preparations = PreparationQueue(
        tmp_path,
        worker,
        worker="edit-worker",
        cooperate_dir=str(tmp_path / "memory"),
        max_heap=1000,
    )
    try:
        await asyncio.to_thread(
            run_call,
            worker,
            argparse.Namespace(
                max_heap=1000, cooperate_dir=str(tmp_path / "memory"), cache_limit_gb=32, cache_min_free_gb=0
            ),
            proof_call_driver,
            Protection(None, None),
            claim,
            pins,
            Phases(),
            time.monotonic(),
            received=time.monotonic(),
            preparations=preparations,
            reaper=reaper,
        )
        rows = await follow(http, call_id)
        if reaper is not None:
            await check_edit_tail(reaper, tail, stop_tail, ready=handoff in {"passed", "failed_ready"})
            if handoff in {"passed", "lock_unavailable", "no_reaper_thread", "older"}:
                frame, publication, terminal = rows
                assert publication["frame"]["kind"] == "edit-publication"
                rows = [frame, terminal]
        if edit_driver:
            frame, terminal = rows
            assert frame["frame"]["kind"] == "edit-result"
            verdict = json.loads(b64decode(frame["frame"]["content"]))
            expected_verdict = "failed" if handoff.startswith("failed") else "passed"
            assert (verdict["verdict"], verdict["file"]) == (expected_verdict, digest)
            assert terminal["state"] == "done"
            receipt = await http.get(f"/v1/calls/{call_id}/receipt", headers=CLIENT)
            receipt.raise_for_status()
            [finished] = receipt.json()["attempts"]
            assert finished["outcome"] == "done"
        else:
            (terminal,) = rows
            if scan_requested:
                assert terminal["outcome"] == "failed"
                assert "failure scan" in terminal["detail"] and "0.15.90" in terminal["detail"]
            else:
                assert terminal["outcome"] == "unavailable"
    finally:
        if reaper is not None:
            stop_tail.touch()
            await asyncio.to_thread(reaper.stop)
        await asyncio.to_thread(preparations.close)
        await asyncio.to_thread(pins.close)
        worker.close()


async def test_worker_acks_committed_frame_even_if_taking_the_pin_fails(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    point: Point,
    proof_call_driver: Releases,
    server: Server,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    request = point.request("lost-pin")
    claim = await worker_claim(http, server, request)
    worker = WorkerCoordinator(str(replica.base_url), WORKER_TOKEN, drain=proof_call_driver.drain)
    pins = CallPins(tmp_path, worker)
    last_pin = threading.Event()

    def lose_pin(call_id: UUID, family: str) -> None:
        last_pin.set()
        named_family_lease(tmp_path, request).unlink()
        raise FileNotFoundError("lease was removed")

    monkeypatch.setattr(pins, "pin", lose_pin)
    try:
        await asyncio.to_thread(
            run_call,
            worker,
            argparse.Namespace(max_heap=1000, cooperate_dir=None, cache_limit_gb=32, cache_min_free_gb=0),
            proof_call_driver,
            Protection(None, None),
            claim,
            pins,
            Phases(),
            time.monotonic(),
            received=time.monotonic(),
        )
        assert last_pin.is_set()
        frame, tail = await follow(http, str(claim.call_id))
        assert frame["type"] == "frame"
        assert tail["state"] == tail["outcome"] == "failed"
    finally:
        await asyncio.to_thread(pins.close)
        worker.close()


@pytest.mark.parametrize(("stop", "outcome"), [("wall", "failed"), ("cancel", "cancelled")])
async def test_worker_stops_during_release_preparation(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    point: Point,
    proof_call_driver: Releases,
    server: Server,
    tmp_path: Path,
    stop: str,
    outcome: str,
) -> None:
    claimed = await worker_claim(http, server, point.request("cold-release"))
    claim = replace(claimed, wall_s=1 if stop == "wall" else None, lease_s=3)
    releases = replace(proof_call_driver, baked_root=str(tmp_path / "no-baked"))
    worker = WorkerCoordinator(str(replica.base_url), WORKER_TOKEN, drain=releases.drain)
    pins = CallPins(tmp_path, worker)
    root = Path(releases.root)
    root.mkdir()
    running = None
    spec_gate = threading.Event() if stop == "wall" else None
    server.hold_body = spec_gate
    try:
        with (root / f"v{CALL_DRIVER_VERSION}.lock").open("a") as lock:
            if spec_gate is None:
                fcntl.flock(lock, fcntl.LOCK_EX)
            running = asyncio.create_task(
                asyncio.to_thread(
                    run_call,
                    worker,
                    argparse.Namespace(max_heap=1000, cooperate_dir=None, cache_limit_gb=32, cache_min_free_gb=0),
                    releases,
                    Protection(None, None),
                    claim,
                    pins,
                    Phases(),
                    time.monotonic(),
                    received=time.monotonic(),
                )
            )
            if stop == "cancel":
                response = await http.post(f"/v1/calls/{claim.call_id}/cancel", headers=CLIENT)
                assert response.status_code == 200
            assert not await asyncio.wait_for(asyncio.shield(running), 5)
        [tail] = await follow(http, str(claim.call_id))
        assert tail["outcome"] == outcome
        assert server.spec_reads >= 1
        assert not (root / f"v{CALL_DRIVER_VERSION}").exists()
    finally:
        if spec_gate is not None:
            spec_gate.set()
        if running is not None and not running.done():
            await running
        await asyncio.to_thread(pins.close)
        worker.close()


async def test_worker_drains_when_frame_posts_outlast_the_call_limit(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    point: Point,
    proof_call_driver: Releases,
    server: Server,
    tmp_path: Path,
) -> None:
    worker = UnreachableFrameRoute(str(replica.base_url), WORKER_TOKEN, drain=proof_call_driver.drain)
    pins = CallPins(tmp_path, worker)
    request = point.request("limit-with-frame-in-flight") + "wall=3\n"
    claimed = await worker_claim(http, server, request)
    running = asyncio.create_task(
        asyncio.to_thread(
            run_call,
            worker,
            argparse.Namespace(max_heap=1000, cooperate_dir=None, cache_limit_gb=32, cache_min_free_gb=0),
            proof_call_driver,
            Protection(None, None),
            claimed,
            pins,
            Phases(),
            time.monotonic(),
            received=time.monotonic(),
        )
    )
    try:
        assert not await asyncio.wait_for(asyncio.shield(running), timeout=16)
        assert worker.posts >= 2
        assert (await follow(replica, str(claimed.call_id)))[0]["outcome"] == "failed"
        assert sweep_can_lock(named_family_lease(tmp_path, request))
    finally:
        if not running.done():
            proof_call_driver.drain.seconds = 0
            proof_call_driver.drain.request()
            await running
        await asyncio.to_thread(pins.close)
        worker.close()


async def test_worker_leaves_a_locally_expired_call_available_for_another_attempt(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    point: Point,
    proof_call_driver: Releases,
    server: Server,
    tmp_path: Path,
) -> None:
    request = point.request("lost-lease")
    claim = replace(await worker_claim(http, server, request), lease_s=3)
    worker = UnreachableHeartbeatRoute(str(replica.base_url), WORKER_TOKEN, drain=proof_call_driver.drain)
    pins = CallPins(tmp_path, worker)
    try:
        await asyncio.to_thread(
            run_call,
            worker,
            argparse.Namespace(max_heap=1000, cooperate_dir=None, cache_limit_gb=32, cache_min_free_gb=0),
            proof_call_driver,
            Protection(None, None),
            claim,
            pins,
            Phases(),
            time.monotonic(),
            received=time.monotonic(),
        )
        call_id, token = str(claim.call_id), str(claim.attempt_token)
        assert (await call_claim(http, worker="proof-worker")).status_code == 204
        retry = await take_call(http, call_id)
        assert retry != token
        assert (await finish(http, call_id, retry)).status_code == 200
        frame, tail = await follow(http, call_id)
        assert frame["type"] == "frame"
        assert tail["state"] == "done"
    finally:
        await asyncio.to_thread(pins.close)
        worker.close()


async def test_worker_retries_a_lost_frame_answer_during_drain(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    point: Point,
    proof_call_driver: Releases,
    server: Server,
    tmp_path: Path,
) -> None:
    worker = LostFrameAnswer(str(replica.base_url), WORKER_TOKEN, drain=proof_call_driver.drain)
    worker.during_drain = True
    pins = CallPins(tmp_path, worker)
    try:
        request = point.request("draining")
        claim = await worker_claim(http, server, request)
        await asyncio.to_thread(
            run_call,
            worker,
            argparse.Namespace(max_heap=1000, cooperate_dir=None, cache_limit_gb=32, cache_min_free_gb=0),
            proof_call_driver,
            Protection(None, None),
            claim,
            pins,
            Phases(),
            time.monotonic(),
            received=time.monotonic(),
        )
        assert worker.posts == 3
        assert [row["type"] for row in await follow(replica, str(claim.call_id))] == ["frame", "tail"]
        assert not sweep_can_lock(named_family_lease(tmp_path, request))
    finally:
        await asyncio.to_thread(pins.close)
        worker.close()


async def test_worker_retries_a_frame_and_releases_pins_after_collection_and_expiry(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    point: Point,
    coordinator: Coordinator,
    proof_call_driver: Releases,
    server: Server,
    tmp_path: Path,
) -> None:
    worker = LostFrameAnswer(str(replica.base_url), WORKER_TOKEN, drain=proof_call_driver.drain)
    pins = CallPins(tmp_path, worker)
    try:

        async def run(request: str) -> str:
            claimed = await worker_claim(http, server, request)
            assert not await asyncio.to_thread(
                run_call,
                worker,
                argparse.Namespace(max_heap=1000, cooperate_dir=None, cache_limit_gb=32, cache_min_free_gb=0),
                proof_call_driver,
                Protection(None, None),
                claimed,
                pins,
                Phases(),
                time.monotonic(),
                received=time.monotonic(),
            )
            return str(claimed.call_id)

        request = point.request("find")
        first = await run(request)
        assert worker.posts == 2
        rows = await follow(replica, first)
        assert [row["type"] for row in rows] == ["frame", "tail"]
        assert rows[0]["frame"]["content"] == "d29ya2VyIHByb29m"
        assert rows[1]["state"] == "done"
        path = named_family_lease(tmp_path, request)
        assert not sweep_can_lock(path)
        second = await run(point.request("verify"))
        assert (await follow(replica, second))[-1]["state"] == "done"
        assert (await collect(replica, first, 1)).json()["collected"]
        await asyncio.to_thread(pins.sweep)
        assert not sweep_can_lock(path)
        async with coordinator.engine.begin() as conn:
            await conn.execute(
                sa.update(records.batches)
                .where(records.batches.c.id == UUID(second))
                .values(
                    created_at=datetime.now(UTC) - timedelta(days=8),
                )
            )
        await coordinator.delete_expired()
        await asyncio.to_thread(pins.sweep)
        assert sweep_can_lock(path)
    finally:
        await asyncio.to_thread(pins.close)
        worker.close()


async def test_worker_killed_after_emit_leaves_the_frame_deliverable(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    point: Point,
    coordinator: Coordinator,
    proof_call_driver: Releases,
    server: Server,
    tmp_path: Path,
) -> None:
    claim = await worker_claim(http, server, point.request("killed"))
    process = await asyncio.create_subprocess_exec(
        sys.executable,
        "-c",
        """
import argparse
import json
import os
import sys
import time
from pathlib import Path
from remote_exec.call_work import CallClaim
from remote_exec.worker.call_pins import CallPins
from remote_exec.worker.calls import run_call
from remote_exec.worker.client import Coordinator
from remote_exec.worker.protection import Protection
from remote_exec.worker.releases import Releases
from remote_exec.worker.telemetry import Phases

url, cache, baked, release_root, data = sys.argv[1:]
# Retained family leases can push both worker sockets past select's fd limit.
while os.open(os.devnull, os.O_RDONLY) < 1024:
    pass
worker = Coordinator(url, os.environ["REMOTE_EXEC_WORKER_TOKEN"])
root = Path(os.environ["HOLBUILD_CACHE"])
release = Releases(release_root, "", cache, None, baked_root=baked, drain=worker.drain)
run_call(worker, argparse.Namespace(max_heap=1000, cooperate_dir=None, cache_limit_gb=32, cache_min_free_gb=0), release,
         Protection(None, None), CallClaim.from_wire(json.loads(data)), CallPins(root, worker),
         Phases(), time.monotonic(), received=time.monotonic())
""",
        str(replica.base_url),
        proof_call_driver.remote_cache,
        proof_call_driver.baked_root,
        proof_call_driver.root,
        json.dumps(asdict(claim), default=str),
        env={**os.environ, "REMOTE_EXEC_WORKER_TOKEN": WORKER_TOKEN},
    )
    try:
        assert await asyncio.wait_for(process.wait(), 10) == -9
        call_id = str(claim.call_id)
        async with replica.stream("GET", f"/v1/calls/{call_id}/follow", headers=CLIENT) as stream:
            assert stream.status_code == 200
            async with asyncio.timeout(2):
                async for line in stream.aiter_lines():
                    if line:
                        assert json.loads(line)["frame"]["content"] == "d29ya2VyIHByb29m"
                        break
                else:
                    pytest.fail("worker's acknowledged frame was lost")
        assert sweep_can_lock(named_family_lease(tmp_path, claim.request))
    finally:
        if process.returncode is None:
            process.kill()
            await process.wait()
