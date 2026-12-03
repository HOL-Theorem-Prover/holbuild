#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
_HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
cleanup() { cleanup_temp_dir "$tmpdir"; }
trap cleanup EXIT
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
