WITH revoked AS MATERIALIZED (
    SELECT attempt_token, expires_at FROM leases WHERE batch_id = $1 FOR UPDATE
), expired AS (
    UPDATE leases SET expires_at = statement_timestamp()
    WHERE attempt_token IN (SELECT attempt_token FROM revoked) AND expires_at > statement_timestamp()
), ended AS (
    UPDATE attempts a SET ended_at = statement_timestamp(), outcome = 'revoked', left_state = 'cancelled',
        counted = 'attempt', expired_at = CASE WHEN r.expires_at <= statement_timestamp() THEN r.expires_at END
    FROM revoked r WHERE a.attempt_token = r.attempt_token AND a.ended_at IS NULL
    RETURNING a.action_key, a.spec_sha256, a.batch_id, a.class, a.ended_at, a.expired_at
)
INSERT INTO build_releases (input_key, spec_sha256, batch_id, released_at)
SELECT action_key, spec_sha256, batch_id, COALESCE(expired_at, ended_at) FROM ended WHERE class = 'build'
ON CONFLICT (input_key, spec_sha256, batch_id) DO UPDATE SET released_at = excluded.released_at
