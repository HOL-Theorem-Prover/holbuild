"""Every compiled application query has a row budget or a dense-fixture timeout."""

import json
from pathlib import Path

from .test_observation_budgets import OBSERVATION_STATEMENTS
from .test_query_budgets import BUSY_FLEET_STATEMENTS, PORTS, SQL, Port, generated_sql as generated_sql

READ_ONLY_TRANSACTION = "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY"


def test_compiled_application_queries_all_have_budgets(generated_sql: Path) -> None:
    paths = {port.path for port in PORTS.values()}
    paths.update(case.path for case in BUSY_FLEET_STATEMENTS)
    paths.update(OBSERVATION_STATEMENTS)
    measured = {Port(path, ()).text(generated_sql) for path in paths}
    metadata = SQL.parents[2] / ".sqlx"
    compiled = {json.loads(file.read_text())["query"] for file in metadata.glob("query-*.json")}
    assert compiled - measured == {READ_ONLY_TRANSACTION}
    assert not measured - compiled
