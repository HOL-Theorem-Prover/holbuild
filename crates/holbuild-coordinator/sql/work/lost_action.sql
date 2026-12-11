SELECT a.input_key, a.theory, a.state, a.remaining_deps, a.attempts, a.interruptions,
       a.class AS action_class, a.ahead, b.fail_fast, b.ahead_cap IS NOT NULL AS "ahead_batch!"
FROM actions a JOIN batches b ON b.id = a.batch_id
WHERE a.batch_id = $1 AND a.input_key = $2 FOR UPDATE OF a
