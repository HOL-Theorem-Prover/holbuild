SELECT result.process_id::uuid AS "process_id!",
    result.started_at AS "started_at!",
    result.last_alive_at AS "last_alive_at!",
    result.stopped_cleanly AS "stopped_cleanly!"
FROM (
SELECT fleet_spans.worker AS process_id, fleet_spans.started_at, fleet_spans.ended_at AS last_alive_at, fleet_spans.state = 'stopped' AS stopped_cleanly
FROM fleet_spans
WHERE fleet_spans.kind = 'coordinator' AND fleet_spans.started_at <= $1::timestamptz ORDER BY fleet_spans.started_at, fleet_spans.worker
) result
ORDER BY result.started_at, result.process_id
