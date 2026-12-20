"""Interrupt real HOL preparation through the worker queue."""

import json
import os
import signal
import subprocess
import sys
import tempfile
from pathlib import Path
from queue import Queue
from time import monotonic, sleep
from uuid import uuid4

from remote_exec.call_work import CallClaim, ClaimTrace
from remote_exec.worker.client import Coordinator
from remote_exec.worker.preparation import PreparationQueue, PreparationSource
from remote_exec.worker.preparation_trace import now_us
from remote_exec.worker.releases import Releases
from remote_exec.worker.telemetry import HostTelemetry


class Receipts(Coordinator):
    def __init__(self, remote, host):
        super().__init__(remote, "test-worker", host=host)
        self.results = Queue()

    def report_preparation(self, call_id, token, update):
        receipt = json.loads(update)["preparation"]
        if receipt["state"] in ("stopped", "finished"):
            self.results.put((call_id, receipt))

    def stopped(self, call, reason):
        call_id, receipt = self.results.get(timeout=10)
        assert call_id == str(call.call_id) and receipt["reason"] == reason, receipt
        assert receipt["retained"] == [], receipt


def exercise(binary, remote, project, cache, checkout, offer):
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        tempfile.tempdir = directory
        os.environ["HOLBUILD_CACHE"] = str(cache)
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
        coordinator = Receipts(remote, HostTelemetry(str(cooperate), 512 * 1024**2))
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
                for path in work.glob("holbuild-prepare-*/preparation.log")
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
                    work.glob("holbuild-prepare-*/checkpoints/prepared-*.save"), None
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
                lambda: (cooperate / "lease-preparation").exists(), "preparation lease"
            )
            queue.begin(edit())
            coordinator.stopped(first, "newer_request")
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

            memory = start()
            at_save()
            result = subprocess.run(
                [
                    binary,
                    "--cooperate-dir",
                    str(cooperate),
                    "--child-charge",
                    "1024",
                    *command[1:],
                ],
                cwd=project,
                env={
                    **os.environ,
                    "HOLBUILD_REMOTE_PREPARATION_TRACE": "foreground-real-save",
                },
                capture_output=True,
                text=True,
                timeout=20,
            )
            assert result.returncode == 0, result.stderr
            prefix = "holbuild-preparation-v1 "
            rows = [
                json.loads(line.removeprefix(prefix))
                for line in result.stderr.splitlines()
                if line.startswith(prefix)
            ]
            events = {row["event"]: row["at_us"] for row in rows}
            waited = events["reservation-grant"] - events["reservation-request"]
            assert "reservation-wait" in events and 0 < waited < 100_000, (waited, rows)
            print(
                f"real save: foreground reservation request to grant {waited / 1000:.1f} ms"
            )
            coordinator.stopped(memory, "memory")
            assert index.read_bytes() == checked
        finally:
            queue.close()
            coordinator.close()


if __name__ == "__main__":
    binary, remote, project, cache, checkout, offer = sys.argv[1:]
    exercise(binary, remote, Path(project), Path(cache), checkout, json.loads(offer))
