#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# Structured proof constructs in the file tools: every construct that produces
# a non-trivial proof-IR node (THEN1, by, suffices_by, >>, \\, TRY, rpt, >|
# cases, FIRST/ORELSE choice) builds, checks proved, reports per-step timings,
# and exposes focused sub-proof states without leaking sibling goals.

tmpdir=$(make_temp_dir)
cleanup() {
  for pid in $(leftovers); do kill -KILL "$pid" 2>/dev/null || true; done
  rm -rf "$tmpdir"
}
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" mcpstructured
script=$project/src/SScript.sml

leftovers() {
  ps -axo pid=,comm=,args= |
    awk -v s="mcp_worker/bootstrap.sml" 'index($0, s) && ($2 == "poly" || $2 == "holbuild") { print $1 }'
}

cat > "$script" <<'SML'
open HolKernel Parse boolLib bossLib
open arithmeticTheory
val _ = new_theory "S";

Theorem S_THEN1:
  (!n:num. n + 0 = n) /\ T
Proof
  conj_tac THEN1
  (Induct >>
   simp[]) THEN1
  simp[]
QED

Theorem S_SUFF:
  !n:num. n + 0 = n
Proof
  `(!n. n + 0 = n) /\ T` suffices_by simp[] >>
  conj_tac THEN1
  (Induct >> simp[]) THEN1
  simp[]
QED

Theorem S_BY:
  T /\ (!n:num. n + 0 = n)
Proof
  conj_tac THEN1 simp[] >>
  `!n:num. n + 0 = n` by (Induct >> simp[]) >>
  simp[]
QED

Theorem S_RPT:
  T /\ T /\ T
Proof
  rpt (conj_tac) >> simp[]
QED

Theorem S_TRY:
  T
Proof
  TRY (conj_tac) >> simp[]
QED

Theorem S_CASES:
  !n:num. n = 0 \/ n <> 0
Proof
  Cases_on `n` >|
  [simp[],
   simp[]]
QED

Theorem S_CHOICE:
  T
Proof
  FIRST [conj_tac, simp[]]
QED

Theorem S_ORELSE:
  T
Proof
  (conj_tac ORELSE simp[])
QED

Theorem S_ALIAS:
  !n:num. n + 0 = n
Proof
  Induct \\ simp[]
QED

val _ = export_theory();
SML

(cd "$project" && "$HOLBUILD_BIN" build -j2 > "$tmpdir/build.log" 2>&1) || {
  echo "the scratch project did not build" >&2; tail -n 20 "$tmpdir/build.log" >&2; exit 1; }

# Confirm the script really produces the structured plan nodes the assertions
# rely on (cases, choice, try, each, by-subgoal, select).
for th in S_THEN1 S_SUFF S_BY S_TRY S_CASES S_CHOICE S_ORELSE; do
  (cd "$project" && "$HOLBUILD_BIN" execution-plan "STheory:$th") > "$tmpdir/$th.plan" 2>&1 || {
    echo "execution-plan STheory:$th failed" >&2; cat "$tmpdir/$th.plan" >&2; exit 1; }
done
grep -q "select first solve" "$tmpdir/S_THEN1.plan" || { cat "$tmpdir/S_THEN1.plan" >&2; exit 1; }
grep -q "suffices\|qsuff_tac" "$tmpdir/S_SUFF.plan" || { cat "$tmpdir/S_SUFF.plan" >&2; exit 1; }
grep -q "each" "$tmpdir/S_BY.plan" || { cat "$tmpdir/S_BY.plan" >&2; exit 1; }
grep -q "by-subgoal" "$tmpdir/S_BY.plan" || { cat "$tmpdir/S_BY.plan" >&2; exit 1; }
grep -q "try" "$tmpdir/S_TRY.plan" || { cat "$tmpdir/S_TRY.plan" >&2; exit 1; }
grep -q "cases" "$tmpdir/S_CASES.plan" || { cat "$tmpdir/S_CASES.plan" >&2; exit 1; }
grep -q "choice" "$tmpdir/S_CHOICE.plan" || { cat "$tmpdir/S_CHOICE.plan" >&2; exit 1; }
grep -q "choice" "$tmpdir/S_ORELSE.plan" || { cat "$tmpdir/S_ORELSE.plan" >&2; exit 1; }

then1_inner_line=$(awk '/^Theorem S_THEN1:/{t=NR} t && /simp\[\]\)/{print NR; exit}' "$script")
cases_second_line=$(awk '/^Theorem S_CASES:/{t=NR} t && /^   simp\[\]\]/{print NR; exit}' "$script")
try_switch_line=$(awk '/^Theorem S_THEN1:/{t=NR} t && /simp\[\]\)/{print NR; exit}' "$script")
test -n "$then1_inner_line" && test -n "$cases_second_line" && test -n "$try_switch_line" || {
  echo "could not find test positions in the script" >&2; cat -n "$script" >&2; exit 1; }

sha_before=$(sha256sum "$script" | cut -d' ' -f1)

answers=$tmpdir/answers.jsonl
request() { printf '%s\n' "$1"; }

theorems=(S_THEN1 S_SUFF S_BY S_RPT S_TRY S_CASES S_CHOICE S_ORELSE S_ALIAS)
(
  cd "$project" || exit 1
  request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
  request '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  id=2
  request '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_file_status","arguments":{"file":"src/SScript.sml"}}}'
  id=3
  for th in "${theorems[@]}"; do
    request "{\"jsonrpc\":\"2.0\",\"id\":$id,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_check\",\"arguments\":{\"file\":\"src/SScript.sml\",\"theorem\":\"$th\"}}}"
    id=$((id + 1))
  done
  # S_THEN1: before the leaf simp[] after Induct, inside the first THEN1
  # branch: sees the Induct subgoals, not the sibling tail goal T.
  request "{\"jsonrpc\":\"2.0\",\"id\":$id,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_state_at\",\"arguments\":{\"file\":\"src/SScript.sml\",\"line\":$then1_inner_line,\"all_goals\":true}}}"
  id=$((id + 1))
  # S_CASES: second >| case (SUC n), not the base case 0.
  request "{\"jsonrpc\":\"2.0\",\"id\":$id,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_state_at\",\"arguments\":{\"file\":\"src/SScript.sml\",\"line\":$cases_second_line,\"all_goals\":true}}}"
  id=$((id + 1))
  # hol_try inside the structured S_THEN1 sub-proof.
  request "{\"jsonrpc\":\"2.0\",\"id\":$id,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_try\",\"arguments\":{\"file\":\"src/SScript.sml\",\"line\":$try_switch_line,\"tactics\":[\"simp[]\",\"conj_tac\"]}}}"
  id=$((id + 1))
  request "{\"jsonrpc\":\"2.0\",\"id\":$id,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_file_status\",\"arguments\":{\"file\":\"src/SScript.sml\"}}}"
  last=$id
  for _ in $(seq 1 600); do grep -qF "\"id\":$last," "$answers" 2>/dev/null && break; sleep 0.1; done
  for probe in $(seq 2 "$last"); do
    if grep -F "\"id\":$probe," "$answers" | grep -q '"isError":true'; then
      echo "file tool call $probe failed" >&2; exit 1
    fi
  done
) | ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve --set tools=file,search,build,session ) > "$answers" 2> "$tmpdir/serve.err"

sha_after=$(sha256sum "$script" | cut -d' ' -f1)
test "$sha_before" = "$sha_after" || { echo "file tools modified the script" >&2; exit 1; }

if ! python3 - "$answers" <<'PY'
import json, sys

answers = {}
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if "id" in obj:
        answers[str(obj["id"])] = obj

def result_json(rid):
    res = answers[rid]["result"]
    assert not res.get("isError"), (rid, res)
    return json.loads(res["content"][0]["text"])

def require_common(a):
    for key in ("file_hash", "start", "text_hash"):
        assert key in a, (key, a)
    assert isinstance(a["file_hash"], str) and a["file_hash"], a
    assert isinstance(a["text_hash"], str) and a["text_hash"], a
    return a

def statuses(a):
    out = {}
    for item in a["theorems"]:
        assert isinstance(item, dict), item
        name = item.get("name", item.get("theorem"))
        assert name and "status" in item, item
        out[name] = item["status"]
    return out

def concls(value):
    out = []
    if isinstance(value, dict):
        for k, v in value.items():
            if k == "concl" and isinstance(v, str):
                out.append(v)
            else:
                out.extend(concls(v))
    elif isinstance(value, list):
        for v in value:
            out.extend(concls(v))
    return out

names = ["S_THEN1", "S_SUFF", "S_BY", "S_RPT", "S_TRY",
         "S_CASES", "S_CHOICE", "S_ORELSE", "S_ALIAS"]

# Before checks every theorem is not_checked.
a = require_common(result_json("2"))
assert statuses(a) == {name: "not_checked" for name in names}, statuses(a)

# Every structured theorem checks proved with non-empty per_step and ms.
for i, name in enumerate(names, start=3):
    a = require_common(result_json(str(i)))
    assert a["status"] == "proved", (name, a)
    ps = a["per_step"]
    assert isinstance(ps, list) and ps, (name, ps)
    assert all(isinstance(s, dict) and isinstance(s.get("ms"), (int, float))
               for s in ps), (name, ps)

sid = 3 + len(names)
try_id = str(sid + 2)

# First structured sub-proof state: S_THEN1 inside the first THEN1 branch.
# The base case 0 + 0 = 0 is present; the sibling tail goal T is not.
a = require_common(result_json(str(sid)))
cs = concls(a)
assert any("0 + 0 = 0" in c for c in cs), cs
assert not any(c.strip() == "T" for c in cs), cs
assert a.get("theorem", a.get("theorem_name")) == "S_THEN1", a

# Second structured sub-proof state: S_CASES second branch (SUC n).
a = require_common(result_json(str(sid + 1)))
cs = concls(a)
assert any("SUC n" in c for c in cs), cs
assert not any("0 + 0 = 0" in c for c in cs), cs
assert a.get("theorem", a.get("theorem_name")) == "S_CASES", a

# hol_try inside the structured S_THEN1 sub-proof.
a = require_common(result_json(try_id))
results = a["results"]
assert len(results) == 2, results
assert [r.get("tactic") for r in results] == ["simp[]", "conj_tac"], results
assert [r.get("result") for r in results] == ["closed", "failed"], results
for r in results:
    for key in ("tactic", "result", "goals", "error", "ms"):
        assert key in r, (key, r)

# hol_file_status now lists every theorem proved.
a = require_common(result_json(str(sid + 3)))
assert statuses(a) == {name: "proved" for name in names}, statuses(a)
PY
then
  echo "assertion failed" >&2
  echo "--- server stderr:" >&2; tail -n 20 "$tmpdir/serve.err" >&2
  echo "--- answers:" >&2; cat "$answers" >&2
  exit 1
fi

echo "mcp-file-tools-structured: ok"
