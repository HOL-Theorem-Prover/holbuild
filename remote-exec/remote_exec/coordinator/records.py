"""Transactional records of fleet attempts and queue changes."""

from collections.abc import Sequence
from dataclasses import asdict, dataclass, field
from datetime import datetime, timedelta
from typing import Literal, cast
from uuid import UUID

import sqlalchemy as sa
from pydantic import BaseModel, Json, TypeAdapter
from sqlalchemy.dialects.postgresql import JSONB, aggregate_order_by, insert
from sqlalchemy.ext.asyncio import AsyncConnection
from sqlalchemy.sql.dml import Insert, ReturningInsert, ReturningUpdate, Update
from sqlalchemy.sql.elements import ColumnClause
from sqlalchemy.sql.selectable import FromClause

from remote_exec.call_work import ClaimTrace, JsonValue
from remote_exec.formats import DepsHeapReport, InlineBlob, WorkerKind


def alias_column[T](source: FromClause, column: ColumnClause[T]) -> sa.ColumnElement[T]:
    return cast(sa.ColumnElement[T], source.c[column.name])


ts = sa.DateTime(timezone=True)
uuid = sa.Uuid()
number = sa.BigInteger()
string = sa.Text()
integer = sa.Integer()
boolean = sa.Boolean()
tiers = sa.ARRAY(string)

CALL_ACTION = "call"
EDIT_CALL_ACTION = "edit-call"
CALL_ACTIONS = (CALL_ACTION, EDIT_CALL_ACTION)
CALL_BATCH_MARK = "call"

batch_id = sa.column("id", uuid)
batch_checkout = sa.column("checkout", string)
batch_mark = sa.column("check_mark", string)
batch_end = sa.column("ended_at", ts)
batch_created = sa.column("created_at", ts)
batch_deadline = sa.column("deadline_at", ts)
batch_failure = sa.column("failure", string)
batch_state = sa.column("state", string)
batch_ahead_cap = sa.column("ahead_cap", integer)
batch_max_heap_mb = sa.column("max_heap_mb", integer)
batches = sa.table(
    "batches",
    batch_id,
    batch_checkout,
    batch_mark,
    batch_end,
    batch_created,
    batch_deadline,
    batch_failure,
    batch_state,
    sa.column("profile", string),
    sa.column("priority", integer),
    batch_max_heap_mb,
    sa.column("fail_fast", boolean),
    batch_ahead_cap,
)

action_batch = sa.column("batch_id", uuid)
action_key = sa.column("input_key", string)
action_ac_key = sa.column("ac_key", string)
action_spec = sa.column("spec_sha256", string)
action_class = sa.column("class", string)
action_ready = sa.column("ready_at", ts)
action_last_claimed = sa.column("last_claimed_at", ts)
action_finished = sa.column("finished_at", ts)
action_state = sa.column("state", string)
action_attempts = sa.column("attempts", integer)
action_ahead = sa.column("ahead", string)
action_depth = sa.column("critical_depth", integer)
action_descendants = sa.column("descendant_count", integer)
action_remaining = sa.column("remaining_deps", integer)
action_theory = sa.column("theory", string)
action_tier = sa.column("tier", string)
action_display_timings = sa.column("display_timings", JSONB())
PROOF_TOOLCHAIN_SUFFIX = "/toolchain-exact"
action_failure = sa.column("last_failure", string)
action_failure_detail = sa.column("failure_detail", string)
action_log = sa.column("log_sha256", string)
action_display_log = sa.column("display_log", sa.LargeBinary())
actions = sa.table(
    "actions",
    action_batch,
    action_key,
    action_spec,
    action_class,
    action_ready,
    action_state,
    action_ac_key,
    action_theory,
    action_tier,
    action_remaining,
    action_attempts,
    action_ahead,
    action_depth,
    action_last_claimed,
    action_finished,
    sa.column("timings", JSONB()),
    action_display_timings,
    action_failure,
    action_failure_detail,
    action_log,
    action_display_log,
    sa.column("worker", string),
    action_descendants,
)

_action_text_columns = (action_key, action_ac_key, action_spec, action_theory, action_tier)
_action_int_columns = (action_remaining, action_depth, action_descendants)
_insert_action_columns = (*_action_text_columns, *_action_int_columns)
_insert_action_rows = (
    sa.func.unnest(
        *(sa.bindparam(column.name, type_=sa.ARRAY(string)) for column in _action_text_columns),
        *(sa.bindparam(column.name, type_=sa.ARRAY(integer)) for column in _action_int_columns),
    )
    .table_valued(*(column.name for column in _insert_action_columns))
    .render_derived()
)
_insert_batch_id = sa.bindparam("batch_id", type_=uuid)
INSERT_BATCH_ACTIONS = actions.insert().from_select(
    [action_batch, *_insert_action_columns, action_state, action_class],
    sa.select(
        _insert_batch_id,
        *_insert_action_rows.c,
        sa.literal("waiting", type_=string),
        sa.bindparam("action_class", type_=string),
    ),
)


@dataclass(frozen=True)
class BatchActionRows:
    batch_id: UUID
    action_class: str
    input_key: list[str]
    ac_key: list[str]
    spec_sha256: list[str]
    theory: list[str]
    remaining_deps: list[int]
    tier: list[str]
    critical_depth: list[int]
    descendant_count: list[int]


blob_batch = sa.column("batch_id", uuid)
blob_sha256 = sa.column("sha256", string)
blob_content = sa.column("content", sa.LargeBinary())
batch_blobs = sa.table("batch_blobs", blob_batch, blob_sha256, blob_content)

lease_token = sa.column("attempt_token", uuid)
lease_batch = sa.column("batch_id", uuid)
lease_key = sa.column("input_key", string)
lease_expiry = sa.column("expires_at", ts)
lease_worker = sa.column("worker", string)
leases = sa.table("leases", lease_token, lease_batch, lease_key, lease_expiry, lease_worker)

attempt_token = sa.column("attempt_token", uuid)
attempt_batch = sa.column("batch_id", uuid)
attempt_key = sa.column("action_key", string)
attempt_spec = sa.column("spec_sha256", string)
attempt_class = sa.column("class", string)
attempt_end = sa.column("ended_at", ts)
attempt_expired = sa.column("expired_at", ts)
attempt_leased = sa.column("leased_at", ts)
attempt_outline = sa.column("outlined_at", ts)
attempt_locality = sa.column("locality_key", string)
attempt_saved = sa.column("saved", boolean)
attempt_host = sa.column("host", string)
attempt_published = sa.column("published_at", ts)
attempt_claim_read = sa.column("claim_read_at", ts)
attempt_claim_mem = sa.column("claim_mem_available", number)
attempt_start_read = sa.column("start_read_at", ts)
attempt_start_mem = sa.column("start_mem_available", number)
attempt_prior = sa.column("prior_saver", string)
attempt_workers = sa.column("host_workers", integer)
attempt_worker = sa.column("worker", string)
attempt_tiers = sa.column("tiers", tiers)
attempt_kind = sa.column("kind", string)
attempt_outcome = sa.column("outcome", string)
attempt_target = sa.column("target", string)
attempts = sa.table(
    "attempts",
    attempt_token,
    attempt_batch,
    attempt_key,
    attempt_spec,
    attempt_class,
    attempt_end,
    attempt_leased,
    attempt_outline,
    attempt_locality,
    attempt_saved,
    attempt_host,
    attempt_published,
    attempt_claim_read,
    attempt_claim_mem,
    attempt_start_read,
    attempt_start_mem,
    sa.column("leased_ahead", boolean),
    attempt_worker,
    attempt_tiers,
    attempt_kind,
    sa.column("rank", integer),
    sa.column("ready_at", ts),
    attempt_expired,
    attempt_outcome,
    sa.column("left_state", string),
    sa.column("counted", string),
    sa.column("resume_kind", string),
    sa.column("published_ok", boolean),
    attempt_target,
    attempt_prior,
    sa.column("dispatch", string),
    attempt_workers,
    sa.column("host_children", integer),
    sa.column("host_checks", integer),
    sa.column("room_refused", boolean),
)

BATCH_SUBMITTED = "batch_submitted"

event_id = sa.column("id", number)
event_batch = sa.column("batch_id", uuid)
event_kind = sa.column("kind", string)
event_at = sa.column("at", ts)
action_events = sa.table(
    "action_events",
    event_id,
    event_batch,
    event_kind,
    event_at,
    sa.column("action_key", string),
    sa.column("left_state", string),
    sa.column("parent_key", string),
    sa.column("attempt_token", uuid),
)

release_key = sa.column("input_key", string)
release_spec = sa.column("spec_sha256", string)
release_batch = sa.column("batch_id", uuid)
release_at = sa.column("released_at", ts)
build_releases = sa.table("build_releases", release_key, release_spec, release_batch, release_at)

span_start = sa.column("started_at", ts)
span_end = sa.column("ended_at", ts)
span_host = sa.column("host", string)
span_worker = sa.column("worker", string)
span_state = sa.column("state", string)
span_kind = sa.column("kind", string)
span_rank = sa.column("rank", integer)
CHECK_HOST = "check-host"
REVOKED_RESULT = "revoked-result"
COORDINATOR_EPOCH = "coordinator"
SPAN_SEPARATOR = "@"
type GapReason = Literal["outline", "publication", "outline_evicted"]
fleet_spans = sa.table(
    "fleet_spans",
    span_host,
    span_worker,
    span_state,
    span_start,
    span_end,
    sa.column("tiers", tiers),
    span_kind,
    span_rank,
)

Counted = Literal["attempt", "interruption", "none"]


BATCH_ID = TypeAdapter(UUID | None)
BATCH_IDS = TypeAdapter(list[UUID])
ACTION_KEY = TypeAdapter(str | None)
ACTION_KEYS = TypeAdapter(list[str])


@dataclass(frozen=True)
class PeakHint:
    package: str
    theory: str
    profile: str
    amount: int
    lower: bool


peak_package = sa.column("package", string)
peak_theory = sa.column("theory", string)
peak_profile = sa.column("profile", string)
peak_rss_mb = sa.column("peak_rss_mb", integer)
peak_updated_at = sa.column("updated_at", ts)
peak_hints = sa.table("peak_hints", peak_package, peak_theory, peak_profile, peak_rss_mb, peak_updated_at)


class PeakReading(BaseModel):
    package: str
    theory: str
    peak_rss_mb: int
    stale: bool


@dataclass
class SubmitPeakHints:
    high: set[str] = field(default_factory=set)
    stale_packages: list[str] = field(default_factory=list)
    stale_names: list[str] = field(default_factory=list)


class ActionIdentity(BaseModel):
    input_key: str
    spec_sha256: str
    action_class: str


@dataclass(frozen=True)
class MemoryRetry:
    max_attempts: int
    cause: str | None
    max_heap_mb: int | None
    attempt: int


@dataclass(frozen=True)
class MemoryAttempt(MemoryRetry):
    resumed: tuple[int, ...]
    published: int


class InFlightAction(ActionIdentity):
    theory: str
    attempts: int
    interruptions: int
    ahead: str
    remaining_deps: int
    ahead_batch: bool
    previous_memory: Json[MemoryAttempt] | None = None


class CompletingAction(InFlightAction):
    tier: str
    last_failure: str | None
    profile: str
    max_heap_mb: int | None
    checkout: str | None


class ExpiringAction(InFlightAction):
    state: str


class ExpiringLease(BaseModel):
    input_key: str
    worker: str
    expires_at: datetime
    call_work: bool


class LeaseIdentity(BaseModel):
    attempt_token: UUID
    batch_id: UUID


class LeaseAction(BaseModel):
    batch_id: UUID
    input_key: str
    call_work: bool


class ReadyAction(BaseModel):
    input_key: str
    theory: str
    tier: str
    checkout: str | None
    check_mark: str | None
    claimable_at: datetime | None
    last_claimed_at: datetime | None


class NewReady(ReadyAction):
    action_class: str


class PeerAction(ReadyAction):
    batch_id: UUID
    state: str
    ahead_batch: bool


class AheadChild(BaseModel):
    remaining_deps: int


class DescendantCounts(BaseModel):
    critical_depth: int
    descendant_count: int


class ActionDepth(DescendantCounts):
    input_key: str


class EdgeRow(BaseModel):
    input_key: str
    parent_key: str


class ChangedChild(BaseModel):
    input_key: str
    state: str
    old_state: str


class SkippedAction(BaseModel):
    input_key: str
    refunded: bool


class ReleasableAction(BaseModel):
    batch_id: UUID
    input_key: str
    parents: list[tuple[str, str]]


class ReleaseBatch(BaseModel):
    state: str
    ahead_cap: int | None


class ReleaseParent(BaseModel):
    theory: str
    state: str
    attempts: int


class CountedActions(BaseModel):
    state: str
    tier: str
    action_class: str
    prioritized: bool
    n: int
    batch_id: UUID | None
    input_key: str | None


class BurstSample(BaseModel):
    at: datetime
    workers: int


class BatchSnapshot(BaseModel):
    state: str
    failure: str | None
    check_mark: str | None
    xmin: str


class HeldAction(BaseModel):
    input_key: str
    held_by: UUID
    held_since: datetime | None


class ClaimCandidate(BaseModel):
    batch_id: UUID
    action_class: str
    tier: str
    max_heap_mb: int | None
    priority: int
    checkout: str | None
    theory: str
    critical_depth: int
    descendant_count: int
    input_key: str
    spec_sha256: str
    check_mark: str | None
    check_last_claimed_at: datetime | None
    ready_at: datetime | None = None
    preferred_host: str | None = None
    running: int
    last_claimed_at: datetime | None
    created_at: datetime
    running_priority: int
    claimable_at: datetime | None


class LockableAction(BaseModel):
    input_key: str
    spec_sha256: str
    theory: str
    check_mark: str | None
    ready_at: datetime | None


class BuildAction(LockableAction):
    batch_id: UUID
    checkout: str | None
    last_claimed_at: datetime | None
    claimable_at: datetime | None
    ready_s: float | None
    critical_depth: int


class AheadAction(LockableAction):
    outlined: bool
    check_mark: str | None = None
    ready_at: datetime | None = None


class AheadCandidate(BaseModel):
    batch_id: UUID
    input_key: str
    tier: str
    priority: int
    critical_depth: int
    descendant_count: int
    outlined: bool
    spec_sha256: str


class AheadBatch(BaseModel):
    ahead_cap: int
    max_heap_mb: int | None
    checkout: str | None


class AheadDependency(BaseModel):
    input_key: str
    spec_sha256: str
    generation: int | None


class KeyLeaseState(BaseModel):
    leased: bool
    claimable_at: datetime | None


@dataclass(frozen=True)
class Room:
    workers: int
    children: int
    checks: int
    limit: int | None = None

    @property
    def refused(self) -> bool:
        return self.children + self.checks >= (self.workers if self.limit is None else self.limit)


@dataclass(frozen=True)
class ClaimReading:
    host: str | None
    rank: int
    tiers: list[str]
    at: datetime
    available: int | None


@dataclass(frozen=True)
class Grant:
    token: UUID
    batch: UUID
    key: str
    spec: str
    action_class: str
    worker: str
    reading: ClaimReading
    ready: datetime | None
    ahead: bool
    locality: str | None
    saver: str | None
    target: str | None
    dispatch: str | None
    room: Room | None
    kind: WorkerKind = "ordinary"


class ActionGrant(BaseModel):
    action_class: str
    ready_at: datetime | None
    checkout: str | None
    check_mark: str | None
    pipelined: bool
    started_at: datetime
    last_claimed_at: datetime
    inline: list[InlineBlob] | None

    def claim_trace(self, grant: Grant, leased_at: datetime) -> ClaimTrace:
        file = grant.locality if self.check_mark is not None else None
        return ClaimTrace.observe(
            str(grant.batch),
            self.ready_at,
            leased_at,
            file,
            recheck=grant.target is not None,
        )


def lease_action(
    batch: UUID,
    key: str,
    worker: str,
    *,
    ahead: bool,
) -> ReturningUpdate[tuple[str, datetime, str, str, bool, datetime, datetime, list[dict[str, str]] | None]]:
    ahead_status = sa.literal("ahead") if ahead else sa.case((action_ahead == "abandoned", action_ahead), else_="no")
    pipeline = sa.and_(
        action_class == "build", sa.or_(action_depth > 0, sa.literal(ahead)), batch_ahead_cap.is_not(None)
    )
    return (
        actions.update()
        .where(action_batch == batch_id, action_key == key, batch_id == batch)
        .values(
            state="running",
            attempts=action_attempts + 1,
            # A refunded check can keep ready_at. Its row lock orders grants even when their transactions start out of order.
            last_claimed_at=sa.case(
                (
                    batch_mark.is_not(None),
                    sa.func.greatest(
                        sa.func.clock_timestamp(),
                        action_last_claimed + timedelta(microseconds=1),
                    ),
                ),
                else_=sa.func.now(),
            ),
            finished_at=None,
            worker=worker,
            ahead=ahead_status,
            # The new attempt hasn't said where its HOL run starts from yet.
            display_timings=action_display_timings.op("-")(
                sa.literal(["deps_heap", "deps_heap_seq", "heap_key"], tiers)
            ),
        )
        .returning(
            action_class.label("action_class"),
            action_ready,
            batch_checkout,
            batch_mark,
            pipeline.label("pipelined"),
            sa.func.now().label("started_at"),
            action_last_claimed,
            sa.select(
                sa.func.json_agg(
                    aggregate_order_by(
                        sa.func.json_build_object("sha256", blob_sha256, "hex", sa.func.encode(blob_content, "hex")),
                        blob_sha256,
                    ),
                    type_=sa.JSON,
                )
            )
            .where(blob_batch == action_batch)
            .scalar_subquery()
            .label("inline"),
        )
    )


def grant_statement(grant: Grant, lease_seconds: int) -> Insert:
    reading, room = grant.reading, grant.room
    lease = (
        leases.insert()
        .values(
            attempt_token=grant.token,
            batch_id=grant.batch,
            input_key=grant.key,
            worker=grant.worker,
            expires_at=sa.func.now() + timedelta(seconds=lease_seconds),
        )
        .cte("new_lease")
    )
    return (
        attempts.insert()
        .values(
            attempt_token=grant.token,
            batch_id=grant.batch,
            action_key=grant.key,
            spec_sha256=grant.spec,
            leased_ahead=grant.ahead,
            locality_key=grant.locality,
            prior_saver=grant.saver,
            target=grant.target,
            dispatch=grant.dispatch,
            host=reading.host,
            worker=grant.worker,
            tiers=reading.tiers,
            kind=grant.kind,
            rank=reading.rank,
            ready_at=grant.ready,
            leased_at=sa.func.clock_timestamp(),
            claim_read_at=None if reading.available is None else reading.at,
            claim_mem_available=reading.available,
            host_workers=None if room is None else room.workers,
            host_children=None if room is None else room.children,
            host_checks=None if room is None else room.checks,
            room_refused=None if room is None else room.refused,
            **{"class": grant.action_class},
        )
        .add_cte(lease)
    )


async def record_grant(conn: AsyncConnection, grant: Grant, lease_seconds: int) -> datetime:
    statement = grant_statement(grant, lease_seconds).returning(attempt_leased)
    return (await conn.execute(statement)).scalar_one()


@dataclass(frozen=True)
class AttemptEnd:
    outcome: str
    counted: Counted
    state: str
    expired: datetime | None = None
    saved: bool = False
    resume: str | None = None
    start_at: datetime | None = None
    start_available: int | None = None


def end_statement(tokens: list[UUID], end: AttemptEnd) -> Update:
    return (
        attempts.update()
        .where(attempt_token.in_(tokens), attempt_end.is_(None))
        .values(
            ended_at=sa.func.statement_timestamp(),
            outcome=end.outcome,
            counted=end.counted,
            left_state=end.state,
            expired_at=end.expired,
            saved=end.saved,
            resume_kind=end.resume,
            start_read_at=end.start_at,
            start_mem_available=end.start_available,
        )
    )


def release_ended_statement(tokens: list[UUID], end: AttemptEnd) -> Insert:
    rows = (
        end_statement(tokens, end)
        .returning(
            attempt_key,
            attempt_spec,
            attempt_batch,
            attempt_class,
            attempt_end,
        )
        .cte("closed")
    )
    key = sa.column("action_key", string)
    spec = sa.column("spec_sha256", string)
    batch = sa.column("batch_id", uuid)
    from_closed = (
        sa.select(key, spec, batch, sa.func.coalesce(sa.literal(end.expired, ts), sa.column("ended_at", ts)))
        .select_from(rows)
        .where(sa.column("class", string) == "build")
        .distinct()
        .order_by(key, spec, batch)
    )
    write = insert(build_releases).from_select([release_key, release_spec, release_batch, release_at], from_closed)
    return write.on_conflict_do_update(
        index_elements=[release_key, release_spec, release_batch],
        set_={"released_at": sa.func.greatest(release_at, write.excluded.released_at)},
    )


async def close_attempts(
    conn: AsyncConnection,
    tokens: list[UUID],
    end: AttemptEnd,
    *,
    release: bool,
) -> datetime | None:
    if not tokens:
        return None
    if release:
        await conn.execute(release_ended_statement(tokens, end))
        return None
    return await conn.scalar(end_statement(tokens, end).returning(attempt_end))


async def record_revoked_result(
    conn: AsyncConnection,
    token: UUID,
    at: datetime,
    grace: timedelta,
    *,
    spawned: bool,
) -> bool:
    observed = sa.select(
        attempt_host,
        attempt_token.cast(string),
        sa.literal(REVOKED_RESULT),
        sa.literal("received" if spawned else "returned"),
        sa.literal(at, ts),
        sa.literal(at, ts),
    ).where(
        attempt_token == token,
        attempt_host.is_not(None),
        attempt_outcome == "revoked",
        attempt_expired.is_(None),
        attempt_end > at - grace,
    )
    receipt = fleet_spans.insert().from_select(
        [span_host, span_worker, span_kind, span_state, span_start, span_end], observed
    )
    return await conn.scalar(receipt.returning(span_start)) is not None


async def published(conn: AsyncConnection, token: UUID, at: datetime, *, ok: bool) -> None:
    await conn.execute(
        attempts.update()
        .where(attempt_token == token, attempt_key.not_in(CALL_ACTIONS), attempt_published.is_(None))
        .values(
            published_at=at,
            published_ok=ok,
        )
    )


call_lease = sa.select(batch_id).where(batch_id == lease_batch, batch_mark == CALL_BATCH_MARK).exists()


def live_lease(token: UUID) -> sa.Select[tuple[UUID]]:
    return sa.select(lease_token).where(lease_token == token, ~call_lease, lease_expiry > sa.func.now())


def outline_statement(token: UUID, *, reported: bool) -> sa.Select[tuple[UUID]]:
    live = live_lease(token).cte("live")
    stamped = (
        attempts.update()
        .where(attempt_token.in_(sa.select(live.c.attempt_token)), attempt_outline.is_(None))
        .values(outlined_at=sa.func.statement_timestamp())
        .cte("stamped")
    )
    statement = sa.select(live.c.attempt_token).add_cte(stamped)
    if reported:
        return statement
    # After restart a lease can publish its outline again. Keep the first stamp and record the new observation.
    outlined_again = (
        action_events.insert()
        .from_select(
            ["batch_id", "action_key", "at", "kind", "left_state", "attempt_token"],
            sa.select(
                attempt_batch,
                attempt_key,
                sa.func.statement_timestamp(),
                sa.literal("outlined"),
                sa.literal("running"),
                attempt_token,
            ).where(attempt_token.in_(sa.select(live.c.attempt_token)), attempt_outline.is_not(None)),
        )
        .cte("outlined_again")
    )
    return statement.add_cte(outlined_again)


async def outlined(conn: AsyncConnection, token: UUID, *, reported: bool) -> bool:
    return await conn.scalar(outline_statement(token, reported=reported)) is not None


class LeaseRevocation(BaseModel):
    input_key: str
    spec_sha256: str
    attempt_token: UUID | None
    action_class: str
    expired_at: datetime | None


class RestoredLease(BaseModel):
    attempt_token: UUID
    worker: str
    host: str | None
    kind: WorkerKind | None
    saver: str | None
    expires_at: datetime
    host_workers: int | None
    tiers: list[str] | None


class RecentRoomAttempt(BaseModel):
    attempt_token: UUID
    worker: str
    host: str
    kind: WorkerKind | None
    outcome: str | None
    ended_at: datetime | None
    expired_at: datetime | None
    leased_at: datetime
    host_workers: int | None
    received_at: datetime | None
    returned: bool
    tiers: list[str] | None


def recent_room_attempts(
    since: datetime,
    revocation_ttl: timedelta,
) -> sa.Select[tuple[UUID, str, str, str, str, datetime, datetime, datetime, int, datetime, bool, Sequence[str]]]:
    recent_batches = sa.union_all(
        sa.select(batch_id).where(batch_state == "running"),
        sa.select(batch_id).where(batch_end >= since - revocation_ttl, batch_state != "running"),
    ).subquery()
    recent = (
        sa.select(
            attempt_worker,
            attempt_host,
            attempt_kind,
            attempt_outcome,
            attempt_end,
            attempt_expired,
            attempt_leased,
            attempt_workers,
            attempt_token,
            attempt_tiers,
        )
        .where(
            attempt_batch == recent_batches.c.id,
            attempt_host.is_not(None),
            sa.or_(attempt_end >= since - revocation_ttl, attempt_leased >= since),
        )
        .offset(0)
        .lateral()
    )
    receipts = (
        sa.select(
            span_worker,
            sa.func.max(span_start).filter(span_state == "received").label("received_at"),
            sa.func.bool_or(span_state == "returned").label("returned"),
        )
        .where(span_kind == REVOKED_RESULT, span_start >= since)
        .group_by(span_worker)
        .subquery()
    )
    a = recent.c
    return (
        sa.select(
            a.attempt_token,
            a.worker,
            a.host,
            a.kind,
            a.outcome,
            a.ended_at,
            a.expired_at,
            a.leased_at,
            a.host_workers,
            receipts.c.received_at,
            sa.func.coalesce(receipts.c.returned, False).label("returned"),
            a.tiers,
        )
        .select_from(
            recent_batches.join(recent, sa.true()).outerjoin(
                receipts, a.attempt_token.cast(string) == receipts.c.worker
            )
        )
        .distinct(a.host, a.worker)
        .order_by(a.host, a.worker, a.leased_at.desc(), a.attempt_token.desc())
    )


async def restore_recent_room(
    conn: AsyncConnection, since: datetime, revocation_ttl: timedelta
) -> list[RecentRoomAttempt]:
    return [
        RecentRoomAttempt.model_validate(row)
        for row in (await conn.execute(recent_room_attempts(since, revocation_ttl))).mappings()
    ]


class CheckHostBase(BaseModel):
    host: str
    host_workers: int
    started_at: datetime


def recent_check_hosts(since: datetime) -> sa.Select[tuple[str, int, datetime]]:
    return (
        sa.select(span_host, span_rank.label("host_workers"), span_start)
        .where(span_start >= since, span_kind == CHECK_HOST)
        .distinct(span_host)
        .order_by(span_host, span_start.desc())
    )


async def restore_check_hosts(conn: AsyncConnection, since: datetime) -> list[CheckHostBase]:
    return [CheckHostBase.model_validate(row) for row in (await conn.execute(recent_check_hosts(since))).mappings()]


def live_room_leases() -> sa.Select[tuple[UUID, str, str, str, str, datetime, int, Sequence[str]]]:
    return (
        sa.select(
            lease_token,
            lease_worker,
            attempt_host,
            attempt_kind,
            attempt_target.label("saver"),
            lease_expiry,
            attempt_workers,
            attempt_tiers,
        )
        .select_from(leases.outerjoin(attempts, lease_token == attempt_token))
        .where(
            lease_expiry > sa.func.now(),
            sa.or_(attempt_host.is_not(None), attempt_token.is_(None)),
        )
    )


async def restore_room_leases(conn: AsyncConnection) -> list[RestoredLease]:
    return [RestoredLease.model_validate(row) for row in (await conn.execute(live_room_leases())).mappings()]


class ClosedRevocation(BaseModel):
    attempt_token: UUID
    ended_at: datetime
    expired_at: datetime | None


class LeaseHeartbeat(BaseModel):
    worker: str
    expires_at: datetime


def report_deps_heap(token: UUID, report: DepsHeapReport) -> ReturningUpdate[tuple[UUID]]:
    """Set the ``deps_heap`` of the action a live lease runs, unless a later launch of the same attempt already did."""
    reported_seq = sa.cast(sa.func.jsonb_extract_path_text(action_display_timings, "deps_heap_seq"), integer)
    return (
        actions.update()
        .where(
            sa.tuple_(action_batch, action_key).in_(
                sa.select(lease_batch, lease_key).where(
                    lease_token == token, lease_expiry > sa.func.statement_timestamp()
                )
            ),
            action_state == "running",
            sa.func.coalesce(reported_seq, 0) < report.seq,
        )
        .values(
            display_timings=sa.func.coalesce(action_display_timings, sa.func.jsonb_build_object()).op("||")(
                sa.func.jsonb_build_object("deps_heap", report.value, "deps_heap_seq", report.seq)
            )
        )
        .returning(action_batch)
    )


def close_revocations_statement(
    revocations: dict[UUID, datetime | None],
    state: str,
    counted: Counted,
    *,
    refunded: list[UUID],
) -> ReturningUpdate[tuple[UUID, datetime, datetime]]:
    expired = {token: sa.literal(deadline, ts) for token, deadline in revocations.items() if deadline is not None}
    statement = end_statement(list(revocations), AttemptEnd("revoked", counted, state))
    if expired:
        statement = statement.values(expired_at=sa.case(expired, value=attempt_token))
    if refunded:
        statement = statement.values(counted=sa.case((attempt_token.in_(refunded), "none"), else_=counted))
    return statement.returning(attempt_token, attempt_end, attempt_expired)


def remove_skipped_leases(batch: UUID, keys: tuple[str, ...]) -> sa.Select[tuple[str, UUID, str, str, datetime]]:
    ended = (
        sa.delete(leases)
        .where(lease_batch == batch, lease_key == sa.any_(sa.literal(list(keys), tiers)))
        .returning(
            lease_batch,
            lease_key,
            lease_token,
            sa.case((lease_expiry <= sa.func.statement_timestamp(), lease_expiry)).label("expired_at"),
        )
        .cte("ended")
    )
    action = (
        sa.select(action_spec, action_class.label("action_class"))
        .where(action_batch == ended.c.batch_id, action_key == ended.c.input_key)
        .offset(0)
        .lateral()
    )
    return sa.select(
        ended.c.input_key,
        ended.c.attempt_token,
        action.c.spec_sha256,
        action.c.action_class,
        ended.c.expired_at,
    ).select_from(ended.join(action, sa.true()))


def attempt_lease_deadline(until: datetime) -> sa.ColumnElement[datetime]:
    deadline = (
        sa.select(lease_expiry)
        .where(attempt_end.is_(None), lease_token == attempt_token, lease_expiry <= until)
        .correlate(attempts)
        .scalar_subquery()
    )
    return sa.func.coalesce(attempt_expired, deadline, type_=ts)


@dataclass(frozen=True)
class BuildRelease:
    batch: UUID
    key: str
    spec: str
    expired_at: datetime | None = None


def release_statement(at: datetime | None = None) -> Insert:
    written_at = sa.func.coalesce(sa.bindparam("lease_expired", None, type_=ts), sa.literal(at, ts), sa.func.now())
    statement = insert(build_releases).values(released_at=written_at)
    return statement.on_conflict_do_update(
        index_elements=[release_key, release_spec, release_batch],
        set_={"released_at": sa.func.greatest(release_at, statement.excluded.released_at)},
    )


async def release_keys(conn: AsyncConnection, keys: list[BuildRelease], at: datetime | None = None) -> None:
    if keys:
        await conn.execute(
            release_statement(at),
            [
                {"batch_id": key.batch, "input_key": key.key, "spec_sha256": key.spec, "lease_expired": key.expired_at}
                for key in sorted(keys, key=lambda key: (key.key, key.spec, key.batch))
            ],
        )


@dataclass(frozen=True)
class QueueChange:
    key: str
    state: str
    parent: str | None = None
    token: UUID | None = None


async def queue_changes(
    conn: AsyncConnection,
    batch: UUID,
    kind: str,
    changes: list[QueueChange],
    *,
    at: datetime | None = None,
) -> None:
    if changes:
        await conn.execute(
            action_events.insert().values(at=sa.func.coalesce(sa.literal(at, ts), sa.func.statement_timestamp())),
            [
                {
                    "batch_id": batch,
                    "action_key": row.key,
                    "kind": kind,
                    "left_state": row.state,
                    "parent_key": row.parent,
                    "attempt_token": row.token,
                }
                for row in changes
            ],
        )


def expired_spans(cutoff: sa.ColumnElement[datetime]) -> sa.Delete:
    process = fleet_spans.alias("process_epoch")
    owner = sa.func.split_part(span_kind, SPAN_SEPARATOR, 2, type_=string)
    retained = sa.exists(
        sa.select(sa.literal(1))
        .select_from(process)
        .where(
            process.c.kind == COORDINATOR_EPOCH,
            process.c.worker == owner,
            process.c.ended_at >= cutoff,
        )
        .correlate(fleet_spans)
    )
    return fleet_spans.delete().where(
        span_start < cutoff,
        sa.or_(span_end < cutoff, sa.and_(span_end.is_(None), ~retained)),
    )


async def sweep(conn: AsyncConnection, retention_hours: int) -> None:
    cutoff = sa.func.now() - timedelta(hours=retention_hours)
    await conn.execute(build_releases.delete().where(release_at < cutoff))
    await conn.execute(expired_spans(cutoff))


async def store_inline(conn: AsyncConnection, batch: UUID, inline: list[InlineBlob]) -> None:
    if inline:
        await conn.execute(
            batch_blobs.insert(),
            [{"batch_id": batch, "sha256": blob.sha256, "content": bytes.fromhex(blob.hex)} for blob in inline],
        )


class OverdueBatch(BaseModel):
    id: UUID
    deadline_s: float | None
    elapsed_s: float
    global_due: bool
    failure: str | None


_batch_global_due = batch_created < sa.func.now() - sa.bindparam("limit", type_=sa.Interval())
OVERDUE_BATCHES = sa.select(
    batch_id,
    sa.extract("epoch", batch_deadline - batch_created).label("deadline_s"),
    sa.extract("epoch", sa.func.now() - batch_created).label("elapsed_s"),
    _batch_global_due.label("global_due"),
    batch_failure,
).where(
    batch_state == sa.literal("running", literal_execute=True),
    batch_mark.is_distinct_from(CALL_BATCH_MARK),
    sa.or_(_batch_global_due, batch_deadline <= sa.func.now()),
)


async def overdue_batches(conn: AsyncConnection, limit: timedelta) -> list[OverdueBatch]:
    rows = await conn.execute(OVERDUE_BATCHES, {"limit": limit})
    return [OverdueBatch.model_validate(row) for row in rows.mappings()]


BATCH_FAILURE = sa.select(batch_failure).where(batch_id == sa.bindparam("batch_id", type_=uuid))


class DeadlineSnapshot(BaseModel):
    waiting: int
    ready: int
    running: int
    first_claim_s: float | None


# Keep the worker kinds literal so the leased_at partial index can serve a generic plan.
_successful_claim = sa.and_(
    attempt_kind.in_(tuple(sa.literal(kind, literal_execute=True) for kind in ("ordinary", "check"))),
    sa.or_(attempt_outcome.is_(None), attempt_outcome.not_in(("give_back", "unheld"))),
)
_first_claim = (
    sa.select(sa.func.min(attempt_leased))
    .where(attempt_batch == batch_id, _successful_claim)
    .correlate(batches)
    .scalar_subquery()
)
_unfinished_counts = (
    sa.select(
        sa.func.count().filter(action_state == "waiting").label("waiting"),
        sa.func.count().filter(action_state == "ready").label("ready"),
        sa.func.count().filter(action_state == "running").label("running"),
    )
    .where(
        action_batch == batch_id,
        action_state.in_(tuple(sa.literal(state, literal_execute=True) for state in ("waiting", "ready", "running"))),
    )
    .correlate(batches)
    .lateral()
)
DEADLINE_SNAPSHOT = (
    sa.select(
        _unfinished_counts.c.waiting,
        _unfinished_counts.c.ready,
        _unfinished_counts.c.running,
        sa.extract("epoch", _first_claim - batch_created).label("first_claim_s"),
    )
    .select_from(batches.join(_unfinished_counts, sa.true()))
    .where(
        batch_id == sa.bindparam("batch_id", type_=uuid),
        batch_state == "running",
        batch_failure.is_(None),
        _unfinished_counts.c.waiting + _unfinished_counts.c.ready + _unfinished_counts.c.running > 0,
    )
)
CLAIMED_WITHIN = sa.select(
    sa.exists().where(
        attempt_leased > sa.func.now() - sa.bindparam("window", type_=sa.Interval()),
        attempt_key.not_in(CALL_ACTIONS),
        _successful_claim,
    )
)


async def deadline_snapshot(conn: AsyncConnection, batch: UUID) -> DeadlineSnapshot | None:
    row = (await conn.execute(DEADLINE_SNAPSHOT, {"batch_id": batch})).mappings().one_or_none()
    return None if row is None else DeadlineSnapshot.model_validate(row)


async def claimed_within(conn: AsyncConnection, window: timedelta) -> bool:
    return bool(await conn.scalar(CLAIMED_WITHIN, {"window": window}))


def store_batch(
    batch: UUID,
    profile: str,
    max_heap_mb: int | None,
    priority: int,
    ahead_cap: int | None,
    checkout: str | None,
    mark: str | None,
    *,
    fail_fast: bool,
    running: bool,
    deadline: timedelta | None = None,
) -> ReturningInsert[tuple[UUID]]:
    statement = (
        insert(batches)
        .values(
            id=batch,
            created_at=sa.func.now(),
            state="running" if running else "done",
            profile=profile,
            max_heap_mb=max_heap_mb,
            priority=priority,
            ahead_cap=ahead_cap,
            checkout=checkout,
            check_mark=mark,
            fail_fast=fail_fast,
            ended_at=None if running else sa.func.now(),
        )
        .on_conflict_do_nothing(index_elements=[batch_id])
        .returning(batch_id)
    )
    if deadline is not None:
        statement = statement.values(deadline_at=sa.func.now() + deadline)
    return statement


@dataclass(frozen=True)
class FleetSpan:
    host: str
    worker: str | None
    tiers: tuple[str, ...] | None
    rank: int
    state: str
    started: datetime
    ended: datetime | None = None
    kind: str = "ordinary"


@dataclass(frozen=True)
class ProcessEpoch:
    process_id: UUID
    started: datetime

    def span(self) -> FleetSpan:
        return FleetSpan(
            "coordinator", str(self.process_id), None, 0, "running", self.started, self.started, COORDINATOR_EPOCH
        )


def epoch_update(epoch: ProcessEpoch, through: datetime, *, stopping: bool) -> Update:
    return (
        fleet_spans.update()
        .where(
            span_kind == COORDINATOR_EPOCH,
            span_start == epoch.started,
            span_worker == str(epoch.process_id),
        )
        .values(ended_at=through, state="stopped" if stopping else "running")
    )


async def write_spans(conn: AsyncConnection, opened: list[FleetSpan], closed: list[FleetSpan]) -> None:
    if opened:
        await conn.execute(
            fleet_spans.insert(),
            [
                {
                    "host": entry.host,
                    "worker": entry.worker,
                    "tiers": entry.tiers,
                    "rank": entry.rank,
                    "state": entry.state,
                    "kind": entry.kind,
                    "started_at": entry.started,
                    "ended_at": entry.ended,
                }
                for entry in opened
            ],
        )
    if closed:
        await conn.execute(
            fleet_spans.update()
            .where(
                span_host == sa.bindparam("host_id"),
                span_worker.is_not_distinct_from(sa.bindparam("worker_id")),
                span_start == sa.bindparam("start"),
                span_state == sa.bindparam("span_state"),
                span_kind == sa.bindparam("span_kind"),
                span_end.is_(None),
            )
            .values(ended_at=sa.bindparam("end")),
            [
                {
                    "host_id": entry.host,
                    "worker_id": entry.worker,
                    "start": entry.started,
                    "span_state": entry.state,
                    "span_kind": entry.kind,
                    "end": entry.ended,
                }
                for entry in closed
            ],
        )


async def record_memory_retry(conn: AsyncConnection, batch: UUID, key: str, retry: MemoryAttempt) -> None:
    await conn.execute(
        actions.update()
        .where(action_batch == batch, action_key == key)
        .values(
            display_timings=sa.func.coalesce(action_display_timings, sa.literal({}, JSONB())).op("||")(
                sa.func.jsonb_build_object(sa.cast("memory_retry", string), sa.literal(asdict(retry), JSONB()))
            )
        )
    )


async def set_failure_detail(conn: AsyncConnection, batch: UUID, key: str, detail: str) -> None:
    await conn.execute(actions.update().where(action_batch == batch, action_key == key).values(failure_detail=detail))


def proof_source_display(
    lease: sa.ColumnElement[str], source: sa.ClauseElement, toolchain_exact: sa.ColumnElement[str]
) -> sa.ColumnElement[JsonValue]:
    return sa.func.jsonb_build_object(
        lease, source, "proof_lease", lease, lease + PROOF_TOOLCHAIN_SUFFIX, toolchain_exact
    )


def set_action_state(
    batch: UUID,
    key: str,
    state: str,
    *,
    preserve_ready: bool,
    proof_attempt: str | None,
) -> Update:
    display_timings = (
        action_display_timings.op("-")(sa.cast("proof_attempt", string))
        if proof_attempt is None
        else sa.func.coalesce(action_display_timings, sa.literal_column("'{}'::jsonb")).op("||")(
            sa.func.jsonb_build_object(sa.cast("proof_attempt", string), sa.cast(proof_attempt, string))
        )
    )
    return (
        actions.update()
        .where(action_batch == batch, action_key == key)
        .values(
            state=state,
            ready_at=action_ready if preserve_ready or state != "waiting" else None,
            display_timings=display_timings,
        )
    )


edge_batch = sa.column("batch_id", uuid)
edge_child = sa.column("input_key", string)
edge_parent = sa.column("parent_key", string)
edges = sa.table("edges", edge_batch, edge_child, edge_parent)

_insert_edge_rows = (
    sa.func.unnest(
        sa.bindparam("input_key", type_=sa.ARRAY(string)),
        sa.bindparam("parent_key", type_=sa.ARRAY(string)),
    )
    .table_valued(edge_child.name, edge_parent.name)
    .render_derived()
)
INSERT_BATCH_EDGES = edges.insert().from_select(
    [edge_batch, edge_child, edge_parent],
    sa.select(_insert_batch_id, *_insert_edge_rows.c),
)


@dataclass(frozen=True)
class BatchEdgeRows:
    batch_id: UUID
    input_key: list[str]
    parent_key: list[str]


async def add_edge(conn: AsyncConnection, batch: UUID, child: str, parent: str) -> None:
    added = (
        insert(edges)
        .values(batch_id=batch, input_key=child, parent_key=parent)
        .on_conflict_do_nothing()
        .returning(
            edge_batch,
            edge_child,
            edge_parent,
        )
        .cte("added")
    )
    await conn.execute(
        action_events.insert().from_select(
            ["batch_id", "action_key", "at", "kind", "left_state", "parent_key"],
            sa.select(
                sa.column("batch_id", uuid),
                sa.column("input_key", string),
                sa.func.statement_timestamp(),
                sa.literal("edge_added"),
                sa.literal("running"),
                sa.column("parent_key", string),
            ).select_from(added),
        )
    )
