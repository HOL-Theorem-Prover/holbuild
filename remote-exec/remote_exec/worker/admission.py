import contextlib
import sys

from .client import Claim
from .directory_watch import IN_CREATE, IN_MOVE_SELF, DirectoryWatch
from .telemetry import HOL_SAMPLE_SECONDS, HostMemory, lease_session

__all__ = ["AdmissionWait"]

_RELEASE_SECONDS = 120.0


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

    def before_spawn(self) -> None:
        with contextlib.suppress(AttributeError, OSError, ValueError):
            self.watch = DirectoryWatch(self.directory, IN_CREATE | IN_MOVE_SELF)
            self.short_at_spawn = self._shortfall() is not None

    def spawned(self, now: float) -> None:
        self.spawned_at = now
        if self.short_at_spawn:
            self.short_sample_at = now

    def close(self) -> None:
        if self.watch is not None:
            self.watch.close()
            self.watch = None

    def _shortfall(self) -> str | None:
        return HostMemory.read(self.directory, wait=False).shortfall(self.charge)

    def _sample_memory(self, now: float) -> str | None:
        try:
            shortfall = self._shortfall()
        except BlockingIOError:
            self.short_sample_at = None
            return None
        except (OSError, ValueError):
            shortfall = None
        if shortfall is None:
            self.short_seconds = 0.0
        elif self.short_sample_at is not None:
            self.short_seconds += min(now - self.short_sample_at, HOL_SAMPLE_SECONDS)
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
            pass
        self.close()
        return False

    def observe(self, pid: int, now: float, *, hol: bool) -> str | None:
        watch = self.watch
        if watch is None:
            return None
        if hol:
            self.close()
            return None
        shortfall = self._sample_memory(now)
        # Admission can finish during the memory sample, even if the lease file is already gone.
        if not self._unadmitted(watch, pid) or shortfall is None or self.short_seconds < _RELEASE_SECONDS:
            return None
        short_at_spawn = "unknown" if self.short_at_spawn is None else str(self.short_at_spawn).lower()
        with contextlib.suppress(OSError):
            print(
                f"admission-wait-expired {self.identity} exec_pid={pid} seconds_since_spawn={now - self.spawned_at:.3f} "
                f"short_at_spawn={short_at_spawn} shortfall={shortfall!r}",
                file=sys.stderr,
                flush=True,
            )
        return f"local HOL admission waited {_RELEASE_SECONDS:g} s for memory: {shortfall}"
