#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir"' EXIT
write_fake_poly "$tmpdir"
sed 's/RTS version: Fake-1.0/RTS version: Fake32-1.0/' "$tmpdir/poly" > "$tmpdir/poly-replacement"
chmod +x "$tmpdir/poly-replacement"

cat > "$tmpdir/check.sml" <<'SML'
use "sml/holbuild-script.sml";

structure Cache = HolbuildHolSharedCache
val poly = Cache.poly_command ()
val request = {git = "", rev = "test", kernel_variant = HolbuildHolToolchainConfig.StandardKernel}
val _ = Cache.track_poly_selection ()
val key = Cache.key request
val _ = if Option.isSome (Cache.selected_poly ()) then () else raise Fail "no selected executable"
val _ = OS.FileSys.rename {old = poly ^ "-replacement", new = poly}
val _ = if Cache.key request = key andalso not (Option.isSome (Cache.selected_poly ()))
        then () else raise Fail "a replacement executable inherited the cached version"
SML
(cd "$HOLBUILD_ROOT" && HOLBUILD_POLY="$tmpdir/poly" "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$tmpdir/check.sml")
