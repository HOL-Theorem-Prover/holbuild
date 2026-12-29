from __future__ import annotations

import asyncio
import hashlib
from collections.abc import Callable, Iterator, Mapping, Sequence
from contextlib import AbstractAsyncContextManager, contextmanager
from dataclasses import asdict, dataclass
from datetime import datetime, timedelta
from typing import TYPE_CHECKING, Any
from uuid import UUID, uuid4

import httpx
from pydantic import BaseModel, Field, SecretStr, TypeAdapter
from sqlalchemy import DateTime, Executable, TextClause, event, func, select, text

from remote_exec.coordinator import Coordinator, HostReport, Settings, records

if TYPE_CHECKING:
    import pytest
    from sqlalchemy.engine import Engine
    from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine

    from remote_exec.coordinator import _RankingRead

CLIENT_TOKEN = "client-secret"
WORKER_TOKEN = "worker-secret"
CLIENT = {"Authorization": f"Bearer {CLIENT_TOKEN}"}
WORKER = {"Authorization": f"Bearer {WORKER_TOKEN}"}
D1 = "d" * 64
D2 = "e" * 64


SqlScalar = str | bytes | int | float | UUID | datetime | timedelta | None
SqlParameter = SqlScalar | Sequence[SqlScalar | tuple[SqlScalar, ...]]


async def lease_tokens(connection: AsyncConnection, batch_id: UUID) -> dict[str, UUID]:
    rows = await connection.execute(
        select(records.lease_key, records.lease_token).where(records.lease_batch == batch_id)
    )
    return dict(rows.tuples().all())


async def database_now(engine: AsyncEngine) -> datetime:
    async with engine.connect() as conn:
        result = await conn.execute(select(func.clock_timestamp(type_=DateTime(timezone=True))))
        return result.scalar_one()


class ExplainNode(BaseModel):
    actual_rows: float = Field(alias="Actual Rows")
    loops: int = Field(alias="Actual Loops")
    filtered: float = Field(0, alias="Rows Removed by Filter")
    join_filtered: float = Field(0, alias="Rows Removed by Join Filter")
    rechecked: float = Field(0, alias="Rows Removed by Index Recheck")
    children: list[ExplainNode] = Field(default_factory=list, alias="Plans")
    hit_blocks: int = Field(0, alias="Shared Hit Blocks")
    read_blocks: int = Field(0, alias="Shared Read Blocks")
    index_name: str | None = Field(None, alias="Index Name")

    def rows_handled(self) -> float:
        rows = self.actual_rows + self.filtered + self.join_filtered + self.rechecked
        return rows * self.loops + sum(child.rows_handled() for child in self.children)

    def indexes(self) -> Iterator[str]:
        if self.index_name is not None:
            yield self.index_name
        for child in self.children:
            yield from child.indexes()


class ExplainResult(BaseModel):
    plan: ExplainNode = Field(alias="Plan")
    execution_ms: float = Field(alias="Execution Time")


_EXPLAIN_RESULTS = TypeAdapter(list[ExplainResult])


def pause_first_empty_ranking(
    coordinator: Coordinator, monkeypatch: pytest.MonkeyPatch, ranked: asyncio.Event, resume: asyncio.Event,
) -> None:
    current_ranking = coordinator._current_ranking

    async def pause_first_read(tiers: tuple[str, ...], *, after: float = 0) -> _RankingRead:
        reading = await current_ranking(tiers, after=after)
        if not ranked.is_set():
            assert not reading.ranking.heap
            ranked.set()
            await resume.wait()
        return reading

    monkeypatch.setattr(coordinator, "_current_ranking", pause_first_read)

async def explain(
    connection: AsyncConnection, statement: Executable, parameters: Mapping[str, SqlParameter], *,
    buffers: bool = False,
) -> ExplainResult:
    options = "ANALYZE, BUFFERS, FORMAT JSON" if buffers else "ANALYZE, FORMAT JSON"
    if isinstance(statement, TextClause):
        result = await connection.execute(text(f"EXPLAIN ({options}) {statement.text}"), parameters)
    else:
        compiled = statement.compile(dialect=connection.dialect)
        expanded = compiled.construct_expanded_state(parameters)
        result = await connection.exec_driver_sql(
            f"EXPLAIN ({options}) {expanded.statement}", expanded.positional_parameters,
        )
    (explained,) = _EXPLAIN_RESULTS.validate_python(result.scalar_one())
    return explained


@contextmanager
def sql_listener(engine: Engine, name: str, callback: Callable[..., None]) -> Iterator[None]:
    event.listen(engine, name, callback)
    try:
        yield
    finally:
        event.remove(engine, name, callback)


@contextmanager
def watch_batch_turn(
    coordinator: Coordinator, batch_id: UUID, monkeypatch: pytest.MonkeyPatch, *, requests: int = 1,
) -> Iterator[asyncio.Event]:
    enter = coordinator.batch_turns.enter
    requested = asyncio.Event()
    remaining = requests

    def observe(batch: UUID, *, shared: bool = False) -> AbstractAsyncContextManager[None]:
        nonlocal remaining
        if batch == batch_id:
            remaining -= 1
            if remaining == 0:
                requested.set()
        return enter(batch, shared=shared)

    with monkeypatch.context() as patch:
        patch.setattr(coordinator.batch_turns, "enter", observe)
        yield requested


def input_key(name: str) -> str:
    return hashlib.sha256(name.encode()).hexdigest()


def ac_key(name: str) -> str:
    return hashlib.sha256(f"holbuild-remote-ac-v1\n{input_key(name)}\n".encode()).hexdigest()


async def set_attempt_wait(engine: AsyncEngine, token: str, wait: timedelta) -> None:
    async with engine.begin() as conn:
        await conn.execute(
            records.attempts.update()
            .where(records.attempt_token == UUID(token))
            .values(ready_at=records.attempt_leased - wait)
        )


async def backdate_leases(engine: AsyncEngine, name: str | None = None) -> None:
    sql = "UPDATE leases SET expires_at = now() - interval '1 second'"
    async with engine.begin() as conn:
        if name is None:
            await conn.execute(text(sql))
        else:
            await conn.execute(text(sql + " WHERE input_key = :key"), {"key": input_key(name)})


async def seed_layered_batch(
    connection: AsyncConnection, batch_id: UUID, *, width: int, layers: int, parents: int,
    ahead_cap: int | None = None, roots_running: bool = False,
) -> None:
    values = {
        "id": batch_id, "width": width, "parents": parents, "n": width * layers,
        "ahead_cap": ahead_cap, "roots_running": roots_running,
    }
    await connection.execute(
        text("INSERT INTO batches (id, state, profile, ahead_cap) VALUES (:id, 'running', 'default', :ahead_cap)"),
        values,
    )
    await connection.execute(
        text(
            "INSERT INTO actions (batch_id, input_key, ac_key, spec_sha256, theory, remaining_deps, state, tier) "
            "SELECT :id, 'k' || g, 'ac' || g, 's', 'pkg:t' || g, CASE WHEN g < :width THEN 0 ELSE :parents END, "
            "CASE WHEN g < :width AND :roots_running THEN 'running' ELSE 'waiting' END, "
            "'standard' FROM generate_series(0, :n - 1) g"
        ),
        values,
    )
    await connection.execute(
        text(
            "INSERT INTO edges (batch_id, input_key, parent_key) "
            "SELECT :id, 'k' || g, 'k' || ((g / :width - 1) * :width + (g + p) % :width) "
            "FROM generate_series(:width, :n - 1) g, generate_series(0, :parents - 1) p"
        ),
        values,
    )


def spec(name: str) -> str:
    return hashlib.sha256(f"spec {name}".encode()).hexdigest()


def batch_text(
    names: list[str], edges: list[tuple[str, str]] | None = None, *, theories: dict[str, str] | None = None
) -> str:
    theories = theories or {}
    lines = ["holbuild-action-batch-v1"]
    lines += [f"action {input_key(n)} {ac_key(n)} {spec(n)} pkg:{theories.get(n, n)}" for n in names]
    lines += [f"edge {input_key(child)} {input_key(parent)}" for child, parent in edges or []]
    return "\n".join(lines) + "\n"


@dataclass(frozen=True)
class BatchGraph:
    actions: list[str]
    edges: list[tuple[str, str]]


def mixed_dags() -> Iterator[BatchGraph]:
    for i in range(24):
        actions = [f"mixed-dag-{i}-{j}" for j in range(64)]
        yield BatchGraph(actions, list(zip(actions[32:], actions[:32], strict=True)))


def gate_dag() -> BatchGraph:
    actions = [f"gate-{i}" for i in range(7529)]
    roots = actions[:320]
    edges = [(name, roots[(i + j) % len(roots)])
             for i, name in enumerate(actions[len(roots):]) for j in range(11)]
    return BatchGraph(actions, edges)


def inline_line(content: bytes) -> str:
    """A batch line carrying ``content`` inline."""
    return f"inline {hashlib.sha256(content).hexdigest()} {content.hex()}\n"


def result(name: str, status: str, failure: str | None = None, **extra: str) -> str:
    lines = ["holbuild-action-result-v1", f"spec={spec(name)}", f"input-key={input_key(name)}", f"status={status}"]
    if failure:
        lines.append(f"failure={failure}")
    lines += [f"{k.replace('_', '-')}={v}" for k, v in extra.items()]
    lines += ["wall-ms=10"] + ([] if "detail" in extra or "log" in extra else [f"log={'a' * 64} 12"])
    return "\n".join(lines) + "\n"


async def submit(
    http: httpx.AsyncClient, names: list[str], edges: list[tuple[str, str]] | None = None, **params: str | int
) -> str:
    return await submit_text(http, batch_text(names, edges), params=params)


async def submit_text(
    http: httpx.AsyncClient, text: str, *, params: dict[str, str | int] | None = None, checkout: str | None = None,
    timeout: float | None = None,
) -> str:
    headers = CLIENT if checkout is None else {**CLIENT, "Holbuild-Checkout": checkout}
    response = await http.post("/v1/batches", content=text, headers=headers, params=params,
                               timeout=httpx.USE_CLIENT_DEFAULT if timeout is None else timeout)
    assert response.status_code == 201, response.text
    return response.json()["batch_id"]


async def states(http: httpx.AsyncClient, batch_id: str) -> dict[str, str]:
    response = await http.get(f"/v1/batches/{batch_id}", headers=CLIENT)
    assert response.status_code == 200
    return {a["theory"].removeprefix("pkg:"): a["state"] for a in response.json()["actions"]}


async def batch(http: httpx.AsyncClient, batch_id: str) -> dict[str, Any]:
    return (await http.get(f"/v1/batches/{batch_id}", headers=CLIENT)).json()


async def post_claim(
    http: httpx.AsyncClient, body: dict[str, Any], *, timeout: float | None = None
) -> httpx.Response:
    return await http.post(
        "/v1/work/claim", json=body, headers=WORKER, timeout=httpx.USE_CLIENT_DEFAULT if timeout is None else timeout
    )


async def claim(
    http: httpx.AsyncClient, tier: str = "standard", worker: str | None = None, **fields: Any
) -> dict[str, Any] | None:
    """A claim by ``worker``, by default one not seen before: a worker that claims again holds none of its leases."""
    worker = f"w-{uuid4().hex[:8]}" if worker is None else worker
    response = await post_claim(http, {"tier": tier, "worker": worker, **fields})
    if response.status_code == 204:
        return None
    assert response.status_code == 200, response.text
    return response.json()


async def claim_named(http: httpx.AsyncClient, name: str, tier: str = "standard", worker: str | None = None) -> str:
    claimed = await claim(http, tier, worker)
    assert claimed is not None and claimed["theory"] == f"pkg:{name}", claimed
    return claimed["attempt_token"]


async def claim_all(http: httpx.AsyncClient, count: int) -> dict[str, str]:
    """Claim ``count`` actions, in whatever order the coordinator hands them out; their tokens by name."""
    tokens: dict[str, str] = {}
    for _ in range(count):
        claimed = await claim(http)
        assert claimed is not None
        tokens[claimed["theory"].removeprefix("pkg:")] = claimed["attempt_token"]
    return tokens


async def complete(http: httpx.AsyncClient, token: str, record: str, *, draining: bool = False) -> httpx.Response:
    headers = {**WORKER, "Holbuild-Draining": "1"} if draining else WORKER
    return await http.post(f"/v1/work/{token}/complete", content=record, headers=headers)


async def complete_built(
    http: httpx.AsyncClient, cache: FakeCache, token: str, name: str, **extra: str
) -> None:
    cache.keys.add(ac_key(name))
    assert (await complete(http, token, result(name, "built", **extra))).status_code == 200


async def build(http: httpx.AsyncClient, cache: FakeCache, name: str) -> None:
    """Claim ``name``, publish it to the fake cache and complete it as built."""
    token = await claim_named(http, name)
    cache.keys.add(ac_key(name))
    assert (await complete(http, token, result(name, "built", peak_rss_mb="100"))).status_code == 200


async def wait_for_backend(observer: AsyncConnection, query: TextClause) -> int:
    """Poll for a backend PID in autocommit so each query sees fresh activity."""
    while (pid := await observer.scalar(query)) is None:
        await asyncio.sleep(0.01)
    return pid


async def notify_backend(coordinator: Coordinator, *, previous: int = 0, timeout_s: float = 4) -> int:
    async with asyncio.timeout(timeout_s), coordinator.engine.connect() as conn:
        observer = await conn.execution_options(isolation_level="AUTOCOMMIT")
        return await wait_for_backend(
            observer,
            text(
                "SELECT pid FROM pg_stat_activity WHERE datname = current_database() AND pid <> :previous "
                "AND application_name = 'holbuild-call-listener'"
            ).bindparams(previous=previous),
        )


async def blocked_by(observer: AsyncConnection, pid: int) -> int:
    query = text("SELECT pid FROM pg_stat_activity WHERE :pid = ANY(pg_blocking_pids(pid))").bindparams(pid=pid)
    return await wait_for_backend(observer, query)


async def wait_until(condition: Callable[[], bool], timeout: float | None = None) -> None:
    """Wait for ``condition``; with ``timeout``, fail if it doesn't hold within that many seconds."""
    async with asyncio.timeout(timeout):
        while not condition():
            await asyncio.sleep(0.01)


async def contention_lines(coordinator: Coordinator, caplog: pytest.LogCaptureFixture) -> list[str]:
    """The claim contention lines logged, once those still reading their counts are."""
    await asyncio.gather(*coordinator.contention_logs)
    return [r.getMessage() for r in caplog.records if r.name == "uvicorn.claims" and r.getMessage().startswith("claim contention ")]


async def submit_as(
    http: httpx.AsyncClient, name: str, theory: str, priority: int = 0, action_class: str = "build",
    checkout: str | None = None,
) -> UUID:
    """A batch of one action, ``name``, building ``pkg:<theory>`` (or running a script in it: ``action_class``), from
    client checkout ``checkout`` if given."""
    text = batch_text([name], theories={name: theory})
    params = {"priority": priority, "class": action_class}
    return UUID(await submit_text(http, text, params=params, checkout=checkout))


def make_host_report(
    host_id: str,
    *,
    cpu_idle_pct: float | None = 50.0,
    mem_available: int = 40 << 30,
    reserved: int = 6 << 30,
    leases: int = 0,
    memory_short: bool = False,
    rank: int = 0,
    disk_free: int | None = None,
) -> HostReport:
    return HostReport(
        id=host_id, cpu_idle_pct=cpu_idle_pct, mem_total=64 << 30, mem_available=mem_available,
        budget=52 << 30, reserved=reserved, leases=leases, memory_short=memory_short, rank=rank, disk_free=disk_free,
    )


@dataclass(frozen=True, slots=True)
class Point:
    batch: str
    attempt: str
    name: str = "point"
    file: str = "a" * 64
    deps: str = "b" * 64

    def request(self, invocation: str, *, file: str | None = None, deps: str | None = None) -> str:
        runtime = "e" * 64
        key = f"holbuild-probe-points-v1\ndeps={self.deps}\nfile={self.file}\nruntime={runtime}\n"
        family = "probe-" + hashlib.sha256(key.encode()).hexdigest()
        return (
            "holbuild-call-request-v1\n"
            f"handle=holbuild probe-point\tfile={self.file}\tdeps={self.deps}\taction={input_key(self.name)}"
            f"\tattempt=4EE47A86620A764F\tlease={self.attempt}\tstate=saved\tfamily={family}"
            f"\truntime={runtime}\tpoint={self.file}\tgen={self.deps}\n"
            f"file={self.file if file is None else file}\ndeps={self.deps if deps is None else deps}\n"
            f"entry=Solver.enter\narguments={spec('arguments')}\ninvocation={invocation}\n"
        )


async def save_point(
    http: httpx.AsyncClient, cache: FakeCache, name: str, *, host: str | None = "saver", checkout: str | None = None,
    checkpoint_target: bool = False,
) -> Point:
    batch = await submit_text(http, batch_text([name]), checkout=checkout)
    report = asdict(make_host_report(host)) if host is not None else None
    lease = await claim(
        http, worker="source-worker", host=report,
        accept_calls=host is not None, accept_edits=host is not None, accept_goal_differences=host is not None,
    )
    assert lease is not None
    point = Point(batch, lease["attempt_token"], name)
    await complete_built(
        http,
        cache,
        point.attempt,
        name,
        log=spec("log"),
        proof_attempt="4EE47A86620A764F",
        proof_source=f"{point.file} {point.deps}",
        **({"checkpoint_target": "true"} if checkpoint_target else {}),
    )
    if report is not None:
        response = await http.post(
            "/v1/work/report",
            json={"tier": "standard", "worker": "source-worker", "host": report, "idle": True},
            headers=WORKER,
        )
        assert response.status_code == 204
    return point


async def start_call(http: httpx.AsyncClient, request: str) -> str:
    response = await http.post("/v1/calls", content=request, headers=CLIENT)
    assert response.status_code == 201, response.text
    return response.json()["call_id"]


def configure_burst_scaling(settings: Settings) -> None:
    settings.max_burst_workers = 576
    settings.scale_up_free_workers = 96
    settings.scale_up_hold_s = 180
    settings.scale_down_hold_s = 60


def make_settings(
    database_url: str = "unused", *, client_token: str = CLIENT_TOKEN, worker_token: str = WORKER_TOKEN,
    **overrides: Any,
) -> Settings:
    return Settings(
        database_url=database_url, client_token=SecretStr(client_token), worker_token=SecretStr(worker_token),
        **overrides,
    )


async def published(http: httpx.AsyncClient, token: str, ok: bool = True) -> None:
    response = await http.post(f"/v1/work/{token}/published", json={"ok": ok}, headers=WORKER)
    assert response.status_code == 204, response.text


class FakeCache:
    """bazel-remote holding holbuild entries: ``GET /ac/<key>`` answers 503 for ``broken``, an entry listing the
    blob for ``keys``, and 404 otherwise. It takes no other request."""

    def __init__(self) -> None:
        self.keys: set[str] = set()
        self.run_outputs: dict[str, str] = {}
        self.stale_run_outputs: dict[str, str] = {}
        self.broken: set[str] = set()
        self.asked: list[str] = []
        self.hold: asyncio.Event | None = None  # while set to an unset event, entry requests wait for it
        self.hold_only: set[str] | None = None  # if set, only the requests for these entries wait
        self.held = 0

    def publish_run(self, name: str, output: str, digest: str) -> None:
        manifest = f"holbuild-cache-action-v4\ninput_key={input_key(name)}\nkind=run\nblob output:{output} {digest}\n"
        checksum = hashlib.sha256(manifest.encode()).hexdigest()
        self.run_outputs[ac_key(name)] = (
            f"holbuild-remote-cache-action-v2\nmanifest-sha256 {checksum}\nmanifest-size {len(manifest)}\n"
            f"manifest-text-v1\n{manifest}"
        )

    async def handle_async(self, request: httpx.Request) -> httpx.Response:
        key = request.url.path.removeprefix("/ac/")
        if self.hold is not None and request.url.path.startswith("/ac/") and key in (self.hold_only or {key}):
            self.held += 1
            try:
                await self.hold.wait()
            finally:
                self.held -= 1
        return self.handle(request)

    def handle(self, request: httpx.Request) -> httpx.Response:
        path = request.url.path
        assert request.method == "GET" and path.startswith("/ac/")
        key = path.removeprefix("/ac/")
        self.asked.append(key)
        if key in self.broken:
            return httpx.Response(503)
        if key in self.stale_run_outputs and request.headers.get("Cache-Control") != "no-cache":
            return httpx.Response(200, text=self.stale_run_outputs[key])
        if key in self.run_outputs:
            return httpx.Response(200, text=self.run_outputs[key])
        if key not in self.keys:
            return httpx.Response(404)
        blob = hashlib.sha256(key.encode()).hexdigest()
        return httpx.Response(
            200,
            text=f"holbuild-remote-cache-action-v2\nmanifest-sha256 0\nmanifest-size 0\nblob {blob} 3\n"
            f"manifest-text-v1\nblob dat {blob}\n",
        )


class Settled(httpx.ASGITransport):
    """Handles each request once the releases already asked for have run, and answers it once the ones it asked
    for have too, so a test sees the effect of every release before its next request."""

    def __init__(self, app: object, coordinator: Coordinator) -> None:
        super().__init__(app=app)
        self.coordinator = coordinator

    async def handle_async_request(self, request: httpx.Request) -> httpx.Response:
        await self.coordinator.released()
        response = await super().handle_async_request(request)
        await self.coordinator.released()
        return response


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
    """Return the attempt token. With `action_class="run"`, run a script. With `pending`, report before upload."""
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


def locality_counts(coordinator: Coordinator, *names: str) -> dict[str, int]:
    return {name: getattr(coordinator.locality, name) for name in names}


def ran_on(coordinator: Coordinator, theory: str, *hosts: str) -> None:
    """``pkg:<theory>`` ran on each of ``hosts`` in turn, which have a worker each and are kept, saving its
    checkpoints."""
    coordinator.settings.warm_workers = len(hosts)
    for host in hosts:
        coordinator.report_worker(host, f"{host}-w", ["standard"])
        coordinator.locality_index.host_keys.setdefault(host, {})[f"pkg:{theory}"] = None
        coordinator.locality_index.last_host[f"pkg:{theory}"] = host
