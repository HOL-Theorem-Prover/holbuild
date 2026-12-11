UPDATE attempts SET outlined_at = COALESCE(outlined_at, statement_timestamp())
WHERE attempt_token = $1 AND EXISTS (
    SELECT 1 FROM leases WHERE attempt_token = $1 AND expires_at > now()
)
RETURNING attempt_token
