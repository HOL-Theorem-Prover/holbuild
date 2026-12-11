INSERT INTO edges (batch_id, input_key, parent_key)
SELECT $1, input_key, parent_key FROM unnest($2::text[], $3::text[]) AS e(input_key, parent_key)
