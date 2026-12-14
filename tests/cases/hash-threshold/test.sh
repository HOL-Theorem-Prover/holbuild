#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT

python3 - "$tmpdir" <<'PY'
import pathlib
import sys

tmp = pathlib.Path(sys.argv[1])
sizes = [0, 1, 17, 55, 56, 63, 64, 119, 120, 4096, 5120, 65535, 65536, 196607, 196608, 307200, 1048576, 1048577, 3145731]
for size in sizes:
    data = bytes((i * 37 + size) % 256 for i in range(size))
    (tmp / f"blob-{size}.bin").write_bytes(data)
PY

cat > "$tmpdir/hash-threshold-test.sml" <<'SML'
val root =
  case OS.Process.getEnv "HOLBUILD_ROOT" of
      SOME path => path
    | NONE => raise Fail "HOLBUILD_ROOT not set";
val tmp =
  case OS.Process.getEnv "HASH_THRESHOLD_TEST_TMP" of
      SOME path => path
    | NONE => raise Fail "HASH_THRESHOLD_TEST_TMP not set";

val _ = OS.FileSys.chDir root;
use "sml/holbuild-script.sml";
fun read_binary path =
  let val input = BinIO.openIn path
  in Byte.bytesToString (BinIO.inputAll input) before BinIO.closeIn input end;

fun fail message = (TextIO.output (TextIO.stdErr, message ^ "\n");
                    OS.Process.exit OS.Process.failure)
fun assert message condition = if condition then () else fail message
fun join (a, b) = OS.Path.concat(a, b)

fun command_hash tool path =
  let
    val out = OS.FileSys.tmpName ()
    val command = tool ^ " " ^ HolbuildHash.quote path ^ " > " ^ HolbuildHash.quote out
    val status = OS.Process.system command
    val text = if OS.Process.isSuccess status then HolbuildHash.read_all out
               else fail (tool ^ " failed for " ^ path)
    val _ = OS.FileSys.remove out
  in
    case HolbuildHash.first_token text of
        SOME hash => String.map Char.toLower hash
      | NONE => fail (tool ^ " produced no hash for " ^ path)
  end
  handle e => (raise e)

(* libcrypto hashes unless the test names a library that doesn't exist. *)
val expect_libcrypto = not (isSome (OS.Process.getEnv "HOLBUILD_TEST_LIBCRYPTO"))
val _ = assert ("libcrypto in use should be " ^ Bool.toString expect_libcrypto)
          (HolbuildHash.uses_libcrypto () = expect_libcrypto)

fun check_size size =
  let
    val path = join(tmp, "blob-" ^ Int.toString size ^ ".bin")
    val sha1 = command_hash "sha1sum" path
    val sha256 = command_hash "sha256sum" path
    val text = read_binary path
  in
    assert ("HOL .dat sha1 mismatch at " ^ Int.toString size) (HolbuildBuildExecCheckpointStorage.hol_dat_hash path = sha1);
    assert ("sha256 mismatch at " ^ Int.toString size) (HolbuildHash.file_sha256 path = sha256);
    assert ("string sha256 mismatch at " ^ Int.toString size) (HolbuildHash.string_sha256 text = sha256)
  end

val sizes = [0, 1, 17, 55, 56, 63, 64, 119, 120, 4096, 5120, 65535, 65536, 196607, 196608, 307200, 1048576, 1048577, 3145731]
val _ = List.app check_size sizes

(* Prefix hashes, as checkpoint keys use them, equal hashing each prefix
   whole: ascending (padding boundaries, chunk boundaries, repeats) and
   out of order. *)
val prefix_path = join(tmp, "blob-3145731.bin")
val prefix_text = read_binary prefix_path
fun prefix_hash position = HolbuildHash.string_sha256 (String.substring (prefix_text, 0, position))
fun check_prefixes positions =
  assert ("prefix sha256 mismatch at " ^ String.concatWith "," (map Int.toString positions))
    (HolbuildHash.prefix_sha256s prefix_text positions = map prefix_hash positions)
val _ = check_prefixes []
val _ = check_prefixes [0, 1, 55, 56, 63, 64, 64, 65, 119, 120, 128, 1048575, 1048576,
                        1048577, 2097215, 3145730, 3145731]
val _ = check_prefixes [3145731, 70, 64, 63, 0, 2000000, 1999999, 2000064]

fun check_file_parts (split, stop) =
  assert ("file range sha256 mismatch at " ^ Int.toString split ^ "," ^ Int.toString stop)
    (HolbuildHash.file_prefix_parts_sha256 prefix_path split stop =
     (prefix_hash split, HolbuildHash.string_sha256 (String.substring (prefix_text, split, stop - split))))
val _ = List.app check_file_parts [(0, 0), (0, 64), (64, 64), (1048577, 2097154), (1048576, 3145731)]
val _ = assert "short file range should fail"
  ((ignore (HolbuildHash.file_prefix_parts_sha256 prefix_path 1048576 3145732); false) handle Subscript => true)

val small_path = join(tmp, "blob-5120.bin")
val threshold_minus_one = join(tmp, "blob-65535.bin")
val threshold = join(tmp, "blob-65536.bin")
val benchmark_path = join(tmp, "blob-307200.bin")

val _ = assert "5 KB file should use small-file path" (not (HolbuildHash.large_file small_path))
val _ = assert "threshold - 1 should use small-file path" (not (HolbuildHash.large_file threshold_minus_one))
val _ = assert "threshold should use large-file path" (HolbuildHash.large_file threshold)
val _ = assert "300 KB file should use large-file path" (HolbuildHash.large_file benchmark_path)

val _ = print "hash threshold and corpus tests passed\n"
SML

no_libcrypto=libholbuild-test-no-such-crypto.so

run_corpus() {
  HASH_THRESHOLD_TEST_TMP="$tmpdir" "${HOLBUILD_POLY:-poly}" < "$tmpdir/hash-threshold-test.sml" > "$tmpdir/$1.log" 2>&1 || {
    cat "$tmpdir/$1.log" >&2
    exit 1
  }
  grep -q "hash threshold and corpus tests passed" "$tmpdir/$1.log"
}

run_corpus hash-threshold-libcrypto
HOLBUILD_TEST_LIBCRYPTO=$no_libcrypto run_corpus hash-threshold-fallback

shimdir="$tmpdir/shim"
mkdir -p "$shimdir"
cat > "$shimdir/sha256sum" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$1" >> "$HASH_THRESHOLD_SHA256_LOG"
printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  %s\n' "$1"
SH
chmod +x "$shimdir/sha256sum"

cat > "$tmpdir/hash-path-selection.sml" <<'SML'
val root =
  case OS.Process.getEnv "HOLBUILD_ROOT" of
      SOME path => path
    | NONE => raise Fail "HOLBUILD_ROOT not set";
val tmp =
  case OS.Process.getEnv "HASH_THRESHOLD_TEST_TMP" of
      SOME path => path
    | NONE => raise Fail "HASH_THRESHOLD_TEST_TMP not set";

val _ = OS.FileSys.chDir root;
use "sml/holbuild-script.sml";
fun read_binary path =
  let val input = BinIO.openIn path
  in Byte.bytesToString (BinIO.inputAll input) before BinIO.closeIn input end;

fun fail message = (TextIO.output (TextIO.stdErr, message ^ "\n");
                    OS.Process.exit OS.Process.failure)
fun assert message condition = if condition then () else fail message
fun join (a, b) = OS.Path.concat(a, b)

val small = join(tmp, "blob-5120.bin")
val large = join(tmp, "blob-307200.bin")
val sentinel = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
val small_hash = HolbuildHash.file_sha256 small
val large_hash = HolbuildHash.file_sha256 large
val batch_hashes = HolbuildHash.files_sha256 [small, large]
val large_text_hash = HolbuildHash.string_sha256 (read_binary large)

val _ = assert "5 KB SHA256 unexpectedly used external path" (small_hash <> sentinel)
val _ =
  if HolbuildHash.uses_libcrypto () then
    assert "libcrypto hashing used sha256sum"
      (List.all (fn hash => hash <> sentinel) (large_hash :: large_text_hash :: batch_hashes))
  else assert "300 KB SHA256 did not use external path" (large_hash = sentinel)
val _ = print "hash path selection test passed\n"
SML

run_path_selection() {
  : > "$tmpdir/sha256-path.log"
  PATH="$shimdir:$PATH" HASH_THRESHOLD_TEST_TMP="$tmpdir" HASH_THRESHOLD_SHA256_LOG="$tmpdir/sha256-path.log" \
    "${HOLBUILD_POLY:-poly}" < "$tmpdir/hash-path-selection.sml" > "$tmpdir/$1.log" 2>&1 || {
      cat "$tmpdir/$1.log" >&2
      exit 1
    }
  grep -q "hash path selection test passed" "$tmpdir/$1.log"
}

# With libcrypto nothing starts sha256sum.
run_path_selection hash-path-selection-libcrypto
if [[ -s "$tmpdir/sha256-path.log" ]]; then
  echo "libcrypto hashing started sha256sum:" >&2
  cat "$tmpdir/sha256-path.log" >&2
  exit 1
fi

HOLBUILD_TEST_LIBCRYPTO=$no_libcrypto run_path_selection hash-path-selection-fallback
if grep -q "blob-5120.bin" "$tmpdir/sha256-path.log"; then
  echo "5 KB file unexpectedly called sha256sum" >&2
  exit 1
fi
require_grep "blob-307200.bin" "$tmpdir/sha256-path.log"
