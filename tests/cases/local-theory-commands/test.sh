#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp" "$?"' EXIT
write_simple_project "$tmp/project" local-theory-commands
link_hol_toolchain_cache "$tmp/cache"
export HOLBUILD_TEST_MODULE_MIN_MISSING=1
cd "$tmp/project"
cat >> holproject.toml <<'TOML'
roots = ["ChildTheory"]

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
                             "run_contract", "target", "edges", "pipeline", "reuse", "sources", "extra_inputs"}
        assert set(node["reuse"]) == {"proof_timeout", "extra_outputs", "require_trace"}
        assert isinstance(node["pipeline"], bool) and isinstance(node["target"], bool)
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
tiny_timeout, _ = plan("tiny-timeout.json")
assert tiny_timeout["ParentTheory"]["reuse"]["proof_timeout"] == 0.000001
changed, _ = plan("changed.json")
assert initial["ParentTheory"]["self_key"] != changed["ParentTheory"]["self_key"]
assert initial["ParentTheory"]["run_contract"] != timeout["ParentTheory"]["run_contract"]
assert {name for name, node in initial.items() if node["target"]} == {"ChildTheory"}
assert {name for name, node in timeout.items() if node["target"]} == {"MiddleTheory"}
assert timeout["ParentTheory"]["reuse"]["proof_timeout"] == 25
assert [order[i]["id"] for i in initial["ChildTheory"]["edges"]] == ["MiddleTheory"]
assert {x["path"] for x in initial["ParentTheory"]["sources"]} == {
    "src/ParentScript.sml", "src/LocalLib.sml", "src/SharedLib.sml"}
assert "listRangeTheory" not in initial
assert initial["ParentTheory"]["extra_inputs"][0]["path"] == "data/message"
assert {x["path"] for x in initial["ParentTheory"]["extra_inputs"]} == {"data/message", "data/table"}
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
assert events[-2]["hol_start_ms"] is not None and events[-2]["proof_exec_us"] is None, events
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

python3 - "$HOLBUILD_BIN" "$tmp" "$managed_holdir" "$SCRIPT_DIR/../../lib/exec_action.sh" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import fcntl
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

bin_path, temp_path, holdir, lock_helpers = sys.argv[1:]
temp = Path(temp_path)
cache = temp / "cache"
has_modules = Path(holdir, "tools-poly/poly/theory_modules.ML").is_file()
base = [bin_path, "--cache-dir", str(cache)]
flags = ["--skip-checkpoints"]
plan = {n["id"]: n for n in json.loads((temp / "changed.json").read_text())["nodes"]}
keys = {name: node["input_key"] for name, node in plan.items()}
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

request = args("ParentTheory", parent)
plan_request = [*base, "plan", "--json", "ParentTheory"]
bad_numbers = ("--max-heap=0", "--jobs=x", "--jobs=999999999999999999999", "--jobs=1x",
               "--child-charge=0", "--machine-max-mem=0")
invalid_options = [(option, "positive integer") for option in bad_numbers]
invalid_options.append(("--remote-cache=", "remote cache URL must not be empty"))
for command, code in ((request, 4), (plan_request, 1)):
    for option in ("--jobs", "--child-charge", "--cache-dir"):
        result = subprocess.run([*base, option, *command[len(base):]],
                                capture_output=True, text=True, timeout=15)
        assert result.returncode == code and not result.stdout and option in result.stderr, result
    for option, detail in invalid_options:
        for argv in ([*command, option], [bin_path, option, *command[1:]]):
            result = subprocess.run(argv, capture_output=True, text=True,
                                    env={**os.environ, "HOLBUILD_OFFLINE": ""}, timeout=15)
            assert result.returncode == code and not result.stdout and detail in result.stderr, result
    result = subprocess.run([*command, "--child-charge=32"], capture_output=True, text=True,
                            env={**os.environ, "HOLBUILD_COOPERATE_DIR": ""}, timeout=15)
    assert result.returncode == code and not result.stdout and "--cooperate-dir" in result.stderr, result

for command, code in ((request, 4), (plan_request, 1)):
    # A consumed valued flag leaves its operand ahead of the command.
    for argv in ([bin_path, "--cache-dir", "--verbose", *command[1:]],
                 [bin_path, "--cache-dir", "--holdir", str(temp / "hol"), *command[1:]],
                 [*command, "--cache-dir", "--verbose"]):
        result = subprocess.run(argv, capture_output=True, text=True, timeout=15)
        assert result.returncode == code and not result.stdout and "--cache-dir requires PATH" in result.stderr, result

# 4294967298 would narrow to descriptor 2 in a C int.
for option in ("--event-fd", "--control-fd"):
    for value in ("9" * 96, "4294967298"):
        invalid = args("ParentTheory", parent, option, value)
        result = subprocess.run(invalid, capture_output=True, text=True, timeout=15)
        assert result.returncode == 4, result
        if option == "--event-fd":
            assert not result.stdout and "invalid --event-fd" in result.stderr, result
        else:
            failure = json.loads(result.stdout)
            assert failure["type"] == "failed" and failure["detail"] == "invalid --control-fd", failure
result = subprocess.run(args("ParentTheory", parent, "--control-fd", "0"), stdin=subprocess.DEVNULL,
                        capture_output=True, text=True, timeout=15)
assert result.returncode == 4, result
assert json.loads(result.stdout)["detail"] == "--control-fd requires --holdir", result

cache_alias = Path("run-theory")
cache_alias.symlink_to(cache, target_is_directory=True)
try:
    dash_cache = Path("-cache")
    dash_cache.symlink_to(cache, target_is_directory=True)
    for option in (["--cache-dir", "run-theory"], ["--cache-dir=run-theory"], ["--cache-dir=-cache"]):
        argv = [bin_path, *option, *plan_request[len(base):]]
        result = subprocess.run(argv, capture_output=True, text=True, timeout=15)
        assert result.returncode == 0 and json.loads(result.stdout)["nodes"][-1]["input_key"] == parent, result
finally:
    cache_alias.unlink()
    dash_cache.unlink(missing_ok=True)

reader, writer = os.pipe()
os.close(reader)
try:
    broken = [*base, "run-theory", *flags, "--target", "ParentTheory", "--input-key", parent,
              "--event-fd", str(writer)]
    result = subprocess.run(broken, pass_fds=(writer,), capture_output=True, text=True, timeout=15)
    assert result.returncode == 3, result
finally:
    os.close(writer)

def message(kind, **fields):
    return json.dumps({"type": kind, **fields}) + "\n"

def timed_out(_signum, _frame):
    raise TimeoutError("no theory event before the test deadline")

signal.signal(signal.SIGALRM, timed_out)

def controlled(target, key, *extra, react, env=None):
    with (temp / "controlled.stderr").open("w+") as diagnostics:
        process = subprocess.Popen(
            args(target, key, "--holdir", holdir, "--control-fd", "0", *extra), stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=diagnostics, text=True, env=env)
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

if sys.platform == "linux":
    watcher_script = Path("src/WatcherScript.sml")
    watcher_header = """open HolKernel Parse boolLib bossLib ParentTheory;
val dir = valOf (OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR");
val _ = new_theory "Watcher";
"""
    blocked_proof = watcher_header + """Theorem watcher_true: parent
Proof
  (fn goal => let
      val () = TextIO.closeOut (TextIO.openOut (OS.Path.concat (dir, "proving")))
      val () = TextIO.closeIn (TextIO.openIn (OS.Path.concat (dir, "release")))
    in ACCEPT_TAC parent_true goal end)
QED
val _ = export_theory ();
"""
    # Blocks before the outline exists, so only the deps-loaded marker can send the event.
    blocked_outline = watcher_header + """val () = TextIO.closeIn (TextIO.openIn (OS.Path.concat (dir, "release")));
Theorem watcher_true: parent
Proof
  ACCEPT_TAC parent_true
QED
val _ = export_theory ();
"""
    cases = (("plain", blocked_proof, ("--force=theory",), "deps_loaded"),
             ("pipelined", blocked_proof, (), "deps_loaded"),
             ("pipelined-outline", blocked_outline, (), "deps_loaded"),
             ("pipelined-outline-write", blocked_proof, (), "outline_ready"),
             ("late", blocked_proof, ("--late-parent", "ParentTheory"), "outline_ready"),
             ("cancel", blocked_proof, ("--late-parent", "ParentTheory"), None))
    for mode, script, options, broken_event in cases:
        watcher_script.write_text(script)
        watcher = json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "WatcherTheory"]))["nodes"][-1]
        assert watcher["pipeline"], watcher
        tools = temp / f"{mode}-watcher"
        tools.mkdir()
        os.mkfifo(tools / "release")
        trace = tools / "writes.trace"
        command = ["strace", "-f", "-qq", "-y", "-Z", "-e", "trace=write", "-e", "signal=none",
                   "-o", str(trace), *args("WatcherTheory", watcher["input_key"], "--holdir", holdir, "--control-fd", "0",
                                          "--tool-cache-dir", str(tools), *options)]
        with (tools / "stderr").open("w+") as diagnostics:
            with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=diagnostics,
                                  text=True, start_new_session=True) as process:
                try:
                    signal.alarm(60)
                    pipe = os.readlink(f"/proc/self/fd/{process.stdout.fileno()}")
                    while not process.stdout.closed:
                        line = process.stdout.readline()
                        assert line, (mode, diagnostics.read())
                        event = json.loads(line)
                        if event["type"] == "module_need":
                            response = message("module_ready", key=event["key"], found=False)
                        elif event["type"] == "tool_cache_need":
                            if broken_event == "deps_loaded":
                                process.stdout.close()
                            response = message("tool_cache_ready", key=event["key"], found=False)
                        elif event["type"] == "deps_loaded" and mode == "pipelined-outline-write":
                            process.stdout.close()
                            continue
                        elif event["type"] == "deps_loaded" and mode in ("late", "cancel"):
                            if broken_event == "outline_ready":
                                process.stdout.close()
                            response = message("parent_outline", input_key=parent, outline_key=outline)
                        elif event["type"] == "outline_ready" and mode == "cancel":
                            while not (tools / "proving").is_file():
                                assert process.poll() is None, process.returncode
                                time.sleep(0.02)
                            process.stdin.write(message("cancel"))
                            process.stdin.flush()
                            break
                        else:
                            raise AssertionError((mode, event))
                        process.stdin.write(response)
                        process.stdin.flush()
                    code = process.wait(timeout=15)
                    diagnostics.seek(0)
                    error = diagnostics.read()
                    assert code == 3, (mode, code, error)
                    if broken_event:
                        assert "event stream:" in error, (mode, error)
                        assert any(pipe in line and broken_event in line and "EPIPE" in line
                                   for line in trace.read_text().splitlines()), trace.read_text()
                    else:
                        remaining = [json.loads(line) for line in process.stdout]
                        assert remaining[-1] == {"type": "abandoned", "why": "cancelled"}, remaining
                finally:
                    signal.alarm(0)
                    if process.poll() is None:
                        os.killpg(process.pid, signal.SIGTERM)
        assert not (cache / "actions" / watcher["input_key"] / "manifest").exists()
        assert not Path(watcher["stem"] + ".dat").exists()
    watcher_script.unlink()

def late_run(expected, *options, input_key=middle, use_outline=True, overlap=False, tool_dir=None):
    def release(event):
        if event["type"] == "module_need":
            return message("module_ready", key=event["key"], found=False)
        if event["type"] == "tool_cache_need":
            return message("tool_cache_ready", key=event["key"], found=False)
        if event["type"] == "deps_loaded":
            if overlap:
                for command in (["build", "--dry-run"], ["clean"]):
                    conflict = subprocess.run([*base, *command, "MiddleTheory"],
                                              capture_output=True, text=True, timeout=15)
                    assert conflict.returncode != 0 and "project is already being modified" in conflict.stderr, conflict
                assert run("ParentTheory", parent)[-1]["type"] == "outputs"
            if use_outline:
                return message("parent_outline", input_key=parent, outline_key=outline)
            return message("parent_final", input_key=parent)
        if event["type"] == "outline_ready" and input_key == middle:
            return message("parent_final", input_key=parent)

    extra = ("--tool-cache-dir", str(tool_dir)) if tool_dir is not None else ()
    code, events, diagnostics = controlled(
        "MiddleTheory", input_key, "--late-parent", "ParentTheory", *extra, *options, react=release)
    assert code == expected, (code, events, diagnostics)
    return events

sig_hash = next(line.split()[2].decode() for line in manifest.splitlines() if line.startswith(b"blob sig "))
changed_sig = (cache / "blobs" / sig_hash).read_bytes() + b"\n(* different final signature *)\n"
changed_hash = hashlib.sha256(changed_sig).hexdigest()
(cache / "blobs" / changed_hash).write_bytes(changed_sig)
conflict = manifest.replace(b"blob sig " + sig_hash.encode(), b"blob sig " + changed_hash.encode())
(parent_action / "manifest").write_bytes(conflict)
events = run("ParentTheory", parent, "--force=theory", expected=3)
assert [e["type"] for e in events if e["type"] in ("outputs", "verdict", "failed")] == ["failed"], events
assert (parent_action / "manifest").read_bytes() == conflict
clean = subprocess.run([*base, "clean", "ParentTheory"], capture_output=True, text=True, timeout=15)
assert clean.returncode == 0, clean
assert not Path(plan["ParentTheory"]["stem"] + ".dat").exists()
cooperate = temp / "cooperate"
cooperate.mkdir()
admitted = late_run(4, "--cooperate-dir", str(cooperate))[-1]
assert admitted["type"] == "failed" and "machine memory admission" in admitted["detail"], admitted
abandoned = late_run(3)[-1]
assert abandoned["type"] == "abandoned" and "signature differs" in abandoned["why"], abandoned
assert not (cache / "actions" / middle / "manifest").exists()
assert not Path(plan["MiddleTheory"]["stem"] + ".dat").exists()

# A corrupt final entry must never validate an outline.
(parent_action / "manifest").write_bytes(manifest.replace(b"blob sig ", b"blob sgi "))
assert late_run(3)[-1]["type"] == "abandoned"
(parent_action / "manifest").write_bytes(manifest)
def drop_modules(*theories):
    for theory in theories:
        for file in cache.glob(f"theory-modules/*/*-{theory}-*.pmo"):
            file.unlink()

def check_late_modules(events):
    names = [event["name"] for event in events if event["type"] == "module_need"]
    assert any(name.startswith("listRange-") for name in names), ("missing listRange module request", events)
    assert not any(name.startswith("Parent-") for name in names), events

late_tools = temp / "middle-tools"
drop_modules("listRange")
late_events = late_run(0, tool_dir=late_tools)
assert late_events[-1]["type"] == "outputs"
if has_modules:
    check_late_modules(late_events)
    assert run("ParentTheory", parent)[-1]["type"] == "outputs"
    assert all(Path(plan["ParentTheory"]["stem"] + suffix).is_file() for suffix in (".dat", ".sig", ".sml"))
    drop_modules("Parent", "listRange")
    installed_events = late_run(0)
    assert any(event["type"] == "outline_ready" for event in installed_events), installed_events
    assert installed_events[-1]["type"] == "outputs", installed_events
    check_late_modules(installed_events)
assert late_run(0, overlap=True)[-1]["type"] == "outputs"
code, plain_events, diagnostics = controlled(
    "MiddleTheory", middle, "--check-only", "--tool-cache-dir", str(late_tools),
    react=lambda e: message("tool_cache_ready", key=e["key"], found=True)
    if e["type"] == "tool_cache_need" else None)
assert code == 0, (code, plain_events, diagnostics)
for event_type in ("tool_cache_need", "tool_cache_written"):
    assert next(e["key"] for e in late_events if e["type"] == event_type) == next(
        e["key"] for e in plain_events if e["type"] == event_type)

prior_log = Path(".holbuild/logs/current/local-theory-commands/ParentTheory/build.log")
prior_log.parent.mkdir(parents=True, exist_ok=True)
if prior_log.is_symlink():
    prior_log.unlink()
prior_log.write_text(
    "holbuild probe-points:\nprior-handle\nholbuild probe-points-end\n"
    "holbuild proof-execution\tstep\tproof\t10\t210\t1\tfinished\n"
)
cutoff = (parent_action / "cutoff").read_bytes()
(parent_action / "cutoff").unlink()
warm_events = run("ParentTheory", parent, "--probes-may-follow")
warm, outputs = warm_events[-2:]
assert outputs["cutoff"] == json.loads(cutoff)
assert (parent_action / "cutoff").read_bytes() == cutoff
assert warm["type"] == "verdict" and warm["ok"] and warm["probe_points"] == [], warm
for field in ("proof_exec_us", "hol_start_ms", "replay_ms", "required_steps_ms", "resume_kind"):
    assert warm[field] is None, warm

middle_script = Path("src/MiddleScript.sml")
original_middle = middle_script.read_text()
middle_script.write_text(original_middle.replace("simp[middle_def, ParentFacts.fact]", 'FAIL_TAC "deliberate late-parent failure"'))
failing_plan = json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "MiddleTheory"]))
failing_middle = failing_plan["nodes"][-1]["input_key"]
assert late_run(3, input_key=failing_middle)[-1]["type"] == "abandoned"
assert late_run(1, input_key=failing_middle, use_outline=False)[-1]["kind"] == "proof"
middle_script.write_text(original_middle)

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
outline_manifest = cache / "actions" / outline / "manifest"
assert b"proof-timeout=2.5" in outline_manifest.read_bytes().splitlines()
child_dat = Path(plan["MiddleTheory"]["stem"] + ".dat")
child_manifest = cache / "actions" / middle / "manifest"
previous = (child_dat.read_bytes(), child_manifest.read_bytes())
for use_outline in (False, True):
    late_strict = late_run(3, "--tactic-timeout", "1", use_outline=use_outline)
    assert [e["type"] for e in late_strict] == ["deps_loaded", "abandoned"], late_strict
    assert (child_dat.read_bytes(), child_manifest.read_bytes()) == previous
allowed = late_run(0, "--tactic-timeout", "1", "--allow-cache-timeout-discrepancy")
assert allowed[-1]["type"] == "outputs", allowed
assert run("MiddleTheory", middle, "--check-only", "--tactic-timeout", "1",
           "--allow-cache-timeout-discrepancy")[-1]["ok"]
assert "proof_timeout=2.5" in metadata.read_text().splitlines(), metadata.read_text()

if sys.platform == "linux":
    registry_script = Path("src/RegistryScript.sml")
    registry_script.write_text("""open HolKernel Parse boolLib bossLib;
fun holbuild_extra_outputs (_ : string list) = ();
val () = holbuild_extra_outputs ["result.txt"];
val _ = new_theory "Registry";
val _ = export_theory ();
""")
    registry = json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "RegistryTheory"]))["nodes"][-1]
    registry_lock = Path(".holbuild/extra-outputs/registry.lock")
    registry_lock.parent.mkdir(parents=True, exist_ok=True)
    entry = Path(holdir).resolve().parent
    usage = entry.parent / ".locks" / f"hol-toolchain-{entry.name}.lock.usage"
    locks = [(Path(".holbuild/locks/project.lock.plan"), "ParentTheory", parent),
             (Path(".holbuild/locks/project.lock"), "ParentTheory", parent),
             (Path(str(metadata) + ".run.lock"), "ParentTheory", parent),
             (registry_lock, "RegistryTheory", registry["input_key"])]
    def cancel_while_locked(lock_path, target, key, *extra, timeout=15):
        trace = temp / "cancel-lock.trace"
        trace.unlink(missing_ok=True)
        with lock_path.open("a+") as lock:
            fcntl.lockf(lock, fcntl.LOCK_EX)
            command = ["strace", "-f", "-qq", "-yy", "-e", "trace=fcntl", "-P", str(lock_path.resolve()),
                       "-P", str(usage), "-o", str(trace),
                       *args(target, key, "--holdir", holdir, "--control-fd", "0", *extra)]
            with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  text=True, start_new_session=True) as process:
                try:
                    subprocess.run(["bash", "-c",
                                    'source "$1"; wait_for_exec_action_lock_conflict "$2" "$3"',
                                    "bash", lock_helpers, str(trace), str(process.pid)], check=True, timeout=timeout)
                    assert any(str(usage) in line and "F_SETLK" in line and "l_type=F_RDLCK" in line
                               and line.rstrip().endswith("= 0") for line in trace.read_text().splitlines())
                    stdout, stderr = process.communicate(message("cancel"), timeout=10)
                    assert process.returncode == 3, (process.returncode, stdout, stderr)
                    events = [json.loads(line) for line in stdout.splitlines()]
                    assert events[-1] == {"type": "abandoned", "why": "cancelled"}, stdout
                finally:
                    if process.poll() is None:
                        os.killpg(process.pid, signal.SIGTERM)

    for lock_path, target, key in locks:
        cancel_while_locked(lock_path, target, key)
    assert {p for p in registry_lock.parent.rglob("*") if p.is_file()} == {registry_lock}
    assert not Path(registry["stem"] + ".dat").exists()
    assert not Path("src/result.txt").exists()
    assert not Path(".holbuild/dep/local-theory-commands/src/RegistryScript.sml.key").exists()

    # A script that exits cleanly without its declared output fails for good.
    unwritten = run("RegistryTheory", registry["input_key"], expected=1)
    assert unwritten[-1]["type"] == "failed" and "did not produce declared extra output" in unwritten[-1]["detail"], unwritten
    assert not (cache / "actions" / registry["input_key"] / "manifest").exists()

    # Retiring an output the theory no longer declares waits on the registry lock too.
    # A forced run takes the plain path, which records the theory's outputs.
    write_result = 'val () = TextIO.closeOut (TextIO.openOut "result.txt");\n'
    registry_script.write_text(registry_script.read_text() + write_result)
    declared = json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "RegistryTheory"]))["nodes"][-1]
    assert run("RegistryTheory", declared["input_key"])[-1]["type"] == "outputs"
    assert Path("src/result.txt").exists()
    registry_script.write_text(registry_script.read_text().replace('["result.txt"]', "[]").replace(write_result, ""))
    retired = json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "RegistryTheory"]))["nodes"][-1]
    cancel_while_locked(registry_lock, "RegistryTheory", retired["input_key"], "--force=theory", timeout=60)
    assert Path("src/result.txt").exists()
    assert run("RegistryTheory", retired["input_key"], "--force=theory")[-1]["type"] == "outputs"
    assert not Path("src/result.txt").exists()
    subprocess.run([*base, "clean", "RegistryTheory"], check=True, capture_output=True, timeout=30)
    registry_script.unlink()

config = Path("holproject.toml")
original_config = config.read_text()
rev = json.loads((temp / "plan.json").read_text())["toolchain"]["rev"]
assert rev in original_config
config.write_text(original_config.replace(rev, "0" * 40, 1))
mismatch = subprocess.run([*base, "plan", "--json", "--holdir", holdir, "ParentTheory"],
                          capture_output=True, text=True, timeout=15)
assert mismatch.returncode != 0 and not mismatch.stdout and "--holdir must match" in mismatch.stderr, mismatch
config.write_text(original_config)
for override in ("cache = false", "always_reexecute = true"):
    config.write_text(original_config + f"\n[actions.ParentTheory]\n{override}\n")
    restricted_plan = json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "ParentTheory"]))
    restricted_parent = restricted_plan["nodes"][-1]
    assert not restricted_parent["pipeline"], restricted_parent
    key = restricted_parent["input_key"]
    assert key != parent
    resident = conflict.replace(b"input_key=" + parent.encode(), b"input_key=" + key.encode())
    action = cache / "actions" / key
    action.mkdir()
    (action / "manifest").write_bytes(resident)
    sig = Path(restricted_parent["stem"] + ".sig")
    before_sig, before_metadata = sig.read_bytes(), metadata.read_bytes()
    rejected = run("ParentTheory", key, expected=4)
    assert [e["type"] for e in rejected] == ["failed"], rejected
    assert rejected[-1]["kind"] == "rejected" and override.split()[0] in rejected[-1]["detail"], rejected
    assert (action / "manifest").read_bytes() == resident
    assert sig.read_bytes() == before_sig and metadata.read_bytes() == before_metadata
    outline_key = hashlib.sha256(f"holbuild-outline-v1\n{key}\n".encode()).hexdigest()
    assert not (cache / "actions" / outline_key / "manifest").exists()
    assert (parent_action / "manifest").read_bytes() == manifest
config.write_text(original_config)
# A late parent the theory only orders after is never loaded, so it can't stand in.
config.write_text(original_config + '\n[actions.OrderedTheory]\ndeps = ["ParentTheory"]\n')
ordered_script = Path("src/OrderedScript.sml")
ordered_script.write_text('open HolKernel Parse boolLib bossLib;\nval _ = new_theory "Ordered";\nval _ = export_theory ();\n')
ordered = json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "OrderedTheory"]))["nodes"][-1]
unloaded = run("OrderedTheory", ordered["input_key"], "--holdir", holdir, "--control-fd", "0", "--late-parent", "ParentTheory",
               expected=4)
assert unloaded[-1]["kind"] == "rejected" and "does not load" in unloaded[-1]["detail"], unloaded
ordered_script.unlink()
config.write_text(original_config)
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
child_plan = json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "ChildTheory"]))
child = child_plan["nodes"][-1]["input_key"]

def answer(e):
    if e["type"] == "tool_cache_need":
        return message("tool_cache_ready", key=e["key"], found=False)
    if e["type"] == "module_need":
        return message("module_ready", key=e["key"], found=False)

if has_modules:
    for file in cache.glob("theory-modules/*/*-Parent-*.pmo"):
        file.unlink()

code, tool_events, diagnostics = controlled(
    "ChildTheory", child, "--tool-cache-dir", str(tool_cache),
    "--scratch-input", str(scratch), react=answer)
assert code == 0, (code, tool_events, diagnostics)
assert (tool_cache / "message").read_text() == scratch.read_text()
need = next(e for e in tool_events if e["type"] == "tool_cache_need")
written = next(e for e in tool_events if e["type"] == "tool_cache_written")
assert written["key"] == need["key"] and written["files"] == ["message"]
if has_modules:
    needs = {e["key"] for e in tool_events if e["type"] == "module_need" and e["name"].startswith("Middle-")}
    writes = [e for e in tool_events if e["type"] == "module_written" and e["key"] in needs]
    assert writes and all(Path(e["path"]).is_file() for e in writes), (needs, diagnostics)
    middle_module = writes[0]
    parent_key = next(e["key"] for e in tool_events
                      if e["type"] == "module_need" and e["name"].startswith("Parent-"))
    parent_module = next(e for e in tool_events if e["type"] == "module_written" and e["key"] == parent_key)
    Path(middle_module["path"]).unlink()

    def evict_before_writer(e):
        if e["type"] == "module_need" and e["key"] == middle_module["key"]:
            Path(parent_module["path"]).unlink()
        return answer(e)

    # A new input key keeps this run on the speculative path, where the
    # post-build writer owns module installation.
    child_script.write_text(child_script.read_text().replace("child_tool_true:", "child_tool_again:"))
    changed_child = json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "ChildTheory"]))["nodes"][-1]
    assert changed_child["pipeline"] and changed_child["input_key"] != child, changed_child
    code, events, diagnostics = controlled(
        "ChildTheory", changed_child["input_key"], "--tool-cache-dir", str(tool_cache),
        "--scratch-input", str(scratch), react=evict_before_writer)
    assert code == 0, (code, events, diagnostics)
    assert any(e["type"] == "outline_ready" for e in events), events
    assert any(e["type"] == "module_need" and e["key"] == middle_module["key"] for e in events), events
    assert not any(e["type"] == "module_need" and e["key"] == parent_module["key"] for e in events), events
    assert parent_module in events and Path(parent_module["path"]).is_file(), events

    pause = temp / "module-link-pause"
    pause.mkdir()
    installed = sorted(Path(event["path"]) for event in (middle_module, parent_module))
    for file in installed:
        file.unlink()
    child_script.write_text(child_script.read_text().replace("child_tool_again:", "child_tool_partial:"))
    partial_child = json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "ChildTheory"]))["nodes"][-1]

    def break_second_link():
        try:
            deadline = time.monotonic() + 20
            while not (pause / "reached").exists():
                assert time.monotonic() < deadline, "module writer did not reach installation"
                time.sleep(0.02)
            first, second = [path.parent / ".writer" / path.name for path in installed]
            assert first.is_file() and second.is_file(), (first, second)
            second.unlink()
            second.mkdir()
        finally:
            (pause / "release").touch()

    with ThreadPoolExecutor(max_workers=1) as executor:
        sabotage = executor.submit(break_second_link)
        code, events, diagnostics = controlled(
            "ChildTheory", partial_child["input_key"], "--tool-cache-dir", str(tool_cache),
            "--scratch-input", str(scratch), react=answer,
            env={**os.environ, "HOLBUILD_TEST_WRITER_PAUSE": str(pause)})
        sabotage.result()
    assert code == 0 and "theory modules not written" in diagnostics, (code, events, diagnostics)
    assert installed[0].is_file() and not installed[1].exists(), ("wrong partial install", installed, diagnostics)
    assert any(e["type"] == "module_written" and e["path"] == str(installed[0])
               and e in (middle_module, parent_module) for e in events), ("missing installed module event", events, diagnostics)

script = Path("src/ParentScript.sml")
original_script = script.read_text()
script.write_text(original_script.replace('val _ = new_theory "Parent";',
                                          'val _ = OS.Process.sleep (Time.fromSeconds 60);\n'
                                          'val _ = new_theory "Parent";'))
slow_plan = json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "ParentTheory"]))

def cancel_before_launch(event):
    if event["type"] == "tool_cache_need":
        return message("cancel")
    return answer(event)

code, cancelled, diagnostics = controlled(
    "ParentTheory", slow_plan["nodes"][-1]["input_key"], "--tool-cache-dir", str(tool_cache),
    react=cancel_before_launch)
assert code == 3 and cancelled[-1] == {"type": "abandoned", "why": "cancelled"}, (code, cancelled, diagnostics)
assert not any(e["type"] in ("deps_loaded", "outline_ready", "verdict", "outputs") for e in cancelled), cancelled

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

memory_events = temp / "memory.events"
shared_counter_bump = '''
val _ = let
  val events = TextIO.openOut (valOf (OS.Process.getEnv "HOLBUILD_TEST_MEMORY_EVENTS"))
in
  TextIO.output (events, "oom_kill 1\\n");
  TextIO.closeOut events
end;
'''
oom_cases = (
    (shared_counter_bump, 'raise Fail "ordinary child failure"', 1, "proof", None),
    (shared_counter_bump,
     "Posix.Process.kill (Posix.Process.K_PROC (Posix.ProcEnv.getpid ()), Posix.Signal.kill)",
     3, "infra", None),
    ("", 'raise Fail "Run out of store"', 2, "memory", "poly-out-of-store"),
)
for prelude, failure, expected, kind, cause in oom_cases:
    memory_events.write_text("oom_kill 0\n")
    script.write_text(original_script + prelude + f"\nval _ = {failure};\n")
    key = json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "ParentTheory"]))["nodes"][-1]["input_key"]
    result = subprocess.run(args("ParentTheory", key, "--force=theory"),
                            env={**os.environ, "HOLBUILD_TEST_MEMORY_EVENTS": str(memory_events)},
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == expected, result
    events = [json.loads(line) for line in result.stdout.splitlines()]
    assert events[-1]["kind"] == kind and events[-1]["memory_cause"] == cause, events
    if expected in (1, 2):
        assert events[-2]["type"] == "verdict" and events[-2]["failure"] == kind, events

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
          json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "NondetChildTheory"]))["nodes"]}
assert run("NondetTheory", nondet["NondetTheory"])[-1]["type"] == "outputs"
assert run("NondetChildTheory", nondet["NondetChildTheory"])[-1]["type"] == "outputs"
child_manifest = cache / "actions" / nondet["NondetChildTheory"] / "manifest"
stale_child = child_manifest.read_bytes()
rebuilt = subprocess.run([*base, "build", "--force", "NondetTheory"], capture_output=True, text=True, timeout=120)
assert rebuilt.returncode == 0, rebuilt
replaced = run("NondetChildTheory", nondet["NondetChildTheory"])
assert replaced[-1]["type"] == "outputs", replaced
assert child_manifest.read_bytes() != stale_child

# An entry whose Theory.sml names a fixed .dat path fails every restore, so it is dropped and rebuilt.
current_child = child_manifest.read_bytes()
child_sml = next(line.split()[2].decode() for line in current_child.splitlines() if line.startswith(b"blob sml "))
fixed_sml = (cache / "blobs" / child_sml).read_bytes() + b'\nval _ = "/fixed/NondetChildTheory.dat";\n'
fixed_hash = hashlib.sha256(fixed_sml).hexdigest()
(cache / "blobs" / fixed_hash).write_bytes(fixed_sml)
nonportable = current_child.replace(b"blob sml " + child_sml.encode(), b"blob sml " + fixed_hash.encode())
child_manifest.write_bytes(nonportable)
rebuilt_child = run("NondetChildTheory", nondet["NondetChildTheory"])
assert rebuilt_child[-1]["type"] == "outputs", rebuilt_child
assert child_manifest.read_bytes() not in (nonportable, b"")
PY
