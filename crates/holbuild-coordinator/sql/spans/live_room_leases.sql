SELECT l.attempt_token, l.worker, a.host, a.kind, l.expires_at, a.host_workers, a.tiers AS "tiers?"
FROM leases l LEFT JOIN attempts a USING (attempt_token)
WHERE l.expires_at > now() AND (a.host IS NOT NULL OR a.attempt_token IS NULL)
