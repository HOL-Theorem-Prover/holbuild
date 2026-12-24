from datetime import datetime
from typing import Literal
from uuid import UUID

import sqlalchemy as sa
from pydantic import TypeAdapter
from sqlalchemy.dialects import postgresql
from sqlalchemy.ext.asyncio import AsyncConnection

from . import records as r
from .records import CALL_BATCH_MARK

_count_result = TypeAdapter(int)


# A batch's actions are found by key and their edges by subqueries per action and per edge, never by joins. The
# database can't estimate how many rows a batch it hasn't analyzed yet holds, so a join could read every edge and
# action of a large new batch once per action.

# Recompute remaining_deps of the selected waiting or ready actions from their parents' states; an action with
# a parent that isn't done goes back to waiting.
# Keep the state test out of partial index matching so the update can use both keys.
REFRESH = """
UPDATE actions c SET (remaining_deps, state, ready_at) = (
    SELECT n.remaining, CASE WHEN n.remaining > 0 THEN 'waiting' ELSE c.state END,
    CASE WHEN n.remaining > 0 AND c.state = 'ready' THEN NULL ELSE c.ready_at END
    FROM (
        SELECT count(*) AS remaining FROM edges e
        WHERE e.batch_id = c.batch_id AND e.input_key = c.input_key AND (
            SELECT p.state FROM actions p WHERE p.batch_id = e.batch_id AND p.input_key = e.parent_key
        ) <> 'done'
    ) n
)
WHERE c.batch_id = :batch_id AND c.input_key = ANY({selected}) AND (c.state IN ('waiting', 'ready')) IS TRUE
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

REFRESH_REQUEUED_CHILDREN = sa.text(REFRESH_CHILDREN.text + """
RETURNING c.input_key, c.state, (
    SELECT old.state FROM actions old WHERE old.batch_id = c.batch_id AND old.input_key = c.input_key
) AS old_state
""")

_empty_display = sa.cast(sa.literal("{}", type_=r.string), postgresql.JSONB())


def _evict_completed_parent(state: Literal["waiting", "failed"]) -> sa.Update:
    # JSON null records an executed result with no log. Cache hits carry this history without adding their journal.
    rebuilt = sa.func.jsonb_extract_path_text(r.actions.c.timings, "rebuilt")
    cached = rebuilt == "0"
    display = sa.func.coalesce(r.action_display_timings, _empty_display).op("-")(sa.cast("proof_attempt", r.string))
    return (
        r.actions.update()
        .where(
            r.action_batch == sa.bindparam("of_batch", type_=r.uuid),
            r.action_key == sa.bindparam("parent_key", type_=r.string),
            r.action_state == "done",
        )
        .values(
            state=state,
            ready_at=None if state == "waiting" else r.action_ready,
            display_timings=sa.case(
                (
                    sa.or_(rebuilt == "1", sa.and_(cached.is_not(True), r.action_log.is_not(None))),
                    display.op("||")(sa.func.jsonb_build_object("previous_execution_log_sha256", r.action_log)),
                ),
                else_=display,
            ),
            log_sha256=None if state == "waiting" else sa.case((cached, sa.null()), else_=r.action_log),
            display_log=None if state == "waiting" else r.actions.c.display_log,
        )
    )


REQUEUE_PARENT = _evict_completed_parent("waiting")
FAIL_EVICTED_PARENT = _evict_completed_parent("failed")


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


_proof_lease = sa.func.jsonb_extract_path_text(r.action_display_timings, "proof_lease", type_=sa.Text())
_toolchain_exact = sa.func.jsonb_extract_path_text(r.action_display_timings, _proof_lease + r.PROOF_TOOLCHAIN_SUFFIX)
_toolchain_exact_sql = _toolchain_exact.compile(dialect=postgresql.dialect(), compile_kwargs={"literal_binds": True})

# The actions of a batch written by transactions numbered :since or later; see Coordinator.changes.
ACTION_COLUMNS = f"""input_key, spec_sha256, theory, state, tier, attempts, interruptions, last_failure,
       log_sha256, failure_detail,
       display_timings ->> 'previous_execution_log_sha256' AS previous_execution_log_sha256,
       coalesce(display_timings -> 'previous_execution_log_sha256' = 'null'::jsonb, false)
           AS previous_execution_log_missing,
       last_claimed_at, finished_at, worker, CAST(timings AS text) AS timings, encode(display_log, 'hex') AS log_inline,
       display_timings ->> 'proof_attempt' AS proof_attempt,
       display_timings ->> 'proof_lease' AS proof_lease,
       display_timings ->> (display_timings ->> 'proof_lease') AS proof_source,
       {_toolchain_exact_sql} AS toolchain_exact,
       display_timings ->> 'deps_heap' AS deps_heap, display_timings ->> 'heap_key' AS heap_key,
       display_timings ->> 'outputs' AS outputs, display_timings ->> 'scan_log' AS scan_log,
       CASE WHEN last_failure = 'memory' AND state IN ('waiting', 'ready', 'running')
            THEN display_timings ->> 'memory_retry' END AS memory_retry"""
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

_leased_spec = (
    sa.select(r.action_spec)
    .where(r.action_batch == r.lease_batch, r.action_key == r.lease_key)
    .correlate(r.leases)
    .scalar_subquery()
)


def claimable_time(
    ready: sa.ColumnElement[datetime], batch: sa.ColumnElement[UUID],
    key: sa.ColumnElement[str], spec: sa.ColumnElement[str],
) -> sa.ColumnElement[datetime]:
    released = (
        sa.select(sa.func.max(r.release_at))
        .where(r.release_key == key, r.release_spec == spec, r.release_batch != batch)
        .scalar_subquery()
    )
    expired = (
        sa.select(sa.func.max(r.lease_expiry))
        .where(
            r.lease_key == key, r.lease_batch != batch, r.lease_expiry <= sa.func.now(), _leased_spec == spec,
        )
        .scalar_subquery()
    )
    return sa.func.greatest(ready, released, expired, type_=r.ts)


_candidate_ready = sa.column("ready_at", r.ts)
_candidate_batch = sa.column("batch_id", r.uuid)
_candidate_key = sa.column("input_key", r.string)
_candidate_spec = sa.column("spec_sha256", r.string)
_candidate_mark = sa.column("check_mark", r.string)
_candidate_tier = sa.column("tier", r.string)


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
_CANDIDATE_ROWS = sa.text(f"""
WITH run_capacity AS MATERIALIZED (
    SELECT 'run' = ANY(CAST(:classes AS text[])) AND (
        SELECT count(*) FROM actions WHERE state = 'running' AND class = 'run'
    ) < :run_slots AS available
)
SELECT b.id AS batch_id, c.class AS action_class, t.tier, b.max_heap_mb, b.priority, b.checkout, ready.theory,
    ready.critical_depth, ready.descendant_count, ready.ready_at, ready.input_key, ready.spec_sha256, b.check_mark,
    ready.last_claimed_at AS check_last_claimed_at,
    ready.preferred_host,
    (SELECT count(*) FROM actions r WHERE r.batch_id = b.id AND r.state = 'running') AS running,
    (SELECT max(l.last_claimed_at) FROM actions l WHERE l.batch_id = b.id) AS last_claimed_at,
    b.created_at,
    (SELECT count(*) FROM actions r WHERE r.state = 'running' AND r.class = 'build'
     AND (SELECT priority FROM batches WHERE id = r.batch_id) > 0) AS running_priority
FROM batches b
CROSS JOIN (SELECT DISTINCT unnest(CAST(:classes AS text[]))) c (class)
CROSS JOIN (SELECT DISTINCT unnest(CAST(:tiers AS text[]))) t (tier)
CROSS JOIN LATERAL (
    SELECT a.theory, a.critical_depth, a.descendant_count, a.ready_at, a.input_key, a.spec_sha256, a.last_claimed_at,
        CASE WHEN a.class = 'run' THEN a.display_timings->>'preferred_host' END AS preferred_host
    FROM actions a
    WHERE a.batch_id = b.id AND a.state = 'ready' AND a.class = c.class AND a.tier = t.tier
    AND (a.class = 'run' OR (a.input_key, a.spec_sha256) NOT IN {LEASED_SPECS})
    ORDER BY a.critical_depth DESC, a.descendant_count DESC, a.theory, a.input_key
    LIMIT 1
) ready
WHERE b.state = 'running'
AND (c.class = 'build' OR (SELECT available FROM run_capacity))
""")
_candidates = _CANDIDATE_ROWS.columns(
    _candidate_batch, sa.column("action_class", r.string), _candidate_tier,
    sa.column("max_heap_mb", r.integer), sa.column("priority", r.integer), r.batch_checkout,
    sa.column("theory", r.string), r.action_depth, sa.column("descendant_count", r.integer),
    _candidate_ready, _candidate_key, _candidate_spec, _candidate_mark,
    sa.column("check_last_claimed_at", r.ts), sa.column("preferred_host", r.string),
    sa.column("running", r.integer), sa.column("last_claimed_at", r.ts), r.batch_created,
    sa.column("running_priority", r.integer),
).subquery("candidates")
CLAIM_CANDIDATES = sa.select(
    _candidates,
    sa.case(
        (_candidates.c.check_mark.is_not(None), claimable_time(
            r.alias_column(_candidates, _candidate_ready), r.alias_column(_candidates, _candidate_batch),
            r.alias_column(_candidates, _candidate_key), r.alias_column(_candidates, _candidate_spec),
        )),
    ).label("claimable_at"),
).order_by(
    _candidates.c.action_class, _candidates.c.priority.desc(), _candidates.c.running,
    _candidates.c.last_claimed_at.nulls_first(), _candidates.c.created_at, _candidates.c.batch_id,
    sa.func.array_position(sa.cast(sa.bindparam("tiers"), r.tiers), _candidates.c.tier),
)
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
_LOCKED_ACTION_ROW = sa.text(f"""
SELECT input_key, spec_sha256, theory, critical_depth, batch_id, class AS action_class, ready_at, last_claimed_at,
(SELECT check_mark FROM batches WHERE id = actions.batch_id) AS check_mark,
(SELECT checkout FROM batches WHERE id = actions.batch_id) AS checkout
FROM actions
WHERE batch_id = :batch_id AND state = 'ready' AND class = :class AND tier = :tier
AND (class = 'run' OR (input_key, spec_sha256) NOT IN {LEASED_SPECS})
AND input_key <> ALL(CAST(:taken AS text[]))
ORDER BY critical_depth DESC, descendant_count DESC, theory, input_key
LIMIT 1 FOR UPDATE SKIP LOCKED
""")
_claim_action = _LOCKED_ACTION_ROW.columns(
    _candidate_key, _candidate_spec, sa.column("theory", r.string), r.action_depth, _candidate_batch,
    sa.column("action_class", r.string), _candidate_ready, r.action_last_claimed, _candidate_mark, r.batch_checkout,
).subquery("locked_action")
# Read only the winning action's parents. OFFSET 0 keeps the parent lookup keyed.
_parent_result = sa.select(r.action_finished).where(
    r.action_batch == r.edge_batch, r.action_key == r.edge_parent,
).correlate(r.edges).offset(0).lateral()
_parent_finished = r.alias_column(_parent_result, r.action_finished)
_parent_count = sa.func.count()
_claim_batch = r.alias_column(_claim_action, _candidate_batch)
_claim_key = r.alias_column(_claim_action, _candidate_key)
_batch_created = sa.select(r.batch_created).where(r.batch_id == _claim_batch).correlate(_claim_action).scalar_subquery()
_ready_since = sa.select(sa.case(
    (_parent_count == 0, _batch_created),
    (sa.func.count(_parent_finished) == _parent_count, sa.func.max(_parent_finished)),
)).select_from(r.edges.join(_parent_result, sa.true())).where(
    r.edge_batch == _claim_batch, r.edge_child == _claim_key,
).correlate(_claim_action).scalar_subquery()

_claim_is_build = _claim_action.c.action_class == sa.literal_column("'build'")
CLAIM_ACTION = sa.select(
    _claim_action,
    sa.case((
        _claim_is_build & (_claim_action.c.critical_depth > 0) & _claim_action.c.last_claimed_at.is_(None),
        sa.extract("epoch", sa.func.now() - _ready_since).cast(sa.Double[float]()),
    )).label("ready_s"),
    sa.case(
        (_claim_is_build, claimable_time(
            r.alias_column(_claim_action, _candidate_ready), _claim_batch,
            _claim_key, r.alias_column(_claim_action, _candidate_spec),
        )),
        else_=_claim_action.c.ready_at,
    ).label("claimable_at"),
)

async def lock_ready_action(
    conn: AsyncConnection, batch_id: UUID, tier: str, action_class: str, taken: list[str],
) -> r.BuildAction | None:
    result = await conn.execute(
        CLAIM_ACTION, {"batch_id": batch_id, "class": action_class, "tier": tier, "taken": taken},
    )
    row = result.mappings().first()
    return None if row is None else r.BuildAction.model_validate(row)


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
_key = sa.bindparam("key", type_=r.string)
_spec = sa.bindparam("spec", type_=r.string)
_key_leased = sa.exists(
    sa.select(1).where(r.lease_key == _key, r.lease_expiry > sa.func.now(), _leased_spec == _spec)
)
KEY_LEASED = sa.select(_key_leased)
CHECK_KEY_STATE = sa.select(
    _key_leased.label("leased"),
    claimable_time(sa.bindparam("ready_at", type_=r.ts), sa.bindparam("batch_id", type_=r.uuid), _key, _spec)
    .label("claimable_at"),
)

# Loading ahead: in a batch with an ``ahead_cap``, a waiting build action may be claimed before its parents are done
# when each parent that isn't done is running, up to ``ahead_depth`` generations ahead: generation 0 is a running
# action that waits for no parent, and an action claimed ahead is one generation after its latest unfinished parent.
# Its worker loads what it can and waits for the unfinished ancestors' outputs. An action whose claim ahead gave up,
# or lost its lease while it waited, is ``abandoned`` and waits for its parents from then on; one revoked because an
# ancestor went back to waiting (REVOKE_AHEAD) may be claimed ahead again once its unfinished parents run again.
# One that published its outline counts as generation 0 too: its children start on the outline.

LOCK_AHEAD_BATCH = (
    sa.select(r.batch_ahead_cap, r.batch_max_heap_mb, r.batch_checkout)
    .where(r.batch_id == sa.bindparam("id", type_=r.uuid), r.batch_state == "running")
    .with_for_update(key_share=True)
)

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

# The unfinished ancestors of the actions :keys of :batch_id, with the action each was reached from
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
def _ahead_walk(*, exact_distance: bool) -> str:
    outlines = "" if exact_distance else f"""outlines AS MATERIALIZED (
    {OUTLINED_LEASES} AND batch_id = (SELECT CAST(:batch_id AS uuid))
), """
    outlined = OUTLINED_PARENT if exact_distance else "e.parent_key IN (SELECT input_key FROM outlines)"
    # The grant only distinguishes direct parents. UNION then merges indirect paths of the same generation.
    distance = "w.distance + 1" if exact_distance else "2"
    return f"""
WITH RECURSIVE {outlines}walk(batch_id, root, input_key, distance, generation, outlined) AS (
    SELECT k.batch_id, k.input_key, e.parent_key, 1, 1, {outlined.format(batch="k.batch_id")}
    FROM (SELECT (SELECT CAST(:batch_id AS uuid)) AS batch_id, unnest(CAST(:keys AS text[])) AS input_key) k
    CROSS JOIN LATERAL (
        SELECT e.parent_key FROM edges e WHERE e.batch_id = k.batch_id AND e.input_key = k.input_key
        OFFSET 0
    ) AS e
    UNION
    SELECT w.batch_id, w.root, e.parent_key, {distance},
        CASE WHEN NOT w.outlined THEN w.generation + 1 END, {outlined.format(batch="w.batch_id")}
    FROM walk w
    CROSS JOIN LATERAL (
        SELECT e.parent_key FROM edges e WHERE e.batch_id = w.batch_id AND e.input_key = w.input_key
        OFFSET 0
    ) AS e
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
# checks the rule itself under the batch's lock. Keep the waiting-state predicate outside the child lookup so a
# fresh batch cannot cause a scan per child.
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
    SELECT batch_id, input_key, (batch_id, input_key) IN (SELECT batch_id, input_key FROM outlined) AS outlined
    FROM generations GROUP BY batch_id, input_key
    HAVING CAST(:depth AS integer) IS NULL OR max(generation) < :depth
), children AS MATERIALIZED (
    SELECT r.batch_id, e.input_key, count(*) AS running_parents, bool_and(r.outlined) AS outlined
    FROM running r CROSS JOIN LATERAL (
        SELECT e.input_key FROM edges e WHERE e.batch_id = r.batch_id AND e.parent_key = r.input_key
        OFFSET 0
    ) AS e
    GROUP BY r.batch_id, e.input_key
)
SELECT c.batch_id, c.input_key, a.tier, b.priority, a.critical_depth, a.descendant_count, c.outlined, a.spec_sha256
FROM children c JOIN ahead_batches b ON b.id = c.batch_id
CROSS JOIN LATERAL (
    SELECT a.state, a.tier, a.critical_depth, a.descendant_count, a.spec_sha256, a.theory
    FROM actions a WHERE a.batch_id = c.batch_id AND a.input_key = c.input_key
    AND a.class = 'build' AND a.ahead <> 'abandoned' AND a.remaining_deps = c.running_parents
    OFFSET 0
) AS a
WHERE a.state = 'waiting'
AND (c.input_key, a.spec_sha256) NOT IN {LEASED_SPECS}
ORDER BY b.priority DESC, a.critical_depth DESC, a.descendant_count DESC, c.outlined DESC, a.theory, c.input_key
""")

# Lock the best of a batch's candidates ``keys`` of ``tier`` that may still be claimed ahead, but not one whose key
# and spec another batch's live lease is building (single-flight; see CLAIM_ACTION) or in :taken: one with an unfinished
# ancestor in its walk that isn't running, or one :depth generations up that still waits for parents and published
# no outline; with :outlined_only, at its batch's cap, also one with an unfinished parent that published none. Of
# those as deep, one whose unfinished parents all published their outline goes first, as in AHEAD_CANDIDATES; its
# ``outlined`` says whether it was one. Each candidate's row is read by key, as in the ancestor walk, and checked; the one
# taken is then locked through its key. The checks aren't made again on the row locked, which no other transaction
# changes in the meantime: it waits, and every writer of a waiting action holds its batch's lock first, as the
# caller does. Checked on the row locked, they let the database read the batch's unfinished actions of the tier instead,
# which it takes for none on a batch it has no statistics for.
CLAIM_AHEAD_ACTION = sa.text(f"""{_ahead_walk(exact_distance=False)}, candidates AS MATERIALIZED (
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
    SELECT DISTINCT root FROM ancestors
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

async def lock_ahead_action(
    conn: AsyncConnection, batch_id: UUID, keys: list[str], tier: str, depth: int | None,
    outlined: list[UUID], outlined_only: bool, taken: list[str],
) -> r.AheadAction | None:
    result = await conn.execute(
        CLAIM_AHEAD_ACTION,
        {
            "batch_id": batch_id, "keys": keys, "tier": tier, "depth": depth,
            "outlined": outlined, "outlined_only": outlined_only, "taken": taken,
        },
    )
    row = result.mappings().first()
    return None if row is None else r.AheadAction.model_validate(row)


# The unfinished ancestors an action claimed ahead waits for, ancestors first (by their longest distance from it),
# then by key; the largest ``generation`` of them is the action's.
AHEAD_PARENTS = sa.text(f"""{_ahead_walk(exact_distance=True)}
SELECT input_key, spec_sha256, max(distance) AS distance, max(generation) AS generation FROM ancestors
GROUP BY input_key, spec_sha256 ORDER BY max(distance) DESC, input_key
""")
# The actions of a batch claimed ahead and still waiting for a parent, which count against its ``ahead_cap``; see
# WAITING_AHEAD.
COUNT_WAITING_AHEAD = sa.text(
    f"SELECT count(*) FROM actions w WHERE w.batch_id = :batch_id AND {WAITING_AHEAD.format(w='w')}"
)


async def count_waiting_ahead(conn: AsyncConnection, batch_id: UUID, outlined: list[UUID]) -> int:
    result = await conn.execute(COUNT_WAITING_AHEAD, {"batch_id": batch_id, "outlined": outlined})
    return _count_result.validate_python(result.scalar_one())



# After LOCK_BUILT, a successful build accounts for one newly done edge per child.
# Test state after key lookup to avoid a broad scan of a state-first partial index.
_DECREMENT_CHILDREN = """
UPDATE actions c SET remaining_deps = c.remaining_deps - 1
WHERE c.batch_id = :batch_id AND c.input_key = ANY(ARRAY(
    SELECT input_key FROM edges WHERE batch_id = :batch_id AND parent_key = :key
)) AND ({eligible}) IS TRUE
"""
DECREMENT_CHILDREN = sa.text(_DECREMENT_CHILDREN.format(eligible="c.state = 'waiting'"))
DECREMENT_AHEAD_CHILDREN = sa.text(_DECREMENT_CHILDREN.format(
    eligible="c.state = 'running' AND c.ahead = 'ahead' AND c.remaining_deps > 0",
) + "RETURNING c.remaining_deps")


# A retry or requeue revokes running ahead descendants without counting their attempts. A done ahead action
# still connects the path. A root is eligible for revocation only when reached as a descendant of another root.
REVOKE_AHEAD = sa.text("""
WITH RECURSIVE descendants(input_key, running) AS (
    SELECT input_key, false FROM unnest(CAST(:keys AS text[])) AS k(input_key)
    UNION
    SELECT child.input_key, a.state = 'running'
    FROM descendants p CROSS JOIN LATERAL (
        SELECT e.input_key FROM edges e
        WHERE e.batch_id = :batch_id AND e.parent_key = p.input_key OFFSET 0
    ) child
    CROSS JOIN LATERAL (
        SELECT a.state FROM actions a
        WHERE a.batch_id = :batch_id AND a.input_key = child.input_key AND a.ahead = 'ahead' OFFSET 0
    ) a
), unleased AS (
    UPDATE actions SET state = 'waiting', ahead = 'no', attempts = attempts - 1, ready_at = NULL
    WHERE batch_id = :batch_id AND input_key = ANY(ARRAY(SELECT input_key FROM descendants WHERE running))
    RETURNING input_key, spec_sha256, class AS action_class
), ended AS (
    DELETE FROM leases WHERE batch_id = :batch_id AND input_key = ANY(ARRAY(SELECT input_key FROM unleased))
    RETURNING input_key, attempt_token,
        CASE WHEN expires_at <= statement_timestamp() THEN expires_at END AS expired_at
)
SELECT unleased.*, ended.attempt_token, ended.expired_at FROM unleased LEFT JOIN ended USING (input_key)
""")
# Cancel :key of batch :id and its unfinished descendants. Each step reads one action's children
# by key (edges_parent), and the actions are matched by key: a join with edges was planned, for a batch
# inserted since the last statistics, as a scan of all of its edges per descendant, tens of seconds under the
# batch's lock.
# The skip root may be reporting its own failed attempt. Only refund running ahead descendants.
# The batch lock serializes ahead grants with the pre-update state read in RETURNING.
SKIP_DESCENDANTS = sa.text("""
WITH RECURSIVE blocked(input_key) AS (
    SELECT CAST(:key AS text)
    UNION
    SELECT e.input_key FROM blocked p CROSS JOIN LATERAL unnest(ARRAY(
        SELECT e.input_key FROM edges e WHERE e.batch_id = :id AND e.parent_key = p.input_key
    )) AS e(input_key)
)
UPDATE actions SET state = 'cancelled', last_failure = :reason, failure_detail = NULL,
    attempts = attempts - CASE WHEN input_key <> :key AND state = 'running' AND ahead = 'ahead' THEN 1 ELSE 0 END
WHERE batch_id = :id AND input_key = ANY(ARRAY(SELECT input_key FROM blocked))
AND state IN ('waiting', 'ready', 'running')
RETURNING input_key, CASE WHEN input_key <> :key AND ahead = 'ahead' THEN (
    SELECT old.state FROM actions old WHERE old.batch_id = actions.batch_id AND old.input_key = actions.input_key
) = 'running' ELSE false END AS refunded
""")


CANCEL_UNFINISHED = sa.text("""
UPDATE actions SET state = 'cancelled'
WHERE batch_id = :id AND state IN ('waiting', 'ready', 'running')
RETURNING input_key
""")

REVOKE_BATCH_LEASES = sa.text("""
WITH ended AS (
    UPDATE leases SET expires_at = statement_timestamp() WHERE batch_id = :id AND expires_at > statement_timestamp()
)
SELECT l.input_key, l.attempt_token, a.spec_sha256, a.class AS action_class,
    CASE WHEN l.expires_at <= statement_timestamp() THEN l.expires_at END AS expired_at
FROM leases l CROSS JOIN LATERAL (
    SELECT spec_sha256, class FROM actions WHERE batch_id = l.batch_id AND input_key = l.input_key OFFSET 0
) a WHERE l.batch_id = :id
""")


# The unfinished, unclaimed build actions of other running batches with the same key and spec as a build whose lease
# just ended, which the lease held back; see CLAIM_ACTION. Copies with another spec (a forced, traced or untimed build
# has the same keys as a plain one) weren't held. Read by primary key, a probe per running batch: no index leads with
# input_key.
_action_checkout = (
    sa.select(r.batch_checkout).where(r.batch_id == r.action_batch).correlate(r.actions).scalar_subquery()
)
_action_mark = sa.select(r.batch_mark).where(r.batch_id == r.action_batch).correlate(r.actions).scalar_subquery()
_action_claimable = claimable_time(r.action_ready, r.action_batch, r.action_key, r.action_spec)
_marked_claimable = sa.case((_action_mark.is_not(None), _action_claimable)).label("claimable_at")

_PEER_ACTIONS = sa.select(
    r.action_batch, r.action_tier, r.action_state, r.action_key, r.action_theory, r.action_last_claimed,
    _action_checkout.label("checkout"), _action_mark.label("check_mark"), _marked_claimable,
    sa.select(r.batch_ahead_cap.is_not(None)).where(r.batch_id == r.action_batch)
    .correlate(r.actions).scalar_subquery().label("ahead_batch"),
).where(
    r.action_batch == sa.any_(
        sa.func.array(sa.select(r.batch_id).where(r.batch_state == "running", r.batch_id != sa.bindparam("batch_id")).scalar_subquery())
    ),
)
_UNCLAIMED_BUILD = sa.and_(r.action_class == "build", r.action_state.in_(("waiting", "ready")))
# The boolean test keeps PG17 from choosing a fleet-wide scan of the state-first partial index.
PEERS = _PEER_ACTIONS.where(
    _UNCLAIMED_BUILD.is_(True),
    r.action_key == sa.bindparam("input_key"),
    r.action_spec == sa.bindparam("spec_sha256"),
)
REVOKED_PEERS = _PEER_ACTIONS.where(
    _UNCLAIMED_BUILD, sa.tuple_(r.action_key, r.action_spec).in_(sa.bindparam("keys", expanding=True)),
)

MAKE_READY = (
    r.actions.update()
    .where(
        r.action_batch == sa.bindparam("of_batch"),
        r.action_key == sa.any_(sa.bindparam("keys", type_=r.tiers)),
        r.action_state == "waiting",
        r.action_remaining == 0,
    )
    .values(state="ready", ready_at=sa.func.coalesce(r.action_ready, sa.func.statement_timestamp()))
    .returning(
        r.action_key, r.action_tier, r.action_theory, r.action_class.label("action_class"), r.action_last_claimed,
        _action_checkout.label("checkout"), _action_mark.label("check_mark"), _marked_claimable,
    )
)
# Mark done the copies of :keys in batch :batch_id, each with its log of :logs, that no claim took; see
# Coordinator._finish_peers. An earlier local attempt's timings do not describe this completion.
_peer_fields = (
    ("keys", "input_key"), ("logs", "log"), ("proof_attempts", "proof_attempt"),
    ("heap_keys", "heap_key"), ("outputs", "outputs"), ("proof_receipts", "proof_receipt"), ("timings", "timings"),
)
_peer = sa.func.unnest(
    *(sa.bindparam(param, type_=sa.ARRAY(r.string)) for param, _ in _peer_fields)
).table_valued(*(column for _, column in _peer_fields)).render_derived().c
_peer_receipt = sa.cast(_peer.proof_receipt, postgresql.JSONB())
_peer_lease = sa.func.jsonb_extract_path_text(_peer_receipt, "lease", type_=r.string)
_peer_source_display = sa.case(
    (_peer_lease.is_not(None), r.proof_source_display(
        _peer_lease,
        sa.func.jsonb_extract_path(_peer_receipt, "source"),
        sa.func.jsonb_extract_path_text(_peer_receipt, "toolchain_exact", type_=r.string),
    )),
    else_=_empty_display,
)
FINISH_PEERS = (
    r.actions.update()
    .where(
        r.action_batch == sa.bindparam("of_batch", type_=r.uuid),
        r.action_key == _peer.input_key,
        r.action_state.in_(("waiting", "ready")),
    )
    .values(
        state="done", log_sha256=_peer.log, last_failure=None, failure_detail=None, display_log=None,
        timings=sa.cast(_peer.timings, postgresql.JSONB()),
        display_timings=sa.func.coalesce(r.action_display_timings, _empty_display)
        .op("-")(postgresql.array(["proof_attempt", "proof_lease", "deps_heap", "heap_key", "outputs", "scan_log"], type_=r.string))
        .op("||")(sa.func.jsonb_strip_nulls(sa.func.jsonb_build_object(
            "proof_attempt", _peer.proof_attempt, "heap_key", _peer.heap_key,
            "outputs", sa.cast(_peer.outputs, postgresql.JSONB()),
        )))
        .op("||")(_peer_source_display),
    )
    .returning(r.action_key)
)

COMPLETE_ACTION = sa.text("""
UPDATE actions SET
    log_sha256 = CASE WHEN CAST(:failed AS boolean) THEN COALESCE(:log, log_sha256) ELSE :log END,
    last_failure = :failure, failure_detail = :detail,
    timings = CAST(CAST(:timings AS text) AS jsonb), finished_at = now(), display_log = :log_inline,
    display_timings = (coalesce(CASE WHEN CAST(:failed AS boolean) AND :log IS NULL THEN display_timings
                                     ELSE display_timings - 'scan_log' END, '{}'::jsonb) - 'heap_key' - 'outputs')
        || jsonb_strip_nulls(jsonb_build_object('deps_heap', CAST(:deps_heap AS text), 'heap_key', CAST(:heap_key AS text),
                                                'outputs', CAST(:outputs AS jsonb), 'scan_log', CAST(:scan_log AS jsonb)))
WHERE batch_id = :batch_id AND input_key = :input_key
""")

KEEP_REVOKED_LOG = sa.text("""
UPDATE actions SET log_sha256 = COALESCE(:log, log_sha256),
    display_log = CASE WHEN :log IS NULL THEN display_log END,
    timings = CASE WHEN state = 'cancelled' THEN CAST(CAST(:timings AS text) AS jsonb) ELSE timings END,
    display_timings = coalesce(CASE WHEN state = 'cancelled' THEN
        (coalesce(CASE WHEN :log IS NULL THEN display_timings ELSE display_timings - 'proof_attempt' - 'scan_log' END, '{}'::jsonb)
            - 'heap_key')
        || jsonb_strip_nulls(jsonb_build_object('deps_heap', CAST(:deps_heap AS text), 'heap_key', CAST(:heap_key AS text)))
        WHEN :log IS NULL THEN display_timings ELSE display_timings - 'proof_attempt' - 'scan_log' END, '{}'::jsonb)
        || jsonb_strip_nulls(jsonb_build_object('scan_log', CAST(:scan_log AS jsonb)))
WHERE batch_id = :batch_id AND input_key = :input_key AND spec_sha256 = :spec
""")


_lease_token = sa.bindparam("token", type_=r.uuid)
LEASE_BATCH = sa.select(r.lease_batch, r.lease_key, r.call_lease.label("call_work")).where(r.lease_token == _lease_token)
RENEW_LEASE = (
    r.leases.update()
    .where(
        r.lease_token == _lease_token,
        r.lease_expiry > sa.func.now(),
        r.call_lease == sa.bindparam("call_work", type_=sa.Boolean()),
    )
    .values(expires_at=sa.func.now() + sa.func.make_interval(0, 0, 0, 0, 0, 0, sa.bindparam("lease")))
    .returning(r.lease_worker, r.lease_expiry)
)
_ending_lease = r.leases.delete().where(r.lease_token == _lease_token).returning(
    r.lease_key, r.lease_worker, r.lease_expiry, r.call_lease.label("call_work")
)
GIVE_BACK_LEASE = _ending_lease.where(r.lease_expiry > sa.func.now())
EXPIRE_LEASE = _ending_lease.where(r.lease_expiry <= sa.func.now())

# Lock a built action :key of batch :batch_id and its children, in key order, returning nothing. A build's result holds
# its batch only shared (see Coordinator.complete), so builds of one batch finish at once: each takes every action
# row it writes in this one statement and in one order, so no two wait on each other, a child claimed ahead included.
# Concurrent completions then decrement the child's dependency count under the same row lock.
# Keys read by edges_parent; each row probed by primary key, the batch hidden from the planner as in
# CLAIM_AHEAD_ACTION, since a batch inserted since the last statistics would have it read the whole batch.
LOCK_BUILT = sa.text("""
SELECT 1 FROM unnest(ARRAY[CAST(:key AS text)] || ARRAY(
    SELECT input_key FROM edges WHERE batch_id = :batch_id AND parent_key = :key
)) AS k(input_key)
JOIN actions a ON a.batch_id = (SELECT CAST(:batch_id AS uuid)) AND a.input_key = k.input_key
ORDER BY a.input_key FOR UPDATE OF a
""")

# A batch's first unfinished action, in the order of actions_unfinished_by_batch; see FINISH_IF_DONE.
FIRST_UNFINISHED = sa.text(
    "SELECT input_key FROM actions WHERE batch_id = :id AND state IN ('waiting', 'ready', 'running') "
    "ORDER BY input_key LIMIT 1"
)
# The running batches FINISH_IF_DONE would end, which a build's result left running when the coordinator stopped
# between the result's commit and the finish that follows it.
FINISHED_RUNNING = sa.text(
    "SELECT id FROM batches b WHERE state = 'running' AND failure IS NULL "
    "AND check_mark IS DISTINCT FROM :call_batch_mark AND (SELECT input_key FROM actions "
    "WHERE batch_id = b.id AND state IN ('waiting', 'ready', 'running') ORDER BY input_key LIMIT 1) IS NULL"
).bindparams(call_batch_mark=CALL_BATCH_MARK)

_requested_peaks = sa.func.unnest(
    sa.bindparam("packages", type_=sa.ARRAY(r.string)),
    sa.bindparam("names", type_=sa.ARRAY(r.string)),
).table_valued("package", "theory").render_derived()
_peak_profile = r.peak_profile == sa.bindparam("hint_profile")
_peak_keys = sa.tuple_(r.peak_package, r.peak_theory).in_(
    sa.select(_requested_peaks.c.package, _requested_peaks.c.theory)
)
_peak_stale = r.peak_updated_at < sa.func.now() - sa.bindparam("refresh_age", type_=sa.Interval())
SUBMIT_PEAK_HINTS = sa.select(
    r.peak_package, r.peak_theory, r.peak_rss_mb, _peak_stale.label("stale"),
).where(_peak_profile, _peak_keys)

_refreshable_peaks = (
    sa.select(r.peak_package, r.peak_theory)
    .where(_peak_profile, _peak_keys, _peak_stale)
    .order_by(r.peak_package, r.peak_theory)
    .with_for_update(skip_locked=True)
    .cte("refreshable")
)
REFRESH_PEAK_HINTS = (
    r.peak_hints.update()
    .where(
        _peak_profile,
        r.peak_package == _refreshable_peaks.c.package,
        r.peak_theory == _refreshable_peaks.c.theory,
    )
    .values(updated_at=sa.func.now())
)

PEAK_COVERED = sa.text(
    "SELECT peak_rss_mb >= :peak FROM peak_hints WHERE package = :package AND theory = :theory AND profile = :profile"
)
# Lower a theory's peak hint that places it on the high tier to :peak; see Coordinator._record_peak.
LOWER_PEAK = sa.text(
    "UPDATE peak_hints SET peak_rss_mb = :peak, updated_at = now() "
    "WHERE package = :package AND theory = :theory AND profile = :profile AND peak_rss_mb >= :standard_tier_mb"
)
RAISE_PEAK = sa.text(
    "INSERT INTO peak_hints (package, theory, profile, peak_rss_mb) "
    "VALUES (:package, :theory, :profile, :peak) "
    "ON CONFLICT (package, theory, profile) DO UPDATE "
    "SET peak_rss_mb = GREATEST(peak_hints.peak_rss_mb, :peak), updated_at = now()"
)

# End a running batch that has no unfinished action left: done, or failed with its failed builds. Run after every
# completion, so the check is one entry of actions_unfinished_by_batch however many actions the batch finished. It looks
# for the batch's first unfinished action in the index's order rather than for any: with no order asked for, the
# database scans the table for one whenever unfinished actions look common, and reads every row a batch near its end
# finished. A batch the deadline failed (``fail_overdue``) waits for its workers' logs, not for this.
FINISH_IF_DONE = sa.text(
    "UPDATE batches SET ended_at = statement_timestamp(), (state, failure) = (SELECT "
    "CASE WHEN count(*) = 0 THEN 'done' ELSE 'failed' END, "
    "string_agg(theory || ': ' || COALESCE(last_failure, 'internal') || "
    "COALESCE(': ' || failure_detail, ''), '; ' ORDER BY theory, input_key) "
    "FROM actions WHERE batch_id = :id AND class = 'build' AND state = 'failed') "
    "WHERE id = :id AND state = 'running' AND failure IS NULL AND (SELECT input_key FROM actions "
    "WHERE batch_id = :id AND state IN ('waiting', 'ready', 'running') ORDER BY input_key LIMIT 1) IS NULL"
)

# The unfinished actions by state, tier and class, for the queue counts, and only the ready and running ones, which
# are all burst demand needs: the scale check runs every sweep, and waiting actions can outnumber the others many
# times over. Literal states match the predicates of actions_unfinished_by_batch and actions_active.
# Both also count the running actions claimed ahead that wait for a parent (WAITING_AHEAD), as state ``ahead``, for
# burst_demand: they hold a worker but no burst worker should start for them alone. Not those that published their
# outline or start on their parents' outlines: they work while their parents finish.
# Both also count, as state ``claimable``, the ready builds a claim could take, for the deferral of claims
# (Coordinator._defers): one per key and spec, as single-flight leases those once, and none another batch's live
# lease holds back, as CLAIM_ACTION takes none.
_check_hold = sa.column("held", sa.Boolean())
_check_ready_at = sa.column("ready_at", r.ts)
_check_keys = sa.func.unnest(
    sa.cast(sa.bindparam("check_batches"), postgresql.ARRAY(r.uuid)),
    sa.cast(sa.bindparam("check_keys"), postgresql.ARRAY(r.string)),
    sa.cast(sa.bindparam("held"), postgresql.ARRAY(_check_hold.type)),
    sa.cast(sa.bindparam("check_ready_at"), postgresql.ARRAY(r.ts)),
).table_valued(r.action_batch, r.action_key, _check_hold, _check_ready_at).render_derived(name="keys")
_check_expected = r.alias_column(_check_keys, _check_ready_at)
_observed_check = (
    sa.select(
        r.action_tier,
        sa.case(
            (_check_expected.is_not(None), _action_claimable.is_not_distinct_from(_check_expected)),
            else_=r.alias_column(_check_keys, _check_hold),
        ).label("held"),
    )
    .where(
        r.action_batch == r.alias_column(_check_keys, r.action_batch),
        r.action_key == r.alias_column(_check_keys, r.action_key),
        r.action_state == sa.literal_column("'ready'"),
    )
    .correlate(_check_keys)
    .offset(sa.literal_column("0"))
    .lateral("a")
)
_tracked_checks = (
    sa.select(_check_keys.c.batch_id, _check_keys.c.input_key, _observed_check.c.tier, _observed_check.c.held)
    .select_from(_check_keys.join(_observed_check, sa.true()))
    .compile(dialect=postgresql.dialect(paramstyle="named"))
)
TRACKED_CHECKS = f"WITH tracked AS ({_tracked_checks}) "
COUNT_CLAIMABLE = (
    "SELECT 'claimable', c.tier, c.class, false, count(DISTINCT (c.input_key, c.spec_sha256)) FROM actions c "
    "WHERE c.state = 'ready' AND c.class = 'build' "
    "AND (c.batch_id, c.input_key) NOT IN (SELECT batch_id, input_key FROM tracked WHERE held) "
    f"AND (c.input_key, c.spec_sha256) NOT IN {LEASED_SPECS} GROUP BY c.tier, c.class"
)
OBSERVED_CHECKS = (
    "UNION ALL SELECT 'tracked', tier, 'build', false, held::int, batch_id, input_key FROM tracked"
)
_work_by_batch = (
    sa.select(r.action_batch, r.action_state, r.action_tier, r.action_class.label("action_class"),
              sa.func.count().label("n"))
    .where(r.action_state.in_(sa.bindparam(
        "unfinished_states", ("waiting", "ready", "running"), expanding=True, literal_execute=True,
    )))
    .group_by(r.action_batch, r.action_state, r.action_tier, r.action_class)
    .subquery("work")
)
# Probe batch attributes once per subtotal. OFFSET 0 also avoids hashing retained batches under skewed statistics.
_call_batch_mark = sa.bindparam("call_batch_mark", CALL_BATCH_MARK, type_=r.string)
_batch_priority = (
    sa.select((r.batches.c.priority > sa.literal(0, literal_execute=True)).label("prioritized"))
    .where(
        r.batch_id == _work_by_batch.c.batch_id,
        sa.or_(
            r.batch_mark.is_distinct_from(_call_batch_mark),
            _work_by_batch.c.state == sa.literal("running", literal_execute=True),
        ),
    )
    .correlate(_work_by_batch)
    .offset(sa.literal(0, literal_execute=True))
    .lateral("batch")
)
_work_groups = (_work_by_batch.c.state, _work_by_batch.c.tier, _work_by_batch.c.action_class, _batch_priority.c.prioritized)
_unfinished_totals = (
    sa.select(*_work_groups, sa.cast(sa.func.sum(_work_by_batch.c.n), sa.BigInteger).label("n"))
    .select_from(_work_by_batch.join(_batch_priority, sa.true()))
    .group_by(*_work_groups)
    .compile(dialect=postgresql.dialect(paramstyle="named"), compile_kwargs={"render_postcompile": True})
)
COUNT_UNFINISHED = sa.text(
    TRACKED_CHECKS
    + "SELECT counts.*, NULL::uuid AS batch_id, NULL::text AS input_key FROM ("
    f"{_unfinished_totals} "
    "UNION ALL SELECT 'ahead', a.tier, a.class, b.priority > 0, count(*) FROM actions a "
    f"JOIN batches b ON b.id = a.batch_id WHERE {WAITING_AHEAD.format(w='a')} "
    "GROUP BY a.tier, a.class, b.priority > 0 "
    f"UNION ALL {COUNT_CLAIMABLE}) counts "
    + OBSERVED_CHECKS
).bindparams(_call_batch_mark)
COUNT_ACTIVE = sa.text(
    TRACKED_CHECKS
    + "SELECT counts.*, NULL::uuid AS batch_id, NULL::text AS input_key FROM ("
    "SELECT state, tier, class AS action_class, false AS prioritized, count(*) AS n FROM actions "
    "WHERE state IN ('ready', 'running') GROUP BY state, tier, class "
    "UNION ALL SELECT 'ahead', w.tier, w.class, false, count(*) FROM actions w "
    f"WHERE {WAITING_AHEAD.format(w='w')} GROUP BY w.tier, w.class "
    f"UNION ALL {COUNT_CLAIMABLE}) counts "
    + OBSERVED_CHECKS
)
BURST_DEMAND = sa.text(
    "SELECT at, workers FROM burst_demand "
    "WHERE at >= CAST(:now AS timestamptz) - make_interval(secs => :hold) ORDER BY at"
)
