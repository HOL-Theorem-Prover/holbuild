INSERT INTO fleet_spans (host, worker, kind, rank, state, started_at, ended_at)
VALUES ('coordinator', $1::text, 'coordinator', 0, 'running', $2, $2)
