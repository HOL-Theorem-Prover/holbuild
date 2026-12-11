SELECT EXISTS (
    SELECT 1 FROM leases l WHERE l.input_key = $1 AND l.expires_at > now()
    AND (SELECT a.spec_sha256 FROM actions a WHERE a.batch_id = l.batch_id AND a.input_key = l.input_key) = $2
) AS "leased!"
