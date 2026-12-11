SELECT a.* FROM unnest(CAST($1 AS text[])) k (input_key) CROSS JOIN LATERAL (
    SELECT {action_columns}
    FROM actions
    WHERE batch_id = (SELECT CAST($2 AS uuid)) AND input_key = k.input_key
    OFFSET 0
) a
ORDER BY a.theory, a.input_key
