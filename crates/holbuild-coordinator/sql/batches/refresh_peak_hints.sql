WITH locked AS (
    SELECT package, theory, profile FROM peak_hints WHERE profile = $1
      AND (package, theory) IN (SELECT * FROM unnest($2::text[], $3::text[]))
    ORDER BY package, theory, profile FOR UPDATE
)
UPDATE peak_hints h SET updated_at = now() FROM locked l
WHERE (h.package, h.theory, h.profile) = (l.package, l.theory, l.profile)
RETURNING h.package || ':' || h.theory AS "theory!", h.peak_rss_mb
