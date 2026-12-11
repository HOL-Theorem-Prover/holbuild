UPDATE actions SET state = 'done', log_sha256 = u.log, last_failure = NULL, failure_detail = NULL
FROM unnest(CAST($2 AS text[]), CAST($3 AS text[])) AS u(input_key, log)
WHERE actions.batch_id = $1 AND actions.input_key = u.input_key AND actions.state IN ('waiting', 'ready')
RETURNING actions.input_key
