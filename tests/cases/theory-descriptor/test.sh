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
write_simple_project "$tmp/git-input" git-input
write_simple_project "$tmp/git-project" git-project
printf '%s\n' fixture > "$tmp/git-input/src/value.txt"
cat > "$tmp/git-project/src/GitScript.sml" <<'SML'
Theory Git
Ancestors bool

fun holbuild_extra_deps (_ : string list) = ();
val _ = holbuild_extra_deps ["../.holbuild/src/git-input/src/value.txt"];
val _ = TextIO.closeIn (TextIO.openIn "../.holbuild/src/git-input/src/value.txt");

Theorem point: T /\ T
Proof
  conj_tac
  >- simp[]
  >- cheat
QED
SML
git_rev=$(init_git_repo "$tmp/git-input")
cat >> "$tmp/git-project/holproject.toml" <<TOML

[dependencies.git-input]
git = "$tmp/git-input"
rev = "$git_rev"
TOML
link_hol_toolchain_cache "$tmp/cache"
cd "$tmp/project"

write_action_theorem "$PWD" Parent "bool" parent_true "simp[]"
mkdir data
printf '%s\n' fixture > data/value
cat > src/LocalLib.sml <<'SML'
structure LocalLib = struct val used = true end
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


def run_saved(node, *args, cone_path=None, cone_receipt=None, cache_dir=cache, cwd=None):
    if cone_receipt is None:
        cone_flags = ["--cone-index", str(cone_path or cone)]
    else:
        cone_flags = ["--cone-index-dir", str(Path(cone_receipt["path"]).parent),
                      "--deps-output-key", cone_receipt["deps_output_key"]]
    result = subprocess.run(command(node, *cone_flags, *args, cache_dir=cache_dir),
                            text=True, capture_output=True, timeout=60, cwd=cwd or minimal)
    return result.returncode, [json.loads(line) for line in result.stdout.splitlines()], result.stderr


def digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


def plan_document(*flags):
    return load_plan(subprocess.check_output([*base, "plan", "--json", *flags, "TargetTheory"]))


def plan(*flags, target="TargetTheory"):
    return next(node for node in plan_document(*flags)["nodes"] if node["id"] == target)


def run_full(node, *args, expected=0, cwd=None):
    result = subprocess.run(command(node, *args), capture_output=True, text=True, timeout=60, cwd=cwd)
    events = [json.loads(line) for line in result.stdout.splitlines()]
    assert result.returncode == expected, (events, result.stderr)
    return events


def emitted_cone(events):
    return next(event for event in events if event["type"] == "cone_index")


def loaded_heap(events):
    return next(event["heap_key"] for event in events if event["type"] == "deps_loaded")


original_text = source.read_text()
handoff = work / "target.handoff"
load_index = work / "load-index"
original_plan = plan_document("--plan-out", str(handoff), "--load-index-out", str(load_index))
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
    "slice_compatible", "config_environment",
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
delta = json.loads(subprocess.check_output([*base, "plan", "--json", "--base-slice", str(slice_path), "TargetTheory"],
                                           cwd=minimal))
assert delta["nodes"] == [edited], delta
analysis_entry, = set((cache / "analysis").iterdir()) - analysis_before
os.utime(analysis_entry, ns=(0, 0))
load_dir = cone_root / "loads"
load_dir.rename(work / "original-loads")
code, events, log = run_saved(edited, "--load-index", str(handoff), cone_receipt=receipt)
assert code == 3 and events[0]["reason"] == "invalid_cone" and not load_dir.exists(), (events, log)
code, warm, log = run_saved(edited, "--edit-base-sha", digest(original_text), "--load-index", str(load_index),
                            "--plan-deps", str(work / "missing-table"), cone_receipt=receipt)
assert code == 0 and [event["type"] for event in warm] == ["deps_loaded", "verdict", "outputs"], (warm, log)
assert warm[1]["resume_kind"] == "context", warm
assert analysis_entry.stat().st_mtime_ns > 0
assert not list(minimal.rglob("ParentTheory.dat"))
assert not (minimal / ".holbuild/src").exists()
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


def pause_export(node, compete):
    release.unlink(missing_ok=True)
    ready = release.with_suffix(".ready")
    ready.unlink(missing_ok=True)
    with receipt_path.open("w") as sink, subprocess.Popen(
        command(node, "--cone-index", str(takeover_cone)), stdout=sink, stderr=subprocess.PIPE, text=True,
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

# The stronger warm run can replace an otherwise identical manifest whose
# valid .dat uses different whitespace.
source.write_text(edited_text)
(minimal / source).write_text(edited_text)
manifest = cache / "actions" / edited["input_key"] / "manifest"
previous = manifest.read_text()
dat, = [line for line in previous.splitlines() if line.startswith("blob dat ")]
old_blob = (cache / "blobs" / dat.split()[2]).read_bytes() + b"\n"
old_hash = hashlib.sha256(old_blob).hexdigest()
(cache / "blobs" / old_hash).write_bytes(old_blob)
manifest.write_text(previous.replace(dat, f"blob dat {old_hash}"))
strict = plan("--tactic-timeout", "1")
assert strict["input_key"] == edited["input_key"]
run_full(plan("--tactic-timeout", "1", target="ParentTheory"), "--tactic-timeout", "1", "--force=theory")
certified = run_full(plan("--check-only", "--tactic-timeout", "1"), "--check-only",
                     "--tactic-timeout", "1", "--write-cone-index", str(cone_root))
code, events, log = run_saved(strict, cone_receipt=emitted_cone(certified))
assert code == 0 and events[-1]["type"] == "outputs", (events, log)
promoted = manifest.read_text()
assert "proof-timeout=1.0\n" in promoted and dat in promoted.splitlines(), promoted
assert events[-1]["manifest_sha256"] == digest(promoted)

git_project = work / "git-project"
git_minimal = work / "git-minimal"
git_source = Path("src/GitScript.sml")
git_input = Path(".holbuild/src/git-input/src/value.txt")


def stage_git_source(root):
    (root / git_source).parent.mkdir(parents=True)
    shutil.copyfile(git_project / git_source, root / git_source)


stage_git_source(git_minimal)
git_cones = work / "git-cones"
git_table = work / "git-table"
marks = ["--probes-may-follow"]
git_plan = load_plan(subprocess.check_output(
    [*base, "plan", "--json", *marks, "--plan-deps-out", str(git_table), "GitTheory"],
    cwd=git_project))
git_target = next(node for node in git_plan["nodes"] if node["target"])
git_key = git_plan["plan_deps_key"]
assert "\nG\x01" + git_key + "\n" in git_target["descriptor"]
git_seed = run_full(git_target, *marks, "--write-cone-index", str(git_cones), cwd=git_project)
git_receipt = emitted_cone(git_seed)
git_options = {"cone_receipt": git_receipt, "cwd": git_minimal}
fallback(git_target, "invalid_cone", **git_options)
fallback(git_target, "invalid_cone", "--plan-deps", str(descriptor), **git_options)
assert not (git_minimal / git_input).exists()
code, events, log = run_saved(git_target, "--plan-deps", str(git_table), **git_options)
assert code == 0 and events[-1]["type"] == "outputs", (events, log)
assert (git_minimal / git_input).is_file()

git_table.unlink()
git_again = work / "git-again"
stage_git_source(git_again)
certificate, = (Path(git_receipt["path"]) / "timeouts").iterdir()
certificate.unlink()
allow_timeout_discrepancy = "--allow-cache-timeout-discrepancy"
fallback(git_target, "invalid_cone", cone_receipt=git_receipt, cwd=git_again)
code, events, log = run_saved(git_target, allow_timeout_discrepancy, cone_receipt=git_receipt, cwd=git_again)
assert code == 0 and events[-1]["type"] == "outputs" and (git_again / git_input).is_file(), (events, log)

# A probe can use the already staged target with just the cone and its
# saved state, even when the descriptor carries a Git table key.
(git_cones / "plan-deps" / git_key).unlink()
shutil.rmtree(git_cones / "loads")
probe_root = work / "probe-minimal"
stage_git_source(probe_root)
staged = probe_root / git_input
staged.parent.mkdir(parents=True)
shutil.copyfile(git_project / git_input, staged)
probe_options = {"cone_receipt": git_receipt, "cwd": probe_root}
point, = [handle for event in git_seed if event["type"] == "verdict"
          for handle in event["probe_points"] if "\tstate=saved" in handle]
probe = work / "probe.sml"
probe_flags = ["--probe-script", str(probe), "--plan-deps", str(git_table)]
probe.write_text("val SOME _ = HolbuildProbePoints.saved_point ();\n")
fallback(git_target, "invalid_cone", "--probe-point", point, *probe_flags, **probe_options)
probe_flags.append(allow_timeout_discrepancy)
code, events, log = run_saved(git_target, "--probe-point", point, *probe_flags, **probe_options)
assert code == 0 and [e["type"] for e in events] == ["verdict"], (events, log)
assert events[0]["ok"] and events[0]["resume_kind"] == "probe", events
probe.write_text('val _ = raise Fail "saved probe failure";\n')
code, events, log = run_saved(git_target, "--probe-point", point, *probe_flags, **probe_options)
assert code == 1 and [e["type"] for e in events] == ["verdict", "failed"], (events, log)
assert events[0]["failure"] == events[1]["kind"] == "proof", events
fields = dict(field.split("=", 1) for field in point.split("\t")[1:])
for field in ("deps", "file", "runtime"):
    stale = point.replace(f"{field}={fields[field]}", f"{field}=" + "0" * len(fields[field]))
    code, events, log = run_saved(git_target, "--probe-point", stale, *probe_flags, **probe_options)
    assert code == 4 and [e["kind"] for e in events] == ["rejected"], (events, log)
generation = session / "checkpoint-store" / fields["family"] / (fields["point"] + "." + fields["gen"] + ".gen")
generation.unlink()
code, events, log = run_saved(git_target, "--probe-point", point, *probe_flags, **probe_options)
assert code == 3 and [e["kind"] for e in events] == ["unavailable"], (events, log)
assert not staged.parent.parent.is_symlink()

PY
