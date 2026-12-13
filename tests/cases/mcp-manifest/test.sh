#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# The optional [mcp] table of the manifest: accepted, validated, and reported
# with its built-in defaults when absent. No HOL process runs in this case.

tmpdir=$(make_temp_dir)
cleanup() { rm -rf "$tmpdir"; }
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" mcpmanifest
cp "$project/holproject.toml" "$tmpdir/manifest.pristine"

context_output() {
  (cd "$project" && "$HOLBUILD_BIN" context 2>&1) || true
}

context_output > "$tmpdir/absent.out"
require_grep 'mcp-limits: max_workers=2 max_total_mb=auto max_heap_mb=4096 max_rss_mb=5120 max_wall_ms=300000 max_cpu_ms=300000 idle_minutes=10 cgroup_root=-' "$tmpdir/absent.out"

cat >> "$project/holproject.toml" <<'TOML'

[mcp]
max_workers = 1
idle_minutes = 3
TOML
context_output > "$tmpdir/set.out"
require_grep 'mcp-limits: max_workers=1 max_total_mb=auto max_heap_mb=4096 max_rss_mb=5120 max_wall_ms=300000 max_cpu_ms=300000 idle_minutes=3 cgroup_root=-' "$tmpdir/set.out"

bad_table() {
  local body=$1
  cp "$tmpdir/manifest.pristine" "$project/holproject.toml"
  cat >> "$project/holproject.toml" <<TOML

[mcp]
$body
TOML
  rm -f "$tmpdir/bad.out"
  if context_output > "$tmpdir/bad.out" && grep -q 'mcp-limits:' "$tmpdir/bad.out"; then
    echo "holbuild accepted an [mcp] table it must reject:" >&2
    cat "$project/holproject.toml" >&2
    exit 1
  fi
  cp "$tmpdir/manifest.pristine" "$project/holproject.toml"
}

bad_table 'max_heap_mb = 0'
require_grep '\[mcp\]: max_heap_mb must be a whole number of at least 256' "$tmpdir/bad.out"

bad_table 'max_workers = "two"'
require_grep '\[mcp\]: max_workers must be a whole number of at least 1' "$tmpdir/bad.out"

bad_table 'idle_minutes = -5'
require_grep '\[mcp\]: idle_minutes must be a whole number of at least 1' "$tmpdir/bad.out"

bad_table 'cgroup_root = "no-such-dir"'
require_grep '\[mcp\]: cgroup_root must be a path to an existing directory' "$tmpdir/bad.out"

bad_table 'unknown_key = 1'
require_grep 'unknown field in \[mcp\]: unknown_key' "$tmpdir/bad.out"

echo "mcp-manifest: ok"
