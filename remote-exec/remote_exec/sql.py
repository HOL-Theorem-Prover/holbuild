"""SQL statements used by the remote execution coordinator."""

import sqlalchemy as sa


# A batch's actions are found by key and their edges by subqueries per action and per edge, never by joins. The
# database can't estimate how many rows a batch it hasn't analyzed yet holds, so a join could read every edge and
# action of a large new batch once per action.

# Recompute remaining_deps of the selected waiting or ready actions from their parents' states; an action with
# a parent that isn't done goes back to waiting.
REFRESH = """
UPDATE actions c SET (remaining_deps, state) = (
    SELECT n.remaining, CASE WHEN n.remaining > 0 THEN 'waiting' ELSE c.state END
    FROM (
        SELECT count(*) AS remaining FROM edges e
        WHERE e.batch_id = c.batch_id AND e.input_key = c.input_key AND (
            SELECT p.state FROM actions p WHERE p.batch_id = e.batch_id AND p.input_key = e.parent_key
        ) <> 'done'
    ) n
)
WHERE c.batch_id = :batch_id AND c.input_key = ANY({selected}) AND c.state IN ('waiting', 'ready')
"""
# The live leases of a worker other than the one it ``held``, claimed ``before`` a time: see
# ``Coordinator.release_unheld``. A lease is claimed in the transaction that sets its action's ``last_claimed_at``.
UNHELD_LEASES = sa.text(
    "SELECT l.attempt_token, l.batch_id FROM leases l "
    "JOIN actions a ON a.batch_id = l.batch_id AND a.input_key = l.input_key "
    "WHERE l.worker = :worker AND l.expires_at > now() AND l.attempt_token IS DISTINCT FROM CAST(:held AS uuid) "
    "AND a.last_claimed_at < :before"
)
REFRESH_KEYS = sa.text(REFRESH.format(selected="CAST(:keys AS text[])"))
REFRESH_CHILDREN = sa.text(
    REFRESH.format(
        selected="ARRAY(SELECT input_key FROM edges WHERE batch_id = :batch_id AND parent_key = ANY(:keys))"
    )
)

# The waiting actions whose parents are all done, with each parent's input and action-cache keys, of every batch
# or of one; see Coordinator.release. Two statements, so the database plans the one-batch read by its batch.
RELEASABLE = """
SELECT a.batch_id, a.input_key, ARRAY(
    SELECT ROW(e.parent_key, (
        SELECT p.ac_key FROM actions p WHERE p.batch_id = e.batch_id AND p.input_key = e.parent_key
    ))
    FROM edges e WHERE e.batch_id = a.batch_id AND e.input_key = a.input_key
) AS parents
FROM actions a JOIN batches b ON b.id = a.batch_id
WHERE a.state = 'waiting' AND a.remaining_deps = 0 AND b.state = 'running'{batch}
"""
RELEASABLE_ALL = sa.text(RELEASABLE.format(batch=""))
RELEASABLE_BATCH = sa.text(RELEASABLE.format(batch=" AND a.batch_id = :batch_id"))


# The actions of a batch written by transactions numbered :since or later; see Coordinator.changes.
ACTION_COLUMNS = """input_key, theory, state, tier, attempts, interruptions, last_failure, log_sha256, failure_detail,
       last_claimed_at, finished_at, worker, CAST(timings AS text)"""
CHANGED_ACTIONS = sa.text(f"""
SELECT {ACTION_COLUMNS}
FROM actions
WHERE batch_id = :batch_id AND changed_xid >= CAST(CAST(:since AS text) AS xid8)
ORDER BY theory, input_key
""")

# This batch's actions of :keys, a primary key probe per key; see Coordinator.changes. As `input_key = ANY(:keys)`,
# PostgreSQL 17 scans the whole batch for a few hundred keys; OFFSET 0 keeps the planner from making the probe a join
# it can reorder.
ACTIONS_OF_KEYS = sa.text(f"""
SELECT a.* FROM unnest(CAST(:keys AS text[])) k (input_key) CROSS JOIN LATERAL (
    SELECT {ACTION_COLUMNS}
    FROM actions
    WHERE batch_id = (SELECT CAST(:batch_id AS uuid)) AND input_key = k.input_key
    OFFSET 0
) a
ORDER BY a.theory, a.input_key
""")
# This batch's ready builds that single-flight holds back behind another batch's live lease of the same key and spec
# (see CLAIM_ACTION), each with the holding batch and when it claimed the key. It starts from the live leases, as
# leases have no index leading with input_key, and reads both copies of each lease's key by primary key in the target
# list, so the planner can't put a join with actions first.
HELD_READY_ACTIONS = sa.text("""
SELECT input_key, held_by, held_since FROM (
    SELECT l.input_key, l.batch_id AS held_by, (
        SELECT h.last_claimed_at FROM actions h WHERE h.batch_id = l.batch_id AND h.input_key = l.input_key
    ) AS held_since, (
        SELECT a.state = 'ready' AND a.class = 'build' AND a.spec_sha256 = (
            SELECT h.spec_sha256 FROM actions h WHERE h.batch_id = l.batch_id AND h.input_key = l.input_key
        )
        FROM actions a WHERE a.batch_id = (SELECT CAST(:batch_id AS uuid)) AND a.input_key = l.input_key
    ) AS held
    FROM leases l
    WHERE l.expires_at > now() AND l.batch_id <> (SELECT CAST(:batch_id AS uuid))
) live
WHERE held
ORDER BY input_key, held_since, held_by
""")


# The (key, spec) of every live lease. A ready build copy with both is held back (single-flight): only a copy with the
# lease's spec is done when it succeeds, so one with another spec is claimed at once rather than waiting for nothing,
# as a timed build would on an untimed one of the same key. Leases have no spec: it is read from the lease's action by
# primary key, in the target list, so the planner can't put a join with actions first. As the operand of NOT IN it is
# an uncorrelated subquery, read once per statement into a hash.
LEASED_SPECS = (
    "(SELECT l.input_key, (SELECT la.spec_sha256 FROM actions la WHERE la.batch_id = l.batch_id "
    "AND la.input_key = l.input_key) FROM leases l WHERE l.expires_at > now())"
)

# The ready action to claim next is found in two steps; see Coordinator.claim. CLAIM_CANDIDATES ranks the running
# batches with a ready action of an accepted class and tier, one row per batch, class and tier, best first; each
# batch's running count and last claim come from its own index entries, so a claim reads neither finished batches
# nor finished actions, nor every ready action: a LIMIT 1 probe per batch, class and tier looks for a ready one.
# CLAIM_ACTION then locks a candidate's first ready action in the order of actions_ready_order, skipping those other
# claims hold; the first candidate with one wins. Together they take the first unlocked action in the order (class,
# batch rank, tier, critical depth, descendants, theory, key). A worker's tiers only say what it may take: a batch's
# priority and running count rank before them, so a burst worker taking both tiers doesn't leave standard batches,
# however few of their builds run, to the warm workers while any high build is ready; a batch's high builds go before
# its standard ones.
CLAIM_CANDIDATES = sa.text(f"""
WITH run_capacity AS MATERIALIZED (
    SELECT 'run' = ANY(CAST(:classes AS text[])) AND (
        SELECT count(*) FROM actions WHERE state = 'running' AND class = 'run'
    ) < :run_slots AS available
)
SELECT b.id AS batch_id, c.class AS action_class, t.tier, b.max_heap_mb, b.priority, ready.theory,
    ready.critical_depth, ready.descendant_count,
    (SELECT count(*) FROM actions r WHERE r.batch_id = b.id AND r.state = 'running') AS running,
    (SELECT max(l.last_claimed_at) FROM actions l WHERE l.batch_id = b.id) AS last_claimed_at,
    b.created_at,
    (SELECT count(*) FROM actions r WHERE r.state = 'running' AND r.class = 'build'
     AND (SELECT priority FROM batches WHERE id = r.batch_id) > 0) AS running_priority
FROM batches b
CROSS JOIN (SELECT DISTINCT unnest(CAST(:classes AS text[]))) c (class)
CROSS JOIN (SELECT DISTINCT unnest(CAST(:tiers AS text[]))) t (tier)
CROSS JOIN LATERAL (
    SELECT a.theory, a.critical_depth, a.descendant_count FROM actions a
    WHERE a.batch_id = b.id AND a.state = 'ready' AND a.class = c.class AND a.tier = t.tier
    AND (a.class = 'run' OR (a.input_key, a.spec_sha256) NOT IN {LEASED_SPECS})
    ORDER BY a.critical_depth DESC, a.descendant_count DESC, a.theory, a.input_key
    LIMIT 1
) ready
WHERE b.state = 'running'
AND (c.class = 'build' OR (SELECT available FROM run_capacity))
ORDER BY
    c.class,
    b.priority DESC,
    running,
    last_claimed_at NULLS FIRST,
    b.created_at,
    b.id,
    array_position(CAST(:tiers AS text[]), t.tier)
""")
# A build action whose key and spec another batch's live lease is building is held back (single-flight; see
# LEASED_SPECS), here and in CLAIM_CANDIDATES: once that build succeeds, Coordinator.complete marks the action done as
# well; once it fails or its lease expires, the action is claimed again. An expired lease stops holding at once, before
# the sweep deletes it. An unclaimed action has no lease in its own batch, so every live lease of its key is another
# batch's. A build claim then rechecks its key and spec (Coordinator._lock_unleased), and skips the keys in :taken. For
# the claim contention line (Coordinator._contention), ``ready_s`` is how long a build of a positive critical depth,
# never claimed before, has been ready: since its parents' latest result, or its batch's submission if it has no
# parents, so it includes the release's check of their entries in the cache before the build was marked ready; read by
# key. It is null when a parent is done with no result time (found in the cache, or built by another batch:
# FINISH_PEERS), since when that parent became done isn't recorded, and for a build claimed before (retried), whose
# earlier attempt isn't.
CLAIM_ACTION = sa.text(f"""
SELECT input_key, spec_sha256, theory, critical_depth,
CASE WHEN class = 'build' AND critical_depth > 0 AND last_claimed_at IS NULL THEN (
    SELECT CAST(extract(epoch FROM now() - CASE
        WHEN count(*) = 0 THEN (SELECT created_at FROM batches WHERE id = actions.batch_id)
        WHEN count(p.finished_at) = count(*) THEN max(p.finished_at)
    END) AS double precision)
    FROM edges e JOIN actions p ON p.batch_id = e.batch_id AND p.input_key = e.parent_key
    WHERE e.batch_id = actions.batch_id AND e.input_key = actions.input_key
) END AS ready_s
FROM actions
WHERE batch_id = :batch_id AND state = 'ready' AND class = :class AND tier = :tier
AND (class = 'run' OR (input_key, spec_sha256) NOT IN {LEASED_SPECS})
AND input_key <> ALL(CAST(:taken AS text[]))
ORDER BY critical_depth DESC, descendant_count DESC, theory, input_key
LIMIT 1 FOR UPDATE SKIP LOCKED
""")
# Where CLAIM_ACTION would take a batch's first ready build of a tier, as (critical depth, descendants), without
# locking it; see Coordinator._outranked_by_ahead.
FIRST_READY_PLACE = sa.text(f"""
SELECT critical_depth, descendant_count FROM actions
WHERE batch_id = :batch_id AND state = 'ready' AND class = 'build' AND tier = :tier
AND (input_key, spec_sha256) NOT IN {LEASED_SPECS}
ORDER BY critical_depth DESC, descendant_count DESC, theory, input_key
LIMIT 1
""")
# Whether a build of :tiers is ready that no lease holds back (see CLAIM_ACTION) and no other claim holds; a run
# admission that waited lets it go first.
READY_BUILD = sa.text(
    "SELECT EXISTS (SELECT 1 FROM actions WHERE state = 'ready' AND class = 'build' "
    "AND tier = ANY(CAST(:tiers AS text[])) "
    f"AND (input_key, spec_sha256) NOT IN {LEASED_SPECS} "
    "FOR UPDATE SKIP LOCKED)"
)
# Two claims of one key and spec from different batches may both pass the statement's check, each in a snapshot
# without the other's lease. So a build claim then takes a lock on its key and spec, which it holds until it commits,
# and checks for a live lease of both again in a later statement, whose snapshot sees every lease of a claim that held
# the lock before; one whose lock is held or that finds such a lease skips the key. The lock never waits, so claims
# that tried several keys can't deadlock; a lock of one 64-bit key never matches run admission's lock of two 32-bit
# ones.
LOCK_KEY = sa.text("SELECT pg_try_advisory_xact_lock(hashtextextended(:key || ':' || :spec, 0))")
KEY_LEASED = sa.text(
    "SELECT EXISTS (SELECT 1 FROM leases l WHERE l.input_key = :key AND l.expires_at > now() "
    "AND (SELECT a.spec_sha256 FROM actions a WHERE a.batch_id = l.batch_id AND a.input_key = l.input_key) = :spec)"
)
