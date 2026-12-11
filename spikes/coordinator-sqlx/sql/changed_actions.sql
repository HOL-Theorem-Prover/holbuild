SELECT {action_columns}
FROM actions
WHERE batch_id = $1 AND changed_xid >= CAST(CAST($2 AS text) AS xid8)
ORDER BY theory, input_key
