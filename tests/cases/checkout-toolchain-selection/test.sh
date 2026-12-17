#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
cat > "$tmpdir/poly" <<'SH'
#!/bin/sh
printf 'Poly/ML 1.0 Release    RTS version: %s-old\n' "${0##*/}"
SH
sed 's/%s-old/%s-new/' "$tmpdir/poly" > "$tmpdir/poly-replacement"
chmod +x "$tmpdir/poly" "$tmpdir/poly-replacement"
ln -s poly "$tmpdir/poly-alias"

cat > "$tmpdir/check.sml" <<'SML'
use "sml/holbuild-script.sml";

structure Cache = HolbuildHolSharedCache
val poly = Cache.poly_executable_path ()
val request = {git = "", rev = "test", kernel_variant = HolbuildHolToolchainConfig.StandardKernel}
val marked = OS.Process.getEnv "CHECKOUT_MARKED" = SOME "1"
val _ = if marked then Cache.track_poly_selection () else ()
val key = OS.Path.file (OS.Path.dir (Cache.holdir_for_with_kernel request))
val _ = print (key ^ "\n")
val _ = if marked then
  (if Option.isSome (Cache.selected_poly ()) then () else raise Fail "no selected executable";
   OS.FileSys.rename {old = poly ^ "-replacement", new = poly};
   if OS.Path.file (OS.Path.dir (Cache.holdir_for_with_kernel request)) = key andalso not (Option.isSome (Cache.selected_poly ()))
   then () else raise Fail "a replacement executable inherited the cached version")
  else ()
SML
for marked in 0 1; do
  (cd "$HOLBUILD_ROOT" && CHECKOUT_MARKED=$marked HOLBUILD_POLY="$tmpdir/poly-alias" \
    "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$tmpdir/check.sml") > "$tmpdir/key-$marked"
done
diff -u "$tmpdir/key-0" "$tmpdir/key-1"
