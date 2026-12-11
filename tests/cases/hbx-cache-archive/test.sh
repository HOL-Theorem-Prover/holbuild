#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
source "$SCRIPT_DIR/../../lib/hbx.sh"

tmpdir=$(make_temp_dir)
cleanup() { rm -rf "$tmpdir"; }
trap cleanup EXIT

source_cache=$tmpdir/source-cache
import_cache=$tmpdir/import-cache
link_hol_toolchain_cache "$source_cache"
link_hol_toolchain_cache "$import_cache"

dep_repo=$tmpdir/dep-repo
mkdir -p "$dep_repo/src"
cat > "$dep_repo/holproject.toml" <<TOML
[holbuild]
schema = 2
minimum_version = "0.10.0"

[dependencies.hol]
git = "https://github.com/HOL-Theorem-Prover/HOL.git"
rev = "$(holbuild_pinned_hol_rev)"

[project]
name = "dep"

[build]
members = ["src"]
TOML
cat > "$dep_repo/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "B";
val b_thm = store_thm("b_thm", ``T``, ACCEPT_TAC TRUTH);
val _ = export_theory();
SML
dep_rev=$(init_git_repo "$dep_repo")
dep_url="https://example.invalid/dep.git"
dep_secret=sentinel-secret-7f3a
dep_git="https://user:$dep_secret@${dep_url#https://}"
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$dep_repo.insteadOf" GIT_CONFIG_VALUE_0="$dep_git"

project=$tmpdir/project
mkdir -p "$project/src"
cat > "$project/holproject.toml" <<TOML
[holbuild]
schema = 2
minimum_version = "0.10.0"

[dependencies.hol]
git = "https://github.com/HOL-Theorem-Prover/HOL.git"
rev = "$(holbuild_pinned_hol_rev)"

[dependencies.dep]
git = "$dep_git"
rev = "$dep_rev"

[project]
name = "hbxarchive"
version = "1.2.3"

[build]
members = ["src"]
TOML
cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
open BTheory;
val _ = new_theory "A";
val a_thm = store_thm("a_thm", ``T``, ACCEPT_TAC TRUTH);
val _ = export_theory();
SML

unbuilt_archive=$tmpdir/unbuilt.hbx
expect_failure unbuilt-closure 'target BTheory is not built in the cache' \
  env -C "$project" HOLBUILD_CACHE="$source_cache" "$HOLBUILD_BIN" \
    export --closure -o "$unbuilt_archive" ATheory
require_no_file "$unbuilt_archive"

build_log=$tmpdir/build.log
(cd "$project" && HOLBUILD_CACHE="$source_cache" "$HOLBUILD_BIN" build --tactic-timeout 0 ATheory) > "$build_log" 2>&1
require_grep "BTheory built" "$build_log"
require_grep "ATheory built" "$build_log"

archive=$tmpdir/a.hbx
metadata=$tmpdir/a.hbx.json
export_log=$tmpdir/export.log
(cd "$project" && HOLBUILD_CACHE="$source_cache" "$HOLBUILD_BIN" export --closure -o "$archive" --metadata-out "$metadata" ATheory) > "$export_log" 2>&1
require_file "$archive"
require_file "$metadata"
require_grep "exported 2 cache action" "$export_log"
python3 - "$metadata" "$archive" "$(sha256sum "$archive" | awk '{print $1}')" "$(holbuild_pinned_hol_rev)" "$dep_url" "$dep_rev" <<'PY'
import json
import os
import sys

metadata_path, archive_path, sha256, hol_rev, dep_url, dep_rev = sys.argv[1:]
with open(metadata_path, encoding="utf-8") as f:
    metadata = json.load(f)
assert metadata["format"] == "holbuild-hbx-metadata-v1"
assert metadata["archive_format"] == "holbuild-hbx-v2"
assert metadata["archive"] == os.path.basename(archive_path)
assert metadata["sha256"] == sha256
assert metadata["size"] == os.path.getsize(archive_path)
assert metadata["targets"] == ["ATheory"]
assert metadata["action_count"] == 2
assert metadata["name"] == "hbxarchive"
assert metadata["version"] == "1.2.3"
assert len(metadata["toolchain_key"]) == 64
assert "capsule_format" not in metadata
assert {"name": "dep", "git": dep_url, "rev": dep_rev} in metadata["dependencies"]
assert metadata["hol_repo"] == "https://github.com/HOL-Theorem-Prover/HOL.git"
assert metadata["hol_rev"] == hol_rev
assert metadata["created_at"].endswith("Z")
PY

build_archive=$tmpdir/build.hbx
build_export_log=$tmpdir/export-build.log
(cd "$project" && HOLBUILD_CACHE="$source_cache" "$HOLBUILD_BIN" export --build -o "$build_archive" ATheory) > "$build_export_log" 2>&1
require_file "$build_archive"
require_grep "exported 2 cache action" "$build_export_log"
tar -tf "$build_archive" > "$tmpdir/build-archive.list"
require_grep '^holbuild-cache/deps/dep-' "$tmpdir/build-archive.list"
require_no_grep '^holbuild-package' "$tmpdir/build-archive.list"

expect_failure retired-option 'unknown export option: --sources-only' \
  env -C "$project" HOLBUILD_CACHE="$source_cache" "$HOLBUILD_BIN" \
    export --sources-only -o "$tmpdir/retired.hbx"
require_no_file "$tmpdir/retired.hbx"

tar -tf "$archive" > "$tmpdir/archive.list"
require_grep '^holbuild-cache/project/manifest$' "$tmpdir/archive.list"
require_grep '^holbuild-cache/deps/dep-' "$tmpdir/archive.list"
require_grep '^holbuild-cache/actions/.*/manifest$' "$tmpdir/archive.list"
require_no_grep '^holbuild-package' "$tmpdir/archive.list"

tar -xOf "$archive" holbuild-cache/manifest > "$tmpdir/archive.manifest"
require_no_grep "$dep_secret" "$metadata"
require_no_grep "$dep_secret" "$tmpdir/archive.manifest"
require_grep '^holbuild-hbx-v2$' "$tmpdir/archive.manifest"
require_grep '^holbuild_version=' "$tmpdir/archive.manifest"
require_grep '^created_at=' "$tmpdir/archive.manifest"
require_grep '^hol_repo=https://github.com/HOL-Theorem-Prover/HOL.git$' "$tmpdir/archive.manifest"
require_grep "^hol_rev=$(holbuild_pinned_hol_rev)$" "$tmpdir/archive.manifest"
require_grep '^target ATheory$' "$tmpdir/archive.manifest"

import_log=$tmpdir/import.log
HOLBUILD_CACHE="$import_cache" "$HOLBUILD_BIN" import "$archive" > "$import_log" 2>&1
require_grep "imported 2 cache action" "$import_log"
# Two new manifests at 1 MiB each, plus their blobs.
journal=$(cat "$import_cache/locks/gc-growth.journal")
[[ $journal =~ ^[0-9]+$ ]] && (( journal > 2097152 )) ||
  { echo "import did not record its cache growth: '$journal'" >&2; exit 1; }

# Same-output archives can carry different successfully checked timeout contracts.
timeout_cache=$tmpdir/timeout-cache
strong_archive=$tmpdir/strong.hbx
mkdir "$tmpdir/strong-archive"
tar -xf "$archive" -C "$tmpdir/strong-archive"
find "$tmpdir/strong-archive/holbuild-cache/actions" -name manifest -exec \
  sed -i 's/^proof-timeout=none$/proof-timeout=2.5/' {} +
tar -cf "$strong_archive" -C "$tmpdir/strong-archive" holbuild-cache

mkdir "$tmpdir/missing-timeout"
tar -xf "$archive" -C "$tmpdir/missing-timeout"
find "$tmpdir/missing-timeout/holbuild-cache/actions" -name manifest -exec \
  sed -i '/^proof-timeout=/d' {} +
missing_timeout_archive=$tmpdir/missing-timeout.hbx
tar -cf "$missing_timeout_archive" -C "$tmpdir/missing-timeout" holbuild-cache
expect_failure missing-timeout 'cache manifest missing proof-timeout' \
  env HOLBUILD_CACHE="$tmpdir/missing-timeout-cache" "$HOLBUILD_BIN" import "$missing_timeout_archive"

assert_strong_timeout() {
  local cache=$1
  python3 - "$cache" <<'PYTHON'
from pathlib import Path
import sys
manifests = list((Path(sys.argv[1]) / "actions").glob("*/manifest"))
assert len(manifests) == 2, manifests
for manifest in manifests:
    assert "proof-timeout=2.5\n" in manifest.read_text(), manifest
PYTHON
}

HOLBUILD_CACHE="$timeout_cache" "$HOLBUILD_BIN" import "$archive" > "$tmpdir/weak-import.log" 2>&1
HOLBUILD_CACHE="$timeout_cache" "$HOLBUILD_BIN" import "$strong_archive" > "$tmpdir/strengthen-import.log" 2>&1
assert_strong_timeout "$timeout_cache"
HOLBUILD_CACHE="$timeout_cache" "$HOLBUILD_BIN" import "$archive" > "$tmpdir/keep-strong-import.log" 2>&1
HOLBUILD_CACHE="$timeout_cache" "$HOLBUILD_BIN" import "$strong_archive" > "$tmpdir/reimport.log" 2>&1
assert_strong_timeout "$timeout_cache"

# Concurrent importers must not lose the stronger contract to a weaker writer.
concurrent_cache=$tmpdir/concurrent-cache
import_pids=()
for iteration in 1 2 3 4; do
  for input in "$archive" "$strong_archive"; do
    HOLBUILD_CACHE="$concurrent_cache" "$HOLBUILD_BIN" import "$input" \
      > "$tmpdir/concurrent-$iteration-$(basename "$input").log" 2>&1 &
    import_pids+=("$!")
  done
done
for pid in "${import_pids[@]}"; do
  wait "$pid"
done
assert_strong_timeout "$concurrent_cache"

bad_key=$(awk '$1 == "action" { key = $2 } END { print key }' "$tmpdir/archive.manifest")
bad_cache=$tmpdir/bad-cache
bad_archive=$tmpdir/missing-action.hbx
rm "$tmpdir/strong-archive/holbuild-cache/actions/$bad_key/manifest"
tar -cf "$bad_archive" -C "$tmpdir/strong-archive" holbuild-cache
expect_failure missing-action "archive action missing: $bad_key" \
  env HOLBUILD_CACHE="$bad_cache" "$HOLBUILD_BIN" import "$bad_archive"
copied=$(find "$bad_cache"/{actions,blobs} -type f -print -quit)
[[ -z $copied ]] || { echo "invalid archive published $copied" >&2; exit 1; }

# Offline, from the imported archive alone: every build output goes. The
# dependency's shared checkout lives in the cache, and `--offline` cannot make
# it, so it is prepared there first.
(cd "$project" && HOLBUILD_CACHE="$import_cache" "$HOLBUILD_BIN" context) > "$tmpdir/import-context.log" 2>&1
find "$project/.holbuild" -mindepth 1 -maxdepth 1 ! -name src -exec rm -rf {} +
restore_log=$tmpdir/restore.log
(cd "$project" && HOLBUILD_CACHE="$import_cache" HOLBUILD_CACHE_TRACE=1 "$HOLBUILD_BIN" --offline build \
  --allow-cache-timeout-discrepancy --tactic-timeout 60 ATheory) > "$restore_log" 2>&1
require_grep "cache hit: BTheory" "$restore_log"
require_grep "cache hit: ATheory" "$restore_log"
require_grep "BTheory restored from cache" "$restore_log"
require_grep "ATheory restored from cache" "$restore_log"
require_file "$project/.holbuild/packages/dep/obj/src/BTheory.dat"
require_file "$project/.holbuild/obj/src/ATheory.dat"
require_grep '^proof_timeout=none$' "$project/.holbuild/dep/hbxarchive/src/AScript.sml.key"
