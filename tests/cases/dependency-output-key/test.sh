#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
write_simple_project "$tmpdir/project" output-key
for name in A B C Pair Top; do
  echo "val $name = ()" > "$tmpdir/project/src/$name.sml"
done
(cd "$HOLBUILD_ROOT" && KEY_TEST_PROJECT="$tmpdir/project" \
  "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$SCRIPT_DIR/key.sml")
