SELECT EXISTS (
    SELECT 1 FROM actions WHERE state = 'ready' AND class = 'run' AND tier = ANY($1::text[])
) AND (SELECT count(*) FROM actions WHERE state = 'running' AND class = 'run') < $2 AS "available!"
