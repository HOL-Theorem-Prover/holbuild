#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp" "$?"' EXIT
write_simple_project "$tmp/project" plan-base-slice
link_hol_toolchain_cache "$tmp/cache"
cd "$tmp/project"
cat >> holproject.toml <<'TOML'
roots = ["LeftTheory", "RightTheory"]
TOML
write_action_theorem "$PWD" Middle Parent middle_true 'simp[]'
write_action_theorem "$PWD" Left Middle left_true 'simp[]'
write_action_theorem "$PWD" Right Parent right_true 'simp[]'
mkdir data
printf '%s\n' value > data/input
cat > src/LocalLib.sig <<'SML'
signature LocalLib = sig val value : bool end
SML
cat > src/LocalLib.sml <<'SML'
structure LocalLib :> LocalLib = struct val value = true end
SML
cat > src/ParentScript.sml <<'SML'
Theory Parent
Ancestors bool
Libs LocalLib

fun holbuild_extra_deps (_ : string list) = ();
val _ = holbuild_extra_deps ["../data/input"];
fun holbuild_extra_outputs (_ : string list) = ();
val _ = holbuild_extra_outputs [];
val true = LocalLib.value;
val _ = Option.map;

Theorem parent_true: T
Proof
  simp[]
QED
SML

holdir=$("$HOLBUILD_BIN" --cache-dir "$tmp/cache" buildhol)
HOLBUILD_PLAN_RECORD=off HOLBUILD_PIPELINE=on python3 - "$HOLBUILD_BIN" "$tmp" "$holdir" <<'PY'
import hashlib
import json
from machine_plan import load_plan
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

binary, tmp, holdir = sys.argv[1:]
work = Path(tmp)
cache = work / "cache"
cmd = [binary, "--cache-dir", str(cache)]
flags = ["--skip-checkpoints", "--goal-differences"]
planner = [*cmd, "plan", "--json", *flags]
base_path = work / "base.json"
descriptor = work / "descriptor"
project = Path.cwd()

def cli(args, *, cwd=project, expected=0, env=None, input_text=None):
    run = subprocess.run(
        args, cwd=cwd, capture_output=True, text=True, timeout=120, env=env, input=input_text,
    )
    assert run.returncode == expected, (args, run.returncode, run.stdout, run.stderr)
    return run.stdout

def plan(*targets, source_dir=None, env=None):
    args = [*planner, *targets] if source_dir is None else [
        *cmd, "--source-dir", str(source_dir), "plan", "--json", *flags, *targets,
    ]
    return load_plan(cli(args, env=env))

def slice_for(base, changes):
    changed = {change["path"] for change in changes}
    records = {record["key"]: record for record in base["records"]}
    dirty = set()
    deps_dirty = set()
    for key, record in records.items():
        if any(parent in dirty for parent in record["edges"]):
            deps_dirty.add(key)
            dirty.add(key)
        if record["facts"] and record["facts"]["file"]["path"] in changed:
            dirty.add(key)

    nodes = [node for node in base["nodes"] if node["key"] in dirty]
    boundary = {}
    libraries = set()
    def add_ancestors(key):
        if key in boundary and "edges" in boundary[key]:
            return
        record = records[key]
        if key not in dirty:
            boundary[key] = {name: record[name] for name in ("key", "input_key", "edges")}
        for parent in record["edges"]:
            add_ancestors(parent)

    for key in dirty:
        for parent in records[key]["edges"]:
            if parent not in dirty:
                boundary[parent] = {name: records[parent][name] for name in ("key", "input_key")}
    for node in nodes:
        libraries.update(node["libraries"])
        if node["key"] in deps_dirty:
            for parent in records[node["key"]]["edges"]:
                add_ancestors(parent)

    dirty_rows = [record for key, record in records.items() if key in dirty]
    boundary_rows = list(boundary.values())
    source_index = {row["key"]: index for index, row in enumerate(boundary_rows + dirty_rows)}
    for row in boundary_rows:
        if "edges" in row:
            row["edges"] = [source_index[key] for key in row["edges"]]

    return dict(
        api_version=base["api_version"], minimum_version=base["minimum_version"], request=base["request"],
        toolchain=base["toolchain"], changes=changes, nodes=nodes,
        load_index_key=base["load_index_key"], plan_deps_key=base["plan_deps_key"],
        pipeline_switch=base["pipeline_switch"],
        slice_compatible=base["slice_compatible"],
        config_environment=base["config_environment"],
        records=dirty_rows,
        boundary=boundary_rows,
        libraries=[{name: records[key][name] for name in ("key", "self_input_key")} for key in libraries - dirty],
        guards=[guard for guard in base["guards"] if guard["path"] in changed],
        entry_sources=[row for row in base["entry_sources"] if row["file"]["path"] in changed],
    )

def incremental(base, changes, *targets, env=None, ensure_ascii=True, stdin=False, table_flags=()):
    sparse = project / "sparse"
    sparse.mkdir(exist_ok=True)
    base_slice = slice_for(base, changes)
    payload = json.dumps(base_slice, ensure_ascii=ensure_ascii)
    base_path.write_text(payload, encoding="utf-8")
    paths = []
    for change in changes:
        path = Path(change["path"])
        if not path.is_absolute() and (path.is_symlink() or path.is_file()):
            dest = sparse / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            if path.is_symlink():
                dest.symlink_to(path.resolve())
            else:
                dest.write_bytes(path.read_bytes())
            paths.append(dest)
    try:
        path = "/dev/stdin" if stdin else str(base_path)
        result = cli(
            [*planner, "--base-slice", path, *table_flags, *targets], cwd=sparse, env=env,
            input_text=payload if stdin else None,
        )
        return json.loads(result), base_slice
    finally:
        for path in paths:
            path.unlink()

def edited(*paths):
    return [dict(path=path, kind="modified") for path in paths]

def by_name(document):
    return {node["id"]: node for node in document["nodes"]}

def artifact_bytes(name):
    return {p.relative_to(project): p.read_bytes()
            for p in (project / ".holbuild" / "obj").rglob(f"{name}.*")}

def execute(node, expected):
    descriptor.write_text(node["descriptor"])
    manifest = cache / "actions" / node["input_key"] / "manifest"
    manifest.unlink(missing_ok=True)
    script = Path(node["stem"]).with_name(node["id"].removesuffix("Theory") + "Script.uo")
    script.unlink(missing_ok=True)
    lines = cli([*cmd, "run-theory", "--event-fd", "1", "--descriptor", str(descriptor),
                 "--force=theory", *flags], expected=expected)
    events = [json.loads(line) for line in lines.splitlines()]
    event = events[-1]
    if expected == 0:
        assert event["type"] == "outputs" and event["input_key"] == node["input_key"], event
        outputs = artifact_bytes(node["id"])
        outputs[script] = script.read_bytes()
        assert {path.suffix for path in outputs} >= {".dat", ".sml", ".sig", ".uo", ".ui"}, outputs.keys()
        return manifest.read_bytes(), outputs, event["cutoff"]
    assert event["type"] == "failed" and not manifest.exists(), event
    verdicts = [row for row in events if row["type"] == "verdict"]
    assert len(verdicts) == 1 and not verdicts[0]["ok"], verdicts
    return event["kind"], tuple(verdicts[0][field] for field in ("ok", "failure", "detail"))

def compare(edits, expected_nodes, run_targets, *, failing=False, leaf_only=False):
    original = {path: Path(path).read_text() for path in edits}
    try:
        for path, transform in edits.items():
            new = transform(original[path])
            assert new != original[path]
            Path(path).write_text(new)
        delta, sliced = incremental(base, edited(*edits))
        cold = plan()
        assert delta["type"] == "delta", delta
        assert by_name(delta).keys() == set(expected_nodes), by_name(delta).keys()
        if leaf_only:
            assert all("edges" not in row for row in sliced["boundary"]), sliced["boundary"]
            for name, node in by_name(delta).items():
                assert node["deps_key"] == by_name(base)[name]["deps_key"]
        for name, node in by_name(delta).items():
            assert node == by_name(cold)[name], name
        assert [row["key"] for row in delta["records"]] == [row["key"] for row in sliced["records"]]
        all_cold_records = {row["key"]: row for row in cold["records"]}
        for row in delta["records"]:
            assert row == all_cold_records[row["key"]], row["key"]
        for target, node in by_name(base).items():
            if target not in expected_nodes:
                assert node == by_name(cold)[target], target
        cli([*cmd, "build", "--skip-checkpoints", "MiddleTheory"])
        for name in run_targets:
            expected = 1 if failing else 0
            assert execute(by_name(delta)[name], expected) == execute(by_name(cold)[name], expected), name
    finally:
        for path, text in original.items():
            Path(path).write_text(text)

base = plan()
assert {row["kind"] for row in base["records"]} == {"theory", "sml", "sig"}
assert len(base["records"]) == 6 and base["load_index"]["modules"]
assert by_name(base)["MiddleTheory"]["pipeline"]
left, right = "src/LeftScript.sml", "src/RightScript.sml"
parent, middle = "src/ParentScript.sml", "src/MiddleScript.sml"
lib, sig = "src/LocalLib.sml", "src/LocalLib.sig"
def comment(text):
    return text + "\n(* Source changed. *)\n"



def check_cumulative_dependencies():
    output = work / "plan-deps"
    index_output = work / "load-index"
    original_lib = Path(lib).read_text()
    original_left = Path(left).read_text()
    first = work / "first.delta"
    cumulative = work / "cumulative.delta"
    all_at_once = work / "one.delta"
    try:
        Path(left).write_text(original_left + '\nval _ = Theory.add_ML_dependency "LocalLib";\n')
        full = load_plan(cli([*planner, "--plan-deps-out", str(output), "--load-index-out", str(index_output)]))
        for path, key in [(output, "plan_deps_key"), (index_output, "load_index_key")]:
            assert hashlib.sha256(path.read_bytes()).hexdigest() == full[key]
        assert (cache / "hol-toolchains" / full["toolchain"]["install_key"] / "hol").is_dir()

        Path(lib).write_text(comment(original_lib))
        delta, _ = incremental(full, edited(lib), table_flags=("--plan-deps-delta-out", str(first)))
        for key in ("plan_deps_key", "load_index_key"):
            assert delta[key] == full[key]
        updated = {record["key"]: record for record in delta["records"]}
        base_nodes = {node["key"]: node for node in delta["nodes"]}
        intermediate = dict(
            full,
            records=[updated.get(row["key"], row) for row in full["records"]],
            nodes=[base_nodes.get(node["key"], node) for node in full["nodes"]],
        )
        Path(left).write_text(original_left + '\nval _ = Theory.add_ML_dependency "Local\\\n  \\Lib2";\n')
        second, _ = incremental(
            intermediate, edited(left),
            table_flags=("--plan-deps-delta-out", str(cumulative), "--base-plan-deps-delta", str(first)),
        )
        assert second["type"] == "delta"
        together, _ = incremental(
            full, edited(lib, left), table_flags=("--plan-deps-delta-out", str(all_at_once)),
        )
        assert together["type"] == "delta"
        assert cumulative.read_bytes() == all_at_once.read_bytes()
    finally:
        Path(lib).write_text(original_lib)
        Path(left).write_text(original_left)

check_cumulative_dependencies()

def check_non_utf8_input():
    script = Path(parent)
    original = script.read_text()
    path = b"data/caf\xe9"
    with open(path, "wb") as stream:
        stream.write(b"input\n")
    try:
        script.write_text(original.replace("../data/input", "../data"))
        cold = plan()
        assert not cold["slice_compatible"]
        script.write_text(comment(script.read_text()))
        result, _ = incremental(cold, edited(parent))
        assert result == dict(api_version=3, type="fallback", reason="non_utf8_plan", path=None), result.get("type")
    finally:
        os.unlink(path)
        script.write_text(original)


check_non_utf8_input()

def check_del_input():
    script = Path(parent)
    original = script.read_text()
    paths = [Path("data/z\x7f"), Path("data/a")]
    try:
        for path in paths:
            path.write_text("input\n")
        script.write_text(original.replace("../data/input", "../data"))
        raw = cli(planner)
        assert "\x7f" not in raw and r"\u007f" in raw
        cold = load_plan(raw)
        assert cold["slice_compatible"]
        row = next(row for row in cold["records"] if row["key"] == by_name(cold)["ParentTheory"]["key"])
        assert [entry["path"] for entry in row["extra_inputs"]] == ["data/a", "data/input", "data/z\x7f"]
        script.write_text(comment(script.read_text()))
        updated = plan()
        records = {row["key"]: row for row in updated["records"]}
        for ensure_ascii, stdin in ((True, False), (False, False), (False, True)):
            result, sliced = incremental(cold, edited(parent), ensure_ascii=ensure_ascii, stdin=stdin)
            assert ("\x7f" in base_path.read_text(encoding="utf-8")) == (not ensure_ascii)
            assert result["type"] == "delta", result
            assert by_name(result) == by_name(updated)
            assert result["records"] == [records[row["key"]] for row in sliced["records"]]
    finally:
        for path in paths:
            path.unlink()
        script.write_text(original)


def check_generated_input_alias(variant, directory):
    manifest = Path("holproject.toml")
    original_manifest = manifest.read_text()
    parent_source, middle_source = Path(parent), Path(middle)
    original_parent, original_middle = parent_source.read_text(), middle_source.read_text()
    files = directory / "files"
    files.mkdir()
    generated = files / "generated"
    alias = directory / "alias"
    seed = directory / "seed"
    declared_output = generated
    old_content, new_content = "old\n", "new\n"
    parent_input = None
    if variant == "source_alias":
        old_content, new_content = original_parent, comment(original_parent)
        manifest.write_text(original_manifest.replace('members = ["src"]', f'members = ["src", "{parent}"]'))
        parent_source.unlink()
        parent_source.symlink_to(Path("..") / generated)
    elif variant == "inventory_alias":
        manifest.write_text(original_manifest.replace('roots = ["LeftTheory", "RightTheory"]\n', ""))
        generated = Path("src/AliasAddedScript.sml")
        alias.symlink_to("../../src", target_is_directory=True)
        declared_output = alias / generated.name
        new_content = original_parent.replace("Theory Parent", "Theory AliasAdded")
    elif variant == "unmatched_directory":
        generated = files / "new" / "generated"
        declared_output = generated
        (directory / "unchanged.txt").write_text("matched input\n")
        with manifest.open("a") as stream:
            for theory in ("ParentTheory", "MiddleTheory"):
                stream.write(f'\n[actions.{theory}]\nextra_deps = ["{directory}/*.txt"]\n')
    elif variant == "directory_alias":
        (files / "other").write_text("unchanged\n")
        alias.symlink_to(files.name, target_is_directory=True)
        parent_input = alias
    else:
        alias.symlink_to(generated.relative_to(directory))
        if variant == "read_alias":
            parent_input = alias
        else:
            parent_input, declared_output = generated, alias
    if variant not in ("directory_alias", "inventory_alias", "unmatched_directory"):
        generated.write_text(old_content)
    seed.write_text(new_content)
    try:
        with manifest.open("a") as stream:
            stream.write(f"""
[[generate]]
name = "{variant}"
command = {json.dumps(["cp", str(seed), str(declared_output)])}
inputs = {json.dumps([str(seed)])}
outputs = {json.dumps([str(declared_output)])}
""")
        if parent_input is not None:
            parent_source.write_text(original_parent.replace("../data/input", str(Path("..") / parent_input)))
        middle_source.write_text(original_middle.replace(
            "Theorem middle_true:",
            'fun holbuild_extra_deps (_ : string list) = ();\n'
            f'val _ = holbuild_extra_deps ["../{declared_output}"];\nTheorem middle_true:',
        ))
        result = subprocess.run(planner, capture_output=True, text=True, timeout=120)
        assert generated.read_text() == new_content, (variant, result.returncode, result.stderr)
        if variant == "unmatched_directory":
            assert result.returncode == 0, (variant, result.returncode, result.stderr)
            assert load_plan(result.stdout) == plan()
            return
        problem = "source inventory changed" if variant == "inventory_alias" else "plan read different versions of"
        assert result.returncode == 4 and not result.stdout and problem in result.stderr, (
            variant, result.returncode, result.stderr,
        )
        stable = plan()
        assert stable["type"] == "plan"
        if variant == "inventory_alias":
            assert "AliasAddedTheory" in by_name(stable)
    finally:
        if variant == "inventory_alias":
            generated.unlink(missing_ok=True)
        if parent_source.is_symlink():
            parent_source.unlink()
        parent_source.write_text(original_parent)
        middle_source.write_text(original_middle)
        manifest.write_text(original_manifest)


for variant in ("read_alias", "write_alias", "directory_alias", "source_alias", "inventory_alias", "unmatched_directory"):
    with TemporaryDirectory(dir="data") as directory:
        check_generated_input_alias(variant, Path(os.path.relpath(directory)))
check_del_input()

def check_override_environment():
    manifest = Path("holproject.toml")
    original_manifest = manifest.read_text()
    config = Path(".holconfig.toml")
    parent_file = Path(parent)
    original_parent = parent_file.read_text()
    shim = Path("shims/leaf.toml")
    shim.parent.mkdir()
    shim.write_text("""[project]
name = "leafshim"
[build]
members = ["src"]

[[generate]]
name = "unused"
command = ["false"]
inputs = ["loop"]
outputs = ["unused.txt"]
""")
    roots = []
    for value in ("true", "false"):
        root = work / ("override-" + value)
        (root / "src").mkdir(parents=True)
        (root / "shim" / "src").mkdir(parents=True)
        (root / "shim" / "loop").symlink_to("loop")
        (root / "holbuild.toml").write_text('[project]\nname = "leaf"\n[build]\nmembers = ["src"]\n')
        (root / "src" / "BoundLib.sml").write_text(f"structure BoundLib = struct val value = {value} end\n")
        (root / "shim" / "src" / "Aux.sml").write_text("structure Aux = struct end\n")
        roots.append({**os.environ, "PLAN_TEST_LEAF_OVERRIDE": str(root)})
    try:
        manifest.write_text(original_manifest + """
[dependencies.leaf]
git = "https://example.invalid/leaf.git"
rev = "1111111111111111111111111111111111111111"

[dependencies.leafshim]
from = "leaf"
path = "shim"
manifest = "shims/leaf.toml"
""")
        config.write_text('[overrides.leaf]\npath = "$PLAN_TEST_LEAF_OVERRIDE"\n')
        parent_file.write_text(original_parent.replace("Libs LocalLib", "Libs LocalLib BoundLib"))
        cold = plan(env=roots[0])
        assert cold["config_environment"]["names"] == ["PLAN_TEST_LEAF_OVERRIDE"]
        other = plan(env=roots[1])
        assert by_name(cold)["LeftTheory"]["input_key"] != by_name(other)["LeftTheory"]["input_key"]
        result, _ = incremental(cold, edited(left), env=roots[1])
        assert result == dict(api_version=3, type="fallback", reason="config_changed", path=None), result.get("type")
        result, _ = incremental(cold, edited(left), env=os.environ)
        assert result == dict(api_version=3, type="fallback", reason="config_changed", path=None), result.get("type")
        result, _ = incremental(cold, edited(str(shim)), env=roots[0])
        assert result == dict(api_version=3, type="fallback", reason="manifest_changed", path=str(shim)), result
        generator_input = str(Path(roots[0]["PLAN_TEST_LEAF_OVERRIDE"]) / "shim" / "loop")
        result, _ = incremental(cold, edited(generator_input), env=roots[0])
        assert result == dict(api_version=3, type="fallback", reason="generator_changed", path=generator_input), result
    finally:
        config.unlink()
        shim.unlink()
        manifest.write_text(original_manifest)
        parent_file.write_text(original_parent)


check_override_environment()

# Only the nested snapshot has the edited source. The enclosing checkout
# still has its original bytes.
nested = project / "nested"
(nested / "src").mkdir(parents=True)
(nested / left).write_text(comment(Path(left).read_text()))
base_path.write_text(json.dumps(slice_for(base, edited(left))))
for args, cwd in (
    (planner, nested),
    ([*cmd, "--source-dir", str(nested), "plan", "--json", *flags], work),
):
    result = json.loads(cli([*args, "--base-slice", str(base_path)], cwd=cwd))
    assert result["type"] == "delta", result
    assert by_name(result)["LeftTheory"]["input_key"] != by_name(base)["LeftTheory"]["input_key"]

compare({left: comment}, ["LeftTheory"], ["LeftTheory"], leaf_only=True)
compare({left: lambda text: text.replace("simp[]", "NO_TAC")},
        ["LeftTheory"], ["LeftTheory"], failing=True, leaf_only=True)
compare({left: comment, right: comment}, ["LeftTheory", "RightTheory"], ["LeftTheory", "RightTheory"], leaf_only=True)
compare({middle: comment, left: comment}, ["MiddleTheory", "LeftTheory"], ["LeftTheory"])
for path in (parent, lib, sig):
    compare({path: comment}, ["ParentTheory", "MiddleTheory", "LeftTheory", "RightTheory"], ["LeftTheory"])

def structural(path, edit):
    old = Path(path).read_text()
    try:
        new = edit(old)
        assert old != new
        Path(path).write_text(new)
        result, _ = incremental(base, edited(path))
        assert result == dict(api_version=3, type="fallback", reason="dependency_facts_changed", path=path), (path, result["type"])
    finally:
        Path(path).write_text(old)

structural(parent, lambda text: text.replace("Ancestors bool", "Ancestors bool list"))
structural(parent, lambda text: text.replace("Ancestors bool\n", ""))
structural(parent, lambda text: text.replace("Libs LocalLib", "Libs LocalLib listLib"))
structural(parent, lambda text: text.replace("Libs LocalLib\n", ""))
structural(parent, lambda text: text.replace("val _ = Option.map;", "val _ = List.map;"))
structural(parent, lambda text: text.replace("val _ = Option.map;\n", ""))
structural(parent, lambda text: text.replace("../data/input", "../data/other"))
structural(parent, lambda text: text.replace('holbuild_extra_outputs [];', 'holbuild_extra_outputs [""];'))

for path, kind, reason in (
    ("src/Added.sml", "added", "file_added"),
    (left, "deleted", "file_deleted"),
    ("holproject.toml", "modified", "manifest_changed"),
    ("holbuild.toml", "modified", "manifest_changed"),
    (".holconfig.toml", "modified", "config_changed"),
    ("data/input", "modified", "extra_input_changed"),
):
    result, _ = incremental(base, [dict(path=path, kind=kind)])
    assert result == dict(api_version=3, type="fallback", reason=reason, path=path), result

pipeline_off = {**os.environ, "HOLBUILD_PIPELINE": "off"}
result, _ = incremental(base, edited(left), env=pipeline_off)
assert result == dict(api_version=3, type="fallback", reason="pipeline_changed", path=None), result

source = Path(left)
original = source.read_bytes()
linked = work / "linked.sml"
linked.write_bytes(original)
source.unlink()
source.symlink_to(linked)
try:
    result, _ = incremental(base, edited(left))
    assert result == dict(api_version=3, type="fallback", reason="file_kind_changed", path=left), result
finally:
    source.unlink()
    source.write_bytes(original)

extra = Path("data/input")
original_extra = extra.read_bytes()
source = Path(lib)
original = source.read_text()
extra.unlink()
extra.symlink_to(source.resolve())
try:
    alias = work / "source-root"
    alias.symlink_to(project, target_is_directory=True)
    for source_dir in (None, alias):
        symlink_base = plan(source_dir=source_dir)
        source.write_text(comment(original))
        result, _ = incremental(symlink_base, edited(lib))
        assert result == dict(api_version=3, type="fallback", reason="extra_input_changed", path=lib), result.get("type")
        source.write_text(original)

    external = work / "external-input"
    external.write_bytes(original_extra)
    extra.unlink()
    extra.symlink_to(external)
    external_base = plan()
    external.write_bytes(b"changed")
    result, _ = incremental(external_base, edited(str(external)))
    assert result == dict(api_version=3, type="fallback", reason="extra_input_changed", path=str(external)), result
    result, _ = incremental(external_base, edited(str(linked)))
    assert result == dict(api_version=3, type="fallback", reason="external_path_changed", path=str(linked)), result
finally:
    source.write_text(original)
    extra.unlink()
    extra.write_bytes(original_extra)

source = Path(left)
original = source.read_text()
try:
    source.write_text(comment(original))
    base_path.write_text(json.dumps(slice_for(base, edited(left))))
    args = [*cmd, "--source-dir", str(project), "plan", "--json", *flags, "--base-slice", str(base_path)]
    result = json.loads(cli(args, cwd=project / "src"))
    assert result["type"] == "delta", result
    assert by_name(result)["LeftTheory"] == by_name(plan())["LeftTheory"]
finally:
    source.write_text(original)

# Explicit members can be symlinks and have independent source records.
manifest = Path("holproject.toml")
original_manifest = manifest.read_text()
parent_file = Path(parent)
original_parent = parent_file.read_text()
compat = Path("Compat.sml")
compat.symlink_to(Path(lib))
try:
    manifest.write_text(original_manifest.replace('members = ["src"]', 'members = ["src", "Compat.sml"]'))
    parent_file.write_text(original_parent.replace("Libs LocalLib", "Libs LocalLib Compat"))
    compat_base = plan()
    assert any(row["facts"] and row["facts"]["file"]["path"] == str(compat) for row in compat_base["records"])
    result, _ = incremental(compat_base, edited(lib))
    assert result == dict(api_version=3, type="fallback", reason="source_alias_changed", path=lib), result.get("type")
finally:
    compat.unlink()
    manifest.write_text(original_manifest)
    parent_file.write_text(original_parent)

# A changed file supplied through a directory link must never read another checkout.
staged_link = project / "linked-snapshot"
staged_link.mkdir()
(staged_link / "src").symlink_to(project / "src", target_is_directory=True)
base_path.write_text(json.dumps(slice_for(base, edited(left))))
result = json.loads(cli([*planner, "--base-slice", str(base_path)], cwd=staged_link))
assert result == dict(api_version=3, type="fallback", reason="file_kind_changed", path=left), result

for field in ("exact_key", "analysis_key"):
    stale_toolchain = dict(base, toolchain=dict(base["toolchain"], **{field: "0" * 64}))
    result, _ = incremental(stale_toolchain, edited(left))
    assert result == dict(api_version=3, type="fallback", reason="toolchain_changed", path=None), result

payload = json.dumps(slice_for(base, []))
base_path.write_text(payload + "\r\n\t ")
assert json.loads(cli([*planner, "--base-slice", str(base_path)]))["type"] == "delta"
for suffix in ("\n{}", "\f", "\v"):
    base_path.write_text(payload + suffix)
    rejected = subprocess.run([*planner, "--base-slice", str(base_path)], capture_output=True, text=True, timeout=120)
    assert rejected.returncode == 4 and not rejected.stdout and "unexpected text after base slice" in rejected.stderr, (
        repr(suffix), rejected,
    )

with Path("holproject.toml").open("a") as manifest:
    manifest.write("\n[build.root_tactic_timeouts]\nLeftTheory = 0.1\n")
budget = plan("ParentTheory")
before = by_name(budget)["ParentTheory"]
assert before["reuse"]["proof_timeout"] == 0.1
middle_source = Path(middle)
original_middle = middle_source.read_text()
try:
    middle_source.write_text(comment(original_middle))
    result, _ = incremental(budget, edited(middle), "ParentTheory")
    expected = [row for row in plan("ParentTheory")["entry_sources"] if row["file"]["path"] == middle]
    assert result["type"] == "delta" and not result["records"] and not result["nodes"], result
    assert len(expected) == 1 and result["entry_sources"] == expected, result
    previous = next(row for row in budget["entry_sources"] if row["file"]["path"] == middle)
    assert expected[0]["file"]["sha256"] != previous["file"]["sha256"]
finally:
    middle_source.write_text(original_middle)

Path(middle).write_text("Theory Middle\nAncestors bool\n")
result, sliced = incremental(budget, edited(middle), "ParentTheory")
assert not sliced["records"] and len(sliced["entry_sources"]) == 1
after = by_name(plan("ParentTheory"))["ParentTheory"]
assert before["input_key"] == after["input_key"]
assert after["reuse"]["proof_timeout"] == 2.5
assert result == dict(api_version=3, type="fallback", reason="dependency_facts_changed", path=middle), result

# Theory rows are rendered in batches of 256.  A theory in a later batch gets the
# row a plan of it alone gives, however its ancestors spread over the batches.
wide = work / "wide"
(wide / "src").mkdir(parents=True)
(wide / "holproject.toml").write_text(original_manifest.split("roots =")[0].replace('["src"]', '["src", "linked"]'))
(wide / "src/WideLib.sml").write_text("structure WideLib = struct val _ = T0Theory.T0_def end\n")
for i in range(300):
    parents = sorted({f"T{i // 2}", f"T{i // 3}"}) if i > 1 else ["bool"]
    libs = "Libs WideLib\n" if i in (2, 3) else ""
    (wide / f"src/T{i}Script.sml").write_text(f"Theory T{i}\nAncestors {' '.join(parents)}\n{libs}")
# A linked member is named by the HOL file it resolves to.
(wide / "linked").symlink_to(Path(holdir) / "examples/finite-test-set", target_is_directory=True)


def wide_plan(*args):
    return load_plan(cli([*planner, *args], cwd=wide))


def wide_nodes(*targets):
    return by_name(wide_plan(*targets))


def closure_facts(node):
    names = ("input_key", "self_key", "deps_key", "libraries", "preload_order_lines")
    keys = [line for line in node["descriptor"].splitlines() if line.startswith("K\x01")]
    return [node[name] for name in names], keys


plan = wide_plan()
nodes = by_name(plan)
index = plan["load_index"]
modules, owners = dict(index["modules"]), [row for _, row in index["owners"]]
for i in range(300):
    assert f"\x01src/T{i}Script.sml\x01" in "".join(owners) and f"T{i}Theory" in modules, i
index_file = work / "wide-index"
written = wide_plan("--load-index-out", str(index_file))
assert written["load_index"] is None
assert written["load_index_key"] == index["key"] == hashlib.sha256(index_file.read_bytes()).hexdigest()
assert "\x01$HOLDIR/examples/finite-test-set/finite_test_setScript.sml\x01" in nodes["finite_test_setTheory"]["descriptor"]
for name in list(nodes)[256::20]:
    assert nodes[name]["libraries"] and closure_facts(nodes[name]) == closure_facts(wide_nodes(name)[name]), name
PY
