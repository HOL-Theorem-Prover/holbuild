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
  cleanup_pids TERM "${worker_pid:-}" "${server_pid:-}"
  cleanup_temp_dir "$tmpdir"
}
trap cleanup EXIT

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

# Evict the local entry after the server has stored the PUT and before the
# worker gets its reply. The worker must compare against the manifest it sent.
gate=$control/action-put-1-after
touch "$gate-enable"
(run_exec_action_in_worker_dir eviction "$spec"; exit "$worker_status") &
worker_pid=$!
wait_for_exec_action_marker "$gate-event" "$worker_pid" ||
  { cat "$tmpdir/eviction.log" "$tmpdir/eviction.result" >&2; exit 1; }

cache=$tmpdir/worker-eviction
entry=$cache/actions/$key
sed '1,/^manifest-text-v1$/d' "$remote_root/ac/$remote_key" | cmp "$entry/manifest" -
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
