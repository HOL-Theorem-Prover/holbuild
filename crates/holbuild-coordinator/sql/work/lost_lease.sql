DELETE FROM leases WHERE attempt_token = $1 AND ((expires_at <= now()) = $2::bool)
RETURNING input_key, worker, expires_at
