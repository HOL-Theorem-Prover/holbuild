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

exec_action_in_worker_dir() {
  local name=$1 spec=$2
  shift 2
  local cache=$tmpdir/worker-$name
  link_hol_toolchain_cache "$cache"
  mkdir -p "$tmpdir/cwd-$name"
  (cd "$tmpdir/cwd-$name" && exec_action_worker "$name" "$cache" "$spec" "$@")
}

run_exec_action_in_worker_dir() {
  worker_status=0
  exec_action_in_worker_dir "$@" || worker_status=$?
}

start_exec_action_worker() {
  exec_action_in_worker_dir "$@" &
  worker_pid[$1]=$!
  background+=("$!")
}

wait_exec_action_worker() {
  worker_status=0
  wait "${worker_pid[$1]}" || worker_status=$?
}

require_exec_action_marker() {
  wait_for_exec_action_marker "$tmpdir/worker-$1/action/.holbuild/ahead/$2" "${worker_pid[$1]}" && return 0
  echo "worker $1 never wrote $2" >&2
  cat "$tmpdir/$1.log" "$tmpdir/$1.result" >&2 || true
  exit 1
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

exec_action_phase_value() {
  grep '^phase-ms=' "$tmpdir/$1.result" | tr ',=' '\n\n' | sed -n "s/^$2:\([0-9]*\)\$/\1/p"
}
