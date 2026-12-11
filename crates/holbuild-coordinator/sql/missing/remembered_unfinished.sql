SELECT input_key FROM actions WHERE batch_id = $1 AND input_key = ANY($2::text[])
AND state IN ('waiting', 'ready', 'running')
