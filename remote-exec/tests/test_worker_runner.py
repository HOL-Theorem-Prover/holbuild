import errno
import itertools
import os
import signal
import subprocess
import tempfile
import threading
import time
from pathlib import Path
from typing import NoReturn

import pytest

from remote_exec.formats import DISK_FLOOR, DepsHeapReport, parse_result
from remote_exec.worker import runner
from remote_exec.worker import telemetry as telemetry_module
from remote_exec.worker.client import Coordinator
from remote_exec.worker.lifecycle import Drain
from remote_exec.worker.protection import Protection
from remote_exec.worker.releases import COMPLETE, Releases
from remote_exec.worker.runner import Lease, Reaper, ResultWake
from remote_exec.worker.telemetry import ActionMemory, Phases
from worker_host import GIB, Host
from worker_server import SPEC, Server


@pytest.mark.parametrize("timer_starts", [True, False])
def test_the_reaper_stops_and_cleans_up_its_exec_action(
    monkeypatch: pytest.MonkeyPatch, timer_starts: bool,
) -> None:
    def refuse(self: threading.Timer) -> None:
        raise RuntimeError("can't start new thread")

    if not timer_starts:
        monkeypatch.setattr(threading.Timer, "start", refuse)
    reaper = Reaper(Drain(), "/nonexistent/action.lock")
    process = subprocess.Popen(["sh", "-c", "trap '' TERM; exec sleep 60"], start_new_session=True)
    memory = ActionMemory(process, 16096, "pkg:A")
    cleaned = threading.Event()
    stop_at = time.monotonic() + 0.5
    try:
        reaper.hand(process, stop_at, "pkg:A", memory, cleanup=cleaned.set)
        assert process.wait(timeout=2) == -signal.SIGKILL
        assert cleaned.wait(timeout=2)
        assert memory.done.is_set()
    finally:
        process.kill()
        process.wait()
        reaper.stop()
        memory.stop()


def test_a_result_wake_whose_thread_cannot_start_closes_what_it_opened(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    def refuse(self: threading.Thread) -> None:
        raise RuntimeError("can't start new thread")

    process = subprocess.Popen(["sleep", "30"])
    try:
        before = set(os.listdir("/proc/self/fd"))
        monkeypatch.setattr(threading.Thread, "start", refuse)
        assert ResultWake.start(str(tmp_path), process, threading.Event()) is None
        assert set(os.listdir("/proc/self/fd")) == before
    finally:
        process.kill()
        process.wait()


class FlakyCoordinator:
    def __init__(self, errors: int, alive: bool = True) -> None:
        self.drain = Drain()
        self.errors = errors
        self.alive = alive
        self.beats: list[float] = []

    def heartbeat(self, token: str, *, draining: bool, deps_heap: DepsHeapReport | None = None) -> bool:
        self.beats.append(time.monotonic())
        if len(self.beats) <= self.errors:
            raise OSError("unreachable")
        return self.alive


@pytest.mark.serial
def test_a_failed_heartbeat_is_retried_soon(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(runner, "HEARTBEAT_RETRY_SECONDS", 0.2)
    coordinator = FlakyCoordinator(errors=1)
    with Lease(coordinator, "t1", 3, Protection(None, None)).held(Phases()) as lease:  # type: ignore[arg-type]
        deadline = time.monotonic() + 5
        while len(coordinator.beats) < 2 and time.monotonic() < deadline:
            time.sleep(0.05)
    assert len(coordinator.beats) >= 2
    assert coordinator.beats[1] - coordinator.beats[0] < 0.45
    assert not lease.lost.is_set()


@pytest.mark.serial
def test_a_lease_that_cannot_be_renewed_is_lost_when_it_expires(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(runner, "HEARTBEAT_RETRY_SECONDS", 0.2)
    coordinator = FlakyCoordinator(errors=1_000_000)
    started = time.monotonic()
    with Lease(coordinator, "t1", 3, Protection(None, None)).held(Phases()) as lease:  # type: ignore[arg-type]
        lost = lease.lost.wait(6)
        lost_after = time.monotonic() - started
    assert lost and coordinator.drain.wake.is_set()
    assert 2.9 <= lost_after < 4, lost_after
    assert len(coordinator.beats) >= 3


@pytest.mark.parametrize("completion_in_progress", [False, True])
def test_busy_drain_reports_once_when_the_heartbeat_cannot_deliver_it(completion_in_progress: bool) -> None:
    coordinator = FlakyCoordinator(errors=0, alive=False)
    busy = threading.Event()
    calls = []

    def report() -> None:
        calls.append("busy")
        busy.set()

    with Lease(
        coordinator, "t1", 3, Protection(None, None), report_busy_drain=report,
    ).held(Phases()) as lease:  # type: ignore[arg-type]
        if completion_in_progress:
            lease.completing.set()
        else:
            assert lease.lost.wait(4)
        coordinator.drain.request()
        assert busy.wait(2)
        assert lease.lost.is_set() is not completion_in_progress
    assert calls == ["busy"]


class ScriptedCoordinator(FlakyCoordinator):
    def __init__(self, failures: list[bool]) -> None:
        super().__init__(errors=0)
        self.failures = failures

    def heartbeat(self, token: str, *, draining: bool, deps_heap: DepsHeapReport | None = None) -> bool:
        self.beats.append(time.monotonic())
        if len(self.beats) <= len(self.failures) and self.failures[len(self.beats) - 1]:
            raise OSError("unreachable")
        return True


def test_failed_heartbeats_back_off(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(runner, "HEARTBEAT_RETRY_SECONDS", 0.6)
    monkeypatch.setattr(runner.random, "uniform", lambda low, high: low)
    coordinator = ScriptedCoordinator([True, True, True, False, True, False])
    wake = coordinator.drain.heartbeat_wake
    wait = wake.wait
    sampled = threading.Event()
    delays: list[float | None] = []

    def record_delay(seconds: float | None = None) -> bool:
        if len(delays) == len(coordinator.failures):
            sampled.set()
            return wait()
        delays.append(seconds)
        return False

    monkeypatch.setattr(wake, "wait", record_delay)
    with Lease(coordinator, "t1", 6, Protection(None, None)).held(Phases()) as lease:  # type: ignore[arg-type]
        assert sampled.wait(3)
    assert not lease.lost.is_set()
    assert delays == [2.0, 0.3, 0.6, 1.0, 2.0, 0.3]


class StuckCoordinator:
    def __init__(self) -> None:
        self.drain = Drain()
        self.release = threading.Event()

    def heartbeat(self, token: str, *, draining: bool, deps_heap: DepsHeapReport | None = None) -> bool:
        self.release.wait()
        return True


def lost_after(lease: Lease) -> float:
    started = time.monotonic()
    while not lease.check() and time.monotonic() - started < 10:
        time.sleep(0.05)
    return time.monotonic() - started


@pytest.mark.serial
def test_a_blocked_heartbeat_does_not_hold_the_action_past_its_lease() -> None:
    coordinator = StuckCoordinator()
    try:
        with Lease(coordinator, "t1", 3, Protection(None, None)).held(Phases()) as lease:  # type: ignore[arg-type]
            elapsed = lost_after(lease)
            assert 2.9 <= elapsed < 3.5, elapsed
            assert coordinator.drain.wake.is_set()
            coordinator.release.set()
    finally:
        coordinator.release.set()


@pytest.mark.serial
def test_a_lease_runs_from_the_claim_time_it_is_given() -> None:
    coordinator = StuckCoordinator()
    try:
        claimed = time.monotonic() - 2
        with Lease(coordinator, "t1", 3, Protection(None, None), claimed=claimed).held(Phases()) as lease:  # type: ignore[arg-type]
            elapsed = lost_after(lease)
            assert elapsed < 1.5, elapsed
            coordinator.release.set()
    finally:
        coordinator.release.set()


def test_taking_a_lease_counts_as_lease(tmp_path: Path, server: Server) -> None:
    switch = tmp_path / "protect"
    switch.write_text("#!/bin/sh\nsleep 0.5\n")
    switch.chmod(0o755)
    phases = Phases()

    with Lease(Coordinator(server.url, "w"), "t1", 60, Protection(str(switch), None)).held(phases):
        pass

    assert phases.take()["lease"] >= 0.5


@pytest.mark.parametrize(
    ("returncode", "draining", "failure", "cause"),
    [
        (-signal.SIGKILL, False, "memory", "SIGKILL"),
        (128 + signal.SIGKILL, False, "memory", "SIGKILL"),
        (-signal.SIGTERM, False, "unavailable", "SIGTERM"),
        (128 + signal.SIGTERM, False, "unavailable", "SIGTERM"),
        (-signal.SIGINT, False, "unavailable", "SIGINT"),
        (128 + signal.SIGINT, False, "unavailable", "SIGINT"),
        (-signal.SIGKILL, True, "unavailable", "drained"),
        (70, True, "unavailable", "drained"),
        (70, False, None, None),
        (1, False, None, None),
    ],
)
def test_recordless_failure_names_interruptions_and_kills(
    returncode: int, draining: bool, failure: str | None, cause: str | None
) -> None:
    recordless = runner.recordless_failure(returncode, draining)
    if failure is None:
        assert recordless is None
    else:
        assert recordless is not None and recordless[0] == failure and cause in recordless[1]


def test_a_failure_detail_is_one_line_of_printable_ascii() -> None:
    record = runner.failed_record(SPEC, "spec-rejected", "bad\nspec=\x00\u00e9" + "x" * 600)
    assert record.endswith(f"\nfailure=spec-rejected\ndetail=bad spec=  {'x' * 489}\n")
    assert parse_result(record).detail == f"bad spec=  {'x' * 489}"


@pytest.mark.parametrize("report_status", [204, 404])
def test_a_worker_short_of_disk_cleans_its_own_action_and_temp_dirs_then_waits_reporting_its_host(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch, report_status: int
) -> None:
    cache = tmp_path / "cache"
    (cache / "action" / "a1" / "ro").mkdir(parents=True)
    (cache / "action" / "a1" / "ro" / "theory.dat").write_text("x")
    (cache / "action" / "a1" / "ro").chmod(0o500)
    (cache / "tmp").mkdir()
    (cache / "tmp" / "scratch").write_text("x")
    (cache / "store").mkdir()
    (cache / "store" / "kept").write_text("x")
    (cache / "module-writer-123" / ".holbuild" / "obj").mkdir(parents=True)
    (cache / "module-writer-123" / ".holbuild" / "obj" / "ATheory.dat").write_text("x")
    monkeypatch.setenv("HOLBUILD_CACHE", str(cache))
    server.report_status = report_status
    polls = 0

    def shortfall() -> str | None:
        return "short" if polls < 2 else None

    def wait(seconds: float) -> bool:
        nonlocal polls
        assert seconds == runner.DISK_POLL_SECONDS
        polls += 1
        return False

    drain = Drain()
    monkeypatch.setattr(runner, "disk_shortfall", shortfall)
    monkeypatch.setattr(drain.stop, "wait", wait)

    runner.wait_for_disk(drain, Coordinator(server.url, "w"), ["high", "standard"], "w1", lambda: None)

    assert sorted(p.name for p in cache.rglob("*")) == [
        "action", "kept", "store", "tmp"
    ]
    assert [(r["tier"], r["also_claim"], r["worker"]) for r in server.reports] == [("high", ["standard"], "w1")] * 2


def test_a_worker_whose_cleaning_makes_room_waits_for_nothing(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    (tmp_path / "action" / "a1").mkdir(parents=True)
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path))
    monkeypatch.setattr(runner, "disk_shortfall", lambda: "short" if (tmp_path / "action" / "a1").exists() else None)
    drain = Drain()
    monkeypatch.setattr(drain.stop, "wait", lambda _: pytest.fail("waited"))

    reaper = Reaper(drain, str(tmp_path / "action.lock"))
    process = subprocess.Popen(["sleep", "60"], start_new_session=True)
    reaper.hand(process, time.monotonic() + 60, "pkg:A", ActionMemory(process, 16096, "pkg:A"))
    try:
        runner.wait_for_disk(drain, Coordinator(server.url, "w"), ["standard"], "w1", lambda: None, reaper=reaper)
        assert process.poll() == -signal.SIGTERM
    finally:
        reaper.stop()

    assert server.reports == []


def test_an_idle_worker_short_of_disk_sweeps_the_cache_until_there_is_room_without_claiming(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    (tmp_path / "action" / "a1").mkdir(parents=True)
    (tmp_path / "parked" / "p1").mkdir(parents=True)
    (tmp_path / "action-parked" / "p1").mkdir(parents=True)
    (tmp_path / "action-scratch").mkdir()
    (tmp_path / "action-scratch" / ("0" * 64)).write_text("kept input\n")
    (tmp_path / "action-resident").write_text("holbuild-action-resident-v1\n")
    (tmp_path / "parked-records").write_text("holbuild-action-resident-v1\n")
    (tmp_path / "parked-stats").write_text("stats\n")
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path))
    sweeps = 0

    def sweep() -> None:
        nonlocal sweeps
        assert not (tmp_path / "action-resident").exists(), "the sweep ran before the action root's record went"
        assert not (tmp_path / "parked-records").exists(), "the sweep ran before the parked theories' record went"
        sweeps += 1

    monkeypatch.setattr(runner, "disk_shortfall", lambda: "short" if sweeps < 3 else None)
    drain = Drain()
    waits = 0

    def wait(_: float) -> bool:
        nonlocal waits
        waits += 1
        return waits > 10

    monkeypatch.setattr(drain.stop, "wait", wait)

    runner.wait_for_disk(drain, Coordinator(server.url, "w"), ["standard"], "w1", sweep)

    assert (sweeps, waits, len(server.reports)) == (3, 2, 2)
    assert not (tmp_path / "action-resident").exists()
    assert not (tmp_path / "parked-records").exists()
    assert not (tmp_path / "parked-stats").exists()
    assert list((tmp_path / "parked").iterdir()) == []
    assert list((tmp_path / "action-parked").iterdir()) == []
    assert list((tmp_path / "action-scratch").iterdir()) == []


@pytest.mark.parametrize("mode", [0o000, 0o300])
def test_cleaning_removes_directories_it_cannot_read(tmp_path: Path, mode: int) -> None:
    (tmp_path / "a1" / "locked" / "deeper").mkdir(parents=True)
    (tmp_path / "a1" / "locked" / "deeper" / "theory.dat").write_text("x")
    (tmp_path / "a1" / "locked" / "theory.uo").write_text("x")
    (tmp_path / "a1" / "locked").chmod(mode)
    (tmp_path / "top").mkdir()
    (tmp_path / "top").chmod(mode)

    runner.remove_children(str(tmp_path))

    assert list(tmp_path.iterdir()) == []


def test_the_cache_sweep_runs_the_newest_release_that_has_it(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    log = tmp_path / "argv"

    def release(root: Path, version: str, *, built: bool = True) -> None:
        executable = root / f"v{version}" / "bin" / "holbuild"
        executable.parent.mkdir(parents=True)
        executable.write_text(f"#!/bin/sh\necho {version} \"$@\" >> {log}\n")
        executable.chmod(0o755)
        if built:
            (root / f"v{version}" / COMPLETE).touch()

    baked, built = tmp_path / "baked", tmp_path / "built"
    release(baked, "0.14.58")
    release(baked, "0.15.0")
    release(built, "0.15.1", built=False)  # a build that didn't finish
    release(built, "0.15.0")
    release(built, "0.14.60")
    releases = Releases(str(built), "unused", "http://cache.test", None, baked_root=str(baked))
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))

    runner.sweep_cache(releases, 200, 30)

    assert log.read_text() == "0.15.0 exec-action --sweep-only --cache-limit-gb 200 --cache-min-free-gb 30\n"
    old = tmp_path / "old"
    release(old, "0.14.59")  # released before --sweep-only
    assert Releases(str(tmp_path / "none"), "unused", "", None, baked_root=str(old)).newest(
        runner.MIN_SWEEP_ONLY_RELEASE
    ) is None


def test_a_drain_stops_the_cache_sweep_at_once(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    executable = tmp_path / "baked" / "v0.15.0" / "bin" / "holbuild"
    executable.parent.mkdir(parents=True)
    executable.write_text(f"#!/bin/sh\necho $$ > {tmp_path}/pid\nexec sleep 60\n")
    executable.chmod(0o755)
    drain = Drain()
    releases = Releases(str(tmp_path / "built"), "unused", "http://cache.test", None,
                        baked_root=str(tmp_path / "baked"), drain=drain)
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))

    def stop() -> None:
        while not (tmp_path / "pid").exists():
            time.sleep(0.05)
        os.kill(os.getpid(), signal.SIGTERM)

    threading.Thread(target=stop, daemon=True).start()
    started = time.monotonic()
    with drain.installed():
        runner.sweep_cache(releases, 200)

    assert drain.stop.is_set()
    assert time.monotonic() - started < 10, "the sweep outlived the drain"
    with pytest.raises(ProcessLookupError):
        os.kill(int((tmp_path / "pid").read_text()), 0)


@pytest.mark.parametrize("tmpdir", ["full", None])
def test_the_disk_check_measures_exec_actions_temp_root_whatever_python_picked(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, tmpdir: str | None
) -> None:
    full = str(tmp_path / "full") if tmpdir else "/tmp"
    if tmpdir:
        monkeypatch.setenv("TMPDIR", full)
    else:
        monkeypatch.delenv("TMPDIR", raising=False)
    monkeypatch.setattr(tempfile, "tempdir", str(tmp_path / "python"))
    monkeypatch.delenv("HOLBUILD_CACHE", raising=False)
    monkeypatch.setattr(telemetry_module, "free_bytes", lambda path: GIB if path == full else 100 * GIB)

    assert runner.disk_shortfall() == f"{full} has 1024 MiB free, below {DISK_FLOOR // 2**20} MiB"


def test_worker_waits_for_memory_and_says_so_once(
    host: Host, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setattr(runner, "MEMORY_POLL_SECONDS", 0.05)
    host.available(10 * GIB)
    host.lease(3 * GIB)
    waiter = threading.Thread(target=runner.wait_for_memory, args=(str(host.dir), 3 * GIB), daemon=True)
    waiter.start()
    time.sleep(0.5)
    assert waiter.is_alive()

    host.available(20 * GIB)
    waiter.join(timeout=10)

    assert not waiter.is_alive()
    assert capsys.readouterr().err.count("waiting for memory before claiming") == 1


def test_a_worker_waiting_for_memory_reports_as_it_starts_and_while_it_waits(
    host: Host, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(runner, "MEMORY_POLL_SECONDS", 0.05)
    monkeypatch.setattr(runner, "MEMORY_REPORT_SECONDS", 0.3)
    host.available(10 * GIB)
    host.lease(3 * GIB)
    calls: list[float] = []
    args = (str(host.dir), 3 * GIB)
    waiter = threading.Thread(
        target=runner.wait_for_memory, args=args, kwargs={"while_waiting": lambda: calls.append(time.monotonic())},
        daemon=True,
    )
    waiter.start()
    time.sleep(1)
    host.available(20 * GIB)
    waiter.join(timeout=10)

    assert not waiter.is_alive()
    assert 2 <= len(calls) <= 5
    assert all(b - a >= 0.3 for a, b in itertools.pairwise(calls))


LOCKED_ELSEWHERE = (
    "import fcntl, os, sys\n"
    "fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT)\n"
    "try:\n"
    "    fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
    "except OSError:\n"
    "    print('held')\n"
    "else:\n"
    "    print('free')\n"
)


def legacy_lock_state(cache: Path) -> str:
    lock = cache / "action-locks" / "legacy-manifests.lock"
    return subprocess.run(
        ["python3", "-c", LOCKED_ELSEWHERE, str(lock)], check=True, capture_output=True, text=True
    ).stdout.strip()


def generation(cache: Path) -> str:
    try:
        return (cache / "action-locks" / "manifests.generation").read_text()
    except FileNotFoundError:
        return ""


def wait_for_free_legacy_lock(cache: Path) -> None:
    deadline = time.monotonic() + 10
    while legacy_lock_state(cache) == "held" and time.monotonic() < deadline:
        time.sleep(0.05)
    assert legacy_lock_state(cache) == "free"


def test_an_older_release_runs_under_the_legacy_manifests_lock_with_the_generation_bumped_around_it(
    tmp_path: Path, capsys: pytest.CaptureFixture[str],
) -> None:
    cache = tmp_path / "cache"
    (cache / "action-locks").mkdir(parents=True)
    legacy = runner.LegacyManifests()
    env = {"HOLBUILD_CACHE": str(cache)}

    newer = legacy.spawn("0.15.53", ["sleep", "60"], env=env)
    assert generation(cache) == "" and legacy_lock_state(cache) == "free"
    first = legacy.spawn("0.15.52", ["sleep", "60"], env=env)
    started = generation(cache)
    assert started != "" and legacy_lock_state(cache) == "held"
    second = legacy.spawn("0.14.92", ["sleep", "60"], env=env)
    assert generation(cache) == started
    for process in (newer, first):
        process.kill()
        process.wait()
    assert legacy_lock_state(cache) == "held"  # until the last older release exits, whoever reaps it
    second.kill()
    second.wait()
    wait_for_free_legacy_lock(cache)
    assert generation(cache) not in ("", started)
    assert capsys.readouterr().err.splitlines() == [
        "cone records: generation bumped before holbuild 0.15.52 started",
        "cone records: generation bumped after the last older release exited",
    ]


def test_a_worker_start_without_cone_records_retires_every_cone_record_on_its_host(tmp_path: Path) -> None:
    cache = tmp_path / "cache"
    legacy = runner.LegacyManifests()
    legacy.retire_records(str(cache))
    first = generation(cache)
    legacy.retire_records(str(cache))
    assert first != "" and generation(cache) not in ("", first)
    assert legacy_lock_state(cache) == "free" and legacy.records(str(cache))


def test_a_failed_generation_bump_keeps_cone_records_off_until_one_succeeds(
    tmp_path: Path, capsys: pytest.CaptureFixture[str],
) -> None:
    cache = tmp_path / "cache"
    blocked = cache / "action-locks" / "manifests.generation"
    blocked.mkdir(parents=True)  # os.replace onto a directory fails, as a write to a full disk would
    legacy = runner.LegacyManifests()

    legacy.retire_records(str(cache))
    assert legacy_lock_state(cache) == "held" and not legacy.records(str(cache))
    assert "generation bumped" not in capsys.readouterr().err
    blocked.rmdir()
    assert legacy.records(str(cache))
    assert capsys.readouterr().err == "cone records: generation bumped as a worker without cone records started\n"
    assert legacy_lock_state(cache) == "free" and generation(cache) != ""


def test_an_older_release_is_not_started_while_the_legacy_manifests_lock_cant_be_held(tmp_path: Path) -> None:
    cache = tmp_path / "cache"
    (cache / "action-locks" / "legacy-manifests.lock").mkdir(parents=True)
    started = tmp_path / "started"

    with pytest.raises(IsADirectoryError):
        runner.LegacyManifests().spawn("0.15.0", ["touch", str(started)], env={**os.environ, "HOLBUILD_CACHE": str(cache)})
    assert not started.exists()


def test_a_bump_with_no_space_for_a_new_token_drops_the_old_one(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    cache = tmp_path / "cache"
    (cache / "action-locks").mkdir(parents=True)
    (cache / "action-locks" / "manifests.generation").write_text("old")

    def full(*_args: str, **_kwargs: str | bool) -> NoReturn:
        raise OSError(errno.ENOSPC, "No space left on device")

    monkeypatch.setattr(runner.tempfile, "NamedTemporaryFile", full)
    legacy = runner.LegacyManifests()
    legacy.retire_records(str(cache))

    assert not (cache / "action-locks" / "manifests.generation").exists()
    assert legacy.records(None) and legacy_lock_state(cache) == "free"


def test_an_older_release_is_not_started_while_its_generation_bump_fails(tmp_path: Path) -> None:
    cache = tmp_path / "cache"
    (cache / "action-locks" / "manifests.generation").mkdir(parents=True)
    started = tmp_path / "started"

    with pytest.raises(OSError, match="manifest generation"):
        runner.LegacyManifests().spawn("0.15.0", ["touch", str(started)], env={**os.environ, "HOLBUILD_CACHE": str(cache)})
    assert not started.exists() and legacy_lock_state(cache) == "held"


def test_the_legacy_manifests_lock_is_held_until_an_older_releases_whole_session_exits(tmp_path: Path) -> None:
    cache = tmp_path / "cache"
    gate = tmp_path / "gate"
    os.mkfifo(gate)
    legacy = runner.LegacyManifests()

    process = legacy.spawn(
        "0.15.0", ["sh", "-c", f"cat {gate} > /dev/null & exit 0"], env={**os.environ, "HOLBUILD_CACHE": str(cache)},
    )
    process.wait()
    assert legacy_lock_state(cache) == "held"
    before = generation(cache)
    with open(gate, "w"):
        pass
    wait_for_free_legacy_lock(cache)
    assert generation(cache) != before


def test_a_cache_sweep_by_an_older_release_runs_under_the_legacy_manifests_lock(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    cache = tmp_path / "cache"
    executable = tmp_path / "baked" / "v0.15.0" / "bin" / "holbuild"
    executable.parent.mkdir(parents=True)
    executable.write_text(
        "#!/bin/sh\n"
        f"python3 -c \"$HOLBUILD_LOCKED\" {cache}/action-locks/legacy-manifests.lock > {tmp_path}/state\n"
        f"cat {cache}/action-locks/manifests.generation > {tmp_path}/generation\n"
    )
    executable.chmod(0o755)
    monkeypatch.setenv("HOLBUILD_CACHE", str(cache))
    monkeypatch.setenv("HOLBUILD_LOCKED", LOCKED_ELSEWHERE)

    runner.sweep_cache(Releases(str(tmp_path / "built"), "unused", "", None, baked_root=str(tmp_path / "baked")), 200)

    assert (tmp_path / "state").read_text().strip() == "held"
    assert (tmp_path / "generation").read_text() != ""
    wait_for_free_legacy_lock(cache)
    assert generation(cache) not in ("", (tmp_path / "generation").read_text())
