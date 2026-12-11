WITH RECURSIVE ahead_running AS MATERIALIZED (
    SELECT a.batch_id, a.input_key, ARRAY(
        SELECT e.parent_key FROM edges e WHERE e.batch_id = a.batch_id AND e.input_key = a.input_key
    ) AS parents
    FROM actions a WHERE a.batch_id = $1 AND a.state = 'running' AND a.ahead = 'ahead'
), revoked(input_key) AS (
    SELECT c.input_key FROM ahead_running c WHERE EXISTS (
        WITH RECURSIVE up(input_key) AS (
            SELECT parent_key FROM unnest(c.parents) AS parent_key
            UNION
            SELECT e.parent_key FROM up u
            CROSS JOIN LATERAL unnest(ARRAY(
                SELECT e.parent_key FROM edges e WHERE e.batch_id = c.batch_id AND e.input_key = u.input_key
            )) AS e(parent_key)
            WHERE (
                SELECT p.ahead FROM actions p WHERE p.batch_id = c.batch_id AND p.input_key = u.input_key
            ) = 'ahead'
        )
        SELECT 1 FROM up WHERE input_key = ANY(CAST($2 AS text[]))
    )
    UNION
    SELECT c.input_key FROM revoked r CROSS JOIN ahead_running c WHERE r.input_key = ANY(c.parents)
), unleased AS (
    UPDATE actions SET state = 'waiting', ahead = 'no', attempts = attempts - 1, ready_at = NULL
    WHERE batch_id = $1 AND input_key = ANY(ARRAY(SELECT input_key FROM revoked)) RETURNING input_key, spec_sha256, class AS action_class
), ended AS (
    DELETE FROM leases WHERE batch_id = $1 AND input_key = ANY(ARRAY(SELECT input_key FROM unleased))
    RETURNING input_key, attempt_token,
        CASE WHEN expires_at <= statement_timestamp() THEN expires_at END AS expired_at
)
SELECT unleased.*, ended.attempt_token, ended.expired_at FROM unleased LEFT JOIN ended USING (input_key)
