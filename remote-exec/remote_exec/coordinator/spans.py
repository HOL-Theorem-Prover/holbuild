"""Process-local worker states awaiting persistent observation."""

from dataclasses import replace
from datetime import datetime, timedelta
from typing import Literal
from uuid import UUID, uuid4

from sqlalchemy.ext.asyncio import AsyncEngine

from remote_exec.formats import WorkerKind

from .records import CHECK_HOST, SPAN_SEPARATOR, FleetSpan, GapReason, ProcessEpoch, epoch_update, write_spans

WorkerState = Literal["waiting", "quiet", "gone", "draining"]

TURNAROUND_SECONDS = 15
CHECK_HOST_INTERVAL = timedelta(seconds=30)


class FleetSpans:
    def __init__(self) -> None:
        self.process_id = uuid4()
        self.epoch: ProcessEpoch | None = None
        self.active: dict[tuple[str, str | None], FleetSpan] = {}
        self.opened: list[FleetSpan] = []
        self.closed: list[FleetSpan] = []
        self.check_hosts: dict[str, FleetSpan] = {}

    def observe(
        self,
        host: str,
        worker: str | None,
        tiers: tuple[str, ...] | None,
        rank: int,
        state: str | None,
        now: datetime,
        *,
        kind: WorkerKind = "ordinary",
    ) -> None:
        key = (host, worker)
        tag = f"{kind}{SPAN_SEPARATOR}{self.process_id}"
        previous = self.active.get(key)
        if previous is not None:
            if previous.state == state and previous.kind == tag:
                return
            self.closed.append(replace(previous, ended=now))
            del self.active[key]
        if state is not None:
            span = FleetSpan(host, worker, tiers, rank, state, now, kind=tag)
            if state == "gone":
                self.opened.append(replace(span, ended=now))
            else:
                self.active[key] = span
                self.opened.append(span)

    def observe_check_host(self, host: str, host_workers: int, now: datetime) -> None:
        previous = self.check_hosts.get(host)
        if previous is not None and previous.rank == host_workers and now - previous.started < CHECK_HOST_INTERVAL:
            return
        # A capacity sample has no worker state and isn't part of the attempt export.
        sample = FleetSpan(host, None, None, host_workers, "observed", now, now, CHECK_HOST)
        self.check_hosts[host] = sample
        self.opened.append(sample)

    async def record_startup(self, engine: AsyncEngine, at: datetime) -> None:
        epoch = ProcessEpoch(self.process_id, at)
        async with engine.begin() as conn:
            await write_spans(conn, [epoch.span()], [])
        self.epoch = epoch

    def gap(self, token: UUID, reason: GapReason, at: datetime) -> None:
        kind = f"gap{SPAN_SEPARATOR}{self.process_id}"
        self.opened.append(FleetSpan("coordinator", str(token), None, 0, reason, at, at, kind))

    async def flush(self, engine: AsyncEngine, through: datetime, *, stopping: bool) -> None:
        if self.epoch is None:
            return
        if stopping:
            self.closed.extend(replace(span, ended=through) for span in self.active.values())
            self.active.clear()
        opened, closed = len(self.opened), len(self.closed)
        async with engine.begin() as conn:
            await write_spans(conn, self.opened[:opened], self.closed[:closed])
            await conn.execute(epoch_update(self.epoch, through, stopping=stopping))
        del self.opened[:opened]
        del self.closed[:closed]
        self.check_hosts = {
            host: sample for host, sample in self.check_hosts.items() if through - sample.started < CHECK_HOST_INTERVAL
        }
