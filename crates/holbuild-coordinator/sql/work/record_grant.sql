WITH new_lease AS (
    INSERT INTO leases (attempt_token, batch_id, input_key, worker, expires_at)
    VALUES ($1, $2, $3, $6, now() + $7::int * interval '1 second')
)
INSERT INTO attempts (attempt_token, batch_id, action_key, class, spec_sha256, worker, leased_at, ready_at,
                      tiers, kind, rank, host, claim_read_at, claim_mem_available, leased_ahead,
                      locality_key, target, prior_saver, dispatch, host_workers, host_children, host_checks, room_refused)
SELECT $1, $2, $3, $4, $5, $6, clock_timestamp(), $8, tiers, kind, rank, host,
       CASE WHEN available IS NOT NULL THEN observed_at END, available, ahead,
       locality, target, saver, dispatch, workers, children, checks, refused
FROM jsonb_to_record($9) AS report (
    tiers text[], kind text, rank integer, host text, available bigint,
    observed_at timestamptz, ahead boolean, locality text, target text, saver text,
    dispatch text, workers integer, children integer, checks integer, refused boolean
)
