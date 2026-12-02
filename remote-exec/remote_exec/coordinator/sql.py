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

# Loading ahead: in a batch with an ``ahead_cap``, a waiting build action may be claimed before its parents are done
# when each parent that isn't done is running, up to ``ahead_depth`` generations ahead: generation 0 is a running
# action that waits for no parent, and an action claimed ahead is one generation after its latest unfinished parent.
# Its worker loads what it can and waits for the unfinished ancestors' outputs. An action whose claim ahead gave up,
# or lost its lease while it waited, is ``abandoned`` and waits for its parents from then on; one revoked because an
# ancestor went back to waiting (REVOKE_AHEAD) may be claimed ahead again once its unfinished parents run again.
# One that published its outline counts as generation 0 too: its children start on the outline.

# The live leases of :outlined, the attempt tokens whose actions published their outline (Coordinator.outlined).
# Matched through the leases, by token, a lease that ended, by any path, names nothing, nor does a late report.
OUTLINED_LEASES = (
    "SELECT batch_id, input_key FROM leases WHERE attempt_token = ANY(CAST(:outlined AS uuid[])) AND expires_at > now()"
)
# Whether the parent ``e.parent_key`` of ``{batch}`` is in OUTLINED_LEASES, read by its key (leases_action). An
# aggregate, since the database plans an EXISTS as a hash of every live lease of :outlined, rows for each outline of
# the fleet where a walk reads a few.
OUTLINED_PARENT = (
    "(SELECT coalesce(bool_or(l.attempt_token = ANY(CAST(:outlined AS uuid[]))), false) FROM leases l "
    "WHERE l.batch_id = {batch} AND l.input_key = e.parent_key AND l.expires_at > now())"
)
# Whether the action ``{w}`` claimed ahead waits for a parent and counts against its batch's ``ahead_cap``: running,
# not done with its parents, without an outline of its own (:outlined), and with an unfinished parent that published
# none (OUTLINED_PARENT). One whose unfinished parents all published theirs starts on them, so it doesn't wait. Its
# edges and each parent's row are read by key; an aggregate, as in OUTLINED_PARENT, rather than an EXISTS.
WAITING_AHEAD = (
    "{w}.state = 'running' AND {w}.ahead = 'ahead' AND {w}.remaining_deps > 0 "
    f"AND ({{w}}.batch_id, {{w}}.input_key) NOT IN ({OUTLINED_LEASES}) "
    "AND (SELECT coalesce(bool_or(NOT " + OUTLINED_PARENT.format(batch="e.batch_id") + "), false) FROM edges e "
    "WHERE e.batch_id = {w}.batch_id AND e.input_key = {w}.input_key AND (SELECT p.state FROM actions p "
    "WHERE p.batch_id = e.batch_id AND p.input_key = e.parent_key) <> 'done')"
)

# AHEAD_WALK: the unfinished ancestors of the actions :keys of :batch_id, with the action each was reached from
# (``root``) and each of its distances from it: their unfinished parents, and, above a running parent that was
# itself claimed ahead and still waits for parents, its unfinished parents. ``generation`` is the distance counted
# only up to the first ancestor of generation 0 on the way (one that waits for no parent, or published its outline,
# :outlined), and NULL above one that published its outline: the walk stops :depth generations up, but goes on above
# an outline, so that the walk names every unfinished ancestor of an action claimed ahead on outlines. Each step
# reads one action's edges and parents by key, and so does ``ancestors`` each ancestor's row: the lookups are
# subqueries on the row they start from, so that the database plans them by key whatever it guesses of a batch
# inserted since its last statistics (a join with actions was planned as a scan of every unfinished action). The
# walk starts from the keys themselves, and :batch_id is read in a subquery: the database takes a batch it has no
# statistics for, compared with a constant, for about one row, and reads it by batch alone, its keys as a filter
# (every action of the batch); compared with a value it doesn't know in advance, it reads each key alone.
AHEAD_WALK = f"""
WITH RECURSIVE walk(batch_id, root, input_key, distance, generation, outlined) AS (
    SELECT k.batch_id, k.input_key, e.parent_key, 1, 1, {OUTLINED_PARENT.format(batch="k.batch_id")}
    FROM (SELECT (SELECT CAST(:batch_id AS uuid)) AS batch_id, unnest(CAST(:keys AS text[])) AS input_key) k
    CROSS JOIN LATERAL unnest(ARRAY(
        SELECT e.parent_key FROM edges e WHERE e.batch_id = k.batch_id AND e.input_key = k.input_key
    )) AS e(parent_key)
    UNION
    SELECT w.batch_id, w.root, e.parent_key, w.distance + 1,
        CASE WHEN NOT w.outlined THEN w.generation + 1 END, {OUTLINED_PARENT.format(batch="w.batch_id")}
    FROM walk w
    CROSS JOIN LATERAL unnest(ARRAY(
        SELECT e.parent_key FROM edges e WHERE e.batch_id = w.batch_id AND e.input_key = w.input_key
    )) AS e(parent_key)
    WHERE (CAST(:depth AS integer) IS NULL OR w.outlined OR w.generation IS NULL OR w.generation < :depth) AND (
        SELECT p.state = 'running' AND p.remaining_deps > 0 FROM actions p
        WHERE p.batch_id = w.batch_id AND p.input_key = w.input_key
    )
), walked AS MATERIALIZED (
    SELECT w.root, w.input_key, w.distance, w.generation, w.outlined, (
        SELECT p FROM actions p WHERE p.batch_id = w.batch_id AND p.input_key = w.input_key
    ) AS p
    FROM walk w
), ancestors AS MATERIALIZED (
    SELECT root, input_key, distance, generation, outlined, (p).spec_sha256, (p).state, (p).remaining_deps
    FROM walked WHERE (p).state <> 'done'
)
"""

# The actions that may be claimed ahead, best first: the children of running actions of generation below
# ``ahead_depth`` of running batches below their ``ahead_cap`` (WAITING_AHEAD), and of a batch at its cap, those
# whose unfinished parents all published their outline (``outlined``), which won't wait. See Coordinator._claim_ahead.
# Read from the running parents down (edges_parent) rather than per waiting action, since a gate's batch has
# thousands of those: a child is a candidate when such running parents are all its unfinished ones, by
# ``remaining_deps``. An action's generation is its longest chain of running actions claimed ahead and without an
# outline, down from one of generation 0: one that waits for no parent or published its outline. Candidates of the same
# depth whose unfinished parents all published their outline come first, since they start at once. CLAIM_AHEAD_ACTION
# checks the rule itself under the batch's lock. Every read is by key, whatever the planner guesses of a batch inserted
# since its last statistics: the few actions waiting ahead are read once with their parents, which the generations are
# matched against; each running parent's children are read from its edges; and each child's row is read alone. A join of
# the children with actions was once planned per waiting action of every batch, rereading all the children for each:
# seconds per read when a large batch arrived.
AHEAD_CANDIDATES = sa.text(f"""
WITH RECURSIVE outlined AS MATERIALIZED ({OUTLINED_LEASES}), capped AS MATERIALIZED (
    SELECT b.id, b.priority, (
        SELECT count(*) FROM actions w WHERE w.batch_id = b.id AND {WAITING_AHEAD.format(w="w")}
    ) < b.ahead_cap AS under_cap
    FROM batches b WHERE b.state = 'running' AND b.ahead_cap IS NOT NULL
), ahead_batches AS MATERIALIZED (
    SELECT id, priority, under_cap FROM capped
    WHERE under_cap OR id IN (SELECT batch_id FROM outlined)
), waiting_ahead AS MATERIALIZED (
    SELECT w.batch_id, w.input_key, ARRAY(
        SELECT e.parent_key FROM edges e WHERE e.batch_id = w.batch_id AND e.input_key = w.input_key
    ) AS parents
    FROM ahead_batches b JOIN actions w ON w.batch_id = b.id
    WHERE b.under_cap AND w.state = 'running' AND w.ahead = 'ahead' AND w.remaining_deps > 0
    AND (w.batch_id, w.input_key) NOT IN (SELECT batch_id, input_key FROM outlined)
), generations(batch_id, input_key, generation) AS (
    SELECT r.batch_id, r.input_key, 0
    FROM ahead_batches b JOIN actions r ON r.batch_id = b.id AND r.state = 'running' AND r.remaining_deps = 0
    WHERE b.under_cap
    UNION
    SELECT batch_id, input_key, 0 FROM outlined WHERE batch_id IN (SELECT id FROM ahead_batches)
    UNION
    SELECT g.batch_id, w.input_key, g.generation + 1
    FROM generations g JOIN waiting_ahead w ON w.batch_id = g.batch_id AND g.input_key = ANY(w.parents)
    WHERE CAST(:depth AS integer) IS NULL OR g.generation < :depth
), running AS MATERIALIZED (
    SELECT batch_id, input_key FROM generations GROUP BY batch_id, input_key
    HAVING CAST(:depth AS integer) IS NULL OR max(generation) < :depth
), children AS MATERIALIZED (
    SELECT r.batch_id, count(*) AS running_parents,
    count(*) FILTER (WHERE (r.batch_id, r.input_key) IN (SELECT batch_id, input_key FROM outlined)) AS outlined_parents, (
        SELECT a FROM actions a WHERE a.batch_id = r.batch_id AND a.input_key = e.input_key
    ) AS a
    FROM running r CROSS JOIN LATERAL unnest(ARRAY(
        SELECT e.input_key FROM edges e WHERE e.batch_id = r.batch_id AND e.parent_key = r.input_key
    )) AS e(input_key)
    GROUP BY r.batch_id, e.input_key
)
SELECT (c.a).batch_id, (c.a).input_key, (c.a).tier, b.priority, (c.a).critical_depth, (c.a).descendant_count,
    c.outlined_parents = c.running_parents AS outlined, (c.a).spec_sha256
FROM children c JOIN ahead_batches b ON b.id = c.batch_id
WHERE (c.a).state = 'waiting' AND (c.a).class = 'build' AND (c.a).ahead <> 'abandoned'
AND (c.a).remaining_deps = c.running_parents AND (b.under_cap OR c.outlined_parents = c.running_parents)
AND ((c.a).input_key, (c.a).spec_sha256) NOT IN {LEASED_SPECS}
ORDER BY b.priority DESC, (c.a).critical_depth DESC, (c.a).descendant_count DESC,
    c.outlined_parents = c.running_parents DESC, (c.a).theory, (c.a).input_key
""")

# Lock the best of a batch's candidates ``keys`` of ``tier`` that may still be claimed ahead, but not one whose key
# and spec another batch's live lease is building (single-flight; see CLAIM_ACTION) or in :taken: one with an unfinished
# ancestor in its walk that isn't running, or one :depth generations up that still waits for parents and published
# no outline; with :outlined_only, at its batch's cap, also one with an unfinished parent that published none. Of
# those as deep, one whose unfinished parents all published their outline goes first, as in AHEAD_CANDIDATES; its
# ``outlined`` says whether it was one. Each candidate's row is read by key, as in AHEAD_WALK, and checked; the one
# taken is then locked through its key. The checks aren't made again on the row locked, which no other transaction
# changes in the meantime: it waits, and every writer of a waiting action holds its batch's lock first, as the
# caller does. Checked on the row locked, they let the database read the batch's unfinished actions of the tier instead,
# which it takes for none on a batch it has no statistics for.
CLAIM_AHEAD_ACTION = sa.text(f"""{AHEAD_WALK}, candidates AS MATERIALIZED (
    SELECT (
        SELECT c FROM actions c WHERE c.batch_id = (SELECT CAST(:batch_id AS uuid)) AND c.input_key = k.input_key
    ) AS c
    FROM unnest(CAST(:keys AS text[])) AS k(input_key)
)
SELECT a.input_key, a.spec_sha256, a.theory,
    a.input_key NOT IN (SELECT root FROM ancestors WHERE distance = 1 AND NOT outlined) AS outlined
FROM candidates JOIN actions a ON a.batch_id = (c).batch_id AND a.input_key = (c).input_key
WHERE (c).tier = :tier AND (c).state = 'waiting' AND (c).class = 'build' AND (c).ahead <> 'abandoned'
AND (c).remaining_deps > 0
AND (c).input_key NOT IN (
    SELECT root FROM ancestors
    WHERE state <> 'running' OR (generation = :depth AND remaining_deps > 0 AND NOT outlined)
)
AND ((c).input_key, (c).spec_sha256) NOT IN {LEASED_SPECS}
AND (c).input_key <> ALL(CAST(:taken AS text[]))
AND NOT (
    CAST(:outlined_only AS boolean)
    AND (c).input_key IN (SELECT root FROM ancestors WHERE distance = 1 AND NOT outlined)
)
ORDER BY a.critical_depth DESC, a.descendant_count DESC,
    a.input_key NOT IN (SELECT root FROM ancestors WHERE distance = 1 AND NOT outlined) DESC, a.theory, a.input_key
LIMIT 1 FOR UPDATE OF a SKIP LOCKED
""")
# The unfinished ancestors an action claimed ahead waits for, ancestors first (by their longest distance from it),
# then by key; the largest ``generation`` of them is the action's.
AHEAD_PARENTS = sa.text(f"""{AHEAD_WALK}
SELECT input_key, spec_sha256, max(distance) AS distance, max(generation) AS generation FROM ancestors
GROUP BY input_key, spec_sha256 ORDER BY max(distance) DESC, input_key
""")
# The actions of a batch claimed ahead and still waiting for a parent, which count against its ``ahead_cap``; see
# WAITING_AHEAD.
COUNT_WAITING_AHEAD = sa.text(
    f"SELECT count(*) FROM actions w WHERE w.batch_id = :batch_id AND {WAITING_AHEAD.format(w='w')}"
)
