UPDATE leases SET expires_at = statement_timestamp() + $2::int * interval '1 second'
WHERE attempt_token = $1 AND expires_at > statement_timestamp()
RETURNING worker
