"""Durable calls, using ordinary batches for retention and leases for host room."""

import asyncio
from collections import Counter
from collections.abc import AsyncIterator, Awaitable, Callable, Iterable
from contextlib import AbstractContextManager
from dataclasses import dataclass, replace
from datetime import UTC, datetime, timedelta
from hashlib import sha256
from time import monotonic
from typing import Literal
from uuid import UUID, uuid4, uuid5

from pydantic import BaseModel, TypeAdapter, ValidationError
from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine

from remote_exec.call_work import CallClaim, ClaimTrace, EditDecline, PreparationUpdate, theory_key
from remote_exec.formats import ProofSource, WorkerKind, action_cache_key

from . import call_queries as q
from . import records as r
from . import sql
from .build_scan import BuildScan
from .call_notifications import CallNotifications, CallWaiter, ReadyCall
from .call_placement import CALL_HOLD, CallPlacement
from .call_protocol import (
    BatchState,
    CallError,
    CallFinish,
    CallFrame,
    CallId,
    CallRequest,
    CallTail,
    Collected,
    EditBuild,
    EditPointReady,
    EditPublication,
    EditRequest,
    EditResult,
    FollowFrame,
    Outcome,
    PinRelease,
    SubmitTiming,
    TheoryNotStored,
    TheoryReady,
)
from .call_state import CallAnchor, CallControl, CallStatus, EditScan, StoredEditReceipt
from .call_timing import ClaimAdmissionTimer, EditSubmitTimer, PendingClaimTimings
from .database import BatchTurns
from .holds import Holds
from .hosts import HostLease, HostTracker
from .locality import edit_key
from .models import HostReport, QueueCounts, Settings
from .producers import ProducerUnavailable, RunProducers

__all__ = ["CallCoordinator", "CallMetrics", "EditBuildRelease"]

_NAMESPACE = UUID("814277ba-db71-4e7b-8d55-5cc05848cc47")
_probe_wait = timedelta(seconds=60)
_probe_publication_failed = "the edit check could not publish its probe points"
_count = TypeAdapter(int)
_ids = TypeAdapter(list[UUID])
_bytes = TypeAdapter(bytes)
_time = TypeAdapter(datetime)
_token = TypeAdapter(UUID | None)
_proof_source = TypeAdapter(ProofSource)
_publication = TypeAdapter(EditPublication)


def _ms(start: float, end: float) -> int:
    return round((end - start) * 1000)


@dataclass(frozen=True)
class EditBuildRelease:
    build: EditBuild
    lease: UUID
    publication: TheoryReady | None = None
    proof_source: ProofSource | None = None


class _Call(CallStatus):
    call_id: UUID
    request_sha: str
    created_at: datetime

    @property
    def claimable(self) -> bool:
        return self.state == "running" and self.control.pending and not self.control.producer_wait

    @property
    def carrier(self) -> str:
        return r.EDIT_CALL_ACTION if self.control.edit else r.CALL_ACTION

    def edit_build_release(self, build: EditBuild | None, token: UUID) -> EditBuildRelease | None:
        if build is None:
            return None
        publication = self.control.publication
        receipt = self.control.edit_receipt
        if isinstance(publication, TheoryReady) and receipt is not None:
            return EditBuildRelease(build, token, publication, ProofSource(receipt.file, publication.proof_deps))
        return EditBuildRelease(build, token)

    def claim_trace(self, request: CallRequest | EditRequest, leased: datetime) -> ClaimTrace:
        edit = request if isinstance(request, EditRequest) else None
        file = None if edit is None else theory_key(edit.theory, edit.checkout)
        return ClaimTrace.observe(
            str(self.call_id),
            self.ready_at,
            leased,
            file,
            recheck=edit is not None and edit.prepare == "true",
            created=self.created_at if edit is not None else None,
        )

    def saver_hold_end(self, claimed_at: datetime) -> datetime:
        if self.control.target is None:
            return self.ready_at
        deadline = self.ready_at + CALL_HOLD
        return max(self.ready_at, min(claimed_at, deadline, self.control.saver_released_at or deadline))

    def join(self, digest: str) -> CallId:
        if self.request_sha != digest:
            raise CallError("invocation_conflict", 409)
        return CallId(call_id=self.call_id)


class _PageRow(BaseModel):
    cursor: int | None
    attempt_token: UUID | None
    seq: int | None
    content: bytes | None


@dataclass(frozen=True)
class _Page:
    tail: CallTail
    frames: list[FollowFrame]
    edit_pending: bool


class _Ready(BaseModel):
    rank: int
    ready_at: datetime
    call_id: UUID
    control: CallControl | None = None


@dataclass(frozen=True)
class _ClaimPage:
    host: str
    checks_only: bool
    accept_edits: bool
    accept_goal_differences: bool
    rank: int
    ready_at: datetime
    call_id: UUID

    def accepts(self, control: CallControl) -> bool:
        return not control.edit or (
            self.accept_edits and (not control.goal_differences or self.accept_goal_differences)
        )


class _OutcomeCount(BaseModel):
    outcome: Outcome
    off_host: bool
    count: int


class _WorkCounts(BaseModel):
    ready: int
    running: int


class _EditMetric(BaseModel):
    receipt: StoredEditReceipt
    publication: EditPublication | None
    off_host: bool


class CallMetrics(BaseModel):
    on_host: int = 0
    off_host: int = 0
    replayed: int = 0
    stale_handle: int = 0
    stale_submissions: int = 0
    failed: int = 0
    cancelled: int = 0
    result_rows: int
    edit_on_host: int = 0
    edit_off_host: int = 0
    edit_declined: dict[EditDecline, int] = {}
    edit_executions: int = 0
    edit_phases_ms: dict[str, int] = {}


@dataclass(frozen=True)
class _Key:
    call_id: UUID


@dataclass(frozen=True)
class _ProofClaim(_Key):
    worker: str


@dataclass(frozen=True)
class _RequestKey(_Key):
    request_sha: str


@dataclass(frozen=True)
class _RequestWrite(_RequestKey):
    request: bytes


@dataclass(frozen=True)
class _AnchorKey:
    token: UUID
    action: str
    source: str


@dataclass(frozen=True)
class _SourceWrite(_AnchorKey):
    source_batch: UUID
    toolchain_exact: str | None


@dataclass(frozen=True)
class _ControlWrite(_Key):
    control: str


@dataclass(frozen=True)
class _CarrierWrite(_RequestKey):
    control: str
    carrier: str
    theory: str


@dataclass(frozen=True)
class _AttemptKey(_Key):
    token: UUID


@dataclass(frozen=True)
class _FrameKey(_AttemptKey):
    seq: int


@dataclass(frozen=True)
class _FrameWrite(_FrameKey):
    cursor: int
    content: bytes


@dataclass(frozen=True)
class _Follow(_Key):
    cursor: int


@dataclass(frozen=True)
class _StateWrite(_Key):
    state: BatchState
    failure: str | None


class CallCoordinator:
    def __init__(
        self,
        engine: AsyncEngine,
        settings: Settings,
        hosts: HostTracker,
        holds: Holds,
        turns: BatchTurns,
        clock: Callable[[], datetime],
        room_released: Callable[[UUID, bool], None],
        rollback_grant: Callable[[UUID], None],
        ordinary_allowed: Callable[[r.ClaimReading, int], bool],
        producers: RunProducers,
        edit_settled: Callable[[UUID, EditBuildRelease], Awaitable[None]],
    ) -> None:
        self._engine = engine
        self._settings = settings
        self._hosts = hosts
        self._turns = turns
        self._clock = clock
        self._room_released = room_released
        self._edit_settled = edit_settled
        self._rollback_grant = rollback_grant
        self._placement = CallPlacement(hosts, holds, clock, ordinary_allowed)
        self._producers = producers
        self._notifications = CallNotifications(engine, self._placement)
        self.build_scan = BuildScan(engine, self._notifications)
        self._claim_timings = PendingClaimTimings()
        self._stale_submissions = 0
        self._edit_rejections: Counter[EditDecline] = Counter()

    async def listen(self) -> None:
        await self._notifications.listen()

    def waiting(
        self,
        report: HostReport,
        worker: str,
        kind: WorkerKind,
        *,
        accept_edits: bool,
        accept_goal_differences: bool,
    ) -> AbstractContextManager[CallWaiter]:
        return self._notifications.waiting(
            report,
            worker,
            kind,
            accept_edits=accept_edits,
            accept_goal_differences=accept_goal_differences,
        )

    @staticmethod
    def _parse(text: str) -> CallRequest | EditRequest:
        return EditRequest.parse(text) if text.startswith("holbuild-edit-check-v1\n") else CallRequest.parse(text)

    async def submit(self, text: str) -> CallId:
        try:
            return await self._submit(self._parse(text))
        except CallError as error:
            if str(error) == "stale_handle":
                self._stale_submissions += 1
            elif str(error) in EditDecline:
                self._edit_rejections[EditDecline(str(error))] += 1
            raise

    async def _submit(self, request: CallRequest | EditRequest) -> CallId:
        call_id = uuid5(_NAMESPACE, request.invocation)
        body = request.text.encode()
        digest = sha256(body).hexdigest()
        producer_wait = bool(request.producer_inputs())
        started = monotonic()
        async with self._turns.enter(call_id), self._engine.begin() as conn:
            entered = monotonic()
            if (existing := await self._read(conn, call_id)) is not None:
                return existing.join(digest)
            anchor = await self._anchor(conn, request)
            if anchor.probe_status == "failed":
                raise CallError("probe_publication_failed", 409)
            if (
                await conn.scalar(
                    r.store_batch(
                        call_id,
                        "call",
                        None,
                        0,
                        None,
                        None,
                        q.ACTIVE,
                        fail_fast=False,
                        running=True,
                    )
                )
                is None
            ):
                existing = await self._read(conn, call_id)
                if existing is None:
                    raise CallError("invocation_conflict", 409)
                return existing.join(digest)
            await conn.execute(q.PUT_REQUEST, vars(_RequestWrite(call_id, digest, body)))
            submit_timer = await self._create_carrier(
                conn, call_id, request, digest, anchor, producer_wait=producer_wait
            )
            written = monotonic()
        committed = monotonic()
        if submit_timer is not None:
            submit_timer.submitted(call_id)
        if producer_wait:
            await self.release_producers(call_id)
        timing = SubmitTiming(
            turn_ms=_ms(started, entered),
            write_ms=_ms(entered, written),
            commit_ms=_ms(written, committed),
            producers_ms=_ms(committed, monotonic()),
        )
        return CallId(call_id=call_id, timing=timing)

    async def _create_carrier(
        self,
        conn: AsyncConnection,
        call_id: UUID,
        request: CallRequest | EditRequest,
        digest: str,
        anchor: CallAnchor,
        *,
        producer_wait: bool,
    ) -> EditSubmitTimer | None:
        # A waiting carrier supplies the lease foreign key. It has no release edge or ordinary claim.
        edit = isinstance(request, EditRequest)
        control = CallControl(
            target=anchor.host,
            producer_wait=producer_wait,
            edit=edit,
            goal_differences=edit and request.goal_differences == "true",
            edit_seed=anchor if edit else None,
            probe_source=anchor.probe_source,
            point_ready=anchor.point_ready,
        )
        carrier = r.EDIT_CALL_ACTION if edit else r.CALL_ACTION
        theory = request.theory if edit else "call"
        # ready_at is PostgreSQL's statement timestamp inside CREATE_CARRIER.
        # The full insert timer also includes the time before PostgreSQL receives it.
        submit_timer = EditSubmitTimer() if edit else None
        ready_at = _time.validate_python(
            await conn.scalar(
                q.CREATE_CARRIER, vars(_CarrierWrite(call_id, digest, control.model_dump_json(), carrier, theory))
            )
        )
        if submit_timer is not None:
            submit_timer.carrier_inserted(ready_at)
        refusal = await self._edit_refusal(conn, control) if edit else None
        if submit_timer is not None:
            submit_timer.refusal_checked()
        if refusal is not None:
            call = await self._locked(conn, call_id)
            await self._refuse_edit(conn, call, refusal)
        elif not producer_wait:
            await self._notify_ready(conn, call_id, control, ready_at=ready_at)
        if submit_timer is not None:
            submit_timer.branch_finished(refused=refusal is not None)
        return submit_timer

    async def release_producers(self, call_id: UUID | None = None) -> None:
        query = q.PRODUCER_WAITERS if call_id is None else q.PRODUCER_WAITERS.where(r.batch_id == call_id)
        async with self._engine.connect() as conn:
            waiting = _ids.validate_python(list((await conn.scalars(query)).all()))
        for key in waiting:
            await self._resolve_producers(key)

    async def _resolve_producers(self, call_id: UUID) -> None:
        async with self._engine.connect() as conn:
            call = await self._read(conn, call_id)
            if call is None or call.state != "running" or not call.control.producer_wait:
                return
            request = await self._request(conn, call)
        try:
            if not isinstance(request, CallRequest):
                raise ValueError("edit checks do not have producer files")
            digests = await self._producers.resolve(request.producer_inputs())
        except ProducerUnavailable:
            async with self._turns.enter(call_id), self._engine.begin() as conn:
                call = await self._read(conn, call_id, lock=True)
                if call is not None and call.state == "running" and call.control.producer_wait:
                    await self._end(conn, call, "failed", "unavailable")
            return
        if digests is None:
            return
        body = request.resolved_text(digests).encode()
        digest = sha256(body).hexdigest()
        async with self._turns.enter(call_id), self._engine.begin() as conn:
            call = await self._read(conn, call_id, lock=True)
            if call is None or call.state != "running" or not call.control.producer_wait:
                return
            await conn.execute(q.PUT_REQUEST, vars(_RequestWrite(call_id, digest, body)))
            call.control.producer_wait = False
            call.control.resolved_sha = digest
            await self._save(conn, call, reset_hold=True)
            await self._notify_ready(conn, call_id, call.control, ready_at=call.ready_at)

    @staticmethod
    async def _request(conn: AsyncConnection, call: _Call) -> CallRequest | EditRequest:
        digest = call.control.resolved_sha or call.request_sha
        body = _bytes.validate_python(await conn.scalar(q.READ_REQUEST, vars(_RequestKey(call.call_id, digest))))
        return CallCoordinator._parse(body.decode())

    @staticmethod
    async def record_source(
        conn: AsyncConnection,
        batch_id: UUID,
        token: UUID,
        input_key: str,
        source: ProofSource,
        toolchain_exact: str | None,
    ) -> None:
        key = _SourceWrite(token, input_key, _proof_source.dump_json(source).decode(), batch_id, toolchain_exact)
        await conn.execute(q.STORE_SOURCE, vars(key))

    @staticmethod
    async def _anchor(conn: AsyncConnection, request: CallRequest | EditRequest) -> CallAnchor:
        if isinstance(request, EditRequest):
            return await CallCoordinator._edit_anchor(conn, request)
        request.validate_identity()
        identity = request.identity
        source = ProofSource(request.source, request.deps)
        key = _AnchorKey(identity.attempt, identity.action, _proof_source.dump_json(source).decode())
        saved = request.saved
        binding = dict(
            vars(key),
            checkout=request.checkout,
            scan=request.scan_point,
            point=None if saved is None else saved.point,
            generation=None if saved is None else saved.gen,
        )
        row = (await conn.execute(q.FIND_ANCHOR, binding)).mappings().first()
        if row is None:
            row = (await conn.execute(q.FIND_EDIT_ANCHOR, binding)).mappings().first()
        if row is None:
            raise CallError("stale_handle", 409)
        return CallAnchor.model_validate(row)

    @staticmethod
    async def _edit_anchor(conn: AsyncConnection, request: EditRequest) -> CallAnchor:
        key = dict(token=request.attempt, action=request.action, theory=request.theory)
        seed = (await conn.execute(q.FIND_EDIT_SEED, key)).mappings().first()
        if seed is None:
            seed = (await conn.execute(q.FIND_EDIT_PREDECESSOR, key)).mappings().first()
        if seed is None:
            raise CallError(EditDecline.STALE_SEED, 409)
        anchor = CallAnchor.model_validate(seed)
        if anchor.checkout != request.checkout or (anchor.record is not None and anchor.record != request.record):
            raise CallError(EditDecline.WRONG_CHECKOUT, 409)
        return anchor

    @staticmethod
    async def _lock(conn: AsyncConnection, call_id: UUID) -> bool:
        return await conn.scalar(q.LOCK_CALL, vars(_Key(call_id))) is not None

    @staticmethod
    async def _read(conn: AsyncConnection, call_id: UUID, *, lock: bool = False) -> _Call | None:
        if lock and not await CallCoordinator._lock(conn, call_id):
            return None
        row = (await conn.execute(q.READ_CALL, vars(_Key(call_id)))).mappings().first()
        return None if row is None else _Call.model_validate(row)

    async def _locked(self, conn: AsyncConnection, call_id: UUID) -> _Call:
        call = await self._read(conn, call_id, lock=True)
        if call is None:
            raise CallError("unknown_call", 404)
        return call

    async def claim(
        self,
        report: HostReport,
        tiers: list[str],
        worker: str,
        kind: WorkerKind,
        disconnected: Callable[[], Awaitable[bool]],
        *,
        accept_edits: bool = False,
        accept_goal_differences: bool = False,
    ) -> CallClaim | None:
        host = report.id
        if (
            q.TIER not in tiers
            or report.memory_short is None
            or not self._placement.worker_available(host, worker, kind)
        ):
            return None
        reading = r.ClaimReading(host, report.rank, tiers, self._clock(), report.mem_available)
        cursor = _Ready(rank=0, ready_at=datetime.min.replace(tzinfo=UTC), call_id=UUID(int=0))
        timer = ClaimAdmissionTimer()
        while not await disconnected():
            scan = _ClaimPage(
                host,
                kind == "check",
                accept_edits,
                accept_goal_differences,
                cursor.rank,
                cursor.ready_at,
                cursor.call_id,
            )
            timer.begin_scan()
            async with self._engine.connect() as conn:
                timer.scan_connected()
                ready = await conn.execute(q.CALLS_READY, vars(scan))
                page = [_Ready.model_validate(row) for row in ready.mappings()]
            timer.scan_finished()
            if not page:
                return None
            for cursor in page:
                if await disconnected():
                    return None
                claim = await self._grant(cursor, reading, worker, report, kind, disconnected, timer, scan)
                if claim is not None:
                    return claim
        return None

    async def _grant(
        self,
        candidate: _Ready,
        reading: r.ClaimReading,
        worker: str,
        report: HostReport,
        kind: WorkerKind,
        disconnected: Callable[[], Awaitable[bool]],
        timer: ClaimAdmissionTimer,
        scan: _ClaimPage,
    ) -> CallClaim | None:
        call_id = candidate.call_id
        if candidate.control is not None:
            if not self._placement.has_memory(report, kind):
                return None
            offer = self._placement.proof_offer(
                call_id,
                candidate.control,
                candidate.ready_at,
                report,
                kind,
                self._clock(),
            )
            if not offer.allowed and not offer.changed:
                return None
        token = uuid4()
        try:
            timer.begin_candidate()
            async with self._turns.enter(call_id):
                timer.turn_acquired()
                async with self._engine.connect() as conn:
                    async with conn.begin():
                        timer.grant_connected()
                        locked = await self._lock(conn, call_id)
                        timer.row_locked()
                        claim = (
                            await self._place(
                                conn, call_id, token, reading, worker, report, kind, disconnected, timer, scan
                            )
                            if locked
                            else None
                        )
                        timer.commit_started()
                    self._claim_timings.record(token, timer.committed())
        except BaseException:
            self._rollback_grant(token)
            raise
        pending = self._hosts.pending.pop(token, None)
        if claim is None or pending is None:
            timer.candidate_skipped()
            return None
        self._hosts.lease(token, pending)
        return claim

    async def _place(
        self,
        conn: AsyncConnection,
        call_id: UUID,
        token: UUID,
        reading: r.ClaimReading,
        worker: str,
        report: HostReport,
        kind: WorkerKind,
        disconnected: Callable[[], Awaitable[bool]],
        timer: ClaimAdmissionTimer,
        scan: _ClaimPage,
    ) -> CallClaim | None:
        call = await self._read(conn, call_id)
        if call is None or not call.claimable or not scan.accepts(call.control) or await disconnected():
            return None
        refused = call.control.refused
        released = call.control.released
        claim = None
        if await self._offered(conn, call, report, worker, kind):
            claim = await self._claim_offered(conn, call, token, reading, worker, report, kind, disconnected, timer)
        if (
            claim is None
            and call.claimable
            and ((not refused and call.control.refused) or (not released and call.control.released))
        ):
            await self._notify_ready(conn, call_id, call.control)
        return claim

    async def _claim_offered(
        self,
        conn: AsyncConnection,
        call: _Call,
        token: UUID,
        reading: r.ClaimReading,
        worker: str,
        report: HostReport,
        kind: WorkerKind,
        disconnected: Callable[[], Awaitable[bool]],
        timer: ClaimAdmissionTimer,
    ) -> CallClaim | None:
        request = await self._request(conn, call)
        anchor = await self._claim_anchor(conn, call, request)
        if anchor is None:
            return None
        if (
            (
                not call.control.edit
                and anchor.probe_source is None
                and not await self._placement.fits_packing(conn, reading, kind)
            )
            or await disconnected()
            or (not call.control.edit and not self._placement.worker_available(report.id, worker, kind))
        ):
            return None

        if call.control.edit and not await self._offered(conn, call, report, worker, kind):
            return None
        return await self._lease_call(conn, call, token, reading, worker, kind, request, anchor, timer)

    async def _lease_call(
        self,
        conn: AsyncConnection,
        call: _Call,
        token: UUID,
        reading: r.ClaimReading,
        worker: str,
        kind: WorkerKind,
        request: CallRequest | EditRequest,
        anchor: CallAnchor,
        timer: ClaimAdmissionTimer,
    ) -> CallClaim | None:
        now = self._clock()
        host = reading.host
        assert host is not None
        call_id = call.call_id
        lease = HostLease(
            host,
            worker,
            reading.tiers,
            saver=anchor.host,
            kind=kind,
            expires_at=now + timedelta(seconds=self._settings.lease_seconds),
        )
        room = self._hosts.admit(token, lease, now)
        if not room.allowed:
            return None

        off_host = anchor.off_host(host, edit=call.control.edit)
        edit = isinstance(request, EditRequest)
        grant = r.Grant(
            token,
            call_id,
            call.carrier,
            call.request_sha,
            "run",
            worker,
            reading,
            call.ready_at,
            False,
            edit_key(request.theory, request.checkout) if edit else None,
            None,
            anchor.host,
            "off_host" if off_host else "on_target",
            room.observation,
            kind,
        )
        leased_at = await self._save_grant(conn, call, grant, timer)
        return CallClaim(
            call_id=call_id,
            attempt_token=token,
            source_attempt=request.attempt,
            source_spec_sha256=anchor.spec,
            request=request.worker_text(),
            lease_s=self._settings.lease_seconds,
            off_host=off_host,
            max_heap_mb=anchor.max_heap_mb,
            wall_s=request.wall_s,
            checkout=anchor.checkout,
            previous_source=anchor.previous_source if edit else None,
            local_spec=anchor.probe_source is not None,
            trace=call.claim_trace(request, leased_at),
            goal_differences=call.control.goal_differences,
        )

    async def _save_grant(
        self, conn: AsyncConnection, call: _Call, grant: r.Grant, timer: ClaimAdmissionTimer
    ) -> datetime:
        if call.control.edit:
            result = await conn.execute(q.LAST_CLAIM, vars(_Key(call.call_id)))
        else:
            result = await conn.execute(q.PROOF_CLAIM, vars(_ProofClaim(call.call_id, grant.worker)))
        call.control.saver_hold_end_at = call.saver_hold_end(result.scalar_one())
        leased_at = await r.record_grant(conn, grant, self._settings.lease_seconds)
        if call.control.edit:
            call.control.claim_timings[grant.token] = timer.lease_written()
        call.control.latest = grant.token
        call.control.off_host = grant.dispatch == "off_host"
        call.control.pending = False
        call.control.refused = False
        await self._save(conn, call)
        timer.control_saved()
        return leased_at

    async def _edit_expired(self, conn: AsyncConnection, call: _Call) -> bool:
        if not call.control.edit or self._clock() < call.ready_at + CALL_HOLD:
            return False
        await self._refuse_edit(conn, call, "target_claim_timeout")
        return True

    async def _edit_refusal(self, conn: AsyncConnection, control: CallControl) -> str | None:
        reason = self._placement.edit_unavailable(control)
        if reason is not None and control.target is not None and await self._notifications.has_other_listener(conn):
            return None
        return reason

    async def _offered(
        self,
        conn: AsyncConnection,
        call: _Call,
        report: HostReport,
        worker: str,
        kind: WorkerKind,
    ) -> bool:
        available = self._placement.worker_available(report.id, worker, kind)
        if call.control.edit:
            if call.control.target != report.id or await self._edit_expired(conn, call):
                return False
            if available and self._placement.has_memory(report, kind, edit=True):
                return True
            if (reason := await self._edit_refusal(conn, call.control)) is not None:
                await self._refuse_edit(conn, call, reason)
            return False
        if not available:
            return False
        if not self._placement.has_memory(report, kind):
            if report.id == call.control.target and not call.control.refused:
                call.control.refused = True
                call.control.record_saver_release(self._clock())
                await self._save(conn, call)
            return False
        offer = self._placement.proof_offer(call.call_id, call.control, call.ready_at, report, kind, self._clock())
        if offer.changed:
            await self._save(conn, call)
        return offer.allowed

    async def _claim_anchor(
        self, conn: AsyncConnection, call: _Call, request: CallRequest | EditRequest
    ) -> CallAnchor | None:
        try:
            anchor = call.control.edit_seed or await self._anchor(conn, request)
        except CallError:
            await self._end(conn, call, "failed", "stale_handle")
            return None
        if anchor.probe_status == "failed":
            await self._end(conn, call, "failed", "unavailable", detail=_probe_publication_failed)
        if anchor.probe_status in ("failed", "pending"):
            return None
        return anchor

    async def _save(self, conn: AsyncConnection, call: _Call, *, reset_hold: bool = False) -> None:
        if reset_hold:
            call.control.released = False
        self._claim_timings.attach(call.control.claim_timings)
        values = vars(_ControlWrite(call.call_id, call.control.model_dump_json()))
        if reset_hold:
            call.ready_at = _time.validate_python(await conn.scalar(q.REQUEUE, values))
        else:
            await conn.execute(q.SET_CONTROL, values)

    @staticmethod
    async def _notify(conn: AsyncConnection, call_id: UUID) -> None:
        await conn.execute(q.NOTIFY, vars(_Key(call_id)))

    @staticmethod
    async def _notify_ready(
        conn: AsyncConnection,
        call_id: UUID,
        control: CallControl,
        *,
        ready_at: datetime | None = None,
    ) -> None:
        deadline = None if ready_at is None or control.refused or control.released else ready_at + CALL_HOLD
        pinned = control.probe_source is not None
        if control.target is not None and (control.edit or pinned or deadline is not None):
            ready = ReadyCall(
                host=control.target,
                call_id=call_id,
                goal_differences=control.goal_differences,
                edit=control.edit,
                hold_until=None if control.edit or pinned else deadline,
                ordinary_only=pinned and control.refused,
            )
            await conn.execute(q.NOTIFY_READY, {"payload": ready.model_dump_json()})
        elif not control.edit:
            await conn.execute(q.NOTIFY_READY)

    async def _refuse_edit(self, conn: AsyncConnection, call: _Call, reason: str) -> None:
        now = self._clock()
        call.control.record_saver_release(now)
        if call.control.saver_hold_end_at is None:
            call.control.saver_hold_end_at = call.saver_hold_end(now)
        await self._end(conn, call, "failed", "unavailable", detail=reason)

    @staticmethod
    async def _ensure_current_edit_attempt(conn: AsyncConnection, call: _Call, token: UUID) -> None:
        if (
            call.control.latest != token
            or call.control.pending
            or call.state != "running"
            or call.control.cancel_requested
            or await conn.scalar(q.LEASE_CURRENT, vars(_AttemptKey(call.call_id, token))) is None
        ):
            raise CallError("lease_revoked", 409)

    async def append(self, call_id: UUID, token: UUID, seq: int, frame: CallFrame) -> int:
        key = _FrameKey(call_id, token, seq)
        async with self._turns.enter(call_id), self._engine.begin() as conn:
            call = await self._locked(conn, call_id)
            self._ensure_uncollected(call)
            existing = (await conn.execute(q.FRAME_CURSOR, vars(key))).tuples().one_or_none()
            if existing is None:
                raise CallError("unknown_call_attempt", 404)
            (previous_cursor,) = existing
            if previous_cursor is not None:
                return previous_cursor
            if call.control.edit:
                await self._ensure_current_edit_attempt(conn, call, token)
                match frame.kind:
                    case "edit-build":
                        await self._register_edit_build(conn, call, token, frame.content)
                        await self._save(conn, call)
                        return 1
                    case "edit-result":
                        await self._accept_edit_verdict(conn, call, token, frame.content)
                    case "edit-failure" | "edit-point-ready" if call.control.edit_receipt is None:
                        self._accept_edit_progress(call, token, frame)
                    case "edit-publication":
                        self._accept_edit_publication(call, frame.content)
                    case "edit-probes-ready":
                        await self._accept_edit_probes(conn, call, frame.content)
                        return call.control.cursor
                    case _:
                        raise CallError("invalid_call_frame", 422)
            elif frame.kind in (
                "edit-result",
                "edit-build",
                "edit-publication",
                "edit-probes-ready",
                "edit-failure",
                "edit-point-ready",
            ):
                raise CallError("invalid_call_frame", 422)
            cursor = call.control.cursor + 1
            await conn.execute(
                q.APPEND_FRAME,
                vars(
                    _FrameWrite(
                        call_id,
                        token,
                        seq,
                        cursor,
                        frame.model_dump_json().encode(),
                    )
                ),
            )
            call.control.cursor = cursor
            await self._save(conn, call)
            await self._notify(conn, call_id)
        return cursor

    async def _accept_edit_verdict(self, conn: AsyncConnection, call: _Call, token: UUID, content: bytes) -> None:
        if call.control.edit_receipt is not None:
            raise CallError("lease_revoked", 409)
        try:
            edit = EditResult.model_validate_json(content)
        except ValidationError as error:
            raise CallError("invalid_edit_result", 422) from error
        request = await self._request(conn, call)
        build = call.control.edit_build
        if (
            not isinstance(request, EditRequest)
            or (edit.file, edit.record, edit.prepare) != (request.file, request.record, request.prepare == "true")
            or (build is not None and edit.action != build.input_key)
            or (edit.handle_lease is not None and (edit.handle_lease != token or build is None))
        ):
            raise CallError("edit_result_mismatch", 422)
        call.control.edit_receipt = StoredEditReceipt(
            verdict=edit.verdict,
            reason=edit.reason,
            action=edit.action,
            file=edit.file,
            record=edit.record,
            prepare=edit.prepare,
            statistics=edit.statistics,
            proof_deps=edit.proof_deps,
            used_state=edit.used_state,
        )

    @staticmethod
    def _accept_edit_progress(call: _Call, token: UUID, frame: CallFrame) -> None:
        if frame.kind == "edit-failure":
            return
        try:
            point = EditPointReady.model_validate_json(frame.content)
            if not point.local_spec:
                return
            handle = point.point()
        except (ValueError, CallError) as error:
            raise CallError("invalid_call_frame", 422) from error
        scan = call.control.edit_scan
        build = call.control.edit_build
        reference = handle.reference
        if (
            scan is None
            or build is None
            or reference is None
            or handle.attempt != token
            or handle.action != build.input_key
            or not handle.matches(scan.file, scan.deps or handle.deps)
        ):
            raise CallError("edit_result_mismatch", 422)
        scan.deps = handle.deps
        scan.ready.add(reference)

    async def _accept_edit_probes(self, conn: AsyncConnection, call: _Call, content: bytes) -> None:
        receipt = call.control.edit_receipt
        if content or receipt is None or receipt.proof_deps is None:
            raise CallError("edit_result_mismatch", 422)
        if not call.control.probes_ready:
            call.control.probes_ready = True
            await self._save(conn, call)
            await conn.execute(q.NOTIFY_READY)

    @staticmethod
    def _accept_edit_publication(call: _Call, content: bytes) -> None:
        try:
            publication = _publication.validate_json(content)
        except ValidationError as error:
            raise CallError("invalid_edit_result", 422) from error
        receipt = call.control.edit_receipt
        if (
            receipt is None
            or receipt.verdict != "passed"
            or receipt.action != publication.action
            or call.control.edit_build is None
            or call.control.publication is not None
        ):
            raise CallError("edit_result_mismatch", 422)
        call.control.publication = publication

    async def _register_edit_build(self, conn: AsyncConnection, call: _Call, token: UUID, content: bytes) -> None:
        try:
            build = EditBuild.model_validate_json(content)
        except ValidationError as error:
            raise CallError("invalid_edit_result", 422) from error
        if call.control.edit_build == build:
            return
        if call.control.edit_build is not None or call.control.edit_receipt is not None:
            raise CallError("edit_result_mismatch", 422)
        key = {"key": build.input_key, "spec": build.spec_sha256}
        if not await conn.scalar(sql.LOCK_KEY, key) or await conn.scalar(sql.KEY_LEASED, key):
            raise CallError(EditDecline.BUILD_IN_FLIGHT, 409)
        request = await self._request(conn, call)
        if not isinstance(request, EditRequest):
            raise CallError("invalid_edit_request", 422)
        await conn.execute(
            q.CREATE_EDIT_BUILD,
            dict(
                call_id=call.call_id,
                theory=request.theory,
                build_key=build.input_key,
                build_ac_key=action_cache_key(build.input_key),
                spec_sha256=build.spec_sha256,
            ),
        )
        await conn.execute(q.REGISTER_EDIT_LEASE, dict(token=token, build_key=build.input_key))
        call.control.edit_build = build
        if request.scan_failures is not None:
            call.control.edit_scan = EditScan(file=request.file)

    @staticmethod
    def _ensure_uncollected(call: _Call) -> None:
        if call.mark == q.COLLECTED:
            raise CallError("call_collected", 410)

    @staticmethod
    def _record_preparation(call: _Call, update: PreparationUpdate) -> bool:
        receipt = call.control.edit_receipt
        if receipt is None or not receipt.prepare or receipt.verdict == "declined":
            return False
        previous = call.control.preparation
        state = update.preparation.state
        now_us = int(datetime.now(UTC).timestamp() * 1_000_000)
        ongoing = state in ("queued", "running")
        if previous is not None and (
            previous.preparation.state in ("finished", "stopped")
            or (ongoing and previous.expires_us is not None and now_us >= previous.expires_us)
            or (ongoing and previous.deadline_us is not None and now_us >= previous.deadline_us)
            or (previous.preparation.state == "running" and state == "queued")
        ):
            return False
        call.control.preparation = update
        return True

    async def preparation(self, call_id: UUID, token: UUID, update: PreparationUpdate) -> None:
        async with self._turns.enter(call_id), self._engine.begin() as conn:
            call = await self._locked(conn, call_id)
            if call.control.latest != token or not self._record_preparation(call, update):
                raise CallError("preparation_report_discarded", 409)
            await self._save(conn, call)

    async def finish(self, call_id: UUID, token: UUID, finish: CallFinish) -> CallTail:
        async with self._turns.enter(call_id), self._engine.begin() as conn:
            call = await self._locked(conn, call_id)
            if call.control.latest != token or call.state != "running":
                return call.tail()
            ended = _token.validate_python(await conn.scalar(q.LEASE_END, vars(_AttemptKey(call_id, token))))
            if ended is None:
                return call.tail()
            build = call.control.edit_build
            if build is not None:
                await self._end_edit_build(conn, call, build, expiry=None)
            if finish.preparation is not None:
                self._record_preparation(call, finish.preparation)
            await self._finish_attempt(conn, call, token, finish)
        self._hosts.refresh_finishing_worker(
            ended,
            self._clock,
            edit=call.control.edit,
            goal_differences=call.control.goal_differences,
        )
        self._room_released(ended, finish.outcome != "memory_refused")
        await self.build_released(call_id, call.edit_build_release(build, token))
        return call.tail()

    async def _end_edit_build(
        self, conn: AsyncConnection, call: _Call, build: EditBuild, expiry: datetime | None
    ) -> None:
        receipt = call.control.edit_receipt
        if receipt is not None and receipt.verdict == "passed" and call.control.publication is None:
            call.control.publication = TheoryNotStored(
                action=build.input_key,
                phases_ms={},
                error="the edit worker stopped before reporting publication",
            )
        params = dict(call_id=call.call_id, build_key=build.input_key)
        if receipt is None:
            await conn.execute(q.DROP_EDIT_BUILD, params)
            call.control.edit_build = None
            call.control.edit_scan = None
        else:
            state = "done" if isinstance(call.control.publication, TheoryReady) else "failed"
            await conn.execute(q.END_EDIT_BUILD, dict(**params, end_state=state))
        await r.release_keys(conn, [r.BuildRelease(call.call_id, build.input_key, build.spec_sha256, expiry)])

    async def build_released(self, call_id: UUID, release: EditBuildRelease | None) -> None:
        if release is not None:
            await self._edit_settled(call_id, release)

    async def _finish_attempt(self, conn: AsyncConnection, call: _Call, token: UUID, finish: CallFinish) -> None:
        if call.control.edit_receipt is not None:
            await self._end_edit(conn, call)
        elif call.control.cancel_requested or finish.outcome == "cancelled":
            await self._end(conn, call, "cancelled", "cancelled")
        elif finish.outcome == "memory_refused":
            await self._memory_refused(conn, call)
        elif finish.outcome == "done" and call.control.edit:
            await self._end(conn, call, "failed", "failed")
        elif finish.outcome == "done":
            call.control.phase_ms = finish.phase_ms
            if finish.replayed:
                outcome: Outcome | None = "replayed"
            elif call.control.off_host:
                outcome = "off_host"
            elif call.control.target is not None:
                outcome = "on_host"
            else:
                outcome = None
            await self._end(conn, call, "done", outcome)
        else:
            await self._end(conn, call, "failed", finish.outcome, detail=finish.detail)
        await r.close_attempts(
            conn,
            [token],
            r.AttemptEnd(
                finish.outcome,
                "none" if finish.outcome == "memory_refused" else "attempt",
                call.state,
                saved=finish.saved,
            ),
            release=False,
        )

    async def _memory_refused(self, conn: AsyncConnection, call: _Call) -> None:
        if call.control.edit:
            await self._refuse_edit(conn, call, "memory_refused")
            return
        call.control.latest = None
        call.control.pending = True
        call.control.saver_hold_end_at = None
        if not call.control.off_host:
            call.control.refused = True
            call.control.record_saver_release(self._clock())
        await self._save(conn, call)
        await self._notify_ready(conn, call.call_id, call.control)

    async def _end_edit(self, conn: AsyncConnection, call: _Call) -> None:
        receipt = call.control.edit_receipt
        if receipt is None:
            raise ValueError("edit check has no receipt")
        if receipt.verdict == "declined":
            await self._end(conn, call, "failed", "failed")
        else:
            await self._end(conn, call, "done", "off_host" if call.control.off_host else "on_host")
        if receipt.proof_deps is not None and not call.control.probes_ready:
            await conn.execute(q.NOTIFY_READY)

    async def lost(
        self,
        conn: AsyncConnection,
        call_id: UUID,
        token: UUID,
        reason: Literal["give_back", "expired", "unheld"],
        expiry: datetime | None,
    ) -> EditBuildRelease | None:
        """The ordinary sweeper already locked the batch and deleted this lease."""
        call = await self._locked(conn, call_id)
        return await self._lost(conn, call, token, reason, expiry)

    async def recover_lost_leases(self) -> None:
        """A previous coordinator image can expire a lease without requeuing its call."""
        async with self._engine.connect() as conn:
            rows = (await conn.execute(q.ORPHANED_LEASES)).mappings().all()
        for lease in map(r.LeaseIdentity.model_validate, rows):
            batch_id, token = lease.batch_id, lease.attempt_token
            async with self._turns.enter(batch_id), self._engine.begin() as conn:
                call = await self._read(conn, batch_id, lock=True)
                if call is None or call.control.pending or call.control.latest != token:
                    continue
                release = await self._lost(conn, call, token, "expired", None)
            await self.build_released(batch_id, release)

    async def fail_overdue(self, age: timedelta) -> None:
        async with self._engine.connect() as conn:
            ids = _ids.validate_python(
                (await conn.scalars(q.OVERDUE_PENDING, dict(age=age, probe_age=_probe_wait, edit_age=CALL_HOLD))).all()
            )
        for call_id in ids:
            async with self._turns.enter(call_id), self._engine.begin() as conn:
                call = await self._read(conn, call_id, lock=True)
                if call is not None and call.state == "running" and call.control.pending:
                    await self._expire_pending(conn, call)

    async def _expire_pending(self, conn: AsyncConnection, call: _Call) -> None:
        if call.control.edit:
            if self._clock() >= call.ready_at + CALL_HOLD:
                await self._refuse_edit(conn, call, "target_claim_timeout")
            return
        if call.control.probe_source is None:
            await self._end(conn, call, "failed", "failed")
            return
        request = await self._request(conn, call)
        anchor = await self._claim_anchor(conn, call, request)
        if call.state == "running":
            detail = (
                "timed out waiting for edit probe points" if anchor is None else "the edit host did not claim the probe"
            )
            await self._end(conn, call, "failed", "unavailable", detail=detail)

    @staticmethod
    async def count_work(conn: AsyncConnection, counts: QueueCounts) -> QueueCounts:
        work = _WorkCounts.model_validate((await conn.execute(q.WORK_COUNTS)).mappings().one())
        return replace(
            counts,
            ready_standard=counts.ready_standard + work.ready,
            running_standard=counts.running_standard + work.running,
        )

    async def _lost(
        self,
        conn: AsyncConnection,
        call: _Call,
        token: UUID,
        reason: Literal["give_back", "expired", "unheld"],
        expiry: datetime | None,
    ) -> EditBuildRelease | None:
        charged: r.Counted = "none"
        build = call.control.edit_build
        if call.state == "running":
            if build is not None:
                await self._end_edit_build(conn, call, build, expiry)
            if reason == "unheld" and call.control.interruptions < self._settings.max_interruptions:
                call.control.interruptions += 1
                charged = "interruption"
            elif reason != "give_back":
                call.control.lost += 1
                charged = "attempt"
            if call.control.edit_receipt is not None:
                await self._end_edit(conn, call)
            elif call.control.cancel_requested:
                await self._end(conn, call, "cancelled", "cancelled")
            elif call.control.lost >= self._settings.max_attempts:
                await self._end(conn, call, "failed", "failed")
            else:
                await self._requeue_lost(conn, call, reset=call.control.edit or reason != "give_back")
        await r.close_attempts(conn, [token], r.AttemptEnd(reason, charged, call.state, expired=expiry), release=False)
        return call.edit_build_release(build, token)

    async def _requeue_lost(self, conn: AsyncConnection, call: _Call, *, reset: bool) -> None:
        call.control.pending = True
        call.control.saver_hold_end_at = None
        if reset:
            call.control.saver_released_at = None
        await self._save(conn, call, reset_hold=reset)
        await self._notify_ready(conn, call.call_id, call.control, ready_at=call.ready_at)
        if call.control.edit:
            await self._notify(conn, call.call_id)

    async def cancel(self, call_id: UUID) -> CallTail:
        async with self._turns.enter(call_id), self._engine.begin() as conn:
            call = await self._locked(conn, call_id)
            await self._cancel(conn, call)
        return call.tail()

    async def cancel_batch(self, conn: AsyncConnection, call_id: UUID) -> CallTail | None:
        """Cancel a call through the batch endpoint, under its existing batch lock."""
        call = await self._read(conn, call_id)
        if call is None:
            return None
        await self._cancel(conn, call)
        return call.tail()

    async def _cancel(self, conn: AsyncConnection, call: _Call) -> None:
        if call.state != "running":
            return
        if call.control.pending:
            await self._end(conn, call, "cancelled", "cancelled")
            return
        call.control.cancel_requested = True
        await self._save(conn, call)

    async def stop_requested(self, call_id: UUID, token: UUID) -> bool:
        async with self._engine.connect() as conn:
            call = await self._read(conn, call_id)
        if call is None or call.control.latest != token or call.state != "running" or call.control.pending:
            raise CallError("lease_revoked", 409)
        return call.control.cancel_requested

    async def _end(
        self,
        conn: AsyncConnection,
        call: _Call,
        state: BatchState,
        outcome: Outcome | None,
        *,
        detail: str | None = None,
    ) -> None:
        call.state = state
        call.control.outcome = outcome
        call.control.detail = detail
        call.control.pending = False
        await self._save(conn, call)
        await conn.execute(q.CARRIER_END, vars(_StateWrite(call.call_id, state, None)))
        await conn.execute(q.BATCH_END, vars(_StateWrite(call.call_id, state, outcome if state == "failed" else None)))
        await self._notify(conn, call.call_id)

    async def collect(self, call_id: UUID, cursor: int) -> Collected:
        async with self._turns.enter(call_id), self._engine.begin() as conn:
            call = await self._locked(conn, call_id)
            current = call.control.cursor
            if cursor > current:
                raise CallError("cursor_ahead", 409)
            if call.mark == q.COLLECTED:
                return Collected(cursor=current, collected=True)
            if call.state == "running" or cursor < current:
                return Collected(cursor=current, collected=False)
            await conn.execute(q.COLLECT_FRAMES, vars(_Key(call_id)))
            await conn.execute(q.DROP_REQUEST, vars(_Key(call_id)))
            await conn.execute(q.MARK_COLLECTED, vars(_Key(call_id)))
            await self._notify(conn, call_id)
        return Collected(cursor=current, collected=True)

    async def _page(self, call_id: UUID, cursor: int) -> "_Page | None":
        async with self._engine.connect() as conn:
            rows = (await conn.execute(q.PAGE, vars(_Follow(call_id, cursor)))).mappings().all()
        if not rows:
            return None
        frames = [
            FollowFrame(
                cursor=row.cursor,
                attempt_token=row.attempt_token,
                seq=row.seq,
                frame=CallFrame.model_validate_json(row.content),
            )
            for row in map(_PageRow.model_validate, rows)
            if row.cursor is not None
            and row.attempt_token is not None
            and row.seq is not None
            and row.content is not None
        ]
        status = CallStatus.model_validate(rows[0])
        return _Page(
            status.tail(), frames, status.state == "running" and status.control.edit and status.control.pending
        )

    async def follow(self, call_id: UUID, cursor: int) -> AsyncIterator[CallTail | FollowFrame | None]:
        loop = asyncio.get_running_loop()
        with self._notifications.follow(call_id) as changed:
            page = await self._page(call_id, cursor)
            if page is None:
                raise CallError("unknown_call", 404)
            if cursor > page.tail.cursor:
                raise CallError("cursor_ahead", 409)
            last_line = loop.time()
            if not page.frames:
                yield None
            while page is not None:
                for frame in page.frames:
                    cursor = frame.cursor
                    last_line = loop.time()
                    yield frame
                if page.tail.collected or cursor == page.tail.cursor and page.tail.state != "running":
                    yield page.tail
                    return
                if cursor == page.tail.cursor:
                    pending_wait = await self._pending_wait(call_id, page)
                    async for sent_at in self._keepalives(changed, last_line, pending_wait):
                        last_line = sent_at
                        yield None
                changed.clear()
                page = await self._page(call_id, cursor)

    async def _pending_wait(self, call_id: UUID, page: _Page) -> float | None:
        if not page.edit_pending or page.tail.ready_at is None:
            return None
        wait = (page.tail.ready_at + CALL_HOLD - self._clock()).total_seconds()
        if wait <= 0:
            async with self._turns.enter(call_id), self._engine.begin() as conn:
                call = await self._locked(conn, call_id)
                if call.state == "running" and call.control.pending:
                    await self._edit_expired(conn, call)
        return wait

    async def _keepalives(
        self,
        changed: asyncio.Event,
        last_line: float,
        pending_wait: float | None,
    ) -> AsyncIterator[float]:
        loop = asyncio.get_running_loop()
        fallback = self._settings.events_fallback_seconds
        keepalive = self._settings.events_keepalive_seconds or fallback
        read_at = loop.time() + (fallback if pending_wait is None else max(0, min(fallback, pending_wait)))
        while not changed.is_set():
            blank_at = last_line + keepalive
            try:
                async with asyncio.timeout_at(min(read_at, blank_at)):
                    await changed.wait()
            except TimeoutError:
                now = loop.time()
                if now >= blank_at:
                    last_line = now
                    yield now
                if now >= read_at:
                    return

    async def pins(self, call_ids: list[UUID]) -> PinRelease:
        async with self._engine.connect() as conn:
            gone = list(await conn.scalars(q.PINS, dict(call_ids=call_ids)))
        return PinRelease(release=_ids.validate_python(gone))

    async def metrics(self) -> CallMetrics:
        async with self._engine.connect() as conn:
            rows = (await conn.execute(q.METRICS)).mappings().all()
            results = _count.validate_python(await conn.scalar(q.RESULT_COUNT))
            edits = (await conn.execute(q.EDIT_METRICS)).mappings().all()
        totals = CallMetrics(result_rows=results, stale_submissions=self._stale_submissions)
        for row in map(_OutcomeCount.model_validate, rows):
            match row.outcome:
                case "off_host":
                    pass
                case "on_host":
                    totals.on_host += row.count
                case "replayed":
                    totals.replayed += row.count
                case "stale_handle" | "unavailable":
                    totals.stale_handle += row.count
                case "failed":
                    totals.failed += row.count
                case "cancelled":
                    totals.cancelled += row.count
            if row.off_host:
                totals.off_host += row.count
        self._count_edits(totals, map(_EditMetric.model_validate, edits))
        return totals

    def _count_edits(self, totals: CallMetrics, edits: Iterable[_EditMetric]) -> None:
        declined = self._edit_rejections.copy()
        phases: Counter[str] = Counter()
        for edit in edits:
            if edit.receipt.reason is not None:
                declined[edit.receipt.reason] += 1
            elif edit.off_host:
                totals.edit_off_host += 1
            else:
                totals.edit_on_host += 1
            totals.edit_executions += edit.receipt.statistics.executions
            phases.update(edit.receipt.statistics.phases_ms)
            if edit.publication is not None:
                phases.update(edit.publication.phases_ms)
        totals.edit_declined = dict(declined)
        totals.edit_phases_ms = dict(phases)
