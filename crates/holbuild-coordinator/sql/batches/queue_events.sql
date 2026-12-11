INSERT INTO action_events (batch_id, action_key, at, kind, left_state)
SELECT $1, action_key, statement_timestamp(), $2, $3 FROM unnest($4::text[]) AS e(action_key)
