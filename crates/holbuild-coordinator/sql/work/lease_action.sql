UPDATE actions a SET
    state = 'running', attempts = attempts + 1, finished_at = NULL, worker = $3,
    last_claimed_at = CASE WHEN b.check_mark IS NOT NULL
        THEN greatest(clock_timestamp(), a.last_claimed_at + interval '1 microsecond')
        ELSE now() END,
    ahead = CASE WHEN $4::bool THEN 'ahead' WHEN a.ahead = 'abandoned' THEN 'abandoned' ELSE 'no' END
FROM batches b
WHERE a.batch_id = $1 AND a.input_key = $2 AND a.batch_id = b.id
RETURNING b.checkout,
    (b.ahead_cap IS NOT NULL AND a.class = 'build' AND (a.critical_depth > 0 OR $4::bool)) AS "pipelined!",
    b.max_heap_mb
