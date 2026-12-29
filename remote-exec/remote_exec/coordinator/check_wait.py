"""Local wake history for repeat checks that outwait the locality hold."""

from collections.abc import Callable
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from logging import Logger
from uuid import UUID

from .holds import LOCALITY_HOLD_SECONDS, CheckRouting
from .hosts import CheckCapacity, HostTracker
from .models import ClaimObservation, Hold, ReadyCheck


@dataclass(slots=True)
class WaitTrace:
    check: ReadyCheck
    start: datetime
    saver: str
    capacity: CheckCapacity
    events: list[str] = field(default_factory=list)
    last_route: str = ""
    hold_end: str = "none"
    empty: int = 0
    omitted: int = 0
    deadline: datetime | None = None
    hold: str = "open"
    ordinary_deadline: datetime | None = None
    ordinary_kind: str = "open"
    tail: int = 0

    def matches(self, check: ReadyCheck) -> bool:
        return self.check.at == check.at and self.check.last_claimed_at == check.last_claimed_at

    def event(self, now: datetime, detail: str) -> None:
        if len(self.events) == 32:
            del self.events[1]
            self.omitted += 1
        self.events.append(f"{round((now - self.start).total_seconds() * 1000)}:{detail}")

    def wake(self, now: datetime, host: str, worker: str, kind: str) -> None:
        self.event(now, f"wake:{host!r}:{worker!r}:{kind}")

    @staticmethod
    def _reason(route: CheckRouting) -> str:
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
        return reason

    def ordinary_hold(self, now: datetime, hold: Hold, tick: float) -> None:
        if self.ordinary_kind == "upload" and hold.publication is None:
            self.end_hold(now, "released")
            if hold.until <= tick:
                return
        self.ordinary_kind = "upload" if hold.publication else "locality"
        self.ordinary_deadline = now + timedelta(seconds=hold.until - tick)
        self.event(
            now, f"{self.ordinary_kind}_until:{round((self.ordinary_deadline - self.start).total_seconds() * 1000)}"
        )

    def end_hold(self, now: datetime, cause: str) -> None:
        if self.ordinary_deadline is not None:
            self.hold_end = f"{round((now - self.start).total_seconds() * 1000)}:{self.ordinary_kind}_{cause}"
            self.event(now, f"{self.ordinary_kind}_{cause}")
            self.ordinary_deadline = None
            self.ordinary_kind = "open"

    def record_expiry(self, leased: datetime) -> None:
        if self.ordinary_deadline is not None and leased >= self.ordinary_deadline:
            self.end_hold(self.ordinary_deadline, "expired_before_refresh")
        elif self.deadline is not None and leased >= self.deadline:
            self.event(self.deadline, f"{self.hold}_expired_before_refresh")

    def route(self, now: datetime, route: CheckRouting) -> None:
        reason = self._reason(route)
        hold = "preferred" if route.ordinary_hold and not route.publication else reason
        if route.until is None:
            hold = "open"
        if self.deadline is not None and (self.deadline != route.until or self.hold != hold):
            end = "expired" if now >= self.deadline else "released"
            if self.ordinary_deadline is None:
                self.hold_end = f"{round((now - self.start).total_seconds() * 1000)}:{self.hold}_{end}:{reason}"
            self.event(now, f"{self.hold}_{end}")
        self.deadline = route.until
        self.hold = hold
        until = round((route.until - self.start).total_seconds() * 1000) if route.until else "-"
        detail = f"{route.saver!r}:{reason}:{hold}:{until}:{route.unavailable or 'available'}"
        if detail != self.last_route:
            self.event(now, detail)
            self.last_route = detail


class CheckWaitLog:
    def __init__(self) -> None:
        self.traces: dict[tuple[UUID, str], WaitTrace] = {}

        self.by_theory: dict[tuple[UUID, str, str], tuple[UUID, str]] = {}

    def capture(self, check: ReadyCheck | None) -> WaitTrace | None:
        if check is None:
            return None
        trace = self.traces.get(check.key)
        return trace if trace is not None and trace.matches(check) else None

    def forget(self, key: tuple[UUID, str]) -> WaitTrace | None:
        trace = self.traces.pop(key, None)
        if trace is not None and self.by_theory.get((*trace.check.head, trace.check.theory)) == key:
            del self.by_theory[*trace.check.head, trace.check.theory]
        return trace

    def holder(self, head: tuple[UUID, str], theory: str) -> WaitTrace | None:
        key = self.by_theory.get((*head, theory))
        trace = self.traces.get(key) if key is not None else None
        return trace if trace is not None and trace.check.theory == theory else None

    def record_take(self, head: tuple[UUID, str], hold: Hold | None, clock: Callable[[], datetime]) -> None:
        if hold is not None and (trace := self.holder(head, hold.theory)) is not None:
            trace.end_hold(clock(), "taken")

    def record_hold(self, head: tuple[UUID, str], hold: Hold, now: datetime, tick: float) -> None:
        if (trace := self.holder(head, hold.theory)) is not None:
            trace.ordinary_hold(now, hold, tick)

    def close_batches(self, closed: set[UUID]) -> None:
        for key in list(self.traces):
            if key[0] in closed:
                self.forget(key)

    def observe(self, check: ReadyCheck, route: CheckRouting, now: datetime, hosts: HostTracker) -> WaitTrace | None:
        trace = self.traces.get(check.key)
        if trace is None or not trace.matches(check):
            self.forget(check.key)
            if route.saver is None or check.at is None:
                return None
            capacity = hosts.check_capacity(route.saver, check.tier, now)
            trace = WaitTrace(check, check.at, route.saver, capacity)
            if len(self.traces) >= 8192:
                self.forget(next(iter(self.traces)))
            self.traces[check.key] = trace
            self.by_theory[*check.head, check.theory] = check.key
        trace.route(now, route)
        return trace

    def settle(self, check: ReadyCheck, observation: ClaimObservation | None, logger: Logger) -> None:
        trace = self.forget(check.key)
        if observation is None or observation.check_grant is None:
            return
        grant, leased, captured = observation.check_grant
        trace = captured if grant.saver is None else captured or trace
        if trace is not None and not trace.matches(check):
            trace = None
        if grant.ready is None or (grant.saver is None and trace is None):
            return
        wait = leased - grant.ready
        if wait <= timedelta(seconds=LOCALITY_HOLD_SECONDS):
            return
        history = "history=unknown"
        if trace is not None and trace.start == grant.ready:
            trace.record_expiry(leased)
            c = trace.capacity
            history = (
                f"initial={trace.saver!r} claiming={c.claiming} idle={c.idle} revoked={c.revoked} "
                f"cleanup={c.cleanup} room={c.room} empty={trace.empty} tail={trace.tail} omitted={trace.omitted} "
                f"hold_end={trace.hold_end} events={','.join(trace.events)}"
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
