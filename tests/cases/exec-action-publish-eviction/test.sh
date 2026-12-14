#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"

tmpdir=$(make_temp_dir)
cleanup() {
  cleanup_pids TERM "${worker_pid:-}" "${lock_pid:-}" "${commit_pid:-}" "${server_pid:-}"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

remote_root=$tmpdir/remote
control=$tmpdir/control
start_remote_cache_server "$remote_root" "$tmpdir/server" "$control"
project=$tmpdir/project
write_simple_project "$project" worker
write_action_theorem "$project" A bool a_thm 'simp[]'
exec_action_client action-spec --upload ATheory > "$tmpdir/batch"
key=$(action_field "$tmpdir/batch" worker:ATheory 2)
remote_key=$(action_field "$tmpdir/batch" worker:ATheory 3)
spec=$(action_field "$tmpdir/batch" worker:ATheory 4)
cache=$tmpdir/worker-eviction

# Evict the local entry after the server has stored the PUT and before the
# worker gets its reply. The worker must compare against the manifest it sent.
gate=$control/action-put-1-after
worker_bin=$HOLBUILD_BIN
if [[ $(uname -s) == Linux ]]; then
  # Seed the output blobs so the next worker waits at manifest commit.
  run_exec_action_in_worker_dir eviction "$spec"
  expect_exec_action eviction 0 "status=built"
  rm "$cache/actions/$key/manifest" "$remote_root/ac/$remote_key"
  prior_puts=$(grep -c '^PUT /ac/' "$tmpdir/server/requests.log")
  gate=$control/action-put-$((prior_puts + 1))-after
  lock=$cache/action-locks/${key:0:2}/$key.lock
  commit_lock=$cache/action-locks/commit.lock
  write_gate=$tmpdir/publication
  commit_gate=$tmpdir/manifest
  trace=$tmpdir/worker.trace
  hold_exec_action_lock "$lock" exclusive "$write_gate"
  touch "$commit_lock"
  real_holbuild=$HOLBUILD_BIN
  traced_holbuild() {
    strace -f -qq -e trace=fcntl -P "$lock" -P "$commit_lock" -o "$trace" "$real_holbuild" "$@"
  }
  worker_bin=traced_holbuild
fi
touch "$gate-enable"
(HOLBUILD_BIN=$worker_bin run_exec_action_in_worker_dir eviction "$spec"; exit "$worker_status") &
worker_pid=$!
if [[ -n ${lock_pid:-} ]]; then
  wait_for_exec_action_lock_conflict "$trace" "$worker_pid" F_WRLCK ||
    { cat "$tmpdir/eviction.log" "$trace" >&2; exit 1; }
  lock_holder=$lock_pid
  hold_exec_action_lock "$commit_lock" exclusive "$commit_gate"
  commit_pid=$lock_pid
  lock_pid=$lock_holder
  : > "$write_gate-release"
  wait "$lock_pid"
  lock_pid=""
  wait_for_exec_action_lock_conflict "$trace" "$worker_pid" F_RDLCK ||
    { cat "$tmpdir/eviction.log" "$trace" >&2; exit 1; }
  # Outputs are stored. Drop the signature blob before the manifest commits.
  published_sig=$(find "$cache/action/.holbuild/stage/$key" -name ATheory.sig -type f -print -quit)
  sig_hash=$(sha256sum "$published_sig" | cut -d' ' -f1)
  rm "$cache/blobs/$sig_hash"
  : > "$commit_gate-release"
  wait "$commit_pid"
  commit_pid=""
fi
wait_for_exec_action_marker "$gate-event" "$worker_pid" ||
  { cat "$tmpdir/eviction.log" "$tmpdir/eviction.result" >&2; exit 1; }

entry=$cache/actions/$key
sed '1,/^manifest-text-v1$/d' "$remote_root/ac/$remote_key" | cmp "$entry/manifest" -
if [[ -n ${sig_hash:-} ]]; then
  [[ $(sha256sum "$cache/blobs/$sig_hash" | cut -d' ' -f1) == "$sig_hash" ]]
fi
# Make the candidate unambiguously older than the sweep's timestamp tick.
touch -t 200001010000 "$entry/manifest"
truncate -s 2G "$entry/weight"
# A sibling has its own action-root lock and shares the host's cache stores.
sibling=$tmpdir/sibling
mkdir -p "$sibling"
for dir in actions blobs locks action-locks; do
  ln -s "$cache/$dir" "$sibling/$dir"
done
HOLBUILD_CACHE="$sibling" "$HOLBUILD_BIN" exec-action --sweep-only --cache-limit-gb 1 --cache-reserve-gb 0
[[ ! -e "$entry/manifest" ]]
touch "$gate-release"

worker_status=0
wait "$worker_pid" || worker_status=$?
worker_pid=""
expect_exec_action eviction 0 "status=built"
