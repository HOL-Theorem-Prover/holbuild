UPDATE actions c SET (remaining_deps, state, ready_at) = (
    SELECT n.remaining, CASE WHEN n.remaining > 0 THEN 'waiting' ELSE c.state END,
    CASE WHEN n.remaining > 0 AND c.state = 'ready' THEN NULL ELSE c.ready_at END
    FROM (
        SELECT count(*) AS remaining FROM edges e
        WHERE e.batch_id = c.batch_id AND e.input_key = c.input_key AND (
            SELECT p.state FROM actions p WHERE p.batch_id = e.batch_id AND p.input_key = e.parent_key
        ) <> 'done'
    ) n
)
WHERE c.batch_id = $1 AND c.input_key = ANY(ARRAY(SELECT input_key FROM edges WHERE batch_id = $1 AND parent_key = ANY($2))) AND c.state IN ('waiting', 'ready')
