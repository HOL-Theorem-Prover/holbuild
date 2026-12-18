#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"
write_simple_project "$tmpdir/project" command-summary-utf8
cd "$tmpdir/project"

python3 - "${REAL_HOLBUILD_BIN:-$1}" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys

summary = Path("summary.json").resolve()
# One of the two offsets splits a lambda at the byte limit, regardless of
# the checkout path printed before the diagnostic.
for index, prefix in enumerate(("λ∧⇒", "λ∧⇒x", "λ∧⇒\\255after invalid byte")):
    theory = f"Failure{index}"
    Path(f"src/{theory}Script.sml").write_text(f"""Theory {theory}
Ancestors bool
Theorem bad:
  T
Proof
  FAIL_TAC "{prefix}{"λ" * 160}"
QED
""", encoding="utf-8")
    result = subprocess.run(
        ["sh", "-c", 'export HOLBUILD_COMMAND_RECORD_PID=$$; exec "$@"',
         "sh", sys.argv[1], "build", f"{theory}Theory"],
        env=dict(os.environ, HOLBUILD_COMMAND_RECORD=str(summary)),
        capture_output=True,
    )
    assert result.returncode == 1, result.stderr
    record = json.loads(summary.read_text(encoding="utf-8"))
    assert record["exit_code"] == 1 and record["local_hol_starts"] > 0, record
    failure, = record["failures"]
    assert failure["theory"] == f"{theory}Theory" and failure["theorem"] == "bad", failure
    assert "λ∧⇒" in failure["error"], failure
    if "after invalid byte" in prefix:
        assert "λ∧⇒�after invalid byte" in failure["error"], failure
    else:
        assert failure["error"].endswith("λ..."), failure
        assert len(failure["error"].encode("utf-8")) in (299, 300), failure
PY
