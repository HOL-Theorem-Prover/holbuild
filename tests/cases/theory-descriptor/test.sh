#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/toolchain.sh
source "$SCRIPT_DIR/../../lib/toolchain.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp" "$?"' EXIT
write_simple_project "$tmp/project" theory-descriptor
write_simple_project "$tmp/hol-source" hol-source
mkdir -p "$tmp/hol-source/shims"
cat >> "$tmp/hol-source/holproject.toml" <<'TOML'

[dependencies.holexamples]
from = "hol"
path = "."
manifest = "shims/holexamples.toml"

[actions.HolSourceTheory]
loads = ["HolAlias"]
TOML
cat > "$tmp/hol-source/shims/holexamples.toml" <<'TOML'
[holbuild]
minimum_version = "0.10.0"

[project]
name = "holexamples"

[build]
members = ["examples/countchars"]
TOML
cat > "$tmp/hol-source/src/HolSourceScript.sml" <<'SML'
Theory HolSource
Ancestors countchars
Libs sortingLib

Theorem truth: T
Proof
  simp[]
QED
SML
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
cat >> src/ParentScript.sml <<'SML'

fun holbuild_extra_outputs (_ : string list) = ();
val _ = holbuild_extra_outputs ["parent.txt"];
val _ = let val out = TextIO.openOut "parent.txt"
        in TextIO.output (out, "parent output\n"); TextIO.closeOut out end;
SML
cat > src/LocalLib.sig <<'SML'
signature LocalLib = sig val used : bool end
SML
mkdir data
printf '%s\n' fixture > data/value
printf '%s\n' library-input > data/library-value
mkdir -p src/library-dir src/library-glob
printf '%s\n' directory-member > src/library-dir/seed
printf '%s\n' glob-member > src/library-glob/seed.txt
cat > src/LocalLib.sml <<'SML'
structure LocalLib :> LocalLib = struct
  fun holbuild_extra_deps (_ : string list) = ();
  val _ = holbuild_extra_deps ["../data/library-value", "library-dir", "library-glob/*.txt"];
  val _ = ParentTheory.parent_true;
  val used = true
end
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
val _ = case OS.Process.getEnv "HOLBUILD_TEST_COLD_CANCEL_FIFO" of
    SOME path => TextIO.closeIn (TextIO.openIn path)
  | NONE => ();
val _ = if OS.Process.getEnv "HOLBUILD_TEST_FAIL_COLD_REBUILD" = SOME "1"
        then raise Fail "forced cold rebuild failure" else ();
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
# Another build of the same HOL: its bin/hol runs the same but has other bytes.
rebuilt=$tmp/rebuilt-cache/hol-toolchains/$(basename "${holdir%/hol}")
copy_test_toolchain "${holdir%/hol}" "$rebuilt"
printf '\0' >> "$rebuilt/hol/bin/hol"
python3 - "$HOLBUILD_BIN" "$tmp" "$holdir" <<'PY'
import fcntl
import hashlib
import json
from machine_plan import load_plan
import os
import shutil
import select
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
common = ["run-theory", "--event-fd", "1", "--session-checkpoints", str(session)]


def command(node, *args, cache_dir=cache, run_holdir=holdir):
    descriptor.write_text(node["descriptor"])
    return [binary, "--cache-dir", str(cache_dir), *common, "--holdir", run_holdir, "--descriptor", str(descriptor), *args]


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
deps_file = work / "plan-deps"
original_plan = plan_document("--plan-out", str(handoff), "--load-index-out", str(load_index),
                              "--plan-deps-out", str(deps_file))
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
for leaf in (source, Path("data/value"), Path("data/library-value"), Path("src/LocalLib.sig"), Path("src/LocalLib.sml"),
             Path("src/library-dir/seed"), Path("src/library-glob/seed.txt")):
    dest = cold_root / leaf
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(leaf.read_bytes())
cold_cones = work / "cold-cones"
cold_flags = ["--cone-index-dir", str(cold_cones), "--plan-deps-key", original_plan["plan_deps_key"]]


def run_cold(node, *args, expected=0, flags=cold_flags, cwd=cold_root, cache_dir=cache, run_holdir=holdir, env=None):
    result = subprocess.run(command(node, *flags, *args, cache_dir=cache_dir, run_holdir=run_holdir),
                            cwd=cwd, capture_output=True, text=True, timeout=60, env=env)
    events = [json.loads(line) for line in result.stdout.splitlines()]
    assert result.returncode == expected, (events, result.stderr)
    return events


library_input = cold_root / "data/library-value"
library_input.unlink()
for contents in (None, "changed library input\n"):
    if contents is not None:
        library_input.write_text(contents)
    rejected = run_cold(original, "--plan-deps", str(deps_file), "--load-index", str(load_index),
                        "--write-cone-index", expected=3)
    assert rejected[-1]["type"] == "incremental_fallback" and rejected[-1]["reason"] == "invalid_descriptor", rejected
    assert not any(event["type"] in ("cone_index", "verdict") for event in rejected), rejected
library_input.write_bytes(Path("data/library-value").read_bytes())

for added in (cold_root / "src/library-dir/added", cold_root / "src/library-glob/added.txt"):
    added.write_text("new matching input\n")
    rejected = run_cold(original, "--plan-deps", str(deps_file), "--load-index", str(load_index),
                        "--write-cone-index", expected=3)
    assert rejected[-1]["reason"] == "invalid_descriptor", rejected
    assert not any(event["type"] in ("cone_index", "verdict") for event in rejected), rejected
    added.unlink()


def proof_runtime_files():
    store = cache / "theory-modules"
    return [*store.glob("*/proof-runtime-*.module"), *store.glob("*/.proof-runtime-unsupported")]


def run_without_proof_runtime(*args):
    for file in proof_runtime_files():
        file.unlink()
    shutil.rmtree(cold_root / ".holbuild/checkpoints", ignore_errors=True)
    return run_cold(original, "--force=theory", *args)


def proof_runtime_need(events):
    need, = [event for event in events if event["type"] == "modules_need"]
    assert need["proof_runtime"], events
    assert events.index(need) < [event["type"] for event in events].index("verdict"), events
    return need


def write_modules(need):
    written = subprocess.run(
        [binary, "--cache-dir", str(cache), "--holdir", holdir, "write-modules", "--list", need["list"],
         "--event-fd", "1"], cwd=cold_root, capture_output=True, text=True, timeout=90)
    assert written.returncode == 0 and proof_runtime_files(), written
    return {row["key"]: Path(row["path"]) for row in json.loads(written.stdout)["modules"]}


cold = run_without_proof_runtime("--plan-deps", str(deps_file), "--load-index", str(load_index), "--write-cone-index")
need = proof_runtime_need(cold)
store = cache / "theory-modules" / need["store"]
assert not proof_runtime_files() and not list(store.glob("*-Parent-*.pmo")), "a run-theory child wrote a module"
paths = write_modules(need)
if (Path(holdir) / "tools-poly/poly/theory_modules.ML").is_file():
    parent_module, = [row for row in need["modules"] if row["name"].startswith("Parent-")]
    assert [paths[parent_module["key"]]] == list(store.glob("*-Parent-*.pmo")), paths
    shutil.rmtree(cold_root / ".holbuild/checkpoints", ignore_errors=True)
    warmed = run_cold(original, "--force=theory")
    verdict, = [event for event in warmed if event["type"] == "verdict"]
    assert verdict["timings"]["holmodhitn"] > 0 and "modules_need" not in [event["type"] for event in warmed], warmed
need = proof_runtime_need(run_without_proof_runtime())
assert need["modules"] == [] and write_modules(need) == {}, need
cold_receipt = emitted_cone(cold)
assert cold_receipt["deps_output_key"] == receipt["deps_output_key"], (cold, initial)
assert cold[-1]["cutoff"] == output["cutoff"] and cold[-1]["manifest_sha256"] == output["manifest_sha256"]
assert loaded_heap(cold) == loaded_heap(initial)
assert (cold_root / "src/parent.txt").read_text() == "parent output\n"

relocated_root = work / "relocated-cold"
shutil.copytree(cold_root, relocated_root, symlinks=True)
relocated = run_cold(original, cwd=relocated_root)
assert relocated[-1]["manifest_sha256"] == cold[-1]["manifest_sha256"]
assert (relocated_root / "src/parent.txt").read_text() == "parent output\n"
assert (cold_root / "src/parent.txt").read_text() == "parent output\n"
assert (cold_cones / "plan-deps" / original_plan["plan_deps_key"]).read_bytes() == deps_file.read_bytes()
for file in cone.rglob("*"):
    if file.is_file():
        assert (Path(cold_receipt["path"]) / file.relative_to(cone)).read_bytes() == file.read_bytes()
for file in (cold_root / ".holbuild/obj").rglob("*"):
    if file.is_file() and file.suffix in (".dat", ".sig", ".sml", ".ui", ".uo"):
        expected = Path.cwd() / file.relative_to(cold_root)
        assert file.read_bytes().replace(bytes(cold_root), bytes(Path.cwd())) == expected.read_bytes(), file
assert run_cold(original)[-1]["manifest_sha256"] == output["manifest_sha256"]
assert not list((cold_root / ".holbuild/checkpoints").rglob("*.save"))

missing_output = original_text + '\nfun holbuild_extra_outputs (_ : string list) = ();\nval _ = holbuild_extra_outputs ["unwritten.txt"];\n'
source.write_text(missing_output)
(cold_root / source).write_text(missing_output)
missing_table = work / "missing-output-deps"
missing_loads = work / "missing-output-loads"
missing_plan = plan_document("--plan-deps-out", str(missing_table), "--load-index-out", str(missing_loads))
missing_node = next(node for node in missing_plan["nodes"] if node["target"])
missing_flags = ["--cone-index-dir", str(cold_cones), "--plan-deps-key", missing_plan["plan_deps_key"]]
missing = run_cold(missing_node, "--plan-deps", str(missing_table), "--load-index", str(missing_loads),
                   "--force=theory", "--session-checkpoints", str(work / "missing-output-session"),
                   flags=missing_flags, expected=1)
assert missing[-1]["kind"] == "proof" and "did not produce declared extra output" in missing[-1]["detail"], missing
code, events, log = run_saved(missing_node, "--session-checkpoints", str(work / "missing-output-session"),
                              "--load-index", str(missing_loads), cone_receipt=cold_receipt, cwd=cold_root)
assert code == 1 and events[-2]["type"] == "verdict" and events[-2]["ok"], (events, log)
assert events[-1]["kind"] == "proof" and "did not produce declared extra output" in events[-1]["detail"], events
source.write_text(original_text)
(cold_root / source).write_text(original_text)


def run_script(name, text, plan_flags=(), run_flags=()):
    """The exit status and events of a run of TEXT: cold, then from the heap that run saved."""
    root = work / name
    for directory in ("src", "data"):
        shutil.copytree(cold_root / directory, root / directory)
    (root / source).write_text(text)
    source.write_text(text)
    table, loads = work / f"{name}-deps", work / f"{name}-loads"
    document = plan_document(*plan_flags, "--plan-deps-out", str(table), "--load-index-out", str(loads))
    source.write_text(original_text)
    descriptor.write_text(next(node for node in document["nodes"] if node["target"])["descriptor"])
    run = [*base, "run-theory", "--event-fd", "1", "--holdir", holdir, "--descriptor", str(descriptor),
           "--cone-index-dir", str(work / f"{name}-cones"), *run_flags]
    for args in (["--plan-deps", str(table), "--plan-deps-key", document["plan_deps_key"],
                  "--load-index", str(loads), "--write-cone-index", "--force=theory"],
                 ["--deps-output-key", receipt["deps_output_key"]]):
        result = subprocess.run([*run, *args], cwd=root, capture_output=True, text=True, timeout=60)
        yield result.returncode, [json.loads(line) for line in result.stdout.splitlines()]


# A script that ends HOL itself reports no parents, so they come from what the run recorded.
link_parent = 'val _ = Theory.link_parents ("Stray", "0") [];\n'
restored_parent = "val before_link = Context.snapshot ();\n" + link_parent + "val _ = Context.restore before_link;\n"
exit_failure = "val _ = OS.Process.exit OS.Process.failure;\n"
exit_success = "val _ = OS.Process.exit OS.Process.success;\n"
planted_failure = 'val _ = raise Fail "planted failure";\n'
without_theorems = original_text[:original_text.index("Theorem first")]
for name, text, outcomes in (
    ("linked-parent", original_text + link_parent + exit_failure, ["invalid_cone", "invalid_cone"]),
    ("restored-parent", original_text + restored_parent + exit_failure, ["proof", "proof"]),
    ("early-success", original_text + link_parent + exit_success, ["proof"]),
    ("no-theorems", without_theorems + exit_failure, ["proof", "proof"]),
    # HOL has bisimulationTheory, with another hash.
    ("changed-parent", original_text + link_parent.replace("Stray", "bisimulation") + planted_failure,
     ["invalid_cone", "invalid_cone"]),
):
    for outcome, (_, events) in zip(outcomes, run_script(name, text)):
        assert outcome == events[-1].get("reason", events[-1].get("kind")), (name, events)

# A script can load theories that neither its plan nor HOL has. If it passes, it's refused. If it fails, the
# cold run says why, and offers no place in the script to go on from.
(_, passed), (_, saved) = run_script("unplanned-parent-passes", original_text + link_parent)
assert [event["type"] for event in passed if event["type"] in ("verdict", "outputs", "failed")] == ["failed"], passed
assert passed[-1]["kind"] == "rejected" and "Stray" in passed[-1]["detail"], passed
assert saved[-1]["reason"] == "invalid_cone", saved

last_theorem = "Theorem last: T\nProof\n  slow (simp[])"
failing_theorem = last_theorem.replace("simp[]", 'FAIL_TAC "planted failure"')
for name, theorem, offers in (("planned-parents-fail", failing_theorem, True),
                              ("unplanned-parent-fails", link_parent + failing_theorem, False)):
    text = original_text.replace(last_theorem, theorem)
    assert text != original_text
    own_session = work / f"{name}-session"
    runs = run_script(name, text, ["--probes-may-follow"], ["--session-checkpoints", str(own_session)])
    code, failed = next(runs)
    verdict, = [event for event in failed if event["type"] == "verdict"]
    assert code == 1 and verdict["failure"] == failed[-1]["kind"] == "proof", (name, failed)
    build_log, = (work / name / ".holbuild/logs/current").rglob("build.log")
    assert "planted failure" in build_log.read_text(), name
    offered = [verdict["probe_points"], verdict["proof_source"],
               list(own_session.glob("checkpoint-store/checked-index.lease/*/current")),
               list(own_session.glob("checkpoint-store/probe-*/*"))]
    assert all(offered) if offers else not any(offered), (name, offered)
    _, saved = next(runs)
    assert saved[-1].get("reason", saved[-1].get("kind")) == ("proof" if offers else "invalid_cone"), (name, saved)

fresh_cache = work / "cold-cache"
fresh_cache.mkdir()
(fresh_cache / "hol-toolchains").symlink_to(cache / "hol-toolchains", target_is_directory=True)
for directory in ("actions", "blobs", "toolchain-trust"):
    shutil.copytree(cache / directory, fresh_cache / directory)
partial_root = work / "partial-target"
shutil.copytree(cold_root / "src", partial_root / "src")
shutil.copytree(cold_root / "data", partial_root / "data")
partial_session = work / "partial-session"
hit_timing = work / "cache-hit-timing"
hit_timing.touch()
timing_env = {**os.environ, "HOLBUILD_TIMING_LOG": str(hit_timing), "HOLBUILD_TIMING_DETAIL": "1"}
hit = run_cold(original, "--session-checkpoints", str(partial_session), cwd=partial_root,
               cache_dir=fresh_cache, env=timing_env)
assert hit[-1]["manifest_sha256"] == output["manifest_sha256"], hit
assert "name=run-theory.descriptor.analysis\t" not in hit_timing.read_text()

fresh_session = work / "cold-session"
captured = run_cold(original, "--session-checkpoints", str(fresh_session),
                    "--edit-base-sha", digest(original_text), "--first-changed-byte", "0",
                    cache_dir=fresh_cache, env=timing_env)
assert captured[-1]["manifest_sha256"] == output["manifest_sha256"]
assert "name=run-theory.descriptor.analysis\t" in hit_timing.read_text()
assert list((fresh_cache / "checkpoint-store").glob("probe-deps-*/deps_loaded.save"))
assert list(fresh_session.glob("checkpoint-store/checked-index.lease/*/current"))
loaded_need = proof_runtime_need(captured)
loaded_list = Path(loaded_need["list"]).read_text()
assert bool(loaded_list) == bool(loaded_need["modules"]), (loaded_need, loaded_list)
code, events, log = run_saved(original, "--session-checkpoints", str(fresh_session),
                              "--first-changed-byte", "0", cone_receipt=cold_receipt,
                              cache_dir=fresh_cache, cwd=cold_root)
assert code == 0 and events[-1]["manifest_sha256"] == output["manifest_sha256"], (events, log)
saved_need = proof_runtime_need(events)
assert saved_need["modules"] == [] and Path(saved_need["list"]).read_text() == "", saved_need
assert Path(loaded_need["list"]).read_text() == loaded_list, "a later run changed an earlier run's list"

# An install can fail after writing Theory.sml and Theory.dat. A failed
# fallback must not leave either those files or the previous load manifests.
target_files = list((partial_root / ".holbuild/obj").rglob("TargetTheory.*"))
target_files += list((partial_root / ".holbuild/obj").rglob("TargetScript.uo"))
assert {".sig", ".sml", ".dat", ".ui", ".uo"} <= {path.suffix for path in target_files}, target_files
(fresh_cache / "blobs" / output["cutoff"]["sig_sha256"]).unlink()
failed_restore = run_cold(original, "--session-checkpoints", str(partial_session), cwd=partial_root,
                          cache_dir=fresh_cache, expected=1,
                          env={**os.environ, "HOLBUILD_TEST_FAIL_COLD_REBUILD": "1"})
assert failed_restore[-1]["kind"] == "proof", failed_restore
assert not any(path.exists() for path in target_files), target_files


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
    "slice_compatible", "config_environment", "plan_deps_key", "load_index_key",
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
delta_file = work / "target.delta"
delta = json.loads(subprocess.check_output([*base, "plan", "--json", "--base-slice", str(slice_path),
                                           "--plan-deps-delta-out", str(delta_file), "TargetTheory"], cwd=minimal))
assert delta["nodes"] == [edited], delta
analysis_entry, = set((cache / "analysis").iterdir()) - analysis_before
os.utime(analysis_entry, ns=(0, 0))
load_dir = cone_root / "load-tables"
load_dir.rename(work / "original-load-tables")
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
(cold_root / source).write_text(edited_text)
cold_delta = run_cold(delta["nodes"][0], "--plan-deps-delta", str(delta_file), "--write-cone-index", "--force=theory")
assert emitted_cone(cold_delta) == cold_receipt and cold_delta[-1]["cutoff"] == full[-1]["cutoff"]
assert cold_delta[-1]["manifest_sha256"] == full[-1]["manifest_sha256"]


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
assert (load_dir / original_plan["load_index_key"]).read_bytes() == load_index.read_bytes()

goal_differences = plan("--goal-differences")
assert goal_differences["run_contract"] != edited["run_contract"]
assert run_full(goal_differences, "--goal-differences")[-1]["type"] == "outputs"
code, events, log = run_saved(goal_differences)
assert code == 0 and events[-1]["type"] == "outputs", (events, log)


def fallback(node, reason, *args, **options):
    code, events, log = run_saved(node, *args, **options)
    assert code == 3 and events[-1]["type"] == "incremental_fallback", (events, log)
    assert events[-1]["reason"] == reason and not any(e["type"] == "verdict" for e in events), (events, log)
    return events[-1]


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
strict_flags = ["--cone-index-dir", str(cold_cones), "--plan-deps-key", strict_plan["plan_deps_key"]]
(cold_root / source).write_text(edited_text)
timeouts = Path(cold_receipt["path"]) / "timeouts"
certificates = {path.name for path in timeouts.iterdir()}
strict_args = ["--plan-deps", str(strict_table), "--write-cone-index", "--force=theory"]
rejected = run_cold(strict_node, *strict_args, flags=strict_flags, expected=3)
assert rejected[-1]["type"] == "failed" and rejected[-1]["missing"], rejected
before_relaxed = manifest.read_bytes()
relaxed_cold = run_cold(strict_node, *strict_args, "--allow-cache-timeout-discrepancy", flags=strict_flags)
assert emitted_cone(relaxed_cold)["deps_output_key"] == cold_receipt["deps_output_key"]
assert {path.name for path in timeouts.iterdir()} == certificates
fallback(strict_node, "invalid_cone", cone_receipt=cold_receipt)
code, events, log = run_saved(strict_node, "--allow-cache-timeout-discrepancy",
                              "--session-checkpoints", str(work / "relaxed-session"), cone_receipt=cold_receipt)
assert code == 0 and events[-1]["type"] == "outputs", (events, log)
assert {path.name for path in timeouts.iterdir()} == certificates
manifest.write_bytes(before_relaxed)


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
unsaved = fallback(edited, "missing_saved_state", "--session-checkpoints", str(work / "empty-session"),
                   cache_dir=empty_cache)
assert unsaved["timings"] == {}, unsaved

if (Path(holdir) / "tools-poly/poly/theory_modules.ML").is_file():
    # The saved dependency heap predates the modules; save one that loads them.
    for heap in (cache / "checkpoint-store").glob("probe-deps-*/deps_loaded.save"):
        shutil.rmtree(heap.parent)
    manifest.unlink()
    assert run_full(edited)[-1]["type"] == "outputs"
    heap_modules, = (cache / "checkpoint-store").glob("probe-deps-*/deps_loaded.save.modules")
    assert "-Parent-" in heap_modules.read_text()
    modules = cache / "theory-modules"
    kept_modules = work / "kept-modules"
    modules.rename(kept_modules)
    try:
        for base_sha in (digest(edited_text), "0" * 64):
            refused = fallback(edited, "missing_saved_state", "--edit-base-sha", base_sha)
            assert refused["timings"]["rstmodrejn"] >= 1, (base_sha, refused)
    finally:
        shutil.rmtree(modules, ignore_errors=True)
        kept_modules.rename(modules)

index, = session.glob("checkpoint-store/checked-index.lease/*/current")
rows = index.read_text().splitlines()
family, = [row.removeprefix("family=") for row in rows if row.startswith("family=")]
latest = max((row.split() for row in rows if row.startswith("context-ref ")), key=lambda row: int(row[3]))
saved = session / "checkpoint-store" / family / latest[5]
held = saved.with_suffix(".held")
saved.rename(held)
try:
    saved.write_bytes(b"invalid saved state")
    unreadable = fallback(edited, "missing_saved_state", "--edit-base-sha", digest(edited_text))
    assert "rstmodrejn" not in unreadable["timings"], unreadable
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
        log_text = build_log.read_text()
        assert verdict["run_id"], verdict
        assert verdict["toolchain_exact"] == plan_document(*flags)["toolchain"]["exact_key"], verdict
        marker = f"holbuild proof-executions-v1\t{verdict['run_id']}\n"
        assert marker in log_text, verdict
        execution_rows = log_text.rsplit(marker, 1)[1].split("holbuild proof-executions-end", 1)[0]
        assert verdict["execution_rows"] == execution_rows, verdict
        executions = [line.split("\t") for line in log_text.splitlines()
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

# A run that records nothing resumes whatever tool cache and scratch files it has itself.
assert run_full(plan(), "--force=theory")[-1]["type"] == "outputs"
search_tools = work / "search-tools"
search_tools.mkdir()
(search_tools / "facts").write_text("indexed\n")
search_input = work / "search-input"
search_input.write_text("goal\n")
stuck_text = edited_text.replace("ACCEPT_TAC TRUTH", "NO_TAC")
source.write_text(stuck_text)
(minimal / source).write_text(stuck_text)
code, events, log = run_saved(plan("--no-checkpoint-saves"), "--edit-base-sha", digest(edited_text),
                              "--tool-cache-dir", str(search_tools), "--scratch-input", str(search_input))
assert code == 1, (events, log)
verdict, = [event for event in events if event["type"] == "verdict"]
assert verdict["resume_kind"] == "context", verdict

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
  CONJ_TAC >> FIRST [CONJ_TAC, ACCEPT_TAC TRUTH] >> FAIL_TAC "last proof step"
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
# A well-formed checkpoint header can disagree with the saved state.
prefix_meta.write_text(prefix_meta.read_text().replace(
    "step_count=" + prefix_bounds["step_count"] + "\n", "step_count=999\n"))
replayed = machine_verdict("--first-changed-byte", str(len(branch_text.encode())), expected=1)
assert replayed["timings"].get("rstdropn") == 1, replayed
assert replayed["proof_failure"]["theorem"] == "branch_order", replayed
assert replayed["proof_failure"]["exception"] == {
    "origin_structure": "Tactical", "origin_function": "FAIL_TAC", "message": "last proof step"
}, replayed
assert "last proof step" in replayed["detail"], replayed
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
failed_table = work / "failed-deps"
failed_plan = plan_document("--plan-deps-out", str(failed_table))
failed_flags = ["--cone-index-dir", str(cold_cones), "--plan-deps-key", failed_plan["plan_deps_key"]]
(cold_root / source).write_text(failed_text)
failed_cold = run_cold(failed_node, "--plan-deps", str(failed_table), "--force=theory",
                       flags=failed_flags, expected=1)
assert failed_cold[-1]["kind"] == "proof"
assert not list((cold_root / ".holbuild").rglob("*.save"))
(cold_root / source).write_text(original_text)
fifo = work / "cold-cancel"
os.mkfifo(fifo)
shared_preloads = list((cache / "checkpoint-store").glob("probe-deps-*/deps_loaded.save"))
assert shared_preloads
with subprocess.Popen(command(original, *cold_flags, "--edit-base-sha", digest(original_text),
                              "--first-changed-byte", "0", "--control-fd", "0"),
                      cwd=cold_root, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                      text=True, env={**os.environ, "HOLBUILD_TEST_COLD_CANCEL_FIFO": str(fifo)}) as proc:
    try:
        assert select.select([proc.stdout], [], [], 30)[0], "missing dependency-ready event"
        ready = json.loads(proc.stdout.readline())
        assert ready["type"] == "deps_loaded", ready
        with (cold_root / ".holbuild/locks/project.lock").open("rb") as project_lock:
            try:
                fcntl.lockf(project_lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                pass
            else:
                raise AssertionError("cold run must hold the exclusive project lock")
        stdout, stderr = proc.communicate('{"type": "cancel"}\n', timeout=30)
        assert proc.returncode == 3 and json.loads(stdout.splitlines()[-1])["type"] == "abandoned", (stdout, stderr)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.communicate()
assert not list((cold_root / ".holbuild").rglob("*.save"))
assert all(path.is_file() for path in shared_preloads)
(cold_root / source).write_text(edited_text)
# A failing saved run looks nothing up in the load index, so a cut-off one stays unnoticed.
table = load_dir / original_plan["load_index_key"]
table.write_bytes(load_index.read_bytes()[:-1])
code, events, log = run_saved(failed_node, "--edit-base-sha", digest(edited_text))
assert code == 1 and events[-1]["kind"] == "proof", (events, log)
assert table.exists()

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
assert code == 3 and events[-2]["type"] == "verdict" and events[-2]["ok"], (events, log)
assert events[-1]["kind"] == "publish" and events[-1]["detail"].endswith("load index digest mismatch"), (events, log)
assert not table.exists()
code, events, log = run_saved(passing, "--edit-base-sha", digest(failed_text), "--load-index", str(load_index),
                              cone_receipt=receipt)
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
manifest.write_text(previous.replace(dat, f"blob dat {old_hash}"))
strong = run_cold(strict_node, *strict_args, flags=strict_flags)
assert strong[-1]["manifest_sha256"] == digest(promoted)
assert manifest.read_text() == promoted

hol_project = work / "hol-source"
hol_cones = work / "hol-cones"
hol_table = work / "hol-table"
hol_loads = work / "hol-loads"
hol_alias = Path("src/HolAlias.sml")
hol_alias_target = "src/portableML/Inttab.sml"
(hol_project / hol_alias).symlink_to(Path(holdir) / hol_alias_target)
hol_manifest = hol_project / "holproject.toml"
hol_manifest.write_text(hol_manifest.read_text().replace('members = ["src"]',
                                                        'members = ["src", "src/HolAlias.sml"]'))
subprocess.check_call([*base, "build", "HolSourceTheory"], cwd=hol_project)
hol_plan = load_plan(subprocess.check_output(
    [*base, "plan", "--json", "--plan-deps-out", str(hol_table), "--load-index-out", str(hol_loads),
     "HolSourceTheory"], cwd=hol_project))
assert b"$HOLDIR/" in hol_table.read_bytes()
hol_target = next(node for node in hol_plan["nodes"] if node["target"])
hol_full = run_full(hol_target, "--force=theory", "--write-cone-index", str(hol_cones), cwd=hol_project)


def run_hol_cold(root, hol, cache_dir=cache, expected=0):
    (root / "src").mkdir(parents=True)
    shutil.copyfile(hol_project / "src/HolSourceScript.sml", root / "src/HolSourceScript.sml")
    (root / hol_alias).symlink_to(hol / hol_alias_target)
    flags = ["--cone-index-dir", str(root / "cones"), "--plan-deps-key", hol_plan["plan_deps_key"]]
    return run_cold(hol_target, "--plan-deps", str(hol_table), "--load-index", str(hol_loads), "--write-cone-index",
                    "--force=theory", cwd=root, cache_dir=cache_dir, run_holdir=str(hol.resolve()), flags=flags,
                    expected=expected)


def exact_toolchain(events):
    return next(event["toolchain_exact"] for event in events if event["type"] == "verdict")


hol_cold_root = work / "hol-cold"
hol_cold = run_hol_cold(hol_cold_root, Path(holdir))
rebuilt_cache = work / "rebuilt-cache"
for entry in cache.iterdir():
    if entry.name != "hol-toolchains":
        (rebuilt_cache / entry.name).symlink_to(entry)
rebuilt_hol = rebuilt_cache / "hol-toolchains" / Path(holdir).parent.name / "hol"
rebuilt_cold = run_hol_cold(work / "rebuilt-cold", rebuilt_hol, rebuilt_cache)
assert exact_toolchain(rebuilt_cold) != exact_toolchain(hol_cold) == hol_plan["toolchain"]["exact_key"]
for events in (hol_cold, rebuilt_cold):
    assert emitted_cone(events)["deps_output_key"] == emitted_cone(hol_full)["deps_output_key"], (events, hol_full)
    assert events[-1]["cutoff"] == hol_full[-1]["cutoff"]
    assert events[-1]["manifest_sha256"] == hol_full[-1]["manifest_sha256"]

# A HOL with another identity is refused.
identity = rebuilt_hol.parent / "theory-toolchain"
identity.write_text(identity.read_text().replace(hol_plan["toolchain"]["theory_key"], "0" * 64))
rejected = run_hol_cold(work / "other-hol-cold", rebuilt_hol, rebuilt_cache, expected=3)
assert rejected[-1]["reason"] == "invalid_descriptor", rejected
for file in (hol_cold_root / ".holbuild").rglob("*"):
    if file.is_file() and file.suffix in (".dat", ".sig", ".sml", ".ui", ".uo") and "/stage/" not in str(file):
        expected = hol_project / file.relative_to(hol_cold_root)
        actual = file.read_bytes().replace(bytes(hol_cold_root), bytes(hol_project))
        assert actual == expected.read_bytes(), file
alias_manifest = hol_cold_root / ".holbuild/obj/src/HolAlias.uo"
assert str(hol_cold_root / hol_alias) in alias_manifest.read_text().splitlines()
(hol_cold_root / hol_alias).unlink()
(hol_cold_root / hol_alias).write_text("structure HolAlias = struct end\n")
rejected = run_cold(hol_target, cwd=hol_cold_root, expected=3,
                    flags=["--cone-index-dir", str(hol_cold_root / "cones"), "--plan-deps-key", hol_plan["plan_deps_key"]])
assert rejected[-1]["reason"] == "invalid_descriptor", rejected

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
git_loads = work / "git-loads"
marks = ["--probes-may-follow"]
git_plan = load_plan(subprocess.check_output(
    [*base, "plan", "--json", *marks, "--plan-deps-out", str(git_table), "--load-index-out", str(git_loads), "GitTheory"],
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

git_cold = work / "git-cold"
stage_git_source(git_cold)
git_cold_cones = work / "git-cold-cones"
git_cold_flags = ["--cone-index-dir", str(git_cold_cones), "--plan-deps-key", git_key]
bad_key = run_cold(git_target, flags=git_cold_flags[:-1] + ["0" * 64], cwd=git_cold, expected=3)
assert bad_key[-1]["reason"] == "invalid_descriptor" and not (git_cold / git_input).exists()
git_cold_events = run_cold(git_target, "--plan-deps", str(git_table), "--load-index", str(git_loads),
                           "--write-cone-index", "--force=theory", flags=git_cold_flags, cwd=git_cold)
assert emitted_cone(git_cold_events)["deps_output_key"] == git_receipt["deps_output_key"]
assert git_cold_events[-1]["manifest_sha256"] == git_seed[-1]["manifest_sha256"]
assert (git_cold / git_input).is_file()

git_table.unlink()
git_again = work / "git-again"
stage_git_source(git_again)
certificate, = (Path(git_receipt["path"]) / "timeouts").iterdir()
certificate.unlink()
allow_timeout_discrepancy = "--allow-cache-timeout-discrepancy"
fallback(git_target, "invalid_cone", cone_receipt=git_receipt, cwd=git_again)
code, events, log = run_saved(git_target, allow_timeout_discrepancy, cone_receipt=git_receipt, cwd=git_again)
assert code == 0 and events[-1]["type"] == "outputs" and (git_again / git_input).is_file(), (events, log)

empty_source = Path("src/EmptyScript.sml")
empty_source.write_text('val _ = Theory.new_theory "Empty";\n')
empty = load_plan(subprocess.check_output([*base, "plan", "--json", "EmptyTheory"]))["nodes"][-1]
empty_cone = emitted_cone(run_full(empty, "--write-cone-index", str(work / "empty-cones")))
empty_source.write_text("")
empty = load_plan(subprocess.check_output([*base, "plan", "--json", "EmptyTheory"]))["nodes"][-1]
code, events, log = run_saved(empty, cone_receipt=empty_cone, cwd=Path.cwd())
assert code == 1, (events, log)
assert events[-2]["type"] == "verdict" and not events[-2]["ok"] and events[-2]["failure"] == "proof", events
assert events[-1]["type"] == "failed" and events[-1]["kind"] == "proof", events
assert all("no current theory" in e["detail"] for e in events[-2:]), events

PY
