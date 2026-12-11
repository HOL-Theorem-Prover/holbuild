UPDATE fleet_spans SET ended_at = $3, state = CASE WHEN $4::bool THEN 'stopped' ELSE 'running' END
WHERE worker = $1 AND started_at = $2 AND kind = 'coordinator'
