SELECT input_key, held_by, held_since FROM (
    SELECT l.input_key, l.batch_id AS held_by, (
        SELECT h.last_claimed_at FROM actions h WHERE h.batch_id = l.batch_id AND h.input_key = l.input_key
    ) AS held_since, (
        SELECT a.state = 'ready' AND a.class = 'build' AND a.spec_sha256 = (
            SELECT h.spec_sha256 FROM actions h WHERE h.batch_id = l.batch_id AND h.input_key = l.input_key
        )
        FROM actions a WHERE a.batch_id = (SELECT CAST($1 AS uuid)) AND a.input_key = l.input_key
    ) AS held
    FROM leases l
    WHERE l.expires_at > now() AND l.batch_id <> (SELECT CAST($1 AS uuid))
) live
WHERE held
ORDER BY input_key, held_since, held_by
