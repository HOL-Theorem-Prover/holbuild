"""Compare emitted SQL with Python on the same Alembic-migrated PG17 fixture."""

import asyncio
import json
import sys
from pathlib import Path

from helpers import ExplainNode, SqlParameter
from sqlalchemy.ext.asyncio import AsyncConnection
from test_queries import STATEMENTS, query_database, seed


async def plan(
    connection: AsyncConnection, query: str, *bindings: SqlParameter, generic: bool
) -> str:
    options = "GENERIC_PLAN" if generic else "ANALYZE, TIMING OFF, SUMMARY OFF"
    savepoint = await connection.begin_nested()
    try:
        result = await connection.exec_driver_sql(
            f"EXPLAIN ({options}, FORMAT JSON) {query}", bindings
        )
        return json.dumps(result.scalar_one()[0], sort_keys=True)
    finally:
        await savepoint.rollback()


async def compare(generated: Path) -> None:
    async with query_database("sqlx_parity") as engine:
        fixture = await seed(engine)
        names = {path.stem.upper() for path in generated.glob("*.sql")}
        async with engine.begin() as connection:
            revision = await connection.exec_driver_sql("SHOW server_version_num")
            assert str(revision.scalar_one()).startswith("17")
            await connection.exec_driver_sql("SET LOCAL statement_timeout = '10s'")
            for nested_loops in (False, True):
                if nested_loops:
                    await connection.exec_driver_sql("SET LOCAL enable_hashjoin = off")
                    await connection.exec_driver_sql("SET LOCAL enable_mergejoin = off")
                for statement in STATEMENTS:
                    name = statement.name
                    if name not in names:
                        continue
                    original = statement.executable().compile(dialect=connection.dialect)
                    expanded = original.construct_expanded_state(statement.parameters(fixture))
                    port = (generated / f"{name.lower()}.sql").read_text()
                    bindings = expanded.positional_parameters
                    before = await plan(connection, expanded.statement, *bindings, generic=False)
                    after = await plan(connection, port, *bindings, generic=False)
                    before_rows = round(ExplainNode.model_validate(json.loads(before)["Plan"]).rows_handled())
                    after_rows = round(ExplainNode.model_validate(json.loads(after)["Plan"]).rows_handled())
                    before_generic = await plan(connection, expanded.statement, *bindings, generic=True)
                    after_generic = await plan(connection, port, *bindings, generic=True)
                    assert before_generic == after_generic, f"{name}: generic plans differ"
                    assert before == after, f"{name}: analyzed plans differ ({before_rows} vs {after_rows} rows)"
                    assert 0 < after_rows <= statement.budget, f"{name}: {after_rows} > {statement.budget}"
                    print(f"{name},{'nested' if nested_loops else 'default'},{before_rows},{after_rows},{statement.budget}")
            assert names == {s.name for s in STATEMENTS if s.name in names}


if __name__ == "__main__":
    print("statement,planner,python_rows,rust_rows,budget")
    asyncio.run(compare(Path(sys.argv[1])))
