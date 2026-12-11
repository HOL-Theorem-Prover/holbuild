SELECT id FROM batches WHERE state = 'running' AND created_at < now() - make_interval(secs => $1)
