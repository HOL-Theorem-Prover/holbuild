#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../lib.sh"
tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir"' EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" process-cancellation
cat > "$tmpdir/helper.sh" <<'HELPER'
#!/bin/sh
trap '' TERM
printf '%s\n' "$$" > "$1"
exec /bin/sleep 120
HELPER
for name in A B; do
  cat > "$project/src/${name}Script.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "$name";
val _ = OS.Process.system "/bin/sh '$tmpdir/helper.sh' '$tmpdir/$name.pid'";
val _ = export_theory();
SML
done

cat > "$project/src/CFailScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "CFail";
fun wait 0 = raise Fail "helper did not start"
  | wait n = if List.all (fn name =>
      OS.FileSys.access ("$tmpdir/" ^ name ^ ".pid", [OS.FileSys.A_READ])) ["A", "B"]
      then () else (OS.Process.sleep (Time.fromReal 0.02); wait (n - 1));
val _ = wait 1500;
val _ = raise Fail "fail-fast trigger";
val _ = export_theory();
SML

if (cd "$project" && HOLBUILD_PIPELINE=off timeout 45 "$HOLBUILD_BIN" -j3 build \
    --fail-fast --skip-checkpoints --skip-proof-steps) > "$tmpdir/build.log" 2>&1; then
  echo 'fail-fast build unexpectedly succeeded' >&2
  exit 1
fi
require_grep 'fail-fast trigger' "$tmpdir/build.log"
require_no_grep 'helper did not start' "$tmpdir/build.log"
for name in A B; do
  pid=$(cat "$tmpdir/$name.pid")
  stat=$(ps -o stat= -p "$pid" || true)
  if [[ -n $stat && $stat != Z* ]]; then
    echo "$name helper $pid survived fail-fast" >&2
    exit 1
  fi
done
