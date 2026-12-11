SELECT result.host, result.prior_saver, result.target, result.dispatch, result.ready_at, result.saver, result.attempt_token AS "attempt_token!", (result.finished AND result.covered) AS "recheck!", result.has_save AS "has_save!",
    CASE WHEN result.refused THEN 'refused' WHEN NOT result.ran THEN 'no_result'
         WHEN result.refused_before THEN 'ran_after_refusal' ELSE 'ran' END AS "result_kind!", result.leased_at AS "leased_at!" FROM (
WITH judged AS
(SELECT anon_2.batch_id AS batch_id, anon_2.attempt_token AS attempt_token, anon_2.host AS host, anon_2.locality_key AS locality_key, anon_2.leased_at AS leased_at, anon_2.finished AS finished, anon_2.prior_saver AS prior_saver, anon_2.target AS target, anon_2.dispatch AS dispatch, anon_2.ready_at AS ready_at, anon_2.ran AS ran, anon_2.refused AS refused
FROM batches JOIN LATERAL (SELECT attempts.batch_id AS batch_id, attempts.attempt_token AS attempt_token, attempts.host AS host, attempts.locality_key AS locality_key, attempts.leased_at AS leased_at, (attempts.ended_at <= $2::timestamptz OR coalesce(attempts.expired_at, (SELECT leases.expires_at
FROM leases
WHERE attempts.ended_at IS NULL AND leases.attempt_token = attempts.attempt_token AND leases.expires_at <= $2::timestamptz)) <= $2::timestamptz) IS true AS finished, attempts.prior_saver AS prior_saver, attempts.target AS target, dispatch, ready_at, ((attempts.outcome NOT IN ('give_back', 'declined', 'unheld', 'expired', 'revoked', 'ahead-abandoned', 'unavailable', 'memory_refused')) AND attempts.ended_at <= $2::timestamptz) IS true AS ran, (attempts.outcome = 'memory_refused' AND attempts.ended_at <= $2::timestamptz) IS true AS refused
FROM attempts
WHERE attempts.batch_id = batches.id AND attempts.leased_at <= $2::timestamptz ORDER BY ran DESC, attempts.leased_at DESC, attempts.attempt_token DESC
 LIMIT 1) AS anon_2 ON true
WHERE batches.check_mark IS NOT NULL AND batches.created_at >= $1::timestamptz AND batches.created_at <= $2::timestamptz)
 SELECT judged.attempt_token, judged.host, judged.prior_saver, judged.target, judged.dispatch, judged.ready_at, judged.leased_at, judged.finished, judged.ran, (EXISTS (SELECT attempts.attempt_token
FROM attempts
WHERE attempts.locality_key = judged.locality_key AND attempts.leased_at < judged.leased_at AND (SELECT batches.check_mark
FROM batches
WHERE batches.id = attempts.batch_id) IS NOT NULL AND attempts.batch_id != judged.batch_id AND attempts.leased_at >= judged.leased_at - make_interval(secs=>1800.0))) OR anon_1.peer_covered AS covered, saving.host AS saver, saving.attempt_token IS NOT NULL AS has_save, EXISTS (SELECT attempts.attempt_token
FROM attempts
WHERE attempts.batch_id = judged.batch_id AND attempts.leased_at < judged.leased_at AND attempts.outcome = 'memory_refused') AS refused_before, judged.refused
FROM judged JOIN (SELECT anon_3.attempt_token AS attempt_token, (max(anon_3.leased_at) FILTER (WHERE anon_3.attempt_token IS NULL) OVER (PARTITION BY anon_3.locality_key ORDER BY anon_3.leased_at, anon_3.attempt_token IS NULL ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) >= anon_3.leased_at - make_interval(secs=>1800.0)) IS true AS peer_covered
FROM (SELECT judged.attempt_token AS attempt_token, judged.locality_key AS locality_key, judged.leased_at AS leased_at
FROM judged UNION ALL SELECT NULL AS anon_4, anon_5.locality_key AS locality_key, anon_5.at AS at
FROM (SELECT concat_ws(' ', theory, batches.checkout) AS locality_key, action_events.batch_id AS batch_id, action_key, action_events.at AS at
FROM batches JOIN action_events ON action_events.batch_id = batches.id JOIN actions ON actions.batch_id = batches.id AND actions.input_key = action_key
WHERE batches.ended_at <= ($2::timestamptz + interval '120 seconds') AND batches.check_mark IS NOT NULL AND action_events.kind = 'finished_by_peer' AND action_events.at < $2::timestamptz AND NOT (EXISTS (SELECT attempts.attempt_token
FROM attempts
WHERE attempts.batch_id = batches.id)) AND batches.ended_at >= ($1::timestamptz + interval '-1800 seconds') AND action_events.at >= ($1::timestamptz + interval '-1800 seconds')) AS anon_5) AS anon_3) AS anon_1 ON anon_1.attempt_token = judged.attempt_token LEFT OUTER JOIN LATERAL (SELECT attempts.attempt_token AS attempt_token, attempts.host AS host
FROM attempts
WHERE attempts.locality_key = judged.locality_key AND attempts.saved AND attempts.ended_at < judged.leased_at ORDER BY attempts.ended_at DESC, attempts.attempt_token DESC
 LIMIT 1) AS saving ON true ORDER BY judged.leased_at
) result
ORDER BY result.leased_at
