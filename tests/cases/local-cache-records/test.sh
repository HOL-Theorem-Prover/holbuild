#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=${HOLBUILD_ROOT:-$(cd "$SCRIPT_DIR/../../.." && pwd)}
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp"' EXIT
export HOLBUILD_CACHE="$tmp/cache"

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
SML
(cd "$ROOT" && HOLBUILD_RECORD_FIXTURE_DIR="$tmp" \
  "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$tmp/records.sml")
first=$(printf '1%.0s' {1..64})
alias=$(printf '2%.0s' {1..64})
cmp "$SCRIPT_DIR/manifest.golden" "$HOLBUILD_CACHE/actions/$first/manifest"
cmp "$SCRIPT_DIR/cutoff.golden" "$HOLBUILD_CACHE/actions/$first/cutoff"
cmp "$SCRIPT_DIR/alias.golden" "$HOLBUILD_CACHE/actions/$alias/manifest"

python3 - "$HOLBUILD_BIN" "$HOLBUILD_CACHE" "$first" "$alias" <<'PY'
import fcntl
import os
from pathlib import Path
import subprocess
import sys
import time

exe, cache_path, first, alias = sys.argv[1:]
cache = Path(cache_path)
locks = cache / "action-locks"
command = [exe, "gc", "--cache-only", "--cache-limit-gb", "0", "--cache-min-free-gb", "0"]

for conflicting in ("--clean-only", "--toolchains-only"):
    result = subprocess.run([*command, conflicting], capture_output=True)
    assert result.returncode != 0
assert subprocess.run([exe, "gc", "--cache-only", "--cache-limit-gb", "-1"],
                      capture_output=True).returncode != 0

manifest = cache / "actions" / first / "manifest"
for key in (first, alias):
    os.utime(cache / "actions" / key / "manifest", (1, 1))
generation = locks / "manifests.generation"
before = generation.read_bytes() if generation.exists() else None
with (locks / "manifests.lock").open("a+") as lock:
    fcntl.lockf(lock, fcntl.LOCK_EX)
    sweep = subprocess.Popen(command)
    try:
        deadline = time.monotonic() + 5
        while not (cache / "locks" / "gc.lock").exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        assert (cache / "locks" / "gc.lock").exists()
        assert sweep.poll() is None
        assert manifest.is_file()
        assert (generation.read_bytes() if generation.exists() else None) == before
        fcntl.lockf(lock, fcntl.LOCK_UN)
        assert sweep.wait(timeout=10) == 0
    finally:
        if sweep.poll() is None:
            sweep.kill()
            sweep.wait()
assert not manifest.exists() and not (cache / "actions" / alias / "manifest").exists()
assert generation.read_bytes() != before
PY
