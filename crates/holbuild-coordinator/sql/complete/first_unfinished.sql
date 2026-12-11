SELECT input_key FROM actions WHERE batch_id = $1 AND state IN ('waiting', 'ready', 'running')
ORDER BY input_key LIMIT 1
