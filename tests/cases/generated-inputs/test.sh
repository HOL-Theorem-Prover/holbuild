#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"

# write_generator PROJECT THEORY FILE TEXT [LINE...]: a theory that writes
# the SML string TEXT to FILE.
write_generator() {
  local project=$1 theory=$2 file=$3 text=$4
  shift 4
  {
    echo 'open HolKernel Parse boolLib bossLib;'
    printf '%s\n' "$@"
    cat <<SML
val _ = new_theory "$theory";
fun holbuild_extra_outputs (_ : string list) = ();
val () = holbuild_extra_outputs ["$file"];
val () = let val out = TextIO.openOut "$file"
         in TextIO.output (out, $text); TextIO.closeOut out end;
val _ = export_theory ();
SML
  } > "$project/src/${theory}Script.sml"
}

read_input() {
  printf '%s\n' 'fun holbuild_extra_deps (_ : string list) = ();' "val () = holbuild_extra_deps [\"$1\"];"
}

copy_of() {
  printf '%s' "let val f = TextIO.openIn \"$1\" in TextIO.inputAll f before TextIO.closeIn f end"
}

# SecondTheory reads FirstML and UseTheory reads SecondML without naming the
# theories that write them, so only a build of the whole project runs those.
make_chain() {
  write_simple_project "$1" generated_inputs
  write_generator "$1" First FirstML.sml '"structure FirstML = struct val n = 1 end\n"'
  write_generator "$1" Second SecondML.sml \
    '"structure SecondML = struct val n = " ^ Int.toString (FirstML.n + 1) ^ " end\n"'
  cat > "$1/src/UseScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Use";
val () = if SecondML.n > 1 then () else raise Fail "wrong SecondML";
val _ = export_theory ();
SML
}

plan() {
  local project=$1
  shift
  (cd "$project" && "$HOLBUILD_BIN" plan --json --generated-inputs "$@")
}

chain=$tmpdir/chain
make_chain "$chain"
plan "$chain" > "$tmpdir/fresh.json"
(cd "$chain" && "$HOLBUILD_BIN" build) > "$tmpdir/chain.log" 2>&1 ||
  { cat "$tmpdir/chain.log" >&2; exit 1; }
require_grep 'val n = 2 end' "$chain/src/SecondML.sml"
plan "$chain" > "$tmpdir/built.json"

# An edited file is what its readers get, and the generator that would write
# it back leaves it alone while its input key is the given one.
edited=$tmpdir/edited
make_chain "$edited"
echo 'structure FirstML = struct val n = 10 end' > "$edited/src/FirstML.sml"
cp "$edited/src/FirstML.sml" "$tmpdir/edit"
plan "$edited" > "$tmpdir/edited.json"

# Extra inputs, unlike SML sources, give their reader no key while missing.
data=$tmpdir/data
write_simple_project "$data" generated_data
write_generator "$data" Data data.txt '"data\n"'
mapfile -t reads < <(read_input data.txt)
write_generator "$data" Reader copy.txt '"copy\n"' "${reads[@]}" 'open DataTheory;'
mapfile -t reads < <(read_input copy.txt)
write_generator "$data" Last last.txt '"last\n"' "${reads[@]}"
echo 'structure Notes = struct end' > "$data/src/Notes.sml"
plan "$data" > "$tmpdir/data-fresh.json"
(cd "$data/src" && echo data > data.txt)
plan "$data" > "$tmpdir/data-second.json"
(cd "$data/src" && echo copy > copy.txt)
plan "$data" > "$tmpdir/data-final.json"

circle=$tmpdir/circle
write_simple_project "$circle" generated_circle
mapfile -t reads < <(read_input right.txt)
write_generator "$circle" Left left.txt '"left\n"' "${reads[@]}"
mapfile -t reads < <(read_input left.txt)
write_generator "$circle" Right right.txt '"right\n"' "${reads[@]}"
if plan "$circle" > "$tmpdir/circle.json" 2> "$tmpdir/circle.log"; then
  echo "a plan accepted generators that wait for each other" >&2
  exit 1
fi
require_grep "theories wait for each other's generated extra inputs: LeftTheory, RightTheory" "$tmpdir/circle.log"

# Middle can't run yet, so Last, which mentions what it writes, can't either.
partial=$tmpdir/partial
write_simple_project "$partial" generated_partial
write_generator "$partial" Data config.txt '"config\n"'
mapfile -t reads < <(read_input config.txt)
write_generator "$partial" Middle MiddleML.sml '"structure MiddleML = struct val n = 1 end\n"' "${reads[@]}"
write_generator "$partial" Last LastML.sml '"structure LastML = struct val n = " ^ Int.toString MiddleML.n ^ " end\n"'
plan "$partial" > "$tmpdir/partial.json"

# Own writes a file into the directory it reads.
own=$tmpdir/own
write_simple_project "$own" generated_own
mkdir "$own/src/results"
echo given > "$own/src/results/given.txt"
mapfile -t reads < <(read_input results)
write_generator "$own" Own results/own.txt '"own\n"' "${reads[@]}"
write_generator "$own" Reader reader.txt '"reader\n"' "${reads[@]}"
if plan "$own" > "$tmpdir/own.json" 2> "$tmpdir/own.log"; then
  echo "a plan accepted a generator that reads its own missing output" >&2
  exit 1
fi
require_grep "theories wait for each other's generated extra inputs: OwnTheory" "$tmpdir/own.log"

# An extra input that is a directory or a glob skips .holbuild inside it.
hidden=$tmpdir/hidden
write_simple_project "$hidden" generated_hidden
write_generator "$hidden" Hidden .holbuild/report.txt '"hidden\n"'
cat >> "$hidden/holproject.toml" <<'TOML'

[actions.HiddenTheory]
extra_deps = ["src/*.txt"]
TOML
plan "$hidden" > "$tmpdir/hidden.json"

# Readers of data.txt by name, through its directory and through a glob, each
# passing on what it read.  None names the theory that writes it.
make_readers() {
  write_simple_project "$1" generated_readers
  write_generator "$1" Data results/data.txt '"generated\n"'
  local copy
  copy=$(copy_of results/data.txt)
  mapfile -t reads < <(read_input results/data.txt)
  write_generator "$1" Named named.copy "$copy" "${reads[@]}"
  mapfile -t reads < <(read_input results)
  write_generator "$1" Whole whole.copy "$copy" "${reads[@]}"
  write_generator "$1" Glob glob.copy "$copy"
  cat >> "$1/holproject.toml" <<'TOML'

[actions.GlobTheory]
extra_deps = ["src/results/*.txt"]
TOML
}
for name in fresh stale kept; do make_readers "$tmpdir/readers-$name"; done
for name in stale kept; do
  mkdir "$tmpdir/readers-$name/src/results"
  echo old > "$tmpdir/readers-$name/src/results/data.txt"
done
plan "$tmpdir/readers-kept" > "$tmpdir/readers.json"

# Only [run].loads reaches the theory that writes what CheckedTheory reads.
loads=$tmpdir/loads
write_simple_project "$loads" generated_loads
printf '\n[run]\nloads = ["MakeTheory", "InputML"]\n' >> "$loads/holproject.toml"
write_generator "$loads" Make InputML.sml '"structure InputML = struct val n = 2 end\n"'
cat > "$loads/src/CheckedScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Checked";
val () = if InputML.n = 2 then () else raise Fail "stale InputML";
val _ = export_theory ();
SML
cp -r "$loads" "$tmpdir/loads-stale"
echo 'structure InputML = struct val n = 1 end' > "$tmpdir/loads-stale/src/InputML.sml"

# MakeTheory writes the load that writes what CheckedTheory reads.
late=$tmpdir/late
write_simple_project "$late" generated_late
printf '\n[run]\nloads = ["MakeTheory", "LoaderTheory"]\n' >> "$late/holproject.toml"
write_generator "$late" Loader data.txt '"data\n"'
loader=$(python3 -c 'import json, sys; print(json.dumps(open(sys.argv[1]).read()))' "$late/src/LoaderScript.sml")
write_generator "$late" Make LoaderScript.sml "$loader"
rm "$late/src/LoaderScript.sml"
mapfile -t reads < <(read_input data.txt)
write_generator "$late" Checked CheckedML.sml '"structure CheckedML = struct end\n"' "${reads[@]}"

# Counter's file grows with each run.  Copy passes it on.
make_counter() {
  write_simple_project "$1" generated_counter
  write_generator "$1" Counter count.txt "$(copy_of "$1/runs")" \
    "val () = let val out = TextIO.openAppend \"$1/runs\" in TextIO.output (out, \"x\\n\"); TextIO.closeOut out end;"
  mapfile -t reads < <(read_input count.txt)
  write_generator "$1" Copy copy.txt "$(copy_of count.txt)" "${reads[@]}"
}
make_counter "$tmpdir/forced"
make_counter "$tmpdir/always"
printf '\n[actions.CounterTheory]\nalways_reexecute = true\n' >> "$tmpdir/always/holproject.toml"

# A load found only once MakeTheory has written it.
once=$tmpdir/once
make_counter "$once"
printf '\n[actions.CounterTheory]\nalways_reexecute = true\n\n[run]\nloads = ["LaterTheory"]\n' >> "$once/holproject.toml"
write_generator "$once" Later later.txt '"later\n"'
loader=$(python3 -c 'import json, sys; print(json.dumps(open(sys.argv[1]).read()))' "$once/src/LaterScript.sml")
write_generator "$once" Make LaterScript.sml "$loader"
rm "$once/src/LaterScript.sml"
sed -i 's/^open HolKernel.*bossLib/& MakeTheory/' "$once/src/CopyScript.sml"

# LeftTheory and RightTheory read each other's files, stale at first.
make_circle() {
  write_simple_project "$1" generated_circle
  mapfile -t reads < <(read_input right.txt)
  write_generator "$1" Left left.txt "$2" "${reads[@]}"
  mapfile -t reads < <(read_input left.txt)
  write_generator "$1" Right right.txt "$(copy_of left.txt)" "${reads[@]}"
  echo old | tee "$1/src/left.txt" > "$1/src/right.txt"
}
make_circle "$tmpdir/settles" '"left\n"'
make_circle "$tmpdir/grows" "\"x\" ^ ($(copy_of right.txt))"
make_circle "$tmpdir/again" '"left\n"'
printf '\n[actions.%s]\nalways_reexecute = true\n' LeftTheory RightTheory >> "$tmpdir/again/holproject.toml"
cp -r "$circle" "$tmpdir/seeded"
echo left > "$tmpdir/seeded/src/left.txt"
cp -r "$tmpdir/seeded" "$tmpdir/seeded-reverse"

# The writers of a.txt and b.txt never agree, and come back to earlier inputs.
flips=$tmpdir/flips
write_simple_project "$flips" generated_flips
mapfile -t reads < <(read_input b.txt)
write_generator "$flips" Same a.txt "$(copy_of b.txt)" "${reads[@]}"
mapfile -t reads < <(read_input a.txt)
write_generator "$flips" Other b.txt "if ($(copy_of a.txt)) = \"0\\n\" then \"1\\n\" else \"0\\n\"" "${reads[@]}"
write_generator "$flips" Reader reader.txt "$(copy_of a.txt)" "${reads[@]}"
echo 0 | tee "$flips/src/a.txt" > "$flips/src/b.txt"

# GTheory depends on a theory that runs again and rewrites the file it reads.
rerun=$tmpdir/rerun
write_simple_project "$rerun" generated_rerun
mapfile -t reads < <(read_input v.txt)
write_generator "$rerun" W w.txt "$(copy_of v.txt)" "${reads[@]}"
mapfile -t reads < <(read_input w.txt)
write_generator "$rerun" V v.txt '"new\n"' "${reads[@]}"
write_generator "$rerun" G g.txt "$(copy_of w.txt)" "${reads[@]}" 'open WTheory;'
mapfile -t reads < <(read_input g.txt)
write_generator "$rerun" H h.txt "$(copy_of g.txt)" "${reads[@]}"
echo old | tee "$rerun/src/v.txt" "$rerun/src/w.txt" > "$rerun/src/g.txt"

# XTheory reads what YTheory, which it depends on, writes, and the other way.
crossed=$tmpdir/crossed
write_simple_project "$crossed" generated_crossed
mapfile -t reads < <(read_input x.txt)
write_generator "$crossed" Y YML.sml '"structure YML = struct val n = 2 end\n"' "${reads[@]}"
write_generator "$crossed" X x.txt 'Int.toString YML.n ^ "\n"' 'open YTheory;'
echo 5 > "$crossed/src/x.txt"
echo 'structure YML = struct val n = 1 end' > "$crossed/src/YML.sml"

# Lister says whether data.txt is there.  WriterTheory stops writing it.
dropped=$tmpdir/dropped
write_simple_project "$dropped" generated_dropped
write_generator "$dropped" Writer data.txt '"data\n"'
mapfile -t reads < <(read_input '*.txt')
write_generator "$dropped" Lister seen.out \
  '(if OS.FileSys.access ("data.txt", []) then "yes\n" else "no\n")' "${reads[@]}" 'open WriterTheory;'
echo kept > "$dropped/src/kept.txt"

# A dependency package's generator writes into this project's own state.
maker=$tmpdir/maker
write_simple_project "$maker" maker
write_generator "$maker" Pack PackML.sml '"structure PackML = struct val n = 3 end\n"'
maker_rev=$(init_git_repo "$maker")
app=$tmpdir/app
write_simple_project "$app" app
cat >> "$app/holproject.toml" <<TOML

[dependencies.maker]
git = "$maker"
rev = "$maker_rev"
TOML
cat > "$app/src/AppScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib PackTheory;
val _ = new_theory "App";
val () = if PackML.n > 0 then () else raise Fail "wrong PackML";
val _ = export_theory ();
SML
plan "$app" AppTheory > "$tmpdir/app.json"

python3 - "$HOLBUILD_BIN" "$tmpdir" "$HOLDIR" <<'PY'
import hashlib
import json
import shutil
import subprocess
import sys
from pathlib import Path

from machine_plan import load_plan

bin_path, tmp, holdir = sys.argv[1], Path(sys.argv[2]), sys.argv[3]


def load(name):
    return load_plan((tmp / f"{name}.json").read_bytes())


def keys(plan):
    return {node["id"]: node["input_key"] for node in plan["nodes"]}


def generators(plan):
    return {row["theory"]: ([output["path"] for output in row["outputs"]], row["waits"]) for row in plan["generators"]}


fresh, built, edited = map(load, ("fresh", "built", "edited"))
chain = {"FirstTheory": (["src/FirstML.sml"], []), "SecondTheory": (["src/SecondML.sml"], ["FirstTheory"])}
for plan in (fresh, built, edited):
    assert plan["complete"] and generators(plan) == chain, plan["generators"]
assert keys(fresh)["FirstTheory"] == keys(built)["FirstTheory"]
assert keys(fresh)["SecondTheory"] != keys(built)["SecondTheory"] != keys(edited)["SecondTheory"]
guards = {guard["path"]: guard["reason"] for guard in built["guards"]}
assert guards["src/FirstML.sml"] == "generated_input_changed", guards
assert guards["src/FirstScript.sml"] == "generator_changed", guards

for name, complete, theories in [
    ("data-fresh", False, {"DataTheory"}),
    ("data-second", False, {"DataTheory", "ReaderTheory"}),
    ("data-final", True, {"DataTheory", "ReaderTheory", "LastTheory"}),
]:
    plan = load(name)
    assert plan["complete"] is complete and set(keys(plan)) == theories, (name, plan["complete"], keys(plan))
assert generators(load("data-final")) == {
    "DataTheory": (["src/data.txt"], []), "ReaderTheory": (["src/copy.txt"], ["DataTheory"])}
partial = load("partial")
assert not partial["complete"] and generators(partial) == {"DataTheory": (["src/config.txt"], [])}, partial["generators"]
assert set(keys(partial)) == {"DataTheory"}
hidden = load("hidden")
assert hidden["complete"] and not hidden["generators"], hidden["generators"]


def edited_from(plan, path, project):
    """Plan an edit of PATH from a slice of PLAN without any of its theories."""
    slice_path = tmp / "slice.json"
    fields = ("api_version", "minimum_version", "request", "toolchain", "load_index_key", "plan_deps_key",
              "pipeline_switch", "slice_compatible", "config_environment")
    slice_path.write_text(json.dumps({name: plan[name] for name in fields} | dict(
        changes=[{"path": path, "kind": "modified"}], nodes=[], records=[], boundary=[], libraries=[], entry_sources=[],
        guards=[guard for guard in plan["guards"] if guard["path"] == path])))
    done = subprocess.run([bin_path, "plan", "--json", "--generated-inputs", "--base-slice", slice_path],
                          cwd=project, capture_output=True, text=True, timeout=120)
    answer = json.loads(done.stdout)
    return answer.get("reason", answer["type"])


# Only the complete plan's slice gets as far as looking at the edited file.
answers = [edited_from(load(name), path, tmp / "data") for name, path in
           (("data-final", "src/Notes.sml"), ("data-final", "src/data.txt"), ("data-fresh", "src/Notes.sml"))]
assert answers == ["unindexed_file_changed", "generated_input_changed", "non_utf8_plan"], answers

project = tmp / "edited"
first, second = project / "src/FirstML.sml", project / "src/SecondML.sml"
edit = (tmp / "edit").read_text()


def holbuild(*args, cwd=project):
    done = subprocess.run([bin_path, *args], cwd=cwd, capture_output=True, text=True, timeout=600)
    assert done.returncode == 0, (args, done.stdout, done.stderr)
    return done.stdout


def run_theory(theory):
    holbuild("run-theory", "--generated-inputs", "--target", theory, "--input-key", keys(edited)[theory], "--event-fd", "1")


# FirstTheory is in the cache with its own output.
run_theory("FirstTheory")
assert first.read_text() == edit
run_theory("SecondTheory")
assert first.read_text() == edit
assert "val n = 11 end" in second.read_text()

(project / "read.sml").write_text('val _ = print ("n = " ^ Int.toString FirstML.n);')
holbuild("run-script", "--cache-dir", str(tmp / "cache"), "--generated-inputs", "--streams",
         "--context", "FirstTheory", "--load", "FirstML", "--script", "read.sml", "--event-fd", "1")
[output] = project.glob(".holbuild/run-output/**/STDOUT")
assert "n = 10" in output.read_text()
assert first.read_text() == edit

theories = "FirstTheory", "SecondTheory", "UseTheory"
second.unlink()
holbuild("clean", "FirstTheory", "SecondTheory")
first.write_text(edit)
holbuild("check", "--keep-generated", f"src/FirstML.sml={keys(edited)['FirstTheory']}", *theories)
assert first.read_text() == edit
assert "val n = 11 end" in second.read_text()
holbuild("clean", "FirstTheory", "SecondTheory")
first.write_text(edit)
holbuild("check", "--keep-generated", f"src/FirstML.sml={'0' * 64}", *theories)
assert "val n = 1 end" in first.read_text()
assert "val n = 2 end" in second.read_text()

# Planning follows a link to a generated file, so restoring its theory for a
# reader leaves the link.  The reader's dependency key covers the file it names,
# whether the reader runs from the project or from a descriptor.
data = tmp / "data"
holbuild("build", "DataTheory", cwd=data)
linked = data / "src/data.txt"
linked.unlink()
(data / "linked").write_text("linked\n")
linked.symlink_to("../linked")
tables = ["--load-index-out", tmp / "load-index", "--plan-deps-out", tmp / "plan-deps"]
plan = load_plan(holbuild("plan", "--json", "--generated-inputs", *tables, cwd=data))
[reader] = [node for node in plan["nodes"] if node["id"] == "ReaderTheory"]
(tmp / "descriptor").write_text(reader["descriptor"])
run = ["run-theory", "--generated-inputs", "--event-fd", "1"]
dependency_keys = []
for args in (
    ["--target", "ReaderTheory", "--input-key", reader["input_key"], "--write-cone-index", tmp / "full"],
    ["--descriptor", tmp / "descriptor", "--holdir", holdir, "--cone-index-dir", tmp / "cold", "--force=theory",
     "--plan-deps-key", plan["plan_deps_key"], "--plan-deps", tmp / "plan-deps", "--load-index", tmp / "load-index",
     "--write-cone-index"],
):
    holbuild("clean", "DataTheory", "ReaderTheory", cwd=data)
    if not linked.is_symlink():
        linked.symlink_to("../linked")
    events = map(json.loads, holbuild(*run, *args, cwd=data).splitlines())
    dependency_keys += [event["deps_output_key"] for event in events if event["type"] == "cone_index"]
    assert linked.is_symlink(), args
assert len(dependency_keys) == 2 and len(set(dependency_keys)) == 1, dependency_keys

# The stale file's readers must not leave their result under its key, where
# the checkout that keeps the file would find it.
data_key = keys(load("readers"))["DataTheory"]
for name, key, expected in ("stale", "0" * 64, "generated\n"), ("kept", data_key, "old\n"), ("fresh", data_key, "generated\n"):
    readers = tmp / f"readers-{name}"
    holbuild("check", "--keep-generated", f"src/results/data.txt={key}",
             "DataTheory", "NamedTheory", "WholeTheory", "GlobTheory", cwd=readers)
    copies = {path.name: path.read_text() for path in (readers / "src").glob("*.copy")}
    assert copies == dict.fromkeys(("named.copy", "whole.copy", "glob.copy"), expected), (name, copies)

for name in "loads", "loads-stale":
    holbuild("check", "CheckedTheory", cwd=tmp / name)
    assert "val n = 2 end" in (tmp / name / "src/InputML.sml").read_text()

late = tmp / "late"
holbuild("check", "CheckedTheory", cwd=late)
assert (late / "src/CheckedML.sml").exists()


def assert_up_to_date(cwd, *theories):
    lines = holbuild("--json", "build", *theories, cwd=cwd).splitlines()
    finished = [event for event in map(json.loads, lines) if event["event"] == "node_finished"]
    assert finished and {event["outcome"] for event in finished} == {"is up to date"}, finished


# A generator run again after its readers are keyed would rewrite their input.
for name, force in ("forced", ["--force=theory"]), ("always", []):
    project = tmp / name
    build = "build", "CounterTheory", "CopyTheory"
    holbuild(*build, cwd=project)
    (project / "src/count.txt").write_text("edited\n")
    holbuild(*build, *force, cwd=project)
    runs = (project / "runs").read_text()
    assert runs == (project / "src/count.txt").read_text() == (project / "src/copy.txt").read_text() == "x\n" * 2, (name, runs)
assert_up_to_date(tmp / "forced", "CounterTheory", "CopyTheory")

holbuild("build", cwd=tmp / "settles")
assert_up_to_date(tmp / "settles")
grows = subprocess.run([bin_path, "build"], cwd=tmp / "grows", capture_output=True, text=True, timeout=600)
assert grows.returncode != 0 and "theories keep changing the files they read from each other" in grows.stderr, grows.stderr

for name, order in ("seeded", ("LeftTheory", "RightTheory")), ("seeded-reverse", ("RightTheory", "LeftTheory")):
    holbuild("build", *order, cwd=tmp / name)
    assert (tmp / name / "src/right.txt").read_text() == "right\n"

holbuild("build", cwd=tmp / "again")
assert (tmp / "again/src/right.txt").read_text() == "left\n"

holbuild("check", "CounterTheory", "CopyTheory", cwd=tmp / "once")
assert (tmp / "once/runs").read_text() == "x\n"


def cached_text(project, theory, texts, **files):
    """Which of TEXTS the cached result of THEORY has as an output, for these contents of FILES."""
    for name, text in files.items():
        (project / "src" / name.replace("_", ".")).write_text(text)
    plan = load_plan(holbuild("plan", "--json", "--generated-inputs", theory, cwd=project))
    manifest = tmp / "cache/actions" / keys(plan)[theory] / "manifest"
    stored = manifest.read_text(errors="replace") if manifest.exists() else ""
    return [text for text in texts if hashlib.sha256(text.encode()).hexdigest() in stored]


flips = tmp / "flips"
failed = subprocess.run([bin_path, "build"], cwd=flips, capture_output=True, text=True, timeout=600)
assert failed.returncode != 0 and "theories keep changing the files they read from each other" in failed.stderr, failed.stderr
for text, other in ("0\n", "1\n"), ("1\n", "0\n"):
    assert cached_text(flips, "ReaderTheory", [other], a_txt=text) == []

rerun = tmp / "rerun"
holbuild("build", cwd=rerun)
assert (rerun / "src/g.txt").read_text() == (rerun / "src/h.txt").read_text() == "new\n"
assert cached_text(rerun, "GTheory", ["new\n"], w_txt="old\n") == []

crossed = tmp / "crossed"
holbuild("build", cwd=crossed)
assert (crossed / "src/x.txt").read_text() == "2\n"
assert cached_text(crossed, "XTheory", ["2\n"], x_txt="5\n",
                   YML_sml="structure YML = struct val n = 1 end\n") == []

# A file of the reader's glob that no theory wrote stays.
dropped = tmp / "dropped"
holbuild("build", cwd=dropped)
assert (dropped / "src/seen.out").read_text() == "yes\n"
script = dropped / "src/WriterScript.sml"
script.write_text("open HolKernel Parse boolLib bossLib;\nval _ = new_theory \"Writer\";\nval _ = export_theory ();\n")
holbuild("build", cwd=dropped)
assert (dropped / "src/seen.out").read_text() == "no\n"
assert sorted(path.name for path in (dropped / "src").glob("*.txt")) == ["kept.txt"]
# The same file written by hand is nobody's output.
assert cached_text(dropped, "ListerTheory", ["no\n"], data_txt="data\n") == []
holbuild("build", cwd=dropped)
assert (dropped / "src/data.txt").read_text() == "data\n"
assert (dropped / "src/seen.out").read_text() == "yes\n"
assert cached_text(dropped, "ListerTheory", ["yes\n"]) == ["yes\n"]

packaged = load("app")
[pack] = packaged["generators"]
assert packaged["complete"] and pack["theory"] == "PackTheory", pack
[output] = pack["outputs"]
assert output["declaration"] == "PackML.sml", output
app = tmp / "app"
module = app / output["path"]
module.parent.mkdir(parents=True)

# The generator's version wins, but one that matches it isn't written again.
module.write_text("structure PackML = struct val n = 4 end\n")
holbuild("check", "--generated-inputs", "AppTheory", cwd=app)
assert "val n = 3 end" in module.read_text()
shutil.rmtree(app / ".holbuild")
module.parent.mkdir(parents=True)
module.write_text("structure PackML = struct val n = 3 end\n")
inode = module.stat().st_ino
holbuild("check", "--generated-inputs", "AppTheory", cwd=app)
assert module.stat().st_ino == inode
PY
