DELETE FROM leases WHERE batch_id = $1 AND input_key = ANY($2::text[])
RETURNING attempt_token, CASE WHEN expires_at <= statement_timestamp() THEN expires_at END AS expired_at
