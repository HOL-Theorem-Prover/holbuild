"""Check the result records at the HTTP and export CLI boundaries."""

import asyncio
import os
import sys
from datetime import UTC, datetime, timedelta
from pathlib import Path
from uuid import UUID

import httpx
import pytest
import sqlalchemy as sa
from pydantic import BaseModel
from sqlalchemy.ext.asyncio import AsyncEngine

from helpers import (
    CLIENT,
    WORKER,
    FakeCache,
    ac_key,
    batch_text,
    claim,
    claim_on,
    complete,
    complete_built,
    expect_states,
    input_key,
    result,
    run_on,
    states,
    submit,
    submit_text,
)
from test_records import (
    test_oversized_start_memory_is_a_bad_result as test_oversized_start_memory_is_a_bad_result,
    test_summary_counts_a_save_without_a_host_as_a_miss as test_summary_counts_a_save_without_a_host_as_a_miss,
)

from .conftest import Backend


class ExportRow(BaseModel):
    type: str
    id: UUID | int | None = None
    batch_id: UUID | None = None
    attempt_token: UUID | None = None
    action_key: str | None = None
    outcome: str | None = None
    recorded_from_submission: bool | None = None


async def export_rows(engine: AsyncEngine, backend: Backend, since: datetime) -> list[ExportRow]:
    root = Path(__file__).resolve().parents[2]
    command = (backend.command[0],) if backend.name == "rust" else ("sh", str(root / "entrypoint.sh"))
    url = engine.url
    if backend.name == "rust":
        url = url.set(drivername="postgresql")
    process = await asyncio.create_subprocess_exec(
        *command,
        "export-attempts",
        "--since",
        since.isoformat(),
        "--until",
        datetime.now(UTC).isoformat(),
        cwd=root,
        env={
            **os.environ,
            "PATH": f"{Path(sys.executable).parent}:{os.environ['PATH']}",
            "REMOTE_EXEC_DATABASE_URL": url.render_as_string(hide_password=False),
        },
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
    )
    try:
        async with asyncio.timeout(5):
            out, err = await process.communicate()
    finally:
        if process.returncode is None:
            process.kill()
            await process.wait()
    assert process.returncode == 0, err.decode()
    return [ExportRow.model_validate_json(line) for line in out.splitlines()]


async def test_export_entrypoint_writes_http_submission_and_completion(
    http: httpx.AsyncClient,
    coordinator_binary: Backend,
    remote_exec_engine: AsyncEngine,
    cache: FakeCache,
) -> None:
    start = datetime.now(UTC) - timedelta(seconds=1)
    batch = UUID(await submit(http, ["a"]))
    lease = await claim(http)
    assert lease is not None
    token = UUID(lease["attempt_token"])
    await complete_built(http, cache, str(token), "a")

    rows = await export_rows(remote_exec_engine, coordinator_binary, start)
    assert rows[0].id == batch and rows[0].recorded_from_submission
    assert {row.type for row in rows} >= {"batch", "action", "action_event", "attempt", "coordinator_coverage"}
    [attempt] = [row for row in rows if row.type == "attempt"]
    assert attempt.batch_id == batch
    assert attempt.attempt_token == token
    assert attempt.action_key == input_key("a")
    assert attempt.outcome == "built"


class CheckWait(BaseModel):
    median_seconds: float | None


class CheckSummary(BaseModel):
    checks: int
    shape_checks: int
    rechecks: int
    hits: int
    misses: dict[str, int]
    first_wait: CheckWait
    recheck_wait: CheckWait


@pytest.mark.parametrize("away", (False, True))
@pytest.mark.parametrize("restart", ("never", "before_save", "after_save"))
@pytest.mark.parametrize("marked_saver", (False, True))
async def test_summary_uses_persistent_saver_and_check_seeds_after_restart(
    http: httpx.AsyncClient,
    replica: httpx.AsyncClient,
    coordinator_binary: Backend,
    remote_exec_engine: AsyncEngine,
    cache: FakeCache,
    away: bool,
    restart: str,
    marked_saver: bool,
) -> None:
    checkout = "b" * 64
    first = await run_on(http, cache, "saver", "first", "theory", None, saves=False, checkout=checkout)
    await submit_text(
        http,
        batch_text(["save"], theories={"save": "theory"}),
        params={"probe": "true" if marked_saver else "false"},
        checkout=checkout,
    )
    saving = await claim_on(http, "saver")
    assert saving is not None
    token = saving["attempt_token"]
    cache.keys.add(ac_key("save"))
    start_memory = 8 << 30
    record = result("save", "built", checkpoint_target="true", phase_ms="resctxn:1", start_memory=f"{start_memory},0.1")
    writer = replica if restart == "before_save" else http
    completed = await complete(writer, token, record)
    assert completed.is_success, completed.text
    since = datetime.now(UTC)
    await submit_text(http, batch_text(["repeat"], theories={"repeat": "theory"}), checkout=checkout)
    claimant = http if restart == "never" else replica
    leased = await claim_on(claimant, "away" if away else "saver")
    assert leased is not None and leased["checkout"] == checkout
    await complete_built(claimant, cache, leased["attempt_token"], "repeat")
    data = await http.get(
        "/v1/checks/summary",
        params={"since": since.isoformat(), "until": datetime.now(UTC).isoformat()},
        headers=CLIENT,
    )
    assert data.is_success, data.text
    summary = CheckSummary.model_validate_json(data.content)
    assert summary.checks == summary.shape_checks == summary.rechecks == 1
    assert summary.hits == int(not away)
    assert sum(summary.misses.values()) == int(away)
    assert (summary.first_wait.median_seconds is None) == (restart == "never")
    assert (summary.recheck_wait.median_seconds is not None) == (restart == "never")
    assert checkout not in data.text and "saver" not in data.text and "pkg:theory" not in data.text
    assert (await http.get("/v1/checks/summary", headers=WORKER)).status_code in (401, 403)
    assert (await http.get("/v1/checks/export", headers=CLIENT)).status_code == 404

    rows = await export_rows(remote_exec_engine, coordinator_binary, since)
    seeds = {row.type: str(row.attempt_token) for row in rows if row.type in ("saving_seed", "check_seed")}
    assert seeds == {"saving_seed": token, "check_seed": token if marked_saver else first}
    attempts = sa.table(
        "attempts",
        *(
            sa.column(name)
            for name in (
                "attempt_token",
                "saved",
                "resume_kind",
                "start_mem_available",
                "start_read_at",
                "ended_at",
            )
        ),
    )
    async with remote_exec_engine.connect() as conn:
        saved = (await conn.execute(sa.select(attempts).where(attempts.c.attempt_token == UUID(token)))).one()
    assert saved.saved and saved.resume_kind == "context" and saved.start_mem_available == start_memory
    assert saved.start_read_at < saved.ended_at


async def test_release_record_is_committed_before_a_peer_can_take_the_action(
    http: httpx.AsyncClient, remote_exec_engine: AsyncEngine
) -> None:
    owner = UUID(await submit(http, ["a"]))
    first = await claim(http)
    assert first is not None
    peer = UUID(await submit(http, ["a"]))
    async with remote_exec_engine.begin() as hold:
        await hold.exec_driver_sql("SELECT id FROM batches WHERE id = $1 FOR UPDATE", (peer,))
        completed = await complete(http, first["attempt_token"], result("a", "failed", "proof"))
        assert completed.is_success, completed.text
        async with remote_exec_engine.connect() as observer:
            release = await observer.exec_driver_sql(
                "SELECT released_at FROM build_releases WHERE batch_id = $1 AND input_key = $2",
                (owner, input_key("a")),
            )
            released_at = release.scalar_one()

    second = await claim(http, wait_s=1)
    assert second is not None and second["batch_id"] == str(peer)
    async with remote_exec_engine.connect() as observer:
        attempt = await observer.exec_driver_sql(
            "SELECT leased_at FROM attempts WHERE attempt_token = $1", (UUID(second["attempt_token"]),)
        )
        assert released_at <= attempt.scalar_one()


async def test_a_completed_builds_peers_wait_for_their_release_transaction(
    http: httpx.AsyncClient,
    remote_exec_engine: AsyncEngine,
    cache: FakeCache,
) -> None:
    owner = await submit(http, ["a"])
    original = await claim(http)
    assert original is not None and original["batch_id"] == owner
    copies = [await submit(http, ["a", "c"], [("c", "a")]) for _ in range(3)]
    batches = sa.table("batches", sa.column("id"))
    async with remote_exec_engine.begin() as hold:
        await hold.execute(
            sa.select(batches.c.id).where(batches.c.id.in_([UUID(batch) for batch in copies])).with_for_update()
        )
        await complete_built(http, cache, original["attempt_token"], "a")
        assert [await states(http, batch) for batch in copies] == [{"a": "ready", "c": "waiting"}] * len(copies)
        assert await claim(http) is None
    for batch in copies:
        await expect_states(http, batch, {"a": "done", "c": "ready"})
    attempts = sa.table("attempts", sa.column("action_key"))
    async with remote_exec_engine.connect() as conn:
        assert (
            await conn.scalar(
                sa.select(sa.func.count()).select_from(attempts).where(attempts.c.action_key == input_key("a"))
            )
            == 1
        )
