#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# holbuild mcp serve: JSON-RPC over standard input and output, with a real HOL
# worker behind each session. Needs a HOL toolchain for the pinned revision
# (HOLBUILD_TEST_HOL_REV, and a cache with it under HOLBUILD_TEST_GLOBAL_CACHE).

tmpdir=$(make_temp_dir)
cleanup() {
  for pid in $(leftovers); do kill -KILL "$pid" 2>/dev/null || true; done
  rm -rf "$tmpdir"
}
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" mcpserve
cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
Theorem ADD_ZERO:
  !n. n + 0 = n
Proof
  Induct >> simp[]
QED

Theorem SECOND:
  T /\ T
Proof
  cheat
QED
val _ = export_theory();
SML

leftovers() {
  ps -axo pid=,comm=,args= |
    awk -v s="mcp_worker/bootstrap.sml" 'index($0, s) && ($2 == "poly" || $2 == "holbuild") { print $1 }'
}

(cd "$project" && "$HOLBUILD_BIN" build -j2 > "$tmpdir/build.log" 2>&1) || {
  echo "the scratch project did not build" >&2; tail -n 20 "$tmpdir/build.log" >&2; exit 1; }

# The script of the session: the answers are read in the order they arrive.
answers=$tmpdir/answers.jsonl
request() { printf '%s\n' "$1"; }

(
  cd "$project" || exit 1
  request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
  request '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  request '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
  request '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hol_project_status","arguments":{}}}'
  request '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"hol_open_session","arguments":{"script":"src/AScript.sml"}}}'
  request '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"hol_goal","arguments":{"session":"ses0","theorem":"ADD_ZERO","statement":"!n. n + 0 = n"}}}'
  request '{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"hol_apply_tactic","arguments":{"session":"ses0","state":"s0","tactic":"Induct >> simp[]"}}}'
  request '{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"hol_proof_state","arguments":{"session":"ses0","state":"s1"}}}'
  request '{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"hol_prove","arguments":{"session":"ses0","state":"s1"}}}'
  request '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"hol_sync","arguments":{"session":"ses0"}}}'
  request '{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"hol_apply_tactic","arguments":{"session":"ses0","state":"s1","tactic":"no_such_tactic"}}}'
  request '{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"hol_outline","arguments":{"session":"ses0"}}}'
  request '{"jsonrpc":"2.0","id":15,"method":"tools/call","params":{"name":"hol_write_proof","arguments":{"session":"ses0","theorem":"SECOND","tactic_text":"simp[]"}}}'
  request '{"jsonrpc":"2.0","id":16,"method":"tools/call","params":{"name":"hol_write_proof","arguments":{"session":"ses0","theorem":"SECOND","tactic_text":"simp[]","expected_file_hash":"0000"}}}'
  request '{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"hol_release","arguments":{"session":"ses0"}}}'
  request '{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"hol_project_status","arguments":{}}}'
  request '{"jsonrpc":"2.0","id":13,"method":"nope"}'
) | ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve ) > "$answers" 2> "$tmpdir/serve.err"

# An answer is a JSON line whose tool result is itself JSON text, so the
# escaped quotes come back before the assertions look at it.
line() { sed -n "$1p" "$answers" | sed 's/\\"/"/g'; }
expect() {
  local n=$1 pattern=$2
  if ! line "$n" | grep -q -- "$pattern"; then
    echo "line $n lacks '$pattern': $(line "$n")" >&2
    echo "--- server stderr:" >&2; tail -n 20 "$tmpdir/serve.err" >&2
    exit 1
  fi
}

test "$(grep -c '' "$answers")" = "16" || { echo "expected 13 answers, got $(grep -c '' "$answers"):" >&2; cat "$answers" >&2; exit 1; }
expect 1 '"protocolVersion"'
expect 2 '"hol_open_session"'
expect 2 '"hol_prove"'
expect 3 '"sessions":0'
expect 4 '"session":"ses0"'
expect 4 '"theory":"ATheory"'
expect 4 '"opens":\["HolKernel","Parse","boolLib","bossLib"\]'
expect 5 '"goals":\[{"hyps":\[\],"concl":"∀n. n + 0 = n"}\]'
expect 6 '"goals":\[\]'
expect 7 '"state":"s1"'
expect 8 '"proved":true'
expect 8 '"oracles":\["DISK_THM"\]'
expect 9 '"changed":false'
expect 10 '"isError":true'
expect 10 'compile_failed'
expect 11 '"declarations":\[{"kind":"Theorem","name":"ADD_ZERO"'
expect 11 '"cheat":true'
expect 12 '"result":"verified_in_session"'
expect 12 '"hash_after"'
expect 13 '"result":"stale"'
expect 14 '"released":true'
expect 15 '"sessions":0'
expect 16 '"code":-32601'

# The end of the input ends the server and every worker of its sessions.
sleep 1
test -z "$(leftovers)" || { echo "a worker outlived the server" >&2; exit 1; }
test "$("$HOLBUILD_BIN" mcp status | tail -n 1)" = "workers=0"

echo "mcp-serve: ok"
