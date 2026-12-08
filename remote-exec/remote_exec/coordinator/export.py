"""Read-only JSON lines export of the inputs needed to replay a fleet window."""

from collections.abc import AsyncGenerator, AsyncIterator, Sequence
from datetime import datetime
from typing import Literal
from uuid import UUID

import sqlalchemy as sa
from pydantic import BaseModel, Field
from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine

from . import records as r

PAGE_SIZE = 512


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
    type: Literal["attempt", "saving_seed", "check_seed"] = "attempt"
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
    reason: r.GapReason


class CoordinatorCoverage(BaseModel):
    type: Literal["coordinator_coverage"] = "coordinator_coverage"
    incomplete: bool


type ExportRow = (
    BatchRow
    | ActionRow
    | EdgeRow
    | ActionEventRow
    | AttemptRow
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
    return sa.select(r.actions).where(r.action_batch.in_(ids)).order_by(r.action_batch, r.action_key)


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


async def export_attempts(engine: AsyncEngine, since: datetime, until: datetime) -> AsyncIterator[ExportRow]:
    async with engine.connect() as conn:
        await conn.execution_options(isolation_level="REPEATABLE READ", postgresql_readonly=True)
        async with conn.begin():
            async for row in _export(conn, since, until):
                yield row


async def _export(conn: AsyncConnection, since: datetime, until: datetime) -> AsyncIterator[ExportRow]:
    cohort = batch_page(since, until)
    page = cohort
    while batches := [row async for row in read_rows(conn, page, BatchRow)]:
        for batch in batches:
            yield batch
        ids = [row.id for row in batches]
        async for row in read_rows(conn, action_page(ids), ActionRow):
            yield row
        async for row in read_rows(conn, edge_page(ids), EdgeRow):
            yield row
        async for row in read_rows(conn, event_page(ids), ActionEventRow):
            yield row
        async for row in read_rows(conn, attempt_page(ids, until), AttemptRow):
            yield row
        last = batches[-1]
        page = cohort.where(sa.tuple_(r.batch_created, r.batch_id) > (last.created_at, last.id))
    async for row in export_observations(conn, since, until):
        yield row
    for kind in ("saving_seed", "check_seed"):
        async for seed in read_rows(conn, seed_page(since, until, kind), AttemptRow):
            yield seed


async def export_observations(
    conn: AsyncConnection, since: datetime, until: datetime
) -> AsyncIterator[ProcessEpochRow | CoordinatorCoverage | FleetSpanRow | ObservationGapRow]:
    epochs = {epoch.process_id: epoch async for epoch in read_rows(conn, epoch_page(until), ProcessEpochRow)}
    for epoch in epochs.values():
        yield epoch
    covering = next(
        (epoch for epoch in epochs.values() if epoch.started_at <= since and epoch.last_alive_at >= until), None
    )
    incomplete = covering is None or any(
        epoch is not covering and (not epoch.stopped_cleanly or epoch.last_alive_at > covering.started_at)
        for epoch in epochs.values()
    )
    yield CoordinatorCoverage(incomplete=incomplete)
    async for span in read_rows(conn, span_page(since, until), FleetSpanRow):
        epoch = epochs.get(span.process_id)
        span.cut = span.ended_at is None and (epoch is None or epoch.last_alive_at < until)
        yield span
    async for gap in read_rows(conn, observation_gap_page(until), ObservationGapRow):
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


def seed_page(
    since: datetime,
    until: datetime,
    kind: Literal["saving_seed", "check_seed"],
) -> sa.Select[tuple[str, str]]:
    key = sa.func.concat_ws(" ", sa.column("theory", r.string), r.batch_checkout, type_=r.string)
    keys = (
        sa.select(key.label("key"))
        .select_from(r.batches.join(r.actions, r.batch_id == r.action_batch))
        .where(batches_in(since, until), r.action_class == "build")
        .distinct()
        .subquery()
    )
    locality_key = sa.column("key", r.string)
    before = sa.literal(since, r.ts)
    chosen = (
        saving_attempt_before(locality_key, before).with_only_columns(r.attempt_token)
        if kind == "saving_seed"
        else check_attempt_before(
            locality_key,
            before,
            exclude=batches_in(since, until),
        )
    )
    token = chosen.correlate(keys).scalar_subquery()
    return (
        sa.select(r.attempts, sa.literal(kind).label("type"))
        .select_from(
            keys.join(r.attempts, r.attempt_token == token),
        )
        .order_by(locality_key)
    )
