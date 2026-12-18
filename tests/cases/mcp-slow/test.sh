#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# hol_slow_steps reads proof step timings, and with slow.optimise the
# background search proposes faster replacements for slow steps. The fixture
# has one step with a huge simp list (> 1s) that leaves Q 0 open; simp[] leaves
# the same goal faster, while rw[Q_def] closes it (more goals) and must not be
# offered.

tmpdir=$(make_temp_dir)
cleanup() {
  exec 3>&- || true
  if [[ -n "${project:-}" ]]; then
    for pid in $(leftovers); do kill -KILL "$pid" 2>/dev/null || true; done
  fi
  rm -rf "$tmpdir"
}
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" mcpslow
script=$project/src/AScript.sml

leftovers() {
  ps -axo pid=,comm=,args= |
    awk -v s="mcp_worker/bootstrap.sml" \
        'index($0, s) && ($2 == "poly" || $2 == "holbuild") { print $1 }' |
    while IFS= read -r pid; do
      if [ "$(readlink "/proc/$pid/cwd" 2>/dev/null)" = "$project" ]; then printf '%s\n' "$pid"; fi
    done
  true
}

python3 - "$script" <<'PY'
import sys
from pathlib import Path
items = ','.join(['arithmeticTheory.ADD_CLAUSES'] * 60000)
Path(sys.argv[1]).write_text(
    "open HolKernel Parse boolLib bossLib;\n"
    "open arithmeticTheory;\n"
    'val _ = new_theory "A";\n'
    "Definition Q_def:\n"
    "  Q (n:num) = (n = n)\n"
    "End\n"
    "Theorem fast_t:\n"
    "  T\n"
    "Proof\n"
    "  simp[]\n"
    "QED\n"
    "Theorem slow_t:\n"
    "  Q 0\n"
    "Proof\n"
    "  simp[" + items + "] >>\n"
    "  rw[Q_def]\n"
    "QED\n"
    "val _ = export_theory();\n")
PY

python3 - "$project/src/BScript.sml" <<'PYFIX'
import sys
from pathlib import Path
items = ','.join(['arithmeticTheory.ADD_CLAUSES'] * 30000)
Path(sys.argv[1]).write_text(
    "open HolKernel Parse boolLib bossLib;\n"
    "open arithmeticTheory;\n"
    'val _ = new_theory "B";\n'
    "Theorem slow_b:\n"
    "  T\n"
    "Proof\n"
    "  simp[" + items + "]\n"
    "QED\n"
    "val _ = export_theory();\n")
PYFIX
bslow_line=$(grep -n '^  simp\[arithmeticTheory.ADD_CLAUSES' "$project/src/BScript.sml" | head -n 1 | cut -d: -f1)
test -n "$bslow_line" || { echo "could not find slow_b simp line" >&2; exit 1; }

slow_line=$(grep -n '^  simp\[arithmeticTheory.ADD_CLAUSES' "$script" | head -n 1 | cut -d: -f1)
test -n "$slow_line" || { echo "could not find slow_t simp line" >&2; exit 1; }

(cd "$project" && "$HOLBUILD_BIN" build --force --trace-steps ATheory) > "$tmpdir/build.log" 2>&1 ||
  { tail -n 50 "$tmpdir/build.log" | cut -c1-300 >&2; exit 1; }
trace=$project/.holbuild/logs/current/mcpslow/ATheory/proof-trace.log
require_file "$trace"
if ! python3 - "$trace" <<'PY'
import re, sys
pat = re.compile(r'^holbuild proof-ir after theorem=slow_t step=0 .*elapsed_ms=([0-9.]+)')
ms = None
for line in open(sys.argv[1], errors='replace'):
    m = pat.match(line)
    if m:
        ms = float(m.group(1))
        break
assert ms is not None, "slow_t step 0 trace missing"
assert ms > 1000.0, ms
PY
then
  echo "fixture did not produce a >1s step" >&2
  exit 1
fi

fifo=
server_pid=
cur_answers=
cur_errlog=
start_server() {
  local ans=$1 err=$2
  shift 2
  : > "$ans"
  : > "$err"
  fifo=$tmpdir/server.$$.$RANDOM
  mkfifo "$fifo"
  exec 3<>"$fifo"
  ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve "$@" ) < "$fifo" > "$ans" 2> "$err" 3>&- &
  server_pid=$!
  cur_answers=$ans
  cur_errlog=$err
}
stop_server() {
  exec 3>&- || true
  if [[ -n "$server_pid" ]]; then
    wait "$server_pid" 2>/dev/null || true
    server_pid=
  fi
  for _ in $(seq 1 100); do
    if [[ -z "$(leftovers)" ]]; then return 0; fi
    sleep 0.1
  done
  echo "background workers outlived the server: $(leftovers)" >&2
  return 1
}
send() { printf '%s\n' "$1" >&3; }
wait_id() {
  local id=$1 timeout=${2:-120}
  local deadline=$((SECONDS + timeout))
  while (( SECONDS < deadline )); do
    if grep -qF "\"id\":$id," "$cur_answers" 2>/dev/null; then return 0; fi
    if ! kill -0 "$server_pid" 2>/dev/null; then
      echo "server exited while waiting for answer $id" >&2
      cat "$cur_answers" >&2 || true
      tail -n 30 "$cur_errlog" >&2 || true
      return 1
    fi
    sleep 0.05
  done
  echo "timed out waiting for answer $id" >&2
  cat "$cur_answers" >&2 || true
  tail -n 30 "$cur_errlog" >&2 || true
  return 1
}
send_init() {
  send '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
  wait_id 1 30
  send '{"jsonrpc":"2.0","method":"notifications/initialized"}'
}

call_tool() {
  local id=$1 name=$2 args=$3
  send "{\"jsonrpc\":\"2.0\",\"id\":$id,\"method\":\"tools/call\",\"params\":{\"name\":\"$name\",\"arguments\":$args}}"
}

assert_slow_steps() {
  local ans=$1 id=$2 expect_ms=$3
  python3 - "$ans" "$id" "$expect_ms" "$slow_line" <<'PY'
import json, sys
ans, rid, min_ms, slow_line = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
answers = {}
for raw in open(ans):
    try:
        obj = json.loads(raw)
    except Exception:
        continue
    if "id" in obj:
        answers[str(obj["id"])] = obj
assert rid in answers, rid
res = answers[rid]["result"]
assert not res.get("isError"), res
a = json.loads(res["content"][0]["text"])
steps = a["steps"] if isinstance(a, dict) else a
assert steps, a
s = steps[0]
assert s["theorem"] == "slow_t", s
assert s["step"] == 0, s
assert s["line"] == slow_line, (s, slow_line)
assert s["ms"] >= 1000, s
assert s.get("text", "").startswith("simp["), s.get("text", "")[:60]
assert min_ms <= s["ms"], s
PY
}

# 1. min_ms 500 lists the slow step first; default slow.min_ms=1000 also
#    lists it; limit works; file and project scopes also find it.
ans=$tmpdir/list.jsonl
start_server "$ans" "$tmpdir/list.err"
send_init
call_tool 2 hol_slow_steps '{"scope":"ATheory","min_ms":500}'
wait_id 2 60
assert_slow_steps "$ans" 2 500
call_tool 3 hol_slow_steps '{"scope":"ATheory"}'
wait_id 3 60
assert_slow_steps "$ans" 3 1000
call_tool 4 hol_slow_steps '{"scope":"src/AScript.sml","min_ms":500,"limit":1}'
wait_id 4 60
assert_slow_steps "$ans" 4 500
call_tool 5 hol_slow_steps '{"scope":"project","min_ms":500,"limit":1}'
wait_id 5 60
assert_slow_steps "$ans" 5 500

# per_step fallback: BTheory is checked through hol_check only, never built
# with traces, and must still be found.
call_tool 6 hol_check '{"file":"src/BScript.sml","theorem":"slow_b"}'
wait_id 6 120
python3 - "$ans" 6 <<'PYCHECK'
import json, sys
ans, rid = sys.argv[1], sys.argv[2]
for raw in open(ans):
    try:
        obj = json.loads(raw)
    except Exception:
        continue
    if str(obj.get("id")) != rid:
        continue
    res = obj["result"]
    assert not res.get("isError"), res
    a = json.loads(res["content"][0]["text"])
    assert a["status"] == "proved", a
    break
else:
    raise SystemExit("missing check answer")
PYCHECK
call_tool 7 hol_slow_steps '{"scope":"BTheory","min_ms":500}'
wait_id 7 60
python3 - "$ans" 7 "$bslow_line" <<'PYFALLBACK'
import json, sys
ans, rid, line = sys.argv[1], sys.argv[2], int(sys.argv[3])
for raw in open(ans):
    try:
        obj = json.loads(raw)
    except Exception:
        continue
    if str(obj.get("id")) != rid:
        continue
    res = obj["result"]
    assert not res.get("isError"), res
    a = json.loads(res["content"][0]["text"])
    steps = [x for x in a["steps"] if x["theorem"] == "slow_b"]
    assert steps, a
    assert steps[0]["line"] == line, (steps[0], line)
    assert steps[0]["ms"] >= 500, steps[0]
    assert steps[0]["text"].startswith("simp["), steps[0]["text"][:60]
    break
else:
    raise SystemExit("missing slow_b answer")
PYFALLBACK
stop_server

# 2. --set slow.min_ms=999999 lists none.
ans2=$tmpdir/none.jsonl
start_server "$ans2" "$tmpdir/none.err" --set slow.min_ms=999999
send_init
call_tool 2 hol_slow_steps '{"scope":"ATheory"}'
wait_id 2 60
python3 - "$ans2" <<'PY'
import json, sys
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if obj.get("id") == 2:
        res = obj["result"]
        assert not res.get("isError"), res
        a = json.loads(res["content"][0]["text"])
        steps = a["steps"] if isinstance(a, dict) else a
        assert steps == [], a
        break
else:
    raise SystemExit("missing answer 2")
PY
stop_server

# 3. slow.optimise=true: hol_check (when=open) starts background slow search;
#    hol_file_status shows kind slow with a same-goal faster replacement, and
#    the closing candidate rw[Q_def] is not offered.
cp "$project/holproject.toml" "$tmpdir/manifest.base"
cat >> "$project/holproject.toml" <<'TOML'

[mcp.background]
enabled = true
when = "open"
closers = ["rw[Q_def]", "simp[]"]
project_closers = []
applicable_top = 0
attempt_ms = 10000
gap_ms = 60000
total_ms = 180000
max_workers = 1

[mcp.slow]
min_ms = 500
optimise = true
TOML
ans3=$tmpdir/optimise.jsonl
start_server "$ans3" "$tmpdir/optimise.err"
send_init
call_tool 2 hol_check '{"file":"src/AScript.sml","theorem":"fast_t"}'
wait_id 2 120
python3 - "$ans3" <<'PY'
import json, sys
found = False
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if obj.get("id") == 2:
        res = obj["result"]
        assert not res.get("isError"), res
        a = json.loads(res["content"][0]["text"])
        assert a["status"] == "proved", a
        found = True
        break
assert found
PY

found_slow=0
poll=0
deadline=$((SECONDS + 180))
while (( SECONDS < deadline )); do
  id=$((10 + poll)); poll=$((poll + 1))
  call_tool "$id" hol_file_status '{"file":"src/AScript.sml"}'
  wait_id "$id" 30
  if python3 - "$ans3" "$id" <<'PY'
import json, sys
ans, rid = sys.argv[1], sys.argv[2]
for raw in open(ans):
    try:
        obj = json.loads(raw)
    except Exception:
        continue
    if str(obj.get("id")) != rid:
        continue
    res = obj["result"]
    if res.get("isError"):
        raise SystemExit(1)
    a = json.loads(res["content"][0]["text"])
    for f in a.get("findings", []):
        if f.get("kind") == "slow" and f.get("theorem") == "slow_t":
            if f.get("status") != "closed":
                raise SystemExit(1)
            repl = f.get("replacement") or f.get("tactic") or ""
            assert repl, f
            assert repl != "rw[Q_def]", f
            assert repl.startswith("simp"), f
            assert f.get("ms_after") is not None and f.get("ms_before") is not None, f
            assert f["ms_after"] <= f["ms_before"] / 2, f
            raise SystemExit(0)
    raise SystemExit(1)
PY
  then
    found_slow=1
    break
  fi
  sleep 0.5
done
if [[ $found_slow -ne 1 ]]; then
  echo "no slow finding with replacement appeared" >&2
  cat "$ans3" >&2 | tail -n 20
  tail -n 30 "$tmpdir/optimise.err" >&2 || true
  exit 1
fi
stop_server
for _ in $(seq 1 100); do
  if [[ -z "$(leftovers)" ]]; then break; fi
  sleep 0.1
done
if [[ -n "$(leftovers)" ]]; then
  echo "background workers outlived the server: $(leftovers)" >&2
  exit 1
fi

echo "mcp-slow: ok"
