SELECT result.checks AS "checks!", result.shape_checks AS "shape_checks!", result.satisfied_by_peer AS "satisfied_by_peer!" FROM (
SELECT count(*) AS checks, count(*) FILTER (WHERE batches.check_mark = 'shape') AS shape_checks, count(*) FILTER (WHERE (EXISTS (SELECT action_events.id
FROM action_events
WHERE action_events.batch_id = batches.id AND action_events.kind = 'finished_by_peer' AND action_events.at <= $2::timestamptz)) AND NOT (EXISTS (SELECT attempts.attempt_token
FROM attempts
WHERE attempts.batch_id = batches.id AND attempts.leased_at <= $2::timestamptz))) AS satisfied_by_peer
FROM batches
WHERE batches.check_mark IS NOT NULL AND batches.created_at >= $1::timestamptz AND batches.created_at <= $2::timestamptz
) result
