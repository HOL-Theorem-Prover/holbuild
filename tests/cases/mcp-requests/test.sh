#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# A worker with a request pipe: each line of the owner's input is one request,
# each reply is one line, and the limits hold while a reply is awaited. The
# stand-in of the worker case answers on its side; no HOL process runs.

tmpdir=$(make_temp_dir)
export HOLBUILD_CACHE="$tmpdir/cache"
mkdir -p "$HOLBUILD_CACHE"
registry=$HOLBUILD_CACHE/mcp/registry
STANDIN=$SCRIPT_DIR/../mcp-worker/standin.sml
POLY=${POLY:-$(dirname "$(command -v polyc)")/poly}
test -x "$POLY" || { echo "poly not found at $POLY" >&2; exit 2; }

leftovers() {
  ps -axo pid=,command= | awk -v s="$STANDIN" 'index($0, s) && $2 == "poly" { print $1 }'
}
cleanup() {
  for pid in $(leftovers); do kill -KILL "$pid" 2>/dev/null || true; done
  rm -rf "$tmpdir"
}
trap cleanup EXIT

# Each request is one line of standard input; each outcome is one line.
rpc() {
  STANDIN_MODE=serve "$HOLBUILD_BIN" mcp rpc "$@" -- "$POLY" --script "$STANDIN" || true
}
field() {
  local line=$1 key=$2
  printf '%s\n' "$line" | tr ' ' '\n' | grep -m1 "^$key=" | cut -d= -f2-
}

# --- two requests, two replies, then the end of the input
out=$(printf 'alpha\nbeta\n' | rpc)
test "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = "2" || { echo "$out" >&2; exit 1; }
test "$(printf '%s\n' "$out" | sed -n 1p | grep -o 'reply=.*')" = "reply=ok alpha"
test "$(printf '%s\n' "$out" | sed -n 2p | grep -o 'reply=.*')" = "reply=ok beta"
test -z "$(leftovers)"
test "$("$HOLBUILD_BIN" mcp status | tail -n 1)" = "workers=0"

# --- a request the worker never answers ends on the wall-clock budget, and
#     the worker that would not answer is gone
out=$(printf 'alpha\nloop\n' | rpc --wall-ms 1500)
test "$(printf '%s\n' "$out" | sed -n 1p | grep -o 'kind=replied')" = "kind=replied"
last=$(printf '%s\n' "$out" | tail -n 1)
test "$(field "$last" kind)" = "timeout"
test "$(field "$last" budget)" = "wall"
test -z "$(leftovers)"
test "$("$HOLBUILD_BIN" mcp status | tail -n 1)" = "workers=0"

# --- a worker that ends without answering is reported as lost, not as a
#     timeout, and its status is passed on
out=$(printf 'alpha\nexit\n' | rpc --wall-ms 20000)
last=$(printf '%s\n' "$out" | tail -n 1)
test "$(field "$last" kind)" = "worker_lost"
test "$(field "$last" status)" = "3"
test -z "$(leftovers)"

# --- the end of the owner's input ends the session cleanly: no report of a
#     closed pipe, and the worker is gone
out=$(printf 'alpha
' | rpc)
case "$out" in
  *"request pipe is closed"*) echo "a closed pipe was reported on a clean end: $out" >&2; exit 1 ;;
esac
test -z "$(leftovers)"

# --- a run without requests is unaffected: the request pipe is opt-in
out=$(STANDIN_MODE=reply "$HOLBUILD_BIN" mcp run -- "$POLY" --script "$STANDIN")
test "$(field "$out" kind)" = "ok"

echo "mcp-requests: ok"
