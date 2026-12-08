"""Process-local host reports, worker sightings and quarantine state."""

from collections.abc import Callable, Iterator, Set
from dataclasses import dataclass, replace
from datetime import datetime
from uuid import UUID

from remote_exec.formats import DISK_FLOOR, Result
from remote_exec.memory_shadow import MEMORY_FLOOR

from .models import INFRA_FAILURES, MAX_LEASE_HOSTS, RAN_FAILURES, HostReport, Quarantine
from .records import RestoredLease, Room
from .spans import TURNAROUND_SECONDS, FleetSpans

HOST_REPORT_SECONDS = 120
MAX_HOSTS = 1000
QUARANTINE_FAILURES = 5
PROBE_SECONDS = 60


@dataclass(frozen=True)
class HostLease:
    host: str
    worker: str
    tiers: list[str]
    saver: str | None = None
    kind: str = "ordinary"
    expires_at: datetime | None = None
    room_active: bool = True


@dataclass
class WorkerActivity:
    at: datetime
    rank: int
    tiers: tuple[str, ...]
    claims: int = 0


class HostTracker:
    def __init__(self) -> None:
        self.reports: dict[str, tuple[datetime, HostReport]] = {}
        self.workers: dict[str, dict[str, tuple[datetime, tuple[str, ...]]]] = {}
        self.leases: dict[UUID, HostLease] = {}
        self.restored_leases: dict[UUID, RestoredLease] = {}
        self.pending: dict[UUID, HostLease] = {}
        self.revoked: set[UUID] = set()
        self.activity: dict[tuple[str, str], WorkerActivity] = {}
        self.spans = FleetSpans()
        # A streak's batch becomes None once failures span multiple batches.
        self.infra_streak: dict[str, tuple[int, UUID | None]] = {}
        self.probe_at: dict[str, datetime] = {}
        self._burst_host_peaks: dict[str, int] = {}

    def report(self, report: HostReport, clock: Callable[[], datetime]) -> bool:
        if report.memory_short is None:
            return False
        previous = self.reports.get(report.id)
        if previous is None and len(self.reports) >= MAX_HOSTS:
            return False
        if previous is not None and report.cpu_idle_pct is None:
            report = replace(report, cpu_idle_pct=previous[1].cpu_idle_pct)
        self.reports[report.id] = (clock(), report)
        return True

    def seen(self, host_id: str, worker: str, tiers: list[str], clock: Callable[[], datetime]) -> bool:
        if host_id in self.workers or len(self.workers) < MAX_HOSTS:
            at = clock()
            self.workers.setdefault(host_id, {})[worker] = (at, tuple(tiers))
            entry = self.reports.get(host_id)
            rank = 0 if entry is None else entry[1].rank
            activity = self.activity.setdefault((host_id, worker), WorkerActivity(at, rank, tuple(tiers)))
            activity.at = at
            if activity.claims == 0:
                self.spans.observe(host_id, worker, activity.tiers, activity.rank, None, at)
            return True
        return False

    def probe_due(self, host_id: str, now: datetime) -> bool:
        probe = self.probe_at.get(host_id)
        if probe is None or (now - probe).total_seconds() >= PROBE_SECONDS:
            self.probe_at[host_id] = now
            return True
        return False

    def lease(self, token: UUID, lease: HostLease) -> None:
        self.leases[token] = lease
        if len(self.leases) > MAX_LEASE_HOSTS:
            oldest = next(iter(self.leases))
            del self.leases[oldest]
            self.revoked.discard(oldest)

    def mark_revoked(self, tokens: list[UUID]) -> None:
        self.revoked.update(token for token in tokens if token in self.leases or token in self.pending)
        for token in tokens:
            self.restored_leases.pop(token, None)

    def end_room_observation(self, token: UUID) -> None:
        self.restored_leases.pop(token, None)
        for leases in (self.leases, self.pending):
            if (lease := leases.get(token)) is not None:
                leases[token] = replace(lease, room_active=False)

    def observe_grant(
        self, token: UUID, grant: HostLease, now: datetime,
    ) -> Room | None:
        host = grant.host
        self.restored_leases = {
            key: lease for key, lease in self.restored_leases.items() if lease.expires_at > now
        }
        active = [
            *(lease for lease in self.live_leases(now) if lease.room_active),
            *self.restored_leases.values(),
            *(lease for key, lease in self.pending.items() if key not in self.revoked and lease.room_active),
        ]
        self.pending[token] = grant
        if any(lease.host is None for lease in self.restored_leases.values()):
            return None
        workers = self.workers.get(host, {}).keys() | {grant.worker}
        workers.update(lease.worker for lease in active if lease.host == host and lease.kind == "ordinary")
        children = sum(lease.host == host and lease.saver != host for lease in active)
        checks = min(len(workers) // 16, sum(lease.saver == host for lease in active))
        return Room(len(workers), children, checks)

    def live_leases(self, now: datetime) -> Iterator[HostLease]:
        return (
            lease for token, lease in self.leases.items()
            if token not in self.revoked and (lease.expires_at is None or lease.expires_at > now)
        )

    def claim_started(self, host: str | None, worker: str, rank: int, tiers: list[str], now: datetime) -> None:
        if host is not None:
            activity = self.activity.setdefault((host, worker), WorkerActivity(now, rank, tuple(tiers)))
            activity.at = now
            activity.claims += 1
            self.spans.observe(host, worker, activity.tiers, rank, "waiting", now)

    def claim_finished(self, host: str | None, worker: str, now: datetime) -> None:
        if host is not None:
            activity = self.activity[host, worker]
            activity.claims -= 1
            activity.at = now
            if activity.claims == 0:
                self.spans.observe(host, worker, activity.tiers, activity.rank, None, now)

    def observe_states(self, now: datetime) -> None:
        busy = {(lease.host, lease.worker) for lease in self.live_leases(now)}
        for (host, worker), activity in list(self.activity.items()):
            if activity.claims or (host, worker) in busy:
                continue
            seconds = (now - activity.at).total_seconds()
            if seconds >= HOST_REPORT_SECONDS:
                self.spans.observe(host, worker, activity.tiers, activity.rank, "gone", now)
                del self.activity[host, worker]
            elif seconds > TURNAROUND_SECONDS:
                self.spans.observe(host, worker, activity.tiers, activity.rank, "quiet", now)
        for host in self.reports.keys() | self.workers.keys() | {
            host for host, worker in self.spans.active if worker is None
        }:
            report = self.reports.get(host)
            rank = 0 if report is None else report[1].rank
            state = "quarantined" if self.quarantine(host, lambda: now) is not None else None
            self.spans.observe(host, None, None, rank, state, now)

    def observed_up(self, host: str, now: datetime) -> bool:
        return self.quarantine(host, lambda: now) is None and (
            any(lease.host == host for lease in self.live_leases(now))
            or any(
                (now - at).total_seconds() <= TURNAROUND_SECONDS for at, _ in self.workers.get(host, {}).values()
            )
            or any(key[0] == host and worker.claims for key, worker in self.activity.items())
        )

    def has_memory_reading(self, host: str, now: datetime) -> bool:
        entry = self.reports.get(host)
        if entry is None:
            return False
        at, report = entry
        return (
            (now - at).total_seconds() < HOST_REPORT_SECONDS
            and report.mem_available is not None
            and report.mem_available >= MEMORY_FLOOR
        )

    def quarantine(self, host_id: str, clock: Callable[[], datetime]) -> Quarantine | None:
        entry = self.reports.get(host_id)
        if entry is not None and (clock() - entry[0]).total_seconds() < HOST_REPORT_SECONDS:
            free = entry[1].disk_free
            if free is not None and free < DISK_FLOOR:
                return "disk"
        if self._failing(host_id):
            return "failures"
        return None

    def _failing(self, host_id: str) -> bool:
        count, batch = self.infra_streak.get(host_id, (0, None))
        return count >= QUARANTINE_FAILURES and batch is None

    def record_result(self, host_id: str, batch_id: UUID, result: Result, clock: Callable[[], datetime]) -> None:
        """Only evidence the action ran clears a failure quarantine."""
        failing = self._failing(host_id)
        if result.status != "failed" or result.failure in RAN_FAILURES:
            self.infra_streak.pop(host_id, None)
            self.probe_at.pop(host_id, None)
        elif result.failure in INFRA_FAILURES:
            count, batch = self.infra_streak.get(host_id, (0, batch_id))
            self.infra_streak[host_id] = (count + 1, batch if batch == batch_id else None)
            if self._failing(host_id):
                self.probe_at[host_id] = clock()
        elif result.failure in ("ahead-abandoned", "declined"):
            pass
        elif not failing:
            self.infra_streak.pop(host_id, None)
        else:
            self.probe_at[host_id] = clock()

    def quarantined_workers(self, clock: Callable[[], datetime]) -> tuple[int, int]:
        """Leased workers still count toward capacity for their running actions."""
        busy = {(lease.host, lease.worker) for lease in self.leases.values()}
        warm = burst = 0
        for host_id, workers in self.workers.items():
            if self.quarantine(host_id, clock) is not None:
                for worker, (_, tiers) in workers.items():
                    if (host_id, worker) not in busy:
                        burst += "high" in tiers
                        warm += "high" not in tiers
        return warm, burst

    def memory_short(self, host_id: str, clock: Callable[[], datetime]) -> bool:
        entry = self.reports.get(host_id)
        return (
            entry is not None and bool(entry[1].memory_short)
            and (clock() - entry[0]).total_seconds() < HOST_REPORT_SECONDS
        )

    def forget_silent(self, now: datetime) -> None:
        self.workers = {
            host: fresh
            for host, workers in self.workers.items()
            if (fresh := {
                worker: seen for worker, seen in workers.items()
                if (now - seen[0]).total_seconds() < HOST_REPORT_SECONDS
            })
        }
        self.reports = {
            host: (at, report)
            for host, (at, report) in self.reports.items()
            if (now - at).total_seconds() < HOST_REPORT_SECONDS or host in self.workers
        }

    def forget_quarantines(self) -> None:
        known = self.reports.keys() | self.workers.keys()
        self.infra_streak = {host: n for host, n in self.infra_streak.items() if host in known}
        self.probe_at = {host: at for host, at in self.probe_at.items() if host in known}

    def live_burst_slots(
        self, now: datetime, claiming: Set[tuple[str, str]], clock: Callable[[], datetime]
    ) -> int:
        """Use peak concurrency on each live host so a partly drained host retains its slots.

        Counting recent sightings would double-count restarted workers with new names.
        """
        running = {(lease.host, lease.worker) for lease in self.leases.values()} | claiming
        peaks: dict[str, int] = {}
        for host_id, workers in self.workers.items():
            burst = [
                worker for worker, (seen, tiers) in workers.items()
                if "high" in tiers and (now - seen).total_seconds() < HOST_REPORT_SECONDS
            ]
            if burst and self.quarantine(host_id, clock) is None:
                peaks[host_id] = max(
                    self._burst_host_peaks.get(host_id, 0), sum((host_id, worker) in running for worker in burst)
                )
        self._burst_host_peaks = peaks
        return sum(peaks.values())
