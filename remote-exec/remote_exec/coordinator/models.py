"""The coordinator's settings and data records."""

import heapq
import os
from collections.abc import Awaitable, Callable
from dataclasses import dataclass, field
from datetime import datetime
from typing import TYPE_CHECKING, Annotated, Literal, NamedTuple
from uuid import UUID

from pydantic import Field, Json, SecretStr, TypeAdapter, field_validator
from pydantic_settings import BaseSettings, SettingsConfigDict

if TYPE_CHECKING:
    from .check_wait import WaitTrace

from .records import ClaimReading, Grant, MemoryRetry

from remote_exec.cache import cache_nodes
from remote_exec.call_work import ClaimTrace
from remote_exec.formats import AheadParent, MAX_HOST_RANK, InlineBlob, ProofSource, ScanLog, TheoryOutputs, WorkerKind


INFRA_FAILURES = frozenset({"internal", "disk", "toolchain", "publish", "unavailable"})
RAN_FAILURES = frozenset({"proof", "timeout", "tactic-timeout", "memory"})


@dataclass(frozen=True)
class MissingInputResolution:
    state: Literal["waiting", "cancelled", "failed"]
    refunded: bool = False
    resubmit: str | None = None
MAX_LEASE_HOSTS = 10_000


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
    withhold_memory_retries: bool = True
    # Refunded "unavailable" results per action (a worker drained or its cache was out); past this they count as
    # attempts, so an action that never fits a drain window can't loop forever.
    max_interruptions: int = 5
    # A theory whose peak hint reaches this goes to the high-memory tier; set it to what a standard worker holds.
    standard_tier_mb: int = 16000
    retention_hours: int = 168
    # A batch still running this long after its submission fails, so nothing keeps it, or workers for it, alive.
    batch_deadline_hours: float = 12.0
    enforce_batch_deadlines: bool = False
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
    checks_above_base_per_32: int = Field(default=3, ge=0)
    checks_above_base_min: int = Field(default=0, ge=0)
    warm_workers: int = 0
    # Burst hosts of rank 0 (On-Demand) that keep it; the others, which took workers Spot (rank 1) couldn't launch
    # hosts for, rank 2, behind Spot, so they empty once Spot is back. See Coordinator._burst_ranks.
    on_demand_burst_hosts: int = Field(default=1, ge=0)
    max_burst_workers: int = 0
    scale_down_hold_s: float = 900.0
    scale_up_hold_s: float = Field(default=0.0, ge=0, allow_inf_nan=False)
    scale_up_free_workers: int = Field(default=0, ge=0)
    scale_cmd: str | None = None  # run as `<scale_cmd> <desired burst workers>` when that number changes

    @field_validator("cache_url")
    @classmethod
    def normalize_cache_url(cls, value: str) -> str:
        return ",".join(cache_nodes(value))

    @property
    def ahead_depth_limit(self) -> int | None:
        """``ahead_depth`` as the statements' :depth, None for no limit."""
        return self.ahead_depth or None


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
    last_host: bool = False  # the claiming host ran the theory's latest action that saved checkpoints (level 3)
    checkout: str | None = None  # the checkout its batch named, if any; see LocalityIndex.theory_key
    inline: tuple[InlineBlob, ...] = ()  # the files its batch carried inline; see Coordinator.submit
    trace: ClaimTrace | None = None


@dataclass(frozen=True)
class ActionStatus:
    input_key: str
    spec_sha256: str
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
    timings: Json[dict[str, int]] | None  # stored as JSON text in action queries
    log_inline: str | None  # the last result's log, as hex, when it carried it; see formats.Result.log_inline
    previous_execution_log_sha256: str | None = None
    previous_execution_log_missing: bool = False
    # A ready build held back behind another batch's live lease of its key and spec (single-flight): that batch, and
    # when it claimed the key.
    held_by: UUID | None = None
    held_since: datetime | None = None
    deps_heap: str | None = None  # what the last result's HOL run started from; see formats.Result.deps_heap
    heap_key: str | None = None
    outputs: Json[TheoryOutputs] | None = None
    memory_retry: Json[MemoryRetry] | None = None


@dataclass(frozen=True, kw_only=True)
class MarkedActionStatus(ActionStatus):
    proof_attempt: str
    proof_lease: UUID | None = None
    proof_source: Json[ProofSource] | None = None
    toolchain_exact: str | None = None


@dataclass(frozen=True)
class ProofSourceReceipt:
    lease: UUID
    source: ProofSource
    toolchain_exact: str | None


PEER_PROOF_RECEIPT = TypeAdapter(ProofSourceReceipt | None)


@dataclass(frozen=True)
class PeerResult:
    log_sha256: str | None
    proof_attempt: str | None
    heap_key: str | None
    ahead_batch: bool
    outputs: TheoryOutputs | None = None
    proof_receipt: ProofSourceReceipt | None = None
    cached: bool = field(kw_only=True)


@dataclass(frozen=True, kw_only=True)
class ScannedActionStatus(ActionStatus):
    scan_log: Json[ScanLog]


@dataclass(frozen=True, kw_only=True)
class ScannedMarkedActionStatus(MarkedActionStatus):
    scan_log: Json[ScanLog]


ACTION_STATUS = TypeAdapter(MarkedActionStatus | ActionStatus)
SCANNED_ACTION_STATUS = TypeAdapter(ScannedMarkedActionStatus | ScannedActionStatus)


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
    ready_calls: int = 0
    held_checks_standard: int = 0
    held_checks_high: int = 0


# What a host report's counts and sizes may be: JSON's exact integers.
Amount = Annotated[int, Field(ge=0, le=2**53)]


@dataclass(frozen=True)
class HostReport:
    """A claim or heartbeat host report (see worker/telemetry.py): recent idle CPU share,
    memory in bytes as holbuild's ``--cooperate-dir`` admission sees it, and whether that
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
    preparation_charge: Amount = 0


# Seconds of a worker's time in one phase since its last report. No upper bound: a worker that couldn't report
# for long sends it all at once, and a refused report would refuse the claim it comes with.
PhaseSeconds = Annotated[float, Field(ge=0, allow_inf_nan=False)]


@dataclass(frozen=True)
class PhaseReport:
    """Where a worker's time went since its last report (``Phases`` in worker/telemetry.py), in seconds: waiting for memory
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
    check_workers: list["CheckWorkerStatus"] = field(default_factory=list)


@dataclass(frozen=True)
class CheckWorkerStatus:
    worker: str
    draining: bool
    kind: WorkerKind = "check"


@dataclass(frozen=True)
class ScaleRun:
    """A run of the scale command: the burst worker target it got, when, and why it failed (None if it didn't)."""

    workers: int
    at: datetime
    error: str | None


@dataclass
class LocalityCounts:
    """Locality swaps, non-canonical wakes, and outcomes of build claims from known hosts, even with locality off.

    On host expiry, keys_left counts keys removed, and keys_lost counts those absent from all kept hosts.
    A completed hold is counted once when the build is leased, with time measured from its first hold.
    """

    claims: int = 0
    wakes: int = 0
    hosts_left: int = 0
    keys_left: int = 0
    keys_lost: int = 0
    # A warm claim counts once at its highest level, theory before dependencies. A cold claim is missed_held if
    # a kept, memory-ready host held either, and unheld otherwise.
    hit_theory: int = 0
    hit_deps: int = 0
    missed_held: int = 0
    unheld: int = 0
    held_waits: int = 0
    held_ms_total: int = 0
    # No last saver, or one without the theory key, counts as unknown. Misses distinguish tier eligibility
    # and hold expiry. last_not_waiting counts misses on a kept saver with no claim in progress for the tier.
    # Reclaim time runs from the saver's first missed hold's end to its next claim.
    last_hit: int = 0
    last_unknown: int = 0
    last_above_line: int = 0
    last_hold_expired: int = 0
    last_unheld: int = 0
    last_not_waiting: int = 0
    last_reclaims: int = 0
    last_reclaim_ms_total: int = 0
    # A pending upload ends on a worker receipt, replacement, host loss, quarantine or deadline.
    # pending_hit counts claims by a live uploader. pending_held counts leased builds once, with time from the first hold.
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


@dataclass(frozen=True)
class Priority:
    """Where an action stands in its batch's DAG; claims take the deepest, then the widest, first."""

    critical_depth: int  # edges on the longest path from the action to one nothing in the batch depends on
    descendant_count: int  # actions of the batch that depend on it, directly or transitively


@dataclass
class AheadRead:
    """AHEAD_CANDIDATES read from ``at``, as (batch, input key, tier, priority, (critical depth, descendants), whether
    its unfinished parents all published their outline, spec), best first, which the claims ahead share, less those
    they claimed and those of a batch since found at its cap that would wait, and the batches and tiers found since
    with nothing left to claim ahead; with Coordinator.ahead_changes when it began."""

    at: float
    changes: int
    candidates: list[tuple[UUID, str, str, int, tuple[int, int], bool, str]]
    exhausted: set[tuple[UUID, str]]


@dataclass
class Outranking:
    """The claims ahead a claim that may take them puts before a ready build (see Coordinator._outranked_by_ahead):
    ``best``, the highest priority of a candidate of each tier of ``ahead_tiers``, and ``deepest``, the place of
    each batch and tier's deepest candidate in claim order, from ``read``; ``kept``, whether the claim's host is still
    below the scale-in line for claims ahead of a tier (see Coordinator._claim_ahead_in)."""

    ahead_tiers: list[str]
    read: AheadRead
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


class BuildCharge(NamedTuple):
    entry: RankEntry
    theory: str | None
    sibling_restore: tuple[RankEntry, RankEntry] | None


@dataclass(frozen=True)
class BuildSpec:
    input_key: str
    spec_sha256: str


@dataclass
class Ranking:
    """The shared build-candidate heap and its snapshot metadata."""

    at: float
    forgotten: int  # Coordinator.rankings_forgotten when it was read
    heap: list[RankEntry]
    ranked: set[tuple[UUID, str]]  # the batches and tiers it ranked
    exhausted: set[tuple[UUID, str]]
    running_priority: int  # running builds of batches of a positive priority, and the claims of them since the read
    # The first ready build's metadata is unknown once a claim takes its place.
    theories: dict[tuple[UUID, str], str]
    depths: dict[tuple[UUID, str], tuple[int, int]]
    capped: bool = False
    checks: dict[tuple[UUID, str], "ReadyCheck"] = field(default_factory=dict)

    head_specs: dict[tuple[UUID, str], BuildSpec] = field(default_factory=dict)
    grants_seen: int = 0

    def forget_granted_heads(self, grants: dict[BuildSpec, int], sequence: int) -> None:
        if self.grants_seen == sequence:
            return
        granted_keys = [
            key for key, spec in self.head_specs.items() if grants.get(spec, 0) > self.grants_seen
        ]
        for key in granted_keys:
            del self.head_specs[key]
            self.theories.pop(key, None)
            self.depths.pop(key, None)
            self.forget_check(key)
        self.grants_seen = sequence

    def forget_check(self, key: tuple[UUID, str]) -> None:
        if self.checks.pop(key, None) is not None:
            self.exhausted.add(key)

    def replace_entry(self, entry: RankEntry, by: RankEntry) -> None:
        if self.capped:
            by = by._replace(neg_priority=0)
        # Match without priority, which a concurrent claim may have capped.
        for i, current in enumerate(self.heap):
            if current[1:] == entry[1:]:
                self.heap[i] = by
                heapq.heapify(self.heap)
                return

    def cap_priorities(self, priority_cap: int) -> None:
        if self.capped or self.running_priority < priority_cap:
            return
        self.capped = True
        self.heap[:] = [entry._replace(neg_priority=0) for entry in self.heap]
        heapq.heapify(self.heap)

    def charge_build(
        self, entry: RankEntry, key: tuple[UUID, str], now: datetime, priority_cap: int,
    ) -> BuildCharge:
        heapq.heappush(self.heap, entry._replace(running=entry.running + 1, claimed=True, last_claimed=now))
        # Both tiers of one batch share its running count for fair ranking.
        sibling = next(
            (e for e in self.heap if e.batch_id == entry.batch_id and e.tier != entry.tier and e.key not in self.exhausted),
            None,
        )
        sibling_restore = None
        if sibling is not None:
            counted = sibling._replace(running=sibling.running + 1, claimed=True, last_claimed=now)
            self.replace_entry(sibling, counted)
            sibling_restore = (counted, sibling)
        theory = self.theories.pop(key, None)
        self.depths.pop(key, None)
        if entry.neg_priority != 0:
            self.running_priority += 1
            self.cap_priorities(priority_cap)
        return BuildCharge(entry, theory, sibling_restore)

    def restore_build_theory(self, key: tuple[UUID, str], theory: str | None) -> None:
        if theory is not None and key in self.head_specs:
            self.theories.setdefault(key, theory)

    def uncharge_build(self, charge: BuildCharge) -> None:
        # A miss releases the priority slot. The ranking's cap lasts until its next read.
        if charge.entry.neg_priority != 0:
            self.running_priority -= 1
        if charge.sibling_restore is not None:
            self.replace_entry(*charge.sibling_restore)


@dataclass(frozen=True)
class Claimed:
    """The action a claim locked, and its batch's heap limit."""

    batch_id: UUID
    input_key: str
    spec_sha256: str
    theory: str
    max_heap_mb: int | None
    # The hold the claim took for the build, by its (batch, tier), put back if its lease fails.
    hold: "tuple[tuple[UUID, str], Hold] | None" = None
    tier: str = ""  # a build's, claimed from a shared ranking
    checkout: str | None = field(kw_only=True)
    claimable_at: datetime | None = field(default=None, kw_only=True)
    check: "ReadyCheck | None" = field(default=None, kw_only=True)
    contention: "Contention | None" = None  # logged once its lease commits; see Coordinator._contention


@dataclass(frozen=True)
class ReadyCheck:
    batch_id: UUID
    tier: str
    input_key: str
    theory: str
    at: datetime | None
    last_claimed_at: datetime | None = None

    @property
    def key(self) -> tuple[UUID, str]:
        return self.batch_id, self.input_key

    @property
    def head(self) -> tuple[UUID, str]:
        return self.batch_id, self.tier


# The batch, tier and theory of a build a claim was woken for.
Hint = tuple[UUID, str, str]


class Publication(NamedTuple):
    key: str
    token: UUID
    host: str
    deadline: float
    deadline_at: datetime
    kind: WorkerKind


class Hold(NamedTuple):
    start: float
    until: float
    theory: str
    publication: Publication | None = None


# Each outcome increments LocalityCounts.pending_<end>.
PublicationEnd = Literal["finished", "failed", "replaced", "lost", "quarantined", "expired"]


@dataclass
class ClaimObservation:
    reading: ClaimReading
    token: UUID | None = None
    held_check: bool = False
    check_grant: tuple[Grant, datetime, "WaitTrace | None"] | None = None
    last_claimed_at: datetime | None = None


@dataclass(frozen=True)
class ClaimCtx:
    worker: str
    host_id: str | None = None
    hint: Hint | None = None
    hint_only: frozenset[str] = frozenset()
    held_tiers: frozenset[str] = frozenset()
    worker_tiers: list[str] | None = None
    disconnected: Callable[[], Awaitable[bool]] | None = None
    observation: ClaimObservation | None = None
    kind: WorkerKind = "ordinary"
    failure_probe: bool = False


class Competitor(NamedTuple):
    """The best candidate of another batch a build claim left in its ranking (see Coordinator._competitor): its
    entry, and the theory and critical depth of its batch's first ready build when the claim chose."""

    entry: RankEntry
    theory: str
    depth: int


@dataclass(frozen=True)
class Contention:
    """Claim-time snapshot. Waiting-ahead counts are read after the lease commits."""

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
