#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"

# exec-action --share-heaps: a worker whose local heap, checkpoints and store
# are gone resumes from the heap and checkpoints an earlier run published,
# and builds the same outputs as a cold worker does.

tmpdir=$(make_temp_dir)
server_pids=()
other_fs=""
cleanup() {
  [[ -z "$other_fs" ]] || rm -rf "$other_fs"
  cleanup_pids TERM ${server_pids[@]+"${server_pids[@]}"}
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

# Two remote caches: the sharing worker's, and a cold worker's to compare.
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server" "$tmpdir/control"
server_pids+=("$server_pid")
shared_url=$remote_url
start_remote_cache_server "$tmpdir/remote-cold" "$tmpdir/server-cold"
server_pids+=("$server_pid")
cold_url=$remote_url
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" share
write_action_theorem "$project" A bool a_thm 'simp[]'

# write_t FIRST THIRD [FOURTH [FIFTH]]: theory T, its first theorem's
# statement and its later theorems' proofs varied.  A theorem's context
# checkpoint is the state after it.
write_t() {
  cat > "$project/src/TScript.sml" <<SML
Theory T
Ancestors A

Theorem t1:
  $1
Proof
  simp[]
QED

Theorem t2:
  T /\\ T
Proof
  ACCEPT_TAC (CONJ a_thm a_thm)
QED

Theorem t3:
  T /\\ (1 = 1)
Proof
  CONJ_TAC >- ACCEPT_TAC TRUTH >> $2
QED

Theorem t4:
  T
Proof
  ${3:-simp[]}
QED

Theorem t5:
  T
Proof
  ${4:-simp[]}
QED
SML
}

# worker NAME URL CACHE [OPTION...]: exec-action of T's current spec on the
# cache root CACHE; the record goes to $tmpdir/NAME.result.
worker() {
  local name=$1 url=$2 cache=$3 spec=$4
  shift 4
  link_hol_toolchain_cache "$cache"
  remote_url=$url run_exec_action_worker "$name" "$cache" "$spec" "$PWD" "$@"
}


shared=$tmpdir/worker-shared
cold=$tmpdir/worker-cold

# export VERSION [OPTION...]: T's spec in both remote caches, and A built in both.
export_t() {
  local version=$1 url
  shift
  for url in "$shared_url" "$cold_url"; do
    remote_url=$url exec_action_client action-spec --upload "$@" TTheory \
      > "$tmpdir/batch-$version-${url##*:}.txt"
  done
  batch=$tmpdir/batch-$version-${shared_url##*:}.txt
  spec_t=$(action_field "$batch" share:TTheory 4)
  ac_t=$(action_field "$batch" share:TTheory 3)
  spec_a=$(action_field "$batch" share:ATheory 4)
  if [[ -n "$spec_a" ]]; then
    worker "a-shared-$version" "$shared_url" "$shared" "$spec_a" --share-heaps
    expect_exec_action "a-shared-$version" 0 "status=built"
    worker "a-cold-$version" "$cold_url" "$cold" "$spec_a"
    expect_exec_action "a-cold-$version" 0 "status=built"
  fi
  [[ -n "$spec_t" ]] || { cat "$batch" >&2; exit 1; }
}

# cold VERSION CODE: T built from scratch on the cold remote.
cold() {
  rm -rf "$cold/checkpoints"
  worker "cold-$1" "$cold_url" "$cold" "$spec_t"
  expect_exec_action "cold-$1" "$2"
}

# same_outputs VERSION: both remotes hold the same entry for T.
same_outputs() {
  cmp "$tmpdir/remote/ac/$ac_t" "$tmpdir/remote-cold/ac/$ac_t" || {
    echo "version $1: the sharing worker's outputs differ from a cold build's" >&2
    exit 1
  }
}

# Only the remote cache holds what an earlier run shared.
forget_local() { rm -rf "$shared/checkpoints" "$shared/checkpoint-store"; }

# heap_line VERSION WHAT: the deps heap's key and result in the worker's
# lookup or publish line, which the worker prints once.
heap_line() {
  local found
  found=$(sed -n "s/^holbuild shared-heap $2 theory=share:[^ ]* heap=\([0-9a-f]\{64\}\) result=\([a-z-]*\)\( checkpoints=[0-9]*\)\?\$/\1 \2/p" \
            "$tmpdir/$1.log")
  [[ $(printf '%s\n' "$found" | grep -c .) == 1 ]] || {
    echo "version $1: not one shared-heap $2 line:" >&2; cat "$tmpdir/$1.log" >&2; exit 1; }
  echo "$found"
}

# resumed VERSION FROM KIND: the sharing worker restored a KIND checkpoint,
# resumed from it as FROM, and kept it.
resumed() {
  require_grep "restored shared $3" "$tmpdir/$1.log"
  require_grep "from: $2" "$tmpdir/$1.log"
  if grep -qE "discarding|not resuming from" "$tmpdir/$1.log"; then
    echo "version $1: the build discarded the restored state" >&2
    cat "$tmpdir/$1.log" >&2
    exit 1
  fi
}

# store_intact VERSION: every blob in the worker's checkpoint store before
# VERSION's traced run, and every blob it linked, is still there, and every
# blob still has the SHA-256 it is named by, whatever the run did to the
# states it linked.
store_intact() {
  local blob
  while read -r blob; do
    [[ -e $blob ]] || { echo "version $1 removed store blob $blob" >&2; exit 1; }
  done < <(cat "$tmpdir/$1.store"
           [[ -z $trace_links ]] ||
             sed -n 's/^[a-z]*(\(AT_FDCWD, \)\?"\([^"]*checkpoint-store\/[^"]*\)".* = 0$/\2/p' "$tmpdir/$1.links".*)
  for blob in "$shared"/checkpoint-store/*/*; do
    [[ -f $blob ]] || continue  # a family's records/ and record-locks/ directories
    [[ $(sha256sum < "$blob" | cut -c1-64) == "$(basename "$blob")" ]] || {
      echo "version $1 changed store blob $blob" >&2; exit 1; }
  done
}

# traced_worker NAME ARGS...: worker NAME ARGS..., with the checkpoint store's
# blobs before it in $tmpdir/NAME.store, and the link and symlink calls of the
# worker and its children in $tmpdir/NAME.links.<pid>, a file per thread, so
# no call is split across lines when threads place states at once: the
# action's checkpoint tree is emptied after its result, so how its states were
# placed shows only in the calls that placed them.  Traced on Linux only,
# with strace; elsewhere the link checks are skipped.
trace_links=
if [[ $(uname -s) == Linux ]]; then
  command -v strace > /dev/null || { echo "strace is required" >&2; exit 1; }
  trace_links=1
fi
traced_worker() {
  compgen -G "$shared/checkpoint-store/*/*" > "$tmpdir/$1.store" || true
  [[ -n $trace_links ]] || { worker "$@"; return; }
  local name=$1 real=$HOLBUILD_BIN
  cat > "$tmpdir/traced-holbuild" <<SH
#!/usr/bin/env bash
exec strace -ff -qq -s 4096 -e trace=link,linkat,symlink,symlinkat -o "$tmpdir/$name.links" "$real" "\$@"
SH
  chmod +x "$tmpdir/traced-holbuild"
  HOLBUILD_BIN=$tmpdir/traced-holbuild worker "$@"
}

# store_linked VERSION THEOREM: VERSION placed THEOREM's failed prefix with a
# hard link from the checkpoint store (or across file systems, which v10
# covers for contexts, a symbolic one) that succeeded: a failed link falls
# back to a copy that rstcopykb doesn't count.
store_linked() {
  [[ -n $trace_links ]] || return 0
  grep -qE "checkpoint-store/[^\"]*\",( AT_FDCWD,)? \"[^\"]*/\.failed/$2_failed_prefix\.save\".* = 0\$" "$tmpdir/$1.links".* || {
    echo "version $1 did not link $2's failed prefix from the store:" >&2; cat "$tmpdir/$1.links".* >&2; exit 1; }
}

write_t "T" "simp[]"
export_t v1
# The dependency, which isn't a target, passed and so shared nothing.
if grep -qlx "holbuild-shared-heap-v1" "$tmpdir"/remote/ac/* 2>/dev/null; then
  echo "the dependency A shared a heap" >&2; exit 1
fi
requests=$tmpdir/server/requests.log
before_v1=$(wc -l < "$requests")
worker v1 "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action v1 0 "status=built"
# With no heap published yet, the worker's restore, before its first upload,
# looked for no checkpoint on it.
tail -n +"$((before_v1 + 1))" "$requests" | awk '$1 == "PUT" { exit } $1 == "GET" { print $2 }' | grep '^/ac/' \
  | sort -u | while read -r path; do
  if [[ -f "$tmpdir/remote$path" ]] && grep -q "holbuild-shared-checkpoint-v1" "$tmpdir/remote$path"; then
    echo "v1 looked for the checkpoint $path before any heap was shared" >&2
    exit 1
  fi
done
[[ -d "$shared/checkpoint-store" ]] || { echo "v1 added nothing to the store" >&2; exit 1; }
# The worker's log names the heap it looked up and published, under the key
# the cache holds it at, so a later miss joins to the publish.
read -r heap_v1 lookup_v1 < <(heap_line v1 lookup)
read -r published_key published_v1 < <(heap_line v1 publish)
[[ "$lookup_v1 $published_v1 $published_key" == "miss published $heap_v1" ]] || {
  echo "v1 logged lookup $lookup_v1 and publish $published_v1 of $published_key, not a miss and a publish of $heap_v1" >&2
  exit 1; }
require_grep '^holbuild-shared-heap-v1$' \
  "$tmpdir/remote/ac/$(exec_action_cache_key "$heap_v1")"
# A dependency that passed, not a target, publishes nothing, and says so.
grep -qE '^holbuild shared-heap publish theory=share:[^ ]* heap=[0-9a-f]{64} result=non-target checkpoints=0$' \
  "$tmpdir/a-shared-v1.log" || { echo "A logged no non-target publish:" >&2; cat "$tmpdir/a-shared-v1.log" >&2; exit 1; }
[[ ! -e "$shared/checkpoints" ]] || { echo "the private checkpoint tree outlived the action" >&2; exit 1; }
# It counts the checkpoint entries it published.
checkpoints_v1=$(sed -n 's/^holbuild shared-heap publish .* checkpoints=\([0-9]*\)$/\1/p' "$tmpdir/v1.log")
[[ "$checkpoints_v1" -gt 0 &&
   "$checkpoints_v1" == "$(grep -lx 'holbuild-shared-checkpoint-v1' "$tmpdir"/remote/ac/* | wc -l)" ]] || {
  echo "v1 logged checkpoints=$checkpoints_v1, not the checkpoint entries the cache holds" >&2; exit 1; }

# An edit of the first theorem resumes from the shared heap alone.
write_t "T \\/ F" "simp[]"
export_t v2
cold v2 0
forget_local
HOLBUILD_CACHE_TRACE=1 worker v2 "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action v2 0 "status=built"
resumed v2 "deps-loaded checkpoint" "deps-loaded heap"
[[ "$(heap_line v2 lookup)" == "$heap_v1 hit" ]] || { echo "v2 logged no hit on the heap v1 published" >&2; exit 1; }
# The restore took its blobs zstd-encoded and decoded them itself.
require_grep "remote cache decode .* zstd threads=4" "$tmpdir/v2.log"
if grep -q "remote cache decode .* \(identity\|fallback\)" "$tmpdir/v2.log"; then
  echo "v2 fetched a blob without decoding it in parallel:" >&2
  grep "remote cache decode" "$tmpdir/v2.log" >&2
  exit 1
fi
# None of the published checkpoints is on the edited script's prefix, and
# the index says so without a probe of each.
require_grep "shared checkpoint index lists 0 of" "$tmpdir/v2.log"
same_outputs v2

# An edit of a late theorem resumes from the context after the one before.
write_t "T \\/ F" "REFL_TAC"
export_t v3
cold v3 0
forget_local
worker v3 "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action v3 0 "status=built"
resumed v3 "theorem-context checkpoint after t2" "theorem_context checkpoint"
require_grep "shared checkpoint index lists [1-9][0-9]* of" "$tmpdir/v3.log"
same_outputs v3
# With an empty store the restore fetched the heap and its chain, and says so.
for step in rstprobe rstplace rstfetch rstfetchn rstfetchkb rstheap rstheapkb rstindexn rstgetn resctxn resboundary; do
  grep -qE "^phase-ms=(.*,)?$step:[0-9]+(,|\$)" "$tmpdir/v3.result" || {
    echo "v3's record lacks restore step $step:" >&2; cat "$tmpdir/v3.result" >&2; exit 1; }
done
if grep -qE "^phase-ms=(.*,)?rsthitn:" "$tmpdir/v3.result"; then
  echo "v3 counted store hits in an empty store:" >&2; cat "$tmpdir/v3.result" >&2; exit 1
fi

# The index of the checkpoints published on each heap: a restore probes only
# the checkpoints it lists, and probes every candidate without one.
index_entries() { grep -lx "holbuild-shared-checkpoint-index-v1" "$tmpdir"/remote/ac/* || true; }
# index_entry KEY...: an index entry listing just KEYS.
index_entry() {
  local manifest
  manifest="holbuild-shared-checkpoint-index-v1"$'\n'
  for key in "$@"; do manifest+="checkpoint=$key"$'\n'; done
  printf 'holbuild-remote-cache-action-v2\nmanifest-sha256 %s\nmanifest-size %s\nmanifest-text-v1\n%s' \
    "$(printf '%s' "$manifest" | sha256sum | cut -d' ' -f1)" "${#manifest}" "$manifest"
}
# set_index KEY...: every index lists just KEYS.
set_index() {
  local path
  for path in $(index_entries); do index_entry "$@" > "$path"; done
}
# drop_checkpoint THEOREM: the cache loses every entry of THEOREM's context.
drop_checkpoint() {
  local path
  for path in $(grep -l "^blob=[0-9a-f]* leaf .*/$1_context\.save$" "$tmpdir"/remote/ac/*); do rm "$path"; done
}
[[ -n "$(index_entries)" ]] || { echo "no shared checkpoint index was published" >&2; exit 1; }

# Without an index the late edit still resumes from the latest checkpoint,
# and its publish writes the index again.
rm $(index_entries)
write_t "T \\/ F" "REFL_TAC" "ACCEPT_TAC TRUTH"
export_t v3a
forget_local
worker v3a "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action v3a 0 "status=built"
resumed v3a "theorem-context checkpoint after t3" "theorem_context checkpoint"
require_grep "no shared checkpoint index: probing all" "$tmpdir/v3a.log"
[[ -n "$(index_entries)" ]] || { echo "v3a published no shared checkpoint index" >&2; exit 1; }

# A listed checkpoint whose entry is gone is passed over for the next one.
drop_checkpoint t4
write_t "T \\/ F" "REFL_TAC" "ACCEPT_TAC TRUTH" "ACCEPT_TAC TRUTH"
export_t v3b
forget_local
worker v3b "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action v3b 0 "status=built"
resumed v3b "theorem-context checkpoint after t3" "theorem_context checkpoint"

# A published checkpoint the index doesn't list isn't probed: the edit
# resumes from the heap, and its publish lists the checkpoints again.
set_index
write_t "T \\/ F" "REFL_TAC" "ACCEPT_TAC TRUTH" "REWRITE_TAC []"
export_t v3c
forget_local
worker v3c "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action v3c 0 "status=built"
resumed v3c "deps-loaded checkpoint" "deps-loaded heap"
require_grep "shared checkpoint index lists 0 of" "$tmpdir/v3c.log"
write_t "T \\/ F" "REFL_TAC" "ACCEPT_TAC TRUTH" "MATCH_ACCEPT_TAC TRUTH"
export_t v3d
forget_local
worker v3d "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action v3d 0 "status=built"
resumed v3d "theorem-context checkpoint after t4" "theorem_context checkpoint"

# A cache in front of the store may still serve an index from before the
# store's was replaced: the restore asks it to check its copy, and resumes
# from a checkpoint the store's index lists.  The publish asks again (the
# copy is stale again by then), so its index keeps the checkpoints the edit
# didn't use.
rm -f "$tmpdir/control/no-cache-gets"
for path in $(index_entries); do
  index_entry > "$tmpdir/control/ac-stale-${path##*/}"
  index_entry > "$tmpdir/control/ac-stale-next-${path##*/}"
  grep '^checkpoint=' "$path" > "$tmpdir/v3e-before-${path##*/}"
done
write_t "T \\/ F" "REFL_TAC" "ACCEPT_TAC TRUTH" "REWRITE_TAC [TRUTH]"
export_t v3e
forget_local
worker v3e "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action v3e 0 "status=built"
resumed v3e "theorem-context checkpoint after t4" "theorem_context checkpoint"
for path in $(index_entries); do
  [[ -s "$tmpdir/v3e-before-${path##*/}" ]] || { echo "v3d published an empty index" >&2; exit 1; }
  if grep -vxFf "$path" "$tmpdir/v3e-before-${path##*/}"; then
    echo "v3e's index dropped the checkpoints above" >&2; exit 1
  fi
  [[ "$(grep -cx "${path##*/}" "$tmpdir/control/no-cache-gets")" -ge 2 ]] || {
    echo "v3e's restore and publish didn't both ask the cache to check its copy of the index" >&2; exit 1; }
done

# Checkpoint entries the cache refuses aren't counted as published.
echo "holbuild-shared-checkpoint-v1" > "$tmpdir/control/ac-put-reject-text"
write_t "F \\/ T" "REFL_TAC"
export_t v3f
forget_local
worker v3f "$shared_url" "$shared" "$spec_t" --share-heaps
rm "$tmpdir/control/ac-put-reject-text"
expect_exec_action v3f 0 "status=built"
grep -qE '^holbuild shared-heap publish theory=share:[^ ]* heap=[0-9a-f]{64} result=[a-z-]+ checkpoints=0$' \
  "$tmpdir/v3f.log" || { echo "v3f counted refused checkpoint entries:" >&2; cat "$tmpdir/v3f.log" >&2; exit 1; }

# A failed proof shares its failed prefix, and the fixed proof resumes from it.
write_t "T \\/ F" "FAIL_TAC \"seeded failure\""
export_t v4
touch "$tmpdir/before-v4"
before_v4=$(wc -l < "$requests")
worker v4 "$shared_url" "$shared" "$spec_t" --share-heaps
after_v4=$(wc -l < "$requests")
expect_exec_action v4 1 "status=failed" "failure=proof"
require_grep "seeded failure" "$tmpdir/v4.log"
# A failed action shares its checkpoints before its result, which the next
# build may follow at once; a passing one after it.  The theory modules are
# written after the result either way.
grep -qE "^phase-ms=(.*,)?share:[0-9]+(,|\$)" "$tmpdir/v4.result" || {
  echo "v4 didn't share its checkpoints before its result:" >&2; cat "$tmpdir/v4.result" >&2; exit 1; }
if grep -qE "^phase-ms=(.*,)?share:" "$tmpdir/v3.result"; then
  echo "v3 shared its checkpoints before its result:" >&2; cat "$tmpdir/v3.result" >&2; exit 1
fi
# Its failed prefix and index entries reached the cache before the result
# was written.
shared_entries() {
  find "$tmpdir/remote/ac" -type f -newer "$1" -print0 |
    xargs -0r grep -lE "^(kind=failed_prefix|holbuild-shared-checkpoint-index-v1)\$" || true
}
failed_prefix_entry() {
  local path
  for path in "$tmpdir"/remote/ac/*; do
    if grep -qx "holbuild-shared-checkpoint-v1" "$path" &&
       grep -qx "kind=failed_prefix" "$path"; then
      printf '%s\n' "$path"
      return
    fi
  done
}
[[ -n "$(shared_entries "$tmpdir/before-v4")" ]] || {
  echo "v4 published no failed prefix" >&2; exit 1; }
[[ -z "$(shared_entries "$tmpdir/v4.result")" ]] || {
  echo "v4 published its failed prefix after its result:" >&2; shared_entries "$tmpdir/v4.result" >&2; exit 1; }
# Its record counts the checkpoint entries it published.
grep -qE "^phase-ms=(.*,)?pubckptn:[1-9][0-9]*(,|\$)" "$tmpdir/v4.result" || {
  echo "v4's record counts no published checkpoint:" >&2; cat "$tmpdir/v4.result" >&2; exit 1; }
require_grep "exec-action after the result (ms): .* modules_ms=" "$tmpdir/v4.log"
# Keep the old manifest in a simulated front cache while the worker advances
# the same failed-prefix key in the remote store.  The next stale copy keeps
# the setup active for the following restore as well.
failed_prefix=$(failed_prefix_entry)
[[ -n "$failed_prefix" ]] || { echo "v4 published no failed-prefix manifest" >&2; exit 1; }
failed_prefix_key=${failed_prefix##*/}
cp "$failed_prefix" "$tmpdir/control/ac-stale-$failed_prefix_key"
cp "$failed_prefix" "$tmpdir/control/ac-stale-next-$failed_prefix_key"
rm -f "$tmpdir/control/no-cache-gets"
# A resume that gets past the shared failed prefix and fails later shares
# the later prefix in its place, and the next resume starts from that.
restored_steps() {
  sed -n 's/.*restoring proof-ir prefix with \([0-9]*\) successful leaf steps.*/\1/p' "$tmpdir/$1.log" | tail -1
}
write_t "T \\/ F" "ALL_TAC >> FAIL_TAC \"later failure\""
export_t v4a
forget_local
before_v4a=$(wc -l < "$requests")
traced_worker v4a "$shared_url" "$shared" "$spec_t" --share-heaps
after_v4a=$(wc -l < "$requests")
expect_exec_action v4a 1 "status=failed" "failure=proof"
require_grep "later failure" "$tmpdir/v4a.log"
resumed v4a "failed-prefix checkpoint in t3" "failed_prefix checkpoint"
[[ "$(grep -cx "$failed_prefix_key" "$tmpdir/control/no-cache-gets")" -ge 1 ]] || {
  echo "v4a did not revalidate the failed-prefix manifest" >&2; exit 1; }
# A failed action's record still has the HOL child's phases and the resume,
# and the analyser's own time (analyserun): its scan ran alongside the cache
# lookups, and selected the checkpoint resumed above and the byte offset below.
for step in resfpn resstepn resboundary holload holsalvage holrewind holleaves holtactics holprint holsave resbyten \
            reset cap rstmodhash holplan holreplay holresume holgap holtail holexit holdriver analyse analyserun; do
  grep -qE "^phase-ms=(.*,)?$step:[0-9]+(,|\$)" "$tmpdir/v4a.result" || {
    echo "v4a's record lacks phase $step:" >&2; cat "$tmpdir/v4a.result" >&2; exit 1; }
done
# Its hol phase splits into the driver's time outside the child, the load,
# the runtime's parts and the gaps between them, the tail and the exit,
# up to each part's rounding to a millisecond.
# shared_reads NAME FROM TO: NAME's record counts the entries its restore
# (rstgetn) and its publish (pubgetn) read, each a GET of the cache's /ac/
# among request log lines FROM to TO: together at most all of those, and at
# least those of checkpoint and index entries, which only the restore and
# the publish read; the restore at least those before the first upload.
shared_reads() {
  local name=$1 rst pub counts all shared restored
  rst=$(exec_action_phase_ms "$name" rstgetn)
  pub=$(exec_action_phase_ms "$name" pubgetn)
  counts=$(sed -n "$(($2 + 1)),${3}p" "$requests" |
    while read -r method path _; do
      [[ $method == PUT ]] && echo put
      [[ $method == GET && $path == /ac/* ]] || continue
      if [[ -f "$tmpdir/remote$path" ]] &&
         grep -qxE 'holbuild-shared-checkpoint(-index)?-v1' "$tmpdir/remote$path"; then
        echo shared
      else
        echo other
      fi
    done | awk '$1 == "put" { put = 1 } $1 != "put" { all++ } $1 == "shared" { shared++; if (!put) restored++ }
                END { print all + 0, shared + 0, restored + 0 }')
  read -r all shared restored <<< "$counts"
  (( ${rst:-0} > 0 && ${pub:-0} > 0 && rst + pub <= all && rst + pub >= shared && rst >= restored )) || {
    echo "$name counted ${rst:-no} restore and ${pub:-no} publish reads, of $all /ac/ GETs," \
         "$shared of shared checkpoint entries, $restored before its first upload:" >&2
    cat "$tmpdir/$name.result" >&2; exit 1; }
}
shared_reads v4 "$before_v4" "$after_v4"
shared_reads v4a "$before_v4a" "$after_v4a"
hol_ms=$(exec_action_phase_ms v4a hol)
parts_ms=0
for step in holdriver holload holplan holreplay holresume holgap holsalvage holrewind holleaves holtactics holprint holsave \
            holtail holexit; do
  parts_ms=$((parts_ms + $(exec_action_phase_ms v4a "$step")))
done
(( hol_ms - parts_ms <= 20 && parts_ms - hol_ms <= 20 )) || {
  echo "v4a's hol phase took ${hol_ms} ms, its parts ${parts_ms} ms:" >&2; cat "$tmpdir/v4a.result" >&2; exit 1; }
# v4 ran "CONJ_TAC >- ACCEPT_TAC TRUTH" before failing, and v4a's tactic
# still starts with it: no byte before its end changed.
tactic=$(grep -bo 'CONJ_TAC >- ACCEPT_TAC TRUTH >> ALL_TAC' "$project/src/TScript.sml" | cut -d: -f1)
grep -qE "^phase-ms=(.*,)?resbyten:$((tactic + 28))(,|\$)" "$tmpdir/v4a.result" || {
  echo "v4a's resbyten is not $((tactic + 28)):" >&2; cat "$tmpdir/v4a.result" >&2; exit 1; }
# Its restored failed prefix was a link to the store, which the newer prefix
# it saved replaced without writing into it.
store_linked v4a t3
store_intact v4a
forget_local
before_v4b=$(wc -l < "$requests")
traced_worker v4b "$shared_url" "$shared" "$spec_t" --share-heaps
after_v4b=$(wc -l < "$requests")
expect_exec_action v4b 1 "status=failed" "failure=proof"
shared_reads v4b "$before_v4b" "$after_v4b"
resumed v4b "failed-prefix checkpoint in t3" "failed_prefix checkpoint"
v4a_steps=$(restored_steps v4a)
v4b_steps=$(restored_steps v4b)
[[ -n "$v4a_steps" && -n "$v4b_steps" && "$v4b_steps" -gt "$v4a_steps" ]] || {
  echo "the resume after a later failure restored $v4b_steps steps, the one before $v4a_steps" >&2
  cat "$tmpdir/v4b.log" >&2
  exit 1
}
[[ "$(grep -cx "$failed_prefix_key" "$tmpdir/control/no-cache-gets")" -ge 2 ]] || {
  echo "v4b did not revalidate the advanced failed-prefix manifest" >&2; exit 1; }
# Its restored failed prefix is the store's blob, linked rather than copied:
# only the sidecars were copied, fewer kilobytes than the state holds.
store_linked v4b t3
if [[ -n $trace_links ]]; then
  state=$(sed -n 's/^[0-9]* *[a-z]*(\(AT_FDCWD, \)\?"\([^"]*checkpoint-store\/[^"]*\)".*\/\.failed\/t3_failed_prefix\.save".* = 0$/\2/p' \
            "$tmpdir/v4b.links".* | head -1)
  state_kb=$(( $(stat -c %s "$state") / 1024 ))
  (( $(exec_action_phase_ms v4b rstcopykb) < state_kb )) || {
    echo "v4b copied $(exec_action_phase_ms v4b rstcopykb) KiB with a $state_kb KiB failed prefix:" >&2
    cat "$tmpdir/v4b.result" >&2; exit 1; }
fi
store_intact v4b
# Under machine memory admission a resumed check's record has the time its
# child took to be admitted, and holload starts once it was: here first with
# nothing else reserved, then behind a lease filling the budget for 5 s from
# when the worker starts waiting.
coop=$tmpdir/coop
mkdir -p "$coop"
admitted() {
  forget_local
  worker "$1" "$shared_url" "$shared" "$spec_t" --share-heaps \
    --cooperate-dir "$coop" --machine-max-mem 2048 --child-charge 2048
  expect_exec_action "$1" 1 "status=failed" "failure=proof"
  resumed "$1" "failed-prefix checkpoint in t3" "failed_prefix checkpoint"
}
held_admitted() {
  local name=$1 held_pid
  printf '%s\n' $((2048 * 1024 * 1024)) > "$coop/lease-held"
  rm -f "$tmpdir/lease-held"
  (flock 9; touch "$tmpdir/lease-held"
   for _ in $(seq 1 600); do
     grep -qs 'waiting for machine memory' "$tmpdir/$name.log" && break
     sleep 0.1
   done
   sleep 5) 9< "$coop/lease-held" &
  held_pid=$!
  for _ in $(seq 1 100); do [[ -e "$tmpdir/lease-held" ]] && break; sleep 0.1; done
  require_file "$tmpdir/lease-held"
  admitted "$name"
  wait "$held_pid"
  require_grep "waiting for machine memory" "$tmpdir/$name.log"
}
admitted admit-free
held_admitted admit-held
PYTHONPATH="$HOLBUILD_ROOT/remote-exec" python3 - "$tmpdir/admit-free.result" "$tmpdir/admit-held.result" <<'PY'
import pathlib,sys
from remote_exec.formats import parse_result
free,held=(parse_result(pathlib.Path(p).read_text()).timings for p in sys.argv[1:])
assert free['holadmit'] < 2000, free
assert held['holadmit'] >= 5000, held
assert held['holload'] < held['holadmit'], held
assert held['holload'] < free['holload'] + 2500, (free, held)
# The wait is a part of the hol phase, beside the ones v4a's add up to.
parts = ('holdriver holadmit holload holplan holreplay holresume holgap holsalvage holrewind holleaves '
         'holtactics holprint holsave holtail holexit').split()
assert abs(held['hol'] - sum(held.get(p, 0) for p in parts)) <= 20, held
PY

# A spec of build --no-checkpoint-saves: the worker resumes from the shared
# failed prefix, and shares nothing, neither the later prefix a failure past
# it would nor the contexts after it of a pass, nor, on a miss, the failed
# prefix and contexts of a run from the deps heap.
shared_state() { grep -lE '^holbuild-shared-' "$tmpdir"/remote/ac/* | sort | xargs sha256sum; }
for version in v4c v4d v4e; do
  case "$version" in
    v4c) write_t "T \\/ F" "ALL_TAC >> ALL_TAC >> FAIL_TAC \"unshared failure\"" ;;
    v4d) write_t "T \\/ F" "ALL_TAC >> rw[]" ;;
    v4e) write_t "F \\/ T" "FAIL_TAC \"missed failure\"" ;;
  esac
  export_t "$version" --no-checkpoint-saves
  grep -qx "option no-checkpoint-saves=true" "$project/.holbuild/action-specs/$spec_t" || {
    echo "$version: the spec doesn't carry --no-checkpoint-saves" >&2; exit 1; }
  before=$(shared_state)
  forget_local
  worker "$version" "$shared_url" "$shared" "$spec_t" --share-heaps
  case "$version" in
    v4c)
      expect_exec_action v4c 1 "status=failed" "failure=proof"
      require_grep "unshared failure" "$tmpdir/v4c.log"
      resumed v4c "failed-prefix checkpoint in t3" "failed_prefix checkpoint" ;;
    v4d)
      expect_exec_action v4d 0 "status=built"
      resumed v4d "failed-prefix checkpoint in t3" "failed_prefix checkpoint" ;;
    v4e)
      expect_exec_action v4e 1 "status=failed" "failure=proof"
      require_grep "missed failure" "$tmpdir/v4e.log"
      resumed v4e "deps-loaded checkpoint" "deps-loaded heap" ;;
  esac
  # The worker's checkpoint tree is private to the action.
  [[ ! -e "$shared/checkpoints" ]] || { echo "$version: the private checkpoint tree outlived the action" >&2; exit 1; }
  [[ "$(shared_state)" = "$before" ]] || {
    echo "$version: a worker under --no-checkpoint-saves shared checkpoints:" >&2
    diff <(printf '%s\n' "$before") <(shared_state) >&2 || true
    exit 1
  }
done

# With no shared heap to restore (the cold remote has none), a sharing worker
# under the flag runs from a fresh preload and still shares nothing, where it
# would share its deps heap, contexts and failed prefix.
rm -rf "$cold/checkpoints"
worker v4f "$cold_url" "$cold" "$spec_t" --share-heaps
expect_exec_action v4f 1 "status=failed" "failure=proof"
require_grep "missed failure" "$tmpdir/v4f.log"
! grep -q "restored shared" "$tmpdir/v4f.log" || { cat "$tmpdir/v4f.log" >&2; echo "v4f restored shared state" >&2; exit 1; }
if grep -qlE '^holbuild-shared-' "$tmpdir"/remote-cold/ac/*; then
  echo "v4f: a worker under --no-checkpoint-saves shared checkpoints with no shared heap to restore" >&2
  exit 1
fi

# An edit after the stale-manifest advance still rewinds to the divergence
# point represented by the shared failed prefix.
write_t "T \\/ F" "rw[]"
export_t v5
cold v5 0
forget_local
worker v5 "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action v5 0 "status=built"
resumed v5 "failed-prefix checkpoint in t3" "failed_prefix checkpoint"
same_outputs v5

# A resume from a failed prefix saves no context for its theorem, so an
# edit of the next theorem resumes from the failed prefix again, though the
# proof it records no longer fails.
write_t "T \\/ F" "rw[]" "ACCEPT_TAC TRUTH"
export_t v6
cold v6 0
forget_local
worker v6 "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action v6 0 "status=built"
resumed v6 "failed-prefix checkpoint in t3" "failed_prefix checkpoint"
same_outputs v6

# The contexts saved after that resume, children of the failed prefix, were
# shared too.
write_t "T \\/ F" "rw[]" "ACCEPT_TAC TRUTH" "ACCEPT_TAC TRUTH"
export_t v7
cold v7 0
forget_local
worker v7 "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action v7 0 "status=built"
resumed v7 "theorem-context checkpoint after t4" "theorem_context checkpoint"
same_outputs v7

# That context's restored spine holds t3's failed prefix, yet a later
# theorem that fails still saves its own failed prefix beside it.
write_t "T \\/ F" "rw[]" "ACCEPT_TAC TRUTH" "FAIL_TAC \"after the context\""
export_t v7f
forget_local
traced_worker v7f "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action v7f 1 "status=failed" "failure=proof"
require_grep "after the context" "$tmpdir/v7f.log"
resumed v7f "theorem-context checkpoint after t4" "theorem_context checkpoint"
if grep -q "Permission denied" "$tmpdir/v7f.log"; then
  echo "v7f could not save its failed prefix" >&2
  cat "$tmpdir/v7f.log" >&2
  exit 1
fi
store_linked v7f t3
store_intact v7f
# and shares it, the first failed prefix of t5 any version saved.
grep -qs "t5_failed_prefix\.save" "$tmpdir"/remote/ac/* || {
  echo "v7f shared no failed prefix of t5" >&2; exit 1; }

# The cache loses the heap's blob but keeps the entries naming it: the
# worker loads cold, replaces the entries, and the next edit resumes again.
heap_blob=$(find "$shared/checkpoint-store" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' |
  grep -Ex '[0-9a-f]{64}')
[[ -f "$tmpdir/remote/cas/$heap_blob" ]] || { echo "no heap blob $heap_blob in the cache" >&2; exit 1; }
rm "$tmpdir/remote/cas/$heap_blob"
write_t "T \\/ F" "rw[]" "ACCEPT_TAC TRUTH" "rw[]"
export_t v8
cold v8 0
forget_local
worker v8 "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action v8 0 "status=built"
require_grep "the cache lost blob $heap_blob" "$tmpdir/v8.log"
same_outputs v8
write_t "T \\/ F" "rw[]" "ACCEPT_TAC TRUTH" "REWRITE_TAC []"
export_t v9
cold v9 0
forget_local
before_v9=$(wc -l < "$requests")
worker v9 "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action v9 0 "status=built"
resumed v9 "theorem-context checkpoint after t4" "theorem_context checkpoint"
same_outputs v9

# The worker keeps the sources it fetched: running the spec again fetches
# none of them.
source_get="GET /cas/$(sha256sum "$project/src/TScript.sml" | cut -d' ' -f1)"
before_again=$(wc -l < "$requests")
worker v9-again "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action v9-again 0 "status=cached"
tail -n +"$((before_v9 + 1))" "$requests" | head -n "$((before_again - before_v9))" | grep -qxF "$source_get" \
  || { echo "v9 fetched no source" >&2; exit 1; }
if tail -n +"$((before_again + 1))" "$requests" | grep -qxF "$source_get"; then
  echo "running the spec again fetched its source again" >&2
  exit 1
fi

# A store on another file system than the action's checkpoints, as a store
# on its own mount is: states are linked symbolically, and the worker still
# resumes from them.
if [[ -d /dev/shm && -w /dev/shm && $(stat -c %d /dev/shm) != $(stat -c %d "$tmpdir") ]]; then
  other_fs=$(mktemp -d /dev/shm/holbuild-share-heaps.XXXXXX)
  write_t "T \\/ F" "rw[]" "ACCEPT_TAC TRUTH" "(MATCH_ACCEPT_TAC TRUTH)"
  export_t v10
  cold v10 0
  forget_local
  mkdir -p "$shared"
  ln -s "$other_fs" "$shared/checkpoint-store"
  worker v10 "$shared_url" "$shared" "$spec_t" --share-heaps
  expect_exec_action v10 0 "status=built"
  require_grep 'linking its states symbolically' "$tmpdir/v10.log"
  resumed v10 "theorem-context checkpoint after t4" "theorem_context checkpoint"
  for state in "$other_fs"/*/*; do
    [[ -f $state ]] || continue  # a family's records/ and record-locks/ directories
    [[ $(sha256sum "$state" | cut -d' ' -f1) == "$(basename "$state")" ]] || { echo "store state changed: $state" >&2; exit 1; }
  done
  same_outputs v10
else
  echo "skipping the cross-file-system store: no /dev/shm on another file system"
fi


# Older clients can explicitly disable theorem saves. Their dependency heap
# must still be shared and reusable after a proof edit.
cat > "$project/src/LegacyScript.sml" <<'SML'
Theory Legacy
Ancestors A
Theorem legacy_thm:
  T
Proof
  ACCEPT_TAC a_thm
QED
SML
export_legacy() {
  (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$shared_url" action-spec --upload LegacyTheory) > "$tmpdir/legacy.batch"
  spec_legacy=$(action_field "$tmpdir/legacy.batch" share:LegacyTheory 4)
  sed '/^action-text$/i option theorem-checkpoints=false' "$project/.holbuild/action-specs/$spec_legacy" > "$tmpdir/legacy.spec"
  spec_legacy=$(sha256sum "$tmpdir/legacy.spec" | cut -d' ' -f1)
  curl -fsS -X PUT --data-binary "@$tmpdir/legacy.spec" "$shared_url/cas/$spec_legacy"
}
legacy=$tmpdir/worker-legacy
export_legacy
worker legacy1 "$shared_url" "$legacy" "$spec_legacy" --share-heaps
expect_exec_action legacy1 0 "status=built"
[[ -d "$legacy/checkpoint-store" ]] || { echo "old spec shared no dependency heap" >&2; exit 1; }
sed -i 's/ACCEPT_TAC a_thm/MATCH_ACCEPT_TAC a_thm/' "$project/src/LegacyScript.sml"
export_legacy
rm -rf "$legacy/checkpoint-store"
worker legacy2 "$shared_url" "$legacy" "$spec_legacy" --share-heaps
expect_exec_action legacy2 0 "status=built"
resumed legacy2 "deps-loaded checkpoint" "deps-loaded heap"

# Interrupt a target after completed saves (a dependency saves none while its
# proofs pass).  A fresh worker must resume those saves without ever caching a
# built result for the interrupted action.
cat > "$project/src/InterruptedScript.sml" <<'SML'
Theory Interrupted
Ancestors A
Theorem completed:
  T
Proof
  ACCEPT_TAC a_thm
QED
Definition completed_def:
  completed_value = T
End
Theorem uncommitted:
  T
Proof
  simp[]
QED
val _ = (print "checkpoint-cancel-ready\n"; TextIO.flushOut TextIO.stdOut;
         OS.Process.sleep (Time.fromSeconds 120))
Theorem unfinished:
  completed_value
Proof
  simp[completed_def]
QED
SML
export_interrupted() {
  (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$1" action-spec --upload InterruptedTheory) > "$tmpdir/interrupt.batch"
  spec_interrupt=$(action_field "$tmpdir/interrupt.batch" share:InterruptedTheory 4)
  key_interrupt=$(action_field "$tmpdir/interrupt.batch" share:InterruptedTheory 3)
}
interrupt_worker() {
  local name=$1 url=$2 cache=$3
  link_hol_toolchain_cache "$cache"
  python3 - "$HOLBUILD_BIN" "$url" "$spec_interrupt" "$cache" "$tmpdir" "$name" <<'PYTEST'
import hashlib
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

binary, url, spec, cache, temp, name = sys.argv[1:]
# The suite timing wrapper is a shell; signal the driver itself.
binary = os.environ.get("REAL_HOLBUILD_BIN", binary)
root = Path(cache)
with open(f"{temp}/{name}.log", "w") as log:
    process = subprocess.Popen(
        [binary, "--remote-cache", url, "exec-action", spec, "--share-heaps",
         "--cache-limit-gb", "1000", "--result", f"{temp}/{name}.result"],
        env={**os.environ, "HOLBUILD_CACHE": cache}, stdout=log, stderr=log,
    )
    try:
        deadline = time.monotonic() + 90
        while not any("checkpoint-cancel-ready" in p.read_text(errors="replace")
                      for p in root.glob("action/.holbuild/stage/**/holbuild-build.log")):
            if process.poll() is not None or time.monotonic() >= deadline:
                raise AssertionError("HOL never reached the interruption point")
            time.sleep(0.05)
        assert list(root.glob("checkpoints/**/*_context.save.ok")), "no completed theorem save"
        partial = None
        if name == "interrupted":
            # Neither an uncommitted save's partial bytes nor .ok.tmp may publish.
            incomplete = next(root.glob("checkpoints/**/uncommitted_context.save"))
            ok = Path(str(incomplete) + ".ok")
            ok.rename(str(ok) + ".tmp")
            partial = b"interrupted-checkpoint-save"
            incomplete.write_bytes(partial)
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=15) != 0, "interrupted action succeeded"
        if partial is not None:
            assert not (Path(temp) / "remote/cas" / hashlib.sha256(partial).hexdigest()).exists()
    finally:
        if process.poll() is None:
            process.kill()
        process.wait()
PYTEST
}
export_interrupted "$shared_url"
# Legacy published the heap for this preload at the same action root.
interrupted=$legacy
interrupt_worker interrupted "$shared_url" "$interrupted"
require_grep '^status=failed$' "$tmpdir/interrupted.result"
require_grep '^failure=unavailable$' "$tmpdir/interrupted.result"
require_grep 'shared-heap publish .* result=restored checkpoints=[1-9]' "$tmpdir/interrupted.log"
# The log so far is uploaded, for the client to see how far the action got.
interrupted_log=$(result_log_hash "$tmpdir/interrupted.result")
[[ -n "$interrupted_log" ]] || { echo "interrupted action uploaded no log" >&2; cat "$tmpdir/interrupted.result" >&2; exit 1; }
require_grep 'checkpoint-cancel-ready' "$tmpdir/remote/cas/$interrupted_log"
require_grep 'exec-action failed: interrupted' "$tmpdir/remote/cas/$interrupted_log"
[[ ! -e "$tmpdir/remote/ac/$key_interrupt" ]] || { echo "interrupted action published a built result" >&2; exit 1; }
[[ ! -e "$interrupted/checkpoints" ]] || { echo "interrupted action kept private checkpoints" >&2; exit 1; }

export_interrupted "$cold_url"
interrupted_cold=$tmpdir/worker-interrupted-cold
interrupt_worker interrupted-cold "$cold_url" "$interrupted_cold"
require_grep '^failure=unavailable$' "$tmpdir/interrupted-cold.result"
cold_heap=$(sed -n 's/.*shared-heap lookup .* heap=\([[:xdigit:]]*\) result=miss$/\1/p' "$tmpdir/interrupted-cold.log")
[[ -n "$cold_heap" ]] || { echo "interrupted worker did not miss the shared heap" >&2; exit 1; }
if grep -l '^holbuild-shared-heap-claim-v1$' "$tmpdir"/remote-cold/ac/*; then
  echo "interrupted cold worker wrote a heap upload claim" >&2
  exit 1
fi
sed -i 's/OS.Process.sleep (Time.fromSeconds 120)/()/' "$project/src/InterruptedScript.sml"
export_interrupted "$cold_url"
# Keep the action root in the heap key while replacing the worker's state.
cleanup_temp_dir "$interrupted_cold" 0
worker interrupted-cold-retry "$cold_url" "$interrupted_cold" "$spec_interrupt" --share-heaps
expect_exec_action interrupted-cold-retry 0 "status=built"
require_grep "shared-heap publish .* heap=$cold_heap result=published" "$tmpdir/interrupted-cold-retry.log"

export_interrupted "$shared_url"
# A replacement worker uses the same canonical paths but has no local store.
rm -rf "$interrupted/checkpoint-store"
worker interrupted-resume "$shared_url" "$interrupted" "$spec_interrupt" --share-heaps
expect_exec_action interrupted-resume 0 "status=built"
require_grep 'restored shared .* checkpoint' "$tmpdir/interrupted-resume.log"
require_grep 'checkpoint after completed' "$tmpdir/interrupted-resume.log"

# A theory with declared outputs replays its whole script, so it saves every
# theorem context again: the worker restores only the dependency heap, never a
# context it would save over.
write_x() {
  cat > "$project/src/XScript.sml" <<SML
fun holbuild_extra_outputs (_ : string list) = ()
val _ = holbuild_extra_outputs ["results/X.out"]
val _ = let val out = TextIO.openOut "results/X.out" in TextIO.output (out, "x\\n"); TextIO.closeOut out end
Theory X
Ancestors A
Theorem x1:
  T
Proof
  ACCEPT_TAC a_thm
QED
Theorem x2:
  T
Proof
  $1
QED
SML
}
export_x() {
  (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$shared_url" action-spec --upload XTheory) > "$tmpdir/x-$1.batch"
  spec_x=$(action_field "$tmpdir/x-$1.batch" share:XTheory 4)
}
write_x "simp[]"
export_x 1
worker x1 "$shared_url" "$shared" "$spec_x" --share-heaps
expect_exec_action x1 0 "status=built"
write_x "ACCEPT_TAC TRUTH"
export_x 2
forget_local
worker x2 "$shared_url" "$shared" "$spec_x" --share-heaps
expect_exec_action x2 0 "status=built"
require_grep "restored shared deps-loaded heap" "$tmpdir/x2.log"
x2_log=$(result_log_hash "$tmpdir/x2.result")
require_file "$tmpdir/remote/cas/$x2_log"
if grep -q "dropping checkpoint\|restored shared theorem_context" "$tmpdir/x2.log" "$tmpdir/remote/cas/$x2_log"; then
  echo "the extra-output theory resumed into restored contexts" >&2
  cat "$tmpdir/x2.log" "$tmpdir/remote/cas/$x2_log" >&2
  exit 1
fi

# A holbuild whose runtime changed only in what a theory loads after its
# dependency heap still restores the heap an earlier release shared; a change
# to what is compiled into the heap misses it.  Spec and worker both come from
# a copy of the binary with its own runtime tree.
patched=$tmpdir/patched-runtime
mkdir -p "$patched/bin" "$patched/share/holbuild"
cp "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" "$patched/bin/holbuild"
cp -R "$SCRIPT_DIR/../../../sml" "$patched/share/holbuild/"
# Checkpoints above the heap hold the runtime, so a change to it misses
# them.  A fresh theory P, whose only failed prefix is the one seeded here
# under the old runtime, shows it for failed prefixes; T's edit of t5, which
# resumed after t4 under the old runtime (v9), for theorem contexts.
write_p() {
  cat > "$project/src/PScript.sml" <<SML
Theory P
Ancestors A
Theorem p1:
  T
Proof
  simp[]
QED
Theorem p2:
  T /\\ (1 = 1)
Proof
  CONJ_TAC >- ACCEPT_TAC TRUTH >> $1
QED
SML
}
# run_p BIN NAME TACTIC: export P's spec with BIN and run it, after
# forgetting the local checkpoints.
run_p() {
  local bin=$1 name=$2
  write_p "$3"
  (cd "$project" && "$bin" --remote-cache "$shared_url" action-spec --upload PTheory) > "$tmpdir/$name.batch"
  spec_p=$(action_field "$tmpdir/$name.batch" share:PTheory 4)
  forget_local
  HOLBUILD_BIN=$bin worker "$name" "$shared_url" "$shared" "$spec_p" --share-heaps
}
run_p "$HOLBUILD_BIN" p-seed "FAIL_TAC \"before the runtime change\""
expect_exec_action p-seed 1 "status=failed" "failure=proof"
run_p "$HOLBUILD_BIN" p-seed2 "ALL_TAC >> FAIL_TAC \"still before the runtime change\""
expect_exec_action p-seed2 1 "status=failed" "failure=proof"
resumed p-seed2 "failed-prefix checkpoint in p2" "failed_prefix checkpoint"
printf '\n(* changed after the heap *)\n' >> "$patched/share/holbuild/sml/proof_runtime.sml"
run_p "$patched/bin/holbuild" p-runtime "ALL_TAC >> rw[]"
expect_exec_action p-runtime 0 "status=built"
resumed p-runtime "deps-loaded checkpoint" "deps-loaded heap"
write_t "T \\/ F" "rw[]" "ACCEPT_TAC TRUTH" "ASM_REWRITE_TAC []"
HOLBUILD_BIN=$patched/bin/holbuild export_t t-runtime
forget_local
HOLBUILD_BIN=$patched/bin/holbuild worker t-runtime "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action t-runtime 0 "status=built"
resumed t-runtime "deps-loaded checkpoint" "deps-loaded heap"
write_x "REWRITE_TAC []"
HOLBUILD_BIN=$patched/bin/holbuild export_x 3
forget_local
HOLBUILD_BIN=$patched/bin/holbuild worker x3 "$shared_url" "$shared" "$spec_x" --share-heaps
expect_exec_action x3 0 "status=built"
require_grep "restored shared deps-loaded heap" "$tmpdir/x3.log"
require_grep "from: deps-loaded checkpoint" "$tmpdir/x3.log"
printf '\n(* changed in the heap *)\n' >> "$patched/share/holbuild/sml/checkpoint_save_runtime.sml"
write_x "MATCH_ACCEPT_TAC TRUTH"
HOLBUILD_BIN=$patched/bin/holbuild export_x 4
forget_local
HOLBUILD_BIN=$patched/bin/holbuild worker x4 "$shared_url" "$shared" "$spec_x" --share-heaps
expect_exec_action x4 0 "status=built"
if grep -q "restored shared deps-loaded heap" "$tmpdir/x4.log"; then
  echo "a changed heap runtime restored the old shared deps heap" >&2
  cat "$tmpdir/x4.log" >&2
  exit 1
fi

# A non-target theory has no dependency heap, so its failed prefix uses the
# standalone key.  Exercise the same stale-manifest race on that path.
write_u() {
  cat > "$project/src/UScript.sml" <<SML
Theory U
Ancestors bool

Theorem u1:
  T
Proof
  ${2:-simp[]}
QED

Theorem u2:
  T /\\ T
Proof
  CONJ_TAC >- ACCEPT_TAC TRUTH >> $1
QED
SML
}
write_action_theorem "$project" V U v 'ACCEPT_TAC TRUTH'
export_u() {
  local name=$1
  shift
  (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$shared_url" action-spec --upload "$@") \
    > "$tmpdir/u-$name.batch"
  spec_u=$(action_field "$tmpdir/u-$name.batch" share:UTheory 4)
  [[ -n "$spec_u" ]] || { cat "$tmpdir/u-$name.batch" >&2; exit 1; }
}
standalone_entry() {
  local path
  for path in "$tmpdir"/remote/ac/*; do
    if grep -qx "holbuild-shared-failed-prefix-v1" "$path" &&
       grep -qx "kind=failed_prefix" "$path"; then
      printf '%s\n' "$path"
      return
    fi
  done
}
write_u 'FAIL_TAC "standalone seeded failure"'
export_u seed VTheory
forget_local
worker u-seed "$shared_url" "$shared" "$spec_u" --share-heaps
expect_exec_action u-seed 1 "status=failed" "failure=proof"
standalone=$(standalone_entry)
[[ -n "$standalone" ]] || { echo "u-seed published no standalone failed prefix" >&2; exit 1; }
standalone_key=${standalone##*/}
standalone_seed=$(awk '$2 == "leaf" { print $1 }' "$standalone")
cp "$standalone" "$tmpdir/control/ac-stale-$standalone_key"
cp "$standalone" "$tmpdir/control/ac-stale-next-$standalone_key"
rm -f "$tmpdir/control/no-cache-gets"

write_u 'ALL_TAC >> FAIL_TAC "standalone later failure"'
export_u advance VTheory
forget_local
worker u-advance "$shared_url" "$shared" "$spec_u" --share-heaps
expect_exec_action u-advance 1 "status=failed" "failure=proof"
resumed u-advance "failed-prefix checkpoint in u2" "standalone failed_prefix checkpoint"
require_grep '^deps-heap=remote$' "$tmpdir/u-advance.result"
standalone_spine=$(awk '$2 == "spine" { print }' "$standalone")
standalone_first_leaf=$(awk '$2 == "leaf" { print $1 }' "$standalone")
[[ "$standalone_spine" == "$standalone_seed spine "* ]] || {
  echo "u-advance did not share the original standalone heap as its only spine" >&2; exit 1; }
[[ "$(grep -cx "$standalone_key" "$tmpdir/control/no-cache-gets")" -ge 1 ]] || {
  echo "u-advance did not revalidate the standalone failed-prefix manifest" >&2; exit 1; }

forget_local
worker u-repeat "$shared_url" "$shared" "$spec_u" --share-heaps
expect_exec_action u-repeat 1 "status=failed" "failure=proof"
resumed u-repeat "failed-prefix checkpoint in u2" "standalone failed_prefix checkpoint"
u_advance_steps=$(restored_steps u-advance)
u_repeat_steps=$(restored_steps u-repeat)
[[ -n "$u_advance_steps" && -n "$u_repeat_steps" && "$u_repeat_steps" -gt "$u_advance_steps" ]] || {
  echo "u-repeat restored $u_repeat_steps steps, the stale u-advance prefix had $u_advance_steps" >&2
  cat "$tmpdir/u-repeat.log" >&2
  exit 1
}
[[ "$(grep -cx "$standalone_key" "$tmpdir/control/no-cache-gets")" -ge 2 ]] || {
  echo "u-repeat did not revalidate the advanced standalone failed-prefix manifest" >&2; exit 1; }

write_u 'ALL_TAC >> ALL_TAC >> FAIL_TAC "standalone second advance"'
export_u second VTheory
forget_local
worker u-second "$shared_url" "$shared" "$spec_u" --share-heaps
expect_exec_action u-second 1 "status=failed" "failure=proof"
resumed u-second "failed-prefix checkpoint in u2" "standalone failed_prefix checkpoint"
[[ "$(restored_steps u-second)" == "$u_repeat_steps" ]]
[[ "$(awk '$2 == "spine" { print }' "$standalone")" == "$standalone_spine" ]]
standalone_second_leaf=$(awk '$2 == "leaf" { print $1 }' "$standalone")
[[ -n "$standalone_second_leaf" && "$standalone_second_leaf" != "$standalone_first_leaf" ]]

# A proof that timed out from a shared failed prefix is not resumed from it
# again with the same inputs, on any worker; an edited proof still is.
# Like U, W has no shared heap yet, so this is the standalone key.
write_w() {
  cat > "$project/src/WScript.sml" <<SML
Theory W
Ancestors bool

fun sleep_tac g = (OS.Process.sleep (Time.fromReal 0.4); ALL_TAC g);

Theorem w1:
  T /\\ T
Proof
  CONJ_TAC >- ACCEPT_TAC TRUTH >> $1
QED
SML
}
write_action_theorem "$project" Y W y 'ACCEPT_TAC TRUTH'
# timed_out NAME: the worker ran W, which timed out.
timed_out() {
  forget_local
  worker "$1" "$shared_url" "$shared" "$spec_w" --share-heaps
  expect_exec_action "$1" 1 "status=failed" "failure=tactic-timeout"
}
export_w() {
  (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$shared_url" action-spec --upload --tactic-timeout 0.1 YTheory) \
    > "$tmpdir/w-$1.batch"
  spec_w=$(action_field "$tmpdir/w-$1.batch" share:WTheory 4)
  [[ -n "$spec_w" ]] || { cat "$tmpdir/w-$1.batch" >&2; exit 1; }
}
write_w 'sleep_tac >> ACCEPT_TAC TRUTH'
export_w seed
timed_out w-seed
timed_out w-same
require_grep "not resuming shared failed_prefix checkpoint .*: this proof already timed out from it" "$tmpdir/w-same.log"
require_no_grep "from: failed-prefix checkpoint" "$tmpdir/w-same.log"

write_w 'sleep_tac >> ALL_TAC >> ACCEPT_TAC TRUTH'
export_w edited
timed_out w-edited
resumed w-edited "failed-prefix checkpoint in w1" "standalone failed_prefix checkpoint"
require_grep "this proof timed out again from its failed-prefix checkpoint" "$tmpdir/w-edited.log"
timed_out w-edited-again
require_grep "not resuming shared failed_prefix checkpoint .*: this proof already timed out from it" "$tmpdir/w-edited-again.log"

# The shared heap wins when none of its checkpoints match and a standalone
# prefix would match. Change u1's proof only while publishing the heap.
write_u 'ACCEPT_TAC TRUTH' 'ACCEPT_TAC TRUTH'
export_u heap --checkpoint-seconds 0 UTheory
forget_local
worker u-heap "$shared_url" "$shared" "$spec_u" --share-heaps
expect_exec_action u-heap 0 "status=built"
read -r u_heap u_publish < <(heap_line u-heap publish)
[[ "$u_publish" == published ]]
require_file "$standalone"
require_grep '^holbuild-shared-heap-v1$' "$tmpdir/remote/ac/$(exec_action_cache_key "$u_heap")"

write_u 'ALL_TAC >> ACCEPT_TAC TRUTH'
export_u with-heap --checkpoint-seconds 0 UTheory
forget_local
HOLBUILD_CHECKPOINT_TIMING=1 worker u-with-heap "$shared_url" "$shared" "$spec_u" --share-heaps
expect_exec_action u-with-heap 0 "status=built"
resumed u-with-heap "deps-loaded checkpoint" "deps-loaded heap"
[[ "$(heap_line u-with-heap lookup)" == "$u_heap hit" ]]
require_no_grep 'restored shared standalone failed_prefix checkpoint' "$tmpdir/u-with-heap.log"
u_log="$tmpdir/remote/cas/$(result_log_hash "$tmpdir/u-with-heap.result")"
require_grep '^holbuild checkpoint kind=theorem_context ' "$u_log"

# A diagnostic continuation cannot replace the ordinary failed prefix.
# A worker with no local states resumes the first proof after a scanning
# action has reported a second failure.
write_t 'T /\ (2 = 2)' 'FAIL_TAC "scan first failure"' 'FAIL_TAC "scan second failure"'
export_t scan --scan-failures 10
forget_local
worker scan "$shared_url" "$shared" "$spec_t" --share-heaps --scan-frames
expect_exec_action scan 1 "status=failed" "failure=proof"
require_grep "scan first failure" "$tmpdir/scan.log"
require_grep "scan second failure" "$tmpdir/remote/cas/$(result_log_hash "$tmpdir/scan.result")"
write_t 'T /\ (2 = 2)' 'REFL_TAC' 'FAIL_TAC "scan second failure"'
export_t scan-resume
forget_local
worker scan-resume "$shared_url" "$shared" "$spec_t" --share-heaps
expect_exec_action scan-resume 1 "status=failed" "failure=proof"
resumed scan-resume "failed-prefix checkpoint in t3" "failed_prefix checkpoint"
require_grep "scan second failure" "$tmpdir/scan-resume.log"
