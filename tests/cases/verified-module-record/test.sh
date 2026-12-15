#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
tmpdir=$(cd "$tmpdir" && pwd -P)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
cd "$HOLBUILD_ROOT"
store=$tmpdir/store
mkdir "$store"
# A recognized header with an ID containing control characters and a
# backslash, and a module without a recognized ID.
printf 'POLYMODU\004\000\000\000\150\000\000\000%020d\000\t\n\\abc\377A' 0 > "$store/A"
printf 'unrecognized header' > "$store/B"
run() {
  VERIFY_STORE=${2:-$store} VERIFY_MODE=$1 "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$SCRIPT_DIR/check.sml"
}

if [[ $(uname -s) == Linux ]]; then
  command -v strace > /dev/null || { echo "strace is required" >&2; exit 1; }
  for size in 20 2000; do
    scaled=$tmpdir/store-$size
    mkdir -p "$scaled/.verified-modules-v2"
    cp "$store"/{A,B} "$scaled/"
    python3 - "$scaled" "$size" <<'PYSEED'
from pathlib import Path
import sys

store = Path(sys.argv[1])
module = (store / "A").read_bytes()
for n in range(int(sys.argv[2]) - 2):
    (store / f"ba5e-T{n}-{n:040x}.pmo").write_bytes(module)
PYSEED
    run seed-scaling "$scaled"
  done
fi
sleep 2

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

if [[ $(uname -s) == Linux ]]; then
  previous=0
  for size in 20 2000; do
    scaled=$tmpdir/store-$size
    log=$tmpdir/strace-$size.log
    VERIFY_STORE=$scaled VERIFY_MODE=hit \
      strace -f -qq -s 0 -y -e trace=%file,getdents64,read,pread64,write,pwrite64 -o "$log" \
      "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$SCRIPT_DIR/check.sml"
    calls=$(awk -v store="$scaled" '
      $2 ~ /^(openat2?|[[:alnum:]_]*stat[[:alnum:]_]*)\(/ { calls++ }
      ($2 ~ /^getdents64\(/ && index($0, "<" store ">")) ||
      index($0, "<" store "/.verified-modules>") ||
      index($0, "<" store "/.verified-modules.") {
        print "unexpected module store or legacy record access: " $0 > "/dev/stderr"
        bad = 1
      }
      END { if (bad) exit 1; print calls + 0 }
    ' "$log")
    if [[ $size == 2000 ]] && (( calls > previous + 5 )); then
      echo "module verification open/stat calls grew from $previous to $calls" >&2
      exit 1
    fi
    previous=$calls
  done
fi
