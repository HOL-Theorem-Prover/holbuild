import contextlib
import json
import sys
from dataclasses import asdict, dataclass

from remote_exec.formats import parse_result

from .client import Claim
from .directory_watch import IN_CREATE, IN_MOVE_SELF, DirectoryWatch
from .preparation_trace import now_us
from .telemetry import HOL_SAMPLE_SECONDS, HostMemory, lease_session

__all__ = ["AdmissionShadow", "AdmissionWait"]

_RELEASE_SECONDS = 120.0


@dataclass(slots=True)
class AdmissionShadow:
    """One row per launch. Join claim and reservation events by attempt, including leases missed by polling."""

    attempt: str
    batch: str | None
    spawn_us: int | None = None
    short_at_spawn: bool | None = None
    first_short_us: int | None = None
    first_unknown_us: int | None = None
    short_seconds: float = 0.0
    would_release_us: int | None = None
    expiry_us: int | None = None
    end_us: int | None = None
    end: str | None = None
    report_us: int | None = None
    ack_us: int | None = None
    applied: bool | None = None
    lost: bool = False
    status: str | None = None
    failure: str | None = None
    rebuilt: int | None = None
    holstart_ms: int | None = None
    holadmit_ms: int | None = None
    peak_anon_mb: int | None = None
    peak_rss_mb: int | None = None

    def missing_sample(self) -> None:
        if self.first_unknown_us is None:
            self.first_unknown_us = now_us()
        self.short_seconds = 0.0

    def acknowledged(self, applied: bool) -> None:
        self.applied = applied
        self.ack_us = now_us()

    def reported(self, payload: str) -> None:
        with contextlib.suppress(ValueError):
            result = parse_result(payload)
            self.status = result.status
            self.failure = result.failure
            self.peak_rss_mb = result.peak_rss_mb
            timings = result.timings or {}
            self.peak_anon_mb = timings.get("peak-anon-mb")
            self.rebuilt = timings.get("rebuilt")
            self.holstart_ms = timings.get("holstart")
            self.holadmit_ms = timings.get("holadmit")

    def emit(self) -> None:
        line = json.dumps(asdict(self), separators=(",", ":"))
        with contextlib.suppress(OSError):
            sys.stderr.write(f"holbuild-admission-shadow-v1 {line}\n")


class AdmissionWait:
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
        self.shadow = AdmissionShadow(claim.attempt_token, claim.batch_id)

    def before_spawn(self) -> None:
        with contextlib.suppress(AttributeError, OSError, ValueError):
            self.watch = DirectoryWatch(self.directory, IN_CREATE | IN_MOVE_SELF)
            memory = HostMemory.read(self.directory, wait=False)
            self.short_at_spawn = memory.shortfall(self.charge) is not None
            if self.short_at_spawn or None not in (memory.total, memory.budget, memory.available):
                self.shadow.short_at_spawn = self.short_at_spawn
        self.shadow.spawn_us = now_us()
        if self.short_at_spawn:
            self.shadow.first_short_us = self.shadow.spawn_us

    def spawned(self, now: float) -> None:
        self.spawned_at = now
        if self.watch is None:
            self.close("watch_unavailable")
        if self.short_at_spawn:
            self.short_sample_at = now

    def close(self, reason: str = "finished") -> None:
        if self.shadow.end_us is None:
            self.shadow.end_us = now_us()
            self.shadow.end = reason
        if self.watch is not None:
            self.watch.close()
            self.watch = None

    def _sample_memory(self, now: float) -> str | None:
        try:
            memory = HostMemory.read(self.directory, wait=False)
            shortfall = memory.shortfall(self.charge)
        except BlockingIOError:
            self.short_sample_at = None
            return None
        except (OSError, ValueError):
            shortfall = None
            self.shadow.missing_sample()
        else:
            if shortfall is None and None in (memory.total, memory.budget, memory.available):
                self.shadow.missing_sample()
        if shortfall is None:
            self.short_seconds = 0.0
        else:
            if self.shadow.first_short_us is None:
                self.shadow.first_short_us = now_us()
            if self.short_sample_at is not None:
                elapsed = min(now - self.short_sample_at, HOL_SAMPLE_SECONDS)
                self.short_seconds += elapsed
                self.shadow.short_seconds += elapsed
        self.short_sample_at = None if shortfall is None else now
        return shortfall

    def _unadmitted(self, watch: DirectoryWatch, pid: int) -> bool:
        prefix = f"LEASE-{pid:X}-"
        try:
            if not any(
                name.upper().startswith(prefix) or lease_session(name) == pid
                for name in watch.names()
                if name.startswith("lease-")
            ):
                return True
        except OSError:
            self.close("watch_lost")
            return False
        self.close("lease")
        return False

    def observe(self, pid: int, now: float, *, hol: bool) -> str | None:
        watch = self.watch
        if watch is None:
            return None
        if hol:
            self.close("hol")
            return None
        shortfall = self._sample_memory(now)
        # Admission can finish during the memory sample, even if the lease file is already gone.
        if not self._unadmitted(watch, pid) or shortfall is None:
            return None
        if self.shadow.would_release_us is None and self.shadow.short_seconds >= _RELEASE_SECONDS:
            self.shadow.would_release_us = now_us()
        if self.short_seconds < _RELEASE_SECONDS:
            return None
        self.shadow.expiry_us = now_us()
        self.shadow.end_us = self.shadow.expiry_us
        self.shadow.end = "expired"
        short_at_spawn = "unknown" if self.short_at_spawn is None else str(self.short_at_spawn).lower()
        with contextlib.suppress(OSError):
            print(
                f"admission-wait-expired {self.identity} exec_pid={pid} seconds_since_spawn={now - self.spawned_at:.3f} "
                f"short_at_spawn={short_at_spawn} shortfall={shortfall!r}",
                file=sys.stderr,
                flush=True,
            )
        return f"local HOL admission waited {_RELEASE_SECONDS:g} s for memory: {shortfall}"
