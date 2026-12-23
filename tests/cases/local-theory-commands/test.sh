#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

tmp=$(make_temp_dir)
trap 'cleanup_test_server "$tmp" "${server_pid:-}" "$?"' EXIT
write_simple_project "$tmp/project" local-theory-commands
link_hol_toolchain_cache "$tmp/cache"
cd "$tmp/project"
cat >> holproject.toml <<'TOML'
roots = ["ChildTheory", "UnusedLib"]

[build.groups.requested]
include_globs = ["src/MiddleScript.sml"]
TOML

cat > src/SharedLib.sml <<'SML'
fun holbuild_extra_deps (_ : string list) = ();
val _ = holbuild_extra_deps ["../data/table"];
structure SharedLib = struct fun identity x = x end
SML
cat > src/LocalLib.sml <<'SML'
structure LocalLib = struct val identity = SharedLib.identity end
SML
cat > src/UnusedLib.sml <<'SML'
structure UnusedLib = struct val unused = () end
SML
mkdir -p data
printf '%s\n' fixture > data/message
printf '%s\n' library > data/table
cat > src/ParentScript.sml <<'SML'
fun holbuild_extra_deps (_ : string list) = ();
val _ = holbuild_extra_deps ["../data/message"];
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Parent";
val _ = LocalLib.identity ();
Definition parent_def:
  parent = T
End
Theorem parent_true: parent
Proof
  simp[parent_def]
QED
val _ = export_theory ();
SML
cat > src/MiddleScript.sml <<'SML'
open HolKernel Parse boolLib bossLib listRangeTheory;
val _ = new_theory "Middle";
val _ = ParentFacts.fact;
Definition middle_def:
  middle = parent
End
Theorem middle_true: middle
Proof
  simp[middle_def, ParentFacts.fact]
QED
val _ = export_theory ();
SML
cat > src/ParentFacts.sig <<'SML'
signature ParentFacts = sig val fact : Thm.thm end
SML
cat > src/ParentFacts.sml <<'SML'
structure ParentFacts :> ParentFacts = struct val fact = ParentTheory.parent_true end
SML
cat > src/ChildScript.sml <<'SML'
open HolKernel Parse boolLib bossLib MiddleTheory;
val _ = new_theory "Child";
Theorem child_true: middle
Proof
  simp[middle_true]
QED
val _ = export_theory ();
SML

managed_holdir=$("$HOLBUILD_BIN" --cache-dir "$tmp/cache" buildhol | tail -n 1)
"$HOLBUILD_BIN" --cache-dir "$tmp/cache" plan --holdir "$managed_holdir" --json --skip-checkpoints > "$tmp/plan.json"
"$HOLBUILD_BIN" plan --json --cache-dir "$tmp/cache" --skip-checkpoints --tactic-timeout 25 @requested > "$tmp/timeout.json"
"$HOLBUILD_BIN" plan --json --cache-dir "$tmp/cache" --tactic-timeout 0.000001 ParentTheory > "$tmp/tiny-timeout.json"
plan() {
  "$HOLBUILD_BIN" plan --json --cache-dir "$tmp/cache" --skip-checkpoints "$@"
}
plan --goal-differences > "$tmp/goal-differences.json"
plan --context 'hol:*' --load boolLib > "$tmp/toolchain.json"
plan --context hol:bool --stage hol:list --stage Unavailable > "$tmp/no-stage.json"
plan --context hol:bool --stage Middle --load ParentFacts --load boolLib > "$tmp/staged.json"
plan --context hol:bool --context local-theory-commands:MiddleTheory \
  --load local-theory-commands:ParentFacts > "$tmp/contexts.json"
plan MiddleTheory ParentFacts > "$tmp/targets.json"
plan ChildTheory ParentFacts > "$tmp/transitive-targets.json"
plan --load ParentFacts > "$tmp/loaded.json"
printf '\n(* A transitive input changed. *)\n' >> src/SharedLib.sml
"$HOLBUILD_BIN" plan --json --cache-dir "$tmp/cache" --skip-checkpoints > "$tmp/changed.json"

python3 - "$tmp" "$managed_holdir" <<'PY'
import json
from machine_plan import decode_plan, load_plan
from pathlib import Path
import re
import sys

temp = Path(sys.argv[1])
theories = sorted(path.stem for path in (Path(sys.argv[2]) / "sigobj").glob("*Theory.uo")
                  if path.stem != "Theory")
assert "boolTheory" in theories and "listTheory" in theories

def plan(file):
    lines = (temp / file).read_text().splitlines()
    assert len(lines) == 1, lines
    wire = json.loads(lines[0])
    assert len(wire["strings"]) == len(set(wire["strings"]))
    assert len(wire["lists"]) == len(set(map(tuple, wire["lists"])))
    graph = decode_plan(wire)
    assert set(graph) == {"api_version", "type", "minimum_version", "toolchain", "request",
                          "nodes", "records", "entry_sources", "guards", "load_index", "pipeline_switch", "config_environment",
                          "slice_compatible", "load_index_key", "plan_deps_key", "roots", "split_libraries"}
    assert graph["api_version"] == 3 and graph["type"] == "plan" and graph["slice_compatible"]
    assert re.fullmatch(r"\d+\.\d+\.\d+", graph["minimum_version"])
    for name in ("load_index_key", "plan_deps_key"):
        assert re.fullmatch(r"[0-9a-f]{64}", graph[name])
    toolchain = graph["toolchain"]
    assert set(toolchain) == {"git", "rev", "kernel", "theory_key", "exact_key", "base_state", "heap_runtime",
                              "analysis_key", "theories", "install_key"}
    assert toolchain["install_key"] == Path(sys.argv[2]).parent.name
    assert toolchain["theories"] == theories
    for name in ("theory_key", "exact_key", "base_state", "analysis_key"):
        assert re.fullmatch(r"[0-9a-f]{64}", toolchain[name])
    nodes = graph["nodes"]
    records = {row["key"]: row for row in graph["records"]}
    assert len(records) == len(graph["records"])
    for row in records.values():
        assert set(row["edges"]) <= records.keys()
        for entry in [row["facts"]["file"], *row["extra_inputs"]]:
            assert re.fullmatch(r"[0-9a-f]{64}", entry["sha256"])
            assert all(part not in ("", ".", "..") for part in entry["path"].split("/")), entry
    for node in nodes:
        assert set(node) == {"key", "id", "stem", "input_key", "self_key", "deps_key", "run_contract",
                             "target", "edges", "pipeline", "reuse", "libraries", "preload_order_lines",
                             "descriptor"}
        assert node["descriptor"].splitlines()[0] == "holbuild-theory-descriptor-v2"
        assert set(node["reuse"]) == {"proof_timeout", "extra_outputs", "require_trace"}
        assert isinstance(node["pipeline"], bool) and isinstance(node["target"], bool)
        assert all(0 <= index < len(nodes) for index in node["edges"])
        for name in ("input_key", "self_key", "deps_key", "run_contract"):
            assert re.fullmatch(r"[0-9a-f]{64}", node[name])
        assert all(part not in ("", ".", "..") for part in node["stem"].split("/"))
        assert records[node["key"]]["input_key"] == node["input_key"]
        assert all(records[key]["kind"] in ("sml", "sig") for key in node["libraries"])
    return {n["id"]: n for n in nodes}, nodes

initial, order = plan("plan.json")
differences, _ = plan("goal-differences.json")
assert differences.keys() == initial.keys()
for name, node in differences.items():
    original = initial[name]
    assert node["run_contract"] != original["run_contract"], (name, node["run_contract"])
    assert node["input_key"] == original["input_key"], name

assert plan("toolchain.json")[1] == plan("no-stage.json")[1] == []
assert json.loads((temp / "toolchain.json").read_text())["toolchain"] == \
       json.loads((temp / "plan.json").read_text())["toolchain"]
ordinary_cone = plan("targets.json")[1]
assert [node["id"] for node in ordinary_cone] == ["ParentTheory", "MiddleTheory"]
assert plan("transitive-targets.json")[1] == order
assert plan("staged.json")[1] == plan("contexts.json")[1] == ordinary_cone
assert [node["id"] for node in plan("loaded.json")[1]] == ["ParentTheory"]
timeout, _ = plan("timeout.json")
tiny_timeout, _ = plan("tiny-timeout.json")
assert tiny_timeout["ParentTheory"]["reuse"]["proof_timeout"] == 0.000001
changed, _ = plan("changed.json")
assert initial["ParentTheory"]["self_key"] != changed["ParentTheory"]["self_key"]
assert initial["ChildTheory"]["self_key"] != changed["ChildTheory"]["self_key"]
assert initial["ParentTheory"]["run_contract"] != timeout["ParentTheory"]["run_contract"]
assert {name for name, node in initial.items() if node["target"]} == {"ChildTheory"}
assert {name for name, node in timeout.items() if node["target"]} == {"MiddleTheory"}
assert timeout["ParentTheory"]["reuse"]["proof_timeout"] == 25
assert [order[i]["id"] for i in initial["ChildTheory"]["edges"]] == ["MiddleTheory"]
records = {row["key"]: row for row in load_plan((temp / "plan.json").read_text())["records"]}

def files(row):
    return row["facts"]["file"]["path"], [item["path"] for item in row["extra_inputs"]]

parent = initial["ParentTheory"]
assert files(records[parent["key"]]) == ("src/ParentScript.sml", ["data/message"])
assert [files(records[key]) for key in parent["libraries"]] == [
    ("src/SharedLib.sml", ["data/table"]),
    ("src/LocalLib.sml", []),
]
assert "listRangeTheory" not in initial
child = initial["ChildTheory"]
assert files(records[child["key"]]) == ("src/ChildScript.sml", [])
assert [files(records[key]) for key in child["libraries"] if records[key]["extra_inputs"]] == [
    ("src/SharedLib.sml", ["data/table"]),
]
(temp / "parent-key").write_text(changed["ParentTheory"]["input_key"])
(temp / "middle-key").write_text(changed["MiddleTheory"]["input_key"])
PY

reject_command() {
  local diagnostic=$1
  shift
  local code=0
  "$@" > "$tmp/rejected" 2> "$tmp/rejected.log" || code=$?
  if [[ $code != 4 ]]; then
    echo "$* exited $code, expected 4" >&2
    cat "$tmp/rejected.log" >&2
    exit 1
  fi
  test ! -s "$tmp/rejected"
  require_grep "$diagnostic" "$tmp/rejected.log"
}

reject_plan() {
  local diagnostic=$1
  shift
  reject_command "$diagnostic" plan "$@"
}

reject_plan 'unknown build target: MissingTheory' MissingTheory
reject_plan 'goal-differences requires proof steps' --skip-proof-steps --goal-differences ParentTheory
reject_plan 'build target path is not a known source' src/MissingScript.sml
reject_plan 'unknown group' @missing
reject_plan 'No planned theory loads: ParentFacts' ParentFacts
reject_plan 'No planned theory loads: UnusedLib' ChildTheory UnusedLib
for invalid in --scratch-input --tool-cache --max-heap; do
  reject_plan "plan .* $invalid" "$invalid" 100 ParentTheory
done
reject_plan 'positive integer' --max-heap invalid ParentTheory
reject_command 'positive integer' "$HOLBUILD_BIN" --json -j0 plan ParentTheory
reject_command 'positive integer' "$HOLBUILD_BIN" --child-charge=0 plan --json ParentTheory
reject_command 'remote cache URL must not be empty' "$HOLBUILD_BIN" --remote-cache= plan --json ParentTheory
cp holproject.toml "$tmp/valid-project.toml"
printf '\n[broken\n' >> holproject.toml
reject_plan 'invalid TOML' ParentTheory
cp "$tmp/valid-project.toml" holproject.toml
cat >> holproject.toml <<'TOML'

[actions.MissingTheory]
impure = true
TOML
reject_plan 'action policy references unknown target .*:MissingTheory' ParentTheory
cp "$tmp/valid-project.toml" holproject.toml
cat >> holproject.toml <<'TOML'

[actions.ParentTheory]
deps = ["Missing"]
TOML
reject_plan 'unresolved action dependency Missing' ParentTheory
cp "$tmp/valid-project.toml" holproject.toml
cat >> holproject.toml <<'TOML'

[actions.ParentTheory]
deps = ["ChildTheory"]

[actions.ChildTheory]
deps = ["ParentTheory"]
TOML
reject_plan 'dependency cycle: ParentTheory -> ChildTheory -> ParentTheory' ParentTheory
run_code=0
"$HOLBUILD_BIN" --cache-dir "$tmp/cache" run --from ParentTheory src/ChildScript.sml \
  > "$tmp/run-from.log" 2>&1 || run_code=$?
test "$run_code" = 1
require_grep '^holbuild: --from ParentTheory: dependency cycle:' "$tmp/run-from.log"
sed 's/^members = .*/members = ["src", "missing-member"]/' "$tmp/valid-project.toml" > holproject.toml
reject_plan 'member does not exist: .*missing-member' ParentTheory
sed 's/^roots = .*/roots = ["src\/MissingScript.sml"]/' "$tmp/valid-project.toml" > holproject.toml
reject_plan 'unknown build root: .*:src/MissingScript.sml' ParentTheory
cp "$tmp/valid-project.toml" holproject.toml
cat >> holproject.toml <<'TOML'

[[generate]]
name = "broken"
deps = ["missing"]
command = ["true"]
outputs = ["src/Generated.sml"]
TOML
reject_plan 'generator broken depends on unknown generator missing' ParentTheory
mv "$tmp/valid-project.toml" holproject.toml

for selector in --context --load --stage; do
  reject_plan "cannot combine positional targets" ParentTheory "$selector" Middle
  reject_plan "requires a value" "$selector"
done
reject_plan "requires the single context hol:bool" --context 'hol:*' --stage Middle
reject_plan "wrong:MiddleTheory is not a theory" --context wrong:MiddleTheory
reject_plan "ParentFacts is not a theory" --context ParentFacts
reject_plan "wrong:ParentFacts is not a loadable object" --load wrong:ParentFacts
reject_plan "MiddleTheory is not a loadable object" --load MiddleTheory

key=$(cat "$tmp/parent-key")
"$HOLBUILD_BIN" run-theory --cache-dir "$tmp/cache" --skip-checkpoints \
  --target ParentTheory --input-key "$key" --event-fd 1 > "$tmp/events" || { cat "$tmp/events" >&2; exit 1; }
python3 - "$tmp" "$key" <<'PY'
import hashlib
import json
from pathlib import Path
import sys

temp, key = Path(sys.argv[1]), sys.argv[2]
events = [json.loads(line) for line in (temp / "events").read_text().splitlines()]
assert events[-2]["type"] == "verdict" and events[-2]["ok"], events
assert "failure_kind" not in events[-2], events[-2]
assert events[-2]["hol_start_ms"] is not None and events[-2]["proof_exec_us"] >= 0, events
assert any(event["type"] == "deps_loaded" for event in events), events
outputs = events[-1]
assert outputs["type"] == "outputs" and outputs["input_key"] == key, events
action = temp / "cache" / "actions" / key
manifest = (action / "manifest").read_bytes()
assert outputs["manifest_sha256"] == hashlib.sha256(manifest).hexdigest()
assert outputs["cutoff"] == json.loads((action / "cutoff").read_bytes())
PY

# run-theory reads no remote cache: a parent only there is a missing input.
start_remote_cache_server "$tmp/remote" "$tmp/server"
mkdir -p "$tmp/remote/ac" "$tmp/remote/cas"
python3 "$SCRIPT_DIR/../../fixtures/remote_cache_entry.py" "$tmp/cache" "$key" "$tmp/remote/cas" \
  "$tmp/remote/ac/$(exec_action_cache_key "$key")"
mkdir "$tmp/offline"
cp holproject.toml "$tmp/offline/"
cp -R src data "$tmp/offline/"
link_hol_toolchain_cache "$tmp/offline-cache"
rc=0
(cd "$tmp/offline" && HOLBUILD_REMOTE_CACHE_URL=$remote_url "$HOLBUILD_BIN" run-theory --cache-dir "$tmp/offline-cache" \
  --holdir "$managed_holdir" --skip-checkpoints --target MiddleTheory --input-key "$(cat "$tmp/middle-key")" \
  --event-fd 1) > "$tmp/offline-events" || rc=$?
[[ $rc == 3 ]] || { echo "run-theory with a parent only in the remote cache exited $rc" >&2; cat "$tmp/offline-events" >&2; exit 1; }
require_grep "\"theory $key\"" "$tmp/offline-events"
[[ ! -s "$request_log" ]] || { echo "run-theory contacted the remote cache:" >&2; cat "$request_log" >&2; exit 1; }

# Test both publishers from source in separate build roots.
mkdir "$tmp/ordinary"
cp holproject.toml "$tmp/ordinary/"
cp -R src data "$tmp/ordinary/"
link_hol_toolchain_cache "$tmp/ordinary-cache"
(cd "$tmp/ordinary" && "$HOLBUILD_BIN" --cache-dir "$tmp/ordinary-cache" build --skip-checkpoints ParentTheory)
cmp "$tmp/cache/actions/$key/manifest" "$tmp/ordinary-cache/actions/$key/manifest"

plan ParentTheory > "$tmp/parent-plan.json"
plan --plan-out "$tmp/parent.handoff" ParentTheory > "$tmp/parent-handoff.json"
cmp "$tmp/parent-plan.json" "$tmp/parent-handoff.json"
mkdir "$tmp/handoff"
cp holproject.toml "$tmp/handoff/"
cp -R src data "$tmp/handoff/"
link_hol_toolchain_cache "$tmp/handoff-cache"
(cd "$tmp/handoff" && HOLBUILD_TIMING_LOG="$tmp/handoff.time" "$HOLBUILD_BIN" run-theory \
  --cache-dir "$tmp/handoff-cache" --skip-checkpoints --plan "$tmp/parent.handoff" \
  --target ParentTheory --input-key "$key" --event-fd 1) > "$tmp/handoff-events"
require_no_grep 'name=build.plan' "$tmp/handoff.time"
cmp "$tmp/cache/actions/$key/manifest" "$tmp/handoff-cache/actions/$key/manifest"
cmp "$tmp/cache/actions/$key/cutoff" "$tmp/handoff-cache/actions/$key/cutoff"
cmp ".holbuild/dep/local-theory-commands/src/ParentScript.sml.key" \
  "$tmp/handoff/.holbuild/dep/local-theory-commands/src/ParentScript.sml.key"
for ext in dat sig sml; do
  cmp ".holbuild/obj/src/ParentTheory.$ext" "$tmp/handoff/.holbuild/obj/src/ParentTheory.$ext"
done

# A toolchain input through a cache alias inside the project needs the
# selected toolchain even when run-theory has no explicit --holdir.
(
  cd "$tmp/handoff"
  ln -s "$tmp/handoff-cache" cache-alias
  ln -s "$managed_holdir/README.md" src/report.txt
  install_key=$(basename "$(dirname "$managed_holdir")")
  cat >> src/ParentScript.sml <<SML
val _ = holbuild_extra_deps ["../cache-alias/hol-toolchains/$install_key/hol/README.md"];
fun holbuild_extra_outputs (_ : string list) = ();
val _ = holbuild_extra_outputs ["report.txt"];
val _ = let val out = TextIO.openOut "report.txt"
        in TextIO.output (out, "project output"); TextIO.closeOut out end;
SML
  "$HOLBUILD_BIN" --cache-dir "$PWD/cache-alias" plan --json --skip-checkpoints ParentTheory > "$tmp/tagged.json"
)
python3 - "$tmp/tagged.json" "$tmp/tagged.descriptor" <<'PY'
from machine_plan import load_plan
from pathlib import Path
import sys

plan = load_plan(Path(sys.argv[1]).read_bytes())
descriptor = next(node["descriptor"] for node in plan["nodes"] if node["id"] == "ParentTheory")
assert "$HOLDIR/README.md" in descriptor
assert "report.txt\x03src/report.txt\n" in descriptor
Path(sys.argv[2]).write_text(descriptor)
PY
(
  cd "$tmp/handoff"
  "$HOLBUILD_BIN" --cache-dir "$PWD/cache-alias" run-theory --skip-checkpoints \
    --descriptor "$tmp/tagged.descriptor" --event-fd 1
) > "$tmp/tagged-events" ||
  { cat "$tmp/tagged-events" >&2; exit 1; }
require_grep '"type":"outputs"' "$tmp/tagged-events"
[[ ! -L "$tmp/handoff/src/report.txt" ]]
require_grep '^project output$' "$tmp/handoff/src/report.txt"

python3 - "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" "$tmp" "$managed_holdir" <<'PY'
import fcntl
import hashlib
import json
from machine_plan import load_plan
import os
import re
import shlex
import shutil
from pathlib import Path
import signal
import subprocess
import sys
import time

bin_path, temp_path, holdir = sys.argv[1:]
temp = Path(temp_path)
cache = temp / "cache"
has_modules = Path(holdir, "tools-poly/poly/theory_modules.ML").is_file()
base = [bin_path, "--cache-dir", str(cache)]
flags = ["--skip-checkpoints"]
plan = {n["id"]: n for n in load_plan((temp / "changed.json").read_text())["nodes"]}
keys = {name: node["input_key"] for name, node in plan.items()}
parent = keys["ParentTheory"]
middle = keys["MiddleTheory"]
parent_action = cache / "actions" / parent
manifest = (parent_action / "manifest").read_bytes()

def args(target, key, *extra, selected_holdir=holdir):
    run_flags = [] if "--probes-may-follow" in extra else flags
    holdir_flags = [] if selected_holdir is None else ["--holdir", selected_holdir]
    return [*base, "run-theory", *run_flags, *holdir_flags, "--target", target,
            "--input-key", key, "--event-fd", "1", *extra]

def run(target, key, *extra, expected=0, env=None, selected_holdir=holdir):
    command = args(target, key, *extra, selected_holdir=selected_holdir)
    result = subprocess.run(command, capture_output=True, text=True, timeout=30, env=env)
    assert result.returncode == expected, (result.returncode, result.stdout, result.stderr)
    return [json.loads(line) for line in result.stdout.splitlines()]

# 4294967298 would narrow to descriptor 2 in a C int.
result = subprocess.run(args("ParentTheory", parent, "--event-fd", "4294967298"), capture_output=True, text=True, timeout=15)
assert result.returncode == 4 and not result.stdout and "invalid --event-fd" in result.stderr, result
mismatch, = run("ParentTheory", parent, selected_holdir=str(temp), expected=4)
assert mismatch["type"] == "failed" and mismatch["kind"] == "rejected", mismatch
assert "--holdir must match" in mismatch["detail"], mismatch

for selectors, planner_flag in (
    ((), "--probes-may-follow"),
    (("MiddleTheory", "ChildTheory"), "--check-only"),
):
    path = temp / "ancestor.handoff"
    subprocess.run([*base, "plan", "--json", planner_flag, "--plan-out", str(path), *selectors],
                   check=True, capture_output=True, timeout=30)
    events = run("ParentTheory", parent, "--plan", str(path))
    assert events[-1]["type"] == "outputs" and events[-1]["input_key"] == parent, events
    assert (parent_action / "manifest").read_bytes() == manifest

empty_handoff = temp / "empty.handoff"
subprocess.run([*base, "plan", "--json", "--context", "hol:bool", "--plan-out", str(empty_handoff)],
               check=True, capture_output=True, timeout=30)
rejected, = run("ParentTheory", parent, "--plan", str(empty_handoff), expected=4)
assert rejected["kind"] == "rejected", rejected

handoff = temp / "parent.handoff"
for target, key, extra in (
    ("ParentTheory", "0" * 64, ()),
    ("MiddleTheory", middle, ()),
    ("ParentTheory", parent, ("--tactic-timeout", "1")),
):
    rejected, = run(target, key, "--plan", str(handoff), *extra, expected=4)
    assert rejected["kind"] == "rejected", rejected
tampered = temp / "tampered.handoff"
tampered.write_bytes(handoff.read_bytes() + b"extra")
rejected, = run("ParentTheory", parent, "--plan", str(tampered), expected=4)
assert rejected["kind"] == "rejected", rejected
input_path = Path("data/message")
original = input_path.read_bytes()
input_path.write_bytes(b"changed")
rejected, = run("ParentTheory", parent, "--plan", str(handoff), expected=4)
assert rejected["kind"] == "rejected", rejected
input_path.write_bytes(original)

# A configured root's dependency closure can set the target's budget without
# being part of the target's own action key.
project_manifest = Path("holproject.toml")
original_manifest = project_manifest.read_text()
project_manifest.write_text(original_manifest + '\n[build.root_tactic_timeouts]\nChildTheory = 0.1\n')
budget_handoff = temp / "budget.handoff"
plan_command = [*base, "plan", "--json", *flags]
before = load_plan(subprocess.check_output([*plan_command, "--plan-out", str(budget_handoff)]))
parent_before = next(node for node in before["nodes"] if node["id"] == "ParentTheory")
assert parent_before["reuse"]["proof_timeout"] == 0.1, parent_before
bridge = Path("src/MiddleScript.sml")
original_bridge = bridge.read_text()
bridge.write_text('open HolKernel;\nval _ = new_theory "Middle";\nval _ = export_theory ();\n')
after = load_plan(subprocess.check_output([*plan_command, "ParentTheory"]))["nodes"][-1]
assert after["input_key"] == parent_before["input_key"] == parent, after
assert after["reuse"]["proof_timeout"] == 2.5, after
rejected, = run("ParentTheory", parent, "--plan", str(budget_handoff), expected=4)
assert rejected["kind"] == "rejected" and "tactic timeout source changed" in rejected["detail"], rejected
bridge.write_text(original_bridge)
project_manifest.write_text(original_manifest)

missing, = run("ParentTheory", parent, "--cache-dir", str(temp / "empty-cache"), selected_holdir=None, expected=3)
assert missing["type"] == "failed" and missing["kind"] == "infra", missing
assert "HOL toolchain is not ready" in missing["detail"], missing

reader, writer = os.pipe()
os.close(reader)
try:
    broken = [*args("ParentTheory", parent)[:-1], str(writer)]
    result = subprocess.run(broken, pass_fds=(writer,), capture_output=True, text=True, timeout=15)
    assert result.returncode == 3, result
finally:
    os.close(writer)

def timed_out(_signum, _frame):
    raise TimeoutError("no theory event before the test deadline")

signal.signal(signal.SIGALRM, timed_out)

def ignore_event(event, send):
    pass

def streamed(target, key, *extra, react=None, early=(), prefix=(), on_start=None, env=None,
             command=None, cwd=None):
    with (temp / "streamed.stderr").open("w+") as diagnostics:
        controlled = react is not None or bool(early) or on_start is not None
        command = [*prefix, *(args(target, key, *extra) if command is None else command)]
        if controlled:
            command.extend(("--control-fd", "0"))
        process = subprocess.Popen(command, stdin=subprocess.PIPE if controlled else None,
                                   stdout=subprocess.PIPE, stderr=diagnostics, text=True, env=env, cwd=cwd)
        def send(type, **fields):
            process.stdin.write(json.dumps({"type": type, **fields}) + "\n")
            process.stdin.flush()
        events = []
        try:
            signal.alarm(90)
            for type, fields in early:
                send(type, **fields)
            if on_start is not None:
                on_start(process, send)
            for line in process.stdout:
                events.append(json.loads(line))
                if react is not None:
                    react(events[-1], send)
            code = process.wait(timeout=5)
        finally:
            signal.alarm(0)
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=10)
            process.stdout.close()
            if process.stdin is not None:
                process.stdin.close()
        diagnostics.seek(0)
        return code, events, diagnostics.read()

if sys.platform == "linux":
    watcher_script = Path("src/WatcherScript.sml")
    watcher_script.write_text("""open HolKernel Parse boolLib bossLib ParentTheory;
val dir = valOf (OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR");
val _ = new_theory "Watcher";
Theorem watcher_true: parent
Proof
  (fn goal => let
      val () = TextIO.closeOut (TextIO.openOut (OS.Path.concat (dir, "proving")))
      val () = TextIO.closeIn (TextIO.openIn (OS.Path.concat (dir, "release")))
    in ACCEPT_TAC parent_true goal end)
QED
val _ = export_theory ();
""")
    watcher = load_plan(subprocess.check_output([*base, "plan", "--json", *flags, "WatcherTheory"]))["nodes"][-1]

    def blocked(mode, *prefix, stdout=None):
        """Starts a run of WatcherTheory whose proof waits for its release FIFO.
        Its events go to the file events unless STDOUT is given."""
        tools = temp / f"{mode}-watcher"
        tools.mkdir()
        os.mkfifo(tools / "release")
        with (tools / "stderr").open("w") as diagnostics, (tools / "events").open("w") as events:
            process = subprocess.Popen(
                [*prefix, *args("WatcherTheory", watcher["input_key"], "--tool-cache-dir", str(tools))],
                stdout=stdout or events, stderr=diagnostics, text=True, start_new_session=True)
        return tools, process

    def await_proof(tools, process):
        signal.alarm(60)
        while not (tools / "proving").is_file():
            assert process.poll() is None, (process.returncode, (tools / "stderr").read_text())
            time.sleep(0.02)
        signal.alarm(0)

    def release(tools):
        signal.alarm(60)
        (tools / "release").open("w").close()
        signal.alarm(0)

    def unpublished():
        assert not (cache / "actions" / watcher["input_key"] / "manifest").exists()
        assert not Path(watcher["stem"] + ".dat").exists()

    tools, process = blocked("interrupted")
    try:
        await_proof(tools, process)
        os.kill(process.pid, signal.SIGTERM)
        process.wait(timeout=30)
    finally:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
    assert process.returncode == 3, (process.returncode, (tools / "events").read_text(), (tools / "stderr").read_text())
    unpublished()

    controlled_tools = temp / "controlled-live"
    controlled_tools.mkdir()
    os.mkfifo(controlled_tools / "release")

    def cancel_proof(event, send):
        if event["type"] == "tool_cache_need":
            send("tool_cache_ready", key=event["key"], found=False)
        if event["type"] == "deps_loaded":
            send("cancel")

    code, events, diagnostics = streamed("WatcherTheory", watcher["input_key"],
        "--tool-cache-dir", str(controlled_tools), react=cancel_proof,
        env={**os.environ, "HOLBUILD_PIPELINE": "off"})
    assert code == 3 and events[-1] == {"type": "abandoned", "why": "cancelled"}, (events, diagnostics)
    unpublished()

    if shutil.which("strace"):
        trace = temp / "wait.trace"

        def cancel_wait(process, send):
            while not trace.exists() or not any(
                "= -1 EAGAIN" in line and str(lock_path) in line
                for line in trace.read_text().splitlines()
            ):
                assert process.poll() is None, process.returncode
                time.sleep(0.02)
            send("cancel")

        private_cache = temp / "locked-toolchain"
        toolchains = private_cache / "hol-toolchains"
        (toolchains / ".locks").mkdir(parents=True)
        entry = Path(holdir).parent
        (toolchains / entry.name).symlink_to(entry, target_is_directory=True)
        usage = toolchains / ".locks" / f"hol-toolchain-{entry.name}.lock.usage"
        cooperation = temp / "cooperation"
        cooperation.mkdir()
        for lock_path, lock, syscall, options in (
            (usage, fcntl.lockf, "fcntl", ("--cache-dir", str(private_cache))),
            (cooperation / "lock", fcntl.flock, "flock",
             ("--cooperate-dir", str(cooperation), "--machine-max-mem", "1024", "--child-charge", "256")),
        ):
            trace.unlink(missing_ok=True)
            with lock_path.open("w") as held:
                lock(held, fcntl.LOCK_EX)
                code, events, diagnostics = streamed("ParentTheory", parent, "--force=theory", *options,
                    prefix=("strace", "-f", "-y", "-e", f"trace={syscall}", "-o", str(trace)),
                    on_start=cancel_wait)
            assert code == 3 and events == [{"type": "abandoned", "why": "cancelled"}], (events, diagnostics)

    watcher_script.unlink()

def plan_theory(target, *extra):
    graph = subprocess.check_output([*base, "plan", "--json", *extra, target])
    return next(node for node in load_plan(graph)["nodes"] if node["id"] == target)

edit_script = Path("src/EditScript.sml")
edit_input = Path("data/edit-input")
edit_input.write_text("original")
edit_script.write_text("""open HolKernel Parse boolLib bossLib ParentTheory;
fun holbuild_extra_deps (_ : string list) = ();
val _ = holbuild_extra_deps ["../data/edit-input"];
val _ = new_theory "Edit";
val edit_input = let val input = TextIO.openIn "../data/edit-input"
                 in TextIO.inputAll input before TextIO.closeIn input end;
val edit_aux = map OS.Process.getEnv ["HOLBUILD_TOOL_CACHE_DIR", "HOLBUILD_SCRATCH_INPUT"];
Theorem initial: parent
Proof
  ACCEPT_TAC parent_true
QED
Theorem changed: T /\\ T
Proof
  conj_tac
  >- simp[]
  >- cheat
QED
""")
if has_modules:
    # A state saved by an older holbuild may still let HOL write modules.
    edit_script.write_text(edit_script.read_text().replace(
        "val edit_input", "val _ = Meta.theoryModuleWriteLimit := 5;\nval edit_input", 1))
marked = "--probes-may-follow"
edit = plan_theory("EditTheory", marked)
old_sha = hashlib.sha256(edit_script.read_bytes()).hexdigest()
first = run("EditTheory", edit["input_key"], marked)
verdict = next(event for event in first if event["type"] == "verdict")
point, = [point for point in verdict["probe_points"] if "\tstate=saved" in point]
assert verdict["ok"] and verdict["proof_exec_us"] >= 0 and verdict["hol_start_ms"] >= 0, first

probe = temp / "probe.sml"
probe.write_text("""val SOME point = HolbuildProbePoints.saved_point ();
val [_] = #goals point;
val "original" = edit_input;
val _ = print "loaded saved goals\\n";
""" + ("val 0 = !Meta.theoryModuleWriteLimit;\n" if has_modules else ""))
result = subprocess.run(args("EditTheory", edit["input_key"], marked, "--probe-point", point,
                             "--probe-script", str(probe)), capture_output=True, text=True, timeout=30)
assert result.returncode == 0 and "loaded saved goals" in result.stderr, result
point_fields = dict(field.split("=", 1) for field in point.split("\t")[1:])
[probe_verdict] = [json.loads(line) for line in result.stdout.splitlines()]
assert probe_verdict["type"] == "verdict", probe_verdict
assert probe_verdict["restored_probe_point"] == point_fields["point"] + "." + point_fields["gen"], probe_verdict

aux_dir = temp / "probe-tools"
aux_dir.mkdir()
aux_file = aux_dir / "message"
aux_file.write_text("tool cache")
scratch_file = temp / "probe-scratch"
scratch_file.write_text("scratch input")
aux_flags = ("--tool-cache-dir", str(aux_dir), "--scratch-input", str(scratch_file))
ambient_aux = dict(os.environ, HOLBUILD_TOOL_CACHE_DIR=str(temp / "unused-tools"),
                   HOLBUILD_SCRATCH_INPUT=str(temp / "unused-scratch"))
with_aux = run("EditTheory", edit["input_key"], marked, "--force=theory", *aux_flags, env=ambient_aux)
aux_point, = [handle for event in with_aux if event["type"] == "verdict"
             for handle in event["probe_points"] if "\tstate=saved" in handle]
aux_probe = ("--probe-point", aux_point, "--probe-script", str(probe))
probe.write_text(f"""val paths = map OS.Process.getEnv ["HOLBUILD_TOOL_CACHE_DIR", "HOLBUILD_SCRATCH_INPUT"];
val [SOME "{aux_dir}", SOME "{scratch_file}"] = paths;
val true = paths = edit_aux;
""")
assert run("EditTheory", edit["input_key"], marked, *aux_flags, *aux_probe, env=ambient_aux)[-1]["ok"]
for path in (aux_file, scratch_file):
    old_content = path.read_text()
    path.write_text("changed")
    run("EditTheory", edit["input_key"], marked, *aux_flags, *aux_probe, expected=4, env=ambient_aux)
    path.write_text(old_content)

without_aux = run("EditTheory", edit["input_key"], marked, "--force=theory", env=ambient_aux)
plain_point, = [handle for event in without_aux if event["type"] == "verdict"
                for handle in event["probe_points"] if "\tstate=saved" in handle]
probe.write_text("""val [NONE, NONE] = edit_aux;
val [NONE, NONE] = map OS.Process.getEnv ["HOLBUILD_TOOL_CACHE_DIR", "HOLBUILD_SCRATCH_INPUT"];
""")
assert run("EditTheory", edit["input_key"], marked, "--probe-point", plain_point,
           "--probe-script", str(probe), env=ambient_aux)[-1]["ok"]
edit_input.write_text("changed")
changed_input = plan_theory("EditTheory", marked)
assert changed_input["input_key"] != edit["input_key"]
run("EditTheory", changed_input["input_key"], marked, "--probe-point", point, "--probe-script", str(probe), expected=4)
edit_input.write_text("original")
probe.write_text('val _ = raise Fail "probe script failed";\n')
events = run("EditTheory", edit["input_key"], marked, "--probe-point", point, "--probe-script", str(probe), expected=1)
assert [event["type"] for event in events] == ["verdict", "failed"], events
assert not events[0]["ok"] and events[1]["kind"] == "proof", events
assert "restored_probe_point" not in events[0], events
run("EditTheory", edit["input_key"], "--edit-base-sha", "broken", expected=4)
run("EditTheory", edit["input_key"], "--probe-point", point, expected=4)
run("EditTheory", edit["input_key"], "--probe-point", "broken", "--probe-script", str(probe), expected=4)
run("EditTheory", edit["input_key"], "--probe-point", point, "--probe-script", str(probe) + ".missing", expected=4)
fields = dict(field.split("=", 1) for field in point.split("\t")[1:])
generation = cache / "checkpoint-store" / fields["family"] / (fields["point"] + "." + fields["gen"] + ".gen")
generation.unlink()
run("EditTheory", edit["input_key"], "--probe-point", point, "--probe-script", str(probe), expected=3)

edit_script.write_text(edit_script.read_text().replace(">- cheat", ">- simp[]"))
edited = plan_theory("EditTheory", marked)
run("EditTheory", edited["input_key"], "--probe-point", point, "--probe-script", str(probe), expected=4)
warm = run("EditTheory", edited["input_key"], marked, "--edit-base-sha", old_sha)
assert next(event for event in warm if event["type"] == "verdict")["resume_kind"] == "context", warm
cold = run("EditTheory", edited["input_key"], marked, "--edit-base-sha", "0" * 64)
assert next(event for event in cold if event["type"] == "verdict")["resume_kind"] in (None, "deps"), cold
edit_script.unlink()

def poly_state(code):
    return subprocess.run(["poly", "-q", "--error-exit"], input=code, text=True,
                          check=True, capture_output=True, timeout=15).stdout

# Give both attempts one private view of the installed HOL states and theory data.
installed = Path(holdir).resolve()
session_toolchains = temp / "session-toolchains"
session_hol = temp / "session-install" / installed.parent.name / "hol"
session_hol.mkdir(parents=True)
session_toolchains.mkdir()
(session_toolchains / installed.parent.name).symlink_to(session_hol.parent, target_is_directory=True)
for entry in installed.parent.iterdir():
    if entry.name not in ("hol", "last-used"):
        (session_hol.parent / entry.name).symlink_to(entry)
for entry in installed.iterdir():
    if entry.name not in ("bin", "sigobj", "src"):
        (session_hol / entry.name).symlink_to(entry)
installed_states = [installed / "bin/hol.state"]
while installed_parent := poly_state(
        f'val _ = print (getOpt (PolyML.SaveState.showParent {json.dumps(str(installed_states[-1]))}, ""));'):
    installed_states.append(Path(installed_parent))
session_bin = session_hol / "bin"
session_bin.mkdir()
installed_names = {state.name for state in installed_states}
for entry in (installed / "bin").iterdir():
    if entry.name not in installed_names:
        (session_bin / entry.name).symlink_to(entry)
retry_startup = temp / "reject-native-startup"
rejected_startup = temp / "rejected-native-startup"
hol = session_bin / "hol"
real_hol = hol.resolve()
hol.rename(session_bin / "hol-original")
hol.write_text(f"""#!/bin/sh
if [ -f {shlex.quote(str(retry_startup))} ]; then
    previous=
    for arg do
        if [ "$previous" = --holstate ] && [ "$arg" = "$(cat {shlex.quote(str(retry_startup))})" ]; then
            touch {shlex.quote(str(rejected_startup))}
            printf "Couldn't load HOL base-state %s: injected startup failure\n" "$arg" >&2
            exit 1
        fi
        previous=$arg
    done
fi
exec {shlex.quote(str(real_hol))} "$@"
""")
hol.chmod(0o755)
for state in reversed(installed_states):
    shutil.copyfile(state, session_bin / state.name)
for child, installed_parent in zip(installed_states, installed_states[1:]):
    poly_state(f'val _ = PolyML.SaveState.renameParent {{child = {json.dumps(str(session_bin / child.name))}, '
               f'newParent = {json.dumps(str(session_bin / installed_parent.name))}}};')
for directory in ("sigobj", "src"):
    (session_hol / directory).mkdir()
    for entry in (installed / directory).iterdir():
        (session_hol / directory / entry.name).symlink_to(entry)

parent_uo = session_hol / "sigobj/listRangeTheory.uo"
installed_uo = parent_uo.resolve()
parent_uo.unlink()
parent_uo.symlink_to("../src/listRangeTheory.uo")
shutil.copyfile(installed_uo, session_hol / "src/listRangeTheory.uo")
parent_dat = session_hol / "src/listRangeTheory.dat"
parent_dat.write_bytes(installed_uo.with_suffix(".dat").read_bytes())
parent_dat.with_suffix(".sml").symlink_to(installed_uo.with_suffix(".sml"))
assert not parent_uo.with_suffix(".dat").exists()

session_roots = [temp / name for name in ("session-first", "session-second")]
session_caches = [temp / name for name in ("cache-first", "cache-second")]
session = temp / "session"
session.mkdir()
session_store = temp / "session-store"
session_store.mkdir()
(session / "checkpoint-store").symlink_to(session_store, target_is_directory=True)
worker_cache = temp / "worker-cache"
shared_stores = ("theory-modules", "checkpoint-store")
for name in shared_stores:
    (worker_cache / name).mkdir(parents=True)

def session_command(root, attempt_cache, *args, env=None):
    return subprocess.run([bin_path, "--cache-dir", str(attempt_cache), *args],
                          cwd=root, capture_output=True, text=True, timeout=90, env=env)

def write_modules(need, root, attempt_cache):
    result = session_command(root, attempt_cache, "--holdir", need["holdir"], "write-modules",
                             "--list", need["list"], "--event-fd", "1")
    assert result.returncode == 0, result
    written, = [json.loads(line) for line in result.stdout.splitlines()]
    assert written["type"] == "modules_written", written
    wanted = {row["key"]: row["name"] for row in need["modules"]}
    for row in written["modules"]:
        path = Path(row["path"])
        assert path.is_file() and path.parent.name == need["store"], (need["store"], row)
        assert path.name.split("-", 1)[1] == wanted[row["key"]], row
    return {wanted[row["key"]].split("-")[0]: Path(row["path"]) for row in written["modules"]}

def session_plan(root, attempt_cache, *extra, mark=True):
    marker = (marked,) if mark else ()
    planned = session_command(root, attempt_cache, "plan", "--json", *marker, "SessionTheory", *extra)
    assert planned.returncode == 0, planned
    keys = {node["id"]: node["input_key"] for node in load_plan(planned.stdout)["nodes"]}
    assert "integerTheory" in keys, keys
    return keys["SessionTheory"]

def session_run(root, attempt_cache, *extra, expected=0, selected_holdir=str(session_hol),
                handoff=None, session_dir=session, mark=True, env=None):
    target_key = session_plan(root, attempt_cache, mark=mark)
    marker = (marked,) if mark else ()
    session_flags = ("--session-checkpoints", str(session_dir)) if session_dir is not None else ()
    if handoff is not None:
        extra = (*extra, "--plan", str(handoff))
    result = session_command(root, attempt_cache, "run-theory", "--holdir", selected_holdir,
                             "--target", "SessionTheory", "--input-key", target_key,
                             "--event-fd", "1", *marker, *session_flags, *extra, env=env)
    events = [json.loads(line) for line in result.stdout.splitlines()]
    assert result.returncode == expected, (result.returncode, events, result.stderr)
    if expected:
        assert events[-1]["type"] == "failed", events
        return next(event for event in events if event["type"] == "verdict") if expected == 1 else events[-1]
    verdict, = [event for event in events if event["type"] == "verdict"]
    assert verdict["ok"] and all(type(value) is int for value in verdict["timings"].values()), events
    return verdict

session_source = """open HolKernel Parse boolLib bossLib ParentTheory listRangeTheory integerTheory;
val _ = LocalLib.identity ParentFacts.fact;
val delayed_load = Meta.qload;
val _ = new_theory "Session";
Theorem first: parent
Proof
  ACCEPT_TAC parent_true
QED
Theorem second: T /\\ T
Proof
  conj_tac >- simp[] >- cheat
QED
"""
for root, attempt_cache in zip(session_roots, session_caches, strict=True):
    root.mkdir()
    attempt_cache.mkdir()
    (attempt_cache / "hol-toolchains").symlink_to(cache / "hol-toolchains", target_is_directory=True)
    shutil.copy("holproject.toml", root)
    shutil.copytree("src", root / "src")
    shutil.copytree("data", root / "data")
    with (root / "src/ParentScript.sml").open("a") as script:
        script.write("""
fun holbuild_extra_outputs (_ : string list) = ();
val _ = holbuild_extra_outputs ["parent.txt"];
val _ = let val out = TextIO.openOut "parent.txt" in TextIO.closeOut out end;
""")
    parent_built = session_command(root, attempt_cache, "build", "ParentTheory", "integerTheory")
    assert parent_built.returncode == 0, parent_built
    (attempt_cache / "hol-toolchains").unlink()
    (attempt_cache / "hol-toolchains").symlink_to(session_toolchains, target_is_directory=True)
    for name in shared_stores:
        local_store = attempt_cache / name
        if local_store.exists():
            shutil.rmtree(local_store)
        local_store.symlink_to(worker_cache / name, target_is_directory=True)
    (root / "src/SessionScript.sml").write_text(session_source)

first_root, second_root = session_roots
first_cache, second_cache = session_caches
first_script = first_root / "src/SessionScript.sml"
second_script = second_root / "src/SessionScript.sml"
passing = session_source.replace(">- cheat", ">- simp[]")
second_holdir = second_cache / "hol-toolchains" / installed.parent.name / "hol"
session_handoff = temp / "session.handoff"
target_key = session_plan(first_root, first_cache, "--holdir", str(session_hol), "--plan-out", str(session_handoff))
assert session_plan(second_root, second_cache, "--holdir", str(second_holdir)) == target_key

scan_session = temp / "scan-session"
suffix_ran = temp / "session-suffix-ran"
scan_source = passing.replace(
    "  conj_tac",
    f"  (fn goal => (TextIO.closeOut (TextIO.openOut {json.dumps(str(suffix_ran))}); ALL_TAC goal)) >>\n  conj_tac",
)
first_script.write_text(scan_source)
scan_flags = ("--skip-checkpoints", "--scan-failures", "5")
session_run(first_root, first_cache, *scan_flags, session_dir=scan_session)
suffix_ran.unlink()
second_script.write_text(scan_source.replace("ACCEPT_TAC parent_true", 'FAIL_TAC "earlier proof failed"'))
scanned = session_run(second_root, second_cache, *scan_flags, session_dir=scan_session, expected=1)
assert scanned["scan_stop"] == "end_of_file" and "earlier proof failed" in scanned["detail"], scanned
assert not suffix_ran.exists(), "a completed proof ran after changing the project root"
second_script.write_text(session_source)

def fresh_run(label, *flags, source=passing, use_session=False, expected=0):
    second_script.write_text(f"(* {label} *)\n" + source)
    directory = temp / label if use_session else None
    return session_run(second_root, second_cache, *flags, expected=expected,
                       selected_holdir=str(second_holdir), session_dir=directory, mark=False)

if has_modules:
    first_script.write_text("(* Find the missing theory modules. *)\n" + passing)
    key = session_plan(first_root, first_cache, mark=False)
    code, events, diagnostics = streamed("SessionTheory", key, cwd=first_root, command=[
        bin_path, "--cache-dir", str(first_cache), "run-theory", "--holdir", str(session_hol),
        "--target", "SessionTheory", "--input-key", key, "--event-fd", "1", "--skip-checkpoints"])
    assert code == 0, (events, diagnostics)
    need, = [event for event in events if event["type"] == "modules_need"]
    assert not list(worker_cache.glob("theory-modules/*/*.pmo")), "a run-theory child wrote a module"
    assert "Parent" in write_modules(need, first_root, first_cache)
first_script.write_text(passing)
# A changed ctime voids a module's stamp, and the next checks read it whole.
module_ctimes = {path: path.stat().st_ctime_ns for path in worker_cache.glob("theory-modules/*/*.pmo")}
assert bool(module_ctimes) == has_modules
seed = session_run(first_root, first_cache, "--checkpoint-target", session_dir=None, mark=False)
assert {path: path.stat().st_ctime_ns for path in module_ctimes} == module_ctimes, "keeping the dependency heap touched its modules"
assert not seed["probe_points"] and "rstdepskb" not in seed["timings"], seed
heap, = worker_cache.glob("checkpoint-store/probe-deps-*/deps_loaded.save")
heap_stat = heap.stat()

for use_session, name in ((False, "ordinary"), (True, "fresh-session")):
    modules = fresh_run(name + "-modules", "--skip-checkpoints", use_session=use_session)
    if has_modules:
        assert modules["timings"]["holmodhitn"] > 0, modules

def snapshot(directory):
    if not directory.exists():
        return {}
    result = {}
    for path in (directory, *directory.rglob("*")):
        state = path.stat()
        result[path.relative_to(directory)] = (state.st_ino, state.st_mtime_ns, state.st_size)
    return result

project_checkpoints = second_root / ".holbuild/checkpoints"
project_before = snapshot(project_checkpoints)
store_before = snapshot(heap.parent)
heap_path_log = temp / "readonly-heap-path"
readonly_source = passing + f"""
val SOME loaded = List.find (fn path => OS.Path.file path = "deps_loaded.save")
                            (PolyML.SaveState.showHierarchy ());
val out = TextIO.openOut "{heap_path_log}";
val () = TextIO.output (out, loaded);
val () = TextIO.closeOut out;
"""
for use_session in (False, True):
    readonly = fresh_run("readonly-session" if use_session else "readonly-ordinary",
                         "--no-checkpoint-saves", source=readonly_source, use_session=use_session)
    assert readonly["resume_kind"] == "deps" and readonly["timings"]["rstdepskb"] > 0, readonly
    assert snapshot(project_checkpoints) == project_before, "read-only restore changed project checkpoints"
    assert snapshot(heap.parent) == store_before, "read-only restore changed the shared heap family"

cold_scratch = temp / "readonly-input"
cold_scratch.write_text("Use a different shared dependency heap key.")
cold = fresh_run("readonly-miss", "--no-checkpoint-saves",
                 "--scratch-input", str(cold_scratch))
assert cold["resume_kind"] is None and "rstdepskb" not in cold["timings"], cold
assert snapshot(project_checkpoints) == project_before
assert list(worker_cache.glob("checkpoint-store/probe-deps-*/deps_loaded.save")) == [heap]

if plan["ParentTheory"]["pipeline"]:
    second_script.write_text("(* Speculative build with a warm preload. *)\n" + passing)
    key = session_plan(second_root, second_cache, mark=False)
    command = [bin_path, "--cache-dir", str(second_cache), "run-theory", "--holdir", str(second_holdir),
               "--target", "SessionTheory", "--input-key", key, "--event-fd", "1"]

    code, events, diagnostics = streamed("SessionTheory", key, command=command, cwd=second_root,
                                         react=ignore_event, env={**os.environ, "HOLBUILD_PIPELINE": "on"})
    assert code == 0 and any(event["type"] == "outline_ready" for event in events), (events, diagnostics)
    verdict, = [event for event in events if event["type"] == "verdict"]
    assert verdict["ok"] and verdict["resume_kind"] is None and "rstdepskb" not in verdict["timings"], verdict
    assert "fallbackms" not in verdict["timings"], verdict
    assert snapshot(heap.parent) == store_before

    # The outline leaves first's proof reading the reference after the
    # theorem has replaced it with its own stub.
    second_script.write_text(passing.replace(
        "Theorem first:", "val selected = ref parent_true;\nTheorem first:", 1
    ).replace("ACCEPT_TAC parent_true\nQED", "ACCEPT_TAC (!selected)\nQED\nval _ = selected := first;", 1))
    key = session_plan(second_root, second_cache, mark=False)
    command[command.index("--input-key") + 1] = key
    code, events, diagnostics = streamed("SessionTheory", key, command=command, cwd=second_root,
                                         react=ignore_event, env={**os.environ, "HOLBUILD_PIPELINE": "on"})
    assert code == 0 and events[-1]["type"] == "outputs", (events, diagnostics)
    verdict, = [event for event in events if event["type"] == "verdict"]
    timing = verdict["timings"]
    assert verdict["ok"] and timing["fallback"] == 1 and 0 <= timing["fallbackadmit"] < timing["fallbackms"], verdict

ordinary = fresh_run("ordinary-preload")
assert ordinary["resume_kind"] == "deps" and ordinary["timings"]["rstdepskb"] > 0, ordinary

for flag, extra in (
    ("--force=theory", ("--checkpoint-target",)),
    ("--check-only", ()),
    ("--skip-checkpoints", ()),
):
    skipped = fresh_run(flag.removeprefix("--"), flag, *extra, use_session=True)
    assert skipped["resume_kind"] is None and "rstdepskb" not in skipped["timings"], skipped

config = second_root / "holproject.toml"
original = config.read_text()
config.write_text(original + "\n[actions.SessionTheory]\nimpure = true\n")
impure = fresh_run("impure", "--checkpoint-target", use_session=True, expected=4)
assert impure["kind"] == "rejected", impure
config.write_text(original)

declared = passing + """fun holbuild_extra_outputs (_ : string list) = ();
val () = holbuild_extra_outputs ["result.txt"];
val out = TextIO.openOut "result.txt";
val () = TextIO.output (out, "from the script");
val () = TextIO.closeOut out;
"""
extra = fresh_run("extra-output", source=declared, use_session=True)
assert extra["resume_kind"] == "deps" and extra["timings"]["rstdepskb"] > 0, extra
assert (second_root / "src/result.txt").read_text() == "from the script"

attempts = temp / "static-error-attempts"
static_source = passing + f"""
val count = TextIO.openAppend "{attempts}";
val () = TextIO.output (count, "run\\n");
val () = TextIO.closeOut count;
val bad : int = "static error";
"""
error = fresh_run("static-error", source=static_source, use_session=True, expected=1)
assert "static error" in error["detail"] and attempts.read_text().splitlines() == ["run"], error
assert error["resume_kind"] == "deps" and error["timings"]["rstdepskb"] > 0, error
assert heap.stat().st_ino == heap_stat.st_ino and heap.stat().st_mtime_ns == heap_stat.st_mtime_ns
assert list(worker_cache.glob("checkpoint-store/probe-deps-*/deps_loaded.save")) == [heap]

objects = second_root / ".holbuild/obj"
hol_objects = second_root / ".holbuild/packages/hol/obj"
parent_extra = second_root / "src/parent.txt"

def remove_dependency_outputs():
    for directory in (objects, hol_objects):
        if directory.is_dir():
            shutil.rmtree(directory)
    parent_extra.unlink(missing_ok=True)

def assert_no_dependency_outputs():
    for directory in (objects, hol_objects):
        assert not list(directory.rglob("*.dat")) and not list(directory.rglob("*.uo"))
    assert not parent_extra.exists()

# Unmarked session checks retain a private failed prefix even on their first run.
edit_session = temp / "unmarked-edits"
save_pause = temp / "unmarked-save-pause"
save_pause.mkdir()
edit_env = {**os.environ, "HOLBUILD_TEST_FAILED_PREFIX_SAVE_PAUSE": str(save_pause),
            "HOLBUILD_CHECKPOINT_EVERY_CONTEXT": "1"}
edit_source = session_source.replace("ACCEPT_TAC parent_true", "cheat").replace(
    "conj_tac >- simp[] >- cheat", 'conj_tac >> FAIL_TAC "seed"')
session_base = session_bin / "hol.state"
base_stamp = session_base.stat()

def continuation_generation(index_text):
    name = next(line.split("=", 1)[1] for line in index_text.splitlines() if line.startswith("family="))
    family = edit_session / "checkpoint-store" / name
    generation, = family.glob("*.gen")
    return generation

def continuation(index_text):
    generation = continuation_generation(index_text)
    family = generation.parent
    rows = generation.read_text().splitlines()
    return [family / line.split()[1] for line in rows if line.startswith("state ")], [
        line.split()[-1] for line in rows if line.startswith("module ")]

previous_sha = None
for steps, failing in (('FAIL_TAC "seed"', True),
                       ('TRY (FAIL_TAC "one") >> FAIL_TAC "first edit"', True),
                       ('TRY (FAIL_TAC "one") >> TRY (FAIL_TAC "two") >> FAIL_TAC "second edit"', True),
                       ('TRY (FAIL_TAC "one") >> TRY (FAIL_TAC "two") >> simp[]', False)):
    second_script.write_text(edit_source.replace('FAIL_TAC "seed"', steps))
    source_sha = hashlib.sha256(second_script.read_bytes()).hexdigest()
    target_key = session_plan(second_root, second_cache, mark=False)
    index_files = list(edit_session.glob("checkpoint-store/checked-index.lease/*/current"))
    previous_index = index_files[0].read_bytes() if index_files else None
    (save_pause / "reached").unlink(missing_ok=True)
    (save_pause / "release").unlink(missing_ok=True)
    command = [bin_path, "--cache-dir", str(second_cache), "run-theory", "--holdir", str(second_holdir),
               "--target", "SessionTheory", "--input-key", target_key, "--event-fd", "1",
               "--session-checkpoints", str(edit_session)]
    if previous_sha is not None:
        command.extend(("--edit-base-sha", previous_sha))
        if failing:
            remove_dependency_outputs()

    def release_save(event, send):
        if event["type"] != "verdict":
            return
        assert event["probe_points"] == [] and event["ok"] != failing, event
        if failing:
            assert event["failure"] == "proof", event
            while not (save_pause / "reached").exists():
                time.sleep(0.01)
            current = list(edit_session.glob("checkpoint-store/checked-index.lease/*/current"))
            assert (current[0].read_bytes() if current else None) == previous_index
            (save_pause / "release").touch()

    try:
        code, events, log = streamed("SessionTheory", target_key, command=command, cwd=second_root,
                                     env=edit_env, react=release_save)
    finally:
        (save_pause / "release").touch()
    verdicts = [event for event in events if event["type"] == "verdict"]
    assert len(verdicts) == 1, (code, events, log)
    verdict = verdicts[0]
    current_base = session_base.stat()
    assert (current_base.st_ctime_ns, current_base.st_nlink) == (base_stamp.st_ctime_ns, base_stamp.st_nlink)
    if previous_sha is not None:
        assert verdict["resume_kind"] == "failed_prefix" and verdict["timings"]["resfpn"] == 1, events
        assert verdict["timings"].get("resdirectn", 0) == (0 if "first edit" in steps else 1), (events, log)
        assert verdict["timings"].get("rstdepskb", 0) > 0, (events, log)
        assert verdict["timings"].get("holrewoundn", 0) == 0, events
    if failing:
        if previous_sha is not None:
            assert_no_dependency_outputs()
        assert code == 1 and events[-1]["type"] == "failed", (events, log)
        assert events[-1]["kind"] == verdict["failure"] == "proof", events
    else:
        assert code == 0 and events[-1]["type"] == "outputs", (events, log)
    index, = edit_session.glob("checkpoint-store/checked-index.lease/*/current")
    assert f"source={source_sha}\n" in index.read_text(), index.read_text()
    generations = list(edit_session.glob("checkpoint-store/*/*.gen"))
    assert generations and all("continuation=true\n" in gen.read_text() for gen in generations)
    assert not list(edit_session.rglob("handles")) and "holbuild probe-point\t" not in log, log

    if previous_sha is None:
        chain, modules = continuation(index.read_text())
        assert has_modules == bool(modules), modules
        recorded = poly_state("\n".join(
            f'val _ = print (getOpt (PolyML.SaveState.showParent {json.dumps(str(path))}, "") ^ "\\n");'
            for path in chain)).splitlines()
        assert len(chain) >= 4 and recorded[-1] == "", recorded
        assert recorded[0] == str(chain[1]) and recorded[1] == str(chain[2]), recorded
        for name, parent_state in zip(recorded[:-1], chain[1:], strict=True):
            assert Path(name).is_file() and ".holbuild/stage" not in name, recorded
            if Path(name).parent == chain[0].parent:
                assert Path(name).samefile(parent_state), recorded
            else:
                assert Path(name).parent == session_bin and not Path(name).samefile(parent_state), recorded
                assert hashlib.sha256(Path(name).read_bytes()).hexdigest() == parent_state.name

        generation = continuation_generation(index.read_text())
        heap_binding = generation.with_suffix(".gen.deps-heap")
        heap_sha = heap_binding.read_text().strip()
        child = next(child for child, parent in zip(chain, chain[1:]) if parent.name == heap_sha)
        legacy = temp / "legacy.save"
        missing_parent = temp / "old-stage" / "deps_loaded.save"
        shutil.copyfile(child, legacy)
        poly_state(f'val _ = PolyML.SaveState.renameParent {{child = {json.dumps(str(legacy))}, '
                   f'newParent = {json.dumps(str(missing_parent))}}};')
        legacy_sha = hashlib.sha256(legacy.read_bytes()).hexdigest()
        legacy_leaf = generation.parent / legacy_sha
        legacy.rename(legacy_leaf)
        generation.write_text(generation.read_text().replace(f"state {child.name}\n", f"state {legacy_sha}\n"))
        heap_binding.unlink()

        failed_index = index.read_bytes()
        failed_source = second_script.read_bytes()
        def check_repair(tactic):
            try:
                second_script.write_text(edit_source.replace('FAIL_TAC "seed"', tactic))
                repaired_sha = hashlib.sha256(second_script.read_bytes()).hexdigest()
                repaired = session_run(second_root, second_cache, "--edit-base-sha", source_sha,
                                       session_dir=edit_session, selected_holdir=str(second_holdir), mark=False, env=edit_env)
                assert repaired["resume_kind"] != "failed_prefix", repaired
                assert (objects / "src/SessionTheory.dat").is_file()
                repaired_index = index.read_text()
                assert f"source={repaired_sha}\n" in repaired_index, repaired_index
                assert not any(line.startswith("failed-step ") for line in repaired_index.splitlines()), repaired_index
                second_script.write_bytes(second_script.read_bytes() + b"\nval _ = ();\n")
                after_repair = session_run(second_root, second_cache, "--check-only", "--edit-base-sha", repaired_sha,
                                           session_dir=edit_session, selected_holdir=str(second_holdir), mark=False, env=edit_env)
                assert after_repair["resume_kind"] == "context", after_repair
            finally:
                second_script.write_bytes(failed_source)
                index.write_bytes(failed_index)

        legacy_leaf.rename(legacy)
        try:
            legacy_leaf.write_bytes(b"truncated checkpoint")
            check_repair("simp[]")
        finally:
            legacy.replace(legacy_leaf)

        damaged_root = generation.parent / ("a" * 64)
        legacy_generation = generation.read_text()
        try:
            damaged_root.write_bytes(b"truncated installed checkpoint")
            generation.write_text(legacy_generation.replace(f"state {chain[-1].name}\n", f"state {damaged_root.name}\n"))
            check_repair("simp[] (* repair with a damaged installed ancestor *)")
        finally:
            generation.write_text(legacy_generation)
            damaged_root.unlink()

    if "second edit" in steps or not failing:
        current_index = index.read_bytes()
        chain, modules = continuation(previous_index.decode())

        def run_from_seed():
            index.write_bytes(previous_index)
            try:
                return streamed("SessionTheory", target_key, command=command, cwd=second_root, env=edit_env,
                                react=ignore_event)
            finally:
                index.write_bytes(current_index)

        def artifacts():
            return [(objects / "src" / f"SessionTheory.{ext}").read_bytes() for ext in ("sig", "sml", "dat")]

        def proof_failure(event):
            proof = event["proof_failure"]
            text = [line for line in event["detail"].splitlines()
                    if not line.startswith("theory modules: cache not enabled:")]
            return proof["theorem"], proof["declaration_line"], proof["exception"], text

        expected_outputs = None if failing else artifacts()
        leaf = chain[0]
        intact = leaf.with_suffix(".original")
        leaf.rename(intact)
        try:
            shutil.copyfile(intact, leaf)
            wrong_parent = leaf.with_suffix(".missing") if failing else chain[-1]
            poly_state(f'val _ = PolyML.SaveState.renameParent {{child = {json.dumps(str(leaf))}, '
                       f'newParent = {json.dumps(str(wrong_parent))}}};')
            fallback_code, fallback, fallback_log = run_from_seed()
            resumed, = [event for event in fallback if event["type"] == "verdict"]
            assert fallback_code == code and resumed["resume_kind"] == "failed_prefix", (fallback, fallback_log)
            assert "resdirectn" not in resumed["timings"] and resumed["ok"] == verdict["ok"], fallback
            if failing:
                assert proof_failure(resumed) == proof_failure(verdict), (resumed, verdict)
            else:
                assert artifacts() == expected_outputs
                for field in ("manifest_sha256", "cutoff"):
                    assert fallback[-1][field] == events[-1][field], (fallback, events)
        finally:
            intact.replace(leaf)

        if not failing:
            completed = second_script.read_bytes()
            try:
                second_script.write_bytes(completed + b"\nval _ = ();\n")
                after_repair = session_run(second_root, second_cache, "--check-only", "--edit-base-sha", source_sha,
                                           session_dir=edit_session, selected_holdir=str(second_holdir), mark=False, env=edit_env)
                assert after_repair["resume_kind"] == "context", after_repair
                assert after_repair["timings"]["resctxn"] == 1, after_repair
                assert after_repair["timings"].get("rstdepskb", 0) > 0, after_repair
            finally:
                second_script.write_bytes(completed)
                index.write_bytes(current_index)

            replacement = session_bin / "hol.state.replacement"
            shutil.copyfile(session_base, replacement)
            replacement.replace(session_base)
            assert session_base.stat().st_ino != base_stamp.st_ino
            fallback_code, fallback, fallback_log = run_from_seed()
            resumed, = [event for event in fallback if event["type"] == "verdict"]
            assert fallback_code == 0 and resumed["resume_kind"] == "failed_prefix", (fallback, fallback_log)
            assert "resdirectn" not in resumed["timings"] and resumed["ok"], fallback
            assert artifacts() == expected_outputs and fallback[-1]["manifest_sha256"] == events[-1]["manifest_sha256"]

        if failing:
            retry_startup.write_text(str(leaf.resolve()))
            try:
                retry_code, retry_events, retry_log = run_from_seed()
                assert rejected_startup.exists(), (retry_events, retry_log)
                retried, = [event for event in retry_events if event["type"] == "verdict"]
                assert retry_code == code and retried["resume_kind"] == "failed_prefix", (
                    "a rejected native launch retries the pinned hierarchy", retry_events, retry_log)
                assert "resdirectn" not in retried["timings"] and proof_failure(retried) == proof_failure(verdict), retried
                assert_no_dependency_outputs()
            finally:
                retry_startup.unlink(missing_ok=True)

        if has_modules and failing:
            assert modules, chain
            module, = worker_cache.glob(f"theory-modules/*/{modules[0]}")
            intact = temp / "edit-module-original"
            original = module.read_bytes()
            stamp = module.stat()
            for changed in (True, False):
                if not changed:
                    module.rename(intact)
                try:
                    if changed:
                        module.write_bytes(original[:-1] + bytes([original[-1] ^ 1]))
                        os.utime(module, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
                    fallback_code, fallback, fallback_log = run_from_seed()
                    resumed, = [event for event in fallback if event["type"] == "verdict"]
                    assert fallback_code == code and resumed["failure"] == verdict["failure"], (fallback, fallback_log)
                    assert "resdirectn" not in resumed["timings"] and resumed["timings"]["rstmodrejn"] >= 1, fallback
                finally:
                    if changed:
                        module.write_bytes(original)
                        os.utime(module, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
                    else:
                        intact.replace(module)
    previous_sha = source_sha

# A damaged index is a cache miss for both selection and publication.
index, = edit_session.glob("checkpoint-store/checked-index.lease/*/current")
for text, expected, mode in ((passing, 0, 0o644), (passing.replace(">- simp[]", ">- NO_TAC"), 1, 0)):
    index.write_bytes(b"")
    index.chmod(mode)
    second_script.write_text(text)
    verdict = session_run(second_root, second_cache, "--edit-base-sha", previous_sha,
                          session_dir=edit_session, selected_holdir=str(second_holdir), mark=False, expected=expected)
    assert verdict["resume_kind"] in (None, "deps"), verdict
    if expected:
        assert verdict["failure"] == "proof", verdict
        failure = verdict["proof_failure"]
        assert failure["theorem"] == "second" and "T" in failure["goal_log"].split(), failure
    previous_sha = hashlib.sha256(second_script.read_bytes()).hexdigest()
    assert f"source={previous_sha}" in index.read_text().splitlines()

damaged = re.sub(rb"^run=.*$", b"run=z", index.read_bytes(), flags=re.MULTILINE)
assert b"\nrun=z\n" in damaged
index.write_bytes(damaged)
second_script.write_text(passing + "\n(* After a damaged generation. *)\n")
verdict = session_run(second_root, second_cache, "--edit-base-sha", previous_sha,
                      session_dir=edit_session, selected_holdir=str(second_holdir), mark=False)
previous_sha = hashlib.sha256(second_script.read_bytes()).hexdigest()
assert f"source={previous_sha}" in index.read_text().splitlines(), "damaged generation blocked replacement"
assert verdict["resume_kind"] in (None, "deps"), verdict

# A nonempty directory at the index path prevents even an atomic replacement.
index.unlink()
index.mkdir()
(index / "block-replacement").touch()
second_script.write_text(passing + "\n(* Index publication cannot rename over a directory. *)\n")
target_key = session_plan(second_root, second_cache, mark=False)
result = session_command(second_root, second_cache, "run-theory", "--holdir", str(second_holdir),
                         "--target", "SessionTheory", "--input-key", target_key, "--event-fd", "1",
                         "--session-checkpoints", str(edit_session), "--edit-base-sha", previous_sha)
assert result.returncode == 0, result
verdict, = [event for event in map(json.loads, result.stdout.splitlines()) if event["type"] == "verdict"]
assert verdict["ok"], verdict
assert "warning: could not retain checked states:" in result.stderr, result.stderr

# Simulate a resume-rejection diagnostic in the child, then succeed on replay.
retry_session = temp / "rejected-resume"
retry_marker = temp / "retried-prefix"
retry_source = edit_source.replace('Theorem first:', f"""
val replayed = OS.FileSys.access ("{retry_marker}", []);
val () = TextIO.closeOut (TextIO.openOut "{retry_marker}");
Theorem first:""")
second_script.write_text(retry_source)
retry_sha = hashlib.sha256(second_script.read_bytes()).hexdigest()
session_run(second_root, second_cache, expected=1, session_dir=retry_session,
            selected_holdir=str(second_holdir), mark=False)
second_script.write_text(retry_source.replace('FAIL_TAC "seed"',
    '(if replayed then ALL_TAC else FAIL_TAC "proof-ir dynamic replay mismatch") >> simp[]'))
retried = session_run(second_root, second_cache, "--edit-base-sha", retry_sha,
                      session_dir=retry_session, selected_holdir=str(second_holdir), mark=False)
assert retried["resume_kind"] in (None, "deps"), retried

# A marked edit must still visit the hole above an unmarked failed prefix.
transition_session = temp / "marked-transition"
second_script.write_text(edit_source)
unmarked_sha = hashlib.sha256(second_script.read_bytes()).hexdigest()
session_run(second_root, second_cache, expected=1, session_dir=transition_session,
            selected_holdir=str(second_holdir), mark=False)
second_script.write_text(edit_source.replace('FAIL_TAC "seed"', 'simp[]'))
transition = session_run(second_root, second_cache, "--edit-base-sha", unmarked_sha,
                         session_dir=transition_session, selected_holdir=str(second_holdir))
assert transition["resume_kind"] in (None, "deps"), transition
assert any("\tkind=hole\t" in point and "\tstate=saved" in point for point in transition["probe_points"]), transition

first_script.write_text(session_source)
second_script.write_text(session_source)
baseline = session_run(first_root, first_cache)
assert baseline["resume_kind"] == "deps" and baseline["timings"]["rstdepskb"] > 0, baseline
assert not (session / "theory-modules").exists()
assert not list(session.glob("checkpoint-store/probe-deps-*"))
assert baseline["timings"]["holload"] >= 0, baseline
saved_point, = [point for point in baseline["probe_points"] if "\tstate=saved" in point]
base_sha = hashlib.sha256(first_script.read_bytes()).hexdigest()
shutil.rmtree(first_root)
shutil.rmtree(first_cache)

probe.write_text("""val SOME point = HolbuildProbePoints.saved_point ();
val [_] = #goals point;
val _ = LocalLib.identity (DB.fetch "Session" "first");
""")
probe_flags = ("--probe-point", saved_point, "--probe-script", str(probe))
probe_verdict = session_run(second_root, second_cache, *probe_flags, selected_holdir=str(second_holdir))
handed_off_probe = session_run(second_root, second_cache, *probe_flags, selected_holdir=str(second_holdir),
                              handoff=session_handoff)
assert probe_verdict["resume_kind"] == handed_off_probe["resume_kind"] == "probe"

point_fields = dict(field.split("=", 1) for field in saved_point.split("\t")[1:])
family = session / "checkpoint-store" / point_fields["family"]
reference = point_fields["point"] + "." + point_fields["gen"]
assert probe_verdict["restored_probe_point"] == handed_off_probe["restored_probe_point"] == reference
generation = family / (reference + ".gen")
saved_generation = generation.read_text()
assert any(line.startswith("parent listRange ") for line in saved_generation.splitlines()), saved_generation
different_parent, count = re.subn(r"^parent Parent [0-9a-f]+$", "parent Parent " + "0" * 40,
                                  saved_generation, flags=re.MULTILINE)
assert count == 1, saved_generation
generation.write_text(different_parent)
session_run(second_root, second_cache, *probe_flags, expected=4)
generation.write_text(saved_generation)
if has_modules:
    referenced = [line.split()[-1] for line in generation.read_text().splitlines() if line.startswith("module ")]
    assert referenced, generation.read_text()
    module, = worker_cache.glob(f"theory-modules/*/{referenced[0]}")
    intact = temp / "saved-session-module.pmo"
    module.rename(intact)
    session_run(second_root, second_cache, *probe_flags, expected=3)
    intact.rename(module)

original_dat = parent_dat.read_bytes()
parent_dat.write_bytes(original_dat + b"\n")
invalid_probe = session_run(second_root, second_cache, *probe_flags, expected=4)
assert "parent outputs have changed" in invalid_probe["detail"], invalid_probe
second_script.write_text(passing)
changed_library = session_run(second_root, second_cache, "--edit-base-sha", base_sha)
assert changed_library["resume_kind"] in (None, "deps"), changed_library
parent_dat.write_bytes(original_dat)

session_run(second_root, second_cache, *probe_flags, expected=4)
session_plan(second_root, second_cache, "--plan-out", str(session_handoff))
# Keep the checked slot from an ordinary materialized run and recreate the empty
# object tree of a fresh attempt. Acceptance binds all three dependency keys.
index, = session.glob("checkpoint-store/checked-index.lease/*/current")
baseline_index = index.read_text()

def dependency_keys(index_text):
    fields = dict(line.split("=", 1) for line in index_text.splitlines() if "=" in line)
    return tuple(fields[key] for key in ("deps_output_key", "deps_key", "heap_key"))

parents = load_plan(session_command(second_root, second_cache, "plan", "--json", "ParentTheory").stdout)
parent_key = next(node["input_key"] for node in parents["nodes"] if node["id"] == "ParentTheory")
parent_manifest = second_cache / "actions" / parent_key / "manifest"
old_mtime = parent_manifest.stat().st_mtime - 10
os.utime(parent_manifest, (old_mtime, old_mtime))

remove_dependency_outputs()
failing_source = passing.replace(">- simp[]", ">- NO_TAC")
second_script.write_text(failing_source)
warm_failed = session_run(second_root, second_cache, "--check-only", "--edit-base-sha", base_sha, expected=1)
assert not warm_failed["ok"] and warm_failed["resume_kind"] == "context", warm_failed
assert warm_failed["proof_failure"]["theorem"] == "second", warm_failed
assert warm_failed["proof_failure"]["declaration_line"] == 9, warm_failed
assert warm_failed["proof_failure"]["exception"]["message"] == "NO_TAC", warm_failed
assert_no_dependency_outputs()
assert parent_manifest.stat().st_mtime > old_mtime, "resuming did not refresh the cache entry"
index.write_text(baseline_index)

second_script.write_text(passing)
warm_passed = session_run(second_root, second_cache, "--check-only", "--edit-base-sha", base_sha)
assert warm_passed["resume_kind"] == "context", warm_passed
assert_no_dependency_outputs()
assert dependency_keys(index.read_text()) == dependency_keys(baseline_index), index.read_text()
index.write_text(baseline_index)

second_script.write_text(passing + 'val _ = delayed_load ("noSuch" ^ "Lib") handle Fail _ => ();\n')
session_run(second_root, second_cache, "--check-only", "--edit-base-sha", base_sha)
assert list(objects.rglob("LocalLib.uo")), "caught missing load through a saved binding did not restore dependencies"
remove_dependency_outputs()
index.write_text(baseline_index)
need_parent = second_root / ".holbuild/obj/src/ParentTheory.uo"
second_script.write_text(failing_source + f'''
val _ = delayed_load ("noSuch" ^ "Lib") handle Fail _ => ();
Theorem scan_after:
  T
Proof
  (if OS.FileSys.access ("{need_parent}", []) then FAIL_TAC "dependency installed"
   else FAIL_TAC "dependency missing")
QED
''')
scan_result = session_command(
    second_root, second_cache, "run-theory", "--holdir", str(session_hol),
    "--target", "SessionTheory", "--input-key", session_plan(second_root, second_cache),
    "--event-fd", "1", marked, "--session-checkpoints", str(session),
    "--check-only", "--edit-base-sha", base_sha, "--scan-failures", "5",
)
scan_events = [json.loads(line) for line in scan_result.stdout.splitlines()]
scan_reports = [row for row in scan_events if row["type"] == "proof_failure"]
scan_verdict, = [row for row in scan_events if row["type"] == "verdict"]
assert scan_result.returncode == 1 and scan_verdict["resume_kind"] == "context", (scan_events, scan_result.stderr)
assert [row["theorem"] for row in scan_reports] == ["second", "scan_after"], scan_events
assert "dependency installed" in scan_reports[-1]["error"], scan_events
remove_dependency_outputs()
second_script.write_text(passing)
index.write_text(baseline_index)

session_manifest = second_root / "holproject.toml"
session_manifest_text = session_manifest.read_text()
try:
    session_manifest.write_text(session_manifest_text.replace("[build]\n", "[build]\ninstall_dependencies_first = true\n"))
    second_script.write_text(passing + f'val _ = if OS.FileSys.access ("{need_parent}", []) then () '
                                       'else raise Fail "dependency must be installed";\n')
    installed_first = session_run(second_root, second_cache, "--check-only", "--edit-base-sha", base_sha)
    assert installed_first["resume_kind"] == "context" and need_parent.is_file(), installed_first
finally:
    session_manifest.write_text(session_manifest_text)
    second_script.write_text(passing)
    index.write_text(baseline_index)
remove_dependency_outputs()

tool_session = temp / "tool-session"
tools_dir = temp / "session-tools"
session_run(second_root, second_cache, "--check-only", "--tool-cache-dir", str(tools_dir),
            session_dir=tool_session)
remove_dependency_outputs()
tools_dir.rmdir()
tool_key = session_plan(second_root, second_cache)
tool_command = [bin_path, "--cache-dir", str(second_cache), "run-theory", "--holdir", str(second_holdir),
                "--target", "SessionTheory", "--input-key", tool_key, "--event-fd", "1", marked,
                "--session-checkpoints", str(tool_session), "--tool-cache-dir", str(tools_dir),
                "--check-only", "--edit-base-sha", hashlib.sha256(passing.encode()).hexdigest()]

def ready_tools(event, send):
    if event["type"] == "tool_cache_need":
        send("tool_cache_ready", key=event["key"], found=False)

code, events, diagnostics = streamed("SessionTheory", tool_key, cwd=second_root, command=tool_command, react=ready_tools)
assert code == 0, (events, diagnostics)
assert [e["type"] for e in events if e["type"].startswith("tool_cache_")] == ["tool_cache_need", "tool_cache_written"]
assert next(e for e in events if e["type"] == "verdict")["resume_kind"] == "context", events
assert_no_dependency_outputs()

# A run that records nothing starts from states made without a tool cache or scratch file.
search_tools, other_tools, search_input, search_log = (
    temp / name for name in ("search-tools", "other-tools", "search-input", "search-log"))
for directory in (search_tools, other_tools):
    directory.mkdir()
    (directory / "facts").write_text(directory.name)
search_input.write_text("searched goal")
stuck = passing.replace("conj_tac >- simp[] >- simp[]", 'conj_tac >> FAIL_TAC "stuck"')
stuck_sha = hashlib.sha256(stuck.encode()).hexdigest()
other_edit = stuck.replace('FAIL_TAC "stuck"', 'FAIL_TAC "another edit"')
searching = stuck.replace('FAIL_TAC "stuck"', f"""(fn goal =>
  let
    fun read path = let val input = TextIO.openIn path in TextIO.inputAll input before TextIO.closeIn input end
    val out = TextIO.openOut {json.dumps(str(search_log))}
  in
    TextIO.output (out, read (valOf (OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR") ^ "/facts") ^ ", " ^
                        read (valOf (OS.Process.getEnv "HOLBUILD_SCRATCH_INPUT")));
    TextIO.closeOut out; ALL_TAC goal
  end) >> FAIL_TAC "searched\"""")
with_tools = ("--tool-cache-dir", str(search_tools))
with_scratch = ("--scratch-input", str(search_input))

def saved_files(*directories):
    return {path: (path.stat().st_ino, path.read_bytes())
            for directory in directories for path in directory.rglob("*") if path.is_file()}

def seed_session(name, *given, mark=False):
    directory = temp / name
    second_script.write_text(stuck)
    session_run(second_root, second_cache, *given, expected=1, session_dir=directory, mark=mark)
    return directory

def resume_kind(directory, *given, source=other_edit, mark=False):
    second_script.write_text(source)
    return session_run(second_root, second_cache, *given, "--edit-base-sha", stuck_sha, expected=1,
                       session_dir=directory, mark=mark)["resume_kind"]

plain_session = seed_session("plain-session")
saved = saved_files(plain_session, worker_cache / "checkpoint-store")
assert resume_kind(plain_session, "--no-checkpoint-saves", *with_tools, *with_scratch,
                   source=searching) == "failed_prefix"
assert search_log.read_text() == "search-tools, searched goal"
assert saved_files(plain_session, worker_cache / "checkpoint-store") == saved, "a run that saves nothing changed states"
for given in (with_tools, with_scratch):
    given_session = seed_session("given" + given[0], *given)
    for later in (given, ("--tool-cache-dir", str(other_tools)), ()):
        kind = resume_kind(given_session, "--no-checkpoint-saves", *later)
        assert kind == "deps", (given, later, kind)
    assert resume_kind(given_session, *given) == "failed_prefix", given
marked_session = seed_session("marked-session", mark=True)
for mark, directory in ((False, plain_session), (True, marked_session)):
    kind = resume_kind(directory, *with_tools, mark=mark)
    assert kind not in ("context", "failed_prefix"), (mark, kind)
second_script.write_text(passing)

legacy_session = temp / "legacy-session"
legacy_seed = temp / "save-unwrapped-load"
legacy_source = passing.replace('val _ = new_theory "Session";', f"""
val _ = if OS.FileSys.access ("{legacy_seed}", []) then
  (CompilerSpecific.quietbind "val delayed_load = HolbuildMissingLoads.qload;";
   PolyML.Compiler.forgetStructure "HolbuildCheckedLoadWrappers") else ();
val _ = new_theory "Session";
""")
legacy_seed.touch()
second_script.write_text(legacy_source)
session_run(second_root, second_cache, "--check-only", session_dir=legacy_session)
legacy_seed.unlink()
remove_dependency_outputs()

legacy_edit = legacy_source + 'val _ = delayed_load ("noSuch" ^ "Lib") handle Fail _ => ();\n'
second_script.write_text(legacy_edit)
legacy_sha = hashlib.sha256(legacy_source.encode()).hexdigest()
replayed = session_run(second_root, second_cache, "--check-only", "--edit-base-sha", legacy_sha,
                       session_dir=legacy_session)
assert replayed["resume_kind"] is None and list(objects.rglob("LocalLib.uo")), replayed
remove_dependency_outputs()

second_script.write_text(legacy_source + "\n(* Check the replacement state. *)\n")
replayed_sha = hashlib.sha256(legacy_edit.encode()).hexdigest()
replacement = session_run(second_root, second_cache, "--check-only", "--edit-base-sha", replayed_sha,
                          session_dir=legacy_session)
assert replacement["resume_kind"] == "context", replacement
assert_no_dependency_outputs()

legacy_seed.touch()
legacy_failure = legacy_source.replace("conj_tac >- simp[] >- simp[]", 'ALL_TAC >> FAIL_TAC "legacy failure"')
second_script.write_text(legacy_failure)
session_run(second_root, second_cache, "--check-only", expected=1, session_dir=legacy_session)
legacy_seed.unlink()
legacy_index, = legacy_session.glob("checkpoint-store/checked-index.lease/*/current")
assert re.search(r"^failed-step ", legacy_index.read_text(), re.MULTILINE)
remove_dependency_outputs()

repaired = legacy_failure.replace('FAIL_TAC "legacy failure"', "(conj_tac >- simp[] >- simp[])")
second_script.write_text(repaired)
failed_sha = hashlib.sha256(legacy_failure.encode()).hexdigest()
repaired_verdict = session_run(second_root, second_cache, "--check-only", "--edit-base-sha", failed_sha,
                               session_dir=legacy_session)
assert repaired_verdict["resume_kind"] is None and list(objects.rglob("LocalLib.uo")), repaired_verdict
assert not re.search(r"^failed-step ", legacy_index.read_text(), re.MULTILINE), "rejected failed step was carried"
remove_dependency_outputs()

second_script.write_text(repaired.replace("conj_tac >- simp[]", "conj_tac >- (simp[])"))
repaired_sha = hashlib.sha256(repaired.encode()).hexdigest()
next_edit = session_run(second_root, second_cache, "--check-only", "--edit-base-sha", repaired_sha,
                        session_dir=legacy_session)
assert next_edit["resume_kind"] == "context", next_edit
assert_no_dependency_outputs()
second_script.write_text(passing)

dat_hash, = re.findall(r"^blob dat ([0-9a-f]+)$", parent_manifest.read_text(), re.MULTILINE)
parent_blob = second_cache / "blobs" / dat_hash
for artifact, replacement in ((parent_manifest, None), (parent_blob, None), (parent_blob, b"corrupt")):
    held = artifact.with_suffix(".held")
    artifact.rename(held)
    if replacement is not None:
        artifact.write_bytes(replacement)
    try:
        failed = session_run(second_root, second_cache, "--check-only", "--edit-base-sha", base_sha, expected=3)
        assert failed["missing"] == ["theory " + parent_key], failed
        assert list(objects.rglob("LocalLib.uo")), "ordinary restore did not run"
    finally:
        held.replace(artifact)
    remove_dependency_outputs()

if sys.platform == "linux":
    gate = temp / "dependency-verdict-gate"
    os.mkfifo(gate)
    held = parent_manifest.with_suffix(".held")

    def remove_live_manifest(event, _send):
        if event["type"] == "deps_loaded":
            assert_no_dependency_outputs()
            parent_manifest.rename(held)
            gate.open("w").close()

    for source in (passing, failing_source):
        second_script.write_text(source.replace(
            "Theorem second", f'val _ = TextIO.closeIn (TextIO.openIn "{gate}");\nTheorem second'))
        key = session_plan(second_root, second_cache)
        command = [bin_path, "--cache-dir", str(second_cache), "run-theory", "--holdir", str(second_holdir),
                   "--target", "SessionTheory", "--input-key", key, "--event-fd", "1",
                   marked, "--session-checkpoints", str(session), "--check-only", "--edit-base-sha", base_sha]
        try:
            saved_generations = set(session_store.rglob("*.gen"))
            code, events, diagnostics = streamed("SessionTheory", key, cwd=second_root, command=command,
                                                 react=remove_live_manifest)
            assert code == 3 and [event["type"] for event in events] == ["deps_loaded", "failed"], (events, diagnostics)
            assert events[-1]["missing"] == ["theory " + parent_key], events
            assert list(objects.rglob("LocalLib.uo")), "verdict revalidation did not fall back to restore"
            assert set(session_store.rglob("*.gen")) == saved_generations, "rejected resume published a probe"
            assert index.read_text() == baseline_index, "rejected resume replaced the checked state"
        finally:
            if held.exists():
                held.replace(parent_manifest)
        remove_dependency_outputs()
    second_script.write_text(passing)
    index.write_text(baseline_index)
    session_plan(second_root, second_cache, "--plan-out", str(session_handoff))

resumed = session_run(second_root, second_cache, "--edit-base-sha", base_sha, handoff=session_handoff)
assert parent_extra.is_file() and list(objects.rglob("ParentTheory.dat")), "export did not restore dependencies"
export_key = session_plan(second_root, second_cache)
assert (second_cache / "actions" / export_key / "manifest").is_file(), "warm edit did not publish"

assert resumed["resume_kind"] == "context" and resumed["timings"]["resctxn"] == 1, resumed
assert resumed["timings"]["resboundary"] > 0 and resumed["timings"]["rstdepskb"] > 0, resumed

edited_sha = hashlib.sha256(second_script.read_bytes()).hexdigest()
second_script.write_text(passing + "\nval _ = ();\n")
remove_dependency_outputs()
resumed_again = session_run(second_root, second_cache, "--edit-base-sha", edited_sha)
assert resumed_again["resume_kind"] == "context" and resumed_again["timings"]["resctxn"] == 1, resumed_again
assert resumed_again["timings"]["resboundary"] > resumed["timings"]["resboundary"], resumed_again
assert resumed_again["timings"].get("rstdepskb", 0) > 0, resumed_again

edited_sha = hashlib.sha256(second_script.read_bytes()).hexdigest()
second_script.write_text("(* Edit before the first declaration. *)\n" + passing)
remove_dependency_outputs()
preloaded = session_run(second_root, second_cache, "--edit-base-sha", edited_sha)
assert preloaded["resume_kind"] == "deps" and preloaded["timings"]["resdepsn"] == 1, preloaded
assert preloaded["timings"]["rstdepskb"] > 0, preloaded

current_sha = hashlib.sha256(second_script.read_bytes()).hexdigest()
index, = session.glob("checkpoint-store/checked-index.lease/*/current")
valid_index = index.read_text()
invalid_deps, count = re.subn(r"^deps_key=[0-9a-f]+$", "deps_key=" + "0" * 64, valid_index, flags=re.MULTILINE)
assert count == 1, valid_index
index.write_text(invalid_deps)
deps_replay = session_run(second_root, second_cache, "--edit-base-sha", current_sha)
assert deps_replay["resume_kind"] == "deps", deps_replay
index.write_text(valid_index)

# Select a distinct HOL installation with a different executable identity.
other_cache = temp / "cache-other-toolchain"
other = other_cache / "hol-toolchains" / installed.parent.name / "hol"
(other / "bin").mkdir(parents=True)
for entry in installed.parent.iterdir():
    if entry.name not in ("hol", "last-used"):
        (other.parent / entry.name).symlink_to(entry)
for entry in installed.iterdir():
    if entry.name != "bin":
        (other / entry.name).symlink_to(entry)
for entry in (installed / "bin").iterdir():
    if entry.name != "hol":
        (other / "bin" / entry.name).symlink_to(entry)
other_hol = other / "bin/hol"
other_hol.write_text(f'#!/bin/sh\nexec {shlex.quote(str(installed / "bin/hol"))} "$@"\n')
other_hol.chmod(0o755)
session_plan(second_root, second_cache, "--plan-out", str(session_handoff))
wrong_toolchain = session_run(second_root, other_cache, expected=4, selected_holdir=str(other),
                              handoff=session_handoff)
assert wrong_toolchain["kind"] == "rejected" and "toolchain changed" in wrong_toolchain["detail"], wrong_toolchain
other_toolchain = session_run(second_root, other_cache, "--edit-base-sha", current_sha, selected_holdir=str(other))
assert other_toolchain["resume_kind"] is None and "rstdepskb" not in other_toolchain["timings"], other_toolchain
index.write_text(valid_index)

# A probe kept outside a private session still checks the installed HOL parent.
second_script.write_text("(* Ordinary probe. *)\n" + session_source)
ordinary_probe = session_run(second_root, second_cache, selected_holdir=str(second_holdir), session_dir=None)
ordinary_point, = [point for point in ordinary_probe["probe_points"] if "\tstate=saved" in point]
ordinary_flags = ("--probe-point", ordinary_point, "--probe-script", str(probe))
assert session_run(second_root, second_cache, *ordinary_flags, selected_holdir=str(second_holdir),
                   session_dir=None)["resume_kind"] == "probe"
parent_dat.write_bytes(original_dat + b"\n")
rejected = session_run(second_root, second_cache, *ordinary_flags, selected_holdir=str(second_holdir),
                       session_dir=None, expected=4)
assert "parent outputs have changed" in rejected["detail"], rejected
parent_dat.write_bytes(original_dat)
second_script.write_text("(* Edit before the first declaration. *)\n" + passing)

parent_source = second_root / "src/ParentScript.sml"
parent_source.write_text(parent_source.read_text().replace("parent = T", "parent = (T /\\ T)"))
toolchains = second_cache / "hol-toolchains"
toolchains.unlink()
toolchains.symlink_to(cache / "hol-toolchains", target_is_directory=True)
changed_parent = session_command(second_root, second_cache, "build", "ParentTheory")
assert changed_parent.returncode == 0, changed_parent
toolchains.unlink()
toolchains.symlink_to(session_toolchains, target_is_directory=True)
replayed = session_run(second_root, second_cache, "--edit-base-sha", current_sha)
assert replayed["resume_kind"] is None and "resctxn" not in replayed["timings"], replayed

# Recreate the heap link an interrupted run would leave at its staging path.
staged_heap = Path(heap_path_log.read_text())
assert staged_heap.is_relative_to(second_root / ".holbuild") and not staged_heap.exists(), staged_heap
staged_heap.parent.mkdir(parents=True)
os.link(heap, staged_heap)
clean = session_command(second_root, second_cache, "gc", "--clean-only", "--retention-days", "0")
assert clean.returncode == 0, clean
assert not staged_heap.exists(), "project GC left the staged preload"
assert heap.is_file()

if sys.platform == "linux":
    gate = temp / "export-gate"
    saved_gate = temp / "saved-export-gate"
    os.mkfifo(gate)
    export_lib = Path("src/ExportGateLib.sml")
    export_lib.write_text(f"""structure ExportGateLib = struct
fun wait path = if OS.FileSys.access (path, [])
                then TextIO.closeIn (TextIO.openIn path) else ();
val _ = Theory.register_hook ("preloaded export gate", fn TheoryDelta.ExportTheory "ExportGate" =>
  wait "{gate}" | _ => ());
end
""")
    export_script = Path("src/ExportGateScript.sml")
    export_script.write_text(f"""open HolKernel Parse boolLib bossLib;
val _ = new_theory "ExportGate";
val _ = Theory.register_hook ("saved export gate", fn TheoryDelta.ExportTheory "ExportGate" =>
  ExportGateLib.wait "{saved_gate}" | _ => ());
Theorem verified: T
Proof
  simp[]
QED
Theorem revised: T
Proof
  simp[]
QED
""")
    target = "ExportGateTheory"
    export = plan_theory(target, marked)
    export_sha = hashlib.sha256(export_script.read_bytes()).hexdigest()
    active_gate = gate

    def release_export(event, _send):
        if event["type"] == "verdict":
            assert event["ok"] and not (cache / "actions" / export["input_key"]).exists(), event
            if active_gate == gate:
                assert not Path(export["stem"] + ".dat").exists()
            active_gate.open("w").close()

    code, events, log = streamed(target, export["input_key"], marked, react=release_export)
    assert code == 0 and [event["type"] for event in events] == ["deps_loaded", "verdict", "outputs"], (events, log)

    gate.unlink()
    os.mkfifo(saved_gate)
    active_gate = saved_gate
    export_script.write_text(export_script.read_text().replace(
        "Theorem revised: T\nProof\n  simp[]", "Theorem revised: T\nProof\n  ACCEPT_TAC TRUTH"))
    export = plan_theory(target, marked)
    code, events, log = streamed(target, export["input_key"], marked, "--edit-base-sha", export_sha,
                                 react=release_export)
    assert code == 0 and [event["type"] for event in events] == ["deps_loaded", "verdict", "outputs"], (events, log)
    assert events[1]["resume_kind"] == "context", events

    export_script.write_text("(* Unmarked session export. *)\n" + export_script.read_text())
    export = plan_theory(target)
    command = [*base, "run-theory", "--holdir", holdir, "--target", target,
               "--input-key", export["input_key"], "--event-fd", "1",
               "--session-checkpoints", str(temp / "export-session")]
    code, events, log = streamed(target, export["input_key"], command=command, react=release_export)
    assert code == 0 and [event["type"] for event in events] == ["deps_loaded", "verdict", "outputs"], (events, log)
    assert events[1]["probe_points"] == [], events

    saved_gate.unlink()
    before_late_failure = export_script.read_text()
    export_sha = hashlib.sha256(export_script.read_bytes()).hexdigest()
    export_script.write_text(before_late_failure + """
Theorem late_failure: T
Proof
  FAIL_TAC "after explicit export"
QED
""")
    export = plan_theory(target, marked)
    events = run(target, export["input_key"], marked,
                 "--session-checkpoints", str(temp / "export-session"), "--edit-base-sha", export_sha,
                 "--scan-failures", "5", expected=1)
    scan_events = [e for e in events if e["type"] in ("proof_failure", "verdict", "outputs")]
    assert [e["type"] for e in scan_events] == ["proof_failure", "verdict"], events
    assert scan_events[0]["theorem"] == "late_failure", events
    assert not scan_events[1]["ok"] and scan_events[1]["scan_stop"] == "end_of_file", events
    export_script.write_text(before_late_failure)

    export_lib.write_text(export_lib.read_text().replace(
        f'wait "{gate}"', 'raise Fail "test export failed"'))
    export = plan_theory(target, *flags)
    events = run(target, export["input_key"], expected=3)
    assert [event["type"] for event in events] == ["deps_loaded", "verdict", "failed"], events
    assert events[1]["ok"] and "test export failed" in events[2]["detail"], events

    export_script.unlink()
    export_lib.unlink()

sig_hash = next(line.split()[2].decode() for line in manifest.splitlines() if line.startswith(b"blob sig "))
changed_sig = (cache / "blobs" / sig_hash).read_bytes() + b"\n(* different final signature *)\n"
changed_hash = hashlib.sha256(changed_sig).hexdigest()
(cache / "blobs" / changed_hash).write_bytes(changed_sig)
conflict = manifest.replace(b"blob sig " + sig_hash.encode(), b"blob sig " + changed_hash.encode())
(parent_action / "manifest").write_bytes(conflict)
events = run("ParentTheory", parent, "--force=theory", expected=3)
assert [e["type"] for e in events if e["type"] in ("outputs", "verdict", "failed")] == ["verdict", "failed"], events
assert events[-2]["ok"], events
assert (parent_action / "manifest").read_bytes() == conflict
clean = subprocess.run([*base, "clean", "ParentTheory"], capture_output=True, text=True, timeout=15)
assert clean.returncode == 0, clean
assert not Path(plan["ParentTheory"]["stem"] + ".dat").exists()
(parent_action / "manifest").write_bytes(manifest)
prior_log = Path(".holbuild/logs/current/local-theory-commands/ParentTheory/build.log")
prior_log.parent.mkdir(parents=True, exist_ok=True)
if prior_log.is_symlink():
    prior_log.unlink()
prior_log.write_text(
    "holbuild probe-points:\nprior-handle\nholbuild probe-points-end\n"
    "holbuild proof-execution\tstep\tproof\t10\t210\t1\tfinished\n"
)
cutoff = (parent_action / "cutoff").read_bytes()
warm_events = run("ParentTheory", parent, "--probes-may-follow")
warm, outputs = warm_events[-2:]
assert outputs["cutoff"] == json.loads(cutoff)
assert warm["type"] == "verdict" and warm["ok"] and warm["probe_points"] == [], warm
for field in ("proof_exec_us", "hol_start_ms", "replay_ms", "required_steps_ms", "resume_kind"):
    assert warm[field] is None, warm

checked = run("ParentTheory", parent, "--check-only")
assert checked[-1]["type"] == "verdict" and checked[-1]["ok"]
assert not any(e["type"] == "outputs" for e in checked)
assert (parent_action / "manifest").read_bytes() == manifest
marked = run("ParentTheory", parent, "--check-only", "--probes-may-follow")[-1]
assert marked["type"] == "verdict" and marked["ok"] and marked["proof_exec_us"] is not None, marked

assert run("ParentTheory", parent, "--tactic-timeout", "1",
           "--allow-cache-timeout-discrepancy")[-1]["type"] == "outputs"
metadata = Path(".holbuild/dep/local-theory-commands/src/ParentScript.sml.key")
assert "proof_timeout=2.5" in metadata.read_text().splitlines(), metadata.read_text()

parent_dat = Path(plan["ParentTheory"]["stem"] + ".dat")
installed_parent = parent_dat.read_bytes()
strict = run("MiddleTheory", middle, "--check-only", "--tactic-timeout", "1", expected=3)
assert strict[-1]["type"] == "failed" and strict[-1]["missing"] == [f"theory {parent}"], strict
assert parent_dat.read_bytes() == installed_parent
assert run("MiddleTheory", middle, "--check-only", "--tactic-timeout", "1",
           "--allow-cache-timeout-discrepancy")[-1]["ok"]
assert "proof_timeout=2.5" in metadata.read_text().splitlines(), metadata.read_text()

registry_script = Path("src/RegistryScript.sml")
registry_script.write_text("""open HolKernel Parse boolLib bossLib;
fun holbuild_extra_outputs (_ : string list) = ();
val () = holbuild_extra_outputs ["result.txt"];
val _ = new_theory "Registry";
val _ = export_theory ();
""")
registry = load_plan(subprocess.check_output([*base, "plan", "--json", *flags, "RegistryTheory"]))["nodes"][-1]

registry_source = registry_script.read_text()
registry_script.write_text(registry_source + 'val _ = raise Fail "trailing ML failure";\n')
trailing = plan_theory("RegistryTheory", "--probes-may-follow")
events = run("RegistryTheory", trailing["input_key"], "--probes-may-follow", expected=1)
verdict, = [event for event in events if event["type"] == "verdict"]
assert not verdict["ok"] and verdict["failure"] == "proof" and events[-1]["kind"] == "proof", events
assert "proof_failure" not in verdict, events
registry_script.write_text(registry_source)

# A script that exits cleanly without its declared output fails for good.
unwritten = run("RegistryTheory", registry["input_key"], expected=1)
assert unwritten[-1]["type"] == "failed" and "did not produce declared extra output" in unwritten[-1]["detail"], unwritten
assert not (cache / "actions" / registry["input_key"] / "manifest").exists()

# A forced run retires an output the theory no longer declares.
write_result = 'val () = TextIO.closeOut (TextIO.openOut "result.txt");\n'
registry_script.write_text(registry_script.read_text() + write_result)
declared = load_plan(subprocess.check_output([*base, "plan", "--json", *flags, "RegistryTheory"]))["nodes"][-1]
assert run("RegistryTheory", declared["input_key"])[-1]["type"] == "outputs"
assert Path("src/result.txt").exists()
registry_script.write_text(registry_script.read_text().replace('["result.txt"]', "[]").replace(write_result, ""))
retired = load_plan(subprocess.check_output([*base, "plan", "--json", *flags, "RegistryTheory"]))["nodes"][-1]
assert run("RegistryTheory", retired["input_key"], "--force=theory")[-1]["type"] == "outputs"
assert not Path("src/result.txt").exists()
subprocess.run([*base, "clean", "RegistryTheory"], check=True, capture_output=True, timeout=30)
registry_script.unlink()

config = Path("holproject.toml")
original_config = config.read_text()
for override in ("cache = false", "always_reexecute = true"):
    config.write_text(original_config + f"\n[actions.ParentTheory]\n{override}\n")
    restricted_plan = load_plan(subprocess.check_output([*base, "plan", "--json", *flags, "ParentTheory"]))
    restricted_parent = restricted_plan["nodes"][-1]
    assert not restricted_parent["pipeline"] and restricted_parent["descriptor"] is None, restricted_parent
    rejected = run("ParentTheory", restricted_parent["input_key"], expected=4)
    assert rejected[-1]["kind"] == "rejected" and override.split()[0] in rejected[-1]["detail"], rejected
config.write_text(original_config)
assert (parent_action / "manifest").read_bytes() == manifest
assert run("ParentTheory", "0" * 64, expected=4)[-1]["kind"] == "rejected"
assert run("ParentTheory", parent, "--unrecognized", expected=4)[-1]["kind"] == "rejected"
assert run("ParentTheory", parent, "--checkpoint-target", expected=4)[-1]["kind"] == "rejected"

with (temp / "alternate-events").open("w+") as wire:
    alternate = subprocess.run(
        [*args("ParentTheory", parent)[:-1], str(wire.fileno())],
        pass_fds=(wire.fileno(),), capture_output=True, text=True, timeout=30)
    assert alternate.returncode == 0 and alternate.stdout == "", alternate
    wire.seek(0)
    assert json.loads(wire.readlines()[-1])["type"] == "outputs"

assert run("MiddleTheory", middle, "--late-parent", "ParentTheory", expected=4)[-1]["kind"] == "rejected"
assert run("ParentTheory", parent, "--control-fd", "1", expected=4)[-1]["kind"] == "rejected"

def event_types(events):
    return [event["type"] for event in events]

def clear_module_store():
    for file in cache.glob("theory-modules/*/*"):
        file.unlink()

def assert_need_sent_once(events):
    if has_modules:
        need, = [event for event in events if event["type"] == "modules_need"]
        verdict, = [event for event in events if event["type"] == "verdict"]
        assert verdict["timings"]["modstoremissn"] == len(need["modules"]) > 0, events

final_parent = ("parent_final", {"input_key": parent})
if plan["ParentTheory"]["pipeline"] and plan["MiddleTheory"]["pipeline"]:
    outline_key = hashlib.sha256(f"holbuild-outline-v1\n{parent}\n".encode()).hexdigest()
    outline_path = cache / "actions" / outline_key / "manifest"
    parent_manifest = parent_action / "manifest"

    # A failed outline write leaves no ready event or partial record.
    outline_path.parent.write_text("block outline publication")
    parent_manifest.unlink()
    code, events, details = streamed("ParentTheory", parent, react=ignore_event)
    assert code == 0 and event_types(events)[-1] == "outputs", (events, details)
    assert "outline_ready" not in event_types(events) and not outline_path.exists(), events
    assert outline_path.parent.read_text() == "block outline publication"
    verdict, = [event for event in events if event["type"] == "verdict"]
    assert verdict["run_id"] and "execution_rows" not in verdict, verdict
    outline_path.parent.unlink()

    parent_manifest.unlink()
    code, events, details = streamed("ParentTheory", parent, "--no-checkpoint-saves",
                                    "--session-checkpoints", str(temp / "pipeline-session"), react=ignore_event)
    assert code == 0, (events, details)
    verdict, = [event for event in events if event["type"] == "verdict"]
    assert verdict["proof_exec_us"] > 0 and verdict["required_steps_ms"] == verdict["proof_exec_us"] // 1000, events
    assert verdict["run_id"], verdict
    marker = f"holbuild proof-executions-v1\t{verdict['run_id']}\n"
    log_text = prior_log.read_text()
    assert marker in log_text, verdict
    rows = log_text.rsplit(marker, 1)[1].split("holbuild proof-executions-end", 1)[0]
    assert rows and verdict["execution_rows"] == rows, verdict
    assert verdict["toolchain_exact"] == json.loads((temp / "changed.json").read_text())["toolchain"]["exact_key"], verdict
    outline = next(event for event in events if event["type"] == "outline_ready")
    assert outline == {"type": "outline_ready", "outline_key": outline_key,
                       "manifest_sha256": hashlib.sha256(outline_path.read_bytes()).hexdigest()}, outline
    assert event_types(events).index("deps_loaded") < event_types(events).index("outline_ready")
    early_outline = ("parent_outline", {"input_key": parent, "outline_key": outline_key})

    def finish_parent(event, send):
        if event["type"] == "deps_loaded":
            send(final_parent[0], **final_parent[1])

    def cancel_finish(event, send):
        if event["type"] == "outline_ready":
            send("cancel")

    code, events, details = streamed("MiddleTheory", middle, "--late-parent", "ParentTheory",
                                    early=(early_outline,), react=cancel_finish)
    assert code == 3 and events[-1] == {"type": "abandoned", "why": "cancelled"}, (events, details)
    assert not (cache / "actions" / middle / "manifest").exists(), events

    parent_manifest.write_bytes(conflict)
    code, events, details = streamed("MiddleTheory", middle, "--late-parent", "ParentTheory",
                                    early=(early_outline,), react=finish_parent)
    assert code == 3 and event_types(events)[-1] == "abandoned", (events, details)
    assert "signature differs" in events[-1]["why"], (events, details)
    assert not (cache / "actions" / middle / "manifest").exists(), events

    parent_manifest.write_bytes(manifest)
    middle_log = prior_log.parent.parent / "MiddleTheory/build.log"

    def finish_without_current_log(event, send):
        if event["type"] == "deps_loaded":
            middle_log.unlink(missing_ok=True)
            middle_log.mkdir()
        finish_parent(event, send)

    clear_module_store()
    try:
        code, events, details = streamed("MiddleTheory", middle, "--late-parent", "ParentTheory",
                                        early=(early_outline,), react=finish_without_current_log)
    finally:
        if middle_log.is_dir():
            for transient in middle_log.iterdir():
                transient.unlink()
            middle_log.rmdir()
    assert code == 0 and event_types(events).count("deps_loaded") == 1, (events, details)
    assert event_types(events)[-2:] == ["verdict", "outputs"] and events[-2]["proof_exec_us"] > 0, events
    assert_need_sent_once(events)
    published = (cache / "actions" / middle / "manifest").read_bytes()
    assert events[-1]["manifest_sha256"] == hashlib.sha256(published).hexdigest(), events

    middle_path = cache / "actions" / middle / "manifest"
    middle_handoff = temp / "middle.handoff"
    subprocess.run([*base, "plan", "--json", *flags, "--plan-out", str(middle_handoff), "MiddleTheory"],
                   check=True, capture_output=True, timeout=30)
    middle_path.unlink()
    code, handed_off, details = streamed("MiddleTheory", middle, "--late-parent", "ParentTheory",
                                        "--plan", str(middle_handoff), early=(early_outline,), react=finish_parent)
    assert code == 0 and event_types(handed_off) == event_types(events), (handed_off, events, details)
    for field in ("input_key", "manifest_sha256", "cutoff"):
        assert handed_off[-1][field] == events[-1][field], (handed_off, events)
    assert middle_path.read_bytes() == published

    code, events, details = streamed("MiddleTheory", middle, "--late-parent", "ParentTheory",
                                    early=(final_parent,))
    assert code == 0 and event_types(events).count("deps_loaded") == 1, (events, details)
    assert event_types(events)[-1] == "outputs", events

    # Only the late parent opens listRangeTheory; the child loads it ahead for that parent.
    clear_module_store()
    child = plan_theory("ChildTheory", *flags)["input_key"]
    (cache / "actions" / child / "manifest").unlink(missing_ok=True)
    code, events, details = streamed("ChildTheory", child, "--late-parent", "MiddleTheory",
                                    early=(("parent_final", {"input_key": middle}),))
    assert code == 0 and event_types(events)[-1] == "outputs", (events, details)
    assert_need_sent_once(events)
    if has_modules:
        need, = [event for event in events if event["type"] == "modules_need"]
        names = {row["name"].split("-")[0] for row in need["modules"]}
        assert "listRange" in names and "Middle" not in names, need

code, events, details = streamed("MiddleTheory", middle, "--late-parent", "ParentTheory", "--force=theory",
                                "--write-cone-index", str(temp / "forced-cones"), early=(final_parent,))
assert code == 0 and event_types(events).count("cone_index") == 1, (events, details)
assert event_types(events)[-2:] == ["verdict", "outputs"], events

ordered_script = Path("src/OrderedScript.sml")
ordered_script.write_text("""open HolKernel Parse boolLib bossLib;
val _ = new_theory "Ordered";
Theorem ordered: T
Proof
  simp[]
QED
val _ = export_theory ();
""")
config.write_text(original_config + '\n[actions.OrderedTheory]\ndeps = ["ParentTheory"]\n')
ordered = load_plan(subprocess.check_output([*base, "plan", "--json", *flags, "OrderedTheory"]))["nodes"][-1]
code, events, details = streamed("OrderedTheory", ordered["input_key"], "--late-parent", "ParentTheory",
                                early=(final_parent,))
assert code == 0 and event_types(events)[-1] == "outputs", (events, details)
assert "Parent" not in {entry["name"] for entry in events[-1]["cutoff"]["dat_parents"]}
if ordered["pipeline"]:
    outline_seen = temp / "ordered-outline-seen"
    ordered_script.write_text(ordered_script.read_text().replace("val _ = export_theory ();", f"""Theorem writes_rewrites: T
Proof
  (fn g => let
      fun await_outline () =
        if OS.FileSys.access ("{outline_seen}", []) then ()
        else (OS.Process.sleep (Time.fromMilliseconds 10); await_outline ())
      val () = await_outline ()
    in BasicProvers.export_rewrites ["ordered"]; ALL_TAC g end) >> ACCEPT_TAC TRUTH
QED
val _ = export_theory ();
"""))

    def release_rewrites(event, send):
        if event["type"] == "outline_ready":
            outline_seen.touch()

    changed = load_plan(subprocess.check_output([*base, "plan", "--json", *flags, "OrderedTheory"]))["nodes"][-1]
    ordered_key = changed["input_key"]
    code, events, details = streamed("OrderedTheory", ordered_key, "--late-parent", "ParentTheory",
                                    early=(final_parent,), react=release_rewrites)
    assert code == 3 and "outline_ready" in event_types(events), (events, details)
    assert event_types(events)[-1] == "abandoned" and "verdict" not in event_types(events), events
    assert "simp.deltas" in events[-1]["why"], events
    assert not (cache / "actions" / ordered_key / "manifest").exists()
    assert run("OrderedTheory", ordered_key)[-1]["type"] == "outputs"
config.write_text(original_config)
ordered_script.unlink()

broken_script = Path("src/BrokenScript.sml")
broken_script.write_text("""open HolKernel Parse boolLib bossLib ParentTheory;
val _ = new_theory "Broken";
Theorem broken: T
Proof
  FAIL_TAC "broken"
QED
val _ = export_theory ();
""")
clear_module_store()
code, events, details = streamed("BrokenTheory", plan_theory("BrokenTheory", *flags)["input_key"], react=ignore_event)
assert code == 1, (events, details)
assert_need_sent_once(events)
broken_script.unlink()

tool_cache = temp / "tools"
scratch = temp / "scratch"
scratch.write_text("cache tool input")
child_script = Path("src/ChildScript.sml")
child_script.write_text("""open HolKernel Parse boolLib bossLib MiddleTheory;
val _ = new_theory "Child";
val dir = valOf (OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR");
val input = TextIO.openIn (valOf (OS.Process.getEnv "HOLBUILD_SCRATCH_INPUT"));
val text = TextIO.inputAll input before TextIO.closeIn input;
val out = TextIO.openOut (OS.Path.concat (dir, "message"));
val _ = TextIO.output (out, text) before TextIO.closeOut out;
Theorem child_tool_true: T
Proof
  simp[]
QED
val _ = export_theory ();
""")
child_plan = load_plan(subprocess.check_output([*base, "plan", "--json", *flags, "ChildTheory"]))
child = child_plan["nodes"][-1]["input_key"]
assert run("MiddleTheory", middle)[-1]["type"] == "outputs"

if has_modules:
    for file in [*cache.glob("theory-modules/*/*-Parent-*.pmo"), *cache.glob("theory-modules/*/*-Middle-*.pmo")]:
        file.unlink()

# The need event is informational: the run goes on without an answer.
code, tool_events, diagnostics = streamed(
    "ChildTheory", child, "--tool-cache-dir", str(tool_cache), "--scratch-input", str(scratch))
assert code == 0, (code, tool_events, diagnostics)
assert (tool_cache / "message").read_text() == scratch.read_text()
need = next(e for e in tool_events if e["type"] == "tool_cache_need")
written = next(e for e in tool_events if e["type"] == "tool_cache_written")
assert written["key"] == need["key"] and written["files"] == ["message"]
if has_modules:
    wanted, = [event for event in tool_events if event["type"] == "modules_need"]
    names = [row["name"].split("-")[0] for row in wanted["modules"]]
    assert names.index("Parent") < names.index("Middle"), wanted
    assert event_types(tool_events).index("modules_need") < event_types(tool_events).index("deps_loaded"), tool_events
    modules = write_modules(wanted, Path.cwd(), cache)
    assert {"Parent", "Middle"} <= set(modules), modules
    modules["Parent"].unlink()
    gone = temp / "gone-list"
    gone.write_text(Path(wanted["list"]).read_text() + f"Gone {temp / 'GoneTheory'}\n")
    assert not write_modules({**wanted, "list": str(gone)}, Path.cwd(), cache)
    assert "Parent" in write_modules(wanted, Path.cwd(), cache)
    assert not write_modules({**wanted, "list": str(temp / "no-list")}, Path.cwd(), cache)
    assert not write_modules({**wanted, "holdir": str(temp / "no-toolchain")}, Path.cwd(), cache)

def serve_aux(event, send):
    if event["type"] == "tool_cache_need":
        (tool_cache / "seed").write_text("restored before HOL starts")
        send("tool_cache_ready", key=event["key"], found=True)

if has_modules:
    modules["Middle"].unlink()
code, tool_events, diagnostics = streamed(
    "ChildTheory", child, "--force=theory", "--tool-cache-dir", str(tool_cache),
    "--scratch-input", str(scratch), react=serve_aux)
assert code == 0, (tool_events, diagnostics)
written = next(event for event in tool_events if event["type"] == "tool_cache_written")
assert written["key"] == need["key"] and sorted(written["files"]) == ["message", "seed"], written
if has_modules:
    wanted, = [event for event in tool_events if event["type"] == "modules_need"]
    assert [row["name"].split("-")[0] for row in wanted["modules"]] == ["Middle"], wanted
    verdict, = [event for event in tool_events if event["type"] == "verdict"]
    assert verdict["timings"]["modstoremissn"] == 1 and verdict["timings"]["holmodhitn"] > 0, verdict
    assert not modules["Middle"].exists(), "a run-theory child wrote a module"

script = Path("src/ParentScript.sml")
original_script = script.read_text()
for replacement, failure_kind in (
    ('FAIL_TAC "deliberate proof failure"', "proof_failure"),
    ("ACCEPT_TAC 42", "type_error"),
    ("(ALL_TAC", "parse_error"),
):
    script.write_text(original_script.replace("simp[parent_def]", replacement))
    key = load_plan(subprocess.check_output([*base, "plan", "--json", *flags, "ParentTheory"]))["nodes"][-1]["input_key"]
    *_, verdict, failed = run("ParentTheory", key, expected=1)
    assert verdict["type"] == "verdict" and not verdict["ok"] and failed["kind"] == "proof", (verdict, failed)
    assert (verdict["failure"], verdict["failure_kind"]) == ("proof", failure_kind), verdict

memory_events = temp / "memory.events"
oom_cases = (('raise Fail "ordinary child failure"', 1, "proof", None),
             ('raise Fail "Run out of store"', 2, "memory", "poly-out-of-store"))
for failure, expected, kind, cause in oom_cases:
    memory_events.write_text("oom_kill 0\n")
    script.write_text(original_script.replace("val _ = export_theory ();", f"""
val _ = let val output = TextIO.openOut (valOf (OS.Process.getEnv "HOLBUILD_TEST_MEMORY_EVENTS"))
        in TextIO.output (output, "oom_kill 1\\n"); TextIO.closeOut output end;
val _ = {failure};
"""))
    key = load_plan(subprocess.check_output([*base, "plan", "--json", *flags, "ParentTheory"]))["nodes"][-1]["input_key"]
    result = subprocess.run(args("ParentTheory", key, "--force=theory"),
                            env={**os.environ, "HOLBUILD_TEST_MEMORY_EVENTS": str(memory_events)},
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == expected, result
    events = [json.loads(line) for line in result.stdout.splitlines()]
    assert memory_events.read_text() == "oom_kill 1\n"
    assert events[-1]["kind"] == kind and events[-1]["memory_cause"] == cause, events
    assert events[-2]["type"] == "verdict" and events[-2]["failure"] == kind, events
    assert ("failure_kind" in events[-2]) == (kind == "proof"), events

# A child's key names its parent's key, not its outputs. After a nondeterministic
# parent rebuild the cached child no longer matches; its rebuild must replace it.
script.write_text(original_script)
Path("src/NondetScript.sml").write_text("""open HolKernel Parse boolLib bossLib;
val _ = new_theory "Nondet";
val _ = new_constant ("c" ^ LargeInt.toString (Time.toMicroseconds (Time.now ())), bool);
val _ = export_theory ();
""")
Path("src/NondetChildScript.sml").write_text("""open HolKernel Parse boolLib bossLib NondetTheory;
val _ = new_theory "NondetChild";
Theorem nondet_child_true: T
Proof
  ACCEPT_TAC TRUTH
QED
val _ = export_theory ();
""")
nondet = {n["id"]: n["input_key"] for n in
          load_plan(subprocess.check_output([*base, "plan", "--json", *flags, "NondetChildTheory"]))["nodes"]}
assert run("NondetTheory", nondet["NondetTheory"])[-1]["type"] == "outputs"
assert run("NondetChildTheory", nondet["NondetChildTheory"])[-1]["type"] == "outputs"
child_manifest = cache / "actions" / nondet["NondetChildTheory"] / "manifest"
stale_child = child_manifest.read_bytes()
rebuilt = subprocess.run([*base, "build", "--force", "NondetTheory"], capture_output=True, text=True, timeout=120)
assert rebuilt.returncode == 0, rebuilt
replaced = run("NondetChildTheory", nondet["NondetChildTheory"])
assert replaced[-1]["type"] == "outputs", replaced
assert child_manifest.read_bytes() != stale_child

# A forced run drops a resident built against since-rebuilt parents before it publishes.
stale_child = child_manifest.read_bytes()
rebuilt = subprocess.run([*base, "build", "--force", "NondetTheory"], capture_output=True, text=True, timeout=120)
assert rebuilt.returncode == 0, rebuilt
forced = run("NondetChildTheory", nondet["NondetChildTheory"], "--force=theory")
assert forced[-1]["type"] == "outputs", forced
assert forced[-1]["manifest_sha256"] == hashlib.sha256(child_manifest.read_bytes()).hexdigest()
assert forced[-1]["manifest_sha256"] != hashlib.sha256(stale_child).hexdigest()

stale_child = child_manifest.read_bytes()
rebuilt = subprocess.run([*base, "build", "--force", "NondetTheory"], capture_output=True, text=True, timeout=120)
assert rebuilt.returncode == 0, rebuilt
code, events, details = streamed("NondetChildTheory", nondet["NondetChildTheory"], "--late-parent", "NondetTheory",
                                early=(("parent_final", {"input_key": nondet["NondetTheory"]}),))
assert code == 0 and events[-1]["type"] == "outputs", (events, details)
assert events[-1]["manifest_sha256"] == hashlib.sha256(child_manifest.read_bytes()).hexdigest()
assert child_manifest.read_bytes() != stale_child
PY
