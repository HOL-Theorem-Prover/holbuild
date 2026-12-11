UPDATE batches SET failure = $2 WHERE id = $1 AND failure IS NULL
RETURNING id
