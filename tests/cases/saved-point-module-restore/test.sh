#!/usr/bin/env bash
# Restoring a saved proof point downloads the theory modules its store lacks
# together, and keeps the ones it placed when another fails.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_test_server "$tmpdir" "${server_pid:-}" "$?"' EXIT
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server" "$tmpdir/control"
mkdir -p "$tmpdir/remote/cas"

cd "$SCRIPT_DIR/../../.."
HOLBUILD_CACHE=$tmpdir/cache RESTORE_URL=$remote_url RESTORE_REMOTE=$tmpdir/remote \
  RESTORE_CONTROL=$tmpdir/control "${HOLBUILD_POLY:-poly}" --script "$SCRIPT_DIR/restore.sml"
