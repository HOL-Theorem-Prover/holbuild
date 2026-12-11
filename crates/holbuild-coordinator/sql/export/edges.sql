SELECT batch_id, input_key, parent_key FROM edges WHERE batch_id = ANY($1::uuid[])
ORDER BY batch_id, input_key, parent_key
