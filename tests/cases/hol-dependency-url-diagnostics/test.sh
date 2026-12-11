#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
HOLBUILD_BIN=$1

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir"' EXIT
export HOLBUILD_CACHE="$tmpdir/cache"
export TEST_HOL_URL=https://fixture-user:fixture-token@example.invalid/HOL.git
export HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES="https://example.invalid/HOL.git=master $TEST_HOL_URL/allowed=master"

mkdir "$tmpdir/bin"
real_git=$(command -v git)
cat > "$tmpdir/bin/git" <<SH
#!/bin/sh
case " \$* " in
  *' clone '*|*' fetch '*) printf 'Git received %s\n' "\$*" >&2; exit 1 ;;
esac
exec "$real_git" "\$@"
SH
chmod +x "$tmpdir/bin/git"

mkdir "$tmpdir/project"
cat > "$tmpdir/project/holproject.toml" <<TOML
[project]
name = "redacted-hol-bootstrap"

[dependencies.hol]
git = "$TEST_HOL_URL"
rev = "0123456789abcdef0123456789abcdef01234567"
TOML
if (cd "$tmpdir/project" && PATH="$tmpdir/bin:$PATH" "$HOLBUILD_BIN" buildhol) > "$tmpdir/local.log" 2>&1; then
  echo "unexpected HOL toolchain" >&2
  exit 1
fi
require_no_grep 'fixture-user\|fixture-token' "$tmpdir/local.log"
require_grep '^holbuild: .*https://example\.invalid/HOL\.git' "$tmpdir/local.log"

cat > "$tmpdir/check.sml" <<'SML'
use "sml/holbuild-script.sml";

val git = valOf (OS.Process.getEnv "TEST_HOL_URL");
val rev = "0123456789abcdef0123456789abcdef01234567";
fun bootstrap label =
  (ignore (HolbuildHolSharedCache.ensure_built_with_kernel NONE
     {git = git, rev = rev, kernel_variant = HolbuildHolToolchainConfig.StandardKernel});
   raise Fail "unexpected HOL toolchain")
  handle HolbuildHolSharedCache.Error msg => print (label ^ ": " ^ msg ^ "\n");
fun trust url =
  (HolbuildActionSandbox.require_trusted_repository {git = url, rev = rev};
   raise Fail "unexpectedly trusted HOL repository")
  handle HolbuildActionSandbox.Rejected msg => print ("trust rejection: " ^ msg ^ "\n")
       | HolbuildActionSandbox.Error msg => print ("trust error: " ^ msg ^ "\n");
fun malformed decode format section =
  (decode (format ^ "\ntoolchain git=" ^ git ^ " revision=" ^ rev ^
           " kernel=standard\n" ^ section ^ "\n");
   raise Fail "unexpectedly accepted malformed toolchain line")
  handle HolbuildBuildExecWorkerInputs.ActionFailed (HolbuildBuildExecWorkerInputs.SpecRejected, msg) =>
    print (section ^ ": " ^ msg ^ "\n");

val _ = HolbuildActionSandbox.enable
  (valOf (OS.Process.getEnv "HOLBUILD_CACHE"), valOf (OS.Process.getEnv "HOLBUILD_CACHE"));
val _ = bootstrap "worker";
val _ = trust git;
val _ = trust (git ^ "/allowed");
val _ = malformed (ignore o HolbuildBuildExecWorkerInputs.parse_action_spec (fn _ => ""))
  HolbuildBuildExecRemoteClient.action_spec_header "action-text";
val _ = malformed (ignore o HolbuildBuildExecWorkerRun.parse_run_spec)
  HolbuildBuildExecRemoteClient.run_spec_header "run-text";
SML

(cd "$HOLBUILD_ROOT" && PATH="$tmpdir/bin:$PATH" \
  "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$tmpdir/check.sml") > "$tmpdir/check.log" 2>&1 ||
  { cat "$tmpdir/check.log" >&2; exit 1; }
require_no_grep 'fixture-user\|fixture-token' "$tmpdir/check.log"
require_grep '^worker: .*https://example\.invalid/HOL\.git' "$tmpdir/check.log"
require_grep '^trust rejection: .*https://example\.invalid/HOL\.git' "$tmpdir/check.log"
require_grep '^trust error: .*https://example\.invalid/HOL\.git/allowed' "$tmpdir/check.log"
require_grep '^action-text: malformed toolchain line' "$tmpdir/check.log"
require_grep '^run-text: malformed toolchain line' "$tmpdir/check.log"
