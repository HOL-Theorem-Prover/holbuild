"""Read-only JSON lines export of the inputs needed to replay a fleet window."""

from collections.abc import AsyncGenerator, AsyncIterator, Sequence
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from typing import Literal
from uuid import UUID

import sqlalchemy as sa
from pydantic import BaseModel, Field
from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine

from . import records as r

PAGE_SIZE = 512
CHECK_WINDOW = timedelta(minutes=30)
PEER_END_PAD = timedelta(minutes=2)


class BatchRow(BaseModel):
    type: Literal["batch"] = "batch"
    id: UUID
    created_at: datetime
    ended_at: datetime | None
    state: str
    action_class: str | None = Field(alias="class")
    profile: str
    priority: int
    max_heap_mb: int | None
    fail_fast: bool
    ahead_cap: int | None
    checkout: str | None
    check_mark: str | None
    recorded_from_submission: bool


class ActionRow(BaseModel):
    type: Literal["action"] = "action"
    batch_id: UUID
    input_key: str
    ac_key: str
    spec_sha256: str
    theory: str
    action_class: str = Field(alias="class")
    tier: str
    critical_depth: int
    descendant_count: int
    state: str
    ready_at: datetime | None


class EdgeRow(BaseModel):
    type: Literal["edge"] = "edge"
    batch_id: UUID
    input_key: str
    parent_key: str


class ActionEventRow(BaseModel):
    type: Literal["action_event"] = "action_event"
    id: int
    batch_id: UUID
    action_key: str
    at: datetime
    kind: str
    left_state: str
    parent_key: str | None
    attempt_token: UUID | None


class AttemptRow(BaseModel):
    type: Literal["attempt", "saving_seed"] = "attempt"
    attempt_token: UUID
    batch_id: UUID
    action_key: str
    spec_sha256: str
    action_class: str = Field(alias="class")
    leased_ahead: bool | None
    locality_key: str | None
    host: str | None
    worker: str
    tiers: list[str]
    kind: str | None
    rank: int | None
    ready_at: datetime | None
    leased_at: datetime
    outlined_at: datetime | None
    expired_at: datetime | None
    ended_at: datetime | None
    outcome: str | None
    left_state: str | None
    counted: r.Counted | None
    saved: bool | None
    resume_kind: str | None
    published_at: datetime | None
    published_ok: bool | None
    target: str | None
    prior_saver: str | None
    dispatch: str | None
    claim_read_at: datetime | None
    claim_mem_available: int | None
    start_read_at: datetime | None
    start_mem_available: int | None
    host_workers: int | None
    host_children: int | None
    host_checks: int | None
    room_refused: bool | None


class CheckSeedRow(BaseModel):
    type: Literal["check_seed"] = "check_seed"
    locality_key: str
    batch_id: UUID
    action_key: str
    at: datetime
    source: Literal["attempt", "peer"]
    attempt_token: UUID | None


class FleetSpanRow(BaseModel):
    type: Literal["fleet_span"] = "fleet_span"
    host: str
    worker: str | None
    tiers: list[str] | None
    kind: str
    rank: int | None
    state: str
    started_at: datetime
    ended_at: datetime | None
    process_id: UUID
    cut: bool = False


class ProcessEpochRow(BaseModel):
    type: Literal["process_epoch"] = "process_epoch"
    process_id: UUID
    started_at: datetime
    last_alive_at: datetime
    stopped_cleanly: bool


class ObservationGapRow(BaseModel):
    type: Literal["observation_gap"] = "observation_gap"
    process_id: UUID
    attempt_token: UUID
    at: datetime
    reason: r.GapReason | Literal["outline_overlap"]


class CoordinatorCoverage(BaseModel):
    type: Literal["coordinator_coverage"] = "coordinator_coverage"
    incomplete: bool
    uncertified_prior: list[UUID] = Field(default_factory=list)


type ExportRow = (
    BatchRow
    | ActionRow
    | EdgeRow
    | ActionEventRow
    | AttemptRow
    | CheckSeedRow
    | FleetSpanRow
    | ProcessEpochRow
    | ObservationGapRow
    | CoordinatorCoverage
)


async def read_rows[T: BaseModel](
    conn: AsyncConnection,
    query: sa.Executable,
    model: type[T],
) -> AsyncGenerator[T]:
    async with conn.stream(query.execution_options(yield_per=PAGE_SIZE)) as result:
        async for page in result.mappings().partitions(PAGE_SIZE):
            for row in page:
                yield model.model_validate(row)


def batches_in(since: datetime, until: datetime) -> sa.ColumnElement[bool]:
    return sa.and_(
        r.batch_created <= until,
        sa.or_(
            r.batch_created >= since, r.batch_end >= since, sa.and_(r.batch_end.is_(None), r.batch_state == "running")
        ),
    )


def batch_page(since: datetime, until: datetime) -> sa.Select[tuple[str, str, bool]]:
    action_class = (
        sa.select(r.action_class).where(r.action_batch == r.batch_id).correlate(r.batches).limit(1).scalar_subquery()
    )
    submitted = sa.exists(sa.select(r.event_id).where(r.event_batch == r.batch_id, r.event_kind == r.BATCH_SUBMITTED))
    recorded = action_class.is_(None) | submitted
    return (
        sa.select(r.batches, action_class.label("class"), recorded.label("recorded_from_submission"))
        .where(batches_in(since, until))
        .order_by(r.batch_created, r.batch_id)
        .limit(PAGE_SIZE)
    )


def action_page(ids: list[UUID]) -> sa.Select[tuple[str]]:
    return (
        sa.select(
            r.action_batch,
            r.action_key,
            r.action_ac_key,
            r.action_spec,
            r.action_theory,
            r.action_class,
            r.action_tier,
            r.action_depth,
            r.action_descendants,
            r.action_state,
            r.action_ready,
        )
        .where(r.action_batch.in_(ids))
        .order_by(r.action_batch, r.action_key)
    )


def edge_page(ids: list[UUID]) -> sa.Select[tuple[str]]:
    return sa.select(r.edges).where(r.edge_batch.in_(ids)).order_by(r.edge_batch, r.edge_child, r.edge_parent)


def event_page(ids: list[UUID]) -> sa.Select[tuple[str]]:
    return sa.select(r.action_events).where(r.event_batch.in_(ids)).order_by(r.event_batch, r.event_id)


def attempt_page(ids: list[UUID], until: datetime) -> sa.Select[tuple[str, datetime]]:
    return (
        sa.select(
            *(column for column in r.attempts.c if column is not r.attempt_expired),
            r.attempt_lease_deadline(until).label("expired_at"),
        )
        .where(r.attempt_batch.in_(ids))
        .order_by(r.attempt_batch, r.attempt_leased, r.attempt_token)
    )


def saving_attempt_before(
    key: sa.ColumnElement[str], before: sa.ColumnElement[datetime]
) -> sa.Select[tuple[UUID, str]]:
    return (
        sa.select(r.attempt_token, r.attempt_host)
        .where(r.attempt_locality == key, r.attempt_saved, r.attempt_end < before)
        .order_by(r.attempt_end.desc(), r.attempt_token.desc())
        .limit(1)
    )


def check_attempt_before(
    key: sa.ColumnElement[str],
    before: sa.ColumnElement[datetime],
    *,
    other: sa.ColumnElement[UUID] | None = None,
    exclude: sa.ColumnElement[bool] | None = None,
) -> sa.Select[tuple[UUID]]:
    check = sa.select(r.batch_mark).where(r.batch_id == r.attempt_batch).correlate(r.attempts)
    if exclude is not None:
        check = check.where(~exclude)
    statement = sa.select(r.attempt_token).where(
        r.attempt_locality == key,
        r.attempt_leased < before,
        check.scalar_subquery().is_not(None),
    )
    if other is not None:
        statement = statement.where(r.attempt_batch != other)
    return statement.order_by(r.attempt_leased.desc(), r.attempt_token.desc()).limit(1)


def peer_checks(upper: datetime, *, lower: datetime | None = None) -> sa.Select[tuple[str, UUID, str, datetime]]:
    action = sa.column("action_key", r.string)
    key = sa.func.concat_ws(" ", sa.column("theory", r.string), r.batch_checkout, type_=r.string)
    leased = sa.exists(sa.select(r.attempt_token).where(r.attempt_batch == r.batch_id))
    query = (
        sa.select(key.label("locality_key"), r.event_batch, action, r.event_at)
        .select_from(
            r.batches.join(r.action_events, r.event_batch == r.batch_id).join(
                r.actions, sa.and_(r.action_batch == r.batch_id, r.action_key == action)
            )
        )
        .where(
            r.batch_end <= upper + PEER_END_PAD,
            r.batch_mark.is_not(None),
            r.event_kind == sa.literal("finished_by_peer", r.string, literal_execute=True),
            r.event_at < upper,
            ~leased,
        )
    )

    return query if lower is None else query.where(r.batch_end >= lower, r.event_at >= lower)


async def export_attempts(engine: AsyncEngine, since: datetime, until: datetime) -> AsyncIterator[ExportRow]:
    async with engine.connect() as conn:
        await conn.execution_options(isolation_level="REPEATABLE READ", postgresql_readonly=True)
        async with conn.begin():
            async for row in _export(conn, since, until):
                yield row


@dataclass(frozen=True)
class ReplayWindow:
    since: datetime
    until: datetime
    epochs: dict[UUID, ProcessEpochRow]
    covering: ProcessEpochRow | None

    @classmethod
    async def read(cls, conn: AsyncConnection, since: datetime, until: datetime) -> "ReplayWindow":
        epochs = {epoch.process_id: epoch async for epoch in read_rows(conn, epoch_page(until), ProcessEpochRow)}
        covering = next(
            (epoch for epoch in epochs.values() if epoch.started_at <= since and epoch.last_alive_at >= until), None
        )
        return cls(since, until, epochs, covering)

    def coverage(self) -> CoordinatorCoverage:
        others = [epoch for epoch in self.epochs.values() if epoch is not self.covering]
        uncertified = [
            epoch.process_id for epoch in others if not epoch.stopped_cleanly and epoch.last_alive_at < self.since
        ]
        incomplete = self.covering is None or any(
            not epoch.stopped_cleanly or epoch.last_alive_at > self.since for epoch in others
        )
        return CoordinatorCoverage(incomplete=incomplete, uncertified_prior=uncertified)

    def inherited_outlines(self) -> "InheritedOutlines | None":
        covering = self.covering
        if covering is None or self.coverage().incomplete:
            return None
        overlap = [
            epoch
            for epoch in self.epochs.values()
            if epoch is not covering and epoch.last_alive_at > covering.started_at
        ]
        return InheritedOutlines(covering, self.since, overlap) if overlap else None


@dataclass
class InheritedOutlines:
    process: ProcessEpochRow
    since: datetime
    overlap: list[ProcessEpochRow]
    uncertain: set[UUID] = field(default_factory=set)
    confirmed: set[UUID] = field(default_factory=set)

    def observe(self, token: UUID, at: datetime) -> None:
        if self.process.started_at <= at <= self.since:
            if any(epoch.started_at <= at < epoch.last_alive_at for epoch in self.overlap):
                self.uncertain.add(token)
            else:
                self.confirmed.add(token)

    def gap(self, row: AttemptRow) -> ObservationGapRow | None:
        if (row.ended_at is not None and row.ended_at <= self.since) or (
            row.expired_at is not None and row.expired_at <= self.since
        ):
            return None
        if row.outlined_at is not None:
            self.observe(row.attempt_token, row.outlined_at)
        if row.attempt_token in self.uncertain and row.attempt_token not in self.confirmed:
            return ObservationGapRow(
                process_id=self.process.process_id,
                attempt_token=row.attempt_token,
                at=self.since,
                reason="outline_overlap",
            )
        return None


async def export_batch_page(
    conn: AsyncConnection, batches: list[BatchRow], window: ReplayWindow
) -> AsyncIterator[BatchRow | ActionRow | EdgeRow | ActionEventRow | AttemptRow | ObservationGapRow]:
    for batch in batches:
        yield batch
    ids = [row.id for row in batches]
    async for action in read_rows(conn, action_page(ids), ActionRow):
        yield action
    async for edge in read_rows(conn, edge_page(ids), EdgeRow):
        yield edge
    outlines = window.inherited_outlines()
    async for event in read_rows(conn, event_page(ids), ActionEventRow):
        if outlines is not None and event.kind == "outlined" and event.attempt_token is not None:
            outlines.observe(event.attempt_token, event.at)
        yield event
    async for attempt in read_rows(conn, attempt_page(ids, window.until), AttemptRow):
        if outlines is not None and (gap := outlines.gap(attempt)) is not None:
            yield gap
        yield attempt


async def _export(conn: AsyncConnection, since: datetime, until: datetime) -> AsyncIterator[ExportRow]:
    window = await ReplayWindow.read(conn, since, until)
    cohort = batch_page(since, until)
    page = cohort
    while batches := [row async for row in read_rows(conn, page, BatchRow)]:
        async for record in export_batch_page(conn, batches, window):
            yield record
        last = batches[-1]
        page = cohort.where(sa.tuple_(r.batch_created, r.batch_id) > (last.created_at, last.id))
    async for observation in export_observations(conn, window):
        yield observation
    async for saving in read_rows(conn, saving_seed_page(since, until), AttemptRow):
        yield saving
    async for check in read_rows(conn, check_seed_page(since, until), CheckSeedRow):
        yield check


async def export_observations(
    conn: AsyncConnection, window: ReplayWindow
) -> AsyncIterator[ProcessEpochRow | CoordinatorCoverage | FleetSpanRow | ObservationGapRow]:
    for epoch in window.epochs.values():
        yield epoch
    yield window.coverage()
    async for span in read_rows(conn, span_page(window.since, window.until), FleetSpanRow):
        epoch = window.epochs.get(span.process_id)
        span.cut = span.ended_at is None and (epoch is None or epoch.last_alive_at < window.until)
        yield span
    async for gap in read_rows(conn, observation_gap_page(window.until), ObservationGapRow):
        yield gap


def epoch_page(until: datetime) -> sa.Select[tuple[str, datetime, datetime, bool]]:
    return (
        sa.select(
            r.span_worker.label("process_id"),
            r.span_start,
            r.span_end.label("last_alive_at"),
            (r.span_state == "stopped").label("stopped_cleanly"),
        )
        .where(r.span_kind == r.COORDINATOR_EPOCH, r.span_start <= until)
        .order_by(r.span_start, r.span_worker)
    )


def span_page(
    since: datetime, until: datetime
) -> sa.Select[tuple[str, str, Sequence[str], str, int, str, datetime, datetime, str]]:
    kind = sa.func.split_part(r.span_kind, r.SPAN_SEPARATOR, 1, type_=r.string)
    process = sa.func.split_part(r.span_kind, r.SPAN_SEPARATOR, 2, type_=r.string)
    return (
        sa.select(
            r.span_host,
            r.span_worker,
            sa.column("tiers", r.tiers),
            kind.label("kind"),
            sa.column("rank", r.integer),
            r.span_state,
            r.span_start,
            r.span_end,
            process.label("process_id"),
        )
        .select_from(r.fleet_spans)
        .where(
            r.span_kind.contains(r.SPAN_SEPARATOR),
            ~r.span_kind.startswith(f"gap{r.SPAN_SEPARATOR}"),
            r.span_start <= until,
            sa.or_(r.span_end.is_(None), r.span_end >= since),
        )
        .order_by(r.span_start, r.span_host, r.span_worker)
    )


def observation_gap_page(until: datetime) -> sa.Select[tuple[str, str, datetime, str]]:
    process = sa.func.split_part(r.span_kind, r.SPAN_SEPARATOR, 2, type_=r.string)
    return (
        sa.select(
            process.label("process_id"),
            r.span_worker.label("attempt_token"),
            r.span_start.label("at"),
            r.span_state.label("reason"),
        )
        .where(r.span_kind.startswith(f"gap{r.SPAN_SEPARATOR}"), r.span_start <= until)
        .order_by(r.span_start, r.span_worker)
    )


def replay_keys(since: datetime, until: datetime) -> sa.Select[tuple[str]]:
    key = sa.func.concat_ws(" ", sa.column("theory", r.string), r.batch_checkout, type_=r.string)
    return (
        sa.select(key.label("locality_key"))
        .select_from(r.batches.join(r.actions, r.batch_id == r.action_batch))
        .where(batches_in(since, until), r.action_class == "build")
        .distinct()
    )


def saving_seed_page(since: datetime, until: datetime) -> sa.Select[tuple[str, str]]:
    keys = replay_keys(since, until).subquery()
    key = r.alias_column(keys, r.attempt_locality)
    before = sa.literal(since, r.ts)
    chosen = saving_attempt_before(key, before).with_only_columns(r.attempt_token).correlate(keys)
    return (
        sa.select(r.attempts, sa.literal("saving_seed").label("type"))
        .select_from(keys.join(r.attempts, r.attempt_token == chosen.scalar_subquery()))
        .order_by(key)
    )


def check_seed_page(since: datetime, until: datetime) -> sa.Select[tuple[str, UUID, str, datetime, str, UUID]]:
    keys = replay_keys(since, until).cte("replay_keys")
    locality = r.alias_column(keys, r.attempt_locality)
    before = sa.literal(since, r.ts)
    end = batches_in(since, until)
    token = check_attempt_before(locality, before, exclude=end).correlate(keys).scalar_subquery()
    leased = sa.select(
        r.attempt_locality,
        r.attempt_batch,
        r.attempt_key,
        r.attempt_leased.label("at"),
        sa.literal("attempt").label("source"),
        r.attempt_token,
    ).select_from(keys.join(r.attempts, r.attempt_token == token))
    peer = peer_checks(since).where(~end).subquery()
    peer_key = r.alias_column(peer, r.attempt_locality)
    no_token = sa.literal(None, r.uuid)
    satisfied = sa.select(
        peer_key,
        r.alias_column(peer, r.attempt_batch),
        r.alias_column(peer, r.attempt_key),
        r.alias_column(peer, r.event_at),
        sa.literal("peer"),
        no_token,
    ).select_from(peer.join(keys, peer_key == locality))
    candidates = leased.union_all(satisfied).subquery()
    key = r.alias_column(candidates, r.attempt_locality)
    at = r.alias_column(candidates, r.event_at)
    return (
        sa.select(
            key,
            r.alias_column(candidates, r.attempt_batch),
            r.alias_column(candidates, r.attempt_key),
            at,
            r.alias_column(candidates, sa.column("source", r.string)),
            r.alias_column(candidates, r.attempt_token),
        )
        .distinct(key)
        .order_by(key, at.desc(), candidates.c.batch_id)
    )
