SELECT a.input_key, a.spec_sha256, a.theory, a.tier, a.attempts, a.interruptions, a.last_failure,
       a.class AS action_class, a.ahead, b.profile, b.ahead_cap IS NOT NULL AS "ahead_batch!",
       b.max_heap_mb, b.checkout, b.fail_fast,
       record.host, record.kind, record.tiers
FROM actions a JOIN batches b ON b.id = a.batch_id
LEFT JOIN attempts record ON record.attempt_token = $3
WHERE a.batch_id = $1 AND a.input_key = $2
