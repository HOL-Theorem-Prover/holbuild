import contextlib
import fcntl
import os
import re
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
from collections.abc import Callable, Iterator
from dataclasses import dataclass, replace
from pathlib import Path
from typing import IO, Any

from remote_exec.formats import PHASE_FIELDS, sanitize_detail
from remote_exec.memory_shadow import DEFAULT_CHARGE_MIB, STARTUP_SECONDS, start_memory_decision

from . import lifecycle

BOOT_ID = "/proc/sys/kernel/random/boot_id"
PROC_STAT = "/proc/stat"
CPU_SAMPLE_SECONDS = 1.0
HOL_SAMPLE_SECONDS = 1.0
MIB = 2**20
GIB = 1024 * MIB
PREPARATION_LEASE_PREFIX = "lease-preparation-"
FIRST_PREPARATION_RELEASE = (0, 15, 90)
PREPARATION_POLL_SECONDS = 0.005
PREPARATION_RECHECK_SECONDS = 0.1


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
    preparation: "_HeldCharge | None" = None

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
        memory = cls(total, meminfo.get("MemAvailable"), budget, 0, 0, 0)
        if directory is not None:
            # Match holbuild's lock order before checking whether a lease is held.
            with contextlib.suppress(FileNotFoundError), open(os.path.join(directory, "lock")) as lock:
                fcntl.flock(lock, fcntl.LOCK_EX if wait else fcntl.LOCK_EX | fcntl.LOCK_NB)
                return memory.with_leases(Path(directory))
        return memory

    def with_leases(self, directory: Path) -> "HostMemory":
        budget = self.budget
        with contextlib.suppress(FileNotFoundError):
            budget = int((directory / "budget").read_text())
        charges = list(_held_charges(directory.glob("lease-*")))
        return replace(
            self, budget=budget, reserved=sum(charge.bytes for charge in charges),
            starting=_starting_bytes(charges),
            leases=len(charges),
            preparation=next((charge for charge in charges if charge.path.name.startswith(PREPARATION_LEASE_PREFIX)), None),
        )

    def spare_for_preparation(self) -> int | None:
        """Bytes available under the ordinary admission rule with a preparation lease held."""
        if self.budget is None or self.available is None or self.total is None:
            return None
        margin = min(reserve(self.total), max(GIB, self.total - self.budget))
        return min(self.budget - self.reserved, self.available - self.starting - margin)

    def foreground(self, shared_charge: int | None = None) -> "HostMemory":
        lease = self.preparation
        charge = shared_charge if lease is None else lease.bytes
        if charge is None:
            return self
        available = None if self.available is None else self.available + charge
        if available is not None and self.total is not None:
            available = min(available, self.total)
        return replace(
            self,
            available=available,
            reserved=self.reserved - (0 if lease is None else lease.bytes),
            starting=self.starting - (lease.bytes if lease is not None and lease.age < STARTUP_SECONDS else 0),
        )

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


@dataclass(frozen=True)
class _HeldCharge:
    path: Path
    bytes: int
    age: float


def lease_session(name: str) -> int | None:
    with contextlib.suppress(ProcessLookupError, ValueError, OverflowError):
        return os.getsid(int(name.split("-")[1], 16))
    return None


def _locked_files(paths: Iterator[Path], *, shared: bool = False) -> Iterator[tuple[Path, IO[str]]]:
    mode = fcntl.LOCK_SH if shared else fcntl.LOCK_EX
    for path in paths:
        with contextlib.suppress(FileNotFoundError), path.open() as file:
            try:
                fcntl.flock(file, mode | fcntl.LOCK_NB)
            except BlockingIOError:
                yield path, file


def _held_charges(paths: Iterator[Path]) -> Iterator[_HeldCharge]:
    for path, file in _locked_files(paths):
        yield _HeldCharge(path, int(file.read()), time.time() - os.fstat(file.fileno()).st_mtime)


def _starting_bytes(charges: list[_HeldCharge]) -> int:
    return sum(charge.bytes for charge in charges if charge.age < STARTUP_SECONDS)


@contextlib.contextmanager
def _directory_lock(directory: Path, *, existing: bool = False, wait: bool = True) -> Iterator[None]:
    with (directory / "lock").open("r" if existing else "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX if wait else fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield


def _session_has_lease(directory: Path, session: int) -> bool:
    # The caller holds DIR/lock so the probe cannot take a lease being created.
    paths = (path for path in directory.glob("lease-*") if lease_session(path.name) == session)
    return any(True for _ in _locked_files(paths))


def preparation_directory(cache: Path) -> Path:
    return cache / "action-locks" / "edit-preparation"


def preparation_running_lock(directory: Path) -> Path:
    return directory.parent / "edit-preparation-running.lock"

def running_preparation_charge(directory: Path) -> int | None:
    with contextlib.suppress(FileNotFoundError, BlockingIOError), _directory_lock(directory, existing=True, wait=False):
        if lease := next(_held_charges(directory.glob(f"{PREPARATION_LEASE_PREFIX}*")), None):
            return lease.bytes
    return None


def _shared_preparation_charge() -> int | None:
    cache = os.environ.get("HOLBUILD_CACHE")
    if cache is None:
        return None
    lock = preparation_running_lock(preparation_directory(Path(cache)))
    for _, file in _locked_files(iter((lock,)), shared=True):
        if (text := file.read().strip()).isdecimal():
            return int(text)
    return None


class ForegroundMemoryWait:
    """Keep a waiting foreground slot visible until its memory check passes."""

    def __init__(self, directory: str | Path) -> None:
        self.directory = Path(directory)
        self._file: IO[str] | None = None
        self._path: Path | None = None
        self._recheck_until = 0.0

    def __enter__(self) -> "ForegroundMemoryWait":
        return self

    def __exit__(self, *exc: object) -> None:
        self.close()

    def close(self) -> None:
        self._recheck_until = 0.0
        if self._file is not None and self._path is not None:
            self._path.unlink(missing_ok=True)
            self._file.close()
            self._file = None
            self._path = None

    def register(self) -> None:
        if self._file is not None:
            return
        fd, name = tempfile.mkstemp(prefix=".preparation-wait-", dir=self.directory)
        self._path = Path(name)
        self._file = os.fdopen(fd, "w")
        os.fchmod(fd, 0o644)
        fcntl.flock(self._file, fcntl.LOCK_EX)
        self._file.write("1\n")
        self._file.flush()
        visible = self._path.with_name(self._path.name.removeprefix("."))
        self._path.replace(visible)
        self._path = visible

    def request_yield(self, charge: int, *, observed: bool = False) -> bool:
        directory = self.directory
        try:
            with _directory_lock(directory, existing=True):
                memory = HostMemory.read(None).with_leases(directory)
                if memory.shortfall(charge) is None:
                    return True
                return self.recheck_after_yield(observed or memory.preparation is not None)
        except FileNotFoundError:
            return self.recheck_after_yield(observed)

    def recheck_after_yield(self, preparing: bool) -> bool:
        if preparing:
            self.register()
            self._recheck_until = time.monotonic() + PREPARATION_RECHECK_SECONDS
            return True
        return time.monotonic() < self._recheck_until


def preparation_waiting(directory: Path) -> bool:
    return any(True for _ in _locked_files(directory.glob("preparation-wait-*")))


def check_preparation_env(env: dict[str, str]) -> None:
    if cache := env.get("HOLBUILD_CACHE"):
        directory = preparation_directory(Path(cache))
        waiters = directory / "waiters"
        waiters.mkdir(parents=True, exist_ok=True)
        env["HOLBUILD_REMOTE_PREPARATION_WAITER_DIR"] = str(waiters.resolve())
        env["HOLBUILD_REMOTE_PREPARATION_RUNNING_LOCK"] = str(preparation_running_lock(directory).resolve())


class SharedPreparationWait:
    """Signal across the ordinary and repeat-check cooperation directories."""

    def __init__(self) -> None:
        cache = os.environ.get("HOLBUILD_CACHE")
        self.directory = None if cache is None else preparation_directory(Path(cache))
        self.waiter = None if self.directory is None else ForegroundMemoryWait(self.directory / "waiters")

    def __enter__(self) -> "SharedPreparationWait":
        return self

    def __exit__(self, *exc: object) -> None:
        self.close()

    def close(self) -> None:
        if self.waiter is not None:
            self.waiter.close()

    def running(self) -> bool:
        return self.directory is not None and any(
            True for _ in _locked_files(iter((preparation_running_lock(self.directory),)), shared=True)
        )

    def request_yield(self, *, observed: bool = False) -> bool:
        if self.waiter is None:
            return False
        preparing = observed or self.running()
        if preparing:
            self.waiter.directory.mkdir(parents=True, exist_ok=True)
        return self.waiter.recheck_after_yield(preparing)


class _LegacyAdmission:
    def __init__(self, directory: str, charge: int, *, checks_only: bool) -> None:
        self.directory = Path(directory)
        self.charge = charge
        self.check = CheckMemory(directory) if checks_only else None
        self.foreground = SharedPreparationWait()
        self.local = ForegroundMemoryWait(self.directory)
        self.stopped = threading.Event()
        self.watcher: threading.Thread | None = None

    def __enter__(self) -> "_LegacyAdmission":
        return self

    def __exit__(self, *exc: object) -> None:
        self.stopped.set()
        if self.watcher is not None:
            self.watcher.join()
        self._close_waiters()

    def _close_waiters(self) -> None:
        self.foreground.close()
        self.local.close()

    def request_yield(self, *, session: int | None = None) -> bool:
        preparing = self.foreground.running()
        shortage = self.check.shortfall(excluding=session) if self.check is not None else HostMemory.read(
            str(self.directory)
        ).shortfall(self.charge)
        return shortage is not None and (
            self.foreground.request_yield(observed=preparing)
            or (self.check is None and self.local.request_yield(self.charge))
        )

    def spawned(self, process: subprocess.Popen[Any]) -> None:
        self.watcher = threading.Thread(target=self._watch, args=(process,), daemon=True)
        self.watcher.start()

    def _watch(self, process: subprocess.Popen[Any]) -> None:
        try:
            while not self.stopped.is_set() and process.poll() is None:
                leased = False
                with contextlib.suppress(FileNotFoundError), _directory_lock(self.directory, existing=True):
                    leased = _session_has_lease(self.directory, process.pid)
                if leased:
                    self._close_waiters()
                    yielding = False
                else:
                    yielding = self.request_yield(session=process.pid)
                delay = PREPARATION_POLL_SECONDS if yielding or self.foreground.running() else 0.05
                self.stopped.wait(delay)
        except (OSError, ValueError) as error:
            print(f"could not watch older holbuild admission: {error}", file=sys.stderr)
        finally:
            self._close_waiters()


@contextlib.contextmanager
def legacy_preparation_wait(
    version: str, cooperate_dir: str | None, charge: int, drain: lifecycle.Drain, *, checks_only: bool = False,
) -> Iterator[Callable[[subprocess.Popen[Any]], None]]:
    if cooperate_dir is None or tuple(map(int, version.split("."))) >= FIRST_PREPARATION_RELEASE:
        yield lambda _: None
        return
    with _LegacyAdmission(cooperate_dir, charge, checks_only=checks_only) as admission:
        while admission.request_yield():
            if drain.stop.wait(PREPARATION_POLL_SECONDS):
                raise lifecycle.DrainStopped()
        yield admission.spawned


class CheckMemory:
    def __init__(self, directory: str) -> None:
        self.directory = Path(directory)
        self.directory.mkdir(parents=True, exist_ok=True)

    def initialize_budget(self, margin_gib: int) -> None:
        total = HostMemory.read(None).total
        if total is None or (budget := total - margin_gib * GIB) <= 0:
            raise ValueError("MemTotal must exceed the cooperate margin")
        path = self.directory / "budget"
        content = f"{budget}\n"
        with _directory_lock(self.directory):
            with contextlib.suppress(FileNotFoundError):
                if path.read_text() == content:
                    return
            descriptor, name = tempfile.mkstemp(prefix=".budget-", dir=self.directory)
            try:
                with os.fdopen(descriptor, "w") as file:
                    file.write(content)
                os.replace(name, path)
            finally:
                Path(name).unlink(missing_ok=True)

    def _shortfall(self, memory: HostMemory, excluding: int | None = None) -> str | None:
        leases = list(_held_charges(self.directory.glob("lease-*")))
        sessions = {lease_session(lease.path.name) for lease in leases}
        if excluding is not None and excluding in sessions:
            return None
        starting = _starting_bytes(leases)
        for path, file in _locked_files(self.directory.glob("pending-start-*")):
            session = int(file.read())
            if session in sessions:
                path.unlink()
            elif session != excluding:
                starting += DEFAULT_CHARGE_MIB * MIB
        decision = start_memory_decision(memory.available, starting)
        return None if decision == "pass" else decision

    def shortfall(self, *, excluding: int | None = None) -> str | None:
        with _directory_lock(self.directory):
            return self._shortfall(HostMemory.read(None), excluding)

    @contextlib.contextmanager
    def reserve(self) -> Iterator["PendingStart"]:
        with SharedPreparationWait() as foreground:
            while True:
                with _directory_lock(self.directory):
                    preparing = foreground.running()
                    memory = HostMemory.read(None)
                    start = PendingStart(memory.available, self._shortfall(memory))
                    if start.refusal is None or not foreground.request_yield(observed=preparing):
                        try:
                            if start.refusal is None:
                                descriptor, name = tempfile.mkstemp(prefix="pending-start-", dir=self.directory)
                                start.path = Path(name)
                                start.file = os.fdopen(descriptor, "w")
                                fcntl.flock(start.file, fcntl.LOCK_EX)
                                start.file.write("0")
                                start.file.flush()
                            yield start
                        except BaseException:
                            start.close()
                            raise
                        return
                time.sleep(PREPARATION_POLL_SECONDS)


@dataclass
class PendingStart:
    available: int | None
    refusal: str | None
    file: IO[str] | None = None
    path: Path | None = None

    def close(self) -> None:
        if self.file is not None and self.path is not None:
            self.path.unlink(missing_ok=True)
            self.file.close()
            self.file = None

    def try_release(self) -> bool:
        if self.file is not None and self.path is not None:
            try:
                with _directory_lock(self.path.parent, wait=False):
                    self.close()
            except OSError:
                return False
        return True

    def track(self, process: subprocess.Popen[bytes]) -> None:
        assert self.file is not None
        self.file.seek(0)
        self.file.write(str(process.pid))
        self.file.flush()
        threading.Thread(target=self._until_lease, args=(process,), daemon=True).start()

    def _until_lease(self, process: subprocess.Popen[bytes]) -> None:
        assert self.path is not None
        directory = self.path.parent
        try:
            while process.poll() is None:
                with _directory_lock(directory):
                    if not self.path.exists() or _session_has_lease(directory, process.pid):
                        self.close()
                        return
                try:
                    process.wait(timeout=0.05)
                except subprocess.TimeoutExpired:
                    continue
        finally:
            if self.file is not None:
                with _directory_lock(directory):
                    self.close()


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
    def __init__(self, cooperate_dir: str | None, charge: int, rank: int = 0, *, checks_only: bool = False) -> None:
        with open(BOOT_ID) as file:
            self.id = file.read().strip()
        self.rank = rank
        self.cooperate_dir = cooperate_dir
        self.charge = charge
        self.checks_only = checks_only
        self.lock = threading.Lock()
        self.cpu: tuple[float, int, int] | None = None  # when, idle and total of the CPU sample measured from

    def report(self, *, for_call: bool = False) -> HostReport | None:
        if self.checks_only and not for_call:
            return None
        # A heartbeat must renew its lease even while a child holds the admission lock.
        try:
            memory = HostMemory.read(self.cooperate_dir, wait=False)
            shared = _shared_preparation_charge() if self.checks_only else None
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
        foreground = memory.foreground(shared)
        return HostReport(
            self.id,
            idle_pct,
            memory.total,
            foreground.available,
            memory.budget,
            memory.reserved,
            memory.leases,
            foreground.shortfall(self.charge) is not None,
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


def child_tasks(pid: int) -> list[tuple[int, int]]:
    """``(thread, child)`` for each child of process ``pid`` and the thread that created it, none once it's gone."""
    children: list[tuple[int, int]] = []
    with contextlib.suppress(OSError):
        for task in os.listdir(f"/proc/{pid}/task"):
            with contextlib.suppress(OSError), open(f"/proc/{pid}/task/{task}/children") as file:
                children += [(int(task), int(child)) for child in file.read().split()]
    return children


def child_pids(pid: int) -> list[int]:
    return [child for _, child in child_tasks(pid)]


def process_anon_kib(pid: int) -> tuple[str, int] | None:
    """Return ``(comm, RssAnon KiB)`` for a process, or None if it exited."""
    comm = "unknown"
    with contextlib.suppress(OSError), open(f"/proc/{pid}/status", encoding="utf-8", errors="replace") as status:
        for line in status:
            if line.startswith("Name:"):
                comm = line.removeprefix("Name:").strip()
            elif line.startswith("RssAnon:"):
                return comm, int(line.split()[1])
    return None


def process_tree_pids(pid: int) -> set[int]:
    pending = [pid]
    seen: set[int] = set()
    while pending:
        current = pending.pop()
        if current in seen:
            continue
        seen.add(current)
        pending += child_pids(current)
    return seen


def process_pss_anon_kib(pid: int) -> int | None:
    """Return a process's ``Pss_Anon`` KiB, which splits pages it shares with others, or None if unreadable."""
    with contextlib.suppress(OSError), open(f"/proc/{pid}/smaps_rollup") as rollup:
        for line in rollup:
            if line.startswith("Pss_Anon:"):
                return int(line.split()[1])
    return None


def proc_stat_fields(path: str) -> list[bytes]:
    """The fields of a ``/proc/.../stat`` file from the state on; the command name before it may hold anything."""
    with open(path, "rb") as file:
        data = file.read()
    return data[data.rindex(b")") + 2:].split()


# Zombies can retain PF_FORKNOEXEC after giving up their memory.
PF_EXITING = 0x4
PF_FORKNOEXEC = 0x40


def forked_before_exec(pid: int) -> bool:
    with contextlib.suppress(OSError, ValueError, IndexError):
        return int(proc_stat_fields(f"/proc/{pid}/stat")[6]) & (PF_FORKNOEXEC | PF_EXITING) == PF_FORKNOEXEC
    return False


def waits_uninterruptibly(pid: int, thread: int) -> bool:
    with contextlib.suppress(OSError, IndexError):
        return proc_stat_fields(f"/proc/{pid}/task/{thread}/stat")[0] == b"D"
    return False


def process_tree_anon_kib(pids: set[int], cap_kib: int) -> tuple[int, tuple[str, int, int] | None]:
    # Recount only above the cap. Pss_Anon splits copy-on-write pages. A pre-exec child with a creator in
    # state D is treated as a vfork child sharing the creator's memory. A child that execs during the recount
    # can race the parent's sample, so omit it.
    total, largest = sum_anon_kib(pids, process_anon_kib)
    if total <= cap_kib:
        return total, largest
    creators = {child: (pid, thread) for pid in pids for thread, child in child_tasks(pid)}
    forked: set[int] = set()

    def unshared_anon_kib(pid: int) -> tuple[str, int] | None:
        # Flags, then the creator's state, then the memory: a child that execs in between is read with its own.
        if forked_before_exec(pid):
            if pid in creators and waits_uninterruptibly(*creators[pid]):
                return None
            forked.add(pid)
        if (sample := process_anon_kib(pid)) is None:
            return None
        comm, anon_kib = sample
        pss_kib = process_pss_anon_kib(pid)
        return comm, anon_kib if pss_kib is None else pss_kib

    samples = {pid: sample for pid in pids if (sample := unshared_anon_kib(pid)) is not None}
    for pid in forked:
        if not forked_before_exec(pid):
            samples.pop(pid, None)
    return sum_anon_kib(set(samples), samples.get)


def sum_anon_kib(
    pids: set[int], sample: Callable[[int], tuple[str, int] | None],
) -> tuple[int, tuple[str, int, int] | None]:
    total = 0
    largest: tuple[str, int, int] | None = None
    for pid in pids:
        if (result := sample(pid)) is None:
            continue
        comm, anon_kib = result
        total += anon_kib
        if largest is None or anon_kib > largest[2]:
            largest = (comm, pid, anon_kib)
    return total, largest


def open_active_action_log(cache: str, pids: set[int]) -> int | None:
    """Open the live child's log before killing it. A theory's current-log copy may be from an earlier action."""
    state = os.path.join(os.path.realpath(cache), "action", ".holbuild")
    for pid in pids:
        stdout = f"/proc/{pid}/fd/1"
        with contextlib.suppress(OSError):
            path = os.readlink(stdout)
            if path != f"{state}/run.log" and not (
                path.startswith(f"{state}/stage/") and path.endswith("/holbuild-build.log")
            ):
                continue
            # Reopen the actual output file even if the child has since renamed it. Reject a different FD target.
            before = os.stat(stdout)
            fd = os.open(stdout, os.O_WRONLY | os.O_APPEND | os.O_NONBLOCK)
            try:
                info = os.fstat(fd)
                if stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and os.path.samestat(before, info):
                    return fd
            except OSError:
                os.close(fd)
                raise
            os.close(fd)
    return None


def append_worker_memory_log(cache: str, line: bytes) -> None:
    """Keep worker diagnostics when an action has no open child log, such as during post-result work."""
    directory = os.path.join(cache, "action-memory")
    with contextlib.suppress(FileExistsError):
        os.mkdir(directory)
    dir_fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fd = os.open("build.log", os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK,
                     0o644, dir_fd=dir_fd)
        try:
            info = os.fstat(fd)
            if stat.S_ISREG(info.st_mode) and info.st_nlink == 1:
                os.write(fd, line)
        finally:
            os.close(fd)
    finally:
        os.close(dir_fd)


class ActionMemory:
    """Sample until exec-action exits, including during result reporting and after handoff to Reaper."""

    def __init__(self, process: subprocess.Popen[Any], cap_mb: int, theory: str) -> None:
        self.process = process
        self.cap_mb = cap_mb
        self.theory = theory
        self.detail: str | None = None
        self.peak_kib: int | None = None
        self.result_lock = threading.Lock()
        self.done = threading.Event()
        self.thread = threading.Thread(target=self._monitor, daemon=True)
        self.thread.start()

    def stop(self) -> None:
        self.done.set()
        self.thread.join()

    def _monitor(self) -> None:
        while not self.done.wait(HOL_SAMPLE_SECONDS) and self.process.returncode is None:
            with self.result_lock:
                pids = process_tree_pids(self.process.pid)
                anon_kib, largest = process_tree_anon_kib(pids, self.cap_mb * 1024)
                if largest is not None:
                    self.peak_kib = max(self.peak_kib or 0, anon_kib)
                if largest is None or anon_kib <= self.cap_mb * 1024 or self.process.returncode is not None:
                    continue
                comm, pid, process_kib = largest
                self.detail = sanitize_detail(
                    f"worker RssAnon cap exceeded: process_tree_anon_peak_mb={anon_kib / 1024:.2f} "
                    f"largest_process comm={comm!r} pid={pid} anon_mb={process_kib / 1024:.2f} cap_mb={self.cap_mb}"
                )
            self._kill(pids)
            return

    def peak_mb(self) -> int | None:
        with self.result_lock:
            return None if self.peak_kib is None else self.peak_kib // 1024

    def _kill(self, pids: set[int]) -> None:
        pids |= process_tree_pids(self.process.pid)
        cache = os.environ.get("HOLBUILD_CACHE")
        log = open_active_action_log(cache, pids) if cache else None
        try:
            # HOL starts its own sessions. Collect their groups while the tree is still attached.
            groups: set[int] = set()
            for member in pids - {self.process.pid}:
                with contextlib.suppress(ProcessLookupError):
                    groups.add(os.getpgid(member))
            lifecycle.kill_group(self.process)
            for group in groups - {self.process.pid, os.getpgrp()}:
                try:
                    os.killpg(group, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                except OSError as error:
                    print(f"could not kill action process group {group}: {error}", file=sys.stderr, flush=True)
            print(f"{self.theory}: {self.detail}", file=sys.stderr, flush=True)
            if log is not None:
                os.write(log, f"\nholbuild: {self.detail}\n".encode())
            elif cache:
                append_worker_memory_log(cache, f"holbuild: {self.theory}: {self.detail}\n".encode())
        except OSError as error:
            print(f"could not append the action memory diagnostic: {error}", file=sys.stderr, flush=True)
        finally:
            if log is not None:
                os.close(log)


def runs_hol(pid: int, cooperate_dir: str) -> bool:
    """A HOL descendant inherits a lease. The root also opens leases for inspection."""
    prefix = os.path.join(cooperate_dir, "lease-")
    pending = child_pids(pid)
    while pending:
        descendant = pending.pop()
        with contextlib.suppress(OSError):
            fds = f"/proc/{descendant}/fd"
            for fd in os.listdir(fds):
                with contextlib.suppress(OSError):
                    if os.readlink(os.path.join(fds, fd)).startswith(prefix):
                        return True
        pending += child_pids(descendant)
    return False
