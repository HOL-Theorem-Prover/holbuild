#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"
# shellcheck source=../../lib/remote_exec.sh
source "$SCRIPT_DIR/../../lib/remote_exec.sh"

# A marked build starts from the states an earlier marked build of the checkout
# saved, and reports the holes and failing steps a full replay reports.

tmpdir=$(make_temp_dir)
server_pid=""
cleanup() {
  cleanup_pids TERM "$server_pid"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"
use_case_cache "$tmpdir/cache"
project=$tmpdir/project
write_simple_project "$project" resume
for worker in kept full; do
  link_hol_toolchain_cache "$tmpdir/worker-$worker"
  mkdir -p "$tmpdir/cwd-$worker"
done

# write_script MIDDLE_PROOF TARGET_PROOF
write_script() {
  cat > "$project/src/ResumeScript.sml" <<SML
Theory Resume
Ancestors bool

Theorem first_hole:
  p ==> p
Proof
  ALL_TAC >> cheat
QED

Theorem middle:
  T /\\ T
Proof
  $1
QED

Theorem target:
  q ==> q /\\ T
Proof
  $2
QED

Theorem last_hole:
  r \\/ ~r
Proof
  ALL_TAC >> cheat
QED
SML
}

# request NAME [ACTION_SPEC_OPTION...]: the marked request for the script as it is.
request() {
  local name=$1
  shift
  exec_action_client action-spec --upload --probes-may-follow "$@" ResumeTheory > "$tmpdir/$name.batch"
}

# run_request NAME WORKER CHECKOUT REQUEST
run_request() {
  local name=$1 worker=$2 checkout=$3 batch=$4
  HOLBUILD_PROBE_LEASE=31fae0b5-7beb-4730-a417-65d837036cac \
    run_exec_action_worker "$name" "$tmpdir/worker-$worker" \
      "$(action_field "$tmpdir/$batch.batch" resume:ResumeTheory 4)" "$tmpdir/cwd-$worker" --checkout "$checkout" --share-heaps --scan-frames
}

# build NAME WORKER CHECKOUT [ACTION_SPEC_OPTION...]
build() {
  local name=$1 worker=$2 checkout=$3
  shift 3
  request "$name" "$@"
  run_request "$name" "$worker" "$checkout" "$name"
}

# The points NAME reported, without what differs between two runs of one script.
points_of() {
  block_of "$1" | awk -F '\t' '{
    row = $1
    for (i = 2; i <= NF; i++) if ($i !~ /^(family|point|gen|action|attempt|lease)=/) row = row "\t" $i
    print row
  }' | sort
}

require_saved_states() {
  local family point gen
  while read -r family point gen; do
    [[ -f "$tmpdir/worker-kept/checkpoint-store/$family/$point.$gen.gen" ]] || {
      echo "$1 names a saved state the host lacks: $family/$point.$gen" >&2
      exit 1
    }
  done < <(block_of "$1" | awk -F '\t' '/\tstate=saved\t/ {
    for (i = 2; i <= NF; i++) { split($i, f, "="); tag[f[1]] = f[2] }
    print tag["family"], tag["point"], tag["gen"]
  }')
}

resumed_from() {
  exec_action_phases "$1" | sed -n 's/^\(resctxn\|resfpn\):1$/\1/p'
}

# check NAME STATUS RESUMED [ACTION_SPEC_OPTION...]: a build in the kept
# checkout ends with STATUS, starts from a state matching the extended regex
# RESUMED, and reports what a full replay does.
check() {
  local name=$1 status=$2 resumed=$3 code=0 result
  shift 3
  [[ $status == built ]] || code=1
  build "$name" kept kept "$@"
  expect_exec_action "$name" "$code" "status=$status"
  build "$name-full" full "$name" --force=theory "$@"
  expect_exec_action "$name-full" "$code" "status=$status"
  result=$(resumed_from "$name")
  if ! [[ $result =~ ^($resumed)$ ]]; then
    echo "$name resumed from '$result', wanted '$resumed'" >&2
    cat "$tmpdir/$name.result" "$tmpdir/$name.log" >&2
    exit 1
  fi
  [[ -z $(resumed_from "$name-full") ]]
  if ! diff <(points_of "$name") <(points_of "$name-full") >&2; then
    echo "$name reports other points than a full replay" >&2
    log_of "$name" >&2
    exit 1
  fi
  require_saved_states "$name"
}

# require_points NAME KIND/THEOREM...
require_points() {
  local name=$1
  shift
  diff <(points_of "$name" | awk -F '\t' '{
    for (i = 2; i <= NF; i++) { split($i, f, "="); tag[f[1]] = f[2] }
    print tag["kind"] "/" tag["decl"]
  }' | sort) <(printf '%s\n' "$@" | sort) >&2
}

middle='CONJ_TAC >> ACCEPT_TAC TRUTH'
fixed='STRIP_TAC >> CONJ_TAC >- FIRST_ASSUM ACCEPT_TAC >> ACCEPT_TAC TRUTH'

write_script "$middle" 'STRIP_TAC >> CONJ_TAC >- FIRST_ASSUM ACCEPT_TAC >> FAIL_TAC "target"'
check failing failed ''
require_points failing hole/first_hole failed/target

# A fixed failing step resumes, and keeps the hole before it.
write_script "$middle" "$fixed"
check fixed built resfpn
require_points fixed hole/first_hole hole/last_hole

# A forced build resumes too, here from a resumed build of the same script.
check forced built 'resfpn|resctxn' --force=theory
require_points forced hole/first_hole hole/last_hole

# An edit before a hole.
write_script 'CONJ_TAC >> ALL_TAC >> ACCEPT_TAC TRUTH' "$fixed"
check edited built 'resfpn|resctxn' --force=theory
require_points edited hole/first_hole hole/last_hole

# A check-only build resumes too.
write_script 'CONJ_TAC >> ALL_TAC >> ALL_TAC >> ACCEPT_TAC TRUTH' "$fixed"
check checked built 'resfpn|resctxn' --check-only
require_points checked hole/first_hole hole/last_hole

# A failed state saved past a hole outlives the pass that drops the hole, and
# must not hide the hole when it returns.
write_script "$middle" 'STRIP_TAC >> CONJ_TAC >- cheat >> FAIL_TAC "old"'
check holed failed 'resfpn|resctxn'
require_points holed hole/first_hole hole/target failed/target
write_script "$middle" "$fixed"
check unholed built 'resctxn' --force=theory
require_points unholed hole/first_hole hole/last_hole
# The nearest context is the one saved after the theorem before the old hole.
(( $(exec_action_phase_ms unholed resboundary) > $(grep -bo '^Theorem middle:' "$project/src/ResumeScript.sml" | cut -d: -f1) ))
write_script "$middle" 'STRIP_TAC >> CONJ_TAC >- cheat >> ALL_TAC >> ACCEPT_TAC TRUTH'
check returned built 'resctxn'
require_points returned hole/first_hole hole/target hole/last_hole

# A resumed failure scan still reports the later failure.
scan=(--scan-failures 120 --goal-differences)
write_script 'CONJ_TAC >> FAIL_TAC "middle"' 'STRIP_TAC >> FAIL_TAC "later"'
check scanning failed 'resfpn|resctxn' "${scan[@]}"
write_script 'CONJ_TAC >> FAIL_TAC "middle"' 'STRIP_TAC >> FAIL_TAC "later still"'
check rescanned failed 'resfpn|resctxn' "${scan[@]}"
require_points rescanned hole/first_hole failed/middle
require_grep $'^holbuild scanned failure:.*\ttarget\t.*later still' <(log_of rescanned)

# A damaged state is replayed from the dependencies.
write_script "$middle" "$fixed"
check repaired built 'resfpn|resctxn' --force=theory
# Saved states are the store's files without an extension; replace, as they
# can be hard links.
find "$tmpdir/worker-kept/checkpoint-store" -path '*/probe-*' -type f ! -name '*.*' \
  -exec sh -c 'for f; do rm "$f" && echo damaged > "$f"; done' sh {} +
write_script "$middle" "ALL_TAC >> $fixed"
check damaged built ''
require_points damaged hole/first_hole hole/last_hole

# So is a lost one.
find "$tmpdir/worker-kept/checkpoint-store" -mindepth 1 -maxdepth 1 ! -name checked-index.lease -exec rm -rf {} +
write_script "$middle" "ALL_TAC >> ALL_TAC >> $fixed"
check lost built ''
require_points lost hole/first_hole hole/last_hole

# The state keys don't cover a scratch input, so no state passes between a build
# with one and a build without.
echo input > "$tmpdir/scratch-input"
check scratched built '' --scratch-input "$tmpdir/scratch-input" --force=theory
check unscratched built '' --force=theory
require_points unscratched hole/first_hole hole/last_hole

# A cached result of a request with a scratch input keeps the states the
# building run saved.
write_script "$middle" "ALL_TAC >> ALL_TAC >> ALL_TAC >> $fixed"
request scratch-hit --scratch-input "$tmpdir/scratch-input"
request plain-hit
run_request before-cached kept kept plain-hit
expect_exec_action before-cached 0 "status=built"
for hit in scratch-hit plain-hit; do
  run_request "cached-$hit" kept kept "$hit"
  expect_exec_action "cached-$hit" 0 "status=cached"
done
write_script "$middle" "ALL_TAC >> ALL_TAC >> ALL_TAC >> ALL_TAC >> $fixed"
check after-cached built 'resfpn|resctxn' --force=theory
