SELECT result.host_workers, result.grants AS "grants!", result.refused AS "refused!" FROM (
SELECT attempts.host_workers, count(*) AS grants, count(*) FILTER (WHERE room_refused) AS refused
FROM attempts
WHERE attempts.leased_at BETWEEN $1::timestamptz AND $2::timestamptz AND attempts.kind = 'ordinary' AND attempts.host IS NOT NULL GROUP BY attempts.host_workers ORDER BY attempts.host_workers
) result
ORDER BY result.host_workers
