#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/hbx.sh
source "$SCRIPT_DIR/../../lib/hbx.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT

project=$tmpdir/project
source_cache=$tmpdir/source-cache
archives=$tmpdir/archives
link_hol_toolchain_cache "$source_cache"
write_hbx_project "$project" hbximport
mkdir "$archives"
(cd "$project" && HOLBUILD_CACHE="$source_cache" "$HOLBUILD_BIN" \
  export --build --closure -o "$archives/closure.hbx" ATheory) > "$tmpdir/export.log" 2>&1

cat > "$tmpdir/make-archive.py" <<'PY'
import io
from pathlib import Path
import sys
import tarfile

base, out, kind = sys.argv[1:]
with tarfile.open(base) as src, tarfile.open(out, "w", format=tarfile.PAX_FORMAT) as dst:
    for member in src.getmembers():
        if kind == "lockedcache" and member.name == "holbuild-cache":
            member.mode = 0
        if kind == "dotslash":
            member.name = "./" + member.name
            member.pax_headers.pop("path", None)
        dst.addfile(member, src.extractfile(member) if member.isfile() else None)
    if kind == "lockedcache":
        sys.exit(0)

    extra = tarfile.TarInfo()
    extra.mode = 0o644
    if kind == "dotslash":
        extra.name = "holbuild-package/source/note.txt"
    elif kind == "dotdot":
        extra.name = "holbuild-cache/../escape.txt"
    elif kind == "absolute":
        extra.name = str(Path(out).parent.parent / "escape.txt")
    elif kind == "symlink":
        extra.name = "holbuild-package/source/link"
        extra.type = tarfile.SYMTYPE
        extra.linkname = "manifest"
    elif kind == "hardlink":
        extra.name = "holbuild-cache/hard"
        extra.type = tarfile.LNKTYPE
        extra.linkname = "holbuild-cache/manifest"
    elif kind == "device":
        extra.name = "holbuild-cache/dev"
        extra.type = tarfile.CHRTYPE
        extra.devmajor, extra.devminor = 1, 3
    elif kind == "fifo":
        extra.name = "holbuild-cache/pipe"
        extra.type = tarfile.FIFOTYPE
    else:
        raise SystemExit("unknown kind " + kind)
    if extra.isfile():
        extra.size = 1
        dst.addfile(extra, io.BytesIO(b"x"))
    else:
        dst.addfile(extra)
PY

for kind in dotslash lockedcache dotdot absolute symlink hardlink device fifo; do
  python3 -I "$tmpdir/make-archive.py" "$archives/closure.hbx" "$archives/$kind.hbx" "$kind"
done

HOLBUILD_CACHE="$tmpdir/dotslash-cache" "$HOLBUILD_BIN" import "$archives/dotslash.hbx" > "$tmpdir/dotslash.log" 2>&1
require_grep "imported 1 cache action(s) from" "$tmpdir/dotslash.log"

mkdir "$tmpdir/holbuild-package"
printf 'holbuild-hbx-capsule-v1\n' > "$tmpdir/holbuild-package/manifest"
tar -cf "$archives/source-only.hbx" -C "$tmpdir" holbuild-package
readonly_cache=$tmpdir/source-only-cache
mkdir -p "$readonly_cache/tmp"
chmod 0555 "$readonly_cache/tmp"
expect_failure source-only 'archive has no cache payload' \
  env HOLBUILD_CACHE="$readonly_cache" "$HOLBUILD_BIN" import "$archives/source-only.hbx"
expect_failure staging-unavailable 'could not create staging directory' \
  env HOLBUILD_CACHE="$readonly_cache" "$HOLBUILD_BIN" import "$archives/closure.hbx"

member_pattern() {
  case $1 in
    lockedcache) echo 'could not read cache archive manifest' ;;
    dotdot) echo 'unsafe tar member.*holbuild-cache/\.\./escape\.txt.*\.\.' ;;
    absolute) echo 'unsafe tar member.*/escape\.txt.*absolute path' ;;
    symlink) echo 'unsafe tar member.*holbuild-package/source/link.*symbolic link' ;;
    hardlink) echo 'unsafe tar member.*holbuild-cache/hard.*hard link' ;;
    device) echo 'unsafe tar member.*holbuild-cache/dev.*device' ;;
    fifo) echo 'unsafe tar member.*holbuild-cache/pipe.*FIFO' ;;
  esac
}

mkdir "$tmpdir/work"
ls -A "$archives" > "$tmpdir/archives-before"
for kind in lockedcache dotdot absolute symlink hardlink device fifo; do
  cache=$tmpdir/$kind-cache
  expect_failure "import-$kind" "$(member_pattern "$kind")" \
    env -C "$tmpdir/work" HOLBUILD_CACHE="$cache" "$HOLBUILD_BIN" import "$archives/$kind.hbx"
  if [[ -n $(find "$cache/tmp" -mindepth 1 -print -quit) ]]; then
    echo "$kind import left staging files" >&2
    exit 1
  fi
done
[[ -z $(ls -A "$tmpdir/work") ]]
ls -A "$archives" | diff -u "$tmpdir/archives-before" -
require_no_file "$tmpdir/escape.txt"
