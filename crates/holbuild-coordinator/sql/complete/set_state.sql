UPDATE actions SET state = $3, ready_at = CASE WHEN $4 OR $3 <> 'waiting' THEN ready_at END
WHERE batch_id = $1 AND input_key = $2
