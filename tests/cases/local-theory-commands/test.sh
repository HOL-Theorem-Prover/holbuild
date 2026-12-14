#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp"' EXIT
write_simple_project "$tmp/project" local-theory-commands
link_hol_toolchain_cache "$tmp/cache"
cd "$tmp/project"

cat > src/SharedLib.sml <<'SML'
structure SharedLib = struct fun identity x = x end
SML
cat > src/LocalLib.sml <<'SML'
structure LocalLib = struct val identity = SharedLib.identity end
SML
mkdir -p data
printf '%s\n' fixture > data/message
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
open HolKernel Parse boolLib bossLib ParentTheory;
val _ = new_theory "Middle";
Definition middle_def:
  middle = parent
End
Theorem middle_true: middle
Proof
  simp[middle_def, parent_true]
QED
val _ = export_theory ();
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

"$HOLBUILD_BIN" --cache-dir "$tmp/cache" plan --holdir "$HOLDIR" --json --skip-checkpoints > "$tmp/plan.json"
"$HOLBUILD_BIN" plan --json --cache-dir "$tmp/cache" --skip-checkpoints --tactic-timeout 25 > "$tmp/timeout.json"
printf '\n(* A transitive input changed. *)\n' >> src/SharedLib.sml
"$HOLBUILD_BIN" plan --json --cache-dir "$tmp/cache" --skip-checkpoints > "$tmp/changed.json"

python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import re
import sys

temp = Path(sys.argv[1])

def plan(file):
    lines = (temp / file).read_text().splitlines()
    assert len(lines) == 1, lines
    graph = json.loads(lines[0])
    assert set(graph) == {"api_version", "minimum_version", "toolchain", "nodes"}
    assert graph["api_version"] == 1
    assert re.fullmatch(r"\d+\.\d+\.\d+", graph["minimum_version"])
    toolchain = graph["toolchain"]
    assert set(toolchain) == {"git", "rev", "kernel", "theory_key", "exact_key", "base_state"}
    for name in ("theory_key", "exact_key", "base_state"):
        assert re.fullmatch(r"[0-9a-f]{64}", toolchain[name])
    nodes = graph["nodes"]
    for node in nodes:
        assert set(node) == {"id", "stem", "input_key", "self_key", "deps_key",
                             "run_contract", "edges", "pipeline", "reuse", "sources", "extra_inputs"}
        assert set(node["reuse"]) == {"proof_timeout", "extra_outputs", "require_trace"}
        assert isinstance(node["pipeline"], bool)
        assert all(0 <= index < len(nodes) for index in node["edges"])
        for name in ("input_key", "self_key", "deps_key", "run_contract"):
            assert re.fullmatch(r"[0-9a-f]{64}", node[name])
        for entry in node["sources"] + node["extra_inputs"]:
            assert re.fullmatch(r"[0-9a-f]{64}", entry["sha256"])
        for path in [node["stem"]] + [x["path"] for x in node["sources"] + node["extra_inputs"]]:
            assert all(part not in ("", ".", "..") for part in path.split("/")), path
    return {n["id"]: n for n in nodes}, nodes

initial, order = plan("plan.json")
timeout, _ = plan("timeout.json")
changed, _ = plan("changed.json")
assert initial["ParentTheory"]["self_key"] != changed["ParentTheory"]["self_key"]
assert initial["ParentTheory"]["run_contract"] != timeout["ParentTheory"]["run_contract"]
assert timeout["ParentTheory"]["reuse"]["proof_timeout"] == 25
assert [order[i]["id"] for i in initial["ChildTheory"]["edges"]] == ["MiddleTheory"]
assert {x["path"] for x in initial["ParentTheory"]["sources"]} == {
    "src/ParentScript.sml", "src/LocalLib.sml", "src/SharedLib.sml"}
assert initial["ParentTheory"]["extra_inputs"][0]["path"] == "data/message"
(temp / "parent-key").write_text(changed["ParentTheory"]["input_key"])
PY

for invalid in --scratch-input --tool-cache --max-heap; do
  if "$HOLBUILD_BIN" plan --json "$invalid" 100 ParentTheory > "$tmp/rejected"; then
    echo "plan accepted $invalid" >&2
    exit 1
  fi
  test ! -s "$tmp/rejected"
done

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
assert any(event["type"] == "deps_loaded" for event in events), events
outputs = events[-1]
assert outputs["type"] == "outputs" and outputs["input_key"] == key, events
action = temp / "cache" / "actions" / key
manifest = (action / "manifest").read_bytes()
assert outputs["manifest_sha256"] == hashlib.sha256(manifest).hexdigest()
assert outputs["cutoff"] == json.loads((action / "cutoff").read_bytes())
PY

# Test both publishers from source in separate build roots.
mkdir "$tmp/ordinary"
cp holproject.toml "$tmp/ordinary/"
cp -R src data "$tmp/ordinary/"
link_hol_toolchain_cache "$tmp/ordinary-cache"
(cd "$tmp/ordinary" && "$HOLBUILD_BIN" --cache-dir "$tmp/ordinary-cache" build --skip-checkpoints ParentTheory)
cmp "$tmp/cache/actions/$key/manifest" "$tmp/ordinary-cache/actions/$key/manifest"

python3 - "$HOLBUILD_BIN" "$tmp" "$HOLDIR" <<'PY'
import json
from pathlib import Path
import signal
import subprocess
import sys

bin_path, temp_path, holdir = sys.argv[1:]
temp = Path(temp_path)
cache = temp / "cache"
base = [bin_path, "--cache-dir", str(cache)]
flags = ["--skip-checkpoints"]
keys = {n["id"]: n["input_key"] for n in json.loads((temp / "changed.json").read_text())["nodes"]}
parent = keys["ParentTheory"]
middle = keys["MiddleTheory"]
parent_action = cache / "actions" / parent
manifest = (parent_action / "manifest").read_bytes()
events = [json.loads(line) for line in (temp / "events").read_text().splitlines()]
outline = next(event["outline_key"] for event in events if event["type"] == "outline_ready")

def args(target, key, *extra):
    return [*base, "run-theory", *flags, "--target", target,
            "--input-key", key, "--event-fd", "1", *extra]

def run(target, key, *extra, expected=0):
    result = subprocess.run(args(target, key, *extra), capture_output=True, text=True, timeout=30)
    assert result.returncode == expected, (result.returncode, result.stdout, result.stderr)
    return [json.loads(line) for line in result.stdout.splitlines()]

def message(kind, **fields):
    return json.dumps({"type": kind, **fields}) + "\n"

def timed_out(_signum, _frame):
    raise TimeoutError("no theory event before the test deadline")

signal.signal(signal.SIGALRM, timed_out)

def controlled(target, key, *extra, react):
    with (temp / "controlled.stderr").open("w+") as diagnostics:
        process = subprocess.Popen(
            args(target, key, "--control-fd", "0", *extra), stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=diagnostics, text=True)
        events = []
        try:
            signal.alarm(90)
            for line in process.stdout:
                event = json.loads(line)
                events.append(event)
                response = react(event)
                if response:
                    process.stdin.write(response)
                    process.stdin.flush()
            code = process.wait(timeout=5)
        finally:
            signal.alarm(0)
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=10)
            process.stdin.close()
            process.stdout.close()
        diagnostics.seek(0)
        return code, events, diagnostics.read()

def late_run(expected):
    def release(event):
        if event["type"] == "deps_loaded":
            return message("parent_outline", input_key=parent, outline_key=outline)
        if event["type"] == "outline_ready":
            return message("parent_final", input_key=parent)

    code, events, diagnostics = controlled("MiddleTheory", middle, "--late-parent", "ParentTheory", react=release)
    assert code == expected, (code, events, diagnostics)
    return events

assert late_run(0)[-1]["type"] == "outputs"

# A corrupt final entry must never validate an outline.
(parent_action / "manifest").write_bytes(manifest.replace(b"blob sig ", b"blob sgi "))
assert late_run(3)[-1]["type"] == "abandoned"
(parent_action / "manifest").write_bytes(manifest)

checked = run("ParentTheory", parent, "--check-only")
assert checked[-1]["type"] == "verdict" and checked[-1]["ok"]
assert not any(e["type"] == "outputs" for e in checked)
assert (parent_action / "manifest").read_bytes() == manifest
(parent_action / "cutoff").unlink()
assert run("ParentTheory", parent)[-1]["type"] == "outputs"
assert (parent_action / "cutoff").is_file()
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

tool_cache = temp / "tools"
scratch = temp / "scratch"
scratch.write_text("cache tool input")
Path("src/ChildScript.sml").write_text("""open HolKernel Parse boolLib bossLib MiddleTheory;
val _ = new_theory "Child";
val dir = valOf (OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR");
val input = TextIO.openIn (valOf (OS.Process.getEnv "HOLBUILD_SCRATCH_INPUT"));
val text = TextIO.inputAll input before TextIO.closeIn input;
val out = TextIO.openOut (OS.Path.concat (dir, "message"));
val _ = TextIO.output (out, text) before TextIO.closeOut out;
val _ = export_theory ();
""")
child_plan = json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "ChildTheory"]))
child = child_plan["nodes"][-1]["input_key"]

def answer(e):
    if e["type"] == "tool_cache_need":
        return message("tool_cache_ready", key=e["key"], found=False)
    if e["type"] == "module_need":
        return message("module_ready", key=e["key"], found=False)

code, tool_events, diagnostics = controlled(
    "ChildTheory", child, "--force=theory", "--tool-cache-dir", str(tool_cache),
    "--scratch-input", str(scratch), react=answer)
assert code == 0, (code, tool_events, diagnostics)
assert (tool_cache / "message").read_text() == scratch.read_text()
need = next(e for e in tool_events if e["type"] == "tool_cache_need")
written = next(e for e in tool_events if e["type"] == "tool_cache_written")
assert written["key"] == need["key"] and written["files"] == ["message"]
if Path(holdir, "tools-poly/poly/theory_modules.ML").is_file():
    needs = {e["key"] for e in tool_events if e["type"] == "module_need" and e["name"].startswith("Parent-")}
    writes = [e for e in tool_events if e["type"] == "module_written" and e["key"] in needs]
    assert writes and all(Path(e["path"]).is_file() for e in writes), [e for e in tool_events if e["type"].startswith("module_") and e.get("key") in needs]

script = Path("src/ParentScript.sml")
original_script = script.read_text()
script.write_text(original_script.replace('val _ = new_theory "Parent";',
                                          'val _ = OS.Process.sleep (Time.fromSeconds 60);\n'
                                          'val _ = new_theory "Parent";'))
slow_plan = json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "ParentTheory"]))

def cancel_after_load(event):
    return message("cancel") if event["type"] == "deps_loaded" else answer(event)

code, cancelled, diagnostics = controlled(
    "ParentTheory", slow_plan["nodes"][-1]["input_key"], "--force=theory", react=cancel_after_load)
assert code == 3, (code, cancelled, diagnostics)
assert cancelled[-1] == {"type": "abandoned", "why": "cancelled"}, cancelled
script.write_text(original_script)
script.write_text(script.read_text().replace("simp[parent_def]", "FAIL_TAC \"deliberate proof failure\""))
new_plan = json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "ParentTheory"]))
failed = run("ParentTheory", new_plan["nodes"][-1]["input_key"], expected=1)
assert failed[-2]["type"] == "verdict" and not failed[-2]["ok"], failed
assert failed[-1]["kind"] == "proof", failed
PY
