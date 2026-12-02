import contextlib
import fcntl
import os
import re
import sys
import tempfile
import threading
import time
from collections.abc import Iterator
from dataclasses import dataclass

from remote_exec.formats import PHASE_FIELDS

# The charge and startup window mirror sml/machine_memory.sml.
DEFAULT_CHARGE_MIB = 3072
STARTUP_SECONDS = 30
BOOT_ID = "/proc/sys/kernel/random/boot_id"
PROC_STAT = "/proc/stat"
CPU_SAMPLE_SECONDS = 1.0
MIB = 2**20
GIB = 1024 * MIB


def reserve(total: int) -> int:
    return max(GIB, min(total // 4, 30 * GIB))


@dataclass(frozen=True)
class HostMemory:
    total: int | None
    available: int | None
    budget: int | None
    reserved: int
    starting: int
    leases: int

    @classmethod
    def read(cls, directory: str | None, *, wait: bool = True) -> "HostMemory":
        meminfo: dict[str, int] = {}
        with open(os.environ.get("HOLBUILD_TEST_MEMINFO", "/proc/meminfo")) as file:
            for line in file:
                match = re.fullmatch(r"(\w+):\s+(\d+) kB", line.strip())
                if match:
                    meminfo[match[1]] = int(match[2]) * 1024
        total = meminfo.get("MemTotal")
        budget = None if total is None else total - reserve(total)
        reserved = starting = leases = 0
        if directory is None:
            return cls(total, meminfo.get("MemAvailable"), budget, reserved, starting, leases)
        # Match holbuild's lock order or a probe can take a newly created lease before its owner.
        with contextlib.suppress(FileNotFoundError), open(os.path.join(directory, "lock")) as lock:
            fcntl.flock(lock, fcntl.LOCK_EX if wait else fcntl.LOCK_EX | fcntl.LOCK_NB)
            with contextlib.suppress(FileNotFoundError), open(os.path.join(directory, "budget")) as file:
                budget = int(file.read())
            for name in os.listdir(directory):
                if not name.startswith("lease-"):
                    continue
                with contextlib.suppress(FileNotFoundError), open(os.path.join(directory, name)) as lease:
                    try:
                        fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        continue  # nobody holds it: its child is gone
                    except BlockingIOError:
                        pass
                    charge = int(lease.read())
                    reserved += charge
                    leases += 1
                    if time.time() - os.fstat(lease.fileno()).st_mtime < STARTUP_SECONDS:
                        starting += charge
        return cls(total, meminfo.get("MemAvailable"), budget, reserved, starting, leases)

    def shortfall(self, charge: int) -> str | None:
        # With no held lease or budget, exec-action's own admission decides.
        if self.reserved == 0 or self.budget is None:
            return None
        if self.reserved + charge > self.budget:
            return f"{self.reserved // MIB} of {self.budget // MIB} MiB reserved"
        if self.total is None or self.available is None:
            return None
        margin = min(reserve(self.total), max(GIB, self.total - self.budget))
        if self.available - self.starting < charge + margin:
            return (
                f"MemAvailable {self.available // MIB} MiB, less {self.starting // MIB} MiB for children "
                f"starting, is below {charge // MIB} MiB plus {margin // MIB} MiB kept free"
            )
        return None


def child_charge(max_heap: int | None) -> int:
    return min(max_heap or DEFAULT_CHARGE_MIB, DEFAULT_CHARGE_MIB) * MIB


def free_bytes(path: str) -> int:
    path = os.path.abspath(path)
    while not os.path.exists(path):
        path = os.path.dirname(path)
    info = os.statvfs(path)
    return info.f_bavail * info.f_frsize


def disk_paths() -> list[str]:
    # Python's tempfile may fall back even though exec-action still uses TMPDIR.
    paths = (tempfile.gettempdir(), os.environ.get("TMPDIR", "/tmp"), os.environ.get("HOLBUILD_CACHE"))
    return list(dict.fromkeys(path for path in paths if path))


def least_free_bytes() -> int:
    return min(map(free_bytes, disk_paths()))


def cpu_times(stat_line: str) -> tuple[int, int]:
    name, *fields = stat_line.split()
    if name != "cpu" or len(fields) < 8:
        raise ValueError(f"expected the cpu line of /proc/stat, got {stat_line!r}")
    # Iowait uses capacity and guest times are already included in user/nice.
    times = [int(f) for f in fields[:8]]
    return times[3], sum(times)


@dataclass(frozen=True)
class HostReport:
    """The host payload of a claim or heartbeat. Memory and disk fields are bytes."""

    id: str
    cpu_idle_pct: float | None
    mem_total: int | None
    mem_available: int | None
    budget: int | None
    reserved: int
    leases: int
    memory_short: bool
    rank: int
    disk_free: int


class HostTelemetry:
    def __init__(self, cooperate_dir: str | None, charge: int, rank: int = 0) -> None:
        with open(BOOT_ID) as file:
            self.id = file.read().strip()
        self.rank = rank
        self.cooperate_dir = cooperate_dir
        self.charge = charge
        self.lock = threading.Lock()
        self.cpu: tuple[float, int, int] | None = None  # when, idle and total of the CPU sample measured from

    def report(self) -> HostReport | None:
        # A heartbeat must renew its lease even while a child holds the admission lock.
        try:
            memory = HostMemory.read(self.cooperate_dir, wait=False)
            with open(PROC_STAT) as file:
                idle, total = cpu_times(file.readline())
            disk_free = least_free_bytes()
        except (OSError, ValueError) as error:
            if not isinstance(error, BlockingIOError):
                print(f"reading the host for the coordinator failed: {error}", file=sys.stderr)
            return None
        now = time.monotonic()
        with self.lock:
            idle_pct = None
            if self.cpu is None or now - self.cpu[0] >= CPU_SAMPLE_SECONDS:
                # Linux iowait can go backwards, yielding a share outside 0–100%.
                if self.cpu is not None and total > self.cpu[2] and 0 <= idle - self.cpu[1] <= total - self.cpu[2]:
                    idle_pct = round(100 * (idle - self.cpu[1]) / (total - self.cpu[2]), 1)
                self.cpu = (now, idle, total)
        return HostReport(
            self.id,
            idle_pct,
            memory.total,
            memory.available,
            memory.budget,
            memory.reserved,
            memory.leases,
            memory.shortfall(self.charge) is not None,
            self.rank,
            disk_free,
        )


class Phases:
    NAMES = PHASE_FIELDS

    def __init__(self) -> None:
        self.seconds = dict.fromkeys(self.NAMES, 0.0)

    def add(self, name: str, seconds: float) -> None:
        self.seconds[name] += seconds

    @contextlib.contextmanager
    def timed(self, name: str) -> Iterator[None]:
        started = time.monotonic()
        try:
            yield
        finally:
            self.add(name, time.monotonic() - started)

    def take(self) -> dict[str, float]:
        taken = {name: round(seconds, 3) for name, seconds in self.seconds.items()}
        self.seconds = dict.fromkeys(self.NAMES, 0.0)
        return taken

    def put_back(self, taken: dict[str, float]) -> None:
        for name, seconds in taken.items():
            self.add(name, seconds)


class ExecSpans:
    def __init__(self) -> None:
        self.before_hol = self.hol = self.after_hol = 0.0

    def step(self, seconds: float, *, hol: bool) -> None:
        # A gap between two HOL children counts as HOL.
        if hol:
            self.hol += self.after_hol + seconds
            self.after_hol = 0.0
        elif self.hol:
            self.after_hol += seconds
        else:
            self.before_hol += seconds
