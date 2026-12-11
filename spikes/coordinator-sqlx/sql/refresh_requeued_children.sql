{refresh_children}
RETURNING c.input_key, c.state, (
    SELECT old.state FROM actions old WHERE old.batch_id = c.batch_id AND old.input_key = c.input_key
) AS old_state
