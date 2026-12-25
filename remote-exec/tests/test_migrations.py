"""Additive migrations preserve existing data and can be rolled back."""

import asyncio
import os
import sys
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from uuid import UUID, uuid4

import httpx
import pytest
import sqlalchemy as sa
from alembic import command
from alembic.config import Config
from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine

from conftest import REMOTE_EXEC_DIR
from helpers import FakeCache, ac_key, batch, blocked_by, build, input_key, spec, submit, wait_for_backend
from remote_exec.coordinator import Coordinator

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


@asynccontextmanager
async def migration_process(
    engine: AsyncEngine, direction: str, target: str, *, lock_timeout: int = 30,
) -> AsyncIterator[asyncio.subprocess.Process]:
    process = await asyncio.create_subprocess_exec(
        sys.executable, "-m", "alembic", direction, target, cwd=REMOTE_EXEC_DIR,
        env={
            **os.environ,
            "REMOTE_EXEC_DATABASE_URL": engine.url.render_as_string(hide_password=False),
            "REMOTE_EXEC_MIGRATION_LOCK_TIMEOUT_SECONDS": str(lock_timeout),
        },
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT,
    )
    try:
        yield process
    finally:
        if process.returncode is None:
            process.kill()
            await process.communicate()


async def locked_migrator(watch: AsyncConnection, blocker_pid: int) -> int:
    pid = await blocked_by(watch, blocker_pid)
    assert await watch.scalar(sa.text(
        "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE pid = :pid AND locktype = 'advisory'"
        " AND classid = 1752132706 AND objid = 2 AND objsubid = 2 AND granted)"
    ).bindparams(pid=pid)), "the backend executing the migration does not hold the advisory lock"
    return pid


async def test_migrations_serialize_through_concurrent_ddl_and_revision_update(
    remote_exec_engine: AsyncEngine,
) -> None:
    engine = remote_exec_engine
    await asyncio.to_thread(migrate, engine, "0019", downgrade=True)
    try:
        async with (
            asyncio.timeout(30), engine.connect() as ddl, engine.connect() as stamp, engine.connect() as watch,
        ):
            await watch.execution_options(isolation_level="AUTOCOMMIT")
            await ddl.execute(sa.text("LOCK TABLE attempts IN SHARE UPDATE EXCLUSIVE MODE"))
            await stamp.execute(sa.text("LOCK TABLE remote_exec_alembic_version IN SHARE MODE"))
            async with migration_process(engine, "upgrade", "0021") as holder:
                holder_pid = await locked_migrator(watch, await ddl.scalar(sa.select(sa.func.pg_backend_pid())))
                async with migration_process(engine, "upgrade", "0021", lock_timeout=1) as blocked:
                    output, _ = await blocked.communicate()
                    assert blocked.returncode != 0 and b"migration lock" in output, output.decode()
                    assert await version(engine) == "0019"

                async with migration_process(engine, "downgrade", "0020") as waiter:
                    await wait_for_backend(watch, sa.text(
                        "SELECT pid FROM pg_stat_activity WHERE datname = current_database()"
                        " AND query LIKE 'SELECT pg_try_advisory_lock(%' AND state = 'idle'"
                        " AND xact_start IS NULL AND backend_xmin IS NULL"
                    ))
                    await ddl.commit()
                    assert await locked_migrator(watch, await stamp.scalar(sa.select(sa.func.pg_backend_pid()))) == holder_pid
                    await stamp.commit()
                    for process in (holder, waiter):
                        output, _ = await process.communicate()
                        assert process.returncode == 0, output.decode()
        assert await version(engine) == "0020"
        assert await index_valid(engine, "attempts_room_resume_at") is True
    finally:
        await asyncio.to_thread(migrate, engine, "head")


@pytest.mark.parametrize("during", ["build", "stamp"])
async def test_action_change_index_retries_without_blocking_submits(
    remote_exec_engine: AsyncEngine, http: httpx.AsyncClient, during: str,
) -> None:
    engine = remote_exec_engine
    old, new = "actions_changed", "actions_changes_by_batch"
    index_oid = sa.text("SELECT oid FROM pg_class WHERE oid = to_regclass(:name)").bindparams(name=new)
    await asyncio.to_thread(migrate, engine, "0021", downgrade=True)
    try:
        original = await submit(http, ["old"])
        async with asyncio.timeout(30), engine.connect() as blocker, engine.connect() as watch:
            await watch.execution_options(isolation_level="AUTOCOMMIT")
            blocker_pid = await blocker.scalar(sa.select(sa.func.pg_backend_pid()))
            if during == "build":
                await blocker.execute(sa.text(
                    "UPDATE actions SET attempts = 1 WHERE batch_id = :id"
                ), {"id": UUID(original)})
            else:
                await blocker.exec_driver_sql("LOCK TABLE remote_exec_alembic_version IN SHARE MODE")
            async with migration_process(engine, "upgrade", "0022") as process:
                pid = await locked_migrator(watch, blocker_pid)
                assert await index_valid(engine, old) is (True if during == "build" else None)
                assert await index_valid(engine, new) is (during == "stamp")
                if during == "build":
                    assert await watch.scalar(sa.text(
                        "SELECT mode FROM pg_locks WHERE pid = :pid AND relation = to_regclass('actions')"
                        " AND mode = 'ShareUpdateExclusiveLock' AND granted"
                    ), {"pid": pid}) == "ShareUpdateExclusiveLock"
                before = await watch.scalar(index_oid)
                created = await submit(http, ["parent", "child"], [("child", "parent")])
                assert await watch.scalar(sa.select(sa.func.pg_cancel_backend(pid)))
                output, _ = await process.communicate()
                assert process.returncode != 0 and b"QueryCanceledError" in output, output.decode()
            await blocker.commit()
            assert await version(engine) == "0021"
            await asyncio.to_thread(migrate, engine, "0022")
            assert await index_valid(engine, old) is None
            assert await index_valid(engine, new) is True
            after = await watch.scalar(index_oid)
            assert (after == before) is (during == "stamp")
        await asyncio.to_thread(migrate, engine, "0021", downgrade=True)
        assert await index_valid(engine, old) is True
        assert await index_valid(engine, new) is None
        assert len((await batch(http, created))["actions"]) == 2
    finally:
        await asyncio.to_thread(migrate, engine, "head")


@pytest.mark.parametrize("downgrade", [False, True], ids=["upgrade", "downgrade"])
@pytest.mark.parametrize("during", ["build", "stamp"])
async def test_action_work_index_swap_retries_without_blocking_submits(
    remote_exec_engine: AsyncEngine, http: httpx.AsyncClient, *, downgrade: bool, during: str,
) -> None:
    engine = remote_exec_engine
    old = ("actions_unfinished", "actions_batch_unfinished")
    new = ("actions_unfinished_by_batch", "actions_active")
    source_revision, target_revision = ("0024", "0023") if downgrade else ("0023", "0024")
    sources, targets = (new, old) if downgrade else (old, new)
    index_oid = sa.text("SELECT oid FROM pg_class WHERE oid = to_regclass(:name)")
    await asyncio.to_thread(migrate, engine, source_revision, downgrade=True)
    try:
        original = await submit(http, ["original"])
        async with asyncio.timeout(30), engine.connect() as blocker, engine.connect() as watch:
            await watch.execution_options(isolation_level="AUTOCOMMIT")
            blocker_pid = await blocker.scalar(sa.select(sa.func.pg_backend_pid()))
            if during == "build":
                await blocker.execute(sa.text("UPDATE actions SET attempts = 1 WHERE batch_id = :id"),
                                      {"id": UUID(original)})
            else:
                await blocker.exec_driver_sql("LOCK TABLE remote_exec_alembic_version IN SHARE MODE")
            direction = "downgrade" if downgrade else "upgrade"
            async with migration_process(engine, direction, target_revision) as process:
                pid = await locked_migrator(watch, blocker_pid)
                assert [await index_valid(engine, name) for name in sources] == (
                    [True, True] if during == "build" else [None, None]
                )
                assert [await index_valid(engine, name) for name in targets] == (
                    [False, None] if during == "build" else [True, True]
                )
                before = [await watch.scalar(index_oid, {"name": name}) for name in targets]
                created = await submit(http, ["parent", "child"], [("child", "parent")])
                assert await watch.scalar(sa.select(sa.func.pg_cancel_backend(pid)))
                output, _ = await process.communicate()
                assert process.returncode != 0 and b"QueryCanceledError" in output, output.decode()
            await blocker.commit()
            assert await version(engine) == source_revision
            await asyncio.to_thread(migrate, engine, target_revision, downgrade=downgrade)
            assert await version(engine) == target_revision
            assert [await index_valid(engine, name) for name in sources] == [None, None]
            assert [await index_valid(engine, name) for name in targets] == [True, True]
            after = [await watch.scalar(index_oid, {"name": name}) for name in targets]
            if during == "build":
                assert after[0] != before[0]
            else:
                assert after == before
        assert len((await batch(http, created))["actions"]) == 2
    finally:
        await asyncio.to_thread(migrate, engine, "head")


async def legacy_batch(engine: AsyncEngine, action_class: str = "build") -> UUID:
    batch_id = uuid4()
    async with engine.begin() as conn:
        await conn.execute(sa.text("INSERT INTO batches (id, state, profile) VALUES (:id, 'running', 'default')"),
                           {"id": batch_id})
        await conn.execute(sa.text(
            "INSERT INTO actions (batch_id, input_key, ac_key, spec_sha256, theory, remaining_deps, state, tier, class) "
            "VALUES (:id, :key, :ac, :spec, 'pkg:a', 0, 'ready', 'standard', :class)"
        ), {"id": batch_id, "key": input_key("a"), "ac": ac_key("a"), "spec": spec("a"), "class": action_class})
    return batch_id


async def test_run_producer_index_round_trip(remote_exec_engine: AsyncEngine, http: httpx.AsyncClient) -> None:
    engine = remote_exec_engine
    index = "actions_run_by_key"
    await asyncio.to_thread(migrate, engine, "0024", downgrade=True)
    try:
        assert await index_valid(engine, index) is None
        batch_id = str(await legacy_batch(engine, "run"))
        before = (await batch(http, batch_id))["actions"]

        await asyncio.to_thread(migrate, engine, "0025")
        assert await version(engine) == "0025"
        assert await index_valid(engine, index) is True
        assert (await batch(http, batch_id))["actions"] == before

        await asyncio.to_thread(migrate, engine, "0024", downgrade=True)
        assert await version(engine) == "0024"
        assert await index_valid(engine, index) is None
        assert await index_valid(engine, "actions_unfinished_by_batch") is True
        assert await index_valid(engine, "actions_active") is True
        assert (await batch(http, batch_id))["actions"] == before
    finally:
        await asyncio.to_thread(migrate, engine, "head")


async def test_action_column_baseline_preserves_existing_actions_and_downgrades(
    remote_exec_engine: AsyncEngine, http: httpx.AsyncClient, cache: FakeCache,
) -> None:
    await asyncio.to_thread(migrate, remote_exec_engine, "0015", downgrade=True)
    try:
        batch_id = str(await legacy_batch(remote_exec_engine))
        await asyncio.to_thread(migrate, remote_exec_engine, "0016")
        await asyncio.to_thread(migrate, remote_exec_engine, "0016")
        assert await version(remote_exec_engine) == "0016"
        assert NEW_COLUMNS <= await actions_columns(remote_exec_engine)
        assert await index_valid(remote_exec_engine, "batches_running") is True
        async with remote_exec_engine.connect() as connection:
            row = (await connection.execute(sa.text("SELECT finished_at, worker FROM actions"))).one()
        assert tuple(row) == (None, None)

        # Exercise the current coordinator after restoring all schema required by its code.
        await asyncio.to_thread(migrate, remote_exec_engine, "head")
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


async def test_attempt_schema_upgrades_and_downgrades(
    remote_exec_engine: AsyncEngine, coordinator: Coordinator,
) -> None:
    del coordinator
    await asyncio.to_thread(migrate, remote_exec_engine, "0017", downgrade=True)
    try:
        batch_id = await legacy_batch(remote_exec_engine, "run")
        await asyncio.to_thread(migrate, remote_exec_engine, "0018")
        assert await version(remote_exec_engine) == "0018"
        indexes = {
            "attempts_batch_id": "(batch_id)",
            "attempts_saved_locality": "(locality_key, ended_at) WHERE saved",
            "attempts_leased_locality": "(locality_key, leased_at)",
            "attempts_host_leased_at": "(host, leased_at)",
            "action_events_batch_id_id": "(batch_id, id)",
            "build_releases_released_at": "(released_at)",
            "fleet_spans_started_at": "(started_at)",
            "batches_ended_at": "(ended_at)",
            "batches_created_at_id": "(created_at, id)",
        }
        for index in indexes:
            assert await index_valid(remote_exec_engine, index) is True

        new_tables = {"attempts", "action_events", "build_releases", "fleet_spans"}
        metadata = sa.MetaData()
        actions = sa.table(
            "actions", sa.column("batch_id", sa.Uuid()), sa.column("input_key"),
            sa.column("spec_sha256"), sa.column("ready_at"),
        ).c
        async with remote_exec_engine.begin() as connection:
            for index, suffix in indexes.items():
                definition = await connection.scalar(sa.select(sa.func.pg_get_indexdef(sa.func.to_regclass(index))))
                assert definition.endswith(suffix)
            await connection.run_sync(metadata.reflect, only=("batches", *sorted(new_tables)))
            batches = metadata.tables["batches"]
            attempts = metadata.tables["attempts"]
            events = metadata.tables["action_events"]
            releases = metadata.tables["build_releases"]
            assert list(releases.primary_key.columns.keys()) == ["input_key", "spec_sha256", "batch_id"]
            batch_row = (await connection.execute(
                sa.select(batches.c.checkout, batches.c.check_mark, batches.c.ended_at).where(batches.c.id == batch_id)
            )).one()
            assert batch_row.checkout is None and batch_row.check_mark is None and batch_row.ended_at is None
            action_row = (await connection.execute(
                sa.select(actions.input_key, actions.spec_sha256, actions.ready_at).where(actions.batch_id == batch_id)
            )).one()
            assert action_row.ready_at is None
            token = uuid4()
            await connection.execute(attempts.insert().values({attempts.c["class"]: "run"}).values(
                attempt_token=token, batch_id=batch_id,
                action_key=action_row.input_key, spec_sha256=action_row.spec_sha256,
                worker="worker", tiers=["standard"], leased_at=sa.func.now(),
            ))
            event_id = await connection.scalar(events.insert().values(
                batch_id=batch_id, action_key=action_row.input_key, at=sa.func.now(), kind="ready", left_state="ready",
            ).returning(events.c.id))
            assert event_id is not None
            attempt = sa.select(attempts.c.attempt_token).where(attempts.c.attempt_token == token)
            assert await connection.scalar(attempt) == token
            deletion = await connection.begin_nested()
            await connection.execute(batches.delete().where(batches.c.id == batch_id))
            assert await connection.scalar(attempt) is None
            assert await connection.scalar(sa.select(events.c.id).where(events.c.id == event_id)) is None
            await deletion.rollback()

        await asyncio.to_thread(migrate, remote_exec_engine, "0017", downgrade=True)
        assert await version(remote_exec_engine) == "0017"
        for index in indexes:
            assert await index_valid(remote_exec_engine, index) is None
        assert "ready_at" not in await actions_columns(remote_exec_engine)
        previous = sa.MetaData()
        async with remote_exec_engine.connect() as connection:
            assert new_tables.isdisjoint(await connection.run_sync(lambda sync: sa.inspect(sync).get_table_names()))
            await connection.run_sync(previous.reflect, only=("batches",))
            old_batches = previous.tables["batches"].c
            assert {"checkout", "check_mark", "ended_at"}.isdisjoint(old_batches.keys())
            assert await connection.scalar(sa.select(old_batches.id).where(old_batches.id == batch_id)) == batch_id
    finally:
        await asyncio.to_thread(migrate, remote_exec_engine, "head")


async def test_inline_payload_schema_upgrades_and_downgrades(
    remote_exec_engine: AsyncEngine, http: httpx.AsyncClient,
) -> None:
    await asyncio.to_thread(migrate, remote_exec_engine, "0018", downgrade=True)
    try:
        batch_id = await submit(http, ["a"])
        await asyncio.to_thread(migrate, remote_exec_engine, "0019")
        # A rerun after the schema changes committed but the revision wasn't recorded.
        async with remote_exec_engine.begin() as connection:
            await connection.execute(sa.text("UPDATE remote_exec_alembic_version SET version_num = '0018'"))
        await asyncio.to_thread(migrate, remote_exec_engine, "0019")
        assert await version(remote_exec_engine) == "0019"
        display = {"display_failure", "display_log", "display_timings"}
        assert display <= await actions_columns(remote_exec_engine)
        metadata = sa.MetaData()
        async with remote_exec_engine.begin() as connection:
            await connection.run_sync(metadata.reflect, only=("batches", "actions", "batch_blobs"))
            blobs = metadata.tables["batch_blobs"]
            actions = metadata.tables["actions"]
            assert list(blobs.primary_key.columns.keys()) == ["batch_id", "sha256"]
            row = (await connection.execute(
                sa.select(actions.c.display_failure, actions.c.display_log, actions.c.display_timings)
                .where(actions.c.batch_id == batch_id)
            )).one()
            assert tuple(row) == (None, None, None)
            await connection.execute(blobs.insert().values(batch_id=batch_id, sha256="0" * 64, content=b"spec"))
            blob = sa.select(blobs.c.content).where(blobs.c.batch_id == batch_id)
            assert await connection.scalar(blob) == b"spec"
            deletion = await connection.begin_nested()
            batches = metadata.tables["batches"]
            await connection.execute(batches.delete().where(batches.c.id == batch_id))
            assert await connection.scalar(blob) is None
            await deletion.rollback()

        await asyncio.to_thread(migrate, remote_exec_engine, "0018", downgrade=True)
        assert await version(remote_exec_engine) == "0018"
        assert display.isdisjoint(await actions_columns(remote_exec_engine))
        async with remote_exec_engine.connect() as connection:
            tables = await connection.run_sync(lambda sync: sa.inspect(sync).get_table_names())
        assert "batch_blobs" not in tables
        # This coordinator reads the dropped columns, so the older one's view is checked in the database.
        async with remote_exec_engine.connect() as connection:
            assert await connection.scalar(sa.text("SELECT state FROM actions")) == "ready"
    finally:
        await asyncio.to_thread(migrate, remote_exec_engine, "head")


LOCK_BATCH = "SELECT count(*) FROM (SELECT id FROM batches FOR UPDATE) AS locked"


@pytest.mark.parametrize(
    ("held", "then"),
    [
        # A claim reads actions, then batches.
        (["SELECT count(*) FROM actions"], "SELECT count(*) FROM batches"),
        # A completion locks its batch, reads and writes actions, then writes its batch.
        ([LOCK_BATCH], "UPDATE actions SET state = state"),
        ([LOCK_BATCH, "UPDATE actions SET state = state"], "UPDATE batches SET state = state"),
    ],
    ids=["claim", "completion-actions", "completion-batch"],
)
@pytest.mark.parametrize(("start", "target"), [("0018", "0019"), ("0019", "0018")], ids=["upgrade", "downgrade"])
async def test_inline_payload_migration_overlapping_a_transaction_gives_way_to_it(
    remote_exec_engine: AsyncEngine, http: httpx.AsyncClient, start: str, target: str, held: list[str], then: str,
) -> None:
    await asyncio.to_thread(migrate, remote_exec_engine, start, downgrade=True)
    try:
        await submit(http, ["a"])
        async with remote_exec_engine.connect() as other:
            for statement in held:
                await other.execute(sa.text(statement))
            migration = asyncio.create_task(
                asyncio.to_thread(migrate, remote_exec_engine, target, downgrade=target < start)
            )
            async with remote_exec_engine.connect() as watch, asyncio.timeout(30):
                while not await watch.scalar(sa.text(
                    "SELECT count(*) FROM pg_locks WHERE relation IN ('batches'::regclass, 'actions'::regclass)"
                    " AND NOT granted"
                )):
                    if migration.done():
                        await migration
                        pytest.fail("the migration ended before it waited for a lock")
            await other.execute(sa.text("SET LOCAL lock_timeout = '5s'"))
            await other.execute(sa.text(then))
            await other.commit()
            await migration
        assert await version(remote_exec_engine) == target
    finally:
        await asyncio.to_thread(migrate, remote_exec_engine, "head")


async def test_batch_deadline_column_preserves_existing_batches_and_old_inserts(
    remote_exec_engine: AsyncEngine,
) -> None:
    await asyncio.to_thread(migrate, remote_exec_engine, "0020", downgrade=True)
    try:
        batches = sa.table("batches", sa.column("id", sa.Uuid()), sa.column("deadline_at", sa.DateTime(timezone=True)))
        existing = await legacy_batch(remote_exec_engine)
        await asyncio.to_thread(migrate, remote_exec_engine, "0021")
        new = await legacy_batch(remote_exec_engine)
        ids = sa.select(batches.c.id).where(batches.c.id.in_((existing, new)))
        columns = sa.table(
            "columns", sa.column("table_schema"), sa.column("table_name"), sa.column("column_name"),
            sa.column("data_type"), sa.column("is_nullable"), schema="information_schema",
        )
        deadline_column = sa.select(columns.c.data_type, columns.c.is_nullable).where(
            columns.c.table_schema == sa.func.current_schema(),
            columns.c.table_name == "batches", columns.c.column_name == "deadline_at",
        )
        async with remote_exec_engine.connect() as conn:
            column = (await conn.execute(deadline_column)).one()
            assert column.data_type == "timestamp with time zone" and column.is_nullable == "YES"
            assert {row.id: row.deadline_at for row in await conn.execute(ids.add_columns(batches.c.deadline_at))} == {
                existing: None, new: None,
            }
        await asyncio.to_thread(migrate, remote_exec_engine, "0020", downgrade=True)
        async with remote_exec_engine.connect() as conn:
            assert (await conn.execute(deadline_column)).one_or_none() is None
            assert set(await conn.scalars(ids)) == {existing, new}
        assert await version(remote_exec_engine) == "0020"
    finally:
        await asyncio.to_thread(migrate, remote_exec_engine, "head")


async def test_call_results_table_upgrades_and_downgrades(remote_exec_engine: AsyncEngine) -> None:
    await asyncio.to_thread(migrate, remote_exec_engine, "0022", downgrade=True)
    try:
        existing = await legacy_batch(remote_exec_engine)
        kept = await legacy_batch(remote_exec_engine)
        await asyncio.to_thread(migrate, remote_exec_engine, "0023")
        assert await version(remote_exec_engine) == "0023"
        metadata = sa.MetaData()
        async with remote_exec_engine.begin() as connection:
            await connection.run_sync(metadata.reflect, only=("batches", "call_results"))
            batches = metadata.tables["batches"]
            results = metadata.tables["call_results"]
            assert list(results.primary_key.columns.keys()) == ["call_id", "attempt_token", "seq"]
            record = {"call_id": existing, "attempt_token": uuid4(), "seq": 0, "cursor": 1, "content": b"result"}
            await connection.execute(results.insert().values(record))
            for repeat in (record | {"cursor": 2}, record | {"seq": 1}):
                nested = await connection.begin_nested()
                with pytest.raises(sa.exc.IntegrityError):
                    await connection.execute(results.insert().values(repeat))
                await nested.rollback()
            await connection.execute(batches.delete().where(batches.c.id == existing))
            assert await connection.scalar(sa.select(sa.func.count()).select_from(results)) == 0
        await asyncio.to_thread(migrate, remote_exec_engine, "0022", downgrade=True)
        assert await version(remote_exec_engine) == "0022"
        async with remote_exec_engine.connect() as connection:
            assert "call_results" not in await connection.run_sync(lambda sync: sa.inspect(sync).get_table_names())
            assert (await connection.scalars(
                sa.select(batches.c.id).where(batches.c.id.in_((existing, kept)))
            )).all() == [kept]
    finally:
        await asyncio.to_thread(migrate, remote_exec_engine, "head")
