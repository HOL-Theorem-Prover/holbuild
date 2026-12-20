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


def wait_for(
    process: subprocess.Popen[bytes], event: str, seen: Callable[[], bool], *, timeout: float = 30
) -> None:
    deadline = time.monotonic() + timeout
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


def check_reclaim(store: Path, sweeper: subprocess.Popen[bytes]) -> None:
    checked = store / "checked-index.lease"
    checked.mkdir()
    generation = checked / "checked-heap.generation"
    generation.write_text("generation")
    directory = store / "directory.lease"
    directory.mkdir()
    symlink = store / "symlink.lease"
    symlink.symlink_to(generation)
    orphan = checked / "checked-orphan.lease"
    orphan.touch()
    held = store / "held.lease"
    with held.open("w+b") as lock:
        fcntl.lockf(lock, fcntl.LOCK_SH)
        advance(sweeper)
        wait_for(sweeper, "orphan sweep", (store.parent / "orphan-sweep").exists)
        assert not orphan.exists() and held.is_file()
        assert directory.is_dir() and symlink.is_symlink() and checked.is_dir()
        assert generation.read_text() == "generation"
        local = store / "same-process.lease"
        with local.open("r+b") as probe:
            try:
                fcntl.lockf(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                pass
            else:
                raise AssertionError("the sweeper dropped its own shared lease")
    advance(sweeper)
    assert sweeper.wait(timeout=10) == 0
    assert not held.exists() and not local.exists()


def check_race(root: Path) -> None:
    family = root / "checkpoint-store/heap"
    family.mkdir(parents=True)
    (family / "blob").write_bytes(b"heap")
    lease = family.with_suffix(".lease")
    placed = root / "placed"
    with lease.open("w+b") as old:
        fcntl.lockf(old, fcntl.LOCK_EX)
        with worker(root, "waiter") as waiter, worker(root, "sweeper") as sweeper:
            wait_for(waiter, "waiter startup", (root / "waiter-ready").exists, timeout=120)
            wait_for(sweeper, "sweeper startup", (root / "sweeper-ready").exists, timeout=120)
            advance(waiter)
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
            check_reclaim(family.parent, sweeper)
            assert not family.exists() and not lease.exists()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="holbuild-checkpoint-lease-") as directory:
        check_race(Path(directory))
