#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_test_server "$tmpdir" "${build_pid:-}" "$?"' EXIT
use_case_cache "$tmpdir/cache"
unset HOLBUILD_REMOTE_CACHE_URL

write_simple_project "$tmpdir/template" progress
cat > "$tmpdir/template/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
val save_hidden = Theory.save_thm;
fun hold_parent () =
  let val dir = valOf (OS.Process.getEnv "HOLBUILD_TEST_PROGRESS_DIR")
  in
    while not (OS.FileSys.access (dir ^ "/release-parent", [])) do
      OS.Process.sleep (Time.fromMilliseconds 20);
    if OS.FileSys.access (dir ^ "/fail-parent", []) then raise Fail "parent proof failed"
    else if OS.FileSys.access (dir ^ "/change-numbering", []) then
      ignore (save_hidden ("@temp", TRUTH))
    else ()
  end;
Theorem a_thm:
  T
Proof
  (fn g => (hold_parent (); ACCEPT_TAC TRUTH g))
QED
Theorem a_next:
  T
Proof
  ACCEPT_TAC TRUTH
QED
val _ = export_theory();
SML
cat > "$tmpdir/template/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib ATheory;
val _ = new_theory "B";
val _ =
  let val dir = valOf (OS.Process.getEnv "HOLBUILD_TEST_PROGRESS_DIR")
  in if OS.FileSys.access (dir ^ "/fail-script", []) then raise Fail "script broke"
     else while not (OS.FileSys.access (dir ^ "/release-script", [])) do
       OS.Process.sleep (Time.fromMilliseconds 20)
  end;
Theorem b_thm:
  T
Proof
  ACCEPT_TAC ATheory.a_thm
QED
val _ = export_theory();
structure IO = struct end;
structure OS = struct end;
SML
cat > "$tmpdir/template/src/CScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib BTheory;
val _ = new_theory "C";
Theorem c_thm:
  T
Proof
  ACCEPT_TAC BTheory.b_thm
QED
val _ = export_theory();
SML

export HOLBUILD_PIPELINE=on
build_project() {
  local dir=$1 mode=$2
  shift 2
  cd "$dir"
  export HOLBUILD_TEST_PROGRESS_DIR=$dir
  exec "$HOLBUILD_BIN" "$mode" -j4 build --no-cache --skip-checkpoints --skip-proof-steps CTheory "$@"
}

build_until_script() {
  project=$tmpdir/$1
  cp -r "$tmpdir/template" "$project"
  log=$tmpdir/$1.jsonl
  if [[ "$1" == discard ]]; then touch "$project/change-numbering"; fi
  (build_project "$project" --json) > "$log" &
  build_pid=$!
  wait_for_log_count '"event":"build_attempt".*"target":"BTheory".*"phase":"script_started"' "$log" 1 60 "$build_pid"
  require_no_grep '"event":"node_started".*"target":"BTheory"' "$log"
  [[ ! -e "$project/.holbuild/obj/src/BTheory.dat" ]]
}

for scenario in publish discard; do
  build_until_script "$scenario"
  touch "$project/release-script"
  wait_for_log_count '"event":"build_attempt".*"target":"BTheory".*"phase":"execution_finished"' "$log" 1 60 "$build_pid"
  require_no_grep '"event":"node_started".*"target":"BTheory"' "$log"
  touch "$project/release-parent"
  wait "$build_pid"
  build_pid=
done

build_until_script interrupt
kill -TERM "$build_pid"
if wait "$build_pid"; then
  echo "interrupted build succeeded" >&2
  exit 1
fi
build_pid=
require_grep '"event":"build_attempt".*"target":"BTheory".*"phase":"script_started"' "$log"
require_no_grep '"event":"node_finished".*"target":"BTheory"' "$log"
[[ ! -e "$project/.holbuild/obj/src/BTheory.dat" ]]

expect_build_failure() {
  if wait "$build_pid"; then
    echo "build unexpectedly succeeded" >&2
    exit 1
  fi
  build_pid=
}

project=$tmpdir/script-failure
cp -r "$tmpdir/template" "$project"
touch "$project/fail-script"
log=$tmpdir/script-failure.jsonl
(build_project "$project" --json) > "$log" &
build_pid=$!
wait_for_log_count '"event":"build_attempt".*"target":"BTheory".*"phase":"failed"' "$log" 1 60 "$build_pid"
touch "$project/release-parent"
expect_build_failure
require_grep '"event":"build_attempt".*"target":"BTheory".*"phase":"script_started"' "$log"
require_grep 'script broke' "$log"
require_no_grep 'could not read local attempt phases' "$log"

# Hold an independent target open so the discard must happen before the build ends.
project=$tmpdir/parent-failure
cp -r "$tmpdir/template" "$project"
cat > "$project/src/HeldScript.sml" <<'SML'
Theory Held
Ancestors bool

val _ =
  let val dir = valOf (OS.Process.getEnv "HOLBUILD_TEST_PROGRESS_DIR")
  in
    while not (OS.FileSys.access (dir ^ "/release-held", [])) do
      OS.Process.sleep (Time.fromMilliseconds 20)
  end;
SML
touch "$project/fail-parent" "$project/release-script"
log=$tmpdir/parent-failure.jsonl
(HOLBUILD_CACHE_TRACE=1 build_project "$project" --json HeldTheory) > "$log" &
build_pid=$!
wait_for_log_count 'pipeline: attempt done: BTheory' "$log" 1 60 "$build_pid"
wait_for_log_count '"event":"node_started".*"target":"HeldTheory"' "$log" 1 60 "$build_pid"
touch "$project/release-parent"
wait_for_log_count '"event":"node_skipped".*"target":"BTheory"' "$log" 1 60 "$build_pid"
require_grep '"event":"build_attempt".*"target":"BTheory".*"phase":"discarded".*"detail":".*ATheory' "$log"
require_no_grep '"event":"node_finished".*"target":"HeldTheory"' "$log"
touch "$project/release-held"
expect_build_failure

project=$tmpdir/status
cp -r "$tmpdir/template" "$project"
touch "$project/release-parent" "$project/release-script"
(HOLBUILD_STATUS=1 TERM=xterm COLUMNS=240 build_project "$project" --verbose) > "$tmpdir/status.log" 2>&1
tr '\r' '\n' < "$tmpdir/status.log" > "$tmpdir/status-lines.log"
require_grep 'ATheory attempt [0-9][0-9]*' "$tmpdir/status-lines.log"
require_no_grep 'ATheory[^,]*,.*ATheory' "$tmpdir/status-lines.log"

python3 - "$tmpdir" <<'PY'
import json
from pathlib import Path
import sys

for scenario in ("publish", "discard"):
    root = Path(sys.argv[1])
    events = [json.loads(line) for line in (root / f"{scenario}.jsonl").read_text().splitlines()]
    attempts = [event for event in events if event["event"] == "build_attempt" and event["target"] == "BTheory"]
    generation = attempts[0]["generation"]
    phases = [event["phase"] for event in attempts if event["generation"] == generation]
    assert phases[:1] == ["started"], attempts
    for phase in ("script_started", "script_finished", "export_finished", "execution_finished"):
        assert phase in phases, attempts
    outcome = "published" if scenario == "publish" else "discarded"
    assert phases[-1] == outcome, attempts
    if scenario == "publish":
        assert phases[-4:] == ["commit_ready", "commit_started", "publishing", "published"], attempts
    else:
        assert any(event["phase"] == "published" and event["generation"] != generation for event in attempts), attempts
    assert all(event["duration_ms"] >= 0 for event in attempts if "duration_ms" in event)
    finished = [event for event in events if event["event"] == "node_finished" and event["target"] == "BTheory"]
    assert len(finished) == 1 and finished[0]["outcome"] == "built", finished
    assert events[-1]["event"] == "build_finished" and events[-1]["built"] == 3, events[-1]
PY

# Compare against a plain build from the same sources.
cp -r "$tmpdir/template" "$tmpdir/plain"
touch "$tmpdir/plain/release-script" "$tmpdir/plain/release-parent"
(HOLBUILD_PIPELINE=off build_project "$tmpdir/plain" --verbose) > "$tmpdir/plain.log"
for theory in A B C; do
  for extension in dat sig sml; do
    cmp "$tmpdir/publish/.holbuild/obj/src/${theory}Theory.$extension" \
        "$tmpdir/plain/.holbuild/obj/src/${theory}Theory.$extension"
  done
done

# The sidecar is diagnostic. Refusing its next write cannot invalidate an outline.
project=$tmpdir/verbose
cp -r "$tmpdir/template" "$project"
log=$tmpdir/verbose.log
(build_project "$project" --verbose) > "$log" 2>&1 &
build_pid=$!
wait_for_log_count 'BTheory attempt .* script_started' "$log" 1 60 "$build_pid"
# The other running child has already exported and is waiting in its proof.
phase_log=$(grep -rl --include=holbuild-local-phases '^holscriptstart=' "$project/.holbuild/stage" |
  while IFS= read -r path; do
    if ! grep -q '^holscriptend=' "$path"; then printf '%s\n' "$path"; fi
  done)
require_file "$phase_log"
rm -- "$phase_log"
mkdir -- "$phase_log"
touch "$project/release-script" "$project/release-parent"
wait "$build_pid"
build_pid=
require_grep 'BTheory attempt .* published in ' "$log"
require_no_grep 'BTheory built in ' "$log"
[[ ! -e "$project/.holbuild/plan/outline-skip" ]]
cmp "$project/.holbuild/obj/src/BTheory.dat" "$tmpdir/plain/.holbuild/obj/src/BTheory.dat"
