#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$here/../../lib.sh"
export PYTHONPATH="$here/../../lib${PYTHONPATH:+:$PYTHONPATH}"
tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp" "$?"' EXIT
write_simple_project "$tmp/project" hints
cd "$tmp/project"
python3 "$here/check.py" "$1" "$2"
