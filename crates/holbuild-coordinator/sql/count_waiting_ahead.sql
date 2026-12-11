WITH outlined AS MATERIALIZED ({outlined_leases})
SELECT count(*) AS "waiting!" FROM actions w WHERE w.batch_id = $2 AND {waiting_ahead}
