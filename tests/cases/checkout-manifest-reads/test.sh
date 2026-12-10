#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir"' EXIT
mkdir "$tmpdir/hol"

cat > "$tmpdir/check.sml" <<'SML'
use "sml/holbuild-script.sml";

structure M = HolbuildManifestUtil
val tmp = valOf (OS.Process.getEnv "CHECKOUT_TEST_TMP")
val holdir = OS.Path.concat (tmp, "hol")
val manifest = HolbuildHolSharedCache.hol_source_manifest_for_holdir holdir
val original = HolbuildBuiltinManifests.empty_hol_manifest_text
fun write text = HolbuildFileUtil.write_text manifest text
fun read () = HolbuildProject.parse_builtin_holdir_at
  {manifest = HolbuildBuiltinManifests.holdir_manifest_name, root = holdir,
   artifact_root = tmp, graph_artifact_root = tmp, local_config = HolbuildProject.parse_local_config tmp}
fun require_conflict () =
  case M.checkout_reads () of
      M.ConflictingRead path => if path = manifest then () else raise Fail "unexpected conflicting manifest"
    | _ => raise Fail "conflicting manifest reads must prevent a checkout record"

val _ = M.track_checkout_reads ()
val _ = read ()
val _ = write original
val _ = read ()
val _ = require_conflict ()

val _ = M.track_checkout_reads ()
val _ = read ()
val _ = write (original ^ "\n# an intervening edit\n")
val _ = read ()
val _ = write original
val _ = read ()
val _ = require_conflict ()
SML
(cd "$HOLBUILD_ROOT" && CHECKOUT_TEST_TMP="$tmpdir" "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$tmpdir/check.sml")
