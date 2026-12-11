{ahead_walk}
SELECT input_key AS "input_key!", spec_sha256 AS "spec_sha256!" FROM ancestors
GROUP BY input_key, spec_sha256 ORDER BY max(distance) DESC, input_key
