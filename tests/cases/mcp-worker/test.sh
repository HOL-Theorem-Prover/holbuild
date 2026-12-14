#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# holbuild mcp owns every worker it starts and ends it under its limits. A
# stand-in run with poly stands in for the HOL worker; no HOL process runs.

tmpdir=$(make_temp_dir)
export HOLBUILD_CACHE="$tmpdir/cache"
mkdir -p "$HOLBUILD_CACHE"
registry=$HOLBUILD_CACHE/mcp/registry
STANDIN=$SCRIPT_DIR/standin.sml
POLY=${POLY:-$(dirname "$(command -v polyc)")/poly}
test -x "$POLY" || { echo "poly not found at $POLY" >&2; exit 2; }
# The sleep the stand-in starts, recognisable among the machine's processes.
SLEEP_MARKER="sleep 61.7"

# The stand-in processes themselves (their command starts with poly): the
# watcher shell's command line quotes the stand-in's command too.
leftovers() {
  ps -axo pid=,command= | awk -v s="$STANDIN" 'index($0, s) && $2 == "poly" { print $1 }'
}
# No process is left in the process group GROUP.
group_gone() {
  ! ps -axo pgid= | tr -d ' ' | grep -qx "$1"
}
cleanup() {
  for pid in $(leftovers); do kill -KILL "$pid" 2>/dev/null || true; done
  pkill -f "$SLEEP_MARKER" 2>/dev/null || true
  rm -rf "$tmpdir"
}
trap cleanup EXIT

mcp() { "$HOLBUILD_BIN" mcp "$@"; }
run_mode() {
  local mode=$1
  shift
  # A run that ends on a limit exits with a failure status, as it should.
  STANDIN_MODE=$mode mcp run "$@" -- "$POLY" --script "$STANDIN" || true
}
field() {
  local line=$1 key=$2
  printf '%s\n' "$line" | tr ' ' '\n' | grep -m1 "^$key=" | cut -d= -f2-
}
between() {
  local value=$1 low=$2 high=$3 what=$4
  if (( value < low || value > high )); then
    echo "$what is $value, expected $low to $high" >&2
    return 1
  fi
}
record_pid() {
  local file=$1
  grep '^pid=' "$file" | cut -d= -f2-
}

# --- a well-behaved worker: its reply, then it is ended, and nothing is left
out=$(run_mode reply)
grep -q '^holbuild mcp: kind=ok ' <<< "$out" || { echo "$out" >&2; exit 1; }
test "$(field "$out" reply)" = "ok"
test -z "$(leftovers)"
test -z "$(ls "$registry"/*.rec 2>/dev/null)"
test "$(mcp status | tail -n 1)" = "workers=0"

# --- exit status 2 without a reply
out=$(run_mode exit2)
test "$(field "$out" kind)" = "worker_lost"
test "$(field "$out" status)" = "1"

# --- a loop that allocates nothing ends on its wall-clock budget
out=$(run_mode loop --wall-ms 1500)
test "$(field "$out" kind)" = "timeout"
test "$(field "$out" budget)" = "wall"
between "$(field "$out" wall_ms)" 1500 4500 "wall_ms"
test -z "$(leftovers)"

# --- a worker that catches every exception ends the same way
out=$(run_mode ignore --wall-ms 1500)
test "$(field "$out" kind)" = "timeout"
test "$(field "$out" budget)" = "wall"
test -z "$(leftovers)"

# --- the CPU budget: about three seconds of computing is too much for one
out=$(run_mode spin3 --cpu-ms 1000 --wall-ms 20000)
test "$(field "$out" kind)" = "timeout"
test "$(field "$out" budget)" = "cpu"
test -z "$(leftovers)"
out=$(run_mode spin3)
test "$(field "$out" kind)" = "ok"

# --- a worker that starts a process: the process ends with the worker
out=$(run_mode spawn --wall-ms 1500)
test "$(field "$out" kind)" = "timeout"
sleep 1
test -z "$(pgrep -f "$SLEEP_MARKER" 2>/dev/null)"

# --- a worker that allocates without bound ends on the memory ceiling
out=$(run_mode grow --rss-mb 300 --wall-ms 60000)
test "$(field "$out" kind)" = "out_of_memory"
test "$(field "$out" budget)" = "memory"
test "$(field "$out" peak_rss_mb)" -ge 300
test -z "$(leftovers)"

# --- a request that asks for more than the ceiling is refused
if mcp run --wall-ms 999999999 -- /bin/true > "$tmpdir/refused.out" 2>&1 && grep -q 'kind=ok' "$tmpdir/refused.out"; then
  echo "a limit above the ceiling was accepted" >&2
  exit 1
fi
grep -q 'must be a whole number from 1 to 300000' "$tmpdir/refused.out"

# --- the supervisor is killed with SIGKILL: the watcher ends the worker
( STANDIN_MODE=loop exec "$HOLBUILD_BIN" mcp run --wall-ms 60000 -- "$POLY" --script "$STANDIN" ) > "$tmpdir/killed.out" 2>&1 &
supervisor=$!
for _ in $(seq 1 100); do
  test -n "$(ls "$registry"/*.rec 2>/dev/null)" && break
  sleep 0.1
done
record=$(ls "$registry"/*.rec 2>/dev/null | head -n 1)
test -n "$record"
worker=$(record_pid "$record")
if ! kill -0 "$worker"; then
  echo "the record names a process that is not running:" >&2
  ls -la "$registry" >&2
  cat "$record" >&2
  ps -axo pid,ppid,pgid,command | grep -F "$STANDIN" | grep -v grep >&2
  exit 1
fi
# The supervisor is the owner the record names: under tests/run.sh,
# HOLBUILD_BIN is a wrapper script that runs holbuild as its child, so $! is
# the wrapper, and killing it would leave the owner (and so its worker) alive.
owner=$(grep '^owner=' "$record" | cut -d= -f2-)
test -n "$owner"
kill -KILL "$owner"
wait "$supervisor" 2>/dev/null || true
for _ in $(seq 1 50); do
  kill -0 "$worker" 2>/dev/null || break
  sleep 0.1
done
if kill -0 "$worker" 2>/dev/null; then
  echo "worker $worker outlived its killed supervisor" >&2
  ps -axo pid,ppid,pgid,sess,stat,command | awk -v g="$worker" '$3 == g || $4 == g' | cut -c1-150 >&2
  echo "supervisor was $supervisor; record:" >&2
  cat "$record" >&2
  kill -KILL "$worker"
  exit 1
fi
# Every process of the group, the watcher included, is gone within 5 seconds.
for _ in $(seq 1 50); do
  group_gone "$worker" && break
  sleep 0.1
done
group_gone "$worker" || { echo "processes of group $worker outlived their owner" >&2; exit 1; }
# Its record stays until a later holbuild sees that its owner is gone.
grep -q "worker id=$(grep '^id=' "$record" | cut -d= -f2-) pid=$worker " <<< "$(mcp status)"
grep -q ' owner=gone live=no ' <<< "$(mcp status)"
mcp kill --stale | grep -q 'ended=0'
test ! -e "$record"

# --- a record that is not one is reported and left alone
printf 'not a record\n' > "$registry/junk.rec"
mcp status | grep -q '^record junk.rec unreadable'
mcp kill --stale > /dev/null
test -e "$registry/junk.rec"
rm -f "$registry/junk.rec"

# --- two workers at once are both on record, and neither stays
( STANDIN_MODE=loop exec "$HOLBUILD_BIN" mcp run --wall-ms 4000 -- "$POLY" --script "$STANDIN" ) > /dev/null 2>&1 &
one=$!
( STANDIN_MODE=loop exec "$HOLBUILD_BIN" mcp run --wall-ms 4000 -- "$POLY" --script "$STANDIN" ) > /dev/null 2>&1 &
two=$!
sleep 1.5
running=$(mcp status | tail -n 1)
wait "$one" || true
wait "$two" || true
test "$running" = "workers=2"
test "$(mcp status | tail -n 1)" = "workers=0"
test -z "$(leftovers)"

# --- a SIGINT to the supervisor ends its worker and reports the cancellation
( STANDIN_MODE=loop exec "$HOLBUILD_BIN" mcp run --wall-ms 60000 -- "$POLY" --script "$STANDIN" ) > "$tmpdir/interrupted.out" 2>&1 &
supervisor=$!
for _ in $(seq 1 100); do
  test -n "$(ls "$registry"/*.rec 2>/dev/null)" && break
  sleep 0.1
done
# As above: the signal goes to the owner the record names, not to a wrapper.
record=$(ls "$registry"/*.rec 2>/dev/null | head -n 1)
kill -INT "$(grep '^owner=' "$record" | cut -d= -f2-)"
wait "$supervisor" && status=0 || status=$?
test "$status" -ne 0
grep -q 'kind=cancelled ' "$tmpdir/interrupted.out"
test "$(mcp status | tail -n 1)" = "workers=0"
test -z "$(leftovers)"

# --- soak: repeated runs leave no process behind
before=$(leftovers | wc -l | tr -d ' ')
for _ in $(seq 1 10); do
  run_mode loop --wall-ms 500 > /dev/null || true
  run_mode reply > /dev/null
done
after=$(leftovers | wc -l | tr -d ' ')
test "$after" = "$before"
test "$(mcp status | tail -n 1)" = "workers=0"

echo "mcp-worker: ok"
