from collections.abc import Callable, Iterable
from dataclasses import dataclass, field, replace
from datetime import datetime, timedelta
from typing import Literal
from uuid import UUID

from remote_exec.formats import WorkerKind

from .hosts import HostTracker, SaverUnavailable
from .models import MAX_LEASE_HOSTS, Hold, Publication, ReadyCheck

LOCALITY_HOLD_SECONDS = 0.5
# The prefix cap rounds up the 10.3 s p99 share time from 2,048 failing builds in one release.
PUBLICATION_CAP_SECONDS = 11.0
DEPS_PUBLICATION_CAP_SECONDS = 28.0


def publication_cap(key: str) -> float:
    # A theory key contains its package separator. A dependency key is a SHA-256.
    return PUBLICATION_CAP_SECONDS if ":" in key else DEPS_PUBLICATION_CAP_SECONDS


def _extend(hold: Hold, publication: Publication, cap: float) -> Hold:
    return Hold(hold.start, min(hold.start + cap, publication.deadline), hold.theory, publication)


CheckRelease = SaverUnavailable | Literal["target_not_waiting"]


@dataclass(frozen=True)
class CheckRouting:
    saver: str | None
    refusing_host: str | None
    unavailable: SaverUnavailable | None = None
    hosts: frozenset[str] = frozenset()
    until: datetime | None = None
    publication: bool = False
    released: CheckRelease | None = None
    ordinary_hold: bool = False

    def offers(self, host: str | None, kind: WorkerKind) -> bool:
        if kind == "check":
            return host is not None and host == self.saver and host != self.refusing_host and self.unavailable is None
        return not self.hosts or host in self.hosts

    def ordinary_bypass(self, host: str | None) -> bool:
        return host in self.hosts and self.ordinary_hold

    @property
    def ordinary_saver_hold(self) -> bool:
        return (
            self.saver is not None and self.ordinary_bypass(self.saver)
            and not self.publication and self.released is None and self.refusing_host != self.saver
        )

    def dispatch(self, host: str | None) -> str | None:
        if host is None:
            return None
        if self.saver is None:
            return "first_placed" if host in self.hosts else "first_released"
        if host == self.saver:
            return "on_target"
        if self.refusing_host == self.saver:
            return "memory_refused"
        return self.released or self.unavailable or "target_not_waiting"


@dataclass(frozen=True)
class CheckReleases:
    at: datetime
    causes: dict[str, CheckRelease] = field(default_factory=dict)


class Holds:
    def __init__(self) -> None:
        self.builds: dict[tuple[UUID, str], Hold] = {}
        self.checks: dict[tuple[UUID, str], ReadyCheck] = {}
        self.pending_checks: dict[tuple[UUID, str], datetime] = {}
        self.ordinary_checks: dict[tuple[UUID, str], tuple[datetime, str]] = {}
        self.released_checks: dict[tuple[UUID, str], CheckReleases] = {}
        self.refusing_hosts: dict[tuple[UUID, str], str] = {}
        self.pending_refusals: set[tuple[UUID, str]] = set()
        self.last_grants: dict[tuple[UUID, str], datetime] = {}
        # The builds held for a pending publication during their current hold, counted once leased.
        self.extended: set[tuple[UUID, str]] = set()
        self.publications: dict[str, dict[UUID, Publication]] = {}

    def route_check(
        self, check: ReadyCheck, host_tracker: HostTracker, saver: str | None,
        first_hosts: Callable[[str | None], frozenset[str]], now: datetime, tick: float, *, deps: str | None = None,
        include_pending: bool = False,
        ordinary_saver: Callable[[str], bool] | None = None,
    ) -> CheckRouting:
        refused = self.refusing_hosts.get(check.key)
        if saver is None:
            return self._check_hold(check, first_hosts, now, CheckRouting(None, refused))
        unavailable = host_tracker.saver_unavailable(saver, check.tier, now, include_pending=include_pending)
        route = CheckRouting(saver, refused, unavailable)
        if check.at is None:
            return route
        if refused == saver:
            return self._check_hold(check, first_hosts, now, route)
        until = self._check_publication_until(check.theory, deps, saver, check.at, tick)
        if until is not None and until > now:
            return replace(route, hosts=frozenset({saver}), until=until, publication=True, ordinary_hold=True)
        released = self.released_checks.get(check.key)
        if released is not None and released.at == check.at and (cause := released.causes.get(saver)) is not None:
            route = replace(route, released=cause)
        elif unavailable is not None:
            until = check.at + timedelta(seconds=LOCALITY_HOLD_SECONDS)
            if now < until:
                if ordinary_saver is not None and ordinary_saver(saver):
                    return replace(route, hosts=frozenset({saver}), until=until, ordinary_hold=True)
            elif self.ordinary_checks.get(check.key) == (check.at, saver):
                return replace(route, released="target_not_waiting")
            route = replace(route, released=unavailable)
        return self._check_hold(check, first_hosts, now, route)

    def _check_publication_until(
        self, theory: str, deps: str | None, saver: str, at: datetime, tick: float,
    ) -> datetime | None:
        return max(
            (min(at + timedelta(seconds=publication_cap(key)), item.deadline_at)
             for key in (theory, deps) if key is not None
             for item in self.publications.get(key, {}).values() if item.host == saver and item.deadline > tick),
            default=None,
        )

    @staticmethod
    def _check_hold(
        check: ReadyCheck, first_hosts: Callable[[str | None], frozenset[str]], now: datetime, route: CheckRouting,
    ) -> CheckRouting:
        if check.at is None:
            return route
        until = check.at + timedelta(seconds=LOCALITY_HOLD_SECONDS)
        if until <= now:
            return route
        if route.saver is not None and route.released is None and route.refusing_host != route.saver:
            return replace(route, hosts=frozenset({route.saver}), until=until)
        hosts = first_hosts(route.refusing_host)
        return replace(route, hosts=hosts, until=until, ordinary_hold=True) if hosts else route

    def after_last_grant(self, check: ReadyCheck) -> bool:
        granted = self.last_grants.get(check.key)
        return granted is None or (check.last_claimed_at is not None and check.last_claimed_at >= granted)

    def track_check(self, check: ReadyCheck, route: CheckRouting) -> bool:
        current = self.checks.get(check.key)
        if not self.after_last_grant(check) or (
            current is not None and current.last_claimed_at == check.last_claimed_at and current.at is not None
            and (check.at is None or check.at < current.at)
        ):
            return False
        self.checks[check.key] = check
        if route.publication and check.at is not None:
            self.pending_checks[check.key] = check.at
        self._track_ordinary_check(check, route)
        releases = self.released_checks.get(check.key)
        if releases is not None and releases.at != check.at:
            del self.released_checks[check.key]
            releases = None
        if route.saver is not None and route.released is not None and check.at is not None:
            if releases is None:
                releases = self.released_checks[check.key] = CheckReleases(check.at)
            releases.causes.setdefault(route.saver, route.released)
        return True

    def _track_ordinary_check(self, check: ReadyCheck, route: CheckRouting) -> None:
        if (held := self.ordinary_checks.get(check.key)) is not None and held[0] != check.at:
            del self.ordinary_checks[check.key]
        if check.at is not None and route.saver is not None and route.ordinary_saver_hold:
            self.ordinary_checks[check.key] = (check.at, route.saver)

    def check_keys(self) -> set[tuple[UUID, str]]:
        return (
            self.checks.keys() | self.pending_checks.keys() | self.ordinary_checks.keys() | self.released_checks.keys()
            | self.refusing_hosts.keys() | self.pending_refusals | self.last_grants.keys()
        )

    def forget_check(self, key: tuple[UUID, str]) -> datetime | None:
        self.checks.pop(key, None)
        self.refusing_hosts.pop(key, None)
        self.pending_refusals.discard(key)
        self.ordinary_checks.pop(key, None)
        self.released_checks.pop(key, None)
        self.last_grants.pop(key, None)
        return self.pending_checks.pop(key, None)

    def check_leased(self, check: ReadyCheck, granted: datetime | None) -> datetime | None:
        waited_since = self.forget_check(check.key)
        if granted is not None:
            self.last_grants[check.key] = granted
        return waited_since if waited_since == check.at else None

    def update(
        self, head: tuple[UUID, str], theory: str, now: float, pending: Publication | None
    ) -> tuple[Hold, bool]:
        # A hold another process's claim ended leaves the batch's next build, of another theory, a hold of its own.
        previous = hold = self.builds.get(head)
        if hold is None or hold.theory != theory:
            hold = Hold(now, now + LOCALITY_HOLD_SECONDS, theory)
            self.extended.discard(head)
        if pending is not None:
            deadline = pending.deadline
            cap = publication_cap(pending.key)
            # An ordinary hold can be extended if it was still live when the upload registered.
            if hold.until > now or (
                hold.publication is None and hold.until > deadline - cap and now < hold.start + cap
            ):
                hold = _extend(hold, pending, cap)
                self.extended.add(head)
        elif hold.publication is not None and now < hold.until:
            hold = Hold(hold.start, min(hold.until, hold.start + LOCALITY_HOLD_SECONDS), theory)
        changed = hold != previous
        if changed:
            self.builds[head] = hold
            if len(self.builds) > MAX_LEASE_HOSTS:  # those of batches that ended unclaimed
                self.extended.discard(evicted := next(iter(self.builds)))
                del self.builds[evicted]
        return hold, changed

    def take(self, head: tuple[UUID, str]) -> Hold | None:
        return self.builds.pop(head, None)

    def consume_extension(self, head: tuple[UUID, str]) -> bool:
        if head not in self.extended:
            return False
        self.extended.remove(head)
        return True

    def restore(self, head: tuple[UUID, str], hold: Hold, now: float, *, end_now: bool) -> Hold:
        if end_now:
            hold = hold._replace(until=min(hold.until, now))
        # Return the attempted hold. The wake ignores it if the stored hold differs.
        self.builds.setdefault(head, hold)
        return hold

    def replace_publication(self, head: tuple[UUID, str], hold: Hold, publication: Publication, cap: float) -> Hold:
        hold = _extend(hold, publication, cap)
        self.builds[head] = hold
        return hold

    def release(self, head: tuple[UUID, str], now: float) -> Hold:
        hold = self.builds[head]._replace(until=now)
        self.builds[head] = hold
        return hold

    def register(self, key: str, token: UUID, host_id: str, now: datetime, tick: float, *, kind: WorkerKind) -> Publication:
        cap = publication_cap(key)
        publication = Publication(key, token, host_id, tick + cap, now + timedelta(seconds=cap), kind)
        self.publications.setdefault(key, {})[token] = publication
        return publication

    def prefix_publication(self, theory: str) -> Publication | None:
        return next(iter(self.publications.get(theory, {}).values()), None)

    def publication_attempts(self) -> Iterable[Publication]:
        for uploads in self.publications.values():
            yield from uploads.values()

    def finish(self, publication: Publication) -> bool:
        uploads = self.publications.get(publication.key)
        if uploads is None or uploads.pop(publication.token, None) is None:
            return False
        if not uploads:
            del self.publications[publication.key]
        return True

    def awaiting(self, publication: Publication, now: float) -> list[tuple[UUID, str]]:
        return [head for head, hold in self.builds.items() if hold.publication == publication and now <= hold.until]
