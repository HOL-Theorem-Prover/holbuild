SELECT batch_id FROM actions WHERE batch_id = ANY(ARRAY(
    SELECT id FROM batches WHERE state = 'running' AND id <> $1
))
AND input_key = $2 AND spec_sha256 = $3 AND class = 'build' AND state IN ('waiting', 'ready')
