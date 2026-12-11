UPDATE attempts SET published_at = statement_timestamp(), published_ok = $2
WHERE attempt_token = $1 AND published_at IS NULL
