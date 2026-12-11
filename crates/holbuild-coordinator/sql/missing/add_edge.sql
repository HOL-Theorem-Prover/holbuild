INSERT INTO edges (batch_id, input_key, parent_key) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING
