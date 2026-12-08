"""Process-local worker states awaiting persistent observation."""

from dataclasses import replace
from datetime import datetime
from typing import Literal

from sqlalchemy.ext.asyncio import AsyncEngine

from .records import COORDINATOR_START, FleetSpan, write_spans

WorkerState = Literal["waiting", "quiet", "gone"]

TURNAROUND_SECONDS = 15


class FleetSpans:
    def __init__(self) -> None:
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
    ) -> None:
        key = (host, worker)
        previous = self.active.get(key)
        if previous is not None:
            if previous.state == state:
                return
            self.closed.append(replace(previous, ended=now))
            del self.active[key]
        if state is not None:
            span = FleetSpan(host, worker, tiers, rank, state, now)
            if state == "gone":
                self.opened.append(replace(span, ended=now))
            else:
                self.active[key] = span
                self.opened.append(span)

    def record_startup(self, now: datetime) -> None:
        self.opened.append(FleetSpan("coordinator", None, None, 0, COORDINATOR_START, now, now, "coordinator"))

    def finish(self, now: datetime) -> None:
        self.closed.extend(replace(span, ended=now) for span in self.active.values())
        self.active.clear()

    async def flush(self, engine: AsyncEngine) -> None:
        opened, closed = len(self.opened), len(self.closed)
        if opened or closed:
            async with engine.begin() as conn:
                await write_spans(conn, self.opened[:opened], self.closed[:closed])
            del self.opened[:opened]
            del self.closed[:closed]
