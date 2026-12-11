SELECT attempt_token, batch_id, action_key, spec_sha256, class AS action_class, leased_ahead, locality_key,
    host, worker, tiers, kind, rank, ready_at, leased_at, outlined_at,
    coalesce(expired_at, (
        SELECT expires_at FROM leases WHERE attempts.ended_at IS NULL
        AND leases.attempt_token = attempts.attempt_token AND leases.expires_at <= $2
    )) AS expired_at,
    ended_at, outcome, left_state, counted, saved, resume_kind, published_at, published_ok, target,
    prior_saver, dispatch, claim_read_at, claim_mem_available, start_read_at, start_mem_available,
    host_workers, host_children, host_checks, room_refused
FROM attempts WHERE batch_id = ANY($1::uuid[]) ORDER BY batch_id, leased_at, attempt_token
