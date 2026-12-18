#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# The whole loop through the tools alone: a theorem whose proof is `cheat` is
# stepped, proved, written back and built, and only the build's verdict makes
# it part of the theory. Needs a HOL toolchain (HOLBUILD_TEST_HOL_REV,
# HOLBUILD_TEST_GLOBAL_CACHE).

tmpdir=$(make_temp_dir)
cleanup() {
  for pid in $(ps -axo pid=,comm=,args= | awk -v s="holbuild build" 'index($0, s) && $2 == "holbuild" { print $1 }'); do
    kill -KILL "$pid" 2>/dev/null || true
  done
  rm -rf "$tmpdir"
}
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" mcploop
cat > "$project/src/CScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "C";
Theorem DONE:
  T
Proof
  cheat
QED
val _ = export_theory();
SML

# The theory builds with its cheat in place: a session starts from its
# checkpoint, and the cheat is what the loop is about.
(cd "$project" && "$HOLBUILD_BIN" build CTheory > "$tmpdir/first.log" 2>&1) || {
  echo "the script with its cheat does not build" >&2; tail -n 20 "$tmpdir/first.log" >&2; exit 1; }

answers=$tmpdir/answers.jsonl
(
  cd "$project" || exit 1
  printf '%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_open_session","arguments":{"script":"src/CScript.sml"}}}' \
    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hol_outline","arguments":{"session":"ses0"}}}' \
    '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"hol_goal","arguments":{"session":"ses0","theorem":"DONE","statement":"T"}}}' \
    '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"hol_apply_tactic","arguments":{"session":"ses0","state":"s0","tactic":"ACCEPT_TAC TRUTH"}}}' \
    '{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"hol_prove","arguments":{"session":"ses0","state":"s1"}}}' \
    '{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"hol_write_proof","arguments":{"session":"ses0","theorem":"DONE","tactic_text":"  ACCEPT_TAC TRUTH\n"}}}' \
    '{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"hol_build","arguments":{"targets":["CTheory"],"wait":true}}}' \
    '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"hol_release","arguments":{"session":"ses0"}}}'
) | ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve --set tools=file,search,build,session ) > "$answers" 2> "$tmpdir/serve.err"

line() { sed -n "$1p" "$answers" | sed 's/\\"/"/g'; }
expect() {
  local n=$1 pattern=$2
  if ! line "$n" | grep -q -- "$pattern"; then
    echo "line $n lacks '$pattern': $(line "$n")" >&2
    tail -n 10 "$tmpdir/serve.err" >&2
    exit 1
  fi
}

test "$(grep -c '' "$answers")" = "9" || { cat "$answers" >&2; exit 1; }
expect 2 '"session":"ses0"'
# the outline says the proof is a cheat before anything is written
expect 3 '"name":"DONE"'
expect 3 '"cheat":true'
# a goal state at the theorem's start, one step, and the kernel's verdict
expect 4 '"goals":\[{"hyps":\[\],"concl":"T"}\]'
expect 5 '"goals":\[\]'
expect 6 '"proved":true'
# the write reports what it is: verified in the session, not built
expect 7 '"result":"verified_in_session"'
# and only the build's verdict makes it a proof
expect 8 '"state":"proved"'
expect 9 '"released":true'

# The cheat is gone from the script, and the file still builds from a clean
# state: the theorem is part of the theory now.
test "$(grep -c 'cheat' "$project/src/CScript.sml")" = "0" || { cat "$project/src/CScript.sml" >&2; exit 1; }
grep -q 'ACCEPT_TAC TRUTH' "$project/src/CScript.sml"
(cd "$project" && "$HOLBUILD_BIN" build CTheory > "$tmpdir/rebuild.log" 2>&1) || {
  echo "the rewritten script does not build" >&2; tail -n 20 "$tmpdir/rebuild.log" >&2; exit 1; }

echo "mcp-loop: ok"
