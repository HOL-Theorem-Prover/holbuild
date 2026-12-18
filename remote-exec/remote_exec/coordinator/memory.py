"""Memory retry decisions and coordinator diagnostics."""

import logging
from datetime import datetime
from uuid import UUID

from remote_exec.formats import Result

from .hosts import HostLease, HostObservation, HostTracker
from .records import CompletingAction, InFlightAction, MemoryAttempt

__all__ = ["RESUME_PHASES", "MemoryLog", "memory_attempt", "withhold_cap"]

logger = logging.getLogger("uvicorn.memory")

RESUME_PHASES = ("resdepsn", "resctxn", "resfpn", "resboundary", "resstepn")


def memory_attempt(result: Result, attempt: int, max_attempts: int) -> MemoryAttempt:
    timings = result.timings or {}
    return MemoryAttempt(
        max_attempts,
        result.memory_cause,
        result.max_heap_mb,
        attempt,
        tuple(timings.get(name, 0) for name in RESUME_PHASES),
        timings.get("pubckptn", 0),
    )


def withhold_cap(previous: MemoryAttempt | None, current: MemoryAttempt) -> int | None:
    if (
        previous is not None
        and previous.attempt == current.attempt - 1
        and previous.cause == current.cause == "poly-out-of-store"
        and current.max_heap_mb is not None
        and previous.max_heap_mb == current.max_heap_mb
        and previous.resumed == current.resumed
        and current.published == 0
    ):
        return current.max_heap_mb
    return None


class MemoryLog:
    def __init__(self, hosts: HostTracker) -> None:
        self._hosts = hosts
        self._withheld = 0

    @staticmethod
    def retry_outcome(batch_id: UUID, action: InFlightAction, status: str, failure: str | None) -> None:
        previous = action.previous_memory
        if previous is not None and previous.attempt == action.attempts - 1:
            logger.info(
                "memory retry outcome batch=%s theory=%s attempt=%d after=%d status=%s failure=%s",
                batch_id,
                action.theory,
                action.attempts,
                previous.attempt,
                status,
                failure or "-",
            )

    def attempt(
        self,
        batch_id: UUID,
        action: CompletingAction,
        current: MemoryAttempt,
        leased: HostLease | None,
        token: UUID,
        now: datetime,
        *,
        retried: bool,
        matched: bool,
    ) -> None:
        host_id, worker, tiers = ("-", "-", []) if leased is None else (leased.host, leased.worker, leased.tiers)
        memory = _format_host_memory(self._hosts.reports.get(host_id), now)
        others = sum(1 for other, lease in self._hosts.leases.items() if lease.host == host_id and other != token)
        resumed = ",".join(map(str, current.resumed))
        logger.info(
            "memory attempt batch=%s theory=%s input_key=%s attempt=%d/%d retry=%s tier=%s worker_tiers=%s cause=%s "
            "max_heap_mb=%s host=%s worker=%s host_age_s=%s mem_available_mb=%s mem_total_mb=%s "
            "leases=%s reserved_mb=%s memory_short=%s other_leases=%d resumed=%s published=%d",
            batch_id,
            action.theory,
            action.input_key,
            current.attempt,
            current.max_attempts,
            int(retried),
            action.tier,
            ",".join(tiers) or "-",
            current.cause or "-",
            "-" if current.max_heap_mb is None else current.max_heap_mb,
            host_id[:8],
            worker,
            *memory,
            others,
            resumed,
            current.published,
        )
        if matched:
            self._withheld += 1
            logger.info(
                "memory %s batch=%s theory=%s attempt=%d max_heap_mb=%s resumed=%s withheld=%d",
                "shadow would-withhold" if retried else "retry withheld",
                batch_id,
                action.theory,
                current.attempt + 1,
                current.max_heap_mb,
                resumed,
                self._withheld,
            )


def _format_host_memory(observation: HostObservation | None, now: datetime) -> tuple[str | int, ...]:
    if observation is None:
        return ("-", "-", "-", "-", "-", "-")
    host = observation.report

    def mb(amount: int | None) -> str:
        return "-" if amount is None else str(amount // (1 << 20))

    return (
        round((now - observation.at).total_seconds()),
        mb(host.mem_available),
        mb(host.mem_total),
        "-" if host.leases is None else host.leases,
        mb(host.reserved),
        int(bool(host.memory_short)),
    )
