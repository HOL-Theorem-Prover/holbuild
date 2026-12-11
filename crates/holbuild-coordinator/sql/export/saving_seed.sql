SELECT result.attempt_token AS "attempt_token!",
    result.batch_id AS "batch_id!",
    result.action_key AS "action_key!",
    result.spec_sha256 AS "spec_sha256!",
    result.class AS "action_class!",
    result.leased_ahead AS "leased_ahead",
    result.locality_key AS "locality_key",
    result.host AS "host",
    result.worker AS "worker!",
    result.tiers AS "tiers!",
    result.kind AS "kind",
    result.rank AS "rank",
    result.ready_at AS "ready_at",
    result.leased_at AS "leased_at!",
    result.outlined_at AS "outlined_at",
    result.expired_at AS "expired_at",
    result.ended_at AS "ended_at",
    result.outcome AS "outcome",
    result.left_state AS "left_state",
    result.counted AS "counted",
    result.saved AS "saved",
    result.resume_kind AS "resume_kind",
    result.published_at AS "published_at",
    result.published_ok AS "published_ok",
    result.target AS "target",
    result.prior_saver AS "prior_saver",
    result.dispatch AS "dispatch",
    result.claim_read_at AS "claim_read_at",
    result.claim_mem_available AS "claim_mem_available",
    result.start_read_at AS "start_read_at",
    result.start_mem_available AS "start_mem_available",
    result.host_workers AS "host_workers",
    result.host_children AS "host_children",
    result.host_checks AS "host_checks",
    result.room_refused AS "room_refused"
FROM (
SELECT attempts.attempt_token, attempts.batch_id, attempts.action_key, attempts.spec_sha256, attempts.class, attempts.ended_at, attempts.leased_at, attempts.outlined_at, attempts.locality_key, attempts.saved, attempts.host, attempts.published_at, attempts.claim_read_at, attempts.claim_mem_available, attempts.start_read_at, attempts.start_mem_available, attempts.leased_ahead, attempts.worker, attempts.tiers, attempts.kind, attempts.rank, attempts.ready_at, attempts.expired_at, attempts.outcome, attempts.left_state, attempts.counted, attempts.resume_kind, attempts.published_ok, attempts.target, attempts.prior_saver, attempts.dispatch, attempts.host_workers, attempts.host_children, attempts.host_checks, attempts.room_refused, 'saving_seed' AS type
FROM (SELECT DISTINCT concat_ws(' ', theory, batches.checkout) AS locality_key
FROM batches JOIN actions ON batches.id = actions.batch_id
WHERE batches.created_at <= $2::timestamptz AND (batches.created_at >= $1::timestamptz OR batches.ended_at >= $1::timestamptz OR batches.ended_at IS NULL AND batches.state = 'running') AND actions.class = 'build') AS anon_1 JOIN attempts ON attempts.attempt_token = (SELECT attempts.attempt_token
FROM attempts
WHERE attempts.locality_key = anon_1.locality_key AND attempts.saved AND attempts.ended_at < $1::timestamptz ORDER BY attempts.ended_at DESC, attempts.attempt_token DESC
 LIMIT 1) ORDER BY anon_1.locality_key
) result
ORDER BY result.locality_key
