"""Scheduling state of remote holbuild builds: batches, their DAG, leases and retries, over Postgres.

Done means the action's key is in the remote cache's ``/ac/``; Postgres holds no result pointers. Lock order
is a batch row first, then its actions and leases, so a completion, an expiry and a cancel never deadlock.
"""

import asyncio
import contextlib
import functools
import graphlib
import heapq
import json
import logging
import random
import shlex
import time
from collections import Counter, defaultdict, deque
from collections.abc import AsyncIterator, Awaitable, Callable, Collection, Iterable, Iterator
from contextvars import ContextVar
from dataclasses import dataclass, field, replace
from datetime import UTC, datetime, timedelta
from typing import Any, Literal, NamedTuple
from uuid import UUID, uuid4

import asyncpg
import httpx
import sqlalchemy as sa
from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine

from remote_exec.cache import cache_nodes, node_identity, ranked_nodes
from remote_exec.formats import PHASE_FIELDS, AheadParent, Batch, Result, WorkerKind

from . import records, sql
from .database import BatchTurns, create_database_engine
from .holds import CheckRouting, Holds, publication_cap
from .hosts import HOST_REPORT_SECONDS, RESULT_ROOM_TTL, FinishingAction, HostLease, HostTracker, revoked_room_ttl
from .locality import LocalityIndex, theory_key
from .spans import TURNAROUND_SECONDS
from .summary import CheckSummary, summarize
from .models import (
    INFRA_FAILURES, MAX_LEASE_HOSTS, RAN_FAILURES,
    Settings, Amount as Amount, PhaseSeconds as PhaseSeconds,
    ActionStatus, BatchStatus, LocalityCounts, QueueCounts, QueueStatus, ScaleRun,
    Hint, Hold, HostReport, HostStatus, MemoryAttempt, MissingInputResolution, Quarantine as Quarantine,
    PhaseReport, PhaseTotals, Publication, PublicationEnd,
    Claim, ClaimCtx, ClaimObservation, Claimed, Priority, RankEntry, Ranking, ReadyCheck,
    AheadRead, Outranking,
    Competitor, Contention,
)

__all__ = [
    "ActionStatus",
    "Coordinator",
    "CheckSummary",
    "DATABASE_UNAVAILABLE",
    "HostReport",
    "PhaseReport",
    "ResultMismatch",
    "Settings",
    "is_auth_failure",
]

logger = logging.getLogger(__name__)
# Under uvicorn's own logger, which uvicorn sends to stderr at INFO, as app.py's request summary.
claims_logger = logging.getLogger("uvicorn.claims")
# Each memory failure's attempt, and what became of the retries; see _log_memory.
memory_logger = logging.getLogger("uvicorn.memory")
deadlines_logger = logging.getLogger("uvicorn.deadlines")
scaling_logger = logging.getLogger("uvicorn.scaling")

CLAIM_RECHECK_SECONDS = 5  # how often a waiting claim looks for actions another coordinator process made ready
# How long a cache entry found is taken to still be there without asking the cache again.
IN_CACHE_TRUST_SECONDS = 60
# How many requests a release has in flight to the cache at once. At most two releases run at once (a pass over every
# batch and one of single batches), so together they stay within the cache client's 100 connections.
RELEASE_CACHE_CHECKS = 48
# Transactions a release pass holds at once, so a pass over many batches leaves pooled connections to the rest.
RELEASE_TRANSACTIONS = 8
RELEASE_SLOW_SECONDS = 5.0  # a release pass that takes this long is logged

# A statement, or a transaction left idle, that runs longer than this is ended by the database, so one stuck
# query can't hold a connection, or the locks it took, for good.
DATABASE_STATEMENT_TIMEOUT_S = 60
DATABASE_STATEMENT_TIMEOUT = f"{DATABASE_STATEMENT_TIMEOUT_S}s"

# A scale command that runs longer than this is killed, so it can't stall the sweep.
SCALE_CMD_TIMEOUT_S = 60

# Preserve the default hold for older coordinators sharing the database.
BURST_DEMAND_MIN_RETENTION_S = 900.0

# A worker with no lease that isn't claiming counts as a free slot of its host on the scale-in line (see
# Coordinator._kept_hosts) for this long after it was last seen, as one does between a result and its next claim.
# The exec-action phases that say which checkpoint an attempt resumed from: none, the deps heap, a context
# checkpoint or a failed prefix, at which boundary and step.
RESUME_PHASES = ("resdepsn", "resctxn", "resfpn", "resboundary", "resstepn")
RESUME_KINDS = tuple(zip(reversed(RESUME_PHASES[:3]), ("failed_prefix", "context", "deps"), strict=True))


def saved_state(result: Result) -> bool:
    ran = result.status != "failed" or result.failure in RAN_FAILURES
    host_memory = result.failure == "memory" and result.memory_cause != "poly-out-of-store"
    prefix = result.status == "failed" and result.input_key is not None
    return ran and not host_memory and result.checkpoint_saves and (
        prefix or (result.checkpoint_target and result.status != "cached")
    )


def resume_kind(result: Result) -> str:
    timings = result.timings or {}
    return next((kind for name, kind in RESUME_KINDS if timings.get(name, 0) > 0), "none")


# Running batches whose missing inputs the coordinator remembers at most, the oldest forgotten first.
MAX_MISSING_BATCHES = 1_000
# The queue sums the phase reports of workers' last this many seconds; at most MAX_PHASE_REPORTS are kept.
# How many entries of a claim's band locality looks past the head, also the most times a batch may be passed over.
LOCALITY_WINDOW = 8
# Claim contention lines (see Coordinator._contention): a claimed build of a positive critical depth ready this
# long, a deeper candidate of another batch passed over (once per batch and tier this often), and this share of the
# claims another batch's candidate contested, so a replay of the lines has a denominator.
CONTENTION_WAIT_SECONDS = 15.0
CONTENTION_SAMPLE = 0.01
# At most this many contention lines read their batches' waiting-ahead counts at once, each on a connection of its
# own, so the lines take few of the connections claims need; more are logged without them.
CONTENTION_PENDING = 4

PHASE_WINDOW_SECONDS = 600
MAX_PHASE_REPORTS = 100_000


class ScaleCommandError(RuntimeError):
    """The scale command failed or timed out."""


# What a read raises while the database is out of reach or overloaded: no pooled connection came free, a statement
# timed out or lost its connection (wrapped by SQLAlchemy), or a new connection failed to open (not wrapped).
DATABASE_UNAVAILABLE = (sa.exc.TimeoutError, sa.exc.DBAPIError, asyncpg.PostgresError, asyncpg.InterfaceError, OSError)


class ResultMismatch(ValueError):
    """A result record for another action than the one its attempt token leases."""


def burst_demand(counts: QueueCounts, warm_workers: int, max_burst_workers: int, run_slots: int = 30) -> int:
    """Burst workers the queue needs now: every ready or running action beyond the warm workers, and at least
    one per high-tier action, since warm workers are standard-tier. Runs contribute at most ``run_slots``
    in each term; the total is at most ``max_burst_workers``.

    Actions waiting ahead of their parents count apart, one burst worker each: only burst workers load ahead, so
    warm workers never take them, and the burst workers holding them must not be scaled in while a narrow point
    of the DAG leaves no ready work."""
    ready = counts.ready_standard + counts.ready_high
    running = counts.running_standard + counts.running_high
    runs = counts.ready_run + counts.running_run
    ahead = counts.waiting_ahead_standard + counts.waiting_ahead_high
    active = ready + running - ahead - runs + min(run_slots, runs)
    high = (
        counts.ready_high + counts.running_high - counts.waiting_ahead_high
        - counts.high_run + min(run_slots, counts.high_run)
    )
    demand = max(0, active - warm_workers, high) + ahead
    return min(demand, max_burst_workers)


def _burst_demand_window(down_hold_s: float, up_hold_s: float) -> float:
    return 2 * (down_hold_s + up_hold_s)


def held_target(
    samples: Iterable[tuple[datetime, int]],
    now: datetime,
    *,
    down_hold_s: float,
    up_hold_s: float,
    free_workers: int,
    cap: int,
    live_slots: Iterable[tuple[datetime, int]] = (),
) -> int:
    """Replay time-ordered demand. Only sustained demand can raise the target beyond the free or held workers, or
    the burst slots the time-ordered ``live_slots`` gave from each time on (see HostTracker.live_burst_slots): each
    sample is admitted with the slots of its own time, so slots that shrink later don't take back a target admitted
    within the scale-down hold."""
    down_hold = timedelta(seconds=down_hold_s)
    down_since = now - down_hold
    if up_hold_s <= 0:
        most_recent_peak = max((workers for at, workers in samples if down_since <= at <= now), default=0)
        return min(cap, max(0, most_recent_peak))

    up_hold = timedelta(seconds=up_hold_s)
    start = now - timedelta(seconds=_burst_demand_window(down_hold_s, up_hold_s))
    history = [(at, workers) for at, workers in samples if start <= at <= now]
    # Rolling extrema in linear time. Keep the latest raw sample at or before the up-hold boundary:
    # its demand still applies at that edge, even if there was no sample exactly at the edge.
    raw_min: deque[int] = deque()
    effective_max: deque[tuple[datetime, int]] = deque()
    first = 0
    slots_since = iter(live_slots)
    slots, upcoming = 0, next(slots_since, None)
    for index, (at, workers) in enumerate(history):
        while upcoming is not None and upcoming[0] <= at:
            slots, upcoming = upcoming[1], next(slots_since, None)
        since = at - up_hold
        while first < index and history[first + 1][0] <= since:
            first += 1
        while raw_min and raw_min[0] < first:
            raw_min.popleft()
        while raw_min and history[raw_min[-1]][1] >= workers:
            raw_min.pop()
        raw_min.append(index)
        sustained = history[raw_min[0]][1] if history[first][0] <= since else 0

        while effective_max and effective_max[0][0] < at - down_hold:
            effective_max.popleft()
        held = effective_max[0][1] if effective_max else 0
        effective = min(max(0, workers), max(free_workers, slots, held, sustained), cap)
        while effective_max and effective_max[-1][1] <= effective:
            effective_max.pop()
        effective_max.append((at, effective))

    return next((workers for at, workers in effective_max if at >= down_since), 0)


def dag_priorities(keys: list[str], edges: list[tuple[str, str]]) -> dict[str, Priority]:
    """The priority of each of ``keys`` in the DAG of ``edges``, ``(input_key, parent input_key)`` pairs.

    Raises graphlib.CycleError when the edges form a cycle, a self-edge included.
    """
    children: dict[str, set[str]] = {key: set() for key in keys}
    for child, parent in edges:
        children[parent].add(child)
    bit = {key: 1 << index for index, key in enumerate(keys)}
    depth: dict[str, int] = {}
    descendants: dict[str, int] = {}  # a bitset of ``bit``s
    # With each action's children as its predecessors, the order visits children before their parents.
    for key in graphlib.TopologicalSorter(children).static_order():
        depth[key] = max((depth[c] + 1 for c in children[key]), default=0)
        descendants[key] = 0
        for c in children[key]:
            descendants[key] |= bit[c] | descendants[c]
    return {key: Priority(depth[key], descendants[key].bit_count()) for key in keys}


def is_auth_failure(error: BaseException) -> bool:
    """Whether ``error``, or an error it wraps, is the database refusing the coordinator's credentials."""
    seen: BaseException | None = error
    while seen is not None:
        if isinstance(seen, asyncpg.InvalidAuthorizationSpecificationError):
            return True
        seen = seen.__cause__ or getattr(seen, "orig", None)
    return False


# The most candidates of a batch CLAIM_AHEAD_ACTION checks at once, the best of the shared read: its cost grows with
# their edges, under the batch's lock.
AHEAD_CLAIM_KEYS = 32


_NEVER = datetime.min.replace(tzinfo=UTC)  # the last claim of a batch never claimed from, for ordering


class _BuildSelection(NamedTuple):
    entry: RankEntry
    passed: tuple[UUID, str] | None
    only_held: bool
    competitor: Competitor | None
    chosen: tuple[int, bool]


@dataclass(frozen=True)
class _BuildAttempt:
    row: Claimed | None = None
    held_until: float | None = None
    stopped: RankEntry | None = None
    needs_connection: bool = False


class _RankingRead(NamedTuple):
    ranking: Ranking
    published: bool


class ClaimRank(NamedTuple):
    """How a waiting claim ranks for wakes and deferral, least first: standard work packs onto warm workers first,
    then reported hosts of lower rank, then fuller burst hosts, so a partly drained one loses work to full ones and
    empties, then hosts in a stable order."""

    burst: bool  # the claim takes high work first
    unhosted: bool
    host_rank: int
    emptier: int  # a burst host's live workers, negated
    host_id: str


class Wake(NamedTuple):
    tier: str
    ahead: bool
    batch_id: UUID | None = None
    theory: str | None = None
    ready: int = 1
    leases_at_dispatch: int = 0
    check: ReadyCheck | None = None



class ClaimWaiter(NamedTuple):
    tiers: list[str]
    rank: ClaimRank
    wake: asyncio.Future[Wake | None]
    ahead: bool
    worker: str = ""
    kind: WorkerKind = "ordinary"


class LockedBuild(NamedTuple):
    row: sa.Row[Any]
    check_at: datetime | None = None


def _claim_rank(tiers: list[str], host_id: str | None, host_rank: int = 0, workers: int = 0) -> ClaimRank:
    """The rank of a claim of ``tiers`` from ``host_id`` of ``host_rank``, which runs ``workers`` live workers."""
    burst = tiers[0] != "standard"
    return ClaimRank(burst, host_id is None, host_rank, -workers if burst else 0, host_id or "")


@dataclass(eq=False)
class _PackingRead:
    number: int
    tracked: dict[tuple[UUID, str], ReadyCheck]
    excluded: set[tuple[UUID, str]]
    observed: set[tuple[UUID, str]] = field(default_factory=set)
    held: Counter[str] = field(default_factory=Counter)
    leased: Counter[str] = field(default_factory=Counter)


@dataclass(eq=False)
class _CheckWakeRead:
    retired: set[tuple[UUID, str]] = field(default_factory=set)
    closed: set[UUID] = field(default_factory=set)

    def allows(self, batch_id: UUID, input_key: str, *, marked: bool) -> bool:
        return not marked or (batch_id not in self.closed and (batch_id, input_key) not in self.retired)


@dataclass
class _QueueEffects:
    builds: set[records.BuildRelease] = field(default_factory=set)
    revoked: dict[UUID, datetime | None] = field(default_factory=dict)
    closed: set[UUID] = field(default_factory=set)
    terminal: set[tuple[UUID, str]] = field(default_factory=set)
    unready: set[tuple[UUID, str]] = field(default_factory=set)
    refusals: dict[tuple[UUID, str], str] = field(default_factory=dict)


class Coordinator:
    """Owns the database engine and the cache client; every rule of the coordinator lives here."""

    def __init__(self, engine: AsyncEngine, cache: httpx.AsyncClient, settings: Settings) -> None:
        self.engine = engine
        self.cache = cache
        self.settings = settings
        self.cache_nodes = cache_nodes(settings.cache_url)
        self.clock: Callable[[], datetime] = lambda: datetime.now(UTC)
        self._queue_effects: ContextVar[_QueueEffects] = ContextVar("queue_effects")
        self.scaler: ScaleRun | None = None  # the scale command's last run
        self.scale_lock = asyncio.Lock()
        self._claimable_since: datetime | None = None
        self._shadowed_deadlines: set[UUID] = set()
        self.scale_pending = False
        self.scale_task: asyncio.Task[None] | None = None
        # How many actions this process's release has made ready, and waiting claims' tiers, rank, wake (the tier
        # and whether it was for a claim ahead) and whether they may claim ahead, oldest first (the tie-breaker
        # within a host); see claim.
        self.made_ready = 0
        self.ordinary_ready: Counter[str] = Counter()
        self.waiting_for_room: dict[str, int] = {}  # free slots already announced to ordinary waiters
        self.check_ready: Counter[str] = Counter()
        self.claim_waiters: list[ClaimWaiter] = []
        self.claiming: Counter[tuple[str, str]] = Counter()  # the claims under way, by host and worker
        self.ahead_workers: set[tuple[str, str]] = set()  # the workers, by host, whose last claim could claim ahead
        self.rankings: dict[tuple[str, ...], Ranking] = {}  # the build claims' shared rankings, by tiers
        self.ranking_reads: dict[tuple[str, ...], asyncio.Task[_RankingRead]] = {}
        self.run_admission = asyncio.Lock()  # wait before checkout; the DB advisory lock still spans replicas
        # When a run claim of (tiers, slots) last found none to take: every claim asks, so a "no" is reused for as
        # long as a ranking read is, until a run is made ready or a run lease ends (_runs_changed).
        self.no_runs: dict[tuple[tuple[str, ...], int], float] = {}
        self.runs_changed = 0  # how many times _runs_changed ran, so a "no" read across one isn't kept
        self.rankings_forgotten = 0  # how many times _forget_rankings dropped one, so reads begun before keep none
        # The claims ahead's shared read, the lock its readers take, and how many times _ahead_changed outdated it.
        self.ahead_read: AheadRead | None = None
        self.ahead_lock = asyncio.Lock()
        self.ahead_changes = 0
        self.batch_turns = BatchTurns(settings)
        # When each cache entry was last found, the checks of the cache under way, and how many times
        # input-missing results forgot both; see _in_cache.
        self.found_in_cache: dict[str, float] = {}
        self.cache_checks: dict[str, asyncio.Task[bool | None]] = {}
        self.cache_forgotten = 0
        # The batches whose releases were asked for and not yet started, None for every batch, and the tasks that
        # run them, one for every batch's and one for single batches'; see request_release.
        self.release_pending: set[UUID | None] = set()
        self.releasers: dict[bool, asyncio.Task[None]] = {}
        self.unheld_releases: dict[UUID, asyncio.Task[None]] = {}
        # The copies other batches' workers built that releases are to mark done, by batch and key, with the
        # builder's log and whether the copy's batch loads ahead; see complete. Claims here pass over them meanwhile.
        self.peers_done: dict[UUID, dict[str, tuple[str | None, bool]]] = {}
        self.hosts = HostTracker(settings.checks_above_base_per_32)
        # Also in memory, oldest first: each action's latest attempt that failed for memory, while it is retried, and
        # how many retries the shadow rule would have withheld (see _log_memory). Only logged: no retry depends on them.
        self.memory_attempts: dict[tuple[UUID, str], tuple[int, MemoryAttempt]] = {}
        self.memory_withheld = 0
        # The attempt tokens of the leases whose action published its outline (see outlined), oldest first.
        self.outlined_tokens: dict[UUID, None] = {}
        # Per running batch, oldest first, the inputs each of its actions last found missing that the batch doesn't
        # rebuild itself, for a resubmission to name those of its unfinished ones (see _also_missing). Ones lost to a
        # restart or another replica only leave that resubmission naming fewer.
        self.missing_inputs: dict[UUID, dict[str, list[str]]] = {}
        # Live burst slots sampled over the demand replay window, oldest first.
        self.live_slots: deque[tuple[datetime, int]] = deque()
        self.shadow_demands: dict[tuple[datetime, int], int] = {}
        self.locality_index = LocalityIndex()
        self.holds = Holds()
        self.check_routes: dict[tuple[UUID, str], CheckRouting] = {}
        self.check_timers: dict[tuple[UUID, str], asyncio.TimerHandle] = {}
        # First expired hold for each last host, until the host next claims a build.
        self.last_missed: dict[str, float] = {}
        self.passed_over: dict[tuple[UUID, str], int] = {}
        # When the claim contention line last logged a batch and tier passed over; see _contention.
        self.contention_logged: dict[tuple[UUID, str], float] = {}
        self.contention_logs: set[asyncio.Task[None]] = set()  # lines reading their counts; see _log_contention
        self.ready_builds = 0
        self.ready_high = 0  # high-tier builds ready at that count
        # Of the builds of each tier ready at that count, those a claim could take, less those this process leased
        # since (see _defers).
        self.claimable: dict[str, int] = {}
        self.leased: Counter[str] = Counter()
        self.packing_reads: set[_PackingRead] = set()
        self.check_wake_reads: set[_CheckWakeRead] = set()
        self.packing_sequence = 0
        self.packing_installed = 0
        self.locality = LocalityCounts()
        # The phase reports of the last PHASE_WINDOW_SECONDS, oldest first, and when each came, with their sums by
        # phase, kept as reports come and go: /v1/queue asks for them more often than reports expire. Also in memory.
        self.phase_reports: deque[tuple[datetime, PhaseReport]] = deque()
        self.phase_sums = dict.fromkeys(PHASE_FIELDS, 0.0)
        # The wakes of the event streams following each batch; see watch.
        self.batch_watchers: dict[UUID, set[asyncio.Event]] = {}

    @classmethod
    def from_settings(cls, settings: Settings) -> "Coordinator":
        return cls(
            create_database_engine(settings, DATABASE_STATEMENT_TIMEOUT_S),
            # Every connection stays open between requests, so bursts of them don't each open a new TLS connection;
            # for a minute, where httpx closes them after 5 s (the cache nodes' Caddy keeps them 5 min).
            httpx.AsyncClient(
                timeout=30,
                follow_redirects=True,
                limits=httpx.Limits(max_connections=100, max_keepalive_connections=100, keepalive_expiry=60),
            ),
            settings,
        )

    async def aclose(self) -> None:
        for timer in self.check_timers.values():
            timer.cancel()
        if self.scale_task is not None:
            await self.scale_task
        tasks = [*self.releasers.values(), *self.unheld_releases.values(), *self.contention_logs]
        for task in tasks:
            task.cancel()
        for task in tasks:
            with contextlib.suppress(asyncio.CancelledError):
                await task
        await self.cache.aclose()
        await self.engine.dispose()

    async def submit(
        self, batch: Batch, profile: str, action_class: str = "build", max_heap_mb: int | None = None,
        *, fail_fast: bool = False, priority: int = 0, ahead_cap: int | None = None, batch_id: UUID | None = None,
        checkout: str | None = None, probe: bool | None = None, deadline_s: float | None = None,
    ) -> UUID:
        """Store a batch; its actions without uncached parents become ready. With ``ahead_cap``, up to that many
        of its actions at once may be claimed ahead of their parents; see _claim_ahead.

        The batch is stored under ``batch_id``, a new id if None. A batch already stored under it is kept as it is,
        and its id returned: that is a client's retry of a submission whose answer it never got. A retry that comes
        while the first submission is still storing waits for it. ``checkout`` names the client checkout the batch
        came from. The coordinator uses it to scope the batch's theory locality."""
        batch_id = batch_id or uuid4()
        mark = None
        if action_class == "build" and len(batch.actions) == 1 and probe is not False:
            mark = "client" if probe else "shape"
        parents: defaultdict[str, int] = defaultdict(int)
        for child, _ in batch.edges:
            parents[child] += 1
        dag_priority = dag_priorities([a.input_key for a in batch.actions], batch.edges)
        packages = [a.theory.split(":", 1)[0] for a in batch.actions]
        names = [a.theory.split(":", 1)[1] for a in batch.actions]
        deadline = (
            None if deadline_s is None
            else timedelta(seconds=min(deadline_s, self.settings.batch_deadline_hours * 3600))
        )
        async with self.engine.begin() as conn:
            stored = await conn.scalar(records.store_batch(
                batch_id, profile, max_heap_mb, priority, ahead_cap, checkout, mark,
                fail_fast=fail_fast, running=bool(batch.actions), deadline=deadline,
            ))
            if stored is None:
                logger.warning("batch %s was submitted again; answering with the batch already stored", batch_id)
                return batch_id
            # Retention takes the same key order: heap/index scan order can otherwise deadlock overlapping writes.
            hints = await conn.execute(
                sa.text(
                    "WITH locked AS (SELECT package, theory, profile FROM peak_hints WHERE profile = :profile "
                    "AND (package, theory) IN "
                    "(SELECT * FROM unnest(CAST(:packages AS text[]), CAST(:names AS text[]))) "
                    "ORDER BY package, theory, profile FOR UPDATE) "
                    "UPDATE peak_hints h SET updated_at = now() FROM locked l "
                    "WHERE (h.package, h.theory, h.profile) = (l.package, l.theory, l.profile) "
                    "RETURNING h.package || ':' || h.theory, h.peak_rss_mb"
                ),
                {"profile": profile, "packages": packages, "names": names},
            )
            high = {theory for theory, peak in hints if peak >= self.settings.standard_tier_mb}
            if batch.actions:
                await conn.execute(
                    sa.text(
                        "INSERT INTO actions "
                        "(batch_id, input_key, ac_key, spec_sha256, theory, remaining_deps, state, tier, "
                        "critical_depth, descendant_count, class) "
                        "VALUES (:batch_id, :input_key, :ac_key, :spec, :theory, :remaining, 'waiting', :tier, "
                        ":depth, :descendants, :class)"
                    ),
                    [
                        {
                            "batch_id": batch_id,
                            "input_key": a.input_key,
                            "ac_key": a.ac_key,
                            "spec": a.spec_sha256,
                            "theory": a.theory,
                            "remaining": parents[a.input_key],
                            "tier": "high" if a.theory in high else "standard",
                            "depth": dag_priority[a.input_key].critical_depth,
                            "descendants": dag_priority[a.input_key].descendant_count,
                            "class": action_class,
                        }
                        for a in batch.actions
                    ],
                )
            if batch.edges:
                await conn.execute(
                    sa.text("INSERT INTO edges (batch_id, input_key, parent_key) VALUES (:batch_id, :child, :parent)"),
                    [{"batch_id": batch_id, "child": child, "parent": parent} for child, parent in batch.edges],
                )
            await records.store_inline(conn, batch_id, batch.inline)
            if batch.actions:
                await records.queue_changes(
                    conn, batch_id, records.BATCH_SUBMITTED, [records.QueueChange(batch.actions[0].input_key, "waiting")]
                )
        await self.release(batch_id)
        if batch.actions:
            self.request_scale()
        return batch_id

    async def get(self, batch_id: UUID) -> BatchStatus | None:
        changed = await self.changes(batch_id, 0)
        return None if changed is None else changed[0]

    async def changes(
        self, batch_id: UUID, since: int, held_before: Collection[str] = ()
    ) -> tuple[BatchStatus, int] | None:
        """The batch with only the actions written by transactions numbered ``since`` or later, and the ``since``
        to pass next time; ``since`` 0 gives every action. Every ready build that single-flight holds back behind
        another batch's lease is in it too, changed or not, with ``held_by`` and ``held_since``, and so is each action
        of ``held_before`` (those the caller last read held), so that a hold that ended is read too.

        The next ``since`` is the oldest transaction still running on the server when this one read, so an action
        written by a transaction that commits later is read next time, maybe again. A long transaction anywhere on
        the server holds ``since`` back, so polls reread what changed since it began until it ends.
        """
        async with self.engine.connect() as conn:
            await conn.execution_options(isolation_level="REPEATABLE READ")  # every read sees one snapshot
            batch = (
                await conn.execute(
                    sa.text(
                        "SELECT state, failure, CAST(pg_snapshot_xmin(pg_current_snapshot()) AS text) AS xmin "
                        "FROM batches WHERE id = :id"
                    ),
                    {"id": batch_id},
                )
            ).first()
            if batch is None:
                return None
            rows = list(await conn.execute(sql.CHANGED_ACTIONS, {"batch_id": batch_id, "since": str(since)}))
            held: dict[str, tuple[UUID, datetime | None]] = {}
            for key, held_by, held_since in await conn.execute(sql.HELD_READY_ACTIONS, {"batch_id": batch_id}):
                held.setdefault(key, (held_by, held_since))
            # A hold that starts, changes or ends after an action became ready writes nothing to its row, so the
            # held actions, and those held before, are read again here for a follower to see it.
            unchanged = (held.keys() | set(held_before)) - {row.input_key for row in rows}
            if unchanged:
                rows += await conn.execute(sql.ACTIONS_OF_KEYS, {"batch_id": batch_id, "keys": sorted(unchanged)})
                rows.sort(key=lambda row: (row.theory, row.input_key))
            actions = [
                ActionStatus(
                    *row[:-2],
                    json.loads(row.timings) if row.timings is not None else None,
                    row.log_inline,
                    *held.get(row.input_key, (None, None)),
                )
                for row in rows
            ]
            return BatchStatus(batch_id, batch.state, batch.failure, actions), int(batch.xmin)

    @contextlib.contextmanager
    def watch(self, batch_id: UUID) -> Iterator[asyncio.Event]:
        """An event, set from the start and again after each write of this process to ``batch_id``'s actions or
        state commits, for one follower of the batch to clear before each read of its changes."""
        event = asyncio.Event()
        event.set()
        watchers = self.batch_watchers.setdefault(batch_id, set())
        watchers.add(event)
        try:
            yield event
        finally:
            watchers.discard(event)
            if not watchers:
                del self.batch_watchers[batch_id]

    def _batch_changed(self, batch_id: UUID) -> None:
        for event in self.batch_watchers.get(batch_id, ()):
            event.set()

    async def cancel(self, batch_id: UUID) -> str | None:
        """Cancel a running batch; its leases are revoked, so its workers' heartbeats are refused and their
        completions keep only the logs of the actions they stop."""
        async with self._revoking_transaction(batch_id) as (conn, revoked):
            state = await self._lock_batch(conn, batch_id)
            if state != "running":
                return state
            await self._end_batch(conn, batch_id, "cancelled", None)
        await self._wake_revocation_peers(batch_id, revoked)
        self._refresh_check_wakes()
        self._batch_changed(batch_id)
        return "cancelled"

    async def claim(
        self,
        tiers: list[str],
        worker: str,
        wait_s: float = 0,
        disconnected: Callable[[], Awaitable[bool]] | None = None,
        host_id: str | None = None,
        host_rank: int = 0,
        *,
        ahead: bool = False,
        arrived: datetime | None = None,
        claim_mem_available: int | None = None,
        kind: WorkerKind = "ordinary",
    ) -> Claim | None:
        """Lease work or poll until the deadline, including work another replica released."""
        loop = asyncio.get_running_loop()
        deadline = loop.time() + wait_s
        woken: asyncio.Future[Wake | None] | None = loop.create_future()

        # Keep the host's slot on the scale-in line during both attempts and waits.
        reading = records.ClaimReading(host_id, host_rank, tiers, arrived or self.clock(), claim_mem_available)
        tracking = ClaimObservation(reading)
        claiming = (host_id or "", worker)
        self.claiming[claiming] += 1
        ahead = ahead and kind == "ordinary"
        self.hosts.claim_started(host_id, worker, host_rank, tiers, self.clock(), kind=kind)
        try:
            while True:
                if host_id is not None and (quarantine := self.hosts.quarantine(host_id, self.clock, kind=kind)) is not None:
                    # Quarantined hosts wait outside the claim queue so they cannot delay other waiters.
                    self._pass_wake(woken, reading, ahead=ahead)
                    woken = loop.create_future()
                    now = self.clock()
                    if (
                        quarantine == "failures"
                        and (kind == "ordinary" or not self.hosts.draining(host_id, worker))
                        and self.hosts.probe_due(host_id, now, kind=kind)
                    ):
                        claimed, _ = await self._claim(tiers, ClaimCtx(
                            worker, host_id=host_id, disconnected=disconnected, observation=tracking, kind=kind,
                            failure_probe=True,
                        ))
                        return await self._answer_claim(claimed, disconnected, tracking)
                    remaining = deadline - loop.time()
                    if remaining <= 0:
                        return None
                    await asyncio.sleep(min(remaining, CLAIM_RECHECK_SECONDS))
                    if disconnected is not None and await disconnected():
                        return None
                    continue
                seen = self._claim_generation(kind, host_id, ahead=ahead)
                # Refresh ahead candidates before evaluating the scale-in line.
                read = await self._ahead_candidates() if ahead and self._has_claim_room(host_id, kind, self.clock()) else None
                if read is not None and disconnected is not None and await disconnected():
                    return None
                rank = self._waiter_rank(tiers, host_id, host_rank)
                wake = woken.result() if woken.done() else None
                eligible = self._claim_eligibility(
                    tiers, rank, wake, worker, host_id, disconnected, ahead=ahead, observation=tracking, kind=kind,
                )
                if eligible is None:
                    self._pass_wake(woken, reading, ahead=ahead)
                    woken = None
                    claimed, held_until = None, None
                else:
                    claim_tiers, ahead_tiers, ctx = eligible

                    # The line can move during the lock wait.
                    def kept(tier: str) -> bool:
                        return not self._above_line(rank, tier, ahead=True)

                    outranked = (
                        self._outranked_by_ahead(read, ahead_tiers, kept)
                        if read is not None and ahead_tiers and claim_tiers else None
                    )
                    claimed, held_until = await self._claim(claim_tiers, ctx, outranked) if claim_tiers else (None, None)
                    # Builds left for their holders still rank before claims ahead.
                    if claimed is None and read is not None and ahead_tiers and held_until is None:
                        if disconnected is not None and await disconnected():
                            return None
                        claimed = await self._claim_ahead(read, ahead_tiers, ctx, kept=kept)
                if claimed is None and disconnected is not None and await disconnected():
                    return None
                woken = None
                remaining = deadline - loop.time()
                if claimed is not None or remaining <= 0:
                    return await self._answer_claim(claimed, disconnected, tracking)
                woken = loop.create_future()
                if self._claim_generation(kind, host_id, ahead=ahead) == seen or (
                    not self._has_claim_room(host_id, kind, self.clock())
                ):
                    waiter = ClaimWaiter(tiers, rank, woken, ahead, worker, kind)
                    self.claim_waiters.append(waiter)
                    try:
                        with contextlib.suppress(TimeoutError):
                            wait = min(remaining, CLAIM_RECHECK_SECONDS)
                            if held_until is not None:
                                wait = min(wait, max(0.0, held_until - loop.time()))
                            await asyncio.wait_for(asyncio.shield(woken), wait)
                    finally:
                        with contextlib.suppress(ValueError):
                            self.claim_waiters.remove(waiter)
                if disconnected is not None and await disconnected():
                    return None
        finally:
            self.hosts.claim_finished(host_id, worker, self.clock())
            if tracking.token is not None:
                self._rollback_grant(tracking.token)
            self.claiming[claiming] -= 1
            if not self.claiming[claiming]:
                del self.claiming[claiming]
            if woken is not None:
                self._pass_wake(woken, reading, ahead=ahead)

    def _claim_generation(self, kind: WorkerKind, host_id: str | None, *, ahead: bool) -> tuple[int, int]:
        if kind == "check":
            return self.check_ready[host_id] if host_id is not None else 0, 0
        local = self.ordinary_ready[host_id] if host_id is not None else 0
        return self.made_ready + local, self.ahead_changes if ahead else 0

    def _has_claim_room(self, host: str | None, kind: WorkerKind, now: datetime) -> bool:
        if host is None or self.hosts.has_room(host, kind, now):
            return True
        if kind == "ordinary":
            self.waiting_for_room[host] = 0
        return False

    def _claim_eligibility(
        self, tiers: list[str], rank: ClaimRank, wake: Wake | None, worker: str, host_id: str | None,
        disconnected: Callable[[], Awaitable[bool]] | None, *, ahead: bool, observation: ClaimObservation,
        kind: WorkerKind,
    ) -> tuple[list[str], list[str], ClaimCtx] | None:
        if host_id is not None and (
            (kind == "check" and self.hosts.draining(host_id, worker))
            or not self._has_claim_room(host_id, kind, self.clock())
        ):
            return None
        if kind == "check":
            return tiers, [], ClaimCtx(
                worker, host_id=host_id, worker_tiers=tiers, disconnected=disconnected, observation=observation, kind=kind,
            )
        eligible = self._eligible_tiers(tiers, rank, wake, ahead_only=False)
        ahead_tiers = self._eligible_tiers(tiers, rank, wake, ahead_only=True) if ahead else []
        hint, held_tiers = None, frozenset[str]()
        if wake is None:
            held_tiers = self._held_for(tiers, host_id)
        elif wake.check is not None:
            check = self.holds.checks.get(wake.check.key)
            if check is not None and self._route_check(check, self.clock()).ordinary_bypass(host_id):
                held_tiers = frozenset({wake.tier})
        elif not wake.ahead and wake.batch_id is not None and wake.theory is not None:
            hint = (wake.batch_id, wake.tier, wake.theory)
        # Deferred tiers can take only the build held for this host.
        hint_only = held_tiers.difference(eligible)
        claim_tiers = [tier for tier in tiers if tier in eligible or tier in hint_only]
        ctx = ClaimCtx(
            worker, host_id=host_id, hint=hint, hint_only=hint_only, held_tiers=held_tiers,
            worker_tiers=tiers, disconnected=disconnected, observation=observation,
        )
        return claim_tiers, ahead_tiers, ctx

    def _eligible_tiers(self, tiers: list[str], rank: ClaimRank, wake: Wake | None, *, ahead_only: bool) -> list[str]:
        if wake is None or (wake.ahead and not ahead_only):
            return [tier for tier in tiers if not self._defers(tier, rank, ahead_only=ahead_only)]
        if ahead_only:
            return [tier for tier in tiers if not self._above_line(rank, tier, ahead=True)]
        return [
            tier for tier in tiers
            if (tier == wake.tier and wake.check is None) or not self._above_line(rank, tier)
        ]

    async def _answer_claim(
        self, claimed: Claim | None, disconnected: Callable[[], Awaitable[bool]] | None,
        observation: ClaimObservation,
    ) -> Claim | None:
        if claimed is None:
            return None
        # Count the lease on the scale-in line while the disconnect check waits.
        host_id = observation.reading.host
        self._track_grant(claimed.attempt_token)
        if disconnected is not None and await disconnected():
            await self.give_back(claimed)
            return None
        if host_id is not None:
            index = self.locality_index
            index.ran_on(host_id, theory_key(claimed.theory, claimed.checkout))
        return claimed

    async def give_back(self, claimed: Claim) -> None:
        """End the lease of ``claimed``, whose worker never got the claim response, without charging an interruption."""
        async with self.engine.connect() as conn:
            batch_id = await conn.scalar(sql.LEASE_BATCH, {"token": claimed.attempt_token})
        if batch_id is not None:
            await self._end_lease(claimed.attempt_token, batch_id, given_back=True)
            self.request_release(batch_id)

    def _outranked_by_ahead(
        self, read: AheadRead, ahead_tiers: list[str], kept: Callable[[str], bool]
    ) -> Outranking | None:
        """The actions of ``ahead_tiers`` that may be claimed ahead and rank before a ready build:
        those of a batch of a higher priority than the build's, of any tier, and those of its own
        batch and tier with a deeper chain of dependents. Builds of a batch rank among themselves that way, deepest
        first: such a child is on a longer chain than any ready build of its batch, and loads its ancestors while its
        parents finish their outlines, rather than after. Those of other batches of the same priority come after its
        ready builds, by ``read``. None when nothing may be claimed ahead."""
        best: dict[str, int] = {}
        deepest: dict[tuple[UUID, str], tuple[int, int]] = {}
        for batch_id, _, tier, priority, place, *_ in read.candidates:
            if tier in ahead_tiers and (batch_id, tier) not in read.exhausted:
                best[tier] = max(best.get(tier, priority), priority)
                deepest.setdefault((batch_id, tier), place)  # the read is best first
        if not best:
            return None
        return Outranking(ahead_tiers, read, best, deepest, kept)

    async def _claim(
        self, tiers: list[str], ctx: ClaimCtx, outranked: Outranking | None = None,
    ) -> tuple[Claim | None, float | None]:
        """Try the reserved run floor first. Held builds take precedence over idle run slots.

        Hint-only tiers exclude runs and restrict ready builds to this host's holds.
        The first hold expiry sets the next claim time if other hosts hold the remaining builds."""
        host_id, disconnected = ctx.host_id, ctx.disconnected
        if ctx.kind == "check" and host_id is None:
            return None, None
        started = asyncio.get_running_loop().time()
        key = tuple(tiers)
        ranking, published = await self._current_ranking(key)
        run_tiers = [] if ctx.kind == "check" else [t for t in tiers if t not in ctx.hint_only]
        floor = min(self.settings.run_floor, self.settings.run_slots)
        if floor > 0 and run_tiers:
            claimed, _ = await self._claim_run(run_tiers, ctx, floor)
            if claimed is not None:
                return claimed, None
        notified_holds: dict[tuple[UUID, str], Hold] = {}
        while True:
            if disconnected is not None and await disconnected():
                return None, None
            attempt = await self._claim_build(None, ranking, ctx, notified_holds, outranked)
            if attempt.needs_connection:
                try:
                    async with self.engine.begin() as conn:
                        current = self.rankings.get(key)
                        if current is not None:
                            published = True
                        elif not published:
                            # A read invalidated before publication may serve its original claim once.
                            current = ranking
                        if current is not None:
                            ranking = current
                            attempt = await self._claim_build(conn, ranking, ctx, notified_holds, outranked)
                            if (row := attempt.row) is not None:
                                last_host = host_id is not None and self.locality_index.level(
                                    host_id, theory_key(row.theory, row.checkout)
                                ) == 3
                                claimed = await self._lease(conn, row, ctx, last_host=last_host)
                except BaseException:
                    if (row := attempt.row) is not None and row.hold is not None:  # the build stays ready
                        ranking.theories.setdefault(row.hold[0], theory_key(row.theory, row.checkout))
                        self._put_back_hold(*row.hold)
                    raise
                if current is None:
                    ranking, published = await self._current_ranking(key)
                    continue
            if (row := attempt.row) is not None:
                if claimed is None:
                    self._forget_rankings(None, {row.tier})
                    if row.hold is not None:
                        self._put_back_hold(*row.hold)
                    return None, None
                if row.hold is not None and self.holds.consume_extension(row.hold[0]):
                    if row.hold[1][2] == theory_key(row.theory, row.checkout):
                        waited = asyncio.get_running_loop().time() - row.hold[1][0]
                        self.locality.pending_held += 1
                        self.locality.pending_held_ms_total += round(waited * 1000)
                self._batch_changed(row.batch_id)
                # Count the lease on the scale-in line before passing on its wake.
                self._track_grant(claimed.attempt_token)
                if row.check is not None:
                    granted = ctx.observation.last_claimed_at if ctx.observation is not None else None
                    if (started := self.holds.check_leased(row.check, granted)) is not None:
                        self.locality.pending_held += 1
                        self.locality.pending_held_ms_total += round((self.clock() - started).total_seconds() * 1000)
                    self._clear_check_wake(row.check.key)
                    if granted is not None:
                        self._forget_ranked_check(row.check.key)
                self._leased_build(
                    ranking, row.tier, (row.batch_id, row.input_key),
                    held_check=ctx.observation is not None and ctx.observation.held_check,
                )
                self._refresh_check_wakes()
                if row.contention is not None:
                    self._log_contention(row.contention)
                return claimed, None
            held_until, stopped = attempt.held_until, attempt.stopped
            if held_until is not None:
                return None, held_until
            if stopped is not None and (not ranking.ranked or ranking.at >= started):
                if disconnected is not None and await disconnected():
                    return None, None
                # The next ready build ranks after an action that may be claimed ahead, by a ranking read since
                # this claim started.
                assert outranked is not None
                priority, batch_id, tier = stopped.neg_priority, stopped.batch_id, stopped.tier
                if not ranking.capped and (above := outranked.above(-priority)):
                    # Only positive-priority batches can outrank the build here.
                    ranking.running_priority += 1
                    ranking.cap_priorities(self.settings.priority_cap)
                    claimed = await self._claim_ahead(outranked.read, above, ctx, kept=outranked.kept, above=-priority)
                    if claimed is not None:
                        return claimed, None
                    ranking.running_priority -= 1
                    if disconnected is not None and await disconnected():
                        return None, None
                if (batch_id, tier) in outranked.deepest:
                    ready = ranking.depths.get((batch_id, tier))
                    if ready is None:  # a claim since the read took the batch's first ready build
                        async with self.engine.connect() as conn:
                            row = (
                                await conn.execute(sql.FIRST_READY_PLACE, {"batch_id": batch_id, "tier": tier})
                            ).first()
                        if row is not None:
                            ready = ranking.depths[(batch_id, tier)] = (row.critical_depth, row.descendant_count)
                        if disconnected is not None and await disconnected():
                            return None, None
                    if ready is not None and outranked.deeper(batch_id, tier, ready):
                        # Charge before the await so concurrent claims see the updated running count.
                        counted = stopped._replace(running=stopped.running + 1, claimed=True, last_claimed=self.clock())
                        ranking.replace_entry(stopped, counted)
                        if priority != 0:
                            ranking.running_priority += 1
                            ranking.cap_priorities(self.settings.priority_cap)
                        claimed = await self._claim_ahead_in(
                            outranked.read, batch_id, tier, ctx, kept=outranked.kept, deeper_than=ready,
                        )
                        if claimed is not None:
                            return claimed, None
                        ranking.replace_entry(counted, stopped)
                        if priority != 0:
                            ranking.running_priority -= 1
                outranked = None
                continue
            if ctx.kind == "check":
                return None, None
            if not any(e.tier not in ctx.hint_only for e in ranking.heap) and (not ranking.ranked or ranking.at >= started):
                if not run_tiers:
                    return None, None
                claimed, retry_builds = await self._claim_run(run_tiers, ctx, self.settings.run_slots, builds_first=True)
                if not retry_builds:
                    return claimed, None
                started = asyncio.get_running_loop().time()
            # Refresh outside the transaction: waiting here with a connection could starve the shared read.
            if self.rankings.get(key) is ranking:
                self.rankings.pop(key)
            ranking, published = await self._current_ranking(key, after=started)

    async def _claim_run(
        self, tiers: list[str], ctx: ClaimCtx, slots: int, *, builds_first: bool = False,
    ) -> tuple[Claim | None, bool]:
        disconnected = ctx.disconnected
        if slots == 0:
            return None, False
        if disconnected is not None and await disconnected():
            return None, False
        available = sa.text(
            "SELECT EXISTS (SELECT 1 FROM actions WHERE state = 'ready' AND class = 'run' "
            "AND tier = ANY(CAST(:tiers AS text[]))) AND "
            "(SELECT count(*) FROM actions WHERE state = 'running' AND class = 'run') < :run_slots"
        )
        params = {"tiers": tiers, "classes": ["run"], "run_slots": slots}
        key, now = (tuple(tiers), slots), asyncio.get_running_loop().time()
        if (found := self.no_runs.get(key)) is not None and now - found < self.settings.claim_ranking_seconds:
            return None, False
        changed = self.runs_changed
        async with self.engine.connect() as conn:
            if not await conn.scalar(available, params):
                if changed == self.runs_changed:
                    self.no_runs[key] = now
                return None, False
        # Only one connection per process may wait for cross-replica run admission. Builds bypass this gate.
        async with self.run_admission:
            if disconnected is not None and await disconnected():
                return None, False
            async with self.engine.begin() as conn:
                await conn.execute(sa.text("SELECT pg_advisory_xact_lock(1752132706, 1)"))
                if disconnected is not None and await disconnected():
                    return None, False
                # A build made ready during the wait still precedes a fallback run. Rank it outside this transaction.
                if builds_first and await conn.scalar(sql.READY_BUILD, params):
                    return None, True
                # A preceding admission may have filled the floor/cap; don't rank every batch again in that case.
                if not await conn.scalar(available, params):
                    return None, False
                row = await self._claim_first(conn, params)
                if row is None:
                    return None, False
                claimed = await self._lease(conn, row, ctx)
        if claimed is not None:
            self._track_grant(claimed.attempt_token)
            self._refresh_check_wakes()
            self._batch_changed(row.batch_id)
        return claimed, False

    async def _lease(
        self,
        conn: AsyncConnection,
        row: Claimed,
        ctx: ClaimCtx,
        ahead_parents: tuple[AheadParent, ...] = (),
        *,
        last_host: bool = False,
    ) -> Claim | None:
        """Record a lease for the action locked by this transaction, claimed ahead of ``ahead_parents`` when there
        are any, from the theory's last host if ``last_host`` (see Claim.last_host).

        A plain claim of an action a claim ahead left waiting isn't one ahead; one abandoned stays so. Its waiting
        children, which may now be claimed ahead, are left to the claims ahead's next read (see _ahead_candidates):
        a large batch's plain claims would otherwise have every claim of a worker that loads ahead read again."""
        token = uuid4()
        reading = (
            ctx.observation.reading if ctx.observation is not None
            else records.ClaimReading(ctx.host_id, 0, ctx.worker_tiers or [], self.clock(), None)
        )
        now = self.clock()
        check = row.check
        route = None
        if check is not None and self.hosts.host_bases:
            route = self._usable_check(check, ctx, now)
            if route is None:
                return None
        if route is not None and (
            not route.offers(reading.host, ctx.kind)
            or row.tier in ctx.hint_only and not route.ordinary_bypass(reading.host)
        ):
            return None
        if ctx.kind == "check" and route is None:
            return None
        key = theory_key(row.theory, row.checkout)
        saver = self.locality_index.last_host.get(key)
        room = None
        if reading.host is not None:
            expiry = now + timedelta(seconds=self.settings.lease_seconds)
            admission = self.hosts.admit(
                token, HostLease(
                    reading.host, ctx.worker, reading.tiers, saver=saver if check is not None else None,
                    kind=ctx.kind, expires_at=expiry,
                ), now,
            )
            if not admission.allowed:
                if ctx.kind == "ordinary":
                    self.waiting_for_room[reading.host] = 0
                return None
            room = admission.observation
            announced = self.waiting_for_room.get(reading.host, 0)
            if announced > 0 and (vacant := self.hosts.free_room(reading.host, "ordinary", now)) is not None:
                self.waiting_for_room[reading.host] = min(announced, vacant)
        if ctx.observation is not None:
            ctx.observation.token = token
            ctx.observation.held_check = (
                check is not None and route is not None and bool(self._route_check(check, now).hosts)
            )
        update = records.lease_action(row.batch_id, row.input_key, ctx.worker, ahead=bool(ahead_parents))
        try:
            row_state = records.ActionGrant.model_validate((await conn.execute(update)).mappings().one())
            if ctx.observation is not None:
                ctx.observation.last_claimed_at = row_state.last_claimed_at if route is not None else None
            if reading.host is not None:
                self.hosts.pending[token] = replace(
                    self.hosts.pending[token],
                    expires_at=row_state.started_at + timedelta(seconds=self.settings.lease_seconds),
                )
            build = row_state.action_class == "build"
            target = saver if row_state.check_mark is not None else None
            dispatch = (
                route.dispatch(reading.host) if route is not None
                else self._dispatch(reading.host, target, row, check=row_state.check_mark is not None)
            )
            await records.record_grant(conn, records.Grant(
                token, row.batch_id, row.input_key, row.spec_sha256, row_state.action_class, ctx.worker,
                reading, row.claimable_at or row_state.ready_at, bool(ahead_parents), key if build else None,
                saver if build else None, target, dispatch, room, ctx.kind,
            ), self.settings.lease_seconds)
        except BaseException:
            if ctx.observation is None:
                self._rollback_grant(token)
            raise
        checkout = row_state.checkout
        return Claim(
            token, row.batch_id, row.spec_sha256, row.input_key, row.theory, self.settings.lease_seconds, row.max_heap_mb,
            ahead_parents, self.settings.pipeline and row_state.pipelined, last_host, checkout,
            tuple(row_state.inline or ()),
        )

    def _track_grant(self, token: UUID) -> None:
        if (lease := self.hosts.pending.pop(token, None)) is not None:
            self.hosts.lease(token, lease)

    def _rollback_grant(self, token: UUID) -> None:
        lease = self.hosts.pending.get(token)
        if lease is None:
            return
        now = self.clock()
        host = lease.host
        full = not self.hosts.has_room(host, "check", now)
        del self.hosts.pending[token]
        self._wake_freed_room(host)
        if not full or not self.hosts.has_room(host, "check", now):
            return
        # A check may have become ready while the rolled-back grant blocked its saver.
        for check in self.holds.checks.values():
            route = self.check_routes[check.key]
            if route.saver == host and self._offer_check(check, route, now, saver_only=True):
                break

    def _dispatch(self, host: str | None, target: str | None, row: Claimed, *, check: bool) -> str | None:
        if not check or host is None:
            return None
        if target is None:
            return "first_released"
        if target == host:
            return "on_target"
        now = self.clock()
        if not self.hosts.observed_up(target, now, include_pending=True):
            return "target_down"
        if not self.hosts.has_memory_reading(target, now):
            return "target_short"
        return "target_full" if row.hold is not None else "no_check_worker"

    async def _claim_ahead(
        self,
        read: AheadRead,
        tiers: list[str],
        ctx: ClaimCtx,
        *,
        kept: Callable[[str], bool],
        above: int | None = None,
    ) -> Claim | None:
        """Try candidates in priority order across tiers, above the competing build if supplied.

        Recheck under the batch lock. At the cap, unfinished parents must all have published outlines.
        """
        disconnected = ctx.disconnected
        for batch_id, tier in dict.fromkeys(
            (b, t) for b, _, t, priority, *_ in read.candidates if t in tiers and (above is None or priority > above)
        ):
            if (batch_id, tier) in read.exhausted:
                continue
            claimed = await self._claim_ahead_in(read, batch_id, tier, ctx, kept=kept)
            if claimed is not None:
                return claimed
            if disconnected is not None and await disconnected():
                return None
        return None

    async def _claim_ahead_in(
        self,
        read: AheadRead,
        batch_id: UUID,
        tier: str,
        ctx: ClaimCtx,
        *,
        kept: Callable[[str], bool],
        deeper_than: tuple[int, int] | None = None,
    ) -> Claim | None:
        disconnected = ctx.disconnected
        async with self.batch_turns.enter(batch_id):
            if disconnected is not None and await disconnected():
                return None
            if (batch_id, tier) in read.exhausted or not kept(tier):
                return None

            def keys(*, outlined_only: bool) -> list[str]:
                return [
                    key for b, key, t, _, place, outlined, _ in read.candidates
                    if (b, t) == (batch_id, tier) and (deeper_than is None or place > deeper_than)
                    and (outlined or not outlined_only)
                ][:AHEAD_CLAIM_KEYS]

            tried = keys(outlined_only=False)
            if not tried:
                if deeper_than is None:
                    read.exhausted.add((batch_id, tier))
                return None
            async with self.engine.begin() as conn:
                batch = (
                    await conn.execute(
                        sa.text(
                            "SELECT ahead_cap, max_heap_mb FROM batches WHERE id = :id AND state = 'running' FOR NO KEY UPDATE"
                        ),
                        {"id": batch_id},
                    )
                ).first()
                if disconnected is not None and await disconnected():
                    return None
                row = None
                depth = self.settings.ahead_depth_limit
                waiting = 0
                outlined = list(self.outlined_tokens)
                if batch is not None:
                    # Counted after the lock, in a snapshot that sees every claim ahead committed before it.
                    waiting = await conn.scalar(sql.COUNT_WAITING_AHEAD, {"batch_id": batch_id, "outlined": outlined})
                    at_cap = waiting >= batch.ahead_cap
                    if at_cap:
                        read.candidates = [c for c in read.candidates if c[0] != batch_id or c[5]]
                        tried = keys(outlined_only=True)
                    if tried:
                        locked = await self._lock_unleased(
                            conn, sql.CLAIM_AHEAD_ACTION,
                            {
                                "batch_id": batch_id, "keys": tried, "tier": tier, "depth": depth,
                                "outlined": outlined, "outlined_only": at_cap,
                            },
                        )
                        row = None if locked is None else locked.row
                if row is None:
                    if deeper_than is None:
                        read.exhausted.add((batch_id, tier))
                    else:
                        read.candidates = [c for c in read.candidates if c[0] != batch_id or c[1] not in tried]
                    return None
                parents = (
                    await conn.execute(
                        sql.AHEAD_PARENTS,
                        {"batch_id": batch_id, "keys": [row.input_key], "depth": depth, "outlined": outlined},
                    )
                ).all()
                ahead_parents = tuple(AheadParent(p.input_key, p.spec_sha256) for p in parents)
                if not kept(tier):  # the line moved past this host while it waited for the batch's lock
                    return None
                claimed = await self._lease(
                    conn,
                    Claimed(batch_id, row.input_key, row.spec_sha256, row.theory, batch.max_heap_mb),
                    ctx,
                    ahead_parents,
                )
            if claimed is None:
                return None
            self._track_grant(claimed.attempt_token)
            self._refresh_check_wakes()
            # Out of the shared read, so the next claim of this read orders the batches by what remains.
            # Of every batch: single-flight leases a key and spec once, so no other batch's claim may take it. Also
            # out of a newer read made meanwhile, which the scale-in line for claims ahead counts (see _ahead_ready).
            for shared in (read, self.ahead_read):
                if shared is not None:
                    shared.candidates = [
                        c for c in shared.candidates if (c[1], c[6]) != (row.input_key, row.spec_sha256)
                    ]
            waiting += 0 if row.outlined else 1
            if waiting >= batch.ahead_cap:  # full: the claims waiting their turn take only those that won't wait
                read.candidates = [c for c in read.candidates if c[0] != batch_id or c[5]]
        self._batch_changed(batch_id)
        # Below the last generation, its own waiting children may now be claimed ahead, while the cap has room.
        if (depth is None or max(p.generation or 0 for p in parents) < depth) and waiting < batch.ahead_cap:
            self._ahead_changed()
        return claimed

    async def _ahead_candidates(self) -> AheadRead:
        """The last read of AHEAD_CANDIDATES if it began after this call, or if it is younger than
        ``claim_ranking_seconds`` and began after the last _ahead_changed; else a new one. A read is made under
        ``ahead_lock``, and the calls that waited for it take it: claims arriving together read once, not once each
        in turn."""
        loop = asyncio.get_running_loop()
        called = loop.time()
        async with self.ahead_lock:
            read = self.ahead_read
            if read is not None and (
                read.at >= called
                or (read.changes == self.ahead_changes and loop.time() - read.at < self.settings.claim_ranking_seconds)
            ):
                return read
            at, changes = loop.time(), self.ahead_changes
            async with self.engine.connect() as conn:
                rows = (await conn.execute(
                    sql.AHEAD_CANDIDATES,
                    {"depth": self.settings.ahead_depth_limit, "outlined": list(self.outlined_tokens)},
                )).all()
            self.ahead_read = AheadRead(
                at, changes,
                [
                    (
                        row.batch_id, row.input_key, row.tier, row.priority, (row.critical_depth, row.descendant_count),
                        row.outlined, row.spec_sha256,
                    )
                    for row in rows
                ],
                set(),
            )
            return self.ahead_read

    def _ahead_changed(self) -> None:
        """Outdate the claims ahead's shared read, since actions of a batch that loads ahead may have become
        candidates, and wake a claim of each tier that may claim ahead: their tiers aren't known here."""
        self.ahead_changes += 1
        for tier in ("standard", "high"):
            self._wake_claim(tier, ahead=True)

    async def _lock_unleased(
        self, conn: AsyncConnection, statement: sa.Executable, params: dict[str, Any]
    ) -> LockedBuild | None:
        """The build action ``statement`` locks with ``params``, passing over those whose key another claim is
        leasing or leased since the statement's snapshot (see LOCK_KEY), and those a release is to mark done."""
        taken = list(self.peers_done.get(params["batch_id"], ()))
        while True:
            row = (await conn.execute(statement, {**params, "taken": taken})).first()
            if row is None:
                return None
            key = {"key": row.input_key, "spec": row.spec_sha256}
            if await conn.scalar(sql.LOCK_KEY, key):
                if statement is sql.CLAIM_ACTION and row.check_mark is not None:
                    state = (await conn.execute(
                        sql.CHECK_KEY_STATE, {**key, "batch_id": row.batch_id, "ready_at": row.ready_at},
                    )).one()
                    if not state.leased:
                        return LockedBuild(row, state.claimable_at)
                elif not await conn.scalar(sql.KEY_LEASED, key):
                    return LockedBuild(row)
            taken.append(row.input_key)

    async def _claim_first(self, conn: AsyncConnection, params: dict[str, object]) -> Claimed | None:
        """Lock the first ready action ``params`` accept that no other claim holds; see CLAIM_CANDIDATES."""
        for candidate in (await conn.execute(sql.CLAIM_CANDIDATES, params)).all():
            row = (
                await conn.execute(
                    sql.CLAIM_ACTION,
                    {
                        "batch_id": candidate.batch_id,
                        "class": candidate.action_class,
                        "tier": candidate.tier,
                        "taken": list(self.peers_done.get(candidate.batch_id, ())),
                    },
                )
            ).first()
            if row is not None:
                return Claimed(
                    candidate.batch_id, row.input_key, row.spec_sha256, row.theory, candidate.max_heap_mb,
                    checkout=candidate.checkout, claimable_at=row.claimable_at,
                )
        return None

    def _route_check(self, check: ReadyCheck, now: datetime, *, include_pending: bool = False) -> CheckRouting:
        saver = self.locality_index.last_host.get(check.theory)
        first = self._first_check_hosts(check.tier, now) if saver is None else frozenset()
        loop = asyncio.get_running_loop()
        return self.holds.route_check(
            check, self.hosts, saver, first, now, loop.time(), deps=self.locality_index.deps_key(check.theory),
            include_pending=include_pending,
        )

    def _first_check_hosts(self, tier: str, now: datetime) -> frozenset[str]:
        kept = self._kept_hosts(1, tier, include_full_check_hosts=True)
        hosts = sorted(
            self._waiter_rank(["high"], host, self.hosts.reports[host].report.rank)
            for host in kept & self.hosts.host_bases.keys() & self.hosts.reports.keys()
            if not self.hosts.memory_short(host, self.clock) and self.hosts.first_check_workers_present(host, tier, now)
        )
        return frozenset(rank.host_id for rank in hosts[: (len(hosts) + 1) // 2])

    def _usable_check(
        self, check: ReadyCheck, ctx: ClaimCtx, now: datetime,
    ) -> CheckRouting | None:
        if not self.holds.after_last_grant(check):
            return None
        route = self._route_check(check, now, include_pending=True)
        if ctx.kind != "check" or ctx.host_id is None:
            return route
        if self.hosts.draining(ctx.host_id, ctx.worker):
            return replace(route, unavailable="target_down")
        if ctx.failure_probe and route.saver == ctx.host_id and route.unavailable == "target_down":
            unavailable = self.hosts.saver_unavailable(
                ctx.host_id, check.tier, now, include_pending=True, failure_probe=True,
            )
            return replace(route, unavailable=unavailable)
        return route

    def _check_preference(self, ranking: Ranking, ctx: ClaimCtx, now: datetime) -> RankEntry | None:
        if not self.hosts.host_bases or not ranking.checks:
            return None
        preferred = []
        for entry in ranking.heap:
            check = ranking.checks.get(entry.key)
            if check is None or entry.key in ranking.exhausted or entry.tier in ctx.hint_only:
                continue
            if ctx.kind == "check" and self.locality_index.last_host.get(check.theory) != ctx.host_id:
                continue
            route = self._usable_check(check, ctx, now)
            if route is not None and route.offers(ctx.host_id, ctx.kind) and (
                ctx.kind == "check" or ctx.host_id in route.hosts
            ):
                preferred.append(entry)
        return min(preferred, default=None)

    async def _claim_build(
        self, conn: AsyncConnection | None, ranking: "Ranking", ctx: ClaimCtx,
        notified_holds: dict[tuple[UUID, str], Hold],
        outranked: Outranking | None = None,
    ) -> _BuildAttempt:
        host_id, hint = ctx.host_id, ctx.hint
        hint_only, held_tiers = ctx.hint_only, ctx.held_tiers

        now = self.clock()
        check_enabled = bool(self.hosts.host_bases)
        preferred = self._check_preference(ranking, ctx, now)

        def kept_lines(tier: str) -> set[str]:
            ready = sum(
                (tier != "high" or entry.tier == "high")
                and (not check_enabled or self._rank_reaches_fleet(ranking, entry, now))
                for entry in ranking.heap
            )
            return self._kept_hosts(ready + 1, tier)

        kept = functools.cache(kept_lines)
        # Each view snapshots the fleet when it first needs a kept tier.
        competitor_kept = functools.cache(kept_lines)
        held: list[RankEntry] = []  # taken out of the heap only until this claim awaits or returns
        held_until: float | None = None
        hint_priority = None if hint is None else next((e.neg_priority for e in ranking.heap if e.key == hint[:2]), None)
        check_held = bool(held_tiers)

        def put_back_held() -> None:
            for e in held:
                heapq.heappush(ranking.heap, e)
            held.clear()

        while ranking.heap:
            first = preferred is not None
            if preferred is not None:
                entry = preferred
                ranking.heap.remove(entry)
                heapq.heapify(ranking.heap)
                preferred = None
            elif ctx.kind == "check":
                break
            else:
                entry = heapq.heappop(ranking.heap)
            key = entry.key
            if key in ranking.exhausted:
                continue
            tier = entry.tier
            check = ranking.checks.get(key) if check_enabled else None
            if check is not None:
                route = self._usable_check(check, ctx, now)
                if route is None:
                    ranking.exhausted.add(key)
                    continue
                if not route.offers(host_id, ctx.kind):
                    held.append(entry)
                    if ctx.kind == "ordinary" and route.until is not None:
                        deadline = asyncio.get_running_loop().time() + max(0, (route.until - self.clock()).total_seconds())
                        held_until = deadline if held_until is None else min(held_until, deadline)
                    continue
            # Try the wake hint or held tiers only on their first matching candidate.
            hinted, fits = None, check is not None and route.ordinary_bypass(host_id)
            if check is None and hint is not None and entry.neg_priority == hint_priority:
                hinted, hint = self._hinted_entry(ranking, entry, host_id, hint, kept), None
                fits = self._held_here(ranking, (hinted or entry).key, host_id, kept)
            elif check is None and check_held and tier in held_tiers:
                check_held = False
                hinted = self._held_entry(ranking, entry, host_id, held_tiers, kept)
                fits = self._held_here(ranking, (hinted or entry).key, host_id, kept)
            if tier in hint_only and not fits:
                held.append(entry)
                continue
            if not first and outranked is not None and (
                (not ranking.capped and outranked.above(-entry.neg_priority))
                or outranked.deeper(entry.batch_id, tier, ranking.depths.get(key))
            ):
                heapq.heappush(ranking.heap, entry)
                put_back_held()
                # Held builds rank before claims ahead too, so a claim that left some waits for their holds to end.
                return _BuildAttempt(held_until=held_until, stopped=entry)
            passed = None
            local = None
            if check is None:
                local = hinted if tier in hint_only else hinted or self._local_entry(ranking, entry, host_id, hint_only, kept)
            if (
                local is not None and outranked is not None
                and outranked.deeper(local.batch_id, local.tier, ranking.depths.get(local.key))
            ):
                local = None
                if tier in hint_only and not self._held_here(ranking, key, host_id, kept):
                    held.append(entry)
                    continue
            only_held = check is None and (tier in hint_only or (
                local is not None and self._held_here(ranking, local.key, host_id, kept)
            ))
            if local is None and check is None and (until := self._held(ranking, entry, host_id, kept)) is not None:
                self._wake_holders(ranking, entry, host_id, kept, notified_holds)
                held.append(entry)
                held_until = until if held_until is None else min(held_until, until)
                continue
            if conn is None:
                # Checkout may change the room, routing and ranking. Select again before charging the lock.
                held.append(entry)
                put_back_held()
                return _BuildAttempt(needs_connection=True)
            if local is not None:
                ranking.heap[ranking.heap.index(local)] = entry
                heapq.heapify(ranking.heap)
                self._wake_holders(ranking, entry, host_id, kept, notified_holds)
                passed, entry = key, local
            competitor = self._competitor(ranking, entry.batch_id, host_id, hint_only, competitor_kept)
            selection = _BuildSelection(entry, passed, only_held, competitor, (ranking.running_priority, ranking.capped))
            put_back_held()
            if (claimed := await self._try_lock_build(conn, ranking, ctx, kept, selection)) is not None:
                return _BuildAttempt(row=claimed)
            if ctx.kind == "check":
                now = self.clock()
                preferred = self._check_preference(ranking, ctx, now)
        put_back_held()
        return _BuildAttempt(held_until=held_until)

    async def _try_lock_build(
        self, conn: AsyncConnection, ranking: Ranking, ctx: ClaimCtx,
        kept: Callable[[str], set[str]], selection: _BuildSelection,
    ) -> Claimed | None:
        entry, passed, only_held, competitor, chosen = selection
        key = entry.key
        batch_id, tier = key
        charge = ranking.charge_build(entry, key, self.clock(), self.settings.priority_cap)
        if passed is not None:
            self.passed_over[passed] = self.passed_over.get(passed, 0) + 1
            if len(self.passed_over) > MAX_LEASE_HOSTS:
                del self.passed_over[next(iter(self.passed_over))]
        # Take the hold before the lock can yield to another claim.
        hold = self.holds.take(key)
        try:
            # Never lock a batch after an action: batch writers take those locks in the opposite order.
            locked = await self._lock_unleased(
                conn, sql.CLAIM_ACTION, {"batch_id": batch_id, "class": "build", "tier": tier},
            )
        except BaseException:
            ranking.restore_build_theory(charge)
            if hold is not None:
                self._put_back_hold(key, hold)
            raise
        row = None if locked is None else locked.row
        locality_key = None if row is None else theory_key(row.theory, row.checkout)
        if row is not None and only_held and (hold is None or locality_key != hold.theory):
            row = None  # The transaction still holds the lock on the other build.
        self.passed_over.pop(key, None)
        if row is not None:
            claimable_at = locked.check_at or row.claimable_at
            if passed is not None:
                self.locality.claims += 1
            if hold is not None and locality_key == hold.theory:
                waited = round((asyncio.get_running_loop().time() - hold.start) * 1000)
                self.locality.held_waits += 1
                self.locality.held_ms_total += waited
            if ctx.host_id is not None:
                self._count_claim(locality_key, tier, ctx.host_id, kept, hold)
            contention = self._contention(kept, ctx.worker, ctx.host_id, entry, row, competitor, chosen)
            return Claimed(
                batch_id, row.input_key, row.spec_sha256, row.theory, entry.max_heap_mb,
                None if hold is None else (key, hold), tier, contention, checkout=row.checkout,
                claimable_at=claimable_at,
                check=None if row.check_mark is None else ReadyCheck(
                    batch_id, tier, row.input_key, locality_key, claimable_at, row.last_claimed_at,
                ),
            )
        if passed is not None and (count := self.passed_over.get(passed)) is not None:
            if count > 1:
                self.passed_over[passed] = count - 1
            else:
                del self.passed_over[passed]
        ranking.uncharge_build(charge)
        if hold is not None:
            self._put_back_hold(key, hold)
        ranking.exhausted.add(key)
        return None

    def _competitor(
        self,
        ranking: "Ranking",
        batch_id: UUID,
        host_id: str | None,
        hint_only: frozenset[str],
        kept: Callable[[str], set[str]],
    ) -> Competitor | None:
        # The first three heap positions contain the two best entries.
        for entry in sorted(ranking.heap[:3]):
            key = entry.key
            theory, depth = ranking.theories.get(key), ranking.depths.get(key)
            if entry.batch_id == batch_id or theory is None or depth is None or key in ranking.exhausted:
                continue
            if entry.tier in hint_only and not self._held_here(ranking, key, host_id, kept):
                continue
            if self._leaves(ranking, entry, host_id, kept) and not self._hold_ended(ranking, key):
                continue
            return Competitor(entry, theory, depth[0])
        return None

    def _contention(
        self,
        kept: Callable[[str], set[str]],
        worker: str,
        host_id: str | None,
        winner: RankEntry,
        row: sa.Row[Any],
        competitor: Competitor | None,
        chosen: tuple[int, bool],
    ) -> Contention | None:
        tier = winner.tier
        reasons = []
        if row.ready_s is not None and row.ready_s > CONTENTION_WAIT_SECONDS:
            reasons.append("slow")
        if competitor is not None:
            if competitor.depth > max(0, row.critical_depth):
                competitor_key = competitor.entry.key
                now = asyncio.get_running_loop().time()
                last = self.contention_logged.get(competitor_key)
                if last is None or now - last >= CONTENTION_WAIT_SECONDS:
                    self.contention_logged.pop(competitor_key, None)
                    self.contention_logged[competitor_key] = now
                    if len(self.contention_logged) > MAX_LEASE_HOSTS:
                        del self.contention_logged[next(iter(self.contention_logged))]
                    reasons.append("passed")
            if random.random() < CONTENTION_SAMPLE:
                reasons.append("sample")
        if not reasons:
            return None
        hosts = []
        at = self.clock()
        for kept_id in sorted(kept(tier)):
            observation = self.hosts.reports.get(kept_id)
            report = observation.report if observation is not None else None
            short = "?" if report is None else int(report.memory_short)
            idle = "?" if report is None or report.cpu_idle_pct is None else report.cpu_idle_pct
            live = sum(
                (at - sighting.at).total_seconds() < HOST_REPORT_SECONDS
                for sighting in self.hosts.workers.get(kept_id, {}).values()
            )
            hosts.append(f"{kept_id[:8]}:{short}:{idle}:{live}")
        other = None
        if competitor is not None:
            c = competitor.entry
            other = (c.batch_id, competitor.theory, -c.neg_priority, c.running, competitor.depth, c.tier)
        return Contention(
            "+".join(reasons),
            "-" if host_id is None else host_id[:8],
            worker or "-",
            tier,
            "-" if row.ready_s is None else f"{row.ready_s:.1f}",
            (winner.batch_id, row.theory, -winner.neg_priority, winner.running, row.critical_depth, tier),
            other,
            *chosen,
            ";".join(hosts) or "-",
        )

    def _log_contention(self, contention: Contention) -> None:
        if len(self.contention_logs) >= CONTENTION_PENDING:
            claims_logger.info(contention.line(self.settings.priority_cap, None))
            return
        task = asyncio.get_running_loop().create_task(self._log_counted(contention))
        self.contention_logs.add(task)
        task.add_done_callback(self.contention_logs.discard)

    async def _log_counted(self, contention: Contention) -> None:
        batches = [contention.winner[0]] + ([] if contention.competitor is None else [contention.competitor[0]])
        outlined = list(self.outlined_tokens)
        try:
            async with self.engine.connect() as conn:
                ahead = [
                    await conn.scalar(sql.COUNT_WAITING_AHEAD, {"batch_id": batch, "outlined": outlined})
                    for batch in batches
                ]
        except DATABASE_UNAVAILABLE:
            logger.warning("claim contention line logged without its counts", exc_info=True)
            claims_logger.info(contention.line(self.settings.priority_cap, None))
            return
        claims_logger.info(contention.line(self.settings.priority_cap, ahead))

    def _hinted_entry(
        self,
        ranking: "Ranking",
        entry: RankEntry,
        host_id: str | None,
        hint: Hint | None,
        kept: Callable[[str], set[str]],
    ) -> RankEntry | None:
        # A same-priority hint held for this host can cross bands. Otherwise the hint must be in-band with no better
        # kept host. The head's expired hold and pass-over cap still apply.
        head = entry.key
        if not self.settings.locality or host_id is None or hint is None:
            return None
        key, theory = hint[:2], hint[2]
        if (
            key == head or key in ranking.exhausted or ranking.theories.get(key) != theory
            or self.passed_over.get(head, 0) >= LOCALITY_WINDOW or self._hold_ended(ranking, head)
        ):
            return None
        hinted = next((e for e in ranking.heap if e.key == key), None)
        if hinted is None or hinted.neg_priority != entry.neg_priority or self.hosts.host_bases and key in ranking.checks:
            return None
        hold = self.holds.builds.get(key)
        if hold is not None and asyncio.get_running_loop().time() < hold[1] and hold[2] == theory:
            return hinted if self._held_here(ranking, key, host_id, kept) else None
        if self._best_level(theory, key[1], host_id, kept) > self.locality_index.level(host_id, theory):
            return None
        return hinted if hinted[:2] == entry[:2] else None

    def _local_entry(
        self,
        ranking: "Ranking",
        entry: RankEntry,
        host_id: str | None,
        hint_only: frozenset[str],
        kept: Callable[[str], set[str]],
    ) -> RankEntry | None:
        """Prefer a warmer candidate in the same band. Limit bypasses to prevent starvation."""
        index = self.locality_index
        if not self.settings.locality or host_id is None or not index.host_keys.get(host_id):
            return None
        head = entry.key
        theory = ranking.theories.get(head)
        mine = 0 if theory is None else index.level(host_id, theory)
        if mine == 3 or self.passed_over.get(head, 0) >= LOCALITY_WINDOW or self._hold_ended(ranking, head):
            return None
        band = heapq.nsmallest(
            LOCALITY_WINDOW,
            (
                e for e in ranking.heap
                if e[:2] == entry[:2] and e.tier not in hint_only and e.key not in ranking.exhausted
                and (not self.hosts.host_bases or e.key not in ranking.checks)
            ),
        )
        local = None
        for e in band:
            t = ranking.theories.get(e.key)
            if (t is not None and (level := index.level(host_id, t)) > mine
                    and self._holds_most(host_id, t, e.tier, kept)):
                local, mine = e, level
                if level == 3:
                    break
        return local

    def _held(
        self, ranking: "Ranking", entry: RankEntry, host_id: str | None, kept: Callable[[str], set[str]]
    ) -> float | None:
        """Return the hold deadline, or None if this claimant can take the build now."""
        head = entry.key
        if not self._leaves(ranking, entry, host_id, kept):
            return None
        theory = ranking.theories[head]
        loop = asyncio.get_running_loop()
        now = loop.time()
        pending = self._pending_for(theory, entry.tier, kept)
        hold, changed = self.holds.update(head, theory, now, pending)
        if changed and now < hold.until:
            loop.call_at(hold.until, self._wake_at_hold_end, head, hold)
        if now >= hold.until:
            return None
        return hold.until

    def _leaves(
        self, ranking: "Ranking", entry: RankEntry, host_id: str | None, kept: Callable[[str], set[str]]
    ) -> bool:
        theory = ranking.theories.get(entry.key)
        if not self.settings.locality or host_id is None or theory is None:
            return False
        mine = self.locality_index.level(host_id, theory)
        return mine != 3 and self._best_level(theory, entry.tier, host_id, kept) > mine

    def _hold_ended(self, ranking: "Ranking", head: tuple[UUID, str]) -> bool:
        """An expired hold prevents further bypasses of the same theory."""
        hold = self.holds.builds.get(head)
        return (
            hold is not None and asyncio.get_running_loop().time() >= hold[1] and ranking.theories.get(head) == hold[2]
        )

    def _held_here(
        self, ranking: "Ranking", key: tuple[UUID, str], host_id: str | None, kept: Callable[[str], set[str]]
    ) -> bool:
        hold = self.holds.builds.get(key)
        return (
            hold is not None and asyncio.get_running_loop().time() < hold[1] and host_id is not None
            and ranking.theories.get(key) == hold[2] and self._holds_most(host_id, hold[2], key[1], kept)
        )

    def _held_for(self, tiers: list[str], host_id: str | None) -> frozenset[str]:
        if host_id is None:
            return frozenset()
        now = self.clock()
        check_tiers = {
            check.tier for check in self.holds.checks.values()
            if check.tier in tiers and self._route_check(check, now).ordinary_bypass(host_id)
        }
        if not self.settings.locality or not self.locality_index.host_keys.get(host_id):
            return frozenset(check_tiers)
        tick = asyncio.get_running_loop().time()
        return frozenset(check_tiers.union(
            tier for (_, tier), hold in self.holds.builds.items()
            if tick < hold.until and tier in tiers and self.locality_index.level(host_id, hold.theory) > 0
        ))

    def _held_entry(
        self,
        ranking: "Ranking",
        entry: RankEntry,
        host_id: str | None,
        held_tiers: frozenset[str],
        kept: Callable[[str], set[str]],
    ) -> RankEntry | None:
        head = entry.key
        if host_id is None or self.passed_over.get(head, 0) >= LOCALITY_WINDOW or self._hold_ended(ranking, head):
            return None

        def level(e: RankEntry) -> int:
            key = e.key
            if key in ranking.exhausted or not self._held_here(ranking, key, host_id, kept):
                return 0
            return self.locality_index.level(host_id, ranking.theories[key])

        best, most = None, level(entry)
        for e in ranking.heap:
            if (
                e.neg_priority == entry.neg_priority and e.tier in held_tiers
                and ((n := level(e)) > most or n == most and best is not None and e < best)
            ):
                best, most = e, n
        return best

    def _wake_at_hold_end(self, head: tuple[UUID, str], hold: Hold) -> None:
        if self.holds.builds.get(head) != hold:
            return
        batch_id, tier = head
        compatible = [
            w for w in self.claim_waiters
            if w.kind == "ordinary" and tier in w.tiers and not w.wake.done() and self._waiter_has_room(w, self.clock())
        ]
        if any(self._known_burst(w[1]) for w in compatible):
            kept = self._kept_hosts(1, tier)
            compatible = [w for w in compatible if not self._tail_host(w[1], kept)]
        waiter = min(compatible, key=lambda w: w[1], default=None)
        if waiter is not None:
            waiter[2].set_result(Wake(tier, False, batch_id, hold[2]))
            self.claim_waiters.remove(waiter)

    def _put_back_hold(self, key: tuple[UUID, str], hold: Hold) -> None:
        """Clamp ended or memory-short publication holds and replay expired holds' wakes."""
        now = asyncio.get_running_loop().time()
        publication = hold.publication
        end_now = publication is not None and (
            publication.token not in self.holds.publications.get(publication.key, {})
            or self.hosts.memory_short(publication.host, self.clock)
        )
        hold = self.holds.restore(key, hold, now, end_now=end_now)
        if now >= hold.until:
            self._wake_at_hold_end(key, hold)

    def _wake_holders(
        self, ranking: "Ranking", entry: RankEntry, host_id: str | None, kept: Callable[[str], set[str]],
        notified_holds: dict[tuple[UUID, str], Hold],
    ) -> None:
        head = entry.key
        hold, theory = self.holds.builds.get(head), ranking.theories.get(head)
        if hold is None or hold == notified_holds.get(head) or (
            asyncio.get_running_loop().time() >= hold.until or theory != hold.theory
        ):
            return
        # The most any kept host holds, this one's included: a build held for this host is held for no other.
        best = self._best_level(theory, entry.tier, "", kept)
        if best <= 0:
            return
        holders = {h for h in kept(entry.tier) if h != host_id and self.locality_index.level(h, theory) == best}
        if self._wake_holder(entry.tier, head[0], theory, holders):
            notified_holds[head] = hold

    def _wake_holder(self, tier: str, batch_id: UUID, theory: str, holders: set[str]) -> bool:
        waiter = min(
            (
                w for w in self.claim_waiters
                if w.kind == "ordinary" and tier in w.tiers and not w.wake.done() and w.rank.host_id in holders
                and self._waiter_has_room(w, self.clock())
            ),
            key=lambda w: w.rank,
            default=None,
        )
        if waiter is None:
            return False
        waiter.wake.set_result(Wake(tier, False, batch_id, theory))
        self.claim_waiters.remove(waiter)
        self.locality.wakes += 1
        return True

    def _best_level(self, theory: str, tier: str, host_id: str, kept: Callable[[str], set[str]]) -> int:
        """Compute the scale-in line only if another host has locality for the theory."""
        index = self.locality_index
        if not any(index.level(h, theory) for h in index.host_keys if h != host_id):
            return 0
        return max(
            (
                level for h in kept(tier)
                if h != host_id and (level := index.level(h, theory)) and not self.hosts.memory_short(h, self.clock)
            ),
            default=0,
        )

    def _holds_most(self, host_id: str, theory: str, tier: str, kept: Callable[[str], set[str]]) -> bool:
        mine = self.locality_index.level(host_id, theory)
        return mine > 0 and host_id in kept(tier) and mine >= self._best_level(theory, tier, host_id, kept)

    def _count_claim(
        self, theory: str, tier: str, host_id: str, kept: Callable[[str], set[str]], hold: Hold | None
    ) -> None:
        # Count the hold of the build this claim leased, if any, even when it moved past the ranking head.
        now = asyncio.get_running_loop().time()
        if (missed := self.last_missed.pop(host_id, None)) is not None:
            self.locality.last_reclaims += 1
            self.locality.last_reclaim_ms_total += round((now - missed) * 1000)
        mine = self.locality_index.level(host_id, theory)
        last = self.locality_index.last_host.get(theory)
        deps = self.locality_index.deps_key(theory)
        if any(upload.host == host_id for key in (theory, deps) if key is not None
               for upload in self.holds.publications.get(key, {}).values()):
            self.locality.pending_hit += 1
        if mine == 3:
            self.locality.last_hit += 1
        elif last is None or self.locality_index.level(last, theory) != 3:
            self.locality.last_unknown += 1
        elif last not in kept(tier):
            self.locality.last_above_line += 1
        else:
            if hold is not None and hold[2] == theory and now >= hold[1]:
                self.locality.last_hold_expired += 1
                self.last_missed.setdefault(last, hold[1])
            else:
                self.locality.last_unheld += 1
            workers = self.hosts.workers.get(last, {})
            if not any(h == last and w in workers and tier in workers[w].tiers for h, w in self.claiming):
                self.locality.last_not_waiting += 1
        if mine >= 2:
            self.locality.hit_theory += 1
        elif mine == 1:
            self.locality.hit_deps += 1
        elif self._best_level(theory, tier, host_id, kept) > 0:
            self.locality.missed_held += 1
        else:
            self.locality.unheld += 1

    def _learn_locality(
        self, host_id: str, theory: str, result: Result, token: UUID, *, build: bool, kind: WorkerKind,
    ) -> None:
        """Forget locality on host failure so retries avoid it. A saved prefix or checkpoint updates the last saver."""
        learned = self.locality_index.remember_deps(theory, result.deps_key)
        host_memory = result.failure == "memory" and result.memory_cause != "poly-out-of-store"
        if result.status == "failed" and (result.failure in INFRA_FAILURES or host_memory):
            for key in {theory, learned, result.deps_key} - {None}:
                local_uploads = [
                    upload for upload in self.holds.publications.get(key, {}).values() if upload.host == host_id
                ]
                # Keep the older dependency context while its upload is pending.
                if key != theory and key != result.deps_key and local_uploads:
                    continue
                for upload in local_uploads:
                    self._end_publication(upload, "lost")
                self.locality_index.forget_key(host_id, key)
            self.locality_index.forget_saver(host_id, theory)
        elif result.status != "failed" or result.failure in RAN_FAILURES:
            self.locality_index.ran_on(host_id, theory)
            if build and saved_state(result):
                self.locality_index.remember_saver(host_id, theory)
                if result.publication_pending and not result.publication_deps:
                    self._register_publication(theory, host_id, token, kind=kind)
                elif (prefix_upload := self.holds.prefix_publication(theory)) is not None:
                    self._end_publication(prefix_upload, "replaced")
                if result.publication_deps and result.deps_key is not None:
                    self._register_publication(result.deps_key, host_id, token, kind=kind)

    def _register_publication(self, key: str, host_id: str, token: UUID, *, kind: WorkerKind) -> None:
        quarantined = self.hosts.quarantine(host_id, self.clock, kind=kind) is not None
        old = self.holds.prefix_publication(key) if ":" in key else None
        if old is not None:
            self._end_publication(old, "replaced", release=quarantined)
        self.locality.pending_registered += 1
        if quarantined:
            self.locality.pending_quarantined += 1
            return
        loop = asyncio.get_running_loop()
        now = loop.time()
        cap = publication_cap(key)
        publication = self.holds.register(key, token, host_id, self.clock(), now, kind=kind)
        loop.call_at(publication.deadline, self._end_publication, publication, "expired")

        @functools.cache
        def kept(tier: str) -> set[str]:
            return self._kept_hosts(1, tier)

        for head, hold in self.holds.builds.items():
            batch_id, tier = head
            if now >= hold.until:
                continue
            if old is not None and hold.publication == old:
                if self._pending_for(hold.theory, tier, kept) != publication:
                    self._release_hold(head)
                    continue
                hold = self.holds.replace_publication(head, hold, publication, cap)
                loop.call_at(hold.until, self._wake_at_hold_end, head, hold)
            if hold.theory == key or self.locality_index.deps_key(hold.theory) == key:
                self._wake_holder(tier, batch_id, hold.theory, {host_id})

    def _pending_for(self, theory: str, tier: str, kept: Callable[[str], set[str]]) -> Publication | None:
        """Prefer the theory's newest prefix, then the oldest eligible upload of the dependency heap."""
        now = asyncio.get_running_loop().time()
        if (prefix := self.holds.prefix_publication(theory)) is not None:
            if (self.locality_index.last_host.get(theory) == prefix.host and prefix.host in kept(tier)
                    and prefix.deadline > now and not self.hosts.memory_short(prefix.host, self.clock)):
                return prefix
        if (deps := self.locality_index.deps_key(theory)) is not None:
            for upload in self.holds.publications.get(deps, {}).values():
                if (upload.deadline > now and not self.hosts.memory_short(upload.host, self.clock)
                        and self._holds_most(upload.host, theory, tier, kept)):
                    return upload
        return None

    def _end_publication(self, publication: Publication, end: PublicationEnd, *, release: bool = True) -> None:
        if not self.holds.finish(publication):
            return
        setattr(self.locality, f"pending_{end}", getattr(self.locality, f"pending_{end}") + 1)
        if release:
            self._release_holds(publication)
        self._refresh_check_wakes()

    def _release_holds(self, publication: Publication) -> None:
        for head in self.holds.awaiting(publication, asyncio.get_running_loop().time()):
            self._release_hold(head)

    def _release_hold(self, head: tuple[UUID, str]) -> None:
        """Count early release as ready so in-flight claims revisit the build."""
        hold = self.holds.release(head, asyncio.get_running_loop().time())
        self.made_ready += 1
        self._wake_at_hold_end(head, hold)

    def _end_quarantined_publications(self, host_id: str) -> None:
        if not self.holds.publications:
            return
        kinds: tuple[WorkerKind, ...] = ("ordinary", "check")
        quarantined = {kind for kind in kinds if self.hosts.quarantine(host_id, self.clock, kind=kind) is not None}
        if not quarantined:
            return
        for upload in [p for p in self.holds.publication_attempts() if p.host == host_id and p.kind in quarantined]:
            self._end_publication(upload, "quarantined")

    async def published(self, token: UUID, ok: bool) -> None:
        at = self.clock()
        upload = next((p for p in self.holds.publication_attempts() if p.token == token), None)
        if upload is not None:
            self._end_publication(upload, "finished" if ok else "failed")
        try:
            async with self.engine.begin() as conn:
                await records.published(conn, token, at, ok=ok)
        except DATABASE_UNAVAILABLE:
            self.hosts.spans.gap(token, "publication", self.clock())
            logger.warning("could not record publication for attempt %s", token, exc_info=True)

    def _kept_hosts(
        self,
        ready: int = 0,
        tier: str = "standard",
        *,
        ahead: bool = False,
        include_full_check_hosts: bool = False,
    ) -> set[str]:
        """Pack enough hosts for the tier's live leases and ready work, leaving other burst hosts to drain.

        High and ahead claims exclude warm capacity because warm workers cannot take them.
        """
        now = self.clock()
        full = self.hosts.hosts_at_base(now)
        high = tier == "high"
        burst_only = high or ahead
        leases = Counter(lease.host for lease in self.hosts.ordinary_leases() if not burst_only or "high" in lease.tiers)
        leased = {(lease.host, lease.worker) for lease in self.hosts.ordinary_leases()}
        waiting = Counter(
            w.rank.host_id for w in self.claim_waiters
            if w.kind == "ordinary" and not w.wake.done() and tier in w.tiers and (not burst_only or "high" in w.tiers)
            and (w.ahead or not ahead) and self._waiter_available(w, full)
        )
        hosts: list[tuple[tuple[bool, int, int, str], int]] = []
        ranks = self._burst_ranks(now)
        for host_id in self.hosts.workers:
            fresh = [
                "high" in sighting.tiers for _, sighting in self.hosts.ordinary_workers(host_id)
                if (now - sighting.at).total_seconds() < HOST_REPORT_SECONDS and (not burst_only or "high" in sighting.tiers)
            ]
            if not fresh or self.hosts.quarantine(host_id, self.clock) is not None:
                continue
            observation = self.hosts.reports.get(host_id)
            report = observation.report if observation is not None else None
            rank = ranks.get(host_id, 0 if report is None else report.rank)
            # A host reports its leases of all tiers.
            reported = (report.leases or 0) if report is not None and not burst_only else 0
            busy = leases[host_id] + waiting[host_id]
            short = report is not None and bool(report.memory_short)
            free, claiming = 0, 0
            if host_id not in full:
                for worker, sighting in self.hosts.ordinary_workers(host_id):
                    if (
                        tier in sighting.tiers and (not burst_only or "high" in sighting.tiers)
                        and (host_id, worker) not in leased and (not ahead or (host_id, worker) in self.ahead_workers)
                    ):
                        active = (host_id, worker) in self.claiming
                        claiming += active
                        free += active or (now - sighting.at).total_seconds() < TURNAROUND_SECONDS
            # Claims already past the memory wait keep their slots between wake and lease.
            if short:
                slots = max(reported, busy, leases[host_id] + claiming, int(not ahead))
            else:
                slots = max(leases[host_id] + free, busy)
            if not slots and not (include_full_check_hosts and host_id in full):
                continue
            # Fuller burst hosts first, so a partly drained one lies beyond the line and empties.
            hosts.append(((all(fresh), rank, -len(fresh) if all(fresh) else 0, host_id), slots))
        if burst_only:
            demand = self.ready_high if high else self.ready_builds
            if ahead:
                demand += self._ahead_ready(tier)
            budget = sum(leases[host_id] for (*_, host_id), _ in hosts) + max(ready, demand)
        else:
            budget = max(self.settings.warm_workers, sum(1 for _ in self.hosts.ordinary_leases()) + max(ready, self.ready_builds))
        kept: set[str] = set()
        before = 0
        for (*_, host_id), slots in sorted(hosts):
            if before >= budget:
                break
            kept.add(host_id)
            before += slots
        return kept

    async def _current_ranking(self, key: tuple[str, ...], *, after: float = 0) -> _RankingRead:
        """Share one read per tier key, fresh enough for invalidations seen on entry and ``after``.

        An empty ranking stays valid for the TTL, until a release invalidates it. An exhausted nonempty ranking
        needs a new read. A release during a read leaves it shared, but callers arriving after the release wait
        for it outside the pool and then share another read that includes the newly ready actions.
        """
        forgotten = self.rankings_forgotten
        while True:
            ranking = self.rankings.get(key)
            if (
                ranking is not None and ranking.forgotten >= forgotten
                and asyncio.get_running_loop().time() - ranking.at < self.settings.claim_ranking_seconds
                and (ranking.heap or not ranking.ranked) and ranking.at >= after
            ):
                return _RankingRead(ranking, published=True)
            read = self.ranking_reads.get(key)
            if read is None or read.done():

                async def rank() -> _RankingRead:
                    try:
                        async with self.engine.connect() as conn:
                            ranking = await self._rank(conn, key)
                        # The snapshot may predate a release that invalidated this read.
                        published = ranking.forgotten == self.rankings_forgotten
                        if published:
                            self.rankings[key] = ranking
                        return _RankingRead(ranking, published)
                    finally:
                        # Clear before completion: awaiting a done stale read never yields to a cleanup callback.
                        if self.ranking_reads.get(key) is asyncio.current_task():
                            del self.ranking_reads[key]

                read = asyncio.get_running_loop().create_task(rank())
                self.ranking_reads[key] = read

                def done(task: asyncio.Task[_RankingRead]) -> None:
                    # Observe failures even when every shielded caller was cancelled.
                    if not task.cancelled():
                        task.exception()

                read.add_done_callback(done)
            # Cancellation belongs to the caller; the read still serves other claims.
            result = await asyncio.shield(read)
            if result.ranking.forgotten >= forgotten and result.ranking.at >= after:
                return result

    async def _rank(self, conn: AsyncConnection, key: tuple[str, ...]) -> "Ranking":
        at = asyncio.get_running_loop().time()
        forgotten = self.rankings_forgotten
        params = {"tiers": list(key), "classes": ["build"], "run_slots": self.settings.run_slots}
        rows = (await conn.execute(sql.CLAIM_CANDIDATES, params)).all()
        heap = [
            RankEntry(
                -row.priority, row.running, row.last_claimed_at is not None, row.last_claimed_at or _NEVER,
                row.created_at, row.batch_id, key.index(row.tier), row.tier, row.max_heap_mb,
            )
            for row in rows
        ]
        heapq.heapify(heap)
        ranking = Ranking(
            at, forgotten, heap, {(row.batch_id, row.tier) for row in rows}, set(),
            rows[0].running_priority if rows else 0,
            {(row.batch_id, row.tier): theory_key(row.theory, row.checkout) for row in rows},
            {(row.batch_id, row.tier): (row.critical_depth, row.descendant_count) for row in rows},
            checks={
                (row.batch_id, row.tier): ReadyCheck(
                    row.batch_id, row.tier, row.input_key, theory_key(row.theory, row.checkout), row.claimable_at,
                    row.check_last_claimed_at,
                )
                for row in rows if row.check_mark is not None
            },
        )
        ranking.cap_priorities(self.settings.priority_cap)
        return ranking

    def _runs_changed(self) -> None:
        """Drop the run claims' cached "no": a run was made ready or a run slot came free."""
        self.no_runs.clear()
        self.runs_changed += 1

    def _forget_rankings(self, batch_id: UUID | None, tiers: set[str]) -> None:
        """Drop rankings missing newly ready work. A count has no batch ID, so drop all rankings for its tiers.
        Discard stale in-flight results without starting another read until they finish."""
        keys = {key for key in [*self.rankings, *self.ranking_reads] if tiers.intersection(key)}
        stale = {
            key for key in keys
            if batch_id is None or key in self.ranking_reads
            or (ranking := self.rankings.get(key)) is None or not all(
                (batch_id, tier) in ranking.ranked and (batch_id, tier) not in ranking.exhausted
                for tier in tiers if tier in key
            )
        }
        if stale:
            self.rankings_forgotten += 1
            for key in stale:
                self.rankings.pop(key, None)

    def _rank_reaches_fleet(self, ranking: Ranking, entry: RankEntry, now: datetime) -> bool:
        check = ranking.checks.get(entry.key)
        return check is None or (
            self.holds.after_last_grant(check) and not self._route_check(check, now).hosts
        )

    def _waiter_available(self, waiter: ClaimWaiter, full: set[str]) -> bool:
        host = waiter.rank.host_id
        if host in full:
            self.waiting_for_room[host] = 0
            return False
        return self.hosts.quarantine(host, self.clock, kind=waiter.kind) is None

    def _waiter_has_room(self, waiter: ClaimWaiter, now: datetime) -> bool:
        host = waiter.rank.host_id
        return (
            not self.hosts.draining(host, waiter.worker)
            and self.hosts.quarantine(host, self.clock, kind=waiter.kind) is None
            and self._has_claim_room(host, waiter.kind, now)
        )

    def _clear_check_wake(self, key: tuple[UUID, str]) -> None:
        self.check_routes.pop(key, None)
        if (timer := self.check_timers.pop(key, None)) is not None:
            timer.cancel()

    def _remember_check_route(self, check: ReadyCheck, route: CheckRouting, now: datetime) -> bool:
        if not self.holds.track_check(check, route):
            return False
        previous = self.check_routes.get(check.key)
        if previous == route:
            return True
        self._clear_check_wake(check.key)
        self.check_routes[check.key] = route
        if route.until is not None:
            self.check_timers[check.key] = asyncio.get_running_loop().call_later(
                max(0, (route.until - now).total_seconds()), self._wake_check_at_deadline, check.key,
            )
        return True

    def _wake_check_at_deadline(self, key: tuple[UUID, str]) -> None:
        self.check_timers.pop(key, None)
        if (check := self.holds.checks.get(key)) is not None:
            self._wake_check(check)

    def _wake_check(
        self, check: ReadyCheck, *, changed_only: bool = False, new_ready: bool = False,
    ) -> bool:
        now = self.clock()
        route = self._route_check(check, now)
        previous = self.check_routes.get(check.key)
        if changed_only and route == previous:
            return False
        if not self._remember_check_route(check, route, now):
            return False
        if route.hosts:
            for host in route.hosts:
                if new_ready or previous is None or not previous.offers(host, "ordinary") or (
                    route.ordinary_bypass(host) and not previous.ordinary_bypass(host)
                ):
                    self.ordinary_ready[host] += 1
        elif new_ready or previous is None or previous.hosts:
            self.made_ready += 1
        return self._offer_check(check, route, now)

    def _offer_check(
        self, check: ReadyCheck, route: CheckRouting, now: datetime, *, saver_only: bool = False,
    ) -> bool:
        # A saver can still be reading its ranking when the offer arrives.
        if (saver := route.saver) is not None and route.offers(saver, "check"):
            self.check_ready[saver] += 1
        waiters = (
            w for w in self.claim_waiters
            if not w.wake.done() and check.tier in w.tiers and route.offers(w.rank.host_id, w.kind)
            and (not saver_only or (w.kind == "check" and w.rank.host_id == route.saver))
            and self._waiter_has_room(w, now)
        )
        kept = self._kept_hosts(int(not route.hosts), check.tier)
        chosen = min(
            (w for w in waiters if w.kind == "check" or not self._tail_host(w.rank, kept)
             or route.ordinary_bypass(w.rank.host_id)),
            key=lambda w: (w.kind != "check", w.rank.host_id != route.saver, w.rank), default=None,
        )
        if chosen is None:
            return False
        chosen.wake.set_result(Wake(check.tier, False, check=check))
        self.claim_waiters.remove(chosen)
        return True

    def _refresh_check_wakes(self) -> None:
        for check in self.holds.checks.values():
            self._wake_check(check, changed_only=True)

    def _wake_ready(self, batch_id: UUID, row: sa.Row[Any], ready: int) -> None:
        theory = theory_key(row.theory, row.checkout)
        if self.hosts.host_bases and row.check_mark is not None:
            self._wake_check(
                ReadyCheck(batch_id, row.tier, row.input_key, theory, row.claimable_at, row.last_claimed_at),
                new_ready=True,
            )
        else:
            self._wake_claim(row.tier, batch_id=batch_id, theory=theory, ready=ready)

    def _wake_freed_room(self, host: str | None) -> None:
        if host is None or host not in self.waiting_for_room:
            return
        announced = self.waiting_for_room[host]
        vacant = self.hosts.free_room(host, "ordinary", self.clock())
        if vacant is not None and vacant <= announced:
            self.waiting_for_room[host] = vacant
            return
        if self.hosts.quarantine(host, self.clock) is not None:
            return
        del self.waiting_for_room[host]
        self.ordinary_ready[host] += 1
        newly_vacant = None if vacant is None else vacant - announced
        repolled: Counter[tuple[tuple[str, ...], bool]] = Counter()
        for waiter in self.claim_waiters[:]:
            if waiter.kind != "ordinary" or waiter.rank.host_id != host or waiter.wake.done():
                continue
            profile = (tuple(waiter.tiers), waiter.ahead)
            if newly_vacant is not None and repolled[profile] >= newly_vacant:
                self.waiting_for_room[host] = vacant
                continue
            # Recheck all the worker's tiers without giving it a build wake's priority.
            waiter.wake.set_result(None)
            self.claim_waiters.remove(waiter)
            repolled[profile] += 1

    def _forget_ranked_check(self, key: tuple[UUID, str]) -> None:
        batch_id, input_key = key
        for tiers, ranking in self.rankings.items():
            for tier in tiers:
                head = (batch_id, tier)
                if (check := ranking.checks.get(head)) is not None and check.input_key == input_key:
                    del ranking.checks[head]
                    ranking.exhausted.add(head)

    def _wake_claim(
        self, tier: str, *, ahead: bool = False, batch_id: UUID | None = None, theory: str | None = None,
        ready: int = 1, new_ready: bool = True,
    ) -> bool:
        """Wake the best compatible waiter, using locality only inside the scale-in line."""
        if new_ready and not ahead:
            self.made_ready += 1
        full = self.hosts.hosts_at_base(self.clock(), include_pending=True)
        compatible = [
            w for w in self.claim_waiters
            if w.kind == "ordinary" and tier in w.tiers and not w.wake.done() and (w.ahead or not ahead)
            and self._waiter_available(w, full)
        ]
        kept: set[str] | None = None  # the line with the build made ready, computed once needed
        # With stale ahead counts, let the woken claim refresh the scale-in line.
        outdated = ahead and (self.ahead_read is None or self.ahead_read.changes != self.ahead_changes)
        if not outdated and any(self._known_burst(w[1]) for w in compatible):
            kept = self._kept_hosts(ready, tier, ahead=ahead)
            compatible = [w for w in compatible if not self._tail_host(w[1], kept)]
        waiter = min(compatible, key=lambda w: w[1], default=None)
        if waiter is not None and theory is not None and self.settings.locality:
            holder_level = self.locality_index.level
            level = holder_level(waiter[1].host_id, theory)
            holders = [w for w in compatible if holder_level(w[1].host_id, theory) > level]
            if holders and kept is None:
                kept = self._kept_hosts(ready, tier, ahead=ahead)
            holders = [w for w in holders if kept is not None and w[1].host_id in kept]
            best = max((holder_level(w[1].host_id, theory) for w in holders), default=0)
            local = min(
                (w for w in holders if holder_level(w[1].host_id, theory) == best), key=lambda w: w[1], default=None
            )
            if local is not None:
                waiter = local
                self.locality.wakes += 1
        if waiter is None:
            return False
        leased = self._build_leases(tier) if ready > 1 else 0
        waiter[2].set_result(Wake(tier, ahead, batch_id, theory, ready, leased))
        self.claim_waiters.remove(waiter)
        return True

    def _defers(self, tier: str, rank: ClaimRank, *, ahead_only: bool) -> bool:
        """A burst host past the scale-in line defers even if kept workers are between claims."""
        if self._above_line(rank, tier, ahead=ahead_only):
            return True
        enough = 1 if ahead_only else max(1, self.claimable.get(tier, 0))
        full = self.hosts.hosts_at_base(self.clock(), include_pending=True)
        better = 0
        for waiter in self.claim_waiters:
            if (
                waiter.kind == "ordinary" and tier in waiter.tiers and not waiter.wake.done() and waiter.rank < rank
                and (waiter.ahead or not ahead_only) and self._waiter_available(waiter, full)
            ):
                better += 1
                if better >= enough:
                    return True
        return False

    def _known_burst(self, rank: ClaimRank) -> bool:
        return rank.burst and rank.host_id in self.hosts.workers

    def _tail_host(self, rank: ClaimRank, kept: set[str]) -> bool:
        """Whether the claim ranked ``rank`` comes from a burst host above the scale-in line ``kept`` (see _kept_hosts),
        which is to empty, so takes no build a host below it could."""
        return self._known_burst(rank) and rank.host_id not in kept

    def _ahead_ready(self, tier: str) -> int:
        """The distinct actions the last read of claims ahead found that a claim of ``tier`` could take ahead, less
        those claimed since and those of batches and tiers found with none left: of ``tier`` for high work, else of
        any tier, as the line for standard work counts all ready builds. An action several batches hold with one
        spec counts once, as single-flight leases it once."""
        read = self.ahead_read
        if read is None:
            return 0
        return len({
            (key, spec) for b, key, t, *_, spec in read.candidates
            if (tier != "high" or t == tier) and (b, t) not in read.exhausted
        })

    def _above_line(self, rank: ClaimRank, tier: str, *, ahead: bool = False) -> bool:
        """Whether the claim ranked ``rank`` comes from a burst host above the scale-in line for builds of ``tier``,
        or for claims ahead if ``ahead``, counting the action it would take, also before the sweep counted it."""
        return self._known_burst(rank) and self._tail_host(rank, self._kept_hosts(1, tier, ahead=ahead))

    def _waiter_rank(self, tiers: list[str], host_id: str | None, host_rank: int) -> ClaimRank:
        if host_rank == 0 and host_id is not None and tiers[0] != "standard":
            host_rank = self._burst_ranks(self.clock()).get(host_id, 0)
        return _claim_rank(tiers, host_id, host_rank, len(self.hosts.workers.get(host_id or "", ())))

    def spilled(self, host_id: str) -> bool:
        """Whether burst host ``host_id`` is an On-Demand host claims fill after Spot (rank 2, see _burst_ranks)."""
        return self._burst_ranks(self.clock()).get(host_id) == 2

    def _burst_ranks(self, now: datetime) -> dict[str, int]:
        """Keep baseline On-Demand hosts ahead of Spot and spillover hosts behind it."""
        on_demand: list[tuple[int, str]] = []
        for host_id in self.hosts.workers:
            fresh = [
                "high" in sighting.tiers for _, sighting in self.hosts.ordinary_workers(host_id)
                if (now - sighting.at).total_seconds() < HOST_REPORT_SECONDS
            ]
            observation = self.hosts.reports.get(host_id)
            if (
                fresh and all(fresh) and observation is not None and observation.report.rank == 0
                and self.hosts.quarantine(host_id, self.clock) is None
            ):
                on_demand.append((-len(fresh), host_id))
        return {
            host_id: 0 if i < self.settings.on_demand_burst_hosts else 2
            for i, (_, host_id) in enumerate(sorted(on_demand))
        }

    def _count_ready(self, counts: QueueCounts, read: _PackingRead) -> None:
        if read.number < self.packing_installed:
            return
        self.packing_installed = read.number
        for key in read.tracked.keys() - read.observed:
            if self.holds.checks.get(key) is read.tracked[key]:
                self.holds.checks.pop(key)
                self._clear_check_wake(key)
        since, held = read.leased, read.held
        self.ready_builds = max(0, counts.ready_standard + counts.ready_high - counts.ready_run - since.total() - held.total())
        self.ready_high = max(0, counts.ready_high - counts.ready_high_run - since["high"] - held["high"])
        previous = self.claimable
        self.claimable = {
            "high": max(0, counts.claimable_high - since["high"]),
            "standard": max(0, counts.claimable_standard - since["standard"]),
        }
        increases = Counter(self.claimable) - Counter(previous)
        if increases:
            self.made_ready += 1
            self._forget_rankings(None, set(increases))
        for tier, increase in increases.items():
            for _ in range(increase):
                if not self._wake_claim(tier, new_ready=False):
                    break

    def _leased_build(self, ranking: "Ranking", tier: str, key: tuple[UUID, str], *, held_check: bool) -> None:
        # Each read deducted its own held rows before this grant.
        for read in self.packing_reads:
            if key not in read.excluded:
                read.leased[tier] += 1
        if not held_check:
            self.leased[tier] += 1
            self.claimable[tier] = max(0, self.claimable.get(tier, 0) - 1)
            self.ready_builds = max(0, self.ready_builds - 1)
            if tier == "high":
                self.ready_high = max(0, self.ready_high - 1)
        waiting = {
            tier for waiter in self.claim_waiters
            if waiter.kind == "ordinary" and not waiter.wake.done() for tier in waiter.tiers
        }
        if not waiting:
            return
        now = asyncio.get_running_loop().time()
        left = [
            e for e in ranking.heap
            if e.tier in waiting and e.key not in ranking.exhausted
            and self.holds.builds.get(e.key, (0.0, now))[1] <= now
            and (not self.hosts.host_bases or self._rank_reaches_fleet(ranking, e, self.clock()))
        ]
        if left:
            self._wake_claim(min(left).tier, new_ready=False)

    def _build_leases(self, tier: str) -> int:
        return self.leased["high"] if tier == "high" else self.leased.total()

    def _pass_wake(
        self, woken: asyncio.Future[Wake | None], reading: records.ClaimReading | None = None, *, ahead: bool = False,
    ) -> None:
        """Hand the wake of a claim leaving without trying, if it got one, to the next claim it was for."""
        if not woken.done() or woken.cancelled():
            return
        wake = woken.result()
        if wake is None:
            if reading is not None and reading.host is not None:
                self._pass_room_wake(reading, ahead=ahead)
            return
        if wake.check is not None:
            if (check := self.holds.checks.get(wake.check.key)) is not None:
                self._wake_check(check)
            return
        taken = self._build_leases(wake.tier) - wake.leases_at_dispatch
        self._wake_claim(
            wake.tier, ahead=wake.ahead, batch_id=wake.batch_id, theory=wake.theory,
            ready=max(1, wake.ready - taken), new_ready=False,
        )

    def _pass_room_wake(self, reading: records.ClaimReading, *, ahead: bool) -> None:
        now = self.clock()
        for waiter in self.claim_waiters:
            if (
                waiter.kind == "ordinary" and waiter.rank.host_id == reading.host and waiter.tiers == reading.tiers
                and waiter.ahead == ahead and not waiter.wake.done() and self._waiter_has_room(waiter, now)
            ):
                waiter.wake.set_result(None)
                self.claim_waiters.remove(waiter)
                return

    @contextlib.contextmanager
    def _reading_check_wakes(self) -> Iterator[_CheckWakeRead]:
        read = _CheckWakeRead()
        self.check_wake_reads.add(read)
        try:
            yield read
        finally:
            self.check_wake_reads.remove(read)

    async def _peers(self, batch_id: UUID, action: sa.Row[Any]) -> list[sa.Row[Any]]:
        """The waiting and ready copies of build ``action`` of ``batch_id``, whose lease just ended, in other
        running batches with its spec, with their batch, tier, state and ahead opt-in; see PEERS. Read once the lease's
        deletion committed, so a batch submitted meanwhile is either found or was never held."""
        if action.action_class != "build":
            return []
        with self._reading_check_wakes() as read:
            async with self.engine.connect() as conn:
                peers = await conn.execute(
                    sql.PEERS,
                    {"batch_id": batch_id, "input_key": action.input_key, "spec_sha256": action.spec_sha256},
                )
            return [
                peer for peer in peers
                if read.allows(peer.batch_id, peer.input_key, marked=peer.check_mark is not None)
            ]

    def _wake_peers(self, peers: list[sa.Row[Any]]) -> None:
        """Have claims take the ``peers`` now that the lease holding them back ended: the ready ones as if just made
        ready, the waiting ones ahead of their parents."""
        for peer in peers:
            if peer.state == "ready":
                self._forget_rankings(peer.batch_id, {peer.tier})
                self._wake_ready(peer.batch_id, peer, 1)
        if any(peer.state == "waiting" and peer.ahead_batch for peer in peers):
            self._ahead_changed()

    @contextlib.asynccontextmanager
    async def _batch_transaction(
        self, batch_id: UUID, *, shared: bool = False,
    ) -> AsyncIterator[AsyncConnection]:
        async with self.batch_turns.enter(batch_id, shared=shared), self.engine.begin() as conn:
            yield conn

    @contextlib.asynccontextmanager
    async def _revoking_transaction(
        self, batch_id: UUID, *, shared: bool = False,
    ) -> AsyncIterator[tuple[AsyncConnection, set[records.BuildRelease]]]:
        effects = _QueueEffects()
        token = self._queue_effects.set(effects)
        try:
            async with self._batch_transaction(batch_id, shared=shared) as conn:
                yield conn, effects.builds
                self.holds.pending_refusals.update(effects.refusals)
            self._apply_queue_effects(effects)
        finally:
            self.holds.pending_refusals.difference_update(effects.refusals)
            self._queue_effects.reset(token)

    def _apply_queue_effects(self, effects: _QueueEffects) -> None:
        self.holds.refusing_hosts.update(
            (key, host) for key, host in effects.refusals.items() if key in self.holds.pending_refusals
        )
        affected_hosts = self.hosts.mark_revoked(effects.revoked)
        self._forget_outlined(effects.revoked)
        for batch_id in effects.closed:
            self.missing_inputs.pop(batch_id, None)
        if effects.closed:
            effects.terminal.update(key for key in self.holds.check_keys() if key[0] in effects.closed)
        retired = effects.unready | effects.terminal
        for read in self.check_wake_reads:
            read.retired.update(retired)
            read.closed.update(effects.closed)
        for key in effects.terminal:
            self.holds.forget_check(key)
            batch_id, input_key = key
            if (missing := self.missing_inputs.get(batch_id)) is not None:
                missing.pop(input_key, None)
        for key in retired:
            self.holds.checks.pop(key, None)
            self._clear_check_wake(key)
            self._forget_ranked_check(key)
        for host in affected_hosts:
            self._wake_freed_room(host)

    async def _wake_revocation_peers(self, batch_id: UUID, releases: set[records.BuildRelease]) -> None:
        if releases and self.hosts.host_bases:
            keys = sorted({(release.key, release.spec) for release in releases})
            with self._reading_check_wakes() as read:
                async with self.engine.connect() as conn:
                    peers = await conn.execute(sql.REVOKED_PEERS, {"batch_id": batch_id, "keys": keys})
                self._wake_peers([
                    peer for peer in peers
                    if read.allows(peer.batch_id, peer.input_key, marked=peer.check_mark is not None)
                ])

    async def _finish_peers(self, batch_id: UUID, transactions: asyncio.Semaphore) -> None:
        """Mark done the copies in ``batch_id`` that other batches' workers built and published (see complete),
        those no claim took meanwhile, in one transaction; each keeps its builder's log for the client to show. The
        keys are passed over by claims until it commits."""
        queued = dict(self.peers_done.get(batch_id, {}))
        if not queued:
            return
        done: list[str] = []
        async with transactions, self._revoking_transaction(batch_id) as (conn, _):
            if await self._lock_batch(conn, batch_id) == "running":
                done = list(
                    await conn.scalars(
                        sql.FINISH_PEERS,
                        {"batch_id": batch_id, "keys": list(queued), "logs": [log for log, _ in queued.values()]},
                    )
                )
                if done:
                    self._queue_effects.get().terminal.update((batch_id, key) for key in done)
                    await records.queue_changes(
                        conn, batch_id, "finished_by_peer", [records.QueueChange(key, "done") for key in done],
                    )
                    await conn.execute(sql.REFRESH_CHILDREN, {"batch_id": batch_id, "keys": done})
                    await self._finish_if_done(conn, batch_id)
        remaining = self.peers_done.get(batch_id, {})
        for key in queued:
            remaining.pop(key, None)
        if not remaining:
            self.peers_done.pop(batch_id, None)
        if done:
            self._batch_changed(batch_id)
            if any(ahead for _, ahead in queued.values()):
                self._ahead_changed()  # their children may now be claimed ahead

    def report_host(self, report: HostReport) -> None:
        if not self.hosts.report(report, self.clock):
            return
        self._end_quarantined_publications(report.id)
        if report.memory_short:
            for upload in self.holds.publication_attempts():
                if upload.host == report.id:
                    self._release_holds(upload)
        self._refresh_check_wakes()
        self._wake_freed_room(report.id)

    def report_worker(
        self, host_id: str, worker: str, tiers: list[str], *, idle: bool = False, ahead: bool | None = None,
        kind: WorkerKind = "ordinary", host_workers: int | None = None, draining: bool = False,
    ) -> None:
        """An idle worker has released its previous action root or stopped the driver."""
        if idle:
            self.hosts.worker_idle(host_id, worker)
            finished = [
                token for leases in (self.hosts.leases, self.hosts.restored_leases)
                for token, lease in leases.items() if lease.host == host_id and lease.worker == worker
            ]
            for token in finished:
                self._forget_lease(token)
        if self.hosts.seen(
            host_id, worker, tiers, self.clock, kind=kind, host_workers=host_workers, draining=draining,
        ):
            if ahead and kind == "ordinary":
                self.ahead_workers.add((host_id, worker))
            elif ahead is not None:
                self.ahead_workers.discard((host_id, worker))
        self._refresh_check_wakes()
        self._wake_freed_room(host_id)

    def _burst_demand(self, counts: QueueCounts, unavailable_warm: int, unavailable_burst: int) -> int:
        """Exclude unavailable capacity while keeping the burst slots for running ahead work."""
        demand = burst_demand(
            counts, max(0, self.settings.warm_workers - unavailable_warm),
            self.settings.max_burst_workers, self.settings.run_slots,
        )
        ahead = counts.waiting_ahead_standard + counts.waiting_ahead_high
        return min(self.settings.max_burst_workers, demand + unavailable_burst) if demand > ahead else demand

    def report_phases(self, report: PhaseReport) -> None:
        """Take a worker's report of where its time went."""
        if len(self.phase_reports) >= MAX_PHASE_REPORTS:
            self._drop_oldest_phases()
        self.phase_reports.append((self.clock(), report))
        for name in PHASE_FIELDS:
            self.phase_sums[name] += getattr(report, name)

    def _drop_oldest_phases(self) -> None:
        _, report = self.phase_reports.popleft()
        if not self.phase_reports:  # sums of none, without the rounding error the subtractions left
            self.phase_sums = dict.fromkeys(PHASE_FIELDS, 0.0)
            return
        for name in PHASE_FIELDS:
            self.phase_sums[name] -= getattr(report, name)

    def _phase_totals(self, now: datetime) -> PhaseTotals:
        while self.phase_reports and (now - self.phase_reports[0][0]).total_seconds() >= PHASE_WINDOW_SECONDS:
            self._drop_oldest_phases()
        sums = {name: round(total, 1) for name, total in self.phase_sums.items()}
        return PhaseTotals(PHASE_WINDOW_SECONDS, len(self.phase_reports), PhaseReport(**sums))

    async def heartbeat(self, token: UUID, arrived: datetime | None = None, *, draining: bool = False) -> bool:
        """Extend a live lease; False when it expired or was revoked, so the worker should stop. The worker runs one
        action at a time, so it holds none of its other live leases claimed before the heartbeat ``arrived``: they end
        as ``release_unheld`` ends them. One claimed since may be one it runs, the heartbeat having outlasted the
        worker's wait for it and its result."""
        arrived = arrived or datetime.now(UTC)
        async with self.engine.begin() as conn:
            row = (await conn.execute(
                sa.text(
                    "UPDATE leases SET expires_at = now() + make_interval(secs => :lease) "
                    "WHERE attempt_token = :token AND expires_at > now() RETURNING worker, expires_at"
                ),
                {"token": token, "lease": self.settings.lease_seconds},
            )).mappings().one_or_none()
            renewed = None if row is None else records.LeaseHeartbeat.model_validate(row)
            unheld = [] if renewed is None else list(
                await conn.execute(sql.UNHELD_LEASES, {"worker": renewed.worker, "held": token, "before": arrived})
            )
        if renewed is not None and (lease := self.hosts.leases.get(token)) is not None:
            self.hosts.leases[token] = replace(lease, expires_at=renewed.expires_at)
        restored = self.hosts.restored_leases.get(token)
        if renewed is not None and restored is not None:
            restored.expires_at = renewed.expires_at
        await self._end_unheld(unheld, best_effort=True)
        # A worker running one long action claims nothing meanwhile: its heartbeats keep it counted on its host.
        if renewed is not None and (lease := self.hosts.leases.get(token)) is not None:
            self.report_worker(lease.host, lease.worker, lease.tiers, kind=lease.kind, draining=draining)
        elif renewed is not None and draining and restored is not None and restored.host is not None:
            self.report_worker(restored.host, restored.worker, [], kind=restored.kind or "ordinary", draining=True)
        return renewed is not None

    async def outlined(self, token: UUID) -> None:
        """Record that the action of a live lease published its outline. An action claimed ahead stops counting
        against its batch's ``ahead_cap`` then, as does a child claimed ahead whose unfinished parents all published
        theirs, so that its children may be claimed ahead too. Kept in memory, as
        ``HostTracker.leases`` is: a restart forgets it, and the action counts against the cap again until it ends. A stale
        token records nothing: its heartbeat stops the action."""
        try:
            async with self.engine.begin() as conn:
                live = await records.outlined(conn, token, reported=token in self.outlined_tokens)
        except DATABASE_UNAVAILABLE:
            logger.warning("could not record outline for attempt %s", token, exc_info=True)
            async with self.engine.connect() as conn:
                live = await conn.scalar(records.live_lease(token)) is not None
            if live and token not in self.outlined_tokens:
                self.hosts.spans.gap(token, "outline", self.clock())
        if not live:
            return
        self.outlined_tokens[token] = None
        if len(self.outlined_tokens) > MAX_LEASE_HOSTS:
            evicted = next(iter(self.outlined_tokens))
            del self.outlined_tokens[evicted]
            self.hosts.spans.gap(evicted, "outline_evicted", self.clock())
        self._ahead_changed()

    def _forget_outlined(self, tokens: Iterable[UUID]) -> None:
        """Drop the outline records of the leases with ``tokens``, which a statement ended."""
        for token in tokens:
            self.outlined_tokens.pop(token, None)

    def _forget_lease(self, token: UUID) -> None:
        self.hosts.leases.pop(token, None)
        self.hosts.restored_leases.pop(token, None)
        self.hosts.revoked.discard(token)
        self.hosts.pending.pop(token, None)
        self.outlined_tokens.pop(token, None)

    def _stopped_child(
        self, token: UUID, placement: HostLease | records.RestoredLease | FinishingAction | None,
    ) -> None:
        self._forget_lease(token)
        if placement is not None:
            self._refresh_check_wakes()
            self._wake_freed_room(placement.host)

    async def _keep_revoked_log(self, conn: AsyncConnection, batch_id: UUID, token: UUID, result: Result) -> bool:
        revoked = (
            await conn.execute(
                sa.text("DELETE FROM leases WHERE attempt_token = :token RETURNING input_key"), {"token": token}
            )
        ).first()
        if revoked is None:
            return False
        kept = await conn.execute(
            sa.text(
                "UPDATE actions SET log_sha256 = COALESCE(:log, log_sha256) "
                "WHERE batch_id = :batch_id AND input_key = :input_key AND spec_sha256 = :spec"
            ),
            {"log": result.log_sha256, "batch_id": batch_id, "input_key": revoked.input_key, "spec": result.spec_sha256},
        )
        if kept.rowcount != 1 or result.input_key not in (None, revoked.input_key):
            raise ResultMismatch(
                f"result for {result.input_key} (spec {result.spec_sha256}) does not match the lease's "
                f"action {revoked.input_key}"
            )
        await records.close_attempts(
            conn, [token], records.AttemptEnd("revoked", "attempt", "cancelled"), release=True,
        )
        return True

    async def _finish_revoked_result(
        self, conn: AsyncConnection, token: UUID, origin: HostLease | records.RestoredLease | None, *, spawned: bool,
    ) -> None:
        at = self.clock()
        stopping = self.hosts.revoked_room(token, at)
        recorded = False
        # The revoking transaction can commit before its in-memory effects run.
        if stopping is not None or self.hosts.room_lease(token) is not None:
            grace = revoked_room_ttl(self.settings.lease_seconds)
            recorded = await records.record_revoked_result(conn, token, at, grace, spawned=spawned)
        await conn.commit()
        if recorded:
            stopping = self.hosts.revoked_room(token, at)
            if stopping is None:
                self.hosts.finish_room(token, at, spawned=spawned)
            else:
                self.hosts.finish_revoked_room(stopping, at, spawned=spawned)
        self._stopped_child(token, stopping or origin)

    async def complete(self, token: UUID, result: Result, arrived: datetime | None = None) -> bool:
        """Apply a worker's result record; False when its lease is stale, and the record is dropped.

        Raises ResultMismatch when the record is for another action than the lease's.
        """
        # Forgotten only once the result is applied or dropped: a worker retries a completion that failed.
        leased = self.hosts.leases.get(token)
        restored = self.hosts.restored_leases.get(token)
        origin = leased or restored
        # Builds can finish concurrently. A failure, cancel, deadline or batch end takes its batch lock alone.
        # Raise peak hints outside the batch locks: concurrent builds of the same theory raise the same hint.
        built = result.status != "failed"
        failure = result.failure
        gave_back = failure in ("declined", "memory_refused")
        input_refunded = False
        left_state = "failed"
        batch_failure = None
        arrived = arrived or self.clock()
        peaks: list[tuple[str, str, str, int, bool]] = []  # and whether each may lower the hint; see _record_peak
        async with self.engine.begin() as conn:
            batch_id = await conn.scalar(sql.LEASE_BATCH, {"token": token})
            if batch_id is None:
                await self._finish_revoked_result(conn, token, origin, spawned=not gave_back)
                return False
        async with self._revoking_transaction(batch_id, shared=built) as (conn, revoked):
            if await self._lock_batch(conn, batch_id, shared=built) != "running" or await conn.scalar(
                sa.text("SELECT failure IS NOT NULL FROM batches WHERE id = :id"), {"id": batch_id}
            ):
                kept = await self._keep_revoked_log(conn, batch_id, token, result)
                await self._finish_revoked_result(conn, token, origin, spawned=not gave_back)
                return kept
            lease = (
                await conn.execute(
                    sa.text(
                        "DELETE FROM leases WHERE attempt_token = :token AND expires_at > now() RETURNING input_key"
                    ),
                    {"token": token},
                )
            ).first()
            if lease is None:
                self.hosts.finish_room(token, self.clock(), spawned=not gave_back)
                self._stopped_child(token, origin)
                return False
            if built:
                await conn.execute(sql.LOCK_BUILT, {"batch_id": batch_id, "key": lease.input_key})
            action = (
                await conn.execute(
                    sa.text(
                        "SELECT a.input_key, a.spec_sha256, a.theory, a.tier, a.attempts, a.interruptions, a.last_failure, "
                        "a.class AS action_class, a.ahead, a.remaining_deps, b.profile, b.ahead_cap IS NOT NULL AS ahead_batch, "
                        "b.max_heap_mb, b.checkout "
                        "FROM actions a JOIN batches b ON b.id = a.batch_id "
                        "WHERE a.batch_id = :batch_id AND a.input_key = :input_key"
                    ),
                    {"batch_id": batch_id, "input_key": lease.input_key},
                )
            ).one()
            if result.spec_sha256 != action.spec_sha256 or result.input_key not in (None, action.input_key):
                raise ResultMismatch(
                    f"result for {result.input_key} (spec {result.spec_sha256}) does not match the lease's action "
                    f"{action.input_key} (spec {action.spec_sha256})"
                )
            # A failure without a log, such as an interruption, keeps the log an earlier attempt left, the only
            # evidence of why that one failed. A declined claim ran nothing, so it leaves the last attempt's record,
            # which the retry rules read, as it was.
            if not gave_back:
                await conn.execute(
                    sa.text(
                        "UPDATE actions SET log_sha256 = CASE WHEN CAST(:failed AS boolean) "
                        "THEN COALESCE(:log, log_sha256) ELSE :log END, last_failure = :failure, failure_detail = :detail, "
                        "timings = CAST(CAST(:timings AS text) AS jsonb), finished_at = now(), display_log = :log_inline "
                        "WHERE batch_id = :batch_id AND input_key = :input_key"
                    ),
                    {
                        "failed": result.status == "failed",
                        "log": result.log_sha256,
                        "failure": failure,
                        "detail": result.detail,
                        "timings": json.dumps(result.timings) if result.timings is not None else None,
                        "log_inline": result.log_inline,
                        "batch_id": batch_id,
                        "input_key": lease.input_key,
                    },
                )
            package, theory = action.theory.split(":", 1)
            # Whether a slot of the batch's cap may be free, or the action's children may be claimed ahead, now: a
            # failure frees the action's slot if it was claimed ahead, and those of the actions claimed ahead of it,
            # which it revokes or cancels.
            unblocked = action.ahead_batch and result.status == "failed"
            # A host OOM on a worker that takes high work too (a burst host, packed) killed the action for what its
            # neighbours took as much as for its own size, so it says nothing of the theory's tier: retried as it is.
            collateral = (
                leased is not None and "high" in leased.tiers and result.memory_cause in ("kernel-oom", "sigkill-unknown")
            )
            if failure == "memory" and action.tier == "standard" and not collateral:
                # The tier it failed on is the hint: future batches place this theory on the high tier.
                peaks.append((package, theory, action.profile, self.settings.standard_tier_mb, False))
                await conn.execute(
                    sa.text("UPDATE actions SET tier = 'high' WHERE batch_id = :batch_id AND input_key = :input_key"),
                    {"batch_id": batch_id, "input_key": action.input_key},
                )
                await records.queue_changes(conn, batch_id, "tier_high", [records.QueueChange(action.input_key, "running")])
            refund = None
            if gave_back:
                refund = "attempt"
            elif (failure == "ahead-abandoned" and action.ahead == "ahead") or (
                failure == "unavailable" and action.interruptions < self.settings.max_interruptions
            ):
                refund = failure
            if built:
                left_state = "done"
                await self._set_state(conn, batch_id, action.input_key, "done")
                if result.peak_rss_mb is not None:
                    peaks.append((package, theory, action.profile, result.peak_rss_mb, self._demotes(action, result)))
                await conn.execute(sql.REFRESH_CHILDREN, {"batch_id": batch_id, "keys": [action.input_key]})
                if action.ahead_batch:
                    refreshed = (
                        await conn.execute(sql.REFRESH_AHEAD_CHILDREN, {"batch_id": batch_id, "key": action.input_key})
                    ).all()
                    unblocked = any(child.remaining_deps == 0 for child in refreshed)
                    if self.settings.ahead_depth != 1:
                        # A child still waiting for a parent may be a generation nearer, so its own children may be
                        # claimed ahead now; and an action claimed ahead that finished before its parents' results
                        # came frees its slot of the cap.
                        unblocked = bool(refreshed) or (action.ahead == "ahead" and action.remaining_deps > 0)
            elif refund is not None or (
                action.attempts < self.settings.max_attempts and (
                    failure in ("publish", "toolchain", "internal", "memory", "unavailable", "ahead-abandoned")
                    or (failure == "disk" and action.last_failure != "disk")
                )
            ):
                left_state = "waiting"
                await self._retry(conn, batch_id, action.input_key, ahead_batch=action.ahead_batch, refund=refund,
                                  preserve_ready=gave_back)
            elif failure == "input-missing":
                self._forget_cache_findings()
                resolution = await self._input_missing(
                    conn, batch_id, action.input_key, action.theory, action.attempts, result,
                    ahead_batch=action.ahead_batch,
                )
                left_state, input_refunded, batch_failure = resolution.state, resolution.refunded, resolution.resubmit
            else:
                detail = f": {result.detail}" if result.detail else ""
                batch_failure = await self._fail(
                    conn, batch_id, action.input_key, action.action_class, f"{action.theory}: {failure}{detail}"
                )
            counted: records.Counted = "none" if refund in ("attempt", "ahead-abandoned") or input_refunded else "attempt"
            if refund == "unavailable":
                counted = "interruption"
            start = result.start_memory
            ended = await records.close_attempts(conn, [token], records.AttemptEnd(
                failure or result.status, counted, left_state, saved=action.action_class == "build" and saved_state(result),
                resume=resume_kind(result),
                start_at=None if start is None else arrived - timedelta(seconds=start.age_seconds),
                start_available=None if start is None else start.mem_available,
            ), release=False)
            if not built and action.action_class == "build":
                await records.release_keys(conn, [records.BuildRelease(batch_id, action.input_key, action.spec_sha256)], ended)
            if left_state in ("failed", "cancelled"):
                await self._finish_failed_action(conn, batch_id, batch_failure)
            if failure == "memory_refused" and origin is not None and origin.kind == "check" and origin.host is not None:
                self._queue_effects.get().refusals[(batch_id, action.input_key)] = origin.host
        self.hosts.finish_room(token, self.clock(), spawned=not gave_back)
        if action.action_class == "run":
            self._runs_changed()  # a run slot came free, or the run is ready again
        self._log_memory(
            batch_id, action.input_key, action.theory, action.tier, action.attempts, result, leased, token,
            counted=refund is None and not input_refunded,
        )
        for *peak, lower in peaks:
            await self._record_peak(*peak, lower=lower)
        if built:
            await self._finish_when_done(batch_id)
        self._forget_lease(token)
        if leased is not None:
            # Seen now, so its host keeps the worker's slot on the scale-in line until it claims again.
            self.hosts.record_result(leased.host, batch_id, result, self.clock, kind=leased.kind)
            self.report_worker(leased.host, leased.worker, leased.tiers, kind=leased.kind)
            self._end_quarantined_publications(leased.host)
            self._learn_locality(
                leased.host, theory_key(action.theory, action.checkout), result, token,
                build=action.action_class == "build", kind=leased.kind,
            )
        await self._wake_revocation_peers(batch_id, revoked)
        self._refresh_check_wakes()
        if origin is not None:
            self._wake_freed_room(origin.host)
        self._batch_changed(batch_id)
        self.request_release(batch_id)
        if unblocked:
            self._ahead_changed()
        peers = await self._peers(batch_id, action)
        done = [] if result.status == "failed" else peers
        self._wake_peers([] if done else peers)
        # Marked done by a release, a transaction per batch for all the keys completed meanwhile: one per copy here
        # held the worker's request through up to a dozen batch locks, which the copies' releases also take.
        for peer in done:
            self.peers_done.setdefault(peer.batch_id, {})[action.input_key] = (result.log_sha256, peer.ahead_batch)
            self.request_release(peer.batch_id)
        return True

    def _log_memory(
        self,
        batch_id: UUID,
        input_key: str,
        theory: str,
        tier: str,
        attempt: int,
        result: Result,
        leased: HostLease | None,
        token: UUID,
        *,
        counted: bool,
    ) -> None:
        """Log an attempt that failed for memory: what its evidence showed, the cap and tier it ran under, its host's
        last report and the other leases there, and the checkpoint it resumed from and published; and, for an
        action retried after such a failure, how its next result came out. A shadow line marks a retry that the
        rule under trial would withhold: one after two attempts that Poly/ML ran out of store under the same cap,
        resuming from the same checkpoint, the second publishing none. It is counted when that retry is queued, so a
        batch that ends before the retry starts still counts it. It only logs: every retry still runs. ``counted``: whether
        the result cost an attempt; one that didn't leaves the retry to the next."""
        if not counted:
            return  # interrupted: the next attempt is the retry
        previous = self._log_memory_outcome(batch_id, input_key, theory, attempt, result.status, result.failure)
        if result.failure != "memory":
            return
        timings = result.timings or {}
        current = MemoryAttempt(
            result.memory_cause,
            result.max_heap_mb,
            tuple(timings.get(name, 0) for name in RESUME_PHASES),
            timings.get("pubckptn", 0),
        )
        retried = attempt < self.settings.max_attempts
        host_id = "-" if leased is None else leased.host
        worker = "-" if leased is None else leased.worker
        tiers = [] if leased is None else leased.tiers
        observation = self.hosts.reports.get(host_id)
        host = observation.report if observation is not None else None

        def mb(amount: int | None) -> str:
            return "-" if amount is None else str(amount // (1 << 20))

        leases = host.leases if host else None
        others = sum(1 for other, lease in self.hosts.leases.items() if lease.host == host_id and other != token)
        memory_logger.info(
            "memory attempt batch=%s theory=%s input_key=%s attempt=%d/%d retry=%s tier=%s worker_tiers=%s cause=%s "
            "max_heap_mb=%s host=%s worker=%s host_age_s=%s mem_available_mb=%s mem_total_mb=%s "
            "leases=%s reserved_mb=%s memory_short=%s other_leases=%d resumed=%s published=%d",
            batch_id, theory, input_key, attempt, self.settings.max_attempts, int(retried), tier,
            ",".join(tiers) or "-", current.cause or "-",
            "-" if current.max_heap_mb is None else current.max_heap_mb, host_id[:8], worker,
            "-" if observation is None else round((self.clock() - observation.at).total_seconds()),
            mb(host.mem_available if host else None), mb(host.mem_total if host else None),
            "-" if leases is None else leases, mb(host.reserved if host else None),
            "-" if host is None else int(bool(host.memory_short)),
            others, ",".join(map(str, current.resumed)), current.published,
        )
        if not retried:
            return
        if (
            previous is not None
            and previous[1].cause == current.cause == "poly-out-of-store"
            and current.max_heap_mb is not None
            and previous[1].max_heap_mb == current.max_heap_mb
            and previous[1].resumed == current.resumed
            and current.published == 0
        ):
            self.memory_withheld += 1
            memory_logger.info(
                "memory shadow would-withhold batch=%s theory=%s attempt=%d max_heap_mb=%d resumed=%s withheld=%d",
                batch_id, theory, attempt + 1, current.max_heap_mb, ",".join(map(str, current.resumed)),
                self.memory_withheld,
            )
        self.memory_attempts[(batch_id, input_key)] = (attempt, current)
        if len(self.memory_attempts) > MAX_LEASE_HOSTS:
            del self.memory_attempts[next(iter(self.memory_attempts))]

    def _log_memory_outcome(
        self, batch_id: UUID, input_key: str, theory: str, attempt: int, status: str, failure: str | None
    ) -> tuple[int, MemoryAttempt] | None:
        """Log how attempt ``attempt`` of an action retried after a memory failure came out, forgetting that failure;
        return it, or ``None`` for an action with none remembered."""
        previous = self.memory_attempts.pop((batch_id, input_key), None)
        if previous is not None:
            memory_logger.info(
                "memory retry outcome batch=%s theory=%s attempt=%d after=%d status=%s failure=%s",
                batch_id, theory, attempt, previous[0], status, failure or "-",
            )
        return previous

    def request_release(self, batch_id: UUID | None = None) -> None:
        """Have ``release`` run for ``batch_id``, or every batch, in the background, so neither a worker's
        completion nor the sweep waits on the cache requests it makes.

        Two tasks run the releases asked for, a pass at a time: one the passes over every batch, which the sweep
        asks for, and one those of single batches, so that a completion's or a submission's release doesn't wait
        behind a pass over the whole queue. The requests that arrive during a pass are run together in the next,
        so a burst of completions in one batch costs one more pass, not one each. What is releasable is read from
        the database on each pass, so requests lost with the process are made again by the next sweep.
        """
        self.release_pending.add(batch_id)
        every = batch_id is None
        if every not in self.releasers or self.releasers[every].done():
            self.releasers[every] = asyncio.get_running_loop().create_task(self._run_releases(every))

    async def _run_releases(self, every: bool) -> None:
        while pending := {batch_id for batch_id in self.release_pending if (batch_id is None) == every}:
            self.release_pending -= pending
            for batch_id in pending:
                try:
                    await self.release(batch_id)
                except Exception:
                    logger.exception("releasing %s failed", "every batch" if batch_id is None else batch_id)

    async def released(self) -> None:
        """Wait until all requested releases and deferred unheld leases are handled."""
        while running := [
            task for task in (*self.releasers.values(), *self.unheld_releases.values()) if not task.done()
        ]:
            await asyncio.shield(asyncio.gather(*running))

    async def release(self, batch_id: UUID | None = None) -> None:
        """Make waiting actions whose parents are all done ready, once the cache holds each parent's entry.

        A parent the cache doesn't hold is re-queued; a parent the cache can't be asked about leaves its children
        waiting for the next sweep. Each batch's actions are made ready as soon as the cache has answered for that
        batch's parents, so a slow answer holds up only its own batch. No transaction is open during the cache
        requests. A pass that takes RELEASE_SLOW_SECONDS or more is logged. Each pass first marks done the copies of
        builds other batches finished (see _finish_peers), so the children that frees are released in the same pass.
        """
        transactions = asyncio.Semaphore(RELEASE_TRANSACTIONS)
        while True:
            started = time.monotonic()
            finishing = list(self.peers_done) if batch_id is None else [batch_id]
            for batch, result in zip(
                finishing,
                await asyncio.gather(
                    *(self._finish_peers(batch, transactions) for batch in finishing), return_exceptions=True
                ),
                strict=True,
            ):
                if isinstance(result, BaseException):
                    if not isinstance(result, Exception):
                        raise result
                    logger.error("finishing the copies in %s failed", batch, exc_info=result)
            async with self.engine.connect() as conn:
                if batch_id is None:
                    rows = await conn.execute(sql.RELEASABLE_ALL)
                else:
                    rows = await conn.execute(sql.RELEASABLE_BATCH, {"batch_id": batch_id})
                candidates: defaultdict[UUID, dict[str, list[tuple[str, str]]]] = defaultdict(dict)
                for row in rows:
                    candidates[row.batch_id][row.input_key] = list(row.parents)
            limit = asyncio.Semaphore(RELEASE_CACHE_CHECKS)
            results = await asyncio.gather(
                *(self._release_batch(batch, actions, limit, transactions) for batch, actions in candidates.items()),
                return_exceptions=True,  # one batch's failure doesn't cut the others' releases short
            )
            for batch, result in zip(candidates, results, strict=True):
                if isinstance(result, BaseException):
                    if not isinstance(result, Exception):
                        raise result
                    logger.error("releasing %s failed", batch, exc_info=result)
            if (seconds := time.monotonic() - started) >= RELEASE_SLOW_SECONDS:
                logger.warning(
                    "releasing %s took %.1f s: %d candidates in %d batches",
                    "every batch" if batch_id is None else batch_id,
                    seconds,
                    sum(map(len, candidates.values())),
                    len(candidates),
                )
            if True not in results:
                return

    async def _release_batch(
        self,
        batch_id: UUID,
        candidates: dict[str, list[tuple[str, str]]],
        limit: asyncio.Semaphore,
        transactions: asyncio.Semaphore,
    ) -> bool:
        """``release`` of the ``candidates`` of one batch, their parents' cache checks ``limit`` and its
        transactions ``transactions`` at a time with the other batches' of the pass. Whether it re-queued a parent."""
        present = await self._in_cache_all({ac_key for parents in candidates.values() for _, ac_key in parents}, limit)
        ready = [key for key, parents in candidates.items() if all(present[ac_key] for _, ac_key in parents)]
        if ready:
            # Taking the batch's lock before its actions', as every other writer does.
            with self._reading_check_wakes() as read:
                async with transactions, self._batch_transaction(batch_id) as conn:
                    if await self._lock_batch(conn, batch_id) != "running":
                        return False
                    # Completion requests another release once it has applied the refusal.
                    releasable = [key for key in ready if (batch_id, key) not in self.holds.pending_refusals]
                    rows = list(await conn.execute(
                        sql.MAKE_READY, {"of_batch": batch_id, "keys": releasable},
                    )) if releasable else []
                    await records.queue_changes(
                        conn, batch_id, "ready", [records.QueueChange(row.input_key, "ready") for row in rows],
                    )
                made_ready = [
                    row for row in rows if read.allows(batch_id, row.input_key, marked=row.check_mark is not None)
                ]
            self._batch_changed(batch_id)
            self._forget_rankings(batch_id, {row.tier for row in made_ready})
            if any(row.action_class == "run" for row in made_ready):
                self._runs_changed()
            builds = Counter(row.tier for row in made_ready if row.action_class == "build")
            ready_standard, ready_high = max(1, builds.total()), max(1, builds["high"])
            for row in sorted(made_ready, key=lambda row: row.tier != "high"):
                ready = ready_high if row.tier == "high" else ready_standard
                self._wake_ready(batch_id, row, ready)
        requeued = False
        for parents in candidates.values():
            for parent, ac_key in parents:
                if present[ac_key] is False:
                    async with transactions:
                        requeued |= await self._requeue_evicted(batch_id, parent)
        return requeued

    async def expire_leases(self) -> None:
        """Send the actions of expired leases back to waiting, or fail them once they used up their attempts.

        A lease its batch revoked (``_end_batch``, ``fail_overdue``) is kept ``lease_seconds`` longer, for its worker to
        report the log of the action it stopped. ``sweep`` asks for their release afterwards.
        """
        async with self.engine.connect() as conn:
            expired = list(
                await conn.execute(
                    sa.text(
                        # Only expired leases' batches, each by key: a join reads every batch retention keeps.
                        "SELECT l.attempt_token, l.batch_id FROM leases l "
                        "WHERE l.expires_at <= now() AND l.expires_at <= now() - CASE WHEN ("
                        "SELECT b.state = 'running' AND b.failure IS NULL FROM batches b WHERE b.id = l.batch_id"
                        ") THEN interval '0' ELSE make_interval(secs => :lease) END"
                    ),
                    {"lease": self.settings.lease_seconds},
                )
            )
        for token, batch_id in expired:
            await self._end_lease(token, batch_id)

    async def release_unheld(self, worker: str, held: str | None, before: datetime) -> None:
        """End the live leases of ``worker`` claimed ``before`` the claim that just ``held`` one arrived: it claims
        only while it runs nothing, so it holds none of them. The answer to the claim that took each never reached it
        (it gave up waiting for a slow coordinator), or it gave up reporting the result. Cleanup is deferred when
        the batch's write turn is busy or no pool permit is available. An unheld lease uses the same interruption
        allowance as an ``unavailable`` result. A lease claimed since may be one the worker runs: it gave up on
        this claim and claimed again before this ran."""
        try:
            async with self.engine.connect() as conn:
                unheld = list(await conn.execute(sql.UNHELD_LEASES, {"worker": worker, "held": held, "before": before}))
        except DATABASE_UNAVAILABLE:
            if held is None:
                raise
            logger.warning("could not find unheld leases for worker %s", worker, exc_info=True)
            return
        await self._end_unheld(unheld, best_effort=held is not None)

    async def _end_unheld(self, unheld: list[sa.Row[tuple[UUID, UUID]]], *, best_effort: bool) -> None:
        for token, batch_id in unheld:
            if token in self.unheld_releases:
                continue
            if self.batch_turns.busy(batch_id):
                self.unheld_releases[token] = asyncio.create_task(self._finish_unheld_in_background(token, batch_id))
            else:
                await self._finish_unheld(token, batch_id, best_effort=best_effort)

    async def _finish_unheld_in_background(self, token: UUID, batch_id: UUID) -> None:
        try:
            await self._finish_unheld(token, batch_id, best_effort=True)
        finally:
            del self.unheld_releases[token]

    async def _finish_unheld(self, token: UUID, batch_id: UUID, *, best_effort: bool) -> None:
        try:
            await self._end_lease(token, batch_id, unheld=True)
        except DATABASE_UNAVAILABLE:
            if not best_effort:
                raise
            logger.warning("could not release unheld lease %s", token, exc_info=True)
        self.request_release(batch_id)

    async def _end_lease(
        self, token: UUID, batch_id: UUID, *, unheld: bool = False, given_back: bool = False
    ) -> None:
        """Only an unheld or unanswered claim can end a lease that is still live."""
        placement = self.hosts.leases.get(token) or self.hosts.restored_leases.get(token)
        async with self._revoking_transaction(batch_id) as (conn, revoked):
            await self._lock_batch(conn, batch_id)
            lease = (
                await conn.execute(
                    sa.text(
                        "DELETE FROM leases WHERE attempt_token = :token AND expires_at > now() "
                        "RETURNING input_key, worker, expires_at"
                    )
                    if unheld or given_back
                    else sa.text(
                        "DELETE FROM leases WHERE attempt_token = :token AND expires_at <= now() "
                        "RETURNING input_key, worker, expires_at"
                    ),
                    {"token": token},
                )
            ).first()
            if lease is None:
                return
            action = (
                await conn.execute(
                    sa.text(
                        "SELECT a.input_key, a.spec_sha256, a.theory, a.state, a.attempts, a.interruptions, "
                        "a.class AS action_class, a.ahead, a.remaining_deps, b.ahead_cap IS NOT NULL AS ahead_batch "
                        "FROM actions a JOIN batches b ON b.id = a.batch_id "
                        "WHERE a.batch_id = :batch_id AND a.input_key = :input_key FOR UPDATE OF a"
                    ),
                    {"batch_id": batch_id, "input_key": lease.input_key},
                )
            ).one()
            expired_at = None if given_back or unheld else lease.expires_at
            if action.state != "running":
                await records.close_attempts(conn, [token], records.AttemptEnd(
                    "revoked", "attempt", action.state, expired=expired_at,
                ), release=True)
                await conn.commit()
                self._stopped_child(token, placement)
                return
            left_state = "waiting"
            counted: records.Counted = "attempt"
            batch_failure = None
            ahead_freed = action.ahead_batch
            if given_back:
                counted = "none"
                await self._retry(
                    conn, batch_id, lease.input_key, ahead_batch=action.ahead_batch, refund="attempt", preserve_ready=True,
                )
            elif unheld and action.interruptions < self.settings.max_interruptions:
                counted = "interruption"
                await self._retry(
                    conn, batch_id, lease.input_key, ahead_batch=action.ahead_batch, refund="unavailable",
                    unheld_detail=f"{lease.worker} went on without this lease: its claim's answer or its result was lost",
                )
            elif action.ahead == "ahead" and action.remaining_deps > 0:
                # Only a lease lost while still waiting on parents abandons loading ahead.
                counted = "none"
                await self._retry(conn, batch_id, lease.input_key, ahead_batch=True, refund="ahead-abandoned")
                ahead_freed = True
            else:
                # The worker never reported, so all there is to go on is which workers lost it: the detail lists
                # those of the expiries in a row.
                self._log_memory_outcome(
                    batch_id, lease.input_key, action.theory, action.attempts, "failed", "lease-expired"
                )
                final = action.attempts >= self.settings.max_attempts
                detail = await conn.scalar(
                    sa.text(
                        "UPDATE actions SET last_failure = CASE WHEN class = 'run' AND CAST(:final AS boolean) "
                        "THEN 'internal' ELSE :failure END, failure_detail = CASE "
                        "WHEN last_failure = 'lease expired' AND failure_detail IS NOT NULL "
                        "THEN failure_detail || ', ' || :worker ELSE :worker END "
                        "WHERE batch_id = :batch_id AND input_key = :input_key RETURNING failure_detail"
                    ),
                    {"batch_id": batch_id, "input_key": lease.input_key, "worker": lease.worker, "final": final,
                     "failure": f"lease expired {action.attempts} times" if final else "lease expired"},
                )
                if final:
                    left_state = "failed"
                    batch_failure = await self._fail(
                        conn, batch_id, lease.input_key, action.action_class,
                        f"{action.theory}: lease expired {action.attempts} times: {detail}",
                    )
                else:
                    await self._retry(conn, batch_id, lease.input_key, ahead_batch=action.ahead_batch)
            outcome = "give_back" if given_back else "unheld" if unheld else "expired"
            ended = await records.close_attempts(conn, [token], records.AttemptEnd(
                outcome, counted, left_state, expired=expired_at,
            ), release=False)
            if action.action_class == "build":
                await records.release_keys(
                    conn, [records.BuildRelease(batch_id, action.input_key, action.spec_sha256)], expired_at or ended,
                )
            if left_state == "failed":
                await self._finish_failed_action(conn, batch_id, batch_failure)
        self._forget_lease(token)
        # After the commit, so the claims woken see the slots of the cap this freed.
        await self._wake_revocation_peers(batch_id, revoked)
        self._refresh_check_wakes()
        if action.action_class == "run":
            self._runs_changed()
        if placement is not None:
            self._wake_freed_room(placement.host)
        if ahead_freed:
            self._ahead_changed()
        self._wake_peers(await self._peers(batch_id, action))
        self._batch_changed(batch_id)

    async def fail_overdue(self) -> None:
        """Fail batches past the global deadline and log or enforce earlier requested deadlines."""
        hours = self.settings.batch_deadline_hours
        enforce = self.settings.enforce_batch_deadlines
        async with self.engine.connect() as conn:
            overdue = await records.overdue_batches(conn, timedelta(hours=hours))
            if not enforce:
                await self._report_deadline_shadow(conn, overdue)
        for batch in overdue:
            if not batch.global_due and not enforce:
                continue
            batch_id = batch.id
            deadline = batch.deadline_s
            detail = (
                f"still running after {deadline:g} s"
                if enforce and deadline is not None and deadline < hours * 3600
                else f"still running after {hours:g} h"
            )
            failure = f"deadline: {detail}"
            async with self._revoking_transaction(batch_id) as (conn, revoked):
                if await self._lock_batch(conn, batch_id) != "running":
                    continue
                if await self._finish_if_done(conn, batch_id):
                    pass  # Its last build committed but it wasn't ended yet (see _finish_when_done): done, not overdue.
                elif not await conn.scalar(
                    sa.text("SELECT EXISTS (SELECT 1 FROM leases WHERE batch_id = :id)"), {"id": batch_id}
                ):
                    await self._end_batch(conn, batch_id, "failed", failure)
                elif await conn.scalar(sa.text("SELECT failure IS NULL FROM batches WHERE id = :id"), {"id": batch_id}):
                    # The batch stays running until its workers report the logs of the actions they stop, or their
                    # leases go, so the client following it gets those logs.
                    await conn.execute(
                        sa.text("UPDATE batches SET failure = :failure WHERE id = :id"),
                        {"id": batch_id, "failure": failure},
                    )
                    await conn.execute(
                        sa.text(
                            "UPDATE actions SET last_failure = 'deadline', failure_detail = :detail "
                            "WHERE batch_id = :id AND state = 'running'"
                        ),
                        {"id": batch_id, "detail": detail},
                    )
                    await self._cancel_unfinished(conn, batch_id)
            await self._wake_revocation_peers(batch_id, revoked)
            self._refresh_check_wakes()
            self._batch_changed(batch_id)

    async def _report_deadline_shadow(
        self, conn: AsyncConnection, overdue: list[records.OverdueBatch],
    ) -> None:
        self._shadowed_deadlines.intersection_update(batch.id for batch in overdue if not batch.global_due)
        for batch in overdue:
            deadline = batch.deadline_s
            if batch.global_due or deadline is None or batch.id in self._shadowed_deadlines:
                continue
            snapshot = await records.deadline_snapshot(conn, batch.id)
            if snapshot is None:
                continue
            deadlines_logger.info(
                "would-fail batch_id=%s deadline_s=%g elapsed_s=%.3f batch_state=running "
                "waiting=%d ready=%d running=%d first_claim_s=%s queue_startup_overran=%s",
                batch.id, deadline, batch.elapsed_s, snapshot.waiting, snapshot.ready, snapshot.running,
                snapshot.first_claim_s, snapshot.first_claim_s is None or snapshot.first_claim_s >= deadline,
            )
            self._shadowed_deadlines.add(batch.id)

    async def delete_expired(self) -> None:
        """Delete terminal batches past the retention period, a bounded number at a time, and stale peak hints."""
        while True:
            async with self.engine.begin() as conn:
                deleted = await conn.execute(
                    sa.text(
                        "DELETE FROM batches WHERE id IN (SELECT id FROM batches WHERE state <> 'running' "
                        "AND created_at < now() - make_interval(hours => :hours) LIMIT 100)"
                    ),
                    {"hours": self.settings.retention_hours},
                )
            if deleted.rowcount < 100:
                break
        async with self.engine.begin() as conn:
            await records.sweep(conn, self.settings.retention_hours)
            await conn.execute(
                sa.text(
                    "WITH locked AS (SELECT package, theory, profile FROM peak_hints "
                    "WHERE updated_at < now() - make_interval(days => :days) "
                    "ORDER BY package, theory, profile FOR UPDATE) "
                    "DELETE FROM peak_hints h USING locked l "
                    "WHERE (h.package, h.theory, h.profile) = (l.package, l.theory, l.profile)"
                ),
                {"days": self.settings.hint_ttl_days},
            )

    async def check_summary(self, since: datetime, until: datetime) -> CheckSummary:
        async with self.engine.connect() as conn:
            await conn.execution_options(isolation_level="REPEATABLE READ", postgresql_readonly=True)
            async with conn.begin():
                return await summarize(conn, since, until)

    async def record_startup(self) -> None:
        now = self.clock()
        grace = revoked_room_ttl(self.settings.lease_seconds)
        async with self.engine.connect() as conn:
            restored = await records.restore_room_leases(conn)
            recent = await records.restore_recent_room(conn, now - RESULT_ROOM_TTL, grace)
            check_hosts = await records.restore_check_hosts(conn, now - timedelta(seconds=HOST_REPORT_SECONDS))
        self.hosts.restore(restored, recent, check_hosts, now, grace)
        await self.hosts.spans.record_startup(self.engine, now)
        if self.settings.enforce_batch_deadlines:
            await self.fail_overdue()

    async def flush_spans(self, *, stopping: bool = False) -> None:
        through = self.clock()
        if not stopping:
            self.hosts.observe_states(through)
        await self.hosts.spans.flush(self.engine, through, stopping=stopping)

    async def queue(self) -> QueueStatus:
        """Unfinished actions, the burst target including current demand, recent hosts, and the last scale run."""
        async with self.engine.connect() as conn:
            samples = await self._burst_samples(conn, self.clock())
            counts = await self._read_counts(conn, sql.COUNT_UNFINISHED)
        now = self.clock()
        self._forget_silent_hosts(now)
        warm, burst = self.hosts.quarantined_workers(lambda: now)
        samples.append((now, self._burst_demand(counts, warm, burst)))
        desired = self._held_burst_target(samples, now)
        hosts = [
            HostStatus(
                observation.report,
                round((now - observation.at).total_seconds(), 1),
                self.hosts.quarantine(host_id, self.clock),
                len(self.hosts.workers.get(host_id, ())),
                self.hosts.check_status(host_id),
            )
            for host_id, observation in self.hosts.reports.items()
        ]
        return QueueStatus(
            counts,
            desired,
            sorted(hosts, key=lambda h: h.report.id),
            self._phase_totals(now),
            self.scaler,
            replace(self.locality),
        )

    def _forget_silent_hosts(self, now: datetime) -> None:
        forgotten = self.hosts.forget_silent(now)
        if forgotten:
            for host in self.check_ready.keys() - self.hosts.check_workers.keys():
                del self.check_ready[host]
            for host in self.waiting_for_room.keys() - self.hosts.host_bases.keys():
                self._wake_freed_room(host)
            for host in self.ordinary_ready.keys() - self.hosts.host_bases.keys() - self.hosts.workers.keys():
                del self.ordinary_ready[host]
        self.ahead_workers = {(h, w) for h, w in self.ahead_workers if w in self.hosts.workers.get(h, ())}
        index = self.locality_index
        gone = index.expired_hosts(now, self.hosts.workers.keys() | self.hosts.check_workers.keys())
        if gone:
            kept = set().union(*(index.host_keys.get(host, {}) for host in self._kept_hosts()))
            for host in gone:
                keys = index.forget_host(host)
                self.locality.hosts_left += 1
                self.locality.keys_left += len(keys)
                self.locality.keys_lost += sum(key not in kept for key in keys)
        self.hosts.forget_quarantines()
        self.last_missed = {host: at for host, at in self.last_missed.items() if host in index.host_keys}
        for upload in [p for p in self.holds.publication_attempts() if not self.hosts.has_sightings(p.host, p.kind)]:
            self._end_publication(upload, "lost")
        if forgotten or gone:
            self._refresh_check_wakes()

    async def _read_counts(self, conn: AsyncConnection, statement: sa.TextClause) -> QueueCounts:
        now = self.clock()
        tracked = self.holds.checks.copy()
        excluded = {
            key for key, check in tracked.items() if self.hosts.host_bases and self._route_check(check, now).hosts
        }
        self.packing_sequence += 1
        read = _PackingRead(self.packing_sequence, tracked, excluded)
        self.packing_reads.add(read)
        try:
            counts = await self._counts(conn, statement, read)
        finally:
            self.packing_reads.remove(read)
        self._count_ready(counts, read)
        return counts

    async def _counts(
        self, conn: AsyncConnection, statement: sa.TextClause, read: _PackingRead | None = None,
    ) -> QueueCounts:
        """The actions ``statement`` counts, by state and tier; see COUNT_UNFINISHED."""
        count: defaultdict[tuple[str, str], int] = defaultdict(int)
        runs: defaultdict[str, int] = defaultdict(int)
        high_run = 0
        ready_high_run = 0
        priorities: defaultdict[str, int] = defaultdict(int)
        tracked = read.tracked if read is not None else {}
        excluded = read.excluded if read is not None else set()
        for state, tier, action_class, prioritized, n, batch_id, input_key in await conn.execute(
            statement, {
                "outlined": list(self.outlined_tokens), "check_batches": [batch for batch, _ in tracked],
                "check_keys": [key for _, key in tracked], "held": [key in excluded for key in tracked],
            }
        ):
            if state == "tracked" and read is not None:
                read.observed.add((batch_id, input_key))
                read.held[tier] += n
                continue
            if state in ("ahead", "claimable"):
                count[state, tier] += n
                continue
            if prioritized and action_class == "build":
                priorities[state] += n
            count[state, tier] += n
            if action_class == "run":
                runs[state] += n
                if tier == "high" and state in ("ready", "running"):
                    high_run += n
                if tier == "high" and state == "ready":
                    ready_high_run += n
        return QueueCounts(
            waiting=count["waiting", "standard"] + count["waiting", "high"],
            ready_standard=count["ready", "standard"],
            ready_high=count["ready", "high"],
            running_standard=count["running", "standard"],
            running_high=count["running", "high"],
            ready_run=runs["ready"],
            running_run=runs["running"],
            high_run=high_run,
            ready_high_run=ready_high_run,
            ready_priority=priorities["ready"],
            running_priority=priorities["running"],
            waiting_ahead_standard=count["ahead", "standard"],
            waiting_ahead_high=count["ahead", "high"],
            claimable_standard=count["claimable", "standard"],
            claimable_high=count["claimable", "high"],
        )

    async def sweep(self) -> None:
        """The periodic pass: expired leases, overdue and finished batches, a release of every batch in the background (for actions those
        leases or a failed HEAD left waiting), retention, then the burst worker target, which the scale command gets
        whenever it changes.

        The demand samples behind the target are in the database, so a restarted coordinator keeps holding it. A
        failing scale command is logged and retried on the next sweep; it never stops the sweep.
        """
        trusted_since = asyncio.get_running_loop().time() - IN_CACHE_TRUST_SECONDS
        self.found_in_cache = {key: at for key, at in self.found_in_cache.items() if at > trusted_since}
        if freed := self.hosts.expire_finishing(self.clock()):
            self._refresh_check_wakes()
            for host in freed:
                self._wake_freed_room(host)
        await self.expire_leases()
        await self.fail_overdue()
        await self.finish_done()
        self.request_release()
        await self.delete_expired()
        await self.scale()

    def request_scale(self) -> None:
        """Coalesce batch intake into background scale checks, without delaying the response on the scaler."""
        if self.settings.scale_cmd is None:
            return
        self.scale_pending = True
        if self.scale_task is None or self.scale_task.done():
            self.scale_task = asyncio.create_task(self._run_scales())

    async def _run_scales(self) -> None:
        while self.scale_pending:
            self.scale_pending = False
            try:
                await self.scale()
            except Exception:
                logger.exception("background scale check failed")

    async def scale(self) -> None:
        """Sample demand and apply its held target, serialized with intake and periodic checks."""
        async with self.scale_lock:
            async with self.engine.connect() as conn:
                counts = await self._read_counts(conn, sql.COUNT_ACTIVE)
                now = self.clock()
                await self._report_ready_starvation(conn, counts, now)
            self._forget_silent_hosts(now)
            warm, burst = self.hosts.quarantined_workers(lambda: now)
            demand = self._burst_demand(counts, warm, burst)
            scale_cmd = self.settings.scale_cmd
            blocked = self.hosts.memory_blocked_warm_workers(now, self.claiming.keys()) if scale_cmd is not None else 0
            shadow_demand = self._burst_demand(counts, warm + blocked, burst) if blocked else demand
            async with self.engine.begin() as conn:
                await conn.execute(
                    sa.text("DELETE FROM burst_demand WHERE at < CAST(:now AS timestamptz) - make_interval(secs => :hold)"),
                    {"now": now, "hold": max(self._burst_demand_history_s, BURST_DEMAND_MIN_RETENTION_S)},
                )
                await conn.execute(
                    sa.text("INSERT INTO burst_demand (at, workers) VALUES (:now, :workers)"),
                    {"now": now, "workers": demand},
                )
                samples = await self._burst_samples(conn, now)
            desired = self._held_burst_target(samples, now)
            if scale_cmd is None:
                return
            shadow = self._shadow_burst_target(samples, now, demand, shadow_demand)
            scaling_logger.info(
                "would-target=%d target=%d candidate-demand=%d demand=%d blocked-warm=%d ready-standard=%d",
                desired if shadow is None else shadow, desired, shadow_demand, demand, blocked, counts.ready_standard,
            )
            last = self.scaler
            if last is not None and last.error is None and last.workers == desired:
                return
            try:
                await self._scale(scale_cmd, desired)
            except (OSError, ScaleCommandError) as error:
                logger.warning("scaling to %d burst workers failed: %s", desired, error)
                self.scaler = ScaleRun(desired, now, str(error))
                return
            self.scaler = ScaleRun(desired, now, None)

    async def _report_ready_starvation(self, conn: AsyncConnection, counts: QueueCounts, now: datetime) -> None:
        if not (counts.claimable_standard or counts.claimable_high):
            self._claimable_since = None
            return
        if self._claimable_since is None:
            self._claimable_since = now
        wait = now - self._claimable_since
        window = timedelta(seconds=600)
        if wait >= window and not await records.claimed_since(conn, now - window):
            logger.warning(
                "ready_starved wait_s=%.0f window_s=600 claimable_standard=%d claimable_high=%d successful_claims=0",
                wait.total_seconds(), counts.claimable_standard, counts.claimable_high,
            )

    @property
    def _burst_demand_history_s(self) -> float:
        return _burst_demand_window(self.settings.scale_down_hold_s, self.settings.scale_up_hold_s)

    async def _burst_samples(self, conn: AsyncConnection, now: datetime) -> list[tuple[datetime, int]]:
        rows = await conn.execute(sql.BURST_DEMAND, {"now": now, "hold": self._burst_demand_history_s})
        return [(at, workers) for at, workers in rows]

    def _held_burst_target(self, samples: list[tuple[datetime, int]], now: datetime) -> int:
        """The held target, which may rise at once to the free workers or the slots of the burst hosts live at the
        time: only demand beyond both, which needs new hosts, waits for the scale-up hold. The slots are recorded at
        each check, so the replay admits each sample with those of its time; it has none from before a restart."""
        while self.live_slots and self.live_slots[-1][0] >= now:
            self.live_slots.pop()
        self.live_slots.append((now, self.hosts.live_burst_slots(now, self.claiming.keys(), self.clock)))
        since = now - timedelta(seconds=self._burst_demand_history_s)
        while self.live_slots[0][0] < since:
            self.live_slots.popleft()
        return self._replay_burst_target(samples, now)

    def _shadow_burst_target(
        self, samples: list[tuple[datetime, int]], now: datetime, demand: int, shadow_demand: int,
    ) -> int | None:
        # Use the durable live sample for any time this process did not observe.
        since = now - timedelta(seconds=self._burst_demand_history_s)
        self.shadow_demands = {sample: value for sample, value in self.shadow_demands.items() if sample[0] >= since}
        if shadow_demand != demand:
            self.shadow_demands[now, demand] = shadow_demand
        if not self.shadow_demands:
            return None
        shadow = ((at, self.shadow_demands.get((at, workers), workers)) for at, workers in samples)
        return self._replay_burst_target(shadow, now)

    def _replay_burst_target(self, samples: Iterable[tuple[datetime, int]], now: datetime) -> int:
        return held_target(
            samples,
            now,
            down_hold_s=self.settings.scale_down_hold_s,
            up_hold_s=self.settings.scale_up_hold_s,
            free_workers=self.settings.scale_up_free_workers,
            cap=self.settings.max_burst_workers,
            live_slots=self.live_slots,
        )

    async def _scale(self, scale_cmd: str, workers: int) -> None:
        process = await asyncio.create_subprocess_exec(*shlex.split(scale_cmd), str(workers))
        try:
            code = await asyncio.wait_for(process.wait(), SCALE_CMD_TIMEOUT_S)
        except asyncio.CancelledError:
            if process.returncode is None:
                process.kill()
            await process.wait()
            raise
        except TimeoutError:
            process.kill()
            await process.wait()
            raise ScaleCommandError(f"{scale_cmd} {workers} ran longer than {SCALE_CMD_TIMEOUT_S} s") from None
        if code != 0:
            raise ScaleCommandError(f"{scale_cmd} {workers} exited {code}")

    async def _in_cache_all(self, ac_keys: set[str], limit: asyncio.Semaphore) -> dict[str, bool | None]:
        """``_in_cache`` of each of ``ac_keys``, all at once."""
        keys = list(ac_keys)
        return dict(zip(keys, await asyncio.gather(*(self._in_cache(key, limit) for key in keys)), strict=True))

    async def _in_cache(self, ac_key: str, limit: asyncio.Semaphore) -> bool | None:
        """Whether the cache holds entry ``ac_key``; None when the cache can't tell. A request it sends waits for
        ``limit``.

        The entry's blobs aren't asked about: holbuild uploads them before it, and one that expires before it makes
        the children that restore it report ``input-missing`` for the parent, which re-queues the parent. Asking
        would cost a request per blob, and bazel-remote can't answer ``HEAD`` for a blob only its proxy backend
        holds without copying it from there first.

        An entry found is taken to be there for ``IN_CACHE_TRUST_SECONDS`` without asking again, and
        concurrent calls share one check, since each completion releases its batch and every concurrent release
        would otherwise ask about the same parents. One evicted meanwhile makes its children report
        ``input-missing``, which forgets every entry found and every check under way.
        """
        now = asyncio.get_running_loop().time()
        if now - self.found_in_cache.get(ac_key, -IN_CACHE_TRUST_SECONDS) < IN_CACHE_TRUST_SECONDS:
            return True
        check = self.cache_checks.get(ac_key)
        if check is None:
            check = asyncio.create_task(self._check_cache(ac_key, limit))
            self.cache_checks[ac_key] = check

            def done(_: object) -> None:
                if self.cache_checks.get(ac_key) is check:
                    del self.cache_checks[ac_key]

            check.add_done_callback(done)
        # Shielded, so a caller cancelled leaves the check to the others.
        return await asyncio.shield(check)

    def _forget_cache_findings(self) -> None:
        self.found_in_cache.clear()
        self.cache_checks.clear()
        self.cache_forgotten += 1

    def cache_members(self) -> list[str]:
        return [node_identity(url) for url in self.cache_nodes]

    async def _check_cache(self, ac_key: str, limit: asyncio.Semaphore) -> bool | None:
        forgotten = self.cache_forgotten
        missing = False
        failed = False
        failure: httpx.Response | None = None
        # A parent entry may exist only on its writer's nearest node until it reaches shared storage.
        # Only unanimous 404s establish a miss.
        for node in ranked_nodes(self.cache_nodes, ac_key):
            try:
                async with limit:
                    response = await self.cache.get(f"{node}/ac/{ac_key}")
            except httpx.HTTPError:
                failed = True
                continue
            if response.status_code == 200:
                if self.cache_forgotten == forgotten:  # else an input went missing since this check began
                    self.found_in_cache[ac_key] = asyncio.get_running_loop().time()
                return True
            if response.status_code == 404:
                missing = True
                continue
            failed = True
            failure = response
            if response.status_code != 429 and not 500 <= response.status_code < 600:
                break
        if missing and not failed:
            return False
        if failure is not None:
            request = failure.request
            logger.warning(
                "%s %s answered %d; its children wait for the next sweep",
                request.method,
                request.url.path,
                failure.status_code,
            )
        return None

    async def _requeue_evicted(self, batch_id: UUID, parent: str) -> bool:
        """Re-queue a done parent whose key the cache no longer holds; True when it was."""
        async with self._revoking_transaction(batch_id) as (conn, revoked):
            batch = (
                await conn.execute(
                    sa.text("SELECT state, ahead_cap FROM batches WHERE id = :id FOR NO KEY UPDATE"), {"id": batch_id}
                )
            ).first()
            if batch is None or batch.state != "running":
                return False
            action = (
                await conn.execute(
                    sa.text(
                        "SELECT theory, state, attempts FROM actions "
                        "WHERE batch_id = :batch_id AND input_key = :input_key FOR UPDATE"
                    ),
                    {"batch_id": batch_id, "input_key": parent},
                )
            ).one()
            if action.state != "done":
                return False
            requeued = action.attempts < self.settings.max_attempts
            if requeued:
                await self._requeue(conn, batch_id, parent, ahead_batch=batch.ahead_cap is not None)
            else:
                first = f"theory {parent}"
                await self._fail_evicted_parent(
                    conn,
                    batch_id,
                    parent,
                    f"resubmit: {action.theory} ({first}) is not in the cache after it built"
                    f"{await self._also_missing(conn, batch_id, first)}",
                )
        await self._wake_revocation_peers(batch_id, revoked)
        if not requeued:
            self._refresh_check_wakes()
        self._batch_changed(batch_id)
        return requeued

    async def _input_missing(
        self, conn: AsyncConnection, batch_id: UUID, input_key: str, theory: str, attempts: int, result: Result,
        *, ahead_batch: bool,
    ) -> MissingInputResolution:
        """Handle ``input-missing``: re-queue a missing theory the batch builds, and retry on anything else, since a
        restore that fails on a network error reports its input missing too; once the action used up its
        attempts, fail the batch for resubmission.

        The missing theory may be a transitive dependency, which the batch has no edge for; the edge added here
        holds the action back until that theory is rebuilt and the cache holds it again. One the batch is still to
        build costs the action no attempt, and holds it back from claims ahead too.
        """
        missing = result.missing
        more = [f"{item.kind} {item.key}" for item in result.missing_more]
        rebuilt = None
        if missing is not None and missing.kind == "theory":
            rebuilt = await conn.scalar(
                sa.text("SELECT theory FROM actions WHERE batch_id = :batch_id AND input_key = :input_key"),
                {"batch_id": batch_id, "input_key": missing.key},
            )
            parent_state = await conn.scalar(
                sa.text("SELECT state FROM actions WHERE batch_id = :batch_id AND input_key = :key"),
                {"batch_id": batch_id, "key": missing.key},
            )
            if parent_state in ("failed", "cancelled"):
                await self._skip(conn, batch_id, input_key, f"skipped because of {rebuilt} ({missing.key})")
                return MissingInputResolution("cancelled")
            if parent_state in ("waiting", "ready", "running") and await self._add_edge(
                conn, batch_id, input_key, missing.key
            ):
                # The batch hasn't built it yet: the action found an earlier build's entry the cache no longer holds
                # whole. That costs no attempt, and the action waits for the build: claimed ahead of it again, it
                # would find the same entry.
                await conn.execute(
                    sa.text(
                        "UPDATE actions SET attempts = attempts - 1, "
                        "ahead = CASE WHEN :ahead_batch THEN 'abandoned' ELSE ahead END "
                        "WHERE batch_id = :batch_id AND input_key = :input_key"
                    ),
                    {"batch_id": batch_id, "input_key": input_key, "ahead_batch": ahead_batch},
                )
                self._remember_missing(batch_id, input_key, more)
                await self._back_to_waiting(conn, batch_id, input_key, ahead_batch=ahead_batch)
                await self._requeue(conn, batch_id, missing.key, ahead_batch=ahead_batch)
                return MissingInputResolution("waiting", refunded=True)
        if attempts >= self.settings.max_attempts:
            await self._set_state(conn, batch_id, input_key, "failed")
            what = f"{missing.kind} {missing.key}" if missing else "an input"
            if rebuilt is not None:
                what = f"{rebuilt} ({what})"
            # A holbuild before 0.14.89 reads the first theory named, or else a blob: after a missing blob, or no
            # missing input named, it is named alone.
            also = (
                await self._also_missing(conn, batch_id, f"theory {missing.key}", more)
                if missing is not None and missing.kind == "theory"
                else ""
            )
            return MissingInputResolution(
                "failed", resubmit=f"resubmit: {theory} is still missing {what} after {attempts} attempts{also}",
            )
        elif (
            rebuilt is not None and missing is not None and await self._add_edge(conn, batch_id, input_key, missing.key)
        ):
            # The batch rebuilds the first; the others may be inputs it doesn't.
            self._remember_missing(batch_id, input_key, more)
            await self._back_to_waiting(conn, batch_id, input_key, ahead_batch=ahead_batch)
            await self._requeue(conn, batch_id, missing.key, ahead_batch=ahead_batch)
        else:
            self._remember_missing(batch_id, input_key, ([f"{missing.kind} {missing.key}"] if missing else []) + more)
            await self._retry(conn, batch_id, input_key, ahead_batch=ahead_batch)
        return MissingInputResolution("waiting")

    def _remember_missing(self, batch_id: UUID, input_key: str, items: list[str]) -> None:
        """Remember the inputs action ``input_key`` of the batch found missing, in place of those it found before."""
        self.missing_inputs.setdefault(batch_id, {})[input_key] = items
        if len(self.missing_inputs) > MAX_MISSING_BATCHES:
            del self.missing_inputs[next(iter(self.missing_inputs))]

    async def _also_missing(
        self, conn: AsyncConnection, batch_id: UUID, first: str, own: list[str] | None = None
    ) -> str:
        """The tail of a ``resubmit:`` failure naming ``first``: ``own``, then the inputs the batch's unfinished
        actions last found missing, deduplicated, so that the resubmission rebuilds them all at once. An action
        that finished since (built here or by another batch, failed or skipped) is left out."""
        remembered = self.missing_inputs.get(batch_id, {})
        unfinished = (
            set(
                await conn.scalars(
                    sa.text(
                        "SELECT input_key FROM actions WHERE batch_id = :batch_id "
                        "AND state IN ('waiting', 'ready', 'running') AND input_key = ANY(:keys)"
                    ),
                    {"batch_id": batch_id, "keys": list(remembered)},
                )
            )
            if remembered
            else set()
        )
        others = [item for key, items in remembered.items() if key in unfinished for item in items]
        named = [item for item in dict.fromkeys((own or []) + others) if item != first]
        return f"; also missing {', '.join(named)}" if named else ""

    async def _add_edge(self, conn: AsyncConnection, batch_id: UUID, child: str, parent: str) -> bool:
        """Make ``child`` depend on ``parent``, updating the priorities it changes; False, adding nothing, when the
        edge would close a cycle: a theory can't be missing itself or a theory that depends on it, so the result is
        wrong and the action is retried as for an input that isn't the batch's."""
        edges = [
            (row.input_key, row.parent_key)
            for row in await conn.execute(
                sa.text("SELECT input_key, parent_key FROM edges WHERE batch_id = :batch_id"), {"batch_id": batch_id}
            )
        ]
        current = {
            row.input_key: Priority(row.critical_depth, row.descendant_count)
            for row in await conn.execute(
                sa.text("SELECT input_key, critical_depth, descendant_count FROM actions WHERE batch_id = :batch_id"),
                {"batch_id": batch_id},
            )
        }
        try:
            priority = dag_priorities(list(current), [*edges, (child, parent)])
        except graphlib.CycleError:
            return False
        await records.add_edge(conn, batch_id, child, parent)
        # Only ``parent`` and what it depends on can change, and nothing does when the edge was there already;
        # leaving the other rows alone keeps concurrent claims from skipping them.
        changed = [key for key, p in priority.items() if p != current[key]]
        if changed:
            await conn.execute(
                sa.text(
                    "UPDATE actions SET critical_depth = :depth, descendant_count = :descendants "
                    "WHERE batch_id = :batch_id AND input_key = :input_key"
                ),
                [
                    {
                        "batch_id": batch_id,
                        "input_key": key,
                        "depth": priority[key].critical_depth,
                        "descendants": priority[key].descendant_count,
                    }
                    for key in changed
                ],
            )
        return True

    async def _requeue(self, conn: AsyncConnection, batch_id: UUID, input_key: str, *, ahead_batch: bool) -> None:
        """Send a done action back to waiting, to be built again. In a batch that loads ahead, the actions claimed
        ahead of it lose their leases and wait, without the attempt counting (REVOKE_AHEAD)."""
        requeued = await conn.execute(
            sa.text(
                "UPDATE actions SET state = 'waiting', ready_at = NULL WHERE batch_id = :batch_id AND input_key = :input_key "
                "AND state = 'done'"
            ),
            {"batch_id": batch_id, "input_key": input_key},
        )
        if requeued.rowcount:
            await records.queue_changes(conn, batch_id, "requeued", [records.QueueChange(input_key, "waiting")])
            if ahead_batch:
                await self._revoke_ahead(conn, batch_id, input_key)
        await conn.execute(sql.REFRESH_KEYS, {"batch_id": batch_id, "keys": [input_key]})
        await self._refresh_children(conn, batch_id, [input_key])

    async def _retry(
        self,
        conn: AsyncConnection,
        batch_id: UUID,
        input_key: str,
        *,
        ahead_batch: bool,
        refund: Literal["attempt", "ahead-abandoned", "unavailable"] | None = None,
        unheld_detail: str | None = None,
        preserve_ready: bool = False,
    ) -> None:
        """Retry through waiting so release rechecks parents that may have been requeued during the attempt."""
        if refund is not None:
            params: dict[str, UUID | str] = {"batch_id": batch_id, "input_key": input_key}
            match refund:
                case "attempt":
                    statement = sa.text(
                        "UPDATE actions SET attempts = attempts - 1 WHERE batch_id = :batch_id AND input_key = :input_key"
                    )
                case "ahead-abandoned":
                    statement = sa.text(
                        "UPDATE actions SET attempts = attempts - 1, ahead = 'abandoned' "
                        "WHERE batch_id = :batch_id AND input_key = :input_key"
                    )
                case "unavailable" if unheld_detail is not None:
                    statement = sa.text(
                        "UPDATE actions SET attempts = attempts - 1, interruptions = interruptions + 1, "
                        "last_failure = 'unavailable', failure_detail = :detail "
                        "WHERE batch_id = :batch_id AND input_key = :input_key"
                    )
                    params["detail"] = unheld_detail
                case "unavailable":
                    statement = sa.text(
                        "UPDATE actions SET attempts = attempts - 1, interruptions = interruptions + 1 "
                        "WHERE batch_id = :batch_id AND input_key = :input_key"
                    )
            await conn.execute(statement, params)
        await self._back_to_waiting(conn, batch_id, input_key, ahead_batch=ahead_batch, preserve_ready=preserve_ready)
        await conn.execute(sql.REFRESH_KEYS, {"batch_id": batch_id, "keys": [input_key]})

    async def _back_to_waiting(
        self, conn: AsyncConnection, batch_id: UUID, input_key: str, *, ahead_batch: bool, preserve_ready: bool = False,
    ) -> None:
        """Set a running action of ``batch_id`` waiting. In a batch that loads ahead, a claim ahead of it no longer
        waits for a running parent, so it is revoked (REVOKE_AHEAD), and the action, if it was claimed
        ahead itself, is no longer one ahead (an abandoned one stays abandoned)."""
        if ahead_batch:
            await self._revoke_ahead(conn, batch_id, input_key)
            await conn.execute(
                sa.text(
                    "UPDATE actions SET ahead = 'no' "
                    "WHERE batch_id = :batch_id AND input_key = :input_key AND ahead = 'ahead'"
                ),
                {"batch_id": batch_id, "input_key": input_key},
            )
        await self._set_state(conn, batch_id, input_key, "waiting", preserve_ready=preserve_ready)

    async def _refresh_children(self, conn: AsyncConnection, batch_id: UUID, keys: list[str]) -> None:
        rows = await conn.execute(sql.REFRESH_REQUEUED_CHILDREN, {"batch_id": batch_id, "keys": keys})
        changed = [records.QueueChange(row.input_key, row.state) for row in rows if row.old_state != row.state]
        self._queue_effects.get().unready.update((batch_id, change.key) for change in changed if change.state == "waiting")
        await records.queue_changes(conn, batch_id, "parent_requeued", changed)

    async def _revoke_ahead(self, conn: AsyncConnection, batch_id: UUID, key: str) -> None:
        rows = (await conn.execute(sql.REVOKE_AHEAD, {"batch_id": batch_id, "keys": [key]})).mappings()
        await self._record_revocations(conn, batch_id, rows, "waiting", "none")

    async def _record_revocations(
        self, conn: AsyncConnection, batch_id: UUID, rows: sa.MappingResult, state: str, counted: records.Counted,
        *, cancelled: tuple[str, ...] = (),
    ) -> None:
        revoked = [records.LeaseRevocation.model_validate(row) for row in rows]
        deadlines = {row.attempt_token: row.expired_at for row in revoked if row.attempt_token is not None}
        releases = {
            records.BuildRelease(batch_id, row.input_key, row.spec_sha256, row.expired_at)
            for row in revoked if row.attempt_token is not None and row.action_class == "build"
        }
        closed = []
        if deadlines:
            closed_rows = await conn.execute(records.close_revocations_statement(deadlines, state, counted))
            closed = [records.ClosedRevocation.model_validate(row) for row in closed_rows.mappings()]
        ended = closed[0].ended_at if closed else None
        await records.release_keys(conn, list(releases), ended)
        effects = self._queue_effects.get()
        effects.builds.update(releases)
        changed = {row.input_key: records.QueueChange(row.input_key, state, token=row.attempt_token) for row in revoked}
        for key in cancelled:
            changed.setdefault(key, records.QueueChange(key, state))
        await records.queue_changes(conn, batch_id, "revoked", list(changed.values()), at=ended)
        grace = revoked_room_ttl(self.settings.lease_seconds)
        effects.revoked.update(
            (row.attempt_token, row.ended_at + grace if row.expired_at is None else None) for row in closed
        )
        (effects.unready if state == "waiting" else effects.terminal).update((batch_id, key) for key in changed)

    async def _lock_batch(self, conn: AsyncConnection, batch_id: UUID, *, shared: bool = False) -> str | None:
        """The batch's state, its row locked to the end of the transaction; ``shared`` lets other shared holders in,
        and only them. The exclusive lock allows the lease's foreign-key check on the batch while a writer
        waits for the action. Batch identities are immutable."""
        statement = (
            sa.text("SELECT state FROM batches WHERE id = :id FOR SHARE")
            if shared
            else sa.text("SELECT state FROM batches WHERE id = :id FOR NO KEY UPDATE")
        )
        return await conn.scalar(statement, {"id": batch_id})

    async def _set_state(
        self, conn: AsyncConnection, batch_id: UUID, input_key: str, state: str, *, preserve_ready: bool = False,
    ) -> None:
        await conn.execute(records.set_action_state(batch_id, input_key, state, preserve_ready=preserve_ready))
        effects = self._queue_effects.get()
        (effects.unready if state == "waiting" else effects.terminal).add((batch_id, input_key))

    async def _finish_if_done(self, conn: AsyncConnection, batch_id: UUID) -> bool:
        finished = bool((await conn.execute(sql.FINISH_IF_DONE, {"id": batch_id})).rowcount)
        if finished:
            self._queue_effects.get().closed.add(batch_id)
        return finished

    async def _finish_when_done(self, batch_id: UUID) -> None:
        """End ``batch_id`` once a build's result committed, if nothing is left unfinished. The builds of a batch
        finish at once, each holding the batch shared and seeing the others unfinished, so the batch is ended after
        their commits, under its lock alone: the last to commit sees every other done."""
        async with self.engine.connect() as conn:
            if await conn.scalar(sql.FIRST_UNFINISHED, {"id": batch_id}) is not None:
                return
        await self._finish_with_batch_lock(batch_id)

    async def _finish_with_batch_lock(self, batch_id: UUID) -> None:
        async with self._revoking_transaction(batch_id) as (conn, _):
            if await self._lock_batch(conn, batch_id) == "running":
                await self._finish_if_done(conn, batch_id)
        self._batch_changed(batch_id)

    async def finish_done(self) -> None:
        """End the running batches with nothing left unfinished: those whose last build's result committed before
        the coordinator stopped and ended it (see _finish_when_done)."""
        async with self.engine.connect() as conn:
            finished = list(await conn.scalars(sql.FINISHED_RUNNING))
        for batch_id in finished:
            await self._finish_with_batch_lock(batch_id)

    async def _fail(
        self, conn: AsyncConnection, batch_id: UUID, input_key: str, action_class: str, failure: str,
    ) -> str | None:
        """Fail an action and skip its descendants, or return the fail-fast reason."""
        await self._set_state(conn, batch_id, input_key, "failed")
        if action_class == "build":
            if await conn.scalar(sa.text("SELECT fail_fast FROM batches WHERE id = :id"), {"id": batch_id}):
                return failure
            await self._skip(conn, batch_id, input_key, f"skipped because of {failure} ({input_key})")
        return None

    async def _finish_failed_action(self, conn: AsyncConnection, batch_id: UUID, batch_failure: str | None) -> None:
        if batch_failure is None:
            await self._finish_if_done(conn, batch_id)
        else:
            await self._end_batch(conn, batch_id, "failed", batch_failure)

    async def _skip(self, conn: AsyncConnection, batch_id: UUID, input_key: str, reason: str) -> None:
        """Skip a blocked action and its descendants, revoking any leases left by a requeued parent."""
        cancelled = tuple(await conn.scalars(sql.SKIP_DESCENDANTS, {"id": batch_id, "key": input_key, "reason": reason}))
        if cancelled:
            # A grant we waited for on the action may have committed since that statement's snapshot.
            rows = (await conn.execute(records.remove_skipped_leases(batch_id, cancelled))).mappings()
            await self._record_revocations(conn, batch_id, rows, "cancelled", "attempt", cancelled=cancelled)

    async def _fail_evicted_parent(self, conn: AsyncConnection, batch_id: UUID, input_key: str, failure: str) -> None:
        """Fail a batch whose evicted parent used all its attempts."""
        await self._set_state(conn, batch_id, input_key, "failed")
        await records.queue_changes(conn, batch_id, "cache_lost", [records.QueueChange(input_key, "failed")])
        await self._end_batch(conn, batch_id, "failed", failure)

    async def _end_batch(self, conn: AsyncConnection, batch_id: UUID, state: str, failure: str | None) -> None:
        """Give a running batch its final state; its unfinished actions are cancelled and their leases revoked."""
        await self._cancel_unfinished(conn, batch_id)
        await conn.execute(
            sa.text("UPDATE batches SET state = :state, failure = :failure, ended_at = statement_timestamp() WHERE id = :id"),
            {"id": batch_id, "state": state, "failure": failure},
        )
        self._queue_effects.get().closed.add(batch_id)

    async def _cancel_unfinished(self, conn: AsyncConnection, batch_id: UUID) -> None:
        """Cancel the batch's unfinished actions and revoke their leases: expired, they free the key for another
        batch and stop the heartbeats, and ``complete`` takes only the log of the action stopped."""
        cancelled = tuple(await conn.scalars(sql.CANCEL_UNFINISHED, {"id": batch_id}))
        # A grant we waited for on the action may have committed since that statement's snapshot.
        rows = (await conn.execute(sql.REVOKE_BATCH_LEASES, {"id": batch_id})).mappings()
        await self._record_revocations(conn, batch_id, rows, "cancelled", "attempt", cancelled=cancelled)

    def _demotes(self, action: sa.Row[Any], result: Result) -> bool:
        """Whether the peak of a build's result may lower its theory's peak hint below the high tier (see
        _record_peak): a high-tier build of the whole theory, resumed from no checkpoint within it, run under no heap
        cap below the tier's bound, that peaked under three quarters of that bound. So a hint a host OOM or an older
        toolchain raised comes down, while a theory near the bound doesn't move between the tiers at each build."""
        timings = result.timings or {}
        return (
            action.action_class == "build" and action.tier == "high" and result.status == "built"
            and result.peak_rss_mb is not None and result.peak_rss_mb < self.settings.standard_tier_mb * 3 // 4
            and not any(timings.get(name, 0) for name in RESUME_PHASES[1:])  # resumed within the theory
            and (action.max_heap_mb is None or action.max_heap_mb >= self.settings.standard_tier_mb)
        )

    async def _record_peak(self, package: str, theory: str, profile: str, peak: int, *, lower: bool = False) -> None:
        """Raise the theory's peak hint to ``peak``; a run that took less, perhaps with a quieter neighbour, keeps it.
        A hint already as high is left unlocked and unwritten: submissions keep the hints they use fresh. With
        ``lower`` (see _demotes), a hint that places the theory on the high tier is set to ``peak`` instead, once:
        the hint it leaves no longer does."""
        hint = {"package": package, "theory": theory, "profile": profile, "peak": peak}
        async with self.engine.begin() as conn:
            if lower and (
                await conn.execute(sql.LOWER_PEAK, hint | {"standard_tier_mb": self.settings.standard_tier_mb})
            ).rowcount:
                return
            if await conn.scalar(sql.PEAK_COVERED, hint):
                return
            await conn.execute(
                sa.text(
                    "INSERT INTO peak_hints (package, theory, profile, peak_rss_mb) "
                    "VALUES (:package, :theory, :profile, :peak) "
                    "ON CONFLICT (package, theory, profile) DO UPDATE "
                    "SET peak_rss_mb = GREATEST(peak_hints.peak_rss_mb, :peak), updated_at = now()"
                ),
                hint,
            )
