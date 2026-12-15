#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=${HOLBUILD_ROOT:-$(cd "$SCRIPT_DIR/../../.." && pwd)}
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
tmp=$(make_temp_dir)
trap 'cleanup_test_server "$tmp" "${server_pid:-}" "$?"' EXIT
export HOLBUILD_CACHE="$tmp/cache"
start_remote_cache_server "$tmp/remote" "$tmp/server"

cat > "$tmp/records.sml" <<'SML'
use "sml/holbuild-script.sml";
structure Cache = HolbuildBuildExecTheoryCache;
val dir = valOf (OS.Process.getEnv "HOLBUILD_RECORD_FIXTURE_DIR");
fun file name = OS.Path.concat (dir, name);
val root = HolbuildCache.cache_root ();
val k1 = String.implode (List.tabulate (64, fn _ => #"1"));
val k2 = String.implode (List.tabulate (64, fn _ => #"2"));
val sml = "structure DemoTheory = struct end;\n";
val _ = HolbuildFileUtil.write_text (file "fixture.sig") "signature DemoTheory = sig end;\n";
val _ = HolbuildFileUtil.write_text (file "fixture.sml") sml;
val _ = HolbuildFileUtil.write_text (file "fixture.dat") "deterministic fixture data\n";
val _ = HolbuildCache.ensure_layout root;
val _ = Cache.publish_cache_manifest false root k1 "DemoTheory" (file "fixture.sig")
  {path = file "fixture.sml", text = sml}
  {path = file "fixture.dat", parents = [{thy = "Parent", hash = "0123456789012345678901234567890123456789"}]}
  NONE [] ["ParentTheory"] ["HelperLib"] (SOME 10.0);
val _ = Cache.alias_theory_cache root
  {old_key = k1, new_key = k2, manifest = valOf (HolbuildCache.get_action root k1)};
val remote = HolbuildRemoteCache.remote (valOf (OS.Process.getEnv "HOLBUILD_RECORD_FIXTURE_REMOTE"));
val _ = HolbuildBuildExecWorkerRun.publish_early_cutoff remote k2 k1;
val _ = HolbuildFileUtil.write_text (file "cutoff-pair")
  (valOf (HolbuildRemoteCache.get_action remote k2));
SML
(cd "$ROOT" && HOLBUILD_RECORD_FIXTURE_DIR="$tmp" HOLBUILD_RECORD_FIXTURE_REMOTE="$remote_url" \
  "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$tmp/records.sml")
first=$(printf '1%.0s' {1..64})
alias=$(printf '2%.0s' {1..64})
cmp "$SCRIPT_DIR/manifest.golden" "$HOLBUILD_CACHE/actions/$first/manifest"
cmp "$SCRIPT_DIR/cutoff.golden" "$HOLBUILD_CACHE/actions/$first/cutoff"
cmp "$SCRIPT_DIR/alias.golden" "$HOLBUILD_CACHE/actions/$alias/manifest"
cmp "$SCRIPT_DIR/cutoff-pair.golden" "$tmp/cutoff-pair"
