#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT

mkdir -p "$tmpdir/files"
python3 - "$tmpdir/files" <<'PY'
import pathlib
import sys

files = pathlib.Path(sys.argv[1])
# More files than one sha256sum chunk, plus names sha256sum escapes in its output.
for i in range(300):
    (files / f"f{i:03}.sml").write_bytes(bytes((j * 31 + i) % 256 for j in range(i * 7)))
(files / "with space.sml").write_text("space\n")
(files / "back\\slash.sml").write_text("backslash\n")
(files / "new\nline.sml").write_text("newline\n")
PY

cat > "$tmpdir/batch-file-hash.sml" <<'SML'
val root =
  case OS.Process.getEnv "HOLBUILD_ROOT" of
      SOME path => path
    | NONE => raise Fail "HOLBUILD_ROOT not set";
val dir =
  case OS.Process.getEnv "BATCH_FILE_HASH_DIR" of
      SOME path => path
    | NONE => raise Fail "BATCH_FILE_HASH_DIR not set";

val _ = OS.FileSys.chDir root;
use "sml/holbuild-script.sml";
fun read_binary path =
  let val input = BinIO.openIn path
  in Byte.bytesToString (BinIO.inputAll input) before BinIO.closeIn input end;

fun fail message = (TextIO.output (TextIO.stdErr, message ^ "\n");
                    OS.Process.exit OS.Process.failure)

fun list_files () =
  let
    val stream = OS.FileSys.openDir dir
    fun loop acc =
      case OS.FileSys.readDir stream of
          NONE => rev acc before OS.FileSys.closeDir stream
        | SOME name => loop (OS.Path.concat(dir, name) :: acc)
  in loop [] end

val paths = list_files ()
val _ = if HolbuildHash.files_sha256 [] = [] then ()
        else fail "empty external batch did not return empty digests"
val batched = HolbuildHash.files_sha256 paths
val expected =
  case OS.Process.getEnv "BATCH_FILE_HASH_EXPECT" of
      SOME digest => map (fn _ => digest) paths
    | NONE => map (fn path => HolbuildSha256.string_hex (read_binary path)) paths
val _ = if length paths < 300 then fail "expected at least 300 files" else ()
val _ =
  if not (HolbuildHash.uses_libcrypto ()) then ()
  else if HolbuildHash.all_files_sha256 paths <> SOME expected then
    fail "all_files_sha256 did not give every file's digest"
  else if isSome (HolbuildHash.all_files_sha256 (paths @ [OS.Path.concat(dir, "missing")])) then
    fail "all_files_sha256 gave digests for a batch with a missing file"
  else ()
val _ =
  ListPair.appEq
    (fn (path, (b, e)) => if b = e then () else fail ("digest mismatch for " ^ path ^ ": " ^ b ^ " vs " ^ e))
    (paths, ListPair.zipEq (batched, expected))
(* The raw .dat digests used in theory module names. *)
val _ =
  ListPair.appEq
    (fn (path, (b, e)) => if b = e then () else fail ("sha1 mismatch for " ^ path ^ ": " ^ b ^ " vs " ^ e))
    (paths, ListPair.zipEq (HolbuildHash.files_sha1 HolbuildBuildExecCheckpointStorage.hol_file_sha1 paths,
                            map (fn path => SHA1_ML.sha1_file {filename = path}) paths))
val _ = print "batch file hash test passed\n"
SML

run_check() {
  BATCH_FILE_HASH_DIR="$tmpdir/files" "${HOLBUILD_POLY:-poly}" < "$tmpdir/batch-file-hash.sml" > "$tmpdir/$1.log" 2>&1 || {
    cat "$tmpdir/$1.log" >&2
    exit 1
  }
  require_grep "batch file hash test passed" "$tmpdir/$1.log"
}

no_libcrypto=libholbuild-test-no-such-crypto.so
run_check libcrypto
HOLBUILD_TEST_LIBCRYPTO=$no_libcrypto run_check with-sha256sum

# A sha256sum that reports a fixed digest per argument, escaping names the way
# GNU sha256sum does, shows that the batch output is used and kept in order.
sentinel=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
fakedir="$tmpdir/fake"
mkdir -p "$fakedir"
cat > "$fakedir/sha256sum" <<SH
#!/usr/bin/env bash
[ "\$1" = "--" ] && shift
for f in "\$@"; do
  case "\$f" in
    *\\*|*\$'\n'*) printf '\\%s  %s\n' $sentinel "\${f//\$'\n'/\\n}" ;;
    *) printf '%s  %s\n' $sentinel "\$f" ;;
  esac
done
SH
chmod +x "$fakedir/sha256sum"
HOLBUILD_TEST_LIBCRYPTO=$no_libcrypto PATH="$fakedir:$PATH" BATCH_FILE_HASH_EXPECT=$sentinel \
  run_check fake-sha256sum
# With libcrypto the batch never reaches sha256sum, so the digests are real.
PATH="$fakedir:$PATH" run_check libcrypto-ignores-sha256sum

# Without a working sha256sum every chunk falls back to hashing file by file.
shimdir="$tmpdir/shim"
mkdir -p "$shimdir"
printf '#!/bin/sh\nexit 1\n' > "$shimdir/sha256sum"
chmod +x "$shimdir/sha256sum"
HOLBUILD_TEST_LIBCRYPTO=$no_libcrypto PATH="$shimdir:$PATH" run_check failing-sha256sum
