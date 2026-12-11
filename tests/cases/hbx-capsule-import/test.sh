#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/hbx.sh
source "$SCRIPT_DIR/../../lib/hbx.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir"' EXIT

source_cache=$tmpdir/source-cache
link_hol_toolchain_cache "$source_cache"

project=$tmpdir/project
mkdir -p "$project/src"
{ write_schema2_prelude; cat <<TOML
[project]
name = "capsule"
version = "1.2.3"

[build]
members = ["src"]
TOML
} > "$project/holproject.toml"
cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
val a_thm = store_thm("a_thm", ``T``, ACCEPT_TAC TRUTH);
val _ = export_theory();
SML

run_in() {
  local dir=$1 cache=$2
  shift 2
  (cd "$dir" && HOLBUILD_CACHE="$cache" "$HOLBUILD_BIN" "$@")
}

tree() { (cd "$1" && find . | LC_ALL=C sort); }

archives=$tmpdir/archives
mkdir -p "$archives"
run_in "$project" "$source_cache" build --tactic-timeout 0 ATheory > "$tmpdir/build.log" 2>&1
run_in "$project" "$source_cache" export -o "$archives/capsule.hbx" ATheory > "$tmpdir/export.log" 2>&1
run_in "$project" "$source_cache" export --closure -o "$archives/closure.hbx" ATheory >> "$tmpdir/export.log" 2>&1
run_in "$project" "$source_cache" export --sources-only -o "$archives/sources.hbx" >> "$tmpdir/export.log" 2>&1

# Archives with one extra member, built by hand: the hostile ones carry it
# inside the source snapshot, where a plain extraction would write it.
cat > "$tmpdir/make-archive.py" <<'PY'
import io
import pathlib
import sys
import tarfile

base, out, kind = sys.argv[1:]
locked = {"lockedsource": "holbuild-package/source", "lockedcache": "holbuild-cache"}
with tarfile.open(base) as src, tarfile.open(out, "w", format=tarfile.PAX_FORMAT) as dst:
    for member in src.getmembers():
        if member.name == locked.get(kind):
            member.mode = 0
        data = src.extractfile(member) if member.isfile() else None
        if kind in ("dotslash", "decoy-only"):
            member.name = ("./" if kind == "dotslash" else "decoy/") + member.name
            member.pax_headers.pop("path", None)
        dst.addfile(member, data)
    if kind in locked or kind in ("dotslash", "decoy-only"):
        sys.exit(0)
    extra = tarfile.TarInfo()
    extra.mode = 0o644
    prefix = "holbuild-package/source/"
    if kind == "dotdot":
        extra.name = prefix + "../escape.txt"
    elif kind == "absolute":
        extra.name = str(pathlib.Path(out).parent.parent / "holbuild-absolute-escape.txt")
    elif kind == "decoy":
        extra.name = "decoy/" + prefix + "decoy.txt"
    elif kind == "symlink":
        extra.name = prefix + "link"
        extra.type = tarfile.SYMTYPE
        extra.linkname = "/etc/passwd"
    elif kind == "hardlink":
        extra.name = prefix + "hard"
        extra.type = tarfile.LNKTYPE
        extra.linkname = "holbuild-package/source/holproject.toml"
    elif kind == "device":
        extra.name = prefix + "dev"
        extra.type = tarfile.CHRTYPE
        extra.devmajor, extra.devminor = 1, 3
    elif kind == "fifo":
        extra.name = prefix + "pipe"
        extra.type = tarfile.FIFOTYPE
    else:
        raise SystemExit("unknown kind " + kind)
    if extra.type == tarfile.REGTYPE:
        extra.size = 1
        dst.addfile(extra, io.BytesIO(b"x"))
    else:
        dst.addfile(extra)
PY
for kind in dotdot absolute symlink hardlink device fifo decoy decoy-only lockedsource lockedcache dotslash; do
  python3 -I "$tmpdir/make-archive.py" "$archives/capsule.hbx" "$archives/$kind.hbx" "$kind"
done
python3 -I "$tmpdir/make-archive.py" "$archives/sources.hbx" "$archives/dotslashsources.hbx" dotslash

# Import leaves the source snapshot, the working directory and the
# archive's directory as they were.
mkdir -p "$tmpdir/bin"
cat > "$tmpdir/bin/tar" <<'SH'
#!/bin/sh
echo 'unexpected tar command' >&2
exit 99
SH
chmod +x "$tmpdir/bin/tar"

import_into() {
  local name=$1 archive=$2 cache=$3
  mkdir -p "$tmpdir/work-$name"
  printf 'keep\n' > "$tmpdir/work-$name/keep"
  tree "$tmpdir/work-$name" > "$tmpdir/work-$name.before"
  tree "$archives" > "$tmpdir/archives-$name.before"
  (cd "$tmpdir/work-$name" && PATH="$tmpdir/bin:$PATH" HOLBUILD_CACHE="$cache" \
     "$HOLBUILD_BIN" import "$archive") > "$tmpdir/import-$name.log" 2>&1 || {
    cat "$tmpdir/import-$name.log" >&2
    exit 1
  }
  tree "$tmpdir/work-$name" | diff -u "$tmpdir/work-$name.before" -
  require_grep '^keep$' "$tmpdir/work-$name/keep"
  tree "$archives" | diff -u "$tmpdir/archives-$name.before" -
  require_no_grep 'unexpected tar command' "$tmpdir/import-$name.log"
}

import_cache=$tmpdir/import-cache
link_hol_toolchain_cache "$import_cache"
import_into capsule "$archives/capsule.hbx" "$import_cache"
require_grep "imported 1 cache action(s) from" "$tmpdir/import-capsule.log"

# The imported entry restores the theory offline.
rm -rf "$project/.holbuild/obj" "$project/.holbuild/checkpoints"
run_in "$project" "$import_cache" --offline build --tactic-timeout 0 ATheory > "$tmpdir/restore.log" 2>&1
require_grep "ATheory restored" "$tmpdir/restore.log"

closure_cache=$tmpdir/nested/parent/import-closure-cache
import_into closure "$archives/closure.hbx" "$closure_cache"
require_grep "imported 1 cache action(s) from" "$tmpdir/import-closure.log"
[[ -d "$closure_cache/actions" ]]

import_into decoy "$archives/decoy.hbx" "$tmpdir/import-decoy-cache"
require_grep "imported 1 cache action(s) from" "$tmpdir/import-decoy.log"
expect_failure import-decoy-only "could not read cache archive manifest" \
  env HOLBUILD_CACHE="$tmpdir/import-decoy-only-cache" \
    "$HOLBUILD_BIN" import "$archives/decoy-only.hbx"

# A capsule without a cache part imports nothing, and that is no error.
import_into sources "$archives/sources.hbx" "$tmpdir/import-sources-cache"
require_grep "imported 0 cache action(s) from" "$tmpdir/import-sources.log"

# Archives assembled with `./` member names import like the exporter's.
import_into dotslash "$archives/dotslash.hbx" "$tmpdir/import-dotslash-cache"
require_grep "imported 1 cache action(s) from" "$tmpdir/import-dotslash.log"
import_into dotslashsources "$archives/dotslashsources.hbx" "$tmpdir/import-dotslashsources-cache"
require_grep "imported 0 cache action(s) from" "$tmpdir/import-dotslashsources.log"
import_into lockedsource "$archives/lockedsource.hbx" "$tmpdir/import-lockedsource-cache"
require_grep "imported 1 cache action(s) from" "$tmpdir/import-lockedsource.log"

# Hostile members fail the import too, naming the member.
member_pattern() {
  case $1 in
    dotdot) echo 'unsafe tar member.*source/\.\./escape\.txt.*\.\.' ;;
    absolute) echo 'unsafe tar member.*/holbuild-absolute-escape\.txt.*absolute path' ;;
    symlink) echo 'unsafe tar member.*source/link.*symbolic link' ;;
    hardlink) echo 'unsafe tar member.*source/hard.*hard link' ;;
    device) echo 'unsafe tar member.*source/dev.*device' ;;
    fifo) echo 'unsafe tar member.*source/pipe.*FIFO' ;;
  esac
}
for kind in dotdot absolute symlink hardlink device fifo; do
  mkdir -p "$tmpdir/work-$kind"
  tree "$tmpdir/work-$kind" > "$tmpdir/work-$kind.before"
  tree "$archives" > "$tmpdir/archives-$kind.before"
  expect_failure "import-$kind" "$(member_pattern "$kind")" \
    env -C "$tmpdir/work-$kind" HOLBUILD_CACHE="$tmpdir/import-$kind-cache" \
      "$HOLBUILD_BIN" import "$archives/$kind.hbx"
  tree "$tmpdir/work-$kind" | diff -u "$tmpdir/work-$kind.before" -
  tree "$archives" | diff -u "$tmpdir/archives-$kind.before" -
done
require_no_file "$tmpdir/holbuild-absolute-escape.txt"

# A directory without owner access must not outlive the failure: the cache
# part unreadable fails the import, and the staging tree is still removed.
mkdir -p "$tmpdir/work-lockedcache"
tree "$tmpdir/work-lockedcache" > "$tmpdir/work-lockedcache.before"
tree "$archives" > "$tmpdir/archives-lockedcache.before"
expect_failure import-lockedcache "could not read cache archive manifest" \
  env -C "$tmpdir/work-lockedcache" HOLBUILD_CACHE="$tmpdir/import-lockedcache-cache" \
    "$HOLBUILD_BIN" import "$archives/lockedcache.hbx"
tree "$tmpdir/work-lockedcache" | diff -u "$tmpdir/work-lockedcache.before" -
tree "$archives" | diff -u "$tmpdir/archives-lockedcache.before" -
[[ -z $(find "$tmpdir/import-lockedcache-cache/tmp" -mindepth 1 -print -quit) ]]

echo "hbx-capsule-import ok"
