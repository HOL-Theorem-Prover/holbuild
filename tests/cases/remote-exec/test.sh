#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"
# shellcheck source=../../lib/remote_exec.sh
source "$SCRIPT_DIR/../../lib/remote_exec.sh"

bash "$SCRIPT_DIR/cancel-interrupt.sh" "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}"

# build --remote-exec against a stub coordinator whose "workers" run each
# action with exec-action, sharing only the remote cache with the client.

tmpdir=$(make_temp_dir)
cleanup() {
  cleanup_pids TERM "${server_pid:-}" "${coordinator_pid:-}" "${ring_server_pid:-}"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

remote_root=$tmpdir/remote
start_remote_cache_server "$remote_root" "$tmpdir/server" "$tmpdir/cache-control"
use_case_cache "$tmpdir/cache"

# The stand-in for the workers: runs the batch's actions in order (parents
# come before children) in a cache root and directory of their own, until
# one fails, leaving each action's result for the stub to report.
state=$tmpdir/coordinator
mkdir -p "$state"
link_hol_toolchain_cache "$tmpdir/worker-cache"
mkdir -p "$tmpdir/worker-cwd"
cat > "$tmpdir/run-batch" <<SH
#!/usr/bin/env bash
set -eu
source "$SCRIPT_DIR/../../lib.sh"
source "$SCRIPT_DIR/../../lib/remote_exec.sh"
[[ ! -e "$state/fail" ]] || exit 1
mapfile -t blobs < <(inline_blob_args "\$1")
cd "$tmpdir/worker-cwd"
heap=()
[[ ! -e "\${1%.batch}.heap" ]] || heap=(--max-heap "\$(cat "\${1%.batch}.heap")")
share=
[[ ! -e "$state/share-heaps" ]] || share=--share-heaps
pipeline=
[[ ! -e "$state/pipeline" ]] || pipeline=--pipeline
rm -f "$state/failed-batch" "$tmpdir/cache-control/ac-put-status"

fail_if_missing() {
  local control=\$1 theory=\$2
  if [[ -e "\$control" && "\$(cut -d' ' -f1 "\$control")" == "\$theory" ]]; then
    cut -d' ' -f2- "\$control" > "$state/missing"
    rm "\$control"
    exit 1
  fi
}

untrusted=()
[[ ! -e "$state/untrusted" ]] || untrusted=(HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES=/unconfigured=master)
awk '\$1 == "action" { print \$2, \$4, \$5 }' "\$1" | while read -r key spec theory; do
  if [[ -e "$state/keep-going" ]]; then
    blocked=
    for parent in \$(awk -v key="\$key" '\$1 == "edge" && \$2 == key { print \$3 }' "\$1"); do
      if grep -Eq '^status=(failed|skipped)$' "$state/result-\$parent"; then
        blocked=\$parent
        break
      fi
    done
    if [[ -n \$blocked ]]; then
      printf 'holbuild-action-result-v1\\nstatus=skipped\\nfailure=skipped because of %s\\n' "\$blocked" > "$state/result-\$key"
      continue
    fi
  fi
  # A worker that finds missing what fail-missing ("THEORY theory KEY" or
  # "THEORY blob SHA256") names, once, before building THEORY; with
  # fail-missing-built, after building it.  One that fails what fail-result
  # names, once, with no log.
  fail_if_missing "$state/fail-missing" "\$theory"
  if [[ -e "$state/fail-result" && "\$(< "$state/fail-result")" == "\$theory" ]]; then
    printf 'holbuild-action-result-v1\nstatus=failed\nfailure=internal\n' > "$state/result-\$key"
    rm "$state/fail-result"
    exit 1
  fi
  echo "\$theory" >> "$state/ran"
  status=0
  worker=(env "\${untrusted[@]}" HOLBUILD_CACHE="$tmpdir/worker-cache" "$HOLBUILD_BIN"
    --remote-cache "$remote_url" "\${heap[@]}" exec-action "\$spec" --cache-limit-gb 1000
    --result "$tmpdir/worker.result" "\${blobs[@]}" \$share \$pipeline)
  if [[ \$theory == rxc:BTheory && ! -e "$state/cutoff-old-key" ]]; then
    printf '%s\n' "\$key" > "$state/cutoff-old-key"
  fi
  if [[ -e "$state/hold-cutoff-lock" && \$theory == rxc:BTheory ]]; then
    (
      source "$SCRIPT_DIR/../../lib/exec_action.sh"
      trap 'cleanup_pids TERM "\${worker_pid:-}" "\${lock_pid:-}"' EXIT
      lock="$tmpdir/worker-cache/action-locks/\${key:0:2}/\$key.lock"
      gate="$tmpdir/cutoff-lock"
      trace="$tmpdir/cutoff.trace"
      hold_exec_action_lock "\$lock" exclusive "\$gate" || exit 1
      strace -f -qq -e trace=fcntl -P "\$lock" -o "\$trace" "\${worker[@]}" &
      worker_pid=\$!
      wait_for_exec_action_lock_conflict "\$trace" "\$worker_pid" ||
        { echo "early-cutoff worker did not wait for the destination lock"; cat "\$trace"; exit 1; }
      old_key=\$(< "$state/cutoff-old-key")
      old_manifest="$tmpdir/worker-cache/actions/\$old_key/manifest"
      mv "\$old_manifest" "\$gate-old-manifest" || exit 1
      : > "\$gate-release"
      wait "\$lock_pid"
      lock_pid=
      rc=0
      wait "\$worker_pid" || rc=\$?
      worker_pid=
      mv "\$gate-old-manifest" "\$old_manifest" || exit 1
      exit "\$rc"
    ) >> "$tmpdir/worker.log" 2>&1 || status=\$?
  else
    "\${worker[@]}" >> "$tmpdir/worker.log" 2>&1 || status=\$?
  fi
  if [[ -e "$state/strip-probe-block" && ( ! -s "$state/strip-probe-block" || "\$(< "$state/strip-probe-block")" == "\$theory" ) ]]; then
    old_log=\$(result_log_hash "$tmpdir/worker.result")
    sed '/^holbuild probe-point/d' "$remote_root/cas/\$old_log" > "$tmpdir/stripped.log"
    new_log=\$(sha256sum "$tmpdir/stripped.log" | cut -d' ' -f1)
    cp "$tmpdir/stripped.log" "$remote_root/cas/\$new_log"
    sed -i "s/^log=\$old_log [0-9]*/log=\$new_log \$(wc -c < "$tmpdir/stripped.log")/" "$tmpdir/worker.result"
  fi
  echo "\$theory \$(grep '^status=' "$tmpdir/worker.result")" >> "$state/results"
  cp "$tmpdir/worker.result" "$state/result-\$key"
  [[ "\$(cat "$state/memory-failure" 2>/dev/null)" != "\$theory" ]] ||
    sed -i 's/^failure=.*/failure=memory/' "$state/result-\$key"
  [[ "\$(cat "$state/cache-completion" 2>/dev/null)" != "\$theory" ]] ||
    sed -i '/^phase-ms=/s/rebuilt:1/rebuilt:0/' "$state/result-\$key"
  if [[ -e "$state/drop-log" ]] || { [[ -e "$state/drop-success-log" ]] && [[ \$status -eq 0 ]]; }; then
    rm -f "$remote_root/cas/\$(result_log_hash "$tmpdir/worker.result")"
  fi
  if [[ -e "$state/optional-log-outage" && \$theory == *:ATheory ]] ||
     { [[ -e "$state/log-outage" ]] && [[ \$theory == "\$(< "$state/log-outage")" ]]; }; then
    echo 500 > "$tmpdir/cache-control/cas-get-status-\$(result_log_hash "$tmpdir/worker.result")"
  fi
  fail_if_missing "$state/fail-missing-built" "\$theory"
  # A remote failure the local source doesn't share: the source heals.
  if [[ \$status -ne 0 && -e "$state/heal" ]]; then
    cp "$state/heal" "\$(cat "$state/heal-to")"
    rm "$state/heal"
  fi
  # A failed action fails the batch, naming the theory or blob it found
  # missing, then the others it found missing.
  if [[ \$status -ne 0 ]]; then
    if [[ -e "$state/keep-going" ]]; then
      touch "$state/failed-batch"
    else
      sed -n 's/^missing=//p; s/^missing-more=//p' "$tmpdir/worker.result" > "$state/missing"
      exit 1
    fi
  fi
done
# Until the next batch, the remote cache takes no entries.
[[ ! -e "$state/refuse-ac-put" ]] || echo 503 > "$tmpdir/cache-control/ac-put-status"
[[ ! -e "$state/failed-batch" ]]
SH
chmod +x "$tmpdir/run-batch"
start_stub_coordinator "$state" "$tmpdir/run-batch"
unreachable="http://127.0.0.1:9"
# Four quick retries rather than the production schedule's minutes.
export HOLBUILD_TEST_RETRY_DELAYS=0,0,0,0

project=$tmpdir/project
write_simple_project "$project" rx
write_theories() {
  local stamp=$1
  write_action_theorem "$project" A bool a_thm "simp[] (* $stamp *)"
  write_action_theorem "$project" B A b_thm "ACCEPT_TAC a_thm (* $stamp *)"
}

expect_exit() {
  local name=$1 expected=$2 status=$3
  if [[ $status != "$expected" ]]; then
    echo "$name exited $status, wanted $expected" >&2
    cat "$tmpdir/$name.log" >&2
    exit 1
  fi
}

run_logged() {
  local name=$1 expected=$2 status=0
  shift 2
  "$@" > "$tmpdir/$name.log" 2>&1 || status=$?
  expect_exit "$name" "$expected" "$status"
}

run() {
  local name=$1 expected=$2
  shift 2
  run_logged "$name" "$expected" exec_action_client "$@"
}

batch_ids() {
  sed -n 's/^holbuild: remote batch //p' "$tmpdir/$1.log"
}

record_action() {
  local key=$1 theory=$2 status=$3 failure=$4 sha=$5 timings=${6:-null} previous=${7:-} worker=${8:-stub}
  local previous_missing=false
  if [[ $previous == missing ]]; then previous=; previous_missing=true; fi
  if [[ -n $sha ]]; then sha=\"$sha\"; else sha=null; fi
  if [[ -n $previous ]]; then previous=\"$previous\"; else previous=null; fi
  printf '{"type": "action", "input_key": "%s", "theory": "%s", "state": "%s", "worker": "%s", "tier": "standard", "attempts": 1, "last_failure": %s, "log_sha256": %s, "timings": %s, "previous_execution_log_sha256": %s, "previous_execution_log_missing": %s}\n' \
    "$key" "$theory" "$status" "$worker" "$failure" "$sha" "$timings" "$previous" "$previous_missing"
}

require_grep_count() {
  local expected=$1 pattern=$2 log=$3
  if [[ $(grep -c "$pattern" "$log") -ne $expected ]]; then
    echo "expected $expected matches for '$pattern' in $log" >&2
    cat "$log" >&2
    exit 1
  fi
}

wait_for_log_line() {
  local pattern=$1 log=$2
  for _ in {1..600}; do
    grep -q "$pattern" "$log" && break
    sleep 0.1
  done
}

copy_project_sources() {
  local source=$1 destination=$2
  mkdir -p "$destination"
  cp -r "$source/src" "$source/holproject.toml" "$destination/"
}

# Match the stub's `watch` digest.
plan_digest() {
  if [[ -z $(find "$project/.holbuild/plan" -maxdepth 1 -type f 2>/dev/null) ]]; then echo absent; return; fi
  find "$project/.holbuild/plan" -maxdepth 1 -type f -print0 | LC_ALL=C sort -z | xargs -0 cat | sha256sum | cut -c1-64
}

write_theories one
echo "$project/.holbuild/plan" > "$state/watch"
HOLBUILD_PLAN_RECORD=on run follow 0 build --remote-exec "$coordinator" BTheory
[[ $(< "$state/b1.watched") == absent ]] || { echo "plan record written before the POST" >&2; exit 1; }
require_grep "holbuild: remote batch b1" "$tmpdir/follow.log"
require_grep "holbuild: remote rx:BTheory: done" "$tmpdir/follow.log"
require_grep_count 1 "remote rx:BTheory: running" "$tmpdir/follow.log"
require_grep "holbuild: remote execution: remote workers finished 2 of 2 theories" "$tmpdir/follow.log"
require_grep "ATheory restored from cache" "$tmpdir/follow.log"
require_grep "BTheory restored from cache" "$tmpdir/follow.log"
require_no_grep "Theory built" "$tmpdir/follow.log"
require_grep_count 2 . "$state/ran"
require_grep "^action .* rx:ATheory$" "$state/b1.batch"
require_grep "^edge " "$state/b1.batch"
if find "$project/.holbuild/action-specs" -type f 2>/dev/null | grep .; then
  echo "build --remote-exec left its uploaded specs" >&2; exit 1
fi
python3 - "$project" <<'PY'
import json,pathlib,sys
records=[json.loads(p.read_text()) for p in (pathlib.Path(sys.argv[1])/'.holbuild/commands').glob('*.json')]
record=next(r for r in records if r['fleet_batches']==['b1'])
assert record['exit_code']==0
assert len(record['fleet_follows'])==1
[submission]=record['fleet_submissions']
assert submission['batch_id']=='b1'
assert record['started_at_ms'] <= submission['submitted_at_ms'] <= record['fleet_follows'][0]['started_at_ms']
phases={p['name']:p for p in record['client_phases']}
assert phases['remote_exec.submit']['started_at_ms'] <= submission['submitted_at_ms'] <= phases['remote_exec.submit']['ended_at_ms']
assert all(record['started_at_ms'] <= p['started_at_ms'] <= p['ended_at_ms'] <= record['ended_at_ms'] for p in record['client_phases'])
results=[a for a in record['fleet_actions'] if a['observation']=='result']
assert len(results)==2
assert all(a['action']['timings']['finished'] >= a['action']['timings']['started'] for a in results)
assert sum(a['action']['timings']['rebuilt'] for a in results)==2
assert record['fleet_history_complete'] is False
assert all(set(a['action'])=={'input_key','state','attempts'} for a in record['fleet_actions'] if a['observation']=='attempt')
assert all(a['deps_heap']=='unknown' for a in record['fleet_actions'] if a['observation']=='attempt')
assert all(a['deps_heap']=='cold' for a in results)
assert record['local_outcomes']['built']==0
assert record['local_outcomes']['restored_remote']==2
PY

[[ $(plan_digest) != absent ]] || { echo "follow wrote no plan record" >&2; exit 1; }

rm "$project"/.holbuild/plan/*
HOLBUILD_PLAN_RECORD=on run cached 0 build --remote-exec "$coordinator" BTheory
require_no_grep "remote batch" "$tmpdir/cached.log"
require_grep "remote execution: nothing to build remotely" "$tmpdir/cached.log"
[[ $(plan_digest) != absent ]] || { echo "an empty batch wrote no plan record" >&2; exit 1; }

write_theories two
record_before=$(plan_digest)
requests_before=$(wc -l < "$state/requests.log")
HOLBUILD_PLAN_RECORD=on run detach 0 build --remote-exec "$coordinator" --detach BTheory
require_submit_probes "$state/requests.log" "$requests_before" false
require_grep "holbuild: remote batch b2" "$tmpdir/detach.log"
rm "$state/watch"
[[ $(< "$state/b2.watched") == "$record_before" ]] || { echo "plan record changed before the POST" >&2; exit 1; }
record_after=$(plan_digest)
[[ $record_after != absent && $record_after != "$record_before" ]] || { echo "detach wrote no new plan record" >&2; exit 1; }
require_no_grep "Theory built\|restored from cache" "$tmpdir/detach.log"
run attach 0 build --remote-exec "$coordinator" --attach b2 BTheory
require_grep "BTheory restored from cache" "$tmpdir/attach.log"
require_no_grep "Theory built" "$tmpdir/attach.log"
require_grep_count 2 '^POST' "$state/requests.log"

# Remote-only retries to let a restarting coordinator recover before exiting 75.
write_theories three
run unreachable-only 75 build --remote-exec "$unreachable" --remote-only BTheory
require_grep "remote execution: could not reach the coordinator at $unreachable" "$tmpdir/unreachable-only.log"
require_grep_count 4 "could not reach the coordinator at $unreachable.*; retrying" "$tmpdir/unreachable-only.log"
require_no_grep "Theory built" "$tmpdir/unreachable-only.log"
run unreachable 0 build --remote-exec "$unreachable" BTheory
require_no_grep "retrying" "$tmpdir/unreachable.log"
require_grep "building locally" "$tmpdir/unreachable.log"
require_grep "BTheory built" "$tmpdir/unreachable.log"

write_theories four
touch "$state/refuse"
run refused-only 75 build --remote-exec "$coordinator" --remote-only BTheory
require_grep "coordinator refused the batch (HTTP 400): .*batch refused by the stub" "$tmpdir/refused-only.log"
run refused-detach 1 build --remote-exec "$coordinator" --detach BTheory
require_no_grep "Theory built" "$tmpdir/refused-detach.log"
run refused-only-detach 1 build --remote-exec "$coordinator" --remote-only --detach BTheory
require_no_grep "Theory built" "$tmpdir/refused-only-detach.log"
run refused 0 build --remote-exec "$coordinator" BTheory
require_grep "BTheory built" "$tmpdir/refused.log"
rm "$state/refuse"

write_theories five
touch "$state/drop"
run dropped 0 build --remote-exec "$coordinator" BTheory
require_grep "lost the event stream for batch b3; reattaching" "$tmpdir/dropped.log"
require_grep "remote execution: remote workers finished 2 of 2 theories" "$tmpdir/dropped.log"
require_grep "BTheory restored from cache" "$tmpdir/dropped.log"
require_no_grep "Theory built\|building locally" "$tmpdir/dropped.log"
write_theories five-down
touch "$state/down"
run down 0 build --remote-exec "$coordinator" BTheory
require_grep_count 4 "answered HTTP 503 to the event stream for batch b4.*; reattaching" "$tmpdir/down.log"
require_grep "could not cancel remote batch b4 (HTTP 503)" "$tmpdir/down.log"
require_grep "the coordinator reported no theories; building locally" "$tmpdir/down.log"
require_grep "BTheory built" "$tmpdir/down.log"
write_theories five-down-only
run down-only 75 build --remote-exec "$coordinator" --remote-only --priority 17 --speculative-loading=5 BTheory
require_grep "the coordinator reported no theories; reattach with --attach b5 --priority 17 --speculative-loading=5$" \
  "$tmpdir/down-only.log"
require_no_grep "^POST /v1/batches/b5/cancel " "$state/requests.log"
rm "$state/down"
run unknown-only 75 build --remote-exec "$coordinator" --remote-only --attach nope BTheory
require_grep "batch nope can't be followed (HTTP 404): .*no such batch.*, cancelled the batch" "$tmpdir/unknown-only.log"
require_grep "^POST /v1/batches/nope/cancel " "$state/requests.log"
require_no_grep "reattach" "$tmpdir/unknown-only.log"
run unknown 0 build --remote-exec "$coordinator" --attach nope BTheory
require_grep "batch nope can't be followed (HTTP 404): .*, cancelled the batch; building locally" "$tmpdir/unknown.log"
[[ $(grep -c "^POST /v1/batches/nope/cancel " "$state/requests.log") -eq 2 ]] || { echo "wanted a cancel of batch nope from each of unknown-only and unknown" >&2; exit 1; }

write_theories five-skip
touch "$state/skip"
run skipped-only 75 build --remote-exec "$coordinator" --remote-only BTheory
require_grep "ATheory is not in the remote cache, and --remote-only builds nothing locally" "$tmpdir/skipped-only.log"
require_no_grep "Theory built" "$tmpdir/skipped-only.log"
rm "$state/skip"

# A proof failure with no log stays a failure even if its local diagnostic
# retry succeeds. --remote-only requests diagnostics without running HOL.
write_theories six
touch "$state/fail"
run failed-only 75 build --remote-exec "$coordinator" --remote-only BTheory
require_grep "remote rx:ATheory: failed (proof)" "$tmpdir/failed-only.log"
require_grep "holbuild: remote rx:ATheory: dependency heap unknown" "$tmpdir/failed-only.log"
require_grep "remote execution: batch b7 failed: an action failed; remote workers finished 0 of 2 theories" "$tmpdir/failed-only.log"
run failed 1 build --remote-exec "$coordinator" BTheory
require_grep "could not fetch the failed theory's build log; building ATheory locally" "$tmpdir/failed.log"
require_grep "ATheory failed remotely: proof" "$tmpdir/failed.log"
require_grep "BTheory built" "$tmpdir/failed.log"
require_no_grep "^POST /v1/batches/b8/cancel " "$state/requests.log"
rm "$state/fail"

write_theories ended
touch "$state/ended"
run ended 0 build --remote-exec "$coordinator" BTheory
require_grep "^POST /v1/batches/b9/cancel " "$state/requests.log"
require_grep "the coordinator reported no theories; building locally" "$tmpdir/ended.log"
require_no_grep "cancel" "$tmpdir/ended.log"
rm "$state/ended"

# A forced or traced action runs plain, so its batch must wait for parents.
(
  project=$tmpdir/speculative-force
  write_simple_project "$project" rxspeculative
  write_theories speculative-force
  for mode in ordinary --force=theory --force=project --trace-steps; do
    flags=()
    [[ $mode == ordinary ]] || flags=("$mode")
    run speculative-force 0 build --remote-exec "$coordinator" --detach \
      --speculative-loading=8 "${flags[@]}" BTheory
    batch_file="$state/$(batch_ids speculative-force).batch"
    parent=$(action_field "$batch_file" rxspeculative:ATheory 2)
    child=$(action_field "$batch_file" rxspeculative:BTheory 2)
    require_grep "^edge $child $parent$" "$batch_file"
    awk '/^POST \/v1\/batches\?/ {last = $0} END {print last}' "$state/requests.log" > "$tmpdir/submission"
    if [[ $mode == ordinary ]]; then
      require_grep 'speculative_loading=8&' "$tmpdir/submission"
    else
      require_no_grep 'speculative_loading=' "$tmpdir/submission"
    fi
    if [[ $mode == --force=theory ]]; then
      parent_spec=$(action_field "$batch_file" rxspeculative:ATheory 4)
      child_spec=$(action_field "$batch_file" rxspeculative:BTheory 4)
      require_no_grep '^option force=true$' "$remote_root/cas/$parent_spec"
      require_grep '^option force=true$' "$remote_root/cas/$child_spec"
    fi
  done
)

write_action_theorem "$project" C bool c_thm 'simp[] (* one *)'
HOLBUILD_CACHE_TRACE=1 run settled 0 build --remote-exec "$coordinator" BTheory CTheory
require_grep "up to date during the batch: 2 of 2 nodes outside it" "$tmpdir/settled.log"
require_grep "CTheory restored from cache" "$tmpdir/settled.log"
require_no_grep "ATheory restored" "$tmpdir/settled.log"
require_no_grep "BTheory restored" "$tmpdir/settled.log"
# ATheory's metadata gone and its data altered: the check finds it out of date
# but BTheory, whose check reads ATheory's generated module, up to date.  The
# restore replaces ATheory's data, and BTheory isn't taken as checked.
cp "$project/.holbuild/obj/src/ATheory.dat" "$tmpdir/ATheory.dat"
rm "$project/.holbuild/dep/rx/src/AScript.sml.key"
rm "$project/.holbuild/obj/src/ATheory.dat"
{ cat "$tmpdir/ATheory.dat"; printf '\n'; } > "$project/.holbuild/obj/src/ATheory.dat"
write_action_theorem "$project" C bool c_thm 'simp[] (* two *)'
HOLBUILD_CACHE_TRACE=1 run settled-ancestor 0 build --remote-exec "$coordinator" BTheory CTheory
require_grep "up to date during the batch: 0 of 2 nodes outside it" "$tmpdir/settled-ancestor.log"
require_grep "ATheory restored from cache" "$tmpdir/settled-ancestor.log"
cmp "$tmpdir/ATheory.dat" "$project/.holbuild/obj/src/ATheory.dat"
rm "$project/src/CScript.sml"

interrupt() {
  local name=$1
  shift
  (cd "$project" && exec "$HOLBUILD_BIN" --remote-cache "$remote_url" "$@") > "$tmpdir/$name.log" 2>&1 &
  local pid=$!
  wait_for_log_line "remote rx:ATheory: running" "$tmpdir/$name.log"
  require_grep "remote rx:ATheory: running" "$tmpdir/$name.log"
  local targets
  # Signal holbuild itself when the runner wraps it to record timings.
  targets=$(pgrep -x holbuild -P "$pid" || echo "$pid")
  # shellcheck disable=SC2086
  kill -TERM $targets
  set +e
  wait "$pid"
  local status=$?
  set -e
  [[ $status -eq 1 ]] || { echo "$name exited $status after SIGTERM, wanted 1" >&2; cat "$tmpdir/$name.log" >&2; exit 1; }
}
write_theories interrupted
touch "$state/hang"
interrupt interrupted build --remote-exec "$coordinator" BTheory
batch=$(batch_ids interrupted)
require_grep "^POST /v1/batches/$batch/cancel " "$state/requests.log"
require_grep "holbuild: cancelled remote batch $batch" "$tmpdir/interrupted.log"
require_grep "holbuild: interrupted" "$tmpdir/interrupted.log"
require_no_grep "Theory built" "$tmpdir/interrupted.log"
interrupt interrupted-only build --remote-exec "$coordinator" --remote-only BTheory
batch=$(batch_ids interrupted-only)
require_grep "^POST /v1/batches/$batch/cancel " "$state/requests.log"
require_grep "holbuild: cancelled remote batch $batch" "$tmpdir/interrupted-only.log"
# Where the stopped run started, which the followed stream never said, comes from a read after the cancel.
echo cold > "$state/deps-heap"
interrupt interrupted-heap build --remote-exec "$coordinator" BTheory
rm "$state/deps-heap"
python3 - "$project" "$(batch_ids interrupted-heap)" <<'PY'
import json,pathlib,sys
records=[json.loads(p.read_text()) for p in (pathlib.Path(sys.argv[1])/'.holbuild/commands').glob('*.json')]
record=next(r for r in records if r['fleet_batches']==[sys.argv[2]])
assert [a['deps_heap'] for a in record['fleet_actions'] if a['observation']=='attempt']==['cold'], record['fleet_actions']
PY
rm "$state/hang"

run forced-only 0 build --remote-exec "$coordinator" --remote-only --force BTheory
require_grep "remote execution: remote workers finished 2 of 2 theories" "$tmpdir/forced-only.log"
run forced 0 build --remote-exec "$coordinator" --force BTheory
require_no_grep "BTheory built\|building locally" "$tmpdir/forced.log"

write_theories cut
touch "$state/cut"
run cut 0 build --remote-exec "$coordinator" BTheory
require_grep 'lost the event stream for batch b[0-9]*: {"type": "action", "input_key"curl: (18) .*; reattaching' "$tmpdir/cut.log"
require_grep "remote execution: remote workers finished 2 of 2 theories" "$tmpdir/cut.log"
require_no_grep "remote ?" "$tmpdir/cut.log"

# A stream that only repeats states it sent before breaking is no progress:
# after the first stream, the retries run out and the build goes local,
# rather than reattaching for as long as the streams keep breaking.
write_theories replay
echo 10 > "$state/replay"
run replay 0 build --remote-exec "$coordinator" BTheory
require_grep_count 5 "lost the event stream for batch b[0-9]*: curl: (18) .*; reattaching" "$tmpdir/replay.log"
require_grep "remote workers finished 0 of 1 theories, cancelled the batch; building locally" "$tmpdir/replay.log"
require_grep "BTheory built" "$tmpdir/replay.log"
rm "$state/replay"

printf 'header = "Authorization: Bearer stub-token"\n' > "$tmpdir/coordinator.curl"
write_theories seven
HOLBUILD_REMOTE_EXEC_CURL_CONFIG=$tmpdir/coordinator.curl run auth 0 build --remote-exec "$coordinator" BTheory
require_grep "^POST /v1/batches?probe=true Bearer stub-token$" "$state/requests.log"

write_theories ledger
run ledger-seed 0 build --remote-exec "$coordinator" --remote-only BTheory
[[ -n $(ls "$HOLBUILD_CACHE/remote-ledger") ]] || { echo "the export left no remote ledger" >&2; exit 1; }
ledger_file=$(ls "$HOLBUILD_CACHE"/remote-ledger/* | grep -v '\.lock$')
[[ $(head -n 1 "$ledger_file") =~ ^#started\ [0-9]+$ ]] || { cat "$ledger_file" >&2; exit 1; }
# The specs it uploaded aren't in it: no later export has the same spec.
batch=$(batch_ids ledger-seed)
for spec in $(awk '$1 == "action" { print $4 }' "$state/$batch.batch"); do
  require_no_grep "^blob $spec$" "$ledger_file"
done
# --remote-only builds nothing locally, but its workers build pipelined
# whatever the local rule would pipeline: ATheory, not the target BTheory.
[[ $(awk '$1 == "action" && $5 ~ /ATheory$/' "$state/$batch.batch" | wc -l) -eq 1 ]] ||
  { cat "$state/$batch.batch" >&2; exit 1; }
while read -r spec theory; do
  case $theory in
    *ATheory) require_grep '^option pipeline=true$' "$remote_root/cas/$spec" ;;
    *) require_no_grep '^option pipeline=true$' "$remote_root/cas/$spec" ;;
  esac
done < <(awk '$1 == "action" { print $4, $5 }' "$state/$batch.batch")
# A build with nothing to do doesn't read the ledger: a FIFO in its place
# would block the read.
cp "$ledger_file" "$tmpdir/ledger.seed"
rm "$ledger_file"
mkfifo "$ledger_file"
(cd "$project" && timeout 120 "$HOLBUILD_BIN" --remote-cache "$remote_url" build --remote-exec "$coordinator" --remote-only BTheory) \
  > "$tmpdir/ledger-noop.log" 2>&1 || { cat "$tmpdir/ledger-noop.log" >&2; exit 1; }
[[ -p "$ledger_file" ]] || { echo "the no-op build replaced the ledger" >&2; exit 1; }
rm "$ledger_file"
cp "$tmpdir/ledger.seed" "$ledger_file"
# The ledger is the cache root's, so another directory of the project, as a
# fresh worktree is, doesn't ask about the blob of the unchanged BScript.sml
# again; the changed AScript.sml it uploads.
copy=$tmpdir/project-copy
copy_project_sources "$project" "$copy"
sed -i 's/(\* ledger \*)/(* ledger-copy *)/' "$copy/src/AScript.sml"
b_source=$(sha256sum "$copy/src/BScript.sml" | cut -d' ' -f1)
a_copy_source=$(sha256sum "$copy/src/AScript.sml" | cut -d' ' -f1)
: > "$request_log"
project=$copy run ledger-copy 0 build --remote-exec "$coordinator" --remote-only BTheory
require_grep "remote execution: remote workers finished 2 of 2 theories" "$tmpdir/ledger-copy.log"
require_no_grep "^\(HEAD\|PUT\) /cas/$b_source$" "$request_log"
require_grep "^PUT /cas/$a_copy_source$" "$request_log"
[[ ! -e "$copy/.holbuild/remote-ledger" ]] || { echo "the copy kept a ledger of its own" >&2; exit 1; }
# The export looks entries up by binary search over the ledger's lines, matching
# whole lines only: BScript.sml's blob is found as the first entry, and as the
# last line without a newline.  Out of order it is missed, so the export checks
# it again, and the build records the ledger sorted again.
b_entry="blob $b_source"
b_line=$(grep -nxF "$b_entry" "$ledger_file" | cut -d: -f1)
[[ -n "$b_line" && $(wc -l < "$ledger_file") -gt 1 ]] || { cat "$ledger_file" >&2; exit 1; }
cp "$ledger_file" "$tmpdir/ledger.sorted"
# Without its metadata, the copy can't cut BTheory off, so both export.
ledger_copy_build() {
  sed -i "s/(\* ledger[^*]*\*)/(* $1 *)/" "$copy/src/AScript.sml"
  rm -r "$copy/.holbuild/dep"
  : > "$request_log"
  project=$copy run "$1" 0 build --remote-exec "$coordinator" --remote-only BTheory
  require_grep "remote execution: remote workers finished 2 of 2 theories" "$tmpdir/$1.log"
}
{ head -n 1 "$tmpdir/ledger.sorted"; tail -n +"$b_line" "$tmpdir/ledger.sorted"; } > "$ledger_file"
ledger_copy_build ledger-first
require_no_grep "^\(HEAD\|PUT\) /cas/$b_source$" "$request_log"
head -n "$b_line" "$tmpdir/ledger.sorted" | head -c -1 > "$ledger_file"
ledger_copy_build ledger-last
require_no_grep "^\(HEAD\|PUT\) /cas/$b_source$" "$request_log"
# A long line sorting after every entry sits between the search and the
# misplaced last line, so no search reaches it.
{ grep -vxF "$b_entry" "$tmpdir/ledger.sorted"; printf '~%.0s' {1..200}; echo; echo "$b_entry"; } > "$ledger_file"
ledger_copy_build ledger-unsorted
require_grep "^\(HEAD\|PUT\) /cas/$b_source$" "$request_log"
LC_ALL=C sort -c "$ledger_file" || { cat "$ledger_file" >&2; exit 1; }
grep -qxF "$b_entry" "$ledger_file" || { cat "$ledger_file" >&2; exit 1; }
sed -i '/^~/d' "$ledger_file"
# A ledger started 12 hours ago counts as empty, as does one without its
# "#started" line, which older holbuilds wrote: the export uploads
# BScript.sml's blob again, by PUT although the remote cache holds it, and the
# build starts the ledger anew.
cp "$ledger_file" "$tmpdir/ledger.sorted"
for stale in expired legacy; do
  { [[ $stale == legacy ]] || echo "#started $(( $(date +%s) - 43200 ))"; grep -v '^#' "$tmpdir/ledger.sorted"; } > "$ledger_file"
  before=$(date +%s)
  ledger_copy_build "ledger-$stale"
  require_grep "^PUT /cas/$b_source$" "$request_log"
  require_no_grep "^HEAD /cas/$b_source$" "$request_log"
  started=$(sed -n '1s/^#started //p' "$ledger_file")
  [[ -n $started && $started -ge $before ]] || { cat "$ledger_file" >&2; exit 1; }
done
cp "$tmpdir/ledger.sorted" "$ledger_file"
# A forced BTheory uploads its spec every time.  The first learns that the
# remote cache holds ATheory; the second learns nothing, so doesn't record
# the ledger.
forced_copy_build() {
  : > "$request_log"
  project=$copy run "$1" 0 build --remote-exec "$coordinator" --remote-only --force=theory BTheory
  require_grep "remote execution: remote workers finished 1 of 1 theories" "$tmpdir/$1.log"
  local batch spec
  batch=$(sed -n 's/^holbuild: remote batch //p' "$tmpdir/$1.log")
  spec=$(awk '$1 == "action" { print $4 }' "$state/$batch.batch")
  require_grep "^\(HEAD\|PUT\) /cas/$spec$" "$request_log"
}
forced_copy_build ledger-forced
touch -d '2000-01-01' "$ledger_file"
forced_copy_build ledger-forced-again
[[ $(stat -c %Y "$ledger_file") == $(date -d '2000-01-01' +%s) ]] ||
  { echo "a build that learned nothing recorded the ledger" >&2; exit 1; }
cp "$ledger_file" "$tmpdir/ledger.sorted"
# Rewriting the ledger keeps when it was started, past the cap (below) too:
# else a ledger in steady use would never expire.
started="#started $(( $(date +%s) - 3600 ))"
sed -i "1s/.*/$started/" "$tmpdir/ledger.sorted"
cp "$tmpdir/ledger.sorted" "$ledger_file"
ledger_copy_build ledger-started
[[ $(head -n 1 "$ledger_file") == "$started" ]] || { head -n 1 "$ledger_file" >&2; exit 1; }
# Past 100000 entries, the build recording the ledger keeps only the entries it
# used or learned: BScript.sml's blob, which it used, and the new
# AScript.sml's, which it learned, but none of the filler.
filler() { seq -f "blob f%063g" 1 100000; }
{ cat "$tmpdir/ledger.sorted"; filler; } | LC_ALL=C sort > "$ledger_file"
ledger_copy_build ledger-cap
a_copy_source=$(sha256sum "$copy/src/AScript.sml" | cut -d' ' -f1)
LC_ALL=C sort -c "$ledger_file" || { cat "$ledger_file" >&2; exit 1; }
require_no_grep "^blob f" "$ledger_file"
grep -qxF "$b_entry" "$ledger_file" || { cat "$ledger_file" >&2; exit 1; }
grep -qxF "blob $a_copy_source" "$ledger_file" || { cat "$ledger_file" >&2; exit 1; }
[[ $(head -n 1 "$ledger_file") == "$started" ]] || { head -n 1 "$ledger_file" >&2; exit 1; }
# Each entry kept was in the ledger, or one the build asked the remote cache about.
while read -r kind hash; do
  [[ $kind != "#started" ]] || continue
  grep -qxF "$kind $hash" "$tmpdir/ledger.sorted" || grep -q "^\(HEAD\|PUT\) /cas/$hash$" "$request_log" ||
    { echo "the ledger kept $kind $hash, which the build didn't use" >&2; exit 1; }
done < "$ledger_file"
# Another build forgets the ledger and fills it past the limit while this one
# runs: BScript.sml's blob, which this build used, doesn't come back.
cp "$tmpdir/ledger.sorted" "$ledger_file"
printf 'rm %q\n{ echo "#started $(date +%%s)"; seq -f "blob f%%063g" 1 100001; } > %q\n' "$ledger_file" "$ledger_file" > "$state/on-submit"
ledger_copy_build ledger-forget-race
rm "$state/on-submit"
require_no_grep "^blob f" "$ledger_file"
require_no_grep "^$b_entry$" "$ledger_file"
cp "$tmpdir/ledger.sorted" "$ledger_file"
# ATheory changes and BScript.sml doesn't, so its blob is remembered.  Without
# its metadata, the client can't cut BTheory off itself.
sed -i 's/(\* ledger \*)/(* ledger-a *)/' "$project/src/AScript.sml"
rm -r "$project/.holbuild/dep"
b_source=$(sha256sum "$project/src/BScript.sml" | cut -d' ' -f1)
rm "$remote_root/cas/$b_source" "$tmpdir/worker-cache/blobs/$b_source"
run ledger 0 build --remote-exec "$coordinator" --remote-only BTheory
require_grep "still missing blob $b_source after 3 attempts; .*; resubmitting$" "$tmpdir/ledger.log"
require_grep "remote execution: remote workers finished 1 of 1 theories" "$tmpdir/ledger.log"
[[ -f "$remote_root/cas/$b_source" ]] || { echo "the resubmission did not upload BScript.sml again" >&2; exit 1; }

run no-url 1 build --remote-only BTheory
require_grep "need --remote-exec URL" "$tmpdir/no-url.log"
run both 1 build --remote-exec "$coordinator" --detach --attach b1 BTheory
require_grep "exclude each other" "$tmpdir/both.log"
run url-missing 1 build --remote-exec --remote-only BTheory
require_grep "remote-exec requires URL" "$tmpdir/url-missing.log"
run id-missing 1 build --remote-exec "$coordinator" --attach --remote-only BTheory
require_grep "attach requires BATCH-ID" "$tmpdir/id-missing.log"
run trace 0 build --remote-exec "$coordinator" --remote-only --trace-steps BTheory
require_grep "proof step trace log:" "$tmpdir/trace.log"
require_grep "holbuild proof-ir trace:" "$tmpdir/trace.log"

# A marked build prints the handles of what the workers ran.
write_theories marked
write_action_theorem "$project" B A b_thm "cheat (* marked *)"
mkdir "$tmpdir/header-child"
ln -s "$tmpdir/header-child" "$project/.holbuild/header-link"
HOLBUILD_REMOTE_EXEC_CURL_CONFIG=.holbuild/header-link/../coordinator.curl \
  run marked 0 build --remote-exec "$coordinator" --remote-only --probes-may-follow BTheory
require_grep "remote execution: remote workers finished" "$tmpdir/marked.log"
require_grep_count 1 "holbuild probe-point.*decl=b_thm" "$tmpdir/marked.log"
require_no_grep "building locally" "$tmpdir/marked.log"
record=$(python3 - "$project" "$(batch_ids marked)" "$tmpdir" <<'PY'
import json
import sys
from pathlib import Path

project, batch, scratch = sys.argv[1:]
for path in (Path(project) / ".holbuild/commands").glob("*.json"):
    if json.loads(path.read_text())["fleet_batches"] == [batch]:
        print(path)
        break
else:
    raise AssertionError("missing marked build command record")

root = Path(scratch)
handle, = (line for line in (root / "marked.log").read_text().splitlines()
           if line.startswith("holbuild probe-point\t"))
fields = dict(field.split("=", 1) for field in handle.split("\t")[1:])
(root / "marked.call").write_text(
    f"holbuild-call-request-v1\nhandle={handle}\nfile={fields['file']}\n"
    f"deps={fields['deps']}\nentry=Solver.run\narguments={'a' * 64}\n"
    "invocation=recorded-headers\n"
)
PY
)
(cd "$tmpdir" && run_logged call-record-headers 1 "$HOLBUILD_BIN" --remote-cache "$remote_url" \
  call --build-record "$record" --request "$tmpdir/marked.call" --results "$tmpdir/marked.results")
require_grep '^POST /v1/calls Bearer stub-token$' "$state/requests.log"
# A worker whose log holds no block did not check for points.
write_action_theorem "$project" B A b_thm "cheat (* unchecked *)"
: > "$state/strip-probe-block"
run unchecked 1 build --remote-exec "$coordinator" --remote-only --probes-may-follow BTheory
rm "$state/strip-probe-block"
require_grep "has no probe-points block" "$tmpdir/unchecked.log"
# A passing marked target whose own log can't be fetched fails the build
# instead of falling back to a local build that would run no proof.
write_theories passed-log-outage
echo rx:BTheory > "$state/log-outage"
run passed-log-outage 1 build --remote-exec "$coordinator" --probes-may-follow BTheory
rm "$state/log-outage"
require_grep "could not fetch the remote build log" "$tmpdir/passed-log-outage.log"
require_no_grep "building.*locally" "$tmpdir/passed-log-outage.log"
write_theories passed-log-hashless
echo rx:BTheory > "$state/missing-log-hash"
run passed-log-hashless 1 build --remote-exec "$coordinator" --remote-only --probes-may-follow BTheory
rm "$state/missing-log-hash"
require_grep 'reported no log hash for required theory rx:BTheory' "$tmpdir/passed-log-hashless.log"

# An independent worker failure cannot turn a marked execution without
# a log into an ordinary local fallback.
write_theories failed-batch-hashless
write_action_theorem "$project" C bool c_thm 'NO_TAC'
echo rx:BTheory > "$state/missing-log-hash"
echo rx:CTheory > "$state/memory-failure"
: > "$state/keep-going"
run failed-batch-hashless 1 build --remote-exec "$coordinator" --probes-may-follow BTheory CTheory
require_grep 'remote rx:CTheory: failed (memory)' "$tmpdir/failed-batch-hashless.log"
require_grep 'reported no log hash for required theory rx:BTheory' "$tmpdir/failed-batch-hashless.log"
require_no_grep 'building.*locally' "$tmpdir/failed-batch-hashless.log"
require_grep 'c_thm' "$project/.holbuild/logs/current/rx/CTheory/build.log"
for mode in fallback remote-only; do
  failure_case="failed-batch-hashless-$mode"
  flags=()
  if [[ $mode == remote-only ]]; then flags+=(--remote-only); fi
  write_theories "$failure_case"
  run "$failure_case" 1 --json build --remote-exec "$coordinator" "${flags[@]}" --probes-may-follow BTheory CTheory
  require_grep '"event":"node_failed".*"target":"CTheory".*"kind":"memory"' "$tmpdir/$failure_case.log"
  require_grep 'reported no log hash for required theory rx:BTheory' "$tmpdir/$failure_case.log"
done
rm "$state/memory-failure"
write_theories failed-batch-hashless-proof
run failed-batch-hashless-proof 1 --json build --remote-exec "$coordinator" --remote-only --probes-may-follow BTheory CTheory
require_grep '"event":"node_failed".*"target":"CTheory".*"theorem":"c_thm"' "$tmpdir/failed-batch-hashless-proof.log"
require_grep 'reported no log hash for required theory rx:BTheory' "$tmpdir/failed-batch-hashless-proof.log"
rm "$state/missing-log-hash" "$state/keep-going" "$project/src/CScript.sml"
write_theories cut

# With --remote-only, a HOL toolchain that no cache holds is an error (exit
# status 75) rather than a local HOL build.
fake_hol=$tmpdir/fake-hol
write_fake_hol "$fake_hol"
fake_rev=$(init_git_repo "$fake_hol")
mkdir -p "$tmpdir/fake-project"
cat > "$tmpdir/fake-project/holproject.toml" <<TOML
[holbuild]
schema = 2
minimum_version = "0.10.0"

[project]
name = "rx-fake"

[dependencies.hol]
git = "$fake_hol"
rev = "$fake_rev"
TOML
: > "$tmpdir/fake-build-count"
set +e
(cd "$tmpdir/fake-project" &&
  HOLBUILD_CACHE=$tmpdir/fake-cache \
  HOLBUILD_TEST_BUILD_COUNT=$tmpdir/fake-build-count \
  "$HOLBUILD_BIN" --remote-cache "$remote_url" build --remote-exec "$coordinator" --remote-only) \
  > "$tmpdir/toolchain-only.log" 2>&1
status=$?
# The same without the build command word.
(cd "$tmpdir/fake-project" &&
  HOLBUILD_CACHE=$tmpdir/fake-cache \
  HOLBUILD_TEST_BUILD_COUNT=$tmpdir/fake-build-count \
  "$HOLBUILD_BIN" --remote-cache "$remote_url" --remote-exec "$coordinator" --remote-only ATheory) \
  > "$tmpdir/toolchain-only-implicit.log" 2>&1
implicit_status=$?
set -e
for name in toolchain-only toolchain-only-implicit; do
  [[ $name == toolchain-only ]] && code=$status || code=$implicit_status
  expect_exit "$name" 75 "$code"
  require_grep 'seed this cache with holbuild buildhol' "$tmpdir/$name.log"
done
[[ ! -s "$tmpdir/fake-build-count" ]] || { cat "$tmpdir/fake-build-count" >&2; exit 1; }

cat >> "$project/holproject.toml" <<TOML

[run]
loads = ["BTheory"]
TOML
printf 'val _ = (BTheory.b_thm; print "RUN_REMOTE_OK\\n");\n' > "$tmpdir/run-script.sml"
printf 'val _ = (BTheory.b_thm; print "REPL_REMOTE_OK\\n");\n' > "$tmpdir/repl-input.sml"
write_theories run
: > "$state/ran"
run run-remote 0 run --remote-exec "$coordinator" "$tmpdir/run-script.sml"
require_grep "holbuild: remote batch b[0-9]*$" "$tmpdir/run-remote.log"
require_grep "remote execution: remote workers finished 2 of 2 theories" "$tmpdir/run-remote.log"
require_grep "BTheory restored from cache" "$tmpdir/run-remote.log"
require_no_grep "Theory built" "$tmpdir/run-remote.log"
require_grep "RUN_REMOTE_OK" "$tmpdir/run-remote.log"
require_grep_count 2 . "$state/ran"
write_theories repl
run repl-remote 0 repl --remote-exec "$coordinator" --remote-only < "$tmpdir/repl-input.sml"
require_grep "remote execution: remote workers finished 2 of 2 theories" "$tmpdir/repl-remote.log"
require_no_grep "Theory built" "$tmpdir/repl-remote.log"
require_grep "REPL_REMOTE_OK" "$tmpdir/repl-remote.log"

write_theories run-unreachable
run run-unreachable 0 run --remote-exec "$unreachable" "$tmpdir/run-script.sml"
require_grep "could not reach the coordinator at $unreachable.*; building locally" "$tmpdir/run-unreachable.log"
require_grep "BTheory built" "$tmpdir/run-unreachable.log"
require_grep "RUN_REMOTE_OK" "$tmpdir/run-unreachable.log"
write_theories repl-unreachable
run repl-unreachable-only 75 repl --remote-exec "$unreachable" --remote-only < "$tmpdir/repl-input.sml"
require_grep "remote execution: could not reach the coordinator at $unreachable" "$tmpdir/repl-unreachable-only.log"
require_no_grep "Theory built\|REPL_REMOTE_OK" "$tmpdir/repl-unreachable-only.log"

run run-no-url 1 run --remote-only "$tmpdir/run-script.sml"
require_grep "remote-only needs --remote-exec URL" "$tmpdir/run-no-url.log"
run repl-url-missing 1 repl --remote-exec --remote-only < /dev/null
require_grep "remote-exec requires URL" "$tmpdir/repl-url-missing.log"
run run-from-flag 1 run --from --remote-only --remote-exec "$coordinator" "$tmpdir/run-script.sml"
require_grep "from requires THEORY" "$tmpdir/run-from-flag.log"

generated=$tmpdir/generated
write_simple_project "$generated" rxgen
cat >> "$generated/holproject.toml" <<'TOML'

[actions.UseLib]
deps = ["GenTheory"]
TOML
cat > "$generated/src/GenScript.sml" <<SML
Theory Gen

fun holbuild_extra_outputs (_ : string list) = ();
val () = holbuild_extra_outputs ["GenML.sml"];
val () = let val out = TextIO.openOut "GenML.sml"
         in TextIO.output (out, "structure GenML = struct local val generatedUnused = 0 in val x = 42 end end\n"); TextIO.closeOut out end;
SML
cat > "$generated/src/UseLib.sml" <<SML
structure UseLib = struct
local val consumerUnused = 0 in val y = GenML.x + 1 end
end
SML
: > "$state/requests.log"
(cd "$generated" && "$HOLBUILD_BIN" --remote-cache "$remote_url" build --remote-exec "$coordinator" --detach UseLib) \
  > "$tmpdir/generated-detach.log" 2>&1 && { cat "$tmpdir/generated-detach.log" >&2; exit 1; }
require_grep "remote execution: theories that write SML sources build before the rest is planned" "$tmpdir/generated-detach.log"
require_no_grep "GenTheory built" "$tmpdir/generated-detach.log"
project=$generated run generated-only 75 build --remote-exec "$coordinator" --remote-only --attach genb UseLib
require_grep "remote execution: batch genb can't be followed (HTTP 404)" "$tmpdir/generated-only.log"
require_grep "build before the rest is planned; restoring from the cache" "$tmpdir/generated-only.log"
require_no_grep "^POST /v1/batches" "$state/requests.log"
: > "$state/requests.log"
require_no_grep "GenTheory built" "$tmpdir/generated-only.log"
project=$generated run generated 0 build --remote-exec "$coordinator" --remote-only --library-warnings UseLib
require_grep "remote execution: remote workers finished 1 of 1 theories" "$tmpdir/generated.log"
require_grep "GenTheory restored from cache" "$tmpdir/generated.log"
require_grep "UseLib built" "$tmpdir/generated.log"
require_grep 'UseLib.sml:.*warning: Value identifier (consumerUnused) has not been referenced' "$tmpdir/generated.log"
require_no_grep 'GenML.sml:.*warning:.*generatedUnused' "$tmpdir/generated.log"
require_no_grep "GenTheory built" "$tmpdir/generated.log"
gen_batch=$(batch_ids generated | head -n 1)
gen_key=$(action_field "$state/$gen_batch.batch" rxgen:GenTheory 2)
gen_log_sha=$(result_log_hash "$state/result-$gen_key")
gen_log=$generated/.holbuild/logs/current/rxgen/GenTheory/build.log
# Replay the original execution as a real coordinator does on attachment.
{
  record_action "$gen_key" rxgen:GenTheory done null "$gen_log_sha" '{"rebuilt":1}'
  record_action "$(printf '%064d' 0)" rxgen:OutsideTheory done null "$gen_log_sha" '{"rebuilt":1}'
  printf '%s\n' '{"type": "batch", "state": "done", "failure": null}'
} > "$state/$gen_batch.events"
rm "$generated/src/GenML.sml" "$gen_log"
: > "$state/requests.log"
project=$generated run generated-done 0 build --remote-exec "$coordinator" --remote-only --attach "$gen_batch" UseLib
require_grep "remote execution: batch $gen_batch finished; theories that write SML sources build before the rest is planned; restoring from the cache" \
  "$tmpdir/generated-done.log"
require_grep "GenTheory restored from cache" "$tmpdir/generated-done.log"
cmp "$remote_root/cas/$gen_log_sha" "$gen_log"
require_grep 'could not fetch the remote build log for rxgen:OutsideTheory' "$tmpdir/generated-done.log"
[[ -f "$generated/src/GenML.sml" ]] || { echo "the restore after the attach wrote no GenML.sml" >&2; exit 1; }
require_grep "^GET /v1/batches/$gen_batch/events" "$state/requests.log"
require_no_grep "^POST" "$state/requests.log"
: > "$state/requests.log"
copy_project_sources "$generated" "$tmpdir/generated-copy"
rm -f "$tmpdir/generated-copy/src/GenML.sml"
project=$tmpdir/generated-copy run generated-restore 0 build --remote-exec "$coordinator" --remote-only UseLib
require_grep "GenTheory restored from cache" "$tmpdir/generated-restore.log"
require_grep "UseLib built" "$tmpdir/generated-restore.log"
require_file "$tmpdir/generated-copy/src/GenML.sml"
require_no_grep "^POST /v1/batches\\|^GET /v1/batches" "$state/requests.log"

copy_project_sources "$generated" "$tmpdir/generated-marked"
rm -f "$tmpdir/generated-marked/src/GenML.sml"
project=$tmpdir/generated-marked run generated-marked 0 build --remote-exec "$coordinator" --remote-only --probes-may-follow UseLib
require_grep "GenTheory restored from cache" "$tmpdir/generated-marked.log"
require_grep "UseLib built" "$tmpdir/generated-marked.log"
[[ ! -e "$tmpdir/generated-marked/.holbuild/resubmit" ]]

# A theory the batch finishes is copied into the local cache while the
# batch still runs: the stub holds the stream after ATheory's final event.
write_theories streaming
: > "$state/requests.log"
touch "$state/hold"
(cd "$project" && HOLBUILD_CACHE_TRACE=1 exec "$HOLBUILD_BIN" --remote-cache "$remote_url" build --remote-exec "$coordinator" BTheory) \
  > "$tmpdir/streaming.log" 2>&1 &
streaming_pid=$!
wait_for_log_line "remote rx:ATheory: done" "$tmpdir/streaming.log"
batch=$(batch_ids streaming)
a_key=$(action_field "$state/$batch.batch" rx:ATheory 2)
wait_for_log_line "remote cache prefetched: $a_key$" "$tmpdir/streaming.log"
require_grep "remote cache prefetched: $a_key$" "$tmpdir/streaming.log"
require_no_grep "remote workers finished\|remote rx:BTheory: done" "$tmpdir/streaming.log"
rm "$state/hold"
wait "$streaming_pid" || { cat "$tmpdir/streaming.log" >&2; exit 1; }
require_grep "BTheory restored from cache" "$tmpdir/streaming.log"

# The theories outside a submitted batch, which the remote cache already
# holds, are copied while it runs too: a fresh copy of the project, with a
# cache of its own, changes only BTheory.
seeded=$tmpdir/seeded
copy_project_sources "$project" "$seeded"
sed -i 's/(\* streaming \*)/(* seeded *)/' "$seeded/src/BScript.sml"
link_hol_toolchain_cache "$tmpdir/seeded-cache"
(cd "$seeded" && HOLBUILD_CACHE=$tmpdir/seeded-cache HOLBUILD_CACHE_TRACE=1 \
  "$HOLBUILD_BIN" --remote-cache "$remote_url" build --remote-exec "$coordinator" BTheory) \
  > "$tmpdir/seeded.log" 2>&1 || { cat "$tmpdir/seeded.log" >&2; exit 1; }
batch=$(batch_ids seeded)
require_no_grep "rx:ATheory" "$state/$batch.batch"
finished_line=$(grep -n "remote execution: remote workers finished 1 of 1 theories" "$tmpdir/seeded.log" | cut -d: -f1)
seeded_line=$(grep -n "remote cache prefetched: $a_key$" "$tmpdir/seeded.log" | head -n 1 | cut -d: -f1)
[[ -n $finished_line && -n $seeded_line && $seeded_line -lt $finished_line ]] ||
  { echo "ATheory not prefetched while following" >&2; cat "$tmpdir/seeded.log" >&2; exit 1; }
require_grep "ATheory restored from cache" "$tmpdir/seeded.log"

# A batch someone cancelled: --remote-only fails with status 1, since a local
# build would redo what was stopped; without it the build goes on locally.
write_theories cancelled
touch "$state/cancelled"
run cancelled-only 1 build --remote-exec "$coordinator" --remote-only BTheory
require_grep "remote execution: batch b[0-9]* cancelled; remote workers finished 0 of 2 theories" "$tmpdir/cancelled-only.log"
run cancelled 0 build --remote-exec "$coordinator" BTheory
require_grep "batch b[0-9]* cancelled; remote workers finished 0 of 2 theories; building locally" "$tmpdir/cancelled.log"
require_grep "BTheory built" "$tmpdir/cancelled.log"
rm "$state/cancelled"

# A theory built here for its current source needs no worker, though the
# remote cache lacks it (its publish failed, say): with ATheory's remote
# entry gone, nothing goes to the workers.
write_theories built-here
run built-here-base 0 build BTheory
key_a=$(awk -F= '/^input_key=/ { print $2; exit }' "$project/.holbuild/dep/rx/src/AScript.sml.key")
ac_a=$(exec_action_cache_key "$key_a")
rm "$remote_root/ac/$ac_a"
: > "$state/requests.log"
run built-here 0 build --remote-exec "$coordinator" BTheory
require_grep "remote execution: nothing to build remotely" "$tmpdir/built-here.log"
require_no_grep "^POST /v1/batches" "$state/requests.log"
require_no_grep "Theory built" "$tmpdir/built-here.log"
[[ ! -e "$remote_root/ac/$ac_a" ]] || { echo "ATheory published with no batch to need it" >&2; exit 1; }
# A theory in the batch that depends on it gets it from the remote cache,
# where it goes from the local cache rather than to the workers: BTheory and
# CTheory change together, so both go to the workers, and ATheory doesn't.
sed -i 's/(\* built-here \*)/(* built-here-batch *)/' "$project/src/BScript.sml"
write_action_theorem "$project" C A c_thm 'simp[]'
run built-here-batch 0 build --remote-exec "$coordinator" BTheory CTheory
batch=$(batch_ids built-here-batch)
require_no_grep "^action .* rx:ATheory$" "$state/$batch.batch"
require_grep "^action .* rx:BTheory$" "$state/$batch.batch"
require_grep "^action .* rx:CTheory$" "$state/$batch.batch"
require_grep "remote execution: remote workers finished 2 of 2 theories" "$tmpdir/built-here-batch.log"
[[ -e "$remote_root/ac/$ac_a" ]] || { echo "ATheory was not published" >&2; exit 1; }
# A theory edited alone goes to the workers too, though its dependencies are
# built here and its local checkpoints are current.
find "$project/.holbuild/checkpoints" -path '*BScript*' -name deps_loaded.save | grep -q . ||
  { echo "BTheory has no deps_loaded checkpoint" >&2; exit 1; }
sed -i 's/(\* built-here-batch \*)/(* built-here-alone *)/' "$project/src/BScript.sml"
run built-here-alone 0 build --remote-exec "$coordinator" BTheory
batch=$(batch_ids built-here-alone)
require_grep "^action .* rx:BTheory$" "$state/$batch.batch"
require_no_grep "^action .* rx:ATheory$" "$state/$batch.batch"
require_grep "remote execution: remote workers finished 1 of 1 theories" "$tmpdir/built-here-alone.log"
# Without a local cache entry to publish, it goes to the workers.  The
# remote ledger, which says the remote has it, goes too.
rm "$remote_root/ac/$ac_a"
rm -r "$HOLBUILD_CACHE/remote-ledger"
rm -r "$HOLBUILD_CACHE/actions/$key_a"
sed -i 's/(\* built-here-alone \*)/(* built-here-unpublished *)/' "$project/src/BScript.sml"
sed -i 's/simp\[\]$/simp[] (* unpublished *)/' "$project/src/CScript.sml"
run built-here-unpublished 0 build --remote-exec "$coordinator" BTheory CTheory
batch=$(batch_ids built-here-unpublished)
require_grep "^action $key_a .* rx:ATheory$" "$state/$batch.batch"
require_grep "^edge [0-9a-f]* $key_a$" "$state/$batch.batch"
require_grep "remote execution: remote workers finished 3 of 3 theories" "$tmpdir/built-here-unpublished.log"
rm "$project/src/CScript.sml"

# A fresh tree cannot classify a local manifest as built here when one blob
# is missing and another has corrupt bytes. The absent remote entry needs a
# worker even though the dependent theory's local cache entry is intact.
write_theories local-cache-integrity
run local-cache-integrity-base 0 build BTheory
key_a=$(awk -F= '/^input_key=/ { print $2; exit }' "$project/.holbuild/dep/rx/src/AScript.sml.key")
ac_a=$(exec_action_cache_key "$key_a")
dat_a=$(awk '$1 == "blob" && $2 == "dat" { print $3 }' "$HOLBUILD_CACHE/actions/$key_a/manifest")
sig_a=$(awk '$1 == "blob" && $2 == "sig" { print $3 }' "$HOLBUILD_CACHE/actions/$key_a/manifest")
rm "$remote_root/ac/$ac_a" "$HOLBUILD_CACHE/blobs/$dat_a" "$HOLBUILD_CACHE/blobs/$sig_a"
printf 'corrupt local signature\n' > "$HOLBUILD_CACHE/blobs/$sig_a"
rm -r "$project/.holbuild" "$HOLBUILD_CACHE/remote-ledger"
run local-cache-integrity 0 build --remote-exec "$coordinator" --remote-only BTheory
batch=$(batch_ids local-cache-integrity)
require_grep "^action $key_a .* rx:ATheory$" "$state/$batch.batch"
require_no_grep "^action .* rx:BTheory$" "$state/$batch.batch"
require_grep "remote execution: remote workers finished 1 of 1 theories" "$tmpdir/local-cache-integrity.log"

# A submission answered 502 while the coordinator restarts is retried, under
# the batch id of its first attempt, and given up on when it stays down.
write_theories restarting
echo 2 > "$state/unavailable"
rm -f "$state/submitted-ids"
run restarting-only 0 build --remote-exec "$coordinator" --remote-only BTheory
require_grep_count 2 "coordinator refused the batch (HTTP 502): .*restarting.*; retrying" "$tmpdir/restarting-only.log"
[[ $(wc -l < "$state/submitted-ids") -eq 3 && $(sort -u "$state/submitted-ids" | wc -l) -eq 1 ]] ||
  { cat "$state/submitted-ids" >&2; exit 1; }
require_grep '^[0-9a-f]\{8\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{12\}$' "$state/submitted-ids"
require_grep "remote execution: remote workers finished 2 of 2 theories" "$tmpdir/restarting-only.log"
rm "$state/unavailable"
write_theories unavailable
echo 10 > "$state/unavailable"
run unavailable-detach 1 build --remote-exec "$coordinator" --remote-only --detach BTheory
require_grep_count 4 "coordinator refused the batch (HTTP 502): .*restarting.*; retrying" "$tmpdir/unavailable-detach.log"
require_grep_count 5 "coordinator refused the batch (HTTP 502)" "$tmpdir/unavailable-detach.log"
rm "$state/unavailable"
# A restarting coordinator's 503, its proxy's 504, the coordinator's own 500
# under load, and a 429, are retried the same way; another 4xx is refused at
# once.
for status in 503 504 500 429; do
  write_theories "overloaded-$status"
  echo 1 > "$state/unavailable"
  echo "$status" > "$state/unavailable-status"
  run "overloaded-$status" 0 build --remote-exec "$coordinator" --remote-only BTheory
  require_grep_count 1 "coordinator refused the batch (HTTP $status): .*restarting.*; retrying" "$tmpdir/overloaded-$status.log"
  require_grep "remote execution: remote workers finished 2 of 2 theories" "$tmpdir/overloaded-$status.log"
done
write_theories forbidden
echo 1 > "$state/unavailable"
echo 403 > "$state/unavailable-status"
run forbidden 75 build --remote-exec "$coordinator" --remote-only BTheory
require_grep "coordinator refused the batch (HTTP 403): .*restarting" "$tmpdir/forbidden.log"
require_no_grep "retrying" "$tmpdir/forbidden.log"
rm "$state/unavailable" "$state/unavailable-status"

# Build B as an explicit target to share its heap. Remove local metadata
# before each edit so only the workers can cut off.
project=$tmpdir/cutoff
write_simple_project "$project" rxc
# write_cutoff A-STAMP B-STAMP [A-EXTRA] [A-PREFIX] [A-PROOF]: A-PREFIX goes
# before a_thm, whose proof is A-PROOF (simp[] by default).
write_cutoff() {
  cat > "$project/src/AScript.sml" <<SML
Theory A
Ancestors bool
${4:-}
Theorem a_thm:
  T
Proof
  ${5:-simp[]} (* $1 *)
QED
${3:-}
SML
  write_action_theorem "$project" B A b_thm "ACCEPT_TAC a_thm (* $2 *)"
  write_action_theorem "$project" C B c_thm 'ACCEPT_TAC b_thm'
}
results() {
  local want="rxc:ATheory status=$1
rxc:BTheory status=$2
rxc:CTheory status=$3"
  [[ "$(< "$state/results")" == "$want" ]] ||
    { echo "worker results:" >&2; cat "$state/results" "$tmpdir/worker.log" >&2; exit 1; }
  : > "$state/results"
  : > "$tmpdir/worker.log"
}
touch "$state/share-heaps"
: > "$state/results"
: > "$tmpdir/worker.log"

write_cutoff one one
run cutoff-v1 0 build --remote-exec "$coordinator" CTheory
results built built built

write_cutoff two one
rm -r "$project/.holbuild/dep"
if [[ $(uname -s) == Linux ]]; then
  touch "$state/hold-cutoff-lock"
fi
run cutoff-proof 0 build --remote-exec "$coordinator" CTheory
rm -f "$state/hold-cutoff-lock"
require_grep "remote workers finished 3 of 3 theories" "$tmpdir/cutoff-proof.log"
require_no_grep "Theory built" "$tmpdir/cutoff-proof.log"
require_grep "early cutoff: rxc:BTheory reuses" "$tmpdir/worker.log"
require_grep "early cutoff: rxc:CTheory reuses" "$tmpdir/worker.log"
results built cached cached

# A proof edit that moves a_thm down the file and proves it from another
# lemma changes ATheory.dat (its source locations and dependency records)
# but not what dependents load from it.
a_dat=$project/.holbuild/obj/src/ATheory.dat
a_dat_hash=$(sha256sum "$a_dat")
write_cutoff two one "" $'(* a comment\n   of three\n   lines *)' "ACCEPT_TAC TRUTH"
rm -r "$project/.holbuild/dep"
run cutoff-proof-moved 0 build --remote-exec "$coordinator" CTheory
[[ "$(sha256sum "$a_dat")" != "$a_dat_hash" ]] || { echo "the proof edit left ATheory.dat unchanged" >&2; exit 1; }
require_grep "early cutoff: rxc:BTheory reuses" "$tmpdir/worker.log"
require_grep "early cutoff: rxc:CTheory reuses" "$tmpdir/worker.log"
results built cached cached

a2=$'Theorem a2_thm:\n  T\nProof\n  simp[]\nQED'
write_cutoff three one "$a2"
rm -r "$project/.holbuild/dep"
run cutoff-output 0 build --remote-exec "$coordinator" BTheory CTheory
require_no_grep "early cutoff" "$tmpdir/worker.log"
results built built built

write_cutoff four four "$a2"
rm -r "$project/.holbuild/dep"
run cutoff-dependent 0 build --remote-exec "$coordinator" BTheory CTheory
require_grep "BTheory restored from cache" "$tmpdir/cutoff-dependent.log"
require_no_grep "Theory built" "$tmpdir/cutoff-dependent.log"
grep -A1 "^resuming BTheory$" "$tmpdir/worker.log" | grep -q "from: deps-loaded checkpoint" ||
  { echo "B did not resume from the shared deps heap" >&2; cat "$tmpdir/worker.log" >&2; exit 1; }
require_grep "early cutoff: rxc:CTheory reuses" "$tmpdir/worker.log"
results built built cached
rm "$state/share-heaps"

# Seed the cache locally so the workers have no early-cutoff record.
project=$tmpdir/client-cutoff
write_simple_project "$project" rxk
write_cutoff one one
run client-cutoff-local 0 build CTheory
rm -r "$project/.holbuild"
run client-cutoff-restore 0 build CTheory
require_grep "CTheory restored from cache" "$tmpdir/client-cutoff-restore.log"
: > "$state/ran"
write_cutoff two one
requests_before=$(wc -l < "$state/requests.log")
HOLBUILD_TIMING_DETAIL=fine HOLBUILD_TIMING_LOG=$tmpdir/client-cutoff-proof.timing \
  run client-cutoff-proof 0 build --remote-exec "$coordinator" CTheory
require_submit_probes "$state/requests.log" "$requests_before" true
require_grep "remote workers finished 1 of 1 theories" "$tmpdir/client-cutoff-proof.log"
require_grep "early cutoff reused 2 of 2 deferred theories" "$tmpdir/client-cutoff-proof.log"
require_no_grep "Theory built" "$tmpdir/client-cutoff-proof.log"
# B and C wait for A, which the remote cache lacks, so the export doesn't
# ask it for them; and once they are settled, the build that follows checks
# nothing again.
require_grep "checking remote cache: 0/1 theories" "$tmpdir/client-cutoff-proof.log"
require_no_grep "checking remote cache: 0/3 theories" "$tmpdir/client-cutoff-proof.log"
sed '1,/name=early_cutoff.settle/d' "$tmpdir/client-cutoff-proof.timing" > "$tmpdir/client-cutoff-proof.after-settle"
require_no_grep "name=build.exec.node.up_to_date" "$tmpdir/client-cutoff-proof.after-settle"
[[ "$(< "$state/ran")" == "rxk:ATheory" ]] || { echo "workers ran:" >&2; cat "$state/ran" >&2; exit 1; }
for t in B C; do
  key=$(awk -F= '/^input_key=/ { print $2; exit }' "$project/.holbuild/dep/rxk/src/${t}Script.sml.key")
  [[ -e "$remote_root/ac/$(exec_action_cache_key "$key")" ]] ||
    { echo "${t}Theory's reused entry was not published" >&2; exit 1; }
done

# Admitting A's unchanged statement changes its oracle tags: B and C
# must go to the workers in a second batch rather than be cut off.
: > "$state/ran"
write_cutoff cheat one "" "" "cheat"
run client-cutoff-cheat 0 build --remote-exec "$coordinator" CTheory
require_grep "early cutoff reused 0 of 2 deferred theories" "$tmpdir/client-cutoff-cheat.log"
require_grep_count 2 "^holbuild: remote batch " "$tmpdir/client-cutoff-cheat.log"
require_no_grep "Theory built" "$tmpdir/client-cutoff-cheat.log"
[[ "$(< "$state/ran")" == $'rxk:ATheory\nrxk:BTheory\nrxk:CTheory' ]] ||
  { echo "workers ran:" >&2; cat "$state/ran" >&2; exit 1; }

: > "$state/ran"
write_cutoff three one "$a2"
requests_before=$(wc -l < "$state/requests.log")
run client-cutoff-output 0 build --remote-exec "$coordinator" CTheory
require_submit_probes "$state/requests.log" "$requests_before" "true false"
require_grep "early cutoff reused 0 of 2 deferred theories" "$tmpdir/client-cutoff-output.log"
require_grep_count 2 "^holbuild: remote batch " "$tmpdir/client-cutoff-output.log"
require_no_grep "Theory built" "$tmpdir/client-cutoff-output.log"
[[ "$(< "$state/ran")" == $'rxk:ATheory\nrxk:BTheory\nrxk:CTheory' ]] ||
  { echo "workers ran:" >&2; cat "$state/ran" >&2; exit 1; }

: > "$state/ran"
for theory in B C; do
  rm -r "$HOLBUILD_CACHE/actions/$(sed -n 's/^input_key=//p' "$project/.holbuild/dep/rxk/src/${theory}Script.sml.key")"
done
write_cutoff four one "$a2"
run client-cutoff-lost 0 build --remote-exec "$coordinator" CTheory
require_no_grep "deferred theories" "$tmpdir/client-cutoff-lost.log"
require_grep "remote workers finished 3 of 3 theories" "$tmpdir/client-cutoff-lost.log"

: > "$state/ran"
touch "$state/refuse-ac-put"
write_cutoff five one "$a2"
run client-cutoff-unpublished 0 build --remote-exec "$coordinator" CTheory
rm "$state/refuse-ac-put" "$tmpdir/cache-control/ac-put-status"
require_grep "early cutoff reused 2 of 2 deferred theories" "$tmpdir/client-cutoff-unpublished.log"
require_grep "could not publish remote cache entry" "$tmpdir/client-cutoff-unpublished.log"
[[ "$(< "$state/ran")" == $'rxk:ATheory\nrxk:BTheory\nrxk:CTheory' ]] ||
  { echo "workers ran:" >&2; cat "$state/ran" >&2; exit 1; }

# The remote cache is asked afresh about reused theories, whatever the
# remote ledger says: back at an earlier edit whose entries for B and C both
# caches have lost, the ledger still lists them, and they are published again.
write_cutoff six one "$a2"
run client-cutoff-six 0 build --remote-exec "$coordinator" CTheory
require_grep "early cutoff reused 2 of 2 deferred theories" "$tmpdir/client-cutoff-six.log"
declare -A key_six
for t in B C; do
  key_six[$t]=$(sed -n 's/^input_key=//p' "$project/.holbuild/dep/rxk/src/${t}Script.sml.key")
done
write_cutoff seven one "$a2"
run client-cutoff-seven 0 build --remote-exec "$coordinator" CTheory
require_grep "early cutoff reused 2 of 2 deferred theories" "$tmpdir/client-cutoff-seven.log"
for t in B C; do
  rm -r "$HOLBUILD_CACHE/actions/${key_six[$t]}"
  rm "$remote_root/ac/$(exec_action_cache_key "${key_six[$t]}")"
done
: > "$state/ran"
write_cutoff six one "$a2"
run client-cutoff-relisted 0 build --remote-exec "$coordinator" CTheory
require_grep "early cutoff reused 2 of 2 deferred theories" "$tmpdir/client-cutoff-relisted.log"
[[ ! -s "$state/ran" ]] || { echo "workers ran:" >&2; cat "$state/ran" >&2; exit 1; }
for t in B C; do
  [[ -e "$remote_root/ac/$(exec_action_cache_key "${key_six[$t]}")" ]] ||
    { echo "${t}Theory's reused entry was not published again" >&2; exit 1; }
done

printf 'the deferred parent stopped at the deadline\n' > "$tmpdir/deferred-parent.log"
stopped_sha=$(sha256sum < "$tmpdir/deferred-parent.log" | cut -d' ' -f1)
cp "$tmpdir/deferred-parent.log" "$remote_root/cas/$stopped_sha"

# A stopped attempt can leave a log after a hashless execution. Settling
# blocked deferred theories must leave the diagnostic log in place.
write_cutoff deferred-hashless one "$a2"
n=$(find "$state" -maxdepth 1 -name '*.batch' | wc -l)
first=b$((n + 1))
{
  declare -f action_field record_action
  printf 'state=%q\nfirst=%q\nstopped_sha=%q\n' "$state" "$first" "$stopped_sha"
  cat <<'SH'
set -euo pipefail
key=$(action_field "$state/$first.batch" rxk:ATheory 2)
test -n "$key"
{
  record_action "$key" rxk:ATheory cancelled '"deadline"' "$stopped_sha" null missing
  printf '%s\n' '{"type":"batch","state":"failed","failure":"deadline: still running after 12 h"}'
} > "$state/$first.events"
rm "$state/on-submit"
SH
} > "$state/on-submit"
run client-cutoff-hashless 75 build --remote-exec "$coordinator" --remote-only CTheory
require_grep 'early cutoff reused 0 of 2 deferred theories' "$tmpdir/client-cutoff-hashless.log"
require_grep 'the deferred parent stopped at the deadline' "$tmpdir/client-cutoff-hashless.log"
cmp "$tmpdir/deferred-parent.log" "$project/.holbuild/logs/current/rxk/ATheory/build.log"
rm "$state/$first.events"

# A parent executed in the first wave may be needed again after a cache miss
# in a deferred wave. A cache hit or a second build has its own attribution.
for retry in stopped cached rebuilt rebuilt-after-cache hashless-failure; do
  if [[ $retry == rebuilt-after-cache || $retry == hashless-failure ]]; then
    project=$tmpdir/client-cutoff-$retry
    write_simple_project "$project" rxk
    write_cutoff one one
    run "client-cutoff-$retry-seed" 0 build CTheory
  fi
  write_cutoff "deferred-$retry" one "$a2"$'\nTheorem deferred_'"${retry//-/_}"$'_thm: T\nProof\n  simp[]\nQED'
  n=$(find "$state" -maxdepth 1 -name '*.batch' | wc -l)
  first=b$((n + 1))
  deferred=b$((n + 2))
  replacement=b$((n + 3))
  parent_log=$project/.holbuild/logs/current/rxk/ATheory/build.log
  {
    declare -f action_field record_action result_log_hash
    printf 'state=%q\nfirst=%q\ndeferred=%q\nreplacement=%q\nstopped_sha=%q\nretry=%q\nparent_log=%q\nremote_root=%q\n' \
      "$state" "$first" "$deferred" "$replacement" "$stopped_sha" "$retry" "$parent_log" "$remote_root"
    cat <<'SH'
set -euo pipefail
key=$(action_field "$state/$first.batch" rxk:ATheory 2)
test -n "$key"
if [[ -f $state/$replacement.batch ]]; then
  test "$(action_field "$state/$replacement.batch" rxk:ATheory 2)" = "$key"
  {
    if [[ $retry == hashless-failure ]]; then
      sha=$(result_log_hash "$state/result-$key")
      cmp "$remote_root/cas/$sha" "$parent_log"
      printf 'trace from the first wave\n' > "${parent_log%/*}/proof-trace.log"
      record_action "$key" rxk:ATheory failed '"internal"' "" '{"rebuilt":0}'
    elif [[ $retry == stopped ]]; then
      record_action "$key" rxk:ATheory cancelled '"deadline"' "$stopped_sha"
    else
      if [[ $retry == cached ]]; then
        record_action "$key" rxk:ATheory done null "" '{"rebuilt":0}'
      else
        record_action "$key" rxk:ATheory done null "$(result_log_hash "$state/result-$key")" '{"rebuilt":1}'
      fi
      key=$(action_field "$state/$replacement.batch" rxk:CTheory 2)
      test -n "$key"
      record_action "$key" rxk:CTheory cancelled '"deadline"' ""
    fi
    if [[ $retry == hashless-failure ]]; then
      printf '%s\n' '{"type":"batch","state":"failed","failure":"an action failed"}'
    else
      printf '%s\n' '{"type":"batch","state":"failed","failure":"deadline: still running after 12 h"}'
    fi
  } > "$state/$replacement.events"
  rm "$state/on-submit"
elif [[ -f $state/$deferred.batch ]]; then
  test -n "$(action_field "$state/$deferred.batch" rxk:CTheory 2)"
  printf '{"type":"batch","state":"failed","failure":"resubmit: an action is still missing theory %s after 3 attempts"}\n' \
    "$key" > "$state/$deferred.events"
fi
SH
  } > "$state/on-submit"
  cutoff_case="client-cutoff-deadline-$retry"
  if [[ $retry == hashless-failure ]]; then
    run "$cutoff_case" 75 build --remote-exec "$coordinator" --remote-only CTheory
    require_grep 'remote rxk:ATheory: failed (internal)' "$tmpdir/$cutoff_case.log"
    require_no_file "$parent_log"
    require_no_file "${parent_log%/*}/proof-trace.log"
  elif [[ $retry == stopped ]]; then
    run "$cutoff_case" 75 build --remote-exec "$coordinator" --remote-only CTheory
    require_grep 'the deferred parent stopped at the deadline' "$tmpdir/$cutoff_case.log"
    cmp "$tmpdir/deferred-parent.log" "$project/.holbuild/logs/remote/$stopped_sha.log"
  else
    if [[ $retry == rebuilt-after-cache ]]; then echo rxk:ATheory > "$state/cache-completion"; fi
    run "$cutoff_case" 75 --json build --remote-exec "$coordinator" --remote-only --probes-may-follow ATheory CTheory
    rm -f "$state/cache-completion"
    if [[ $retry == cached ]]; then
      require_grep 'remote rxk:ATheory: cached' "$tmpdir/$cutoff_case.log"
      require_grep '"event":"node_finished".*"target":"ATheory"' "$tmpdir/$cutoff_case.log"
      require_no_grep '"event":"node_finished".*"target":"ATheory".*"built_remotely":true' "$tmpdir/$cutoff_case.log"
    else
      require_grep 'remote rxk:ATheory: done' "$tmpdir/$cutoff_case.log"
      if [[ $retry == rebuilt-after-cache ]]; then require_grep 'remote rxk:ATheory: cached' "$tmpdir/$cutoff_case.log"; fi
      require_grep '"event":"node_finished".*"target":"ATheory".*"built_remotely":true' "$tmpdir/$cutoff_case.log"
    fi
  fi
  require_grep 'early cutoff reused 0 of [12] deferred theories' "$tmpdir/$cutoff_case.log"
  require_grep 'resubmitting' "$tmpdir/$cutoff_case.log"
  if [[ $retry != hashless-failure ]]; then
    key=$(action_field "$state/$first.batch" rxk:ATheory 2)
    execution_sha=$(result_log_hash "$state/result-$key")
    cmp "$remote_root/cas/$execution_sha" "$parent_log"
  fi
  rm "$state/$deferred.events" "$state/$replacement.events"
done

# A marked parent can have its log restored again when the next wave settles.
project=$tmpdir/client-cutoff-echo
write_simple_project "$project" rxd
write_cutoff one one
run client-cutoff-echo-seed 0 build CTheory
write_cutoff two one
HOLBUILD_ECHO_CHILD_LOGS=1 run client-cutoff-echo 0 --json build --remote-exec "$coordinator" \
  --remote-only --probes-may-follow ATheory CTheory
require_grep 'deferred theories' "$tmpdir/client-cutoff-echo.log"
python3 - "$tmpdir/client-cutoff-echo.log" <<'PY'
import json
import sys
from pathlib import Path

events = [json.loads(line) for line in Path(sys.argv[1]).read_text().splitlines() if line.startswith("{")]
echoes = [event for event in events if event["event"] == "message" and event["stream"] == "stdout"
          and '<<HOL message: Created theory "A">>' in event["message"]]
assert len(echoes) == 1, len(echoes)
PY

# A theory is cut off only once everything it depends on has settled: X <- V
# <- W <- Y, with a proof edit to X and a statement edit to W.  V is reused;
# Y, whose own inputs are unchanged, builds on a worker against the new W.
project=$tmpdir/client-settle
write_simple_project "$project" rxs
write_settle() {
  write_action_theorem "$project" X bool x_thm "simp[] (* $1 *)"
  write_action_theorem "$project" V X v_thm 'ACCEPT_TAC x_thm'
  printf 'Theory W\nAncestors V\n\nTheorem w_thm:\n  %s\nProof\n  simp[]\nQED\n' "$2" \
    > "$project/src/WScript.sml"
  write_action_theorem "$project" Y W y_thm 'simp[]'
}
write_settle one T
run client-settle-v1 0 build --remote-exec "$coordinator" YTheory
: > "$state/ran"
: > "$state/results"
write_settle two 'T /\ T'
run client-settle 0 build --remote-exec "$coordinator" YTheory
require_grep "early cutoff reused 1 of 3 deferred theories" "$tmpdir/client-settle.log"
[[ "$(< "$state/results")" == $'rxs:XTheory status=built\nrxs:WTheory status=built\nrxs:YTheory status=built' ]] ||
  { echo "worker results:" >&2; cat "$state/results" >&2; exit 1; }
: > "$state/results"
: > "$tmpdir/worker.log"

# With keep-going, a failure in the first batch holds back only what depends
# on it: P <- Q and X <- Z, with P's outputs changed and X's statement made
# false.  Q goes to the workers after the first batch; Z never does.
project=$tmpdir/client-keep-going
write_simple_project "$project" rxg
# write_keep_going P-EXTRA X-STATEMENT
# Q's proof fails once P has p3_thm, which leaves Q's own source unchanged.
write_keep_going() {
  printf 'Theory P\nAncestors bool\n\nTheorem p_thm:\n  T\nProof\n  simp[]\nQED\n%s\n' "$1" \
    > "$project/src/PScript.sml"
  write_action_theorem "$project" Q P q_thm 'if can (DB.fetch "P") "p3_thm" then NO_TAC else simp[]'
  printf 'Theory X\nAncestors bool\n\nTheorem x_thm:\n  %s\nProof\n  simp[]\nQED\n' "$2" \
    > "$project/src/XScript.sml"
  write_action_theorem "$project" Z X z_thm 'simp[]'
}
: > "$state/keep-going"
write_keep_going "" T
run client-keep-going-v1 0 build --remote-exec "$coordinator" QTheory ZTheory
: > "$state/ran"
write_keep_going "$a2" F
run client-keep-going 1 build --remote-exec "$coordinator" QTheory ZTheory
require_grep "early cutoff reused 0 of 2 deferred theories" "$tmpdir/client-keep-going.log"
require_grep "proof failed on a remote worker while building XTheory" "$tmpdir/client-keep-going.log"
require_grep "QTheory restored from cache" "$tmpdir/client-keep-going.log"
require_no_grep "QTheory is not in the remote cache" "$tmpdir/client-keep-going.log"
[[ "$(sort "$state/ran")" == $'rxg:PTheory\nrxg:QTheory\nrxg:XTheory' ]] ||
  { echo "workers ran:" >&2; cat "$state/ran" >&2; exit 1; }

# So does a failure other than a proof's, after which --remote-only asks for
# a local build and still reports the deferred theories' failures.
: > "$state/ran"
echo rxg:XTheory > "$state/memory-failure"
write_keep_going "$a2"$'\nTheorem p3_thm: T\nProof\n  simp[]\nQED' F
run client-keep-going-memory 75 build --remote-exec "$coordinator" --remote-only QTheory ZTheory
rm "$state/memory-failure"
require_grep "early cutoff reused 0 of 2 deferred theories" "$tmpdir/client-keep-going-memory.log"
require_grep "proof failed on a remote worker while building QTheory" "$tmpdir/client-keep-going-memory.log"
[[ "$(sort "$state/ran")" == $'rxg:PTheory\nrxg:QTheory\nrxg:XTheory' ]] ||
  { echo "workers ran:" >&2; cat "$state/ran" >&2; exit 1; }

# A missing log in the deferred wave still ends the marked request.
project=$tmpdir/client-keep-going-marked
write_simple_project "$project" rxg
write_keep_going "" T
run client-keep-going-marked-seed 0 build QTheory ZTheory
echo rxg:XTheory > "$state/memory-failure"
echo rxg:QTheory > "$state/log-outage"
write_keep_going "$a2"$'\nTheorem deferred_q: T\nProof\n  simp[]\nQED' F
run client-keep-going-marked-log 1 build --remote-exec "$coordinator" --probes-may-follow QTheory ZTheory
rm "$state/memory-failure" "$state/log-outage"
require_grep 'early cutoff reused 0 .* deferred theories' "$tmpdir/client-keep-going-marked-log.log"
require_grep 'could not fetch the remote build log for rxg:QTheory' "$tmpdir/client-keep-going-marked-log.log"
require_no_grep 'building.*locally' "$tmpdir/client-keep-going-marked-log.log"
rm "$state/keep-going"
: > "$state/results"
: > "$tmpdir/worker.log"

# A <- B, with B's proof broken on the worker.
project=$tmpdir/proof
write_simple_project "$project" rxp
write_broken() {
  write_action_theorem "$project" A bool a_thm "simp[] (* $1 *)"
  cat > "$project/src/BScript.sml" <<SML
Theory B
Ancestors A

Theorem b_thm:
  F
Proof
  simp[] (* $1 *)
QED
SML
}
local_hol_runs() { grep -c "kind=run_in_dir_to_file" "$1" || true; }
write_broken one
: > "$tmpdir/server/requests.log"
HOLBUILD_TIMING_DETAIL=fine HOLBUILD_TIMING_LOG=$tmpdir/proof.timing run proof 1 build --remote-exec "$coordinator" BTheory
batch=$(batch_ids proof)
b_key=$(action_field "$state/$batch.batch" rxp:BTheory 2)
log_sha=$(result_log_hash "$state/result-$b_key")
require_grep "remote rxp:BTheory: failed (proof), log /cas/$log_sha" "$tmpdir/proof.log"
require_grep "remote execution: batch $batch failed: an action failed; remote workers finished 1 of 2 theories" "$tmpdir/proof.log"
require_grep "ATheory restored from cache" "$tmpdir/proof.log"
require_grep "proof failed on a remote worker while building BTheory" "$tmpdir/proof.log"
require_grep "^theorem: b_thm (line 4)$" "$tmpdir/proof.log"
require_grep "^> 7 |   simp\[\] (\* one \*)$" "$tmpdir/proof.log"
require_grep 'Failed to prove theorem "b_thm"' "$tmpdir/proof.log"
require_grep_count 1 "^theorem: b_thm (line 4)$" "$tmpdir/proof.log"
require_grep "^holbuild: proof failed on a remote worker while building BTheory: theorem b_thm (line 4): .*(full diagnostic above)$" \
  "$tmpdir/proof.log"
require_grep "instrumented log: .*/.holbuild/logs/current/rxp/BTheory/build.log" "$tmpdir/proof.log"
require_no_grep "Theory built\|building locally" "$tmpdir/proof.log"
[[ $(sha256sum < "$project/.holbuild/logs/current/rxp/BTheory/build.log" | cut -d' ' -f1) == "$log_sha" ]] ||
  { echo "the local build log is not the worker's" >&2; exit 1; }
[[ $(local_hol_runs "$tmpdir/proof.timing") -eq 0 ]] || { cat "$tmpdir/proof.timing" >&2; exit 1; }
# B is looked up once before the batch and once by its worker; the restore
# after the batch doesn't look it up again, since it failed.
b_ac=$(action_field "$state/$batch.batch" rxp:BTheory 3)
[[ $(grep -c "^GET /ac/$b_ac$" "$tmpdir/server/requests.log") -eq 2 ]] ||
  { echo "BTheory looked up after its batch failed:" >&2; cat "$tmpdir/server/requests.log" >&2; exit 1; }
require_no_grep "build\.exec\.node\.\(proof_ir_plan\|checkpoint_specs\)" "$tmpdir/proof.timing"

write_broken one-only
run proof-only 1 build --remote-exec "$coordinator" --remote-only BTheory
require_grep "proof failed on a remote worker while building BTheory" "$tmpdir/proof-only.log"
require_grep "^theorem: b_thm (line 4)$" "$tmpdir/proof-only.log"
# The same edit again, its spec gone from the remote cache meanwhile: the
# export uploads the spec again, though the remote ledger knows its hash.
batch=$(batch_ids proof-only)
b_spec=$(action_field "$state/$batch.batch" rxp:BTheory 4)
rm "$remote_root/cas/$b_spec"
run proof-only-again 1 build --remote-exec "$coordinator" --remote-only BTheory
require_grep "proof failed on a remote worker while building BTheory" "$tmpdir/proof-only-again.log"
[[ -f "$remote_root/cas/$b_spec" ]] || { echo "the export did not upload the spec again" >&2; exit 1; }

# The worker uploads its log after the deadline cancellation.
write_broken deadline
touch "$state/deadline"
run deadline-only 75 build --remote-exec "$coordinator" --remote-only BTheory
rm "$state/deadline"
batch=$(batch_ids deadline-only)
b_key=$(action_field "$state/$batch.batch" rxp:BTheory 2)
log_sha=$(result_log_hash "$state/result-$b_key")
require_grep "remote rxp:BTheory: cancelled (deadline: still running after 12 h)" "$tmpdir/deadline-only.log"
require_grep "remote rxp:BTheory: failed (deadline), log /cas/$log_sha" "$tmpdir/deadline-only.log"
require_grep "batch $batch failed: deadline: still running after 12 h" "$tmpdir/deadline-only.log"
# The cancel's event names no heap; the stopped run's later result does.
deps_heap=$(sed -n 's/^deps-heap=//p' "$state/result-$b_key")
[[ -n "$deps_heap" && "$deps_heap" != unknown ]] || { cat "$state/result-$b_key" >&2; exit 1; }
require_grep "remote rxp:BTheory: dependency heap unknown" "$tmpdir/deadline-only.log"
require_grep "remote rxp:BTheory: dependency heap $deps_heap" "$tmpdir/deadline-only.log"
[[ $(sha256sum < "$project/.holbuild/logs/current/rxp/BTheory/build.log" | cut -d' ' -f1) == "$log_sha" ]] ||
  { echo "the deadline-stopped theory's worker log was not restored" >&2; exit 1; }

# Cancel while the attached batch still has an action running.
write_broken stopped
run stopped-detach 0 build --remote-exec "$coordinator" --detach BTheory
batch=$(batch_ids stopped-detach)
posts=$(grep -c '^POST' "$state/requests.log")
touch "$state/stopped"
run stopped-only 1 build --remote-exec "$coordinator" --remote-only --attach "$batch" BTheory
rm "$state/stopped"
b_key=$(action_field "$state/$batch.batch" rxp:BTheory 2)
log_sha=$(result_log_hash "$state/result-$b_key")
require_grep "remote rxp:BTheory: cancelled, log /cas/$log_sha" "$tmpdir/stopped-only.log"
require_grep "child log tail ---" "$tmpdir/stopped-only.log"
require_grep "b_thm" "$tmpdir/stopped-only.log"
require_grep "remote execution: batch $batch cancelled" "$tmpdir/stopped-only.log"
[[ $(sha256sum < "$project/.holbuild/logs/current/rxp/BTheory/build.log" | cut -d' ' -f1) == "$log_sha" ]] ||
  { echo "the stopped theory's worker log was not restored" >&2; exit 1; }
[[ $(grep -c '^POST' "$state/requests.log") -eq $posts ]] || { echo "the attach submitted a batch" >&2; exit 1; }
# Stopped after an earlier attempt failed: the log is printed, labelled as
# perhaps that attempt's.  Stopped before its log arrived: a later attach
# shows it.
for how in memory unlogged deadline deadline-retried; do
  write_broken "stopped-$how"
  run "stopped-$how-detach" 0 build --remote-exec "$coordinator" --detach BTheory
  batch=$(sed -n 's/^holbuild: remote batch //p' "$tmpdir/stopped-$how-detach.log")
  echo "$how" > "$state/stopped"
  run "stopped-$how" 1 build --remote-exec "$coordinator" --remote-only --attach "$batch" BTheory
  rm "$state/stopped"
  require_grep "remote execution: batch $batch cancelled" "$tmpdir/stopped-$how.log"
done
require_grep "BTheory: cancelled after an attempt that failed (memory); the log below may be that attempt's" \
  "$tmpdir/stopped-memory.log"
require_grep "child log tail ---" "$tmpdir/stopped-memory.log"
# Stopped by the batch deadline before the cancel: its log is printed too.
require_grep "remote rxp:BTheory: stopped at the batch deadline" "$tmpdir/stopped-deadline.log"
require_grep "child log tail ---" "$tmpdir/stopped-deadline.log"
# On a second attempt, the log may be the earlier one's.
require_grep "remote rxp:BTheory: stopped at the batch deadline after an earlier attempt failed; the log below may be that attempt's" \
  "$tmpdir/stopped-deadline-retried.log"
batch=$(batch_ids stopped-unlogged-detach)
require_grep "remote rxp:BTheory: stopped with no worker log yet; if its worker uploads one, holbuild build --attach $batch shows it" \
  "$tmpdir/stopped-unlogged.log"
# A plan with a theory that writes SML sources can't take the batch over, so
# attaching to it follows it to its end and reports the stopped theory's log,
# under its hash: the theory's own log is left alone, and nothing is
# cancelled, submitted, restored or built.
write_broken stopped-gen
run stopped-gen-detach 0 build --remote-exec "$coordinator" --detach BTheory
batch=$(batch_ids stopped-gen-detach)
cat > "$project/src/GenScript.sml" <<SML
Theory Gen

fun holbuild_extra_outputs (_ : string list) = ();
val () = holbuild_extra_outputs ["GenML.sml"];
SML
: > "$state/requests.log"
echo "the current source's log" > "$project/.holbuild/logs/current/rxp/BTheory/build.log"
touch "$state/stopped"
run stopped-gen 1 build --remote-exec "$coordinator" --remote-only --attach "$batch" BTheory GenTheory
rm "$state/stopped" "$project/src/GenScript.sml"
require_grep "remote rxp:BTheory: cancelled; its worker log:" "$tmpdir/stopped-gen.log"
require_grep "child log: .*/.holbuild/logs/remote/[0-9a-f]*\\.log" "$tmpdir/stopped-gen.log"
require_grep "the current source's log" "$project/.holbuild/logs/current/rxp/BTheory/build.log"
require_grep "b_thm" "$tmpdir/stopped-gen.log"
require_grep "remote execution: batch $batch cancelled; theories that write SML sources build before the rest is planned, so this build restored nothing from it" \
  "$tmpdir/stopped-gen.log"
require_no_grep "^POST" "$state/requests.log"
require_no_grep "GenTheory built\|BTheory built\|restored from cache" "$tmpdir/stopped-gen.log"
# Attached for a target set its stopped theory isn't in, the log is printed
# under its hash all the same.
write_broken stopped-narrow
run stopped-narrow-detach 0 build --remote-exec "$coordinator" --detach BTheory
batch=$(batch_ids stopped-narrow-detach)
touch "$state/stopped"
run stopped-narrow 1 build --remote-exec "$coordinator" --remote-only --attach "$batch" ATheory
rm "$state/stopped"
require_grep "child log: .*/.holbuild/logs/remote/[0-9a-f]*\\.log" "$tmpdir/stopped-narrow.log"
require_grep "b_thm" "$tmpdir/stopped-narrow.log"
# What an attach shows is its own batch's record: two batches of the same
# action ended with different logs, and the theory's local log is older than
# both.  Attaching to the first reads its events, prints and restores its log
# alone, and neither runs a worker nor sends a request to cancel or submit.
write_broken recorded
run recorded-first 0 build --remote-exec "$coordinator" --detach BTheory
first=$(batch_ids recorded-first)
run recorded-second 0 build --remote-exec "$coordinator" --detach BTheory
second=$(batch_ids recorded-second)
b_key=$(action_field "$state/$first.batch" rxp:BTheory 2)
[[ $first != "$second" && $b_key == $(action_field "$state/$second.batch" rxp:BTheory 2) ]] ||
  { echo "wanted two batches of one action, got $first and $second" >&2; exit 1; }
seed_worker_log() {
  local file=$1 message=$2 sha
  printf '%s\n' "$message" > "$file" &&
    sha=$(sha256sum < "$file" | cut -d' ' -f1) &&
    cp "$file" "$remote_root/cas/$sha" &&
    printf '%s\n' "$sha"
}

recorded() {
  local sha
  sha=$(seed_worker_log "$tmpdir/$2.log" "$2") || return
  {
    record_action "$b_key" rxp:BTheory cancelled null "$sha" &&
      printf '%s\n' '{"type": "batch", "state": "cancelled", "failure": null}'
  } > "$state/$1.events" && printf '%s\n' "$sha"
}
first_sha=$(recorded "$first" "the first batch's worker log")
recorded "$second" "the second batch's worker log" > /dev/null
echo "a stale local log" > "$project/.holbuild/logs/current/rxp/BTheory/build.log"
touch "$state/ran"
ran_before=$(grep -c . "$state/ran" || true)
: > "$state/requests.log"
run recorded-attach 1 build --remote-exec "$coordinator" --remote-only --attach "$first" BTheory
rm "$state/$first.events" "$state/$second.events"
require_grep "^GET /v1/batches/$first/events" "$state/requests.log"
require_no_grep "^POST" "$state/requests.log"
require_no_grep "/v1/batches/$second" "$state/requests.log"
require_grep "remote rxp:BTheory: cancelled, log /cas/$first_sha" "$tmpdir/recorded-attach.log"
require_grep "the first batch's worker log" "$tmpdir/recorded-attach.log"
require_no_grep "the second batch's worker log\|a stale local log" "$tmpdir/recorded-attach.log"
require_grep "remote execution: batch $first cancelled" "$tmpdir/recorded-attach.log"
[[ $(sha256sum < "$project/.holbuild/logs/current/rxp/BTheory/build.log" | cut -d' ' -f1) == "$first_sha" ]] ||
  { echo "the first batch's log was not restored" >&2; exit 1; }
[[ $(grep -c . "$state/ran" || true) -eq $ran_before ]] || { echo "the attach ran a worker" >&2; cat "$state/ran" >&2; exit 1; }
# A plan whose source-writing theory is in a dependency package can't take a
# batch over either.  Attached to a batch whose action failed before someone
# cancelled it, the build prints the failed action's log as well as the
# stopped one's, and runs, cancels and submits nothing.
genpkg=$tmpdir/genpkg
write_simple_project "$genpkg" rxgenpkg
cp "$generated/src/GenScript.sml" "$genpkg/src/"
git -C "$genpkg" init -q
git -C "$genpkg" add .
git -C "$genpkg" -c user.name=t -c user.email=t@t commit -q -m gen
dependent=$tmpdir/dependent
write_simple_project "$dependent" rxdependent
cat >> "$dependent/holproject.toml" <<TOML

[dependencies.rxgenpkg]
git = "$genpkg"
rev = "$(git -C "$genpkg" rev-parse HEAD)"
TOML
cat > "$dependent/src/UseScript.sml" <<SML
Theory Use
Ancestors Gen
SML
failed_sha=$(seed_worker_log "$tmpdir/dep-failed.log" "the failed action's worker log")
stopped_sha=$(seed_worker_log "$tmpdir/dep-stopped.log" "the stopped action's worker log")
: > "$state/depgen.batch"
{
  record_action k1 rxgenpkg:GenTheory failed '"proof"' "$failed_sha"
  record_action k2 rxdependent:UseTheory cancelled null "$stopped_sha"
  printf '%s\n' '{"type": "batch", "state": "cancelled", "failure": null}'
} > "$state/depgen.events"
ran_before=$(grep -c . "$state/ran" || true)
: > "$state/requests.log"
set +e
(cd "$dependent" && "$HOLBUILD_BIN" --remote-cache "$remote_url" build --remote-exec "$coordinator" --remote-only --attach depgen UseTheory) \
  > "$tmpdir/dep-attach.log" 2>&1
status=$?
set -e
rm "$state/depgen.events"
expect_exit dep-attach 1 "$status"
require_grep "remote rxgenpkg:GenTheory: proof; its worker log:" "$tmpdir/dep-attach.log"
require_grep "the failed action's worker log" "$tmpdir/dep-attach.log"
require_grep "remote rxdependent:UseTheory: cancelled; its worker log:" "$tmpdir/dep-attach.log"
require_grep "the stopped action's worker log" "$tmpdir/dep-attach.log"
require_grep "remote execution: batch depgen cancelled; theories that write SML sources build before the rest is planned, so this build restored nothing from it" \
  "$tmpdir/dep-attach.log"
require_grep "^GET /v1/batches/depgen/events" "$state/requests.log"
require_no_grep "^POST" "$state/requests.log"
[[ $(grep -c . "$state/ran" || true) -eq $ran_before ]] || { echo "the attach ran a worker" >&2; cat "$state/ran" >&2; exit 1; }

write_action_theorem "$project" B A b_thm "simp[] >> no_such_tactic"
run proof-static 1 build --remote-exec "$coordinator" --remote-only BTheory
require_grep "proof failed on a remote worker while building BTheory" "$tmpdir/proof-static.log"
require_grep "no_such_tactic" "$tmpdir/proof-static.log"
write_action_theorem "$project" B A b_thm "REPEAT ALL_TAC"
run proof-timeout 1 build --remote-exec "$coordinator" --remote-only --tactic-timeout 1 BTheory
require_grep "tactic timed out on a remote worker while building BTheory" "$tmpdir/proof-timeout.log"
require_grep "^theorem: b_thm (line 4)$" "$tmpdir/proof-timeout.log"

# Without the log in the cache (the workers drop it), the build builds only
# the failed theory locally, which fails on the same proof: not C, which
# doesn't need B and which the batch, failed at B, didn't finish.
write_broken two
write_action_theorem "$project" C bool c_thm 'simp[]'
touch "$state/drop-log"
HOLBUILD_TIMING_LOG=$tmpdir/proof-nolog.timing run proof-nolog 1 build --remote-exec "$coordinator" BTheory CTheory
rm "$state/drop-log"
batch=$(batch_ids proof-nolog)
awk '$1 == "action" { print $5 }' "$state/$batch.batch" | tail -n 1 | grep -qx "rxp:CTheory" ||
  { echo "C is not after B in the batch" >&2; cat "$state/$batch.batch" >&2; exit 1; }
require_grep "could not fetch the failed theory's build log; building BTheory locally" "$tmpdir/proof-nolog.log"
require_grep "^holbuild: theorem: b_thm (line 4)$" "$tmpdir/proof-nolog.log"
require_no_grep "on a remote worker\|CTheory built" "$tmpdir/proof-nolog.log"
[[ $(local_hol_runs "$tmpdir/proof-nolog.timing") -gt 0 ]] || { cat "$tmpdir/proof-nolog.timing" >&2; exit 1; }

# The same, but the local build of B succeeds (the failure was the workers'
# alone): the build still fails, since B failed remotely and its child C
# wasn't built.
write_broken two
write_action_theorem "$project" C B c_thm 'ACCEPT_TAC b_thm'
cat > "$state/heal" <<SML
Theory B
Ancestors A

Theorem b_thm:
  T
Proof
  ACCEPT_TAC a_thm
QED
SML
echo "$project/src/BScript.sml" > "$state/heal-to"
touch "$state/drop-log"
run proof-nolog-healed 1 build --remote-exec "$coordinator" BTheory CTheory
rm "$state/drop-log"
require_grep "could not fetch the failed theory's build log; building BTheory locally" "$tmpdir/proof-nolog-healed.log"
require_grep "BTheory built" "$tmpdir/proof-nolog-healed.log"
require_grep "BTheory failed remotely: proof" "$tmpdir/proof-nolog-healed.log"
require_no_grep "CTheory built" "$tmpdir/proof-nolog-healed.log"
write_broken two
write_action_theorem "$project" C bool c_thm 'simp[]'

# Hold the event stream between B's failure and C. Run the binary directly
# so the plan record belongs to the PID we signal.
sed -i 's/(\* two \*)/(* early *)/' "$project/src/BScript.sml"
touch "$state/hold"
(cd "$project" && HOLBUILD_COMMAND_RECORD=$tmpdir/early.json exec env HOLBUILD_COMMAND_RECORD_PID=$BASHPID \
   "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --remote-cache "$remote_url" build --remote-exec "$coordinator" BTheory CTheory) \
  > "$tmpdir/early.log" 2>&1 &
early_pid=$!
wait_for_log_line "^theorem: b_thm (line 4)$" "$tmpdir/early.log"
require_grep "^holbuild: proof failed on a remote worker while building BTheory$" "$tmpdir/early.log"
require_grep "^theorem: b_thm (line 4)$" "$tmpdir/early.log"
require_no_grep "remote rxp:CTheory\|remote failure summary" "$tmpdir/early.log"
kill -TERM "$early_pid"
rm "$state/hold"
if wait "$early_pid"; then echo "the interrupted build passed" >&2; cat "$tmpdir/early.log" >&2; exit 1; fi
python3 - "$tmpdir/early.json" <<'PY'
import json,sys
record=json.load(open(sys.argv[1]))
assert record['exit_code']==1, record
failure, = record['failures']
assert failure['theory']=='BTheory' and failure['kind']=='proof_failure' and failure['theorem']=='b_thm', failure
assert failure['line']==7 and failure['error'], failure
assert record['started_at_ms']<=record['first_failure_at_ms']<=record['ended_at_ms'], record
PY

# --json reports a remote build's targets as a local build's: the theories
# restored as finished, and a theory that failed on a worker as failed, once,
# with what its log says.  C, which the batch didn't reach, and B's misses in
# the restore after the failure are no failures, and nothing is finished.
# json_events NAME EXPECTED: compares NAME.log's events with EXPECTED, one
# "event [target] [kind theorem]" line each, the kind and theorem of a
# node_failed only, node_started and messages left out.
json_events() {
  python3 - "$tmpdir/$1.log" "$2" "$project" <<'PY'
import json, sys
from pathlib import Path

seen = []
for line in open(sys.argv[1]):
    if not line.startswith("{"):
        continue
    event = json.loads(line)
    if event["event"].startswith("node_"):
        expected = str((Path(sys.argv[3]) / event["source"]).resolve())
        assert event["source_path"] == expected, event
    if event["event"] in ("node_started", "message"):
        continue
    failure = event.get("failure", {}) if event["event"] == "node_failed" else {}
    seen.append(" ".join(str(part) for part in
                         [event["event"], event.get("target", ""), failure.get("kind", ""), failure.get("theorem", "")]
                         if part != "").strip())
    if "debug_artifacts" in event:
        sys.exit(f"debug artifacts without --retain-debug-artifacts: {line}")
if seen != sys.argv[2].split("\n"):
    sys.exit("wanted:\n" + sys.argv[2] + "\ngot:\n" + "\n".join(seen))
PY
}
write_broken json
proof_batch=b$(($(find "$state" -maxdepth 1 -name '*.batch' | wc -l) + 1))
run proof-json 1 --json build --remote-exec "$coordinator" --remote-only BTheory CTheory
json_events proof-json $'node_finished ATheory\nnode_failed BTheory proof_failure b_thm\nerror'

# A fallback reports its own failure. If cancellation cannot launch, keep the remote diagnosis.
proof_key=$(action_field "$state/$proof_batch.batch" rxp:BTheory 2)
proof_sha=$(result_log_hash "$state/result-$proof_key")
endings=(cancelled)
if [[ $(uname -s) == Linux ]]; then
  cc -shared -fPIC -Wall -Wextra -Werror \
    "$SCRIPT_DIR/../../fixtures/fail_reattach_pipe.c" -ldl -o "$tmpdir/fail-reattach-pipe.so"
  endings+=(cancel-launch-failed)
fi
for ending in "${endings[@]}"; do
  write_action_theorem "$project" JsonFallback bool fallback_thm "simp[] (* $ending *)"
  next_batch=b$(($(find "$state" -maxdepth 1 -name '*.batch' | wc -l) + 1))
  {
    declare -f action_field record_action
    printf 'state=%q\nbatch=%q\nproof_sha=%q\nending=%q\n' "$state" "$next_batch" "$proof_sha" "$ending"
    cat <<'SH'
set -euo pipefail
b_key=$(action_field "$state/$batch.batch" rxp:BTheory 2)
sibling_key=$(action_field "$state/$batch.batch" rxp:JsonFallbackTheory 2)
test -n "$b_key" && test -n "$sibling_key"
{
  record_action "$sibling_key" rxp:JsonFallbackTheory running null ""
  record_action "$b_key" rxp:BTheory failed '"proof"' "$proof_sha" '{"rebuilt":0}'
  if [[ $ending == cancelled ]]; then
    record_action "$sibling_key" rxp:JsonFallbackTheory cancelled null ""
    printf '%s\n' '{"type":"batch","state":"cancelled","failure":null}'
  fi
} > "$state/$batch.events"
rm "$state/on-submit"
SH
  } > "$state/on-submit"
  if [[ $ending == cancelled ]]; then
    run proof-json-fallback 1 --json build --remote-exec "$coordinator" BTheory JsonFallbackTheory
    require_grep 'building locally' "$tmpdir/proof-json-fallback.log"
  else
    LD_PRELOAD="$tmpdir/fail-reattach-pipe.so" HOLBUILD_TEST_LIBCURL=libholbuild-test-no-such-curl.so \
      run proof-json-fallback 1 --json build --remote-exec "$coordinator" BTheory JsonFallbackTheory
    require_grep '"event":"error".*Too many open files' "$tmpdir/proof-json-fallback.log"
    require_no_grep 'building locally' "$tmpdir/proof-json-fallback.log"
  fi
  require_grep_count 1 '"event":"node_failed".*"target":"BTheory"' "$tmpdir/proof-json-fallback.log"
  require_grep '"event":"node_failed".*"target":"BTheory".*"kind":"proof_failure".*"theorem":"b_thm"' "$tmpdir/proof-json-fallback.log"
done

cp "$HOLBUILD_ROOT/tests/fixtures/UnterminatedOutputScript.sml" "$project/src/UnterminatedOutputScript.sml"
run unterminated-json 1 --json build --remote-exec "$coordinator" --remote-only UnterminatedOutputTheory
json_events unterminated-json $'node_failed UnterminatedOutputTheory child_failure\nerror'
require_grep 'child failure:\\nUncaught exception at UnterminatedOutputScript\.sml:4:' "$tmpdir/unterminated-json.log"

write_broken json-memory
echo rxp:BTheory > "$state/memory-failure"
run memory-json 75 --json build --remote-exec "$coordinator" --remote-only BTheory CTheory
rm "$state/memory-failure"
json_events memory-json $'node_finished ATheory\nnode_failed BTheory memory\nerror'
write_broken json-nolog
touch "$state/drop-log"
run proof-json-nolog 1 --json build --remote-exec "$coordinator" BTheory CTheory
rm "$state/drop-log"
json_events proof-json-nolog $'node_finished ATheory\nnode_finished ATheory\nnode_failed BTheory proof_failure b_thm\nerror'

cat > "$project/src/DefinitionNoLogScript.sml" <<'SML'
Theory DefinitionNoLog
Ancestors arithmetic

val _ =
  let val render = !Feedback.ERR_to_string
  in Feedback.ERR_to_string := fn error => render error ^ "\ntactic timed out in diagnostic text\n" end;

Definition malformed_def:
  malformed (n:num) = < n
End
SML
touch "$state/drop-log"
run definition-json-nolog 1 --json build --remote-exec "$coordinator" DefinitionNoLogTheory
rm "$state/drop-log"
json_events definition-json-nolog $'node_failed DefinitionNoLogTheory child_failure\nerror'
require_grep "could not fetch the failed theory's build log; building DefinitionNoLogTheory locally" "$tmpdir/definition-json-nolog.log"
require_grep '^{"event":"error".*"kind":"child_failure"' "$tmpdir/definition-json-nolog.log"

write_theories json
run follow-json 0 --json build --remote-exec "$coordinator" --remote-only BTheory
json_events follow-json $'node_finished ATheory\nnode_finished BTheory\nbuild_finished'

# A scan's ready points name the coordinator and curl config as the command
# record does, so a follower can call before the build ends.
# scan_ready NAME [VAR=VALUE]: a marked scan whose stream has two ready points.
scan_ready() {
  local name=$1 batch status=0
  shift
  write_broken "$name"
  batch=$state/b$(($(find "$state" -maxdepth 1 -name '*.batch' | wc -l) + 1)).batch
  cat > "$state/on-submit" <<SH
python3 - "$batch" <<'PY'
import base64, json, sys
from pathlib import Path

batch = Path(sys.argv[1])
[key] = [row.split()[1] for row in batch.read_text().splitlines()
         if row.startswith("action ") and row.endswith(":BTheory")]
events = [
    {"type": "scan-frame", "cursor": index + 1, "input_key": key, "attempt_token": "attempt",
     "progress": {"frame": {"kind": "edit-point-ready", "content": base64.b64encode(
         json.dumps({"failure_index": index, "handle": "fixture"}).encode()).decode()}}}
    for index in range(2)
]
events.append({"type": "batch", "state": "failed", "failure": "test scan failed"})
batch.with_suffix(".events").write_text("".join(json.dumps(event) + "\\n" for event in events))
PY
SH
  (cd "$project" && export "$@" HOLBUILD_COMMAND_RECORD="$tmpdir/$name.json" &&
     exec env HOLBUILD_COMMAND_RECORD_PID=$BASHPID "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" \
     --remote-cache "$remote_url" --json build --remote-exec "$coordinator" --remote-only \
     --probes-may-follow --scan-failures 20 BTheory) > "$tmpdir/$name.log" 2>&1 || status=$?
  expect_exit "$name" 75 "$status"
  rm "$state/on-submit"
  python3 - "$tmpdir/$name.log" "$tmpdir/$name.json" "$coordinator" <<'PY'
import json, sys

events = [json.loads(line) for line in open(sys.argv[1]) if line.startswith("{")]
points = [event for event in events if event["event"] == "point_ready"]
assert [point["failure_index"] for point in points] == [0, 1], events
record = json.load(open(sys.argv[2]))
assert record["call_coordinator"] == sys.argv[3], record
for point in points:
    for name in ("call_coordinator", "call_curl_config"):
        assert point.get(name) == record.get(name), (name, point, record)
PY
}
scan_ready scan-config HOLBUILD_REMOTE_EXEC_CURL_CONFIG=../coordinator.curl
require_grep "\"call_curl_config\":\"$project/../coordinator.curl\"" "$tmpdir/scan-config.log"
scan_ready scan-no-config
require_no_grep '"call_curl_config"' "$tmpdir/scan-no-config.log"

# The export can see an older v4 entry whose SML names a checkout-specific
# .dat. The worker requests the missing parent and the next batch rebuilds it.
portable_project=$tmpdir/portable-seed
portable_cache=$tmpdir/portable-seed-cache
write_simple_project "$portable_project" rxportable
project=$portable_project write_theories portable-parent
link_hol_toolchain_cache "$portable_cache"
HOLBUILD_CACHE=$portable_cache project=$portable_project run portable-seed 0 build ATheory
portable_key=$(sed -n 's/^input_key=//p' "$portable_project/.holbuild/dep/rxportable/src/AScript.sml.key")
portable_ac=$remote_root/ac/$(exec_action_cache_key "$portable_key")
cp "$portable_ac" "$tmpdir/portable-action"
python3 "$HOLBUILD_ROOT/tests/fixtures/rewrite_cached_dat_load.py" \
  "$portable_cache" "$portable_key" '"/former-checkout/ATheory.dat"'
python3 "$HOLBUILD_ROOT/tests/fixtures/remote_cache_entry.py" \
  "$portable_cache" "$portable_key" "$remote_root/cas" "$portable_ac"
copy_project_sources "$portable_project" "$tmpdir/portable-client"
project=$tmpdir/portable-client run portable-recovery 0 build --remote-exec "$coordinator" --remote-only BTheory
require_grep "still missing theory $portable_key .*resubmitting with 1 theories rebuilt or rechecked" \
  "$tmpdir/portable-recovery.log"
printf '%s\n' 'rxportable:BTheory status=failed' 'rxportable:ATheory status=built' 'rxportable:BTheory status=built' \
  > "$tmpdir/portable-results"
grep '^rxportable:' "$state/results" | diff -u "$tmpdir/portable-results" -
cmp "$tmpdir/portable-action" "$portable_ac"

# A theory the remote cache holds that doesn't fit its cached parent, as
# when a nondeterministic parent was built twice: the workers can't use it,
# so the batch is resubmitted with it and its dependents, whose workers
# rebuild it and replace its entry.
nondet=$tmpdir/nondet
write_simple_project "$nondet" rxnd
cat > "$nondet/src/NScript.sml" <<'SML'
Theory N
Ancestors bool

val _ = save_thm ("n" ^ LargeInt.toString (Time.toMicroseconds (Time.now ())), TRUTH);
SML
for theory in M:N P:M; do
  write_action_theorem "$nondet" "${theory%%:*}" "${theory##*:}" "${theory%%:*}_thm" 'simp[]'
done
n_ac=$(project=$nondet exec_action_client action-spec MTheory | action_field - rxnd:NTheory 3)
[[ -n $n_ac ]] || { echo "no action for NTheory" >&2; exit 1; }
project=$nondet run nondet-first 0 build MTheory
rm "$remote_root/ac/$n_ac"
copy_project_sources "$nondet" "$tmpdir/nondet-again"
link_hol_toolchain_cache "$tmpdir/nondet-again-cache"
HOLBUILD_CACHE=$tmpdir/nondet-again-cache project=$tmpdir/nondet-again run nondet-again 0 build NTheory
require_grep "NTheory built" "$tmpdir/nondet-again.log"
copy_project_sources "$nondet" "$tmpdir/nondet-client"
nondet=$tmpdir/nondet-client
link_hol_toolchain_cache "$tmpdir/nondet-client-cache"
HOLBUILD_CACHE=$tmpdir/nondet-client-cache HOLBUILD_CACHE_TRACE=1 \
  project=$nondet exec_action_client build --remote-exec "$coordinator" --remote-only PTheory \
  > "$tmpdir/nondet.log" 2>&1 || { cat "$tmpdir/nondet.log" "$tmpdir/worker.log" >&2; exit 1; }
require_grep "failed: resubmit: .*; resubmitting with 2 theories rebuilt or rechecked" "$tmpdir/nondet.log"
# The first batch copied MTheory's unusable entry into the local cache, which
# the resubmission drops so that the rebuilt one is restored.
m_key=$(sed -n 's/.*still missing theory \([0-9a-f]*\) .*/\1/p' "$tmpdir/nondet.log")
prefetched_line=$(grep -n "remote cache prefetched: $m_key$" "$tmpdir/nondet.log" | head -n 1 | cut -d: -f1)
resubmit_line=$(grep -n "resubmitting with" "$tmpdir/nondet.log" | cut -d: -f1)
[[ -n $m_key && -n $prefetched_line && $prefetched_line -lt $resubmit_line ]] ||
  { echo "MTheory not prefetched before the resubmission" >&2; cat "$tmpdir/nondet.log" >&2; exit 1; }
require_grep "remote execution: remote workers finished 2 of 2 theories" "$tmpdir/nondet.log"
require_grep "MTheory restored from cache" "$tmpdir/nondet.log"
require_grep "PTheory restored from cache" "$tmpdir/nondet.log"
require_no_grep "Theory built" "$tmpdir/nondet.log"
require_grep "replacing remote cache entry .*: its recorded parents differ from the cache's" "$tmpdir/worker.log"

# A worker's own copy of a parent that differs from the remote cache's, as
# when it built the nondeterministic parent itself and another build's copy
# won.
copy_nondet() {
  mkdir -p "$tmpdir/$1"
  cp -r "$tmpdir/nondet/src" "$tmpdir/$1/"
  sed "s/^name = \"rxnd\"/name = \"$2\"/" "$tmpdir/nondet/holproject.toml" > "$tmpdir/$1/holproject.toml"
  link_hol_toolchain_cache "$tmpdir/$1-cache"
}
in_copy() {
  local name=$1
  shift
  (cd "$tmpdir/$name" && HOLBUILD_CACHE=$tmpdir/$name-cache "$HOLBUILD_BIN" "$@")
}
run_remote_copy() {
  local log=$tmpdir/$1.log
  shift
  in_copy "$@" > "$log" 2>&1 || { cat "$log" "$tmpdir/worker.log" >&2; exit 1; }
}

worker_n() {
  (cd "$tmpdir/$1" && HOLBUILD_CACHE=$tmpdir/worker-cache "$HOLBUILD_BIN" build NTheory) \
    > "$tmpdir/$1-worker.log" 2>&1 || { cat "$tmpdir/$1-worker.log" >&2; exit 1; }
}

# The remote's MTheory doesn't fit the worker's NTheory: the worker replaces
# its copy by the remote's and builds PTheory in the first batch.
copy_nondet stale-dep rxnw
worker_n stale-dep
copy_nondet stale-dep-remote rxnw
run_logged stale-dep-remote 0 in_copy stale-dep-remote --remote-cache "$remote_url" build MTheory
copy_nondet stale-dep-client rxnw
run_remote_copy stale-dep stale-dep-client --remote-cache "$remote_url" build --remote-exec "$coordinator" --remote-only PTheory
require_no_grep "resubmitting" "$tmpdir/stale-dep.log"
require_grep "remote execution: remote workers finished 1 of 1 theories" "$tmpdir/stale-dep.log"
require_grep "PTheory restored from cache" "$tmpdir/stale-dep.log"

# The worker's NTheory fits MTheory's other parents but differs from the
# remote's: the worker replaces it by the remote's before building MTheory on
# it, so the build is published and the batch finishes the first time.
copy_nondet stale-build rxnv
worker_n stale-build
copy_nondet stale-build-remote rxnv
run_logged stale-build-remote 0 in_copy stale-build-remote --remote-cache "$remote_url" build NTheory
m_ac=$(in_copy stale-build-remote --remote-cache "$remote_url" action-spec PTheory |
  action_field - rxnv:MTheory 3)
[[ -n $m_ac ]] || { echo "no action for MTheory" >&2; exit 1; }
copy_nondet stale-build-client rxnv
run_remote_copy stale-build-client stale-build-client --remote-cache "$remote_url" build --remote-exec "$coordinator" --remote-only PTheory
require_no_grep "resubmitting" "$tmpdir/stale-build-client.log"
require_grep "remote execution: remote workers finished 2 of 2 theories" "$tmpdir/stale-build-client.log"
require_grep "PTheory restored from cache" "$tmpdir/stale-build-client.log"
require_file "$remote_root/ac/$m_ac"

# A build resubmits again for each new thing a worker finds missing: here
# PScript.sml's blob, which the ledger wrongly says the remote cache holds,
# then MTheory, which doesn't fit the remote's NTheory as above.
copy_nondet twice-remote rxnt
n_ac=$(in_copy twice-remote --remote-cache "$remote_url" action-spec MTheory |
  action_field - rxnt:NTheory 3)
[[ -n $n_ac ]] || { echo "no action for NTheory" >&2; exit 1; }
run_logged twice-remote 0 in_copy twice-remote --remote-cache "$remote_url" build MTheory
rm "$remote_root/ac/$n_ac"
copy_nondet twice-again rxnt
run_logged twice-again 0 in_copy twice-again --remote-cache "$remote_url" build NTheory
copy_nondet twice-client rxnt
p_source=$(sha256sum "$tmpdir/twice-client/src/PScript.sml" | cut -d' ' -f1)
rm -f "$remote_root/cas/$p_source" "$tmpdir/worker-cache/blobs/$p_source"
mkdir -p "$tmpdir/twice-client-cache/remote-ledger"
printf '#started %s\nblob %s\n' "$(date +%s)" "$p_source" \
  > "$tmpdir/twice-client-cache/remote-ledger/$(basename "$ledger_file")"
rm -f "$state/submitted-ids"
run_remote_copy twice twice-client --remote-cache "$remote_url" build --remote-exec "$coordinator" --remote-only PTheory
require_grep "still missing blob $p_source after 3 attempts; .*; resubmitting$" "$tmpdir/twice.log"
require_grep "still missing theory .*; resubmitting with 2 theories rebuilt or rechecked" "$tmpdir/twice.log"
require_grep "remote execution: remote workers finished 2 of 2 theories" "$tmpdir/twice.log"
[[ $(wc -l < "$state/submitted-ids") -eq 3 && $(sort -u "$state/submitted-ids" | wc -l) -eq 3 ]] ||
  { cat "$state/submitted-ids" >&2; exit 1; }

# One resubmission rebuilds every theory a worker found missing: here
# PTheory finds both MTheory and QTheory not to fit the remote's NTheory and
# OTheory.
two=$tmpdir/two-first
mkdir -p "$two/src"
sed 's/^name = "rxnd"/name = "rxn2"/' "$tmpdir/nondet/holproject.toml" > "$two/holproject.toml"
for theory in N O; do
  sed "s/^Theory N$/Theory $theory/" "$tmpdir/nondet/src/NScript.sml" > "$two/src/${theory}Script.sml"
done
for theory in M:N Q:O "P:M Q"; do
  write_action_theorem "$two" "${theory%%:*}" "${theory##*:}" "${theory%%:*}_thm" 'simp[]'
done
for copy in two-again two-client; do
  copy_project_sources "$two" "$tmpdir/$copy"
done
for name in two-first two-again two-client; do link_hol_toolchain_cache "$tmpdir/$name-cache"; done
roots_ac=$(in_copy two-first --remote-cache "$remote_url" action-spec PTheory |
  awk '$1 == "action" && ($5 == "rxn2:NTheory" || $5 == "rxn2:OTheory") { print $3 }')
[[ $(wc -w <<< "$roots_ac") -eq 2 ]] || { echo "no actions for NTheory and OTheory" >&2; exit 1; }
run_logged two-first 0 in_copy two-first --remote-cache "$remote_url" build MTheory QTheory
for ac in $roots_ac; do rm "$remote_root/ac/$ac"; done
run_logged two-again 0 in_copy two-again --remote-cache "$remote_url" build NTheory OTheory
run_remote_copy two two-client --remote-cache "$remote_url" build --remote-exec "$coordinator" --remote-only PTheory
require_grep "still missing theory [0-9a-f]\{64\} after 3 attempts; also missing theory [0-9a-f]\{64\}; .*; resubmitting with 3 theories rebuilt or rechecked" "$tmpdir/two.log"
require_grep_count 1 "resubmitting" "$tmpdir/two.log"
require_grep "remote execution: remote workers finished 3 of 3 theories" "$tmpdir/two.log"
require_grep "PTheory restored from cache" "$tmpdir/two.log"

# A worker that can't restore two dependencies the client found in the remote
# cache (both expire once the batch is submitted) names both, and one
# resubmission rebuilds them alone: MTheory, cached and built on NTheory,
# stays out of it.
three=$tmpdir/three-first
mkdir -p "$three/src"
sed 's/^name = "rxnd"/name = "rxn3"/' "$tmpdir/nondet/holproject.toml" > "$three/holproject.toml"
for theory in N:bool O:bool M:N "P:M O"; do
  write_action_theorem "$three" "${theory%%:*}" "${theory##*:}" "${theory%%:*}_thm" 'simp[]'
done
copy_project_sources "$three" "$tmpdir/three-client"
for name in three-first three-client; do link_hol_toolchain_cache "$tmpdir/$name-cache"; done
roots_ac=$(in_copy three-first --remote-cache "$remote_url" action-spec PTheory |
  awk '$1 == "action" && ($5 == "rxn3:NTheory" || $5 == "rxn3:OTheory") { print $3 }')
[[ $(wc -w <<< "$roots_ac") -eq 2 ]] || { echo "no actions for NTheory and OTheory" >&2; exit 1; }
run_logged three-first 0 in_copy three-first --remote-cache "$remote_url" build MTheory OTheory
{
  for ac in $roots_ac; do echo "rm -f '$remote_root/ac/$ac'"; done
  echo "rm '$state/on-submit'"
} > "$state/on-submit"
run_remote_copy three three-client --remote-cache "$remote_url" build --remote-exec "$coordinator" --remote-only PTheory
require_no_file "$state/on-submit"
require_grep "still missing theory [0-9a-f]\{64\} after 3 attempts; also missing theory [0-9a-f]\{64\}; .*; resubmitting with 2 theories rebuilt or rechecked" "$tmpdir/three.log"
require_grep_count 1 "resubmitting" "$tmpdir/three.log"
resubmitted=$(batch_ids three | tail -n 1)
[[ $(awk '$1 == "action" { print $5 }' "$state/$resubmitted.batch" | sort | tr '\n' ' ') == "rxn3:NTheory rxn3:OTheory rxn3:PTheory " ]] ||
  { echo "resubmitted batch $resubmitted:" >&2; cat "$state/$resubmitted.batch" >&2; exit 1; }
# P waits on N through the cached M.
p_key=$(action_field "$state/$resubmitted.batch" rxn3:PTheory 2)
n_key=$(action_field "$state/$resubmitted.batch" rxn3:NTheory 2)
require_grep "^edge $p_key $n_key$" "$state/$resubmitted.batch"
require_grep "PTheory restored from cache" "$tmpdir/three.log"

# A warm client's forced target must still run on a warm worker, while its
# ancestor stays cached. The log must be from that execution, not a local HOL.
project=$tmpdir/force-project
write_simple_project "$project" rxf
write_theories forced-traced
cat > "$project/src/helperLib.sml" <<'SML'
structure helperLib = struct val verdict = "remote execution verdict: PASS\n" end
SML
sed -i '/^Ancestors A$/a Libs helperLib' "$project/src/BScript.sml"
sed -i '/^Theorem b_thm:/i val _ = print "probe-before-theorem\\n";' "$project/src/BScript.sml"
cat >> "$project/src/BScript.sml" <<'SML'
val _ = print helperLib.verdict
val _ = print "[holbuild: truncated 1 bytes of 2-byte build log]\n"
SML
run force-seed 0 build --remote-exec "$coordinator" --remote-only BTheory
run force-clean 0 clean BTheory
: > "$state/results"
HOLBUILD_TIMING_LOG=$tmpdir/force-target.timing run force-target 0 build --remote-exec "$coordinator" --remote-only --force=theory BTheory
require_grep 'BTheory restored from cache' "$tmpdir/force-target.log"
require_grep "^rxf:BTheory status=built$" "$state/results"
[[ $(wc -l < "$state/results") -eq 1 ]] || { cat "$state/results" >&2; exit 1; }
require_no_grep "Theory built\|building locally" "$tmpdir/force-target.log"
[[ $(local_hol_runs "$tmpdir/force-target.timing") -eq 0 ]] || { cat "$tmpdir/force-target.timing" >&2; exit 1; }
batch=$(batch_ids force-target)
key=$(awk '$1 == "action" { print $2 }' "$state/$batch.batch")
spec=$(awk '$1 == "action" { print $4 }' "$state/$batch.batch")
require_grep '^option force=true$' "$remote_root/cas/$spec"
log_sha=$(result_log_hash "$state/result-$key")
local_log=$project/.holbuild/logs/current/rxf/BTheory/build.log
[[ -n $log_sha && $(sha256sum < "$local_log" | cut -d' ' -f1) == "$log_sha" ]] ||
  { echo "forced log is not the worker's log" >&2; exit 1; }
require_grep 'remote execution verdict: PASS' "$local_log"

# A forced attachment can use the matching current log after CAS eviction.
{
  record_action "$key" rxf:BTheory done null "$log_sha" '{"rebuilt":1}'
  printf '%s\n' '{"type": "batch", "state": "done", "failure": null}'
} > "$state/$batch.events"
echo 404 > "$tmpdir/cache-control/cas-get-status-$log_sha"
run force-attach-retained 0 build --remote-exec "$coordinator" --remote-only --attach "$batch" --force=theory BTheory
cmp "$remote_root/cas/$log_sha" "$local_log"
require_no_grep 'could not fetch the remote build log' "$tmpdir/force-attach-retained.log"
rm "$tmpdir/cache-control/cas-get-status-$log_sha" "$state/$batch.events"

# --json marks a forced target its batch's worker ran, and the echo variable
# prints that worker's log as fetched, truncation marker and all.
remote_json() {
  python3 - "$tmpdir/$1.log" "$2" "${3:-}" <<'PY'
import json, sys
events = [json.loads(line) for line in open(sys.argv[1]) if line.startswith("{")]
marked = [e["target"] for e in events if e["event"] == "node_finished" and e.get("built_remotely")]
assert marked == sys.argv[2].split(), marked
echoed = [e["message"] for e in events if e["event"] == "message" and e["stream"] == "stdout"]
assert echoed == ([open(sys.argv[3]).read()] if sys.argv[3] else []), echoed
PY
}
HOLBUILD_ECHO_CHILD_LOGS=1 run force-json 0 --json build --remote-exec "$coordinator" --remote-only --force=theory BTheory
remote_json force-json BTheory "$local_log"
require_grep '\[holbuild: truncated 1 bytes of 2-byte build log\]' "$local_log"
HOLBUILD_ECHO_CHILD_LOGS=1 run force-human 0 build --remote-exec "$coordinator" --remote-only --force=theory BTheory
require_no_grep 'remote execution verdict: PASS' "$tmpdir/force-human.log"

# A requeued execution can finish from cache, or finish with no log while
# the follower missed the intermediate states.
first_sha=$(seed_worker_log "$tmpdir/resubmitted-first.log" "the first batch's worker log for B")
cone_sha=$(seed_worker_log "$tmpdir/resubmitted-cutoff.log" $'holbuild: cone journal\twrite\tcone-test')
for completion in hashless replaced cached legacy-peer attached-cache missed-hashless; do
  {
    if [[ $completion != hashless && $completion != attached-cache ]]; then
      record_action "$key" rxf:BTheory done null "$first_sha" '{"rebuilt":1}'
    fi
    case $completion in
      cached)
        record_action "$key" rxf:BTheory waiting null "$first_sha"
        record_action "$key" rxf:BTheory running null "$first_sha"
        record_action "$key" rxf:BTheory done null "$cone_sha" '{"rebuilt":0}' "" rebuilt ;;
      missed-hashless)
        record_action "$key" rxf:BTheory waiting null "" '{"rebuilt":1}' missing
        record_action "$key" rxf:BTheory done null "$cone_sha" '{"rebuilt":0}' missing ;;
      legacy-peer) record_action "$key" rxf:BTheory done null "" ;;
      attached-cache) record_action "$key" rxf:BTheory done null "$cone_sha" '{"rebuilt":0}' "$first_sha" previous_execution_log_sha256 ;;
      replaced) record_action "$key" rxf:BTheory done null "" '{"rebuilt":1}' "$first_sha" ;;
      *) record_action "$key" rxf:BTheory done null "" '{"rebuilt":1}' ;;
    esac
    printf '%s\n' '{"type": "batch", "state": "done", "failure": null}'
  } > "$state/$batch.events"
  printf 'log from an earlier build\n' > "$local_log"
  printf 'trace from an earlier build\n' > "${local_log%/*}/proof-trace.log"
  if [[ $completion == attached-cache ]]; then
    # A restore into an existing theory directory leaves the current root's
    # mtime unchanged. Force automatic GC to run after the restore.
    expired_log=$project/.holbuild/logs/expired.log
    : > "$expired_log"
    touch -d '10 days ago' "$expired_log" "$project/.holbuild/logs/current"
    printf '[gc]\nproject_builds = 1\n' > "$project/.holconfig.toml"
    printf '1\n' > "$project/.holbuild/gc.state"
  fi
  run "execution-log-$completion" 0 build --remote-exec "$coordinator" --remote-only --attach "$batch" BTheory
  require_no_file "${local_log%/*}/proof-trace.log"
  case $completion in
    hashless|replaced)
      require_grep 'could not fetch the remote build log for rxf:BTheory' "$tmpdir/execution-log-$completion.log"
      [[ ! -e "$local_log" ]] || { echo "a hashless execution left a stale build log" >&2; exit 1; } ;;
    cached)
      require_grep 'remote rxf:BTheory: cached' "$tmpdir/execution-log-cached.log"
      cmp "$tmpdir/resubmitted-first.log" "$local_log" ;;
    missed-hashless)
      require_grep 'remote rxf:BTheory: cached' "$tmpdir/execution-log-$completion.log"
      require_grep_count 1 'could not fetch the remote build log for rxf:BTheory' "$tmpdir/execution-log-$completion.log"
      require_no_file "$local_log" ;;
    attached-cache)
      require_grep 'automatic project gc:' "$tmpdir/execution-log-attached-cache.log"
      require_no_file "$expired_log"
      cmp "$tmpdir/resubmitted-first.log" "$local_log"
      rm "$project/.holconfig.toml" ;;
    *) cmp "$tmpdir/resubmitted-first.log" "$local_log" ;;
  esac
  if [[ $completion == hashless ]]; then
    run execution-log-required 75 build --remote-exec "$coordinator" --remote-only --attach "$batch" --force=theory BTheory
    require_grep_count 1 '^holbuild: warning: could not fetch the remote build log for rxf:BTheory' "$tmpdir/execution-log-required.log"
    require_grep 'reported no log hash for required theory rxf:BTheory' "$tmpdir/execution-log-required.log"
  fi
done

# A legacy requeue can carry a cache journal through cancellation or lease expiry.
for state_name in cancelled failed; do
  failure=null
  expected=1
  if [[ $state_name == failed ]]; then failure='"lease expired 3 times"'; expected=75; fi
  {
    record_action "$key" rxf:BTheory done null "$cone_sha" '{"rebuilt":0}'
    record_action "$key" rxf:BTheory waiting null "$cone_sha"
    record_action "$key" rxf:BTheory "$state_name" "$failure" "$cone_sha"
    printf '{"type":"batch","state":"%s","failure":%s}\n' "$state_name" "$failure"
  } > "$state/$batch.events"
  rm -f "$local_log"
  run "$state_name-cache-journal" "$expected" build --remote-exec "$coordinator" --remote-only --attach "$batch" BTheory
  require_no_file "$local_log"
done

# One missing required log, or cancellation, must still account for a
# completed ancestor. Neither path prints a proof trace.
force_a_key=$(action_field "$state/$(batch_ids force-seed).batch" rxf:ATheory 2)
force_a_log=$project/.holbuild/logs/current/rxf/ATheory/build.log
force_a_sha=$(seed_worker_log "$tmpdir/finished-ancestor.log" "the worker log for A")
stopped_a_sha=$(seed_worker_log "$tmpdir/stopped-ancestor.log" "the partial log from A's stopped retry")
for case in "done done" "cancelled cancelled" "cancelled-requeue cancelled" "cancelled-partial cancelled" "deadline-partial failed" "disconnected disconnected"; do
  read -r scenario outcome <<< "$case"
  if [[ $outcome == cancelled ]]; then
    expected=1
    missing_sha=
  else
    expected=75
    missing_sha=$(printf '%064d' 0)
  fi
  {
    record_action "$force_a_key" rxf:ATheory done null "$force_a_sha" '{"rebuilt":1}'
    if [[ $scenario == cancelled-requeue ]]; then
      record_action "$force_a_key" rxf:ATheory waiting null "$force_a_sha"
      record_action "$force_a_key" rxf:ATheory cancelled null "$force_a_sha"
    elif [[ $scenario == cancelled-partial || $scenario == deadline-partial ]]; then
      last_failure=null
      if [[ $scenario == deadline-partial ]]; then last_failure='"deadline"'; fi
      record_action "$force_a_key" rxf:ATheory waiting null "$force_a_sha"
      record_action "$force_a_key" rxf:ATheory cancelled "$last_failure" "$stopped_a_sha" null "$force_a_sha"
    fi
    record_action "$key" rxf:BTheory done null "$missing_sha" '{"rebuilt":1}'
    if [[ $outcome == failed ]]; then
      printf '%s\n' '{"type": "batch", "state": "failed", "failure": "deadline: still running after 12 h"}'
    elif [[ $outcome != disconnected ]]; then
      printf '{"type": "batch", "state": "%s", "failure": null}\n' "$outcome"
    fi
  } > "$state/$batch.events"
  stopped_a_log=$project/.holbuild/logs/remote/$stopped_a_sha.log
  rm -f "$force_a_log" "$stopped_a_log"
  printf 'log from an earlier build\n' > "$local_log"
  log_options=(--force=theory)
  if [[ $outcome != done ]]; then
    log_options=(--trace-steps)
    printf 'trace from an earlier build\n' > "${force_a_log%/*}/proof-trace.log"
    printf 'trace from an earlier build\n' > "${local_log%/*}/proof-trace.log"
  fi
  if [[ $scenario == cancelled-requeue ]]; then
    : > "$tmpdir/server/requests.log"
  fi
  run "finished-logs-$scenario" "$expected" build --remote-exec "$coordinator" --remote-only --attach "$batch" "${log_options[@]}" BTheory
  require_grep 'could not fetch the remote build log for rxf:BTheory' "$tmpdir/finished-logs-$scenario.log"
  cmp "$tmpdir/finished-ancestor.log" "$force_a_log"
  require_no_file "$local_log"
  if [[ $outcome != done ]]; then
    require_no_file "${force_a_log%/*}/proof-trace.log"
    require_no_file "${local_log%/*}/proof-trace.log"
  fi
  if [[ $scenario == cancelled-requeue ]]; then
    require_grep 'the worker log for A' "$tmpdir/finished-logs-$scenario.log"
    require_grep_count 1 "^GET /cas/$force_a_sha$" "$tmpdir/server/requests.log"
  elif [[ $scenario == cancelled-partial || $scenario == deadline-partial ]]; then
    require_grep "the partial log from A's stopped retry" "$tmpdir/finished-logs-$scenario.log"
    cmp "$tmpdir/stopped-ancestor.log" "$stopped_a_log"
  elif [[ $scenario == cancelled ]]; then
    require_no_grep 'the worker log for A' "$tmpdir/finished-logs-$scenario.log"
  fi
done
{
  record_action "$force_a_key" rxf:ATheory done null "$force_a_sha" '{"rebuilt":1}'
  record_action "$force_a_key" rxf:ATheory cancelled '"deadline"' "$stopped_a_sha" null "$force_a_sha"
  record_action "$key" rxf:BTheory failed '"proof"' ""
  printf '%s\n' '{"type":"batch","state":"failed","failure":"deadline: still running after 12 h"}'
} > "$state/$batch.events"
rm -f "$force_a_log" "$stopped_a_log"
mixed_status=0
(cd "$project" && HOLBUILD_COMMAND_RECORD=$tmpdir/mixed-proof-record.json exec env HOLBUILD_COMMAND_RECORD_PID=$BASHPID \
   "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --remote-cache "$remote_url" build --remote-exec "$coordinator" \
   --remote-only --attach "$batch" BTheory) > "$tmpdir/finished-logs-mixed-proof.log" 2>&1 || mixed_status=$?
expect_exit finished-logs-mixed-proof 75 "$mixed_status"
require_grep "the partial log from A's stopped retry" "$tmpdir/finished-logs-mixed-proof.log"
require_grep "child log: $stopped_a_log" "$tmpdir/finished-logs-mixed-proof.log"
require_grep '"theory":"ATheory","kind":"deadline","error":' "$tmpdir/mixed-proof-record.json"
cmp "$tmpdir/finished-ancestor.log" "$force_a_log"
cmp "$tmpdir/stopped-ancestor.log" "$stopped_a_log"

for outcome in done disconnected; do
  {
    record_action "$force_a_key" rxf:ATheory done null "$force_a_sha" '{"rebuilt":1}'
    record_action "$key" rxf:BTheory done null "$first_sha" '{"rebuilt":1}'
    if [[ $outcome == done ]]; then
      printf '%s\n' '{"type": "batch", "state": "done", "failure": null}'
    fi
  } > "$state/$batch.events"
  rm -f "$force_a_log" "$local_log"
  if [[ $outcome == done ]]; then expected=0; else expected=75; fi
  run "narrow-attach-$outcome" "$expected" build --remote-exec "$coordinator" --remote-only --attach "$batch" ATheory
  require_grep_count 1 'could not fetch the remote build log for rxf:BTheory.*could not match the action to the build plan' "$tmpdir/narrow-attach-$outcome.log"
  cmp "$tmpdir/finished-ancestor.log" "$force_a_log"
  require_no_file "$local_log"
done
rm "$state/$batch.events"

# Scripted batches for a forced target whose first batch fails for
# resubmission: only a done with its own log, from the latest batch that
# reported the action, marks it. Preserve the first log unless another
# execution replaces it, including when that execution has no hash.
stopped_b_sha=$(seed_worker_log "$tmpdir/stopped-target.log" "the partial log from B's stopped retry")
for stop in cancelled deadline disconnected; do
  failure=null
  expected=1
  if [[ $stop != cancelled ]]; then failure='"deadline"'; expected=75; fi
  {
    record_action "$key" rxf:BTheory cancelled "$failure" "$stopped_b_sha"
    if [[ $stop == deadline ]]; then
      printf '%s\n' '{"type":"batch","state":"failed","failure":"deadline: still running after 12 h"}'
    elif [[ $stop == cancelled ]]; then
      printf '%s\n' '{"type":"batch","state":"cancelled","failure":null}'
    fi
  } > "$state/$batch.events"
  cp "$tmpdir/resubmitted-first.log" "$local_log"
  printf 'trace from an earlier build\n' > "${local_log%/*}/proof-trace.log"
  run "stopped-trace-$stop" "$expected" build --remote-exec "$coordinator" --remote-only \
    --attach "$batch" --trace-steps BTheory
  cmp "$tmpdir/stopped-target.log" "$local_log"
  require_no_file "${local_log%/*}/proof-trace.log"
done
rm "$state/$batch.events"

for case in "carried done omitted BTheory" "unlogged done unlogged" "cutoff done cached" "late cancelled omitted" "late-observed cancelled omitted" "cancelled-requeue done omitted" "revoked-retry done cached" "hashless done hashless" "deadline done deadline" "late-deadline cancelled deadline" "disconnected done disconnected" "refused done refused" "evicted failed refused" "export-error done export-error" "prepare-error done prepare-error" "marked-refused done refused" "marked-export-error done export-error"; do
  read -r name first second marked <<< "$case"
  n=$(find "$state" -maxdepth 1 -name '*.batch' | wc -l)
  {
    if [[ $name == evicted ]]; then
      record_action "$key" rxf:BTheory failed null "$first_sha" '{"rebuilt":1}' "$first_sha"
    elif [[ $name == late-deadline ]]; then
      record_action "$key" rxf:BTheory cancelled null ""
    elif [[ $name == marked-refused ]]; then
      record_action "$key" rxf:BTheory done null "" '{"rebuilt":1}'
    else
      record_action "$key" rxf:BTheory "$first" null "$first_sha"
    fi
    if [[ $name == revoked-retry ]]; then
      record_action "$key" rxf:BTheory waiting null "$first_sha"
    fi
    if [[ $name == cancelled-requeue || $name == revoked-retry ]]; then
      record_action "$key" rxf:BTheory cancelled null ""
    fi
    printf '{"type": "batch", "state": "failed", "failure": "resubmit: an action is still missing theory %s after 3 attempts"}\n' "$key"
  } > "$state/b$((n + 1)).events"
  {
    case $second in
      cached) record_action "$key" rxf:BTheory done null "$cone_sha" '{"rebuilt":0}' ;;
      unlogged) record_action "$key" rxf:BTheory done null "" ;;
      hashless) record_action "$key" rxf:BTheory done null "" '{"rebuilt":1}' ;;
      deadline|disconnected) record_action "$key" rxf:BTheory cancelled '"deadline"' "$stopped_b_sha" ;;
    esac
    if [[ $second == deadline ]]; then
      printf '%s\n' '{"type": "batch", "state": "failed", "failure": "deadline: still running after 12 h"}'
    elif [[ $second != disconnected ]]; then
      printf '%s\n' '{"type": "batch", "state": "done", "failure": null}'
    fi
  } > "$state/b$((n + 2)).events"
  if [[ $name == revoked-retry || $name == late-deadline ]]; then
    # The old batch's replay changes once the replacement batch is accepted.
    {
      if [[ $name == revoked-retry ]]; then
        record_action "$key" rxf:BTheory cancelled null "$stopped_b_sha" null "$first_sha"
      else
        record_action "$key" rxf:BTheory cancelled null "$first_sha"
      fi
      tail -n 1 "$state/b$((n + 1)).events"
    } > "$state/revoked-retry.events"
    printf 'if [[ -f %q ]]; then mv %q %q; rm %q; fi\n' \
      "$state/b$((n + 2)).batch" "$state/revoked-retry.events" "$state/b$((n + 1)).events" "$state/on-submit" > "$state/on-submit"
  elif [[ $name == late-observed ]]; then
    printf 'if [[ -f %q ]]; then touch %q; rm %q; fi\n' \
      "$state/b$((n + 2)).batch" "$state/b$((n + 1)).events-unavailable" "$state/on-submit" > "$state/on-submit"
  fi
  expected=0
  flags=(--force=theory)
  if [[ $name == late-deadline || $name == marked-* ]]; then flags+=(--probes-may-follow); fi
  if [[ $name != marked-export-error ]]; then flags+=(--remote-only); fi
  case $second in
    hashless|deadline|disconnected) expected=75 ;;
    refused)
      printf 'touch %q\nrm %q\n' "$state/refuse" "$state/on-submit" > "$state/on-submit"
      expected=75
      ;;
    export-error)
      printf 'echo 403 > %q\nrm %q\n' "$tmpdir/cache-control/cas-put-status" "$state/on-submit" > "$state/on-submit"
      expected=75
      ;;
    prepare-error)
      blocked_lock=$HOLBUILD_CACHE/action-locks/${key:0:2}/$key.lock
      printf 'rm -f %q\nmkdir -p %q\nrm %q\n' "$blocked_lock" "$blocked_lock" "$state/on-submit" > "$state/on-submit"
      expected=1
      ;;
  esac
  if [[ $name == marked-* ]]; then expected=1; fi
  rm -f "$local_log"
  rm -f "$project/.holbuild/logs/remote/$stopped_b_sha.log"
  HOLBUILD_ECHO_CHILD_LOGS=1 run "resubmitted-$name" "$expected" --json build --remote-exec "$coordinator" "${flags[@]}" BTheory
  rm "$state/b$((n + 1)).events" "$state/b$((n + 2)).events"
  require_grep "resubmitting" "$tmpdir/resubmitted-$name.log"
  if [[ $name == late-observed ]]; then
    require_grep 'could not read the logs of remote batch .*HTTP 503' "$tmpdir/resubmitted-$name.log"
    rm "$state/b$((n + 1)).events-unavailable"
  fi
  case $second in
    hashless)
      require_grep_count 1 'could not fetch the remote build log for rxf:BTheory' "$tmpdir/resubmitted-$name.log"
      require_grep 'reported no log hash for required theory rxf:BTheory' "$tmpdir/resubmitted-$name.log"
      require_no_file "$local_log"
      continue
      ;;
    deadline|disconnected)
      require_grep "the partial log from B's stopped retry" "$tmpdir/resubmitted-$name.log"
      if [[ $name == late-deadline ]]; then
        cmp "$tmpdir/stopped-target.log" "$local_log"
        continue
      fi
      cmp "$tmpdir/stopped-target.log" "$project/.holbuild/logs/remote/$stopped_b_sha.log"
      ;;
    refused)
      rm "$state/refuse"
      if [[ $name == marked-refused ]]; then
        require_grep 'reported no log hash for required theory rxf:BTheory' "$tmpdir/resubmitted-$name.log"
        require_no_file "$local_log"
        continue
      fi
      require_grep 'batch refused by the stub' "$tmpdir/resubmitted-$name.log"
      ;;
    export-error)
      rm "$tmpdir/cache-control/cas-put-status"
      if [[ $name == marked-export-error ]]; then
        require_grep 'has no probe-points block' "$tmpdir/resubmitted-$name.log"
        require_no_grep 'building locally' "$tmpdir/resubmitted-$name.log"
        cmp "$tmpdir/resubmitted-first.log" "$local_log"
        continue
      fi
      require_grep 'could not upload .*HTTP 403' "$tmpdir/resubmitted-$name.log"
      ;;
    prepare-error)
      rmdir "$blocked_lock"
      require_grep "could not acquire lock: .*/$key.lock" "$tmpdir/resubmitted-$name.log"
      ;;
  esac
  cmp "$tmpdir/resubmitted-first.log" "$local_log"
  if [[ $second == cached ]]; then
    require_grep 'remote rxf:BTheory: cached' "$tmpdir/resubmitted-$name.log"
    require_no_grep 'could not fetch the remote build log' "$tmpdir/resubmitted-$name.log"
  fi
  if [[ $expected == 0 ]]; then remote_json "resubmitted-$name" "${marked:-}" ${marked:+"$local_log"}; fi
done

# A refused replacement must report the independent worker failure before
# reporting the completed target's missing required log.
write_action_theorem "$project" Side bool side_thm 'ACCEPT_TAC TRUTH'
failed_side_sha=$(seed_worker_log "$tmpdir/failed-side.log" "the independent worker failure")
n=$(find "$state" -maxdepth 1 -name '*.batch' | wc -l)
first_batch=b$((n + 1))
{
  record_action "$key" rxf:BTheory done null "" '{"rebuilt":1}'
  record_action SIDE_KEY rxf:SideTheory failed '"memory"' "$failed_side_sha" '{"rebuilt":0}'
  printf '{"type":"batch","state":"failed","failure":"resubmit: an action is still missing theory %s after 3 attempts"}\n' "$key"
} > "$state/refused-with-failure.events"
cat > "$state/on-submit" <<SH
set -eu
side_key=\$(awk '\$1 == "action" && \$5 == "rxf:SideTheory" { print \$2 }' "$state/$first_batch.batch")
test -n "\$side_key"
sed "s/SIDE_KEY/\$side_key/" "$state/refused-with-failure.events" > "$state/$first_batch.events"
touch "$state/refuse"
rm "$state/on-submit"
SH
run marked-refused-with-failure 1 --json build --remote-exec "$coordinator" --remote-only \
  --force=theory --probes-may-follow BTheory SideTheory
rm "$state/refuse" "$state/$first_batch.events" "$project/src/SideScript.sml"
require_grep 'resubmitting' "$tmpdir/marked-refused-with-failure.log"
require_grep 'reported no log hash for required theory rxf:BTheory' "$tmpdir/marked-refused-with-failure.log"
require_grep_count 1 '"event":"node_failed".*"target":"SideTheory".*"kind":"memory"' "$tmpdir/marked-refused-with-failure.log"
cmp "$tmpdir/failed-side.log" "$project/.holbuild/logs/current/rxf/SideTheory/build.log"

# Two revoked attempts can upload their logs after their own streams ended.
# The later upload should replace the first partial log after a cache hit.
later_b_sha=$(seed_worker_log "$tmpdir/later-target.log" "the full log from B's second revoked attempt")
n=$(find "$state" -maxdepth 1 -name '*.batch' | wc -l)
first_batch=b$((n + 1))
replacement=b$((n + 2))
final_batch=b$((n + 3))
for batch in "$first_batch" "$replacement"; do
  if [[ $batch == "$first_batch" ]]; then
    failure="resubmit: an action is still missing blob $first_sha after 3 attempts"
    late_sha=$stopped_b_sha
  else
    failure="resubmit: an action is still missing theory $key after 3 attempts"
    late_sha=$later_b_sha
  fi
  {
    record_action "$key" rxf:BTheory running null ""
    record_action "$key" rxf:BTheory cancelled null ""
    printf '{"type":"batch","state":"failed","failure":"%s"}\n' "$failure"
  } > "$state/$batch.events"
  {
    record_action "$key" rxf:BTheory cancelled null "$late_sha"
    tail -n 1 "$state/$batch.events"
  } > "$state/$batch.replayed"
done
{
  record_action "$key" rxf:BTheory done null "$cone_sha" '{"rebuilt":0}'
  printf '%s\n' '{"type":"batch","state":"cancelled","failure":null}'
} > "$state/$final_batch.events"
{
  printf 'if [[ -f %q && -f %q ]]; then mv %q %q; fi\n' \
    "$state/$replacement.batch" "$state/$first_batch.replayed" \
    "$state/$first_batch.replayed" "$state/$first_batch.events"
  printf 'if [[ -f %q ]]; then mv %q %q; rm %q; fi\n' \
    "$state/$final_batch.batch" "$state/$replacement.replayed" \
    "$state/$replacement.events" "$state/on-submit"
} > "$state/on-submit"
rm -f "$local_log"
printf 'trace from an earlier build\n' > "${local_log%/*}/proof-trace.log"
run resubmitted-later-revocation 1 build --remote-exec "$coordinator" --remote-only --force=theory BTheory
rm "$state/$first_batch.events" "$state/$replacement.events" "$state/$final_batch.events"
require_grep_count 2 'resubmitting' "$tmpdir/resubmitted-later-revocation.log"
require_grep 'remote rxf:BTheory: cached' "$tmpdir/resubmitted-later-revocation.log"
cmp "$tmpdir/later-target.log" "$local_log"
require_no_file "${local_log%/*}/proof-trace.log"

# A cache eviction keeps the first batch's log. A definitive proof failure
# or a known hashless rebuild supersedes it even if the replacement stops.
failed_b_sha=$(seed_worker_log "$tmpdir/failed-target.log" $'holbuild failed theorem: b_thm\nholbuild failed tactic top input goal:\nF\nholbuild end failed tactic top input goal')
expired_attempt_sha=$(seed_worker_log "$tmpdir/expired-attempt.log" "the worker failure before lease expiry")
for outcome in evicted-cache legacy-hashless cancelled disconnected json-cancelled json-disconnected memory-cancelled memory-disconnected missed-hashless expired-receipt expired-carried expired-cancelled expired-disconnected; do
  n=$(find "$state" -maxdepth 1 -name '*.batch' | wc -l)
  first_batch=b$((n + 1))
  replacement=b$((n + 2))
  {
    record_action "$key" rxf:BTheory done null "$first_sha" '{"rebuilt":1}'
    printf '{"type":"batch","state":"failed","failure":"resubmit: an action is still missing blob %s after 3 attempts"}\n' "$first_sha"
  } > "$state/$first_batch.events"
  {
    if [[ $outcome == evicted-cache || $outcome == legacy-hashless ]]; then
      if [[ $outcome == evicted-cache ]]; then
        record_action "$key" rxf:BTheory done null "$cone_sha" '{"rebuilt":0}'
        record_action "$key" rxf:BTheory failed null "$cone_sha" '{"rebuilt":0}'
      else
        record_action "$key" rxf:BTheory failed null "" '{"rebuilt":1}'
      fi
      printf '{"type":"batch","state":"failed","failure":"resubmit: rxf:BTheory (theory %s) is not in the cache after it built"}\n' "$key"
    elif [[ $outcome == missed-hashless ]]; then
      record_action "$key" rxf:BTheory done null "$cone_sha" '{"rebuilt":0}' missing
      printf '%s\n' '{"type":"batch","state":"cancelled","failure":null}'
    elif [[ $outcome == expired-* ]]; then
      receipt= worker_log=
      case $outcome in
        expired-receipt) receipt=$later_b_sha ;;
        expired-cancelled|expired-disconnected)
          worker_log=$expired_attempt_sha
          record_action "$force_a_key" rxf:ATheory running null ""
          ;;
      esac
      record_action "$key" rxf:BTheory failed '"lease expired 3 times"' "$worker_log" null "$receipt"
      case $outcome in
        expired-cancelled)
          record_action "$force_a_key" rxf:ATheory cancelled null ""
          printf '%s\n' '{"type":"batch","state":"cancelled","failure":null}'
          ;;
        expired-disconnected) ;;
        *) printf '%s\n' '{"type":"batch","state":"failed","failure":"rxf:BTheory: lease expired 3 times"}' ;;
      esac
    else
      record_action "$force_a_key" rxf:ATheory running null ""
      kind=proof
      if [[ $outcome == memory-* ]]; then kind=memory; fi
      record_action "$key" rxf:BTheory failed "\"$kind\"" "$failed_b_sha" '{"rebuilt":0}'
      if [[ $outcome == *cancelled ]]; then
        record_action "$force_a_key" rxf:ATheory cancelled null ""
        printf '%s\n' '{"type":"batch","state":"cancelled","failure":null}'
      fi
    fi
  } > "$state/$replacement.events"
  expected=75
  if [[ $outcome == evicted-cache || $outcome == legacy-hashless ]]; then
    printf 'if [[ -f %q ]]; then touch %q; rm %q; fi\n' \
      "$state/$replacement.batch" "$state/refuse" "$state/on-submit" > "$state/on-submit"
  elif [[ $outcome == *cancelled || $outcome == missed-hashless ]]; then
    expected=1
  fi
  rm -f "$local_log"
  failed_attempt_log=$project/.holbuild/logs/remote/$expired_attempt_sha.log
  rm -f "$failed_attempt_log"
  if [[ $outcome == *-hashless ]]; then cp "$tmpdir/resubmitted-first.log" "$local_log"; fi
  output_options=()
  if [[ $outcome == json-* ]]; then output_options=(--json); fi
  run "resubmitted-$outcome" "$expected" "${output_options[@]}" build --remote-exec "$coordinator" --remote-only --force=theory BTheory
  rm "$state/$first_batch.events" "$state/$replacement.events"
  require_grep 'resubmitting' "$tmpdir/resubmitted-$outcome.log"
  if [[ $outcome == evicted-cache || $outcome == legacy-hashless ]]; then
    rm "$state/refuse"
    require_grep_count 2 'resubmitting' "$tmpdir/resubmitted-$outcome.log"
    require_grep 'batch refused by the stub' "$tmpdir/resubmitted-$outcome.log"
    if [[ $outcome == legacy-hashless ]]; then
      require_grep_count 1 'could not fetch the remote build log for rxf:BTheory' "$tmpdir/resubmitted-$outcome.log"
      require_no_file "$local_log"
    else
      cmp "$tmpdir/resubmitted-first.log" "$local_log"
    fi
  elif [[ $outcome == missed-hashless ]]; then
    require_grep 'remote rxf:BTheory: cached' "$tmpdir/resubmitted-$outcome.log"
    require_grep_count 1 'could not fetch the remote build log for rxf:BTheory' "$tmpdir/resubmitted-$outcome.log"
    require_no_file "$local_log"
  elif [[ $outcome == expired-* ]]; then
    require_grep 'lease expired 3 times' "$tmpdir/resubmitted-$outcome.log"
    if [[ $outcome == expired-receipt ]]; then
      cmp "$tmpdir/later-target.log" "$local_log"
    else
      cmp "$tmpdir/resubmitted-first.log" "$local_log"
    fi
    if [[ $outcome == expired-cancelled || $outcome == expired-disconnected ]]; then
      require_grep 'the worker failure before lease expiry' "$tmpdir/resubmitted-$outcome.log"
      cmp "$tmpdir/expired-attempt.log" "$failed_attempt_log"
    fi
  else
    if [[ $outcome == memory-* ]]; then
      require_grep 'remote rxf:BTheory: failed (memory)' "$tmpdir/resubmitted-$outcome.log"
    elif [[ $outcome == json-* ]]; then
      require_grep_count 1 '"event":"node_failed".*"target":"BTheory".*"kind":"proof_failure"' "$tmpdir/resubmitted-$outcome.log"
    else
      require_grep 'proof failed on a remote worker while building BTheory' "$tmpdir/resubmitted-$outcome.log"
    fi
    cmp "$tmpdir/failed-target.log" "$local_log"
  fi
done

# A second terminal eviction of the same key fails without another retry.
n=$(find "$state" -maxdepth 1 -name '*.batch' | wc -l)
first_batch=b$((n + 1))
replacement=b$((n + 2))
{
  record_action "$key" rxf:BTheory done null "$first_sha" '{"rebuilt":1}'
  record_action "$key" rxf:BTheory failed null "" '{"rebuilt":1}' "$first_sha" previous_execution_log_sha256
  printf '{"type":"batch","state":"failed","failure":"resubmit: rxf:BTheory (theory %s) is not in the cache after it built"}\n' "$key"
} > "$state/$first_batch.events"
cp "$state/$first_batch.events" "$state/$replacement.events"
rm -f "$local_log"
eviction_status=0
(cd "$project" && HOLBUILD_COMMAND_RECORD=$tmpdir/eviction-record.json exec env HOLBUILD_COMMAND_RECORD_PID=$BASHPID \
   "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --remote-cache "$remote_url" --json build --remote-exec "$coordinator" \
   --remote-only --force=theory BTheory) > "$tmpdir/terminal-eviction.log" 2>&1 || eviction_status=$?
expect_exit terminal-eviction 75 "$eviction_status"
rm "$state/$first_batch.events" "$state/$replacement.events"
require_grep_count 1 'resubmitting' "$tmpdir/terminal-eviction.log"
cmp "$tmpdir/resubmitted-first.log" "$local_log"
python3 - "$tmpdir/terminal-eviction.log" "$tmpdir/eviction-record.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as events:
    event, = (row for row in map(json.loads, (line for line in events if line.startswith("{")))
              if row["event"] == "node_failed")
with open(sys.argv[2]) as record:
    failure, = json.load(record)["failures"]
assert event["target"] == failure["theory"] == "BTheory", (event, failure)
assert event["failure"]["kind"] == failure["kind"] == "internal", (event, failure)
PY

# An independent proof failure must not turn an eviction into a worker failure.
write_action_theorem "$project" EvictionProof bool eviction_proof 'FAIL_TAC "mixed batch proof failure"'
mixed_key=$(exec_action_client action-spec EvictionProofTheory | action_field - rxf:EvictionProofTheory 2)
run eviction-proof-seed 1 build --remote-exec "$coordinator" --remote-only EvictionProofTheory
mixed_sha=$(result_log_hash "$state/result-$mixed_key")
outage_sha=$(seed_worker_log "$tmpdir/eviction-log-outage.log" "completed log which the cache cannot serve")
for scenario in with-log without-log legacy-missing-blob unavailable-blob; do
  case $scenario in
    with-log) digest=$first_sha; previous=$digest ;;
    without-log) digest=; previous=missing ;;
    legacy-missing-blob) digest=$(printf '0%.0s' {1..64}); previous= ;;
    unavailable-blob)
      digest=$outage_sha; previous=$digest
      echo 500 > "$tmpdir/cache-control/cas-get-status-$digest"
      ;;
  esac
  n=$(find "$state" -maxdepth 1 -name '*.batch' | wc -l)
  events="$state/b$((n + 1)).events"
  {
    record_action "$key" rxf:BTheory failed null "$digest" '{"rebuilt":1}' "$previous"
    record_action "$mixed_key" rxf:EvictionProofTheory failed '"proof"' "$mixed_sha" '{"rebuilt":0}'
    printf '{"type":"batch","state":"failed","failure":"resubmit: rxf:BTheory (theory %s) is not in the cache after it built"}\n' "$key"
  } > "$events"
  rm -f "$local_log"
  run "mixed-eviction-$scenario" 1 --json build --remote-exec "$coordinator" --remote-only \
    --force=theory BTheory EvictionProofTheory
  rm "$events"
  if [[ $scenario == with-log ]]; then cmp "$tmpdir/resubmitted-first.log" "$local_log"; else require_no_file "$local_log"; fi
  if [[ $scenario == legacy-missing-blob || $scenario == unavailable-blob ]]; then
    require_grep_count 1 'could not fetch the remote build log for rxf:BTheory' "$tmpdir/mixed-eviction-$scenario.log"
  fi
  if [[ $scenario == unavailable-blob ]]; then
    rm "$tmpdir/cache-control/cas-get-status-$digest"
    require_grep '"event":"node_failed".*"target":"EvictionProofTheory".*"theorem":"eviction_proof"' "$tmpdir/mixed-eviction-$scenario.log"
  fi
  python3 - "$tmpdir/mixed-eviction-$scenario.log" <<'PY'
import json
import sys

with open(sys.argv[1]) as events:
    failed = [(row["target"], row["failure"]["kind"])
              for row in map(json.loads, (line for line in events if line.startswith("{")))
              if row["event"] == "node_failed"]
assert sorted(failed) == [("BTheory", "internal"), ("EvictionProofTheory", "proof_failure")], failed
PY
done
rm "$project/src/EvictionProofScript.sml"

if [[ $(uname -s) == Linux ]]; then
  n=$(find "$state" -maxdepth 1 -name '*.batch' | wc -l)
  events="$state/b$((n + 1)).events"
  record_action "$key" rxf:BTheory done null "$first_sha" '{"rebuilt":1}' > "$events"
  rm -f "$local_log"
  LD_PRELOAD="$tmpdir/fail-reattach-pipe.so" HOLBUILD_TEST_LIBCURL=libholbuild-test-no-such-curl.so \
    run reattach-pipe 75 build --remote-exec "$coordinator" --remote-only --force=theory BTheory
  rm "$events"
  require_grep 'could not open the event stream for batch' "$tmpdir/reattach-pipe.log"
  cmp "$tmpdir/resubmitted-first.log" "$local_log"
fi

for flag in --force=project --force=full --force --force-project --force-full; do
  : > "$state/results"
  run force-scope 0 build --remote-exec "$coordinator" --remote-only "$flag" BTheory
  [[ $(wc -l < "$state/results") -eq 2 ]] || { cat "$state/results" >&2; exit 1; }
  require_grep '^rxf:ATheory status=built$' "$state/results"
  require_grep '^rxf:BTheory status=built$' "$state/results"
done

# Explicitly skipping checkpoints must survive the remote boundary, with
# both persistent worker checkpoint trees and shared heaps.
for shared in no yes; do
  [[ $shared == no ]] || touch "$state/share-heaps"
  run checkpoint-seed 0 build --remote-exec "$coordinator" --remote-only --force=theory BTheory
  run skip-checkpoints 0 build --remote-exec "$coordinator" --remote-only --force=theory --skip-checkpoints BTheory
  require_grep '^probe-before-theorem$' "$local_log"
  batch=$(batch_ids skip-checkpoints)
  spec=$(awk '$1 == "action" { print $4 }' "$state/$batch.batch")
  require_grep '^option skip-checkpoints=true$' "$remote_root/cas/$spec"
done
rm "$state/share-heaps"

# Trace policy applies to the root package's theories and bypasses both
# worker whole-action reuse and checkpoint replay, also with shared heaps.
touch "$state/share-heaps"
for flag in --trace-steps --goalfrag-trace; do
  : > "$state/results"
  HOLBUILD_TIMING_LOG=$tmpdir/trace-target.timing run trace-target 0 build --remote-exec "$coordinator" --remote-only "$flag" BTheory
  require_grep '^rxf:ATheory status=built$' "$state/results"
  require_grep '^rxf:BTheory status=built$' "$state/results"
  require_grep 'holbuild proof-ir trace:' "$tmpdir/trace-target.log"
  require_grep 'proof step trace log: .*rxf/BTheory/proof-trace.log' "$tmpdir/trace-target.log"
  require_grep 'theorem=b_thm' "$local_log"
  cmp "$local_log" "$project/.holbuild/logs/current/rxf/BTheory/proof-trace.log"
  [[ $(local_hol_runs "$tmpdir/trace-target.timing") -eq 0 ]] || { cat "$tmpdir/trace-target.timing" >&2; exit 1; }
  batch=$(batch_ids trace-target)
  spec=$(action_field "$state/$batch.batch" rxf:BTheory 4)
  require_grep '^option trace-steps=true$' "$remote_root/cas/$spec"
done
rm "$state/share-heaps"

# A lost required log fails closed instead of silently succeeding or
# repeating a forced build on the client.
touch "$state/drop-log"
run force-log-missing 75 build --remote-exec "$coordinator" --remote-only --force=theory BTheory
require_grep 'could not fetch the remote build log for rxf:BTheory' "$tmpdir/force-log-missing.log"
require_no_grep 'Theory built\|building locally' "$tmpdir/force-log-missing.log"
[[ ! -e "$local_log" ]] || { echo 'stale forced log survived' >&2; exit 1; }
run force-log-local 0 build --remote-exec "$coordinator" --force=theory BTheory
require_grep 'could not fetch the remote build log.*building locally' "$tmpdir/force-log-local.log"
require_grep 'BTheory built' "$tmpdir/force-log-local.log"
require_grep 'remote execution verdict: PASS' "$local_log"
run trace-log-missing 75 build --remote-exec "$coordinator" --remote-only --trace-steps BTheory
for theory in ATheory BTheory; do
  for log in build.log proof-trace.log; do
    [[ ! -e "$project/.holbuild/logs/current/rxf/$theory/$log" ]] ||
      { echo "stale trace log survived: $theory/$log" >&2; exit 1; }
  done
done
run trace-log-local 0 build --remote-exec "$coordinator" --trace-steps BTheory
require_grep 'could not fetch the remote build log.*building locally' "$tmpdir/trace-log-local.log"
require_grep 'ATheory built' "$tmpdir/trace-log-local.log"
require_grep 'BTheory built' "$tmpdir/trace-log-local.log"
require_grep 'theorem=b_thm' "$local_log"
cmp "$local_log" "$project/.holbuild/logs/current/rxf/BTheory/proof-trace.log"
rm "$state/drop-log"

# An attached batch must cover the requested forced/traced targets.
run attach-parent 0 build --remote-exec "$coordinator" --detach --force=theory ATheory
parent_batch=$(batch_ids attach-parent)
for flag in --force=theory --trace-steps; do
  run attach-missing 75 build --remote-exec "$coordinator" --remote-only --attach "$parent_batch" "$flag" BTheory
  require_grep 'remote batch did not execute the required theory rxf:BTheory' "$tmpdir/attach-missing.log"
  require_no_grep 'holbuild proof-ir trace:' "$tmpdir/attach-missing.log"
done

# A cached retry can carry a complete log from a run with tracing off.
{
  record_action "$force_a_key" rxf:ATheory done null "$cone_sha" '{"rebuilt":0}' "$force_a_sha"
  printf '%s\n' '{"type": "batch", "state": "done", "failure": null}'
} > "$state/$parent_batch.events"
printf 'stale proof trace\n' > "${force_a_log%/*}/proof-trace.log"
run trace-attached-cache 0 build --remote-exec "$coordinator" --remote-only --attach "$parent_batch" --trace-steps ATheory
cmp "$tmpdir/finished-ancestor.log" "$force_a_log"
require_no_file "${force_a_log%/*}/proof-trace.log"
require_no_grep 'proof step trace log:' "$tmpdir/trace-attached-cache.log"
rm "$state/$parent_batch.events"

# Requeued actions replace the previous execution's now-evicted log.
touch "$state/requeue-log"
for snapshot in no yes; do
  [[ $snapshot == no ]] || touch "$state/requeue-snapshot"
  run trace-requeued 0 build --remote-exec "$coordinator" --remote-only --trace-steps BTheory
  require_grep_count 2 '^proof step trace log:' "$tmpdir/trace-requeued.log"
  require_grep 'theorem=b_thm' "$local_log"
done
rm "$state/requeue-log" "$state/requeue-snapshot"

# A completed ancestor's missing log cannot hide cancellation or the failed
# child's proof diagnostic, or print traces from a batch that will be retried.
touch "$state/drop-success-log" "$state/cancel-after-actions"
run trace-cancelled 1 build --remote-exec "$coordinator" --remote-only --trace-steps BTheory
require_grep 'remote execution: batch .* cancelled' "$tmpdir/trace-cancelled.log"
require_grep 'could not fetch the remote build log for rxf:ATheory' "$tmpdir/trace-cancelled.log"
require_no_grep 'holbuild proof-ir trace:' "$tmpdir/trace-cancelled.log"
rm "$state/cancel-after-actions"
rm "$state/drop-success-log"
run trace-before-failure 0 build --remote-exec "$coordinator" --remote-only --trace-steps BTheory
require_file "${local_log%/*}/proof-trace.log"
touch "$state/drop-success-log"
sed -i 's/ACCEPT_TAC a_thm/FAIL_TAC "review regression"/' "$project/src/BScript.sml"
run trace-failed-child 1 build --remote-exec "$coordinator" --remote-only --trace-steps BTheory
require_grep 'review regression' "$tmpdir/trace-failed-child.log"
require_grep 'review regression' "$local_log"
require_no_file "${local_log%/*}/proof-trace.log"
require_grep 'could not fetch the remote build log for rxf:ATheory' "$tmpdir/trace-failed-child.log"
require_no_grep 'before theorem=a_thm' "$tmpdir/trace-failed-child.log"
rm "$state/drop-success-log"


# An outage fetching an ordinary ancestor's optional log must not discard
# the forced target's result or require local HOL execution.
project=$tmpdir/optional-log-project
write_simple_project "$project" rxoptional
write_theories optional-log-outage
touch "$state/optional-log-outage"
HOLBUILD_TIMING_LOG=$tmpdir/optional-log.timing run optional-log 0 build --remote-exec "$coordinator" --remote-only --force=theory BTheory
require_grep 'could not fetch the remote build log for rxoptional:ATheory' "$tmpdir/optional-log.log"
[[ $(local_hol_runs "$tmpdir/optional-log.timing") -eq 0 ]] || { cat "$tmpdir/optional-log.timing" >&2; exit 1; }
require_grep 'build.execute' "$tmpdir/optional-log.timing"
rm "$state/optional-log-outage"

# A batch that fails for resubmission after its workers built ATheory: B's
# worker finds A missing, so the resubmitted batch rechecks A, which its
# worker finds built and reports with no log.  A's log from the first batch
# must still reach logs/current.
project=$tmpdir/resubmit-logs-project
write_simple_project "$project" rxresubmitlogs
write_theories resubmit-logs
a_key=$(exec_action_client action-spec BTheory | action_field - rxresubmitlogs:ATheory 2)
[[ -n $a_key ]] || { echo "no action for ATheory" >&2; exit 1; }
echo "rxresubmitlogs:BTheory theory $a_key" > "$state/fail-missing"
: > "$state/results"
run resubmit-logs 0 build --remote-exec "$coordinator" --remote-only BTheory
require_grep "resubmitting with 1 theories rebuilt or rechecked" "$tmpdir/resubmit-logs.log"
[[ "$(< "$state/results")" == \
   $'rxresubmitlogs:ATheory status=built\nrxresubmitlogs:ATheory status=cached\nrxresubmitlogs:BTheory status=built' ]] ||
  { echo "worker results:" >&2; cat "$state/results" >&2; exit 1; }
for theory in ATheory BTheory; do
  require_file "$project/.holbuild/logs/current/rxresubmitlogs/$theory/build.log"
done
require_grep "Theory \"A\" took" "$project/.holbuild/logs/current/rxresubmitlogs/ATheory/build.log"
# A resubmission naming B itself leaves A, which the remote cache now
# holds, out of the second batch; A's log still comes from the first.
write_theories resubmit-logs-left-out
rm -rf "$project/.holbuild/logs/current"
b_key=$(exec_action_client action-spec BTheory | action_field - rxresubmitlogs:BTheory 2)
echo "rxresubmitlogs:BTheory theory $b_key" > "$state/fail-missing"
: > "$state/results"
run resubmit-logs-left-out 0 build --remote-exec "$coordinator" --remote-only BTheory
require_grep "resubmitting with 1 theories rebuilt or rechecked" "$tmpdir/resubmit-logs-left-out.log"
[[ "$(< "$state/results")" == $'rxresubmitlogs:ATheory status=built\nrxresubmitlogs:BTheory status=built' ]] ||
  { echo "worker results:" >&2; cat "$state/results" >&2; exit 1; }
for theory in ATheory BTheory; do
  require_file "$project/.holbuild/logs/current/rxresubmitlogs/$theory/build.log"
done

# A theory that finished with its log after its batch failed is reported
# cancelled with that log; the resubmission, naming B, leaves A out, and A's
# log still comes from the first batch.
write_theories resubmit-logs-cancelled
rm -rf "$project/.holbuild/logs/current"
b_key=$(exec_action_client action-spec BTheory | action_field - rxresubmitlogs:BTheory 2)
echo "rxresubmitlogs:BTheory theory $b_key" > "$state/fail-missing"
touch "$state/cancel-done"
run resubmit-logs-cancelled 0 build --remote-exec "$coordinator" --remote-only BTheory
rm "$state/cancel-done"
require_grep "remote rxresubmitlogs:ATheory: cancelled" "$tmpdir/resubmit-logs-cancelled.log"
require_grep "resubmitting with 1 theories rebuilt or rechecked" "$tmpdir/resubmit-logs-cancelled.log"
require_grep "Theory \"A\" took" "$project/.holbuild/logs/current/rxresubmitlogs/ATheory/build.log"
# Or its result came before the failed batch's stream ended, which shows it
# cancelled with its new log.
write_theories resubmit-logs-streamed
rm -rf "$project/.holbuild/logs/current"
b_key=$(exec_action_client action-spec BTheory | action_field - rxresubmitlogs:BTheory 2)
echo "rxresubmitlogs:BTheory theory $b_key" > "$state/fail-missing"
echo streamed > "$state/cancel-done"
run resubmit-logs-streamed 0 build --remote-exec "$coordinator" --remote-only BTheory
rm "$state/cancel-done"
require_grep "resubmitting with 1 theories rebuilt or rechecked" "$tmpdir/resubmit-logs-streamed.log"
require_grep "Theory \"A\" took" "$project/.holbuild/logs/current/rxresubmitlogs/ATheory/build.log"

# A theory that fails in the resubmitted batch keeps no log from the first:
# on the second submission, A's worker fails it.
write_theories resubmit-logs-failed
rm -rf "$project/.holbuild/logs/current"
a_key=$(exec_action_client action-spec BTheory | action_field - rxresubmitlogs:ATheory 2)
echo "rxresubmitlogs:BTheory theory $a_key" > "$state/fail-missing"
echo "[[ ! -e '$state/submitted' ]] || echo rxresubmitlogs:ATheory > '$state/fail-result'; touch '$state/submitted'" \
  > "$state/on-submit"
run resubmit-logs-failed 75 build --remote-exec "$coordinator" --remote-only BTheory
rm "$state/on-submit" "$state/submitted"
require_grep "resubmitting with 1 theories rebuilt or rechecked" "$tmpdir/resubmit-logs-failed.log"
require_grep "rxresubmitlogs:ATheory: failed (internal)" "$tmpdir/resubmit-logs-failed.log"
require_no_file "$project/.holbuild/logs/current/rxresubmitlogs/ATheory/build.log"

# A resubmission that finds everything built already still restores the
# first batch's logs: B's worker builds it, then reports a blob missing.
write_theories resubmit-logs-built
rm -rf "$project/.holbuild/logs/current"
echo "rxresubmitlogs:BTheory blob $(printf '0%.0s' {1..64})" > "$state/fail-missing-built"
run resubmit-logs-built 0 build --remote-exec "$coordinator" --remote-only BTheory
require_grep "still missing blob 0* after 3 attempts; .*; resubmitting$" "$tmpdir/resubmit-logs-built.log"
require_grep "nothing to build remotely" "$tmpdir/resubmit-logs-built.log"
for theory in ATheory BTheory; do
  require_file "$project/.holbuild/logs/current/rxresubmitlogs/$theory/build.log"
done

# Each resubmission rebuilds again every theory an earlier one was for, since
# a failed batch may have cancelled that repair: B's worker finds A missing,
# then, in the resubmitted batch, B itself.
write_theories resubmit-again
a_key=$(exec_action_client action-spec BTheory | action_field - rxresubmitlogs:ATheory 2)
b_key=$(exec_action_client action-spec BTheory | action_field - rxresubmitlogs:BTheory 2)
echo "rxresubmitlogs:BTheory theory $a_key" > "$state/fail-missing"
printf '%s\n' "echo x >> '$state/submits'" \
  "[[ \$(wc -l < '$state/submits') -ne 2 ]] || echo 'rxresubmitlogs:BTheory theory $b_key' > '$state/fail-missing'" \
  > "$state/on-submit"
run resubmit-again 0 build --remote-exec "$coordinator" --remote-only BTheory
rm "$state/on-submit" "$state/submits"
[[ $(grep -c "resubmitting with 1 theories rebuilt or rechecked" "$tmpdir/resubmit-again.log") -eq 1 &&
   $(grep -c "resubmitting with 2 theories rebuilt or rechecked" "$tmpdir/resubmit-again.log") -eq 1 ]] ||
  { cat "$tmpdir/resubmit-again.log" >&2; exit 1; }

# The client cap must reach the HOL child, before Poly/ML consumes --maxheap.
copy_nondet heap-cap rxheap
cat > "$tmpdir/heap-cap/src/HeapScript.sml" <<'SML'
Theory Heap
Ancestors bool
val _ =
  let
    val ins = TextIO.openIn "/proc/self/cmdline"
    val text = TextIO.inputAll ins before TextIO.closeIn ins
  in
    print ("heap-child-argv: " ^ String.translate (fn #"\000" => " " | c => str c) text ^ "\n")
  end
SML
run_remote_copy heap-cap heap-cap --max-heap 4096 --remote-cache "$remote_url" build \
  --remote-exec "$coordinator" --remote-only HeapTheory
heap_key=$(awk '$1 == "action" && $5 == "rxheap:HeapTheory" { print $2 }' "$state/"*.batch)
heap_log=$(result_log_hash "$state/result-$heap_key")
require_grep '^heap-child-argv: .*/bin/hol .*--maxheap 4096 run ' "$remote_root/cas/$heap_log"

# Seed the client with an entry built without a tactic timeout.
copy_nondet timeout-contract rxtimeout
write_action_theorem "$tmpdir/timeout-contract" Timeout bool timeout_thm 'simp[]'
run_logged timeout-seed 0 in_copy timeout-contract --remote-cache "$remote_url" build --tactic-timeout 0 TimeoutTheory
timeout_metadata=$tmpdir/timeout-contract/.holbuild/dep/rxtimeout/src/TimeoutScript.sml.key
require_grep '^proof_timeout=none$' "$timeout_metadata"
cp "$timeout_metadata" "$tmpdir/timeout-weak-metadata"
timeout_key=$(sed -n 's/^input_key=//p' "$timeout_metadata")
timeout_manifest=$tmpdir/timeout-contract-cache/actions/$timeout_key/manifest
cp "$timeout_manifest" "$tmpdir/timeout-weak-manifest"
timeout_ac=$(exec_action_cache_key "$timeout_key")
require_grep '^proof-timeout=none$' "$remote_root/ac/$timeout_ac"
run_remote_copy timeout-strict timeout-contract --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --remote-only --tactic-timeout 2.5 TimeoutTheory
require_grep 'remote execution: remote workers finished 1 of 1 theories' "$tmpdir/timeout-strict.log"
require_grep 'TimeoutTheory restored from cache' "$tmpdir/timeout-strict.log"
require_no_grep 'Theory built' "$tmpdir/timeout-strict.log"
require_grep '^proof-timeout=2.5$' "$remote_root/ac/$timeout_ac"
require_grep '^proof-timeout=2.5$' "$timeout_manifest"
require_grep '^proof_timeout=2.5$' "$timeout_metadata"

# The remote entry can already be strong before planning, so no batch runs.
# Put back the client's older manifest and metadata to exercise that case.
cp "$tmpdir/timeout-weak-manifest" "$timeout_manifest"
cp "$tmpdir/timeout-weak-metadata" "$timeout_metadata"
run_logged timeout-cached 0 in_copy timeout-contract --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --remote-only --tactic-timeout 2.5 TimeoutTheory
require_grep 'remote execution: nothing to build remotely' "$tmpdir/timeout-cached.log"
require_grep 'TimeoutTheory restored from cache' "$tmpdir/timeout-cached.log"
require_no_grep 'remote batch\|Theory built' "$tmpdir/timeout-cached.log"
require_grep '^proof-timeout=2.5$' "$timeout_manifest"
require_grep '^proof_timeout=2.5$' "$timeout_metadata"

# A stricter request submits just the named target when relaxed dependencies
# are allowed. The worker replaces its earlier entry with a stronger one.
write_simple_project "$tmpdir/target-timeouts" rxtargettimeouts
link_hol_toolchain_cache "$tmpdir/target-timeouts-cache"
write_action_theorem "$tmpdir/target-timeouts" TimeoutParent bool timeout_parent_thm 'simp[]'
write_action_theorem "$tmpdir/target-timeouts" TimeoutTarget TimeoutParent timeout_target_thm 'ACCEPT_TAC timeout_parent_thm'
timeout_build=(--remote-cache "$remote_url" build --remote-exec "$coordinator" --remote-only)
relaxed_timeout=(--allow-cache-timeout-discrepancy --tactic-timeout 1)
target_metadata=$tmpdir/target-timeouts/.holbuild/dep/rxtargettimeouts/src
run_logged target-timeout-seed 0 in_copy target-timeouts "${timeout_build[@]}" TimeoutTargetTheory
require_grep '^proof_timeout=2.5$' "$target_metadata/TimeoutTargetScript.sml.key"
rm -rf "$tmpdir/target-timeouts/.holbuild"
run_logged target-timeout-relaxed 0 in_copy target-timeouts "${timeout_build[@]}" \
  "${relaxed_timeout[@]}" TimeoutTargetTheory
require_grep 'remote execution: nothing to build remotely' "$tmpdir/target-timeout-relaxed.log"
require_grep '^proof_timeout=2.5$' "$target_metadata/TimeoutTargetScript.sml.key"
run_logged target-timeout-strict 0 in_copy target-timeouts "${timeout_build[@]}" \
  "${relaxed_timeout[@]}" --strict-target-cache-timeouts TimeoutTargetTheory
require_grep 'remote execution: remote workers finished 1 of 1 theories' "$tmpdir/target-timeout-strict.log"
require_grep 'TimeoutTargetTheory restored from cache' "$tmpdir/target-timeout-strict.log"
require_grep '^proof_timeout=2.5$' "$target_metadata/TimeoutParentScript.sml.key"
require_grep '^proof_timeout=1.0$' "$target_metadata/TimeoutTargetScript.sml.key"
run_logged target-timeout-repeat 0 in_copy target-timeouts "${timeout_build[@]}" \
  "${relaxed_timeout[@]}" --strict-target-cache-timeouts TimeoutTargetTheory
require_grep 'remote execution: nothing to build remotely' "$tmpdir/target-timeout-repeat.log"

# Plan AfterGenTheory after the first batch restores the generated Gen2ML.sml.
gen2=$tmpdir/generated-two-phase
write_simple_project "$gen2" rxgen2
link_hol_toolchain_cache "$tmpdir/generated-two-phase-cache"
cat >> "$gen2/holproject.toml" <<'TOML'

[actions.Use2Lib]
deps = ["Gen2Theory"]
TOML
cat > "$gen2/src/Gen2Script.sml" <<'SML'
Theory Gen2
Ancestors bool

fun holbuild_extra_outputs (_ : string list) = ();
val () = holbuild_extra_outputs ["Gen2ML.sml"];
val () = let val out = TextIO.openOut "Gen2ML.sml"
         in TextIO.output (out, "structure Gen2ML = struct val k = 7 end\n"); TextIO.closeOut out end;
val gen2_thm = save_thm("gen2_thm", TRUTH);
SML
cat > "$gen2/src/Use2Lib.sml" <<'SML'
structure Use2Lib = struct val v = Gen2ML.k + 1 end
SML
cat > "$gen2/src/AfterGenScript.sml" <<'SML'
Theory AfterGen
Ancestors Gen2
Libs Use2Lib

val _ = if Use2Lib.v = 8 then () else raise Fail "bad Use2Lib.v";
val after_gen_thm = save_thm("after_gen_thm", TRUTH);
SML
requests_before=$(wc -l < "$state/requests.log")
run_remote_copy gen2 generated-two-phase --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --remote-only --priority=3 AfterGenTheory
require_submit_probes "$state/requests.log" "$requests_before" "true false"
require_grep "Gen2Theory restored from cache" "$tmpdir/gen2.log"
[[ $(grep -c '^POST /v1/batches?priority=3&probe=' "$state/requests.log") -ge 2 ]] || { cat "$state/requests.log" >&2; exit 1; }
require_grep "Use2Lib built" "$tmpdir/gen2.log"
require_grep "AfterGenTheory restored from cache" "$tmpdir/gen2.log"
require_no_grep "Theory built" "$tmpdir/gen2.log"
require_file "$gen2/src/Gen2ML.sml"
python3 - "$gen2" <<'PYCODE'
import hashlib,json,pathlib,sys
root=pathlib.Path(sys.argv[1])
records=[json.loads(p.read_text()) for p in (root/'.holbuild/commands').glob('*.json')]
assert len(records)==1 and len(records[0]['plans'])==1, records
source=next(s for s in records[0]['plans'][0]['newly_observed_sources'] if s['path']=='src/Gen2ML.sml')
assert source['sha256']==hashlib.sha256((root/'src/Gen2ML.sml').read_bytes()).hexdigest(), source
PYCODE

# Plain check uses the remote prebuild, then reads the restored theory data.
# Fingerprint check also sends its HOL session to the coordinator.
copy_nondet check-remote rxchk
cat > "$tmpdir/check-remote/src/ChkScript.sml" <<'SML'
Theory Chk
Ancestors bool
val chk_thm = save_thm("chk_thm", TRUTH);
SML
requests_before=$(wc -l < "$state/requests.log")
run_remote_copy check-remote check-remote --remote-cache "$remote_url" check ChkTheory:chk_thm \
  --remote-exec "$coordinator" --remote-only
require_submit_probes "$state/requests.log" "$requests_before" false
require_grep "remote execution: remote workers finished 1 of 1 theories" "$tmpdir/check-remote.log"
require_grep "ChkTheory restored from cache" "$tmpdir/check-remote.log"
require_grep "^ChkTheory.chk_thm: clean (1 theorem)$" "$tmpdir/check-remote.log"
require_no_grep "ChkTheory built" "$tmpdir/check-remote.log"
batch=$(batch_ids check-remote)
spec=$(awk '$1 == "action" { print $4 }' "$state/$batch.batch")
require_grep '^option promote-preload=true$' "$remote_root/cas/$spec"
require_grep '^holbuild preload in_use=[0-9]* threshold=1073741824 not promoted$' \
  "$tmpdir/check-remote/.holbuild/logs/current/rxchk/ChkTheory/build.log"

copy_nondet check-fp-remote rxchkfp
cat > "$tmpdir/check-fp-remote/src/ChkFpScript.sml" <<'SML'
Theory ChkFp
Ancestors bool
val chk_fp_thm = save_thm("chk_fp_thm", TRUTH);
SML
run_remote_copy check-fp-remote check-fp-remote --remote-cache "$remote_url" check --fingerprint ChkFpTheory \
  --remote-exec "$coordinator" --remote-only
require_grep "ChkFpTheory restored from cache" "$tmpdir/check-fp-remote.log"
require_grep "^fingerprint	ChkFpTheory	theorem	chk_fp_thm	" "$tmpdir/check-fp-remote.log"

# run --remote-exec --remote-only builds/restores explicit --from theories and
# script-inferred FromScripts theories (even when [run].loads is empty and when
# --remote-exec / --remote-only trail the script argument).
copy_nondet run-from-remote rxrunfrom
cat > "$tmpdir/run-from-remote/src/RunFromScript.sml" <<'SML'
Theory RunFrom
Ancestors bool
val run_from_thm = save_thm("run_from_thm", TRUTH);
SML
cat > "$tmpdir/run-from-remote/probe-from.sml" <<'SML'
val _ = load "RunFromTheory";
val _ = print ("RUN_FROM_THM=" ^ Int.toString (length (DB.thms "RunFrom")) ^ "\n");
SML
requests_before=$(wc -l < "$state/requests.log")
run_remote_copy run-from-remote run-from-remote --remote-cache "$remote_url" run --from RunFromTheory \
  "$tmpdir/run-from-remote/probe-from.sml" --remote-exec "$coordinator" --remote-only
require_submit_probes "$state/requests.log" "$requests_before" true
require_grep "RunFromTheory restored from cache" "$tmpdir/run-from-remote.log"
require_grep "RUN_FROM_THM=1" "$tmpdir/run-from-remote.log"
require_no_grep "RunFromTheory built" "$tmpdir/run-from-remote.log"

copy_nondet run-infer-remote rxruninf
cat > "$tmpdir/run-infer-remote/src/RunInfScript.sml" <<'SML'
Theory RunInf
Ancestors bool
val run_inf_thm = save_thm("run_inf_thm", TRUTH);
SML
cat > "$tmpdir/run-infer-remote/probe-infer.sml" <<'SML'
val _ = load "RunInfTheory";
val _ = print "RUN_INFER_OK\n";
SML
run_remote_copy run-infer-remote run-infer-remote --remote-cache "$remote_url" run \
  "$tmpdir/run-infer-remote/probe-infer.sml" --remote-exec "$coordinator" --remote-only
require_grep "RunInfTheory restored from cache" "$tmpdir/run-infer-remote.log"
require_grep "RUN_INFER_OK" "$tmpdir/run-infer-remote.log"
require_no_grep "RunInfTheory built" "$tmpdir/run-infer-remote.log"

# run pre-builds without proof steps, as heap does: an inferred theory the
# workers built for build --skip-proof-steps is reused, with no second batch
# demanding a step timeout its slow tactic exceeds.
copy_nondet run-plain-remote rxrunplain
sed -i 's/^members = \["src"\]$/&\ntactic_timeout = 0.1/' "$tmpdir/run-plain-remote/holproject.toml"
require_grep '^tactic_timeout = 0.1$' "$tmpdir/run-plain-remote/holproject.toml"
cat > "$tmpdir/run-plain-remote/src/RunSlowScript.sml" <<'SML'
Theory RunSlow
Ancestors bool
fun slow_tac g = (OS.Process.sleep (Time.fromReal 0.45); ACCEPT_TAC TRUTH g);
Theorem run_slow_thm:
  T
Proof
  slow_tac
QED
SML
cat > "$tmpdir/run-plain-remote/probe-slow.sml" <<'SML'
val _ = load "RunSlowTheory";
val _ = print "RUN_SLOW_OK\n";
SML
run_remote_copy run-plain-build run-plain-remote --remote-cache "$remote_url" build --skip-proof-steps \
  --remote-exec "$coordinator" --remote-only RunSlowTheory
require_grep "remote execution: remote workers finished 1 of 1 theories" "$tmpdir/run-plain-build.log"
run_remote_copy run-plain-remote run-plain-remote --remote-cache "$remote_url" run \
  "$tmpdir/run-plain-remote/probe-slow.sml" --remote-exec "$coordinator" --remote-only
require_grep "RUN_SLOW_OK" "$tmpdir/run-plain-remote.log"
require_no_grep "remote batch\|RunSlowTheory built" "$tmpdir/run-plain-remote.log"

copy_nondet heap-remote rxheapcmd
cat >> "$tmpdir/heap-remote/holproject.toml" <<'TOML'

[[heap]]
name = "myheap"
output = "myheap.heap"
objects = ["HeapCmdTheory"]

[[executable]]
name = "myexe"
output = "myexe.exe"
objects = ["HeapCmdTheory", "ExeMain"]
TOML
cat > "$tmpdir/heap-remote/src/HeapCmdScript.sml" <<'SML'
Theory HeapCmd
Ancestors bool
val heap_cmd_thm = save_thm("heap_cmd_thm", TRUTH);
SML
cat > "$tmpdir/heap-remote/src/ExeMain.sml" <<'SML'
fun main () = print "EXE_REMOTE_OK\n"
SML
requests_before=$(wc -l < "$state/requests.log")
run_remote_copy heap-remote heap-remote --remote-cache "$remote_url" heap myheap \
  --remote-exec "$coordinator" --remote-only
require_submit_probes "$state/requests.log" "$requests_before" true
require_grep "HeapCmdTheory restored from cache" "$tmpdir/heap-remote.log"
require_no_grep "HeapCmdTheory built" "$tmpdir/heap-remote.log"
require_file "$tmpdir/heap-remote/myheap.heap"

copy_nondet exe-remote rxexecmd
cp "$tmpdir/heap-remote/holproject.toml" "$tmpdir/exe-remote/holproject.toml"
sed -i 's/^name = "rxheapcmd"/name = "rxexecmd"/' "$tmpdir/exe-remote/holproject.toml"
cp "$tmpdir/heap-remote/src/HeapCmdScript.sml" "$tmpdir/heap-remote/src/ExeMain.sml" "$tmpdir/exe-remote/src/"
run_remote_copy exe-remote exe-remote --remote-cache "$remote_url" executable myexe \
  --remote-exec "$coordinator" --remote-only
require_grep "HeapCmdTheory restored from cache" "$tmpdir/exe-remote.log"
require_grep "ExeMain built" "$tmpdir/exe-remote.log"
require_no_grep "HeapCmdTheory built" "$tmpdir/exe-remote.log"
require_file "$tmpdir/exe-remote/myexe.exe"

copy_nondet export-remote rxexpcmd
cat > "$tmpdir/export-remote/src/ExpCmdScript.sml" <<'SML'
Theory ExpCmd
Ancestors bool
val exp_cmd_thm = save_thm("exp_cmd_thm", TRUTH);
SML
run_remote_copy export-remote export-remote --remote-cache "$remote_url" export --build \
  --remote-exec "$coordinator" --remote-only -o "$tmpdir/expcmd.hbx" ExpCmdTheory
require_grep "ExpCmdTheory restored from cache" "$tmpdir/export-remote.log"
require_grep "exported .* cache action.* to $tmpdir/expcmd.hbx" "$tmpdir/export-remote.log"
require_no_grep "ExpCmdTheory built" "$tmpdir/export-remote.log"
require_file "$tmpdir/expcmd.hbx"

# A fresh materialization can use local CAS entries without probing HTTP.
# A worker that needs those entries must still receive them remotely.
copy_nondet local-cas rxlocalcas
cat > "$tmpdir/local-cas/src/LocalBaseScript.sml" <<'SML'
Theory LocalBase
Ancestors bool
Theorem local_base: T
Proof
  simp[]
QED
SML
cat > "$tmpdir/local-cas/src/LocalMidScript.sml" <<'SML'
Theory LocalMid
Ancestors LocalBase
Theorem local_mid: T
Proof
  ACCEPT_TAC local_base
QED
SML
in_copy local-cas build LocalMidTheory > "$tmpdir/local-cas-seed.log" 2>&1
in_copy local-cas clean LocalBaseTheory LocalMidTheory > /dev/null
: > "$request_log"
run_logged local-cas-restore 0 in_copy local-cas --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --remote-only LocalMidTheory
require_grep 'LocalMidTheory restored from cache' "$tmpdir/local-cas-restore.log"
require_no_grep 'remote batch' "$tmpdir/local-cas-restore.log"
require_no_grep ' /ac/\| /cas/' "$request_log"

cat > "$tmpdir/local-cas/src/LocalTopScript.sml" <<'SML'
Theory LocalTop
Ancestors LocalMid
Theorem local_top: T
Proof
  ACCEPT_TAC local_mid
QED
SML
in_copy local-cas clean LocalBaseTheory LocalMidTheory > /dev/null
run_remote_copy local-cas-dependency local-cas --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --remote-only LocalTopTheory
batch=$(batch_ids local-cas-dependency)
require_grep '^action .* rxlocalcas:LocalTopTheory$' "$state/$batch.batch"
require_no_grep '^action .* rxlocalcas:LocalBaseTheory$\|^action .* rxlocalcas:LocalMidTheory$' "$state/$batch.batch"
require_grep 'remote workers finished 1 of 1 theories' "$tmpdir/local-cas-dependency.log"

in_copy local-cas clean LocalMidTheory > /dev/null
run_remote_copy local-cas-force local-cas --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --remote-only --force=theory LocalMidTheory
batch=$(batch_ids local-cas-force)
require_grep '^action .* rxlocalcas:LocalMidTheory$' "$state/$batch.batch"

cat > "$tmpdir/local-cas/src/LocalDetachedScript.sml" <<'SML'
Theory LocalDetached
Ancestors bool
Theorem local_detached: T
Proof
  simp[]
QED
SML
in_copy local-cas build LocalDetachedTheory > "$tmpdir/local-cas-detach-seed.log" 2>&1
in_copy local-cas clean LocalDetachedTheory > /dev/null
in_copy local-cas --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --remote-only --detach LocalDetachedTheory > "$tmpdir/local-cas-detach.log" 2>&1
batch=$(batch_ids local-cas-detach)
require_grep '^action .* rxlocalcas:LocalDetachedTheory$' "$state/$batch.batch"
run_remote_copy local-cas-attach local-cas --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --remote-only --attach "$batch" LocalDetachedTheory

# A failed marked batch prints the handle of each failing step.
copy_nondet marked-failures rxmarkedfailures
for name in Bad1 Bad2; do
  lower=$(echo "$name" | tr 'A-Z' 'a-z')
  cat > "$tmpdir/marked-failures/src/${name}Script.sml" <<SML
Theory $name
Ancestors bool
Theorem $lower: F
Proof
  ACCEPT_TAC TRUTH
QED
SML
done
: > "$state/keep-going"
status=0
in_copy marked-failures --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --probes-may-follow Bad1Theory Bad2Theory > "$tmpdir/marked-failures.log" 2>&1 || status=$?
rm "$state/keep-going"
expect_exit marked-failures 1 "$status"
require_grep_count 1 "holbuild probe-point.*decl=bad1" "$tmpdir/marked-failures.log"
require_grep_count 1 "holbuild probe-point.*decl=bad2" "$tmpdir/marked-failures.log"

# A target that passed in the same batch needs its log too: the failure
# can't fall back to a local build that would run none of its proofs.
cat > "$tmpdir/marked-failures/src/GoodScript.sml" <<'SML'
Theory Good
Ancestors bool
Theorem good: T
Proof
  ACCEPT_TAC TRUTH
QED
SML
echo rxmarkedfailures:GoodTheory > "$state/log-outage"
: > "$state/keep-going"
status=0
in_copy marked-failures --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --probes-may-follow Bad1Theory GoodTheory > "$tmpdir/marked-good-outage.log" 2>&1 || status=$?
rm "$state/keep-going" "$state/log-outage"
expect_exit marked-good-outage 1 "$status"
require_grep "could not fetch the remote build log for rxmarkedfailures:GoodTheory" "$tmpdir/marked-good-outage.log"
require_grep 'theorem: bad1' "$tmpdir/marked-good-outage.log"
require_no_grep "building.*locally" "$tmpdir/marked-good-outage.log"

# The same for a passing target whose log holds no block.
echo rxmarkedfailures:GoodTheory > "$state/strip-probe-block"
echo "(* stripped *)" >> "$tmpdir/marked-failures/src/GoodScript.sml"
: > "$state/keep-going"
status=0
in_copy marked-failures --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --probes-may-follow Bad1Theory GoodTheory > "$tmpdir/marked-good-unchecked.log" 2>&1 || status=$?
rm "$state/keep-going" "$state/strip-probe-block"
expect_exit marked-good-unchecked 1 "$status"
require_grep "has no probe-points block" "$tmpdir/marked-good-unchecked.log"
require_no_grep "could not fetch the remote build log for rxmarkedfailures:GoodTheory" "$tmpdir/marked-good-unchecked.log"
require_no_grep "building.*locally" "$tmpdir/marked-good-unchecked.log"
require_grep 'theorem: bad1' "$tmpdir/marked-good-unchecked.log"

# The failed proof's own log being out of reach doesn't start its local rerun
# before the passing target's block is checked.
echo "(* again *)" >> "$tmpdir/marked-failures/src/GoodScript.sml"
echo rxmarkedfailures:Bad1Theory > "$state/log-outage"
echo rxmarkedfailures:GoodTheory > "$state/strip-probe-block"
: > "$state/keep-going"
status=0
in_copy marked-failures --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --probes-may-follow Bad1Theory GoodTheory > "$tmpdir/marked-bad-nolog.log" 2>&1 || status=$?
rm "$state/keep-going" "$state/strip-probe-block" "$state/log-outage"
expect_exit marked-bad-nolog 1 "$status"
require_grep "has no probe-points block" "$tmpdir/marked-bad-nolog.log"
require_no_grep "building.*locally" "$tmpdir/marked-bad-nolog.log"

# A failed proof whose log has no handle block is rerun locally, as one whose
# log is missing is, and the rerun prints the handle.
echo rxmarkedfailures:Bad1Theory > "$state/strip-probe-block"
echo "(* cut *)" >> "$tmpdir/marked-failures/src/Bad1Script.sml"
: > "$state/keep-going"
status=0
in_copy marked-failures --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --probes-may-follow Bad1Theory > "$tmpdir/marked-bad-cut.log" 2>&1 || status=$?
rm "$state/keep-going" "$state/strip-probe-block"
expect_exit marked-bad-cut 1 "$status"
require_grep_count 1 "holbuild probe-point.*decl=bad1" "$tmpdir/marked-bad-cut.log"
require_grep "building.*locally" "$tmpdir/marked-bad-cut.log"

# Two independent proof failures retain both logs and restore the healthy
# branch; descendants are skipped rather than reported as extra failures.
copy_nondet multi-failure rxmultifailure
for name in BadA BadB; do
  cat > "$tmpdir/multi-failure/src/${name}Script.sml" <<SML
Theory $name
Ancestors bool
val _ = raise Fail "independent remote failure $name";
SML
done
cat > "$tmpdir/multi-failure/src/HealthyScript.sml" <<'SML'
Theory Healthy
Ancestors bool
Theorem healthy: T
Proof
  ACCEPT_TAC TRUTH
QED
SML
cat > "$tmpdir/multi-failure/src/BlockedScript.sml" <<'SML'
Theory Blocked
Ancestors BadA
val _ = raise Fail "BLOCKED_REMOTE_MUST_NOT_RUN";
SML
: > "$state/keep-going"
: > "$state/ran"
status=0
in_copy multi-failure --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --remote-only BadATheory BadBTheory HealthyTheory BlockedTheory \
  > "$tmpdir/multi-failure.log" 2>&1 || status=$?
[[ $status -eq 1 ]] || { cat "$tmpdir/multi-failure.log" >&2; exit 1; }
require_grep 'remote failure summary: 2 failed, 1 skipped' "$tmpdir/multi-failure.log"
require_grep 'independent remote failure BadA' "$tmpdir/multi-failure.log"
require_grep 'independent remote failure BadB' "$tmpdir/multi-failure.log"
require_grep 'remote rxmultifailure:BlockedTheory: skipped' "$tmpdir/multi-failure.log"
require_grep 'HealthyTheory restored from cache' "$tmpdir/multi-failure.log"
require_no_grep 'BlockedTheory' "$state/ran"
require_no_grep 'BLOCKED_REMOTE_MUST_NOT_RUN' "$tmpdir/multi-failure.log"
for name in BadA BadB Healthy; do
  require_file "$tmpdir/multi-failure/.holbuild/logs/current/rxmultifailure/${name}Theory/build.log"
done
require_file "$tmpdir/multi-failure/.holbuild/obj/src/HealthyTheory.dat"
batch=$(batch_ids multi-failure)
while read -r tag key ac spec theory; do
  [[ $tag == action ]] || continue
  if [[ $theory == rxmultifailure:HealthyTheory ]]; then
    require_file "$remote_root/ac/$ac"
  else
    [[ ! -e "$remote_root/ac/$ac" ]] || { echo "$theory published failed or skipped outputs" >&2; exit 1; }
  fi
done < "$state/$batch.batch"

# A coordinator may omit all failure log hashes. Successful independent
# outputs are still restored before requesting a local diagnostic retry.
while read -r tag key ac spec theory; do
  if [[ $tag == action && $theory == rxmultifailure:Bad* ]]; then
    sed -i '/^log=/d' "$state/result-$key"
  fi
done < "$state/$batch.batch"
# Reattach to the recorded failure without rerunning the stand-in workers.
touch "$state/fail"
in_copy multi-failure clean HealthyTheory > /dev/null
[[ ! -e "$tmpdir/multi-failure/.holbuild/obj/src/HealthyTheory.dat" ]]
HOLBUILD_CACHE=$tmpdir/multi-failure-cache project=$tmpdir/multi-failure \
  run multi-failure-nolog 75 build --remote-exec "$coordinator" \
  --remote-only --attach "$batch" BadATheory BadBTheory HealthyTheory BlockedTheory
rm "$state/fail"
require_file "$tmpdir/multi-failure/.holbuild/obj/src/HealthyTheory.dat"
require_grep "could not fetch the failed theory's build log: BadATheory" "$tmpdir/multi-failure-nolog.log"
require_grep "could not fetch the failed theory's build log: BadBTheory" "$tmpdir/multi-failure-nolog.log"
require_no_grep 'Theory built\|building locally' "$tmpdir/multi-failure-nolog.log"

# A non-proof final failure must install the healthy branch too, even though
# --remote-only requests a local retry rather than diagnosing the proof.
while read -r tag key ac spec theory; do
  if [[ $tag == action && $theory == rxmultifailure:Bad* ]]; then
    sed -i 's/^failure=.*/failure=memory/' "$state/result-$key"
  fi
done < "$state/$batch.batch"
touch "$state/fail"
in_copy multi-failure clean HealthyTheory > /dev/null
HOLBUILD_CACHE=$tmpdir/multi-failure-cache project=$tmpdir/multi-failure \
  run multi-failure-memory 75 build --remote-exec "$coordinator" \
  --remote-only --attach "$batch" BadATheory BadBTheory HealthyTheory BlockedTheory
rm "$state/fail"
require_grep 'remote failure summary: 2 failed, 1 skipped' "$tmpdir/multi-failure-memory.log"
require_grep 'failed (memory)' "$tmpdir/multi-failure-memory.log"
require_file "$tmpdir/multi-failure/.holbuild/obj/src/HealthyTheory.dat"
require_no_grep 'Theory built\|building locally' "$tmpdir/multi-failure-memory.log"

# A reported non-proof log can disappear from the cache before the client
# fetches it. Keep the remote failure and report the missing local copy.
while read -r tag key ac spec theory; do
  if [[ $tag == action && $theory == rxmultifailure:Bad* ]]; then
    printf 'log=%064d\n' 0 >> "$state/result-$key"
  fi
done < "$state/$batch.batch"
touch "$state/fail"
in_copy multi-failure clean HealthyTheory > /dev/null
HOLBUILD_CACHE=$tmpdir/multi-failure-cache project=$tmpdir/multi-failure \
  run multi-failure-memory-missing-log 75 build --remote-exec "$coordinator" \
  --remote-only --attach "$batch" BadATheory BadBTheory HealthyTheory BlockedTheory
rm "$state/fail"
require_grep "could not fetch the failed theory's build log: BadATheory" "$tmpdir/multi-failure-memory-missing-log.log"
require_grep "could not fetch the failed theory's build log: BadBTheory" "$tmpdir/multi-failure-memory-missing-log.log"
require_file "$tmpdir/multi-failure/.holbuild/obj/src/HealthyTheory.dat"
require_no_grep 'Theory built\|building locally' "$tmpdir/multi-failure-memory-missing-log.log"

in_copy multi-failure --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --remote-only --detach --fail-fast BadATheory > "$tmpdir/multi-fail-fast.log" 2>&1
require_grep '^POST /v1/batches?fail_fast=true&probe=' "$state/requests.log"

# A theory whose pipelined attempt and plain build both fail: the client
# diagnoses the plain build, not the attempt's report the worker appended to
# the log after it.
copy_nondet fallback-failure rxfallbackfailure
cat > "$tmpdir/fallback-failure/src/FallsScript.sml" <<'SML'
Theory Falls
Ancestors bool
val _ = raise Fail "falls pipelined and plain";
SML
cat > "$tmpdir/fallback-failure/src/AfterFallsScript.sml" <<'SML'
Theory AfterFalls
Ancestors Falls
SML
: > "$state/pipeline"
status=0
in_copy fallback-failure --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --remote-only AfterFallsTheory > "$tmpdir/fallback-failure.log" 2>&1 || status=$?
rm "$state/pipeline"
[[ $status -eq 1 ]] || { cat "$tmpdir/fallback-failure.log" >&2; exit 1; }
require_grep '^holbuild: pipeline: building plain: ' \
  "$tmpdir/fallback-failure/.holbuild/logs/current/rxfallbackfailure/FallsTheory/build.log"
require_grep 'falls pipelined and plain' "$tmpdir/fallback-failure.log"
require_no_grep 'pipeline: building plain' "$tmpdir/fallback-failure.log"


# A spec the worker rejects before any HOL runs has no log; its reason
# reaches the client with the failure.
cat > "$tmpdir/local-cas/src/LocalUntrustedScript.sml" <<'SML'
Theory LocalUntrusted
Ancestors bool
Theorem local_untrusted: T
Proof
  simp[]
QED
SML
touch "$state/untrusted"
set +e
in_copy local-cas --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --remote-only LocalUntrustedTheory > "$tmpdir/local-cas-untrusted.log" 2>&1
untrusted_status=$?
set -e
rm "$state/untrusted"
[[ $untrusted_status == 75 ]] || { cat "$tmpdir/local-cas-untrusted.log" "$tmpdir/worker.log" >&2; exit 1; }
require_grep '^detail=exec-action HOL repository is not trusted by this worker: ' "$tmpdir/worker.result"
require_no_grep '^log=' "$tmpdir/worker.result"
require_grep 'holbuild: remote rxlocalcas:LocalUntrustedTheory: failed (spec-rejected: exec-action HOL repository is not trusted by this worker: ' \
  "$tmpdir/local-cas-untrusted.log"


# The missing-input replay below needs the worker's normal resubmit signal.
rm "$state/keep-going"

cat > "$tmpdir/local-cas/src/PriorityScript.sml" <<'SML'
Theory Priority
Ancestors bool
Theorem priority_test: T
Proof
  simp[]
QED
SML
HOLBUILD_BATCH_DEADLINE_SECONDS=80 in_copy local-cas --remote-cache "$remote_url" --max-heap 4096 \
  build --remote-exec "$coordinator" --remote-only --batch-deadline=120 --priority 7 --fail-fast \
  PriorityTheory > "$tmpdir/priority.log" 2>&1
require_grep '^POST /v1/batches?fail_fast=true&priority=7&deadline_s=120&max_heap_mb=4096&probe=' "$state/requests.log"
HOLBUILD_BATCH_DEADLINE_SECONDS=80 in_copy local-cas --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --detach --priority=2147483647 LocalUntrustedTheory > "$tmpdir/priority-equals.log" 2>&1
require_grep '^POST /v1/batches?priority=2147483647&probe=' "$state/requests.log"

if in_copy local-cas --remote-cache "$remote_url" build --remote-exec "$coordinator" \
     --detach --batch-deadline=120 LocalUntrustedTheory > "$tmpdir/deadline-detach.log" 2>&1; then
  echo 'accepted --batch-deadline with --detach' >&2
  exit 1
fi
require_grep 'batch-deadline cannot be used with --detach' "$tmpdir/deadline-detach.log"
for value in 0 -1 3later; do
  if in_copy local-cas build --remote-exec "$coordinator" --batch-deadline "$value" PriorityTheory \
       > "$tmpdir/deadline-invalid.log" 2>&1; then
    echo "accepted invalid --batch-deadline=$value" >&2
    exit 1
  fi
  require_grep 'batch-deadline must be a positive integer' "$tmpdir/deadline-invalid.log"
done

for value in -1 1.5 urgent 2147483648; do
  if in_copy local-cas build --remote-exec "$coordinator" --priority "$value" PriorityTheory > "$tmpdir/priority-invalid.log" 2>&1; then
    echo "accepted invalid priority $value" >&2
    exit 1
  fi
  if [[ $value == 2147483648 ]]; then
    require_grep '^holbuild: --priority must be between 0 and 2147483647$' "$tmpdir/priority-invalid.log"
  else
    require_grep "^holbuild: invalid --priority: $value; expected an integer between 0 and 2147483647$" "$tmpdir/priority-invalid.log"
  fi
done
if in_copy local-cas build --priority 1 PriorityTheory > "$tmpdir/priority-no-exec.log" 2>&1; then
  echo 'accepted priority without remote execution' >&2
  exit 1
fi
require_grep 'priority needs --remote-exec URL' "$tmpdir/priority-no-exec.log"

in_copy local-cas --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --detach --speculative-loading LocalUntrustedTheory > "$tmpdir/speculative-default.log" 2>&1
require_grep '^POST /v1/batches?speculative_loading=16&probe=' "$state/requests.log"
in_copy local-cas --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --detach --priority 2 --speculative-loading=4 LocalUntrustedTheory > "$tmpdir/speculative.log" 2>&1
require_grep '^POST /v1/batches?priority=2&speculative_loading=4&probe=' "$state/requests.log"
for value in 0 65 1.5 x '' 999999999999999999999999999999; do
  if in_copy local-cas build --remote-exec "$coordinator" "--speculative-loading=$value" PriorityTheory \
       > "$tmpdir/speculative-invalid.log" 2>&1; then
    echo "accepted invalid --speculative-loading=$value" >&2
    exit 1
  fi
  require_grep "^holbuild: invalid --speculative-loading: $value; expected an integer between 1 and 64$" \
    "$tmpdir/speculative-invalid.log"
done
if in_copy local-cas build --speculative-loading PriorityTheory > "$tmpdir/speculative-no-exec.log" 2>&1; then
  echo 'accepted --speculative-loading without remote execution' >&2
  exit 1
fi
require_grep 'speculative-loading needs --remote-exec URL' "$tmpdir/speculative-no-exec.log"

# Reattaching can need a replacement batch after an input disappears.
cat > "$tmpdir/local-cas/src/PriorityChildScript.sml" <<'SML'
Theory PriorityChild
Ancestors Priority
Theorem priority_child_test: T
Proof
  simp[]
QED
SML
in_copy local-cas --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --remote-only PriorityChildTheory > "$tmpdir/priority-attach-seed.log" 2>&1
printf '\n(* changed parent *)\n' >> "$tmpdir/local-cas/src/PriorityScript.sml"
child_source=$(sha256sum "$tmpdir/local-cas/src/PriorityChildScript.sml" | cut -d' ' -f1)
rm "$remote_root/cas/$child_source" "$tmpdir/worker-cache/blobs/$child_source"
in_copy local-cas --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --detach --priority 9 PriorityChildTheory > "$tmpdir/priority-attach-detach.log" 2>&1
priority_batch=$(batch_ids priority-attach-detach)
[[ -n $priority_batch ]] || { cat "$tmpdir/priority-attach-detach.log" >&2; exit 1; }
in_copy local-cas --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  --remote-only --attach "$priority_batch" --priority 9 PriorityChildTheory > "$tmpdir/priority-attach.log" 2>&1
require_grep "still missing blob $child_source after 3 attempts; .*; resubmitting$" "$tmpdir/priority-attach.log"
require_grep_count 2 '^POST /v1/batches?priority=9&probe=false ' "$state/requests.log"
require_grep 'remote rxlocalcas:PriorityChildTheory: cached' "$tmpdir/priority-attach.log"

# Timings are execution results, not deterministic cached outputs. A forced
# rebuild must keep the resident entry and return the worker's diagnostic.
project=$tmpdir/publish-project
write_simple_project "$project" rxpublish
write_theories publish-log
cat >> "$project/src/BScript.sml" <<'SML'
fun holbuild_extra_outputs (_ : string list) = ()
val _ = holbuild_extra_outputs ["timing.txt"]
val _ =
  let val out = TextIO.openOut "timing.txt"
  in TextIO.output (out, Time.toString (Time.now ()) ^ "\n"); TextIO.closeOut out end
SML
run publish-seed 0 build --remote-exec "$coordinator" --remote-only BTheory
batch=$(batch_ids publish-seed)
ac=$(action_field "$state/$batch.batch" rxpublish:BTheory 3)
cp "$remote_root/ac/$ac" "$tmpdir/publish-resident"
run publish-conflict 75 build --remote-exec "$coordinator" --remote-only --force=theory BTheory
require_grep 'the remote cache holds different outputs for the action' "$tmpdir/publish-conflict.log"
require_grep 'existing outputs: .*extra:timing.txt=' "$tmpdir/publish-conflict.log"
require_grep 'new outputs: .*extra:timing.txt=' "$tmpdir/publish-conflict.log"
require_grep 'The same inputs must produce identical outputs' "$tmpdir/publish-conflict.log"
require_grep 'put timings in the build log instead' "$tmpdir/publish-conflict.log"
local_log=$project/.holbuild/logs/current/rxpublish/BTheory/build.log
require_grep "child log: $local_log" "$tmpdir/publish-conflict.log"
require_grep 'the remote cache holds different outputs for the action' "$local_log"
batch=$(batch_ids publish-conflict)
key=$(action_field "$state/$batch.batch" rxpublish:BTheory 2)
log_sha=$(result_log_hash "$state/result-$key")
[[ -n $log_sha && $(sha256sum < "$local_log" | cut -d' ' -f1) == "$log_sha" ]] ||
  { echo 'publish failure log is not the worker log' >&2; exit 1; }
cmp "$remote_root/ac/$ac" "$tmpdir/publish-resident"
require_no_grep 'Theory built\|building locally' "$tmpdir/publish-conflict.log"

# A lost log warns and removes the previous execution's log, without hiding
# the batch failure or changing its exit status.
touch "$state/drop-log"
run publish-missing-log 75 build --remote-exec "$coordinator" --remote-only --force=theory BTheory
rm "$state/drop-log"
require_grep "could not fetch the failed theory's build log: BTheory" "$tmpdir/publish-missing-log.log"
require_grep 'remote execution: batch .* failed' "$tmpdir/publish-missing-log.log"
require_no_file "$local_log"
cmp "$remote_root/ac/$ac" "$tmpdir/publish-resident"

project=$tmpdir/retried
write_simple_project "$project" rxr
for protocol in legacy memory-retry; do
  write_theories "retried-$protocol"
  echo '{}' > "$state/retried"
  retry='waiting (memory: killed by SIGKILL), attempts 1'
  if [[ $protocol == memory-retry ]]; then
    echo '{"state":"running","attempts":2,"memory_retry":{"attempt":1,"cause":"kernel-oom","max_heap_mb":12000,"max_attempts":3}}' > "$state/retried"
    retry='running (memory: kernel-oom at 12000 MiB: killed by SIGKILL), attempts 1 of 3'
  fi
  run "retried-$protocol" 0 build --remote-exec "$coordinator" --remote-only BTheory
  require_grep_count 1 "holbuild: remote rxr:BTheory: $retry, tier high, log /cas/$(printf 'c%.0s' {1..64})$" \
    "$tmpdir/retried-$protocol.log"
  require_grep 'holbuild: remote rxr:BTheory: done$' "$tmpdir/retried-$protocol.log"
done
rm "$state/retried"

# Cache ring replicas can disagree on an entry's timeout contract.  With the
# weaker copy on the node ranked first, batch export and restore must find the
# stronger one on the next node, also after this build copied the weaker one.
write_ring_timeout() {
  copy_nondet "$1" rxring
  write_action_theorem "$tmpdir/$1" Timeout bool ring_timeout_thm 'simp[]'
}
write_ring_timeout ring-seed
run_logged ring-weak 0 in_copy ring-seed --remote-cache "$remote_url" build --tactic-timeout 0 TimeoutTheory
ring_key=$(sed -n 's/^input_key=//p' "$tmpdir/ring-seed/.holbuild/dep/rxring/src/TimeoutScript.sml.key")
ring_ac=$(exec_action_cache_key "$ring_key")
require_grep '^proof-timeout=none$' "$remote_root/ac/$ring_ac"
cp "$remote_root/ac/$ring_ac" "$tmpdir/ring-weak-ac"
run_logged ring-strong 0 in_copy ring-seed --remote-cache "$remote_url" build --tactic-timeout 2.5 TimeoutTheory
require_grep '^proof-timeout=2.5$' "$remote_root/ac/$ring_ac"
cp "$remote_root/ac/$ring_ac" "$tmpdir/ring-strong-ac"

first_server_pid=$server_pid
first_url=$remote_url
first_request_log=$request_log
second_root=$tmpdir/remote-2
start_remote_cache_server "$second_root" "$tmpdir/server-2"
ring_server_pid=$server_pid
second_url=$remote_url
server_pid=$first_server_pid
remote_url=$first_url
request_log=$first_request_log
mkdir -p "$second_root/ac" "$second_root/cas"
for blob in $(awk '$1 == "blob" && length($2) == 64 { print $2 }' "$tmpdir/ring-strong-ac"); do
  cp "$remote_root/cas/$blob" "$second_root/cas/$blob"
done
ring_rank() { printf '%s:%s' "$1" "$ring_ac" | sha256sum | cut -d' ' -f1; }
if [[ $(ring_rank "$first_url") > $(ring_rank "$second_url") ]]; then
  ranked_roots=("$remote_root" "$second_root")
else
  ranked_roots=("$second_root" "$remote_root")
fi
cp "$tmpdir/ring-weak-ac" "${ranked_roots[0]}/ac/$ring_ac"
cp "$tmpdir/ring-strong-ac" "${ranked_roots[1]}/ac/$ring_ac"

write_ring_timeout ring-client
(cd "$tmpdir/ring-client" && HOLBUILD_CACHE=$tmpdir/ring-client-cache HOLBUILD_CACHE_TRACE=1 \
  "$HOLBUILD_BIN" --remote-cache "$first_url,$second_url" build --remote-exec "$coordinator" \
  --remote-only --tactic-timeout 2.5 TimeoutTheory) > "$tmpdir/ring-client.log" 2>&1 ||
  { cat "$tmpdir/ring-client.log" >&2; exit 1; }
require_grep 'remote execution: nothing to build remotely' "$tmpdir/ring-client.log"
require_grep 'entry passed over' "$tmpdir/ring-client.log"
require_grep 'TimeoutTheory restored from cache' "$tmpdir/ring-client.log"
require_no_grep 'remote batch\|Theory built' "$tmpdir/ring-client.log"
require_grep '^proof-timeout=2.5$' "$tmpdir/ring-client-cache/actions/$ring_key/manifest"
cmp "${ranked_roots[0]}/ac/$ring_ac" "$tmpdir/ring-weak-ac"

# A worker sees both replicas, while a reader sees only the weaker one.
# Export the action before restoring the fixture entries so the worker can
# confirm a cached result without rebuilding it.
rm "${ranked_roots[0]}/ac/$ring_ac" "${ranked_roots[1]}/ac/$ring_ac"
write_ring_timeout ring-spec
in_copy ring-spec --remote-cache "$first_url" action-spec --upload --tactic-timeout 2.5 TimeoutTheory \
  > "$tmpdir/ring-spec.batch" 2> "$tmpdir/ring-spec.log" ||
  { cat "$tmpdir/ring-spec.log" >&2; exit 1; }
ring_spec=$(action_field "$tmpdir/ring-spec.batch" rxring:TimeoutTheory 4)
[[ -n "$ring_spec" ]]
if [[ ${ranked_roots[1]} == "$remote_root" ]]; then
  single_url=$first_url
else
  single_url=$second_url
fi

ring_worker() {
  local name=$1 expected=${2:-cached}
  link_hol_toolchain_cache "$tmpdir/$name-cache"
  mkdir -p "$tmpdir/$name"
  (cd "$tmpdir/$name" && HOLBUILD_CACHE="$tmpdir/$name-cache" \
    "$HOLBUILD_BIN" --remote-cache "$first_url,$second_url" exec-action "$ring_spec" \
      --cache-limit-gb 1000 --result "$tmpdir/$name.result") > "$tmpdir/$name.log" 2>&1 ||
    { cat "$tmpdir/$name.log" "$tmpdir/$name.result" >&2; exit 1; }
  require_grep "^status=$expected\$" "$tmpdir/$name.result"
  if [[ $expected == cached ]]; then
    require_no_grep 'phase-ms=.*hol:' "$tmpdir/$name.result"
  else
    require_grep 'phase-ms=.*hol:' "$tmpdir/$name.result"
  fi
}

cp "$tmpdir/ring-strong-ac" "${ranked_roots[0]}/ac/$ring_ac"
cp "$tmpdir/ring-weak-ac" "${ranked_roots[1]}/ac/$ring_ac"
ring_worker ring-cached-worker
require_grep '^proof-timeout=2.5$' "${ranked_roots[1]}/ac/$ring_ac"
write_ring_timeout ring-single-reader
run_logged ring-single-reader 0 in_copy ring-single-reader --remote-cache "$single_url" build --remote-exec "$unreachable" \
  --remote-only --tactic-timeout 2.5 TimeoutTheory
require_grep 'remote execution: nothing to build remotely' "$tmpdir/ring-single-reader.log"
require_grep 'TimeoutTheory restored from cache' "$tmpdir/ring-single-reader.log"

# The first hydrate must filter a weak primary instead of rebuilding a
# theory already checked on the second replica.
cp "$tmpdir/ring-weak-ac" "${ranked_roots[0]}/ac/$ring_ac"
cp "$tmpdir/ring-strong-ac" "${ranked_roots[1]}/ac/$ring_ac"
ring_worker ring-filtered-worker
require_grep '^proof-timeout=2.5$' "${ranked_roots[0]}/ac/$ring_ac"

# A source build strengthens both existing copies too.
cp "$tmpdir/ring-weak-ac" "${ranked_roots[0]}/ac/$ring_ac"
cp "$tmpdir/ring-weak-ac" "${ranked_roots[1]}/ac/$ring_ac"
ring_worker ring-built-worker built
require_grep '^proof-timeout=2.5$' "${ranked_roots[0]}/ac/$ring_ac"
require_grep '^proof-timeout=2.5$' "${ranked_roots[1]}/ac/$ring_ac"

# The weaker replica can also differ from the stronger one in its .dat, as
# two builds whose proofs took different paths record different dependencies.
python3 - "$tmpdir/ring-strong-ac" "$tmpdir/ring-weak-dat-ac" "$remote_root/cas" "$second_root/cas" <<'PY'
import hashlib
import pathlib
import re
import sys

strong, weak, *stores = map(pathlib.Path, sys.argv[1:])
marker = b"manifest-text-v1\n"
header, manifest = strong.read_bytes().split(marker, 1)
dat = re.search(rb"(?m)^blob dat ([0-9a-f]{64})$", manifest).group(1)
other = (stores[0] / dat.decode()).read_bytes() + b"\n"
other_hash = hashlib.sha256(other).hexdigest().encode()
for store in stores:
    (store / other_hash.decode()).write_bytes(other)
manifest = manifest.replace(b"blob dat " + dat, b"blob dat " + other_hash)
manifest, count = re.subn(rb"(?m)^proof-timeout=2\.5$", b"proof-timeout=none", manifest)
assert count == 1
header, count = re.subn(rb"(?m)^blob " + dat + rb" \d+$", b"blob %s %d" % (other_hash, len(other)), header)
assert count == 1
header = re.sub(rb"(?m)^manifest-sha256 .*$", b"manifest-sha256 " + hashlib.sha256(manifest).hexdigest().encode(), header)
header = re.sub(rb"(?m)^manifest-size .*$", b"manifest-size %d" % len(manifest), header)
weak.write_bytes(header + marker + manifest)
PY
# ring_client NAME CACHE ARGS...: a --remote-only build of copy NAME with
# cache CACHE that restores TimeoutTheory without a batch.
ring_client() {
  local name=$1 cache=$2
  shift 2
  write_ring_timeout "$name"
  (cd "$tmpdir/$name" && HOLBUILD_CACHE=$tmpdir/$cache HOLBUILD_CACHE_TRACE=1 \
    "$HOLBUILD_BIN" --remote-cache "$first_url,$second_url" build --remote-exec "$coordinator" \
    --remote-only --tactic-timeout 2.5 "$@" TimeoutTheory) > "$tmpdir/$name.log" 2>&1 ||
    { cat "$tmpdir/$name.log" >&2; exit 1; }
  require_grep 'remote execution: nothing to build remotely' "$tmpdir/$name.log"
  require_grep 'TimeoutTheory restored from cache' "$tmpdir/$name.log"
  require_no_grep 'remote batch\|Theory built\|conflict' "$tmpdir/$name.log"
}
cp "$tmpdir/ring-weak-dat-ac" "${ranked_roots[0]}/ac/$ring_ac"
cp "$tmpdir/ring-strong-ac" "${ranked_roots[1]}/ac/$ring_ac"
# A build copies only the replica it can restore into its empty cache.
ring_client ring-dat-client ring-dat-client-cache
require_grep '^proof-timeout=2.5$' "$tmpdir/ring-dat-client-cache/actions/$ring_key/manifest"
# One that takes the weaker replica leaves it in its cache, and the stronger
# replica replaces it there for a build that can't use it.
ring_client ring-dat-flagged ring-dat-flagged-cache --allow-cache-timeout-discrepancy
require_grep '^proof-timeout=none$' "$tmpdir/ring-dat-flagged-cache/actions/$ring_key/manifest"
ring_client ring-dat-upgrade ring-dat-flagged-cache
require_grep '^proof-timeout=2.5$' "$tmpdir/ring-dat-flagged-cache/actions/$ring_key/manifest"
# A worker repairs such a replica wherever it is, with the stronger replica
# read first or with weaker ones only.
cp "$tmpdir/ring-strong-ac" "${ranked_roots[0]}/ac/$ring_ac"
cp "$tmpdir/ring-weak-dat-ac" "${ranked_roots[1]}/ac/$ring_ac"
ring_worker ring-dat-cached-worker
require_grep '^proof-timeout=2.5$' "${ranked_roots[1]}/ac/$ring_ac"
cp "$tmpdir/ring-weak-dat-ac" "${ranked_roots[0]}/ac/$ring_ac"
cp "$tmpdir/ring-weak-dat-ac" "${ranked_roots[1]}/ac/$ring_ac"
ring_worker ring-dat-built-worker built
require_grep '^proof-timeout=2.5$' "${ranked_roots[0]}/ac/$ring_ac"
require_grep '^proof-timeout=2.5$' "${ranked_roots[1]}/ac/$ring_ac"

# The plan record written after the POST keeps the stamps taken when planning
# hashed the inputs: an input whose link moves to an older file while the
# batch is submitted is hashed again by the next plan, which check mode
# compares with full planning.
project=$tmpdir/swap
write_simple_project "$project" rxswap
mkdir -p "$project/data"
cat >> "$project/holproject.toml" <<'TOML'

[actions.ATheory]
extra_inputs = ["data/in.txt"]
TOML
cat > "$project/src/AScript.sml" <<'SML'
Theory A
Ancestors bool
SML
echo one > "$project/one.txt"
echo two > "$project/two.txt"
ln -s ../one.txt "$project/data/in.txt"
# Neither file's stat is recent enough for the record to distrust it.
sleep 1.1
echo "ln -sfn ../two.txt '$project/data/in.txt'" > "$state/on-submit"
touch "$state/skip"
HOLBUILD_PLAN_RECORD=on run swap 0 --verbose build --remote-exec "$coordinator" --detach ATheory
rm "$state/on-submit"
[[ $(readlink "$project/data/in.txt") == ../two.txt ]] || { echo "the input was not swapped at the POST" >&2; exit 1; }
[[ $(plan_digest) != absent ]] || { cat "$tmpdir/swap.log" >&2; echo "the swap build wrote no plan record" >&2; exit 1; }
HOLBUILD_PLAN_RECORD=check run swap-check 0 --verbose build --remote-exec "$coordinator" --detach ATheory
rm "$state/skip"
require_grep "plan: from record (1 files rehashed" "$tmpdir/swap-check.log"

# A build resubmits for as long as each batch finds a theory missing that no
# earlier one did, past five resubmissions: T's worker finds C1 missing, then
# in each resubmitted batch the next of C2 ... C6, and the seventh batch builds.
project=$tmpdir/many-resubmits
write_simple_project "$project" rxmany
for n in 1 2 3 4 5 6; do
  printf 'Theory C%s\nAncestors bool\n' "$n" > "$project/src/C${n}Script.sml"
done
printf 'Theory T\nAncestors C1 C2 C3 C4 C5 C6\n' > "$project/src/TScript.sml"
spec=$(exec_action_client action-spec TTheory)
for n in 1 2 3 4 5 6; do
  echo "rxmany:TTheory theory $(action_field - "rxmany:C${n}Theory" 2 <<< "$spec")"
done > "$state/fail-missing-queue"
# Each submission arms the next miss.
printf '%s\n' "[[ ! -s '$state/fail-missing-queue' ]] || { head -n 1 '$state/fail-missing-queue' > '$state/fail-missing'; sed -i 1d '$state/fail-missing-queue'; }" \
  > "$state/on-submit"
run many-resubmits 0 build --remote-exec "$coordinator" --remote-only TTheory
rm "$state/on-submit" "$state/fail-missing-queue"
for n in 1 2 3 4 5 6; do
  require_grep "resubmitting with $n theories rebuilt or rechecked" "$tmpdir/many-resubmits.log"
done
require_grep_count 6 "resubmitting" "$tmpdir/many-resubmits.log"
require_grep "TTheory restored from cache" "$tmpdir/many-resubmits.log"

# A theory the export takes the remote cache to hold, because a cache node's
# disk still answers HEAD for a blob its store lost, but whose restore then
# misses: a --remote-only build resubmits it, forced, and its worker publishes
# the blob again.  The pass that resubmits reports no failure.
project=$tmpdir/restore-miss
write_simple_project "$project" rxmiss
# lose_dat_a: ATheory's .dat blob gone from the remote store, still answering HEAD.
lose_dat_a() {
  key_a=$(awk -F= '/^input_key=/ { print $2; exit }' "$project/.holbuild/dep/rxmiss/src/AScript.sml.key")
  dat_a=$(awk '$1 == "blob" && $2 == "dat" { print $3 }' "$HOLBUILD_CACHE/actions/$key_a/manifest")
  [[ -n $dat_a ]] || { echo "no .dat blob for ATheory" >&2; exit 1; }
  rm "$remote_root/cas/$dat_a"
  echo 200 > "$tmpdir/cache-control/cas-head-status-$dat_a"
}
# fresh_client NAME: a fresh tree and client cache, as on another host.
fresh_client() {
  rm -r "$project/.holbuild"
  HOLBUILD_CACHE=$tmpdir/$1-cache
  link_hol_toolchain_cache "$HOLBUILD_CACHE"
}
write_theories restore-miss
run restore-miss-base 0 build --remote-exec "$coordinator" --remote-only BTheory
lose_dat_a
fresh_client restore-miss
run restore-miss 0 --json build --remote-exec "$coordinator" --remote-only BTheory
require_grep "nothing to build remotely" "$tmpdir/restore-miss.log"
require_grep "1 theories the remote cache seemed to hold did not restore; resubmitting with 1 theories rebuilt or rechecked" \
  "$tmpdir/restore-miss.log"
batch=$(sed -n 's/.*holbuild: remote batch \(b[0-9]*\).*/\1/p' "$tmpdir/restore-miss.log")
require_grep "^action $key_a .* rxmiss:ATheory$" "$state/$batch.batch"
require_no_grep "^action .* rxmiss:BTheory$" "$state/$batch.batch"
[[ -f "$remote_root/cas/$dat_a" ]] || { echo "the resubmission did not publish ATheory's .dat again" >&2; exit 1; }
json_events restore-miss $'node_finished ATheory\nnode_finished BTheory\nbuild_finished'

# The same through a batch that finishes: the export sends the edited
# BTheory and leaves out ATheory, whose restore after the batch misses.
for outcome in done refused; do
  scenario=restore-miss-$outcome
  write_theories "$scenario"
  run "$scenario-base" 0 build --remote-exec "$coordinator" --remote-only ATheory
  lose_dat_a
  printf '(* edited *)\n' >> "$project/src/BScript.sml"
  fresh_client "$scenario"
  if [[ $outcome == refused ]]; then
    printf 'touch %q\nrm %q\n' "$state/refuse" "$state/on-submit" > "$state/on-submit"
    expected=75
  else
    expected=0
  fi
  : > "$tmpdir/server/requests.log"
  run "$scenario" "$expected" build --remote-exec "$coordinator" --remote-only BTheory
  mapfile -t batches < <(batch_ids "$scenario")
  [[ ${#batches[@]} -eq $((expected == 0 ? 2 : 1)) ]] || { cat "$tmpdir/$scenario.log" >&2; exit 1; }
  require_grep '^action .* rxmiss:BTheory$' "$state/${batches[0]}.batch"
  require_no_grep '^action .* rxmiss:ATheory$' "$state/${batches[0]}.batch"
  finished_at=$(grep -n 'remote execution: remote workers finished 1 of 1 theories' "$tmpdir/$scenario.log" | head -1 | cut -d: -f1)
  missed_at=$(grep -n '1 theories the remote cache seemed to hold did not restore; resubmitting with 1 theories rebuilt or rechecked' \
    "$tmpdir/$scenario.log" | cut -d: -f1)
  [[ -n $finished_at && -n $missed_at && $finished_at -lt $missed_at ]] || { cat "$tmpdir/$scenario.log" >&2; exit 1; }
  if [[ $outcome == refused ]]; then
    rm "$state/refuse"
    require_grep 'batch refused by the stub' "$tmpdir/$scenario.log"
    b_key=$(action_field "$state/${batches[0]}.batch" rxmiss:BTheory 2)
    log_sha=$(result_log_hash "$state/result-$b_key")
    require_grep_count 1 "^GET /cas/$log_sha$" "$tmpdir/server/requests.log"
    cmp "$remote_root/cas/$log_sha" "$project/.holbuild/logs/current/rxmiss/BTheory/build.log"
  else
    [[ -f "$remote_root/cas/$dat_a" ]] || { echo "the resubmission did not publish ATheory's .dat again" >&2; exit 1; }
    require_grep 'BTheory restored from cache' "$tmpdir/$scenario.log"
  fi
done

# A theory whose remote entry doesn't fit its parent's, as when a
# nondeterministic parent was built again: the restore rejects it, and the
# one resubmission rebuilds it and the theory depending on it.
project=$tmpdir/restore-misfit
mkdir -p "$project/src"
cp "$tmpdir/nondet/src/"*Script.sml "$project/src/"
sed 's/^name = "rxnd"/name = "rxmf"/' "$tmpdir/nondet/holproject.toml" > "$project/holproject.toml"
n_ac=$(exec_action_client action-spec PTheory | action_field - rxmf:NTheory 3)
[[ -n $n_ac ]] || { echo "no action for NTheory" >&2; exit 1; }
run restore-misfit-base 0 build PTheory
rm "$remote_root/ac/$n_ac"
fresh_client restore-misfit-again
run restore-misfit-again 0 build NTheory
fresh_client restore-misfit
run restore-misfit 0 build --remote-exec "$coordinator" --remote-only PTheory
require_grep "nothing to build remotely" "$tmpdir/restore-misfit.log"
require_grep "1 theories the remote cache seemed to hold did not restore; resubmitting with 2 theories rebuilt or rechecked" \
  "$tmpdir/restore-misfit.log"
require_grep_count 1 "resubmitting" "$tmpdir/restore-misfit.log"
require_grep "PTheory restored from cache" "$tmpdir/restore-misfit.log"

# A nondeterministic theory whose .dat the remote store lost, still answering
# HEAD: the forced rebuild has other outputs, and replaces the entry.
project=$tmpdir/restore-lost-nondet
mkdir -p "$project/src"
cp "$tmpdir/nondet/src/"*Script.sml "$project/src/"
sed 's/^name = "rxnd"/name = "rxln"/' "$tmpdir/nondet/holproject.toml" > "$project/holproject.toml"
run restore-lost-nondet-base 0 build NTheory
key_n=$(awk -F= '/^input_key=/ { print $2; exit }' "$project/.holbuild/dep/rxln/src/NScript.sml.key")
dat_n=$(awk '$1 == "blob" && $2 == "dat" { print $3 }' "$HOLBUILD_CACHE/actions/$key_n/manifest")
[[ -n $dat_n ]] || { echo "no .dat blob for NTheory" >&2; exit 1; }
rm "$remote_root/cas/$dat_n"
echo 200 > "$tmpdir/cache-control/cas-head-status-$dat_n"
fresh_client restore-lost-nondet
run restore-lost-nondet 0 build --remote-exec "$coordinator" --remote-only NTheory
require_grep "1 theories the remote cache seemed to hold did not restore; resubmitting with 1 theories rebuilt or rechecked" \
  "$tmpdir/restore-lost-nondet.log"
require_grep "replacing remote cache entry $key_n: the cache no longer holds all of its blobs" "$tmpdir/worker.log"
require_grep "NTheory restored from cache" "$tmpdir/restore-lost-nondet.log"

# A restore that restores ATheory and then misses BTheory: the pass after the
# resubmission reports ATheory neither again nor as unchanged.
project=$tmpdir/restore-miss
write_theories restore-miss-second
run restore-miss-second-base 0 build --remote-exec "$coordinator" --remote-only BTheory
key_b=$(awk -F= '/^input_key=/ { print $2; exit }' "$project/.holbuild/dep/rxmiss/src/BScript.sml.key")
dat_b=$(awk '$1 == "blob" && $2 == "dat" { print $3 }' "$HOLBUILD_CACHE/actions/$key_b/manifest")
[[ -n $dat_b ]] || { echo "no .dat blob for BTheory" >&2; exit 1; }
rm "$remote_root/cas/$dat_b"
echo 200 > "$tmpdir/cache-control/cas-head-status-$dat_b"
fresh_client restore-miss-second
run restore-miss-second 0 --json build --remote-exec "$coordinator" --remote-only BTheory
require_grep "1 theories the remote cache seemed to hold did not restore; resubmitting with 1 theories rebuilt or rechecked" \
  "$tmpdir/restore-miss-second.log"
json_events restore-miss-second $'node_finished ATheory\nnode_finished BTheory\nbuild_finished'
require_grep_count 2 '"event":"node_started"' "$tmpdir/restore-miss-second.log"
require_grep '"event":"build_finished".*"from_cache":2,"unchanged":0' "$tmpdir/restore-miss-second.log"

# ATheory misses, BTheory is skipped and the independent CTheory restores:
# node_finished's count of finished theories only goes up, across the pass
# that resubmits and the one after it, to the total.
write_theories restore-miss-count
cat > "$project/src/CScript.sml" <<SML
Theory C
Ancestors bool

Theorem c_thm:
  T
Proof
  simp[] (* restore-miss-count *)
QED
SML
run restore-miss-count-base 0 build --remote-exec "$coordinator" --remote-only BTheory CTheory
lose_dat_a
fresh_client restore-miss-count
run restore-miss-count 0 -j1 --json build --remote-exec "$coordinator" --remote-only BTheory CTheory
require_grep "1 theories the remote cache seemed to hold did not restore; resubmitting with 1 theories rebuilt or rechecked" \
  "$tmpdir/restore-miss-count.log"
python3 - "$tmpdir/restore-miss-count.log" "$project" <<'PY'
import json,sys
from pathlib import Path

events=[]
for line in open(sys.argv[1]):
    try: events.append(json.loads(line))
    except ValueError: pass
counts=[e['finished'] for e in events if e.get('event')=='node_finished']
total={e['total'] for e in events if e.get('event')=='node_finished'}
assert counts==[1,2,3] and total=={3}, (counts,total)
for event in events:
    if event['event'] in ('node_started', 'node_finished'):
        expected = str((Path(sys.argv[2]) / event['source']).resolve())
        assert event['source_path'] == expected, event
PY

# build --check-only: the workers check BTheory and publish nothing of it,
# and the client installs nothing of it; ATheory, which it loads, is built
# and restored as usual.  A failed proof fails the check as it fails a build.
project=$tmpdir/check-only
write_simple_project "$project" rxcheck
write_theories check-only
run check-only 0 build --remote-exec "$coordinator" --remote-only --check-only BTheory
require_grep "holbuild: remote rxcheck:BTheory: done" "$tmpdir/check-only.log"
require_grep '^BTheory built' "$tmpdir/check-only.log"
batch=$(sed -n 's/.*holbuild: remote batch \(b[0-9]*\).*/\1/p' "$tmpdir/check-only.log")
key_b=$(action_field "$state/$batch.batch" rxcheck:BTheory 3)
[[ -n $key_b ]] || { cat "$state/$batch.batch" >&2; exit 1; }
[[ ! -e "$remote_root/ac/$key_b" ]] || { echo "the check-only worker published BTheory" >&2; exit 1; }
[[ -f "$project/.holbuild/obj/src/ATheory.dat" ]] || { echo "ATheory was not restored" >&2; exit 1; }
[[ ! -e "$project/.holbuild/obj/src/BTheory.dat" ]] || { echo "the client installed BTheory" >&2; exit 1; }
sed -i 's/ACCEPT_TAC a_thm/FAIL_TAC "check-only failure"/' "$project/src/BScript.sml"
run check-only-fail 1 build --remote-exec "$coordinator" --remote-only --check-only BTheory
require_grep "check-only failure" "$tmpdir/check-only-fail.log"
write_theories check-only
touch "$state/drop-log"
run check-only-trace-local 0 build --remote-exec "$coordinator" --check-only --trace-steps BTheory
rm "$state/drop-log"
require_grep 'could not fetch the remote build log.*building locally' "$tmpdir/check-only-trace-local.log"
require_grep 'theorem=b_thm' "$project/.holbuild/logs/current/rxcheck/BTheory/proof-trace.log"
require_no_file "$project/.holbuild/obj/src/BTheory.dat"

# A cache entry gives the client no verdict: with BTheory's entry in the
# remote cache but no outputs here, the check still goes to a worker, which
# checks the entry against the parents it restores, and the client fetches
# nothing of it.
input_b=$(action_field "$state/$batch.batch" rxcheck:BTheory 2)
write_theories check-only
run check-only-publish 0 build --remote-exec "$coordinator" --remote-only BTheory
[[ -e "$remote_root/ac/$key_b" ]] || { echo "the plain build published no BTheory" >&2; exit 1; }
rm -f "$project/.holbuild/obj/src"/BTheory.*
find "$project/.holbuild" -name 'BScript.sml.key' -delete
rm -rf "${HOLBUILD_CACHE:?}/actions/$input_b"
run check-only-cached 0 --json build --remote-exec "$coordinator" --remote-only --check-only BTheory
require_grep "holbuild: remote rxcheck:BTheory: cached" "$tmpdir/check-only-cached.log"
require_grep '"event":"node_finished".*"target":"BTheory".*"outcome":"restored from cache"' "$tmpdir/check-only-cached.log"
require_grep '"event":"build_finished".*"built":0,"from_cache":1,' "$tmpdir/check-only-cached.log"
[[ ! -e "$HOLBUILD_CACHE/actions/$input_b" ]] || { echo "the check fetched BTheory's entry" >&2; exit 1; }
[[ ! -e "$project/.holbuild/obj/src/BTheory.dat" ]] || { echo "the client installed BTheory" >&2; exit 1; }

# A check-only theory that early cutoff settles once its dependencies' batch
# ends passes without going to a second batch.
write_theories check-cutoff
run check-cutoff-plain 0 build --remote-exec "$coordinator" BTheory
sed -i 's/(\* check-cutoff \*)/(* check-cutoff, changed *)/' "$project/src/AScript.sml"
run check-cutoff 0 build --remote-exec "$coordinator" --check-only BTheory
require_grep "early cutoff reused 1 of 1 deferred theories" "$tmpdir/check-cutoff.log"
[[ $(grep -c 'holbuild: remote batch ' "$tmpdir/check-cutoff.log") == 1 ]] || {
  echo "the settled check-only theory went to another batch" >&2; cat "$tmpdir/check-cutoff.log" >&2; exit 1; }

for flag in --detach "--attach b1"; do
  # shellcheck disable=SC2086
  run "check-only-${flag%% *}" 1 build --remote-exec "$coordinator" --check-only $flag BTheory
  require_grep "remove --detach or --attach" "$tmpdir/check-only-${flag%% *}.log"
done

# A ready build that another batch's build of the same key and spec holds back
# is printed held once per hold, after its ready line: a repeated hold isn't
# printed again, and the holder's claim again is a new hold.
write_theories held
run held-detach 0 build --remote-exec "$coordinator" --detach BTheory
batch=$(sed -n 's/.*holbuild: remote batch \(b[0-9]*\).*/\1/p' "$tmpdir/held-detach.log")
held_key=$(action_field "$state/$batch.batch" rxcheck:BTheory 2)
[[ -n $held_key ]] || { cat "$state/$batch.batch" >&2; exit 1; }
held() { # STATE SINCE: BTheory's event, held since SINCE
  printf '{"type": "action", "input_key": "%s", "theory": "rxcheck:BTheory", "state": "%s", "tier": "standard", "attempts": 0, "last_failure": null, "log_sha256": null, "held_by": "holder", "held_since": "%s"}\n' \
    "$held_key" "$1" "$2"
}
{
  held ready 2026-01-01T00:00:00+00:00
  held ready 2026-01-01T00:00:00+00:00
  held ready 2026-01-01T01:00:00+00:00
  echo '{"type": "batch", "state": "cancelled", "failure": null}'
} > "$state/$batch.events"
run held 1 build --remote-exec "$coordinator" --remote-only --attach "$batch" BTheory
rm "$state/$batch.events"
grep '^holbuild: remote rxcheck:BTheory: ' "$tmpdir/held.log" > "$tmpdir/held.lines" || true
diff - "$tmpdir/held.lines" <<LINES || { cat "$tmpdir/held.log" >&2; exit 1; }
holbuild: remote rxcheck:BTheory: ready
holbuild: remote rxcheck:BTheory: held by batch holder since 2026-01-01T00:00:00+00:00
holbuild: remote rxcheck:BTheory: held by batch holder since 2026-01-01T01:00:00+00:00
LINES

: > "$state/failure-order.batch"
cat > "$state/failure-order.events" <<'EVENTS'
{"type":"action","input_key":"first","theory":"FirstTheory","state":"failed","last_failure":"memory"}
{"type":"action","input_key":"second","theory":"SecondTheory","state":"failed","last_failure":"memory"}
{"type":"action","input_key":"first","theory":"FirstTheory","state":"failed","last_failure":"memory","failure_detail":"updated"}
{"type":"batch","state":"failed"}
EVENTS
run failure-order 75 build --remote-exec "$coordinator" --remote-only --attach failure-order BTheory
grep '^holbuild: remote .*Theory: failed (memory), no worker log$' "$tmpdir/failure-order.log" |
  diff -u - <(printf '%s\n' 'holbuild: remote SecondTheory: failed (memory), no worker log' \
                           'holbuild: remote FirstTheory: failed (memory), no worker log')

# A batch is submitted and followed through libcurl, with the curl config's
# headers, when libcurl is loaded, and through the curl command when it
# isn't or the config holds more than headers, or a header file (libcurl
# names no user agent, the curl command curl/...).  Both retry a submission
# answered 502, ride out a coordinator restart (503s, then a dropped stream),
# and reattach a cut stream, saying the same.
project=$tmpdir/transport
write_simple_project "$project" rxt
# curl reads any run of spaces, = and : between an option and its value.
printf 'header == "Authorization: Bearer stub-token"\n' > "$tmpdir/transport.curl"
printf 'header = "Authorization: Bearer stub-token"\nconnect-timeout = 10\n' > "$tmpdir/transport-more.curl"
printf 'Authorization: Bearer stub-token\n' > "$tmpdir/transport.headers"
printf 'header = "@%s"\n' "$tmpdir/transport.headers" > "$tmpdir/transport-file.curl"
submit_request='POST /v1/batches([?][^ ]*)? '
# through AGENT LOG: the last run's submissions and event streams all went
# through AGENT (libcurl or curl) with the stub's token.
through() {
  local agent=$1 log=$2 batch
  batch=$(batch_ids "$log")
  grep -E "^($submit_request|GET /v1/batches/$batch/events )" "$state/agents.log" > "$tmpdir/$log.agents"
  require_grep '^POST /v1/batches' "$tmpdir/$log.agents"
  require_grep "^GET /v1/batches/$batch/events " "$tmpdir/$log.agents"
  if [[ $agent == libcurl ]]; then
    require_no_grep " curl/" "$tmpdir/$log.agents"
  else
    [[ $(grep -vc " curl/" "$tmpdir/$log.agents") -eq 0 ]] || { cat "$tmpdir/$log.agents" >&2; exit 1; }
  fi
  [[ $(grep -Ec "^($submit_request|GET /v1/batches/$batch/events )" "$state/requests.log") -eq \
     $(grep -Ec "^($submit_request|GET /v1/batches/$batch/events )Bearer stub-token$" "$state/requests.log") ]] ||
    { cat "$state/requests.log" >&2; exit 1; }
}

# Seed with the extra-config case, which follows its batch once even when
# the suite is forced to use curl. Hide the entries until a POST succeeds.
: > "$state/agents.log"
: > "$state/requests.log"
write_theories transport
HOLBUILD_REMOTE_EXEC_CURL_CONFIG=$tmpdir/transport-more.curl \
  run more-config 0 build --remote-exec "$coordinator" --remote-only BTheory
through curl more-config
batch=$(batch_ids more-config)
transport_misses=()
for theory in ATheory BTheory; do
  ac=$(action_field "$state/$batch.batch" "rxt:$theory" 3)
  require_file "$remote_root/ac/$ac"
  transport_misses+=("$tmpdir/cache-control/ac-get-status-$ac")
done
printf 'rm %q %q\n' "${transport_misses[@]}" > "$state/on-submit"
touch "$state/skip"

run_cached_transport() (
  local name=$1 miss
  copy_project_sources "$project" "$tmpdir/$name"
  project=$tmpdir/$name
  use_case_cache "$tmpdir/$name-cache"
  : > "$state/agents.log"
  : > "$state/requests.log"
  for miss in "${transport_misses[@]}"; do echo 404 > "$miss"; done
  run "$name" 0 build --remote-exec "$coordinator" --remote-only BTheory
  require_grep "remote execution: remote workers finished 2 of 2 theories" "$tmpdir/$name.log"
  require_grep "ATheory restored from cache" "$tmpdir/$name.log"
  require_grep "BTheory restored from cache" "$tmpdir/$name.log"
)

# A run of the whole case forced to the curl command checks only that.
forced=${HOLBUILD_TEST_LIBCURL:-}
agents=(libcurl curl)
[[ -z $forced ]] || agents=(curl)
for agent in "${agents[@]}"; do
  [[ $agent == libcurl ]] || export HOLBUILD_TEST_LIBCURL=${forced:-libholbuild-test-no-such-curl.so}
  rm -f "$state/submitted-ids"
  echo 2 > "$state/unavailable"
  echo 2 > "$state/restarting"
  touch "$state/drop"
  HOLBUILD_REMOTE_EXEC_CURL_CONFIG=$tmpdir/transport.curl \
    run_cached_transport "restart-$agent"
  through "$agent" "restart-$agent"
  require_grep_count 2 "coordinator refused the batch (HTTP 502): .*restarting.*; retrying" "$tmpdir/restart-$agent.log"
  [[ $(wc -l < "$state/submitted-ids") -eq 3 && $(sort -u "$state/submitted-ids" | wc -l) -eq 1 ]] ||
    { cat "$state/submitted-ids" >&2; exit 1; }
  require_grep_count 2 "answered HTTP 503 to the event stream for batch b[0-9]*: .*restarting.*; reattaching" "$tmpdir/restart-$agent.log"
  require_grep "lost the event stream for batch b[0-9]*; reattaching" "$tmpdir/restart-$agent.log"
  rm "$state/unavailable" "$state/restarting"
  touch "$state/cut"
  HOLBUILD_REMOTE_EXEC_CURL_CONFIG=$tmpdir/transport.curl \
    run_cached_transport "cut-$agent"
  through "$agent" "cut-$agent"
  require_grep 'lost the event stream for batch b[0-9]*: {"type": "action", "input_key"curl: (18) .*; reattaching' "$tmpdir/cut-$agent.log"
  # A token replaced while a submission backs off, or before a reattach, is
  # the one the next request sends, as the curl command reads its config.
  for refusal in unavailable restarting; do
    cp "$tmpdir/transport.curl" "$tmpdir/rotate.curl"
    echo 1 > "$state/$refusal"
    echo "$tmpdir/rotate.curl" > "$state/rotate"
    HOLBUILD_REMOTE_EXEC_CURL_CONFIG=$tmpdir/rotate.curl \
      run_cached_transport "rotate-$refusal-$agent"
    batch=$(batch_ids "rotate-$refusal-$agent")
    grep -E "^($submit_request|GET /v1/batches/$batch/events )" "$state/requests.log" > "$tmpdir/rotate.requests"
    [[ ! -e $state/rotate && $(head -1 "$tmpdir/rotate.requests") == *" Bearer stub-token" &&
       $(tail -1 "$tmpdir/rotate.requests") == *" Bearer rotated-token" ]] ||
      { cat "$tmpdir/rotate.requests" >&2; exit 1; }
    [[ $refusal != unavailable ||
       $(grep -E "^$submit_request" "$tmpdir/rotate.requests" | sed -n 2p) == *" Bearer rotated-token" ]] ||
      { cat "$tmpdir/rotate.requests" >&2; exit 1; }
    rm "$state/$refusal"
  done
done
[[ -n $forced ]] || unset HOLBUILD_TEST_LIBCURL
HOLBUILD_REMOTE_EXEC_CURL_CONFIG=$tmpdir/transport-file.curl \
  run_cached_transport header-file
through curl header-file
rm "$state/skip" "$state/on-submit"
require_grep_count 2 '^rxt:' "$state/ran"

# The checkout root can be a symlink to the original project.
: > "$state/submitted-checkouts"
write_theories checkout-own
run checkout-own 0 build --remote-exec "$coordinator" --remote-only BTheory
copy=$tmpdir/project-copy
mkdir -p "$copy/src"
cp "$project/holproject.toml" "$copy/"
ln -s "$project" "$tmpdir/project-link"
for name in checkout-followed checkout-copy; do
  project=$copy write_theories "$name"
  if [[ $name == checkout-followed ]]; then
    HOLBUILD_CHECKOUT_ROOT=$tmpdir/project-link project=$copy \
      run "$name" 0 build --remote-exec "$coordinator" --remote-only BTheory
  else
    project=$copy run "$name" 0 build --remote-exec "$coordinator" --remote-only BTheory
  fi
done
mapfile -t checkouts < "$state/submitted-checkouts"
[[ ${#checkouts[@]} == 3 && ${checkouts[0]} != - && ${checkouts[1]} == "${checkouts[0]}" &&
   ${checkouts[2]} != - && ${checkouts[2]} != "${checkouts[0]}" ]] || {
  echo "checkouts named (own, followed, copy's): ${checkouts[*]}" >&2; exit 1; }

for metadata_format in current legacy; do
  source_project="$tmpdir/owner-$metadata_format"
  other_project="$tmpdir/other-$metadata_format"
  write_simple_project "$source_project" "owner-$metadata_format"
  write_simple_project "$other_project" "other-$metadata_format"
  write_action_theorem "$source_project" A bool owned_thm 'ACCEPT_TAC TRUTH'
  write_action_theorem "$source_project" B A child_thm 'ACCEPT_TAC owned_thm'
  write_action_theorem "$other_project" A bool other_thm 'ACCEPT_TAC TRUTH'

  project="$tmpdir/caller-$metadata_format"
  source_args=(--source-dir "$source_project")
  if [[ $metadata_format == legacy ]]; then
    project="$source_project"
    source_args=()
  fi
  mkdir -p "$project"
  run "owner-$metadata_format" 0 "${source_args[@]}" build --remote-exec "$coordinator" --remote-only ATheory
  if [[ $metadata_format == legacy ]]; then
    metadata="$project/.holbuild/dep/owner-legacy/src/AScript.sml.key"
    sed '/^theory_dat=/d' "$metadata" > "$tmpdir/legacy-metadata"
    mv "$tmpdir/legacy-metadata" "$metadata"
  fi
  HOLBUILD_SOURCE_DIR=$other_project run "overwrite-$metadata_format" 0 build --remote-exec "$coordinator" --remote-only ATheory
  require_grep 'other_thm' "$project/.holbuild/obj/src/ATheory.sml"

  run "restore-owner-$metadata_format" 0 "${source_args[@]}" build --remote-exec "$coordinator" --remote-only BTheory
  require_grep "remote owner-$metadata_format:BTheory: done" "$tmpdir/restore-owner-$metadata_format.log"
  require_grep 'BTheory restored from cache' "$tmpdir/restore-owner-$metadata_format.log"
  require_grep 'owned_thm' "$project/.holbuild/obj/src/ATheory.sml"
done

project=$tmpdir/probes
write_simple_project "$project" rxprobes
run probe-help 0 build --help
require_grep ' --probe ' "$tmpdir/probe-help.log"
require_grep ' --no-probe' "$tmpdir/probe-help.log"
write_action_theorem "$project" A bool a_thm 'simp[] (* local probe *)'
run probe-conflict 1 build --probe --no-probe ATheory
require_grep 'holbuild: --probe and --no-probe exclude each other' "$tmpdir/probe-conflict.log"
run probe-local 0 build --probe ATheory
require_grep 'ATheory built' "$tmpdir/probe-local.log"
: > "$project/--no-probe"
run probe-local-operands 0 build --probe --scratch-input --no-probe --tool-cache --probe ATheory

# The coordinator ignores probe while accepting and completing each build.
for mark in automatic skip-checkpoints probe no-probe; do
  flags=()
  case "$mark" in
    automatic) expected=true ;;
    probe) flags=(--skip-checkpoints --probe); expected=true ;;
    *) flags=(--"$mark"); expected=false ;;
  esac
  write_action_theorem "$project" A bool a_thm "simp[] (* $mark *)"
  requests_before=$(wc -l < "$state/requests.log")
  run "probe-$mark" 0 build --remote-exec "$coordinator" --remote-only "${flags[@]}" ATheory
  require_submit_probes "$state/requests.log" "$requests_before" "$expected"
  require_grep 'remote workers finished 1 of 1 theories' "$tmpdir/probe-$mark.log"
done

# --wait-for-heaps exits 0 only once each target theory's shared heap, which
# its fleet result names, is restorable from the remote cache. A cached
# target goes to the fleet too, so that its result names the heap.
project=$tmpdir/heaps
write_simple_project "$project" rxh
write_heap_theories() {
  write_action_theorem "$project" A bool a_thm 'simp[]'
  write_action_theorem "$project" B A b_thm "$1"
}
b_result() {
  local batch
  batch=$(ls -t "$state"/b*.batch | head -n 1)
  printf '%s\n' "$state/result-$(awk '$1 == "action" && $5 == "rxh:BTheory" { print $2 }' "$batch")"
}
write_heap_theories 'ACCEPT_TAC a_thm (* unshared *)'
run heaps-local 1 build --remote-exec "$coordinator" --wait-for-heaps BTheory
require_grep 'holbuild: --wait-for-heaps needs --remote-only' "$tmpdir/heaps-local.log"
for flag in --detach "--attach b1"; do
  # shellcheck disable=SC2086
  run "heaps-${flag%% *}" 1 build --remote-exec "$coordinator" --remote-only --wait-for-heaps $flag BTheory
  require_grep "wait-for-heaps confirms the heaps of the batch it submits: remove --detach or --attach" \
    "$tmpdir/heaps-${flag%% *}.log"
done
run heaps-unshared 1 build --remote-exec "$coordinator" --remote-only --wait-for-heaps BTheory
require_grep 'holbuild: BTheory: dependency heap not in the remote cache: no fleet run reported its key' \
  "$tmpdir/heaps-unshared.log"
touch "$state/share-heaps"
run heaps-unpublished 1 build --remote-exec "$coordinator" --remote-only --wait-for-heaps BTheory
require_grep '^status=cached$' "$(b_result)"
require_grep 'holbuild: BTheory: dependency heap not in the remote cache: no heap entry (miss)' \
  "$tmpdir/heaps-unpublished.log"
write_heap_theories 'ACCEPT_TAC a_thm (* shared *)'
run heaps-built 0 build --remote-exec "$coordinator" --remote-only --wait-for-heaps BTheory
require_grep '^status=built$' "$(b_result)"
heap_key=$(sed -n 's/^heap-key=//p' "$(b_result)")
heap_entry=$remote_root/ac/$(exec_action_cache_key "$heap_key")
require_grep '^holbuild-shared-heap-v1$' "$heap_entry"
run heaps-cached 0 build --remote-exec "$coordinator" --remote-only \
  --wait-for-heaps BTheory
require_grep '^status=cached$' "$(b_result)"
require_grep "^heap-key=$heap_key$" "$(b_result)"
heap_blob=$(sed -n 's/^blob=\([0-9a-f]*\) heap$/\1/p' "$heap_entry")
mv "$remote_root/cas/$heap_blob" "$tmpdir/heap-blob"
run heaps-lost 1 build --remote-exec "$coordinator" --remote-only --wait-for-heaps BTheory
require_grep "holbuild: BTheory: dependency heap not in the remote cache: blob $heap_blob is missing" \
  "$tmpdir/heaps-lost.log"
mv "$tmpdir/heap-blob" "$remote_root/cas/$heap_blob"
# A failed theory's worker restored its dependencies from the shared heap.
write_heap_theories 'NO_TAC (* broken *)'
run heaps-failed 1 build --remote-exec "$coordinator" --remote-only BTheory
require_grep '^deps-heap=remote$' "$(b_result)"
require_grep 'holbuild: remote rxh:BTheory: dependency heap remote' "$tmpdir/heaps-failed.log"
rm "$state/share-heaps"
