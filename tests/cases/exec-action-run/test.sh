#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"

# Export runs with run-action --export-only, then run them as a worker would,
# with only the remote cache as input: exec-action runs the script in the
# context's root and publishes its declared outputs as one kind=run entry.

tmpdir=$(make_temp_dir)
cleanup() {
  local status=$?
  if [[ -n "${repair_pid:-}" ]]; then
    kill -TERM "$repair_pid" 2>/dev/null || true
    touch "$repair_release"
    wait "$repair_pid" || true
  fi
  cleanup_pids TERM "${second_pid:-}"
  cleanup_test_server "$tmpdir" "${server_pid:-}" "$status"
}
trap cleanup EXIT
unset HOLBUILD_REMOTE_CACHE_URL

remote_root=$tmpdir/remote
start_remote_cache_server "$remote_root" "$tmpdir/server" "$tmpdir/control"
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
mkdir -p "$project/src" "$project/testdata"
printf 'fixture\n' > "$project/testdata/value.txt"
printf 'manifest\n' > "$project/testdata/manifest.txt"
echo private > "$project/testdata/undeclared.txt"
echo ancestor > "$project/testdata/ancestor.txt"
cat > "$project/holproject.toml" <<TOML
$(write_schema2_prelude)
[project]
name = "run"

[build]
members = ["src"]

[actions.CTheory]
extra_inputs = ["testdata/manifest.txt", "testdata/value.txt"]
TOML
cat > "$project/src/AScript.sml" <<'SML'
Theory A
Ancestors bool

fun holbuild_extra_deps (_ : string list) = ()
val _ = holbuild_extra_deps ["../testdata/ancestor.txt"]

Theorem a_thm:
  T
Proof
  simp[]
QED
SML
cat > "$project/src/CScript.sml" <<'SML'
Theory C
Ancestors A

fun holbuild_extra_deps (_ : string list) = ()
val _ = holbuild_extra_deps ["../testdata/value.txt"]

Theorem c_thm:
  T
Proof
  ACCEPT_TAC a_thm
QED
SML
cat > "$project/src/helperLib.sml" <<'SML'
structure helperLib = struct val helper_value = 42 end
SML

runner=$tmpdir/runner
mkdir -p "$runner/data"
echo conf > "$runner/data/conf.txt"
cat > "$runner/run.sml" <<'SML'
fun env name = valOf (OS.Process.getEnv name);
fun write name text =
  let val out = TextIO.openOut (OS.Path.concat (env "HOLBUILD_RUN_OUTPUT_DIR", name))
  in TextIO.output (out, text); TextIO.closeOut out end;
val _ = load "CTheory";
val conf = let val i = TextIO.openIn "data/conf.txt" in TextIO.inputAll i before TextIO.closeIn i end;
val sourceDir = OS.Path.dir (env "HOLBUILD_RUN_SOURCE");
fun fixture name =
  let val i = TextIO.openIn (OS.Path.concat (sourceDir, "../testdata/" ^ name))
  in TextIO.inputAll i before TextIO.closeIn i end;
val _ = if fixture "value.txt" = "fixture\n" andalso fixture "manifest.txt" = "manifest\n"
  then () else raise Fail "wrong declared inputs";
val _ = if OS.FileSys.access (OS.Path.concat (sourceDir, "../testdata/undeclared.txt"), [])
  then raise Fail "undeclared input was shipped" else ();
val _ = if OS.FileSys.access (OS.Path.concat (sourceDir, "../testdata/ancestor.txt"), [])
  then raise Fail "ancestor input was shipped" else ();
val scratch = OS.FileSys.isDir (env "HOLBUILD_RUN_SCRATCH");
val _ = write "first"
  (String.concatWith "\n"
     [env "HOLBUILD_RUN_CONTEXT", env "HOLBUILD_RUN_CONTEXT_KEY", env "HOLBUILD_RUN_SOURCE",
      env "HOLBUILD_RUN_ROOT", Bool.toString scratch] ^ "\n");
val _ = write "second"
  (conf ^ Int.toString helperLib.helper_value ^ "\n" ^ Int.toString (length (Thm.hyp CTheory.c_thm)) ^ "\n");
SML
cat > "$runner/hol.sml" <<'SML'
fun env name = valOf (OS.Process.getEnv name);
fun write name text =
  let val out = TextIO.openOut (OS.Path.concat (env "HOLBUILD_RUN_OUTPUT_DIR", name))
  in TextIO.output (out, text); TextIO.closeOut out end;
val _ = write "first"
  (String.concatWith "\n" [env "HOLBUILD_RUN_CONTEXT", env "HOLBUILD_RUN_CONTEXT_KEY", env "HOLBUILD_RUN_SOURCE"] ^ "\n");
val _ = write "second" (Int.toString (length (Thm.hyp boolTheory.TRUTH)) ^ "\n");
SML
echo 'val _ = raise Fail "boom";' > "$runner/raise.sml"
cat > "$runner/one.sml" <<'SML'
val out = TextIO.openOut (OS.Path.concat (valOf (OS.Process.getEnv "HOLBUILD_RUN_OUTPUT_DIR"), "first"));
val _ = (TextIO.output (out, "only\n"); TextIO.closeOut out);
SML
echo 'val _ = OS.Process.sleep (Time.fromSeconds 300);' > "$runner/sleep.sml"
# Says it started, waits for the test's go, then fails as a script whose
# nested HOL was killed fails: it catches the error and exits 1.
cat > "$runner/oom.sml" <<'SML'
val dir = valOf (OS.Process.getEnv "HOLBUILD_RUN_OUTPUT_DIR");
val _ = TextIO.closeOut (TextIO.openOut (OS.Path.concat (dir, "oom-ready")));
fun wait 0 = raise Fail "no go from the test"
  | wait n =
      if OS.FileSys.access (OS.Path.concat (dir, "oom-go"), []) then ()
      else (OS.Process.sleep (Time.fromMilliseconds 100); wait (n - 1));
val _ = wait 1200;
val _ = raise Fail "the nested HOL child failed";
SML
# Fails as a script whose nested HOL Poly/ML ran out of store fails.
cat > "$runner/store.sml" <<'SML'
val padding = CharVector.tabulate (65530, fn _ => #"x");
val _ = List.app (fn _ => TextIO.output (TextIO.stdErr, padding)) [(), (), ()];
val _ = TextIO.output (TextIO.stdErr, "Run out of store - interrupting threads\n");
val _ = raise Fail "the nested HOL child failed";
SML
cat > "$runner/fifo.sml" <<'SML'
val dir = valOf (OS.Process.getEnv "HOLBUILD_RUN_OUTPUT_DIR");
val _ = Posix.FileSys.mkfifo (OS.Path.concat (dir, "first"), Posix.FileSys.S.irwxu);
val out = TextIO.openOut (OS.Path.concat (dir, "second"));
val _ = (TextIO.output (out, "x\n"); TextIO.closeOut out);
SML

# export SCRIPT [OPTION...] TARGET: prints "<run_key> <spec>".
export_run() {
  local script=$1
  shift
  exec_action_client run-action --export-only --script "$runner/$script" --output first --output second "$@" |
    awk '{ print $2, $3 }'
}

ac_file() {
  printf '%s/ac/%s' "$remote_root" \
    "$(exec_action_cache_key "$1")"
}
output_blob() {
  local hash
  hash=$(awk -v role="output:$2" '$1 == "blob" && $2 == role { print $3 }' "$(ac_file "$1")")
  [[ -n "$hash" ]] || { echo "no output $2 in the entry of $1" >&2; cat "$(ac_file "$1")" >&2; exit 1; }
  printf '%s/cas/%s' "$remote_root" "$hash"
}

exec_action_client build CTheory > /dev/null
exec_action_client build --dry-run CTheory > "$tmpdir/plan.txt"
key_c=$(plan_input_key "$tmpdir/plan.txt" CTheory)
[[ -n "$key_c" ]] || { cat "$tmpdir/plan.txt" >&2; exit 1; }

# A run in a project context: its entry names the context as its parent and
# holds both outputs, which hold what the script saw.
read -r run_key spec < <(export_run run.sml --support "$runner/data/conf.txt" --load helperLib run:CTheory)
require_grep '^context-input-layout=package-v1$' "$remote_root/cas/$spec"
# Successful runs made before declared-input staging must not be reused.
old_run_key=$(sed '1,/^run-text$/d; /^context-input-layout=/d' "$remote_root/cas/$spec" | sha256sum | cut -d' ' -f1)
[[ "$run_key" != "$old_run_key" ]]
run_exec_action_in_worker_dir run "$spec"
expect_exec_action run 0 status=built "input-key=$run_key"
# Only a theory action's root keeps its dependencies for the next one.
[[ ! -e "$tmpdir/worker-run/action" ]] || { echo "a run left its action root" >&2; exit 1; }
require_grep '^log=[0-9a-f]\{64\} [0-9]*$' "$tmpdir/run.result"
log_hash=$(result_log_hash "$tmpdir/run.result")
require_file "$remote_root/cas/$log_hash"
entry=$(ac_file "$run_key")
require_grep '^kind=run$' "$entry"
require_grep "^input_key=$run_key\$" "$entry"
require_grep "^parent $key_c\$" "$entry"
[[ $(grep -c '^blob output:' "$entry") -eq 2 ]] || { cat "$entry" >&2; exit 1; }
first=$(output_blob "$run_key" first)
second=$(output_blob "$run_key" second)
[[ $(sed -n 1p "$first") == run:CTheory ]] || { cat "$first" >&2; exit 1; }
[[ $(sed -n 2p "$first") == "$key_c" ]] || { cat "$first" >&2; exit 1; }
[[ $(sed -n 3p "$first") == "$tmpdir/worker-run/action/.holbuild/action-src/run/src/CScript.sml" ]] ||
  { cat "$first" >&2; exit 1; }
[[ $(sed -n 4p "$first") == "$tmpdir/worker-run/action" ]] || { cat "$first" >&2; exit 1; }
[[ $(sed -n 5p "$first") == true ]] || { cat "$first" >&2; exit 1; }
printf 'conf\n42\n0\n' | cmp - "$second"

# Run again, it is cached: no HOL, so no log.
run_exec_action_in_worker_dir run "$spec"
expect_exec_action run 0 status=cached "input-key=$run_key"
if grep -q '^log=' "$tmpdir/run.result"; then
  echo "a cached run uploaded a log" >&2
  exit 1
fi

# Only a successful GET establishes a cache hit.
echo 403 > "$tmpdir/control/cas-get-status-${first##*/}"
run_exec_action_in_worker_dir run-forbidden "$spec"
expect_exec_action run-forbidden 3 status=failed failure=unavailable
rm "$tmpdir/control/cas-get-status-${first##*/}"

# The action entry outlives its first blob. A new worker root changes the
# output bytes, so rerunning must replace the entry, not just restore CAS.
cp "$entry" "$tmpdir/run-dangling"
mv "$first" "$tmpdir/run-lost"
control=$tmpdir/control
ac=${entry##*/}
cp "$tmpdir/run-lost" "$control/cas-cached-${first##*/}"
cp "$entry" "$control/ac-stale-$ac"
touch "$control/refresh-checks"
run_exec_action_in_worker_dir run-repair "$spec"
expect_exec_action run-repair 0 status=built "input-key=$run_key"
require_no_file "$control/cas-cached-${first##*/}"
repaired_first=$(output_blob "$run_key" first)
[[ "$repaired_first" != "$first" ]]
require_grep "^$tmpdir/worker-run-repair/action\$" "$repaired_first"
cp "$entry" "$tmpdir/run-live"

main_url=$remote_url main_pid=$server_pid
start_remote_cache_server "$remote_root" "$tmpdir/server-peer"
peer_url=$remote_url second_pid=$server_pid
remote_url=$main_url server_pid=$main_pid
curl --fail --silent --show-error "$peer_url/cas/${repaired_first##*/}" |
  cmp - "$repaired_first"
cleanup_pids TERM "$second_pid"
second_pid=

# The newer entry wins even if the old output is still readable.
cp "$tmpdir/run-dangling" "$control/ac-stale-$ac"
cp "$tmpdir/run-lost" "$first"
: > "$tmpdir/server/requests.log"
run_exec_action_in_worker_dir run-newer "$spec"
expect_exec_action run-newer 0 status=cached "input-key=$run_key"
require_grep "^GET /cas/${repaired_first##*/}\$" "$tmpdir/server/requests.log"
cmp "$entry" "$tmpdir/run-live"
rm "$first"

# Both manifest and output can come from disk when the origin check fails.
mv "$entry" "$control/ac-stale-$ac"
mv "$repaired_first" "$control/cas-cached-${repaired_first##*/}"
echo 404 > "$control/ac-get-status-revalidate-$ac"
echo 503 > "$control/cas-head-status-${repaired_first##*/}"
HOLBUILD_TEST_CACHE_RETRY_DELAYS=1,1 run_exec_action_in_worker_dir run-origin-outage "$spec"
expect_exec_action run-origin-outage 0 status=cached "input-key=$run_key"
if grep -q 'retrying in' "$tmpdir/run-origin-outage.log"; then
  echo 'a complete disk hit retried the optional origin check' >&2
  exit 1
fi
echo 503 > "$control/ac-get-status-revalidate-$ac"
printf 'retry = 1\n' > "$tmpdir/curl-retry.conf"
: > "$tmpdir/server/requests.log"
: > "$control/no-cache-gets"
HOLBUILD_REMOTE_CACHE_CURL_CONFIG=$tmpdir/curl-retry.conf \
  run_exec_action_in_worker_dir run-origin-outage-cli "$spec"
expect_exec_action run-origin-outage-cli 0 status=cached "input-key=$run_key"
require_grep 'using the curl command' "$tmpdir/run-origin-outage-cli.log"
manifest_gets=$(grep -cFx "GET /ac/$ac" "$tmpdir/server/requests.log")
[[ $manifest_gets == 2 ]] || { echo "expected 2 manifest GETs, got $manifest_gets" >&2; exit 1; }
[[ $(grep -cFx "$ac" "$control/no-cache-gets") == 1 ]]
mv "$control/ac-stale-$ac" "$entry"
mv "$control/cas-cached-${repaired_first##*/}" "$repaired_first"
rm "$control/ac-get-status-revalidate-$ac" "$control/cas-head-status-${repaired_first##*/}" "$control/refresh-checks"

# A matching disk entry cannot confirm publication after rebuilding a lost blob.
mv "$entry" "$control/ac-stale-$ac"
for status in 404 503; do
  rm "$repaired_first"
  echo "$status" > "$control/ac-get-status-revalidate-$ac"
  : > "$tmpdir/server/requests.log"
  HOLBUILD_TEST_CACHE_RETRY_DELAYS='' run_exec_action_in_worker_dir run-repair "$spec"
  expect_exec_action run-repair 3 status=failed failure=unavailable
  require_grep "^$tmpdir/worker-run-repair/action\$" "$repaired_first"
  require_no_file "$entry"
  if grep -qFx "PUT /ac/$ac" "$tmpdir/server/requests.log"; then
    echo 'a disk-only entry authorized a manifest PUT' >&2
    exit 1
  fi
done
cmp "$control/ac-stale-$ac" "$tmpdir/run-live"
mv "$control/ac-stale-$ac" "$entry"
rm "$control/ac-get-status-revalidate-$ac"

start_repair_worker() {
  local name=$1 repair_dir=$tmpdir/worker-$1
  repair_release=$2
  mkdir -p "$repair_dir"
  link_hol_toolchain_cache "$repair_dir/cache"
  (
    cd "$repair_dir"
    export HOLBUILD_CACHE="$repair_dir/cache"
    exec "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --remote-cache "$remote_url" exec-action "$spec" \
      --cache-limit-gb 1000 --result "$tmpdir/$name.result"
  ) > "$tmpdir/$name.log" 2>&1 &
  repair_pid=$!
}

install_entry_during_publication() {
  local name=$1 from=$2 to=$3
  touch "$control/cas-put-enable"
  start_repair_worker "$name" "$control/cas-put-release"
  wait_for_log_count '^1$' "$control/cas-put-count" 1 30 "$repair_pid"
  cp "$from" "$to"
  touch "$repair_release"
  worker_status=0
  wait "$repair_pid" || worker_status=$?
  repair_pid=
  rm "$control/"{cas-put-enable,cas-put-release,cas-put-count}
}

# A cached negative response must not authorize overwriting an origin hit.
rm "$entry"
touch "$tmpdir/control/ac-stale-miss-$ac"
install_entry_during_publication run-stale-404 "$tmpdir/run-live" "$entry"
cmp "$entry" "$tmpdir/run-live"
expect_exec_action run-stale-404 3 status=failed failure=publish
require_grep 'publishstart:[0-9]' "$tmpdir/run-stale-404.result"
rm "$tmpdir/control/ac-stale-miss-$ac"

# The origin changes between the initial lookup and publication, while
# ordinary GETs still see the old entry.
cp "$tmpdir/run-dangling" "$entry"
cp "$tmpdir/run-dangling" "$control/ac-stale-$ac"
touch "$control/ac-stale-keep-$ac"
rm -f "$control/no-cache-gets"
install_entry_during_publication run-concurrent "$tmpdir/run-live" "$entry"
expect_exec_action run-concurrent 3 status=failed failure=publish
cmp "$entry" "$tmpdir/run-live"
[[ $(grep -cFx "$ac" "$control/no-cache-gets") -ge 2 ]]
rm "$control/ac-stale-$ac" "$control/ac-stale-keep-$ac"

# A corrupt origin response must not become permission to overwrite.
cp "$tmpdir/run-dangling" "$entry"
printf 'broken manifest\n' > "$tmpdir/bad-origin-entry"
install_entry_during_publication run-bad-entry "$tmpdir/bad-origin-entry" "$entry"
expect_exec_action run-bad-entry 3 status=failed failure=unavailable
require_grep 'publishstart:[0-9]' "$tmpdir/run-bad-entry.result"
printf 'broken manifest\n' | cmp - "$entry"

# A strict miss can hide a complete disk entry while origin validation fails.
# Preserve that entry if it appears just as a new result is being published.
rm "$entry"
echo 404 > "$control/ac-get-status-revalidate-$ac"
install_entry_during_publication run-outage-publish "$tmpdir/run-live" "$control/ac-stale-$ac"
expect_exec_action run-outage-publish 3 status=failed failure=unavailable
require_no_file "$entry"
cmp "$control/ac-stale-$ac" "$tmpdir/run-live"
rm "$control/ac-stale-$ac" "$control/ac-get-status-revalidate-$ac"

# A marked refusal prevents reuse. A refused CAS PUT must preserve the run entry.
cp "$tmpdir/run-live" "$entry"
touch "$control/refresh-checks"
echo 404 > "$control/cas-head-status-${repaired_first##*/}"
echo 404 > "$control/cas-get-status-${repaired_first##*/}"
echo 410 > "$control/cas-put-status-${repaired_first##*/}"
: > "$tmpdir/server/requests.log"
run_exec_action_in_worker_dir run-repair "$spec"
expect_exec_action run-repair 3 status=failed failure=publish
cmp "$entry" "$tmpdir/run-live"
require_grep "^HEAD /cas/${repaired_first##*/}\$" "$tmpdir/server/requests.log"
if grep -q "^GET /cas/${repaired_first##*/}\$" "$tmpdir/server/requests.log"; then
  echo 'a marked refusal fell back to GET' >&2
  exit 1
fi
rm "$control/refresh-checks" "$control/"cas-{head,get,put}-status-"${repaired_first##*/}"

# Rank two replicas for this entry. The first node holds the dangling
# manifest and the other holds a complete manifest with different outputs.
start_remote_cache_server "$tmpdir/remote-two" "$tmpdir/server-two" "$tmpdir/control-two"
second_url=$remote_url second_pid=$server_pid
remote_url=$main_url server_pid=$main_pid
mkdir -p "$tmpdir/remote-two/ac" "$tmpdir/remote-two/cas"
if [[ $(printf '%s:%s' "$main_url" "$ac" | sha256sum) > $(printf '%s:%s' "$second_url" "$ac" | sha256sum) ]]; then
  lost_root=$remote_root lost_control=$control live_root=$tmpdir/remote-two live_control=$tmpdir/control-two
else
  lost_root=$tmpdir/remote-two lost_control=$tmpdir/control-two live_root=$remote_root live_control=$control
fi
cp "$tmpdir/run-dangling" "$lost_root/ac/$ac"
cp "$tmpdir/run-live" "$live_root/ac/$ac"
remote_url=$main_url,$second_url
# The initial lookup finds the dangling preferred entry. The status
# overrides apply to the backup's different output during repair.
for status in 429 503; do
  for node_control in "$lost_control" "$live_control"; do
    printf '%s\n' "$status" > "$node_control/cas-get-status-${repaired_first##*/}"
  done
  run_exec_action_in_worker_dir "run-$status" "$spec"
  expect_exec_action "run-$status" 3 status=failed failure=unavailable
  require_grep 'publishstart:[0-9]' "$tmpdir/run-$status.result"
  cmp "$lost_root/ac/$ac" "$tmpdir/run-dangling"
  cmp "$live_root/ac/$ac" "$tmpdir/run-live"
done
for node_control in "$lost_control" "$live_control"; do
  rm "$node_control/cas-get-status-${repaired_first##*/}"
done

run_exec_action_in_worker_dir run-ring-conflict "$spec"
expect_exec_action run-ring-conflict 3 status=failed failure=publish
cmp "$lost_root/ac/$ac" "$tmpdir/run-dangling"
cmp "$live_root/ac/$ac" "$tmpdir/run-live"

# A transient preferred PUT must not overwrite an unread backup.
rm "$lost_root/ac/$ac"
printf '503\n' > "$lost_control/ac-put-status"
run_exec_action_in_worker_dir run-failover-conflict "$spec"
cmp "$live_root/ac/$ac" "$tmpdir/run-live"
expect_exec_action run-failover-conflict 3 status=failed failure=publish
require_grep 'publishstart:[0-9]' "$tmpdir/run-failover-conflict.result"

# The same failure can route a new publication to an empty backup.
rm "$live_root/ac/$ac"
run_exec_action_in_worker_dir run-failover-empty "$spec"
expect_exec_action run-failover-empty 0 status=built
require_file "$live_root/ac/$ac"
require_no_file "$lost_root/ac/$ac"
rm "$lost_control/ac-put-status"
cp "$tmpdir/run-dangling" "$lost_root/ac/$ac"
cp "$tmpdir/run-live" "$live_root/ac/$ac"

# The checksum can be correct while the inner manifest is invalid.
python3 - "$tmpdir/run-live" "$tmpdir/run-bad-inner" <<'PYTEST'
from hashlib import sha256
from pathlib import Path
from sys import argv

wrapper, marker, manifest = Path(argv[1]).read_bytes().partition(b"manifest-text-v1\n")
invalid = manifest.replace(b"kind=run\n", b"kind=bad\n")
old_hash = sha256(manifest).hexdigest().encode()
new_hash = sha256(invalid).hexdigest().encode()
Path(argv[2]).write_bytes(wrapper.replace(old_hash, new_hash) + marker + invalid)
PYTEST
cp "$tmpdir/run-bad-inner" "$live_root/ac/$ac"
run_exec_action_in_worker_dir run-ring-bad-inner "$spec"
expect_exec_action run-ring-bad-inner 3 status=failed failure=unavailable
cmp "$lost_root/ac/$ac" "$tmpdir/run-dangling"
cmp "$live_root/ac/$ac" "$tmpdir/run-bad-inner"
cp "$tmpdir/run-live" "$live_root/ac/$ac"

# Rebuilding the preferred entry's exact bytes restores its CAS blob
# but still conflicts with the backup's different result.
run_exec_action_in_worker_dir run "$spec"
expect_exec_action run 3 status=failed failure=publish
cmp "$lost_root/ac/$ac" "$tmpdir/run-dangling"
cmp "$live_root/ac/$ac" "$tmpdir/run-live"
rm -f "$remote_root/cas/${first##*/}" "$tmpdir/remote-two/cas/${first##*/}"

cancel_repair_worker() {
  kill -TERM "$repair_pid"
  sleep 0.2
  touch "$repair_release"
  worker_status=0
  wait "$repair_pid" || worker_status=$?
  repair_pid=
}

# Cancel during the second CAS check of the backup, after selection
# and before the final manifest read. Neither replica should be written.
mv "$repaired_first" "$tmpdir/run-cancel-blob"
gate=$live_control/download-gate-${repaired_first##*/}
touch "$gate-enable" "$gate-skip-first"
start_repair_worker run-cancel-repair "$gate-release"
wait_for_log_count '^observed$' "$gate-event" 1 30 "$repair_pid"
cancel_repair_worker
expect_exec_action run-cancel-repair 3 status=failed failure=unavailable
cmp "$lost_root/ac/$ac" "$tmpdir/run-dangling"
cmp "$live_root/ac/$ac" "$tmpdir/run-live"
rm "$gate-enable" "$gate-skip-first" "$gate-skipped" "$gate-release" "$gate-event"
mv "$tmpdir/run-cancel-blob" "$repaired_first"

# A backup can regain its CAS blob without any change to its manifest.
cp "$repaired_first" "$live_control/cas-then-${repaired_first##*/}"
rm -f "$remote_root/cas/${repaired_first##*/}" "$tmpdir/remote-two/cas/${repaired_first##*/}"
run_exec_action_in_worker_dir run-ring-restored "$spec"
expect_exec_action run-ring-restored 3 status=failed failure=publish
cmp "$lost_root/ac/$ac" "$tmpdir/run-dangling"
cmp "$live_root/ac/$ac" "$tmpdir/run-live"
require_file "$live_root/cas/${repaired_first##*/}"
if [[ ! -e "$repaired_first" ]]; then
  mv "$live_root/cas/${repaired_first##*/}" "$repaired_first"
fi

# A proxy can keep serving a cached CAS 404 after another publisher restores the blob.
for node_control in "$lost_control" "$live_control"; do
  touch "$node_control/cas-stale-miss-${repaired_first##*/}"
done
run_exec_action_in_worker_dir run-ring-stale-miss "$spec"
expect_exec_action run-ring-stale-miss 3 status=failed failure=publish
cmp "$lost_root/ac/$ac" "$tmpdir/run-dangling"
cmp "$live_root/ac/$ac" "$tmpdir/run-live"
for node_control in "$lost_control" "$live_control"; do
  rm "$node_control/cas-stale-miss-${repaired_first##*/}"
done

# After repair's replica inspection sees a dangling copy, a concurrent
# publisher replaces it. The subsequent read must protect the new entry.
cp "$tmpdir/run-dangling" "$live_root/ac/$ac"
cp "$tmpdir/run-live" "$live_control/ac-then-$ac"
run_exec_action_in_worker_dir run-ring-race "$spec"
expect_exec_action run-ring-race 3 status=failed failure=publish
cmp "$lost_root/ac/$ac" "$tmpdir/run-dangling"
cmp "$live_root/ac/$ac" "$tmpdir/run-live"

echo 507 > "$lost_control/ac-put-status"
run_exec_action_in_worker_dir run-repair "$spec"
expect_exec_action run-repair 3 status=failed failure=unavailable
cmp "$lost_root/ac/$ac" "$tmpdir/run-dangling"
cmp "$live_root/ac/$ac" "$tmpdir/run-live"
rm "$lost_control/ac-put-status"

cp "$tmpdir/run-dangling" "$live_root/ac/$ac"
echo 503 > "$live_control/ac-put-status"
put_count() {
  awk -v path="/ac/$ac" '$1 == "PUT" && $2 == path { count++ } END { print count+0 }' \
    "$tmpdir/server/requests.log" "$tmpdir/server-two/requests.log"
}
before=$(put_count)
HOLBUILD_REMOTE_CACHE_CURL_CONFIG=$tmpdir/curl-retry.conf run_exec_action_in_worker_dir run-repair "$spec"
expect_exec_action run-repair 3 status=failed failure=unavailable
require_grep 'using the curl command' "$tmpdir/run-repair.log"
[[ $(put_count) == "$((before + 1))" ]] || { echo "curl retried the repair PUT" >&2; exit 1; }
cmp "$lost_root/ac/$ac" "$tmpdir/run-dangling"
cmp "$live_root/ac/$ac" "$tmpdir/run-dangling"
rm "$live_control/ac-put-status"

# The same worker root makes the rerun match the complete replica.
cp "$tmpdir/run-live" "$live_root/ac/$ac"
run_exec_action_in_worker_dir run-repair "$spec"
expect_exec_action run-repair 0 status=built "input-key=$run_key"
cmp "$lost_root/ac/$ac" "$tmpdir/run-live"
cmp "$live_root/ac/$ac" "$tmpdir/run-live"
remote_url=$main_url

# The origin loses both the manifest and its blob while ordinary GETs
# still see the old manifest. The rerun reproduces the same output bytes.
rm "$entry" "$repaired_first"
cp "$tmpdir/run-live" "$control/ac-stale-$ac"

# Pause the conditional PUT's GET after the cold lookup and initial PUT check.
printf '%s\n' "$ac" > "$control/action-get-key"
printf '3\n' > "$control/action-get-skip"
touch "$control/action-get-enable"
start_repair_worker run-cancel-republish "$control/action-get-release"
wait_for_log_count '^4$' "$control/action-get-count" 1 30 "$repair_pid"
cancel_repair_worker
expect_exec_action run-cancel-republish 3 status=failed failure=unavailable
[[ ! -e "$entry" ]] || { echo "cancelled worker published the expired entry" >&2; exit 1; }
rm "$control/"{action-get-key,action-get-skip,action-get-enable,action-get-count,action-get-release}

run_exec_action_in_worker_dir run-repair "$spec"
expect_exec_action run-repair 0 status=built "input-key=$run_key"
cmp "$entry" "$tmpdir/run-live"

# Restore an identical result when the backup cannot serve the action entry.
cp "$tmpdir/run-live" "$lost_root/ac/$ac"
cp "$tmpdir/run-live" "$live_root/ac/$ac"
rm -f "$lost_root/cas/${repaired_first##*/}" "$live_root/cas/${repaired_first##*/}"
echo 503 > "$live_control/ac-get-status-$ac"
remote_url=$main_url,$second_url run_exec_action_in_worker_dir run-repair "$spec"
expect_exec_action run-repair 0 status=built "input-key=$run_key"
cmp "$lost_root/ac/$ac" "$tmpdir/run-live"
cmp "$live_root/ac/$ac" "$tmpdir/run-live"
if [[ ! -f "$repaired_first" ]]; then
  mv "$tmpdir/remote-two/cas/${repaired_first##*/}" "$repaired_first"
fi
rm "$live_control/ac-get-status-$ac"

# A changed context is a new run.
cat >> "$project/src/CScript.sml" <<'SML'

Theorem c_thm2:
  T
Proof
  simp[]
QED
SML
exec_action_client build CTheory > /dev/null
read -r run_key2 spec2 < <(export_run run.sml --support "$runner/data/conf.txt" --load helperLib run:CTheory)
[[ "$run_key2" != "$run_key" ]]
# A new entry can publish while either rank of a two-node ring is down.
for rank in primary backup; do
  rm -f "$(ac_file "$run_key2")"
  down=$(unreachable_cache_node "$main_url" "$(exec_action_cache_key "$run_key2")" "$rank")
  remote_url=$down,$main_url run_exec_action_in_worker_dir "run2-$rank" "$spec2"
  expect_exec_action "run2-$rank" 0 status=built "input-key=$run_key2"
  require_file "$(ac_file "$run_key2")"
done

# A run in a toolchain theory's context has no parent.
read -r hol_key hol_spec < <(export_run hol.sml hol:bool)
if grep -q '^context-input-layout=' "$remote_root/cas/$hol_spec"; then
  echo 'a toolchain context changed its input layout key' >&2
  exit 1
fi
# Its script waits for machine memory, behind a lease filling the budget for
# 5 s from when the worker starts waiting.  A script's wait is the driver's
# time in its record (holdriver), not a HOL child's admission (holadmit).
coop=$tmpdir/coop
mkdir -p "$coop"
printf '%s\n' $((2048 * 1024 * 1024)) > "$coop/lease-held"
(flock 9; touch "$tmpdir/lease-held"
 for _ in $(seq 1 600); do
   grep -qs 'waiting for machine memory' "$tmpdir/hol.log" && break
   sleep 0.1
 done
 sleep 5) 9< "$coop/lease-held" &
held_pid=$!
for _ in $(seq 1 100); do [[ -e "$tmpdir/lease-held" ]] && break; sleep 0.1; done
require_file "$tmpdir/lease-held"
run_exec_action_in_worker_dir hol "$hol_spec" --cooperate-dir "$coop" --machine-max-mem 2048 --child-charge 2048
wait "$held_pid"
expect_exec_action hol 0 status=built "input-key=$hol_key"
require_grep "waiting for machine memory" "$tmpdir/hol.log"
if grep -qE '^phase-ms=(.*,)?holadmit:' "$tmpdir/hol.result"; then
  echo "a run's wait for memory was reported as a HOL child's:" >&2; cat "$tmpdir/hol.result" >&2; exit 1
fi
grep -qE '^phase-ms=(.*,)?holdriver:([5-9][0-9]{3}|[0-9]{5,})(,|$)' "$tmpdir/hol.result" || {
  echo "a run's wait for memory is not in its holdriver:" >&2; cat "$tmpdir/hol.result" >&2; exit 1; }
if grep -q '^parent ' "$(ac_file "$hol_key")"; then
  echo "a toolchain context's entry has a parent" >&2
  cat "$(ac_file "$hol_key")" >&2
  exit 1
fi
hol_first=$(output_blob "$hol_key" first)
[[ $(sed -n 1p "$hol_first") == HOL:boolTheory ]] || { cat "$hol_first" >&2; exit 1; }
[[ $(sed -n 3p "$hol_first") == */boolScript.sml ]] || { cat "$hol_first" >&2; exit 1; }
printf '0\n' | cmp - "$(output_blob "$hol_key" second)"

# A consumer distinguishes a missing producer from an unreadable one.
read -r consumer_key consumer_spec < <(export_run hol.sml --input "$run_key:first" hol:bool)
mv "$entry" "$tmpdir/producer-entry"
run_exec_action_in_worker_dir producer-missing "$consumer_spec"
expect_exec_action producer-missing 3 status=failed failure=input-missing
mv "$tmpdir/producer-entry" "$entry"

printf '403\n' > "$control/ac-get-status-$ac"
run_exec_action_in_worker_dir producer-forbidden "$consumer_spec"
expect_exec_action producer-forbidden 3 status=failed failure=unavailable
rm "$control/ac-get-status-$ac"

mv "$entry" "$tmpdir/producer-entry"
printf 'broken manifest\n' > "$entry"
run_exec_action_in_worker_dir producer-corrupt "$consumer_spec"
expect_exec_action producer-corrupt 3 status=failed failure=unavailable
cp "$tmpdir/run-bad-inner" "$entry"
run_exec_action_in_worker_dir producer-bad-inner "$consumer_spec"
expect_exec_action producer-bad-inner 3 status=failed failure=unavailable
mv "$tmpdir/producer-entry" "$entry"

producer_blob=$(output_blob "$run_key" first)
printf '403\n' > "$control/cas-get-status-${producer_blob##*/}"
run_exec_action_in_worker_dir producer-blob-forbidden "$consumer_spec"
expect_exec_action producer-blob-forbidden 3 status=failed failure=unavailable
rm "$control/cas-get-status-${producer_blob##*/}"
mv "$producer_blob" "$tmpdir/producer-blob"
printf 'bad bytes' > "$producer_blob"
run_exec_action_in_worker_dir producer-blob-corrupt "$consumer_spec"
expect_exec_action producer-blob-corrupt 3 status=failed failure=unavailable
mv "$tmpdir/producer-blob" "$producer_blob"
require_no_file "$(ac_file "$consumer_key")"

# A script that raises, or leaves an output unwritten, fails as script, a
# final failure, and nothing is cached.
for script in raise one; do
  read -r key spec < <(export_run "$script.sml" hol:bool)
  run_exec_action_in_worker_dir "$script" "$spec"
  expect_exec_action "$script" 1 status=failed failure=script
  require_no_file "$(ac_file "$key")"
done
require_grep 'did not write its declared output second' "$tmpdir/one.log"

# A failed script during which the cgroup's OOM kill count rose lost a
# process to the OOM killer, as when a nested HOL it waits for is killed:
# memory, retried with more.  A count that stays put, however high, leaves
# the failure the script's.
events=$tmpdir/memory.events
printf 'oom 5\noom_kill 5\n' > "$events"
read -r key spec < <(export_run raise.sml hol:bool)
HOLBUILD_TEST_MEMORY_EVENTS=$events run_exec_action_in_worker_dir raise-counted "$spec"
expect_exec_action raise-counted 1 status=failed failure=script
if grep -q 'OOM killer' "$tmpdir/raise-counted.log"; then
  echo "a script failure with no new OOM kill was blamed on the OOM killer" >&2
  exit 1
fi

printf 'oom 0\noom_kill 0\n' > "$events"
read -r key spec < <(export_run oom.sml hol:bool)
( HOLBUILD_TEST_MEMORY_EVENTS=$events run_exec_action_in_worker_dir oom "$spec"; echo "$worker_status" > "$tmpdir/oom.status" ) &
oomer=$!
oom_output=$tmpdir/worker-oom/action/.holbuild/run-output
for _ in {1..1200}; do
  [[ -e "$oom_output/oom-ready" ]] && break
  sleep 0.1
done
[[ -e "$oom_output/oom-ready" ]] || { echo "the oom run never started" >&2; exit 1; }
printf 'oom 1\noom_kill 1\n' > "$events"
touch "$oom_output/oom-go"
wait "$oomer"
worker_status=$(< "$tmpdir/oom.status")
expect_exec_action oom 2 status=failed failure=memory memory-cause=kernel-oom
require_no_file "$(ac_file "$key")"
require_grep 'OOM killer killed a process of the action (cgroup oom_kill count 0 -> 1)' "$tmpdir/oom.log"
require_grep 'the nested HOL child failed' "$tmpdir/oom.log"

# The record says what the evidence of a memory failure was, so retries can
# be told apart: Poly/ML out of store here, the OOM killer above.
read -r key spec < <(export_run store.sml hol:bool)
run_exec_action_in_worker_dir store "$spec"
expect_exec_action store 2 status=failed failure=memory memory-cause=poly-out-of-store
require_grep 'Run out of store - interrupting threads' "$tmpdir/store.log"
if (( $(wc -c < "$tmpdir/store.log") > 70000 )); then
  echo "the failure message read the whole oversized child-log line" >&2
  exit 1
fi
if grep -q '^memory-cause=' "$tmpdir/raise-counted.result"; then
  echo "a script failure has a memory cause" >&2
  exit 1
fi

# An action's timeout marker takes precedence over memory evidence. A
# disk-full error without memory evidence still classifies as disk-full.
printf 'Run out of store - interrupting threads\n' > "$tmpdir/out-of-store.log"
printf 'No space left on device\n' > "$tmpdir/disk-full.log"
HOLBUILD_TEST_MEMORY_EVENTS=$events WORKER_TEST_DIR=$tmpdir poly --error-exit > "$tmpdir/timeout-classification.log" 2>&1 <<'SML' || {
val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";
open HolbuildBuildExecWorkerDiagnostics HolbuildBuildExecWorkerInputs;
val stage = valOf (OS.Process.getEnv "WORKER_TEST_DIR");
fun check (before_count, log, expected) =
  let
    val (kind, diagnostic) =
      classify_run_failure_with_status (true, SOME 9) stage (OS.Path.concat (stage, log))
        [before_count] "tactic timed out after 2.5s while building ATheory: slow_tac"
  in
    if kind = expected andalso String.isPrefix "tactic timed out" diagnostic andalso
       (before_count = 1 orelse String.isSubstring "OOM killer" diagnostic) then ()
    else raise Fail (log ^ ": expected " ^ failure_name expected ^ ", got " ^ failure_name kind ^
                     "\n" ^ diagnostic)
  end;
val _ = List.app check [(0, "missing.log", TacticTimeoutFailure),
                        (1, "out-of-store.log", TacticTimeoutFailure),
                        (0, "out-of-store.log", TacticTimeoutFailure),
                        (1, "missing.log", TacticTimeoutFailure),
                        (1, "disk-full.log", DiskFailure)];
val _ = OS.Process.exit OS.Process.success;
SML
  tail -n 40 "$tmpdir/timeout-classification.log" >&2
  exit 1
}

# An output that is not a regular file fails as script rather than blocking
# the worker on it.
read -r key spec < <(export_run fifo.sml hol:bool)
run_exec_action_in_worker_dir fifo "$spec"
expect_exec_action fifo 1 status=failed failure=script
require_no_file "$(ac_file "$key")"

# A spec whose run-loads differ from its run text's is rejected: the run key
# covers the loads.
read -r key spec < <(export_run run.sml --support "$runner/data/conf.txt" --load helperLib run:CTheory)
grep -v '^run-load ' "$remote_root/cas/$spec" > "$tmpdir/tampered-spec"
tampered=$(sha256sum "$tmpdir/tampered-spec" | awk '{ print $1 }')
cp "$tmpdir/tampered-spec" "$remote_root/cas/$tampered"
run_exec_action_in_worker_dir tampered "$tampered"
expect_exec_action tampered 4 status=failed failure=spec-rejected
require_grep 'the run-loads do not match the run text' "$tmpdir/tampered.log"
require_grep '^detail=.*the run-loads do not match the run text' "$tmpdir/tampered.result"
if grep -q '^log=' "$tmpdir/tampered.result"; then
  echo 'a rejected run spec uploaded a log' >&2
  exit 1
fi

# Runtime inputs stay in the staged package and cannot alias another input.
for malformed in escape duplicate; do
  python3 - "$remote_root/cas/$spec" "$tmpdir/tampered-spec" "$malformed" <<'PYTEST'
from pathlib import Path
import sys
src, dst, mode = sys.argv[1:]
text = Path(src).read_text()
line = next(line for line in text.splitlines() if line.startswith("file input "))
if mode == "escape":
    fields = line.split()
    fields[2] = "../outside.txt"
    text = text.replace(line, " ".join(fields), 1)
else:
    text = text.replace(line, line + "\n" + line, 1)
Path(dst).write_text(text)
PYTEST
  tampered=$(sha256sum "$tmpdir/tampered-spec" | awk '{ print $1 }')
  cp "$tmpdir/tampered-spec" "$remote_root/cas/$tampered"
  run_exec_action_in_worker_dir "$malformed" "$tampered"
  expect_exec_action "$malformed" 4 status=failed failure=spec-rejected
done
require_grep 'not a canonical action-src path' "$tmpdir/escape.log"
require_grep 'duplicate input paths' "$tmpdir/duplicate.log"

# The same remote-ineligible declaration is refused by run-action too.
echo outside > "$tmpdir/outside.txt"
cat > "$project/src/DScript.sml" <<'SML'
Theory D
Ancestors bool
fun holbuild_extra_deps (_ : string list) = ()
val _ = holbuild_extra_deps ["../../outside.txt"]
SML
if export_run run.sml run:DTheory > "$tmpdir/escape.out" 2> "$tmpdir/escape.err"; then
  echo "an escaping declared input was exported" >&2
  exit 1
fi
require_grep 'extra input ../outside.txt lies outside its package root' "$tmpdir/escape.err"
rm "$project/src/DScript.sml"

# A script past its timeout is killed with its process group.
read -r key spec < <(export_run sleep.sml --option timeout=5 hol:bool)
started=$SECONDS
( run_exec_action_in_worker_dir sleep "$spec"; echo "$worker_status" > "$tmpdir/sleep.status" ) &
sleeper=$!
# Its processes are seen while it runs, so their absence below means
# something.
for _ in {1..150}; do
  pgrep -f "$tmpdir/worker-sleep/action" > /dev/null && break
  sleep 0.1
done
pgrep -f "$tmpdir/worker-sleep/action" > /dev/null || { echo "the sleeping run was never seen" >&2; exit 1; }
wait "$sleeper"
worker_status=$(< "$tmpdir/sleep.status")
expect_exec_action sleep 1 status=failed failure=timeout
(( SECONDS - started < 120 )) || { echo "the timeout took $((SECONDS - started)) s" >&2; exit 1; }
require_no_file "$(ac_file "$key")"
for _ in {1..50}; do
  pgrep -f "$tmpdir/worker-sleep/action" > /dev/null || break
  sleep 0.1
done
if pgrep -af "$tmpdir/worker-sleep/action"; then
  echo "the timed-out run left processes behind" >&2
  exit 1
fi

# A declared fixture edit changes the context and run key without a script edit.
printf 'changed\n' > "$project/testdata/value.txt"
exec_action_client build CTheory > /dev/null
read -r fixture_key fixture_spec < <(export_run run.sml --support "$runner/data/conf.txt" --load helperLib run:CTheory)
[[ "$fixture_key" != "$run_key2" ]]
