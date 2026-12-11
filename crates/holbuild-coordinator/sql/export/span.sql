SELECT result.host AS "host!",
    result.worker AS "worker",
    result.tiers AS "tiers",
    result.kind AS "kind!",
    result.rank AS "rank",
    result.state AS "state!",
    result.started_at AS "started_at!",
    result.ended_at AS "ended_at",
    result.process_id::uuid AS "process_id!"
FROM (
SELECT fleet_spans.host, fleet_spans.worker, tiers, split_part(fleet_spans.kind, '@', 1) AS kind, rank, fleet_spans.state, fleet_spans.started_at, fleet_spans.ended_at, split_part(fleet_spans.kind, '@', 2) AS process_id
FROM fleet_spans
WHERE (fleet_spans.kind LIKE '%%' || '@' || '%%') AND (fleet_spans.kind NOT LIKE 'gap@' || '%%') AND fleet_spans.started_at <= $2::timestamptz AND (fleet_spans.ended_at IS NULL OR fleet_spans.ended_at >= $1::timestamptz) ORDER BY fleet_spans.started_at, fleet_spans.host, fleet_spans.worker
) result
ORDER BY result.started_at, result.host, result.worker
