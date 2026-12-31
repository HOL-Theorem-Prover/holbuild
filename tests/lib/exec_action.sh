#!/usr/bin/env bash

exec_action_output_hash() {
  local path=$1 root=$2
  case "$path" in
    *.ui|*.uo)
      awk -v prefix="$root/" 'index($0, prefix) == 1 {print substr($0, length(prefix) + 1); next} {print}' "$path" |
        sha256sum | cut -d' ' -f1
      ;;
    *) sha256sum < "$path" | cut -d' ' -f1 ;;
  esac
}

exec_action_worker() {
  local name=$1 cache=$2 spec=$3
  shift 3
  # The sourcing test case sets remote_url and tmpdir.
  # shellcheck disable=SC2154
  HOLBUILD_CACHE=$cache "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$spec" \
    --cache-limit-gb 1000 --result "$tmpdir/$name.result" "$@" > "$tmpdir/$name.log" 2>&1
}

run_exec_action_worker() {
  local name=$1 cache=$2 spec=$3 cwd=$4
  shift 4
  worker_status=0
  (cd "$cwd" && exec_action_worker "$name" "$cache" "$spec" "$@") || worker_status=$?
}

wait_for_exec_action_marker() {
  local marker=$1 pid=$2
  for _ in {1..1200}; do
    [[ -e "$marker" ]] && return 0
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.1
  done
  return 1
}

hold_exec_action_lock() {
  local lock=$1 mode=$2 gate=$3
  mkdir -p "$(dirname "$lock")"
  mkfifo "$gate-release"
  python3 - "$lock" "$mode" "$gate" <<'PY' &
import fcntl
from pathlib import Path
import sys

lock, mode, gate = sys.argv[1:]
with open(lock, "a+") as handle:
    fcntl.lockf(handle, fcntl.LOCK_SH if mode == "shared" else fcntl.LOCK_EX)
    Path(gate + "-held").touch()
    with open(gate + "-release", "rb") as release:
        release.read()
PY
  lock_pid=$!
  wait_for_exec_action_marker "$gate-held" "$lock_pid"
}

wait_for_exec_action_lock_conflict() {
  local trace=$1 pid=$2 type=${3:-'F_(RDLCK|WRLCK)'}
  for _ in {1..1200}; do
    [[ -e "$trace" ]] &&
      grep -Eq "F_SETLK(64)?, .*l_type=$type.* = -1 (EAGAIN|EACCES)" "$trace" && return 0
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.1
  done
  return 1
}

run_exec_action_in_worker_dir() {
  local name=$1 spec=$2
  shift 2
  local cache=$tmpdir/worker-$name cwd=$tmpdir/cwd-$name
  link_hol_toolchain_cache "$cache"
  mkdir -p "$cwd"
  run_exec_action_worker "$name" "$cache" "$spec" "$cwd" "$@"
}

# Select an unreachable node that ranks on the requested side of the live one.
unreachable_cache_node() {
  python3 - "$1" "$2" "$3" <<'PY'
import hashlib, sys
healthy, digest, rank = sys.argv[1:]
score = lambda node: hashlib.sha256(f"{node}:{digest}".encode()).hexdigest()
for i in range(10000):
    node = f"http://127.0.0.1:1/{i}"
    if (score(node) > score(healthy)) == (rank == "primary"):
        print(node)
        break
else:
    raise SystemExit(f"could not choose unreachable {rank}")
PY
}

expect_exec_action_exit() {
  local name=$1 code=$2
  shift 2
  if [[ "$worker_status" != "$code" ]]; then
    echo "worker $name exited $worker_status, wanted $code" >&2
    cat "$tmpdir/$name.log" "$tmpdir/$name.result" "$@" >&2 || true
    exit 1
  fi
}

expect_exec_action() {
  local name=$1 code=$2 line
  shift 2
  expect_exec_action_exit "$name" "$code"
  for line in "$@"; do
    grep -qxF -- "$line" "$tmpdir/$name.result" || {
      echo "worker $name result lacks '$line':" >&2
      cat "$tmpdir/$name.result" "$tmpdir/$name.log" >&2
      exit 1
    }
  done
}

# expect_exec_action_inline_log NAME: NAME's result carries, as log-inline,
# the log it names, as uploaded.
expect_exec_action_inline_log() {
  local result=$tmpdir/$1.result
  PYTHONPATH="$HOLBUILD_ROOT/remote-exec" python3 - "$result" "$tmpdir/remote/cas/$(result_log_hash "$result")" <<'PY'
import pathlib, sys
from remote_exec.formats import parse_result
result_path, log_path = map(pathlib.Path, sys.argv[1:])
assert parse_result(result_path.read_text()).log_inline == log_path.read_bytes()
PY
}

exec_action_phase_ms() {
  local phases
  phases=$(exec_action_phases "$1") && [[ -n "$phases" ]] || return 1
  sed -n "s/^$2:\([0-9]*\)\$/\1/p" <<< "$phases"
}

expect_equal_exec_action_phases() {
  local left=$1 right=$2 phase actual expected
  shift 2
  for phase in "$@"; do
    actual=$(exec_action_phase_ms "$left" "$phase") || actual=
    expected=$(exec_action_phase_ms "$right" "$phase") || expected=
    if [[ -z "$actual" || "$actual" != "$expected" ]]; then
      echo "$phase differs: $left=${actual:-missing}, $right=${expected:-missing}" >&2
      cat "$tmpdir/$left.result" "$tmpdir/$right.result" >&2
      exit 1
    fi
  done
}

# The log NAME's result names, and the handle block it ends with.
log_of() { cat "$tmpdir/remote/cas/$(result_log_hash "$tmpdir/$1.result")"; }
block_of() { log_of "$1" | awk '/^holbuild probe-points:$/ {b = 1; buf = ""; next} /^holbuild probe-points-end$/ {if (b) last = buf; b = 0; next} b {buf = buf $0 "\n"} END {printf "%s", last}'; }
