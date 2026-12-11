INSERT INTO peak_hints (package, theory, profile, peak_rss_mb)
VALUES ($1, $2, $3, $4)
ON CONFLICT (package, theory, profile) DO UPDATE
SET peak_rss_mb = CASE WHEN $5 AND peak_hints.peak_rss_mb >= $6 THEN excluded.peak_rss_mb ELSE greatest(peak_hints.peak_rss_mb, excluded.peak_rss_mb) END,
    updated_at = statement_timestamp()
WHERE ($5 AND peak_hints.peak_rss_mb >= $6) OR peak_hints.peak_rss_mb < excluded.peak_rss_mb
