#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"

# A failed check can stage its new deps heap or failed prefix on the host
# and answer before uploading it. Another slot can restore the staged
# state immediately. Another host needs the upload to finish.

tmpdir=$(make_temp_dir)
server_pids=()
action_pids=()
cleanup() {
  local pause pid
  for pause in "$tmpdir"/*.pause; do
    [[ ! -d "$pause" ]] || touch "$pause/release"
  done
  for pid in ${action_pids[@]+"${action_pids[@]}"}; do
    kill -TERM "$pid" 2>/dev/null || true
  done
  for pid in ${action_pids[@]+"${action_pids[@]}"}; do
    for _ in $(seq 1 200); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.01
    done
  done
  cleanup_pids KILL ${action_pids[@]+"${action_pids[@]}"} ${server_pids[@]+"${server_pids[@]}"}
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT
# reaped PID: PID is waited for, so the cleanup no longer signals it.
reaped() {
  local kept=() pid
  for pid in ${action_pids[@]+"${action_pids[@]}"}; do [[ "$pid" == "$1" ]] || kept+=("$pid"); done
  action_pids=(${kept[@]+"${kept[@]}"})
}

control=$tmpdir/control
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server" "$control"
server_pids+=("$server_pid")
url=$remote_url
use_case_cache "$tmpdir/cache"
# The binary itself, not the suite's wrapper: a kill must reach it.
real_bin=${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}

project=$tmpdir/project
write_simple_project "$project" abu
write_action_theorem "$project" A bool a_thm 'simp[]'

# write_t N [WHAT [FIRST]]: theory T, whose t3 fails with "WHAT failure" (N
# by default) after its step FIRST and N - 1 more, so the failed prefix of
# version N restores N - 1 more leaf steps than version 1's.  $extra_step,
# if set, goes just before the failing one.
write_t() {
  local steps="" i
  for ((i = 1; i < $1; i++)); do steps+="ALL_TAC >> "; done
  cat > "$project/src/TScript.sml" <<SML
Theory T
Ancestors ${ancestor:-A}

Theorem t1:
  T
Proof
  simp[]
QED

Theorem t3:
  T /\\ (1 = 1)
Proof
  CONJ_TAC >- ${3:-ACCEPT_TAC TRUTH} >> ${steps}${extra_step:-}FAIL_TAC "${2:-$1} failure"
QED
SML
}

# slot SLOT HOST: a worker's cache root on HOST, whose checkpoint store
# every slot of the host shares.  Each slot runs mounted at the one path
# $root, as every fleet container sees its own at the same path: the shared
# heap key names the action root's path.  A slot held before an upload is
# moved out until it is released, so others run there meanwhile.
root=$tmpdir/slot
portable_store=false
declare -A stores
slot() {
  mkdir -p "$tmpdir/slots/$1" "$tmpdir/$2-store"
  stores[$1]=$tmpdir/$2-store
  ln -sfn "${stores[$1]}" "$tmpdir/slots/$1/checkpoint-store"
  link_hol_toolchain_cache "$tmpdir/slots/$1"
}
mount_slot() {
  [[ ! -e "$root" ]] || { echo "a slot is still mounted" >&2; exit 1; }
  mv "$tmpdir/slots/$1" "$root"
  if $portable_store; then
    rm "$root/checkpoint-store"
    mv "${stores[$1]}" "$root/checkpoint-store"
  fi
}
unmount_slot() {
  if $portable_store; then
    mv "$root/checkpoint-store" "${stores[$1]}"
    ln -s "${stores[$1]}" "$root/checkpoint-store"
  fi
  mv "$root" "$tmpdir/slots/$1"
}
slot a1 host-a
slot a2 host-a
slot b1 host-b
slot b2 host-b
slot c1 host-c
slot d1 host-d
# where A is built
slot e1 host-e

worker() {
  local name=$1 slot=$2
  shift 2
  mount_slot "$slot"
  run_exec_action_worker "$name" "$root" "$spec" "$PWD" --share-heaps "$@"
  unmount_slot "$slot"
}

# start NAME SLOT [OPTION...]: worker NAME with --answer-before-upload in the
# background, held before an upload after its result; returns once it holds
# there, or once it exited, as a run that uploads before its result does.
declare -A pid_of slot_of
start() {
  local name=$1 slot=$2
  shift 2
  slot_of[$name]=$slot
  mkdir -p "$tmpdir/$name.pause"
  mount_slot "$slot"
  # $pause_env, if set, names the pause instead: HOLBUILD_TEST_DEFERRED_PAUSE
  # holds a publish after a result that isn't pending, HOLBUILD_TEST_SHARE_PAUSE
  # a failed run before it stages or uploads.  abu_flag= runs it without the
  # flag.
  env "${pause_env:-HOLBUILD_TEST_PUBLISH_PAUSE}=$tmpdir/$name.pause" HOLBUILD_CACHE=$root "$real_bin" --remote-cache "$url" \
    exec-action "$spec" --share-heaps --cache-limit-gb 1000 ${abu_flag---answer-before-upload} \
    --result "$tmpdir/$name.result" "$@" > "$tmpdir/$name.log" 2>&1 &
  pid_of[$name]=$!
  action_pids+=("$!")
  for _ in $(seq 1 30000); do
    if [[ -e "$tmpdir/$name.pause/reached" ]]; then
      if [[ ${pause_env:-} == HOLBUILD_TEST_FAILED_PREFIX_SAVE_PAUSE ]]; then
        for _ in $(seq 1 500); do
          [[ -s "$tmpdir/$name.result" ]] && break
          sleep 0.01
        done
        if [[ ! -s "$tmpdir/$name.result" ]]; then
          echo "$name reached the save but did not answer" >&2
          cat "$tmpdir/$name.log" >&2
          exit 1
        fi
      fi
      unmount_slot "$slot"
      return
    fi
    if ! kill -0 "${pid_of[$name]}" 2>/dev/null; then
      set +e
      wait "${pid_of[$name]}"
      worker_status=$?
      set -e
      reaped "${pid_of[$name]}"
      unmount_slot "$slot"
      return
    fi
    sleep 0.01
  done
  echo "$name neither held before its upload nor exited" >&2; cat "$tmpdir/$name.log" >&2; exit 1
}

finish() {
  mount_slot "${slot_of[$1]}"
  touch "$tmpdir/${2:-$1.pause}/release"
  set +e
  wait "${pid_of[$1]}"
  worker_status=$?
  set -e
  reaped "${pid_of[$1]}"
  unmount_slot "${slot_of[$1]}"
}

export_t() {
  local batch=$tmpdir/batch-$1.txt
  local target=${theory:-T}Theory
  (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$url" action-spec --upload "${@:2}" "$target") > "$batch"
  spec=$(action_field "$batch" "abu:${ancestor:-A}Theory" 4)
  if [[ -n "$spec" ]]; then
    worker "a-$1" e1
    expect_exec_action "a-$1" 0 "status=built"
  fi
  spec=$(action_field "$batch" "abu:$target" 4)
  [[ -n "$spec" ]] || { cat "$batch" >&2; exit 1; }
}

failed() {
  [[ -s "$tmpdir/$1.result" ]] || { echo "$1 wrote no result" >&2; cat "$tmpdir/$1.log" >&2; exit 1; }
  grep -qx "status=failed" "$tmpdir/$1.result" && grep -qx "failure=proof" "$tmpdir/$1.result" || {
    echo "$1 did not fail a proof:" >&2; cat "$tmpdir/$1.result" "$tmpdir/$1.log" >&2; exit 1; }
  require_grep "\"$2 failure\"" "$tmpdir/$1.log"
}

pending() {
  grep -qx "publication=pending" "$tmpdir/$1.result" || {
    echo "$1 did not answer before its upload:" >&2; cat "$tmpdir/$1.result" "$tmpdir/$1.log" >&2; exit 1; }
}

not_pending() {
  if grep -q "^publication=" "$tmpdir/$1.result" || [[ -e "$tmpdir/$1.result.published" ]]; then
    echo "$1 answered before its upload:" >&2; cat "$tmpdir/$1.result" >&2; exit 1
  fi
}

# upload_first NAME SLOT [OPTION...]: start NAME, held at its upload before
# its result, checks it holds there with no result written yet, and lets it
# finish.  abu_flag= runs it without the flag.
upload_first() {
  pause_env=HOLBUILD_TEST_UPLOAD_PAUSE start "$@"
  [[ -e "$tmpdir/$1.pause/reached" ]] || { echo "$1 did not upload before its result" >&2; cat "$tmpdir/$1.log" >&2; exit 1; }
  [[ ! -s "$tmpdir/$1.result" ]] || { echo "$1 wrote its result before its upload" >&2; cat "$tmpdir/$1.result" >&2; exit 1; }
  finish "$1"
}

published() {
  [[ "$(cat "$tmpdir/$1.result.published" 2>/dev/null)" == "$2" ]] || {
    echo "$1 reported its upload '$(cat "$tmpdir/$1.result.published" 2>/dev/null)', wanted $2" >&2
    cat "$tmpdir/$1.log" >&2; exit 1; }
}

record() {
  local found
  found=$(compgen -G "$tmpdir/$1-store/*/records/*" || true)
  [[ $(printf '%s' "$found" | grep -c .) -le 1 ]] || { echo "more than one record: $found" >&2; exit 1; }
  printf '%s' "$found"
}

leaf() { sed -n 's/^blob=\([0-9a-f]*\) leaf .*/\1/p' "$1"; }

steps() {
  sed -n 's/^  restoring proof-ir prefix with \([0-9]*\) successful leaf steps$/\1/p' "$tmpdir/$1.log"
}

# from NAME WHERE N: NAME resumed from version N's failed prefix, which it
# found in its host's record (WHERE=record) or the cache (WHERE=cache).
from() {
  local want=$((base + $3 - 1))
  if [[ "$2" == record ]]; then
    require_grep "holbuild resume: restored local failed_prefix record" "$tmpdir/$1.log"
  elif grep -q "holbuild resume: restored local failed_prefix record" "$tmpdir/$1.log"; then
    echo "$1 resumed from a record, wanted the cache's prefix" >&2; cat "$tmpdir/$1.log" >&2; exit 1
  fi
  [[ "$(steps "$1")" == "$want" ]] || {
    echo "$1 resumed from a prefix of $(steps "$1") leaf steps, wanted version $3's ($want)" >&2
    cat "$tmpdir/$1.log" >&2; exit 1; }
}

# probe NAME SLOT [OPTION...]: a check of $probe_spec, which saves no
# checkpoints and resumes from the host's record.
probe() {
  local saved=$spec
  spec=$probe_spec
  worker "$@" --last-host
  spec=$saved
}

# diagnostics NAME: the log NAME's result names, as the client gets it,
# without the lines saying where it resumed and how long it took.
diagnostics() {
  local log
  log=$(result_log_hash "$tmpdir/$1.result")
  [[ -f "$tmpdir/remote/cas/$log" ]] || { echo "$1 uploaded no log" >&2; cat "$tmpdir/$1.result" >&2; exit 1; }
  grep -v -E '^resuming |^  from: |restoring proof-ir prefix|^holbuild hol-phases |^holbuild finished in |took [0-9.]+s|[0-9.]+s elapsed' \
    "$tmpdir/remote/cas/$log"
}

# The first check of T stages its new deps heap on the host before answering.
write_t 1
export_t v1p --no-checkpoint-saves
cold_probe_spec=$spec
sed 's/^Theory T$/Theory U/' "$project/src/TScript.sml" > "$project/src/UScript.sml"
theory=U export_t v1-sibling
sibling_spec=$spec
export_t v1
start v1 a1
failed v1 1
pending v1
require_grep "^publication-scope=deps$" "$tmpdir/v1.result"
[[ ! -e "$tmpdir/v1.result.published" ]] || { echo "v1 reported its upload before it began" >&2; exit 1; }
# A sibling's check on the same host restores the staged heap even in a
# different checkout. The remote cache still has no heap for another host.
spec=$sibling_spec
worker v1-local a2 --checkout local
expect_exec_action v1-local 1
failed v1-local 1
require_grep 'shared-heap lookup .* result=staged$' "$tmpdir/v1-local.log"
require_grep '^deps-heap=staged$' "$tmpdir/v1-local.result"
require_grep 'shared-heap publish .* result=awaiting-heap checkpoints=0$' "$tmpdir/v1-local.log"
spec=$cold_probe_spec
worker v1-retry a2 --last-host
expect_exec_action v1-retry 1
failed v1-retry 1
require_grep 'shared-heap lookup .* result=staged$' "$tmpdir/v1-retry.log"
require_grep 'restored local failed_prefix record' "$tmpdir/v1-retry.log"
[[ $(steps v1-retry) =~ ^[1-9][0-9]*$ ]]
worker v1-foreign c1 --checkout foreign
expect_exec_action v1-foreign 1
require_grep 'shared-heap lookup .* result=miss$' "$tmpdir/v1-foreign.log"
finish v1
expect_exec_action v1 1
published v1 ok
spec=$sibling_spec
worker v1-local-after e1 --checkout local --answer-before-upload
expect_exec_action v1-local-after 1
failed v1-local-after 1
require_grep 'shared-heap publish .* result=restored checkpoints=[1-9]' "$tmpdir/v1-local-after.log"
require_grep '^  from: deps-loaded checkpoint$' "$tmpdir/v1-local-after.log"
fresh_log="$tmpdir/remote/cas/$(result_log_hash "$tmpdir/v1-local-after.result")"
require_no_grep '^holbuild failure-ready:' "$fresh_log"
require_grep '^Exception raised at boolLib[.]store_thm_at:' "$fresh_log"
require_grep 'Failed to prove theorem "t3":' "$fresh_log"
rec=$(record host-a)
[[ -n "$rec" ]] || { echo "v1 recorded no failed prefix" >&2; exit 1; }
# Without the flag, a failure that resumed from the heap uploads first.
write_t 2
export_t v2
HOLBUILD_EARLY_FAILURE=$tmpdir/inherited-ready abu_flag= upload_first v2 b1
expect_exec_action v2 1
failed v2 2
not_pending v2
if diagnostics v2 | grep '^holbuild failure-ready:'; then
  echo "an unarmed child inherited early reporting" >&2
  exit 1
fi
# The leaf steps of version 1's prefix.
base=$(steps v2)
[[ -n "$base" ]] || { echo "v2 resumed from no failed prefix" >&2; cat "$tmpdir/v2.log" >&2; exit 1; }

# With it, the failure answers before uploading its prefix. Once staged,
# the prefix is in the host's record, naming its attempt, while the cache
# still has the older prefix.
write_t 4
export_t v4p --no-checkpoint-saves
probe_spec=$spec
write_t 3
export_t v3
start v3 a1
# A probe from another slot resumes from the record while the upload is
# paused and leaves the record as it was.
v3_record=$(< "$(record host-a)")
probe probe-a a2
failed v3 3
pending v3
rec=$(record host-a)
require_grep "^attempt=" "$rec"
# Releases that predate staging refuse a staged record.
[[ "$(head -n 1 "$rec")" == holbuild-local-staged-prefix-record-v1 ]] || { echo "v3's record has no staged header" >&2; exit 1; }
staged_leaf=$(leaf "$rec")
[[ -n "$staged_leaf" ]] || { echo "v3's record names no leaf" >&2; exit 1; }
[[ ! -e "$tmpdir/v3.result.published" ]] || { echo "v3 reported its upload before it began" >&2; exit 1; }
[[ "$(< "$rec")" == "$v3_record" ]] || { echo "probe-a changed v3's record" >&2; exit 1; }
cp "$rec" "$tmpdir/v3.record"
failed probe-a 4
from probe-a record 3
# Another host resumes from the prefix the cache holds, version 2's,
probe probe-c c1
failed probe-c 4
from probe-c cache 2
# With a newer prefix in the cache, version 4's from another host, the
# host's slots still resume from v3's.
write_t 4
export_t newer
worker newer b1
expect_exec_action newer 1
failed newer 4
from newer cache 2
probe probe-a-newer a2
failed probe-a-newer 4
from probe-a-newer record 3
finish v3
expect_exec_action v3 1
published v3 ok
# Uploaded, the record is a plain one again.
rec=$(record host-a)
[[ "$(head -n 1 "$rec")" == holbuild-local-prefix-record-v1 ]] && ! grep -q "^attempt=" "$rec" || {
  echo "v3's record still says staged after its upload" >&2; cat "$rec" >&2; exit 1; }
cp "$rec" "$tmpdir/v3.record"
# and from version 3's once the upload ended.
probe probe-c-after c1
failed probe-c-after 4
from probe-c-after cache 3

# A probe the recorded prefix is none of the failed prefixes of (t3 states
# another goal) refuses the record and leaves it; the next check of a
# version it fits, one that saves, resumes from it.
write_t 3 other
sed -i 's/(1 = 1)/(2 = 2)/' "$project/src/TScript.sml"
export_t otherp --no-checkpoint-saves
saved_probe=$probe_spec
probe_spec=$spec
probe probe-other a2
failed probe-other other
require_grep "holbuild resume: refused local failed_prefix record" "$tmpdir/probe-other.log"
cmp -s "$tmpdir/v3.record" "$rec" || { echo "probe-other changed or deleted v3's record" >&2; exit 1; }
probe_spec=$saved_probe
write_t 4
export_t v4
start save-a a2 --last-host
failed save-a 4
pending save-a
from save-a record 3
finish save-a
expect_exec_action save-a 1
published save-a ok

# A passing check publishes after its result, flag or not, and answers
# with no pending publication.  Held there while a later check on another
# slot of the host fails and stages its prefix, its publish leaves that
# record.
write_t 3
sed -i 's/FAIL_TAC "3 failure"/simp[]/' "$project/src/TScript.sml"
export_t pass
pause_env=HOLBUILD_TEST_DEFERRED_PAUSE start pass b1
[[ -e "$tmpdir/pass.pause/reached" ]] || { echo "pass published before its result" >&2; cat "$tmpdir/pass.log" >&2; exit 1; }
grep -qx "status=built" "$tmpdir/pass.result" || { echo "pass held its publish with no result" >&2; exit 1; }
if grep -q "^publication=" "$tmpdir/pass.result"; then echo "pass answered with a pending publication" >&2; exit 1; fi
write_t 4 later
export_t later
start later b2
failed later later
pending later
from later cache 4
later_record=$(< "$(record host-b)")
finish pass
expect_exec_action pass 0 "status=built"
[[ "$(cat "$(record host-b)" 2>/dev/null)" == "$later_record" ]] || { echo "pass's publish changed the later check's record" >&2; exit 1; }
finish later
expect_exec_action later 1
published later ok

# A check that answered first still uploads when its record goes for no
# later attempt: a passing check on the host removes it.
write_t 4 gone
export_t gone
start gone a1 --last-host
failed gone gone
pending gone
from gone record 4
write_t 4
sed -i 's/FAIL_TAC "4 failure"/simp[]/' "$project/src/TScript.sml"
export_t pass4
worker pass4 a2
expect_exec_action pass4 0 "status=built"
[[ -z "$(record host-a)" ]] || { echo "pass4 left the record" >&2; exit 1; }
finish gone
expect_exec_action gone 1
published gone ok
if grep -q "a later check's failed prefix is recorded here" "$tmpdir/gone.log"; then
  echo "gone took a removed record for a later attempt's" >&2; exit 1
fi

# The worker gone between the result and the upload: other hosts resume
# from the older prefix in the cache, the host's slots from the record, to
# the same verdict and diagnostics.
write_t 6
export_t v6p --no-checkpoint-saves
probe_spec=$spec
write_t 5
export_t v5
start v5 a1
failed v5 5
pending v5
kill -KILL "${pid_of[v5]}"
wait "${pid_of[v5]}" 2>/dev/null || true
reaped "${pid_of[v5]}"
[[ ! -e "$tmpdir/v5.result.published" ]] || { echo "killed v5 reported an upload" >&2; exit 1; }
probe killed-c c1
failed killed-c 6
from killed-c cache 4
probe killed-a a2
failed killed-a 6
from killed-a record 5
diff -u <(diagnostics killed-c) <(diagnostics killed-a) >&2 || {
  echo "killed-c and killed-a reported other diagnostics" >&2; exit 1; }

# A check that uploads first, resumes from that record and fails where it
# did, but can't upload: the record it leaves still names the killed
# attempt, so the next such check uploads the prefix.
write_t 5
export_t v5b
echo 500 > "$control/ac-put-status"
worker v5b a1 --last-host
rm "$control/ac-put-status"
expect_exec_action v5b 1
failed v5b 5
from v5b record 5
require_grep "^attempt=" "$(record host-a)"
worker v5c a2 --last-host
expect_exec_action v5c 1
failed v5c 5
from v5c record 5
probe republished c1
failed republished 6
from republished cache 5

# The next check on the host resumes from the record the killed one left,
# whose blobs the cache never got, and holds before its own upload; a later
# one from another slot resumes from that, and stages its own.  The earlier
# then uploads nothing, and the later the whole chain: a host with nothing
# in its store resumes from it.
write_t 6
export_t v6
start v6 a1 --last-host
failed v6 6
pending v6
from v6 record 5
write_t 7
export_t v7
start v7 a2 --last-host
failed v7 7
pending v7
from v7 record 6
finish v6
expect_exec_action v6 1
published v6 failed
require_grep "a later check's failed prefix is recorded here" "$tmpdir/v6.log"
finish v7
expect_exec_action v7 1
published v7 ok
rec=$(record host-a)
while read -r sha; do
  [[ -f "$tmpdir/remote/cas/$sha" ]] || { echo "the cache lacks blob $sha of v7's prefix" >&2; exit 1; }
done < <(sed -n 's/^blob=\([0-9a-f]*\) .*/\1/p' "$rec")
write_t 8
export_t v8p --no-checkpoint-saves
probe_spec=$spec
probe cold d1
failed cold 8
from cold cache 7

# A later check that leaves a shorter prefix than an earlier one still
# uploading supersedes it all the same: the earlier uploads nothing, and a
# cold host resumes from the shorter.
write_t 8
export_t long
start long a1 --last-host
failed long 8
pending long
from long record 7
write_t 7 later
export_t short
start short a2
failed short later
pending short
from short cache 7
finish long
expect_exec_action long 1
published long failed
require_grep "a later check's failed prefix is recorded here" "$tmpdir/long.log"
finish short
expect_exec_action short 1
published short ok
probe cold-short d1
failed cold-short 8
from cold-short cache 7

# An earlier attempt that stages after a later one leaves the later one's
# record: the earlier stages nothing, answers after finding that record and
# uploads nothing, the later uploads its prefix, and a cold host resumes
# from it.
write_t 10
export_t v10p --no-checkpoint-saves
probe_spec=$spec
write_t 9
export_t early
pause_env=HOLBUILD_TEST_SHARE_PAUSE start early a1
[[ -e "$tmpdir/early.pause/reached" ]] || { echo "early did not hold before staging" >&2; cat "$tmpdir/early.log" >&2; exit 1; }
write_t 8 later
export_t late
start late a2
failed late later
pending late
from late cache 7
late_record=$(< "$(record host-a)")
finish early
expect_exec_action early 1
failed early 9
not_pending early
require_grep "a later check's failed prefix is recorded here" "$tmpdir/early.log"
[[ "$(cat "$(record host-a)" 2>/dev/null)" == "$late_record" ]] || { echo "early's staging replaced late's record" >&2; exit 1; }
finish late
expect_exec_action late 1
published late ok
probe cold-late d1
failed cold-late 10
from cold-late cache 8

# Two checkouts on the host fail T, and their uploads end in the other
# order: each answers with its own failure and keeps its own prefix, which
# its probes resume from.  A third checkout, on another host, keeps its own
# record there through both.
write_t 11
export_t v11p --no-checkpoint-saves
probe_spec=$spec
write_t 8
export_t z
start z b1 --checkout z
failed z 8
pending z
finish z
expect_exec_action z 1
published z ok
write_t 9
export_t x
start x a1 --checkout x
failed x 9
pending x
write_t 10
export_t y
start y a2 --checkout y
failed y 10
pending y
finish y
expect_exec_action y 1
published y ok
finish x
expect_exec_action x 1
published x ok
probe probe-x a2 --checkout x
failed probe-x 11
from probe-x record 9
probe probe-y a1 --checkout y
failed probe-y 11
from probe-y record 10
probe probe-z b1 --checkout z
failed probe-z 11
from probe-z record 8
# A checkout on a host of its own resumes from the prefix uploaded last.
probe probe-w d1 --checkout w
failed probe-w 11
from probe-w cache 9

# A check with a tool cache publishes what it left there before its early
# result, not after the upload.
extra_step='(fn g => (let val out = TextIO.openOut (OS.Path.concat (valOf (OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR"), "seen")) in TextIO.output (out, "tools"); TextIO.closeOut out end; ALL_TAC g)) >> '
write_t 12
extra_step=
export_t tools --tool-cache probe
start tools c1
failed tools 12
pending tools
require_grep "published tool cache (1 files)" "$tmpdir/tools.log"
finish tools
expect_exec_action tools 1
published tools ok
# A host store that can't take the new prefix's files stages nothing: the
# check uploads before its result, as without the flag.
write_t 13
export_t strict
for dir in "$tmpdir"/host-a-store/*/; do chmod a-w "$dir"; done
upload_first strict a1 --checkout x --last-host
for dir in "$tmpdir"/host-a-store/*/; do chmod u+w "$dir"; done
expect_exec_action strict 1
failed strict 13
from strict record 9
not_pending strict
require_grep "could not stage the failed prefix this host left" "$tmpdir/strict.log"

# The store lost a blob of the chain in that check's record, which a cache
# in front of the store still answers for: the next check that restores
# the record asks the store, and puts the blob again.
# shellcheck disable=SC2012 # store paths have no odd characters
rec=$(ls -t "$tmpdir"/host-a-store/*/records/* | head -n 1)
if grep -q "^attempt=" "$rec"; then echo "strict's record names an attempt" >&2; exit 1; fi
lost=$(awk '/^blob=/ && $2 != "leaf" { sub(/^blob=/, "", $1); print $1; exit }' "$rec")
[[ -n "$lost" && -f "$tmpdir/remote/cas/$lost" ]] || { echo "strict's record names no spine blob in the cache" >&2; exit 1; }
rm "$tmpdir/remote/cas/$lost"
touch "$control/cas-cached-$lost"
write_t 14
export_t stale
worker stale a1 --checkout x --last-host
expect_exec_action stale 1
failed stale 14
from stale record 13
[[ -f "$tmpdir/remote/cas/$lost" ]] || { echo "stale left the lost blob $lost out of the cache" >&2; exit 1; }
echo "probes resumed: x from version 9's prefix, y from 10's, z from its own 8, w from 9 (uploaded last)"

# Checks that upload first are ordered the same way, from no record on the
# host (the checkouts' above go).  An earlier one held before its upload
# while a later one stages uploads nothing ...
rm -f "$tmpdir"/host-a-store/*/records/*
write_t 17
export_t v17q --no-checkpoint-saves
probe_spec=$spec
write_t 16
export_t first
abu_flag= pause_env=HOLBUILD_TEST_SHARE_PAUSE start first a1
[[ -e "$tmpdir/first.pause/reached" ]] || { echo "first did not hold before its upload" >&2; cat "$tmpdir/first.log" >&2; exit 1; }
write_t 15 later
export_t staged
start staged a2
failed staged later
pending staged
finish staged
expect_exec_action staged 1
published staged ok
finish first
expect_exec_action first 1
failed first 16
if grep -q "^publication=" "$tmpdir/first.result"; then echo "first answered before its upload" >&2; exit 1; fi
require_grep "a later check's failed prefix is recorded here" "$tmpdir/first.log"
probe cold-staged d1
failed cold-staged 17
from cold-staged cache 15
# ... and one staging while a later one uploads first leaves its record
# and uploads nothing.
write_t 18
export_t old
pause_env=HOLBUILD_TEST_SHARE_PAUSE start old a1
write_t 17 later
export_t new
abu_flag= upload_first new a2
expect_exec_action new 1
failed new later
not_pending new
new_record=$(< "$(record host-a)")
finish old
expect_exec_action old 1
failed old 18
not_pending old
require_grep "a later check's failed prefix is recorded here" "$tmpdir/old.log"
[[ "$(cat "$(record host-a)" 2>/dev/null)" == "$new_record" ]] || { echo "old's staging replaced new's record" >&2; exit 1; }
write_t 19
export_t v19q --no-checkpoint-saves
probe_spec=$spec
probe cold-new d1
failed cold-new 19
from cold-new cache 17
# A check that can't take the host's record lock uploads nothing: a later
# attempt could replace the theory's entry meanwhile.
write_t 20
export_t locked
chmod a-w "$tmpdir"/host-a-store/*/record-locks/* "$tmpdir"/host-a-store/*/record-locks
abu_flag= upload_first locked a1
chmod u+w "$tmpdir"/host-a-store/*/record-locks "$tmpdir"/host-a-store/*/record-locks/*
expect_exec_action locked 1
failed locked 20
not_pending locked
require_grep "could not lock this host's failed-prefix record" "$tmpdir/locked.log"
write_t 21
export_t v21q --no-checkpoint-saves
probe_spec=$spec
probe cold-locked d1
failed cold-locked 21
from cold-locked cache 17
# An attempt whose build begins after a later attempt's still started
# first: the later one's record stays, and its prefix is the one uploaded.
write_t 23
export_t slow
mkdir "$tmpdir/slow-save.pause"
touch "$tmpdir/slow-save.pause/release"
HOLBUILD_TEST_FAILED_PREFIX_SAVE_PAUSE=$tmpdir/slow-save.pause \
  pause_env=HOLBUILD_TEST_BUILD_PAUSE start slow a1
require_file "$tmpdir/slow.pause/reached"
write_t 22 later
export_t quick
start quick a2
failed quick later
pending quick
finish quick
expect_exec_action quick 1
published quick ok
quick_record=$(< "$(record host-a)")
finish slow
expect_exec_action slow 1
failed slow 23
not_pending slow
require_file "$tmpdir/slow-save.pause/reached"
require_grep "a later check's failed prefix is recorded here" "$tmpdir/slow.log"
[[ "$(cat "$(record host-a)" 2>/dev/null)" == "$quick_record" ]] || { echo "slow replaced quick's record" >&2; exit 1; }
write_t 24
export_t v24q --no-checkpoint-saves
probe_spec=$spec
probe cold-slow d1
failed cold-slow 24
from cold-slow cache 22

# The previous check's diagnostic is ready even when its save hasn't run.
# Replacing the slot mount leaves the paused process in place but gives the
# next action its own root, with the same store paths as on a fleet host.
write_t 26
export_t after-save --no-checkpoint-saves
probe_spec=$spec
write_t 25
export_t saving
printf 'MemTotal: 67108864 kB\nMemAvailable: 67108864 kB\n' > "$tmpdir/meminfo"
mkdir "$tmpdir/saving-publish.pause"
mkdir "$tmpdir/coop"
printf '%s\n' $((2048 * 1024 * 1024)) > "$tmpdir/coop/lease-held"
(
  flock 9
  touch "$tmpdir/admission-held"
  for _ in $(seq 1 600); do
    grep -qs 'waiting for machine memory' "$tmpdir/saving.log" && break
    sleep 0.1
  done
  sleep 5
) 9< "$tmpdir/coop/lease-held" &
admission_pid=$!
action_pids+=("$admission_pid")
for _ in $(seq 1 100); do [[ -e "$tmpdir/admission-held" ]] && break; sleep 0.1; done
require_file "$tmpdir/admission-held"
HOLBUILD_COOPERATE_DIR=$tmpdir/coop HOLBUILD_TEST_MEMINFO=$tmpdir/meminfo HOLBUILD_TEST_CGROUP= \
  HOLBUILD_TEST_PUBLISH_LOCK_PAUSE=$tmpdir/saving-publish.pause \
  pause_env=HOLBUILD_TEST_FAILED_PREFIX_SAVE_PAUSE start saving a1 --last-host --inline-log \
    --machine-max-mem 2048 --child-charge 2048
wait "$admission_pid"
reaped "$admission_pid"
[[ -e "$tmpdir/saving.pause/reached" ]] || { cat "$tmpdir/saving.log" >&2; exit 1; }
pending saving
failed saving 25
require_grep 'waiting for machine memory' "$tmpdir/saving.log"
admission_ms=$(exec_action_phase_ms saving holadmit)
if (( admission_ms < 5000 )); then
  echo "Expected at least 5000 ms of memory admission, got $admission_ms" >&2
  exit 1
fi
require_grep '^phase-ms=.*holload:[0-9][0-9]*' "$tmpdir/saving.result"
require_grep '^phase-ms=.*rstdepskb:[1-9][0-9]*' "$tmpdir/saving.result"
require_no_grep '^phase-ms=\(.*,\)\{0,1\}share:' "$tmpdir/saving.result"
saving_log=$(result_log_hash "$tmpdir/saving.result")
require_grep 'holbuild failed tactic top input goal:' "$tmpdir/remote/cas/$saving_log"
require_grep '^holbuild failure-ready: Uncaught exception.*25 failure' "$tmpdir/remote/cas/$saving_log"
require_grep '^holbuild hol-phases .*failure-ready=1' "$tmpdir/remote/cas/$saving_log"
expect_exec_action_inline_log saving

waits_for_save() {
  local name=$1
  HOLBUILD_CACHE=$root "$real_bin" --remote-cache "$url" exec-action "$probe_spec" --share-heaps \
    --cache-limit-gb 1000 --result "$tmpdir/$name.result" --last-host > "$tmpdir/$name.log" 2>&1 &
  follower_pid=$!
  action_pids+=("$follower_pid")
  for _ in $(seq 1 500); do
    grep -q "waiting for this host's failed prefix" "$tmpdir/$name.log" && break
    sleep 0.01
  done
  require_grep "waiting for this host's failed prefix" "$tmpdir/$name.log"
  [[ ! -e "$tmpdir/$name.result" ]]
}

mount_slot a2
waits_for_save cancelled
kill -TERM "$follower_pid"
for _ in $(seq 1 200); do
  kill -0 "$follower_pid" 2>/dev/null || break
  sleep 0.01
done
if kill -0 "$follower_pid" 2>/dev/null; then
  echo "cancelling the next edit did not release it while the prefix was saving" >&2
  cat "$tmpdir/cancelled.log" >&2
  exit 1
fi
wait "$follower_pid" || true
reaped "$follower_pid"
require_grep '^failure=unavailable$' "$tmpdir/cancelled.result"

# Hold the follower's read lock and the producer's publication lock
# together, then let the follower finish while the producer still holds.
mkdir "$tmpdir/following.pause"
HOLBUILD_TEST_PREFIX_SELECTED_PAUSE=$tmpdir/following.pause waits_for_save following
unmount_slot a2
mount_slot a1
touch "$tmpdir/saving.pause/release"
for _ in $(seq 1 1000); do
  [[ -e "$tmpdir/saving-publish.pause/reached" && -e "$tmpdir/following.pause/reached" ]] && break
  sleep 0.01
done
if [[ ! -e "$tmpdir/saving-publish.pause/reached" || ! -e "$tmpdir/following.pause/reached" ]]; then
  cat "$tmpdir/saving.log" "$tmpdir/following.log" >&2
  exit 1
fi
unmount_slot a1
mount_slot a2
touch "$tmpdir/following.pause/release"
for _ in $(seq 1 1000); do
  [[ -e "$tmpdir/following.result" ]] && break
  sleep 0.01
done
failed following 26
from following record 25
require_no_file "$tmpdir/saving.result.published"
worker_status=0
wait "$follower_pid" || worker_status=$?
reaped "$follower_pid"
expect_exec_action following 1
unmount_slot a2

export_t ordinary --no-checkpoint-saves
worker ordinary d1
expect_exec_action ordinary 1 "status=failed" "failure=proof"
failure_text() {
  awk '/^holbuild: exec-action failed:/ { failure=1 }
       /^holbuild: exec-action phases/ && failure { exit }
       failure && NF { print }' "$tmpdir/$1.log" |
    sed -E 's#^(Uncaught exception at .*/proof_runtime[.]sml:)[0-9]+:#\1<generated>:#'
}
diff <(failure_text saving) <(failure_text ordinary)

finish saving saving-publish.pause
expect_exec_action saving 1 "status=failed" "failure=proof"
published saving ok

# A saved-state child reaches its barrier while the driver still has to
# analyse and restore. A stale prediction must give back the only memory
# lease before the ordinary selector can launch a child for prefix 25.
spec=$probe_spec
start_preload_worker() {
  local name=$1
  shift
  mount_slot a2
  env "$@" HOLBUILD_CACHE="$root" HOLBUILD_COOPERATE_DIR="$tmpdir/$name-coop" \
    HOLBUILD_TEST_MEMINFO="$tmpdir/meminfo" HOLBUILD_TEST_CGROUP= \
    "$real_bin" --machine-max-mem 3072 --remote-cache "$url" exec-action "$spec" --share-heaps --last-host \
    --cache-limit-gb 1000 --result "$tmpdir/$name.result" > "$tmpdir/$name.log" 2>&1 &
  preload_pid=$!
  action_pids+=("$preload_pid")
}
start_preload() {
  local name=$1 event=$2 loaded="$root/checkpoints/.holbuild-preload.*.loaded"
  shift 2
  start_preload_worker "$name" "$@"
  for _ in $(seq 1 1000); do
    [[ -e "$event" ]] && compgen -G "$loaded" >/dev/null && break
    sleep 0.01
  done
  if [[ ! -e "$event" ]] || ! compgen -G "$loaded" >/dev/null; then
    echo "$name: speculative HOL did not reach its barrier" >&2
    cat "$tmpdir/$name.log" >&2
    exit 1
  fi
  local leases=("$tmpdir/$name-coop"/lease-*)
  [[ ${#leases[@]} == 1 && -f "${leases[0]}" ]]
  preload_lease=${leases[0]}
  require_no_file "$tmpdir/$name.result"
}
finish_preload() {
  local name=$1
  for _ in $(seq 1 1000); do
    [[ -s "$tmpdir/$name.result" ]] && break
    sleep 0.01
  done
  require_file "$tmpdir/$name.result"
  worker_status=0
  wait "$preload_pid" || worker_status=$?
  reaped "$preload_pid"
  shift
  expect_exec_action "$name" "$@"
  unmount_slot a2
}
start_preload_at_build() {
  local pause="$tmpdir/$1.pause"
  mkdir "$pause"
  start_preload "$1" "$pause/reached" "HOLBUILD_TEST_BUILD_PAUSE=$pause"
}
repeat_prefix() {
  local name=$1
  start_preload_at_build "$name"
  touch "$tmpdir/$name.pause/release"
  finish_preload "$name" 1 "status=failed" "failure=proof"
  failed "$name" 26
  from "$name" record 25
}
repeat_prefix matching
require_grep '^phase-ms=.*preloaded:1' "$tmpdir/matching.result"
require_grep '^deps-heap=local$' "$tmpdir/matching.result"
# Offsets guide the prediction. The authoritative selector validates the
# unchanged prefix metadata and chooses the failed prefix regardless.
rec=$(record host-a)
require_grep '^proof_span=' "$rec"
cp "$rec" "$tmpdir/prefix-record"
sed 's/^proof_span=.*/proof_span=0 0/' "$rec" > "$rec.new"
mv "$rec.new" "$rec"
repeat_prefix mismatch
require_no_file "$preload_lease"
require_no_grep '^phase-ms=.*preloaded:' "$tmpdir/mismatch.result"
require_grep '^phase-ms=.*preloadmiss:1' "$tmpdir/mismatch.result"
cp "$tmpdir/prefix-record" "$rec"

lease_pause=$tmpdir/family-lease.pause
mkdir "$lease_pause" "$tmpdir/preload-busy.pause"
python3 - "${rec%/records/*}.lease" "$lease_pause" <<'PY' &
import fcntl
from pathlib import Path
import sys
import time

pause = Path(sys.argv[2])
with open(sys.argv[1], "r+") as lease:
    fcntl.lockf(lease, fcntl.LOCK_EX)
    (pause / "reached").touch()
    while not (pause / "release").exists():
        time.sleep(0.01)
PY
lease_pid=$!
action_pids+=("$lease_pid")
for _ in $(seq 1 500); do [[ -e "$lease_pause/reached" ]] && break; sleep 0.01; done
require_file "$lease_pause/reached"
start_preload_worker preload-busy "HOLBUILD_TEST_BUILD_PAUSE=$tmpdir/preload-busy.pause"
for _ in $(seq 1 500); do [[ -e "$tmpdir/preload-busy.pause/reached" ]] && break; sleep 0.01; done
require_file "$tmpdir/preload-busy.pause/reached"
touch "$lease_pause/release"
wait "$lease_pid"
reaped "$lease_pid"
touch "$tmpdir/preload-busy.pause/release"
finish_preload preload-busy 1 "status=failed" "failure=proof"
from preload-busy record 25
require_no_grep '^phase-ms=.*preload\(ed\|miss\):' "$tmpdir/preload-busy.result"

start_preload_at_build preload-cancel
kill -TERM "$preload_pid"
touch "$tmpdir/preload-cancel.pause/release"
finish_preload preload-cancel 3 "status=failed" "failure=unavailable"
require_no_file "$preload_lease"
require_no_grep '^phase-ms=.*preloaded:' "$tmpdir/preload-cancel.result"

write_t 27
sed -i '1i (* All theorem prefixes change. *)' "$project/src/TScript.sml"
export_t preload-deps --no-checkpoint-saves
start_preload_at_build preload-deps
touch "$tmpdir/preload-deps.pause/release"
finish_preload preload-deps 1 "status=failed" "failure=proof"
failed preload-deps 27
require_grep 'from: deps-loaded checkpoint' "$tmpdir/preload-deps.log"
require_grep '^phase-ms=.*preloaded:1' "$tmpdir/preload-deps.result"
require_grep '^deps-heap=local$' "$tmpdir/preload-deps.result"

spec=$(action_field "$tmpdir/batch-pass.txt" abu:TTheory 4)
action_field "$tmpdir/batch-pass.txt" abu:TTheory 3 > "$control/action-get-key"
touch "$control/action-get-enable"
start_preload preload-cached "$control/action-get-count"
touch "$control/action-get-release"
finish_preload preload-cached 0 "status=cached"
require_no_file "$preload_lease"
require_no_grep '^phase-ms=.*preloaded:' "$tmpdir/preload-cached.result"
require_grep '^phase-ms=.*preloadmiss:1' "$tmpdir/preload-cached.result"
rm "$control/action-get-enable"

sed 's/^Theory A$/Theory B/' "$project/src/AScript.sml" > "$project/src/BScript.sml"
ancestor=B
write_t 14
export_t cold-rollback
abu_flag= upload_first cold-rollback b1
expect_exec_action cold-rollback 1
failed cold-rollback 14
not_pending cold-rollback
require_grep 'shared-heap lookup .* result=miss$' "$tmpdir/cold-rollback.log"
require_grep 'shared-heap publish .* result=published ' "$tmpdir/cold-rollback.log"

sed 's/^Theory A$/Theory C/' "$project/src/AScript.sml" > "$project/src/CScript.sml"
ancestor=C
write_t 27
sed -i '/^Theorem t1:/i val _ = raise Fail "script failure before the first proof";' "$project/src/TScript.sml"
export_t cold-no-prefix
start cold-no-prefix b1
pending cold-no-prefix
require_grep '^publication-scope=deps$' "$tmpdir/cold-no-prefix.result"
require_grep 'script failure before the first proof' "$tmpdir/cold-no-prefix.log"
require_no_file "$tmpdir/cold-no-prefix.result.published"
finish cold-no-prefix
expect_exec_action cold-no-prefix 1 "status=failed"
published cold-no-prefix ok

sed 's/^Theory A$/Theory D/' "$project/src/AScript.sml" > "$project/src/DScript.sml"
ancestor=D
write_t 28
export_t cold-upload-fails
start cold-upload-fails b1
failed cold-upload-fails 28
pending cold-upload-fails
require_grep '^publication-scope=deps$' "$tmpdir/cold-upload-fails.result"
marker=$(find "$tmpdir/host-b-store" -type f -path '*/pending/*')
[[ -f "$marker" ]]
printf '500\n' > "$control/cas-put-status"
finish cold-upload-fails
rm "$control/cas-put-status"
expect_exec_action cold-upload-fails 1 "status=failed" "failure=proof"
published cold-upload-fails failed
require_grep 'shared-heap publish .* result=failed checkpoints=0$' "$tmpdir/cold-upload-fails.log"
require_no_file "$marker"

# A passing check that saved a new deps heap claims its upload before it
# answers: a sibling claimed on its result waits for the heap rather than
# building it, on the plain path and from a load ahead.  The claim is
# released after a publish, after one that finds the heap published
# meanwhile, and after one that fails, which ends the sibling's wait.
claims() { grep -lx 'holbuild-shared-heap-claim-v1' "$tmpdir"/remote/ac/* | sort || true; }
claim_gets() { grep -c "^GET /ac/${claim##*/}" "$tmpdir/server/requests.log" || true; }
# cold_pass NAME THEORY N: NAME, a passing check of T whose ancestor THEORY
# is new, held after its result with its claim taken; $spec becomes that
# of U, a sibling of T with the same dependencies.
cold_pass() {
  local before heap_key
  sed "s/^Theory A\$/Theory $2/" "$project/src/AScript.sml" > "$project/src/$2Script.sml"
  ancestor=$2
  write_t "$3"
  sed -i "s/FAIL_TAC \"$3 failure\"/simp[]/" "$project/src/TScript.sml"
  export_t "$1"
  before=$(claims)
  pause_env=HOLBUILD_TEST_DEFERRED_PAUSE start "$1" b1
  grep -qx "status=built" "$tmpdir/$1.result" || { echo "$1 held its publish with no result" >&2; exit 1; }
  claim=$(comm -13 <(echo "$before") <(claims))
  [[ -n "$claim" && $(wc -l <<< "$claim") == 1 ]] || { echo "$1 answered with new claims '$claim'" >&2; exit 1; }
  if grep -qx 'time=0' "$claim"; then echo "$1 answered with its claim released" >&2; exit 1; fi
  heap_key=$(sed -n 's/^heap-key=//p' "$tmpdir/$1.result")
  [[ -n "$heap_key" ]] || { echo "$1 announced no heap" >&2; cat "$tmpdir/$1.log" >&2; exit 1; }
  require_grep "shared-heap lookup .* heap=$heap_key result=miss$" "$tmpdir/$1.log"
  heap_entry=$tmpdir/remote/ac/$(exec_action_cache_key "$heap_key")
  sed 's/^Theory T$/Theory U/' "$project/src/TScript.sml" > "$project/src/UScript.sml"
  theory=U export_t "$1-sibling"
}
# follow NAME PUBLISHER READS [OPTION...]: NAME, a check of $spec on host c
# while PUBLISHER is held after its result.  Once NAME has read the claim
# READS times and is held reading the heap's entry, PUBLISHER finishes,
# then NAME goes on.  With $parent_entry set, the ancestor's entry is away
# until NAME loads ahead of it.
follow() {
  local name=$1 publisher=$2 reads=$3 before pid
  shift 3
  before=$(claim_gets)
  mount_slot c1
  HOLBUILD_CACHE=$root "$real_bin" --remote-cache "$url" exec-action "$spec" --share-heaps --cache-limit-gb 1000 \
    --result "$tmpdir/$name.result" "$@" > "$tmpdir/$name.log" 2>&1 &
  pid=$!
  action_pids+=("$pid")
  if [[ -n ${parent_entry:-} ]]; then
    wait_for_exec_action_marker "$root/action/.holbuild/ahead/waiting-${ancestor}Theory" "$pid" ||
      { echo "$name did not load ahead" >&2; cat "$tmpdir/$name.log" >&2; exit 1; }
    mv "$tmpdir/parent-entry" "$parent_entry"
  fi
  until [[ $(claim_gets) -ge $((before + reads)) ]]; do
    kill -0 "$pid" 2>/dev/null || { echo "$name ended before reading the claim" >&2; cat "$tmpdir/$name.log" >&2; exit 1; }
    sleep 0.01
  done
  rm -f "$control/action-get-count" "$control/action-get-release"
  echo "${heap_entry##*/}" > "$control/action-get-key"
  touch "$control/action-get-enable"
  until [[ -s "$control/action-get-count" ]]; do
    kill -0 "$pid" 2>/dev/null || { echo "$name ended without waiting" >&2; cat "$tmpdir/$name.log" >&2; exit 1; }
    sleep 0.01
  done
  rm "$control/action-get-enable"
  unmount_slot c1
  finish "$publisher"
  rm -f "$control/cas-put-status"
  mount_slot c1
  touch "$control/action-get-release"
  set +e
  wait "$pid"
  worker_status=$?
  set -e
  reaped "$pid"
  unmount_slot c1
  rm "$control/action-get-key" "$control/action-get-count" "$control/action-get-release"
}
cold_pass cold-pass E 29
follow cold-sibling cold-pass 1
expect_exec_action cold-pass 0 "status=built"
require_grep 'shared-heap publish .* result=published ' "$tmpdir/cold-pass.log"
require_grep '^time=0$' "$claim"
expect_exec_action cold-sibling 0 "status=built"
require_grep 'shared-heap lookup .* result=wait-hit$' "$tmpdir/cold-sibling.log"
require_grep 'shared-heap publish .* result=restored ' "$tmpdir/cold-sibling.log"
require_grep '^deps-heap=remote$' "$tmpdir/cold-sibling.result"
require_grep '^deps-heap=cold$' "$tmpdir/cold-pass.result"
require_grep '^1 remote$' "$tmpdir/cold-sibling.result.deps-heap"
require_grep '^1 cold$' "$tmpdir/cold-pass.result.deps-heap"
[[ $tmpdir/remote/ac/$(exec_action_cache_key "$(sed -n 's/^heap-key=//p' "$tmpdir/cold-sibling.result")") == "$heap_entry" ]] ||
  { echo "cold-sibling's result names another heap" >&2; cat "$tmpdir/cold-sibling.result" >&2; exit 1; }

cold_pass cold-pass-present F 30
cp "$(grep -lx 'holbuild-shared-heap-v1' "$tmpdir"/remote/ac/* | head -n 1)" "$heap_entry"
finish cold-pass-present
expect_exec_action cold-pass-present 0 "status=built"
require_grep 'shared-heap publish .* result=present ' "$tmpdir/cold-pass-present.log"
require_grep '^time=0$' "$claim"

# Its failed upload gives up at once, within the sibling's wait.
HOLBUILD_TEST_CACHE_RETRY_DELAYS=0 cold_pass cold-pass-fails G 31
printf '500\n' > "$control/cas-put-status"
follow failed-sibling cold-pass-fails 1
expect_exec_action cold-pass-fails 0 "status=built"
require_grep 'shared-heap publish .* result=failed ' "$tmpdir/cold-pass-fails.log"
require_grep '^time=0$' "$claim"
expect_exec_action failed-sibling 0 "status=built"
require_grep 'shared-heap lookup .* result=wait-miss$' "$tmpdir/failed-sibling.log"

cold_pass cold-pass-ahead H 32
parent_key=$(action_field "$tmpdir/batch-cold-pass-ahead.txt" abu:HTheory 2)
parent_spec=$(action_field "$tmpdir/batch-cold-pass-ahead.txt" abu:HTheory 4)
parent_entry=$tmpdir/remote/ac/$(exec_action_cache_key "$parent_key")
mv "$parent_entry" "$tmpdir/parent-entry"
follow ahead-sibling cold-pass-ahead 2 --ahead-parent "$parent_key:$parent_spec"
parent_entry=
expect_exec_action cold-pass-ahead 0 "status=built"
expect_exec_action ahead-sibling 0 "status=built"
require_grep 'shared-heap lookup .* result=claimed$' "$tmpdir/ahead-sibling.log"
require_grep 'loading ahead found a build to reuse' "$tmpdir/ahead-sibling.log"
require_grep 'shared-heap lookup .* result=wait-hit$' "$tmpdir/ahead-sibling.log"
require_grep 'shared-heap publish .* result=restored ' "$tmpdir/ahead-sibling.log"
ancestor=D

# The marked worker's early result carries timings and handles while the
# saved checkpoints are still waiting to upload.
# Each host sees its own store at the same absolute path in the fleet.
portable_store=true
cat > "$project/src/ScopedPrefixLib.sig" <<'SML'
signature ScopedPrefixLib = sig val script : string end
SML
cat > "$project/src/ScopedPrefixLib.sml" <<'SML'
structure ScopedPrefixLib :> ScopedPrefixLib =
struct
  val script = OS.Path.concat (OS.FileSys.getDir (), "TScript.sml")
end
SML
write_marked_t() {
  write_t "$@"
  sed -i '/^Ancestors /a Libs ScopedPrefixLib' "$project/src/TScript.sml"
  sed -i '/^Theorem t1:/e cat' "$project/src/TScript.sml" <<'SML'
fun expect_revision expected goal =
  let
    val input = TextIO.openIn ScopedPrefixLib.script
    val text = TextIO.inputAll input before TextIO.closeIn input
  in
    if String.isSubstring expected text then ALL_TAC goal
    else raise Fail "restored prefix read another script revision"
  end
val goal_clock_armed = ref false
fun arm_goal_clock g = (goal_clock_armed := true; ALL_TAC g)
val _ = temp_add_user_printer ("proof-step-clock", ``(1:num)``,
  fn _ => fn _ => fn _ => fn (ppfns : term_pp_types.ppstream_funs) =>
  fn _ => fn _ => fn _ =>
    (if !goal_clock_armed then
       TextIO.output (TextIO.stdErr, "\nproof-step-printer-us=" ^
         LargeInt.toString (Time.toMicroseconds (Time.now ())) ^ "\n")
     else ();
     #add_string ppfns "1"))
SML
}
write_marked_t 2 "marked seed"
seed_digest=$(sha256sum "$project/src/TScript.sml" | cut -d' ' -f1)
export_t marked-seed --probes-may-follow
start marked-seed a1
pending marked-seed

sed -i 's/FAIL_TAC "marked seed failure"/expect_revision "changed revision" >> simp[]/' "$project/src/TScript.sml"
printf '\n(* changed revision *)\n' >> "$project/src/TScript.sml"
cp "$project/src/TScript.sml" "$tmpdir/scoped-native-retry.sml"
export_t scoped-native-retry
worker scoped-native-retry a2 --last-host
expect_exec_action scoped-native-retry 0 "status=built"
[[ $(exec_action_phase_ms scoped-native-retry resfpn) == 1 ]]

finish marked-seed
expect_exec_action marked-seed 1 "status=failed" "failure=proof"
published marked-seed ok
marked_heap=$(sed -n 's/^heap-key=//p' "$tmpdir/marked-seed.result")
require_grep "^source-ref=$seed_digest" "$tmpdir/remote/ac/$(exec_action_cache_key "$marked_heap")"
seed_log="$tmpdir/remote/cas/$(result_log_hash "$tmpdir/marked-seed.result")"

extra_step='arm_goal_clock >> (fn g => (ignore (cheat g); ALL_TAC g)) >> ' write_marked_t 3 "marked early"
export_t marked-early --probes-may-follow
start marked-early a1 --last-host --inline-log
pending marked-early
failed marked-early "marked early"
early_log="$tmpdir/remote/cas/$(result_log_hash "$tmpdir/marked-early.result")"
require_grep '^holbuild probe-points-end$' "$early_log"
expect_exec_action_inline_log marked-early
require_no_grep '^holbuild proof-executions-v1' "$fresh_log"
require_no_grep '^proof-attempt=' "$tmpdir/v1-local-after.result"

PYTHONPATH="$HOLBUILD_ROOT/python" python3 - "$early_log" \
  "$project/src/TScript.sml" "$tmpdir/host-a-store" "$seed_log" "$tmpdir/marked-early.result" <<'PY'
import re
import sys
from pathlib import Path

from holbuild_checkout import ProofExecutionOutcome, ProofRun, deducted_proof_time_us

text = Path(sys.argv[1]).read_text()
source = Path(sys.argv[2]).read_bytes()
declined_log = Path(sys.argv[4]).read_text()
result = Path(sys.argv[5]).read_text()
run_id = re.search(r"^proof-attempt=(.+)$", result, re.MULTILINE).group(1)
run = ProofRun.from_log(text, run_id=run_id)
assert run is not None
points = [line for line in text.splitlines() if line.startswith("holbuild probe-point\t")]
assert len(points) == 2 and all(f"\tattempt={run.run_id}" in point for point in points)
failed_point, = [point for point in points if "\tkind=failed\t" in point]
point_fields = dict(field.split("=", 1) for field in failed_point.split("\t")[1:])
family = Path(sys.argv[3]) / point_fields["family"]
generation = family / f"{point_fields['point']}.{point_fields['gen']}.gen"
saved_state = generation.read_text().splitlines()[0].split()[1]
saved_us = (family / saved_state).stat().st_mtime_ns // 1000
failure, = [step for step in run.executions if step.outcome is ProofExecutionOutcome.REPORTED_FAILURE]
assert source[failure.start_byte:failure.end_byte] == b'FAIL_TAC "marked early failure"'
deduction = failure.ended_us - failure.began_us
for combined in (declined_log + text, text + declined_log):
    used = ProofRun.from_log(combined, run_id=run_id)
    assert used is not None
    assert used.executions == run.executions
    assert deducted_proof_time_us(used.executions, failure.start_byte) == deduction
assert ProofRun.from_log(text, run_id=None) is None
printing = tuple(map(int, re.findall(r"^proof-step-printer-us=(\d+)$", text, re.MULTILINE)))
nested, = [step for step in run.executions if step.probe_us > 0]
assert any(nested.began_us <= timestamp <= nested.ended_us for timestamp in printing)
assert deducted_proof_time_us((nested,), nested.start_byte) == nested.ended_us - nested.began_us - nested.probe_us
assert not any(failure.began_us <= timestamp < failure.ended_us for timestamp in printing)
printing_us = min(timestamp for timestamp in printing if timestamp >= failure.ended_us)
assert max(step.ended_us for step in run.executions) <= printing_us <= saved_us
PY

finish marked-early
expect_exec_action marked-early 1 "status=failed" "failure=proof"
[[ $(exec_action_phase_ms marked-early resdepsn) == 1 ]]

# A load-ahead child must restart and pin the scoped heap's source view.
sed 's/changed revision/ahead revision/g' "$tmpdir/scoped-native-retry.sml" > "$project/src/TScript.sml"
export_t scoped-native-ahead
parent_key=$(action_field "$tmpdir/batch-cold-upload-fails.txt" abu:DTheory 2)
parent_spec=$(action_field "$tmpdir/batch-cold-upload-fails.txt" abu:DTheory 4)
parent_entry=$tmpdir/remote/ac/$(exec_action_cache_key "$parent_key")
mv "$parent_entry" "$tmpdir/parent-entry"
mount_slot c1
HOLBUILD_CACHE=$root "$real_bin" --remote-cache "$url" exec-action "$spec" --share-heaps --cache-limit-gb 1000 \
  --ahead-parent "$parent_key:$parent_spec" --result "$tmpdir/scoped-native-ahead.result" \
  > "$tmpdir/scoped-native-ahead.log" 2>&1 &
ahead_pid=$!
action_pids+=("$ahead_pid")
if ! wait_for_exec_action_marker "$root/action/.holbuild/ahead/waiting-DTheory" "$ahead_pid"; then
  cat "$tmpdir/scoped-native-ahead.log" >&2
  exit 1
fi
mv "$tmpdir/parent-entry" "$parent_entry"
worker_status=0
wait "$ahead_pid" || worker_status=$?
reaped "$ahead_pid"
unmount_slot c1
expect_exec_action scoped-native-ahead 0 "status=built"
require_grep "shared-heap lookup .* heap=$marked_heap result=hit$" "$tmpdir/scoped-native-ahead.log"
require_grep 'loading ahead found a build to reuse' "$tmpdir/scoped-native-ahead.log"
[[ $(exec_action_phase_ms scoped-native-ahead resfpn) == 1 ]]

cat > "$project/src/UScript.sml" <<SML
Theory U
Ancestors $ancestor
Libs ScopedPrefixLib
SML
theory=U export_t competing-ordinary-heap
worker competing-ordinary-heap b1
expect_exec_action competing-ordinary-heap 0 "status=built"
sed 's/changed revision/peer revision/g' "$tmpdir/scoped-native-retry.sml" > "$project/src/TScript.sml"
export_t scoped-native-peer
worker scoped-native-peer b1
expect_exec_action scoped-native-peer 0 "status=built"
[[ $(exec_action_phase_ms scoped-native-peer resfpn) == 1 ]]

# A fresh marked check-only failure publishes its standalone prefix and
# verifies the captured source for both local and remote native retries.
ancestor=J
sed "s/^Theory A$/Theory $ancestor/" "$project/src/AScript.sml" > "$project/src/${ancestor}Script.sml"
write_marked_t 2 "standalone seed"
export_t scoped-standalone --check-only --probes-may-follow --checkpoint-seconds 0
start scoped-standalone a1
pending scoped-standalone
require_no_grep '^publication-scope=' "$tmpdir/scoped-standalone.result"
finish scoped-standalone
expect_exec_action scoped-standalone 1 "status=failed" "failure=proof"
published scoped-standalone ok

sed 's/FAIL_TAC "standalone seed failure"/expect_revision "standalone peer revision" >> simp[]/' \
  "$project/src/TScript.sml" > "$tmpdir/standalone-peer.sml"
(
  cp "$project/src/TScript.sml" "$tmpdir/standalone-seed.sml"
  cp "$tmpdir/standalone-peer.sml" "$project/src/TScript.sml"
  printf '\n(* standalone peer revision *)\n' >> "$project/src/TScript.sml"
  export_t scoped-standalone-peer
  worker scoped-standalone-peer d1
  expect_exec_action scoped-standalone-peer 0 "status=built"
  [[ $(exec_action_phase_ms scoped-standalone-peer resfpn) == 1 ]]
  cp "$tmpdir/standalone-seed.sml" "$project/src/TScript.sml"
)

sed -i 's/FAIL_TAC "standalone seed failure"/expect_revision "unmarked revision" >> ALL_TAC >> FAIL_TAC "unmarked scoped failure"/' \
  "$project/src/TScript.sml"
printf '\n(* unmarked revision *)\n' >> "$project/src/TScript.sml"
export_t scoped-standalone-local --checkpoint-seconds 0
worker scoped-standalone-local a2 --last-host
expect_exec_action scoped-standalone-local 1 "status=failed" "failure=proof"
failed scoped-standalone-local "unmarked scoped"
[[ $(exec_action_phase_ms scoped-standalone-local resfpn) == 1 ]]

sed -i 's/FAIL_TAC "unmarked scoped failure"/expect_revision "unmarked retry" >> simp[]/' "$project/src/TScript.sml"
printf '\n(* unmarked retry *)\n' >> "$project/src/TScript.sml"
for slot in a1 b2; do
  printf '(* %s *)\n' "$slot" >> "$project/src/TScript.sml"
  name=scoped-unmarked-retry-$slot
  export_t "$name"
  worker "$name" "$slot"
  expect_exec_action "$name" 0 "status=built"
  [[ $(exec_action_phase_ms "$name" resfpn) == 1 ]]
  require_grep 'restoring proof-ir prefix with 5 successful leaf steps' "$tmpdir/$name.log"
done
