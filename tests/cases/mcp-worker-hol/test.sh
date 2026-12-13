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
printf '%s\n' "$lines" | sed -n 3p | grep -q 'compile_failed' || { echo "$out" >&2; exit 1; }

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

# --- nothing of the worker is left behind
sleep 1
test -z "$(leftovers)" || { echo "a worker outlived its session" >&2; ps -axo pid,command | grep -F bootstrap.sml >&2; exit 1; }
test "$("$HOLBUILD_BIN" mcp status | tail -n 1)" = "workers=0"

echo "mcp-worker-hol: ok"
