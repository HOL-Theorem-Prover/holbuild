UPDATE actions SET
    failure_detail = CASE WHEN NOT $3 AND last_failure = 'lease expired' AND failure_detail IS NOT NULL
        THEN failure_detail || ', ' || $4 ELSE $4 END,
    last_failure = $5
WHERE batch_id = $1 AND input_key = $2 RETURNING failure_detail AS "detail!"
