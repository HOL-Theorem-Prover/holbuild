#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"

for fixture in first second; do
  support=$tmpdir/$fixture/support
  project=$tmpdir/$fixture/project
  write_simple_project "$support" support
  write_action_theorem "$support" Support "" "${fixture}_ready" "simp []"
  rev=$(init_git_repo "$support")

  write_simple_project "$project" project
  cat >> "$project/holproject.toml" <<TOML

[dependencies.support]
git = "../support"
rev = "$rev"
TOML
  write_action_theorem "$project" Main Support ready "ACCEPT_TAC SupportTheory.${fixture}_ready"

  (cd "$project" && "$HOLBUILD_BIN" build -j1 MainTheory)
  checkout=$(readlink "$project/.holbuild/src/support")
  (cd "$project/src" && "$HOLBUILD_BIN" context) > "$tmpdir/$fixture.log"
  grep -Fx "package-cache-checkout: support $checkout" "$tmpdir/$fixture.log"
done
