#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"

# A deps heap may refer to loaded theory modules. Removing one exercises
# recovery from a local checkpoint, the host heap store and a shared heap.
tmpdir=$(make_temp_dir)
trace_scaling=0
if [[ $(uname -s) == Linux && ${HOLBUILD_TEST_REQUIRE_THEORY_MODULES:-0} == 1 ]]; then
  command -v strace > /dev/null || { echo "strace is required" >&2; exit 1; }
  tmpdir=$(cd "$tmpdir" && pwd -P)
  trace_scaling=1
  source "$SCRIPT_DIR/scaling.sh"
fi
server_pids=()
worker_pid=
cleanup() {
  if [[ -n "$worker_pid" ]]; then
    touch "$tmpdir/control/action-get-release"
    [[ ! -d "$tmpdir/capture" ]] || touch "$tmpdir/capture/release"
    [[ ! -d "$tmpdir/preload.pause" ]] || touch "$tmpdir/preload.pause/release"
    wait "$worker_pid" 2>/dev/null || true
  fi
  cleanup_pids TERM ${server_pids[@]+"${server_pids[@]}"}
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

cat > "$tmpdir/modules.sml" <<'SML'
val _ =
  List.app (fn (_, path) => print (path ^ "\n"))
    (PolyML.SaveState.showModuleDependencies (valOf (OS.Process.getEnv "HEAP")));
SML
heap_modules() { HEAP=$1 "$HOLDIR/bin/hol" run --noconfig "$tmpdir/modules.sml" | grep '\.pmo$' || true; }

use_case_cache "$tmpdir/cache"
module_cache=$HOLBUILD_CACHE/theory-modules
project=$tmpdir/project
write_simple_project "$project" deps-modules
cat > "$project/src/AScript.sml" <<'SML'
Theory A
Ancestors bool

Definition a_value_def:
  a_value = T
End
SML
cat > "$project/src/ZScript.sml" <<'SML'
Theory Z
Ancestors A

Theorem z_thm:
  a_value
Proof
  simp[a_value_def]
QED
SML
cat > "$project/src/CScript.sml" <<'SML'
Theory C
Ancestors A Z

Theorem c_first:
  a_value
Proof
  simp[a_value_def]
QED

Theorem c_thm:
  a_value
Proof
  rw[a_value_def] (* c_thm *)
QED

val _ =
  case OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR" of
      NONE => ()
    | SOME dir => TextIO.closeOut (TextIO.openOut (OS.Path.concat (dir, "pause")));
SML
cat > "$project/src/BScript.sml" <<'SML'
Theory B
Ancestors A

Theorem b_first:
  a_value
Proof
  simp[a_value_def]
QED

Theorem b_second:
  a_value /\ T
Proof
  rw[a_value_def] (* b_second *)
QED
SML

build() {
  (cd "$project" && HOLBUILD_CHECKPOINT_TIMING=1 "$HOLBUILD_BIN" --cache-dir ../cache -j1 build BTheory) > "$1" 2>&1 ||
    { cat "$1" >&2; return 1; }
}
# Changes b_second's proof without changing a line number or an output,
# so that a build can resume from b_first's context.
edit_b() { sed -i "s/^  .*(\* b_second.*\$/  rw[a_value_def] (* b_second $1 *)/" "$project/src/BScript.sml"; }
break_b() { sed -i "s/^  .*(\* b_second.*\$/  FAIL_TAC \"b_second broken\" (* b_second *)/" "$project/src/BScript.sml"; }
checkpoints=$project/.holbuild/checkpoints/deps-modules/src
deps_heap() { find "$checkpoints/BScript.sml.deps" -name deps_loaded.save | head -n 1; }
same_outputs() { for ext in dat sig sml; do cmp "$tmpdir/BTheory.$ext" "$project/.holbuild/obj/src/BTheory.$ext"; done; }
needs_a() {
  local module
  module=$(heap_modules "$1" | grep -- '-A-' || true)
  [[ -n "$module" && -f "$module" ]] ||
    { echo "$1 doesn't load A's module: $(heap_modules "$1")" >&2; exit 1; }
}

b_log=$project/.holbuild/logs/current/deps-modules/BTheory/build.log
# discarded_once LOG: the build discarded the deps heap and the checkpoints
# on it once, for the missing module, and then preloaded afresh.
discarded_once() {
  local all module
  all=$(grep -c 'discarding invalid checkpoint after HOL state load failure' "$1" || true)
  module=$(grep -c 'discarding invalid checkpoint after HOL state load failure: .*Required module missing or changed' "$1" || true)
  [[ $all == 1 && $module == 1 ]] ||
    { echo "$1: $all discards, $module for a module, not one" >&2; cat "$1" >&2; exit 1; }
}
deps_saved() { require_grep "holbuild checkpoint kind=deps_loaded share=$1 with_modules=$2 " "$b_log"; }

# B's first preload loads A from its .dat, loading no module (a cold store,
# or no theory modules), so its heap is shared and holds A, as without
# saveChildWithModules.  It writes A's module.
build "$tmpdir/first.log"
deps_saved true false
skip() {
  if [[ ${HOLBUILD_TEST_REQUIRE_MODULE_HEAPS:-0} == 1 ]]; then
    echo "deps heaps that refer to modules need $1" >&2
    exit 1
  fi
  echo "deps heaps that refer to modules unsupported: no $1"
  exit 0
}
if grep -q 'module-cache unsupported' "$b_log" ||
   [[ -z "$(find "$module_cache" -name '*-A-*.pmo' 2>/dev/null)" ]]; then
  [[ ${HOLBUILD_TEST_REQUIRE_THEORY_MODULES:-0} != 1 ]] ||
    { echo 'deps heaps that refer to modules need theory module support' >&2; exit 1; }
  skip 'theory module support'
fi
# The next fresh preload loads A's module, and the heap it saves refers to
# it, if Poly/ML has saveChildWithModules; without it, the heap is saved
# shared, holding A, as before.
for ext in dat sig sml; do cp "$project/.holbuild/obj/src/BTheory.$ext" "$tmpdir/BTheory.$ext"; done
rm -rf "$checkpoints/BScript.sml.deps" "$checkpoints/BScript.sml.theorems" "$HOLBUILD_CACHE/checkpoint-store"
edit_b one
build "$tmpdir/module.log"
same_outputs
echo 'val _ = PolyML.SaveState.saveChildWithModules;' > "$tmpdir/probe.sml"
if ! "$HOLDIR/bin/hol" run --noconfig "$tmpdir/probe.sml" > /dev/null 2>&1; then
  deps_saved true false
  skip 'PolyML.SaveState.saveChildWithModules'
fi
deps_saved false true
needs_a "$(deps_heap)"

# Republish a generation that still names a module after local eviction.
start_remote_cache_server "$tmpdir/probe-remote" "$tmpdir/probe-server"
server_pids+=("$server_pid")
probe_holdir=$(cd "$project" && "$HOLBUILD_BIN" --cache-dir ../cache buildhol | tail -n 1)
(cd "$HOLBUILD_ROOT" && PROBE_HEAP="$(deps_heap)" PROBE_HOLDIR="$probe_holdir" PROBE_REMOTE="$remote_url" \
  PROBE_TMP="$tmpdir" HOLBUILD_PROBE_LEASE=2a5918a1-5be9-48f2-aa0b-9716363e789e \
  "${HOLBUILD_POLY:-poly}" --script "$SCRIPT_DIR/republish.sml")

# Resume from b_first's context on a heap whose module is gone.
find "$module_cache" -name '*-A-*.pmo' -delete
edit_b two
build "$tmpdir/resume.log"
require_grep 'from: theorem-context checkpoint after b_first' "$tmpdir/resume.log"
discarded_once "$tmpdir/resume.log"
same_outputs
deps_saved true false

# Exercise recovery from a failed-prefix checkpoint on the same kind of heap.
rm -rf "$checkpoints" "$HOLBUILD_CACHE/checkpoint-store"
edit_b prefix
build "$tmpdir/prefix-heap.log"
deps_saved false true
break_b
if build "$tmpdir/broken.log" 2> /dev/null; then
  echo 'b_second built with a failing proof' >&2; exit 1
fi
require_grep 'b_second broken' "$tmpdir/broken.log"
find "$module_cache" -name '*-A-*.pmo' -delete
edit_b fixed
build "$tmpdir/prefix.log"
require_grep 'from: failed-prefix checkpoint in b_second' "$tmpdir/prefix.log"
discarded_once "$tmpdir/prefix.log"
same_outputs

# The host's heap store: a tree without a heap takes the store's, but not
# once A's module went.
rm -rf "$checkpoints" "$HOLBUILD_CACHE/checkpoint-store"
edit_b store
build "$tmpdir/stored.log"
deps_saved false true
needs_a "$(deps_heap)"
rm -rf "$checkpoints"
find "$module_cache" -name '*-A-*.pmo' -delete
edit_b three
build "$tmpdir/store.log"
require_grep "the host store's deps heap needs a missing or changed theory module: .*-A-.*\.pmo" "$tmpdir/store.log"
if grep -q 'discarding invalid checkpoint' "$tmpdir/store.log"; then
  echo 'the store heap was loaded without its module' >&2; cat "$tmpdir/store.log" >&2; exit 1
fi
same_outputs

# Shared heaps.  A runs on another worker, so that W's store is fresh when
# Z's run on W writes the modules Z loads, A's among them, and publishes
# them.  Z shares no heap: its heap, saved before A's module existed,
# would serve B, which has the same dependencies.  B's run on W then loads
# A's module and publishes a heap that refers to it.
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server" "$tmpdir/control"
server_pids+=("$server_pid")
worker=$tmpdir/worker
# exec_theory THEORY NAME [unshared] [tool cache name]: exec-action of THEORY's current spec
# on W, sharing heaps unless told otherwise, after A's on another worker if
# A has one (or those of the theories in deps, in order).  With
# proof_fails=1, THEORY's proof fails.
exec_theory() {
  local theory=$1 name=$2 batch=$tmpdir/$2.batch spec dep cache share=(--share-heaps) options=() want runner status
  [[ ${3:-} != unshared ]] || share=()
  [[ -z ${4:-} ]] || options=(--tool-cache "$4")
  exec_action_client action-spec --upload ${options[@]+"${options[@]}"} "${theory}Theory" > "$batch"
  for dep in ${deps:-A} "$theory"; do
    spec=$(action_field "$batch" "deps-modules:${dep}Theory" 4)
    # A cached theory has no action.
    [[ -n "$spec" ]] || continue
    cache=$worker
    [[ $dep == "$theory" ]] || cache=$tmpdir/worker-deps
    link_hol_toolchain_cache "$cache"
    want='status=(built|cached)'
    [[ $dep != "$theory" || ${proof_fails:-0} != 1 ]] || want='failure=proof'
    runner=exec_action_worker
    [[ $dep != "$theory" || ${trace_worker:-0} != 1 ]] || runner=trace_action
    status=0
    "$runner" "$name-$dep" "$cache" "$spec" ${share[@]+"${share[@]}"} || status=$?
    if [[ $status != 0 && ! ( $want == failure=proof && ( $runner != trace_action || $status == 1 ) ) ]]; then
      cat "$tmpdir/$name-$dep.log" "$tmpdir/$name-$dep.result" >&2
      return 1
    fi
    grep -qxE "$want" "$tmpdir/$name-$dep.result" ||
      { cat "$tmpdir/$name-$dep.result" "$tmpdir/$name-$dep.log" >&2; return 1; }
  done
}
phase() {
  grep -qE "^phase-ms=(.*,)?$2(,|\$)" "$tmpdir/$1.result" ||
    { echo "$1 lacks phase $2:" >&2; cat "$tmpdir/$1.result" "$tmpdir/$1.log" >&2; exit 1; }
}
# resumed NAME [FROM]: NAME's HOL child started from the restored deps
# heap or a checkpoint on it (FROM, a regex, if given), and dropped none.
resumed() {
  phase "$1" 'res(deps|ctx)n:1'
  grep -qE "from: ${2:-(deps-loaded|theorem-context) checkpoint}" "$tmpdir/$1.log" ||
    { echo "$1 didn't resume:" >&2; cat "$tmpdir/$1.log" >&2; exit 1; }
  if grep -qE '^phase-ms=(.*,)?(rstdropn|rstmodrejn):' "$tmpdir/$1.result" ||
     grep -q 'discarding invalid checkpoint' "$tmpdir/$1.log"; then
    echo "$1 dropped a checkpoint:" >&2; cat "$tmpdir/$1.result" "$tmpdir/$1.log" >&2; exit 1
  fi
}
heap_blob() { sed -n 's/^blob=\([0-9a-f]*\) heap$/\1/p' "$@"; }
worker_modules=$worker/theory-modules
# A's run on W, sharing no heap, leaves W's store listing its base
# theories, without a module of B's cone.  B's first run on W then
# publishes a heap that loads none of its cone's modules, and says how
# many it lacks.  With a store that has them, the next B on W declines
# that heap, preloads afresh and replaces it.  (The cone is small: tests
# lower the threshold to 1.)
export HOLBUILD_TEST_MODULE_MIN_MISSING=1
deps=' ' exec_theory A prime unshared
edit_b short
exec_theory B short
short_entry=$(grep -lx 'holbuild-shared-heap-v1' "$tmpdir"/remote/ac/*)
short_missing=$(sed -n 's/^missing=//p' "$short_entry")
[[ ${short_missing:-0} -ge 1 ]] && ! grep -q ' module ' "$short_entry" ||
  { echo "the heap saved with an empty store isn't marked short:" >&2; cat "$short_entry" >&2; exit 1; }
phase short-B "depsmissn:$short_missing"
phase short-B 'rstdepskb:[1-9][0-9]*'
cp "$short_entry" "$tmpdir/short.entry"
short_heap=$(heap_blob "$tmpdir/short.entry")
mkdir "$tmpdir/short-checkpoints"
for entry in $(grep -lx "blob=$short_heap heap.*" "$tmpdir"/remote/ac/*); do
  [[ $entry == "$short_entry" ]] || cp "$entry" "$tmpdir/short-checkpoints/"
done
[[ -n $(ls "$tmpdir/short-checkpoints") ]] || { echo "no checkpoint entry names the short heap" >&2; exit 1; }
if (( trace_scaling )); then
  short_index=$(grep -lx 'holbuild-shared-checkpoint-index-v1' "$tmpdir"/remote/ac/*)
  cp "$short_index" "$tmpdir/short.index"
fi
exec_theory Z z unshared
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
server_log=$tmpdir/server/requests.log
z_requests=$(wc -l < "$server_log")
edit_b publish
exec_theory B publish
unset HOLBUILD_TEST_MODULE_MIN_MISSING
phase publish-B 'rstheapdeclinen:1'
phase publish-B 'depsmissn:0'
grep -qx 'missing=0' "$short_entry" ||
  { echo "the short heap's entry wasn't replaced:" >&2; cat "$short_entry" "$tmpdir/publish-B.log" >&2; exit 1; }
declined() { find "$worker" -path '*/.declined-heaps/*' -type f; }
[[ $(declined | wc -l) -eq 1 ]] ||
  { echo "the preload over the declined heap wasn't recorded once:" >&2; declined >&2; exit 1; }
published=$(find "$worker/checkpoint-store" -type f -name '[0-9a-f]*' -size +1M)
modules=$(for heap in $published; do heap_modules "$heap"; done | { grep -- '-A-' || true; } | sort -u)
[[ -n "$modules" ]] || { echo "no published heap loads A's module" >&2; exit 1; }
module_sha=$(sha256sum "$modules" | cut -d' ' -f1)

# Z's run published A's module, so B's heap publish finds it in the cache
# and puts the heap but not the module.
grep -qx "PUT /cas/$module_sha" <<< "$(head -n "$z_requests" "$server_log")" ||
  { echo "Z's run didn't publish A's module" >&2; exit 1; }
publish_requests=$(tail -n +"$((z_requests + 1))" "$server_log")
grep -qx "HEAD /cas/$module_sha" <<< "$publish_requests" ||
  { echo "B's heap publish didn't probe A's module" >&2; exit 1; }
if grep -qx "PUT /cas/$module_sha" <<< "$publish_requests"; then
  echo "B's heap publish put A's module again" >&2; exit 1
fi
for heap in $published; do
  grep -qx "PUT /cas/$(sha256sum "$heap" | cut -d' ' -f1)" <<< "$publish_requests" ||
    { echo "B's heap publish didn't put the heap $heap" >&2; exit 1; }
done
if (( trace_scaling )); then
  TIMEFORMAT="cache scaling short restore and prefetch: %3R s"
  time trace_short_and_prefetch
fi

set_heap_manifest() {
  local entry=$1 from=$2 text=$3
  {
    printf 'holbuild-remote-cache-action-v2\nmanifest-sha256 %s\nmanifest-size %s\n' \
      "$(printf '%s' "$text" | sha256sum | cut -d' ' -f1)" "${#text}"
    awk -v omit="${4:-}" '$1 == "blob" && $2 != omit' "$from"
    printf 'manifest-text-v1\n%s' "$text"
  } > "$entry"
}

# A store that doesn't list its base theories yet can't tell which of the
# cone's theories the base state has.  B's heap that loads A's module from
# it is published with no count, and W, once its store lists them, keeps
# that heap.
export HOLBUILD_TEST_MODULE_MIN_MISSING=1
hide_base_lists() {
  base_lists=$(find "$worker_modules" -name base-theories)
  for list in $base_lists; do mv "$list" "$list.unlisted"; done
}
restore_base_lists() {
  for list in $base_lists; do
    if [[ -f $list ]]; then rm "$list.unlisted"; else mv "$list.unlisted" "$list"; fi
  done
}
hide_base_lists
rm -f "$short_entry"
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
edit_b nolist
exec_theory B nolist
grep -q ' module ' "$short_entry" && ! grep -q '^missing=' "$short_entry" ||
  { echo "the heap saved before the store listed its base theories is marked short:" >&2; cat "$short_entry" >&2; exit 1; }
if grep -qE '^phase-ms=(.*,)?depsmissn:' "$tmpdir/nolist-B.result"; then
  echo "nolist-B counted missing modules:" >&2; cat "$tmpdir/nolist-B.result" >&2; exit 1
fi
restore_base_lists
cp "$short_entry" "$tmpdir/nolist.entry"
check_nolist_heap() {
  local name=$1 spec
  rm -rf "$worker/action" "$worker/checkpoint-store" "$worker/checkpoints"
  exec_action_client action-spec --upload --check-only BTheory > "$tmpdir/$name.batch"
  spec=$(action_field "$tmpdir/$name.batch" deps-modules:BTheory 4)
  exec_action_worker "$name" "$worker" "$spec" --share-heaps
  resumed "$name"
  phase "$name" 'hydlightn:1'
  if grep -qE '^phase-ms=(.*,)?hydinstn:[1-9]' "$tmpdir/$name.result"; then
    echo "$name installed a dependency" >&2; cat "$tmpdir/$name.result" >&2; exit 1
  fi
}
edit_b check-nolist
check_nolist_heap uncounted-check
if grep -qE '^phase-ms=(.*,)?depsmissn:' "$tmpdir/uncounted-check.result"; then
  echo "a light restore counted an uninstalled dependency" >&2; cat "$tmpdir/uncounted-check.result" >&2; exit 1
fi
edit_b haslist
exec_theory B haslist
phase haslist-B 'depsmissn:0'
cmp "$tmpdir/nolist.entry" "$short_entry"
edit_b check-counted
check_nolist_heap counted-check
phase counted-check 'depsmissn:0'
unset HOLBUILD_TEST_MODULE_MIN_MISSING
resumed haslist-B
if grep -qE '^phase-ms=(.*,)?rstheapdeclinen:' "$tmpdir/haslist-B.result"; then
  echo "haslist-B declined the heap nolist-B published:" >&2; cat "$tmpdir/haslist-B.result" >&2; exit 1
fi
manifest=$(sed '1,/^manifest-text-v1$/d' "$tmpdir/nolist.entry")
set_heap_manifest "$short_entry" "$tmpdir/nolist.entry" "$manifest"$'\nmissing=0\n'

# W loses its stores. The first cache node for A's module returns 404.
# Restore must fetch the recorded module from the other cache node.
primary_url=$remote_url
start_remote_cache_server "$tmpdir/remote" "$tmpdir/mirror" "$tmpdir/mirror-control"
server_pids+=("$server_pid")
mirror_url=$remote_url
rank() { printf '%s:%s' "$1" "$module_sha" | sha256sum | cut -d' ' -f1; }
miss_control=$tmpdir/control
if [[ $(rank "$mirror_url") > $(rank "$primary_url") ]]; then
  miss_control=$tmpdir/mirror-control
fi
echo 404 > "$miss_control/cas-get-status-$module_sha"
rm -rf "$worker_modules" "$worker/checkpoint-store" "$worker/checkpoints"
edit_b four
remote_url=$primary_url,$mirror_url
exec_theory B fetch
remote_url=$primary_url
rm "$miss_control/cas-get-status-$module_sha"
phase fetch-B 'rstmodn:1'
phase fetch-B 'cachemodulesmodulemissn:1'
phase fetch-B 'cachemodulesmoduleokn:1'
phase fetch-B 'cachemodulesmodulereplican:1'
phase fetch-B 'cachemodulesmoduleokbytes:[1-9][0-9]*'
phase fetch-B 'cacherestoremanifestretryn:1'
phase fetch-B 'rstmodhashn:[1-9][0-9]*'
require_grep 'restored shared' "$tmpdir/fetch-B.log"
resumed fetch-B
[[ -f "$modules" ]] || { echo "A's module wasn't fetched to $modules" >&2; exit 1; }
cp "$modules" "$tmpdir/A.pmo"

# The remote cache loses A's module too: W gives the heap up, B preloads
# afresh, and the run replaces the heap's entry, which names a blob the
# cache lost.
echo 404 > "$tmpdir/control/cas-get-status-$module_sha"
rm -rf "$worker_modules" "$worker/checkpoint-store" "$worker/checkpoints"
heap_entry=$(grep -lx 'holbuild-shared-heap-v1' "$tmpdir"/remote/ac/*)
cp -a "$tmpdir/remote/ac" "$tmpdir/ac-before-loss"
edit_b five
exec_theory B dropped
phase dropped-B 'rstmoddropn:1'
require_grep "the shared deps-loaded heap needs a missing or unverifiable theory module: .*-A-.*\.pmo" "$tmpdir/dropped-B.log"
require_grep "the cache lost blob $module_sha of shared entry" "$tmpdir/dropped-B.log"
grep -qx 'status=built' "$tmpdir/dropped-B.result"
if grep -qE '^phase-ms=(.*,)?rstrejectn:' "$tmpdir/dropped-B.result"; then
  echo 'checkpoints on the heap given up were tried' >&2; cat "$tmpdir/dropped-B.result" >&2; exit 1
fi
old_heap=$(heap_blob "$tmpdir/ac-before-loss/${heap_entry##*/}")
new_heap=$(heap_blob "$heap_entry" 2>/dev/null || true)
if ! grep -qx 'holbuild-shared-heap-v1' "$heap_entry" || [[ -z $new_heap || $new_heap == "$old_heap" ]]; then
  echo 'the heap entry naming a lost module was not replaced' >&2; cat "$tmpdir/dropped-B.log" >&2; exit 1
fi
# A cold worker restores the replacement.
rm -rf "$worker_modules" "$worker/checkpoint-store" "$worker/checkpoints"
edit_b repaired
exec_theory B repaired
require_grep 'restored shared' "$tmpdir/repaired-B.log"
if grep -qE '^phase-ms=(.*,)?(rstmoddropn|rstdropn|rstmodrejn):' "$tmpdir/repaired-B.result"; then
  echo 'the replacement heap was not restored' >&2; cat "$tmpdir/repaired-B.result" >&2; exit 1
fi

# A node the repair didn't reach still serves the old entries.  Once the
# cache has A's module again, W fetches it and resumes from the heap's
# checkpoints.
rm -rf "$tmpdir/remote/ac"
mv "$tmpdir/ac-before-loss" "$tmpdir/remote/ac"
rm -f "$tmpdir/control/cas-get-status-$module_sha"
rm -rf "$worker_modules" "$worker/checkpoint-store" "$worker/checkpoints"
edit_b six
exec_theory B healed
phase healed-B 'rstmodn:1'
require_grep 'restored shared' "$tmpdir/healed-B.log"
resumed healed-B 'theorem-context checkpoint after b_first'

# W records the modules it hashed, once their stat is over a second old,
# and hashes them again only when the stat changes: a module rewritten in
# place, even with its size and mtime kept, is fetched again.
sleep 1
edit_b recorded
exec_theory B recorded
resumed recorded-B
module_record=$(dirname "$modules")/.verified-modules-v2/${modules##*/}.stamp
[[ -f "$module_record" ]] ||
  { echo "W didn't record A's module as hashed" >&2; exit 1; }
edit_b trusted
exec_theory B trusted
resumed trusted-B
if grep -qE '^phase-ms=(.*,)?rstmodhashn:' "$tmpdir/trusted-B.result"; then
  echo 'W hashed a module whose stat it recorded' >&2; cat "$tmpdir/trusted-B.result" >&2; exit 1
fi
# A wrong cached ID with the right stat and digest must not condemn the heap.
record=$(< "$module_record")
wrong_id=12345678
[[ ${record##*$'\t'} != "$wrong_id" ]] || wrong_id=87654321
printf '%s\t%s' "${record%$'\t'*}" "$wrong_id" > "$module_record"
edit_b trusted-id-mismatch
exec_theory B trusted-id-mismatch
phase trusted-id-mismatch-B 'rstmodhashn:1'
resumed trusted-id-mismatch-B
cp -p "$modules" "$tmpdir/A-trusted.pmo"
last=$(tail -c 1 "$modules" | od -An -tu1 | tr -d ' ')
chmod u+w "$modules"
printf "\\$(printf '%03o' $(((last + 1) % 256)))" |
  dd of="$modules" bs=1 seek=$(($(stat -c %s "$modules") - 1)) conv=notrunc 2>/dev/null
touch -r "$tmpdir/A-trusted.pmo" "$modules"
if cmp -s "$tmpdir/A-trusted.pmo" "$modules"; then echo "A's module wasn't rewritten" >&2; exit 1; fi
pin="${modules%/*}/pin.lock"
rm -f "$pin"
mkdir "$pin"
edit_b pin-unavailable
exec_theory B pin-unavailable
phase pin-unavailable-B 'rstmodn:0'
require_no_grep '^phase-ms=.*rstmoddropn:' "$tmpdir/pin-unavailable-B.result"
rmdir "$pin"
edit_b rewritten
exec_theory B rewritten
phase rewritten-B 'rstmodhashn:[1-9][0-9]*'
phase rewritten-B 'rstmodn:1'
resumed rewritten-B
cmp "$tmpdir/A-trusted.pmo" "$modules"

cp -a "$tmpdir/remote/ac" "$tmpdir/ac-before-preload"
break_b
proof_fails=1 exec_theory B module-preload-seed
replace_loaded_module() {
  local name=$1 preload_spec rc=0
  break_b
  sed -i "s/b_second broken/b_second $name/" "$project/src/BScript.sml"
  exec_action_client action-spec --upload --no-checkpoint-saves BTheory > "$tmpdir/$name.batch"
  preload_spec=$(action_field "$tmpdir/$name.batch" deps-modules:BTheory 4)
  mkdir "$tmpdir/preload.pause"
  HOLBUILD_CACHE=$worker HOLBUILD_TEST_BUILD_PAUSE=$tmpdir/preload.pause \
    "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --remote-cache "$remote_url" exec-action "$preload_spec" \
    --share-heaps --last-host --cache-limit-gb 1000 --result "$tmpdir/$name.result" \
    > "$tmpdir/$name.log" 2>&1 &
  worker_pid=$!
  for _ in $(seq 1 1000); do
    [[ -f "$tmpdir/preload.pause/reached" ]] && compgen -G "$worker/checkpoints/.holbuild-preload.*.loaded" >/dev/null && break
    sleep 0.01
  done
  require_file "$tmpdir/preload.pause/reached"
  compgen -G "$worker/checkpoints/.holbuild-preload.*.loaded" >/dev/null
  cp -p "$modules" "$tmpdir/replacement.pmo"
  if [[ $name == module-repair ]]; then
    chmod u+w "$tmpdir/replacement.pmo"
    printf x >> "$tmpdir/replacement.pmo"
  fi
  mv "$tmpdir/replacement.pmo" "$modules"
  touch "$tmpdir/preload.pause/release"
  wait "$worker_pid" || rc=$?
  worker_pid=
  rm "$tmpdir/preload.pause/"{reached,release}
  rmdir "$tmpdir/preload.pause"
  [[ $rc == 1 ]]
  require_grep '^failure=proof$' "$tmpdir/$name.result"
  require_grep "b_second $name" "$tmpdir/$name.log"
  phase "$name" 'preloadmiss:1'
  require_no_grep '^phase-ms=.*preloaded:' "$tmpdir/$name.result"
  cmp "$tmpdir/A-trusted.pmo" "$modules"
}
replace_loaded_module module-repair
phase module-repair 'rstmodn:1'
replace_loaded_module module-replaced
require_no_grep '^phase-ms=.*rstmodn:' "$tmpdir/module-replaced.result"
mv "$tmpdir/remote/ac" "$tmpdir/ac-after-preload"
mv "$tmpdir/ac-before-preload" "$tmpdir/remote/ac"
edit_b rewritten

# A heap needs its own manifest to identify A's module even if the file is
# already present. Reject missing or conflicting entries without changing it.
heap_entry=$(grep -lx 'holbuild-shared-heap-v1' "$tmpdir"/remote/ac/*)
cp "$heap_entry" "$tmpdir/B-heap.entry"
manifest=$(sed '1,/^manifest-text-v1$/d' "$tmpdir/B-heap.entry")$'\n'
unlisted=$(printf '%s' "$manifest" | sed '/ module /d')$'\n'
set_heap_manifest "$heap_entry" "$tmpdir/B-heap.entry" "$unlisted" "$module_sha"
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
edit_b unlisted
exec_theory B unlisted
phase unlisted-B 'rstmoddropn:1'
require_grep '^status=built$' "$tmpdir/unlisted-B.result"
cmp "$tmpdir/A.pmo" "$modules"
grep -qx "blob=$module_sha module ${modules##*/}" "$heap_entry" ||
  { echo 'the heap entry with an unlisted module was not replaced' >&2; exit 1; }

heap_sha=$(heap_blob <<< "$manifest")
set_heap_manifest "$heap_entry" "$tmpdir/B-heap.entry" "$manifest""blob=$heap_sha module ${modules##*/}"$'\n'
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
edit_b conflicting
exec_theory B conflicting
require_grep 'conflicting theory module digests' "$tmpdir/conflicting-B.log"
require_grep '^status=built$' "$tmpdir/conflicting-B.result"
cmp "$tmpdir/A.pmo" "$modules"
mv "$tmpdir/B-heap.entry" "$heap_entry"

# C's heap loads A's module. A module for the same .dat file with a
# different Poly/ML ID must be replaced before C can resume.
edit_c() { sed -i "s/^  .*(\* c_thm.*\$/  rw[a_value_def] (* c_thm $1 *)/" "$project/src/CScript.sml"; }
rm -rf "$worker_modules" "$worker/checkpoint-store" "$worker/checkpoints"
mkdir -p "$(dirname "$modules")"
cp "$tmpdir/A.pmo" "$modules"
# A cache that fails the probe of A's module, every time it is asked, leaves
# it to be put, and C's heap is published all the same.
echo 503 > "$tmpdir/control/cas-head-status-$module_sha"
c_requests=$(wc -l < "$server_log")
# The entries of the heaps' publish claims.
claims() { grep -lx 'holbuild-shared-heap-claim-v1' "$tmpdir"/remote/ac/* | sort || true; }
claims_before=$(claims)
# A retry comes only if its wait ends within the delays' sum, so one wait of
# a second needs two.
HOLBUILD_TEST_CACHE_RETRY_DELAYS=1,1 exec_theory C c
c_claim=$(comm -13 <(echo "$claims_before") <(claims))
[[ -n "$c_claim" && $(wc -l <<< "$c_claim") == 1 ]] || { echo "C's publish made claims: $c_claim" >&2; exit 1; }
c_heap_entry=$(grep -lx "blob=$module_sha module ${modules##*/}" $(grep -lx 'holbuild-shared-heap-v1' "$tmpdir"/remote/ac/*) |
  { grep -vx "$heap_entry" || true; })
[[ -n "$c_heap_entry" && $(wc -l <<< "$c_heap_entry") == 1 ]] ||
  { echo "C's heap entries naming A's module: $c_heap_entry" >&2; exit 1; }
rm "$tmpdir/control/cas-head-status-$module_sha"
publish_requests=$(tail -n +"$((c_requests + 1))" "$server_log")
[[ $(grep -cx "HEAD /cas/$module_sha" <<< "$publish_requests") -ge 2 ]] ||
  { echo "C's heap publish didn't probe A's module again after a failed probe" >&2; exit 1; }
grep -qx "PUT /cas/$module_sha" <<< "$publish_requests" ||
  { echo "C's heap publish didn't put A's module after failed probes" >&2; exit 1; }
published=$(find "$worker/checkpoint-store" -type f -name '[0-9a-f]*' -size +1M)
for heap in $published; do heap_modules "$heap"; done | grep -q -- '-A-' ||
  { echo "C's published heap doesn't load A's module" >&2; exit 1; }
# Export the same theory's theorem values with different sharing in the
# module. Keep the decoded ATheory.dat and the normal module filename.
cat > "$tmpdir/alternate-module.sml" <<'SML'
val _ = PolyML.use (valOf (OS.Process.getEnv "MODULE_HELPER"));
val _ = let
  open TheoryModules
  fun env name = valOf (OS.Process.getEnv name)
  val stem = env "A_STEM"
  val path = stem ^ ".dat"
  val (thy, hash) = valOf (sml_header (stem ^ ".sml"))
  val (data, _) = TheoryReader.decode_thydata {thyname = thy, path = path, hash = hash}
  val digest = file_digest path
  val signature_root :: values_root :: rest =
    valOf (module_roots "ATheory" digest data (core_bindings ()))
  val (name, values) = Universal.tagProject TheoryReader.values_tag values_root
  fun copy th = Thm.EQ_MP (Thm.REFL (Thm.concl th)) th
  val alternate = Universal.tagInject TheoryReader.values_tag (name, Vector.map copy values)
  val roots = signature_root :: alternate :: rest
  val base_id = valOf (base_id_of (env "BASE_STATE"))
  val id = #1 (Save.getModuleInfo (env "MODULE"))
  val _ = save_module (env "MODULE") base_id roots
in
  if #1 (Save.getModuleInfo (env "MODULE")) = id
  then raise Fail "A's modules have the same Poly/ML ID"
  else ()
end;
SML
BASE_STATE=$HOLDIR/bin/hol.state
A_STEM=$project/.holbuild/obj/src/ATheory BASE_STATE=$BASE_STATE MODULE=$modules \
  MODULE_HELPER=$HOLDIR/tools-poly/poly/theory_modules.ML \
  "$HOLDIR/bin/hol" run --noconfig --holstate "$BASE_STATE" "$tmpdir/alternate-module.sml"
cp "$modules" "$tmpdir/alternate-A.pmo"
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
edit_c same-theory
exec_theory C same-theory
require_grep 'restored shared' "$tmpdir/same-theory-C.log"
phase same-theory-C 'rstmodn:1'
resumed same-theory-C 'theorem-context checkpoint after c_first'
cmp "$tmpdir/A.pmo" "$modules"

# A module for a different theory at A's path is recovered the same way.
z_module=$(find "$worker_modules" -name '*-Z-*.pmo' | head -n 1)
[[ -n "$z_module" ]] || { echo "W has no module for Z" >&2; exit 1; }
cp "$z_module" "$tmpdir/Z.pmo"
cp "$z_module" "$modules"
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
edit_c changed
exec_theory C changed
require_grep 'restored shared' "$tmpdir/changed-C.log"
phase changed-C 'rstmodn:1'
resumed changed-C 'theorem-context checkpoint after c_first'
cmp "$tmpdir/A.pmo" "$modules"
# The shared heap and its checkpoints stay: with A's module back, W
# resumes from them.
rm -rf "$worker_modules" "$worker/checkpoint-store" "$worker/checkpoints"
edit_c healed
exec_theory C c-healed shared pause
require_grep 'restored shared' "$tmpdir/c-healed-C.log"
resumed c-healed-C 'theorem-context checkpoint after c_first'
tool_entry=$(grep -lx 'holbuild-tool-cache-v1' "$tmpdir"/remote/ac/*)

# Tool cache lookup happens after checkpoint restore and before HOL starts.
# Pause at the entry c-healed published to replace the module after its
# digest was checked. HOL must still reject the checkpoint and rebuild.
control=$tmpdir/control
# start_paused ENTRY THEORY NAME...: exec_theory THEORY NAME... in the
# background, paused at its first read of the cache entry ENTRY until
# release_paused.
start_paused() {
  echo "$1" > "$control/action-get-key"
  rm -f "$control/action-get-count"
  touch "$control/action-get-enable"
  shift
  exec_theory "$@" &
  worker_pid=$!
  for _ in {1..3000}; do
    [[ -s "$control/action-get-count" ]] && break
    kill -0 "$worker_pid" 2>/dev/null || break
    sleep 0.01
  done
  [[ -s "$control/action-get-count" ]] || { echo "$2-$1 did not reach the paused read" >&2; exit 1; }
}
release_paused() {
  touch "$control/action-get-release"
  wait "$worker_pid"
  worker_pid=
  rm "$control/action-get-enable" "$control/action-get-key" "$control/action-get-release"
}
mkdir -p "$(dirname "$z_module")"
cp "$tmpdir/Z.pmo" "$z_module"
post_restore() {
  local name=$1 size=${2:-} stored stored_id
  edit_c "$name"
  if [[ -n $size ]]; then
    seed_scaling_store "${modules%/*}" "$worker/checkpoint-store" "$size"
  fi
  trace_worker=${size:+1} start_paused "${tool_entry##*/}" C "$name" shared pause
  if [[ -n $size ]]; then
    stored=$(linked_checkpoint_blob "$worker")
    stored_id=$(stat -c '%d %i' "$stored")
  fi
  cp "$tmpdir/Z.pmo" "$tmpdir/replacement.pmo"
  mv "$tmpdir/replacement.pmo" "$modules"
  release_paused
  require_grep 'restored shared theorem_context checkpoint' "$tmpdir/$name-C.log"
  require_grep 'Required module missing or changed' "$tmpdir/$name-C.log"
  phase "$name-C" 'rstmodrejn:1'
  require_grep '^deps-heap=cold$' "$tmpdir/$name-C.result"
  phase "$name-C" 'rstdropn:1'
  require_grep '^status=built$' "$tmpdir/$name-C.result"
  if [[ -n $size ]]; then
    [[ $(stat -c '%d %i' "$stored") == "$stored_id" ]] ||
      { echo "recovery removed or replaced $stored" >&2; return 1; }
    require_grep 'modules_writer=none:covered' "$tmpdir/$name-C.log"
    python3 "$SCRIPT_DIR/check-trace.py" "$tmpdir/$name-C" reload "${modules%/*}" "$worker/checkpoint-store"
    clear_scaling_store "${modules%/*}" "$worker/checkpoint-store"
  fi
}
if (( trace_scaling )); then
  TIMEFORMAT="cache scaling discard at 2000: %3R s"
  time post_restore post-restore-large 2000
  cp -p "$tmpdir/A.pmo" "$modules"
  TIMEFORMAT="cache scaling discard at 20: %3R s"
  time post_restore post-restore 20
else
  post_restore post-restore
fi

# A poisoned heap entry: C's, rewritten to name the other-ID copy of A's
# module, as by a publish that hashed the store while another restore
# replaced the module there.  Every host loading it rejected the heap.
alternate_sha=$(sha256sum "$tmpdir/alternate-A.pmo" | cut -d' ' -f1)
cp "$tmpdir/alternate-A.pmo" "$tmpdir/remote/cas/$alternate_sha"
cp "$c_heap_entry" "$tmpdir/C-heap.entry"
poisoned=$(sed '1,/^manifest-text-v1$/d' "$tmpdir/C-heap.entry" | sed "s/$module_sha/$alternate_sha/")$'\n'
{
  printf 'holbuild-remote-cache-action-v2\nmanifest-sha256 %s\nmanifest-size %s\n' \
    "$(printf '%s' "$poisoned" | sha256sum | cut -d' ' -f1)" "${#poisoned}"
  awk -v old="$module_sha" -v new="$alternate_sha" -v size="$(stat -c %s "$tmpdir/alternate-A.pmo")" \
    '$1 == "blob" { if ($2 == old) print "blob", new, size; else print }' "$tmpdir/C-heap.entry"
  printf 'manifest-text-v1\n%s' "$poisoned"
} > "$tmpdir/C-poisoned.entry"
# poisoned_once NAME: C's run NAME gave the poisoned heap up before HOL
# loaded it, built, and replaced the entry.
poisoned_once() {
  phase "$1" 'rstmoddropn:1'
  require_grep "the shared deps-loaded heap's entry names a theory module of another id: .*-A-.*\.pmo" "$tmpdir/$1.log"
  if grep -qE '^phase-ms=(.*,)?(rstdropn|rstmodrejn):' "$tmpdir/$1.result"; then
    echo "$1 loaded the poisoned heap" >&2; cat "$tmpdir/$1.result" >&2; exit 1
  fi
  require_grep '^status=built$' "$tmpdir/$1.result"
  if cmp -s "$tmpdir/C-poisoned.entry" "$c_heap_entry"; then
    echo "$1 left the poisoned entry" >&2; exit 1
  fi
}
# Cold: W lacks A's module, and the copy it fetches has another ID than C's
# heap requires.  A second cache node of its own holds the same entries
# (not their blobs): the replacements must reach it too.
cp "$tmpdir/C-poisoned.entry" "$c_heap_entry"
mkdir -p "$tmpdir/replica/ac"
cp "$tmpdir"/remote/ac/* "$tmpdir/replica/ac/"
start_remote_cache_server "$tmpdir/replica" "$tmpdir/replica-server"
server_pids+=("$server_pid")
replica_url=$remote_url
remote_url=$primary_url,$replica_url
rm -rf "$worker_modules" "$worker/checkpoint-store" "$worker/checkpoints"
edit_c cold-poisoned
exec_theory C cold-poisoned
poisoned_once cold-poisoned-C
# Its checkpoints replace those chained to the poisoned heap, so the next
# edit resumes from them.
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
edit_c cold-repaired
exec_theory C cold-repaired
resumed cold-repaired-C 'theorem-context checkpoint after c_first'
if grep -qE '^phase-ms=(.*,)?rstrejectn:' "$tmpdir/cold-repaired-C.result"; then
  echo "cold-repaired-C found a checkpoint entry on the replaced heap" >&2; cat "$tmpdir/cold-repaired-C.result" >&2; exit 1
fi
for entry in "$tmpdir"/replica/ac/*; do
  primary_entry=$tmpdir/remote/ac/${entry##*/}
  [[ -f "$primary_entry" ]] && grep -qxE 'holbuild-shared-(heap|checkpoint)-v1' "$entry" || continue
  cmp -s "$entry" "$primary_entry" ||
    { echo "the cache nodes hold different shared entries ${entry##*/}" >&2; exit 1; }
done
# Back to one node, holding what either was given.
remote_url=$primary_url
cp -n "$tmpdir"/replica/ac/* "$tmpdir/remote/ac/"
[[ ! -d "$tmpdir/replica/cas" ]] || cp -n "$tmpdir"/replica/cas/* "$tmpdir/remote/cas/"

# C's run gives the poisoned heap up again, and A's module is replaced by
# the other-ID copy while its publish reads the claim on C's heap: it
# publishes the heap with the modules it linked when the preload saved it,
# replacing the entry.
cp "$tmpdir/C-poisoned.entry" "$c_heap_entry"
rm -rf "$worker_modules" "$worker/checkpoint-store" "$worker/checkpoints"
mkdir -p "$(dirname "$modules")"
cp "$tmpdir/A.pmo" "$modules"
edit_c publish-swap
start_paused "${c_claim##*/}" C publish-swap
cp "$tmpdir/alternate-A.pmo" "$tmpdir/replacement.pmo"
mv "$tmpdir/replacement.pmo" "$modules"
release_paused
phase publish-swap-C 'rstmoddropn:1'
require_grep '^status=built$' "$tmpdir/publish-swap-C.result"
if grep -q 'not publishing the shared deps-loaded heap' "$tmpdir/publish-swap-C.log"; then
  echo 'publish-swap-C published no heap' >&2; cat "$tmpdir/publish-swap-C.log" >&2; exit 1
fi
grep -qx "blob=$module_sha module ${modules##*/}" "$c_heap_entry" ||
  { echo "C's republished heap doesn't load the copy of A's module its preload loaded" >&2; exit 1; }
[[ -z $(find "$worker_modules" -name '*.heap-snapshot*') ]] ||
  { echo 'publish-swap-C left its snapshot of the heap modules' >&2; exit 1; }
cp "$tmpdir/C-poisoned.entry" "$c_heap_entry"

# Again, but A's module is replaced, or gone, while the parent takes the
# heap the preload saved, before it links the heap's modules: it
# publishes no heap, and the child goes on.
capture_paused() {
  rm -rf "$tmpdir/capture"
  mkdir "$tmpdir/capture"
  HOLBUILD_TEST_CAPTURE_PAUSE=$tmpdir/capture exec_theory C "$1" &
  worker_pid=$!
  for _ in {1..6000}; do
    [[ -e "$tmpdir/capture/reached" ]] && break
    kill -0 "$worker_pid" 2>/dev/null || break
    sleep 0.01
  done
  [[ -e "$tmpdir/capture/reached" ]] || { echo "$1-C did not reach the heap capture" >&2; exit 1; }
}
capture_released() {
  touch "$tmpdir/capture/release"
  for _ in {1..6000}; do
    kill -0 "$worker_pid" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$worker_pid" 2>/dev/null; then
    kill "$worker_pid"
    echo "the released worker did not finish" >&2
    exit 1
  fi
  wait "$worker_pid"
  worker_pid=
}
for change in swap removal; do
  rm -rf "$worker_modules" "$worker/checkpoint-store" "$worker/checkpoints"
  mkdir -p "$(dirname "$modules")"
  cp "$tmpdir/A.pmo" "$modules"
  edit_c "capture-$change"
  capture_paused "capture-$change"
  if [[ $change == swap ]]; then
    cp "$tmpdir/alternate-A.pmo" "$tmpdir/replacement.pmo"
    mv "$tmpdir/replacement.pmo" "$modules"
    expected="not sharing the deps-loaded heap: its theory module .*-A-.*\.pmo was replaced by one of another id"
  else
    rm "$modules"
    expected="not sharing the deps-loaded heap: its theory module .*-A-.*\\.pmo is gone"
  fi
  capture_released
  require_grep '^status=built$' "$tmpdir/capture-$change-C.result"
  require_grep "$expected" "$tmpdir/capture-$change-C.log"
  cmp "$tmpdir/C-poisoned.entry" "$c_heap_entry" ||
    { echo "capture-$change-C published its heap" >&2; exit 1; }
  [[ -z $(find "$worker_modules" -name '*.heap-snapshot*') ]] ||
    { echo "capture-$change-C left a snapshot of the heap modules" >&2; exit 1; }
done
# A run whose result can't be written, once its capture took the heap,
# publishes nothing and leaves no snapshot.
rm -rf "$worker_modules" "$worker/checkpoint-store" "$worker/checkpoints"
mkdir -p "$(dirname "$modules")"
cp "$tmpdir/A.pmo" "$modules"
edit_c capture-unwritten
exec_action_client action-spec --upload CTheory > "$tmpdir/capture-unwritten.batch"
spec=$(action_field "$tmpdir/capture-unwritten.batch" deps-modules:CTheory 4)
[[ -n $spec ]] || { echo "C has no action: $(cat "$tmpdir/capture-unwritten.batch")" >&2; exit 1; }
# A directory in the result's place.
mkdir "$tmpdir/capture-unwritten.result"
if HOLBUILD_CACHE=$worker "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$spec" --share-heaps \
     --cache-limit-gb 1000 --result "$tmpdir/capture-unwritten.result" > "$tmpdir/capture-unwritten.log" 2>&1; then
  echo "capture-unwritten-C wrote no result, yet succeeded" >&2; exit 1
fi
if grep -q 'not sharing the deps-loaded heap' "$tmpdir/capture-unwritten.log"; then
  echo "capture-unwritten-C did not take its heap:" >&2; cat "$tmpdir/capture-unwritten.log" >&2; exit 1
fi
cmp "$tmpdir/C-poisoned.entry" "$c_heap_entry" || { echo "capture-unwritten-C published its heap" >&2; exit 1; }
[[ -z $(find "$worker_modules" -name '*.heap-snapshot*') ]] ||
  { echo "capture-unwritten-C left a snapshot of the heap modules" >&2; exit 1; }
rm -f "$modules"
cp "$tmpdir/alternate-A.pmo" "$modules"
sleep 2
(cd "$HOLBUILD_ROOT" &&
  VERIFY_STORE=$(dirname "$modules") VERIFY_MODE=seed VERIFY_MODULE=${modules##*/} \
  "${HOLBUILD_POLY:-poly}" --script "$SCRIPT_DIR/../verified-module-record/check.sml")
[[ -f "$module_record" ]]

# Warm: W already holds the copy the entry names, so it fetches nothing,
# but gives the heap up all the same.  C's own heap loads that copy.
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
edit_c warm-poisoned
warm_requests=$(wc -l < "$server_log")
exec_theory C warm-poisoned
poisoned_once warm-poisoned-C
# A warm record supplies the original observation. The private link
# confirmation must still read and hash the module independently.
phase warm-poisoned-C 'rstmodhashn:1'
if tail -n +"$((warm_requests + 1))" "$server_log" | grep -qx "GET /cas/$alternate_sha"; then
  echo "warm-poisoned-C fetched the module it held" >&2; exit 1
fi
grep -qx "blob=$alternate_sha module ${modules##*/}" "$c_heap_entry" ||
  { echo "C's new heap doesn't load the copy of A's module W holds" >&2; exit 1; }
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
edit_c warm-repaired
exec_theory C warm-repaired
resumed warm-repaired-C 'theorem-context checkpoint after c_first'
if grep -qE '^phase-ms=(.*,)?rstrejectn:' "$tmpdir/warm-repaired-C.result"; then
  echo "warm-repaired-C found a checkpoint entry on the replaced heap" >&2; cat "$tmpdir/warm-repaired-C.result" >&2; exit 1
fi

# The host cache still serves C's older, non-short heap. Its module is
# valid for that heap, but fetching it would overwrite the warm module
# already used by the replacement heap.
c_heap_key=${c_heap_entry##*/}
cp "$tmpdir/C-heap.entry" "$tmpdir/control/ac-stale-$c_heap_key"
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
c_stale_requests=$(wc -l < "$server_log")
edit_c stale-modules
exec_theory C stale-modules
[[ ! -e "$tmpdir/control/ac-stale-$c_heap_key" ]] ||
  { echo "C's non-short heap entry was not revalidated" >&2; exit 1; }
resumed stale-modules-C 'theorem-context checkpoint after c_first'
if tail -n +"$((c_stale_requests + 1))" "$server_log" | grep -x "GET /cas/$module_sha" >/dev/null; then
  echo "C fetched the superseded heap's module" >&2; exit 1
fi
[[ $(sha256sum "$modules" | cut -d' ' -f1) == "$alternate_sha" ]]

# Two valid heaps need different copies of A's module: C's the other-ID
# one, B's the first.  A restore of B's heap on the same host installs B's
# copy after C's restore checked its own and before C's HOL opens it: C's
# HOL rejects the heap once and C rebuilds, leaving its entry as it was,
# and each resumes on its next edit.  (One worker cache runs one action at
# a time; on a fleet host, workers share the module store.)
cp "$c_heap_entry" "$tmpdir/C-alternate.entry"
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
edit_c overlap
start_paused "${tool_entry##*/}" C overlap shared pause
cp "$tmpdir/A.pmo" "$tmpdir/replacement.pmo"
mv "$tmpdir/replacement.pmo" "$modules"
release_paused
phase overlap-C 'rstmodrejn:1'
if grep -qE '^phase-ms=(.*,)?rstmoddropn:' "$tmpdir/overlap-C.result"; then
  echo 'overlap-C gave the heap up' >&2; cat "$tmpdir/overlap-C.result" >&2; exit 1
fi
require_grep '^status=built$' "$tmpdir/overlap-C.result"
cmp "$tmpdir/C-alternate.entry" "$c_heap_entry"
for theory in C B; do
  rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
  "edit_${theory,,}" after-overlap
  exec_theory "$theory" "${theory,,}-after-overlap"
  phase "${theory,,}-after-overlap-$theory" 'rstmodn:1'
  resumed "${theory,,}-after-overlap-$theory"
done

# A proof-only change to A (here, a source line moved) changes ATheory.dat
# but not B's dependencies' key, so B's shared heap still loads A's old
# module.  W, lacking it, fetches it as the heap's entry lists it, not by
# the current ATheory.dat.
sed -i 's/^Definition a_value_def:/(* moved down a line *)\nDefinition a_value_def:/' "$project/src/AScript.sml"
rm -rf "$worker_modules" "$worker/checkpoint-store" "$worker/checkpoints"
edit_b seven
exec_theory B proof-edit
require_grep 'restored shared' "$tmpdir/proof-edit-B.log"
phase proof-edit-B 'rstmodn:1'
resumed proof-edit-B 'theorem-context checkpoint after b_first'
[[ -f "$modules" ]] || { echo "A's old module wasn't fetched to $modules" >&2; exit 1; }
# W's store has A's module for the current ATheory.dat too, under its own
# name.
[[ $(find "$worker_modules" -name '*-A-*.pmo' | wc -l) == 2 ]] ||
  { echo "A's proof-only change didn't change ATheory.dat" >&2; exit 1; }

# A cache in front of the store still serves B's short heap entry, and
# the checkpoint entries chained to it, after the store's were replaced:
# the run reads the store's past them, and resumes on the replacement.
heap_key=${short_entry##*/}
export HOLBUILD_TEST_MODULE_MIN_MISSING=1
cp "$tmpdir/short.entry" "$tmpdir/control/ac-stale-$heap_key"
for entry in "$tmpdir"/short-checkpoints/*; do
  cp "$entry" "$tmpdir/control/ac-stale-${entry##*/}"
done
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
edit_b stale-short
exec_theory B stale-short
grep -qx "$heap_key" "$tmpdir/control/no-cache-gets" && [[ ! -e "$tmpdir/control/ac-stale-$heap_key" ]] ||
  { echo "stale-short-B didn't read the heap entry past the cache's copy" >&2; exit 1; }
resumed stale-short-B 'theorem-context checkpoint after b_first'
if grep -qE '^phase-ms=(.*,)?rstrejectn:' "$tmpdir/stale-short-B.result"; then
  echo "stale-short-B rejected a checkpoint entry the cache served stale" >&2; cat "$tmpdir/stale-short-B.log" >&2; exit 1
fi
rm -f "$tmpdir"/control/ac-stale-*
# A host declines a short heap once: the store's entry is short again, and
# the second run on W restores it as it is.
for run in redeclined kept; do
  cp "$tmpdir/short.entry" "$short_entry"
  rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
  edit_b "$run"
  exec_theory B "$run"
done
phase redeclined-B 'rstheapdeclinen:1'
if grep -qE '^phase-ms=(.*,)?rstheapdeclinen:' "$tmpdir/kept-B.result"; then
  echo "kept-B declined a heap W had declined already" >&2; cat "$tmpdir/kept-B.result" >&2; exit 1
fi
require_grep 'restored shared' "$tmpdir/kept-B.log"
[[ $(declined | wc -l) -eq 1 ]] ||
  { echo "W recorded the declined heap again:" >&2; declined >&2; exit 1; }

# An edit's own failed prefix on a short heap resumes rather than the heap
# being declined, which would replay B up to it.  B fails on the short heap
# W keeps (it declined it once), publishing a failed prefix on it; with the
# decline forgotten, the next failing edit resumes from that prefix.
cp "$tmpdir/short.entry" "$short_entry"
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
break_b
proof_fails=1 exec_theory B broken
require_grep 'restored shared' "$tmpdir/broken-B.log"
rm -f $(declined)
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
sed -i 's/b_second broken/b_second still broken/' "$project/src/BScript.sml"
proof_fails=1 exec_theory B rebroken
phase rebroken-B 'resfpn:1'
if grep -qE '^phase-ms=(.*,)?rstheapdeclinen:' "$tmpdir/rebroken-B.result"; then
  echo "rebroken-B declined the short heap under its failed prefix" >&2; cat "$tmpdir/rebroken-B.result" >&2; exit 1
fi
[[ -z $(declined) ]] || { echo "rebroken-B kept a decline:" >&2; declined >&2; exit 1; }
# Each check below starts from the store as rebroken-B left it.
cp -a "$tmpdir/remote/ac" "$tmpdir/ac-rebroken"
from_rebroken() {
  find "$tmpdir/remote/ac" -type f -delete
  cp -a "$tmpdir/ac-rebroken/." "$tmpdir/remote/ac/"
  rm -f $(declined)
  rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
}
# A failed prefix the index lists that no longer restores leaves the
# decline to be judged.
for entry in $(grep -lx "blob=$short_heap heap.*" "$tmpdir"/remote/ac/*); do
  [[ $entry == "$short_entry" ]] || rm "$entry"
done
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
sed -i 's/b_second still broken/b_second broken once more/' "$project/src/BScript.sml"
proof_fails=1 exec_theory B unrestored
phase unrestored-B 'rstheapdeclinen:1'
# The repaired proof resumes from the failed prefix too, and publishes the
# checkpoints past it (here, after b_second, which a theorem added after it
# gives).  The index keeps listing the failed prefix, but a later build
# lists those deeper checkpoints ahead of it, so the decline is judged
# first, and the host replaces the short heap once.
from_rebroken
edit_b repaired
cat >> "$project/src/BScript.sml" <<'SML'

Theorem b_third:
  T
Proof
  simp[]
QED
SML
exec_theory B repaired
phase repaired-B 'resfpn:1'
if grep -qE '^phase-ms=(.*,)?rstheapdeclinen:' "$tmpdir/repaired-B.result"; then
  echo "repaired-B declined the short heap under its failed prefix" >&2; cat "$tmpdir/repaired-B.result" >&2; exit 1
fi
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
echo '(* salted *)' >> "$project/src/BScript.sml"
exec_theory B salted
phase salted-B 'rstheapdeclinen:1'
sed -i -e '/^(\* salted \*)$/d' -e '/^Theorem b_third:/,/^QED$/d' "$project/src/BScript.sml"
# Without the heap's checkpoint index every candidate is probed, among them
# a failed prefix in each theorem, so nothing says the edit has one: the
# short heap is declined.
from_rebroken
indexes=$(grep -lx 'holbuild-shared-checkpoint-index-v1' "$tmpdir"/remote/ac/* || true)
[[ -n $indexes ]] || { echo "no checkpoint index was published" >&2; exit 1; }
rm -f $indexes
break_b
proof_fails=1 exec_theory B unindexed
require_grep 'no shared checkpoint index' "$tmpdir/unindexed-B.log"
phase unindexed-B 'rstheapdeclinen:1'

# A heap publish asks each node to check its store for the modules.  D's
# heap loads three modules, A's, Z's and C's.  Their blobs are gone from the
# store, as when an object store expired them while a host's cache kept its
# own copies.
cat > "$project/src/DScript.sml" <<'SML'
Theory D
Ancestors C

Theorem d_thm:
  T
Proof
  simp[] (* d_thm *)
QED
SML
edit_d() { sed -i "s/(\* d_thm.*\*)/(* d_thm $1 *)/" "$project/src/DScript.sml"; }
rm -rf "$worker_modules" "$worker/checkpoint-store" "$worker/checkpoints"
# The checks above left the cache without Z's and C's results.
deps="A Z C" exec_theory D d-modules unshared
d_modules=$(find "$worker_modules" -name '*.pmo' | grep -E -- '-(A|Z|C)-' || true)
[[ $(wc -l <<< "$d_modules") -eq 3 ]] || { echo "W's store lacks D's three modules: $d_modules" >&2; exit 1; }
d_module_shas=$(for module in $d_modules; do sha256sum "$module" | cut -d' ' -f1; done)
# d_publish NAME: D's run NAME on W, from a fresh preload over the three
# modules, after the store lost them; its requests to either node in
# d_requests.
mirror_log=$tmpdir/mirror/requests.log
d_publish() {
  local before mirror_before
  for sha in $d_module_shas; do rm -f "$tmpdir/remote/cas/$sha"; done
  rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
  edit_d "$1"
  before=$(wc -l < "$server_log")
  mirror_before=$(wc -l < "$mirror_log")
  exec_theory D "$1"
  d_requests=$(tail -n +"$((before + 1))" "$server_log"; tail -n +"$((mirror_before + 1))" "$mirror_log")
}
d_heap_entries() {
  grep -lE '^blob=[0-9a-f]+ module .*-C-' $(grep -lx 'holbuild-shared-heap-v1' "$tmpdir"/remote/ac/*) || true
}
# d_put_modules NAME: D's run NAME put each module.
d_put_modules() {
  for sha in $d_module_shas; do
    grep -qx "PUT /cas/$sha" <<< "$d_requests" || { echo "$1 didn't put the module $sha" >&2; cat "$tmpdir/$1-D.log" >&2; exit 1; }
  done
}

# A node that checked its store and marks the 404 says the store lost the
# module: the worker doesn't publish a heap others couldn't load, and puts
# none of its modules.  The node still holds its own copies, which answer a
# HEAD without the check.
touch "$tmpdir/control/refresh-checks"
for sha in $d_module_shas; do touch "$tmpdir/control/cas-cached-$sha"; done
d_publish d-marked
rm "$tmpdir/control/refresh-checks"
for sha in $d_module_shas; do
  [[ ! -e $tmpdir/control/cas-cached-$sha ]] || { echo "d-marked's probe didn't check the store for $sha" >&2; exit 1; }
done
require_grep "not publishing the shared deps-loaded heap: the remote cache's store lost its theory module" \
  "$tmpdir/d-marked-D.log"
for sha in $d_module_shas; do
  if grep -qx "PUT /cas/$sha" <<< "$d_requests"; then echo "d-marked put the module $sha" >&2; exit 1; fi
done
[[ -z $(d_heap_entries) ]] || { echo "d-marked published D's heap" >&2; exit 1; }

# An unmarked 404, from a cache that doesn't check its store, leaves the
# modules to be put, and the heap is published.
d_publish d-unmarked
d_put_modules d-unmarked
[[ -n $(d_heap_entries) ]] || { echo "d-unmarked didn't publish D's heap" >&2; cat "$tmpdir/d-unmarked-D.log" >&2; exit 1; }

# A ring with a node that refuses connections: a probe that passes it on the
# way to a 404 is a miss, not a failure, so the cache stays enabled and the
# modules and the heap are put.  The dead node is one that ranks first for
# each module, so every probe passes it.
dead_first() {
  local sha other
  for sha in $d_module_shas; do
    for other in "$primary_url" "$mirror_url"; do
      [[ $(printf '%s:%s' "$1" "$sha" | sha256sum | cut -d' ' -f1) > \
         $(printf '%s:%s' "$other" "$sha" | sha256sum | cut -d' ' -f1) ]] || return 1
    done
  done
}
dead=0
until dead_first "http://127.0.0.1:1/dead$dead"; do dead=$((dead + 1)); done
rm -f $(d_heap_entries)
remote_url=$primary_url,$mirror_url,http://127.0.0.1:1/dead$dead
d_publish d-ring
remote_url=$primary_url
d_put_modules d-ring
[[ -n $(d_heap_entries) ]] || { echo "d-ring didn't publish D's heap" >&2; cat "$tmpdir/d-ring-D.log" >&2; exit 1; }
if grep -q 'remote cache disabled' "$tmpdir/d-ring-D.log"; then
  echo "d-ring's probes disabled the cache:" >&2; cat "$tmpdir/d-ring-D.log" >&2; exit 1
fi

# Publish D's heap with some modules before the store has a base list.
d_entry=$(d_heap_entries)
c_module=$(find "$worker_modules" -name '*-C-*.pmo')
c_sha=$(sha256sum "$c_module" | cut -d' ' -f1)
rm "$d_entry" "$c_module" "$tmpdir/remote/cas/$c_sha"
hide_base_lists
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
edit_d partial
exec_theory D partial
require_grep '^blob=.* module .*-A-' "$d_entry"
if grep -qE '^missing=|^blob=.* module .*-C-' "$d_entry"; then
  echo "D did not publish an uncounted partial heap" >&2; cat "$d_entry" >&2; exit 1
fi
restore_base_lists
cp "$d_entry" "$tmpdir/partial.entry"

cat >> "$project/src/DScript.sml" <<'SML'

Theorem d_second:
  T
Proof
  FAIL_TAC "first failure"
QED
SML
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
HOLBUILD_TEST_MODULE_MIN_MISSING=2 proof_fails=1 exec_theory D partial-broken
resumed partial-broken-D
phase partial-broken-D 'depsmissn:1'

export HOLBUILD_TEST_MODULE_MIN_MISSING=1
rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
sed -i 's/first failure/second failure/' "$project/src/DScript.sml"
proof_fails=1 exec_theory D partial-rebroken
phase partial-rebroken-D 'resfpn:1'
phase partial-rebroken-D 'depsmissn:1'
cmp "$tmpdir/partial.entry" "$d_entry"

rm -rf "$worker/checkpoint-store" "$worker/checkpoints"
sed -i -e '/^Theorem d_second:/,$d' -e 's/simp\[\] (\* d_thm/ACCEPT_TAC TRUTH (* d_thm/' "$project/src/DScript.sml"
exec_theory D replace-partial
phase replace-partial-D 'rstheapdeclinen:1'
phase replace-partial-D 'depsmissn:0'
grep -qx 'missing=0' "$d_entry" ||
  { echo "the partial uncounted heap was not replaced" >&2; cat "$d_entry" "$tmpdir/replace-partial-D.log" >&2; exit 1; }
