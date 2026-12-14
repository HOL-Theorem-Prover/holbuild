#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=${HOLBUILD_ROOT:-$(cd "$SCRIPT_DIR/../../.." && pwd)}
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
tmp=$(make_temp_dir)
trap 'cleanup_test_server "$tmp" "${server_pid:-}" "$?"' EXIT
export HOLBUILD_CACHE="$tmp/cache"
start_remote_cache_server "$tmp/remote" "$tmp/server"

cat > "$tmp/records.sml" <<'SML'
use "sml/holbuild-script.sml";
structure Cache = HolbuildBuildExecTheoryCache;
val dir = valOf (OS.Process.getEnv "HOLBUILD_RECORD_FIXTURE_DIR");
fun file name = OS.Path.concat (dir, name);
val root = HolbuildCache.cache_root ();
val k1 = String.implode (List.tabulate (64, fn _ => #"1"));
val k2 = String.implode (List.tabulate (64, fn _ => #"2"));
val sml = "structure DemoTheory = struct end;\n";
val _ = HolbuildFileUtil.write_text (file "fixture.sig") "signature DemoTheory = sig end;\n";
val _ = HolbuildFileUtil.write_text (file "fixture.sml") sml;
val _ = HolbuildFileUtil.write_text (file "fixture.dat") "deterministic fixture data\n";
val _ = HolbuildCache.ensure_layout root;
val _ = Cache.publish_cache_manifest root k1 "DemoTheory" (file "fixture.sig")
  {path = file "fixture.sml", text = sml}
  {path = file "fixture.dat", parents = [{thy = "Parent", hash = "0123456789012345678901234567890123456789"}]}
  NONE [] ["ParentTheory"] ["HelperLib"] (SOME 10.0);
val _ = Cache.alias_theory_cache root
  {old_key = k1, new_key = k2, manifest = valOf (HolbuildCache.get_action root k1)};
val remote = HolbuildRemoteCache.remote (valOf (OS.Process.getEnv "HOLBUILD_RECORD_FIXTURE_REMOTE"));
val _ = HolbuildBuildExecWorkerRun.publish_early_cutoff remote k2 k1;
val _ = HolbuildFileUtil.write_text (file "cutoff-pair")
  (valOf (HolbuildRemoteCache.get_action remote k2));
SML
(cd "$ROOT" && HOLBUILD_RECORD_FIXTURE_DIR="$tmp" HOLBUILD_RECORD_FIXTURE_REMOTE="$remote_url" \
  "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$tmp/records.sml")
first=$(printf '1%.0s' {1..64})
alias=$(printf '2%.0s' {1..64})
cmp "$SCRIPT_DIR/manifest.golden" "$HOLBUILD_CACHE/actions/$first/manifest"
cmp "$SCRIPT_DIR/cutoff.golden" "$HOLBUILD_CACHE/actions/$first/cutoff"
cmp "$SCRIPT_DIR/alias.golden" "$HOLBUILD_CACHE/actions/$alias/manifest"
cmp "$SCRIPT_DIR/cutoff-pair.golden" "$tmp/cutoff-pair"

python3 - "$HOLBUILD_BIN" "$HOLBUILD_CACHE" "$first" "$alias" "$SCRIPT_DIR/../../lib/exec_action.sh" <<'PY'
import fcntl
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

exe, cache_path, first, alias, lock_helpers = sys.argv[1:]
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

        readonly.chmod(0o555)
        result = subprocess.run([*cap, "--cache-dir", str(owned_cache)],
                                capture_output=True, text=True, timeout=10)
        if result.returncode == 0 or "failed to remove path:" not in result.stderr or retained.name not in result.stderr:
            eviction_errors.append((entry, result.returncode, result.stderr))
    assert not eviction_errors, eviction_errors

manifest = cache / "actions" / first / "manifest"
for key in (first, alias):
    os.utime(cache / "actions" / key / "manifest", (1, 1))
generation = locks / "manifests.generation"
before = generation.read_bytes() if generation.exists() else None
if generation.exists():
    generation.unlink()
generation.mkdir()
(generation / "obstruction").touch()
result = subprocess.run(command, capture_output=True, timeout=10)
assert result.returncode != 0 and manifest.is_file(), result
(generation / "obstruction").unlink()
generation.rmdir()
if before is not None:
    generation.write_bytes(before)
def action_lock(key):
    shard = locks / key[:2]
    shard.mkdir(exist_ok=True)
    return (shard / (key + ".lock")).open("a+")

with action_lock(first) as first_lock, action_lock(alias) as alias_lock:
    fcntl.lockf(first_lock, fcntl.LOCK_EX)
    fcntl.lockf(alias_lock, fcntl.LOCK_EX)
    result = subprocess.run(command, capture_output=True, text=True, timeout=10)
    assert result.returncode != 0 and "over the" in result.stderr, result
    assert manifest.is_file()
    younger = oversized_action(cache)
    result = subprocess.run(cap, capture_output=True, text=True, timeout=10)
    assert result.returncode == 0 and manifest.is_file() and not younger.exists(), result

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
            assert manifest.is_file()
            assert (generation.read_bytes() if generation.exists() else None) == before
            fcntl.lockf(lock, fcntl.LOCK_UN)
        assert sweep.wait(timeout=10) == 0
    finally:
        if sweep.poll() is None:
            os.killpg(sweep.pid, signal.SIGKILL)
            sweep.wait()
assert not manifest.exists() and not (cache / "actions" / alias / "manifest").exists()
assert generation.read_bytes() != before
PY
