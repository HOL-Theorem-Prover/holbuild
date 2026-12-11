SELECT result.attempts AS "attempts!", result.resume_kind AS "resume_kind!" FROM (
SELECT resume_kind, count(*) AS attempts
FROM attempts
WHERE attempts.leased_at BETWEEN $1::timestamptz AND $2::timestamptz AND attempts.kind = 'check' AND resume_kind IS NOT NULL GROUP BY resume_kind
) result
