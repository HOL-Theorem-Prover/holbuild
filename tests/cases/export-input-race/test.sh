#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../lib.sh"

if [[ $(uname -s) != Linux ]]; then
  echo 'SKIP export-input-race (requires LD_PRELOAD)'
  exit 0
fi

tmpdir=$(make_temp_dir)
cleanup() {
  cleanup_pids TERM "${server_pid:-}"
  cleanup_temp_dir "$tmpdir"
}
trap cleanup EXIT
cc -shared -fPIC -Wall -Wextra -Werror \
  "$SCRIPT_DIR/../../fixtures/export_input_race.c" -ldl -o "$tmpdir/race.so"
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" race
write_action_theorem "$project" A bool a_thm 'simp[]'
write_action_theorem "$project" B A b_thm 'simp[]'
exec_action_client action-spec BTheory > "$tmpdir/clean.batch"

check_race() {
  local phase=$1 mode=$2 expected=$3
  local name=${4:-$phase-$mode} input
  input=$tmpdir/$name.txt
  local log=$tmpdir/$name.log batch=$tmpdir/$name.batch
  local status=0 sha theory spec
  if [[ $name == stale-seed ]]; then
    printf 'previous\n' > "$input"
    sleep 1.1
    exec_action_client action-spec --scratch-input "$input" BTheory > "$tmpdir/seed.batch" ||
      exit 1
    require_grep "$(sha256sum "$input" | cut -d' ' -f1)" "$project/.holbuild/scratch-input-stats"
  fi
  printf 'original\n' > "$input"
  case "$mode" in
    unlink) ln "$input" "$input.aside" ;;
    replace) cp -p "$input" "$input.aside" ;;
  esac
  if [[ $phase == reopen ]]; then touch -d '+1 hour' "$input"; fi
  sha=$(sha256sum "$input" | cut -d' ' -f1)
  (cd "$project" &&
    EXPORT_RACE_INPUT="$input" EXPORT_RACE_MODE="$mode" EXPORT_RACE_PHASE="$phase" \
    HOLBUILD_TEST_LIBCRYPTO=libholbuild-test-no-such-crypto.so LD_PRELOAD="$tmpdir/race.so" \
    timeout -k 5 45 "$HOLBUILD_BIN" --remote-cache "$remote_url" \
      action-spec --scratch-input "$input" BTheory) > "$batch" 2> "$log" || status=$?
  if [[ $mode == churn ]]; then
    require_grep '^scratch mutation: link$' "$log"
  else
    require_grep "^scratch mutation: $mode$" "$log"
  fi
  if [[ $status != "$expected" ]]; then
    cat "$log" >&2
    echo "$name exited $status, expected $expected" >&2
    exit 1
  fi
  if [[ $expected == 0 ]]; then
    for theory in race:ATheory race:BTheory; do
      spec=$(action_field "$batch" "$theory" 4)
      require_grep "^option scratch-input=$sha$" "$project/.holbuild/action-specs/$spec"
      [[ "$(action_field "$batch" "$theory" 2)" == "$(action_field "$tmpdir/clean.batch" "$theory" 2)" ]] ||
        { echo "$name changed $theory's action key" >&2; exit 1; }
    done
  else
    require_grep "^holbuild: .*$(basename "$input")" "$log"
  fi
  if [[ $mode == churn ]]; then
    [[ "$(grep -c '^scratch open:' "$log")" == 3 ]] ||
      { cat "$log" >&2; echo "expected the original hash and two retries" >&2; exit 1; }
  fi
  echo "PASS $name"
}

failed=0
(check_race open link 0) || failed=1
(check_race open unlink 0) || failed=1
(check_race read link 0) || failed=1
(check_race read unlink 0) || failed=1
(check_race open link 0 stale-seed) || failed=1
(check_race read rewrite 1) || failed=1
(check_race reopen rewrite 1) || failed=1
(check_race open rename 1) || failed=1
(check_race open replace 1) || failed=1
(check_race open fifo 1) || failed=1
(check_race read churn 1) || failed=1
exit "$failed"
