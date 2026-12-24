#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# A script run from a deps heap loads the proof runtime from a module in the
# theory-module store, and compiles its sources when it can't.  Failures and
# saved states are the same either way.
tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"
project=$tmpdir/project
write_simple_project "$project" proof-runtime
write_action_theorem "$project" A bool a_true 'simp[]'
write_b() {
  cat > "$project/src/BScript.sml" <<SML
Theory B
Ancestors A

Theorem b_first:
  T
Proof
  simp[]
QED

Theorem b_second:
  T /\\ T
Proof
  conj_tac
  >- simp[]
  >- $1
QED
SML
}

build() {
  local log=$1
  shift
  (cd "$project" && HOLBUILD_CHECKPOINT_EVERY_CONTEXT=1 HOLBUILD_TIMING_SOURCE_LOADS=1 "$HOLBUILD_BIN" build "$@") > "$log" 2>&1
}
passes() { build "$@" || { cat "$1" >&2; exit 1; }; }
fails() {
  if build "$@"; then
    echo "$1: the build passed" >&2
    exit 1
  fi
}
b_log=$project/.holbuild/logs/current/proof-runtime/BTheory/build.log
# compiled COUNTS LOG: how often B's last run compiled the proof runtime, and
# how often it said why.
compiled() {
  local rows notes
  rows=$(grep -c 'kind=runtime name=proof_runtime.sml ' "$b_log" || true)
  notes=$(grep -c "compiling the proof runtime, as its module didn't load" "$b_log" || true)
  [[ "$rows $notes" == "$1" ]] ||
    { echo "$2: $rows compiles and $notes notes, not $1" >&2; cat "$b_log" >&2; exit 1; }
}
forget_states() { rm -rf "$tmpdir/project/.holbuild/checkpoints" "$tmpdir/cache/checkpoint-store"; }
# What a failed run leaves: its output without times, and its saved states.
# How many timing rows end the log decides if the excerpt has a blank line,
# and with it if the last line names the log.
outcome() {
  grep -v -e '^holbuild ' -e 'compiling the proof runtime' "$1" |
    sed -E -e '/^$/d' -e 's/ instrumented log: [^ ]+//' -e 's/[0-9]+(\.[0-9]+)?(ms|s)\b/TIME/g'
  (cd "$project/.holbuild/checkpoints" && find . -type f | LC_ALL=C sort)
}

# The first build that runs a theory writes the module, and that theory's run
# loads it.
# At the shortest limit used below, so that no later build repeats A.
passes "$tmpdir/a.log" --tactic-timeout 1 ATheory
module=$(find "$HOLBUILD_CACHE/theory-modules" -name 'proof-runtime-*.module')
if [[ -z $module ]]; then
  [[ ${HOLBUILD_TEST_REQUIRE_THEORY_MODULES:-0} != 1 ]] ||
    { echo "no proof runtime module was written" >&2; cat "$tmpdir/a.log" >&2; exit 1; }
  [[ -n $(find "$HOLBUILD_CACHE/theory-modules" -name .proof-runtime-unsupported) ]]
  echo "proof runtime modules unsupported"
  exit 0
fi
require_no_grep 'kind=runtime name=proof_runtime.sml ' "$project/.holbuild/logs/current/proof-runtime/ATheory/build.log"
[[ -z $(find "$HOLBUILD_CACHE/theory-modules" -name '.proof-runtime*') ]]

failing='FAIL_TAC "b_second broken"'
sleeping='(fn g => (OS.Process.sleep (Time.fromSeconds 60); ALL_TAC g))'

# run_failures DIR COUNTS: B fails and then times out, each without saved
# states to start from; the outcomes go to DIR.
run_failures() {
  local heap
  mkdir "$1"
  forget_states
  write_b "$failing"
  fails "$1/failing.log" BTheory
  compiled "$2" "$1/failing.log"
  outcome "$1/failing.log" > "$1/failing"
  require_grep 'b_second broken' "$1/failing"
  require_grep 'b_second_failed_prefix.save$' "$1/failing"
  heap=$(find "$project/.holbuild/checkpoints" -path '*BScript.sml.deps*' -name deps_loaded.save)
  cat > "$tmpdir/modules.sml" <<SML
List.app (fn (_, path) => print (path ^ "\\n")) (PolyML.SaveState.showModuleDependencies "$heap");
SML
  (cd "$project" && "$HOLBUILD_BIN" run "$tmpdir/modules.sml") > "$1/heap-modules"
  require_no_grep 'proof-runtime-' "$1/heap-modules"

  # A run resumed from the failed proof holds the runtime already.
  write_b 'simp[]'
  passes "$1/fixed.log" --force=theory BTheory
  require_grep 'from: failed-prefix checkpoint in b_second' "$1/fixed.log"
  compiled '0 0' "$1/fixed.log"

  forget_states
  write_b "$sleeping"
  fails "$1/timeout.log" --tactic-timeout 1 BTheory
  compiled "$2" "$1/timeout.log"
  outcome "$1/timeout.log" > "$1/timeout"
  require_grep 'timed out' "$1/timeout"
}

run_failures "$tmpdir/module" '0 0'

# What the runtime records after a save is still there once the save's caller
# goes on: a loaded module's own state wouldn't be.  This save has to be the
# script's first, so the theorem, after which holbuild saves, comes last.
cat > "$project/src/RecordsScript.sml" <<SML
Theory Records
Ancestors A

fun save_and_count n =
  (HolbuildProbePoints.record_save (fn () =>
     PolyML.SaveState.saveChild ("$tmpdir/records.save", length (PolyML.SaveState.showHierarchy ())));
   HolbuildProbePoints.execution_count := n);
val _ = HolbuildProbePoints.declaration := SOME {start = 0, boundary = 1, began = Time.now ()};
val _ = HolbuildProbePoints.saving_time := Time.zeroTime;
val _ = save_and_count 7;
val _ = if !HolbuildProbePoints.execution_count = 7 andalso Time.> (!HolbuildProbePoints.saving_time, Time.zeroTime)
        then () else raise Fail "the runtime lost what it recorded after its first save";
val _ = HolbuildProbePoints.declaration := NONE;

Theorem records_true:
  T
Proof
  simp[]
QED
SML
passes "$tmpdir/records.log" RecordsTheory

# A damaged module is reported, and the sources compiled.
printf 'not a module\n' > "$tmpdir/damaged"
mv "$tmpdir/damaged" "$module"
run_failures "$tmpdir/sources" '1 1'
for run in failing timeout; do diff "$tmpdir/module/$run" "$tmpdir/sources/$run"; done

# So they are, silently, without a module where Poly/ML can't make one.
mv "$module" "$tmpdir/damaged"
touch "$(dirname "$module")/.proof-runtime-unsupported"
forget_states
write_b "$failing"
fails "$tmpdir/missing.log" BTheory
compiled '1 0' "$tmpdir/missing.log"
require_no_file "$module"
