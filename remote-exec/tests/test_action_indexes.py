import sqlalchemy as sa
from pydantic import BaseModel
from sqlalchemy.engine import AdaptedConnection
from sqlalchemy.ext.asyncio import AsyncEngine
from sqlalchemy.pool import ConnectionPoolEntry

from conftest import single_action_statistics
from helpers import batch_text, explain, gate_dag, input_key, mixed_dags, sql_listener
from remote_exec.coordinator import Coordinator, records, sql
from remote_exec.formats import parse_batch

_CHANGE_INDEX = "actions_changes_by_batch"


class IndexReads(BaseModel):
    indexrelname: str
    idx_scan: int
    idx_tup_read: int


async def index_reads(engine: AsyncEngine) -> dict[str, IndexReads]:
    async with engine.connect() as conn:
        indexes = sa.table(
            "pg_stat_user_indexes",
            sa.column("relid"),
            sa.column("indexrelname"),
            sa.column("idx_scan"),
            sa.column("idx_tup_read"),
        )
        rows = await conn.execute(
            sa.select(indexes.c.indexrelname, indexes.c.idx_scan, indexes.c.idx_tup_read).where(
                indexes.c.relid == sa.func.to_regclass("actions"),
                indexes.c.indexrelname.in_(["actions_pkey", "actions_changed", _CHANGE_INDEX]),
            )
        )
        return {row.indexrelname: IndexReads.model_validate(row) for row in rows.mappings()}


async def test_edge_checks_use_action_keys_and_change_feed_uses_xids(coordinator: Coordinator) -> None:
    engine = coordinator.engine
    graph = gate_dag()

    def flush_statistics(connection: AdaptedConnection | None, _record: ConnectionPoolEntry) -> None:
        if connection is not None:
            connection.run_async(lambda driver: driver.execute("SELECT pg_stat_force_next_flush()"))

    async with single_action_statistics(coordinator):
        with sql_listener(engine.sync_engine, "checkin", flush_statistics):
            for dag in mixed_dags():
                await coordinator.submit(parse_batch(batch_text(dag.actions, dag.edges)), "default", ahead_cap=8)
            before = await index_reads(engine)
            gate = await coordinator.submit(
                parse_batch(batch_text(graph.actions, graph.edges)), "default", ahead_cap=8, priority=2
            )
            after = await index_reads(engine)

        change_scans = sum(after[name].idx_scan - before[name].idx_scan for name in after if name != "actions_pkey")
        assert change_scans == 0
        primary_scans = after["actions_pkey"].idx_scan - before["actions_pkey"].idx_scan
        primary_tuples = after["actions_pkey"].idx_tup_read - before["actions_pkey"].idx_tup_read
        assert primary_scans >= 2 * len(graph.edges)
        assert primary_tuples <= 3 * len(graph.edges)

        async with engine.begin() as conn:
            since = str(await conn.scalar(sa.select(sa.cast(sa.func.pg_current_xact_id(), sa.Text))))
            mark_attempted = records.actions.update().values(attempts=1)
            await conn.execute(mark_attempted.where(records.action_batch != gate))
            await conn.execute(
                mark_attempted.where(
                    records.action_batch == gate,
                    records.action_key == input_key(graph.actions[-1]),
                )
            )
            await conn.exec_driver_sql("ANALYZE actions")
            result = await explain(conn, sql.CHANGED_ACTIONS, {"batch_id": gate, "since": since}, buffers=True)
        assert result.plan.actual_rows == 1
        assert set(result.plan.indexes()) == {_CHANGE_INDEX}
        assert result.plan.hit_blocks + result.plan.read_blocks < 20
