#!/usr/bin/env bash
# A preparation replays the last checked script and saves states that the next edit resumes from.
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp" "$?"' EXIT
write_simple_project "$tmp/project" run-theory-prepare
link_hol_toolchain_cache "$tmp/cache"
cd "$tmp/project"
holdir=$("$HOLBUILD_BIN" --cache-dir "$tmp/cache" buildhol)
python3 "$SCRIPT_DIR/check.py" "$HOLBUILD_BIN" "$tmp" "$holdir"
