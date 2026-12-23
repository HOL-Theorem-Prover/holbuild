"""Durable-call notifications and the live workers waiting to claim them."""

import asyncio
import logging
from collections.abc import Callable, Generator
from contextlib import contextmanager
from dataclasses import dataclass, field
from datetime import datetime
from typing import cast
from uuid import UUID

import asyncpg
from pydantic import BaseModel
from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine

from remote_exec.formats import WorkerKind

from . import call_queries as q
from .call_placement import CallPlacement
from .database import probe_connection
from .holds import LOCALITY_HOLD_SECONDS
from .models import HostReport

__all__ = ["CallNotifications", "CallWaiter", "ReadyCall"]

_listener_probe_seconds = 5
logger = logging.getLogger(__name__)


class ReadyCall(BaseModel):
    host: str
    call_id: UUID
    goal_differences: bool = False
    edit: bool = True
    hold_until: datetime | None = None
    ordinary_only: bool = False


@dataclass
class _Wake:
    call: ReadyCall
    tried: set["CallWaiter"] = field(default_factory=set)


class CallWaiter:
    def __init__(
        self,
        report: HostReport,
        worker: str,
        kind: WorkerKind,
        *,
        accept_edits: bool,
        accept_goal_differences: bool,
        dispatch: Callable[[_Wake], None],
    ) -> None:
        self.report = report
        self.worker = worker
        self.kind: WorkerKind = kind
        self.accept_edits = accept_edits
        self.accept_goal_differences = accept_goal_differences
        self.future: asyncio.Future[None] = asyncio.get_running_loop().create_future()
        self._dispatch = dispatch
        self._pending: _Wake | None = None
        self._scanning: _Wake | None = None
        self.busy = False

    @property
    def host(self) -> str:
        return self.report.id

    def accepts(self, wake: _Wake) -> bool:
        return (
            not self.future.done()
            and self.host == wake.call.host
            and self not in wake.tried
            and self.report.memory_short is not None
            and (not wake.call.ordinary_only or self.kind == "ordinary")
            and (
                not wake.call.edit
                or (
                    self.accept_edits
                    and not self.report.memory_short
                    and (not wake.call.goal_differences or self.accept_goal_differences)
                )
            )
        )

    def wake(self, call: _Wake | None = None) -> None:
        if not self.future.done():
            if call is not None:
                call.tried.add(self)
                self._pending = call
            self.future.set_result(None)

    def begin_scan(self) -> None:
        if self.future.done():
            self.future = asyncio.get_running_loop().create_future()
        self.busy = True
        self._scanning = self._pending
        self._pending = None

    def finish_scan(self, claimed: UUID | None) -> None:
        wake, self._scanning = self._scanning, None
        if wake is not None and wake.call.call_id != claimed:
            self._dispatch(wake)
        if self._pending is not None and self._pending.call.call_id == claimed:
            self._pending = None

    def retire(self, call_id: UUID) -> None:
        if self._pending is not None and self._pending.call.call_id == call_id:
            self._pending = None
        if self._scanning is not None and self._scanning.call.call_id == call_id:
            self._scanning = None

    @contextmanager
    def parked(self) -> Generator[None]:
        self.busy = False
        try:
            yield
        finally:
            self.busy = True

    def close(self) -> None:
        self.finish_scan(None)
        if self._pending is not None:
            self._dispatch(self._pending)


class CallNotifications:
    def __init__(self, engine: AsyncEngine, placement: CallPlacement) -> None:
        self._dsn = engine.url.set(drivername="postgresql").render_as_string(hide_password=False)
        self._placement = placement
        self._listener_pid = 0
        self._followers: dict[UUID, set[asyncio.Event]] = {}
        self._waiters: list[CallWaiter] = []
        self._expiry: dict[UUID, asyncio.TimerHandle] = {}

    @contextmanager
    def follow(self, call_id: UUID) -> Generator[asyncio.Event]:
        event = asyncio.Event()
        watchers = self._followers.setdefault(call_id, set())
        watchers.add(event)
        try:
            yield event
        finally:
            watchers.remove(event)
            if not watchers:
                del self._followers[call_id]

    @contextmanager
    def waiting(
        self,
        report: HostReport,
        worker: str,
        kind: WorkerKind,
        *,
        accept_edits: bool,
        accept_goal_differences: bool,
    ) -> Generator[CallWaiter]:
        waiter = CallWaiter(
            report,
            worker,
            kind,
            accept_edits=accept_edits,
            accept_goal_differences=accept_goal_differences,
            dispatch=self._dispatch,
        )
        self._waiters.append(waiter)
        try:
            yield waiter
        finally:
            self._waiters.remove(waiter)
            waiter.close()

    async def has_other_listener(self, conn: AsyncConnection) -> bool:
        return bool(await conn.scalar(q.OTHER_LISTENER, {"listener_pid": self._listener_pid}))

    def _wake_ready(self) -> None:
        for waiter in self._waiters:
            waiter.wake()

    def _wake_ordinary(self) -> None:
        for waiter in self._waiters:
            if waiter.kind == "ordinary":
                waiter.wake()

    def _cancel_expiry(self, call_id: UUID) -> None:
        if (timer := self._expiry.pop(call_id, None)) is not None:
            timer.cancel()

    def _expire(self, ready: ReadyCall) -> None:
        self._expiry.pop(ready.call_id, None)
        self._dispatch(_Wake(ready))
        if ready.hold_until is not None:
            self._wake_ordinary()

    def _received_grant(self, call_id: UUID) -> None:
        self._cancel_expiry(call_id)
        for waiter in self._waiters:
            waiter.retire(call_id)

    def _compatible(self, waiter: CallWaiter, wake: _Wake) -> bool:
        if not waiter.accepts(wake) or not self._placement.worker_available(waiter.host, waiter.worker, waiter.kind):
            return False
        if wake.call.edit:
            return self._placement.edit_memory_available(waiter.host, waiter.kind)
        return self._placement.proof_waiter_compatible(
            waiter.host,
            waiter.kind,
            pinned=wake.call.hold_until is None,
        )

    def _dispatch(self, wake: _Wake) -> None:
        ready = wake.call
        preferred = "check" if ready.edit else self._placement.proof_waiter_kind(ready.host)

        def rank(waiter: CallWaiter) -> tuple[bool, bool, bool]:
            healthy = ready.edit or self._placement.proof_waiter_healthy(
                waiter.report,
                waiter.kind,
                pinned=ready.hold_until is None,
            )
            return not healthy, waiter.busy, waiter.kind != preferred

        waiter = min(
            (waiter for waiter in self._waiters if self._compatible(waiter, wake)),
            key=rank,
            default=None,
        )
        if waiter is not None:
            waiter.wake(wake)
        elif (
            ready.hold_until is not None
            and ready.call_id in self._expiry
            and self._placement.proof_locally_released(ready.host)
        ):
            self._wake_ordinary()

    def _received_ready(self, payload: str) -> None:
        if payload:
            ready = ReadyCall.model_validate_json(payload)
            if not ready.edit:
                self._cancel_expiry(ready.call_id)
                delay = (
                    LOCALITY_HOLD_SECONDS
                    if ready.hold_until is None
                    else max(0.0, (ready.hold_until - self._placement.clock()).total_seconds())
                )
                self._expiry[ready.call_id] = asyncio.get_running_loop().call_later(delay, self._expire, ready)
            self._dispatch(_Wake(ready))
        else:
            self._wake_ready()
            asyncio.get_running_loop().call_later(LOCALITY_HOLD_SECONDS, self._wake_ready)

    def _received(self, payload: str) -> None:
        call_id = UUID(payload)
        for event in self._followers.get(call_id, ()):
            event.set()

    async def listen(self) -> None:
        try:
            while True:
                try:
                    await self._connected()
                except (OSError, TimeoutError, asyncpg.PostgresError, asyncpg.InterfaceError) as error:
                    logger.warning("call notification connection lost (%s)", type(error).__name__)
                await asyncio.sleep(0.25)
        finally:
            for timer in self._expiry.values():
                timer.cancel()
            self._expiry.clear()

    async def _connected(self) -> None:
        closed = asyncio.Event()
        conn = await asyncpg.connect(self._dsn, timeout=5, command_timeout=5)
        try:
            self._listener_pid = conn.get_server_pid()
            conn.add_termination_listener(lambda _: closed.set())
            await conn.add_listener(q.CHANNEL, lambda _c, _pid, _ch, payload: self._received(cast(str, payload)))
            await conn.add_listener(
                q.READY_CHANNEL,
                lambda _c, _pid, _ch, payload: self._received_ready(cast(str, payload)),
            )
            await conn.add_listener(
                q.GRANT_CHANNEL,
                lambda _c, _pid, _ch, payload: self._received_grant(UUID(cast(str, payload))),
            )
            await conn.execute(str(q.LISTENER_READY.compile(compile_kwargs={"literal_binds": True})))
            self._wake_ready()
            for watchers in self._followers.values():
                for event in watchers:
                    event.set()
            while not closed.is_set():
                try:
                    async with asyncio.timeout(_listener_probe_seconds):
                        await closed.wait()
                except TimeoutError:
                    await probe_connection(conn)
        finally:
            self._listener_pid = 0
            conn.terminate()
