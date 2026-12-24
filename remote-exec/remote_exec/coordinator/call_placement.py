"""Admission and locality policy for ordinary proof calls and pinned edits."""

import asyncio
from collections.abc import Callable
from dataclasses import dataclass
from datetime import datetime, timedelta
from uuid import UUID

from pydantic import TypeAdapter
from sqlalchemy.ext.asyncio import AsyncConnection

from remote_exec.formats import WorkerKind

from . import call_queries as q
from . import records as r
from .call_state import CallControl
from .holds import LOCALITY_HOLD_SECONDS, Holds
from .hosts import HostTracker
from .models import HostReport, ReadyCheck

__all__ = ["CALL_HOLD", "CallPlacement"]

CALL_HOLD = timedelta(seconds=LOCALITY_HOLD_SECONDS)
_count = TypeAdapter(int)


@dataclass(frozen=True)
class Offer:
    allowed: bool
    changed: bool = False


class CallPlacement:
    def __init__(
        self,
        hosts: HostTracker,
        holds: Holds,
        clock: Callable[[], datetime],
        ordinary_allowed: Callable[[r.ClaimReading, int], bool],
    ) -> None:
        self.hosts = hosts
        self.holds = holds
        self.clock = clock
        self.ordinary_allowed = ordinary_allowed

    def worker_available(self, host: str, worker: str, kind: WorkerKind) -> bool:
        return not self.hosts.draining(host, worker) and self.hosts.quarantine(host, self.clock, kind=kind) is None

    def edit_memory_available(self, host: str, kind: WorkerKind) -> bool:
        return not self.hosts.memory_short(host, self.clock, kind=kind, edit=True)

    def has_memory(self, report: HostReport, kind: WorkerKind, *, edit: bool = False) -> bool:
        if edit:
            return not report.memory_short and self.edit_memory_available(report.id, kind)
        return not (report.memory_short or (kind == "ordinary" and self.hosts.memory_short(report.id, self.clock)))

    def proof_waiter_kind(self, host: str) -> WorkerKind:
        return "check" if host in self.hosts.host_bases else "ordinary"

    def proof_waiter_compatible(self, host: str, kind: WorkerKind, *, pinned: bool) -> bool:
        return pinned or kind == "ordinary" or host in self.hosts.host_bases

    def proof_waiter_healthy(self, report: HostReport, kind: WorkerKind, *, pinned: bool) -> bool:
        return self.has_memory(report, kind) and (
            pinned or kind != "check" or self._check_worker_memory(report, self.clock())
        )

    def _check_worker_memory(self, report: HostReport, now: datetime) -> bool:
        return self.hosts.has_memory_reading(report.id, now, report=report) and self.hosts.has_memory_reading(
            report.id, now
        )

    def proof_locally_released(self, host: str) -> bool:
        if self.hosts.quarantine(host, self.clock) == "disk":
            return True
        if host in self.hosts.host_bases:
            # A restored base alone says nothing about workers connected to another replica.
            return (
                self.hosts.has_sightings(host, "check")
                and self.hosts.saver_unavailable(
                    host,
                    q.TIER,
                    self.clock(),
                )
                is not None
            )
        return self.hosts.memory_short(host, self.clock) or self.hosts.quarantine(host, self.clock) is not None

    def edit_unavailable(self, control: CallControl) -> str | None:
        target = control.target
        if target is None:
            return "no_target_host"
        kinds: tuple[WorkerKind, ...] = ("ordinary", "check")
        if not any(self.hosts.has_sightings(target, kind) for kind in kinds):
            if self.hosts.quarantine(target, self.clock) == "disk":
                return "target_quarantined"
            # Another coordinator may have the target's worker observations.
            return None
        now = self.clock()
        live = compatible = non_draining = healthy = False
        for kind in kinds:
            workers = list(self.hosts.live_workers(target, kind, now))
            live |= bool(workers)
            matching = [
                worker for worker in workers if worker.may_accept_edit(goal_differences=control.goal_differences)
            ]
            compatible |= bool(matching)
            if not any(not worker.draining for worker in matching):
                continue
            non_draining = True
            if self.hosts.quarantine(target, self.clock, kind=kind) is not None:
                continue
            healthy = True
            if self.edit_memory_available(target, kind):
                return None
        if healthy:
            return "target_short"
        if not live:
            return "target_down"
        if not compatible:
            return "no_edit_worker"
        return "target_quarantined" if non_draining else "target_draining"

    async def fits_packing(self, conn: AsyncConnection, reading: r.ClaimReading, kind: WorkerKind) -> bool:
        if kind != "ordinary" or reading.tiers[0] == q.TIER:
            return True
        ready = await conn.scalar(q.COUNT_OPEN, {"hold_cutoff": self.clock() - CALL_HOLD})
        return self.ordinary_allowed(reading, max(1, _count.validate_python(ready)))

    def proof_offer(
        self,
        call_id: UUID,
        control: CallControl,
        ready_at: datetime,
        report: HostReport,
        kind: WorkerKind,
        now: datetime,
    ) -> Offer:
        host = report.id
        target = control.target
        if control.probe_source is not None:
            return Offer(host == target and (kind == "ordinary" or not control.refused))
        if target is None or control.refused:
            return Offer(kind == "ordinary")
        if target in self.hosts.host_bases:
            return self._base_offer(call_id, control, target, ready_at, report, kind, now)
        if kind != "ordinary":
            return Offer(False)
        if target == host or control.released or now >= ready_at + CALL_HOLD:
            return Offer(True)
        if self.hosts.memory_short(target, self.clock) or self.hosts.quarantine(target, self.clock) is not None:
            control.released = True
            control.record_saver_release(now)
            return Offer(True, True)
        return Offer(False)

    def _base_offer(
        self,
        call_id: UUID,
        control: CallControl,
        target: str,
        ready_at: datetime,
        report: HostReport,
        kind: WorkerKind,
        now: datetime,
    ) -> Offer:
        host = report.id
        if (
            not self.hosts.has_sightings(target, "check")
            and self.hosts.quarantine(target, self.clock, kind="check") is None
        ):
            # A restored base can have waiting check workers on another coordinator.
            return Offer(kind == "ordinary" and (host == target or control.released or now >= ready_at + CALL_HOLD))
        check = ReadyCheck(call_id, q.TIER, r.CALL_ACTION, r.CALL_ACTION, ready_at)
        route = self.holds.route_check(
            check,
            self.hosts,
            target,
            lambda _refusing_host: frozenset(),
            now,
            asyncio.get_running_loop().time(),
        )
        changed = not control.released and route.released is not None
        if changed:
            control.released = True
            control.record_saver_release(now)
        if kind == "check" and not self.hosts.has_memory_reading(host, now, report=report):
            return Offer(False, changed)
        return Offer(kind == "ordinary" and control.released or route.offers(host, kind), changed)
