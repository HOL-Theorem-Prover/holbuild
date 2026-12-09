#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
cleanup() { rm -rf "$tmpdir"; }
trap cleanup EXIT

cat > "$tmpdir/stat-cache-test.sml" <<'SML'
val root =
  case OS.Process.getEnv "HOLBUILD_ROOT" of
      SOME path => path
    | NONE => raise Fail "HOLBUILD_ROOT not set";
val tmp =
  case OS.Process.getEnv "STAT_CACHE_TEST_TMP" of
      SOME path => path
    | NONE => raise Fail "STAT_CACHE_TEST_TMP not set";

val _ = OS.FileSys.chDir root;
use "sml/holbuild-script.sml";

fun fail message = (TextIO.output (TextIO.stdErr, message ^ "\n");
                    OS.Process.exit OS.Process.failure)
fun assert message condition = if condition then () else fail message

fun join (a, b) = OS.Path.concat (a, b)

structure Stat = HolbuildStatCache

fun load path = Stat.load {path = path}
fun entries (instance : Stat.instance) = Binarymap.listItems (!(#entries instance))

val file = join (tmp, "file with spaces.txt")
val cache = join (tmp, "file.cache")
val _ = HolbuildFileUtil.write_text_atomic file "content\n"
val entry = (valOf (Stat.stat_ident file), HolbuildHash.file_sha256 file)

val instance = load cache
val _ = assert "missing cache should load empty" (null (entries instance))
val _ = #entries instance := Binarymap.insert (!(#entries instance), file, entry)
val _ = Stat.flush instance
val reloaded = load cache
val _ = assert "flush should preserve the full entry" (entries reloaded = [(file, entry)])

val invalid_cache = join (tmp, "invalid.cache")
val _ = HolbuildFileUtil.write_text_atomic invalid_cache
  ("holbuild-stat-cache-v1\n" ^ Stat.entry_line (file, entry))
val _ = assert "unknown version should load empty" (null (entries (load invalid_cache)))

val _ = HolbuildFileUtil.write_text_atomic invalid_cache
  (Stat.version ^ "\n" ^ Stat.entry_line (file, entry) ^ "not\ta\tvalid\tentry\n")
val _ = assert "corrupt cache should load empty" (null (entries (load invalid_cache)))

val _ = OS.FileSys.remove file
val _ = Stat.flush reloaded
val _ = assert "flush should prune deleted paths"
  (HolbuildFileUtil.read_text cache = Stat.version ^ "\n")

val _ = print "stat-cache unit tests passed\n"
SML

STAT_CACHE_TEST_TMP="$tmpdir" "${HOLBUILD_POLY:-poly}" < "$tmpdir/stat-cache-test.sml" > "$tmpdir/stat-cache-test.log" 2>&1 || {
  cat "$tmpdir/stat-cache-test.log" >&2
  exit 1
}

grep -q "stat-cache unit tests passed" "$tmpdir/stat-cache-test.log"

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
check_warm_build() {
  local label=$1
  shift
  local result=$tmpdir/$label.json
  (cd "$project" && HOLBUILD_DUMP_KEYS="$tmpdir/$label.keys" \
    "$HOLBUILD_BIN" --json build "$@" BTheory) > "$result" 2>&1
  assert_json_field built 0 "$result"
  assert_json_field from_cache 0 "$result"
  assert_json_field unchanged 2 "$result"
}
check_warm_build default
check_warm_build nostat --no-stat-cache
cmp "$tmpdir/default.keys" "$tmpdir/nostat.keys"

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
