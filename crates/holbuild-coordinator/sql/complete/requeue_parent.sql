UPDATE actions SET state = 'waiting', ready_at = NULL
WHERE batch_id = $1 AND input_key = $2 AND state = 'done' AND class = 'build'
RETURNING attempts, theory
