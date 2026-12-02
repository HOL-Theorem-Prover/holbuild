#!/usr/bin/env bash

exec_action_client() {
  (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" "$@")
}

run_exec_action_worker() {
  local name=$1 cache=$2 spec=$3 cwd=$4
  shift 4
  worker_status=0
  (cd "$cwd" &&
    HOLBUILD_CACHE=$cache "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$spec" \
      --cache-limit-gb 1000 --result "$tmpdir/$name.result" "$@") > "$tmpdir/$name.log" 2>&1 || worker_status=$?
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
