SELECT state, failure, CAST(pg_snapshot_xmin(pg_current_snapshot()) AS text) AS "xmin!"
FROM batches WHERE id = $1
