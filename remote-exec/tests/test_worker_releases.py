import subprocess
import sys
import threading
import time
from pathlib import Path
from types import SimpleNamespace

import pytest

from remote_exec.worker import releases
from remote_exec.worker.lifecycle import Drain, DrainStopped
from remote_exec.worker.releases import CacheUnavailable, Releases, Unreleased

SPEC = "5" * 64
REMOTE_EXEC_DIR = Path(__file__).resolve().parents[1]


def test_worker_imports_without_site_packages() -> None:
    subprocess.run(
        [
            sys.executable, "-I", "-S", "-c",
            '''
import importlib
import pkgutil
import sys

sys.path.insert(0, sys.argv[1])
from remote_exec import worker
from remote_exec.worker import Releases
from remote_exec.worker.releases import Releases as ReleaseLoader

assert Releases is ReleaseLoader
for module in pkgutil.walk_packages(worker.__path__, worker.__name__ + "."):
    importlib.import_module(module.name)
''',
            str(REMOTE_EXEC_DIR),
        ],
        check=True,
    )


def test_worker_module_entry_point() -> None:
    help_output = subprocess.check_output(
        [sys.executable, "-E", "-S", "-m", "remote_exec.worker", "--help"], cwd=REMOTE_EXEC_DIR, text=True,
    )
    assert "--holbuild-releases-dir" in help_output


def test_old_release_is_rejected_before_install(tmp_path: Path) -> None:
    root = tmp_path / "releases"
    loader = Releases(str(root), "unused", "", None)
    with pytest.raises(Unreleased, match=r"minimum release 0\.15\.41"):
        loader.holbuild("0.15.40")
    assert not root.exists()


def refused(command: list[str]) -> subprocess.CompletedProcess[bytes]:
    return subprocess.CompletedProcess(command, 7, b"\n000", b"curl: (7) Failed to connect to 172.17.0.1 port 9092")


def test_one_node_spec_fetch_rides_out_a_cache_restart(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    loader = Releases(str(tmp_path), "unused", "http://172.17.0.1:9092", None)
    waits: list[float] = []
    asked: list[list[str]] = []

    def wait(delay: float) -> bool:
        waits.append(delay)
        return False

    monkeypatch.setattr(releases, "ONE_NODE_RETRY_DELAYS", (0.01, 0.01, 0.01))
    monkeypatch.setattr(releases, "time", SimpleNamespace(monotonic=lambda: sum(waits)))
    monkeypatch.setattr(loader.drain.stop, "wait", wait)

    def fetch(command: list[str], **kwargs: object) -> subprocess.CompletedProcess[bytes]:
        asked.append(command)
        if len(asked) <= 2:
            return refused(command)
        return subprocess.CompletedProcess(command, 0, b"holbuild-version=1.2.3\n\n200", b"")

    monkeypatch.setattr(subprocess, "run", fetch)
    assert loader.read_spec(SPEC).version == "1.2.3"
    assert waits == [0.01, 0.01]
    assert [command[-1] for command in asked] == [f"http://172.17.0.1:9092/cas/{SPEC}"] * 3
    assert all("--retry" not in command for command in asked)
    # A stalled attempt ends well inside the window, so it is asked again.
    assert all(command[command.index("--speed-time") + 1] == "30" for command in asked)


@pytest.mark.parametrize(("nodes", "asks"), [("http://one.test", 4), ("http://one.test,http://two.test", 2)])
def test_spec_fetch_retries_only_a_cache_of_one_node_and_only_within_its_window(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, nodes: str, asks: int
) -> None:
    # The last wait would end past the window, which is the waits' sum counted from the first request.
    monkeypatch.setattr(releases, "ONE_NODE_RETRY_DELAYS", (0.01, 0.01, 0.01, 10.0))
    asked: list[str] = []

    def fetch(command: list[str], **kwargs: object) -> subprocess.CompletedProcess[bytes]:
        asked.append(command[-1])
        return subprocess.CompletedProcess(command, 22, b"\n503", b"HTTP 503")

    monkeypatch.setattr(subprocess, "run", fetch)
    with pytest.raises(CacheUnavailable, match="HTTP 503"):
        Releases(str(tmp_path), "unused", nodes, None).read_spec(SPEC)
    assert len(asked) == asks


def test_one_node_spec_fetch_stops_waiting_on_drain(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(releases, "ONE_NODE_RETRY_DELAYS", (60.0, 60.0))
    drain = Drain()
    asked: list[list[str]] = []

    def fetch(command: list[str], **kwargs: object) -> subprocess.CompletedProcess[bytes]:
        asked.append(command)
        # The drain comes while the worker waits to ask again.
        threading.Timer(0.2, drain.stop.set).start()
        return refused(command)

    monkeypatch.setattr(subprocess, "run", fetch)
    started = time.monotonic()
    with pytest.raises(DrainStopped):
        Releases(str(tmp_path), "unused", "http://one.test", None, drain=drain).read_spec(SPEC)
    assert time.monotonic() - started < 5
    assert len(asked) == 1
