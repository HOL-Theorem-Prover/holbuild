SELECT candidates.batch_id, candidates.action_class, candidates.tier, candidates.max_heap_mb, candidates.priority, candidates.checkout, candidates.theory, candidates.critical_depth, candidates.descendant_count, candidates.ready_at, candidates.input_key, candidates.spec_sha256, candidates.check_mark, candidates.check_last_claimed_at, candidates.running, candidates.last_claimed_at, candidates.created_at, candidates.running_priority, CASE WHEN (candidates.check_mark IS NOT NULL) THEN {claimable_time} END AS claimable_at
FROM (
WITH run_capacity AS MATERIALIZED (
    SELECT 'run' = ANY(CAST($1 AS text[])) AND (
        SELECT count(*) FROM actions WHERE state = 'running' AND class = 'run'
    ) < $2 AS available
)
SELECT b.id AS batch_id, c.class AS action_class, t.tier, b.max_heap_mb, b.priority, b.checkout, ready.theory,
    ready.critical_depth, ready.descendant_count, ready.ready_at, ready.input_key, ready.spec_sha256, b.check_mark,
    ready.last_claimed_at AS check_last_claimed_at,
    (SELECT count(*) FROM actions r WHERE r.batch_id = b.id AND r.state = 'running') AS running,
    (SELECT max(l.last_claimed_at) FROM actions l WHERE l.batch_id = b.id) AS last_claimed_at,
    b.created_at,
    (SELECT count(*) FROM actions r WHERE r.state = 'running' AND r.class = 'build'
     AND (SELECT priority FROM batches WHERE id = r.batch_id) > 0) AS running_priority
FROM batches b
CROSS JOIN (SELECT DISTINCT unnest(CAST($1 AS text[]))) c (class)
CROSS JOIN (SELECT DISTINCT unnest(CAST($3 AS text[]))) t (tier)
CROSS JOIN LATERAL (
    SELECT a.theory, a.critical_depth, a.descendant_count, a.ready_at, a.input_key, a.spec_sha256, a.last_claimed_at FROM actions a
    WHERE a.batch_id = b.id AND a.state = 'ready' AND a.class = c.class AND a.tier = t.tier
    AND (a.class = 'run' OR (a.input_key, a.spec_sha256) NOT IN {leased_specs})
    ORDER BY a.critical_depth DESC, a.descendant_count DESC, a.theory, a.input_key
    LIMIT 1
) ready
WHERE b.state = 'running'
AND (c.class = 'build' OR (SELECT available FROM run_capacity))
) AS candidates ORDER BY candidates.action_class, candidates.priority DESC, candidates.running, candidates.last_claimed_at NULLS FIRST, candidates.created_at, candidates.batch_id, array_position(CAST($3 AS TEXT[]), candidates.tier)
