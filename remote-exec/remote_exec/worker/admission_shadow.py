import contextlib
import sys
import time

from remote_exec.formats import parse_result

from .client import Claim
from .directory_watch import IN_CREATE, IN_MOVE_SELF, DirectoryWatch
from .telemetry import HOL_SAMPLE_SECONDS, HostMemory, lease_session

__all__ = ["AdmissionShadow"]

_WOULD_RELEASE_SECONDS = 60.0


def _timing_text(ms: int | None) -> str:
    if ms is not None:
        with contextlib.suppress(ValueError):
            return str(ms)
    return "missing"


class AdmissionShadow:
    def __init__(self, directory: str, charge: int, claim: Claim, worker: str) -> None:
        self.directory = directory
        self.charge = charge
        self.identity = (
            f"batch={claim.batch_id or 'missing'} theory={claim.theory!r} spec={claim.spec_sha256} worker={worker!r}"
        )
        self.watch: DirectoryWatch | None = None
        self.short_at_spawn: bool | None = None
        self.short_sample_at: float | None = None
        self.short_seconds = 0.0
        self.spawned_at = 0.0
        self.event_ms: int | None = None
        self.seconds_to_first_lease: float | None = None

    def before_spawn(self) -> None:
        with contextlib.suppress(AttributeError, OSError, ValueError):
            self.watch = DirectoryWatch(self.directory, IN_CREATE | IN_MOVE_SELF)
            self.short_at_spawn = self._memory_short()

    def spawned(self, now: float) -> None:
        self.spawned_at = now
        if self.short_at_spawn:
            self.short_sample_at = now

    def close(self) -> None:
        if self.watch is not None:
            self.watch.close()
            self.watch = None

    def _memory_short(self) -> bool:
        return HostMemory.read(self.directory, wait=False).shortfall(self.charge) is not None

    def _sample_memory(self, now: float) -> None:
        try:
            short = self._memory_short()
        except BlockingIOError:
            self.short_sample_at = None
            return
        except (OSError, ValueError):
            short = False
        if not short:
            self.short_seconds = 0.0
        elif self.short_sample_at is not None:
            self.short_seconds += min(now - self.short_sample_at, HOL_SAMPLE_SECONDS)
        self.short_sample_at = now if short else None

    def _observe_lease(self, pid: int, now: float, *, hol: bool) -> bool:
        watch = self.watch
        if watch is None:
            return False
        try:
            prefix = f"LEASE-{pid:X}-"
            admitted = hol or any(
                name.upper().startswith(prefix) or lease_session(name) == pid
                for name in watch.names()
                if name.startswith("lease-")
            )
        except OSError:
            self.close()
            return False
        if admitted:
            self.seconds_to_first_lease = now - self.spawned_at
            self.close()
        return not admitted

    def observe(self, pid: int, now: float, *, hol: bool) -> None:
        if self.watch is None:
            return
        if hol or self.event_ms is not None:
            self._observe_lease(pid, now, hol=hol)
            return
        self._sample_memory(now)
        observed_ms = time.time_ns() // 1_000_000
        if not self._observe_lease(pid, now, hol=False) or self.short_seconds < _WOULD_RELEASE_SECONDS:
            return
        short_at_spawn = "unknown" if self.short_at_spawn is None else str(self.short_at_spawn).lower()
        with contextlib.suppress(OSError):
            print(
                f"would-release {self.identity} exec_pid={pid} seconds_since_spawn={now - self.spawned_at:.3f} "
                f"short_at_spawn={short_at_spawn}",
                file=sys.stderr,
                flush=True,
            )
        self.event_ms = observed_ms

    def stop_observing(self, pid: int, now: float) -> None:
        if self.event_ms is not None:
            self._observe_lease(pid, now, hol=False)
        self.close()

    def finish(self, pid: int, record: str | None) -> None:
        if self.event_ms is None:
            return
        timings: dict[str, int] = {}
        if record is not None:
            with contextlib.suppress(ValueError):
                timings = parse_result(record).timings or {}
        holadmit_ms = _timing_text(timings.get("holadmit"))
        holend = timings.get("holend")
        started_before = "unknown"
        if holadmit_ms != "missing" and holend is not None:
            started_before = "true" if holend < self.event_ms else "false"
        base_timings = " ".join(
            f"{phase}_ms={_timing_text(timings.get(phase))}" for phase in ("baseload", "baselock", "baseadmit")
        )
        lease_seconds = self.seconds_to_first_lease
        first_lease = "missing" if lease_seconds is None else f"{lease_seconds:.3f}"
        with contextlib.suppress(OSError):
            print(
                f"would-release-end {self.identity} exec_pid={pid} holadmit_ms={holadmit_ms} {base_timings} "
                f"seconds_to_first_lease={first_lease} lease_seen_before_would_release=false "
                f"hol_started_before_would_release={started_before}",
                file=sys.stderr,
                flush=True,
            )
