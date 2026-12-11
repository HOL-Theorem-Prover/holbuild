SELECT id, batch_id, action_key, at, kind, left_state, parent_key, attempt_token
FROM action_events WHERE batch_id = ANY($1::uuid[]) ORDER BY batch_id, id
