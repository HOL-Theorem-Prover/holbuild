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

(cd "$project" && "$HOLBUILD_BIN" build --skip-checkpoints TimingTheory) > "$tmpdir/build.log" 2>&1 ||
  { cat "$tmpdir/build.log" >&2; exit 1; }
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
