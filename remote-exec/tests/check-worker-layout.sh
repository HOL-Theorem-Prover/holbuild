#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
binary=$1
coordinator=$2
cache=$(mktemp -d)
supervisor=
cleanup() {
  if [[ -n "$supervisor" ]]; then
    kill -TERM "$supervisor" 2>/dev/null || true
    wait "$supervisor" || true
  fi
  rm -rf "$cache"
}
trap cleanup EXIT

mkdir -p "$cache"/{checkpoint-store,hol-toolchains,cooperate}
export HOLBUILD_CACHE="$cache"
export REMOTE_EXEC_WORKER_TOKEN=worker
# Give the isolated test runner its prebuilt toolchain where available.
if [[ -n ${CHECK_LAYOUT_TOOLCHAINS:-} ]]; then
  rmdir "$cache/hol-toolchains"
  ln -s "$CHECK_LAYOUT_TOOLCHAINS" "$cache/hol-toolchains"
fi
"${CHECK_LAYOUT_ENTRYPOINT:-$root/remote-exec/entrypoint.sh}" check-workers 2 checkpoint-store hol-toolchains cooperate \
  --coordinator "$coordinator" --remote-cache http://127.0.0.1:1 --host-workers 16 \
  --cache-limit-gb 1000 --cache-min-free-gb 0 --claim-wait-seconds 1 --drain-seconds 3 \
  > "$cache/worker.log" 2>&1 &
supervisor=$!

queue() {
  curl -fsS -H 'Authorization: Bearer client' "$coordinator/v1/queue"
}

workers() {
  queue | python3 -c '
import json, sys
workers = [w for h in json.load(sys.stdin)["hosts"] for w in h.get("check_workers", [])]
assert len(workers) == 2
assert all(w["kind"] == "check" and w["draining"] == (sys.argv[1] == "draining") for w in workers)
' "$1"
}

# The ordinary host report is normally delivered by the tasks alongside this one.
host=$(cat /proc/sys/kernel/random/boot_id)
curl -fsS -H 'Authorization: Bearer worker' -H 'Content-Type: application/json' \
  -d "{\"worker\":\"layout-ordinary\",\"tier\":\"standard\",\"host\":{\"id\":\"$host\",\"memory_short\":false,\"mem_available\":12884901888}}" \
  "$coordinator/v1/work/report" >/dev/null

for _ in {1..50}; do
  if workers active 2>/dev/null; then break; fi
  sleep 0.1
done
workers active || { cat "$cache/worker.log" >&2; exit 1; }
for i in 0 1; do
  test "$(readlink "$cache/check-$i/checkpoint-store")" = "$cache/checkpoint-store"
  test "$(readlink "$cache/check-$i/hol-toolchains")" = "$cache/hol-toolchains"
  test ! -e "$cache/check-$i/cooperate"
  test ! -L "$cache/check-$i/action.lock"
done
test "$(cat "$cache/cooperate-check/budget")" = \
  "$(awk '/^MemTotal:/ { printf "%.0f\n", $2 * 1024 - 3221225472; exit }' /proc/meminfo)"

kill -TERM "$supervisor"
wait "$supervisor"
supervisor=
workers draining || { cat "$cache/worker.log" >&2; exit 1; }

HOLBUILD_TEST_CHECK_CACHE_ROOT="$cache" HOLBUILD_BIN="$binary" HOLBUILD_TEST_JOBS=1 \
  "$root/tests/run.sh" exec-action-last-host-record
