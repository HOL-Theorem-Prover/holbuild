#!/usr/bin/env bash
set -euo pipefail
HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"
tmpdir=$(make_temp_dir)
cleanup() {
  if [[ -n "${server_pid:-}" ]]; then kill "$server_pid"; wait "$server_pid" 2>/dev/null || true; fi
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT
unset HOLBUILD_REMOTE_CACHE_URL HOLBUILD_REMOTE_CACHE_CURL_CONFIG
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"
use_case_cache "$tmpdir/client"
project=$tmpdir/project
write_simple_project "$project" isolation
printf 'user = "sentinel:credential"\n' > "$tmpdir/cache.curl"
chmod 600 "$tmpdir/cache.curl"
# A remote action's child gets a home and temporary directory of its own in
# the action root, and none of the worker's credentials.
cat > "$project/src/IsolatedScript.sml" <<'SML'
Theory Isolated
Ancestors bool

val _ = if Option.isSome (OS.Process.getEnv "HOLBUILD_REMOTE_CACHE_CURL_CONFIG") orelse
           Option.isSome (OS.Process.getEnv "REMOTE_EXEC_WORKER_TOKEN")
        then raise Fail "credential environment leaked" else ();
fun env name = getOpt (OS.Process.getEnv name, "unset");
val _ = print ("action env: " ^ String.concatWith " "
                 (map (fn name => name ^ "=" ^ env name)
                      ["HOLBUILD_ACTION_ROOT", "HOME", "TMPDIR", "TMP", "TEMP"]) ^ "\n");
Theorem checked: T
Proof
  simp[]
QED
SML
# A directory without owner access doesn't survive the action's cleanup.
cat > "$project/src/LockedScript.sml" <<'SML'
Theory Locked
Ancestors bool

val _ = Posix.FileSys.mkdir ("locked", Posix.FileSys.S.flags []);
Theorem locked: T
Proof
  simp[]
QED
SML
exec_action_client action-spec --upload \
  IsolatedTheory LockedTheory > "$tmpdir/batch"
spec=$(action_field "$tmpdir/batch" isolation:IsolatedTheory 4)
locked=$(action_field "$tmpdir/batch" isolation:LockedTheory 4)
[[ -n "$spec" && -n "$locked" ]]
link_hol_toolchain_cache "$tmpdir/worker"

HOLBUILD_CACHE="$tmpdir/worker" "$HOLBUILD_BIN" --max-heap 1024 --remote-cache "$remote_url" \
  exec-action "$locked" --cache-limit-gb 1000 --result "$tmpdir/locked.result" > "$tmpdir/locked.log" 2>&1 ||
  { cat "$tmpdir/locked.log" "$tmpdir/locked.result" >&2; exit 1; }
require_grep '^status=built$' "$tmpdir/locked.result"
[[ ! -e "$tmpdir/worker/action/.holbuild/stage" ]] || { echo 'an inaccessible directory survived cleanup' >&2; exit 1; }

(cd "$tmpdir" && env REMOTE_EXEC_WORKER_TOKEN=worker-sentinel HOLBUILD_REMOTE_CACHE_CURL_CONFIG=cache.curl \
  HOLBUILD_COOPERATE_DIR= HOLBUILD_CACHE="$tmpdir/worker" "$HOLBUILD_BIN" --max-heap 1024 \
  --remote-cache "$remote_url" exec-action "$spec" --cache-limit-gb 1000 --result "$tmpdir/result") \
  > "$tmpdir/worker.log" 2>&1 || { cat "$tmpdir/worker.log" "$tmpdir/result" >&2; exit 1; }
require_grep '^status=built$' "$tmpdir/result"
log=$(result_log_hash "$tmpdir/result")
root=$(realpath "$tmpdir/worker/action")
home=$root/.holbuild/sandbox-home
require_grep "^action env: HOLBUILD_ACTION_ROOT=$root HOME=$home TMPDIR=$home/tmp TMP=$home/tmp TEMP=$home/tmp\$" \
  "$tmpdir/remote/cas/$log"
[[ ! -e "$home" ]] || { echo 'the action home survived the action' >&2; exit 1; }

# A rejected spec is final, even for a warm/cached action, and uploads no log.
reject_spec_edit() {
  local name=$1 edit=$2 detail=$3 status=0 hash
  sed "$edit" "$tmpdir/remote/cas/$spec" > "$tmpdir/$name-spec"
  hash=$(sha256sum "$tmpdir/$name-spec" | cut -d' ' -f1)
  cp "$tmpdir/$name-spec" "$tmpdir/remote/cas/$hash"
  exec_action_worker "$name" "$tmpdir/worker" "$hash" || status=$?
  [[ $status == 4 ]] || { cat "$tmpdir/$name.log" "$tmpdir/$name.result" >&2; exit 1; }
  require_grep '^failure=spec-rejected$' "$tmpdir/$name.result"
  require_grep "^detail=$detail\$" "$tmpdir/$name.result"
  require_grep "$detail" "$tmpdir/$name.log"
  if grep -q '^log=' "$tmpdir/$name.result"; then
    echo "a rejected spec uploaded a log: $name" >&2
    exit 1
  fi
}

# No source from an unconfigured repository may reach toolchain bootstrap.
reject_spec_edit rejected 's|^toolchain git=[^ ]* |toolchain git=https://untrusted.invalid/HOL.git |' \
  'exec-action HOL repository is not trusted by this worker: https://untrusted.invalid/HOL.git'
# A dependency blob is named by its hash, never by a path the worker would read.
reject_spec_edit bundle-path '/^target /a deps-bundle ../../../../etc/passwd' 'deps-bundle is not a SHA-256'
# A dependency blob holds dependency lines only.
printf 'target other:XTheory\n' > "$tmpdir/target-deps"
target_deps=$(sha256sum "$tmpdir/target-deps" | cut -d' ' -f1)
cp "$tmpdir/target-deps" "$tmpdir/remote/cas/$target_deps"
reject_spec_edit bundle-target "/^target /a deps-bundle $target_deps" \
  'not a dependency line in deps-bundle: target other:XTheory'
