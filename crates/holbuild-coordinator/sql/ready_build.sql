SELECT EXISTS (
    SELECT 1 FROM actions WHERE state = 'ready' AND class = 'build'
    AND tier = ANY(CAST($1 AS text[]))
    AND (input_key, spec_sha256) NOT IN {leased_specs}
    FOR UPDATE SKIP LOCKED
) AS "present!"
