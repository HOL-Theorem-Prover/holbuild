SELECT EXISTS (SELECT 1 FROM leases WHERE batch_id = $1) AS "leases!"
