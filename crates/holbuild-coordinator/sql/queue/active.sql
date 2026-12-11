SELECT state, tier, class, false AS prioritized, count(*) AS n FROM actions
WHERE state IN ('ready', 'running') GROUP BY state, tier, class
UNION ALL
SELECT 'ahead', w.tier, w.class, false, count(*) FROM actions w
WHERE {waiting_ahead}
GROUP BY w.tier, w.class
