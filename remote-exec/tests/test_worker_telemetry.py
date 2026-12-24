import contextlib
import fcntl
import io
import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from types import SimpleNamespace

import pytest

from remote_exec.worker import telemetry as telemetry_module
from remote_exec.worker.telemetry import ExecSpans, HostTelemetry, Phases, child_charge, cpu_times, least_free_bytes
from worker_host import GIB, Host, exit_state, state, wait_for_file


def test_the_host_report_gives_the_disk_with_the_least_free(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("TMPDIR", str(tmp_path / "tmp"))
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    monkeypatch.setattr(tempfile, "tempdir", str(tmp_path / "python"))
    free = {str(tmp_path / "python"): 50, str(tmp_path / "tmp"): 20, str(tmp_path): 30}
    monkeypatch.setattr(os.path, "exists", lambda path: path in free)
    monkeypatch.setattr(os, "statvfs", lambda path: SimpleNamespace(f_bavail=free[path], f_frsize=2))

    assert least_free_bytes() == 40


def test_a_child_charge_is_the_max_heap_up_to_3072_mib() -> None:
    assert [child_charge(m) for m in (None, 2048, 8192)] == [3072 * 2**20, 2048 * 2**20, 3072 * 2**20]


def test_memory_is_short_while_held_leases_leave_too_little_available(host: Host) -> None:
    host.lease(3 * GIB)
    assert host.memory().shortfall(3 * GIB) is None

    host.available(18 * GIB)
    assert "below 3072 MiB plus 16384 MiB kept free" in str(host.memory().shortfall(3 * GIB))


@pytest.mark.parametrize(("running_age", "starting_age"), [(60, 0), (31, 29)])
def test_children_still_starting_count_against_available_memory(host: Host, running_age: int, starting_age: int) -> None:
    host.available(21 * GIB)
    host.lease(3 * GIB, age_s=running_age)
    assert host.memory().shortfall(3 * GIB) is None
    host.lease(3 * GIB, age_s=starting_age)
    assert "less 3072 MiB for children starting" in str(host.memory().shortfall(3 * GIB))


def test_memory_is_short_while_held_leases_fill_the_budget(host: Host) -> None:
    (host.dir / "budget").write_text(f"{8 * GIB}\n")
    host.lease(3 * GIB)
    assert host.memory().shortfall(3 * GIB) is None

    host.lease(3 * GIB)
    assert host.memory().shortfall(3 * GIB) == "6144 of 8192 MiB reserved"


def test_leases_nobody_holds_do_not_count(host: Host) -> None:
    host.available(GIB)
    host.lease(60 * GIB, held=False)

    assert host.memory().reserved == 0
    assert host.memory().shortfall(3 * GIB) is None


def test_with_no_lease_held_a_child_starts_whatever_is_available(host: Host) -> None:
    host.available(GIB)
    assert host.memory().shortfall(3 * GIB) is None
    (host.dir / "lock").unlink()
    assert host.memory().shortfall(3 * GIB) is None


def test_iowait_is_not_idle_cpu_time() -> None:
    # user nice system idle iowait irq softirq steal guest guest_nice
    assert cpu_times("cpu  10 1 5 100 20 0 2 0 7 0") == (100, 138)
    with pytest.raises(ValueError, match="cpu line"):
        cpu_times("cpu0 1 2 3 4 5 6 7 8")


def test_host_report_has_idle_cpu_since_the_last_report_and_admissions_view(
    host: Host, telemetry: tuple[HostTelemetry, Path]
) -> None:
    reporter, stat = telemetry
    host.lease(3 * GIB)
    host.lease(3 * GIB)
    first = reporter.report()
    assert first is not None
    assert (first.id, first.cpu_idle_pct, first.leases, first.reserved) == ("b0a7", None, 2, 6 * GIB)
    assert (first.mem_total, first.mem_available, first.memory_short) == (64 * GIB, 40 * GIB, False)

    stat.write_text("cpu  300 0 0 100 0 0 0 0 0 0\n")
    assert (report := reporter.report()) is not None and report.cpu_idle_pct == 25.0
    host.available(10 * GIB)
    stat.write_text("cpu  350 0 0 400 50 0 0 0 0 0\n")
    second = reporter.report()
    assert second is not None
    assert (second.cpu_idle_pct, second.memory_short) == (75.0, True)


def test_cpu_is_measured_over_at_least_the_least_sample_time(
    telemetry: tuple[HostTelemetry, Path], monkeypatch: pytest.MonkeyPatch
) -> None:
    reporter, stat = telemetry
    monkeypatch.setattr(telemetry_module, "CPU_SAMPLE_SECONDS", 3600)
    reporter.report()
    stat.write_text("cpu  300 0 0 100 0 0 0 0 0 0\n")
    assert reporter.report().cpu_idle_pct is None
    assert reporter.cpu is not None and reporter.cpu[2] == 0  # still measuring from the first sample


def test_cpu_counters_going_backwards_give_no_idle_share(telemetry: tuple[HostTelemetry, Path]) -> None:
    reporter, stat = telemetry
    stat.write_text("cpu  100 0 0 100 50 0 0 0 0 0\n")
    reporter.report()
    stat.write_text("cpu  100 0 0 200 40 0 0 0 0 0\n")  # iowait fell by 10 while idle rose by 100
    assert reporter.report().cpu_idle_pct is None


@pytest.mark.parametrize(("samples", "expected"), [
    ([(2, False), (1, False), (1, True), (3, False), (1, True), (2, False), (0.5, False)], (3, 5, 2.5)),
    ([(2, False), (1, False)], (3, 0, 0)),
])
def test_exec_time_splits_at_the_first_and_last_hol_child(
    samples: list[tuple[float, bool]], expected: tuple[int, int, float],
) -> None:
    spans = ExecSpans()
    for seconds, hol in samples:
        spans.step(seconds, hol=hol)
    assert (spans.before_hol, spans.hol, spans.after_hol) == expected


def test_phases_taken_start_again_and_can_be_put_back() -> None:
    phases = Phases()
    phases.add("hol", 2.0)
    phases.add("claim", 0.25)

    taken = phases.take()
    assert taken == {**dict.fromkeys(Phases.NAMES, 0.0), "hol": 2.0, "claim": 0.25}
    assert phases.take() == dict.fromkeys(Phases.NAMES, 0.0)
    phases.add("hol", 1.0)
    phases.put_back(taken)
    assert phases.take()["hol"] == 3.0


@contextlib.contextmanager
def process_tree(tmp_path: Path, holder: str) -> Iterator[int]:
    ready = tmp_path / f"{Path(holder).name}.ready"
    ready.unlink(missing_ok=True)
    process = subprocess.Popen(
        ["sh", "-c", f'(exec 3>"{holder}"; touch "{ready}"; sleep 30) & wait'], start_new_session=True
    )
    try:
        wait_for_file(ready)
        yield process.pid
    finally:
        os.killpg(process.pid, signal.SIGKILL)
        process.wait()


def test_a_descendant_holding_a_lease_runs_hol(tmp_path: Path) -> None:
    cooperate = tmp_path / "cooperate"
    cooperate.mkdir()
    with process_tree(tmp_path, str(cooperate / "lease-1")) as pid:
        assert telemetry_module.runs_hol(pid, str(cooperate))
    with process_tree(tmp_path, str(cooperate / "lock")) as pid:
        assert not telemetry_module.runs_hol(pid, str(cooperate))


def test_a_lease_the_process_itself_holds_is_not_a_hol_child(tmp_path: Path) -> None:
    cooperate = tmp_path / "cooperate"
    cooperate.mkdir()
    with open(cooperate / "lease-1", "w"):
        assert not telemetry_module.runs_hol(os.getpid(), str(cooperate))


def test_process_tree_sums_only_anonymous_rss(monkeypatch: pytest.MonkeyPatch) -> None:
    children = {1: [2], 2: [3, 4], 3: [], 4: []}
    monkeypatch.setattr(telemetry_module, "child_pids", lambda pid, *, strict: children[pid])

    def status(path: str, **_: object) -> io.StringIO:
        pid = int(path.split("/")[2])
        if pid == 4:
            raise FileNotFoundError(path)
        return io.StringIO(f"Name:\tproc-{pid}\nVmRSS:\t9000 kB\nRssAnon:\t{pid * 1200} kB\nRssFile:\t5000 kB\n")

    monkeypatch.setattr(telemetry_module, "open", status, raising=False)
    assert telemetry_module.process_tree_anon_kib(telemetry_module.process_tree_pids(1), 7200) == (7200, ("proc-3", 3, 3600))


@pytest.mark.parametrize(("fault", "expected"), [("zombie", 256), ("reaped", 256), ("denied", "unreadable")])
def test_starting_tree_omits_exited_descendants_but_rejects_unreadable_branches(
    monkeypatch: pytest.MonkeyPatch, fault: str, expected: int | str,
) -> None:
    def tasks(path: str) -> list[str]:
        pid = path.split("/")[2]
        if pid == "2" and fault == "reaped":
            raise FileNotFoundError(path)
        return [pid]

    def proc(path: str, mode: str = "r", **_options: str) -> io.StringIO | io.BytesIO:
        if path == "/proc/1/task/1/children":
            return io.StringIO("2")
        if path == "/proc/2/task/2/children":
            if fault == "denied":
                raise PermissionError(path)
            return io.StringIO("")
        if path == "/proc/1/status":
            return io.StringIO("Name:\troot\nRssAnon:\t256 kB\n")
        if path == "/proc/2/status" and fault == "zombie":
            return io.StringIO("Name:\tzombie\n")
        if path == "/proc/2/stat" and fault == "zombie":
            assert mode == "rb"
            return io.BytesIO(b"2 (zombie) Z")
        raise FileNotFoundError(path)

    with monkeypatch.context() as patch:
        patch.setattr(telemetry_module.os, "listdir", tasks)
        patch.setattr(telemetry_module, "open", proc, raising=False)
        assert telemetry_module._starting_anon_kib(1) == expected


# In vfork mode, the FIFO blocks the child before execve in its parent's memory.
MEMORY_TREE = """
import os, sys, time
mode, fifo = sys.argv[1:]
if mode == "distinct" and os.fork() == 0:
    buffer = b"1" * (64 << 20)
    print(flush=True)
    time.sleep(60)
buffer = b"1" * (64 << 20)
if mode == "fork" and os.fork() == 0:
    time.sleep(60)
print(flush=True)
if mode == "vfork":
    os.posix_spawn("/bin/true", ["true"], os.environ, file_actions=[(os.POSIX_SPAWN_OPEN, 3, fifo, os.O_RDONLY, 0)])
time.sleep(60)
"""


@contextlib.contextmanager
def memory_tree(tmp_path: Path, mode: str) -> Iterator[int]:
    fifo = tmp_path / "fifo"
    os.mkfifo(fifo)
    process = subprocess.Popen([sys.executable, "-I", "-c", MEMORY_TREE, mode, str(fifo)],
                               stdout=subprocess.PIPE, start_new_session=True)
    try:
        assert process.stdout is not None
        for _ in range(2 if mode == "distinct" else 1):
            assert process.stdout.readline() == b"\n"
        deadline = time.monotonic() + 10
        # The spawned child waits in open(), and the thread that spawned it waits for its execve.
        while mode == "vfork" and not (
            [state(child) for child in telemetry_module.child_pids(process.pid)] == ["S"] and state(process.pid) == "D"
        ) and time.monotonic() < deadline:
            time.sleep(0.01)
        yield process.pid
    finally:
        os.killpg(process.pid, signal.SIGKILL)
        process.wait()


@pytest.mark.parametrize(("mode", "cap_share", "over"), [
    ("vfork", 1.5, False), ("fork", 1.5, False), ("distinct", 1.5, True), ("single", 0.5, True),
])
def test_process_tree_counts_memory_a_child_shares_with_its_parent_once(
    tmp_path: Path, mode: str, cap_share: float, over: bool,
) -> None:
    with memory_tree(tmp_path, mode) as pid:
        pids = telemetry_module.process_tree_pids(pid)
        _, parent_kib = telemetry_module.process_anon_kib(pid) or ("", 0)
        cap_kib = int(parent_kib * cap_share)
        rss_kib, _ = telemetry_module.process_tree_anon_kib(pids, 1 << 40)
        total_kib, largest = telemetry_module.process_tree_anon_kib(pids, cap_kib)
    assert len(pids) == (1 if mode == "single" else 2)
    assert rss_kib > cap_kib
    assert (total_kib > cap_kib) == over, (rss_kib, total_kib, cap_kib)
    assert largest is not None and largest[2] > 64 << 9


def test_process_tree_leaves_out_a_forked_child_that_execs_during_the_recount(monkeypatch: pytest.MonkeyPatch) -> None:
    # The child sample precedes exec; the parent sample includes the pages exec frees.
    child_state = iter([True, False])
    monkeypatch.setattr(telemetry_module, "child_tasks", {1: [(1, 2)], 2: []}.__getitem__)
    monkeypatch.setattr(telemetry_module, "process_anon_kib", lambda pid: (f"proc-{pid}", 100))
    monkeypatch.setattr(telemetry_module, "process_pss_anon_kib", {1: 100, 2: 50}.__getitem__)
    monkeypatch.setattr(telemetry_module, "forked_before_exec", lambda pid: pid == 2 and next(child_state))
    monkeypatch.setattr(telemetry_module, "waits_uninterruptibly", lambda _pid, _thread: False)
    assert telemetry_module.process_tree_anon_kib({1, 2}, 140) == (100, ("proc-1", 1, 100))


def test_an_exited_forked_child_is_no_longer_forked_before_exec() -> None:
    pid = os.fork()
    if pid == 0:
        os._exit(0)
    try:
        assert exit_state(pid) == "Z"
        assert not telemetry_module.forked_before_exec(pid)
    finally:
        os.waitpid(pid, 0)


def test_check_memory_counts_pending_starts_atomically(tmp_path, monkeypatch) -> None:
    from remote_exec.worker.telemetry import CheckMemory

    meminfo = tmp_path / "meminfo"
    meminfo.write_text("MemTotal: 65536000 kB\nMemAvailable: 16777216 kB\n")
    monkeypatch.setenv("HOLBUILD_TEST_MEMINFO", str(meminfo))
    tracker = CheckMemory(str(tmp_path / "cooperate-check"))
    def reserve(_index: int) -> telemetry_module.PendingStart:
        with tracker.reserve() as start:
            return start

    with ThreadPoolExecutor(max_workers=8) as pool:
        starts = list(pool.map(reserve, range(8)))
    try:
        assert sum(start.refusal is None for start in starts) == 4
        assert tracker.shortfall() == "starting_charges"
    finally:
        for start in starts:
            start.close()
    assert tracker.shortfall() is None


def test_worker_ignores_a_stale_pending_start_file(tmp_path, monkeypatch) -> None:
    from remote_exec.worker.telemetry import CheckMemory

    meminfo = tmp_path / "meminfo"
    meminfo.write_text("MemTotal: 65536000 kB\nMemAvailable: 8388608 kB\n")
    monkeypatch.setenv("HOLBUILD_TEST_MEMINFO", str(meminfo))
    tracker = CheckMemory(str(tmp_path / "cooperate-check"))
    (tracker.directory / "pending-start-stale").write_text(str(3072 << 20))
    assert tracker.shortfall() is None
    with tracker.reserve() as pending:
        assert pending.refusal is None
    try:
        assert tracker.shortfall() == "starting_charges"
    finally:
        pending.close()


@pytest.mark.parametrize(("available_gib", "refusal"), [(30, None), (12, "starting_charges")])
def test_final_check_memory_decision_logs_recent_jobs_after_unlock(
    host: Host, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str],
    available_gib: int, refusal: str | None,
) -> None:
    class Refused(Exception):
        pass

    tracker = telemetry_module.CheckMemory(str(host.dir))
    host.available(available_gib * GIB)
    now = time.time()
    monkeypatch.setattr(time, "time", lambda: now)

    def hold(name: str, value: int, age: int) -> None:
        path = host.dir / name
        path.write_text(str(value))
        os.utime(path, (now - age,) * 2)
        file = host.held.enter_context(path.open())
        fcntl.flock(file, fcntl.LOCK_EX)

    root = os.getpid()
    with subprocess.Popen([sys.executable, "-c", "pass"]) as exited:
        assert exited.wait() == 0
    live_child = max(root, exited.pid) + 1
    hold(f"lease-{root:X}-0", 3 * GIB, 1)
    hold(f"lease-{exited.pid:X}-0", 3 * GIB, 2)
    hold(f"lease-{root:X}-1", 3 * GIB, 30)
    hold(f"lease-{root:X}-2", 3 * GIB, 8)
    hold("lease-preparation-0", 3 * GIB, 3)
    hold("lease-invalid-0", 3 * GIB, 4)
    hold("pending-start-no-pid", 0, 5)
    hold("pending-start-overlap", os.getsid(root), 6)
    hold("pending-start-old", root + 100_000, 31)
    hold("pending-start-unreadable", root + 200_000, 7)

    def tree(pid: int, *, strict: bool) -> set[int]:
        assert strict
        with (host.dir / "lock").open() as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return {root, live_child} if pid == root else {pid}

    def sample(pid: int) -> tuple[str, int] | None:
        if pid == root + 200_000:
            raise PermissionError
        if pid in (root, live_child, root + 100_000):
            return "private-process-name", 256
        return None

    monkeypatch.setattr(telemetry_module, "process_tree_pids", tree)
    monkeypatch.setattr(telemetry_module, "process_anon_kib", sample)

    assert tracker.shortfall() == refusal
    assert capsys.readouterr().err == ""
    with pytest.raises(Refused) if refusal is not None else contextlib.nullcontext():
        with tracker.reserve(attempt="attempt-id") as start:
            assert start.refusal == refusal
            assert capsys.readouterr().err == ""
            if refusal is not None:
                raise Refused
            start.close()

    (line,) = capsys.readouterr().err.splitlines()
    prefix, data = line.split(" ", 1)
    assert prefix == "holbuild-check-start-memory-v1"
    record = json.loads(data)
    jobs = {job["age_seconds"]: job for job in record.pop("jobs")}
    shared_leases = [jobs.pop(1), jobs.pop(8)]
    assert {job["anon_kib"] for job in shared_leases} == {512, "shared_tree"}
    assert all(job["kind"] == "lease" and job["charge_bytes"] == 3 * GIB for job in shared_leases)
    assert sorted(jobs.values(), key=lambda job: job["age_seconds"]) == [
        {"kind": "lease", "age_seconds": 2, "charge_bytes": 3 * GIB, "anon_kib": "exited"},
        {"kind": "pending", "age_seconds": 5, "charge_bytes": 3 * GIB, "anon_kib": "no_pid"},
        {"kind": "pending", "age_seconds": 7, "charge_bytes": 3 * GIB, "anon_kib": "unreadable"},
        {"kind": "pending", "age_seconds": 31, "charge_bytes": 3 * GIB, "anon_kib": 256},
    ]
    assert record == {
        "attempt": "attempt-id",
        "caller": "repeat_check",
        "decision": refusal or "pass",
        "available_bytes": available_gib * GIB,
        "starting_bytes": 24 * GIB,
    }


def test_check_memory_yield_retries_do_not_log(
    host: Host, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str],
) -> None:
    tracker = telemetry_module.CheckMemory(str(host.dir))
    host.available(5 * GIB)
    retries: list[float] = []

    def retry(seconds: float) -> None:
        assert capsys.readouterr().err == ""
        retries.append(seconds)
        if len(retries) == 2:
            host.available(6 * GIB)

    monkeypatch.setattr(telemetry_module.SharedPreparationWait, "request_yield", lambda *_args, **_kw: True)
    monkeypatch.setattr(time, "sleep", retry)
    with tracker.reserve(attempt="retry-id", caller="call") as start:
        assert start.refusal is None
        start.close()

    assert retries == [0.005, 0.005]
    (line,) = capsys.readouterr().err.splitlines()
    assert json.loads(line.split(" ", 1)[1]) == {
        "attempt": "retry-id",
        "caller": "call",
        "decision": "pass",
        "available_bytes": 6 * GIB,
        "starting_bytes": 0,
        "jobs": [],
    }


def test_releasing_a_pending_start_requires_an_available_admission_lock(host: Host) -> None:
    tracker = telemetry_module.CheckMemory(str(host.dir))
    with tracker.reserve() as pending:
        path = pending.path
        assert path is not None and path.is_file()
        assert not pending.try_release()
        assert path.is_file()
    try:
        lock_path = host.dir / "lock"
        lock_path.unlink()
        lock_path.mkdir()
        assert not pending.try_release()
        assert path.is_file()
        lock_path.rmdir()
        assert pending.try_release()
        assert not path.exists()
        with lock_path.open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            assert pending.try_release()
    finally:
        pending.close()


@pytest.mark.parametrize("lease_appears", [True, False])
def test_pending_start_hands_off_to_the_child_session(host: Host, lease_appears: bool) -> None:
    tracker = telemetry_module.CheckMemory(str(host.dir))
    script = """
import fcntl
import os
from pathlib import Path
import sys

if sys.argv[2] == "True":
    with (Path(sys.argv[1]) / f"lease-{os.getpid():X}-0").open("w") as lease:
        fcntl.flock(lease, fcntl.LOCK_EX)
        lease.write(str(3072 << 20))
        lease.flush()
        sys.stdin.read()
"""
    with tracker.reserve() as start:
        assert start.refusal is None and start.path is not None
        pending_path = start.path
        child = subprocess.Popen(
            [sys.executable, "-c", script, str(host.dir), str(lease_appears)],
            stdin=subprocess.PIPE, start_new_session=True,
        )
        start.track(child)
    with child:
        try:
            deadline = time.monotonic() + 2
            while pending_path.exists() and time.monotonic() < deadline:
                time.sleep(0.01)
            assert not pending_path.exists()
            if lease_appears:
                assert child.poll() is None
                assert telemetry_module.HostMemory.read(str(host.dir)).leases == 1
        finally:
            assert child.stdin is not None
            child.stdin.close()


def test_sibling_admission_counts_a_check_start_once_during_handoff(
    host: Host, monkeypatch: pytest.MonkeyPatch,
) -> None:
    tracker = telemetry_module.CheckMemory(str(host.dir))
    sibling = telemetry_module.CheckMemory(str(host.dir))
    host.available(9 * GIB)
    monkeypatch.setattr(telemetry_module.PendingStart, "_until_lease", lambda *_: None)
    reading = threading.Event()

    def read_sibling() -> str | None:
        reading.set()
        return sibling.shortfall()

    with subprocess.Popen(["sleep", "30"], start_new_session=True) as child, ThreadPoolExecutor(1) as pool:
        try:
            with tracker.reserve() as start:
                assert start.refusal is None and start.path is not None
                waiting = pool.submit(read_sibling)
                assert reading.wait(1)
                with pytest.raises(TimeoutError):
                    waiting.result(timeout=0.1)
                start.track(child)
            assert waiting.result(timeout=2) is None
            assert start.path.exists()
            with (host.dir / f"lease-{child.pid:X}-0").open("w") as lease:
                fcntl.flock(lease, fcntl.LOCK_EX)
                lease.write(str(3 * GIB))
                lease.flush()
                assert sibling.shortfall() is None
                assert not start.path.exists()
                assert sibling.shortfall() is None
                with (host.dir / f"lease-{child.pid:X}-1").open("w") as second:
                    fcntl.flock(second, fcntl.LOCK_EX)
                    second.write(str(3 * GIB))
                    second.flush()
                    assert sibling.shortfall() == "starting_charges"
            assert sibling.shortfall() is None
            assert not start.path.exists()
        finally:
            child.terminate()
            start.close()


def test_siblings_set_the_shared_budget_once(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    from remote_exec.worker.telemetry import CheckMemory

    meminfo = tmp_path / "meminfo"
    meminfo.write_text("MemTotal: 16777216 kB\nMemAvailable: 8388608 kB\n")
    monkeypatch.setenv("HOLBUILD_TEST_MEMINFO", str(meminfo))
    directory = tmp_path / "cooperate-check"
    first, sibling = CheckMemory(str(directory)), CheckMemory(str(directory))
    first.initialize_budget(3)
    budget = directory / "budget"
    assert budget.read_text() == f"{13 * GIB}\n"
    inode = budget.stat().st_ino
    sibling.initialize_budget(3)
    assert budget.stat().st_ino == inode
    assert list(directory.glob(".budget-*")) == []
    with pytest.raises(ValueError, match="MemTotal must exceed"):
        sibling.initialize_budget(16)
    assert budget.read_text() == f"{13 * GIB}\n"
