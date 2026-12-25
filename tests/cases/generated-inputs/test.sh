#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/generators.sh
source "$SCRIPT_DIR/../../lib/generators.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"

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

# refused_plan PROJECT MESSAGE
refused_plan() {
  if plan "$1" > "$tmpdir/refused.log" 2>&1; then
    echo "a plan was not refused: $2" >&2
    exit 1
  fi
  require_grep "$2" "$tmpdir/refused.log"
}
no_generator_left='extra inputs are missing, and no theory that writes files can run without them'

chain=$tmpdir/chain
make_chain "$chain"
plan "$chain" > "$tmpdir/fresh.json"
(cd "$chain" && "$HOLBUILD_BIN" build FirstTheory && "$HOLBUILD_BIN" build) > "$tmpdir/chain.log" 2>&1 ||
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
refused_plan "$circle" "$no_generator_left: LeftTheory, RightTheory"

# A theory that can run writes the script of one of them.
remade=$tmpdir/remade
cp -r "$circle" "$remade"
write_generator "$remade" Make LeftScript.sml '"not run here\n"'
plan "$remade" > "$tmpdir/remade-before.json"
write_generator "$remade" Left left.txt '"left\n"'
plan "$remade" > "$tmpdir/remade-after.json"

# Middle can't run yet. Last mentions what it writes, so it waits for it.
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
refused_plan "$own" "$no_generator_left: OwnTheory, ReaderTheory"

# An extra input that is a directory or a glob skips .holbuild inside it.
hidden=$tmpdir/hidden
write_simple_project "$hidden" generated_hidden
write_generator "$hidden" Hidden .holbuild/report.txt '"hidden\n"'
cat >> "$hidden/holproject.toml" <<'TOML'

[actions.HiddenTheory]
extra_deps = ["src/*.txt"]
TOML
plan "$hidden" > "$tmpdir/hidden.json"

# make_names CASE WRITTEN READ: GenTheory writes WRITTEN and ReaderTheory reads READ.
make_names() {
  names=$tmpdir/names-$1
  write_simple_project "$names" generated_names
  write_generator "$names" Gen "$2" '"generated\n"'
  mapfile -t reads < <(read_input "$3")
  write_generator "$names" Reader reader.out '"read\n"' "${reads[@]}"
}
refused_name() {
  refused_plan "$names" "src/$1 is read by planning, and GenTheory writes it as src/$2: read it by the declared name"
}

# A link to a generated file is refused once the file is there.  Before that,
# planning doesn't see it.
make_names alias data.txt alias.txt
ln -s data.txt "$names/src/alias.txt"
refused_plan "$names" "extra dependency not found: $names/src/alias.txt"
echo data > "$names/src/data.txt"
refused_name alias.txt data.txt
echo earlier > "$tmpdir/handoff"
if plan "$names" --plan-out "$tmpdir/handoff" > "$tmpdir/handoff.log" 2>&1; then
  echo "a plan with a handoff was not refused" >&2
  exit 1
fi
require_grep 'read it by the declared name' "$tmpdir/handoff.log"
[[ $(< "$tmpdir/handoff") == earlier ]]
make_names directory data.txt results
mkdir "$names/src/results"
ln -s ../data.txt "$names/src/results/alias.txt"
plan "$names" > "$tmpdir/directory.json"
echo data > "$names/src/data.txt"
refused_name results/alias.txt data.txt
make_names dotlink out/data.txt '.holbuild/*.txt'
ln -s out "$names/src/.holbuild"
plan "$names" > "$tmpdir/dotlink.json"

make_names command data.txt alias.txt
echo data > "$names/src/data.txt"
cat >> "$names/holproject.toml" <<'TOML'

[[generate]]
name = "alias"
command = ["ln", "-s", "data.txt", "src/alias.txt"]
outputs = ["src/alias.txt"]
TOML
refused_name alias.txt data.txt

make_names real linked/data.txt real/data.txt
mkdir "$names/src/real"
ln -s real "$names/src/linked"
echo data > "$names/src/real/data.txt"
refused_name real/data.txt linked/data.txt

make_names empty out/data.txt 'view/*.txt'
mkdir "$names/src/out"
ln -s out "$names/src/view"
plan "$names" > "$tmpdir/empty.json"
echo data > "$names/src/out/data.txt"
refused_name view/data.txt out/data.txt

# Reader's key covers no file, and restoring GenTheory for it writes one that
# the glob would then find through two links.
make_names late out/data.txt 'alias*.txt'
ln -s out "$names/src/view"
ln -s view/data.txt "$names/src/alias.txt"
{
  echo 'open HolKernel Parse boolLib bossLib GenTheory;'
  printf '%s\n' "${reads[@]}"
  cat <<'SML'
val _ = new_theory "Reader";
val _ = save_thm (if OS.FileSys.access ("alias.txt", []) then "read_alias" else "read_nothing", TRUTH);
Theorem proved: T
Proof simp[]
QED
val _ = export_theory ();
SML
} > "$names/src/ReaderScript.sml"
plan "$names" > "$tmpdir/late.json"

make_names member generated.txt given.txt
echo given > "$names/src/given.txt"
echo 'structure Alias = struct end' > "$names/src/generated.txt"
ln -s generated.txt "$names/src/Alias.sml"
sed -i 's|members = .*|members = ["src", "src/Alias.sml"]|' "$names/holproject.toml"
refused_name Alias.sml generated.txt

# A missing file that no theory writes.
make_names absent data.txt given.txt
refused_plan "$names" "extra dependency not found: $names/src/given.txt"

# Names that are the declared one, or that planning doesn't read.
make_names linked linked/data.txt linked/data.txt
mkdir "$names/src/real"
ln -s real "$names/src/linked"
echo data > "$names/src/real/data.txt"
plan "$names" > "$tmpdir/linked.json"
make_names unmatched data.txt '*.txt'
echo data > "$names/src/data.txt"
ln -s data.txt "$names/src/alias.dat"
plan "$names" > "$tmpdir/unmatched.json"
make_names dotted view/.holbuild/data.txt 'view/.holbuild/*.txt'
mkdir -p "$names/src/view/.holbuild"
plan "$names" > "$tmpdir/dotted.json"

dotfiles=$tmpdir/dotfiles
write_simple_project "$dotfiles" generated_dotfiles
sed -i 's|members = .*|members = ["src", "src/.generated"]|' "$dotfiles/holproject.toml"
mkdir "$dotfiles/src/.generated"
write_generator "$dotfiles" Foo .generated/Foo.sml '"structure Foo = struct val n = 1 end\n"'
write_generator "$dotfiles" User UserML.sml '"structure UserML = struct val n = " ^ Int.toString Foo.n ^ " end\n"'
plan "$dotfiles" > "$tmpdir/dotfiles-missing.json"
echo 'structure Foo = struct val n = 1 end' > "$dotfiles/src/.generated/Foo.sml"
plan "$dotfiles" > "$tmpdir/dotfiles-present.json"

# Readers of data.txt by name, through its directory and through a glob, each
# passing on what it read.  None names the theory that writes it.
readers=$tmpdir/readers
write_simple_project "$readers" generated_readers
write_generator "$readers" Data results/data.txt '"generated\n"'
copy=$(copy_of results/data.txt)
mapfile -t reads < <(read_input results/data.txt)
write_generator "$readers" Named named.copy "$copy" "${reads[@]}"
mapfile -t reads < <(read_input results)
write_generator "$readers" Whole whole.copy "$copy" "${reads[@]}"
write_generator "$readers" Glob glob.copy "$copy"
cat >> "$readers/holproject.toml" <<'TOML'

[actions.GlobTheory]
extra_deps = ["src/results/*.txt"]
TOML
mkdir "$readers/src/results"
echo old > "$readers/src/results/data.txt"
plan "$readers" > "$tmpdir/readers.json"

child=$tmpdir/child
write_simple_project "$child" generated_child
printf '%s\n' 'open HolKernel Parse boolLib bossLib;' 'val _ = new_theory "Parent";' 'val _ = export_theory ();' \
  > "$child/src/ParentScript.sml"
write_generator "$child" Child ChildML.sml '"structure ChildML = struct val n = 1 end\n"' 'open ParentTheory;'

# Without --generated-inputs a generator can be planned if nothing in the plan
# needs a source it writes.  The refusal names what does, whether or not the
# source is there.
# make_reader CASE WRITTEN [LINE...]: GenTheory writes WRITTEN, UseTheory has LINEs.
make_reader() {
  reader=$tmpdir/reader-$1
  write_simple_project "$reader" generated_reader
  write_generator "$reader" Gen "$2" '"structure GenML = struct val n = 1 end\n"'
  {
    printf '%s\n' 'open HolKernel Parse boolLib bossLib GenTheory;' "${@:3}"
    printf '%s\n' 'val _ = new_theory "Use";' 'val _ = export_theory ();'
  } > "$reader/src/UseScript.sml"
}
plain_plan() {
  (cd "$reader" && "$HOLBUILD_BIN" plan --json "$@")
}
# refused_reader MESSAGE TARGET...
refused_reader() {
  local status=0
  plain_plan "${@:2}" > "$tmpdir/reader.log" 2>&1 || status=$?
  if [[ $status != 4 ]]; then
    echo "a plan with a reader gave exit status $status, not 4: $1" >&2
    exit 1
  fi
  require_grep "$1" "$tmpdir/reader.log"
}
needs() {
  refused_reader "machine plan cannot include theories that generate SML sources: $1 needs src/$2, which GenTheory writes" "${@:3}"
}

# add_action KEY VALUE: for UseTheory.  add_command NAME FROM TO: a [[generate]] command that copies FROM.
add_action() {
  printf '\n[actions.UseTheory]\n%s = ["%s"]\n' "$@" >> "$reader/holproject.toml"
}
add_command() {
  printf '\n[[generate]]\nname = "%s"\ncommand = ["cp", "%s", "%s"]\ninputs = ["%s"]\noutputs = ["%s"]\n' \
    "$1" "$2" "$3" "$2" "$3" >> "$reader/holproject.toml"
}
set_build() {
  sed -i "s|^members = .*|$1|" "$reader/holproject.toml"
}
copy='the \[\[generate]] command copy'

make_reader unread GenML.sml
plain_plan UseTheory > "$tmpdir/unread.json"
echo 'structure GenML = struct val n = 2 end' > "$reader/src/GenML.sml"
plain_plan UseTheory > "$tmpdir/unread-present.json"
needs GenML GenML.sml

make_reader named GenML.sml 'val _ = GenML.n;'
needs UseTheory GenML.sml UseTheory
echo 'structure GenML = struct val n = 2 end' > "$reader/src/GenML.sml"
needs UseTheory GenML.sml UseTheory

make_reader library GenML.sml 'open UseLib;'
echo 'structure UseLib = struct val n = GenML.n end' > "$reader/src/UseLib.sml"
needs UseLib GenML.sml UseTheory

make_reader itself GenML.sml
sed -i 's/^val _ = export_theory/val _ = GenML.n;\n&/' "$reader/src/GenScript.sml"
needs GenTheory GenML.sml GenTheory

for halves in 'sig sml' 'sml sig'; do
  read -r written given <<< "$halves"
  make_reader "$written" "GenML.$written" 'open GenML;'
  : > "$reader/src/GenML.$given"
  needs UseTheory "GenML.$written" UseTheory
  needs GenML "GenML.$written" GenTheory GenML
done

make_reader link GenML.sml 'open Alias;'
echo 'structure Alias = struct val n = 2 end' > "$reader/src/GenML.sml"
ln -s GenML.sml "$reader/src/Alias.sml"
set_build 'members = ["src", "src/Alias.sml"]'
needs Alias GenML.sml UseTheory

make_reader script MadeScript.sml 'open MadeTheory;'
refused_reader 'unknown theory MadeTheory in .*UseScript.sml: .*; GenTheory generates it as generated_reader:src/MadeScript.sml' UseTheory

make_reader input GenML.sml 'open DataTheory;'
write_generator "$reader" Data data.txt '"data\n"'
add_action extra_deps src/data.txt
refused_reader 'machine plan cannot key theory-generated extra inputs: UseTheory needs src/data.txt, which DataTheory writes' UseTheory

make_reader input-link GenML.sml
echo 'val n = 2' > "$reader/src/GenML.sml"
ln -s GenML.sml "$reader/src/input.txt"
add_action extra_deps src/input.txt
needs UseTheory GenML.sml UseTheory

# A [[generate]] command that reads a written file is refused, used or not.
make_reader command GenML.sml 'open Derived;'
echo 'val n = 2' > "$reader/src/GenML.sml"
add_command copy src/GenML.sml src/Derived.sml
needs "$copy" GenML.sml UseTheory
require_grep 'writes; build with plain holbuild build' "$tmpdir/reader.log"
needs "$copy" GenML.sml GenTheory

make_reader made-input GenML.sml
add_command copy src/GenML.sml copy.txt
touch "$reader/copy.txt"
ln -s ../copy.txt "$reader/src/input.txt"
add_action extra_deps src/input.txt
needs "$copy" GenML.sml UseTheory
rm "$reader/copy.txt"
sed -i 's|src/input.txt|copy.txt|' "$reader/holproject.toml"
needs "$copy" GenML.sml UseTheory
(cd "$reader" && "$HOLBUILD_BIN" build UseTheory) > "$tmpdir/build.log" 2>&1 || { cat "$tmpdir/build.log" >&2; exit 1; }

make_reader made-link GenML.sml
echo 'val n = 2' > "$reader/src/GenML.sml"
add_command copy alias copy.txt
printf '%s\n' 'deps = ["link"]' '[[generate]]' 'name = "link"' 'outputs = ["alias"]' \
  'command = ["ln", "-s", "src/GenML.sml", "alias"]' >> "$reader/holproject.toml"
add_action extra_deps copy.txt
needs "$copy" GenML.sml UseTheory

for input in ./src/sub/GenML.sml alias view/sub/GenML.sml dangling/GenML.sml turn loop src/sub 'src/*/GenML.sml'; do
  make_reader "path-${input//\//-}" sub/GenML.sml
  while read -r link target; do ln -s "$target" "$reader/$link"; done \
    <<< $'alias src/sub/GenML.sml\nview src\ndangling src/sub\ndeep src/sub/deep\nturn deep/../GenML.sml\nloop loop'
  add_command copy "$input" copy.txt
  for state in absent present; do
    case $input in
      loop | src/sub | *'*'*) plain_plan GenTheory > "$tmpdir/$state.json" ;;
      *) needs "$copy" sub/GenML.sml GenTheory ;;
    esac
    mkdir -p "$reader/src/sub"
    echo 'val n = 2' > "$reader/src/sub/GenML.sml"
  done
done

# The first command never runs, so its input may be anything.
make_reader never-run note.txt 'open Derived;'
touch "$reader/src/note.txt" "$reader/src/Derived.sml" "$reader/data.txt"
add_command fetch sdk/data.txt data.txt
add_command derive data.txt src/Derived.sml
plain_plan UseTheory > "$tmpdir/missing.json"
ln -s sdk "$reader/sdk"
plain_plan UseTheory > "$tmpdir/cycle.json"

# A file written where discovery doesn't look isn't part of a module there is.
for written in Foo.sig DemoScript.sml; do
  for skipped in 'exclude = ["src/out"]' 'exclude_globs = ["*/out"]' manifest link scanned; do
    make_reader "${skipped%% *}-$written" "out/in/$written" 'open Foo DemoTheory;'
    write_generator "$reader" Demo demo.txt '"demo\n"'
    mkdir "$reader/src/out" "$reader/out" "$reader/src/real"
    touch "$reader/src/Foo.sml"
    case $skipped in
      manifest) touch "$reader/src/out/holproject.toml" ;;
      link) ln -s ../../out "$reader/src/out/in" ;;
      scanned) ln -s ../real "$reader/src/out/in" ;;
      *) set_build "&\n$skipped" ;;
    esac
    [[ $skipped != scanned ]] || { needs UseTheory "out/in/$written" UseTheory; continue; }
    plain_plan UseTheory > "$tmpdir/skipped.json"
  done
done

make_reader absolute /none/MadeScript.sml
add_action deps MadeTheory
refused_reader 'unresolved action dependency MadeTheory in generated_reader:src/UseScript.sml' UseTheory

# A dependency package's generator writes into this project's own state.
maker=$tmpdir/maker
write_simple_project "$maker" maker
write_generator "$maker" Pack PackML.sml '"structure PackML = struct val n = 3 end\n"'
write_generator "$maker" Gen out/data.txt '"data\n"'
mapfile -t reads < <(read_input 'view/*.txt')
write_generator "$maker" Reader reader.out '"read\n"' "${reads[@]}"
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
import json
import shutil
import subprocess
import sys
from pathlib import Path

from machine_plan import load_plan, run_cli, slice_for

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

unread = load("unread")
assert set(keys(unread)) == {"GenTheory", "UseTheory"} and keys(unread) == keys(load("unread-present"))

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
assert not partial["complete"] and set(keys(partial)) == {"DataTheory", "LastTheory"}
assert generators(partial) == {
    "DataTheory": (["src/config.txt"], []), "LastTheory": (["src/LastML.sml"], ["MiddleTheory"])}, partial["generators"]
make = {"MakeTheory": (["src/LeftScript.sml"], [])}
left = {"LeftTheory": (["src/left.txt"], [])}
gen = {"GenTheory": (["src/data.txt"], [])}
dotfiles = {"FooTheory": (["src/.generated/Foo.sml"], []), "UserTheory": (["src/UserML.sml"], ["FooTheory"])}
for name, complete, expected in [
    ("remade-before", False, make),
    ("remade-after", False, make | left),
    ("linked", True, {"GenTheory": (["src/linked/data.txt"], [])}),
    ("unmatched", True, gen),
    ("dotted", True, {}),
    ("directory", True, {}),
    ("dotlink", True, {}),
    ("empty", True, {}),
    ("late", True, {}),
    ("dotfiles-missing", True, dotfiles),
    ("dotfiles-present", True, dotfiles),
]:
    plan = load(name)
    assert plan["complete"] is complete and generators(plan) == expected, (name, plan["complete"], plan["generators"])
hidden = load("hidden")
assert hidden["complete"] and not hidden["generators"], hidden["generators"]


def edited_from(plan, path, project):
    """Why an edit of PATH can't be planned from a slice of PLAN."""
    slice_path = tmp / "slice.json"
    slice_path.write_text(json.dumps(slice_for(plan, [{"path": path, "kind": "modified"}])))
    answer = json.loads(run_cli([bin_path, "plan", "--json", "--generated-inputs", "--base-slice", slice_path], project))
    return answer.get("reason", answer["type"])


# An incomplete plan can't be the base of a slice.
answers = [edited_from(load(name), path, tmp / "data") for name, path in
           (("data-final", "src/Notes.sml"), ("data-final", "src/data.txt"), ("data-fresh", "src/Notes.sml"))]
assert answers == ["delta", "generated_input_changed", "non_utf8_plan"], answers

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


# The reader's own run, pipelined and plain, gets the files its key covers.
late = load("late")
for name, flags in ("written", []), ("pipelined", ["--control-fd", "0"]), ("plain", []):
    checkout = tmp / name
    shutil.copytree(tmp / "names-late", checkout, symlinks=True)
    theory = "GenTheory" if name == "written" else "ReaderTheory"
    events = run_cli([bin_path, "run-theory", "--generated-inputs", "--target", theory,
                      "--input-key", keys(late)[theory], "--event-fd", "1", *flags], checkout, input_text="")
    if theory == "ReaderTheory":
        assert ('"outline_ready"' in events) is (name == "pipelined"), events
        assert (checkout / "src/out/data.txt").exists()
        signatures = [path.read_text() for path in checkout.glob(".holbuild/**/ReaderTheory.sig")]
        assert signatures and all("read_nothing" in text for text in signatures), (name, signatures)
        (tmp / "cache/actions" / keys(late)[theory] / "manifest").unlink()


def check_child(key, *flags):
    module.write_text(edit)
    holbuild("check", *flags, "--keep-generated", f"src/ChildML.sml={key}", "ChildTheory", cwd=child)
    return module.read_text() == edit


def child_key():
    return keys(load_plan(holbuild("plan", "--json", "--generated-inputs", cwd=child)))["ChildTheory"]


# The file stays under the generator's present key only, whether the generator
# is up to date, cut off early after a parent's comment changed, or restored.
child = tmp / "child"
module = child / "src/ChildML.sml"
holbuild("build", cwd=child)
old = child_key()
assert check_child(old) and not check_child("0" * 64)
parent = child / "src/ParentScript.sml"
parent.write_text(parent.read_text() + "(* comment *)\n")
new = child_key()
assert new != old and not check_child(old) and check_child(new)
for key, stays in ("0" * 64, False), (new, True):
    holbuild("clean", "ChildTheory", cwd=child)
    assert check_child(key) is stays, key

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

# Each reader gets the file that stays.
data_key = keys(load("readers"))["DataTheory"]
readers = tmp / "readers"
holbuild("check", "--keep-generated", f"src/results/data.txt={data_key}",
         "DataTheory", "NamedTheory", "WholeTheory", "GlobTheory", cwd=readers)
copies = {path.name: path.read_text() for path in (readers / "src").glob("*.copy")}
assert copies == dict.fromkeys(("named.copy", "whole.copy", "glob.copy"), "old\n"), copies

# A fresh check gives a reader what the theory it depends on has just written.
for name, flags in ("fresh-check", []), ("fresh-check-flag", ["--generated-inputs"]):
    checkout = tmp / name
    shutil.copytree(readers, checkout, ignore=shutil.ignore_patterns(".holbuild", "results", "*.copy"))
    (checkout / "src/results").mkdir()
    manifest = checkout / "holproject.toml"
    manifest.write_text(manifest.read_text().replace("[actions.GlobTheory]\n", '[actions.GlobTheory]\ndeps = ["DataTheory"]\n'))
    holbuild("check", *flags, "GlobTheory", cwd=checkout)
    assert (checkout / "src/glob.copy").read_text() == "generated\n", name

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

# A script reads the files present in the package's output directory.
shutil.rmtree(app / ".holbuild")
module.parent.mkdir(parents=True)
module.write_text("structure PackML = struct val n = 5 end\n")
(app / "read.sml").write_text('val _ = print ("n = " ^ Int.toString PackML.n);')
holbuild("run-script", "--cache-dir", str(tmp / "cache"), "--generated-inputs", "--streams",
         "--context", "PackTheory", "--load", "PackML", "--script", "read.sml", "--event-fd", "1", cwd=app)
[output] = app.glob(".holbuild/run-output/**/STDOUT")
assert "n = 5" in output.read_text(), output.read_text()

# A link in a package's output directory gives no file a second name.
(module.parent / "out").mkdir()
(module.parent / "view").symlink_to("out")
from_package = ["plan", "--json", "--generated-inputs", "ReaderTheory", "GenTheory"]
linked_output = load_plan(holbuild(*from_package, cwd=app))
assert linked_output["complete"] and linked_output["generators"] == [], linked_output["generators"]

# A theory of the project that names that link reads what it leads to.
(app / "src/OwnScript.sml").write_text("""open HolKernel Parse boolLib bossLib;
val _ = new_theory "Own";
val _ = export_theory ();
""")
view = (module.parent / "view").relative_to(app)
with (app / "holproject.toml").open("a") as manifest:
    manifest.write(f'\n[actions.OwnTheory]\nextra_deps = ["{view}"]\n')
from_package.append("OwnTheory")
before = load_plan(holbuild(*from_package, cwd=app))
assert before["complete"] and before["generators"] == [], before["generators"]
(module.parent / "out/data.txt").write_text("data\n")
refused = subprocess.run([bin_path, *from_package], cwd=app, capture_output=True, text=True, timeout=120)
message = f"{view}/data.txt is read by planning, and GenTheory writes it as {view.parent}/out/data.txt"
assert refused.returncode and message in refused.stdout + refused.stderr, (refused.stdout, refused.stderr)
PY
