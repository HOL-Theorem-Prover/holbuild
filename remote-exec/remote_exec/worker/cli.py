"""Remote-exec worker loop: claim an action, run ``holbuild exec-action`` on it, heartbeat, report the result.

Standard library only, so a worker needs just python3, curl, and what building holbuild and HOL takes:

    REMOTE_EXEC_WORKER_TOKEN=... HOLBUILD_CACHE=/var/cache/holbuild python3 -m remote_exec.worker \\
        --coordinator URL --remote-cache URL --cache-limit-gb N [--tier standard|high] [--max-heap MB] ...

Each action runs on the holbuild release that exported it, which the worker builds on first use.
"""

import argparse
import ctypes
import functools
import math
import os
import socket
import sys
import tempfile
import time
from contextlib import ExitStack
from dataclasses import replace
from pathlib import Path

from remote_exec.auth import cache_discovery_token
from remote_exec.cache import cache_nodes
from remote_exec.formats import MAX_HOST_RANK, MAX_PG_INT
from remote_exec.membership import Membership, check_plain_http

from . import client, runner, telemetry
from .call_pins import CallPins
from .calls import run_call
from .client import COORDINATOR_ERRORS, Coordinator
from .lifecycle import Drain, DrainStopped
from .preparation import PreparationQueue
from .preparation_trace import WorkerTrace, now_us
from .protection import MAX_PROTECTION_MINUTES, MIN_PROTECTION_MINUTES, PROTECTION_MINUTES, Protection
from .releases import MIN_SANDBOX_RELEASE, RELEASE, Releases
from .telemetry import Phases, child_charge

DEFAULT_SOURCE_URL = "https://github.com/HOL-Theorem-Prover/holbuild/archive/refs/tags/v{version}.tar.gz"

# A rolling deployment accepts protection renewals, so busy tasks need a gap to retire.
PROTECTED_SPELL_SECONDS = 3600
SPELL_GAP_SECONDS = 60
CLAIM_RETRY_SECONDS = 5  # least time between two claims that found nothing
IDLE_EXIT_SECONDS = 600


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


def positive_int(text: str) -> int:
    number = int(text)
    if number <= 0:
        raise argparse.ArgumentTypeError(f"{text} must be a positive whole number")
    return number


def ordinary_worker_count(text: str) -> int:
    count = positive_int(text)
    if count > MAX_PG_INT:
        raise argparse.ArgumentTypeError(f"{text} exceeds {MAX_PG_INT}")
    return count


def host_workers_by_vcpu(text: str) -> int:
    counts: dict[int, int] = {}
    try:
        for entry in text.split(","):
            vcpus, workers = entry.split(":")
            count = positive_int(vcpus)
            if count in counts:
                raise ValueError(f"{count} vCPUs entered more than once")
            counts[count] = ordinary_worker_count(workers)
    except (ValueError, argparse.ArgumentTypeError) as error:
        raise argparse.ArgumentTypeError(f"invalid vCPU to worker map {text!r}: {error}") from error
    count = os.cpu_count()
    if count is None or count not in counts:
        raise argparse.ArgumentTypeError(f"no ordinary worker count for {count} vCPUs")
    return counts[count]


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


def protection_minutes(text: str) -> int:
    minutes = int(text)
    if not MIN_PROTECTION_MINUTES <= minutes <= MAX_PROTECTION_MINUTES:
        raise argparse.ArgumentTypeError(f"{text} must be between {MIN_PROTECTION_MINUTES} and {MAX_PROTECTION_MINUTES}")
    return minutes


def drain_seconds(text: str) -> float:
    seconds = float(text)
    if not math.isfinite(seconds) or seconds < 0:
        raise argparse.ArgumentTypeError(f"{text} must be finite and nonnegative")
    return seconds


def worker_name(image: str | None) -> str:
    """Include the host boot id and image digest because container hostnames identify neither."""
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
        "--cache-min-free-gb", type=int, default=runner.CACHE_MIN_FREE_GB,
        help=f"holbuild exec-action --cache-min-free-gb, for actions and idle sweeps (default {runner.CACHE_MIN_FREE_GB})",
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
    parser.add_argument(
        "--cooperate-margin-gib", type=positive_int,
        help="set the shared budget to MemTotal less this many GiB",
    )
    parser.add_argument("--checks-only", action="store_true", help="run re-checks saved on this host")
    host_size = parser.add_mutually_exclusive_group()
    host_size.add_argument("--host-workers", type=ordinary_worker_count, help="ordinary workers on this host")
    host_size.add_argument(
        "--host-workers-by-vcpu", type=host_workers_by_vcpu, dest="host_workers",
        help="ordinary workers by host vCPU count, e.g. 16:16,32:32,48:48,64:65",
    )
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
        "--cone-records",
        action=argparse.BooleanOptionalAction,
        default=os.environ.get("REMOTE_EXEC_CONE_RECORDS", "").lower() in ("1", "true", "yes"),
        help="holbuild exec-action --cone-records, for releases from 0.15.53 on: keep a per-cone record of a light "
        "check's dependency cutoff in the shared cache; only once every worker sharing it runs this guard "
        "(default: $REMOTE_EXEC_CONE_RECORDS, else off)",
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
        "--protection-minutes", type=protection_minutes,
        default=os.environ.get("REMOTE_EXEC_PROTECTION_MINUTES") or PROTECTION_MINUTES,
        help="how long each ECS scale-in protection grant lasts; ECS refuses renewals while a scale-in or rolling "
        "deployment wants the task, so a busy task holds it at most this long after the last accepted renewal "
        f"(default: $REMOTE_EXEC_PROTECTION_MINUTES, else {PROTECTION_MINUTES})",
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
    if args.checks_only and (args.host_workers is None or args.cooperate_dir is None):
        parser.error("--checks-only requires a host worker count and --cooperate-dir")
    if args.cooperate_margin_gib is not None and args.cooperate_dir is None:
        parser.error("--cooperate-margin-gib requires --cooperate-dir")
    if not args.remote_cache:
        parser.error("--remote-cache or HOLBUILD_REMOTE_CACHE_URL is required")
    try:
        args.remote_cache = ",".join(cache_nodes(args.remote_cache))
    except ValueError as error:
        parser.error(str(error))
    return args


def _prepare_discovery(
    resources: ExitStack, coordinator: Coordinator, releases: Releases, discovery_url: str,
) -> tuple[Membership, Releases]:
    if discovery_url != coordinator.url + "/v1/cache/members":
        sys.exit("cache discovery must use this worker's coordinator /v1/cache/members endpoint")
    defaults = cache_nodes(releases.remote_cache)
    allowed = cache_nodes(os.environ.get("HOLBUILD_REMOTE_CACHE_ALLOWED_URLS", releases.remote_cache))
    try:
        check_plain_http(defaults, allowed, bool(os.environ.get("HOLBUILD_REMOTE_CACHE_CURL_CONFIG")))
    except ValueError as error:
        sys.exit(str(error))
    membership = Membership(defaults, allowed)
    directory = resources.enter_context(tempfile.TemporaryDirectory(prefix="holbuild-cache-discovery-"))
    config = os.path.join(directory, "auth.curl")
    # Actions share our uid, so give them only a discovery bearer.
    header = "Authorization: Bearer " + cache_discovery_token(coordinator.token)
    with open(config, "x", opener=lambda path, flags: os.open(path, flags, 0o600)) as out:
        out.write('header = "' + header + '"\n')
    return membership, replace(releases, discovery_config=config)


def main() -> None:
    if ctypes.CDLL(None, use_errno=True).prctl(4, 0, 0, 0, 0) != 0:
        sys.exit("cannot protect worker process")
    args = parse_args()
    token = os.environ.get("REMOTE_EXEC_WORKER_TOKEN")
    if not token:
        sys.exit("REMOTE_EXEC_WORKER_TOKEN is not set")
    if "\r" in token or "\n" in token:
        sys.exit("worker token must not contain a newline")
    if not os.environ.get("HOLBUILD_CACHE"):
        sys.exit("HOLBUILD_CACHE is not set; give the worker its own cache root")
    memory = None
    if args.checks_only or args.cooperate_margin_gib is not None:
        memory = telemetry.CheckMemory(args.cooperate_dir)
        if args.cooperate_margin_gib is not None:
            try:
                memory.initialize_budget(args.cooperate_margin_gib)
            except (OSError, ValueError) as error:
                sys.exit(f"initializing {args.cooperate_dir}/budget: {error}")
    if not args.cone_records:
        runner.LEGACY_MANIFESTS.retire_records(os.environ["HOLBUILD_CACHE"])
    charge = child_charge(args.max_heap)
    try:
        host: telemetry.HostTelemetry | None = telemetry.HostTelemetry(
            args.cooperate_dir, charge, args.host_rank, checks_only=args.checks_only,
        )
    except OSError as error:
        print(f"not reporting the host to the coordinator: {error}", file=sys.stderr)
        host = None
    drain = Drain(args.drain_seconds)
    coordinator = Coordinator(
        args.coordinator, token, host, drain, load_ahead=args.load_ahead and not args.checks_only,
        host_workers=args.host_workers, kind="check" if args.checks_only else "ordinary",
    )
    check_memory = memory if args.checks_only else None
    releases = Releases(
        args.holbuild_releases_dir,
        args.holbuild_source_url,
        args.remote_cache,
        os.environ.get("HOLBUILD_REMOTE_CACHE_CURL_CONFIG"),
        baked_root=args.baked_releases,
        drain=drain,
        min_release=args.min_release,
    )
    protection = Protection(
        None if args.checks_only else args.protection_cmd,
        None if args.checks_only else os.environ.get("ECS_AGENT_URI"),
        minutes=args.protection_minutes,
    )
    tiers = list(dict.fromkeys([args.tier, *args.also_claim]))
    phases = Phases()
    discovery_url = os.environ.get("HOLBUILD_REMOTE_CACHE_DISCOVERY_URL")
    membership = None
    with ExitStack() as resources:
        resources.callback(coordinator.close)
        pins = CallPins(Path(os.environ["HOLBUILD_CACHE"]), coordinator)
        resources.callback(pins.close)
        preparations = PreparationQueue(
            Path(os.environ["HOLBUILD_CACHE"]), coordinator, worker=args.name, max_heap=args.max_heap,
            cooperate_dir=None if args.checks_only else args.cooperate_dir,
        )
        resources.callback(preparations.close)
        resources.enter_context(drain.installed())
        if discovery_url:
            membership, releases = _prepare_discovery(resources, coordinator, releases, discovery_url)
        sweep = functools.partial(runner.sweep_cache, releases, args.cache_limit_gb, args.cache_min_free_gb)
        reaper = runner.Reaper(drain, os.path.join(os.environ["HOLBUILD_CACHE"], "action.lock"))
        resources.callback(reaper.stop)

        def unprotect() -> None:
            if protection.on is not False:
                # Once draining, a stalled clear mustn't outlast the time left before the container is stopped.
                protection.set(enabled=False, timeout=2 if drain.stop.is_set() else 30)

        resources.callback(unprotect)

        def report_host() -> None:
            try:
                coordinator.report(tiers, args.name)
            except COORDINATOR_ERRORS as error:
                print(f"reporting the host failed: {error}", file=sys.stderr)

        def waiting_for_memory() -> None:
            report_host()
            unprotect()

        def report_drain() -> None:
            if drain.stop.is_set():
                report_host()

        resources.callback(report_drain)

        trace = WorkerTrace(host.id, args.name, checks_only=args.checks_only) if host is not None else None
        idle_exit = False
        if trace is not None:
            resources.callback(lambda: trace.close(drained_us=drain.requested_us, idle_exit=idle_exit))

        # A stopping task must regain protection before claiming again.
        protect_first = False
        # A burst task must run an action before it can exit idle, to avoid restart loops.
        idle_since: float | None = None
        while not drain.stop.is_set():
            with phases.timed("idle"):
                runner.wait_for_disk(
                    drain, coordinator, tiers, args.name, sweep,
                    reaper=reaper, before_wait=unprotect, quiesce=preparations.quiesce_for_disk,
                )
            if args.cooperate_dir is not None:
                try:
                    with phases.timed("memory_wait"), drain.interruptible():
                        runner.wait_for_memory(
                            args.cooperate_dir, charge, drain, while_waiting=waiting_for_memory,
                            check_memory=check_memory, trace=trace,
                        )
                except DrainStopped:
                    break
            if drain.stop.is_set():
                break
            if protect_first:
                with phases.timed("lease"):
                    if protection.blocked:
                        unprotect()
                    ready = protection.reacquire()
                if not ready:
                    with phases.timed("idle"):
                        drain.stop.wait(CLAIM_RETRY_SECONDS)
                    continue
            if not reaper.busy():
                try:
                    preparations.start(releases)
                except (OSError, ValueError) as error:
                    print(f"could not start edit preparation: {error}", file=sys.stderr)
            started = time.monotonic()
            started_us = now_us()
            claim = coordinator.claim(tiers, args.name, args.claim_wait_seconds, phases)
            received = time.monotonic()
            call = claim.call
            action = claim.action
            if call is not None or action is not None:
                preparations.stop_for_claim(call)
            if call is not None:
                try:
                    preparations.begin(call)
                except (OSError, ValueError) as error:
                    print(f"could not update edit preparation for {call.call_id}: {error}", file=sys.stderr)
            if trace is not None:
                work = call if call is not None else action
                trace.claim(
                    started_us, now_us(), str(work.attempt_token) if work is not None else None,
                    work.trace if work is not None else None, drained_us=drain.requested_us,
                )
            if call is None and action is None:
                waited_out = claim.timed_out and time.monotonic() - started >= args.claim_wait_seconds
                protect_first = False
                with phases.timed("lease"):
                    unprotect()
                idle_long = idle_since is not None and (
                    coordinator.spilled or time.monotonic() - idle_since >= IDLE_EXIT_SECONDS
                )
                if (idle_long and waited_out and protection.spells and tiers[0] != "standard"
                        and not reaper.busy()):
                    idle_exit = True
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
                if call is not None:
                    unavailable = run_call(
                        coordinator, args, releases, protection, call, pins, phases, started, preparations, reaper=reaper,
                        received=received,
                    )
                else:
                    assert action is not None
                    unavailable = runner.run_one(
                        coordinator, args, releases, protection, action, phases, claimed=started, reaper=reaper,
                        preparations=preparations,
                    )
            except Exception as error:  # noqa: BLE001
                print(f"action failed in the worker: {error}", file=sys.stderr)
                unavailable = True
            if trace is not None:
                trace.action_ended()
            idle_since = time.monotonic()
            spell_over = protection.spells and time.monotonic() - protection.since > PROTECTED_SPELL_SECONDS
            if protection.blocked or (protection.on is not False and (unavailable or spell_over)):
                with phases.timed("lease"):
                    unprotect()
                protect_first = protection.blocked or not unavailable
                if protect_first and not protection.blocked:
                    with phases.timed("idle"):
                        drain.stop.wait(SPELL_GAP_SECONDS)
            else:
                protect_first = not protection.on  # refused for this action
            if unavailable:
                # Pace retries while a cache or coordinator outage keeps returning the same claim.
                with phases.timed("idle"):
                    drain.stop.wait(CLAIM_RETRY_SECONDS)
