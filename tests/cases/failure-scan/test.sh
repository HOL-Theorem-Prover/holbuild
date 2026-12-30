#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../lib.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"
(cd "$HOLBUILD_ROOT" && HOLBUILD_INTERNAL_MISMATCH_HINTS=1 SCAN_LOG_TEST_DIR="$tmpdir" "${HOLBUILD_POLY:-poly}" -q --error-exit < tests/fixtures/scan_log_retention_test.sml) \
  > "$tmpdir/scan-retention.log" 2>&1 || { cat "$tmpdir/scan-retention.log" >&2; exit 1; }
write_simple_project "$tmpdir/project" scan
cd "$tmpdir/project"

python3 "$SCRIPT_DIR/check.py" "$HOLBUILD_BIN" "$tmpdir/cache"
