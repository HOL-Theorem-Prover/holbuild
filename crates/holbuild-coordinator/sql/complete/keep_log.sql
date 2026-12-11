UPDATE actions SET log_sha256 = COALESCE($3, log_sha256)
WHERE batch_id = $1 AND input_key = $2
