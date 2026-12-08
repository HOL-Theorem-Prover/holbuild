#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
shared_dirs=(hol-toolchains checkpoint-store theory-modules actions blobs locks action-locks)
if [[ ${1:-} == --action ]]; then
  shift
  slot=${HOLBUILD_LAYOUT_SLOT:-ordinary}
  variables=(HOLBUILD_CACHE="$HOLBUILD_LAYOUT_CACHE" HOLBUILD_CHECKPOINT_EVERY_CONTEXT=1)
  if [[ -n ${HOLBUILD_TEST_PREFIX_SELECTED_PAUSE:-} ]]; then
    variables+=(HOLBUILD_TEST_PREFIX_SELECTED_PAUSE="$HOLBUILD_TEST_PREFIX_SELECTED_PAUSE")
  fi
  if [[ -n ${HOLBUILD_LAYOUT_IMAGE:-} ]]; then
    exec docker exec --user "$(id -u):$(id -g)" -w "$PWD" "$HOLBUILD_LAYOUT_NAME-$slot" \
      env "${variables[@]}" "$HOLBUILD_LAYOUT_BIN" "$@"
  fi
  binds=(--ro-bind / / --dev-bind /dev /dev --bind "$HOLBUILD_LAYOUT_DIR" "$HOLBUILD_LAYOUT_DIR")
  if [[ -n ${CHECK_LAYOUT_TOOLCHAINS:-} ]]; then
    binds+=(--bind "$CHECK_LAYOUT_TOOLCHAINS" "$CHECK_LAYOUT_TOOLCHAINS")
  fi
  exec bwrap "${binds[@]}" --bind "$HOLBUILD_LAYOUT_DIR/$slot" "$HOLBUILD_LAYOUT_CACHE" \
    env "${variables[@]}" "$HOLBUILD_LAYOUT_BIN" "$@"
fi

mode=$1
export HOLBUILD_LAYOUT_BIN=$2
export HOLBUILD_LAYOUT_DIR
HOLBUILD_LAYOUT_DIR=$(mktemp -d)
export HOLBUILD_LAYOUT_SHARED="$HOLBUILD_LAYOUT_DIR/shared"
export HOLBUILD_LAYOUT_NAME="check-layout-${HOLBUILD_LAYOUT_DIR##*.}"
slots=(ordinary check-0 check-1)
containers=()
cleanup() {
  if (( ${#containers[@]} )); then
    docker rm -f "${containers[@]}" >/dev/null 2>&1 || true
  fi
  rm -rf "$HOLBUILD_LAYOUT_DIR"
}
trap cleanup EXIT

mkdir -p "$HOLBUILD_LAYOUT_SHARED"
for dir in "${shared_dirs[@]}" cooperate cooperate-check; do
  mkdir "$HOLBUILD_LAYOUT_SHARED/$dir"
done
if [[ "$mode" == local ]]; then
  export HOLBUILD_LAYOUT_CACHE="$HOLBUILD_LAYOUT_DIR/cache"
  mkdir "$HOLBUILD_LAYOUT_CACHE"
  if [[ -n ${CHECK_LAYOUT_TOOLCHAINS:-} ]]; then
    rmdir "$HOLBUILD_LAYOUT_SHARED/hol-toolchains"
    ln -s "$CHECK_LAYOUT_TOOLCHAINS" "$HOLBUILD_LAYOUT_SHARED/hol-toolchains"
  fi
  for slot in "${slots[@]}"; do
    mkdir "$HOLBUILD_LAYOUT_DIR/$slot"
    for dir in "${shared_dirs[@]}"; do
      ln -s "$HOLBUILD_LAYOUT_SHARED/$dir" "$HOLBUILD_LAYOUT_DIR/$slot/$dir"
    done
  done
else
  export HOLBUILD_LAYOUT_IMAGE=$mode
  export HOLBUILD_LAYOUT_CACHE=/var/cache/holbuild
  coordinator=$3
  mounts=(-v releases:/opt/holbuild-releases -v "$HOLBUILD_LAYOUT_DIR:$HOLBUILD_LAYOUT_DIR")
  for dir in "${shared_dirs[@]}"; do
    mounts+=(-v "$HOLBUILD_LAYOUT_SHARED/$dir:$HOLBUILD_LAYOUT_CACHE/$dir")
  done
  for slot in "${slots[@]}"; do
    name="$HOLBUILD_LAYOUT_NAME-$slot"
    cooperate=cooperate
    flags=()
    if [[ "$slot" != ordinary ]]; then
      cooperate=cooperate-check
      vcpus=$(docker run --rm "$HOLBUILD_LAYOUT_IMAGE" python3 -c 'import os; print(os.cpu_count())')
      flags=(--checks-only --host-workers-by-vcpu "$vcpus:16" --cooperate-margin-gib 3)
    fi
    docker run -d --name "$name" --network host --pid host -e REMOTE_EXEC_WORKER_TOKEN=worker \
      "${mounts[@]}" -v "$HOLBUILD_LAYOUT_SHARED/$cooperate:$HOLBUILD_LAYOUT_CACHE/$cooperate" \
      "$HOLBUILD_LAYOUT_IMAGE" worker --name "$name" --coordinator "$coordinator" \
      --remote-cache http://127.0.0.1:1 --cooperate-dir "$HOLBUILD_LAYOUT_CACHE/$cooperate" \
      --cache-limit-gb 1000 --cache-min-free-gb 0 --claim-wait-seconds 1 --drain-seconds 3 "${flags[@]}" >/dev/null
    containers+=("$name")
    docker exec "$name" chmod a+rwx "$HOLBUILD_LAYOUT_CACHE"
  done

  workers() {
    curl -fsS -H 'Authorization: Bearer client' "$coordinator/v1/queue" |
      python3 -c '
import json, sys
host, prefix, state = sys.argv[1:]
(host,) = [h for h in json.load(sys.stdin)["hosts"] if h["id"] == host]
check_workers = {w["worker"]: w for w in host.get("check_workers", [])}
assert host["workers"] == 1
for i in range(2):
    worker = check_workers[f"{prefix}-check-{i}"]
    assert worker["kind"] == "check" and worker["draining"] == (state == "draining")
' "$(cat /proc/sys/kernel/random/boot_id)" "$HOLBUILD_LAYOUT_NAME" "$1"
  }
  for _ in {1..100}; do
    if workers active 2>/dev/null; then break; fi
    sleep 0.1
  done
  workers active

  test "$(docker exec "$HOLBUILD_LAYOUT_NAME-check-0" cat "$HOLBUILD_LAYOUT_CACHE/cooperate-check/budget")" = \
    "$(awk '/^MemTotal:/ { printf "%.0f\n", $2 * 1024 - 3221225472; exit }' /proc/meminfo)"

  printf 'MemTotal: 16777216 kB\nMemAvailable: 8388608 kB\n' > "$HOLBUILD_LAYOUT_DIR/meminfo"
  docker exec -i -e HOLBUILD_TEST_MEMINFO="$HOLBUILD_LAYOUT_DIR/meminfo" "$HOLBUILD_LAYOUT_NAME-check-0" \
    python3 - "$HOLBUILD_LAYOUT_DIR" <<'PY' &
import sys
import time
from pathlib import Path
from remote_exec.worker.telemetry import CheckMemory

directory = Path(sys.argv[1])
start = CheckMemory("/var/cache/holbuild/cooperate-check").reserve()
try:
    assert start.refusal is None
    (directory / "started").touch()
    deadline = time.monotonic() + 30
    while not (directory / "tested").exists():
        assert time.monotonic() < deadline
        time.sleep(0.02)
finally:
    start.close()
PY
  holder=$!
  source "$root/tests/lib/exec_action.sh"
  wait_for_exec_action_marker "$HOLBUILD_LAYOUT_DIR/started" "$holder"
  docker exec -i -e HOLBUILD_TEST_MEMINFO="$HOLBUILD_LAYOUT_DIR/meminfo" "$HOLBUILD_LAYOUT_NAME-check-1" python3 - <<'PY'
from remote_exec.worker.telemetry import CheckMemory

start = CheckMemory("/var/cache/holbuild/cooperate-check").reserve()
try:
    assert start.refusal == "starting_charges"
finally:
    start.close()
PY
  touch "$HOLBUILD_LAYOUT_DIR/tested"
  wait "$holder"
fi

export HOLBUILD_ROOT="$root"
export TMPDIR="$HOLBUILD_LAYOUT_DIR"
printf '#!/usr/bin/env bash\nexec %q --action "$@"\n' "$root/remote-exec/tests/check-worker-layout.sh" \
  > "$HOLBUILD_LAYOUT_DIR/holbuild"
chmod +x "$HOLBUILD_LAYOUT_DIR/holbuild"
(
  cd "$HOLBUILD_LAYOUT_DIR"
  bash "$root/tests/cases/exec-action-last-host-record/test.sh" "$HOLBUILD_LAYOUT_DIR/holbuild" ""
)
if [[ "$mode" != local ]]; then
  for slot in check-0 check-1; do
    docker kill --signal TERM "$HOLBUILD_LAYOUT_NAME-$slot" >/dev/null
  done
  for slot in check-0 check-1; do
    test "$(docker wait "$HOLBUILD_LAYOUT_NAME-$slot")" = 0
  done
  workers draining
fi
printf 'PASS canonical worker cache layout (%s)\n' "$mode"
