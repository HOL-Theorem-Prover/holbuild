WITH outlined AS MATERIALIZED ({outlined_leases}),
tracked AS (SELECT * FROM unnest($2::uuid[], $3::text[], $4::bool[]) AS keys(batch_id, input_key, held))
SELECT state AS "state!", tier AS "tier!", class AS "class!", prioritized AS "prioritized!",
       n AS "count!", batch_id AS "batch_id?", input_key AS "input_key?" FROM (
    SELECT counts.*, NULL::uuid AS batch_id, NULL::text AS input_key FROM (
        {counts}
        UNION ALL
        SELECT 'claimable', c.tier, c.class, false, count(DISTINCT (c.input_key, c.spec_sha256))
        FROM actions c WHERE c.state = 'ready' AND c.class = 'build'
        AND (c.batch_id, c.input_key) NOT IN (SELECT batch_id, input_key FROM tracked WHERE held)
        AND (c.input_key, c.spec_sha256) NOT IN {leased_specs} GROUP BY c.tier, c.class
    ) counts
    UNION ALL SELECT 'tracked', a.tier, 'build', false, tracked.held::int, tracked.batch_id, tracked.input_key
    FROM tracked CROSS JOIN LATERAL (
        SELECT a.tier FROM actions a WHERE a.batch_id = tracked.batch_id
        AND a.input_key = tracked.input_key AND a.state = 'ready' OFFSET 0
    ) a
) queue
