#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
cleanup() {
  if [[ -n "${server_pid:-}" ]]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT
use_case_cache "$tmpdir/cache"

cat > "$tmpdir/parent-hash-parser-test.sml" <<'SML'
val root =
  case OS.Process.getEnv "HOLBUILD_ROOT" of
      SOME path => path
    | NONE => raise Fail "HOLBUILD_ROOT not set";

val _ = OS.FileSys.chDir root;
use "sml/holbuild-script.sml";

fun fail message = (TextIO.output (TextIO.stdErr, message ^ "\n");
                    OS.Process.exit OS.Process.failure)
fun assert message condition = if condition then () else fail message

val hash_a = "0123456789abcdef0123456789abcdef01234567"
val hash_b = "abcdef0123456789abcdef0123456789abcdef01"
val cache = valOf (OS.Process.getEnv "HOLBUILD_CACHE")
val ready = valOf (OS.Process.getEnv "HOLBUILD_TEST_LOCK_READY")
val dat = ready ^ ".dat"
fun read text =
  (HolbuildBuildExecBase.write_text dat text;
   HolbuildBuildExecTheoryActions.read_dat_parent_hashes dat)
fun rejects text =
  (ignore (read text); false)
  handle HolbuildBuildExecTheoryActions.DatParentHeaderError _ => true
fun header parents = "(theory (\"Child\" " ^ parents ^ ") (core-data\n"
val a = "(\"A\" . \"" ^ hash_a ^ "\")"
val b = "(\"B\"\n\t.\r \"" ^ hash_b ^ "\")"
val hashes = read (header ("(\"min\" . \"\") ; bootstrap\n" ^ b ^ a))
val _ = assert "parent hashes with trivia were not read"
  (Binarymap.listItems hashes = [("A", hash_a), ("B", hash_b)])
val _ = assert "unexpectedly accepted an invalid parent header"
  (List.all rejects
    [header ("(\"min\" . \"" ^ hash_a ^ "\")"), header "(\"A\" . \"123\")",
     header (a ^ a), "(theory (\"Child\"" ^ a ^ ") (core-data",
     "noise before " ^ header a])

val key = String.implode (List.tabulate (64, fn _ => #"a"))
val _ = HolbuildBuildExecBase.write_text ready "ready"
val _ = assert "busy publisher left the rejected manifest behind"
  (HolbuildBuildExecTheoryCache.drop_cache_manifest_if_unchanged cache HolbuildCacheBackend.Rejected key "rejected\n")

val _ = print "parent-hash parser unit tests passed\n"
SML

# Hold the same fcntl lock as a concurrent publisher. Release it after the
# invalidation caller starts; a nonblocking skip must fail the assertion. GC
# unlinks the file while holding it: the waiter then gets the orphaned inode
# and must retry on the path, recreating the lock file.
HOLBUILD_TEST_LOCK_READY="$tmpdir/lock-ready" python3 - "$tmpdir" <<'PYTEST'
import fcntl
import os
from pathlib import Path
import subprocess
import sys
import time

tmp = Path(sys.argv[1])
cache = Path(os.environ["HOLBUILD_CACHE"])
key = "a" * 64
manifest = cache / "actions" / key / "manifest"
manifest.parent.mkdir(parents=True, exist_ok=True)
manifest.write_text("rejected\n")
lock_path = cache / "action-locks" / key[:2] / f"{key}.lock"
lock_path.parent.mkdir(parents=True, exist_ok=True)
with lock_path.open("a+") as lock, (tmp / "parent-hash-parser-test.sml").open() as source, (tmp / "parent-hash-parser-test.log").open("w") as log:
    fcntl.lockf(lock, fcntl.LOCK_EX)
    with subprocess.Popen([os.environ.get("HOLBUILD_POLY", "poly")], stdin=source,
                          stdout=log, stderr=subprocess.STDOUT) as child:
        deadline = time.monotonic() + 60
        while not Path(os.environ["HOLBUILD_TEST_LOCK_READY"]).exists():
            if child.poll() is not None or time.monotonic() >= deadline:
                child.kill()
                raise SystemExit("invalidation caller did not start")
            time.sleep(0.01)
        # The child waits on our lock, so a failure here must kill it, or
        # Popen's exit would wait for it forever.
        try:
            try:
                child.wait(timeout=1)
            except subprocess.TimeoutExpired:
                pass
            # Unlink only once the waiter holds the file open, or it would simply
            # create a new one and the retry would go untested. The probe needs
            # Linux's /proc; elsewhere only the plain wait is tested.
            if sys.platform.startswith("linux"):
                deadline = time.monotonic() + 60
                while not any(os.path.realpath(f"/proc/{child.pid}/fd/{fd}") == str(lock_path.resolve())
                              for fd in os.listdir(f"/proc/{child.pid}/fd")):
                    if child.poll() is not None or time.monotonic() >= deadline:
                        raise SystemExit("invalidation caller never opened the lock file")
                    time.sleep(0.01)
                lock_path.unlink()
            fcntl.lockf(lock, fcntl.LOCK_UN)
            if child.wait(timeout=60) != 0:
                raise SystemExit("parent-hash parser/invalidation test failed")
            if not lock_path.exists():
                raise SystemExit("a waiter kept the lock of an unlinked file")
        except BaseException:
            child.kill()
            raise
PYTEST
grep -q "parent-hash parser unit tests passed" "$tmpdir/parent-hash-parser-test.log"

project=$tmpdir/project
write_simple_project "$project" parenthash
cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";

Theorem a_thm:
  T
Proof
  ACCEPT_TAC TRUTH
QED

val _ = export_theory();
SML
cat > "$project/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "B";

Theorem b_thm:
  T
Proof
  ACCEPT_TAC ATheory.a_thm
QED

val _ = export_theory();
SML

(cd "$project" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/initial.log" 2>&1
require_file "$project/.holbuild/obj/src/ATheory.dat"
require_file "$project/.holbuild/obj/src/BTheory.dat"
b_metadata=$(find "$project/.holbuild/dep" -type f -path "*/src/BScript.sml.key" -print -quit)
if [[ -z "$b_metadata" ]]; then
  echo "missing BTheory metadata" >&2
  exit 1
fi
require_file "$b_metadata"
require_grep "^parent_hashes=v1$" "$b_metadata"
if ! grep -Eq '^parent_dat=A [0-9a-f]{40}$' "$b_metadata"; then
  echo "BTheory metadata did not record A parent hash" >&2
  exit 1
fi

python3 - <<PY
from pathlib import Path
path = Path("$b_metadata")
lines = [
    line for line in path.read_text().splitlines()
    if line != "parent_hashes=v1" and not line.startswith("parent_dat=")
]
path.write_text("\\n".join(lines) + "\\n")
PY
old_noop_log=$tmpdir/old-noop.json
(cd "$project" && "$HOLBUILD_BIN" --json build BTheory) > "$old_noop_log" 2>&1
python3 - <<PY
import json
from pathlib import Path
events = [json.loads(line) for line in Path("$old_noop_log").read_text().splitlines() if line.startswith("{")]
finished = [event for event in events if event.get("event") == "build_finished"]
if not finished:
    raise SystemExit("no build_finished event in old-format no-op log")
event = finished[-1]
if event.get("built") != 0 or event.get("from_cache") != 0 or event.get("unchanged") != 2:
    raise SystemExit(f"old-format metadata no-op counts were not 0 built / 0 restored / 2 unchanged: {event}")
PY
require_grep "^parent_hashes=v1$" "$b_metadata"
if ! grep -Eq '^parent_dat=A [0-9a-f]{40}$' "$b_metadata"; then
  echo "old-format metadata fallback did not refresh BTheory parent hash metadata" >&2
  exit 1
fi

noop_log=$tmpdir/noop.json
(cd "$project" && "$HOLBUILD_BIN" --json build BTheory) > "$noop_log" 2>&1
python3 - <<PY
import json
from pathlib import Path
events = [json.loads(line) for line in Path("$noop_log").read_text().splitlines() if line.startswith("{")]
finished = [event for event in events if event.get("event") == "build_finished"]
if not finished:
    raise SystemExit("no build_finished event in no-op log")
event = finished[-1]
if event.get("built") != 0 or event.get("from_cache") != 0 or event.get("unchanged") != 2:
    raise SystemExit(f"no-op build counts were not 0 built / 0 restored / 2 unchanged: {event}")
PY

python3 - <<PY
from pathlib import Path
path = Path("$project/src/AScript.sml")
text = path.read_text()
insert = """
Theorem a_thm_2:
  T
Proof
  ACCEPT_TAC TRUTH
QED

"""
marker = "val _ = export_theory();"
if marker not in text:
    raise SystemExit("export marker missing from AScript.sml")
path.write_text(text.replace(marker, insert + marker, 1))
PY
edit_log=$tmpdir/edit.json
(cd "$project" && "$HOLBUILD_BIN" --json build BTheory) > "$edit_log" 2>&1
python3 - <<PY
import json
from pathlib import Path
events = [json.loads(line) for line in Path("$edit_log").read_text().splitlines() if line.startswith("{")]
finished = [event for event in events if event.get("event") == "build_finished"]
if not finished:
    raise SystemExit("no build_finished event in edit log")
event = finished[-1]
if event.get("built") != 2 or event.get("from_cache") != 0 or event.get("unchanged") != 0:
    raise SystemExit(f"single-file edit did not rebuild exactly ATheory and BTheory: {event}")
PY

python3 - <<PY
from pathlib import Path
import re
path = Path("$b_metadata")
text = path.read_text()
changed = re.sub(r'^parent_dat=A [0-9a-f]{40}$',
                 'parent_dat=A 0000000000000000000000000000000000000000',
                 text, count=1, flags=re.MULTILINE)
if changed == text:
    raise SystemExit('BTheory metadata did not record A parent hash')
path.write_text(changed)
PY

stale_log=$tmpdir/stale.log
(cd "$project" && "$HOLBUILD_BIN" build --no-cache BTheory) > "$stale_log" 2>&1
require_grep "BTheory built" "$stale_log"
if grep -q "BTheory is up to date\|link_parents" "$stale_log"; then
  echo "stale theory parent metadata hash was accepted" >&2
  exit 1
fi

# A v1 marker is not sufficient: every current parent must have a valid entry.
python3 - <<PY
from pathlib import Path
path = Path("$b_metadata")
lines = [line for line in path.read_text().splitlines()
         if not line.startswith("parent_dat=A ")]
path.write_text("\\n".join(lines) + "\\n")
PY
missing_parent_log=$tmpdir/missing-parent.log
(cd "$project" && "$HOLBUILD_BIN" build --no-cache BTheory) > "$missing_parent_log" 2>&1
require_grep "BTheory built" "$missing_parent_log"

# Metadata must also agree with the child artifact, rather than masking a
# replaced or truncated .dat file.
python3 - <<PY
from pathlib import Path
import re
path = Path("$project/.holbuild/obj/src/BTheory.dat")
text = path.read_text()
changed = re.sub(r'("A"\\s*\\.\\s*")[0-9a-f]{40}',
                 r'\\g<1>0000000000000000000000000000000000000000', text,
                 count=1)
if changed == text:
    raise SystemExit("BTheory.dat did not contain A parent hash")
path.write_text(changed)
PY
replaced_child_log=$tmpdir/replaced-child.log
(cd "$project" && "$HOLBUILD_BIN" build --no-cache BTheory) > "$replaced_child_log" 2>&1
require_grep "BTheory built" "$replaced_child_log"

# An action dependency can impose build order without being exported as a HOL
# theory parent.  Such a dependency must not invalidate BTheory on every run
# or make its cache entry unusable.
ordering_project=$tmpdir/ordering-project
write_simple_project "$ordering_project" ordering-parent-hash
cat >> "$ordering_project/holproject.toml" <<'TOML'

[actions.BTheory]
deps = ["ATheory"]
TOML
cat > "$ordering_project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
val _ = export_theory();
SML
cat > "$ordering_project/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "B";
val _ = export_theory();
SML

(cd "$ordering_project" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/ordering-initial.log" 2>&1
ordering_metadata=$(find "$ordering_project/.holbuild/dep" -type f -path "*/src/BScript.sml.key" -print -quit)
require_file "$ordering_metadata"
if grep -q '^parent_dat=A ' "$ordering_metadata"; then
  echo "ordering-only dependency was recorded as a theory parent" >&2
  exit 1
fi

ordering_noop_log=$tmpdir/ordering-noop.json
(cd "$ordering_project" && "$HOLBUILD_BIN" --json build BTheory) > "$ordering_noop_log" 2>&1
python3 - <<PY
import json
from pathlib import Path
events = [json.loads(line) for line in Path("$ordering_noop_log").read_text().splitlines() if line.startswith("{")]
event = [event for event in events if event.get("event") == "build_finished"][-1]
if event.get("built") != 0 or event.get("from_cache") != 0 or event.get("unchanged") != 2:
    raise SystemExit(f"ordering-only dependency prevented a no-op: {event}")
PY

rm "$ordering_project/.holbuild/obj/src/BTheory.dat"
ordering_restore_log=$tmpdir/ordering-restore.json
(cd "$ordering_project" && "$HOLBUILD_BIN" --json build BTheory) > "$ordering_restore_log" 2>&1
python3 - <<PY
import json
from pathlib import Path
events = [json.loads(line) for line in Path("$ordering_restore_log").read_text().splitlines() if line.startswith("{")]
event = [event for event in events if event.get("event") == "build_finished"][-1]
if event.get("built") != 0 or event.get("from_cache") != 1 or event.get("unchanged") != 1:
    raise SystemExit(f"ordering-only dependency prevented a cache restore: {event}")
PY

# Check-only must execute the proof and leave the malformed cache entry alone.
# A replica serving the same bad entry must not block local cache repair.
remote_control=$tmpdir/remote-control
start_remote_cache_server "$tmpdir/remote" "$tmpdir/remote-server" "$remote_control"
ordering_key=$(sed -n 's/^input_key=//p' "$ordering_metadata")
rm "$ordering_project/.holbuild/obj/src/BTheory.dat"
truncate_cached_theory_header "$HOLBUILD_CACHE" "$ordering_key"
(cd "$ordering_project" && "$HOLBUILD_BIN" build --check-only BTheory) > "$tmpdir/bad-check.log" 2>&1
require_grep 'BTheory built' "$tmpdir/bad-check.log"
ordering_ac=$(exec_action_cache_key "$ordering_key")
mkdir -p "$tmpdir/remote/"{ac,cas}
python3 "$SCRIPT_DIR/../../fixtures/remote_cache_entry.py" \
  "$HOLBUILD_CACHE" "$ordering_key" "$tmpdir/remote/cas" "$tmpdir/remote/ac/$ordering_ac"
(cd "$ordering_project" && HOLBUILD_CACHE_TRACE=1 \
  "$HOLBUILD_BIN" --remote-cache "$remote_url" build BTheory) > "$tmpdir/bad-restore.log" 2>&1
require_grep 'cache miss: BTheory .*invalid theory parent header' "$tmpdir/bad-restore.log"
require_grep 'BTheory built' "$tmpdir/bad-restore.log"
require_grep "^$ordering_ac$" "$remote_control/no-cache-gets"
rm "$remote_control/no-cache-gets"
rm "$ordering_project/.holbuild/obj/src/BTheory.dat"
(cd "$ordering_project" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/repaired-restore.log" 2>&1
require_grep 'BTheory restored from cache' "$tmpdir/repaired-restore.log"

# A child's key names its parents' keys, not their outputs, so a parent whose
# build is not reproducible meets the child's cache entry with a different
# .dat.  The restored child must be rejected and rebuilt, also when the parent
# is reached only through an ML library (C loads Helper, which loads A).
nondet_project=$tmpdir/nondet-project
write_simple_project "$nondet_project" nondet-parent-hash
cat > "$nondet_project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
val _ = new_constant ("c" ^ LargeInt.toString (Time.toMicroseconds (Time.now ())), bool);

Theorem a_thm:
  T
Proof
  ACCEPT_TAC TRUTH
QED

val _ = export_theory();
SML
cp "$project/src/BScript.sml" "$nondet_project/src/BScript.sml"
cat > "$nondet_project/src/Helper.sml" <<'SML'
structure Helper =
struct
  val a_thm = ATheory.a_thm
end
SML
cat > "$nondet_project/src/CScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "C";

Theorem c_thm:
  T
Proof
  ACCEPT_TAC Helper.a_thm
QED

val _ = export_theory();
SML

(cd "$nondet_project" && "$HOLBUILD_BIN" build --tactic-timeout 0 BTheory CTheory) > "$tmpdir/nondet-initial.log" 2>&1
rm -rf "$nondet_project/.holbuild"
(cd "$nondet_project" && "$HOLBUILD_BIN" build --force ATheory) > "$tmpdir/nondet-parent.log" 2>&1
require_grep "ATheory built" "$tmpdir/nondet-parent.log"
nondet_child_log=$tmpdir/nondet-child.log
(cd "$nondet_project" && HOLBUILD_CACHE_TRACE=1 "$HOLBUILD_BIN" build BTheory CTheory) > "$nondet_child_log" 2>&1
for child in BTheory CTheory; do
  require_grep "cache miss: $child .*(parent outputs differ)" "$nondet_child_log"
  require_grep "$child built" "$nondet_child_log"
done
if grep -q "cache entry already exists with different outputs" "$nondet_child_log"; then
  echo "rejected child cache entries were not replaced" >&2
  exit 1
fi

for pass in 1 2; do
  rm "$nondet_project/.holbuild/obj/src/"{B,C}Theory.dat
  (cd "$nondet_project" && HOLBUILD_CACHE_TRACE=1 "$HOLBUILD_BIN" build BTheory CTheory) > "$tmpdir/nondet-restored.log" 2>&1
  for child in BTheory CTheory; do
    require_grep "$child restored from cache" "$tmpdir/nondet-restored.log"
  done
  if grep -q "parent outputs differ" "$tmpdir/nondet-restored.log"; then
    echo "replacement child cache entries still disagree with their parent" >&2
    exit 1
  fi
  if [[ "$pass" == 1 ]]; then
    # Reexecute the clock read rather than resuming past it from a checkpoint.
    rm -rf "$nondet_project/.holbuild"
    (cd "$nondet_project" && "$HOLBUILD_BIN" build --force ATheory) > "$tmpdir/nondet-parent.log" 2>&1
    (cd "$nondet_project" && HOLBUILD_CACHE_TRACE=1 "$HOLBUILD_BIN" build BTheory CTheory) > "$nondet_child_log" 2>&1
    for child in BTheory CTheory; do
      require_grep "cache miss: $child .*(parent outputs differ)" "$nondet_child_log"
      require_grep "$child built" "$nondet_child_log"
    done
    if grep -q "cache entry already exists with different outputs" "$nondet_child_log"; then
      echo "rejected child cache entries were not replaced" >&2
      exit 1
    fi
  fi
done

# A local child entry built against other parent outputs can sit beside a
# remote entry built against the parent being restored.  Dropping the local
# entry must fall back to the remote one rather than rebuild (which
# --remote-only, the fleet's mode, can't do).
fallback_project=$tmpdir/fallback-project
cp -r "$nondet_project" "$fallback_project"
rm -rf "$fallback_project/.holbuild"
publisher_cache=$tmpdir/fallback-publisher-cache
local_cache=$tmpdir/fallback-local-cache
link_hol_toolchain_cache "$publisher_cache"
link_hol_toolchain_cache "$local_cache"
(cd "$fallback_project" && HOLBUILD_CACHE="$publisher_cache" \
  "$HOLBUILD_BIN" --remote-cache "$remote_url" build --tactic-timeout 0 BTheory) > "$tmpdir/fallback-publish.log" 2>&1
require_grep "BTheory built" "$tmpdir/fallback-publish.log"
rm -rf "$fallback_project/.holbuild"
(cd "$fallback_project" && HOLBUILD_CACHE="$local_cache" \
  "$HOLBUILD_BIN" build --tactic-timeout 0 BTheory) > "$tmpdir/fallback-local.log" 2>&1
require_grep "BTheory built" "$tmpdir/fallback-local.log"
# Swap the local ATheory for the remote one; the local BTheory now disagrees.
input_key() {
  (cd "$fallback_project" && HOLBUILD_CACHE="$local_cache" "$HOLBUILD_BIN" build --dry-run --tactic-timeout 0 BTheory |
    awk -v theory="$1" '$1 == theory && $2 == "(theory," {found = 1} found && /^  input_key:/ {print $2; exit}')
}
a_key=$(input_key ATheory)
b_key=$(input_key BTheory)
[[ -n "$a_key" && -n "$b_key" ]] || { echo "no ATheory or BTheory input key in dry run" >&2; exit 1; }
# The local BTheory, as a cache in front of the remote's store would serve it
# below.
python3 "$SCRIPT_DIR/../../fixtures/remote_cache_entry.py" "$local_cache" "$b_key" "$tmpdir/remote/cas" "$tmpdir/stale-b"
rm -rf "$local_cache/actions/$a_key"
# The same local cache as a later build will find it, for the last case.
persisted_cache=$tmpdir/fallback-persisted-cache
cp -a "$local_cache" "$persisted_cache"
rm -rf "$fallback_project/.holbuild"
fallback_log=$tmpdir/fallback-restore.log
(cd "$fallback_project" && HOLBUILD_CACHE="$local_cache" HOLBUILD_CACHE_TRACE=1 \
  "$HOLBUILD_BIN" --remote-cache "$remote_url" build --tactic-timeout 0 BTheory) > "$fallback_log" 2>&1 ||
  { cat "$fallback_log" >&2; exit 1; }
require_grep "cache miss: BTheory .*(parent outputs differ)" "$fallback_log"
require_grep "BTheory restored from" "$fallback_log"
if grep -q "BTheory built" "$fallback_log"; then
  echo "BTheory was rebuilt instead of restored from the remote cache" >&2
  exit 1
fi

# A cache in front of the remote's store (a host's bazel-remote over S3) can
# keep serving an entry the store has since replaced: here the BTheory built
# against the local ATheory.  A build that copied it from there and finds it
# doesn't fit its parents asks the cache to check its copy with the store
# (the fixture then stops serving it) and restores the store's.
ac_b=$(exec_action_cache_key "$b_key")
cp "$tmpdir/stale-b" "$remote_control/ac-stale-$ac_b"
fresh_cache=$tmpdir/fallback-fresh-cache
link_hol_toolchain_cache "$fresh_cache"
# The prefetch copies the stale BTheory too: hold its read until the build
# asks the cache to check, and the check's answer until the prefetch's copy
# could land, so the prefetch finishes after the build dropped the entry.
echo "$fresh_cache/actions/$b_key/manifest" > "$remote_control/ac-stale-hold-$ac_b"
rm -rf "$fallback_project/.holbuild"
stale_log=$tmpdir/stale-remote-restore.log
(cd "$fallback_project" && HOLBUILD_CACHE="$fresh_cache" HOLBUILD_CACHE_TRACE=1 \
  "$HOLBUILD_BIN" --remote-cache "$remote_url" build --tactic-timeout 0 BTheory) > "$stale_log" 2>&1 ||
  { cat "$stale_log" >&2; exit 1; }
require_grep "cache miss: BTheory .*(parent outputs differ)" "$stale_log"
require_grep "BTheory restored from" "$stale_log"
if grep -q "BTheory built" "$stale_log"; then
  echo "BTheory was rebuilt instead of restored from the remote's store" >&2
  exit 1
fi
[[ ! -e "$remote_control/ac-stale-$ac_b" ]] || {
  echo "the build didn't ask the cache to check its copy of BTheory" >&2; exit 1; }
[[ "$(cat "$remote_control/ac-stale-hold-$ac_b-released" 2>/dev/null)" == recheck ]] || {
  echo "no prefetch of BTheory was held until the build's check" >&2; exit 1; }
rm -f "$remote_control/ac-stale-hold-$ac_b"*

# The same with the stale BTheory already in the local cache, as an earlier
# build left it: dropping it, the build asks the cache to check its copy too.
cp "$tmpdir/stale-b" "$remote_control/ac-stale-$ac_b"
rm -rf "$fallback_project/.holbuild"
persisted_log=$tmpdir/stale-persisted-restore.log
(cd "$fallback_project" && HOLBUILD_CACHE="$persisted_cache" HOLBUILD_CACHE_TRACE=1 \
  "$HOLBUILD_BIN" --remote-cache "$remote_url" build --tactic-timeout 0 BTheory) > "$persisted_log" 2>&1 ||
  { cat "$persisted_log" >&2; exit 1; }
require_grep "cache miss: BTheory .*(parent outputs differ)" "$persisted_log"
require_grep "BTheory restored from" "$persisted_log"
if grep -q "BTheory built" "$persisted_log"; then
  echo "BTheory was rebuilt instead of restored from the remote's store" >&2
  exit 1
fi
[[ ! -e "$remote_control/ac-stale-$ac_b" ]] || {
  echo "the build didn't ask the cache to check its local copy of BTheory" >&2; exit 1; }
rm -f "$remote_control/no-cache-gets"
fits_cache=$tmpdir/fallback-fits-cache
link_hol_toolchain_cache "$fits_cache"
rm -rf "$fallback_project/.holbuild"
fits_log=$tmpdir/fits-restore.log
(cd "$fallback_project" && HOLBUILD_CACHE="$fits_cache" \
  "$HOLBUILD_BIN" --remote-cache "$remote_url" build --tactic-timeout 0 BTheory) > "$fits_log" 2>&1 ||
  { cat "$fits_log" >&2; exit 1; }
require_grep "BTheory restored from" "$fits_log"
[[ ! -e "$remote_control/no-cache-gets" ]] || {
  echo "a build with no misfit asked the cache to check entries:" >&2; cat "$remote_control/no-cache-gets" >&2; exit 1; }


# HOL's export normalizer can preserve a parent hash that the header reader rejects.
invalid_project=$tmpdir/invalid-export
invalid_cache=$tmpdir/invalid-export-cache
link_hol_toolchain_cache "$invalid_cache"
write_simple_project "$invalid_project" invalid-export
cat > "$invalid_project/src/InvalidScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Invalid";
val _ = save_thm ("example", TRUTH);
val _ = export_theory ();

fun rewrite path old replacement =
  let
    val input = TextIO.openIn path
    val text = TextIO.inputAll input before TextIO.closeIn input
    val (prefix, suffix) = Substring.position old (Substring.full text)
    val _ = if Substring.isEmpty suffix then raise Fail ("missing " ^ old) else ()
    val output = TextIO.openOut path
  in
    TextIO.output (output, Substring.string prefix ^ replacement ^
      Substring.string (Substring.triml (size old) suffix));
    TextIO.closeOut output
  end;

val dat = ".hol/objs/InvalidTheory.dat";
val sml = ".hol/objs/InvalidTheory.sml";
val old_hash = SHA1.sha1_file {filename = dat};
val _ = rewrite dat "\"Invalid\"" "\"Invalid\" (\"Unexpected\" . \"short\")";
val _ = rewrite sml old_hash (SHA1.sha1_file {filename = dat});
SML
: > "$request_log"
invalid_log=$tmpdir/invalid-export.log
if (cd "$invalid_project" && HOLBUILD_CACHE="$invalid_cache" \
  "$HOLBUILD_BIN" --remote-cache "$remote_url" build InvalidTheory) > "$invalid_log" 2>&1; then
  echo "built a theory with a malformed parent header" >&2
  exit 1
fi
require_grep 'invalid theory parent header' "$invalid_log"
[[ ! -e "$invalid_project/.holbuild/obj/src/InvalidTheory.dat" ]]
[[ -z "$(find "$invalid_cache" -path '*/actions/*/manifest' -print -quit)" ]]
require_no_grep '^PUT /ac/' "$request_log"
