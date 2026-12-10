#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir"' EXIT
export HOLBUILD_CACHE="$tmpdir/cache"
export GIT_ALLOW_PROTOCOL=file GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

userinfo=fixture-user:fixture-token
declared_url=https://example.invalid/declared.git
override_url=https://example.invalid/override.git
git_url=https://$userinfo@${override_url#https://}
repo=$tmpdir/dep
project=$tmpdir/project
write_simple_project "$repo" dep
rev=$(init_git_repo "$repo")
write_simple_project "$project" project
cat >> "$project/holproject.toml" <<TOML

[dependencies.dep]
git = "https://$userinfo@${declared_url#https://}"
rev = "$rev"
TOML
cat > "$project/.holconfig.toml" <<TOML
[overrides.dep]
git = "$git_url"
TOML

cat > "$tmpdir/context.sml" <<'SML'
val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";
val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "TEST_PROJECT"));
val _ = HolbuildCommands.main ["context"];
SML

context() {
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$repo.insteadOf" \
    GIT_CONFIG_VALUE_0="$git_url" TEST_PROJECT="$project" \
    "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$tmpdir/context.sml"
}

require_redacted() {
  require_no_grep 'fixture-user\|fixture-token' "$1"
  require_grep 'https://example\.invalid/override\.git' "$1"
}

mv "$repo" "$tmpdir/unavailable"
if GIT_TRACE=1 context > "$tmpdir/clone.log" 2>&1; then
  echo 'clone from an unavailable repository unexpectedly succeeded' >&2
  exit 1
fi
require_grep 'cannot use a shared dependency checkout' "$tmpdir/clone.log"
require_grep 'git clone --bare' "$tmpdir/clone.log"
require_redacted "$tmpdir/clone.log"

mv "$tmpdir/unavailable" "$repo"
context > "$tmpdir/context.log" 2>&1 || { cat "$tmpdir/context.log" >&2; exit 1; }
require_redacted "$tmpdir/context.log"
require_grep 'git=https://example\.invalid/declared\.git' "$tmpdir/context.log"
mirror_url=$(find "$HOLBUILD_CACHE/git/remotes" -name '*.holbuild-url')
[[ $(cat "$mirror_url") == "$override_url" ]]
[[ $(git --git-dir "${mirror_url%.holbuild-url}" config --get remote.origin.url) == "$git_url" ]]

replace_once "$project/holproject.toml" "$rev" 0000000000000000000000000000000000000000
if GIT_TRACE=1 context > "$tmpdir/fetch.log" 2>&1; then
  echo 'fetch of a missing revision unexpectedly succeeded' >&2
  exit 1
fi
require_grep 'fetch origin' "$tmpdir/fetch.log"
require_redacted "$tmpdir/fetch.log"
