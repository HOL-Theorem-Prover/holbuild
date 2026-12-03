#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# exec-action --ahead-parent: a theory loads ahead of a parent another worker
# is still building, and builds what a plain run would once it arrives.

tmpdir=$(make_temp_dir)
background=()
cleanup() {
  for pid in ${background[@]+"${background[@]}"}; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  if [[ -n "${server_pid:-}" ]]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  cleanup_temp_dir "$tmpdir"
}
trap cleanup EXIT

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
cat > "$project/src/CScript.sml" <<'SML'
Theory C
Ancestors B

Theorem c_thm:
  T
Proof
  ACCEPT_TAC b_thm
QED
SML
# J is two generations ahead of A: its parent B is built ahead of A too.
cat > "$project/src/JScript.sml" <<'SML'
Theory J
Ancestors B

Theorem j_thm:
  T
Proof
  ACCEPT_TAC b_thm
QED
SML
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
cat > "$project/src/EScript.sml" <<'SML'
Theory E
Ancestors D

Theorem e_thm:
  T
Proof
  ACCEPT_TAC d_thm
QED
SML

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
cat > "$project/src/HScript.sml" <<'SML'
Theory H
Ancestors bit

Theorem h_thm:
  T
Proof
  simp[]
QED
SML
cat > "$project/src/IScript.sml" <<'SML'
Theory I
Ancestors H

Theorem i_thm:
  T
Proof
  ACCEPT_TAC h_thm
QED
SML
# Each build of X differs, so Y can be built on another X than Z loads.
cat > "$project/src/XScript.sml" <<'SML'
Theory X
Ancestors bool

val x_thm = save_thm ("x_thm", REFL (mk_var ("x" ^ LargeInt.toString (Time.toNanoseconds (Time.now ())), bool)))
SML
cat > "$project/src/YScript.sml" <<'SML'
Theory Y
Ancestors X

Theorem y_thm:
  T
Proof
  simp[]
QED
SML
cat > "$project/src/ZScript.sml" <<'SML'
Theory Z
Ancestors X Y

Theorem z_thm:
  T
Proof
  simp[]
QED
SML

hb() {
  (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" "$@")
}

# worker_command NAME SPEC [OPTION...]: exec-action in its own cache root and
# cwd, as a separate worker container would.
worker_command() {
  local name=$1 spec=$2
  shift 2
  local cache=$tmpdir/worker-$name
  link_hol_toolchain_cache "$cache"
  mkdir -p "$tmpdir/cwd-$name"
  (cd "$tmpdir/cwd-$name" &&
     HOLBUILD_CACHE=$cache "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$spec" \
       --cache-limit-gb 1000 --result "$tmpdir/$name.result" "$@") > "$tmpdir/$name.log" 2>&1
}
worker() {
  set +e
  worker_command "$@"
  worker_status=$?
  set -e
}
# worker_start NAME SPEC [OPTION...]: as worker, in the background;
# worker_wait NAME collects it.
declare -A worker_pid
worker_start() {
  worker_command "$@" &
  worker_pid[$1]=$!
  background+=("$!")
}
worker_wait() {
  set +e
  wait "${worker_pid[$1]}"
  worker_status=$?
  set -e
}
# await_marker NAME FILE: until the worker's ahead child has written FILE.
await_marker() {
  local path=$tmpdir/worker-$1/action/.holbuild/ahead/$2
  for _ in {1..1200}; do
    [[ -e "$path" ]] && return 0
    if ! kill -0 "${worker_pid[$1]}" 2>/dev/null; then break; fi
    sleep 0.1
  done
  echo "worker $1 never wrote $2" >&2
  cat "$tmpdir/$1.log" "$tmpdir/$1.result" >&2 || true
  exit 1
}

# expect NAME EXIT LINE...: the worker's exit code and result lines.
expect() {
  local name=$1 code=$2
  shift 2
  if [[ "$worker_status" != "$code" ]]; then
    echo "worker $name exited $worker_status, wanted $code" >&2
    cat "$tmpdir/$name.log" "$tmpdir/$name.result" >&2 || true
    exit 1
  fi
  require_grep '^holbuild-action-result-v1$' "$tmpdir/$name.result"
  for line in "$@"; do
    grep -qxF -- "$line" "$tmpdir/$name.result" || {
      echo "worker $name result lacks '$line':" >&2
      cat "$tmpdir/$name.result" "$tmpdir/$name.log" >&2
      exit 1
    }
  done
}
# ahead_phases NAME: whether the result reports the load-ahead timings.
ahead_phases() { grep -q '^phase-ms=.*aheadload:[0-9]*,aheadwait:[0-9]*' "$tmpdir/$1.result"; }

spec_for() { awk -v want="$2" '$1 == "action" && $5 == want { print $4 }' "$1"; }
key_for() { awk -v want="$2" '$1 == "action" && $5 == want { print $2 }' "$1"; }

start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"
hb action-spec --upload CTheory ETheory FTheory GTheory ITheory JTheory KTheory ZTheory > "$tmpdir/batch.txt"
for theory in A B C D E F G H I J K X Y Z; do
  declare "spec_$theory=$(spec_for "$tmpdir/batch.txt" "ahead:${theory}Theory")"
  declare "key_$theory=$(key_for "$tmpdir/batch.txt" "ahead:${theory}Theory")"
done
[[ -n "$spec_A" && -n "$spec_B" && -n "$spec_C" && -n "$spec_D" && -n "$spec_E" && -n "$spec_F" ]] || {
  cat "$tmpdir/batch.txt" >&2
  exit 1
}

# A parent named twice is refused before anything runs.
worker twice "$spec_B" --ahead-parent "$key_A:$spec_A" --ahead-parent "$key_A:$spec_A"
[[ "$worker_status" != 0 ]] || { echo "accepted a parent named twice" >&2; exit 1; }
require_grep "ahead-parent names $key_A twice" "$tmpdir/twice.log"

# A parent that never arrives gives the run up once the wait runs out.
worker never "$spec_B" --ahead-parent "$key_A:$spec_A" --ahead-wait-seconds 3
expect never 3 "status=failed" "failure=ahead-abandoned"
require_grep 'did not arrive in time' "$tmpdir/never.log"

# A late parent's source, which only loading ahead fetches, missing from the
# cache gives the run up rather than reporting a missing input.
source_A=$(awk '$1 == "source" { print $4 }' "$tmpdir/remote/cas/$spec_A")
mv "$tmpdir/remote/cas/$source_A" "$tmpdir/source-A"
worker nosource "$spec_B" --ahead-parent "$key_A:$spec_A"
expect nosource 3 "status=failed" "failure=ahead-abandoned"
require_grep 'cannot fetch the source of ATheory' "$tmpdir/nosource.log"
mv "$tmpdir/source-A" "$tmpdir/remote/cas/$source_A"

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
worker a "$spec_A"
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
phase_ms() { sed -n "s/^phase-ms=\(.*,\)\?$2:\([0-9]*\).*/\2/p" "$tmpdir/$1.result"; }
if (( $(phase_ms ahead-order holload) >= $(phase_ms ahead-order aheadwait) )); then
  echo "holload counts the wait for the late parent:" >&2; cat "$tmpdir/ahead-order.result" >&2; exit 1
fi
# A preload that stops after its parents arrived gives the run up, whatever
# stopped it: a plain retry reports what a plain build would.
worker_wait ahead-fails
expect ahead-fails 3 "status=failed" "failure=ahead-abandoned"
require_grep 'stopped before the end of its preload' "$tmpdir/ahead-fails.log"

# An action built already is given up, since the claim of a plain run finds it.
worker again "$spec_B" --ahead-parent "$key_A:$spec_A"
expect again 3 "status=failed" "failure=ahead-abandoned"

# An entry too weak for the action's timeout contract is no reason to give up:
# the run builds and replaces it.  The weak entry goes back for what follows.
ac_B=$(printf 'holbuild-remote-ac-v1\n%s\n' "$key_B" | sha256sum | cut -d' ' -f1)
cp "$tmpdir/remote/ac/$ac_B" "$tmpdir/ac-B-weak"
hb action-spec --upload --tactic-timeout 1 BTheory > "$tmpdir/batch-strict.txt"
spec_B_strict=$(spec_for "$tmpdir/batch-strict.txt" "ahead:BTheory")
[[ -n "$spec_B_strict" && "$(key_for "$tmpdir/batch-strict.txt" "ahead:BTheory")" == "$key_B" ]] || {
  cat "$tmpdir/batch-strict.txt" >&2
  exit 1
}
worker strict "$spec_B_strict" --ahead-parent "$key_A:$spec_A"
expect strict 0 "status=built"
# Nor, once the late parent arrives, to start over plain, also where a weak
# build of the same inputs left its early cutoff record, naming this key.
rm "$tmpdir/remote/ac/$ac_B"
worker strict-ahead "$spec_B"
expect strict-ahead 0 "status=built"
ac_A=$(printf 'holbuild-remote-ac-v1\n%s\n' "$key_A" | sha256sum | cut -d' ' -f1)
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
repeated=$(sed -n 's/^phase-ms=//p' "$tmpdir/reuse.result" | tr , '\n' | cut -d: -f1 | sort | uniq -d)
[[ -z "$repeated" ]] || { echo "phase-ms repeats $repeated:" >&2; cat "$tmpdir/reuse.result" >&2; exit 1; }

# A parent published by the time the run starts is no reason to load ahead.
worker late "$spec_C" --ahead-parent "$key_B:$spec_B"
expect late 0 "status=built"
if ahead_phases late; then echo "loaded ahead of a published parent" >&2; exit 1; fi

# A parent with toolchain ancestors outside the base heap loads ahead.
worker_start ahead-toolchain "$spec_I" --ahead-parent "$key_H:$spec_H"
await_marker ahead-toolchain waiting-HTheory
worker h "$spec_H"
expect h 0 "status=built"
worker_wait ahead-toolchain
expect ahead-toolchain 0 "status=built"
ahead_phases ahead-toolchain || { echo "no load-ahead timings for I" >&2; exit 1; }

# A parent whose load evaluates files its predicted manifest doesn't name
# gives the run up, and the plain retry builds.
worker_start mismatch "$spec_E" --ahead-parent "$key_D:$spec_D"
await_marker mismatch waiting-DTheory
worker d "$spec_D"
expect d 0 "status=built"
worker_wait mismatch
expect mismatch 3 "status=failed" "failure=ahead-abandoned"
require_grep 'evaluated other files than its manifest names' "$tmpdir/mismatch.log"
worker plain-e "$spec_E"
expect plain-e 0 "status=built"

# A late parent built on another build of a parent than the one the run
# loaded gives the run up.
worker x1 "$spec_X"
expect x1 0 "status=built"
worker_start other-x "$spec_Z" --ahead-parent "$key_Y:$spec_Y"
await_marker other-x waiting-YTheory
ac_X=$(printf 'holbuild-remote-ac-v1\n%s\n' "$key_X" | sha256sum | cut -d' ' -f1)
rm "$tmpdir/remote/ac/$ac_X"
worker x2 "$spec_X"
expect x2 0 "status=built"
worker y "$spec_Y"
expect y 0 "status=built"
worker_wait other-x
expect other-x 3 "status=failed" "failure=ahead-abandoned"
require_grep 'does not match its parents' "$tmpdir/other-x.log"

# Plain builds of B, of G, whose script loads A, and of J against a second
# cache publish the same entries.  The same targets give the same specs.
first_remote=$tmpdir/remote
kill "$server_pid"; wait "$server_pid" 2>/dev/null || true
start_remote_cache_server "$tmpdir/remote2" "$tmpdir/server2"
hb action-spec --upload CTheory ETheory FTheory GTheory ITheory JTheory KTheory ZTheory > /dev/null
worker plain-a "$spec_A"
expect plain-a 0 "status=built"
worker plain-b "$spec_B"
expect plain-b 0 "status=built"
worker plain-g "$spec_G"
expect plain-g 0 "status=built"
worker plain-j "$spec_J"
expect plain-j 0 "status=built"
for key in "$key_B" "$key_G" "$key_J"; do
  ac=$(printf 'holbuild-remote-ac-v1\n%s\n' "$key" | sha256sum | cut -d' ' -f1)
  cmp "$first_remote/ac/$ac" "$tmpdir/remote2/ac/$ac"
done

# The heap is shared at the first wait step that has to wait, and only there:
# Z waits for X, then for Y, which arrives only after Z waits for it.  Only
# an action sharing heaps saves one, so only it shares.
worker_start share "$spec_Z" --share-heaps --ahead-parent "$key_X:$spec_X" --ahead-parent "$key_Y:$spec_Y"
await_marker share waiting-XTheory
worker share-x "$spec_X"
expect share-x 0 "status=built"
await_marker share waiting-YTheory
shared=$(cat "$tmpdir/worker-share/action/.holbuild/ahead/shared")
[[ "$shared" == XTheory ]] || { echo "Z shared the heap at '$shared', wanted XTheory" >&2; exit 1; }
worker share-y "$spec_Y"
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
