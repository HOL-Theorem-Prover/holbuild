INSERT INTO fleet_spans (host, worker, kind, state, started_at, ended_at)
SELECT host, attempt_token::text, 'revoked-result', $3, $2, $2
FROM attempts
WHERE attempt_token = $1 AND host IS NOT NULL AND outcome = 'revoked'
  AND expired_at IS NULL AND ended_at > $2::timestamptz - make_interval(secs => $4)
