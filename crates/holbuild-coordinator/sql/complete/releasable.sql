SELECT a.input_key, ARRAY(
    SELECT (SELECT p.ac_key FROM actions p WHERE p.batch_id = e.batch_id AND p.input_key = e.parent_key)
    FROM edges e WHERE e.batch_id = a.batch_id AND e.input_key = a.input_key ORDER BY e.parent_key
) AS "cache_keys!", ARRAY(
    SELECT e.parent_key FROM edges e WHERE e.batch_id = a.batch_id AND e.input_key = a.input_key ORDER BY e.parent_key
) AS "parent_keys!"
FROM actions a JOIN batches b ON b.id = a.batch_id
WHERE a.state = 'waiting' AND a.remaining_deps = 0 AND b.state = 'running' AND a.batch_id = $1
