#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"

# A worker's failed theory is a disk failure, which the fleet retries, when
# the worker's disk is below the free-space floor afterwards, though a small
# write would still fit; a proof failure otherwise.  The floor is set just
# above and just below what statvfs reports, which checks the fields read.

tmpdir=$(make_temp_dir)
server_pid=""
cleanup() {
  cleanup_pids TERM "$server_pid"
  cleanup_temp_dir "$tmpdir"
}
trap cleanup EXIT

start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" df
cat > "$project/src/AScript.sml" <<'SML'
Theory A
Ancestors bool

val _ = raise Fail "expected failure";
SML
exec_action_client action-spec --upload ATheory > "$tmpdir/batch.txt"
spec=$(action_field "$tmpdir/batch.txt" df:ATheory 4)
[[ -n "$spec" ]] || { cat "$tmpdir/batch.txt" >&2; exit 1; }

cache=$tmpdir/worker
link_hol_toolchain_cache "$cache"

worker() {
  HOLBUILD_TEST_DISK_FLOOR=$2 exec_action_worker "$1" "$cache" "$spec" || true
  grep -qx "failure=$3" "$tmpdir/$1.result" || {
    echo "worker $1 with floor $2: wanted failure=$3" >&2
    cat "$tmpdir/$1.result" "$tmpdir/$1.log" >&2
    exit 1
  }
}

# Free bytes and inodes for unprivileged users; GNU stat's %d is f_ffree,
# which is f_favail on Linux filesystems.
read -r blocks block_size inodes < <(stat -f -c '%a %S %d' "$cache")
bytes=$((blocks * block_size))
margin=$((2 * 1024 * 1024 * 1024))

worker bytes-above "$((bytes + margin)) 0" disk
if (( bytes > 2 * margin )); then
  worker bytes-below "$((bytes - margin)) 0" proof
fi
if (( inodes > 0 )); then
  worker inodes-above "0 $((inodes + 100000))" disk
  if (( inodes > 200000 )); then
    worker inodes-below "0 $((inodes - 100000))" proof
  fi
fi
