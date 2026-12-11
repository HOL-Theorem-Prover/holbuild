UPDATE fleet_spans f SET ended_at = spans.ended_at FROM jsonb_to_recordset($1) AS spans (
    host text, worker text, kind text, state text, started_at timestamptz, ended_at timestamptz
)
WHERE f.host = spans.host AND f.worker IS NOT DISTINCT FROM spans.worker AND f.kind = spans.kind
AND f.state = spans.state AND f.started_at = spans.started_at AND f.ended_at IS NULL
