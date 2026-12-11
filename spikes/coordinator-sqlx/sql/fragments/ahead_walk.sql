WITH RECURSIVE walk(batch_id, root, input_key, distance, generation, outlined) AS (
    SELECT k.batch_id, k.input_key, e.parent_key, 1, 1, {outlined_k}
    FROM (SELECT (SELECT CAST($2 AS uuid)) AS batch_id, unnest(CAST($3 AS text[])) AS input_key) k
    CROSS JOIN LATERAL unnest(ARRAY(
        SELECT e.parent_key FROM edges e WHERE e.batch_id = k.batch_id AND e.input_key = k.input_key
    )) AS e(parent_key)
    UNION
    SELECT w.batch_id, w.root, e.parent_key, w.distance + 1,
        CASE WHEN NOT w.outlined THEN w.generation + 1 END, {outlined_w}
    FROM walk w
    CROSS JOIN LATERAL unnest(ARRAY(
        SELECT e.parent_key FROM edges e WHERE e.batch_id = w.batch_id AND e.input_key = w.input_key
    )) AS e(parent_key)
    WHERE (CAST($4 AS integer) IS NULL OR w.outlined OR w.generation IS NULL OR w.generation < $4) AND (
        SELECT p.state = 'running' AND p.remaining_deps > 0 FROM actions p
        WHERE p.batch_id = w.batch_id AND p.input_key = w.input_key
    )
), walked AS MATERIALIZED (
    SELECT w.root, w.input_key, w.distance, w.generation, w.outlined, (
        SELECT p FROM actions p WHERE p.batch_id = w.batch_id AND p.input_key = w.input_key
    ) AS p
    FROM walk w
), ancestors AS MATERIALIZED (
    SELECT root, input_key, distance, generation, outlined, (p).spec_sha256, (p).state, (p).remaining_deps
    FROM walked WHERE (p).state <> 'done'
)
