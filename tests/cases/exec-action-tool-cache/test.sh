#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# build --tool-cache NAME: what a theory child leaves in HOLBUILD_TOOL_CACHE_DIR
# on one worker, failed builds included, reaches the next action with the same
# dependencies on another worker, through the remote cache alone.

tmpdir=$(make_temp_dir)
server_pid=""
ahead_pid=""
cleanup() {
  if [[ -n "$ahead_pid" ]]; then wait "$ahead_pid" 2>/dev/null || true; fi
  if [[ -n "$server_pid" ]]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  cleanup_temp_dir "$tmpdir"
}
trap cleanup EXIT

control=$tmpdir/control
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server" "$control"
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
mkdir -p "$project/src"
cat > "$project/holproject.toml" <<TOML
$(write_schema2_prelude)
[project]
name = "tools"

[build]
members = ["src"]
TOML
cat > "$project/src/AScript.sml" <<'SML'
Theory A
Ancestors bool

Theorem a_thm:
  T
Proof
  simp[]
QED
SML

# write_t VERSION WRITES [PROOF [ANCESTOR [LIBRARY]]]: T prints what its
# tool cache's file `seen` held, runs WRITES, and tries its proof.
write_t() {
  cat > "$project/src/TScript.sml" <<SML
Theory T
Ancestors ${4:-A}
${5:+Libs $5}

val tool_dir = valOf (OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR");
fun tool_put name text =
  let
    val tmp = OS.Path.concat (tool_dir, name ^ ".tmp")
    val out = TextIO.openOut tmp
  in
    TextIO.output (out, text); TextIO.closeOut out;
    OS.FileSys.rename {old = tmp, new = OS.Path.concat (tool_dir, name)}
  end;
val _ =
  print ("tool cache held: " ^
         (let val input = TextIO.openIn (OS.Path.concat (tool_dir, "seen"))
          in TextIO.inputAll input before TextIO.closeIn input end
          handle IO.Io _ => "nothing") ^ "\n");
$2

Theorem t_$1:
  T
Proof
  ${3:-simp[]}
QED
SML
}

field() { awk -v want="$2" -v col="$3" '$1 == "action" && $5 == want { print $col }' "$1"; }

# worker NAME SPEC [HOST [OPTION...]]: mount a fresh worker cache, or the cache saved
# for HOST, at the same path. Fleet workers have separate stores and the
# same action-root path. Save the result and HOL log under NAME.
worker() {
  local name=$1 spec=$2 cache=$tmpdir/action-worker saved=$tmpdir/worker-${3:-$1}
  if [[ -d "$saved" ]]; then mv "$saved" "$cache"; fi
  link_hol_toolchain_cache "$cache"
  set +e
  HOLBUILD_CACHE=$cache "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$spec" \
    --cache-limit-gb 1000 --result "$tmpdir/$name.result" "${@:4}" > "$tmpdir/$name.log" 2>&1
  worker_status=$?
  set -e
  mv "$cache" "$saved"
  local log_sha
  log_sha=$(sed -n 's/^log=\([0-9a-f]*\) .*/\1/p' "$tmpdir/$name.result")
  [[ -n "$log_sha" ]] || { echo "worker $name uploaded no log" >&2; cat "$tmpdir/$name.log" >&2; exit 1; }
  curl -fsS "$remote_url/cas/$log_sha" > "$tmpdir/$name.hol"
}

# expect NAME STATUS HELD: the worker exited STATUS and T saw HELD.
expect() {
  if [[ "$worker_status" != "$2" ]]; then
    echo "worker $1 exited $worker_status, wanted $2" >&2
    cat "$tmpdir/$1.log" "$tmpdir/$1.result" "$tmpdir/$1.hol" >&2 || true
    exit 1
  fi
  grep -qxF "tool cache held: $3" "$tmpdir/$1.hol" || {
    echo "worker $1: T did not see '$3' in its tool cache" >&2
    cat "$tmpdir/$1.hol" "$tmpdir/$1.log" >&2
    exit 1
  }
}

# export_t VERSION [OPTION...]: T's spec, with any missing dependencies built first.
export_t() {
  local version=$1
  shift
  (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" action-spec --upload "$@" TTheory) \
    > "$tmpdir/batch-$version.txt"
  spec_t=$(field "$tmpdir/batch-$version.txt" tools:TTheory 4)
  local dep_spec target name
  while read -r dep_spec target; do
    name=${target#*:}
    name=${name%Theory}
    name=${name,,}-$version
    worker "$name" "$dep_spec"
    [[ "$worker_status" == 0 ]] || { cat "$tmpdir/$name.log" >&2; exit 1; }
  done < <(awk '$1 == "action" && $5 != "tools:TTheory" {print $4, $5}' "$tmpdir/batch-$version.txt")
  [[ -n "$spec_t" ]] || { cat "$tmpdir/batch-$version.txt" >&2; exit 1; }
}

write_t v1 'val _ = tool_put "seen" "v1";'

# The option names the tool cache in the spec and changes nothing else.
export_t plain
export_t v1 --tool-cache probe
specs=$project/.holbuild/action-specs
diff "$specs/$(field "$tmpdir/batch-plain.txt" tools:TTheory 4)" "$specs/$spec_t" > "$tmpdir/spec.diff" && {
  echo "the spec does not name the tool cache" >&2; exit 1; }
[[ "$(grep -c '^[<>]' "$tmpdir/spec.diff")" == 1 ]] && grep -qx '> option tool-cache=probe' "$tmpdir/spec.diff" || {
  echo "--tool-cache changed more of the spec than its option:" >&2; cat "$tmpdir/spec.diff" >&2; exit 1; }
[[ "$(field "$tmpdir/batch-plain.txt" tools:TTheory 3)" == "$(field "$tmpdir/batch-v1.txt" tools:TTheory 3)" ]] || {
  echo "--tool-cache changed the action's input key" >&2; exit 1; }
if (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" action-spec --tool-cache ../x TTheory) \
     > "$tmpdir/bad-name.log" 2>&1; then
  echo "a tool cache name with a slash was accepted" >&2; exit 1
fi
require_grep "\-\-tool-cache NAME takes letters" "$tmpdir/bad-name.log"

# The first action starts empty and publishes what it wrote.
worker v1 "$spec_t"
expect v1 0 nothing
require_grep "published tool cache (1 files)" "$tmpdir/v1.log"
# The documented key uses the outputs of T's sole dependency, A.
spec_file=$specs/$spec_t
a_stem=$(awk '$1 == "dep" && $2 == "theory" && $3 == "tools:ATheory" { print $4 }' "$spec_file")
a_live=$tmpdir/action-worker/action/$a_stem
a_saved=$tmpdir/worker-v1/action/$a_stem
toolchain=$(sed -n 's/^toolchain=//p' "$spec_file")
deps_output=$(
  {
    printf 'holbuild-remote-deps-output-v1\n'
    printf 'theory-file %s.dat %s\n' "$a_live" "$(sed -n 's/.*hash = "\([0-9a-f]\{40\}\)".*/\1/p' "$a_saved.sml")"
    for ext in sig sml ui uo; do
      printf 'theory-file %s.%s %s\n' "$a_live" "$ext" "$(sha256sum "$a_saved.$ext" | cut -d' ' -f1)"
    done
  } | sha256sum | cut -d' ' -f1
)
deps_key=$(printf 'holbuild-remote-dependency-context-v2\ntoolchain=%s\ndeps-output=%s\ndep=tools:ATheory\n' \
  "$toolchain" "$deps_output" | sha256sum | cut -d' ' -f1)
tool_key=$(printf 'holbuild-tool-cache-v1\nname=probe\ndeps_key=%s\ntoolchain=%s' \
  "$deps_output" "$toolchain" | sha256sum | cut -d' ' -f1)
tool_context_key=$(printf 'holbuild-tool-cache-v1\nname=probe\ndeps_key=%s\ntoolchain=%s' \
  "$deps_key" "$toolchain" | sha256sum | cut -d' ' -f1)
tool_ac=$(printf 'holbuild-remote-ac-v1\n%s\n' "$tool_key" | sha256sum | cut -d' ' -f1)
[[ -f "$tmpdir/remote/ac/$tool_ac" ]] || { echo "no tool cache entry at the documented key" >&2; exit 1; }
expect_restore() {
  local result=$tmpdir/$1.result
  local key_prefix=$((16#${tool_key:0:12}))
  local context_prefix=$((16#${tool_context_key:0:12}))
  require_grep "^phase-ms=.*,toolcachekey:$key_prefix,toolcachefallback:0,toolcachefiles:$2,toolcachecontextkey:$context_prefix," "$result"
  # The shared heap key's inputs: the same dependency outputs digest.
  require_grep "^phase-ms=.*,heapdepskey:[0-9][0-9]*,heapdepsout:$((16#${deps_output:0:12})),heaploads:[0-9][0-9]*,heapskipn:[0-9][0-9]*,heaprest:[0-9][0-9]*," "$result"
}
expect_restore v1 0

# Another worker restores it into its own action root.
write_t v2 'val _ = tool_put "seen" "v2";'
export_t v2 --tool-cache probe
worker v2 "$spec_t"
expect v2 0 v1
require_grep "restored tool cache (1 files)" "$tmpdir/v2.log"
expect_restore v2 1

# A comment inside A's proof changes its action key but keeps T's tool cache.
# Hold A's newly built entry until T is loading ahead. T's first script-time
# read must see the file after the late parent arrives and before it runs.
sed -i 's/^  simp\[\]$/  simp[] (* proof comment *)/' "$project/src/AScript.sml"
write_t proof_edit ''
export_t proof-edit --tool-cache probe
[[ -f "$tmpdir/a-proof-edit.result" ]] || { echo "A did not rebuild after the proof edit" >&2; exit 1; }
edited_a_key=$(field "$tmpdir/batch-proof-edit.txt" tools:ATheory 2)
edited_a_spec=$(field "$tmpdir/batch-proof-edit.txt" tools:ATheory 4)
edited_a_ac=$(printf 'holbuild-remote-ac-v1\n%s\n' "$edited_a_key" | sha256sum | cut -d' ' -f1)
mv "$tmpdir/remote/ac/$edited_a_ac" "$tmpdir/edited-a.entry"
(
  worker proof-edit "$spec_t" proof-edit --ahead-parent "$edited_a_key:$edited_a_spec" --ahead-wait-seconds 30
  expect proof-edit 0 v2
  require_grep '^phase-ms=.*aheadload:[0-9][0-9]*,aheadwait:[0-9]' "$tmpdir/proof-edit.result"
  expect_restore proof-edit 1
) &
ahead_pid=$!
waiting=$tmpdir/action-worker/action/.holbuild/ahead/waiting-ATheory
for _ in {1..300}; do
  [[ -e "$waiting" ]] && break
  kill -0 "$ahead_pid" 2>/dev/null || break
  sleep 0.05
done
[[ -e "$waiting" ]] || { echo "T did not wait for the edited A" >&2; exit 1; }
mv "$tmpdir/edited-a.entry" "$tmpdir/remote/ac/$edited_a_ac"
wait "$ahead_pid"
ahead_pid=""

# A failed build's files are published too.
write_t v3 'val _ = tool_put "seen" "v3";' 'FAIL_TAC "no proof"'
export_t v3 --tool-cache probe
worker v3 "$spec_t"
expect v3 1 v2
require_grep "published tool cache (1 files)" "$tmpdir/v3.log"

# More files than the limit are not published, and the action still builds.
write_t v4 'val _ = tool_put "seen" "v4"; val _ = List.app (fn n => tool_put ("f" ^ Int.toString n) "") (List.tabulate (16, fn n => n));'
export_t v4 --tool-cache probe
worker v4 "$spec_t"
expect v4 0 v3
require_grep "not publishing the tool cache: 17 files" "$tmpdir/v4.log"

# Files equal to the restored ones are not published again.
write_t v5 'val _ = tool_put "seen" "v3";'
export_t v5 --tool-cache probe
worker v5 "$spec_t"
expect v5 0 v3
if grep -q "published tool cache" "$tmpdir/v5.log"; then
  echo "unchanged tool cache files were published again" >&2; exit 1
fi

# A worker without the option gives HOL no tool cache.
write_t v6 'val _ = tool_put "seen" "v6";'
export_t v6
worker v6 "$spec_t"
[[ "$worker_status" != 0 ]] && ! grep -q "tool cache held" "$tmpdir/v6.hol" || {
  echo "T found a tool cache without --tool-cache" >&2; exit 1; }
if grep -q '^phase-ms=.*toolcache' "$tmpdir/v6.result"; then
  echo "worker reported a tool cache restore without --tool-cache" >&2; exit 1
fi

# A worker keeps the files in its host store: it restores them there after
# the remote cache has lost them.
write_t v7 'val _ = tool_put "seen" "v7";'
export_t v7 --tool-cache probe
worker v7 "$spec_t"
expect v7 0 v3
v7_blob=$tmpdir/remote/cas/$(printf v7 | sha256sum | cut -d' ' -f1)
[[ -f "$v7_blob" ]] || { echo "v7's file is not in the remote cache" >&2; exit 1; }
rm "$v7_blob"
write_t v8 'val _ = tool_put "seen" "v8";'
export_t v8 --tool-cache probe
worker v8 "$spec_t" v7
expect v8 0 v7
require_grep "restored tool cache (1 files)" "$tmpdir/v8.log"
cp "$tmpdir/remote/ac/$tool_ac" "$tmpdir/entry-v8"

# A directory or a symbolic link is not published, and the entry stays as it
# was.
write_t v9 'val _ = tool_put "seen" "v9"; val _ = OS.FileSys.mkDir (OS.Path.concat (tool_dir, "sub")); val _ = Posix.FileSys.symlink {old = "seen", new = OS.Path.concat (tool_dir, "link")} handle OS.SysErr _ => ();'
export_t v9 --tool-cache probe
worker v9 "$spec_t"
expect v9 0 v8
require_grep "not publishing the tool cache: not a plain file" "$tmpdir/v9.log"
cmp -s "$tmpdir/entry-v8" "$tmpdir/remote/ac/$tool_ac" || { echo "the v9 action changed the entry" >&2; exit 1; }

# Nor are files over the size limit.  "big" is sparse: it ends one byte past
# 256 MiB without the test writing them all.
write_t v10 'val _ = tool_put "seen" "v10"; val big = Posix.FileSys.creat (OS.Path.concat (tool_dir, "big"), Posix.FileSys.S.irwxu); val _ = Posix.IO.lseek (big, Position.fromInt (256 * 1024 * 1024), Posix.IO.SEEK_SET); val _ = Posix.IO.writeVec (big, Word8VectorSlice.full (Byte.stringToBytes "x")); val _ = Posix.IO.close big;'
export_t v10 --tool-cache probe
worker v10 "$spec_t"
expect v10 0 v8
require_grep "not publishing the tool cache: 2 files of 268435460 bytes exceed the limit of 16 files of 268435456 bytes" "$tmpdir/v10.log"
cmp -s "$tmpdir/entry-v8" "$tmpdir/remote/ac/$tool_ac" || { echo "the v10 action changed the entry" >&2; exit 1; }

# A worker whose entry names a blob the remote cache lost keeps the files
# whose blobs survive, and republishes the entry though T wrote nothing,
# uploading every file so each blob lives as long as the entry.
keep_held='val _ = print ("keep held: " ^ (let val input = TextIO.openIn (OS.Path.concat (tool_dir, "keep")) in TextIO.inputAll input before TextIO.closeIn input end handle IO.Io _ => "nothing") ^ "\n");'
blob_sha() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
write_t v11 'val _ = tool_put "seen" "v11"; val _ = tool_put "keep" "kept";'
export_t v11 --tool-cache probe
worker v11 "$spec_t"
expect v11 0 v8
require_grep "published tool cache (2 files)" "$tmpdir/v11.log"
cp "$tmpdir/remote/ac/$tool_ac" "$tmpdir/entry-v11"
rm "$tmpdir/remote/cas/$(blob_sha v11)"
write_t v12 "$keep_held"
export_t v12 --tool-cache probe
: > "$request_log"
worker v12 "$spec_t"
expect v12 0 nothing
grep -qxF "keep held: kept" "$tmpdir/v12.hol" || {
  echo "worker v12 dropped the file whose blob survived" >&2; cat "$tmpdir/v12.hol" "$tmpdir/v12.log" >&2; exit 1; }
require_grep "the tool cache lost file .*seen.*: the remote cache has no blob $(blob_sha v11)" "$tmpdir/v12.log"
require_grep "published tool cache (1 files)" "$tmpdir/v12.log"
grep -qx "PUT /cas/$(blob_sha kept)" "$request_log" || {
  echo "worker v12 republished the entry without uploading its blob" >&2; cat "$request_log" >&2; exit 1; }

# A publish uploads the files it restored unchanged too: the host may have
# restored them from its store after the remote cache dropped them.
write_t v13 'val _ = tool_put "seen" "v13";'
export_t v13 --tool-cache probe
: > "$request_log"
printf '%s\n' "$tmpdir/v13.result" > "$control/put-watch-$tool_ac"
worker v13 "$spec_t"
rm "$control/put-watch-$tool_ac"
expect v13 0 nothing
require_grep "published tool cache (2 files)" "$tmpdir/v13.log"
grep -qx "PUT /cas/$(blob_sha kept)" "$request_log" || {
  echo "worker v13 published the entry without uploading the file it restored" >&2; cat "$request_log" >&2; exit 1; }
# A passing action publishes its tool cache before its result, which the next
# build may follow at once: the server saw the entry's PUT before the result
# file existed.
[[ -s "$control/put-seen-$tool_ac" ]] || { echo "worker v13 didn't replace the entry" >&2; exit 1; }
[[ "$(sort -u "$control/put-seen-$tool_ac")" == absent ]] || {
  echo "worker v13 published its tool cache after its result:" >&2; cat "$control/put-seen-$tool_ac" >&2; exit 1; }

# A cache in front of the remote's store can keep serving an entry the store
# has since replaced: here v11's, whose blob is lost.  The worker reads the
# entry from the store and restores its files whole.
cp "$tmpdir/entry-v11" "$control/ac-stale-$tool_ac"
write_t v14 "$keep_held"
export_t v14 --tool-cache probe
worker v14 "$spec_t"
expect v14 0 v13
grep -qxF "keep held: kept" "$tmpdir/v14.hol" || { cat "$tmpdir/v14.hol" >&2; exit 1; }
[[ ! -e "$control/ac-stale-$tool_ac" ]] || {
  echo "worker v14 didn't ask the cache to check its copy of the entry" >&2; cat "$tmpdir/v14.log" >&2; exit 1; }
if grep -q "lost file\|published tool cache" "$tmpdir/v14.log"; then
  echo "worker v14 found the store's entry incomplete" >&2; cat "$tmpdir/v14.log" >&2; exit 1
fi

# An entry the worker can't read gives an empty directory and stays as it
# was.
cp "$tmpdir/remote/ac/$tool_ac" "$tmpdir/entry-v13"
printf 'not an entry\n' > "$tmpdir/remote/ac/$tool_ac"
write_t v15 ''
export_t v15 --tool-cache probe
worker v15 "$spec_t"
expect v15 0 nothing
[[ "$(cat "$tmpdir/remote/ac/$tool_ac")" == "not an entry" ]] || {
  echo "worker v15 replaced an entry it could not read" >&2; cat "$tmpdir/v15.log" >&2; exit 1; }
cp "$tmpdir/entry-v13" "$tmpdir/remote/ac/$tool_ac"

# Two actions that restored the same entry and wrote different files keep
# both: the later publish reads the entry again and keeps the earlier one's
# file.  v17 restores the entry as it was before v16 published, so it ran
# alongside v16.
held='val _ = List.app (fn name => print (name ^ " held: " ^ (let val input = TextIO.openIn (OS.Path.concat (tool_dir, name)) in TextIO.inputAll input before TextIO.closeIn input end handle IO.Io _ => "nothing") ^ "\n")) ["idx", "snap"];'
write_t v16 'val _ = tool_put "idx" "index";'
export_t v16 --tool-cache probe
worker v16 "$spec_t"
expect v16 0 v13
require_grep "published tool cache (3 files)" "$tmpdir/v16.log"
cp "$tmpdir/remote/ac/$tool_ac" "$control/ac-then-$tool_ac"
cp "$tmpdir/entry-v13" "$tmpdir/remote/ac/$tool_ac"
write_t v17 'val _ = tool_put "snap" "snapshot";'
export_t v17 --tool-cache probe
worker v17 "$spec_t"
expect v17 0 v13
require_grep "restored tool cache (2 files)" "$tmpdir/v17.log"
require_grep "published tool cache (4 files)" "$tmpdir/v17.log"
# A cache in front of the store, as on a third host, still serves the entry
# from before both publishes: the worker restores the store's.
cp "$tmpdir/entry-v13" "$control/ac-stale-$tool_ac"
write_t v18 "$held"
export_t v18 --tool-cache probe
worker v18 "$spec_t"
expect v18 0 v13
grep -qxF "idx held: index" "$tmpdir/v18.hol" && grep -qxF "snap held: snapshot" "$tmpdir/v18.hol" || {
  echo "worker v18 did not find both writers' files" >&2; cat "$tmpdir/v18.hol" "$tmpdir/v18.log" >&2; exit 1; }

# Two such publishes can merge into an entry over the size limit.  The next
# publish shrinks it rather than refusing: the files an action kept as
# restored are admitted in name order while they fit.  big1 and big2 are
# sparse, 129 MiB each.
big='fun big name = let val fd = Posix.FileSys.creat (OS.Path.concat (tool_dir, name), Posix.FileSys.S.irwxu) in Posix.IO.lseek (fd, Position.fromInt (129 * 1024 * 1024 - 4), Posix.IO.SEEK_SET); Posix.IO.writeVec (fd, Word8VectorSlice.full (Byte.stringToBytes name)); Posix.IO.close fd end;'
cp "$tmpdir/remote/ac/$tool_ac" "$tmpdir/entry-v18"
write_t v19 "$big"' val _ = big "big1";'
export_t v19 --tool-cache probe
worker v19 "$spec_t"
expect v19 0 v13
require_grep "published tool cache (5 files)" "$tmpdir/v19.log"
cp "$tmpdir/remote/ac/$tool_ac" "$control/ac-then-$tool_ac"
cp "$tmpdir/entry-v18" "$tmpdir/remote/ac/$tool_ac"
write_t v20 "$big"' val _ = big "big2";'
export_t v20 --tool-cache probe
worker v20 "$spec_t"
expect v20 0 v13
require_grep "published tool cache (6 files)" "$tmpdir/v20.log"
write_t v21 'val _ = tool_put "seen" "v21";'
export_t v21 --tool-cache probe
worker v21 "$spec_t"
expect v21 0 v13
require_grep "restored tool cache (6 files)" "$tmpdir/v21.log"
require_grep "published tool cache (5 files)" "$tmpdir/v21.log"
grep -q ' file big1$' "$tmpdir/remote/ac/$tool_ac" && ! grep -q ' file big2$' "$tmpdir/remote/ac/$tool_ac" || {
  echo "worker v21 did not drop big2 alone from the entry" >&2; cat "$tmpdir/remote/ac/$tool_ac" >&2; exit 1; }

# The option leaves checkpoint reuse alone: a worker sharing heaps resumes a
# --tool-cache build of U from the theorem context a build without it shared.
write_u() {
  cat > "$project/src/UScript.sml" <<SML
Theory U
Ancestors A

Theorem u1:
  T
Proof
  simp[]
QED

Theorem u2:
  T
Proof
  $1
QED
SML
}
shared=$tmpdir/worker-shared
share_worker() {
  local name=$1 spec=$2
  link_hol_toolchain_cache "$shared"
  rm -rf "$shared/checkpoints" "$shared/checkpoint-store"
  HOLBUILD_CACHE=$shared "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$spec" \
    --cache-limit-gb 1000 --share-heaps --result "$tmpdir/$name.result" > "$tmpdir/$name.log" 2>&1 || {
    echo "worker $name failed" >&2; cat "$tmpdir/$name.log" "$tmpdir/$name.result" >&2; exit 1; }
  grep -qx "status=built" "$tmpdir/$name.result" || { cat "$tmpdir/$name.result" >&2; exit 1; }
}
write_u 'simp[]'
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" action-spec --upload UTheory) > "$tmpdir/batch-u1.txt"
share_worker u1 "$(field "$tmpdir/batch-u1.txt" tools:UTheory 4)"
write_u 'ACCEPT_TAC TRUTH'
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" action-spec --upload --tool-cache probe UTheory) \
  > "$tmpdir/batch-u2.txt"
share_worker u2 "$(field "$tmpdir/batch-u2.txt" tools:UTheory 4)"
require_grep "restored shared theorem_context checkpoint" "$tmpdir/u2.log"
require_grep "from: theorem-context checkpoint after u1" "$tmpdir/u2.log"

# An ancestor edit that changes its outputs starts a new tool cache.
cat >> "$project/src/AScript.sml" <<'SML'

Theorem a_new:
  T
Proof
  simp[]
QED
SML
write_t output_edit ''
export_t output-edit --tool-cache probe
worker output-edit "$spec_t"
expect output-edit 0 nothing

# Proof and lemma edits, and naming a transitive theory before its loader,
# all keep the dependency outputs. The latter changes the old context key.
# These probes fail in the script, so an unchanged repeat really runs again.
cat > "$project/src/BScript.sml" <<'SML'
Theory B
Ancestors A

Theorem b_thm:
  T
Proof
  ACCEPT_TAC ATheory.a_thm
QED
SML
probe() {
  export_t "$1" --tool-cache probe
  worker "$1" "$spec_t"
  expect "$1" 1 "$2"
  require_grep '^failure=proof$' "$tmpdir/$1.result"
}
restore_value() {
  sed -n 's/^phase-ms=//p' "$tmpdir/$1.result" | tr ',' '\n' | sed -n "s/^$2://p"
}
pending='FAIL_TAC "pending"'
write_t transitive 'val _ = tool_put "seen" "index";' "$pending" B
probe transitive-seed nothing
write_t transitive 'val _ = tool_put "seen" "index";' "ALL_TAC >> $pending" B
probe transitive-proof index
lemma=$(cat <<'SML'
Theorem earlier_lemma:
  T
Proof
  ACCEPT_TAC TRUTH
QED
SML
)
write_t transitive "$lemma" "ALL_TAC >> $pending" B
probe transitive-lemma index
mention=$(printf '%s\n%s' "$lemma" 'val _ = ignore ATheory.a_thm;')
write_t transitive "$mention" "ALL_TAC >> $pending" B
probe transitive-mention index
probe transitive-repeat index
[[ "$(field "$tmpdir/batch-transitive-mention.txt" tools:TTheory 4)" == \
   "$(field "$tmpdir/batch-transitive-repeat.txt" tools:TTheory 4)" ]]
seed_key=$(restore_value transitive-seed toolcachekey)
seed_context=$(restore_value transitive-seed toolcachecontextkey)
mention_context=$(restore_value transitive-mention toolcachecontextkey)
[[ -n "$seed_key" && -n "$seed_context" && -n "$mention_context" && "$seed_context" != "$mention_context" ]]
for edit in proof lemma mention repeat; do
  [[ "$(restore_value "transitive-$edit" toolcachekey)" == "$seed_key" ]]
  [[ "$(restore_value "transitive-$edit" toolcachefiles)" == 1 ]]
done
write_t transitive "$mention" "ALL_TAC >> $pending" B sortingLib
probe transitive-library nothing
library_key=$(restore_value transitive-library toolcachekey)
[[ -n "$library_key" && "$library_key" != "$seed_key" ]]
[[ "$(restore_value transitive-library toolcachefiles)" == 0 ]]
# The heap key's inputs say what moved: the mention changes the preloads and
# so the deps key, not the dependency outputs; the cutoff skips the same base
# preloads throughout, and the key's other inputs never change.
seed_heap() { restore_value transitive-seed "$1"; }
[[ "$(seed_heap heapskipn)" -gt 0 ]]
for edit in proof lemma mention repeat library; do
  [[ "$(restore_value "transitive-$edit" heaprest)" == "$(seed_heap heaprest)" ]]
  [[ "$(restore_value "transitive-$edit" heapskipn)" == "$(seed_heap heapskipn)" ]]
done
for edit in proof lemma mention repeat; do
  [[ "$(restore_value "transitive-$edit" heapdepsout)" == "$(seed_heap heapdepsout)" ]]
done
for field in heapdepskey heaploads; do
  for edit in proof lemma; do
    [[ "$(restore_value "transitive-$edit" "$field")" == "$(seed_heap "$field")" ]]
  done
  [[ "$(restore_value transitive-mention "$field")" != "$(seed_heap "$field")" ]]
  [[ "$(restore_value transitive-repeat "$field")" == "$(restore_value transitive-mention "$field")" ]]
done

# A worker without a cutoff result addresses the entry by the spec key.
cat > "$tmpdir/fallback.sml" <<'SML'
val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";
val _ =
  if HolbuildBuildExec.tool_cache_deps_keys "spec-key" NONE = ("spec-key", NONE) then ()
  else raise Fail "tool cache did not fall back to the spec key";
SML
"${HOLBUILD_POLY:-poly}" --script "$tmpdir/fallback.sml" > "$tmpdir/fallback.log" 2>&1 ||
  { cat "$tmpdir/fallback.log" >&2; exit 1; }
