#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
tmpdir=$(make_temp_dir)
trap 'cleanup_test_server "$tmpdir" "${server_pid:-}" "$?"' EXIT
mkdir -p "$tmpdir/shared"
(
cd "$HOLBUILD_ROOT"
TMPDIR="$tmpdir/shared" "${HOLBUILD_POLY:-poly}" -q --error-exit <<'SML'
open Thread;
use "sml/temp_path.sml";
use "vendor/hol/src/portableML/Redblackset.sig";
use "vendor/hol/src/portableML/Redblackset.sml";

val near = HolbuildTempPath.near "shared/file" ".tmp";
val () = if String.isPrefix "shared/.file." near andalso String.isSuffix ".tmp" near
            andalso near <> HolbuildTempPath.near "shared/file" ".tmp"
            andalso not (OS.FileSys.access (near, [])) then ()
         else raise Fail "near must choose a unique sibling name without creating it";
val names = List.tabulate (1000, fn _ => HolbuildTempPath.near "shared/file" ".tmp");
val () = if Redblackset.numItems (Redblackset.addList (Redblackset.empty String.compare, names)) = 1000
         then () else raise Fail "temporary sibling names collided";
val [_, first_token, first_counter] = String.fields (fn c => c = #"-") (HolbuildTempPath.suffix ());
val [pid, token, n] = String.fields (fn c => c = #"-") (HolbuildTempPath.suffix ());
val () = if first_token = token andalso first_counter <> n then ()
         else raise Fail "temporary suffixes must share a process token and use unique counters";
val root = valOf (OS.Process.getEnv "TMPDIR");
val planted = OS.Path.concat (root,
                "holbuild-" ^ pid ^ "-" ^ token ^ "-" ^ Int.toString (valOf (Int.fromString n) + 1));
val () = Posix.FileSys.symlink {old = "/", new = planted};
val path = HolbuildTempPath.temporary "probe";
val () = if OS.FileSys.access (path, []) then raise Fail "temporary created the returned file" else ();
val dir = OS.Path.dir path;
val () = if OS.Path.dir dir = root andalso dir <> planted andalso
             Posix.FileSys.ST.mode (Posix.FileSys.lstat dir) = Posix.FileSys.S.irwxu then ()
         else raise Fail "temporary paths must skip existing names and reserve a private directory";
val () = OS.FileSys.remove planted;

(* Missing, unreadable, or short entropy uses a fixed-width clock fallback. *)
structure Time =
struct
  open Time
  fun now () = fromSeconds 1
end;
structure BinIO =
struct
  open BinIO
  val failure = ref "open"
  fun openIn path =
    if !failure = "open" then raise OS.SysErr ("unavailable", NONE) else BinIO.openIn path
  fun inputN args =
    if !failure = "read" then raise OS.SysErr ("unreadable", NONE)
    else Word8Vector.fromList [0w0]
end;
use "sml/temp_path.sml";
val _ = List.app (fn mode =>
  (BinIO.failure := mode;
   if HolbuildTempPath.new_token () = "000000003B9ACA00" then ()
   else raise Fail ("clock fallback failed: " ^ mode))) ["open", "read", "short"];
SML
)
if [[ -n "$(ls -A "$tmpdir/shared")" ]]; then
  echo "private temporary directory was not cleaned up at exit" >&2
  exit 1
fi

# Export once, run twice: the process token must not be frozen into the binary.
cat > "$tmpdir/export.sml" <<'SML'
open Thread;
use "sml/temp_path.sml";
fun main () = print (HolbuildTempPath.suffix () ^ "\n");
PolyML.export (valOf (OS.Process.getEnv "TEMP_PATH_EXPORT"), main);
SML
(cd "$HOLBUILD_ROOT" && TEMP_PATH_EXPORT="$tmpdir/token.o" "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$tmpdir/export.sml") > "$tmpdir/export.log" 2>&1 || {
  cat "$tmpdir/export.log" >&2
  exit 1
}
"${POLYC:-polyc}" -o "$tmpdir/token" "$tmpdir/token.o"
first_token=$("$tmpdir/token" | cut -d- -f2)
second_token=$("$tmpdir/token" | cut -d- -f2)
[[ "$first_token" =~ ^[0-9A-Fa-f]{16}$ && "$first_token" != "$second_token" ]] || {
  echo "exported executable reused its process token" >&2
  exit 1
}

if [[ $(uname -s) == Linux ]]; then
  project=$tmpdir/project
  write_simple_project "$project" temporary-paths
  write_action_theorem "$project" A bool a_thm 'simp[]'
  start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"
  use_case_cache "$tmpdir/cache"
  (
    cd "$project"
    TMPDIR="$tmpdir/shared" strace -f -qq -s 512 -e trace=open,openat,creat -o "$tmpdir/open.log" \
      "$HOLBUILD_BIN" --remote-cache "$remote_url" export --build -o "$tmpdir/a.hbx" ATheory
  ) > "$tmpdir/export-build.log" 2>&1 || { cat "$tmpdir/export-build.log" >&2; exit 1; }
  require_grep "ATheory built" "$tmpdir/export-build.log"
  require_grep '^PUT /ac/' "$request_log"
  require_file "$tmpdir/a.hbx"
  require_no_grep '/MLTEMP' "$tmpdir/open.log"
fi
