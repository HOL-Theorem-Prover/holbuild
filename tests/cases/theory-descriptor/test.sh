#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp" "$?"' EXIT
write_simple_project "$tmp/project" theory-descriptor
link_hol_toolchain_cache "$tmp/cache"
cd "$tmp/project"

write_action_theorem "$PWD" Parent "bool" parent_true "simp[]"
cat >> src/ParentScript.sml <<'SML'

fun holbuild_extra_outputs (_ : string list) = ();
val _ = holbuild_extra_outputs ["parent.txt"];
val _ = let val out = TextIO.openOut "parent.txt"
        in TextIO.output (out, "parent output\n"); TextIO.closeOut out end;
SML
mkdir data
printf '%s\n' fixture > data/value
cat > src/LocalLib.sig <<'SML'
signature LocalLib = sig val used : bool end
SML
cat > src/LocalLib.sml <<'SML'
structure LocalLib :> LocalLib = struct val _ = ParentTheory.parent_true; val used = true end
SML
mkdir -p src/generated
printf '%s\n' 'structure OffGraph = struct end' > src/generated/OffGraph.sml
cat > src/WriterScript.sml <<'SML'
Theory Writer
Ancestors bool

fun holbuild_extra_outputs (_ : string list) = ();
val _ = holbuild_extra_outputs ["takeover.txt"];
val _ = let val out = TextIO.openOut "takeover.txt"
        in TextIO.output (out, "writer\n"); TextIO.closeOut out end;
SML
cat > src/TargetScript.sml <<'SML'
Theory Target
Ancestors Parent
Libs LocalLib

fun holbuild_extra_deps (_ : string list) = ();
val _ = holbuild_extra_deps ["../data/value"];
val true = LocalLib.used;
val _ = case OS.Process.getEnv "HOLBUILD_TEST_DESCRIPTOR_CANCEL_FIFO" of
    SOME path => TextIO.closeIn (TextIO.openIn path)
  | NONE => ();
val delayed_load = load;
fun slow tac goal = (OS.Process.sleep (Time.fromMilliseconds 50); tac goal);
val _ = TextIO.closeIn (TextIO.openIn "../data/value");
val _ = Theory.add_ML_dependency ("Off" ^ "Graph");
val _ = Theory.register_hook ("wait before export", fn TheoryDelta.ExportTheory "Target" =>
  (case OS.Process.getEnv "HOLBUILD_TEST_TAKEOVER_EXPORT_RELEASE" of
      NONE => ()
    | SOME path => (TextIO.closeOut (TextIO.openOut (path ^ ".ready"));
                    while not (OS.FileSys.access (path, [])) do OS.Process.sleep (Time.fromMilliseconds 10)))
  | _ => ());

Theorem first: T
Proof
  slow (simp[])
QED

Theorem last: T
Proof
  slow (simp[])
QED
SML

holdir=$("$HOLBUILD_BIN" --cache-dir "$tmp/cache" buildhol)
"$HOLBUILD_BIN" --cache-dir "$tmp/cache" build ParentTheory
python3 - "$HOLBUILD_BIN" "$tmp" "$holdir" <<'PY'
import hashlib
import json
from machine_plan import load_plan
import os
import select
import shutil
import subprocess
import sys
import time
from pathlib import Path

binary, work, holdir = sys.argv[1:]
work = Path(work)
cache = work / "cache"
descriptor = work / "descriptor"
session = work / "session"
source = Path("src/TargetScript.sml")
base = [binary, "--cache-dir", str(cache)]
common = ["run-theory", "--holdir", holdir, "--event-fd", "1", "--session-checkpoints", str(session)]


def command(node, *args, cache_dir=cache):
    descriptor.write_text(node["descriptor"])
    return [binary, "--cache-dir", str(cache_dir), *common, "--descriptor", str(descriptor), *args]


def run_saved(node, *args, cone_path=None, cache_dir=cache, cwd=None):
    result = subprocess.run(command(node, "--cone-index", str(cone_path or cone), *args, cache_dir=cache_dir),
                            text=True, capture_output=True, timeout=60, cwd=cwd or minimal)
    return result.returncode, [json.loads(line) for line in result.stdout.splitlines()], result.stderr


def digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


def plan_document(*flags):
    return load_plan(subprocess.check_output([*base, "plan", "--json", *flags, "TargetTheory"]))


def plan(*flags, target="TargetTheory"):
    return next(node for node in plan_document(*flags)["nodes"] if node["id"] == target)


def run_full(node, *args, expected=0):
    result = subprocess.run(command(node, *args), capture_output=True, text=True, timeout=60)
    events = [json.loads(line) for line in result.stdout.splitlines()]
    assert result.returncode == expected, (events, result.stderr)
    return events


def emitted_cone(events):
    return next(event for event in events if event["type"] == "cone_index")


def loaded_heap(events):
    return next(event["heap_key"] for event in events if event["type"] == "deps_loaded")


original_text = source.read_text()
handoff = work / "target.handoff"
load_file = work / "loads"
deps_file = work / "deps"
original_plan = plan_document("--plan-out", str(handoff), "--load-index-out", str(load_file), "--plan-deps-out", str(deps_file))
assert "load_index" not in original_plan
assert Path(holdir).parent.name == original_plan["toolchain"]["install_key"]
caps = json.loads(subprocess.check_output([binary, "--version", "--json"]))
assert (caps["api_version"], caps["machine_plan"], caps["theory_descriptor"]) == (1, 3, 2)
original = next(node for node in original_plan["nodes"] if node["target"])
cone_root = work / "cones"
parent_descriptor = plan(target="ParentTheory")
assert not parent_descriptor["target"]
assert run_full(parent_descriptor, "--write-cone-index", str(cone_root))[-1]["type"] == "outputs"
check_parent = plan("--check-only", target="ParentTheory")
assert run_full(check_parent, "--check-only", "--force=theory",
                "--session-checkpoints", str(work / "check-parent-session"))[-1]["type"] == "outputs"
initial = run_full(original, "--plan", str(handoff), "--write-cone-index", str(cone_root))
receipt = emitted_cone(initial)
cone = Path(receipt["path"])
metadata, = Path(".holbuild").rglob("TargetScript.sml.key")
assert f'deps_output_key={receipt["deps_output_key"]}' in metadata.read_text().splitlines()
assert (cone / "keys").read_text().splitlines()[1:] == [original["deps_key"], receipt["deps_output_key"]]
output = initial[-1]
parent, = [entry for entry in output["cutoff"]["dat_parents"] if entry["name"] == "Parent"]
assert (cone / "parents/Parent").read_text() == parent["digest"]
cone_stamp = (cone / "keys").stat().st_mtime_ns

cold_root = work / "cold"
for leaf in (source, Path("data/value"), Path("src/LocalLib.sig"), Path("src/LocalLib.sml")):
    dest = cold_root / leaf
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(leaf.read_bytes())
cold_cones = work / "cold-cones"
cold_flags = ["--cone-index-dir", str(cold_cones), "--plan-deps-key", original_plan["plan_deps_key"]]
result = subprocess.run(command(original, *cold_flags, "--plan-deps", str(deps_file),
                                "--load-index", str(load_file), "--write-cone-index",
                                "--force=theory"),
                        cwd=cold_root, capture_output=True, text=True, timeout=60)
cold = [json.loads(line) for line in result.stdout.splitlines()]
assert result.returncode == 0, (cold, result.stderr)
cold_receipt = emitted_cone(cold)
assert cold_receipt["deps_output_key"] == receipt["deps_output_key"], (cold, initial)
assert cold[-1]["cutoff"] == output["cutoff"], (cold, initial)
assert (cold_root / "src/parent.txt").read_text() == "parent output\n"
assert (cold_cones / "plan-deps" / original_plan["plan_deps_key"]).read_bytes() == deps_file.read_bytes()
assert (cold_cones / "loads" / original_plan["load_index_key"]).is_dir()
assert loaded_heap(cold) == loaded_heap(initial)

if sys.platform.startswith("linux"):
    remapped_parent = cold_root / ".holbuild/obj/src/.hol/objs/ParentTheory.dat"
    assert remapped_parent.is_file()
    trace = work / "restore-unlinks"
    repeated = subprocess.run([
        "strace", "-f", "-qq", "-e", "trace=unlink,unlinkat", "-e", "signal=none",
        "-P", str(remapped_parent), "-o", str(trace),
        *command(original, *cold_flags),
    ], cwd=cold_root, capture_output=True, text=True, timeout=60)
    assert repeated.returncode == 0, repeated
    assert not trace.read_text(), trace.read_text()

staged_library = cold_root / "src/LocalLib.sml"
library_bytes = staged_library.read_bytes()
try:
    staged_library.write_bytes(b"(* Staged after planning. *)\n" + library_bytes)
    rejected = subprocess.run(command(original, *cold_flags, "--force=theory"), cwd=cold_root,
                              capture_output=True, text=True, timeout=60)
    rejected_events = [json.loads(line) for line in rejected.stdout.splitlines()]
    assert rejected.returncode == 3 and rejected_events[-1]["type"] == "failed", (rejected_events, rejected.stderr)
    assert "library input changed since planning" in rejected_events[-1]["detail"], rejected_events
    assert all(event["type"] != "verdict" for event in rejected_events), rejected_events
finally:
    staged_library.write_bytes(library_bytes)

heap_store = cache / "checkpoint-store"
saved_preloads = set(heap_store.glob("*/deps_loaded.save.modules"))
changed_library = library_bytes.replace(b"used = true", b"used = true andalso true")
assert changed_library != library_bytes
other_library = work / "other-snapshot/src/LocalLib.sml"
other_library.parent.mkdir(parents=True)
other_library.write_bytes(changed_library)
manifest = cold_root / ".holbuild/obj/src/.hol/objs/LocalLib.uo"
other_manifest = manifest.read_bytes().replace(bytes(staged_library), bytes(other_library))
assert bytes(other_library) in other_manifest
for path, changed, kind, detail in (
    (staged_library, changed_library, "infra", "library input changed since planning"),
    (staged_library, b"structure LocalLib = struct val used = missing_definition end\n",
     "infra", "library input changed since planning"),
    (manifest, other_manifest, "infra", "library load manifest changed"),
    (cold_root / "data/value", b"changed during staging\n", "invalid_descriptor", "declared extra input changed"),
):
    before = path.read_bytes()
    race_command = command(original, *cold_flags, "--edit-base-sha", digest(original_text),
                           "--tool-cache-dir", str(work / "changed-input-tools"), "--control-fd", "0")
    session_arg = race_command.index("--session-checkpoints")
    del race_command[session_arg:session_arg + 2]
    with subprocess.Popen(race_command, cwd=cold_root, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as proc:
        try:
            assert select.select([proc.stdout], [], [], 30)[0], "no tool cache request"
            request = json.loads(proc.stdout.readline())
            assert request["type"] == "tool_cache_need", request
            replacement = path.with_suffix(".replacement")
            replacement.write_bytes(changed)
            replacement.replace(path)
            response = json.dumps({"type": "tool_cache_ready", "key": request["key"], "found": False})
            race_stdout, race_log = proc.communicate(response + "\n", timeout=60)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.communicate()
            path.write_bytes(before)
    race_events = [json.loads(line) for line in race_stdout.splitlines()]
    assert proc.returncode == 3 and not any(e["type"] == "verdict" for e in race_events), (race_events, race_log)
    assert (race_events[-1].get("kind") or race_events[-1]["reason"]) == kind, race_events
    assert detail in race_events[-1]["detail"], race_events
    assert not list((cold_root / ".holbuild/checkpoints").rglob("deps_loaded.save"))
assert set(heap_store.glob("*/deps_loaded.save.modules")) == saved_preloads

def local_command(node, *args):
    descriptor.write_text(node["descriptor"])
    return [*base, "run-theory", "--holdir", holdir, "--event-fd", "1", "--descriptor", str(descriptor), *args]


def release_tools(proc, change_library=False):
    assert select.select([proc.stdout], [], [], 30)[0], "no tool cache request"
    request = json.loads(proc.stdout.readline())
    assert request["type"] == "tool_cache_need", request
    if change_library:
        staged_library.write_bytes(changed_library)
    proc.stdin.write(json.dumps({"type": "tool_cache_ready", "key": request["key"], "found": False}) + "\n")
    proc.stdin.flush()


cancel_gate = work / "cancel-preload"
os.mkfifo(cancel_gate)


def cancel_after_preload(tools, *, use_session=False, shared_heap=None):
    args = ["--edit-base-sha", digest(original_text), "--tool-cache-dir", str(tools), *cold_flags]
    if use_session:
        args.extend(["--session-checkpoints", str(session)])
    with subprocess.Popen(local_command(original, *args, "--control-fd", "0"),
                          cwd=cold_root, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True,
                          env={**os.environ, "HOLBUILD_TEST_DESCRIPTOR_CANCEL_FIFO": str(cancel_gate)}) as proc:
        try:
            release_tools(proc, change_library=shared_heap is None)
            assert select.select([proc.stdout], [], [], 30)[0], "no dependency heap loaded"
            loaded = json.loads(proc.stdout.readline())
            assert loaded["type"] == "deps_loaded", loaded
            if not use_session:
                heap, = (cold_root / ".holbuild/checkpoints").rglob("deps_loaded.save")
                assert heap.with_suffix(".save.ok").is_file()
                if shared_heap is not None:
                    assert heap.samefile(shared_heap)
            cancel_stdout, cancel_log = proc.communicate('{"type": "cancel"}\n', timeout=60)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.communicate()
            staged_library.write_bytes(library_bytes)
    cancel_events = [json.loads(line) for line in cancel_stdout.splitlines()]
    assert proc.returncode == 3 and cancel_events == [{"type": "abandoned", "why": "cancelled"}], (cancel_events, cancel_log)
    assert not list((cold_root / ".holbuild/checkpoints").rglob("deps_loaded.save"))


for use_session in (False, True):
    cancel_after_preload(work / f"cancel-tools-{use_session}", use_session=use_session)
    assert set(heap_store.glob("*/deps_loaded.save.modules")) == saved_preloads

if Path(holdir, "tools-poly/poly/theory_modules.ML").is_file():
    shared_tools = work / "cancel-restored-tools"
    restore_flags = [
        *cold_flags, "--edit-base-sha", digest(original_text), "--tool-cache-dir", str(shared_tools),
    ]
    seed = subprocess.run(local_command(original, *restore_flags, "--session-checkpoints", str(work / "restore-session")),
                          cwd=cold_root, capture_output=True, text=True, timeout=60)
    assert seed.returncode == 0, seed
    entry, = set(heap_store.glob("*/deps_loaded.save.modules")) - saved_preloads
    shared_heap = entry.with_suffix("")
    cancel_after_preload(shared_tools, shared_heap=shared_heap)
    assert entry.is_file() and shared_heap.is_file()
    retry = subprocess.run(local_command(original, *restore_flags), cwd=cold_root,
                           capture_output=True, text=True, timeout=60)
    assert retry.returncode == 0, retry
    retry_verdict, = [e for e in map(json.loads, retry.stdout.splitlines()) if e["type"] == "verdict"]
    assert retry_verdict["timings"]["rstdepskb"] > 0, retry_verdict

prefix_root = work / "rejected-prefix"
shutil.copytree(cold_root / "src", prefix_root / "src")
shutil.copytree(cold_root / "data", prefix_root / "data")
# Report the actual HOL parents even when the check-only proof later fails.
prefix_text = original_text[:original_text.index("Theorem first")] + r"""val _ = (!HolbuildRuntime.on_edit_script_failure) ();

Theorem rejected_prefix: T /\ (T /\ T)
Proof
  CONJ_TAC >> FIRST [CONJ_TAC, ACCEPT_TAC TRUTH] >> NO_TAC
QED
"""
source.write_text(prefix_text)
(prefix_root / source).write_text(prefix_text)
prefix_table = work / "check-only-deps"
prefix_plan = plan_document("--check-only", "--plan-deps-out", str(prefix_table))
prefix_node = next(node for node in prefix_plan["nodes"] if node["target"])
source.write_text(original_text)
prefix_run = local_command(prefix_node, "--cone-index-dir", str(cold_cones), "--plan-deps", str(prefix_table),
                           "--plan-deps-key", prefix_plan["plan_deps_key"], "--tool-cache-dir", str(work / "prefix-tools"))
prefix_library = prefix_root / "src/LocalLib.sml"
with subprocess.Popen([*prefix_run, "--control-fd", "0"], cwd=prefix_root, stdin=subprocess.PIPE,
                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                      env={**os.environ, "HOLBUILD_CHECKPOINT_TIMING": "1"}) as proc:
    try:
        assert select.select([proc.stdout], [], [], 30)[0], "no tool cache request"
        request = json.loads(proc.stdout.readline())
        assert request["type"] == "tool_cache_need", request
        prefix_library.write_bytes(changed_library)
        response = json.dumps({"type": "tool_cache_ready", "key": request["key"], "found": False})
        prefix_stdout, prefix_log = proc.communicate(response + "\n", timeout=60)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.communicate()
        prefix_library.write_bytes(library_bytes)
prefix_events = [json.loads(line) for line in prefix_stdout.splitlines()]
assert proc.returncode == 3 and "library input changed since planning" in prefix_events[-1]["detail"], (prefix_events, prefix_log)
build_log, = (prefix_root / ".holbuild/logs/current").rglob("TargetTheory/build.log")
assert "checkpoint kind=failed_prefix" in build_log.read_text()
assert not list((prefix_root / ".holbuild/checkpoints").rglob("*_failed_prefix.save*"))
retry = subprocess.run(prefix_run, cwd=prefix_root, capture_output=True, text=True, timeout=60)
assert retry.returncode == 1, retry
retry_verdict, = [e for e in map(json.loads, retry.stdout.splitlines()) if e["type"] == "verdict"]
assert retry_verdict["failure"] == "proof" and retry_verdict["resume_kind"] != "failed_prefix", retry_verdict

plain_table = work / "plain-deps"
plain_plan = plan_document("--skip-proof-steps", "--plan-deps-out", str(plain_table))
without_steps = next(node for node in plain_plan["nodes"] if node["target"])
plain = subprocess.run(command(without_steps, "--cone-index-dir", str(cold_cones), "--force=theory",
                               "--plan-deps-key", plain_plan["plan_deps_key"], "--plan-deps", str(plain_table)),
                       cwd=cold_root, capture_output=True, text=True, timeout=60)
plain_events = [json.loads(line) for line in plain.stdout.splitlines()]
assert plain.returncode == 0 and not plain.stderr, (plain_events, plain.stderr)
assert plain_events[-1]["cutoff"] == output["cutoff"], plain_events

if Path(holdir, "tools-poly/poly/theory_modules.ML").is_file():
    module_node = plan("--skip-checkpoints")
    run_full(module_node, "--skip-checkpoints", "--force=theory")
    for label, use_session in (("ordinary", False), ("session", True)):
        new_root = work / f"cold-modules-{label}"
        for leaf in (source, Path("data/value"), Path("src/LocalLib.sig"), Path("src/LocalLib.sml")):
            dest = new_root / leaf
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(leaf.read_bytes())
        descriptor.write_text(module_node["descriptor"])
        cache_options = ["--session-checkpoints", str(session)] if use_session else []
        result = subprocess.run([*base, "run-theory", "--holdir", holdir, "--event-fd", "1",
                                 "--descriptor", str(descriptor), *cold_flags, "--force=theory", *cache_options],
                                cwd=new_root, capture_output=True, text=True, timeout=60)
        events = [json.loads(line) for line in result.stdout.splitlines()]
        assert result.returncode == 0, (events, result.stderr)
        module_verdict = next(event for event in events if event["type"] == "verdict")
        assert module_verdict["timings"]["holmodhitn"] > 0, module_verdict

edited_text = original_text.replace("Theorem last: T\nProof\n  slow (simp[])",
                                    "Theorem last: T\nProof\n  slow (ACCEPT_TAC TRUTH)")
assert edited_text != original_text
source.write_text(edited_text)
edited = plan()
assert edited["input_key"] != original["input_key"] and edited["self_key"] != original["self_key"]
assert edited["deps_key"] == original["deps_key"] and edited["run_contract"] == original["run_contract"]
minimal = work / "minimal"
for leaf in (source, Path("data/value")):
    dest = minimal / leaf
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(leaf.read_bytes())
records = {record["key"]: record for record in original_plan["records"]}
target_record = records[original["key"]]
base_slice = {name: original_plan[name] for name in (
    "api_version", "minimum_version", "request", "toolchain", "pipeline_switch",
    "slice_compatible", "config_environment", "load_index_key", "plan_deps_key",
)}
base_slice.update(
    changes=[{"kind": "modified", "path": str(source)}],
    nodes=[original], records=[target_record],
    guards=[guard for guard in original_plan["guards"] if guard["path"] == str(source)],
    entry_sources=[],
    boundary=[{name: records[key][name] for name in ("key", "input_key")} for key in target_record["edges"]],
    libraries=[{name: records[key][name] for name in ("key", "self_input_key")} for key in original["libraries"]],
)
slice_path = work / "base-slice.json"
slice_path.write_text(json.dumps(base_slice))
analysis_before = set((cache / "analysis").iterdir())
delta_file = work / "plan-delta"
delta = json.loads(subprocess.check_output([*base, "plan", "--json", "--base-slice", str(slice_path),
                                            "--plan-deps-delta-out", str(delta_file), "TargetTheory"], cwd=minimal))
assert delta["nodes"] == [edited], delta
assert (delta["plan_deps_key"], delta["load_index_key"]) == (original_plan["plan_deps_key"], original_plan["load_index_key"])
assert delta_file.read_bytes().startswith(b"holbuild-plan-deps-delta-v1\n")
analysis_entry, = set((cache / "analysis").iterdir()) - analysis_before
os.utime(analysis_entry, ns=(0, 0))
code, warm, log = run_saved(edited, "--edit-base-sha", digest(original_text))
assert code == 0 and [event["type"] for event in warm] == ["deps_loaded", "verdict", "outputs"], (warm, log)
assert warm[1]["resume_kind"] == "context", warm
assert analysis_entry.stat().st_mtime_ns > 0
signature_source = Path("src/LocalLib.sig")
signature_text = signature_source.read_text()
library_source = Path("src/LocalLib.sml")
library_text = library_source.read_text()
signature_edit = "(* Updated signature. *)\n" + signature_text
(cold_root / signature_source).write_text(signature_edit)
signature_source.write_text(signature_edit)
try:
    # The signature's new key must survive the next slice, which changes
    # its users but does not change the signature.
    base_slice.update(records=original_plan["records"], nodes=original_plan["nodes"], boundary=[], libraries=[],
                      changes=[{"kind": "modified", "path": str(signature_source)}])
    slice_path.write_text(json.dumps(base_slice))
    signature_delta = work / "signature-delta"
    slice_command = [*base, "plan", "--json", "--base-slice", str(slice_path)]
    first_edit = json.loads(subprocess.check_output([
        *slice_command, "--plan-deps-delta-out", str(signature_delta), "TargetTheory"
    ], cwd=cold_root))
    library_edit = "(* Updated library. *)\n" + library_text
    (cold_root / library_source).write_text(library_edit)
    (cold_root / source).write_text(edited_text)
    library_source.write_text(library_edit)
    changed = plan()
    base_slice.update(records=first_edit["records"], nodes=first_edit["nodes"],
                      changes=[{"kind": "modified", "path": str(source)},
                               {"kind": "modified", "path": str(library_source)}])
    slice_path.write_text(json.dumps(base_slice))
    cumulative = work / "cumulative-delta"
    rolled = json.loads(subprocess.check_output([
        *slice_command, "--base-plan-deps-delta", str(signature_delta), "--plan-deps-delta-out", str(cumulative),
        "TargetTheory"
    ], cwd=cold_root))
    assert [node for node in rolled["nodes"] if node["target"]] == [changed], rolled
    expected = run_full(changed, "--force=theory", "--write-cone-index", str(cone_root))
    result = subprocess.run(command(changed, *cold_flags, "--plan-deps-delta", str(cumulative),
                                    "--write-cone-index", "--force=theory"),
                            cwd=cold_root, capture_output=True, text=True, timeout=60)
    cold_edit = [json.loads(line) for line in result.stdout.splitlines()]
    assert result.returncode == 0, (cold_edit, result.stderr)
    assert emitted_cone(cold_edit)["deps_output_key"] == emitted_cone(expected)["deps_output_key"]
    assert cold_edit[-1]["cutoff"] == expected[-1]["cutoff"]
finally:
    signature_source.write_text(signature_text)
    library_source.write_text(library_text)
assert not list(minimal.rglob("ParentTheory.dat"))
manifest = cache / "actions" / edited["input_key"] / "manifest"
warm_manifest = manifest.read_bytes()
manifest.unlink()
full = run_full(edited, "--force=theory", "--write-cone-index", str(cone_root))
assert emitted_cone(full) == receipt and (cone / "keys").stat().st_mtime_ns == cone_stamp
assert loaded_heap(full) == loaded_heap(warm) == loaded_heap(initial), (full, warm)
assert full[-1]["cutoff"]["dat_digest"] == output["cutoff"]["dat_digest"], full
assert full[-1]["cutoff"] == warm[-1]["cutoff"]
assert manifest.read_bytes() == warm_manifest
def target_artifacts(root):
    obj = root / ".holbuild/obj"
    paths = [*obj.rglob("TargetTheory.*"), *obj.rglob("TargetScript.uo")]
    return {path.relative_to(root): path.read_bytes().replace(bytes(root), b"<root>") for path in paths}


warm_artifacts = target_artifacts(minimal)
assert {path.name for path in warm_artifacts} >= {
    "TargetTheory.sig", "TargetTheory.sml", "TargetTheory.dat", "TargetTheory.ui", "TargetTheory.uo", "TargetScript.uo"
}, warm_artifacts.keys()
assert target_artifacts(Path.cwd()) == warm_artifacts
target_loads = [text for path, text in warm_artifacts.items() if path.name == "TargetTheory.uo"]
assert all(any(line.endswith(b"/src/generated/OffGraph") for line in text.splitlines()) for text in target_loads)
assert len(list((cone_root / "loads").glob("*/modules/OffGraph"))) == 1

goal_differences = plan("--goal-differences")
assert goal_differences["run_contract"] != edited["run_contract"]
assert run_full(goal_differences, "--goal-differences")[-1]["type"] == "outputs"
code, events, log = run_saved(goal_differences)
assert code == 0 and events[-1]["type"] == "outputs", (events, log)


def fallback(node, reason, *args, **options):
    code, events, log = run_saved(node, *args, **options)
    assert code == 3 and events[-1]["type"] == "incremental_fallback", (events, log)
    assert events[-1]["reason"] == reason and not any(e["type"] == "verdict" for e in events), (events, log)


assert len(list((cone / "timeouts").iterdir())) == 1
strict = plan("--tactic-timeout", "1")
assert strict["deps_key"] == edited["deps_key"]
fallback(strict, "invalid_cone")
rejected = run_full(strict, "--tactic-timeout", "1", expected=3)
assert rejected[-1]["type"] == "failed"
assert "missing cached dependency ParentTheory" in rejected[-1]["detail"], rejected

strict_table = work / "strict-deps"
strict_plan = plan_document("--tactic-timeout", "1", "--plan-deps-out", str(strict_table))
strict_node = next(node for node in strict_plan["nodes"] if node["target"])
strict_flags = ["--cone-index-dir", str(cold_cones), "--plan-deps-key", strict_plan["plan_deps_key"],
                "--plan-deps", str(strict_table), "--write-cone-index", "--force=theory"]
timeouts = Path(cold_receipt["path"]) / "timeouts"
certificates = {path.name for path in timeouts.iterdir()}
(cold_root / source).write_text(edited_text)
(cold_root / signature_source).write_text(signature_text)
(cold_root / library_source).write_text(library_text)
for flags, status in (([], 3), (["--allow-cache-timeout-discrepancy"], 0)):
    result = subprocess.run(command(strict_node, *strict_flags, *flags), cwd=cold_root,
                            capture_output=True, text=True, timeout=60)
    events = [json.loads(line) for line in result.stdout.splitlines()]
    assert result.returncode == status, (events, result.stderr)
    if status == 0:
        assert emitted_cone(events)["deps_output_key"] == cold_receipt["deps_output_key"]
        assert {path.name for path in timeouts.iterdir()} == certificates
    else:
        assert events[-1]["kind"] == "infra" and events[-1]["missing"], events

relaxed = plan("--tactic-timeout", "3")
assert relaxed["deps_key"] == edited["deps_key"]
fallback(relaxed, "invalid_cone")
assert emitted_cone(run_full(relaxed, "--tactic-timeout", "3", "--write-cone-index", str(cone_root))) == receipt
code, events, log = run_saved(relaxed)
assert code == 0 and events[-1]["type"] == "outputs", (events, log)

(minimal / "data/value").write_text("changed\n")
fallback(edited, "invalid_descriptor")
(minimal / "data/value").write_bytes(Path("data/value").read_bytes())
(minimal / source).write_text(edited_text.replace("Ancestors Parent", "Ancestors Parent bool"))
fallback(edited, "invalid_descriptor")
(minimal / source).write_text(edited_text + 'val _ = delayed_load ("noSuch" ^ "Lib") handle Fail _ => ();\n')
source.write_text((minimal / source).read_text())
missing = plan()
fallback(missing, "missing_load", "--edit-base-sha", digest(edited_text))
source.write_text(edited_text)
(minimal / source).write_text(edited_text)

wrong_cone = cone_root / "wrong-cone"
shutil.copytree(cone, wrong_cone)
(wrong_cone / "parents/Parent").write_text("0" * 40)
fallback(edited, "invalid_cone", "--edit-base-sha", digest(edited_text), cone_path=wrong_cone)
detached_cone = work / "detached-cone"
shutil.copytree(cone, detached_cone)
fallback(edited, "invalid_cone", cone_path=detached_cone)

empty_cache = work / "empty"
empty_cache.mkdir()
(empty_cache / "hol-toolchains").symlink_to(cache / "hol-toolchains", target_is_directory=True)
fallback(edited, "missing_saved_state", "--session-checkpoints", str(work / "empty-session"),
         cache_dir=empty_cache)

index, = session.glob("checkpoint-store/checked-index.lease/*/current")
rows = index.read_text().splitlines()
family, = [row.removeprefix("family=") for row in rows if row.startswith("family=")]
latest = max((row.split() for row in rows if row.startswith("context ")), key=lambda row: int(row[3]))
saved = session / "checkpoint-store" / family / latest[5]
held = saved.with_suffix(".held")
saved.rename(held)
try:
    saved.write_bytes(b"invalid saved state")
    fallback(edited, "missing_saved_state", "--edit-base-sha", digest(edited_text))
finally:
    held.replace(saved)

source.write_text(edited_text + 'val _ = delayed_load ("noSuch" ^ "Lib") handle Fail _ => ();\n')
assert run_full(missing, "--force=theory")[-1]["type"] == "outputs"
source.write_text(edited_text)

project = Path("holproject.toml")
config = project.read_text()
project.write_text(config.replace("[build]\n", "[build]\ninstall_dependencies_first = true\n"))
install = plan()
assert run_full(install, "--force=theory", "--write-cone-index", str(cone_root))[-1]["type"] == "outputs"
fallback(install, "dependencies_changed")
project.write_text(config)

# Replay from a saved dependency heap so both sides of the edit execute.
for flags in [[], ["--probes-may-follow"]]:
    label = "marked" if flags else "unmarked"
    timed_text = f"(* {label} timing *)\n" + edited_text
    source.write_text(timed_text)
    run_full(plan(*flags), *flags)
    first_changed = timed_text.index("slow (ACCEPT_TAC")
    for text, expected in [(timed_text, 0), (timed_text.replace("ACCEPT_TAC TRUTH", "NO_TAC"), 1)]:
        source.write_text(text)
        (minimal / source).write_text(text)
        node = plan(*flags)
        offset = [] if expected == 0 else ["--first-changed-byte", str(first_changed)]
        code, events, log = run_saved(node, "--edit-base-sha", "0" * 64, *offset)
        assert code == expected, (events, log)
        verdict, = [event for event in events if event["type"] == "verdict"]
        assert verdict["resume_kind"] == "deps" and verdict["ok"] == (expected == 0), verdict
        build_log, = (minimal / ".holbuild/logs/current").rglob("build.log")
        executions = [line.split("\t") for line in build_log.read_text().splitlines()
                      if line.startswith("holbuild proof-execution\t")]
        accepted = [row for row in executions if row[-1] in ("finished", "reported-failure")]
        assert {int(row[2]) > first_changed for row in accepted} == {False, True}, accepted
        bound = first_changed if offset else 0
        expected_us = sum(int(end) - int(start) - int(excluded)
                          for _, _, last, start, end, excluded, _ in accepted if int(last) > bound)
        assert expected_us > 0 and verdict["required_steps_ms"] == expected_us // 1000, verdict
        assert (expected_us < verdict["proof_exec_us"]) == bool(offset), verdict
    source.write_text(edited_text)
    (minimal / source).write_text(edited_text)

# Ordinary machine runs use the local checkpoint tree without session storage.
checkpoint_text = edited_text.replace("fromMilliseconds 50", "fromMilliseconds 2200")
source.write_text(checkpoint_text)
machine = [*base, "run-theory", "--holdir", holdir, "--event-fd", "1", "--force=theory",
           "--tactic-timeout", "none", "--checkpoint-target", "--target", "TargetTheory"]
machine_key = plan("--tactic-timeout", "none")["input_key"]


def machine_verdict(*flags: str, expected: int = 0):
    result = subprocess.run([*machine, "--input-key", machine_key, *flags],
                            capture_output=True, text=True, timeout=60)
    events = [json.loads(line) for line in result.stdout.splitlines()]
    assert result.returncode == expected, (events, result.stderr)
    verdict, = [e for e in events if e["type"] == "verdict"]
    return verdict


assert machine_verdict()["ok"]
replayed = machine_verdict()
offset = checkpoint_text.index("Theorem first")
assert replayed["resume_kind"] == "context" and replayed["timings"]["resboundary"] > offset, replayed
bounded = machine_verdict("--first-changed-byte", str(offset))
assert bounded["timings"].get("resboundary", 0) <= offset, bounded
attempt, = Path(".holbuild/logs/current").rglob("TargetTheory/build.log")
rows = [line.split("\t") for line in attempt.read_text().splitlines() if line.startswith("holbuild proof-execution\t")]
after = [int(end) - int(start) - int(excluded)
         for _, _, last, start, end, excluded, state in rows if int(last) > offset and state == "finished"]
assert len(after) == 2 and bounded["required_steps_ms"] == sum(after) // 1000, (rows, bounded)

# The second goal's successful choice ends before the first goal's choice.
branch_text = edited_text[:edited_text.index("Theorem first")] + r"""Theorem branch_order: T /\ (T /\ T)
Proof
  CONJ_TAC >> FIRST [CONJ_TAC, ACCEPT_TAC TRUTH] >> NO_TAC
QED
"""
source.write_text(branch_text)
machine_key = plan("--tactic-timeout", "none")["input_key"]
assert machine_verdict(expected=1)["failure"] == "proof"
prefix_meta, = Path(".holbuild/checkpoints").rglob("branch_order_failed_prefix.save.meta")
prefix_bounds = dict(line.split("=", 1) for line in prefix_meta.read_text().splitlines())
offset = branch_text.index("ACCEPT_TAC TRUTH")
relative_offset = offset - branch_text.index("CONJ_TAC >> FIRST")
assert int(prefix_bounds["prefix_end"]) <= relative_offset < int(prefix_bounds["max_prefix_end"]), prefix_bounds
assert machine_verdict(expected=1)["resume_kind"] == "failed_prefix"
bounded = machine_verdict("--first-changed-byte", str(offset), expected=1)
assert bounded["resume_kind"] != "failed_prefix", bounded
rows = [line.split("\t") for line in attempt.read_text().splitlines() if line.startswith("holbuild proof-execution\t")]
after = [int(end) - int(start) - int(excluded)
         for _, _, last, start, end, excluded, state in rows
         if int(last) > offset and state in ("finished", "reported-failure")]
assert any(int(last) == offset + len("ACCEPT_TAC TRUTH") and state == "finished"
           for _, _, last, _, _, _, state in rows), rows
assert bounded["required_steps_ms"] == sum(after) // 1000, (bounded, rows)
source.write_text(edited_text)

# A marked failure replies with a handle while the saved generation is pending.
marked_failure = edited_text.replace("ACCEPT_TAC TRUTH", "FAIL_TAC \"proof failure\"")
source.write_text(marked_failure)
(minimal / source).write_text(marked_failure)
marked_node = plan("--probes-may-follow")
pause = work / "marked-save-pause"
pause.mkdir()
events_path = work / "marked-events"
with events_path.open("w") as sink, subprocess.Popen(
    command(marked_node, "--cone-index", str(cone), "--edit-base-sha", "0" * 64),
    cwd=minimal, stdout=sink, stderr=subprocess.PIPE, text=True,
    env={**os.environ, "HOLBUILD_TEST_FAILED_PREFIX_SAVE_PAUSE": str(pause)},
) as proc:
    try:
        deadline = time.monotonic() + 30
        while not (pause / "reached").is_file() and proc.poll() is None and time.monotonic() < deadline:
            time.sleep(0.01)
        assert (pause / "reached").is_file() and proc.poll() is None, events_path.read_text()
        early = [json.loads(line) for line in events_path.read_text().splitlines()]
        verdict, = [event for event in early if event["type"] == "verdict"]
        assert not verdict["ok"] and verdict["failure"] == "proof", early
        assert any("\tstate=saved" in point for point in verdict["probe_points"]), early
    finally:
        (pause / "release").touch()
        try:
            _, log = proc.communicate(timeout=20)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.communicate()
            raise
events = [json.loads(line) for line in events_path.read_text().splitlines()]
assert proc.returncode == 1 and [e["type"] for e in events] == ["deps_loaded", "verdict", "failed"], (events, log)

point = next(point for point in verdict["probe_points"] if "\tstate=saved" in point)
probe_path = work / "probe.sml"
probe_flags = ["--cone-index-dir", str(cone_root), "--deps-output-key", receipt["deps_output_key"],
               "--probe-point", point, "--probe-script", str(probe_path)]
for script, expected in (("val _ = ();\n", 0), ('val _ = raise Fail "probe failure";\n', 1)):
    probe_path.write_text(script)
    result = subprocess.run(command(marked_node, *probe_flags), cwd=minimal, capture_output=True, text=True, timeout=60,
                            env={**os.environ, "HOLBUILD_TEST_FAILED_PREFIX_SAVE_PAUSE": str(pause)})
    probe = [json.loads(line) for line in result.stdout.splitlines()]
    assert result.returncode == expected, (probe, result.stderr)
    assert all(event["type"] != "incremental_fallback" for event in probe), probe
    if expected:
        assert probe[-1]["kind"] == "proof", probe

failed_text = edited_text.replace("ACCEPT_TAC TRUTH", "NO_TAC")
source.write_text(failed_text)
(minimal / source).write_text(failed_text)
failed_node = plan()
code, events, log = run_saved(failed_node, "--edit-base-sha", digest(edited_text))
assert code == 1 and events[-1]["kind"] == "proof", (events, log)

# The ordinary machine run has neither a session nor a parent observer.
log_path, = Path(".holbuild/logs/current").rglob("TargetTheory/build.log")
log_path.unlink()
log_path.mkdir()
try:
    result = subprocess.run([*base, "run-theory", "--holdir", holdir, "--event-fd", "1",
                             "--target", "TargetTheory", "--input-key", failed_node["input_key"]],
                            text=True, capture_output=True, timeout=60)
finally:
    shutil.rmtree(log_path)
events = [json.loads(line) for line in result.stdout.splitlines()]
verdict, = [event for event in events if event["type"] == "verdict"]
assert result.returncode == 1 and verdict["failure"] == "proof", (events, result.stderr)
attempt_log, = (Path(".holbuild/stage") / failed_node["input_key"]).rglob("holbuild-build.log")
accepted = [line.split("\t") for line in attempt_log.read_text().splitlines()
            if line.startswith("holbuild proof-execution\t") and
            line.split("\t")[-1] in ("finished", "reported-failure")]
duration = sum(int(end) - int(start) - int(excluded) for _, _, _, start, end, excluded, _ in accepted)
assert duration > 0 and verdict["required_steps_ms"] == duration // 1000, (verdict, accepted)

source.write_text(edited_text + "\nval _ = OS.Process.exit OS.Process.success;\n")
events = run_full(plan(), expected=1)
verdict, = [event for event in events if event["type"] == "verdict"]
assert verdict["failure"] == "proof" and "before reaching the end of the script" in verdict["detail"], events
assert verdict["required_steps_ms"] > 0, events

passing_text = edited_text.replace("ACCEPT_TAC TRUTH", "TRY NO_TAC >> simp[]")
source.write_text(passing_text)
(minimal / source).write_text(passing_text)
passing = plan()
code, events, log = run_saved(passing, "--edit-base-sha", digest(failed_text))
assert code == 0 and events[-1]["type"] == "outputs", (events, log)
assert passing["self_key"] != failed_node["self_key"]

source.write_text(failed_text)
events = run_full(failed_node, expected=1)
assert events[-1]["kind"] == "proof", events


trailing_text = edited_text + 'val _ = Theory.export_theory ();\nval _ = raise Fail "trailing failure";\n'
source.write_text(trailing_text)
(minimal / source).write_text(trailing_text)
trailing = plan()
code, events, log = run_saved(trailing, "--edit-base-sha", digest(edited_text))
assert code == 1 and [e["type"] for e in events] == ["deps_loaded", "verdict", "failed"], (events, log)
assert not events[-2]["ok"] and events[-1]["kind"] == "proof" and "trailing failure" in events[-2]["detail"], events

extra_text = edited_text + r"""
fun holbuild_extra_outputs (_ : string list) = ();
val _ = holbuild_extra_outputs ["result.txt"];
val _ = let val out = TextIO.openOut "result.txt"
        in TextIO.output (out, "saved\n"); TextIO.closeOut out end;
"""
source.write_text(extra_text)
(minimal / source).write_text(extra_text)
extra = plan()
code, events, log = run_saved(extra)
assert code == 0 and events[-1]["type"] == "outputs", (events, log)
warm_extra_path = minimal / "src/result.txt"
before = warm_extra_path.stat()
code, events, log = run_saved(extra)
assert code == 0 and events[-1]["type"] == "outputs", (events, log)
after = warm_extra_path.stat()
assert (after.st_ino, after.st_mtime_ns, after.st_ctime_ns) == (before.st_ino, before.st_mtime_ns, before.st_ctime_ns)
extra_manifest = cache / "actions" / extra["input_key"] / "manifest"
extra_bytes = extra_manifest.read_bytes()
extra_manifest.unlink()
full_extra = run_full(extra, "--force=theory")[-1]
assert (minimal / "src/result.txt").read_bytes() == Path("src/result.txt").read_bytes() == b"saved\n"
assert extra_manifest.read_bytes() == extra_bytes
source.write_text(extra_text.replace('"saved\\n"', '"changed\\n"'))
code, events, log = run_saved(plan(), cwd=Path.cwd())
assert code == 0 and events[-1]["type"] == "outputs", (events, log)
assert events[-1]["cutoff"]["dat_digest"] == full_extra["cutoff"]["dat_digest"]
assert Path("src/result.txt").read_bytes() == b"changed\n"
assert not metadata.exists()
source.write_text(extra_text)
subprocess.run([*base, "build", "TargetTheory"], check=True, capture_output=True, timeout=60)
assert Path("src/result.txt").read_bytes() == b"saved\n"

writer_source = Path("src/WriterScript.sml")
writer_text = writer_source.read_text()
subprocess.run([*base, "build", "WriterTheory"], check=True, capture_output=True, timeout=60)
writer_metadata, = Path(".holbuild/dep").rglob("WriterScript.sml.key")
takeover = Path("src/takeover.txt")
assert takeover.read_bytes() == b"writer\n" and writer_metadata.is_file()
release = work / "release-takeover-export"
automatic_export = edited_text.replace(
    "Theory Target\nAncestors Parent\nLibs LocalLib",
    'open HolKernel Parse boolLib bossLib ParentTheory;\nval _ = new_theory "Target";',
)
source.write_text(automatic_export)
takeover_cone = Path(emitted_cone(run_full(plan(), "--write-cone-index", str(cone_root)))["path"])
takeover_text = automatic_export + extra_text[len(edited_text):].replace("result.txt", "takeover.txt")
source.write_text(takeover_text)
code, events, log = run_saved(plan(), cone_path=takeover_cone, cwd=Path.cwd())
assert code == 3 and events[-1]["type"] == "incremental_fallback", (events, log)
assert events[-1]["reason"] == "dependencies_changed" and "already owned" in events[-1]["detail"], events
assert not any(event["type"] == "verdict" for event in events), events
writer_source.write_text("Theory Writer\nAncestors bool\n")
takeover_node = plan()
receipt_path = work / "takeover-events"


def pause_export(node, compete, *flags, cwd=None):
    release.unlink(missing_ok=True)
    ready = release.with_suffix(".ready")
    ready.unlink(missing_ok=True)
    with receipt_path.open("w") as sink, subprocess.Popen(
        command(node, *(flags or ("--cone-index", str(takeover_cone)))), cwd=cwd,
        stdout=sink, stderr=subprocess.PIPE, text=True,
        env={**os.environ, "HOLBUILD_TEST_TAKEOVER_EXPORT_RELEASE": str(release)},
    ) as proc:
        try:
            deadline = time.monotonic() + 30
            while not ready.is_file() and proc.poll() is None and time.monotonic() < deadline:
                time.sleep(0.01)
            assert ready.is_file() and proc.poll() is None, receipt_path.read_text()
            verdict = [e for e in map(json.loads, receipt_path.read_text().splitlines()) if e["type"] == "verdict"]
            assert len(verdict) == 1 and verdict[0]["ok"], receipt_path.read_text()
            compete()
        finally:
            release.touch()
            try:
                _, log = proc.communicate(timeout=20)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.communicate()
                raise
    return proc.returncode, [json.loads(line) for line in receipt_path.read_text().splitlines()], log


def reinstall_dependency_files():
    parent_dat = cold_root / ".holbuild/obj/src/ParentTheory.dat"
    (work / "parent-link").hardlink_to(parent_dat)
    manifest = cold_root / ".holbuild/obj/src/LocalLib.uo"
    replacement = manifest.with_suffix(".new")
    shutil.copyfile(manifest, replacement)
    replacement.replace(manifest)


race_deps = work / "race-deps"
race_loads = work / "race-loads"
source.write_text(automatic_export)
race_plan = plan_document("--plan-deps-out", str(race_deps), "--load-index-out", str(race_loads))
source.write_text(takeover_text)
race_target = next(node for node in race_plan["nodes"] if node["target"])
(cold_root / source).write_text(automatic_export)
code, events, log = pause_export(
    race_target, reinstall_dependency_files, "--cone-index-dir", str(cold_cones),
    "--plan-deps-key", race_plan["plan_deps_key"], "--plan-deps", str(race_deps),
    "--load-index", str(race_loads), "--force=theory", cwd=cold_root,
)
assert code == 0 and events[-1]["type"] == "outputs", (events, log)


def ordinary_build():
    competing = subprocess.run([*base, "build", "WriterTheory"], capture_output=True, text=True, timeout=30)
    assert competing.returncode != 0 and "already being modified" in competing.stderr, competing


code, events, log = pause_export(takeover_node, ordinary_build)
assert code == 0 and takeover.read_bytes() == b"saved\n", (events, log)
assert not writer_metadata.exists()
writer_source.write_text(writer_text)
source.write_text(edited_text)
subprocess.run([*base, "build", "WriterTheory"], check=True, capture_output=True, timeout=60)
assert takeover.read_bytes() == b"writer\n"


def writer_takeover(flags):
    source.write_text(edited_text)
    writer_source.write_text(writer_text)
    document = load_plan(subprocess.check_output([*base, "plan", "--json", "WriterTheory"]))
    writer = next(node for node in document["nodes"] if node["id"] == "WriterTheory")
    assert run_full(writer, *flags)[-1]["type"] == "outputs"
    assert takeover.read_bytes() == b"writer\n" and writer_metadata.is_file()


for flags in ((), ("--force=theory",)):
    writer_source.write_text("Theory Writer\nAncestors bool\n")
    source.write_text(takeover_text)
    code, events, log = pause_export(plan(), lambda: writer_takeover(flags))
    assert code != 0 and [e["type"] for e in events] == ["deps_loaded", "verdict", "failed"], (events, log)
    assert events[1]["ok"] and events[-1]["kind"] == "publish", (events, log)
    assert "ownership changed" in events[-1]["detail"], (events, log)
    assert takeover.read_bytes() == b"writer\n" and writer_metadata.is_file()

export_load_text = automatic_export + r"""
val _ = Theory.register_hook ("load during export", fn TheoryDelta.ExportTheory "Target" =>
  (delayed_load ("unavailable" ^ "ExportLib") handle Fail _ => ())
  | _ => ());
"""
source.write_text(export_load_text)
(minimal / source).write_text(export_load_text)
export_load = plan()
code, events, log = run_saved(export_load, cone_path=takeover_cone)
assert code == 3 and [e["type"] for e in events] == ["deps_loaded", "verdict", "failed"], (events, log)
assert events[1]["ok"] and events[-1]["kind"] == "publish" and "missing during theory export" in events[-1]["detail"], events
assert not (cache / "actions" / export_load["input_key"] / "manifest").exists()

# A parseable export with a wrong parent must fail publication even though HOL
# ran every declaration and reported the correct parents for the live theory.
corruptible = edited_text + r"""
val _ = Theory.export_theory ();
fun read name =
  let val input = TextIO.openIn name in TextIO.inputAll input before TextIO.closeIn input end;
fun substitute old replacement text =
  let val (prefix, rest) = Substring.position old (Substring.full text)
  in if Substring.isEmpty rest then raise Fail "target not found"
     else Substring.string prefix ^ replacement ^ Substring.string (Substring.triml (size old) rest)
  end;
val _ =
  if "intact" = "corrupt" then
    let
      val datPath = ".hol/objs/TargetTheory.dat"
      val smlPath = ".hol/objs/TargetTheory.sml"
      val dat = read datPath
      val corrupt = substitute (Theory.hash "Parent") (String.implode (List.tabulate (40, fn _ => #"0"))) dat
      val sml = substitute (HolbuildRuntime.sha1_string dat) (HolbuildRuntime.sha1_string corrupt) (read smlPath)
    in
      HolbuildRuntime.write_hol_file datPath corrupt;
      HolbuildRuntime.write_hol_file smlPath sml
    end
  else ();
"""
source.write_text(corruptible)
run_full(plan())
corrupt_text = corruptible.replace('"intact"', '"corrupt"')
source.write_text(corrupt_text)
(minimal / source).write_text(corrupt_text)
corrupt_node = plan()
code, events, log = run_saved(corrupt_node, "--edit-base-sha", digest(corruptible))
assert code == 3 and [event["type"] for event in events] == ["deps_loaded", "verdict", "failed"], (events, log)
assert events[-2]["ok"] and events[-1]["kind"] == "publish" and "verified cone" in events[-1]["detail"], events


source.write_text(original_text.replace("slow (simp[])", "slow NO_TAC", 1))
marked_without_checkpoints = ("--skip-checkpoints", "--probes-may-follow")
events = run_full(plan(*marked_without_checkpoints), *marked_without_checkpoints, expected=1)
verdict, = [event for event in events if event["type"] == "verdict"]
assert verdict["failure"] == "proof" and verdict["probe_points"], events

for failing_tactic in (
    'Theory.new_type ("unsaved", 0); FAIL_TAC "failure after theory mutation" goal',
    'TextIO.closeIn (TextIO.openIn "absent.txt"); ALL_TAC goal',
    'ignore (OS.FileSys.fileSize "absent.txt"); ALL_TAC goal',
):
    source.write_text(edited_text.replace("slow (ACCEPT_TAC TRUTH)", f"slow (fn goal => ({failing_tactic}))"))
    events = run_full(plan("--probes-may-follow"), "--probes-may-follow", expected=1)
    verdict, = [event for event in events if event["type"] == "verdict"]
    failed, = [point for point in verdict["probe_points"] if "\tkind=failed\t" in point]
    assert verdict["failure"] == "proof" and "\tstate=none\t" in failed, events

PY

write_simple_project "$tmp/git-dep" dep
write_action_theorem "$tmp/git-dep" GitDep bool git_true 'simp[]'
git_rev=$(init_git_repo "$tmp/git-dep")
write_simple_project "$tmp/git-project" consumer
cat >> "$tmp/git-project/holproject.toml" <<TOML

[dependencies.dep]
git = "file://$tmp/git-dep"
rev = "$git_rev"
TOML
write_action_theorem "$tmp/git-project" Outside bool outside_true 'simp[]'
cat >> "$tmp/git-project/src/OutsideScript.sml" <<'SML'

fun holbuild_extra_outputs (_ : string list) = ();
val _ = holbuild_extra_outputs ["outside.txt"];
SML
mkdir "$tmp/git-artifacts"
cd "$tmp/git-artifacts"
"$HOLBUILD_BIN" --cache-dir "$tmp/cache" --source-dir ../git-project plan --json \
    --plan-deps-out "$tmp/git-deps" --load-index-out "$tmp/git-loads" OutsideTheory GitDepTheory > "$tmp/git-plan"
python3 - "$HOLBUILD_BIN" "$tmp" "$holdir" <<'PY'
import json
import shutil
import subprocess
import sys
from pathlib import Path

from machine_plan import load_plan

binary, directory, holdir = sys.argv[1:]
work = Path(directory)
graph = load_plan((work / "git-plan").read_text())
outside = next(node for node in graph["nodes"] if node["id"] == "OutsideTheory")
assert outside["descriptor"] is None, outside
node = next(node for node in graph["nodes"] if node["id"] == "GitDepTheory")
descriptor = work / "git-descriptor"
descriptor.write_text(node["descriptor"])
key = graph["plan_deps_key"]
base = [binary, "--cache-dir", str(work / "cache"), "run-theory", "--holdir", holdir,
        "--event-fd", "1", "--descriptor", str(descriptor), "--load-index", str(work / "git-loads")]
root = work / "git-run"
root.mkdir()
cones = root / "cones"

def run(directory, *flags, expected=0):
    result = subprocess.run([*base, "--cone-index-dir", str(directory), *flags],
                            cwd=root, capture_output=True, text=True, timeout=60)
    events = [json.loads(line) for line in result.stdout.splitlines()]
    assert result.returncode == expected, (events, result.stderr)
    return events

events = run(cones, "--plan-deps-key", key, "--plan-deps", str(work / "git-deps"),
             "--force=theory", "--write-cone-index")
assert (root / ".holbuild/src/dep/src/GitDepScript.sml").is_file()
cone, = [event for event in events if event["type"] == "cone_index"]
warm = ["--deps-output-key", cone["deps_output_key"]]
seeded = root / "seeded-cones"
shutil.copytree(cone["path"], seeded / Path(cone["path"]).name)
assert run(seeded, *warm, expected=3)[-1]["reason"] == "invalid_cone"
assert run(seeded, *warm, "--plan-deps", str(work / "git-deps"), expected=3)[-1]["reason"] == "missing_saved_state"
for directory in (cones, seeded):
    (directory / "plan-deps" / key).unlink()
    assert run(directory, *warm, expected=3)[-1]["reason"] == "missing_saved_state"
PY
