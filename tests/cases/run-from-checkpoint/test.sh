#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

run_from() {
  local log=$1
  shift
  if ! (cd "$project" && "$HOLBUILD_BIN" run "$@") > "$log" 2>&1; then
    cat "$log" >&2
    exit 1
  fi
}

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
# These runs start from the deps_loaded checkpoints of a plain build; a
# pipelined theory saves none.
export HOLBUILD_PIPELINE=off
use_case_cache "$tmpdir/cache"

# A dependency package with a theory, and a .sig/.sml pair sharing one name.
lib=$tmpdir/lib
write_simple_project "$lib" lib
cat > "$lib/src/CScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "C";
val c_thm = store_thm("c_thm", ``T``, ACCEPT_TAC TRUTH);
val _ = export_theory();
SML
cat > "$lib/src/Foo.sig" <<'SML'
signature FOO = sig val value : bool end
SML
cat > "$lib/src/Foo.sml" <<'SML'
structure Foo : FOO = struct val value = true end
SML
lib_rev=$(init_git_repo "$lib")

project=$tmpdir/project
# [run].heap is a second name for the HOL base state, so a session's loaded
# state hierarchy shows whether it started from [run].heap, without building a
# separate heap.
run_heap=$tmpdir/run.heap
ln -s "$HOLDIR/bin/hol.state" "$run_heap"
write_manifest() {
  write_simple_project "$project" runfrom
  {
    cat <<TOML

[dependencies.lib]
git = "$lib"
rev = "$lib_rev"
TOML
    if [[ $1 == with-heap ]]; then
      printf '\n[run]\nheap = "%s"\n' "$run_heap"
    fi
  } >> "$project/holproject.toml"
}
write_manifest with-heap
cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
val a_thm = store_thm("a_thm", ``T``, ACCEPT_TAC TRUTH);
val _ = export_theory();
SML
cat > "$project/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib ATheory CTheory;
val _ = new_theory "B";
val b_thm = store_thm("b_thm", ``T``, ACCEPT_TAC a_thm);
val _ = export_theory();
SML

cat > "$project/src/Util.sml" <<'SML'
structure Util = struct val marker = true end
SML

# Both are targets, so both save deps_loaded checkpoints to run from.
(cd "$project" && "$HOLBUILD_BIN" build ATheory BTheory) > "$tmpdir/build.log" 2>&1 ||
  { cat "$tmpdir/build.log" >&2; exit 1; }

deps_script=$tmpdir/deps.sml
cat > "$deps_script" <<'SML'
val _ = (ATheory.a_thm; print "DEPS_LOADED_BOUND_OK\n");
val _ = (Theory.parents "B"; print "B_LOADED\n") handle _ => print "B_NOT_LOADED\n";
SML

# The saved states a session loaded, outermost first.
state_script=$tmpdir/state.sml
cat > "$state_script" <<'SML'
val _ = List.app (fn s => print ("LOADED_STATE " ^ s ^ "\n")) (PolyML.SaveState.showHierarchy ());
SML
fallback_script=$tmpdir/fallback.sml
cat > "$fallback_script" <<'SML'
val _ = print "FALLBACK_RUN_OK\n";
SML

# Fallback to [run].heap with REASON, and the session really started from it.
require_heap_fallback() {
  local name=$1
  local reason=$2
  local log=$tmpdir/$name.log
  run_from "$log" --from BTheory "$fallback_script" "$state_script"
  require_grep "holbuild: --from BTheory: $reason; starting from \[run\].heap $run_heap" "$log"
  require_grep "FALLBACK_RUN_OK" "$log"
  require_grep "LOADED_STATE $run_heap" "$log"
  require_no_grep "starting from its" "$log"
}
no_checkpoint_reason="BTheory has no current checkpoint (not built yet, restored from the cache without a local build, built with --skip-checkpoints, or removed by gc)"

# BTheory built for its current source: the session starts from its
# deps_loaded checkpoint and loads BTheory on top, so BTheory is bound before
# the script's own load, which is then a no-op.
built_script=$tmpdir/built.sml
cat > "$built_script" <<'SML'
val _ = (BTheory.b_thm; print "THEORY_BOUND_OK\n");
val _ = load "BTheory";
val _ = print "THEORY_RELOAD_OK\n";
SML
loaded_b="starting from its deps_loaded checkpoint and loading BTheory"
built_log=$tmpdir/built.log
run_from "$built_log" --from BTheory "$built_script" "$state_script"
require_grep "holbuild: --from BTheory: $loaded_b" "$built_log"
require_grep "THEORY_BOUND_OK" "$built_log"
require_grep "THEORY_RELOAD_OK" "$built_log"
require_grep "LOADED_STATE .*/BScript.sml.deps/.*/deps_loaded.save" "$built_log"

source_log=$tmpdir/source-path.log
run_from "$source_log" --from src/BScript.sml "$built_script"
require_grep "holbuild: --from src/BScript.sml: $loaded_b" "$source_log"
require_grep "THEORY_BOUND_OK" "$source_log"

repl_log=$tmpdir/repl.log
printf 'val _ = (BTheory.b_thm; print "REPL_FROM_OK\\n");\n' |
  (cd "$project" && timeout 60 "$HOLBUILD_BIN" repl --from=BTheory) > "$repl_log" 2>&1
require_grep "$loaded_b" "$repl_log"
require_grep "REPL_FROM_OK" "$repl_log"

# A --from session exports theories with the same trace settings as a plain run,
# not the build child policy its checkpoint was saved under.
trace_script=$tmpdir/trace.sml
cat > "$trace_script" <<'SML'
val flags = if Option.isSome (#lookupStruct PolyML.globalNameSpace "HOLFlags") then "HOLFlags" else "Feedback";
val _ = CompilerSpecific.quietbind
  ("val _ = print (\"HTML_DOCS=\" ^ Int.toString (" ^ flags ^ ".current_trace \"TheoryPP.include_html_docs\") ^ \"\\n\");");
SML
run_from "$tmpdir/plain-trace.log" "$trace_script"
plain_trace=$(grep -o 'HTML_DOCS=[0-9]*' "$tmpdir/plain-trace.log")
run_from "$tmpdir/from-trace.log" --from BTheory "$trace_script"
require_grep "$plain_trace" "$tmpdir/from-trace.log"

require_no_grep "holbuild: --from" "$tmpdir/plain-trace.log"

# Without --from, run and repl given scripts start from the project theory the
# scripts depend on that has the most ancestors.
load_a_script=$tmpdir/load-a.sml
cat > "$load_a_script" <<'SML'
val _ = load "ATheory";
val _ = print "LOAD_A_OK\n";
SML
load_b_script=$tmpdir/load-b.sml
cat > "$load_b_script" <<'SML'
val _ = load "BTheory";
val _ = print "LOAD_B_OK\n";
SML
inferred="(inferred from the scripts' dependencies)"
run_from "$tmpdir/infer-one.log" "$load_a_script" "$state_script"
require_grep "holbuild: --from ATheory $inferred: starting from its deps_loaded checkpoint and loading ATheory" "$tmpdir/infer-one.log"
require_grep "LOAD_A_OK" "$tmpdir/infer-one.log"
require_grep "LOADED_STATE .*/AScript.sml.deps/.*/deps_loaded.save" "$tmpdir/infer-one.log"

# BTheory has ATheory as an ancestor, so a script using both starts from BTheory.
both_script=$tmpdir/both.sml
cat > "$both_script" <<'SML'
val _ = (ATheory.a_thm; BTheory.b_thm; print "BOTH_BOUND_OK\n");
SML
run_from "$tmpdir/infer-both.log" "$both_script"
require_grep "holbuild: --from BTheory $inferred: $loaded_b" "$tmpdir/infer-both.log"
require_grep "BOTH_BOUND_OK" "$tmpdir/infer-both.log"

# An explicit --from overrides the inferred theory.
run_from "$tmpdir/infer-override.log" --from ATheory "$load_b_script"
require_grep "holbuild: --from ATheory: starting from its deps_loaded checkpoint and loading ATheory" "$tmpdir/infer-override.log"
require_grep "LOAD_B_OK" "$tmpdir/infer-override.log"
require_no_grep "inferred" "$tmpdir/infer-override.log"

infer_repl_log=$tmpdir/infer-repl.log
printf 'val _ = (BTheory.b_thm; print "REPL_INFER_OK\\n");\n' |
  (cd "$project" && timeout 60 "$HOLBUILD_BIN" repl "$load_b_script") > "$infer_repl_log" 2>&1
require_grep "holbuild: --from BTheory $inferred: $loaded_b" "$infer_repl_log"
require_grep "REPL_INFER_OK" "$infer_repl_log"

bare_repl_log=$tmpdir/bare-repl.log
printf 'val _ = print "BARE_REPL_OK\\n";\n' |
  (cd "$project" && timeout 60 "$HOLBUILD_BIN" repl) > "$bare_repl_log" 2>&1
require_grep "BARE_REPL_OK" "$bare_repl_log"
require_no_grep "holbuild: --from" "$bare_repl_log"

# After the project directory moves, deps_loaded still loads, but BTheory's
# objects name the old directory: the session warns and keeps its ancestors.
moved=$tmpdir/moved
mv "$project" "$moved"
moved_log=$tmpdir/moved.log
if ! (cd "$moved" && "$HOLBUILD_BIN" run --from BTheory "$deps_script") > "$moved_log" 2>&1; then
  cat "$moved_log" >&2
  exit 1
fi
require_grep "holbuild: --from BTheory: $loaded_b" "$moved_log"
require_grep "holbuild: could not load BTheory: .*; continuing with its ancestors loaded" "$moved_log"
require_grep "DEPS_LOADED_BOUND_OK" "$moved_log"
require_grep "B_NOT_LOADED" "$moved_log"
mv "$moved" "$project"

# Only BTheory is stale: its ancestors come from deps_loaded.
sed -i 's/^val _ = export_theory();$/val b2_thm = store_thm("b2_thm", ``T``, ACCEPT_TAC TRUTH);\nval _ = export_theory();/' \
  "$project/src/BScript.sml"
deps_log=$tmpdir/deps.log
run_from "$deps_log" --from BTheory "$deps_script"
require_grep "holbuild: --from BTheory: it is not built for its current source; starting from its deps_loaded checkpoint, which has only its ancestors loaded" "$deps_log"
require_grep "DEPS_LOADED_BOUND_OK" "$deps_log"
require_grep "B_NOT_LOADED" "$deps_log"

# A stale dependency invalidates both checkpoints.
sed -i 's/ACCEPT_TAC TRUTH);/ACCEPT_TAC TRUTH);\nval a2_thm = store_thm("a2_thm", ``T``, ACCEPT_TAC TRUTH);/' \
  "$project/src/AScript.sml"
require_heap_fallback stale "the dependencies or HOL toolchain of BTheory changed since its checkpoints were saved"

# A cache hit leaves no checkpoint at all.
(cd "$project" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/rebuild.log" 2>&1 ||
  { cat "$tmpdir/rebuild.log" >&2; exit 1; }
rm -rf "$project/.holbuild"
(cd "$project" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/cache-hit.log" 2>&1 ||
  { cat "$tmpdir/cache-hit.log" >&2; exit 1; }
require_heap_fallback cache "$no_checkpoint_reason"

# A static error keeps deps_loaded; once the source is reverted, a session
# starts from it.
sed -i 's/^val _ = export_theory();$/val b3_thm = store_thm("b3_thm", ``T``, ACCEPT_TAC TRUTH);\nval _ = export_theory();/' \
  "$project/src/BScript.sml"
(cd "$project" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/fresh.log" 2>&1 ||
  { cat "$tmpdir/fresh.log" >&2; exit 1; }
run_from "$tmpdir/fresh-run.log" --from BTheory "$built_script"
require_grep "$loaded_b" "$tmpdir/fresh-run.log"
cp "$project/src/BScript.sml" "$tmpdir/BScript.sml.good"
sed -i 's/^val _ = export_theory();$/val bad : int = "typo";\nval _ = export_theory();/' \
  "$project/src/BScript.sml"
if (cd "$project" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/static-error.log" 2>&1; then
  echo "build accepted a static error" >&2
  exit 1
fi
cp "$tmpdir/BScript.sml.good" "$project/src/BScript.sml"
reverted_log=$tmpdir/reverted.log
run_from "$reverted_log" --from BTheory "$deps_script"
require_grep "starting from its deps_loaded checkpoint" "$reverted_log"
require_grep "DEPS_LOADED_BOUND_OK" "$reverted_log"

# gc removes the checkpoints of a successful build.  The edit makes the
# build a cache miss, which saves checkpoints.
sed -i 's/^val _ = export_theory();$/val b4_thm = store_thm("b4_thm", ``T``, ACCEPT_TAC TRUTH);\nval _ = export_theory();/' \
  "$project/src/BScript.sml"
(cd "$project" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/pre-gc.log" 2>&1 ||
  { cat "$tmpdir/pre-gc.log" >&2; exit 1; }
run_from "$tmpdir/pre-gc-run.log" --from BTheory "$built_script"
require_grep "$loaded_b" "$tmpdir/pre-gc-run.log"
(cd "$project" && "$HOLBUILD_BIN" gc --clean-only --retention-days 0) > "$tmpdir/gc.log" 2>&1 ||
  { cat "$tmpdir/gc.log" >&2; exit 1; }
require_heap_fallback gc "$no_checkpoint_reason"

# A build with --skip-checkpoints saves none.
sed -i 's/^val _ = export_theory();$/val b5_thm = store_thm("b5_thm", ``T``, ACCEPT_TAC TRUTH);\nval _ = export_theory();/' \
  "$project/src/BScript.sml"
(cd "$project" && "$HOLBUILD_BIN" build --skip-checkpoints BTheory) > "$tmpdir/skip.log" 2>&1 ||
  { cat "$tmpdir/skip.log" >&2; exit 1; }
require_heap_fallback skip "$no_checkpoint_reason"

# An inferred theory without a checkpoint falls back like an explicit --from.
infer_fallback_log=$tmpdir/infer-fallback.log
run_from "$infer_fallback_log" "$load_b_script"
require_grep "holbuild: --from BTheory $inferred: $no_checkpoint_reason; starting from \[run\].heap $run_heap" "$infer_fallback_log"
require_grep "LOAD_B_OK" "$infer_fallback_log"

(cd "$project" && "$HOLBUILD_BIN" build --force=theory --no-cache --tool-cache session BTheory) > "$tmpdir/tool-cache.log" 2>&1 ||
  { cat "$tmpdir/tool-cache.log" >&2; exit 1; }
tool_run_log=$tmpdir/tool-cache-run.log
run_from "$tool_run_log" --from BTheory "$built_script"
require_grep "$loaded_b" "$tool_run_log"
require_grep "THEORY_BOUND_OK" "$tool_run_log"
tool_repl_log=$tmpdir/tool-cache-repl.log
printf 'val _ = (BTheory.b_thm; print "REPL_FROM_OK\\n");\n' |
  (cd "$project" && timeout 60 "$HOLBUILD_BIN" repl --from=BTheory) > "$tool_repl_log" 2>&1
require_grep "$loaded_b" "$tool_repl_log"
require_grep "REPL_FROM_OK" "$tool_repl_log"
printf '\n(* changed ancestor *)\n' >> "$project/src/AScript.sml"
require_heap_fallback tool-cache-stale "the dependencies or HOL toolchain of BTheory changed since its checkpoints were saved"

# Dependency-package theories have no checkpoints.
dependency_log=$tmpdir/dependency.log
run_from "$dependency_log" --from CTheory "$fallback_script"
require_grep "holbuild: --from CTheory: CTheory is in dependency package lib; holbuild keeps checkpoints only for root-package theories; starting from \[run\].heap $run_heap" "$dependency_log"
require_grep "FALLBACK_RUN_OK" "$dependency_log"

# Without [run].heap the fallback is the HOL base state.
write_manifest without-heap
base_log=$tmpdir/base.log
run_from "$base_log" --from BTheory "$fallback_script" "$state_script"
require_grep "holbuild: --from BTheory: .*; starting from the HOL base state$" "$base_log"
require_grep "FALLBACK_RUN_OK" "$base_log"
require_grep "LOADED_STATE .*/bin/hol.state$" "$base_log"
require_no_grep "LOADED_STATE $run_heap" "$base_log"

# A source the analysis rejects makes inference fall back instead of failing
# the run.
cat > "$project/src/BrokenScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = load "NoSuchModuleAnywhere";
val _ = new_theory "Broken";
val _ = export_theory();
SML
broken_script=$tmpdir/broken.sml
cat > "$broken_script" <<'SML'
val _ = (load "BrokenTheory"; print "BROKEN_LOADED\n") handle _ => print "BROKEN_LOAD_FAILED_OK\n";
SML
broken_log=$tmpdir/broken.log
run_from "$broken_log" "$broken_script"
require_grep "holbuild: could not infer --from from the scripts' dependencies: .*; starting from the HOL base state$" "$broken_log"
require_grep "BROKEN_LOAD_FAILED_OK" "$broken_log"
rm "$project/src/BrokenScript.sml"

expect_run_failure() {
  local name=$1
  local message=$2
  shift 2
  local log=$tmpdir/$name.log
  if (cd "$project" && "$HOLBUILD_BIN" run "$@" "$fallback_script") > "$log" 2>&1; then
    echo "run accepted $*" >&2
    exit 1
  fi
  require_grep "$message" "$log"
  require_no_grep "FALLBACK_RUN_OK" "$log"
}
expect_run_failure unknown "holbuild: --from MissingTheory: unknown build target: MissingTheory" \
  --from MissingTheory
expect_run_failure unknown-path \
  "holbuild: --from src/MissingScript.sml: build target path is not a known source: src/MissingScript.sml" \
  --from src/MissingScript.sml
expect_run_failure library "holbuild: --from requires a theory target, not Util" --from Util
expect_run_failure sig-pair "holbuild: --from requires a theory target, not Foo" --from Foo
expect_run_failure twice "holbuild: --from given more than once" --from BTheory --from=BTheory
expect_run_failure empty "holbuild: --from requires THEORY" --from=
