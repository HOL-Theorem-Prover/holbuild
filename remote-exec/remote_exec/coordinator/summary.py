"""Counts derived from persisted checks and the two admission observations."""

from collections import defaultdict, deque
from dataclasses import dataclass, field
from datetime import datetime
from statistics import median, quantiles
from uuid import UUID

import sqlalchemy as sa
from pydantic import BaseModel
from sqlalchemy.ext.asyncio import AsyncConnection
from sqlalchemy.sql.selectable import FromClause

from remote_exec.memory_shadow import MEMORY_WINDOW, MemoryDecision, MemoryReading, memory_gate

from . import records as r
from .export import CHECK_WINDOW, check_attempt_before, peer_checks, read_rows, saving_attempt_before
from .holds import LOCALITY_HOLD_SECONDS

__all__ = ["CheckSummary", "summarize", "totals", "judged_checks", "memory_grants", "room_counts", "resume_counts"]

RESULTLESS = (
    "give_back",
    "declined",
    "unheld",
    "expired",
    "revoked",
    "ahead-abandoned",
    "unavailable",
    "memory_refused",
)


class CheckRow(BaseModel):
    attempt_token: UUID
    host: str | None
    prior_saver: str | None
    target: str | None
    dispatch: str | None
    ready_at: datetime | None
    leased_at: datetime
    finished: bool
    ran: bool
    covered: bool
    saver: str | None
    has_save: bool
    refused_before: bool
    refused: bool

    @property
    def held(self) -> bool:
        return self.ready_at is not None and (self.leased_at - self.ready_at).total_seconds() > LOCALITY_HOLD_SECONDS

    @property
    def hit(self) -> bool:
        return self.saver is not None and self.saver == self.host and not self.held and not self.refused

    @property
    def miss(self) -> str:
        if self.refused:
            return "memory_refused"
        if not self.ran:
            return "no_result"
        if self.refused_before:
            return "memory_refused"
        if self.saver is not None and self.saver == self.host and self.held:
            return "held"
        if self.target is not None and self.host != self.target and self.dispatch is not None:
            return self.dispatch
        return "forgotten" if self.prior_saver is None else "state_elsewhere"


class CheckCounts(BaseModel):
    checks: int
    shape_checks: int
    satisfied_by_peer: int


class RoomCounts(BaseModel):
    host_workers: int | None
    grants: int
    refused: int


class ResumeCounts(BaseModel):
    resume_kind: str
    attempts: int


@dataclass
class MemoryCounts:
    passed: int = 0
    under_floor: int = 0
    starting_charges: int = 0
    no_evidence: int = 0

    def add(self, decision: MemoryDecision) -> None:
        match decision:
            case "pass":
                self.passed += 1
            case "under_floor":
                self.under_floor += 1
            case "starting_charges":
                self.starting_charges += 1
            case "no_evidence":
                self.no_evidence += 1


@dataclass(frozen=True)
class Wait:
    median_seconds: float | None = None
    p90_seconds: float | None = None

    @classmethod
    def of(cls, seconds: list[float]) -> "Wait":
        if not seconds:
            return cls()
        return cls(median(seconds), quantiles(seconds, n=10, method="inclusive")[8] if len(seconds) > 1 else seconds[0])


@dataclass
class CheckSummary:
    checks: int
    shape_checks: int
    satisfied_by_peer: int
    rechecks: int = 0
    hits: int = 0
    misses: dict[str, int] = field(default_factory=dict)
    dispatch: dict[str, int] = field(default_factory=dict)
    no_saved_state: int = 0
    resume_kinds: dict[str, int] = field(default_factory=dict)
    memory: dict[int, MemoryCounts] = field(default_factory=dict)
    room: list[RoomCounts] = field(default_factory=list)
    first_wait: Wait = field(default_factory=Wait)
    recheck_wait: Wait = field(default_factory=Wait)


_CHECK_MARKS = ("client", "shape")


def submitted_checks(since: datetime, until: datetime) -> sa.ColumnElement[bool]:
    return sa.and_(r.batch_mark.in_(_CHECK_MARKS), r.batch_created >= since, r.batch_created <= until)


def totals(since: datetime, until: datetime) -> sa.Select[tuple[int, int, int]]:
    peer = sa.exists(
        sa.select(r.event_id).where(
            r.event_batch == r.batch_id,
            r.event_kind == "finished_by_peer",
            r.event_at <= until,
        )
    )
    leased = sa.exists(sa.select(r.attempt_token).where(r.attempt_batch == r.batch_id, r.attempt_leased <= until))
    return (
        sa.select(
            sa.func.count().label("checks"),
            sa.func.count().filter(r.batch_mark == "shape").label("shape_checks"),
            sa.func.count().filter(peer, ~leased).label("satisfied_by_peer"),
        )
        .select_from(r.batches)
        .where(submitted_checks(since, until))
    )


class MemoryGrant(BaseModel):
    attempt_token: UUID
    prior_saver: str
    leased_at: datetime
    read_at: datetime | None
    available: int | None
    workers: int


def _marked_grant(batch: sa.ColumnElement[UUID], source: FromClause) -> sa.ColumnElement[bool]:
    return sa.select(r.batch_mark).where(r.batch_id == batch).correlate(source).scalar_subquery().in_(_CHECK_MARKS)


def _replay_grants(since: datetime, until: datetime) -> sa.Subquery:
    savers = (
        sa.select(r.attempt_prior, sa.func.min(r.attempt_leased, type_=r.ts).label("first_grant"))
        .where(
            r.attempt_leased.between(since, until),
            r.attempt_prior.is_not(None),
            _marked_grant(r.attempt_batch, r.attempts),
        )
        .group_by(r.attempt_prior)
        .subquery("savers")
    )
    saver = r.alias_column(savers, r.attempt_prior)
    previous = r.attempts.alias("previous_grant")
    previous_at = r.alias_column(previous, r.attempt_leased)
    has_previous = sa.exists(
        sa.select(previous_at)
        .where(
            r.alias_column(previous, r.attempt_prior) == saver,
            previous_at > r.attempt_leased - MEMORY_WINDOW,
            previous_at < r.attempt_leased,
            _marked_grant(r.alias_column(previous, r.attempt_batch), previous),
        )
        .correlate(r.attempts, savers)
    )
    # At a gap of at least one charge window the replay state is empty.
    anchor = (
        sa.select(r.attempt_leased)
        .where(
            r.attempt_prior == saver,
            r.attempt_leased <= r.alias_column(savers, sa.column("first_grant", r.ts)),
            _marked_grant(r.attempt_batch, r.attempts),
            ~has_previous,
        )
        .correlate(savers)
        .order_by(r.attempt_leased.desc())
        .limit(1)
        .scalar_subquery()
    )
    grants = (
        sa.select(r.attempt_token, r.attempt_prior, r.attempt_leased)
        .where(r.attempt_prior == saver, r.attempt_leased.between(anchor, until))
        .where(_marked_grant(r.attempt_batch, r.attempts))
        .correlate(savers)
        # Keep PostgreSQL from flattening the per-saver scan into the outer join.
        .offset(0)
        .lateral()
    )
    return sa.select(grants).select_from(savers.join(grants, sa.true())).subquery("replay_grants")


def _latest_reading(
    grants: sa.Subquery, time: sa.ColumnElement[datetime], available: sa.ColumnElement[int]
) -> sa.Select[tuple[datetime, int]]:
    at = r.alias_column(grants, r.attempt_leased)
    return (
        sa.select(time.label("read_at"), available.label("available"))
        .where(
            r.attempt_host == r.alias_column(grants, r.attempt_prior),
            time.between(at - MEMORY_WINDOW, at),
            available.is_not(None),
        )
        .correlate(grants)
        .order_by(time.desc())
        .limit(1)
    )


def memory_grants(since: datetime, until: datetime) -> sa.Select[tuple[UUID, str, datetime, datetime, int, int]]:
    grants = _replay_grants(since, until)
    saver = r.alias_column(grants, r.attempt_prior)
    at = r.alias_column(grants, r.attempt_leased)
    token = r.alias_column(grants, r.attempt_token)
    workers = (
        sa.select(r.attempt_workers)
        .where(r.attempt_host == saver, r.attempt_leased <= at, r.attempt_workers.is_not(None))
        .correlate(grants)
        .order_by(r.attempt_leased.desc())
        .limit(1)
        .scalar_subquery()
    )
    samples = (
        _latest_reading(grants, r.attempt_claim_read, r.attempt_claim_mem)
        .union_all(_latest_reading(grants, r.attempt_start_read, r.attempt_start_mem))
        .subquery()
    )
    read_at = sa.column("read_at", r.ts)
    available = sa.column("available", r.number)
    reading = sa.select(samples).order_by(r.alias_column(samples, read_at).desc()).limit(1).lateral()
    return (
        sa.select(
            token,
            saver,
            at,
            r.alias_column(reading, read_at),
            r.alias_column(reading, available),
            sa.func.coalesce(workers, 0, type_=r.integer).label("workers"),
        )
        .select_from(grants.outerjoin(reading, sa.true()))
        .order_by(at, token)
    )


def _peer_coverage(choices: sa.CTE, since: datetime, until: datetime) -> sa.Subquery:
    peers = peer_checks(until, lower=since - CHECK_WINDOW).subquery()
    timeline = (
        sa.select(
            r.alias_column(choices, r.attempt_token),
            r.alias_column(choices, r.attempt_locality),
            r.alias_column(choices, r.attempt_leased),
        )
        .union_all(
            sa.select(
                sa.literal(None, r.uuid),
                r.alias_column(peers, r.attempt_locality),
                r.alias_column(peers, r.event_at),
            )
        )
        .subquery()
    )
    at = r.alias_column(timeline, r.attempt_leased)
    token = r.alias_column(timeline, r.attempt_token)
    is_peer = token.is_(None)
    # Attempts sort before peer completions at the same instant.
    prior_peer = (
        sa.func.max(at, type_=r.ts)
        .filter(is_peer)
        .over(partition_by=r.alias_column(timeline, r.attempt_locality), order_by=(at, is_peer), rows=(None, -1))
    )
    return sa.select(token, (prior_peer >= at - CHECK_WINDOW).is_(True).label("peer_covered")).subquery()


def _chosen_attempts(since: datetime, until: datetime) -> sa.CTE:
    outcome = r.attempt_outcome
    chosen = (
        sa.select(
            r.attempt_batch,
            r.attempt_token,
            r.attempt_host,
            r.attempt_locality,
            r.attempt_leased,
            sa.or_(r.attempt_end <= until, r.attempt_lease_deadline(until) <= until).is_(True).label("finished"),
            r.attempt_prior,
            r.attempt_target,
            sa.column("dispatch", r.string),
            sa.column("ready_at", r.ts),
            (outcome.not_in(RESULTLESS) & (r.attempt_end <= until)).is_(True).label("ran"),
            ((outcome == "memory_refused") & (r.attempt_end <= until)).is_(True).label("refused"),
        )
        .where(r.attempt_batch == r.batch_id, r.attempt_leased <= until)
        .correlate(r.batches)
        .order_by(sa.desc("ran"), r.attempt_leased.desc(), r.attempt_token.desc())
        .limit(1)
        .lateral()
    )
    return (
        sa.select(chosen)
        .select_from(r.batches.join(chosen, sa.true()))
        .where(submitted_checks(since, until))
        .cte("judged")
    )


def judged_checks(
    since: datetime, until: datetime
) -> sa.Select[
    tuple[
        UUID,
        str,
        str,
        str,
        str,
        datetime,
        datetime,
        bool,
        bool,
        bool,
        str,
        bool,
        bool,
        bool,
    ]
]:
    choices = _chosen_attempts(since, until)
    batch = r.alias_column(choices, r.attempt_batch)
    host = r.alias_column(choices, r.attempt_host)
    key = r.alias_column(choices, r.attempt_locality)
    prior = r.alias_column(choices, r.attempt_prior)
    ready = r.alias_column(choices, sa.column("ready_at", r.ts))
    at = r.alias_column(choices, r.attempt_leased)
    saving = saving_attempt_before(key, at).correlate(choices).lateral("saving")
    covered = (
        check_attempt_before(key, at, other=batch)
        .where(r.attempt_leased >= at - CHECK_WINDOW)
        .correlate(choices)
        .order_by(None)
        .limit(None)
        .exists()
    )
    token = r.alias_column(choices, r.attempt_token)
    coverage = _peer_coverage(choices, since, until)
    refused_before = sa.exists(
        sa.select(r.attempt_token).where(
            r.attempt_batch == batch,
            r.attempt_leased < at,
            r.attempt_outcome == "memory_refused",
        )
    )
    return (
        sa.select(
            token,
            host,
            prior,
            r.alias_column(choices, r.attempt_target),
            r.alias_column(choices, sa.column("dispatch", r.string)),
            ready,
            at,
            r.alias_column(choices, sa.column("finished", r.boolean)),
            r.alias_column(choices, sa.column("ran", r.boolean)),
            (covered | r.alias_column(coverage, sa.column("peer_covered", r.boolean))).label("covered"),
            r.alias_column(saving, r.attempt_host).label("saver"),
            r.alias_column(saving, r.attempt_token).is_not(None).label("has_save"),
            refused_before.label("refused_before"),
            r.alias_column(choices, sa.column("refused", r.boolean)),
        )
        .select_from(
            choices.join(coverage, r.alias_column(coverage, r.attempt_token) == token).outerjoin(saving, sa.true())
        )
        .order_by(at)
    )


def room_counts(since: datetime, until: datetime) -> sa.Select[tuple[int, int, int]]:
    workers = r.attempt_workers
    refused = sa.column("room_refused", r.boolean)
    return (
        sa.select(
            workers,
            sa.func.count().label("grants"),
            sa.func.count().filter(refused).label("refused"),
        )
        .select_from(r.attempts)
        .where(
            r.attempt_leased.between(since, until),
            r.attempt_kind == sa.literal("ordinary", r.string, literal_execute=True),
            r.attempt_host.is_not(None),
        )
        .group_by(workers)
        .order_by(workers)
    )


def resume_counts(since: datetime, until: datetime) -> sa.Select[tuple[str, int]]:
    kind = sa.column("resume_kind", r.string)
    return (
        sa.select(kind, sa.func.count().label("attempts"))
        .select_from(r.attempts)
        .where(
            r.attempt_leased.between(since, until),
            r.attempt_kind == sa.literal("check", r.string, literal_execute=True),
            kind.is_not(None),
        )
        .group_by(kind)
    )


@dataclass
class HostStarts:
    recent: deque[datetime] = field(default_factory=deque)

    def evaluate(self, row: MemoryGrant, reading: MemoryReading | None) -> MemoryDecision:
        at = row.leased_at
        while self.recent and self.recent[0] <= at - MEMORY_WINDOW:
            self.recent.popleft()
        decision = memory_gate(at, reading, len(self.recent))
        if decision == "pass":
            self.recent.append(at)
        return decision


class Observation:
    def __init__(self, checks: CheckCounts, since: datetime) -> None:
        self.since = since
        self.summary = CheckSummary(checks.checks, checks.shape_checks, checks.satisfied_by_peer)
        self.starts: defaultdict[str, HostStarts] = defaultdict(HostStarts)
        self.memory: dict[UUID, tuple[int, MemoryDecision]] = {}
        self.first: list[float] = []
        self.recheck: list[float] = []

    def observe_grant(self, row: MemoryGrant) -> None:
        reading = (
            MemoryReading(row.read_at, row.available) if row.read_at is not None and row.available is not None else None
        )
        decision = self.starts[row.prior_saver].evaluate(row, reading)
        if row.leased_at >= self.since:
            self.memory[row.attempt_token] = row.workers, decision

    def observe(self, row: CheckRow) -> None:
        result = self.summary
        if (memory := self.memory.get(row.attempt_token)) is not None:
            workers, decision = memory
            result.memory.setdefault(workers, MemoryCounts()).add(decision)
        if row.dispatch is not None:
            result.dispatch[row.dispatch] = result.dispatch.get(row.dispatch, 0) + 1
        if row.ready_at is not None:
            wait = self.recheck if row.prior_saver is not None else self.first
            wait.append((row.leased_at - row.ready_at).total_seconds())
        if row.covered and row.finished:
            result.rechecks += 1
            if not row.has_save:
                result.no_saved_state += 1
            elif row.hit:
                result.hits += 1
            else:
                cause = row.miss
                result.misses[cause] = result.misses.get(cause, 0) + 1


async def summarize(conn: AsyncConnection, since: datetime, until: datetime) -> CheckSummary:
    total = CheckCounts.model_validate((await conn.execute(totals(since, until))).mappings().one())
    observation = Observation(total, since)
    if total.checks:
        async for grant in read_rows(conn, memory_grants(since, until), MemoryGrant):
            observation.observe_grant(grant)
    async for row in read_rows(conn, judged_checks(since, until), CheckRow):
        observation.observe(row)
    summary = observation.summary
    summary.first_wait = Wait.of(observation.first)
    summary.recheck_wait = Wait.of(observation.recheck)
    summary.room = [row async for row in read_rows(conn, room_counts(since, until), RoomCounts)]
    summary.resume_kinds = {
        row.resume_kind: row.attempts async for row in read_rows(conn, resume_counts(since, until), ResumeCounts)
    }
    return summary
