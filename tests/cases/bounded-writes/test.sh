#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# Linux sizes the page-cache folio of a buffered write by the write's length,
# so no single write(2) or pwrite64(2) of a file may exceed 64 KiB: multi-MiB
# text through the whole-text writers, a multi-MiB cache blob restored by
# fetch_blob, a decoded zstd blob of 1 MiB frames, and plain/zstd fixture PUTs.
if [[ $(uname -s) != Linux ]]; then
  echo 'SKIP bounded-writes (traces Linux write sizes with strace)'
  exit 0
fi
command -v strace > /dev/null || { echo "strace is required" >&2; exit 1; }

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
mkdir -p "$tmpdir"/out/{file-util,remote-cache,blob,zstd} "$tmpdir/cache"

check_writes() {
  python3 - "$tmpdir/out" "$@" <<'PY'
import re
import sys

out, log, *groups = sys.argv[1:]
call = re.compile(r'^(?:\d+\s+)?(write|pwrite64)\(\d+<([^>]*)>, ""\.*, (\d+)')
largest = {}
written = {}
with open(log) as trace:
    for line in trace:
        match = call.match(line)
        if not match or not match.group(2).startswith(out + "/"):
            continue
        group = match.group(2)[len(out) + 1:].split("/")[0]
        size = int(match.group(3))
        largest[group] = max(largest.get(group, 0), size)
        written[group] = written.get(group, 0) + size
failed = False
for group in groups:
    if written.get(group, 0) < 3 << 20:
        print(f"{group}: traced only {written.get(group, 0)} bytes of writes", file=sys.stderr)
        failed = True
    elif largest[group] > 65536:
        print(f"{group}: a write of {largest[group]} bytes", file=sys.stderr)
        failed = True
sys.exit(1 if failed else 0)
PY
}

strace -f -qq -s 0 -y -e trace=write,pwrite64 -o "$tmpdir/fixture-strace.log" \
  python3 - "$SCRIPT_DIR/../../fixtures" "$tmpdir" <<'PY'
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from http.client import HTTPConnection
import os
import pathlib
import subprocess
import sys
import time

fixtures, out = map(pathlib.Path, sys.argv[1:3])
sys.path.insert(0, str(fixtures))
from zstd_frames import zstd_encode  # noqa: E402

data = os.urandom((3 << 20) + 17)
(out / "blob").write_bytes(data)
compressed = zstd_encode(data)
(out / "blob.zst").write_bytes(compressed)


def wait_for(path: pathlib.Path) -> None:
    deadline = time.monotonic() + 10
    while not path.is_file() or not path.stat().st_size:
        assert time.monotonic() < deadline, f"timed out waiting for {path}"
        time.sleep(0.01)


def check_put(name: str, payload: bytes, *, encoded: bool) -> None:
    state = out / name
    state.mkdir()
    port_file = state / "port"
    control = state / "control"
    control.mkdir()
    with subprocess.Popen([
        sys.executable, str(fixtures / "remote_cache_server.py"),
        str(out / "out" / name), str(port_file), str(state / "requests"), str(control),
    ]) as server:
        try:
            wait_for(port_file)
            port = int(port_file.read_text())

            def request(method: str, status: int, body: bytes | None = None,
                        *, zstd: bool = False) -> bytes:
                headers = {"Content-Encoding": "zstd"} if zstd else {}
                with closing(HTTPConnection("127.0.0.1", port, timeout=10)) as conn:
                    conn.request(method, "/cas/object", body, headers)
                    response = conn.getresponse()
                    assert response.status == status, response.status
                    return response.read()

            previous = b"old object"
            request("PUT", 201, previous)
            (control / "cas-put-enable").touch()
            release = control / "cas-put-release"
            with ThreadPoolExecutor(max_workers=1) as executor:
                put = executor.submit(request, "PUT", 201, payload, zstd=encoded)
                try:
                    wait_for(control / "cas-put-count")
                    assert request("GET", 200) == previous
                finally:
                    release.touch()
                while not put.done():
                    assert request("GET", 200) in (previous, data)
                assert put.result() == b""
            assert request("GET", 200) == data
        finally:
            server.terminate()


check_put("fixture-plain", data, encoded=False)
check_put("fixture-zstd", compressed, encoded=True)
PY
check_writes "$tmpdir/fixture-strace.log" fixture-plain fixture-zstd

cat > "$tmpdir/bounded-writes.sml" <<'SML'
val root = valOf (OS.Process.getEnv "HOLBUILD_ROOT");
val dir = valOf (OS.Process.getEnv "BOUNDED_WRITES_DIR");
val _ = OS.FileSys.chDir root;
use "sml/holbuild-script.sml";

fun path name = OS.Path.concat (dir, name)
fun fail message = (TextIO.output (TextIO.stdErr, message ^ "\n");
                    OS.Process.exit OS.Process.failure)

val text = CharVector.tabulate (3 * 1048576 + 17, fn i => Char.chr (97 + i mod 26))
val _ = HolbuildBuildExecBase.write_text (path "out/build-exec/file") text
val _ =
  let val output = path "out/file-util/file"
  in
    HolbuildFileUtil.write_text_atomic output text;
    if HolbuildFileUtil.read_text output = text then ()
    else fail "shared atomic writer or chunked reader changed the text"
  end
val _ = HolbuildRemoteCache.write_text (path "out/remote-cache/file") text
val _ = List.app (fn name =>
          if HolbuildBuildExecBase.read_text (path ("out/" ^ name ^ "/file")) = text then ()
          else fail (name ^ " wrote different text"))
        ["build-exec", "remote-cache"]

(* Without libcrypto, fetch_blob links a blob this size instead of copying it. *)
val _ = if HolbuildHash.uses_libcrypto () then ()
        else (print "SKIP bounded-writes (fetch_blob copies blobs only with libcrypto)\n";
              OS.Process.exit OS.Process.success)
val cache = HolbuildFSCacheBackend.filesystem (path "cache")
val _ = HolbuildFSCacheBackend.ensure_layout cache
val hash = HolbuildHash.file_sha256 (path "blob")
val _ =
  case HolbuildFSCacheBackend.publish_blob cache {hash = hash, src = path "blob"} of
      HolbuildCacheBackend.Published => ()
    | _ => fail "could not publish the blob"
val _ =
  case HolbuildFSCacheBackend.fetch_blob cache {hash = hash, dst = path "out/blob/fetched"} of
      HolbuildCacheBackend.Hit => ()
    | _ => fail "could not fetch the blob"

val _ = HolbuildZstd.decode_file {src = path "blob.zst", dst = path "out/zstd/decoded", threads = 2}

val _ = List.app (fn name =>
          if HolbuildHash.read_binary_all (path name) = HolbuildHash.read_binary_all (path "blob") then ()
          else fail (name ^ " differs from the blob"))
        ["out/blob/fetched", "out/zstd/decoded"]
val _ = print "bounded writes wrote\n"
SML

BOUNDED_WRITES_DIR="$tmpdir" strace -f -qq -s 0 -y -e trace=write,pwrite64 -o "$tmpdir/strace.log" \
  "${HOLBUILD_POLY:-poly}" < "$tmpdir/bounded-writes.sml" > "$tmpdir/check.log" 2>&1 || {
  cat "$tmpdir/check.log" >&2
  exit 1
}
if grep -q "^SKIP" "$tmpdir/check.log"; then
  grep "^SKIP" "$tmpdir/check.log"
  exit 0
fi
require_grep "bounded writes wrote" "$tmpdir/check.log"

check_writes "$tmpdir/strace.log" build-exec file-util remote-cache blob zstd
