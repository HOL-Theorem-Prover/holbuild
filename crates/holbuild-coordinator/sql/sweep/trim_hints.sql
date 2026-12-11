WITH locked AS (
    SELECT package, theory, profile FROM peak_hints WHERE updated_at < now() - make_interval(days => $1)
    ORDER BY package, theory, profile FOR UPDATE
)
DELETE FROM peak_hints h USING locked l WHERE (h.package, h.theory, h.profile) = (l.package, l.theory, l.profile)
