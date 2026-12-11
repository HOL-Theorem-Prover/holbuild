UPDATE actions SET ahead = CASE WHEN $5 THEN 'abandoned' WHEN ahead = 'ahead' THEN 'no' ELSE ahead END,
    attempts = attempts - CASE WHEN $3::bool THEN 1 ELSE 0 END,
    interruptions = interruptions + CASE WHEN $4::bool THEN 1 ELSE 0 END
WHERE batch_id = $1 AND input_key = $2
