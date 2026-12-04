#!/usr/bin/env bash

exec_action_client() {
  (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" "$@")
}

exec_action_worker() {
  local name=$1 cache=$2 spec=$3
  shift 3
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

write_action_theorem() {
  local project=$1 theory=$2 ancestors=$3 theorem=$4 proof=$5
  {
    printf 'Theory %s\n' "$theory"
    if [[ -n "$ancestors" ]]; then printf 'Ancestors %s\n' "$ancestors"; fi
    printf '\nTheorem %s:\n  T\nProof\n  %s\nQED\n' "$theorem" "$proof"
  } > "$project/src/${theory}Script.sml"
}

exec_action_cache_key() {
  printf 'holbuild-remote-ac-v1\n%s\n' "$1" | sha256sum | cut -d' ' -f1
}

exec_action_phases() {
  sed -n 's/^phase-ms=//p' "$tmpdir/$1.result" | tr ',' '\n'
}
