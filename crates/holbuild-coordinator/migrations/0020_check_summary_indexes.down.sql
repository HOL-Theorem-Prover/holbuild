-- no-transaction
DROP INDEX CONCURRENTLY IF EXISTS public.action_events_peer_at;
DROP INDEX CONCURRENTLY IF EXISTS public.attempts_host_workers_at;
DROP INDEX CONCURRENTLY IF EXISTS public.attempts_host_start_read_at;
DROP INDEX CONCURRENTLY IF EXISTS public.attempts_host_claim_read_at;
DROP INDEX CONCURRENTLY IF EXISTS public.attempts_saver_leased_at;
DROP INDEX CONCURRENTLY IF EXISTS public.attempts_prior_grants_at;
DROP INDEX CONCURRENTLY IF EXISTS public.attempts_room_resume_at;
