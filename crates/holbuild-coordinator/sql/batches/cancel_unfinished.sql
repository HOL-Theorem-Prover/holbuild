UPDATE actions SET state = 'cancelled'
WHERE batch_id = $1 AND state IN ('waiting', 'ready', 'running')
RETURNING input_key
