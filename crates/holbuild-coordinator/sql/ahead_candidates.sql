WITH RECURSIVE outlined AS MATERIALIZED ({outlined_leases}), capped AS MATERIALIZED (
    SELECT b.id, b.priority, (
        SELECT count(*) FROM actions w WHERE w.batch_id = b.id AND {waiting_ahead}
    ) < b.ahead_cap AS under_cap
    FROM batches b WHERE b.state = 'running' AND b.ahead_cap IS NOT NULL
), ahead_batches AS MATERIALIZED (
    SELECT id, priority, under_cap FROM capped
    WHERE under_cap OR id IN (SELECT batch_id FROM outlined)
), waiting_ahead AS MATERIALIZED (
    SELECT w.batch_id, w.input_key, ARRAY(
        SELECT e.parent_key FROM edges e WHERE e.batch_id = w.batch_id AND e.input_key = w.input_key
    ) AS parents
    FROM ahead_batches b JOIN actions w ON w.batch_id = b.id
    WHERE b.under_cap AND w.state = 'running' AND w.ahead = 'ahead' AND w.remaining_deps > 0
    AND (w.batch_id, w.input_key) NOT IN (SELECT batch_id, input_key FROM outlined)
), generations(batch_id, input_key, generation) AS (
    SELECT r.batch_id, r.input_key, 0
    FROM ahead_batches b JOIN actions r ON r.batch_id = b.id AND r.state = 'running' AND r.remaining_deps = 0
    WHERE b.under_cap
    UNION
    SELECT batch_id, input_key, 0 FROM outlined WHERE batch_id IN (SELECT id FROM ahead_batches)
    UNION
    SELECT g.batch_id, w.input_key, g.generation + 1
    FROM generations g JOIN waiting_ahead w ON w.batch_id = g.batch_id AND g.input_key = ANY(w.parents)
    WHERE CAST($2 AS integer) IS NULL OR g.generation < $2
), running AS MATERIALIZED (
    SELECT batch_id, input_key FROM generations GROUP BY batch_id, input_key
    HAVING CAST($2 AS integer) IS NULL OR max(generation) < $2
), children AS MATERIALIZED (
    SELECT r.batch_id, count(*) AS running_parents,
    count(*) FILTER (WHERE (r.batch_id, r.input_key) IN (SELECT batch_id, input_key FROM outlined)) AS outlined_parents, (
        SELECT a FROM actions a WHERE a.batch_id = r.batch_id AND a.input_key = e.input_key
    ) AS a
    FROM running r CROSS JOIN LATERAL unnest(ARRAY(
        SELECT e.input_key FROM edges e WHERE e.batch_id = r.batch_id AND e.parent_key = r.input_key
    )) AS e(input_key)
    GROUP BY r.batch_id, e.input_key
)
SELECT (c.a).batch_id AS "batch_id!", (c.a).input_key AS "input_key!", (c.a).tier AS "tier!", b.priority,
    (c.a).critical_depth AS "critical_depth!", (c.a).descendant_count AS "descendant_count!",
    c.outlined_parents = c.running_parents AS "outlined!", (c.a).spec_sha256 AS "spec_sha256!"
FROM children c JOIN ahead_batches b ON b.id = c.batch_id
WHERE (c.a).state = 'waiting' AND (c.a).class = 'build' AND (c.a).ahead <> 'abandoned'
AND (c.a).remaining_deps = c.running_parents AND (b.under_cap OR c.outlined_parents = c.running_parents)
AND ((c.a).input_key, (c.a).spec_sha256) NOT IN {leased_specs}
ORDER BY b.priority DESC, (c.a).critical_depth DESC, (c.a).descendant_count DESC,
    c.outlined_parents = c.running_parents DESC, (c.a).theory, (c.a).input_key
