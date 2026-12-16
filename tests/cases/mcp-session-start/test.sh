#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# Where a file-tool session starts: from a saved probe point, from the
# script's prefix up to the theorem (cheating earlier failing proofs when
# allowed), or from the finished theory.  B has a failing theorem EARLY, a
# cheated theorem LATE and a proved theorem AFTER, with A as its ancestor.
# Needs a HOL toolchain for the pinned revision (HOLBUILD_TEST_HOL_REV, and
# a cache with it under HOLBUILD_TEST_GLOBAL_CACHE).

tmpdir=$(make_temp_dir)
cleanup() {
  for pid in $(leftovers); do kill -KILL "$pid" 2>/dev/null || true; done
  rm -rf "$tmpdir"
}
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" mcpsession

leftovers() {
  ps -axo pid=,comm=,args= |
    awk -v s="mcp_worker/bootstrap.sml" 'index($0, s) && ($2 == "poly" || $2 == "holbuild") { print $1 }'
}

cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";

Theorem A_THM:
  T
Proof
  simp[]
QED

val _ = export_theory();
SML

cat > "$project/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
open ATheory;
val _ = new_theory "B";

Theorem EARLY:
  T /\ T
Proof
  FAIL_TAC "early fails"
QED

Theorem LATE:
  T /\ T
Proof
  cheat
QED

Theorem AFTER:
  T /\ T
Proof
  conj_tac >> simp[]
QED

val _ = export_theory();
SML

(cd "$project" && "$HOLBUILD_BIN" build ATheory) > "$tmpdir/build-a.log" 2>&1 || {
  echo "ATheory did not build" >&2; tail -n 20 "$tmpdir/build-a.log" >&2; exit 1; }

if (cd "$project" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/build-b.log" 2>&1; then
  echo "expected BTheory to fail at EARLY" >&2; tail -n 20 "$tmpdir/build-b.log" >&2; exit 1
fi

request() { printf '%s\n' "$1"; }

# --- 1. start_from=prefix cheats EARLY and reports what the check rests on
answers1=$tmpdir/prefix.jsonl
(
  cd "$project" || exit 1
  request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
  request '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  request '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_file_status","arguments":{"file":"src/BScript.sml"}}}'
  request '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/BScript.sml","theorem":"LATE"}}}'
) | ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve --set tools=file,search,build,session --set start_from=prefix ) > "$answers1" 2> "$tmpdir/prefix.err"

if ! python3 - "$answers1" <<'PY'
import json, sys

answers = {}
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if "id" in obj:
        answers[str(obj["id"])] = obj

def result_json(rid):
    res = answers[rid]["result"]
    assert not res.get("isError"), (rid, res)
    a = json.loads(res["content"][0]["text"])
    assert isinstance(a.get("start"), dict), (rid, a)
    for key in ("kind", "cheated"):
        assert key in a["start"], (rid, key, a["start"])
    assert isinstance(a["start"]["cheated"], list), (rid, a["start"])
    return a

result_json("2")
a = result_json("3")
assert a["start"]["kind"] == "prefix", a
assert a["start"]["cheated"] == ["EARLY"], a
assert a["status"] == "has_cheat", a
assert a.get("rests_on") == ["EARLY"], a
PY
then
  echo "prefix start assertion failed" >&2
  echo "--- server stderr:" >&2; tail -n 20 "$tmpdir/prefix.err" >&2
  echo "--- answers:" >&2; cat "$answers1" >&2
  exit 1
fi

# --- 2. with prefix_cheat_failed=false, EARLY stops the prefix with no_start
answers2=$tmpdir/prefix-nocheat.jsonl
(
  cd "$project" || exit 1
  request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
  request '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  request '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/BScript.sml","theorem":"LATE"}}}'
) | ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve --set tools=file,search,build,session --set start_from=prefix --set prefix_cheat_failed=false ) > "$answers2" 2> "$tmpdir/prefix-nocheat.err"

if ! python3 - "$answers2" <<'PY'
import json, sys

answers = {}
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if "id" in obj:
        answers[str(obj["id"])] = obj
res = answers["2"]["result"]
assert res.get("isError") is True, res
text = res["content"][0]["text"]
assert "no_start" in text, text
assert "EARLY" in text, text
PY
then
  echo "prefix_cheat_failed=false assertion failed" >&2
  echo "--- server stderr:" >&2; tail -n 20 "$tmpdir/prefix-nocheat.err" >&2
  echo "--- answers:" >&2; cat "$answers2" >&2
  exit 1
fi

# --- 3. a probe build saves a point; default start uses it
# The build still fails at EARLY, so its exit status is not the assertion.
(cd "$project" && "$HOLBUILD_BIN" build --probes-may-follow BTheory) > "$tmpdir/build-probes.log" 2>&1 || true

answers3=$tmpdir/point.jsonl
(
  cd "$project" || exit 1
  request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
  request '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  request '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/BScript.sml","theorem":"LATE"}}}'
) | ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve --set tools=file,search,build,session ) > "$answers3" 2> "$tmpdir/point.err"

if ! python3 - "$answers3" <<'PY'
import json, sys

answers = {}
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if "id" in obj:
        answers[str(obj["id"])] = obj
res = answers["2"]["result"]
assert not res.get("isError"), res
a = json.loads(res["content"][0]["text"])
assert isinstance(a.get("start"), dict), a
for key in ("kind", "cheated"):
    assert key in a["start"], (key, a["start"])
assert isinstance(a["start"]["cheated"], list), a["start"]
assert a["start"]["kind"] == "point", a
PY
then
  echo "saved point start assertion failed" >&2
  echo "--- probe build log:" >&2; tail -n 20 "$tmpdir/build-probes.log" >&2
  echo "--- server stderr:" >&2; tail -n 20 "$tmpdir/point.err" >&2
  echo "--- answers:" >&2; cat "$answers3" >&2
  exit 1
fi

# --- 4. start_from=theory on the still-unbuilt B says so
answers4=$tmpdir/theory.jsonl
(
  cd "$project" || exit 1
  request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
  request '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  request '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/BScript.sml","theorem":"LATE"}}}'
) | ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve --set tools=file,search,build,session --set start_from=theory ) > "$answers4" 2> "$tmpdir/theory.err"

if ! python3 - "$answers4" <<'PY'
import json, sys

answers = {}
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if "id" in obj:
        answers[str(obj["id"])] = obj
res = answers["2"]["result"]
assert res.get("isError") is True, res
text = res["content"][0]["text"]
assert "no_start" in text, text
assert "theory B is not built" in text, text
PY
then
  echo "theory start assertion failed" >&2
  echo "--- server stderr:" >&2; tail -n 20 "$tmpdir/theory.err" >&2
  echo "--- answers:" >&2; cat "$answers4" >&2
  exit 1
fi

# --- 5. once B is fixed and built, default start is point or theory, never prefix
sed -i 's/^  FAIL_TAC "early fails"$/  conj_tac >> simp[]/' "$project/src/BScript.sml"
(cd "$project" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/build-fixed.log" 2>&1 || {
  echo "fixed BTheory did not build" >&2; tail -n 20 "$tmpdir/build-fixed.log" >&2; exit 1; }

answers5=$tmpdir/built.jsonl
(
  cd "$project" || exit 1
  request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
  request '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  request '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_file_status","arguments":{"file":"src/BScript.sml"}}}'
  request '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/BScript.sml","theorem":"AFTER"}}}'
) | ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve --set tools=file,search,build,session ) > "$answers5" 2> "$tmpdir/built.err"

if ! python3 - "$answers5" <<'PY'
import json, sys

answers = {}
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if "id" in obj:
        answers[str(obj["id"])] = obj

def result_json(rid):
    res = answers[rid]["result"]
    assert not res.get("isError"), (rid, res)
    a = json.loads(res["content"][0]["text"])
    assert isinstance(a.get("start"), dict), (rid, a)
    for key in ("kind", "cheated"):
        assert key in a["start"], (rid, key, a["start"])
    assert isinstance(a["start"]["cheated"], list), (rid, a["start"])
    return a

result_json("2")
a = result_json("3")
assert a["start"]["kind"] in ("point", "theory"), a
assert a["start"]["kind"] != "prefix", a
PY
then
  echo "built theory start assertion failed" >&2
  echo "--- server stderr:" >&2; tail -n 20 "$tmpdir/built.err" >&2
  echo "--- answers:" >&2; cat "$answers5" >&2
  exit 1
fi

echo "mcp-session-start: ok"
