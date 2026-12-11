UPDATE actions a SET remaining_deps = (
    SELECT count(*) FROM edges e WHERE e.batch_id = a.batch_id AND e.input_key = a.input_key AND (
        SELECT p.state FROM actions p WHERE p.batch_id = e.batch_id AND p.input_key = e.parent_key
    ) <> 'done'
)
WHERE a.batch_id = $1 AND a.state = 'running' AND a.ahead = 'ahead' AND a.remaining_deps > 0
AND a.input_key = ANY(ARRAY(SELECT input_key FROM edges WHERE batch_id = $1 AND parent_key = $2))
