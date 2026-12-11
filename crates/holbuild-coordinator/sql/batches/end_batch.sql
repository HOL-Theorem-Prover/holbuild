UPDATE batches SET state = $2, failure = $3, ended_at = statement_timestamp() WHERE id = $1
