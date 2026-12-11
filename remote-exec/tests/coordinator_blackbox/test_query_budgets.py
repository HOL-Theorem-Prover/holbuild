"""Measure the SQL compiled into the Rust coordinator on the busy PG17 fleet fixture."""

import os
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass
from datetime import UTC, datetime
from uuid import uuid4
from pathlib import Path

import pytest
from sqlalchemy.ext.asyncio import AsyncConnection

from helpers import ExplainNode, SqlParameter
from test_queries import STATEMENTS, Fleet, Statement, fleet as fleet

SQL = Path(__file__).resolve().parents[3] / "crates/holbuild-coordinator/sql"


@dataclass(frozen=True)
class Port:
    path: str
    order: Sequence[str]
    optional: Mapping[str, SqlParameter] | None = None

    def bindings(self, scenario: Statement, fixture: Fleet) -> tuple[SqlParameter, ...]:
        values = {"token": fixture.token, **(self.optional or {}), **scenario.parameters(fixture)}
        return tuple(values[name] for name in self.order)

    def text(self, generated: Path) -> str:
        composed = generated / f"{self.path}.sql"
        path = composed if composed.is_file() else SQL / f"{self.path}.sql"
        return path.read_text()


PORTS = {
    "RELEASABLE_BATCH": Port("complete/releasable", ("batch_id",)),
    "REFRESH_CHILDREN": Port("complete/refresh_children", ("batch_id", "keys")),
    "CHANGED_ACTIONS": Port("changed_actions", ("batch_id", "since")),
    "ACTIONS_OF_KEYS": Port("actions_of_keys", ("keys", "batch_id")),
    "HELD_READY_ACTIONS": Port("batches/held_ready_actions", ("batch_id",)),
    "CLAIM_CANDIDATES": Port("claim_candidates", ("classes", "run_slots", "tiers")),
    "CLAIM_ACTION": Port("claim_action", ("batch_id", "class", "tier", "taken")),
    "READY_BUILD": Port("ready_build", ("tiers",)),
    "LOCK_KEY": Port("work/lock_key", ("key", "spec")),
    "KEY_LEASED": Port("work/key_leased", ("key", "spec")),
    "AHEAD_CANDIDATES": Port("ahead_candidates", ("outlined", "depth")),
    "CLAIM_AHEAD_ACTION": Port(
        "claim_ahead_action",
        ("outlined", "batch_id", "keys", "depth", "tier", "taken", "outlined_only"),
    ),
    "AHEAD_PARENTS": Port("ahead_parents", ("outlined", "batch_id", "keys", "depth")),
    "COUNT_WAITING_AHEAD": Port("count_waiting_ahead", ("outlined", "batch_id")),
    "REFRESH_AHEAD_CHILDREN": Port("complete/refresh_ahead_children", ("batch_id", "key")),
    "REVOKE_AHEAD": Port("complete/revoke_ahead", ("batch_id", "keys")),
    "PEERS": Port("complete/peers", ("batch_id", "input_key", "spec_sha256")),
    "FINISH_IF_DONE": Port("complete/finish_batch", ("id",)),
    "LOCK_BUILT": Port("complete/lock_built", ("batch_id", "key")),
    "FIRST_UNFINISHED": Port("complete/first_unfinished", ("id",)),
    "FINISHED_RUNNING": Port("sweep/finished", ()),
    "COUNT_UNFINISHED": Port("count_unfinished", ("outlined", "check_batches", "check_keys", "held")),
    "COUNT_ACTIVE": Port("count_active", ("outlined", "check_batches", "check_keys", "held")),
    "BURST_DEMAND": Port("queue/demand_history", ("now", "hold")),
    "WITH locked AS (SELECT package, theory, profile FROM peak_hints WHERE profile = :profile": Port(
        "batches/refresh_peak_hints",
        ("profile", "packages", "names"),
    ),
    "SELECT state, failure, CAST(pg_snapshot_xmin": Port("batches/batch_changes", ("id",)),
    "SELECT EXISTS (SELECT 1 FROM actions WHERE state = 'ready' AND class = 'run'": Port(
        "work/run_available",
        ("tiers", "run_slots"),
    ),
    "SELECT pg_advisory_xact_lock(1752132706, 1)": Port("work/run_turn", ()),
    "FINISH_PEERS": Port("complete/finish_peers", ("batch_id", "keys", "logs")),
    "UPDATE leases SET expires_at = now() + make_interval": Port("work/heartbeat", ("token", "lease")),
    "LEASE_BATCH": Port("complete/lease_batch", ("token",)),
    "SELECT failure IS NOT NULL FROM batches WHERE id = :id": Port("complete/failing", ("id",)),
    "DELETE FROM leases WHERE attempt_token = :token RETURNING input_key": Port(
        "complete/complete_lease",
        ("token", "allow_expired"),
        {"allow_expired": True},
    ),
    "DELETE FROM leases WHERE attempt_token = :token AND expires_at > now() RETURNING input_key": Port(
        "complete/complete_lease",
        ("token", "allow_expired"),
        {"allow_expired": False},
    ),
    "UPDATE actions SET log_sha256 = COALESCE(:log, log_sha256) WHERE": Port(
        "complete/keep_log",
        ("batch_id", "input_key", "log"),
    ),
    "SELECT a.input_key, a.spec_sha256, a.theory, a.tier, a.attempts, a.interruptions": Port(
        "complete/leased_action",
        ("batch_id", "input_key", "token"),
    ),
    "UPDATE actions SET tier = 'high'": Port("complete/set_high", ("batch_id", "input_key")),
    "UNHELD_LEASES": Port("work/unheld_leases", ("worker", "held", "before")),
    "DELETE FROM leases WHERE attempt_token = :token AND expires_at > now() RETURNING input_key, worker": Port(
        "work/lost_lease",
        ("token", "expired"),
        {"expired": False},
    ),
    "MAKE_READY": Port("complete/make_ready", ("of_batch", "keys")),
    "SELECT l.attempt_token, l.batch_id FROM leases l WHERE": Port("sweep/expired", ("lease",)),
    "DELETE FROM leases WHERE attempt_token = :token AND expires_at <= now()": Port(
        "work/lost_lease",
        ("token", "expired"),
        {"expired": True},
    ),
    "SELECT a.input_key, a.spec_sha256, a.theory, a.state, a.attempts": Port(
        "work/lost_action",
        ("batch_id", "input_key"),
    ),
    "SELECT id FROM batches WHERE state = 'running' AND created_at": Port("sweep/overdue", ("secs",)),
    "DELETE FROM batches WHERE id IN": Port("sweep/trim_batches", ("hours",)),
    "WITH locked AS (SELECT package, theory, profile FROM peak_hints WHERE updated_at": Port(
        "sweep/trim_hints",
        ("days",),
    ),
    "DELETE FROM burst_demand": Port("queue/prune_demand", ("now", "hold")),
    "INSERT INTO burst_demand": Port("queue/save_demand", ("now", "workers")),
    "SELECT input_key FROM actions WHERE batch_id = :batch_id AND state IN ('waiting', 'ready', 'running') "
    "AND input_key = ANY(:keys)": Port("missing/remembered_unfinished", ("batch_id", "keys")),
    "SELECT input_key, parent_key FROM edges WHERE batch_id = :batch_id": Port("missing/edges", ("batch_id",)),
    "SELECT input_key, critical_depth, descendant_count FROM actions": Port("missing/vertices", ("batch_id",)),
    "UPDATE actions SET state = 'waiting', ready_at = NULL WHERE batch_id = :batch_id": Port(
        "complete/requeue_parent",
        ("batch_id", "input_key"),
    ),
    "SELECT state FROM batches WHERE id = :id FOR NO KEY UPDATE": Port("batches/lock_batch", ("id",)),
    "SELECT state FROM batches WHERE id = :id FOR SHARE": Port("complete/lock_batch_shared", ("id",)),
    "SKIP_DESCENDANTS": Port("complete/skip_descendants", ("id", "key", "reason")),
    "UPDATE batches SET state = :state, failure = :failure": Port("batches/end_batch", ("id", "state", "failure")),
    "CANCEL_UNFINISHED": Port("batches/cancel_unfinished", ("id",)),
    "REVOKE_BATCH_LEASES": Port("batches/revoke_leases", ("id",)),
    "SELECT EXISTS (SELECT 1 FROM leases WHERE batch_id = :id)": Port("sweep/has_leases", ("id",)),
    "UPDATE batches SET failure = :failure WHERE id = :id": Port("sweep/deadline", ("id", "failure")),
    "UPDATE actions SET last_failure = 'deadline'": Port("sweep/deadline_actions", ("id", "detail")),
    "SELECT ahead_cap, max_heap_mb FROM batches": Port("ahead_batch", ("id",)),
    "SELECT state, ahead_cap FROM batches": Port("ahead_batch", ("id",)),
    "UPDATE actions SET log_sha256 = CASE WHEN CAST(:failed AS boolean)": Port(
        "complete/write_result",
        ("batch_id", "input_key", "failed", "log", "failure", "detail", "timings", "log_inline"),
    ),
    "UPDATE actions SET attempts = attempts - 1, ahead = 'abandoned'": Port(
        "complete/charge_retry",
        ("batch_id", "input_key", "refund", "interrupted", "abandon"),
        {"refund": True, "interrupted": False, "abandon": True},
    ),
    "UPDATE actions SET attempts = attempts - 1, ahead = CASE": Port(
        "complete/charge_retry",
        ("batch_id", "input_key", "refund", "interrupted", "abandon"),
        {"refund": True, "interrupted": False, "abandon": False},
    ),
    "UPDATE actions SET attempts = attempts - 1, interruptions = interruptions + 1 WHERE": Port(
        "complete/charge_retry",
        ("batch_id", "input_key", "refund", "interrupted", "abandon"),
        {"refund": True, "interrupted": True, "abandon": False},
    ),
    "UPDATE actions SET attempts = attempts - 1 WHERE": Port(
        "complete/charge_retry",
        ("batch_id", "input_key", "refund", "interrupted", "abandon"),
        {"refund": True, "interrupted": False, "abandon": False},
    ),
    "UPDATE actions SET last_failure = CASE": Port(
        "work/lost_failure", ("batch_id", "input_key", "final", "failure", "kind"), {"kind": "lease expired"}
    ),
    "SELECT theory, state, attempts FROM actions": Port("missing/parent", ("batch_id", "input_key")),
    "SELECT theory FROM actions WHERE batch_id = :batch_id AND input_key = :input_key": Port(
        "missing/parent", ("batch_id", "input_key")
    ),
    "INSERT INTO edges (batch_id, input_key, parent_key) VALUES (:batch_id, :child, :parent)": Port(
        "missing/add_edge", ("batch_id", "child", "parent")
    ),
    "INSERT INTO peak_hints": Port(
        "complete/record_peak",
        ("package", "theory", "profile", "peak", "lower", "standard"),
        {"lower": False, "standard": 1000},
    ),
    "LOWER_PEAK": Port(
        "complete/record_peak",
        ("package", "theory", "profile", "peak", "lower", "standard_tier_mb"),
        {"lower": True},
    ),
    "REFRESH_REQUEUED_CHILDREN": Port("complete/refresh_children", ("batch_id", "keys")),
}


@dataclass(frozen=True)
class Case:
    path: str
    bind: Callable[[Fleet], tuple[SqlParameter, ...]]
    budget: int


def action(fleet: Fleet, state: str = "running") -> tuple[SqlParameter, ...]:
    return fleet.fresh, fleet.arrival.keys(state)[0]


BUSY_FLEET_STATEMENTS = (
    Case("batches/queue_events", lambda f: (f.fresh, "ready", "ready", f.arrival.keys("ready")[:20]), 100),
    Case(
        "batches/store_actions",
        lambda f: (f.fresh, "build", ["new"], ["ac"], ["s"], ["pkg:new"], [0], ["standard"], [1], [1]),
        100,
    ),
    Case("batches/store_batch", lambda _: (uuid4(), "running", "default", None, False, 0, None, None, None), 100),
    Case("batches/store_blob", lambda f: (f.fresh, "a" * 64, b"content"), 100),
    Case(
        "batches/store_edges",
        lambda f: (f.fresh, f.arrival.keys("running")[-1:], f.arrival.keys("waiting")[-1:]),
        100,
    ),
    Case("complete/refresh_action", lambda f: action(f, "waiting"), 11_000),
    Case("complete/remove_skipped_leases", lambda f: (f.fresh, f.arrival.keys("running")[:1]), 1_500),
    Case("complete/set_state", lambda f: (*action(f), "failed", False), 10_000),
    Case(
        "missing/priorities",
        lambda f: (f.fresh, f.arrival.keys("running")[:1], [2], [2]),
        10_000,
    ),
    Case("sweep/release_batches", lambda _: (), 27_000),
    Case("work/lease_action", lambda f: (*action(f, "ready"), "worker", False), 11_000),
    Case("work/load_inline", lambda f: (f.fresh,), 100),
    Case("work/outlined", lambda f: (f.token,), 100),
    Case("work/published", lambda f: (f.token, True), 100),
    Case(
        "work/record_end",
        lambda f: (f.token, "proof", "attempt", "failed", None, False, "none", None, None, True),
        100,
    ),
    Case(
        "work/record_grant",
        lambda f: (
            uuid4(),
            *action(f, "ready"),
            "build",
            "s",
            "worker",
            60,
            datetime.now(UTC),
            '{"tiers":["standard"],"kind":"ordinary","host":"host","ahead":false}',
        ),
        100,
    ),
)


@pytest.fixture
def generated_sql() -> Path:
    path = os.environ.get("HOLBUILD_COORDINATOR_SQL")
    if path is None:
        pytest.skip("set HOLBUILD_COORDINATOR_SQL to the coordinator build output")
    return Path(path).resolve(strict=True)


def test_ported_budgets_name_real_statements() -> None:
    assert PORTS.keys() <= {scenario.name for scenario in STATEMENTS}


async def explain_rows(connection: AsyncConnection, query: str, args: tuple[SqlParameter, ...]) -> int:
    result = await connection.exec_driver_sql(f"EXPLAIN (ANALYZE, TIMING OFF, SUMMARY OFF, FORMAT JSON) {query}", args)
    plan = ExplainNode.model_validate(result.scalar_one()[0]["Plan"])
    return round(plan.rows_handled())


@pytest.mark.parametrize("nested_loops", [False, True], ids=["default", "nested-loops"])
@pytest.mark.parametrize("scenario", [s for s in STATEMENTS if s.name in PORTS], ids=lambda s: s.name[:60])
async def test_statement_keeps_its_busy_fleet_row_budget(
    generated_sql: Path,
    fleet: Fleet,
    scenario: Statement,
    nested_loops: bool,
) -> None:
    port = PORTS[scenario.name]
    async with fleet.engine.connect() as connection:
        assert 170000 <= int((await connection.exec_driver_sql("SHOW server_version_num")).scalar_one()) < 180000
        await connection.exec_driver_sql("SET LOCAL statement_timeout = '10s'")
        if nested_loops:
            await connection.exec_driver_sql("SET LOCAL enable_hashjoin = off")
            await connection.exec_driver_sql("SET LOCAL enable_mergejoin = off")
        rows = await explain_rows(connection, port.text(generated_sql), port.bindings(scenario, fleet))
    assert 0 < rows <= scenario.budget, f"{port.path}: {rows} rows handled, budget {scenario.budget}"


@pytest.mark.parametrize("nested_loops", [False, True], ids=["default", "nested-loops"])
@pytest.mark.parametrize("scenario", BUSY_FLEET_STATEMENTS, ids=lambda case: case.path)
async def test_additional_statements_keep_their_busy_fleet_row_budgets(
    fleet: Fleet,
    scenario: Case,
    nested_loops: bool,
) -> None:
    async with fleet.engine.connect() as connection:
        await connection.exec_driver_sql("SET LOCAL statement_timeout = '10s'")
        if nested_loops:
            await connection.exec_driver_sql("SET LOCAL enable_hashjoin = off")
            await connection.exec_driver_sql("SET LOCAL enable_mergejoin = off")
        rows = await explain_rows(connection, (SQL / f"{scenario.path}.sql").read_text(), scenario.bind(fleet))
    assert 0 <= rows <= scenario.budget, (scenario.path, rows, scenario.budget)
