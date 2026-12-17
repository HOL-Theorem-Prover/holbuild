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
# open lines without a semicolon, as gp2-hol writes them: the next keyword ends them
cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib
open arithmeticTheory
val _ = new_theory "A";
Theorem ADD_ZERO:
  !n. n + 0 = n
Proof
  Induct >> simp[]
QED

Definition double_def:
  double n = n + n
End

Theorem SECOND:
  T /\ T
Proof
  cheat
QED
val _ = export_theory();
SML

leftovers() {
  ps -axo pid=,comm=,args= |
    awk -v s="mcp_worker/bootstrap.sml" \
        'index($0, s) && ($2 == "poly" || $2 == "holbuild") { print $1 }' |
    while IFS= read -r pid; do
      if [ "$(readlink "/proc/$pid/cwd" 2>/dev/null)" = "$project" ]; then printf '%s\n' "$pid"; fi
    done
  true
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
  # retrieval: by name, by type, by pattern; one constant; the facts around it;
  # ranked candidates for the state s0 (the goal of ADD_ZERO)
  request '{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"hol_search","arguments":{"session":"ses0","name":"ADD_ZERO"}}}'
  request '{"jsonrpc":"2.0","id":21,"method":"tools/call","params":{"name":"hol_search","arguments":{"session":"ses0","type":"num -> num","theory":"A"}}}'
  request '{"jsonrpc":"2.0","id":22,"method":"tools/call","params":{"name":"hol_search","arguments":{"session":"ses0","pattern":"x + 0 = x"}}}'
  request '{"jsonrpc":"2.0","id":23,"method":"tools/call","params":{"name":"hol_search","arguments":{"session":"ses0","name":"ADD","limit":100}}}'
  request '{"jsonrpc":"2.0","id":24,"method":"tools/call","params":{"name":"hol_search","arguments":{"session":"ses0","name":"ADD","limit":2}}}'
  request '{"jsonrpc":"2.0","id":25,"method":"tools/call","params":{"name":"hol_lookup","arguments":{"session":"ses0","constant":"double"}}}'
  request '{"jsonrpc":"2.0","id":26,"method":"tools/call","params":{"name":"hol_related","arguments":{"session":"ses0","constant":"double"}}}'
  request '{"jsonrpc":"2.0","id":27,"method":"tools/call","params":{"name":"hol_applicable","arguments":{"session":"ses0","state":"s0","limit":100}}}'
  request '{"jsonrpc":"2.0","id":28,"method":"tools/call","params":{"name":"hol_applicable","arguments":{"session":"ses0","state":"s0","limit":2}}}'
  request '{"jsonrpc":"2.0","id":29,"method":"tools/call","params":{"name":"hol_applicable","arguments":{"session":"ses0","state":"s0","limit":100}}}'
  request '{"jsonrpc":"2.0","id":30,"method":"tools/call","params":{"name":"hol_search","arguments":{"session":"ses0","name":"ADD_ZERO","pattern":"x"}}}'
  request '{"jsonrpc":"2.0","id":31,"method":"tools/call","params":{"name":"hol_lookup","arguments":{"session":"ses0","constant":"no_such_constant"}}}'
  request '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"hol_sync","arguments":{"session":"ses0"}}}'
  request '{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"hol_apply_tactic","arguments":{"session":"ses0","state":"s1","tactic":"no_such_tactic"}}}'
  request '{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"hol_outline","arguments":{"session":"ses0"}}}'
  request '{"jsonrpc":"2.0","id":15,"method":"tools/call","params":{"name":"hol_write_proof","arguments":{"session":"ses0","theorem":"SECOND","tactic_text":"simp[]"}}}'
  request '{"jsonrpc":"2.0","id":16,"method":"tools/call","params":{"name":"hol_write_proof","arguments":{"session":"ses0","theorem":"SECOND","tactic_text":"simp[]","expected_file_hash":"0000"}}}'
  # a proof text without a final newline, then a change by another hand:
  # stale until the session accepts the file with hol_sync
  request '{"jsonrpc":"2.0","id":40,"method":"tools/call","params":{"name":"hol_write_proof","arguments":{"session":"ses0","theorem":"ADD_ZERO","tactic_text":"  Induct >> simp[]"}}}'
  # the hand edit must come after the write it follows
  for _ in $(seq 1 600); do grep -qF '"id":40,' "$answers" 2>/dev/null && break; sleep 0.1; done
  printf '\n(* edited by hand *)\n' >> "$project/src/AScript.sml"
  request '{"jsonrpc":"2.0","id":41,"method":"tools/call","params":{"name":"hol_write_proof","arguments":{"session":"ses0","theorem":"SECOND","tactic_text":"simp[]"}}}'
  request '{"jsonrpc":"2.0","id":42,"method":"tools/call","params":{"name":"hol_sync","arguments":{"session":"ses0"}}}'
  request '{"jsonrpc":"2.0","id":43,"method":"tools/call","params":{"name":"hol_write_proof","arguments":{"session":"ses0","theorem":"SECOND","tactic_text":"simp[]"}}}'
  request '{"jsonrpc":"2.0","id":44,"method":"tools/call","params":{"name":"hol_outline","arguments":{"session":"ses0"}}}'
  request '{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"hol_release","arguments":{"session":"ses0"}}}'
  request '{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"hol_project_status","arguments":{}}}'
  request '{"jsonrpc":"2.0","id":13,"method":"nope"}'
) | ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve --set tools=file,search,build,session ) > "$answers" 2> "$tmpdir/serve.err"

# An answer is a JSON line whose tool result is itself JSON text, so the
# escaped quotes come back before the assertions look at it.
line() { grep -F "\"id\":$1," "$answers" | head -n 1 | sed 's/\\"/"/g'; }
expect() {
  local n=$1 pattern=$2
  if ! line "$n" | grep -q -- "$pattern"; then
    echo "line $n lacks '$pattern': $(line "$n")" >&2
    echo "--- server stderr:" >&2; tail -n 20 "$tmpdir/serve.err" >&2
    exit 1
  fi
}

test "$(grep -c '' "$answers")" = "33" || { echo "expected 33 answers, got $(grep -c '' "$answers"):" >&2; cat "$answers" >&2; exit 1; }
expect 1 '"protocolVersion"'
expect 2 '"hol_open_session"'
expect 2 '"hol_prove"'
# a client sees only the tools that are listed: every tool that can be called is
for listed in hol_project_status hol_open_session hol_goal hol_proof_state hol_apply_tactic hol_prove \
              hol_outline hol_write_proof hol_search hol_lookup hol_related hol_applicable \
              hol_build hol_wait hol_sync hol_release; do
  expect 2 "\"name\":\"$listed\""
done
expect 3 '"sessions":0'
expect 4 '"session":"ses0"'
expect 4 '"theory":"ATheory"'
expect 4 '"opens":\["HolKernel","Parse","boolLib","bossLib","arithmeticTheory"\]'
expect 5 '"goals":\[{"hyps":\[\],"concl":"∀n. n + 0 = n"}\]'
expect 6 '"goals":\[\]'
expect 7 '"state":"s1"'
expect 8 '"proved":true'
expect 8 '"oracles":\["DISK_THM"\]'
expect 9 '"changed":false'
expect 10 '"isError":true'
expect 10 'compile_failed'
expect 14 '"declarations":\[{"kind":"Theorem","name":"ADD_ZERO"'
expect 14 '"cheat":true'
expect 15 '"result":"verified_in_session"'
expect 15 '"hash_after"'
expect 16 '"result":"stale"'
expect 40 '"result":"verified_in_session"'
expect 41 '"result":"stale"'
expect 41 'hol_sync'
expect 42 '"changed":true'
expect 42 '"accepted":true'
expect 43 '"result":"verified_in_session"'
expect 44 '"name":"SECOND"'
grep -q '^QED' "$project/src/AScript.sml" && ! grep -q '\]QED' "$project/src/AScript.sml" || {
  echo "a written body ran into QED" >&2; cat "$project/src/AScript.sml" >&2; exit 1; }
expect 11 '"released":true'
expect 12 '"sessions":0'
expect 13 '"code":-32601'

# retrieval tools
expect 20 '"total":1'
expect 20 '"name":"ADD_ZERO","theory":"A","kind":"theorem"'
# by type, the name unknown: the constant of that type
expect 21 '"name":"double","theory":"A","kind":"defined","type":":num -> num"'
# by pattern: a theorem the query did not name, where the pattern is its whole conclusion
expect 22 '"name":"ADD_ZERO","theory":"A",[^}]*},"at":"conclusion"'
expect 22 '"name":"ADD_0","theory":"arithmetic"'
# a Definition: its definition, its kind, and its equations
expect 25 '"name":"double","theory":"A","kind":"defined"'
expect 25 '"definition":{"name":"double_def","theory":"A","kind":"definition","statement":"∀n. double n = n + n"'
expect 25 '"equations":\["double n = n + n"\]'
expect 26 '"theorems":\[{"name":"double_def","theory":"A"'
# ranked candidates: the rule is named, and the library rewrite is among them
expect 27 '"ranked_by":"'
expect 27 '"name":"ADD_0","theory":"arithmetic"'
expect 27 '"at":"'
expect 30 '"isError":true'
expect 31 '"isError":true'
expect 31 'not_found'
# a limit of 2 gives exactly the first two of the unlimited answer, and says so
names() { line "$1" | grep -o '{"name":"[^"]*","theory":"[^"]*","kind"' | sed 's/{"name":"\([^"]*\)","theory":"\([^"]*\)".*/\2 \1/'; }
for pair in "23 24" "27 28"; do
  set -- $pair
  expect "$2" '"truncated":true'
  test "$(names "$2" | wc -l | tr -d ' ')" = "2" || { echo "a limit of 2 on $2 gave $(names "$2" | wc -l) results" >&2; exit 1; }
  test "$(names "$1" | head -n 2)" = "$(names "$2")" || { echo "reply $2 is not the head of reply $1" >&2; exit 1; }
done
# search results are ordered by theory, then name
test "$(names 23)" = "$(names 23 | LC_ALL=C sort)" || { echo "search results are not ordered" >&2; exit 1; }
# the same query twice: the same bytes
test "$(line 27 | sed 's/"id":27,//')" = "$(line 29 | sed 's/"id":29,//')" || { echo "two answers to one query differ" >&2; exit 1; }

# --- defaults: the session group is off, so its tools are not listed and a
#     call to one is an error that says which group and where it was turned off.
group_answers=$tmpdir/groups.jsonl
(
  request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
  request '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
  request '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hol_apply_tactic","arguments":{"session":"ses0","state":"s0","tactic":"simp[]"}}}'
) | ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve ) > "$group_answers" 2> "$tmpdir/groups.err"
answers=$group_answers
expect 2 '"name":"hol_search"'
for hidden in hol_open_session hol_goal hol_proof_state hol_apply_tactic hol_prove hol_release; do
  if line 2 | grep -q "\"name\":\"$hidden\""; then
    echo "$hidden is listed while the session group is off: $(line 2)" >&2
    exit 1
  fi
done
expect 3 '"isError":true'
expect 3 'tool_disabled: session is off (default)'
test "$(grep -c '' "$group_answers")" = "3" || { echo "expected 3 answers, got $(grep -c '' "$group_answers"):" >&2; cat "$group_answers" >&2; exit 1; }

# --- a theory with no checkpoint: the worker starts from the HOL base state,
#     where nothing the script opens is loaded, and loads the script's scope itself.
bare=$tmpdir/bare
write_simple_project "$bare" mcpbare
cat > "$bare/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib
open finite_mapTheory
val _ = new_theory "B";
Theorem FUPDATE_SAME:
  !f k v. (f |+ (k, v)) ' k = v
Proof
  simp[FAPPLY_FUPDATE]
QED
val _ = export_theory();
SML
(cd "$bare" && "$HOLBUILD_BIN" build --skip-checkpoints -j2 > "$tmpdir/bare-build.log" 2>&1) || {
  echo "the project without checkpoints did not build" >&2; tail -n 20 "$tmpdir/bare-build.log" >&2; exit 1; }
answers=$tmpdir/bare-answers.jsonl
(
  request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
  request '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_open_session","arguments":{"script":"src/BScript.sml"}}}'
  request '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hol_search","arguments":{"session":"ses0","name":"FUPDATE_SAME"}}}'
  request '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"hol_goal","arguments":{"session":"ses0","theorem":"X","statement":"!f k v. (f |+ (k, v)) '"'"' k = v"}}}'
  request '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"hol_apply_tactic","arguments":{"session":"ses0","state":"s0","tactic":"simp[FAPPLY_FUPDATE]"}}}'
) | ( cd "$bare" && exec "$HOLBUILD_BIN" mcp serve --set tools=file,search,build,session ) > "$answers" 2> "$tmpdir/serve.err"
expect 2 '"session":"ses0"'
expect 2 '"opens":\["HolKernel","Parse","boolLib","bossLib","finite_mapTheory"\]'
expect 3 '"name":"FUPDATE_SAME","theory":"B","kind":"theorem"'
expect 5 '"goals":\[\]'

# The end of the input ends the server and every worker of its sessions.
sleep 1
test -z "$(leftovers)" || { echo "a worker outlived the server" >&2; exit 1; }
test "$("$HOLBUILD_BIN" mcp status | tail -n 1)" = "workers=0"

echo "mcp-serve: ok"
