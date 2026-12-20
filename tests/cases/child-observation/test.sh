#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
source "$ROOT/tests/lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
mkdir "$tmpdir/bin"
cat > "$tmpdir/bin/hol" <<'SH'
#!/bin/sh
for last do :; done
exit "$last"
SH
chmod +x "$tmpdir/bin/hol"

cd "$ROOT"
if ! CHILD_TEST_DIR="$tmpdir" poly --error-exit --script /dev/stdin > "$tmpdir/test.log" 2>&1 <<'SML'
use "sml/holbuild-script.sml";
structure Cache = HolbuildBuildExecTheoryCache;
structure Base = HolbuildBuildExecBase;
val dir = valOf (OS.Process.getEnv "CHILD_TEST_DIR");
val tc = {holdir = dir, maxheap = NONE, kernel_variant = HolbuildToolchain.StandardKernel};
val options = {token = NONE, on_lease = fn _ => (), child_time = fn (start : LargeInt.int, stop) => stop - start,
               tools = NONE, scratch = [], ready = NONE, missing_loads = false, monitor = NONE};
val outer = ref Cache.unstarted_child;
val inner = ref Cache.unstarted_child;
fun input status = ("test", Cache.toolchain_base_context tc, [OS.Path.concat (dir, status)]);
fun run observation prepare name =
  Cache.run_hol_files_to_log_prepared options observation tc Cache.theory_child_oom_score
    dir dir prepare (name ^ ".log") NONE name;
fun outcome (observation : Cache.child_observation ref) =
  case !observation of
      {started = SOME started, launched_at = SOME launched, outcome = SOME {ended, status}} =>
        if started <= launched andalso launched <= ended then
          (ended, Posix.Process.fromStatus status)
        else raise Fail "child preparation, launch and end times are out of order"
    | _ => raise Fail "missing child observation";
fun outer_input () =
  let
    val started = valOf (#started (!outer))
    val _ = (run inner (fn () => input "7") "inner"; raise Fail "inner child succeeded")
            handle Base.Error _ => ()
    val _ =
      if #started (!outer) = SOME started andalso not (isSome (#outcome (!outer))) then ()
      else raise Fail "inner child overwrote the running outer child"
  in
    input "0"
  end;
val _ = run outer outer_input "outer";
val _ =
  case (outcome inner, outcome outer) of
      ((inner_end, Posix.Process.W_EXITSTATUS 0w7), (outer_end, Posix.Process.W_EXITED)) =>
        if inner_end <= outer_end then () else raise Fail "child end times are out of order"
    | _ => raise Fail "children did not retain their own exit statuses";
SML
then
  tail -n 40 "$tmpdir/test.log" >&2
  exit 1
fi
