import fcntl
import sys
import threading
import time
from collections.abc import Callable, Iterator
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from dataclasses import dataclass
from hashlib import sha256
from pathlib import Path
from uuid import uuid4

import pytest

from remote_exec.call_work import CallClaim, ClaimTrace
from remote_exec.worker.client import Coordinator
from remote_exec.worker.preparation import PreparationQueue, PreparationSource
from remote_exec.worker.releases import Releases
from remote_exec.worker.telemetry import HostReport, HostTelemetry
from worker_host import GIB, Host
from worker_server import Server

VERSION = "0.15.91"
SOURCE = "1" * 64
SAVED = "2" * 64


@dataclass
class PreparationHost:
    root: Path
    memory: Host
    releases: Releases
    sink: Server
    cleanup: ExitStack
    spec: str

    @property
    def cache(self) -> Path:
        return self.root / "cache"

    @property
    def started(self) -> Path:
        return self.root / "preparation-starts"

    @property
    def driver_pid(self) -> Path:
        return self.root / "preparation-driver"

    def queue(self, worker: str, *, checks_only: bool = False, cache: Path | None = None) -> PreparationQueue:
        host = HostTelemetry(str(self.memory.dir), 3 * GIB)
        host.id = "home"
        coordinator = Coordinator(self.sink.url, "worker", host=host)
        queue = PreparationQueue(
            self.cache if cache is None else cache,
            coordinator,
            worker=worker,
            max_heap=3072,
            cooperate_dir=None if checks_only else str(self.memory.dir),
        )
        self.cleanup.callback(coordinator.close)
        self.cleanup.callback(queue.close)
        return queue

    def edit(self, *, elapsed: float = 0.0, wall: int | None = None) -> CallClaim:
        call = uuid4()
        now = time.time_ns() // 1000
        trace = ClaimTrace(
            request=str(call),
            ready_us=now - int(elapsed * 1_000_000),
            leased_us=now,
            file="checkout:theory",
            recheck=True,
            created_us=now - int(elapsed * 1_000_000),
        )
        return CallClaim(
            call, uuid4(), uuid4(), self.spec, "", 60, False, wall_s=wall, previous_source=SOURCE, trace=trace
        )

    def enqueue(self, queue: PreparationQueue, claim: CallClaim) -> None:
        queue.begin(claim)
        assert queue.enqueue(claim, PreparationSource(SOURCE, "accepted", self.spec), 3072) is not None

    def terminal(self, claim: CallClaim) -> dict:
        end = time.monotonic() + 5
        while time.monotonic() < end:
            for call, update in reversed(self.sink.preparations.copy()):
                if call == str(claim.call_id) and update["preparation"]["state"] in ("stopped", "finished"):
                    return update["preparation"]
            time.sleep(0.005)
        pytest.fail(f"no terminal preparation for {claim.call_id}: {self.sink.preparations}")

    def lease_free(self) -> bool:
        with (self.memory.dir / "lease-preparation-test").open() as lease:
            try:
                fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return False
            return True


@pytest.fixture
def preparation_host(tmp_path: Path, host: Host, server: Server) -> Iterator[PreparationHost]:
    cache = tmp_path / "cache"
    (cache / "blobs").mkdir(parents=True)
    text = f"holbuild-version={VERSION}\n"
    digest = sha256(text.encode()).hexdigest()
    (cache / "blobs" / digest).write_text(text)
    server.specs[digest] = text
    baked = tmp_path / "baked"
    driver = baked / f"v{VERSION}" / "bin" / "holbuild"
    driver.parent.mkdir(parents=True)
    driver.write_text(
        f"#!{sys.executable}\n"
        f"""import fcntl, os, signal, subprocess, sys, time
from pathlib import Path
root = Path({str(tmp_path)!r})
args = sys.argv[1:]
if "--prepare-edit" in args:
    # Hold the lease in a descendant too, as Poly/ML does during a save.
    with (root / "cooperate/lease-preparation-test").open("w") as lease:
        fcntl.flock(lease, fcntl.LOCK_EX)
        lease.write(str({3 * GIB}) + "\\n")
        lease.flush()
        subprocess.Popen(["sleep", "120"], pass_fds=(lease.fileno(),))
        slot = root / "cache/checkpoint-store/checked-index.lease/checked-test"
        for boundary in (9, 10, 11):
            pending = slot / f".retain-{{boundary}}/index"
            if boundary != 11:
                pending.parent.mkdir(parents=True)
            if boundary == 10:
                pending.write_text("uncommitted index")
            Path(f"retain-{{boundary}}").symlink_to(pending)
        Path("preparation-results").write_text(
            "retained {SAVED} 4096 9\\nretained {"b" * 64} 2048 10\\nretained {"d" * 64} 2048 11\\n"
            "retained {"c" * 64} 1024 1"
        )
        (root / "preparation-driver").write_text(str(os.getpid()))
        with (root / "preparation-starts").open("a") as starts:
            print(time.monotonic_ns(), file=starts, flush=True)
        signal.pause()
elif "exec-action" in args:
    claim_spec = args[args.index("exec-action") + 1]
    began = time.monotonic_ns()
    with (root / "cooperate/lease-preparation-test").open() as lease:
        try:
            fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            released = False
        else:
            released = True
    starting = root / "foreground-starting"
    starting.write_text(f"{{began}} {{released}}")
    starting.replace(root / "foreground-started")
    Path(args[args.index("--result") + 1]).write_text(
        f"holbuild-action-result-v1\\nspec={{claim_spec}}\\ninput-key={{'6' * 64}}\\nstatus=built\\n"
    )
"""
    )
    driver.chmod(0o755)
    releases = Releases(str(tmp_path / "releases"), "", server.url, None, baked_root=str(baked))
    with ExitStack() as cleanup:
        yield PreparationHost(tmp_path, host, releases, server, cleanup, digest)


def wait_for_host_report(telemetry: HostTelemetry, *, for_call: bool = False) -> HostReport:
    deadline = time.monotonic() + 2
    while time.monotonic() < deadline:
        report = telemetry.report(for_call=for_call)
        if report is not None:
            return report
        time.sleep(0.005)
    pytest.fail("the worker did not publish a host report")


def concurrently(*jobs: Callable[[], None]) -> None:
    barrier = threading.Barrier(len(jobs))

    def run(job: Callable[[], None]) -> None:
        barrier.wait(timeout=5)
        job()

    with ThreadPoolExecutor(len(jobs)) as workers:
        list(workers.map(run, jobs))
