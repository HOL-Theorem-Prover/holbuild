INSERT INTO fleet_spans (host, worker, tiers, kind, rank, state, started_at, ended_at)
SELECT host, worker, tiers, kind, rank, state, started_at, ended_at
FROM jsonb_to_recordset($1) AS spans (
    host text, worker text, tiers text[], kind text, rank integer, state text,
    started_at timestamptz, ended_at timestamptz
)
