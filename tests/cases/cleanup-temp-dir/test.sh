#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
cleanup() {
  chmod -R u+rwX "$tmpdir" 2>/dev/null || true
  rm -rf "$tmpdir"
}
trap cleanup EXIT

mkdir "$tmpdir/outside"
touch "$tmpdir/outside/shared"
chmod 0444 "$tmpdir/outside/shared"
chmod 0555 "$tmpdir/outside"

require_mode() {
  local path=$1 mode=$2
  [[ $(find "$path" -perm "$mode" -print) == "$path" ]]
}

for keep in 0 1; do
  fixture=$tmpdir/fixture-$keep
  mkdir -p "$fixture/readonly/closed"
  touch "$fixture/readonly/closed/log"
  ln -s "$tmpdir/outside" "$fixture/linked-dir"
  ln "$tmpdir/outside/shared" "$fixture/linked-file"
  chmod 000 "$fixture/readonly/closed/log" "$fixture/readonly/closed"
  chmod 0555 "$fixture/readonly"

  status=0
  (
    export HOLBUILD_KEEP_TEST_LOGS=$keep
    trap 'cleanup_temp_dir "$fixture"' EXIT
    exit 23
  ) || status=$?
  [[ "$status" == 23 ]]

  if [[ "$keep" == 1 ]]; then
    [[ $(find "$fixture/readonly" -type d ! -perm -0700 -print) == "" ]]
    require_mode "$fixture/readonly/closed/log" 0600
    : > "$fixture/readonly/closed/another-log"
    rm -rf "$fixture"
  fi
  require_no_file "$fixture"
  require_mode "$tmpdir/outside" 0555
  require_mode "$tmpdir/outside/shared" 0444
done

ln -s "$tmpdir/outside" "$tmpdir/link"
HOLBUILD_KEEP_TEST_LOGS=0 cleanup_temp_dir "$tmpdir/link"
[[ ! -L "$tmpdir/link" ]]
require_mode "$tmpdir/outside" 0555
HOLBUILD_KEEP_TEST_LOGS=0 cleanup_temp_dir "$tmpdir/missing"
