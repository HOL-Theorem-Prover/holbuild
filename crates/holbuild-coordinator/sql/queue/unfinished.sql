SELECT a.state, a.tier, a.class, b.priority > 0 AS prioritized, count(*) AS n FROM actions a
JOIN batches b ON b.id = a.batch_id
WHERE a.state IN ('waiting', 'ready', 'running')
GROUP BY a.state, a.tier, a.class, b.priority > 0
UNION ALL
SELECT 'ahead', w.tier, w.class, b.priority > 0, count(*) FROM actions w
JOIN batches b ON b.id = w.batch_id
WHERE {waiting_ahead}
GROUP BY w.tier, w.class, b.priority > 0
