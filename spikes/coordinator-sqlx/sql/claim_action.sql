SELECT locked_action.input_key, locked_action.spec_sha256, locked_action.theory, locked_action.critical_depth, locked_action.batch_id, locked_action.action_class, locked_action.ready_at, locked_action.last_claimed_at, locked_action.check_mark, locked_action.checkout, locked_action.ready_s, CASE WHEN (locked_action.action_class = 'build') THEN {claimable_time} ELSE locked_action.ready_at END AS claimable_at
FROM (
SELECT input_key, spec_sha256, theory, critical_depth, batch_id, class AS action_class, ready_at, last_claimed_at,
(SELECT check_mark FROM batches WHERE id = actions.batch_id) AS check_mark,
(SELECT checkout FROM batches WHERE id = actions.batch_id) AS checkout,
CASE WHEN class = 'build' AND critical_depth > 0 AND last_claimed_at IS NULL THEN (
    SELECT CAST(extract(epoch FROM now() - CASE
        WHEN count(*) = 0 THEN (SELECT created_at FROM batches WHERE id = actions.batch_id)
        WHEN count(p.finished_at) = count(*) THEN max(p.finished_at)
    END) AS double precision)
    FROM edges e JOIN actions p ON p.batch_id = e.batch_id AND p.input_key = e.parent_key
    WHERE e.batch_id = actions.batch_id AND e.input_key = actions.input_key
) END AS ready_s
FROM actions
WHERE batch_id = $1 AND state = 'ready' AND class = $2 AND tier = $3
AND (class = 'run' OR (input_key, spec_sha256) NOT IN {leased_specs})
AND input_key <> ALL(CAST($4 AS text[]))
ORDER BY critical_depth DESC, descendant_count DESC, theory, input_key
LIMIT 1 FOR UPDATE SKIP LOCKED
) AS locked_action
