#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/remote_exec.sh
source "$SCRIPT_DIR/../../lib/remote_exec.sh"

tmpdir=$(make_temp_dir)
cleanup() {
  cleanup_pids TERM "${coordinator_pid:-}"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

state=$tmpdir/coordinator
mkdir "$state" "$tmpdir/outside"
start_stub_coordinator "$state" /bin/false
cd "$tmpdir/outside"
export HOLBUILD_REMOTE_EXEC_CURL_CONFIG=$tmpdir/curl.conf
printf '%s\n' 'header = "Authorization: Bearer stub-token"' 'retry = 2' > "$HOLBUILD_REMOTE_EXEC_CURL_CONFIG"
# A file here would prevent the build entry point from setting up cooperation.
export HOLBUILD_COOPERATE_DIR=$tmpdir/not-a-directory
touch "$HOLBUILD_COOPERATE_DIR"

check_cancel() {
  local expected=$1 pattern=$2 output status=0
  shift 2
  output=$("$HOLBUILD_BIN" cancel-batch "$@" 2>&1) || status=$?
  if [[ $status != "$expected" || ! $output =~ $pattern ]]; then
    echo "expected exit $expected and $pattern, got exit $status: $output" >&2
    return 1
  fi
}

check_cancel 0 'cancelled remote batch active' --remote-exec "$coordinator" active
printf '%s\n' failed > "$state/ended"
check_cancel 0 'already ended \(failed\)' --remote-exec "$coordinator" ended
rm "$state/ended"
touch "$state/unknown-batch"
check_cancel 0 'unknown remote batch missing' --remote-exec "$coordinator" missing
rm "$state/unknown-batch"
touch "$state/down"
check_cancel 75 'could not cancel remote batch refused \(HTTP 503\)' --remote-exec "$coordinator" refused
check_cancel 75 'could not cancel remote batch wrong-route \(HTTP 404\)' --remote-exec "$coordinator/wrong" wrong-route
check_cancel 75 'requires --remote-exec URL' no-coordinator
check_cancel 75 'could not cancel remote batch unreachable' --remote-exec 'http://127.0.0.1:0' unreachable

diff -u - "$state/requests.log" <<'EOF'
POST /v1/batches/active/cancel Bearer stub-token
POST /v1/batches/ended/cancel Bearer stub-token
POST /v1/batches/missing/cancel Bearer stub-token
POST /v1/batches/refused/cancel Bearer stub-token
POST /wrong/v1/batches/wrong-route/cancel Bearer stub-token
EOF
