SELECT 1 AS locked FROM unnest(ARRAY[CAST($2 AS text)] || ARRAY(
    SELECT input_key FROM edges WHERE batch_id = $1 AND parent_key = $2
)) AS k(input_key)
JOIN actions a ON a.batch_id = (SELECT CAST($1 AS uuid)) AND a.input_key = k.input_key
ORDER BY a.input_key FOR UPDATE OF a
