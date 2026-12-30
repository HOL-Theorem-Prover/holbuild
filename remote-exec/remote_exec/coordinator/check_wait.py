"""Local wake history for repeat checks that outwait the locality hold."""

from __future__ import annotations

from collections import deque
from dataclasses import dataclass, field, replace
from datetime import datetime, timedelta
from logging import Logger
from typing import TYPE_CHECKING
from uuid import UUID

from .holds import LOCALITY_HOLD_SECONDS, CheckRouting
from .hosts import CheckCapacity, HostTracker
from .locality import remember_recent
from .records import Grant

if TYPE_CHECKING:
    from .models import ClaimObservation, PublicationEnd, ReadyCheck


@dataclass(frozen=True, slots=True)
class CheckGrant:
    grant: Grant
    leased: datetime
    captured: WaitTrace | None


@dataclass(frozen=True, slots=True)
class WaitEvent:
    at: datetime
    detail: str
    until: datetime | None = None
    availability: str = ""

    def render(self, start: datetime) -> str:
        detail = self.detail
        if self.availability:
            until = round((self.until - start).total_seconds() * 1000) if self.until else "-"
            detail += f":{until}:{self.availability}"
        return f"{round((self.at - start).total_seconds() * 1000)}:{detail}"


@dataclass(frozen=True, slots=True)
class OfferCounts:
    at: datetime
    empty: int
    tail: int


@dataclass(slots=True)
class WaitTrace:
    check: ReadyCheck
    start: datetime
    saver: str | None
    capacity: CheckCapacity
    events: list[WaitEvent] = field(default_factory=list)
    last_route: CheckRouting | None = None
    release: tuple[datetime, str] | None = None
    empty: int = 0
    omitted: int = 0
    deadline: datetime | None = None
    hold: str = "open"
    tail: int = 0
    offers: deque[OfferCounts] = field(default_factory=lambda: deque(maxlen=32))
    versions: deque[tuple[datetime, WaitTrace]] | None = None

    def snapshot(self) -> WaitTrace:
        return replace(self, events=self.events.copy(), offers=self.offers.copy(), versions=None)

    def checkpoint(self, now: datetime) -> None:
        if self.versions is not None and (not self.versions or self.versions[-1][0] != now):
            self.versions.append((now, self.snapshot()))

    def at_lease(self, leased: datetime) -> WaitTrace:
        if self.versions:
            for at, version in self.versions:
                if at > leased:
                    return version
        return self.snapshot()

    def matches(self, check: ReadyCheck) -> bool:
        return self.check.at == check.at and self.check.last_claimed_at == check.last_claimed_at

    def offer(self, now: datetime, *, empty: bool) -> None:
        self.checkpoint(now)
        if not self.offers or self.offers[-1].at != now:
            self.offers.append(OfferCounts(now, self.empty, self.tail))
        if empty:
            self.empty += 1
        else:
            self.tail += 1

    def restart(self, check: ReadyCheck, start: datetime, saver: str | None, capacity: CheckCapacity) -> None:
        self.check = check
        self.start = start
        self.events = [event for event in self.events if event.at >= start]
        self.saver = saver
        self.capacity = capacity
        self.omitted = 0
        while self.offers and self.offers[0].at < start:
            self.offers.popleft()
        if self.offers:
            first = self.offers[0]
            self.empty -= first.empty
            self.tail -= first.tail
            self.offers = deque(
                (OfferCounts(o.at, o.empty - first.empty, o.tail - first.tail) for o in self.offers), maxlen=32
            )
        else:
            self.empty = self.tail = 0
        if self.deadline is not None and self.deadline <= start or self.release is not None and self.release[0] < start:
            self.deadline = self.release = None
        if not self.events:
            self.last_route = None

    def event(self, event: WaitEvent) -> None:
        if len(self.events) == 32:
            del self.events[1]
            self.omitted += 1
        self.events.append(event)

    def wake(self, now: datetime, host: str, worker: str, kind: str) -> None:
        self.checkpoint(now)
        self.event(WaitEvent(now, f"wake:{host!r}:{worker!r}:{kind}"))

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

    def hold_end(self, leased: datetime) -> str:
        if self.deadline is None:
            return "none"
        if self.release is not None and self.release[0] <= leased:
            at, cause = self.release
        elif leased >= self.deadline:
            at, cause = self.deadline, "expired"
        else:
            at, cause = leased, "taken"
        return f"{round((at - self.start).total_seconds() * 1000)}:{self.hold}_{cause}"

    def route(self, now: datetime, route: CheckRouting, outcome: PublicationEnd | None = None) -> None:
        if route == self.last_route:
            return
        self.checkpoint(now)
        reason = self._reason(route)
        hold = "preferred" if route.ordinary_hold and not route.publication else reason
        if route.until is None:
            hold = "open"
        if route.until is not None:
            self.deadline = route.until
            self.hold = hold
            self.release = None
        elif self.deadline is not None and now < self.deadline and self.release is None:
            cause = outcome if self.hold == "publication" and outcome else reason
            self.release = now, f"released:{cause}"
        detail = f"{route.saver!r}:{reason}:{hold}"
        self.event(WaitEvent(now, detail, route.until, route.unavailable or "available"))
        self.last_route = route


class CheckWaitLog:
    def __init__(self) -> None:
        self.traces: dict[tuple[UUID, str], WaitTrace] = {}

    def capture(
        self, check: ReadyCheck | None, route: CheckRouting | None, now: datetime, hosts: HostTracker
    ) -> WaitTrace | None:
        if check is None:
            return None
        if not hosts.host_bases:
            self.forget(check.key)
            return None
        trace = self.traces.get(check.key)
        if trace is not None and trace.matches(check):
            return trace
        return self.observe(check, route, now, hosts) if route is not None else None

    def forget(self, key: tuple[UUID, str]) -> WaitTrace | None:
        return self.traces.pop(key, None)

    def close_batches(self, closed: set[UUID]) -> None:
        for key in list(self.traces):
            if key[0] in closed:
                self.forget(key)

    def observe(
        self,
        check: ReadyCheck,
        route: CheckRouting,
        now: datetime,
        hosts: HostTracker,
        outcome: PublicationEnd | None = None,
    ) -> WaitTrace | None:
        if not hosts.host_bases:
            self.forget(check.key)
            return None
        trace = self.traces.get(check.key)
        if trace is not None and check.at is not None and check.at < trace.start:
            return trace
        if trace is not None and check.at is not None and check.at > trace.start:
            capacity = (
                hosts.check_capacity(route.saver, check.tier, now)
                if route.saver is not None
                else CheckCapacity(0, 0, 0, 0, None)
            )
            trace.restart(check, check.at, route.saver, capacity)
        if trace is None or not trace.matches(check):
            self.forget(check.key)
            if route.saver is None or check.at is None:
                return None
            capacity = hosts.check_capacity(route.saver, check.tier, now)
            trace = WaitTrace(check, check.at, route.saver, capacity)
            remember_recent(self.traces, check.key, trace, limit=8192)
        trace.route(now, route, outcome)
        return trace

    def settle(self, check: ReadyCheck, observation: ClaimObservation | None, logger: Logger) -> None:
        trace = self.forget(check.key)
        if observation is None or observation.check_grant is None:
            return
        sample = observation.check_grant
        grant, leased, captured = sample.grant, sample.leased, sample.captured
        trace = captured
        if trace is not None and not trace.matches(check):
            trace = None
        if grant.ready is None or (grant.saver is None and trace is None):
            return
        wait = leased - grant.ready
        if wait <= timedelta(seconds=LOCALITY_HOLD_SECONDS):
            return
        history = "untracked"
        if trace is not None and trace.start == grant.ready:
            c = trace.capacity
            history = (
                f"initial={trace.saver!r} claiming={c.claiming} idle={c.idle} revoked={c.revoked} "
                f"cleanup={c.cleanup} room={c.room} empty={trace.empty} tail={trace.tail} omitted={trace.omitted} "
                f"hold_end={trace.hold_end(leased)} events={','.join(e.render(trace.start) for e in trace.events)}"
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
