UPDATE batches SET ended_at = statement_timestamp(), (state, failure) = (
    SELECT CASE WHEN count(*) = 0 THEN 'done' ELSE 'failed' END,
           string_agg(theory || ': ' || COALESCE(last_failure, 'internal') ||
                      COALESCE(': ' || failure_detail, ''), '; ' ORDER BY theory, input_key)
    FROM actions WHERE batch_id = $1 AND class = 'build' AND state = 'failed'
)
WHERE id = $1 AND state = 'running' AND failure IS NULL AND (
    SELECT input_key FROM actions WHERE batch_id = $1 AND state IN ('waiting', 'ready', 'running')
    ORDER BY input_key LIMIT 1
) IS NULL
