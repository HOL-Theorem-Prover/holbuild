from datetime import UTC, datetime
from uuid import uuid4

import httpx
import pytest
import sqlalchemy as sa
from helpers import input_key, sql_listener
from sqlalchemy.engine import Connection, ExecutionContext
from sqlalchemy.engine.interfaces import DBAPICursor
from sqlalchemy.ext.asyncio import AsyncConnection

from remote_exec.coordinator import Coordinator
from remote_exec.coordinator import records as r
from remote_exec.coordinator.producers import ProducerUnavailable, RunProducers
from remote_exec.formats import RunOutput, action_cache_key


async def seed_history(conn: AsyncConnection) -> None:
    number = sa.func.generate_series(1, 4096).column_valued("number")
    batch_state = sa.case(
        (number <= 64, "running"), (number % 4 == 0, "failed"), (number % 7 == 0, "cancelled"), else_="done"
    )
    await conn.execute(
        r.batches.insert().from_select(
            [r.batch_id, r.batch_state, r.batches.c.profile],
            sa.select(sa.cast(sa.func.md5(sa.cast(number, r.string)), r.uuid), batch_state, sa.literal("default")),
        )
    )
    batch_text = sa.cast(r.batch_id, r.string)
    key = sa.func.encode(sa.func.sha256(sa.func.convert_to(batch_text, "UTF8")), "hex")
    await conn.execute(
        r.actions.insert().from_select(
            [
                r.action_batch,
                r.action_key,
                r.action_ac_key,
                r.action_spec,
                r.action_theory,
                r.action_remaining,
                r.action_state,
                r.action_tier,
                r.action_class,
            ],
            sa.select(
                r.batch_id,
                key,
                key,
                key,
                sa.literal("pkg:history"),
                sa.literal(0),
                sa.case((r.batch_state == "running", "ready"), else_=r.batch_state),
                sa.literal("standard"),
                sa.case((batch_text.like("0%"), "run"), else_="build"),
            ).select_from(r.batches),
        )
    )


async def insert_producer(conn: AsyncConnection, key: str, created: datetime, *, active: bool) -> None:
    batch = uuid4()
    await conn.execute(
        r.batches.insert().values(
            id=batch,
            state="running" if active else "done",
            profile="default",
            created_at=created,
        )
    )
    await conn.execute(
        r.actions.insert().values(
            {
                r.action_batch: batch,
                r.action_key: key,
                r.action_ac_key: action_cache_key(key),
                r.action_spec: key,
                r.action_theory: "pkg:producer",
                r.action_remaining: 0,
                r.action_state: "ready" if active else "done",
                r.action_tier: "standard",
                r.action_class: "run",
            }
        )
    )


async def test_recent_producer_cache_miss_uses_run_index(coordinator: Coordinator) -> None:
    engine = coordinator.engine
    key = input_key("producer")
    async with engine.begin() as conn:
        await seed_history(conn)
        await insert_producer(conn, key, datetime(2026, 1, 2, tzinfo=UTC), active=False)
        await conn.exec_driver_sql("ANALYZE actions, batches")

    submit_during_lookup = False

    async def missing(request: httpx.Request) -> httpx.Response:
        assert request.url.path == f"/ac/{action_cache_key(key)}"
        if submit_during_lookup:
            # The active producer appeared after resolve's first database read.
            async with engine.begin() as conn:
                await insert_producer(conn, key, datetime(2026, 1, 1, tzinfo=UTC), active=True)
        return httpx.Response(404)

    issued: list[tuple[str, tuple[str | list[str], ...]]] = []

    def capture(
        _conn: Connection,
        _cursor: DBAPICursor,
        statement: str,
        parameters: tuple[str | list[str], ...],
        _context: ExecutionContext,
        _executemany: bool,
    ) -> None:
        if statement.startswith("SELECT DISTINCT ON (actions.input_key)"):
            issued.append((statement, parameters))

    async with httpx.AsyncClient(transport=httpx.MockTransport(missing)) as cache:
        producers = RunProducers(engine, cache, ["http://cache.test"])
        inputs = [RunOutput(key, "piece")]
        with sql_listener(engine.sync_engine, "before_cursor_execute", capture):
            with pytest.raises(ProducerUnavailable, match=f"producer {key} has no cached outputs"):
                await producers.resolve(inputs)
            submit_during_lookup = True
            assert await producers.resolve(inputs) is None

    _, (statement, parameters) = issued
    async with engine.connect() as conn:
        analyzed = await conn.exec_driver_sql(f"EXPLAIN (ANALYZE, BUFFERS) {statement}", parameters)
        await conn.exec_driver_sql("SET LOCAL plan_cache_mode = force_generic_plan")
        await conn.exec_driver_sql(f"PREPARE recent_producer AS {statement}")
        args = ", ".join(
            str(
                sa.literal(arg, type_=r.tiers if isinstance(arg, list) else r.string).compile(
                    dialect=conn.dialect,
                    compile_kwargs={"literal_binds": True},
                )
            )
            for arg in parameters
        )
        generic = await conn.exec_driver_sql(f"EXPLAIN EXECUTE recent_producer({args})")
        await conn.exec_driver_sql("DEALLOCATE recent_producer")
        generic_plan = "\n".join(generic.scalars())
        assert "Index Cond: (input_key = ANY ($1))" in generic_plan, generic_plan
        for plan in ("\n".join(analyzed.scalars()), generic_plan):
            assert "actions_run_by_key" in plan, plan
            assert "Seq Scan on actions" not in plan, plan
            assert "Index Cond: (input_key = ANY" in plan, plan
