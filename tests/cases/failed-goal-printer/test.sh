#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
_HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" failed-goal-printer
cat >> "$project/holproject.toml" <<'TOML'
roots = ["src/GoalPrintScript.sml"]
tactic_timeout = 180.0
TOML
cp "$SCRIPT_DIR/GoalPrintScript.sml" "$project/src/GoalPrintScript.sml"

output=$tmpdir/build.log
if (cd "$project" && "$HOLBUILD_BIN" -j1 build GoalPrintTheory) > "$output" 2>&1; then
  echo "goal printer fixture unexpectedly succeeded" >&2
  exit 1
fi
instrumented_log=$(awk -F'instrumented log: ' '/instrumented log: / {print $2}' "$output" | tail -n 1)
require_file "$instrumented_log"

# holbuild prints the failed step's goal through its cached term printer; it
# must match what HOL's own printer gave for the same goal byte for byte.
python3 - "$instrumented_log" <<'PY'
import sys

text = open(sys.argv[1], encoding="utf-8").read()

def between(start, end):
    if start not in text:
        raise SystemExit(f"missing {start!r} in {sys.argv[1]}")
    rest = text.split(start, 1)[1]
    if end not in rest:
        raise SystemExit(f"missing {end!r} in {sys.argv[1]}")
    return rest.split(end, 1)[0]

expected = between("expected goal:\n", "\nexpected goal end\n")
printed = between("holbuild failed tactic top input goal:\n",
                  "holbuild end failed tactic top input goal\n")
if "\nFree variables:" not in printed:
    raise SystemExit("holbuild's goal is missing the free-variable block:\n" + printed)
printed_goal, free_variables = printed.split("\nFree variables:", 1)
if "x :num" not in free_variables or "p :bool" not in free_variables:
    raise SystemExit("free-variable block lost expected types:\n" + free_variables)
if "FLD:" not in expected or "0.  " not in expected:
    raise SystemExit("fixture goal lost its user-printed field or assumptions:\n" + expected)
if printed_goal != expected + "\n":
    raise SystemExit("holbuild's goal differs from HOL's printer:\n--- HOL\n" + expected +
                     "\n--- holbuild\n" + printed_goal)
PY

for variant in top second slow zero unlimited; do
  mode=$variant
  limit=4096
  all_ceiling=4096
  case $variant in
    zero|unlimited)
      mode=second
      limit=$variant
      if [[ $variant == zero ]]; then limit=0; fi
      all_ceiling=4194304
      ;;
  esac

  project=$tmpdir/$variant
  write_simple_project "$project" "$variant"
  cp "$SCRIPT_DIR/BoundedGoalScript.sml" "$project/src/"

  output=$tmpdir/$variant.log
  status=0
  (cd "$project" && GOAL_PRINT_MODE=$mode HOLBUILD_FAILED_GOALS_LIMIT=$limit \
    timeout 45 "$HOLBUILD_BIN" --max-heap 512 -j1 build BoundedGoalTheory) \
    > "$output" 2>&1 || status=$?
  if [[ $status != 1 ]]; then
    echo "$variant: expected proof failure, got exit status $status" >&2
    tail -n 40 "$output" >&2
    exit 1
  fi
  require_grep 'bounded goal failure' "$output"
  require_grep 'failed tactic input goals: 2' "$output"

  instrumented_log=$project/.holbuild/logs/current/$variant/BoundedGoalTheory/instrumented-failure.log
  require_file "$instrumented_log"
  python3 - "$mode" "$all_ceiling" "$instrumented_log" "$output" <<'PY'
import sys
from pathlib import Path

mode, ceiling, log, summary = sys.argv[1:]
ceiling = int(ceiling)
log_size = Path(log).stat().st_size
assert log_size < max(16_384, ceiling + 8192), f"oversized failure log: {log_size}"
text = Path(log).read_text()
top, end, _ = text.split("holbuild failed tactic top input goal:\n", 1)[1].partition(
    "holbuild end failed tactic top input goal\n")
assert end, "missing top goal end marker"
goals, end, _ = text.split("holbuild all failed tactic input goals:\n", 1)[1].partition(
    "holbuild end all failed tactic input goals\n")
assert end, "missing all-goals end marker"
if mode == "second":
    assert top.strip() == "T", top
    assert "holbuild goal 2 of 2:\n" in goals
    assert f"holbuild failed tactic input goals truncated after {ceiling} bytes" in goals
else:
    assert not top, "incomplete top goal was presented as whole"
    assert "top goal truncated; showing first 0 bytes\n" in Path(summary).read_text()
    assert ("goal rendering timed out" if mode == "slow" else "byte limit") in text
PY
done

for mode in shared unshared capped; do
  project=$tmpdir/$mode
  write_simple_project "$project" "$mode"
  cp "$SCRIPT_DIR/GoalDifferencesScript.sml" "$project/src/"
  output=$tmpdir/$mode.log

  if (cd "$project" && GOAL_PRINT_MODE=$mode "$HOLBUILD_BIN" -j1 build \
    --goal-differences GoalDifferencesTheory) > "$output" 2>&1; then
    echo "goal differences fixture unexpectedly succeeded" >&2
    exit 1
  fi
  require_grep 'three failed goals' "$output"
  instrumented_log=$project/.holbuild/logs/current/$mode/GoalDifferencesTheory/instrumented-failure.log
  python3 - "$mode" "$instrumented_log" <<'PY'
import re
import sys
from pathlib import Path

mode, log = sys.argv[1:]
text = Path(log).read_text()
top, end, _ = text.split("holbuild failed tactic top input goal:\n", 1)[1].partition(
    "holbuild end failed tactic top input goal\n")
assert end and "x" * 6000 in top and "local_context First" in top, top
assert "Free variables:" in top and "shared_variable_191" in top, top
goals, end, _ = text.split("holbuild all failed tactic input goals:\n", 1)[1].partition(
    "holbuild end all failed tactic input goals\n")
assert end and len(goals.encode()) <= 4096 and "truncated" not in goals, goals
entries = re.split(r"holbuild goal ([0-9]+) of 3:\n", goals)
assert entries[0] == "" and entries[1::2] == ["2", "3"], goals
for entry, branch in zip(entries[2::2], ("Second", "Third")):
    assert f"result {branch}" in entry, entry
    shared = mode != "unshared" or branch == "Third"
    assert ("First 1 assumptions as in goal 1:" in entry) == shared, entry
    assert (f"local_context {branch}" in entry) == shared, entry
    if shared:
        number = 2 if mode == "capped" else 1
        assert re.search(rf"^ *{number}\. +local_context {branch}$", entry, re.M), entry
        assert "Free variables:" in entry, entry
    assert "shared_context" not in entry, entry
    assert "shared_variable_" not in entry, entry
PY
done

for mode in top second; do
  project=$tmpdir/$mode
  if (cd "$project" && GOAL_PRINT_MODE=$mode "$HOLBUILD_BIN" -j1 build \
    --goal-differences BoundedGoalTheory) > "$tmpdir/$mode-differences.log" 2>&1; then
    echo "bounded goal fixture unexpectedly succeeded" >&2
    exit 1
  fi
  log=$project/.holbuild/logs/current/$mode/BoundedGoalTheory/instrumented-failure.log
  require_grep 'holbuild goal 2 of 2:' "$log"
  if [[ $mode == top ]]; then
    require_grep 'holbuild failed tactic top input goal omitted:' "$log"
    require_grep '^T$' "$log"
  else
    require_grep 'holbuild failed tactic input goals truncated after 4096 bytes' "$log"
  fi
done

# A timeout during either candidate must restore the trace and preserve completed output.
for mode in timeout comparison-timeout; do
  project=$tmpdir/$mode
  write_simple_project "$project" "$mode"
  cp "$SCRIPT_DIR/GoalDifferencesScript.sml" "$project/src/"
  status=0
  (cd "$project" && GOAL_PRINT_MODE=$mode timeout 45 "$HOLBUILD_BIN" --json -j1 build \
    --goal-differences --scan-failures 20 GoalDifferencesTheory) > "$tmpdir/$mode.json" || status=$?
  if [[ $status != 1 ]]; then
    echo "$mode: expected proof failure, got $status" >&2
    exit 1
  fi
  python3 - "$mode" "$tmpdir/$mode.json" <<'PYTEST'
import json
import sys
from pathlib import Path

mode, log = sys.argv[1:]
events = [json.loads(line) for line in Path(log).read_text().splitlines()]
reports = [row for row in events if row["event"] == "proof_failure"]
assert [row["theorem"] for row in reports] == ["difference_failure", "after_difference"], events[-10:]
goals = reports[0]["goal_log"].split("holbuild all failed tactic input goals:\n", 1)[1]
assert "goal rendering timed out" in goals, goals
if mode == "comparison-timeout":
    assert "holbuild goal 2 of 3:\n" in goals, goals
    assert "First 1 assumptions as in goal 1:\n" in goals, goals
    assert "local_context Second" in goals and "result Second" in goals, goals
[verdict] = [row["failure"] for row in events if row["event"] == "node_failed"]
assert verdict["scan_stop"] == "end_of_file", verdict
PYTEST
done
