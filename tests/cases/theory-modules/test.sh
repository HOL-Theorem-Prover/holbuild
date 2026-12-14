#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
server_pid=
module_deliver_pid=
trap 'exit_status=$?; cleanup_pids TERM "$module_deliver_pid"; cleanup_test_server "$tmpdir" "$server_pid" "$exit_status"' EXIT
use_case_cache "$tmpdir/cache"
project=$tmpdir/project
write_simple_project "$project" theory-modules
cat > "$project/src/ALoadEvents.sml" <<'SML'
structure ALoadEvents = struct
  val loads = ref []
  val _ = Theory.register_hook
    ("module-events", fn TheoryDelta.TheoryLoaded s => loads := s :: !loads
                       | _ => ())
end
SML
cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
Datatype:
  module_type = ModuleValue
End
Definition module_value_def:
  module_value = ModuleValue
End
val _ = export_theory ();
SML
for name in B C; do
  cat > "$project/src/${name}Script.sml" <<SML
open HolKernel Parse boolLib bossLib ATheory;
val _ = new_theory "$name";
val _ = save_thm ("imported", module_value_def);
val _ = export_theory ();
SML
done
cat > "$project/src/DScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib ALoadEvents BTheory CTheory;
val _ =
  let
    val ty = Type.mk_thy_type {Thy = "A", Tyop = "module_type", Args = []}
    val tm = Term.mk_thy_const {Thy = "A", Name = "module_value", Ty = ty}
    val th = DB.fetch "A" "module_value_def"
    val own_loads = List.filter (fn s => List.exists (fn n => n = s)
                                  ["A", "B", "C"]) (rev (!ALoadEvents.loads))
  in
    if not (Theory.uptodate_thm th andalso aconv (lhs (concl th)) tm) then
      raise Fail "module loading changed kernel identity"
    else if not (aconv (concl BTheory.imported) (concl CTheory.imported)) then
      raise Fail "diamond parents disagree"
    else if own_loads <> ["A", "B", "C"] then
      raise Fail ("library hooks: " ^ String.concatWith "," own_loads)
    else ()
  end;
val _ =
  case #lookupStruct PolyML.globalNameSpace "TheoryModules" of
      NONE =>
        let
          fun sub (ns : PolyML.NameSpace.nameSpace) name =
            Option.map PolyML.NameSpace.Structures.contents (#lookupStruct ns name)
          val meta = sub PolyML.globalNameSpace "Meta"
          val save = Option.mapPartial (fn ns => sub ns "SaveState")
                       (sub PolyML.globalNameSpace "PolyML")
          fun has ns name = Option.isSome (#lookupVal ns name)
          val supported =
            (case meta of NONE => false
             | SOME ns => has ns "configureTheoryModuleCache") andalso
            (case save of NONE => false
             | SOME ns => List.all (has ns)
                 ["showHierarchyWithIds", "saveDependentModuleBasic"]) andalso
            OS.FileSys.access
              (OS.Path.concat (Systeml.HOLDIR, "tools-poly/poly/theory_modules.ML"),
               [OS.FileSys.A_READ])
        in
          if supported then raise Fail "module cache was not configured"
          else print "module-cache unsupported\n"
        end
    | SOME _ => CompilerSpecific.quietbind
        (String.concat
          ["val _ = let val {hits,misses,writes} = TheoryModules.statistics() ",
           "in print (\"module-cache hits=\" ^ Int.toString hits ^ ",
           "\" misses=\" ^ Int.toString misses ^ \"\\n\") end"]);
val _ = new_theory "D";
val _ = save_thm ("imported", BTheory.imported);
val _ = export_theory ();
SML

build() {
  (cd "$project" && HOLBUILD_ECHO_CHILD_LOGS=1 \
    "$HOLBUILD_BIN" --cache-dir ../cache -j1 build --skip-checkpoints DTheory) > "$1" 2>&1 ||
    { cat "$1" >&2; return 1; }
}
rebuild() {
  printf '\n' >> "$project/src/DScript.sml"
  build "$1"
  for ext in dat sig sml; do
    cmp "$tmpdir/DTheory.$ext" "$project/.holbuild/obj/src/DTheory.$ext"
  done
}

build "$tmpdir/initial.log"
for ext in dat sig sml; do
  cp "$project/.holbuild/obj/src/DTheory.$ext" "$tmpdir/DTheory.$ext"
done
log=$project/.holbuild/logs/current/theory-modules/DTheory/build.log
if grep -q 'module-cache unsupported' "$log"; then
  if [[ ${HOLBUILD_TEST_REQUIRE_THEORY_MODULES:-0} == 1 ]]; then
    echo 'compiled initializer test requires module support' >&2
    exit 1
  fi
  echo 'source loader checked; compiled initializers unsupported by this toolchain'
  exit 0
fi
# B's or C's child wrote A's module; D's writes B's and C's.
require_grep 'module-cache hits=1 misses=2' "$log"
module_cache=$HOLBUILD_CACHE/theory-modules
test "$(find "$module_cache" -name '*.pmo' | wc -l)" -eq 3

# With no remote cache, D's child loads its parents from a cold store's
# .dat files and writes their modules itself.
rm -rf "$module_cache"
rebuild "$tmpdir/cold.log"
require_grep 'module-cache hits=0 misses=3' "$log"
rebuild "$tmpdir/warm.log"
require_grep 'module-cache hits=3 misses=0' "$log"
# With one, a cold store is filled before D's child starts, run after run
# (here one module a run), which then loads every parent from its module.
export HOLBUILD_TEST_MODULE_WRITER_LIMIT=1 HOLBUILD_TEST_MODULE_MIN_MISSING=1
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server" "$tmpdir/control"
rm -rf "$module_cache"
HOLBUILD_REMOTE_CACHE_URL=$remote_url rebuild "$tmpdir/cold-remote.log"
require_grep 'module-cache hits=3 misses=0' "$log"
# A deps heap on disk doesn't stop the fill before a child that preloads
# afresh all the same, here under --skip-checkpoints.
printf '\n' >> "$project/src/DScript.sml"
(cd "$project" && "$HOLBUILD_BIN" --cache-dir ../cache -j1 build DTheory) > "$tmpdir/heap.log" 2>&1 ||
  { cat "$tmpdir/heap.log" >&2; exit 1; }
[[ -n $(find "$project/.holbuild/checkpoints" -name deps_loaded.save) ]] ||
  { echo 'D saved no deps heap' >&2; exit 1; }
rm -rf "$module_cache"
HOLBUILD_REMOTE_CACHE_URL=$remote_url rebuild "$tmpdir/cold-remote-heap.log"
require_grep 'module-cache hits=3 misses=0' "$log"
rm -rf "$module_cache"
HOLBUILD_REMOTE_CACHE_URL=http://127.0.0.1:1 rebuild "$tmpdir/cold-dead-remote.log"
require_grep 'module-cache hits=1 misses=2' "$log"
unset HOLBUILD_TEST_MODULE_WRITER_LIMIT HOLBUILD_TEST_MODULE_MIN_MISSING

find "$module_cache" -name '*.pmo' -delete
rebuild "$tmpdir/missing.log"
require_grep 'module-cache hits=0 misses=3' "$log"
while IFS= read -r payload; do
  printf 'corrupt' > "$payload"
done < <(find "$module_cache" -name '*.pmo')
rebuild "$tmpdir/corrupt.log"
require_grep 'module-cache hits=0 misses=3' "$log"

# Seed the remote with the ancestors and their modules, then leave a single
# module missing so each cold build has a reason to start the writer.
export HOLBUILD_TEST_MODULE_MIN_MISSING=1
rm -rf "$project/.holbuild" "$HOLBUILD_CACHE/actions" "$HOLBUILD_CACHE/blobs" "$module_cache"
HOLBUILD_REMOTE_CACHE_URL=$remote_url build "$tmpdir/seed.log"
module_action=$(grep -lE '^blob=[[:xdigit:]]+ file .*-B-[[:xdigit:]]+\.pmo$' "$tmpdir/remote/ac/"*)
mv "$module_action" "$tmpdir/late-module-action"

kernel=$(uname -s)
for status in 405 403; do
  printf '%s\n' "$status" > "$tmpdir/control/cas-put-status"
  printf '%s\n' "$status" > "$tmpdir/control/ac-put-status"
  rm -rf "$project/.holbuild" "$HOLBUILD_CACHE/actions" "$HOLBUILD_CACHE/blobs" "$module_cache"
  : > "$request_log"
  hits='hits=2 misses=1'
  if [[ $status == 403 ]]; then
    # The module becomes available between the first fetch and the refused PUT.
    touch "$tmpdir/control/cas-put-enable"
    (
      wait_for_log_count '^PUT /cas/' "$request_log" 1 60 "$server_pid"
      mv "$tmpdir/late-module-action" "$module_action"
      touch "$tmpdir/control/cas-put-release"
    ) &
    module_deliver_pid=$!
    hits='hits=3 misses=0'
  fi
  printf '\n' >> "$project/src/DScript.sml"
  command=("$HOLBUILD_BIN" --cache-dir ../cache -j1 build --skip-checkpoints DTheory)
  if [[ $kernel == Linux ]]; then
    command=(strace -f -s 4096 -e trace=execve -o "$tmpdir/exec-$status.log" "${command[@]}")
  fi
  (cd "$project" && HOLBUILD_REMOTE_CACHE_URL=$remote_url HOLBUILD_CACHE_TRACE=1 \
    "${command[@]}") > "$tmpdir/readonly-$status.log" 2>&1 ||
    { cat "$tmpdir/readonly-$status.log" >&2; exit 1; }
  if [[ -n $module_deliver_pid ]]; then
    wait "$module_deliver_pid"
    module_deliver_pid=
  fi
  for name in A B C; do
    require_grep "^${name}Theory restored from cache$" "$tmpdir/readonly-$status.log"
  done
  writer_count=untraced
  if [[ $kernel == Linux ]]; then
    writer_count=$(awk '/execve\("[^"]*\/bin\/hol"/ && /theory-module-writer\.sml/ {n++} END {print n+0}' "$tmpdir/exec-$status.log")
  fi
  zstd_count=$(awk '/^remote cache zstd / {n++} END {print n+0}' "$tmpdir/readonly-$status.log")
  put_count=$(awk '/^PUT / {n++} END {print n+0}' "$request_log")
  printf 'HTTP %s: writer=%s zstd=%s PUT=%s\n' "$status" "$writer_count" "$zstd_count" "$put_count"
  require_grep "module-cache $hits" "$log"
  [[ $kernel != Linux || $writer_count -eq 0 ]]
  [[ $zstd_count -eq 0 && $put_count -eq 1 ]]
done
