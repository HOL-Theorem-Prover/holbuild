"""Every SQL statement of the coordinator, run against the database of a busy fleet just as a large batch arrives,
with a bound on the rows each handles.

A batch inserted since the database last analyzed its tables is in no statistics, so the planner takes it for about
one row and may plan a join as nested loops that reread the batch once per row: seconds per statement on a batch of
thousands of actions. The fleet's history is analyzed here, the arriving batch isn't, and each statement runs under
the default planner and with nested loops forced, the plan such an estimate leads to on a larger history. Rows
handled, unlike time, are the same on every run on the same data.

To add a statement to the coordinator, add it to STATEMENTS with parameters that make it do real work on the fleet,
and a budget of about twice the rows it handles; test_every_statement_has_a_budget fails until then.
"""

import ast
import asyncio
import hashlib
import json
import os
import random
from collections.abc import AsyncIterator, Callable, Iterator, Mapping
from contextlib import asynccontextmanager
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any
from uuid import UUID, uuid4

import httpx
import pytest
import pytest_asyncio
import sqlalchemy as sa
from conftest import single_action_statistics, upgrade
from helpers import (
    ExplainResult, FakeCache, SqlParameter, ac_key, batch_text, complete, explain, gate_dag, input_key, lease_tokens,
    result, spec, sql_listener,
)
from sqlalchemy.engine import make_url
from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine, create_async_engine

from remote_exec import coordinator as coordinator_module
from remote_exec.coordinator import Coordinator
from remote_exec.coordinator import call_queries as calls
from remote_exec.coordinator import calls as call_service
from remote_exec.coordinator import records as r
from remote_exec.coordinator import sql
from remote_exec.coordinator.locality import edit_key, theory_key
from remote_exec.formats import parse_batch

# The shape of a gate batch: its actions, the first ROOTS of which have no parents, and each later one up to FAN
# parents among those before it (about 85,000 edges).
ACTIONS, ROOTS, FAN = 5000, 1500, 48
# Finished batches of the last few days, without actions: a busy fleet finishes thousands an hour.
FINISHED_BATCHES = 50_000
READY_CALL, RETAINED_CALL, NEW_CALL, LEASED_CALL, ORPHANED_CALL = (UUID(int=100 + i) for i in range(5))
CALL_TOKEN, ANCHOR_TOKEN, ORPHANED_TOKEN = (UUID(int=105 + i) for i in range(3))
READY_EDIT, RETAINED_EDIT, EDIT_TOKEN = (UUID(int=108 + i) for i in range(3))
EDITED_ACTION = "e" * 64
REQUEST_SHA = "a" * 64
SCAN_POINT = "c" * 64
SCAN_GENERATION = "d" * 64
CALL_CONTROL = '{"pending":true,"target":"saver","outcome":"on_host","off_host":false,"refused":false,"released":false}'
CALL_SOURCE = '{"file":"' + "a" * 64 + '","deps":"' + "b" * 64 + '"}'
PEER_PROOF_RECEIPT = f'{{"lease":"{ANCHOR_TOKEN}","source":{CALL_SOURCE},"toolchain_exact":"{REQUEST_SHA}"}}'



def key(i: int, build: str = "") -> str:
    return hashlib.sha256(f"{build}k{i}".encode()).hexdigest()


def theory(i: int) -> str:
    return f"pkg:t{i}"


def dag() -> list[list[int]]:
    """Each action's parents. The first 20 after the roots have theirs among the first 300 roots only."""
    rng = random.Random(0)
    return [[] for _ in range(ROOTS)] + [
        rng.sample(range(300 if i < ROOTS + 20 else i), i % FAN + 1) for i in range(ROOTS, ACTIONS)
    ]


@dataclass
class Arrival:
    """A batch's actions by state: ``done`` and ``running`` (not ahead) are prefixes of the roots, or of all actions
    for ``done``; then up to ``gen1`` and ``gen2`` waiting actions are claimed ahead, one and two generations below
    the running ones. With ``release``, actions with no parent left to wait for are ready, else only the roots."""

    state: list[str]
    ahead: list[str]
    remaining: list[int]

    @classmethod
    def of(cls, parents: list[list[int]], *, done: int, running: int, gen1: int, gen2: int, release: bool) -> "Arrival":
        state = ["done" if i < done else "waiting" for i in range(ACTIONS)]
        remaining = [sum(state[p] != "done" for p in ps) for ps in parents]
        for i in range(done, ACTIONS):
            if remaining[i] == 0 and (release or i < ROOTS):
                state[i] = "ready"
        for i in [i for i in range(ACTIONS) if state[i] == "ready"][:running]:
            state[i] = "running"
        ahead = ["no"] * ACTIONS
        for generation, count in (("gen1", gen1), ("gen2", gen2)):
            claimable = [
                i
                for i in range(ACTIONS)
                if state[i] == "waiting"
                and remaining[i] > 0
                and all(state[p] in ("done", "running") for p in parents[i])
                and (generation == "gen1") == all(ahead[p] == "no" for p in parents[i])
            ]
            for i in claimable[:count]:
                state[i], ahead[i] = "running", "ahead"
        return cls(state, ahead, remaining)

    def keys(self, state: str, ahead: str = "no") -> list[str]:
        return [key(i) for i in range(ACTIONS) if self.state[i] == state and self.ahead[i] == ahead]


@dataclass
class Fleet:
    """The seeded database: ``fresh`` and ``steady`` were inserted after the last ANALYZE, ``old`` is a
    finished batch past retention. ``token`` is a live lease of ``fresh``, ``expired`` an expired one of
    ``steady``. ``since`` numbers the transaction that changed a few of ``fresh``'s actions last.
    ``running_tokens`` are the leases of ``fresh``'s running actions, ``plain_tokens`` those of its running actions
    not claimed ahead. ``follower`` has a ready copy of each of those, held back by its lease."""

    engine: AsyncEngine
    parents: list[list[int]]
    fresh: UUID
    steady: UUID
    old: UUID
    arrival: Arrival
    steady_arrival: Arrival
    token: UUID
    expired: UUID
    since: int
    running_tokens: list[UUID]
    plain_tokens: list[UUID]
    follower: UUID

    def parent_of_ahead(self) -> str:
        """A running action of ``fresh`` with children claimed ahead."""
        child = self.arrival.ahead.index("ahead")
        return key(next(p for p in self.parents[child] if self.arrival.state[p] == "running"))

    def outlined(self) -> list[UUID]:
        """The leases of every running action of ``fresh``, those claimed ahead included, as if each had published
        its outline: the largest array of outlined tokens a statement is given, whose actions the counts of actions
        waiting ahead exclude."""
        return self.running_tokens

    def outlined_plain(self) -> list[UUID]:
        """The leases of the running actions of ``fresh`` not claimed ahead, as if each had published its outline:
        the actions claimed ahead one generation down start on them, but the one two generations down still waits,
        and fills ``fresh``'s cap of 1, which leaves only children whose unfinished parents all published theirs to
        claim."""
        return self.plain_tokens

    def ahead_candidates(self) -> list[str]:
        """Waiting actions of ``fresh`` whose unfinished parents all run, which may be claimed ahead."""
        state, parents = self.arrival.state, self.parents
        return [
            key(i)
            for i in range(ROOTS, ACTIONS)
            if state[i] == "waiting"
            and any(state[p] == "running" for p in parents[i])
            and all(state[p] in ("done", "running") for p in parents[i])
        ][:32]


async def insert(
    connection: Any, batch_id: UUID, parents: list[list[int]], arrival: Arrival, build: str = "", **batch: object
) -> None:
    await connection.execute(
        sa.text(
            "INSERT INTO batches (id, state, profile, priority, ahead_cap) "
            "VALUES (:id, :state, 'default', :priority, :ahead_cap)"
        ),
        {"id": batch_id, "state": "running", "priority": 0, "ahead_cap": None, **batch},
    )
    await connection.execute(
        sa.text(
            "INSERT INTO actions (batch_id, input_key, ac_key, spec_sha256, theory, remaining_deps, state, tier, "
            "critical_depth, descendant_count, class, ahead, attempts, last_claimed_at) "
            "SELECT :id, k, 'ac' || k, 's', t, r, s, 'standard', :n - i, :n - i, "
            "CASE WHEN i % 50 = 49 THEN 'run' ELSE 'build' END, a, CASE WHEN s IN ('done', 'running') THEN 1 ELSE 0 END, "
            "CASE WHEN s IN ('done', 'running') THEN now() END "
            "FROM unnest(CAST(:keys AS text[]), CAST(:theories AS text[]), CAST(:remaining AS integer[]), "
            "CAST(:states AS text[]), CAST(:ahead AS text[])) WITH ORDINALITY u (k, t, r, s, a, i)"
        ),
        {
            "id": batch_id,
            "n": len(arrival.state),
            "keys": [key(i, build) for i in range(len(arrival.state))],
            "theories": [theory(i) for i in range(len(arrival.state))],
            "remaining": [r if s != "done" else 0 for r, s in zip(arrival.remaining, arrival.state, strict=True)],
            "states": arrival.state,
            "ahead": arrival.ahead,
        },
    )
    await connection.execute(
        sa.text(
            "INSERT INTO edges (batch_id, input_key, parent_key) "
            "SELECT :id, c, p FROM unnest(CAST(:children AS text[]), CAST(:parents AS text[])) u (c, p)"
        ),
        {
            "id": batch_id,
            "children": [key(i, build) for i, ps in enumerate(parents) for _ in ps],
            "parents": [key(p, build) for ps in parents for p in ps],
        },
    )
    await connection.execute(
        sa.text(
            "INSERT INTO leases (attempt_token, batch_id, input_key, worker, expires_at) "
            "SELECT gen_random_uuid(), :id, k, 'worker-' || k, now() + interval '1 hour' "
            "FROM unnest(CAST(:keys AS text[])) k"
        ),
        {"id": batch_id, "keys": [key(i, build) for i, state in enumerate(arrival.state) if state == "running"]},
    )


async def seed_edit_history(connection: sa.ext.asyncio.AsyncConnection) -> None:
    history = UUID(int=0)
    await connection.execute(r.store_batch(
        history, "call", None, 0, None, None, "done", fail_fast=False, running=False,
    ))
    locality = edit_key("pkg:t0", REQUEST_SHA)
    await connection.execute(
        sa.text(
            "INSERT INTO attempts (attempt_token, batch_id, action_key, spec_sha256, class, host, worker, tiers, "
            "locality_key, leased_at) "
            "SELECT md5('prior edit ' || i::text)::uuid, :batch, :action, :spec, 'run', 'saver', "
            "'worker', ARRAY['standard'], CASE WHEN i <= 64 THEN :locality ELSE 'edit pkg:t' || i END, "
            "statement_timestamp() - i * interval '1 minute' FROM generate_series(1, 4096) AS g(i)"
        ),
        {"batch": history, "action": r.EDIT_CALL_ACTION, "spec": REQUEST_SHA, "locality": locality},
    )
    await connection.execute(
        r.action_events.insert().from_select(
            ["batch_id", "action_key", "at", "kind", "left_state"],
            sa.select(
                r.action_batch, r.action_key, r.batch_created, sa.literal("finished_by_peer"), sa.literal("done"),
            )
            .select_from(r.actions.join(r.batches, r.action_batch == r.batch_id))
            .where(r.batch_state == "done", r.action_class == "build")
            .limit(4096),
        )
    )


async def insert_finished_batches(connection: AsyncConnection) -> None:
    await connection.execute(sa.text(
        "INSERT INTO batches (id, state, profile, created_at) "
        "SELECT gen_random_uuid(), (ARRAY['done', 'failed', 'cancelled'])[1 + i % 3], 'default', "
        "now() - make_interval(secs => i * 10) FROM generate_series(1, :n) i"
    ), {"n": FINISHED_BATCHES})


async def seed(engine: AsyncEngine) -> Fleet:
    """Finished builds of other sources, analyzed while nothing ran; since then a batch has been running, and a gate batch arrives
    with 400 of its actions running and some claimed ahead; a last transaction changes a few of its actions.

    With no running or waiting actions in the statistics, the planner takes those of the new batches for a handful,
    as it did when a gate batch stalled the fleet's claims (holbuild#641)."""
    parents = dag()
    fresh, steady, old, follower = uuid4(), uuid4(), uuid4(), uuid4()
    waiting = Arrival.of(parents, done=0, running=0, gen1=0, gen2=0, release=True)
    steady_arrival = Arrival.of(parents, done=3000, running=100, gen1=0, gen2=0, release=True)
    arrival = Arrival.of(parents, done=300, running=400, gen1=8, gen2=4, release=False)
    async with engine.begin() as connection:
        # The fresh batch stays out of the statistics, and the plans the same on every run.
        for table in ("batches", "actions", "edges", "leases"):
            await connection.execute(sa.text(f"ALTER TABLE {table} SET (autovacuum_enabled = false)"))
        # Other sources, so other input keys. Their actions went through the unfinished states, which left pages
        # in the partial indexes. Without either, the planner doesn't take the plan that stalled the fleet's claims.
        for build in ("a", "b"):
            history = uuid4()
            await insert(connection, history, parents, waiting, build, priority=1)
            await connection.execute(sa.text("UPDATE actions SET state = 'done' WHERE batch_id = :id"), {"id": history})
            await connection.execute(sa.text("UPDATE batches SET state = 'done' WHERE id = :id"), {"id": history})
        await insert(connection, old, [[]] * 10, Arrival(["done"] * 10, ["no"] * 10, [0] * 10), state="done")
        await connection.execute(
            sa.text("UPDATE batches SET created_at = now() - interval '30 days' WHERE id = :id"), {"id": old}
        )
        # The finished batches retention keeps, among which statements find the running ones.
        await insert_finished_batches(connection)
        await connection.execute(
            sa.text(
                "INSERT INTO peak_hints (package, theory, profile, peak_rss_mb, updated_at) "
                "SELECT 'pkg', 't' || i, 'default', 1000, now() - make_interval(days => i % 40) "
                "FROM generate_series(0, :n - 1) i"
            ),
            {"n": ACTIONS},
        )
        await connection.execute(
            sa.text(
                "INSERT INTO burst_demand (at, workers) "
                "SELECT now() - make_interval(secs => i), i % 100 FROM generate_series(0, 3599) i"
            )
        )
    async with engine.connect() as connection:
        autocommit = await connection.execution_options(isolation_level="AUTOCOMMIT")
        # A sample of every row, so that the plans are the same on every run.
        await autocommit.execute(sa.text("SET default_statistics_target = 1000"))
        await autocommit.execute(sa.text("VACUUM ANALYZE"))
    async with engine.begin() as connection:
        await insert(connection, steady, parents, steady_arrival)
        expired = await connection.scalar(
            sa.text(
                "UPDATE leases SET expires_at = now() - interval '1 minute' WHERE attempt_token = ("
                "SELECT attempt_token FROM leases WHERE batch_id = :id ORDER BY input_key LIMIT 1) "
                "RETURNING attempt_token"
            ),
            {"id": steady},
        )
        await insert(connection, fresh, parents, arrival, priority=2, ahead_cap=1)
        held = ["ready" if s == "running" and a == "no" else "done" for s, a in zip(arrival.state, arrival.ahead)]
        await insert(connection, follower, [[]] * ACTIONS, Arrival(held, ["no"] * ACTIONS, [0] * ACTIONS))
        token = await connection.scalar(
            sa.text("SELECT attempt_token FROM leases WHERE batch_id = :id AND input_key = :key"),
            {"id": fresh, "key": arrival.keys("running")[0]},
        )
        running_tokens = list(
            await connection.scalars(sa.text("SELECT attempt_token FROM leases WHERE batch_id = :id"), {"id": fresh})
        )
        plain_tokens = list(
            await connection.scalars(
                sa.text("SELECT attempt_token FROM leases WHERE batch_id = :id AND input_key = ANY(:keys)"),
                {"id": fresh, "keys": arrival.keys("running")},
            )
        )
    async with engine.begin() as connection:
        await seed_calls(connection, fresh)
    async with engine.begin() as connection:
        since = int(await connection.scalar(sa.text("SELECT CAST(pg_current_xact_id() AS text)")))
        await connection.execute(
            sa.text("UPDATE actions SET log_sha256 = 'log' WHERE batch_id = :id AND input_key = ANY(:keys)"),
            {"id": fresh, "keys": arrival.keys("ready")[:20]},
        )
    return Fleet(
        engine, parents, fresh, steady, old, arrival, steady_arrival, token, expired, since,
        running_tokens, plain_tokens, follower,
    )


async def seed_calls(connection: sa.ext.asyncio.AsyncConnection, anchor_batch: UUID) -> None:
    for call_id in (READY_CALL, RETAINED_CALL, NEW_CALL, LEASED_CALL, ORPHANED_CALL):
        await connection.execute(r.store_batch(
            call_id, "call", None, 0, None, None, calls.ACTIVE, fail_fast=False, running=call_id != RETAINED_CALL,
        ))
    for call_id in (READY_CALL, RETAINED_CALL):
        request = {"call_id": call_id, "request_sha": REQUEST_SHA}
        await connection.execute(calls.CREATE_CARRIER, {**request, "control": CALL_CONTROL, "carrier": calls.ACTION, "theory": "call"})
        await connection.execute(calls.PUT_REQUEST, {**request, "request": b"call request"})
    reading = r.ClaimReading("saver", 0, ["standard"], datetime.now(UTC), None)
    for call_id, token in ((LEASED_CALL, CALL_TOKEN), (ORPHANED_CALL, ORPHANED_TOKEN)):
        request = {"call_id": call_id, "request_sha": REQUEST_SHA}
        control = json.dumps({"target": "saver", "latest": str(token), "pending": False})
        await connection.execute(calls.CREATE_CARRIER, {**request, "control": control, "carrier": calls.ACTION, "theory": "call"})
        grant = r.Grant(
            token, call_id, calls.ACTION, REQUEST_SHA, "run", "worker", reading,
            reading.at, False, None, None, "saver", None, None,
        )
        await r.record_grant(connection, grant, 60)
    await connection.execute(calls.CREATE_EDIT_BUILD, {
        "call_id": LEASED_CALL, "build_key": EDITED_ACTION, "build_ac_key": REQUEST_SHA,
        "spec_sha256": REQUEST_SHA, "theory": "pkg:t0",
    })
    await connection.execute(calls.LEASE_END, {"call_id": ORPHANED_CALL, "token": ORPHANED_TOKEN})
    await seed_edit_calls(connection, reading)
    missing = (await connection.execute(calls.ORPHANED_LEASES)).one()
    assert (missing.batch_id, missing.attempt_token) == (ORPHANED_CALL, ORPHANED_TOKEN)
    await connection.execute(
        sa.text(
            "INSERT INTO attempts (attempt_token, batch_id, action_key, spec_sha256, class, host, worker, tiers, "
            "leased_at) VALUES (:token, :batch, :action, :spec, 'build', 'saver', 'origin', ARRAY['standard'], now())"
        ),
        {"token": ANCHOR_TOKEN, "batch": anchor_batch, "action": key(0), "spec": REQUEST_SHA},
    )
    await connection.execute(
        calls.STORE_SOURCE,
        {
            "source_batch": anchor_batch, "token": ANCHOR_TOKEN, "action": key(0),
            "source": CALL_SOURCE, "toolchain_exact": REQUEST_SHA,
        },
    )
    for call_id in (LEASED_CALL, RETAINED_CALL):
        await connection.execute(
            calls.APPEND_FRAME, {"call_id": call_id, "token": CALL_TOKEN, "seq": 0, "cursor": 1, "content": b"proof"},
        )


async def seed_edit_calls(connection: sa.ext.asyncio.AsyncConnection, reading: r.ClaimReading) -> None:
    for call_id in (READY_EDIT, RETAINED_EDIT):
        pending = call_id == READY_EDIT
        await connection.execute(r.store_batch(
            call_id, "call", None, 0, None, None, calls.ACTIVE, fail_fast=False, running=True,
        ))
        control = {"target": "saver", "pending": pending, "off_host": False, "refused": False, "released": False}
        if not pending:
            control.update({
                "latest": str(EDIT_TOKEN),
                "outcome": "on_host",
                "edit_seed": {"spec": REQUEST_SHA, "checkout": REQUEST_SHA},
                "edit_receipt": {
                    "file": REQUEST_SHA, "action": EDITED_ACTION, "verdict": "failed", "proof_deps": "b" * 64,
                },
                "edit_build": {"spec_sha256": REQUEST_SHA, "input_key": EDITED_ACTION},
                "edit_scan": {"file": REQUEST_SHA, "deps": "b" * 64, "ready": [f"{SCAN_POINT}.{SCAN_GENERATION}"]},
            })
        await connection.execute(calls.CREATE_CARRIER, {
            "call_id": call_id, "request_sha": REQUEST_SHA, "control": json.dumps(control),
            "carrier": r.EDIT_CALL_ACTION, "theory": "pkg:t0",
        })
    locality = edit_key("pkg:t0", REQUEST_SHA)
    grant = r.Grant(
        EDIT_TOKEN, RETAINED_EDIT, r.EDIT_CALL_ACTION, REQUEST_SHA, "run", "worker", reading,
        reading.at, False, locality, None, "saver", None, None,
    )
    await r.record_grant(connection, grant, 60)
    await connection.execute(calls.LEASE_END, {"call_id": RETAINED_EDIT, "token": EDIT_TOKEN})
    await connection.execute(calls.BATCH_END, {"call_id": RETAINED_EDIT, "state": "done", "failure": None})
    await connection.execute(calls.MARK_COLLECTED, {"call_id": RETAINED_EDIT})


@asynccontextmanager
async def query_database(kind: str) -> AsyncIterator[AsyncEngine]:
    admin_url = make_url(os.environ["REMOTE_EXEC_TEST_DATABASE_URL"])
    database = f"remote_exec_{kind}_{os.environ.get('PYTEST_XDIST_WORKER', 'main')}"
    admin = create_async_engine(admin_url, isolation_level="AUTOCOMMIT")
    async with admin.connect() as connection:
        await connection.execute(sa.text(f'drop database if exists "{database}" with (force)'))
        await connection.execute(sa.text(f'create database "{database}"'))
    test_url = admin_url.set(database=database)
    await asyncio.to_thread(upgrade, test_url)
    engine = create_async_engine(test_url)
    try:
        yield engine
    finally:
        await engine.dispose()
        async with admin.connect() as connection:
            await connection.execute(sa.text(f'drop database if exists "{database}" with (force)'))
        await admin.dispose()



@pytest_asyncio.fixture(scope="session")
async def fleet() -> AsyncIterator[Fleet]:
    async with query_database("fleet") as engine:
        yield await seed(engine)


@pytest_asyncio.fixture
async def observations() -> AsyncIterator[AsyncEngine]:
    async with query_database("observations") as engine:
        yield engine


def module_statements() -> dict[str, sa.Executable]:
    statements: dict[str, sa.Executable] = {}
    for source in (coordinator_module, r, sql, calls):
        for name, value in vars(source).items():
            if name.isupper() and not name.startswith('_') and isinstance(value, sa.Executable):
                assert name not in statements, f"duplicate module statement {source.__name__}.{name}"
                statements[name] = value
    return statements


def inline_statements() -> set[str]:
    """The text of every ``sa.text`` call in the coordinator but the module statements', whitespace collapsed. A call
    whose text isn't a literal fails, as does a module-level assignment of one that isn't a module statement: their
    statements can't be matched to a budget."""
    texts = set()
    for source in (coordinator_module, sql, calls, call_service):
        path = Path(source.__file__)
        for top in ast.parse(path.read_text()).body:
            text_calls = [
                node
                for node in ast.walk(top)
                if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr == "text"
            ]
            if isinstance(top, ast.Assign) and len(top.targets) == 1 and isinstance(top.targets[0], ast.Name):
                assert not text_calls or isinstance(vars(source).get(top.targets[0].id), sa.TextClause), (
                    f"{path.name}:{top.lineno}: not a module statement"
                )
                continue
            for node in text_calls:
                (argument,) = node.args
                assert isinstance(argument, ast.Constant), (
                    f"{path.name}:{node.lineno}: sa.text of a computed string; make it a module-level statement"
                )
                texts.add(" ".join(argument.value.split()))
    return texts


def matching(fragment: str, texts: set[str]) -> list[str]:
    """The statement that is ``fragment``, else those that start with it."""
    return [fragment] if fragment in texts else [text for text in texts if text.startswith(fragment)]


@dataclass(frozen=True)
class Statement:
    """A statement of the coordinator, a module-level one or the one an inline ``sa.text`` whose text is or starts
    with ``statement``; parameters with which it does real work on the fleet; and the most rows it may handle."""

    statement: sa.Executable | str
    parameters: Callable[[Fleet], Mapping[str, SqlParameter]]
    budget: int
    buffer_budget: int | None = None

    @property
    def name(self) -> str:
        if isinstance(self.statement, str):
            return self.statement
        return next(name for name, value in module_statements().items() if value is self.statement)

    def executable(self) -> sa.Executable:
        if isinstance(self.statement, str):
            (text,) = matching(self.statement, inline_statements())
            return sa.text(text)
        return self.statement


def now() -> datetime:
    return datetime.now(UTC)


def submit_peak_params(_fleet: Fleet) -> dict[str, SqlParameter]:
    return {
        "hint_profile": "default",
        "packages": ["pkg"] * 100,
        "names": [f"t{i}" for i in range(100)],
        "refresh_age": timedelta(days=15),
    }


def batch_action_params(fleet: Fleet) -> Mapping[str, SqlParameter]:
    size = 1_000
    return vars(r.BatchActionRows(
        batch_id=fleet.fresh,
        action_class="build",
        input_key=[key(i, "new") for i in range(size)],
        ac_key=[ac_key(f"new{i}") for i in range(size)],
        spec_sha256=[spec(f"new{i}") for i in range(size)],
        theory=[theory(i) for i in range(size)],
        remaining_deps=[0] * size,
        tier=["standard"] * size,
        critical_depth=[0] * size,
        descendant_count=[0] * size,
    ))


def batch_edge_params(fleet: Fleet) -> Mapping[str, SqlParameter]:
    children = [key(i) for i in range(1, 1_001)]
    return vars(r.BatchEdgeRows(
        batch_id=fleet.fresh,
        input_key=children,
        parent_key=[key(0)] * len(children),
    ))


def lease(fleet: Fleet) -> dict[str, SqlParameter]:
    return {"batch_id": fleet.fresh, "input_key": fleet.arrival.keys("running")[0]}


def count_params(fleet: Fleet, outlined: list[UUID], *, held: bool = False) -> dict[str, SqlParameter]:
    keys = fleet.arrival.keys("ready")[:2] if held else []
    return {
        "outlined": outlined, "check_batches": [fleet.fresh] * len(keys), "check_keys": keys, "held": [True] * len(keys),
        "check_ready_at": [now()] * len(keys),
    }


AHEAD_CANDIDATE_ROW_BUDGET = 66_000

STATEMENTS = [
    Statement(sql.REFRESH_KEYS, lambda f: {"batch_id": f.fresh, "keys": f.arrival.keys("waiting")[:50]}, 5_200),
    Statement(sql.REFRESH_CHILDREN, lambda f: {"batch_id": f.fresh, "keys": f.arrival.keys("running")[:1]}, 3_700),
    Statement(sql.RELEASABLE_ALL, lambda f: {}, 13_000),
    Statement(sql.RELEASABLE_BATCH, lambda f: {"batch_id": f.fresh}, 13_000),
    Statement(sql.CHANGED_ACTIONS, lambda f: {"batch_id": f.fresh, "since": str(f.since)}, 100),
    # A follower held behind every plain lease of the fresh batch, which an event stream rereads on each poll.
    Statement(sql.ACTIONS_OF_KEYS, lambda f: {"batch_id": f.follower, "keys": f.arrival.keys("running")}, 3_200),
    Statement(sql.HELD_READY_ACTIONS, lambda f: {"batch_id": f.follower}, 4_400),
    Statement(
        sql.CLAIM_CANDIDATES, lambda f: {"tiers": ["standard"], "classes": ["build", "run"], "run_slots": 30}, 16_000
    ),
    Statement(
        sql.CLAIM_CANDIDATES,
        lambda f: {"tiers": ["high", "standard"], "classes": ["build", "run"], "run_slots": 30},
        16_000,
    ),
    Statement(
        sql.CLAIM_ACTION, lambda f: {"batch_id": f.fresh, "class": "build", "tier": "standard", "taken": []}, 2_900
    ),
    # A batch past its roots: the build it takes has done parents, whose result times its wait is read from.
    Statement(
        sql.CLAIM_ACTION, lambda f: {"batch_id": f.steady, "class": "build", "tier": "standard", "taken": []}, 2_900
    ),
    Statement(sql.FIRST_READY_PLACE, lambda f: {"batch_id": f.fresh, "tier": "standard"}, 2_900),
    Statement(sql.LOCK_KEY, lambda f: {"key": f.arrival.keys("ready")[0], "spec": "s"}, 100),
    Statement(sql.KEY_LEASED, lambda f: {"key": f.arrival.keys("ready")[0], "spec": "s"}, 2_100),
    # A leased key, whose lease's action is read for its spec.
    Statement(sql.KEY_LEASED, lambda f: {"key": f.arrival.keys("running")[0], "spec": "s"}, 2_100),
    Statement(
        sql.CHECK_KEY_STATE,
        lambda f: {
            "key": f.arrival.keys("running")[0], "spec": "s", "batch_id": f.follower, "ready_at": now(),
        },
        4_300,
    ),
    Statement(sql.AHEAD_CANDIDATES, lambda f: {"depth": 2, "outlined": f.outlined()}, AHEAD_CANDIDATE_ROW_BUDGET),
    Statement(sql.AHEAD_CANDIDATES, lambda f: {"depth": 2, "outlined": f.outlined_plain()}, AHEAD_CANDIDATE_ROW_BUDGET),
    # The claim materializes the batch's outline keys once and hashes them for both walk terms.
    Statement(
        sql.CLAIM_AHEAD_ACTION,
        lambda f: {
            "batch_id": f.fresh, "keys": f.ahead_candidates(), "tier": "standard", "depth": 2, "taken": [],
            "outlined": f.outlined(), "outlined_only": False,
        },
        2_650,
    ),
    Statement(
        sql.CLAIM_AHEAD_ACTION,
        lambda f: {
            "batch_id": f.fresh, "keys": f.ahead_candidates(), "tier": "standard", "depth": 2, "taken": [],
            "outlined": f.outlined_plain(), "outlined_only": True,
        },
        2_650,
    ),
    Statement(
        sql.AHEAD_PARENTS,
        lambda f: {
            "batch_id": f.fresh, "keys": f.arrival.keys("running", "ahead")[-1:], "depth": 2, "outlined": f.outlined(),
        },
        100,
    ),
    Statement(sql.COUNT_WAITING_AHEAD, lambda f: {"batch_id": f.fresh, "outlined": f.outlined()}, 1_100),
    Statement(sql.COUNT_WAITING_AHEAD, lambda f: {"batch_id": f.fresh, "outlined": f.outlined_plain()}, 1_300),
    Statement(sql.DECREMENT_CHILDREN, lambda f: {"batch_id": f.fresh, "key": f.arrival.keys("running")[0]}, 120),
    Statement(sql.DECREMENT_AHEAD_CHILDREN, lambda f: {"batch_id": f.fresh, "key": f.parent_of_ahead()}, 150),
    Statement(sql.REVOKE_AHEAD, lambda f: {"batch_id": f.fresh, "keys": [f.parent_of_ahead()]}, 480),
    Statement(
        sql.PEERS,
        lambda f: {"batch_id": f.fresh, "input_key": f.steady_arrival.keys("waiting")[0], "spec_sha256": "s"},
        80,
    ),
    Statement(
        sql.REVOKED_PEERS,
        lambda f: {"batch_id": f.fresh, "keys": [(key, "s") for key in f.arrival.keys("running")]},
        26_000,
    ),
    Statement(sql.FINISH_IF_DONE, lambda f: {"id": f.fresh}, 4, 20),
    Statement(sql.LOCK_BUILT, lambda f: {"batch_id": f.fresh, "key": f.arrival.keys("running")[0]}, 400),
    Statement(sql.FIRST_UNFINISHED, lambda f: {"id": f.fresh}, 4, 20),
    Statement(sql.FINISHED_RUNNING, lambda f: {"call_batch_mark": calls.ACTIVE}, 30, 40),
    Statement(
        sql.PEAK_COVERED, lambda f: {"package": "pkg", "theory": "t0", "profile": "default", "peak": 2000}, 100
    ),
    Statement(
        sql.LOWER_PEAK,
        lambda f: {"package": "pkg", "theory": "t0", "profile": "default", "peak": 2000, "standard_tier_mb": 1000},
        100,
    ),
    Statement(
        sql.RAISE_PEAK, lambda f: {"package": "pkg", "theory": "t0", "profile": "default", "peak": 2000}, 100
    ),
    Statement(
        sql.COUNT_UNFINISHED,
        lambda f: dict(count_params(f, f.outlined()), call_batch_mark=calls.ACTIVE),
        25_000, 12_000,
    ),
    Statement(
        sql.COUNT_UNFINISHED,
        lambda f: dict(count_params(f, f.outlined_plain(), held=True), call_batch_mark=calls.ACTIVE),
        28_000, 12_000,
    ),
    Statement(sql.COUNT_ACTIVE, lambda f: count_params(f, f.outlined()), 7_500, 4_000),
    Statement(sql.COUNT_ACTIVE, lambda f: count_params(f, f.outlined_plain(), held=True), 11_000, 4_000),
    Statement(sql.BURST_DEMAND, lambda f: {"now": now(), "hold": 480.0}, 960),
    Statement(sql.BURST_DEMAND, lambda f: {"now": now(), "hold": 1800.0}, 7_200),
    # submit
    Statement(sql.SUBMIT_PEAK_HINTS, submit_peak_params, 12_000),
    Statement(sql.REFRESH_PEAK_HINTS, submit_peak_params, 22_000),
    Statement(r.INSERT_BATCH_ACTIONS, batch_action_params, 2_000),
    Statement(r.INSERT_BATCH_EDGES, batch_edge_params, 2_000),
    # changes
    Statement("SELECT state, failure, check_mark, CAST(pg_snapshot_xmin", lambda f: {"id": f.fresh}, 100),
    # claims of run actions
    Statement(
        "SELECT EXISTS (SELECT 1 FROM actions WHERE state = 'ready' AND class = 'run'",
        lambda f: {"tiers": ["standard"], "run_slots": 30},
        100,
    ),
    Statement("SELECT pg_advisory_xact_lock(1752132706, 1)", lambda f: {}, 100),
    # It may pass the follower's 400 held copies before an unleased ready action, depending on the order the scan
    # finds rows in: 1,020 rows handled when it doesn't, 1,412 when it does.
    Statement(sql.READY_BUILD, lambda f: {"tiers": ["standard"]}, 2_900),
    # leases
    Statement(sql.LOCK_AHEAD_BATCH, lambda f: {"id": f.fresh}, 100),
    Statement(
        sql.FINISH_PEERS,
        lambda f: {"logs": ["log"], "proof_attempts": [None], "heap_keys": [None], "outputs": [None],
                   "proof_receipts": [PEER_PROOF_RECEIPT], "timings": ['{"rebuilt":1}'],
                   "of_batch": f.steady, "keys": f.steady_arrival.keys("ready")[:1]},
        11_000,
    ),
    Statement(sql.RENEW_LEASE,
              lambda f: {"lease": 120, "token": f.token, "call_work": False}, 100),
    Statement(sql.RENEW_LEASE,
              lambda f: {"lease": 120, "token": CALL_TOKEN, "call_work": True}, 100),
    # complete
    Statement(sql.LEASE_BATCH, lambda f: {"token": f.token}, 100),
    Statement("SELECT failure IS NOT NULL FROM batches WHERE id = :id", lambda f: {"id": f.fresh}, 100),
    Statement("DELETE FROM leases WHERE attempt_token = :token RETURNING input_key", lambda f: {"token": f.token}, 100),
    Statement(
        sql.KEEP_REVOKED_LOG,
        lambda f: {**lease(f), "log": "b" * 64, "spec": "s", "scan_log": None, "timings": None, "deps_heap": None, "heap_key": None},
        10_000,
    ),
    Statement(
        "DELETE FROM leases WHERE attempt_token = :token AND expires_at > now() RETURNING input_key",
        lambda f: {"token": f.token},
        100,
    ),
    Statement("SELECT a.input_key, a.spec_sha256, a.theory, a.tier, a.attempts, a.interruptions", lease, 11_000),
    Statement(
        sql.COMPLETE_ACTION,
        lambda f: {**lease(f), "failed": False, "log": "log", "failure": None, "detail": None, "timings": json.dumps({"total": 1.0}),
                   "log_inline": None, "scan_log": None, "deps_heap": "remote", "heap_key": "d" * 64, "outputs": None},
        10_000,
    ),
    Statement("UPDATE actions SET tier = 'high'", lease, 10_000),
    Statement("UPDATE actions SET attempts = attempts - 1, ahead = 'abandoned'", lease, 10_000),
    Statement(
        "UPDATE actions SET attempts = attempts - 1, ahead = CASE", lambda f: {**lease(f), "ahead_batch": True}, 10_000
    ),
    Statement("UPDATE actions SET attempts = attempts - 1, interruptions = interruptions + 1 WHERE", lease, 10_000),
    Statement("UPDATE actions SET attempts = attempts - 1 WHERE", lease, 10_000),
    # leases a worker never got
    Statement(
        sql.UNHELD_LEASES,
        lambda f: {"worker": "worker-" + f.arrival.keys("running")[0], "held": None, "before": datetime.now(UTC)},
        8,
    ),
    Statement(
        sql.GIVE_BACK_LEASE,
        lambda f: {"token": f.token},
        100,
    ),
    Statement(
        "UPDATE actions SET attempts = attempts - 1, interruptions = interruptions + 1, last_failure",
        lambda f: {**lease(f), "detail": "w went on without this lease: its claim's answer or its result was lost"},
        10_000,
    ),
    # releases
    Statement(
        sql.MAKE_READY,
        lambda f: {"of_batch": f.fresh, "keys": f.arrival.keys("waiting")},
        11_000,
    ),
    # expiry
    Statement("SELECT l.attempt_token, l.batch_id FROM leases l WHERE", lambda f: {"lease": 120}, 1_500),
    Statement(
        sql.EXPIRE_LEASE, lambda f: {"token": f.expired}, 100
    ),
    Statement("SELECT a.input_key, a.spec_sha256, a.theory, a.state, a.attempts", lease, 11_000),
    Statement(
        "UPDATE actions SET last_failure = CASE",
        lambda f: {**lease(f), "failure": "lease expired", "final": False, "worker": "w1"},
        10_000,
    ),
    # sweeps
    Statement(r.OVERDUE_BATCHES, lambda f: {"limit": timedelta(hours=12)}, 100),
    Statement(r.BATCH_FAILURE, lambda f: {"batch_id": f.fresh}, 100),
    Statement(r.DEADLINE_SNAPSHOT, lambda f: {"batch_id": f.fresh}, 15_000),
    Statement(r.CLAIMED_WITHIN, lambda f: {"window": timedelta(minutes=10)}, 100),
    Statement("DELETE FROM batches WHERE id IN", lambda f: {"hours": 168}, 100),
    Statement(
        "WITH locked AS (SELECT package, theory, profile FROM peak_hints WHERE updated_at",
        lambda f: {"days": 30},
        33_000,
    ),
    Statement("DELETE FROM burst_demand", lambda f: {"now": now(), "hold": 900.0}, 7_200),
    Statement("INSERT INTO burst_demand", lambda f: {"now": now(), "workers": 10}, 100),
    # requeues, skips and the end of a batch
    Statement("SELECT state, ahead_cap FROM batches", lambda f: {"id": f.fresh}, 100),
    Statement("SELECT theory, state, attempts FROM actions", lease, 11_000),
    Statement("SELECT theory FROM actions WHERE batch_id = :batch_id AND input_key = :input_key", lease, 10_000),
    Statement(
        "SELECT state FROM actions WHERE batch_id = :batch_id AND input_key = :key",
        lambda f: {"batch_id": f.fresh, "key": key(0)},
        10_000,
    ),
    Statement(
        "SELECT input_key FROM actions WHERE batch_id = :batch_id "
        "AND state IN ('waiting', 'ready', 'running') AND input_key = ANY(:keys)",
        lambda f: {"batch_id": f.fresh, "keys": f.arrival.keys("waiting")[:50]},
        13_000,
    ),
    Statement(
        "SELECT input_key, parent_key FROM edges WHERE batch_id = :batch_id", lambda f: {"batch_id": f.fresh}, 180_000
    ),
    Statement(
        "SELECT input_key, critical_depth, descendant_count FROM actions", lambda f: {"batch_id": f.fresh}, 10_000
    ),
    Statement(
        "UPDATE actions SET critical_depth = :depth", lambda f: {**lease(f), "depth": 2, "descendants": 2}, 10_000
    ),
    Statement(sql.REQUEUE_PARENT, lambda f: {"of_batch": f.fresh, "parent_key": key(0)}, 10_000),
    Statement(sql.FAIL_EVICTED_PARENT, lambda f: {"of_batch": f.fresh, "parent_key": key(0)}, 10_000),
    Statement(
        "UPDATE actions SET ahead = 'no'",
        lambda f: {"batch_id": f.fresh, "input_key": f.arrival.keys("running", "ahead")[0]},
        10_000,
    ),
    Statement("SELECT state FROM batches WHERE id = :id FOR NO KEY UPDATE", lambda f: {"id": f.fresh}, 100),
    Statement("SELECT state FROM batches WHERE id = :id FOR SHARE", lambda f: {"id": f.fresh}, 100),
    Statement("SELECT fail_fast FROM batches", lambda f: {"id": f.fresh}, 100),
    Statement(
        sql.SKIP_DESCENDANTS,
        lambda f: {"id": f.fresh, "key": f.parent_of_ahead(), "reason": "dependency-failed"},
        230_000,
    ),
    Statement(
        "UPDATE batches SET state = :state, failure = :failure",
        lambda f: {"id": f.fresh, "state": "failed", "failure": "x"},
        100,
    ),
    Statement(sql.CANCEL_UNFINISHED, lambda f: {"id": f.fresh}, 10_000),
    Statement(sql.REVOKE_BATCH_LEASES, lambda f: {"id": f.fresh}, 5_000),
    Statement(sql.REFRESH_REQUEUED_CHILDREN, lambda f: {"batch_id": f.fresh, "keys": f.arrival.keys("running")[:1]}, 3_800),
    # Calls share the batches and leases above. Only the protocol reads these results and request bytes.
    Statement(calls.APPEND_FRAME,
              lambda f: {"call_id": LEASED_CALL, "token": CALL_TOKEN, "seq": 1, "cursor": 2, "content": b"proof"}, 12),
    Statement(calls.ATTEMPT_EXISTS, lambda f: {"call_id": LEASED_CALL, "token": CALL_TOKEN}, 8),
    Statement(calls.BATCH_END, lambda f: {"call_id": READY_CALL, "state": "done", "failure": None}, 8),
    Statement(calls.CALLS_READY,
              lambda f: {"host": "saver", "checks_only": False, "accept_edits": True, "accept_goal_differences": False, "rank": 0,
                         "ready_at": datetime.min.replace(tzinfo=UTC), "call_id": UUID(int=0)}, 24),
    Statement(calls.CARRIER_END, lambda f: {"call_id": READY_CALL, "state": "done"}, 8),
    Statement(calls.COLLECT_FRAMES, lambda f: {"call_id": RETAINED_CALL}, 8),
    Statement(calls.COUNT_OPEN, lambda f: {"hold_cutoff": datetime.now(UTC)}, 24),
    Statement(calls.CREATE_CARRIER,
              lambda f: {"call_id": NEW_CALL, "request_sha": REQUEST_SHA, "control": CALL_CONTROL,
                         "carrier": calls.ACTION, "theory": "call"}, 8),
    Statement(calls.CREATE_EDIT_BUILD,
              lambda f: {"call_id": NEW_CALL, "build_key": EDITED_ACTION, "build_ac_key": REQUEST_SHA,
                         "spec_sha256": REQUEST_SHA, "theory": "pkg:t0"}, 8),
    Statement(calls.DROP_EDIT_BUILD, lambda f: {"call_id": LEASED_CALL, "build_key": EDITED_ACTION}, 8),
    Statement(calls.DROP_REQUEST, lambda f: {"call_id": READY_CALL}, 8),
    Statement(calls.EDIT_METRICS, lambda f: {}, 2 * (FINISHED_BATCHES + 30)),
    Statement(calls.END_EDIT_BUILD,
              lambda f: {"call_id": LEASED_CALL, "build_key": EDITED_ACTION, "end_state": "done"}, 8),
    Statement(calls.LOCK_BUILD_SCAN_BATCH, lambda f: {"call_id": f.fresh}, 8),
    Statement(calls.LOCK_BUILD_SCAN_ATTEMPT, lambda f: {"call_id": f.fresh, "token": f.token}, 12),
    Statement(calls.STORE_BUILD_SCAN, lambda f: {
        "call_id": f.fresh, "token": ANCHOR_TOKEN, "action": key(0),
        "source": CALL_SOURCE, "ready": json.dumps([f"{SCAN_POINT}.{SCAN_GENERATION}"]),
    }, 8),
    Statement(calls.BUILD_FRAME_CURSOR, lambda f: {"call_id": f.fresh, "token": ANCHOR_TOKEN, "seq": 0}, 12),
    Statement(calls.BUILD_PAGE, lambda f: {"call_id": f.fresh, "cursor": 0}, 20),
    Statement(calls.FIND_ANCHOR, lambda f: {"token": ANCHOR_TOKEN, "action": key(0), "source": CALL_SOURCE,
                                          "scan": False, "checkout": None, "point": None, "generation": None}, 12),
    Statement(calls.FIND_EDIT_ANCHOR,
              lambda f: {"token": EDIT_TOKEN, "action": EDITED_ACTION, "source": CALL_SOURCE, "checkout": REQUEST_SHA,
                         "scan": False, "point": None, "generation": None}, 16),
    Statement(calls.FIND_EDIT_SEED, lambda f: {"token": ANCHOR_TOKEN, "action": key(0), "theory": "pkg:t0"}, 12),
    Statement(calls.FIND_EDIT_PREDECESSOR,
              lambda f: {"token": EDIT_TOKEN, "action": EDITED_ACTION, "theory": "pkg:t0"}, 12),
    Statement(calls.FRAME_CURSOR, lambda f: {"call_id": LEASED_CALL, "token": CALL_TOKEN, "seq": 0}, 8),
    Statement(calls.LAST_CLAIM, lambda f: {"call_id": READY_CALL}, 8),
    Statement(calls.PROOF_CLAIM, lambda f: {"call_id": READY_CALL, "worker": "worker"}, 8),
    Statement(calls.LEASE_CURRENT, lambda f: {"call_id": LEASED_CALL, "token": CALL_TOKEN}, 8),
    Statement(calls.LEASE_END, lambda f: {"call_id": LEASED_CALL, "token": CALL_TOKEN}, 8),
    Statement(calls.LISTENER_READY, lambda f: {}, 8),
    Statement(calls.LOCK_CALL, lambda f: {"call_id": READY_CALL}, 8),
    Statement(calls.MARK_COLLECTED, lambda f: {"call_id": RETAINED_CALL}, 8),
    Statement(calls.METRICS, lambda f: {}, 2 * (FINISHED_BATCHES + 30)),
    Statement(calls.NOTIFY, lambda f: {"call_id": READY_CALL}, 8),
    Statement(calls.NOTIFY_READY, lambda f: {}, 8),
    Statement(calls.OTHER_LISTENER, lambda f: {"listener_pid": 0}, 128),
    Statement(calls.ORPHANED_LEASES, lambda f: {}, 24),
    Statement(calls.OVERDUE_PENDING, lambda f: {"age": timedelta(hours=12), "probe_age": timedelta(minutes=1), "edit_age": timedelta(milliseconds=500)}, 24),
    Statement(calls.REGISTER_EDIT_LEASE, lambda f: {"token": CALL_TOKEN, "build_key": EDITED_ACTION}, 8),
    Statement(calls.PAGE, lambda f: {"call_id": LEASED_CALL, "cursor": 0}, 20),
    Statement(calls.PINS, lambda f: {"call_ids": [READY_CALL, f.old]}, 12),
    Statement(calls.PRODUCER_WAITERS, lambda f: {}, 24),
    Statement(calls.PUT_REQUEST, lambda f: {"call_id": NEW_CALL, "request_sha": REQUEST_SHA, "request": b"body"}, 8),
    Statement(calls.READ_CALL, lambda f: {"call_id": READY_CALL}, 8),
    Statement(calls.READ_CALL_ATTEMPTS, lambda f: {"call_id": RETAINED_EDIT}, 8),
    Statement(calls.READ_REQUEST, lambda f: {"call_id": READY_CALL, "request_sha": REQUEST_SHA}, 8),
    Statement(calls.REQUEUE, lambda f: {"call_id": READY_CALL, "control": CALL_CONTROL}, 8),
    Statement(calls.RESULT_COUNT, lambda f: {}, 8),
    Statement(calls.SET_CONTROL, lambda f: {"call_id": READY_CALL, "control": CALL_CONTROL}, 8),
    Statement(
        calls.STORE_SOURCE,
        lambda f: {
            "source_batch": f.fresh, "token": ANCHOR_TOKEN, "action": key(0),
            "source": CALL_SOURCE, "toolchain_exact": REQUEST_SHA,
        },
        8,
    ),
    Statement(calls.WORK_COUNTS, lambda f: {}, 40),
    # deadline
    Statement("SELECT EXISTS (SELECT 1 FROM leases WHERE batch_id = :id)", lambda f: {"id": f.fresh}, 100),
    Statement("UPDATE batches SET failure = :failure WHERE id = :id", lambda f: {"id": f.fresh, "failure": "d"}, 100),
    Statement(
        "UPDATE actions SET last_failure = 'deadline'", lambda f: {"id": f.fresh, "detail": "still running"}, 1_000
    ),
]


async def check_statement_budget(fleet: Fleet, statement: Statement, *, nested_loops: bool) -> None:
    async with fleet.engine.begin() as connection:
        if statement.statement is calls.LOCK_BUILD_SCAN_ATTEMPT:
            await connection.execute(
                r.attempts.insert().values(
                    attempt_token=fleet.token, batch_id=fleet.fresh, action_key=fleet.arrival.keys("running")[0],
                    spec_sha256=REQUEST_SHA, **{"class": "build"}, host="saver", worker="source",
                    tiers=["standard"], leased_at=now(),
                )
            )
        if statement.statement in (calls.BUILD_FRAME_CURSOR, calls.BUILD_PAGE):
            await connection.execute(calls.APPEND_FRAME, {
                "call_id": fleet.fresh, "token": ANCHOR_TOKEN, "seq": 0, "cursor": 1, "content": b"progress",
            })
        if statement.statement is calls.FIND_ANCHOR and statement.parameters(fleet)["scan"]:
            await connection.execute(
                r.batches.update().where(r.batch_id == fleet.fresh).values(
                    checkout=REQUEST_SHA,
                )
            )
            await connection.execute(
                r.attempts.update().where(r.attempt_token == ANCHOR_TOKEN).values(
                    locality_key=theory_key("pkg:t0", REQUEST_SHA), outcome="proof", leased_at=now(),
                )
            )
            await connection.execute(calls.STORE_BUILD_SCAN, {
                "call_id": fleet.fresh, "token": ANCHOR_TOKEN, "action": key(0),
                "source": CALL_SOURCE, "ready": json.dumps([f"{SCAN_POINT}.{SCAN_GENERATION}"]),
            })
            await connection.execute(
                r.attempts.update().where(r.attempt_token == EDIT_TOKEN).values(
                    locality_key=edit_key("pkg:t0", "other checkout"),
                )
            )
            await seed_edit_history(connection)
            await connection.execute(sa.text("ANALYZE attempts"))
            await connection.execute(sa.text("ANALYZE action_events"))
        if statement.statement is calls.FIND_EDIT_ANCHOR:
            await seed_edit_history(connection)
            await connection.execute(sa.text("ANALYZE attempts"))
            await connection.execute(sa.text("ANALYZE action_events"))
        await connection.execute(sa.text("SET LOCAL statement_timeout = '10s'"))
        if nested_loops:
            await connection.execute(sa.text("SET LOCAL enable_hashjoin = off"))
            await connection.execute(sa.text("SET LOCAL enable_mergejoin = off"))
        result = await explain(
            connection, statement.executable(), statement.parameters(fleet), buffers=statement.buffer_budget is not None,
        )
        await connection.rollback()
    rows = round(result.plan.rows_handled())
    assert 0 < rows <= statement.budget, f"{statement.name}: {rows} rows handled, budget {statement.budget}"
    if statement.buffer_budget is not None:
        check_buffers(result, statement.buffer_budget)


def check_buffers(result: ExplainResult, budget: int) -> None:
    buffers = result.plan.hit_blocks + result.plan.read_blocks
    assert buffers <= budget, f"{buffers} shared buffers, budget {budget}: {result}"


AHEAD_CANDIDATE_ORDER = (2353, 2545, 2592, 2688, 2880, 3360, 3553, 4752)


async def test_with_only_its_plain_claims_outlined_the_fresh_batch_is_at_its_cap_with_children_to_claim(
    fleet: Fleet,
) -> None:
    """The budgets with ``outlined_plain`` plan the cap's paths: the action claimed ahead two generations down
    waits, and fills the cap, and the children of outlined actions alone may still be claimed ahead."""
    async with fleet.engine.connect() as connection:
        waiting = await connection.scalar(
            sql.COUNT_WAITING_AHEAD, {"batch_id": fleet.fresh, "outlined": fleet.outlined_plain()}
        )
        rows = (await connection.execute(
            sql.AHEAD_CANDIDATES, {"depth": 2, "outlined": fleet.outlined_plain()}
        )).all()
    assert waiting == 1
    assert [row.input_key for row in rows] == [key(index) for index in AHEAD_CANDIDATE_ORDER]
    assert all(row.batch_id == fleet.fresh and row.outlined for row in rows)


@pytest.mark.parametrize("nested_loops", [False, True], ids=["default", "nested-loops"])
async def test_below_its_cap_with_no_outlines_the_fresh_batch_s_candidates_handle_few_rows(
    fleet: Fleet, nested_loops: bool
) -> None:
    """AHEAD_CANDIDATES with pipelining off, on ``fresh`` below a cap of 64 with its actions claimed ahead waiting:
    the plan reads the batch's waiting actions and the generations below them within the statement's budget."""
    async with fleet.engine.begin() as connection:
        await connection.execute(sa.text("SET LOCAL statement_timeout = '10s'"))
        if nested_loops:
            await connection.execute(sa.text("SET LOCAL enable_hashjoin = off"))
            await connection.execute(sa.text("SET LOCAL enable_mergejoin = off"))
        await connection.execute(sa.text("UPDATE batches SET ahead_cap = 64 WHERE id = :id"), {"id": fleet.fresh})
        parameters = {"depth": 2, "outlined": []}
        waiting = await connection.scalar(sql.COUNT_WAITING_AHEAD, {"batch_id": fleet.fresh, "outlined": []})
        rows = (await connection.execute(sql.AHEAD_CANDIDATES, parameters)).all()
        result = await explain(connection, sql.AHEAD_CANDIDATES, parameters)
        await connection.rollback()
    assert 0 < waiting < 64
    assert [row.input_key for row in rows] == [key(index) for index in AHEAD_CANDIDATE_ORDER]
    assert all(row.batch_id == fleet.fresh and not row.outlined for row in rows)
    assert 0 < round(result.plan.rows_handled()) <= AHEAD_CANDIDATE_ROW_BUDGET


async def test_claim_ahead_collapses_different_length_paths_above_outlines() -> None:
    width, layers, candidates = 16, 7, 32
    running = width * layers
    outlined_parents = list(range(running - width, running))
    ready_root = running + candidates
    parents = [
        list(range(max(0, i // width - 2) * width, i // width * width))
        for i in range(running)
    ]
    # Only the highest-ranked candidate reaches the ready root, through its extra outlined parent.
    parents[outlined_parents[-1]].append(ready_root)
    parents += [outlined_parents] + [outlined_parents[:-1]] * (candidates - 1) + [[]]
    arrival = Arrival(
        ["running"] * running + ["waiting"] * candidates + ["ready"],
        ["no"] * width + ["ahead"] * (running - width) + ["no"] * (candidates + 1),
        list(map(len, parents)),
    )
    batch_id = uuid4()
    build = "overlapping-paths"
    async with query_database("ahead_paths") as engine:
        await seed(engine)
        async with engine.begin() as connection:
            await insert(connection, batch_id, parents, arrival, build, ahead_cap=64)
            outlined = list(await connection.scalars(
                sa.select(r.lease_token).where(r.lease_batch == batch_id)
            ))
            await connection.execute(sa.text("SET LOCAL statement_timeout = '10s'"))
            params = {
                "batch_id": batch_id, "keys": [key(i, build) for i in range(running, running + candidates)],
                "tier": "standard", "depth": 1, "taken": [], "outlined": outlined, "outlined_only": True,
            }
            claim = (await connection.execute(sql.CLAIM_AHEAD_ACTION, params)).mappings().one()
            assert (claim.input_key, claim.outlined) == (key(running + 1, build), True)
            for nested_loops in (False, True):
                if nested_loops:
                    await connection.execute(sa.text("SET LOCAL enable_hashjoin = off"))
                    await connection.execute(sa.text("SET LOCAL enable_mergejoin = off"))
                plan = await explain(connection, sql.CLAIM_AHEAD_ACTION, params)
                assert plan.plan.rows_handled() < 250_000


async def test_revocation_traverses_only_ahead_descendants_of_each_root(remote_exec_engine: AsyncEngine) -> None:
    # 0 -> {4, 5} -> 7 is a diamond through done actions. The path via 6 to 8 is blocked.
    # 1 is another root, 2 is a leaf, and 3 is itself a descendant of 1.
    parents = [[], [], [], [1], [0], [0], [0], [4, 5], [6], [1]]
    states = ["waiting", "waiting", "running", "running", "done", "done", "done", "running", "running", "running"]
    ahead = ["no", "abandoned", "ahead", "ahead", "ahead", "ahead", "no", "ahead", "ahead", "ahead"]
    arrival = Arrival(states, ahead, [0] * len(parents))
    batch_id = uuid4()
    async with remote_exec_engine.begin() as connection:
        await insert(connection, batch_id, parents, arrival, ahead_cap=64)
        leases = await lease_tokens(connection, batch_id)
        rows = (await connection.execute(
            sql.REVOKE_AHEAD, {"batch_id": batch_id, "keys": [key(i) for i in (0, 1, 2, 3)]}
        )).mappings().all()
        revoked = {3, 7, 9}
        assert sorted((row.input_key, row.attempt_token) for row in rows) == sorted(
            (key(i), leases[key(i)]) for i in revoked
        )
        assert set(await connection.scalars(sa.select(r.lease_key).where(r.lease_batch == batch_id))) == {
            key(2), key(8)
        }
        actions = (await connection.execute(
            sa.select(r.action_key, r.action_state, r.action_ahead, r.action_attempts).where(r.action_batch == batch_id)
        )).tuples().all()
        assert sorted(actions) == sorted(
            (key(i), "waiting", "no", 0) if i in revoked
            else (key(i), state, ahead[i], int(state in ("done", "running")))
            for i, state in enumerate(states)
        )


@pytest.mark.parametrize("nested_loops", [False, True], ids=["default", "nested-loops"])
async def test_ready_claim_reads_only_the_winning_actions_parents(
    coordinator: Coordinator, nested_loops: bool,
) -> None:
    dag = gate_dag()
    async with single_action_statistics(coordinator):
        active = await coordinator.submit(parse_batch(batch_text([f"lease-{i}" for i in range(512)])), "default")
        batch = await coordinator.submit(parse_batch(batch_text(dag.actions, dag.edges)), "default")
        async with coordinator.engine.begin() as conn:
            running = (
                sa.update(r.actions).where(r.action_batch == active).values(state="running")
                .returning(r.action_key).cte("running")
            )
            await conn.execute(r.leases.insert().from_select(
                [r.lease_token, r.lease_batch, r.lease_key, r.lease_worker, r.lease_expiry],
                sa.select(sa.func.gen_random_uuid(), sa.literal(active), running.c.input_key,
                          running.c.input_key, sa.func.now() + timedelta(minutes=5)),
            ))
            await conn.exec_driver_sql("ANALYZE edges")
        ready = (
            sa.select(r.action_key).where(r.action_batch == batch, r.action_state == "ready")
            .order_by(r.action_depth.desc(), r.action_descendants.desc(), r.action_theory, r.action_key).limit(14)
        )
        async with coordinator.engine.begin() as blockers:
            roots = list(await blockers.scalars(ready))
            await blockers.execute(sa.select(r.action_key).where(
                r.action_batch == batch, r.action_key.in_(roots[:-1]),
            ).with_for_update())
            async with coordinator.engine.begin() as conn:
                await check_ready_claim_plan(conn, batch, "standard", roots[-1], nested_loops=nested_loops)
        child = dag.edges[0][0]
        parents = [input_key(parent) for action, parent in dag.edges if action == child]
        async with coordinator.engine.begin() as conn:
            await conn.execute(sa.update(r.actions).where(
                r.action_batch == batch, r.action_key.in_(parents),
            ).values(state="done", finished_at=sa.func.now() - timedelta(seconds=7)))
            await conn.execute(sa.update(r.actions).where(
                r.action_batch == batch, r.action_key == input_key(child),
            ).values(state="ready", tier="high", remaining_deps=0, critical_depth=1, ready_at=sa.func.now()))
            age = await check_ready_claim_plan(conn, batch, "high", input_key(child), nested_loops=nested_loops)
            assert age == pytest.approx(7)


async def check_ready_claim_plan(
    conn: sa.ext.asyncio.AsyncConnection, batch: UUID, tier: str, expected: str, *, nested_loops: bool,
) -> float:
    if nested_loops:
        await conn.execute(sa.select(sa.func.set_config("enable_hashjoin", "off", True)))
        await conn.execute(sa.select(sa.func.set_config("enable_mergejoin", "off", True)))
    params = {"batch_id": batch, "class": "build", "tier": tier, "taken": []}
    plan = await explain(conn, sql.CLAIM_ACTION, params, buffers=True)
    assert plan.plan.rows_handled() < 2_000, plan
    assert plan.plan.hit_blocks + plan.plan.read_blocks < 6_000, plan
    claimed = await sql.lock_ready_action(conn, batch, tier, "build", [])
    assert claimed is not None and claimed.input_key == expected and claimed.ready_s is not None
    return claimed.ready_s


@pytest.mark.parametrize("nested_loops", [False, True], ids=["default", "nested-loops"])
async def test_completion_queries_probe_fresh_batches_by_key(coordinator: Coordinator, nested_loops: bool) -> None:
    parents = dag()
    for child_parents in parents[-512:]:
        if 0 not in child_parents:
            child_parents.append(0)
    arrival = Arrival.of(parents, done=0, running=1, gen1=0, gen2=0, release=False)
    # The unfinished probe should reach the end of the key range through the partial index.
    last = max(range(ACTIONS), key=key)
    peer_states = ["done"] * ACTIONS
    peer_states[last] = "waiting"
    follower = Arrival(peer_states, ["no"] * ACTIONS, [0] * ACTIONS)
    source, peer, other, finished, call = (uuid4() for _ in range(5))
    async with single_action_statistics(coordinator):
        async with coordinator.engine.begin() as conn:
            await insert_finished_batches(conn)
            await conn.exec_driver_sql("ANALYZE batches")
            await insert(conn, source, parents, arrival)
            await insert(conn, peer, [[]] * ACTIONS, follower)
            await insert(conn, other, [[]] * ACTIONS, follower, "other", priority=1)
            await insert(conn, finished, [[]] * ACTIONS, Arrival(["done"] * ACTIONS, ["no"] * ACTIONS, [0] * ACTIONS),
                         "finished")
            await insert(conn, call, [[], [], []], Arrival(["ready", "running", "waiting"], ["no"] * 3, [0] * 3),
                         "call", priority=1)
            await conn.execute(r.batches.update().where(r.batch_id == call).values(check_mark=calls.ACTIVE))
            await conn.exec_driver_sql("SET LOCAL statement_timeout = '10s'")
            if nested_loops:
                await conn.exec_driver_sql("SET LOCAL enable_hashjoin = off")
                await conn.exec_driver_sql("SET LOCAL enable_mergejoin = off")
            await conn.execute(sa.update(r.actions).where(
                r.action_batch == source, r.action_key == key(0),
            ).values(state="done"))
            refresh = await explain(conn, sql.DECREMENT_CHILDREN, {"batch_id": source, "key": key(0)}, buffers=True)
            assert refresh.plan.rows_handled() < 1_600, refresh
            assert refresh.plan.hit_blocks + refresh.plan.read_blocks < 16_000, refresh
            deps = await conn.execute(sa.select(r.action_key, r.action_remaining).where(
                r.action_batch == source, r.action_state == "waiting",
            ))
            assert dict(deps.tuples().all()) == {
                key(i): len(ps) - int(0 in ps) for i, ps in enumerate(parents) if arrival.state[i] == "waiting"
            }
            unfinished = await explain(conn, sql.FIRST_UNFINISHED, {"id": peer}, buffers=True)
            assert unfinished.plan.rows_handled() <= 2, unfinished
            check_buffers(unfinished, 20)
            assert await conn.scalar(sql.FIRST_UNFINISHED, {"id": peer}) == key(last)
            params = {"batch_id": source, "input_key": key(last), "spec_sha256": "s"}
            peers = await explain(conn, sql.PEERS, params, buffers=True)
            assert peers.plan.rows_handled() < 60, peers
            assert peers.plan.hit_blocks + peers.plan.read_blocks < 100, peers
            assert (await conn.execute(sql.PEERS, params)).scalars().all() == [peer]

            will_finish = await explain(conn, sql.FINISHED_RUNNING, {"call_batch_mark": calls.ACTIVE}, buffers=True)
            assert will_finish.plan.rows_handled() <= 24, will_finish
            check_buffers(will_finish, 40)
            assert (await conn.scalars(sql.FINISHED_RUNNING)).all() == [finished]
            finish_params = {"id": peer}
            still_running = await explain(conn, sql.FINISH_IF_DONE, finish_params, buffers=True)
            assert still_running.plan.rows_handled() <= 4, still_running
            check_buffers(still_running, 20)
            assert await conn.scalar(sa.select(r.batch_state).where(r.batch_id == peer)) == "running"
            no_unfinished = await explain(conn, sql.FIRST_UNFINISHED, {"id": finished}, buffers=True)
            assert no_unfinished.plan.rows_handled() == 0, no_unfinished
            check_buffers(no_unfinished, 20)
            ended = await explain(conn, sql.FINISH_IF_DONE, {"id": finished}, buffers=True)
            assert ended.plan.rows_handled() <= ACTIONS + 5, ended
            check_buffers(ended, 12_000)
            assert await conn.scalar(sa.select(r.batch_state).where(r.batch_id == finished)) == "done"

            check_ready = now()
            await conn.execute(
                r.actions.update().where(r.action_batch == source, r.action_key == key(1)).values(ready_at=check_ready)
            )
            counts: dict[str, SqlParameter] = {
                "outlined": [], "check_batches": [source], "check_keys": [key(1)], "held": [True],
                "check_ready_at": [check_ready],
            }
            active = await explain(conn, sql.COUNT_ACTIVE, counts, buffers=True)
            assert active.plan.rows_handled() <= 45_000, active
            check_buffers(active, 2_000)
            unfinished_counts = await explain(conn, sql.COUNT_UNFINISHED, {
                **counts, "call_batch_mark": calls.ACTIVE,
            }, buffers=True)
            assert unfinished_counts.plan.rows_handled() <= 45_000, unfinished_counts
            check_buffers(unfinished_counts, 3_500)
            result_rows = (await conn.execute(sql.COUNT_UNFINISHED, counts)).mappings()
            prioritized = {
                (count.state, count.tier, count.action_class, count.n)
                for count in map(r.CountedActions.model_validate, result_rows)
                if count.prioritized
            }
            assert prioritized == {("waiting", "standard", "build", 1), ("running", "standard", "build", 1)}


@pytest.fixture
def revocation_planner(remote_exec_engine: AsyncEngine, nested_loops: bool) -> Iterator[None]:
    if not nested_loops:
        yield
        return

    def prefer_nested_loops(connection: sa.Connection) -> None:
        connection.exec_driver_sql("SET LOCAL enable_hashjoin = off")
        connection.exec_driver_sql("SET LOCAL enable_mergejoin = off")

    with sql_listener(remote_exec_engine.sync_engine, "begin", prefer_nested_loops):
        yield


@pytest.mark.parametrize("nested_loops", [False, True], ids=["default", "nested-loops"])
@pytest.mark.usefixtures("revocation_planner")
async def test_completing_speculative_leaves_does_not_read_done_ahead_history(
    http: httpx.AsyncClient, coordinator: Coordinator, cache: FakeCache,
) -> None:
    group_size, history, ahead_running, ordinary_running = 460, 9200, 136, 60
    end = history + ahead_running + ordinary_running
    parents = [list(range(i - min(i % group_size, 2), i)) for i in range(history)]
    group_ends = range(group_size - 1, history, group_size)
    parents += [[group_ends[i % len(group_ends)]] for i in range(ahead_running)]
    parents += [[] for _ in range(ordinary_running)]
    states = ["done"] * history + ["running"] * (ahead_running + ordinary_running)
    arrival = Arrival(states, ["ahead"] * (history + ahead_running) + ["no"] * ordinary_running, [0] * end)
    batch_id = uuid4()
    async with coordinator.engine.begin() as connection:
        await connection.exec_driver_sql("ANALYZE")
        await insert(connection, batch_id, parents, arrival, ahead_cap=1)
        await connection.execute(
            sa.update(r.actions)
            .where(r.action_batch == batch_id, r.action_key == sa.bindparam("key"))
            .values({r.action_class: "build", r.action_spec: sa.bindparam("digest")}),
            [{"key": key(i), "digest": spec(f"k{i}")} for i in range(history, end)],
        )
        leases = await lease_tokens(connection, batch_id)
        params = {"batch_id": batch_id, "keys": [key(history)]}
        plan = await explain(connection, sql.REVOKE_AHEAD, params, buffers=True)
        assert plan.plan.rows_handled() < 32, plan
        assert plan.plan.hit_blocks + plan.plan.read_blocks < 32, plan
    cache.keys.update("ac" + key(i) for i in range(end))
    async with asyncio.timeout(10):
        replies = await asyncio.gather(*(
            complete(
                http, str(leases[key(i)]),
                result(f"k{i}", "failed", "ahead-abandoned") if i < history + ahead_running
                else result(f"k{i}", "built"),
            )
            for i in range(history, end)
        ))
    assert {reply.status_code for reply in replies} == {200}
    async with coordinator.engine.connect() as connection:
        abandoned = list(await connection.scalars(sa.select(r.action_key).where(
            r.action_batch == batch_id, r.action_ahead == "abandoned", r.action_attempts == 0,
        )))
        assert sorted(abandoned) == sorted(key(i) for i in range(history, history + ahead_running))
        done = await connection.scalar(sa.select(sa.func.count()).select_from(r.actions).where(
            r.action_batch == batch_id, r.action_state == "done",
        ))
        assert done == history + ordinary_running


def test_every_statement_has_a_budget() -> None:
    """Each statement of the coordinator is in STATEMENTS once, and each entry of STATEMENTS is one statement."""
    module, inline = module_statements(), inline_statements()
    covered = {s.statement for s in STATEMENTS if not isinstance(s.statement, str)}
    assert [name for name, value in module.items() if value not in covered] == [], "module statements with no budget"
    fragments = [s.statement for s in STATEMENTS if isinstance(s.statement, str)]
    matches = {fragment: matching(fragment, inline) for fragment in fragments}
    assert {fragment: texts for fragment, texts in matches.items() if len(texts) != 1} == {}, "ambiguous fragments"
    matched = [texts[0] for texts in matches.values()]
    assert sorted(inline - set(matched)) == [], "inline statements with no budget"
    assert len(matched) == len(set(matched)), "inline statements with two budgets"


@pytest.mark.parametrize("nested_loops", [False, True], ids=["default", "nested-loops"])
@pytest.mark.parametrize("statement", STATEMENTS, ids=lambda s: s.name[:60])
async def test_each_statement_handles_few_rows_of_a_busy_fleet(
    fleet: Fleet, statement: Statement, nested_loops: bool
) -> None:
    await check_statement_budget(fleet, statement, nested_loops=nested_loops)


@pytest.mark.parametrize("nested_loops", [False, True], ids=["default", "nested-loops"])
async def test_ready_edit_scan_anchor_handles_few_rows_of_a_busy_fleet(fleet: Fleet, nested_loops: bool) -> None:
    statement = Statement(
        calls.FIND_EDIT_ANCHOR,
        lambda f: {
            "token": EDIT_TOKEN, "action": EDITED_ACTION, "source": CALL_SOURCE, "checkout": REQUEST_SHA,
            "scan": True, "point": SCAN_POINT, "generation": SCAN_GENERATION,
        },
        16,
    )
    await check_statement_budget(fleet, statement, nested_loops=nested_loops)


@pytest.mark.parametrize("nested_loops", [False, True], ids=["default", "nested-loops"])
async def test_ready_build_scan_anchor_handles_few_rows_of_a_busy_fleet(fleet: Fleet, nested_loops: bool) -> None:
    statement = Statement(
        calls.FIND_ANCHOR,
        lambda f: {
            "token": ANCHOR_TOKEN, "action": key(0), "source": CALL_SOURCE, "checkout": REQUEST_SHA,
            "scan": True, "point": SCAN_POINT, "generation": SCAN_GENERATION,
        },
        32,
    )
    await check_statement_budget(fleet, statement, nested_loops=nested_loops)


async def seed_observation_week(engine: AsyncEngine, until: datetime) -> None:
    start = until - timedelta(days=7)
    async with engine.begin() as conn:
        await conn.execute(sa.text(
            "INSERT INTO batches (id, created_at, ended_at, state, profile, checkout, check_mark) "
            "SELECT md5(i::text)::uuid, CAST(:start AS timestamptz) + interval '1 second' * i, "
            "CAST(:start AS timestamptz) + interval '1 second' * (i + 1), 'done', 'default', 'checkout', "
            "CASE WHEN mod(i, 2) = 0 THEN 'client' END "
            "FROM generate_series(1, 604800) AS g(i)"
        ), {"start": start})
        await conn.execute(sa.text(
            "INSERT INTO actions (batch_id, input_key, spec_sha256, ac_key, theory, remaining_deps, state, tier) "
            "SELECT id, 'key', 'spec', 'ac', 'pkg:t' || (mod(extract(epoch from created_at - CAST(:start AS timestamptz))::int, 1000)), "
            "0, 'done', 'standard' FROM batches"
        ), {"start": start})
        await conn.execute(sa.text(
            "INSERT INTO actions (batch_id, input_key, spec_sha256, ac_key, theory, remaining_deps, state, tier) "
            "SELECT id, 'parent', 'spec', 'ac', 'pkg:parent', 0, 'done', 'standard' FROM batches WHERE check_mark IS NULL"
        ))
        await conn.execute(sa.text(
            "INSERT INTO edges (batch_id, input_key, parent_key) SELECT id, 'key', 'parent' FROM batches WHERE check_mark IS NULL"
        ))
        # A check in the export hour whose only previous check was finished by a peer early in the week.
        await conn.execute(sa.text(
            "UPDATE actions SET theory = 'pkg:historical' WHERE input_key = 'key' "
            "AND batch_id IN (md5('10')::uuid, md5('604780')::uuid)"
        ))
        await conn.execute(sa.text(
            "INSERT INTO attempts (attempt_token, batch_id, action_key, spec_sha256, class, locality_key, host, worker, "
            "tiers, kind, ready_at, leased_at, ended_at, saved, outcome, left_state, counted, prior_saver, "
            "claim_read_at, claim_mem_available, start_read_at, start_mem_available, host_workers, room_refused) "
            "SELECT b.id, b.id, a.input_key, a.spec_sha256, 'build', a.theory || ' checkout', "
            "'host' || mod(extract(epoch from b.created_at - CAST(:start AS timestamptz))::int, 32), 'worker', ARRAY['standard'], 'ordinary', "
            "b.created_at, b.created_at, b.ended_at, true, 'built', 'done', 'attempt', "
            "'host' || mod(extract(epoch from b.created_at - CAST(:start AS timestamptz))::int, 32), "
            "b.created_at, 9000000000, b.created_at + interval '0.2 second', 9000000000, 32, false "
            "FROM batches b JOIN actions a ON a.batch_id = b.id AND a.input_key = 'key' "
            "WHERE b.check_mark IS NULL OR mod(extract(epoch from b.created_at)::int, 8) <> 2"
        ), {"start": start})
        await conn.execute(
            r.attempts.update()
            .where(r.attempt_leased.between(until - timedelta(minutes=80), until - timedelta(minutes=55)))
            .values(prior_saver="host0")
        )
        await conn.execute(
            r.attempts.update()
            .where(r.attempt_host == "host0", r.attempt_leased >= until - timedelta(days=1))
            .values(host_workers=None)
        )
        leased_epoch = sa.cast(sa.extract("epoch", r.attempt_leased), r.integer)
        await conn.execute(
            r.attempts.update()
            .where(r.attempt_leased >= until - timedelta(hours=1), leased_epoch % 8 == 4)
            .values(kind="check", resume_kind="context")
        )
        await conn.execute(sa.text(
            "INSERT INTO leases (attempt_token, batch_id, input_key, worker, expires_at) "
            "SELECT attempt_token, batch_id, action_key, worker, leased_at + interval '1 minute' "
            "FROM attempts WHERE leased_at >= :recent AND mod(extract(epoch from leased_at)::int, 4) = 0"
        ), {"recent": until - timedelta(minutes=15)})
        await conn.execute(sa.text(
            "UPDATE attempts SET ended_at = NULL WHERE attempt_token IN (SELECT attempt_token FROM leases)"
        ))
        await conn.execute(sa.text(
            "INSERT INTO action_events (batch_id, action_key, at, kind, left_state) "
            "SELECT id, 'key', created_at, 'batch_submitted', 'waiting' FROM batches "
            "UNION ALL SELECT id, 'key', created_at, 'ready', 'ready' FROM batches "
            "UNION ALL SELECT id, 'key', ended_at - interval '1 millisecond', 'finished_by_peer', 'done' "
            "FROM batches WHERE check_mark IS NOT NULL AND mod(extract(epoch from created_at)::int, 8) = 2"
        ))
        await conn.execute(sa.text(
            "INSERT INTO build_releases (input_key, spec_sha256, batch_id, released_at) "
            "SELECT CASE WHEN created_at >= :since THEN :key ELSE id::text END, "
            "CASE WHEN created_at >= :since THEN :spec ELSE 'spec' END, id, ended_at "
            "FROM batches WHERE check_mark IS NULL"
        ), {"since": until - timedelta(hours=1), "key": input_key("grant"), "spec": spec("grant")})
        await conn.execute(sa.text(
            "INSERT INTO fleet_spans (host, worker, rank, kind, state, started_at, ended_at) "
            "SELECT 'host', 'worker', 0, 'ordinary@' || CAST(:process AS text), 'waiting', created_at, ended_at "
            "FROM batches WHERE check_mark IS NULL"
        ), {"process": str(UUID(int=1))})
        await conn.execute(sa.text(
            "INSERT INTO fleet_spans (host, worker, kind, state, started_at, ended_at) "
            "VALUES ('coordinator', CAST(:process AS text), 'coordinator', 'running', :start, :until), "
            "('coordinator', CAST(:token AS text), 'gap@' || CAST(:process AS text), 'outline', :fault, :fault)"
        ), {"process": str(UUID(int=1)), "token": str(uuid4()), "start": start, "until": until, "fault": until - timedelta(minutes=45)})
        await conn.execute(sa.text("ANALYZE"))


async def test_observation_queries_finish_under_the_statement_timeout_at_a_week_of_rows(
    observations: AsyncEngine,
) -> None:
    # Generate a week at one completed lease per second and probe one populated hour.
    until = datetime(2026, 12, 8, tzinfo=UTC)
    since = until - timedelta(hours=1)
    from remote_exec.coordinator import export, summary

    await seed_observation_week(observations, until)
    batch = uuid4()

    token = uuid4()
    grant = r.Grant(
        token, batch, input_key("grant"), spec("grant"), "build", "worker",
        r.ClaimReading("host0", 0, ["standard"], until, 9 << 30),
        until, False, "pkg:grant checkout", None, None, None, r.Room(32, 31, 0),
    )
    ids = [UUID(hashlib.md5(str(i).encode()).hexdigest()) for i in range(604000, 604512)]
    page = export.batch_page(since, until)
    live_room = r.live_room_leases()
    recent_room = r.recent_room_attempts(until - timedelta(seconds=122), timedelta(seconds=62))
    check_hosts = r.recent_check_hosts(until - timedelta(seconds=120))
    summary_budgets = [
        (summary.totals(since, until), 20_000),
        (summary.judged_checks(since, until), 120_000),
        (summary.memory_grants(since, until), 100_000),
        (summary.room_counts(since, until), 10_000),
        (summary.resume_counts(since, until), 10_000),
    ]
    statements = [
        r.lease_action(batch, grant.key, grant.worker, ahead=False),
        r.grant_statement(grant, 60),
        r.outline_statement(token, reported=False),
        r.outline_statement(token, reported=True),
        r.live_lease(token),
        r.end_statement([token], r.AttemptEnd("proof", "attempt", "failed")).returning(r.attempt_end),
        r.release_ended_statement([ids[-1]], r.AttemptEnd("expired", "attempt", "waiting")),
        r.close_revocations_statement({ids[-2]: until}, "cancelled", "attempt", refunded=[ids[-2]]),
        r.release_statement(until).values(batch_id=batch, input_key=grant.key, spec_sha256=grant.spec),
        r.action_events.insert().values(batch_id=batch, action_key=input_key("grant"), at=until, kind="ready", left_state="ready"),
        r.remove_skipped_leases(batch, (grant.key,)),
        page, export.action_page(ids), export.edge_page(ids), export.event_page(ids), export.attempt_page(ids, until),
        export.span_page(since, until), export.epoch_page(until), export.observation_gap_page(until),
        r.epoch_update(r.ProcessEpoch(UUID(int=1), until - timedelta(days=7)), until, stopping=False),
        live_room, recent_room, check_hosts, r.expired_spans(sa.literal(since)),
        export.saving_seed_page(since, until), export.check_seed_page(since, until),
        export.peer_checks(until, lower=since - export.CHECK_WINDOW),
    ]
    async with observations.begin() as conn:
        await conn.execute(r.store_batch(
            batch, "default", None, 0, None, None, None, fail_fast=False, running=True,
        ))
        await conn.execute(sa.text(
            "INSERT INTO actions (batch_id, input_key, spec_sha256, ac_key, theory, remaining_deps, state, tier, ready_at) "
            "VALUES (:id, :key, :spec, :ac, 'pkg:grant', 0, 'ready', 'standard', :since)"
        ), {"id": batch, "key": grant.key, "spec": grant.spec, "ac": ac_key("grant"), "since": since})
        await conn.execute(sa.update(r.batches).where(r.batch_id == batch).values(check_mark="client"))
        candidates = await conn.execute(
            sql.CLAIM_CANDIDATES, {"tiers": ["standard"], "classes": ["build"], "run_slots": 30},
        )
        assert next(row.claimable_at for row in candidates if row.batch_id == batch) == until
        locked = await conn.execute(
            sql.CLAIM_ACTION, {"batch_id": batch, "class": "build", "tier": "standard", "taken": []},
        )
        assert locked.one().claimable_at == until
        timeout = coordinator_module.DATABASE_STATEMENT_TIMEOUT
        await conn.execute(sa.select(sa.func.set_config("statement_timeout", timeout, True)))
        await conn.execute(r.attempts.update().where(r.attempt_token.in_(ids[-2:])).values(ended_at=None))
        await conn.execute(r.leases.update().values(expires_at=sa.func.now() + timedelta(minutes=5)))
        await conn.execute(r.fleet_spans.insert().values(
            host="home", worker="check", rank=32, kind=r.CHECK_HOST, state="waiting",
            started_at=until - timedelta(seconds=15), ended_at=until,
        ))
        for statement in statements:
            result = await explain(conn, statement, {}, buffers=True)
            assert result.execution_ms < float(timeout.removesuffix("s")) * 1000
            if statement is live_room or statement is recent_room:
                assert result.plan.actual_rows > 0
                assert result.plan.rows_handled() <= 10_000
            elif statement is check_hosts:
                assert result.plan.actual_rows == 1
                assert result.plan.rows_handled() <= 1_000
        for statement, budget in summary_budgets:
            result = await explain(conn, statement, {}, buffers=True)
            rows = round(result.plan.rows_handled())
            assert 0 < rows <= budget, f"{rows} rows handled, budget {budget}"
        db_now = await conn.scalar(sa.select(sa.func.now()))
        for boundary in (until - timedelta(minutes=10), until + timedelta(minutes=10)):
            result = await explain(conn, r.CLAIMED_WITHIN, {"window": db_now - boundary}, buffers=True)
            assert 0 < result.plan.rows_handled() <= 100
        assert await conn.scalar(
            sa.select(r.attempts.c.ready_at).where(r.attempt_token == token)
        ) == until
        await conn.rollback()
    async with observations.connect() as conn:
        await conn.execution_options(isolation_level="REPEATABLE READ", postgresql_readonly=True)
        async with conn.begin():
            await conn.execute(sa.select(sa.func.set_config("statement_timeout", timeout, True)))
            report = await summary.summarize(conn, since, until)
    memory = report.memory[32]
    assert report.checks == 1801
    assert report.satisfied_by_peer == 450
    assert report.resume_kinds == {"context": 450}
    assert (
        memory.passed + memory.under_floor + memory.starting_charges + memory.no_evidence
        == report.checks - report.satisfied_by_peer
    )
