#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# Two MCP servers on one project: one build at a time with waited_ms/reused,
# one machine-wide memory budget that stops background workers first, and
# per-session script stamps.

tmpdir=$(make_temp_dir)
cleanup() {
  stop_servers 2>/dev/null || true
  exec 3>&- 4>&- || true
  for pid in $(leftovers); do kill -KILL "$pid" 2>/dev/null || true; done
  rm -rf "$tmpdir"
}
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" mcpmulti

cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
Theorem A:
  T
Proof
  simp[]
QED
Theorem B:
  T
Proof
  simp[]
QED
val _ = export_theory();
SML
cat > "$project/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "B";
fun slow_tac g = (OS.Process.sleep (Time.fromReal 30); ALL_TAC g);
Theorem G:
  T
Proof
  cheat
QED
val _ = export_theory();
SML

leftovers() {
  ps -axo pid=,comm=,args= |
    awk -v s="mcp_worker/bootstrap.sml" \
        'index($0, s) && ($2 == "poly" || $2 == "holbuild") { print $1; next }
         $2 == "holbuild" && $0 ~ / build | check / { print $1 }' |
    while IFS= read -r pid; do
      if [ "$(readlink "/proc/$pid/cwd" 2>/dev/null)" = "$project" ]; then printf '%s\n' "$pid"; fi
    done
  true
}

fifo1= fifo2=
pid1= pid2=
ans1= ans2=
err1= err2=
start_server() {
  local n=$1 ans=$2 err=$3
  shift 3
  : > "$ans"; : > "$err"
  local fifo=$tmpdir/server$n.in
  mkfifo "$fifo"
  eval "exec $((2+n))<>\"\$fifo\""
  ( cd "$project" && exec "$HOLBUILD_BIN" mcp serve "$@" ) < "$fifo" > "$ans" 2> "$err" 3>&- 4>&- &
  eval "pid$n=\$!"
  if [[ $n -eq 1 ]]; then ans1=$ans; err1=$err; else ans2=$ans; err2=$err; fi
}
stop_servers() {
  exec 3>&- 4>&- || true
  for pid in $pid1 $pid2; do wait "$pid" 2>/dev/null || true; done
  pid1= pid2=
  rm -f "$tmpdir/server1.in" "$tmpdir/server2.in"
}
send1() { printf '%s\n' "$1" >&3; }
send2() { printf '%s\n' "$1" >&4; }
wait_id() {
  local ans=$1 id=$2 timeout=${3:-120} pid=$4
  local deadline=$((SECONDS + timeout))
  while (( SECONDS < deadline )); do
    if grep -qF "\"id\":$id," "$ans" 2>/dev/null; then return 0; fi
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "server exited waiting for id $id" >&2
      cat "$ans" >&2 || true
      return 1
    fi
    sleep 0.05
  done
  echo "timeout id $id" >&2; cat "$ans" >&2 || true; return 1
}
init_server() {
  local ans=$1 pid=$2
  if [[ $pid == "$pid1" ]]; then
    send1 '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
  else
    send2 '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
  fi
  wait_id "$ans" 1 30 "$pid"
}
call() {
  local n=$1 id=$2 name=$3 args=$4
  local msg="{\"jsonrpc\":\"2.0\",\"id\":$id,\"method\":\"tools/call\",\"params\":{\"name\":\"$name\",\"arguments\":$args}}"
  if [[ $n -eq 1 ]]; then send1 "$msg"; else send2 "$msg"; fi
}

flags=(--set max_total_mb=512 --set max_heap_mb=256 --set max_rss_mb=512 --set max_workers=2
       --set tools=file,session,search,build,background,slow
       --set background.enabled=true --set background.when=request
       --set background.closers=slow_tac --set background.attempt_ms=30000
       --set background.gap_ms=60000 --set background.total_ms=60000
       --set background.max_workers=2)

start_server 1 "$tmpdir/s1.jsonl" "$tmpdir/s1.err" "${flags[@]}"
start_server 2 "$tmpdir/s2.jsonl" "$tmpdir/s2.err" "${flags[@]}"
init_server "$ans1" "$pid1"
init_server "$ans2" "$pid2"
send1 '{"jsonrpc":"2.0","method":"notifications/initialized"}'
send2 '{"jsonrpc":"2.0","method":"notifications/initialized"}'

# 1. Both servers call hol_build on the same target at once.
call 1 2 hol_build '{"targets":["ATheory"],"wait":true}'
call 2 2 hol_build '{"targets":["ATheory"],"wait":true}'
wait_id "$ans1" 2 120 "$pid1"
wait_id "$ans2" 2 120 "$pid2"
python3 - "$ans1" "$ans2" <<'PY'
import json, sys
def answer(path):
    for raw in open(path):
        try: o=json.loads(raw)
        except Exception: continue
        if o.get("id") == 2: return o
    raise SystemExit("missing build answer in "+path)
a, b = answer(sys.argv[1]), answer(sys.argv[2])
def payload(o):
    r=o["result"]; assert not r.get("isError"), r
    return json.loads(r["content"][0]["text"])
pa, pb = payload(a), payload(b)
assert pa["state"] == "proved" and pb["state"] == "proved", (pa,pb)
assert "waited_ms" in pa and "waited_ms" in pb and "reused" in pa and "reused" in pb, (pa,pb)
assert max(pa["waited_ms"], pb["waited_ms"]) > 0, (pa["waited_ms"], pb["waited_ms"])
assert pa["reused"] or pb["reused"], (pa, pb)
PY
work_logs=0
for log in "$HOLBUILD_CACHE"/mcp/registry/jobs/*.log; do
  [[ -f "$log" ]] || continue
  if grep -q 'ATheory built' "$log"; then work_logs=$((work_logs + 1)); fi
done
if [[ $work_logs -ne 1 ]]; then
  echo "expected exactly one build log with work, got $work_logs" >&2
  for log in "$HOLBUILD_CACHE"/mcp/registry/jobs/*.log; do echo "--- $log" >&2; cat "$log" >&2 || true; done
  exit 1
fi

# 2. Edit-check stamps and stale write across the two servers.
call 1 3 hol_open_session '{"script":"src/AScript.sml"}'
wait_id "$ans1" 3 120 "$pid1"
s1=$(python3 - "$ans1" 3 <<'PY'
import json,sys
for raw in open(sys.argv[1]):
 try:o=json.loads(raw)
 except Exception:continue
 if o.get("id")==int(sys.argv[2]):
  r=o["result"]; assert not r.get("isError"),r
  print(json.loads(r["content"][0]["text"])["session"]); break
PY
)
call 2 3 hol_open_session '{"script":"src/AScript.sml"}'
wait_id "$ans2" 3 120 "$pid2"
s2=$(python3 - "$ans2" 3 <<'PY'
import json,sys
for raw in open(sys.argv[1]):
 try:o=json.loads(raw)
 except Exception:continue
 if o.get("id")==int(sys.argv[2]):
  r=o["result"]; assert not r.get("isError"),r
  print(json.loads(r["content"][0]["text"])["session"]); break
PY
)
file_hash=$(sha256sum "$project/src/AScript.sml" | cut -d' ' -f1)
call 1 4 hol_check '{"file":"src/AScript.sml","theorem":"A"}'
wait_id "$ans1" 4 120 "$pid1"
call 2 4 hol_check '{"file":"src/AScript.sml","theorem":"A"}'
wait_id "$ans2" 4 120 "$pid2"
python3 - "$ans1" "$ans2" "$file_hash" <<'PY'
import json,sys
h=sys.argv[3]
for p in sys.argv[1:3]:
 for raw in open(p):
  try:o=json.loads(raw)
  except Exception:continue
  if o.get("id")==4:
   r=o["result"]; assert not r.get("isError"),r
   a=json.loads(r["content"][0]["text"])
   assert a["text_hash"]==h, (p,a["text_hash"],h)
   break
 else: raise SystemExit("missing check answer")
PY
call 2 5 hol_write_proof "{\"session\":\"$s2\",\"theorem\":\"B\",\"tactic_text\":\"simp[]\"}"
wait_id "$ans2" 5 120 "$pid2"
python3 - "$ans2" <<'PY'
import json,sys
for raw in open(sys.argv[1]):
 try:o=json.loads(raw)
 except Exception:continue
 if o.get("id")==5:
  r=o["result"]; assert not r.get("isError"),r
  a=json.loads(r["content"][0]["text"])
  assert a["result"]=="verified_in_session",a
  break
else: raise SystemExit("missing write answer")
PY
call 1 6 hol_write_proof "{\"session\":\"$s1\",\"theorem\":\"A\",\"tactic_text\":\"simp[]\"}"
wait_id "$ans1" 6 120 "$pid1"
python3 - "$ans1" <<'PY'
import json,sys
for raw in open(sys.argv[1]):
 try:o=json.loads(raw)
 except Exception:continue
 if o.get("id")==6:
  r=o["result"]; assert not r.get("isError"),r
  a=json.loads(r["content"][0]["text"])
  assert a["result"]=="stale",a
  break
else: raise SystemExit("missing stale answer")
PY
# release server2's session so only server1's session is charged
call 2 7 hol_release "{\"session\":\"$s2\"}"
wait_id "$ans2" 7 60 "$pid2"

# Fresh servers for the memory budget scenario (no file check sessions left).
stop_servers
start_server 1 "$tmpdir/s1.jsonl" "$tmpdir/s1.err" "${flags[@]}"
start_server 2 "$tmpdir/s2.jsonl" "$tmpdir/s2.err" "${flags[@]}"
init_server "$ans1" "$pid1"
init_server "$ans2" "$pid2"
send1 '{"jsonrpc":"2.0","method":"notifications/initialized"}'
send2 '{"jsonrpc":"2.0","method":"notifications/initialized"}'

# 3. Memory budget: server1 session + background worker fill 512 MB; server2's
#    new session stops server1's background worker, leaves server1's session.
call 1 2 hol_open_session '{"script":"src/AScript.sml"}'
wait_id "$ans1" 2 120 "$pid1"
s1=$(python3 - "$ans1" 2 <<'PY'
import json,sys
for raw in open(sys.argv[1]):
 try:o=json.loads(raw)
 except Exception:continue
 if o.get("id")==int(sys.argv[2]):
  r=o["result"]; assert not r.get("isError"),r
  print(json.loads(r["content"][0]["text"])["session"]); break
PY
)
call 1 8 hol_search_gaps '{"file":"src/BScript.sml","theorems":["G"]}'
wait_id "$ans1" 8 120 "$pid1"
deadline=$((SECONDS + 30))
while (( SECONDS < deadline )); do
  if grep -l 'role=background' "$HOLBUILD_CACHE"/mcp/registry/*.rec 2>/dev/null | grep -q .; then break; fi
  sleep 0.2
done
if ! grep -l 'role=background' "$HOLBUILD_CACHE"/mcp/registry/*.rec 2>/dev/null | grep -q .; then
  echo "background worker did not start" >&2
  cat "$ans1" >&2 | tail -n 20 || true
  echo "--- s1.err" >&2; cat "$err1" >&2 || true
  echo "--- s2.err" >&2; cat "$err2" >&2 || true
  echo "--- registry" >&2; for f in "$HOLBUILD_CACHE"/mcp/registry/*.rec; do echo "--$f"; cat "$f"; done >&2
  exit 1
fi
call 2 8 hol_open_session '{"script":"src/AScript.sml"}'
wait_id "$ans2" 8 120 "$pid2"
python3 - "$ans2" <<'PY'
import json,sys
for raw in open(sys.argv[1]):
 try:o=json.loads(raw)
 except Exception:continue
 if o.get("id")==8:
  r=o["result"]; assert not r.get("isError"),r
  a=json.loads(r["content"][0]["text"]); assert a.get("session"),a
  break
else: raise SystemExit("missing server2 session")
PY
for _ in $(seq 1 100); do
  if ! grep -l 'role=background' "$HOLBUILD_CACHE"/mcp/registry/*.rec 2>/dev/null | grep -q .; then break; fi
  sleep 0.1
done
if grep -l 'role=background' "$HOLBUILD_CACHE"/mcp/registry/*.rec 2>/dev/null | grep -q .; then
  echo "background worker was not preempted for the user session" >&2
  for f in "$HOLBUILD_CACHE"/mcp/registry/*.rec; do echo "--$f"; cat "$f"; done >&2
  exit 1
fi
found_open=0
deadline=$((SECONDS + 30))
poll=0
while (( SECONDS < deadline )); do
  id=$((20 + poll)); poll=$((poll + 1))
  call 1 "$id" hol_file_status '{"file":"src/BScript.sml"}'
  wait_id "$ans1" "$id" 30 "$pid1"
  if python3 - "$ans1" "$id" <<'PY'
import json,sys
p,rid=sys.argv[1],sys.argv[2]
for raw in open(p):
 try:o=json.loads(raw)
 except Exception:continue
 if str(o.get("id"))!=rid: continue
 r=o["result"]
 if r.get("isError"): raise SystemExit(1)
 a=json.loads(r["content"][0]["text"])
 for f in a.get("findings",[]):
  if f.get("theorem")=="G" and f.get("status")=="open":
   raise SystemExit(0)
 raise SystemExit(1)
PY
  then found_open=1; break; fi
  sleep 0.5
done
if [[ $found_open -ne 1 ]]; then
  echo "background finding did not return to open" >&2
  cat "$ans1" >&2 | tail -n 20 || true
  exit 1
fi
call 1 9 hol_goal "{\"session\":\"$s1\",\"theorem\":\"A\",\"statement\":\"T\"}"
wait_id "$ans1" 9 60 "$pid1"
python3 - "$ans1" <<'PY'
import json,sys
for raw in open(sys.argv[1]):
 try:o=json.loads(raw)
 except Exception:continue
 if o.get("id")==9:
  r=o["result"]; assert not r.get("isError"),r
  a=json.loads(r["content"][0]["text"]); assert a.get("state"),a
  break
else: raise SystemExit("missing goal answer")
PY

stop_servers
echo "mcp-multi: ok"
