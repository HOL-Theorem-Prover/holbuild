"""Remote-exec worker loop: claim an action, run ``holbuild exec-action`` on it, heartbeat, report the result.

Standard library only, so a worker needs just python3, curl, and what building holbuild and HOL takes:

    REMOTE_EXEC_WORKER_TOKEN=... HOLBUILD_CACHE=/var/cache/holbuild python3 -m remote_exec.worker \\
        --coordinator URL --remote-cache URL --cache-limit-gb N [--tier standard|high] [--max-heap MB] ...

Each action runs on the holbuild release that exported it, which the worker builds on first use.
"""

import argparse
import contextlib
import ctypes
import functools
import math
import os
import socket
import sys
import tempfile
import time
from dataclasses import replace

from remote_exec.auth import cache_discovery_token
from remote_exec.cache import cache_nodes
from remote_exec.formats import MAX_HOST_RANK
from remote_exec.membership import Membership, check_plain_http

from . import client, runner, telemetry
from .client import COORDINATOR_ERRORS, Coordinator
from .lifecycle import Drain, DrainStopped
from .protection import Protection
from .releases import (
    COMPLETE as COMPLETE,
    MIN_SANDBOX_RELEASE,
    RELEASE,
    SOLVER_ENV as SOLVER_ENV,
    Releases,
    SpecHead as SpecHead,
)
from .telemetry import Phases, child_charge

DEFAULT_SOURCE_URL = "https://github.com/HOL-Theorem-Prover/holbuild/archive/refs/tags/v{version}.tar.gz"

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
        sweep = functools.partial(runner.sweep_cache, releases, args.cache_limit_gb, args.cache_min_free_gb)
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
                runner.wait_for_disk(drain, coordinator, tiers, args.name, sweep, reaper=reaper, before_wait=unprotect)
            if args.cooperate_dir is not None:
                try:
                    with phases.timed("memory_wait"), drain.interruptible():
                        runner.wait_for_memory(args.cooperate_dir, charge, drain, while_waiting=waiting_for_memory)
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
                unavailable = runner.run_one(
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
