WITH RECURSIVE blocked(input_key) AS (
    SELECT CAST($2 AS text)
    UNION
    SELECT e.input_key FROM blocked p CROSS JOIN LATERAL unnest(ARRAY(
        SELECT e.input_key FROM edges e WHERE e.batch_id = $1 AND e.parent_key = p.input_key
    )) AS e(input_key)
)
UPDATE actions SET state = 'cancelled', last_failure = $3, failure_detail = NULL
WHERE batch_id = $1 AND input_key = ANY(ARRAY(SELECT input_key FROM blocked))
AND state IN ('waiting', 'ready', 'running') RETURNING input_key
