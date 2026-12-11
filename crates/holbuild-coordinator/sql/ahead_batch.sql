SELECT ahead_cap FROM batches WHERE id = $1 AND state = 'running' AND ahead_cap IS NOT NULL
FOR NO KEY UPDATE
