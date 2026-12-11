DELETE FROM batches WHERE id IN (SELECT id FROM batches WHERE state <> 'running'
AND created_at < now() - make_interval(hours => $1) LIMIT 100)
