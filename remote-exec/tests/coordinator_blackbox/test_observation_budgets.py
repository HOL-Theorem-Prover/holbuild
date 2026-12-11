"""Run the pinned week-of-observations fixture against the Rust coordinator SQL."""

import hashlib
from datetime import UTC, datetime, timedelta
from uuid import UUID

from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine

from helpers import ExplainNode, SqlParameter
from test_queries import observations as observations, seed_observation_week

from .test_query_budgets import SQL

UNTIL = datetime(2026, 12, 8, tzinfo=UTC)
SINCE = UNTIL - timedelta(hours=1)
SUMMARY_BUDGETS = (
    ("totals", 20_000),
    ("judged_checks", 120_000),
    ("memory_grants", 100_000),
    ("room_counts", 10_000),
    ("resume_counts", 10_000),
)


BATCH_PAGES = ("actions", "edges", "events")
WINDOW_PAGES = ("span", "saving_seed", "check_seed")
END_PAGES = ("epoch", "observation_gap")
ROOM_READS = ("live_room_leases", "recent_room_attempts", "recent_check_hosts")
SPAN_WRITES = ("epoch", "open", "close", "update_epoch", "prune", "prune_releases", "revoked_result")
OBSERVATION_STATEMENTS = (
    "export/batches",
    "export/attempts",
    *(f"export/{name}" for name in (*BATCH_PAGES, *WINDOW_PAGES, *END_PAGES)),
    *(f"summary/{name}" for name, _ in SUMMARY_BUDGETS),
    *(f"spans/{name}" for name in (*ROOM_READS, *SPAN_WRITES)),
)


async def plan(connection: AsyncConnection, path: str, *parameters: SqlParameter) -> ExplainNode:
    statement = (SQL / f"{path}.sql").read_text()
    result = await connection.exec_driver_sql(
        f"EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, FORMAT JSON) {statement}", parameters
    )
    document = result.scalar_one()[0]
    assert document["Execution Time"] < 60_000, path
    return ExplainNode.model_validate(document["Plan"])


async def test_observation_queries_keep_their_weekly_row_budgets(observations: AsyncEngine) -> None:
    await seed_observation_week(observations, UNTIL)
    ids = [UUID(hashlib.md5(str(i).encode()).hexdigest()) for i in range(604000, 604512)]
    async with observations.begin() as connection:
        await connection.exec_driver_sql("SET LOCAL statement_timeout = '60s'")
        await connection.exec_driver_sql("UPDATE leases SET expires_at = now() + interval '5 minutes'")
        await connection.exec_driver_sql(
            """INSERT INTO fleet_spans (host, worker, rank, kind, state, started_at, ended_at)
               VALUES ('home', 'check', 32, 'check-host', 'waiting', $1::timestamptz - interval '15 seconds', $1)""",
            (UNTIL,),
        )
        for path, budget in SUMMARY_BUDGETS:
            measured = await plan(connection, f"summary/{path}", SINCE, UNTIL)
            assert 0 < (rows := round(measured.rows_handled())) <= budget, (path, rows, budget)

        live = await plan(connection, "spans/live_room_leases")
        assert live.actual_rows > 0 and live.rows_handled() <= 10_000
        recent = await plan(connection, "spans/recent_room_attempts", UNTIL - timedelta(seconds=122), 62.0)
        assert recent.actual_rows > 0 and recent.rows_handled() <= 10_000
        bases = await plan(connection, "spans/recent_check_hosts", UNTIL - timedelta(seconds=120))
        assert bases.actual_rows == 1 and bases.rows_handled() <= 1_000

        await plan(connection, "export/batches", SINCE, UNTIL, None, None)
        for page in BATCH_PAGES:
            await plan(connection, f"export/{page}", ids)
        await plan(connection, "export/attempts", ids, UNTIL)
        for page in WINDOW_PAGES:
            await plan(connection, f"export/{page}", SINCE, UNTIL)
        for page in END_PAGES:
            await plan(connection, f"export/{page}", UNTIL)

        process = str(UUID(int=2))
        await plan(connection, "spans/epoch", process, SINCE)
        await plan(connection, "spans/update_epoch", process, SINCE, UNTIL, True)
        await plan(
            connection,
            "spans/open",
            '[{"host":"home","worker":"sighting","kind":"ordinary","state":"waiting","started_at":"2026-12-07T23:00:00Z"}]',
        )
        await plan(
            connection,
            "spans/close",
            '[{"host":"home","worker":"sighting","kind":"ordinary","state":"waiting","started_at":"2026-12-07T23:00:00Z","ended_at":"2026-12-07T23:00:01Z"}]',
        )
        await plan(connection, "spans/prune", 168)
        await plan(connection, "spans/prune_releases", 168)
        await plan(connection, "spans/revoked_result", ids[-1], UNTIL, "received", 62.0)
