"""HTTP interface of the remote-exec coordinator. Run with ``uvicorn --factory remote_exec.app:app``."""

import asyncio
import contextlib
import hmac
import json
import logging
import os
import time
from collections import Counter
from collections.abc import AsyncIterator, Awaitable, Callable
from contextlib import asynccontextmanager
from dataclasses import asdict
from datetime import UTC, datetime
from typing import Literal
from uuid import UUID

import sqlalchemy as sa
from fastapi import Depends, FastAPI, Header, HTTPException, Query, Request, Response
from fastapi import Path as PathParameter
from fastapi.encoders import jsonable_encoder
from fastapi.responses import JSONResponse, StreamingResponse
from pydantic import BaseModel, Field, SecretStr, model_validator
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from remote_exec.auth import cache_discovery_token
from remote_exec.call_work import PreparationUpdate
from remote_exec.coordinator import (
    DATABASE_UNAVAILABLE,
    ActionStatus,
    BuildScanProgress,
    CallClaim,
    CallError,
    CallFinish,
    CallFrame,
    CallHeartbeat,
    CallId,
    CallMetrics,
    CallTail,
    CheckSummary,
    Collected,
    Coordinator,
    Cursor,
    CursorAck,
    EditCallReceipt,
    FollowFrame,
    HostReport,
    PhaseReport,
    PinQuery,
    PinRelease,
    ResultMismatch,
    Settings,
    read_call_receipt,
)
from remote_exec.formats import MAX_PG_INT, Batch, DepsHeapReport, FormatError, WorkerKind, parse_batch, parse_result

logger = logging.getLogger(__name__)
# Under uvicorn's own logger, which uvicorn sends to stderr at INFO; this module's would show only warnings.
summary_logger = logging.getLogger("uvicorn.requests")
SUMMARY_SECONDS = 60.0
SUBMIT_SLOW_SECONDS = 10.0  # a POST /v1/batches that takes this long is logged

Tier = Literal["standard", "high"]


class WorkerRequest(BaseModel):
    tier: Tier
    also_claim: list[Tier] = Field(default_factory=list)
    worker: str
    host: HostReport | None = None
    kind: WorkerKind = "ordinary"
    host_workers: int | None = Field(default=None, gt=0, le=MAX_PG_INT)

    @model_validator(mode="after")
    def check_worker_host(self) -> "WorkerRequest":
        if self.kind == "check" and (self.host is None or self.host_workers is None):
            raise ValueError("check workers require a host and its ordinary worker count")
        return self


class ClaimRequest(WorkerRequest):
    wait_s: float = Field(default=0, ge=0, le=50)
    phases: PhaseReport | None = None
    ahead: bool = False
    accept_calls: bool = False
    accept_edits: bool = False
    accept_goal_differences: bool = False


class HeartbeatRequest(BaseModel):
    host: HostReport | None = None
    draining: bool = False
    deps_heap: DepsHeapReport | None = None


class PublishedRequest(BaseModel):
    """A worker's report that the upload of the saved state an attempt answered before (``publication=pending``)
    ended: ``ok`` if it finished, else it failed."""

    ok: bool


class ReportRequest(WorkerRequest):
    draining: bool = False
    idle: bool = True


async def exit_on_auth_failure(coordinator: Coordinator, error: BaseException) -> None:
    # The supervisor reloads database credentials only on restart.
    if refusal := await coordinator.database_auth_failure(error):
        logger.critical("the database refused the coordinator's credentials; exiting: %s", refusal)
        os._exit(1)


def bearer(token: SecretStr) -> Callable[[str | None], Awaitable[None]]:
    expected = f"Bearer {token.get_secret_value()}".encode()

    # Async, as is cache_reader: FastAPI runs a plain function dependency in a thread, a hop on every request.
    async def check(authorization: str | None = Header(default=None)) -> None:
        if not hmac.compare_digest((authorization or "").encode(), expected):
            raise HTTPException(401, "bad or missing bearer token")

    return check


async def text_body(request: Request) -> str:
    try:
        return (await request.body()).decode()
    except UnicodeDecodeError as error:
        raise HTTPException(400, f"body is not UTF-8: {error}") from error


# Requests by method, route and status since the last summary line, which totals what uvicorn's access log lists line by
# line.
type ResponseCounts = Counter[tuple[str, str, int]]


class CountResponses:
    """ASGI middleware adding each response to ``counts``, by method, route template (``-`` for no route) and status;
    a request that raised counts as a 500, which the outer error handler answers."""

    def __init__(self, app: ASGIApp, counts: ResponseCounts) -> None:
        self.app = app
        self.counts = counts

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        started = False

        async def counted(message: Message) -> None:
            nonlocal started
            if message["type"] == "http.response.start":
                started = True
                self.counts[_response_key(scope, message["status"])] += 1
            await send(message)

        try:
            await self.app(scope, receive, counted)
        except Exception:
            if not started:
                self.counts[_response_key(scope, 500)] += 1
            raise


def _response_key(scope: Scope, status: int) -> tuple[str, str, int]:
    route = scope.get("route")
    return scope["method"], getattr(route, "path", "-"), status


def summary_line(counts: ResponseCounts, seconds: float, cpu_seconds: float) -> str:
    """One log line of the responses in ``counts`` over the last ``seconds``, most frequent first, and the CPU the
    process used meanwhile."""
    total = sum(counts.values())
    per_request = f", {1000 * cpu_seconds / total:.1f} ms each" if total else ""
    responses = ", ".join(f"{method} {route} {status} {n}" for (method, route, status), n in counts.most_common())
    return f"{total} responses in {seconds:.0f} s, {cpu_seconds:.1f} CPU-s{per_request}: {responses}"


def create_app(coordinator: Coordinator, settings: Settings) -> FastAPI:
    """The coordinator's routes over ``coordinator``; the lifespan runs the periodic sweep and closes it."""

    @asynccontextmanager
    async def lifespan(_: FastAPI) -> AsyncIterator[None]:
        async def sweep_forever() -> None:
            while True:
                try:
                    await coordinator.sweep()
                except Exception as error:
                    await exit_on_auth_failure(coordinator, error)
                    logger.exception("sweep failed")
                await asyncio.sleep(settings.sweep_seconds)

        async def summarize_forever() -> None:
            at, cpu = time.monotonic(), time.process_time()
            try:
                while True:
                    await asyncio.sleep(SUMMARY_SECONDS)
                    now, now_cpu = time.monotonic(), time.process_time()
                    summary_logger.info(summary_line(counts, now - at, now_cpu - cpu))
                    counts.clear()
                    at, cpu = now, now_cpu
            finally:  # the part of a minute before a shutdown, so a restart loses none of its counts
                summary_logger.info(summary_line(counts, time.monotonic() - at, time.process_time() - cpu))

        async def spans_forever() -> None:
            while True:
                try:
                    await coordinator.flush_spans()
                except Exception as error:
                    await exit_on_auth_failure(coordinator, error)
                    logger.exception("fleet span flush failed")
                await asyncio.sleep(5)

        await coordinator.record_startup()
        sweeper = asyncio.create_task(sweep_forever())
        spans = asyncio.create_task(spans_forever())
        calls_listener = asyncio.create_task(coordinator.calls.listen())
        summarizer = asyncio.create_task(summarize_forever())
        try:
            yield
        finally:
            calls_listener.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await calls_listener
            summarizer.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await summarizer
            sweeper.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await sweeper
            spans.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await spans
            try:
                async with asyncio.timeout(2):
                    await coordinator.flush_spans(stopping=True)
            except Exception:
                logger.exception("final fleet span flush failed")
            await coordinator.aclose()

    counts: ResponseCounts = Counter()
    app = FastAPI(title="holbuild remote-exec coordinator", lifespan=lifespan)
    app.add_middleware(CountResponses, counts=counts)
    app.state.response_counts = counts
    client = [Depends(bearer(settings.client_token))]
    worker = [Depends(bearer(settings.worker_token))]
    discovery_token = cache_discovery_token(settings.worker_token.get_secret_value())

    async def cache_reader(authorization: str | None = Header(default=None)) -> None:
        supplied = (authorization or "").encode()
        valid = [hmac.compare_digest(supplied, f"Bearer {token}".encode())
                 for token in (settings.client_token.get_secret_value(), settings.worker_token.get_secret_value(),
                               discovery_token)]
        if not any(valid):
            raise HTTPException(401, "bad or missing bearer token")

    @app.get("/v1/cache/members", dependencies=[Depends(cache_reader)], response_class=Response)
    async def cache_members() -> Response:
        urls = coordinator.cache_members()
        return Response("holbuild-cache-members-v1\n" + "\n".join(urls) + "\n", media_type="text/plain",
                        headers={"Cache-Control": "no-store"})

    # A refused login reaches requests as asyncpg's own error when a new connection opens, so check every error.
    @app.exception_handler(Exception)
    async def unhandled(request: Request, error: Exception) -> JSONResponse:
        await exit_on_auth_failure(coordinator, error)
        logger.exception("%s %s failed", request.method, request.url.path)
        return JSONResponse({"detail": "internal error"}, status_code=500)

    # Every pooled connection stayed busy for database_pool_timeout_s: the coordinator is overloaded, not broken.
    @app.exception_handler(sa.exc.TimeoutError)
    async def database_busy(request: Request, error: Exception) -> JSONResponse:
        logger.warning("%s %s: no database connection came free: %s", request.method, request.url.path, error)
        return JSONResponse({"detail": "database busy"}, status_code=503, headers={"Retry-After": "5"})

    @app.exception_handler(CallError)
    async def call_error(_request: Request, error: CallError) -> JSONResponse:
        return JSONResponse(dict(detail=str(error)), status_code=error.status)

    @app.post("/v1/batches", status_code=201, dependencies=client)
    async def submit(
        request: Request,
        profile: str = "default",
        max_heap_mb: int | None = Query(default=None, gt=0, le=MAX_PG_INT),
        fail_fast: bool = False,
        probe: Literal["true", "false"] | None = None,
        priority: int = Query(default=0, ge=0, le=MAX_PG_INT),
        deadline_s: float | None = Query(default=None, gt=0, allow_inf_nan=False),
        action_class: Literal["build", "run"] = Query(default="build", alias="class"),
        speculative_loading: int | None = Query(default=None, ge=1, le=64),
        join: bool = False,
        preferred_host: str | None = Query(default=None, max_length=64, pattern=r"^[A-Za-z0-9._-]+$"),
        batch_id: UUID | None = Header(default=None, alias="Holbuild-Batch-Id"),
        # The client checkout the batch comes from, as an opaque SHA-256: locality is kept per checkout.
        checkout: str | None = Header(default=None, alias="Holbuild-Checkout", pattern="^[0-9a-f]{64}$"),
    ) -> dict[str, UUID]:
        started = time.monotonic()
        batch: Batch | None = None
        try:
            try:
                batch = parse_batch(await text_body(request))
            except FormatError as error:
                raise HTTPException(400, str(error)) from error
            if action_class == "run" and batch.edges:
                raise HTTPException(400, "run batches require independent actions: dependency edges are not allowed")
            if action_class == "run" and speculative_loading is not None:
                raise HTTPException(
                    400, "run batches have no parents to load ahead of: speculative_loading is not allowed"
                )
            if action_class == "run" and batch.inline:
                raise HTTPException(400, "run batches carry no inline files: send them to the cache instead")
            if action_class != "run" and (join or preferred_host is not None or batch.run_inputs):
                raise HTTPException(400, "producer options require a run batch")
            return {"batch_id": await coordinator.submit(
                batch, profile, action_class, max_heap_mb, fail_fast=fail_fast, priority=priority,
                ahead_cap=speculative_loading, batch_id=batch_id, checkout=checkout,
                probe=None if probe is None else probe == "true", deadline_s=deadline_s,
                join_runs=join, preferred_host=preferred_host,
            )}
        finally:
            # Timed from before the body is read, so a slow upload or parse shows too.
            if (seconds := time.monotonic() - started) >= SUBMIT_SLOW_SECONDS:
                shape = "unparsed" if batch is None else f"{len(batch.actions)} actions, {len(batch.edges)} edges"
                logger.warning(
                    "POST /v1/batches of %s bytes (%s; batch id %s) took %.1f s",
                    request.headers.get("content-length", "?"), shape, batch_id or "new", seconds,
                )

    @app.get("/v1/checks/summary", dependencies=client)
    async def check_summary(since: datetime, until: datetime) -> CheckSummary:
        if since.tzinfo is None or until.tzinfo is None or since >= until:
            raise HTTPException(400, "since and until must be increasing ISO 8601 instants with time zones")
        return await coordinator.check_summary(since, until)

    @app.get("/v1/batches/{batch_id}", dependencies=client)
    async def status(batch_id: UUID) -> dict[str, object]:
        batch = await coordinator.get(batch_id)
        if batch is None:
            raise HTTPException(404, f"no batch {batch_id}")
        # Shallow: asdict deep-copies every action, which a big batch's status paid for in CPU.
        return {**vars(batch), "actions": [vars(action) for action in batch.actions]}

    @app.post("/v1/batches/{batch_id}/cancel", dependencies=client)
    async def cancel(batch_id: UUID) -> dict[str, str]:
        state = await coordinator.cancel(batch_id)
        if state is None:
            raise HTTPException(404, f"no batch {batch_id}")
        return {"state": state}

    @app.get("/v1/batches/{batch_id}/events", dependencies=client)
    async def events(batch_id: UUID) -> StreamingResponse:
        return await batch_events(batch_id, scan_cursor=None)

    @app.get("/v1/batches/{batch_id}/follow", dependencies=client)
    async def follow_build(batch_id: UUID, cursor: Cursor = 0) -> StreamingResponse:
        return await batch_events(batch_id, scan_cursor=cursor)

    async def batch_events(batch_id: UUID, *, scan_cursor: int | None) -> StreamingResponse:
        first = (
            await coordinator.changes(batch_id, 0)
            if scan_cursor is None
            else await coordinator.changes(batch_id, 0, build_only=True)
        )
        if first is None:
            raise HTTPException(404, f"no batch {batch_id}")

        async def lines() -> AsyncIterator[str]:
            cursor = scan_cursor

            async def scan_frames() -> AsyncIterator[str]:
                nonlocal cursor
                if cursor is None:
                    return
                while page := await coordinator.calls.build_scan.page(batch_id, cursor):
                    for frame in page:
                        cursor = frame.cursor
                        yield frame.model_dump_json() + "\n"

            # Each read gets only the actions written since the last one, maybe some again, so `seen` drops repeats.
            seen: dict[str, ActionStatus] = {}
            # The actions last sent held, read again each time so that the end of a hold, which writes nothing to
            # them, is sent too.
            held: set[str] = set()
            batch, since = first
            actions = batch.actions
            last_line = last_read = time.monotonic()
            # Reads in hand, a token bucket: it refills one every events_poll_seconds, up to events_burst.
            credit = settings.events_burst - 1.0
            watch_scan = (
                coordinator.calls.build_scan.watch(batch_id) if cursor is not None else contextlib.nullcontext()
            )
            with coordinator.watch(batch_id) as written, watch_scan as scan_written:
                while True:
                    if scan_written is not None:
                        scan_written.clear()
                        async for frame in scan_frames():
                            yield frame
                            last_line = time.monotonic()
                    for action in actions:
                        if seen.get(action.input_key) != action:
                            seen[action.input_key] = action
                            if action.held_by is None:
                                held.discard(action.input_key)
                            else:
                                held.add(action.input_key)
                            yield json.dumps(jsonable_encoder({"type": "action", **vars(action)})) + "\n"
                            last_line = time.monotonic()
                    if batch.state != "running":
                        yield json.dumps({"type": "batch", "state": batch.state, "failure": batch.failure}) + "\n"
                        return
                    # Read again once this process wrote to the batch, as soon as the bucket holds a read, or after
                    # events_fallback_seconds, for other processes' writes.
                    while True:
                        if scan_written is not None and scan_written.is_set():
                            scan_written.clear()
                            async for frame in scan_frames():
                                yield frame
                                last_line = time.monotonic()
                        now = time.monotonic()
                        # A blank line, which clients skip, keeps a proxy from closing a quiet stream as idle; also
                        # between reads that take longer than the keepalive, such as failing ones.
                        if now - last_line >= settings.events_keepalive_seconds:
                            yield "\n"
                            last_line = now
                        read_at = last_read + (
                            max(settings.events_burst_spacing_seconds, (1.0 - credit) * settings.events_poll_seconds)
                            if written.is_set() else settings.events_fallback_seconds
                        )
                        if now >= read_at:
                            break
                        wait = min(read_at, last_line + settings.events_keepalive_seconds) - now
                        if scan_written is None:
                            if written.is_set():
                                await asyncio.sleep(wait)
                            else:
                                with contextlib.suppress(TimeoutError):
                                    await asyncio.wait_for(written.wait(), wait)
                        else:
                            # Scan notifications have no relation to the batch's reread credit.
                            waits = [asyncio.create_task(scan_written.wait())]
                            if not written.is_set():
                                waits.append(asyncio.create_task(written.wait()))
                            try:
                                await asyncio.wait(waits, timeout=wait, return_when=asyncio.FIRST_COMPLETED)
                            finally:
                                for task in waits:
                                    task.cancel()
                                await asyncio.gather(*waits, return_exceptions=True)
                    written.clear()
                    now = time.monotonic()
                    credit = max(0.0, min(float(settings.events_burst),
                                          credit + (now - last_read) / settings.events_poll_seconds) - 1.0)
                    last_read = now
                    try:
                        changed = await coordinator.changes(batch_id, since, held)
                    except DATABASE_UNAVAILABLE as error:
                        # Ending the stream would make its client follow the batch again from the start; the next
                        # read from the same `since` gets what this one missed.
                        await exit_on_auth_failure(coordinator, error)
                        logger.warning("reading the events of batch %s failed; retrying: %s", batch_id, error)
                        actions = []
                        continue
                    if changed is None:
                        return
                    batch, since = changed
                    actions = batch.actions

        return StreamingResponse(lines(), media_type="application/x-ndjson")

    @app.get("/v1/queue", dependencies=client)
    async def queue() -> dict[str, object]:
        status = await coordinator.queue()
        return {
            **{k: v for k, v in asdict(status.counts).items() if k not in ("high_run", "ready_high_run")},
            "run_slots": settings.run_slots,
            "run_floor": min(settings.run_floor, settings.run_slots),
            "priority_cap": settings.priority_cap,
            "desired_burst_workers": status.desired_burst_workers,
            "max_burst_workers": settings.max_burst_workers,
            "hosts": [
                {
                    **asdict(host.report),
                    "age_s": host.age_s,
                    "quarantined": host.quarantined,
                    "workers": host.workers,
                    **({"check_workers": [asdict(worker) for worker in host.check_workers]} if host.check_workers else {}),
                }
                for host in status.hosts
            ],
            "phases": asdict(status.phases),
            "scaler": None if status.scaler is None else {**asdict(status.scaler), "at": status.scaler.at.isoformat()},
            "locality": asdict(status.locality),
        }

    def claim_tiers(body: WorkerRequest) -> list[str]:
        return [body.tier, *(tier for tier in body.also_claim if tier != body.tier)]

    @app.post("/v1/work/claim", dependencies=worker, response_model=None)
    async def claim(body: ClaimRequest, request: Request) -> dict[str, object] | Response:
        arrived = datetime.now(UTC)
        tiers = claim_tiers(body)
        if body.host is not None:
            coordinator.report_worker(
                body.host.id, body.worker, tiers, idle=True, ahead=body.ahead,
                kind=body.kind, host_workers=body.host_workers, host_report=body.host,
                accepts_edits=body.accept_calls and body.accept_edits,
                accepts_goal_differences=body.accept_goal_differences,
            )
        if body.phases is not None:
            coordinator.report_phases(body.phases)
        claimed = await coordinator.claim_work(
            tiers, body.worker, body.wait_s, request.is_disconnected,
            host=body.host, ahead=body.ahead, arrived=arrived, kind=body.kind, accept_calls=body.accept_calls,
            accept_edits=body.accept_edits, accept_goal_differences=body.accept_goal_differences,
        )
        if claimed is None and body.host is not None and not await request.is_disconnected():
            # Seen again as the wait ends, so until its next claim the worker still counts as a free slot on the
            # scale-in line (see Coordinator._kept_hosts), as it did while it waited. Not idle: a claim its worker gave
            # up on can end after the worker's next claim took a lease, whose bookkeeping must stay.
            coordinator.report_worker(
                body.host.id, body.worker, tiers, ahead=body.ahead, kind=body.kind, host_workers=body.host_workers,
            )
        # After the claim, so claims arriving together still share their reads. Its worker's next claim comes 30 s
        # after this one arrived at the soonest, which dwarfs any skew between this clock and the database's.
        await coordinator.release_unheld(body.worker, None if claimed is None else str(claimed.attempt_token), arrived)
        if await request.is_disconnected():
            # The worker went as the claim returned: nobody gets the answer.
            if isinstance(claimed, CallClaim):
                await coordinator.give_back_call(claimed)
            elif claimed is not None:
                await coordinator.give_back(claimed)
            return Response(status_code=204)
        if claimed is None:
            # A burst worker on a host claims fill after Spot exits at once rather than after its idle time, so the
            # host empties (see worker/cli.py).
            spilled = (
                body.kind == "ordinary" and body.host is not None and tiers[0] != "standard"
                and coordinator.spilled(body.host.id)
            )
            return Response(status_code=204, headers={"Holbuild-Spilled": "1"} if spilled else None)
        return asdict(claimed)

    @app.post("/v1/work/report", status_code=204, dependencies=worker)
    async def report(body: ReportRequest) -> None:
        if body.host is not None:
            coordinator.report_worker(
                body.host.id, body.worker, [body.tier, *body.also_claim], idle=body.idle,
                kind=body.kind, host_workers=body.host_workers, draining=body.draining, host_report=body.host,
            )

    async def renew_worker_lease(
        attempt_token: UUID, body: HeartbeatRequest | None, arrived: datetime, *, call_work: bool = False,
    ) -> bool:
        if body is not None and body.host is not None:
            coordinator.report_host(body.host)
        return await coordinator.heartbeat(
            attempt_token, arrived, draining=body is not None and body.draining, call_work=call_work,
            deps_heap=None if body is None else body.deps_heap,
        )

    @app.post("/v1/work/{attempt_token}/heartbeat", dependencies=worker)
    async def heartbeat(attempt_token: UUID, body: HeartbeatRequest | None = None) -> dict[str, int]:
        if not await renew_worker_lease(attempt_token, body, datetime.now(UTC)):
            raise HTTPException(409, "lease expired or revoked; stop the action")
        return {"lease_s": settings.lease_seconds}

    @app.post("/v1/work/{attempt_token}/outlined", status_code=204, dependencies=worker)
    async def outlined(attempt_token: UUID) -> None:
        await coordinator.outlined(attempt_token)

    @app.post("/v1/work/{attempt_token}/outline-withdrawn", status_code=204, dependencies=worker)
    async def outline_withdrawn(attempt_token: UUID) -> None:
        await coordinator.withdraw_outline(attempt_token)

    @app.post("/v1/work/{attempt_token}/published", status_code=204, dependencies=worker)
    async def published(attempt_token: UUID, body: PublishedRequest) -> None:
        await coordinator.published(attempt_token, body.ok)

    @app.post("/v1/work/{attempt_token}/complete", dependencies=worker)
    async def complete(
        attempt_token: UUID, request: Request, draining: bool = Header(default=False, alias="Holbuild-Draining"),
    ) -> dict[str, bool]:
        arrived = datetime.now(UTC)
        try:
            result = parse_result(await text_body(request))
            outcome = await coordinator.complete(attempt_token, result, arrived, draining=draining)
        except (FormatError, ResultMismatch) as error:
            raise HTTPException(400, str(error)) from error
        if outcome is None:
            raise HTTPException(409, "stale attempt token; result dropped")
        return {"accepted": True, "applied": outcome == "applied"}

    @app.post("/v1/calls", status_code=201, dependencies=client)
    async def submit_call(request: Request) -> CallId:
        return await coordinator.calls.submit(await text_body(request))

    @app.get("/v1/calls/metrics", dependencies=client)
    async def call_metrics() -> CallMetrics:
        return await coordinator.calls.metrics()

    @app.get("/v1/calls/{call_id}/receipt", dependencies=client)
    async def call_receipt(call_id: UUID) -> EditCallReceipt:
        return await read_call_receipt(coordinator.engine, call_id)

    @app.get("/v1/calls/{call_id}/follow", dependencies=client)
    async def follow_call(call_id: UUID, cursor: Cursor = 0) -> StreamingResponse:
        stream = coordinator.calls.follow(call_id, cursor)
        first = await anext(stream)

        def encode(line: FollowFrame | CallTail | None) -> str:
            if line is None:
                return "\n"
            if isinstance(line, FollowFrame):
                if line.frame.kind == "edit-result":
                    timed = line.model_copy(update={"verdict_sent_unix_us": time.time_ns() // 1000})
                    return timed.model_dump_json() + "\n"
                return line.model_dump_json(exclude={"verdict_sent_unix_us"}) + "\n"
            return line.model_dump_json() + "\n"

        async def lines() -> AsyncIterator[str]:
            async with contextlib.aclosing(stream):
                yield encode(first)
                async for line in stream:
                    yield encode(line)

        return StreamingResponse(lines(), media_type="application/x-ndjson")

    @app.post("/v1/calls/{call_id}/collect", dependencies=client)
    async def collect_call(call_id: UUID, body: CursorAck) -> Collected:
        return await coordinator.calls.collect(call_id, body.cursor)

    @app.post("/v1/calls/{call_id}/cancel", dependencies=client)
    async def cancel_call(call_id: UUID) -> CallTail:
        return await coordinator.calls.cancel(call_id)

    @app.post("/v1/call-work/claim", dependencies=worker, response_model=None)
    async def claim_call(body: ClaimRequest, request: Request) -> CallClaim | Response:
        if body.host is None:
            raise HTTPException(422, "call claims require a host report")
        arrived = datetime.now(UTC)
        tiers = claim_tiers(body)
        coordinator.report_worker(
            body.host.id, body.worker, tiers, idle=True, kind=body.kind, host_workers=body.host_workers,
            host_report=body.host, accepts_edits=body.accept_edits,
            accepts_goal_differences=body.accept_goal_differences,
        )
        claim = await coordinator.calls.claim(
            body.host, tiers, body.worker, body.kind, request.is_disconnected, accept_edits=body.accept_edits,
            accept_goal_differences=body.accept_goal_differences,
        )
        await coordinator.release_unheld(body.worker, None if claim is None else str(claim.attempt_token), arrived)
        if claim is None:
            return Response(status_code=204)
        if await request.is_disconnected():
            await coordinator.give_back_call(claim)
            return Response(status_code=204)
        return claim

    @app.post("/v1/call-work/pins", dependencies=worker)
    async def call_pins(body: PinQuery) -> PinRelease:
        return await coordinator.calls.pins(body.call_ids)

    @app.post("/v1/call-work/{call_id}/{attempt_token}/heartbeat", dependencies=worker)
    async def call_heartbeat(call_id: UUID, attempt_token: UUID, body: HeartbeatRequest | None = None) -> CallHeartbeat:
        arrived = datetime.now(UTC)
        stop = await coordinator.calls.stop_requested(call_id, attempt_token)
        if not await renew_worker_lease(attempt_token, body, arrived, call_work=True):
            raise CallError("lease_revoked", 409)
        return CallHeartbeat(lease_s=settings.lease_seconds, stop=stop)

    @app.post("/v1/build-work/{batch_id}/{attempt_token}/frames/{seq}", dependencies=worker)
    async def build_frame(
        batch_id: UUID, attempt_token: UUID, body: BuildScanProgress, seq: int = PathParameter(ge=0, le=MAX_PG_INT),
    ) -> CursorAck:
        return CursorAck(cursor=await coordinator.calls.build_scan.append(batch_id, attempt_token, seq, body))

    @app.post("/v1/call-work/{call_id}/{attempt_token}/frames/{seq}", dependencies=worker)
    async def call_frame(
        call_id: UUID, attempt_token: UUID, body: CallFrame, seq: int = PathParameter(ge=0, le=MAX_PG_INT),
    ) -> CursorAck:
        return CursorAck(cursor=await coordinator.calls.append(call_id, attempt_token, seq, body))

    @app.post("/v1/call-work/{call_id}/{attempt_token}/preparation", dependencies=worker, status_code=204)
    async def update_preparation(call_id: UUID, attempt_token: UUID, body: PreparationUpdate) -> None:
        await coordinator.calls.preparation(call_id, attempt_token, body)

    @app.post("/v1/call-work/{call_id}/{attempt_token}/finish", dependencies=worker)
    async def finish_call(call_id: UUID, attempt_token: UUID, body: CallFinish) -> CallTail:
        return await coordinator.calls.finish(call_id, attempt_token, body)

    return app


def app() -> FastAPI:
    # httpx logs every request's URL at INFO, and the cache URL may carry credentials.
    logging.getLogger("httpx").setLevel(logging.WARNING)
    settings = Settings()  # pyright: ignore[reportCallIssue]  # fields come from the environment
    return create_app(Coordinator.from_settings(settings), settings)
