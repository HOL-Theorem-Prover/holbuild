"""Local wake history for repeat checks that outwait the locality hold."""

from dataclasses import dataclass, field
from datetime import datetime, timedelta
from logging import Logger
from uuid import UUID

from .holds import LOCALITY_HOLD_SECONDS, CheckRouting
from .hosts import CheckCapacity, HostTracker
from .locality import remember_recent
from .models import ClaimObservation, ReadyCheck


@dataclass(slots=True)
class WaitTrace:
    check: ReadyCheck
    start: datetime
    saver: str
    capacity: CheckCapacity
    events: list[str] = field(default_factory=list)
    empty: int = 0
    omitted: int = 0
    deadline: datetime | None = None
    hold: str = "open"
    tail: int = 0

    def matches(self, check: ReadyCheck) -> bool:
        return self.check.at == check.at and self.check.last_claimed_at == check.last_claimed_at

    def event(self, now: datetime, detail: str) -> None:
        if len(self.events) < 32:
            self.events.append(f"{round((now - self.start).total_seconds() * 1000)}:{detail}")
        else:
            self.omitted += 1

    def wake(self, now: datetime, host: str, worker: str, kind: str) -> None:
        self.event(now, f"wake:{host!r}:{worker!r}:{kind}")

    def route(self, now: datetime, route: CheckRouting) -> None:
        if route.publication:
            reason = "publication"
        elif route.saver is None:
            reason = "lost_saver"
        elif route.refusing_host == route.saver:
            reason = "memory_refused"
        elif route.released:
            reason = route.released
        elif route.until is not None:
            reason = "saver"
        else:
            reason = "expired"
        hold = "preferred" if route.ordinary_hold and not route.publication else reason
        if route.until is None:
            hold = "open"
        if self.deadline is not None and (self.deadline != route.until or self.hold != hold):
            end = "expired" if now >= self.deadline else "released"
            self.event(now, f"{self.hold}_{end}")
        self.deadline = route.until
        self.hold = hold
        until = round((route.until - self.start).total_seconds() * 1000) if route.until else "-"
        self.event(now, f"{route.saver!r}:{reason}:{hold}:{until}")


class CheckWaitLog:
    def __init__(self) -> None:
        self.traces: dict[tuple[UUID, str], WaitTrace] = {}

    def observe(self, check: ReadyCheck, route: CheckRouting, now: datetime, hosts: HostTracker) -> None:
        trace = self.traces.get(check.key)
        if trace is None or not trace.matches(check):
            self.traces.pop(check.key, None)
            if route.saver is None or check.at is None:
                return
            capacity = hosts.check_capacity(route.saver, check.tier, now)
            trace = WaitTrace(check, check.at, route.saver, capacity)
            remember_recent(self.traces, check.key, trace, limit=8192)
        trace.route(now, route)

    def settle(self, check: ReadyCheck, observation: ClaimObservation | None, logger: Logger) -> None:
        trace = self.traces.pop(check.key, None)
        if observation is None or observation.check_grant is None:
            return
        grant, leased = observation.check_grant
        if grant.saver is None or grant.ready is None:
            return
        wait = leased - grant.ready
        if wait <= timedelta(seconds=LOCALITY_HOLD_SECONDS):
            return
        history = "history=unknown"
        if trace is not None and trace.matches(check) and trace.start == grant.ready:
            if trace.deadline is not None and leased >= trace.deadline:
                trace.event(trace.deadline, f"{trace.hold}_expired_before_refresh")
            c = trace.capacity
            history = (
                f"initial={trace.saver!r} claiming={c.claiming} idle={c.idle} revoked={c.revoked} "
                f"cleanup={c.cleanup} room={c.room} empty={trace.empty} tail={trace.tail} omitted={trace.omitted} "
                f"events={','.join(trace.events)}"
            )
        logger.info(
            "repeat wait batch=%s leased=%s saver=%r %s host=%r worker=%r kind=%s dispatch=%s wait_ms=%.3f",
            grant.batch,
            leased.isoformat(),
            grant.saver,
            history,
            grant.reading.host,
            grant.worker,
            grant.kind,
            grant.dispatch,
            wait.total_seconds() * 1000,
        )
