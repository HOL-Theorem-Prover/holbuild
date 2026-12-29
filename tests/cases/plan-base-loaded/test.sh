#!/usr/bin/env bash
# Naming a module that every HOL session starts with changes no saved state's key.
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp" "$?"' EXIT
write_simple_project "$tmp/project" plan-base-loaded
link_hol_toolchain_cache "$tmp/cache"
cd "$tmp/project"
holdir=$("$HOLBUILD_BIN" --cache-dir "$tmp/cache" buildhol)

# The same HOL without what holbuild wrote beside it later.
entry=$(dirname "$holdir")
for cache in bare moved; do
  bare=$tmp/$cache/hol-toolchains/$(basename "$entry")
  mkdir -p "$bare/analysers"
  ln -s "$entry"/* "$bare" 2> /dev/null || true
  ln -s "$entry"/analysers/* "$bare/analysers"
  ln -s "$tmp/cache/toolchain-trust" "$tmp/$cache/toolchain-trust"
done

python3 "$SCRIPT_DIR/check.py" "$HOLBUILD_BIN" "$tmp" "$holdir"
