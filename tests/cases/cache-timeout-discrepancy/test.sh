#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_test_server "$tmpdir" "${server_pid:-}" "$?"' EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" cache-timeout-discrepancy
cat > "$project/src/AScript.sml" <<'SML'
Theory A
Ancestors bool

Theorem a_thm:
  T
Proof
  (if OS.Process.getEnv "HOLBUILD_TEST_FAIL_PROOF" = SOME "1" then
     raise Fail "forced proof failure"
   else ALL_TAC) >> simp[]
QED
SML

metadata=$project/.holbuild/dep/cache-timeout-discrepancy/src/AScript.sml.key

weak_build_log=$tmpdir/weak-build.log
(cd "$project" && "$HOLBUILD_BIN" build --tactic-timeout 0 ATheory) > "$weak_build_log" 2>&1
require_grep "ATheory built" "$weak_build_log"
require_grep '^proof_timeout=none$' "$metadata"

# A policy-only miss must retain the usable weak entry if rechecking fails.
manifest=$(find "$HOLBUILD_CACHE/actions" -name manifest -print -quit)
cp "$manifest" "$tmpdir/weak-manifest"
rm -rf "$project/.holbuild"
if (cd "$project" && HOLBUILD_TEST_FAIL_PROOF=1 "$HOLBUILD_BIN" build \
  --tactic-timeout 60 ATheory) > "$tmpdir/strict-failure.log" 2>&1; then
  echo "forced proof failure unexpectedly succeeded" >&2
  exit 1
fi
require_grep "forced proof failure" "$tmpdir/strict-failure.log"
cmp "$tmpdir/weak-manifest" "$manifest" || {
  echo "failed policy recheck removed or changed the usable cache entry" >&2
  exit 1
}

rm -rf "$project/.holbuild"
restore_log=$tmpdir/restore.log
(cd "$project" && HOLBUILD_CACHE_TRACE=1 "$HOLBUILD_BIN" build \
  --allow-cache-timeout-discrepancy --tactic-timeout 60 ATheory) > "$restore_log" 2>&1
require_grep "cache hit: ATheory" "$restore_log"
require_grep "ATheory restored from cache" "$restore_log"
require_grep '^proof_timeout=none$' "$metadata"

up_to_date_log=$tmpdir/up-to-date.log
(cd "$project" && "$HOLBUILD_BIN" --verbose build --emit-output-hashes \
  --allow-cache-timeout-discrepancy --tactic-timeout 60 ATheory) > "$up_to_date_log" 2>&1
require_grep "ATheory is up to date" "$up_to_date_log"
require_grep '^proof_timeout=none$' "$metadata"

strict_log=$tmpdir/strict.log
(cd "$project" && HOLBUILD_CACHE_TRACE=1 "$HOLBUILD_BIN" build \
  --tactic-timeout 60 ATheory) > "$strict_log" 2>&1
require_grep "insufficient tactic-timeout contract" "$strict_log"
require_grep "ATheory built" "$strict_log"
require_grep '^proof_timeout=60.0$' "$metadata"

use_case_cache "$tmpdir/default-off-cache"
rm -rf "$project/.holbuild"
default_off_build_log=$tmpdir/default-off-build.log
(cd "$project" && "$HOLBUILD_BIN" build --tactic-timeout 30 ATheory) > "$default_off_build_log" 2>&1
require_grep "ATheory built" "$default_off_build_log"
require_grep '^proof_timeout=30.0$' "$metadata"

rm -rf "$project/.holbuild"
default_off_restore_log=$tmpdir/default-off-restore.log
(cd "$project" && HOLBUILD_CACHE_TRACE=1 "$HOLBUILD_BIN" build \
  --tactic-timeout 60 ATheory) > "$default_off_restore_log" 2>&1
require_grep "cache hit: ATheory" "$default_off_restore_log"
require_grep "ATheory restored from cache" "$default_off_restore_log"
require_grep '^proof_timeout=60.0$' "$metadata"

default_off_stricter_log=$tmpdir/default-off-stricter.log
(cd "$project" && HOLBUILD_CACHE_TRACE=1 "$HOLBUILD_BIN" build \
  --tactic-timeout 45 ATheory) > "$default_off_stricter_log" 2>&1
require_grep "cache hit: ATheory" "$default_off_stricter_log"
require_grep "ATheory restored from cache" "$default_off_stricter_log"
require_grep '^proof_timeout=45.0$' "$metadata"

# Simulate an interrupted sidecar update. The forced republication keeps the
# existing manifest and should repair the stale sidecar binding.
manifest=$(find "$HOLBUILD_CACHE/actions" -name manifest -print -quit)
cutoff=${manifest%/manifest}/cutoff
cp "$manifest" "$tmpdir/kept-manifest"
cp "$cutoff" "$tmpdir/current-cutoff"
sed -E 's/"manifest_sha256":"[a-f0-9]{64}"/"manifest_sha256":"stale"/' "$tmpdir/current-cutoff" > "$cutoff"
require_grep '"manifest_sha256":"stale"' "$cutoff"

refresh_build_log=$tmpdir/refresh-build.log
(cd "$project" && "$HOLBUILD_BIN" build --force \
  --tactic-timeout 30 ATheory) > "$refresh_build_log" 2>&1
require_grep "ATheory built" "$refresh_build_log"
require_grep '^proof_timeout=30.0$' "$metadata"
cmp "$tmpdir/kept-manifest" "$manifest"
cmp "$tmpdir/current-cutoff" "$cutoff"

refresh_log=$tmpdir/refresh.log
(cd "$project" && "$HOLBUILD_BIN" --verbose build --emit-output-hashes \
  --tactic-timeout 60 ATheory) > "$refresh_log" 2>&1
require_grep "ATheory is up to date" "$refresh_log"
require_grep '^proof_timeout=60.0$' "$metadata"

# A failed sidecar write still lets the worker publish the v4 entry.
mv "$cutoff" "$tmpdir/repaired-cutoff"
mkdir "$cutoff"
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" build --force \
  --tactic-timeout 30 ATheory) > "$tmpdir/sidecar-failure.log" 2>&1
require_grep "could not publish cutoff sidecar" "$tmpdir/sidecar-failure.log"
key=$(sed -n 's/^input_key=//p' "$metadata")
require_file "$tmpdir/remote/ac/$(exec_action_cache_key "$key")"

project=$tmpdir/target-timeouts
write_simple_project "$project" target-timeouts
write_action_theorem "$project" Parent bool parent_thm 'simp[]'
write_action_theorem "$project" Target Parent target_thm 'ACCEPT_TAC parent_thm'
metadata_dir=$project/.holbuild/dep/target-timeouts/src

build() {
  local name=$1
  shift
  (cd "$project" && HOLBUILD_CACHE_TRACE=1 "$HOLBUILD_BIN" --verbose build "$@") > "$tmpdir/$name.log" 2>&1 ||
    { cat "$tmpdir/$name.log" >&2; exit 1; }
}

relaxed=(--allow-cache-timeout-discrepancy --tactic-timeout 1)
strict=(--strict-target-cache-timeouts "${relaxed[@]}")
build seed TargetTheory
rm -rf "$project/.holbuild"
build relaxed "${relaxed[@]}" TargetTheory
require_grep "ParentTheory restored from cache" "$tmpdir/relaxed.log"
require_grep "TargetTheory restored from cache" "$tmpdir/relaxed.log"
require_grep '^proof_timeout=2.5$' "$metadata_dir/TargetScript.sml.key"

build strict-target "${strict[@]}" TargetTheory
require_grep "ParentTheory is up to date" "$tmpdir/strict-target.log"
require_grep "TargetTheory built" "$tmpdir/strict-target.log"
require_grep '^proof_timeout=2.5$' "$metadata_dir/ParentScript.sml.key"
require_grep '^proof_timeout=1.0$' "$metadata_dir/TargetScript.sml.key"

rm -rf "$project/.holbuild"
build both "${strict[@]}" ParentTheory TargetTheory
require_grep "ParentTheory built" "$tmpdir/both.log"
require_grep "TargetTheory restored from cache" "$tmpdir/both.log"

# An output-preserving edit normally lets the target keep its old outputs.
sed -i '1i(* Comment edit *)' "$project/src/ParentScript.sml"
build relaxed-cutoff "${relaxed[@]}" --tactic-timeout 0.5 TargetTheory
require_grep "early cutoff: TargetTheory " "$tmpdir/relaxed-cutoff.log"
require_grep '^proof_timeout=1.0$' "$metadata_dir/TargetScript.sml.key"

sed -i '1s/Comment edit/Second comment edit/' "$project/src/ParentScript.sml"
build cutoff "${strict[@]}" --tactic-timeout 0.5 TargetTheory
require_grep "TargetTheory built" "$tmpdir/cutoff.log"
require_grep '^proof_timeout=0.5$' "$metadata_dir/TargetScript.sml.key"

cat >> "$project/holproject.toml" <<'TOML'

[build.groups.generated]
include = ["src/OwnerScript.sml", "src/GeneratedScript.sml"]
TOML
cat > "$project/src/OwnerScript.sml" <<'SML'
Theory Owner
Ancestors bool
fun holbuild_extra_outputs (_ : string list) = ();
val _ = holbuild_extra_outputs ["GeneratedScript.sml"];
val _ = let val out = TextIO.openOut "GeneratedScript.sml"
        in TextIO.output (out, "Theory Generated\nAncestors bool\nTheorem generated_thm:\n  T\nProof\n  simp[]\nQED\n");
           TextIO.closeOut out end;
SML
build group-seed @generated
require_grep "GeneratedTheory built" "$tmpdir/group-seed.log"
rm "$project/src/GeneratedScript.sml"
build group-strict "${strict[@]}" @generated
require_grep "GeneratedTheory built" "$tmpdir/group-strict.log"
require_grep '^proof_timeout=1.0$' "$metadata_dir/GeneratedScript.sml.key"
