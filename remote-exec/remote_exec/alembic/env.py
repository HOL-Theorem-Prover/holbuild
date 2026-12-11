import asyncio
import os
from logging.config import fileConfig

from sqlalchemy import Boolean, pool, select
from sqlalchemy.engine import Connection
from sqlalchemy.ext.asyncio import AsyncConnection, create_async_engine
from sqlalchemy.sql.functions import Function

from alembic import context

config = context.config
if config.config_file_name is not None:
    fileConfig(config.config_file_name, disable_existing_loggers=False)

LOCK_TIMEOUT_ENV = "REMOTE_EXEC_MIGRATION_LOCK_TIMEOUT_SECONDS"


async def _acquire_migration_lock(connection: AsyncConnection, timeout: int) -> None:
    isolation = await connection.get_isolation_level()
    # Concurrent index builds can wait on snapshots, including a blocking lock request's.
    await connection.execution_options(isolation_level="AUTOCOMMIT")
    lock = select(Function[bool]("pg_try_advisory_lock", 1752132706, 2, type_=Boolean()))
    try:
        async with asyncio.timeout(timeout):
            while not await connection.scalar(lock):
                await asyncio.sleep(0.25)
    except TimeoutError as exc:
        raise RuntimeError(f"Timed out after {timeout}s waiting for the PostgreSQL migration lock") from exc

    # Clear SQLAlchemy's autobegin before restoring isolation. The session lock survives.
    await connection.rollback()
    await connection.execution_options(isolation_level=isolation)


def run(connection: Connection) -> None:
    context.configure(connection=connection, version_table=config.get_main_option("version_table") or "alembic_version")
    with context.begin_transaction():
        context.run_migrations()


async def main() -> None:
    url = config.get_main_option("sqlalchemy.url") or os.environ["REMOTE_EXEC_DATABASE_URL"]
    timeout = int(os.environ.get(LOCK_TIMEOUT_ENV, "900"))
    if timeout <= 0:
        raise ValueError(f"{LOCK_TIMEOUT_ENV} must be a positive number of seconds")
    engine = create_async_engine(url, poolclass=pool.NullPool)
    try:
        async with engine.connect() as connection:
            await _acquire_migration_lock(connection, timeout)
            await connection.run_sync(run)
    finally:
        await engine.dispose()


asyncio.run(main())
