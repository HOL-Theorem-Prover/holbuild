(SELECT l.input_key, (SELECT la.spec_sha256 FROM actions la WHERE la.batch_id = l.batch_id AND la.input_key = l.input_key) FROM leases l WHERE l.expires_at > now())
