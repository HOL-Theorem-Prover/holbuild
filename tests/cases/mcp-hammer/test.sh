#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# Stage 4 of the background search: holyHammer with a prover directory of the
# session's own.  With E configured, two gaps close at stage 4 and their
# tactics name MEM_APPEND and LENGTH_FILTER_LEQ; without a configured prover
# stage 4 is skipped and the finding says "holyhammer: no prover".  The shared
# HOL toolchain's provers directory is not changed.  Skipped when no eprover is
# on PATH.

if ! command -v eprover > /dev/null 2>&1; then
  echo "SKIP mcp-hammer: eprover is not on PATH"
  exit 0
fi
eprover_path=$(command -v eprover)

tmpdir=$(make_temp_dir)
cleanup() {
  exec 3>&- || true
  for pid in $(leftovers); do kill -KILL "$pid" 2>/dev/null || true; done
  rm -rf "$tmpdir"
}
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

leftovers() {
  ps -axo pid=,comm=,args= |
    awk -v s="mcp_worker/bootstrap.sml" \
        'index($0, s) && ($2 == "poly" || $2 == "holbuild") { print $1 }' |
    while IFS= read -r pid; do
      if [ "$(readlink "/proc/$pid/cwd" 2>/dev/null)" = "$project" ]; then printf '%s\n' "$pid"; fi
    done
  true
}

provers_listing() {
  python3 - "$HOME" "${HOLBUILD_TEST_GLOBAL_CACHE:-}" <<'PY'
import glob, hashlib, os, sys

home, global_cache = sys.argv[1:3]
roots = []
if home:
    roots.append(os.path.join(home, ".cache", "holbuild", "hol-toolchains"))
if global_cache:
    roots.append(os.path.join(global_cache, "hol-toolchains"))

seen = set()
lines = []
for root in roots:
    real = os.path.realpath(root)
    if real in seen:
        continue
    seen.add(real)
    for path in sorted(glob.glob(os.path.join(root, "*", "hol", "src", "holyhammer", "provers"))):
        lines.append("provers " + path)
        def walk(base, rel):
            full = os.path.join(base, rel) if rel else base
            lines.append("dir " + (rel if rel else "."))
            for name in sorted(os.listdir(full)):
                child = os.path.join(full, name)
                child_rel = os.path.join(rel, name) if rel else name
                if os.path.islink(child):
                    lines.append("link %s -> %s" % (child_rel, os.readlink(child)))
                elif os.path.isdir(child):
                    walk(base, child_rel)
                else:
                    data = open(child, "rb").read()
                    lines.append("file %s %d %s" %
                                 (child_rel, len(data), hashlib.sha256(data).hexdigest()))
        walk(path, "")
print("\n".join(lines))
PY
}

project=$tmpdir/project
write_simple_project "$project" mcphammer
script=$project/src/HScript.sml
cp "$project/holproject.toml" "$tmpdir/manifest.base"

cat > "$script" <<'SML'
open HolKernel Parse boolLib bossLib;
open listTheory rich_listTheory;
val _ = new_theory "H";

Theorem MEM_APPEND_GAP:
  !l1 l2 (x:'a). MEM x (l1 ++ l2) ==> MEM x l2 \/ MEM x l1
Proof
  cheat
QED

Theorem LENGTH_FILTER_GAP:
  !P (l:'a list). LENGTH (FILTER P l) <= LENGTH l
Proof
  cheat
QED

Theorem TAUT_GAP:
  !p q. p /\ q ==> q /\ p
Proof
  cheat
QED

val _ = export_theory();
SML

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

wait_findings_settled() {
  local id=$1 wanted_csv=$2 timeout=${3:-240} file=${4:-src/HScript.sml}
  local start=$SECONDS poll=0
  while (( SECONDS - start < timeout )); do
    local nid=$((id + poll)); poll=$((poll + 1))
    send "{\"jsonrpc\":\"2.0\",\"id\":$nid,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_file_status\",\"arguments\":{\"file\":\"$file\"}}}"
    wait_id "$nid" 30
    if python3 - "$cur_answers" "$nid" "$wanted_csv" <<'PY'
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
wanted = set(sys.argv[3].split(","))
seen = {f["theorem"]: f for f in a.get("findings", []) if f.get("theorem") in wanted}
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

before_listing=$(provers_listing)

# --- 1. E configured: both gaps close at stage 4, naming the needed theorem.
cat >> "$project/holproject.toml" <<TOML

[mcp.background]
enabled = true
when = "request"
closers = ["ALL_TAC"]
project_closers = []
applicable_top = 0
holyhammer = true
provers = {eprover = "$eprover_path"}
attempt_ms = 20000
gap_ms = 60000
total_ms = 180000
max_workers = 1
TOML

stage4_ans=$tmpdir/stage4.jsonl
start_server "$stage4_ans" "$tmpdir/stage4.err" --set start_from=prefix
send_init
send '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_search_gaps","arguments":{"file":"src/HScript.sml","theorems":["MEM_APPEND_GAP","LENGTH_FILTER_GAP"]}}}'
wait_id 2 60
wait_findings_settled 3 "MEM_APPEND_GAP,LENGTH_FILTER_GAP" 240
stop_server

if ! python3 - "$stage4_ans" <<'PY'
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

a = result_json("2")
assert a.get("job_id"), a

status_ids = sorted(int(k) for k in answers if int(k) > 2)
assert status_ids, sorted(answers)
a = result_json(str(status_ids[-1]))
findings = {f["theorem"]: f for f in a.get("findings", [])
            if f.get("theorem") in ("MEM_APPEND_GAP", "LENGTH_FILTER_GAP")}
assert set(findings) == {"MEM_APPEND_GAP", "LENGTH_FILTER_GAP"}, findings

mem = findings["MEM_APPEND_GAP"]
assert mem.get("status") == "closed", mem
assert mem.get("stage") == 4, mem
assert "MEM_APPEND" in (mem.get("tactic") or ""), mem

length = findings["LENGTH_FILTER_GAP"]
assert length.get("status") == "closed", length
assert length.get("stage") == 4, length
assert "LENGTH_FILTER_LEQ" in (length.get("tactic") or ""), length
PY
then
  echo "holyHammer stage 4 assertions failed" >&2
  cat "$stage4_ans" >&2; tail -n 30 "$tmpdir/stage4.err" >&2; exit 1
fi

# --- 2. holyHammer enabled but no prover configured: stage 4 is skipped and
#     the finding says so.
cp "$tmpdir/manifest.base" "$project/holproject.toml"
cat >> "$project/holproject.toml" <<'TOML'

[mcp.background]
enabled = true
when = "request"
closers = ["ALL_TAC"]
project_closers = []
applicable_top = 0
holyhammer = true
attempt_ms = 5000
gap_ms = 60000
total_ms = 120000
max_workers = 1
TOML

noprover_ans=$tmpdir/no-prover.jsonl
start_server "$noprover_ans" "$tmpdir/no-prover.err" --set start_from=prefix
send_init
send '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_search_gaps","arguments":{"file":"src/HScript.sml","theorems":["MEM_APPEND_GAP","LENGTH_FILTER_GAP"]}}}'
wait_id 2 60
wait_findings_settled 3 "MEM_APPEND_GAP,LENGTH_FILTER_GAP" 120
stop_server

if ! python3 - "$noprover_ans" <<'PY'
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

def strings(obj):
    if isinstance(obj, str):
        yield obj
    elif isinstance(obj, dict):
        for value in obj.values():
            yield from strings(value)
    elif isinstance(obj, list):
        for value in obj:
            yield from strings(value)

result_json("2")
status_ids = sorted(int(k) for k in answers if int(k) > 2)
assert status_ids, sorted(answers)
a = result_json(str(status_ids[-1]))
findings = {f["theorem"]: f for f in a.get("findings", [])
            if f.get("theorem") in ("MEM_APPEND_GAP", "LENGTH_FILTER_GAP")}
assert set(findings) == {"MEM_APPEND_GAP", "LENGTH_FILTER_GAP"}, findings
for name in ("MEM_APPEND_GAP", "LENGTH_FILTER_GAP"):
    f = findings[name]
    assert f.get("status") == "open", f
    assert any("holyhammer: no prover" in s for s in strings(f)), f
PY
then
  echo "holyHammer no-prover assertions failed" >&2
  cat "$noprover_ans" >&2; tail -n 30 "$tmpdir/no-prover.err" >&2; exit 1
fi

# --- 3. Theory start, an outside-project worktree path, and modern z3/vampire
# wrappers: close a simple goal through stage 4 in each case.
assert_closed() {
  local ans=$1 theorem=$2 want_tactic=${3:-}
  if ! python3 - "$ans" "$theorem" "$want_tactic" <<'PY'
import json, sys
answers = {}
for raw in open(sys.argv[1]):
    try: obj = json.loads(raw)
    except Exception: continue
    if "id" in obj: answers[str(obj["id"])] = obj
wanted = sys.argv[2]
want_tactic = sys.argv[3]
ids = sorted(int(k) for k in answers if int(k) > 2)
assert ids, sorted(answers)
res = answers[str(ids[-1])]["result"]
assert not res.get("isError"), (str(ids[-1]), res)
a = json.loads(res["content"][0]["text"])
seen = {f["theorem"]: f for f in a.get("findings", [])}
assert wanted in seen, seen
f = seen[wanted]
assert f.get("status") == "closed", f
assert f.get("stage") == 4, f
if want_tactic:
    assert want_tactic in (f.get("tactic") or ""), f
PY
  then
    echo "stage-4 assertion failed for $theorem in $ans" >&2
    cat "$ans" >&2; exit 1
  fi
}

write_manifest() {
  local provers=$1 when=${2:-request}
  cp "$tmpdir/manifest.base" "$project/holproject.toml"
  cat >> "$project/holproject.toml" <<TOML

[mcp.background]
enabled = true
when = "$when"
closers = ["ALL_TAC"]
project_closers = []
applicable_top = 0
holyhammer = true
provers = $provers
attempt_ms = 20000
gap_ms = 60000
total_ms = 180000
max_workers = 1
TOML
}

write_manifest "{eprover = \"$eprover_path\"}"
(cd "$project" && "$HOLBUILD_BIN" build HTheory > /dev/null)

theory_ans=$tmpdir/theory-start.jsonl
start_server "$theory_ans" "$tmpdir/theory-start.err"
send_init
send '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_search_gaps","arguments":{"file":"src/HScript.sml","theorems":["TAUT_GAP"]}}}'
wait_id 2 60
wait_findings_settled 3 "TAUT_GAP" 120
stop_server
assert_closed "$theory_ans" "TAUT_GAP"

outside=$tmpdir/outside
mkdir -p "$outside/src"
cp "$project/holproject.toml" "$outside/holproject.toml"
cp "$project/src/HScript.sml" "$outside/src/HScript.sml"
outside_ans=$tmpdir/outside.jsonl
start_server "$outside_ans" "$tmpdir/outside.err"
send_init
send "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_search_gaps\",\"arguments\":{\"file\":\"$outside/src/HScript.sml\",\"theorems\":[\"TAUT_GAP\"]}}}"
wait_id 2 60
wait_findings_settled 3 "TAUT_GAP" 180 "$outside/src/HScript.sml"
stop_server
assert_closed "$outside_ans" "TAUT_GAP"

for prover in z3 vampire; do
  if ! command -v "$prover" > /dev/null 2>&1; then continue; fi
  prover_path=$(command -v "$prover")
  write_manifest "{$prover = \"$prover_path\"}"
  theorem=TAUT_GAP; want_tactic=
  if [ "$prover" = vampire ]; then
    theorem=LENGTH_FILTER_GAP; want_tactic=LENGTH_FILTER_LEQ
  fi
  p_ans=$tmpdir/prover-$prover.jsonl
  start_server "$p_ans" "$tmpdir/prover-$prover.err"
  send_init
  send "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"hol_search_gaps\",\"arguments\":{\"file\":\"src/HScript.sml\",\"theorems\":[\"$theorem\"]}}}"
  wait_id 2 60
  wait_findings_settled 3 "$theorem" 120
  stop_server
  assert_closed "$p_ans" "$theorem" "$want_tactic"
done

# --- 3b. Script header `Theory NAME` (fagt syntax, not new_theory) must name
# the worker target, not the file stem.  Build it, edit it so the start plan is
# prefix (as a worktree's modified script is), and check a theorem.
cat > "$project/src/FHeadScript.sml" <<'SML'
Theory FHead
Ancestors bool

Theorem header_taut:
  !p. p ==> p
Proof
  cheat
QED
SML
(cd "$project" && "$HOLBUILD_BIN" build FHeadTheory > /dev/null)
printf '\n(* edited for prefix start *)\n' >> "$project/src/FHeadScript.sml"
write_manifest "{eprover = \"$eprover_path\"}"
header_ans=$tmpdir/header.jsonl
start_server "$header_ans" "$tmpdir/header.err"
send_init
send '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/FHeadScript.sml","theorem":"header_taut"}}}'
wait_id 2 120
stop_server
if ! python3 - "$header_ans" <<'PY'
import json, sys
answers = {}
for raw in open(sys.argv[1]):
    try: obj = json.loads(raw)
    except Exception: continue
    if "id" in obj: answers[str(obj["id"])] = obj
res = answers["2"]["result"]
assert not res.get("isError"), res
a = json.loads(res["content"][0]["text"])
assert a.get("status") == "has_cheat", a
PY
then
  echo "header-theory hol_check assertions failed" >&2
  cat "$header_ans" >&2; tail -n 30 "$tmpdir/header.err" >&2; exit 1
fi

# --- 4. Watch mode: hol_check registers the file; the watcher starts the job
# without hol_search_gaps; an edit cancels the old hash and starts a new one.
write_manifest "{eprover = \"$eprover_path\"}" watch
watch_ans=$tmpdir/watch.jsonl
start_server "$watch_ans" "$tmpdir/watch.err"
send_init
send '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hol_check","arguments":{"file":"src/HScript.sml","theorem":"TAUT_GAP"}}}'
wait_id 2 60
wait_findings_settled 3 "TAUT_GAP" 120
printf '\n(* watcher edit *)\n' >> "$project/src/HScript.sml"
wait_findings_settled 40 "TAUT_GAP" 120
stop_server
assert_closed "$watch_ans" "TAUT_GAP"

for _ in $(seq 1 100); do
  [[ -z "$(leftovers)" ]] && break
  sleep 0.1
done
if [[ -n "$(leftovers)" ]]; then
  echo "holyHammer search left worker processes: $(leftovers)" >&2
  ps -axo pid=,comm=,args= | grep -F 'mcp_worker/bootstrap.sml' >&2 || true
  exit 1
fi

after_listing=$(provers_listing)
if [[ "$after_listing" != "$before_listing" ]]; then
  echo "the shared HOL toolchain's provers directory changed" >&2
  diff -u <(printf '%s\n' "$before_listing") <(printf '%s\n' "$after_listing") >&2 || true
  exit 1
fi

prover_dirs=$(find "$HOLBUILD_CACHE/mcp/provers" -mindepth 1 -maxdepth 1 2>/dev/null || true)
if [[ -n "$prover_dirs" ]]; then
  echo "per-session prover directories were left behind: $prover_dirs" >&2
  exit 1
fi

echo "mcp-hammer: ok"
