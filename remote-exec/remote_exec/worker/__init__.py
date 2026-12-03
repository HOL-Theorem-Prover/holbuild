"""Remote-exec worker loop: claim an action, run ``holbuild exec-action`` on it, heartbeat, report the result.

Standard library only, so a worker needs just python3, curl, and what building holbuild and HOL takes:

    REMOTE_EXEC_WORKER_TOKEN=... HOLBUILD_CACHE=/var/cache/holbuild python3 -m remote_exec.worker \\
        --coordinator URL --remote-cache URL --cache-limit-gb N [--tier standard|high] [--max-heap MB] ...

Each action runs on the holbuild release that exported it, which the worker builds on first use.
"""

import argparse
import contextlib
import ctypes
import errno
import functools
import math
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable
from dataclasses import replace
from typing import Any

from remote_exec.auth import cache_discovery_token
from remote_exec.cache import cache_nodes
from remote_exec.formats import DISK_FLOOR, MAX_HOST_RANK
from remote_exec.membership import Membership, check_plain_http

from . import client, runner, telemetry
from .client import COORDINATOR_ERRORS, Coordinator
from .lifecycle import Drain, DrainStopped, stop_group
from .protection import Protection
from .releases import (
    COMPLETE as COMPLETE,
    MIN_SANDBOX_RELEASE,
    RELEASE,
    SOLVER_ENV as SOLVER_ENV,
    CacheUnavailable,
    Releases,
    SpecHead as SpecHead,
    exec_action_env,
)
from .telemetry import MIB, HostMemory, Phases, child_charge

DEFAULT_SOURCE_URL = "https://github.com/HOL-Theorem-Prover/holbuild/archive/refs/tags/v{version}.tar.gz"

MIN_SWEEP_ONLY_RELEASE = (0, 14, 60)
CACHE_MIN_FREE_GB = 16  # --cache-min-free-gb's default: the free space the cache cap keeps on the cache's disk for writers it doesn't count

# Longest a worker going from action to action keeps protection without a break. At an action's end past it, the
# worker drops protection, waits SPELL_GAP_SECONDS and claims again only once ECS protects it anew, so a scale-in or
# a rolling deployment that wants the task gone takes it between actions instead of waiting for a queue to run dry.
# A rolling deployment that doesn't have more protected tasks than it wants accepts the new protection, so only the
# gap lets it stop the task. About 1/60 of a busy worker's time; ECS protection only (Protection.spells).
PROTECTED_SPELL_SECONDS = 3600
SPELL_GAP_SECONDS = 60
CLAIM_RETRY_SECONDS = 5  # least time between two claims that found nothing
# How long a burst worker finds no work after its last action before it exits (below). A pause between waves is
# shorter, so a task that would serve the next wave stays; an empty host left that long is one ECS scales in.
IDLE_EXIT_SECONDS = 600
# The roots exec-action's module writer reads its inputs from after the result, in the cache root.
WRITER_ROOT_PREFIX = "module-writer-"
MEMORY_POLL_SECONDS = 2
MEMORY_REPORT_SECONDS = 10
DISK_POLL_SECONDS = 10  # between two looks at the disk while waiting to claim


def wait_for_memory(
    directory: str, charge: int, drain: Drain | None = None, *, while_waiting: Callable[[], None] | None = None
) -> None:
    """Return once holbuild's admission in ``directory`` would start a child charged ``charge`` bytes, so that a
    worker on a host whose memory is taken doesn't claim an action only to wait on it while other hosts could run it.
    A check, not a reservation: workers racing past it still wait in exec-action's own admission.

    Calls ``while_waiting`` as it starts to wait, and every MEMORY_REPORT_SECONDS it still waits."""
    logged = False
    called = 0.0
    if drain is not None and drain.stop.is_set():
        return
    while (why := HostMemory.read(directory).shortfall(charge)) is not None:
        if not logged:
            print(f"waiting for memory before claiming: {why}", file=sys.stderr, flush=True)
            logged = True
        if while_waiting is not None and (not called or time.monotonic() - called >= MEMORY_REPORT_SECONDS):
            called = time.monotonic()
            while_waiting()
        if drain is None:
            time.sleep(MEMORY_POLL_SECONDS)
        elif drain.stop.wait(MEMORY_POLL_SECONDS):
            break


def disk_shortfall() -> str | None:
    """Why the host's disk has no room for an action now, or None if it has: one of ``disk_paths`` has less than
    DISK_FLOOR free."""
    for path in telemetry.disk_paths():
        if (free := telemetry.free_bytes(path)) < DISK_FLOOR:
            return f"{path} has {free // MIB} MiB free, below {DISK_FLOOR // MIB} MiB"
    return None


def remove_entry(entry: os.DirEntry[str]) -> None:
    """Delete a file or a whole tree. HOL leaves read-only directories behind, which are made writable first."""
    def writable(function: Callable[..., Any], path: str, _: BaseException) -> None:
        os.chmod(os.path.dirname(path), 0o700)
        if function in (os.open, os.scandir):
            # A directory rmtree couldn't read (mode 000 or 300): it skipped it, so this removes it.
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
    """Delete everything in ``directory``, keeping it; a missing one has nothing to delete."""
    try:
        entries = list(os.scandir(directory))
    except FileNotFoundError:
        return
    for entry in entries:
        remove_entry(entry)


def sweep_cache(releases: Releases, cache_limit_gb: int, cache_min_free_gb: int = CACHE_MIN_FREE_GB) -> None:
    """Evict from the cache root as exec-action does before an action, down to its cap and the free-space floor,
    with the newest release this host has that can do it without an action; none, and nothing is evicted."""
    if (release := releases.newest(MIN_SWEEP_ONLY_RELEASE)) is None:
        return
    version, holbuild = release
    command = [holbuild, "exec-action", "--sweep-only", "--cache-limit-gb", str(cache_limit_gb),
               "--cache-min-free-gb", str(cache_min_free_gb)]
    process = subprocess.Popen(command, env=exec_action_env(version=version), stdout=2, start_new_session=True)
    try:
        # A drain stops the sweep: the worker is idle, so it stops at once.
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
    *, reaper: runner.Reaper | None = None, before_wait: Callable[[], None] | None = None,
) -> None:
    """Return once the host's disk has room for an action (``disk_shortfall``), or the worker drains, so that a
    worker on a full disk doesn't claim action after action only to fail each at once while other hosts could run
    them. First the worker deletes what its own actions left in its cache root: the action roots, temp files,
    the copies of scratch inputs kept for later actions and the parked theories releases 0.14.79-0.14.83 left,
    which no other worker shares and no action of its own uses between claims, and the record of what its action root holds, which would no longer be true. It stops
    the exec-action still running after its result, if any, and deletes the module writers' roots
    (``module-writer-<pid>``), which a writer killed before it was done leaves. Each poll it
    still waits it runs ``sweep``, the cache's own eviction of checkpoints and shared entries, and reports the host,
    so the coordinator keeps the host, its disk and its workers in view. ``before_wait`` is called first if it
    has to wait."""
    if disk_shortfall() is None:
        return
    if before_wait is not None:
        before_wait()
    if reaper is not None:
        reaper.stop()
    cache = os.environ.get("HOLBUILD_CACHE")
    if cache:
        writer_roots: list[os.DirEntry[str]] = []
        with contextlib.suppress(FileNotFoundError), os.scandir(cache) as entries:
            writer_roots = [entry for entry in entries if entry.name.startswith(WRITER_ROOT_PREFIX)]
        for entry in writer_roots:
            remove_entry(entry)
        for records in ("action-resident", "parked-records", "parked-stats"):
            with contextlib.suppress(FileNotFoundError):
                os.unlink(os.path.join(cache, records))
        for directory in ("action", "action-scratch", "parked", "action-parked", "tmp"):
            remove_children(os.path.join(cache, directory))
    logged = False
    while disk_shortfall() is not None:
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
    """Why an action that failed in the worker with ``error`` failed for want of disk, or None if it didn't: the
    error is ENOSPC, or the disk is short now (as when exec-action couldn't write its result record)."""
    why = disk_shortfall()
    if why is None and not (isinstance(error, OSError) and error.errno == errno.ENOSPC):
        return None
    return f"the worker's disk is full: {error}" + ("" if why is None else f"; {why}")


def with_claim_fields(
    record: str, deps_key: str | None, max_heap_mb: int, *, checkpoint_saves: bool, checkpoint_target: bool,
    memory: telemetry.ActionMemory | None = None,
) -> str:
    """``record`` with the spec's ``deps-key`` added, when the worker read one, ``checkpoint-saves=false`` when the
    spec saves no checkpoints, ``checkpoint-target=true`` when it is a checkpoint target, and, for a memory failure,
    the ``max-heap-mb`` exec-action ran under, which tells the coordinator's memory lines whether retries ran under
    the same cap. For an action that ran, ``memory`` adds its ``RssAnon`` cap as ``anon-cap-mb`` and, once sampled,
    the process tree's peak as ``peak-anon-mb``."""
    added = "" if deps_key is None else f"deps-key={deps_key}\n"
    if memory is not None:
        added += f"anon-cap-mb={memory.cap_mb}\n"
        if (peak := memory.peak_mb()) is not None:
            added += f"peak-anon-mb={peak}\n"
    if not checkpoint_saves:
        added += "checkpoint-saves=false\n"
    if checkpoint_target:
        added += "checkpoint-target=true\n"
    if "failure=memory" in record.splitlines():
        added += f"max-heap-mb={max_heap_mb}\n"
    if not added:
        return record
    separator = "" if record.endswith("\n") else "\n"
    return f"{record}{separator}{added}"


def run_one(
    coordinator: Coordinator,
    args: argparse.Namespace,
    releases: Releases,
    protection: Protection,
    claim: dict[str, Any],
    phases: Phases,
    *,
    claimed: float | None = None,
    reaper: runner.Reaper | None = None,
) -> bool:
    """Run one claimed action to its end, or until its lease is lost, and report it, adding its phases' time to
    ``phases``. An error in the worker is reported for a retry and then raised, so that ``main`` waits before it
    claims again. True when exec-action reported the remote cache ``unavailable``, or the worker gave the claim back
    as ``declined`` because ECS refused to protect the task, after which ``main`` waits too. ``claimed`` is when the
    claim's request was sent (``time.monotonic()``), by default now. With a ``reaper``, exec-action's work after its
    result goes on there once it lets go of the action root."""
    token = claim["attempt_token"]
    spec = claim["spec_sha256"]
    drain = coordinator.drain
    releases = replace(releases, drain=drain)
    # Coordinators before 0.14.80 don't name the batch.
    batch = f" in batch {claim['batch_id']}" if "batch_id" in claim else ""
    print(f"running {claim['theory']} ({claim['input_key']}){batch}", file=sys.stderr, flush=True)
    with runner.Lease(coordinator, token, claim["lease_s"], protection, claimed=claimed).held(phases) as lease:
        completed = False

        def report(record: str) -> None:
            """Completes the action once, even if posting it fails: the coordinator then retries it when the
            worker claims again or the lease expires. The heartbeat goes on while the result is posted, so the lease
            doesn't lapse while the coordinator restarts, and stops once it is: the token is spent then. Scale-in
            protection stays on until exec-action exits."""
            nonlocal completed
            completed = True
            lease.completing.set()
            try:
                with phases.timed("complete"):
                    coordinator.complete(
                        token,
                        with_claim_fields(
                            record, claim.get("deps_key"),
                            runner.effective_max_heap(args, claim.get("max_heap_mb")),
                            checkpoint_saves=claim.get("checkpoint_saves", True),
                            checkpoint_target=claim.get("checkpoint_target", False), memory=lease.memory,
                        ),
                        claim["lease_s"],
                    )
            finally:
                lease.done.set()

        def given_back(record: str) -> str:
            """``record`` for an action that ends unreported, or ``declined`` if ECS refused to protect the task: then
            exec-action never started, and another worker takes the action at once, at no cost to it."""
            refused = lease.refused if lease.enabled.is_set() else not lease.protected(phases)
            return runner.declined_record(spec) if refused else record

        try:
            record = runner.execute(args, releases, lease, claim, phases, report, reaper=reaper)
        except CacheUnavailable as error:
            # The cache couldn't give the spec, as while it restarts: the action is retried without counting it.
            if not completed:
                report(given_back(runner.failed_record(spec, "unavailable", str(error))))
            raise
        except Exception as error:
            # The coordinator retries the action now rather than when the lease expires. One the disk had no room
            # for doesn't count as an attempt: the worker waits for space before it claims again, so it goes to
            # another host.
            if not completed:
                full = full_disk(error)
                report(given_back(
                    runner.failed_record(spec, "internal")
                    if full is None else runner.failed_record(spec, "unavailable", full)
                ))
            raise
        if record is None:
            return False
        if not completed:
            record = given_back(record)
            report(record)
        lines = record.splitlines()
        return "failure=unavailable" in lines or "failure=declined" in lines


def tier_list(text: str) -> list[str]:
    tiers = [t for t in text.split(",") if t]
    for tier in tiers:
        if tier not in ("standard", "high"):
            raise argparse.ArgumentTypeError(f"unknown tier {tier!r}, expected standard or high")
    return tiers


def claim_wait_seconds(text: str) -> float:
    seconds = float(text)
    if not 0 <= seconds <= 50:
        raise argparse.ArgumentTypeError(f"{text} is not between 0 and 50")
    return seconds


def host_rank(text: str) -> int:
    rank = int(text)
    if not 0 <= rank <= MAX_HOST_RANK:
        raise argparse.ArgumentTypeError(f"{text} must be between 0 and {MAX_HOST_RANK}")
    return rank


def min_release(text: str) -> tuple[int, int, int]:
    if not RELEASE.fullmatch(text):
        raise argparse.ArgumentTypeError(f"{text} is not a release version")
    major, minor, patch = map(int, text.split("."))
    if (major, minor, patch) < MIN_SANDBOX_RELEASE:
        raise argparse.ArgumentTypeError(
            f"{text} predates mandatory action isolation ({'.'.join(map(str, MIN_SANDBOX_RELEASE))})"
        )
    return (major, minor, patch)


def ahead_wait_seconds(text: str) -> int:
    seconds = int(text)
    if seconds <= 0:
        raise argparse.ArgumentTypeError(f"{text} must be a positive whole number of seconds")
    return seconds


def drain_seconds(text: str) -> float:
    seconds = float(text)
    if not math.isfinite(seconds) or seconds < 0:
        raise argparse.ArgumentTypeError(f"{text} must be finite and nonnegative")
    return seconds


def worker_name(image: str | None) -> str:
    """The default worker name: ``host:pid``, then ``@`` and the first 12 hex digits of the digest when ``image``
    (``REMOTE_EXEC_IMAGE``) names one as ``<repository>@sha256:<digest>``, so a lease says which image ran an action.
    It starts with the first 8 characters of the host's boot id and ``/`` when the boot id can be read, so an action's
    worker names the host (``/v1/queue`` ``hosts[].id``) it ran on: containers have hostnames of their own."""
    name = f"{socket.gethostname()}:{os.getpid()}"
    try:
        with open(telemetry.BOOT_ID) as file:
            boot = file.read().strip()[:8]
    except OSError:
        boot = ""
    if boot:
        name = f"{boot}/{name}"
    _, found, digest = (image or "").partition("@sha256:")
    return f"{name}@{digest[:12]}" if found and digest else name


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--coordinator", required=True, help="coordinator base URL")
    parser.add_argument(
        "--remote-cache", default=os.environ.get("HOLBUILD_REMOTE_CACHE_URL"),
        help="comma-separated remote cache URLs passed to holbuild (or HOLBUILD_REMOTE_CACHE_URL)",
    )
    parser.add_argument("--cache-limit-gb", required=True, type=int, help="holbuild exec-action --cache-limit-gb")
    parser.add_argument(
        "--cache-min-free-gb", type=int, default=CACHE_MIN_FREE_GB,
        help=f"holbuild exec-action --cache-min-free-gb, for actions and idle sweeps (default {CACHE_MIN_FREE_GB})",
    )
    parser.add_argument("--tier", choices=("standard", "high"), default="standard")
    parser.add_argument(
        "--also-claim",
        type=tier_list,
        action="extend",
        default=[],
        help="tiers to claim from when --tier has nothing ready, in order (repeatable or comma-separated)",
    )
    parser.add_argument(
        "--host-rank", type=host_rank, default=0,
        help="claims pack onto hosts of lower rank first, so hosts of higher rank empty first and scale in "
        "(default: %(default)s)",
    )
    parser.add_argument(
        "--max-heap", type=int, default=runner.DEFAULT_MAX_HEAP_MB,
        help="default holbuild --max-heap MB (default: %(default)s)",
    )
    parser.add_argument("--cooperate-dir", help="holbuild --cooperate-dir, shared by a host's workers")
    sharing = parser.add_mutually_exclusive_group()
    sharing.add_argument("--share-heaps", action="store_true", help="holbuild exec-action --share-heaps")
    sharing.add_argument(
        "--share-deps-heap",
        action="store_true",
        help="holbuild exec-action --share-deps-heap, for workers serving users who don't trust each other; "
        "actions of releases before 0.14.99 share nothing",
    )
    parser.add_argument(
        "--upload-before-result",
        action=argparse.BooleanOptionalAction,
        default=os.environ.get("REMOTE_EXEC_UPLOAD_BEFORE_RESULT", "").lower() in ("1", "true", "yes"),
        help="have a failed check upload the failed prefix it left before its result, as releases before 0.15.41 "
        "do, rather than answer first and hold the theory's next builds for this host while it uploads "
        "(default: $REMOTE_EXEC_UPLOAD_BEFORE_RESULT, else off)",
    )
    parser.add_argument(
        "--load-ahead",
        action="store_true",
        help="also claim theories of batches that load ahead while their parents still build, and wait for them; "
        "for burst workers, so the warm pool stays free for ready work",
    )
    parser.add_argument(
        "--ahead-wait-seconds", type=ahead_wait_seconds,
        help="holbuild exec-action --ahead-wait-seconds for claims ahead: how long, from the action's start, it may "
        "load and wait for its parents before giving up (default: exec-action's)",
    )
    parser.add_argument(
        "--holbuild-releases-dir",
        default=os.environ.get("REMOTE_EXEC_HOLBUILD_RELEASES", "/opt/holbuild-releases"),
        help="where holbuild releases are built, one directory per version; a host's workers can share it "
        "(default: %(default)s)",
    )
    parser.add_argument(
        "--baked-releases",
        default=os.environ.get("REMOTE_EXEC_BAKED_RELEASES", "/opt/holbuild-baked"),
        help="preinstalled releases root, checked before downloading (default: %(default)s)",
    )
    parser.add_argument(
        "--min-release", type=min_release,
        default=os.environ.get("REMOTE_EXEC_MIN_RELEASE", ".".join(map(str, MIN_SANDBOX_RELEASE))),
        help="refuse actions of holbuild releases older than this one, itself no older than the default "
        "(default: $REMOTE_EXEC_MIN_RELEASE or %(default)s)",
    )
    parser.add_argument(
        "--holbuild-source-url",
        default=DEFAULT_SOURCE_URL,
        help="URL of a release's source tarball, with {version} for the version (default: %(default)s)",
    )
    parser.add_argument(
        "--protection-cmd",
        help="command run with 'on' when the worker takes an action and on each heartbeat, and 'off' once it is "
        "idle (a claim found nothing or failed, it waits for disk or memory, an action came back unavailable) and "
        "at exit, to keep a scaler from stopping a busy worker",
    )
    parser.add_argument(
        "--name", default=worker_name(os.environ.get("REMOTE_EXEC_IMAGE")),
        help="worker name in leases (default: the host's boot id's first 8 characters and /, then host:pid, then @ "
        "and the image digest's first 12 hex digits when REMOTE_EXEC_IMAGE names the image as "
        "<repository>@sha256:<digest>)",
    )
    parser.add_argument(
        "--drain-seconds", type=drain_seconds, default=20.0,
        help="time for a running action to finish after SIGTERM (default: %(default)s); leave at least 10s "
        "before the container stop timeout for cleanup and reporting",
    )
    parser.add_argument(
        "--claim-wait-seconds",
        type=claim_wait_seconds,
        default=20.0,
        help="how long a claim waits at the coordinator for an action to become ready (at most 50)",
    )
    args = parser.parse_args(argv)
    if not args.remote_cache:
        parser.error("--remote-cache or HOLBUILD_REMOTE_CACHE_URL is required")
    try:
        args.remote_cache = ",".join(cache_nodes(args.remote_cache))
    except ValueError as error:
        parser.error(str(error))
    return args


def main() -> None:
    if ctypes.CDLL(None, use_errno=True).prctl(4, 0, 0, 0, 0) != 0:
        sys.exit("cannot protect worker process")
    args = parse_args()
    token = os.environ.get("REMOTE_EXEC_WORKER_TOKEN")
    if not token:
        sys.exit("REMOTE_EXEC_WORKER_TOKEN is not set")
    if "\r" in token or "\n" in token:
        sys.exit("worker token must not contain a newline")
    # exec-action's --cache-limit-gb sweeps the whole cache root, so it must be the worker's own.
    if not os.environ.get("HOLBUILD_CACHE"):
        sys.exit("HOLBUILD_CACHE is not set; give the worker its own cache root")
    charge = child_charge(args.max_heap)
    try:
        host: telemetry.HostTelemetry | None = telemetry.HostTelemetry(args.cooperate_dir, charge, args.host_rank)
    except OSError as error:
        print(f"not reporting the host to the coordinator: {error}", file=sys.stderr)
        host = None
    drain = Drain(args.drain_seconds)
    coordinator = Coordinator(args.coordinator, token, host, drain, load_ahead=args.load_ahead)
    releases = Releases(
        args.holbuild_releases_dir,
        args.holbuild_source_url,
        args.remote_cache,
        os.environ.get("HOLBUILD_REMOTE_CACHE_CURL_CONFIG"),
        baked_root=args.baked_releases,
        drain=drain,
        min_release=args.min_release,
    )
    protection = Protection(args.protection_cmd, os.environ.get("ECS_AGENT_URI"))
    tiers = list(dict.fromkeys([args.tier, *args.also_claim]))
    phases = Phases()
    discovery_url = os.environ.get("HOLBUILD_REMOTE_CACHE_DISCOVERY_URL")
    membership = None
    with contextlib.ExitStack() as resources:
        resources.enter_context(drain.installed())
        if discovery_url:
            if discovery_url != coordinator.url + "/v1/cache/members":
                sys.exit("cache discovery must use this worker's coordinator /v1/cache/members endpoint")
            defaults = cache_nodes(args.remote_cache)
            allowed = cache_nodes(os.environ.get("HOLBUILD_REMOTE_CACHE_ALLOWED_URLS", args.remote_cache))
            try:
                check_plain_http(defaults, allowed, bool(os.environ.get("HOLBUILD_REMOTE_CACHE_CURL_CONFIG")))
            except ValueError as error:
                sys.exit(str(error))
            membership = Membership(defaults, allowed)
            directory = resources.enter_context(tempfile.TemporaryDirectory(prefix="holbuild-cache-discovery-"))
            config = os.path.join(directory, "auth.curl")
            # Builds share our uid, so file permissions cannot protect the worker bearer from them.
            header = "Authorization: Bearer " + cache_discovery_token(token)
            with open(config, "x", opener=lambda path, flags: os.open(path, flags, 0o600)) as out:
                out.write('header = "' + header + '"\n')
            releases = replace(releases, discovery_config=config)
        sweep = functools.partial(sweep_cache, releases, args.cache_limit_gb, args.cache_min_free_gb)
        reaper = runner.Reaper(drain, os.path.join(os.environ["HOLBUILD_CACHE"], "action.lock"))
        resources.callback(reaper.stop)
        def unprotect() -> None:
            """A worker that waits, found no work or exits is idle: a scale-in may take it."""
            if protection.on is not False:
                # Once draining, a stalled clear mustn't outlast the time left before the container is stopped.
                protection.set(enabled=False, timeout=2 if drain.stop.is_set() else 30)

        resources.callback(unprotect)

        def waiting_for_memory() -> None:
            """A worker that waits for memory is idle, and its host short of it: the coordinator hears so as it starts
            to wait and while it waits, rather than at the next claim, so it holds no build for this host meanwhile."""
            try:
                coordinator.report(tiers, args.name)
            except COORDINATOR_ERRORS as error:
                print(f"reporting the host failed: {error}", file=sys.stderr)
            unprotect()

        # Set when ECS refused protection for a claim or the worker dropped it after PROTECTED_SPELL_SECONDS: the
        # worker then claims only once ECS protects it, so a task being stopped takes no action it would give back.
        protect_first = False
        # A burst worker under ECS whose claims have found no work for IDLE_EXIT_SECONDS since its last action exits,
        # so its task goes: at once in a scale-in, else ECS starts a new one where binpack puts it, on the fullest
        # host with room, so partly drained hosts empty and scale in. On a host the coordinator fills after Spot
        # (an On-Demand host started while Spot was short), it exits at its first claim that finds no work, as a
        # task waiting there out its idle time keeps catching stray work and holds the host. A new task runs an
        # action before it may exit, so idle ones don't restart in a loop.
        idle_since: float | None = None
        while not drain.stop.is_set():
            with phases.timed("idle"):
                wait_for_disk(drain, coordinator, tiers, args.name, sweep, reaper=reaper, before_wait=unprotect)
            if args.cooperate_dir is not None:
                try:
                    with phases.timed("memory_wait"), drain.interruptible():
                        wait_for_memory(args.cooperate_dir, charge, drain, while_waiting=waiting_for_memory)
                except DrainStopped:
                    break
            if drain.stop.is_set():
                break
            if protect_first:
                with phases.timed("lease"):
                    refused = not protection.set(enabled=True, timeout=5)
                if refused:
                    with phases.timed("lease"):
                        unprotect()  # a clear that failed before
                    with phases.timed("idle"):
                        drain.stop.wait(CLAIM_RETRY_SECONDS)
                    continue
            started = time.monotonic()
            claim = client.claim_reporting(coordinator, tiers, args.name, args.claim_wait_seconds, phases)
            if not isinstance(claim, dict):
                waited_out = claim is None and time.monotonic() - started >= args.claim_wait_seconds
                protect_first = False
                with phases.timed("lease"):
                    unprotect()
                idle_long = idle_since is not None and (
                    coordinator.spilled or time.monotonic() - idle_since >= IDLE_EXIT_SECONDS
                )
                if idle_long and waited_out and protection.spells and tiers[0] != "standard" and not reaper.busy():
                    print("no work after an action: exiting so the task can go or move", file=sys.stderr, flush=True)
                    break
                # A claim that failed at once, or a coordinator that doesn't wait, isn't retried in a tight loop.
                with phases.timed("idle"):
                    drain.stop.wait(max(0.0, CLAIM_RETRY_SECONDS - (time.monotonic() - started)))
                continue
            if not drain.stop.is_set() and membership is not None and discovery_url is not None:
                now = time.monotonic()
                nodes = client.refresh_cache_members(coordinator, membership, discovery_url, now)
                releases = replace(releases, remote_cache=",".join(nodes))
            try:
                unavailable = run_one(
                    coordinator, args, releases, protection, claim, phases, claimed=started, reaper=reaper
                )
            except Exception as error:  # noqa: BLE001  # run_one reported it where it could; the worker goes on
                # Else the next claim ends the lease and the coordinator retries; a rerun finds a published result
                # cached. Waiting keeps a worker from failing ready action after ready action while the cache or the
                # coordinator is down.
                print(f"action failed in the worker: {error}", file=sys.stderr)
                unavailable = True
            idle_since = time.monotonic()
            spell_over = protection.spells and time.monotonic() - protection.since > PROTECTED_SPELL_SECONDS
            if protection.on is not False and (unavailable or spell_over):
                with phases.timed("lease"):
                    unprotect()
                protect_first = not unavailable
                if protect_first:
                    with phases.timed("idle"):
                        drain.stop.wait(SPELL_GAP_SECONDS)
            else:
                protect_first = not protection.on  # refused for this action
            if unavailable:
                # The coordinator readies the action again at once, so without the wait the worker would claim it
                # straight back while the cache or the coordinator is still down. Waiting keeps a worker from
                # failing ready action after ready action; after an error in the worker, the next claim ends the
                # lease and the coordinator retries, and a rerun finds a published result cached.
                with phases.timed("idle"):
                    drain.stop.wait(CLAIM_RETRY_SECONDS)
