#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# Background search (hol_search_gaps) and its findings in hol_file_status and
# hol_check: stages 1-3 close gaps declared cheat, disabled is refused, the
# when=open/build/request triggers behave, a user request is answered while a
# looping background attempt runs, the script is never modified, and no
# background worker outlives the client. Needs a HOL toolchain for the pinned
# revision (HOLBUILD_TEST_HOL_REV, and a cache with it under
# HOLBUILD_TEST_GLOBAL_CACHE).

tmpdir=$(make_temp_dir)
cleanup() {
  exec 3>&- || true
  for pid in $(leftovers); do kill -KILL "$pid" 2>/dev/null || true; done
  rm -rf "$tmpdir"
}
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" mcpbackground
script=$project/src/GScript.sml

leftovers() {
  ps -axo pid=,comm=,args= |
    awk -v s="mcp_worker/bootstrap.sml" \
        'index($0, s) && ($2 == "poly" || $2 == "holbuild") { print $1 }' |
    while IFS= read -r pid; do
      if [ "$(readlink "/proc/$pid/cwd" 2>/dev/null)" = "$project" ]; then printf '%s\n' "$pid"; fi
    done
  true
}

# my_p and q_p are relations defined in the script's own preamble; my_tac is
# the project closer defined by the script. q_p's fact is a theorem from the
# script so stage 3 can find it through hol_applicable. G1 is closed by
# simp[] (stage 1), G2 only by metis_tac[Q_FACT] (stage 3), G5 only by my_tac
# (stage 2), G3 is open, and G4 has the addition the looping closer loops on.
cat > "$script" <<'SML'
open HolKernel Parse boolLib bossLib;
open arithmeticTheory;
val _ = new_theory "G";

val addtwo_def = Define `addtwo n = (n:num) + 2`;
val my_tac = simp[addtwo_def];

Definition addone_def:
  addone n = (n:num) + 1
End

Theorem Q_FACT:
  !n:num. addone n > n
Proof
  simp[addone_def]
QED

Theorem G1:
  T
Proof
  cheat
QED

Theorem G2:
  !n:num. addone n > n
Proof
  cheat
QED

Theorem G3:
  !n:num. n = n + 1
Proof
  cheat
QED

Theorem G4:
  !n:num. n = n + 1
Proof
  cheat
QED

Theorem G5:
  !n:num. addtwo n > n
Proof
  cheat
QED

val _ = export_theory();
SML

g4_line=$(awk '/^Theorem G4:/{t=NR} t && /cheat/{print NR; exit}' "$script")
test -n "$g4_line" || { echo "could not find G4's cheat line" >&2; cat -n "$script" >&2; exit 1; }
sha_before=$(sha256sum "$script" | cut -d' ' -f1)

# Interactive help for one server: requests on a fifo, answers in a file.
# Answers are waited for by id, so timing assertions see real response times.
fifo=$tmpdir/server.in
answers=$tmpdir/answers.jsonl
errlog=$tmpdir/serve.err
mkfifo "$fifo"
exec 3<>"$fifo"
server_pid=
cur_answers=$answers
cur_errlog=$errlog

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
  if [[ -n "${server_pid:-}" ]]; then
    wait "$server_pid" 2>/dev/null || true
    server_pid=
  fi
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

# Wait until the latest hol_file_status answer shows all the gap findings
# settled (closed or open), collecting every status answer on the way.
wait_findings_settled() {
  local id=$1 timeout=${2:-120}
  local start=$SECONDS poll=0
  while (( SECONDS - start < timeout )); do
    local nid=$((id + poll)); poll=$((poll + 1))
    send "{\"jsonrpc\":\"2.0\",\"id\":$nid,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_file_status\",\"arguments\":{\"file\":\"src/GScript.sml\"}}}"
    wait_id "$nid" 30
    if python3 - "$cur_answers" "$nid" <<'PY'
import json, sys
answers = {}
for raw in open(sys.argv[1]):
    try:
        obj = json.loads(raw)
    except Exception:
        continue
    if "id" in obj:
        answers[str(obj["id"])] = obj
rid = sys.argv[2]
res = answers[rid]["result"]
if res.get("isError"):
    raise SystemExit(2)
a = json.loads(res["content"][0]["text"])
findings = a.get("findings", [])
wanted = {"G1", "G2", "G3", "G4", "G5"}
seen = {f["theorem"]: f for f in findings if f.get("theorem") in wanted}
if wanted <= set(seen) and all(f.get("status") in ("closed", "open") for f in seen.values()):
    raise SystemExit(0)
raise SystemExit(1)
PY
    then
      return 0
    else
      local st=$?
      if [[ $st -eq 2 ]]; then
        echo "hol_file_status failed while waiting" >&2
        cat "$cur_answers" >&2; exit 1
      fi
      sleep 0.5
    fi
  done
  echo "background findings did not settle within ${timeout}s" >&2
  cat "$cur_answers" >&2
  tail -n 30 "$cur_errlog" >&2
  return 1
}

# --- 1. background.enabled=false: hol_search_gaps answers tool_disabled
start_server "$tmpdir/disabled.jsonl" "$tmpdir/disabled.err" \
  --set start_from=prefix --set background.enabled=false
send_init
send '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_search_gaps","arguments":{"file":"src/GScript.sml"}}}'
wait_id 2 30
stop_server
if ! python3 - "$tmpdir/disabled.jsonl" <<'PY'
import json, sys
answers = {}
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if "id" in obj:
        answers[str(obj["id"])] = obj
res = answers["2"]["result"]
assert res.get("isError") is True, res
text = res["content"][0]["text"]
assert "tool_disabled" in text, text
PY
then
  echo "disabled background assertion failed" >&2
  cat "$tmpdir/disabled.jsonl" >&2; exit 1
fi

# --- 2. when=request: opening and building do not start a job; an explicit
#     hol_search_gaps starts one, closing G1 (stage 1), G2 (stage 3) and G5
#     (stage 2) while G3 and G4 stay open; hol_state_at answers within 5 s
#     while the looping attempt runs; the script is unchanged; disconnect
#     leaves nothing behind.
answers=$tmpdir/request.jsonl
errlog=$tmpdir/request.err
start_server "$answers" "$errlog" \
  --set start_from=prefix \
  --set background.enabled=true \
  --set background.when=request \
  --set background.attempt_ms=1500 \
  --set background.gap_ms=30000 \
  --set background.total_ms=120000 \
  --set background.max_workers=1 \
  --set 'background.closers=rpt (REWRITE_TAC[ADD_COMM]),simp[],fs[],gvs[],rw[],metis_tac[]' \
  --set background.project_closers=my_tac \
  --set background.applicable_top=8
send_init
# warm the file session for G4 (also so hol_state_at below can answer from
# its cache while the background attempt loops)
send '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/GScript.sml","theorem":"G4"}}}'
wait_id 2 120
send '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hol_build","arguments":{"targets":["GTheory"],"wait":true}}}'
wait_id 3 180
sleep 0.5
send '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"hol_file_status","arguments":{"file":"src/GScript.sml"}}}'
wait_id 4 30
if ! python3 - "$answers" <<'PY'
import json, sys
answers = {}
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if "id" in obj:
        answers[str(obj["id"])] = obj
res = answers["2"]["result"]
assert not res.get("isError"), res
a = json.loads(res["content"][0]["text"])
assert a.get("status") == "has_cheat", a
res = answers["3"]["result"]
assert not res.get("isError"), res
a = json.loads(res["content"][0]["text"])
assert a.get("state") in ("proved", "failed"), a
res = answers["4"]["result"]
assert not res.get("isError"), res
a = json.loads(res["content"][0]["text"])
assert a.get("findings", []) == [], a
PY
then
  echo "when=request open/build start assertion failed" >&2
  cat "$answers" >&2; tail -n 30 "$errlog" >&2; exit 1
fi

send '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"hol_search_gaps","arguments":{"file":"src/GScript.sml","theorems":["G1","G2","G3","G4","G5"]}}}'
wait_id 5 30
t0=$(date +%s%3N)
send "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_state_at\",\"arguments\":{\"file\":\"src/GScript.sml\",\"line\":$g4_line}}}"
wait_id 6 120
t1=$(date +%s%3N)
responsive_ms=$((t1 - t0))
if (( responsive_ms >= 5000 )); then
  echo "hol_state_at during background search took ${responsive_ms} ms" >&2
  cat "$answers" >&2; exit 1
fi
# Poll until the background findings settle (G4's looping closer alone takes
# attempt_ms, the other gaps close or fail under their own budgets).
wait_findings_settled 7 120
stop_server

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

a = result_json("5")
assert a.get("job_id"), a
f5 = a.get("findings", [])
assert any(f.get("theorem") == "G1" and f.get("status") in ("searching", "closed") for f in f5), f5

a = result_json("6")
assert isinstance(a.get("goals"), list) and a["goals"], a
assert a.get("theorem") == "G4", a

# the last hol_file_status answer has every gap settled
status_ids = [str(k) for k in range(7, 1000) if str(k) in answers]
assert status_ids, sorted(answers)
last = result_json(status_ids[-1])
findings = {f["theorem"]: f for f in last.get("findings", []) if f.get("theorem") in ("G1", "G2", "G3", "G4", "G5")}
assert set(findings) == {"G1", "G2", "G3", "G4", "G5"}, findings

g1 = findings["G1"]
assert g1["status"] == "closed" and g1["stage"] == 1, g1
assert g1.get("tactic"), g1

g2 = findings["G2"]
assert g2["status"] == "closed" and g2["stage"] == 3, g2
assert "metis_tac" in (g2.get("tactic") or ""), g2
assert "Q_FACT" in (g2.get("tactic") or ""), g2

g3 = findings["G3"]
assert g3["status"] == "open", g3
assert g3.get("tactic") in (None, ""), g3

g4 = findings["G4"]
assert g4["status"] in ("open", "closed"), g4
assert isinstance(g4.get("ms"), int) and 0 <= g4["ms"] < 1500 + 1000, g4

g5 = findings["G5"]
assert g5["status"] == "closed" and g5["stage"] == 2, g5
assert g5.get("tactic") == "my_tac", g5

# findings are also part of hol_check's answer for that theorem
# (a second check of G1 is served from cache and still carries findings)
res = answers.get("2")
PY
then
  echo "background search findings assertion failed" >&2
  cat "$answers" >&2; tail -n 30 "$errlog" >&2; exit 1
fi

# hol_check carries the findings for its theorem (on a fresh server, after the
# findings have been recorded, a cached check still reports them)
check_ans=$tmpdir/check-findings.jsonl
start_server "$check_ans" "$tmpdir/check-findings.err" \
  --set start_from=prefix \
  --set background.enabled=true \
  --set background.when=request \
  --set background.attempt_ms=1500 \
  --set background.gap_ms=30000 \
  --set background.max_workers=1 \
  --set 'background.closers=simp[]' \
  --set background.project_closers=my_tac
send_init
send '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_search_gaps","arguments":{"file":"src/GScript.sml","theorems":["G1"]}}}'
wait_id 2 30
# wait for G1 closed
poll_id=3
for _ in $(seq 1 120); do
  sleep 0.5
  send "{\"jsonrpc\":\"2.0\",\"id\":$poll_id,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_file_status\",\"arguments\":{\"file\":\"src/GScript.sml\"}}}"
  wait_id "$poll_id" 30
  if python3 - "$check_ans" "$poll_id" <<'PY'
import json, sys
answers = {}
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if "id" in obj:
        answers[str(obj["id"])] = obj
a = json.loads(answers[sys.argv[2]]["result"]["content"][0]["text"])
fs = [f for f in a.get("findings", []) if f.get("theorem") == "G1"]
raise SystemExit(0 if fs and fs[0].get("status") == "closed" else 1)
PY
  then break; fi
  poll_id=$((poll_id + 1))
done
send '{"jsonrpc":"2.0","id":1000,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/GScript.sml","theorem":"G1"}}}'
wait_id 1000 120
stop_server
if ! python3 - "$check_ans" <<'PY'
import json, sys
answers = {}
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if "id" in obj:
        answers[str(obj["id"])] = obj
res = answers["1000"]["result"]
assert not res.get("isError"), res
a = json.loads(res["content"][0]["text"])
assert a.get("status") == "has_cheat", a
fs = a.get("findings", [])
assert any(f.get("theorem") == "G1" and f.get("status") == "closed" for f in fs), a
PY
then
  echo "hol_check findings assertion failed" >&2
  cat "$check_ans" >&2; tail -n 30 "$tmpdir/check-findings.err" >&2; exit 1
fi

# --- 3. when=open: the first hol_check of the file starts the job without a
#     hol_search_gaps call
open_ans=$tmpdir/open.jsonl
start_server "$open_ans" "$tmpdir/open.err" \
  --set start_from=prefix \
  --set background.enabled=true \
  --set background.when=open \
  --set background.attempt_ms=1000 \
  --set background.gap_ms=10000 \
  --set background.max_workers=1 \
  --set 'background.closers=rpt (REWRITE_TAC[ADD_COMM]),simp[],fs[],gvs[],rw[],metis_tac[]' \
  --set background.project_closers=my_tac
send_init
send '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/GScript.sml","theorem":"G1"}}}'
wait_id 2 120
wait_findings_settled 3 120
stop_server
if ! python3 - "$open_ans" <<'PY'
import json, sys
answers = {}
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if "id" in obj:
        answers[str(obj["id"])] = obj
ids = [str(k) for k in range(3, 1000) if str(k) in answers]
assert ids, sorted(answers)
res = answers[ids[-1]]["result"]
assert not res.get("isError"), res
a = json.loads(res["content"][0]["text"])
fs = {f.get("theorem"): f for f in a.get("findings", [])}
assert fs.get("G1", {}).get("status") in ("closed", "open"), fs
assert fs.get("G1", {}).get("status") == "closed", fs
PY
then
  echo "when=open assertion failed" >&2
  cat "$open_ans" >&2; tail -n 30 "$tmpdir/open.err" >&2; exit 1
fi

# --- 4. when=build: hol_build starts the job once it reports the file's gaps
build_ans=$tmpdir/build-trigger.jsonl
start_server "$build_ans" "$tmpdir/build-trigger.err" \
  --set start_from=prefix \
  --set background.enabled=true \
  --set background.when=build \
  --set background.attempt_ms=1000 \
  --set background.gap_ms=10000 \
  --set background.max_workers=1 \
  --set 'background.closers=rpt (REWRITE_TAC[ADD_COMM]),simp[],fs[],gvs[],rw[],metis_tac[]' \
  --set background.project_closers=my_tac
send_init
send '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_build","arguments":{"targets":["GTheory"],"wait":true}}}'
wait_id 2 180
wait_findings_settled 3 120
stop_server
if ! python3 - "$build_ans" <<'PY'
import json, sys
answers = {}
for raw in open(sys.argv[1]):
    obj = json.loads(raw)
    if "id" in obj:
        answers[str(obj["id"])] = obj
ids = [str(k) for k in range(3, 1000) if str(k) in answers]
assert ids, sorted(answers)
res = answers[ids[-1]]["result"]
assert not res.get("isError"), res
a = json.loads(res["content"][0]["text"])
fs = {f.get("theorem"): f for f in a.get("findings", [])}
assert fs.get("G1", {}).get("status") == "closed", fs
PY
then
  echo "when=build assertion failed" >&2
  cat "$build_ans" >&2; tail -n 30 "$tmpdir/build-trigger.err" >&2; exit 1
fi

# --- 5. the script was never modified by any of the above
sha_after=$(sha256sum "$script" | cut -d' ' -f1)
if [[ "$sha_after" != "$sha_before" ]]; then
  echo "the background search modified the script" >&2
  exit 1
fi

# --- 6. a client that disconnects while a background job runs leaves no
#     background worker behind.
abort_ans=$tmpdir/abort.jsonl
start_server "$abort_ans" "$tmpdir/abort.err" \
  --set start_from=prefix \
  --set background.enabled=true \
  --set background.when=request \
  --set background.attempt_ms=10000 \
  --set background.gap_ms=30000 \
  --set background.max_workers=1 \
  --set 'background.closers=rpt (REWRITE_TAC[ADD_COMM]),simp[],fs[],gvs[],rw[],metis_tac[]' \
  --set background.project_closers=my_tac
send_init
send '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_search_gaps","arguments":{"file":"src/GScript.sml"}}}'
wait_id 2 30
sleep 1
stop_server
for _ in $(seq 1 100); do
  [[ -z "$(leftovers)" ]] && break
  sleep 0.1
done
if [[ -n "$(leftovers)" ]]; then
  echo "a background worker outlived the disconnected server" >&2
  ps -axo pid=,comm=,args= | grep -F 'mcp_worker/bootstrap.sml' >&2 || true
  exit 1
fi
if [[ "$("$HOLBUILD_BIN" mcp status | tail -n 1)" != "workers=0" ]]; then
  echo "the registry still lists workers after disconnect" >&2
  "$HOLBUILD_BIN" mcp status >&2
  exit 1
fi

echo "mcp-background: ok"
