#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp" "$?"' EXIT
export HOLBUILD_CACHE="$tmp/cache"

python3 - "$HOLBUILD_BIN" "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" "$HOLBUILD_CACHE" "$SCRIPT_DIR" <<'PYTHON'
from collections.abc import Callable
import errno
import fcntl
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import time

exe, direct_exe, cache_path, script_dir = sys.argv[1:]
lock_helpers = str(Path(script_dir, "../../lib/exec_action.sh").resolve())
keys = ["1" * 64, "2" * 64]
cache = Path(cache_path)
locks = cache / "action-locks"
command = [exe, "gc", "--cache-only", "--cache-limit-gb", "0", "--cache-min-free-gb", "0"]

for conflicting in ("--clean-only", "--toolchains-only"):
    result = subprocess.run([*command, conflicting], capture_output=True)
    assert result.returncode != 0
assert subprocess.run([exe, "gc", "--cache-only", "--cache-limit-gb", "-1"],
                      capture_output=True).returncode != 0

for options, detail in (
        (("--cache-limit-gb", "1"), "--cache-limit-gb and --cache-min-free-gb require --cache-only"),
        (("--cache-only", "--cache-min-free-gb", "1"), "--cache-min-free-gb requires --cache-limit-gb"),
        (("--cache-only", "--cache-limit-gb", "1", "--days", "30"), "--retention-days does not apply with --cache-limit-gb"),
        (("--cache-only", "--days", "--cache-limit-gb", "1", "30"), "--cache-limit-gb")):
    result = subprocess.run([exe, "gc", *options], capture_output=True, text=True, timeout=10)
    assert result.returncode != 0 and detail in result.stderr, result
assert not cache.exists()

stamp_text = "existing worker stamp\n"

def worker_stamp(root: Path) -> Path:
    stamp = root / "locks" / "worker-cache-cap-v3.state"
    stamp.parent.mkdir(parents=True, exist_ok=True)
    stamp.write_text(stamp_text)
    return stamp

floor_cache = cache.parent / "floor-cache"
floor_stamp = worker_stamp(floor_cache)
disk = os.statvfs(floor_cache.parent)
floor_gb = disk.f_blocks * disk.f_frsize // (1 << 30) + 1
result = subprocess.run([exe, "--cache-dir", str(floor_cache), "gc", "--cache-only",
                         "--cache-limit-gb", "1", "--cache-min-free-gb", str(floor_gb)],
                        capture_output=True, text=True, timeout=10)
assert result.returncode != 0 and "GB free-space floor" in result.stderr, result
assert floor_stamp.read_text() == stamp_text

bad_root = cache.parent / "unmeasurable-cache"
bad_root.mkdir()
(bad_root / "checkpoint-store").symlink_to("checkpoint-store")
result = subprocess.run([*command, "--cache-dir", str(bad_root)], capture_output=True, text=True, timeout=10)
assert result.returncode != 0 and "checkpoint-store" in result.stderr, result

blocked = cache.parent / "blocked-cache"
blocked.mkdir()
(blocked / "locks").touch()
result = subprocess.run([*command, "--cache-dir", str(blocked)], capture_output=True, timeout=10)
assert result.returncode != 0, result

module_cache = cache.parent / "module-cache"
module_root = module_cache / "theory-modules"
module_root.mkdir(parents=True)
overlong = module_root / ("a" * os.pathconf(module_root, "PC_NAME_MAX"))
overlong.mkdir()
(overlong / "Parent-module.pmo").write_text("module with an overlong retirement name")
os.utime(overlong, (1, 1))
healthy = module_root / "healthy"
healthy.mkdir()
with (healthy / "Middle-module.pmo").open("wb") as module:
    module.truncate(2 << 30)
result = subprocess.run([exe, "--cache-dir", str(module_cache), "gc", "--cache-only",
                         "--cache-limit-gb", "1", "--cache-min-free-gb", "0"],
                        capture_output=True, text=True, timeout=10)
assert result.returncode != 0 and "File name too long" in result.stderr, result

cap = [exe, "gc", "--cache-only", "--cache-limit-gb", "1"]

def sparse_artifact(path: Path, size: int, mtime: int = 1) -> None:
    path.parent.mkdir(exist_ok=True, parents=True)
    with path.open("wb") as file:
        file.truncate(size)
    os.utime(path, (mtime, mtime))

def oversized_action(root):
    action = root / "actions" / "younger"
    sparse_artifact(action / "data", 2 << 30)
    os.utime(action, (600, 600))
    return action

within_cache = cache.parent / "within-cap"
within = within_cache / "actions" / ("a" * 64)
within.mkdir(parents=True)
with (within / "data").open("wb") as data:
    data.truncate(1 << 27)
(within / "manifest").write_text("holbuild-cache-action-v2\n")
os.utime(within / "manifest", (1, 1))
within_generation = within_cache / "action-locks" / "manifests.generation"
within_generation.parent.mkdir()
within_generation.write_text("before\n")
within_orphan = within_cache / "checkpoint-store" / "orphan.lease"
sparse_artifact(within_orphan, 0)
result = subprocess.run([*cap, "--cache-dir", str(within_cache)], capture_output=True, timeout=10)
assert result.returncode == 0 and within.is_dir() and within_generation.read_bytes() == b"before\n", result
assert not within_orphan.exists(), "the under-cap scan kept an orphan lease"

def wait_until(process: subprocess.Popen[bytes], condition: Callable[[], bool], detail: str) -> None:
    deadline = time.monotonic() + 20
    while not condition():
        assert process.poll() is None and time.monotonic() < deadline, (detail, process.returncode)
        time.sleep(0.02)

def wait_for_conflict(process: subprocess.Popen[bytes], trace: Path) -> None:
    subprocess.run(["bash", "-c", 'source "$1"; wait_for_exec_action_lock_conflict "$2" "$3" F_WRLCK',
                    "bash", lock_helpers, str(trace), str(process.pid)], check=True, timeout=10)

def kill_sweep(process: subprocess.Popen[bytes]) -> None:
    if process.poll() is None:
        os.killpg(process.pid, signal.SIGKILL)
        process.wait()

def checkpoint_family(root: Path, name: str, size: int = 1) -> Path:
    family = root / "checkpoints" / (name + ".deps")
    sparse_artifact(family / "base.save", size, 1 if name == "old" else 2)
    return family

oversized = checkpoint_family(within_cache, "old", 2 << 30)
result = subprocess.run([*cap, "--cache-dir", str(within_cache)], capture_output=True, timeout=10)
assert result.returncode == 0 and not oversized.exists() and within.is_dir(), result
assert within_generation.read_bytes() == b"before\n"

def capped_sweep(root: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run([*cap, "--cache-dir", str(root)], capture_output=True, text=True, timeout=20)

# The checkpoint root bounds discovery even beneath a marker-named ancestor.
ancestor = cache.parent / "ancestor.deps"
bounded_cache = ancestor / "cache"
owned = bounded_cache / "checkpoints" / "old.save"
sparse_artifact(owned, 2 << 30)
sentinel = ancestor / "leave-in-place"
sentinel.write_text("outside the cache")
result = capped_sweep(bounded_cache)
assert result.returncode == 0 and not owned.exists(), result
assert sentinel.read_text() == "outside the cache"

# A marker or loose artifact whose stem is empty, "." or ".." names no family.
outside = "outside the checkpoint root"
for marker in (".deps", "..deps", "...deps", "..meta", "...meta"):
    stemless_cache = cache.parent / ("stemless" + marker)
    checkpoints = stemless_cache / "checkpoints"
    if marker.endswith(".deps"):
        old = checkpoints / marker / "old.save"
    else:
        old = checkpoints / "old.save"
        sparse_artifact(checkpoints / marker, 1)
    sparse_artifact(old, 2 << 30)
    young = checkpoints / "young.save"
    sparse_artifact(young, 1, 2)
    siblings = [stemless_cache / "checkpoints.save", stemless_cache / "checkpoints.deps" / "kept"]
    for sibling in siblings:
        sibling.parent.mkdir(parents=True, exist_ok=True)
        sibling.write_text(outside)
    result = capped_sweep(stemless_cache)
    assert result.returncode == 0 and not old.exists() and young.is_file(), (marker, result)
    assert all(sibling.read_text() == outside for sibling in siblings), marker
    assert marker.endswith(".deps") or (checkpoints / marker).is_file(), marker

# A linked toolchain trash belongs to another cache.
linked_trash_cache = cache.parent / "linked-trash"
foreign_trash = cache.parent / "foreign-trash"
(foreign_trash / "retired").mkdir(parents=True)
(foreign_trash / "retired" / "payload").write_text(outside)
(linked_trash_cache / "hol-toolchains").mkdir(parents=True)
(linked_trash_cache / "hol-toolchains" / ".trash").symlink_to(foreign_trash, target_is_directory=True)
oversized_action(linked_trash_cache)
result = capped_sweep(linked_trash_cache)
assert result.returncode == 0 and (foreign_trash / "retired" / "payload").read_text() == outside, result

# Each retired toolchain is its own family: the sweep stops once one is enough.
two_trash_cache = cache.parent / "two-trash"
retired = [two_trash_cache / "hol-toolchains" / ".trash" / name for name in ("first", "second")]
for entry in retired:
    sparse_artifact(entry / "payload", 3 << 28)
result = capped_sweep(two_trash_cache)
assert result.returncode == 0 and sum(entry.exists() for entry in retired) == 1, result

# An explicit sweep needs no age to take an unleased toolchain.
future_cache = cache.parent / "future-toolchain"
future_toolchain = future_cache / "hol-toolchains" / ("b" * 64)
sparse_artifact(future_toolchain / "payload", 2 << 30)
last_used = future_toolchain / "last-used"
last_used.write_text("")
os.utime(last_used, (time.time() + 3 * 86400,) * 2)
result = capped_sweep(future_cache)
assert result.returncode == 0 and not future_toolchain.exists(), result

replacement_cache = cache.parent / "interrupted-replacement"
original = replacement_cache / "checkpoints" / "old.save"
replacement = original.with_suffix(".save.new")
younger = original.with_name("young.save")
sparse_artifact(original, 1)
sparse_artifact(replacement, 1 << 30)
sparse_artifact(younger, 1 << 27, 2)
result = capped_sweep(replacement_cache)
assert result.returncode == 0 and not original.exists() and not replacement.exists(), result
assert younger.is_file()

checked_cache = cache.parent / "checked-fence"
checked = checked_cache / "checkpoint-store" / "checked-index.lease" / "checked-old"
checked.mkdir(parents=True)
generation_token = "012345678901234567890123"
(checked / "current").write_text(f"holbuild-checked-theory-v1\nrun={generation_token}\n")
os.utime(checked, (1, 1))
action = checked_cache / "actions" / "younger"
sparse_artifact(action / "data", 1 << 30)
os.utime(action, (2, 2))
result = capped_sweep(checked_cache)
assert result.returncode == 0 and not checked.exists() and not action.exists(), result
assert checked.with_suffix(".generation").read_text() == generation_token

alias_cache = cache.parent / "linked-private-root"
other_cache = cache.parent / "other-action"
other_checkpoint = other_cache / "checkpoints" / "other.save"
sparse_artifact(other_checkpoint, 2 << 30)
local_action = oversized_action(alias_cache)
(alias_cache / "checkpoints").symlink_to(other_checkpoint.parent, target_is_directory=True)
other_checked = other_cache / "checkpoint-store" / "checked-index.lease" / "checked-other"
sparse_artifact(other_checked / "payload", 2 << 30)
local_store = alias_cache / "checkpoint-store"
local_store.mkdir()
(local_store / "checked-index.lease").symlink_to(other_checked.parent, target_is_directory=True)
other_orphan = other_checked.parent / "orphan.lease"
other_orphan.touch()
with (other_cache / "action.lock").open("a") as lock:
    fcntl.lockf(lock, fcntl.LOCK_EX)
    result = capped_sweep(alias_cache)
assert result.returncode == 0 and not local_action.exists(), result
assert other_checkpoint.is_file() and (other_checked / "payload").is_file()
assert other_orphan.is_file(), "the scan reclaimed an orphan through a symlinked checked index"

if sys.platform == "linux":
    action_cache = cache.parent / "active-action-cache"
    checkpoint = checkpoint_family(action_cache, "old", 2 << 30)
    lock_path = action_cache / "action.lock"
    trace = action_cache / "action-lock.trace"
    with lock_path.open("a") as action_lockfile:
        fcntl.lockf(action_lockfile, fcntl.LOCK_EX)
        traced_cap = ["strace", "-f", "-qq", "-e", "trace=fcntl", "-P", str(lock_path), "-o", str(trace),
                      *cap, "--cache-dir", str(action_cache)]
        sweep = subprocess.Popen(traced_cap, start_new_session=True)
        try:
            wait_for_conflict(sweep, trace)
            assert (checkpoint / "base.save").is_file()
            fcntl.lockf(action_lockfile, fcntl.LOCK_UN)
            assert sweep.wait(timeout=20) == 0 and not checkpoint.exists()
        finally:
            kill_sweep(sweep)

    preload = cache.parent / "statvfs.so"
    subprocess.run(["cc", "-shared", "-fPIC", "-o", str(preload), str(Path(script_dir) / "statvfs.c"), "-ldl"],
                   check=True)
    floor = cache.parent / "controlled-floor"
    old = checkpoint_family(floor, "old")
    younger = checkpoint_family(floor, "young")
    stamp = worker_stamp(floor)
    env = os.environ | {"LD_PRELOAD": str(preload), "HOLBUILD_TEST_STATVFS_ROOT": str(floor),
                        "HOLBUILD_TEST_STATVFS_OLD": str(old)}
    result = subprocess.run([*cap, "--cache-dir", str(floor), "--cache-min-free-gb", "1"],
                            capture_output=True, text=True, env=env, timeout=10)
    assert result.returncode == 0 and not old.exists() and younger.is_dir(), result
    assert stamp.read_text() == stamp_text

    fault_cache = cache.parent / "eviction-lock-error"
    younger = oversized_action(fault_cache)
    retained = younger.with_name("retained")
    retained.mkdir()
    (retained / "data").touch()
    os.utime(retained, (1, 1))
    lock_path = fault_cache / "action-locks" / "re" / "retained.lock"
    lock_path.parent.mkdir(parents=True)
    lock_path.touch()
    trace = fault_cache / "eviction-lock.trace"
    fault = ["strace", "-f", "-qq", "-e", "trace=fcntl", "-e", "inject=fcntl:error=ENOLCK:when=3",
             "-P", str(lock_path), "-o", str(trace)]
    result = subprocess.run([*fault, *cap, "--cache-dir", str(fault_cache)],
                            capture_output=True, text=True, timeout=10)
    lock_calls = trace.read_text().splitlines()
    assert any("F_SETLK" in call and "ENOLCK" in call for call in lock_calls), lock_calls
    assert result.returncode != 0 and str(lock_path) in result.stderr, result
    assert retained.is_dir() and younger.is_dir()

    # A lease whose name cannot be inspected is an eviction error, not a replaced lock.
    stat_preload = cache.parent / "stat.so"
    subprocess.run(["cc", "-shared", "-fPIC", "-o", str(stat_preload), str(Path(script_dir) / "stat.c"), "-ldl"],
                   check=True)
    stat_env = os.environ | {"LD_PRELOAD": str(stat_preload), "HOLBUILD_TEST_STAT_EIO": str(lock_path)}
    try:
        result = subprocess.run([*cap, "--cache-dir", str(fault_cache)],
                                capture_output=True, text=True, env=stat_env, timeout=20)
    except subprocess.TimeoutExpired as expired:
        raise AssertionError("sweep kept retrying an uninspectable lease") from expired
    assert result.returncode != 0 and "could not inspect lock: " + str(lock_path) in result.stderr, result
    assert retained.is_dir() and younger.is_dir()

    # The floor is probed even while the cap is unmet, so its failure is the one reported.
    probe_cache = cache.parent / "floor-probe-error"
    held = oversized_action(probe_cache)
    held_lock = probe_cache / "action-locks" / "yo" / "younger.lock"
    held_lock.parent.mkdir(parents=True)
    with held_lock.open("a") as lock:
        fcntl.lockf(lock, fcntl.LOCK_EX)
        result = subprocess.run(["strace", "-f", "-qq", "-e", "trace=statfs", "-e", "inject=statfs:error=EIO",
                                 "-P", str(probe_cache), "-o", "/dev/null", *cap, "--cache-min-free-gb", "1",
                                 "--cache-dir", str(probe_cache)], capture_output=True, text=True, timeout=20)
    assert result.returncode != 0 and "could not determine free space" in result.stderr, result
    assert held.is_dir()

    # Only a SHA-256 token names a blob, so a manifest cannot point a sweep outside blobs/.
    token_cache = cache.parent / "blob-token"
    token_sentinel = token_cache / "sentinel" / "keep"
    token_sentinel.parent.mkdir(parents=True)
    token_sentinel.write_text(outside)
    os.utime(token_sentinel.parent, (1, 1))
    (token_cache / "blobs").mkdir()
    token_entry = token_cache / "actions" / ("c" * 64)
    sparse_artifact(token_entry / "data", 2 << 30)
    (token_entry / "manifest").write_text("holbuild-cache-action-v2\nblob sig ../sentinel\n")
    os.utime(token_entry / "manifest", (1, 1))
    result = capped_sweep(token_cache)
    assert result.returncode == 0 and not token_entry.exists() and token_sentinel.read_text() == outside, result

    # An explicit sweep fails on a blob whose age it cannot read.
    unreadable_blob = cache.parent / "blob-stat" / "blobs" / ("d" * 64)
    sparse_artifact(unreadable_blob, 2 << 30)
    result = subprocess.run([*cap, "--cache-dir", str(unreadable_blob.parent.parent)], capture_output=True, text=True,
                            env=os.environ | {"LD_PRELOAD": str(stat_preload), "HOLBUILD_TEST_STAT_EIO": str(unreadable_blob)},
                            timeout=20)
    assert result.returncode != 0 and "could not stat cache blob " + str(unreadable_blob) in result.stderr, result

    # It credits a removed path only once it sees the path missing.
    gone_entry = cache.parent / "gone-eio" / "actions" / ("e" * 64)
    sparse_artifact(gone_entry / "data", 2 << 30)
    os.utime(gone_entry, (1, 1))
    result = subprocess.run([*cap, "--cache-dir", str(gone_entry.parent.parent)], capture_output=True, text=True,
                            env=os.environ | {"LD_PRELOAD": str(stat_preload), "HOLBUILD_TEST_GONE_EIO": str(gone_entry)},
                            timeout=20)
    assert result.returncode != 0 and "could not inspect removed path: " + str(gone_entry) in result.stderr, result

    def probe_failure(root: Path, prefix: Path) -> subprocess.CompletedProcess[str]:
        return subprocess.run([*cap, "--cache-dir", str(root)], capture_output=True, text=True, timeout=20,
                              env=os.environ | {"LD_PRELOAD": str(stat_preload), "HOLBUILD_TEST_PROBE_EIO": str(prefix)})

    # A checked family whose live generation cannot be inspected keeps its fence and fails the sweep.
    unreadable_checked = cache.parent / "checked-eio" / "checkpoint-store" / "checked-index.lease" / "checked-old"
    unreadable_checked.mkdir(parents=True)
    (unreadable_checked / "current").write_text(f"holbuild-checked-theory-v1\nrun={generation_token}\n")
    os.utime(unreadable_checked, (1, 1))
    oversized_action(cache.parent / "checked-eio")
    result = probe_failure(cache.parent / "checked-eio", unreadable_checked / "current")
    assert result.returncode != 0 and "could not inspect " + str(unreadable_checked / "current") in result.stderr, result
    assert unreadable_checked.is_dir()

    # A retired toolchain whose trash path cannot be inspected is an error, not a busy entry.
    trash_cache = cache.parent / "trash-eio"
    trash_key = "f" * 64
    trash_toolchain = trash_cache / "hol-toolchains" / trash_key
    sparse_artifact(trash_toolchain / "payload", 1)
    os.utime(trash_toolchain, (1, 1))
    oversized_action(trash_cache)
    trash_prefix = trash_cache / "hol-toolchains" / ".trash" / (trash_key + ".")
    result = probe_failure(trash_cache, trash_prefix)
    assert result.returncode != 0 and "could not inspect " + str(trash_prefix) in result.stderr, result
    assert trash_toolchain.is_dir()

    # An explicit sweep measures again even when it evicted nothing.
    grown_cache = cache.parent / "grown-during-sweep"
    grown = grown_cache / "actions" / "grown"
    grown.mkdir(parents=True)
    result = subprocess.run([*cap, "--cache-dir", str(grown_cache), "--cache-min-free-gb", "1"],
                            capture_output=True, text=True, timeout=20,
                            env=os.environ | {"LD_PRELOAD": str(preload), "HOLBUILD_TEST_STATVFS_ROOT": str(grown_cache),
                                              "HOLBUILD_TEST_STATVFS_GROW": str(grown / "data")})
    assert result.returncode != 0 and "over the 1.0 GB cap" in result.stderr, result

    strace = shutil.which("strace")
    perl_path = cache.parent / "perl-path"
    perl_path.mkdir()
    for tool in ("perl", "mv", "rm", "du", "df", "uname"):
        (perl_path / tool).symlink_to(shutil.which(tool))
    for backend, env in (("flock", os.environ), ("perl", os.environ | {"PATH": str(perl_path)})):
        for inject in (False, True):
            mutation_cache = cache.parent / f"mutation-{backend}-{inject}"
            key = "a" * 64
            toolchains = mutation_cache / "hol-toolchains"
            toolchain = toolchains / key
            toolchain.mkdir(parents=True)
            (toolchain / "payload").write_text("cached toolchain")
            os.utime(toolchain, (1, 1))
            lease = toolchains / ".locks" / f"hol-toolchain-{key}.lock.mutation"
            lease.parent.mkdir()
            younger = oversized_action(mutation_cache)
            trace = mutation_cache / "mutation.trace"
            trace_command = [strace, "-f", "-qq", "-e", "trace=flock", "-P", str(lease), "-o", str(trace)]
            if inject:
                trace_command += ["-e", "inject=flock:error=ENOLCK"]
            with lease.open("a+") as lock:
                if not inject:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                result = subprocess.run([*trace_command, direct_exe, *cap[1:],
                                         "--cache-dir", str(mutation_cache)],
                                        env=env, capture_output=True, text=True, timeout=10)
            lock_error = "ENOLCK" if inject else "EAGAIN"
            calls = trace.read_text().splitlines()
            assert any("LOCK_EX|LOCK_NB" in call and lock_error in call for call in calls), calls
            assert toolchain.is_dir(), result
            if inject:
                assert result.returncode != 0 and str(toolchain) in result.stderr, result
                assert younger.is_dir(), result
            else:
                assert result.returncode == 0 and not younger.exists(), result

if os.geteuid() != 0:
    eviction_errors = []
    for entry in ("actions/retained", "blobs", "checkpoints/retained.deps",
                  "checkpoint-store/retained", "theory-modules/retained",
                  "hol-toolchains/" + "a" * 64, "hol-toolchains/.trash/retained"):
        owned_cache = cache.parent / ("delete-" + entry.replace("/", "-"))
        retained = owned_cache / entry
        readonly = retained / "protected" if entry.startswith(("theory-modules/", "hol-toolchains/")) else retained
        readonly.mkdir(parents=True)
        payload = readonly / ("base.save" if entry.startswith("checkpoints/") else "retained")
        payload.write_text("cannot delete while the directory is read-only")
        for path in (payload, retained):
            os.utime(path, (1, 1))
        oversized_action(owned_cache)

        directory_fd = os.open(readonly, os.O_RDONLY)
        try:
            os.fchmod(directory_fd, 0o555)
            result = subprocess.run([*cap, "--cache-dir", str(owned_cache)],
                                    capture_output=True, text=True, timeout=10)
        finally:
            os.fchmod(directory_fd, 0o755)
            os.close(directory_fd)
        if result.returncode == 0 or "failed to remove path:" not in result.stderr or retained.name not in result.stderr:
            eviction_errors.append((entry, result.returncode, result.stderr))
    assert not eviction_errors, eviction_errors

manifests = [cache / "actions" / key / "manifest" for key in keys]
for manifest in manifests:
    manifest.parent.mkdir(parents=True)
    manifest.write_text("holbuild-cache-action-v2\n")
    os.utime(manifest, (1, 1))
generation = locks / "manifests.generation"
locks.mkdir()
generation.mkdir()
(generation / "obstruction").touch()
result = subprocess.run(command, capture_output=True, timeout=10)
assert result.returncode != 0 and all(path.is_file() for path in manifests), result
(generation / "obstruction").unlink()
generation.rmdir()
generation.write_text("before\n")

def action_lock(key):
    shard = locks / key[:2]
    shard.mkdir(exist_ok=True)
    return (shard / (key + ".lock")).open("a+")

busy_stamp = worker_stamp(cache)
with action_lock(keys[0]) as first_lock, action_lock(keys[1]) as second_lock:
    fcntl.lockf(first_lock, fcntl.LOCK_EX)
    fcntl.lockf(second_lock, fcntl.LOCK_EX)
    result = subprocess.run(command, capture_output=True, text=True, timeout=10)
    assert result.returncode != 0 and "over the" in result.stderr, result
    assert busy_stamp.read_text() == stamp_text
    assert all(path.is_file() for path in manifests)
    younger = oversized_action(cache)
    result = subprocess.run(cap, capture_output=True, text=True, timeout=10)
    assert result.returncode == 0 and all(path.is_file() for path in manifests) and not younger.exists(), result

before = generation.read_bytes()
journal_path = locks / "manifests.journal-v1"
journal_size = journal_path.stat().st_size if journal_path.exists() else 0
with (locks / "manifests.lock").open("a+") as lock:
    fcntl.lockf(lock, fcntl.LOCK_EX)
    trace = cache / "sweep.trace"
    env = os.environ
    if sys.platform == "linux":
        command = ["strace", "-f", "-qq", "-e", "trace=fcntl", "-P", lock.name, "-o", str(trace), *command]
        gate = cache.parent / "after-generation-bump"
        os.mkfifo(gate)
        env = os.environ | {"HOLBUILD_TEST_MANIFEST_BUMPED_GATE": str(gate)}
    else:
        fcntl.lockf(lock, fcntl.LOCK_UN)
    sweep = subprocess.Popen(command, start_new_session=True, env=env)
    try:
        if sys.platform == "linux":
            wait_for_conflict(sweep, trace)
            assert all(path.is_file() for path in manifests)
            assert (generation.read_bytes() if generation.exists() else None) == before
            fcntl.lockf(lock, fcntl.LOCK_UN)
            wait_until(sweep, lambda: generation.exists() and generation.read_bytes() != before, "manifest generation bump")
            assert all(path.is_file() for path in manifests), "manifest removed before the generation bump"

            def release_gate() -> bool:
                try:
                    writer = os.open(gate, os.O_WRONLY | os.O_NONBLOCK)
                except OSError as error:
                    if error.errno == errno.ENXIO:
                        return False
                    raise
                try:
                    gate.unlink()
                    gate.touch()
                finally:
                    os.close(writer)
                return True

            wait_until(sweep, release_gate, "manifest generation gate")
        assert sweep.wait(timeout=20) == 0
    finally:
        kill_sweep(sweep)

assert not any(path.exists() for path in manifests)
assert generation.read_bytes() != before
journal = journal_path.read_bytes()[journal_size:].decode().splitlines()
evicted = {parts[5] for line in journal if (parts := line.split("\t"))[4] == "evict"}
assert evicted == set(keys), evicted
PYTHON
