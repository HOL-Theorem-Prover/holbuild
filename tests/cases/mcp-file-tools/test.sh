#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# The file tools hol_check, hol_state_at, hol_try and hol_file_status: check,
# state, replay and status of theorems read from the script itself, with the
# analyser's proof plan as the step structure and content-keyed state cache.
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
write_simple_project "$project" mcpfiletools
script=$project/src/AScript.sml

leftovers() {
  ps -axo pid=,comm=,args= |
    awk -v s="mcp_worker/bootstrap.sml" 'index($0, s) && ($2 == "poly" || $2 == "holbuild") { print $1 }'
}

# The script whose theorems the tools read. BROKEN's proof does not compile
# (no_such_rule is undeclared), so a buildable version of the same theorem
# statements is built first to make the ATheory checkpoint every worker
# starts from; then the script under test replaces it. ADD_ZERO's proof is
# flat (two steps), BROKEN fails inside the first >- branch with the goal
# still open (no_such_rule first, then simp[]), HOLE leaves a goal for cheat,
# NESTED needs the Induct sub-proof's base case at its own line, and LONG has
# a statement beyond the 200-char output budget.
cat > "$tmpdir/final.sml" <<'SML'
open HolKernel Parse boolLib bossLib
open arithmeticTheory
val _ = new_theory "A";

Theorem ADD_ZERO:
  !n. n + 0 = n
Proof
  Induct >> simp[]
QED

Theorem BROKEN:
  T /\ T
Proof
  conj_tac >-
  (no_such_rule >>
   simp[]) >-
  simp[]
QED

Theorem HOLE:
  T /\ F
Proof
  rw[] >> cheat
QED

Theorem NESTED:
  (!n. n + 0 = n) /\ T
Proof
  conj_tac >- (Induct >>
    simp[]) >-
  simp[]
QED

Theorem LONG:
  (!long_variable_name_one:num. long_variable_name_one + 0 = long_variable_name_one) /\ (!long_variable_name_two:num. long_variable_name_two + 0 = long_variable_name_two) /\ (!long_variable_name_three:num. long_variable_name_three + 0 = long_variable_name_three) /\ (!long_variable_name_four:num. long_variable_name_four + 0 = long_variable_name_four)
Proof
  cheat
QED
val _ = export_theory();
SML

cat > "$script" <<'SML'
open HolKernel Parse boolLib bossLib
open arithmeticTheory
val _ = new_theory "A";

Theorem ADD_ZERO:
  !n. n + 0 = n
Proof
  Induct >> simp[]
QED

Theorem BROKEN:
  T /\ T
Proof
  conj_tac >- simp[] >- simp[]
QED

Theorem HOLE:
  T /\ F
Proof
  rw[] >> cheat
QED

Theorem NESTED:
  (!n. n + 0 = n) /\ T
Proof
  conj_tac >- (Induct >> simp[]) >- simp[]
QED

Theorem LONG:
  (!long_variable_name_one:num. long_variable_name_one + 0 = long_variable_name_one) /\ (!long_variable_name_two:num. long_variable_name_two + 0 = long_variable_name_two) /\ (!long_variable_name_three:num. long_variable_name_three + 0 = long_variable_name_three) /\ (!long_variable_name_four:num. long_variable_name_four + 0 = long_variable_name_four)
Proof
  cheat
QED
val _ = export_theory();
SML

(cd "$project" && "$HOLBUILD_BIN" build -j2 > "$tmpdir/build.log" 2>&1) || {
  echo "the scratch project did not build" >&2; tail -n 20 "$tmpdir/build.log" >&2; exit 1; }
cp "$tmpdir/final.sml" "$script"

# The path of BROKEN's failing step, read from the execution plan the way a
# build names it: the IR path (step:<n>/select/step:<m>, selecting the leaf
# whose text is no_such_rule).
(cd "$project" && "$HOLBUILD_BIN" execution-plan ATheory:BROKEN) > "$tmpdir/broken.plan" 2>&1 || {
  echo "execution-plan ATheory:BROKEN failed" >&2; cat "$tmpdir/broken.plan" >&2; exit 1; }
broken_path=$(python3 - "$tmpdir/broken.plan" no_such_rule <<'PY'
import sys

plan_file, needle = sys.argv[1], sys.argv[2]
with open(plan_file) as f:
    lines = [line.rstrip("\n") for line in f][1:]

stack = [([], 0)]
found = None
for raw in lines:
    assert raw.startswith("  ") and raw[4] == " ", raw
    rest = raw[5:]
    depth = 0
    while rest.startswith("  "):
        depth += 1
        rest = rest[2:]
    if rest == "end":
        stack.pop()
        continue
    prefix, counter = stack[-1]
    path = prefix + ["step:%d" % counter]
    stack[-1] = (prefix, counter + 1)
    if rest.startswith("step ") or rest.startswith("list-step "):
        if needle in rest:
            found = "/".join(path)
            break
    elif rest.startswith("select "):
        stack.append((path + ["select"], 0))
    else:
        raise SystemExit("cannot map plan line: %r" % rest)
if found is None:
    raise SystemExit("no plan line with %s in %s" % (needle, plan_file))
print(found)
PY
)
test -n "$broken_path" || { echo "no failing step path from execution-plan" >&2; cat "$tmpdir/broken.plan" >&2; exit 1; }

nested_simp_line=$(awk '/^Theorem NESTED:/{t=NR} t && /simp\[\]\)/{print NR; exit}' "$script")
broken_fail_line=$(awk '/^Theorem BROKEN:/{t=NR} t && /no_such_rule/{print NR; exit}' "$script")
test -n "$nested_simp_line" && test -n "$broken_fail_line" || {
  echo "could not find test positions in the script" >&2; cat -n "$script" >&2; exit 1; }

answers=$tmpdir/answers.jsonl
request() { printf '%s\n' "$1"; }
line() { grep -F "\"id\":$1," "$answers" | head -n 1 | sed 's/\\"/"/g'; }
file_hash_of() {
  { line "$1" | grep -o '"file_hash":"[^"]*"' | head -n 1 | sed 's/.*:"//; s/"$//'; } || true
}

# Run the read-only checks, edit below ADD_ZERO (cache stays), edit above it
# (cache empty), sync the session, then change the file again before writing
# with the file_hash the check returned: the write must answer stale.
(
  cd "$project" || exit 1
  request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
  request '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  request '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_file_status","arguments":{"file":"src/AScript.sml"}}}'
  request '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hol_open_session","arguments":{"script":"src/AScript.sml"}}}'
  request '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/AScript.sml","theorem":"ADD_ZERO"}}}'
  request '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/AScript.sml","theorem":"BROKEN"}}}'
  request '{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/AScript.sml","theorem":"HOLE"}}}'
  request "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_state_at\",\"arguments\":{\"file\":\"src/AScript.sml\",\"line\":$nested_simp_line,\"all_goals\":true}}}"
  request "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_try\",\"arguments\":{\"file\":\"src/AScript.sml\",\"line\":$broken_fail_line,\"tactics\":[\"simp[]\",\"fs[]\",\"no_such_tac\"]}}}"
  request '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/AScript.sml","theorem":"NESTED"}}}'
  request '{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"hol_file_status","arguments":{"file":"src/AScript.sml"}}}'
  for _ in $(seq 1 600); do grep -qF '"id":10,' "$answers" 2>/dev/null && break; sleep 0.1; done
  for probe in 2 3 4 5 6 7 8 9 10; do
    if line "$probe" | grep -q '"isError":true'; then
      echo "file tool call $probe failed: $(line "$probe")" >&2; exit 1
    fi
  done
  sha256sum "$script" | cut -d' ' -f1 > "$tmpdir/sha-after-reads"
  printf '\n(* edited below *)\n' >> "$script"
  request '{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/AScript.sml","theorem":"ADD_ZERO"}}}'
  for _ in $(seq 1 600); do grep -qF '"id":11,' "$answers" 2>/dev/null && break; sleep 0.1; done
  sed -i 's/^val _ = new_theory "A";$/val _ = new_theory "A";\n(* edited above *)/' "$script"
  request '{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/AScript.sml","theorem":"ADD_ZERO"}}}'
  request '{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"hol_sync","arguments":{"session":"ses0"}}}'
  request '{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/AScript.sml","theorem":"ADD_ZERO"}}}'
  for _ in $(seq 1 600); do grep -qF '"id":14,' "$answers" 2>/dev/null && break; sleep 0.1; done
  h=$(file_hash_of 14)
  test -n "$h" || { echo "answer 14 carries no file_hash: $(line 14)" >&2; exit 1; }
  printf '\n(* changed after check *)\n' >> "$script"
  request "{\"jsonrpc\":\"2.0\",\"id\":15,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_write_proof\",\"arguments\":{\"session\":\"ses0\",\"theorem\":\"ADD_ZERO\",\"tactic_text\":\"Induct >> simp[]\",\"expected_file_hash\":\"$h\"}}}"
) | ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve --set tools=file,search,build,session ) > "$answers" 2> "$tmpdir/serve.err"

test "$(grep -c '' "$answers")" = "15" || {
  echo "expected 15 answers, got $(grep -c '' "$answers"):" >&2; cat "$answers" >&2
  echo "--- server stderr:" >&2; tail -n 20 "$tmpdir/serve.err" >&2; exit 1; }
sha_before=$(sha256sum "$tmpdir/final.sml" | cut -d' ' -f1)
test "$(cat "$tmpdir/sha-after-reads")" = "$sha_before" || {
  echo "hol_check/hol_state_at/hol_try changed the script" >&2; exit 1; }

# --- assertions on the main server's answers
if ! python3 - "$answers" "$broken_path" <<'PY'
import json, sys

answers_file, broken_path = sys.argv[1], sys.argv[2]
answers = {}
for raw in open(answers_file):
    obj = json.loads(raw)
    if "id" in obj:
        answers[str(obj["id"])] = obj

def result_text(rid):
    obj = answers[rid]
    assert "result" in obj, (rid, obj)
    res = obj["result"]
    assert not res.get("isError"), (rid, res)
    return res["content"][0]["text"]

def result_json(rid):
    return json.loads(result_text(rid))

def require_common(rid):
    a = result_json(rid)
    for key in ("file_hash", "start", "text_hash"):
        assert key in a, "answer %s lacks %s: %r" % (rid, key, a)
    assert isinstance(a["file_hash"], str) and a["file_hash"], a
    assert isinstance(a["text_hash"], str) and a["text_hash"], a
    return a

def statuses(a):
    arr = a["theorems"]
    out = {}
    for item in arr:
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

def has_cut(value):
    if isinstance(value, dict):
        if value.get("cut") is True:
            return True
        return any(has_cut(v) for v in value.values())
    if isinstance(value, list):
        return any(has_cut(v) for v in value)
    return False

# 1. before any check every theorem is not_checked
a = require_common("2")
st = statuses(a)
for name in ("ADD_ZERO", "BROKEN", "HOLE", "NESTED", "LONG"):
    assert st.get(name) == "not_checked", (name, st)

# session opened for the stale write below
o = result_json("3")
assert o["session"] == "ses0", o

# 2. ADD_ZERO proved, two steps each with ms
a = require_common("4")
assert a["status"] == "proved", a
assert isinstance(a["per_step"], list) and len(a["per_step"]) == 2, a["per_step"]
assert all(isinstance(s, dict) and "ms" in s for s in a["per_step"]), a["per_step"]

# 3. BROKEN failed at the plan's failing step; goals still open; error names it
a = require_common("5")
assert a["status"] == "failed", a
assert isinstance(a.get("failed"), dict), a
f = a["failed"]
assert f["path"] == broken_path, (f["path"], broken_path)
assert isinstance(f.get("goals"), list) and f["goals"], f
assert "no_such_rule" in f.get("error", ""), f
assert "no_such_rule" in f.get("text", ""), f
assert isinstance(f.get("line"), int) and f["line"] > 0, f
assert isinstance(f.get("column"), int) and f["column"] > 0, f

# 4. HOLE has exactly one cheat, with goals
a = require_common("6")
assert a["status"] == "has_cheat", a
assert isinstance(a["cheats"], list) and len(a["cheats"]) == 1, a["cheats"]
assert isinstance(a["cheats"][0].get("goals"), list) and a["cheats"][0]["goals"], a["cheats"]

# 5. hol_state_at in NESTED's first >- branch sees the Induct base case
# and only that focused branch, not the sibling tail goal T
a = require_common("7")
cs = concls(a)
assert any("0 + 0 = 0" in c for c in cs), cs
assert not any(c.strip() == "T" for c in cs), cs

# 6. hol_try at BROKEN's failing step: simp[]/fs[] close, no_such_tac fails
a = require_common("8")
results = a["results"]
assert len(results) == 3, results
assert [r.get("tactic") for r in results] == ["simp[]", "fs[]", "no_such_tac"], results
assert [r.get("result") for r in results] == ["closed", "closed", "failed"], results
for r in results:
    for key in ("tactic", "result", "goals", "error", "ms"):
        assert key in r, (key, r)

# NESTED is proved when checked (needed for the after-check statuses)
a = require_common("9")
assert a["status"] == "proved", a

# 10 (before edits). after the checks: proved, failed, has_cheat, proved; LONG
# was only positioned in, so it is still not_checked
a = require_common("10")
st = statuses(a)
assert st == {"ADD_ZERO": "proved", "BROKEN": "failed", "HOLE": "has_cheat",
              "NESTED": "proved", "LONG": "not_checked"}, st

# 7. a change below ADD_ZERO keeps both cached steps; a change above clears them
a = require_common("11")
assert a["status"] == "proved", a
assert a.get("cached_steps") == 2, a
a = require_common("12")
assert a["status"] == "proved", a
assert a.get("cached_steps") == 0, a

# session accepts the edited file
sync = result_json("13")
assert sync.get("changed") is True and sync.get("accepted") is True, sync

# 8. the file changed between hol_check and hol_write_proof with its file_hash
w = result_json("15")
assert w.get("result") == "stale", w
PY
then
  echo "assertion failed" >&2
  echo "--- server stderr:" >&2; tail -n 20 "$tmpdir/serve.err" >&2
  echo "--- answers:" >&2; cat "$answers" >&2
  exit 1
fi

# --- a goal longer than max_output_chars=200 comes back cut
cut_answers=$tmpdir/cut.jsonl
long_line=$(awk '/^Theorem LONG:/{t=NR} t && /cheat/{print NR; exit}' "$script")
test -n "$long_line" || { echo "could not find LONG's cheat line" >&2; cat -n "$script" >&2; exit 1; }
(
  cd "$project" || exit 1
  request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
  request "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_state_at\",\"arguments\":{\"file\":\"src/AScript.sml\",\"line\":$long_line,\"all_goals\":true}}}"
  request "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_state_at\",\"arguments\":{\"file\":\"src/AScript.sml\",\"line\":$long_line}}}"
) | ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve --set max_output_chars=200 --set tools=file,search,build,session ) > "$cut_answers" 2> "$tmpdir/cut.err"

if ! python3 - "$cut_answers" <<'PY'
import json, sys

answers = {}
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if "id" in obj:
        answers[str(obj["id"])] = obj
res = answers["2"]["result"]
assert not res.get("isError"), res
a = json.loads(res["content"][0]["text"])
for key in ("file_hash", "start", "text_hash"):
    assert key in a, (key, a)

def has_cut(value):
    if isinstance(value, dict):
        if value.get("cut") is True:
            return True
        return any(has_cut(v) for v in value.values())
    if isinstance(value, list):
        return any(has_cut(v) for v in value)
    return False

assert has_cut(a), a
res = answers["3"]["result"]
assert not res.get("isError"), res
b = json.loads(res["content"][0]["text"])
for key in ("file_hash", "start", "text_hash"):
    assert key in b, (key, b)
assert isinstance(b.get("count"), int) and b["count"] >= 1, b
assert has_cut(b), b
PY
then
  echo "cut assertion failed" >&2
  echo "--- server stderr:" >&2; tail -n 20 "$tmpdir/cut.err" >&2
  echo "--- answers:" >&2; cat "$cut_answers" >&2
  exit 1
fi

# --- an in-place edit of ADD_ZERO's last leaf invalidates its cache entry
add_zero_line=$(awk '/^Theorem ADD_ZERO:/{t=NR} t && /Induct >> simp\[\]/{print NR; exit}' "$script")
test -n "$add_zero_line" || { echo "could not find ADD_ZERO's Induct line" >&2; cat -n "$script" >&2; exit 1; }
edit_answers=$tmpdir/edit.jsonl
(
  cd "$project" || exit 1
  request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
  request '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  request '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/AScript.sml","theorem":"ADD_ZERO"}}}'
  for _ in $(seq 1 600); do grep -qF '"id":2,' "$edit_answers" 2>/dev/null && break; sleep 0.1; done
  request '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/AScript.sml","theorem":"ADD_ZERO"}}}'
  for _ in $(seq 1 600); do grep -qF '"id":3,' "$edit_answers" 2>/dev/null && break; sleep 0.1; done
  sed -i "${add_zero_line}s/Induct >> simp\[\]/cheat/" "$script"
  request '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/AScript.sml","theorem":"ADD_ZERO"}}}'
  for _ in $(seq 1 600); do grep -qF '"id":4,' "$edit_answers" 2>/dev/null && break; sleep 0.1; done
) | ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve --set tools=file,search,build,session ) > "$edit_answers" 2> "$tmpdir/edit.err"

if ! python3 - "$edit_answers" <<'PYEDIT'
import json, sys

answers = {}
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if "id" in obj:
        answers[str(obj["id"])] = obj

def result_json(rid):
    res = answers[rid]["result"]
    assert not res.get("isError"), res
    return json.loads(res["content"][0]["text"])

a = result_json("2")
assert a["status"] == "proved", a
assert a.get("cached_steps") == 0, a
a = result_json("3")
assert a["status"] == "proved", a
assert a.get("cached_steps") == 2, a
a = result_json("4")
assert a["status"] == "has_cheat", a
assert a.get("cached_steps") == 0, a
PYEDIT
then
  echo "in-place edit cache assertion failed" >&2
  echo "--- server stderr:" >&2; tail -n 20 "$tmpdir/edit.err" >&2
  echo "--- answers:" >&2; cat "$edit_answers" >&2
  exit 1
fi

# --- a session restart clears cached state_ids of earlier theorems
# An edit before a later theorem restarts the file session; hol_state_at on
# the earlier theorem must rerun it on the fresh worker instead of sending
# the old worker's state id (which is unknown or another theorem's state).
restart_script=$project/src/Restart.sml
cat > "$restart_script" <<'SML'
open HolKernel Parse boolLib bossLib
open arithmeticTheory
val _ = new_theory "A";

Theorem ADD_ZERO:
  !n. n + 0 = n
Proof
  Induct >> simp[]
QED

(* before later *)
Theorem LATER:
  T
Proof
  simp[]
QED

val _ = export_theory();
SML
restart_add_line=$(awk '/^Theorem ADD_ZERO:/{t=NR} t && /Induct >> simp\[\]/{print NR; exit}' "$restart_script")
test -n "$restart_add_line" || { echo "could not find ADD_ZERO line in restart script" >&2; cat -n "$restart_script" >&2; exit 1; }
restart_answers=$tmpdir/restart.jsonl
(
  cd "$project" || exit 1
  request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
  request '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  request '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/Restart.sml","theorem":"ADD_ZERO"}}}'
  for _ in $(seq 1 600); do grep -qF '"id":2,' "$restart_answers" 2>/dev/null && break; sleep 0.1; done
  sed -i 's/(\* before later \*)/(* changed before later *)/' "$restart_script"
  request '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/Restart.sml","theorem":"LATER"}}}'
  for _ in $(seq 1 600); do grep -qF '"id":3,' "$restart_answers" 2>/dev/null && break; sleep 0.1; done
  request "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_state_at\",\"arguments\":{\"file\":\"src/Restart.sml\",\"line\":$restart_add_line}}}"
  for _ in $(seq 1 600); do grep -qF '"id":4,' "$restart_answers" 2>/dev/null && break; sleep 0.1; done
) | ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve --set tools=file,search,build,session ) > "$restart_answers" 2> "$tmpdir/restart.err"

if ! python3 - "$restart_answers" <<'PYRESTART'
import json, sys

answers = {}
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if "id" in obj:
        answers[str(obj["id"])] = obj

def result_json(rid):
    res = answers[rid]["result"]
    assert not res.get("isError"), res
    return json.loads(res["content"][0]["text"])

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

a = result_json("2")
assert a["status"] == "proved", a
b = result_json("3")
assert b["status"] == "proved", b
a = result_json("4")
assert a.get("theorem", a.get("theorem_name")) == "ADD_ZERO", a
cs = concls(a)
assert any("n + 0 = n" in c for c in cs), cs
PYRESTART
then
  echo "restart cache assertion failed" >&2
  echo "--- server stderr:" >&2; tail -n 20 "$tmpdir/restart.err" >&2
  echo "--- answers:" >&2; cat "$restart_answers" >&2
  exit 1
fi

echo "mcp-file-tools: ok"
