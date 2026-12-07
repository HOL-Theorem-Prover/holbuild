"""Additive migrations preserve existing data and can be rolled back."""

import asyncio
from uuid import UUID, uuid4

import httpx
import sqlalchemy as sa
from alembic import command
from alembic.config import Config
from sqlalchemy.ext.asyncio import AsyncEngine

from conftest import REMOTE_EXEC_DIR
from helpers import FakeCache, batch, build, submit

NEW_COLUMNS = {"finished_at", "worker"}


def migrate(engine: AsyncEngine, revision: str, *, downgrade: bool = False) -> None:
    config = Config(str(REMOTE_EXEC_DIR / "alembic.ini"))
    config.set_main_option("sqlalchemy.url", engine.url.render_as_string(hide_password=False))
    (command.downgrade if downgrade else command.upgrade)(config, revision)


async def actions_columns(engine: AsyncEngine) -> set[str]:
    async with engine.connect() as connection:
        return set(await connection.scalars(sa.text(
            "SELECT column_name FROM information_schema.columns WHERE table_name = 'actions'"
        )))


async def index_valid(engine: AsyncEngine, name: str) -> bool | None:
    async with engine.connect() as connection:
        return await connection.scalar(sa.text(
            "SELECT indisvalid FROM pg_index WHERE indexrelid = to_regclass(:name)"
        ), {"name": name})


async def version(engine: AsyncEngine) -> str:
    async with engine.connect() as connection:
        return await connection.scalar(sa.text("SELECT version_num FROM remote_exec_alembic_version"))


async def test_action_column_baseline_preserves_existing_actions_and_downgrades(
    remote_exec_engine: AsyncEngine, http: httpx.AsyncClient, cache: FakeCache,
) -> None:
    await asyncio.to_thread(migrate, remote_exec_engine, "0015", downgrade=True)
    try:
        batch_id = await submit(http, ["a"])
        await asyncio.to_thread(migrate, remote_exec_engine, "0016")
        await asyncio.to_thread(migrate, remote_exec_engine, "0016")
        assert await version(remote_exec_engine) == "0016"
        assert NEW_COLUMNS <= await actions_columns(remote_exec_engine)
        assert await index_valid(remote_exec_engine, "batches_running") is True
        async with remote_exec_engine.connect() as connection:
            row = (await connection.execute(sa.text("SELECT finished_at, worker FROM actions"))).one()
        assert tuple(row) == (None, None)

        # Rows that predate the columns are claimed and completed as any other.
        await build(http, cache, "a")
        action = (await batch(http, batch_id))["actions"][0]
        assert action["state"] == "done" and action["worker"] is not None
        assert action["finished_at"] is not None
        await asyncio.to_thread(migrate, remote_exec_engine, "0015", downgrade=True)
        assert await version(remote_exec_engine) == "0015"
        assert not NEW_COLUMNS & await actions_columns(remote_exec_engine)
        assert await index_valid(remote_exec_engine, "batches_running") is None
        # This coordinator reads the dropped columns, so the older one's view is checked in the database.
        async with remote_exec_engine.connect() as connection:
            assert await connection.scalar(sa.text("SELECT state FROM actions")) == "done"
    finally:
        await asyncio.to_thread(migrate, remote_exec_engine, "head")


async def test_worker_lease_index_can_be_added_and_removed(remote_exec_engine: AsyncEngine) -> None:
    await asyncio.to_thread(migrate, remote_exec_engine, "0016", downgrade=True)
    try:
        assert await index_valid(remote_exec_engine, "leases_worker") is None
        # A previous attempt can leave the index without recording the revision.
        async with remote_exec_engine.begin() as connection:
            await connection.execute(sa.text("CREATE INDEX leases_worker ON leases (worker)"))
        await asyncio.to_thread(migrate, remote_exec_engine, "0017")
        assert await version(remote_exec_engine) == "0017"
        assert await index_valid(remote_exec_engine, "leases_worker") is True
        await asyncio.to_thread(migrate, remote_exec_engine, "0016", downgrade=True)
        assert await version(remote_exec_engine) == "0016"
        assert await index_valid(remote_exec_engine, "leases_worker") is None
    finally:
        await asyncio.to_thread(migrate, remote_exec_engine, "head")


async def test_build_attempt_schema_upgrades_and_downgrades(
    remote_exec_engine: AsyncEngine, http: httpx.AsyncClient,
) -> None:
    await asyncio.to_thread(migrate, remote_exec_engine, "0017", downgrade=True)
    try:
        batch_id = UUID(await submit(http, ["a"]))
        await asyncio.to_thread(migrate, remote_exec_engine, "0018")
        assert await version(remote_exec_engine) == "0018"
        for index in ("build_attempts_batch_id", "build_attempts_saved_locality", "batches_created_at_id"):
            assert await index_valid(remote_exec_engine, index) is True

        metadata = sa.MetaData()
        actions = sa.table(
            "actions", sa.column("batch_id", sa.Uuid()), sa.column("input_key"),
            sa.column("theory"), sa.column("ready_at"),
        ).c
        async with remote_exec_engine.begin() as connection:
            await connection.run_sync(metadata.reflect, only=("batches", "build_attempts"))
            batches = metadata.tables["batches"]
            attempts = metadata.tables["build_attempts"]
            batch_row = (await connection.execute(
                sa.select(batches.c.checkout, batches.c.check_mark).where(batches.c.id == batch_id)
            )).one()
            assert batch_row.checkout is None and batch_row.check_mark is None
            action_row = (await connection.execute(
                sa.select(actions.input_key, actions.theory, actions.ready_at).where(actions.batch_id == batch_id)
            )).one()
            assert action_row.ready_at is None
            token = uuid4()
            await connection.execute(attempts.insert().values(
                attempt_token=token, batch_id=batch_id, action_key=action_row.input_key, locality_key=action_row.theory,
                worker="worker", tiers=["standard"], leased_at=sa.func.now(),
            ))
            attempt = sa.select(attempts.c.attempt_token).where(attempts.c.attempt_token == token)
            assert await connection.scalar(attempt) == token
            deletion = await connection.begin_nested()
            await connection.execute(batches.delete().where(batches.c.id == batch_id))
            assert await connection.scalar(attempt) is None
            await deletion.rollback()

        await asyncio.to_thread(migrate, remote_exec_engine, "0017", downgrade=True)
        assert await version(remote_exec_engine) == "0017"
        assert await index_valid(remote_exec_engine, "batches_created_at_id") is None
        assert "ready_at" not in await actions_columns(remote_exec_engine)
        previous = sa.MetaData()
        async with remote_exec_engine.connect() as connection:
            assert not await connection.run_sync(lambda sync: sa.inspect(sync).has_table("build_attempts"))
            await connection.run_sync(previous.reflect, only=("batches",))
            old_batches = previous.tables["batches"].c
            assert "checkout" not in old_batches and "check_mark" not in old_batches
            assert await connection.scalar(sa.select(old_batches.id).where(old_batches.id == batch_id)) == batch_id
    finally:
        await asyncio.to_thread(migrate, remote_exec_engine, "head")
