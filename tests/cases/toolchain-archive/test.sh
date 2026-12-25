#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/remote_exec.sh
source "$SCRIPT_DIR/../../lib/remote_exec.sh"

tmpdir=$(make_temp_dir)
regression_failures=()

record_regression_failure() {
  local message=$1
  printf '%s\n' "$message" >&2
  regression_failures+=("$message")
}

archive_temp_snapshot() (
  local path
  shopt -s nullglob
  for path in "${TMPDIR:-/tmp}"/holbuild-toolchain-download-*; do
    [[ -f "$path" ]] && printf '%s\n' "$path"
  done | sort
)

trap 'cleanup_test_server "$tmpdir" "${server_pid:-}" "$?"' EXIT

physical_dir() (cd "$1" && pwd -P)

hol=$tmpdir/hol
fakebin=$tmpdir/fakebin
project=$tmpdir/project
cache=$tmpdir/cache
build_count=$tmpdir/build-count
: > "$build_count"
write_fake_hol "$hol"
hol_rev=$(init_git_repo "$hol")
write_fake_poly "$fakebin"
mkdir -p "$project"
HOLBUILD_TEST_HOL_GIT="$hol" HOLBUILD_TEST_HOL_REV="$hol_rev" \
  write_schema2_prelude > "$project/holproject.toml"
cat >> "$project/holproject.toml" <<'TOML'
[project]
name = "toolchain-archive-test"
TOML
remote_root=$tmpdir/remote
server_control=$tmpdir/server-control
start_remote_cache_server "$remote_root" "$tmpdir/server" "$server_control"

# The test's own SML runs on the real Poly/ML.
real_poly=${HOLBUILD_POLY:-poly}
export HOLBUILD_POLY=$fakebin/poly
export HOLBUILD_POLYC=$fakebin/polyc
export HOLBUILD_TEST_BUILD_COUNT=$build_count
export HOLBUILD_CACHE=$cache

publish_log=$tmpdir/publish.log
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) > "$publish_log" 2>&1
published_holdir=$(tail -n 1 "$publish_log")
[[ $(wc -l < "$build_count") -eq 1 ]]
require_file "$published_holdir/bin/hol"
require_file "$(dirname "$published_holdir")/build.ok"
[[ -L "$published_holdir/sigobj/Runtime.uo" ]]
[[ $(find "$remote_root/ac" -type f | wc -l) -eq 1 ]]
[[ $(find "$remote_root/cas" -type f | wc -l) -eq 1 ]]
require_grep '^PUT /cas/' "$request_log"
require_grep '^PUT /ac/' "$request_log"
action_files=("$remote_root"/ac/*)
cas_files=("$remote_root"/cas/*)
original_action=$tmpdir/original-action
original_archive=$tmpdir/original-archive
cp "${action_files[0]}" "$original_action"
cp "${cas_files[0]}" "$original_archive"
published_put_count=$(grep -c '^PUT ' "$request_log")

expect_toolchain_command() {
  local name=$1 expected=$2 starts=$3
  shift 3
  local status=0
  (
    cd "$project" || exit
    export HOLBUILD_COMMAND_RECORD="$tmpdir/$name.json" HOLBUILD_COMMAND_RECORD_PID="$BASHPID"
    exec "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" "$@"
  ) > "$tmpdir/$name.out" 2> "$tmpdir/$name.err" || status=$?
  if [[ $status != "$expected" ]]; then
    printf '%s: expected exit %s, got %s\n' "$name" "$expected" "$status" >&2
    cat "$tmpdir/$name.err" >&2
    return 1
  fi
  require_grep "\"local_hol_starts\":[[:space:]]*$starts," "$tmpdir/$name.json"
}

expect_remote_only() {
  local name=$1 expected=$2
  shift 2
  expect_toolchain_command "$name" "$expected" 0 "$@"
  if [[ $expected == 75 ]]; then
    require_grep 'seed this cache with holbuild buildhol' "$tmpdir/$name.err"
  fi
}

printf 'val _ = new_theory "Tiny";\nval _ = export_theory ();\n' > "$project/TinyScript.sml"
expect_unready() {
  local state=$1
  shift
  local coordinator=(--remote-exec "$remote_url" --remote-only)
  expect_remote_only "$state-buildhol" 75 "$@" buildhol --remote-only
  expect_remote_only "$state-build" "${build_status:-75}" "$@" build "${coordinator[@]}" TinyTheory
  expect_remote_only "$state-plan" 75 "$@" build --dry-run --remote-only TinyTheory
  expect_remote_only "$state-routed-plan" 75 "$@" build --dry-run "${coordinator[@]}" TinyTheory
  expect_toolchain_command "$state-detached-plan" 1 0 "$@" build --dry-run --detach "${coordinator[@]}" TinyTheory
  require_grep 'submits no batch' "$tmpdir/$state-detached-plan.err"
  expect_toolchain_command "$state-json-plan" 1 0 "$@" --json build --dry-run --remote-only TinyTheory
  require_grep 'does not support build --dry-run' "$tmpdir/$state-json-plan.out"
  expect_toolchain_command "$state-unread-timeout" 1 0 "$@" build --skip-proof-steps --tactic-timeout 5 TinyTheory
  require_grep 'requires proof steps' "$tmpdir/$state-unread-timeout.err"
  expect_remote_only "$state-check" 75 "$@" check "${coordinator[@]}" TinyTheory
  expect_remote_only "$state-run-action" 75 "$@" run-action "${coordinator[@]}" \
    --script TinyScript.sml --outputs-dir out --streams hol:bool
}

requests_before=$(wc -l < "$request_log")
expect_remote_only ready 0 --remote-cache "$remote_url" buildhol --remote-only
[[ $(< "$tmpdir/ready.out") == "$published_holdir" ]]
: > "$tmpdir/restore-ready.git"
GIT_TRACE="$tmpdir/restore-ready.git" expect_toolchain_command restore-ready 0 0 \
  --remote-cache "$remote_url" buildhol --restore-only
[[ $(< "$tmpdir/restore-ready.out") == "$published_holdir" ]]
require_no_grep 'git status' "$tmpdir/restore-ready.git"
expect_toolchain_command restore-conflicting-flags 1 0 \
  buildhol --restore-only --remote-only --archive "$original_archive"
entry=$(dirname "$published_holdir")
heap=$published_holdir/bin/hol.state
mv "$heap" "$tmpdir/hidden-heap"
expect_unready no-heap --remote-cache "$remote_url"
require_no_file "$heap"
mv "$tmpdir/hidden-heap" "$heap"
mv "$entry/hol-source.manifest.toml" "$tmpdir/hidden-manifest"
expect_unready no-manifest --remote-cache "$remote_url"
require_no_file "$entry/hol-source.manifest.toml"
mv "$tmpdir/hidden-manifest" "$entry/hol-source.manifest.toml"
tar -cf "$tmpdir/holdir-before.tar" -C "$published_holdir" .
mv "$entry/analysers" "$tmpdir/hidden-analysers"
expect_remote_only no-analyser-buildhol 0 --remote-cache "$remote_url" buildhol --remote-only
[[ $(< "$tmpdir/no-analyser-buildhol.out") == "$published_holdir" ]]
tar -cf "$tmpdir/holdir-after.tar" -C "$published_holdir" .
cmp "$tmpdir/holdir-before.tar" "$tmpdir/holdir-after.tar"
mv "$entry" "$tmpdir/hidden-entry"
expect_unready archive-only --remote-cache "$remote_url"
# Without a remote cache, --remote-exec is refused before the toolchain is looked at.
build_status=1 expect_unready absent
expect_toolchain_command absent-remote-cache 1 0 build --remote-exec "$remote_url" TinyTheory
require_grep 'needs a remote cache' "$tmpdir/absent-remote-cache.err"
HOLBUILD_BATCH_DEADLINE_SECONDS=soon expect_toolchain_command absent-deadline 1 0 \
  --remote-cache "$remote_url" build --remote-exec "$remote_url" TinyTheory
require_grep 'HOLBUILD_BATCH_DEADLINE_SECONDS must be' "$tmpdir/absent-deadline.err"
require_no_file "$entry"
mv "$tmpdir/hidden-entry" "$entry"
[[ $(wc -l < "$request_log") == "$requests_before" ]]
[[ $(wc -l < "$build_count") -eq 1 ]]

cat > "$tmpdir/hold_lease.py" <<'PY'
import fcntl, os, sys, time
path, held, release = sys.argv[1:4]
fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o666)
fcntl.lockf(fd, fcntl.LOCK_SH)
open(held, "w").close()
deadline = time.time() + 300
while not os.path.exists(release) and time.time() < deadline:
    time.sleep(0.01)
os.close(fd)
os.remove(held)
PY

# Cold restore-only prepares the same entry using the published archive.
(
  export GIT_TRACE="$tmpdir/restore.git"
  : > "$GIT_TRACE"
  mv "$entry" "$tmpdir/hidden-entry"
  expect_toolchain_command restore-no-remote 75 0 buildhol --restore-only
  mv "${action_files[0]}" "$tmpdir/hidden-action"
  expect_toolchain_command restore-missing 75 0 --remote-cache "$remote_url" buildhol --restore-only
  printf 'blob=invalid\n' > "${action_files[0]}"
  expect_toolchain_command restore-rejected 75 0 --remote-cache "$remote_url" buildhol --restore-only
  require_no_file "$entry"
  mv "$tmpdir/hidden-action" "${action_files[0]}"
  expect_toolchain_command restore-present 0 1 --remote-cache "$remote_url" buildhol --restore-only
  [[ $(< "$tmpdir/restore-present.out") == "$published_holdir" ]]
  mv "$entry/theory-toolchain" "$tmpdir/hidden-theory-toolchain"
  mv "${action_files[0]}" "$tmpdir/hidden-action"
  expect_toolchain_command restore-keep-heap 75 0 --remote-cache "$remote_url" buildhol --restore-only
  require_file "$entry/build.ok"
  require_file "$heap"
  mv "$tmpdir/hidden-action" "${action_files[0]}"
  mv "$tmpdir/hidden-theory-toolchain" "$entry/theory-toolchain"

  rm "$entry/hol-source.manifest.toml"
  expect_toolchain_command restore-missing-manifest 0 1 --remote-cache "$remote_url" buildhol --restore-only
  expect_remote_only restore-now-ready 0 --remote-cache "$remote_url" buildhol --remote-only
  # A restore for a remote-only client starts no HOL, and then no HOL starts
  # here until a command that prepares it to run here has loaded the heap.
  unchecked=$cache/hol-toolchains/.locks/hol-toolchain-$(basename "$entry").lock.heap-unchecked
  restore_unchecked() {
    mv "$entry" "$tmpdir/before-$1"
    expect_toolchain_command "$1" 0 0 --remote-cache "$remote_url" buildhol --restore-only --remote-only
    require_file "$unchecked"
  }
  remote_cache=(--remote-cache "$remote_url")
  remote_only=(--remote-exec "$remote_url" --remote-only)
  require_no_file "$unchecked"
  restore_unchecked restore-unchecked
  [[ $(< "$tmpdir/restore-unchecked.out") == "$published_holdir" ]]
  requests=$(wc -l < "$request_log")
  expect_toolchain_command unchecked-again 0 0 "${remote_cache[@]}" buildhol --restore-only --remote-only
  expect_remote_only unchecked-ready 0 "${remote_cache[@]}" buildhol --remote-only
  # The fake HOL stops this one after it has its toolchain.
  expect_toolchain_command unchecked-plan 1 0 build --dry-run --remote-only TinyTheory
  require_no_grep 'has not been started here' "$tmpdir/unchecked-plan.err"
  expect_toolchain_command unchecked-run 1 0 "${remote_cache[@]}" run "${remote_only[@]}"
  expect_toolchain_command unchecked-heap 1 0 "${remote_cache[@]}" heap "${remote_only[@]}" tiny
  expect_toolchain_command unchecked-warnings 1 0 "${remote_cache[@]}" \
    build "${remote_only[@]}" --library-warnings TinyTheory
  for name in run heap warnings; do
    require_grep 'has not been started here' "$tmpdir/unchecked-$name.err"
  done
  expect_toolchain_command unchecked-archive 0 0 buildhol --remote-only --archive-out "$tmpdir/unchecked.tar"
  [[ $(wc -l < "$request_log") == "$requests" ]]
  expect_toolchain_command unchecked-first-use 0 1 --offline buildhol
  require_no_file "$unchecked"
  expect_toolchain_command unchecked-second-use 0 0 --offline buildhol
  mv "$entry" "$tmpdir/before-unchecked-archive"
  expect_toolchain_command unchecked-archive-restore 0 1 --offline \
    buildhol --restore-only --archive "$tmpdir/unchecked.tar"
  require_no_file "$unchecked"

  # A load that is stopped changes nothing.
  restore_unchecked restore-slow
  printf '#!/bin/sh\n: > "%s"\nexec sleep 300\n' "$tmpdir/loading" > "$published_holdir/bin/hol"
  (cd "$project" && exec "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --offline buildhol) > "$tmpdir/stopped.log" 2>&1 &
  until [[ -e $tmpdir/loading ]]; do kill -0 $!; sleep 0.01; done
  kill -TERM $!
  if wait $!; then exit 1; fi
  require_file "$unchecked"
  require_file "$entry/build.ok"

  # One that fails leaves the entry to remote-only clients, and a restore
  # replaces it once no other process uses it.
  printf '#!/bin/sh\nexit 1\n' > "$published_holdir/bin/hol"
  expect_toolchain_command unstartable-buildhol 1 1 "${remote_cache[@]}" buildhol
  require_grep 'does not start on this machine' "$tmpdir/unstartable-buildhol.err"
  expect_toolchain_command unstartable-build 1 1 "${remote_cache[@]}" build TinyTheory
  expect_toolchain_command unstartable-no-archive 1 2 --offline \
    buildhol --restore-only --archive "$tmpdir/absent.tar"
  expect_remote_only unstartable-ready 0 "${remote_cache[@]}" buildhol --remote-only
  python3 "$tmpdir/hold_lease.py" "$cache/hol-toolchains/.locks/hol-toolchain-$(basename "$entry").lock.usage" \
    "$tmpdir/unstartable-held" "$tmpdir/unstartable-release" &
  until [[ -e $tmpdir/unstartable-held ]]; do kill -0 $!; sleep 0.01; done
  expect_toolchain_command unstartable-in-use 75 2 "${remote_cache[@]}" buildhol --restore-only
  require_grep 'the entry is in use' "$tmpdir/unstartable-in-use.err"
  require_file "$unchecked"
  touch "$tmpdir/unstartable-release"
  wait $!
  expect_toolchain_command unstartable-replaced 0 3 "${remote_cache[@]}" buildhol --restore-only
  require_no_file "$unchecked"
  [[ $(wc -l < "$build_count") -eq 1 ]]
  [[ $(grep -c '^PUT ' "$request_log") -eq "$published_put_count" ]]
  mv "$entry" "$tmpdir/restored-entry"
  mv "$tmpdir/hidden-entry" "$entry"
  require_no_grep 'git clone' "$GIT_TRACE"
)

# A file carries the toolchain to an empty cache at the same path, without a remote.
(
  archive=$tmpdir/toolchain.tar
  toolchain_entries() { find "$cache/hol-toolchains" -mindepth 1 -maxdepth 1 ! -name .locks ! -name .trash; }
  expect_refused() {
    local name=$1 expected=$2 starts=$3 file=$4
    expect_toolchain_command "$name" "$expected" "$starts" --offline buildhol --restore-only --archive "$file"
    [[ -z $(toolchain_entries) ]]
  }
  expect_toolchain_command archive-out 0 0 --offline buildhol --remote-only --archive-out "$archive"
  [[ $(< "$tmpdir/archive-out.out") == "$published_holdir" ]]
  expect_toolchain_command archive-without-restore 1 0 buildhol --archive "$archive"
  expect_toolchain_command archive-out-restoring 1 0 buildhol --restore-only --archive-out "$archive"
  expect_toolchain_command archive-id-remote-only 1 0 buildhol --archive-id --remote-only

  # A repack that fails keeps the archive that was there.
  cp "$archive" "$tmpdir/kept.tar"
  cp "$published_holdir/.git/config" "$tmpdir/git-config"
  git -C "$published_holdir" config include.path extra
  expect_toolchain_command archive-out-failing 1 0 --offline buildhol --remote-only --archive-out "$archive"
  require_grep 'Git config with includes' "$tmpdir/archive-out-failing.err"
  cp "$tmpdir/git-config" "$published_holdir/.git/config"
  cmp "$archive" "$tmpdir/kept.tar"
  [[ -z $(find "$tmpdir" -maxdepth 1 -name '.toolchain.tar.*') ]]

  mkdir "$tmpdir/other-tar"
  printf '#!/bin/sh\necho "bsdtar 3.5.3 - libarchive 3.7.4"\n' > "$tmpdir/other-tar/tar"
  chmod +x "$tmpdir/other-tar/tar"
  PATH=$tmpdir/other-tar:$PATH expect_toolchain_command archive-out-other-tar 1 0 \
    --offline buildhol --remote-only --archive-out "$archive"
  require_grep 'need GNU tar' "$tmpdir/archive-out-other-tar.err"
  cmp "$archive" "$tmpdir/kept.tar"

  # tar would take this name for a file on the host "hol".
  expect_toolchain_command archive-out-colon 0 0 --offline buildhol --remote-only --archive-out hol:v1.tar
  cmp "$archive" "$project/hol:v1.tar"

  mv "$entry" "$tmpdir/hidden-entry"
  expect_toolchain_command archive-id 0 0 --offline buildhol --archive-id
  identity_hash=$(tar -xOf "$archive" .holbuild-toolchain-archive-manifest | tail -n +3 | sha256sum)
  [[ $(< "$tmpdir/archive-id.out") == "${identity_hash%% *}" ]]

  expect_refused archive-missing 1 0 "$tmpdir/no-such.tar"
  printf 'not a tar\n' > "$tmpdir/broken.tar"
  expect_refused archive-broken 75 0 "$tmpdir/broken.tar"
  HOLBUILD_CACHE=$tmpdir/other-cache expect_refused archive-other-identity 75 0 "$archive"
  require_grep 'identity does not match' "$tmpdir/archive-other-identity.err"
  PATH=$tmpdir/other-tar:$PATH expect_refused archive-other-tar 1 0 "$archive"
  require_grep 'need GNU tar' "$tmpdir/archive-other-tar.err"
  mkdir "$tmpdir/failing-git"
  printf '#!/bin/sh\ncase " $* " in *" status "*) echo "git is broken" >&2; exit 1 ;; esac\nexec %q "$@"\n' \
    "$(command -v git)" > "$tmpdir/failing-git/git"
  chmod +x "$tmpdir/failing-git/git"
  PATH=$tmpdir/failing-git:$PATH expect_refused archive-unchecked 1 1 "$archive"
  require_grep 'git is broken' "$tmpdir/archive-unchecked.err"

  expect_toolchain_command archive-restore 0 1 --offline buildhol --restore-only --archive hol:v1.tar
  [[ $(< "$tmpdir/archive-restore.out") == "$published_holdir" ]]
  rm "$project/hol:v1.tar"
  require_no_file "$entry/archive-blob"
  expect_toolchain_command archive-restored 0 0 --offline buildhol --remote-only
  [[ $(wc -l < "$build_count") -eq 1 ]]
  rm -rf "$entry"
  mv "$tmpdir/hidden-entry" "$entry"
)

(
  unset HOLBUILD_POLY HOLBUILD_POLYC
  worker_cache=$tmpdir/readiness-worker-cache
  use_case_cache "$worker_cache"
  project=$tmpdir/readiness
  write_simple_project "$project" readiness
  write_action_theorem "$project" Tiny bool tiny 'simp[]'
  printf '%s\n' 'val _ = print "analyser ready\n";' > "$project/run.sml"
  ready_holdir=$(cd "$project" && "$HOLBUILD_BIN" buildhol | tail -n 1)
  ready_entry=$(dirname "$ready_holdir")
  export HOLBUILD_CACHE=$tmpdir/readiness-client-cache
  client_entry=$HOLBUILD_CACHE/hol-toolchains/$(basename "$ready_entry")
  mkdir -p "$client_entry"
  ln -s "$ready_holdir" "$client_entry/hol"
  cp "$ready_entry"/{build.ok,theory-toolchain,hol-source.manifest.toml,hol-source.members} "$client_entry/"

  start_remote_cache_server "$tmpdir/readiness-remote" "$tmpdir/readiness-cache-server" "$tmpdir/readiness-control"
  trap 'cleanup_pids TERM "$server_pid" "${coordinator_pid:-}"' EXIT
  state=$tmpdir/readiness-coordinator
  mkdir -p "$state" "$tmpdir/readiness-worker"
  cat > "$tmpdir/readiness-batch" <<SH
#!/usr/bin/env bash
set -eu
source "$SCRIPT_DIR/../../lib/remote_exec.sh"
cd "$tmpdir/readiness-worker"
mapfile -t blobs < <(inline_blob_args "\$1")
awk '\$1 == "action" { print \$2, \$4 }' "\$1" | while read -r key spec; do
  HOLBUILD_CACHE="$worker_cache" "$HOLBUILD_BIN" --remote-cache "$remote_url" \\
    exec-action "\$spec" --cache-limit-gb 1000 --result "$state/result-\$key" "\${blobs[@]}" >> "$tmpdir/readiness-worker.log" 2>&1
done
SH
  chmod +x "$tmpdir/readiness-batch"
  start_stub_coordinator "$state" "$tmpdir/readiness-batch"
  remote_options=(--remote-exec "$coordinator" --remote-only)
  expect_remote_only no-analyser-build 0 --remote-cache "$remote_url" build "${remote_options[@]}" TinyTheory
  mv "$client_entry/analysers" "$tmpdir/analysers-after-build"
  expect_remote_only no-analyser-check 0 --remote-cache "$remote_url" check "${remote_options[@]}" TinyTheory
  require_grep 'TinyTheory: clean' "$tmpdir/no-analyser-check.out"
  mv "$client_entry/analysers" "$tmpdir/analysers-after-check"
  expect_remote_only no-analyser-run-action 0 --remote-cache "$remote_url" run-action "${remote_options[@]}" \
    --script run.sml --outputs-dir out --streams hol:bool
  require_grep '^exit 0$' "$project/out/HOL/boolTheory/STATUS"
)

rm "$(dirname "$published_holdir")/theory-toolchain"
restore_log=$tmpdir/restore.log
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) > "$restore_log" 2>&1
restored_holdir=$(tail -n 1 "$restore_log")
[[ "$restored_holdir" = "$published_holdir" ]]
[[ $(wc -l < "$build_count") -eq 1 ]]
require_file "$restored_holdir/bin/hol"
require_file "$(dirname "$restored_holdir")/build.ok"
require_file "$(dirname "$restored_holdir")/theory-toolchain"
[[ -x "$restored_holdir/bin/hol" ]]
[[ -x "$restored_holdir/bin/Holmake" ]]
[[ -L "$restored_holdir/sigobj/Runtime.uo" ]]
[[ $(readlink "$restored_holdir/sigobj/Runtime.uo") = "$(physical_dir "$restored_holdir")/src/runtime/Runtime.sml" ]]
[[ ! -e "$restored_holdir/src/runtime/.hol/locks" ]]
"$restored_holdir/bin/hol" --noconfig --holstate "$restored_holdir/bin/hol.state" </dev/null
printf 'val x = true\n' > "$tmpdir/TinyScript.sml"
"$restored_holdir/bin/Holmake" "$tmpdir/TinyScript.sml"
require_file "$tmpdir/TinyTheory.uo"
analyser_dirs=("$(dirname "$restored_holdir")"/analysers/*)
"${analyser_dirs[0]}/bin/holbuild-hol-analyser" --version > "$tmpdir/analyser-version"
require_grep '^holbuild-hol-analyser holbuild-hol-analyser-v2$' "$tmpdir/analyser-version"
require_grep '^GET /cas/' "$request_log"
[[ $(grep -c '^PUT ' "$request_log") -eq "$published_put_count" ]]

# The analyser is rebuilt after a restore rather than archived, so a changed
# analyser still restores the published toolchain.
if tar -tf "$original_archive" | grep -q '^\./analysers'; then
  record_regression_failure "toolchain archive contains analysers"
fi
analyser_src=$tmpdir/analyser-src
cp -R "$SCRIPT_DIR/../../../sml" "$analyser_src"
printf '\n(* changed analyser *)\n' >> "$analyser_src/analyser/analyser_main.sml"
rm -rf "$cache/hol-toolchains"
changed_analyser_log=$tmpdir/changed-analyser.log
(cd "$project" && HOLBUILD_ANALYSER_SRC="$analyser_src/analyser" \
  "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) > "$changed_analyser_log" 2>&1
[[ $(wc -l < "$build_count") -eq 1 ]]
changed_analyser_dirs=("$(dirname "$published_holdir")"/analysers/*)
[[ ${#changed_analyser_dirs[@]} -eq 1 ]]
[[ "${changed_analyser_dirs[0]}" != "${analyser_dirs[0]}" ]]
require_file "$(dirname "$published_holdir")/build.ok"
[[ $(grep -c '^PUT ' "$request_log") -eq "$published_put_count" ]]

# The local key names the resolved Poly/ML executable: an alias of the same
# install reuses the toolchain, another install of the same version does not.
poly_alias=$tmpdir/poly-alias
mkdir -p "$poly_alias"
ln -s "$fakebin/poly" "$poly_alias/poly"
poly_alias_log=$tmpdir/poly-alias.log
(cd "$project" && HOLBUILD_POLY="$poly_alias/poly" "$HOLBUILD_BIN" buildhol) > "$poly_alias_log" 2>&1
[[ $(tail -n 1 "$poly_alias_log") = "$published_holdir" ]]
[[ $(wc -l < "$build_count") -eq 1 ]]
other_poly=$tmpdir/other-poly
other_poly_build_count=$tmpdir/other-poly-build-count
mkdir -p "$other_poly"
cp "$fakebin/poly" "$other_poly/poly"
: > "$other_poly_build_count"
other_poly_log=$tmpdir/other-poly.log
(cd "$project" && HOLBUILD_POLY="$other_poly/poly" \
  HOLBUILD_TEST_BUILD_COUNT="$other_poly_build_count" "$HOLBUILD_BIN" buildhol) > "$other_poly_log" 2>&1
[[ $(tail -n 1 "$other_poly_log") != "$published_holdir" ]]
[[ $(wc -l < "$other_poly_build_count") -eq 1 ]]

initial_put_count=$(grep -c '^PUT ' "$request_log")
initial_cas_get_count=$(grep -c '^GET /cas/' "$request_log")

# A different absolute installation path selects a different AC record. Its
# successful local fallback is published automatically.
other_cache=$tmpdir/other-cache
wrong_path_log=$tmpdir/wrong-path.log
(cd "$project" && HOLBUILD_CACHE="$other_cache" "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) > "$wrong_path_log" 2>&1
[[ $(wc -l < "$build_count") -eq 2 ]]
[[ $(grep -c '^PUT ' "$request_log") -eq $((initial_put_count + 2)) ]]
[[ $(grep -c '^GET /cas/' "$request_log") -eq "$initial_cas_get_count" ]]

# Poly/ML is identified by its runtime release and architecture variant and by
# its location, not by the bytes of bin/poly, which differ on every build.
cp "$fakebin/poly" "$tmpdir/original-poly"
printf '\n# rebuilt executable\n' >> "$fakebin/poly"
rm -rf "$cache/hol-toolchains"
rebuilt_poly_log=$tmpdir/rebuilt-poly.log
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) > "$rebuilt_poly_log" 2>&1
[[ $(wc -l < "$build_count") -eq 2 ]]
[[ $(grep -c '^PUT ' "$request_log") -eq $((initial_put_count + 2)) ]]
[[ $(grep -c '^GET /cas/' "$request_log") -eq $((initial_cas_get_count + 1)) ]]

# Another runtime variant at the same location selects a different toolchain.
sed 's/RTS version: Fake-1.0/RTS version: Fake32-1.0/' "$tmpdir/original-poly" > "$fakebin/poly"
rm -rf "$cache/hol-toolchains"
wrong_poly_log=$tmpdir/wrong-poly.log
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) > "$wrong_poly_log" 2>&1
[[ $(wc -l < "$build_count") -eq 3 ]]
[[ $(grep -c '^PUT ' "$request_log") -eq $((initial_put_count + 4)) ]]
[[ $(grep -c '^GET /cas/' "$request_log") -eq $((initial_cas_get_count + 1)) ]]
cp "$tmpdir/original-poly" "$fakebin/poly"
chmod +x "$fakebin/poly"

platformbin=$tmpdir/platformbin
mkdir -p "$platformbin"
cat > "$platformbin/uname" <<'SH'
#!/usr/bin/env sh
case "${1:-}" in
  -s) printf 'Linux\n' ;;
  -m) printf 'incompatible-test-architecture\n' ;;
  *) exec /usr/bin/uname "$@" ;;
esac
SH
chmod +x "$platformbin/uname"
rm -rf "$cache/hol-toolchains"
wrong_platform_log=$tmpdir/wrong-platform.log
(cd "$project" && PATH="$platformbin:$PATH" "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) > "$wrong_platform_log" 2>&1
[[ $(wc -l < "$build_count") -eq 4 ]]
[[ $(grep -c '^PUT ' "$request_log") -eq $((initial_put_count + 6)) ]]
[[ $(grep -c '^GET /cas/' "$request_log") -eq $((initial_cas_get_count + 1)) ]]

build_in_symlink_cache() (
  cd "$project" &&
    HOLBUILD_CACHE="$1" HOLBUILD_TEST_BUILD_COUNT="$symlink_build_count" \
    "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol
)

# The path identity is the physical path, which the HOL build embeds. A cache
# reached through a symlink is still a valid same-path installation.
symlink_cache=$tmpdir/symlink-cache
symlink_cache_real=$tmpdir/symlink-cache-real
symlink_build_count=$tmpdir/symlink-build-count
mkdir -p "$symlink_cache_real"
ln -s "$symlink_cache_real" "$symlink_cache"
: > "$symlink_build_count"
symlink_publish_log=$tmpdir/symlink-publish.log
if build_in_symlink_cache "$symlink_cache" > "$symlink_publish_log" 2>&1; then
  symlink_holdir=$(tail -n 1 "$symlink_publish_log")
  require_file "$symlink_holdir/bin/Holmake"
  require_file "$(dirname "$symlink_holdir")/build.ok"
  case "$symlink_holdir" in
    "$symlink_cache"/hol-toolchains/*/hol) ;;
    *) record_regression_failure "symlinked cache returned a different path spelling" ;;
  esac
  rm -rf "$symlink_cache_real/hol-toolchains"
  symlink_restore_log=$tmpdir/symlink-restore.log
  if build_in_symlink_cache "$symlink_cache" > "$symlink_restore_log" 2>&1; then
    symlink_restored_holdir=$(tail -n 1 "$symlink_restore_log")
    if [[ "$symlink_restored_holdir" != "$symlink_holdir" ]] ||
       [[ $(wc -l < "$symlink_build_count") -ne 1 ]] ||
       [[ $(readlink "$symlink_restored_holdir/sigobj/Runtime.uo") != \
          "$(physical_dir "$symlink_cache_real")/hol-toolchains/$(basename "$(dirname "$symlink_holdir")")/hol/src/runtime/Runtime.sml" ]]; then
      record_regression_failure "symlink-alias toolchain identity was not restored consistently"
    fi
  else
    record_regression_failure "symlink-alias toolchain archive was not restorable"
  fi

  rm -rf "$symlink_cache_real/hol-toolchains"
  physical_restore_log=$tmpdir/physical-restore.log
  if build_in_symlink_cache "$symlink_cache_real" > "$physical_restore_log" 2>&1; then
    if [[ $(wc -l < "$symlink_build_count") -ne 1 ]]; then
      record_regression_failure "physical spelling of a published path missed its archive"
    fi
  else
    record_regression_failure "physical spelling of a published path was not restorable"
  fi

  # The same symlink spelling resolving elsewhere must not restore an archive
  # whose baked paths name the publisher's directory.
  moved_cache_real=$tmpdir/symlink-cache-moved
  mkdir -p "$moved_cache_real"
  rm "$symlink_cache"
  ln -s "$moved_cache_real" "$symlink_cache"
  moved_log=$tmpdir/symlink-moved.log
  if build_in_symlink_cache "$symlink_cache" > "$moved_log" 2>&1; then
    moved_holdir=$(tail -n 1 "$moved_log")
    if [[ $(wc -l < "$symlink_build_count") -ne 2 ]] ||
       [[ $(readlink "$moved_holdir/sigobj/Runtime.uo") != \
          "$(physical_dir "$moved_holdir")/src/runtime/Runtime.sml" ]]; then
      record_regression_failure "symlink resolving to another directory reused the publisher's archive"
    fi
  else
    record_regression_failure "symlink resolving to another directory did not build locally"
  fi
else
  record_regression_failure "toolchain publication rejected a symlinked cache path"
fi

write_archive_mutator() {
  cat > "$tmpdir/mutate_archive.py" <<'PY'
import copy
import hashlib
import io
import pathlib
import sys
import tarfile

source = pathlib.Path(sys.argv[1])
destination = pathlib.Path(sys.argv[2])
action_path = pathlib.Path(sys.argv[3])
remote_cas = pathlib.Path(sys.argv[4])
mutation = sys.argv[5]
manifest_name = ".holbuild-toolchain-archive-manifest"

def normalized(name):
    while name.startswith("./"):
        name = name[2:]
    return name.rstrip("/")

def data_for(archive, member):
    if not member.isreg():
        return b""
    extracted = archive.extractfile(member)
    return b"" if extracted is None else extracted.read()

with tarfile.open(source, "r:") as archive:
    members = [(copy.copy(member), data_for(archive, member)) for member in archive.getmembers()]

manifest_bytes = next(data for member, data in members if normalized(member.name) == manifest_name)
marker = b"identity-text-v1\n"
identity = manifest_bytes.split(marker, 1)[1]

if mutation == "wrong-identity":
    manifest_bytes = (
        b"holbuild-toolchain-archive-v1\n" + marker + identity + b"\nwrong"
    )

with tarfile.open(destination, "w", format=tarfile.PAX_FORMAT, pax_headers={}) as output:
    for member, data in members:
        name = normalized(member.name)
        if mutation == "missing-executable" and name == "hol/bin/hol":
            continue
        if mutation == "missing-holmake" and name == "hol/bin/Holmake":
            continue
        if mutation == "missing-theory-toolchain" and name == "theory-toolchain":
            continue
        if mutation == "wrong-identity" and name == manifest_name:
            data = manifest_bytes
            member.size = len(data)
        if mutation == "corrupt-heap" and name == "hol/bin/hol.state":
            data = b"corrupt-state\n"
            member.size = len(data)
        if mutation == "corrupt-index" and name == "hol/.git/index":
            data = b"corrupt index\n"
            member.size = len(data)
        member.pax_headers = {}
        member.uid = 0
        member.gid = 0
        member.uname = ""
        member.gname = ""
        member.mtime = 0
        output.addfile(member, io.BytesIO(data) if member.isreg() else None)

    if mutation == "analysers":
        extra = tarfile.TarInfo("./analysers/stale")
        payload = b"stale"
        extra.size = len(payload)
        extra.mode = 0o644
        extra.uid = 0
        extra.gid = 0
        extra.mtime = 0
        output.addfile(extra, io.BytesIO(payload))

    if mutation == "republished":
        extra = tarfile.TarInfo("./republished")
        payload = b"another build\n"
        extra.size = len(payload)
        extra.mode = 0o644
        extra.uid = 0
        extra.gid = 0
        extra.mtime = 0
        output.addfile(extra, io.BytesIO(payload))

    if mutation == "archive-blob-link":
        extra = tarfile.TarInfo("./archive-blob")
        extra.type = tarfile.SYMTYPE
        extra.linkname = "/dev/null"
        extra.uid = 0
        extra.gid = 0
        extra.mtime = 0
        output.addfile(extra)

    if mutation == "traversal":
        extra = tarfile.TarInfo("../parent-escape")
        payload = b"escape"
        extra.size = len(payload)
        extra.mode = 0o755
        extra.uid = 0
        extra.gid = 0
        extra.mtime = 0
        output.addfile(extra, io.BytesIO(payload))

archive_bytes = destination.read_bytes()
sha256 = hashlib.sha256(archive_bytes).hexdigest()
size = str(len(archive_bytes))
remote_cas.mkdir(parents=True, exist_ok=True)
recorded_sha256 = "0" * 64 if mutation == "digest" else sha256
(remote_cas / recorded_sha256).write_bytes(archive_bytes)

action = f"blob={recorded_sha256}\n".encode()
metadata = (
    "holbuild-remote-cache-action-v2\n"
    f"manifest-sha256 {hashlib.sha256(action).hexdigest()}\n"
    f"manifest-size {len(action)}\n"
    f"blob {recorded_sha256} {size}\n"
    "manifest-text-v1\n"
).encode() + action
action_path.write_bytes(metadata)
PY
}

write_archive_mutator

# A remote worker compares a complete toolchain with the remote's record and,
# while no other process uses it, replaces it with the archive the record
# names; an archive that fails its checks leaves the entry as it was.
cp "$original_action" "${action_files[0]}"
rm -rf "$cache/hol-toolchains"
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) > "$tmpdir/reconcile-setup.log" 2>&1
reconcile_entry=$(dirname "$(tail -n 1 "$tmpdir/reconcile-setup.log")")
original_blob=$(grep -o 'blob=[0-9a-f]*' "$original_action" | cut -d= -f2)
[[ $(< "$reconcile_entry/archive-blob") = "$original_blob" ]]
cat > "$tmpdir/lock_probe.py" <<'PY'
import fcntl, os, sys
path, mode = sys.argv[1:3]
fd = os.open(path, os.O_RDWR)
try:
    fcntl.lockf(fd, (fcntl.LOCK_EX if mode == "exclusive" else fcntl.LOCK_SH) | fcntl.LOCK_NB)
except OSError:
    sys.exit(1)
PY
# An action that starts while reconciliation holds the gate after staging:
# takes a shared usage lease, then opens the gate.
cat > "$tmpdir/late_action.py" <<'PY'
import fcntl, os, sys, time
event, path, held, release, gate = sys.argv[1:6]
deadline = time.time() + 300
while not os.path.exists(event) and time.time() < deadline:
    time.sleep(0.01)
fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o666)
fcntl.lockf(fd, fcntl.LOCK_SH)
open(held, "w").close()
with open(gate, "w") as out:
    out.write("go\n")
while not os.path.exists(release) and time.time() < deadline:
    time.sleep(0.01)
os.close(fd)
os.remove(held)
PY
cat > "$tmpdir/reconcile-prelude.sml" <<'SML'
val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";
fun env name = valOf (OS.Process.getEnv name);
val k = OS.Path.file (env "RECONCILE_ENTRY");
fun entry_file name = OS.Path.concat (env "RECONCILE_ENTRY", name);
fun exists path = OS.FileSys.access (path, []);
fun read path = let val i = TextIO.openIn path in TextIO.inputAll i before TextIO.closeIn i end;
fun write path text = let val out = TextIO.openOut path in TextIO.output (out, text); TextIO.closeOut out end;
fun assert label yes =
  if yes then () else (TextIO.output (TextIO.stdErr, "failed: " ^ label ^ "\n"); OS.Process.exit OS.Process.failure);
fun sh command = assert command (OS.Process.isSuccess (OS.Process.system command));
fun wait_until label test =
  let fun loop 0 = assert label false
        | loop n = if test () then () else (OS.Process.sleep (Time.fromMilliseconds 10); loop (n - 1))
  in loop 1000 end;
val marker = entry_file "hol/stale-build";
val stamp = HolbuildHolSharedCache.published_check_path k;
fun recorded () = read (entry_file "archive-blob");
fun make_stale () =
  (write marker ""; write (entry_file "archive-blob") (env "ORIGINAL_BLOB" ^ "\n");
   OS.FileSys.remove stamp handle OS.SysErr _ => ());
(* Each call stands for a new action's process. *)
fun reconcile () =
  (HolbuildHolSharedCache.reconciled_keys := []; HolbuildHolSharedCache.reconcile_with_published k);
(* Whether another process could take the usage lease in MODE now. *)
fun lease_free mode =
  OS.Process.isSuccess (OS.Process.system ("python3 " ^ env "RECONCILE_TMP" ^ "/lock_probe.py " ^
                                           HolbuildHolSharedCache.usage_lease_path k ^ " " ^ mode));
val _ = HolbuildHttp.setup {user = NONE};
val _ = HolbuildRemoteCacheConfig.set_url (env "RECONCILE_URL");
val _ = HolbuildRemoteCacheConfig.setup_client ();
val _ = HolbuildHolSharedCache.hold_usage_lease k;
SML
# When the store has lost the archive's blob (while a cache in front of it
# still answers for it) or its record too, the entry is published again, as
# the same blob; a record that can't be read, or an entry a restore would
# reject, is left alone.
cat > "$tmpdir/reconcile-republish.sml" <<'SML'
use (OS.Path.concat (valOf (OS.Process.getEnv "RECONCILE_TMP"), "reconcile-prelude.sml"));
val _ = HolbuildHolSharedCache.adopt_published_archive := true;
val blob = env "ORIGINAL_BLOB";
val blob_path = env "REMOTE_CAS" ^ "/" ^ blob;
val cached = env "SERVER_CONTROL" ^ "/cas-cached-" ^ blob;
val action = env "REMOTE_ACTION";
val action_status = env "SERVER_CONTROL" ^ "/ac-get-status-" ^ OS.Path.file action;
fun lose_blob () = ((OS.FileSys.remove blob_path handle OS.SysErr _ => ()); write cached "");
fun names_blob () = exists action andalso String.isSubstring ("blob=" ^ blob) (read action);
fun check_again () = OS.FileSys.remove stamp;
val holmake = entry_file "hol/bin/Holmake";

(* Republishing an installed toolchain leaves derived worker metadata local. *)
val sidecar = HolbuildHolSharedCache.base_loaded_for_holdir (entry_file "hol") blob;
val _ = HolbuildFileUtil.ensure_parent sidecar;
val _ = write sidecar "bool\n";

val _ = sh ("chmod a-x " ^ holmake);
val _ = lose_blob ();
val _ = reconcile ();
val _ = assert "published again a toolchain a restore would reject"
  (not (exists blob_path) andalso names_blob () andalso recorded () = blob ^ "\n");
val _ = sh ("chmod a+x " ^ holmake);

val _ = lose_blob ();
val _ = check_again ();
val _ = reconcile ();
val _ = assert "did not ask past the cache" (not (exists cached));
val _ = assert "did not publish again a toolchain whose blob the store lost" (exists blob_path);
val _ = assert "publishing again changed the blob" (recorded () = blob ^ "\n" andalso names_blob ());
val _ = assert "comparison not recorded" (exists stamp);

val _ = OS.FileSys.remove action;
val _ = write action_status "403";
val _ = check_again ();
val _ = reconcile ();
val _ = assert "published again over a record it could not read" (not (exists action));
val _ = OS.FileSys.remove action_status;

val _ = lose_blob ();
val _ = check_again ();
val _ = reconcile ();
val _ = assert "did not ask past the cache before publishing a lost record" (not (exists cached));
val _ = assert "did not publish again a toolchain the store has no record of"
  (exists blob_path andalso names_blob ());
val _ = assert "publishing again changed the recorded blob" (recorded () = blob ^ "\n");
val _ = OS.Process.exit OS.Process.success;
SML
# Under exec-action nothing runs in a toolchain's checkout, so a worker's
# entry keeps the bytes it was restored with; buildhol here checked the
# checkout, which rewrote its git index, so that goes back as restored.
tar -xf "$original_archive" -C "$reconcile_entry" ./hol/.git/index
republish_log=$tmpdir/reconcile-republish.log
RECONCILE_ENTRY=$reconcile_entry RECONCILE_URL=$remote_url RECONCILE_TMP=$tmpdir ORIGINAL_BLOB=$original_blob \
  REMOTE_CAS=$remote_root/cas REMOTE_ACTION=${action_files[0]} SERVER_CONTROL=$server_control \
  "$real_poly" -q --error-exit --script "$tmpdir/reconcile-republish.sml" > "$republish_log" 2>&1 ||
  { cat "$republish_log" >&2; exit 1; }
rm -f "$server_control/cas-cached-$original_blob"
python3 "$tmpdir/mutate_archive.py" \
  "$original_archive" "$tmpdir/republished.tar" "${action_files[0]}" "$remote_root/cas" republished
republished_blob=$(grep -o 'blob=[0-9a-f]*' "${action_files[0]}" | cut -d= -f2)

cat > "$tmpdir/reconcile.sml" <<'SML'
use (OS.Path.concat (valOf (OS.Process.getEnv "RECONCILE_TMP"), "reconcile-prelude.sml"));
fun leftovers () =
  List.exists (fn name => String.isPrefix ("." ^ k ^ ".") name)
              (let val d = OS.FileSys.openDir (OS.Path.dir (env "RECONCILE_ENTRY"))
                   fun names acc = case OS.FileSys.readDir d of NONE => acc | SOME n => names (n :: acc)
               in names [] before OS.FileSys.closeDir d end);

val _ = make_stale ();
val _ = reconcile ();
val _ = assert "a local build compared its toolchain" (exists marker andalso not (exists stamp));
val _ = HolbuildHolSharedCache.adopt_published_archive := true;

val held = env "RECONCILE_TMP" ^ "/lease-held";
val release = env "RECONCILE_TMP" ^ "/lease-release";
val _ = sh ("python3 " ^ env "RECONCILE_TMP" ^ "/hold_lease.py " ^
            HolbuildHolSharedCache.usage_lease_path k ^ " " ^ held ^ " " ^ release ^ " &");
val _ = wait_until "lease holder" (fn () => exists held);
val _ = reconcile ();
val _ = assert "replaced a toolchain another process uses" (exists marker);
val _ = assert "a deferred comparison counted as done" (not (exists stamp));
val _ = write release "";
val _ = wait_until "lease release" (fn () => not (exists held));
val _ = assert "the busy check dropped this process's lease" (not (lease_free "exclusive"));

(* An action that starts while the remote's archive is staged keeps the
   toolchain it found. *)
val staged_event = env "RECONCILE_TMP" ^ "/staged-event";
val staged_gate = env "RECONCILE_TMP" ^ "/staged-gate";
val _ = sh ("rm -f " ^ release ^ " " ^ staged_event ^ " " ^ staged_gate ^ " && mkfifo " ^ staged_gate);
val _ = sh ("python3 " ^ env "RECONCILE_TMP" ^ "/late_action.py " ^ staged_event ^ " " ^
            HolbuildHolSharedCache.usage_lease_path k ^ " " ^ held ^ " " ^ release ^ " " ^ staged_gate ^ " &");
val _ = reconcile ();
val _ = assert "replaced a toolchain an action took while it was staged"
  (exists marker andalso recorded () = env "ORIGINAL_BLOB" ^ "\n" andalso exists (entry_file "build.ok"));
val _ = assert "a swap deferred after staging counted as done" (not (exists stamp));
val _ = assert "a deferred swap left a staged archive behind" (not (leftovers ()));
val _ = write release "";
val _ = wait_until "late action release" (fn () => not (exists held));
val _ = sh ("rm -f " ^ staged_gate ^ " && touch " ^ staged_gate);

val _ = HolbuildHolSharedCache.reconciled_keys := [];
val _ = HolbuildHolSharedCache.require_call_runtime (fn () => ())
  {git = env "HOL_GIT", rev = env "HOL_REV", kernel_variant = HolbuildHolToolchainConfig.StandardKernel};
val _ = assert "kept a toolchain the remote no longer holds" (not (exists marker));
val _ = assert "did not install the remote's archive" (exists (entry_file "republished"));
val _ = assert "did not record the remote's archive" (recorded () = env "REPUBLISHED_BLOB" ^ "\n");
val _ = assert "replaced toolchain is incomplete" (exists (entry_file "build.ok"));
val _ = assert "comparison not recorded" (exists stamp);
val _ = assert "the lease is not shared again after the swap"
  (lease_free "shared" andalso not (lease_free "exclusive"));
val _ = assert "replaced toolchain has no analyser"
  (HolbuildHolSharedCache.analyser_built k (HolbuildHolSharedCache.analyser_key ()));
val _ = assert "left the old toolchain or a staged archive behind" (not (leftovers ()));

val _ = make_stale ();
val _ = HolbuildHolSharedCache.reconcile_with_published k;
val _ = assert "compared again in the same process" (exists marker andalso not (exists stamp));
val _ = write stamp "";
val _ = reconcile ();
val _ = assert "compared again within the interval" (exists marker);

val _ = sh (env "CORRUPT_COMMAND");
val _ = make_stale ();
val _ = reconcile ();
val _ = assert "a failed replacement lost the toolchain"
  (exists marker andalso exists (entry_file "build.ok") andalso recorded () = env "ORIGINAL_BLOB" ^ "\n");
val _ = OS.Process.exit OS.Process.success;
SML
reconcile_log=$tmpdir/reconcile.log
touch "$tmpdir/staged-gate"
RECONCILE_ENTRY=$reconcile_entry RECONCILE_URL=$remote_url RECONCILE_TMP=$tmpdir \
  ORIGINAL_BLOB=$original_blob REPUBLISHED_BLOB=$republished_blob HOL_GIT=$hol HOL_REV=$hol_rev \
  CORRUPT_COMMAND="python3 $tmpdir/mutate_archive.py $original_archive $tmpdir/reconcile-corrupt.tar ${action_files[0]} $remote_root/cas corrupt-heap" \
  HOLBUILD_TEST_TOOLCHAIN_STAGED="$tmpdir/staged-event" HOLBUILD_TEST_TOOLCHAIN_STAGED_GATE="$tmpdir/staged-gate" \
  "$real_poly" -q --error-exit --script "$tmpdir/reconcile.sml" > "$reconcile_log" 2>&1 ||
  { cat "$reconcile_log" >&2; exit 1; }
require_grep 'could not compare the HOL toolchain' "$reconcile_log"

# A swap killed once the new toolchain is complete but for build.ok leaves the
# old one at its replaced path; the next build puts it back.  The old entry's
# marker is beside its checkout, where a build's check of it doesn't look.
rm -f "$reconcile_entry/hol/stale-build"
touch "$reconcile_entry/old-entry"
python3 "$tmpdir/mutate_archive.py" \
  "$original_archive" "$tmpdir/republished.tar" "${action_files[0]}" "$remote_root/cas" republished
cat > "$tmpdir/interrupted.sml" <<'SML'
use (OS.Path.concat (valOf (OS.Process.getEnv "RECONCILE_TMP"), "reconcile-prelude.sml"));
val _ = HolbuildHolSharedCache.adopt_published_archive := true;
val _ = OS.FileSys.remove stamp handle OS.SysErr _ => ();
val _ = write (entry_file "archive-blob") (env "ORIGINAL_BLOB" ^ "\n");
val _ = reconcile ();
val _ = assert "the swap was not interrupted" false;
SML
replace_event=$tmpdir/replace-event
replace_gate=$tmpdir/replace-gate
rm -f "$replace_event" "$replace_gate"
mkfifo "$replace_gate"
RECONCILE_ENTRY=$reconcile_entry RECONCILE_URL=$remote_url RECONCILE_TMP=$tmpdir ORIGINAL_BLOB=$original_blob \
  HOLBUILD_TEST_TOOLCHAIN_REPLACE_COMPLETED="$replace_event" HOLBUILD_TEST_TOOLCHAIN_REPLACE_COMPLETED_GATE="$replace_gate" \
  "$real_poly" -q --error-exit --script "$tmpdir/interrupted.sml" > "$tmpdir/interrupted.log" 2>&1 &
interrupted_pid=$!
# Staging and the analyser build come first.
for _ in {1..30000}; do
  [[ -e $replace_event ]] || ! kill -0 "$interrupted_pid" 2>/dev/null && break
  sleep 0.01
done
[[ -e $replace_event ]] || { cat "$tmpdir/interrupted.log" >&2; exit 1; }
kill -KILL "$interrupted_pid"
wait "$interrupted_pid" || true
rm -f "$replace_gate"
replaced=$(dirname "$reconcile_entry")/.$(basename "$reconcile_entry").restore-replaced
[[ -e $replaced/old-entry && ! -e $reconcile_entry/build.ok && ! -e $reconcile_entry/old-entry ]]
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) > "$tmpdir/interrupted-build.log" 2>&1 ||
  { cat "$tmpdir/interrupted-build.log" >&2; exit 1; }
[[ -e $reconcile_entry/old-entry && -e $reconcile_entry/build.ok && ! -e $replaced ]]
[[ $(< "$reconcile_entry/archive-blob") = "$original_blob" ]]
cp "$original_action" "${action_files[0]}"

invalid_restore() {
  local mutation=$1
  local expected=$2
  local mutated=$tmpdir/mutated-"$mutation".tar
  python3 "$tmpdir/mutate_archive.py" \
    "$original_archive" "$mutated" "${action_files[0]}" "$remote_root/cas" "$mutation"
  rm -rf "$cache/hol-toolchains"
  local log=$tmpdir/invalid-"$mutation".log
  if (cd "$project" && HOLBUILD_TEST_FAIL_LOCAL_BUILD=1 \
      "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) > "$log" 2>&1; then
    record_regression_failure "invalid $mutation archive unexpectedly restored"
    return
  fi
  require_grep "$expected" "$log"
  [[ ! -e "$(dirname "$published_holdir")" ]]
}

invalid_restore wrong-identity 'identity does not match'
invalid_restore digest 'SHA256 mismatch'
invalid_restore traversal 'could not extract tar archive'
invalid_restore analysers 'archive contains analysers'
invalid_restore archive-blob-link 'archive contains archive-blob'
invalid_restore missing-executable 'failed final validation'
invalid_restore missing-holmake 'failed final validation'
invalid_restore corrupt-heap 'failed final validation'
expect_toolchain_command archive-corrupt-heap 75 1 \
  --offline buildhol --restore-only --archive "$tmpdir/mutated-corrupt-heap.tar"
require_grep 'failed final validation' "$tmpdir/archive-corrupt-heap.err"
require_no_file "$entry"

python3 "$tmpdir/mutate_archive.py" \
  "$original_archive" "$tmpdir/mutated-index.tar" "${action_files[0]}" "$remote_root/cas" corrupt-index
builds_before_replace=$(wc -l < "$build_count")
mkdir -p "$(dirname "$entry")"
mv "$tmpdir/restored-entry" "$entry"
rm "$entry/theory-toolchain"
expect_toolchain_command restore-rollback 75 1 --remote-cache "$remote_url" buildhol --restore-only
require_grep 'restored HOL toolchain failed final validation' "$tmpdir/restore-rollback.err"
require_file "$entry/build.ok"
require_file "$heap"
require_no_file "$entry/theory-toolchain"
[[ $(wc -l < "$build_count") -eq "$builds_before_replace" ]]
rm -rf "$entry"

# A builder that rejects an archive replaces it with its own local build.
python3 "$tmpdir/mutate_archive.py" \
  "$original_archive" "$tmpdir/mutated-replace.tar" "${action_files[0]}" "$remote_root/cas" missing-theory-toolchain
cp "${action_files[0]}" "$tmpdir/rejected-action"
replace_log=$tmpdir/replace-rejected.log
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) > "$replace_log" 2>&1
require_grep 'failed final validation' "$replace_log"
[[ $(wc -l < "$build_count") -eq $((builds_before_replace + 1)) ]]
if cmp -s "${action_files[0]}" "$tmpdir/rejected-action"; then
  record_regression_failure "rejected toolchain archive was not replaced"
fi
rm -rf "$cache/hol-toolchains"
replaced_log=$tmpdir/replaced-restore.log
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) > "$replaced_log" 2>&1
[[ $(wc -l < "$build_count") -eq $((builds_before_replace + 1)) ]]

# A blob that does not download intact is a failed fetch, not a bad archive,
# so the local build leaves the action alone.
python3 "$tmpdir/mutate_archive.py" \
  "$original_archive" "$tmpdir/mutated-unfetched.tar" "${action_files[0]}" "$remote_root/cas" digest
cp "${action_files[0]}" "$tmpdir/unfetched-action"
rm -rf "$cache/hol-toolchains"
unfetched_log=$tmpdir/unfetched.log
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) > "$unfetched_log" 2>&1
require_grep 'SHA256 mismatch' "$unfetched_log"
[[ $(wc -l < "$build_count") -eq $((builds_before_replace + 2)) ]]
if ! cmp -s "${action_files[0]}" "$tmpdir/unfetched-action"; then
  record_regression_failure "toolchain archive was replaced after a failed download"
fi

cp "$original_action" "${action_files[0]}"

# A marker-bearing local entry without Holmake must never be accepted as built.
rm -rf "$cache/hol-toolchains"
local_holmake_setup_log=$tmpdir/local-holmake-setup.log
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) \
  > "$local_holmake_setup_log" 2>&1
local_holmake_holdir=$(tail -n 1 "$local_holmake_setup_log")
rm "$local_holmake_holdir/bin/Holmake"
local_holmake_check_log=$tmpdir/local-holmake-check.log
if (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) \
    > "$local_holmake_check_log" 2>&1; then
  if [[ ! -x "$local_holmake_holdir/bin/Holmake" ]]; then
    record_regression_failure "local toolchain without bin/Holmake was accepted as built"
  fi
fi


wait_for_file() {
  local path=$1
  local label=$2
  for _ in {1..500}; do
    [[ -e "$path" ]] && return 0
    sleep 0.01
  done
  echo "timed out waiting for $label: $path" >&2
  return 1
}

# Lists and kills the processes working in the test directory, which a
# missing peer leaves blocked.
handshake_failed() {
  local step=$1 log=$2 root proc pids=()
  root=$(cd "$tmpdir" && pwd -P)
  for proc in /proc/[0-9]*; do
    [[ $(readlink "$proc/cwd" 2>/dev/null) == "$root"/* ]] && pids+=("${proc#/proc/}")
  done
  {
    printf '%s: FIFO peer missing; processes in the test directory:\n' "$step"
    if (( ${#pids[@]} )); then
      ps -o pid,ppid,pgid,stat,etime,wchan:24,args -p "$(IFS=,; echo "${pids[*]}")" | cut -c1-200
    fi
    tail -n 20 "$log"
  } >&2
  (( ${#pids[@]} )) && kill -KILL "${pids[@]}" 2>/dev/null
  exit 1
}

# Opened read-write, a FIFO never waits for its peer, so a peer that never
# comes is a read timeout instead of a hang.
await_event() {
  local fifo=$1 step=$2 log=$3 fd
  exec {fd}<>"$fifo"
  IFS= read -r -t 60 -u "$fd" _ || handshake_failed "$step" "$log"
  exec {fd}<&-
}

restore_after_interruption() {
  local label=$1
  local before_builds=$2
  local log=$tmpdir/repair-"$label".log
  (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) > "$log" 2>&1
  require_file "$(dirname "$published_holdir")/build.ok"
  [[ $(wc -l < "$build_count") -eq "$before_builds" ]]
}

kill_toolchain_owner() {
  local final_dir owner_file owner_pid
  final_dir=$(dirname "$published_holdir")
  owner_file="$(dirname "$final_dir")/.locks/hol-toolchain-$(basename "$final_dir").lock.owner"
  wait_for_file "$owner_file" "toolchain lock owner"
  owner_pid=$(awk -F= '$1 == "pid" { print $2; exit }' "$owner_file")
  [[ "$owner_pid" =~ ^[0-9]+$ ]]
  kill -KILL "$owner_pid"
}

restore_scratch_paths() {
  local final_dir parent prefix path
  final_dir=$(dirname "$published_holdir")
  parent=$(dirname "$final_dir")
  prefix=".$(basename "$final_dir").restore-"
  for path in "$parent"/"$prefix"*; do
    [[ -e "$path" ]] && printf '%s\n' "$path"
  done
}

# A builder whose restore missed does not upload when the archive was
# published while it built.
mv "${action_files[0]}" "$tmpdir/action-held"
rm -rf "$cache/hol-toolchains"
fallback_event=$tmpdir/fallback-event
fallback_gate=$tmpdir/fallback-gate
mkfifo "$fallback_event" "$fallback_gate"
puts_before_meanwhile=$(grep -c '^PUT ' "$request_log")
(
  cd "$project"
  exec env \
    HOLBUILD_TEST_TOOLCHAIN_LOCAL_FALLBACK="$fallback_event" \
    HOLBUILD_TEST_TOOLCHAIN_LOCAL_FALLBACK_GATE="$fallback_gate" \
    "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol
) > "$tmpdir/published-meanwhile.log" 2>&1 &
meanwhile_pid=$!
await_event "$fallback_event" published-meanwhile "$tmpdir/published-meanwhile.log"
mv "$tmpdir/action-held" "${action_files[0]}"
printf 'continue\n' > "$fallback_gate"
wait "$meanwhile_pid"
[[ $(grep -c '^PUT ' "$request_log") -eq "$puts_before_meanwhile" ]]
rm -f "$fallback_event" "$fallback_gate"

# A killed download leaves only task-local scratch. The next caller acquires
# the released per-key lock and performs a complete restore.
archive_temp_baseline=$tmpdir/archive-temp-baseline
archive_temp_snapshot > "$archive_temp_baseline"
rm -rf "$cache/hol-toolchains"
rm -f "$server_control"/download-*
mkfifo "$server_control/download-event"
touch "$server_control/download-enable"
download_log=$tmpdir/interrupted-download.log
(
  cd "$project"
  exec "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol
) > "$download_log" 2>&1 &
download_pid=$!
await_event "$server_control/download-event" download "$download_log"
kill_toolchain_owner
wait "$download_pid" 2>/dev/null || true
mapfile -t download_scratch < <(restore_scratch_paths)
if (( ${#download_scratch[@]} != 1 )); then
  record_regression_failure "interrupted download did not leave recoverable per-entry scratch"
fi
rm -f "$server_control/download-enable"
touch "$server_control/download-release"
rm -f "$server_control/download-event"
restore_after_interruption download "$(wc -l < "$build_count")"
mapfile -t remaining_download_scratch < <(restore_scratch_paths)
if (( ${#remaining_download_scratch[@]} > 0 )); then
  record_regression_failure "next lock owner did not sweep interrupted download scratch"
fi

real_tar=$(command -v tar)
tarbin=$tmpdir/tarbin
mkdir -p "$tarbin"
cat > "$tarbin/tar" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
extract=0
archive=
stage=
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[$i]}" in
    -xf) extract=1; archive=${args[$((i + 1))]} ;;
    -C) stage=${args[$((i + 1))]} ;;
  esac
done
if [[ $extract -eq 0 || -z "${HOLBUILD_TEST_TAR_EVENT:-}" ]]; then
  exec "$HOLBUILD_TEST_REAL_TAR" "$@"
fi
"$HOLBUILD_TEST_REAL_TAR" -xf "$archive" -C "$stage" .holbuild-toolchain-archive-manifest
printf 'observed\n' > "$HOLBUILD_TEST_TAR_EVENT"
while [[ ! -e "$HOLBUILD_TEST_TAR_RELEASE" ]]; do
  sleep 0.01
done
"$HOLBUILD_TEST_REAL_TAR" "$@"
touch "$HOLBUILD_TEST_TAR_DONE"
SH
chmod +x "$tarbin/tar"

interrupt_extraction() {
  rm -rf "$cache/hol-toolchains"
  local event=$tmpdir/extract-event
  local release=$tmpdir/extract-release
  local done=$tmpdir/extract-done
  rm -f "$event" "$release" "$done"
  mkfifo "$event"
  local log=$tmpdir/interrupted-extraction.log
  (
    cd "$project"
    exec env PATH="$tarbin:$PATH" \
      HOLBUILD_TEST_REAL_TAR="$real_tar" \
      HOLBUILD_TEST_TAR_EVENT="$event" \
      HOLBUILD_TEST_TAR_RELEASE="$release" \
      HOLBUILD_TEST_TAR_DONE="$done" \
      "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol
  ) > "$log" 2>&1 &
  local pid=$!
  await_event "$event" extraction "$log"
  local path staging_dir=
  while IFS= read -r path; do
    if [[ -e "$path/.holbuild-toolchain-archive-manifest" ]]; then
      staging_dir=$path
      break
    fi
  done < <(restore_scratch_paths)
  [[ -n "$staging_dir" ]]
  kill_toolchain_owner
  wait "$pid" 2>/dev/null || true
  touch "$release"
  wait_for_file "$done" "orphaned extraction completion"
  rm -f "$event"
  restore_after_interruption extraction "$(wc -l < "$build_count")"
}

interrupt_extraction

# The final rename is not the commit point. Killing at the observable gate
# leaves a markerless directory that the next invocation removes and restores.
rm -rf "$cache/hol-toolchains"
renamed_event=$tmpdir/renamed-event
renamed_gate=$tmpdir/renamed-gate
mkfifo "$renamed_event" "$renamed_gate"
rename_log=$tmpdir/interrupted-rename.log
(
  cd "$project"
  exec env \
    HOLBUILD_TEST_TOOLCHAIN_RENAMED="$renamed_event" \
    HOLBUILD_TEST_TOOLCHAIN_RENAMED_GATE="$renamed_gate" \
    "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol
) > "$rename_log" 2>&1 &
rename_pid=$!
await_event "$renamed_event" rename "$rename_log"
kill_toolchain_owner
wait "$rename_pid" 2>/dev/null || true
[[ -d "$(dirname "$published_holdir")" ]]
[[ ! -e "$(dirname "$published_holdir")/build.ok" ]]
rm -f "$renamed_event" "$renamed_gate"
restore_after_interruption rename "$(wc -l < "$build_count")"

# Two empty-cache callers serialize through the per-key lock. The follower's
# explicit waiting event proves it cannot race the partial staging tree; after
# release it reports a revalidated local hit without a second CAS transfer.
rm -rf "$cache/hol-toolchains"
concurrent_event=$tmpdir/concurrent-extract-event
concurrent_release=$tmpdir/concurrent-extract-release
concurrent_done=$tmpdir/concurrent-extract-done
lock_wait_event=$tmpdir/concurrent-lock-wait
rm -f "$concurrent_event" "$concurrent_release" "$concurrent_done" "$lock_wait_event"
mkfifo "$concurrent_event" "$lock_wait_event"
cas_gets_before=$(grep -c '^GET /cas/' "$request_log")
(
  cd "$project"
  exec env PATH="$tarbin:$PATH" \
    HOLBUILD_TEST_REAL_TAR="$real_tar" \
    HOLBUILD_TEST_TAR_EVENT="$concurrent_event" \
    HOLBUILD_TEST_TAR_RELEASE="$concurrent_release" \
    HOLBUILD_TEST_TAR_DONE="$concurrent_done" \
    "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol
) > "$tmpdir/concurrent-first.log" 2>&1 &
first_pid=$!
await_event "$concurrent_event" concurrent-first "$tmpdir/concurrent-first.log"
(
  cd "$project"
  exec env HOLBUILD_TEST_TOOLCHAIN_LOCK_WAITING="$lock_wait_event" \
    "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol
) > "$tmpdir/concurrent-second.log" 2>&1 &
second_pid=$!
await_event "$lock_wait_event" concurrent-second "$tmpdir/concurrent-second.log"
touch "$concurrent_release"
wait "$first_pid"
wait "$second_pid"
wait_for_file "$concurrent_done" "concurrent extraction completion"
[[ $(grep -c '^GET /cas/' "$request_log") -eq $((cas_gets_before + 1)) ]]
require_file "$(dirname "$published_holdir")/build.ok"
rm -f "$concurrent_event" "$lock_wait_event"

# If the remote AC record is absent, killing a live local build child leaves a
# markerless final path. Restoring the action and invoking again repairs it
# without another local build.
mv "${action_files[0]}" "$tmpdir/action-disabled"
rm -rf "$cache/hol-toolchains"
build_event=$tmpdir/build-event
build_gate=$tmpdir/build-gate
mkfifo "$build_event" "$build_gate"
fallback_log=$tmpdir/interrupted-local-fallback.log
(
  cd "$project"
  exec env \
    HOLBUILD_TEST_BUILD_EVENT="$build_event" \
    HOLBUILD_TEST_BUILD_GATE="$build_gate" \
    "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol
) > "$fallback_log" 2>&1 &
fallback_pid=$!
await_event "$build_event" local-fallback "$fallback_log"
kill_toolchain_owner
# Read-write, so the release never waits for a build the killed owner's
# process-group watcher has already stopped.
printf 'continue\n' 1<>"$build_gate"
wait "$fallback_pid" 2>/dev/null || true
wait_for_file "$published_holdir/built" "orphaned local build completion" ||
  handshake_failed local-fallback "$fallback_log"
[[ ! -e "$(dirname "$published_holdir")/build.ok" ]]
rm -f "$build_event" "$build_gate"
mv "$tmpdir/action-disabled" "${action_files[0]}"
builds_after_interrupted_fallback=$(wc -l < "$build_count")
restore_after_interruption local-fallback "$builds_after_interrupted_fallback"

# The commands that recover an unchecked tracing toolchain name its kernel.
(
  export HOLBUILD_CACHE=$tmpdir/tracing-cache
  remote_cache=(--remote-cache "$remote_url")
  (cd "$project" && "$HOLBUILD_BIN" "${remote_cache[@]}" buildhol --trknl) > "$tmpdir/tracing-publish.log" 2>&1
  rm -rf "$HOLBUILD_CACHE"
  expect_toolchain_command tracing-restore 0 0 "${remote_cache[@]}" buildhol --trknl --restore-only --remote-only
  expect_toolchain_command tracing-run 1 0 "${remote_cache[@]}" run --trknl --remote-exec "$remote_url" --remote-only
  require_grep 'check it with holbuild buildhol --trknl$' "$tmpdir/tracing-run.err"
  printf '#!/bin/sh\nexit 1\n' > "$(< "$tmpdir/tracing-restore.out")/bin/hol"
  expect_toolchain_command tracing-unstartable 1 1 --offline buildhol --trknl
  require_grep 'replace it with: holbuild buildhol --restore-only --trknl$' "$tmpdir/tracing-unstartable.err"
)

archive_temp_after=$tmpdir/archive-temp-after
archive_temp_leaks=$tmpdir/archive-temp-leaks
archive_temp_snapshot > "$archive_temp_after"
comm -13 "$archive_temp_baseline" "$archive_temp_after" > "$archive_temp_leaks"
if [[ -s "$archive_temp_leaks" ]]; then
  leak_count=$(wc -l < "$archive_temp_leaks")
  record_regression_failure "interrupted restores leaked $leak_count downloaded archive(s)"
  while IFS= read -r leaked; do
    rm -f -- "$leaked"
  done < "$archive_temp_leaks"
fi

if (( ${#regression_failures[@]} > 0 )); then
  printf 'toolchain archive regression failures:\n' >&2
  printf '  - %s\n' "${regression_failures[@]}" >&2
  exit 1
fi
