WITH recent_batches AS (
    SELECT id FROM batches WHERE state = 'running'
    UNION ALL
    SELECT id FROM batches WHERE ended_at >= $1::timestamptz - make_interval(secs => $2) AND state <> 'running'
), receipts AS (
    SELECT worker, max(started_at) FILTER (WHERE state = 'received') AS received_at,
           bool_or(state = 'returned') AS returned
    FROM fleet_spans
    WHERE kind = 'revoked-result' AND started_at >= $1
    GROUP BY worker
)
SELECT DISTINCT ON (a.host, a.worker)
    a.attempt_token, a.worker, a.host AS "host!", a.kind, a.outcome, a.ended_at, a.expired_at,
    a.leased_at, a.host_workers, receipts.received_at AS "received_at?",
    coalesce(receipts.returned, false) AS "returned!"
FROM recent_batches
JOIN LATERAL (
    SELECT attempts.attempt_token, attempts.host, attempts.worker, attempts.kind, attempts.outcome,
           attempts.ended_at, attempts.expired_at, attempts.leased_at, attempts.host_workers
    FROM attempts
    WHERE attempts.batch_id = recent_batches.id AND attempts.host IS NOT NULL
      AND (attempts.ended_at >= $1::timestamptz - make_interval(secs => $2) OR attempts.leased_at >= $1)
    OFFSET 0
) a ON true
LEFT JOIN receipts ON a.attempt_token::text = receipts.worker
ORDER BY a.host, a.worker, a.leased_at DESC, a.attempt_token DESC
