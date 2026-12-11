SELECT batch_id, input_key FROM leases WHERE attempt_token = ANY(CAST($1 AS uuid[])) AND expires_at > now()
