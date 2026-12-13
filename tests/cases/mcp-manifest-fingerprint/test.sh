#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# The [mcp] table is not a build input: adding it or changing a limit must
# leave the plan fingerprint as it was, while a build setting such as
# tactic_timeout keeps changing it. holbuild names each plan record file after
# the fingerprint, so the names under .holbuild/plan are the observable.

tmpdir=$(make_temp_dir)
cleanup() { rm -rf "$tmpdir"; }
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" mcpfingerprint
cp "$project/holproject.toml" "$tmpdir/manifest.pristine"
mkdir -p "$project/src"
cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;

val _ = new_theory "A";

val a_thm = store_thm("a_thm", ``T``, ACCEPT_TAC TRUTH);

val _ = export_theory();
SML

plan_names() {
  (cd "$project" && "$HOLBUILD_BIN" build > "$tmpdir/build.out" 2>&1) || {
    cat "$tmpdir/build.out" >&2
    exit 1
  }
  ls "$project/.holbuild/plan" | sort > "$1"
  test -s "$1" || { echo "no plan record was written" >&2; exit 1; }
}

plan_names "$tmpdir/plan-absent"
plan_names "$tmpdir/plan-absent-again"
cmp "$tmpdir/plan-absent" "$tmpdir/plan-absent-again"

with_mcp() {
  cp "$tmpdir/manifest.pristine" "$project/holproject.toml"
  cat >> "$project/holproject.toml" <<TOML

[mcp]
max_workers = $1
TOML
}

with_mcp 1
plan_names "$tmpdir/plan-mcp-1"
cmp "$tmpdir/plan-absent" "$tmpdir/plan-mcp-1" || {
  echo "adding [mcp] changed the plan fingerprint:" >&2
  diff "$tmpdir/plan-absent" "$tmpdir/plan-mcp-1" >&2
  exit 1
}

with_mcp 3
plan_names "$tmpdir/plan-mcp-3"
cmp "$tmpdir/plan-mcp-1" "$tmpdir/plan-mcp-3" || {
  echo "changing an [mcp] limit changed the plan fingerprint:" >&2
  diff "$tmpdir/plan-mcp-1" "$tmpdir/plan-mcp-3" >&2
  exit 1
}

cp "$tmpdir/manifest.pristine" "$project/holproject.toml"
sed -i.bak 's/^members = \["src"\]$/members = ["src"]\ntactic_timeout = 77/' "$project/holproject.toml"
rm -f "$project/holproject.toml.bak"
plan_names "$tmpdir/plan-timeout"
if cmp -s "$tmpdir/plan-absent" "$tmpdir/plan-timeout"; then
  echo "changing tactic_timeout did not change the plan fingerprint" >&2
  exit 1
fi

echo "mcp-manifest-fingerprint: ok"
