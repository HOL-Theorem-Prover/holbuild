#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"

# exec-action --share-heaps records, in the store family of its deps heap,
# the failed prefix a failed action left; with --last-host it resumes from
# that record before asking the cache for the theory's checkpoint index or
# entries.  A record that doesn't fit or doesn't validate is deleted and
# counted, and the action resumes as it would without one, to the same
# result.

tmpdir=$(make_temp_dir)
server_pids=()
cleanup() {
  cleanup_pids TERM ${server_pids[@]+"${server_pids[@]}"}
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

if [[ -n ${HOLBUILD_LAYOUT_REMOTE_URL:-} ]]; then
  remote_url=$HOLBUILD_LAYOUT_REMOTE_URL
  ln -s "$HOLBUILD_LAYOUT_DIR/remote" "$tmpdir/remote"
  requests=$HOLBUILD_LAYOUT_DIR/remote-server/requests.log
else
  start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"
  server_pids+=("$server_pid")
  requests=$tmpdir/server/requests.log
fi
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" rec
write_action_theorem "$project" A bool a_thm 'simp[]'

# write_t THIRD [FOURTH]: theory T, its third theorem's proof varied after
# a first step every version keeps, and its fourth's.
write_t() {
  cat > "$project/src/TScript.sml" <<SML
Theory T
Ancestors A

Theorem t1:
  T
Proof
  simp[]
QED

Theorem t2:
  T /\\ T
Proof
  ACCEPT_TAC (CONJ a_thm a_thm)
QED

Theorem t3:
  T /\\ (1 = 1)
Proof
  CONJ_TAC >- ACCEPT_TAC TRUTH >> $1
QED

Theorem t4:
  T
Proof
  ${2:-simp[]}
QED
SML
}

# Use the most recently exported spec and capture only this run's cache requests.
worker() {
  local name=$1 cache=$2 before
  shift 2
  link_hol_toolchain_cache "$cache"
  before=$(wc -l < "$requests")
  run_exec_action_worker "$name" "$cache" "$spec" "$PWD" --share-heaps "$@"
  tail -n +"$((before + 1))" "$requests" > "$tmpdir/$name.requests"
}

host_a=${HOLBUILD_LAYOUT_SHARED:-$tmpdir/host-a}
host_b=$tmpdir/host-b

has_shared_toolchain_cache() {
  [[ -n ${HOLBUILD_LAYOUT_SHARED:-} && ! -L "$HOLBUILD_LAYOUT_SHARED/hol-toolchains" ]]
}

# The second worker must wait for publication without trying to admit a probe.
cold_base_state() {
  local coop=$tmpdir/base-cooperate keep_pids=${#server_pids[@]} reader_spec
  write_action_theorem "$project" B bool b_thm 'simp[]'
  exec_action_client action-spec --upload BTheory > "$tmpdir/base-reader.batch"
  reader_spec=$(action_field "$tmpdir/base-reader.batch" rec:BTheory 4)
  [[ -n "$reader_spec" ]]
  mkdir "$coop"
  printf '%s\n' "$((1024 * 1024 * 1024))" > "$coop/lease-held"
  mkfifo "$coop/release"
  (
    flock 9
    touch "$coop/held"
    read -r _ < "$coop/release"
  ) 9< "$coop/lease-held" &
  local holder=$!
  server_pids+=("$holder")
  wait_for_exec_action_marker "$coop/held" "$holder"

  (
    HOLBUILD_LAYOUT_SLOT=ordinary worker base-writer "$host_a" \
      --cooperate-dir "$coop" --machine-max-mem 1024 --child-charge 1024
    expect_exec_action base-writer 0 "status=built"
  ) &
  local writer=$!
  server_pids+=("$writer")
  wait_for_log_count 'waiting for machine memory' "$tmpdir/base-writer.log" 1 30 "$writer"

  (
    spec=$reader_spec
    HOLBUILD_LAYOUT_SLOT=check-0 worker base-reader "$host_a"
    expect_exec_action base-reader 0 "status=built"
  ) &
  local reader=$!
  server_pids+=("$reader")
  wait_for_log_count 'waiting for shared HOL base-state probe' "$tmpdir/base-reader.log" 1 30 "$reader"

  printf 'release\n' > "$coop/release"
  wait "$holder"
  wait "$writer"
  wait "$reader"
  server_pids=("${server_pids[@]:0:keep_pids}")

  PYTHONPATH="$HOLBUILD_ROOT/remote-exec" python3 - "$tmpdir" <<'PYTHON'
import sys
from pathlib import Path

from remote_exec.formats import parse_result

root = Path(sys.argv[1])
writer, reader = [parse_result((root / f"base-{name}.result").read_text()).timings
                  for name in ("writer", "reader")]
assert 0 < writer["baseadmit"] <= writer["baseload"], writer
assert writer["baseadmit"] + writer["baseprobe"] + writer["baselock"] <= writer["baseload"], writer
assert 0 < reader["baselock"] <= reader["baseload"], reader
assert "baseadmit" not in reader and "baseprobe" not in reader, reader
assert writer["holstart"] - writer["started"] >= writer["baseload"], writer
parts = ("holdriver holload holplan holreplay holresume holgap holsalvage holrewind "
         "holleaves holtactics holprint holsave holtail holexit").split()
assert abs(writer["hol"] - writer["holadmit"] - sum(writer.get(part, 0) for part in parts)) <= 20, writer
PYTHON
}

# export_t VERSION [OPTION...]: T's spec in the cache as $spec, and A built
# there.
export_t() {
  local batch=$tmpdir/batch-$1.txt
  exec_action_client action-spec --upload "${@:2}" TTheory > "$batch"
  spec=$(action_field "$batch" rec:ATheory 4)
  if [[ -n "$spec" ]]; then
    if [[ "$1" == v1 ]] && has_shared_toolchain_cache; then
      cold_base_state
    else
      worker "a-$1" "$host_a"
      expect_exec_action "a-$1" 0 "status=built"
    fi
  fi
  spec=$(action_field "$batch" rec:TTheory 4)
  [[ -n "$spec" ]] || { cat "$batch" >&2; exit 1; }
}

# record CACHE: the failed-prefix record on host CACHE, if any.
record() {
  local found
  found=$(compgen -G "$1/checkpoint-store/*/records/*" || true)
  [[ $(printf '%s' "$found" | grep -c .) -le 1 ]] || { echo "more than one record: $found" >&2; exit 1; }
  printf '%s' "$found"
}

# read_entry NAME KEY: NAME's restore read the cache's entry KEY, whose
# address in the cache is the hash of KEY.  The restore's reads are those
# before the action's first upload (its log); the publish after it reads
# the index and the prefix's entry again, to update them.
read_entry() {
  local address
  address=$(exec_action_cache_key "$2")
  awk -v want="GET /ac/$address" '/^PUT / { exit } $0 == want { found = 1; exit } END { exit !found }' \
    "$tmpdir/$1.requests"
}

# read_selected NAME: NAME's restore read the cache's entry of the failed
# prefix it resumed from.
read_selected() {
  local key
  key=$(sed -n 's/^holbuild resume: selected shared failed_prefix checkpoint \([0-9a-f]*\)$/\1/p' "$tmpdir/$1.log")
  [[ -n "$key" ]] || { echo "$1 named no selected checkpoint:" >&2; cat "$tmpdir/$1.log" >&2; exit 1; }
  read_entry "$1" "$key"
}

# from_record NAME [THEOREM]: NAME resumed from its host's record (a prefix
# in THEOREM, t3 by default), counted no refusal, and of the remote entries
# read only the deps heap's: neither the checkpoint index nor the entry of
# the prefix it resumed from.
from_record() {
  require_grep "holbuild resume: restored local failed_prefix record" "$tmpdir/$1.log"
  require_grep "from: failed-prefix checkpoint in ${2:-t3}" "$tmpdir/$1.log"
  [[ "$(exec_action_phase_ms "$1" rstlocaln)" == 1 && -z "$(exec_action_phase_ms "$1" rstlocalrejn)" ]] || {
    echo "$1 counted no restore from its record:" >&2; cat "$tmpdir/$1.result" >&2; exit 1; }
  if grep -q "shared checkpoint index lists" "$tmpdir/$1.log" || read_entry "$1" "$index_key"; then
    echo "$1 read the checkpoint index though its record restored:" >&2; cat "$tmpdir/$1.log" >&2; exit 1
  fi
  [[ "$(exec_action_phase_ms "$1" rstgetn)" == 1 ]] || {
    echo "$1 read $(exec_action_phase_ms "$1" rstgetn) entries restoring, wanted the heap's only" >&2; exit 1; }
  if read_selected "$1"; then
    echo "$1 read the cache's entry of the prefix it restored from its record" >&2; exit 1
  fi
}

# refused NAME WHY CODE: NAME refused its host's record for WHY, counted it
# with reason CODE, and resumed from the cache's failed prefix as it would
# without one.
refused() {
  require_grep "holbuild resume: refused local failed_prefix record .*: $2" "$tmpdir/$1.log"
  [[ "$(exec_action_phase_ms "$1" rstlocalrejn)" == 1 && -z "$(exec_action_phase_ms "$1" rstlocaln)" ]] || {
    echo "$1 did not count one refused record:" >&2; cat "$tmpdir/$1.result" >&2; exit 1; }
  [[ "$(exec_action_phase_ms "$1" rstlocalrejwhy)" == "$3" ]] || {
    echo "$1 gave refusal reason $(exec_action_phase_ms "$1" rstlocalrejwhy), wanted $3" >&2; exit 1; }
  require_grep "shared checkpoint index lists" "$tmpdir/$1.log"
  require_grep "from: failed-prefix checkpoint in t3" "$tmpdir/$1.log"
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

# same_failure NAME [CLEAN]: NAME failed t3 as the clean run CLEAN (v2 by
# default) did: same verdict, input and diagnostics.
same_failure() {
  local clean=${2:-v2}
  expect_exec_action "$1" 1 "status=failed" "failure=proof" "$(grep '^input-key=' "$tmpdir/$clean.result")"
  require_grep "second failure" "$tmpdir/$1.log"
  diff -u <(diagnostics "$clean") <(diagnostics "$1") >&2 || {
    echo "$1 reported other diagnostics than $clean" >&2; exit 1; }
}

# recorded NAME CODE: NAME's publish said CODE of its host's record (1 the
# prefix the cache took recorded, 2 the one restored unchanged).
recorded() {
  [[ "$(exec_action_phase_ms "$1" pubrecwhy)" == "$2" ]] || {
    echo "$1 reported record outcome $(exec_action_phase_ms "$1" pubrecwhy), wanted $2" >&2; exit 1; }
}

# A failure records the failed prefix it shared.
write_t "FAIL_TAC \"first failure\""
export_t v1
worker v1 "$host_a"
expect_exec_action v1 1 "status=failed" "failure=proof"
if has_shared_toolchain_cache; then
  [[ -n "$(exec_action_phase_ms v1 baseload)" && -z "$(exec_action_phase_ms v1 baseprobe)" &&
     -z "$(exec_action_phase_ms v1 baselock)" ]]
fi
recorded v1 1
rec=$(record "$host_a")
[[ -n "$rec" ]] || { echo "v1 recorded no failed prefix" >&2; cat "$tmpdir/v1.log" >&2; exit 1; }
require_grep "^holbuild-local-prefix-record-v1$" "$rec"
require_grep "^theory=rec:TTheory$" "$rec"
require_grep "^kind=failed_prefix$" "$rec"
require_grep "^blob=[0-9a-f]\{64\} leaf " "$rec"
cp "$rec" "$tmpdir/v1.record"
# Without --checkout, the record is named by the theory's checkpoint index
# key.
index_key=$(basename "$rec")

# The next check on the same host: without --last-host it asks the cache
# as before; with it, it resumes from the record, reads fewer entries, and
# uploads none of the blobs the record named.
write_t "ALL_TAC >> FAIL_TAC \"second failure\""
export_t v2
worker v2 "$host_a"
expect_exec_action v2 1 "status=failed" "failure=proof"
require_grep "second failure" "$tmpdir/v2.log"
require_grep "shared checkpoint index lists" "$tmpdir/v2.log"
read_selected v2 || { echo "v2 read no entry of the prefix it resumed from" >&2; exit 1; }
read_entry v2 "$index_key" || { echo "v2 read no checkpoint index" >&2; exit 1; }
if grep -q "local failed_prefix record" "$tmpdir/v2.log"; then
  echo "v2 used its record without --last-host" >&2; cat "$tmpdir/v2.log" >&2; exit 1
fi
rec=$(record "$host_a")
cp "$tmpdir/v1.record" "$rec"
worker v2-last "$host_a" --last-host
same_failure v2-last
from_record v2-last
(( $(exec_action_phase_ms v2-last rstgetn) < $(exec_action_phase_ms v2 rstgetn) )) || {
  echo "v2-last read $(exec_action_phase_ms v2-last rstgetn) entries, v2 $(exec_action_phase_ms v2 rstgetn)" >&2; exit 1; }
while read -r sha; do
  if grep -q "^PUT /cas/$sha" "$tmpdir/v2-last.requests"; then
    echo "v2-last uploaded blob $sha, which it restored from its record" >&2; exit 1
  fi
done < <(sed -n 's/^blob=\([0-9a-f]*\) .*/\1/p' "$tmpdir/v1.record")
# Its record now names the prefix it left.
rec=$(record "$host_a")
[[ -n "$rec" ]] || { echo "v2-last left no record" >&2; exit 1; }
cp "$rec" "$tmpdir/v2.record"

if [[ -n ${HOLBUILD_LAYOUT_SHARED:-} ]]; then
  restore_during_sweep() {
    local name=$1 slot=$2 sweeper=$3
    local gate=$tmpdir/$name-gate
    mkdir "$gate"
    (
      HOLBUILD_LAYOUT_SLOT=$slot HOLBUILD_TEST_PREFIX_SELECTED_PAUSE=$gate worker "$name" "$host_a" --last-host
      printf '%s\n' "$worker_status" > "$gate/status"
    ) &
    local restore=$!
    server_pids+=("$restore")
    wait_for_exec_action_marker "$gate/reached" "$restore"
    local sweep_cache=$HOLBUILD_LAYOUT_DIR/$name-sweep
    local store=$HOLBUILD_LAYOUT_SHARED/checkpoint-store
    local family
    family=$(dirname "$(dirname "$rec")")
    mkdir "$sweep_cache" "$store/$name-old" "$store/$name-new"
    ln -s "$store" "$sweep_cache/checkpoint-store"
    ln -s "$HOLBUILD_LAYOUT_SHARED/locks" "$sweep_cache/locks"
    truncate -s 2G "$store/$name-old/heap" "$store/$name-new/heap"
    touch -t 200001010000 "$store/$name-old"
    touch -t 200101010000 "$family"
    touch -t 200201010000 "$store/$name-new"
    local sweep_status=0
    HOLBUILD_LAYOUT_SLOT=$sweeper HOLBUILD_LAYOUT_SWEEP_CACHE=$sweep_cache \
      timeout 20 "$HOLBUILD_BIN" exec-action --sweep-only --cache-limit-gb 1 --cache-reserve-gb 0 \
      --cache-min-free-gb 0 > "$gate/sweep.log" 2>&1 || sweep_status=$?
    if (( sweep_status )) || [[ -e "$store/$name-old" || -e "$store/$name-new" || ! -f "$rec" ]]; then
      cat "$gate/sweep.log" >&2
      echo "peer sweep did not remove both spare families and preserve the paused restore's record" >&2
      exit 1
    fi
    touch "$gate/release"
    wait "$restore"
    unset 'server_pids[${#server_pids[@]}-1]'
    worker_status=$(cat "$gate/status")
    from_record "$name"
    same_failure "$name"
    printf 'Restored on %s while %s swept the shared cache\n' "$slot" "$sweeper"
  }

  for i in 0 1; do
    cp "$tmpdir/v1.record" "$rec"
    restore_during_sweep "check-$i" "check-$i" ordinary
    if cmp -s "$tmpdir/v1.record" "$rec"; then
      echo "check-$i left the ordinary worker's old record unchanged" >&2
      exit 1
    fi
    restore_during_sweep "ordinary-$i" ordinary "check-$i"
  done
  if [[ -n ${HOLBUILD_LAYOUT_IMAGE:-} ]]; then
    pause=$(cat <<SML
(fn goal =>
  let
    val gate = "$HOLBUILD_LAYOUT_DIR/claim-gate/"
    val () = TextIO.closeOut (TextIO.openOut (gate ^ "reached"))
    fun wait 0 = raise Fail "check worker test gate timed out"
      | wait tries =
          if OS.FileSys.access (gate ^ "release", []) then ()
          else (OS.Process.sleep (Time.fromMilliseconds 100); wait (tries - 1))
    val () = wait 600
  in
    FAIL_TAC "second failure" goal
  end)
SML
    )
    write_t "ALL_TAC >> $pause"
    export_t v2-claim
    write_t 'ALL_TAC >> ALL_TAC >> FAIL_TAC "third failure"'
    export_t v3
    rm "$rec"
    bash "$HOLBUILD_ROOT/remote-exec/tests/check-worker-layout.sh" --claim-handoffs \
      "$tmpdir/batch-v1.txt" "$tmpdir/batch-v2-claim.txt" "$tmpdir/batch-v3.txt" "$rec"
  fi
  exit 0
fi

# Planted records: each is refused, counted and deleted, and the check
# fails as the clean run did.
plant() { cp "$tmpdir/v2.record" "$rec"; sed -i "$1" "$rec"; }
plant '1s/.*/holbuild-local-prefix-record-v0/'
worker garbled "$host_a" --last-host
same_failure garbled
refused garbled "not this action's" 1
plant "s/^key=.*/key=$(printf '0%.0s' {1..64})/"
worker wrong-key "$host_a" --last-host
same_failure wrong-key
refused wrong-key "not this action's" 2
# Another heap's, theory's, deps' or checkpoint root's record.
plant "s/^heap=.*/heap=$(printf 'f%.0s' {1..64})/"
worker foreign "$host_a" --last-host
same_failure foreign
refused foreign "not this action's" 1
for field in theory deps root; do
  plant "s/^$field=.*/$field=other/"
  worker "foreign-$field" "$host_a" --last-host
  same_failure "foreign-$field"
  refused "foreign-$field" "not this action's" 1
done
# Another blob of the store named as the leaf: the chain doesn't validate.
leaf=$(sed -n 's/^blob=\([0-9a-f]*\) leaf .*/\1/p' "$tmpdir/v2.record")
other=$(sed -n 's/^blob=\([0-9a-f]*\) sidecar .*/\1/p' "$tmpdir/v2.record" | head -1)
[[ -n "$leaf" && -n "$other" ]] || { echo "no leaf or sidecar blob in the record" >&2; exit 1; }
plant "s/^blob=$leaf leaf /blob=$other leaf /"
worker wrong-blob "$host_a" --last-host
same_failure wrong-blob
refused wrong-blob "failed validation" 3
# A blob line that doesn't parse.
plant "s/^blob=$leaf leaf /blob=not-a-sha leaf /"
worker bad-line "$host_a" --last-host
same_failure bad-line
refused bad-line "failed validation" 3

# Evicted: a blob gone from the store family is fetched, as for a remote
# entry; a family gone takes its record with it, and the check asks the
# cache as before, counting nothing.
rec=$(record "$host_a")
[[ -n "$rec" ]] || { echo "wrong-blob left no record" >&2; exit 1; }
family=$(dirname "$(dirname "$rec")")
rm "$family/$(sed -n 's/^blob=\([0-9a-f]*\) leaf .*/\1/p' "$rec")"
worker blobs-gone "$host_a" --last-host
same_failure blobs-gone
from_record blobs-gone
(( $(exec_action_phase_ms blobs-gone rstfetchn) > 0 )) || {
  echo "blobs-gone fetched no blob:" >&2; cat "$tmpdir/blobs-gone.result" >&2; exit 1; }
rm -rf "$host_a/checkpoint-store"
worker family-gone "$host_a" --last-host
same_failure family-gone
require_grep "shared checkpoint index lists" "$tmpdir/family-gone.log"
[[ -z "$(exec_action_phase_ms family-gone rstlocaln)$(exec_action_phase_ms family-gone rstlocalrejn)" ]] || {
  echo "family-gone counted a record:" >&2; cat "$tmpdir/family-gone.result" >&2; exit 1; }
[[ "$(exec_action_phase_ms family-gone rstlocalmissn)" == 1 && -z "$(exec_action_phase_ms v2 rstlocalmissn)" ]] || {
  echo "family-gone did not count the missing record, or v2 (no --last-host) did" >&2; exit 1; }

# Stale: host B advances the shared prefix past the one host A's record
# names; that older prefix still restores, to the result host A gets
# without the flag, from the cache's newer prefix.
write_t "ALL_TAC >> ALL_TAC >> FAIL_TAC \"second failure\""
export_t v3
worker v3-b "$host_b"
expect_exec_action v3-b 1 "status=failed" "failure=proof"
worker v3-clean "$host_a"
expect_exec_action v3-clean 1 "status=failed" "failure=proof"
rec=$(record "$host_a")
[[ -n "$rec" ]] || { echo "v3-clean left no record" >&2; exit 1; }
cp "$tmpdir/v1.record" "$rec"
worker v3-stale "$host_a" --last-host
same_failure v3-stale v3-clean
from_record v3-stale
cmp -s "$tmpdir/v1.record" "$(record "$host_a")" && { echo "v3-stale kept the stale record" >&2; exit 1; }

# A host that restored the cache's failed prefix and failed at the same step
# records that prefix, and resumes from it next.
rm -rf "$host_b/checkpoint-store"
worker v3-b-again "$host_b"
expect_exec_action v3-b-again 1 "status=failed" "failure=proof"
[[ -n "$(record "$host_b")" ]] || { echo "v3-b-again recorded no failed prefix" >&2; exit 1; }
recorded v3-b-again 2
worker v3-b-last "$host_b" --last-host
expect_exec_action v3-b-last 1 "status=failed" "failure=proof"
from_record v3-b-last

# Once the proof passes, the newest checkpoint is no failed prefix, and the
# record goes.
write_t "simp[]"
export_t v4
worker v4 "$host_a" --last-host
expect_exec_action v4 0 "status=built"
from_record v4
[[ -z "$(record "$host_a")" ]] || { echo "v4 kept its record after the proof passed" >&2; exit 1; }
# A later theorem's failure then resumes as without a record, from the
# newest checkpoint the cache lists, and records the prefix it leaves, which
# the next check of that theorem resumes from.
write_t "simp[]" "FAIL_TAC \"fourth failure\""
export_t v5
worker v5 "$host_a" --last-host
expect_exec_action v5 1 "status=failed" "failure=proof"
require_grep "fourth failure" "$tmpdir/v5.log"
require_grep "shared checkpoint index lists" "$tmpdir/v5.log"
if grep -q "local failed_prefix record" "$tmpdir/v5.log"; then
  echo "v5 used a record though none was left:" >&2; cat "$tmpdir/v5.log" >&2; exit 1
fi
require_grep "^blob=[0-9a-f]* leaf .*t4_failed_prefix" "$(record "$host_a")"
recorded v5 1
write_t "simp[]" "ALL_TAC >> FAIL_TAC \"fourth failure\""
export_t v6
worker v6 "$host_a" --last-host
expect_exec_action v6 1 "status=failed" "failure=proof"
require_grep "fourth failure" "$tmpdir/v6.log"
from_record v6 t4

# A run that saves no checkpoints (a probe) only reads the host's record: it
# resumes from it, and leaves one it refuses in place, counting that apart.
rec=$(record "$host_a")
[[ -n "$rec" ]] || { echo "v6 left no record" >&2; exit 1; }
cp "$rec" "$tmpdir/v6.record"
export_t v7 --no-checkpoint-saves
worker v7 "$host_a" --last-host
expect_exec_action v7 1 "status=failed" "failure=proof"
from_record v7 t4
cmp -s "$tmpdir/v6.record" "$rec" || { echo "v7 changed the record" >&2; exit 1; }
sed -i '1s/.*/holbuild-local-prefix-record-v0/' "$rec"
cp "$rec" "$tmpdir/planted.record"
worker v7-refused "$host_a" --last-host
expect_exec_action v7-refused 1 "status=failed" "failure=proof"
require_grep "holbuild resume: refused local failed_prefix record .*: not this action's" "$tmpdir/v7-refused.log"
[[ "$(exec_action_phase_ms v7-refused rstlocalrorejn)" == 1 && -z "$(exec_action_phase_ms v7-refused rstlocalrejn)" ]] || {
  echo "v7-refused did not count one read-only refusal:" >&2; cat "$tmpdir/v7-refused.result" >&2; exit 1; }
cmp -s "$tmpdir/planted.record" "$rec" || { echo "v7-refused changed or deleted the record" >&2; exit 1; }

# Checkouts of T on one host keep a record each (--checkout): checkout y's
# failure in t3 neither replaces nor deletes checkout x's record of its
# prefix in t4, which x's next check resumes from.
rm -rf "$host_a/checkpoint-store"
write_t "simp[]" "FAIL_TAC \"fourth failure\""
export_t x1
worker x1 "$host_a" --checkout x
expect_exec_action x1 1 "status=failed" "failure=proof"
rec_x=$(record "$host_a")
[[ "$(basename "$rec_x")" == "$(printf '%s\ncheckout=x\n' "$index_key" | sha256sum | cut -d' ' -f1)" ]] || {
  echo "x1's record isn't named by the index key and its checkout: $rec_x" >&2; exit 1; }
cp "$rec_x" "$tmpdir/x1.record"
write_t "FAIL_TAC \"third failure\""
export_t y1
worker y1 "$host_a" --checkout y --last-host
expect_exec_action y1 1 "status=failed" "failure=proof"
cmp -s "$tmpdir/x1.record" "$rec_x" || { echo "y1 changed or deleted x's record" >&2; exit 1; }
[[ $(compgen -G "$host_a/checkpoint-store/*/records/*" | grep -c .) == 2 ]] || {
  echo "y1 left no record of its own beside x's" >&2; exit 1; }
write_t "simp[]" "ALL_TAC >> FAIL_TAC \"fourth failure\""
export_t x2
worker x2 "$host_a" --checkout x --last-host
expect_exec_action x2 1 "status=failed" "failure=proof"
require_grep "fourth failure" "$tmpdir/x2.log"
from_record x2 t4
