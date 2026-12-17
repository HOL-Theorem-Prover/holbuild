#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
_HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
server_pid=
cleanup() {
  [[ -z "$server_pid" ]] || kill "$server_pid" 2>/dev/null || true
  cleanup_temp_dir "$tmpdir"
}
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

# A <- B <- C.  B proves one theorem and then fails a proof at proof runtime.
project=$tmpdir/project
write_simple_project "$project" cheatfailures

cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;

val _ = new_theory "A";

Theorem A_THM:
  T
Proof
  simp[]
QED

val _ = export_theory();
SML

cat > "$project/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib ATheory;

val _ = new_theory "B";

Theorem B_THM:
  T
Proof
  simp[]
QED

Theorem FAILING:
  T /\ T
Proof
  FAIL_TAC "boom"
QED

Theorem AFTER_FAILING:
  T
Proof
  simp[]
QED

val _ = export_theory();
SML

cat > "$project/src/CScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib BTheory;

val _ = new_theory "C";

Theorem C_THM:
  T
Proof
  simp[]
QED

val _ = export_theory();
SML

remote_root=$tmpdir/remote
start_remote_cache_server "$remote_root" "$tmpdir/server"

# A build that cheats failing proofs still exits non-zero, but carries on to
# store CTheory and reports the cheated theorem once.
cheated_status=0
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" build --cheat-failures CTheory) \
  > "$tmpdir/cheated.log" 2>&1 || cheated_status=$?
if [[ "$cheated_status" == 0 ]]; then
  echo "cheated build succeeded, expected non-zero" >&2
  cat "$tmpdir/cheated.log" >&2
  exit 1
fi

require_file "$project/.holbuild/obj/src/CTheory.dat"
require_file "$project/.holbuild/obj/src/BTheory.dat"
if ! grep -a -q 'holbuild_cheat_failure' "$project/.holbuild/obj/src/BTheory.dat"; then
  echo "BTheory.dat lacks the holbuild_cheat_failure oracle tag" >&2
  exit 1
fi
if ! grep -a -q 'AFTER_FAILING' "$project/.holbuild/obj/src/BTheory.dat"; then
  echo "BTheory.dat lacks the theorem after the cheated theorem" >&2
  exit 1
fi

cheat_count=$(grep -c '^holbuild cheated-failure ' "$tmpdir/cheated.log" || true)
if [[ "$cheat_count" != 1 ]]; then
  echo "expected one holbuild cheated-failure line, found $cheat_count" >&2
  cat "$tmpdir/cheated.log" >&2
  exit 1
fi
cheat_line=$(grep '^holbuild cheated-failure ' "$tmpdir/cheated.log")
if [[ "$cheat_line" != "holbuild cheated-failure theory=B theorem=FAILING"* ]]; then
  echo "unexpected cheated-failure line: $cheat_line" >&2
  exit 1
fi
if [[ "$cheat_line" != *boom* ]]; then
  echo "cheated-failure line lacks the proof error: $cheat_line" >&2
  exit 1
fi

# B's result must never reach the shared local cache or the remote cache.
b_key_file=$project/.holbuild/dep/cheatfailures/src/BScript.sml.key
require_file "$b_key_file"
b_input_key=$(sed -n 's/^input_key=//p' "$b_key_file")
[[ -n "$b_input_key" ]] || { echo "B metadata has no input_key" >&2; exit 1; }
b_remote_key=$(exec_action_cache_key "$b_input_key")

require_no_file "$tmpdir/cache/actions/$b_input_key/manifest"
require_no_file "$remote_root/ac/$b_remote_key"
if grep -q "PUT /ac/$b_remote_key\$" "$request_log"; then
  echo "the cheated build published B to the remote cache" >&2
  cat "$request_log" >&2
  exit 1
fi
# The remote cache did receive some other (clean) theory, so the B absence is
# not a disabled remote cache.
remote_other=$(find "$remote_root/ac" -mindepth 1 -maxdepth 1 ! -name "$b_remote_key" -print -quit 2>/dev/null || true)
if [[ -z "$remote_other" ]]; then
  echo "the cheated build published nothing to the remote cache" >&2
  cat "$tmpdir/cheated.log" >&2
  cat "$request_log" >&2
  exit 1
fi

# A later plain build must not trust the cheated result: it rebuilds B, fails
# as before, and reports no cheated-failure line.
plain_status=0
(cd "$project" && "$HOLBUILD_BIN" build CTheory) > "$tmpdir/plain.log" 2>&1 || plain_status=$?
if [[ "$plain_status" == 0 ]]; then
  echo "plain build after the cheated build succeeded" >&2
  cat "$tmpdir/plain.log" >&2
  exit 1
fi
require_grep 'BTheory' "$tmpdir/plain.log"
require_grep 'boom' "$tmpdir/plain.log"
require_no_grep 'holbuild cheated-failure' "$tmpdir/plain.log"
require_no_file "$tmpdir/cache/actions/$b_input_key/manifest"
require_no_file "$remote_root/ac/$b_remote_key"
