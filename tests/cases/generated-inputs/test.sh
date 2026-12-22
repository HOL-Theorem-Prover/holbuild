#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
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
write_generator "$data" Reader copy.txt '"copy\n"' "${reads[@]}"
mapfile -t reads < <(read_input copy.txt)
write_generator "$data" Last last.txt '"last\n"' "${reads[@]}"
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

python3 - "$HOLBUILD_BIN" "$tmpdir" <<'PY'
import shutil
import subprocess
import sys
from pathlib import Path

from machine_plan import load_plan

bin_path, tmp = sys.argv[1], Path(sys.argv[2])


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

project = tmp / "edited"
first, second = project / "src/FirstML.sml", project / "src/SecondML.sml"
edit = (tmp / "edit").read_text()


def holbuild(*args, cwd=project):
    done = subprocess.run([bin_path, *args], cwd=cwd, capture_output=True, text=True, timeout=600)
    assert done.returncode == 0, (args, done.stdout, done.stderr)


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
