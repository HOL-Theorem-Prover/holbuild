#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
shared_dirs=(hol-toolchains checkpoint-store theory-modules actions blobs locks action-locks)
if [[ ${1:-} == --action ]]; then
  shift
  slot=${HOLBUILD_LAYOUT_SLOT:-ordinary}
  variables=(HOLBUILD_CACHE="${HOLBUILD_LAYOUT_SWEEP_CACHE:-$HOLBUILD_LAYOUT_CACHE}" HOLBUILD_CHECKPOINT_EVERY_CONTEXT=1)
  if [[ -n ${HOLBUILD_TEST_PREFIX_SELECTED_PAUSE:-} ]]; then
    variables+=(HOLBUILD_TEST_PREFIX_SELECTED_PAUSE="$HOLBUILD_TEST_PREFIX_SELECTED_PAUSE")
  fi
  if [[ -n ${HOLBUILD_LAYOUT_IMAGE:-} ]]; then
    exec docker exec -w "$PWD" "$HOLBUILD_LAYOUT_NAME-$slot" \
      env "${variables[@]}" "$HOLBUILD_LAYOUT_BIN" "$@"
  fi
  binds=(--ro-bind / / --dev-bind /dev /dev --tmpfs /tmp --bind "$HOLBUILD_LAYOUT_DIR" "$HOLBUILD_LAYOUT_DIR")
  if [[ -n ${CHECK_LAYOUT_TOOLCHAINS:-} && -z ${HOLBUILD_LAYOUT_SWEEP_CACHE:-} ]]; then
    binds+=(--bind "$CHECK_LAYOUT_TOOLCHAINS" "$CHECK_LAYOUT_TOOLCHAINS")
  fi
  exec bwrap "${binds[@]}" --bind "$HOLBUILD_LAYOUT_DIR/$slot" "$HOLBUILD_LAYOUT_CACHE" \
    env "${variables[@]}" "$HOLBUILD_LAYOUT_BIN" "$@"
fi

if [[ ${1:-} == --claim-handoffs ]]; then
  shift
  curl_client() {
    curl --fail-with-body -sS --max-time 5 -H 'Authorization: Bearer client' "$@"
  }
  submit() {
    local batch response
    # Cold toolchain bootstrap writes progress before the action-spec document.
    if ! batch=$(awk '
      /^holbuild-action-batch-v1$/ { print; headers++ }
      headers == 1 && $1 == "action" && $5 == "rec:TTheory" { print; actions++ }
      END { exit !(headers == 1 && actions == 1) }
    ' "$1"); then
      printf 'Expected one batch header and one rec:TTheory action in %s\n' "$1" >&2
      return 1
    fi
    if ! response=$(curl_client -H 'Content-Type: text/plain' --data-binary "$batch" \
      "$HOLBUILD_LAYOUT_COORDINATOR/v1/batches?probe=$2"); then
      printf '%s\n' "$response" >&2
      return 1
    fi
    jq -er .batch_id <<< "$response"
  }
  wait_for_json() {
    local route=$1 filter=$2 json=''
    shift 2
    for _ in {1..600}; do
      json=$(curl_client "$HOLBUILD_LAYOUT_COORDINATOR/$route") || return
      if jq -e "$@" "$filter" <<< "$json"; then return; fi
      sleep 0.1
    done
    printf '%s\n' "$json" >&2
    return 1
  }
  wait_for_proof_failure() {
    # jq expands the --arg variables.
    # shellcheck disable=SC2016
    wait_for_json "v1/batches/$1" '
      select(.state == "failed").actions[0] |
      select(.worker == $worker and .last_failure == "proof" and
             ($resumed == "false" or .timings.rstlocaln == 1))
    ' --arg worker "$2" --arg resumed "$3"
  }

  ordinary="$HOLBUILD_LAYOUT_NAME-ordinary"
  seed=$(submit "$1" true)
  wait_for_proof_failure "$seed" "$ordinary" false
  for _ in {1..600}; do
    if grep -Fqx 'holbuild-local-prefix-record-v1' "$4" 2>/dev/null; then break; fi
    sleep 0.1
  done
  grep -Fqx 'holbuild-local-prefix-record-v1' "$4"
  cp "$4" "$HOLBUILD_LAYOUT_DIR/seed-record"
  docker stop -t 25 "$ordinary" >/dev/null

  repeat=$(submit "$2" true)
  # jq expands $prefix.
  # shellcheck disable=SC2016
  active=$(wait_for_json "v1/batches/$repeat" '
    select(.state == "running").actions[0] | .worker | strings | select(startswith($prefix))
  ' -r --arg prefix "$HOLBUILD_LAYOUT_NAME-check-")
  for _ in {1..600}; do
    [[ -e "$HOLBUILD_LAYOUT_DIR/claim-gate/reached" ]] && break
    sleep 0.1
  done
  test -e "$HOLBUILD_LAYOUT_DIR/claim-gate/reached"
  docker top "$active" -eo pid,args > "$HOLBUILD_LAYOUT_DIR/claim-processes"
  cooperate="$HOLBUILD_LAYOUT_CACHE/cooperate-check"
  session=$(awk -v dir="$cooperate" '
    /(^| )exec-action( |$)/ && index($0, "--cooperate-dir " dir " ") { print $1; exit }
  ' "$HOLBUILD_LAYOUT_DIR/claim-processes")
  test -n "$session"
  docker exec -i "$active" python3 - "$cooperate" "$session" <<'PY'
import fcntl
import os
import sys
from pathlib import Path

directory = Path(sys.argv[1])
session = int(sys.argv[2])
for path in directory.glob("lease-*"):
    try:
        pid = int(path.name.split("-", 2)[1], 16)
        if os.getsid(pid) == session:
            with path.open("rb") as lease:
                fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except (FileNotFoundError, ProcessLookupError):
        continue
    except BlockingIOError:
        break
else:
    raise SystemExit(f"no locked lease in {directory} for exec-action session {session}")
PY

  docker kill --signal TERM "$active" >/dev/null
  # jq expands $worker.
  # shellcheck disable=SC2016
  wait_for_json v1/queue '
    .hosts[].check_workers[]? | select(.worker == $worker and .draining)
  ' --arg worker "$active"
  curl_client "$HOLBUILD_LAYOUT_COORDINATOR/v1/batches/$repeat" | jq -e '.state == "running"' >/dev/null
  touch "$HOLBUILD_LAYOUT_DIR/claim-gate/release"
  wait_for_proof_failure "$repeat" "$active" true
  test "$(docker wait "$active")" = 0
  test -s "$4"
  if cmp -s "$4" "$HOLBUILD_LAYOUT_DIR/seed-record"; then
    echo "the check worker did not leave its own saved prefix" >&2
    exit 1
  fi

  docker start "$ordinary" >/dev/null
  reverse=$(submit "$3" false)
  wait_for_proof_failure "$reverse" "$ordinary" true
  printf 'PASS real worker claims restored in both directions and reported drain while busy\n'
  exit 0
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
  local status=$?
  if [[ -n ${server_pid:-} ]]; then cleanup_pids TERM "$server_pid"; fi
  if (( ${#containers[@]} )); then
    if (( status != 0 )); then
      for name in "${containers[@]}"; do docker logs --tail 50 "$name" >&2 || true; done
    fi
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
  export HOLBUILD_LAYOUT_COORDINATOR=$3
  source "$root/tests/lib.sh"
  start_remote_cache_server "$HOLBUILD_LAYOUT_DIR/remote" "$HOLBUILD_LAYOUT_DIR/remote-server"
  export HOLBUILD_LAYOUT_REMOTE_URL=$remote_url
  mkdir "$HOLBUILD_LAYOUT_DIR/claim-gate"
  { awk '/^MemTotal:/ { print; exit }' /proc/meminfo; printf 'MemAvailable: 16777216 kB\n'; } \
    > "$HOLBUILD_LAYOUT_DIR/worker-meminfo"
  release_root=$(dirname "$(dirname "$(dirname "$HOLBUILD_LAYOUT_BIN")")")
  mounts=(-v releases:/opt/holbuild-releases -v "$HOLBUILD_LAYOUT_DIR:$HOLBUILD_LAYOUT_DIR")
  for dir in "${shared_dirs[@]}"; do
    mounts+=(-v "$HOLBUILD_LAYOUT_SHARED/$dir:$HOLBUILD_LAYOUT_CACHE/$dir")
  done
  uid_gid="$(id -u):$(id -g)"
  for slot in "${slots[@]}"; do
    name="$HOLBUILD_LAYOUT_NAME-$slot"
    mkdir "$HOLBUILD_LAYOUT_DIR/$slot"
    cooperate=cooperate
    flags=()
    if [[ "$slot" != ordinary ]]; then
      cooperate='cooperate-check'
      vcpus=$(docker run --rm "$HOLBUILD_LAYOUT_IMAGE" python3 -c 'import os; print(os.cpu_count())')
      flags=(--checks-only --host-workers-by-vcpu "$vcpus:16" --cooperate-margin-gib 3)
    fi
    # Fixture commands and live claims share ownership of the files they hand off.
    docker run -d --name "$name" --user "$uid_gid" --network host --pid host -e REMOTE_EXEC_WORKER_TOKEN=worker \
      -e HOLBUILD_TEST_MEMINFO="$HOLBUILD_LAYOUT_DIR/worker-meminfo" -e HOLBUILD_CHECKPOINT_EVERY_CONTEXT=1 \
      -v "$HOLBUILD_LAYOUT_DIR/$slot:$HOLBUILD_LAYOUT_CACHE" \
      "${mounts[@]}" -v "$HOLBUILD_LAYOUT_SHARED/$cooperate:$HOLBUILD_LAYOUT_CACHE/$cooperate" \
      "$HOLBUILD_LAYOUT_IMAGE" worker --name "$name" --coordinator "$HOLBUILD_LAYOUT_COORDINATOR" \
      --remote-cache "$remote_url" --cooperate-dir "$HOLBUILD_LAYOUT_CACHE/$cooperate" \
      --holbuild-releases-dir "$release_root" --share-heaps \
      --cache-limit-gb 1000 --cache-min-free-gb 0 --claim-wait-seconds 1 --drain-seconds 20 "${flags[@]}" >/dev/null
    containers+=("$name")
  done

  workers() {
    curl -fsS -H 'Authorization: Bearer client' "$HOLBUILD_LAYOUT_COORDINATOR/v1/queue" |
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
with CheckMemory("/var/cache/holbuild/cooperate-check").reserve() as start:
    assert start.refusal is None
try:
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

with CheckMemory("/var/cache/holbuild/cooperate-check").reserve() as start:
    assert start.refusal == "starting_charges"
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
if [[ ! -L "$HOLBUILD_LAYOUT_SHARED/hol-toolchains" ]]; then
  mapfile -t records < <(find "$HOLBUILD_LAYOUT_SHARED/hol-toolchains" -path '*/analysers/.base-loaded/*' -type f ! -name '*.lock')
  if [[ ${#records[@]} != 1 || ! -s "${records[0]}" ]]; then
    printf 'Expected one base-state list in the shared toolchain cache\n' >&2
    exit 1
  fi
fi
if [[ "$mode" != local ]]; then
  for slot in check-0 check-1; do
    docker stop -t 25 "$HOLBUILD_LAYOUT_NAME-$slot" >/dev/null
  done
  for slot in check-0 check-1; do
    test "$(docker wait "$HOLBUILD_LAYOUT_NAME-$slot")" = 0
  done
  workers draining
fi
printf 'PASS canonical worker cache layout (%s)\n' "$mode"
