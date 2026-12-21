"""Interrupt real HOL preparation through the worker queue."""

import fcntl
import json
import os
import signal
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from queue import Queue
from threading import Lock
from time import monotonic, sleep
from uuid import uuid4

from pydantic import TypeAdapter

from remote_exec.call_work import CallClaim, ClaimTrace, PreparationReceipt, PreparationUpdate
from remote_exec.worker.client import Coordinator
from remote_exec.worker.preparation import PreparationQueue, PreparationSource
from remote_exec.worker.preparation_trace import now_us
from remote_exec.worker.releases import Releases
from remote_exec.worker.telemetry import check_preparation_env


@dataclass(frozen=True)
class _TerminalReport:
    call_id: str
    token: str
    body: str
    receipt: PreparationReceipt


class Receipts(Coordinator):
    def __init__(self, remote: str) -> None:
        super().__init__(remote, "test-worker")
        self._results: Queue[_TerminalReport] = Queue()
        self._preparation_update = TypeAdapter(PreparationUpdate)
        self._terminal_attempts: set[tuple[str, str]] = set()
        self._receipt_lock = Lock()

    def report_preparation(
        self, call_id: str, token: str, update: str, *, remaining: float | None = None
    ) -> bool:
        receipt = self._preparation_update.validate_json(update).preparation
        attempt = (call_id, token)
        with self._receipt_lock:
            if attempt in self._terminal_attempts:
                return False
            if receipt.state in ("stopped", "finished"):
                self._terminal_attempts.add(attempt)
                self._results.put(_TerminalReport(call_id, token, update, receipt))
        return True

    def stopped(self, call: CallClaim, reason: str) -> _TerminalReport:
        report = self._results.get(timeout=10)
        assert (report.call_id, report.token) == (str(call.call_id), str(call.attempt_token)), report
        assert report.receipt.state == "stopped" and report.receipt.reason == reason, report
        assert report.receipt.retained == [], report
        return report


def exercise(binary, remote, project, cache, checkout, offer):
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        tempfile.tempdir = directory
        os.environ["HOLBUILD_CACHE"] = str(cache)
        abundant_memory = work / "abundant-meminfo"
        abundant_memory.write_text("MemTotal: 67108864 kB\nMemAvailable: 67108864 kB\n")
        os.environ["HOLBUILD_TEST_MEMINFO"] = str(abundant_memory)
        os.environ["HOLBUILD_TEST_CGROUP"] = ""
        cooperate = work / "memory"
        cooperate.mkdir()
        (cooperate / "budget").write_text(str(1024 * 1024**2))
        pid_file = work / "driver-pid"
        version = next(
            line.split("=", 1)[1]
            for line in (cache / "blobs" / offer["spec"]).read_text().splitlines()
            if line.startswith("holbuild-version=")
        )
        driver = work / "baked" / f"v{version}" / "bin" / "holbuild"
        driver.parent.mkdir(parents=True)
        driver.write_text(
            f"#!{sys.executable}\n"
            "import os, sys\nfrom pathlib import Path\n"
            f"Path({str(pid_file)!r}).write_text(str(os.getpid()))\n"
            f"os.execv({binary!r}, [{binary!r}, *sys.argv[1:]])\n"
        )
        driver.chmod(0o755)
        coordinator = Receipts(remote)
        releases = Releases(
            str(work / "releases"), "", remote, None, baked_root=str(work / "baked")
        )
        queue = PreparationQueue(
            cache,
            coordinator,
            worker="real-preparation",
            cooperate_dir=str(cooperate),
            max_heap=512,
        )
        (index,) = (cache / "checkpoint-store").glob("checked-index.lease/*/current")
        checked = index.read_bytes()

        def edit():
            call = uuid4()
            now = now_us()
            return CallClaim(
                call,
                uuid4(),
                uuid4(),
                offer["spec"],
                "",
                60,
                False,
                checkout=checkout,
                previous_source=offer["file"],
                trace=ClaimTrace(
                    request=str(call),
                    ready_us=now,
                    leased_us=now,
                    file="theory",
                    recheck=True,
                    created_us=now,
                ),
            )

        def wait_for(find, label):
            deadline = monotonic() + 20
            while monotonic() < deadline:
                if found := find():
                    return found
                sleep(0.001)
            logs = [
                path.read_text()
                for path in (cache / "checkpoint-store").glob("holbuild-prepare-*/preparation.log")
            ]
            raise AssertionError((label, logs))

        def start():
            call = edit()
            pid_file.unlink(missing_ok=True)
            queue.begin(call)
            assert (
                queue.enqueue(
                    call, PreparationSource.parse(json.dumps(offer).encode()), 512
                )
                is not None
            )

            def claim_idle_loop():
                queue.start(releases)
                return pid_file.exists() and bool(pid_file.read_text())

            wait_for(claim_idle_loop, "preparation driver")
            return call

        def at_save():
            saving = wait_for(
                lambda: next(
                    (cache / "checkpoint-store").glob("holbuild-prepare-*/checkpoints/prepared-*.save"), None
                ),
                "save",
            )
            pid = int(pid_file.read_text())
            os.killpg(pid, signal.SIGSTOP)
            assert not saving.with_suffix(".save.ok").exists(), saving
            return saving

        probe = work / "probe.sml"
        probe.write_text('val _ = TextIO.print "foreground HOL started\\n";\n')
        command = [binary, "run", str(probe)]
        try:
            first = start()
            wait_for(
                lambda: next(cooperate.glob("lease-preparation-*"), None),
                "preparation lease",
            )
            queue.begin(edit())
            report = coordinator.stopped(first, "newer_request")
            assert not coordinator.report_preparation(report.call_id, report.token, report.body)
            assert index.read_bytes() == checked

            foreground = start()
            at_save()
            claimed_at = monotonic()
            queue.stop_for_claim(None)
            with subprocess.Popen(
                command, cwd=project, stdout=subprocess.PIPE, stderr=subprocess.PIPE
            ) as action:
                started = monotonic() - claimed_at
                out, err = action.communicate(timeout=20)
            assert action.returncode == 0 and b"foreground HOL started" in out, (
                out,
                err,
            )
            assert started < 0.1, started
            print(
                f"real save: claim to foreground process start {started * 1000:.1f} ms"
            )
            coordinator.stopped(foreground, "foreground")
            assert index.read_bytes() == checked

            def check_reservation(result):
                assert result.returncode == 0, result.stderr
                prefix = "holbuild-preparation-v1 "
                rows = [
                    json.loads(line.removeprefix(prefix))
                    for line in result.stderr.splitlines()
                    if line.startswith(prefix)
                ]
                events = {row["event"]: row["at_us"] for row in rows}
                waited = events["reservation-grant"] - events["reservation-request"]
                assert "reservation-wait" in events and 0 < waited < 100_000, (
                    waited,
                    rows,
                )
                return waited / 1000

            def memory_command(directory):
                return [
                    binary,
                    "--cooperate-dir",
                    str(directory),
                    "--child-charge",
                    "1024",
                    *command[1:],
                ]

            memory = start()
            at_save()
            env = {
                **os.environ,
                "HOLBUILD_REMOTE_PREPARATION_TRACE": "foreground-real-save",
            }
            result = subprocess.run(
                memory_command(cooperate),
                cwd=project,
                env=env,
                capture_output=True,
                text=True,
                timeout=20,
            )
            print(
                f"real save: foreground reservation request to grant {check_reservation(result):.1f} ms"
            )
            coordinator.stopped(memory, "memory")
            assert index.read_bytes() == checked

            # A repeat-check slot has already passed its Python start check.
            # The HOL reservation now sees pressure in its own budget.
            queue.close()
            cooperate = work / "ordinary-memory"
            cooperate.mkdir()
            (cooperate / "budget").write_text(str(1024 * 1024**2))
            queue = PreparationQueue(
                cache,
                coordinator,
                worker="real-preparation",
                cooperate_dir=str(cooperate),
                max_heap=512,
            )
            check_dir = work / "cooperate-check"
            check_dir.mkdir()
            (check_dir / "budget").write_text(str(3 * 1024**3))
            check_preparation_env(env)
            meminfo = work / "meminfo"
            env["HOLBUILD_TEST_MEMINFO"] = str(meminfo)
            meminfo.write_text("MemTotal: 67108864 kB\nMemAvailable: 16777216 kB\n")
            other = check_dir / "lease-other-check"
            other.write_text(str(512 * 1024**2))
            memory = start()
            at_save()
            with other.open() as lease:
                fcntl.flock(lease, fcntl.LOCK_EX)
                with subprocess.Popen(
                    memory_command(check_dir),
                    cwd=project,
                    env=env,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                ) as action:
                    coordinator.stopped(memory, "memory")
                    reopened = work / "meminfo-after-yield"
                    reopened.write_text(
                        "MemTotal: 67108864 kB\nMemAvailable: 20971520 kB\n"
                    )
                    reopened.replace(meminfo)
                    out, err = action.communicate(timeout=20)
            result = subprocess.CompletedProcess(
                action.args, action.returncode, out, err
            )
            print(
                f"real save: repeat-check reservation request to grant {check_reservation(result):.1f} ms"
            )
            assert index.read_bytes() == checked
        finally:
            queue.close()
            coordinator.close()


if __name__ == "__main__":
    binary, remote, project, cache, checkout, offer = sys.argv[1:]
    exercise(binary, remote, Path(project), Path(cache), checkout, json.loads(offer))
