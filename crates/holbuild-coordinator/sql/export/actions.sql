SELECT batch_id, input_key, ac_key, spec_sha256, theory, class AS action_class, tier,
    critical_depth, descendant_count, state, ready_at
FROM actions WHERE batch_id = ANY($1::uuid[]) ORDER BY batch_id, input_key
