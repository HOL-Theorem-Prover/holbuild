SELECT at, workers FROM burst_demand
WHERE at >= $1::timestamptz - make_interval(secs => $2) ORDER BY at
