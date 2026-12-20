"""Durable-call notifications and the live workers waiting to claim them."""

import asyncio
import logging
from collections.abc import Callable, Generator
from contextlib import contextmanager
from dataclasses import dataclass, field
from typing import cast
from uuid import UUID

import asyncpg
from pydantic import BaseModel
from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine

from remote_exec.formats import WorkerKind

from . import call_queries as q
from .database import probe_connection
from .holds import LOCALITY_HOLD_SECONDS

__all__ = ["CallNotifications", "CallWaiter", "ReadyEdit"]

_listener_probe_seconds = 5
logger = logging.getLogger(__name__)


class ReadyEdit(BaseModel):
    host: str
    call_id: UUID
    goal_differences: bool


@dataclass
class _Wake:
    edit: ReadyEdit
    tried: set["CallWaiter"] = field(default_factory=set)


class CallWaiter:
    def __init__(
        self,
        host: str,
        kind: WorkerKind,
        *,
        accept_edits: bool,
        accept_goal_differences: bool,
        dispatch: Callable[[_Wake], None],
    ) -> None:
        self.host = host
        self.kind: WorkerKind = kind
        self.accept_edits = accept_edits
        self.accept_goal_differences = accept_goal_differences
        self.future: asyncio.Future[None] = asyncio.get_running_loop().create_future()
        self._dispatch = dispatch
        self._pending: _Wake | None = None
        self._scanning: _Wake | None = None
        self.busy = False

    def accepts(self, wake: _Wake) -> bool:
        return (
            not self.future.done()
            and self.host == wake.edit.host
            and self not in wake.tried
            and self.accept_edits
            and (not wake.edit.goal_differences or self.accept_goal_differences)
        )

    def wake(self, edit: _Wake | None = None) -> None:
        if not self.future.done():
            if edit is not None:
                edit.tried.add(self)
                self._pending = edit
            self.future.set_result(None)

    def begin_scan(self) -> None:
        if self.future.done():
            self.future = asyncio.get_running_loop().create_future()
        self.busy = True
        self._scanning = self._pending
        self._pending = None

    def finish_scan(self, claimed: UUID | None) -> None:
        wake, self._scanning = self._scanning, None
        if wake is not None and wake.edit.call_id != claimed:
            self._dispatch(wake)
        if self._pending is not None and self._pending.edit.call_id == claimed:
            self._pending = None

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
    def __init__(self, engine: AsyncEngine, memory_available: Callable[[str, WorkerKind], bool]) -> None:
        self._dsn = engine.url.set(drivername="postgresql").render_as_string(hide_password=False)
        self._memory_available = memory_available
        self._listener_pid = 0
        self._followers: dict[UUID, set[asyncio.Event]] = {}
        self._waiters: list[CallWaiter] = []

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
        host: str,
        kind: WorkerKind,
        *,
        accept_edits: bool,
        accept_goal_differences: bool,
    ) -> Generator[CallWaiter]:
        waiter = CallWaiter(
            host,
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

    def _dispatch(self, wake: _Wake) -> None:
        waiter = min(
            (
                waiter
                for waiter in self._waiters
                if waiter.accepts(wake) and self._memory_available(waiter.host, waiter.kind)
            ),
            key=lambda waiter: (waiter.busy, waiter.kind != "check"),
            default=None,
        )
        if waiter is not None:
            waiter.wake(wake)

    def _received_ready(self, payload: str) -> None:
        if payload:
            self._dispatch(_Wake(ReadyEdit.model_validate_json(payload)))
        else:
            self._wake_ready()
            asyncio.get_running_loop().call_later(LOCALITY_HOLD_SECONDS, self._wake_ready)

    def _received(self, payload: str) -> None:
        call_id = UUID(payload)
        for event in self._followers.get(call_id, ()):
            event.set()

    async def listen(self) -> None:
        while True:
            try:
                await self._connected()
            except (OSError, TimeoutError, asyncpg.PostgresError, asyncpg.InterfaceError) as error:
                logger.warning("call notification connection lost (%s)", type(error).__name__)
            await asyncio.sleep(0.25)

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
