#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT

mkdir "$tmpdir/outside"
touch "$tmpdir/outside/shared"
chmod 0444 "$tmpdir/outside/shared"
chmod 0555 "$tmpdir/outside"

require_mode() {
  local path=$1 mode=$2
  [[ $(find "$path" -perm "$mode" -print) == "$path" ]]
}

check_fixture() {
  local keep=$1 exit_code=$2 retained=$3
  local fixture=$tmpdir/fixture-$keep-$exit_code
  mkdir -p "$fixture/readonly/closed" "$fixture/cache/checkpoint-store" "$fixture/project/cas"
  touch "$fixture/readonly/closed/log" "$fixture/cache/checkpoint-store/state" \
    "$fixture/project/cas/source"
  ln -s "$tmpdir/outside" "$fixture/linked-dir"
  ln -s "$tmpdir/outside" "$fixture/project/checkpoint-store"
  ln "$tmpdir/outside/shared" "$fixture/linked-file"
  chmod 000 "$fixture/readonly/closed/log" "$fixture/readonly/closed"
  chmod 0555 "$fixture/readonly"

  local status=0
  HOLBUILD_KEEP_TEST_LOGS=$keep bash -euo pipefail -c '
    source "$1"
    trap '\''cleanup_test_server "$2" "${server_pid:-}" "$?"'\'' EXIT
    start_remote_cache_server "$2/remote" "$2/server"
    find "$2/remote" -type f -delete
    curl -fsS -X PUT --data-binary blob "$remote_url/cas/blob" > /dev/null
    exit "$3"
  ' bash "$SCRIPT_DIR/../../lib.sh" "$fixture" "$exit_code" 2>"$tmpdir/cleanup.log" || status=$?
  [[ "$status" == "$exit_code" ]]

  if [[ "$retained" == yes ]]; then
    require_grep '^keeping holbuild test temp dir: ' "$tmpdir/cleanup.log"
    [[ $(find "$fixture/readonly" -type d ! -perm -0700 -print) == "" ]]
    require_mode "$fixture/readonly/closed/log" 0600
    : > "$fixture/readonly/closed/another-log"
    require_file "$fixture/project/cas/source"
    require_file "$fixture/server/requests.log"
    [[ -L "$fixture/project/checkpoint-store" ]]
    if [[ "$keep" == all ]]; then
      require_file "$fixture/cache/checkpoint-store/state"
      require_file "$fixture/remote/cas/blob"
    else
      require_no_file "$fixture/cache/checkpoint-store"
      require_no_file "$fixture/remote/cas"
    fi
    rm -rf "$fixture"
  else
    require_no_grep '^keeping holbuild test temp dir: ' "$tmpdir/cleanup.log"
  fi
  require_no_file "$fixture"
  require_mode "$tmpdir/outside" 0555
  require_mode "$tmpdir/outside/shared" 0444
}

check_fixture 0 0 no
check_fixture 0 23 no
check_fixture 1 0 no
check_fixture 1 23 yes
check_fixture all 0 yes
check_fixture all 23 yes

ln -s "$tmpdir/outside" "$tmpdir/link"
HOLBUILD_KEEP_TEST_LOGS=0 cleanup_temp_dir "$tmpdir/link" 0
[[ ! -L "$tmpdir/link" ]]
require_mode "$tmpdir/outside" 0555
HOLBUILD_KEEP_TEST_LOGS=0 cleanup_temp_dir "$tmpdir/missing" 0

runner=$tmpdir/runner
repo=$(cd "$SCRIPT_DIR/../../.." && pwd)
mkdir -p "$runner/tests/cases" "$runner/vendor/hol"
cp "$repo/tests/"{run,lib}.sh "$runner/tests/"
git -C "$repo" rev-parse HEAD > "$runner/vendor/hol/REV"
cat > "$runner/tests/case.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
source "$HOLBUILD_ROOT/tests/lib.sh"
name=$(basename "$(dirname "$0")")
fixture=$(make_temp_dir)
trap 'cleanup_temp_dir "$fixture" "$?"' EXIT
printf '%s\n' "$fixture" > "$TMPDIR/$name.fixture"
case "$name" in
  fail) exit 23 ;;
  sibling) wait_for_log_count '^FAIL fail ' "$TMPDIR/suite.out" 1 15 "$PPID" ;;
esac
SH
chmod +x "$runner/tests/case.sh"
for name in pass fail sibling queued; do
  mkdir "$runner/tests/cases/$name"
  ln -s ../../case.sh "$runner/tests/cases/$name/test.sh"
done

run_suite() {
  local keep=$1 expected=$2
  shift 2
  local status=0
  suite_tmp=$(mktemp -d "$tmpdir/suite.XXXXXX")
  TMPDIR=$suite_tmp HOLDIR=$repo HOLBUILD_BIN=/bin/true HOLBUILD_CACHE=$suite_tmp/cache \
    HOLBUILD_TEST_HOL_REV=$(< "$runner/vendor/hol/REV") \
    HOLBUILD_TEST_JOBS=2 HOLBUILD_KEEP_TEST_LOGS=$keep \
    "$runner/tests/run.sh" "$@" >"$suite_tmp/suite.out" 2>&1 || status=$?
  if [[ "$status" != "$expected" ]]; then
    cat "$suite_tmp/suite.out" >&2
    exit 1
  fi
  logs=("$suite_tmp"/holbuild-test-logs.*)
}

shopt -s nullglob
run_suite 0 1 fail
[[ ${#logs[@]} == 0 ]]
require_grep '^FAIL fail (exit 23,' "$suite_tmp/suite.out"
require_no_file "$(< "$suite_tmp/fail.fixture")"

run_suite 1 0 pass
[[ ${#logs[@]} == 0 ]]
require_grep '^PASS pass ' "$suite_tmp/suite.out"
require_no_file "$(< "$suite_tmp/pass.fixture")"

run_suite 1 1 fail sibling queued
[[ ${#logs[@]} == 1 ]]
require_grep '^FAIL fail (exit 23,' "${logs[0]}/fail.log"
require_grep '^PASS sibling ' "${logs[0]}/sibling.log"
[[ -d $(< "$suite_tmp/fail.fixture") ]]
require_no_file "$(< "$suite_tmp/sibling.fixture")"
require_no_file "$suite_tmp/queued.fixture"

run_suite all 0 pass
[[ ${#logs[@]} == 1 ]]
require_grep '^PASS pass ' "${logs[0]}/pass.log"
[[ -d $(< "$suite_tmp/pass.fixture") ]]
