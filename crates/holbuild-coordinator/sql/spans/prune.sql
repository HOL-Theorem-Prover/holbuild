DELETE FROM fleet_spans f WHERE started_at < now() - make_interval(hours => $1) AND (
    ended_at < now() - make_interval(hours => $1) OR (ended_at IS NULL AND NOT EXISTS (
        SELECT 1 FROM fleet_spans epoch WHERE epoch.kind = 'coordinator'
        AND epoch.worker = split_part(f.kind, '@', 2)
        AND epoch.ended_at >= now() - make_interval(hours => $1)
    ))
)
