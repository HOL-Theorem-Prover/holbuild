UPDATE actions SET log_sha256 = CASE WHEN $3::bool THEN COALESCE($4, log_sha256) ELSE $4 END,
    last_failure = $5, failure_detail = $6, timings = $7, finished_at = now(), display_log = $8
WHERE batch_id = $1 AND input_key = $2
