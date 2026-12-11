SELECT id FROM batches b WHERE state = 'running' AND failure IS NULL AND (
    SELECT input_key FROM actions WHERE batch_id = b.id AND state IN ('waiting', 'ready', 'running')
    ORDER BY input_key LIMIT 1
) IS NULL
