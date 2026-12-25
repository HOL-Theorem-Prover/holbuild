#!/usr/bin/env bash
# The child policy's theory-module lines, which writer outputs the worker
# moves into the host's module store, and that each child using a store
# marks it recently used for the cache sweeps.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
source "$ROOT/tests/lib.sh"
tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
mkdir -p "$tmpdir/cache"
for hol in h1 h2; do
  mkdir -p "$tmpdir/$hol/bin"
  printf '%s\n' "$hol" > "$tmpdir/$hol/bin/hol"
  : > "$tmpdir/$hol/bin/hol.state"
done
cat > "$tmpdir/store.sml" <<'SML'
use "sml/holbuild-script.sml";
structure Base = HolbuildBuildExecBase;
structure Modules = HolbuildBuildExecWorkerModules;
fun check message condition = if condition then () else raise Fail message;

fun policy read_only = Base.module_policy {read_only = read_only, store = "/s", base_state = "/b"};
fun has text s = String.isSubstring text s;
val limit = "Meta.theoryModuleWriteLimit := 0";
val _ = check "a read-only child can write modules" (has limit (policy true));
val _ = check "a read-only child's limit is not capability-checked"
          (has "[\"configureTheoryModuleCache\", \"theoryModuleWriteLimit\"] then" (policy true));
val _ = check "a writing child cannot write modules" (not (has limit (policy false)));
val _ = check "the store is not configured"
          (List.all (fn s => has "configureTheoryModuleCache {directory = \\\"/s\\\", base_state = \\\"/b\\\"}" s)
                    [policy true, policy false]);

structure CompilerSpecific = struct
  fun quietbind text =
    let
      val rest = ref (String.explode text)
      fun next () = case !rest of [] => NONE | c :: cs => (rest := cs; SOME c)
    in while not (null (!rest)) do PolyML.compiler (next, []) () end
end;
structure TheoryModules = struct val serial = ref 0 end;
fun first_serial () =
  (TheoryModules.serial := 0;
   CompilerSpecific.quietbind (policy false);
   !TheoryModules.serial);
val _ = check "two children can write a module under the same temporary name"
          (first_serial () <> first_serial ());

(* The HOL directories h1 and h2 sit beside the cache. *)
val tmpdir = OS.Path.dir (valOf (OS.Process.getEnv "HOLBUILD_CACHE"));
fun tc hol = {holdir = OS.Path.concat (tmpdir, hol), maxheap = NONE, kernel_variant = HolbuildToolchain.StandardKernel};
val h1 = #holdir (tc "h1");
val _ = check "two toolchains share a module store"
          (Base.module_store (tc "h1") <> Base.module_store (tc "h2"));
val _ = check "a toolchain's store is outside the stores directory"
          (OS.Path.dir (Base.module_store (tc "h1")) = Base.module_stores ());

val exact_id = HolbuildHash.string_sha256 (h1 ^ "\n" ^ HolbuildToolchain.toolchain_key (tc "h1"));
val _ = check "unexpected store path"
          (Base.module_store (tc "h1") = OS.Path.concat (Base.module_stores (), "v5-" ^ exact_id));
val _ = check "the remote key of a module changed"
          (HolbuildActionAuxKeys.module_remote_key {toolchain = "t", store = Base.module_store_id "/h1", wanted = "w", dat_sha256 = "d"} =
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

val policy_file = OS.Path.concat (valOf (OS.Process.getEnv "HOLBUILD_CACHE"), "policy.sml");
val store = Base.module_store (tc "h1");
val _ = OS.FileSys.mkDir (Base.module_stores ());
val _ = OS.FileSys.mkDir store;
val _ = OS.FileSys.setTime (store, SOME Time.zeroTime);
val _ = Base.write_child_policy_with {module_cache = false, pipelined = false} (tc "h1") policy_file;
val _ = check "a child without the module cache marked the store used"
          (OS.FileSys.modTime store = Time.zeroTime);
val _ = Base.write_child_policy_with {module_cache = true, pipelined = false} (tc "h1") policy_file;
val _ = check "a child using the store left it looking unused"
          (Time.> (OS.FileSys.modTime store, Time.zeroTime));

SML
(cd "$ROOT" && HOLBUILD_CACHE="$tmpdir/cache" \
  "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$tmpdir/store.sml")
