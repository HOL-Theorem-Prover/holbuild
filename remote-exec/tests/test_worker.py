import argparse
import asyncio
import contextlib
import errno
import fcntl
import hashlib
import io
import json
import os
import signal
import socket
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
from collections.abc import Callable, Iterator
from concurrent.futures import ThreadPoolExecutor
from dataclasses import asdict, replace
from pathlib import Path
from types import SimpleNamespace
from typing import IO, Any
from unittest.mock import Mock

import pytest
import httpx
import sqlalchemy as sa
import uvicorn
from starlette.types import Receive, Scope, Send

from remote_exec.app import create_app
from remote_exec.auth import cache_discovery_token
from remote_exec.call_work import CallClaim, theory_key
from remote_exec.coordinator import Coordinator as FleetCoordinator
from remote_exec.coordinator import sql
from remote_exec.formats import DISK_FLOOR, AheadParent, InlineBlob, parse_result
from remote_exec.worker import admission, cli, client, lifecycle, runner
from remote_exec.worker.admission import AdmissionShadow
from remote_exec.worker.directory_watch import DirectoryWatch
from remote_exec.worker.cli import parse_args
from remote_exec.worker.client import Claim, ClaimResult, Coordinator
from remote_exec.worker.preparation import PreparationQueue, PreparationSource
from remote_exec.worker.protection import Protection
from remote_exec.worker.releases import SOLVER_ENV, CacheUnavailable, MissingSpec, Releases, Unreleased, exec_action_env
from remote_exec.worker.runner import DRAINING, exec_action_command, failed_record, run_one
from remote_exec.worker import telemetry as telemetry_module
from remote_exec.worker.telemetry import HostTelemetry, Phases, free_bytes, runs_hol
import helpers
from worker_host import GIB, Host, exit_state, wait_for_file
from worker_preparation import VERSION, PreparationHost
from worker_server import RECORD, SPEC, Server


# What exec-action writes once it has stopped an interrupted action: the log it uploaded so far.
LOG = f"log={'7' * 64} 12"
INTERRUPTED = f"holbuild-action-result-v1\nspec={SPEC}\ninput-key={'6' * 64}\nstatus=failed\nfailure=unavailable\n{LOG}\n"

# A stand-in holbuild source tree: `make bin/holbuild` installs a script that logs its arguments and environment and
# writes RECORD (or HOLBUILD_FAKE_RECORD) to its --result file, or ends without one when HOLBUILD_FAKE_CRASH is set:
# exit 70 for 1, else killed by the signal it names. Its `sandbox-check` logs its environment and passes.
FAKE_HOLBUILD = f"""#!/bin/sh
if [ "$1" = sandbox-check ]; then [ -z "$HOLBUILD_FAKE_LOG" ] || env > "$HOLBUILD_FAKE_LOG.sandbox-env"; exit 0; fi
echo $$ > "$HOLBUILD_FAKE_LOG.pid"
# HOLBUILD_FAKE_ONCE: only the first call does what HOLBUILD_FAKE_LOCK, _HOLD and _AFTER say
if [ -n "$HOLBUILD_FAKE_ONCE" ] && [ -e "$HOLBUILD_FAKE_LOG.once" ]; then
  unset HOLBUILD_FAKE_LOCK HOLBUILD_FAKE_HOLD HOLBUILD_FAKE_AFTER
fi
[ -z "$HOLBUILD_FAKE_ONCE" ] || : > "$HOLBUILD_FAKE_LOG.once"
# HOLBUILD_FAKE_LOCK: hold the action-root lock until the result is written, as exec-action does, and
# HOLBUILD_FAKE_HOLD seconds longer, as it publishes for later actions; then wait for the worker's previous
# exec-action to finish its work after the result, logging our pid in $HOLBUILD_FAKE_LOG.post once it has
locker=
post=
if [ -n "$HOLBUILD_FAKE_LOCK" ]; then
  mkdir -p "$HOLBUILD_CACHE"
  rm -f "$HOLBUILD_FAKE_LOG.locked"
  python3 -c 'import fcntl, os, sys, time; fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT); fcntl.lockf(fd, fcntl.LOCK_EX); open(sys.argv[2], "w").close(); time.sleep(600)' "$HOLBUILD_CACHE/action.lock" "$HOLBUILD_FAKE_LOG.locked" &
  locker=$!
  while [ ! -e "$HOLBUILD_FAKE_LOG.locked" ]; do sleep 0.01; done
fi
if [ -n "$HOLBUILD_FAKE_HANG" ]; then
  trap '' TERM
  if [ -n "$HOLBUILD_FAKE_CHILD_LOG" ]; then
    python3 -c 'import os, sys, time; os.setsid(); print("active child output", flush=True); print(os.getpid(), file=open(sys.argv[1], "w")); time.sleep(60)' "$HOLBUILD_FAKE_LOG.child" > "$HOLBUILD_FAKE_CHILD_LOG" &
  else
    (while :; do sleep 1; done) &
    echo $! > "$HOLBUILD_FAKE_LOG.child"
  fi
  wait
fi
echo "$@" >> "$HOLBUILD_FAKE_LOG"
env > "$HOLBUILD_FAKE_LOG.env"
previous=
for arg in "$@"; do
  [ "$previous" != --spec-file ] || cp "$arg" "$HOLBUILD_FAKE_LOG.spec"
  [ "$previous" != --blob-file ] || cat "$arg" >> "$HOLBUILD_FAKE_LOG.blobs"
  previous=$arg
done
# HOLBUILD_FAKE_PUBLISH: on TERM, publish for 3 s, then write INTERRUPTED, as exec-action does when interrupted
if [ -n "$HOLBUILD_FAKE_PUBLISH" ]; then
  result=; previous=
  for arg in "$@"; do [ "$previous" != --result ] || result=$arg; previous=$arg; done
  sleep 120 &
  child=$!
  trap 'sleep 0.1; kill -0 "$child" || exit 1; kill "$child"; wait "$child" || true; sleep 3; echo published > "$HOLBUILD_FAKE_LOG.published"; printf "%s" "${{HOLBUILD_FAKE_TERM_RECORD:-{INTERRUPTED}}}" > "$result.tmp"; mv "$result.tmp" "$result"; exit 1' TERM
  echo ready > "$HOLBUILD_FAKE_LOG.ready"
  wait
fi
# Keep each lease state until the worker has sampled it; bound waits so a broken worker fails the test.
if [ -n "$HOLBUILD_FAKE_LEASE" ]; then
  if [ -n "$HOLBUILD_FAKE_TERM_RECORD" ]; then
    result=; previous=
    for arg in "$@"; do [ "$previous" != --result ] || result=$arg; previous=$arg; done
    trap '[ "$HOLBUILD_FAKE_TERM_RECORD" != kill ] || kill -KILL $$; printf "%s" "$HOLBUILD_FAKE_TERM_RECORD" > "$result.tmp"; mv "$result.tmp" "$result"; exit 0' TERM
  fi
  echo ready > "$HOLBUILD_FAKE_LOG.ready"
  wait_sample() {{
    n=0
    while [ ! -e "$HOLBUILD_FAKE_LEASE.$1" ]; do
      [ "$n" -lt 300 ] || exit 1
      n=$((n + 1))
      sleep 0.1
    done
  }}
  wait_sample before
  (exec 3>"$HOLBUILD_FAKE_LEASE"; wait_sample hol) || exit 1
  wait_sample after
else sleep 2; fi
[ -z "$HOLBUILD_FAKE_CRASH" ] || [ "$HOLBUILD_FAKE_CRASH" != 1 ] || exit 70
[ -z "$HOLBUILD_FAKE_CRASH" ] || kill -s "$HOLBUILD_FAKE_CRASH" $$
while [ "$#" -gt 0 ]; do
  if [ "$1" = --result ] && [ -n "$HOLBUILD_FAKE_OUTLINE" ]; then
    : > "$2.outline"
    while [ ! -e "$HOLBUILD_FAKE_OUTLINE_GATE" ]; do sleep 0.05; done
    if [ "$HOLBUILD_FAKE_OUTLINE" = withdraw ]; then
      : > "$2.outline-withdrawn"
      : > "$HOLBUILD_FAKE_LOG.withdrew"
    fi
    while [ ! -e "$HOLBUILD_FAKE_OUTLINE_FINISH" ]; do sleep 0.05; done
  fi
  if [ "$1" = --result ] && [ -n "$HOLBUILD_FAKE_DEPS_HEAP" ]; then
    echo "$HOLBUILD_FAKE_DEPS_HEAP" > "$2.deps-heap.tmp"
    mv "$2.deps-heap.tmp" "$2.deps-heap"
    while [ ! -e "$HOLBUILD_FAKE_DEPS_HEAP_GATE" ]; do sleep 0.05; done
  fi
  # HOLBUILD_FAKE_RENAME_AFTER: write the result's temporary file that many seconds before renaming it
  if [ "$1" = --result ]; then
    if [ -n "$HOLBUILD_FAKE_SCAN_FRAME" ]; then
      printf '%s' "$HOLBUILD_FAKE_SCAN_FRAME" > "$2.scan-0.tmp"
      mv "$2.scan-0.tmp" "$2.scan-0"
      sleep 0.2
    fi
    printf '%s' "${{HOLBUILD_FAKE_RECORD:-{RECORD}}}" > "$2.tmp"
    [ -z "$HOLBUILD_FAKE_RENAME_AFTER" ] || sleep "$HOLBUILD_FAKE_RENAME_AFTER"
    if [ -n "$HOLBUILD_FAKE_PREPARE" ]; then
      printf '%s' "$HOLBUILD_FAKE_PREPARE" > "$2.prepare"
    fi
    mv "$2.tmp" "$2"
    result_file=$2
  fi
  shift
done
if [ -n "$HOLBUILD_FAKE_HOLD" ]; then
  sleep "$HOLBUILD_FAKE_HOLD"
  while [ -n "$HOLBUILD_FAKE_UNLOCK" ] && [ ! -e "$HOLBUILD_FAKE_UNLOCK" ]; do sleep 0.01; done
  : > "$HOLBUILD_FAKE_LOG.released"
fi
# HOLBUILD_FAKE_PUBLISHED: how the upload after a publication=pending result ended, said before the lock goes
if [ -n "$HOLBUILD_FAKE_PUBLISHED" ]; then
  echo "$HOLBUILD_FAKE_PUBLISHED" > "$result_file.published.tmp"
  mv "$result_file.published.tmp" "$result_file.published"
fi
if [ -n "$locker" ]; then
  kill "$locker"; wait "$locker"
  python3 -c 'import fcntl, os, sys, time; fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT); fcntl.lockf(fd, fcntl.LOCK_EX); print(sys.argv[3], file=open(sys.argv[2], "a"), flush=True); time.sleep(600)' "$HOLBUILD_CACHE/post-result.lock" "$HOLBUILD_FAKE_LOG.post" $$ &
  post=$!
  until grep -qx $$ "$HOLBUILD_FAKE_LOG.post" 2>/dev/null; do sleep 0.01; done
fi
# HOLBUILD_FAKE_AFTER: go on for that many seconds after the result, as exec-action publishes for later actions
if [ -n "$HOLBUILD_FAKE_AFTER" ]; then
  trap 'echo $$ >> "$HOLBUILD_FAKE_LOG.termed"; exit 1' TERM
  sleep "$HOLBUILD_FAKE_AFTER" &
  wait
  echo done > "$HOLBUILD_FAKE_LOG.after"
fi
[ -z "$post" ] || kill "$post"
"""
FAKE_MAKEFILE = """bin/holbuild:
\techo build >> "$$FAKE_BUILD_LOG"
\tmkdir -p bin
\tcp fake-holbuild bin/holbuild
\tchmod +x bin/holbuild
"""


def release_tarball(path: Path, version: str, makefile: str = FAKE_MAKEFILE) -> None:
    with tarfile.open(path, "w:gz") as tar:
        for name, text in {"Makefile": makefile, "fake-holbuild": FAKE_HOLBUILD}.items():
            data = text.encode()
            info = tarfile.TarInfo(f"holbuild-{version}/{name}")
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))


def stage_release(tmp_path: Path, server: Server, version: str) -> None:
    release_tarball(tmp_path / f"holbuild-{version}.tar.gz", version)
    server.specs[SPEC] = f"holbuild-action-spec-v1\nholbuild-version={version}\n"


@pytest.fixture
def logs(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> tuple[Path, Path]:
    build_log, holbuild_log = tmp_path / "builds", tmp_path / "holbuild-calls"
    monkeypatch.setenv("FAKE_BUILD_LOG", str(build_log))
    monkeypatch.setenv("HOLBUILD_FAKE_LOG", str(holbuild_log))
    return build_log, holbuild_log


@pytest.fixture(autouse=True)
def roomy_disk(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(telemetry_module, "free_bytes", lambda _path: 100 * GIB)


def releases(tmp_path: Path, server: Server) -> Releases:
    return Releases(str(tmp_path / "releases"), f"file://{tmp_path}/holbuild-{{version}}.tar.gz", server.url, None)



def test_baked_release_needs_no_writable_cache_or_download(tmp_path: Path, server: Server) -> None:
    baked = tmp_path / "baked/v1.2.3/bin/holbuild"
    baked.parent.mkdir(parents=True)
    baked.write_text("#!/bin/sh\nexit 0\n")
    baked.chmod(0o755)
    root = tmp_path / "not-a-directory"
    root.touch()
    release = replace(releases(tmp_path, server), root=str(root), baked_root=str(tmp_path / "baked"))

    assert release.holbuild("1.2.3") == str(baked)
    with pytest.raises(Unreleased):
        release.holbuild("../1.2.3")


@pytest.mark.parametrize("version", ["0.13.52", "0.13.53", "0.13.54", "0.13.55", "0.13.56", "0.13.57"])
def test_old_release_is_rejected_before_baked_lookup(tmp_path: Path, server: Server, version: str) -> None:
    release = releases(tmp_path, server)
    with pytest.raises(Unreleased, match="mandatory action isolation"):
        release.holbuild(version)
    assert not (tmp_path / "releases").exists()


def test_baked_release_must_support_sandbox(tmp_path: Path, server: Server) -> None:
    baked = tmp_path / "baked/v1.2.3/bin/holbuild"
    baked.parent.mkdir(parents=True)
    baked.write_text("#!/bin/sh\nexit 125\n")
    baked.chmod(0o755)
    release = replace(releases(tmp_path, server), baked_root=str(tmp_path / "baked"))
    with pytest.raises(subprocess.CalledProcessError):
        release.holbuild("1.2.3")


@pytest.mark.parametrize("candidate", ["missing", "non-executable", "directory"])
def test_unusable_baked_release_falls_back_to_build(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], candidate: str
) -> None:
    baked = tmp_path / "baked/v1.2.3/bin/holbuild"
    if candidate == "directory":
        baked.mkdir(parents=True)
    elif candidate == "non-executable":
        baked.parent.mkdir(parents=True)
        baked.write_text("unusable")
        baked.chmod(0o644)
    release_tarball(tmp_path / "holbuild-1.2.3.tar.gz", "1.2.3")
    release = replace(releases(tmp_path, server), baked_root=str(tmp_path / "baked"))

    assert release.holbuild("1.2.3") == str(tmp_path / "releases/v1.2.3/bin/holbuild")
    assert logs[0].read_text() == "build\n"


def test_release_is_built_once_for_concurrent_workers(tmp_path: Path, server: Server, logs: tuple[Path, Path]) -> None:
    release_tarball(tmp_path / "holbuild-1.2.3.tar.gz", "1.2.3")
    found: list[str] = []
    threads = [
        threading.Thread(target=lambda: found.append(releases(tmp_path, server).holbuild("1.2.3"))) for _ in range(4)
    ]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()

    assert found == [str(tmp_path / "releases/v1.2.3/bin/holbuild")] * 4
    assert logs[0].read_text() == "build\n"
    assert (tmp_path / "releases/v1.2.3/.complete").exists()


def test_a_release_builds_while_another_version_is_being_built(
    tmp_path: Path, server: Server, logs: tuple[Path, Path]
) -> None:
    hold = tmp_path / "hold"
    hold.touch()
    slow_makefile = FAKE_MAKEFILE.replace(
        "bin/holbuild:\n", f"bin/holbuild:\n\twhile [ -e {hold} ]; do sleep 0.1; done\n"
    )
    release_tarball(tmp_path / "holbuild-1.2.3.tar.gz", "1.2.3", slow_makefile)
    release_tarball(tmp_path / "holbuild-1.2.4.tar.gz", "1.2.4")
    slow = threading.Thread(target=lambda: releases(tmp_path, server).holbuild("1.2.3"))
    slow.start()
    try:
        for _ in range(300):
            if (tmp_path / "releases/v1.2.3/Makefile").exists():
                break
            time.sleep(0.1)
        other = threading.Thread(target=lambda: releases(tmp_path, server).holbuild("1.2.4"), daemon=True)
        other.start()
        other.join(timeout=30)
        assert not other.is_alive()
        assert (tmp_path / "releases/v1.2.4/.complete").exists()
        assert not (tmp_path / "releases/v1.2.3/.complete").exists()
    finally:
        hold.unlink()
        slow.join()


def test_versions_without_a_release_are_refused(tmp_path: Path, server: Server, logs: tuple[Path, Path]) -> None:
    release_tarball(tmp_path / "holbuild-1.2.3-dev.tar.gz", "1.2.3-dev")
    for version in ["1.2.4", "1.2.3-dev"]:
        with pytest.raises(Unreleased):
            releases(tmp_path, server).holbuild(version)
    assert not logs[0].exists()


def worker_args(tmp_path: Path, server: Server, *extra: str) -> argparse.Namespace:
    return parse_args(
        [
            "--coordinator",
            server.url,
            "--remote-cache",
            server.url,
            "--cache-limit-gb",
            "50",
            "--share-heaps",
            "--holbuild-releases-dir",
            str(tmp_path / "releases"),
            *extra,
        ]
    )


def claim() -> Claim:
    return Claim(attempt_token="t1", spec_sha256=SPEC, input_key="6" * 64, theory="pkg:A", lease_s=3)


def run_default_action(tmp_path: Path, server: Server) -> bool:
    return run_one(
        Coordinator(server.url, "w"), worker_args(tmp_path, server), releases(tmp_path, server),
        Protection(None, None), claim(), Phases(),
    )


@pytest.mark.parametrize("status", [503, 404, 422])
def test_scanning_build_reports_result_when_frame_endpoint_is_unavailable(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch, status: int
) -> None:
    stage_release(tmp_path, server, "0.15.92")
    server.specs[SPEC] += "option scan-failures=5\n"
    server.build_frame_status = status
    record = RECORD.replace("status=built\n", "status=failed\nfailure=proof\n")
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    monkeypatch.setenv("HOLBUILD_FAKE_RECORD", record)
    monkeypatch.setenv("HOLBUILD_FAKE_SCAN_FRAME", f"edit-failure\t{'a' * 64}\t{'b' * 64}\t{{}}")
    monkeypatch.setenv("HOLBUILD_FAKE_AFTER", "0.5")

    def result_written() -> None:
        args = logs[1].read_text().split()
        wait_for_file(Path(args[args.index("--result") + 1]))

    server.build_frame_answering = result_written
    # Let an unbounded retry eventually escape so a regression fails instead of hanging the suite.
    recovery = threading.Timer(15, lambda: setattr(server, "build_frame_status", 200))
    recovery.start()
    try:
        run_one(
            Coordinator(server.url, "w"), worker_args(tmp_path, server), releases(tmp_path, server),
            Protection(None, None), replace(claim(), batch_id="scan-batch"), Phases(),
        )
        assert server.completed == [record]
        assert server.build_frame_posts == 1 and server.build_frame_status == status
    finally:
        recovery.cancel()
        recovery.join()


@pytest.mark.parametrize("wake_on", ["result", "drain"])
def test_scanning_build_frame_retry_wakes_before_the_backoff(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch, wake_on: str,
) -> None:
    stage_release(tmp_path, server, "0.15.92")
    server.specs[SPEC] += "option scan-failures=5\n"
    server.build_frame_status = 503
    record = RECORD.replace("status=built\n", "status=failed\nfailure=proof\n")
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    monkeypatch.setenv("HOLBUILD_FAKE_RECORD", record)
    monkeypatch.setenv("HOLBUILD_FAKE_SCAN_FRAME", f"edit-failure\t{'a' * 64}\t{'b' * 64}\t{{}}")
    monkeypatch.setenv("HOLBUILD_FAKE_RENAME_AFTER", "1.5")
    monkeypatch.setattr(runner, "COMPLETE_RETRY_DELAYS", (10.0, 10.0))
    coordinator = Coordinator(server.url, "w")
    answered = threading.Event()
    server.build_frame_answering = answered.set
    def drain_after_refusal() -> None:
        if answered.wait(5):
            time.sleep(0.5)
            coordinator.drain.request()
    drain_thread = threading.Thread(target=drain_after_refusal) if wake_on == "drain" else None
    if drain_thread is not None:
        drain_thread.start()
    start = time.monotonic()
    try:
        run_one(
            coordinator, worker_args(tmp_path, server), releases(tmp_path, server),
            Protection(None, None), replace(claim(), batch_id="scan-batch"), Phases(),
        )
        assert server.completed == [record] and server.build_frame_posts == 1
        assert time.monotonic() - start < 8
    finally:
        if drain_thread is not None:
            drain_thread.join()


@contextlib.contextmanager
def running_worker(tmp_path: Path, server: Server, drain: str, *extra: str) -> Iterator[subprocess.Popen[bytes]]:
    env = {**os.environ, "REMOTE_EXEC_WORKER_TOKEN": "w", "HOLBUILD_CACHE": str(tmp_path / "cache")}
    with (tmp_path / "worker.log").open("wb") as log:
        process = subprocess.Popen(
            [sys.executable, "-m", "remote_exec.worker", "--coordinator", server.url, "--remote-cache", server.url,
             "--cache-limit-gb", "50", "--holbuild-releases-dir", str(tmp_path / "releases"),
             "--holbuild-source-url", f"file://{tmp_path}/holbuild-{{version}}.tar.gz", "--drain-seconds", drain, *extra],
            env=env, stdout=log, stderr=log, start_new_session=True,
        )
        try:
            yield process
        finally:
            if process.poll() is None:
                lifecycle.stop_group(process)


@pytest.mark.parametrize("work_class", ["build", "run"])
def test_last_ordinary_worker_keeps_an_open_claim_while_preparing(
    preparation_host: PreparationHost, work_class: str,
) -> None:
    h = preparation_host
    pending = h.edit()
    h.enqueue(h.queue("answered"), pending)
    h.sink.hold_claim = threading.Event()
    spec_type = "action" if work_class == "build" else "run"
    spec_text = f"holbuild-{spec_type}-spec-v1\nholbuild-version={VERSION}\n"
    digest = hashlib.sha256(spec_text.encode()).hexdigest()
    h.sink.specs[digest] = spec_text
    with running_worker(h.root, h.sink, "0", "--cooperate-dir", str(h.memory.dir),
                        "--baked-releases", h.releases.baked_root) as worker:
        wait_for_file(h.started)
        assert h.sink.claim_started.wait(5)
        assert not h.lease_free()
        h.sink.next_claim = replace(claim(), spec_sha256=digest)
        began = time.monotonic_ns()
        try:
            h.sink.hold_claim.set()
            started = h.root / "foreground-started"
            wait_for_file(started)
            child_start, preparation_released = started.read_text().split()
            elapsed = (int(child_start) - began) / 1_000_000_000
            print(f"last loop {work_class} claim to foreground child took {elapsed * 1000:.1f} ms")
            assert elapsed < 0.1
            assert preparation_released == "True"
            assert h.lease_free()
            assert h.terminal(pending)["reason"] == "foreground"
            assert len(h.started.read_text().splitlines()) == 1
        finally:
            worker.send_signal(signal.SIGTERM)
    assert h.sink.claims


def test_preparation_releases_its_group_on_worker_death(preparation_host: PreparationHost) -> None:
    h = preparation_host
    h.enqueue(h.queue("answered"), h.edit())
    h.sink.hold_claim = threading.Event()
    with running_worker(h.root, h.sink, "0", "--cooperate-dir", str(h.memory.dir),
                        "--baked-releases", h.releases.baked_root) as worker:
        wait_for_file(h.started)
        group = int(h.driver_pid.read_text())
        assert not h.lease_free()
        try:
            worker.kill()
            worker.wait(timeout=2)
            deadline = time.monotonic() + 0.3
            while not h.lease_free() and time.monotonic() < deadline:
                time.sleep(0.005)
            assert h.lease_free()
        finally:
            h.sink.hold_claim.set()
            if not h.lease_free():
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(group, signal.SIGKILL)


def test_preparation_marker_write_failure_preserves_the_foreground_edit(
    preparation_host: PreparationHost, monkeypatch: pytest.MonkeyPatch,
) -> None:
    h = preparation_host
    monkeypatch.setenv("REMOTE_EXEC_WORKER_TOKEN", "w")
    monkeypatch.setenv("HOLBUILD_CACHE", str(h.cache))
    monkeypatch.setattr(cli, "parse_args", lambda: worker_args(
        h.root, h.sink, "--cooperate-dir", str(h.memory.dir), "--baked-releases", h.releases.baked_root,
    ))
    pending, foreground = h.edit(), h.edit()
    inbox = h.queue("answered")
    h.enqueue(inbox, pending)
    real_replace = Path.replace
    failed = False

    def replace_file(path: Path, target: Path) -> Path:
        nonlocal failed
        if target.parent == inbox.latest:
            failed = True
            raise OSError(errno.ENOSPC, "disk full")
        return real_replace(path, target)

    monkeypatch.setattr(Path, "replace", replace_file)
    claims = iter([foreground])
    ran: list[CallClaim] = []

    def wait_for_claim(*_: object) -> ClaimResult:
        work = next(claims, None)
        if work is None:
            raise KeyboardInterrupt
        wait_for_file(h.started)
        assert not h.lease_free()
        return ClaimResult(call=work)

    def run_call(
        _coordinator: Coordinator, _args: argparse.Namespace, _releases: Releases, _protection: Protection,
        call: CallClaim, *_rest: object, reaper: runner.Reaper | None = None, received: float,
    ) -> bool:
        ran.append(call)
        return False

    monkeypatch.setattr(Coordinator, "claim", wait_for_claim)
    monkeypatch.setattr(cli, "run_call", run_call)
    with pytest.raises(KeyboardInterrupt):
        cli.main()
    assert failed and ran == [foreground]
    assert h.terminal(pending)["reason"] == "newer_request"
    assert h.lease_free()


def test_check_worker_waits_for_starting_charges_before_claiming(
    host: Host, tmp_path: Path, server: Server, logs: tuple[Path, Path],
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    host.lease(3 * GIB, age_s=0)
    host.available(8192 << 20)
    server.next_claim = claim()
    with running_worker(
        tmp_path, server, "5", "--checks-only", "--host-workers", "16", "--cooperate-dir", str(host.dir),
    ) as process:
        deadline = time.monotonic() + 5
        while not server.reports and process.poll() is None and time.monotonic() < deadline:
            time.sleep(0.01)
        assert server.reports, (tmp_path / "worker.log").read_text()
        assert not server.claims
        assert not logs[1].exists()
        host.available(9216 << 20)
        wait_for_file(logs[1])
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=10) == 0, (tmp_path / "worker.log").read_text()
    assert len(server.claims) == 1
    assert parse_result(server.completed[0]).status == "built"


@pytest.mark.parametrize(("mib", "starting", "refusal"), [
    (6143, False, "under_floor"),
    (6144, False, None),
    (8192, True, "starting_charges"),
    (9216, True, None),
])
def test_check_worker_rechecks_memory_on_a_held_lease(
    host: Host, tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str], mib: int, starting: bool, refusal: str | None,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    host.available(mib << 20)
    if starting:
        host.lease(3 * GIB, age_s=0)
    args = worker_args(
        tmp_path, server, "--checks-only", "--host-workers", "16", "--cooperate-dir", str(host.dir),
    )
    action = claim()
    run_one(
        Coordinator(server.url, "w"), args, releases(tmp_path, server),
        Protection(None, None), action, Phases(),
    )
    reported, = map(parse_result, server.completed)
    assert logs[1].exists() == (refusal is None)
    if refusal is None:
        assert reported.status == "built"
    else:
        assert reported.failure == "memory_refused"
        assert reported.detail == refusal

    prefix = "holbuild-check-start-memory-v1 "
    (memory_line,) = (line for line in capsys.readouterr().err.splitlines() if line.startswith(prefix))
    record = json.loads(memory_line.removeprefix(prefix))
    assert (record["attempt"], record["caller"], record["decision"]) == (
        action.attempt_token, "repeat_check", refusal or "pass",
    )


def test_eight_check_workers_start_only_four_actions_under_memory_pressure(
    host: Host, tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    host.available(16 * GIB)
    unlock = tmp_path / "unlock"
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    monkeypatch.setenv("HOLBUILD_FAKE_HOLD", "0")
    monkeypatch.setenv("HOLBUILD_FAKE_UNLOCK", str(unlock))
    start = threading.Barrier(8)

    def run(index: int) -> bool:
        args = worker_args(
            tmp_path, server, "--checks-only", "--host-workers", "32", "--cooperate-dir", str(host.dir),
            "--name", f"check-{index}",
        )
        worker = Coordinator(server.url, "w")
        action = replace(claim(), attempt_token=f"token-{index}", lease_s=30)
        start.wait(timeout=10)
        return run_one(worker, args, releases(tmp_path, server), Protection(None, None), action, Phases())

    with ThreadPoolExecutor(max_workers=8) as pool:
        actions = [pool.submit(run, index) for index in range(8)]
        try:
            deadline = time.monotonic() + 15
            while len(server.completed) < 8 and time.monotonic() < deadline:
                time.sleep(0.01)
            reported = list(map(parse_result, server.completed))
            assert [r.detail for r in reported if r.failure == "memory_refused"] == ["starting_charges"] * 4
            assert sum(r.status == "built" for r in reported) == 4
            assert len(logs[1].read_text().splitlines()) == 4
        finally:
            unlock.touch()
        for action in actions:
            action.result(timeout=10)


def admission_events(stderr: str) -> list[AdmissionShadow]:
    prefix = "holbuild-admission-shadow-v1 "
    return [AdmissionShadow(**json.loads(line.removeprefix(prefix))) for line in stderr.splitlines()
            if line.startswith(prefix)]


@pytest.mark.parametrize(
    ("case", "release_at", "shadow_at"),
    [
        ("short-at-spawn", 120, 120),
        ("short-after-spawn", 130, 130),
        ("healthy-blip", 166, 122),
        ("busy-lock", 122, 122),
        ("unreadable", 166, 166),
        ("missing-field", 166, 166),
        ("gap-before-lease", None, None),
        ("unknown-at-spawn", 121, 121),
        ("lease-during-sample", None, None),
        ("watch-moved", None, None),
        ("watch-overflow", None, None),
        ("watch-unavailable", None, None),
        ("lease-lost", None, None),
        ("checks-only", None, None),
        ("no-cooperate-dir", None, None),
        ("protection-refused", None, None),
    ],
)
def test_ordinary_worker_releases_only_after_sustained_shortage_before_the_first_lease(
    tmp_path: Path, server: Server, host: Host, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str], case: str, release_at: int | None, shadow_at: int | None,
) -> None:
    stage_release(tmp_path, server, "0.15.70")
    gate = tmp_path / "action-gate"
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    monkeypatch.setenv("HOLBUILD_FAKE_LEASE", str(gate))
    host.lease(3 * GIB)
    short_at_spawn = case not in ("short-after-spawn", "checks-only", "unknown-at-spawn")
    if short_at_spawn:
        host.available(10 * GIB)
    if case == "unknown-at-spawn":
        host.meminfo.write_text("MemTotal: 67108864 kB\n")
    worker = Coordinator(server.url, "w")
    action = replace(claim(), batch_id="batch-1", lease_s=30 if case == "lease-lost" else 300)
    wake = worker.drain.wake
    wait = wake.wait
    tick = 0
    monkeypatch.setattr(runner, "time", SimpleNamespace(monotonic=lambda: 1000.0 + tick))
    monkeypatch.setattr(admission, "now_us", lambda: (1000 + tick) * 1_000_000)
    monkeypatch.setattr(runner, "now_us", admission.now_us)

    if case in ("lease-during-sample", "gap-before-lease"):
        shortfall = telemetry_module.HostMemory.shortfall

        def admit_during_sample(memory: telemetry_module.HostMemory, charge: int) -> str | None:
            if tick == (150 if case == "gap-before-lease" else 120):
                pid = int(logs[1].with_suffix(".pid").read_text())
                lease = host.dir / f"lease-{pid:X}-1"
                lease.touch()
                lease.unlink()
            return shortfall(memory, charge)

        monkeypatch.setattr(telemetry_module.HostMemory, "shortfall", admit_during_sample)
    if case == "watch-overflow":
        read = DirectoryWatch.read

        def overflow(watch: DirectoryWatch) -> Iterator[bytes]:
            yield from read(watch)
            if tick == 30:
                yield struct.pack("=iIII", -1, 0x4000, 0, 0)

        monkeypatch.setattr(DirectoryWatch, "read", overflow)
    if case == "watch-unavailable":
        init = DirectoryWatch.__init__

        def unavailable(watch: DirectoryWatch, directory: str, mask: int) -> None:
            if directory == str(host.dir):
                raise OSError(errno.ENOSPC, "watch limit")
            init(watch, directory, mask)

        monkeypatch.setattr(DirectoryWatch, "__init__", unavailable)

    with (host.dir / "lock").open() as lock:
        def wait_tick(timeout: float | None = None) -> bool:
            nonlocal tick
            if tick == 170:
                return wait(timeout)
            if tick == 0:
                wait_for_file(logs[1].with_suffix(".ready"))
            tick += 1
            if (case, tick) in (("short-after-spawn", 10), ("checks-only", 1), ("unknown-at-spawn", 1)):
                host.available(10 * GIB)
            if case in ("healthy-blip", "unreadable", "missing-field") and tick == 46:
                host.available(10 * GIB)
            if case == "healthy-blip" and tick == 45:
                host.available(40 * GIB)
            if case == "unreadable" and tick == 45:
                host.meminfo.unlink()
            if case == "missing-field" and tick == 45:
                host.meminfo.write_text("MemTotal: 67108864 kB\n")
            if case == "gap-before-lease" and tick == 60:
                host.meminfo.unlink()
            if case == "gap-before-lease" and tick == 61:
                host.available(10 * GIB)
            if case == "watch-moved" and tick == 30:
                host.dir.rename(host.dir.with_suffix(".old"))
                host.dir.mkdir()
                (host.dir / "lock").touch()
                host.lease(3 * GIB)
            if case == "busy-lock" and tick in (40, 41):
                fcntl.flock(lock, fcntl.LOCK_EX if tick == 40 else fcntl.LOCK_UN)
            if tick == 170:
                for suffix in (".before", ".hol", ".after"):
                    gate.with_suffix(suffix).touch()
                # The fake clock stays put while the child picks up the gates.
            return False

        monkeypatch.setattr(wake, "wait", wait_tick)
        extra = ["--name", "ordinary"]
        if case != "no-cooperate-dir":
            extra += ["--cooperate-dir", str(host.dir)]
        if case == "checks-only":
            extra += ["--checks-only", "--host-workers", "16"]
        if case == "protection-refused":
            server.protection_reply = {"failure": {"Reason": "DEPLOYMENT_BLOCKED"}}
        retry = run_one(worker, worker_args(tmp_path, server, *extra), releases(tmp_path, server),
                        Protection(None, server.url), action, Phases())

    stderr = capsys.readouterr().err
    rows = admission_events(stderr)
    if case == "lease-lost":
        [lost] = rows
        assert not server.completed and lost.lost
        assert lost.report_us is lost.ack_us is lost.applied is lost.status is None
        assert lost.would_release_us is lost.expiry_us is None
        return
    [record] = server.completed
    if case in ("checks-only", "no-cooperate-dir", "protection-refused"):
        assert not rows
    else:
        [row] = rows
        assert row.attempt == action.attempt_token and row.batch == action.batch_id
        assert row.spawn_us == 1_000_000_000
        assert row.short_at_spawn is (None if case in ("watch-unavailable", "unknown-at-spawn") else short_at_spawn)
        assert row.would_release_us == (None if shadow_at is None else (1000 + shadow_at) * 1_000_000)
        assert row.expiry_us == (None if release_at is None else (1000 + release_at) * 1_000_000)
        assert row.status == parse_result(record).status and row.failure == parse_result(record).failure
        assert row.applied and not row.lost and row.report_us <= row.ack_us
        if case == "lease-during-sample":
            assert row.end == "lease" and row.end_us == 1_120_000_000
        if case == "gap-before-lease":
            assert row.end == "lease" and row.end_us == 1_150_000_000
            assert row.short_seconds == 89 and row.first_unknown_us == 1_060_000_000
        elif case in ("unreadable", "missing-field"):
            assert row.first_unknown_us == 1_045_000_000
        else:
            assert row.first_unknown_us is None
        if case in ("watch-moved", "watch-overflow"):
            assert row.end == "watch_lost"
        if case == "healthy-blip":
            assert row.short_seconds == 164
        if case == "short-after-spawn":
            assert row.first_short_us == 1_010_000_000
    assert retry == (case == "protection-refused")
    if case == "protection-refused":
        assert parse_result(record).failure == "declined"
        assert not logs[1].exists()
    elif release_at is None:
        assert record == RECORD
    else:
        result = parse_result(record)
        assert result.failure == "memory_refused"
        assert result.detail is not None and "MemAvailable" in result.detail
        assert tick == release_at
        [event] = [line for line in stderr.splitlines() if line.startswith("admission-wait-expired")]
        pid = logs[1].with_suffix(".pid").read_text().strip()
        assert f"batch=batch-1 theory='pkg:A' spec={SPEC} worker='ordinary' exec_pid={pid}" in event
        assert f"seconds_since_spawn={release_at}.000 short_at_spawn={str(short_at_spawn).lower()}" in event


@pytest.mark.parametrize("term_record", ["kill", INTERRUPTED, RECORD, failed_record(SPEC, "proof")],
                         ids=["recordless-sigkill", "interrupted", "built", "proof-failure"])
def test_memory_refusal_preserves_a_completed_result_written_during_stop(
    tmp_path: Path, server: Server, host: Host, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str], term_record: str,
) -> None:
    stage_release(tmp_path, server, "0.15.70")
    gate = tmp_path / "action-gate"
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    monkeypatch.setenv("HOLBUILD_FAKE_LEASE", str(gate))
    monkeypatch.setenv("HOLBUILD_FAKE_TERM_RECORD", term_record)
    host.lease(3 * GIB)
    host.available(10 * GIB)
    worker = Coordinator(server.url, "w")
    wait = worker.drain.wake.wait
    tick = 0
    monkeypatch.setattr(runner, "time", SimpleNamespace(monotonic=lambda: 1000.0 + tick))

    def wait_tick(timeout: float | None = None) -> bool:
        nonlocal tick
        if tick == 121:
            return wait(timeout)
        if tick == 0:
            wait_for_file(logs[1].with_suffix(".ready"))
        tick += 1
        if tick == 121:
            # Let the control finish even when the worker has no admission bound.
            for suffix in (".before", ".hol", ".after"):
                gate.with_suffix(suffix).touch()
        return False

    monkeypatch.setattr(worker.drain.wake, "wait", wait_tick)
    assert not run_one(worker, worker_args(tmp_path, server, "--cooperate-dir", str(host.dir)),
                       releases(tmp_path, server), Protection(None, None), replace(claim(), lease_s=300), Phases())
    [record] = server.completed
    if term_record in ("kill", INTERRUPTED):
        assert parse_result(record).failure == "memory_refused"
    else:
        assert record == term_record
    assert tick == 120
    [row] = admission_events(capsys.readouterr().err)
    assert row.would_release_us <= row.expiry_us <= row.report_us
    assert row.status == parse_result(record).status and row.failure == parse_result(record).failure


@pytest.mark.parametrize(("status", "applied"), [(200, True), (200, False), (200, None), (409, False), (422, None)])
def test_admission_shadow_reports_fast_results_and_acknowledgement(
    tmp_path: Path, server: Server, host: Host, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str], status: int, applied: bool | None,
) -> None:
    stage_release(tmp_path, server, "0.15.70")
    host.lease(3 * GIB)
    host.available(10 * GIB)
    record = RECORD + "peak-rss-mb=123\nphase-ms=holstart:456,holadmit:12,rebuilt:1\n"
    monkeypatch.setenv("HOLBUILD_FAKE_RECORD", record)
    monkeypatch.setattr(telemetry_module.ActionMemory, "peak_mb", lambda _: 88)
    worker = Coordinator(server.url, "w")
    server.complete_status = status
    server.complete_applied = applied
    args = worker_args(tmp_path, server, "--cooperate-dir", str(host.dir))
    if status == 422:
        with pytest.raises(RuntimeError):
            run_one(worker, args, releases(tmp_path, server), Protection(None, None), claim(), Phases())
    else:
        assert not run_one(worker, args, releases(tmp_path, server), Protection(None, None), claim(), Phases())
        assert server.completed == ([record] if status == 200 else [])
    [row] = admission_events(capsys.readouterr().err)
    assert row.short_at_spawn is True and row.would_release_us is None
    assert row.first_short_us == row.spawn_us <= row.end_us <= row.report_us
    assert row.applied is applied and (row.ack_us is None) == (applied is None)
    assert row.status == "built" and row.rebuilt == 1
    assert row.holstart_ms == 456 and row.holadmit_ms == 12
    assert row.peak_rss_mb == 123 and row.peak_anon_mb == 88


# What the worker reports of an action it stopped at its drain deadline.
DRAINED = failed_record(SPEC, "unavailable", "the worker's drain deadline passed before exec-action finished")


@pytest.mark.parametrize(("drain", "expected"), [("5", RECORD), ("0", DRAINED)])
def test_sigterm_finishes_or_releases_the_action_without_claiming_again(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], drain: str, expected: str,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    server.next_claim = claim()
    with running_worker(tmp_path, server, drain) as process:
        wait_for_file(logs[1])
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=10) == 0, (tmp_path / "worker.log").read_text()
    assert server.completed == [expected]
    assert len(server.claims) == 1


@pytest.mark.parametrize("share_heaps", [False, True])
def test_sigterm_kills_descendants_that_ignore_term_and_repeated_signals_do_not_reset_the_drain(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch, share_heaps: bool,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    server.next_claim = claim()
    monkeypatch.setenv("HOLBUILD_FAKE_HANG", "1")
    child_file = Path(f"{logs[1]}.child")
    with running_worker(tmp_path, server, "0.1", *(["--share-heaps"] if share_heaps else [])) as process:
        wait_for_file(child_file)
        group = int(Path(f"{logs[1]}.pid").read_text())
        try:
            process.send_signal(signal.SIGTERM)
            time.sleep(0.2)
            process.send_signal(signal.SIGTERM)
            assert process.wait(timeout=15) == 0, (tmp_path / "worker.log").read_text()
            assert exit_state(int(child_file.read_text())) in ("Z", None)
        finally:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(group, signal.SIGKILL)
    assert server.completed == [DRAINED]
    assert len(server.claims) == 1


@pytest.mark.parametrize("share_heaps", [False, True])
@pytest.mark.parametrize(("stop", "scan"), [("drain", False), ("lease-loss", False), ("drain", True)])
def test_an_interrupted_action_publishes_its_checkpoints_and_reports_its_log(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch, stop: str,
    share_heaps: bool, scan: bool,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    server.next_claim = claim()
    monkeypatch.setenv("HOLBUILD_FAKE_PUBLISH", "1")
    scan_log = "scan-log=4 8\n" if scan else ""
    monkeypatch.setenv("HOLBUILD_FAKE_TERM_RECORD", INTERRUPTED + scan_log)
    with running_worker(tmp_path, server, "0", *(["--share-heaps"] if share_heaps else [])) as process:
        wait_for_file(Path(f"{logs[1]}.ready"))
        if stop == "drain":
            process.send_signal(signal.SIGTERM)
        else:
            server.lease_lost = True
        wait_for_file(Path(f"{logs[1]}.published"))
        if stop == "lease-loss":
            process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=10) == 0, (tmp_path / "worker.log").read_text()
    assert server.completed == ([f"{DRAINED}{LOG}\n{scan_log}"] if stop == "drain" else [INTERRUPTED])


def test_the_result_is_reported_before_exec_action_exits_and_a_lost_lease_then_stops_nothing(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    server.next_claim = claim()
    monkeypatch.setenv("HOLBUILD_FAKE_AFTER", "4")
    log = tmp_path / "worker.log"
    with running_worker(tmp_path, server, "0", "--share-heaps") as process:
        deadline = time.monotonic() + 20
        while not server.completed and time.monotonic() < deadline:
            time.sleep(0.05)
        assert server.completed == [RECORD], log.read_text()
        assert not Path(f"{logs[1]}.after").exists()
        # The token is stale once completed; the worker no longer heartbeats, so this is never seen.
        server.lease_lost = True
        exit_message = "exit 0 after the result"
        deadline = time.monotonic() + 10
        while exit_message not in (output := log.read_text()) and time.monotonic() < deadline:
            time.sleep(0.05)
        assert exit_message in output, output
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=10) == 0, log.read_text()
    assert server.completed == [RECORD]
    assert not Path(f"{logs[1]}.termed").exists()


@pytest.mark.parametrize("follow_on", ["waiting_for_post_result_lock", "exits"])
def test_the_worker_claims_again_without_stopping_the_previous_post_result_work(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
    follow_on: str,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    server.next_claim = claim()
    monkeypatch.setenv("HOLBUILD_FAKE_LOCK", "1")
    monkeypatch.setenv("HOLBUILD_FAKE_HOLD", "2")
    monkeypatch.setenv("HOLBUILD_FAKE_AFTER", "60")
    if follow_on == "exits":
        monkeypatch.setenv("HOLBUILD_FAKE_ONCE", "1")
    pid, termed = Path(f"{logs[1]}.pid"), Path(f"{logs[1]}.termed")
    post = Path(f"{logs[1]}.post")

    def until(done: Callable[[], bool]) -> None:
        deadline = time.monotonic() + 20
        while not done() and time.monotonic() < deadline:
            time.sleep(0.05)

    with running_worker(tmp_path, server, "0") as process:
        until(lambda: len(server.claims) >= 2 and post.exists())
        assert server.completed == [RECORD], (tmp_path / "worker.log").read_text()
        assert len(server.claims) >= 2, (tmp_path / "worker.log").read_text()
        # Not at the result: only once exec-action let go of the lock.
        assert Path(f"{logs[1]}.released").exists()
        first = pid.read_text().strip()
        assert Path(f"/proc/{first}").exists()
        server.next_claim = claim()
        until(lambda: len(server.completed) == 2)
        assert server.completed == [RECORD, RECORD], (tmp_path / "worker.log").read_text()
        second = pid.read_text().strip()
        assert second != first
        until(lambda: not Path(f"/proc/{second}").exists())
        assert not Path(f"/proc/{second}").exists()
        claims = len(server.claims)
        until(lambda: len(server.claims) > claims)
        assert len(server.claims) > claims, (tmp_path / "worker.log").read_text()
        assert post.read_text().split() == [first], (tmp_path / "worker.log").read_text()
        assert not termed.exists()
        assert Path(f"/proc/{first}").exists()
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=10) == 0, (tmp_path / "worker.log").read_text()
    assert termed.read_text().split() == [first]
    assert not Path(f"/proc/{first}").exists()


PENDING_RECORD = f"holbuild-action-result-v1\nspec={SPEC}\ninput-key={'6' * 64}\nstatus=failed\nfailure=proof\n" \
    "publication=pending\n"


@pytest.mark.parametrize("upload", ["ok", "failed"])
@pytest.mark.parametrize("scope", ["prefix", "deps"])
def test_a_failed_check_answering_before_its_upload_holds_the_slot_until_the_upload_ends_and_reports_how(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch, upload: str, scope: str,
) -> None:
    stage_release(tmp_path, server, "0.15.41")
    server.next_claim = claim()
    record = PENDING_RECORD
    expected = PENDING_RECORD
    if scope == "deps":
        deps = "d" * 64
        server.specs[SPEC] += f"deps-key={deps}\n"
        record += "publication-scope=deps\n"
        expected = record + f"deps-key={deps}\n"
    monkeypatch.setenv("HOLBUILD_FAKE_RECORD", record)
    monkeypatch.setenv("HOLBUILD_FAKE_LOCK", "1")
    monkeypatch.setenv("HOLBUILD_FAKE_HOLD", "2")
    monkeypatch.setenv("HOLBUILD_FAKE_PUBLISHED", upload)
    with running_worker(tmp_path, server, "0", "--share-heaps") as process:
        deadline = time.monotonic() + 20
        while (len(server.claims) < 2 or not server.published) and time.monotonic() < deadline:
            time.sleep(0.05)
        log = (tmp_path / "worker.log").read_text()
        assert server.completed == [expected], log
        assert "--answer-before-upload" in logs[1].read_text().split()
        assert server.published == [("t1", upload == "ok", 1)], log
        assert server.lease_posts.index("complete") < server.lease_posts.index("published")
        assert len(server.claims) >= 2, log
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=10) == 0, (tmp_path / "worker.log").read_text()
    assert len(server.published) == 1


def test_a_result_with_nothing_pending_reports_no_upload(
    tmp_path: Path, server: Server, logs: tuple[Path, Path],
) -> None:
    stage_release(tmp_path, server, "0.15.41")
    run_one(Coordinator(server.url, "w"), worker_args(tmp_path, server), releases(tmp_path, server),
            Protection(None, None), replace(claim(), lease_s=30), Phases())
    assert server.completed == [RECORD]
    assert server.published == []


def test_start_memory_is_sampled_after_the_legacy_launch_guard(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    meminfo = tmp_path / "meminfo"
    meminfo.write_text("MemTotal: 10485760 kB\nMemAvailable: 8388608 kB\n")
    monkeypatch.setenv("HOLBUILD_TEST_MEMINFO", str(meminfo))
    stage_release(tmp_path, server, "0.15.41")

    waiting = threading.Event()
    server.hold_claim = waiting
    try:
        with running_worker(tmp_path, server, "0") as process:
            assert server.claim_started.wait(10)
            guard = tmp_path / "cache/action-locks/legacy-manifests.lock"
            with guard.open("r+") as locked:
                fcntl.lockf(locked, fcntl.LOCK_EX | fcntl.LOCK_NB)
                info = os.fstat(locked.fileno())
                identity = f"{os.major(info.st_dev):02x}:{os.minor(info.st_dev):02x}:{info.st_ino}"
                waiter = ["->", "POSIX", "ADVISORY", "READ", str(process.pid), identity]
                server.next_claim = replace(claim(), lease_s=30)
                waiting.set()
                deadline = time.monotonic() + 10
                while not any(line.split()[1:7] == waiter for line in Path("/proc/locks").read_text().splitlines()):
                    assert time.monotonic() < deadline, (tmp_path / "worker.log").read_text()
                    time.sleep(0.02)
                assert not logs[1].exists()
                meminfo.write_text("MemTotal: 10485760 kB\nMemAvailable: 9437184 kB\n")

            deadline = time.monotonic() + 10
            while not server.completed:
                assert time.monotonic() < deadline, (tmp_path / "worker.log").read_text()
                time.sleep(0.02)
            assert server.completed == [RECORD]
    finally:
        waiting.set()
    sample, = server.start_memory
    reading, age = sample.split(",")
    assert int(reading) == 9 << 30 and float(age) >= 0


def test_a_stalled_upload_is_stopped_at_the_post_result_bound_and_reported_failed(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage_release(tmp_path, server, "0.15.41")
    monkeypatch.setenv("HOLBUILD_FAKE_RECORD", PENDING_RECORD)
    monkeypatch.setenv("HOLBUILD_FAKE_LOCK", "1")
    monkeypatch.setenv("HOLBUILD_FAKE_HOLD", "60")
    (tmp_path / "cache").mkdir()
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    monkeypatch.setattr(runner, "POST_RESULT_SECONDS", 1.0)
    probe_lock = runner.released
    lock_probe_entered = False

    def probe_after_stop(lock: str) -> bool:
        nonlocal lock_probe_entered
        lock_probe_entered = True
        deadline = time.monotonic() + 10
        while not probe_lock(lock):
            assert time.monotonic() < deadline
            time.sleep(0.01)
        return True

    monkeypatch.setattr(runner, "released", probe_after_stop)
    reaper = runner.Reaper(lifecycle.Drain(), str(tmp_path / "cache" / "action.lock"))
    started = time.monotonic()
    run_one(Coordinator(server.url, "w"), worker_args(tmp_path, server), releases(tmp_path, server),
            Protection(None, None), replace(claim(), lease_s=30), Phases(), reaper=reaper)
    assert time.monotonic() - started < 30
    # Never handed to the reaper: it held the action root until it was stopped.
    assert lock_probe_entered
    assert reaper.running is None
    deadline = time.monotonic() + 10
    while not server.published and time.monotonic() < deadline:
        time.sleep(0.05)
    assert server.completed == [PENDING_RECORD]
    assert server.published == [("t1", False, 0)]


@pytest.mark.parametrize("status,applied", [(200, True), (200, False), (200, None), (409, None)])
@pytest.mark.parametrize("late_result", [False, True])
def test_a_pending_result_reports_its_upload_end_and_prepares_only_after_application(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
    status: int, applied: bool | None, late_result: bool,
) -> None:
    stage_release(tmp_path, server, "0.15.41")
    server.complete_status = status
    server.complete_applied = applied
    source = PreparationSource("1" * 64, "A" * 16, SPEC, "1" * 24)
    record = PENDING_RECORD + f"{LOG}\nproof-source={source.file} {'2' * 64}\nproof-attempt={source.attempt}\n"
    monkeypatch.setenv("HOLBUILD_FAKE_RECORD", record)
    monkeypatch.setenv("HOLBUILD_FAKE_PREPARE", json.dumps(asdict(source)))
    monkeypatch.setenv("HOLBUILD_FAKE_PUBLISHED", "ok")
    monkeypatch.setenv("HOLBUILD_FAKE_HOLD", "3")
    read_result = runner.read_result
    withheld = False

    def after_exit(path: str) -> str | None:
        nonlocal withheld
        try:
            os.kill(int(Path(f"{logs[1]}.pid").read_text()), 0)
        except (FileNotFoundError, ValueError, ProcessLookupError):
            return read_result(path)
        withheld |= read_result(path) == record
        return None

    if late_result:
        monkeypatch.setattr(runner, "read_result", after_exit)
    preparation = Mock(spec=PreparationQueue)
    action = replace(claim(), lease_s=30)
    args = worker_args(tmp_path, server, "--max-heap", "4096")
    run_one(Coordinator(server.url, "w"), args, releases(tmp_path, server),
            Protection(None, None), action, Phases(), preparations=preparation)
    assert withheld == late_result
    assert server.completed == ([record] if status == 200 else [])
    assert server.published == [("t1", True, 0)]
    assert [post for post in server.lease_posts if post != "heartbeat"] == ["complete", "published"]
    if applied is True:
        preparation.offer_build.assert_called_once_with(action, source, 4096)
    else:
        preparation.offer_build.assert_not_called()


def test_pending_upload_is_reported_in_cleanup_when_completion_raises(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage_release(tmp_path, server, "0.15.41")
    server.complete_status = 400
    monkeypatch.setenv("HOLBUILD_FAKE_RECORD", PENDING_RECORD)
    monkeypatch.setenv("HOLBUILD_FAKE_AFTER", "20")

    with pytest.raises(RuntimeError, match="complete answered 400"):
        run_one(Coordinator(server.url, "w"), worker_args(tmp_path, server), releases(tmp_path, server),
                Protection(None, None), replace(claim(), lease_s=30), Phases())

    assert not server.completed
    assert server.published == [("t1", False, 0)]
    assert [post for post in server.lease_posts if post != "heartbeat"] == ["complete", "published"]


def test_an_exec_action_gone_between_its_result_and_its_upload_end_reports_the_upload_failed(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage_release(tmp_path, server, "0.15.41")
    monkeypatch.setenv("HOLBUILD_FAKE_RECORD", PENDING_RECORD)
    run_one(Coordinator(server.url, "w"), worker_args(tmp_path, server), releases(tmp_path, server),
            Protection(None, None), replace(claim(), lease_s=30), Phases())
    deadline = time.monotonic() + 10
    while not server.published and time.monotonic() < deadline:
        time.sleep(0.05)
    assert server.completed == [PENDING_RECORD]
    assert server.published == [("t1", False, 0)]


@pytest.mark.parametrize(
    ("version", "allowed", "records"), [("0.15.53", True, True), ("0.15.52", True, False), ("0.15.53", False, False)]
)
def test_only_releases_that_know_the_legacy_manifests_lock_keep_cone_records_and_only_when_allowed(
    tmp_path: Path, server: Server, version: str, allowed: bool, records: bool,
) -> None:
    command = exec_action_command(
        worker_args(tmp_path, server), "holbuild", version, SPEC, "result", None, [], cone_records=allowed
    )
    assert ("--cone-records" in command) == records


@pytest.mark.parametrize(
    ("version", "extra", "answers_first"),
    [("0.15.41", (), True), ("0.15.40", (), False), ("0.15.41", ("--upload-before-result",), False)],
)
def test_the_worker_setting_and_older_releases_keep_the_upload_before_the_result(
    tmp_path: Path, server: Server, version: str, extra: tuple[str, ...], answers_first: bool,
) -> None:
    command = exec_action_command(worker_args(tmp_path, server, *extra), "holbuild", version, SPEC, "result", None, [])
    assert ("--answer-before-upload" in command) == answers_first


@pytest.fixture
def outlining_worker(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> tuple[Path, Path]:
    stage_release(tmp_path, server, "1.2.3")
    server.next_claim = replace(claim(), pipeline=True, lease_s=30)
    withdraw, finish = tmp_path / "withdraw", tmp_path / "finish"
    monkeypatch.setenv("HOLBUILD_FAKE_OUTLINE_GATE", str(withdraw))
    monkeypatch.setenv("HOLBUILD_FAKE_OUTLINE_FINISH", str(finish))
    monkeypatch.setenv("HOLBUILD_FAKE_OUTLINE", "withdraw")
    return withdraw, finish


@pytest.mark.parametrize("withdrawal_statuses", [(), (204,), (404,), (405,), (503, 503, 204)])
def test_worker_delivers_outline_reports_while_the_lease_holds(
    tmp_path: Path, server: Server, outlining_worker: tuple[Path, Path],
    monkeypatch: pytest.MonkeyPatch,
    withdrawal_statuses: tuple[int, ...],
) -> None:
    withdraw, finish = outlining_worker
    outlined, accepted = threading.Event(), threading.Event()
    if not withdrawal_statuses:
        monkeypatch.setenv("HOLBUILD_FAKE_OUTLINE", "keep")
    statuses = iter(withdrawal_statuses)

    def respond(event: str) -> int:
        if event == "outlined":
            outlined.set()
            return 204
        status = next(statuses, 204)
        if status != 503:
            accepted.set()
        return status

    server.outline_response = respond
    with running_worker(tmp_path, server, "0") as process:
        assert outlined.wait(10), (tmp_path / "worker.log").read_text()
        withdraw.touch()
        if withdrawal_statuses:
            assert accepted.wait(21), (tmp_path / "worker.log").read_text()
        finish.touch()
        deadline = time.monotonic() + 10
        while not server.completed and time.monotonic() < deadline:
            time.sleep(0.05)
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=10) == 0, (tmp_path / "worker.log").read_text()
    assert server.completed == [RECORD]
    posts = [post for post in server.lease_posts if post != "heartbeat"]
    assert posts == ["outlined", *["outline-withdrawn"] * len(withdrawal_statuses), "complete"], (
        tmp_path / "worker.log"
    ).read_text()


def test_worker_sends_a_new_deps_heap_report_on_a_heartbeat_at_once(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    server.next_claim = replace(claim(), lease_s=30)
    gate = tmp_path / "gate"
    monkeypatch.setenv("HOLBUILD_FAKE_DEPS_HEAP", "1 cold")
    monkeypatch.setenv("HOLBUILD_FAKE_DEPS_HEAP_GATE", str(gate))
    reported = {"host": None, "draining": False, "deps_heap": {"seq": 1, "value": "cold"}}
    with running_worker(tmp_path, server, "0") as process:
        deadline = time.monotonic() + 8  # renewals come every lease_s / 3
        while time.monotonic() < deadline and not any(
            {**beat, "host": None} == reported for beat in server.heartbeats
        ):
            time.sleep(0.05)
        gate.touch()
        deadline = time.monotonic() + 10
        while not server.completed and time.monotonic() < deadline:
            time.sleep(0.05)
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=10) == 0, (tmp_path / "worker.log").read_text()
    assert any({**beat, "host": None} == reported for beat in server.heartbeats), (tmp_path / "worker.log").read_text()
    assert server.completed == [RECORD]


@pytest.mark.parametrize("blocked_event", ["outlined", "outline-withdrawn"])
def test_outline_report_cannot_delay_stopping_the_child(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], outlining_worker: tuple[Path, Path],
    blocked_event: str,
) -> None:
    withdraw, _ = outlining_worker
    server.next_claim = replace(claim(), pipeline=True)
    outlined, blocked, release_response = (threading.Event() for _ in range(3))

    def respond(event: str) -> int:
        if event == "outlined":
            outlined.set()
        if event == blocked_event:
            blocked.set()
            release_response.wait(14)
        return 204

    server.outline_response = respond
    with running_worker(tmp_path, server, "1") as process:
        try:
            assert outlined.wait(10), (tmp_path / "worker.log").read_text()
            withdraw.touch()
            assert blocked.wait(5), (tmp_path / "worker.log").read_text()
            if blocked_event == "outlined":
                marker = logs[1].with_suffix(".withdrew")
                deadline = time.monotonic() + 5
                while not marker.exists() and time.monotonic() < deadline:
                    time.sleep(0.05)
                assert marker.exists()
                server.claim_started.clear()
                server.lease_lost = True
                assert server.claim_started.wait(5), (tmp_path / "worker.log").read_text()
                assert "outline-withdrawn" not in server.lease_posts
            else:
                process.send_signal(signal.SIGTERM)
                assert process.wait(timeout=5) == 0, (tmp_path / "worker.log").read_text()
                assert parse_result(server.completed[0]).failure == "unavailable"
        finally:
            release_response.set()



def test_a_drain_after_the_result_completes_the_action_once(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    server.next_claim = claim()
    monkeypatch.setenv("HOLBUILD_FAKE_AFTER", "60")
    with running_worker(tmp_path, server, "0", "--share-heaps") as process:
        deadline = time.monotonic() + 20
        while not server.completed and time.monotonic() < deadline:
            time.sleep(0.05)
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=20) == 0, (tmp_path / "worker.log").read_text()
    assert server.completed == [RECORD]
    assert Path(f"{logs[1]}.termed").exists()


def test_a_result_that_cannot_be_posted_is_not_completed_again_as_an_internal_failure(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    server.next_claim = claim()
    server.unavailable = 1_000_000
    monkeypatch.setenv("HOLBUILD_FAKE_AFTER", "60")
    with running_worker(tmp_path, server, "0", "--share-heaps") as process:
        log = tmp_path / "worker.log"
        wait_for_file(Path(f"{logs[1]}.termed"))
        server.unavailable = 0
        time.sleep(1)
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=20) == 0, log.read_text()
    assert server.completed == [], (tmp_path / "worker.log").read_text()


def test_exec_action_is_stopped_on_time_after_its_result_while_the_result_is_still_being_posted(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    server.unavailable = 1_000_000
    monkeypatch.setenv("HOLBUILD_FAKE_AFTER", "60")
    monkeypatch.setattr(runner, "POST_RESULT_SECONDS", 1.0)
    done = threading.Event()

    def run() -> None:
        run_one(Coordinator(server.url, "w"), worker_args(tmp_path, server), releases(tmp_path, server),
                Protection(None, None), replace(claim(), lease_s=30), Phases())
        done.set()

    thread = threading.Thread(target=run, daemon=True)
    thread.start()
    wait_for_file(Path(f"{logs[1]}.pid"))
    assert exit_state(int(Path(f"{logs[1]}.pid").read_text())) in ("Z", None), "exec-action outlived the bound"
    assert not done.is_set()
    server.unavailable = 0
    assert done.wait(15)
    assert server.completed == [RECORD]


def test_sigterm_interrupts_an_idle_long_poll(tmp_path: Path, server: Server) -> None:
    server.hold_claim = threading.Event()
    try:
        with running_worker(tmp_path, server, "0") as process:
            assert server.claim_started.wait(10)
            process.send_signal(signal.SIGTERM)
            assert process.wait(timeout=3) == 0, (tmp_path / "worker.log").read_text()
        assert server.completed == []
        assert len(server.claims) == 1
    finally:
        server.hold_claim.set()


def test_sigterm_interrupts_release_make_and_releases_the_lease(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    marker = tmp_path / "making"
    makefile = f"bin/holbuild:\n\ttouch {marker}\n\tsleep 60\n" + FAKE_MAKEFILE.split("bin/holbuild:\n")[1]
    release_tarball(tmp_path / "holbuild-1.2.3.tar.gz", "1.2.3", makefile)
    server.specs[SPEC] = "holbuild-action-spec-v1\nholbuild-version=1.2.3\n"
    server.next_claim = claim()
    monkeypatch.setenv("ECS_AGENT_URI", server.url)
    with running_worker(tmp_path, server, "20") as process:
        wait_for_file(marker)
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=8) == 0, (tmp_path / "worker.log").read_text()
    assert server.completed == [failed_record(SPEC, "unavailable", DRAINING)]
    assert server.protection[0] == {"ProtectionEnabled": True, "ExpiresInMinutes": 180}
    assert server.protection[-1] == {"ProtectionEnabled": False}  # cleared as the worker exits
    assert not (tmp_path / "releases/v1.2.3/.complete").exists()
    assert not logs[1].exists()
    with (tmp_path / "releases/v1.2.3.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)


def test_ecs_plain_error_confirms_protection_was_not_enabled(server: Server) -> None:
    server.protection_status = 409
    server.protection_reply = {"error": "task update refused"}
    protection = Protection(None, server.url)

    assert protection.set(enabled=True)
    assert protection.on is False


@pytest.mark.parametrize(
    ("reply", "slow", "declined"),
    [({}, False, False), ({}, True, False), ({"failure": {"Reason": "DEPLOYMENT_BLOCKED"}}, True, True)],
    ids=["enabled", "slow", "refused"],
)
def test_exec_action_starts_only_once_the_protection_enable_sent_alongside_the_spec_read_has_its_answer(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
    reply: dict[str, object], slow: bool, declined: bool,
) -> None:
    release_tarball(tmp_path / "holbuild-1.2.3.tar.gz", "1.2.3")
    releases(tmp_path, server).holbuild("1.2.3")  # built already, so the worker is ready to start it at once
    server.specs[SPEC] = "holbuild-action-spec-v1\nholbuild-version=1.2.3\n"
    server.protection_reply = reply
    answered: list[int] = []  # at each answer, the spec reads so far
    spawned: list[bool] = []  # at each exec-action start, whether the enable had its answer
    popen = subprocess.Popen

    def spawn(command: list[str], *args: Any, **kwargs: Any) -> subprocess.Popen[Any]:
        if "exec-action" in command:
            spawned.append(bool(answered))
        return popen(command, *args, **kwargs)

    def answer() -> None:
        # A slow agent answers the enable only once the worker has read the spec, which it does meanwhile, and a while
        # longer, in which a worker that didn't wait for the answer would start exec-action.
        deadline = time.monotonic() + 10
        while slow and not answered and server.spec_reads == 0 and time.monotonic() < deadline:
            time.sleep(0.01)
        deadline = time.monotonic() + 2
        while slow and not answered and not spawned and time.monotonic() < deadline:
            time.sleep(0.01)
        answered.append(server.spec_reads)

    server.protection_answering = answer
    monkeypatch.setattr(subprocess, "Popen", spawn)

    unavailable = run_one(
        Coordinator(server.url, "w"), worker_args(tmp_path, server), releases(tmp_path, server),
        Protection(None, server.url), replace(claim(), lease_s=30), Phases(),  # a lease outlasting the slow answer
    )

    if slow:
        assert answered[0] == 1
    if declined:
        assert unavailable
        assert server.completed == [
            failed_record(SPEC, "declined", "ECS refused scale-in protection: the task is being scaled in")
        ]
        assert spawned == []
    else:
        assert not unavailable
        assert server.completed == [RECORD]
        assert spawned == [True]


@pytest.mark.parametrize("cause", ["spec-rejected", "cache-unavailable", "internal"])
def test_a_claim_ecs_refuses_to_protect_is_declined_when_the_worker_gives_it_up_before_starting_it(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], cause: str,
) -> None:
    # A holbuild with no release, a spec transfer cut short, or a spec naming no holbuild version.
    server.specs[SPEC] = "holbuild-action-spec-v1\n" + ("" if cause == "internal" else "holbuild-version=1.2.4\n")
    server.cut_short = cause == "cache-unavailable"
    server.protection_reply = {"failure": {"Reason": "DEPLOYMENT_BLOCKED"}}

    # The worker's own errors are raised after the report, for main to wait before it claims again.
    with contextlib.nullcontext() if cause == "spec-rejected" else pytest.raises(RuntimeError):
        assert run_one(
            Coordinator(server.url, "w"), worker_args(tmp_path, server), releases(tmp_path, server),
            Protection(None, server.url), claim(), Phases(),
        )
    assert server.completed == [
        failed_record(SPEC, "declined", "ECS refused scale-in protection: the task is being scaled in")
    ]
    assert not logs[1].exists()


def test_protection_stays_on_between_back_to_back_actions_and_goes_off_once_a_claim_finds_nothing(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    server.next_claim = claim()
    server.queued_claims = [replace(claim(), attempt_token="t2")]
    monkeypatch.setenv("ECS_AGENT_URI", server.url)
    with running_worker(tmp_path, server, "0") as process:
        deadline = time.monotonic() + 20
        while {"ProtectionEnabled": False} not in server.protection and time.monotonic() < deadline:
            time.sleep(0.05)
        idle = list(server.protection)  # cleared by the idle worker, not by the exit after SIGTERM
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=10) == 0, (tmp_path / "worker.log").read_text()
    assert server.completed == [RECORD, RECORD], (tmp_path / "worker.log").read_text()
    assert len(server.claims) >= 3
    assert {"ProtectionEnabled": False} in idle
    *held, cleared = server.protection
    assert all(call["ProtectionEnabled"] for call in held) and cleared == {"ProtectionEnabled": False}


def test_refused_renewal_clears_protection_after_completion_before_claiming_again(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    server.next_claim = claim()
    monkeypatch.setenv("ECS_AGENT_URI", server.url)
    action_gate = tmp_path / "action-gate"
    monkeypatch.setenv("HOLBUILD_FAKE_LEASE", str(action_gate))
    action_gate.with_suffix(".before").touch()
    action_gate.with_suffix(".hol").touch()
    blocked = {"failure": {"Reason": "DEPLOYMENT_BLOCKED"}}
    during_action = iter([blocked, {}])
    after_clear = iter([blocked, None, {}])
    events: list[str] = []

    def answer_protection() -> None:
        server.protection_reply = {}
        if len(server.claims) != 1:
            return
        if not server.protection[-1]["ProtectionEnabled"]:
            events.append("clear after completion" if server.completed else "clear before completion")
        elif "clear after completion" in events:
            reply = next(after_clear, {})
            server.protection_reply = reply
            if reply is None:
                events.append("disconnected before claim")
            else:
                events.append("refused before claim" if reply else "granted before claim")
        elif logs[1].exists() and (reply := next(during_action, None)) is not None:
            server.protection_reply = reply
            events.append("refused during action" if reply else "renewed during action")
            if not reply:
                action_gate.with_suffix(".after").touch()

    server.protection_answering = answer_protection
    with running_worker(tmp_path, server, "0") as process:
        deadline = time.monotonic() + 20
        while len(server.claims) < 2 and process.poll() is None and time.monotonic() < deadline:
            time.sleep(0.05)
        assert len(server.claims) == 2, (tmp_path / "worker.log").read_text()
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=10) == 0, (tmp_path / "worker.log").read_text()
    assert server.completed == [RECORD]
    assert events == [
        "refused during action", "renewed during action", "clear after completion",
        "refused before claim", "disconnected before claim", "clear after completion", "granted before claim",
    ]


class ScriptedProtection(Protection):
    """Protection whose fresh protections ECS accepts or refuses in the order ``fresh`` gives (accepted once it runs
    out), recording each call in ``events``."""

    def __init__(
        self, events: list[str], fresh: list[bool], clears: list[bool] | None = None, *, spells: bool = True
    ) -> None:
        super().__init__(None, None)
        self.events = events
        self.spells = spells
        self.fresh = fresh
        self.clears = clears or []  # whether each clear works (it works once this runs out)
        self.times: list[float] = []  # when each call came
        self.timeouts: list[float] = []

    def set(self, *, enabled: bool, timeout: float = 30) -> bool:
        self.times.append(time.monotonic())
        self.timeouts.append(timeout)
        if not enabled and self.clears and not self.clears.pop(0):
            self.events.append("off:failed")
            self.on = None
            return True
        accepted = not enabled or self.on or not self.fresh or self.fresh.pop(0)
        self.events.append(f"on:{accepted}" if enabled else "off")
        if accepted:
            if enabled and self.on is False:
                self.since = time.monotonic()
            self.on = enabled
        else:
            self.blocked = True
        return accepted


def scripted_main(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch, fresh: list[bool], claims: int | list[bool],
    *, unavailable: bool = False, calls: list[float] | None = None, clears: list[bool] | None = None,
    timeouts: list[float] | None = None, drain: bool = False, spells: bool = True, unknown: bool = False,
    unknown_before: bool = False, args: tuple[str, ...] = (), exits: bool = False,
    reaper_finishes_on_claim: int | None = None,
    failed: bool = False, idle_exit: float = 0, empty_claim_seconds: float = 0, spilled: bool = False,
) -> list[str]:
    """Run ``cli.main`` with extra arguments ``args`` on ``claims`` claims (or, as a list, claims that find work
    or not), each run as an action that sets protection (with no answer, with ``unknown``; from an unknown state,
    with ``unknown_before``) and reports the cache ``unavailable`` or not (after a SIGTERM, with ``drain``), and
    return the claims, runs and protection calls in order. With ``exits``, the worker exits before the claims run
    out. With ``reaper_finishes_on_claim``, work after the first result stays busy until that numbered claim returns.
    With ``failed``, the claims that find no work fail instead. A burst worker exits after ``idle_exit``
    seconds without work; each claim that finds none takes ``empty_claim_seconds`` and says the host is ``spilled``."""
    monkeypatch.setenv("REMOTE_EXEC_WORKER_TOKEN", "w")
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    monkeypatch.setattr(cli, "parse_args", lambda: worker_args(tmp_path, server, *args))
    monkeypatch.setattr(telemetry_module, "HostTelemetry", lambda *_, **__: None)
    monkeypatch.setattr(runner, "wait_for_disk", lambda *_, **_kwargs: None)
    monkeypatch.setattr(cli, "CLAIM_RETRY_SECONDS", 0.01)
    monkeypatch.setattr(cli, "IDLE_EXIT_SECONDS", idle_exit)
    events: list[str] = []
    protection = ScriptedProtection(events, fresh, clears, spells=spells)
    monkeypatch.setattr(cli, "Protection", lambda *_, **__: protection)
    works = [True] * claims if isinstance(claims, int) else claims
    left = [ClaimResult(action=claim()) if work else ClaimResult(timed_out=not failed) for work in works]

    def take(coordinator: Coordinator, *_args: object) -> ClaimResult:
        events.append("claim")
        if not left:
            if exits:
                pytest.fail(f"the worker didn't exit: {events}")
            raise KeyboardInterrupt
        found = left.pop(0)
        if found.action is None:
            time.sleep(empty_claim_seconds)
            coordinator.spilled = spilled
        return found

    def run(coordinator, _args, _releases, protection, *_rest, **_kwargs) -> bool:
        events.append("run")
        if drain:
            coordinator.drain.request()
        # As run_one: a refusal for an unprotected worker gives the claim back, reported like ``unavailable``.
        if unknown_before:
            protection.on = None
        refused = not protection.set(enabled=True, timeout=5)
        if unknown:
            protection.on = None
        return refused or unavailable

    if reaper_finishes_on_claim is not None:
        monkeypatch.setattr(runner.Reaper, "busy", lambda _self: 0 < len(works) - len(left) < reaper_finishes_on_claim)
    monkeypatch.setattr(Coordinator, "claim", take)
    monkeypatch.setattr(runner, "run_one", run)
    with pytest.raises(KeyboardInterrupt) if not drain and not exits else contextlib.nullcontext():
        cli.main()
    if calls is not None:
        calls.extend(protection.times)
    if timeouts is not None:
        timeouts.extend(protection.timeouts)
    return events


def test_a_worker_ecs_refused_protection_claims_again_only_once_ecs_protects_it(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    events = scripted_main(tmp_path, server, monkeypatch, [False, False, True], 2)
    # It takes a claim unprotected, as an idle worker does, gives it back on the refusal, and claims nothing more
    # until ECS protects it; protection then stays on into the next claim and goes off as the worker exits.
    assert events == ["claim", "run", "on:False", "on:False", "on:True", "claim", "run", "on:True", "claim", "off"]


def test_a_worker_drops_protection_between_actions_once_protected_for_its_longest_spell(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(cli, "PROTECTED_SPELL_SECONDS", -1)
    monkeypatch.setattr(cli, "SPELL_GAP_SECONDS", 0.3)
    calls: list[float] = []
    events = scripted_main(tmp_path, server, monkeypatch, [], 2, calls=calls)
    assert events == [
        "claim", "run", "on:True", "off", "on:True", "claim", "run", "on:True", "off", "on:True", "claim", "off"
    ]
    # Unprotected for the gap, so a rolling deployment that takes protection again at once can still stop it.
    assert calls[2] - calls[1] >= 0.3 and calls[5] - calls[4] >= 0.3


def test_only_ecs_protection_is_dropped_between_actions_after_its_longest_spell(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(cli, "PROTECTED_SPELL_SECONDS", -1)
    events = scripted_main(tmp_path, server, monkeypatch, [], 2, spells=False)
    assert events == ["claim", "run", "on:True", "claim", "run", "on:True", "claim", "off"]
    assert Protection(None, server.url).spells and not Protection("true", None).spells


BURST_ARGS = ("--tier", "high", "--also-claim", "standard", "--claim-wait-seconds", "0")


@pytest.mark.parametrize(("idle_exit", "spilled"), [
    pytest.param(0, False, id="no-idle-delay"),
    pytest.param(60, True, id="spilled-on-demand"),
])
def test_a_burst_worker_that_ran_an_action_exits_at_its_first_empty_claim(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch, idle_exit: float, spilled: bool
) -> None:
    # An idle delay on spilled hosts would let stray work keep them alive.
    events = scripted_main(
        tmp_path, server, monkeypatch, [], [True, False, True], args=BURST_ARGS, exits=True, idle_exit=idle_exit,
        spilled=spilled,
    )
    assert events == ["claim", "run", "on:True", "claim", "off"]


def test_check_worker_keeps_polling_without_ecs_protection(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    switch = tmp_path / "protection"
    requested = tmp_path / "protection-requested"
    switch.write_text(f"#!/bin/sh\ntouch '{requested}'\n")
    switch.chmod(0o755)
    monkeypatch.setenv("ECS_AGENT_URI", server.url)
    monkeypatch.setenv("REMOTE_EXEC_WORKER_TOKEN", "w")
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    monkeypatch.setattr(cli, "IDLE_EXIT_SECONDS", 0)
    monkeypatch.setattr(cli, "CLAIM_RETRY_SECONDS", 0.01)
    monkeypatch.setattr(cli, "parse_args", lambda: worker_args(
        tmp_path, server, "--tier", "high", "--also-claim", "standard", "--claim-wait-seconds", "0",
        "--checks-only", "--host-workers", "32", "--cooperate-dir", str(tmp_path / "cooperate-check"),
        "--protection-cmd", str(switch), "--holbuild-source-url", f"file://{tmp_path}/holbuild-{{version}}.tar.gz",
    ))
    server.next_claim = claim()
    take = Coordinator.claim

    def stop_after_empty_polls(coordinator: Coordinator, *args, **kwargs) -> ClaimResult:
        if len(server.claims) == 3:
            raise KeyboardInterrupt
        return take(coordinator, *args, **kwargs)

    monkeypatch.setattr(Coordinator, "claim", stop_after_empty_polls)
    with pytest.raises(KeyboardInterrupt):
        cli.main()
    assert len(server.claims) == 3
    assert all(request["kind"] == "check" and request["tier"] == "high" for request in server.claims)
    assert len(server.completed) == 1 and parse_result(server.completed[0]).status == "built"
    assert not server.protection and not requested.exists()


def test_a_burst_worker_exits_only_once_its_claims_found_no_work_for_the_idle_exit_time(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    # A pause between waves is shorter, so the task that would serve the next wave stays.
    events = scripted_main(
        tmp_path, server, monkeypatch, [], [True, False, False, True], args=BURST_ARGS, exits=True, idle_exit=0.5,
        empty_claim_seconds=0.3,
    )
    assert events == ["claim", "run", "on:True", "claim", "off", "claim"]
    events = scripted_main(tmp_path, server, monkeypatch, [], [True, False, False], args=BURST_ARGS, idle_exit=60)
    assert events == ["claim", "run", "on:True", "claim", "off", "claim", "claim"]


def test_a_burst_worker_that_ran_no_action_keeps_claiming(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    # A task ECS started again doesn't exit before it has run an action, so idle tasks don't restart in a loop.
    events = scripted_main(tmp_path, server, monkeypatch, [], [False, False], args=BURST_ARGS)
    assert events == ["claim", "claim", "claim"]


def test_only_a_burst_worker_under_ecs_protection_exits_once_a_claim_finds_nothing(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    warm = ("--claim-wait-seconds", "0")
    events = scripted_main(tmp_path, server, monkeypatch, [], [True, False], args=warm)
    assert events == ["claim", "run", "on:True", "claim", "off", "claim"]
    events = scripted_main(tmp_path, server, monkeypatch, [], [True, False], args=BURST_ARGS, spells=False)
    assert events == ["claim", "run", "on:True", "claim", "off", "claim"]


def test_a_burst_worker_whose_claim_failed_keeps_claiming(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    # A failed claim (a coordinator down, refusing or not answering in time) says nothing about the fleet's work.
    events = scripted_main(tmp_path, server, monkeypatch, [], [True, False], args=BURST_ARGS, failed=True)
    assert events == ["claim", "run", "on:True", "claim", "off", "claim"]


def test_a_burst_worker_answered_nothing_before_its_wait_keeps_claiming_however_long_protection_takes_to_clear(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    # An empty answer before the wait is a coordinator that doesn't wait (a restart), not a fleet with no work for
    # it; the time ECS takes to clear protection afterwards doesn't count.
    set_protection = ScriptedProtection.set

    def slow_clear(self: ScriptedProtection, *, enabled: bool, timeout: float = 30) -> bool:
        if not enabled:
            time.sleep(0.3)
        return set_protection(self, enabled=enabled, timeout=timeout)

    monkeypatch.setattr(ScriptedProtection, "set", slow_clear)
    events = scripted_main(tmp_path, server, monkeypatch, [], [True, False], args=(*BURST_ARGS[:-1], "0.2"))
    assert events == ["claim", "run", "on:True", "claim", "off", "claim"]


def test_a_burst_worker_exits_only_once_exec_actions_work_after_its_result_is_done(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    # Exiting would stop the cache cap's sweep and the module writer, so it waits for the next claim's.
    events = scripted_main(
        tmp_path, server, monkeypatch, [], [True, False, False, True], args=BURST_ARGS, exits=True,
        reaper_finishes_on_claim=3,
    )
    assert events == ["claim", "run", "on:True", "claim", "off", "claim"]


def test_a_busy_burst_worker_still_drops_protection_after_its_longest_spell_and_exits_once_idle(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    # The hourly gap lets a rolling deployment stop a burst task that never runs dry.
    monkeypatch.setattr(cli, "PROTECTED_SPELL_SECONDS", -1)
    monkeypatch.setattr(cli, "SPELL_GAP_SECONDS", 0.01)
    events = scripted_main(tmp_path, server, monkeypatch, [], [True, True, False], args=BURST_ARGS, exits=True)
    assert events == [
        "claim", "run", "on:True", "off", "on:True", "claim", "run", "on:True", "off", "on:True", "claim", "off"
    ]


def test_a_clear_that_failed_is_tried_again_while_the_worker_is_idle_and_as_it_exits(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    events = scripted_main(tmp_path, server, monkeypatch, [], [True, False, False], clears=[False, False])
    assert events == ["claim", "run", "on:True", "claim", "off:failed", "claim", "off:failed", "claim", "off"]


@pytest.mark.parametrize("unknown", [False, True], ids=["confirmed", "unknown"])
def test_a_worker_drops_protection_before_waiting_out_an_unavailable_cache(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch, unknown: bool
) -> None:
    events = scripted_main(tmp_path, server, monkeypatch, [], 1, unavailable=True, unknown=unknown)
    assert events == ["claim", "run", "on:True", "off", "claim"]


def test_a_refusal_while_protection_is_unknown_gates_the_next_claim_on_protection(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    events = scripted_main(tmp_path, server, monkeypatch, [False, True], 1, unknown_before=True)
    assert events == ["claim", "run", "on:False", "off", "on:True", "claim", "off"]


def test_an_over_spell_is_cleared_at_an_actions_end_while_protection_is_unknown(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(cli, "PROTECTED_SPELL_SECONDS", -1)
    monkeypatch.setattr(cli, "SPELL_GAP_SECONDS", 0.01)
    events = scripted_main(tmp_path, server, monkeypatch, [], 1, unknown=True)
    assert events == ["claim", "run", "on:True", "off", "on:True", "claim", "off"]


def test_a_draining_worker_clears_protection_within_the_time_left_before_its_container_is_stopped(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    timeouts: list[float] = []
    events = scripted_main(tmp_path, server, monkeypatch, [], 1, unavailable=True, timeouts=timeouts, drain=True)
    assert events == ["claim", "run", "on:True", "off"]
    assert timeouts[-1] == 2


def test_shutdown_while_entering_an_interruptible_wait_does_not_enter_the_wait(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    drain = lifecycle.Drain()
    is_set = drain.stop.is_set

    def check() -> bool:
        stopped = is_set()
        if not stopped:
            drain.request()
        return stopped

    monkeypatch.setattr(drain.stop, "is_set", check)
    with pytest.raises(lifecycle.DrainStopped), drain.interruptible():
        pytest.fail("entered a blocking call after shutdown")
    assert not drain.interrupt


@pytest.mark.parametrize(
    ("worker_heap", "batch_heap", "expected_heap"),
    [(None, None, 12000), (14000, None, 14000), (14000, 4096, 4096), (None, 16000, 16000)],
)
def test_worker_runs_the_action_on_the_release_that_exported_it(
    tmp_path: Path,
    server: Server,
    logs: tuple[Path, Path],
    worker_heap: int | None,
    batch_heap: int | None,
    expected_heap: int,
) -> None:
    release_tarball(tmp_path / "holbuild-1.2.3.tar.gz", "1.2.3")
    text = "holbuild-action-spec-v1\nholbuild-version=1.2.3\n"
    # The spec's own digest, so the worker hands it over.
    digest = hashlib.sha256(text.encode()).hexdigest()
    server.specs[digest] = text
    switch = tmp_path / "protect"
    switch.write_text(f'#!/bin/sh\necho "$1" >> {tmp_path}/protection\n')
    switch.chmod(0o755)
    extra = [] if worker_heap is None else ["--max-heap", str(worker_heap)]
    args = worker_args(tmp_path, server, "--protection-cmd", str(switch), *extra)
    claimed = replace(claim(), spec_sha256=digest, max_heap_mb=batch_heap)

    run_one(
        Coordinator(server.url, "w"), args, releases(tmp_path, server), Protection(str(switch), None), claimed, Phases()
    )

    assert server.completed == [RECORD]
    assert logs[1].read_text().split() == [
        "--remote-cache",
        server.url,
        "--max-heap",
        str(expected_heap),
        "exec-action",
        digest,
        "--cache-limit-gb",
        "50",
        "--cache-min-free-gb",
        "16",
        "--result",
        logs[1].read_text().split()[11],
        "--spec-file",
        logs[1].read_text().split()[13],
        "--share-heaps",
        "--answer-before-upload",
        "--inline-log",
    ]
    held = (tmp_path / "protection").read_text().split()
    assert set(held) == {"on"}  # still on, for the next claim: the worker loop clears it
    assert len(held) >= 2  # renewed on a heartbeat


@pytest.mark.parametrize(("version", "floor"), [("0.14.56", False), ("0.14.57", True)])
def test_worker_passes_the_free_space_floor_only_to_releases_that_take_it(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], version: str, floor: bool
) -> None:
    stage_release(tmp_path, server, version)

    run_one(
        Coordinator(server.url, "w"), worker_args(tmp_path, server, "--cache-min-free-gb", "30"),
        releases(tmp_path, server), Protection(None, None), claim(), Phases(),
    )

    assert server.completed == [RECORD]
    words = logs[1].read_text().split()
    assert ("--cache-min-free-gb" in words) == floor
    if floor:
        assert words[words.index("--cache-min-free-gb") + 1] == "30"


@pytest.mark.parametrize(
    ("version", "verified", "handed"), [("0.15.26", True, False), ("0.15.27", True, True), ("0.15.27", False, False)]
)
def test_worker_hands_the_spec_it_fetched_to_releases_that_take_it_if_it_has_its_digest(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], version: str, verified: bool, handed: bool
) -> None:
    release_tarball(tmp_path / f"holbuild-{version}.tar.gz", version)
    text = f"holbuild-action-spec-v1\nholbuild-version={version}\n"
    # Unverified: a corrupt body, which exec-action is left to fetch again.
    digest = hashlib.sha256(text.encode()).hexdigest() if verified else SPEC
    server.specs[digest] = text
    claimed = replace(claim(), spec_sha256=digest)

    run_one(
        Coordinator(server.url, "w"), worker_args(tmp_path, server), releases(tmp_path, server),
        Protection(None, None), claimed, Phases(),
    )

    assert len(server.completed) == 1
    assert ("--spec-file" in logs[1].read_text().split()) == handed
    spec = Path(f"{logs[1]}.spec")
    assert (spec.read_text() if spec.exists() else None) == (text if handed else None)


def inline(*contents: bytes) -> tuple[InlineBlob, ...]:
    return tuple(InlineBlob(hashlib.sha256(content).hexdigest(), content.hex()) for content in contents)


def test_a_claim_carrying_its_files_runs_without_fetching_its_spec_and_hands_exec_action_the_rest(
    tmp_path: Path, server: Server, logs: tuple[Path, Path]
) -> None:
    release_tarball(tmp_path / "holbuild-0.15.55.tar.gz", "0.15.55")
    text = b"holbuild-action-spec-v1\nholbuild-version=0.15.55\n"
    digest = hashlib.sha256(text).hexdigest()
    corrupt = InlineBlob("8" * 64, "00")
    server.next_claim = replace(claim(), spec_sha256=digest, inline=(*inline(text, b"script"), corrupt))
    claimed = Coordinator(server.url, "w").claim(["standard"], "w", 0, Phases()).action
    assert claimed is not None

    run_one(
        Coordinator(server.url, "w"), worker_args(tmp_path, server), releases(tmp_path, server),
        Protection(None, None), claimed, Phases(),
    )

    assert server.completed == [RECORD] and server.spec_reads == 0
    words = logs[1].read_text().split()
    assert (words.count("--blob-file"), "--inline-log" in words) == (1, True)
    assert Path(f"{logs[1]}.spec").read_bytes() == text
    assert Path(f"{logs[1]}.blobs").read_bytes() == b"script"


def test_an_inline_spec_that_does_not_match_its_digest_is_fetched(
    tmp_path: Path, server: Server, logs: tuple[Path, Path]
) -> None:
    release_tarball(tmp_path / "holbuild-0.15.55.tar.gz", "0.15.55")
    text = "holbuild-action-spec-v1\nholbuild-version=0.15.55\n"
    digest = hashlib.sha256(text.encode()).hexdigest()
    server.specs[digest] = text
    server.next_claim = replace(claim(), spec_sha256=digest, inline=(InlineBlob(digest, b"forged".hex()),))
    claimed = Coordinator(server.url, "w").claim(["standard"], "w", 0, Phases()).action
    assert claimed is not None

    run_one(
        Coordinator(server.url, "w"), worker_args(tmp_path, server), releases(tmp_path, server),
        Protection(None, None), claimed, Phases(),
    )

    assert server.completed == [RECORD] and server.spec_reads == 1
    assert Path(f"{logs[1]}.spec").read_text() == text
    assert "--blob-file" not in logs[1].read_text().split()


@pytest.mark.parametrize("version", ["0.15.54", "0.15.55"])
def test_inline_files_a_release_cannot_take_or_the_worker_cannot_write_are_left_to_the_remote_cache(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch, version: str
) -> None:
    release_tarball(tmp_path / f"holbuild-{version}.tar.gz", version)
    text = f"holbuild-action-spec-v1\nholbuild-version={version}\n".encode()
    claimed = replace(claim(), spec_sha256=hashlib.sha256(text).hexdigest(), inline=inline(text, b"script"))
    staged = []

    def full_scratch(path: str, mode: str = "r") -> IO[bytes] | IO[str]:
        if os.path.basename(path).startswith("blob-"):
            staged.append(path)
            raise OSError(errno.ENOSPC, os.strerror(errno.ENOSPC), path)
        return open(path, mode)

    monkeypatch.setattr(runner, "open", full_scratch, raising=False)
    run_one(
        Coordinator(server.url, "w"), worker_args(tmp_path, server), releases(tmp_path, server),
        Protection(None, None), claimed, Phases(),
    )

    assert server.completed == [RECORD]
    assert "--blob-file" not in logs[1].read_text().split()
    assert len(staged) == (version == "0.15.55")


@pytest.mark.parametrize(
    ("version", "inline_files"), [("0.15.53", False), ("0.15.54", False), ("0.15.55", True)]
)
def test_inline_files_and_inline_logs_go_only_to_releases_that_take_them(
    tmp_path: Path, server: Server, version: str, inline_files: bool
) -> None:
    command = exec_action_command(
        worker_args(tmp_path, server), "holbuild", version, SPEC, "result", None, [], blob_files=["a", "b"]
    )
    assert (command.count("--blob-file"), "--inline-log" in command) == ((2, True) if inline_files else (0, False))


def run_in_background(target: Callable[[], object]) -> threading.Thread:
    thread = threading.Thread(target=target, daemon=True)
    thread.start()
    return thread


@pytest.mark.parametrize("registered", ["before", "after"])
def test_the_result_is_reported_when_it_is_written_without_polling(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch, registered: str,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    monkeypatch.setattr(runner, "POLL_SECONDS", 30.0)
    monkeypatch.setenv("HOLBUILD_FAKE_AFTER", "20")
    # The temporary file's creation wakes the worker too early: only the rename can report the result.
    monkeypatch.setenv("HOLBUILD_FAKE_RENAME_AFTER", "1")
    if registered == "after":
        start = runner.ResultWake.start

        def late(directory: str, process: subprocess.Popen[Any], wake: threading.Event) -> runner.ResultWake | None:
            wait_for_file(Path(directory) / "result")
            return start(directory, process, wake)

        monkeypatch.setattr(runner.ResultWake, "start", late)
    coordinator = Coordinator(server.url, "w")
    thread = run_in_background(lambda: run_one(
        coordinator, worker_args(tmp_path, server), releases(tmp_path, server), Protection(None, None),
        replace(claim(), lease_s=120), Phases(),
    ))
    try:
        deadline = time.monotonic() + 15
        while not server.completed and time.monotonic() < deadline:
            time.sleep(0.05)
        assert server.completed == [RECORD]
        assert not Path(f"{logs[1]}.after").exists()
    finally:
        with contextlib.suppress(ProcessLookupError, FileNotFoundError):
            os.kill(int(Path(f"{logs[1]}.pid").read_text()), signal.SIGTERM)
        thread.join(30)
    assert not thread.is_alive()


def test_an_exec_action_that_exits_without_a_result_is_seen_at_once(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    monkeypatch.setattr(runner, "POLL_SECONDS", 30.0)
    monkeypatch.setenv("HOLBUILD_FAKE_CRASH", "KILL")
    started = time.monotonic()

    run_one(
        Coordinator(server.url, "w"), worker_args(tmp_path, server), releases(tmp_path, server),
        Protection(None, None), replace(claim(), lease_s=120), Phases(),
    )

    # The fake runs 2 s before it is killed; a poll would have looked again after 30.
    assert time.monotonic() - started < 15
    assert len(server.completed) == 1
    assert "failure=memory" in server.completed[0].splitlines()


@pytest.mark.parametrize(
    ("lines", "deps_key"),
    [(f"deps-key={'c' * 64}\n", "c" * 64), ("", None), ("deps-key=nope\n", None), (f"deps-key={'c' * 64}\n" * 2, None)],
)
def test_worker_adds_the_specs_dependency_context_to_the_result_it_reports(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], lines: str, deps_key: str | None
) -> None:
    release_tarball(tmp_path / "holbuild-1.2.3.tar.gz", "1.2.3")
    server.specs[SPEC] = f"holbuild-action-spec-v1\nholbuild-version=1.2.3\n{lines}"

    run_default_action(tmp_path, server)

    assert server.completed == [RECORD if deps_key is None else f"{RECORD}deps-key={deps_key}\n"]


@pytest.mark.parametrize(
    ("lines", "added"),
    [("option no-checkpoint-saves=true\n", "checkpoint-saves=false\n"), ("option no-checkpoint-saves=false\n", ""),
     ("option skip-checkpoints=true\n", "checkpoint-saves=false\n"), ("action-text\noption no-checkpoint-saves=true\n", ""),
     ("option checkpoint-target=true\n", "checkpoint-target=true\n"), ("action-text\noption checkpoint-target=true\n", "")],
)
def test_worker_reports_whether_the_spec_saves_checkpoints(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], lines: str, added: str
) -> None:
    release_tarball(tmp_path / "holbuild-1.2.3.tar.gz", "1.2.3")
    server.specs[SPEC] = f"holbuild-action-spec-v1\nholbuild-version=1.2.3\n{lines}"

    run_default_action(tmp_path, server)

    assert server.completed == [RECORD + added]


@pytest.mark.parametrize(("batch_id", "line"), [
    ("b1", f"running pkg:A ({'6' * 64}) in batch b1"),
    (None, f"running pkg:A ({'6' * 64})"),  # a coordinator before 0.14.80 names no batch
])
def test_worker_logs_the_action_it_runs_with_its_batch(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], capsys: pytest.CaptureFixture[str],
    batch_id: str | None, line: str,
) -> None:
    stage_release(tmp_path, server, "1.2.3")

    expected = replace(claim(), batch_id=batch_id)
    server.next_claim = (
        f'{{"attempt_token":"t1","theory":"pkg:A","spec_sha256":"{SPEC}","input_key":"{"6" * 64}","lease_s":3}}'
        if batch_id is None else expected
    )
    coordinator = Coordinator(server.url, "w")
    phases = Phases()
    action = coordinator.claim(["standard"], "w", 0, phases).action
    assert action is not None and action == expected

    run_one(coordinator, worker_args(tmp_path, server), releases(tmp_path, server),
            Protection(None, None), action, phases)

    assert server.completed == [RECORD]
    assert line in capsys.readouterr().err.splitlines()


@pytest.mark.parametrize(("args", "bumped"), [((), True), (("--cone-records",), False)])
def test_only_a_worker_without_cone_records_bumps_the_generation_as_it_starts(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch, args: tuple[str, ...], bumped: bool,
) -> None:
    monkeypatch.setattr(runner, "LEGACY_MANIFESTS", runner.LegacyManifests())
    scripted_main(tmp_path, server, monkeypatch, [True], 0, args=args)
    assert (tmp_path / "cache" / "action-locks" / "manifests.generation").exists() == bumped


def test_an_action_with_cone_records_off_still_retries_an_owed_generation_bump(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    cache = tmp_path / "cache"
    monkeypatch.setenv("HOLBUILD_CACHE", str(cache))
    blocked = cache / "action-locks" / "manifests.generation"
    blocked.mkdir(parents=True)  # os.replace onto a directory fails, as a write to a full disk would
    legacy = runner.LegacyManifests()
    monkeypatch.setattr(runner, "LEGACY_MANIFESTS", legacy)
    legacy.retire_records(str(cache))
    blocked.rmdir()

    run_one(
        Coordinator(server.url, "w"), worker_args(tmp_path, server), releases(tmp_path, server),
        Protection(None, None), claim(), Phases(),
    )

    assert legacy.records(None)


AHEAD_PARENTS = (AheadParent("7" * 64, "8" * 64), AheadParent("9" * 64, "a" * 64))


def test_worker_passes_an_ahead_claims_late_parents_to_exec_action(
    tmp_path: Path, server: Server, logs: tuple[Path, Path]
) -> None:
    stage_release(tmp_path, server, "1.2.3")

    run_one(
        Coordinator(server.url, "w"),
        worker_args(tmp_path, server, "--cone-records"),
        releases(tmp_path, server),
        Protection(None, None),
        replace(claim(), ahead_parents=AHEAD_PARENTS),
        Phases(),
    )

    assert server.completed == [RECORD]
    assert logs[1].read_text().split()[-8:] == [
        "--share-heaps", "--answer-before-upload", "--cone-records", "--inline-log", "--ahead-parent", f"{'7' * 64}:{'8' * 64}", "--ahead-parent", f"{'9' * 64}:{'a' * 64}",
    ]


@pytest.mark.parametrize("ahead", [True, False])
def test_worker_limits_only_an_ahead_claims_wait_for_its_parents(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], ahead: bool
) -> None:
    stage_release(tmp_path, server, "1.2.3")

    run_one(
        Coordinator(server.url, "w"),
        worker_args(tmp_path, server, "--ahead-wait-seconds", "180"),
        releases(tmp_path, server),
        Protection(None, None),
        replace(claim(), ahead_parents=AHEAD_PARENTS[:1] if ahead else ()),
        Phases(),
    )

    assert server.completed == [RECORD]
    args = logs[1].read_text().split()
    if ahead:
        assert args[-4:] == ["--ahead-parent", f"{'7' * 64}:{'8' * 64}", "--ahead-wait-seconds", "180"]
    else:
        assert "--ahead-wait-seconds" not in args


@pytest.mark.parametrize(
    ("field", "value", "flag", "version", "passed"),
    [
        ("pipeline", True, "--pipeline", "0.14.74", False),
        ("pipeline", True, "--pipeline", "0.14.75", True),
        ("last_host", True, "--last-host", "0.15.31", False),
        ("last_host", True, "--last-host", "0.15.32", True),
        ("checkout", "c" * 64, "--checkout", "0.15.33", False),
        ("checkout", "c" * 64, "--checkout", "0.15.34", True),
    ],
)
def test_worker_passes_a_claim_s_flag_to_a_release_that_takes_it(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], field: str, value: object, flag: str, version: str,
    passed: bool,
) -> None:
    stage_release(tmp_path, server, version)

    run_one(
        Coordinator(server.url, "w"),
        worker_args(tmp_path, server),
        releases(tmp_path, server),
        Protection(None, None),
        replace(claim(), **{field: value}),
        Phases(),
    )

    assert server.completed == [RECORD]
    words = logs[1].read_text().split()
    assert (flag in words) == passed
    if passed and value is not True:
        assert words[words.index(flag) + 1] == value


@pytest.mark.parametrize(("version", "passed"), [("0.14.98", False), ("0.14.99", True)])
def test_a_deps_heap_only_worker_shares_nothing_with_a_release_without_that_mode(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], version: str, passed: bool
) -> None:
    stage_release(tmp_path, server, version)
    args = worker_args(tmp_path, server)
    args.share_heaps, args.share_deps_heap = False, True

    run_one(
        Coordinator(server.url, "w"),
        args,
        releases(tmp_path, server),
        Protection(None, None),
        claim(),
        Phases(),
    )

    assert server.completed == [RECORD]
    args = logs[1].read_text().split()
    assert ("--share-deps-heap" in args) == passed
    assert "--share-heaps" not in args


def test_an_ahead_claim_for_a_release_without_ahead_mode_is_abandoned_unrun(
    tmp_path: Path, server: Server, logs: tuple[Path, Path]
) -> None:
    server.specs[SPEC] = "holbuild-action-spec-v1\nholbuild-version=0.14.25\n"

    run_one(
        Coordinator(server.url, "w"),
        worker_args(tmp_path, server),
        releases(tmp_path, server),
        Protection(None, None),
        replace(claim(), ahead_parents=AHEAD_PARENTS),
        Phases(),
    )

    [record] = server.completed
    result = parse_result(record)
    assert (result.failure, result.detail) == ("ahead-abandoned", "holbuild 0.14.25 predates loading ahead")
    assert not logs[1].exists()


@pytest.mark.parametrize("version", ["0.13.58", "0.13.68", "0.14.0", "0.14.1"])
@pytest.mark.parametrize(
    ("trusted", "legacy"),
    [
        (None, None),
        ("*", None),
        (" *\t* ", None),
        ("https://example.org/HOL.git=main *", "https://example.org/HOL.git=main"),
        ("https://example.org/HOL.git=main", "https://example.org/HOL.git=main"),
        ("", ""),
        ("   ", "   "),
    ],
)
def test_action_trust_matches_the_client_version(
    monkeypatch: pytest.MonkeyPatch, version: str, trusted: str | None, legacy: str | None
) -> None:
    name = "HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES"
    if trusted is None:
        monkeypatch.delenv(name, raising=False)
    else:
        monkeypatch.setenv(name, trusted)
    env = exec_action_env(version=version)
    expected = legacy if version in ("0.13.58", "0.13.68") else trusted
    if expected is None:
        assert name not in env
    else:
        assert env[name] == expected


@pytest.mark.parametrize(("version", "trusted"), [("0.13.68", None), ("0.14.0", "*")])
def test_action_runs_without_the_worker_token(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
    version: str, trusted: str | None,
) -> None:
    stage_release(tmp_path, server, version)
    monkeypatch.setenv("HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES", "*")
    monkeypatch.setenv("REMOTE_EXEC_WORKER_TOKEN", "worker-secret")
    monkeypatch.setenv("HOLBUILD_REMOTE_CACHE_DISCOVERY_TOKEN", "worker-secret")
    monkeypatch.setenv("HOLBUILD_REMOTE_CACHE_DISCOVERY_CURL_CONFIG", str(tmp_path / "worker.curl"))
    monkeypatch.setenv("UNRELATED", "1")
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    monkeypatch.setenv("HOLBUILD_REMOTE_CACHE_CURL_CONFIG", str(tmp_path / "cache.curl"))
    monkeypatch.setenv("HTTPS_PROXY", "http://proxy.test:3128")
    for name in SOLVER_ENV:
        monkeypatch.setenv(name, f"/opt/{name}")
    monkeypatch.setenv("HOL4_YICES_EXECUTABLE", "/opt/yices")

    run_default_action(tmp_path, server)

    sandbox_env = Path(f"{logs[1]}.sandbox-env").read_text().splitlines()
    assert "REMOTE_EXEC_WORKER_TOKEN=worker-secret" not in sandbox_env
    trust = [line for line in sandbox_env if line.startswith("HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES=")]
    assert trust == ([] if trusted is None else [f"HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES={trusted}"])
    env = dict(line.split("=", 1) for line in Path(f"{logs[1]}.env").read_text().splitlines() if "=" in line)
    assert "REMOTE_EXEC_WORKER_TOKEN" not in env
    assert "HOLBUILD_REMOTE_CACHE_DISCOVERY_TOKEN" not in env
    assert "HOLBUILD_REMOTE_CACHE_DISCOVERY_CURL_CONFIG" not in env
    assert "worker-secret" not in env.values()
    assert env.get("HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES") == trusted
    assert "UNRELATED" not in env
    assert env["HTTPS_PROXY"] == "http://proxy.test:3128"
    assert env["HOLBUILD_CACHE"] == str(tmp_path / "cache")
    assert env["HOLBUILD_REMOTE_CACHE_CURL_CONFIG"] == str(tmp_path / "cache.curl")
    assert env["PATH"]
    assert all(env[name] == f"/opt/{name}" for name in SOLVER_ENV)
    assert "HOL4_YICES_EXECUTABLE" not in env


@pytest.mark.parametrize(("version", "expected"), [("0.15.70", None), ("0.15.71", "t1")])
def test_probe_lease_reaches_only_releases_that_exclude_it_from_point_identity(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
    version: str, expected: str | None,
) -> None:
    stage_release(tmp_path, server, version)
    monkeypatch.setenv("HOLBUILD_PROBE_LEASE", "inherited")
    run_default_action(tmp_path, server)
    env = dict(line.split("=", 1) for line in Path(f"{logs[1]}.env").read_text().splitlines() if "=" in line)
    assert env.get("HOLBUILD_PROBE_LEASE") == expected


def test_action_exec_action_found_the_cache_unavailable_for_is_reported_as_it_said(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    record = f"holbuild-action-result-v1\nspec={SPEC}\ninput-key={'6' * 64}\nstatus=failed\nfailure=unavailable\n"
    monkeypatch.setenv("HOLBUILD_FAKE_RECORD", record)

    unavailable = run_default_action(tmp_path, server)

    assert unavailable
    assert server.completed == [record]


def test_worker_waits_before_claiming_again_after_the_cache_was_unavailable(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("REMOTE_EXEC_WORKER_TOKEN", "w")
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    monkeypatch.setattr(cli, "parse_args", lambda: worker_args(tmp_path, server))
    events: list[str] = []
    monkeypatch.setattr(Coordinator, "claim", lambda *_: events.append("claim") or ClaimResult(action=claim()))
    outcomes = iter([True, False, False])

    def run(*_: object, **__: object) -> bool:
        try:
            return next(outcomes)
        except StopIteration:
            raise KeyboardInterrupt from None

    monkeypatch.setattr(runner, "run_one", run)
    drain = lifecycle.Drain()
    monkeypatch.setattr(drain.stop, "wait", lambda seconds: events.append(f"wait {seconds}"))
    monkeypatch.setattr(cli, "Drain", lambda *_: drain)

    with pytest.raises(KeyboardInterrupt):
        cli.main()

    # Only the unavailable action is followed by a wait.
    assert events == ["claim", f"wait {cli.CLAIM_RETRY_SECONDS}", "claim", "claim", "claim"]


def test_the_lease_runs_from_when_the_claim_was_sent(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The coordinator starts the lease before its answer travels back, so a slow answer mustn't move the worker's
    deadline later than the coordinator's."""
    monkeypatch.setenv("REMOTE_EXEC_WORKER_TOKEN", "w")
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    monkeypatch.setattr(cli, "parse_args", lambda: worker_args(tmp_path, server))
    sent: list[float] = []

    def slow_claim(*_: object) -> ClaimResult:
        sent.append(time.monotonic())
        time.sleep(0.3)
        return ClaimResult(action=claim())

    monkeypatch.setattr(Coordinator, "claim", slow_claim)
    claim_sent: list[float] = []

    def run(*_: object, claimed: float, **__: object) -> bool:
        claim_sent.append(claimed)
        raise KeyboardInterrupt

    monkeypatch.setattr(runner, "run_one", run)

    with pytest.raises(KeyboardInterrupt):
        cli.main()

    assert claim_sent[0] <= sent[0]


@pytest.mark.parametrize("disk_full", [pytest.param(False, id="roomy"), pytest.param(True, id="full")])
def test_action_exiting_without_a_record_is_retried_or_handed_back(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch, disk_full: bool,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    monkeypatch.setenv("HOLBUILD_FAKE_CRASH", "1")
    if disk_full:
        monkeypatch.setattr(telemetry_module, "free_bytes", lambda _path: GIB)

    with pytest.raises(RuntimeError, match="exited 70 without a result record"):
        run_default_action(tmp_path, server)

    if disk_full:
        short = f"{tempfile.gettempdir()} has {GIB // 2**20} MiB free, below {DISK_FLOOR // 2**20} MiB"
        detail = f"the worker's disk is full: exec-action exited 70 without a result record; {short}"
        assert server.completed == [failed_record(SPEC, "unavailable", detail)]
    else:
        assert server.completed == [failed_record(SPEC, "internal")]


@pytest.mark.parametrize(
    ("crash", "failure", "detail"),
    [
        ("KILL", "memory", "exec-action was killed by SIGKILL without a result, as by the kernel's OOM killer"),
        ("TERM", "unavailable", "exec-action was stopped by SIGTERM without a result"),
        ("INT", "unavailable", "exec-action was stopped by SIGINT without a result"),
    ],
)
def test_action_killed_by_a_signal_without_a_record_is_reported_by_the_signal(
    tmp_path: Path,
    server: Server,
    logs: tuple[Path, Path],
    monkeypatch: pytest.MonkeyPatch,
    crash: str,
    failure: str,
    detail: str,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    monkeypatch.setenv("HOLBUILD_FAKE_CRASH", crash)

    unavailable = run_default_action(tmp_path, server)

    assert unavailable == (failure == "unavailable")
    # SIGKILL alone does not establish an OOM kill.
    assert server.completed == (
        [failed_record(SPEC, failure, detail, memory_cause="sigkill-unknown") + "max-heap-mb=12000\n"]
        if failure == "memory" else [failed_record(SPEC, failure, detail)]
    )


def test_a_worker_on_a_full_disk_hands_the_action_back_and_claims_again_only_once_there_is_room(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    monkeypatch.setenv("REMOTE_EXEC_WORKER_TOKEN", "w")
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    source = f"file://{tmp_path}/holbuild-{{version}}.tar.gz"
    monkeypatch.setattr(cli, "parse_args", lambda: worker_args(tmp_path, server, "--holbuild-source-url", source))
    full = False
    statvfs = os.statvfs
    read: list[str] = []

    def disk(path: str) -> os.statvfs_result | SimpleNamespace:
        if not path.startswith(str(tmp_path)) and path != tempfile.gettempdir():
            return statvfs(path)
        read.append(path)
        return SimpleNamespace(f_bavail=GIB if full else 100 * GIB, f_frsize=1)

    temporary_directory = tempfile.TemporaryDirectory

    def scratch(*args: object, **kwargs: object) -> tempfile.TemporaryDirectory[str]:
        # Inject ENOSPC for worker staging, not for the fake release build.
        if full and kwargs.get("dir") is None:
            raise OSError(errno.ENOSPC, os.strerror(errno.ENOSPC), "/var/tmp/tmpfull")
        return temporary_directory(*args, **kwargs)  # type: ignore[call-overload]

    monkeypatch.setattr(telemetry_module, "free_bytes", free_bytes)
    monkeypatch.setattr(telemetry_module.os, "statvfs", disk)
    monkeypatch.setattr(runner.tempfile, "TemporaryDirectory", scratch)
    events: list[str] = []

    def claim_ready(*_: object) -> ClaimResult:
        nonlocal full
        events.append("claim")
        if events.count("claim") == 1:
            full = True  # the disk fills between the worker's look at it and the claim, as siblings write
        if events.count("claim") == 3:
            raise KeyboardInterrupt
        return ClaimResult(action=claim())

    monkeypatch.setattr(Coordinator, "claim", claim_ready)
    drain = lifecycle.Drain()

    def wait(seconds: float) -> bool:
        nonlocal full
        events.append(f"wait {seconds}")
        if seconds == runner.DISK_POLL_SECONDS:
            full = False
        return False

    monkeypatch.setattr(drain.stop, "wait", wait)
    monkeypatch.setattr(cli, "Drain", lambda *_: drain)

    with pytest.raises(KeyboardInterrupt):
        cli.main()

    short = f"{tempfile.gettempdir()} has {GIB // 2**20} MiB free, below {DISK_FLOOR // 2**20} MiB"
    assert server.completed == [
        failed_record(
            SPEC, "unavailable", f"the worker's disk is full: [Errno 28] No space left on device: '/var/tmp/tmpfull'; {short}"
        ),
        RECORD,
    ]
    assert events == ["claim", f"wait {cli.CLAIM_RETRY_SECONDS}", f"wait {runner.DISK_POLL_SECONDS}", "claim", "claim"]
    assert str(tmp_path / "cache") in read
    [report] = server.reports
    assert report["host"]["disk_free"] == GIB  # type: ignore[index]


def test_action_whose_spec_an_unreachable_cache_does_not_give_is_reported_unavailable(
    tmp_path: Path, server: Server, logs: tuple[Path, Path]
) -> None:
    unreachable = Releases(
        str(tmp_path / "releases"), f"file://{tmp_path}/holbuild-{{version}}.tar.gz", "http://127.0.0.1:1", None
    )
    with pytest.raises(CacheUnavailable, match="fetching spec"):
        run_one(
            Coordinator(server.url, "w"),
            worker_args(tmp_path, server),
            unreachable,
            Protection(None, None),
            claim(),
            Phases(),
        )

    [record] = server.completed
    assert record.startswith(failed_record(SPEC, "unavailable") + f"detail=fetching spec {SPEC}")
    assert not logs[1].exists()


def test_action_whose_spec_transfer_is_cut_short_is_reported_unavailable(
    tmp_path: Path, server: Server, logs: tuple[Path, Path]
) -> None:
    server.cut_short = True
    with pytest.raises(CacheUnavailable, match="fetching spec"):
        run_default_action(tmp_path, server)

    [record] = server.completed
    assert record.startswith(failed_record(SPEC, "unavailable") + f"detail=fetching spec {SPEC}")


def test_action_whose_spec_the_cache_lost_is_reported_for_a_counted_retry(
    tmp_path: Path, server: Server, logs: tuple[Path, Path]
) -> None:
    with pytest.raises(RuntimeError, match="404"):
        run_default_action(tmp_path, server)

    [record] = server.completed
    result = parse_result(record)
    assert (result.failure, result.log_sha256) == ("internal", None)
    assert result.detail is not None
    assert SPEC in result.detail and "HTTP 404" in result.detail
    assert not logs[1].exists()


def test_action_whose_release_does_not_build_is_reported_for_a_retry(
    tmp_path: Path, server: Server, logs: tuple[Path, Path]
) -> None:
    release_tarball(tmp_path / "holbuild-1.2.3.tar.gz", "1.2.3", "bin/holbuild:\n\texit 1\n")
    server.specs[SPEC] = "holbuild-action-spec-v1\nholbuild-version=1.2.3\n"

    with pytest.raises(subprocess.CalledProcessError):
        run_default_action(tmp_path, server)

    assert server.completed == [failed_record(SPEC, "internal")]
    assert not logs[1].exists()


@pytest.mark.parametrize(
    ("version", "reason"),
    [("1.2.4", "holbuild 1.2.4 has no release at "), ("0.13.57", "holbuild 0.13.57 predates mandatory action isolation")],
)
def test_action_of_an_unreleased_holbuild_is_rejected_saying_why(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], version: str, reason: str
) -> None:
    server.specs[SPEC] = f"holbuild-action-spec-v1\nholbuild-version={version}\n"

    run_default_action(tmp_path, server)

    [record] = server.completed
    assert record.startswith(failed_record(SPEC, "spec-rejected"))
    result = parse_result(record)
    assert (result.failure, result.log_sha256) == ("spec-rejected", None)
    assert result.detail is not None and result.detail.startswith(f"the worker refuses the action: {reason}")
    assert not logs[1].exists()


def test_action_of_a_release_below_the_workers_minimum_is_rejected(
    tmp_path: Path, server: Server, logs: tuple[Path, Path]
) -> None:
    server.specs[SPEC] = "holbuild-action-spec-v1\nholbuild-version=1.2.3\n"

    run_one(
        Coordinator(server.url, "w"),
        worker_args(tmp_path, server),
        replace(releases(tmp_path, server), min_release=(1, 2, 4)),
        Protection(None, None),
        claim(),
        Phases(),
    )

    [record] = server.completed
    result = parse_result(record)
    assert result.failure == "spec-rejected"
    assert result.detail == "the worker refuses the action: holbuild 1.2.3 is older than this worker's minimum release 1.2.4"
    assert not logs[1].exists()


def test_only_a_worker_that_loads_ahead_claims_ahead(tmp_path: Path, server: Server) -> None:
    assert not worker_args(tmp_path, server).load_ahead
    assert worker_args(tmp_path, server, "--load-ahead").load_ahead
    assert Coordinator(server.url, "w", load_ahead=True).claim(["standard"], "w", 0, Phases()).timed_out
    assert server.claims[-1]["ahead"] is True


def test_host_rank_is_bounded_and_reported(telemetry: tuple[HostTelemetry, Path]) -> None:
    args = ["--coordinator", "http://coordinator.test", "--remote-cache", "http://cache.test", "--cache-limit-gb", "1"]
    assert parse_args(args).host_rank == 0
    assert parse_args([*args, "--host-rank", "1"]).host_rank == 1
    for bad in ("-1", "1001", "x"):
        with pytest.raises(SystemExit):
            parse_args([*args, "--host-rank", bad])
    reporter, _ = telemetry
    reporter.rank = 1
    assert (report := reporter.report()) is not None and report.rank == 1


def test_a_worker_reports_its_host_short_of_memory_as_it_starts_waiting_and_not_once_memory_is_back(
    host: Host, telemetry: tuple[HostTelemetry, Path], tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    reporter, _ = telemetry
    monkeypatch.setenv("REMOTE_EXEC_WORKER_TOKEN", "worker-secret")
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    args = worker_args(tmp_path, server)
    args.cooperate_dir = str(host.dir)
    monkeypatch.setattr(cli, "parse_args", lambda: args)
    monkeypatch.setattr(telemetry_module, "HostTelemetry", lambda *_, **__: reporter)
    host.available(10 * GIB)
    host.lease(3 * GIB)

    def wait(*_args: object, while_waiting: Callable[[], None], **_kwargs: object) -> None:
        while_waiting()
        host.available(20 * GIB)

    claiming: list[bool] = []

    def check_claim(*_args: object) -> None:
        report = reporter.report()
        assert report is not None
        claiming.append(report.memory_short)
        raise KeyboardInterrupt

    monkeypatch.setattr(runner, "wait_for_memory", wait)
    monkeypatch.setattr(Coordinator, "claim", check_claim)
    with pytest.raises(KeyboardInterrupt):
        cli.main()

    assert [report["host"]["memory_short"] for report in server.reports] == [True]
    assert claiming == [False]


def test_heartbeats_go_on_while_the_result_is_posted(
    tmp_path: Path, server: Server, logs: tuple[Path, Path],
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    server.unavailable = 2  # retried after 1 s and 2 s more, while the lease is renewed every 2 s

    run_one(Coordinator(server.url, "w"), worker_args(tmp_path, server), releases(tmp_path, server),
            Protection(None, None), replace(claim(), lease_s=6), Phases())

    assert server.completed == [RECORD]
    first, last = server.lease_posts.index("complete"), len(server.lease_posts) - 1
    assert server.lease_posts[last] == "complete"
    assert "heartbeat" in server.lease_posts[first:last], server.lease_posts


def test_an_action_s_time_is_split_around_its_hol_child(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    cooperate = tmp_path / "cooperate"
    cooperate.mkdir()
    monkeypatch.setenv("HOLBUILD_FAKE_LEASE", str(cooperate / "lease-1"))
    samples = iter(("before", "hol", "after"))
    expected = next(samples, None)

    def sample(pid: int, cooperate_dir: str) -> bool:
        nonlocal expected
        hol = runs_hol(pid, cooperate_dir)
        if expected is not None and hol == (expected == "hol"):
            (cooperate / f"lease-1.{expected}").touch()
            expected = next(samples, None)
        return hol

    monkeypatch.setattr(telemetry_module, "runs_hol", sample)
    phases = Phases()
    timed_phases: list[str] = []
    original_timed = phases.timed

    @contextlib.contextmanager
    def timed(name: str) -> Iterator[None]:
        timed_phases.append(name)
        with original_timed(name):
            yield

    monkeypatch.setattr(phases, "timed", timed)

    started = time.monotonic()
    run_one(
        Coordinator(server.url, "w"),
        worker_args(tmp_path, server, "--cooperate-dir", str(cooperate)),
        releases(tmp_path, server),
        Protection(None, None),
        claim(),
        phases,
    )

    seconds = phases.take()
    assert server.completed == [RECORD]
    assert seconds["before_hol"] >= 0.5 and seconds["hol"] >= 1 and seconds["after_hol"] >= 0.5
    assert timed_phases == ["lease", "release", "lease", "complete", "lease"]
    assert seconds["exec"] == 0
    assert sum(seconds.values()) == pytest.approx(time.monotonic() - started, abs=0.5)


def test_without_a_cooperate_dir_an_action_s_time_is_all_exec(
    tmp_path: Path, server: Server, logs: tuple[Path, Path]
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    phases = Phases()

    run_one(
        Coordinator(server.url, "w"),
        worker_args(tmp_path, server),
        releases(tmp_path, server),
        Protection(None, None),
        claim(),
        phases,
    )

    seconds = phases.take()
    assert seconds["exec"] >= 2 and seconds["before_hol"] == seconds["hol"] == seconds["after_hol"] == 0


def test_worker_reaps_the_action_when_the_memory_sampler_cannot_start(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    started: list[subprocess.Popen] = []

    def fail_to_start(process: subprocess.Popen, _cap_mb: int, _theory: str) -> None:
        started.append(process)
        raise RuntimeError("can't start new thread")

    monkeypatch.setattr(telemetry_module, "ActionMemory", fail_to_start)
    try:
        with pytest.raises(RuntimeError, match="can't start new thread"):
            run_default_action(tmp_path, server)
        (process,) = started
        assert process.returncode is not None
        assert server.completed == [failed_record(SPEC, "internal")]
    finally:
        for process in started:
            if process.returncode is None:
                lifecycle.stop_group(process)


@pytest.mark.parametrize(("heap", "worker_heap", "cap", "log_name"), [
    (100, 12000, 12388, "stage/key/subdir/holbuild-build.log"),
    (None, 12000, 24288, "stage/key/subdir/holbuild-build.log"),
    (None, 8000, 20288, "run.log"),
])
def test_worker_stops_an_action_when_process_tree_anonymous_memory_exceeds_cap(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
    heap: int | None, worker_heap: int, cap: int, log_name: str,
) -> None:
    release_tarball(tmp_path / "holbuild-1.2.3.tar.gz", "1.2.3")
    server.specs[SPEC] = "holbuild-action-spec-v1\nholbuild-version=1.2.3\ntarget pkg:ATheory\n"
    capped = replace(claim(), max_heap_mb=heap)
    monkeypatch.setenv("HOLBUILD_FAKE_HANG", "1")
    cache = tmp_path / "cache"
    current_log = cache / "action/.holbuild/logs/current/pkg/ATheory/build.log"
    current_log.parent.mkdir(parents=True)
    current_log.write_text("previous child output\n")
    active_log = cache / "action/.holbuild" / log_name
    active_log.parent.mkdir(parents=True, exist_ok=True)
    monkeypatch.setenv("HOLBUILD_CACHE", str(cache))
    monkeypatch.setenv("HOLBUILD_FAKE_CHILD_LOG", str(active_log))
    monkeypatch.setattr(telemetry_module, "HOL_SAMPLE_SECONDS", 0.2)

    child_file = Path(f"{logs[1]}.child")
    samples: list[int] = []

    def sample(pids: set[int], _cap_kib: int) -> tuple[int, tuple[str, int, int] | None]:
        if not child_file.exists():
            return 0, None
        if not (text := child_file.read_text()):
            return 0, None
        child = int(text)
        if child not in pids:
            return 0, None
        assert os.getpgid(child) == child
        samples.append(child)
        # Equality is allowed. On the next sample, two processes together exceed the cap.
        return cap * 1024 + (512 if len(samples) > 1 else 0), ("z3", child, (cap - 100) * 1024)

    monkeypatch.setattr(telemetry_module, "process_tree_anon_kib", sample)
    run_one(
        Coordinator(server.url, "w"),
        worker_args(tmp_path, server, "--max-heap", str(worker_heap)),
        releases(tmp_path, server),
        Protection(None, None),
        capped,
        Phases(),
    )

    assert len(samples) == 2
    child = int(child_file.read_text())
    detail = (
        f"worker RssAnon cap exceeded: process_tree_anon_peak_mb={cap}.50 "
        f"largest_process comm='z3' pid={child} anon_mb={cap - 100}.00 cap_mb={cap}"
    )
    (record,) = server.completed
    result = parse_result(record)
    assert (result.failure, result.memory_cause, result.max_heap_mb, result.detail) == (
        "memory", "worker-anon-cap", heap or worker_heap, detail,
    )
    assert active_log.read_text() == f"active child output\n\nholbuild: {detail}\n"
    assert current_log.read_text() == "previous child output\n"
    assert exit_state(child) in ("Z", None)


@pytest.mark.parametrize("sample_seconds, peak", [(0.05, {"peak-anon-mb": 3000}), (60, {})])
def test_worker_reports_the_action_s_anonymous_memory_cap_and_sampled_peak(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
    sample_seconds: float, peak: dict[str, int],
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    monkeypatch.setattr(telemetry_module, "HOL_SAMPLE_SECONDS", sample_seconds)
    samples = iter([1000, 3000])

    def sample(pids: set[int], _cap_kib: int) -> tuple[int, tuple[str, int, int] | None]:
        mib = next(samples, 2000)
        return mib * 1024, ("hol", min(pids), mib * 1024)

    monkeypatch.setattr(telemetry_module, "process_tree_anon_kib", sample)
    run_one(Coordinator(server.url, "w"), worker_args(tmp_path, server, "--max-heap", "4000"),
            releases(tmp_path, server), Protection(None, None), claim(), Phases())

    assert server.completed == [RECORD]
    assert server.memory == [{"anon-cap-mb": 4000 + runner.ANON_HEADROOM_MIB, **peak}]


def test_worker_reports_memory_when_the_cap_trips_as_it_reads_the_child_result(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    monkeypatch.setenv("HOLBUILD_FAKE_AFTER", "60")
    monkeypatch.setattr(telemetry_module, "HOL_SAMPLE_SECONDS", 0.05)
    result_read = threading.Event()
    action_killed = threading.Event()

    def sample(pids: set[int], _cap_kib: int) -> tuple[int, tuple[str, int, int] | None]:
        if not result_read.is_set():
            return 0, None
        pid = int(Path(f"{logs[1]}.pid").read_text())
        assert pid in pids
        return 30000 * 1024, ("holbuild", pid, 30000 * 1024)

    kill_group = lifecycle.kill_group
    read_result = runner.read_result

    def kill(process: subprocess.Popen) -> None:
        kill_group(process)
        action_killed.set()

    def read(path: str) -> str | None:
        record = read_result(path)
        if record is not None:
            result_read.set()
            assert action_killed.wait(10), "worker did not kill the action during result selection"
        return record

    monkeypatch.setattr(telemetry_module, "process_tree_anon_kib", sample)
    monkeypatch.setattr(lifecycle, "kill_group", kill)
    monkeypatch.setattr(runner, "read_result", read)
    run_default_action(tmp_path, server)

    (record,) = server.completed
    result = parse_result(record)
    assert (result.failure, result.memory_cause) == ("memory", "worker-anon-cap")


def test_worker_caps_memory_after_the_result_and_reaper_handoff(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage_release(tmp_path, server, "1.2.3")
    cache = tmp_path / "cache"
    monkeypatch.setenv("HOLBUILD_CACHE", str(cache))
    monkeypatch.setenv("HOLBUILD_FAKE_LOCK", "1")
    monkeypatch.setenv("HOLBUILD_FAKE_AFTER", "60")
    monkeypatch.setattr(telemetry_module, "HOL_SAMPLE_SECONDS", 0.2)
    over_cap = threading.Event()

    def sample(pids: set[int], _cap_kib: int) -> tuple[int, tuple[str, int, int] | None]:
        if not over_cap.is_set():
            return 0, None
        pid = int(Path(f"{logs[1]}.pid").read_text())
        assert pid in pids
        return 30000 * 1024, ("holbuild", pid, 30000 * 1024)

    monkeypatch.setattr(telemetry_module, "process_tree_anon_kib", sample)
    coordinator = Coordinator(server.url, "w")
    reaper = runner.Reaper(coordinator.drain, str(cache / "action.lock"))
    log = cache / "action-memory/build.log"
    try:
        run_one(coordinator, worker_args(tmp_path, server), releases(tmp_path, server),
                Protection(None, None), claim(), Phases(), reaper=reaper)
        assert reaper.busy()
        over_cap.set()
        wait_for_file(log)
    finally:
        reaper.stop()
    assert "worker RssAnon cap exceeded" in log.read_text()
    assert server.completed == [RECORD]


@pytest.mark.parametrize(
    ("ahead", "recover", "lost_ack"),
    [(False, False, False), (True, False, False), (False, True, False), (False, False, True)],
    ids=["plain", "load-ahead", "recover-on-same-worker", "committed-503-then-409"],
)
async def test_a_memory_refusal_releases_the_claim_to_a_healthy_worker(
    tmp_path: Path, server: Server, host: Host, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
    coordinator: FleetCoordinator, cache: helpers.FakeCache, telemetry: tuple[HostTelemetry, Path], ahead: bool, recover: bool,
    lost_ack: bool, capsys: pytest.CaptureFixture[str],
) -> None:
    stage_release(tmp_path, server, "0.15.70")
    server.specs[helpers.spec("action")] = server.specs[SPEC]
    cache_dir = tmp_path / "cache"
    gate = tmp_path / "action-gate"
    monkeypatch.setenv("HOLBUILD_CACHE", str(cache_dir))
    monkeypatch.setenv("REMOTE_EXEC_WORKER_TOKEN", helpers.WORKER_TOKEN)
    monkeypatch.setenv("ECS_AGENT_URI", server.url)
    host.lease(3 * GIB)
    coordinator.settings.lease_seconds = 600
    app = create_app(coordinator, coordinator.settings)
    claim_count = 0
    waits: list[float | None] = []
    drain = lifecycle.Drain()

    def fail_peer_read(
        _conn: sa.Connection, _cursor: sa.engine.interfaces.DBAPICursor, _statement: str,
        _params: tuple[str, ...], context: sa.engine.ExecutionContext, _executemany: bool,
    ) -> None:
        if context.compiled is not None and context.compiled.statement is sql.PEERS:
            raise sa.exc.TimeoutError("reading peer actions")

    async def track_worker(scope: Scope, receive: Receive, send: Send) -> None:
        nonlocal claim_count
        completing_retry = False
        if scope["type"] == "http":
            if scope["path"] == "/v1/work/claim":
                claim_count += 1
            completing_retry = recover and bool(waits) and scope["path"].endswith("/complete")
        if completing_retry:
            cache.keys.add(helpers.ac_key("action"))
            drain.stop.set()
        await app(scope, receive, send)

    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        url = f"http://127.0.0.1:{listener.getsockname()[1]}"
        endpoint = uvicorn.Server(uvicorn.Config(
            track_worker, log_level="error", lifespan="off", interface="asgi3", ws="none",
        ))
        serving = asyncio.create_task(endpoint.serve(sockets=[listener]))
        try:
            await helpers.wait_until(lambda: endpoint.started, 3)
            async with httpx.AsyncClient(base_url=url, trust_env=False) as http:
                if ahead:
                    batch_id = await helpers.submit(
                        http, ["parent", "action"], [("action", "parent")], speculative_loading="4",
                    )
                    parent = await helpers.claim_named(http, "parent")
                else:
                    batch_id = await helpers.submit(http, ["action"])
                args = worker_args(tmp_path, server, "--cooperate-dir", str(host.dir), "--name", "short")
                args.coordinator = url
                args.holbuild_source_url = releases(tmp_path, server).source_url
                args.load_ahead = ahead

                claim_count_before = claim_count
                tick = 0
                wait = drain.wake.wait

                def wait_for_action_sample(timeout: float | None = None) -> bool:
                    nonlocal tick
                    if tick == 122:
                        return wait(timeout)
                    if tick == 0:
                        wait_for_file(logs[1].with_suffix(".ready"))
                        host.available(10 * GIB)
                    tick += 1
                    if tick == 122:
                        for suffix in (".before", ".hol", ".after"):
                            gate.with_suffix(suffix).touch()
                    return False

                def wait_after_refusal(timeout: float | None = None) -> bool:
                    waits.append(timeout)
                    if recover and len(waits) == 1:
                        assert [request["ProtectionEnabled"] for request in server.protection] == [True, False]
                        host.available(40 * GIB)
                        return False
                    drain.stop.set()
                    return True

                with monkeypatch.context() as worker_patch:
                    worker_patch.setenv("HOLBUILD_FAKE_LEASE", str(gate))
                    worker_patch.setenv("HOLBUILD_FAKE_TERM_RECORD", failed_record(helpers.spec("action"), "unavailable"))
                    worker_patch.setenv("HOLBUILD_FAKE_RECORD", helpers.result("action", "built"))
                    worker_patch.setattr(cli, "parse_args", lambda: args)
                    worker_patch.setattr(cli, "Drain", lambda _seconds: drain)
                    worker_patch.setattr(drain, "installed", contextlib.nullcontext)
                    worker_patch.setattr(drain.wake, "wait", wait_for_action_sample)
                    worker_patch.setattr(drain.stop, "wait", wait_after_refusal)
                    clock = SimpleNamespace(monotonic=lambda: 1000.0 + tick, sleep=time.sleep)
                    worker_patch.setattr(cli, "time", clock)
                    worker_patch.setattr(client, "time", clock)
                    worker_patch.setattr(runner, "time", clock)
                    worker_patch.setattr(client, "time", clock)
                    await asyncio.to_thread(cli.main)

                await coordinator.released()
                assert ("--ahead-parent" in logs[1].read_text()) == ahead
                assert waits == [runner.MEMORY_POLL_SECONDS]
                protection = [request["ProtectionEnabled"] for request in server.protection]
                status = await helpers.batch(http, batch_id)
                action = next(action for action in status["actions"] if action["theory"] == "pkg:action")
                if recover:
                    assert tick == 122
                    assert claim_count == claim_count_before + 2
                    assert protection == [True, False, True, False]
                    assert status["state"] == "done"
                    assert (action["attempts"], action["interruptions"]) == (1, 0)
                    return

                assert tick == 121
                assert claim_count == claim_count_before + 1
                assert protection == [True, False]
                assert action["state"] == ("waiting" if ahead else "ready")
                assert (action["attempts"], action["interruptions"], action["last_failure"], action["failure_detail"]) == (
                    0, 0, None, None,
                )
                queue = (await http.get("/v1/queue", headers=helpers.CLIENT)).json()
                [short] = [h for h in queue["hosts"] if h["id"] == telemetry[0].id]
                assert short["memory_short"] and short["quarantined"] is None
                assert telemetry[0].id not in coordinator.hosts.infra_streak
                assert not coordinator.holds.refusing_hosts

                if ahead:
                    await helpers.complete_built(http, cache, parent, "parent")
                    await coordinator.released()
                host.available(40 * GIB)
                healthy = HostTelemetry(str(host.dir), 3 * GIB)
                healthy.id = "healthy"
                worker = Coordinator(url, helpers.WORKER_TOKEN, healthy)
                try:
                    phases = Phases()
                    retried = await asyncio.to_thread(worker.claim, ["standard"], "healthy", 0, phases)
                    assert retried.action is not None and retried.action.theory == "pkg:action"
                    cache.keys.add(helpers.ac_key("action"))
                    monkeypatch.setenv("HOLBUILD_FAKE_RECORD", helpers.result("action", "built"))
                    listener = helpers.sql_listener(coordinator.engine.sync_engine, "before_cursor_execute", fail_peer_read)
                    with listener if lost_ack else contextlib.nullcontext():
                        assert not await asyncio.to_thread(
                            run_one, worker, args, releases(tmp_path, server), Protection(None, None), retried.action, phases,
                        )
                finally:
                    worker.close()
                assert (await helpers.batch(http, batch_id))["state"] == "done"
                if lost_ack:
                    stderr = capsys.readouterr().err
                    assert "complete answered 503" in stderr and "result dropped as stale" in stderr
                    [row] = [event for event in admission_events(stderr) if event.attempt == retried.action.attempt_token]
                    assert row.status == "built" and row.report_us is not None
                    assert row.applied is None and row.ack_us is None
        finally:
            drain.stop.set()
            endpoint.should_exit = True
            await serving


@pytest.mark.parametrize("mode", ["steady", "restart", "drain"])
async def test_real_worker_keeps_host_room_until_the_action_root_unlocks(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch,
    coordinator: FleetCoordinator, cache: helpers.FakeCache, telemetry: tuple[HostTelemetry, Path], mode: str,
) -> None:
    observer, _ = telemetry
    home = {"id": observer.id}
    check = {"tier": "standard", "worker": "check", "kind": "check", "host_workers": 1, "host": home}
    cache_dir = tmp_path / "cache"
    unlock = tmp_path / "unlock"
    monkeypatch.setenv("HOLBUILD_CACHE", str(cache_dir))
    monkeypatch.setenv("HOLBUILD_FAKE_LOCK", "1")
    monkeypatch.setenv("HOLBUILD_FAKE_HOLD", "0")
    monkeypatch.setenv("HOLBUILD_FAKE_UNLOCK", str(unlock))
    monkeypatch.setenv("HOLBUILD_FAKE_AFTER", "60")
    monkeypatch.setenv("HOLBUILD_FAKE_RECORD", helpers.result("running", "failed", "proof", publication="pending"))
    stage_release(tmp_path, server, "1.2.3")
    server.specs[helpers.spec("running")] = server.specs[SPEC]
    app = create_app(coordinator, coordinator.settings)

    async def current_app(scope: Scope, receive: Receive, send: Send) -> None:
        await app(scope, receive, send)

    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        url = f"http://127.0.0.1:{listener.getsockname()[1]}"
        endpoint = uvicorn.Server(uvicorn.Config(current_app, log_level="error", lifespan="off", interface="asgi3", ws="none"))
        serving = asyncio.create_task(endpoint.serve(sockets=[listener]))
        worker = Coordinator(url, helpers.WORKER_TOKEN, observer)
        reaper = runner.Reaper(worker.drain, str(cache_dir / "action.lock"))
        action = None
        try:
            await helpers.wait_until(lambda: endpoint.started, 3)
            async with httpx.AsyncClient(base_url=url, trust_env=False) as http:
                await helpers.submit_as(http, "seed", "repeat")
                seed = await helpers.claim(http, worker="ordinary", host=home)
                cache.keys.add(helpers.ac_key("seed"))
                assert (await helpers.complete(
                    http, seed["attempt_token"], helpers.result("seed", "built", checkpoint_target="true"),
                )).is_success
                assert (await http.post("/v1/work/report", json=check, headers=helpers.WORKER)).is_success
                running = await helpers.submit(http, ["running"], probe="false")
                picked = await asyncio.to_thread(worker.claim, ["standard"], "ordinary", 0, Phases())
                assert picked.action is not None and picked.action.theory == "pkg:running"
                action = asyncio.create_task(asyncio.to_thread(
                    run_one, worker, worker_args(tmp_path, server, "--name", "ordinary"), releases(tmp_path, server),
                    Protection(None, None), picked.action, Phases(), reaper=reaper,
                ))
                async with asyncio.timeout(12):
                    while (await helpers.states(http, running))["running"] != "failed":
                        await asyncio.sleep(0.01)
                pid = int(Path(f"{logs[1]}.pid").read_text())
                assert not runner.released(str(cache_dir / "action.lock"))

                if mode == "drain":
                    with worker.drain.installed():
                        signal.raise_signal(signal.SIGTERM)
                    await helpers.wait_until(lambda: coordinator.hosts.draining(observer.id, "ordinary"), 3)
                    assert not runner.released(str(cache_dir / "action.lock"))

                if mode == "restart":
                    restarted = FleetCoordinator(coordinator.engine, coordinator.cache, coordinator.settings)
                    await restarted.record_startup()
                    key = theory_key("pkg:repeat", None)
                    restarted.locality_index.ran_on(observer.id, key)
                    restarted.locality_index.remember_saver(observer.id, key)
                    app = create_app(restarted, restarted.settings)
                    reading = helpers.make_host_report(observer.id)
                    restarted.report_host(reading)
                first_edit = await helpers.submit_as(http, "first-edit", "repeat")
                async with asyncio.timeout(3):
                    while (await helpers.states(http, str(first_edit)))["repeat"] != "ready":
                        await asyncio.sleep(0.01)
                assert (await helpers.post_claim(http, check)).status_code == 204

                unlock.touch()
                await asyncio.wait_for(asyncio.shield(action), 5)
                process_path = Path(f"/proc/{pid}")
                if mode == "drain":
                    await helpers.wait_until(lambda: not reaper.busy() and not process_path.exists(), 5)
                else:
                    assert reaper.busy() and process_path.exists()
                await asyncio.to_thread(worker.report, ["standard"], "ordinary")
                response = await helpers.post_claim(http, check)
                assert response.status_code == 200 and response.json()["last_host"]

                await asyncio.to_thread(reaper.stop)
                assert not process_path.exists()
                assert (await helpers.complete(
                    http, response.json()["attempt_token"], helpers.result("first-edit", "failed", "memory_refused"),
                )).is_success
                await helpers.submit_as(http, "second-edit", "repeat")
                response = await helpers.post_claim(http, check)
                assert response.status_code == 200 and response.json()["last_host"]
        finally:
            unlock.touch()
            if action is not None:
                await asyncio.gather(action, return_exceptions=True)
            await asyncio.to_thread(reaper.stop)
            worker.close()
            endpoint.should_exit = True
            await serving


def test_bootstrap_spec_uses_second_node_when_primary_is_unreachable(tmp_path: Path, server: Server) -> None:
    import hashlib

    from remote_exec.cache import ranked_nodes

    nodes = ["http://127.0.0.1:1", server.url]
    digest = next(
        key for i in range(100)
        if ranked_nodes(nodes, key := hashlib.sha256(str(i).encode()).hexdigest())[0] == nodes[0]
    )
    server.specs[digest] = "holbuild-action-spec-v1\nholbuild-version=1.2.3\n"
    ring = Releases(str(tmp_path), "unused", ",".join(nodes), None)
    assert ring.read_spec(digest).version == "1.2.3"


@pytest.mark.parametrize("status", [404, 429, 503])
def test_bootstrap_spec_falls_back_before_parsing(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, status: int
) -> None:
    from remote_exec.cache import ranked_nodes

    nodes = ["http://one.test", "http://two.test"]
    asked: list[str] = []

    def fetch(command: list[str], **kwargs: object) -> subprocess.CompletedProcess[bytes]:
        asked.append(command[-1])
        assert "--retry" not in command
        if len(asked) == 1:
            return subprocess.CompletedProcess(command, 22, f"\n{status}".encode(), b"HTTP error")
        return subprocess.CompletedProcess(command, 0, b"holbuild-version=1.2.3\n\n200", b"")

    monkeypatch.setattr(subprocess, "run", fetch)
    assert Releases(str(tmp_path), "unused", ",".join(nodes), None).read_spec(SPEC).version == "1.2.3"
    assert asked == [f"{node}/cas/{SPEC}" for node in ranked_nodes(nodes, SPEC)]


@pytest.mark.parametrize(("statuses", "error", "message"), [
    ((503, 404), CacheUnavailable, "HTTP 503"),
    ((404, 503), CacheUnavailable, "HTTP 503"),
    ((404, 404), MissingSpec, "HTTP 404"),
    ((503, 429), CacheUnavailable, "HTTP 429|HTTP 503"),
    ((404, 403), RuntimeError, "HTTP 403"),
    ((403,), RuntimeError, "HTTP 403"),
])
def test_bootstrap_spec_distinguishes_miss_from_outage(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, statuses: tuple[int, ...],
    error: type[RuntimeError], message: str,
) -> None:
    from remote_exec.cache import ranked_nodes

    nodes = ["http://one.test", "http://two.test"]
    asked: list[str] = []

    def fetch(command: list[str], **kwargs: object) -> subprocess.CompletedProcess[bytes]:
        status = statuses[len(asked)] if len(asked) < len(statuses) else 404
        asked.append(command[-1])
        return subprocess.CompletedProcess(command, 22, f"\n{status}".encode(), f"HTTP {status}".encode())

    monkeypatch.setattr(subprocess, "run", fetch)
    ring = Releases(str(tmp_path), "unused", ",".join(nodes), None)
    # A spec must be there: a node that fails leaves it unavailable, even beside a 404.
    with pytest.raises(error, match=message) as caught:
        ring.read_spec(SPEC)
    assert type(caught.value) is error
    assert asked == [f"{node}/cas/{SPEC}" for node in ranked_nodes(nodes, SPEC)[:len(statuses)]]


def test_worker_discovery_exposes_only_a_scoped_token_to_the_action_and_cleans_it_on_exit(
    tmp_path: Path, server: Server, logs: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch
) -> None:
    token = "worker-secret-discovery-test"
    inherited_config = tmp_path / "coordinator.curl"
    inherited_config.write_text(token)
    monkeypatch.setattr(os, "environ", {
        "PATH": os.environ["PATH"], "HOME": str(tmp_path),
        "FAKE_BUILD_LOG": str(logs[0]), "HOLBUILD_FAKE_LOG": str(logs[1]),
        "REMOTE_EXEC_WORKER_TOKEN": token,
        "HOLBUILD_CACHE": str(tmp_path / "cache"),
        "HOLBUILD_REMOTE_CACHE_DISCOVERY_URL": server.url + "/v1/cache/members",
        "HOLBUILD_REMOTE_CACHE_DISCOVERY_TOKEN": token,
        "HOLBUILD_REMOTE_CACHE_DISCOVERY_CURL_CONFIG": str(inherited_config),
        "HOLBUILD_REMOTE_EXEC_CURL_CONFIG": str(inherited_config),
        "HOLBUILD_REMOTE_EXEC_TOKEN": token,
    })
    stage_release(tmp_path, server, "1.2.3")
    monkeypatch.setattr(cli, "parse_args", lambda: worker_args(
        tmp_path, server, "--holbuild-source-url", f"file://{tmp_path}/holbuild-{{version}}.tar.gz",
    ))
    monkeypatch.setattr(client, "refresh_cache_members", lambda _c, membership, _url, now: membership.current(now))
    paths: list[Path] = []
    claims = iter([claim()])

    def claim_then_exit(*_: object) -> ClaimResult:
        claimed = next(claims, None)
        if claimed is not None:
            return ClaimResult(action=claimed)
        env = dict(line.split("=", 1) for line in Path(f"{logs[1]}.env").read_text().splitlines() if "=" in line)
        assert "REMOTE_EXEC_WORKER_TOKEN" not in env
        assert "HOLBUILD_REMOTE_CACHE_DISCOVERY_TOKEN" not in env
        assert not any(name.startswith("HOLBUILD_REMOTE_EXEC_") for name in env)
        assert all(token not in value for value in env.values())
        for value in env.values():
            path = Path(value)
            if path.is_file():
                assert token.encode() not in path.read_bytes()
        assert env["HOLBUILD_REMOTE_CACHE_DISCOVERY_URL"] == server.url + "/v1/cache/members"
        config = Path(env["HOLBUILD_REMOTE_CACHE_DISCOVERY_CURL_CONFIG"])
        paths.append(config)
        assert config != inherited_config
        assert config.stat().st_mode & 0o777 == 0o600
        assert config.parent.stat().st_mode & 0o777 == 0o700
        assert config.read_text() == f'header = "Authorization: Bearer {cache_discovery_token(token)}"\n'
        raise KeyboardInterrupt

    monkeypatch.setattr(Coordinator, "claim", claim_then_exit)
    with pytest.raises(KeyboardInterrupt):
        cli.main()
    assert server.completed == [RECORD]
    assert logs[1].read_text().split()[:2] == ["--remote-cache", server.url]
    assert len(paths) == 1 and not paths[0].exists()


@pytest.mark.parametrize("newline", ["\r", "\n", "\r\n"])
def test_worker_rejects_newlines_before_an_http_error_can_print_its_token(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str], newline: str
) -> None:
    token = "worker-secret" + newline
    monkeypatch.setenv("REMOTE_EXEC_WORKER_TOKEN", token)
    monkeypatch.setattr(cli, "parse_args", lambda: worker_args(tmp_path, server))
    with pytest.raises(SystemExit) as error:
        cli.main()
    assert str(error.value) == "worker token must not contain a newline"
    captured = capsys.readouterr()
    assert "worker-secret" not in captured.out + captured.err


def test_worker_refuses_plain_http_discovery_with_a_cache_curl_config(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("REMOTE_EXEC_WORKER_TOKEN", "worker-secret")
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    monkeypatch.setenv("HOLBUILD_REMOTE_CACHE_DISCOVERY_URL", server.url + "/v1/cache/members")
    monkeypatch.setenv("HOLBUILD_REMOTE_CACHE_CURL_CONFIG", str(tmp_path / "cache.curl"))
    monkeypatch.setenv("HOLBUILD_REMOTE_CACHE_ALLOWED_URLS", "http://burst.example")
    monkeypatch.setattr(cli, "parse_args", lambda: worker_args(tmp_path, server))
    monkeypatch.setattr(Coordinator, "claim", lambda *_: pytest.fail("claimed with an unsafe cache allowlist"))
    with pytest.raises(SystemExit, match="plain-HTTP endpoint"):
        cli.main()


def test_worker_refreshes_bootstrap_membership_after_memory_and_claim_waits(
    tmp_path: Path, server: Server, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("REMOTE_EXEC_WORKER_TOKEN", "worker-secret")
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    monkeypatch.setenv("HOLBUILD_REMOTE_CACHE_DISCOVERY_URL", server.url + "/v1/cache/members")
    args = worker_args(tmp_path, server)
    args.cooperate_dir = str(tmp_path / "cooperate")
    monkeypatch.setattr(cli, "parse_args", lambda: args)
    monkeypatch.setattr(telemetry_module, "HostTelemetry", lambda *_, **__: None)
    events: list[str] = []
    monkeypatch.setattr(runner, "wait_for_memory", lambda *_, **_kwargs: events.append("memory") or False)
    monkeypatch.setattr(Coordinator, "claim", lambda *_: events.append("claim") or ClaimResult(action=claim()))

    def refresh(_coordinator, membership, _url, now):
        events.append("refresh")
        membership.allowed.append("https://joined.example")
        membership.update("holbuild-cache-members-v1\n" + server.url + "\nhttps://joined.example\n", now)
        return membership.current(now)

    def run(_coordinator, _args, releases, *_rest, **_kwargs):
        assert "https://joined.example" in releases.remote_cache
        events.append("run")
        raise KeyboardInterrupt

    monkeypatch.setattr(client, "refresh_cache_members", refresh)
    monkeypatch.setattr(runner, "run_one", run)
    with pytest.raises(KeyboardInterrupt):
        cli.main()
    assert events == ["memory", "claim", "refresh", "run"]
