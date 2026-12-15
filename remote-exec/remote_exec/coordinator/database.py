"""Connection and recovery policy for the coordinator's PostgreSQL pool."""

import asyncio
from collections.abc import AsyncGenerator, Generator
from contextlib import AsyncExitStack, asynccontextmanager, contextmanager, suppress
from dataclasses import dataclass, field
from typing import Protocol, cast
from uuid import UUID
from weakref import WeakSet

import asyncpg
import sqlalchemy as sa
from sqlalchemy.engine import URL, AdaptedConnection, ExceptionContext
from sqlalchemy.event import listen
from sqlalchemy.exc import InvalidatePoolError, StatementError
from sqlalchemy.ext.asyncio import AsyncEngine, create_async_engine
from sqlalchemy.pool import ConnectionPoolEntry, NullPool, PoolProxiedConnection

from .models import Settings

__all__ = ["BatchTurns", "DatabaseAuth", "create_database_engine", "is_auth_failure", "probe_connection"]

_CONNECT_TIMEOUT_S = 5.0
_PROBE_TIMEOUT_S = 2.0
_COMMAND_TIMEOUT_MARGIN_S = 5.0
_PROBE_SQL = str(sa.select(1))


def _authorization_error(error: BaseException) -> asyncpg.InvalidAuthorizationSpecificationError | None:
    seen: BaseException | None = error
    while seen is not None:
        if isinstance(seen, asyncpg.InvalidAuthorizationSpecificationError):
            return seen
        seen = seen.__cause__ or (seen.orig if isinstance(seen, StatementError) else None)
    return None


def _plaintext_refusal(error: asyncpg.InvalidAuthorizationSpecificationError) -> bool:
    message = error.message
    return bool(
        message
        and message.startswith(("no pg_hba.conf entry ", "pg_hba.conf rejects connection "))
        and message.endswith(", no encryption")
    )


def _unambiguous_refusal(error: BaseException) -> asyncpg.InvalidAuthorizationSpecificationError | None:
    refusal = _authorization_error(error)
    if refusal is None or _plaintext_refusal(refusal):
        return None
    return refusal


def is_auth_failure(error: BaseException) -> bool:
    """Whether the database refused credentials without a plaintext transport ambiguity."""
    return _unambiguous_refusal(error) is not None


class DatabaseAuth:
    def __init__(self, url: URL) -> None:
        self._url = url
        self._probe: asyncio.Task[asyncpg.InvalidAuthorizationSpecificationError | None] | None = None

    async def confirmed_failure(self, error: BaseException) -> asyncpg.InvalidAuthorizationSpecificationError | None:
        refusal = _authorization_error(error)
        if refusal is None or not _plaintext_refusal(refusal):
            return refusal
        # With ssl=prefer, a plaintext HBA rejection can hide the error from the first, encrypted login.
        if self._probe is None or self._probe.done():
            self._probe = asyncio.create_task(self._confirm_over_tls())
        return await asyncio.shield(self._probe)

    async def _confirm_over_tls(self) -> asyncpg.InvalidAuthorizationSpecificationError | None:
        engine = create_async_engine(
            self._url,
            poolclass=NullPool,
            connect_args={"ssl": "require", "timeout": _CONNECT_TIMEOUT_S},
        )
        try:
            async with asyncio.timeout(_CONNECT_TIMEOUT_S), engine.connect():
                return None
        except Exception as error:
            # Only a confirmed refusal overrides the original error path.
            return _unambiguous_refusal(error)
        finally:
            await engine.dispose()

    async def aclose(self) -> None:
        if self._probe is not None:
            self._probe.cancel()
            with suppress(asyncio.CancelledError):
                await self._probe


@dataclass
class _BatchTurn:
    shared_slots: asyncio.Semaphore
    admission: asyncio.Lock = field(default_factory=asyncio.Lock)
    speculation: asyncio.Lock | None = None
    users: int = 0


class BatchTurns:
    """Queue transactions before checkout. Keep pool slots for traffic that needs no batch row lock."""

    def __init__(self, settings: Settings) -> None:
        slots = max(1, settings.database_pool_size // 2)
        self._shared_limit = min(8, slots)
        self._slots = asyncio.Semaphore(slots)
        self._turns: dict[UUID, _BatchTurn] = {}

    def busy(self, batch_id: UUID) -> bool:
        """Whether a writer would queue for this batch or a pool permit."""
        return batch_id in self._turns or self._slots.locked()

    @contextmanager
    def _turn(self, batch_id: UUID) -> Generator[_BatchTurn]:
        turn = self._turns.get(batch_id)
        if turn is None:
            turn = self._turns[batch_id] = _BatchTurn(asyncio.Semaphore(self._shared_limit))
        turn.users += 1
        try:
            yield turn
        finally:
            turn.users -= 1
            if not turn.users:
                del self._turns[batch_id]

    @asynccontextmanager
    async def speculative(self, batch_id: UUID) -> AsyncGenerator[None, None]:
        """Let one speculative caller at a time try to enter the batch's transaction queue."""
        with self._turn(batch_id) as turn:
            if turn.speculation is None:
                turn.speculation = asyncio.Lock()
            async with turn.speculation:
                yield

    @asynccontextmanager
    async def enter(self, batch_id: UUID, *, shared: bool = False) -> AsyncGenerator[None, None]:
        with self._turn(batch_id) as turn:
            async with AsyncExitStack() as permits:
                # A waiting writer stops admitting readers while the current readers drain.
                async with turn.admission:
                    for _ in range(1 if shared else self._shared_limit):
                        await permits.enter_async_context(turn.shared_slots)
                async with self._slots:
                    yield


class _DriverConnection(Protocol):
    async def execute(self, query: str, *, timeout: float) -> str: ...
    def is_closed(self) -> bool: ...
    def terminate(self) -> None: ...


async def probe_connection(connection: _DriverConnection) -> None:
    await connection.execute(_PROBE_SQL, timeout=_PROBE_TIMEOUT_S)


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
                # Estimated plan cost can trigger compilation on short, shared claim reads.
                "jit": "off",
                "statement_timeout": server_timeout,
                "idle_in_transaction_session_timeout": server_timeout,
            },
        },
    )
    fresh = WeakSet[ConnectionPoolEntry]()

    def connected(_connection: AdaptedConnection, record: ConnectionPoolEntry) -> None:
        fresh.add(record)

    async def probe(connection: _DriverConnection) -> None:
        try:
            await probe_connection(connection)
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
