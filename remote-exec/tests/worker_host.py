import fcntl
import os
import time
from collections.abc import Iterator
from contextlib import ExitStack
from dataclasses import dataclass
from pathlib import Path

import pytest

from remote_exec.worker import telemetry as telemetry_module
from remote_exec.worker.telemetry import HostMemory, HostTelemetry

GIB = 1024**3


@dataclass
class Host:
    dir: Path
    meminfo: Path
    held: ExitStack

    def available(self, available: int) -> None:
        updated = self.meminfo.with_suffix(".new")
        updated.write_text(f"MemTotal: {64 * GIB // 1024} kB\nMemAvailable: {available // 1024} kB\n")
        updated.replace(self.meminfo)

    def lease(self, charge: int, *, held: bool = True, age_s: float = 60) -> None:
        path = self.dir / f"lease-{len(os.listdir(self.dir))}"
        path.write_text(f"{charge}\n")
        os.utime(path, (time.time() - age_s,) * 2)
        if held:
            fd = os.open(path, os.O_RDONLY)
            self.held.callback(os.close, fd)
            fcntl.flock(fd, fcntl.LOCK_EX)

    def memory(self) -> HostMemory:
        return HostMemory.read(str(self.dir))


@pytest.fixture
def host(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Iterator[Host]:
    directory = tmp_path / "cooperate"
    directory.mkdir()
    (directory / "lock").touch()
    monkeypatch.setenv("HOLBUILD_TEST_MEMINFO", str(tmp_path / "meminfo"))
    with ExitStack() as held:
        state = Host(directory, tmp_path / "meminfo", held)
        state.available(40 * GIB)
        yield state


@pytest.fixture
def telemetry(host: Host, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Iterator[tuple[HostTelemetry, Path]]:
    (tmp_path / "boot_id").write_text("b0a7\n")
    stat = tmp_path / "stat"
    stat.write_text("cpu  0 0 0 0 0 0 0 0 0 0\n")
    monkeypatch.setattr(telemetry_module, "BOOT_ID", str(tmp_path / "boot_id"))
    monkeypatch.setattr(telemetry_module, "PROC_STAT", str(stat))
    monkeypatch.setattr(telemetry_module, "CPU_SAMPLE_SECONDS", 0)
    monkeypatch.setattr(telemetry_module, "free_bytes", lambda _path: 100 * GIB)
    yield HostTelemetry(str(host.dir), 3 * GIB), stat


def wait_for_file(path: Path) -> None:
    deadline = time.monotonic() + 10
    while not path.exists() and time.monotonic() < deadline:
        time.sleep(0.01)
    assert path.exists(), f"worker did not create {path}"


def state(pid: int) -> str:
    return Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0]


def exit_state(pid: int) -> str | None:
    deadline = time.monotonic() + 10
    while True:
        try:
            current = state(pid)
        except (FileNotFoundError, ProcessLookupError):
            return None
        if current == "Z" or time.monotonic() >= deadline:
            return current
        time.sleep(0.01)
