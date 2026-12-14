#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp" "$?"' EXIT
export HOLBUILD_CACHE="$tmp/cache"

python3 - "$HOLBUILD_BIN" "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" "$HOLBUILD_CACHE" "$SCRIPT_DIR/../../lib/exec_action.sh" <<'PYTHON'
import fcntl
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import time

exe, direct_exe, cache_path, lock_helpers = sys.argv[1:]
keys = ["1" * 64, "2" * 64]
cache = Path(cache_path)
locks = cache / "action-locks"
command = [exe, "gc", "--cache-only", "--cache-limit-gb", "0", "--cache-min-free-gb", "0"]

for conflicting in ("--clean-only", "--toolchains-only"):
    result = subprocess.run([*command, conflicting], capture_output=True)
    assert result.returncode != 0
assert subprocess.run([exe, "gc", "--cache-only", "--cache-limit-gb", "-1"],
                      capture_output=True).returncode != 0

floor_cache = cache.parent / "floor-cache"
disk = os.statvfs(floor_cache.parent)
floor_gb = disk.f_blocks * disk.f_frsize // (1 << 30) + 1
result = subprocess.run([exe, "--cache-dir", str(floor_cache), "gc", "--cache-only",
                         "--cache-limit-gb", "1", "--cache-min-free-gb", str(floor_gb)],
                        capture_output=True, text=True, timeout=10)
assert result.returncode != 0 and "GB free-space floor" in result.stderr, result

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

def oversized_action(root):
    action = root / "actions" / "younger"
    action.mkdir(parents=True)
    with (action / "data").open("wb") as data:
        data.truncate(2 << 30)
    os.utime(action, (600, 600))
    return action

if sys.platform == "linux":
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

with action_lock(keys[0]) as first_lock, action_lock(keys[1]) as second_lock:
    fcntl.lockf(first_lock, fcntl.LOCK_EX)
    fcntl.lockf(second_lock, fcntl.LOCK_EX)
    result = subprocess.run(command, capture_output=True, text=True, timeout=10)
    assert result.returncode != 0 and "over the" in result.stderr, result
    assert all(path.is_file() for path in manifests)
    younger = oversized_action(cache)
    result = subprocess.run(cap, capture_output=True, text=True, timeout=10)
    assert result.returncode == 0 and all(path.is_file() for path in manifests) and not younger.exists(), result

before = generation.read_bytes()
with (locks / "manifests.lock").open("a+") as lock:
    fcntl.lockf(lock, fcntl.LOCK_EX)
    trace = cache / "sweep.trace"
    if sys.platform == "linux":
        command = ["strace", "-f", "-qq", "-e", "trace=fcntl", "-P", lock.name, "-o", str(trace), *command]
    else:
        fcntl.lockf(lock, fcntl.LOCK_UN)
    sweep = subprocess.Popen(command, start_new_session=True)
    try:
        if sys.platform == "linux":
            subprocess.run(["bash", "-c",
                            'source "$1"; wait_for_exec_action_lock_conflict "$2" "$3" F_WRLCK',
                            "bash", lock_helpers,
                            str(trace), str(sweep.pid)], check=True, timeout=10)
            assert all(path.is_file() for path in manifests)
            assert (generation.read_bytes() if generation.exists() else None) == before
            fcntl.lockf(lock, fcntl.LOCK_UN)
        assert sweep.wait(timeout=10) == 0
    finally:
        if sweep.poll() is None:
            os.killpg(sweep.pid, signal.SIGKILL)
            sweep.wait()
assert not any(path.exists() for path in manifests)
assert generation.read_bytes() != before
PYTHON
