#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
_HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"

# exec-action's worker cache cap, over a cache root of its own (never the
# suite's shared toolchains): fake HOL toolchains, checkpoint families and
# local cache entries, made large with sparse files.

tmpdir=$(make_temp_dir)
background=()
cleanup() {
  cleanup_pids TERM "${lock_pid:-}" "${sweep_pid:-}"
  cleanup_pids KILL ${background[@]+"${background[@]}"}
  cleanup_test_server "$tmpdir" "${server_pid:-}" "$1"
}
trap 'cleanup "$?"' EXIT

HOLBUILD_CACHE="$tmpdir/eviction-race" poly --script "$SCRIPT_DIR/eviction-race.sml" \
  > "$tmpdir/eviction-race.log" 2>&1 || { cat "$tmpdir/eviction-race.log" >&2; exit 1; }

hol=$tmpdir/hol
fakebin=$tmpdir/fakebin
cache=$tmpdir/cache
build_count=$tmpdir/build-count
: > "$build_count"
write_fake_hol "$hol"
rev_idle=$(init_git_repo "$hol")
echo second > "$hol/second.txt"
git -C "$hol" add second.txt
git -C "$hol" commit -q --no-gpg-sign -m second
rev_pinned=$(git -C "$hol" rev-parse HEAD)
write_fake_poly "$fakebin"

unset HOLDIR HOLBUILD_HOLDIR
export HOLBUILD_POLY=$fakebin/poly
export HOLBUILD_POLYC=$fakebin/polyc
export HOLBUILD_TEST_BUILD_COUNT=$build_count
export HOLBUILD_CACHE=$cache

toolchain_project() {
  mkdir -p "$tmpdir/$1"
  cat > "$tmpdir/$1/holproject.toml" <<TOML
[holbuild]
schema = 2
minimum_version = "0.10.0"

[project]
name = "$1"

[dependencies.hol]
git = "$hol"
rev = "$2"
TOML
}

toolchain_entry() {
  (cd "$tmpdir/$1" && "$HOLBUILD_BIN" buildhol) > "$tmpdir/$1.buildhol" 2>&1 ||
    { cat "$tmpdir/$1.buildhol" >&2; exit 1; }
  dirname "$(tail -n 1 "$tmpdir/$1.buildhol")"
}

at() {
  python3 - "$@" <<'PY'
import calendar, os, sys
when = calendar.timegm((int(sys.argv[1]), 1, 1, 0, 0, 0))
for path in sys.argv[2:]:
    os.utime(path, (when, when))
PY
}

sparse() {
  mkdir -p "$(dirname "$1")"
  python3 - "$1" "$2" <<'PY'
import sys
with open(sys.argv[1], "wb") as f:
    f.truncate(int(sys.argv[2]) * 1024 ** 3)
PY
}

if [[ $(uname -s) == Linux ]]; then
  overlap=$tmpdir/manifest-overlap
  old=$overlap/actions/old
  fresh=$overlap/actions/fresh
  blob=$(printf shared | sha256sum | cut -d' ' -f1)
  mkdir -p "$fresh" "$overlap/blobs"
  sparse "$old/weight" 2
  printf 'blob sig %s\n' "$blob" > "$old/manifest"
  at 2000 "$old/manifest"
  lock=$overlap/action-locks/commit.lock
  gate=$tmpdir/commit
  hold_exec_action_lock "$lock" shared "$gate"
  printf shared > "$overlap/blobs/$blob"
  trace=$tmpdir/sweep.trace
  HOLBUILD_CACHE="$overlap" strace -f -qq -e trace=fcntl -P "$lock" -o "$trace" \
    "$HOLBUILD_BIN" exec-action --sweep-only --cache-limit-gb 1 --cache-reserve-gb 0 &
  sweep_pid=$!
  # A sweep without the barrier can finish before the manifest is installed.
  if ! wait_for_exec_action_lock_conflict "$trace" "$sweep_pid" && kill -0 "$sweep_pid" 2>/dev/null; then
    echo "sweep did not try the manifest commit lock" >&2
    exit 1
  fi
  printf 'blob sig %s\n' "$blob" > "$fresh/manifest"
  : > "$gate-release"
  wait "$lock_pid"
  lock_pid=""
  wait "$sweep_pid"
  sweep_pid=""
  [[ ! -e "$old/manifest" && -e "$fresh/manifest" && -e "$overlap/blobs/$blob" ]] ||
    { echo "sweep lost a blob whose manifest commit overlapped inventory" >&2; exit 1; }
fi

toolchain_project idle "$rev_idle"
toolchain_project pinned "$rev_pinned"
entry_idle=$(toolchain_entry idle)
entry_pinned=$(toolchain_entry pinned)
sparse "$entry_idle/weight" 3
sparse "$entry_pinned/weight" 3

# The pinned toolchain is the least recently used, but a holbuild run holds it.
gate=$tmpdir/pinned.gate
event=$tmpdir/pinned.event
mkfifo "$gate"
(cd "$tmpdir/pinned" &&
   exec env HOLBUILD_TEST_FAKE_HOL_EVENT="$event" HOLBUILD_TEST_FAKE_HOL_GATE="$gate" "$HOLBUILD_BIN" run) \
  > "$tmpdir/pinned.log" 2>&1 &
pinned_pid=$!
background+=("$pinned_pid")
for _ in $(seq 1 1000); do [[ -s "$event" ]] && break; sleep 0.01; done
[[ -s "$event" ]] || { echo "holbuild run did not start" >&2; cat "$tmpdir/pinned.log" >&2; exit 1; }
at 2000 "$entry_pinned/last-used"
at 2002 "$entry_idle/last-used"

# Checkpoint families: an old one, and a recent one that stays.
checkpoints=$cache/checkpoints/pkg/src
sparse "$checkpoints/OldScript.deps/key/deps_loaded.save" 1
sparse "$checkpoints/NewScript.deps/key/deps_loaded.save" 1
at 2001 "$checkpoints/OldScript.deps/key/deps_loaded.save"
at 2005 "$checkpoints/NewScript.deps/key/deps_loaded.save"

# Local cache entries: blob1 is shared, so it goes with entry2, its newest
# user. Past 5% of the limit, the entries and an old blob no entry names go,
# but not one that may still be in flight.
blob1=$(printf 1 | sha256sum | cut -d' ' -f1)
blob2=$(printf 2 | sha256sum | cut -d' ' -f1)
orphan=$(printf 3 | sha256sum | cut -d' ' -f1)
sparse "$cache/blobs/$blob1" 1
sparse "$cache/blobs/$blob2" 1
recent_orphan=$(printf 4 | sha256sum | cut -d' ' -f1)
echo orphan > "$cache/blobs/$orphan"
echo recent > "$cache/blobs/$recent_orphan"
at 2000 "$cache/blobs/$orphan"
mark_young() {
  python3 - "$1" <<'PY'
import os, sys, time
when = time.time() - 10
os.utime(sys.argv[1], (when, when))
PY
}
mark_young "$cache/blobs/$recent_orphan"
mkdir -p "$cache/actions/entry1" "$cache/actions/entry2"
printf 'blob sig %s\n' "$blob1" > "$cache/actions/entry1/manifest"
printf 'blob sig %s\nblob dat %s\n' "$blob1" "$blob2" > "$cache/actions/entry2/manifest"
at 2001 "$cache/actions/entry1/manifest"
at 2003 "$cache/actions/entry2/manifest"
mkdir -p "$cache/theory-modules"
printf 'old module\n' > "$cache/theory-modules/old.pmo"
at 1999 "$cache/theory-modules/old.pmo"

# 10 GB in all; a 6 GB cap with a 1 GB reserve leaves room for 5 GB, which
# evicting the heaps but the pinned toolchain reaches; the 2 GB of entries
# and blobs are over 5% of the cap, so they go too.
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"
absent=$(printf absent | sha256sum | cut -d' ' -f1)
set +e
"$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" --result "$tmpdir/result" \
  --cache-limit-gb 6 --cache-reserve-gb 1 > "$tmpdir/exec.log" 2>&1
status=$?
set -e
[[ $status -eq 4 ]] || { echo "exec-action exited $status, wanted 4" >&2; cat "$tmpdir/exec.log" >&2; exit 1; }

printf 'release\n' > "$gate"
wait "$pinned_pid" || { echo "holbuild run failed" >&2; cat "$tmpdir/pinned.log" >&2; exit 1; }
background=()

kept() { [[ -e "$1" ]] || { echo "the cache cap evicted $2" >&2; exit 1; }; }
evicted() { [[ ! -e "$1" ]] || { echo "the cache cap kept $2" >&2; exit 1; }; }
# stamped_within STATE GB WHAT: an eviction re-measured the shared roots,
# rather than leaving no stamp or publishing pre-eviction totals.
stamped_within() {
  python3 - "$1" "$2" "$3" <<'PY'
import pathlib, sys
path, gb, what = sys.argv[1:]
assert pathlib.Path(path).exists(), f"no stamp after {what}"
total = sum(map(int, pathlib.Path(path).read_text().split()[4::2]))
assert total <= int(gb) * 1024 ** 3, f"stamp after {what} holds {total} bytes, over {gb} GiB"
PY
}
kept "$entry_pinned/weight" "a toolchain in use"
evicted "$checkpoints/NewScript.deps" "private checkpoints after the action"
evicted "$entry_idle" "the idle toolchain"
evicted "$checkpoints/OldScript.deps" "an old checkpoint family"
evicted "$cache/actions/entry1" "an old cache entry"
evicted "$cache/actions/entry2" "a cache entry needed to get under the cap"
evicted "$cache/blobs/$blob1" "a blob whose entries were evicted"
evicted "$cache/blobs/$blob2" "a blob whose entry was evicted"
evicted "$cache/blobs/$orphan" "an old unreferenced blob"
kept "$cache/blobs/$recent_orphan" "a young unreferenced blob"
evicted "$cache/theory-modules/old.pmo" "an old compiled theory module"
sweep=$(grep -E '^holbuild: worker cache sweep \(ms\): (wait=[0-9]+ )?walk=[0-9]+ families=[0-9]+ evict=[0-9]+ local_families=[0-9]+ local_evict=[0-9]+ rewalk=[0-9]+; evicted \(families/apparent bytes\):( [a-z]+=[0-9]+/[0-9]+)+; resident \(apparent bytes\): store=[0-9]+ toolchain=[0-9]+ actions=[0-9]+ blobs=[0-9]+ modules=[0-9]+ action_entries=0 blob_entries=1$' \
  "$tmpdir/exec.log") ||
  { echo "no step timing, eviction tally or resident sizes for the sweep" >&2; cat "$tmpdir/exec.log" >&2; exit 1; }
for kind in toolchain checkpoint local module orphan; do
  grep -Eq " $kind=[1-9][0-9]*/[1-9][0-9]*" <<<"$sweep" ||
    { echo "the sweep's tally has no $kind eviction: $sweep" >&2; exit 1; }
done
# The resident sizes are the files' bytes after eviction.
python3 - "$cache" "$sweep" <<'RESIDENT'
import os, re, sys
cache, line = sys.argv[1:]
def files(root):
    return sum(os.lstat(os.path.join(d, f)).st_size for d, _, fs in os.walk(root) for f in fs
               if not os.path.islink(os.path.join(d, f)))
logged = dict(re.findall(r" ([a-z]+)=([0-9]+)", line.split("; resident (apparent bytes):")[1]))
for name, root in [("store", "checkpoint-store"), ("actions", "actions"), ("blobs", "blobs"), ("modules", "theory-modules")]:
    assert int(logged[name]) == files(os.path.join(cache, root)), (name, logged[name], files(os.path.join(cache, root)))
RESIDENT

# Under the cap, the toolchain remains. Private checkpoints are still cleared
# after the action, independently of the cap.
sparse "$checkpoints/OldScript.deps/key/deps_loaded.save" 1
at 2001 "$checkpoints/OldScript.deps/key/deps_loaded.save"
set +e
"$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" --result "$tmpdir/result" \
  --cache-limit-gb 7 --cache-reserve-gb 1 > "$tmpdir/exec2.log" 2>&1
set -e
evicted "$checkpoints/OldScript.deps" "private checkpoints under the cap"
kept "$entry_pinned/weight" "an idle toolchain under the cap"

# Past 5% of the limit, entries and blobs are pruned to 2.5%, here the older
# entry. An evicted entry leaves the blobs a surviving entry still names.
cache2=$tmpdir/cache2
shared=$(printf shared | sha256sum | cut -d' ' -f1)
own=$(printf own | sha256sum | cut -d' ' -f1)
sparse "$cache2/blobs/$shared" 1
sparse "$cache2/blobs/$own" 2
mkdir -p "$cache2/actions/older" "$cache2/actions/newer"
printf 'blob sig %s\nblob dat %s\n' "$shared" "$own" > "$cache2/actions/older/manifest"
printf 'blob sig %s\n' "$shared" > "$cache2/actions/newer/manifest"
at 2001 "$cache2/actions/older/manifest"
at 2002 "$cache2/actions/newer/manifest"
mkdir -p "$cache2/action-locks/ol" "$cache2/action-locks/ne"
: > "$cache2/action-locks/ol/older.lock"
: > "$cache2/action-locks/ne/newer.lock"
set +e
HOLBUILD_CACHE=$cache2 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
  --result "$tmpdir/result" --cache-limit-gb 50 --cache-reserve-gb 0 > "$tmpdir/exec3.log" 2>&1
set -e
evicted "$cache2/actions/older" "the least recently used entry over the cap"
evicted "$cache2/blobs/$own" "a blob only an evicted entry named"
kept "$cache2/actions/newer" "an entry once the prune got under 2.5% of the limit"
kept "$cache2/blobs/$shared" "a blob a surviving entry names"
evicted "$cache2/action-locks/ol/older.lock" "an evicted entry's action lock"
kept "$cache2/action-locks/ne/newer.lock" "a surviving entry's action lock"

# --sweep-only runs the same sweep without an action or a remote cache, for a
# worker waiting for disk space, and exits 0.
cache_sweep=$tmpdir/cache-sweep
sparse "$cache_sweep/blobs/$own" 1
sparse "$cache_sweep/checkpoints/OldScript.deps/key/deps_loaded.save" 1
mkdir -p "$cache_sweep/actions/older" "$cache_sweep/actions/newer"
printf 'blob dat %s\n' "$own" > "$cache_sweep/actions/older/manifest"
printf 'blob sig %s\n' "$shared" > "$cache_sweep/actions/newer/manifest"
at 2001 "$cache_sweep/actions/older/manifest"
at 2002 "$cache_sweep/checkpoints/OldScript.deps/key/deps_loaded.save"
at 2003 "$cache_sweep/actions/newer/manifest"
HOLBUILD_CACHE=$cache_sweep "$HOLBUILD_BIN" exec-action --sweep-only --cache-limit-gb 1 --cache-reserve-gb 0 \
  > "$tmpdir/sweep-only.log" 2>&1 || { cat "$tmpdir/sweep-only.log" >&2; exit 1; }
evicted "$cache_sweep/actions/older" "the least recently used entry over the cap"
evicted "$cache_sweep/blobs/$own" "a blob only an evicted entry named"
evicted "$cache_sweep/checkpoints/OldScript.deps" "an old checkpoint family"
kept "$cache_sweep/actions/newer" "an entry once the cache fits"

cache_blocked=$tmpdir/cache-blocked-commit
mkdir -p "$cache_blocked/action-locks/commit.lock" "$cache_blocked/actions/older"
sparse "$cache_blocked/checkpoints/OldScript.deps/key/deps_loaded.save" 2
sparse "$cache_blocked/blobs/$own" 1
printf 'blob dat %s\n' "$own" > "$cache_blocked/actions/older/manifest"
at 2001 "$cache_blocked/actions/older/manifest"
at 2002 "$cache_blocked/checkpoints/OldScript.deps/key/deps_loaded.save"
HOLBUILD_CACHE=$cache_blocked "$HOLBUILD_BIN" exec-action --sweep-only --cache-limit-gb 1 --cache-reserve-gb 0 \
  > "$tmpdir/blocked-commit.log" 2>&1 || { cat "$tmpdir/blocked-commit.log" >&2; exit 1; }
evicted "$cache_blocked/checkpoints/OldScript.deps" "a checkpoint family with the commit lock unavailable"
kept "$cache_blocked/actions/older" "an action when the sweep could not start action inventory"

if HOLBUILD_CACHE=$cache_sweep "$HOLBUILD_BIN" exec-action --sweep-only "$absent" --cache-limit-gb 1 \
     > "$tmpdir/sweep-only-spec.log" 2>&1; then
  echo "--sweep-only ran with a SPEC" >&2; exit 1
fi
grep -q 'takes no SPEC-SHA256' "$tmpdir/sweep-only-spec.log" ||
  { cat "$tmpdir/sweep-only-spec.log" >&2; exit 1; }

# Young unpublished blobs are last even when a newer manifest can free space.
cache3=$tmpdir/cache3
young=$(printf young | sha256sum | cut -d' ' -f1)
referenced=$(printf referenced | sha256sum | cut -d' ' -f1)
sparse "$cache3/blobs/$young" 1
sparse "$cache3/blobs/$referenced" 2
mkdir -p "$cache3/actions/newer"
printf 'blob dat %s\n' "$referenced" > "$cache3/actions/newer/manifest"
at 2000 "$cache3/actions/newer/manifest"
mark_young "$cache3/blobs/$young"
set +e
HOLBUILD_CACHE=$cache3 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
  --result "$tmpdir/result" --cache-limit-gb 2 --cache-reserve-gb 0 > "$tmpdir/young.log" 2>&1
set -e
kept "$cache3/blobs/$young" "an in-flight orphan while another family could free space"
evicted "$cache3/actions/newer" "a published family before a young orphan"
# Grace never overrides the requested target. Without the last run's
# measurement, which the new reserve would reuse until it expires.
rm "$cache3/locks/worker-cache-cap-v3.state"
set +e
HOLBUILD_CACHE=$cache3 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
  --result "$tmpdir/result" --cache-limit-gb 1 --cache-reserve-gb 1 > "$tmpdir/grace.log" 2>&1
set -e
evicted "$cache3/blobs/$young" "a young orphan when nothing else could reach the target"

# Over the cap with a heap and a small entry, the heap goes and the entry
# stays unread, so no cone record on the host is invalidated.
cache11=$tmpdir/cache11
sparse "$cache11/checkpoint-store/family/heap" 2
mkdir -p "$cache11/actions/small"
printf 'blob sig %s\n' "$shared" > "$cache11/actions/small/manifest"
generation=$cache11/action-locks/manifests.generation
set +e
HOLBUILD_CACHE=$cache11 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
  --result "$tmpdir/result" --cache-limit-gb 1 --cache-reserve-gb 0 > "$tmpdir/heaps-first.log" 2>&1
set -e
evicted "$cache11/checkpoint-store/family" "a heap over the cap"
kept "$cache11/actions/small" "a small entry while evicting a heap met the cap"
[[ ! -e "$generation" ]] || { echo "evicting a heap bumped the manifest generation" >&2; exit 1; }
grep -E '^holbuild: worker cache sweep \(ms\): (wait=[0-9]+ )?walk=[0-9]+ families=[0-9]+ evict=[0-9]+ rewalk=[0-9]+;' \
  "$tmpdir/heaps-first.log" > /dev/null ||
  { echo "the sweep read the cache entries to evict a heap" >&2; cat "$tmpdir/heaps-first.log" >&2; exit 1; }

# A store alias inside the actions tree changes both measured roots.
overlap_cache=$tmpdir/overlap-cache
mkdir -p "$overlap_cache/actions/store/family"
truncate -s 768M "$overlap_cache/actions/store/family/heap"
ln -s actions/store "$overlap_cache/checkpoint-store"
HOLBUILD_CACHE=$overlap_cache "$HOLBUILD_BIN" exec-action --sweep-only \
  --cache-limit-gb 32 --cache-reserve-gb 31 --cache-min-free-gb 0 > "$tmpdir/overlap.log" 2>&1
evicted "$overlap_cache/actions/store/family" "the store family within the actions tree"
require_no_grep 'local_families=' "$tmpdir/overlap.log"
require_grep 'rewalk=[0-9]*; evicted (families/apparent bytes): store=1/[0-9]*; resident (apparent bytes): store=0 toolchain=0 actions=0 blobs=0 modules=0 action_entries=1 blob_entries=0$' \
  "$tmpdir/overlap.log"

# A prune takes unmarked entries before those a cone marked within a day
# depends on, and keeps the cone's bundle; a mark older than a day goes.
cache12=$tmpdir/cache12
bundle_text="dep theory t live/Live live"
bundle=$(printf '%s\n' "$bundle_text" | sha256sum | cut -d' ' -f1)
mkdir -p "$cache12/blobs" "$cache12/actions/live" "$cache12/actions/other" "$cache12/action-locks/cone-deps"
printf '%s\n' "$bundle_text" > "$cache12/blobs/$bundle"
live_blob=$(printf live | sha256sum | cut -d' ' -f1)
other_blob=$(printf other | sha256sum | cut -d' ' -f1)
stale_blob=$(printf stale | sha256sum | cut -d' ' -f1)
sparse "$cache12/blobs/$live_blob" 1
sparse "$cache12/blobs/$other_blob" 1
sparse "$cache12/blobs/$stale_blob" 1
sparse "$cache12/checkpoint-store/family/heap" 1
printf 'blob dat %s\n' "$live_blob" > "$cache12/actions/live/manifest"
printf 'blob dat %s\n' "$other_blob" > "$cache12/actions/other/manifest"
: > "$cache12/action-locks/cone-deps/$bundle"
: > "$cache12/action-locks/cone-deps/$stale_blob"
at 2000 "$cache12/blobs/$bundle" "$cache12/action-locks/cone-deps/$stale_blob"
at 2001 "$cache12/actions/live/manifest"
at 2002 "$cache12/actions/other/manifest"
at 2003 "$cache12/blobs/$stale_blob"
set +e
HOLBUILD_CACHE=$cache12 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
  --result "$tmpdir/result" --cache-limit-gb 50 --cache-reserve-gb 0 > "$tmpdir/prune.log" 2>&1
set -e
evicted "$cache12/blobs/$stale_blob" "an old unreferenced blob in a prune"
evicted "$cache12/actions/other" "an unmarked entry in a prune"
kept "$cache12/actions/live" "an entry a marked cone depends on, once the prune got under 2.5%"
kept "$cache12/blobs/$bundle" "a marked cone's bundle"
kept "$cache12/checkpoint-store/family/heap" "a heap within the target in a prune"
evicted "$cache12/action-locks/cone-deps/$stale_blob" "a cone mark older than a day"

# A sweep that can evict nothing below an unreachable floor still says so and
# marks its stamp, without measuring again.
cache13=$tmpdir/cache13
mkdir -p "$cache13"
set +e
HOLBUILD_CACHE=$cache13 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
  --result "$tmpdir/result" --cache-limit-gb 1 --cache-reserve-gb 0 --cache-min-free-gb 1000000 \
  > "$tmpdir/nothing.log" 2>&1
set -e
grep -q 'stays under the 1000000.0 GB free-space floor' "$tmpdir/nothing.log" ||
  { echo "no floor warning from a sweep that evicted nothing" >&2; cat "$tmpdir/nothing.log" >&2; exit 1; }
! grep -q 'rewalk=' "$tmpdir/nothing.log" ||
  { echo "a sweep that evicted nothing measured again" >&2; exit 1; }
assert_floor_handled() {
  python3 - "$1/locks/worker-cache-cap-v3.state" <<'PY'
import pathlib, sys
floor = pathlib.Path(sys.argv[1]).read_text().split()[2]
assert floor == "floor-handled", floor
PY
}
assert_floor_handled "$cache13"

# Reuse a recent shared measurement within the current target.
cache4=$tmpdir/cache4
sparse "$cache4/checkpoint-store/first/heap" 1
sweep4() {
  local status=0
  HOLBUILD_CACHE=$cache4 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
    --result "$tmpdir/result" --cache-limit-gb "$1" --cache-reserve-gb "$2" \
    > "$tmpdir/stamp.log" 2>&1 || status=$?
  [[ $status -eq 4 ]] || { cat "$tmpdir/stamp.log" >&2; exit 1; }
}
sweep4 100 1
state=$cache4/locks/worker-cache-cap-v3.state
[[ -s "$state" ]] || { echo "no shared sweep measurement" >&2; exit 1; }
cp "$state" "$tmpdir/first-state"
sparse "$cache4/blobs/second" 1
sweep4 100 1
cmp "$state" "$tmpdir/first-state" || { echo "fresh roomy measurement was not reused" >&2; exit 1; }
# After its result an action refreshes a stamp past half its life, without
# waiting for gc.lock, so that busy hosts keep it fresh.
python3 - "$state" <<'AGE'
import sys, time
lines = open(sys.argv[1]).read().splitlines()
lines[1] = str(time.time_ns() - 40 * 10**9)
open(sys.argv[1], "w").write("\n".join(lines) + "\n")
AGE
cp "$state" "$tmpdir/aged-state"
sweep4 100 1
! cmp -s "$state" "$tmpdir/aged-state" || { echo "a stamp past half its life was not refreshed" >&2; exit 1; }
python3 - "$state" "$tmpdir/aged-state" <<'NEWER'
import sys
new, old = (int(open(p).read().splitlines()[1]) for p in sys.argv[1:])
sys.exit(0 if new > old else "the refreshed stamp is not newer")
NEWER
cp "$state" "$tmpdir/aged-state"
python3 - "$state" <<'AGE'
import sys, time
lines = open(sys.argv[1]).read().splitlines()
lines[1] = str(time.time_ns() - 40 * 10**9)
open(sys.argv[1], "w").write("\n".join(lines) + "\n")
AGE
cp "$state" "$tmpdir/aged-state"
python3 - "$cache4/locks/gc.lock" "$tmpdir/hold.ready" <<'HOLD' &
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o644)
fcntl.lockf(fd, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
time.sleep(30)
HOLD
holder=$!
for _ in $(seq 100); do [[ -e "$tmpdir/hold.ready" ]] && break; sleep 0.1; done
started=$(date +%s)
sweep4 100 1
(( $(date +%s) - started < 20 )) || { echo "the refresh waited for gc.lock" >&2; exit 1; }
kill "$holder"; wait "$holder" 2>/dev/null || true
cmp "$state" "$tmpdir/aged-state" || { echo "the refresh scanned while gc.lock was held" >&2; exit 1; }
# A small cap reuses a fresh measurement too, as a 50 GB worker cap does:
# its reserve absorbs growth until the stamp expires.
stamp_age() {
  python3 - "$state" "$1" <<'AGE'
import sys, time
lines = open(sys.argv[1]).read().splitlines()
lines[1] = str(time.time_ns() - int(sys.argv[2]) * 10**9)
open(sys.argv[1], "w").write("\n".join(lines) + "\n")
AGE
}
stamp_age 0
cp "$state" "$tmpdir/small-state"
mkdir -p "$cache4/checkpoint-store/family/nested"
sparse "$cache4/checkpoint-store/family/nested/heap" 1
sweep4 50 44
cmp "$state" "$tmpdir/small-state" || { echo "small cap repeated a fresh shared scan" >&2; exit 1; }
# Once the stamp expires, the scan counts apparent bytes, including nested
# sparse growth.
stamp_age 61
sweep4 50 44
python3 - "$state" <<'BYTES'
import pathlib, sys
assert sum(map(int, pathlib.Path(sys.argv[1]).read_text().split()[4::2])) >= 3 * 1024 ** 3
BYTES
# Private checkpoint bytes count towards the limit, so old shared data is
# evicted; the private checkpoint itself is cleared after the action anyway.
at 2000 "$cache4/checkpoint-store/first"
sparse "$cache4/checkpoints/pkg/PrivateScript.deps/key/deps_loaded.save" 98
sweep4 100 1
stamped_within "$state" 2 "private checkpoint growth caused eviction"
evicted "$cache4/checkpoint-store/first" "old shared data before a new private checkpoint"
evicted "$cache4/checkpoints/pkg/PrivateScript.deps" "private checkpoints after the action"
sparse "$cache4/checkpoint-store/first/heap" 1
sparse "$cache4/checkpoint-store/family/nested/heap" 1
sweep4 100 1
# Expired, future-dated and malformed state must all fall back to a scan.
for measured in 0 999999999999999999999999 broken; do
  python3 - "$state" "$measured" <<'STAMP'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
lines = path.read_text().splitlines()
lines[1] = sys.argv[2]
path.write_text("\n".join(lines) + "\n")
STAMP
  cp "$state" "$tmpdir/invalid-state"
  sweep4 200 1
  ! cmp -s "$state" "$tmpdir/invalid-state" || { echo "invalid measurement reused" >&2; exit 1; }
done

# Distinct container roots coordinate through host-shared locks/. A waiter
# rechecks the stamp after locking, so a sibling's scan satisfies it.
cache5=$tmpdir/cache5
mkdir -p "$cache5"
for shared_dir in locks checkpoint-store hol-toolchains actions blobs; do
  ln -s "$cache4/$shared_dir" "$cache5/$shared_dir"
done
python3 - "$state" <<'EXPIRE'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
lines = path.read_text().splitlines()
lines[1] = "0"
path.write_text("\n".join(lines) + "\n")
EXPIRE
python3 - "$HOLBUILD_BIN" "$cache5" "$state" "$remote_url" "$absent" "$tmpdir" <<'LOCK'
import fcntl, os, pathlib, subprocess, sys, time
binary, cache, state, remote, absent, tmp = sys.argv[1:]
with open(pathlib.Path(state).parent / "gc.lock", "a") as lock:
    fcntl.lockf(lock, fcntl.LOCK_EX)
    with open(pathlib.Path(tmp) / "waiter.log", "w") as log:
        child = subprocess.Popen(
            [binary, "--remote-cache", remote, "exec-action", absent,
             "--result", str(pathlib.Path(tmp) / "waiter-result"),
             "--cache-limit-gb", "100", "--cache-reserve-gb", "1"],
            env={**os.environ, "HOLBUILD_CACHE": cache}, stdout=log, stderr=log)
        try:
            try:
                child.wait(timeout=1)
            except subprocess.TimeoutExpired:
                pass
            else:
                raise AssertionError("sweep did not wait on the host-shared lock")
            lines = pathlib.Path(state).read_text().splitlines()
            lines[1] = str(time.time_ns())
            fresh = "\n".join(lines) + "\n"
            pathlib.Path(state).write_text(fresh)
            fcntl.lockf(lock, fcntl.LOCK_UN)
            assert child.wait(timeout=30) == 4
            assert pathlib.Path(state).read_text() == fresh, "waiter repeated sibling's scan"
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
LOCK

# A sibling's shared stamp must not omit modules in a store of this
# container's own: a store not shared with the host's is measured live.
cp "$state" "$tmpdir/pre-module-state"
# Stamp an old 10 GB store family, so that the module takes the stamp past
# the limit while evicting the family alone gets back under the target.
sparse "$cache4/checkpoint-store/first/heap" 10
at 2000 "$cache4/checkpoint-store/first"
rm "$state"
sweep4 200 1
sparse "$cache5/theory-modules/large.pmo" 90
set +e
HOLBUILD_CACHE=$cache5 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
  --result "$tmpdir/result" --cache-limit-gb 100 --cache-reserve-gb 1 > "$tmpdir/modules.log" 2>&1
set -e
# The stamp re-measured after eviction; its module root is this container's
# own store, which a sibling with another store measures live.
python3 - "$state" <<'OWN'
import pathlib, sys
sizes = list(map(int, pathlib.Path(sys.argv[1]).read_text().split()[4::2]))
assert sum(sizes[:4]) <= 2 * 1024 ** 3, f"the stamp after eviction holds {sizes[:4]} shared bytes"
assert sizes[4] >= 90 * 1024 ** 3, f"the stamp's module root holds {sizes[4]} bytes, not this container's"
OWN
evicted "$cache4/checkpoint-store/first" "old shared data before a new private module"
kept "$cache5/theory-modules/large.pmo" "private modules under the target"
rm "$cache5/theory-modules/large.pmo"
sparse "$cache4/checkpoint-store/first/heap" 1
# Refresh through the aliases, preserving coverage of their apparent bytes.
python3 - "$state" <<'EXPIRE'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
lines = path.read_text().splitlines()
lines[1] = "0"
path.write_text("\n".join(lines) + "\n")
EXPIRE
set +e
HOLBUILD_CACHE=$cache5 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
  --result "$tmpdir/result" --cache-limit-gb 100 --cache-reserve-gb 1 > "$tmpdir/modules-refresh.log" 2>&1
set -e
python3 - "$state" <<'ALIASES'
import pathlib, sys
assert sum(map(int, pathlib.Path(sys.argv[1]).read_text().split()[4::2])) >= 3 * 1024 ** 3
ALIASES

# Partial sharing on the same filesystem: differing roots are measured live,
# while matching roots reuse their bytes without rewriting the shared stamp.
cache6=$tmpdir/cache6
mkdir -p "$cache6"
ln -s "$cache4/locks" "$cache6/locks"
sparse "$cache6/blobs/private" 1
cp "$state" "$tmpdir/pre-partial-state"
set +e
HOLBUILD_CACHE=$cache6 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
  --result "$tmpdir/result" --cache-limit-gb 100 --cache-reserve-gb 1 > "$tmpdir/partial.log" 2>&1
set -e
cmp "$state" "$tmpdir/pre-partial-state" || { echo "partial sharing thrashed the stamp" >&2; exit 1; }
# Growing a differing private root over the limit must force eviction.
sparse "$cache6/blobs/private" 101
set +e
HOLBUILD_CACHE=$cache6 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
  --result "$tmpdir/result" --cache-limit-gb 100 --cache-reserve-gb 1 > "$tmpdir/partial-large.log" 2>&1
set -e
stamped_within "$state" 99 "a differing private root exceeded the limit"
evicted "$cache6/blobs/private" "the differing private root over the limit"
# The next action reuses the post-eviction stamp instead of scanning again.
cp "$state" "$tmpdir/post-eviction-state"
set +e
HOLBUILD_CACHE=$cache6 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
  --result "$tmpdir/result" --cache-limit-gb 100 --cache-reserve-gb 1 > "$tmpdir/post-eviction.log" 2>&1
set -e
cmp "$state" "$tmpdir/post-eviction-state" || { echo "the action after an eviction scanned again" >&2; exit 1; }
# Seed a reusable stamp, then perform a separate small-cap eviction.
sparse "$cache6/blobs/private" 2
set +e
HOLBUILD_CACHE=$cache6 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
  --result "$tmpdir/result" --cache-limit-gb 100 --cache-reserve-gb 1 > "$tmpdir/partial-refresh.log" 2>&1
set -e
[[ -s "$state" ]] || { echo "no refreshed shared measurement" >&2; exit 1; }
# A real eviction must re-measure, rather than publish pre-eviction totals.
set +e
HOLBUILD_CACHE=$cache6 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
  --result "$tmpdir/result" --cache-limit-gb 1 --cache-reserve-gb 0 > "$tmpdir/invalidate.log" 2>&1
set -e
stamped_within "$state" 1 "a small-cap eviction"
evicted "$cache6/blobs/private" "a private blob over the cap"

# Existing caches may still have the old directory-shaped GC lock.
cache7=$tmpdir/cache7
mkdir -p "$cache7/locks/gc.lock"
sparse "$cache7/blobs/old" 2
set +e
HOLBUILD_CACHE=$cache7 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
  --result "$tmpdir/result" --cache-limit-gb 1 --cache-reserve-gb 0 > "$tmpdir/legacy-lock.log" 2>&1
set -e
[[ -f "$cache7/locks/gc.lock" ]] || { echo "legacy GC lock directory not migrated" >&2; exit 1; }
evicted "$cache7/blobs/old" "an oversized blob with a legacy GC lock"

# GC may remove private modules while a cap sweep waits for its shared lock.
cache8=$tmpdir/cache8
sparse "$cache8/theory-modules/removed.pmo" 3
sparse "$cache8/checkpoint-store/keep/heap" 1
mkdir -p "$cache8/locks"
python3 - "$HOLBUILD_BIN" "$cache8" "$remote_url" "$absent" "$tmpdir" <<'PRIVATE'
import fcntl, os, pathlib, subprocess, sys
binary, cache, remote, absent, tmp = sys.argv[1:]
with open(pathlib.Path(cache) / "locks/gc.lock", "a") as lock:
    fcntl.lockf(lock, fcntl.LOCK_EX)
    with open(pathlib.Path(tmp) / "private-wait.log", "w") as log:
        child = subprocess.Popen(
            [binary, "--remote-cache", remote, "exec-action", absent,
             "--result", str(pathlib.Path(tmp) / "private-result"),
             "--cache-limit-gb", "2", "--cache-reserve-gb", "0"],
            env={**os.environ, "HOLBUILD_CACHE": cache}, stdout=log, stderr=log)
        try:
            try:
                child.wait(timeout=1)
            except subprocess.TimeoutExpired:
                pass
            else:
                raise AssertionError("sweep did not wait for GC")
            (pathlib.Path(cache) / "theory-modules/removed.pmo").unlink()
            fcntl.lockf(lock, fcntl.LOCK_UN)
            assert child.wait(timeout=30) == 4
            assert (pathlib.Path(cache) / "checkpoint-store/keep").exists(), "stale private bytes caused eviction"
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
PRIVATE

# A linked toolchain cache is owned elsewhere. Neither its entries nor its
# trash count towards this worker's cap, and the sweep must leave both alone.
cache9=$tmpdir/cache9
external=$tmpdir/external-toolchains
mkdir -p "$cache9" "$external/.trash/retired"
mv "$entry_pinned" "$external/$(basename "$entry_pinned")"
external_entry=$external/$(basename "$entry_pinned")
sparse "$external/.trash/retired/weight" 3
ln -s "$external" "$cache9/hol-toolchains"
printf owned > "$cache9/own-sentinel"
set +e
HOLBUILD_CACHE=$cache9 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
  --result "$tmpdir/result" --cache-limit-gb 1 --cache-reserve-gb 0 > "$tmpdir/linked.log" 2>&1
status=$?
set -e
[[ $status -eq 4 ]] || { cat "$tmpdir/linked.log" >&2; exit 1; }
kept "$external_entry/weight" "an external toolchain through a symlink"
kept "$external/.trash/retired/weight" "external toolchain trash through a symlink"
if grep -q 'over the .*cap' "$tmpdir/linked.log"; then
  echo 'external toolchains were counted towards the worker cap' >&2
  exit 1
fi

# An error outside the action, here no remote cache, is an infrastructure
# failure (exit 3), never the final exit 1.
set +e
env -u HOLBUILD_REMOTE_CACHE_URL "$HOLBUILD_BIN" exec-action "$absent" --cache-limit-gb 7 \
  > "$tmpdir/exec4.log" 2>&1
status=$?
set -e
[[ $status -eq 3 ]] || { echo "exec-action without a remote exited $status, wanted 3" >&2; cat "$tmpdir/exec4.log" >&2; exit 1; }

# Mature caches between the old extra-cushion ceiling and the eviction target
# must reuse a fresh scan without dropping any retained data.
sweep_mature() {
  local status=0
  HOLBUILD_CACHE=$mature_cache "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
    --result "$tmpdir/mature-result" --cache-limit-gb "$1" --cache-reserve-gb "$2" \
    > "$tmpdir/mature.log" 2>&1 || status=$?
  [[ $status -eq 4 ]] || { cat "$tmpdir/mature.log" >&2; exit 1; }
}
for limits in "50 5 40" "100 10 89" "400 40 359"; do
  read -r limit reserve bytes <<< "$limits"
  mature_cache=$tmpdir/mature-$limit
  sparse "$mature_cache/checkpoint-store/family/heap" "$bytes"
  sweep_mature "$limit" "$reserve"
  mature_state=$mature_cache/locks/worker-cache-cap-v3.state
  cp "$mature_state" "$tmpdir/mature-state"
  sweep_mature "$limit" "$reserve"
  cmp "$mature_state" "$tmpdir/mature-state" || { echo "mature cache repeated a shared scan" >&2; exit 1; }
  kept "$mature_cache/checkpoint-store/family/heap" "mature cached data under the target"
  # Growth past the target but within the limit reuses the fresh scan: the
  # reserve absorbs it until a refresh evicts, so actions don't queue on gc.lock.
  sparse "$mature_cache/checkpoints/pkg/Grown.deps/key/deps_loaded.save" $((reserve / 2))
  sweep_mature "$limit" "$reserve"
  cmp "$mature_state" "$tmpdir/mature-state" || { echo "growth within the limit repeated a shared scan" >&2; exit 1; }
  kept "$mature_cache/checkpoint-store/family/heap" "mature cached data within the limit"
  # An explicit zero reserve cannot safely reuse even a large cache's estimate.
  sweep_mature "$limit" 0
  ! cmp -s "$mature_state" "$tmpdir/mature-state" || { echo "zero-reserve cache reused a measurement" >&2; exit 1; }
done

# An evicting sweep publishes its fresh walk before eviction, which can
# outlast the stamp's life, so a sibling within the limit reuses it rather
# than waiting on gc.lock. A FIFO manifest pauses the sweep as it reads the
# cache entries to evict, here in a prune of blobs past 5% of the limit
# while the heaps are within the target. The sibling has its own container root, as on a
# host, so it doesn't wait on the evictor's action-root lock.
evicting=$tmpdir/evicting
sparse "$evicting/checkpoint-store/family/heap" 83
sparse "$evicting/blobs/old" 6
mkdir -p "$evicting/actions/held"
mkfifo "$evicting/actions/held/manifest"
at 2010 "$evicting/checkpoint-store/family/heap"
at 2000 "$evicting/blobs/old"
mkdir -p "$evicting/locks" "$evicting/hol-toolchains" "$tmpdir/evicting-sibling"
for shared_dir in locks checkpoint-store hol-toolchains actions blobs; do
  ln -s "$evicting/$shared_dir" "$tmpdir/evicting-sibling/$shared_dir"
done
python3 - "$HOLBUILD_BIN" "$evicting" "$tmpdir/evicting-sibling" "$remote_url" "$absent" "$tmpdir" <<'EVICTING'
import os, pathlib, subprocess, sys, time
binary, cache, sibling, remote, absent, tmp = sys.argv[1:]
cache = pathlib.Path(cache)
state = cache / "locks/worker-cache-cap-v3.state"
gib = 1024 ** 3
def sweep(name, root=cache):
    return ([binary, "--remote-cache", remote, "exec-action", absent,
             "--result", str(pathlib.Path(tmp) / f"{name}-result"),
             "--cache-limit-gb", "100", "--cache-reserve-gb", "10"],
            {**os.environ, "HOLBUILD_CACHE": str(root)})
def stamp():
    measured, _floor, *entries = state.read_text().split()[1:]
    return int(measured), sum(map(int, entries[1::2]))
argv, env = sweep("evicting")
with open(pathlib.Path(tmp) / "evicting.log", "w") as log:
    evictor = subprocess.Popen(argv, env=env, stdout=log, stderr=log)
try:
    for _ in range(200):
        if state.exists() or evictor.poll() is not None:
            break
        time.sleep(0.1)
    assert evictor.poll() is None, "the sweep did not pause reading the held manifest"
    assert state.exists(), "the evicting sweep published no stamp before evicting"
    measured, total = stamp()
    assert time.time_ns() - measured < 60 * 10**9, "the stamp published before eviction is stale"
    assert total >= 89 * gib, f"the stamp published before eviction holds {total} bytes, not the walk"
    argv, env = sweep("sibling", sibling)
    with open(pathlib.Path(tmp) / "sibling.log", "w") as log:
        try:
            status = subprocess.run(argv, env=env, stdout=log, stderr=log, timeout=20).returncode
        except subprocess.TimeoutExpired:
            raise AssertionError("a sibling within the limit waited on the evicting sweep")
    assert status == 4, f"the sibling exited {status}"
    os.close(os.open(cache / "actions/held/manifest", os.O_WRONLY))
    assert evictor.wait(timeout=60) == 4
finally:
    if evictor.poll() is None:
        evictor.kill()
        evictor.wait()
assert not (cache / "blobs/old").exists(), "the prune kept an old blob past 5% of the limit"
assert (cache / "checkpoint-store/family/heap").exists(), "the prune evicted a heap within the target"
assert stamp()[1] <= 85 * gib, "the stamp after eviction still holds the pre-eviction walk"
EVICTING

# The host-shared theory-modules store is the stamp's fifth root, in a stamp
# file of its own: releases before it keep theirs in worker-cache-cap.state.
cache10=$tmpdir/cache10
sparse "$cache10/theory-modules/shared.pmo" 2
mkdir -p "$cache10/locks"
printf 'holbuild-worker-cache-cap-v2\n0\n' > "$cache10/locks/worker-cache-cap.state"
cp "$cache10/locks/worker-cache-cap.state" "$tmpdir/v2-state"
sweep10() {
  local status=0
  HOLBUILD_CACHE=$cache10 "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
    --result "$tmpdir/result" --cache-limit-gb "$1" --cache-reserve-gb 10 "${@:2}" \
    > "$tmpdir/floor.log" 2>&1 || status=$?
  [[ $status -eq 4 ]] || { cat "$tmpdir/floor.log" >&2; exit 1; }
}
sweep10 1000
cmp "$cache10/locks/worker-cache-cap.state" "$tmpdir/v2-state" ||
  { echo "the sweep rewrote an older release's stamp" >&2; exit 1; }
python3 - "$cache10/locks/worker-cache-cap-v3.state" <<'MODULES'
import pathlib, sys
header, measured, floor, *entries = pathlib.Path(sys.argv[1]).read_text().split()
assert (header, floor) == ("holbuild-worker-cache-cap-v3", "floor-ok"), (header, floor)
assert len(entries) == 10, f"the stamp has {len(entries) // 2} roots, not 5"
assert int(entries[-1]) >= 2 * 1024 ** 3, "the stamp leaves out the theory-modules store"
MODULES

# Free-space floor. A family whose bytes stay allocated after it goes (a
# heap a checkpoint tree still links, here a sparse file) doesn't count
# toward it: statvfs says when the disk is back over the floor. The real
# family takes 2 GiB of the disk the cache is on; the floor is under 1 GiB
# over what's free with it, so evicting it is enough, with the rest as room
# for other writers on the disk.
rm -rf "$cache10/theory-modules"
mkdir -p "$cache10/checkpoint-store/2002"
python3 - "$cache10/checkpoint-store/2002/heap" <<'REAL'
import os, sys
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT, 0o644)
os.posix_fallocate(fd, 0, 2 * 1024 ** 3)
os.close(fd)
REAL
disk() {
  python3 - "$cache10" <<'DISK'
import os, sys
s = os.statvfs(sys.argv[1])
gib = 1024 ** 3
free = s.f_bavail * s.f_frsize
buffer = 8 * gib
# Sparse families each larger than what the sweep must evict for the floor
# plus its buffer, with 64 GiB to spare.
floor = free // gib + 1
print(floor, (floor * gib + buffer - free) // gib + 64)
DISK
}
read -r floor family <<< "$(disk)"
for year in 2001 2003; do
  sparse "$cache10/checkpoint-store/$year/heap" "$family"
done
at 2001 "$cache10/checkpoint-store/2001"
at 2002 "$cache10/checkpoint-store/2002"
at 2003 "$cache10/checkpoint-store/2003"
limit=$((family * 2 + 100))
# A fresh stamp without the floor is no reason to skip a sweep below it.
sweep10 "$limit"
cp "$cache10/locks/worker-cache-cap-v3.state" "$tmpdir/floor-ok-state"
sweep10 "$limit" --cache-min-free-gb "$floor"
! cmp -s "$cache10/locks/worker-cache-cap-v3.state" "$tmpdir/floor-ok-state" ||
  { echo "a stamp without the floor was reused below it" >&2; exit 1; }
evicted "$cache10/checkpoint-store/2001" "the oldest family below the free-space floor"
evicted "$cache10/checkpoint-store/2002" "the family that frees the disk when the evicted bytes freed none"
kept "$cache10/checkpoint-store/2003" "a family once statvfs said the floor was met"
! grep -q 'free-space floor' "$tmpdir/floor.log" ||
  { echo "a warning that a floor the sweep met stays unmet" >&2; cat "$tmpdir/floor.log" >&2; exit 1; }

# A disk that evicting everything can't bring over the floor: the sweep says
# so in its stamp, and siblings neither sweep again nor wait on gc.lock for it
# while the stamp is fresh.
sweep10 "$limit" --cache-min-free-gb 1000000
evicted "$cache10/checkpoint-store/2003" "an evictable family below an unreachable floor"
grep -q 'stays under the 1000000.0 GB free-space floor' "$tmpdir/floor.log" ||
  { echo "no warning that the floor stays unmet" >&2; cat "$tmpdir/floor.log" >&2; exit 1; }
assert_floor_handled "$cache10"
cp "$cache10/locks/worker-cache-cap-v3.state" "$tmpdir/handled-state"
sparse "$cache10/checkpoint-store/2004/heap" 1
at 2004 "$cache10/checkpoint-store/2004"
python3 - "$HOLBUILD_BIN" "$cache10" "$remote_url" "$absent" "$tmpdir" "$limit" <<'CONVOY'
import fcntl, os, pathlib, subprocess, sys
binary, cache, remote, absent, tmp, limit = sys.argv[1:]
with open(pathlib.Path(cache) / "locks/gc.lock", "a") as lock:
    fcntl.lockf(lock, fcntl.LOCK_EX)
    with open(pathlib.Path(tmp) / "convoy.log", "w") as log:
        try:
            status = subprocess.run(
                [binary, "--remote-cache", remote, "exec-action", absent,
                 "--result", str(pathlib.Path(tmp) / "convoy-result"), "--cache-limit-gb", limit,
                 "--cache-reserve-gb", "10", "--cache-min-free-gb", "1000000"],
                env={**os.environ, "HOLBUILD_CACHE": cache}, stdout=log, stderr=log, timeout=20).returncode
        except subprocess.TimeoutExpired:
            raise AssertionError("a sibling waited on gc.lock below a floor already handled")
    assert status == 4, f"the sibling exited {status}"
CONVOY
cmp "$cache10/locks/worker-cache-cap-v3.state" "$tmpdir/handled-state" ||
  { echo "a sibling swept again below a floor already handled" >&2; exit 1; }
kept "$cache10/checkpoint-store/2004" "a family while the floor was already handled"

completion_cache=$tmpdir/completion-cache
completion_family=$completion_cache/checkpoint-store/completed-proofs.lease/script
sparse "$completion_family/marker" 2
HOLBUILD_CACHE=$completion_cache "$HOLBUILD_BIN" exec-action --sweep-only \
  --cache-limit-gb 1 --cache-reserve-gb 0 --cache-min-free-gb 0 > "$tmpdir/completion-sweep.log" 2>&1
if [[ -e $completion_family ]]; then
  echo "the dedicated sweep left the completion store over its limit" >&2
  cat "$tmpdir/completion-sweep.log" >&2
  exit 1
fi

sparse "$completion_family/marker" 2
status=0
HOLBUILD_CACHE=$completion_cache "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$absent" \
  --result "$tmpdir/result" --cache-limit-gb 10 --cache-reserve-gb 1 --cache-min-free-gb 1000000 \
  > "$tmpdir/completion-action.log" 2>&1 || status=$?
[[ $status -eq 4 ]] || { cat "$tmpdir/completion-action.log" >&2; exit 1; }
assert_floor_handled "$completion_cache"
kept "$completion_family" "a completion family during an ordinary action sweep"
HOLBUILD_CACHE=$completion_cache "$HOLBUILD_BIN" exec-action --sweep-only \
  --cache-limit-gb 10 --cache-reserve-gb 1 --cache-min-free-gb 1000000 > "$tmpdir/completion-floor.log" 2>&1
evicted "$completion_family" "a completion family below the free-space floor after an ordinary sweep"
