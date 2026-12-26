#!/usr/bin/env bash
# A saved run that starts before its plan is ready answers only for the plan it is then given.
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp" "$?"' EXIT
write_simple_project "$tmp/project" confirm-descriptor
# An input of the theory with the name that a fixed gate file would have.
printf '\n[actions.StepsTheory]\nextra_deps = ["src/holbuild-gate.release"]\n' >> "$tmp/project/holproject.toml"
: > "$tmp/project/src/holbuild-gate.release"
link_hol_toolchain_cache "$tmp/cache"
cd "$tmp/project"
holdir=$("$HOLBUILD_BIN" --cache-dir "$tmp/cache" buildhol)
python3 "$SCRIPT_DIR/check.py" "$HOLBUILD_BIN" "$tmp" "$holdir"
