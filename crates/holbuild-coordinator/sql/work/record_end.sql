WITH ended AS (
    UPDATE attempts SET outcome = $2, counted = $3, left_state = $4, ended_at = clock_timestamp(),
        expired_at = $5, saved = $6, resume_kind = $7, start_read_at = $8, start_mem_available = $9
    WHERE attempt_token = $1 AND ended_at IS NULL
    RETURNING action_key, spec_sha256, batch_id, class, ended_at
)
INSERT INTO build_releases (input_key, spec_sha256, batch_id, released_at)
SELECT action_key, spec_sha256, batch_id, COALESCE($5, ended_at) FROM ended WHERE class = 'build' AND $10::bool
ON CONFLICT (input_key, spec_sha256, batch_id) DO UPDATE SET released_at = excluded.released_at
