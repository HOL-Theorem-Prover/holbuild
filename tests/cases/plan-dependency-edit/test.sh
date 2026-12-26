#!/usr/bin/env bash
# An edit planned as a delta gives the plan and the dependency table of a full plan.
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp" "$?"' EXIT
write_simple_project "$tmp/project" plan-dependency-edit
link_hol_toolchain_cache "$tmp/cache"
"$HOLBUILD_BIN" --cache-dir "$tmp/cache" --source-dir "$tmp/project" buildhol > "$tmp/holdir"

mkdir "$tmp/remote"
printf '[project]\nname = "remote"\n[build]\nmembers = ["."]\n' > "$tmp/remote/holproject.toml"
printf 'Theory Far\nAncestors bool\n' > "$tmp/remote/FarScript.sml"
printf 'Theory Farther\nAncestors Far\n' > "$tmp/remote/FartherScript.sml"
remote_rev=$(init_git_repo "$tmp/remote")

# A pinned package with a theory in the project that uses it, and one with a theory that its own build replaces.
mkdir "$tmp/linking" "$tmp/replacing"
printf '[project]\nname = "linking"\n[build]\nmembers = ["LinkedScript.sml"]\n' > "$tmp/linking/holproject.toml"
ln -s "$tmp/linked/project/data/linked" "$tmp/linking/LinkedScript.sml"
linking_rev=$(init_git_repo "$tmp/linking")
printf '[project]\nname = "replacing"\n[build]\nmembers = ["."]\n' > "$tmp/replacing/holproject.toml"
printf 'Theory Replaced\nAncestors bool\n' > "$tmp/replacing/ReplacedScript.sml"
cat > "$tmp/replacing/MakerScript.sml" <<'SML'
Theory Maker
Ancestors bool
fun holbuild_extra_outputs (_ : string list) = ();
val _ = holbuild_extra_outputs ["ReplacedScript.sml"];
val out = TextIO.openOut "ReplacedScript.sml";
val _ = TextIO.output (out, "Theory Replaced\nAncestors bool\n(* built *)\n");
val _ = TextIO.closeOut out;
SML
replacing_rev=$(init_git_repo "$tmp/replacing")

HOLBUILD_PLAN_RECORD=off HOLBUILD_PIPELINE=on python3 - "$HOLBUILD_BIN" "$tmp" "$remote_rev" "$linking_rev" "$replacing_rev" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import json
from machine_plan import load_plan, patched, run_cli, slice_for, staged, table_rows
import os
from pathlib import Path
import random
import sys

binary, tmp, remote_rev, linking_rev, replacing_rev = sys.argv[1:]
work = Path(tmp)
cmd = [binary, "--cache-dir", str(work / "cache")]
manifest = (work / "project/holproject.toml").read_text()
ROOTS = 'roots = ["TopTheory", "SideTheory"]\n'
LEFT, MIDDLE, TOP, SIDE = (f"src/{name}Script.sml" for name in ("Left", "Middle", "Top", "Side"))


def script(name, ancestors=(), libs=(), body=""):
    text = f"Theory {name}\nAncestors {' '.join(ancestors or ['bool'])}\n"
    return text + (f"Libs {' '.join(libs)}\n" if libs else "") + body


def library(name, body=""):
    return {f"src/{name}.sig": f"signature {name} = sig end\n",
            f"src/{name}.sml": f"structure {name} :> {name} = struct {body} end\n"}


def extra(kind, path):
    return f"fun {kind} (_ : string list) = ();\nval _ = {kind} [{json.dumps(path)}];\n"


FILES = {
    "holproject.toml": manifest + ROOTS,
    "data/input": "input\n",
    LEFT: script("Left"),
    MIDDLE: script("Middle", ["Left"], ["Tool"]),
    TOP: script("Top", ["Middle"]),
    SIDE: script("Side"),
    # In no plan until an edit names them.
    "src/OneScript.sml": script("One", ["Two", "Three"], ["Helper"]),
    "src/TwoScript.sml": script("Two"),
    "src/ThreeScript.sml": script("Three", ["Two", "string"]),
    "src/ReadsScript.sml": script("Reads", body=extra("holbuild_extra_deps", "../data/input")),
    "src/WritesScript.sml": script("Writes", body=extra("holbuild_extra_outputs", "written")),
    **library("Tool"), **library("Helper", "open Shared"), **library("Shared"),
}


overridden = {
    "holproject.toml": manifest + ROOTS + f'\n[dependencies.near]\ngit = "https://example.invalid/near.git"\nrev = "{"1" * 40}"\n',
    ".holconfig.toml": '[overrides.near]\npath = "near"\n',
    "near/holproject.toml": '[project]\nname = "near"\n[build]\nmembers = ["."]\n',
}


class Project:
    """A project and its last plan: a full one, then what each delta made of it."""
    def __init__(self, name, files=None, targets=(), flags=("--skip-checkpoints",)):
        self.dir = work / name
        self.root, self.sparse, self.cwd = self.dir / "project", self.dir / "sparse", self.dir / "sparse"
        self.sparse.mkdir(parents=True)
        self.targets, self.flags = targets, flags
        self.overlay, self.staged = None, ["holproject.toml"]
        for path, text in {**FILES, **(files or {})}.items():
            self.write(path, text)

    def write(self, path, text):
        (self.root / path).parent.mkdir(parents=True, exist_ok=True)
        (self.root / path).write_text(text)

    def planner(self, *flags):
        return [*cmd, "plan", "--json", *self.flags, *map(str, flags), *self.targets]

    def run(self, args, project, cwd):
        env = os.environ | ({} if cwd == project else {"HOLBUILD_SOURCE_DIR": str(project)})
        return run_cli(args, cwd, env=env)

    def full(self, name, cwd=None):
        table = self.dir / f"{name}.deps"
        args = self.planner("--plan-deps-out", table, "--load-index-out", self.dir / f"{name}.index")
        return load_plan(self.run(args, self.root, cwd or self.root)), table.read_text()

    def start(self, cwd=None):
        self.plan, self.table = self.full("base", cwd)
        return self

    def incremental(self, kinds, sources=(), tables=True):
        """One pass, on the files the coordinator would stage for it."""
        (self.dir / "slice").write_text(json.dumps(
            slice_for(self.plan, [dict(path=path, kind=kind) for path, kind in kinds.items()], sources)))
        flags = ["--base-slice", self.dir / "slice", "--plan-deps-delta-out", self.dir / "delta"]
        if self.overlay is not None:
            (self.dir / "overlay").write_text(self.overlay)
            flags += ["--base-plan-deps-delta", self.dir / "overlay"]
        if tables:
            flags += ["--base-plan-deps", self.dir / "base.deps", "--base-load-index", self.dir / "base.index"]
        with staged(self.root, self.sparse, [*kinds, *sources, *(self.staged if tables else [])]):
            return json.loads(self.run(self.planner(*flags), self.sparse, self.cwd))

    def edit(self, edits):
        """The answer to an edit, and the sources each pass asked for. No text deletes the file."""
        kinds = {}
        for path, text in edits.items():
            file = self.root / path
            kinds[path] = "deleted" if text is None else "modified" if file.exists() else "added"
            if text is None:
                file.unlink()
            else:
                assert kinds[path] == "added" or file.read_text() != text, path
                self.write(path, text)
        first = self.incremental(kinds, tables=False)
        if first["type"] != "fallback" or first["reason"] != "dependency_facts_changed":
            return first, None
        asked = []
        while True:
            answer = self.incremental(kinds, [path for paths in asked for path in paths])
            if answer["type"] != "need_sources":
                return answer, asked
            assert len(asked) < 10
            asked.append(answer["paths"])

    def accept(self, delta, cold, cold_table):
        """Apply DELTA and compare the whole plan and its table with the full ones."""
        assert delta["type"] == "delta", delta
        plan, overlay = patched(self.plan, delta), (self.dir / "delta").read_text()
        for field in ("request", "toolchain", "load_index_key", "roots", "split_libraries", "guards"):
            assert plan[field] == cold[field], field
        for field in ("records", "nodes"):
            assert [row["key"] for row in plan[field]] == [row["key"] for row in cold[field]], field
        # Descriptors keep the key of the table under the overlay.
        for row in cold["nodes"]:
            if row["descriptor"]:
                row["descriptor"] = row["descriptor"].replace(cold["plan_deps_key"], plan["plan_deps_key"])
        for field in ("records", "nodes"):
            for new, old in zip(plan[field], cold[field]):
                assert new == old, (new["key"], [name for name in old if new[name] != old[name]])
        assert table_rows(self.table, overlay) == table_rows(cold_table)
        self.plan, self.overlay = plan, overlay

    def same(self, edits, asked=()):
        delta, sources = self.edit(edits)
        self.accept(delta, *self.full("cold"))
        if asked is not None:
            assert [sorted(paths) for paths in sources or ()] == list(asked), sources
        return self

    def refused(self, edits, reason="dependency_facts_changed"):
        answer, _ = self.edit(edits)
        assert (answer["type"], answer.get("reason")) == ("fallback", reason), answer
        return self


ONE = [["src/OneScript.sml"],
       sorted(["src/TwoScript.sml", "src/ThreeScript.sml", "src/Helper.sig", "src/Helper.sml"]),
       ["src/Shared.sig", "src/Shared.sml"]]


def parents():
    p = Project("parents").start()
    p.same({TOP: script("Top", ["Middle", "Left"])})  # reached already
    p.same({SIDE: script("Side", ["Middle"])})  # in the plan, not reached before
    p.same({TOP: script("Top", ["Middle", "One"])}, ONE)  # new, and brings more
    p.same({MIDDLE: script("Middle", ["Left", "Two"], ["Tool"])})
    p.same({MIDDLE: script("Middle", ["Left", "Two"], ["Tool"], "(* content *)\n")})
    p.same({TOP: script("Top", ["Middle"])})
    p.same({MIDDLE: script("Middle", ["Two"]), SIDE: script("Side")})  # Left and Tool leave the plan
    p.write(LEFT, script("Left", body="(* edited while no root reaches it *)\n"))
    p.same({SIDE: script("Side", ["Left"])}, [[LEFT]])
    p.same({TOP: script("Top"), SIDE: script("Side")})


def pipelined_targets():
    """A target may be pipelined whatever names it, unless its run scans for failures."""
    chain = ("LeftTheory", "MiddleTheory", "TopTheory")
    for name, files, targets, named, flags in (
            ("unnamed", {"holproject.toml": manifest}, (), chain, ()),
            ("roots", {}, (), {"TopTheory"}, ()),
            ("target", {"holproject.toml": manifest}, ("TopTheory",), {"TopTheory"}, ()),
            ("targets", {"holproject.toml": manifest}, chain, chain, ()),
            ("scan", {"holproject.toml": manifest}, (), chain, ("--scan-failures", "5")),
            ("target-scan", {"holproject.toml": manifest}, chain, chain, ("--scan-failures", "5"))):
        p = Project("pipelined-" + name, files, targets, flags=flags).start()
        p.same({TOP: script("Top", ["Middle", "Left"])})
        rows = {row["id"]: row for row in p.plan["nodes"]}
        for theory in chain:
            assert rows[theory]["pipeline"] == (not flags), (name, theory)
            assert rows[theory]["target"] == (theory in named), (name, theory)


def libraries():
    p = Project("libraries").start()
    p.same({TOP: script("Top", ["Middle"], ["Tool"])})
    p.same({SIDE: script("Side", libs=["Helper"])}, [["src/Helper.sig", "src/Helper.sml"], ["src/Shared.sig", "src/Shared.sml"]])
    p.same({"src/Helper.sml": library("Helper")["src/Helper.sml"]})  # drops Shared
    p.same({"src/Tool.sml": library("Tool", "open Helper")["src/Tool.sml"]})
    p.same({"src/Tool.sig": "signature Tool = sig type t = Helper.t end\n",
            "src/Tool.sml": library("Tool", "type t = Helper.t")["src/Tool.sml"]})
    p.same({SIDE: script("Side", libs=["stringLib"])})  # of HOL, new to the plan
    p.same({TOP: script("Top", ["Middle", "string"], ["stringLib"])})
    p.same({SIDE: script("Side", libs=["numLib"])})  # in the HOL base only
    p.same({SIDE: script("Side", body="val _ = List.map; val _ = stringSyntax.mk_char;\n")})
    p.same({SIDE: script("Side"), TOP: script("Top", ["Middle"])})


def unplanned():
    """Edits of files that no root reaches."""
    p = Project("unplanned", targets=["TopTheory"]).start()
    p.same({SIDE: script("Side", ["Two"])})
    p.same({"src/Helper.sml": library("Helper")["src/Helper.sml"], "data/input": "other\n"})
    p.same({"src/TwoScript.sml": script("Two", body=extra("holbuild_extra_outputs", "made"))})
    p.same({"src/TwoScript.sml": script("Two"), LEFT: script("Left", body="(* content *)\n")})
    # One comes into the plan with the edit that needs it, and leaves it again.
    p.same({"src/TwoScript.sml": script("Two", body="(* edited *)\n"), TOP: script("Top", ["Middle", "Two"])}, None)
    p.same({"src/TwoScript.sml": script("Two")})
    p.same({TOP: script("Top", ["Middle"])})
    p.same({"src/TwoScript.sml": script("Two", ["string"])})


def unplanned_refused(name, edits, reason, files=None):
    def check():
        p = Project("unplanned-" + name, files, targets=["TopTheory"]).start()
        assert p.plan["unplanned_edits"]
        p.refused(edits, reason)
    return check


OUTSIDE = {SIDE: script("Side", ["Two"])}
UNPLANNED_REFUSED = [
    unplanned_refused("shadow", OUTSIDE | {"src/new/LeftScript.sml": script("Left")}, "file_added"),
    unplanned_refused("added", {"data/new": "new\n"}, "file_added"),
    unplanned_refused("deleted", {SIDE: None}, "file_deleted"),
    unplanned_refused("manifest", {"holproject.toml": manifest}, "manifest_changed"),
    unplanned_refused("other-manifest", {"near/holproject.toml": "# changed\n"}, "manifest_changed",
                      {"near/holproject.toml": "\n"}),
    unplanned_refused("input", {"data/input": "other\n"}, "extra_input_changed", {TOP: script("Top", ["Middle", "Reads"])}),
    unplanned_refused("own-files", {".holbuild/notes": "other\n"}, "unindexed_file_changed", {".holbuild/notes": "\n"}),
]


def unmarked():
    p = Project("unmarked", targets=["TopTheory"]).start()
    p.plan["unplanned_edits"] = False
    p.refused(OUTSIDE, "unindexed_file_changed")


def unplanned_link():
    p = Project("unplanned-link", targets=["TopTheory"]).start()
    p.write("data/side", script("Side", ["Two"]))
    (p.root / SIDE).unlink()
    (p.root / SIDE).symlink_to("../data/side")
    answer = p.incremental({SIDE: "modified"}, tables=False)
    assert (answer["type"], answer.get("reason")) == ("fallback", "file_kind_changed"), answer


def unplanned_unreadable():
    p = Project("unplanned-unreadable", targets=["TopTheory"]).start()
    (p.root / SIDE).chmod(0)
    if os.access(p.root / SIDE, os.R_OK):
        return  # root reads everything
    (p.dir / "slice").write_text(json.dumps(slice_for(p.plan, [dict(path=SIDE, kind="modified")])))
    answer = json.loads(p.run(p.planner("--base-slice", p.dir / "slice"), p.root, p.root))
    assert (answer["type"], answer.get("reason")) == ("fallback", "file_kind_changed"), answer


def unplanned_artifacts():
    """A command run in a folder of the project keeps its artifacts there."""
    notes = "work/.holbuild/notes"
    p = Project("unplanned-artifacts", {notes: "\n"}, targets=["TopTheory"])
    p.start(cwd=p.root / "work")
    assert p.plan["unplanned_edits"]
    p.refused({notes: "other\n"}, "unindexed_file_changed")


def readable_edits():
    """Packages that can read a file of the project outside the plan."""
    def pinned(name, rev):
        return f'\n[dependencies.{name}]\ngit = "file://{work}/{name}"\nrev = "{rev}"\n'

    def reads(p, edits=OUTSIDE, reason="unindexed_file_changed"):
        p.start()
        assert not p.plan["unplanned_edits"]
        p.refused(edits, reason)

    inside = Project("override-inside", {**overridden, "near/NearScript.sml": script("Near")}, targets=["TopTheory"])
    reads(inside)
    reads(inside, {"near/holproject.toml": overridden["near/holproject.toml"] + "# changed\n"}, "manifest_changed")
    reads(Project("override-outside", with_manifest(pinned("remote", remote_rev)) | {
        ".holconfig.toml": f'[overrides.remote]\npath = "{work}/remote"\n'}, targets=["TopTheory"]))
    reads(Project("linked", with_manifest(pinned("linking", linking_rev)) | {"data/linked": script("Linked")},
                  targets=["TopTheory"]),
          {"data/linked": script("Linked", body=extra("holbuild_extra_outputs", "made"))})
    p = Project("replaced", with_manifest(pinned("replacing", replacing_rev)), targets=["TopTheory"]).start()
    assert p.plan["unplanned_edits"]
    p.run([*cmd, "build", "--skip-checkpoints", "MakerTheory"], p.root, p.root)
    reads(p)


def no_plan():
    p = Project("no-plan", targets=("--context", "hol:bool"))
    plan, _ = p.full("base")
    assert not plan["nodes"] and not plan["unplanned_edits"]


def dropped_input():
    p = Project("dropped-input", {SIDE: script("Side", ["Reads"])}).start()
    assert any(guard["path"] == "data/input" for guard in p.plan["guards"])
    p.refused({SIDE: script("Side")})


def dropped_alias():
    members = manifest.replace('members = ["src"]', 'members = ["src", "links/FarScript.sml"]')
    assert members != manifest
    p = Project("dropped-alias", {"holproject.toml": members + ROOTS, "data/far": script("Far"), SIDE: script("Side", ["Far"])})
    (p.root / "links").mkdir()
    (p.root / "links/FarScript.sml").symlink_to("../data/far")
    p.start()
    assert {guard["path"] for guard in p.plan["guards"] if guard["reason"] == "source_alias_changed"} == {
        "links/FarScript.sml", "data/far"}
    p.same({TOP: script("Top", ["Middle", "Left"])})
    p.refused({SIDE: script("Side")})


def listed_files():
    """A scan finds these modules' files by other rules than those beside them."""
    members = manifest.replace('members = ["src"]', 'members = ["src", "src/ex/Pruned.sml", "lib/Linked.sml", "lib/Linked.sig"]')
    pruned = members.replace("[build]\n", '[build]\nexclude_globs = ["*/ex"]\n')
    assert manifest != members != pruned
    p = Project("listed", {"holproject.toml": pruned + ROOTS, "src/ex/Pruned.sig": "signature Pruned = sig end\n",
                           "src/ex/Pruned.sml": "structure Pruned = struct end\n", "data/linked": "signature Linked = sig end\n",
                           "lib/Linked.sml": "structure Linked = struct end\n"})
    (p.root / "lib/Linked.sig").symlink_to("../data/linked")
    p.start()
    for name in ("Pruned", "Linked"):
        p.refused({TOP: script("Top", ["Middle"], [name])})
        p.write(TOP, FILES[TOP])


def generated_source():
    """Once a dependency's theory is built, its output replaces the file tracked at that path."""
    maker = extra("holbuild_extra_outputs", "GenML.sml") + """val out = TextIO.openOut "GenML.sml";
val _ = (TextIO.output (out, "structure GenML = struct val x = 2 end\\n"); TextIO.closeOut out);
"""
    files = {**overridden, "near/GenML.sml": "structure GenML = struct val x = 1 end\n",
             "near/MakerScript.sml": script("Maker", body=maker)}
    for name, libs in (("unplanned", []), ("planned", ["GenML"])):
        p = Project("generated-" + name, {**files, SIDE: script("Side", libs=libs)})
        run_cli([*cmd, "build", "--skip-checkpoints", "MakerTheory"], p.root)
        p.staged += [".holconfig.toml", "near/holproject.toml"]
        p.start()
        assert p.plan["split_libraries"] == ["GenML"]
        if libs:
            p.same({TOP: script("Top", ["Middle"], ["GenML"])})
            p.same({TOP: script("Top", ["Middle"])})
        p.refused({SIDE: script("Side", libs=["Tool"] if libs else ["GenML"])})


def script_signature():
    """FooScript.sig is a library beside the theory of FooScript.sml."""
    p = Project("script-signature", {"src/FooScript.sig": "signature FooScript = sig end\n",
                                     "src/FooScript.sml": script("Foo")}).start()
    p.same({TOP: script("Top", ["Middle"], ["FooScript"])}, [["src/FooScript.sig"]])
    p.same({SIDE: script("Side", ["Foo"])}, [["src/FooScript.sml"]])


def source_dir():
    p = Project("source-dir", with_manifest("\n[actions.TopTheory]\ncache = false\n")).start()
    p.same({TOP: script("Top", ["Middle", "Left"])})
    p.cwd = p.dir
    p.refused({TOP: script("Top", ["Middle", "Two"])})
    p = Project("source-dir-base")
    p.start(cwd=p.dir)
    p.refused({TOP: script("Top", ["Middle", "Left"])})


def split_library():
    split = {"src/Split.sig": library("Split")["src/Split.sig"], "src/ml/Split.sml": library("Split")["src/Split.sml"]}
    p = Project("split-library", {**split, SIDE: script("Side", libs=["Split"])}).start()
    assert p.plan["split_libraries"] == ["Split"]
    p.same({"src/ml/Split.sml": library("Split", "open Tool")["src/Split.sml"]})
    p.same({SIDE: script("Side")})


def undecodable_path():
    p = Project("undecodable")
    odd = "src/" + os.fsdecode(b"d\xe9") + "/OddScript.sml"
    p.write(odd, script("Odd"))
    p.start()
    assert p.plan["slice_compatible"]  # the path is only in the load index
    p.refused({TOP: script("Top", ["Middle", "Odd"])}, "non_utf8_plan")


def selected_run():
    p = Project("selected", flags=("--context", "TopTheory")).start()
    p.same({LEFT: script("Left", body="(* content *)\n")})
    p.refused({TOP: script("Top", ["Middle", "Left"])})


POLICIES = [("--skip-proof-steps",), ("--check-only",), ("--no-checkpoint-saves",), ("--probes-may-follow",),
            ("--goal-differences", "--tactic-timeout", "7"), ("--scan-failures", "3")]


def policy(flags):
    def check():
        p = Project("policy" + "".join(flags), targets=["TopTheory"], flags=flags).start()
        p.same({TOP: script("Top", ["Middle", "Left"])})
        p.same({MIDDLE: script("Middle", ["Left", "Two"], ["Tool"])}, [["src/TwoScript.sml"]])
    return check


def targets():
    p = Project("targets", targets=["TopTheory", "Tool"]).start()
    p.same({TOP: script("Top", ["Middle", "Left"])})
    p.refused({MIDDLE: script("Middle", ["Left"])})  # no theory loads the target Tool now
    Project("check-only", flags=("--check-only",)).start().refused({TOP: script("Top", ["Middle", "Left"])})


def git_dependency():
    dependency = f'\n[dependencies.remote]\ngit = "file://{work}/remote"\nrev = "{remote_rev}"\n'
    files = {"holproject.toml": manifest + ROOTS + dependency, SIDE: script("Side", ["Far"])}
    p = Project("git", files).start()
    assert p.plan["unplanned_edits"]
    p.same({TOP: script("Top", ["Middle", "Far"])})
    p.refused({TOP: script("Top", ["Middle", "Farther"])})  # a new theory in a checkout


def overridden_dependency():
    files = {**overridden, "near/NearScript.sml": script("Near")}
    edit = {TOP: script("Top", ["Middle", "Near"])}
    p = Project("override", files).start()
    p.staged.append(".holconfig.toml")
    p.refused(edit)
    p.staged.append("near/holproject.toml")
    p.write(TOP, FILES[TOP])
    p.same(edit, [["near/NearScript.sml"]])


def refused(name, edits, files=None, reason="dependency_facts_changed"):
    def check():
        Project("refused-" + name, files).start().refused(edits, reason)
    return check


def with_manifest(text):
    return {"holproject.toml": manifest + ROOTS + text}


more = {TOP: script("Top", ["Middle", "Left"])}
SPLIT = {"src/Split.sig": "signature Split = sig end\n", "src/other/Split.sml": "structure Split = struct end\n"}
REFUSED = [
    refused("cycle", {LEFT: script("Left", ["Top"])}),
    refused("unknown", {LEFT: script("Left", ["Nowhere"])}),
    refused("input", {LEFT: script("Left", body=extra("holbuild_extra_deps", "../data/input"))}),
    refused("output", {LEFT: script("Left", body=extra("holbuild_extra_outputs", "written"))}),
    refused("new-input", {TOP: script("Top", ["Middle", "Reads"])}),
    refused("new-output", {TOP: script("Top", ["Middle", "Writes"])}),
    refused("split", {TOP: script("Top", ["Middle"], ["Split"])}, SPLIT),
    refused("policy-input", more, with_manifest('\n[actions.TopTheory]\nextra_deps = ["data/input"]\n')),
    refused("theory-timeout", more, with_manifest('\n[build.theory_tactic_timeouts]\n"src/LeftScript.sml" = 9.0\n')),
    refused("root-timeout", more, {"holproject.toml": manifest + f'roots = ["{TOP}"]\n[build.root_tactic_timeouts]\n"{TOP}" = 9.0\n'}),
    refused("generator", more, with_manifest(
        '\n[[generate]]\nname = "g"\ncommand = ["cp", "data/input", "data/output"]\n'
        'inputs = ["data/input"]\noutputs = ["data/output"]\n')),
]


def aliased_source():
    p = Project("alias").start()
    source = p.root / "src/TwoScript.sml"
    source.rename(p.root / "data/two")
    source.symlink_to("../data/two")
    p.refused({TOP: script("Top", ["Middle", "Two"])})


def generated_inputs():
    flags = ("--skip-checkpoints", "--generated-inputs")
    loads_side = {"src/Tool.sml": library("Tool", "open SideML")["src/Tool.sml"]}
    side = {"src/SideML.sml": "structure SideML = struct end\n"}
    proof = {TOP: script("Top", ["Middle"], body="(* edited *)\n")}
    p = Project("without-generators", side, flags=flags).start()
    assert p.plan["generators"] == []
    p.same(proof)
    p.same(loads_side, [["src/SideML.sig", "src/SideML.sml"]])

    # The edit makes Middle wait for Side.
    writers = {MIDDLE: script("Middle", ["Left"], ["Tool"], extra("holbuild_extra_outputs", "MiddleML.sml")),
               SIDE: script("Side", body=extra("holbuild_extra_outputs", "SideML.sml"))}
    p = Project("with-generators", side | writers, flags=flags).start()
    assert {row["theory"]: row["waits"] for row in p.plan["generators"]} == {"MiddleTheory": [], "SideTheory": []}
    p.same(proof)
    p.refused(loads_side)
    del p.plan["generators"]
    (p.dir / "slice").write_text(json.dumps(slice_for(p.plan, [dict(path=TOP, kind="modified")])))
    run_cli(p.planner("--base-slice", p.dir / "slice"), p.root, expected=4)


def older_plan():
    p = Project("older").start()
    del p.plan["roots"]
    p.refused(more)


def unread_generator():
    # Discovery skips a dot directory, unless a manifest lists it.
    listed = {"holproject.toml": FILES["holproject.toml"].replace('members = ["src"', 'members = ["src", "src/.emit"'),
              "src/.emit/note": ""}
    for name, written, files, answer in (("found", "GenML.sml", {}, Project.refused), ("listed", ".emit/GenML.sml", listed, Project.refused),
                                         ("skipped", ".emit/GenML.sml", {}, Project.same)):
        p = Project(f"unread-{name}", {"src/GenScript.sml": script("Gen", body=extra("holbuild_extra_outputs", written)),
                                       TOP: script("Top", ["Middle", "Gen"]), **files}).start()
        p.same({SIDE: script("Side", body="(* content *)\n")})
        answer(p, {SIDE: script("Side", ["Left"])})


def usage():
    p = Project("usage").start()
    p.write(TOP, script("Top", ["Middle", "Left"]))
    (p.dir / "slice").write_text(json.dumps(slice_for(p.plan, [dict(path=TOP, kind="modified")])))
    base = ["--base-slice", p.dir / "slice"]
    tables = ["--base-plan-deps", p.dir / "base.deps", "--base-load-index", p.dir / "base.index"]
    delta = ["--plan-deps-delta-out", p.dir / "delta"]
    for flags in ([*base, *tables], [*base, *delta, *tables[:2]], tables):
        run_cli(p.planner(*flags), p.root, expected=4)
    # A table of another plan is not the slice's.
    (p.dir / "base.deps").write_text(p.table + "\n")
    p.write(TOP, script("Top", ["Middle"]))
    p.refused(more)


def random_edits(seed):
    """25 dependency edits in a row, some beside an edit outside the plan, each on the plan the last one made."""
    def check():
        rng = random.Random(seed)
        names = [f"N{i}" for i in range(24)]
        is_library = {name: i % 3 == 1 for i, name in enumerate(names)}
        links = {name: {} for name in names}

        def toggle(name):
            older = names[:names.index(name)] + ["string", "stringLib", "numLib"]
            for other in rng.sample(older, min(len(older), rng.choice((1, 1, 1, 2, 3)))):
                if other in links[name]:
                    del links[name][other]
                else:
                    links[name][other] = None

        def files(name):
            theories = [dep for dep in links[name] if not is_library.get(dep, dep.endswith("Lib"))]
            libraries = [dep for dep in links[name] if dep not in theories]
            note = f"(* {rng.random()} *)\n"
            if is_library[name]:
                opens = " ".join(["open", *libraries, *(f"{dep}Theory" for dep in theories)]) if links[name] else ""
                return {f"src/{name}.sml": f"structure {name} = struct {opens} end\n{note}"}
            return {f"src/{name}Script.sml": script(name, theories, libraries, note)}

        for name in names:
            for _ in range(2):
                toggle(name)
        roots = f'roots = {json.dumps([names[i] + "Theory" for i in (23, 21, 14)])}\n'
        initial = {path: text for name in names for path, text in files(name).items()}
        p = Project(f"random-{seed}", {**initial, "holproject.toml": manifest + roots}).start()
        for step in range(25):
            planned = {row["key"].split("\0")[2].removesuffix("Theory") for row in p.plan["records"]} & set(names)
            edits = {}
            outside = sorted(set(names) - planned)
            for name in (rng.sample(sorted(planned), min(len(planned), rng.choice((1, 1, 2))))
                         + rng.sample(outside, min(len(outside), rng.choice((0, 1))))):
                if rng.random() < 0.9:
                    toggle(name)
                edits |= files(name)
            try:
                p.same(edits, None)
            except AssertionError as error:
                raise AssertionError(f"seed {seed} step {step} edits {edits}") from error
    return check


CASES = [parents, pipelined_targets, libraries, unplanned, unmarked, unplanned_link, unplanned_unreadable, unplanned_artifacts,
         readable_edits, no_plan, dropped_input, dropped_alias, listed_files, generated_source, script_signature, source_dir,
         split_library, undecodable_path, selected_run, targets, git_dependency, overridden_dependency, aliased_source,
         older_plan, generated_inputs, unread_generator, usage,
         *map(policy, POLICIES), *REFUSED, *UNPLANNED_REFUSED, *map(random_edits, range(4))]
with ThreadPoolExecutor(int(os.environ.get("HOLBUILD_TEST_JOBS", "2"))) as pool:
    runs = [pool.submit(case) for case in reversed(CASES)]
failures = [run.exception() for run in runs if run.exception()]
for failure in failures[1:]:
    print(repr(failure)[:2000], file=sys.stderr)
if failures:
    raise failures[0]
PY
