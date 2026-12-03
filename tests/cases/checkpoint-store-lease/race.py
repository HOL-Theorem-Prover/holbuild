import fcntl
import os
import signal
import subprocess
import tempfile
import time
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from pathlib import Path


@contextmanager
def worker(root: Path, role: str) -> Iterator[subprocess.Popen[bytes]]:
    script = Path(__file__).with_suffix(".sml").resolve()
    with subprocess.Popen(
        ["poly", "--gcthreads=1", "--error-exit", "--script", str(script)],
        env=dict(os.environ, LEASE_RACE_ROOT=str(root), LEASE_RACE_ROLE=role),
        stdin=subprocess.PIPE,
    ) as process:
        try:
            yield process
        finally:
            if process.poll() is None:
                process.kill()


def advance(process: subprocess.Popen[bytes]) -> None:
    assert process.stdin is not None
    process.stdin.write(b"\n")
    process.stdin.flush()


def wait_for(process: subprocess.Popen[bytes], event: str, seen: Callable[[], bool]) -> None:
    deadline = time.monotonic() + 30
    while not seen():
        if process.poll() is not None or time.monotonic() >= deadline:
            raise AssertionError(f"worker exited or timed out waiting for {event}")
        time.sleep(0.01)


def has_open_inode(process: subprocess.Popen[bytes], fd: int) -> bool:
    expected = os.fstat(fd)
    for path in Path(f"/proc/{process.pid}/fd").glob("*"):
        try:
            actual = path.stat()
        except FileNotFoundError:
            continue
        if (actual.st_dev, actual.st_ino) == (expected.st_dev, expected.st_ino):
            return True
    return False


def check_race(root: Path) -> None:
    family = root / "checkpoint-store/heap"
    family.mkdir(parents=True)
    (family / "blob").write_bytes(b"heap")
    lease = family.with_suffix(".lease")
    placed = root / "placed"
    with lease.open("w+b") as old:
        fcntl.lockf(old, fcntl.LOCK_EX)
        with worker(root, "waiter") as waiter, worker(root, "sweeper") as sweeper:
            wait_for(waiter, "the old lease open", lambda: has_open_inode(waiter, old.fileno()))
            # Keep the waiter on the old descriptor while the sweeper replaces its name.
            waiter.send_signal(signal.SIGSTOP)
            assert os.WIFSTOPPED(os.waitpid(waiter.pid, os.WUNTRACED)[1])
            old.close()

            advance(sweeper)
            wait_for(sweeper, "unlink", (root / "unlinked").exists)
            with lease.open("x+b") as new:
                fcntl.lockf(new, fcntl.LOCK_EX)
                waiter.send_signal(signal.SIGCONT)
                wait_for(waiter, "the new lease open or an early placement",
                         lambda: placed.exists() or has_open_inode(waiter, new.fileno()))
                assert not placed.exists(), "waiter entered under the unlinked lease inode"
                advance(sweeper)
                wait_for(sweeper, "exclusive lease checks", (root / "exclusive-checked").exists)
            wait_for(waiter, "placement under the replacement lease", placed.exists)
            assert placed.read_bytes() == b"heap"
            advance(sweeper)
            wait_for(sweeper, "shared lease checks", (root / "shared-checked").exists)
            advance(waiter)
            assert waiter.wait(timeout=10) == 0
            advance(sweeper)
            assert sweeper.wait(timeout=10) == 0
            assert not family.exists() and not lease.exists()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="holbuild-checkpoint-lease-") as directory:
        check_race(Path(directory))
