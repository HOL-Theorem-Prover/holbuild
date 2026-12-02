"""Process-local host reports, worker sightings and quarantine state."""

from collections.abc import Callable, Set
from dataclasses import replace
from datetime import datetime
from uuid import UUID

from remote_exec.formats import DISK_FLOOR, Result

from .models import INFRA_FAILURES, MAX_LEASE_HOSTS, RAN_FAILURES, HostReport, Quarantine

# A host none of whose workers reported for this long is left out of the queue's hosts, and forgotten.
HOST_REPORT_SECONDS = 120
# Hosts the coordinator remembers at most; a report from another host beyond them is dropped.
MAX_HOSTS = 1000
QUARANTINE_FAILURES = 5
PROBE_SECONDS = 60


class HostTracker:
    def __init__(self) -> None:
        # Only reports this coordinator process received.
        self.reports: dict[str, tuple[datetime, HostReport]] = {}
        self.workers: dict[str, dict[str, tuple[datetime, tuple[str, ...]]]] = {}  # when seen, and its tiers
        # The host, worker and tiers of each lease seen by this process, oldest first.
        self.leases: dict[UUID, tuple[str, str, list[str]]] = {}
        # Consecutive infrastructure failures and their batch (None if they span several), and the last probe.
        self.infra_streak: dict[str, tuple[int, UUID | None]] = {}
        self.probe_at: dict[str, datetime] = {}
        self._burst_host_peaks: dict[str, int] = {}

    def report(self, report: HostReport, clock: Callable[[], datetime]) -> bool:
        """Keep fresh readings, retaining the previous CPU reading if this report omits it."""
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
            self.workers.setdefault(host_id, {})[worker] = (clock(), tuple(tiers))
            return True
        return False

    def probe_due(self, host_id: str, now: datetime) -> bool:
        probe = self.probe_at.get(host_id)
        if probe is None or (now - probe).total_seconds() >= PROBE_SECONDS:
            self.probe_at[host_id] = now
            return True
        return False

    def lease(self, token: UUID, host_id: str, worker: str, tiers: list[str]) -> None:
        self.leases[token] = (host_id, worker, tiers)
        if len(self.leases) > MAX_LEASE_HOSTS:
            del self.leases[next(iter(self.leases))]

    def quarantine(self, host_id: str, clock: Callable[[], datetime]) -> Quarantine | None:
        """Why host ``host_id`` gets no work, or None if it gets its share: its latest report, if fresh, has less
        than DISK_FLOOR free, or its last QUARANTINE_FAILURES results were infrastructure failures. A host short
        on disk gets out by reporting room; one that only fails, by a probe claim that succeeds."""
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
        """Count ``result`` of batch ``batch_id`` from host ``host_id`` towards its quarantine. Only a result showing
        the host ran the action ends a quarantine for failures, so another failed probe restarts its PROBE_SECONDS;
        a failure that says nothing about the host, as loading ahead given up, leaves the count as it is."""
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
        """The warm and burst workers on quarantined hosts that hold no lease. One running an action stays
        capacity for that action, which the queue counts as running, until it ends."""
        busy = {(host_id, worker) for host_id, worker, _ in self.leases.values()}
        warm = burst = 0
        for host_id, workers in self.workers.items():
            if self.quarantine(host_id, clock) is not None:
                for worker, (_, tiers) in workers.items():
                    if (host_id, worker) not in busy:
                        burst += "high" in tiers
                        warm += "high" not in tiers
        return warm, burst

    def memory_short(self, host_id: str, clock: Callable[[], datetime]) -> bool:
        """Whether the fresh report of ``host_id`` says it is short of memory: its workers wait for memory before
        they claim, so a build left for it would wait while another host could run it now."""
        entry = self.reports.get(host_id)
        return (
            entry is not None and bool(entry[1].memory_short)
            and (clock() - entry[0]).total_seconds() < HOST_REPORT_SECONDS
        )

    def forget_silent(self, now: datetime) -> None:
        """Forget silent workers and hosts that have neither a fresh report nor a live worker."""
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
        """The burst worker slots of the live burst hosts: those not quarantined with a burst worker seen in the last
        ``HOST_REPORT_SECONDS``. Each counts the most burst workers it ran at once while live, so one a dip partly
        drained still counts its full slots for a new wave. Running means holding a lease or claiming: a stopped
        worker stays seen for a while and its replacement comes under a new name, so the workers seen would count
        both."""
        running = {(host, worker) for host, worker, _ in self.leases.values()} | claiming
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
