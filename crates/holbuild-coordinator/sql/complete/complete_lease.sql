DELETE FROM leases
WHERE attempt_token = $1 AND ($2 OR expires_at > now())
RETURNING input_key
