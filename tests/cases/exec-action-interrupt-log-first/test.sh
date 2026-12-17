#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"

# An interrupted exec-action writes its result, with its log, before it
# publishes its checkpoints: a publish that outlasts the worker's few seconds
# loses only them, not the log.

tmpdir=$(make_temp_dir)
server_pid=""
action_pid=""
cleanup() {
  [[ -z "$action_pid" ]] || { kill -KILL "$action_pid" 2>/dev/null || true; wait "$action_pid" 2>/dev/null || true; }
  if [[ -n "$server_pid" ]]; then
    touch "$tmpdir/control/cas-put-release"
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

start_remote_cache_server "$tmpdir/remote" "$tmpdir/server" "$tmpdir/control"
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" il
# Top-level code has no tactic timeout: A runs until it is stopped, after
# saving its theorems' checkpoints.
cat > "$project/src/AScript.sml" <<'SML'
Theory A
Ancestors bool

Theorem a1:
  T
Proof
  ACCEPT_TAC TRUTH
QED

Theorem a2:
  T
Proof
  ACCEPT_TAC TRUTH
QED

val _ = (print "holbuild-test: running on\n"; TextIO.flushOut TextIO.stdOut;
         OS.Process.sleep (Time.fromSeconds 600));
SML
write_action_theorem "$project" SeedPlain bool seed_plain 'ACCEPT_TAC TRUTH'
write_action_theorem "$project" SeedFlag bool seed_flag 'ACCEPT_TAC TRUTH'
exec_action_client action-spec --upload ATheory SeedPlainTheory SeedFlagTheory > "$tmpdir/batch.txt"
spec=$(action_field "$tmpdir/batch.txt" il:ATheory 4)
[[ -n "$spec" ]] || { cat "$tmpdir/batch.txt" >&2; exit 1; }

# Once without --answer-before-upload and once with it: the flag changes
# only a failed check's order, so an interrupted one answers first either way
# and says no upload is pending.
interrupted() {
  local name=$1 seed_theory=$2 seed
  shift 2
  worker=$tmpdir/worker-$name
  result=$tmpdir/result-$name
  link_hol_toolchain_cache "$worker"
  # Seed at this root so the stopped action can share checkpoints on that heap.
  seed=$(action_field "$tmpdir/batch.txt" "il:$seed_theory" 4)
  run_exec_action_worker "seed-$name" "$worker" "$seed" "$PWD" --share-heaps
  expect_exec_action "seed-$name" 0 "status=built"
  # The binary itself, not the suite's wrapper: the signal must reach it.
  HOLBUILD_CACHE=$worker "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --remote-cache "$remote_url" exec-action "$spec" \
    --share-heaps --cache-limit-gb 1000 --result "$result" "$@" > "$tmpdir/action-$name.log" 2>&1 &
  action_pid=$!
  for _ in $(seq 1 1200); do
    grep -rqs --include='*.log' 'holbuild-test: running on' "$worker" && break
    kill -0 "$action_pid" 2>/dev/null || break
    sleep 0.1
  done
  grep -rqs --include='*.log' 'holbuild-test: running on' "$worker" || {
    echo "A did not reach its top-level code ($name)" >&2
    find "$worker" -name "*.log" -newer "$tmpdir/batch.txt" >&2
    cat "$tmpdir/action-$name.log" >&2
    exit 1
  }
  require_grep 'shared-heap lookup .* result=hit$' "$tmpdir/action-$name.log"

  # The gate sees compressed bytes and holds checkpoint uploads while the
  # smaller action log can finish.
  rm -f "$tmpdir/control/cas-put-count"
  echo 16384 > "$tmpdir/control/min-bytes.tmp"
  mv "$tmpdir/control/min-bytes.tmp" "$tmpdir/control/cas-put-enable-min-bytes"
  kill -TERM "$action_pid"
  for _ in $(seq 1 300); do
    [[ -s "$result" ]] && break
    kill -0 "$action_pid" 2>/dev/null || break
    sleep 0.1
  done
  [[ -s "$result" ]] || {
    echo "interrupted exec-action wrote no result while its checkpoint upload stalled ($name)" >&2
    cat "$tmpdir/action-$name.log" >&2
    exit 1
  }
  grep -qx 'status=failed' "$result"
  grep -qx 'failure=unavailable' "$result"
  if grep -q '^publication=' "$result"; then echo "the interrupted action said an upload is pending ($name)" >&2; exit 1; fi
  log=$(result_log_hash "$result")
  [[ -n "$log" ]] || { echo "the interrupted action's result has no log ($name)" >&2; cat "$result" >&2; exit 1; }
  [[ -f "$tmpdir/remote/cas/$log" ]] || { echo "the result's log $log was not uploaded ($name)" >&2; exit 1; }
  kill -0 "$action_pid" 2>/dev/null || { echo "exec-action did not wait on its checkpoint upload ($name)" >&2; exit 1; }
  for _ in $(seq 1 300); do
    [[ -s "$tmpdir/control/cas-put-count" ]] && break
    sleep 0.1
  done
  [[ -s "$tmpdir/control/cas-put-count" ]] || { echo "no checkpoint upload reached the server ($name)" >&2; exit 1; }
  kill -KILL "$action_pid" 2>/dev/null || true
  wait "$action_pid" 2>/dev/null || true
  action_pid=""
  rm -f "$tmpdir/control/cas-put-enable-min-bytes"
}

interrupted plain SeedPlainTheory
interrupted flag SeedFlagTheory --answer-before-upload
