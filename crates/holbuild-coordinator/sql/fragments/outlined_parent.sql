(SELECT coalesce(bool_or(l.attempt_token = ANY(CAST($1 AS uuid[]))), false) FROM leases l
 WHERE l.batch_id = {batch} AND l.input_key = e.parent_key AND l.expires_at > now())
