SELECT result.locality_key AS "locality_key!",
    result.batch_id AS "batch_id!",
    result.action_key AS "action_key!",
    result.at AS "at!",
    result.source AS "source!",
    result.attempt_token AS "attempt_token"
FROM (
WITH replay_keys AS
(SELECT DISTINCT concat_ws(' ', theory, batches.checkout) AS locality_key
FROM batches JOIN actions ON batches.id = actions.batch_id
WHERE batches.created_at <= $2::timestamptz AND (batches.created_at >= $1::timestamptz OR batches.ended_at >= $1::timestamptz OR batches.ended_at IS NULL AND batches.state = 'running') AND actions.class = 'build')
 SELECT DISTINCT ON (anon_1.locality_key) anon_1.locality_key, anon_1.batch_id, anon_1.action_key, anon_1.at, anon_1.source, anon_1.attempt_token
FROM (SELECT attempts.locality_key AS locality_key, attempts.batch_id AS batch_id, attempts.action_key AS action_key, attempts.leased_at AS at, 'attempt' AS source, attempts.attempt_token AS attempt_token
FROM replay_keys JOIN attempts ON attempts.attempt_token = (SELECT attempts.attempt_token
FROM attempts
WHERE attempts.locality_key = replay_keys.locality_key AND attempts.leased_at < $1::timestamptz AND (SELECT batches.check_mark
FROM batches
WHERE batches.id = attempts.batch_id AND NOT (batches.created_at <= $2::timestamptz AND (batches.created_at >= $1::timestamptz OR batches.ended_at >= $1::timestamptz OR batches.ended_at IS NULL AND batches.state = 'running'))) IS NOT NULL ORDER BY attempts.leased_at DESC, attempts.attempt_token DESC
 LIMIT 1) UNION ALL SELECT anon_2.locality_key AS locality_key, anon_2.batch_id AS batch_id, anon_2.action_key AS action_key, anon_2.at AS at, 'peer' AS anon_3, NULL AS anon_4
FROM (SELECT concat_ws(' ', theory, batches.checkout) AS locality_key, action_events.batch_id AS batch_id, action_key, action_events.at AS at
FROM batches JOIN action_events ON action_events.batch_id = batches.id JOIN actions ON actions.batch_id = batches.id AND actions.input_key = action_key
WHERE batches.ended_at <= ($1::timestamptz + interval '120 seconds') AND batches.check_mark IS NOT NULL AND action_events.kind = 'finished_by_peer' AND action_events.at < $1::timestamptz AND NOT (EXISTS (SELECT attempts.attempt_token
FROM attempts
WHERE attempts.batch_id = batches.id)) AND NOT (batches.created_at <= $2::timestamptz AND (batches.created_at >= $1::timestamptz OR batches.ended_at >= $1::timestamptz OR batches.ended_at IS NULL AND batches.state = 'running'))) AS anon_2 JOIN replay_keys ON anon_2.locality_key = replay_keys.locality_key) AS anon_1 ORDER BY anon_1.locality_key, anon_1.at DESC, anon_1.batch_id
) result
ORDER BY result.locality_key
