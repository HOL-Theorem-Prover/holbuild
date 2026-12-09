"""Process-local worker states awaiting persistent observation."""

from dataclasses import replace
from datetime import datetime
from typing import Literal
from uuid import UUID, uuid4

from sqlalchemy.ext.asyncio import AsyncEngine

from remote_exec.formats import WorkerKind

from .records import SPAN_SEPARATOR, FleetSpan, GapReason, ProcessEpoch, epoch_update, write_spans

WorkerState = Literal["waiting", "quiet", "gone", "draining"]

TURNAROUND_SECONDS = 15


class FleetSpans:
    def __init__(self) -> None:
        self.process_id = uuid4()
        self.epoch: ProcessEpoch | None = None
        self.active: dict[tuple[str, str | None], FleetSpan] = {}
        self.opened: list[FleetSpan] = []
        self.closed: list[FleetSpan] = []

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
        host_workers: int | None = None,
    ) -> None:
        key = (host, worker)
        tag = f"{kind}{SPAN_SEPARATOR}{self.process_id}"
        if kind == "check" and host_workers is not None:
            tag = f"{tag}{SPAN_SEPARATOR}{host_workers}"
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
