{ahead_walk}, candidates AS MATERIALIZED (
    SELECT (
        SELECT c FROM actions c WHERE c.batch_id = (SELECT CAST($2 AS uuid)) AND c.input_key = k.input_key
    ) AS c
    FROM unnest(CAST($3 AS text[])) AS k(input_key)
)
SELECT a.input_key, a.spec_sha256, a.theory,
    a.input_key NOT IN (SELECT root FROM ancestors WHERE distance = 1 AND NOT outlined) AS outlined
FROM candidates JOIN actions a ON a.batch_id = (c).batch_id AND a.input_key = (c).input_key
WHERE (c).tier = $5 AND (c).state = 'waiting' AND (c).class = 'build' AND (c).ahead <> 'abandoned'
AND (c).remaining_deps > 0
AND (c).input_key NOT IN (
    SELECT root FROM ancestors
    WHERE state <> 'running' OR (generation = $4 AND remaining_deps > 0 AND NOT outlined)
)
AND ((c).input_key, (c).spec_sha256) NOT IN {leased_specs}
AND (c).input_key <> ALL(CAST($6 AS text[]))
AND NOT (
    CAST($7 AS boolean)
    AND (c).input_key IN (SELECT root FROM ancestors WHERE distance = 1 AND NOT outlined)
)
ORDER BY a.critical_depth DESC, a.descendant_count DESC,
    a.input_key NOT IN (SELECT root FROM ancestors WHERE distance = 1 AND NOT outlined) DESC, a.theory, a.input_key
LIMIT 1 FOR UPDATE OF a SKIP LOCKED
