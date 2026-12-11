SELECT l.attempt_token, l.batch_id FROM leases l
WHERE l.expires_at <= now() AND l.expires_at <= now() - CASE WHEN (
    SELECT b.state = 'running' AND b.failure IS NULL FROM batches b WHERE b.id = l.batch_id
) THEN interval '0' ELSE make_interval(secs => $1::integer) END
