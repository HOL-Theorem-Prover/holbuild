#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/remote_exec.sh
source "$SCRIPT_DIR/../../lib/remote_exec.sh"

# run-action --remote-exec against a stub coordinator whose "workers" run
# each run with exec-action, sharing only the remote cache with the client,
# which then fetches every run's outputs.

tmpdir=$(make_temp_dir)
cleanup() {
  cleanup_pids TERM "${run_pid:-}" "${server_pid:-}" "${backup_pid:-}" "${coordinator_pid:-}"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT
unset HOLBUILD_REMOTE_CACHE_URL

remote_root=$tmpdir/remote
start_remote_cache_server "$remote_root" "$tmpdir/server" "$tmpdir/control"
use_case_cache "$tmpdir/cache"

# The stand-in for the workers: runs every action of the batch in a cache
# root and directory of their own, leaving each one's result for the stub
# to report; in a run batch a failed action doesn't stop the others.
state=$tmpdir/coordinator
mkdir -p "$state"
link_hol_toolchain_cache "$tmpdir/worker-cache"
mkdir -p "$tmpdir/worker-cwd"
cat > "$tmpdir/run-batch" <<SH
#!/usr/bin/env bash
set -eu
source "$SCRIPT_DIR/../../lib.sh"
cd "$tmpdir/worker-cwd"
# A worker that trusts no HOL repository rejects every spec.
untrusted=()
[[ ! -e "$state/untrusted" ]] || untrusted=(HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES=/unconfigured=master)
cache_urls="$remote_url"
if [[ -f "$state/cache-urls" ]]; then
  cache_urls=\$(cat "$state/cache-urls")
fi
awk '\$1 == "action" { print \$2, \$4, \$5 }' "\$1" | while read -r key spec theory; do
  echo "\$theory" >> "$state/ran"
  env "\${untrusted[@]}" HOLBUILD_CACHE="$tmpdir/worker-cache" HOLBUILD_REMOTE_CACHE_PREFERRED_URLS="$remote_url" "$HOLBUILD_BIN" --remote-cache "\$cache_urls" \
    exec-action "\$spec" --cache-limit-gb 1000 --result "$state/result-\$key" \
    >> "$tmpdir/worker.log" 2>&1 || true
  if [[ -e "$state/drop-log" ]]; then
    rm -f "$remote_root/cas/\$(result_log_hash "$state/result-\$key")"
  fi
  if [[ -e "$state/drop-stderr" ]]; then
    manifest="$remote_root/cas/\$(result_log_hash "$state/result-\$key")"
    rm "$remote_root/cas/\$(sed -n 's/^stderr=//p' "\$manifest")"
  fi
  if [[ -e "$state/bad-status" ]]; then
    result="$state/result-\$key"
    manifest="$remote_root/cas/\$(result_log_hash "\$result")"
    code=\$(cat "$state/bad-status")
    sed "s/^status=.*/status=exit \$code/" "\$manifest" > "$state/bad-manifest"
    read -r hash _ < <(sha256sum "$state/bad-manifest")
    bytes=\$(wc -c < "$state/bad-manifest")
    mv "$state/bad-manifest" "$remote_root/cas/\$hash"
    sed -i "s/^log=.*/log=\$hash \$bytes/" "\$result"
  fi
done
SH
chmod +x "$tmpdir/run-batch"
start_stub_coordinator "$state" "$tmpdir/run-batch"
export HOLBUILD_TEST_RETRY_DELAYS=0,0,0,0

project=$tmpdir/project
write_simple_project "$project" rr
write_action_theorem "$project" A bool a_thm 'simp[]'
write_action_theorem "$project" C A c_thm 'ACCEPT_TAC a_thm'
cat >> "$project/holproject.toml" <<'TOML'

[actions.CTheory]
extra_inputs = ["src/check-input.txt"]
TOML
printf 'declared check input\n' > "$project/src/check-input.txt"
sed -i '/^Ancestors A$/a Libs ReplayOutput' "$project/src/CScript.sml"
mkdir "$project/src/replay@2"
cat > "$project/src/replay@2/ReplayOutput.sml" <<'SML'
structure ReplayOutput = struct
  val _ = print "replayed ancestor stdout\n"
  val _ = TextIO.output (TextIO.stdErr, "replayed ancestor stderr\n")
end
SML

runner=$tmpdir/runner
mkdir -p "$runner"
# script NAME STAMP: a script that writes its context to its two outputs,
# and raises in A's context; each stamp is a new run key.
script() {
  cat > "$runner/$1" <<SML
(* $2 *)
fun env name = valOf (OS.Process.getEnv name);
fun write name text =
  let val out = TextIO.openOut (OS.Path.concat (env "HOLBUILD_RUN_OUTPUT_DIR", name))
  in TextIO.output (out, text); TextIO.closeOut out end;
val _ = if env "HOLBUILD_RUN_CONTEXT" = "rr:ATheory" then raise Fail "no A" else ();
val _ = write "first" (env "HOLBUILD_RUN_CONTEXT" ^ "\n");
val _ = write "second" (env "HOLBUILD_RUN_CONTEXT_KEY" ^ "\n");
SML
}
script run.sml 1

out=$tmpdir/out
run_action() {
  local name=$1 code=$2
  shift 2
  set +e
  exec_action_client run-action --outputs-dir "$out" "$@" \
    > "$tmpdir/$name.out" 2> "$tmpdir/$name.err"
  local status=$?
  set -e
  if [[ "$status" != "$code" ]]; then
    echo "$name exited $status, wanted $code" >&2
    cat "$tmpdir/$name.out" "$tmpdir/$name.err" >&2
    cat "$tmpdir/worker.log" >&2 2>/dev/null || true
    exit 1
  fi
}
run() {
  local name=$1 code=$2
  shift 2
  run_action "$name" "$code" --output first --output second "$@"
}
# line NAME CONTEXT STATUS: the run's line, and its run key printed.
line() {
  local key
  key=$(awk -v c="$2" '$1 == c { print $2 }' "$tmpdir/$1.out")
  grep -qx -- "$2 $key $3" "$tmpdir/$1.out" || {
    echo "$1 has no line '$2 <key> $3':" >&2
    cat "$tmpdir/$1.out" "$tmpdir/$1.err" >&2
    exit 1
  }
  echo "$key"
}
posts() { grep -c '^POST /v1/batches?' "$state/requests.log" || true; }
ac_file() {
  printf '%s/ac/%s' "$remote_root" \
    "$(exec_action_cache_key "$1")"
}

# Untimed root artifacts are valid run contexts. C is built here only:
# the remote cache lacks it until a run needs it.
(cd "$project" && "$HOLBUILD_BIN" build --skip-proof-steps CTheory > /dev/null)
metadata=$project/.holbuild/dep/rr/src/CScript.sml.key
require_grep '^proof_timeout=none$' "$metadata"
(cd "$project" && "$HOLBUILD_BIN" build --dry-run CTheory) > "$tmpdir/plan.txt"
key_c=$(plan_input_key "$tmpdir/plan.txt" CTheory)
[[ -n "$key_c" ]] || { cat "$tmpdir/plan.txt" >&2; exit 1; }
require_grep "^input_key=$key_c$" "$metadata"
require_no_file "$(ac_file "$key_c")"

run hol 0 --remote-exec "$coordinator" --script "$runner/run.sml" hol:bool
hol_key=$(line hol HOL:boolTheory done)
[[ $(< "$out/HOL/boolTheory/KEY") == "$hol_key" ]]
[[ $(< "$out/HOL/boolTheory/CONTEXT") == HOL:boolTheory ]]
[[ $(< "$out/HOL/boolTheory/first") == HOL:boolTheory ]]
require_no_file "$out/HOL/boolTheory/LOG"
require_grep '^POST /v1/batches?class=run&join=true ' "$state/requests.log"
python3 - "$state/result-$hol_key" <<'PY'
import pathlib,sys
fields=dict(line.split('=',1) for line in pathlib.Path(sys.argv[1]).read_text().splitlines() if '=' in line)
timings=dict(item.split(':',1) for item in fields['phase-ms'].split(','))
assert 'rebuilt' not in timings, timings
for phase in ('hol','publish','log'):
    assert int(timings[phase+'end']) >= int(timings[phase+'start']), timings
assert int(timings['finished']) >= int(timings['started'])
PY

# Two targets, one cached: only the other is submitted, with the profile;
# C's entry is published from the local cache first.
touch "$state/hold"
run two 0 --remote-exec "$coordinator" --profile p1 --script "$runner/run.sml" rr:CTheory hol:bool &
run_pid=$!
wait_for_log_count ' rr:CTheory$' "$state/b2.batch" 1 30 "$run_pid"
script other.sml other
run concurrent 0 --script "$runner/other.sml" hol:bool
concurrent_key=$(line concurrent HOL:boolTheory done)
[[ $(< "$out/HOL/boolTheory/KEY") == "$concurrent_key" ]]
rm "$state/hold"
wait "$run_pid"
run_pid=
[[ $(line two HOL:boolTheory cached) == "$hol_key" ]]
[[ $(< "$out/HOL/boolTheory/KEY") == "$hol_key" ]]
c_run=$(line two rr:CTheory done)
require_grep '^POST /v1/batches?class=run&profile=p1&join=true ' "$state/requests.log"
[[ $(grep -c ' rr:CTheory$' "$state/b2.batch") -eq 1 ]]
if grep -q 'HOL:boolTheory' "$state/b2.batch"; then
  echo "a cached run was submitted" >&2
  exit 1
fi
require_file "$(ac_file "$key_c")"
[[ $(< "$out/rr/CTheory/KEY") == "$c_run" ]]
[[ $(< "$out/rr/CTheory/CONTEXT") == "rr:CTheory@$key_c" ]]
[[ $(< "$out/rr/CTheory/first") == rr:CTheory ]]
[[ $(< "$out/rr/CTheory/second") == "$key_c" ]]
require_grep '^proof_timeout=none$' "$metadata"
# Workers fetch the specs from the remote cache: none is left in the project.
if find "$project/.holbuild/run-specs" -type f 2>/dev/null | grep .; then
  echo "run-action --remote-exec left its uploaded specs" >&2; exit 1
fi

# An unreadable entry leaves the other cached and submitted targets usable.
before=$(posts)
unreadable=$(ac_file "$c_run")
unreadable_status=$tmpdir/control/ac-get-status-${unreadable##*/}
for response in 403 503 corrupt; do
  out=$tmpdir/out-$response
  uncached=()
  case "$response" in
    403) uncached=(rr:ATheory); printf '403\n' > "$unreadable_status" ;;
    503) printf '503\n' > "$unreadable_status" ;;
    corrupt)
      mv "$unreadable" "$tmpdir/run-entry"
      printf 'broken manifest\n' > "$unreadable"
      ;;
  esac
  run "unreadable-$response" 75 --remote-exec "$coordinator" --script "$runner/run.sml" \
    hol:bool rr:CTheory "${uncached[@]}"
  [[ $(line "unreadable-$response" HOL:boolTheory cached) == "$hol_key" ]]
  [[ $(line "unreadable-$response" rr:CTheory missing) == "$c_run" ]]
  [[ $(< "$out/HOL/boolTheory/KEY") == "$hol_key" ]]
  [[ $(< "$out/HOL/boolTheory/first") == HOL:boolTheory ]]
  if [[ "$response" == 403 ]]; then
    line unreadable-403 rr:ATheory "failed script" > /dev/null
  fi
  if [[ "$response" == corrupt ]]; then
    mv "$tmpdir/run-entry" "$unreadable"
  else
    rm "$unreadable_status"
  fi
done
[[ $(posts) == "$((before + 1))" ]]

before=$(posts)
blob=$(awk '$1 == "blob" && $2 == "output:first" { print $3 }' "$unreadable")
[[ -n "$blob" ]]
blob_status=$tmpdir/control/cas-get-status-$blob
echo 403 > "$blob_status"
run unreadable-blob 75 --remote-exec "$coordinator" --script "$runner/run.sml" rr:CTheory
[[ $(line unreadable-blob rr:CTheory missing) == "$c_run" ]]
[[ $(posts) == "$before" ]]
rm "$blob_status"
out=$tmpdir/out

# --fetch-only fetches what the cache holds and submits nothing, without a
# coordinator; what it lacks is missing.
rm -rf "$out"
before=$(posts)
run fetch 0 --fetch-only --script "$runner/run.sml" rr:CTheory
[[ $(line fetch rr:CTheory cached) == "$c_run" ]]
[[ $(< "$out/rr/CTheory/first") == rr:CTheory ]]
run fetch-missing 0 --fetch-only --script "$runner/other.sml" rr:CTheory
other_run=$(line fetch-missing rr:CTheory missing)
[[ $(posts) == "$before" ]]
require_grep '^proof_timeout=none$' "$metadata"

# --held runs are neither fetched nor, with a coordinator, submitted.
rm -rf "$out"
printf '%s\n' "$c_run" > "$tmpdir/held"
run held-fetch 0 --fetch-only --held "$tmpdir/held" --script "$runner/run.sml" rr:CTheory hol:bool
[[ $(line held-fetch rr:CTheory held) == "$c_run" ]]
line held-fetch HOL:boolTheory cached > /dev/null
[[ ! -e "$out/rr/CTheory" ]]
[[ $(< "$out/HOL/boolTheory/first") == HOL:boolTheory ]]
printf '%s\n' "$other_run" > "$tmpdir/held"
run held-run 0 --remote-exec "$coordinator" --held "$tmpdir/held" --script "$runner/other.sml" rr:CTheory
[[ $(line held-run rr:CTheory held) == "$other_run" ]]
[[ $(posts) == "$before" ]]
[[ ! -e "$out/rr/CTheory" ]]

# An exact-runtime run neither hits the semantic-only artifact nor runs
# on a worker with some other runtime. All three paths use the same key.
toolchain_exact=$(cd "$project" && "$HOLBUILD_BIN" plan --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["toolchain"]["exact_key"])')
before=$(posts)
run exact 0 --remote-exec "$coordinator" --toolchain-exact "$toolchain_exact" --script "$runner/run.sml" hol:bool
exact_key=$(line exact HOL:boolTheory done)
[[ $exact_key != "$hol_key" ]]
run exact-repeat 0 --remote-exec "$coordinator" --toolchain-exact "$toolchain_exact" --script "$runner/run.sml" hol:bool
[[ $(line exact-repeat HOL:boolTheory cached) == "$exact_key" ]]
run exact-fetch 0 --fetch-only --toolchain-exact "$toolchain_exact" --script "$runner/run.sml" hol:bool
[[ $(line exact-fetch HOL:boolTheory cached) == "$exact_key" ]]
[[ $(posts) == "$((before + 1))" ]]

other_toolchain=$(printf '%064d' 0)
run wrong-runtime 0 --remote-exec "$coordinator" --toolchain-exact "$other_toolchain" --script "$runner/run.sml" hol:bool
wrong_key=$(line wrong-runtime HOL:boolTheory "failed spec-rejected")
require_grep "run requires exact HOL toolchain $other_toolchain, worker has $toolchain_exact" "$state/result-$wrong_key"
require_no_file "$(ac_file "$wrong_key")"
run wrong-fetch 0 --fetch-only --toolchain-exact "$other_toolchain" --script "$runner/run.sml" hol:bool
[[ $(line wrong-fetch HOL:boolTheory missing) == "$wrong_key" ]]

# Outputs that can't be written are an error, not a missing run; every
# target still gets its line.
saved_out=$out
out=$tmpdir/unwritable-out
mkdir -p "$out"
touch "$out/rr"
run unwritable 1 --fetch-only --script "$runner/run.sml" hol:bool rr:CTheory
require_grep 'could not create' "$tmpdir/unwritable.err"
line unwritable HOL:boolTheory cached > /dev/null
line unwritable rr:CTheory missing > /dev/null
[[ $(< "$out/HOL/boolTheory/first") == HOL:boolTheory ]]
require_no_file "$out/HOL/boolTheory/LOG"
out=$saved_out

# One run of a batch fails its script: the other is done all the same, and
# the command ends 0. --closure adds C's ancestry, A.
script mixed.sml 2
run mixed 0 --remote-exec "$coordinator" --closure --script "$runner/mixed.sml" rr:CTheory
mixed_failed=$(line mixed rr:ATheory "failed script")
[[ $(< "$out/rr/ATheory/KEY") == "$mixed_failed" ]]
[[ $(< "$out/rr/ATheory/CONTEXT") == rr:ATheory@* ]]
require_grep 'no A' "$out/rr/ATheory/LOG"
require_grep 'holbuild: exec-action failed:' "$out/rr/ATheory/LOG"
line mixed rr:CTheory done > /dev/null
[[ $(wc -l < "$tmpdir/mixed.out") -eq 2 ]]

# A context neither cache holds is refused; the others still run.
cat > "$project/src/DScript.sml" <<'SML'
Theory D
Ancestors A

Theorem d_thm:
  T
Proof
  ACCEPT_TAC a_thm
QED
SML
script refused.sml 3
run refused 1 --remote-exec "$coordinator" --script "$runner/refused.sml" rr:DTheory hol:bool
require_grep 'rr:DTheory is not in the local or remote cache for its current inputs; build it first' "$tmpdir/refused.err"
line refused rr:DTheory missing > /dev/null
line refused HOL:boolTheory done > /dev/null

# A coordinator that refuses the batch, or whose stream stays down, can't
# take it: 75. A cancelled batch is 1.
script fresh.sml 4
touch "$state/refuse"
run refuse 75 --remote-exec "$coordinator" --script "$runner/fresh.sml" hol:bool
line refuse HOL:boolTheory missing > /dev/null
rm "$state/refuse"
touch "$state/down"
run down 75 --remote-exec "$coordinator" --script "$runner/fresh.sml" hol:bool
require_grep 'is left running' "$tmpdir/down.err"
rm "$state/down"
touch "$state/cancelled"
run cancelled 1 --remote-exec "$coordinator" --script "$runner/fresh.sml" hol:bool
require_grep 'cancelled' "$tmpdir/cancelled.err"
rm "$state/cancelled"

# Only explicit --remote-only requires a coordinator.
run no-coordinator 0 --script "$runner/fresh.sml" hol:bool
run no-coordinator-remote-only 75 --remote-only --script "$runner/fresh.sml" hol:bool

# Following a remote batch must leave the project available to local builds.
# hold keeps the event stream open after the action's done event.
script concurrent.sml concurrent
touch "$state/hold"
(cd "$project" && exec "$HOLBUILD_BIN" --remote-cache "$remote_url" run-action \
  --outputs-dir "$out" --output first --output second --remote-exec "$coordinator" \
  --script "$runner/concurrent.sml" rr:CTheory) \
  > "$tmpdir/concurrent.out" 2> "$tmpdir/concurrent.err" &
run_pid=$!
for _ in {1..600}; do
  grep -q 'remote rr:CTheory: done' "$tmpdir/concurrent.err" && break
  kill -0 "$run_pid" 2>/dev/null || break
  sleep 0.1
done
require_grep 'remote rr:CTheory: done' "$tmpdir/concurrent.err"
kill -0 "$run_pid"
require_no_file "$project/.holbuild/locks/project.lock.owner"
python3 - "$project/.holbuild/locks/project.lock" <<'PYLOCK'
import fcntl
import sys

with open(sys.argv[1], "r+") as lock:
    fcntl.lockf(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
PYLOCK
exec_action_client build CTheory > "$tmpdir/concurrent-build.log" 2>&1 || {
  cat "$tmpdir/concurrent-build.log" >&2
  exit 1
}
require_grep '^proof_timeout=2.5$' "$metadata"
require_grep "^input_key=$key_c$" "$metadata"
kill -0 "$run_pid"
rm "$state/hold"
wait "$run_pid"
unset run_pid
concurrent_key=$(line concurrent rr:CTheory done)
[[ $(< "$out/rr/CTheory/KEY") == "$concurrent_key" ]]
[[ $(< "$out/rr/CTheory/first") == rr:CTheory ]]

# Strengthening the build's timeout contract leaves existing run keys valid.
run fetch-timed 0 --fetch-only --script "$runner/run.sml" rr:CTheory
[[ $(line fetch-timed rr:CTheory cached) == "$c_run" ]]

# A failed run replaces earlier successful outputs in the same directory.
cat > "$runner/fails.sml" <<'SML'
raise Fail "failed after success";
SML
run failed 0 --remote-exec "$coordinator" --script "$runner/fails.sml" rr:CTheory hol:bool
for context in rr:CTheory HOL:boolTheory; do
  failed_key=$(line failed "$context" "failed script")
  dir=$out/${context/:/\/}
  [[ $(< "$dir/KEY") == "$failed_key" ]]
  [[ $(< "$dir/CONTEXT") == "$context" || $(< "$dir/CONTEXT") == "$context@$key_c" ]]
  require_grep 'failed after success' "$dir/LOG"
  require_no_file "$dir/first"
  require_no_file "$dir/second"
done

# Losing the diagnostic preserves the known failure, clears stale files,
# and warns rather than reporting fleet unavailability.
run before-missing-log 0 --fetch-only --script "$runner/run.sml" rr:CTheory
require_file "$out/rr/CTheory/first"
touch "$state/drop-log"
run missing-log 0 --remote-exec "$coordinator" --script "$runner/fails.sml" rr:CTheory
rm "$state/drop-log"
missing_key=$(line missing-log rr:CTheory "failed script")
[[ $(< "$out/rr/CTheory/KEY") == "$missing_key" ]]
[[ $(< "$out/rr/CTheory/CONTEXT") == "rr:CTheory@$key_c" ]]
require_grep 'could not fetch the log of failed run rr:CTheory' "$tmpdir/missing-log.err"
require_no_file "$out/rr/CTheory/LOG"
require_no_file "$out/rr/CTheory/first"
require_no_file "$out/rr/CTheory/second"

# A run the worker rejects before any HOL runs has no log; its reason
# reaches the client with the failure.
cat > "$runner/untrusted.sml" <<'SML'
val _ = "a run no worker trusts";
SML
touch "$state/untrusted"
run untrusted 0 --remote-exec "$coordinator" --script "$runner/untrusted.sml" rr:CTheory
rm "$state/untrusted"
untrusted_key=$(line untrusted rr:CTheory "failed spec-rejected")
require_grep '^detail=exec-action HOL repository is not trusted by this worker: ' "$state/result-$untrusted_key"
if grep -q '^log=' "$state/result-$untrusted_key"; then
  echo 'a rejected run uploaded a log' >&2
  exit 1
fi
require_grep 'holbuild: remote rr:CTheory: failed (spec-rejected: exec-action HOL repository is not trusted by this worker: ' \
  "$tmpdir/untrusted.err"

# Streamed scripts keep output bytes apart, including their own exit code.
streams() {
  local name=$1 code=$2
  shift 2
  run_action "$name" "$code" --remote-exec "$coordinator" --remote-only --streams --priority 6 "$@" hol:bool
}
stream_dir=$out/HOL/boolTheory
for code in 0 1 75 125 137 255; do
  cat > "$runner/exit-$code.sml" <<SML
val _ = (TextIO.output (TextIO.stdOut, "out\\n"); TextIO.flushOut TextIO.stdOut);
val _ = (TextIO.output (TextIO.stdErr, "err\\n"); TextIO.flushOut TextIO.stdErr);
val _ = Posix.Process.exit (Word8.fromInt $code);
SML
  streams "exit-$code" 0 --script "$runner/exit-$code.sml"
  [[ $(< "$stream_dir/STATUS") == "exit $code" ]]
  cmp "$stream_dir/STDOUT" <(printf 'out\n')
  cmp "$stream_dir/STDERR" <(printf 'err\n')
  end=done
  [[ $code == 0 ]] || end='failed script'
  key=$(line "exit-$code" HOL:boolTheory "$end")
  require_no_file "$(ac_file "$key")"
  require_grep '^option streams=true$' "$remote_root/cas/$(awk -v k="$key" '$2 == k {print $4}' "$state"/*.batch)"
done
require_grep '^POST /v1/batches?class=run&priority=6 ' "$state/requests.log"
before=$(posts)
streams repeat 0 --script "$runner/exit-0.sml"
[[ $(posts) == "$((before + 1))" ]]
[[ $(line repeat HOL:boolTheory done) == "$(line exit-0 HOL:boolTheory done)" ]]
cmp "$stream_dir/STDOUT" <(printf 'out\n')

if [[ -w /proc/self/oom_score_adj ]]; then
  for mode in tracked timed untimed; do
    cat > "$runner/oom-score.sml" <<SML
val input = TextIO.openIn "/proc/self/oom_score_adj";
val score = TextIO.inputAll input before TextIO.closeIn input;
val output = TextIO.openOut
  (OS.Path.concat (valOf (OS.Process.getEnv "HOLBUILD_RUN_OUTPUT_DIR"), "$mode"));
val _ = (TextIO.output (output, score); TextIO.closeOut output; print score);
SML
    options=(--output "$mode")
    score_file=$stream_dir/$mode
    case $mode in
      tracked) options=(--streams); score_file=$stream_dir/STDOUT ;;
      timed) options+=(--option timeout=60) ;;
    esac
    run_action "oom-score-$mode" 0 --remote-exec "$coordinator" --remote-only \
      --script "$runner/oom-score.sml" "${options[@]}" hol:bool
    line "oom-score-$mode" HOL:boolTheory done > /dev/null
    require_grep '^200$' "$score_file"
  done
fi

cat > "$runner/timeout.sml" <<'SML'
val _ = (print "partial\n"; TextIO.flushOut TextIO.stdOut);
val _ = OS.Process.sleep (Time.fromSeconds 60);
SML
streams timeout 0 --script "$runner/timeout.sml" --option timeout=2
line timeout HOL:boolTheory "failed timeout" > /dev/null
[[ $(< "$stream_dir/STATUS") == timeout ]]
cmp "$stream_dir/STDOUT" <(printf 'partial\n')

touch "$state/drop-log"
streams no-streams 75 --script "$runner/exit-1.sml"
rm "$state/drop-log"
line no-streams HOL:boolTheory missing > /dev/null
require_no_file "$stream_dir/STATUS"

touch "$state/drop-stderr"
streams no-stderr 75 --script "$runner/exit-1.sml"
rm "$state/drop-stderr"
line no-stderr HOL:boolTheory missing > /dev/null
require_no_file "$stream_dir/STATUS"

for code in 0junk 100000000000000000000; do
  printf '%s\n' "$code" > "$state/bad-status"
  streams "bad-status-$code" 75 --script "$runner/exit-0.sml"
  line "bad-status-$code" HOL:boolTheory missing > /dev/null
  require_no_file "$stream_dir/STATUS"
done
rm "$state/bad-status"

cat > "$runner/oom.sml" <<'SML'
val _ = TextIO.output (TextIO.stdErr, "Run out of store - interrupting threads\n");
val _ = Posix.Process.exit 0w1;
SML
streams oom 0 --script "$runner/oom.sml"
oom_key=$(line oom HOL:boolTheory 'failed memory')
require_grep 'Run out of store' "$stream_dir/LOG"
require_no_file "$stream_dir/STATUS"
oom_log=$(result_log_hash "$state/result-$oom_key")

# The deadline while queued may retain a diagnostic from an earlier attempt.
# Replay the coordinator's final snapshot without running another worker.
cat > "$state/on-submit" <<SH
batch=\$(ls "$state"/*.batch | sort -V | tail -n 1)
key=\$(awk '\$1 == "action" {print \$2}' "\$batch")
cat > "\${batch%.batch}.events" <<EOF
{"type":"action","input_key":"\$key","theory":"HOL:boolTheory","state":"cancelled","last_failure":"memory","log_sha256":"$oom_log","attempts":1}
{"type":"batch","state":"failed","failure":"deadline: still running after 12 h"}
EOF
SH
streams queued 75 --script "$runner/oom.sml"
rm "$state/on-submit"
line queued HOL:boolTheory 'failed queued-timeout' > /dev/null
[[ $(< "$stream_dir/STATUS") == queued-timeout ]]
[[ ! -s "$stream_dir/STDOUT" && ! -s "$stream_dir/STDERR" ]]
require_no_file "$stream_dir/LOG"

cat > "$runner/stage.sml" <<'SML'
fun query name =
  if Option.isSome (#lookupStruct PolyML.globalNameSpace name) then "already loaded"
  else (load name; "loaded") handle _ => "absent";
val result = map query ["CTheory", "DTheory", "UnknownTheory"];
val output = TextIO.openOut (OS.Path.concat (valOf (OS.Process.getEnv "HOLBUILD_RUN_OUTPUT_DIR"), "report"));
val _ = (List.app (fn s => TextIO.output (output, s ^ "\n")) result; TextIO.closeOut output);
SML
staged() {
  local name=$1 code=$2
  shift 2
  run_action "$name" "$code" --remote-exec "$coordinator" --remote-only --output report \
    --script "$runner/stage.sml" --stage rr:C "$@" hol:bool
}
staged stage 0 --stage arithmeticTheory --stage DTheory --stage UnknownTheory
require_grep 'omitting staged theory rr:DTheory' "$tmpdir/stage.err"
require_grep 'omitting staged theory UnknownTheory' "$tmpdir/stage.err"
cmp "$stream_dir/report" <(printf 'loaded\nabsent\nabsent\n')
staged stage-repeat 0 --stage hol:arithmetic --stage DTheory --stage UnknownTheory
[[ $(line stage-repeat HOL:boolTheory cached) == "$(line stage HOL:boolTheory done)" ]]

(cd "$project" && "$HOLBUILD_BIN" build --skip-proof-steps DTheory >/dev/null)
staged stage-now-present 0 --stage arithmeticTheory --stage DTheory --stage UnknownTheory
[[ $(line stage-now-present HOL:boolTheory done) != "$(line stage HOL:boolTheory done)" ]]
cmp "$stream_dir/report" <(printf 'loaded\nloaded\nabsent\n')

write_action_theorem "$project" Evicted A evicted_thm 'simp[]'
(cd "$project" && "$HOLBUILD_BIN" build --skip-proof-steps EvictedTheory >/dev/null)
cat > "$state/on-submit" <<SH
batch=\$(ls "$state"/*.batch | sort -V | tail -n 1)
spec=\$(awk '\$1 == "action" {print \$4}' "\$batch")
key=\$(sed -n 's/^stage=rr:EvictedTheory@//p' "$remote_root/cas/\$spec")
source "$SCRIPT_DIR/../../lib.sh"
rm "$remote_root/ac/\$(exec_action_cache_key "\$key")"
SH
streams evicted 75 --script "$runner/exit-0.sml" --stage EvictedTheory
rm "$state/on-submit"
line evicted HOL:boolTheory 'failed input-missing' > /dev/null
require_no_file "$stream_dir/STATUS"

# Compare both check paths against the same built theories and HOL runtime.
check_case() {
  local name=$1 expected=$2
  shift 2
  local status=0
  (
    cd "${check_cwd:-$project}" || exit
    export HOLBUILD_COMMAND_RECORD="$tmpdir/$name.local.json" HOLBUILD_COMMAND_RECORD_PID="$BASHPID"
    exec "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --quiet check "$@"
  ) > "$tmpdir/$name.local.out" 2> "$tmpdir/$name.local.err" || status=$?
  [[ $status == "$expected" ]] || { cat "$tmpdir/$name.local.err" >&2; return 1; }
  check_remote "$name" "$expected" "$@"
}
check_remote() {
  local name=$1 expected=$2
  shift 2
  local status=0
  (
    cd "${check_cwd:-$project}" || exit
    export HOLBUILD_COMMAND_RECORD="$tmpdir/$name.json" HOLBUILD_COMMAND_RECORD_PID="$BASHPID"
    exec "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --quiet --remote-cache "$remote_url" \
      check "$@" --remote-exec "$coordinator" --remote-only --priority 5
  ) > "$tmpdir/$name.fleet.out" 2> "$tmpdir/$name.fleet.err" || status=$?
  [[ $status == "$expected" ]] || { cat "$tmpdir/$name.fleet.err" "$tmpdir/worker.log" >&2; return 1; }
  require_grep '"local_hol_starts":[[:space:]]*0,' "$tmpdir/$name.json"
  # The prebuild reports its own elapsed time and fleet activity.
  diff -u <(sed '/^holbuild finished in /d' "$tmpdir/$name.local.out") \
          <(sed '/^holbuild finished in /d' "$tmpdir/$name.fleet.out")
  diff -u "$tmpdir/$name.local.err" <(sed '/^holbuild: remote execution: nothing to build remotely$/d' "$tmpdir/$name.fleet.err")
}

write_action_theorem "$project" B A b_thm 'ACCEPT_TAC a_thm'
status=0
(cd "$project" && "$HOLBUILD_BIN" --quiet check --remote-only --fingerprint MissingTheory) \
  > "$tmpdir/no-check-coordinator.out" 2> "$tmpdir/no-check-coordinator.err" || status=$?
[[ $status == 1 ]]
require_grep 'needs --remote-exec' "$tmpdir/no-check-coordinator.err"
check_case shared 0 --fingerprint CTheory BTheory
require_grep '^POST /v1/batches?class=run&priority=5&join=true ' "$state/requests.log"
[[ $(grep -c $'^fingerprint\tATheory\ttheorem\ta_thm\t' "$tmpdir/shared.fleet.out") == 1 ]]
check_case clean 0 --with-fingerprints CTheory:c_thm
require_grep '"local_hol_starts":[[:space:]]*1,' "$tmpdir/clean.local.json"
clean_key=$(python3 - "$tmpdir/clean.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as record:
    last_action = json.load(record)["fleet_actions"][-1]["action"]
print(last_action["input_key"])
PY
)
require_grep '^phase-ms=.*holcpu:[0-9][0-9]*' "$state/result-$clean_key"
require_grep '^peak-rss-mb=[1-9][0-9]*$' "$state/result-$clean_key"
before=$(posts)
check_remote clean 0 --with-fingerprints CTheory:c_thm
[[ $(posts) == "$before" ]]

cat > "$project/src/FindingScript.sml" <<'SML'
Theory Finding
Ancestors bool

val _ = save_thm ("finding_thm", ASSUME boolSyntax.T);
SML
before=$(posts)
for index in {1..32}; do
  write_action_theorem "$project" "UnselectedCheckFixture$index" bool unused_thm 'simp[]'
done
selectors=()
for _ in {1..64}; do
  selectors+=(CTheory:c_thm)
done
check_case finding 1 --with-fingerprints "${selectors[@]}" FindingTheory:finding_thm
[[ $(posts) == "$((before + 2))" ]]
require_grep 'undischarged hypotheses' "$tmpdir/finding.fleet.out"

# Both uploads should fit even when the project inventory grows independently of the selectors.
batches=$(python3 - "$tmpdir/finding.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as record:
    batches = json.load(record)["fleet_batches"]
assert len(batches) == 2, batches
print(*batches, sep="\n")
PY
)
while IFS= read -r batch; do
  spec=$(awk '$1 == "action" {print $4}' "$state/$batch.batch")
  script_size=$(awk '$1 == "script" {print $3}' "$remote_root/cas/$spec")
  if [[ -z "$script_size" || "$script_size" -ge 32768 ]]; then
    echo "Fingerprint check uploaded an oversized script: ${script_size:-unknown} bytes" >&2
    exit 1
  fi
done <<< "$batches"
check_case missing-thm 1 --with-fingerprints CTheory:missing
require_grep 'theorem not found: CTheory.missing' "$tmpdir/missing-thm.fleet.err"

cat >> "$project/holproject.toml" <<'TOML'

[run]
loads = ["Observer"]
TOML
cat > "$project/src/Observer.sml" <<'SML'
structure Observer = struct
  val input = TextIO.openIn "check-input.txt"
  val _ = print (TextIO.inputAll input)
  val _ = TextIO.closeIn input
  val _ = print ("C already loaded: " ^
    Bool.toString (isSome (#lookupStruct PolyML.globalNameSpace "CTheory")) ^ "\n")
  val _ = TextIO.output (TextIO.stdErr, "error in load " ^ OS.FileSys.getDir () ^ "/check-input.txt")
end
SML
check_cwd="$project/src" check_case checkpoint 0 --fingerprint CTheory
require_grep '^declared check input$' "$tmpdir/checkpoint.fleet.out"
require_grep '^C already loaded: true$' "$tmpdir/checkpoint.fleet.out"
mv "$project/.holbuild/checkpoints" "$tmpdir/saved-checkpoints"
check_cwd="$project/src" check_case base 0 --fingerprint CTheory
require_grep '^C already loaded: false$' "$tmpdir/base.fleet.out"
cat > "$project/src/Observer.sml" <<'SML'
structure Observer = struct
  val _ = raise Fail "observer load error"
end
SML
check_case load-error 1 --with-fingerprints CTheory:c_thm
grep -q 'observer load error' "$tmpdir/load-error.fleet.out" "$tmpdir/load-error.fleet.err"

cat > "$project/src/Observer.sml" <<'SML'
structure Observer = struct
  val _ = print "configured load from a separate artifact directory\n"
end
SML
mkdir "$tmpdir/artifacts"
check_cwd="$tmpdir/artifacts" HOLBUILD_SOURCE_DIR="$project" check_case artifact-dir 0 --fingerprint CTheory
require_grep '^configured load from a separate artifact directory$' "$tmpdir/artifact-dir.fleet.out"

dep=$tmpdir/fingerprint-dependency
write_simple_project "$dep" fingerprint-dependency
write_action_theorem "$dep" DepFirst bool dep_first_thm 'simp[]'
write_action_theorem "$dep" DepSecond DepFirst dep_second_thm 'ACCEPT_TAC dep_first_thm'
dep_rev=$(init_git_repo "$dep")
project=$tmpdir/fingerprint-root
write_simple_project "$project" fingerprint-root
cat >> "$project/holproject.toml" <<TOML

[dependencies.fingerprint-dependency]
git = "$dep"
rev = "$dep_rev"
TOML
check_case dependency 0 --with-fingerprints DepFirstTheory DepSecondTheory
require_grep '^DepSecondTheory: clean' "$tmpdir/dependency.fleet.out"
project=$tmpdir/project

# Stop during input hydration, before HOL exists. The driver must not
# launch the script or publish its result after the transfer finishes.
script interrupted.sml interrupted
exec_action_client run-action --export-only --script "$runner/interrupted.sml" --output first --output second hol:bool \
  > "$tmpdir/interrupted-spec.txt"
read -r context interrupted_key interrupted_spec < "$tmpdir/interrupted-spec.txt"
python3 - "$HOLBUILD_BIN" "$remote_url" "$interrupted_spec" "$tmpdir" <<'PYTEST'
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

binary, url, spec, temp = sys.argv[1:]
binary = os.environ.get("REAL_HOLBUILD_BIN", binary)
root = Path(temp)
control = root / "control"
(control / "action-get-enable").touch()
with (root / "interrupted.log").open("w") as log:
    process = subprocess.Popen(
        [binary, "--remote-cache", url, "exec-action", spec, "--share-heaps",
         "--cache-limit-gb", "1000", "--result", str(root / "interrupted.result")],
        env={**os.environ, "HOLBUILD_CACHE": str(root / "worker-cache")},
        stdout=log, stderr=log,
    )
    try:
        for event in ["action-get-count", "download-event"]:
            deadline = time.monotonic() + 60
            while not (control / event).exists():
                if process.poll() is not None or time.monotonic() > deadline:
                    raise AssertionError(f"run never reached {event}")
                time.sleep(0.01)
            if event == "action-get-count":
                (control / "download-enable").touch()
                (control / "action-get-release").touch()
        process.send_signal(signal.SIGTERM)
        (control / "download-release").touch()
        assert process.wait(timeout=15) != 0, "cancelled run succeeded"
    finally:
        (control / "download-release").touch()
        (control / "action-get-release").touch()
        if process.poll() is None:
            process.kill()
        process.wait()
PYTEST
require_grep '^status=failed$' "$tmpdir/interrupted.result"
require_grep '^failure=unavailable$' "$tmpdir/interrupted.result"
require_no_file "$(ac_file "$interrupted_key")"

# Run inputs enter the key in order. Content names and producer names are
# understood by the local and fleet runners, which see the same staged data.
for payload in one two three; do
  cat > "$runner/produce-$payload.sml" <<SML
fun write name text =
  let val out = TextIO.openOut (OS.Path.concat (valOf (OS.Process.getEnv "HOLBUILD_RUN_OUTPUT_DIR"), name))
  in TextIO.output (out, text); TextIO.closeOut out end;
val _ = (write "piece" "$payload"; write "marker" "marker");
SML
  run_action "fleet-$payload" 0 --remote-exec "$coordinator" --output marker --output piece --script "$runner/produce-$payload.sml" hol:bool
  line "fleet-$payload" HOL:boolTheory done > "$tmpdir/$payload.key"
  run_action "local-$payload" 0 --output marker --output piece --script "$runner/produce-$payload.sml" hol:bool
  [[ $(line "local-$payload" HOL:boolTheory done) == "$(< "$tmpdir/$payload.key")" ]]
done
cat > "$runner/combine.sml" <<'SML'
fun path var name = OS.Path.concat (valOf (OS.Process.getEnv var), name);
fun read name =
  let val input = TextIO.openIn (path "HOLBUILD_RUN_INPUT_DIR" name)
  in TextIO.inputAll input before TextIO.closeIn input end;
val out = TextIO.openOut (path "HOLBUILD_RUN_OUTPUT_DIR" "combined");
val _ = (TextIO.output (out, read "1" ^ read "2"); TextIO.closeOut out);
SML
one=$(< "$tmpdir/one.key")
two=$(printf two | sha256sum | cut -d' ' -f1)
three=$(< "$tmpdir/three.key")
one_entry=$tmpdir/cache/actions/$one/manifest
one_blob=$(printf one | sha256sum | cut -d' ' -f1)
stale_blob=$(printf expired | sha256sum | cut -d' ' -f1)
marker=$(printf marker | sha256sum | cut -d' ' -f1)
old_marker=$(printf old-marker | sha256sum | cut -d' ' -f1)
one_ac=$(exec_action_cache_key "$one")
stale=$tmpdir/stale
mkdir -p "$stale/actions/$one" "$stale/blobs" "$stale/cas"
sed -e "s/$one_blob/$stale_blob/" -e "s/$marker/$old_marker/" "$one_entry" > "$stale/actions/$one/manifest"
printf expired > "$stale/blobs/$stale_blob"
printf old-marker > "$stale/blobs/$old_marker"
cp "$stale/blobs/$old_marker" "$remote_root/cas/$old_marker"
cp "$stale/blobs/$old_marker" "$tmpdir/cache/blobs/$old_marker"
python3 "$SCRIPT_DIR/../../fixtures/remote_cache_entry.py" "$stale" "$one" "$stale/cas" "$stale/entry"

before=$(posts)
cp "$stale/entry" "$tmpdir/control/ac-stale-$one_ac"
run_action repaired-hit 0 --remote-exec "$coordinator" --output marker --output piece --script "$runner/produce-one.sml" hol:bool
[[ $(line repaired-hit HOL:boolTheory cached) == "$one" ]]
[[ $(posts) == "$before" ]]
cmp "$out/HOL/boolTheory/piece" <(printf one)

cp "$stale/entry" "$tmpdir/control/ac-stale-$one_ac"
run_action repaired-fetch 0 --fetch-only --output marker --output piece --script "$runner/produce-one.sml" hol:bool
[[ $(line repaired-fetch HOL:boolTheory cached) == "$one" ]]
cmp "$out/HOL/boolTheory/piece" <(printf one)

main_url=$remote_url main_pid=$server_pid
backup_root=$tmpdir/backup
start_remote_cache_server "$backup_root" "$tmpdir/backup-server"
backup_url=$remote_url backup_pid=$server_pid
remote_url=$main_url server_pid=$main_pid
mkdir -p "$backup_root/ac"
mv "$(ac_file "$one")" "$backup_root/ac/$one_ac"
cp "$stale/entry" "$tmpdir/control/ac-stale-$one_ac"
HOLBUILD_REMOTE_CACHE_PREFERRED_URLS=$main_url remote_url=$main_url,$backup_url \
  run_action repaired-backup 0 --remote-exec "$coordinator" --output marker --output piece \
    --script "$runner/produce-one.sml" hol:bool
[[ $(line repaired-backup HOL:boolTheory cached) == "$one" ]]
[[ $(posts) == "$before" ]]
cmp "$out/HOL/boolTheory/piece" <(printf one)
# The preferred origin may still hold a dangling manifest even after
# another replica has accepted the rebuilt result. A broken outer wrapper
# on the preferred node likewise cannot hide the readable backup.
for damage in dangling corrupt; do
  if [[ $damage == dangling ]]; then
    cp "$stale/entry" "$(ac_file "$one")"
  else
    printf 'broken manifest\n' > "$(ac_file "$one")"
  fi
  HOLBUILD_REMOTE_CACHE_PREFERRED_URLS=$main_url remote_url=$main_url,$backup_url \
    run_action "backup-$damage" 0 --remote-exec "$coordinator" --output marker --output piece \
      --script "$runner/produce-one.sml" hol:bool
  [[ $(line "backup-$damage" HOL:boolTheory cached) == "$one" ]]
  [[ $(posts) == "$before" ]]
  cmp "$out/HOL/boolTheory/piece" <(printf one)
done

# A dependent must restage the surviving marker together with the piece
# recovered from the backup, even when the preferred entry never changes.
cp "$stale/entry" "$(ac_file "$one")"
printf '%s\n' "$main_url,$backup_url" > "$state/cache-urls"
{ printf '(* backup producer *)\n'; cat "$runner/combine.sml"; } > "$runner/combine-backup.sml"
HOLBUILD_REMOTE_CACHE_PREFERRED_URLS=$main_url remote_url=$main_url,$backup_url \
  run_action combine-backup 0 --remote-exec "$coordinator" --script "$runner/combine-backup.sml" \
    --output combined --input "$one:marker" --input "$one:piece" hol:bool
line combine-backup HOL:boolTheory done > /dev/null
cmp "$out/HOL/boolTheory/combined" <(printf markerone)
rm "$state/cache-urls"
mv "$backup_root/ac/$one_ac" "$(ac_file "$one")"

# A damaged proxy wrapper must be revalidated even without a backup.
before=$(posts)
printf 'broken manifest\n' > "$tmpdir/control/ac-stale-$one_ac"
run_action revalidated-wrapper 0 --remote-exec "$coordinator" --output marker --output piece \
  --script "$runner/produce-one.sml" hol:bool
[[ $(line revalidated-wrapper HOL:boolTheory cached) == "$one" ]]
[[ $(posts) == "$before" ]]
cmp "$out/HOL/boolTheory/piece" <(printf one)
mv "$(ac_file "$one")" "$tmpdir/valid-wrapper"
printf 'broken manifest\n' > "$(ac_file "$one")"
run_action unreadable-wrapper 75 --remote-exec "$coordinator" --output marker --output piece \
  --script "$runner/produce-one.sml" hol:bool
[[ $(posts) == "$before" ]]
mv "$tmpdir/valid-wrapper" "$(ac_file "$one")"

# A proxy can retain a negative CAS response after the bytes are restored.
# Retry the same manifest through each download path without submitting a run.
touch "$tmpdir/control/cas-stale-miss-$one_blob"
run_action revalidated-listed 0 --remote-exec "$coordinator" --output marker --output piece \
  --script "$runner/produce-one.sml" hol:bool
[[ $(line revalidated-listed HOL:boolTheory cached) == "$one" ]]
[[ $(posts) == "$before" ]]
cmp "$out/HOL/boolTheory/piece" <(printf one)

mv "$(ac_file "$one")" "$tmpdir/listed-entry"
sed "/^blob $one_blob /d" "$tmpdir/listed-entry" > "$(ac_file "$one")"
for transport in native cli no-zstd gzip; do
  (
    case $transport in
      cli) export HOLBUILD_TEST_LIBCURL=libholbuild-test-no-such-curl.so ;;
      no-zstd) export HOLBUILD_TEST_LIBZSTD=libholbuild-test-no-such-zstd.so ;;
      gzip) touch "$tmpdir/control/cas-gzip-$one_blob" ;;
    esac
    run_action "revalidated-unlisted-$transport" 0 --remote-exec "$coordinator" --output marker --output piece \
      --script "$runner/produce-one.sml" hol:bool
    [[ $(line "revalidated-unlisted-$transport" HOL:boolTheory cached) == "$one" ]]
    [[ $(posts) == "$before" ]]
    cmp "$out/HOL/boolTheory/piece" <(printf one)
  )
done
rm "$tmpdir/control/cas-stale-miss-$one_blob" "$tmpdir/control/cas-gzip-$one_blob"
# A descriptor from a rejected wrapper must not constrain a later unlisted fetch.
sed "s/^blob $one_blob .*/blob $one_blob 0/" "$tmpdir/listed-entry" > "$tmpdir/control/ac-stale-$one_ac"
run_action revalidated-stale-size 0 --remote-exec "$coordinator" --output marker --output piece \
  --script "$runner/produce-one.sml" hol:bool
[[ $(line revalidated-stale-size HOL:boolTheory cached) == "$one" ]]
[[ $(posts) == "$before" ]]
cmp "$out/HOL/boolTheory/piece" <(printf one)
mv "$tmpdir/listed-entry" "$(ac_file "$one")"

for damage in missing corrupt; do
  cp "$stale/actions/$one/manifest" "$one_entry"
  if [[ $damage == corrupt ]]; then
    printf damaged > "$tmpdir/cache/blobs/$stale_blob"
  fi
  run_action "local-repair-$damage" 0 --output marker --output piece --script "$runner/produce-one.sml" hol:bool
  [[ $(line "local-repair-$damage" HOL:boolTheory done) == "$one" ]]
  require_grep "^blob output:piece $one_blob\$" "$one_entry"
done

combine() {
  local label=$1 first=$2 second=$3
  shift 3
  run_action "$label" 0 --script "$runner/combine.sml" --output combined \
    --input "$first" --input "$second" "$@" hol:bool
}
# A surviving blob cannot tell a consumer that it resolved the current entry.
cp "$stale/entry" "$tmpdir/control/ac-stale-$one_ac"
touch "$tmpdir/control/ac-stale-keep-$one_ac"
combine combine-survivor "$one:marker" "$two" --remote-exec "$coordinator"
cmp "$out/HOL/boolTheory/combined" <(printf markertwo)
rm "$tmpdir/control/ac-stale-$one_ac" "$tmpdir/control/ac-stale-keep-$one_ac"

# A concurrent repair changes the entry after the worker's first read.
# The following miss must restage even the marker that already downloaded.
cp "$(ac_file "$one")" "$tmpdir/control/ac-then-$one_ac"
cp "$stale/entry" "$(ac_file "$one")"
combine combine-pair "$one:marker" "$one:piece" --remote-exec "$coordinator"
cmp "$out/HOL/boolTheory/combined" <(printf markerone)

rm "$remote_root/cas/$one_blob"
echo 200 > "$tmpdir/control/cas-head-status-$one_blob"
run_action head-hit 0 --remote-exec "$coordinator" --output marker --output piece --script "$runner/produce-one.sml" hol:bool
[[ $(line head-hit HOL:boolTheory done) == "$one" ]]
cmp "$out/HOL/boolTheory/piece" <(printf one)
rm "$tmpdir/control/cas-head-status-$one_blob"

cp "$stale/entry" "$tmpdir/control/ac-stale-$one_ac"
combine combine-fleet "$one:piece" "$two" --remote-exec "$coordinator"
combined=$(line combine-fleet HOL:boolTheory done)
cmp "$out/HOL/boolTheory/combined" <(printf onetwo)
combine combined-again "$one:piece" "$two" --remote-exec "$coordinator"
[[ $(line combined-again HOL:boolTheory cached) == "$combined" ]]
combine combine-local "$one:piece" "$two"
[[ $(line combine-local HOL:boolTheory done) == "$combined" ]]
cmp "$out/HOL/boolTheory/combined" <(printf onetwo)
combine changed "$three:piece" "$two" --remote-exec "$coordinator"
[[ $(line changed HOL:boolTheory done) != "$combined" ]]
cmp "$out/HOL/boolTheory/combined" <(printf threetwo)
combine reversed "$two" "$one:piece" --remote-exec "$coordinator"
[[ $(line reversed HOL:boolTheory done) != "$combined" ]]
cmp "$out/HOL/boolTheory/combined" <(printf twoone)

script local-failure.sml local-failure
run local-failure 0 --script "$runner/local-failure.sml" rr:ATheory rr:CTheory
line local-failure rr:ATheory 'failed script' > /dev/null
line local-failure rr:CTheory done > /dev/null
run_action local-stream-failure 0 --streams --script "$runner/local-failure.sml" rr:ATheory hol:bool
line local-stream-failure rr:ATheory 'failed script' > /dev/null
line local-stream-failure HOL:boolTheory done > /dev/null

# A client may exit while cached outputs are still private, either during
# preflight or while following a batch with an uncached target.
python3 - "$HOLBUILD_BIN" "$tmpdir" "$project" "$remote_url" "$coordinator" "$one_blob" <<'PYTEST'
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

binary, directory, project, cache, coordinator, piece = sys.argv[1:]
binary = os.environ.get("REAL_HOLBUILD_BIN", binary)
root = Path(directory)
argv = [binary, "--remote-cache", cache, "run-action", "--remote-exec", coordinator,
        "--outputs-dir", str(root / "out"), "--script", str(root / "runner/produce-one.sml"),
        "--output", "marker", "--output", "piece", "hol:bool", "hol:list"]
key = root / "out/HOL/boolTheory/KEY"
previous = key.read_bytes()
state = root / "coordinator"
control = root / "control"
requests = state / "requests.log"
hold = state / "hang"
gate = control / f"download-gate-{piece}-enable"
event = control / f"download-gate-{piece}-event"
release = control / f"download-gate-{piece}-release"

def test_interrupt(marker, reached, sig, keep_batch):
    marker.touch()
    with (root / "client-interrupted.log").open("w") as log:
        process = subprocess.Popen(
            argv, cwd=project, stdout=log, stderr=log,
            env={**os.environ, "HOLBUILD_KEEP_BATCH_ON_INTERRUPT": str(int(keep_batch))},
        )
        try:
            deadline = time.monotonic() + 60
            while not reached():
                if process.poll() is not None or time.monotonic() > deadline:
                    raise AssertionError(f"client never reached {marker.name}")
                time.sleep(0.01)
            assert list((root / "out").rglob("*.fetch")), "client did not stage the cached run"
            process.send_signal(sig)
            assert process.wait(timeout=15) == 1, "interrupted client did not exit with status 1"
            leftovers = list((root / "out").rglob("*.fetch*"))
            assert not leftovers, leftovers
            assert key.read_bytes() == previous, "interruption replaced the published outputs"
        finally:
            marker.unlink(missing_ok=True)
            if marker == gate:
                release.touch()
            if process.poll() is None:
                process.kill()
            process.wait()

for sig, keep_batch in [(signal.SIGINT, False), (signal.SIGTERM, True)]:
    offset = requests.stat().st_size
    def following():
        with requests.open() as log:
            log.seek(offset)
            return any(line.startswith("GET /v1/batches/") and "/events" in line for line in log)
    test_interrupt(hold, following, sig, keep_batch)
test_interrupt(gate, event.exists, signal.SIGTERM, False)
PYTEST
