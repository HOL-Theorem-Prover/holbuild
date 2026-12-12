import sqlalchemy as sa
from pydantic import BaseModel
from sqlalchemy.engine import AdaptedConnection
from sqlalchemy.ext.asyncio import AsyncEngine
from sqlalchemy.pool import ConnectionPoolEntry

from conftest import single_action_statistics
from helpers import batch_text, explain, gate_dag, input_key, mixed_dags, sql_listener
from remote_exec.coordinator import Coordinator, sql
from remote_exec.formats import parse_batch

_CHANGE_INDEX = "actions_changes_by_batch"


class IndexReads(BaseModel):
    indexrelname: str
    idx_scan: int
    idx_tup_read: int


async def index_reads(engine: AsyncEngine) -> dict[str, IndexReads]:
    async with engine.connect() as conn:
        rows = await conn.execute(
            sa.text(
                "SELECT indexrelname, idx_scan, idx_tup_read FROM pg_stat_user_indexes "
                "WHERE relid = to_regclass('actions') "
                "AND indexrelname IN ('actions_pkey', 'actions_changed', 'actions_changes_by_batch')"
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
            await conn.execute(sa.text("UPDATE actions SET attempts = 1 WHERE batch_id <> :id"), {"id": gate})
            await conn.execute(
                sa.text("UPDATE actions SET attempts = 1 WHERE batch_id = :id AND input_key = :key"),
                {"id": gate, "key": input_key(graph.actions[-1])},
            )
            await conn.exec_driver_sql("ANALYZE actions")
            result = await explain(conn, sql.CHANGED_ACTIONS, {"batch_id": gate, "since": since}, buffers=True)
        assert result.plan.actual_rows == 1
        assert set(result.plan.indexes()) == {_CHANGE_INDEX}
        assert result.plan.hit_blocks + result.plan.read_blocks < 20
