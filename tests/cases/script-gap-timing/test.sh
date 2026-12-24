#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" timings
cat > "$project/src/TimingScript.sml" <<'SML'
Theory Timing
Ancestors arithmetic
Libs bossLib

fun pause seconds = OS.Process.sleep (Time.fromReal seconds);

Theorem first: T
Proof
  simp[]
QED

val slow_definition = (pause 0.2; Define `slow n = n + 1`);

Theorem second: T
Proof
  simp[]
QED

val slow_evaluation = (pause 0.3; EVAL ``2 + 3 : num``);
SML

build_timing() {
  local target=$1
  (cd "$project" && "$HOLBUILD_BIN" build --skip-checkpoints "$target") > "$tmpdir/$target.log" 2>&1 ||
    { cat "$tmpdir/$target.log" >&2; exit 1; }
}

build_timing TimingTheory
log=$project/.holbuild/logs/current/timings/TimingTheory/build.log
python3 - "$project/src/TimingScript.sml" "$log" <<'PY'
from pathlib import Path
import sys

source, log = (Path(path).read_text() for path in sys.argv[1:])
rows = [
    dict(field.split("=", 1) for field in line.split()[2:])
    for line in log.splitlines()
    if line.startswith("holbuild script-timing ")
]

for binding, kind, minimum in (("slow_definition", "gap", 0.15), ("slow_evaluation", "tail", 0.25)):
    declaration = next(n for n, line in enumerate(source.splitlines(), 1) if line.startswith(f"val {binding}"))
    for row in rows:
        if row["kind"] == kind and float(row["seconds"]) >= minimum and "longest-phrase" in row:
            first, last = map(int, row["longest-phrase"].split("-"))
            if first == last == declaration and float(row["phrase-seconds"]) >= minimum:
                break
    else:
        raise AssertionError(f"missing {kind} covering {binding}: {rows}")

assert sum(row["kind"] == "gap" for row in rows) <= 4, rows
assert sum(row["kind"] == "export" for row in rows) == 1, rows
assert "holgap=" in log and "holpartend=" in log and "holexitmark=" in log
PY

sed -i '/^val slow_evaluation/i #(LINE=100)' "$project/src/TimingScript.sml"
build_timing TimingTheory
require_grep '^holbuild script-timing kind=tail seconds=.* longest-phrase=[0-9][0-9]*-101 ' "$log"
sed -i '/^#(LINE=100)$/d' "$project/src/TimingScript.sml"

cp "$project/src/TimingScript.sml" "$tmpdir/original.sml"
sed -i '/^val slow_evaluation/{i local
s/^/  /
a in\n  val evaluation = slow_evaluation\nend;
}' "$project/src/TimingScript.sml"
extent() {
  awk '/^#\(LINE=100\)$/ {delta = 100 - NR} /^local$/ {first = NR + delta} /^end;$/ {print first "-" (NR + delta)}' "$project/src/TimingScript.sml"
}
build_timing TimingTheory
require_grep "^holbuild script-timing kind=tail seconds=.* longest-phrase=$(extent) " "$log"
sed -i '/^Theorem second/i #(LINE=100)' "$project/src/TimingScript.sml"
build_timing TimingTheory
require_grep "^holbuild script-timing kind=tail seconds=.* longest-phrase=$(extent) " "$log"
mv "$tmpdir/original.sml" "$project/src/TimingScript.sml"

cat > "$project/src/CompoundScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Compound";

Theorem first: T
Proof
  simp[]
QED

val slow = OS.Process.sleep (Time.fromMilliseconds 300);
local
Theorem second: T
Proof
  simp[]
QED
in
val _ = export_theory ();
end;
SML

build_timing CompoundTheory
compound_log=$project/.holbuild/logs/current/timings/CompoundTheory/build.log
require_grep '^holbuild script-timing kind=gap seconds=.* longest-phrase=9-9 ' "$compound_log"

expect_timing_failure() {
  if (cd "$project" && "$HOLBUILD_BIN" --json build --skip-checkpoints --retain-debug-artifacts TimingTheory) > "$tmpdir/failure.jsonl"; then
    echo "expected TimingTheory to fail" >&2
    exit 1
  fi
  require_grep "\"event\":\"error\".*$1" "$tmpdir/failure.jsonl"
  local failure_log=${log%/*}/instrumented-failure.log
  require_grep '^holbuild script-timing kind=gap seconds=.* longest-phrase=12-12 ' "$failure_log"
  require_no_grep '^holbuild script-timing kind=tail ' "$failure_log"
}

sed -i '/^Theorem second: T$/,/^QED$/s/simp\[\]/FAIL_TAC "timing proof failure"/' "$project/src/TimingScript.sml"
expect_timing_failure 'timing proof failure'
replace_once "$project/src/TimingScript.sml" 'FAIL_TAC "timing proof failure"' 'simp[]'

for failure in \
  'raise Fail "timing test failure"' \
  'Feedback.render_exn (mk_HOL_ERR "Timing" "fixture" "timing test failure")'
do
  sed -i '$d' "$project/src/TimingScript.sml"
  printf 'val _ = %s;\n' "$failure" >> "$project/src/TimingScript.sml"
  expect_timing_failure 'timing test failure'
  if [[ $failure == Feedback.* ]]; then
    require_grep 'child failure:\\nException raised at Timing\.fixture:' "$tmpdir/failure.jsonl"
  fi
done
