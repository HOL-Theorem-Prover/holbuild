#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# The effective MCP configuration: built-in defaults, then the manifest's
# [mcp] table, then .holconfig.toml's [mcp] table, then --set flags. No HOL
# process runs in this case.

tmpdir=$(make_temp_dir)
cleanup() { rm -rf "$tmpdir"; }
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" mcpconfig
cp "$project/holproject.toml" "$tmpdir/manifest.pristine"

reset_manifest() { cp "$tmpdir/manifest.pristine" "$project/holproject.toml"; }

run_config() {
  local out=$1
  shift
  if ! (cd "$project" && "$HOLBUILD_BIN" mcp config "$@") > "$out" 2>&1; then
    echo "holbuild mcp config failed for: $*" >&2
    cat "$out" >&2
    exit 1
  fi
}

expect_config_failure() {
  local out=$1
  shift
  if (cd "$project" && "$HOLBUILD_BIN" mcp config "$@") > "$out" 2> "$tmpdir/err"; then
    echo "holbuild mcp config accepted invalid config: $*" >&2
    cat "$out" >&2
    exit 1
  fi
}

# --- defaults with no tables
rm -f "$project/.holconfig.toml"
run_config "$tmpdir/defaults.out"
require_grep '^enabled=true$' "$tmpdir/defaults.out"
require_grep '^tools=file,search,build,background,slow$' "$tmpdir/defaults.out"
require_grep '^start_from=checkpoint,prefix,theory$' "$tmpdir/defaults.out"
require_grep '^prefix_cheat_failed=true$' "$tmpdir/defaults.out"
require_grep '^max_output_chars=6000$' "$tmpdir/defaults.out"
require_grep '^background\.enabled=false$' "$tmpdir/defaults.out"
require_grep '^background\.when=request$' "$tmpdir/defaults.out"
require_grep '^background\.attempt_ms=5000$' "$tmpdir/defaults.out"
require_grep '^slow\.min_ms=1000$' "$tmpdir/defaults.out"

# --- the manifest's [mcp] table, with a dotted key
cat >> "$project/holproject.toml" <<'TOML'

[mcp]
background.enabled = true
TOML
run_config "$tmpdir/manifest.out"
require_grep '^background\.enabled=true$' "$tmpdir/manifest.out"

# --- .holconfig.toml overrides the manifest
cat > "$project/.holconfig.toml" <<'TOML'
[mcp]
background.enabled = false
TOML
run_config "$tmpdir/local.out"
require_grep '^background\.enabled=false$' "$tmpdir/local.out"

# --- a --set flag overrides both, and its value is typed by the key
run_config "$tmpdir/flag.out" --set background.enabled=true
require_grep '^background\.enabled=true$' "$tmpdir/flag.out"
run_config "$tmpdir/typed.out" \
  --set tools=file,search \
  --set slow.min_ms=250 \
  --set background.provers=eprover=/bin/eprover,z3=/bin/z3
require_grep '^tools=file,search$' "$tmpdir/typed.out"
require_grep '^slow\.min_ms=250$' "$tmpdir/typed.out"
require_grep '^background\.provers=eprover=/bin/eprover,z3=/bin/z3$' "$tmpdir/typed.out"

# --- [mcp.background] is the same table as the dotted key
reset_manifest
rm -f "$project/.holconfig.toml"
cat >> "$project/holproject.toml" <<'TOML'

[mcp.background]
enabled = true
TOML
run_config "$tmpdir/subtable.out"
require_grep '^background\.enabled=true$' "$tmpdir/subtable.out"

# --- an unknown --set key, and a wrong --set type, fail naming flag and key
expect_config_failure "$tmpdir/unknown-flag.out" --set no_such_key=1
require_grep 'holbuild mcp: --set: unknown field in \[mcp\]: no_such_key' "$tmpdir/err"
expect_config_failure "$tmpdir/bad-flag-type.out" --set background.enabled=maybe
require_grep 'holbuild mcp: --set \[mcp\]: background\.enabled must be true or false' "$tmpdir/err"

# --- an invalid .holconfig.toml [mcp] names the file and key
reset_manifest
cat > "$project/.holconfig.toml" <<'TOML'
[mcp]
max_workers = 0
TOML
expect_config_failure "$tmpdir/bad-local.out"
require_grep '\.holconfig\.toml \[mcp\]: max_workers must be a whole number of at least 1' "$tmpdir/err"

cat > "$project/.holconfig.toml" <<'TOML'
[mcp]
no_such_key = 1
TOML
expect_config_failure "$tmpdir/unknown-local.out"
require_grep '\.holconfig\.toml: unknown field in \[mcp\]: no_such_key' "$tmpdir/err"

echo "mcp-config: ok"
