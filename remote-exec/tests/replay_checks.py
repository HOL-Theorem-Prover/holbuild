"""Replay exported fleet traffic against a private PostgreSQL database and the real coordinator.

Run from remote-exec with PYTHONPATH=. uv run --frozen python tests/replay_checks.py --help.
"""

import argparse
import asyncio
import heapq
import json
import logging
import os
import re
import sys
import time
from collections import Counter
from collections.abc import Awaitable, Callable
from contextlib import asynccontextmanager
from dataclasses import asdict, dataclass, field, replace
from datetime import UTC, datetime, timedelta
from pathlib import Path
from unittest.mock import patch
from uuid import UUID, uuid4

import httpx
import sqlalchemy as sa
from conftest import upgrade
from helpers import FakeCache, make_settings
from replay_day import AttemptPlan, Day, Placement, Presence, Submission
from replay_queue import rebuild
from replay_report import report, windows
from sqlalchemy.engine import make_url
from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine, create_async_engine

from remote_exec.coordinator import RESUME_KINDS, Coordinator, saved_state
from remote_exec.coordinator import records as r
from remote_exec.coordinator.export import ActionEventRow, AttemptRow, BatchRow, export_attempts
from remote_exec.coordinator.models import Claim, HostReport
from remote_exec.formats import Missing, Result, WorkerKind
from remote_exec.memory_shadow import DEFAULT_CHARGE_MIB, STARTUP_SECONDS, start_memory_decision

__all__ = ["Arm", "Replay", "replay_database"]

SECOND = timedelta(seconds=1)
WINDOW = timedelta(minutes=30)
CLAIM_WAIT_SECONDS = 20.0
CLAIM_RETRY = timedelta(seconds=5)
SQL_CLOCK = re.compile(r"\b(now|statement_timestamp|clock_timestamp)\(\)")
DEFAULT_BURST_WORKERS = 576
LOG = logging.getLogger(__name__)


@dataclass(frozen=True)
class Arm:
    divisor: int = 0
    n: int = 2
    turnaround: float = 0.5
    multiplier: float = 1.0
    restart: bool = True
    reload: bool = False
    first: float = 0.5
    all_kept: bool = False


@dataclass
class Worker:
    where: Placement
    kind: WorkerKind = "ordinary"
    polling: asyncio.Task[Claim | None] | None = None
    polled_at: datetime | None = None
    next_poll: datetime | None = None
    claim: Claim | None = None
    state: str = "waiting"
    started: datetime | None = None
    until: datetime | None = None

    @property
    def host(self) -> str:
        return self.where.host

    @property
    def name(self) -> str:
        return self.where.worker

    @property
    def idle(self) -> bool:
        return self.state == "waiting" and self.claim is None


@dataclass(order=True)
class Event:
    at: datetime
    order: int
    run: Callable[[], Awaitable[None]] = field(compare=False)


@dataclass
class RoomTime:
    above_base_seconds: float = 0.0
    at_cap_seconds: float = 0.0


@dataclass
class ReplayResult:
    rows: list[AttemptRow]
    events: list[ActionEventRow]
    batch_ends: dict[UUID, datetime | None]
    room: dict[str, dict[int, RoomTime]]
    refusals: Counter[str]
    unobserved: int


@asynccontextmanager
async def replay_database(admin_url: str):
    """Every arm has its own disposable database and never modifies a database supplied by the caller."""
    database = "replay_" + uuid4().hex
    url = make_url(admin_url)
    admin = create_async_engine(url, isolation_level="AUTOCOMMIT")
    engine = create_async_engine(url.set(database=database), pool_size=40, max_overflow=0)
    try:
        async with admin.connect() as conn:
            await conn.exec_driver_sql(f'CREATE DATABASE "{database}"')
        await asyncio.to_thread(upgrade, url.set(database=database))
        yield engine
    finally:
        await engine.dispose()
        async with admin.connect() as conn:
            await conn.exec_driver_sql(f'DROP DATABASE IF EXISTS "{database}" WITH (FORCE)')
        await admin.dispose()


class Replay:
    def __init__(
        self,
        engine: AsyncEngine,
        day: Day,
        arm: Arm,
        *,
        taken_host: str | None = None,
        taken_at: datetime | None = None,
    ):
        self.engine = engine
        self.day = day
        self.arm = arm
        self.taken_host = taken_host
        self.taken_at = taken_at
        self.host_lost = False
        self.now = day.since
        self.fake_cache = FakeCache()
        self.cache = httpx.AsyncClient(
            base_url="http://cache.test",
            transport=httpx.MockTransport(self.fake_cache.handle),
        )
        self.quarantine_sleeps: set[asyncio.Task] = set()
        self.coordinator = self._coordinator()
        self.attempts = AttemptPlan(day)
        self.workers: dict[str, Worker] = {}
        self.events: list[Event] = []
        self.order = 0
        self.windows = windows(day.since, day.until)
        self.room: dict[str, dict[int, RoomTime]] = {name: {} for name in self.windows}
        self.preclaim_refusals: set[tuple[tuple[UUID, str], str, str]] = set()
        self.refusals: Counter[str] = Counter()
        self.unobserved = 0
        self.saved: list[tuple[datetime, str, str]] = []
        self.check_hosts: set[str] = set()
        self.check_epochs: Counter[str] = Counter()

    def _coordinator(self) -> Coordinator:
        warm = sum(base for base in self.day.sizes.values() if base == 7)
        settings = make_settings(
            cache_url="http://cache.test",
            warm_workers=warm,
            max_burst_workers=DEFAULT_BURST_WORKERS,
            checks_above_base_per_32=self.arm.n,
        )
        c = Coordinator(self.engine, self.cache, settings)
        c.clock = lambda: self.now
        c.quarantine_pause = self._quarantine_pause
        c.check_turnaround_seconds = self.arm.turnaround
        c.first_check_seconds = self.arm.first
        c.first_checks_all_kept = self.arm.all_kept
        return c

    async def _quarantine_pause(self, delay: float) -> None:
        task = asyncio.current_task()
        assert task is not None
        self.quarantine_sleeps.add(task)
        try:
            await asyncio.sleep(delay)
        finally:
            self.quarantine_sleeps.remove(task)

    def _clock_sql(self, _conn, _cursor, statement, parameters, _context, executemany):
        if not SQL_CLOCK.search(statement):
            return statement, parameters
        position = len(parameters[0] if executemany else parameters) + 1
        sql = SQL_CLOCK.sub(f"CAST(${position} AS timestamptz)", statement)
        if executemany:
            return sql, [(*row, self.now) for row in parameters]
        return sql, (*parameters, self.now)

    def at(self, when: datetime, run: Callable[[], Awaitable[None]]) -> None:
        if self.now <= when < self.day.until:
            self.order += 1
            heapq.heappush(self.events, Event(when, self.order, run))

    async def run(self) -> ReplayResult:
        loop = asyncio.get_running_loop()
        origin = loop.time()
        sa.event.listen(self.engine.sync_engine, "before_cursor_execute", self._clock_sql, retval=True)
        try:
            with patch.object(loop, "time", lambda: origin + (self.now - self.day.since).total_seconds()):
                await self._initialize()
                await self._drive(loop, origin)
                await self._stop_polling()
                await self.coordinator.flush_spans(stopping=True)
            rows, events, batch_ends = [], [], {}
            async for row in export_attempts(self.engine, self.day.since, self.day.until):
                if isinstance(row, AttemptRow) and row.type == "attempt":
                    rows.append(row)
                elif isinstance(row, ActionEventRow):
                    events.append(row)
                elif isinstance(row, BatchRow):
                    batch_ends[row.id] = row.ended_at
            return ReplayResult(rows, events, batch_ends, self.room, self.refusals, self.unobserved)
        finally:
            await self._stop_polling()
            sa.event.remove(self.engine.sync_engine, "before_cursor_execute", self._clock_sql)
            await self.cache.aclose()

    async def _drive(self, loop: asyncio.AbstractEventLoop, origin: float) -> None:
        self._poll()
        await self._settle()
        while self.now < self.day.until:
            timers = [t.when() for t in loop._scheduled if not t.cancelled() and t.when() > loop.time()]
            next_tick = self.events[0].at if self.events else self.day.until
            if timers:
                next_tick = min(next_tick, self.day.since + timedelta(seconds=min(timers) - origin))
            if next_tick <= self.now:
                next_tick = self.now + timedelta(microseconds=1)
            self._charge_room(next_tick - self.now)
            self.now = min(self.day.until, next_tick)
            while self.events and self.events[0].at <= self.now:
                await heapq.heappop(self.events).run()
            self._poll()
            await self._settle()

    async def _initialize(self) -> None:
        start = self.day.since
        await self._restore_queue()
        self.fake_cache.keys.update(self.day.cached_before_start)
        for key, evicted, last_built in self.day.recorded_evictions:
            if evicted <= start:
                if self.day.cached_before_start.get(key, evicted) <= evicted:
                    self.fake_cache.keys.discard(key)
            elif last_built is None or last_built <= start:
                self.at(evicted, lambda key=key: self._evict(key))
        self._restore_saves(start)
        await self.coordinator.record_startup()
        for batch in self.day.batches.values():
            if batch.row.created_at > start:
                self.at(batch.row.created_at, lambda batch=batch: self._submit(batch))
            if batch.row.ended_at and batch.row.state == "cancelled":
                self.at(batch.row.ended_at, lambda batch=batch: self.coordinator.cancel(batch.row.id))
        for span in self.day.presence:
            if span.until > start:
                self.at(max(start, span.at), lambda span=span: self._worker_state(span))
        for host, samples in self.day.readings.items():
            previous = self.day.memory(host, start)
            if previous is not None:
                self.at(start, lambda host=host, sample=previous: self._report(host, sample.available))
            for sample in samples:
                if sample.at > start:
                    self.at(sample.at, lambda host=host, sample=sample: self._report(host, sample.available))
        if self.taken_host is not None and self.taken_at is not None:
            self.at(self.taken_at, self._take_host)
        if self.arm.restart:
            at = start.replace(hour=17, minute=30, second=0, microsecond=0)
            self.at(at if at >= start else at + timedelta(days=1), self._restart)

    def _restore_saves(self, start: datetime) -> None:
        saves = {row.attempt_token: row for row in self.day.seeds + self.day.attempts if row.saved}
        latest: dict[str, AttemptRow] = {}
        for row in sorted(saves.values(), key=lambda row: (row.ended_at or start, row.attempt_token)):
            end, host, key = row.ended_at, row.host, row.locality_key
            if end is None or end > start or host is None or key is None:
                continue
            self.coordinator.locality_index.remember_saver(host, key)
            self.saved.append((end, host, key))
            latest[key] = row
            if row.published_at is not None and row.published_at > start:
                self.at(
                    row.published_at,
                    lambda row=row: self.coordinator.published(row.attempt_token, bool(row.published_ok)),
                )
        for key, row in latest.items():
            if row.published_at is not None and row.published_at > start:
                self.coordinator._register_publication(
                    key,
                    row.host,
                    row.attempt_token,
                    elapsed=(start - row.ended_at).total_seconds(),
                )

    async def _restore_queue(self) -> None:
        queue = rebuild(self.day.rows, self.now)
        active = {
            batch_id
            for batch_id, batch in self.day.batches.items()
            if batch.row.created_at <= self.now and (batch.row.ended_at is None or batch.row.ended_at > self.now)
        }
        open_attempts = {row.attempt_token: row for row in self.day.attempts if row.attempt_token in queue.leases}
        expired = [
            row
            for row in self.day.attempts
            if row.batch_id in active
            and row.expired_at is not None
            and row.expired_at <= self.now
            and (row.ended_at is None or row.ended_at > self.now)
        ]
        previous = {(row.batch_id, row.action_key): row for row in self.day.attempts if row.leased_at <= self.now}
        for (batch_id, key), state in queue.actions.items():
            if state.state == "done":
                self.fake_cache.keys.add(self.day.batches[batch_id].actions[key].ac_key)
        async with self.engine.begin() as conn:
            for batch_id in sorted(active):
                row = self.day.batches[batch_id].row
                await conn.execute(
                    r.batches.insert().values(
                        id=batch_id,
                        created_at=row.created_at,
                        state="running",
                        profile=row.profile,
                        priority=row.priority,
                        max_heap_mb=row.max_heap_mb,
                        fail_fast=row.fail_fast,
                        ahead_cap=row.ahead_cap,
                        checkout=row.checkout,
                        check_mark=row.check_mark,
                    )
                )
            for (batch_id, key), state in queue.actions.items():
                if batch_id not in active:
                    continue
                batch = self.day.batches[batch_id]
                action = batch.actions[key]
                last = previous.get((batch_id, key))
                await conn.execute(
                    r.actions.insert().values(
                        batch_id=batch_id,
                        input_key=key,
                        ac_key=action.ac_key,
                        spec_sha256=action.spec_sha256,
                        theory=action.theory,
                        state=state.state,
                        tier=state.tier,
                        remaining_deps=state.parents,
                        attempts=state.attempts,
                        critical_depth=action.critical_depth,
                        descendant_count=action.descendant_count,
                        ready_at=state.ready_at,
                        last_claimed_at=None if last is None else last.leased_at,
                        worker=None if last is None else last.worker,
                        **{"class": action.action_class},
                    )
                )
                await conn.execute(
                    sa.text(
                        "UPDATE actions SET interruptions = :count WHERE batch_id = :batch AND input_key = :key",
                    ),
                    {"count": state.interruptions, "batch": batch_id, "key": key},
                )
            for batch_id, child, parent in sorted(queue.edges):
                if batch_id in active:
                    await conn.execute(r.edges.insert().values(batch_id=batch_id, input_key=child, parent_key=parent))
            for attempt in open_attempts.values():
                await self._restore_attempt(conn, attempt, attempt.attempt_token in queue.outlined)
            for attempt in expired:
                await self._restore_attempt(conn, attempt, False, expired=True)
            await r.release_keys(
                conn,
                [
                    r.BuildRelease(row.batch_id, row.action_key, row.spec_sha256, released_at)
                    for row in self.day.attempts
                    if row.action_class == "build"
                    and row.outcome not in ("built", "cached")
                    and (released_at := row.expired_at or row.ended_at) is not None
                    and released_at <= self.now
                ],
            )
        self.coordinator.outlined_tokens.update(dict.fromkeys(queue.outlined))
        if expired:
            await self.coordinator.expire_leases()

    async def _restore_attempt(
        self,
        conn: AsyncConnection,
        row: AttemptRow,
        outlined: bool,
        *,
        expired: bool = False,
    ) -> None:
        claim = Claim(
            row.attempt_token,
            row.batch_id,
            row.spec_sha256,
            row.action_key,
            self.day.batches[row.batch_id].actions[row.action_key].theory,
            self.coordinator.settings.lease_seconds,
            None,
        )
        expires = row.expired_at or self.now + claim.lease_s * SECOND
        await conn.execute(
            r.leases.insert().values(
                attempt_token=claim.attempt_token,
                batch_id=claim.batch_id,
                input_key=claim.input_key,
                expires_at=expires,
                worker=row.worker,
            )
        )
        await conn.execute(
            r.attempts.insert().values(
                attempt_token=claim.attempt_token,
                batch_id=claim.batch_id,
                action_key=claim.input_key,
                spec_sha256=claim.spec_sha256,
                host=row.host,
                worker=row.worker,
                kind=row.kind,
                tiers=row.tiers,
                rank=row.rank,
                leased_at=row.leased_at,
                ready_at=row.ready_at,
                locality_key=row.locality_key,
                target=row.target,
                prior_saver=row.prior_saver,
                dispatch=row.dispatch,
                outlined_at=row.outlined_at if outlined else None,
                leased_ahead=row.leased_ahead,
                **{"class": row.action_class},
            )
        )
        if row.leased_ahead:
            await conn.execute(
                r.actions.update()
                .where(
                    r.action_batch == row.batch_id,
                    r.action_key == row.action_key,
                )
                .values(ahead="ahead")
            )
        if expired:
            return
        worker = self.workers.setdefault(
            row.worker, Worker(Placement(row.host or "", row.worker, tuple(row.tiers), row.rank or 0))
        )
        worker.claim = claim
        worker.started = row.leased_at
        deadline = self._expiry(row)
        end = deadline or row.ended_at or self.day.until
        if not outlined and row.outlined_at is not None and self.now < row.outlined_at <= end:
            self.at(row.outlined_at, lambda: self.coordinator.outlined(claim.attempt_token))
        self.at(end, lambda: self._finish(worker, claim, row, row.resume_kind))
        if deadline is None:
            self.at(self.now + 40 * SECOND, lambda: self._heartbeat(worker, claim))

    async def _submit(self, batch: Submission) -> None:
        row = batch.row
        keys = [a.input_key for a in batch.actions.values() if batch.initial_tier(a) == "high"]
        await self.coordinator.submit(
            batch.batch(),
            row.profile,
            row.action_class or "build",
            row.max_heap_mb,
            fail_fast=row.fail_fast,
            priority=row.priority,
            ahead_cap=row.ahead_cap,
            batch_id=row.id,
            checkout=row.checkout,
            probe={"client": True, "shape": None, None: False}[row.check_mark],
        )
        if keys:
            async with self.engine.begin() as conn:
                await conn.execute(
                    r.actions.update().where(r.action_batch == row.id, r.action_key.in_(keys)).values(tier="high")
                )
            self.coordinator.request_release(row.id)

    async def _worker_state(self, span: Presence) -> None:
        place = span.worker
        if self.host_lost and place.host == self.taken_host:
            return
        worker = self.workers.setdefault(place.worker, Worker(place))
        worker.until = span.until
        worker.state = span.state if span.state in ("quiet", "gone", "draining") else "waiting"
        if worker.state != "waiting":
            await self._stop_worker_poll(worker)
        if worker.state != "gone":
            self._sight(worker)
        if place.host not in self.check_hosts and "high" in place.tiers and worker.state == "waiting":
            self.check_hosts.add(place.host)
            self.check_epochs[place.host] += 1
            epoch = self.check_epochs[place.host]
            base = self.day.sizes[place.host]
            count = base // self.arm.divisor if self.arm.divisor and base != 7 else 0
            for index in range(count):
                name = f"replay-check:{place.host}:{epoch}:{index}"
                check = Worker(Placement(place.host, name, place.tiers, place.rank), kind="check")
                self.workers[name] = check
                self._sight(check)
        if worker.state in ("gone", "draining"):
            await self._update_checks(place.host)
        self.at(span.until, lambda: self._end_span(worker, span))

    async def _end_span(self, worker: Worker, span: Presence) -> None:
        if worker.until == span.until and (worker.name, self.now) not in self.day.status_changes:
            worker.state = "gone"
            await self._stop_worker_poll(worker)
            await self._update_checks(worker.host)

    async def _update_checks(self, host: str) -> None:
        if any(
            w.host == host and w.kind == "ordinary" and w.state in ("waiting", "quiet") for w in self.workers.values()
        ):
            return
        self.check_hosts.discard(host)
        for worker in self.workers.values():
            if worker.host == host and worker.kind == "check" and worker.state != "draining":
                worker.state = "draining"
                self._sight(worker)
                await self._stop_worker_poll(worker)

    def _sight(self, worker: Worker) -> None:
        self.coordinator.report_worker(
            worker.host,
            worker.name,
            list(worker.where.tiers),
            ahead=worker.kind == "ordinary",
            kind=worker.kind,
            host_workers=self.day.sizes.get(worker.host),
            draining=worker.state == "draining",
        )

    async def _report(self, host: str, available: int) -> None:
        if self.host_lost and host == self.taken_host:
            return
        rank = next((w.where.rank for w in self.workers.values() if w.host == host), 0)
        self.coordinator.report_host(
            HostReport(
                id=host,
                rank=rank,
                mem_available=available,
                disk_free=1 << 40,
                memory_short=False,
            )
        )

    def _poll(self) -> None:
        memory_blocked: dict[str, str] = {}
        for worker in self.workers.values():
            if (
                not worker.idle
                or worker.polling is not None
                or (worker.next_poll is not None and worker.next_poll > self.now)
            ):
                continue
            reading = self.day.memory(worker.host, self.now)
            if worker.kind == "check" and (decision := self._memory(worker)) != "pass":
                memory_blocked[worker.host] = decision
                continue
            quarantine = self.coordinator.hosts.quarantine(worker.host, self.coordinator.clock, kind=worker.kind)
            if quarantine is not None and (worker.kind == "check" or quarantine == "disk"):
                continue
            self._sight(worker)
            worker.polled_at = self.now
            worker.polling = asyncio.create_task(
                self.coordinator.claim(
                    list(worker.where.tiers),
                    worker.name,
                    0 if quarantine == "failures" else CLAIM_WAIT_SECONDS,
                    host_id=worker.host,
                    host_rank=worker.where.rank,
                    ahead=worker.kind == "ordinary",
                    kind=worker.kind,
                    claim_mem_available=None if reading is None or worker.kind == "check" else reading.available,
                )
            )
        if memory_blocked:
            for check in self.coordinator.holds.checks.values():
                saver = self.coordinator.locality_index.last_host.get(check.theory)
                if saver in memory_blocked and self.coordinator.holds.refusing_hosts.get(check.key) != saver:
                    refusal = (check.key, saver, memory_blocked[saver])
                    if refusal not in self.preclaim_refusals:
                        self.preclaim_refusals.add(refusal)
                        self.refusals[refusal[2]] += 1

    def _memory(self, worker: Worker) -> str:
        reading = self.day.memory(worker.host, self.now)
        startup = sum(
            other.host == worker.host
            and other.kind == "check"
            and other.started is not None
            and self.now - other.started < STARTUP_SECONDS * SECOND
            for other in self.workers.values()
            if other is not worker
        )
        return start_memory_decision(
            None if reading is None else reading.available,
            startup * (DEFAULT_CHARGE_MIB << 20),
        )

    async def _settle(self) -> None:
        idle_rounds = 0
        stop = time.monotonic() + 30
        while idle_rounds < 3:
            await asyncio.sleep(0)
            await self.coordinator.released()
            parked = {w.worker for w in self.coordinator.claim_waiters if not w.wake.done()}
            active = False
            for worker in self.workers.values():
                task = worker.polling
                if task is None:
                    continue
                if task.done():
                    worker.polling = None
                    if claim := task.result():
                        await self._grant(worker, claim)
                    elif worker.polled_at is not None:
                        worker.next_poll = worker.polled_at + CLAIM_RETRY
                        self.at(worker.next_poll, self._repoll)
                    active = True
                elif worker.name not in parked and task not in self.quarantine_sleeps:
                    active = True
            if active:
                self._poll()
            if active and time.monotonic() >= stop:
                raise TimeoutError(f"replay claims did not settle at {self.now.isoformat()}")
            idle_rounds = 0 if active else idle_rounds + 1

    async def _repoll(self) -> None:
        self._poll()

    @staticmethod
    def _expiry(row: AttemptRow) -> datetime | None:
        if row.outcome in ("expired", None):
            return row.expired_at or row.ended_at
        return None

    async def _grant(self, worker: Worker, claim: Claim) -> None:
        worker.claim = claim
        if worker.kind == "check" and (decision := self._memory(worker)) != "pass":
            self.refusals[decision] += 1
            await self.coordinator.complete(
                claim.attempt_token,
                Result(
                    claim.spec_sha256,
                    claim.input_key,
                    "failed",
                    "memory_refused",
                    None,
                    None,
                    None,
                ),
                arrived=self.now,
            )
            worker.claim = None
            return
        worker.started = self.now
        if worker.kind == "check":
            self.at(self.now + STARTUP_SECONDS * SECOND, self._repoll)
        observed = self.attempts.next(claim.batch_id, claim.input_key)
        row = observed or self.attempts.fallback(claim.batch_id, claim.input_key)
        if row is None:
            self.unobserved += 1
            return
        expiry = self._expiry(row)
        recorded_end = expiry or row.ended_at
        observed_end = recorded_end if recorded_end is not None and recorded_end <= self.day.until else None
        duration = self.day.until - self.now
        resume = row.resume_kind
        if observed_end is not None:
            duration = max(timedelta(microseconds=1), observed_end - row.leased_at)
            if expiry is None and self.day.batches[claim.batch_id].row.check_mark is not None:
                if (
                    observed is not None
                    and claim.last_host
                    and row.host != row.prior_saver
                    and row.prior_saver is not None
                ):
                    sample = self.attempts.resume()
                    if sample is None:
                        self.unobserved += 1
                    else:
                        duration, resume = sample
                duration *= self.arm.multiplier
        end = self.now + duration
        if expiry is not None and observed_end is not None:
            async with self.engine.begin() as conn:
                await conn.execute(r.leases.update().where(r.lease_token == claim.attempt_token).values(expires_at=end))
            placement = self.coordinator.hosts.leases[claim.attempt_token]
            self.coordinator.hosts.leases[claim.attempt_token] = replace(placement, expires_at=end)
        else:
            self.at(self.now + 40 * SECOND, lambda: self._heartbeat(worker, claim))
        if observed_end is not None:
            self.at(end, lambda: self._finish(worker, claim, row, resume))
        if claim.pipeline and row.outlined_at is not None and row.outlined_at <= self.day.until:
            delay = min(duration, max(timedelta(0), row.outlined_at - row.leased_at))
            self.at(self.now + delay, lambda: self.coordinator.outlined(claim.attempt_token))

    async def _heartbeat(self, worker: Worker, claim: Claim) -> None:
        if worker.claim is claim and await self.coordinator.heartbeat(
            claim.attempt_token,
            arrived=self.now,
            draining=worker.state == "draining",
        ):
            self.at(self.now + 40 * SECOND, lambda: self._heartbeat(worker, claim))

    async def _finish(self, worker: Worker, claim: Claim, row: AttemptRow, resume: str | None) -> None:
        if worker.claim is not claim:
            return
        worker.claim = None
        worker.started = None
        action = self.day.batches[claim.batch_id].actions[claim.input_key]
        outcome = "expired" if self._expiry(row) is not None else row.outcome or "unavailable"
        if outcome in {"expired", "unheld", "give_back"}:
            if outcome == "expired":
                await self.coordinator.expire_leases()
            elif outcome == "unheld":
                await self.coordinator.release_unheld(worker.name, None, self.now + timedelta(microseconds=1))
            else:
                await self.coordinator.give_back(claim)
            self._poll()
            return
        if outcome == "revoked":
            outcome = "unavailable"
        status = outcome if outcome in ("built", "cached") else "failed"
        if status != "failed":
            self.fake_cache.keys.add(action.ac_key)
            for delay in self.day.evictions.get(row.attempt_token, ()):
                self.at(self.now + delay, lambda: self._evict(action.ac_key))
        published = row.published_at is not None or row.published_ok is not None
        parent = self.day.added_parents.get(row.attempt_token)
        if outcome == "input-missing" and parent is None:
            self.unobserved += 1
        missing = Missing("theory", parent) if outcome == "input-missing" and parent is not None else None
        report = Result(
            claim.spec_sha256,
            claim.input_key,
            status,
            outcome if status == "failed" else None,
            missing,
            None,
            None,
            timings={phase: 1 for phase, kind in RESUME_KINDS if kind == resume},
            memory_cause="poly-out-of-store" if outcome == "memory" and row.saved else None,
            checkpoint_saves=bool(row.saved or published),
            checkpoint_target=bool(row.saved or published),
            publication_pending=published,
        )
        accepted = await self.coordinator.complete(claim.attempt_token, report, arrived=self.now)
        if accepted and row.locality_key and saved_state(report):
            self.saved.append((self.now, worker.host, row.locality_key))
        if accepted and published:
            delay = max(timedelta(0), (row.published_at or row.ended_at or self.now) - (row.ended_at or self.now))
            self.at(self.now + delay, lambda: self.coordinator.published(claim.attempt_token, bool(row.published_ok)))
        if worker.state == "waiting":
            self._sight(worker)
        self._poll()

    async def _evict(self, ac_key: str) -> None:
        self.fake_cache.keys.discard(ac_key)

    async def _take_host(self) -> None:
        self.host_lost = True
        tokens = []
        for worker in self.workers.values():
            if worker.host == self.taken_host:
                worker.state = "draining"
                self._sight(worker)
                await self._stop_worker_poll(worker)
                worker.state = "gone"
                if worker.claim is not None:
                    tokens.append(worker.claim.attempt_token)
                    worker.claim = None
                    worker.started = None
        if tokens:
            async with self.engine.begin() as conn:
                await conn.execute(r.leases.update().where(r.lease_token.in_(tokens)).values(expires_at=self.now))
            await self.coordinator.expire_leases()
        self._poll()

    async def _stop_worker_poll(self, worker: Worker) -> None:
        if worker.polling is not None:
            task, worker.polling = worker.polling, None
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

    async def _stop_polling(self) -> None:
        await asyncio.gather(*(self._stop_worker_poll(w) for w in self.workers.values()))
        for timer in self.coordinator.check_timers.values():
            timer.cancel()
        await self.coordinator.released()

    async def _restart(self) -> None:
        await self._stop_polling()
        await self.coordinator.flush_spans(stopping=True)
        self.coordinator = self._coordinator()
        await self.coordinator.record_startup()
        if self.arm.reload:
            for at, host, key in self.saved:
                if self.now - at <= WINDOW:
                    self.coordinator.locality_index.remember_saver(host, key)
        for worker in self.workers.values():
            if worker.state != "gone":
                self._sight(worker)
        for host in self.day.sizes:
            reading = self.day.memory(host, self.now)
            if reading is not None:
                await self._report(host, reading.available)

    def _charge_room(self, elapsed: timedelta) -> None:
        counts = Counter(w.host for w in self.workers.values() if w.claim is not None)
        for host, count in counts.items():
            base = self.day.sizes.get(host, 0)
            if not base:
                continue
            cap = base + (base * self.arm.n // 32 if self.arm.divisor and base != 7 else 0)
            for window, (start, end) in self.windows.items():
                overlap = min(self.now + elapsed, end) - max(self.now, start)
                if overlap > timedelta(0):
                    metric = self.room[window].setdefault(base, RoomTime())
                    if count > base:
                        metric.above_base_seconds += overlap.total_seconds()
                    if count == cap:
                        metric.at_cap_seconds += overlap.total_seconds()


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("export", type=Path)
    parser.add_argument("--since", required=True, type=datetime.fromisoformat)
    parser.add_argument("--until", required=True, type=datetime.fromisoformat)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--divisor", choices=(0, 4, 16), default=0, type=int)
    parser.add_argument("--n", choices=(2, 3, 4), default=2, type=int)
    parser.add_argument("--turnaround", choices=(0.0, 0.5), default=0.5, type=float)
    parser.add_argument("--multiplier", choices=(1.0, 1.2, 1.5, 2.0), default=1.0, type=float)
    parser.add_argument("--first", choices=(0.5, 2.0), default=0.5, type=float)
    parser.add_argument("--all-kept", action="store_true")
    parser.add_argument("--no-restart", action="store_true")
    parser.add_argument("--reload", action="store_true")
    parser.add_argument("--take-host", nargs=2, metavar=("HOST", "UTC_TIME"))
    return parser.parse_args()


async def _main() -> None:
    args = parse_args()
    arm = Arm(
        args.divisor,
        args.n,
        args.turnaround,
        args.multiplier,
        not args.no_restart,
        args.reload,
        args.first,
        args.all_kept,
    )
    day = Day.load(args.export, args.since.astimezone(UTC), args.until.astimezone(UTC))
    taken_host, taken_at = args.take_host or (None, None)
    if taken_host is not None and taken_host not in day.sizes:
        raise ValueError(f"unknown host in this export: {taken_host}")
    async with replay_database(os.environ["REMOTE_EXEC_TEST_DATABASE_URL"]) as engine:
        result = await Replay(
            engine,
            day,
            arm,
            taken_host=taken_host,
            taken_at=datetime.fromisoformat(taken_at).astimezone(UTC) if taken_at else None,
        ).run()
    data = report(day, result.rows, result.events, batch_ends=result.batch_ends)
    args.output.write_text(
        json.dumps(
            {
                "command": sys.argv,
                "host_schedule": "recorded spans with any --take-host event applied; scaling is not simulated",
                "arm": asdict(arm),
                "windows": data,
                "room": {
                    window: {size: asdict(value) for size, value in room.items()}
                    for window, room in result.room.items()
                },
                "memory_refused": dict(result.refusals),
                "unobserved": result.unobserved,
            },
            indent=2,
            sort_keys=True,
        )
        + "\n"
    )


if __name__ == "__main__":
    asyncio.run(_main())
