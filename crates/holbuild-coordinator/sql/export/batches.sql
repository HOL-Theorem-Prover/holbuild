SELECT b.id, b.created_at, b.ended_at, b.state, b.profile, b.priority, b.max_heap_mb,
    b.fail_fast, b.ahead_cap, b.checkout, b.check_mark, kind.action_class,
    (kind.action_class IS NULL OR EXISTS (
        SELECT 1 FROM action_events WHERE batch_id = b.id AND kind = 'batch_submitted'
    )) AS "recorded_from_submission!"
FROM batches b
LEFT JOIN LATERAL (SELECT class AS action_class FROM actions WHERE batch_id = b.id LIMIT 1) kind ON true
WHERE b.created_at <= $2 AND (b.created_at >= $1 OR b.ended_at >= $1 OR (b.ended_at IS NULL AND b.state = 'running'))
AND ($3::timestamptz IS NULL OR (b.created_at, b.id) > ($3, $4::uuid))
ORDER BY b.created_at, b.id LIMIT 512
