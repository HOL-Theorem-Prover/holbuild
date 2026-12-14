#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../lib.sh"
tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT

real_sha256sum=$(command -v sha256sum)
mkdir -p "$tmpdir/bin"
cat > "$tmpdir/bin/sha256sum" <<SH
#!/bin/sh
echo hash >> "$tmpdir/hashes"
if [ -f "$tmpdir/replace" ]; then
  path=\$(cat "$tmpdir/replace")
  rm "$tmpdir/replace" "\$path"
  mkfifo "\$path"
fi
exec "$real_sha256sum" "\$@"
SH
chmod +x "$tmpdir/bin/sha256sum"

cat > "$tmpdir/check.sml" <<'SML'
val root = valOf (OS.Process.getEnv "HOLBUILD_ROOT");
val tmp = valOf (OS.Process.getEnv "EXPORT_HASH_TMP");
val _ = OS.FileSys.chDir root;
use "sml/holbuild-script.sml";
fun assert msg ok = if ok then () else raise Fail msg;
fun reject hash path msg =
  (ignore (hash path); raise Fail msg) handle HolbuildBuildExecBase.Error _ => ();
fun write path char =
  let val out = TextIO.openOut path
  in TextIO.output(out, CharVector.tabulate (256 * 1024, fn _ => char)); TextIO.closeOut out end;
fun calls () =
  let val input = TextIO.openIn (tmp ^ "/hashes")
      val lines = TextIO.inputAll input before TextIO.closeIn input
  in length (String.tokens (fn c => c = #"\n") lines) end;
val _ = (let
  fun check_stream size =
    let
      val text = CharVector.tabulate (size, fn i => Char.chr (i mod 256))
      fun produce feed =
        let fun chunks i = if i < size then
              let val count = Int.min (37, size - i)
              in feed (String.substring (text, i, count)); chunks (i + count) end else ()
        in chunks 0 end
    in assert "streamed and direct SHA-256 differ" (HolbuildFileUtil.sml_stream_sha256 produce = HolbuildHash.string_sha256 text) end
  val _ = List.app check_stream [0, 55, 56, 63, 64, 65, 4097]
  val path = tmp ^ "/library.sml"
  val _ = write path #"a"
  val old_time = OS.FileSys.modTime path
  val _ = OS.Process.sleep (Time.fromSeconds 2)
  val {hash, recorded} = HolbuildBuildExecRemoteClient.export_file_hash []
  val first = hash path
  val _ = assert "portable file hash differs" (first = HolbuildHash.string_sha256 (CharVector.tabulate (256 * 1024, fn _ => #"a")))
  val _ = assert "stable file was not reused" (hash path = first andalso calls () = 1)
  val _ = write path #"b"
  val _ = OS.FileSys.setTime(path, SOME old_time)
  val _ = reject hash path "a same-size rewrite with restored mtime was accepted in the same export"
  val _ = assert "same-size rewrite was not rehashed" (calls () = 2)
  val fresh = tmp ^ "/fresh.sml"
  val _ = write fresh #"c"
  val recent = hash fresh
  val _ = assert "racy file reused a hash" (hash fresh = recent andalso calls () = 4)
  val _ = assert "racy file was recorded" (not (Option.isSome (recorded fresh)))
  val _ = OS.Process.sleep (Time.fromSeconds 2)
  val _ = assert "settled file was not recorded and reused"
    (hash fresh = recent andalso Option.isSome (recorded fresh) andalso
     hash fresh = recent andalso calls () = 5)
  val _ = OS.FileSys.remove path
  val _ = write path #"d"
  val _ = OS.FileSys.setTime(path, SOME old_time)
  val _ = reject hash path "a replacement file was accepted in the same export"
  val _ = assert "replacement file was not rehashed" (calls () = 6)
  val unstable = #hash (HolbuildBuildExecRemoteClient.export_file_hash [])
  val _ = HolbuildFileUtil.write_text (tmp ^ "/replace") fresh
  val _ = reject unstable fresh "file replaced during hashing was accepted"
in print "export file hash tests passed\n" end)
handle e => (TextIO.output(TextIO.stdErr, General.exnMessage e ^ "\n");
             OS.Process.exit OS.Process.failure);
SML

# sha256sum calls count the hashes, so libcrypto is kept out.
HOLBUILD_TEST_LIBCRYPTO=libholbuild-test-no-such-crypto.so \
PATH="$tmpdir/bin:$PATH" EXPORT_HASH_TMP="$tmpdir" timeout -k 5 90 "${HOLBUILD_POLY:-poly}" \
  --gcthreads=1 --error-exit < "$tmpdir/check.sml" > "$tmpdir/check.log" 2>&1 || {
  cat "$tmpdir/check.log" >&2
  exit 1
}
require_grep 'export file hash tests passed' "$tmpdir/check.log"
