#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"

[[ ${HOLBUILD_TEST_REQUIRE_THEORY_MODULES:-0} == 1 ]] || exit 0

tmpdir=$(make_temp_dir)
cleanup() {
  cleanup_pids TERM "${server_pid:-}"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"
unset HOLBUILD_TEST_MODULE_MIN_MISSING

project=$tmpdir/project
write_simple_project "$project" module-size
write_action_theorem "$project" Small bool small_thm 'ACCEPT_TAC TRUTH'
write_action_theorem "$project" Large bool large_thm 'ACCEPT_TAC TRUTH'
# Generate a real .dat above the byte threshold from a small script.
cat >> "$project/src/LargeScript.sml" <<'SML'
val padding = CharVector.tabulate (32768, fn _ => #"x");
val _ = List.app (fn n => Theory.new_constant ("c" ^ Int.toString n ^ padding, bool))
                 (List.tabulate (128, fn n => n));
SML
write_action_theorem "$project" Seed Small seed_thm 'ACCEPT_TAC small_thm'
write_action_theorem "$project" SmallConsumer Small small_consumer_thm 'ACCEPT_TAC small_thm'
write_action_theorem "$project" LargeWriter Large large_writer_thm 'ACCEPT_TAC large_thm'
write_action_theorem "$project" LargeReader Large large_reader_thm 'ACCEPT_TAC large_thm'

batch=$tmpdir/specs
exec_action_client action-spec --upload SeedTheory SmallConsumerTheory LargeWriterTheory LargeReaderTheory > "$batch"
run_theory() {
  local theory=$1 worker=$2 spec
  spec=$(action_field "$batch" "module-size:${theory}Theory" 4)
  run_exec_action_in_worker_dir "$worker" "$spec"
  expect_exec_action "$worker" 0 'status=built'
}
run_theory Small deps
run_theory Large deps
run_theory Seed target

store=$tmpdir/worker-target/theory-modules
# Seed recorded the base theories and published Small on the first fill.
require_grep 'modules_published=1 ' "$tmpdir/target.log"
small_module=$(find "$store" -name '*-Small-*.pmo' -print)
rm -- "$small_module"
run_theory SmallConsumer target
require_grep 'holmodhitn=0 holmodmissn=1 holmodwriten=0' "$tmpdir/target.log"
require_grep 'modules_installed=0/1 .*modules_writer=none:threshold' "$tmpdir/target.log"

run_theory LargeWriter target
require_grep 'modules_installed=1/1 .*modules_published=1 ' "$tmpdir/target.log"
large_module=$(find "$store" -name '*-Large-*.pmo' -print)
# Reproduce a host with the roster but no module or prior lookup record.
rm -- "$large_module"
rm -f -- "${large_module%/*}/.probed-missing"
run_theory LargeReader target
require_grep 'holmodhitn=1 holmodmissn=0 holmodwriten=0' "$tmpdir/target.log"
