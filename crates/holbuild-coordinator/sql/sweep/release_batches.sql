SELECT b.id FROM batches b WHERE b.state = 'running' AND b.failure IS NULL
AND EXISTS (SELECT 1 FROM actions a WHERE a.batch_id = b.id AND a.state = 'waiting' AND a.remaining_deps = 0)
