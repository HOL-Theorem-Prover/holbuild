#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
_HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/generators.sh
source "$SCRIPT_DIR/../../lib/generators.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

fail() { echo "$*" >&2; exit 1; }

require_a_plan() {
  python3 -c 'from machine_plan import load_plan; import sys; assert [n["id"] for n in load_plan(sys.stdin.read())["nodes"]] == ["ATheory"]' < "$1"
}

# Builds that plan from the plan record behave as builds that plan in full:
# they rebuild what the cache lacks, honour --force, warn about unreachable
# roots and apply tactic timeouts. Builds run in check mode.

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"
export HOLBUILD_PLAN_RECORD=check

sml_string() {
  python3 -c 'import json, sys; print(json.dumps(open(sys.argv[1]).read()))' "$1"
}

make_project() {
  local dir=$1 extra=${2:-}
  write_simple_project "$dir" record_builds
  cat >> "$dir/holproject.toml" <<TOML
$extra
TOML
  cat > "$dir/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
val a_thm = store_thm("a_thm", ``T``, ACCEPT_TAC TRUTH);
val _ = export_theory();
SML
  cat > "$dir/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
open ATheory;
val _ = new_theory "B";
val b_thm = store_thm("b_thm", ``T``, ACCEPT_TAC ATheory.a_thm);
val _ = export_theory();
SML
  sleep 1.1
}

# Builds in DIR with ARGS into LOG; prints the line saying how it planned.
build() {
  local dir=$1 log=$2
  shift 2
  if ! (cd "$dir" && "$HOLBUILD_BIN" --verbose build "$@") > "$log" 2>&1; then
    cat "$log" >&2
    echo "build $* failed in $dir" >&2
    exit 1
  fi
  grep -m1 '^holbuild: plan: ' "$log" | sed 's/^holbuild: plan: //'
}

expect_build() {
  local expected=$1 dir=$2 log=$3
  shift 3
  local got
  got=$(build "$dir" "$log" "$@")
  if [[ "$got" != "$expected"* ]]; then
    echo "$dir: expected plan '$expected', got '$got'" >&2
    exit 1
  fi
}

cache_miss_and_force() {
  local p=$tmpdir/builds
  make_project "$p"
  expect_build "full (no plan record" "$p" "$tmpdir/first.log"
  # An edit the cache has never seen, which changes A's outputs: both
  # theories rebuild from the record.
  sed -i 's/^val _ = export_theory/val a2_thm = store_thm("a2_thm", ``T``, ACCEPT_TAC TRUTH);\n&/' "$p/src/AScript.sml"
  # Older than a second when the next build starts, so that its record
  # doesn't mark the edit racy, whatever the build's speed.
  sleep 1.1
  expect_build "from record (1 files rehashed, 2 keys changed)" "$p" "$tmpdir/edit.log"
  require_no_grep "ATheory is up to date" "$tmpdir/edit.log"
  require_no_grep "BTheory is up to date" "$tmpdir/edit.log"
  require_grep "BTheory" "$tmpdir/edit.log"
  expect_build "from record" "$p" "$tmpdir/noop.log"
  require_grep "BTheory is up to date" "$tmpdir/noop.log"
  # A --json build plans from the record too (out of check mode, whose own
  # full plan would show in the timings).
  if ! (cd "$p" && HOLBUILD_PLAN_RECORD=on HOLBUILD_TIMING_LOG=$tmpdir/json-timing.log \
          "$HOLBUILD_BIN" --json build) > "$tmpdir/json.log" 2>&1; then
    cat "$tmpdir/json.log" >&2
    echo "--json build failed in $p" >&2
    exit 1
  fi
  require_grep 'name=plan.record' "$tmpdir/json-timing.log"
  require_no_grep 'name=build.plan' "$tmpdir/json-timing.log"
  # A theory whose key came from the record, missing from every cache.
  rm -rf "$tmpdir/cache/actions" "$p/.holbuild/obj/src/BTheory".* "$p/.holbuild/dep/record_builds/src/BScript.sml".*
  expect_build "from record (0 files rehashed, 0 keys changed)" "$p" "$tmpdir/miss.log"
  require_no_grep "BTheory is up to date" "$tmpdir/miss.log"
  require_no_grep "BTheory restored from cache" "$tmpdir/miss.log"
  require_file "$p/.holbuild/obj/src/BTheory.dat"
  # Forcing changes what runs, not the plan.
  expect_build "from record (0 files rehashed, 0 keys changed)" "$p" "$tmpdir/force1.log" --force
  expect_build "from record" "$p" "$tmpdir/force2.log" --force
  require_no_grep "BTheory is up to date" "$tmpdir/force2.log"
  require_no_grep "BTheory restored from cache" "$tmpdir/force2.log"
  sed 's/new_theory "A"/new_theory "New"/' "$p/src/AScript.sml" > "$p/src/NewScript.sml"
  expect_build "full (" "$p" "$tmpdir/new-path.log" src/NewScript.sml
  require_file "$p/.holbuild/obj/src/NewTheory.dat"
}

# A build plans from the record a dry run of the same targets wrote, which
# alternating callers depend on.
dry_run_then_build() {
  local p=$tmpdir/dry-then-build
  make_project "$p"
  expect_build "full (no plan record" "$p" "$tmpdir/dry1.log" --dry-run
  expect_build "from record (0 files rehashed, 0 keys changed)" "$p" "$tmpdir/dry2.log" -j2
  require_grep "BTheory" "$tmpdir/dry2.log"
  require_file "$p/.holbuild/obj/src/BTheory.dat"
}

warn_unreachable() {
  local p=$tmpdir/unreachable
  make_project "$p" 'roots = ["src/AScript.sml"]'
  expect_build "full (no plan record" "$p" "$tmpdir/unreachable1.log" --dry-run --warn-unreachable
  expect_build "from record" "$p" "$tmpdir/unreachable2.log" --dry-run --warn-unreachable
  for log in unreachable1 unreachable2; do
    require_grep "unreachable: record_builds:src/BScript.sml (BTheory)" "$tmpdir/$log.log"
  done
}

tactic_timeouts() {
  local p=$tmpdir/timeouts
  make_project "$p" '
[build.theory_tactic_timeouts]
"src/BScript.sml" = 7.0'
  expect_build "full (no plan record" "$p" "$tmpdir/timeout1.log"
  printf '\n(* edited *)\n' >> "$p/src/AScript.sml"
  expect_build "from record" "$p" "$tmpdir/timeout2.log"
  require_grep "proof_timeout=7.0" "$p/.holbuild/dep/record_builds/src/BScript.sml.key"
}

root_tactic_timeouts() {
  local p=$tmpdir/root-timeouts
  make_project "$p" 'roots = ["src/BScript.sml"]

[build.root_tactic_timeouts]
"src/BScript.sml" = 1.0'
  expect_build "full (no plan record" "$p" "$tmpdir/root-timeout1.log"
  printf '\n(* edited *)\n' >> "$p/src/AScript.sml"
  expect_build "from record (1 files rehashed, 2 keys changed)" "$p" "$tmpdir/root-timeout2.log"
  # Under the default of 2.5 s, the root's own timeout covers its closure.
  require_grep "proof_timeout=1.0" "$p/.holbuild/dep/record_builds/src/AScript.sml.key"
  # A target that leaves out the root plans in full: the root's closure
  # gives the target its timeout.
  expect_build "full (a root with its own tactic timeout is not selected)" "$p" "$tmpdir/root-timeout3.log" --dry-run ATheory
  expect_build "full (a root with its own tactic timeout is not selected)" "$p" "$tmpdir/root-timeout4.log" --dry-run ATheory
}

reject_machine_plan() {
  local project=$1 diagnostic=$2
  shift 2
  if (cd "$project" && "$HOLBUILD_BIN" --verbose plan --json "$@") > "$tmpdir/machine-plan.json" 2> "$tmpdir/machine-plan.log"; then
    fail "the machine plan accepted theory-generated inputs for $*"
  fi
  [[ ! -s "$tmpdir/machine-plan.json" ]] || fail "the rejected machine plan wrote JSON"
  require_grep "$diagnostic" "$tmpdir/machine-plan.log"
}

# A theory may write an SML source that another action names as an input
# or loads; the source exists only once that theory has run. The plan made
# after it ran is recorded, and a restored plan keeps it while the theory is
# up to date and its source unchanged.
generated_extra_input() {
  local p=$tmpdir/generated
  make_project "$p" '
[actions.UseTheory]
deps = ["GenTheory"]
extra_inputs = ["src/GenML.sml"]

[actions.UseLib]
deps = ["GenTheory"]'
  cat > "$p/src/GenScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Gen";
fun holbuild_extra_outputs (_ : string list) = ();
val () = holbuild_extra_outputs ["GenML.sml"];
val () = let val out = TextIO.openOut "GenML.sml"
         in TextIO.output (out, "structure GenML = struct val x = 42 end\n"); TextIO.closeOut out end;
val _ = export_theory();
SML
  cat > "$p/src/UseScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Use";
val _ = export_theory();
SML
  echo 'structure UseLib = struct val y = GenML.x + 1 end' > "$p/src/UseLib.sml"
  local rejected='machine plan cannot include theories that generate SML sources: UseLib needs src/GenML.sml, which GenTheory writes'
  HOLBUILD_PLAN_RECORD=off reject_machine_plan "$p" "$rejected" GenTheory UseLib
  require_no_file "$p/src/GenML.sml"
  (cd "$p" && "$HOLBUILD_BIN" plan --json ATheory) > "$tmpdir/ordinary-plan.json"
  require_a_plan "$tmpdir/ordinary-plan.json"
  sleep 1.1
  expect_build "full (no plan record" "$p" "$tmpdir/generated1.log"
  require_grep "plan record not written: GenTheory writes SML sources and is not up to date" "$tmpdir/generated1.log"
  require_grep "holbuild: plan: full (theories that write SML sources ran)" "$tmpdir/generated1.log"
  require_grep "UseLib built" "$tmpdir/generated1.log"
  require_file "$p/src/GenML.sml"
  expect_build "from record" "$p" "$tmpdir/generated2.log"
  require_no_grep "theories that write SML sources ran" "$tmpdir/generated2.log"
  reject_machine_plan "$p" "$rejected"
  require_no_grep "holbuild: plan: full" "$tmpdir/machine-plan.log"
  # An edit to the writer plans in full, runs it first, and records the
  # plan made after it.
  sed -i 's/x = 42/x = 43/' "$p/src/GenScript.sml"
  reject_machine_plan "$p" 'machine plan cannot include theories that generate SML sources: UseTheory needs src/GenML.sml, which GenTheory writes' ATheory UseTheory
  require_grep "x = 42" "$p/src/GenML.sml"
  expect_build "full (GenTheory writes SML sources and is not up to date)" "$p" "$tmpdir/generated3.log"
  require_grep "holbuild: plan: full (theories that write SML sources ran)" "$tmpdir/generated3.log"
  require_grep "x = 43" "$p/src/GenML.sml"
  require_grep "UseLib built" "$tmpdir/generated3.log"
  expect_build "from record" "$p" "$tmpdir/generated4.log"
  # So does a hand edit of the written source.
  echo 'structure GenML = struct val x = 44 end' > "$p/src/GenML.sml"
  expect_build "full (a generated SML source changed: " "$p" "$tmpdir/generated5.log"
  require_grep "UseLib built" "$tmpdir/generated5.log"
}

generated_text_input() {
  local p=$tmpdir/generated-text
  make_project "$p"
  cat >> "$p/holproject.toml" <<'TOML'

[actions.GlobTheory]
deps = ["ATheory"]
extra_inputs = ["src/results/*.txt"]
TOML
  cat > "$p/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
fun holbuild_extra_outputs (_ : string list) = ();
val () = holbuild_extra_outputs ["results/message.txt"];
val out = TextIO.openOut "results/message.txt";
val () = TextIO.output (out, "fresh\n");
val () = TextIO.closeOut out;
val _ = new_theory "A";
val _ = export_theory ();
SML
  local name decl
  local names=(File Directory Glob)
  for name in "${names[@]}"; do
    decl=
    case "$name" in
      File) decl='val () = holbuild_extra_deps ["results/message.txt"];';;
      Directory) decl='val () = holbuild_extra_deps ["results"];';;
    esac
    cat > "$p/src/${name}Script.sml" <<SML
open HolKernel Parse boolLib bossLib ATheory;
fun holbuild_extra_deps (_ : string list) = ();
$decl
val _ = new_theory "$name";
val _ = export_theory ();
SML
  done
  for name in "${names[@]}"; do
    reject_machine_plan "$p" "machine plan cannot key theory-generated extra inputs: ${name}Theory needs src/results/message.txt, which ATheory writes" "${name}Theory"
  done
  (cd "$p" && "$HOLBUILD_BIN" plan --json ATheory) > "$tmpdir/text-owner-plan.json"
  require_a_plan "$tmpdir/text-owner-plan.json"
  mkdir "$p/src/results"
  echo stale > "$p/src/results/message.txt"
  build "$p" "$tmpdir/generated-text-build.log" FileTheory DirectoryTheory GlobTheory > /dev/null
  require_grep "^fresh$" "$p/src/results/message.txt"
}

# A generator that runs for BTheory's declared input rewrites a file
# ATheory, planned first, hashed through its directory: BTheory's key comes
# from the new content, so the next plan gives it the same key. A build that
# ran the generator writes no plan record; the next writes one, which the
# build after restores with the inputs it expanded and hashed.
generator_rewrites_input() {
  local p=$tmpdir/generator
  make_project "$p" '
[actions.ATheory]
extra_inputs = ["data"]

[actions.BTheory]
extra_inputs = ["data/g.txt"]

[[generate]]
name = "copy"
command = ["cp", "in.txt", "data/g.txt"]
inputs = ["in.txt"]
outputs = ["data/g.txt"]'
  cat > "$p/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "B";
val _ = export_theory();
SML
  mkdir -p "$p/data"
  echo one > "$p/in.txt"
  build "$p" "$tmpdir/generator1.log" > /dev/null
  echo two > "$p/in.txt"
  expect_build "full (" "$p" "$tmpdir/generator2.log"
  require_grep "plan record not written: a generator ran" "$tmpdir/generator2.log"
  require_grep two "$p/data/g.txt"
  cp "$p/.holbuild/dep/record_builds/src/BScript.sml.key" "$tmpdir/generator2.key"
  build "$p" "$tmpdir/generator3.log" > /dev/null
  require_no_grep "plan record not written" "$tmpdir/generator3.log"
  if ! cmp -s "$tmpdir/generator2.key" "$p/.holbuild/dep/record_builds/src/BScript.sml.key"; then
    echo "a generated input got a key from its old content" >&2
    exit 1
  fi
  expect_build "from record" "$p" "$tmpdir/generator4.log"
  (cd "$p" && "$HOLBUILD_BIN" plan --json BTheory) > "$tmpdir/manifest-generator-plan.json"
  python3 - "$tmpdir/manifest-generator-plan.json" "$(sed -n 's/^input_key=//p' "$tmpdir/generator2.key")" <<'PY'
from machine_plan import load_plan
from pathlib import Path
import sys

nodes = {node["id"]: node for node in load_plan(Path(sys.argv[1]).read_text())["nodes"]}
assert nodes["BTheory"]["input_key"] == sys.argv[2], (nodes["BTheory"]["input_key"], sys.argv[2])
PY
  if ! cmp -s "$tmpdir/generator2.key" "$p/.holbuild/dep/record_builds/src/BScript.sml.key"; then
    echo "a restored plan gave a generated input another key" >&2
    exit 1
  fi
}

generator_removes_input() {
  local p=$tmpdir/generator-removes-input
  make_project "$p" '
[actions.ATheory]
extra_inputs = ["old"]

[actions.BTheory]
extra_inputs = ["generated.txt"]

[[generate]]
name = "replace-input"
command = ["sh", "-c", "rm -r old && cp in.txt generated.txt"]
inputs = ["in.txt"]
outputs = ["generated.txt"]'
  echo generated > "$p/in.txt"
  echo original > "$p/old"
  local shape status
  # A file has a digest to recheck. An empty directory has only an expansion.
  for shape in file directory; do
    status=0
    (cd "$p" && "$HOLBUILD_BIN" plan --json BTheory) \
      > "$tmpdir/$shape.json" 2> "$tmpdir/$shape.log" || status=$?
    if [[ $status != 4 || -s "$tmpdir/$shape.json" ]]; then
      cat "$tmpdir/$shape.log" >&2
      fail "expected plan to reject a disappearing input $shape with exit 4, got $status"
    fi
    require_grep 'plan read different versions of .*[/]old' "$tmpdir/$shape.log"
    require_file "$p/generated.txt"
    require_no_file "$p/old"
    if [[ $shape == file ]]; then
      rm "$p/generated.txt"
      mkdir "$p/old"
    fi
  done
}

# GenTheory's edited text gives WriterTheory a file to write, and UseTheory
# now reads it.  Planning stops for want of that file, but only after running
# GenTheory, so the next build has it.
generated_script_writes_input() {
  local p=$tmpdir/generated-script next=$tmpdir/generated-script-next reads
  mkdir -p "$next/src"
  make_project "$p" '
[actions.UseTheory]
deps = ["WriterTheory"]'
  write_action_theorem "$p" Use bool use_thm 'simp[]'
  write_action_theorem "$p" Writer bool writer_thm 'simp[]'
  write_generator "$p" Gen WriterScript.sml "$(sml_string "$p/src/WriterScript.sml")"
  build "$p" "$tmpdir/script1.log" > /dev/null
  write_generator "$next" Writer WriterML.sml '"structure WriterML = struct end\n"' \
    'val () = let val out = TextIO.openOut "data.txt" in TextIO.output (out, "data\n"); TextIO.closeOut out end;'
  sed -i 's/\["WriterML.sml"\]/["WriterML.sml", "data.txt"]/' "$next/src/WriterScript.sml"
  write_generator "$p" Gen WriterScript.sml "$(sml_string "$next/src/WriterScript.sml")"
  mapfile -t reads < <(read_input data.txt)
  write_generator "$p" Use seen.txt "$(copy_of data.txt)" "${reads[@]}"
  if (cd "$p" && "$HOLBUILD_BIN" build) > "$tmpdir/script2.log" 2>&1; then
    fail "a build passed without the file that UseTheory reads"
  fi
  require_grep "extra dependency not found: .*data.txt" "$tmpdir/script2.log"
  build "$p" "$tmpdir/script3.log" > /dev/null
  require_grep data "$p/src/seen.txt"
}

unreadable_plan_input() {
  # Root can read these paths regardless of their mode bits.
  if [[ $EUID == 0 ]]; then return; fi
  local p=$tmpdir/unreadable-input
  make_project "$p" '
[actions.ATheory]
extra_inputs = ["data/input.txt"]'
  mkdir "$p/data"
  echo input > "$p/data/input.txt"

  local blocked status
  for blocked in "$p/data/input.txt" "$p/data"; do
    chmod 000 "$blocked"
    status=0
    (cd "$p" && "$HOLBUILD_BIN" plan --json ATheory) \
      > "$tmpdir/unreadable.json" 2> "$tmpdir/unreadable.log" || status=$?
    chmod u+rwX "$blocked"
    if [[ $status != 1 || -s "$tmpdir/unreadable.json" ]]; then
      cat "$tmpdir/unreadable.log" >&2
      fail "expected plan to exit 1 when it cannot read $blocked, got $status"
    fi
    require_grep 'data/input.txt' "$tmpdir/unreadable.log"
  done
}

machine_plans_do_not_save_records() {
  local p=$tmpdir/machine mode
  make_project "$p" ""
  for mode in on off; do
    for marked in no yes; do
      local -a flags=()
      if [[ $marked == yes ]]; then flags+=(--probes-may-follow); fi
      (cd "$p" && HOLBUILD_PLAN_RECORD=$mode HOLBUILD_TIMING_LOG="$tmpdir/machine-$mode-$marked.time" \
        "$HOLBUILD_BIN" plan --json "${flags[@]}" ATheory) > "$tmpdir/machine-$mode-$marked.json"
      require_no_grep 'name=plan.record.build' "$tmpdir/machine-$mode-$marked.time"
      require_no_grep 'name=plan.record.write' "$tmpdir/machine-$mode-$marked.time"
    done
  done
  cmp "$tmpdir/machine-on-no.json" "$tmpdir/machine-off-no.json"
  cmp "$tmpdir/machine-on-yes.json" "$tmpdir/machine-off-yes.json"
  require_no_file "$p/.holbuild/plan"
  mkdir "$tmpdir/blocked-index"
  local status=0
  (cd "$p" && "$HOLBUILD_BIN" plan --json --load-index-out "$tmpdir/blocked-index" ATheory) \
    > "$tmpdir/blocked-index.json" 2> "$tmpdir/blocked-index.log" || status=$?
  if [[ $status != 1 || -s "$tmpdir/blocked-index.json" ]]; then
    cat "$tmpdir/blocked-index.log" >&2
    fail "expected plan to fail writing the load index with exit 1, got $status"
  fi
  require_grep 'Is a directory' "$tmpdir/blocked-index.log"
  expect_build "full (no plan record" "$p" "$tmpdir/machine-local-first.log" --dry-run ATheory
  expect_build "from record" "$p" "$tmpdir/machine-local-next.log" --dry-run ATheory
}

unreadable_plan_input
machine_plans_do_not_save_records
cache_miss_and_force
dry_run_then_build
warn_unreachable
tactic_timeouts
root_tactic_timeouts
generated_extra_input
generated_text_input
generator_rewrites_input
generator_removes_input
generated_script_writes_input
