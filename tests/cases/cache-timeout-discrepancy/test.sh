#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
cleanup() {
  cleanup_pids TERM "${server_pid:-}"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT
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
