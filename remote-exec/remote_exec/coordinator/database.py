"""Connection and recovery policy for the coordinator's PostgreSQL pool."""

import asyncio
from collections.abc import AsyncGenerator
from contextlib import AsyncExitStack, asynccontextmanager
from dataclasses import dataclass, field
from typing import Protocol, cast
from uuid import UUID
from weakref import WeakSet

import sqlalchemy as sa
from sqlalchemy.engine import AdaptedConnection, ExceptionContext
from sqlalchemy.event import listen
from sqlalchemy.exc import InvalidatePoolError
from sqlalchemy.exc import TimeoutError as PoolTimeout
from sqlalchemy.ext.asyncio import AsyncEngine, create_async_engine
from sqlalchemy.pool import ConnectionPoolEntry, PoolProxiedConnection

from .models import Settings

__all__ = ["BatchBusy", "BatchTurns", "create_database_engine"]

_CONNECT_TIMEOUT_S = 5.0
_PROBE_TIMEOUT_S = 2.0
_COMMAND_TIMEOUT_MARGIN_S = 5.0


class BatchBusy(PoolTimeout):
    """A batch write could not be admitted within the pool's wait budget."""


@dataclass
class _BatchTurn:
    shared_slots: asyncio.Semaphore
    admission: asyncio.Lock = field(default_factory=asyncio.Lock)
    users: int = 0


class BatchTurns:
    """Queue transactions before checkout. Keep pool slots for traffic that needs no batch row lock."""

    def __init__(self, settings: Settings) -> None:
        slots = max(1, settings.database_pool_size // 2)
        self._shared_limit = min(8, slots)
        self._slots = asyncio.Semaphore(slots)
        self._timeout = settings.database_pool_timeout_s
        self._turns: dict[UUID, _BatchTurn] = {}

    @asynccontextmanager
    async def enter(self, batch_id: UUID, *, shared: bool = False, wait: bool = False) -> AsyncGenerator[None, None]:
        turn = self._turns.get(batch_id)
        if turn is None:
            turn = self._turns[batch_id] = _BatchTurn(asyncio.Semaphore(self._shared_limit))
        turn.users += 1
        try:
            async with AsyncExitStack() as permits:
                try:
                    async with asyncio.timeout(None if wait else self._timeout):
                        # A waiting writer stops admitting readers while the current readers drain.
                        async with turn.admission:
                            for _ in range(1 if shared else self._shared_limit):
                                await permits.enter_async_context(turn.shared_slots)
                        await permits.enter_async_context(self._slots)
                except TimeoutError as error:
                    raise BatchBusy(f"timed out waiting for a write turn on batch {batch_id}") from error
                yield
        finally:
            turn.users -= 1
            if not turn.users:
                del self._turns[batch_id]


class _DriverConnection(Protocol):
    async def execute(self, query: str, *, timeout: float) -> str: ...
    def is_closed(self) -> bool: ...
    def terminate(self) -> None: ...


def create_database_engine(settings: Settings, statement_timeout_s: int) -> AsyncEngine:
    server_timeout = f"{statement_timeout_s}s"
    engine = create_async_engine(
        settings.database_url,
        pool_size=settings.database_pool_size,
        max_overflow=0,
        pool_timeout=settings.database_pool_timeout_s,
        connect_args={
            "timeout": _CONNECT_TIMEOUT_S,
            "command_timeout": statement_timeout_s + _COMMAND_TIMEOUT_MARGIN_S,
            "server_settings": {
                "statement_timeout": server_timeout,
                "idle_in_transaction_session_timeout": server_timeout,
            },
        },
    )
    probe_sql = str(sa.select(1).compile(dialect=engine.dialect))
    fresh = WeakSet[ConnectionPoolEntry]()

    def connected(_connection: AdaptedConnection, record: ConnectionPoolEntry) -> None:
        fresh.add(record)

    async def probe(connection: _DriverConnection) -> None:
        try:
            _ = await connection.execute(probe_sql, timeout=_PROBE_TIMEOUT_S)
        except Exception as error:
            if isinstance(error, OSError) or connection.is_closed():
                raise InvalidatePoolError() from error
            raise

    def checkout(connection: AdaptedConnection, record: ConnectionPoolEntry, _proxy: PoolProxiedConnection) -> None:
        if record in fresh:
            fresh.remove(record)
        else:
            connection.run_async(probe)

    sync_engine = engine.sync_engine
    listen(sync_engine, "connect", connected)
    listen(sync_engine, "checkout", checkout)
    listen(sync_engine, "close", _close)
    listen(sync_engine, "handle_error", _disconnect_on_transport_error)
    return engine


def _close(_connection: AdaptedConnection, record: ConnectionPoolEntry) -> None:
    # asyncpg's graceful close waits for query cancellation before starting its timeout.
    cast(_DriverConnection, record.driver_connection).terminate()


def _disconnect_on_transport_error(context: ExceptionContext) -> None:
    if isinstance(context.original_exception, OSError):
        context.is_disconnect = True
        context.invalidate_pool_on_disconnect = True
