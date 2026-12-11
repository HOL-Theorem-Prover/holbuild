{ahead_walk}
SELECT input_key, spec_sha256, max(distance) AS distance, max(generation) AS generation FROM ancestors
GROUP BY input_key, spec_sha256 ORDER BY max(distance) DESC, input_key
