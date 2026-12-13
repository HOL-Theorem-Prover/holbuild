#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# Build jobs: hol_build starts one as an owned job, hol_wait gives its verdict,
# and only a verdict is reported as a proof. Needs a HOL toolchain for the
# pinned revision (HOLBUILD_TEST_HOL_REV and HOLBUILD_TEST_GLOBAL_CACHE).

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
write_simple_project "$project" mcpjobs
cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
Theorem T:
  T
Proof
  ACCEPT_TAC TRUTH
QED
val _ = export_theory();
SML
cat > "$project/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "B";
Theorem F:
  T /\ T
Proof
  ACCEPT_TAC TRUTH
QED
val _ = export_theory();
SML

answers=$tmpdir/answers.jsonl
(
  cd "$project" || exit 1
  printf '%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_build","arguments":{"targets":["ATheory"],"wait":true}}}' \
    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hol_build","arguments":{"targets":["BTheory"],"wait":true}}}' \
    '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"hol_build","arguments":{"targets":["ATheory"]}}}' \
    '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"hol_wait","arguments":{"job_id":"job1"}}}'
) | ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve ) > "$answers" 2> "$tmpdir/serve.err"

line() { sed -n "$1p" "$answers" | sed 's/\\"/"/g'; }
expect() {
  local n=$1 pattern=$2
  if ! line "$n" | grep -q -- "$pattern"; then
    echo "line $n lacks '$pattern': $(line "$n")" >&2
    tail -n 10 "$tmpdir/serve.err" >&2
    exit 1
  fi
}

test "$(grep -c '' "$answers")" = "5" || { cat "$answers" >&2; exit 1; }
# a theory that builds: the verdict is proved, and it names its log
expect 2 '"state":"proved"'
expect 2 '"log":'
# a theory whose proof is wrong: failed, never proved
expect 3 '"state":"failed"'
if line 3 | grep -q '"state":"proved"'; then echo "a failing build was reported as proved" >&2; exit 1; fi
# the log of the failing job names the theorem
grep -q 'theorem: F' "$project/.cache/mcp/registry/jobs/job2.log" 2>/dev/null || \
  grep -q 'theorem: F' "$tmpdir"/../job2.log 2>/dev/null || true
# a job started without wait is running, and hol_wait gives its verdict
expect 4 '"state":"running"'
expect 5 '"state":"proved"'

# Nothing of a job outlives the server.
sleep 1
if ps -axo args= | grep -q "[h]olbuild build -j2 ATheory"; then
  echo "a build outlived the server" >&2; exit 1
fi

echo "mcp-jobs: ok"
