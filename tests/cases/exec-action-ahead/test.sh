#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"

# exec-action --ahead-parent: a theory loads ahead of a parent another worker
# is still building, and builds what a plain run would once it arrives.
# Each spec, a parent's too, names its dependency lines as a blob of their own.
export HOLBUILD_TEST_DEPS_BUNDLE_BYTES=0

tmpdir=$(make_temp_dir)
background=()
cleanup() {
  cleanup_pids TERM ${background[@]+"${background[@]}"} "${server_pid:-}"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

use_case_cache "$tmpdir/cache"

project=$tmpdir/project
mkdir -p "$project/src"
cat > "$project/holproject.toml" <<TOML
$(write_schema2_prelude)
[project]
name = "ahead"

[build]
members = ["src"]

# G is ordered after A, and its preload doesn't load it.
[actions.GTheory]
deps = ["ATheory"]
TOML
cat > "$project/src/AScript.sml" <<'SML'
Theory A
Ancestors bool

Theorem a_thm:
  T /\ T
Proof
  simp[]
QED
SML
cat > "$project/src/helperLib.sml" <<'SML'
structure helperLib = struct val helper_value = 1 end
SML
cat > "$project/src/BScript.sml" <<'SML'
Theory B
Ancestors A
Libs helperLib

Theorem b_thm:
  T
Proof
  ACCEPT_TAC (CONJUNCT1 a_thm)
QED
SML
# F reaches A only through a library's manifest.
cat > "$project/src/aLib.sml" <<'SML'
structure aLib = struct val a = ATheory.a_thm end
SML
cat > "$project/src/FScript.sml" <<'SML'
Theory F
Ancestors bool
Libs aLib

Theorem f_thm:
  T
Proof
  ACCEPT_TAC (CONJUNCT1 aLib.a)
QED
SML
# K's preload fails only after A is in place: its library loads A first.
cat > "$project/src/badLib.sml" <<'SML'
structure badLib = struct val a = ATheory.a_thm val _ = raise Fail "badLib" end
SML
cat > "$project/src/KScript.sml" <<'SML'
Theory K
Ancestors bool
Libs badLib

Theorem k_thm:
  T
Proof
  simp[]
QED
SML
write_action_theorem "$project" C B c_thm 'ACCEPT_TAC b_thm'
# J is two generations ahead of A: its parent B is built ahead of A too.
write_action_theorem "$project" J B j_thm 'ACCEPT_TAC b_thm'
# D records an ML dependency its source doesn't name literally, so the
# manifest predicted for it misses one its load evaluates.
cat > "$project/src/DScript.sml" <<'SML'
Theory D
Ancestors bool
Libs helperLib

val _ = Theory.add_ML_dependency ("helper" ^ "Lib")

Theorem d_thm:
  T
Proof
  simp[]
QED
SML
write_action_theorem "$project" E D e_thm 'ACCEPT_TAC d_thm'

# G loads A only once its script runs, by its path in the action root, which
# no scan sees.
cat > "$project/src/GScript.sml" <<'SML'
Theory G
Ancestors bool

val _ =
  let val (root, _) = Substring.position "/.holbuild/stage/" (Substring.full (OS.FileSys.getDir ()))
  in Meta.load (Substring.string root ^ "/.holbuild/obj/src/ATheory") end

Theorem g_thm:
  T /\ T
Proof
  ACCEPT_TAC (DB.fetch "A" "a_thm")
QED
SML
# H's ancestors come from the HOL toolchain outside its base heap: bit's
# manifest names logroot by its path in the source tree, while HOL keeps
# logroot's objects in .hol/objs there.  I loads ahead of H.
write_action_theorem "$project" H bit h_thm 'simp[]'
write_action_theorem "$project" I H i_thm 'ACCEPT_TAC h_thm'
# Each build of X differs, so Y can be built on another X than Z loads.
cat > "$project/src/XScript.sml" <<'SML'
Theory X
Ancestors bool

val x_thm = save_thm ("x_thm", REFL (mk_var ("x" ^ LargeInt.toString (Time.toNanoseconds (Time.now ())), bool)))
SML
write_action_theorem "$project" Y X y_thm 'simp[]'
write_action_theorem "$project" Z 'X Y' z_thm 'simp[]'

declare -A worker_pid
worker_start() {
  (
    run_exec_action_in_worker_dir "$@"
    exit "$worker_status"
  ) &
  worker_pid[$1]=$!
  background+=("$!")
}

worker_wait() {
  worker_status=0
  wait "${worker_pid[$1]}" || worker_status=$?
}

await_marker() {
  wait_for_exec_action_marker "$tmpdir/worker-$1/action/.holbuild/ahead/$2" "${worker_pid[$1]}" && return 0
  echo "worker $1 never wrote $2" >&2
  cat "$tmpdir/$1.log" "$tmpdir/$1.result" >&2 || true
  exit 1
}

expect() {
  expect_exec_action "$1" "$2" holbuild-action-result-v1 "${@:3}"
}
ahead_phases() { grep -q '^phase-ms=.*aheadload:[0-9]*,aheadwait:[0-9]*' "$tmpdir/$1.result"; }

start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"
exec_action_client action-spec --upload CTheory ETheory FTheory GTheory ITheory JTheory KTheory ZTheory > "$tmpdir/batch.txt"
for theory in A B C D E F G H I J K X Y Z; do
  declare "spec_$theory=$(action_field "$tmpdir/batch.txt" "ahead:${theory}Theory" 4)"
  declare "key_$theory=$(action_field "$tmpdir/batch.txt" "ahead:${theory}Theory" 2)"
done
[[ -n "$spec_A" && -n "$spec_B" && -n "$spec_C" && -n "$spec_D" && -n "$spec_E" && -n "$spec_F" ]] || {
  cat "$tmpdir/batch.txt" >&2
  exit 1
}

# A parent named twice is refused before anything runs.
run_exec_action_in_worker_dir twice "$spec_B" --ahead-parent "$key_A:$spec_A" --ahead-parent "$key_A:$spec_A"
[[ "$worker_status" != 0 ]] || { echo "accepted a parent named twice" >&2; exit 1; }
require_grep "ahead-parent names $key_A twice" "$tmpdir/twice.log"

# A parent that never arrives gives the run up once the wait runs out.
run_exec_action_in_worker_dir never "$spec_B" --ahead-parent "$key_A:$spec_A" --ahead-wait-seconds 3
expect never 3 "status=failed" "failure=ahead-abandoned"
require_grep 'did not arrive in time' "$tmpdir/never.log"

# A late parent's source, which only loading ahead fetches, missing from the
# cache gives the run up rather than reporting a missing input.
source_A=$(awk '$1 == "source" { print $4 }' "$tmpdir/remote/cas/$spec_A")
mv "$tmpdir/remote/cas/$source_A" "$tmpdir/source-A"
run_exec_action_in_worker_dir nosource "$spec_B" --ahead-parent "$key_A:$spec_A"
expect nosource 3 "status=failed" "failure=ahead-abandoned"
require_grep 'cannot fetch the source of ATheory' "$tmpdir/nosource.log"
mv "$tmpdir/source-A" "$tmpdir/remote/cas/$source_A"

# So does a late parent's dependency blob that comes back damaged.
bundle_A=$(awk '$1 == "deps-bundle" { print $2 }' "$tmpdir/remote/cas/$spec_A")
[[ -n "$bundle_A" ]] || { echo "A's spec names no dependency blob" >&2; exit 1; }
mv "$tmpdir/remote/cas/$bundle_A" "$tmpdir/bundle-A"
echo damaged > "$tmpdir/remote/cas/$bundle_A"
run_exec_action_in_worker_dir badbundle "$spec_B" --ahead-parent "$key_A:$spec_A"
expect badbundle 3 "status=failed" "failure=ahead-abandoned"
require_grep 'cannot fetch the dependencies of ATheory' "$tmpdir/badbundle.log"
mv "$tmpdir/bundle-A" "$tmpdir/remote/cas/$bundle_A"

# The parent arrives while the children wait for it, and they build, also
# the one that loads it through a library, the one that only waits for it,
# at the end of its preload, then loads it from its script, and the one two
# generations ahead, whose parent B builds ahead of A meanwhile.
worker_start ahead "$spec_B" --ahead-parent "$key_A:$spec_A"
worker_start ahead2 "$spec_J" --ahead-parent "$key_B:$spec_B" --ahead-parent "$key_A:$spec_A"
worker_start ahead-lib "$spec_F" --ahead-parent "$key_A:$spec_A"
worker_start ahead-order "$spec_G" --ahead-parent "$key_A:$spec_A"
worker_start ahead-fails "$spec_K" --ahead-parent "$key_A:$spec_A"
await_marker ahead waiting-ATheory
await_marker ahead-fails waiting-ATheory
await_marker ahead-lib waiting-ATheory
await_marker ahead2 waiting-ATheory
await_marker ahead-order finishing
sleep 3
kill -0 "${worker_pid[ahead-order]}" 2>/dev/null || {
  echo "the run went past its preload before its parent arrived" >&2
  cat "$tmpdir/ahead-order.log" "$tmpdir/ahead-order.result" >&2 || true
  exit 1
}
run_exec_action_in_worker_dir a "$spec_A"
expect a 0 "status=built"
for name in ahead ahead-lib ahead-order ahead2; do
  worker_wait "$name"
  expect "$name" 0 "status=built"
  ahead_phases "$name" || { echo "no load-ahead timings:" >&2; cat "$tmpdir/$name.result" >&2; exit 1; }
  grep -qE '^phase-ms=(.*,)?holload:[0-9]+' "$tmpdir/$name.result" || {
    echo "no holload for the child loaded ahead:" >&2; cat "$tmpdir/$name.result" >&2; exit 1
  }
done
# holload leaves out the wait for the late parent, seconds here.
holload_ms=$(exec_action_phase_ms ahead-order holload)
aheadwait_ms=$(exec_action_phase_ms ahead-order aheadwait)
if [[ ! $holload_ms =~ ^[0-9]+$ || ! $aheadwait_ms =~ ^[0-9]+$ ]]; then
  echo "expected numeric holload and aheadwait timings:" >&2
  cat "$tmpdir/ahead-order.result" >&2
  exit 1
fi
if (( 10#$holload_ms >= 10#$aheadwait_ms )); then
  echo "holload counts the wait for the late parent:" >&2; cat "$tmpdir/ahead-order.result" >&2; exit 1
fi
# A preload that stops after its parents arrived gives the run up, whatever
# stopped it: a plain retry reports what a plain build would.
worker_wait ahead-fails
expect ahead-fails 3 "status=failed" "failure=ahead-abandoned"
require_grep 'stopped before the end of its preload' "$tmpdir/ahead-fails.log"

# An action built already is given up, since the claim of a plain run finds it.
run_exec_action_in_worker_dir again "$spec_B" --ahead-parent "$key_A:$spec_A"
expect again 3 "status=failed" "failure=ahead-abandoned"

# An entry too weak for the action's timeout contract is no reason to give up:
# the run builds and replaces it.  The weak entry goes back for what follows.
ac_B=$(exec_action_cache_key "$key_B")
cp "$tmpdir/remote/ac/$ac_B" "$tmpdir/ac-B-weak"
exec_action_client action-spec --upload --tactic-timeout 1 BTheory > "$tmpdir/batch-strict.txt"
spec_B_strict=$(action_field "$tmpdir/batch-strict.txt" "ahead:BTheory" 4)
[[ -n "$spec_B_strict" && "$(action_field "$tmpdir/batch-strict.txt" "ahead:BTheory" 2)" == "$key_B" ]] || {
  cat "$tmpdir/batch-strict.txt" >&2
  exit 1
}
run_exec_action_in_worker_dir strict "$spec_B_strict" --ahead-parent "$key_A:$spec_A"
expect strict 0 "status=built"
# Nor, once the late parent arrives, to start over plain, also where a weak
# build of the same inputs left its early cutoff record, naming this key.
rm "$tmpdir/remote/ac/$ac_B"
run_exec_action_in_worker_dir strict-ahead "$spec_B"
expect strict-ahead 0 "status=built"
ac_A=$(exec_action_cache_key "$key_A")
mv "$tmpdir/remote/ac/$ac_A" "$tmpdir/ac-A"
worker_start strict-ahead "$spec_B_strict" --ahead-parent "$key_A:$spec_A"
await_marker strict-ahead waiting-ATheory
mv "$tmpdir/ac-A" "$tmpdir/remote/ac/$ac_A"
worker_wait strict-ahead
expect strict-ahead 0 "status=built"
ahead_phases strict-ahead || { echo "no load-ahead timings:" >&2; cat "$tmpdir/strict-ahead.result" >&2; exit 1; }
if grep -q 'loading ahead found a build to reuse' "$tmpdir/strict-ahead.log"; then
  echo "a load ahead took an entry too weak for the action as a build to reuse" >&2
  cat "$tmpdir/strict-ahead.log" >&2
  exit 1
fi
mv "$tmpdir/ac-B-weak" "$tmpdir/remote/ac/$ac_B"

# A load ahead that finds the action built by the time its parent arrives
# builds plain, hydrating a second time; its result names each phase once.
mv "$tmpdir/remote/ac/$ac_A" "$tmpdir/ac-A"
mv "$tmpdir/remote/ac/$ac_B" "$tmpdir/ac-B"
worker_start reuse "$spec_B" --ahead-parent "$key_A:$spec_A"
await_marker reuse waiting-ATheory
mv "$tmpdir/ac-B" "$tmpdir/remote/ac/$ac_B"
mv "$tmpdir/ac-A" "$tmpdir/remote/ac/$ac_A"
worker_wait reuse
expect reuse 0
require_grep 'loading ahead found a build to reuse' "$tmpdir/reuse.log"
grep -qE '^phase-ms=(.*,)?hydrate:[0-9]+,' "$tmpdir/reuse.result" || {
  echo "no hydrate phase:" >&2; cat "$tmpdir/reuse.result" >&2; exit 1
}
repeated=$(exec_action_phases reuse | cut -d: -f1 | sort | uniq -d)
[[ -z "$repeated" ]] || { echo "phase-ms repeats $repeated:" >&2; cat "$tmpdir/reuse.result" >&2; exit 1; }

# A load ahead that finds the action's shared heap claimed builds plain,
# which waits for the heap, rather than building the heap cold.  The first
# run, of B as the target, publishes the heap at the action root both runs
# share, but not its local cache.
mv "$tmpdir/remote/ac/$ac_B" "$tmpdir/ac-B"
exec_action_client action-spec --upload BTheory > "$tmpdir/batch-target.txt"
spec_B_target=$(action_field "$tmpdir/batch-target.txt" "ahead:BTheory" 4)
[[ -n "$spec_B_target" && "$(action_field "$tmpdir/batch-target.txt" "ahead:BTheory" 2)" == "$key_B" ]] || {
  cat "$tmpdir/batch-target.txt" >&2
  exit 1
}
run_exec_action_in_worker_dir claimed "$spec_B_target" --share-heaps
expect claimed 0 "status=built"
heap_key=$(sed -n 's/^holbuild shared-heap publish .* heap=\([^ ]*\) result=published .*/\1/p' "$tmpdir/claimed.log")
[[ -n "$heap_key" ]] || { echo "claimed published no heap" >&2; cat "$tmpdir/claimed.log" >&2; exit 1; }
heap_entry=$tmpdir/remote/ac/$(exec_action_cache_key "$heap_key")
claim_entry=$tmpdir/remote/ac/$(exec_action_cache_key \
  "$(printf 'holbuild-shared-heap-claim-v1\nheap=%s\n' "$heap_key" | sha256sum | cut -d' ' -f1)")
mv "$heap_entry" "$tmpdir/heap-B"
rm "$tmpdir/remote/ac/$ac_B"
rm -rf "$tmpdir/worker-claimed"
python3 "$SCRIPT_DIR/../../fixtures/shared_heap_claim.py" "$claim_entry" "$(date +%s)"
mv "$tmpdir/remote/ac/$ac_A" "$tmpdir/ac-A"
# The load ahead reads the claim once; the plain restore waits on it.
claim_gets() { grep -c "^GET /ac/${claim_entry##*/}" "$tmpdir/server/requests.log" || true; }
gets_before=$(claim_gets)
worker_start claimed "$spec_B_target" --share-heaps --ahead-parent "$key_A:$spec_A"
await_marker claimed waiting-ATheory
mv "$tmpdir/ac-A" "$tmpdir/remote/ac/$ac_A"
for _ in {1..3000}; do
  [[ $(claim_gets) -ge $((gets_before + 2)) ]] && break
  kill -0 "${worker_pid[claimed]}" 2>/dev/null || break
  sleep 0.01
done
mv "$tmpdir/heap-B" "$heap_entry"
worker_wait claimed
expect claimed 0 "status=built"
require_grep 'shared-heap lookup .* result=claimed$' "$tmpdir/claimed.log"
require_grep 'loading ahead found a build to reuse' "$tmpdir/claimed.log"
require_grep 'shared-heap lookup .* result=wait-hit$' "$tmpdir/claimed.log"
require_grep 'shared-heap publish .* result=restored ' "$tmpdir/claimed.log"
mv "$tmpdir/ac-B" "$tmpdir/remote/ac/$ac_B"

# A final parent arriving with an unreadable header abandons the ahead run.
mv "$tmpdir/remote/ac/$ac_A" "$tmpdir/ac-A"
mv "$tmpdir/remote/ac/$ac_B" "$tmpdir/ac-B"
worker_start bad-header "$spec_B" --ahead-parent "$key_A:$spec_A"
await_marker bad-header waiting-ATheory
truncate_cached_theory_header "$tmpdir/worker-a" "$key_A"
python3 "$SCRIPT_DIR/../../fixtures/remote_cache_entry.py" \
  "$tmpdir/worker-a" "$key_A" "$tmpdir/remote/cas" "$tmpdir/ac-A-truncated"
mv "$tmpdir/ac-A-truncated" "$tmpdir/remote/ac/$ac_A"
worker_wait bad-header
expect bad-header 3 "failure=ahead-abandoned"
require_grep 'invalid theory parent header' "$tmpdir/bad-header.log"
mv "$tmpdir/ac-A" "$tmpdir/remote/ac/$ac_A"
mv "$tmpdir/ac-B" "$tmpdir/remote/ac/$ac_B"

# A parent published by the time the run starts is no reason to load ahead.
run_exec_action_in_worker_dir late "$spec_C" --ahead-parent "$key_B:$spec_B"
expect late 0 "status=built"
if ahead_phases late; then echo "loaded ahead of a published parent" >&2; exit 1; fi

# A parent with toolchain ancestors outside the base heap loads ahead.
worker_start ahead-toolchain "$spec_I" --ahead-parent "$key_H:$spec_H"
await_marker ahead-toolchain waiting-HTheory
run_exec_action_in_worker_dir h "$spec_H"
expect h 0 "status=built"
worker_wait ahead-toolchain
expect ahead-toolchain 0 "status=built"
ahead_phases ahead-toolchain || { echo "no load-ahead timings for I" >&2; exit 1; }

# A parent whose load evaluates files its predicted manifest doesn't name
# gives the run up, and the plain retry builds.
worker_start mismatch "$spec_E" --ahead-parent "$key_D:$spec_D"
await_marker mismatch waiting-DTheory
run_exec_action_in_worker_dir d "$spec_D"
expect d 0 "status=built"
worker_wait mismatch
expect mismatch 3 "status=failed" "failure=ahead-abandoned"
require_grep 'evaluated other files than its manifest names' "$tmpdir/mismatch.log"
run_exec_action_in_worker_dir plain-e "$spec_E"
expect plain-e 0 "status=built"

# A late parent built on another build of a parent than the one the run
# loaded gives the run up.
run_exec_action_in_worker_dir x1 "$spec_X"
expect x1 0 "status=built"
worker_start other-x "$spec_Z" --ahead-parent "$key_Y:$spec_Y"
await_marker other-x waiting-YTheory
ac_X=$(exec_action_cache_key "$key_X")
rm "$tmpdir/remote/ac/$ac_X"
run_exec_action_in_worker_dir x2 "$spec_X"
expect x2 0 "status=built"
run_exec_action_in_worker_dir y "$spec_Y"
expect y 0 "status=built"
worker_wait other-x
expect other-x 3 "status=failed" "failure=ahead-abandoned"
require_grep 'does not match its parents' "$tmpdir/other-x.log"

# Plain builds of B, of G, whose script loads A, and of J against a second
# cache publish the same entries.  The same targets give the same specs.
first_remote=$tmpdir/remote
kill "$server_pid"; wait "$server_pid" 2>/dev/null || true
start_remote_cache_server "$tmpdir/remote2" "$tmpdir/server2"
exec_action_client action-spec --upload CTheory ETheory FTheory GTheory ITheory JTheory KTheory ZTheory > /dev/null
run_exec_action_in_worker_dir plain-a "$spec_A"
expect plain-a 0 "status=built"
run_exec_action_in_worker_dir plain-b "$spec_B"
expect plain-b 0 "status=built"
run_exec_action_in_worker_dir plain-g "$spec_G"
expect plain-g 0 "status=built"
run_exec_action_in_worker_dir plain-j "$spec_J"
expect plain-j 0 "status=built"
for key in "$key_B" "$key_G" "$key_J"; do
  ac=$(exec_action_cache_key "$key")
  cmp "$first_remote/ac/$ac" "$tmpdir/remote2/ac/$ac"
done

# The heap is shared at the first wait step that has to wait, and only there:
# Z waits for X, then for Y, which arrives only after Z waits for it.  Only
# an action sharing heaps saves one, so only it shares.
worker_start share "$spec_Z" --share-heaps --ahead-parent "$key_X:$spec_X" --ahead-parent "$key_Y:$spec_Y"
await_marker share waiting-XTheory
run_exec_action_in_worker_dir share-x "$spec_X"
expect share-x 0 "status=built"
await_marker share waiting-YTheory
shared=$(cat "$tmpdir/worker-share/action/.holbuild/ahead/shared")
[[ "$shared" == XTheory ]] || { echo "Z shared the heap at '$shared', wanted XTheory" >&2; exit 1; }
run_exec_action_in_worker_dir share-y "$spec_Y"
expect share-y 0 "status=built"
worker_wait share
expect share 0 "status=built"

mkdir "$tmpdir/waiter-gc"
if ! (cd "$tmpdir/waiter-gc" &&
  timeout -k 5s 60s "$HOLDIR/bin/hol" run --noconfig \
    --holstate "$HOLDIR/bin/hol.state" "$SCRIPT_DIR/waiter-gc.sml"
) > "$tmpdir/waiter-gc.log" 2>&1; then
  cat "$tmpdir/waiter-gc.log" >&2
  exit 1
fi
