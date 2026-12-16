#!/usr/bin/env bash

start_stub_coordinator() {
  local state_dir=$1 run_batch=$2
  python3 "${BASH_SOURCE[0]%/*}/../fixtures/remote_exec_coordinator.py" \
    "$state_dir/port" "$state_dir" "$run_batch" &
  # The sourcing test case uses both the PID and the coordinator URL.
  # shellcheck disable=SC2034
  coordinator_pid=$!
  for _ in {1..100}; do
    [[ -s "$state_dir/port" ]] && break
    sleep 0.01
  done
  # shellcheck disable=SC2034
  coordinator="http://127.0.0.1:$(< "$state_dir/port")"
}

# inline_blob_args BATCH: exec-action's arguments for the stub coordinator's
# copies of BATCH's inline files, as a worker passes them from its claim:
# the spec with --spec-file, the others with --blob-file.
inline_blob_args() {
  local inline=${1%.batch}.inline file spec
  [[ -d $inline ]] || return 0
  spec=$(awk '$1 == "action" { print $4 }' "$1")
  for file in "$inline"/*; do
    if [[ ${file##*/} == "$spec" ]]; then printf -- '--spec-file\n%s\n' "$file"
    else printf -- '--blob-file\n%s\n' "$file"; fi
  done
}

require_submit_probes() {
  local requests=$1 previous_lines=$2 expected=$3 actual
  actual=$(awk -v start="$previous_lines" '
    NR > start && $1 == "POST" && $2 ~ /^\/v1\/batches(\?|$)/ {
      count = split($2, fields, /[?&]/)
      mark = "missing"
      for (i = 2; i <= count; i++)
        if (fields[i] ~ /^probe=/)
          mark = (mark == "missing" ? substr(fields[i], 7) : "duplicate")
      print mark
    }
  ' "$requests" | paste -sd ' ' -)
  if [[ "$actual" != "$expected" ]]; then
    echo "Expected probe marks [$expected], got [$actual] after line $previous_lines of $requests" >&2
    return 1
  fi
}
