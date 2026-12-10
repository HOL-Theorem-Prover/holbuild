"""Connection and recovery policy for the coordinator's PostgreSQL pool."""

from typing import Protocol, cast
from weakref import WeakSet

import sqlalchemy as sa
from sqlalchemy.engine import AdaptedConnection, ExceptionContext
from sqlalchemy.event import listen
from sqlalchemy.exc import InvalidatePoolError
from sqlalchemy.ext.asyncio import AsyncEngine, create_async_engine
from sqlalchemy.pool import ConnectionPoolEntry, PoolProxiedConnection

from .models import Settings

__all__ = ["create_database_engine"]

_CONNECT_TIMEOUT_S = 5.0
_PROBE_TIMEOUT_S = 2.0
_COMMAND_TIMEOUT_MARGIN_S = 5.0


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
        except OSError as error:
            raise InvalidatePoolError() from error
        except Exception as error:
            if not connection.is_closed():
                raise
            raise InvalidatePoolError() from error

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
