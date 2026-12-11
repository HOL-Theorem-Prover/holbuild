SELECT DISTINCT ON (host) host, rank AS "host_workers!", started_at
FROM fleet_spans
WHERE started_at >= $1 AND kind = 'check-host'
ORDER BY host, started_at DESC
