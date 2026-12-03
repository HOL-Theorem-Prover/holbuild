#!/usr/bin/env bash

start_stub_coordinator() {
  local state_dir=$1 run_batch=$2
  python3 "${BASH_SOURCE[0]%/*}/../fixtures/remote_exec_coordinator.py" \
    "$state_dir/port" "$state_dir" "$run_batch" &
  coordinator_pid=$!
  for _ in {1..100}; do
    [[ -s "$state_dir/port" ]] && break
    sleep 0.01
  done
  coordinator="http://127.0.0.1:$(< "$state_dir/port")"
}
