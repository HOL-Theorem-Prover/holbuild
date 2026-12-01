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
import os
import random
import shlex
import time
from collections import Counter, defaultdict, deque
from collections.abc import AsyncIterator, Awaitable, Callable, Collection, Iterable, Iterator
from dataclasses import dataclass, fields, replace
from datetime import UTC, datetime, timedelta
from typing import Annotated, Any, Literal, NamedTuple, Self
from urllib.parse import urlsplit
from uuid import UUID, uuid4

import asyncpg
import httpx
import sqlalchemy as sa
from pydantic import Field, SecretStr, field_validator, model_validator
from pydantic_settings import BaseSettings, SettingsConfigDict
from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine, create_async_engine

from remote_exec.cache import cache_nodes, node_identity, ranked_nodes
from remote_exec.cache_pool import CachePool, CacheSlot, CommandAdapter
from remote_exec.formats import Batch, Result
from remote_exec.membership import REFRESH_SECONDS, Membership

logger = logging.getLogger(__name__)
# Under uvicorn's own logger, which uvicorn sends to stderr at INFO, as app.py's request summary.
claims_logger = logging.getLogger("uvicorn.claims")
# Each memory failure's attempt, and what became of the retries; see _log_memory.
memory_logger = logging.getLogger("uvicorn.memory")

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
DATABASE_STATEMENT_TIMEOUT = "60s"

# A scale command that runs longer than this is killed, so it can't stall the sweep.
SCALE_CMD_TIMEOUT_S = 60

# A host none of whose workers reported for this long is left out of the queue's hosts, and forgotten.
HOST_REPORT_SECONDS = 120
# A worker with no lease that isn't claiming counts as a free slot of its host on the scale-in line (see
# Coordinator._kept_hosts) for this long after it was last seen, as one does between a result and its next claim.
TURNAROUND_SECONDS = 15
# Hosts the coordinator remembers at most; a report from another host beyond them is dropped.
MAX_HOSTS = 1000
# A host is quarantined (see Coordinator._quarantine) while its latest report has less disk free than this, the floor
# under which its workers don't claim (worker.py DISK_FLOOR), or while its last QUARANTINE_FAILURES results were
# INFRA_FAILURES of more than one batch; such a host gets one probe claim each PROBE_SECONDS, and one that ends in
# success or in RAN_FAILURES, which say the host ran the action, ends the quarantine.
DISK_FLOOR = 4 * 2**30
QUARANTINE_FAILURES = 5
INFRA_FAILURES = frozenset({"internal", "disk", "toolchain", "publish", "unavailable"})
RAN_FAILURES = frozenset({"proof", "timeout", "tactic-timeout", "memory"})
PROBE_SECONDS = 60
# Leases whose host the coordinator remembers at most, the oldest forgotten first.
MAX_LEASE_HOSTS = 10_000
# The exec-action phases that say which checkpoint an attempt resumed from: none, the deps heap, a context
# checkpoint or a failed prefix, at which boundary and step.
RESUME_PHASES = ("resdepsn", "resctxn", "resfpn", "resboundary", "resstepn")
# Running batches whose missing inputs the coordinator remembers at most, the oldest forgotten first.
MAX_MISSING_BATCHES = 1_000
# The highest --host-rank a worker may report (worker.py checks the same bound at start).
MAX_HOST_RANK = 1000
# The queue sums the phase reports of workers' last this many seconds; at most MAX_PHASE_REPORTS are kept.
# Placement for locality (see Coordinator._local_entry): how many theories and dependency contexts the coordinator
# remembers per host, for how long after the host's last worker went quiet, and theories' contexts in all; how many
# entries of a claim's band it looks past the head, which is also how many times a batch may be passed over; and how
# long a build is left for a kept host holding it once a claim from a host holding less first found it (see _held).
HOST_LOCALITY_KEYS = 2048
HOST_KEYS_SECONDS = 1800
MAX_THEORY_DEPS = 10_000
LOCALITY_WINDOW = 8
LOCALITY_HOLD_SECONDS = 0.5
# How long at most a build is left for the host whose upload of its theory's newest saved state is pending (see
# Coordinator._held): the p99 of the `share` phase of failing builds measured on a fleet, 9.3 s over 3,070 of them
# (10.3 s over the 2,048 of one release), rounded up.
PUBLICATION_CAP_SECONDS = 11.0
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


class Settings(BaseSettings):
    """The coordinator's configuration, from ``REMOTE_EXEC_*`` environment variables."""

    # hide_input_in_errors: a validation error would otherwise print every setting, credentials included.
    model_config = SettingsConfigDict(env_prefix="REMOTE_EXEC_", hide_input_in_errors=True)

    database_url: str  # postgresql+asyncpg://...
    client_token: SecretStr
    worker_token: SecretStr
    cache_url: str = Field(default_factory=lambda: os.environ.get("HOLBUILD_REMOTE_CACHE_URL", ""))

    lease_seconds: int = 120
    max_attempts: int = 3
    # Refunded "unavailable" results per action (a worker drained or its cache was out); past this they count as
    # attempts, so an action that never fits a drain window can't loop forever.
    max_interruptions: int = 5
    # A theory whose peak hint reaches this goes to the high-memory tier; set it to what a standard worker holds.
    standard_tier_mb: int = 16000
    retention_hours: int = 168
    # A batch still running this long after its submission fails, so nothing keeps it, or workers for it, alive.
    batch_deadline_hours: float = 12.0
    hint_ttl_days: int = 30
    sweep_seconds: float = 5.0
    # An event stream reads its batch when a write of this process to the batch wakes it, on average at most once
    # every events_poll_seconds, and at least every events_fallback_seconds, for the writes of other coordinator
    # processes. Up to events_burst reads, events_burst_spacing_seconds apart, may come sooner, so that a short
    # batch's few changes (ready, running, done) reach its client at once.
    events_poll_seconds: float = 1.0
    events_burst: int = 3
    events_burst_spacing_seconds: float = 0.1
    events_fallback_seconds: float = 10.0
    # An event stream with nothing to send this long sends a blank line, shorter than proxies' idle timeouts.
    events_keepalive_seconds: float = 15.0
    # Database connections the coordinator holds at most, and how long a request waits for one before it fails.
    # Kept well under the workers' request timeouts, so an overloaded coordinator answers 503 rather than doing the
    # work of a heartbeat or completion its worker has already given up on and is retrying.
    database_pool_size: int = 50
    database_pool_timeout_s: float = 3.0
    # /v1/cache/members reuses the serving slots it read for this long: workers ask about as often as they claim.
    # Clients keep the list REFRESH_SECONDS more, which together stay under cache_drain_seconds.
    cache_members_ttl_seconds: float = Field(default=2.0, ge=0, allow_inf_nan=False)
    # Build claims share one ranking of the batches for this long; see Coordinator._claim_build. With 0, only claims
    # that arrive while a ranking is being read share it.
    claim_ranking_seconds: float = Field(default=0.5, ge=0, allow_inf_nan=False)
    # How many generations of unfinished parents an action may be claimed ahead of, 0 for no limit; see
    # AHEAD_CANDIDATES.
    ahead_depth: int = Field(default=1, ge=0)
    # Build actions of batches that load ahead build pipelined where their spec allows it (exec-action --pipeline):
    # each publishes its outline early, which its children claimed ahead start on. False builds them plain.
    pipeline: bool = True
    # Burst workers: workers that a scaler starts and stops on top of `warm_workers` always-on ones.
    run_slots: int = Field(default=30, ge=0)
    run_floor: int = Field(default=0, ge=0)
    # Running builds of priority batches past which their builds rank like priority-0 ones; see
    # Coordinator._claim_build.
    priority_cap: int = Field(default=128, ge=0)
    # Steer builds to hosts below the scale-in line that hold their theory's checkpoints or dependency context; see
    # Coordinator._local_entry and _held. False claims and wakes as without it.
    locality: bool = True
    warm_workers: int = 0
    # Burst hosts of rank 0 (On-Demand) that keep it; the others, which took workers Spot (rank 1) couldn't launch
    # hosts for, rank 2, behind Spot, so they empty once Spot is back. See Coordinator._burst_ranks.
    on_demand_burst_hosts: int = Field(default=1, ge=0)
    max_burst_workers: int = 0
    scale_down_hold_s: float = 900.0
    scale_up_hold_s: float = Field(default=0.0, ge=0, allow_inf_nan=False)
    scale_up_free_workers: int = Field(default=0, ge=0)
    # The burst cache pool's own hold on the worker floor. Worker hosts get a further scale-in delay from their
    # capacity provider, which lets scale_down_hold_s stay short; cache nodes get none, and each one terminated
    # loses its warm disk.
    cache_scale_down_hold_s: float = Field(default=900.0, ge=0, allow_inf_nan=False)
    cache_pool_cmd: str | None = None
    cache_slots: list[CacheSlot] = Field(default_factory=list)
    cache_workers_per_node: int = Field(default=15, ge=0)
    cache_drain_seconds: int = Field(default=60, ge=60)
    cache_launch_timeout_seconds: int = Field(default=900, gt=0)
    scale_cmd: str | None = None  # run as `<scale_cmd> <desired burst workers>` when that number changes

    @field_validator("cache_url")
    @classmethod
    def normalize_cache_url(cls, value: str) -> str:
        return ",".join(cache_nodes(value))

    @model_validator(mode="after")
    def plain_http_slots(self) -> Self:
        """Discovery hands the permanent nodes' credentials to slots, so plain-HTTP slots need a credential-free HTTP pool."""
        urls = [*(self.cache_url.split(",") if self.cache_url else []), *(slot.url for slot in self.cache_slots)]
        parts = [urlsplit(url) for url in urls]
        if any(part.scheme == "http" for part in parts) and self.cache_slots:
            if any(part.username or part.password for part in parts):
                raise ValueError("http:// cache slots need a cache URL without credentials")
            if len({part.scheme for part in parts}) > 1:
                raise ValueError("cache slots and the cache URL must not mix http:// and https://")
        return self

    @model_validator(mode="after")
    def members_kept_under_drain(self) -> Self:
        """A slot's drain must outlast every list that still names it: the coordinator's and then a client's."""
        if self.cache_members_ttl_seconds + REFRESH_SECONDS >= self.cache_drain_seconds:
            raise ValueError(
                f"cache_members_ttl_seconds plus the clients' {REFRESH_SECONDS} s refresh must stay under "
                "cache_drain_seconds"
            )
        return self

    @property
    def ahead_depth_limit(self) -> int | None:
        """``ahead_depth`` as the statements' :depth, None for no limit."""
        return self.ahead_depth or None

class ScaleCommandError(RuntimeError):
    """The scale command failed or timed out."""


# What a read raises while the database is out of reach or overloaded: no pooled connection came free, a statement
# timed out or lost its connection (wrapped by SQLAlchemy), or a new connection failed to open (not wrapped).
DATABASE_UNAVAILABLE = (sa.exc.TimeoutError, sa.exc.DBAPIError, asyncpg.PostgresError, asyncpg.InterfaceError, OSError)


class ResultMismatch(ValueError):
    """A result record for another action than the one its attempt token leases."""


def _lengthened(hold: "Hold") -> bool:
    """Whether ``hold`` was made longer than LOCALITY_HOLD_SECONDS for a pending publication (see Coordinator._held)."""
    return hold[1] - hold[0] > LOCALITY_HOLD_SECONDS


def _plain_theory(key: str) -> str:
    """The theory of a locality key (see Coordinator._theory_key); a theory has no whitespace (formats.THEORY)."""
    return key.split(" ", 1)[0]


@dataclass(frozen=True)
class AheadParent:
    """A parent still building when its child was claimed ahead of it."""

    input_key: str
    spec_sha256: str


@dataclass(frozen=True)
class Claim:
    attempt_token: UUID
    batch_id: UUID
    spec_sha256: str
    input_key: str
    theory: str
    lease_s: int
    max_heap_mb: int | None
    ahead_parents: tuple[AheadParent, ...] = ()  # empty unless the action was claimed ahead of these parents
    pipeline: bool = False  # build pipelined where the spec allows it; see Settings.pipeline
    last_host: bool = False  # the claiming host ran the theory's latest action that saved checkpoints (_level 3)
    checkout: str | None = None  # the checkout its batch named, if any; see Coordinator._theory_key


@dataclass(frozen=True)
class ActionStatus:
    input_key: str
    theory: str
    state: str
    tier: str
    attempts: int
    interruptions: int  # claims given back unfinished (``unavailable``) that counted no attempt
    last_failure: str | None
    log_sha256: str | None
    failure_detail: str | None  # the last result's detail: why it failed when it has no log
    last_claimed_at: datetime | None
    finished_at: datetime | None  # the latest accepted result's time; lease expiry and cancellation set none
    worker: str | None
    timings: dict[str, int] | None  # the last result's, in milliseconds and its *-mb peaks in MiB; see formats.Result
    # A ready build held back behind another batch's live lease of its key and spec (single-flight): that batch, and
    # when it claimed the key.
    held_by: UUID | None = None
    held_since: datetime | None = None


@dataclass(frozen=True)
class BatchStatus:
    batch_id: UUID
    state: str
    failure: str | None
    actions: list[ActionStatus]


@dataclass(frozen=True)
class QueueCounts:
    """Unfinished actions of running batches, by state and tier."""

    waiting: int
    ready_standard: int
    ready_high: int
    running_standard: int
    running_high: int
    ready_run: int = 0
    running_run: int = 0
    ready_priority: int = 0
    running_priority: int = 0
    waiting_ahead_standard: int = 0  # of the running ones, claimed ahead and waiting for a parent
    waiting_ahead_high: int = 0
    high_run: int = 0  # internal: ready or running high-tier runs, for capped burst demand
    ready_high_run: int = 0  # internal: of those, the ready ones
    # internal: the ready builds a claim could take, not held back behind another batch's live lease of their key
    claimable_standard: int = 0
    claimable_high: int = 0


# What a host report's counts and sizes may be: JSON's exact integers.
Amount = Annotated[int, Field(ge=0, le=2**53)]


@dataclass(frozen=True)
class MemoryAttempt:
    """What an attempt that failed for memory ran under and got done: what its evidence showed, its ``--max-heap``,
    the checkpoint it resumed from (RESUME_PHASES) and how many shared checkpoints it published."""

    cause: str | None
    max_heap_mb: int | None
    resumed: tuple[int, ...]
    published: int


@dataclass(frozen=True)
class HostReport:
    """What a worker reports of its host with a claim or heartbeat (``HostReport`` in worker.py): the share of CPU
    time idle lately, memory in bytes as holbuild's ``--cooperate-dir`` admission sees it, and whether that
    admission would hold a child back now or held the worker back since its last report. Claims pack onto hosts of
    lower ``rank`` first (the worker's ``--host-rank``)."""

    id: Annotated[str, Field(max_length=64)]  # the host's boot_id
    # The readings, all None when the worker couldn't read its host and sent only its id and rank.
    cpu_idle_pct: Annotated[float, Field(ge=0, le=100)] | None = None
    mem_total: Amount | None = None
    mem_available: Amount | None = None
    budget: Amount | None = None
    reserved: Amount | None = None
    leases: Amount | None = None
    memory_short: bool | None = None
    rank: Annotated[int, Field(ge=0, le=MAX_HOST_RANK)] = 0
    disk_free: Amount | None = None  # bytes free on the host disk the worker's claims depend on


# Seconds of a worker's time in one phase since its last report. No upper bound: a worker that couldn't report
# for long sends it all at once, and a refused report would refuse the claim it comes with.
PhaseSeconds = Annotated[float, Field(ge=0, allow_inf_nan=False)]


@dataclass(frozen=True)
class PhaseReport:
    """Where a worker's time went since its last report (``Phases`` in worker.py), in seconds: waiting for memory
    before a claim, in claim requests, sleeping after a claim got nothing, taking and giving up an action's lease
    (scale-in protection, the heartbeat thread), finding the action's holbuild release,
    in exec-action before its first HOL child, from then to its last HOL child's end, after it, all of exec-action
    when the worker can't see HOL children, reporting the result, and in exec-action after its result, as it
    publishes for later actions."""

    memory_wait: PhaseSeconds = 0
    claim: PhaseSeconds = 0
    idle: PhaseSeconds = 0
    lease: PhaseSeconds = 0
    release: PhaseSeconds = 0
    before_hol: PhaseSeconds = 0
    hol: PhaseSeconds = 0
    after_hol: PhaseSeconds = 0
    exec: PhaseSeconds = 0
    complete: PhaseSeconds = 0
    after_result: PhaseSeconds = 0


PHASE_FIELDS = tuple(field.name for field in fields(PhaseReport))


@dataclass(frozen=True)
class PhaseTotals:
    """The phase reports workers sent this process in the last ``window_s`` seconds, and their sums."""

    window_s: int
    reports: int
    seconds: PhaseReport


Quarantine = Literal["disk", "failures"]


@dataclass(frozen=True)
class HostStatus:
    """A host's latest report, ``age_s`` seconds old, with the latest ``cpu_idle_pct`` measured, why it is
    quarantined, if it is, and how many of its workers claimed, reported or heartbeat in the last
    ``HOST_REPORT_SECONDS``."""

    report: HostReport
    age_s: float
    quarantined: Quarantine | None
    workers: int


@dataclass(frozen=True)
class ScaleRun:
    """A run of the scale command: the burst worker target it got, when, and why it failed (None if it didn't)."""

    workers: int
    at: datetime
    error: str | None


@dataclass
class LocalityCounts:
    """What locality did in this process: claims that took another batch of the band than its head, and wakes sent
    to another waiter than the best-ranked, for the claiming host's dependency contexts; and the hosts forgotten
    holding contexts, those contexts, and how many of them no host below the scale-in line held then.

    Each build claim from a known host, with locality off too, counts once by what its host held of the leased
    action's theory: the theory, only its dependency context, nothing while a kept host held either, or nothing any
    kept host held. Builds left for a holder (see Coordinator._held) count, once claimed, how many and the
    milliseconds from their first hold to the claim."""

    claims: int = 0
    wakes: int = 0
    hosts_left: int = 0
    keys_left: int = 0
    keys_lost: int = 0
    hit_theory: int = 0
    hit_deps: int = 0
    missed_held: int = 0
    unheld: int = 0
    held_waits: int = 0
    held_ms_total: int = 0
    # Each build claim from a known host, with locality off too, counts once by the host of its theory's latest
    # action that saved state (see Coordinator._level): claimed by it; none known; known but above the
    # scale-in line for the tier; claimed elsewhere after its hold ended; claimed elsewhere with no hold. Claims
    # elsewhere while it was kept also count when no claim of its for the tier was under way then (waiting, or
    # woken and trying); and from the end of the first hold left to another host, the milliseconds until it next
    # claimed a build, once it did.
    last_hit: int = 0
    last_unknown: int = 0
    last_above_line: int = 0
    last_hold_expired: int = 0
    last_unheld: int = 0
    last_not_waiting: int = 0
    last_reclaims: int = 0
    last_reclaim_ms_total: int = 0
    # Publications a failing build reported pending (``publication=pending``: its result came before the upload of
    # the saved state it left), by how each ended (see Coordinator._end_publication): the worker reported the upload
    # finished or failed, a later saving build of the theory replaced it, its host was lost or quarantined, or
    # PUBLICATION_CAP_SECONDS passed. Every end but finished leaves a follower an older saved state. Claims by the host
    # of a live one; and builds left for it (see Coordinator._held), once claimed, and the milliseconds from their
    # first hold to the claim.
    pending_registered: int = 0
    pending_finished: int = 0
    pending_failed: int = 0
    pending_replaced: int = 0
    pending_lost: int = 0
    pending_quarantined: int = 0
    pending_expired: int = 0
    pending_hit: int = 0
    pending_held: int = 0
    pending_held_ms_total: int = 0


@dataclass(frozen=True)
class QueueStatus:
    counts: QueueCounts
    desired_burst_workers: int
    hosts: list[HostStatus]
    phases: PhaseTotals
    scaler: ScaleRun | None  # the scale command's last run in this process
    locality: LocalityCounts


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
    the burst slots the time-ordered ``live_slots`` gave from each time on (see Coordinator._live_burst_slots): each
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


@dataclass(frozen=True)
class Priority:
    """Where an action stands in its batch's DAG; claims take the deepest, then the widest, first."""

    critical_depth: int  # edges on the longest path from the action to one nothing in the batch depends on
    descendant_count: int  # actions of the batch that depend on it, directly or transitively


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
# The most candidates of a batch CLAIM_AHEAD_ACTION checks at once, the best of the shared read: its cost grows with
# their edges, under the batch's lock.
AHEAD_CLAIM_KEYS = 32
# The actions of a batch claimed ahead and still waiting for a parent, which count against its ``ahead_cap``; see
# WAITING_AHEAD.
COUNT_WAITING_AHEAD = sa.text(
    f"SELECT count(*) FROM actions w WHERE w.batch_id = :batch_id AND {WAITING_AHEAD.format(w='w')}"
)
# Recount the parents not done of the running actions claimed ahead of :key that waited for one, returning the new
# counts. REFRESH leaves running actions alone. :key's children are read once, by key, rather than per running
# action claimed ahead, of which a batch may have 64.
REFRESH_AHEAD_CHILDREN = sa.text("""
UPDATE actions c SET remaining_deps = (
    SELECT count(*) FROM edges e
    WHERE e.batch_id = c.batch_id AND e.input_key = c.input_key AND (
        SELECT p.state FROM actions p WHERE p.batch_id = e.batch_id AND p.input_key = e.parent_key
    ) <> 'done'
)
WHERE c.batch_id = :batch_id AND c.input_key = ANY(ARRAY(
    SELECT input_key FROM edges WHERE batch_id = :batch_id AND parent_key = :key
)) AND c.state = 'running' AND c.ahead = 'ahead' AND c.remaining_deps > 0
RETURNING c.remaining_deps
""")


# Revoke the leases of the running actions claimed ahead of one of :keys, and of those claimed ahead of them, sending
# them back to waiting without the attempt counting. Their parents went back to waiting, so they could only wait out
# their limit, holding a worker and a slot of the cap; when a parent is re-queued, its outputs they may have taken are
# gone too. They gave up nothing themselves, so they aren't abandoned: once their unfinished parents run again they
# may be claimed ahead again, or the rest of a long chain would be built one link at a time after a single retry
# above it. Each revoke costs the ancestor that went back to waiting an attempt or an interruption, or abandons it.
# An action claimed ahead of :keys has one as a parent, or one any number of generations up across parents that were
# claimed ahead too, running or since done (an action keeps ``ahead`` once done): not only ``ahead_depth`` of them,
# since parents that finish before their own parents make their children generation 0, and the children's claims
# ahead then reach further up. The walk keeps no distance, so it reaches each ancestor once whatever the number of
# paths to it. The batch's few running actions claimed ahead are read first and each is tested by its edges, so the
# statement reads no more than those whatever the planner guesses of a batch inserted since its last statistics; a
# join here would be planned over all the batch's edges.
REVOKE_AHEAD = sa.text("""
WITH RECURSIVE ahead_running AS MATERIALIZED (
    SELECT a.batch_id, a.input_key, ARRAY(
        SELECT e.parent_key FROM edges e WHERE e.batch_id = a.batch_id AND e.input_key = a.input_key
    ) AS parents
    FROM actions a WHERE a.batch_id = :batch_id AND a.state = 'running' AND a.ahead = 'ahead'
), revoked(input_key) AS (
    SELECT c.input_key FROM ahead_running c WHERE EXISTS (
        WITH RECURSIVE up(input_key) AS (
            SELECT parent_key FROM unnest(c.parents) AS parent_key
            UNION
            SELECT e.parent_key FROM up u
            CROSS JOIN LATERAL unnest(ARRAY(
                SELECT e.parent_key FROM edges e WHERE e.batch_id = c.batch_id AND e.input_key = u.input_key
            )) AS e(parent_key)
            WHERE (
                SELECT p.ahead FROM actions p WHERE p.batch_id = c.batch_id AND p.input_key = u.input_key
            ) = 'ahead'
        )
        SELECT 1 FROM up WHERE input_key = ANY(CAST(:keys AS text[]))
    )
    UNION
    SELECT c.input_key FROM revoked r CROSS JOIN ahead_running c WHERE r.input_key = ANY(c.parents)
), unleased AS (
    UPDATE actions SET state = 'waiting', ahead = 'no', attempts = attempts - 1
    WHERE batch_id = :batch_id AND input_key = ANY(ARRAY(SELECT input_key FROM revoked)) RETURNING input_key
)
DELETE FROM leases WHERE batch_id = :batch_id AND input_key = ANY(ARRAY(SELECT input_key FROM unleased))
RETURNING attempt_token
""")
# Cancel :key of batch :id and its unfinished descendants, with their leases. Each step reads one action's children
# by key (edges_parent), and the actions and leases are matched by key: a join with edges was planned, for a batch
# inserted since the last statistics, as a scan of all of its edges per descendant, tens of seconds under the
# batch's lock.
SKIP_DESCENDANTS = sa.text("""
WITH RECURSIVE blocked(input_key) AS (
    SELECT CAST(:key AS text)
    UNION
    SELECT e.input_key FROM blocked p CROSS JOIN LATERAL unnest(ARRAY(
        SELECT e.input_key FROM edges e WHERE e.batch_id = :id AND e.parent_key = p.input_key
    )) AS e(input_key)
), skipped AS (
    UPDATE actions SET state = 'cancelled', last_failure = :reason, failure_detail = NULL
    WHERE batch_id = :id AND input_key = ANY(ARRAY(SELECT input_key FROM blocked))
    AND state IN ('waiting', 'ready', 'running') RETURNING input_key
)
DELETE FROM leases WHERE batch_id = :id AND input_key = ANY(ARRAY(SELECT input_key FROM skipped))
RETURNING attempt_token
""")


@dataclass
class _AheadRead:
    """AHEAD_CANDIDATES read from ``at``, as (batch, input key, tier, priority, (critical depth, descendants), whether
    its unfinished parents all published their outline, spec), best first, which the claims ahead share, less those
    they claimed and those of a batch since found at its cap that would wait, and the batches and tiers found since
    with nothing left to claim ahead; with Coordinator.ahead_changes when it began."""

    at: float
    changes: int
    candidates: list[tuple[UUID, str, str, int, tuple[int, int], bool, str]]
    exhausted: set[tuple[UUID, str]]


@dataclass
class _Outranking:
    """The claims ahead a claim that may take them puts before a ready build (see Coordinator._outranked_by_ahead):
    ``best``, the highest priority of a candidate of each tier of ``ahead_tiers``, and ``deepest``, the place of
    each batch and tier's deepest candidate in claim order, from ``read``; ``kept``, whether the claim's host is still
    below the scale-in line for claims ahead of a tier (see Coordinator._claim_ahead_in)."""

    ahead_tiers: list[str]
    read: _AheadRead
    best: dict[str, int]
    deepest: dict[tuple[UUID, str], tuple[int, int]]
    kept: Callable[[str], bool]

    def above(self, priority: int) -> list[str]:
        """The tiers with a candidate of a batch of a higher priority than ``priority``."""
        return [t for t in self.ahead_tiers if t in self.best and self.best[t] > priority]

    def deeper(self, batch_id: UUID, tier: str, ready: tuple[int, int] | None) -> bool:
        """Whether a candidate of ``batch_id`` and ``tier`` may have a deeper chain of dependents
        than its first ready build, at ``ready`` or not known, so rank before it as the batch's ready builds rank
        among themselves."""
        deepest = self.deepest.get((batch_id, tier))
        return deepest is not None and (ready is None or deepest > ready)


@dataclass
class _AheadTurn:
    """The lock a batch's claims ahead take in turn, and how many hold or wait for it."""

    lock: asyncio.Lock
    claims: int = 0


# The unfinished, unclaimed build actions of other running batches with the same key and spec as a build whose lease
# just ended, which the lease held back; see CLAIM_ACTION. Copies with another spec (a forced, traced or untimed build
# has the same keys as a plain one) weren't held. Read by primary key, a probe per running batch: no index leads with
# input_key.
PEERS = sa.text("""
SELECT batch_id, tier, state,
    (SELECT ahead_cap IS NOT NULL FROM batches WHERE id = actions.batch_id) AS ahead_batch
FROM actions
WHERE batch_id = ANY(ARRAY(SELECT id FROM batches WHERE state = 'running' AND id <> :batch_id))
AND input_key = :input_key AND spec_sha256 = :spec_sha256 AND class = 'build' AND state IN ('waiting', 'ready')
""")
# Mark done the copies of :keys in batch :batch_id, each with its log of :logs, that no claim took; see
# Coordinator._finish_peers.
FINISH_PEERS = sa.text("""
UPDATE actions SET state = 'done', log_sha256 = u.log, last_failure = NULL, failure_detail = NULL
FROM unnest(CAST(:keys AS text[]), CAST(:logs AS text[])) AS u(input_key, log)
WHERE actions.batch_id = :batch_id AND actions.input_key = u.input_key AND actions.state IN ('waiting', 'ready')
RETURNING actions.input_key
""")


class RankEntry(NamedTuple):
    """A shared ranking's entry for a batch and tier with a ready build, ordered as CLAIM_CANDIDATES ranks them."""

    neg_priority: int
    running: int
    claimed: bool  # ever claimed from
    last_claimed: datetime
    created: datetime
    batch_id: UUID
    tier_position: int  # in the claim's tiers
    tier: str
    max_heap_mb: int | None

    @property
    def key(self) -> tuple[UUID, str]:
        return self.batch_id, self.tier


@dataclass
class _Ranking:
    """The running batches with ready build actions, as CLAIM_CANDIDATES ranks them, read at ``at``: a heap of
    RankEntry, the batches and tiers it ranked, and those found without an unlocked ready action since."""

    at: float
    forgotten: int  # Coordinator.rankings_forgotten when it was read
    heap: list[RankEntry]
    ranked: set[tuple[UUID, str]]  # the batches and tiers it ranked
    exhausted: set[tuple[UUID, str]]
    running_priority: int  # running builds of batches of a positive priority, and the claims of them since the read
    # The theory of each batch and tier's first ready build, until a claim from it makes that unknown.
    theories: dict[tuple[UUID, str], str]
    # The (critical depth, descendants) of each batch and tier's first ready build, until a claim from it makes
    # that unknown.
    depths: dict[tuple[UUID, str], tuple[int, int]]
    capped: bool = False  # see Coordinator._cap_priorities


_NEVER = datetime.min.replace(tzinfo=UTC)  # the last claim of a batch never claimed from, for ordering


@dataclass(frozen=True)
class _Claimed:
    """The action a claim locked, and its batch's heap limit."""

    batch_id: UUID
    input_key: str
    spec_sha256: str
    theory: str
    max_heap_mb: int | None
    # The hold the claim took for the build, by its (batch, tier), put back if its lease fails.
    hold: "tuple[tuple[UUID, str], Hold] | None" = None
    tier: str = ""  # a build's, claimed from a shared ranking
    contention: "_Contention | None" = None  # logged once its lease commits; see Coordinator._contention


# Lock a built action :key of batch :batch_id and its children, in key order, returning nothing. A build's result holds
# its batch only shared (see Coordinator.complete), so builds of one batch finish at once: each takes every action
# row it writes in this one statement and in one order, so no two wait on each other, a child claimed ahead included.
# Its parents' recount then runs once the child's other parents that finished meanwhile committed, and sees them done.
# Keys read by edges_parent; each row probed by primary key, the batch hidden from the planner as in
# CLAIM_AHEAD_ACTION, since a batch inserted since the last statistics would have it read the whole batch.
LOCK_BUILT = sa.text("""
SELECT 1 FROM unnest(ARRAY[CAST(:key AS text)] || ARRAY(
    SELECT input_key FROM edges WHERE batch_id = :batch_id AND parent_key = :key
)) AS k(input_key)
JOIN actions a ON a.batch_id = (SELECT CAST(:batch_id AS uuid)) AND a.input_key = k.input_key
ORDER BY a.input_key FOR UPDATE OF a
""")

# A batch's first unfinished action, in the order of actions_batch_unfinished; see FINISH_IF_DONE.
FIRST_UNFINISHED = sa.text(
    "SELECT input_key FROM actions WHERE batch_id = :id AND state IN ('waiting', 'ready', 'running') "
    "ORDER BY input_key LIMIT 1"
)
# The running batches FINISH_IF_DONE would end, which a build's result left running when the coordinator stopped
# between the result's commit and the finish that follows it.
FINISHED_RUNNING = sa.text(
    "SELECT id FROM batches b WHERE state = 'running' AND failure IS NULL AND (SELECT input_key FROM actions "
    "WHERE batch_id = b.id AND state IN ('waiting', 'ready', 'running') ORDER BY input_key LIMIT 1) IS NULL"
)
PEAK_COVERED = sa.text(
    "SELECT peak_rss_mb >= :peak FROM peak_hints WHERE package = :package AND theory = :theory AND profile = :profile"
)
# Lower a theory's peak hint that places it on the high tier to :peak; see Coordinator._record_peak.
LOWER_PEAK = sa.text(
    "UPDATE peak_hints SET peak_rss_mb = :peak, updated_at = now() "
    "WHERE package = :package AND theory = :theory AND profile = :profile AND peak_rss_mb >= :standard_tier_mb"
)

# End a running batch that has no unfinished action left: done, or failed with its failed builds. Run after every
# completion, so the check is one entry of actions_batch_unfinished however many actions the batch finished. It looks
# for the batch's first unfinished action in the index's order rather than for any: with no order asked for, the
# database scans the table for one whenever unfinished actions look common, and reads every row a batch near its end
# finished. A batch the deadline failed (``fail_overdue``) waits for its workers' logs, not for this.
FINISH_IF_DONE = sa.text(
    "UPDATE batches SET (state, failure) = (SELECT "
    "CASE WHEN count(*) = 0 THEN 'done' ELSE 'failed' END, "
    "string_agg(theory || ': ' || COALESCE(last_failure, 'internal') || "
    "COALESCE(': ' || failure_detail, ''), '; ' ORDER BY theory, input_key) "
    "FROM actions WHERE batch_id = :id AND class = 'build' AND state = 'failed') "
    "WHERE id = :id AND state = 'running' AND failure IS NULL AND (SELECT input_key FROM actions "
    "WHERE batch_id = :id AND state IN ('waiting', 'ready', 'running') ORDER BY input_key LIMIT 1) IS NULL"
)

# The unfinished actions by state, tier and class, for the queue counts, and only the ready and running ones, which
# are all burst demand needs: the scale check runs every sweep, and waiting actions can outnumber the others many
# times over. Literal states, so the partial index actions_unfinished serves both.
# Both also count the running actions claimed ahead that wait for a parent (WAITING_AHEAD), as state ``ahead``, for
# burst_demand: they hold a worker but no burst worker should start for them alone. Not those that published their
# outline or start on their parents' outlines: they work while their parents finish.
# Both also count, as state ``claimable``, the ready builds a claim could take, for the deferral of claims
# (Coordinator._defers): one per key and spec, as single-flight leases those once, and none another batch's live
# lease holds back, as CLAIM_ACTION takes none.
COUNT_CLAIMABLE = (
    "SELECT 'claimable', c.tier, c.class, false, count(DISTINCT (c.input_key, c.spec_sha256)) FROM actions c "
    "WHERE c.state = 'ready' AND c.class = 'build' "
    f"AND (c.input_key, c.spec_sha256) NOT IN {LEASED_SPECS} GROUP BY c.tier, c.class"
)
COUNT_UNFINISHED = sa.text(
    "SELECT a.state, a.tier, a.class, b.priority > 0, count(*) FROM actions a "
    "JOIN batches b ON b.id = a.batch_id "
    "WHERE a.state IN ('waiting', 'ready', 'running') "
    "GROUP BY a.state, a.tier, a.class, b.priority > 0 "
    "UNION ALL SELECT 'ahead', a.tier, a.class, b.priority > 0, count(*) FROM actions a "
    f"JOIN batches b ON b.id = a.batch_id WHERE {WAITING_AHEAD.format(w='a')} "
    "GROUP BY a.tier, a.class, b.priority > 0 "
    f"UNION ALL {COUNT_CLAIMABLE}"
)
COUNT_ACTIVE = sa.text(
    "SELECT state, tier, class, false, count(*) FROM actions "
    "WHERE state IN ('ready', 'running') GROUP BY state, tier, class "
    "UNION ALL SELECT 'ahead', w.tier, w.class, false, count(*) FROM actions w "
    f"WHERE {WAITING_AHEAD.format(w='w')} GROUP BY w.tier, w.class "
    f"UNION ALL {COUNT_CLAIMABLE}"
)
BURST_DEMAND = sa.text(
    "SELECT at, workers FROM burst_demand "
    "WHERE at >= CAST(:now AS timestamptz) - make_interval(secs => :hold) ORDER BY at"
)


class ClaimRank(NamedTuple):
    """How a waiting claim ranks for wakes and deferral, least first: standard work packs onto warm workers first,
    then reported hosts of lower rank, then fuller burst hosts, so a partly drained one loses work to full ones and
    empties, then hosts in a stable order."""

    burst: bool  # the claim takes high work first
    unhosted: bool
    host_rank: int
    emptier: int  # a burst host's live workers, negated
    host_id: str


# A wake handed to a waiting claim: its tier, whether it was for a claim ahead, and the batch and theory made ready,
# if it was for one.
Wake = tuple[str, bool, UUID | None, str | None]
# The batch, tier and theory of a build a claim was woken for.
Hint = tuple[UUID, str, str]
# A build's hold for its holders (see Coordinator._held): when it began and ends, and its theory.
Hold = tuple[float, float, str]
# A theory's pending publication (see Coordinator._learn_locality): the attempt token of the build that left the saved
# state being uploaded, its host, and the loop time at which it ends at the latest (PUBLICATION_CAP_SECONDS).
Publication = tuple[UUID, str, float]
# How a pending publication ended, each counted in LocalityCounts as ``pending_<end>``.
PublicationEnd = Literal["finished", "failed", "replaced", "lost", "quarantined", "expired"]


class Competitor(NamedTuple):
    """The best candidate of another batch a build claim left in its ranking (see Coordinator._competitor): its
    entry, and the theory and critical depth of its batch's first ready build when the claim chose."""

    entry: RankEntry
    theory: str
    depth: int


@dataclass(frozen=True)
class _Contention:
    """A claim contention line (see Coordinator._contention), as the claim saw it, but for its batches'
    waiting-ahead counts, which are read once the claim's lease commits: why it is logged, the claiming host and
    worker, the tier, how long the build was ready, the claimed build and its best competitor as (batch, theory,
    priority, running, critical depth, tier), the ranking's builds of a positive priority running and whether it was
    capped when the claim chose, and the kept hosts' headroom."""

    reasons: str
    host: str
    worker: str
    tier: str
    wait: str
    winner: tuple[UUID, str, int, int, int, str]
    competitor: tuple[UUID, str, int, int, int, str] | None
    running_priority: int
    capped: bool
    kept: str

    def line(self, priority_cap: int, ahead: list[int] | None) -> str:
        """The line, with ``ahead``, the winner's and competitor's waiting-ahead counts, or ``?`` without them."""

        def build(place: tuple[UUID, str, int, int, int, str], count: int | None) -> str:
            batch, theory, priority, running, depth, tier = place
            return (
                f"{str(batch)[:8]},{theory},p{priority},r{running},a{'?' if count is None else count},d{depth}"
                + ("" if tier == self.tier else f",{tier}")
            )

        counts: list[int | None] = list(ahead) if ahead is not None else [None, None]
        other = "-" if self.competitor is None else build(self.competitor, counts[1])
        return (
            f"claim contention {self.reasons} host={self.host} worker={self.worker} tier={self.tier} "
            f"wait_s={self.wait} winner={build(self.winner, counts[0])} competitor={other} "
            f"running_priority={self.running_priority} priority_cap={priority_cap} capped={int(self.capped)} "
            f"kept={self.kept}"
        )


def _claim_rank(tiers: list[str], host_id: str | None, host_rank: int = 0, workers: int = 0) -> ClaimRank:
    """The rank of a claim of ``tiers`` from ``host_id`` of ``host_rank``, which runs ``workers`` live workers."""
    burst = tiers[0] != "standard"
    return ClaimRank(burst, host_id is None, host_rank, -workers if burst else 0, host_id or "")


class Coordinator:
    """Owns the database engine and the cache client; every rule of the coordinator lives here."""

    def __init__(self, engine: AsyncEngine, cache: httpx.AsyncClient, settings: Settings) -> None:
        self.engine = engine
        self.cache = cache
        self.settings = settings
        self.cache_nodes = cache_nodes(settings.cache_url)
        self.membership = Membership(self.cache_nodes, [slot.url for slot in settings.cache_slots])
        self.membership_lock = asyncio.Lock()
        self.serving_lock = asyncio.Lock()
        self.serving: tuple[float, list[str]] | None = None  # when the serving slots were last read, and them
        self.clock: Callable[[], datetime] = lambda: datetime.now(UTC)
        self.cache_pool = (CachePool(engine, settings.cache_slots, CommandAdapter(settings.cache_pool_cmd),
                                     drain_seconds=settings.cache_drain_seconds,
                                     hold_seconds=settings.cache_scale_down_hold_s,
                                     cpu_hold_seconds=settings.scale_down_hold_s,
                                     workers_per_node=settings.cache_workers_per_node,
                                     max_workers=settings.max_burst_workers,
                                     launch_timeout_seconds=settings.cache_launch_timeout_seconds)
                           if settings.cache_pool_cmd else None)
        self.scaler: ScaleRun | None = None  # the scale command's last run
        self.scale_lock = asyncio.Lock()
        self.scale_pending = False
        self.scale_task: asyncio.Task[None] | None = None
        # How many actions this process's release has made ready, and waiting claims' tiers, rank, wake (the tier
        # and whether it was for a claim ahead) and whether they may claim ahead, oldest first (the tie-breaker
        # within a host); see claim.
        self.made_ready = 0
        self.claim_waiters: list[tuple[list[str], ClaimRank, asyncio.Future[Wake], bool]] = []
        self.claiming: Counter[tuple[str, str]] = Counter()  # the claims under way, by host and worker
        self.ahead_workers: set[tuple[str, str]] = set()  # the workers, by host, whose last claim could claim ahead
        self.rankings: dict[tuple[str, ...], _Ranking] = {}  # the build claims' shared rankings, by tiers
        self.ranking_reads: dict[tuple[str, ...], asyncio.Task[_Ranking]] = {}
        self.run_admission = asyncio.Lock()  # wait before checkout; the DB advisory lock still spans replicas
        # When a run claim of (tiers, slots) last found none to take: every claim asks, so a "no" is reused for as
        # long as a ranking read is, until a run is made ready or a run lease ends (_runs_changed).
        self.no_runs: dict[tuple[tuple[str, ...], int], float] = {}
        self.runs_changed = 0  # how many times _runs_changed ran, so a "no" read across one isn't kept
        self.rankings_forgotten = 0  # how many times _forget_rankings dropped one, so reads begun before keep none
        # The claims ahead's shared read, the lock its readers take, and how many times _ahead_changed outdated it.
        self.ahead_read: _AheadRead | None = None
        self.ahead_lock = asyncio.Lock()
        self.ahead_changes = 0
        self.ahead_turns: dict[UUID, _AheadTurn] = {}  # by batch; see _claim_ahead_in
        # When each cache entry was last found, the checks of the cache under way, and how many times
        # input-missing results forgot both; see _in_cache.
        self.found_in_cache: dict[str, float] = {}
        self.cache_checks: dict[str, asyncio.Task[bool | None]] = {}
        self.cache_forgotten = 0
        # The batches whose releases were asked for and not yet started, None for every batch, and the tasks that
        # run them, one for every batch's and one for single batches'; see request_release.
        self.release_pending: set[UUID | None] = set()
        self.releasers: dict[bool, asyncio.Task[None]] = {}
        # The copies other batches' workers built that releases are to mark done, by batch and key, with the
        # builder's log and whether the copy's batch loads ahead; see complete. Claims here pass over them meanwhile.
        self.peers_done: dict[UUID, dict[str, tuple[str | None, bool]]] = {}
        # What workers reported of their hosts, by host id, and when. Kept in memory: each coordinator process
        # knows the hosts whose workers' requests reached it.
        self.hosts: dict[str, tuple[datetime, HostReport]] = {}
        # For the quarantine, also in memory: the host, worker and tiers of each lease, oldest first; each host's
        # infrastructure failures in a row, with their batch (None once they span more than one), and its last probe
        # claim; and the workers that last claimed, reported or heartbeat from each host, when, and whether they are
        # burst workers. See _quarantine.
        self.lease_hosts: dict[UUID, tuple[str, str, list[str]]] = {}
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
        self.infra_streak: dict[str, tuple[int, UUID | None]] = {}
        self.probe_at: dict[str, datetime] = {}
        self.host_workers: dict[str, dict[str, tuple[datetime, tuple[str, ...]]]] = {}  # when seen, and its tiers
        # The most burst workers seen running at once on each burst host while it is live, and the live burst hosts'
        # slots each target check found over the demand replay window, in time order (see _held_burst_target).
        self.burst_host_peaks: dict[str, int] = {}
        self.live_slots: deque[tuple[datetime, int]] = deque()
        # For locality, also in memory: the dependency context (deps-key) workers last reported for each theory; the
        # theories each host last ran and their contexts, least recent first, and when the host last had a worker
        # seen lately; the times a batch and tier was passed over for them; each batch and tier a claim left for its
        # holders, with when, until when and for which hosts (see _held); the ready builds the last count found; and
        # what locality did. See _local_entry.
        self.theory_deps: dict[str, str] = {}
        self.host_keys: dict[str, dict[str, None]] = {}
        # The host of each theory's latest finished action that saved state (not a cache hit), least recent first;
        # and since when each such host has had a build of its left to another host after the build's hold ended:
        # the end of the first such hold, until it next claims one (see _count_claim).
        self.last_host: dict[str, str] = {}
        # Each locality key's pending publication, least recent first, held by its last host (see _learn_locality).
        self.publications: dict[str, Publication] = {}
        # The builds held for a pending publication during their current hold, counted once leased (see _held).
        self.publication_holds: set[tuple[UUID, str]] = set()
        # The checkout each batch that named one came from, least recent first; see _theory_key.
        self.batch_checkout: dict[UUID, str] = {}
        self.last_missed: dict[str, float] = {}
        self.keys_seen: dict[str, datetime] = {}
        self.passed_over: dict[tuple[UUID, str], int] = {}
        # When the claim contention line last logged a batch and tier passed over; see _contention.
        self.contention_logged: dict[tuple[UUID, str], float] = {}
        self.contention_logs: set[asyncio.Task[None]] = set()  # lines reading their counts; see _log_contention
        self.holds: dict[tuple[UUID, str], Hold] = {}
        self.ready_builds = 0
        self.ready_high = 0  # high-tier builds ready at that count
        # Of the builds of each tier ready at that count, those a claim could take, less those this process leased
        # since (see _defers).
        self.claimable: dict[str, int] = {}
        self.leased: Counter[str] = Counter()  # the builds this process leased, by tier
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
            create_async_engine(
                settings.database_url,
                pool_pre_ping=True,
                pool_size=settings.database_pool_size,
                max_overflow=0,
                pool_timeout=settings.database_pool_timeout_s,
                connect_args={
                    "server_settings": {
                        "statement_timeout": DATABASE_STATEMENT_TIMEOUT,
                        "idle_in_transaction_session_timeout": DATABASE_STATEMENT_TIMEOUT,
                    }
                },
            ),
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
        if self.scale_task is not None:
            await self.scale_task
        for task in [*self.releasers.values(), *self.contention_logs]:
            task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await task
        await self.cache.aclose()
        await self.engine.dispose()

    async def submit(
        self, batch: Batch, profile: str, action_class: str = "build", max_heap_mb: int | None = None,
        *, fail_fast: bool = False, priority: int = 0, ahead_cap: int | None = None, batch_id: UUID | None = None,
        checkout: str | None = None,
    ) -> UUID:
        """Store a batch; its actions without uncached parents become ready. With ``ahead_cap``, up to that many
        of its actions at once may be claimed ahead of their parents; see _claim_ahead.

        The batch is stored under ``batch_id``, a new id if None. A batch already stored under it is kept as it is,
        and its id returned: that is a client's retry of a submission whose answer it never got. A retry that comes
        while the first submission is still storing waits for it. ``checkout`` names the client checkout the batch
        came from, which its theories' locality is kept per (see _theory_key)."""
        batch_id = batch_id or uuid4()
        if checkout is not None:
            self.batch_checkout.pop(batch_id, None)
            self.batch_checkout[batch_id] = checkout
            if len(self.batch_checkout) > MAX_THEORY_DEPS:
                del self.batch_checkout[next(iter(self.batch_checkout))]
        parents: defaultdict[str, int] = defaultdict(int)
        for child, _ in batch.edges:
            parents[child] += 1
        dag_priority = dag_priorities([a.input_key for a in batch.actions], batch.edges)
        packages = [a.theory.split(":", 1)[0] for a in batch.actions]
        names = [a.theory.split(":", 1)[1] for a in batch.actions]
        async with self.engine.begin() as conn:
            stored = await conn.scalar(
                sa.text(
                    "INSERT INTO batches (id, state, profile, max_heap_mb, fail_fast, priority, ahead_cap) "
                    "VALUES (:id, :state, :profile, :max_heap_mb, :fail_fast, :priority, :ahead_cap) "
                    "ON CONFLICT (id) DO NOTHING RETURNING id"
                ),
                {
                    "id": batch_id,
                    "state": "running" if batch.actions else "done",
                    "profile": profile,
                    "max_heap_mb": max_heap_mb,
                    "fail_fast": fail_fast,
                    "priority": priority,
                    "ahead_cap": ahead_cap,
                },
            )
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
            rows = list(await conn.execute(CHANGED_ACTIONS, {"batch_id": batch_id, "since": str(since)}))
            held: dict[str, tuple[UUID, datetime | None]] = {}
            for key, held_by, held_since in await conn.execute(HELD_READY_ACTIONS, {"batch_id": batch_id}):
                held.setdefault(key, (held_by, held_since))
            # A hold that starts, changes or ends after an action became ready writes nothing to its row, so the
            # held actions, and those held before, are read again here for a follower to see it.
            unchanged = (held.keys() | set(held_before)) - {row.input_key for row in rows}
            if unchanged:
                rows += await conn.execute(ACTIONS_OF_KEYS, {"batch_id": batch_id, "keys": sorted(unchanged)})
                rows.sort(key=lambda row: (row.theory, row.input_key))
            actions = [
                ActionStatus(
                    *row[:-1],
                    json.loads(row[-1]) if row[-1] is not None else None,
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
        async with self.engine.begin() as conn:
            state = await self._lock_batch(conn, batch_id)
            if state != "running":
                return state
            await self._end_batch(conn, batch_id, "cancelled", None)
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
    ) -> Claim | None:
        """Lease a ready action to ``worker``, waiting up to ``wait_s`` seconds for one, or None if none became
        ready: of any of ``tiers``, the batch with the fewest running actions, then the one
        that least recently had one claimed, then the oldest; within it, the action with the deepest chain of
        dependents, then the most dependents.

        A wait ends early once ``disconnected`` says the worker has gone, and a claim it has gone from by the time
        it took an action gives that action back, so no action is leased to nobody. Each
        action this process's ``release`` makes ready wakes one compatible claim, preferring warm workers, then
        hosts of lower ``host_rank``, then hosts with more live workers, then hosts in canonical order, with FIFO
        ties. Unwoken claims defer each tier to
        better-ranked waiters, so polling workers don't spread work back onto tail hosts, but not a tier with a build
        held for their host (_held_for), which they then prefer. Waits recheck every
        ``CLAIM_RECHECK_SECONDS``, for actions another coordinator process made ready and for an action whose
        woken claim took another one or lost it to another claim; a claim woken that leaves without trying wakes
        the next. A claim that found only builds left for other hosts (see _held) waits no longer than their hold.

        A claim ``ahead`` comes from a worker that can load ahead: when nothing is ready, it may get an action of a
        batch that loads ahead whose parents still run; see _claim_ahead.
        """
        loop = asyncio.get_running_loop()
        deadline = loop.time() + wait_s
        rank = self._waiter_rank(tiers, host_id, host_rank)
        # Done once a wake was handed to this claim.
        woken: asyncio.Future[Wake] = loop.create_future()

        def undeferred(*, ahead_only: bool) -> list[str]:
            """The tiers this claim doesn't leave to better-ranked unwoken waiters (see _defers), of those that may
            claim ahead if ``ahead_only``."""
            # An ahead wake bypassed better-ranked waiters that can't claim ahead, so it lifts only the ahead deferral,
            # but, from a burst host, not of the tiers whose scale-in line for claims ahead moved past it since.
            if woken.done() and ahead_only:
                return [tier for tier in tiers if not self._above_line(rank, tier, ahead=True)]
            # A build wake lifts it for builds, but, from a burst host, only of the tier it was woken for (see
            # _wake_claim) and the tiers whose scale-in line takes the host in.
            if woken.done() and not woken.result()[1]:
                return [tier for tier in tiers if tier == woken.result()[0] or not self._above_line(rank, tier)]
            return [tier for tier in tiers if not self._defers(tier, rank, ahead_only=ahead_only)]

        # Counted from entry to return, so its host keeps its slot on the scale-in line (see _kept_hosts) also while
        # it tries to claim rather than waits.
        claiming = (host_id or "", worker)
        self.claiming[claiming] += 1
        try:
            while True:
                if host_id is not None and (quarantine := self._quarantine(host_id)) is not None:
                    # A quarantined host waits apart from the other claims, so it neither gets their wakes nor
                    # holds them back, and claims once each PROBE_SECONDS while failures quarantine it.
                    self._pass_wake(woken)
                    woken = loop.create_future()
                    now = self.clock()
                    probe = self.probe_at.get(host_id)
                    if quarantine == "failures" and (probe is None or (now - probe).total_seconds() >= PROBE_SECONDS):
                        self.probe_at[host_id] = now
                        claimed, _ = await self._claim(tiers, worker, disconnected=disconnected)
                        if claimed is not None:
                            self._lease_host(claimed.attempt_token, host_id, worker, tiers)
                        claimed = await self._answered(claimed, disconnected)
                        if claimed is not None:
                            self._ran_on(host_id, self._theory_key(claimed.batch_id, claimed.theory))
                        return claimed
                    remaining = deadline - loop.time()
                    if remaining <= 0:
                        return None
                    await asyncio.sleep(min(remaining, CLAIM_RECHECK_SECONDS))
                    if disconnected is not None and await disconnected():
                        return None
                    continue
                # Work made claimable during the attempt is retried at once, for workers that can take it.
                seen = (self.made_ready, self.ahead_changes if ahead else 0)
                # One read of claims ahead for the attempt, so the scale-in line for claims ahead counts the actions
                # the attempt may claim ahead, not those of an older read (see _ahead_ready).
                read = await self._ahead_candidates() if ahead else None
                if ahead and disconnected is not None and await disconnected():
                    self._pass_wake(woken)
                    return None
                rank = self._waiter_rank(tiers, host_id, host_rank)  # as the host's workers are now
                eligible_tiers = undeferred(ahead_only=False)
                # A better-ranked waiter that can't claim ahead leaves the actions claimed ahead to this one.
                ahead_tiers = undeferred(ahead_only=True) if ahead else []
                # A claim woken for a batch made ready prefers it; see _claim_build. So does one from a host a build is
                # held for, which takes that build even where it defers to better-ranked waiters, which would
                # otherwise take it cold, but only that build.
                hint, held_tiers = None, frozenset[str]()
                if woken.done() and (wake := woken.result())[2] is not None and wake[3] is not None and not wake[1]:
                    hint = (wake[2], wake[0], wake[3])
                elif not woken.done():
                    held_tiers = self._held_for(tiers, host_id)
                hint_only = held_tiers.difference(eligible_tiers)
                claim_tiers = [t for t in tiers if t in eligible_tiers or t in hint_only]

                def kept(tier: str) -> bool:
                    """Whether this host is still below the line for claims ahead of ``tier``, which may have moved
                    past it during the claim's awaits; checked as each claim ahead is about to be made."""
                    return not self._above_line(rank, tier, ahead=True)

                outranked = (
                    self._outranked_by_ahead(read, ahead_tiers, kept)
                    if read is not None and ahead_tiers and claim_tiers else None
                )
                claimed, held_until = (
                    await self._claim(
                        claim_tiers, worker, outranked, host_id, hint, hint_only, held_tiers, tiers, disconnected
                    )
                    if claim_tiers else (None, None)
                )
                # Builds left for their holders still rank before claims ahead.
                if claimed is None and read is not None and ahead_tiers and held_until is None:
                    if disconnected is not None and await disconnected():
                        self._pass_wake(woken)
                        return None
                    claimed = await self._claim_ahead(read, ahead_tiers, worker, kept=kept, disconnected=disconnected)
                if claimed is None and disconnected is not None and await disconnected():
                    self._pass_wake(woken)
                    return None
                remaining = deadline - loop.time()
                if claimed is not None or remaining <= 0:
                    # Recorded before the answer, so the scale-in line counts a lease while it waits (as _claim
                    # records a build's); a lease given back drops it.
                    if claimed is not None and host_id is not None:
                        self._lease_host(claimed.attempt_token, host_id, worker, tiers)
                    claimed = await self._answered(claimed, disconnected)
                    if claimed is not None and host_id is not None:
                        self._ran_on(host_id, self._theory_key(claimed.batch_id, claimed.theory))
                    return claimed
                woken = loop.create_future()
                if (self.made_ready, self.ahead_changes if ahead else 0) == seen:
                    waiter = (tiers, rank, woken, ahead)
                    self.claim_waiters.append(waiter)
                    try:
                        with contextlib.suppress(TimeoutError):
                            # A build left for its holder may be claimed once its hold ends.
                            wait = min(remaining, CLAIM_RECHECK_SECONDS)
                            if held_until is not None:
                                wait = min(wait, max(0.0, held_until - loop.time()))
                            await asyncio.wait_for(asyncio.shield(woken), wait)
                    finally:
                        with contextlib.suppress(ValueError):
                            self.claim_waiters.remove(waiter)
                if disconnected is not None and await disconnected():
                    self._pass_wake(woken)
                    return None
        except asyncio.CancelledError:
            self._pass_wake(woken)
            raise
        finally:
            self.claiming[claiming] -= 1
            if not self.claiming[claiming]:
                del self.claiming[claiming]

    async def _answered(
        self, claimed: Claim | None, disconnected: Callable[[], Awaitable[bool]] | None
    ) -> Claim | None:
        """``claimed``, or None once its lease is ended when its worker has gone by now, as one ECS stopped while
        it waited does: no answer would reach it, so the action would wait out the lease. It goes back at once
        without counting the attempt or interruption."""
        if claimed is None or disconnected is None or not await disconnected():
            return claimed
        await self.give_back(claimed)
        return None

    async def give_back(self, claimed: Claim) -> None:
        """End the lease of ``claimed``, whose worker never got the claim response, without charging an interruption."""
        async with self.engine.connect() as conn:
            batch_id = await conn.scalar(
                sa.text("SELECT batch_id FROM leases WHERE attempt_token = :token"), {"token": claimed.attempt_token}
            )
        if batch_id is not None:
            await self._end_lease(claimed.attempt_token, batch_id, given_back=True)
            self.request_release(batch_id)

    def _outranked_by_ahead(
        self, read: _AheadRead, ahead_tiers: list[str], kept: Callable[[str], bool]
    ) -> _Outranking | None:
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
        return _Outranking(ahead_tiers, read, best, deepest, kept)

    async def _claim(
        self,
        tiers: list[str],
        worker: str,
        outranked: _Outranking | None = None,
        host_id: str | None = None,
        hint: Hint | None = None,
        hint_only: frozenset[str] = frozenset(),
        held_tiers: frozenset[str] = frozenset(),
        worker_tiers: list[str] | None = None,
        disconnected: Callable[[], Awaitable[bool]] | None = None,
    ) -> tuple[Claim | None, float | None]:
        """Lease a ready build of ``tiers`` from the shared ranking, else a run action. Before a ready build that
        ranks after an action that may be claimed ahead, claim one that ``outranked`` ranks before it: of a batch
        of a higher priority, else of its own batch and tier with a deeper chain of dependents; failing that, the
        build is claimed after all. A claim from ``host_id``
        may take a build its host is warm for, the batch and tier ``hint`` it was woken for, or a build of
        ``held_tiers`` held for its host; see _claim_build.

        Also returns, when the only ready builds left are held for other hosts (see _held), when the first hold
        ends: those builds are ready, so no run is claimed, and the claim asks again then. Of tiers ``hint_only``,
        it may lease only a build held for its host, and no run. A build's lease is recorded for ``host_id``, with
        the claim's ``worker_tiers``, before the wake it passes on, so that wake's scale-in line counts it."""
        started = asyncio.get_running_loop().time()
        key = tuple(tiers)
        ranking = await self._current_ranking(key)
        run_tiers = [t for t in tiers if t not in hint_only]
        floor = min(self.settings.run_floor, self.settings.run_slots)
        if floor > 0 and run_tiers:
            claimed, _ = await self._claim_run(run_tiers, worker, floor, disconnected=disconnected)
            if claimed is not None:
                return claimed, None
        while True:
            if disconnected is not None and await disconnected():
                return None, None
            row = None
            try:
                async with self.engine.begin() as conn:
                    # Never lock a batch after an action: batch writers take those locks in the opposite order.
                    row, held_until, stopped = await self._claim_build(
                        conn, ranking, outranked, host_id, hint, hint_only=hint_only, held_tiers=held_tiers,
                        worker=worker,
                    )
                    if row is not None:
                        last_host = (
                            host_id is not None and self._level(host_id, self._theory_key(row.batch_id, row.theory)) == 3
                        )
                        claimed = await self._lease(conn, row, worker, last_host=last_host)
            except BaseException:
                if row is not None and row.hold is not None:  # the build stays ready
                    ranking.theories.setdefault(row.hold[0], self._theory_key(row.batch_id, row.theory))
                    self._put_back_hold(*row.hold)
                raise
            if row is not None:
                if row.hold is not None and row.hold[0] in self.publication_holds:
                    self.publication_holds.discard(row.hold[0])
                    if row.hold[1][2] == self._theory_key(row.batch_id, row.theory):
                        waited = asyncio.get_running_loop().time() - row.hold[1][0]
                        self.locality.pending_held += 1
                        self.locality.pending_held_ms_total += round(waited * 1000)
                self._batch_changed(row.batch_id)
                if host_id is not None and worker_tiers is not None:
                    self._lease_host(claimed.attempt_token, host_id, worker, worker_tiers)
                self._leased_build(ranking, row.tier)
                if row.contention is not None:
                    self._log_contention(row.contention)
                return claimed, None
            if held_until is not None:
                return None, held_until
            if stopped is not None and (not ranking.ranked or ranking.at >= started):
                if disconnected is not None and await disconnected():
                    return None, None
                # The next ready build ranks after an action that may be claimed ahead, by a ranking read since
                # this claim started.
                assert outranked is not None
                priority, batch_id, tier = stopped.neg_priority, stopped.batch_id, stopped.tier
                # Capped by a concurrent claim since, claims ahead of other batches no longer outrank the build.
                if not ranking.capped and (above := outranked.above(-priority)):
                    # Only batches of a positive priority, above the build's, are claimed from: counted before the
                    # claim's await, as _claim_build's are.
                    ranking.running_priority += 1
                    self._cap_priorities(ranking)
                    claimed = await self._claim_ahead(
                        outranked.read, above, worker, kept=outranked.kept, above=-priority, disconnected=disconnected
                    )
                    if claimed is not None:
                        return claimed, None
                    ranking.running_priority -= 1
                    if disconnected is not None and await disconnected():
                        return None, None
                if (batch_id, tier) in outranked.deepest:
                    ready = ranking.depths.get((batch_id, tier))
                    if ready is None:  # a claim since the read took the batch's first ready build
                        async with self.engine.connect() as conn:
                            row = (await conn.execute(FIRST_READY_PLACE, {"batch_id": batch_id, "tier": tier})).first()
                        if row is not None:
                            ready = ranking.depths[(batch_id, tier)] = (row.critical_depth, row.descendant_count)
                        if disconnected is not None and await disconnected():
                            return None, None
                    if ready is not None and outranked.deeper(batch_id, tier, ready):
                        # Counted in the ranking as a build of the batch is (_claim_build), before the claim's
                        # await, so concurrent claims spread over batches and keep to the priority cap.
                        counted = stopped._replace(running=stopped.running + 1, claimed=True, last_claimed=self.clock())
                        self._replace_entry(ranking, stopped, counted)
                        if priority != 0:
                            ranking.running_priority += 1
                            self._cap_priorities(ranking)
                        claimed = await self._claim_ahead_in(
                            outranked.read, batch_id, tier, worker, kept=outranked.kept, deeper_than=ready,
                            disconnected=disconnected,
                        )
                        if claimed is not None:
                            return claimed, None
                        self._replace_entry(ranking, counted, stopped)
                        if priority != 0:
                            ranking.running_priority -= 1
                outranked = None
                continue
            # Builds of tiers hint_only not held for this host are no candidates.
            if not any(e.tier not in hint_only for e in ranking.heap) and (not ranking.ranked or ranking.at >= started):
                if not run_tiers:
                    return None, None
                claimed, retry_builds = await self._claim_run(
                    run_tiers, worker, self.settings.run_slots, builds_first=True, disconnected=disconnected
                )
                if not retry_builds:
                    return claimed, None
                started = asyncio.get_running_loop().time()
            # Refresh outside the transaction: waiting here with a connection could starve the shared read.
            if self.rankings.get(key) is ranking:
                self.rankings.pop(key)
            ranking = await self._current_ranking(key, after=started)

    @staticmethod
    def _replace_entry(ranking: "_Ranking", entry: "RankEntry", by: "RankEntry") -> None:
        """Put ``by`` in ``entry``'s place in ``ranking``, if a concurrent claim hasn't taken it out or changed it.
        The place is found whatever its priority, which a cap may have rewritten since (_cap_priorities), and ``by``
        is capped as it is."""
        if ranking.capped:
            by = by._replace(neg_priority=0)
        for i, e in enumerate(ranking.heap):
            if e[1:] == entry[1:]:
                ranking.heap[i] = by
                heapq.heapify(ranking.heap)
                return

    async def _claim_run(
        self,
        tiers: list[str],
        worker: str,
        slots: int,
        *,
        builds_first: bool = False,
        disconnected: Callable[[], Awaitable[bool]] | None = None,
    ) -> tuple[Claim | None, bool]:
        """Return a run lease or a request to retry builds, queuing before taking a pooled connection."""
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
                if builds_first and await conn.scalar(READY_BUILD, params):
                    return None, True
                # A preceding admission may have filled the floor/cap; don't rank every batch again in that case.
                if not await conn.scalar(available, params):
                    return None, False
                row = await self._claim_first(conn, params)
                if row is None:
                    return None, False
                claimed = await self._lease(conn, row, worker)
        self._batch_changed(row.batch_id)
        return claimed, False

    async def _lease(
        self,
        conn: AsyncConnection,
        row: _Claimed,
        worker: str,
        ahead_parents: tuple[AheadParent, ...] = (),
        *,
        last_host: bool = False,
    ) -> Claim:
        """Record a lease for the action locked by this transaction, claimed ahead of ``ahead_parents`` when there
        are any, from the theory's last host if ``last_host`` (see Claim.last_host).

        A plain claim of an action a claim ahead left waiting isn't one ahead; one abandoned stays so. Its waiting
        children, which may now be claimed ahead, are left to the claims ahead's next read (see _ahead_candidates):
        a large batch's plain claims would otherwise have every claim of a worker that loads ahead read again."""
        token = uuid4()
        # Whether it builds pipelined: a build of a batch that loads ahead, read by primary key in the same statement,
        # unless it's a plain claim of a leaf, whose outline nothing would start on.
        pipelined = await conn.scalar(
            sa.text(
                "UPDATE actions SET state = 'running', attempts = attempts + 1, last_claimed_at = now(), "
                "finished_at = NULL, worker = :worker, "
                "ahead = CASE WHEN :ahead THEN 'ahead' WHEN ahead = 'abandoned' THEN ahead ELSE 'no' END "
                "WHERE batch_id = :batch_id AND input_key = :input_key "
                "RETURNING class = 'build' AND (critical_depth > 0 OR :ahead) "
                "AND (SELECT ahead_cap IS NOT NULL FROM batches WHERE id = actions.batch_id)"
            ),
            {"batch_id": row.batch_id, "input_key": row.input_key, "ahead": bool(ahead_parents), "worker": worker},
        )
        await conn.execute(
            sa.text(
                "INSERT INTO leases (attempt_token, batch_id, input_key, worker, expires_at) "
                "VALUES (:token, :batch_id, :input_key, :worker, now() + make_interval(secs => :lease))"
            ),
            {
                "token": token,
                "batch_id": row.batch_id,
                "input_key": row.input_key,
                "worker": worker,
                "lease": self.settings.lease_seconds,
            },
        )
        return Claim(
            token, row.batch_id, row.spec_sha256, row.input_key, row.theory, self.settings.lease_seconds, row.max_heap_mb,
            ahead_parents, self.settings.pipeline and bool(pipelined), last_host, self.batch_checkout.get(row.batch_id),
        )

    async def _claim_ahead(
        self,
        read: _AheadRead,
        tiers: list[str],
        worker: str,
        *,
        kept: Callable[[str], bool],
        above: int | None = None,
        disconnected: Callable[[], Awaitable[bool]] | None = None,
    ) -> Claim | None:
        """Lease an action of ``tiers`` ahead of its parents: of the running batches with an ``ahead_cap``, the
        action whose chain of dependents is deepest of those whose unfinished parents all run, at most
        ``ahead_depth`` generations ahead (CLAIM_AHEAD_ACTION); of a batch with that many actions waiting ahead
        (WAITING_AHEAD), only one whose unfinished parents all published their outline. Its claim names its
        unfinished ancestors, ancestors first, whose outputs its worker waits for.

        Candidates come from ``read``, which the claims of ``claim_ranking_seconds`` share; each batch is then locked,
        as every writer of it does first, so its cap and the parents' states are rechecked against concurrent claims
        and completions. A batch and tier found with nothing to claim are skipped until the next read. With
        ``above``, only batches of a higher priority are claimed from.
        """
        # In the read's order, priority first, whatever the tier, as a plain claim takes them.
        for batch_id, tier in dict.fromkeys(
            (b, t) for b, _, t, priority, *_ in read.candidates if t in tiers and (above is None or priority > above)
        ):
            if (batch_id, tier) in read.exhausted:
                continue
            claimed = await self._claim_ahead_in(read, batch_id, tier, worker, kept=kept, disconnected=disconnected)
            if claimed is not None:
                return claimed
            if disconnected is not None and await disconnected():
                return None
        return None

    async def _claim_ahead_in(
        self,
        read: _AheadRead,
        batch_id: UUID,
        tier: str,
        worker: str,
        *,
        kept: Callable[[str], bool],
        deeper_than: tuple[int, int] | None = None,
        disconnected: Callable[[], Awaitable[bool]] | None = None,
    ) -> Claim | None:
        """Lease the best action of ``tier`` of ``batch_id`` that ``read`` found may be claimed ahead, if any still
        may, or mark the batch and tier exhausted in ``read``. With ``deeper_than``, only of those with a deeper
        chain of dependents, as (critical depth, descendants): when none may, they leave ``read``, and the batch's
        others stay candidates. At the batch's ``ahead_cap`` only an action whose unfinished parents all still
        published their outline may be, which won't wait (WAITING_AHEAD); the batch's others leave ``read``.

        This process's claims ahead of one batch take their turns in memory before the batch's row lock, which each
        would otherwise wait for holding a pooled connection: one big batch's claims filled the pool. A claim whose
        turn comes finds in ``read`` what the claims before it took, and leases nothing if the scale-in line for claims
        ahead moved past its host meanwhile (``kept``)."""
        async with self._ahead_turn(batch_id):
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
                            "SELECT ahead_cap, max_heap_mb FROM batches WHERE id = :id AND state = 'running' FOR UPDATE"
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
                    waiting = await conn.scalar(COUNT_WAITING_AHEAD, {"batch_id": batch_id, "outlined": outlined})
                    at_cap = waiting >= batch.ahead_cap
                    if at_cap:
                        read.candidates = [c for c in read.candidates if c[0] != batch_id or c[5]]
                        tried = keys(outlined_only=True)
                    if tried:
                        row = await self._lock_unleased(
                            conn, CLAIM_AHEAD_ACTION,
                            {
                                "batch_id": batch_id, "keys": tried, "tier": tier, "depth": depth,
                                "outlined": outlined, "outlined_only": at_cap,
                            },
                        )
                if row is None:
                    if deeper_than is None:
                        read.exhausted.add((batch_id, tier))
                    else:
                        read.candidates = [c for c in read.candidates if c[0] != batch_id or c[1] not in tried]
                    return None
                parents = (
                    await conn.execute(
                        AHEAD_PARENTS,
                        {"batch_id": batch_id, "keys": [row.input_key], "depth": depth, "outlined": outlined},
                    )
                ).all()
                ahead_parents = tuple(AheadParent(p.input_key, p.spec_sha256) for p in parents)
                if not kept(tier):  # the line moved past this host while it waited for the batch's lock
                    return None
                claimed = await self._lease(
                    conn,
                    _Claimed(batch_id, row.input_key, row.spec_sha256, row.theory, batch.max_heap_mb),
                    worker,
                    ahead_parents,
                )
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

    @contextlib.asynccontextmanager
    async def _ahead_turn(self, batch_id: UUID) -> AsyncIterator[None]:
        """Hold ``batch_id``'s claims ahead in this process to one at a time; see _claim_ahead_in."""
        turn = self.ahead_turns.get(batch_id)
        if turn is None:
            turn = self.ahead_turns[batch_id] = _AheadTurn(asyncio.Lock())
        turn.claims += 1
        try:
            async with turn.lock:
                yield
        finally:
            turn.claims -= 1
            if not turn.claims:
                del self.ahead_turns[batch_id]

    async def _ahead_candidates(self) -> _AheadRead:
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
                    AHEAD_CANDIDATES,
                    {"depth": self.settings.ahead_depth_limit, "outlined": list(self.outlined_tokens)},
                )).all()
            self.ahead_read = _AheadRead(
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
        self, conn: AsyncConnection, statement: sa.TextClause, params: dict[str, Any]
    ) -> sa.Row[Any] | None:
        """The build action ``statement`` locks with ``params``, passing over those whose key another claim is
        leasing or leased since the statement's snapshot (see LOCK_KEY), and those a release is to mark done."""
        taken = list(self.peers_done.get(params["batch_id"], ()))
        while True:
            row = (await conn.execute(statement, {**params, "taken": taken})).first()
            if row is None or (
                await conn.scalar(LOCK_KEY, {"key": row.input_key, "spec": row.spec_sha256})
                and not await conn.scalar(KEY_LEASED, {"key": row.input_key, "spec": row.spec_sha256})
            ):
                return row
            taken.append(row.input_key)

    async def _claim_first(self, conn: AsyncConnection, params: dict[str, object]) -> _Claimed | None:
        """Lock the first ready action ``params`` accept that no other claim holds; see CLAIM_CANDIDATES."""
        for candidate in (await conn.execute(CLAIM_CANDIDATES, params)).all():
            row = (
                await conn.execute(
                    CLAIM_ACTION,
                    {
                        "batch_id": candidate.batch_id,
                        "class": candidate.action_class,
                        "tier": candidate.tier,
                        "taken": list(self.peers_done.get(candidate.batch_id, ())),
                    },
                )
            ).first()
            if row is not None:
                return _Claimed(candidate.batch_id, row.input_key, row.spec_sha256, row.theory, candidate.max_heap_mb)
        return None

    async def _claim_build(
        self,
        conn: AsyncConnection,
        ranking: "_Ranking",
        outranked: _Outranking | None = None,
        host_id: str | None = None,
        hint: Hint | None = None,
        *,
        hint_only: frozenset[str] = frozenset(),
        held_tiers: frozenset[str] = frozenset(),
        worker: str = "",
    ) -> tuple[_Claimed | None, float | None, RankEntry | None]:
        """Lock a ready build from the shared ranking, without refreshing it inside the transaction.

        Put each candidate back with one more running action before trying it, and its batch's entry of another tier
        if the ranking has one, so concurrent claims spread over batches as fresh rankings would. Exhausted batch/tier
        pairs are skipped until the next shared read. Stop at a candidate ``outranked`` says ranks after a claim ahead,
        leaving it in the ranking, and return it.

        Once batches of a positive priority run ``priority_cap`` builds, the ranking is capped (_cap_priorities):
        their builds rank like priority-0 ones, and claims ahead no longer outrank them, so priority work loses its
        precedence. Their claims count towards the cap before they await their lock, so concurrent claims sharing
        the ranking don't all take its last slot. Rankings of other tier lists count only their own claims until
        their next read, so together they may pass the cap by a few builds for up to ``claim_ranking_seconds``.

        A claim from ``host_id`` may then take, instead of the chosen candidate, the batch and tier ``hint`` it was
        woken for (_hinted_entry), a build of ``held_tiers`` held for its host (_held_entry) or another candidate
        of its band its host holds (_local_entry); else it passes over a candidate held for another host (_held) for
        the next one, as a swap passes over the chosen one, waking a claim on a host it is held for (_wake_holders).
        When only such candidates are left, it returns no build and when the first of their holds ends. Of tiers
        ``hint_only``, it takes only a build held for ``host_id``: the claim defers them to better-ranked claims.

        A build ``worker`` locks may carry a contention line, with its best competitor left in the ranking
        (_contention), for _claim to log once the lease commits.
        """
        def kept_lines(tier: str) -> set[str]:
            return self._kept_hosts(
                (len(ranking.heap) if tier != "high" else sum(e.tier == "high" for e in ranking.heap)) + 1, tier
            )

        kept = functools.cache(kept_lines)
        # The contention line's competitor reads lines of its own, so that only the steps that use the claim's
        # draw them, from the heap and fleet as they are when they first ask.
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
            entry = heapq.heappop(ranking.heap)
            if entry.key in ranking.exhausted:
                continue
            priority, running, batch_id, tier = entry.neg_priority, entry.running, entry.batch_id, entry.tier
            # A hint is for the first candidate of its build's priority only, of any tier, as a woken claim's; a
            # build held for this host for the first candidate of ``held_tiers``.
            hinted, fits = None, False
            if hint is not None and priority == hint_priority:
                hinted, hint = self._hinted_entry(ranking, entry, host_id, hint, kept), None
                fits = self._held_here(ranking, (hinted or entry).key, host_id, kept)
            elif check_held and tier in held_tiers:
                check_held = False
                hinted = self._held_entry(ranking, entry, host_id, held_tiers, kept)
                fits = self._held_here(ranking, (hinted or entry).key, host_id, kept)
            if tier in hint_only and not fits:
                held.append(entry)
                continue
            if outranked is not None and (
                (not ranking.capped and outranked.above(-priority))
                or outranked.deeper(batch_id, tier, ranking.depths.get((batch_id, tier)))
            ):
                heapq.heappush(ranking.heap, entry)
                put_back_held()
                # Held builds rank before claims ahead too, so a claim that left some waits for their holds to end.
                return None, held_until, entry
            passed = None  # the candidate passed over for one this host is warm for
            local = hinted if tier in hint_only else hinted or self._local_entry(ranking, entry, host_id, hint_only, kept)
            # Nor is a batch swapped in whose deeper claim ahead goes before its ready build, even one held here.
            if (
                local is not None and outranked is not None
                and outranked.deeper(local.batch_id, local.tier, ranking.depths.get(local.key))
            ):
                local = None
                # The claim takes only a held build of this tier: the head, if it is held here too, else none.
                if tier in hint_only and not self._held_here(ranking, (batch_id, tier), host_id, kept):
                    held.append(entry)
                    continue
            # Only the held build is taken for its hold: another of the batch is another claim's to take.
            only_held = tier in hint_only or (
                local is not None and self._held_here(ranking, local.key, host_id, kept)
            )
            if local is not None:
                ranking.heap[ranking.heap.index(local)] = entry
                heapq.heapify(ranking.heap)
                self._wake_holders(ranking, entry, host_id, kept)
                passed, entry = (batch_id, tier), local
                priority, running, batch_id, tier = entry.neg_priority, entry.running, entry.batch_id, entry.tier
            elif (until := self._held(ranking, entry, host_id, kept)) is not None:
                held.append(entry)
                held_until = until if held_until is None else min(held_until, until)
                continue
            # Before the builds this claim passed over for their holds are back: it could take none of them.
            competitor = self._competitor(ranking, batch_id, host_id, hint_only, competitor_kept)
            chosen = (ranking.running_priority, ranking.capped)  # as the claim chose, before it counts
            put_back_held()
            now = self.clock()
            heapq.heappush(ranking.heap, entry._replace(running=running + 1, claimed=True, last_claimed=now))
            # A batch ranked for both tiers counts the claim for both, else it would get two claims to another's one.
            sibling = next(
                (e for e in ranking.heap if e.batch_id == batch_id and e.tier != tier and e.key not in ranking.exhausted),
                None,
            )
            if sibling is not None:
                counted = sibling._replace(running=sibling.running + 1, claimed=True, last_claimed=now)
                self._replace_entry(ranking, sibling, counted)
            # The batch's next ready build is another one, whose theory and place the ranking don't know.
            theory = ranking.theories.pop((batch_id, tier), None)
            ranking.depths.pop((batch_id, tier), None)
            if priority != 0:
                ranking.running_priority += 1
                self._cap_priorities(ranking)
            if passed is not None:  # counted before the lock's await, as the cap is, so concurrent claims see it
                self.passed_over[passed] = self.passed_over.get(passed, 0) + 1
                if len(self.passed_over) > MAX_LEASE_HOSTS:  # those of batches that ended unclaimed
                    del self.passed_over[next(iter(self.passed_over))]
            # Taken before the await, so a concurrent claim that misses the build doesn't drop it first.
            hold = self.holds.pop((batch_id, tier), None)
            try:
                row = await self._lock_unleased(
                    conn, CLAIM_ACTION, {"batch_id": batch_id, "class": "build", "tier": tier}
                )
            except BaseException:  # the build stays ready
                if theory is not None:
                    ranking.theories.setdefault((batch_id, tier), theory)
                if hold is not None:
                    self._put_back_hold((batch_id, tier), hold)
                raise
            theory_key = None if row is None else self._theory_key(batch_id, row.theory)
            if row is not None and only_held and (hold is None or theory_key != hold[2]):
                row = None  # another build of the batch; the lock ends with the transaction
            self.passed_over.pop((batch_id, tier), None)
            if row is not None:
                if passed is not None:
                    self.locality.claims += 1
                if hold is not None and theory_key == hold[2]:
                    waited = round((asyncio.get_running_loop().time() - hold[0]) * 1000)
                    self.locality.held_waits += 1
                    self.locality.held_ms_total += waited
                if host_id is not None:
                    self._count_claim(theory_key, tier, host_id, kept, hold)
                contention = self._contention(
                    kept, worker, host_id, (priority, running, batch_id, tier), row, competitor, chosen
                )
                taken = None if hold is None else ((batch_id, tier), hold)
                claimed = _Claimed(
                    batch_id, row.input_key, row.spec_sha256, row.theory, entry.max_heap_mb, taken, tier, contention
                )
                return claimed, None, None
            if passed is not None and (count := self.passed_over.get(passed)) is not None:
                if count > 1:
                    self.passed_over[passed] = count - 1
                else:
                    del self.passed_over[passed]
            if priority != 0:
                ranking.running_priority -= 1
            if sibling is not None:
                self._replace_entry(ranking, counted, sibling)
            if hold is not None:
                self._put_back_hold((batch_id, tier), hold)
            ranking.exhausted.add((batch_id, tier))
        put_back_held()
        return None, held_until, None

    def _competitor(
        self,
        ranking: "_Ranking",
        batch_id: UUID,
        host_id: str | None,
        hint_only: frozenset[str],
        kept: Callable[[str], set[str]],
    ) -> Competitor | None:
        """The best candidate of another batch than ``batch_id`` in ``ranking``'s heap whose first ready build the
        ranking knows (one not claimed from since the read), or None, for a claim from ``host_id``: not one it would
        leave for a hold, another host's (see _held), or, of tiers ``hint_only``, any but its own (_held_here). Only
        the heap's top three are looked at, which hold its two best entries, so a candidate claimed from or exhausted
        since can hide the next one."""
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
        winner: tuple[int, int, UUID, str],
        row: sa.Row[Any],
        competitor: Competitor | None,
        chosen: tuple[int, bool],
    ) -> _Contention | None:
        """The line to log for the build ``row`` ``worker`` locked, of ``winner``'s (negated priority, running,
        batch, tier), with its best ``competitor`` (see _competitor) and the ranking's (running_priority, capped)
        ``chosen`` when the claim chose: when the build was ready CONTENTION_WAIT_SECONDS with a positive critical
        depth (``slow``), the competitor is deeper (``passed``, once per its batch and tier each
        CONTENTION_WAIT_SECONDS), or by a CONTENTION_SAMPLE chance when there is one (``sample``); else None. For
        replays of claim order against hosts and sleepers; changes nothing it reads."""
        priority, running, batch_id, tier = winner
        reasons = []
        if row.ready_s is not None and row.ready_s > CONTENTION_WAIT_SECONDS:
            reasons.append("slow")
        if competitor is not None:
            c_batch, c_tier = competitor.entry.key
            if competitor.depth > max(0, row.critical_depth):
                now = asyncio.get_running_loop().time()
                last = self.contention_logged.get((c_batch, c_tier))
                if last is None or now - last >= CONTENTION_WAIT_SECONDS:
                    self.contention_logged.pop((c_batch, c_tier), None)
                    self.contention_logged[(c_batch, c_tier)] = now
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
            report = self.hosts.get(kept_id)
            short = "?" if report is None else int(report[1].memory_short)
            idle = "?" if report is None or report[1].cpu_idle_pct is None else report[1].cpu_idle_pct
            # Its workers seen lately, as _kept_hosts counts them: the others may have gone.
            live = sum(
                (at - seen).total_seconds() < HOST_REPORT_SECONDS
                for seen, _ in self.host_workers.get(kept_id, {}).values()
            )
            hosts.append(f"{kept_id[:8]}:{short}:{idle}:{live}")
        other = None
        if competitor is not None:
            c = competitor.entry
            other = (c.batch_id, competitor.theory, -c.neg_priority, c.running, competitor.depth, c.tier)
        return _Contention(
            "+".join(reasons),
            "-" if host_id is None else host_id[:8],
            worker or "-",
            tier,
            "-" if row.ready_s is None else f"{row.ready_s:.1f}",
            (batch_id, row.theory, -priority, running, row.critical_depth, tier),
            other,
            *chosen,
            ";".join(hosts) or "-",
        )

    def _log_contention(self, contention: _Contention) -> None:
        """Log ``contention`` in the background, once it has read its batches' waiting-ahead counts on a connection
        of its own; without them while CONTENTION_PENDING lines are reading theirs. Nothing about it can fail or
        delay the claim it describes."""
        if len(self.contention_logs) >= CONTENTION_PENDING:
            claims_logger.info(contention.line(self.settings.priority_cap, None))
            return
        task = asyncio.get_running_loop().create_task(self._log_counted(contention))
        self.contention_logs.add(task)
        task.add_done_callback(self.contention_logs.discard)

    async def _log_counted(self, contention: _Contention) -> None:
        batches = [contention.winner[0]] + ([] if contention.competitor is None else [contention.competitor[0]])
        outlined = list(self.outlined_tokens)
        try:
            async with self.engine.connect() as conn:
                ahead = [
                    await conn.scalar(COUNT_WAITING_AHEAD, {"batch_id": batch, "outlined": outlined})
                    for batch in batches
                ]
        except DATABASE_UNAVAILABLE:
            logger.warning("claim contention line logged without its counts", exc_info=True)
            claims_logger.info(contention.line(self.settings.priority_cap, None))
            return
        claims_logger.info(contention.line(self.settings.priority_cap, ahead))

    def _cap_priorities(self, ranking: "_Ranking") -> None:
        """Cap ``ranking`` once batches of a positive priority run ``priority_cap`` builds: rank their builds like
        priority-0 ones until the next read. A cap stays for the ranking's life, so claims that fail to lock
        don't flip the order back and forth."""
        if ranking.capped or ranking.running_priority < self.settings.priority_cap:
            return
        ranking.capped = True
        ranking.heap[:] = [e._replace(neg_priority=0) for e in ranking.heap]
        heapq.heapify(ranking.heap)

    def _hinted_entry(
        self,
        ranking: "_Ranking",
        entry: RankEntry,
        host_id: str | None,
        hint: Hint | None,
        kept: Callable[[str], set[str]],
    ) -> RankEntry | None:
        """The candidate of the build ``hint`` a claim from ``host_id`` was woken for, to take instead of ``entry``,
        popped from ``ranking``, or None: while it is held for this host (see _held) and of ``entry``'s priority,
        or else while it is in ``entry``'s band and no other kept host holds more of its theory, which
        _held would leave it to. Not once another claim took that build, nor past an ``entry`` whose hold ended
        (_hold_ended). As in _local_entry, ``entry`` is passed over at most LOCALITY_WINDOW times in a row."""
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
        if hinted is None or hinted.neg_priority != entry.neg_priority:
            return None
        hold = self.holds.get(key)
        if hold is not None and asyncio.get_running_loop().time() < hold[1] and hold[2] == theory:
            return hinted if self._held_here(ranking, key, host_id, kept) else None
        if self._best_level(theory, key[1], host_id, kept) > self._level(host_id, theory):
            return None
        return hinted if hinted[:2] == entry[:2] else None

    def _local_entry(
        self,
        ranking: "_Ranking",
        entry: RankEntry,
        host_id: str | None,
        hint_only: frozenset[str],
        kept: Callable[[str], set[str]],
    ) -> RankEntry | None:
        """The candidate a claim from ``host_id`` takes instead of ``entry``, popped from ``ranking``, or None.

        A host keeps the checkpoints of each theory it ran, and the shared heap of each dependency context
        (deps-key), which a cold host fetches from the cache: most of what restoring a checkpoint moves, and the
        newest checkpoints of each theory whose latest saving action ran there. So a claim from a host that didn't
        run ``entry``'s theory last takes, of the next LOCALITY_WINDOW candidates of the same
        band (priority and running actions, of any of its tiers but those ``hint_only``, which it takes only held for
        it), the first of those it holds most of (_level), if that is more
        than it holds of ``entry``'s and no other kept host holds more of it (_holds_most). Each candidate may be
        passed over LOCALITY_WINDOW times, so no batch waits for long. Only a host below the scale-in line (``kept``)
        does: the others are to empty when demand falls."""
        if not self.settings.locality or host_id is None or not self.host_keys.get(host_id):
            return None
        head = entry.key
        theory = ranking.theories.get(head)
        mine = 0 if theory is None else self._level(host_id, theory)
        if mine == 3 or self.passed_over.get(head, 0) >= LOCALITY_WINDOW or self._hold_ended(ranking, head):
            return None
        band = heapq.nsmallest(
            LOCALITY_WINDOW,
            (
                e for e in ranking.heap
                if e[:2] == entry[:2] and e.tier not in hint_only and e.key not in ranking.exhausted
            ),
        )
        local = None
        for e in band:
            t = ranking.theories.get(e.key)
            if t is not None and (level := self._level(host_id, t)) > mine and self._holds_most(host_id, t, e.tier, kept):
                local, mine = e, level
                if level == 3:
                    break
        return local

    def _held(
        self, ranking: "_Ranking", entry: RankEntry, host_id: str | None, kept: Callable[[str], set[str]]
    ) -> float | None:
        """When the hold of candidate ``entry`` for a host other than ``host_id`` ends, or None if a claim from
        ``host_id`` may take it now.

        A build is left for a host below the scale-in line (``kept``) that takes its tier and holds more of its
        theory than ``host_id`` (_level), for LOCALITY_HOLD_SECONDS from the first claim it was left by, or while
        the theory's last host has a pending publication (_publication_holds_builds) until that ends, for at most
        PUBLICATION_CAP_SECONDS from that claim (see _end_publication); each claim leaving it sets which, as the
        publication and the scale-in line stand then, a hold live when the publication registered included. It is held
        for the kept hosts holding the most of it (_holds_most), as they are when a claim from one comes (_held_here):
        the scale-in line and what hosts hold move during a hold. Each claim leaving it wakes a claim waiting on one
        of them, if one waits, and its end wakes the best-ranked waiting claim (_wake_at_hold_end), after which no claim
        passes it over (_hold_ended). The hold ends with that time only, so no build waits longer, and needs a known
        theory: a batch's next build after a claim from it has none until the next ranking read."""
        head = entry.key
        if not self._leaves(ranking, entry, host_id, kept):
            return None
        theory = ranking.theories[head]
        loop = asyncio.get_running_loop()
        now = loop.time()
        pending = self._publication_holds_builds(theory, entry.tier, kept)
        # A hold another process's claim ended leaves the batch's next build, of another theory, a hold of its own.
        if (hold := self.holds.get(head)) is None or hold[2] != theory:
            seconds = PUBLICATION_CAP_SECONDS if pending else LOCALITY_HOLD_SECONDS
            hold = self.holds[head] = (now, now + seconds, theory)
            if pending:
                self.publication_holds.add(head)
            else:
                self.publication_holds.discard(head)
            if len(self.holds) > MAX_LEASE_HOSTS:  # those of batches that ended unclaimed
                self.publication_holds.discard(evicted := next(iter(self.holds)))
                del self.holds[evicted]
            loop.call_later(seconds, self._wake_at_hold_end, head, hold)
        elif (
            pending and hold[1] < hold[0] + PUBLICATION_CAP_SECONDS and now < hold[0] + PUBLICATION_CAP_SECONDS
            and hold[1] > self.publications[theory][2] - PUBLICATION_CAP_SECONDS
        ):
            # Live when its theory's publication registered, or taken by a claim then: held for the publication,
            # though its usual end may have passed since with no claim to lengthen it.
            self.publication_holds.add(head)
            hold = self.holds[head] = (hold[0], hold[0] + PUBLICATION_CAP_SECONDS, theory)
            loop.call_later(hold[1] - now, self._wake_at_hold_end, head, hold)
        elif not pending and now < hold[1] and _lengthened(hold):
            # Its publication's host left the scale-in line (or is no longer the last host): an ordinary hold.
            hold = self.holds[head] = (hold[0], min(hold[1], hold[0] + LOCALITY_HOLD_SECONDS), theory)
            if now < hold[1]:
                loop.call_later(hold[1] - now, self._wake_at_hold_end, head, hold)
        if now >= hold[1]:
            return None
        self._wake_holders(ranking, entry, host_id, kept)
        return hold[1]

    def _leaves(
        self, ranking: "_Ranking", entry: RankEntry, host_id: str | None, kept: Callable[[str], set[str]]
    ) -> bool:
        """Whether a claim from ``host_id`` leaves candidate ``entry`` to a kept host holding more of its theory,
        while the hold that starts or has started (see _held) lasts."""
        theory = ranking.theories.get(entry.key)
        if not self.settings.locality or host_id is None or theory is None:
            return False
        mine = self._level(host_id, theory)
        return mine != 3 and self._best_level(theory, entry.tier, host_id, kept) > mine

    def _hold_ended(self, ranking: "_Ranking", head: tuple[UUID, str]) -> bool:
        """Whether the build of ``head`` that ``ranking`` knows was held for a holder (see _held) and its hold has
        ended: it has waited its hold out, so no claim passes it over again."""
        hold = self.holds.get(head)
        return (
            hold is not None and asyncio.get_running_loop().time() >= hold[1] and ranking.theories.get(head) == hold[2]
        )

    def _held_here(
        self, ranking: "_Ranking", key: tuple[UUID, str], host_id: str | None, kept: Callable[[str], set[str]]
    ) -> bool:
        """Whether the build of ``key`` that ``ranking`` knows is held (see _held) for ``host_id``, a kept host
        holding the most of its theory now, and its hold hasn't ended."""
        hold = self.holds.get(key)
        return (
            hold is not None and asyncio.get_running_loop().time() < hold[1] and host_id is not None
            and ranking.theories.get(key) == hold[2] and self._holds_most(host_id, hold[2], key[1], kept)
        )

    def _held_for(self, tiers: list[str], host_id: str | None) -> frozenset[str]:
        """The tiers of ``tiers`` of builds held (see _held) whose holds haven't ended and whose theories ``host_id``
        holds some of, for a claim from ``host_id`` that wasn't woken: it looks for a build of each held for its host
        (_held_entry), by the scale-in line of the ranking it claims from."""
        if not self.settings.locality or host_id is None or not self.host_keys.get(host_id):
            return frozenset()
        now = asyncio.get_running_loop().time()
        return frozenset(
            tier for (_, tier), (_, until, theory) in self.holds.items()
            if now < until and tier in tiers and self._level(host_id, theory) > 0
        )

    def _held_entry(
        self,
        ranking: "_Ranking",
        entry: RankEntry,
        host_id: str | None,
        held_tiers: frozenset[str],
        kept: Callable[[str], set[str]],
    ) -> RankEntry | None:
        """The candidate of ``held_tiers`` and ``entry``'s priority held for ``host_id`` (_held_here) to take instead
        of ``entry``, of a theory it holds the most of if several are, or None: when ``entry`` is such a build at
        least as good, or none is. As in _hinted_entry, not past an ``entry`` whose hold ended or that was passed
        over LOCALITY_WINDOW times in a row."""
        head = entry.key
        if host_id is None or self.passed_over.get(head, 0) >= LOCALITY_WINDOW or self._hold_ended(ranking, head):
            return None

        def level(e: RankEntry) -> int:
            key = e.key
            if key in ranking.exhausted or not self._held_here(ranking, key, host_id, kept):
                return 0
            return self._level(host_id, ranking.theories[key])

        best, most = None, level(entry)
        for e in ranking.heap:
            if (
                e.neg_priority == entry.neg_priority and e.tier in held_tiers
                and ((n := level(e)) > most or n == most and best is not None and e < best)
            ):
                best, most = e, n
        return best

    def _wake_at_hold_end(self, head: tuple[UUID, str], hold: Hold) -> None:
        """Wake the best-ranked compatible claim waiting, if one is, for the build of ``head`` whose hold just ended,
        unless a claim took it: the claim that left it may have taken another build, and nothing else would come
        for it until work is next made ready. A burst host above the scale-in line isn't woken (see _wake_claim). It
        makes no new work ready, so made_ready stays."""
        if self.holds.get(head) != hold:
            return
        batch_id, tier = head
        compatible = [
            w for w in self.claim_waiters if tier in w[0] and not w[2].done() and self._quarantine(w[1].host_id) is None
        ]
        if any(self._known_burst(w[1]) for w in compatible):
            kept = self._kept_hosts(1, tier)
            compatible = [w for w in compatible if not self._tail_host(w[1], kept)]
        waiter = min(compatible, key=lambda w: w[1], default=None)
        if waiter is not None:
            waiter[2].set_result((tier, False, batch_id, hold[2]))
            self.claim_waiters.remove(waiter)

    def _put_back_hold(self, key: tuple[UUID, str], hold: Hold) -> None:
        """Put back the hold a claim took for the build of ``key`` it didn't lease, for a concurrent claim leasing
        it; if the hold ended meanwhile, its end's wake found none, so wake a claim now. A hold for a pending
        publication that ended meanwhile, which ending it couldn't see, ends now."""
        now = asyncio.get_running_loop().time()
        if _lengthened(hold) and hold[2] not in self.publications:
            hold = (hold[0], min(hold[1], now), hold[2])
        self.holds.setdefault(key, hold)
        if now >= hold[1]:
            self._wake_at_hold_end(key, hold)

    def _wake_holders(
        self, ranking: "_Ranking", entry: RankEntry, host_id: str | None, kept: Callable[[str], set[str]]
    ) -> None:
        """Wake a claim waiting on a host candidate ``entry`` is held for, if its hold hasn't ended, as a claim from
        ``host_id`` passes it over: a holder may have started waiting since the hold began."""
        head = entry.key
        hold, theory = self.holds.get(head), ranking.theories.get(head)
        if hold is None or asyncio.get_running_loop().time() >= hold[1] or theory != hold[2]:
            return
        # The most any kept host holds, this one's included: a build held for this host is held for no other.
        if (best := self._best_level(theory, entry.tier, "", kept)) > 0:
            holders = {h for h in kept(entry.tier) if h != host_id and self._level(h, theory) == best}
            self._wake_holder(entry.tier, head[0], theory, holders)

    def _wake_holder(self, tier: str, batch_id: UUID, theory: str, holders: set[str]) -> None:
        """Wake the best-ranked claim waiting on one of ``holders``, the hosts the build of ``batch_id`` and ``tier``,
        of ``theory``, is held for, if one waits. It makes no new work ready, so made_ready stays."""
        waiter = min(
            (
                w for w in self.claim_waiters
                if tier in w[0] and not w[2].done() and w[1].host_id in holders
            ),
            key=lambda w: w[1],
            default=None,
        )
        if waiter is not None:
            waiter[2].set_result((tier, False, batch_id, theory))
            self.claim_waiters.remove(waiter)
            self.locality.wakes += 1

    def _theory_key(self, batch_id: UUID, theory: str) -> str:
        """The key ``theory`` of batch ``batch_id`` has in locality (host_keys, last_host, holds, wakes, the ranking's
        theories): the theory and, when the batch named one, its checkout, so that a checkout's checks of a theory
        follow its own last host rather than that of any checkout of the theory. Its dependency context (theory_deps)
        is the theory's, whatever the checkout (_plain_theory)."""
        checkout = self.batch_checkout.get(batch_id)
        return theory if checkout is None else f"{theory} {checkout}"

    def _level(self, host_id: str, theory: str) -> int:
        """What ``host_id`` holds of ``theory``: 3 its newest checkpoints, as the theory's latest finished action that
        saved them ran there; 2 its checkpoints, as the theory ran there; 1 only its dependency context, as a
        theory sharing it ran there; 0 neither (or the context isn't known yet)."""
        keys = self.host_keys.get(host_id)
        if not keys:
            return 0
        if theory in keys:
            return 3 if self.last_host.get(theory) == host_id else 2
        deps = self.theory_deps.get(_plain_theory(theory))
        return 1 if deps is not None and deps in keys else 0

    def _best_level(self, theory: str, tier: str, host_id: str, kept: Callable[[str], set[str]]) -> int:
        """The most of ``theory`` (_level) a host below the scale-in line other than ``host_id`` that takes ``tier``
        and isn't short of memory (_memory_short) holds. The line is computed only if some host holds any of it."""
        if not any(self._level(h, theory) for h in self.host_keys if h != host_id):
            return 0
        return max(
            (
                level for h in kept(tier)
                if h != host_id and (level := self._level(h, theory)) and not self._memory_short(h)
            ),
            default=0,
        )

    def _memory_short(self, host_id: str) -> bool:
        """Whether the fresh report of ``host_id`` says it is short of memory: its workers wait for memory before
        they claim, so a build left for it would wait while another host could run it now."""
        entry = self.hosts.get(host_id)
        return (
            entry is not None and bool(entry[1].memory_short)
            and (self.clock() - entry[0]).total_seconds() < HOST_REPORT_SECONDS
        )

    def _holds_most(self, host_id: str, theory: str, tier: str, kept: Callable[[str], set[str]]) -> bool:
        """Whether ``host_id`` is below the scale-in line and holds some of ``theory`` and no less of it than any
        other kept host that takes ``tier``, so a build of it isn't left for another host."""
        mine = self._level(host_id, theory)
        return mine > 0 and host_id in kept(tier) and mine >= self._best_level(theory, tier, host_id, kept)

    def _count_claim(
        self, theory: str, tier: str, host_id: str, kept: Callable[[str], set[str]], hold: Hold | None
    ) -> None:
        """Count a build of ``theory`` and ``tier`` claimed from ``host_id`` by what its host held of it, and by the
        theory's last host (see LocalityCounts); ``hold`` is the build's hold the claim took, if any."""
        now = asyncio.get_running_loop().time()
        if (missed := self.last_missed.pop(host_id, None)) is not None:
            self.locality.last_reclaims += 1
            self.locality.last_reclaim_ms_total += round((now - missed) * 1000)
        mine = self._level(host_id, theory)
        last = self.last_host.get(theory)
        if mine == 3:
            self.locality.last_hit += 1
            if (publication := self.publications.get(theory)) is not None and publication[1] == host_id:
                self.locality.pending_hit += 1
        elif last is None or self._level(last, theory) != 3:
            self.locality.last_unknown += 1
        elif last not in kept(tier):
            self.locality.last_above_line += 1
        else:
            if hold is not None and hold[2] == theory and now >= hold[1]:
                self.locality.last_hold_expired += 1
                self.last_missed.setdefault(last, hold[1])
            else:
                self.locality.last_unheld += 1
            # Claims under way count from entry to return, so also a waiting claim woken for this build.
            workers = self.host_workers.get(last, {})
            if not any(h == last and tier in workers.get(w, (None, ()))[1] for h, w in self.claiming):
                self.locality.last_not_waiting += 1
        if mine >= 2:
            self.locality.hit_theory += 1
        elif mine == 1:
            self.locality.hit_deps += 1
        elif self._best_level(theory, tier, host_id, kept) > 0:
            self.locality.missed_held += 1
        else:
            self.locality.unheld += 1

    def _ran_on(self, host_id: str, theory: str) -> None:
        """Note that ``host_id`` runs an action of ``theory``, so holds its checkpoints and its dependency context, if
        known, from now on."""
        keys = self.host_keys.setdefault(host_id, {})
        for key in (self.theory_deps.get(_plain_theory(theory)), theory):
            if key is not None:
                keys.pop(key, None)
                keys[key] = None
        while len(keys) > HOST_LOCALITY_KEYS:
            del keys[next(iter(keys))]

    def _learn_locality(self, host_id: str, theory: str, result: Result, token: UUID, *, build: bool) -> None:
        """Take the dependency context ``result`` reports for ``theory``, which ran on ``host_id``, and the host as the
        theory's last (see _level) if the action was a ``build`` that saved checkpoints: a checkpoint target, or one
        whose exec-action failed with a prefix to save; not a run, which only loads the theory, a cache hit, a
        passing non-target, one killed before it wrote a record (which the worker wrote, with no input key) unless a
        target, or one under no-checkpoint-saves or skip-checkpoints. A host that failed an action for its own reasons,
        or ran out of memory for it (a memory failure other than Poly/ML's own heap running out), forgets the action's
        theory and context, so its retry isn't sent back there, nor waits for the host whose memory is taken.

        The theory's pending publication (see _register_publication) is replaced by a later build making a host its
        last, with that build's own if its result has ``publication=pending`` (attempt ``token``), and ends as lost
        when a failure of the host's own clears it as the theory's last host."""
        plain = _plain_theory(theory)
        learned = self.theory_deps.get(plain)
        if result.deps_key is not None:
            self.theory_deps.pop(plain, None)
            self.theory_deps[plain] = result.deps_key
            if len(self.theory_deps) > MAX_THEORY_DEPS:
                del self.theory_deps[next(iter(self.theory_deps))]
        keys = self.host_keys.get(host_id, {})
        host_memory = result.failure == "memory" and result.memory_cause != "poly-out-of-store"
        if result.status == "failed" and (result.failure in INFRA_FAILURES or host_memory):
            for key in {theory, learned, result.deps_key} - {None}:
                keys.pop(key, None)
            if self.last_host.get(theory) == host_id:
                del self.last_host[theory]
                self._end_publication(theory, "lost")
        elif result.status != "failed" or result.failure in RAN_FAILURES:
            self._ran_on(host_id, theory)
            prefix = result.status == "failed" and result.input_key is not None
            saved = prefix or (result.checkpoint_target and result.status != "cached")
            if build and saved and result.checkpoint_saves:
                self.last_host.pop(theory, None)
                self.last_host[theory] = host_id
                if len(self.last_host) > MAX_THEORY_DEPS:
                    del self.last_host[next(iter(self.last_host))]
                if result.publication_pending:
                    self._register_publication(theory, host_id, token)
                else:
                    self._end_publication(theory, "replaced")

    def _register_publication(self, theory: str, host_id: str, token: UUID) -> None:
        """Note that ``host_id``, now ``theory``'s last host, answered attempt ``token`` before uploading the saved
        state it left, which a build of the theory restores fastest there until the upload ends: builds left for the
        host (see _held), those held now included from the next claim leaving them, are held until the publication
        ends (_end_publication), and a claim waiting on the host is woken for one held now. The theory's earlier
        one, if any, is replaced, and the builds held for it stay held for this one."""
        self._end_publication(theory, "replaced", release=False)
        self.locality.pending_registered += 1
        if self._quarantine(host_id) is not None:
            self.locality.pending_quarantined += 1
            self._release_holds(theory)
            return
        loop = asyncio.get_running_loop()
        now = loop.time()
        self.publications[theory] = publication = (token, host_id, now + PUBLICATION_CAP_SECONDS)
        loop.call_later(PUBLICATION_CAP_SECONDS, self._expire_publication, theory, publication)
        for head, hold in list(self.holds.items()):
            if hold[2] == theory and now < hold[1]:
                self._wake_holder(head[1], head[0], theory, {host_id})

    def _publication_holds_builds(self, theory: str, tier: str, kept: Callable[[str], set[str]]) -> bool:
        """Whether ``theory`` has a pending publication whose host is below the scale-in line for ``tier`` and not short
        of memory (_memory_short), so the builds of the theory left for it are held until it ends (see _held)."""
        publication = self.publications.get(theory)
        return (
            publication is not None and self.last_host.get(theory) == publication[1] and publication[1] in kept(tier)
            and not self._memory_short(publication[1])
        )

    def _end_publication(self, theory: str, end: PublicationEnd, *, release: bool = True) -> None:
        """End ``theory``'s pending publication, if it has one, counting it by ``end`` (see LocalityCounts), and with
        it, if ``release``, the holds of the builds of the theory held for it: the best-ranked claim waiting is woken
        for each (_wake_at_hold_end), and the builds go to the first claims coming, as when a hold ends."""
        if self.publications.pop(theory, None) is None:
            return
        setattr(self.locality, f"pending_{end}", getattr(self.locality, f"pending_{end}") + 1)
        if release:
            self._release_holds(theory)

    def _release_holds(self, theory: str) -> None:
        """End the holds of the builds of ``theory`` lengthened for a pending publication that haven't ended (see
        _release_hold); they stay counted as held for one once claimed."""
        now = asyncio.get_running_loop().time()
        for head in [
            h for h, hold in self.holds.items() if hold[2] == theory and now < hold[1] and _lengthened(hold)
        ]:
            self._release_hold(head)

    def _release_hold(self, head: tuple[UUID, str]) -> None:
        """End the hold of the build of ``head`` now, as if its time had passed. The build is free earlier than claims
        under way reckoned, so it counts as made ready: such a claim goes round again rather than wait for the hold's
        reckoned end."""
        start, _, theory = self.holds[head]
        hold = self.holds[head] = (start, asyncio.get_running_loop().time(), theory)
        self.made_ready += 1
        self._wake_at_hold_end(head, hold)

    def _expire_publication(self, theory: str, publication: Publication) -> None:
        """End ``publication`` of ``theory`` at its deadline, if it is still the theory's."""
        if self.publications.get(theory) == publication:
            self._end_publication(theory, "expired")

    def _end_quarantined_publications(self, host_id: str) -> None:
        """End the pending publications of ``host_id`` if a report or result just quarantined it."""
        if not self.publications or self._quarantine(host_id) is None:
            return
        for theory in [t for t, (_, host, _) in self.publications.items() if host == host_id]:
            self._end_publication(theory, "quarantined")

    def published(self, token: UUID, ok: bool) -> None:
        """End the pending publication of attempt ``token`` as its worker reports it: the upload finished (``ok``) or
        failed. A token that isn't a theory's pending publication (a late, repeated or replaced report, or one from
        before a restart) ends nothing, so an older attempt's report never ends a newer one's."""
        theory = next((t for t, (pending, _, _) in self.publications.items() if pending == token), None)
        if theory is not None:
            self._end_publication(theory, "finished" if ok else "failed")

    def _kept_hosts(self, ready: int = 0, tier: str = "standard", *, ahead: bool = False) -> set[str]:
        """The hosts below the scale-in line for work of ``tier``: in the order claims pack onto them (warm hosts,
        then by rank, fullest burst hosts first, and id), the hosts not quarantined whose workers seen lately could
        run the live leases and the ready builds (the last count's, or ``ready`` if more), and at least the warm
        workers. High work, which only burst workers take, has a line of its own counting only burst workers: their
        leases and the ready high builds. So do claims ``ahead``, which warm workers don't make: their line counts the
        burst workers' leases, the ready builds of ``tier``'s line and the actions that may be claimed ahead (see
        _ahead_ready), as a line with warm workers in it would keep their idle slots for work they never take, and
        send no burst host claims ahead. A host's workers with no lease count only while they claim, or for
        ``TURNAROUND_SECONDS`` after they were last seen, as between a result and the next claim, so one that doesn't
        come back leaves no slot to wait for. A host short of memory counts only the workers it runs or that wait for
        a claim, as the others wait for memory. A host above the line is to empty, so locality never sends it work and
        its burst workers take no build a host below it could (see _defers, _wake_claim)."""
        now = self.clock()
        high = tier == "high"
        burst_only = high or ahead
        leases = Counter(host for host, _, tiers in self.lease_hosts.values() if not burst_only or "high" in tiers)
        leased = {(host, worker) for host, worker, _ in self.lease_hosts.values()}
        waiting = Counter(
            w_rank.host_id for w_tiers, w_rank, w_woken, w_ahead in self.claim_waiters
            if not w_woken.done() and tier in w_tiers and (not burst_only or "high" in w_tiers)
            and (w_ahead or not ahead)
        )
        hosts: list[tuple[tuple[bool, int, int, str], int]] = []
        ranks = self._burst_ranks(now)
        for host_id, workers in self.host_workers.items():
            fresh = [
                "high" in w_tiers for seen, w_tiers in workers.values()
                if (now - seen).total_seconds() < HOST_REPORT_SECONDS and (not burst_only or "high" in w_tiers)
            ]
            if not fresh or self._quarantine(host_id) is not None:
                continue
            report = self.hosts.get(host_id)
            rank = ranks.get(host_id, 0 if report is None else report[1].rank)
            # A host reports its leases of all tiers.
            reported = report[1].leases if report is not None and report[1].leases is not None and not burst_only else 0
            busy = leases[host_id] + waiting[host_id]
            short = report is not None and bool(report[1].memory_short)
            # Its workers that take the work and claim now, and those back from a result lately.
            free, claiming = 0, 0
            for worker, (seen, w_tiers) in workers.items():
                if (
                    tier in w_tiers and (not burst_only or "high" in w_tiers) and (host_id, worker) not in leased
                    and (not ahead or (host_id, worker) in self.ahead_workers)
                ):
                    claiming += (host_id, worker) in self.claiming
                    free += (host_id, worker) in self.claiming or (now - seen).total_seconds() < TURNAROUND_SECONDS
            # No floor of one, nor the host's last report, which no result updates: a host whose workers all stay
            # away leaves no slot to wait for, and isn't kept. For claims ahead, a host short of memory counts the
            # workers claiming ahead, which are past their wait for memory, rather than a floor of one, which its
            # workers that don't claim ahead could hold.
            if short:
                slots = max(reported, busy, leases[host_id] + claiming if ahead else 1)
            else:
                slots = max(leases[host_id] + free, busy)
            if not slots:
                continue
            # Fuller burst hosts first, so a partly drained one lies beyond the line and empties.
            hosts.append(((all(fresh), rank, -len(fresh) if all(fresh) else 0, host_id), slots))
        if burst_only:
            demand = self.ready_high if high else self.ready_builds
            if ahead:
                demand += self._ahead_ready(tier)
            budget = sum(leases[host_id] for (*_, host_id), _ in hosts) + max(ready, demand)
        else:
            budget = max(self.settings.warm_workers, len(self.lease_hosts) + max(ready, self.ready_builds))
        kept: set[str] = set()
        before = 0
        for (*_, host_id), slots in sorted(hosts):
            if before >= budget:
                break
            kept.add(host_id)
            before += slots
        return kept

    async def _current_ranking(self, key: tuple[str, ...], *, after: float = 0) -> "_Ranking":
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
                return ranking
            read = self.ranking_reads.get(key)
            if read is None or read.done():

                async def rank() -> _Ranking:
                    try:
                        async with self.engine.connect() as conn:
                            ranking = await self._rank(conn, key)
                        self._keep_ranking(key, ranking)
                        return ranking
                    finally:
                        # Clear before completion: awaiting a done stale read never yields to a cleanup callback.
                        if self.ranking_reads.get(key) is asyncio.current_task():
                            del self.ranking_reads[key]

                read = asyncio.get_running_loop().create_task(rank())
                self.ranking_reads[key] = read

                def done(task: asyncio.Task[_Ranking]) -> None:
                    # Observe failures even when every shielded caller was cancelled.
                    if not task.cancelled():
                        task.exception()

                read.add_done_callback(done)
            # Cancellation belongs to the caller; the read still serves other claims.
            ranking = await asyncio.shield(read)
            if ranking.forgotten >= forgotten and ranking.at >= after:
                return ranking

    async def _rank(self, conn: AsyncConnection, key: tuple[str, ...]) -> "_Ranking":
        at = asyncio.get_running_loop().time()
        forgotten = self.rankings_forgotten
        params = {"tiers": list(key), "classes": ["build"], "run_slots": self.settings.run_slots}
        rows = (await conn.execute(CLAIM_CANDIDATES, params)).all()
        heap = [
            RankEntry(
                -row.priority, row.running, row.last_claimed_at is not None, row.last_claimed_at or _NEVER,
                row.created_at, row.batch_id, key.index(row.tier), row.tier, row.max_heap_mb,
            )
            for row in rows
        ]
        heapq.heapify(heap)
        ranking = _Ranking(
            at, forgotten, heap, {(row.batch_id, row.tier) for row in rows}, set(),
            rows[0].running_priority if rows else 0, {(row.batch_id, row.tier): self._theory_key(row.batch_id, row.theory) for row in rows},
            {(row.batch_id, row.tier): (row.critical_depth, row.descendant_count) for row in rows},
        )
        self._cap_priorities(ranking)
        return ranking

    def _keep_ranking(self, key: tuple[str, ...], ranking: "_Ranking") -> None:
        """Share ``ranking`` with later claims, unless a release dropped a ranking while it was read, since its
        snapshot may predate the actions that release made ready."""
        if ranking.forgotten == self.rankings_forgotten:
            self.rankings[key] = ranking

    def _runs_changed(self) -> None:
        """Drop the run claims' cached "no": a run was made ready or a run slot came free."""
        self.no_runs.clear()
        self.runs_changed += 1

    def _forget_rankings(self, batch_id: UUID, tiers: set[str]) -> None:
        """Drop the rankings that would pass over actions of ``tiers`` made ready in ``batch_id``: those that didn't
        have it with a ready action of one of them, or have since found it without one. Rankings being read then,
        may predate those actions. Keep the in-flight read shared; later callers require a post-release read
        after it finishes, and _keep_ranking discards its stale result."""
        keys = {key for key in [*self.rankings, *self.ranking_reads] if tiers.intersection(key)}
        stale = {
            key for key in keys
            if key in self.ranking_reads
            or (ranking := self.rankings.get(key)) is None or not all(
                (batch_id, tier) in ranking.ranked and (batch_id, tier) not in ranking.exhausted
                for tier in tiers if tier in key
            )
        }
        if stale:
            self.rankings_forgotten += 1
            for key in stale:
                self.rankings.pop(key, None)

    def _wake_claim(
        self, tier: str, *, ahead: bool = False, batch_id: UUID | None = None, theory: str | None = None
    ) -> None:
        """Wake the best-ranked compatible claim, with FIFO ties, for an action of ``batch_id`` and ``theory`` made
        ready, if it is for one: of those on hosts below the scale-in line that take ``tier``, the best-ranked that
        hold the most of ``theory`` (see _local_entry), if more than the best-ranked claim's host. A build wake goes
        to no burst host above the line (see _tail_host): the workers below it come back for the build; an ahead wake
        to none above the line for claims ahead, unless the read of claims ahead is outdated. Only normal wakes count newly ready work; changes for capable claims
        are recorded by _ahead_changed."""
        if not ahead:
            self.made_ready += 1
        compatible = [
            w for w in self.claim_waiters
            if tier in w[0] and not w[2].done() and (w[3] or not ahead) and self._quarantine(w[1].host_id) is None
        ]
        kept: set[str] | None = None  # the line with the build made ready, computed once needed
        # An ahead wake for a change since the last read of claims ahead (see _ahead_changed) can't count the actions
        # the change made claimable ahead, so it goes to the best-ranked waiter, whose claim reads them and checks
        # the line for claims ahead before it claims (see claim).
        outdated = ahead and (self.ahead_read is None or self.ahead_read.changes != self.ahead_changes)
        if not outdated and any(self._known_burst(w[1]) for w in compatible):
            kept = self._kept_hosts(1, tier, ahead=ahead)
            compatible = [w for w in compatible if not self._tail_host(w[1], kept)]
        waiter = min(compatible, key=lambda w: w[1], default=None)
        if waiter is not None and theory is not None and self.settings.locality:
            level = self._level(waiter[1].host_id, theory)
            holders = [w for w in compatible if self._level(w[1].host_id, theory) > level]
            if holders and kept is None:
                kept = self._kept_hosts(1, tier, ahead=ahead)
            holders = [w for w in holders if kept is not None and w[1].host_id in kept]
            best = max((self._level(w[1].host_id, theory) for w in holders), default=0)
            local = min((w for w in holders if self._level(w[1].host_id, theory) == best), key=lambda w: w[1], default=None)
            if local is not None:
                waiter = local
                self.locality.wakes += 1
        if waiter is not None:
            waiter[2].set_result((tier, ahead, batch_id, theory))
            self.claim_waiters.remove(waiter)

    def _defers(self, tier: str, rank: ClaimRank, *, ahead_only: bool) -> bool:
        """Whether a claim ranked ``rank`` leaves ``tier`` to the better-ranked unwoken waiters that take it (those
        that may claim ahead if ``ahead_only``), so polling workers don't spread work onto tail hosts: once one waits,
        unless, for builds, fewer wait than there are builds of the tier a claim could take (see _count_ready), as
        they can't take them all and a deferred claim sleeps until its recheck. A burst host above the scale-in line
        (see _tail_host) leaves builds to the hosts below it whether or not their workers wait now: one that just
        reported a result comes back for the next build, and the line takes in this host once there are more builds
        than those hosts' workers can take, or they stay away. Claims ahead defer likewise to the line for them."""
        if self._above_line(rank, tier, ahead=ahead_only):
            return True
        enough = 1 if ahead_only else max(1, self.claimable.get(tier, 0))
        better = 0
        for w_tiers, w_rank, w_woken, w_ahead in self.claim_waiters:
            if (
                tier in w_tiers and not w_woken.done() and w_rank < rank and (w_ahead or not ahead_only)
                and self._quarantine(w_rank.host_id) is None
            ):
                better += 1
                if better >= enough:
                    return True
        return False

    def _known_burst(self, rank: ClaimRank) -> bool:
        """Whether the claim ranked ``rank`` comes from a burst host whose workers the scale-in line counts."""
        return rank.burst and rank.host_id in self.host_workers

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
        """The rank of a claim of ``tiers`` from ``host_id`` as its host's workers are now, a burst host's of rank 0
        as _burst_ranks has it; see _claim_rank."""
        if host_rank == 0 and host_id is not None and tiers[0] != "standard":
            host_rank = self._burst_ranks(self.clock()).get(host_id, 0)
        return _claim_rank(tiers, host_id, host_rank, len(self.host_workers.get(host_id or "", ())))

    def spilled(self, host_id: str) -> bool:
        """Whether burst host ``host_id`` is an On-Demand host claims fill after Spot (rank 2, see _burst_ranks)."""
        return self._burst_ranks(self.clock()).get(host_id) == 2

    def _burst_ranks(self, now: datetime) -> dict[str, int]:
        """The rank each burst host of rank 0 (On-Demand) packs at: the ``on_demand_burst_hosts`` with the most
        workers seen lately (then by id) keep 0, ahead of Spot's 1; the others, On-Demand hosts started for workers
        Spot couldn't launch hosts for, get 2, so claims fill Spot first and they empty and scale in once Spot is
        back. Hosts not quarantined whose workers seen lately all take high work, and with a stored report: one with
        none (its telemetry failed) keeps the rank its claims carry."""
        on_demand: list[tuple[int, str]] = []
        for host_id, workers in self.host_workers.items():
            fresh = [
                "high" in w_tiers for seen, w_tiers in workers.values()
                if (now - seen).total_seconds() < HOST_REPORT_SECONDS
            ]
            report = self.hosts.get(host_id)
            if (
                fresh and all(fresh) and report is not None and report[1].rank == 0
                and self._quarantine(host_id) is None
            ):
                on_demand.append((-len(fresh), host_id))
        return {
            host_id: 0 if i < self.settings.on_demand_burst_hosts else 2
            for i, (_, host_id) in enumerate(sorted(on_demand))
        }

    def _count_ready(self, counts: QueueCounts, leased: Counter[str]) -> None:
        """Note the ready builds of ``counts``: all of them, for the scale-in line, and by tier those a claim could
        take, for the deferral of claims, less the builds this process leased since ``leased`` was its count of them,
        before the counts were read; a lease the read saw already is counted twice, which errs toward deferring."""
        since = self.leased - leased
        self.ready_builds = max(0, counts.ready_standard + counts.ready_high - counts.ready_run - since.total())
        self.ready_high = max(0, counts.ready_high - counts.ready_high_run - since["high"])
        self.claimable = {
            "standard": max(0, counts.claimable_standard - since["standard"]),
            "high": max(0, counts.claimable_high - since["high"]),
        }

    def _leased_build(self, ranking: "_Ranking", tier: str) -> None:
        """Count a build of ``tier`` this process leased from ``ranking`` off the builds of ``tier`` a claim could
        take, so claims stop passing better-ranked waiters (see _defers) once those can take the rest, and off the
        ready builds, which the scale-in line counts beside the leases (see _kept_hosts). Then, while
        ``ranking`` may still have builds not held for a host of a tier a claim waits for, wake the best-ranked claim
        waiting for the tier of the best-ranked of them: it passes the wake on as it leases, where the claims waiting
        would otherwise sleep out their recheck for work another process made ready, or that they deferred to this one
        (a held build waits for its hold's end, which wakes one). The ranking doesn't know whether the batch this build
        came from has another, so the last lease of a batch may wake a claim that finds none. That wake makes no new
        work ready, so made_ready stays."""
        self.leased[tier] += 1
        self.claimable[tier] = max(0, self.claimable.get(tier, 0) - 1)
        self.ready_builds = max(0, self.ready_builds - 1)
        if tier == "high":
            self.ready_high = max(0, self.ready_high - 1)
        waiting = {t for w_tiers, _, w_woken, _ in self.claim_waiters if not w_woken.done() for t in w_tiers}
        if not waiting:
            return
        now = asyncio.get_running_loop().time()
        left = [
            e for e in ranking.heap
            if e.tier in waiting and e.key not in ranking.exhausted
            and self.holds.get(e.key, (0.0, now))[1] <= now
        ]
        if left:
            self.made_ready -= 1  # _wake_claim counts it
            self._wake_claim(min(left).tier)

    def _pass_wake(self, woken: asyncio.Future[Wake]) -> None:
        """Hand the wake of a claim leaving without trying, if it got one, to the next claim it was for."""
        if woken.done() and not woken.cancelled():
            tier, ahead, batch_id, theory = woken.result()
            if not ahead:
                self.made_ready -= 1
            self._wake_claim(tier, ahead=ahead, batch_id=batch_id, theory=theory)

    async def _peers(self, batch_id: UUID, action: sa.Row[Any]) -> list[sa.Row[Any]]:
        """The waiting and ready copies of build ``action`` of ``batch_id``, whose lease just ended, in other
        running batches with its spec, with their batch, tier, state and ahead opt-in; see PEERS. Read once the lease's
        deletion committed, so a batch submitted meanwhile is either found or was never held."""
        if action.action_class != "build":
            return []
        async with self.engine.connect() as conn:
            return list(
                await conn.execute(
                    PEERS,
                    {"batch_id": batch_id, "input_key": action.input_key, "spec_sha256": action.spec_sha256},
                )
            )

    def _wake_peers(self, peers: list[sa.Row[Any]]) -> None:
        """Have claims take the ``peers`` now that the lease holding them back ended: the ready ones as if just made
        ready, the waiting ones ahead of their parents."""
        for peer in peers:
            if peer.state == "ready":
                self._forget_rankings(peer.batch_id, {peer.tier})
                self._wake_claim(peer.tier)
        if any(peer.state == "waiting" and peer.ahead_batch for peer in peers):
            self._ahead_changed()

    async def _finish_peers(self, batch_id: UUID, transactions: asyncio.Semaphore) -> None:
        """Mark done the copies in ``batch_id`` that other batches' workers built and published (see complete),
        those no claim took meanwhile, in one transaction; each keeps its builder's log for the client to show. The
        keys are passed over by claims until it commits."""
        queued = dict(self.peers_done.get(batch_id, {}))
        if not queued:
            return
        done: list[str] = []
        async with transactions, self.engine.begin() as conn:
            if await self._lock_batch(conn, batch_id) == "running":
                done = list(
                    await conn.scalars(
                        FINISH_PEERS,
                        {"batch_id": batch_id, "keys": list(queued), "logs": [log for log, _ in queued.values()]},
                    )
                )
                if done:
                    await conn.execute(REFRESH_CHILDREN, {"batch_id": batch_id, "keys": done})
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
        """Take a worker's report of its host. A report without ``cpu_idle_pct`` keeps the host's last one, and one
        without readings changes nothing, so the host's last readings keep their age. One saying the host is short
        of memory ends the holds of builds waiting for its pending publications (_release_holds), as no build is
        left for it now (_publication_holds_builds)."""
        if report.memory_short is None:
            return
        previous = self.hosts.get(report.id)
        if previous is None and len(self.hosts) >= MAX_HOSTS:
            return
        if previous is not None and report.cpu_idle_pct is None:
            report = replace(report, cpu_idle_pct=previous[1].cpu_idle_pct)
        self.hosts[report.id] = (self.clock(), report)
        self._end_quarantined_publications(report.id)
        if report.memory_short:
            for theory in [t for t, (_, host, _) in self.publications.items() if host == report.id]:
                self._release_holds(theory)

    def report_worker(
        self, host_id: str, worker: str, tiers: list[str], *, idle: bool = False, ahead: bool | None = None
    ) -> None:
        """Note that ``worker``, claiming ``tiers``, runs on reported host ``host_id``, for the autoscaler's count of
        the workers quarantined hosts hold, also before the host sent readings. An ``idle`` worker, claiming or
        waiting to claim, runs no action: the leases still noted for it ended without its result, as when their batch
        was cancelled, and are forgotten. A worker whose claim says whether it may claim ``ahead`` counts on the
        scale-in line for claims ahead only if it may (see _kept_hosts)."""
        if idle:
            for token in [t for t, (h, w, _) in self.lease_hosts.items() if h == host_id and w == worker]:
                del self.lease_hosts[token]
                self.outlined_tokens.pop(token, None)
        if host_id in self.host_workers or len(self.host_workers) < MAX_HOSTS:
            self.host_workers.setdefault(host_id, {})[worker] = (self.clock(), tuple(tiers))
            if ahead:
                self.ahead_workers.add((host_id, worker))
            elif ahead is not None:
                self.ahead_workers.discard((host_id, worker))

    def _lease_host(self, token: UUID, host_id: str, worker: str, tiers: list[str]) -> None:
        self.lease_hosts[token] = (host_id, worker, tiers)
        if len(self.lease_hosts) > MAX_LEASE_HOSTS:
            del self.lease_hosts[next(iter(self.lease_hosts))]

    def _quarantine(self, host_id: str) -> Quarantine | None:
        """Why host ``host_id`` gets no work, or None if it gets its share: its latest report, if fresh, has less
        than DISK_FLOOR free, or its last QUARANTINE_FAILURES results were infrastructure failures. A host short
        on disk gets out by reporting room; one that only fails, by a probe claim that succeeds."""
        entry = self.hosts.get(host_id)
        if entry is not None and (self.clock() - entry[0]).total_seconds() < HOST_REPORT_SECONDS:
            free = entry[1].disk_free
            if free is not None and free < DISK_FLOOR:
                return "disk"
        if self._failing(host_id):
            return "failures"
        return None

    def _failing(self, host_id: str) -> bool:
        count, batch = self.infra_streak.get(host_id, (0, None))
        return count >= QUARANTINE_FAILURES and batch is None

    def _record_result(self, host_id: str, batch_id: UUID, result: Result) -> None:
        """Count ``result`` of batch ``batch_id`` from host ``host_id`` towards its quarantine. Only a result showing
        the host ran the action ends a quarantine for failures, so another failed probe restarts its PROBE_SECONDS;
        a failure that says nothing about the host, as loading ahead given up, leaves the count as it is."""
        failing = self._failing(host_id)
        if result.status != "failed" or result.failure in RAN_FAILURES:
            self.infra_streak.pop(host_id, None)
            self.probe_at.pop(host_id, None)
        elif result.failure in INFRA_FAILURES:
            count, batch = self.infra_streak.get(host_id, (0, batch_id))
            self.infra_streak[host_id] = (count + 1, batch if batch == batch_id else None)
            if self._failing(host_id):
                self.probe_at[host_id] = self.clock()
        elif result.failure in ("ahead-abandoned", "declined"):
            pass
        elif not failing:
            self.infra_streak.pop(host_id, None)
        else:
            self.probe_at[host_id] = self.clock()
        self._end_quarantined_publications(host_id)

    def _quarantined_workers(self) -> tuple[int, int]:
        """The warm and burst workers on quarantined hosts that hold no lease. One running an action stays
        capacity for that action, which the queue counts as running, until it ends."""
        busy = {(host_id, worker) for host_id, worker, _ in self.lease_hosts.values()}
        warm = burst = 0
        for host_id, workers in self.host_workers.items():
            if self._quarantine(host_id) is not None:
                for worker, (_, tiers) in workers.items():
                    if (host_id, worker) not in busy:
                        burst += "high" in tiers
                        warm += "high" not in tiers
        return warm, burst

    def _burst_demand(self, counts: QueueCounts) -> int:
        """``burst_demand`` with the workers of quarantined hosts left out of the capacity: their warm workers
        don't count as warm, and while there is demand beyond the actions waiting ahead, which the burst workers
        holding them meet, burst workers replace theirs."""
        warm, burst = self._quarantined_workers()
        demand = burst_demand(
            counts, max(0, self.settings.warm_workers - warm), self.settings.max_burst_workers, self.settings.run_slots
        )
        ahead = counts.waiting_ahead_standard + counts.waiting_ahead_high
        return min(self.settings.max_burst_workers, demand + burst) if demand > ahead else demand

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

    async def heartbeat(self, token: UUID, arrived: datetime | None = None) -> bool:
        """Extend a live lease; False when it expired or was revoked, so the worker should stop. The worker runs one
        action at a time, so it holds none of its other live leases claimed before the heartbeat ``arrived``: they end
        as ``release_unheld`` ends them. One claimed since may be one it runs, the heartbeat having outlasted the
        worker's wait for it and its result."""
        arrived = arrived or datetime.now(UTC)
        async with self.engine.begin() as conn:
            worker = await conn.scalar(
                sa.text(
                    "UPDATE leases SET expires_at = now() + make_interval(secs => :lease) "
                    "WHERE attempt_token = :token AND expires_at > now() RETURNING worker"
                ),
                {"token": token, "lease": self.settings.lease_seconds},
            )
            unheld = [] if worker is None else list(
                await conn.execute(UNHELD_LEASES, {"worker": worker, "held": token, "before": arrived})
            )
        await self._end_unheld(unheld)
        live = worker is not None
        # A worker running one long action claims nothing meanwhile: its heartbeats keep it counted on its host.
        if live and (lease := self.lease_hosts.get(token)) is not None:
            self.report_worker(*lease)
        return live

    async def outlined(self, token: UUID) -> None:
        """Record that the action of a live lease published its outline. An action claimed ahead stops counting
        against its batch's ``ahead_cap`` then, as does a child claimed ahead whose unfinished parents all published
        theirs, so that its children may be claimed ahead too. Kept in memory, as
        ``lease_hosts`` is: a restart forgets it, and the action counts against the cap again until it ends. A stale
        token records nothing: its heartbeat stops the action."""
        async with self.engine.connect() as conn:
            live = await conn.scalar(
                sa.text("SELECT true FROM leases WHERE attempt_token = :token AND expires_at > now()"),
                {"token": token},
            )
        if not live:
            return
        self.outlined_tokens[token] = None
        if len(self.outlined_tokens) > MAX_LEASE_HOSTS:
            del self.outlined_tokens[next(iter(self.outlined_tokens))]
        self._ahead_changed()

    def _forget_outlined(self, tokens: Iterable[UUID]) -> None:
        """Drop the outline records of the leases with ``tokens``, which a statement ended."""
        for token in tokens:
            self.outlined_tokens.pop(token, None)

    async def complete(self, token: UUID, result: Result) -> bool:
        """Apply a worker's result record; False when its lease is stale, and the record is dropped.

        Raises ResultMismatch when the record is for another action than the lease's.
        """
        # Forgotten only once the result is applied or dropped: a worker retries a completion that failed.
        leased = self.lease_hosts.get(token)
        # A build holds its batch shared, so the builds of a batch finish at once, while a cancel, the deadline or
        # the batch's end waits for them; a failure, which may retry, skip descendants or end the batch, holds it
        # alone. Peak hints are raised once the result committed, outside its locks: many copies of one theory
        # finishing together raise the same hint.
        built = result.status != "failed"
        refunded = False  # an ``input-missing`` result that cost no attempt
        peaks: list[tuple[str, str, str, int, bool]] = []  # and whether each may lower the hint; see _record_peak
        async with self.engine.begin() as conn:
            batch_id = await conn.scalar(
                sa.text("SELECT batch_id FROM leases WHERE attempt_token = :token"), {"token": token}
            )
            if batch_id is None:
                self.lease_hosts.pop(token, None)
                self.outlined_tokens.pop(token, None)
                return False
            if await self._lock_batch(conn, batch_id, shared=built) != "running" or await conn.scalar(
                sa.text("SELECT failure IS NOT NULL FROM batches WHERE id = :id"), {"id": batch_id}
            ):
                # Revoked with its batch (a cancel, a final failure, the deadline): the worker stopped the action, and
                # only the log it left is kept, for the client to show how far it got.
                revoked = (
                    await conn.execute(
                        sa.text("DELETE FROM leases WHERE attempt_token = :token RETURNING input_key"),
                        {"token": token},
                    )
                ).first()
                if revoked is None:
                    self.lease_hosts.pop(token, None)
                    self.outlined_tokens.pop(token, None)
                    return False
                # A record for another action rolls the lease's deletion back, as on a live lease.
                kept = await conn.execute(
                    sa.text(
                        "UPDATE actions SET log_sha256 = COALESCE(:log, log_sha256) "
                        "WHERE batch_id = :batch_id AND input_key = :input_key AND spec_sha256 = :spec"
                    ),
                    {"log": result.log_sha256, "batch_id": batch_id, "input_key": revoked.input_key,
                     "spec": result.spec_sha256},
                )
                if kept.rowcount != 1 or result.input_key not in (None, revoked.input_key):
                    raise ResultMismatch(
                        f"result for {result.input_key} (spec {result.spec_sha256}) does not match the lease's "
                        f"action {revoked.input_key}"
                    )
                self.lease_hosts.pop(token, None)
                self.outlined_tokens.pop(token, None)
                return True
            lease = (
                await conn.execute(
                    sa.text(
                        "DELETE FROM leases WHERE attempt_token = :token AND expires_at > now() RETURNING input_key"
                    ),
                    {"token": token},
                )
            ).first()
            if lease is None:
                self.lease_hosts.pop(token, None)
                self.outlined_tokens.pop(token, None)
                return False
            if built:
                await conn.execute(LOCK_BUILT, {"batch_id": batch_id, "key": lease.input_key})
            action = (
                await conn.execute(
                    sa.text(
                        "SELECT a.input_key, a.spec_sha256, a.theory, a.tier, a.attempts, a.interruptions, a.last_failure, "
                        "a.class AS action_class, a.ahead, a.remaining_deps, b.profile, b.ahead_cap IS NOT NULL AS ahead_batch, "
                        "b.max_heap_mb "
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
            if result.failure != "declined":
                await conn.execute(
                    sa.text(
                        "UPDATE actions SET log_sha256 = CASE WHEN CAST(:failed AS boolean) "
                        "THEN COALESCE(:log, log_sha256) ELSE :log END, last_failure = :failure, failure_detail = :detail, "
                        "timings = CAST(CAST(:timings AS text) AS jsonb), finished_at = now() "
                        "WHERE batch_id = :batch_id AND input_key = :input_key"
                    ),
                    {
                        "failed": result.status == "failed",
                        "log": result.log_sha256,
                        "failure": result.failure,
                        "detail": result.detail,
                        "timings": json.dumps(result.timings) if result.timings is not None else None,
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
                leased is not None and "high" in leased[2] and result.memory_cause in ("kernel-oom", "sigkill-unknown")
            )
            if result.failure == "memory" and action.tier == "standard" and not collateral:
                # The tier it failed on is the hint: future batches place this theory on the high tier.
                peaks.append((package, theory, action.profile, self.settings.standard_tier_mb, False))
                await conn.execute(
                    sa.text("UPDATE actions SET tier = 'high' WHERE batch_id = :batch_id AND input_key = :input_key"),
                    {"batch_id": batch_id, "input_key": action.input_key},
                )
            if built:
                await self._set_state(conn, batch_id, action.input_key, "done")
                if result.peak_rss_mb is not None:
                    peaks.append((package, theory, action.profile, result.peak_rss_mb, self._demotes(action, result)))
                await conn.execute(REFRESH_CHILDREN, {"batch_id": batch_id, "keys": [action.input_key]})
                if action.ahead_batch:
                    refreshed = (
                        await conn.execute(REFRESH_AHEAD_CHILDREN, {"batch_id": batch_id, "key": action.input_key})
                    ).all()
                    unblocked = any(child.remaining_deps == 0 for child in refreshed)
                    if self.settings.ahead_depth != 1:
                        # A child still waiting for a parent may be a generation nearer, so its own children may be
                        # claimed ahead now; and an action claimed ahead that finished before its parents' results
                        # came frees its slot of the cap.
                        unblocked = bool(refreshed) or (action.ahead == "ahead" and action.remaining_deps > 0)
            elif result.failure == "ahead-abandoned" and action.ahead == "ahead":
                # Loading ahead gave up; the action is built once its parents are done, and the try costs no attempt.
                await conn.execute(
                    sa.text(
                        "UPDATE actions SET attempts = attempts - 1, ahead = 'abandoned' "
                        "WHERE batch_id = :batch_id AND input_key = :input_key"
                    ),
                    {"batch_id": batch_id, "input_key": action.input_key},
                )
                await self._retry(conn, batch_id, action.input_key, ahead_batch=action.ahead_batch)
            elif result.failure == "declined":
                # A worker being scaled in gave the claim back unstarted: it costs no attempt and interrupted nothing.
                await conn.execute(
                    sa.text("UPDATE actions SET attempts = attempts - 1 WHERE batch_id = :batch_id AND input_key = :input_key"),
                    {"batch_id": batch_id, "input_key": action.input_key},
                )
                await self._retry(conn, batch_id, action.input_key, ahead_batch=action.ahead_batch)
            elif result.failure == "unavailable" and action.interruptions < self.settings.max_interruptions:
                # The worker couldn't start or finish it, so it doesn't count as an attempt.
                await conn.execute(
                    sa.text(
                        "UPDATE actions SET attempts = attempts - 1, interruptions = interruptions + 1 "
                        "WHERE batch_id = :batch_id AND input_key = :input_key"
                    ),
                    {"batch_id": batch_id, "input_key": action.input_key},
                )
                await self._retry(conn, batch_id, action.input_key, ahead_batch=action.ahead_batch)
            elif action.attempts < self.settings.max_attempts and (
                # ``ahead-abandoned`` from an action not claimed ahead is an error in the worker.
                result.failure in ("publish", "toolchain", "internal", "memory", "unavailable", "ahead-abandoned")
                or (result.failure == "disk" and action.last_failure != "disk")
            ):
                await self._retry(conn, batch_id, action.input_key, ahead_batch=action.ahead_batch)
            elif result.failure == "input-missing":
                self._forget_cache_findings()
                refunded = await self._input_missing(
                    conn, batch_id, action.input_key, action.theory, action.attempts, result,
                    ahead_batch=action.ahead_batch,
                )
            else:
                detail = f": {result.detail}" if result.detail else ""
                await self._fail(
                    conn, batch_id, action.input_key, action.action_class, f"{action.theory}: {result.failure}{detail}"
                )
        if action.action_class == "run":
            self._runs_changed()  # a run slot came free, or the run is ready again
        # As above: a result that cost no attempt interrupted the attempt rather than ending it.
        counted = not (
            refunded
            or result.failure == "declined"
            or (result.failure == "unavailable" and action.interruptions < self.settings.max_interruptions)
            or (result.failure == "ahead-abandoned" and action.ahead == "ahead")
        )
        self._log_memory(
            batch_id, action.input_key, action.theory, action.tier, action.attempts, result, leased, token,
            counted=counted,
        )
        for *peak, lower in peaks:
            await self._record_peak(*peak, lower=lower)
        if built:
            await self._finish_when_done(batch_id)
        self.lease_hosts.pop(token, None)
        self.outlined_tokens.pop(token, None)
        if leased is not None:
            # Seen now, so its host keeps the worker's slot on the scale-in line until it claims again.
            self.report_worker(*leased)
            self._record_result(leased[0], batch_id, result)
            self._learn_locality(
                leased[0], self._theory_key(batch_id, action.theory), result, token,
                build=action.action_class == "build",
            )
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
        leased: tuple[str, str, list[str]] | None,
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
        host_id, worker, tiers = leased if leased is not None else ("-", "-", [])
        report = self.hosts.get(host_id)
        host = report[1] if report is not None else None

        def mb(amount: int | None) -> str:
            return "-" if amount is None else str(amount // (1 << 20))

        others = sum(1 for other, (h, _, _) in self.lease_hosts.items() if h == host_id and other != token)
        memory_logger.info(
            "memory attempt batch=%s theory=%s input_key=%s attempt=%d/%d retry=%s tier=%s worker_tiers=%s cause=%s "
            "max_heap_mb=%s host=%s worker=%s host_age_s=%s mem_available_mb=%s mem_total_mb=%s leases_mb=%s "
            "memory_short=%s other_leases=%d resumed=%s published=%d",
            batch_id, theory, input_key, attempt, self.settings.max_attempts, int(retried), tier,
            ",".join(tiers) or "-", current.cause or "-",
            "-" if current.max_heap_mb is None else current.max_heap_mb, host_id[:8], worker,
            "-" if report is None else round((self.clock() - report[0]).total_seconds()),
            mb(host.mem_available if host else None), mb(host.mem_total if host else None),
            mb(host.leases if host else None), "-" if host is None else int(bool(host.memory_short)),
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
        """Wait until no release asked for is pending or running."""
        while running := [releaser for releaser in self.releasers.values() if not releaser.done()]:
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
                    rows = await conn.execute(RELEASABLE_ALL)
                else:
                    rows = await conn.execute(RELEASABLE_BATCH, {"batch_id": batch_id})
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
            async with transactions, self.engine.begin() as conn:
                if await self._lock_batch(conn, batch_id) != "running":
                    return False
                made_ready = list(
                    await conn.execute(
                        sa.text(
                            "UPDATE actions SET state = 'ready' WHERE batch_id = :batch_id "
                            "AND input_key = ANY(:keys) AND state = 'waiting' AND remaining_deps = 0 "
                            "RETURNING tier, theory, class AS action_class"
                        ),
                        {"batch_id": batch_id, "keys": ready},
                    )
                )
            self._batch_changed(batch_id)
            self._forget_rankings(batch_id, {row.tier for row in made_ready})
            if any(row.action_class == "run" for row in made_ready):
                self._runs_changed()
            for row in made_ready:
                self._wake_claim(row.tier, batch_id=batch_id, theory=self._theory_key(batch_id, row.theory))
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
        (it gave up waiting for a slow coordinator), or it gave up reporting the result. Each action goes back at once
        and, as an ``unavailable`` result does, doesn't count the attempt. A lease claimed since may be one the worker
        runs: it gave up on this claim and claimed again before this ran."""
        async with self.engine.connect() as conn:
            unheld = list(await conn.execute(UNHELD_LEASES, {"worker": worker, "held": held, "before": before}))
        await self._end_unheld(unheld)

    async def _end_unheld(self, unheld: list[sa.Row[Any]]) -> None:
        for token, batch_id in unheld:
            await self._end_lease(token, batch_id, unheld=True)
            self.request_release(batch_id)

    async def _end_lease(
        self, token: UUID, batch_id: UUID, *, unheld: bool = False, given_back: bool = False
    ) -> None:
        """End lease ``token`` of ``batch_id`` without its worker's result: one that expired, or with ``unheld`` a
        live one its worker never got (``release_unheld``), or with ``given_back`` one whose claim response was never
        sent."""
        ahead_freed = False
        async with self.engine.begin() as conn:
            await self._lock_batch(conn, batch_id)
            lease = (
                await conn.execute(
                    sa.text(
                        "DELETE FROM leases WHERE attempt_token = :token AND expires_at > now() "
                        "RETURNING input_key, worker"
                    )
                    if unheld or given_back
                    else sa.text(
                        "DELETE FROM leases WHERE attempt_token = :token AND expires_at <= now() "
                        "RETURNING input_key, worker"
                    ),
                    {"token": token},
                )
            ).first()
            if lease is None:
                return
            self.lease_hosts.pop(token, None)
            self.outlined_tokens.pop(token, None)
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
            if action.state != "running":
                return
            if given_back:
                await conn.execute(
                    sa.text(
                        "UPDATE actions SET attempts = attempts - 1 "
                        "WHERE batch_id = :batch_id AND input_key = :input_key"
                    ),
                    {"batch_id": batch_id, "input_key": lease.input_key},
                )
                await self._retry(conn, batch_id, lease.input_key, ahead_batch=action.ahead_batch)
                ahead_freed = action.ahead_batch
            elif unheld and action.interruptions < self.settings.max_interruptions:
                await conn.execute(
                    sa.text(
                        "UPDATE actions SET attempts = attempts - 1, interruptions = interruptions + 1, "
                        "last_failure = 'unavailable', failure_detail = :detail "
                        "WHERE batch_id = :batch_id AND input_key = :input_key"
                    ),
                    {"batch_id": batch_id, "input_key": lease.input_key,
                     "detail": f"{lease.worker} went on without this lease: its claim's answer or its result was lost"},
                )
                await self._retry(conn, batch_id, lease.input_key, ahead_batch=action.ahead_batch)
                ahead_freed = action.ahead_batch  # the retry revokes what was claimed ahead of it
            elif action.ahead == "ahead" and action.remaining_deps > 0:
                # Lost while waiting ahead (a reclaimed burst host, say): given up as loading ahead is, without
                # the attempt counting.
                await conn.execute(
                    sa.text(
                        "UPDATE actions SET attempts = attempts - 1, ahead = 'abandoned' "
                        "WHERE batch_id = :batch_id AND input_key = :input_key"
                    ),
                    {"batch_id": batch_id, "input_key": lease.input_key},
                )
                await self._retry(conn, batch_id, lease.input_key, ahead_batch=True)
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
                    await self._fail(
                        conn,
                        batch_id,
                        lease.input_key,
                        action.action_class,
                        f"{action.theory}: lease expired {action.attempts} times: {detail}",
                    )
                else:
                    await self._retry(conn, batch_id, lease.input_key, ahead_batch=action.ahead_batch)
                ahead_freed = action.ahead_batch  # the retry revokes what was claimed ahead of it
        # After the commit, so the claims woken see the slots of the cap this freed.
        if action.action_class == "run":
            self._runs_changed()
        if ahead_freed:
            self._ahead_changed()
        self._wake_peers(await self._peers(batch_id, action))
        self._batch_changed(batch_id)

    async def fail_overdue(self) -> None:
        """Fail the batches still running ``batch_deadline_hours`` after their submission: one that can't finish,
        such as a high-tier action with no high-tier worker or a parent check the cache keeps refusing, would
        otherwise run, and be kept from retention, forever."""
        hours = self.settings.batch_deadline_hours
        async with self.engine.connect() as conn:
            overdue = list(
                await conn.scalars(
                    sa.text(
                        "SELECT id FROM batches WHERE state = 'running' "
                        "AND created_at < now() - make_interval(secs => :secs)"
                    ),
                    {"secs": hours * 3600},
                )
            )
        failure = f"deadline: still running after {hours:g} h"
        for batch_id in overdue:
            async with self.engine.begin() as conn:
                if await self._lock_batch(conn, batch_id) != "running":
                    continue
                if (await conn.execute(FINISH_IF_DONE, {"id": batch_id})).rowcount:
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
                        {"id": batch_id, "detail": f"still running after {hours:g} h"},
                    )
                    await self._cancel_unfinished(conn, batch_id)
            self._batch_changed(batch_id)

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

    async def queue(self) -> QueueStatus:
        """Unfinished actions, the burst target including current demand, recent hosts, and the last scale run."""
        leased = self.leased.copy()
        async with self.engine.connect() as conn:
            samples = await self._burst_samples(conn, self.clock())
            counts = await self._counts(conn, COUNT_UNFINISHED)
        self._count_ready(counts, leased)
        now = self.clock()
        self._forget_silent_hosts(now)
        samples.append((now, self._burst_demand(counts)))
        desired = self._held_burst_target(samples, now)
        hosts = [
            HostStatus(
                report,
                round((now - at).total_seconds(), 1),
                self._quarantine(host_id),
                len(self.host_workers.get(host_id, ())),
            )
            for host_id, (at, report) in self.hosts.items()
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
        """Drop the workers that didn't claim, report or heartbeat in the last ``HOST_REPORT_SECONDS``, and the hosts
        with neither a report of readings nor such a worker in that time, making room for new ones, with what the
        quarantine knows of them. A host whose workers can't read it stays known, its readings ageing."""
        self.host_workers = {
            host: fresh
            for host, workers in self.host_workers.items()
            if (fresh := {
                worker: seen for worker, seen in workers.items() if (now - seen[0]).total_seconds() < HOST_REPORT_SECONDS
            })
        }
        self.hosts = {
            host: (at, report)
            for host, (at, report) in self.hosts.items()
            if (now - at).total_seconds() < HOST_REPORT_SECONDS or host in self.host_workers
        }
        self.ahead_workers = {(h, w) for h, w in self.ahead_workers if w in self.host_workers.get(h, ())}
        known = self.hosts.keys() | self.host_workers.keys()
        # A host's theories and contexts outlast a quiet spell of its workers, as when they are replaced on the same
        # host, for HOST_KEYS_SECONDS; meanwhile it isn't below the scale-in line, so no work is left for it.
        for host in self.host_workers:
            self.keys_seen[host] = now
        if gone := [
            host for host in self.host_keys
            if (now - self.keys_seen.setdefault(host, now)).total_seconds() >= HOST_KEYS_SECONDS
        ]:
            # Counted for the drain handoff's case: contexts that leave with their host while no host below the
            # scale-in line holds them.
            kept = set().union(*(self.host_keys.get(host, {}).keys() for host in self._kept_hosts()))
            for host in gone:
                keys = self.host_keys.pop(host)
                self.locality.hosts_left += 1
                self.locality.keys_left += len(keys)
                self.locality.keys_lost += sum(key not in kept for key in keys)
        self.keys_seen = {host: at for host, at in self.keys_seen.items() if host in self.host_keys}
        self.infra_streak = {host: n for host, n in self.infra_streak.items() if host in known}
        self.probe_at = {host: at for host, at in self.probe_at.items() if host in known}
        self.last_missed = {host: at for host, at in self.last_missed.items() if host in self.host_keys}
        for theory in [t for t, (_, host, _) in self.publications.items() if host not in self.host_workers]:
            self._end_publication(theory, "lost")

    async def _counts(self, conn: AsyncConnection, statement: sa.TextClause) -> QueueCounts:
        """The actions ``statement`` counts, by state and tier; see COUNT_UNFINISHED."""
        count: defaultdict[tuple[str, str], int] = defaultdict(int)
        runs: defaultdict[str, int] = defaultdict(int)
        high_run = 0
        ready_high_run = 0
        priorities: defaultdict[str, int] = defaultdict(int)
        for state, tier, action_class, prioritized, n in await conn.execute(
            statement, {"outlined": list(self.outlined_tokens)}
        ):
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
            leased = self.leased.copy()
            async with self.engine.connect() as conn:
                counts = await self._counts(conn, COUNT_ACTIVE)
            self._count_ready(counts, leased)
            now = self.clock()
            self._forget_silent_hosts(now)
            demand = self._burst_demand(counts)
            async with self.engine.begin() as conn:
                await conn.execute(
                    sa.text("DELETE FROM burst_demand WHERE at < CAST(:now AS timestamptz) - make_interval(secs => :hold)"),
                    # The cache pool reads these samples too, over its own hold.
                    {"now": now, "hold": max(self._burst_demand_history_s, self.settings.cache_scale_down_hold_s)},
                )
                await conn.execute(
                    sa.text("INSERT INTO burst_demand (at, workers) VALUES (:now, :workers)"),
                    {"now": now, "workers": demand},
                )
                samples = await self._burst_samples(conn, now)
            desired = self._held_burst_target(samples, now)
            last = self.scaler
            if self.settings.scale_cmd is None or (last is not None and last.error is None and last.workers == desired):
                return
            try:
                await self._scale(self.settings.scale_cmd, desired)
            except (OSError, ScaleCommandError) as error:
                logger.warning("scaling to %d burst workers failed: %s", desired, error)
                self.scaler = ScaleRun(desired, now, str(error))
                return
            self.scaler = ScaleRun(desired, now, None)

    @property
    def _burst_demand_history_s(self) -> float:
        return _burst_demand_window(self.settings.scale_down_hold_s, self.settings.scale_up_hold_s)

    async def _burst_samples(self, conn: AsyncConnection, now: datetime) -> list[tuple[datetime, int]]:
        rows = await conn.execute(BURST_DEMAND, {"now": now, "hold": self._burst_demand_history_s})
        return [(at, workers) for at, workers in rows]

    def _held_burst_target(self, samples: list[tuple[datetime, int]], now: datetime) -> int:
        """The held target, which may rise at once to the free workers or the slots of the burst hosts live at the
        time: only demand beyond both, which needs new hosts, waits for the scale-up hold. The slots are recorded at
        each check, so the replay admits each sample with those of its time; it has none from before a restart."""
        while self.live_slots and self.live_slots[-1][0] >= now:
            self.live_slots.pop()
        self.live_slots.append((now, self._live_burst_slots(now)))
        since = now - timedelta(seconds=self._burst_demand_history_s)
        while self.live_slots[0][0] < since:
            self.live_slots.popleft()
        return held_target(
            samples,
            now,
            down_hold_s=self.settings.scale_down_hold_s,
            up_hold_s=self.settings.scale_up_hold_s,
            free_workers=self.settings.scale_up_free_workers,
            cap=self.settings.max_burst_workers,
            live_slots=self.live_slots,
        )

    def _live_burst_slots(self, now: datetime) -> int:
        """The burst worker slots of the live burst hosts: those not quarantined with a burst worker seen in the last
        ``HOST_REPORT_SECONDS``. Each counts the most burst workers it ran at once while live, so one a dip partly
        drained still counts its full slots for a new wave. Running means holding a lease or claiming: a stopped
        worker stays seen for a while and its replacement comes under a new name, so the workers seen would count
        both."""
        running = {(host, worker) for host, worker, _ in self.lease_hosts.values()} | self.claiming.keys()
        peaks: dict[str, int] = {}
        for host_id, workers in self.host_workers.items():
            burst = [
                worker for worker, (seen, tiers) in workers.items()
                if "high" in tiers and (now - seen).total_seconds() < HOST_REPORT_SECONDS
            ]
            if burst and self._quarantine(host_id) is None:
                peaks[host_id] = max(
                    self.burst_host_peaks.get(host_id, 0), sum((host_id, worker) in running for worker in burst)
                )
        self.burst_host_peaks = peaks
        return sum(peaks.values())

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

    async def cache_members(self) -> list[str]:
        """The cache nodes for clients: the permanent ones, then the serving slots'.

        The slots read are reused for ``cache_members_ttl_seconds``, and concurrent calls wait for one read. While
        the database can't answer, the slots last read are kept, so the endpoint answers rather than failing.
        """
        permanent = [node_identity(url) for url in cache_nodes(self.settings.cache_url)]
        if self.cache_pool is None:
            return permanent
        loop = asyncio.get_running_loop()
        async with self.serving_lock:
            if self.serving is None or loop.time() - self.serving[0] >= self.settings.cache_members_ttl_seconds:
                try:
                    serving = await self.cache_pool.ready_urls()
                except DATABASE_UNAVAILABLE as error:
                    logger.warning("reading the serving cache slots failed; keeping the last read: %s", error)
                    serving = [] if self.serving is None else self.serving[1]
                # Stamped when the read ends, failed or not, so the callers that waited for it don't each wait out
                # the pool in turn.
                self.serving = (loop.time(), serving)
        return list(dict.fromkeys(permanent + self.serving[1]))

    async def cache_read_nodes(self, digest: str) -> list[str]:
        """Refresh ready slots at most once per thirty seconds, retaining the permanent fallback."""
        if self.cache_pool is None:
            return ranked_nodes(self.cache_nodes, digest)
        now = asyncio.get_running_loop().time()
        if now - self.membership.attempted >= REFRESH_SECONDS:
            async with self.membership_lock:
                if now - self.membership.attempted >= REFRESH_SECONDS:
                    self.membership.attempted = now
                    try:
                        members = self.cache_nodes + await self.cache_pool.ready_urls()
                        text = "holbuild-cache-members-v1\n" + "\n".join(node_identity(url) for url in members)
                        self.membership.update(text, now)
                    except sa.exc.SQLAlchemyError:
                        logger.warning("cache membership query failed; retaining the permanent fallback")
        return ranked_nodes(self.membership.current(now), digest)

    async def _check_cache(self, ac_key: str, limit: asyncio.Semaphore) -> bool | None:
        forgotten = self.cache_forgotten
        missing = False
        failed = False
        failure: httpx.Response | None = None
        # Every node is asked before a miss: a worker writes to the node nearest to it, and until that node has
        # written the entry through to the shared store, no other node holds it.  The entry is a done parent's, so
        # a node that failed may be the one holding it: only 404s from every node it asked say it's gone.
        for node in await self.cache_read_nodes(ac_key):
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
        async with self.engine.begin() as conn:
            batch = (
                await conn.execute(
                    sa.text("SELECT state, ahead_cap FROM batches WHERE id = :id FOR UPDATE"), {"id": batch_id}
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
                await self._fail_batch(
                    conn,
                    batch_id,
                    parent,
                    f"resubmit: {action.theory} ({first}) is not in the cache after it built"
                    f"{await self._also_missing(conn, batch_id, first)}",
                )
        self._batch_changed(batch_id)
        return requeued

    async def _input_missing(
        self, conn: AsyncConnection, batch_id: UUID, input_key: str, theory: str, attempts: int, result: Result,
        *, ahead_batch: bool,
    ) -> bool:
        """Handle ``input-missing``: re-queue a missing theory the batch builds, and retry on anything else, since a
        restore that fails on a network error reports its input missing too; once the action used up its
        attempts, fail the batch for resubmission.

        The missing theory may be a transitive dependency, which the batch has no edge for; the edge added here
        holds the action back until that theory is rebuilt and the cache holds it again. One the batch is still to
        build costs the action no attempt, and holds it back from claims ahead too. Return whether it cost none.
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
                await self._finish_if_done(conn, batch_id)
                return False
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
                return True
        if attempts >= self.settings.max_attempts:
            # What it found missing before is superseded by this last report.
            self.missing_inputs.get(batch_id, {}).pop(input_key, None)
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
            await self._fail_batch(
                conn, batch_id, input_key, f"resubmit: {theory} is still missing {what} after {attempts} attempts{also}"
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
        return False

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
        remembered = self.missing_inputs.pop(batch_id, {})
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
        await conn.execute(
            sa.text(
                "INSERT INTO edges (batch_id, input_key, parent_key) VALUES (:batch_id, :child, :parent) "
                "ON CONFLICT DO NOTHING"
            ),
            {"batch_id": batch_id, "child": child, "parent": parent},
        )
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
                "UPDATE actions SET state = 'waiting' WHERE batch_id = :batch_id AND input_key = :input_key "
                "AND state = 'done'"
            ),
            {"batch_id": batch_id, "input_key": input_key},
        )
        if ahead_batch and requeued.rowcount:
            self._forget_outlined(await conn.scalars(REVOKE_AHEAD, {"batch_id": batch_id, "keys": [input_key]}))
        await conn.execute(REFRESH_KEYS, {"batch_id": batch_id, "keys": [input_key]})
        await conn.execute(REFRESH_CHILDREN, {"batch_id": batch_id, "keys": [input_key]})

    async def _retry(self, conn: AsyncConnection, batch_id: UUID, input_key: str, *, ahead_batch: bool) -> None:
        """Send a failed or expired action back to waiting, so ``release`` checks its parents' keys again, or
        trusts what it found within ``IN_CACHE_TRUST_SECONDS``.

        A parent may have been re-queued while the action ran; going straight to ready would skip that check.
        """
        await self._back_to_waiting(conn, batch_id, input_key, ahead_batch=ahead_batch)
        await conn.execute(REFRESH_KEYS, {"batch_id": batch_id, "keys": [input_key]})

    async def _back_to_waiting(self, conn: AsyncConnection, batch_id: UUID, input_key: str, *, ahead_batch: bool) -> None:
        """Set a running action of ``batch_id`` waiting. In a batch that loads ahead, a claim ahead of it no longer
        waits for a running parent, so it is revoked (REVOKE_AHEAD), and the action, if it was claimed
        ahead itself, is no longer one ahead (an abandoned one stays abandoned)."""
        if ahead_batch:
            self._forget_outlined(await conn.scalars(REVOKE_AHEAD, {"batch_id": batch_id, "keys": [input_key]}))
            await conn.execute(
                sa.text(
                    "UPDATE actions SET ahead = 'no' "
                    "WHERE batch_id = :batch_id AND input_key = :input_key AND ahead = 'ahead'"
                ),
                {"batch_id": batch_id, "input_key": input_key},
            )
        await self._set_state(conn, batch_id, input_key, "waiting")

    async def _lock_batch(self, conn: AsyncConnection, batch_id: UUID, *, shared: bool = False) -> str | None:
        """The batch's state, its row locked to the end of the transaction; ``shared`` lets other shared holders in,
        and only them."""
        statement = (
            sa.text("SELECT state FROM batches WHERE id = :id FOR SHARE")
            if shared
            else sa.text("SELECT state FROM batches WHERE id = :id FOR UPDATE")
        )
        return await conn.scalar(statement, {"id": batch_id})

    async def _set_state(self, conn: AsyncConnection, batch_id: UUID, input_key: str, state: str) -> None:
        await conn.execute(
            sa.text("UPDATE actions SET state = :state WHERE batch_id = :batch_id AND input_key = :input_key"),
            {"state": state, "batch_id": batch_id, "input_key": input_key},
        )

    async def _finish_if_done(self, conn: AsyncConnection, batch_id: UUID) -> None:
        await conn.execute(FINISH_IF_DONE, {"id": batch_id})

    async def _finish_when_done(self, batch_id: UUID) -> None:
        """End ``batch_id`` once a build's result committed, if nothing is left unfinished. The builds of a batch
        finish at once, each holding the batch shared and seeing the others unfinished, so the batch is ended after
        their commits, under its lock alone: the last to commit sees every other done."""
        async with self.engine.connect() as conn:
            if await conn.scalar(FIRST_UNFINISHED, {"id": batch_id}) is not None:
                return
        async with self.engine.begin() as conn:
            if await self._lock_batch(conn, batch_id) == "running":
                await self._finish_if_done(conn, batch_id)
        self._batch_changed(batch_id)

    async def finish_done(self) -> None:
        """End the running batches with nothing left unfinished: those whose last build's result committed before
        the coordinator stopped and ended it (see _finish_when_done)."""
        async with self.engine.connect() as conn:
            finished = list(await conn.scalars(FINISHED_RUNNING))
        for batch_id in finished:
            async with self.engine.begin() as conn:
                if await self._lock_batch(conn, batch_id) == "running":
                    await self._finish_if_done(conn, batch_id)
            self._batch_changed(batch_id)

    async def _fail(
        self, conn: AsyncConnection, batch_id: UUID, input_key: str, action_class: str, failure: str
    ) -> None:
        """Fail this action, skipping its descendants while independent work finishes."""
        await self._set_state(conn, batch_id, input_key, "failed")
        if action_class == "build":
            fail_fast = await conn.scalar(sa.text("SELECT fail_fast FROM batches WHERE id = :id"), {"id": batch_id})
            if fail_fast:
                await self._fail_batch(conn, batch_id, input_key, failure)
                return
            await self._skip(conn, batch_id, input_key, f"skipped because of {failure} ({input_key})")
        await self._finish_if_done(conn, batch_id)

    async def _skip(self, conn: AsyncConnection, batch_id: UUID, input_key: str, reason: str) -> None:
        """Skip a blocked action and its descendants, revoking any leases left by a requeued parent."""
        self._forget_outlined(
            await conn.scalars(SKIP_DESCENDANTS, {"id": batch_id, "key": input_key, "reason": reason})
        )

    async def _fail_batch(self, conn: AsyncConnection, batch_id: UUID, input_key: str, failure: str) -> None:
        """Fail ``input_key`` finally and with it the batch; its other unfinished actions are cancelled."""
        await self._set_state(conn, batch_id, input_key, "failed")
        await self._end_batch(conn, batch_id, "failed", failure)

    async def _end_batch(self, conn: AsyncConnection, batch_id: UUID, state: str, failure: str | None) -> None:
        """Give a running batch its final state; its unfinished actions are cancelled and their leases revoked."""
        self.missing_inputs.pop(batch_id, None)
        await conn.execute(
            sa.text("UPDATE batches SET state = :state, failure = :failure WHERE id = :id"),
            {"id": batch_id, "state": state, "failure": failure},
        )
        await self._cancel_unfinished(conn, batch_id)

    async def _cancel_unfinished(self, conn: AsyncConnection, batch_id: UUID) -> None:
        """Cancel the batch's unfinished actions and revoke their leases: expired, they free the key for another
        batch and stop the heartbeats, and ``complete`` takes only the log of the action stopped."""
        await conn.execute(
            sa.text(
                "UPDATE actions SET state = 'cancelled' "
                "WHERE batch_id = :id AND state IN ('waiting', 'ready', 'running')"
            ),
            {"id": batch_id},
        )
        await conn.execute(
            sa.text("UPDATE leases SET expires_at = now() WHERE batch_id = :id AND expires_at > now()"),
            {"id": batch_id},
        )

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
                await conn.execute(LOWER_PEAK, hint | {"standard_tier_mb": self.settings.standard_tier_mb})
            ).rowcount:
                return
            if await conn.scalar(PEAK_COVERED, hint):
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
