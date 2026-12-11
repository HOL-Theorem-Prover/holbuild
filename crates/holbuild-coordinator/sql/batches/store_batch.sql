INSERT INTO batches (id, state, profile, max_heap_mb, fail_fast, priority, ahead_cap, checkout, check_mark, ended_at)
VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, CASE WHEN $2 = 'done' THEN now() END)
ON CONFLICT (id) DO NOTHING
RETURNING id
