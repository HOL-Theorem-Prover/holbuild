SELECT result.process_id::uuid AS "process_id!",
    result.attempt_token::uuid AS "attempt_token!",
    result.at AS "at!",
    result.reason AS "reason!"
FROM (
SELECT split_part(fleet_spans.kind, '@', 2) AS process_id, fleet_spans.worker AS attempt_token, fleet_spans.started_at AS at, fleet_spans.state AS reason
FROM fleet_spans
WHERE (fleet_spans.kind LIKE 'gap@' || '%%') AND fleet_spans.started_at <= $1::timestamptz ORDER BY fleet_spans.started_at, fleet_spans.worker
) result
ORDER BY result.at, result.attempt_token
