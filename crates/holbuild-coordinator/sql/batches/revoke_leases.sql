UPDATE leases SET expires_at = statement_timestamp()
WHERE batch_id = $1 AND expires_at > statement_timestamp()
