#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT

printf 'content\n' > "$tmpdir/file with spaces.txt"
(
cd "$HOLBUILD_ROOT"
STAT_CACHE_TEST_TMP="$tmpdir" "${HOLBUILD_POLY:-poly}" -q --error-exit <<'SML'
use "vendor/hol/tools-poly/poly/Binarymap.sig";
use "vendor/hol/tools-poly/poly/Binarymap.sml";
use "tests/lib/cache-primitives.sml";
use "sml/core/process_group.sml";
use "sml/core/file_util.sml";
use "sml/core/stat_cache.sml";

structure Stat = HolbuildStatCache;
val tmp = valOf (OS.Process.getEnv "STAT_CACHE_TEST_TMP");
val file = OS.Path.concat (tmp, "file with spaces.txt");
val cache = OS.Path.concat (tmp, "file.cache");
val entry = (valOf (Stat.stat_ident file), HolbuildHash.file_sha256 file);

fun load () = Stat.load {path = cache}
fun entries (instance : Stat.instance) = Binarymap.listItems (!(#entries instance))
fun expect description expected =
  if entries (load ()) = expected then () else raise Fail description;

val () = expect "missing cache" [];
val instance = Stat.new_instance true (SOME cache)
  (Binarymap.insert (Stat.empty_entries (), file, entry));
val () = Stat.flush instance;
val () = expect "round trip through the cache file" [(file, entry)];

val valid = HolbuildFileUtil.read_text cache;
val header_end = #1 (valOf (CharVector.findi (fn (_, c) => c = #"\n") valid));
val () = HolbuildFileUtil.write_text cache ("holbuild-stat-cache-v1" ^
  String.extract (valid, header_end, NONE));
val () = expect "incompatible cache version" [];
val () = HolbuildFileUtil.write_text cache (valid ^ "not\ta\tvalid\tentry\n");
val () = expect "corrupt cache" [];
val () = HolbuildFileUtil.write_text cache valid;
val reloaded = load ();
val () = OS.FileSys.remove file;
val () = Stat.flush reloaded;
val () = if HolbuildFileUtil.read_text cache = String.substring (valid, 0, header_end + 1)
         then () else raise Fail "the flushed cache still has a deleted entry";

(* full_paths agrees with fullPath, whatever is a link and whatever is gone. *)
structure FS = OS.FileSys;
val () = FS.chDir tmp;
val () = List.app FS.mkDir ["real", "real/sub"];
val () = List.app (fn path => HolbuildFileUtil.write_text path "") ["real/plain", "real/sub/plain", "top"];
val () = List.app (fn (old, new) => Posix.FileSys.symlink {old = old, new = new})
  [("real/sub", "dirlink"), ("../top", "real/filelink"), ("gone", "real/dangling")];
fun resolve f path = SOME (f path) handle OS.SysErr _ => NONE;
val full_path = HolbuildFileUtil.full_paths ();
val () = List.app (fn path =>
    if resolve full_path path = resolve FS.fullPath path then () else raise Fail ("full path of " ^ path))
  ["top", "real/plain", "real/filelink", "real/dangling", "real/gone", "gone/plain", "dirlink", "dirlink/plain", "dirlink/gone",
   "dirlink/..", "dirlink/../plain", "real/./plain", "real/", "/", "", ".", "..", OS.Path.concat (tmp, "dirlink/plain")];
SML
)

json_field() {
  local field=$1
  local path=$2
  python3 - "$field" "$path" <<'PY'
import json
import sys

field, path = sys.argv[1:]
finished = []
with open(path) as handle:
    for line in handle:
        if line.startswith("{"):
            event = json.loads(line)
            if event.get("event") == "build_finished":
                finished.append(event)
if not finished:
    raise SystemExit("missing build_finished event")
print(finished[-1].get(field))
PY
}

assert_json_field() {
  local field=$1
  local expected=$2
  local path=$3
  local actual
  actual=$(json_field "$field" "$path")
  [[ "$actual" == "$expected" ]] || {
    echo "expected $field=$expected in $path, got $actual" >&2
    exit 1
  }
}

project=$tmpdir/project
use_case_cache "$tmpdir/cache"
write_simple_project "$project" statcache
cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
val a_thm = store_thm("a_thm", ``T``, ACCEPT_TAC TRUTH);
val _ = export_theory();
SML
cat > "$project/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
open ATheory;
val _ = new_theory "B";
val b_thm = store_thm("b_thm", ``T``, ACCEPT_TAC ATheory.a_thm);
val _ = export_theory();
SML

(cd "$project" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/first.log" 2>&1
if [[ -e "$project/.holbuild/stat-cache" ]]; then
  echo "default build unexpectedly created a stat cache" >&2
  exit 1
fi
second_json=$tmpdir/second.json
(cd "$project" && "$HOLBUILD_BIN" --json build BTheory) > "$second_json" 2>&1
assert_json_field built 0 "$second_json"
assert_json_field from_cache 0 "$second_json"
assert_json_field unchanged 2 "$second_json"
cat >> "$project/src/AScript.sml" <<'SML'
val _ = print "";
SML
edit_json=$tmpdir/edit.json
(cd "$project" && "$HOLBUILD_BIN" --json build --no-cache BTheory) > "$edit_json" 2>&1
# The edit leaves A's outputs as they were, so B keeps its outputs under its
# new key (early cutoff) and counts as unchanged.
assert_json_field built 1 "$edit_json"
assert_json_field from_cache 0 "$edit_json"
assert_json_field unchanged 1 "$edit_json"
