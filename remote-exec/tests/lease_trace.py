"""Test-only recorder of the coordinator's lease protocol: every committed change of an ``actions``, ``leases`` or
``batches`` row, with the writer that made it, so that recorded runs can be checked against a formal model of the
protocol kept outside this repository.

``conftest.py`` registers this plugin only when ``REMOTE_EXEC_LEASE_TRACE`` names an output file; otherwise nothing
here is imported. Once a test database is migrated, row triggers on the three tables log each change with its
transaction, the transaction's ``now()`` and its writer's tag, and a deferred trigger numbers the writing transactions
as they reach commit. The numbers follow commit order only between transactions whose locks conflict: both write a
common row, or one locks a row ``FOR UPDATE`` (a batch's exclusive lock) that the other locks or writes. Others, such as
two holders of a batch's ``FOR SHARE`` lock, may commit in the other order.

Wrappers around the coordinator's methods set the writer of what each one writes:

- ``{"w": "worker", "tok": t}``: a worker's request with attempt token ``t`` (``heartbeat``, ``complete``,
  ``outlined``); ``{"w": "claim"}``: a claim, whose token is that of the lease it inserts;
- ``{"w": "reaper", "tok": t}``: ``_end_lease`` of lease ``t`` that was neither unheld nor given back;
- ``{"w": "coord"}``: every other method that opens a transaction;
- ``"sub": "coord"`` added to the writer of each statement of a cross-action helper (``_requeue``, ``_skip``,
  ``_end_batch``, ``_cancel_unfinished``, ``_finish_if_done``, ``_add_edge``) and of ``REVOKE_AHEAD``.

Each tag carries the method (``m``), the coordinator's ``max_attempts`` and ``lease_seconds`` (``cfg``) and the line of
coordinator code that ran the statement (``site``). One hook on the database cursor closes every statement with a
comment holding its writer, which the trigger reads from the query text; the hook runs no SQL of its own.

The recorder fails closed. A writer counts only in the asyncio task that set it and only for transactions its method
opens (or, for the pairs in ``NESTED``, a helper it calls). A statement run by test code (the innermost frame of code
in this directory) is ``{"w": "test"}``; any other untagged one is ``{"w": "unclassified", "site": ...}``, and one that
reached the database without passing the hook is ``{"w": "unclassified", "site": "trigger"}``.

Output: one JSON line per test, ``{"nodeid", "outcome", "commits": {xid: rank}, "rows": [...]}``.
"""

import ast
import asyncio
import functools
import inspect
import json
import os
import sys
import sysconfig
import threading
from collections.abc import Awaitable, Callable, Iterator
from contextvars import ContextVar
from dataclasses import dataclass
from pathlib import Path
from types import FrameType
from typing import Any

import asyncpg
import greenlet
import pytest
from sqlalchemy.dialects.postgresql.asyncpg import AsyncAdapt_asyncpg_cursor
from sqlalchemy.ext.asyncio import AsyncEngine

from remote_exec import coordinator as coordinator_module
from remote_exec.coordinator import Coordinator
from remote_exec.coordinator.sql import REVOKE_AHEAD

OUTPUT = "REMOTE_EXEC_LEASE_TRACE"
MARK = "lease_trace"
TESTS_DIR = Path(__file__).resolve().parent
COORDINATOR_FILE = Path(coordinator_module.__file__).resolve()
LIBRARIES = {Path(sysconfig.get_path(name)).resolve() for name in ("stdlib", "platstdlib", "purelib", "platlib")}
# A wrapped method whose transactions a helper it calls opens: (helper, method).
NESTED = {
    ("_claim", "claim"),
    ("_claim_run", "claim"),
    ("_claim_ahead_in", "claim"),
    ("_end_lease", "give_back"),
    ("_end_lease", "_end_unheld"),
}
CROSS_ACTION_HELPERS = ("_requeue", "_skip", "_end_batch", "_cancel_unfinished", "_finish_if_done", "_add_edge")
WORKER_REQUESTS = ("heartbeat", "complete", "outlined")
COORDINATOR_METHODS = (
    "submit", "cancel", "give_back", "release_unheld", "_end_unheld", "release", "_release_batch", "_run_releases",
    "_finish_peers", "_requeue_evicted", "fail_overdue", "finish_done", "_finish_when_done", "delete_expired", "sweep",
    "scale", "_run_scales", "_record_peak", "_log_counted", "queue", "changes", "get",
)  # fmt: skip
# The text of REVOKE_AHEAD up to its first parameter, which compiling leaves as it is.
REVOKE_AHEAD_START = REVOKE_AHEAD.text[: REVOKE_AHEAD.text.index(":")]

TABLES = ("actions", "leases", "batches")
DDL = [
    (
        "CREATE TABLE lease_trace (seq bigserial PRIMARY KEY, xid text, now_us bigint, tag jsonb, tbl text, op text, "
        "old jsonb, new jsonb)"
    ),
    "CREATE TABLE lease_trace_commit (xid text PRIMARY KEY, rank bigserial)",
    f"""CREATE FUNCTION lease_trace_row() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO lease_trace (xid, now_us, tag, tbl, op, old, new) VALUES (
    pg_current_xact_id()::text, (extract(epoch FROM now()) * 1000000)::bigint,
    coalesce(substring(current_query() FROM '\\n/\\* {MARK} ([^\\n]*) \\*/$')::jsonb,
             '{{"w": "unclassified", "site": "trigger"}}'),
    TG_TABLE_NAME, TG_OP,
    CASE WHEN TG_OP <> 'INSERT' THEN to_jsonb(OLD) END, CASE WHEN TG_OP <> 'DELETE' THEN to_jsonb(NEW) END);
  RETURN NULL;
END $$""",
    """CREATE FUNCTION lease_trace_commit() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO lease_trace_commit (xid) VALUES (pg_current_xact_id()::text) ON CONFLICT DO NOTHING;
  RETURN NULL;
END $$""",
    *(
        f"CREATE TRIGGER lease_trace_row AFTER INSERT OR UPDATE OR DELETE ON {table} "
        "FOR EACH ROW EXECUTE FUNCTION lease_trace_row()"
        for table in TABLES
    ),
    *(
        f"CREATE CONSTRAINT TRIGGER lease_trace_commit AFTER INSERT OR UPDATE OR DELETE ON {table} "
        "DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION lease_trace_commit()"
        for table in TABLES
    ),
]
DRAIN = [
    "SELECT seq, xid, now_us, tag::text, tbl, op, old::text, new::text FROM lease_trace ORDER BY seq",
    "SELECT xid, rank FROM lease_trace_commit",
]

Tag = dict[str, object]


@dataclass(frozen=True)
class Writer:
    """The writer a wrapped method set, the task it runs in and the method."""

    tag: Tag
    task: asyncio.Task[Any] | None
    method: str


_writer: ContextVar[Writer | None] = ContextVar("lease_trace_writer", default=None)


def _openers() -> set[str]:
    """Find connection openers and callers that enter their connection contexts."""
    names: set[str] = set()
    contexts: dict[str, set[str]] = {}
    for function in ast.walk(ast.parse(COORDINATOR_FILE.read_text())):
        if not isinstance(function, ast.FunctionDef | ast.AsyncFunctionDef):
            continue
        todo = list(function.body)
        while todo:
            node = todo.pop()
            if isinstance(node, ast.FunctionDef | ast.AsyncFunctionDef | ast.Lambda):
                continue
            if (
                isinstance(node, ast.Attribute)
                and node.attr in ("begin", "connect")
                and isinstance(node.value, ast.Attribute)
                and node.value.attr == "engine"
            ):
                names.add(function.name)
            if isinstance(node, ast.AsyncWith):
                for item in node.items:
                    call = item.context_expr
                    if (
                        isinstance(call, ast.Call) and isinstance(call.func, ast.Attribute)
                        and isinstance(call.func.value, ast.Name) and call.func.value.id == "self"
                    ):
                        contexts.setdefault(function.name, set()).add(call.func.attr)
            todo.extend(ast.iter_child_nodes(node))
    return names | {caller for caller, helpers in contexts.items() if not helpers.isdisjoint(names)}


def _frames() -> Iterator[FrameType]:
    """The caller's stack, innermost first. An async connection runs a statement in a greenlet whose stack ends where
    it was switched to, so the walk goes on in the greenlet that switched to it."""
    frame: FrameType | None = sys._getframe(1)
    current: greenlet.greenlet | None = greenlet.getcurrent()
    while current is not None:
        while frame is not None:
            yield frame
            frame = frame.f_back
        current = current.parent
        frame = current.gr_frame if current is not None else None


@functools.cache
def _own(filename: str) -> Path | None:
    """The file of this repository's code a frame runs, or None for Python's, a library's or this recorder's."""
    if filename.startswith("<"):
        return None
    path = Path(filename).resolve()
    if path == Path(__file__).resolve() or any(path.is_relative_to(library) for library in LIBRARIES):
        return None
    return path


class Recorder:
    def __init__(self, output: Path) -> None:
        self.output = output
        self.openers = _openers()
        self.installed: set[str] = set()
        self.outcomes: dict[str, str] = {}

    def tag(self) -> Tag:
        """The writer of the statement the caller runs."""
        site = None
        opener = None
        for frame in _frames():
            path = _own(frame.f_code.co_filename)
            if path is None:
                continue
            if site is None:
                if path.is_relative_to(TESTS_DIR):
                    return {"w": "test", "site": f"{path.name}:{frame.f_lineno}:{frame.f_code.co_name}"}
                site = f"{path.name}:{frame.f_lineno}:{frame.f_code.co_name}"
            if path == COORDINATOR_FILE and frame.f_code.co_name in self.openers:
                opener = frame.f_code.co_name
                break
        writer = _writer.get()
        task = asyncio.current_task() if _in_loop() else None
        if (
            writer is None
            or writer.task is not task
            or not (opener == writer.method or (opener, writer.method) in NESTED)
        ):
            return {
                "w": "unclassified",
                "site": site or "unknown",
                "opener": opener,
                "inherited": None if writer is None else writer.method,
            }
        return {**writer.tag, "site": site}

    def tagged(self, operation: str) -> str:
        tag = self.tag()
        if operation.startswith(REVOKE_AHEAD_START) and tag["w"] not in ("test", "unclassified"):
            tag = {**tag, "sub": "coord"}
        payload = json.dumps(tag, default=str).replace("*/", "*\\/")  # JSON reads "\/" as "/"
        # On a line of its own after the statement, so a trailing ``--`` comment can't swallow it.
        return f"{operation}\n/* {MARK} {payload} */"

    def install_triggers(self, url: str) -> None:
        if url in self.installed:
            return

        async def install(connection: asyncpg.Connection) -> None:
            for statement in DDL:
                await connection.execute(statement)

        _on_thread(url, install)
        self.installed.add(url)

    def drain(self, url: str, nodeid: str) -> None:
        """Append the changes logged since the last drain as ``nodeid``'s record."""

        async def drain(connection: asyncpg.Connection) -> tuple[list[asyncpg.Record], list[asyncpg.Record]]:
            async with connection.transaction():
                rows, commits = [await connection.fetch(query) for query in DRAIN]
                await connection.execute("DELETE FROM lease_trace; DELETE FROM lease_trace_commit")
            return rows, commits

        rows, commits = _on_thread(url, drain)
        record = {
            "nodeid": nodeid,
            "outcome": self.outcomes.get(nodeid, "?"),
            "commits": {commit["xid"]: commit["rank"] for commit in commits},
            "rows": [
                {
                    "seq": row["seq"],
                    "xid": row["xid"],
                    "now_us": row["now_us"],
                    "writer": json.loads(row["tag"]),
                    "tbl": row["tbl"],
                    "op": row["op"],
                    "old": None if row["old"] is None else json.loads(row["old"]),
                    "new": None if row["new"] is None else json.loads(row["new"]),
                }
                for row in rows
            ],
        }
        with self.output.open("a") as out:
            out.write(json.dumps(record) + "\n")


def _in_loop() -> bool:
    try:
        asyncio.get_running_loop()
    except RuntimeError:
        return False
    return True


def _on_thread[R](url: str, use: Callable[[asyncpg.Connection], Awaitable[R]]) -> R:
    """Run ``use`` on a connection of its own, on a thread of its own: the tests' event loop is busy."""
    result: list[R] = []
    error: list[BaseException] = []

    async def run() -> None:
        connection = await asyncpg.connect(url)
        try:
            result.append(await use(connection))
        finally:
            await connection.close()

    def thread() -> None:
        try:
            asyncio.run(run())
        except BaseException as e:  # noqa: BLE001 - re-raised on the caller's thread
            error.append(e)

    worker = threading.Thread(target=thread)
    worker.start()
    worker.join()
    if error:
        raise error[0]
    return result[0]


def _wrap(name: str, tag_of: Callable[[Coordinator, inspect.BoundArguments], Tag | None]) -> None:
    """Make the writer of what ``Coordinator.<name>`` writes ``tag_of(...)``; None leaves its caller's."""
    original = getattr(Coordinator, name)
    signature = inspect.signature(original)

    @functools.wraps(original)
    async def wrapper(self: Coordinator, *args: Any, **kwargs: Any) -> Any:
        tag = tag_of(self, signature.bind(self, *args, **kwargs))
        if tag is None:
            return await original(self, *args, **kwargs)
        cfg = [self.settings.max_attempts, self.settings.lease_seconds]
        token = _writer.set(Writer({**tag, "m": name, "cfg": cfg}, asyncio.current_task(), name))
        try:
            return await original(self, *args, **kwargs)
        finally:
            _writer.reset(token)

    setattr(Coordinator, name, wrapper)


def _wrap_cross_action(name: str) -> None:
    """Mark ``sub="coord"`` on the writer of each statement ``Coordinator.<name>`` runs."""
    original = getattr(Coordinator, name)

    @functools.wraps(original)
    async def wrapper(self: Coordinator, *args: Any, **kwargs: Any) -> Any:
        writer = _writer.get()
        if writer is None:
            return await original(self, *args, **kwargs)
        token = _writer.set(Writer({**writer.tag, "sub": "coord"}, writer.task, writer.method))
        try:
            return await original(self, *args, **kwargs)
        finally:
            _writer.reset(token)

    setattr(Coordinator, name, wrapper)


def _wrap_cursor(recorder: Recorder) -> None:
    execute = AsyncAdapt_asyncpg_cursor.execute
    executemany = AsyncAdapt_asyncpg_cursor.executemany

    def tagged_execute(self: AsyncAdapt_asyncpg_cursor, operation: str, parameters: Any = None) -> Any:
        return execute(self, recorder.tagged(operation), parameters)

    def tagged_executemany(self: AsyncAdapt_asyncpg_cursor, operation: str, seq_of_parameters: Any) -> Any:
        return executemany(self, recorder.tagged(operation), seq_of_parameters)

    AsyncAdapt_asyncpg_cursor.execute = tagged_execute  # type: ignore[method-assign]
    AsyncAdapt_asyncpg_cursor.executemany = tagged_executemany  # type: ignore[method-assign]


_recorder: Recorder | None = None


def pytest_configure(config: pytest.Config) -> None:
    global _recorder
    _recorder = Recorder(Path(os.environ[OUTPUT]))
    _wrap_cursor(_recorder)
    _wrap("claim", lambda self, call: {"w": "claim"})
    for name in WORKER_REQUESTS:
        _wrap(name, lambda self, call: {"w": "worker", "tok": str(call.arguments["token"])})
    _wrap("expire_leases", lambda self, call: {"w": "reaper"})
    _wrap(
        "_end_lease",
        lambda self, call: None
        if call.arguments.get("unheld") or call.arguments.get("given_back")
        else {"w": "reaper", "tok": str(call.arguments["token"])},
    )
    for name in COORDINATOR_METHODS:
        _wrap(name, lambda self, call: {"w": "coord"})
    for name in CROSS_ACTION_HELPERS:
        _wrap_cross_action(name)


@pytest.hookimpl(wrapper=True)
def pytest_runtest_makereport(item: pytest.Item, call: pytest.CallInfo[None]) -> Iterator[None]:
    report = yield
    if report.when == "call" or (report.when == "setup" and report.outcome != "passed"):
        assert _recorder is not None
        _recorder.outcomes[item.nodeid] = report.outcome
    return report


@pytest.fixture(autouse=True)
def lease_trace(request: pytest.FixtureRequest, remote_exec_engine: AsyncEngine) -> Iterator[None]:
    """Record the test's changes. Set up before and torn down after the test's other fixtures, so the record holds
    what the coordinator fixture's teardown writes too."""
    assert _recorder is not None
    url = remote_exec_engine.url.set(drivername="postgresql").render_as_string(hide_password=False)
    _recorder.install_triggers(url)
    yield
    _recorder.drain(url, request.node.nodeid)
