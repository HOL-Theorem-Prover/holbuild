#!/usr/bin/env bash
# Remote child policy and selection of the module files produced by a worker.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
source "$ROOT/tests/lib.sh"
tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir"' EXIT
mkdir -p "$tmpdir/cache"
cat > "$tmpdir/store.sml" <<'SML'
use "sml/holbuild-script.sml";
structure Base = HolbuildBuildExecBase;
structure Modules = HolbuildBuildExecWorkerModules;
fun check message condition = if condition then () else raise Fail message;

fun policy remote = Base.module_policy {remote = remote, store = "/s", base_state = "/b"};
fun has text s = String.isSubstring text s;
val limit = "Meta.theoryModuleWriteLimit := 0";
val _ = check "a remote action can write modules" (has limit (policy true));
val _ = check "a remote action's limit is not capability-checked"
          (has "[\"configureTheoryModuleCache\", \"theoryModuleWriteLimit\"] then" (policy true));
val _ = check "the store is not configured"
          (has "configureTheoryModuleCache {directory = \\\"/s\\\", base_state = \\\"/b\\\"}" (policy true));

val _ = check "the remote key of a module changed"
          (Modules.module_remote_key {toolchain = "t", store = Base.module_store_id "/h1", wanted = "w", dat_sha256 = "d"} =
           HolbuildHash.string_sha256
             ("holbuild-theory-module-v2\ntoolchain=t\nstore=" ^ HolbuildHash.string_sha256 "/h1" ^
              "\nmodule=w\ndat-sha256=d\n"));

val sha = "0123456789abcdef0123456789abcdef01234567";
val expected = ["A-" ^ sha ^ ".pmo"];
val wanted = Modules.module_file_wanted expected;
val _ = check "an expected module was refused" (wanted ("3fa9-A-" ^ sha ^ ".pmo"));
val _ = List.app (fn file => check ("accepted " ^ file) (not (wanted file)))
          ["3fa9-B-" ^ sha ^ ".pmo",
           "3fa9-A-" ^ String.map (fn _ => #"0") sha ^ ".pmo",
           "3fa9-A-" ^ sha ^ ".pmo.tmp",
           "xyz-A-" ^ sha ^ ".pmo",
           "-A-" ^ sha ^ ".pmo",
           "A-" ^ sha ^ ".pmo",
           ".holbuild"];

SML
(cd "$ROOT" && HOLBUILD_CACHE="$tmpdir/cache" \
  "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$tmpdir/store.sml")
