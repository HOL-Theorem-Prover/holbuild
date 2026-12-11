-- no-transaction
DROP INDEX CONCURRENTLY IF EXISTS public.attempts_room_resume_at;
CREATE INDEX CONCURRENTLY attempts_room_resume_at ON public.attempts (leased_at)
    WHERE kind IN ('ordinary', 'check');

DROP INDEX CONCURRENTLY IF EXISTS public.attempts_prior_grants_at;
CREATE INDEX CONCURRENTLY attempts_prior_grants_at ON public.attempts (leased_at)
    WHERE prior_saver IS NOT NULL;

DROP INDEX CONCURRENTLY IF EXISTS public.attempts_saver_leased_at;
CREATE INDEX CONCURRENTLY attempts_saver_leased_at ON public.attempts (prior_saver, leased_at)
    WHERE prior_saver IS NOT NULL;

DROP INDEX CONCURRENTLY IF EXISTS public.attempts_host_claim_read_at;
CREATE INDEX CONCURRENTLY attempts_host_claim_read_at ON public.attempts (host, claim_read_at)
    WHERE claim_mem_available IS NOT NULL;

DROP INDEX CONCURRENTLY IF EXISTS public.attempts_host_start_read_at;
CREATE INDEX CONCURRENTLY attempts_host_start_read_at ON public.attempts (host, start_read_at)
    WHERE start_mem_available IS NOT NULL;

DROP INDEX CONCURRENTLY IF EXISTS public.attempts_host_workers_at;
CREATE INDEX CONCURRENTLY attempts_host_workers_at ON public.attempts (host, leased_at)
    WHERE host_workers IS NOT NULL;

DROP INDEX CONCURRENTLY IF EXISTS public.action_events_peer_at;
CREATE INDEX CONCURRENTLY action_events_peer_at ON public.action_events (at)
    WHERE kind = 'finished_by_peer';
