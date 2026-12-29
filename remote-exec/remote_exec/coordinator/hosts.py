"""Process-local host reports, worker sightings and quarantine state."""

from collections import Counter
from collections.abc import Callable, ItemsView, Iterator, MutableMapping, Set, ValuesView
from dataclasses import dataclass, replace
from datetime import datetime, timedelta
from typing import Literal, Protocol
from uuid import UUID

from remote_exec.formats import DISK_FLOOR, POST_RESULT_SECONDS, PROCESS_STOP_GRACE_SECONDS, Result, WorkerKind
from remote_exec.memory_shadow import MEMORY_FLOOR, MEMORY_WINDOW

from .models import INFRA_FAILURES, MAX_LEASE_HOSTS, RAN_FAILURES, CheckWorkerStatus, HostReport, Quarantine
from .records import CheckHostBase, RecentRoomAttempt, RestoredLease, Room
from .spans import TURNAROUND_SECONDS, FleetSpans

HOST_REPORT_SECONDS = 120
MAX_HOSTS = 1000
QUARANTINE_FAILURES = 5
PROBE_SECONDS = 60
RESULT_ROOM_TTL = timedelta(seconds=POST_RESULT_SECONDS + PROCESS_STOP_GRACE_SECONDS)

def revoked_room_ttl(lease_seconds: int) -> timedelta:
    return timedelta(seconds=lease_seconds + PROCESS_STOP_GRACE_SECONDS)


SaverUnavailable = Literal["target_down", "no_check_worker", "target_short", "target_full", "target_busy"]


@dataclass(frozen=True, slots=True)
class WorkerSighting:
    at: datetime
    first_seen: datetime
    tiers: tuple[str, ...]
    kind: WorkerKind = "ordinary"
    draining: bool = False
    accepts_edits: bool | None = None
    accepts_goal_differences: bool | None = None

    def may_accept_edit(self, *, goal_differences: bool) -> bool:
        return (
            (not self.tiers or "standard" in self.tiers)
            and self.accepts_edits is not False
            and (not goal_differences or self.accepts_goal_differences is not False)
        )



@dataclass(frozen=True)
class HostLease:
    host: str
    worker: str
    tiers: list[str]
    saver: str | None = None
    kind: WorkerKind = "ordinary"
    expires_at: datetime | None = None
    room_active: bool = True


@dataclass(frozen=True)
class FinishingAction:
    token: UUID
    host: str
    worker: str
    kind: WorkerKind
    expires_at: datetime
    revoked: bool = False
    tiers: tuple[str, ...] = ()
    draining: bool = False

    def in_turnaround(self, now: datetime) -> bool:
        return not self.revoked and self.expires_at - RESULT_ROOM_TTL + timedelta(seconds=TURNAROUND_SECONDS) > now


@dataclass
class WorkerActivity:
    at: datetime
    rank: int
    tiers: tuple[str, ...]
    claims: int = 0
    kind: WorkerKind = "ordinary"
    draining: bool = False


@dataclass(frozen=True, slots=True)
class HostObservation:
    at: datetime
    report: HostReport
    short_since: datetime | None

    def sustained_memory_short(self, now: datetime) -> bool:
        return (
            self.short_since is not None and self.at - self.short_since >= MEMORY_WINDOW
            and now - self.at < MEMORY_WINDOW
        )


@dataclass(frozen=True, slots=True)
class MemoryBlockedWorkers:
    warm: int = 0
    burst: int = 0


@dataclass(frozen=True)
class RoomAdmission:
    allowed: bool
    observation: Room | None = None


class _Hosted(Protocol):
    @property
    def host(self) -> str | None: ...


class _HostEntries[K, V: _Hosted](MutableMapping[K, V]):
    def __init__(self) -> None:
        self._entries: dict[K, V] = {}
        self._by_host: dict[str | None, dict[K, V]] = {}

    def __getitem__(self, key: K) -> V:
        return self._entries[key]

    def __setitem__(self, key: K, entry: V) -> None:
        old = self._entries.get(key)
        if old is not None and old.host != entry.host:
            del self[key]
        self._entries[key] = entry
        self._by_host.setdefault(entry.host, {})[key] = entry

    def __delitem__(self, key: K) -> None:
        entry = self._entries.pop(key)
        entries = self._by_host[entry.host]
        del entries[key]
        if not entries:
            del self._by_host[entry.host]

    def __iter__(self) -> Iterator[K]:
        return iter(self._entries)

    def __len__(self) -> int:
        return len(self._entries)

    def items(self) -> ItemsView[K, V]:
        return self._entries.items()

    def values(self) -> ValuesView[V]:
        return self._entries.values()

    def on_host(self, host: str, /) -> ItemsView[K, V]:
        return self._by_host.get(host, {}).items()

    def values_for(self, host: str | None, /) -> ValuesView[V]:
        return self.values() if host is None else self._by_host.get(host, {}).values()


@dataclass(frozen=True, slots=True)
class CheckCapacity:
    claiming: int
    idle: int
    revoked: int
    cleanup: int
    room: int | None


class HostTracker:
    def __init__(self, checks_above_base_per_32: int = 3, checks_above_base_min: int = 0) -> None:
        self.reports: dict[str, HostObservation] = {}
        self.check_reports: dict[str, HostObservation] = {}
        self.disk_reports: dict[str, HostObservation] = {}
        self.workers: dict[str, dict[str, WorkerSighting]] = {}
        self.check_workers: dict[str, dict[str, WorkerSighting]] = {}
        self.host_bases: dict[str, int] = {}
        self.checks_above_base_per_32 = checks_above_base_per_32
        self.checks_above_base_min = checks_above_base_min
        self.leases = _HostEntries[UUID, HostLease]()
        self.restored_leases = _HostEntries[UUID, RestoredLease]()
        self.finishing = _HostEntries[tuple[str, str], FinishingAction]()
        self.restored_bases_until: dict[str, datetime] = {}
        self.pending = _HostEntries[UUID, HostLease]()
        self.revoked: set[UUID] = set()
        self.activity: dict[tuple[str, str], WorkerActivity] = {}
        self.spans = FleetSpans()
        # A streak's batch becomes None once failures span multiple batches.
        self.infra_streak: dict[str, tuple[int, UUID | None]] = {}
        self.check_infra_streak: dict[str, tuple[int, UUID | None]] = {}
        self.probe_at: dict[tuple[str, WorkerKind], datetime] = {}
        self._burst_host_peaks: dict[str, int] = {}

    def report(
        self, report: HostReport, clock: Callable[[], datetime], *, kind: WorkerKind = "ordinary",
    ) -> bool:
        if report.memory_short is None:
            return False
        reports = self.reports if kind == "ordinary" else self.check_reports
        previous = reports.get(report.id)
        if previous is None and len(reports) >= MAX_HOSTS:
            return False
        if previous is not None and report.cpu_idle_pct is None:
            report = replace(report, cpu_idle_pct=previous.report.cpu_idle_pct)
        now = clock()
        short_since = now if report.memory_short else None
        if short_since is not None and previous is not None and now - previous.at < MEMORY_WINDOW:
            short_since = previous.short_since or now
        observation = HostObservation(now, report, short_since)
        reports[report.id] = observation
        if report.disk_free is not None:
            self.disk_reports[report.id] = observation
        return True

    def seen(
        self, host_id: str, worker: str, tiers: list[str], clock: Callable[[], datetime], *,
        kind: WorkerKind = "ordinary", host_workers: int | None = None, draining: bool = False,
        accepts_edits: bool | None = None,
        accepts_goal_differences: bool | None = None,
    ) -> bool:
        sightings = self._sightings(kind)
        if host_id not in sightings and len(sightings) >= MAX_HOSTS:
            return False
        at = clock()
        report = self.reports.get(host_id)
        rank = 0 if report is None else report.report.rank
        activity = self.activity.setdefault(
            (host_id, worker), WorkerActivity(at, rank, tuple(tiers), kind=kind),
        )
        activity.at = at
        if tiers:
            activity.tiers = tuple(tiers)
        activity.draining |= draining
        workers = sightings.setdefault(host_id, {})
        previous = workers.get(worker)
        first_seen = at if previous is None else previous.first_seen
        if accepts_edits is None and previous is not None:
            accepts_edits = previous.accepts_edits
        if accepts_goal_differences is None and previous is not None:
            accepts_goal_differences = previous.accepts_goal_differences
        workers[worker] = WorkerSighting(
            at, first_seen, tuple(tiers), kind, activity.draining, accepts_edits,
            accepts_goal_differences=accepts_goal_differences,
        )
        if kind == "check" and host_workers is not None:
            self.host_bases[host_id] = host_workers
            self.spans.observe_check_host(host_id, host_workers, at)
        if activity.draining or activity.claims == 0:
            state = "draining" if activity.draining else None
            self.spans.observe(
                host_id, worker, activity.tiers, rank, state, at, kind=kind,
            )
        return True

    def draining(self, host: str, worker: str) -> bool:
        sighting = self.activity.get((host, worker))
        return sighting is not None and sighting.draining

    def _sightings(self, kind: WorkerKind) -> dict[str, dict[str, WorkerSighting]]:
        return self.workers if kind == "ordinary" else self.check_workers

    def has_sightings(self, host: str, kind: WorkerKind) -> bool:
        return host in self._sightings(kind)

    def has_idle_ordinary_worker(
        self, host: str, tier: str, now: datetime, *, include_pending: bool = False, burst_only: bool = False,
    ) -> bool:
        active = list(self._active_children(now, host=host, include_pending=include_pending))
        limit = self._room_limit(host, "ordinary")
        if limit is not None and len(active) >= limit:
            return False
        busy = {lease.worker for lease in active}
        return any(
            tier in sighting.tiers and not sighting.draining
            and (not burst_only or "high" in sighting.tiers)
            and worker not in busy and self._active(host, worker, now)
            for worker, sighting in self.ordinary_workers(host)
        )

    def first_check_workers_present(
        self, host: str, tier: str, now: datetime, *, include_pending: bool = False,
    ) -> bool:
        return self.has_idle_ordinary_worker(host, tier, now, include_pending=include_pending, burst_only=True) and any(
            not sighting.draining and (now - sighting.at).total_seconds() < HOST_REPORT_SECONDS
            for sighting in self.check_workers.get(host, {}).values()
        )

    def check_status(self, host: str) -> list[CheckWorkerStatus]:
        return [
            CheckWorkerStatus(worker, sighting.draining)
            for worker, sighting in sorted(self.check_workers.get(host, {}).items())
        ]

    def ordinary_leases(self) -> Iterator[HostLease]:
        return (lease for lease in self.leases.values() if lease.kind == "ordinary")

    def ordinary_workers(self, host: str) -> Iterator[tuple[str, WorkerSighting]]:
        return iter(self.workers.get(host, {}).items())

    def live_workers(self, host: str, kind: WorkerKind, now: datetime) -> Iterator[WorkerSighting]:
        leased = {lease.worker for lease in self._room_leases(now, host=host, include_pending=True)}
        sightings = self._sightings(kind).get(host, {})
        finishing = self._finishing_sightings(host, kind, now)
        yield from (
            sighting for worker, sighting in sightings.items()
            if worker not in finishing and (worker in leased or self._active(host, worker, now, consult_drain=False))
        )
        for lease in self.restored_leases.values_for(host):
            if (
                (lease.kind or "ordinary") == kind
                and lease.expires_at > now
                and (lease.worker not in sightings or not sightings[lease.worker].tiers)
            ):
                yield WorkerSighting(
                    now, now, tuple(lease.tiers or ()), kind, draining=self.draining(host, lease.worker),
                )
        yield from finishing.values()

    def _finishing_sightings(self, host: str, kind: WorkerKind, now: datetime) -> dict[str, WorkerSighting]:
        sightings = self._sightings(kind).get(host, {})
        finishing: dict[str, WorkerSighting] = {}
        for action in self.finishing.values_for(host):
            if action.kind != kind or not action.in_turnaround(now):
                continue
            sighting = sightings.get(action.worker)
            if sighting is None:
                sighting = WorkerSighting(now, now, action.tiers, kind, draining=self.draining(host, action.worker))
            finishing[action.worker] = replace(
                sighting, tiers=sighting.tiers or action.tiers, draining=sighting.draining or action.draining,
            )
        return finishing

    def probe_due(self, host_id: str, now: datetime, *, kind: WorkerKind) -> bool:
        key = host_id, kind
        probe = self.probe_at.get(key)
        if probe is None or (now - probe).total_seconds() >= PROBE_SECONDS:
            self.probe_at[key] = now
            return True
        return False

    def restore(
        self, leases: list[RestoredLease], recent: list[RecentRoomAttempt], check_hosts: list[CheckHostBase],
        now: datetime, revocation_ttl: timedelta,
    ) -> None:
        self.restored_leases.clear()
        self.restored_leases.update((lease.attempt_token, lease) for lease in leases)
        busy = {(lease.host, lease.worker) for lease in leases}
        for attempt in recent:
            stopping = attempt.outcome == "revoked" and attempt.received_at is None
            at = attempt.received_at or attempt.ended_at or attempt.leased_at
            deadline = at + (revocation_ttl if stopping else RESULT_ROOM_TTL)
            if attempt.kind == "check" and attempt.host_workers is not None and (
                deadline > self.restored_bases_until.get(attempt.host, now)
            ):
                self.restored_bases_until[attempt.host] = deadline
                self.host_bases[attempt.host] = attempt.host_workers
            if (
                attempt.ended_at is not None and deadline > now
                and attempt.expired_at is None
                and not attempt.returned
                and attempt.outcome not in ("declined", "memory_refused", "give_back", "unheld", "expired")
                and (attempt.host, attempt.worker) not in busy
            ):
                self.finishing[attempt.host, attempt.worker] = FinishingAction(
                    attempt.attempt_token, attempt.host, attempt.worker, attempt.kind or "ordinary", deadline, stopping,
                    tiers=tuple(attempt.tiers or ()),
                )
        self.host_bases.update(
            (lease.host, lease.host_workers)
            for lease in leases if lease.kind == "check" and lease.host is not None and lease.host_workers is not None
        )
        for host in check_hosts:
            self.host_bases[host.host] = host.host_workers
            until = host.started_at + timedelta(seconds=HOST_REPORT_SECONDS)
            self.restored_bases_until[host.host] = max(until, self.restored_bases_until.get(host.host, now))

    def lease(self, token: UUID, lease: HostLease) -> None:
        self.leases[token] = lease
        if len(self.leases) > MAX_LEASE_HOSTS:
            retired = next((token for token, entry in self.leases.items() if not entry.room_active), None)
            if retired is not None:
                del self.leases[retired]
                self.revoked.discard(retired)

    def mark_revoked(self, tokens: dict[UUID, datetime | None]) -> set[str]:
        hosts: set[str] = set()
        for token, deadline in tokens.items():
            if token in self.leases or token in self.pending:
                self.revoked.add(token)
            if (host := self._move_to_finishing(token, deadline, revoked=True)) is not None:
                hosts.add(host)
        return hosts

    def room_lease(self, token: UUID) -> HostLease | RestoredLease | None:
        lease = self.leases.get(token) or self.pending.get(token)
        if lease is not None:
            return lease if lease.room_active else None
        return self.restored_leases.get(token)

    def refresh_finishing_worker(
        self, token: UUID, clock: Callable[[], datetime], *, edit: bool, goal_differences: bool,
    ) -> None:
        lease = self.room_lease(token)
        if lease is None or lease.host is None:
            return
        kind = lease.kind or "ordinary"
        sighting = self._sightings(kind).get(lease.host, {}).get(lease.worker)
        if sighting is None and not edit:
            return
        tiers = list(sighting.tiers) if sighting is not None and sighting.tiers else lease.tiers or ["standard"]
        self.seen(
            lease.host, lease.worker, tiers, clock, kind=kind, accepts_edits=True if edit else None,
            accepts_goal_differences=True if goal_differences else None,
        )

    def revoked_room(self, token: UUID, now: datetime) -> FinishingAction | None:
        return next((
            action for action in self.finishing.values()
            if action.token == token and action.revoked and action.expires_at > now
        ), None)

    def finish_revoked_room(self, action: FinishingAction, at: datetime, *, spawned: bool, draining: bool = False) -> None:
        key = action.host, action.worker
        if self.finishing.get(key) != action:
            return
        if spawned:
            self.finishing[key] = replace(
                action, expires_at=at + RESULT_ROOM_TTL, revoked=False, draining=action.draining or draining,
            )
        else:
            del self.finishing[key]

    def finish_room(self, token: UUID, now: datetime, *, spawned: bool, draining: bool = False) -> None:
        # Completion is visible before a worker can release its action root.
        self._move_to_finishing(token, now + RESULT_ROOM_TTL if spawned else None, draining=draining)

    def _move_to_finishing(
        self, token: UUID, deadline: datetime | None, *, revoked: bool = False, draining: bool = False,
    ) -> str | None:
        origin = self.room_lease(token)
        self.restored_leases.pop(token, None)
        if deadline is not None and origin is not None and origin.host is not None:
            self.finishing[origin.host, origin.worker] = FinishingAction(
                token, origin.host, origin.worker, origin.kind or "ordinary", deadline, revoked,
                tiers=tuple(origin.tiers or ()), draining=draining,
            )
        for leases in (self.leases, self.pending):
            if (lease := leases.get(token)) is not None:
                leases[token] = replace(lease, room_active=False)
        return origin.host if origin is not None else None

    def worker_idle(self, host: str, worker: str) -> None:
        self.finishing.pop((host, worker), None)

    def expire_finishing(self, now: datetime) -> set[str]:
        expired = {key for key, action in self.finishing.items() if action.expires_at <= now}
        for key in expired:
            del self.finishing[key]
        return {host for host, _ in expired}

    def _room_leases(
        self, now: datetime, *, host: str | None = None, include_pending: bool = False,
    ) -> Iterator[HostLease | RestoredLease]:
        yield from (lease for lease in self.restored_leases.values_for(host) if lease.expires_at > now)
        for leases in ((self.leases, self.pending) if include_pending else (self.leases,)):
            yield from (
                lease for lease in leases.values_for(host)
                if lease.room_active and (lease.expires_at is None or lease.expires_at > now)
            )

    def _active_children(
        self, now: datetime, *, host: str | None = None, include_pending: bool = False,
    ) -> Iterator[HostLease | RestoredLease | FinishingAction]:
        yield from self._room_leases(now, host=host, include_pending=include_pending)
        yield from (action for action in self.finishing.values_for(host) if action.expires_at > now)

    def worker_leases(self, host: str, worker: str) -> Iterator[UUID]:
        return (
            token for leases in (self.leases, self.restored_leases)
            for token, lease in leases.on_host(host) if lease.worker == worker
        )

    def _room_limit(self, host: str, kind: WorkerKind) -> int | None:
        base = self.host_bases.get(host)
        if base is None or kind == "ordinary":
            return base
        return base + max(self.checks_above_base_min, base * self.checks_above_base_per_32 // 32)

    def hosts_at_base(self, now: datetime, *, include_pending: bool = False) -> set[str]:
        if not self.host_bases:
            return set()
        counts = Counter(lease.host for lease in self._active_children(now, include_pending=include_pending))
        return {host for host, base in self.host_bases.items() if counts[host] >= base}

    def has_room(self, host: str, kind: WorkerKind, now: datetime) -> bool:
        return self.free_room(host, kind, now) != 0

    def free_room(self, host: str, kind: WorkerKind, now: datetime) -> int | None:
        """Return None for a host without a room limit."""
        limit = self._room_limit(host, kind)
        return None if limit is None else max(
            0, limit - sum(1 for _ in self._active_children(now, host=host, include_pending=True)),
        )

    def admit(
        self, token: UUID, grant: HostLease, now: datetime,
    ) -> RoomAdmission:
        host = grant.host
        limit = self._room_limit(host, grant.kind)
        if limit is not None:
            local = list(self._active_children(now, host=host, include_pending=True))
            if len(local) >= limit:
                return RoomAdmission(False)
            self.pending[token] = grant
            checks = sum(lease.kind == "check" for lease in local)
            return RoomAdmission(True, Room(self.host_bases[host], len(local) - checks, checks, limit))
        active = list(self._room_leases(now, include_pending=True))
        self.pending[token] = grant
        if any(lease.host is None for lease in active):
            return RoomAdmission(True)
        local = [lease for lease in active if lease.host == host]
        workers = self.workers.get(host, {}).keys() | {grant.worker}
        workers.update(lease.worker for lease in local if lease.kind == "ordinary")
        children = sum(lease.saver != host for lease in local)
        checks = min(len(workers) // 16, sum(lease.saver == host for lease in active))
        return RoomAdmission(True, Room(len(workers), children, checks))

    def saver_unavailable(
        self, host: str, tier: str, now: datetime, *, include_pending: bool = False, failure_probe: bool = False,
    ) -> SaverUnavailable | None:
        if not self.observed_up(host, now, kind="check", include_pending=include_pending, failure_probe=failure_probe):
            return "target_down"
        if not self.check_workers.get(host):
            return "no_check_worker"
        active = Counter(
            lease.worker for lease in self._active_children(now, host=host, include_pending=include_pending)
        )
        live = self._live_checks(host, tier, now, active)
        if not live:
            return "target_down"
        if not self.has_memory_reading(host, now):
            return "target_short"
        limit = self._room_limit(host, "check")
        if limit is not None and active.total() >= limit:
            return "target_full"
        return None if live.difference(active) else "target_busy"

    def _live_checks(self, host: str, tier: str, now: datetime, active: Counter[str]) -> set[str]:
        workers = self.check_workers.get(host, {})
        return {
            worker for worker, sighting in workers.items()
            if tier in sighting.tiers and not sighting.draining
            and (worker in active or self._active(host, worker, now))
        }

    def check_capacity(self, host: str, tier: str, now: datetime) -> CheckCapacity:
        active = Counter(child.worker for child in self._active_children(now, host=host, include_pending=True))
        free = self._live_checks(host, tier, now, active).difference(active)
        claiming = sum(self.activity[host, worker].claims > 0 for worker in free)
        finishing = [
            action for action in self.finishing.values_for(host)
            if action.kind == "check" and action.expires_at > now
        ]
        revoked = sum(action.revoked for action in finishing)
        return CheckCapacity(claiming, len(free) - claiming, revoked, len(finishing) - revoked,
                             self.free_room(host, "check", now))

    def live_leases(self, now: datetime) -> Iterator[HostLease]:
        return (
            lease for token, lease in self.leases.items()
            if token not in self.revoked and (lease.expires_at is None or lease.expires_at > now)
        )

    def claim_started(
        self, host: str | None, worker: str, rank: int, tiers: list[str], now: datetime, *, kind: WorkerKind,
    ) -> None:
        if host is not None:
            activity = self.activity.setdefault((host, worker), WorkerActivity(now, rank, tuple(tiers), kind=kind))
            activity.at = now
            activity.claims += 1
            self.spans.observe(
                host, worker, activity.tiers, rank, "draining" if activity.draining else "waiting", now, kind=kind,
            )

    def claim_finished(self, host: str | None, worker: str, now: datetime) -> None:
        if host is not None:
            activity = self.activity[host, worker]
            activity.claims -= 1
            activity.at = now
            if activity.claims == 0:
                self.spans.observe(
                    host, worker, activity.tiers, activity.rank, "draining" if activity.draining else None, now,
                    kind=activity.kind,
                )

    def observe_states(self, now: datetime) -> None:
        busy = {(lease.host, lease.worker) for lease in self.live_leases(now)}
        for (host, worker), activity in list(self.activity.items()):
            if activity.claims or (host, worker) in busy:
                continue
            seconds = (now - activity.at).total_seconds()
            if seconds >= HOST_REPORT_SECONDS:
                self.spans.observe(
                    host, worker, activity.tiers, activity.rank, "gone", now, kind=activity.kind,
                )
                del self.activity[host, worker]
            elif seconds > TURNAROUND_SECONDS and not activity.draining:
                self.spans.observe(
                    host, worker, activity.tiers, activity.rank, "quiet", now, kind=activity.kind,
                )
        for host in self.reports.keys() | self.workers.keys() | {
            host for host, worker in self.spans.active if worker is None
        }:
            report = self.reports.get(host)
            rank = 0 if report is None else report.report.rank
            state = "quarantined" if self.quarantine(host, lambda: now) is not None else None
            self.spans.observe(host, None, None, rank, state, now)

    def _active(self, host: str, worker: str, now: datetime, *, consult_drain: bool = True) -> bool:
        activity = self.activity.get((host, worker))
        return activity is not None and (not consult_drain or not activity.draining) and (
            activity.claims > 0 or (now - activity.at).total_seconds() <= TURNAROUND_SECONDS
        )

    def observed_up(
        self, host: str, now: datetime, *, kind: WorkerKind = "ordinary", include_pending: bool = False,
        failure_probe: bool = False,
    ) -> bool:
        quarantine = self.quarantine(host, lambda: now, kind=kind)
        if quarantine is not None and not (failure_probe and quarantine == "failures"):
            return False
        consult_drain = kind == "check"
        leases = self._active_children if consult_drain else self._room_leases
        return (
            any(
                not consult_drain or not self.draining(host, lease.worker)
                for lease in leases(now, host=host, include_pending=include_pending)
            )
            or any(
                self._active(host, worker, now, consult_drain=consult_drain)
                for workers in (self.workers, self.check_workers)
                for worker in workers.get(host, {})
            )
        )

    def has_memory_reading(self, host: str, now: datetime, *, report: HostReport | None = None) -> bool:
        if report is None:
            entry = self.reports.get(host)
            check = self.check_reports.get(host)
            if check is not None and (entry is None or check.at > entry.at):
                entry = check
            if entry is None or (now - entry.at).total_seconds() >= HOST_REPORT_SECONDS:
                return False
            report = entry.report
        return report.mem_available is not None and report.mem_available >= MEMORY_FLOOR

    def quarantine(
        self, host_id: str, clock: Callable[[], datetime], *, kind: WorkerKind = "ordinary",
    ) -> Quarantine | None:
        entry = self.disk_reports.get(host_id)
        if entry is not None and (clock() - entry.at).total_seconds() < HOST_REPORT_SECONDS:
            free = entry.report.disk_free
            if free is not None and free < DISK_FLOOR:
                return "disk"
        if self._failing(host_id, kind):
            return "failures"
        return None

    def _failing(self, host_id: str, kind: WorkerKind) -> bool:
        streak = self.infra_streak if kind == "ordinary" else self.check_infra_streak
        count, batch = streak.get(host_id, (0, None))
        return count >= QUARANTINE_FAILURES and batch is None

    def record_result(
        self, host_id: str, batch_id: UUID, result: Result, clock: Callable[[], datetime], *,
        kind: WorkerKind, worker: str | None = None, draining: bool = False,
    ) -> None:
        """Only evidence the action ran clears a failure quarantine."""
        if result.failure == "unavailable" and (draining or (worker is not None and self.draining(host_id, worker))):
            return
        streak = self.infra_streak if kind == "ordinary" else self.check_infra_streak
        probe_key = host_id, kind
        if result.status != "failed" or result.failure in RAN_FAILURES:
            streak.pop(host_id, None)
            self.probe_at.pop(probe_key, None)
            return
        if result.failure in ("ahead-abandoned", "declined", "memory_refused"):
            return

        infra_failure = result.failure in INFRA_FAILURES
        if infra_failure:
            count, batch = streak.get(host_id, (0, batch_id))
            streak[host_id] = (count + 1, batch if batch == batch_id else None)
        if self._failing(host_id, kind):
            self.probe_at[probe_key] = clock()
        elif not infra_failure:
            streak.pop(host_id, None)

    def quarantined_workers(self, clock: Callable[[], datetime]) -> tuple[int, int]:
        """Leased workers still count toward capacity for their running actions."""
        busy = {(lease.host, lease.worker) for lease in self.ordinary_leases()}
        warm = burst = 0
        for host_id, workers in self.workers.items():
            if self.quarantine(host_id, clock) is not None:
                for worker, sighting in workers.items():
                    tiers = sighting.tiers
                    if (host_id, worker) not in busy:
                        burst += "high" in tiers
                        warm += "high" not in tiers
        return warm, burst

    def memory_blocked_workers(self, now: datetime, claiming: Set[tuple[str, str]]) -> MemoryBlockedWorkers:
        blocked = {
            host for host, observation in self.reports.items()
            if observation.sustained_memory_short(now) and self.quarantine(host, lambda: now) is None
        }
        if not blocked:
            return MemoryBlockedWorkers()
        leased = {
            (host, lease.worker) for host in blocked
            for lease in self._room_leases(now, host=host) if lease.kind != "check"
        }
        # A stopped worker and its replacement cannot both span the same instant.
        boundary = now - MEMORY_WINDOW
        warm = burst = 0
        for host in blocked:
            for worker, sighting in self.ordinary_workers(host):
                if (
                    not sighting.tiers or not (sighting.first_seen <= boundary < sighting.at)
                    or (host, worker) in leased or (host, worker) in claiming
                ):
                    continue
                if "high" in sighting.tiers:
                    burst += 1
                else:
                    warm += 1
        return MemoryBlockedWorkers(warm=warm, burst=burst)

    def memory_short(
        self, host_id: str, clock: Callable[[], datetime], *, kind: WorkerKind = "ordinary", edit: bool = False,
    ) -> bool:
        now = clock()
        reports = self.reports if kind == "ordinary" else self.check_reports
        entry = reports.get(host_id)
        if entry is None or (now - entry.at).total_seconds() >= HOST_REPORT_SECONDS:
            return False
        if entry.report.memory_short:
            return True
        available = entry.report.mem_available
        if not edit or available is None or available >= MEMORY_FLOOR:
            return False
        # The edit can take the lease back and checks measured headroom before starting.
        ordinary = self.reports.get(host_id)
        return (
            ordinary is None
            or (now - ordinary.at).total_seconds() >= HOST_REPORT_SECONDS
            or available + ordinary.report.preparation_charge < MEMORY_FLOOR
        )

    def forget_silent(self, now: datetime) -> bool:
        forgotten = False
        for sightings in (self.workers, self.check_workers):
            for host, workers in list(sightings.items()):
                fresh = {
                    worker: seen for worker, seen in workers.items()
                    if (now - seen.at).total_seconds() < HOST_REPORT_SECONDS
                }
                forgotten |= len(fresh) < len(workers)
                if fresh:
                    sightings[host] = fresh
                else:
                    del sightings[host]
        active = {lease.host for lease in self._active_children(now) if lease.kind == "check"}
        self.restored_bases_until = {host: until for host, until in self.restored_bases_until.items() if until > now}
        bases = {
            host: base for host, base in self.host_bases.items()
            if host in self.check_workers or host in active or host in self.restored_bases_until
        }
        reports = {
            host: observation for host, observation in self.reports.items()
            if (now - observation.at).total_seconds() < HOST_REPORT_SECONDS or host in self.workers
        }
        forgotten |= len(bases) < len(self.host_bases) or len(reports) < len(self.reports)
        self.host_bases = bases
        self.reports = reports
        self.check_reports = {
            host: observation for host, observation in self.check_reports.items()
            if (now - observation.at).total_seconds() < HOST_REPORT_SECONDS or host in self.check_workers
        }
        disks = {
            host: observation for host, observation in self.disk_reports.items()
            if (now - observation.at).total_seconds() < HOST_REPORT_SECONDS
        }
        forgotten |= len(disks) < len(self.disk_reports)
        self.disk_reports = disks
        return forgotten

    def forget_quarantines(self) -> None:
        known = self.reports.keys() | self.workers.keys()
        self.infra_streak = {host: n for host, n in self.infra_streak.items() if host in known}
        self.check_infra_streak = {host: n for host, n in self.check_infra_streak.items() if host in self.check_workers}
        self.probe_at = {
            (host, kind): at for (host, kind), at in self.probe_at.items()
            if host in (self.infra_streak if kind == "ordinary" else self.check_infra_streak)
        }

    def live_burst_slots(
        self, now: datetime, claiming: Set[tuple[str, str]], clock: Callable[[], datetime]
    ) -> int:
        """Use peak concurrency on each live host so a partly drained host retains its slots.

        Counting recent sightings would double-count restarted workers with new names.
        """
        running = {(lease.host, lease.worker) for lease in self.ordinary_leases()} | claiming
        peaks: dict[str, int] = {}
        for host_id, workers in self.workers.items():
            burst = [
                worker for worker, sighting in workers.items()
                if "high" in sighting.tiers and (now - sighting.at).total_seconds() < HOST_REPORT_SECONDS
            ]
            if burst and self.quarantine(host_id, clock) is None:
                peaks[host_id] = max(
                    self._burst_host_peaks.get(host_id, 0), sum((host_id, worker) in running for worker in burst)
                )
        self._burst_host_peaks = peaks
        return sum(peaks.values())
