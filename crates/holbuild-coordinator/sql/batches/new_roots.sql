UPDATE actions SET state = 'ready', ready_at = COALESCE(ready_at, statement_timestamp())
WHERE batch_id = $1 AND input_key = ANY($2::text[]) AND state = 'waiting' AND remaining_deps = 0
RETURNING input_key
