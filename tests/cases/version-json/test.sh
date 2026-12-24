#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
# shellcheck source=../../lib.sh
source "$HOLBUILD_ROOT/tests/lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
cd "$tmpdir"

release=$("$HOLBUILD_BIN" --version)
"$HOLBUILD_BIN" --version --json > version.json 2> stderr
test ! -s stderr
python3 - "$release" <<'PY'
import json
from pathlib import Path
import re
import sys

line, = Path("version.json").read_text().splitlines()
version = json.loads(line)
assert set(version) == {
    "release", "api_version", "runtime", "manifest", "cutoff", "theory_manifest", "theory_handoff",
    "machine_plan", "generated_inputs", "theory_descriptor",
}
assert sys.argv[1] == f"holbuild {version['release']}"
assert re.fullmatch(r"\d+\.\d+\.\d+", version["release"])
assert type(version["api_version"]) is int and version["api_version"] == 1
assert type(version["machine_plan"]) is int and version["machine_plan"] == 3
assert version["generated_inputs"] is True
assert type(version["theory_descriptor"]) is int and version["theory_descriptor"] == 2
assert re.fullmatch("[a-f0-9]{64}", version["runtime"])
assert version["manifest"] == "holbuild-cache-action-v4"
assert type(version["cutoff"]) is int and version["cutoff"] == 1
assert version["theory_manifest"] == "5"
assert type(version["theory_handoff"]) is int and version["theory_handoff"] == 1
PY
