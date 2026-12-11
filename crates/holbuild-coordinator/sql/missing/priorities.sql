UPDATE actions a SET critical_depth = v.depth, descendant_count = v.descendants
FROM unnest($2::text[], $3::integer[], $4::integer[]) v(key, depth, descendants)
WHERE a.batch_id = $1 AND a.input_key = v.key AND a.input_key = ANY($2)
