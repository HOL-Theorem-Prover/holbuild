UPDATE actions SET last_failure = 'deadline', failure_detail = $2
WHERE batch_id = $1 AND state = 'running'
