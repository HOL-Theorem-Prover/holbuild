#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir"' EXIT
cd "$HOLBUILD_ROOT"
store=$tmpdir/store
mkdir "$store"
# A recognized header with an ID containing control characters and a
# backslash, and a module without a recognized ID.
printf 'POLYMODU\004\000\000\000\150\000\000\000%020d\000\t\n\\abc\377A' 0 > "$store/A"
printf 'unrecognized header' > "$store/B"
sleep 2
run() {
  VERIFY_STORE=$store VERIFY_MODE=$1 "${HOLBUILD_POLY:-poly}" --script "$SCRIPT_DIR/check.sml"
}

# Both processes reach their read before either writes a record.
run A > "$tmpdir/a.log" 2>&1 &
first=$!
run B > "$tmpdir/b.log" 2>&1 &
second=$!
status=0
wait "$first" || status=1
wait "$second" || status=1
if [[ $status != 0 ]]; then
  cat "$tmpdir/a.log" "$tmpdir/b.log" >&2
  exit 1
fi
run hit
run racy-hit

# Break A's record, then rewrite its contents without changing its size,
# mtime, inode or header. Neither should make B miss its cached NONE.
printf 'truncated' > "$store/.verified-modules-v2/A.stamp"
run rewrite
run hit
cp -p "$store/A" "$tmpdir/old"
run racy
sleep 2
run rewrite
run hit

# Replacement at the same path, then eviction just before the record write.
mv "$tmpdir/old" "$store/A"
sleep 2
run rewrite
run hit
rm "$store/.verified-modules-v2/A.stamp"
run evict
