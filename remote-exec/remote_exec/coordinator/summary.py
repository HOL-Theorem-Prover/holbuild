"""Counts derived from persisted checks and the two admission observations."""

import heapq
from bisect import bisect_right
from collections import defaultdict, deque
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from statistics import median, quantiles
from typing import cast
from uuid import UUID

import sqlalchemy as sa
from pydantic import BaseModel
from sqlalchemy.ext.asyncio import AsyncConnection
from sqlalchemy.sql import FromClause
from sqlalchemy.sql.elements import ColumnClause

from remote_exec.memory_shadow import MEMORY_WINDOW, MemoryDecision, MemoryReading, memory_gate

from . import records as r
from .export import check_attempt_before, read_rows, saving_attempt_before

CHECK_WINDOW = timedelta(minutes=30)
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
    refused_before: bool

    @property
    def miss(self) -> str:
        if not self.ran:
            return "no_result"
        if self.refused_before:
            return "memory_refused"
        if self.target is not None and self.host != self.target and self.dispatch is not None:
            return self.dispatch
        return "forgotten" if self.prior_saver is None else "state_elsewhere"


class CheckCounts(BaseModel):
    checks: int
    shape_checks: int
    satisfied_by_peer: int


class RoomCounts(BaseModel):
    host_workers: int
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


def submitted_checks(since: datetime, until: datetime) -> sa.ColumnElement[bool]:
    return sa.and_(r.batch_mark.is_not(None), r.batch_created >= since, r.batch_created <= until)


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


class HostReading(BaseModel):
    host: str
    read_at: datetime
    available: int
    workers: int | None


def host_readings(since: datetime, until: datetime) -> sa.CompoundSelect[tuple[str, datetime, int, int]]:
    workers = r.attempt_workers
    begin = since - 2 * MEMORY_WINDOW
    claim = sa.select(
        r.attempt_host,
        r.attempt_claim_read.label("read_at"),
        r.attempt_claim_mem.label("available"),
        workers.label("workers"),
    ).where(r.attempt_host.is_not(None), r.attempt_claim_read.between(begin, until), r.attempt_leased >= begin)
    start = sa.select(
        r.attempt_host,
        r.attempt_start_read.label("read_at"),
        r.attempt_start_mem.label("available"),
        workers.label("workers"),
    ).where(r.attempt_host.is_not(None), r.attempt_start_read.between(begin, until), r.attempt_leased <= until)
    return claim.union_all(start).order_by("read_at")


class MemoryGrant(BaseModel):
    attempt_token: UUID
    prior_saver: str
    leased_at: datetime
    ended_at: datetime | None
    seed_workers: int | None


def memory_grants(since: datetime, until: datetime) -> sa.Select[tuple[UUID, str, datetime, datetime, int]]:
    begin = since - MEMORY_WINDOW
    earlier = r.attempts.alias("earlier")
    earlier_lease = alias_column(earlier, r.attempt_leased)
    earlier_workers = alias_column(earlier, r.attempt_workers)
    host_size = (
        sa.select(earlier_workers)
        .where(
            alias_column(earlier, r.attempt_host) == r.attempt_prior,
            earlier_lease <= begin,
            earlier_workers.is_not(None),
        )
        .order_by(earlier_lease.desc())
        .limit(1)
        .scalar_subquery()
    )
    seed_workers = sa.case((r.attempt_leased < begin, host_size)).label("seed_workers")
    ended = sa.func.coalesce(r.attempt_lease_deadline(until), r.attempt_end, type_=r.ts)
    return (
        sa.select(r.attempt_token, r.attempt_prior, r.attempt_leased, ended.label("ended_at"), seed_workers)
        .select_from(r.batches.join(r.attempts, r.attempt_batch == r.batch_id))
        .where(
            r.batch_mark.is_not(None),
            r.attempt_leased <= until,
            sa.or_(r.attempt_leased >= begin, ended > begin, ended.is_(None)),
            r.attempt_prior.is_not(None),
        )
        .order_by(r.attempt_leased, r.attempt_token)
    )


def alias_column[T](source: FromClause, column: ColumnClause[T]) -> sa.ColumnElement[T]:
    return cast(sa.ColumnElement[T], source.c[column.name])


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
    ]
]:
    outcome = sa.column("outcome", r.string)
    choices = (
        sa.select(
            r.attempt_batch,
            r.attempt_token,
            r.attempt_host,
            r.attempt_locality,
            r.attempt_leased,
            sa.or_(r.attempt_end <= until, r.attempt_lease_deadline(until) <= until).is_(True).label("finished"),
            sa.column("prior_saver", r.string),
            sa.column("target", r.string),
            sa.column("dispatch", r.string),
            sa.column("ready_at", r.ts),
            (outcome.not_in(RESULTLESS) & (r.attempt_end <= until)).is_(True).label("ran"),
        )
        .select_from(r.batches.join(r.attempts, r.attempt_batch == r.batch_id))
        .where(submitted_checks(since, until), r.attempt_leased <= until)
        .distinct(r.attempt_batch)
        .order_by(r.attempt_batch, sa.desc("ran"), r.attempt_leased.desc(), r.attempt_token.desc())
        .subquery("judged")
    )
    batch = alias_column(choices, r.attempt_batch)
    host = alias_column(choices, r.attempt_host)
    key = alias_column(choices, r.attempt_locality)
    prior = alias_column(choices, sa.column("prior_saver", r.string))
    ready = alias_column(choices, sa.column("ready_at", r.ts))
    at = alias_column(choices, r.attempt_leased)
    saving = saving_attempt_before(key, at).correlate(choices).scalar_subquery()
    saver = sa.select(r.attempt_host).where(r.attempt_token == saving).scalar_subquery()
    previous = check_attempt_before(key, at, other=batch).correlate(choices).scalar_subquery()
    covered = sa.exists(
        sa.select(r.attempt_token).where(
            r.attempt_token == previous,
            r.attempt_leased >= at - CHECK_WINDOW,
        )
    )
    refused_before = sa.exists(
        sa.select(r.attempt_token).where(
            r.attempt_batch == batch,
            r.attempt_leased < at,
            outcome == "memory_refused",
        )
    )
    return (
        sa.select(
            alias_column(choices, r.attempt_token),
            host,
            prior,
            alias_column(choices, sa.column("target", r.string)),
            alias_column(choices, sa.column("dispatch", r.string)),
            ready,
            at,
            alias_column(choices, sa.column("finished", r.boolean)),
            alias_column(choices, sa.column("ran", r.boolean)),
            covered.label("covered"),
            saver.label("saver"),
            refused_before.label("refused_before"),
        )
        .select_from(choices)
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
            sa.column("kind", r.string) == "ordinary",
            refused.is_not(None),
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
            sa.column("kind", r.string) == "check",
            kind.is_not(None),
        )
        .group_by(kind)
    )


@dataclass
class HostStarts:
    recent: deque[datetime] = field(default_factory=deque)
    running: list[datetime] = field(default_factory=list)

    def occupy(self, row: MemoryGrant) -> None:
        heapq.heappush(self.running, row.ended_at or datetime.max.replace(tzinfo=row.leased_at.tzinfo))

    def evaluate(self, row: MemoryGrant, reading: HostReading | None) -> MemoryDecision:
        at = row.leased_at
        while self.recent and self.recent[0] < at - MEMORY_WINDOW:
            self.recent.popleft()
        while self.running and self.running[0] <= at:
            heapq.heappop(self.running)
        evidence = None if reading is None else MemoryReading(reading.read_at, reading.available)
        decision = memory_gate(at, evidence, len(self.recent))
        workers = 0 if reading is None else reading.workers or 0
        if decision == "pass" and len(self.running) < workers // 16:
            self.recent.append(at)
            self.occupy(row)
        return decision


class Observation:
    def __init__(self, checks: CheckCounts, since: datetime) -> None:
        self.begin = since - MEMORY_WINDOW
        self.summary = CheckSummary(checks.checks, checks.shape_checks, checks.satisfied_by_peer)
        self.starts: defaultdict[str, HostStarts] = defaultdict(HostStarts)
        self.readings: defaultdict[str, list[HostReading]] = defaultdict(list)
        self.memory: dict[UUID, tuple[int, MemoryDecision]] = {}
        self.first: list[float] = []
        self.recheck: list[float] = []

    def observe_grant(self, row: MemoryGrant) -> None:
        slots = self.starts[row.prior_saver]
        if row.leased_at < self.begin:
            if row.seed_workers is not None and len(slots.running) < row.seed_workers // 16:
                slots.occupy(row)
            return
        samples = self.readings[row.prior_saver]
        index = bisect_right(samples, row.leased_at, key=lambda sample: sample.read_at)
        reading = samples[index - 1] if index else None
        workers = 0 if reading is None else reading.workers or 0
        decision = slots.evaluate(row, reading)
        self.memory[row.attempt_token] = workers, decision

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
            if row.saver is None:
                result.no_saved_state += 1
            elif row.saver == row.host:
                result.hits += 1
            else:
                cause = row.miss
                result.misses[cause] = result.misses.get(cause, 0) + 1


async def summarize(conn: AsyncConnection, since: datetime, until: datetime) -> CheckSummary:
    total = CheckCounts.model_validate((await conn.execute(totals(since, until))).mappings().one())
    observation = Observation(total, since)
    async for reading in read_rows(conn, host_readings(since, until), HostReading):
        observation.readings[reading.host].append(reading)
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
