SELECT result.read_at, result.available, result.attempt_token AS "attempt_token!", result.prior_saver AS "prior_saver!", result.leased_at AS "leased_at!", result.workers AS "workers!" FROM (
SELECT replay_grants.attempt_token, replay_grants.prior_saver, replay_grants.leased_at, anon_1.read_at, anon_1.available, coalesce((SELECT attempts.host_workers
FROM attempts
WHERE attempts.host = replay_grants.prior_saver AND attempts.leased_at <= replay_grants.leased_at AND attempts.host_workers IS NOT NULL ORDER BY attempts.leased_at DESC
 LIMIT 1), 0) AS workers
FROM (SELECT anon_2.attempt_token AS attempt_token, anon_2.prior_saver AS prior_saver, anon_2.leased_at AS leased_at
FROM (SELECT attempts.prior_saver AS prior_saver, min(attempts.leased_at) AS first_grant
FROM attempts
WHERE attempts.leased_at BETWEEN $1::timestamptz AND $2::timestamptz AND attempts.prior_saver IS NOT NULL AND (SELECT batches.check_mark
FROM batches
WHERE batches.id = attempts.batch_id) IS NOT NULL GROUP BY attempts.prior_saver) AS savers JOIN LATERAL (SELECT attempts.attempt_token AS attempt_token, attempts.prior_saver AS prior_saver, attempts.leased_at AS leased_at
FROM attempts
WHERE attempts.prior_saver = savers.prior_saver AND attempts.leased_at BETWEEN (SELECT attempts.leased_at
FROM attempts
WHERE attempts.prior_saver = savers.prior_saver AND attempts.leased_at <= savers.first_grant AND (SELECT batches.check_mark
FROM batches
WHERE batches.id = attempts.batch_id) IS NOT NULL AND NOT (EXISTS (SELECT previous_grant.leased_at
FROM attempts AS previous_grant
WHERE previous_grant.prior_saver = savers.prior_saver AND previous_grant.leased_at > attempts.leased_at - make_interval(secs=>30.0) AND previous_grant.leased_at < attempts.leased_at AND (SELECT batches.check_mark
FROM batches
WHERE batches.id = previous_grant.batch_id) IS NOT NULL)) ORDER BY attempts.leased_at DESC
 LIMIT 1) AND $2::timestamptz AND (SELECT batches.check_mark
FROM batches
WHERE batches.id = attempts.batch_id) IS NOT NULL
 LIMIT ALL OFFSET 0) AS anon_2 ON true) AS replay_grants LEFT OUTER JOIN LATERAL (SELECT anon_3.read_at AS read_at, anon_3.available AS available
FROM ((SELECT attempts.claim_read_at AS read_at, attempts.claim_mem_available AS available
FROM attempts
WHERE attempts.host = replay_grants.prior_saver AND attempts.claim_read_at BETWEEN replay_grants.leased_at - make_interval(secs=>30.0) AND replay_grants.leased_at AND attempts.claim_mem_available IS NOT NULL ORDER BY attempts.claim_read_at DESC
 LIMIT 1) UNION ALL (SELECT attempts.start_read_at AS read_at, attempts.start_mem_available AS available
FROM attempts
WHERE attempts.host = replay_grants.prior_saver AND attempts.start_read_at BETWEEN replay_grants.leased_at - make_interval(secs=>30.0) AND replay_grants.leased_at AND attempts.start_mem_available IS NOT NULL ORDER BY attempts.start_read_at DESC
 LIMIT 1)) AS anon_3 ORDER BY anon_3.read_at DESC
 LIMIT 1) AS anon_1 ON true ORDER BY replay_grants.leased_at, replay_grants.attempt_token
) result
ORDER BY result.leased_at
