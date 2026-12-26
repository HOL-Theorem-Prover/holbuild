#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
server_pid=""
cleanup() {
  cleanup_pids TERM "$server_pid"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

start_remote_cache_server "$tmpdir/remote" "$tmpdir/server" "$tmpdir/control"
use_case_cache "$tmpdir/client"
for worker in worker alternate ordinary above damaged-index wide-goals caught-load caught-load-failure fresh peer stale-pass stale-fail stale-miss checkpoint-policy legacy-checkpoint-policy cone-race source-gate source-refusal scan prepare prepare-build prepare-cold prepare-timing replay-prefix edit-cache-sweep source-failed-step source-deps source-deps-failed; do
  link_hol_toolchain_cache "$tmpdir/$worker"
done
project=$tmpdir/project
write_simple_project "$project" editcheck
cat >> "$project/holproject.toml" <<'TOML'

[actions.BTheory]
deps = ["CTheory"]
TOML
write_action_theorem "$project" C bool c 'ACCEPT_TAC TRUTH'
write_action_theorem "$project" D bool d 'ACCEPT_TAC TRUTH'
write_action_theorem "$project" E D e 'ACCEPT_TAC TRUTH'
cat > "$project/src/AScript.sml" <<'SML'
Theory A
Ancestors bool

val _ = save_thm ("a" ^ LargeInt.toString (Time.toMicroseconds (Time.now ())), TRUTH);
SML
cat > "$project/src/BScript.sml" <<'SML'
Theory B
Ancestors A

Theorem first:
  T
Proof
  simp[]
QED

Theorem edited:
  T
Proof
  ALL_TAC >> FAIL_TAC "original failure"
QED

val _ =
  if List.exists (isSome o OS.Process.getEnv)
       ["HOLBUILD_EDIT_EXEC_START_US", "HOLBUILD_REMOTE_EDIT_EXEC_START_US"]
  then raise Fail "edit launch timestamp reached HOL"
  else ();

val _ = if false then load ("../../../obj/src/C" ^ "Theory") else ();
SML

HOLDIR="$2" HOLBUILD_FAILED_GOALS_LIMIT=4096 PYTHONPATH="$HOLBUILD_ROOT/python:$HOLBUILD_ROOT/remote-exec" \
  python3 "$SCRIPT_DIR/check.py" "$HOLBUILD_BIN" "$tmpdir" "$remote_url"
