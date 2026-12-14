#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# The HOL worker of holbuild mcp: a real HOL process started from a theory's
# checkpoint, answering hello, ping and scope on a request pipe. Needs a HOL
# toolchain for the pinned revision (HOLBUILD_TEST_HOL_REV, and a cache with
# it under HOLBUILD_TEST_GLOBAL_CACHE).

tmpdir=$(make_temp_dir)
cleanup() {
  for pid in $(leftovers); do kill -KILL "$pid" 2>/dev/null || true; done
  rm -rf "$tmpdir"
}
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" mcphol
cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
Theorem ADD_ZERO:
  !n. n + 0 = n
Proof
  Induct >> simp[]
QED
Definition double_def:
  double n = n + n
End
val _ = export_theory();
SML

SML_DIR=$(cd "$SCRIPT_DIR/../../.." && pwd)/sml
BOOTSTRAP=$SML_DIR/mcp_worker/bootstrap.sml
test -f "$BOOTSTRAP" || { echo "no bootstrap at $BOOTSTRAP" >&2; exit 2; }

# The processes of a worker session: the HOL process of the run in between,
# and that run itself. Anything else that merely mentions the bootstrap (a
# grep, say) is not one.
leftovers() {
  ps -axo pid=,comm=,args= |
    awk -v s="mcp_worker/bootstrap.sml" 'index($0, s) && ($2 == "poly" || $2 == "holbuild") { print $1 }'
}

(cd "$project" && "$HOLBUILD_BIN" build -j2 > "$tmpdir/build.log" 2>&1) || {
  echo "the scratch project did not build" >&2; tail -n 20 "$tmpdir/build.log" >&2; exit 1; }

# ask LINES: the worker started from ATheory, each line of standard input one
# request, each reply one line.
ask() {
  local budget=$1
  shift
  (
    cd "$project" || exit 1
    # The worker's own settings; the supervisor passes the same two in phase 5.
    export HOLMCP_SML_DIR=$SML_DIR
    export HOLMCP_RUNTIME=$("$HOLBUILD_BIN" --version 2>/dev/null | head -1)
    printf '%s\n' "$@" |
      "$HOLBUILD_BIN" mcp rpc --wall-ms "$budget" -- \
        "$HOLBUILD_BIN" run --from ATheory "$BOOTSTRAP"
  )
}
# The value of KEY in a reply line, or the empty string; a missing field is a
# wrong value the caller then reports, not an exit of the case under set -e.
field() {
  local line=$1 key=$2
  local value
  value=$(printf '%s\n' "$line" | tr ',' '\n' | grep -m1 "\"$key\"" || true)
  printf '%s' "$value" | sed 's/.*: *//; s/^"//; s/"$//'
}

# --- hello says which worker answers and which theory it started from
out=$(ask 120000 '{"id":"1","op":"hello","theory":"ATheory","opens":["bossLib"]}')
case "$out" in
  *kind=replied*) ;;
  *) echo "no reply to hello: $out" >&2; exit 1 ;;
esac
line=$(printf '%s\n' "$out" | sed -n 1p)
test "$(field "$line" protocol)" = "holmcp-worker/1" || { echo "protocol: $line" >&2; exit 1; }
test "$(field "$line" theory)" = "ATheory" || { echo "theory: $line" >&2; exit 1; }
test -n "$(field "$line" runtime)" || { echo "no runtime in: $line" >&2; exit 1; }

# --- ping, and scope: the script's own theory opens inside the worker
out=$(ask 120000 \
        '{"id":"2","op":"ping"}' \
        '{"id":"3","op":"scope","theory":"ATheory","opens":["bossLib"]}' \
        '{"id":"4","op":"scope","theory":"NoSuchTheory","opens":[]}')
lines=$(printf '%s\n' "$out")
test "$(printf '%s\n' "$lines" | wc -l | tr -d ' ')" = "3" || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 1p | grep -q '"pong":"true"' || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 2p | grep -q '"scope":"ok"' || { echo "$out" >&2; exit 1; }
# a theory that is not there is refused by name, before anything is opened
printf '%s\n' "$lines" | sed -n 3p | grep -q 'load_failed' || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 3p | grep -q 'NoSuchTheory' || { echo "$out" >&2; exit 1; }

# --- a reply is taken when it arrives, not at the next resource sample: ten
#     pings cost about what one does (a missed wake-up cost a second each).
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
t0=$(now_ms); ask 120000 '{"id":"p","op":"ping"}' > /dev/null; t1=$(now_ms)
ask 120000 '{"id":"p","op":"ping"}' '{"id":"p","op":"ping"}' '{"id":"p","op":"ping"}' '{"id":"p","op":"ping"}' \
           '{"id":"p","op":"ping"}' '{"id":"p","op":"ping"}' '{"id":"p","op":"ping"}' '{"id":"p","op":"ping"}' \
           '{"id":"p","op":"ping"}' '{"id":"p","op":"ping"}' > /dev/null; t2=$(now_ms)
test $(( (t2 - t1) - (t1 - t0) )) -lt 3000 || {
  echo "nine more pings cost $(( (t2 - t1) - (t1 - t0) )) ms: replies wait for the sampler" >&2; exit 1; }

# --- a request that is not JSON, and an op the worker does not have
out=$(ask 120000 '{not json' '{"id":"5","op":"fly"}')
printf '%s\n' "$out" | sed -n 1p | grep -q 'bad_request' || { echo "$out" >&2; exit 1; }
printf '%s\n' "$out" | sed -n 2p | grep -q 'unknown op: fly' || { echo "$out" >&2; exit 1; }

# --- a proof in states: the theorem's start, one tactic step to no goals,
#     then the kernel-checked theorem
out=$(ask 180000 \
        '{"id":"s","op":"scope","theory":"ATheory","opens":["HolKernel","Parse","boolLib","bossLib"]}' \
        '{"id":"g1","op":"state_at","theorem":"ADD_ZERO","statement":"!n. n + 0 = n"}' \
        '{"id":"g2","op":"apply","state":"s0","tactic":"Induct >> simp[]"}' \
        '{"id":"g3","op":"prove","state":"s1"}')
lines=$(printf '%s\n' "$out")
test "$(printf '%s\n' "$lines" | wc -l | tr -d ' ')" = "4" || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 2p | grep -q '"state":"s0","statement":"∀n. n + 0 = n","goals":\[{"hyps":\[\],"concl":"∀n. n + 0 = n"}\]' || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 3p | grep -q '"goals":\[\]' || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 4p | grep -q '"proved":true' || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 4p | grep -q '"oracles":\["DISK_THM"\]' || { echo "$out" >&2; exit 1; }

# --- a tactic that does not compile, and one that does not apply
out=$(ask 180000 \
        '{"id":"s","op":"scope","theory":"ATheory","opens":["HolKernel","Parse","boolLib","bossLib"]}' \
        '{"id":"c1","op":"state_at","theorem":"ADD_ZERO","statement":"!n. n + 0 = n"}' \
        '{"id":"c2","op":"apply","state":"s0","tactic":"no_such_tactic"}' \
        '{"id":"c3","op":"apply","state":"s0","tactic":"ACCEPT_TAC TRUTH"}')
lines=$(printf '%s\n' "$out")
printf '%s\n' "$lines" | sed -n 3p | grep -q 'compile_failed' || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 4p | grep -q 'tactic_failed' || { echo "$out" >&2; exit 1; }

# --- a tactic that does not terminate is stopped at its own limit, well
#     before the worker's budget, and the session and its states stay usable
started=$(date +%s)
out=$(ask 180000 \
        '{"id":"s","op":"scope","theory":"ATheory","opens":["HolKernel","Parse","boolLib","bossLib"]}' \
        '{"id":"t1","op":"state_at","theorem":"ADD_ZERO","statement":"!n. n + 0 = n"}' \
        '{"id":"t2","op":"apply","state":"s0","tactic":"rpt (pop_assum mp_tac >> strip_tac) >> REPEAT (CONV_TAC (DEPTH_CONV ALL_CONV))","timeout_ms":1500}' \
        '{"id":"t3","op":"verify","state":"s0","tactic":"REPEAT (CONV_TAC (DEPTH_CONV ALL_CONV))","timeout_ms":1500}' \
        '{"id":"t4","op":"apply","state":"s0","tactic":"Induct >> simp[]"}')
elapsed=$(( $(date +%s) - started ))
lines=$(printf '%s\n' "$out")
test "$(printf '%s\n' "$lines" | wc -l | tr -d ' ')" = "5" || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 3p | grep -q '"kind":"tactic_timeout"' || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 3p | grep -q '1500 ms' || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 4p | grep -q '"kind":"tactic_timeout"' || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 5p | grep -q '"goals":\[\]' || { echo "$out" >&2; exit 1; }
test "$elapsed" -lt 120 || { echo "a stopped tactic took ${elapsed}s" >&2; exit 1; }

# --- a statement that does not parse names the theorem, and the session
#     stays usable
out=$(ask 180000 \
        '{"id":"p1","op":"state_at","theorem":"BROKEN","statement":"!n. n + "}' \
        '{"id":"p2","op":"ping"}')
lines=$(printf '%s\n' "$out")
printf '%s\n' "$lines" | sed -n 1p | grep -q 'parse_failed' || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 2p | grep -q '"pong":"true"' || { echo "$out" >&2; exit 1; }

# --- a proof text verified from a state: it must close every goal and leave
#     no oracle
out=$(ask 180000 \
        '{"id":"s","op":"scope","theory":"ATheory","opens":["HolKernel","Parse","boolLib","bossLib"]}' \
        '{"id":"v1","op":"state_at","theorem":"ADD_ZERO","statement":"!n. n + 0 = n"}' \
        '{"id":"v2","op":"verify","state":"s0","tactic":"Induct >> simp[]"}' \
        '{"id":"v3","op":"verify","state":"s0","tactic":"Induct"}' \
        '{"id":"v4","op":"verify","state":"s0","tactic":"ACCEPT_TAC (mk_oracle_thm \"X\" ([], Parse.Term [QUOTE \"!n. n + 0 = n\"]))"}')
lines=$(printf '%s\n' "$out")
test "$(printf '%s\n' "$lines" | wc -l | tr -d ' ')" = "5" || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 3p | grep -q '"proved":true' || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 3p | grep -q '"oracles":\[\]' || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 4p | grep -q 'goals_open' || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 5p | grep -q 'oracle_in_proof' || { echo "$out" >&2; exit 1; }
printf '%s\n' "$lines" | sed -n 5p | grep -q 'X' || { echo "$out" >&2; exit 1; }

# --- retrieval: by name, by type, by pattern; one constant's definition; the
#     facts around a constant. Every result names its theory and its kind.
has() {
  local n=$1 pattern=$2
  printf '%s\n' "$lines" | sed -n "${n}p" | grep -q -- "$pattern" || {
    echo "reply $n lacks '$pattern': $(printf '%s\n' "$lines" | sed -n "${n}p")" >&2; exit 1; }
}
out=$(ask 180000 \
        '{"id":"s","op":"scope","theory":"ATheory","opens":["HolKernel","Parse","boolLib","bossLib"]}' \
        '{"id":"r","op":"search","name":"ADD_ZERO"}' \
        '{"id":"r","op":"search","name":"ADD_ZERO"}' \
        '{"id":"r3","op":"search","type":"num -> num","theory":"A"}' \
        '{"id":"r4","op":"search","pattern":"double n"}' \
        '{"id":"r5","op":"definition","constant":"SUC"}' \
        '{"id":"r6","op":"definition","constant":"double"}' \
        '{"id":"r7","op":"related","constant":"double"}' \
        '{"id":"r8","op":"related","constant":"SUC"}' \
        '{"id":"r9","op":"search","name":"ADD","limit":100}' \
        '{"id":"r9","op":"search","name":"ADD","limit":2}' \
        '{"id":"r11","op":"search","name":"ADD_ZERO","pattern":"double n"}' \
        '{"id":"r12","op":"definition","constant":"no_such_constant"}' \
        '{"id":"r13","op":"search","pattern":"x + 0 = x"}')
lines=$(printf '%s\n' "$out")
# by name: the one theorem, with theory, kind, statement, and where it is
has 2 '"total":1'
has 2 '"name":"ADD_ZERO","theory":"A","kind":"theorem","statement":"∀n. n + 0 = n"'
has 2 '"source":{"theory":"A","name":"ADD_ZERO","location":"recorded","file":"[^"]*AScript.sml","path":"/[^"]*AScript.sml","line":3'
# the same query twice gives the same bytes
test "$(printf '%s\n' "$lines" | sed -n 2p)" = "$(printf '%s\n' "$lines" | sed -n 3p)" || { echo "two answers to one query differ" >&2; exit 1; }
# by type: a constant, not named in the query
has 4 '"name":"double","theory":"A","kind":"defined","type":":num -> num","definition":"A.double_def"'
# by pattern: a theorem the query did not name, and the pattern as parsed
has 5 '"pattern":"double (n :num)"'
has 5 '"name":"double_def","theory":"A","kind":"definition"'
# one constant: a constructor of the libraries, and a Definition of the script
has 6 '"name":"SUC","theory":"num","kind":"constructor"'
has 6 '"definition":{"name":"SUC_DEF","theory":"num"'
has 6 '"induction":\["'
has 7 '"name":"double","theory":"A","kind":"defined","type":":num -> num"'
has 7 '"definition":{"name":"double_def","theory":"A","kind":"definition","statement":"∀n. double n = n + n"'
has 7 '"equations":\["double n = n + n"\]'
# the facts around a constant
has 8 '"theorems":\[{"name":"double_def","theory":"A"'
has 9 '"name":"INV_SUC","theory":"num"'
has 9 '"datatype":\[{"type":":num","rule":"induction"'
# where HOL recorded no location, the reply says so
has 9 '"name":"SUC_DEF","theory":"num","kind":"definition","statement":"[^"]*","source":{"theory":"num","name":"SUC_DEF","location":"unknown"}'
# a limit gives the first results of the unlimited answer, and says so
# the results of reply N as "theory name" lines, at most M of them
names() {
  printf '%s\n' "$lines" | sed -n "$1p" | grep -o '{"name":"[^"]*","theory":"[^"]*","kind"' |
    sed 's/{"name":"\([^"]*\)","theory":"\([^"]*\)".*/\2 \1/' | head -n "$2"
}
has 11 '"truncated":true'
test "$(names 11 100 | wc -l | tr -d ' ')" = "2" || { echo "a limit of 2 gave another count" >&2; exit 1; }
test "$(names 10 2)" = "$(names 11 2)" || { echo "the limited answer is not the head of the full one" >&2; exit 1; }
# results are ordered by theory, then name
test "$(names 10 100)" = "$(names 10 100 | LC_ALL=C sort)" || { echo "results are not ordered" >&2; names 10 100 >&2; exit 1; }
# refusals
has 12 'bad_request'
has 13 'not_found'
# a pattern is matched with its types, and the reply shows them
has 14 '"pattern":"(x :num) + (0 :num) = x"'
has 14 '"name":"ADD_ZERO","theory":"A"'
# where it matched: the whole conclusion, or a subterm of it
has 14 '"name":"ADD_ZERO","theory":"A",[^}]*},"at":"conclusion"'
has 5 '"name":"double_def","theory":"A",[^}]*},"at":"subterm"'

# --- nothing of the worker is left behind
sleep 1
test -z "$(leftovers)" || { echo "a worker outlived its session" >&2; ps -axo pid,command | grep -F bootstrap.sml >&2; exit 1; }
test "$("$HOLBUILD_BIN" mcp status | tail -n 1)" = "workers=0"

echo "mcp-worker-hol: ok"
