#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
_HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT

write_empty_project() {
  cat > "$1/holproject.toml" <<TOML
$(write_schema2_prelude)

[project]
name = "$2"

[build]
members = []
TOML
}

write_checkpoint_budget() {
  printf '%s\n' '[build]' 'checkpoint_limit_gb = 1' "${@:2}" > "$1/.holconfig.toml"
}

project=$tmpdir/project
cache=$tmpdir/cache
mkdir -p \
  "$project/.holbuild/stage/old-stage" \
  "$project/.holbuild/logs" \
  "$project/.holbuild/action-specs" \
  "$project/.holbuild/run-specs" \
  "$project/.holbuild/checkpoints/pkg/src/theory.deps/key" \
  "$cache/tmp/old" \
  "$cache/actions/old" \
  "$cache/blobs" \
  "$cache/theory-modules"

write_empty_project "$project" gc

printf 'stage residue\n' > "$project/.holbuild/stage/old-stage/file"
printf 'old log\n' > "$project/.holbuild/logs/old.log"
printf 'action spec\n' > "$project/.holbuild/action-specs/old"
printf 'run spec\n' > "$project/.holbuild/run-specs/old"
printf 'checkpoint\n' > "$project/.holbuild/checkpoints/pkg/src/theory.deps/key/deps_loaded.save"
printf 'ok\n' > "$project/.holbuild/checkpoints/pkg/src/theory.deps/key/deps_loaded.save.ok"
printf 'meta\n' > "$project/.holbuild/checkpoints/pkg/src/theory.deps/key/deps_loaded.save.meta"
printf 'prefix\n' > "$project/.holbuild/checkpoints/pkg/src/theory.deps/key/deps_loaded.save.prefix"
printf 'tmp\n' > "$cache/tmp/old/file"
printf 'holbuild-cache-action-v2\nblob dat deadbeef\n' > "$cache/actions/old/manifest"
printf 'blob\n' > "$cache/blobs/deadbeef"
printf 'module\n' > "$cache/theory-modules/deadbeef.pmo"

# The original spine can be older than the loose failed prefix that uses it.
loose_leaf="$project/.holbuild/checkpoints/pkg/src/loose_failed_prefix.save"
touch "$loose_leaf" "$loose_leaf.spine.save"
touch -t 200001010000 "$loose_leaf.spine.save"
(cd "$project" && "$HOLBUILD_BIN" gc --clean-only --retention-days 1) > "$tmpdir/loose-prefix-gc.log" 2>&1
require_file "$loose_leaf"
require_file "$loose_leaf.spine.save"

gc_log=$tmpdir/gc.log
(cd "$project" && env -u HOLDIR -u HOLBUILD_HOLDIR HOLBUILD_CACHE="$tmpdir/ignored-cache" \
  "$HOLBUILD_BIN" --cache-dir "$cache" gc --retention-days 0) > "$gc_log" 2>&1

require_grep "project clean: removed" "$gc_log"
require_grep " action_specs=1 run_specs=1 " "$gc_log"
require_grep "checkpoint_gb_initial=" "$gc_log"
require_grep "checkpoint_gb_before=" "$gc_log"
require_grep "checkpoint_gb_after=" "$gc_log"
require_grep "checkpoint_max_gb=" "$gc_log"
require_grep "cache gc: removed" "$gc_log"
require_no_file "$cache/theory-modules/deadbeef.pmo"
[[ ! -e "$project/.holbuild/stage/old-stage" ]] || { echo "gc left stale stage dir" >&2; exit 1; }
[[ ! -e "$project/.holbuild/logs/old.log" ]] || { echo "gc left stale log" >&2; exit 1; }
require_no_file "$project/.holbuild/action-specs/old"
require_no_file "$project/.holbuild/run-specs/old"
if find "$project/.holbuild/checkpoints" -type f -print -quit 2>/dev/null | grep -q .; then
  if find "$project/.holbuild/checkpoints" -type f \
      ! -name .index-v2 ! -name .index-v2.tmp -print -quit 2>/dev/null | grep -q .; then
    echo "gc left stale checkpoint artifacts" >&2
    exit 1
  fi
fi
require_file "$project/.holbuild/checkpoints/.index-v2"
require_grep "holbuild-checkpoint-index-v2" "$project/.holbuild/checkpoints/.index-v2"
printf 'not an index\n' > "$project/.holbuild/checkpoints/.index-v2"
(cd "$project" && "$HOLBUILD_BIN" gc --clean-only --retention-days 0) > "$tmpdir/corrupt-index-gc.log" 2>&1
require_grep "holbuild-checkpoint-index-v2" "$project/.holbuild/checkpoints/.index-v2"

index_budget_project=$tmpdir/index-budget-project
index_budget_family="$index_budget_project/.holbuild/checkpoints/index-budget/src/OldScript.sml"
mkdir -p "$index_budget_project/.holbuild/checkpoints/index-budget/src/OldScript.sml.deps/old"
write_empty_project "$index_budget_project" index-budget
write_checkpoint_budget "$index_budget_project"
truncate -s 2G "$index_budget_family.deps/old/deps_loaded.save"
printf 'ok\n' > "$index_budget_family.deps/old/deps_loaded.save.ok"
cat > "$index_budget_project/.holbuild/checkpoints/.index-v2" <<EOF_INDEX
holbuild-checkpoint-index-v2
root=$index_budget_project/.holbuild/checkpoints
created_by=holbuild
family	$index_budget_family	1	2147483651
EOF_INDEX
(cd "$index_budget_project" && "$HOLBUILD_BIN" build) > "$tmpdir/index-budget.log" 2>&1
require_grep "checkpoint budget: .*evicted=" "$tmpdir/index-budget.log"
if [[ -e "$index_budget_family.deps/old" ]]; then
  echo "index-based checkpoint budget did not evict stale indexed family" >&2
  exit 1
fi

# An older writer left a large prefix sidecar outside the still-valid index.
drift_project=$tmpdir/index-drift-project
drift_actual_family="$drift_project/.holbuild/checkpoints/index-drift/src/ActualScript.sml"
drift_indexed_family="$drift_project/.holbuild/checkpoints/index-drift/src/IndexedScript.sml"
drift_prefix="$drift_actual_family.theorems/key/proof/prefix/actual_failed_prefix.save.prefix"
drift_indexed_save="$drift_indexed_family.deps/key/deps_loaded.save"
mkdir -p "$(dirname "$drift_prefix")" "$(dirname "$drift_indexed_save")"
write_empty_project "$drift_project" index-drift
write_checkpoint_budget "$drift_project"
truncate -s 2G "$drift_prefix"
touch -t 200001010000 "$drift_prefix"
printf 'indexed\n' > "$drift_indexed_save"
printf 'ok\n' > "$drift_indexed_save.ok"
cat > "$drift_project/.holbuild/checkpoints/.index-v2" <<EOF_INDEX
holbuild-checkpoint-index-v2
root=$drift_project/.holbuild/checkpoints
created_by=holbuild
family	$drift_indexed_family	1	11
EOF_INDEX
(cd "$drift_project" && "$HOLBUILD_BIN" build) > "$tmpdir/index-drift.log" 2>&1
require_grep "checkpoint budget: .*evicted=1" "$tmpdir/index-drift.log"
if [[ -e "$drift_prefix" ]]; then
  echo "checkpoint budget trusted an incomplete index or ignored a large prefix sidecar" >&2
  exit 1
fi
require_file "$drift_indexed_save"
if ! grep -q "IndexedScript.sml" "$drift_project/.holbuild/checkpoints/.index-v2"; then
  echo "recovered checkpoint index lost its valid indexed family" >&2
  exit 1
fi
if grep -q "ActualScript.sml" "$drift_project/.holbuild/checkpoints/.index-v2"; then
  echo "recovered checkpoint index retained its evicted unindexed family" >&2
  exit 1
fi

# The read-only directory prevents removal only for an unprivileged user.
delete_failure_project=$tmpdir/delete-failure-project
delete_failure_family="$delete_failure_project/.holbuild/checkpoints/delete-failure/src/UndeletableScript.sml"
mkdir -p "$delete_failure_family.deps/old"
write_empty_project "$delete_failure_project" delete-failure
write_checkpoint_budget "$delete_failure_project"
truncate -s 2G "$delete_failure_family.deps/old/deps_loaded.save"
printf 'ok\n' > "$delete_failure_family.deps/old/deps_loaded.save.ok"
chmod a-w "$delete_failure_family.deps/old"
if [[ $EUID -ne 0 ]]; then
  (cd "$delete_failure_project" && "$HOLBUILD_BIN" build) > "$tmpdir/delete-failure.log" 2>&1
  require_grep "could not completely evict checkpoint family: .*UndeletableScript.sml" "$tmpdir/delete-failure.log"
  require_grep "checkpoint budget still exceeds limit after eviction" "$tmpdir/delete-failure.log"
  require_file "$delete_failure_family.deps/old/deps_loaded.save"
  require_grep "UndeletableScript.sml" "$delete_failure_project/.holbuild/checkpoints/.index-v2"
fi
chmod u+w "$delete_failure_family.deps/old"
rm -rf "$delete_failure_family.deps"
[[ ! -e "$cache/tmp/old" ]] || { echo "gc left stale cache tmp" >&2; exit 1; }
[[ ! -e "$cache/actions/old" ]] || { echo "gc left stale cache action" >&2; exit 1; }
cut -f5,6 "$cache/action-locks/manifests.journal-v1" | grep -qx $'stale\told'
[[ ! -e "$cache/blobs/deadbeef" ]] || { echo "gc left stale cache blob" >&2; exit 1; }


clean_only_project=$tmpdir/clean-only-project
clean_only_cache=$tmpdir/clean-only-cache
mkdir -p "$clean_only_project/.holbuild/stage/old" "$clean_only_cache/tmp/old"
write_empty_project "$clean_only_project" gc-clean-only
printf 'stage residue\n' > "$clean_only_project/.holbuild/stage/old/file"
printf 'cache residue\n' > "$clean_only_cache/tmp/old/file"
(cd "$clean_only_project" && env -u HOLDIR -u HOLBUILD_HOLDIR HOLBUILD_CACHE="$tmpdir/ignored-clean-only-cache" \
  "$HOLBUILD_BIN" --cache-dir "$clean_only_cache" gc --clean-only --retention-days 0) > "$tmpdir/clean-only.log" 2>&1
require_grep "project clean: removed" "$tmpdir/clean-only.log"
require_grep "checkpoint_gb_before=" "$tmpdir/clean-only.log"
if grep -q "cache gc:" "$tmpdir/clean-only.log"; then
  echo "--clean-only ran cache gc" >&2
  exit 1
fi
[[ ! -e "$clean_only_project/.holbuild/stage/old" ]] || { echo "--clean-only left project stage" >&2; exit 1; }
[[ -e "$clean_only_cache/tmp/old" ]] || { echo "--clean-only removed cache state" >&2; exit 1; }

budget_project=$tmpdir/budget-project
budget_family="$budget_project/.holbuild/checkpoints/checkpoint-budget/src/BadScript.sml"
mkdir -p \
  "$budget_family.deps/old-deps-key" \
  "$budget_family.theorems/old-deps-key/proof_ir_v3/old-prefix"
write_simple_project "$budget_project" checkpoint-budget
write_checkpoint_budget "$budget_project"
cat > "$budget_project/src/BadScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Bad";
val _ = raise Fail "forced failure after stale checkpoint budget fixture";
SML
truncate -s 2G "$budget_family.deps/old-deps-key/deps_loaded.save"
printf 'ok\n' > "$budget_family.deps/old-deps-key/deps_loaded.save.ok"
printf 'child\n' > "$budget_family.theorems/old-deps-key/proof_ir_v3/old-prefix/first_context.save"
printf 'child ok\n' > "$budget_family.theorems/old-deps-key/proof_ir_v3/old-prefix/first_context.save.ok"
touch -d '2 days ago' \
  "$budget_family.deps/old-deps-key/deps_loaded.save" \
  "$budget_family.deps/old-deps-key/deps_loaded.save.ok" \
  "$budget_family.theorems/old-deps-key/proof_ir_v3/old-prefix/first_context.save" \
  "$budget_family.theorems/old-deps-key/proof_ir_v3/old-prefix/first_context.save.ok"
if (cd "$budget_project" && "$HOLBUILD_BIN" build BadTheory) > "$tmpdir/budget.log" 2>&1; then
  echo "checkpoint budget failure fixture unexpectedly succeeded" >&2
  exit 1
fi
require_grep "checkpoint budget: .*evicted=" "$tmpdir/budget.log"
require_grep "checkpoint_gb_before=" "$tmpdir/budget.log"
require_grep "checkpoint_gb_after=" "$tmpdir/budget.log"
require_grep "checkpoint_limit_gb=1" "$tmpdir/budget.log"
if [[ -e "$budget_family.deps/old-deps-key" || -e "$budget_family.theorems/old-deps-key" ]]; then
  echo "checkpoint budget evicted stale parent/child heap family only partially" >&2
  exit 1
fi

failure_index_project=$tmpdir/failure-index-project
write_simple_project "$failure_index_project" checkpoint-failure-index
cat > "$failure_index_project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
val first = Q.store_thm ("first", `T`, rw []);
val bad = Q.store_thm ("bad", `T`, ALL_TAC THEN FAIL_TAC "forced checkpoint index failure");
val _ = export_theory ();
SML
if (cd "$failure_index_project" && "$HOLBUILD_BIN" build ATheory) > "$tmpdir/failure-index.log" 2>&1; then
  echo "checkpoint failure index fixture unexpectedly succeeded" >&2
  exit 1
fi
require_file "$failure_index_project/.holbuild/checkpoints/.index-v2"
require_grep "checkpoint-failure-index/src/AScript.sml" "$failure_index_project/.holbuild/checkpoints/.index-v2"

deep_watch_project=$tmpdir/deep-watch-budget-project
deep_watch_family="$deep_watch_project/.holbuild/checkpoints/deep-watch/deep/nested/GeneratedScript.sml"
deep_watch_marker="$deep_watch_family.deps/key/deps_loaded.save.ok"
mkdir -p "$deep_watch_project/deep/nested" "$(dirname "$deep_watch_family")"
cat > "$deep_watch_project/holproject.toml" <<TOML
$(write_schema2_prelude)

[project]
name = "deep-watch"

[build]
members = ["deep"]
TOML
write_checkpoint_budget "$deep_watch_project" 'jobs = 1'
cat > "$deep_watch_project/deep/nested/TriggerScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Trigger";
val _ = export_theory();
val _ = OS.Process.system "mkdir -p $deep_watch_family.deps/key && truncate -s 2G $deep_watch_family.deps/key/deps_loaded.save && printf ok > $deep_watch_marker";
SML
cat > "$deep_watch_project/deep/nested/CheckScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Check";
val _ = load "TriggerTheory";
val _ =
  if OS.FileSys.access("$deep_watch_marker", []) then
    raise Fail "deep generated checkpoint budget was not enforced"
  else raise Fail "forced failure after deep generated checkpoint budget check";
SML
if (cd "$deep_watch_project" && "$HOLBUILD_BIN" build CheckTheory) > "$tmpdir/deep-watch-budget.log" 2>&1; then
  echo "deep watch checkpoint budget fixture unexpectedly succeeded" >&2
  exit 1
fi
require_grep "checkpoint budget: .*evicted=" "$tmpdir/deep-watch-budget.log"
require_grep "forced failure after deep generated checkpoint budget check" "$tmpdir/deep-watch-budget.log"
if grep -q "deep generated checkpoint budget was not enforced" "$tmpdir/deep-watch-budget.log"; then
  echo "checkpoint budget missed a generated family in a pre-existing deep directory" >&2
  exit 1
fi

mid_project=$tmpdir/mid-budget-project
mid_family="$mid_project/.holbuild/checkpoints/mid-budget-generated/src/generated"
write_simple_project "$mid_project" mid-budget
write_checkpoint_budget "$mid_project" 'jobs = 1'
cat > "$mid_project/src/FirstScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "First";
val _ = export_theory();
val _ = OS.Process.system "mkdir -p $mid_family.deps/key && truncate -s 2G $mid_family.deps/key/deps_loaded.save";
val out = TextIO.openOut "$mid_family.deps/key/deps_loaded.save.ok";
val _ = (TextIO.output(out, "ok\\n"); TextIO.closeOut out);
SML
cat > "$mid_project/src/SecondScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Second";
val _ = load "FirstTheory";
val _ =
  if OS.FileSys.access("$mid_family.deps/key/deps_loaded.save.ok", []) then
    raise Fail "mid-build checkpoint budget was not enforced"
  else raise Fail "forced failure after mid-build budget check";
SML
if (cd "$mid_project" && "$HOLBUILD_BIN" build SecondTheory) > "$tmpdir/mid-budget.log" 2>&1; then
  echo "mid-build checkpoint budget fixture unexpectedly succeeded" >&2
  exit 1
fi
require_grep "checkpoint budget: .*evicted=" "$tmpdir/mid-budget.log"
require_grep "forced failure after mid-build budget check" "$tmpdir/mid-budget.log"
if grep -q "mid-build checkpoint budget was not enforced" "$tmpdir/mid-budget.log"; then
  echo "checkpoint budget was not enforced between serial nodes" >&2
  exit 1
fi

protected_project=$tmpdir/protected-active-project
protected_cache=$tmpdir/protected-active-cache
tool_dir_hash=$(printf %s "$protected_cache/tool-cache/persistent" | sha256sum | cut -d' ' -f1)
protected_slow_family="$protected_project/.holbuild/checkpoints/protected-active/src/SlowScript.sml.tools-$tool_dir_hash"
protected_live="$protected_slow_family.deps/live/deps_loaded.save"
write_simple_project "$protected_project" protected-active
write_checkpoint_budget "$protected_project" 'jobs = 3'
cat > "$protected_project/src/SlowScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Slow";
val _ = export_theory();
val _ = OS.Process.system "mkdir -p $protected_slow_family.deps/live && truncate -s 2G $protected_live && printf ok > $protected_live.ok";
val _ = OS.Process.sleep (Time.fromSeconds 6);
SML
cat > "$protected_project/src/FastScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Fast";
val _ = OS.Process.sleep (Time.fromSeconds 2);
val _ = export_theory();
SML
cat > "$protected_project/src/ThirdScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Third";
val _ = load "FastTheory";
val _ =
  if OS.FileSys.access("$protected_live.ok", []) then
    raise Fail "protected active family survived"
  else
    raise Fail "protected active family was evicted";
SML
if (cd "$protected_project" && "$HOLBUILD_BIN" --cache-dir "$protected_cache" \
  build --tool-cache persistent --force=project --no-cache) > "$tmpdir/protected-active.log" 2>&1; then
  echo "protected active family fixture unexpectedly succeeded" >&2
  exit 1
fi
require_grep "checkpoint budget: .*checkpoint_limit_gb=1" "$tmpdir/protected-active.log"
require_grep "protected active family survived" "$tmpdir/protected-active.log"
if grep -q "protected active family was evicted" "$tmpdir/protected-active.log"; then
  echo "checkpoint budget evicted an active protected family" >&2
  exit 1
fi

dependency_project=$tmpdir/evict-completed-dependency-project
dependency_family="$dependency_project/.holbuild/checkpoints/evict-completed-dependency/src/DependencyScript.sml"
dependency_live="$dependency_family.deps/live/deps_loaded.save"
dependency_slow_started=$tmpdir/evict-completed-dependency-slow-started
mkdir -p "$dependency_family.deps/seed"
write_simple_project "$dependency_project" evict-completed-dependency
write_checkpoint_budget "$dependency_project" 'jobs = 2'
printf 'seed\n' > "$dependency_family.deps/seed/deps_loaded.save"
printf 'ok\n' > "$dependency_family.deps/seed/deps_loaded.save.ok"
cat > "$dependency_project/src/DependencyScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Dependency";
val _ = export_theory();
val _ = OS.Process.system "mkdir -p $dependency_family.deps/live && truncate -s 2G $dependency_live && printf ok > $dependency_live.ok";
SML
cat > "$dependency_project/src/SlowDependentScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "SlowDependent";
val _ = load "DependencyTheory";
val started = TextIO.openOut "$dependency_slow_started";
val _ = (TextIO.output(started, "started\n"); TextIO.closeOut started);
val _ = OS.Process.sleep (Time.fromSeconds 4);
val _ =
  if OS.FileSys.access("$dependency_live.ok", []) then
    raise Fail "completed dependency family remained protected"
  else ();
val _ = export_theory();
SML
cat > "$dependency_project/src/TriggerScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Trigger";
val _ =
  let
    fun wait 0 = raise Fail "dependent did not start"
      | wait remaining =
          if OS.FileSys.access("$dependency_slow_started", []) then ()
          else (OS.Process.sleep (Time.fromMilliseconds 20); wait (remaining - 1))
  in
    wait 300
  end;
val _ = export_theory();
SML
# Dependency must build plainly: a pipelined Dependency is still committing,
# so not yet completed, while SlowDependent runs on its outline.
if ! (cd "$dependency_project" && HOLBUILD_PIPELINE=off "$HOLBUILD_BIN" build --force=project --no-cache) > "$tmpdir/evict-completed-dependency.log" 2>&1; then
  echo "completed dependency checkpoint family was retained while its dependent was active" >&2
  cat "$tmpdir/evict-completed-dependency.log" >&2
  exit 1
fi
require_grep "checkpoint budget: .*checkpoint_limit_gb=1" "$tmpdir/evict-completed-dependency.log"
if [[ -e "$dependency_live.ok" ]]; then
  echo "checkpoint budget retained a completed dependency family" >&2
  exit 1
fi

gate_project=$tmpdir/checkpoint-maintenance-gate-project
gate_family="$gate_project/.holbuild/checkpoints/checkpoint-maintenance-gate/src/DependentScript.sml"
gate_trash="$gate_project/.holbuild/checkpoints/checkpoint-maintenance-gate/src/TrashScript.sml"
gate_sync=$tmpdir/checkpoint-maintenance
gate_started=$tmpdir/checkpoint-maintenance-dependent-started
gate_live="$gate_family.deps/live/deps_loaded.save"
mkdir -p "$gate_family.deps/seed"
write_simple_project "$gate_project" checkpoint-maintenance-gate
write_checkpoint_budget "$gate_project" 'jobs = 2'
printf 'seed\n' > "$gate_family.deps/seed/deps_loaded.save"
printf 'ok\n' > "$gate_family.deps/seed/deps_loaded.save.ok"
cat > "$gate_project/src/TriggerScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Trigger";
val _ = export_theory();
val _ = OS.Process.system "mkdir -p $gate_trash.deps/old && truncate -s 2G $gate_trash.deps/old/deps_loaded.save && printf ok > $gate_trash.deps/old/deps_loaded.save.ok && touch -d '2 days ago' $gate_trash.deps/old/deps_loaded.save $gate_trash.deps/old/deps_loaded.save.ok";
SML
cat > "$gate_project/src/DependentScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Dependent";
val _ = load "TriggerTheory";
val started = TextIO.openOut "$gate_started";
val _ = (TextIO.output(started, "started\n"); TextIO.closeOut started);
val _ = OS.Process.system "mkdir -p $gate_family.deps/live && truncate -s 2G $gate_live && printf ok > $gate_live.ok";
val _ = OS.Process.sleep (Time.fromSeconds 1);
val _ =
  if OS.FileSys.access("$gate_live.ok", []) then ()
  else raise Fail "dependent checkpoint family was evicted while active";
val _ = export_theory();
SML
# Trigger must build plainly: a pipelined commit saves no checkpoints and so
# runs no checkpoint maintenance.
(
  cd "$gate_project"
  HOLBUILD_PIPELINE=off HOLBUILD_TEST_CHECKPOINT_BUDGET_GATE="$gate_sync" \
    "$HOLBUILD_BIN" build --force=project --no-cache
) > "$tmpdir/checkpoint-maintenance-gate.log" 2>&1 &
gate_pid=$!
gate_seen=0
for _ in $(seq 1 300); do
  if [[ -e "$gate_sync.active" ]]; then
    gate_seen=1
    break
  fi
  if ! kill -0 "$gate_pid" 2>/dev/null; then
    break
  fi
  sleep 0.1
done
if [[ "$gate_seen" -ne 1 ]]; then
  touch "$gate_sync.release"
  wait "$gate_pid" || true
  echo "checkpoint maintenance fixture did not enter the budget pass" >&2
  exit 1
fi
sleep 1
if [[ -e "$gate_started" ]]; then
  touch "$gate_sync.release"
  wait "$gate_pid" || true
  echo "dependent started while checkpoint maintenance was active" >&2
  exit 1
fi
touch "$gate_sync.release"
if ! wait "$gate_pid"; then
  echo "checkpoint maintenance fixture failed" >&2
  cat "$tmpdir/checkpoint-maintenance-gate.log" >&2
  exit 1
fi
require_file "$gate_started"
require_grep "checkpoint budget: .*checkpoint_limit_gb=1" "$tmpdir/checkpoint-maintenance-gate.log"
if [[ -e "$gate_family.deps" ]]; then
  echo "final checkpoint budget enforcement retained the completed dependent family" >&2
  exit 1
fi

protected_empty_project=$tmpdir/protected-empty-active-project
protected_empty_slow_family="$protected_empty_project/.holbuild/checkpoints/protected-empty-active/src/SlowScript.sml"
protected_empty_old_family="$protected_empty_project/.holbuild/checkpoints/protected-empty-active/src/OldScript.sml"
protected_empty_live_dir="$protected_empty_slow_family.deps/live"
mkdir -p "$protected_empty_old_family.deps/old"
write_simple_project "$protected_empty_project" protected-empty-active
write_checkpoint_budget "$protected_empty_project" 'jobs = 3'
truncate -s 2G "$protected_empty_old_family.deps/old/deps_loaded.save"
printf 'ok\n' > "$protected_empty_old_family.deps/old/deps_loaded.save.ok"
cat > "$protected_empty_project/src/SlowScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Slow";
val _ = export_theory();
val _ = OS.Process.system "mkdir -p $protected_empty_live_dir";
val _ = OS.Process.sleep (Time.fromSeconds 6);
SML
cat > "$protected_empty_project/src/FastScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Fast";
val _ = OS.Process.sleep (Time.fromSeconds 2);
val _ = export_theory();
SML
cat > "$protected_empty_project/src/ThirdScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Third";
val _ = load "FastTheory";
val _ =
  if OS.FileSys.isDir "$protected_empty_live_dir" then
    raise Fail "protected active empty family survived"
  else
    raise Fail "protected active empty family was pruned";
SML
if (cd "$protected_empty_project" && "$HOLBUILD_BIN" build --force=project --no-cache) > "$tmpdir/protected-empty-active.log" 2>&1; then
  echo "protected empty active family fixture unexpectedly succeeded" >&2
  exit 1
fi
require_grep "checkpoint budget: .*checkpoint_limit_gb=1" "$tmpdir/protected-empty-active.log"
require_grep "protected active empty family survived" "$tmpdir/protected-empty-active.log"
if grep -q "protected active empty family was pruned" "$tmpdir/protected-empty-active.log"; then
  echo "checkpoint budget pruned an active protected empty family" >&2
  exit 1
fi

scan_project=$tmpdir/scan-project
write_simple_project "$scan_project" scan-project
cat > "$scan_project/src/ScanScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Scan";
val _ = export_theory();
SML
(cd "$scan_project" && "$HOLBUILD_BIN" build ScanTheory) > "$tmpdir/scan-first.log" 2>&1
require_file "$scan_project/.holbuild/checkpoints/.index-v2"
scan_counter=$tmpdir/checkpoint-scan-counter.log
rm -f "$scan_counter"
(cd "$scan_project" && HOLBUILD_CHECKPOINT_SCAN_COUNTER="$scan_counter" "$HOLBUILD_BIN" build ScanTheory) > "$tmpdir/scan-second.log" 2>&1
if [[ -s "$scan_counter" ]]; then
  echo "up-to-date build performed recursive checkpoint scan despite valid index" >&2
  exit 1
fi

# A failed atomic index write must leave the dirty marker behind.  Otherwise a
# later build trusts the last valid-but-stale index and can let checkpoint data
# grow past the configured budget after ENOSPC or another persistence failure.
mkdir "$scan_project/.holbuild/checkpoints/.index-v2.tmp"
(cd "$scan_project" && "$HOLBUILD_BIN" build --force=project --no-cache ScanTheory) > "$tmpdir/scan-index-write-failure.log" 2>&1
require_grep "could not finalize checkpoint index" "$tmpdir/scan-index-write-failure.log"
require_file "$scan_project/.holbuild/checkpoints/.index-dirty"
rmdir "$scan_project/.holbuild/checkpoints/.index-v2.tmp"
rm -f "$scan_counter"
(cd "$scan_project" && HOLBUILD_CHECKPOINT_SCAN_COUNTER="$scan_counter" "$HOLBUILD_BIN" build ScanTheory) > "$tmpdir/scan-dirty-recovery.log" 2>&1
if [[ ! -s "$scan_counter" ]]; then
  echo "dirty checkpoint index was trusted instead of rebuilt" >&2
  exit 1
fi
if [[ -e "$scan_project/.holbuild/checkpoints/.index-dirty" ]]; then
  echo "checkpoint dirty marker remained after a successful index rebuild" >&2
  exit 1
fi

perf_scan_project=$tmpdir/perf-scan-project
mkdir -p "$perf_scan_project/src1" "$perf_scan_project/src2"
cat > "$perf_scan_project/holproject.toml" <<TOML
$(write_schema2_prelude)

[project]
name = "perf-scan-project"

[build]
members = ["src1", "src2"]
TOML
for theory in PerfA PerfB; do
  cat > "$perf_scan_project/src1/${theory}Script.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "$theory";
val _ = export_theory();
SML
done
for theory in PerfC PerfD; do
  cat > "$perf_scan_project/src2/${theory}Script.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "$theory";
val _ = export_theory();
SML
done
perf_scan_counter=$tmpdir/perf-checkpoint-scan-counter.log
rm -f "$perf_scan_counter"
(cd "$perf_scan_project" && HOLBUILD_CHECKPOINT_SCAN_COUNTER="$perf_scan_counter" \
  "$HOLBUILD_BIN" build --force=project --no-cache) > "$tmpdir/perf-scan.log" 2>&1
perf_scan_count=0
if [[ -f "$perf_scan_counter" ]]; then
  perf_scan_count=$(wc -l < "$perf_scan_counter")
fi
if (( perf_scan_count > 3 )); then
  echo "checkpoint budget performed too many recursive scans on a forced build: $perf_scan_count" >&2
  exit 1
fi

if (cd "$project" && "$HOLBUILD_BIN" gc --clean-only --cache-only) > "$tmpdir/bad-flags.log" 2>&1; then
  echo "gc accepted mutually exclusive flags" >&2
  exit 1
fi
require_grep "mutually exclusive" "$tmpdir/bad-flags.log"

if [[ $(uname -s) == Linux ]]; then
  command -v strace > /dev/null || { echo "strace is required" >&2; exit 1; }
  for size in 20 2000; do
    lease_cache=$tmpdir/lease-cache-$size
    python3 - "$HOLBUILD_BIN" "$lease_cache" "$size" <<'PYLEASE'
from contextlib import ExitStack
import fcntl
import os
from pathlib import Path
import subprocess
import sys

exe, cache_path, count = sys.argv[1:]
cache = Path(cache_path)
store = cache / "checkpoint-store"
checked = store / "checked-index.lease"
checked.mkdir(parents=True)
live = [store / f"kept-{n}" for n in range(int(count))] + [checked / "checked-live"]
expired = [store / "first", store / "second", checked / "checked-old"]
for family in live + expired:
    family.mkdir()
    family.with_suffix(".lease").touch()
generation = "012345678901234567890123"
(expired[-1] / "current").write_text(f"holbuild-checked-theory-v1\nrun={generation}\n")
for family in expired:
    os.utime(family, (1, 1))
fence = expired[-1].with_suffix(".generation")

directories = (store, checked)
orphans = [directory / "orphan.lease" for directory in directories]
held = [directory / "held.lease" for directory in directories]
for orphan in orphans:
    orphan.touch()
live_leases = {family.with_suffix(".lease") for family in live}
command = [exe, "--cache-dir", cache_path, "gc", "--cache-only", "--retention-days", "1"]
with ExitStack() as locks:
    for path in held:
        fcntl.lockf(locks.enter_context(path.open("w+b")), fcntl.LOCK_SH)
    trace = cache.with_suffix(".trace")
    result = subprocess.run(["strace", "-f", "-qq", "-s", "0", "-y", "-e", "trace=%file",
                             "-o", str(trace), *command], capture_output=True, text=True)
    assert result.returncode == 0, result
    assert "checkpoint store gc: removed families=3" in result.stderr.splitlines(), result
    assert not any(path.exists() for path in expired + orphans + [p.with_suffix(".lease") for p in expired])
    assert all(path.is_file() for path in live_leases.union(held))
    assert checked.is_dir() and fence.read_text() == generation

subprocess.run(command, check=True)
assert {p for directory in directories for p in directory.glob("*.lease") if p.is_file()} == live_leases
assert checked.is_dir() and fence.read_text() == generation
PYLEASE
    require_no_grep 'stat[^[:space:]]*(.*\(kept-[0-9][0-9]*\|checked-live\)\.lease"' "$lease_cache.trace"
  done
fi
