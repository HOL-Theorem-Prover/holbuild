SELECT l.attempt_token, l.batch_id
FROM leases l JOIN actions a ON a.batch_id = l.batch_id AND a.input_key = l.input_key
WHERE l.worker = $1 AND l.expires_at > now() AND l.attempt_token IS DISTINCT FROM $2::uuid
AND a.last_claimed_at < $3
