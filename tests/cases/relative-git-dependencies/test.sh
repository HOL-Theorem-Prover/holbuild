#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"
mkdir -p "$tmpdir/first/scratch"

for fixture in first second; do
  support=$tmpdir/$fixture/support
  project=$tmpdir/$fixture/project
  write_simple_project "$support" support
  write_action_theorem "$support" Support "" "${fixture}_ready" "simp []"
  rev=$(init_git_repo "$support")

  write_simple_project "$project" project
  declaring=$project
  ancestor=Support
  proof="ACCEPT_TAC SupportTheory.${fixture}_ready"
  if [[ $fixture == second ]]; then
    declaring=$tmpdir/$fixture/library
    write_simple_project "$declaring" library
  fi
  cat >> "$declaring/holproject.toml" <<TOML

[dependencies.support]
git = "../support"
rev = "$rev"
TOML
  if [[ $fixture == second ]]; then
    write_action_theorem "$declaring" Library Support wrapped_ready "$proof"
    ancestor=Library
    proof="ACCEPT_TAC LibraryTheory.wrapped_ready"
    library_rev=$(init_git_repo "$declaring")
    cat >> "$project/holproject.toml" <<TOML

[dependencies.library]
git = "$declaring"
rev = "$library_rev"
TOML
  fi
  write_action_theorem "$project" Main "$ancestor" ready "$proof"

  ln -sfn "$project" "$tmpdir/current"
  (cd "$tmpdir/first/scratch" && "$HOLBUILD_BIN" --source-dir "$tmpdir/current" context) > "$tmpdir/$fixture.context"
  (cd "$project" && "$HOLBUILD_BIN" build -j1 MainTheory)
  checkout=$(readlink "$project/.holbuild/src/support")
  (cd "$project/src" && "$HOLBUILD_BIN" --offline context) > "$tmpdir/$fixture.log"
  grep -Fx "package-cache-checkout: support $checkout" "$tmpdir/$fixture.log"

  if [[ $fixture == first ]]; then
    first_mirror=$(find "$HOLBUILD_CACHE/git/remotes" -maxdepth 1 -type d -name '*.git')
  fi
done

support=$tmpdir/first/support
project=$tmpdir/first/project
rev=$(git -C "$support" rev-parse HEAD)
echo repinned > "$support/version.txt"
git -C "$support" add version.txt
git -C "$support" commit -qm repin
new_rev=$(git -C "$support" rev-parse HEAD)
replace_once "$project/holproject.toml" "$rev" "$new_rev"

(cd "$project/src" && "$HOLBUILD_BIN" context) > "$tmpdir/repin.log"
require_grep '^repinned$' "$project/.holbuild/src/support/version.txt"
git --git-dir="$first_mirror" cat-file -e "$new_rev^{commit}"
