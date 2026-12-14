#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
mkdir -p "$tmpdir/shared"
(
cd "$HOLBUILD_ROOT"
TMPDIR="$tmpdir/shared" "${HOLBUILD_POLY:-poly}" -q --error-exit <<'SML'
open Thread;
use "sml/temp_path.sml";

val near = HolbuildTempPath.near "shared/file" ".tmp";
val () = if String.isPrefix "shared/.file." near andalso String.isSuffix ".tmp" near
            andalso near <> HolbuildTempPath.near "shared/file" ".tmp"
            andalso not (OS.FileSys.access (near, [])) then ()
         else raise Fail "near must choose a unique sibling name without creating it";
val [_, first_token, first_counter] = String.fields (fn c => c = #"-") (HolbuildTempPath.suffix ());
val [pid, token, n] = String.fields (fn c => c = #"-") (HolbuildTempPath.suffix ());
val () = if first_token = token andalso first_counter <> n then ()
         else raise Fail "temporary suffixes must share a process token and use unique counters";
val planted = OS.Path.concat (valOf (OS.Process.getEnv "TMPDIR"),
                "holbuild-" ^ pid ^ "-" ^ token ^ "-" ^ Int.toString (valOf (Int.fromString n) + 1));
val () = Posix.FileSys.symlink {old = "/", new = planted};
val dir = OS.Path.dir (HolbuildTempPath.temporary "probe");
val () = if dir <> planted andalso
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
