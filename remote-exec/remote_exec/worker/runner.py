import argparse
import contextlib
import errno
import fcntl
import hashlib
import os
import random
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from collections.abc import Callable, Iterator, Sequence
from dataclasses import dataclass, replace
from typing import Any

from remote_exec.formats import (
    DISK_FLOOR,
    POST_RESULT_SECONDS,
    AheadParent,
    DepsHeapReport,
    ProofSource,
    parse_deps_heap_report,
    parse_result,
    sanitize_detail,
)
from remote_exec.memory_shadow import StartSample

from . import lifecycle, telemetry
from .admission import AdmissionShadow, AdmissionWait
from .client import COMPLETE_RETRY_DELAYS, COORDINATOR_ERRORS, Claim, Coordinator
from .directory_watch import IN_CREATE, IN_MOVED_TO, DirectoryWatch
from .lifecycle import Drain, DrainStopped, stop_group
from .preparation import PreparationQueue, PreparationSource
from .preparation_trace import WorkerTrace, now_us
from .protection import Protection
from .releases import RELEASE, CacheUnavailable, MissingSpec, Releases, SpecHead, Unreleased, exec_action_env
from .telemetry import ANON_HEADROOM_MIB, MIB, ActionMemory, ExecSpans, HostMemory, Phases


MIN_AHEAD_RELEASE = (0, 14, 26)
MIN_SWEEP_ONLY_RELEASE = (0, 14, 60)
MIN_FREE_FLOOR_RELEASE = (0, 14, 57)
MIN_PIPELINE_RELEASE = (0, 14, 75)
MIN_SHARE_DEPS_HEAP_RELEASE = (0, 14, 99)
MIN_SPEC_FILE_RELEASE = (0, 15, 27)
MIN_LAST_HOST_RELEASE = (0, 15, 32)
MIN_CHECKOUT_RELEASE = (0, 15, 34)
MIN_ANSWER_BEFORE_UPLOAD_RELEASE = (0, 15, 41)
MIN_CONE_RECORD_RELEASE = (0, 15, 53)
MIN_INLINE_RELEASE = (0, 15, 55)
MIN_PROBE_LEASE_RELEASE = (0, 15, 71)
DRAINING = "the worker is draining"
DEFAULT_MAX_HEAP_MB = 12000
CACHE_MIN_FREE_GB = 16
WRITER_ROOT_PREFIX = "module-writer-"
MEMORY_POLL_SECONDS = 2
MEMORY_REPORT_SECONDS = 10
DISK_POLL_SECONDS = 10
CHECKPOINT_PUBLISH_SECONDS = 15
DRAIN_CHECKPOINT_PUBLISH_SECONDS = 8
POLL_SECONDS = 0.1
# Jitter keeps workers from retrying in step during a coordinator outage.
HEARTBEAT_RETRY_SECONDS = 5.0


class Lease:
    """Renew the lease through result posting and enable protection alongside the spec read."""

    def __init__(
        self, coordinator: Coordinator, token: str, lease_s: float, protection: Protection,
        *, claimed: float | None = None, report_busy_drain: Callable[[], None] | None = None,
        renew: Callable[[bool], bool] | None = None,
    ) -> None:
        self.coordinator = coordinator
        self.report_busy_drain = report_busy_drain
        self.token = token
        self.renew = renew
        self.lease_s = lease_s
        self.interval = max(1.0, lease_s / 3)
        # Measure expiry from the request send time to allow for time spent in transit.
        self.expires = (time.monotonic() if claimed is None else claimed) + lease_s
        self.protection = protection
        self.lost = threading.Event()
        self.completing = threading.Event()  # the result is being posted: a stale lease no longer stops anything
        self.checking = threading.Lock()
        self.renewals_done = threading.Event()
        self.finished = threading.Event()
        self.refused = False  # ECS refused to protect the task for the action: it is being scaled in or replaced
        self.memory: ActionMemory | None = None  # exec-action's, once it started
        self.admission: AdmissionShadow | None = None
        self.start_sample: StartSample | None = None
        self.spec_head: SpecHead | None = None
        self.enabled = threading.Event()  # the enable at the lease's start has its answer: ``refused`` is final
        self.deps_heap: DepsHeapReport | None = None  # exec-action's newest report, sent on each heartbeat
        self.thread = threading.Thread(target=self._beat, daemon=True)

    @contextlib.contextmanager
    def held(self, phases: Phases) -> Iterator["Lease"]:
        """Time lease setup and teardown. Keep protection on for the next claim."""
        with phases.timed("lease"):
            self.thread.start()
        try:
            yield self
        finally:
            self.finished.set()
            self.stop_renewing()
            if self.admission is not None:
                self.admission.lost = self.lost.is_set()
                self.admission.emit()
            with phases.timed("lease"):
                deadline = self.coordinator.drain.deadline
                self.thread.join(timeout=None if deadline is None else max(
                    0.0, deadline + self.coordinator.drain.publish_seconds + 7 - time.monotonic()
                ))

    def stop_renewing(self) -> None:
        self.renewals_done.set()
        self.coordinator.drain.heartbeat_wake.set()

    def report_deps_heap(self, report: DepsHeapReport | None) -> None:
        # A new HOL run: say where it started without waiting for the next renewal.
        if report is not None and report != self.deps_heap:
            self.deps_heap = report
            self.coordinator.drain.heartbeat_wake.set()

    def withdraw_outline(self, outline_report: threading.Thread | None) -> None:
        if outline_report is not None:
            outline_report.join()
        self.coordinator.withdraw_outline(self.token, self.renewals_done)

    def protected(self, phases: Phases) -> bool:
        with phases.timed("lease"):
            self.enabled.wait()
        return not self.refused

    def check(self) -> bool:
        # The action checks expiry independently of a possibly blocked heartbeat.
        with self.checking:
            if not self.lost.is_set() and not self.completing.is_set() and time.monotonic() >= self.expires:
                print("lease ran out without a renewal; stopping the action", file=sys.stderr)
                self.lose()
        return self.lost.is_set()

    def _beat(self) -> None:
        if not self.coordinator.drain.stop.is_set():
            self.refused = not self.protection.set(enabled=True, timeout=5)
        self.enabled.set()
        wait = self.interval
        retry = HEARTBEAT_RETRY_SECONDS
        drain = self.coordinator.drain
        draining = delivered_drain = False
        while not self.check():
            left = self.expires - time.monotonic()
            delay = wait if left <= 0 or self.completing.is_set() else min(wait, left)
            if draining or not drain.stop.is_set():
                drain.heartbeat_wake.wait(delay)
            drain.heartbeat_wake.clear()
            if self.renewals_done.is_set():
                break
            draining = drain.stop.is_set()
            if self.check():
                break
            sent = time.monotonic()
            try:
                alive = (self.coordinator.heartbeat(self.token, draining=draining, deps_heap=self.deps_heap)
                         if self.renew is None else self.renew(draining))
            except COORDINATOR_ERRORS as error:
                wait = min(retry, self.interval) * random.uniform(0.5, 1.0)
                retry *= 2
                print(f"heartbeat failed, retrying in {wait:.1f} s: {error}", file=sys.stderr)
                continue
            if not alive:
                # A heartbeat that crossed the posted result finds its token spent: the lease ended as it should.
                if not self.completing.is_set():
                    print("lease lost; stopping the action", file=sys.stderr)
                    self.lose()
                break
            delivered_drain |= draining
            with self.checking:
                if self.lost.is_set():
                    break
                self.expires = sent + self.lease_s
            wait = self.interval
            retry = HEARTBEAT_RETRY_SECONDS
            if not self.renewals_done.is_set() and not self.coordinator.drain.stop.is_set():
                self.protection.set(enabled=True, timeout=5)

        # Completion and lease loss end renewals before the action releases its root.
        if not delivered_drain and self.report_busy_drain is not None:
            while True:
                drain.heartbeat_wake.clear()
                if self.finished.is_set():
                    break
                if drain.stop.is_set():
                    try:
                        self.report_busy_drain()
                    except COORDINATOR_ERRORS as error:
                        print(f"reporting the busy drain failed: {error}", file=sys.stderr)
                    break
                drain.heartbeat_wake.wait()

    def lose(self) -> None:
        self.lost.set()
        self.stop_renewing()
        self.coordinator.drain.wake.set()


def _kill_timer(process: subprocess.Popen[Any], delay: float) -> threading.Timer:
    timer = threading.Timer(delay, lifecycle.kill_group, (process,))
    timer.daemon = True
    timer.start()
    return timer


def _wait_or_stop(process: subprocess.Popen[Any], memory: ActionMemory) -> None:
    if memory.detail is None:
        stop_group(process)
    else:
        process.wait()


def released(lock: str) -> bool:
    """The next action needs this lock. Releases before 0.14.94 hold it until exit."""
    try:
        fd = os.open(lock, os.O_RDWR)
    except OSError:
        return False
    try:
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return False
    finally:
        os.close(fd)
    return True


class LegacyManifests:
    """Keep cone records unused while a release that replaces manifests without bumping their generation runs.

    While such a process or the rest of its session runs, and until the generation bump owed as the first one starts,
    after the last one exits and as a worker without cone records starts succeeds, the worker holds a shared lock on the cache's
    legacy-manifests.lock. A bump with no space for a new token removes the old one; one that can't do either is
    retried before the next action and the next older release, which isn't started until it succeeds. One descriptor per process, since closing
    any other descriptor of the file would drop the process's lock.
    """

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.running = 0
        self.owed: str | None = None
        self.fd: int | None = None

    @staticmethod
    def _bump(locks: str, cause: str) -> None:
        fd = os.open(os.path.join(locks, "manifests.lock"), os.O_RDWR | os.O_CREAT, 0o666)
        try:
            fcntl.lockf(fd, fcntl.LOCK_EX)
            generation = os.path.join(locks, "manifests.generation")
            try:
                # Removed on the way out unless the replace took it.
                with tempfile.NamedTemporaryFile("w", dir=locks, prefix=".generation-", delete_on_close=False) as file:
                    file.write(os.urandom(16).hex())
                    file.close()
                    os.replace(file.name, generation)
            except OSError:
                # With no space for a new token, dropping the old one leaves readers unsettled.
                with contextlib.suppress(FileNotFoundError):
                    os.remove(generation)
        finally:
            os.close(fd)
        print(f"cone records: generation bumped {cause}", file=sys.stderr)

    def _hold(self, locks: str) -> None:
        if self.fd is not None:
            return
        os.makedirs(locks, exist_ok=True)
        fd = os.open(os.path.join(locks, "legacy-manifests.lock"), os.O_RDWR | os.O_CREAT, 0o666)
        try:
            fcntl.lockf(fd, fcntl.LOCK_SH)
        except BaseException:
            os.close(fd)
            raise
        self.fd = fd

    def _settle(self, locks: str) -> None:
        if self.owed:
            try:
                self._bump(locks, self.owed)
                self.owed = None
            except OSError as error:
                print(f"cone records stay off: {error}", file=sys.stderr)
        if self.running == 0 and self.owed is None and self.fd is not None:
            os.close(self.fd)
            self.fd = None

    def retire_records(self, cache: str) -> None:
        """Bump the generation as a worker without cone records starts: an earlier worker without this guard, such as
        a rollback's, may have run older releases, and records come back on only after such a start."""
        locks = os.path.join(cache, "action-locks")
        with self.lock:
            self.owed = "as a worker without cone records started"
            try:
                self._hold(locks)
            except OSError as error:
                print(f"not holding the legacy manifests lock: {error}", file=sys.stderr)
            self._settle(locks)

    def records(self, cache: str | None) -> bool:
        """Whether an action may use cone records: no generation bump is owed, once one more try is made."""
        with self.lock:
            if cache:
                self._settle(os.path.join(cache, "action-locks"))
            return self.owed is None

    def _leave(self, locks: str) -> None:
        with self.lock:
            self.running -= 1
            if self.running == 0:
                self.owed = "after the last older release exited"
            self._settle(locks)

    def _leave_after(self, process: subprocess.Popen[Any], locks: str) -> None:
        process.wait()
        # The rest of its session, such as an older GC's batched removal, can still change manifests.
        with contextlib.suppress(ProcessLookupError):
            while True:
                os.killpg(process.pid, 0)
                time.sleep(0.05)
        self._leave(locks)

    def spawn(
        self, version: str, command: list[str], *, env: dict[str, str], stdout: int | None = None,
        starting: Callable[[], contextlib.AbstractContextManager[telemetry.PendingStart | None]] = contextlib.nullcontext,
    ) -> subprocess.Popen[Any]:
        """Start holbuild in a session of its own; an older release only once the legacy manifests lock is held and
        the generation changed."""
        def launch() -> subprocess.Popen[Any]:
            process = None
            try:
                with starting() as pending:
                    process = subprocess.Popen(command, env=env, stdout=stdout, start_new_session=True)
                    if pending is not None:
                        pending.track(process)
                    return process
            except BaseException:
                if process is not None:
                    stop_group(process)
                raise

        cache = env.get("HOLBUILD_CACHE")
        if not cache or tuple(map(int, version.split("."))) >= MIN_CONE_RECORD_RELEASE:
            return launch()
        locks = os.path.join(cache, "action-locks")
        with self.lock:
            self._hold(locks)
            if self.running == 0:
                # a worker killed before the last one's exit leaves no records of before it valid
                self.owed = f"before holbuild {version} started"
            self.running += 1
            self._settle(locks)
            if self.owed:
                self.running -= 1
                raise OSError(f"not starting holbuild {version}: the manifest generation can't be changed")
        try:
            process = launch()
        except BaseException:
            self._leave(locks)
            raise
        threading.Thread(target=self._leave_after, args=(process, locks), daemon=True).start()
        return process


LEGACY_MANIFESTS = LegacyManifests()


@dataclass
class _PostResult:
    process: subprocess.Popen[bytes]
    thread: threading.Thread
    stop: threading.Event


class Reaper:
    """Own the sweep, module writer and sampler once exec-action releases its action root."""

    def __init__(self, drain: Drain, lock: str) -> None:
        self.drain = drain
        self.lock = lock
        self.running: _PostResult | None = None
        self._finishing: list[threading.Thread] = []

    def hand(
        self,
        process: subprocess.Popen[bytes],
        deadline: float,
        theory: str,
        memory: ActionMemory,
        cleanup: Callable[[], None] | None = None,
    ) -> None:
        self._finishing = [thread for thread in self._finishing if thread.is_alive()]
        if self.running is not None:
            if self.running.process.poll() is None:
                # The action root is free. Keep the admitted tail and prevent a waiter on post-result.lock.
                lifecycle.kill_group(process)
                print(f"{theory}: skipping post-result work while the previous action is still running",
                      file=sys.stderr, flush=True)
                thread = threading.Thread(target=self._finish_killed, args=(process, memory, cleanup), daemon=True)
                thread.start()
                self._finishing.append(thread)
                return
            self.running.stop.set()
            self._finishing.append(self.running.thread)
        stop = threading.Event()
        thread = threading.Thread(target=self._reap, args=(process, deadline, theory, stop, memory, cleanup), daemon=True)
        thread.start()
        self.running = _PostResult(process, thread, stop)

    def busy(self) -> bool:
        return self.running is not None and self.running.thread.is_alive()

    def stop(self) -> None:
        if self.running is not None:
            self.running.stop.set()
            self.running.thread.join()
            self.running = None
        for thread in self._finishing:
            thread.join()
        self._finishing.clear()

    @staticmethod
    def _finish_killed(
        process: subprocess.Popen[bytes], memory: ActionMemory, cleanup: Callable[[], None] | None,
    ) -> None:
        try:
            memory.stop()
            process.wait()
        finally:
            if cleanup is not None:
                cleanup()

    def _reap(
        self, process: subprocess.Popen[bytes], deadline: float, theory: str, stop: threading.Event,
        memory: ActionMemory, cleanup: Callable[[], None] | None,
    ) -> None:
        hard_stop = None
        try:
            try:
                # Enforce the deadline even while stop_group waits for exit.
                hard_stop = _kill_timer(process, max(0.0, deadline - time.monotonic()))
            except RuntimeError as error:
                print(f"{theory}: stopping post-result work without a deadline timer: {error}",
                      file=sys.stderr, flush=True)
                lifecycle.kill_group(process)
                process.wait()
                return
            while process.poll() is None and not self.drain.stop.is_set() and time.monotonic() < deadline:
                if stop.wait(min(POLL_SECONDS, max(0.0, deadline - time.monotonic()))):
                    break
            if process.poll() is None:
                print(f"{theory}: stopping exec-action's work after its result", file=sys.stderr, flush=True)
            _wait_or_stop(process, memory)
        finally:
            if hard_stop is not None:
                hard_stop.cancel()
            try:
                memory.stop()
            finally:
                if cleanup is not None:
                    cleanup()
        print(f"{theory}: exit {process.returncode} after the result", file=sys.stderr, flush=True)


class ResultWake:
    """Wake on result, outline or exit. The caller checks once after start for earlier events."""

    @classmethod
    def start(cls, directory: str, process: subprocess.Popen[Any], wake: threading.Event) -> "ResultWake | None":
        try:
            inotify = DirectoryWatch(directory, IN_CREATE | IN_MOVED_TO)
        except (AttributeError, OSError):
            return None
        try:
            pidfd = os.pidfd_open(process.pid)
        except (AttributeError, OSError):
            inotify.close()
            return None
        try:
            return cls(inotify, pidfd, wake)
        except (OSError, RuntimeError):
            inotify.close()
            os.close(pidfd)
            return None

    def __init__(self, inotify: DirectoryWatch, pidfd: int, wake: threading.Event) -> None:
        self.inotify = inotify
        self.pidfd = pidfd
        self.wake = wake
        # Closing the write end stops the thread.
        self.stop_read, self.stop_write = os.pipe()
        self.thread = threading.Thread(target=self._watch, daemon=True)
        try:
            self.thread.start()
        except RuntimeError:
            os.close(self.stop_read)
            os.close(self.stop_write)
            raise

    def close(self) -> None:
        os.close(self.stop_write)
        self.thread.join()

    def _watch(self) -> None:
        poller = select.poll()
        for fd in (self.inotify.fd, self.pidfd, self.stop_read):
            poller.register(fd, select.POLLIN)
        try:
            while True:
                ready = {fd for fd, _ in poller.poll()}
                if self.stop_read in ready:
                    return
                if self.inotify.fd in ready:
                    for _ in self.inotify.read():
                        pass
                    self.wake.set()
                if self.pidfd in ready:
                    self.wake.set()
                    return
        finally:
            self.inotify.close()
            os.close(self.pidfd)
            os.close(self.stop_read)


def effective_max_heap(args: argparse.Namespace, max_heap_mb: int | None) -> int:
    return args.max_heap if max_heap_mb is None else max_heap_mb


def declined_record(spec_sha256: str) -> str:
    return failed_record(spec_sha256, "declined", "ECS refused scale-in protection: the task is being scaled in")


def failed_record(spec_sha256: str, failure: str, detail: str | None = None, *, memory_cause: str | None = None) -> str:
    record = f"holbuild-action-result-v1\nspec={spec_sha256}\ninput-key=\nstatus=failed\nfailure={failure}\n"
    if memory_cause is not None:
        record += f"memory-cause={memory_cause}\n"
    return record if detail is None else f"{record}detail={sanitize_detail(detail)}\n"


def recordless_failure(returncode: int, draining: bool) -> tuple[str, str] | None:
    if draining:
        return "unavailable", f"the worker drained; exec-action exited {returncode} without a result"
    for stop in (signal.SIGTERM, signal.SIGINT):
        if returncode in (-stop, 128 + stop):
            return "unavailable", f"exec-action was stopped by {stop.name} without a result"
    if returncode in (-signal.SIGKILL, 128 + signal.SIGKILL):
        return "memory", "exec-action was killed by SIGKILL without a result, as by the kernel's OOM killer"
    return None


def exec_action_command(
    args: argparse.Namespace, holbuild: str, version: str, spec: str, result: str, max_heap_mb: int | None,
    ahead_parents: Sequence[AheadParent], *, pipeline: bool = False, last_host: bool = False,
    spec_file: str | None = None, checkout: str | None = None, cone_records: bool = False,
    blob_files: Sequence[str] = (), scan_frames: bool = False,
) -> list[str]:
    release = tuple(map(int, version.split(".")))
    command = [holbuild, "--remote-cache", args.remote_cache]
    command += ["--max-heap", str(effective_max_heap(args, max_heap_mb))]
    if args.cooperate_dir is not None:
        command += ["--cooperate-dir", args.cooperate_dir]
    command += ["exec-action", spec, "--cache-limit-gb", str(args.cache_limit_gb)]
    if release >= MIN_FREE_FLOOR_RELEASE:
        command += ["--cache-min-free-gb", str(args.cache_min_free_gb)]
    command += ["--result", result]
    if scan_frames:
        command.append("--scan-frames")
    if spec_file is not None:
        command += ["--spec-file", spec_file]
    if args.share_heaps:
        command.append("--share-heaps")
    if args.share_deps_heap and release >= MIN_SHARE_DEPS_HEAP_RELEASE:
        command.append("--share-deps-heap")
    if pipeline and release >= MIN_PIPELINE_RELEASE:
        command.append("--pipeline")
    if last_host and release >= MIN_LAST_HOST_RELEASE:
        command.append("--last-host")
    if checkout is not None and release >= MIN_CHECKOUT_RELEASE:
        command += ["--checkout", checkout]
    if not args.upload_before_result and release >= MIN_ANSWER_BEFORE_UPLOAD_RELEASE:
        command.append("--answer-before-upload")
    if cone_records and release >= MIN_CONE_RECORD_RELEASE:
        command.append("--cone-records")
    if release >= MIN_INLINE_RELEASE:
        for blob_file in blob_files:
            command += ["--blob-file", blob_file]
        command.append("--inline-log")
    for parent in ahead_parents:
        command += ["--ahead-parent", f"{parent.input_key}:{parent.spec_sha256}"]
    if ahead_parents and args.ahead_wait_seconds is not None:
        command += ["--ahead-wait-seconds", str(args.ahead_wait_seconds)]
    return command


def read_published(result: str) -> bool | None:
    try:
        with open(result + ".published") as file:
            return file.read().strip() == "ok"
    except FileNotFoundError:
        return None


def read_deps_heap(result: str) -> DepsHeapReport | None:
    try:
        with open(result + ".deps-heap") as file:
            return parse_deps_heap_report(file.read())
    except FileNotFoundError:
        return None


def read_result(path: str) -> str | None:
    try:
        with open(path) as file:
            return file.read() or None
    except FileNotFoundError:
        return None


@dataclass(frozen=True)
class _ActionExecution:
    record: str | None
    preparation: PreparationSource | None = None

    @classmethod
    def from_watched_result(cls, result_path: str, record: str | None, reported: str | None) -> "_ActionExecution":
        # A late result reported during pending publication has no return record.
        proof_record = record or reported
        if proof_record is None:
            return cls(record)
        source = PreparationSource.from_result(result_path)
        if source is None:
            return cls(record)
        receipt = parse_result(proof_record)
        if receipt.proof_source is not None and (receipt.proof_source.file, receipt.proof_attempt) == (
            source.file, source.attempt,
        ):
            return cls(record, source)
        return cls(record)


def execute(
    args: argparse.Namespace,
    releases: Releases,
    lease: Lease,
    claim: Claim,
    phases: Phases,
    report: Callable[[str], None],
    *,
    reaper: Reaper | None = None,
) -> _ActionExecution:
    """Report a result as soon as it arrives, even if exec-action stays alive.
    A record written while stopping for a lost lease still reports its log.
    """
    spec = claim.spec_sha256
    drain = releases.drain
    drain.publish_seconds = 0.0
    if drain.stop.is_set():
        return _ActionExecution(failed_record(spec, "unavailable", DRAINING))
    try:
        with phases.timed("release"):
            head = releases.read_spec(spec, claim.inline)
            lease.spec_head = head
            version = head.version
            if drain.stop.is_set():
                return _ActionExecution(failed_record(spec, "unavailable", DRAINING))
            if claim.ahead_parents and RELEASE.fullmatch(version) and tuple(map(int, version.split("."))) < MIN_AHEAD_RELEASE:
                return _ActionExecution(
                    failed_record(spec, "ahead-abandoned", f"holbuild {version} predates loading ahead")
                )
            holbuild = releases.holbuild(version)
    except DrainStopped:
        return _ActionExecution(failed_record(spec, "unavailable", DRAINING))
    except Unreleased as error:
        print(f"refusing {spec}: {error}", file=sys.stderr)
        return _ActionExecution(failed_record(spec, "spec-rejected", f"the worker refuses the action: {error}"))
    if not lease.protected(phases):
        return _ActionExecution(declined_record(spec))
    if lease.check():
        return _ActionExecution(None)
    if drain.stop.is_set():
        return _ActionExecution(failed_record(spec, "unavailable", DRAINING))
    cooperate_dir = None if args.cooperate_dir is None else os.path.realpath(args.cooperate_dir)
    admission = None if args.checks_only or cooperate_dir is None else AdmissionWait(
        cooperate_dir, telemetry.child_charge(args.max_heap), claim, args.name,
    )
    cleanup = contextlib.closing(admission) if admission is not None else contextlib.nullcontext()
    with tempfile.TemporaryDirectory() as scratch, cleanup:
        try:
            with telemetry.legacy_preparation_wait(version, cooperate_dir, drain):
                action = _start_action(args, releases, lease, claim, holbuild, head, scratch, cooperate_dir, admission)
                reported: str | None = None

                def report_result(record: str) -> None:
                    nonlocal reported
                    reported = record
                    report(record)

                record = _watch_action(
                    action, scratch, drain, lease, claim, phases, report_result, reaper=reaper, admission=admission,
                )
                return _ActionExecution.from_watched_result(action.result, record, reported)
        except DrainStopped:
            return _ActionExecution(failed_record(spec, "unavailable", DRAINING))
        except _CheckMemoryRefused as refusal:
            return _ActionExecution(failed_record(spec, "memory_refused", str(refusal)))


class _CheckMemoryRefused(Exception):
    pass


@dataclass
class _StartedAction:
    process: subprocess.Popen[Any]
    memory: ActionMemory
    result: str
    stepped: float
    cooperate_dir: str | None


def _start_action(
    args: argparse.Namespace, releases: Releases, lease: Lease, claim: Claim,
    holbuild: str, head: SpecHead, scratch: str, cooperate_dir: str | None, admission: AdmissionWait | None,
) -> _StartedAction:
    spec = claim.spec_sha256
    version = head.version
    release = tuple(map(int, version.split(".")))
    result = os.path.join(scratch, "result")
    # A corrupt body must go through exec-action's normal spec fetch and retry.
    spec_file: str | None = None
    if (
        release >= MIN_SPEC_FILE_RELEASE
        and hashlib.sha256(head.text).hexdigest() == spec
    ):
        spec_file = os.path.join(scratch, "spec")
        with open(spec_file, "wb") as file:
            file.write(head.text)
    # exec-action puts these in its blob store before it looks for them in the remote cache.
    blob_files: list[str] = []
    if release >= MIN_INLINE_RELEASE:
        try:
            for blob in claim.inline:
                if blob.sha256 != spec:
                    blob_files.append(os.path.join(scratch, f"blob-{blob.sha256}"))
                    with open(blob_files[-1], "wb") as file:
                        file.write(bytes.fromhex(blob.hex))
        except OSError as error:
            print(f"exec-action fetches the inline files from the remote cache: {error}", file=sys.stderr)
            blob_files = []
    max_heap_mb = claim.max_heap_mb
    heap_mb = effective_max_heap(args, max_heap_mb) or args.max_heap or DEFAULT_MAX_HEAP_MB
    stepped = time.monotonic()
    env = exec_action_env(version=version, discovery_config=releases.discovery_config)
    env["HOLBUILD_REMOTE_PREPARATION_TRACE"] = claim.attempt_token
    if args.checks_only and cooperate_dir is not None:
        telemetry.check_preparation_env(env)
    if claim.trace is not None and claim.trace.recheck:
        env["HOLBUILD_REMOTE_PREPARATION_RECHECK"] = "1"
    if release >= MIN_PROBE_LEASE_RELEASE:
        env["HOLBUILD_PROBE_LEASE"] = claim.attempt_token
    else:
        env.pop("HOLBUILD_PROBE_LEASE", None)

    @contextlib.contextmanager
    def starting() -> Iterator[telemetry.PendingStart | None]:
        if args.checks_only and cooperate_dir is not None:
            with telemetry.CheckMemory(cooperate_dir).reserve(attempt=claim.attempt_token) as pending:
                if pending.available is not None:
                    lease.start_sample = StartSample(pending.available, time.monotonic())
                if pending.refusal is not None:
                    raise _CheckMemoryRefused(pending.refusal)
                yield pending
        else:
            with contextlib.suppress(OSError):
                available = HostMemory.read(None).available
                if available is not None:
                    lease.start_sample = StartSample(available, time.monotonic())
            if admission is not None:
                admission.before_spawn()
            yield None
            if admission is not None:
                admission.spawned(time.monotonic())
                lease.admission = admission.shadow

    process = LEGACY_MANIFESTS.spawn(
        version,
        exec_action_command(
            args, holbuild, version, spec, result, max_heap_mb, claim.ahead_parents,
            pipeline=claim.pipeline, last_host=claim.last_host, spec_file=spec_file,
            checkout=claim.checkout, blob_files=blob_files, scan_frames=head.scan_failures,
            cone_records=LEGACY_MANIFESTS.records(env.get("HOLBUILD_CACHE")) and args.cone_records,
        ),
        env=env, starting=starting,
    )
    try:
        memory = lease.memory = telemetry.ActionMemory(process, heap_mb + ANON_HEADROOM_MIB, claim.theory)
    except BaseException:
        stop_group(process)
        raise
    return _StartedAction(process, memory, result, stepped, cooperate_dir)


def _post_scan_frames(result: str, seq: int, lease: Lease, claim: Claim, memory: ActionMemory) -> int | None:
    drain = lease.coordinator.drain
    while not lease.check() and memory.detail is None and drain.remaining() > 0:
        path = f"{result}.scan-{seq}"
        try:
            with open(path, "rb") as file:
                tag, source, deps, content = file.read().split(b"\t", 3)
        except FileNotFoundError:
            break
        if tag == b"edit-failure":
            kind = "edit-failure"
        elif tag == b"edit-point-ready":
            kind = "edit-point-ready"
        else:
            raise ValueError("invalid build scan frame")
        proof_source = ProofSource(source.decode("ascii"), deps.decode("ascii"))
        retry = 0
        retry_at = 0.0
        while not lease.check() and memory.detail is None and drain.remaining() > 0:
            if retry_at > 0:
                drain.wake.clear()
                if os.path.exists(result) or memory.process.poll() is not None or drain.stop.is_set():
                    return None
                delay = retry_at - time.monotonic()
                if delay > 0:
                    drain.wake.wait(min(delay, drain.remaining(), POLL_SECONDS))
                    continue
            timeout = min(5.0, lease.expires - time.monotonic(), drain.remaining())
            if timeout <= 0:
                continue
            try:
                status = lease.coordinator.build_frame(claim, seq, proof_source, kind, content, timeout)
            except COORDINATOR_ERRORS as error:
                if os.path.exists(result) or memory.process.poll() is not None:
                    print(f"build scan frame {seq} could not be posted ({error}); reporting the result",
                          file=sys.stderr)
                    return None
                retry_at = time.monotonic() + COMPLETE_RETRY_DELAYS[retry]
                retry = min(retry + 1, len(COMPLETE_RETRY_DELAYS) - 1)
                print(f"build scan frame {seq} could not be posted ({error}), retrying", file=sys.stderr)
                continue
            if status == 409:
                lease.lose()
                return None
            if status != 200:
                print(f"coordinator refused build scan frame {seq}: HTTP {status}; abandoning progress",
                      file=sys.stderr)
                return None
            seq += 1
            break
    return seq


def _watch_action(
    action: _StartedAction, scratch: str, drain: Drain, lease: Lease, claim: Claim,
    phases: Phases, report: Callable[[str], None], *, reaper: Reaper | None, admission: AdmissionWait | None,
) -> str | None:
    process, memory, result = action.process, action.memory, action.result
    cooperate_dir, stepped = action.cooperate_dir, action.stepped
    spans = ExecSpans()
    theory = claim.theory
    waker = ResultWake.start(scratch, process, drain.wake)
    drained_out = lost = handed = False
    refusal: str | None = None
    reported: str | None = None
    seen = after_result = 0.0
    # Posting may retry while the lease holds. The kill timer bounds the child separately.
    hard_stop: threading.Timer | None = None
    outline = result + ".outline"
    outline_withdrawn = result + ".outline-withdrawn"
    outline_report: threading.Thread | None = None
    withdrawal_started = False
    # Pending keeps the action lock and the coordinator's host hold until the upload ends.
    pending = told_published = False
    scan_seq = 0 if lease.spec_head is not None and lease.spec_head.scan_failures else None

    try:
        while True:
            # Clear before checking exit and files so concurrent events wake the next wait.
            drain.wake.clear()
            if pending and not told_published and (ok := read_published(result)) is not None:
                told_published = True
                _tell_published(lease, theory, seen, ok)
            published_outline = claim.pipeline and reported is None and not withdrawal_started and (
                outline_report is not None or os.path.exists(outline)
            )
            if published_outline and os.path.exists(outline_withdrawn):
                withdrawal_started = True
                threading.Thread(target=lease.withdraw_outline, args=(outline_report,), daemon=True).start()
            if scan_seq is not None and reported is None:
                scan_seq = _post_scan_frames(result, scan_seq, lease, claim, memory)
            if process.poll() is not None or memory.detail is not None:
                break
            if reported is None:
                if lease.check():
                    lost = True
                    break
                lease.report_deps_heap(read_deps_heap(result))
                if published_outline and outline_report is None and not withdrawal_started:
                    outline_report = threading.Thread(
                        target=lease.coordinator.outlined, args=(lease.token,), daemon=True,
                    )
                    outline_report.start()
                if (record := read_result(result)) is not None:
                    if scan_seq is not None:
                        scan_seq = _post_scan_frames(result, scan_seq, lease, claim, memory)
                    now = time.monotonic()
                    if cooperate_dir is None:
                        phases.add("exec", now - stepped)
                    else:
                        spans.step(now - stepped, hol=False)
                    stepped = seen = now
                    hard_stop = _kill_timer(process, POST_RESULT_SECONDS)
                    # Choose the result between samples. Keep enforcing the cap while the network call runs.
                    with memory.result_lock:
                        if memory.detail is not None:
                            break
                        reported = record
                    if admission is not None:
                        admission.close()
                    pending = "publication=pending" in record.splitlines()
                    after_result = time.monotonic()
                    report(record)
                    stepped = after_result = time.monotonic()
                    continue
            else:
                root_released = reaper is not None and released(reaper.lock)
                # The kill timer can release the lock during the probe.
                if time.monotonic() - seen >= POST_RESULT_SECONDS:
                    print(f"{theory}: exec-action still running {POST_RESULT_SECONDS:.0f} s after its result; "
                          "stopping it", file=sys.stderr, flush=True)
                    break
                if root_released:
                    handed = True
                    break
            if drain.remaining() == 0:
                drained_out = reported is None and process.poll() is None
                break
            now = time.monotonic()
            until_sample = POLL_SECONDS
            if reported is None and cooperate_dir is not None:
                until_sample = telemetry.HOL_SAMPLE_SECONDS - (now - stepped)
                if until_sample <= 0:
                    hol = telemetry.runs_hol(process.pid, cooperate_dir)
                    spans.step(now - stepped, hol=hol)
                    stepped = now
                    if admission is not None:
                        refusal = admission.observe(process.pid, now, hol=hol)
                        if refusal is not None:
                            drained_out = drain.remaining() == 0 and process.poll() is None
                            break
                    until_sample = telemetry.HOL_SAMPLE_SECONDS
            if reported is None and waker is not None:
                wait = min(drain.remaining(), max(0.0, lease.expires - now))
                if cooperate_dir is not None:
                    wait = min(wait, until_sample)
            else:
                wait = min(POLL_SECONDS, drain.remaining(), until_sample)
            drain.wake.wait(wait)
    finally:
        if admission is not None:
            admission.close()
        if waker is not None:
            waker.close()
        if hard_stop is not None:
            hard_stop.cancel()
        if not handed:
            timed_out = seen > 0 and time.monotonic() - seen >= POST_RESULT_SECONDS
            _stop_action(process, memory, drain, timed_out=timed_out)
        if pending and not told_published:
            _tell_published(lease, theory, seen, read_published(result) or False)
        if reported is not None:
            phases.add("after_result", time.monotonic() - after_result)
        elif cooperate_dir is None:
            phases.add("exec", time.monotonic() - stepped)
        if cooperate_dir is not None:
            if reported is None:
                spans.step(time.monotonic() - stepped, hol=False)
            phases.add("before_hol", spans.before_hol)
            phases.add("hol", spans.hol)
            phases.add("after_hol", spans.after_hol)
    if handed:
        assert reaper is not None
        reaper.hand(process, seen + POST_RESULT_SECONDS, theory, memory)
        return reported
    if reported is not None:
        print(f"{theory}: exit {process.returncode} after the result", file=sys.stderr, flush=True)
        return reported
    if scan_seq is not None and not lost and not drained_out:
        _post_scan_frames(result, scan_seq, lease, claim, memory)
    return _late_result(
        action, claim, drain, lease, report, lost=lost or (refusal is not None and lease.check()),
        drained_out=drained_out, refusal=refusal,
    )


def _stop_action(
    process: subprocess.Popen[Any], memory: ActionMemory, drain: Drain, *, timed_out: bool,
) -> None:
    if memory.detail is None and process.poll() is None and not timed_out:
        drain.publish_seconds = DRAIN_CHECKPOINT_PUBLISH_SECONDS
        # The driver stops HOL and flushes its record and saves. A group signal would kill them first.
        with contextlib.suppress(ProcessLookupError):
            process.send_signal(signal.SIGTERM)
        deadline = time.monotonic() + CHECKPOINT_PUBLISH_SECONDS
        while process.poll() is None:
            effective = deadline if drain.deadline is None else min(deadline, drain.deadline + drain.publish_seconds)
            remaining = effective - time.monotonic()
            if remaining <= 0:
                break
            try:
                process.wait(timeout=min(0.1, remaining))
            except subprocess.TimeoutExpired:
                pass
    try:
        _wait_or_stop(process, memory)
    finally:
        memory.stop()


def _tell_published(lease: Lease, theory: str, seen: float, ok: bool) -> None:
    when = f"{time.monotonic() - seen:.3f} s after it" if seen else "after exec-action exited"
    print(f"{theory}: upload after the result {'finished' if ok else 'failed'} {when}", file=sys.stderr, flush=True)
    lease.coordinator.published(lease.token, ok)


def _late_result(
    action: _StartedAction, claim: Claim, drain: Drain, lease: Lease,
    report: Callable[[str], None], *, lost: bool, drained_out: bool, refusal: str | None,
) -> str | None:
    spec, theory = claim.spec_sha256, claim.theory
    if action.memory.detail is not None:
        return failed_record(spec, "memory", action.memory.detail, memory_cause="worker-anon-cap")
    record = read_result(action.result)
    if drained_out:
        unavailable = failed_record(spec, "unavailable", "the worker's drain deadline passed before exec-action finished")
        lines = (record or "").splitlines()
        log = next((line for line in lines if line.startswith("log=")), None)
        if log is None:
            return unavailable
        scan_log = next((line for line in lines if line.startswith("scan-log=")), None)
        return f"{unavailable}{log}\n" + (f"{scan_log}\n" if scan_log is not None else "")
    if refusal is not None and not lost:
        failure = "unavailable"
        if record is not None:
            with contextlib.suppress(ValueError):
                failure = parse_result(record).failure
        if failure == "unavailable":
            return failed_record(spec, "memory_refused", refusal)
    returncode = action.process.returncode
    if record is None:
        if lost:
            return None
        if outcome := recordless_failure(returncode, drain.stop.is_set()):
            failure, detail = outcome
            print(f"{theory}: exec-action exited {returncode} without a result record, reporting {failure}",
                  file=sys.stderr, flush=True)
            return failed_record(spec, failure, detail, memory_cause="sigkill-unknown" if failure == "memory" else None)
        raise RuntimeError(f"exec-action exited {returncode} without a result record")
    pending = "publication=pending" in record.splitlines()
    if lost or pending:
        report(record)
        if pending:
            _tell_published(lease, theory, 0.0, read_published(action.result) or False)
    if lost:
        return None
    print(f"{theory}: exit {returncode}", file=sys.stderr, flush=True)
    return None if pending else record


def wait_for_memory(
    directory: str, charge: int, drain: Drain | None = None, *, while_waiting: Callable[[], None] | None = None,
    check_memory: telemetry.CheckMemory | None = None, trace: WorkerTrace | None = None,
) -> None:
    """Wait for local HOL admission. exec-action still reserves the charge itself."""
    waited_since: int | None = None
    admitted: HostMemory | None = None
    called = 0.0
    try:
        with telemetry.ForegroundMemoryWait(directory) as foreground, telemetry.SharedPreparationWait() as shared:
            while drain is None or not drain.stop.is_set():
                if check_memory is None:
                    sample = HostMemory.read(directory)
                    why = sample.shortfall(charge)
                    preparing = sample.preparation is not None
                else:
                    sample = None
                    preparing = shared.running()
                    why = check_memory.shortfall()
                if why is None:
                    admitted = sample
                    break
                if waited_since is None:
                    waited_since = now_us()
                    print(f"waiting for memory before claiming: {why}", file=sys.stderr, flush=True)
                if (
                    shared.request_yield(observed=preparing)
                    if check_memory is not None else foreground.request_yield(charge, observed=preparing)
                ):
                    if drain is None:
                        time.sleep(telemetry.PREPARATION_POLL_SECONDS)
                    else:
                        drain.stop.wait(telemetry.PREPARATION_POLL_SECONDS)
                    continue
                if while_waiting is not None and (not called or time.monotonic() - called >= MEMORY_REPORT_SECONDS):
                    called = time.monotonic()
                    while_waiting()
                if drain is None:
                    time.sleep(MEMORY_POLL_SECONDS)
                elif drain.stop.wait(MEMORY_POLL_SECONDS):
                    break
    finally:
        if trace is not None:
            if waited_since is not None:
                trace.memory_wait(waited_since, now_us())
            if admitted is not None and (spare := admitted.spare_for_preparation()) is not None:
                trace.memory_room(charge, spare)


def disk_shortfall() -> str | None:
    for path in telemetry.disk_paths():
        if (free := telemetry.free_bytes(path)) < DISK_FLOOR:
            return f"{path} has {free // MIB} MiB free, below {DISK_FLOOR // MIB} MiB"
    return None


def remove_entry(entry: os.DirEntry[str]) -> None:
    def writable(function: Callable[..., Any], path: str, _: BaseException) -> None:
        os.chmod(os.path.dirname(path), 0o700)
        if function in (os.open, os.scandir):
            # Retry a directory rmtree skipped because it could not open it.
            os.chmod(path, 0o700)
            shutil.rmtree(path, onexc=writable)
        else:
            function(path)

    try:
        if entry.is_dir(follow_symlinks=False):
            shutil.rmtree(entry.path, onexc=writable)
        else:
            os.unlink(entry.path)
    except OSError as error:
        print(f"cleaning {entry.path} failed: {error}", file=sys.stderr)


def remove_children(directory: str) -> None:
    try:
        entries = list(os.scandir(directory))
    except FileNotFoundError:
        return
    for entry in entries:
        remove_entry(entry)


def sweep_cache(releases: Releases, cache_limit_gb: int, cache_min_free_gb: int = CACHE_MIN_FREE_GB) -> None:
    """Sweep under the newest installed release that supports a standalone sweep."""
    if (release := releases.newest(MIN_SWEEP_ONLY_RELEASE)) is None:
        return
    version, holbuild = release
    command = [holbuild, "exec-action", "--sweep-only", "--cache-limit-gb", str(cache_limit_gb),
               "--cache-min-free-gb", str(cache_min_free_gb)]
    try:
        process = LEGACY_MANIFESTS.spawn(version, command, env=exec_action_env(version=version), stdout=2)
    except OSError as error:
        print(f"not sweeping the cache for disk space: {error}", file=sys.stderr)
        return
    try:
        with releases.drain.interruptible():
            returncode = process.wait(timeout=900)
    except subprocess.TimeoutExpired:
        print("sweeping the cache for disk space timed out", file=sys.stderr)
        return
    except DrainStopped:
        return
    finally:
        stop_group(process)
    if returncode != 0:
        print(f"sweeping the cache for disk space failed: exit {returncode}", file=sys.stderr)


def wait_for_disk(
    drain: Drain, coordinator: Coordinator, tiers: list[str], worker: str, sweep: Callable[[], None],
    *, reaper: Reaper | None = None, before_wait: Callable[[], None] | None = None,
    quiesce: Callable[[], contextlib.AbstractContextManager[None]] | None = None,
) -> None:
    """Stop background work before clearing worker scratch and sweeping the cache."""
    if disk_shortfall() is None:
        return
    if before_wait is not None:
        before_wait()
    if reaper is not None:
        reaper.stop()
    hold = contextlib.nullcontext if quiesce is None else quiesce
    with hold():
        cache = os.environ.get("HOLBUILD_CACHE")
        if cache:
            writer_roots: list[os.DirEntry[str]] = []
            with contextlib.suppress(FileNotFoundError), os.scandir(cache) as entries:
                writer_roots = [entry for entry in entries if entry.name.startswith(WRITER_ROOT_PREFIX)]
            for entry in writer_roots:
                remove_entry(entry)
            # Clear records before the roots they describe, including files left by older releases.
            for records in ("action-resident", "parked-records", "parked-stats"):
                with contextlib.suppress(FileNotFoundError):
                    os.unlink(os.path.join(cache, records))
            for directory in ("action", "action-scratch", "parked", "action-parked", "tmp"):
                remove_children(os.path.join(cache, directory))
    logged = False
    while not drain.stop.is_set() and disk_shortfall() is not None:
        with hold():
            sweep()
        if drain.stop.is_set() or (why := disk_shortfall()) is None:
            return
        if not logged:
            print(f"waiting for disk space before claiming: {why}", file=sys.stderr, flush=True)
        try:
            coordinator.report(tiers, worker)
        except COORDINATOR_ERRORS as error:
            if not logged:
                print(f"reporting the host failed: {error}", file=sys.stderr)
        logged = True
        if drain.stop.wait(DISK_POLL_SECONDS):
            return


def full_disk(error: Exception) -> str | None:
    why = disk_shortfall()
    if why is None and not (isinstance(error, OSError) and error.errno == errno.ENOSPC):
        return None
    return f"the worker's disk is full: {error}" + ("" if why is None else f"; {why}")


def with_claim_fields(
    record: str, head: SpecHead | None, max_heap_mb: int, memory: ActionMemory | None,
) -> str:
    added = "" if head is None or head.deps_key is None else f"deps-key={head.deps_key}\n"
    if memory is not None:
        added += f"anon-cap-mb={memory.cap_mb}\n"
        if (peak := memory.peak_mb()) is not None:
            added += f"peak-anon-mb={peak}\n"
    if head is not None and not head.checkpoint_saves:
        added += "checkpoint-saves=false\n"
    if head is not None and head.checkpoint_target:
        added += "checkpoint-target=true\n"
    if "failure=memory" in record.splitlines():
        added += f"max-heap-mb={max_heap_mb}\n"
    if not added:
        return record
    separator = "" if record.endswith("\n") else "\n"
    return f"{record}{separator}{added}"


def _execution_failure(spec: str, error: Exception) -> str:
    # The coordinator can refund cache and disk outages so another worker can retry.
    detail = str(error) if isinstance(error, CacheUnavailable) else full_disk(error)
    if detail is not None:
        return failed_record(spec, "unavailable", detail)
    return failed_record(spec, "internal", str(error) if isinstance(error, MissingSpec) else None)


def run_one(
    coordinator: Coordinator,
    args: argparse.Namespace,
    releases: Releases,
    protection: Protection,
    claim: Claim,
    phases: Phases,
    *,
    claimed: float | None = None,
    reaper: Reaper | None = None,
    preparations: PreparationQueue | None = None,
) -> bool:
    """Run and report one claim. True tells the claim loop to wait before retrying."""
    token = claim.attempt_token
    spec = claim.spec_sha256
    drain = coordinator.drain
    releases = replace(releases, drain=drain)
    # Coordinators before 0.14.80 don't name the batch.
    batch = f" in batch {claim.batch_id}" if claim.batch_id is not None else ""
    print(f"running {claim.theory} ({claim.input_key}){batch}", file=sys.stderr, flush=True)
    with Lease(
        coordinator, token, claim.lease_s, protection, claimed=claimed,
        report_busy_drain=lambda: coordinator.report([args.tier, *args.also_claim], args.name, idle=False),
    ).held(phases) as lease:
        completed = False
        applied = False

        def report(record: str) -> None:
            # Keep the heartbeat alive through completion retries.
            nonlocal completed, applied
            completed = True
            lease.completing.set()
            payload = None
            try:
                with phases.timed("complete"):
                    payload = with_claim_fields(
                        record, lease.spec_head, effective_max_heap(args, claim.max_heap_mb), lease.memory,
                    )
                    if lease.admission is not None:
                        lease.admission.report_us = now_us()
                    applied = coordinator.complete(
                        token, payload, claim.lease_s, start_sample=lease.start_sample,
                        on_acknowledged=lease.admission.acknowledged if lease.admission is not None else None,
                    )
            finally:
                lease.stop_renewing()
                if lease.admission is not None and payload is not None:
                    lease.admission.reported(payload)

        def given_back(record: str) -> str:
            # A protection refusal takes precedence for any result before launch.
            refused = lease.refused if lease.enabled.is_set() else not lease.protected(phases)
            return declined_record(spec) if refused else record

        try:
            execution = execute(args, releases, lease, claim, phases, report, reaper=reaper)
        except Exception as error:
            if not completed:
                report(given_back(_execution_failure(spec, error)))
            raise
        record = execution.record
        if record is not None and not completed:
            record = given_back(record)
            report(record)
        if applied and preparations is not None and execution.preparation is not None:
            preparations.offer_build(
                claim, execution.preparation, effective_max_heap(args, claim.max_heap_mb),
            )
        if record is None:
            return False
        lines = record.splitlines()
        return "failure=unavailable" in lines or "failure=declined" in lines
